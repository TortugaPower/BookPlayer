//
//  PlayerManagerCharacterizationTests.swift
//  BookPlayerTests
//
//  Created by Gianni Carlo on 11/8/26.
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import AVFoundation
import Combine
import CoreData
import Foundation
import XCTest

@testable import BookPlayer
@testable import BookPlayerKit

/// Pins how `PlayerManager` loads and plays today, so the state-machine rework refactors against a
/// green baseline. The player and its items are `ControlledPlayer` and `ControlledPlayerItem`:
/// nothing loads media, and each test moves an item's status by hand.
///
/// A known bug isn't encoded as expected behaviour: its test asserts the right behaviour inside
/// `XCTExpectFailure`, so the fix fails that expectation and asks for it to be removed. Every test
/// also ends with each item's `status` observer added and removed in pairs (see `tearDown`).
@MainActor
final class PlayerManagerCharacterizationTests: XCTestCase {
  private var libraryService: LibraryServiceProtocolMock!
  private var playbackService: PlaybackServiceProtocolMock!
  private var coreDataStack: CoreDataStack!
  private var players: [ControlledPlayer] = []
  private var items: [ControlledPlayerItem] = []
  private var failures: [PlaybackFailure] = []
  /// The platform of the manager made last
  private var platform: TestPlayerPlatform!
  private var savedDefaults: [String: Any] = [:]
  private var sut: PlayerManager!

  /// The player `PlayerManager` holds now: a media-services reset makes a new one
  private var player: ControlledPlayer { players[players.count - 1] }

  /// Settings on the play path that tests turn on, restored after each test
  private let touchedDefaults = [
    Constants.UserDefaults.smartRewindEnabled,
    Constants.UserDefaults.autoTimerEnabled,
    Constants.UserDefaults.lastEnabledTimer,
    Constants.UserDefaults.forwardInterval,
    Constants.UserDefaults.rewindInterval,
    /// Armed when a book finishes
    Constants.UserDefaults.pendingReviewPrompt,
  ]

  override func setUpWithError() throws {
    try super.setUpWithError()
    for key in touchedDefaults {
      if let value = UserDefaults.standard.object(forKey: key) {
        savedDefaults[key] = value
      }
      UserDefaults.standard.removeObject(forKey: key)
    }

    coreDataStack = CoreDataStack(testPath: "/dev/null")
    let context = coreDataStack.managedContext
    /// By entity name: each test loads the model again, so a lookup by class finds several matches
    let recordEntity = try XCTUnwrap(NSEntityDescription.entity(forEntityName: "PlaybackRecord", in: context))
    libraryService = LibraryServiceProtocolMock()
    libraryService.getCurrentPlaybackRecordReturnValue = PlaybackRecord(entity: recordEntity, insertInto: context)
    playbackService = PlaybackServiceProtocolMock()
    /// Mirrors production, which moves the playhead and stamps the play date Smart Rewind reads
    playbackService.updatePlaybackTimeItemTimeClosure = { item, time in
      item.currentTime = time
      item.lastPlayDate = Date()
    }
    playbackService.getNextChapterFromAfterClosure = { item, chapter in
      item.chapters.first { $0.index == chapter.index + 1 }
    }
    sut = makeManager()
  }

  /// A manager on `ControlledPlayer`s, whose items `makeItem` makes
  private func makeManager(
    makeItem: @escaping (AVURLAsset) -> ControlledPlayerItem = { ControlledPlayerItem(asset: $0) },
    streamLookup: ExternalStreamLooking = AudiobookShelfStreamLookup(),
    syncService: SyncServiceProtocolMock? = nil
  ) -> PlayerManager {
    let inactiveSync = SyncServiceProtocolMock()
    inactiveSync.isActive = false
    let speedService = SpeedServiceProtocolMock()
    speedService.getSpeedRelativePathReturnValue = 1
    let platform = TestPlayerPlatform()
    self.platform = platform

    return PlayerManager(
      libraryService: libraryService,
      playbackService: playbackService,
      syncService: syncService ?? inactiveSync,
      speedService: speedService,
      platform: platform,
      widgetReloadService: WidgetReloadService(),
      hasStreamingEnabled: { true },
      presentFailure: { [unowned self] in self.failures.append($0) },
      streamLookup: streamLookup,
      engine: AVPlayerEngine(
        makePlayer: { [unowned self] in
          let player = ControlledPlayer()
          self.players.append(player)
          return player
        },
        makePlayerItem: { [unowned self] asset in
          let item = makeItem(asset)
          self.items.append(item)
          return item
        }
      )
    )
  }

  override func tearDown() {
    sut.stop()

    /// Scenario 13: whatever the test did, the `status` observer was added and removed in pairs
    for (index, item) in items.enumerated() {
      XCTAssertEqual(
        item.statusObserverAdds,
        item.statusObserverRemoves,
        "item \(index) was left with its status observer registered"
      )
      XCTAssertEqual(
        item.unbalancedRemoves,
        0,
        "item \(index) had an observer removed that was never added, which crashes in production"
      )
    }
    for (index, player) in players.enumerated() {
      XCTAssertEqual(
        player.unknownTimeObserverRemovals,
        0,
        "player \(index) was asked to remove a time observer it never added, which raises in production"
      )
    }

    SleepTimer.shared.setTimer(.off)
    for key in touchedDefaults {
      if let value = savedDefaults[key] {
        UserDefaults.standard.set(value, forKey: key)
      } else {
        UserDefaults.standard.removeObject(forKey: key)
      }
    }

    sut = nil
    platform = nil
    players = []
    items = []
    failures = []
    savedDefaults = [:]
    super.tearDown()
  }

  // MARK: - 1–5: loading and queued playback

  /// Scenario 1
  func testALoadWithAutoplayPlaysOnceTheItemIsReady() async throws {
    let item = try await loadUntilInPlayer(singleFileBook(), intent: .wantsToPlay(.user))

    XCTAssertTrue(item.isStatusObserved)
    XCTAssertTrue(player.playCalls.isEmpty, "nothing plays before the item is ready")

    item.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }
    await settle()

