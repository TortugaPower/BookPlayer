//
//  PhoneWatchConnectivityServiceTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import CoreData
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
  private var originalMigrationContext: NSManagedObjectContext?
  private var originalCoordinators = [(scene: SceneDelegate, coordinator: LoadingCoordinator)]()

  override func setUp() async throws {
    try await super.setUp()
    originalServices = try await AppServices.shared.awaitCoreServices()
    originalMigrationContext = MigrationPlan.injectedCoreDataContext

    let scenes = UIApplication.shared.connectedScenes.compactMap { $0.delegate as? SceneDelegate }
    originalCoordinators = scenes.map { ($0, $0.coordinator) }
    for scene in scenes {
      scene.coordinator = LoadingCoordinator(flow: .pushFlow(navigationController: UINavigationController()))
    }

    AppServices.shared.coreServices = nil
  }

  override func tearDown() async throws {
    AppServices.shared.coreServices?.playerManager.stop()
    AppServices.shared.coreServices = originalServices
    MigrationPlan.injectedCoreDataContext = originalMigrationContext
    originalCoordinators.forEach { $0.scene.coordinator = $0.coordinator }
    try await super.tearDown()
  }

  func testTheWatchIsListenedToAsSoonAsTheServicesExist() {
    let services = makeServices()

    XCTAssertTrue(services.watchService.didStartSession)
  }

  func testPlayLoadsTheBook() async throws {
    XCTAssertNil(AppDelegate.shared?.activeSceneDelegate?.mainCoordinator)
    let services = makeServices()
    let book = StubFactory.book(dataManager: services.dataManager, title: "Watch play test", duration: 100)
    let relativePath = try XCTUnwrap(book.relativePath)
    let fileURL = DataManager.getProcessedFolderURL().appendingPathComponent(relativePath)
    defer { try? FileManager.default.removeItem(at: fileURL) }
    services.libraryService.getLibrary().addToItems(book)
    services.dataManager.saveContext()

    ActionParserService.handleAction(
      Action(command: .play, parameters: [URLQueryItem(name: "identifier", value: relativePath)])
    )

    for _ in 0..<100 where services.libraryService.getLibraryLastItem() == nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(services.libraryService.getLibraryLastItem()?.relativePath, relativePath)
  }

  private func makeServices() -> CoreServices {
    AppServices.shared.createCoreServicesIfNeeded(from: CoreDataStack(testPath: "/dev/null"))
  }
}
