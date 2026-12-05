//
//  ListSyncRefreshServiceTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import SwiftData
import XCTest

@testable import BookPlayer
@testable import BookPlayerKit

/// First coverage for the one entry point every list refresh goes through. What it pins is
/// the ORDER: the media-server pull runs after the cloud sync of the same level (they write
/// on different contexts and must never overlap), for the same path, and regardless of how
/// the cloud step ended — the servers are independent hosts.
@MainActor
final class ListSyncRefreshServiceTests: XCTestCase {
  /// Shared by the cloud mock and the chapters stub so a test can read the sequence back.
  private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []

    var events: [String] {
      lock.lock()
      defer { lock.unlock() }
      return _events
    }

    func record(_ event: String) {
      lock.lock()
      _events.append(event)
      lock.unlock()
    }
  }

  private final class ChapterRefreshStub: MediaServerChapterRefreshing {
    let recorder: Recorder

    init(recorder: Recorder) {
      self.recorder = recorder
    }

    func refreshChapters(at relativePath: String?) async {
      recorder.record("chapters:\(relativePath ?? "root")")
    }
  }

  private var recorder: Recorder!
  private var syncService: SyncServiceProtocolMock!
  private var preferencesService: PreferencesSyncServiceProtocolMock!
  private var sut: ListSyncRefreshService!

  override func setUp() {
    super.setUp()
    recorder = Recorder()
    syncService = SyncServiceProtocolMock()
    // The first sync already ran: folder levels pull normally
    syncService.hasRunFirstSync = true
    syncService.syncListContentsAtClosure = { [recorder] path in
      recorder?.record("cloud:\(path ?? "root")")
    }
    preferencesService = PreferencesSyncServiceProtocolMock()
    sut = ListSyncRefreshService(
      playerManager: PlayerManagerProtocolMock(),
      syncService: syncService,
      // Never reached: the loader only runs on the two last-book errors; the test that throws one makes its own.
      playerLoaderService: PlayerLoaderService(),
      preferencesService: preferencesService,
      chapterRefreshService: ChapterRefreshStub(recorder: recorder)
    )
  }

  func testRefreshesTheLevelsChaptersAfterItsCloudSync() async throws {
    try await sut.syncList(at: "Author/Series")

    XCTAssertEqual(recorder.events, ["cloud:Author/Series", "chapters:Author/Series"])
    XCTAssertEqual(preferencesService.pullFromServerForceCallsCount, 1)
  }

  /// A cloud failure (network, server) is logged and swallowed; the media servers still get asked.
  func testChaptersStillRefreshWhenTheCloudSyncFails() async throws {
    syncService.syncListContentsAtThrowableError = URLError(.notConnectedToInternet)

    try await sut.syncList(at: "Author/Series")

    XCTAssertEqual(recorder.events, ["chapters:Author/Series"], "the closure never ran; the chapters refresh did")
    XCTAssertEqual(preferencesService.pullFromServerForceCallsCount, 1)
  }

  /// Until the first sync has registered this device's items, a folder's listing would delete
  /// the ones the server hasn't seen (books imported while sync was off): its cloud step waits
  func testFolderCloudSync_waitsForTheFirstSync() async throws {
    syncService.hasRunFirstSync = false

    try await sut.syncList(at: "Author/Series")

    XCTAssertEqual(recorder.events, ["chapters:Author/Series"])
    XCTAssertEqual(preferencesService.pullFromServerForceCallsCount, 1)
  }

  /// The root refresh asks for the weekly / became-PRO pass, without waiting on it
  func testRootRefresh_asksForTheMissingItemsPass() async throws {
    let asked = expectation(description: "pass asked")
    syncService.scheduleMissingItemsIfNeededClosure = { asked.fulfill() }

    try await sut.syncList(at: nil)

    await fulfillment(of: [asked], timeout: 1)
    XCTAssertEqual(recorder.events.first, "cloud:root")
  }

  /// The book that's playing changed on another device: it reloads and keeps playing as a system
  /// start, since a user one would restart a running sleep timer at every such sync
  func testReloadingThePlayingBookKeepsItPlayingAsASystemStart() async throws {
    DataTestUtils.clearFolderContents(url: DataManager.getProcessedFolderURL())
    let libraryService = LibraryService()
    libraryService.setup(
      dataManager: DataManager(coreDataStack: CoreDataStack(testPath: "/dev/null")),
      audioMetadataService: AudioMetadataService()
    )
    _ = libraryService.getLibrary()
    let book = StubFactory.book(dataManager: libraryService.dataManager, title: "playing", duration: 100)
    libraryService.getLibraryReference().addToItems(book)
    libraryService.dataManager.saveContext()

    let playerManager = PlayerManagerProtocolMock()
    playerManager.isPlaying = true
    playerManager.hasLoadedBookReturnValue = false
    let playbackService = PlaybackServiceProtocolMock()
    playbackService.getPlayableItemFromReturnValue = .mock
    let loader = PlayerLoaderService()
    // Never set up: sync is off, and the book's file is on disk
    loader.setup(
      syncService: SyncService(),
      libraryService: libraryService,
      playbackService: playbackService,
      playerManager: playerManager
    )
    syncService.syncListContentsAtThrowableError = BPSyncError.reloadLastBook(book.relativePath)
    sut = ListSyncRefreshService(
      playerManager: playerManager,
      syncService: syncService,
      playerLoaderService: loader,
      preferencesService: preferencesService,
      chapterRefreshService: ChapterRefreshStub(recorder: recorder)
    )

    try await sut.syncList(at: "Author/Series")

    XCTAssertEqual(playerManager.stopCallsCount, 1)
    XCTAssertEqual(playerManager.loadIntentReceivedArguments?.intent, .wantsToPlay(.system))
  }

  func testFolderRefresh_neverAsksForThePass() async throws {
    let asked = expectation(description: "pass asked")
    asked.isInverted = true
    syncService.scheduleMissingItemsIfNeededClosure = { asked.fulfill() }

    try await sut.syncList(at: "Author")

    await fulfillment(of: [asked], timeout: 0.3)
  }
}

