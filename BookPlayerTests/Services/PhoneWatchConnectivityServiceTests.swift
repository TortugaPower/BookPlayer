//
//  PhoneWatchConnectivityServiceTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Combine
import WatchConnectivity
import XCTest

@testable import BookPlayer
@testable import BookPlayerKit

/// WatchConnectivity calls the service on a queue of its own, while the library it reads for the
/// watch lives on the main actor (BOOKPLAYER-13KS, -13KB, -13GR crashed reading it off main)
@MainActor
final class PhoneWatchConnectivityServiceTests: XCTestCase {
  /// What the callbacks saw, written from whichever thread they ran on
  private final class Recorder: @unchecked Sendable {
    var readTheLibraryOnMain: Bool?
    var reply: Data?
  }

  func testTheWatchsRefreshReadsTheLibraryOnMainAndReplies() async throws {
    let recorder = Recorder()
    let libraryService = LibraryServiceProtocolMock()
    libraryService.getLastPlayedItemsLimitClosure = { _ in
      recorder.readTheLibraryOnMain = Thread.isMainThread
      return []
    }
    let playerManager = PlayerManagerProtocolMock()
    playerManager.currentSpeed = 1
    let sut = PhoneWatchConnectivityService(
      libraryService: libraryService,
      playbackService: PlaybackServiceProtocolMock(),
      playerManager: playerManager
    )
    /// As the watch sends it
    let request = try JSONEncoder().encode(["command": Command.refresh.rawValue])
    let replied = expectation(description: "the watch gets its context")

    DispatchQueue.global().async {
      sut.session(WCSession.default, didReceiveMessageData: request) { data in
        recorder.reply = data
        replied.fulfill()
      }
    }

    await fulfillment(of: [replied], timeout: 2)
    XCTAssertEqual(recorder.readTheLibraryOnMain, true)
    let reply = try XCTUnwrap(recorder.reply)
    XCTAssertEqual(try JSONDecoder().decode(WatchApplicationContext.self, from: reply).rate, 1)
  }
}

// MARK: - iPhone app closed

/// A watch message launches a closed iPhone app in the background, where no main screen is ever shown
@MainActor
final class WatchCommandWithoutMainScreenTests: XCTestCase {
  private var originalServices: CoreServices!
  private var originalCoordinators = [(scene: SceneDelegate, coordinator: LoadingCoordinator)]()

  override func setUp() async throws {
    try await super.setUp()
    originalServices = try await AppServices.shared.awaitCoreServices()

    let scenes = UIApplication.shared.connectedScenes.compactMap { $0.delegate as? SceneDelegate }
    originalCoordinators = scenes.map { ($0, $0.coordinator) }
    for scene in scenes {
      scene.coordinator = LoadingCoordinator(flow: .pushFlow(navigationController: UINavigationController()))
    }

    AppServices.shared.coreServices = nil
    UserDefaults.standard.removeObject(forKey: Constants.UserActivityPlayback)
  }

  override func tearDown() async throws {
    AppServices.shared.coreServices?.playerManager.stop()
    AppServices.shared.coreServices = originalServices
    originalServices.watchService.startSession()
    originalCoordinators.forEach { $0.scene.coordinator = $0.coordinator }
    UserDefaults.standard.removeObject(forKey: Constants.UserActivityPlayback)
    try await super.tearDown()
  }

  func testTheWatchIsListenedToAsSoonAsTheServicesExist() {
    let services = makeServices()

    XCTAssertTrue(WCSession.default.delegate === services.watchService)
  }

  func testPlayPlaysTheBookTheWatchNames() async throws {
    XCTAssertNil(AppDelegate.shared?.activeSceneDelegate?.mainCoordinator)
    let services = makeServices()
    try insertBook(titled: "Watch play test, last", in: services, isLast: true)
    let named = try insertBook(titled: "Watch play test, named", in: services)

    await playFromTheWatch(["command": "play", "identifier": named], in: services)

    XCTAssertEqual(services.playerManager.currentItem?.relativePath, named)
  }

  func testPlayWithoutABookPlaysTheLastOne() async throws {
    let services = makeServices()
    let last = try insertBook(titled: "Watch play test, last", in: services, isLast: true)

    await playFromTheWatch(["command": "play"], in: services)

    XCTAssertEqual(services.playerManager.currentItem?.relativePath, last)
  }

  /// Left set, a later launch of the app would start playing by itself
  func testPlayWithNoBookToPlayIsNotKeptForALaterLaunch() {
    _ = makeServices()

    ActionParserService.handleAction(Action(command: .play))

    XCTAssertFalse(UserDefaults.standard.bool(forKey: Constants.UserActivityPlayback))
  }

  // MARK: - Helpers

  private func makeServices() -> CoreServices {
    let services = AppServices.shared.createCoreServicesIfNeeded(from: CoreDataStack(testPath: "/dev/null"))
    _ = services.libraryService.getLibrary()
    return services
  }

  @discardableResult
  private func insertBook(titled title: String, in services: CoreServices, isLast: Bool = false) throws -> String {
    let book = StubFactory.book(dataManager: services.dataManager, title: title, duration: 100)
    let relativePath = try XCTUnwrap(book.relativePath)
    addTeardownBlock {
      try? FileManager.default.removeItem(at: DataManager.getProcessedFolderURL().appendingPathComponent(relativePath))
    }
    services.libraryService.getLibrary().addToItems(book)
    services.dataManager.saveContext()
    if isLast {
      services.libraryService.setLibraryLastBook(with: relativePath)
    }
    return relativePath
  }

  /// Sends the message as WatchConnectivity does, on a queue of its own, and waits until the player is asked to play
  private func playFromTheWatch(_ message: [String: String], in services: CoreServices) async {
    let asked = expectation(description: "the player is asked to play, not only loaded")
    let subscription = services.playerManager.isPlayingPublisher().first { $0 }.sink { _ in asked.fulfill() }
    let watchService = services.watchService
    DispatchQueue.global().async {
      watchService.session(WCSession.default, didReceiveMessage: message)
    }

    await fulfillment(of: [asked], timeout: 5)
    subscription.cancel()
  }
}