    XCTAssertEqual(player.playCalls, [1])
    XCTAssertFalse(item.isStatusObserved, "the observer goes once the item is ready")
  }

  /// Scenario 2: the last book, loaded silently at launch
  func testALaunchPreloadRestoresThePositionWithoutPlaying() async throws {
    let item = try await loadUntilInPlayer(singleFileBook(currentTime: 30), intent: .idle)

    XCTAssertEqual(player.seekTargets, [30])

    item.become(.readyToPlay)
    await settle()

    XCTAssertTrue(player.playCalls.isEmpty)
  }

  /// Scenario 3: play pressed while the item is still loading
  func testPlayPressedDuringALoadStartsOnceTheItemIsReady() async throws {
    let item = try await loadUntilInPlayer(singleFileBook(), intent: .idle)

    sut.play()
    await settle()
    XCTAssertTrue(player.playCalls.isEmpty, "it waits for the item")

    item.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }
    await settle()

    XCTAssertEqual(player.playCalls.count, 1)
  }

  /// Scenario 4
  func testPausingDuringALoadKeepsItSilentOnceReady() async throws {
    let item = try await loadUntilInPlayer(singleFileBook(), intent: .wantsToPlay(.user))

    sut.pause()
    item.become(.readyToPlay)
    await settle()

    XCTAssertTrue(player.playCalls.isEmpty)
    XCTAssertFalse(item.isStatusObserved)
  }

  /// Scenario 5
  func testASecondLoadSupersedesTheFirst() async throws {
    let first = try await loadUntilInPlayer(singleFileBook("first.m4b"), intent: .wantsToPlay(.user))
    let second = try await loadUntilInPlayer(singleFileBook("second.m4b"), intent: .wantsToPlay(.user))

    XCTAssertFalse(first.isStatusObserved)
    first.become(.readyToPlay)
    await settle()
    XCTAssertTrue(player.playCalls.isEmpty, "the superseded item can't start playback")

    second.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }
    await settle()

    XCTAssertEqual(player.playCalls.count, 1)
    XCTAssertTrue(player.currentItem === second)
  }

  // MARK: - 6–7: failed items

  /// Scenario 6
  func testAnUnavailableFileIsReloadedOnceThenReported() async throws {
    let unavailable = NSError(domain: NSURLErrorDomain, code: NSURLErrorResourceUnavailable)
    let first = try await loadUntilInPlayer(singleFileBook(), intent: .wantsToPlay(.user))

    first.become(.failed, error: unavailable)
    let second = try await nextItemInPlayer(after: 1)
    await settle()
    XCTAssertTrue(failures.isEmpty, "the first failure reloads silently")

    second.become(.failed, error: unavailable)
    await waitUntil("the failure is reported") { !self.failures.isEmpty }
    await settle()

    XCTAssertEqual(failures.count, 1)
    XCTAssertEqual(items.count, 2, "only one reload")
    XCTAssertTrue(player.playCalls.isEmpty)
  }

  /// Scenario 7: a media-server stream
  func testAFailedStreamIsRetriedOnceThenReported() async throws {
    let timedOut = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
    let first = try await loadUntilInPlayer(streamedBook(), intent: .wantsToPlay(.user))

    first.become(.failed, error: timedOut)
    let second = try await nextItemInPlayer(after: 1)
    await settle()
    XCTAssertTrue(failures.isEmpty, "the first failure retries silently")

    second.become(.failed, error: timedOut)
    await waitUntil("the failure is reported") { !self.failures.isEmpty }
    await settle()

    XCTAssertEqual(failures.count, 1)
    XCTAssertEqual(items.count, 2, "only one retry")
  }

  // MARK: - 8–9: system events

  /// Scenario 8
  func testAnInterruptionPausesThenResumesAsAnAutomaticPlay() async throws {
    try await loadAndPlay(singleFileBook())

    postInterruption(.began)
    XCTAssertEqual(player.pauseCalls, 1)

    postInterruption(.ended, options: .shouldResume)
    await waitUntil("playback resumes") { self.player.playCalls.count == 2 }
  }

  /// Scenario 9: the reset makes a new player, and the next play loads the book into it where it was
  func testPlayAfterAMediaServicesResetReachesAPlayerWithTheItem() async throws {
    try await loadAndPlay(singleFileBook(currentTime: 30))
    let original = player
    var playing: [Bool] = []
    let subscription = sut.isPlayingPublisher().sink { playing.append($0) }
    defer { subscription.cancel() }

    NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)

    XCTAssertEqual(players.count, 2, "the reset makes a new player")
    XCTAssertFalse(original.hasTickObserver, "the tick leaves the old player")
    XCTAssertTrue(player.hasTickObserver, "and reaches the new one")
    XCTAssertEqual(original.boundaryTimes, [], "so does the chapter end")
    XCTAssertEqual(player.boundaryTimes, [50])

    sut.play()
    let reloaded = try await nextItemInPlayer(after: 1)
    XCTAssertTrue(player.playCalls.isEmpty, "nothing plays before the reloaded item is ready")

    reloaded.become(.readyToPlay)
    await waitUntil("playback starts on the new player") { !self.player.playCalls.isEmpty }

    XCTAssertTrue(player.currentItem === reloaded, "the new player has the item when playback starts")
    XCTAssertEqual(player.seekTargets, [30], "at the position it was at")
    await settle()
    XCTAssertEqual(playing.last, true, "a subscriber made before the reset follows the new player")
  }

  /// Scenario 9, a reset while the last book still loads silently: its observer goes with the old item
  func testAResetDuringASilentLoadReloadsTheBookOnPlay() async throws {
    let first = try await loadUntilInPlayer(singleFileBook(currentTime: 30), intent: .idle)
    XCTAssertTrue(first.isStatusObserved)

    NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)

    XCTAssertFalse(first.isStatusObserved, "the reset removes the observer from the old item")

    sut.play()
    let reloaded = try await nextItemInPlayer(after: 1)
    reloaded.become(.readyToPlay)
    await waitUntil("playback starts on the new player") { !self.player.playCalls.isEmpty }

    XCTAssertTrue(player.currentItem === reloaded)
    XCTAssertEqual(player.seekTargets, [30])
  }

  // MARK: - Skips

  /// A stated amount is exact: it doesn't stop at the chapters' limits (GH #1691)
  func testAStatedAmountCrossesChapters() async throws {
    try await loadAndPlay(singleFileBook(currentTime: 30))

    sut.skip(by: 40)
    XCTAssertEqual(sut.currentItem?.currentTime, 70)
    XCTAssertEqual(sut.currentItem?.currentChapter.index, 2)

    sut.skip(by: -60)
    XCTAssertEqual(sut.currentItem?.currentTime, 10)
    XCTAssertEqual(sut.currentItem?.currentChapter.index, 1)
    XCTAssertEqual(player.seekTargets.suffix(2), [70, 10])
  }

  func testAStatedAmountCrossesAVolumesFiles() async throws {
    try await loadAndPlay(boundBook(currentTime: 10))

    sut.skip(by: 60)
    let second = try await nextItemInPlayer(after: 1)
    second.become(.readyToPlay)
    await settle()

    XCTAssertEqual(sut.currentItem?.currentTime, 70)
    XCTAssertEqual(sut.currentItem?.currentChapter.index, 2)
    XCTAssertEqual(player.seekTargets.last, 20, "70 s into the book is 20 s into its second file")
  }

  /// The skip buttons stop at the chapter's limits, and a rewind goes past its start only from within 3 s of it
  func testASkipButtonStopsAtTheChaptersLimits() async throws {
    UserDefaults.standard.set(45, forKey: Constants.UserDefaults.forwardInterval)
    UserDefaults.standard.set(45, forKey: Constants.UserDefaults.rewindInterval)
    try await loadAndPlay(singleFileBook(currentTime: 30))

    sut.forward()
    XCTAssertEqual(try XCTUnwrap(sut.currentItem).currentTime, 50.01, accuracy: 0.001)

    sut.rewind()
    XCTAssertEqual(try XCTUnwrap(sut.currentItem).currentTime, 5.01, accuracy: 0.001)

    sut.skip(by: 60)
    sut.rewind()
    XCTAssertEqual(try XCTUnwrap(sut.currentItem).currentTime, 50, accuracy: 0.001)
  }

  /// Siri interrupts to hear the amount, and the skip runs before the interruption ends
  func testASkipDuringAnInterruptionResumesWhereItLanded() async throws {
    try await loadAndPlay(singleFileBook(currentTime: 30))
    postInterruption(.began)

    sut.skip(by: 40)
    await settle()
    XCTAssertEqual(player.playCalls.count, 1, "the skip itself doesn't play")

    postInterruption(.ended, options: .shouldResume)
    await waitUntil("playback resumes") { self.player.playCalls.count == 2 }
    XCTAssertEqual(player.reportedTime, 70)
  }

  func testASkipLeavesABookTheUserPausedPaused() async throws {
    try await loadAndPlay(singleFileBook(currentTime: 30))
    sut.pause()
    postInterruption(.began)

    sut.skip(by: 40)
    postInterruption(.ended, options: .shouldResume)
    await settle()

    XCTAssertEqual(sut.currentItem?.currentTime, 70)
    XCTAssertEqual(player.playCalls.count, 1)
  }

  /// The timer's pause wins over the interruption's resume
  func testASkipThatEndsTheEndOfChapterTimerStaysPaused() async throws {
    try await loadAndPlay(singleFileBook(currentTime: 30))
    SleepTimer.shared.setTimer(.endOfChapter)
    postInterruption(.began)

    sut.skip(by: 40)
    postInterruption(.ended, options: .shouldResume)
    await settle()

    XCTAssertEqual(SleepTimer.shared.state, .off)
    XCTAssertEqual(player.playCalls.count, 1)
  }

  /// A skip past the end lands just short of it, and the book finishes as it plays out
  func testASkipPastTheEndFinishesTheBook() async throws {
    let item = try await loadAndPlay(singleFileBook(currentTime: 30))
    postInterruption(.began)

    sut.skip(by: 600)
    XCTAssertEqual(sut.currentItem?.currentTime, 98)
    postInterruption(.ended, options: .shouldResume)
    await waitUntil("the last moments play") { self.player.playCalls.count == 2 }
    try await playToTheEnd(item)

    XCTAssertEqual(sut.currentItem?.isFinished, true)
  }

  /// A press that reaches the end does the same: Siri sends one when the amount said is the interval in Settings, and
  /// the interruption's resume leaves a book it finds at its end silent
  func testASkipButtonThatReachesTheEndFinishesTheBook() async throws {
    UserDefaults.standard.set(45, forKey: Constants.UserDefaults.forwardInterval)
    let item = try await loadAndPlay(singleFileBook(currentTime: 80))
    postInterruption(.began)

    sut.forward()
    XCTAssertEqual(sut.currentItem?.currentTime, 98)
    postInterruption(.ended, options: .shouldResume)
    await waitUntil("the last moments play") { self.player.playCalls.count == 2 }
    try await playToTheEnd(item)

    XCTAssertEqual(sut.currentItem?.isFinished, true)
  }

  /// From an earlier file, the last one loads and plays from just before its end, not from its beginning
  func testASkipPastTheEndOfAVolumeFinishesIt() async throws {
    try await loadAndPlay(boundBook(currentTime: 10))
    postInterruption(.began)

    sut.skip(by: 600)
    postInterruption(.ended, options: .shouldResume)
    let last = try await nextItemInPlayer(after: 1)
    last.become(.readyToPlay)
    await waitUntil("the last moments play") { self.player.playCalls.count == 2 }
    XCTAssertEqual(player.seekTargets.last, 48)

    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: last)
    await waitUntil("the book is finished") { self.libraryService.markAsFinishedFlagRelativePathCalled }
    XCTAssertEqual(sut.currentItem?.isFinished, true)
  }

  /// In the book's last moments there's nowhere further to go: a skip forward doesn't take it back
  func testASkipInTheLastMomentsStaysThere() async throws {
    try await loadAndPlay(singleFileBook(currentTime: 98.5))

    sut.skip(by: 30)

    XCTAssertEqual(sut.currentItem?.currentTime, 98.5)
  }

  // MARK: - 10: the end of a file

  /// Scenario 10, a volume's middle file
  func testAVolumeMovesToTheNextFileWhenOneEnds() async throws {
    let first = try await loadAndPlay(boundBook())

    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    let second = try await nextItemInPlayer(after: 1)

    XCTAssertEqual(sut.currentItem?.currentChapter.index, 2)

    second.become(.readyToPlay)
    await waitUntil("the next file plays") { self.player.playCalls.count == 2 }
  }

  /// Scenario 10, the last file
  func testTheLastFileEndingFinishesTheBook() async throws {
    let item = try await loadAndPlay(boundBook(currentTime: 60))
    let bookEnd = expectation(forNotification: .bookEnd, object: nil)
    bookEnd.assertForOverFulfill = false

    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)
    await fulfillment(of: [bookEnd], timeout: 1)

    XCTAssertEqual(libraryService.markAsFinishedFlagRelativePathCallsCount, 1)
    XCTAssertEqual(sut.currentItem?.isFinished, true)
    XCTAssertEqual(items.count, 1, "nothing else loads with autoplay off")
  }

  // MARK: - 11–12: the sleep timer

  /// Scenario 11: the end-of-chapter timer pauses as playback crosses the chapter's end, parked at the
  /// next chapter's start, so the resume begins at its first word and can't cross back (GH #1486)
  func testTheEndOfChapterTimerPausesOnTheBoundaryAndResumeStartsTheNextChapter() async throws {
    UserDefaults.standard.set(true, forKey: Constants.UserDefaults.smartRewindEnabled)
    UserDefaults.standard.set(true, forKey: Constants.UserDefaults.autoTimerEnabled)
    try await loadAndPlay(singleFileBook())
    SleepTimer.shared.setTimer(.endOfChapter)

    player.crossBoundary(at: 50)

    XCTAssertEqual(player.pauseCalls, 1, "the timer pauses as playback crosses the chapter's end")
    XCTAssertEqual(sut.currentItem?.currentChapter.index, 2)
    XCTAssertEqual(SleepTimer.shared.state, .off)
    XCTAssertEqual(player.preciseSeekTargets.count, 1, "parked with a precise seek")
    XCTAssertEqual(player.preciseSeekTargets.first ?? -1, 50.01, accuracy: 0.0001, "10 ms into the next chapter")
    XCTAssertEqual(sut.currentItem?.currentTime ?? -1, 50.01, accuracy: 0.0001)

    /// Resumed a minute later: Smart Rewind has next to nothing to rewind at the chapter's start
    sut.currentItem?.lastPlayDate = Date().addingTimeInterval(-60)
    let seeksBeforeResume = player.seekTargets.count
    sut.play()
    await waitUntil("playback resumes") { self.player.playCalls.count == 2 }
    await settle()

    XCTAssertEqual(player.seekTargets.count, seeksBeforeResume, "the resume doesn't seek")
    XCTAssertEqual(SleepTimer.shared.state, .endOfChapter, "the remembered timer is armed again")

    /// Half a second into chapter 2, the tick finds it still there: no second pause
    player.reportedTime = 50.5
    player.fireTick()

    XCTAssertEqual(player.pauseCalls, 1, "resuming doesn't pause again")
    XCTAssertEqual(sut.currentItem?.currentChapter.index, 2)
  }

  /// Scenario 11, the tick noticing a chapter's end before the crossing: it still ends the timer, a
  /// moment late, and the crossing then leaves it alone
  func testATickPastTheChapterEndStillEndsTheTimer() async throws {
    try await loadAndPlay(singleFileBook())
    SleepTimer.shared.setTimer(.endOfChapter)

    player.reportedTime = 50.3
    player.fireTick()

    XCTAssertEqual(player.pauseCalls, 1, "the timer pauses on the tick")
    XCTAssertEqual(sut.currentItem?.currentChapter.index, 2)
    XCTAssertEqual(SleepTimer.shared.state, .off)

    player.crossBoundary(at: 50)

    XCTAssertEqual(player.pauseCalls, 1)
    XCTAssertTrue(player.preciseSeekTargets.isEmpty)
  }

  /// Scenario 11 without the timer: a crossing changes nothing, and the tick moves the chapter as before
  func testWithoutTheEndOfChapterTimerACrossingChangesNothing() async throws {
    try await loadAndPlay(singleFileBook())

    player.crossBoundary(at: 50)

    XCTAssertEqual(player.pauseCalls, 0)
    XCTAssertTrue(player.preciseSeekTargets.isEmpty)
    XCTAssertEqual(sut.currentItem?.currentChapter.index, 1)

    player.fireTick()

    XCTAssertEqual(sut.currentItem?.currentChapter.index, 2)
  }

  /// The chapter ends observed are those inside the file in the player, but its last
  func testTheChapterEndsOfTheFileInThePlayerAreObserved() async throws {
    _ = try await loadUntilInPlayer(singleFileBook(), intent: .idle)
    XCTAssertEqual(player.boundaryTimes, [50])

    /// A volume of one-chapter files: each ends with its file
    _ = try await loadUntilInPlayer(boundBook(), intent: .idle)
    XCTAssertEqual(player.boundaryTimes, [])
  }

  /// Scenario 11 inside a volume's file that holds two chapters: its times count from the file's start
  func testTheEndOfChapterTimerParksInsideAVolumesFile() async throws {
    try await loadAndPlay(nestedVolume(currentTime: 60))
    XCTAssertEqual(player.boundaryTimes, [30], "chapter 2 ends 30 s into the second file, at 80 s in the book")
    SleepTimer.shared.setTimer(.endOfChapter)

    player.crossBoundary(at: 30)

    XCTAssertEqual(player.pauseCalls, 1)
    XCTAssertEqual(sut.currentItem?.currentChapter.index, 3)
    XCTAssertEqual(player.preciseSeekTargets.first ?? -1, 30.01, accuracy: 0.0001, "chapter 3 starts 30 s into that file")
    XCTAssertEqual(sut.currentItem?.currentTime ?? -1, 80.01, accuracy: 0.0001)
  }

  /// Scenario 11 on chapter times that don't add up exactly: the ended chapter's `start + duration` rounds
  /// past the next one's start, and a book reopened from the saved time must still be in the next chapter
  func testAParkedPositionReopensInTheNextChapter() async throws {
    XCTAssertGreaterThan(600.003 + 1234.567, 1834.57, "the rounding this guards against")
    let tied = book(
      "tied.m4b",
      chapters: [
        chapter(1, start: 0, duration: 600.003, relativePath: "tied.m4b"),
        chapter(2, start: 600.003, duration: 1234.567, relativePath: "tied.m4b"),
        chapter(3, start: 1834.57, duration: 100, relativePath: "tied.m4b"),
      ],
      currentTime: 700
    )
    try await loadAndPlay(tied)
    SleepTimer.shared.setTimer(.endOfChapter)

    player.crossBoundary(at: 600.003 + 1234.567)

    let saved = try XCTUnwrap(sut.currentItem?.currentTime)
    XCTAssertEqual(book("tied.m4b", chapters: tied.chapters, currentTime: saved).currentChapter.index, 3)
  }

  /// Scenario 11, Smart Rewind back to a chapter's start: AVPlayer reports the chapter before it ending as
  /// playback starts there, which mustn't end the re-armed timer
  func testResumingFromAChaptersStartDoesNotEndTheTimer() async throws {
    UserDefaults.standard.set(true, forKey: Constants.UserDefaults.smartRewindEnabled)
    rememberEndOfChapterTimer()
    let item = try await loadUntilInPlayer(singleFileBook(currentTime: 55), intent: .idle)
    item.become(.readyToPlay)
    await settle()
    /// Paused 5 s into chapter 2 a day ago: Smart Rewind goes back to its start
    sut.currentItem?.lastPlayDate = Date().addingTimeInterval(-86_400)

    sut.play()
    await waitUntil("playback resumes") { !self.player.playCalls.isEmpty }
    await settle()

    XCTAssertEqual(player.seekTargets.last ?? -1, 50, accuracy: 0.0001, "rewound to chapter 2's start")
    XCTAssertEqual(player.pauseCalls, 0, "starting on chapter 1's end doesn't pause")
    XCTAssertEqual(SleepTimer.shared.state, .endOfChapter)
  }

  /// Chapters re-parsed while the book is loaded: their ends replace the old ones
  func testReloadedChaptersAreObservedAtTheirEnds() async throws {
    _ = try await loadUntilInPlayer(singleFileBook(), intent: .idle)
    XCTAssertEqual(player.boundaryTimes, [50])
    libraryService.getSimpleItemWithReturnValue = SimpleLibraryItem(
      title: "book.m4b",
      details: "author",
      speed: 1,
      currentTime: 0,
      duration: 100,
      percentCompleted: 0,
      isFinished: false,
      relativePath: "book.m4b",
      remoteURL: nil,
      artworkURL: nil,
      orderRank: 0,
      parentFolder: nil,
      originalFileName: "book.m4b",
      lastPlayDate: nil,
      type: .book,
      uuid: "LEGACY_UUID"
    )
    playbackService.getPlayableItemFromReturnValue = book(
      "book.m4b",
      chapters: [
        chapter(1, start: 0, duration: 40, relativePath: "book.m4b"),
        chapter(2, start: 40, duration: 60, relativePath: "book.m4b"),
      ]
    )

    sut.reloadCurrentItem()

    XCTAssertEqual(player.boundaryTimes, [40])
  }

  /// The book's folder renamed, or the book moved, while it's loaded: rebuilt at its new path, found by its
  /// uuid, with the file in the player kept, so the next play starts without loading it again
  func testAMovedBookIsRebuiltAtItsNewPathAndKeepsItsFile() async throws {
    let uuid = "0B6E2C1F-8C2D-4E7A-9F11-2A6B3C4D5E6F"
    let item = try await loadUntilInPlayer(singleFileBook("Before/book.m4b", uuid: uuid), intent: .idle)
    item.become(.readyToPlay)
    await settle()
    let itemsBefore = items.count
    libraryService.getRelativePathForUuidReturnValue = "After/book.m4b"
    libraryService.getSimpleItemWithReturnValue = SimpleLibraryItem(
      title: "book.m4b",
      details: "author",
      speed: 1,
      currentTime: 0,
      duration: 100,
      percentCompleted: 0,
      isFinished: false,
      relativePath: "After/book.m4b",
      remoteURL: nil,
      artworkURL: nil,
      orderRank: 0,
      parentFolder: "After",
      originalFileName: "book.m4b",
      lastPlayDate: nil,
      type: .book,
      uuid: uuid
    )
    playbackService.getPlayableItemFromReturnValue = singleFileBook("After/book.m4b", uuid: uuid)

    NotificationCenter.default.post(name: .libraryPathsChanged, object: nil)

    XCTAssertEqual(libraryService.getRelativePathForUuidReceivedUuid, uuid)
    XCTAssertEqual(libraryService.getSimpleItemWithReceivedRelativePath, "After/book.m4b")
    XCTAssertEqual(sut.currentItem?.relativePath, "After/book.m4b")

    sut.play()
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }

    XCTAssertEqual(items.count, itemsBefore, "the file in the player was kept, not loaded again")
  }

  /// Moved while it plays with the end-of-chapter timer on: the timer still ends at the chapter's end, and the
  /// Last Played widget's now-playing book follows it
  func testTheEndOfChapterTimerStillEndsAfterTheBookMoved() async throws {
    let uuid = "0B6E2C1F-8C2D-4E7A-9F11-2A6B3C4D5E6F"
    try await loadAndPlay(singleFileBook("Before/book.m4b", uuid: uuid))
    SleepTimer.shared.setTimer(.endOfChapter)
    libraryService.getRelativePathForUuidReturnValue = "After/book.m4b"
    libraryService.getSimpleItemWithReturnValue = SimpleLibraryItem(
      title: "book.m4b",
      details: "author",
      speed: 1,
      currentTime: 0,
      duration: 100,
      percentCompleted: 0,
      isFinished: false,
      relativePath: "After/book.m4b",
      remoteURL: nil,
      artworkURL: nil,
      orderRank: 0,
      parentFolder: "After",
      originalFileName: "book.m4b",
      lastPlayDate: nil,
      type: .book,
      uuid: uuid
    )
    playbackService.getPlayableItemFromReturnValue = singleFileBook("After/book.m4b", uuid: uuid)

    NotificationCenter.default.post(name: .libraryPathsChanged, object: nil)
    player.crossBoundary(at: 50)

    XCTAssertEqual(player.pauseCalls, 1, "the timer pauses as playback crosses the chapter's end")
    XCTAssertEqual(sut.currentItem?.currentChapter.index, 2)
    XCTAssertEqual(SleepTimer.shared.state, .off)
    XCTAssertEqual(
      UserDefaults.sharedDefaults.string(forKey: Constants.UserDefaults.sharedWidgetNowPlayingPath),
      "After/book.m4b"
    )
  }

  /// A move that didn't touch the book playing leaves it as it is
  func testAMoveElsewhereLeavesTheBookPlaying() async throws {
    let book = singleFileBook("Before/book.m4b", uuid: "0B6E2C1F-8C2D-4E7A-9F11-2A6B3C4D5E6F")
    _ = try await loadUntilInPlayer(book, intent: .idle)
    let loaded = try XCTUnwrap(sut.currentItem)
    libraryService.getRelativePathForUuidReturnValue = "Before/book.m4b"

    NotificationCenter.default.post(name: .libraryPathsChanged, object: nil)

    XCTAssertTrue(sut.currentItem === loaded)
  }

  /// Scenario 12, a play the user starts
  func testAManualPlayArmsTheRememberedTimer() async throws {
    rememberEndOfChapterTimer()
    let item = try await loadUntilInPlayer(singleFileBook(), intent: .idle)
    item.become(.readyToPlay)

    sut.play()
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }

    XCTAssertEqual(SleepTimer.shared.state, .endOfChapter)
  }

  /// Scenario 12, a tap on a new book in the library: the play starts once its item loads
  func testANewBookTapArmsTheRememberedTimer() async throws {
    rememberEndOfChapterTimer()

    try await loadAndPlay(singleFileBook())

    XCTAssertEqual(SleepTimer.shared.state, .endOfChapter)
  }

  /// Scenario 12, play pressed while the item is still loading: still the user's play once it starts
  func testPlayPressedDuringALoadArmsTheRememberedTimer() async throws {
    rememberEndOfChapterTimer()
    let item = try await loadUntilInPlayer(singleFileBook(), intent: .idle)

    sut.play()
    await settle()
    item.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }

    XCTAssertEqual(SleepTimer.shared.state, .endOfChapter)
  }

  /// Scenario 12, a tap whose file had to be reloaded: the retry keeps the user's play
  func testAReloadedTapStillArmsTheRememberedTimer() async throws {
    rememberEndOfChapterTimer()
    let first = try await loadUntilInPlayer(singleFileBook(), intent: .wantsToPlay(.user))

    first.become(.failed, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorResourceUnavailable))
    let second = try await nextItemInPlayer(after: 1)
    second.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }

    XCTAssertEqual(SleepTimer.shared.state, .endOfChapter)
  }

  /// Scenario 12, the next book starting after one finishes
  func testTheNextBookAfterAFinishedOneDoesNotArmTheRememberedTimer() async throws {
    platform.autoplaysNextBook = true
    playbackService.getPlayableItemAfterParentFolderAutoplayedRestartFinishedReturnValue = singleFileBook("next.m4b")
    rememberEndOfChapterTimer()
    let first = try await loadAndPlay(boundBook(currentTime: 60), origin: .system)

    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    let next = try await nextItemInPlayer(after: 1)
    next.become(.readyToPlay)
    await waitUntil("the next book plays") { self.player.playCalls.count == 2 }

    XCTAssertEqual(sut.currentItem?.relativePath, "next.m4b")
    XCTAssertEqual(SleepTimer.shared.state, .off)
  }

  /// Scenario 12, playback resuming after a call
  func testAnInterruptionsResumeDoesNotArmTheRememberedTimer() async throws {
    rememberEndOfChapterTimer()
    try await loadAndPlay(singleFileBook(), origin: .system)

    postInterruption(.began)
    postInterruption(.ended, options: .shouldResume)
    await waitUntil("playback resumes") { self.player.playCalls.count == 2 }

    XCTAssertEqual(SleepTimer.shared.state, .off)
  }

  /// Scenario 12, CarPlay connecting: the muted play that claims Now Playing, then pauses
  func testClaimingNowPlayingDoesNotArmTheRememberedTimer() async throws {
    rememberEndOfChapterTimer()
    let item = try await loadUntilInPlayer(singleFileBook(), intent: .idle)
    item.become(.readyToPlay)
    await settle()

    XCTAssertTrue(sut.claimNowPlayingThenPause())
    await waitUntil("the claim pauses") { self.player.pauseCalls == 1 }

    XCTAssertEqual(player.playCalls.count, 1)
    XCTAssertEqual(SleepTimer.shared.state, .off)
  }

  // MARK: - The load's states

  /// A volume's next file chosen while the current one is still loading: the new item is observed, and
  /// the queued play starts once it's ready. Before rework PR 5 a leftover `observeStatus` left it unobserved
  func testAChapterChangeDuringALoadObservesTheNewItem() async throws {
    let first = try await loadUntilInPlayer(boundBook(), intent: .wantsToPlay(.user))
    let nextChapter = try XCTUnwrap(sut.currentItem?.chapters.last)

    sut.jumpToChapter(nextChapter)
    let second = try await nextItemInPlayer(after: 1)

    XCTAssertFalse(first.isStatusObserved)
    XCTAssertTrue(second.isStatusObserved)

    second.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }
    await settle()

    XCTAssertEqual(player.playCalls.count, 1)
  }

  /// Play pressed while the file is still being found (its media server hasn't answered): it waits for
  /// that load instead of starting another
  func testPlayPressedWhileResolvingWaitsForThatLoad() async throws {
    let server = HeldStreamLookup()
    sut = makeManager(streamLookup: server)
    sut.load(lookedUpBook(), intent: .idle)
    await waitUntil("the server is asked") { server.isAsked }

    sut.play()
    await settle()
    XCTAssertTrue(items.isEmpty, "nothing reaches the engine before the server answers")

    server.answer(files: [lookedUpFile])
    let item = try await nextItemInPlayer(after: 0)
    item.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }
    await settle()

    XCTAssertEqual(server.calls, 1, "the play doesn't ask again")
    XCTAssertEqual(items.count, 1, "one load")
    XCTAssertEqual(player.playCalls.count, 1)
  }

  /// A pause while the file is still being found cancels that load, and the next play loads the book again
  func testAPauseWhileResolvingCancelsTheLoad() async throws {
    let server = HeldStreamLookup()
    sut = makeManager(streamLookup: server)
    sut.load(lookedUpBook(), intent: .wantsToPlay(.user))
    await waitUntil("the server is asked") { server.isAsked }

    sut.pause()
    server.answer(files: [lookedUpFile])
    await settle()
    XCTAssertTrue(items.isEmpty, "the cancelled load doesn't reach the engine")

    sut.play()
    await waitUntil("the server is asked again") { server.isAsked }
    server.answer(files: [lookedUpFile])
    let item = try await nextItemInPlayer(after: 0)
    item.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }

    XCTAssertEqual(server.calls, 2)
  }

  // MARK: - An AudiobookShelf stream refused while it plays

  /// A stream playing at `time` whose next requests get no headers, for the reason in `answer`, once AVPlayer
  /// has asked for more of it
  private func playUntilRefused(
    by server: HeldStreamLookup,
    at time: TimeInterval,
    answer: ExternalStreamHeaders = .sessionExpired
  ) async throws -> ControlledPlayerItem {
    sut = makeManager(streamLookup: server)
    sut.load(lookedUpBook(), intent: .wantsToPlay(.user))
    await waitUntil("the server is asked") { server.isAsked }
    server.answer(files: [lookedUpFile])
    let item = try await nextItemInPlayer(after: 0)
    item.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }
    player.reportedTime = time
    player.fireTick()

    server.headers = answer
    let read = Task { try await item.asset.load(.duration) }
    addTeardownBlock { read.cancel() }
    await waitUntil("more of the file is asked for") { server.headerRequests > 0 }
    await settle()
    return item
  }

  /// What the library makes of `lookedUpBook` when it's loaded again
  private func rebuildFromLibrary(as book: PlayableItem) {
    libraryService.getSimpleItemWithReturnValue = SimpleLibraryItem(
      title: "book.m4b",
      details: "author",
      speed: 1,
      currentTime: 0,
      duration: 100,
      percentCompleted: 0,
      isFinished: false,
      relativePath: "looked-up.mp3",
      remoteURL: nil,
      artworkURL: nil,
      orderRank: 0,
      parentFolder: nil,
      originalFileName: "book.m4b",
      lastPlayDate: nil,
      type: .book,
      uuid: "LEGACY_UUID"
    )
    playbackService.getPlayableItemFromReturnValue = book
  }

  /// AVPlayer reads far ahead: a refusal means nothing to the listener until what it has runs out. Then the
  /// server is asked for the file again, and it goes on from there
  func testAStreamRefusedMidway_isReloadedWhenItsAudioRunsOut() async throws {
    let server = HeldStreamLookup()
    let item = try await playUntilRefused(by: server, at: 40)
    XCTAssertEqual(server.calls, 1, "there's still audio to play")

    player.waitForAudio()
    await waitUntil("what's loaded is played") { self.player.playCalls.count == 2 }
    XCTAssertEqual(server.calls, 1, "waiting with audio left isn't running out")

    item.runOutOfAudio()
    player.waitForAudio()
    await waitUntil("the server is asked again") { server.isAsked }
    server.answer(files: [lookedUpFile])
    let next = try await nextItemInPlayer(after: 1)
    next.become(.readyToPlay)
    await waitUntil("playback goes on") { self.player.playCalls.count == 3 }

    XCTAssertEqual(try XCTUnwrap(player.seekTargets.last), 40, accuracy: 0.5)
    XCTAssertTrue(failures.isEmpty)
  }

  /// A server that comes back for a moment, then refuses: AVPlayer had run dry, and waits for more than the few
  /// seconds it got, for good, with the pause button showing. It's told to play them, and if it waits there all the
  /// same, the stream is reloaded
  func testARefusedStreamWithTooLittleToGoOn_neverStaysSilent() async throws {
    let server = HeldStreamLookup()
    _ = try await playUntilRefused(by: server, at: 40)

    player.waitForAudio()
    await waitUntil("what's loaded is played") { self.player.playCalls.count == 2 }
    XCTAssertEqual(player.playCalls.last, player.playCalls.first, "at the same speed")
    XCTAssertEqual(server.calls, 1)

    player.waitForAudio()
    await waitUntil("the server is asked again") { server.isAsked }
    XCTAssertEqual(player.playCalls.count, 2, "told once")
  }

  /// The network drops for a moment as the book opens, and AVPlayer gets ready all the same. That's no refusal: with
  /// the server away later in the book, the player waits for it instead of giving up
  func testAStreamWhoseServerWasAwayAsItOpened_isStillWaitedForLater() async throws {
    let server = HeldStreamLookup()
    server.headers = .unreachable
    sut = makeManager(streamLookup: server)
    sut.load(lookedUpBook(), intent: .wantsToPlay(.user))
    await waitUntil("the server is asked") { server.isAsked }
    server.answer(files: [lookedUpFile])
    let item = try await nextItemInPlayer(after: 0)
    _ = try? await item.asset.load(.duration)
    item.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }

    player.waitForAudio()
    item.runOutOfAudio()
    await settle()

    XCTAssertEqual(server.calls, 1)
    XCTAssertTrue(failures.isEmpty)
  }

  /// AVPlayer is ready with the start of the file alone, so the server can have refused the listener's spot by then.
  /// The play that follows reloads the stream, once: it went on 12 times a second, behind the alert too
  func testAStreamAlreadyRefusedAsItGetsReady_isReloadedOnce() async throws {
    let server = HeldStreamLookup()
    server.headers = .noConnection
    sut = makeManager(streamLookup: server)
    sut.load(lookedUpBook(), intent: .wantsToPlay(.user))

    for attempt in 0..<2 {
      await waitUntil("the server is asked") { server.isAsked }
      server.answer(files: [lookedUpFile])
      let item = try await nextItemInPlayer(after: attempt)
      _ = try? await item.asset.load(.duration)
      item.runOutOfAudio()
      item.become(.readyToPlay)
    }
    await waitUntil("the failure is shown") { !self.failures.isEmpty }
    await settle()

    XCTAssertEqual(server.calls, 2, "reloaded once")
    XCTAssertEqual(failures.map(\.reason), [.streamUnavailable])
    XCTAssertTrue(player.playCalls.isEmpty)
  }

  /// The stream reloaded, playing at `time` and refused there too, once its audio has run out
  private func playAgainUntilRefused(by server: HeldStreamLookup, after item: Int, at time: TimeInterval) async throws {
    await waitUntil("the server is asked again") { server.isAsked }
    server.answer(files: [lookedUpFile])
    let next = try await nextItemInPlayer(after: item)
    let plays = player.playCalls.count
    next.become(.readyToPlay)
    await waitUntil("playback goes on") { self.player.playCalls.count > plays }
    player.reportedTime = time
    player.fireTick()

    let requests = server.headerRequests
    let read = Task { try await next.asset.load(.duration) }
    addTeardownBlock { read.cancel() }
    await waitUntil("more of the file is asked for") { server.headerRequests > requests }
    await settle()
    player.waitForAudio()
    next.runOutOfAudio()
  }

  /// The server opens the file but keeps refusing one part of it: it's reloaded once, not for ever in silence.
  /// Pressing play tries again
  func testAStreamRefusedTwiceAtOneSpot_stopsAndSaysSo() async throws {
    let server = HeldStreamLookup()
    let item = try await playUntilRefused(by: server, at: 40, answer: .noConnection)
    player.waitForAudio()
    item.runOutOfAudio()

    try await playAgainUntilRefused(by: server, after: 1, at: 41.2)
    await waitUntil("the failure is shown") { !self.failures.isEmpty }

    XCTAssertEqual(failures.map(\.reason), [.streamUnavailable])
    XCTAssertEqual(server.calls, 2, "reloaded once")
    XCTAssertEqual(player.rate, 0)

    rebuildFromLibrary(as: lookedUpBook())
    sut.play()
    await waitUntil("a play asks the server again") { server.isAsked }
    XCTAssertEqual(server.calls, 3)
  }

  /// It got further: another refusal, later in the book, is looked into like the first
  func testAStreamRefusedFurtherOn_isReloadedEachTime() async throws {
    let server = HeldStreamLookup()
    let item = try await playUntilRefused(by: server, at: 40, answer: .noConnection)
    player.waitForAudio()
    item.runOutOfAudio()

    try await playAgainUntilRefused(by: server, after: 1, at: 60)
    await waitUntil("the server is asked a third time") { server.isAsked }

    XCTAssertEqual(server.calls, 3)
    XCTAssertTrue(failures.isEmpty)
  }

  /// A skip past what's loaded, in an MP3: AVPlayer has nothing to play there but doesn't call its buffer empty
  func testASkipPastWhatsLoadedOfARefusedStream_isReloaded() async throws {
    let server = HeldStreamLookup()
    let item = try await playUntilRefused(by: server, at: 40)

    sut.jumpTo(80)
    player.reportedTime = 80
    player.waitForAudio()
    item.loadNothing(at: 80)
    await waitUntil("the server is asked again") { server.isAsked }

    XCTAssertEqual(server.calls, 2)
    XCTAssertEqual(try XCTUnwrap(sut.currentItem?.currentTime), 80, accuracy: 0.5)
  }

  /// The server was removed and added back while its book was in the player: the book is rebuilt from the
  /// library, with the connection saved now
  func testAStreamWhoseServerWasAddedBack_isRebuilt() async throws {
    let server = HeldStreamLookup()
    let item = try await playUntilRefused(by: server, at: 40, answer: .noConnection)
    rebuildFromLibrary(as: lookedUpBook(connectionID: "c2"))

    player.waitForAudio()
    item.runOutOfAudio()
    await waitUntil("the server is asked again") { server.isAsked }

    XCTAssertEqual(server.connectionIDs, ["c1", "c2"])
  }

  /// A skip to another file of the volume, whose lookup is kept from the first: the session ended meanwhile, and
  /// the listener was playing, so they're told
  func testASkipToAFileWhoseSessionEnded_asksToSignIn() async throws {
    let server = HeldStreamLookup()
    sut = makeManager(streamLookup: server)
    sut.load(lookedUpVolume(), intent: .wantsToPlay(.user))
    await waitUntil("the server is asked") { server.isAsked }
    server.answer(files: [
      ExternalStreamFile(path: "api/items/li_1/file/1", name: "1.mp3", duration: 50),
      ExternalStreamFile(path: "api/items/li_1/file/2", name: "2.mp3", duration: 50),
    ])
    let first = try await nextItemInPlayer(after: 0)
    first.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }

    server.headers = .sessionExpired
    sut.jumpToChapter(try XCTUnwrap(sut.currentItem?.chapters.last))
    let second = try await nextItemInPlayer(after: 1)
    XCTAssertEqual(server.calls, 1, "one lookup for the volume")
    _ = try? await second.asset.load(.duration)
    second.become(.failed, error: AVError(.unknown))
    await waitUntil("the server is asked again") { server.isAsked }
    server.answer(.sessionExpired(connectionID: "c1"))
    await waitUntil("the failure is shown") { !self.failures.isEmpty }

    XCTAssertEqual(failures.map(\.reason), [.sessionExpired])
    XCTAssertFalse(sut.isPlaying)
  }

  /// Away from home: the stream waits for its server by itself, but someone who presses the button is told, or
  /// gets the cloud copy
  func testAPlayWhileTheServerIsAway_startsOver() async throws {
    let server = HeldStreamLookup()
    let item = try await playUntilRefused(by: server, at: 40, answer: .unreachable)
    rebuildFromLibrary(as: lookedUpBook())
    player.waitForAudio()
    item.runOutOfAudio()
    await settle()
    XCTAssertEqual(server.calls, 1, "it waits for the server by itself")

    sut.playPause()
    await waitUntil("the server is asked again") { server.isAsked }
    server.answer(.unreachable)
    await waitUntil("the failure is shown") { !self.failures.isEmpty }

    XCTAssertEqual(failures.map(\.reason), [.streamUnavailable])
    XCTAssertFalse(sut.isPlaying)
  }

  /// As AVPlayer usually is: ready before anything is loaded where the book starts. With its server answering,
  /// that's no reason to load it again
  func testAStreamReadyBeforeAnythingIsLoaded_plays() async throws {
    let server = HeldStreamLookup()
    sut = makeManager(streamLookup: server)
    sut.load(lookedUpBook(), intent: .wantsToPlay(.user))
    await waitUntil("the server is asked") { server.isAsked }
    server.answer(files: [lookedUpFile])
    let item = try await nextItemInPlayer(after: 0)

    item.loadNothing(at: 0)
    item.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }
    await settle()

    XCTAssertEqual(player.playCalls.count, 1)
    XCTAssertEqual(server.calls, 1)
  }

  /// The last book, loaded silently at launch, whose first try fails: the retry stays silent too
  func testASilentLoadThatIsRetried_staysPaused() async throws {
    let server = HeldStreamLookup()
    sut = makeManager(streamLookup: server)
    sut.load(lookedUpBook(), intent: .idle)

    for attempt in 0..<2 {
      await waitUntil("the server is asked") { server.isAsked }
      server.answer(files: [lookedUpFile])
      let item = try await nextItemInPlayer(after: attempt)
      item.become(attempt == 0 ? .failed : .readyToPlay)
    }
    await settle()

    XCTAssertTrue(player.playCalls.isEmpty)
    XCTAssertFalse(sut.isPlaying)
  }

  /// A call that ends while the stream waits for its server: nobody asked for anything, so it goes on waiting,
  /// as it would have without the call
  func testAPlayNobodyAskedForWhileTheServerIsAway_goesOnWaiting() async throws {
    let server = HeldStreamLookup()
    let item = try await playUntilRefused(by: server, at: 40, answer: .unreachable)
    player.waitForAudio()
    item.runOutOfAudio()

    sut.pause(removeInterruptObserver: false)
    sut.play(origin: .system)
    await waitUntil("it plays again") { self.player.playCalls.count == 2 }

    XCTAssertEqual(server.calls, 1)
    XCTAssertTrue(failures.isEmpty)
  }

  /// The library saves the position up to 2 s late: a skip just before the book is loaded again isn't lost
  func testASkipJustBeforeTheStreamIsReloaded_isKept() async throws {
    let server = HeldStreamLookup()
    let item = try await playUntilRefused(by: server, at: 40)
    let saved = lookedUpBook()
    saved.currentTime = 38
    rebuildFromLibrary(as: saved)

    sut.jumpTo(80)
    player.waitForAudio()
    item.loadNothing(at: 0)
    item.runOutOfAudio()
    await waitUntil("the server is asked again") { server.isAsked }
    server.answer(files: [lookedUpFile])
    _ = try await nextItemInPlayer(after: 1)

    XCTAssertEqual(try XCTUnwrap(sut.currentItem?.currentTime), 80, accuracy: 0.5)
    XCTAssertEqual(try XCTUnwrap(player.seekTargets.last), 80, accuracy: 0.5)
  }

  /// Asleep with the end-of-chapter timer on: reloading the stream isn't a chapter ending
  func testAnEndOfChapterTimer_outlivesAReloadedStream() async throws {
    let server = HeldStreamLookup()
    let item = try await playUntilRefused(by: server, at: 40)
    rebuildFromLibrary(as: lookedUpBook())
    SleepTimer.shared.setTimer(.endOfChapter)

    player.waitForAudio()
    item.runOutOfAudio()
    await waitUntil("the server is asked again") { server.isAsked }
    server.answer(files: [lookedUpFile])
    let next = try await nextItemInPlayer(after: 1)
    next.become(.readyToPlay)
    await waitUntil("playback goes on") { self.player.playCalls.count == 2 }

    XCTAssertEqual(SleepTimer.shared.state, .endOfChapter)
  }

  /// A server that's away while there's audio left: a pause and a play go on with it
  func testAPlayWithAudioLeft_goesOnWhileTheServerIsAway() async throws {
    let server = HeldStreamLookup()
    _ = try await playUntilRefused(by: server, at: 40, answer: .unreachable)

    sut.pause()
    sut.play()
    await waitUntil("playback goes on") { self.player.playCalls.count == 2 }

    XCTAssertEqual(server.calls, 1)
    XCTAssertEqual(items.count, 1)
  }

  /// Paused, nobody is waiting for the audio: the next play finds out
  func testAStreamRefusedWhilePaused_isLeftAlone() async throws {
    let server = HeldStreamLookup()
    let item = try await playUntilRefused(by: server, at: 40)

    sut.pause()
    item.runOutOfAudio()
    await settle()

    XCTAssertEqual(server.calls, 1)
    XCTAssertTrue(failures.isEmpty)
  }

  /// The session ended on the server: once the audio runs out the listener is asked to sign in to that server
  func testAStreamWhoseSessionEnded_asksToSignIn() async throws {
    let server = HeldStreamLookup()
    let item = try await playUntilRefused(by: server, at: 40)

    player.waitForAudio()
    item.runOutOfAudio()
    await waitUntil("the server is asked again") { server.isAsked }
    server.answer(.sessionExpired(connectionID: "c1"))
    await waitUntil("the failure is shown") { !self.failures.isEmpty }

    XCTAssertEqual(failures.map(\.reason), [.sessionExpired])
    XCTAssertEqual(failures.first?.expiredConnectionID, "c1")
    XCTAssertEqual(player.rate, 0)
  }

  /// AVFoundation makes up an error of its own ("unknown error") for one the app gives it: the listener is
  /// told what the server did
  func testAStreamRefusedFromTheStart_saysWhatTheServerDid() async throws {
    let server = HeldStreamLookup()
    server.headers = .sessionExpired
    sut = makeManager(streamLookup: server)
    sut.load(lookedUpBook(), intent: .wantsToPlay(.user))

    for attempt in 0..<2 {
      await waitUntil("the server is asked") { server.isAsked }
      server.answer(.answered([lookedUpFile], on: ExternalStreamServer(connectionID: "found", url: absServer)))
      let item = try await nextItemInPlayer(after: attempt)
      _ = try? await item.asset.load(.duration)
      item.become(.failed, error: AVError(.unknown))
    }
    await waitUntil("the failure is shown") { !self.failures.isEmpty }

    XCTAssertEqual(failures.map(\.reason), [.sessionExpired])
    XCTAssertEqual(failures.first?.expiredConnectionID, "found", "its Sign In is for the server that had the book")
    XCTAssertEqual(server.calls, 2, "one retry")
  }

  /// An item that's ready before its status is observed still reports, through the initial value
  func testAnItemAlreadyReadyStillReports() async throws {
    sut = makeManager(makeItem: { asset in
      let item = ControlledPlayerItem(asset: asset)
      item.become(.readyToPlay)
      return item
    })

    sut.load(singleFileBook(), intent: .wantsToPlay(.user))
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }
    await settle()

    XCTAssertEqual(player.playCalls.count, 1)
    XCTAssertFalse(try XCTUnwrap(items.first).isStatusObserved)
  }

  /// Only the player's own item ending counts: another item's end, such as the file it held before,
  /// leaves the book where it is
  func testAnotherItemsEndIsIgnored() async throws {
    let first = try await loadAndPlay(boundBook())
    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    let second = try await nextItemInPlayer(after: 1)
    XCTAssertEqual(sut.currentItem?.currentChapter.index, 2)

    /// The first file again, and an item no player holds
    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    NotificationCenter.default.post(
      name: .AVPlayerItemDidPlayToEndTime,
      object: AVPlayerItem(url: URL(fileURLWithPath: "/dev/null"))
    )
    await settle()

    XCTAssertEqual(sut.currentItem?.currentChapter.index, 2)
    XCTAssertEqual(libraryService.markAsFinishedFlagRelativePathCallsCount, 0, "the book isn't finished")
    XCTAssertEqual(items.count, 2, "nothing else loads")
    XCTAssertTrue(player.currentItem === second)
  }

  /// A load that failed and was reported: the next play loads the book again, and plays it
  func testAFailedLoadReloadsOnTheNextPlay() async throws {
    let first = try await loadUntilInPlayer(singleFileBook(), intent: .wantsToPlay(.user))
    first.become(.failed, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotDecodeContentData))
    await waitUntil("the failure is reported") { !self.failures.isEmpty }

    sut.play()
    let second = try await nextItemInPlayer(after: 1)
    second.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }

    XCTAssertEqual(failures.count, 1)
    XCTAssertTrue(player.currentItem === second)
  }

  /// A stream can fail after it was ready, mid-playback: nothing reports it then, and the next play loads
  /// the book again instead of playing the failed item
  func testAnItemThatFailsAfterItWasReadyReloadsOnTheNextPlay() async throws {
    let first = try await loadAndPlay(streamedBook())
    first.become(.failed, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost))
    sut.pause()
    await settle()
    XCTAssertTrue(failures.isEmpty)

    sut.play()
    let second = try await nextItemInPlayer(after: 1)
    second.become(.readyToPlay)
    await waitUntil("playback starts again") { self.player.playCalls.count == 2 }

    XCTAssertTrue(player.currentItem === second)
  }

  /// The silent reloads come back with each play asked for, and only then
  func testThePlayRefillsTheRetryBudget() async throws {
    let unavailable = NSError(domain: NSURLErrorDomain, code: NSURLErrorResourceUnavailable)
    let first = try await loadUntilInPlayer(singleFileBook(), intent: .wantsToPlay(.user))
    first.become(.failed, error: unavailable)
    let second = try await nextItemInPlayer(after: 1)
    second.become(.failed, error: unavailable)
    await waitUntil("the failure is reported") { self.failures.count == 1 }

    /// The tap after the alert: its load gets a silent reload again
    sut.play()
    let third = try await nextItemInPlayer(after: 2)
    third.become(.failed, error: unavailable)
    let fourth = try await nextItemInPlayer(after: 3)
    await settle()

    XCTAssertEqual(failures.count, 1, "the reload after the tap is silent")
    fourth.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }
  }

  /// Someone taps a cloud book, and another one while the first one's chapters are still being read. The load they left
  /// put its book back in the player, and the time of the one playing was saved as its position
  func testACloudBookLeftWhileItLoads_staysOutOfThePlayer() async throws {
    let sync = SyncServiceProtocolMock()
    sync.isActive = true
    sync.getRemoteFileURLsOfForTypeClosure = { path, _, _ in
      [RemoteFileURL(url: URL(fileURLWithPath: "/nowhere/\(path)"), relativePath: path, type: .book, headers: nil)]
    }
    var chaptersOfTheFirst: CheckedContinuation<Void, Never>?
    libraryService.loadChaptersIfNeededRelativePathAssetClosure = { path, _ in
      guard path == "first.m4b" else { return }
      await withCheckedContinuation { chaptersOfTheFirst = $0 }
    }
    libraryService.getSimpleItemWithClosure = { path in
      SimpleLibraryItem(
        title: path,
        details: "author",
        speed: 1,
        currentTime: 0,
        duration: 100,
        percentCompleted: 0,
        isFinished: false,
        relativePath: path,
        remoteURL: nil,
        artworkURL: nil,
        orderRank: 0,
        parentFolder: nil,
        originalFileName: path,
        lastPlayDate: nil,
        type: .book,
        uuid: "LEGACY_UUID"
      )
    }
    playbackService.getPlayableItemFromClosure = { [unowned self] in singleFileBook($0.relativePath) }
    sut = makeManager(syncService: sync)

    sut.load(singleFileBook("first.m4b", currentTime: 40), intent: .wantsToPlay(.user))
    await waitUntil("the first book's chapters are being read") { chaptersOfTheFirst != nil }
    try await loadAndPlay(singleFileBook("second.m4b"))
    chaptersOfTheFirst?.resume()
    await settle()
    player.reportedTime = 1
    sut.updateTime()

    XCTAssertEqual(sut.currentItem?.relativePath, "second.m4b")
    XCTAssertEqual(playbackService.updatePlaybackTimeItemTimeReceivedArguments?.item.relativePath, "second.m4b")
  }

  // MARK: - The platform

  /// The platform couldn't activate the audio session: the play stops there, and isn't left pending
  func testAFailedActivationStopsThePlay() async throws {
    platform.activates = false
    let item = try await loadUntilInPlayer(singleFileBook(), intent: .wantsToPlay(.user))

    item.become(.readyToPlay)
    await waitUntil("the session is asked for") { self.platform.activations == 1 }
    await settle()

    XCTAssertTrue(player.playCalls.isEmpty)
    XCTAssertFalse(sut.isPlaying)
  }

  /// A pause while the platform is still activating the audio session (the watch's route picker) wins: the
  /// play doesn't start once the activation finishes
  func testAPauseDuringActivationStopsThePlay() async throws {
    platform.holdsActivation = true
    let item = try await loadUntilInPlayer(singleFileBook(), intent: .wantsToPlay(.user))
    item.become(.readyToPlay)
    await waitUntil("the session is asked for") { self.platform.activations == 1 }

    sut.pause()
    platform.finishActivation()
    await settle()

    XCTAssertTrue(player.playCalls.isEmpty)
    XCTAssertFalse(sut.isPlaying)
  }

  /// The pause ends the session 0.1 s later, before a route picker is done: an activation that finishes
  /// after it ends the session again, rather than leave it on with nothing playing
  func testAnActivationFinishingAfterAPauseEndsTheSession() async throws {
    platform.holdsActivation = true
    let item = try await loadUntilInPlayer(singleFileBook(), intent: .wantsToPlay(.user))
    item.become(.readyToPlay)
    await waitUntil("the session is asked for") { self.platform.activations == 1 }

    sut.pause()
    await waitUntil("the pause ends the session") { self.platform.deactivations == 1 }
    platform.finishActivation()

    await waitUntil("the finished activation ends it") { self.platform.deactivations == 2 }
    XCTAssertTrue(player.playCalls.isEmpty)
  }

  // MARK: - A finished book

  /// The user's play on a book that played to its end, still loaded, starts it over from the first chapter
  func testPlayingAFinishedBookStartsItOver() async throws {
    let first = try await loadAndPlay(singleFileBook(currentTime: 60))
    try await playToTheEnd(first)

    sut.play()
    let restarted = try await nextItemInPlayer(after: 1)
    /// A new item starts at its beginning
    player.reportedTime = 0
    restarted.become(.readyToPlay)
    await waitUntil("the book plays again") { self.player.playCalls.count == 2 }

    XCTAssertEqual(sut.currentItem?.currentTime, 0)
    XCTAssertEqual(sut.currentItem?.currentChapter.index, 1)
  }

  /// A play the system makes on a finished book (an interruption ending) leaves it at its end
  func testASystemPlayOnAFinishedBookStaysAtTheEnd() async throws {
    let first = try await loadAndPlay(singleFileBook(currentTime: 60))
    try await playToTheEnd(first)

    sut.play(origin: .system)
    await settle()

    XCTAssertEqual(items.count, 1)
    XCTAssertEqual(player.playCalls.count, 1)
    XCTAssertFalse(sut.isPlaying)
  }

  /// The platform says whether the next book plays when one ends, and whether a finished one starts over
  func testTheNextBookFollowsThePlatformsAutoplaySettings() async throws {
    platform.autoplaysNextBook = true
    platform.restartsFinishedBooks = true
    playbackService.getPlayableItemAfterParentFolderAutoplayedRestartFinishedReturnValue = singleFileBook("next.m4b")
    let first = try await loadAndPlay(singleFileBook(currentTime: 60))

    try await playToTheEnd(first)
    _ = try await nextItemInPlayer(after: 1)

    let lookup = try XCTUnwrap(playbackService.getPlayableItemAfterParentFolderAutoplayedRestartFinishedReceivedArguments)
    XCTAssertTrue(lookup.autoplayed)
    XCTAssertTrue(lookup.restartFinished)
    XCTAssertEqual(sut.currentItem?.relativePath, "next.m4b")
  }

  /// With autoplay off, a book ending doesn't look for the next one
  func testTheNextBookWaitsWhenThePlatformDoesNotAutoplay() async throws {
    playbackService.getPlayableItemAfterParentFolderAutoplayedRestartFinishedReturnValue = singleFileBook("next.m4b")
    let first = try await loadAndPlay(singleFileBook(currentTime: 60))

    try await playToTheEnd(first)
    await settle()

    XCTAssertFalse(playbackService.getPlayableItemAfterParentFolderAutoplayedRestartFinishedCalled)
    XCTAssertEqual(sut.currentItem?.relativePath, "book.m4b")
    XCTAssertEqual(items.count, 1)
  }

  /// After the end-of-chapter timer pauses, a shake resumes playback and re-arms the timer: the platform
  /// listens for it, and a play stops listening
  func testAShakeAfterTheTimerResumesPlayback() async throws {
    try await loadAndPlay(singleFileBook())
    XCTAssertEqual(platform.shakeStops, 1, "a play stops listening for the shake")
    SleepTimer.shared.setTimer(.endOfChapter)

    player.crossBoundary(at: 50)
    XCTAssertEqual(player.pauseCalls, 1)
    let shake = try XCTUnwrap(platform.shakeHandler, "the timer's pause listens for a shake")

    shake()
    await waitUntil("playback resumes") { self.player.playCalls.count == 2 }

    XCTAssertEqual(SleepTimer.shared.state, .endOfChapter)
    XCTAssertEqual(platform.shakeStops, 2)
  }

  /// A finished book's folder progress waits for the app's foreground when the platform says so, and is
  /// updated right away otherwise
  func testFolderProgressWaitsWhenThePlatformDefersIt() {
    sut.currentItem = book("folder/book.m4b", chapters: [chapter(1, start: 0, duration: 50, relativePath: "folder/book.m4b")], parentFolder: "folder")

    platform.defersFolderProgress = true
    sut.markAsCompleted(true)

    XCTAssertEqual(playbackService.markStaleProgressFolderPathReceivedInvocations, ["folder"])
    XCTAssertEqual(libraryService.recursiveFolderProgressUpdateFromCallsCount, 0)

    platform.defersFolderProgress = false
    sut.markAsCompleted(true)

    XCTAssertEqual(libraryService.recursiveFolderProgressUpdateFromReceivedInvocations, ["folder"])
    XCTAssertEqual(playbackService.markStaleProgressFolderPathCallsCount, 1)
  }

  // MARK: - The play-time check, and the play stamp

  /// A sync service that's on, answering the play-time check with `answer`
  private func activeSync(answering answer: SyncableItem?) -> SyncServiceProtocolMock {
    let sync = SyncServiceProtocolMock()
    sync.isActive = true
    sync.newerPlayOfUuidThanReturnValue = answer
    return sync
  }

  /// The server's copy of `singleFileBook()`, played elsewhere at `time`
  private func playElsewhere(at time: TimeInterval) throws -> SyncableItem {
    try SyncResponseFixtures.makeSyncableItem(
      SyncResponseFixtures.itemJSON(
        relativePath: "book.m4b",
        currentTime: time,
        lastPlayDateTimestamp: Date().timeIntervalSince1970,
        uuid: "LEGACY_UUID"
      )
    )
  }

  /// Loads `book` to play with sync off, then turns it on before the item is ready, when the play-time check
  /// runs: the file isn't on disk, and with sync on the load would ask for its cloud URL
  private func loadAndPlay(_ book: PlayableItem, checkingWith sync: SyncServiceProtocolMock, origin: PlayOrigin = .user)
    async throws
  {
    sync.isActive = false
    let item = try await loadUntilInPlayer(book, intent: .wantsToPlay(origin))
    sync.isActive = true
    item.become(.readyToPlay)
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }
  }

  /// The play stamps (`LibraryService.updatePlaybackTime` saved at once, not scheduled)
  private var playStamps: [(relativePath: String, time: Double, date: Date, scheduleSave: Bool)] {
    libraryService.updatePlaybackTimeRelativePathTimeDateScheduleSaveReceivedInvocations.filter { !$0.scheduleSave }
  }

  /// Another device played the book further on: a play the user starts begins there
  func testAUserPlayStartsWhereANewerPlayElsewhereStopped() async throws {
    let sync = activeSync(answering: try playElsewhere(at: 80))
    sut = makeManager(syncService: sync)

    try await loadAndPlay(singleFileBook(currentTime: 10), checkingWith: sync)

    XCTAssertEqual(sync.newerPlayOfUuidThanReceivedArguments?.relativePath, "book.m4b")
    XCTAssertEqual(sync.newerPlayOfUuidThanReceivedArguments?.uuid, "LEGACY_UUID")
    XCTAssertEqual(player.seekTargets.last, 80)
    XCTAssertEqual(sut.currentItem?.currentTime, 80)
    XCTAssertEqual(
      libraryService.createBookmarkAtRelativePathUuidTypeReceivedInvocations.last { $0.type == .skip }?.time,
      10,
      "it leaves the skip bookmark a seek does, at this device's spot"
    )
  }

  /// The server has nothing newer: the play starts where the book is
  func testAPlayStaysWhereItIsWithoutANewerPlayElsewhere() async throws {
    let sync = activeSync(answering: nil)
    sut = makeManager(syncService: sync)

    try await loadAndPlay(singleFileBook(currentTime: 10), checkingWith: sync)

    XCTAssertTrue(sync.newerPlayOfUuidThanCalled)
    XCTAssertFalse(player.seekTargets.contains(80))
    XCTAssertEqual(sut.currentItem?.currentTime, 10)
  }

  /// The player going on with the same book (an interruption ending, a sync reload) doesn't ask
  func testASystemPlayDoesntAskTheServer() async throws {
    let sync = activeSync(answering: try playElsewhere(at: 80))
    sut = makeManager(syncService: sync)

    try await loadAndPlay(singleFileBook(currentTime: 10), checkingWith: sync, origin: .system)

    XCTAssertFalse(sync.newerPlayOfUuidThanCalled)
  }

  /// A book not matched with the server yet (a placeholder uuid) can't be found there by its uuid: no question
  func testABookWithAPlaceholderUuidDoesntAskTheServer() async throws {
    let sync = activeSync(answering: try playElsewhere(at: 80))
    sut = makeManager(syncService: sync)

    try await loadAndPlay(
      singleFileBook(currentTime: 10, uuid: Constants.legacyUuidPlaceholder),
      checkingWith: sync
    )

    XCTAssertFalse(sync.newerPlayOfUuidThanCalled)
    XCTAssertEqual(sut.currentItem?.currentTime, 10)
  }

  /// Autoplay into the next book asks as a user play does: it's another book, maybe listened to elsewhere since
  func testAutoplayIntoTheNextBookAsksTheServer() async throws {
    playbackService.getPlayableItemAfterParentFolderAutoplayedRestartFinishedReturnValue = singleFileBook("next.m4b")
    let sync = activeSync(answering: try playElsewhere(at: 80))
    sut = makeManager(syncService: sync)
    platform.autoplaysNextBook = true
    sync.isActive = false
    let first = try await loadAndPlay(boundBook(currentTime: 60), origin: .system)

    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    let next = try await nextItemInPlayer(after: 1)
    sync.isActive = true
    next.become(.readyToPlay)
    await waitUntil("the next book plays") { self.player.playCalls.count == 2 }

    XCTAssertEqual(sync.newerPlayOfUuidThanReceivedArguments?.relativePath, "next.m4b")
    XCTAssertEqual(sut.currentItem?.relativePath, "next.m4b")
    XCTAssertEqual(sut.currentItem?.currentTime, 80)
  }

  /// A newer play in another file of a volume: the check moves there, and the play that starts once that file is
  /// ready goes on from the check instead of asking again
  func testAMoveIntoAVolumesOtherFileAsksTheServerOnce() async throws {
    let newer = try playElsewhere(at: 80)
    let sync = activeSync(answering: nil)
    sync.newerPlayOfUuidThanClosure = { [sync] _, _, _ in
      /// The other file isn't on disk: with sync on, its load would ask for a cloud URL
      sync.isActive = false
      return newer
    }
    sut = makeManager(syncService: sync)
    sync.isActive = false
    let first = try await loadUntilInPlayer(boundBook(currentTime: 10), intent: .wantsToPlay(.user))
    sync.isActive = true
    first.become(.readyToPlay)

    let second = try await nextItemInPlayer(after: 1)
    XCTAssertEqual(sut.currentItem?.currentChapter.index, 2)
    sync.isActive = true
    second.become(.readyToPlay)
    await waitUntil("playback starts in the other file") { !self.player.playCalls.isEmpty }

    XCTAssertEqual(sync.newerPlayOfUuidThanCallsCount, 1)
  }

  /// A pause while the check's other file loads drops the play that waited for it: the next play asks again
  func testAPauseDuringAMoveIntoAVolumesOtherFileLetsTheNextPlayAskAgain() async throws {
    let newer = try playElsewhere(at: 80)
    let sync = activeSync(answering: nil)
    sync.newerPlayOfUuidThanClosure = { [sync] _, _, _ in
      /// The other file isn't on disk: with sync on, its load would ask for a cloud URL
      sync.isActive = false
      return newer
    }
    sut = makeManager(syncService: sync)
    sync.isActive = false
    let first = try await loadUntilInPlayer(boundBook(currentTime: 10), intent: .wantsToPlay(.user))
    sync.isActive = true
    first.become(.readyToPlay)

    let second = try await nextItemInPlayer(after: 1)
    sut.pause()
    second.become(.readyToPlay)
    await settle()
    XCTAssertTrue(player.playCalls.isEmpty, "the pause wins")

    sync.isActive = true
    sut.play()
    await waitUntil("playback starts") { !self.player.playCalls.isEmpty }

    XCTAssertEqual(sync.newerPlayOfUuidThanCallsCount, 2)
  }

  /// A volume moving on to its next file goes on with the same book: no question
  func testAVolumesNextFileDoesntAskTheServer() async throws {
    let sync = activeSync(answering: try playElsewhere(at: 80))
    sut = makeManager(syncService: sync)
    sync.isActive = false
    let first = try await loadAndPlay(boundBook())

    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: first)
    let second = try await nextItemInPlayer(after: 1)
    sync.isActive = true
    second.become(.readyToPlay)
    await waitUntil("the next file plays") { self.player.playCalls.count == 2 }

    XCTAssertFalse(sync.newerPlayOfUuidThanCalled)
  }

  /// The play stamps its book played now as it starts, saved at once (a "Most recent" list re-fetches then)
  func testAPlayStampsTheBookAsItStarts() async throws {
    try await loadAndPlay(singleFileBook(currentTime: 10))

    XCTAssertEqual(playStamps.last?.relativePath, "book.m4b")
    XCTAssertEqual(playStamps.last?.time, 10)
  }

  /// Loading a book isn't playing it: nothing stamps it played
  func testLoadingABookDoesntStampItPlayed() async throws {
    let item = try await loadUntilInPlayer(singleFileBook(currentTime: 30), intent: .idle)
    item.become(.readyToPlay)
    await settle()

    XCTAssertTrue(playStamps.isEmpty)
    XCTAssertFalse(playbackService.updatePlaybackTimeItemTimeCalled)
  }

  /// The CarPlay Now Playing claim plays muted for an instant and pauses: not a play to stamp
  func testTheNowPlayingClaimDoesntStampTheBook() async throws {
    let item = try await loadUntilInPlayer(singleFileBook(currentTime: 10), intent: .idle)
    item.become(.readyToPlay)
    await settle()

    XCTAssertTrue(sut.claimNowPlayingThenPause())
    await waitUntil("the claim plays") { !self.player.playCalls.isEmpty }

    XCTAssertTrue(playStamps.isEmpty)
  }

  // MARK: - Books

  private func chapter(
    _ index: Int16,
    start: TimeInterval,
    duration: TimeInterval,
    relativePath: String,
    externalURL: URL? = nil,
    chapterOffset: TimeInterval = 0
  ) -> PlayableChapter {
    PlayableChapter(
      title: "chapter \(index)",
      author: "author",
      start: start,
      duration: duration,
      relativePath: relativePath,
      remoteURL: nil,
      externalURL: externalURL,
      index: index,
      chapterOffset: chapterOffset
    )
  }

  private func book(
    _ relativePath: String,
    chapters: [PlayableChapter],
    currentTime: TimeInterval = 0,
    isBoundBook: Bool = false,
    parentFolder: String? = nil,
    uuid: String = "LEGACY_UUID"
  ) -> PlayableItem {
    PlayableItem(
      title: relativePath,
      author: "author",
      chapters: chapters,
      currentTime: currentTime,
      duration: chapters.map(\.end).max() ?? 0,
      relativePath: relativePath,
      uuid: uuid,
      parentFolder: parentFolder,
      percentCompleted: 0,
      lastPlayDate: nil,
      isFinished: false,
      isBoundBook: isBoundBook
    )
  }

  /// One file with two chapters, 0–50 s and 50–100 s. Nothing is on disk: the player never loads it
  private func singleFileBook(
    _ relativePath: String = "book.m4b",
    currentTime: TimeInterval = 0,
    uuid: String = "LEGACY_UUID"
  ) -> PlayableItem {
    book(
      relativePath,
      chapters: [
        chapter(1, start: 0, duration: 50, relativePath: relativePath),
        chapter(2, start: 50, duration: 50, relativePath: relativePath),
      ],
      currentTime: currentTime,
      uuid: uuid
    )
  }

  /// A volume: one file per chapter
  private func boundBook(currentTime: TimeInterval = 0) -> PlayableItem {
    book(
      "volume",
      chapters: [
        chapter(1, start: 0, duration: 50, relativePath: "volume/1.mp3"),
        chapter(2, start: 50, duration: 50, relativePath: "volume/2.mp3"),
      ],
      currentTime: currentTime,
      isBoundBook: true
    )
  }

  /// A volume: a one-chapter file, 0–50 s, then a file holding two chapters, 50–80 s and 80–100 s
  private func nestedVolume(currentTime: TimeInterval = 0) -> PlayableItem {
    book(
      "nested",
      chapters: [
        chapter(1, start: 0, duration: 50, relativePath: "nested/1.mp3"),
        chapter(2, start: 50, duration: 30, relativePath: "nested/2.m4b"),
        chapter(3, start: 80, duration: 20, relativePath: "nested/2.m4b", chapterOffset: 30),
      ],
      currentTime: currentTime,
      isBoundBook: true
    )
  }

  /// A Jellyfin book: it streams from its URL and has no file on disk
  private func streamedBook() -> PlayableItem {
    book(
      "streamed.m4b",
      chapters: [
        chapter(
          1,
          start: 0,
          duration: 100,
          relativePath: "streamed.m4b",
          externalURL: URL(string: "https://jelly.example.com/stream")
        )
      ]
    )
  }

  /// An AudiobookShelf book: its server is asked for the file when it loads, and nothing is on disk
  private func lookedUpBook(connectionID: String = "c1") -> PlayableItem {
    book(
      "looked-up.mp3",
      chapters: [
        PlayableChapter(
          title: "chapter 1",
          author: "author",
          start: 0,
          duration: 100,
          relativePath: "looked-up.mp3",
          remoteURL: nil,
          externalURL: nil,
          index: 1,
          streamLookup: PlayableChapter.StreamLookup(
            server: ExternalStreamServer(connectionID: connectionID, url: absServer),
            itemId: "li_1",
            member: .item
          )
        )
      ]
    )
  }

  /// An AudiobookShelf volume: two files of one item
  private func lookedUpVolume() -> PlayableItem {
    book(
      "looked-up",
      chapters: [0, 1].map { position in
        PlayableChapter(
          title: "chapter \(position + 1)",
          author: "author",
          start: Double(position) * 50,
          duration: 50,
          relativePath: "looked-up/\(position + 1).mp3",
          remoteURL: nil,
          externalURL: nil,
          index: Int16(position + 1),
          streamLookup: PlayableChapter.StreamLookup(
            server: ExternalStreamServer(connectionID: "c1", url: absServer),
            itemId: "li_1",
            member: .volumeBook(fileName: "\(position + 1).mp3", position: position, bookCount: 2)
          )
        )
      },
      isBoundBook: true
    )
  }

  /// The one file `lookedUpBook`'s server lists
  private let absServer = URL(string: "https://abs.example.com")!
  private let lookedUpFile = ExternalStreamFile(path: "api/items/li_1/file/1", name: "01.mp3", duration: 100)

  // MARK: - Driving the manager

  /// Loads `book` and returns its item once `PlayerManager` has handed it to the player
  private func loadUntilInPlayer(
    _ book: PlayableItem,
    intent: PlayIntent,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws -> ControlledPlayerItem {
    let count = items.count
    sut.load(book, intent: intent)
    return try await nextItemInPlayer(after: count, file: file, line: line)
  }

  /// Loads `book` to play, by default as a tap in the library does, makes its item ready and waits
  /// for playback to start
  @discardableResult
  private func loadAndPlay(
    _ book: PlayableItem,
    origin: PlayOrigin = .user,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws -> ControlledPlayerItem {
    let item = try await loadUntilInPlayer(book, intent: .wantsToPlay(origin), file: file, line: line)
    item.become(.readyToPlay)
    await waitUntil("playback starts", file: file, line: line) { !self.player.playCalls.isEmpty }
    return item
  }

  /// Plays `item`, a single-file book's, to its end: the clock at the book's length, then the item's end
  private func playToTheEnd(_ item: ControlledPlayerItem) async throws {
    let duration = try XCTUnwrap(sut.currentItem?.duration)
    player.reportedTime = duration
    player.stopAtItemEnd()
    NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)
    await waitUntil("the book is finished") { self.libraryService.markAsFinishedFlagRelativePathCalled }
  }

  /// Waits for an item beyond the first `count` to reach the player
  private func nextItemInPlayer(
    after count: Int,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws -> ControlledPlayerItem {
    await waitUntil("a new item in the player", file: file, line: line) {
      self.items.count > count && self.player.currentItem === self.items.last
    }
    return try XCTUnwrap(items.count > count ? items.last : nil, file: file, line: line)
  }

  /// Lets the load's hops (a `Task`, `DispatchQueue.main`) run until `condition` holds
  private func waitUntil(
    _ what: String,
    timeout: TimeInterval = 2,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () -> Bool
  ) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      guard Date() < deadline else {
        XCTFail("Timed out waiting until \(what)", file: file, line: line)
        return
      }
      try? await Task.sleep(nanoseconds: 5_000_000)
    }
  }

  /// Gives pending main-queue work time to run, before checking something did NOT happen
  private func settle() async {
    try? await Task.sleep(nanoseconds: 200_000_000)
  }

  private func postInterruption(
    _ type: AVAudioSession.InterruptionType,
    options: AVAudioSession.InterruptionOptions = []
  ) {
    NotificationCenter.default.post(
      name: AVAudioSession.interruptionNotification,
      object: nil,
      userInfo: [
        AVAudioSessionInterruptionTypeKey: type.rawValue,
        AVAudioSessionInterruptionOptionKey: options.rawValue,
      ]
    )
  }

  /// The auto timer on, with the end-of-chapter timer as the one it remembers but not running
  private func rememberEndOfChapterTimer() {
    UserDefaults.standard.set(true, forKey: Constants.UserDefaults.autoTimerEnabled)
    SleepTimer.shared.setTimer(.endOfChapter)
    /// Ends it the way a chapter change does, which keeps it as the remembered one
    NotificationCenter.default.post(name: .chapterChange, object: nil)
  }
}

