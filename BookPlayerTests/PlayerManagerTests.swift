//
//  PlayerManagerTests.swift
//  BookPlayerTests
//
//  Created by gianni.carlo on 18/5/22.
//  Copyright © 2022 BookPlayer LLC. All rights reserved.
//

import Foundation
import AVFoundation
import MediaPlayer

@testable import BookPlayer
@testable import BookPlayerKit
import Combine
import XCTest

@MainActor
class PlayerManagerTests: XCTestCase {
  var playbackServiceMock: PlaybackServiceProtocolMock!
  var syncServiceMock: SyncServiceProtocolMock!
  /// Read live by `sut`'s entitlement closure, so a test can flip the entitlement on `sut`.
  var streamingEnabled = true
  var sut: PlayerManager!

  override func setUp() {
    // Clean up stored configs
    UserDefaults.sharedDefaults.removeObject(forKey: Constants.UserDefaults.chapterContextEnabled)
    UserDefaults.sharedDefaults.removeObject(forKey: Constants.UserDefaults.remainingTimeEnabled)

    self.playbackServiceMock = PlaybackServiceProtocolMock()
    /// Mirror production `PlaybackService.updatePlaybackTime(item:time:)`, which advances the
    /// playhead, so seek targets are observable in tests instead of staying frozen.
    self.playbackServiceMock.updatePlaybackTimeItemTimeClosure = { item, time in
      item.currentTime = time
    }
    self.syncServiceMock = SyncServiceProtocolMock()
    self.sut = makeManager()
  }

  private func makeManager(engine: PlaybackEngine? = nil) -> PlayerManager {
    let speedService = SpeedServiceProtocolMock()
    speedService.getSpeedRelativePathReturnValue = 1

    return PlayerManager(
      libraryService: LibraryServiceProtocolMock(),
      playbackService: playbackServiceMock,
      syncService: syncServiceMock,
      speedService: speedService,
      platform: TestPlayerPlatform(),
      widgetReloadService: WidgetReloadService(),
      // Entitled by default, so nothing here is suppressed by tier; the item half of the rule
      // is covered by MediaServersShortcutTests against PlayableChapter.
      hasStreamingEnabled: { [weak self] in self?.streamingEnabled ?? true },
      presentFailure: { _ in },
      engine: engine
    )
  }

  private func generatePlayableItem() -> PlayableItem {
    let testChapter = PlayableChapter(
      title: "test chapter 1",
      author: "test author chapter",
      start: 0,
      duration: 50,
      relativePath: "",
      remoteURL: nil,
      externalURL: nil,
      index: 0
    )
    let testChapter2 = PlayableChapter(
      title: "test chapter 2",
      author: "test author chapter 2",
      start: 51,
      duration: 100,
      relativePath: "",
      remoteURL: nil,
      externalURL: nil,
      index: 1
    )
    return PlayableItem(
      title: "test book",
      author: "test author",
      chapters: [testChapter, testChapter2],
      currentTime: 0,
      duration: 100,
      relativePath: "",
      uuid: "LEGACY_UUID",
      parentFolder: nil,
      percentCompleted: 10,
      lastPlayDate: nil,
      isFinished: false,
      isBoundBook: false
    )
  }

  /// Two-chapter item using production's 1-based chapter indexing, so
  /// `nextChapter`/`previousChapter` navigation resolves correctly.
  private func generateChapteredItem() -> PlayableItem {
    let chapter1 = PlayableChapter(
      title: "chapter 1",
      author: "author",
      start: 0,
      duration: 50,
      relativePath: "",
      remoteURL: nil,
      externalURL: nil,
      index: 1
    )
    let chapter2 = PlayableChapter(
      title: "chapter 2",
      author: "author",
      start: 51,
      duration: 100,
      relativePath: "",
      remoteURL: nil,
      externalURL: nil,
      index: 2
    )
    return PlayableItem(
      title: "test book",
      author: "test author",
      chapters: [chapter1, chapter2],
      currentTime: 0,
      duration: 151,
      relativePath: "",
      uuid: "LEGACY_UUID",
      parentFolder: nil,
      percentCompleted: 10,
      lastPlayDate: nil,
      isFinished: false,
      isBoundBook: false
    )
  }

  /// The tier half of the Media Servers shortcut. The item half lives on PlayableChapter
  /// (MediaServersShortcutTests); this pins the wiring — that the entitlement closure is
  /// actually consulted — against a real PlayerManager.
  private func makeUnplayableExternalChapter(
    host: PlayableChapter.UnresolvedHost = .init(provider: .jellyfin, hostId: nil)
  ) -> PlayableChapter {
    PlayableChapter(
      title: "test chapter",
      author: "test author",
      start: 0,
      duration: 50,
      relativePath: "no-such-file.m4b",
      remoteURL: URL(string: "https://s3.example.com/presigned"),
      externalURL: nil,
      index: 0,
      unresolvedHost: host
    )
  }