/// The play-time check (`SyncService.newerPlay(of:uuid:than:)`): it asks the server for that book, and the server's
/// copy wins only when it is this book and was played strictly later, in whole seconds
final class PlayTimeCheckTests: XCTestCase {
  private let path = "book.m4b"
  private let uuid = "8f0b2c1e-3d4a-4b5c-9d6e-7f8091a2b3c4"
  private var tasksDataManager: TasksDataManager!
  private var client: NetworkClientMock!
  private var sync: SyncService!

  override func tearDown() {
    sync = nil
    client = nil
    tasksDataManager = nil
    super.tearDown()
  }

  private func server(path: String? = nil, uuid: String? = nil, playedAt: Double?) throws -> SyncableItem {
    try SyncResponseFixtures.makeSyncableItem(
      SyncResponseFixtures.itemJSON(
        relativePath: path ?? self.path,
        currentTime: 80,
        lastPlayDateTimestamp: playedAt,
        uuid: uuid ?? self.uuid
      )
    )
  }

  /// `newerPlay` for the book played here at `localPlayedAt`, with the server answering `content`
  private func newerPlay(
    answering content: [SyncableItem],
    localPlayedAt: Double?,
    localUuid: String? = nil,
    syncActive: Bool = true
  ) async throws -> SyncableItem? {
    let schema = Schema(versionedSchema: SchemaV3.self)
    let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
    tasksDataManager = TasksDataManager(container: try ModelContainer(for: schema, configurations: config))
    let queue = SyncQueueService(maxConcurrentTasks: 1)
    queue.taskContainer = SyncQueueRepository(tasksDataManager: tasksDataManager)
    queue.tasksDataManager = tasksDataManager

    let libraryService = LibraryService()
    libraryService.setup(
      dataManager: DataManager(coreDataStack: CoreDataStack(testPath: "/dev/null")),
      audioMetadataService: AudioMetadataService()
    )

    client = NetworkClientMock(mockedResponse: ContentsResponse(content: content, lastItemPlayed: nil))
    sync = SyncService()
    sync.setup(
      isActive: syncActive,
      libraryService: libraryService,
      accountService: AccountServiceMock(account: nil),
      syncQueueService: queue,
      client: client
    )

    return await sync.newerPlay(
      of: path,
      uuid: localUuid ?? uuid,
      than: localPlayedAt.map { Date(timeIntervalSince1970: $0) }
    )
  }