/// A media server that answers when the test says so, holding a load in `.resolving` until then
@MainActor
private final class HeldStreamLookup: ExternalStreamLooking {
  private var pending: CheckedContinuation<ExternalStreamFiles, Never>?
  private(set) var calls = 0
  private(set) var connectionIDs = [String]()
  private var asked: ExternalStreamServer?
  private(set) var headerRequests = 0
  var headers = ExternalStreamHeaders.headers(["Authorization": "Bearer t"])

  /// A lookup is waiting for its answer
  var isAsked: Bool { pending != nil }

  func files(
    ofItem itemId: String,
    on server: ExternalStreamServer?,
    timeout: TimeInterval
  ) async -> ExternalStreamFiles {
    calls += 1
    asked = server
    server.map { connectionIDs.append($0.connectionID) }
    return await withCheckedContinuation { pending = $0 }
  }

  func headers(
    forConnection connectionID: String,
    afterRejecting rejected: [String: String]?,
    timeout: TimeInterval
  ) async -> ExternalStreamHeaders {
    headerRequests += 1
    return headers
  }

  /// The server asked has these files
  func answer(files: [ExternalStreamFile]) {
    answer(.answered(files, on: asked ?? ExternalStreamServer(connectionID: "found", url: URL(string: "https://found.example.com")!)))
  }

  func answer(_ files: ExternalStreamFiles) {
    let waiting = pending
    pending = nil
    waiting?.resume(returning: files)
  }
}