  /// An item whose host has no saved connection is a DIFFERENT problem from a server that
  /// won't answer, and only the surfaces can word that difference — so the reason has to be
  /// derived correctly here. Order matters: `needsMediaServer()` is true for both shapes.
  func testAnUnresolvedHostIsAMissingConnectionNotAnUnreachableStream() {
    let failure = sut.playbackFailure(
      for: makeUnplayableExternalChapter(),
      title: "t",
      message: "m"
    )

    XCTAssertEqual(failure.reason, .missingConnection)
    XCTAssertTrue(failure.canOfferMediaServers)
    XCTAssertEqual(failure.missingHost, .init(provider: .jellyfin, hostId: nil), "what Connect opens")
    XCTAssertEqual(failure.phoneTitle, "integration_error_missing_connection_title".localized)
  }

  /// The case the derivation order exists for. `hasUnresolvedExternalHost` is a stored flag
  /// that stays true on a book you already DOWNLOADED from a server you later removed, so
  /// reading it first blamed a missing server for a local file that simply won't open — and
  /// produced a reason that disagreed with `canOfferMediaServers` on the same value.
  func testADownloadedBookIsNeverBlamedOnAMissingServer() throws {
    let relativePath = "downloaded-from-a-removed-server.m4b"
    let fileURL = DataManager.getProcessedFolderURL().appendingPathComponent(relativePath)
    try Data("not really audio".utf8).write(to: fileURL)
    defer { try? FileManager.default.removeItem(at: fileURL) }

    let chapter = PlayableChapter(
      title: "test chapter",
      author: "test author",
      start: 0,
      duration: 50,
      relativePath: relativePath,
      remoteURL: nil,
      externalURL: nil,
      index: 0,
      unresolvedHost: .init(provider: .audiobookshelf, hostId: "https://abs.example.com")
    )

    let failure = sut.playbackFailure(for: chapter, title: "t", message: "m")

    XCTAssertEqual(failure.reason, .other, "the file is on disk — no server is involved")
    XCTAssertEqual(failure.phoneMessage, "m", "only a missing connection names the server")
    XCTAssertFalse(
      failure.canOfferMediaServers,
      "reason and the shortcut must not disagree on the same failure"
    )
  }

  func testAResolvedStreamThatFailedIsUnavailableNotMissing() {
    let chapter = PlayableChapter(
      title: "test chapter",
      author: "test author",
      start: 0,
      duration: 50,
      relativePath: "no-such-file.m4b",
      remoteURL: nil,
      externalURL: URL(string: "https://jellyfin.example.com/stream"),
      index: 0
    )

    XCTAssertEqual(
      sut.playbackFailure(for: chapter, title: "t", message: "m").reason,
      .streamUnavailable
    )
  }

  /// No chapter at all (the player item failed before one was resolved) must not claim a
  /// media-server problem, or the surfaces offer a fix for something else entirely.
  func testAFailureWithNoChapterOffersNothing() {
    let failure = sut.playbackFailure(for: nil, title: "t", message: nil)

    XCTAssertEqual(failure.reason, .other)
    XCTAssertFalse(failure.canOfferMediaServers)
  }

  /// A server the item names by address can be named back to the user, so they know which one
  /// to add.
  func testAMissingConnectionWithAnAddressNamesTheServer() {
    let failure = sut.playbackFailure(
      for: makeUnplayableExternalChapter(
        host: .init(provider: .audiobookshelf, hostId: "https://abs.example.com")
      ),
      title: "t",
      message: "m"
    )

    XCTAssertEqual(failure.reason, .missingConnection)
    XCTAssertEqual(
      failure.phoneMessage,
      String(
        format: "integration_error_missing_connection_address".localized,
        "Audiobookshelf",
        "https://abs.example.com"
      )
    )
    XCTAssertTrue(failure.phoneMessage?.contains("https://abs.example.com") ?? false)
  }

  /// An id-shaped host (a Jellyfin GUID, a legacy `server-settings`) has no address to show.
  func testAMissingConnectionWithoutAnAddressStillSaysTheServerIsMissing() {
    let failure = sut.playbackFailure(
      for: makeUnplayableExternalChapter(host: .init(provider: .jellyfin, hostId: nil)),
      title: "t",
      message: "m"
    )

    XCTAssertEqual(failure.reason, .missingConnection)
    XCTAssertEqual(failure.phoneMessage, "integration_error_missing_connection".localized)
  }

  /// The phone's copy is deliberately passed through untouched — the error code and NSError
  /// dump are worth keeping for support threads.
  func testThePhoneCopyIsCarriedVerbatim() {
    let failure = sut.playbackFailure(for: nil, title: "Error 1234", message: "userInfo={...}")

    XCTAssertEqual(failure.phoneTitle, "Error 1234")
    XCTAssertEqual(failure.phoneMessage, "userInfo={...}")
  }

  func testMediaServersShortcutOfferedWhenStreamingIsEnabled() {
    XCTAssertTrue(self.sut.offersMediaServers(for: makeUnplayableExternalChapter()))
  }

  func testMediaServersShortcutSuppressedWithoutStreaming() {
    let unentitled = PlayerManager(
      libraryService: LibraryServiceProtocolMock(),
      playbackService: playbackServiceMock,
      syncService: SyncServiceProtocolMock(),
      speedService: SpeedServiceProtocolMock(),
      platform: TestPlayerPlatform(),
      widgetReloadService: WidgetReloadService(),
      hasStreamingEnabled: { false },
      presentFailure: { _ in }
    )

    XCTAssertFalse(
      unentitled.offersMediaServers(for: makeUnplayableExternalChapter()),
      "a tier that can't stream has nothing to gain from the shortcut"
    )
  }