  func testItAsksTheServerForThatBook() async throws {
    _ = try await newerPlay(answering: [], localPlayedAt: 1_000)

    let request = try XCTUnwrap(client.requests.first)
    XCTAssertEqual(client.requests.count, 1)
    XCTAssertEqual(request.path, "/v1/library")
    XCTAssertEqual(request.method, .get)
    XCTAssertEqual(request.parameters?["relativePath"] as? String, path)
    XCTAssertEqual(request.parameters?["uuid"] as? String, uuid)
    XCTAssertEqual(request.timeout, 2, "it gives up after 2 s without an answer, and the play starts from here")
  }

  func testItDoesntAskWhileSyncIsOff() async throws {
    let played = try await newerPlay(answering: [server(playedAt: 2_000)], localPlayedAt: 1_000, syncActive: false)

    XCTAssertNil(played)
    XCTAssertTrue(client.requests.isEmpty)
  }

  func testAPlayElsewhereAfterThisDevicesWins() async throws {
    let played = try await newerPlay(answering: [server(playedAt: 2_000)], localPlayedAt: 1_000)

    XCTAssertEqual(played?.currentTime, 80)
  }

  func testAnOlderPlayElsewhereLoses() async throws {
    let played = try await newerPlay(answering: [server(playedAt: 1_000)], localPlayedAt: 2_000)

    XCTAssertNil(played)
  }

  /// This device's own play read back: the server kept whole seconds
  func testAPlayInTheSameSecondLoses() async throws {
    let played = try await newerPlay(answering: [server(playedAt: 1_000)], localPlayedAt: 1_000.9)

    XCTAssertNil(played)
  }

  /// Both are cut down, so 1001.2 is a later second than 1000.9
  func testAPlayInTheNextSecondWins() async throws {
    let played = try await newerPlay(answering: [server(playedAt: 1_001.2)], localPlayedAt: 1_000.9)

    XCTAssertNotNil(played)
  }

  func testABookNeverPlayedHereTakesAPlayElsewhere() async throws {
    let played = try await newerPlay(answering: [server(playedAt: 1_000)], localPlayedAt: nil)

    XCTAssertNotNil(played)
  }

  func testNothingWinsWithoutTheBookInTheAnswer() async throws {
    let played = try await newerPlay(answering: [], localPlayedAt: 1_000)

    XCTAssertNil(played)
  }

  func testNothingWinsWithoutAPlayInTheAnswer() async throws {
    let played = try await newerPlay(answering: [server(playedAt: nil)], localPlayedAt: nil)

    XCTAssertNil(played)
  }

  /// The server has the uuid under another book
  func testAnAnswerForAnotherBookLoses() async throws {
    let played = try await newerPlay(answering: [server(uuid: UUID().uuidString, playedAt: 2_000)], localPlayedAt: 1_000)

    XCTAssertNil(played)
  }

  /// A book made on this device keeps its uppercase `UUID().uuidString` until a list's sync stores the server's,
  /// which comes back lowercase: still this book
  func testThisDevicesUppercaseUuidMatchesTheServersLowercase() async throws {
    let played = try await newerPlay(
      answering: [server(playedAt: 2_000)],
      localPlayedAt: 1_000,
      localUuid: uuid.uppercased()
    )

    XCTAssertEqual(played?.currentTime, 80)
  }

  /// Moved meanwhile, which the list's sync handles
  func testAnAnswerAtAnotherPathLoses() async throws {
    let played = try await newerPlay(answering: [server(path: "moved/book.m4b", playedAt: 2_000)], localPlayedAt: 1_000)

    XCTAssertNil(played)
  }
}
