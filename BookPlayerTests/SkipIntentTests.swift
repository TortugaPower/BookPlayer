//
//  SkipIntentTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation
import XCTest

@testable import BookPlayer
@testable import BookPlayerKit

/// The interval asked for in Siri or Shortcuts is exact: it isn't cut short at the chapter's limits
@MainActor
final class SkipIntentTests: XCTestCase {
  private var playerManager: PlayerManager!

  override func setUp() async throws {
    try await super.setUp()
    playerManager = try await AppServices.shared.awaitCoreServices().playerManager
  }

  override func tearDown() async throws {
    playerManager?.stop()
    playerManager = nil
    try await super.tearDown()
  }

  func testSkipForwardGoesPastTheChapterEnd() async throws {
    playerManager.currentItem = makeBook(currentTime: 30)

    var intent = CustomSkipForwardIntent()
    intent.interval = Measurement(value: 2, unit: .minutes)
    _ = try await intent.perform()

    XCTAssertEqual(try XCTUnwrap(playerManager.currentItem).currentTime, 150, accuracy: 0.001)
    XCTAssertEqual(playerManager.currentItem?.currentChapter.index, 3)
  }

  func testSkipForwardStopsAtTheBookEnd() async throws {
    playerManager.currentItem = makeBook(currentTime: 30)

    var intent = CustomSkipForwardIntent()
    intent.interval = Measurement(value: 2, unit: .hours)
    _ = try await intent.perform()

    XCTAssertEqual(try XCTUnwrap(playerManager.currentItem).currentTime, 180, accuracy: 0.001)
  }

  func testRewindGoesPastTheChapterStart() async throws {
    playerManager.currentItem = makeBook(currentTime: 150)

    var intent = CustomRewindIntent()
    intent.interval = Measurement(value: 2, unit: .minutes)
    _ = try await intent.perform()

    XCTAssertEqual(try XCTUnwrap(playerManager.currentItem).currentTime, 30, accuracy: 0.001)
    XCTAssertEqual(playerManager.currentItem?.currentChapter.index, 1)
  }

  /// Three one-minute chapters
  private func makeBook(currentTime: TimeInterval) -> PlayableItem {
    let chapters = (0..<3).map { offset in
      PlayableChapter(
        title: "chapter \(offset + 1)",
        author: "author",
        start: TimeInterval(offset * 60),
        duration: 60,
        relativePath: "skip-intent-test.m4b",
        remoteURL: nil,
        externalURL: nil,
        index: Int16(offset + 1)
      )
    }
    let item = PlayableItem(
      title: "test book",
      author: "author",
      chapters: chapters,
      currentTime: currentTime,
      duration: 180,
      relativePath: "skip-intent-test.m4b",
      uuid: "SKIP_INTENT_TEST",
      parentFolder: nil,
      percentCompleted: 0,
      lastPlayDate: nil,
      isFinished: false,
      isBoundBook: false
    )
    item.currentChapter = chapters[Int(currentTime) / 60]
    return item
  }
}
