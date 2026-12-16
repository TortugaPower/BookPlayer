//
//  PromptSurfaceArbiter.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import UIKit

/// A surface that can tell the user playback failed.
///
/// Returns whether it actually presented: a registered CarPlay manager that cannot put a
/// template on screen (its interface controller went away between connect and here) has to say
/// so, or the failure disappears instead of falling back to the phone. Deliberately NOT
/// `@discardableResult` — discarding the answer is the bug.
///
/// Takes the failure rather than a rendered alert, because the two surfaces answer it
/// differently: the phone offers the Media Servers shortcut and prints the underlying error,
/// the car shows one line and an OK, since neither configuring a server nor reading an
/// `NSError` dump is something to do while driving.
@MainActor
protocol PlaybackFailurePresenting: AnyObject {
  func presentPlaybackFailure(_ failure: PlaybackFailure) -> Bool
}

/// Decides WHICH surface tells the user playback failed — and only one ever does.
///
/// A failure belongs to whichever surface received it, and the other never sees it. Two
/// surfaces each applying half a rule left a gap: the car presented when the app was inactive,
/// while the phone had already raised its own flag, so a driver who dismissed the car alert got
/// told again on unlocking the phone.
///
/// Created eagerly next to `PlayerState`, not with `CoreServices`: CarPlay registers itself
/// here from `connect()`, which on a cold launch into the car can run before the services
/// exist, so the ordering can't matter.
@MainActor
final class PromptSurfaceArbiter {
  /// Set by CarPlayManager on connect, cleared on disconnect.
  weak var carPlayPresenter: PlaybackFailurePresenting?

  private let playerState: PlayerState
  private let isAppActive: () -> Bool
  /// The server a book needs, as the user saved it on their BookPlayer account; nil when they
  /// didn't, or it can't be read now
  private let savedServerLookup: ((PlayableChapter.UnresolvedHost) async -> SavedIntegrationServer?)?
  /// Bumped by every failure, the car's included, so a lookup that outlives a newer failure
  /// doesn't replace it
  private var routedFailures = 0

  init(
    playerState: PlayerState,
    isAppActive: @escaping () -> Bool = { UIApplication.shared.applicationState == .active },
    savedServerLookup: ((PlayableChapter.UnresolvedHost) async -> SavedIntegrationServer?)? = nil
  ) {
    self.playerState = playerState
    self.isAppActive = isAppActive
    self.savedServerLookup = savedServerLookup
  }

  /// The car only when the phone can't show it. The car is deliberately NOT given a copy when
  /// the app is active: `CPAlertTemplate` is modal on the dashboard until someone taps it, so a
  /// failure caused by a passenger tapping around in the app would block the driver's screen.
  /// The cost is that a failure raised from the car while the app happens to be foregrounded
  /// lands on the phone — accepted, rather than putting modal templates in front of a driver.
  func routeFailure(_ failure: PlaybackFailure) {
    routedFailures += 1

    if let carPlayPresenter, !isAppActive(), carPlayPresenter.presentPlaybackFailure(failure) {
      return
    }

    // A book whose server is saved on the user's account asks them to sign in to it, so the
    // phone looks it up first. The car's line is the same either way
    guard
      failure.reason == .missingConnection,
      failure.canOfferMediaServers,
      let host = failure.missingServer,
      let savedServerLookup
    else {
      playerState.pendingFailure = failure
      return
    }

    let routed = routedFailures
    let cleared = playerState.promptsCleared
    Task { [weak self] in
      var failure = failure
      failure.savedServer = await savedServerLookup(host)
      // Dropped when the prompts were retired meanwhile (the player opened or closed, a book
      // started), as the alert itself would have been
      guard let self, self.routedFailures == routed, self.playerState.promptsCleared == cleared else { return }
      self.playerState.pendingFailure = failure
    }
  }
}
