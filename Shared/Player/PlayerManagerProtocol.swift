//
//  PlayerManagerProtocol.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 3/10/24.
//  Copyright © 2024 BookPlayer LLC. All rights reserved.
//

import Combine
import Foundation

/// Who asked for playback. Only a play the user asked for arms the remembered sleep timer
public enum PlayOrigin: Equatable {
  case user
  /// A start the player makes on the book it has: an interruption ending, a bound book's next file, a sync
  /// reload, the CarPlay Now Playing claim
  case system
  /// Autoplay moving on to the next book: a start the player makes, like `.system`, but into another book, which
  /// another device may have played since, so its play asks the server first like the user's (decided 2026-12-01)
  case autoplay
}

/// Whether the player should be playing once its item can, and who asked for it
public enum PlayIntent: Equatable {
  case idle
  /// `movedToNewerPlay`: the play-time check found a newer play from another device in another file of the book
  /// and moved there (`moveToNewerPlay`), so the play starts in that file once it's ready, without asking the
  /// server again. Only the player sets it
  case wantsToPlay(PlayOrigin, movedToNewerPlay: Bool = false)
}

/// sourcery: AutoMockable
@MainActor
public protocol PlayerManagerProtocol: AnyObject {
  var currentItem: PlayableItem? { get set }
  var currentSpeed: Float { get set }
  var isPlaying: Bool { get }

  /// Loads `item`, and plays it once it's ready when `intent` wants to
  func load(_ item: PlayableItem, intent: PlayIntent)
  func awaitCurrentLoad() async
  func hasLoadedBook() -> Bool

  func playPreviousItem()
  func playNextItem(autoPlayed: Bool, shouldAutoplay: Bool)
  /// A play the user asked for
  func play()
  func play(origin: PlayOrigin)
  func playPause()
  func pause()
  func stop()
  /// A press of a skip button: the interval in Settings, stopping at the chapter's limits, or a whole chapter
  func rewind()
  func forward()
  func skipToNextChapter()
  func skipToPreviousChapter()
  /// An amount the user stated (Siri, Shortcuts, a URL): exactly that far, across chapters; negative goes back.
  /// It never plays or pauses
  func skip(by interval: TimeInterval)
  func jumpTo(_ time: Double, recordBookmark: Bool)
  func jumpToChapter(_ chapter: PlayableChapter)
  /// Rebuild `currentItem` from storage (and re-bind the chapter subscription) so externally
  /// changed data — e.g. re-parsed chapters — takes effect. Preserves playback position.
  func reloadCurrentItem()
  func markAsCompleted(_ flag: Bool)
  func setSpeed(_ newValue: Float)
  func setBoostVolume(_ newValue: Bool)

  func currentSpeedPublisher() -> AnyPublisher<Float, Never>
  func isPlayingPublisher() -> AnyPublisher<Bool, Never>
  func currentItemPublisher() -> AnyPublisher<PlayableItem?, Never>
}