  // MARK: - AudiobookShelf file lookups

  private let absServer = ExternalStreamServer(connectionID: "c1", url: URL(string: "https://abs.example.com")!)

  private func makeStreamingManager(
    lookup: ExternalStreamLooking,
    presentFailure: @escaping (PlaybackFailure) -> Void = { _ in }
  ) -> PlayerManager {
    // No cloud copy to fall back on
    let syncService = SyncServiceProtocolMock()
    syncService.isActive = false

    return PlayerManager(
      libraryService: LibraryServiceProtocolMock(),
      playbackService: playbackServiceMock,
      syncService: syncService,
      speedService: SpeedServiceProtocolMock(),
      platform: TestPlayerPlatform(),
      widgetReloadService: WidgetReloadService(),
      hasStreamingEnabled: { true },
      presentFailure: presentFailure,
      streamLookup: lookup
    )
  }

  /// End to end through the load: nothing serves the chapter (its server is away, and there's
  /// no cloud copy), and the play the user started says so in the app's words.
  @MainActor
  func testAChapterNothingServesSaysItsServerDidnt() async {
    let presented = expectation(description: "the failure is presented")
    var failure: PlaybackFailure?
    let manager = makeStreamingManager(lookup: LookupStub(answer: .unreachable)) {
      failure = $0
      presented.fulfill()
    }

    manager.loadChapterMetadata(streamedChapter(.item), intent: .wantsToPlay(.user))
    await fulfillment(of: [presented], timeout: 5)

    XCTAssertEqual(failure?.reason, .streamUnavailable)
    XCTAssertEqual(failure?.phoneMessage, "playback_error_server_unavailable".localized)
  }

  /// A synced account gets a signed cloud URL even for a streamed book that never uploaded a
  /// file. When that URL serves nothing, the server's own failure is what the user hears: an
  /// expired session still offers Sign In, not the cloud's "URL not found".
  @MainActor
  func testACloudCopyThatDoesntLoadLeavesTheServersFailure() async {
    let presented = expectation(description: "the failure is presented")
    var failure: PlaybackFailure?
    let syncService = SyncServiceProtocolMock()
    syncService.isActive = true
    // Asked again in case the stored URL only expired: the fresh one serves nothing either
    syncService.getRemoteFileURLsOfForTypeClosure = { path, _, _ in
      [RemoteFileURL(url: self.missingCloudFile(), relativePath: path, type: .book, headers: nil)]
    }
    let manager = PlayerManager(
      libraryService: LibraryServiceProtocolMock(),
      playbackService: playbackServiceMock,
      syncService: syncService,
      speedService: SpeedServiceProtocolMock(),
      platform: TestPlayerPlatform(),
      widgetReloadService: WidgetReloadService(),
      hasStreamingEnabled: { true },
      presentFailure: {
        failure = $0
        presented.fulfill()
      },
      streamLookup: LookupStub(answer: .sessionExpired(connectionID: "c1"))
    )
    let chapter = streamedChapter(.item, remoteURL: missingCloudFile())

    manager.loadChapterMetadata(chapter, intent: .wantsToPlay(.user))
    await fulfillment(of: [presented], timeout: 5)

    XCTAssertEqual(failure?.reason, .sessionExpired)
    XCTAssertEqual(failure?.expiredConnectionID, "c1")
    XCTAssertEqual(syncService.getRemoteFileURLsOfForTypeCallsCount, 1)
  }

