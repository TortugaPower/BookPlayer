//
//  SkipRemoteCommandsTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import MediaPlayer
import XCTest

@testable import BookPlayer
@testable import BookPlayerKit

/// The amounts are the ones real presses and Siri sent on a device (iOS 27.3)
@MainActor
final class SkipRemoteCommandsTests: XCTestCase {
  private let settings = [Constants.UserDefaults.forwardInterval, Constants.UserDefaults.rewindInterval]
  private var saved: [String: Any] = [:]
  private var player: PlayerManagerProtocolMock!
  private var sut: SkipRemoteCommands!

  override func setUp() async throws {
    try await super.setUp()
    for key in settings {
      saved[key] = UserDefaults.standard.object(forKey: key)
      UserDefaults.standard.set(45, forKey: key)
    }
    player = PlayerManagerProtocolMock()
    sut = SkipRemoteCommands { [unowned self] in self.player }
  }

  override func tearDown() async throws {
    for key in settings {
      UserDefaults.standard.set(saved[key], forKey: key)
    }
    saved = [:]
    sut = nil
    player = nil
    try await super.tearDown()
  }

  /// The system's button sends the interval in Settings
  func testAPressIsASkipButton() {
    XCTAssertEqual(sut.skipForward(45), .success)
    XCTAssertEqual(sut.skipBackward(45), .success)

    XCTAssertEqual(player.forwardCallsCount, 1)
    XCTAssertEqual(player.rewindCallsCount, 1)
    XCTAssertFalse(player.skipByCalled)
  }

  /// "Skip forward 10 minutes", "rewind 10 minutes", and a plain "skip forward", which Siri sends as 15 s
  func testAnAmountSaidToSiriIsExact() {
    XCTAssertEqual(sut.skipForward(600), .success)
    XCTAssertEqual(sut.skipBackward(600), .success)
    XCTAssertEqual(sut.skipForward(15), .success)

    XCTAssertEqual(player.skipByReceivedInvocations, [600, -600, 15])
    XCTAssertFalse(player.forwardCalled)
    XCTAssertFalse(player.rewindCalled)
  }

  func testACommandFailsWithoutAPlayer() {
    let sut = SkipRemoteCommands { nil }

    XCTAssertEqual(sut.skipForward(45), .commandFailed)
  }

  /// A new interval in Settings reaches the system's button at once, which must keep sending it: an old one would
  /// read as an amount said to Siri
  func testTheSystemsButtonsFollowSettings() async {
    let center = MPRemoteCommandCenter.shared()

    UserDefaults.standard.set(90, forKey: Constants.UserDefaults.forwardInterval)
    UserDefaults.standard.set(20, forKey: Constants.UserDefaults.rewindInterval)
    await waitUntil("the buttons follow") {
      center.skipForwardCommand.preferredIntervals == [90] && center.skipBackwardCommand.preferredIntervals == [20]
    }

    UserDefaults.standard.set(Constants.SkipInterval.chapterSkipValue, forKey: Constants.UserDefaults.forwardInterval)
    await waitUntil("a chapter button turns the skip off") { !center.skipForwardCommand.isEnabled }

    /// Never picked: the player's default, not the empty setting's 0
    UserDefaults.standard.removeObject(forKey: Constants.UserDefaults.forwardInterval)
    await waitUntil("the default comes back") {
      center.skipForwardCommand.isEnabled && center.skipForwardCommand.preferredIntervals == [30]
    }
  }

  private func waitUntil(
    _ what: String,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () -> Bool
  ) async {
    let deadline = Date().addingTimeInterval(2)
    while !condition() {
      guard Date() < deadline else {
        XCTFail("Timed out waiting until \(what)", file: file, line: line)
        return
      }
      try? await Task.sleep(nanoseconds: 5_000_000)
    }
  }
}