  /// A book that does have a cloud copy, whose stored URL has expired since the last sync: a
  /// fresh URL is asked for, and the book plays from it.
  @MainActor
  func testAnExpiredCloudURLIsRefreshedBeforeTheCopyIsGivenUp() async throws {
    let cloudFile = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "mp3_NO_chapters", withExtension: "mp3"))
    let syncService = SyncServiceProtocolMock()
    syncService.isActive = true
    syncService.getRemoteFileURLsOfForTypeClosure = { path, _, _ in
      [RemoteFileURL(url: cloudFile, relativePath: path, type: .book, headers: nil)]
    }
    let manager = PlayerManager(
      libraryService: LibraryServiceProtocolMock(),
      playbackService: playbackServiceMock,
      syncService: syncService,
      speedService: SpeedServiceProtocolMock(),
      platform: TestPlayerPlatform(),
      widgetReloadService: WidgetReloadService(),
      hasStreamingEnabled: { true },
      presentFailure: { _ in },
      streamLookup: LookupStub(answer: .sessionExpired(connectionID: "c1"))
    )

    let source = try await manager.resolveSource(
      for: streamedChapter(.item, remoteURL: missingCloudFile()),
      forceRefresh: false
    )

    guard case .asset(let asset) = source else { return XCTFail("the cloud copy is AVFoundation's to read") }
    XCTAssertEqual(asset.url, cloudFile)
    XCTAssertEqual(syncService.getRemoteFileURLsOfForTypeCallsCount, 1)
  }

  /// A cloud URL that serves nothing: a file that isn't there
  private func missingCloudFile() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("no-cloud-copy-\(UUID()).mp3")
  }

  /// The last book, preloaded at launch: its failure waits for a tap to be said.
  @MainActor
  func testASilentLoadThatFailsStaysQuiet() async {
    let presented = expectation(description: "no alert")
    presented.isInverted = true
    let lookup = LookupStub(answer: .sessionExpired(connectionID: "c1"))
    let manager = makeStreamingManager(lookup: lookup) { _ in presented.fulfill() }

    manager.loadChapterMetadata(streamedChapter(.item), intent: .idle)
    await fulfillment(of: [presented], timeout: 0.5)

    XCTAssertEqual(lookup.calls, 1, "the load ran")
  }

  private func streamedChapter(
    _ member: PlayableChapter.StreamLookup.Member,
    externalURL: URL? = nil,
    remoteURL: URL? = nil,
    server: ExternalStreamServer? = ExternalStreamServer(connectionID: "c1", url: URL(string: "https://abs.example.com")!),
    unresolvedHost: PlayableChapter.UnresolvedHost? = nil
  ) -> PlayableChapter {
    PlayableChapter(
      title: "test chapter",
      author: "test author",
      start: 0,
      duration: 50,
      relativePath: "no-such-file.mp3",
      remoteURL: remoteURL,
      externalURL: externalURL,
      index: 0,
      streamLookup: externalURL == nil
        ? PlayableChapter.StreamLookup(server: server, itemId: "li_1", member: member)
        : nil,
      unresolvedHost: unresolvedHost
    )
  }

  private let twoFiles = [
    ExternalStreamFile(path: "api/items/li_1/file/1", name: "01.mp3", duration: 25),
    ExternalStreamFile(path: "api/items/li_1/file/2", name: "02.mp3", duration: 25),
  ]

  /// One lookup per item, not per book; a forced refresh (the retry after a failed stream)
  /// asks again, since the file may have been replaced.
  @MainActor
  func testAVolumesBooksShareOneLookup() async throws {
    let lookup = LookupStub(answer: .answered(twoFiles, on: absServer))
    let manager = makeStreamingManager(lookup: lookup)

    let first = try await manager.serverFile(for: streamedChapter(.volumeBook(fileName: "01.mp3", position: 0, bookCount: 2)), forceRefresh: false)
    let second = try await manager.serverFile(for: streamedChapter(.volumeBook(fileName: "02.mp3", position: 1, bookCount: 2)), forceRefresh: false)

    XCTAssertEqual(first, .success(.init(url: URL(string: "https://abs.example.com/api/items/li_1/file/1")!, connectionID: "c1")))
    XCTAssertEqual(second, .success(.init(url: URL(string: "https://abs.example.com/api/items/li_1/file/2")!, connectionID: "c1")))
    XCTAssertEqual(lookup.calls, 1)
    XCTAssertEqual(lookup.timeouts, [ExternalStreamLookupTimeout.playback])

    _ = try await manager.serverFile(for: streamedChapter(.volumeBook(fileName: "01.mp3", position: 0, bookCount: 2)), forceRefresh: true)
    XCTAssertEqual(lookup.calls, 2)
  }

  /// A volume played away from home: its next files go straight to the cloud copy instead of
  /// waiting out the timeout again, for a while.
  @MainActor
  func testAFailedLookupIsReusedForTheItemsOtherFiles() async throws {
    let lookup = LookupStub(answer: .unreachable)
    let manager = makeStreamingManager(lookup: lookup)

    _ = try await manager.serverFile(for: streamedChapter(.volumeBook(fileName: "01.mp3", position: 0, bookCount: 2)), forceRefresh: false)
    let second = try await manager.serverFile(for: streamedChapter(.volumeBook(fileName: "02.mp3", position: 1, bookCount: 2)), forceRefresh: false)

    XCTAssertEqual(second, .failure(.unavailable))
    XCTAssertEqual(lookup.calls, 1)
  }

  /// A volume's next file reuses the lookup, but not its token, which may have expired since: each file is
  /// read by the app, which asks for the headers by connection on every request
  @MainActor
  func testAStreamIsReadWithHeadersAskedForOnEachRequest() async throws {
    // Without a token nothing is sent: what's asked for is enough here
    let lookup = LookupStub(answer: .answered(twoFiles, on: absServer), headers: .sessionExpired)
    let manager = makeStreamingManager(lookup: lookup)

    for (index, name) in ["01.mp3", "02.mp3"].enumerated() {
      let source = try await manager.resolveSource(
        for: streamedChapter(.volumeBook(fileName: name, position: index, bookCount: 2)),
        forceRefresh: false
      )
      guard case .remoteFile(let reader) = source else { return XCTFail("the app reads it") }

      XCTAssertEqual(reader.url.absoluteString, "https://abs.example.com/api/items/li_1/file/\(index + 1)")
      for _ in 0..<2 {
        do {
          for try await _ in reader.read(from: 0) {}
          XCTFail("there's no token to read it with")
        } catch {
          XCTAssertEqual(error as? RemoteFileReader.Failure, .sessionExpired)
        }
      }
    }

    XCTAssertEqual(lookup.calls, 1)
    XCTAssertEqual(lookup.connectionIDs, ["c1"])
    XCTAssertEqual(lookup.headerRequests.map(\.connectionID), ["c1", "c1", "c1", "c1"])
    XCTAssertEqual(lookup.headerRequests.map(\.timeout), Array(repeating: ExternalStreamLookupTimeout.playback, count: 4))
  }

  /// A failed lookup reused for the item's next file needs no token: no refresh to wait out
  @MainActor
  func testAReusedFailedLookupAsksForNoHeaders() async throws {
    let lookup = LookupStub(answer: .unreachable)
    let manager = makeStreamingManager(lookup: lookup)

    _ = try? await manager.resolveSource(for: streamedChapter(.volumeBook(fileName: "01.mp3", position: 0, bookCount: 2)), forceRefresh: false)
    _ = try? await manager.resolveSource(for: streamedChapter(.volumeBook(fileName: "02.mp3", position: 1, bookCount: 2)), forceRefresh: false)

    XCTAssertEqual(lookup.calls, 1)
    XCTAssertTrue(lookup.headerRequests.isEmpty)
  }

  /// Jellyfin's URL is known up front: nothing to ask.
  @MainActor
  func testAJellyfinURLNeedsNoLookup() async throws {
    let lookup = LookupStub(answer: .answered([], on: absServer))
    let url = URL(string: "https://jelly.example.com/stream")!

    let result = try await makeStreamingManager(lookup: lookup).serverFile(for: streamedChapter(.item, externalURL: url), forceRefresh: false)

    XCTAssertEqual(result, .success(.init(url: url, connectionID: nil)))
    XCTAssertEqual(lookup.calls, 0)
  }

  @MainActor
  func testALookupThatDoesntServeTheBookSaysWhy() async throws {
    let cases: [(ExternalStreamFiles, Result<PlayerManager.ServerFile, PlayerManager.StreamFailure>)] = [
      (.sessionExpired(connectionID: "c1"), .failure(.sessionExpired(connectionID: "c1"))),
      (.unreachable, .failure(.unavailable)),
      (.failed, .failure(.unavailable)),
      // A multi-file item imported as one book: no file of its own
      (.answered(twoFiles, on: absServer), .failure(.unavailable)),
      (.answered([], on: absServer), .failure(.unavailable)),
    ]

    for (answer, expected) in cases {
      let result = try await makeStreamingManager(lookup: LookupStub(answer: answer))
        .serverFile(for: streamedChapter(.item), forceRefresh: false)
      XCTAssertEqual(result, expected, "\(answer)")
    }
  }

  /// A rejected token is its own failure: signing in again in Media Servers fixes it.
  func testAnExpiredSessionSaysToSignInAgain() {
    let failure = sut.playbackFailure(for: streamedChapter(.item), title: "t", message: nil, streamFailure: .sessionExpired(connectionID: "c1"))

    XCTAssertEqual(failure.reason, .sessionExpired)
    XCTAssertEqual(failure.phoneMessage, "playback_error_session_expired".localized)
    XCTAssertTrue(failure.canOfferMediaServers)
    XCTAssertEqual(failure.carPlayMessage, "carplay_session_expired_message".localized)
    XCTAssertEqual(failure.expiredConnectionID, "c1", "the phone's Sign In opens this connection's sign-in")
  }

  /// Its server was asked and didn't serve it, and nothing else could: there's no AVFoundation
  /// error to show, so the phone says what happened.
  func testAServerThatDidntServeTheBookSaysSo() {
    let failure = sut.playbackFailure(for: streamedChapter(.item), title: "t", message: nil, streamFailure: .unavailable)

    XCTAssertEqual(failure.reason, .streamUnavailable)
    XCTAssertEqual(failure.phoneMessage, "playback_error_server_unavailable".localized)
    XCTAssertTrue(failure.canOfferMediaServers)
    XCTAssertNil(failure.expiredConnectionID)
  }

  /// No saved server has the book's address, and one signed in to here has it: it plays from there, with that sign-in
  @MainActor
  func testABookFoundOnAnotherServerPlaysFromIt() async throws {
    let moved = ExternalStreamServer(connectionID: "moved", url: URL(string: "https://moved.example.com")!)
    let lookup = LookupStub(answer: .answered(twoFiles, on: moved), headers: .sessionExpired)
    let manager = makeStreamingManager(lookup: lookup)
    let chapter = streamedChapter(.volumeBook(fileName: "02.mp3", position: 1, bookCount: 2), server: nil)

    guard case .remoteFile(let reader) = try await manager.resolveSource(for: chapter, forceRefresh: false) else {
      return XCTFail("the app reads it")
    }
    XCTAssertEqual(reader.url.absoluteString, "https://moved.example.com/api/items/li_1/file/2")
    do { for try await _ in reader.read(from: 0) {} } catch {}
    XCTAssertEqual(lookup.headerRequests.map(\.connectionID), ["moved"])
    XCTAssertEqual(lookup.connectionIDs, [nil])
  }

  /// None of the servers signed in to has it: the alert names the one to add. One of them that couldn't tell may be the
  /// book's own, so that's what it says then
  @MainActor
  func testABookNoServerHasSaysWhichToAdd() async {
    let host = PlayableChapter.UnresolvedHost(provider: .audiobookshelf, hostId: "https://friend.example.com")
    for (answer, reason, message) in [
      (
        ExternalStreamFiles.missingServer, PlaybackFailure.Reason.missingConnection,
        String(format: "integration_error_missing_connection_address".localized, "AudiobookShelf", "https://friend.example.com")
      ),
      (.unreachable, .streamUnavailable, "playback_error_server_unavailable".localized),
      (.sessionExpired(connectionID: "mine"), .sessionExpired, "playback_error_session_expired".localized),
    ] {
      let presented = expectation(description: "the failure is presented")
      var failure: PlaybackFailure?
      let manager = makeStreamingManager(lookup: LookupStub(answer: answer)) {
        failure = $0
        presented.fulfill()
      }

      manager.loadChapterMetadata(streamedChapter(.item, server: nil, unresolvedHost: host), intent: .wantsToPlay(.user))
      await fulfillment(of: [presented], timeout: 5)

      XCTAssertEqual(failure?.reason, reason)
      XCTAssertEqual(failure?.phoneMessage?.lowercased(), message.lowercased())
      XCTAssertEqual(failure?.expiredConnectionID, reason == .sessionExpired ? "mine" : nil, "its Sign In opens that server's")
    }
  }

  /// Naming the server is advice to add it, and a tier that can't stream gains nothing from
  /// that: the phone keeps its usual copy, as the car does.
  func testAMissingConnectionIsNotNamedWithoutStreaming() {
    let unentitled = PlayerManager(
      libraryService: LibraryServiceProtocolMock(),
      playbackService: playbackServiceMock,
      syncService: SyncServiceProtocolMock(),
      speedService: SpeedServiceProtocolMock(),
      platform: TestPlayerPlatform(),
      widgetReloadService: WidgetReloadService(),
      hasStreamingEnabled: { false },
      presentFailure: { _ in }
    )

    let failure = unentitled.playbackFailure(
      for: makeUnplayableExternalChapter(
        host: .init(provider: .audiobookshelf, hostId: "https://abs.example.com")
      ),
      title: "t",
      message: "m"
    )

    XCTAssertEqual(failure.reason, .missingConnection)
    XCTAssertEqual(failure.phoneMessage, "m")
  }

  /// The gate that makes the entitlement enforceable at all: before it, the external branch
  /// had no check, so a row that outlived its subscription kept streaming.
  ///
  /// `syncService.isActive` is forced true only to make the diversion observable — in
  /// production it implies an active pro/lite, which implies streaming access, so the two can
  /// never disagree this way. What is being pinned is that the external branch is skipped.
  @MainActor
  func testAnUnentitledUserDoesNotStreamAnExternalChapter() async throws {
    streamingEnabled = false
    syncServiceMock.isActive = true
    // Fail the presign through the CLOSURE, not `ThrowableError`: the generated mock throws
    // before it increments its call count, which would make the assertion below unfalsifiable.
    // `RemoteFileURL` is decode-only, so returning a stub response isn't an option.
    syncServiceMock.getRemoteFileURLsOfForTypeClosure = { _, _, _ in
      throw BookPlayerError.cancelledTask
    }
    let chapter = PlayableChapter(
      title: "test chapter",
      author: "test author",
      start: 0,
      duration: 100,
      relativePath: "no-such-file.m4b",
      remoteURL: nil,
      externalURL: URL(string: "https://jelly.example.com/stream"),
      index: 1
    )

    _ = try? await sut.resolveSource(for: chapter, forceRefresh: false)

    XCTAssertEqual(
      syncServiceMock.getRemoteFileURLsOfForTypeCallsCount,
      1,
      "without streaming access the external branch is skipped, so the load falls through it"
    )
  }

  /// Branch order in `resolveSource`: a media-server chapter streams from its own URL even
  /// when the caller forces a refresh. Inverting the external and cloud branches would send
  /// a Jellyfin/ABS book to the S3 presign endpoint, which has nothing to hand back for it.
  @MainActor
  func testForcedRefreshKeepsAnExternalChapterOnItsStreamURL() async throws {
    syncServiceMock.isActive = true
    let chapter = PlayableChapter(
      title: "test chapter",
      author: "test author",
      start: 0,
      duration: 100,
      relativePath: "no-such-file.m4b",
      remoteURL: URL(string: "https://s3.example.com/presigned"),
      externalURL: URL(string: "https://jelly.example.com/stream"),
      index: 1
    )

    _ = try await sut.resolveSource(for: chapter, forceRefresh: true)

    XCTAssertEqual(
      syncServiceMock.getRemoteFileURLsOfForTypeCallsCount,
      0,
      "the cloud presign path must never be consulted for a chapter that has a stream URL"
    )
  }

  func testUpdatingEmptyNowPlayingBookTime() {
    self.sut.setNowPlayingBookTime()

    XCTAssertNil(self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate])
    XCTAssertNil(self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime])
    XCTAssertNil(self.sut.nowPlayingInfo[MPMediaItemPropertyPlaybackDuration])
    XCTAssertNil(self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackProgress])
  }

  func testUpdatingGlobalNowPlayingBookTime() {
    // playback speed shouldn't affect duration time set
    self.sut.setSpeed(2)
    // mocked playable item
    let playableItem = generatePlayableItem()
    playableItem.currentTime = 20

    self.sut.currentItem = playableItem
    self.sut.setNowPlayingBookTime()

    XCTAssertTrue((self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] as? Double) == 1)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double) == 20)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] as? Double) == 100)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackProgress] as? Double) == 0.2)
  }

  func testUpdatingGlobalRemainingNowPlayingBookTime() {
    // playback speed should affect duration time set
    self.sut.setSpeed(2)
    UserDefaults.sharedDefaults.set(true, forKey: Constants.UserDefaults.remainingTimeEnabled)
    // mocked playable item
    let playableItem = generatePlayableItem()
    playableItem.currentTime = 20

    self.sut.currentItem = playableItem
    self.sut.setNowPlayingBookTime()

    XCTAssertTrue((self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] as? Double) == 1)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double) == 20)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] as? Double) == 60)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackProgress] as? Double) == 0.2)
  }

  func testUpdatingChapterNowPlayingBookTime() {
    // playback speed shouldn't affect duration time set
    self.sut.setSpeed(2)
    UserDefaults.sharedDefaults.set(true, forKey: Constants.UserDefaults.chapterContextEnabled)
    // mocked playable item
    let playableItem = generatePlayableItem()
    playableItem.currentTime = 10

    self.sut.currentItem = playableItem
    self.sut.setNowPlayingBookTime()

    XCTAssertTrue((self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] as? Double) == 1)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double) == 10)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] as? Double) == 50)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackProgress] as? Double) == 0.20)
  }

  func testUpdatingChapterRemainingNowPlayingBookTime() {
    // playback speed should affect duration time set
    self.sut.setSpeed(2)
    UserDefaults.sharedDefaults.set(true, forKey: Constants.UserDefaults.remainingTimeEnabled)
    UserDefaults.sharedDefaults.set(true, forKey: Constants.UserDefaults.chapterContextEnabled)
    // mocked playable item
    let playableItem = generatePlayableItem()
    playableItem.currentTime = 10

    self.sut.currentItem = playableItem
    self.sut.setNowPlayingBookTime()

    XCTAssertTrue((self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] as? Double) == 1)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double) == 10)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] as? Double) == 30)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackProgress] as? Double) == 0.20)
  }

  func testUpdatingEmptyNowPlayingBookTitle() {
    let playableItem = generatePlayableItem()
    let chapter = playableItem.chapters.first!

    self.sut.setNowPlayingBookTitle(chapter: chapter)

    XCTAssertNil(self.sut.nowPlayingInfo[MPMediaItemPropertyTitle])
    XCTAssertNil(self.sut.nowPlayingInfo[MPMediaItemPropertyArtist])
    XCTAssertNil(self.sut.nowPlayingInfo[MPMediaItemPropertyAlbumTitle])
  }

  func testUpdatingNowPlayingBookTitle() {
    let playableItem = generatePlayableItem()
    let chapter = playableItem.chapters.first!

    self.sut.currentItem = playableItem
    self.sut.setNowPlayingBookTitle(chapter: chapter)

    XCTAssertTrue((self.sut.nowPlayingInfo[MPMediaItemPropertyTitle] as? String) == chapter.title)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPMediaItemPropertyArtist] as? String) == playableItem.title)
    XCTAssertTrue((self.sut.nowPlayingInfo[MPMediaItemPropertyAlbumTitle] as? String) == playableItem.author)
  }

  // MARK: - skipToPreviousChapter

  func testSkipToPreviousChapterMidChapterRestartsCurrentChapter() {
    let item = generateChapteredItem()
    item.currentChapter = item.chapters[1]  // chapter 2, starts at 51
    item.currentTime = 100  // well past the start threshold
    sut.currentItem = item

    sut.skipToPreviousChapter()

    // Restarts the current chapter (seeks to its start) rather than stepping back
    XCTAssertEqual(sut.currentItem?.currentChapter?.index, 2)
    XCTAssertEqual(sut.currentItem?.currentTime ?? 0, 51.1, accuracy: 0.0001)
    XCTAssertEqual(playbackServiceMock.getPlayableItemBeforeParentFolderCallsCount, 0)
  }

  func testSkipToPreviousChapterNearStartStepsToPreviousChapter() {
    let item = generateChapteredItem()
    item.currentChapter = item.chapters[1]  // chapter 2, starts at 51
    item.currentTime = 52  // within the start threshold
    sut.currentItem = item

    sut.skipToPreviousChapter()

    // Steps back to the previous chapter's start
    XCTAssertEqual(sut.currentItem?.currentChapter?.index, 1)
    XCTAssertEqual(sut.currentItem?.currentTime ?? -1, 0.1, accuracy: 0.0001)
    XCTAssertEqual(playbackServiceMock.getPlayableItemBeforeParentFolderCallsCount, 0)
  }

  func testSkipToPreviousChapterFirstChapterMidChapterRestartsInstead() {
    let item = generateChapteredItem()
    item.currentChapter = item.chapters[0]  // chapter 1, starts at 0
    item.currentTime = 30  // mid-chapter, past the threshold
    sut.currentItem = item

    sut.skipToPreviousChapter()

    // Restarts chapter 1 (seeks to its start) instead of jumping to the previous item
    XCTAssertEqual(sut.currentItem?.currentChapter?.index, 1)
    XCTAssertEqual(sut.currentItem?.currentTime ?? -1, 0.1, accuracy: 0.0001)
    XCTAssertEqual(playbackServiceMock.getPlayableItemBeforeParentFolderCallsCount, 0)
  }

  func testSkipToPreviousChapterFirstChapterNearStartPlaysPreviousItem() {
    let item = generateChapteredItem()
    item.currentChapter = item.chapters[0]  // chapter 1, starts at 0
    item.currentTime = 1  // within the start threshold, no previous chapter
    sut.currentItem = item

    sut.skipToPreviousChapter()

    // Falls back to the previous item without seeking within the current one
    XCTAssertEqual(playbackServiceMock.getPlayableItemBeforeParentFolderCallsCount, 1)
    XCTAssertEqual(sut.currentItem?.currentTime ?? -1, 1, accuracy: 0.0001)
  }

  // MARK: - Seeks in flight

  /// A chapter long enough to sit past `PlayerTimeSample`'s file-start threshold, loaded and ready, with
  /// playback `currentTime` into it. Its seeks land when the test says so
  private func installLongChapterItem(currentTime: TimeInterval) -> ControlledPlayer {
    let player = ControlledPlayer()
    player.landsSeeksImmediately = false
    syncServiceMock.isActive = false
    sut = makeManager(engine: AVPlayerEngine(
      makePlayer: { player },
      makePlayerItem: { asset in
        let item = ControlledPlayerItem(asset: asset)
        item.become(.readyToPlay)
        return item
      }
    ))

    let chapter = PlayableChapter(
      title: "chapter 1",
      author: "author",
      start: 0,
      duration: 600,
      relativePath: "",
      remoteURL: nil,
      externalURL: nil,
      index: 1
    )
    let book = PlayableItem(
      title: "test book",
      author: "test author",
      chapters: [chapter],
      currentTime: 0,
      duration: 600,
      relativePath: "",
      uuid: "LEGACY_UUID",
      parentFolder: nil,
      percentCompleted: 10,
      lastPlayDate: nil,
      isFinished: false,
      isBoundBook: false
    )

    /// Loaded at the start, so the load itself doesn't seek
    let loaded = expectation(forNotification: .bookReady, object: nil)
    sut.load(book, intent: .idle)
    wait(for: [loaded], timeout: 1)
    /// The item's ready status reaches the manager on main
    drainMainQueue()

    book.currentTime = currentTime
    player.reportedTime = currentTime
    return player
  }

  private func drainMainQueue() {
    let drained = expectation(description: "main queue drained")
    DispatchQueue.main.async { drained.fulfill() }
    wait(for: [drained], timeout: 1)
  }

  /// GH #1641, #1664: the periodic observer fires while the seek is in flight and reads the old
  /// position. Recording it made the landing at the file start look like the player moved alone.
  func testRestartingAChapterSurvivesATickFromBeforeTheSeekLands() {
    let player = installLongChapterItem(currentTime: 120)

    sut.skipToPreviousChapter()
    sut.updateTime()
    player.finishSeek()
    drainMainQueue()
    /// Inside `PlayerTimeSample`'s file-start window: against the old position this reading is the
    /// snap-back that triggers the recovery, and `jumpTo` already wrote 0.1, so 0.3 shows it was accepted
    player.reportedTime = 0.3
    sut.updateTime()

    XCTAssertEqual(player.seekTargets.count, 1)
    XCTAssertEqual(player.seekTargets.first ?? -1, 0.1, accuracy: 0.0001)
    XCTAssertEqual(sut.currentItem?.currentTime ?? -1, 0.3, accuracy: 0.0001)
  }

  /// Paused, the player's only tick for a seek arrives before it lands, so the landing has to publish
  /// the position itself, or the player screen and Now Playing keep the old one
  func testALandedSeekPublishesThePositionWithoutWaitingForATick() {
    let player = installLongChapterItem(currentTime: 120)

    sut.jumpTo(300, recordBookmark: false)
    sut.updateTime()
    let published = expectation(forNotification: .bookPlaying, object: nil)
    player.finishSeek()

    wait(for: [published], timeout: 1)
    XCTAssertEqual(sut.currentItem?.currentTime ?? -1, 300, accuracy: 0.0001)
  }

  func testATickBeforeASeekLandsDoesNotRecordTheOldPosition() {
    let player = installLongChapterItem(currentTime: 120)

    sut.jumpTo(300, recordBookmark: false)
    sut.updateTime()

    XCTAssertEqual(sut.currentItem?.currentTime ?? -1, 300, accuracy: 0.0001)
    player.finishSeek()
    drainMainQueue()
    player.reportedTime = 301
    sut.updateTime()

    XCTAssertEqual(sut.currentItem?.currentTime ?? -1, 301, accuracy: 0.0001)
  }

  func testOnlyTheLatestSeekEndsTheWait() {
    let player = installLongChapterItem(currentTime: 120)

    sut.jumpTo(300, recordBookmark: false)
    sut.jumpTo(300, recordBookmark: false)
    // AVPlayer finishes a superseded seek first
    player.finishSeek(finished: false)
    drainMainQueue()
    sut.updateTime()

    XCTAssertEqual(sut.currentItem?.currentTime ?? -1, 300, accuracy: 0.0001)
  }

  func testAnInterruptedSeekStillResumesTracking() {
    let player = installLongChapterItem(currentTime: 120)

    sut.jumpTo(300, recordBookmark: false)
    // A seek outside of PlayerManager, like Picture in Picture's skip back, took over
    player.finishSeek(finished: false)
    drainMainQueue()
    player.reportedTime = 280
    sut.updateTime()

    XCTAssertEqual(sut.currentItem?.currentTime ?? -1, 280, accuracy: 0.0001)
  }
}
