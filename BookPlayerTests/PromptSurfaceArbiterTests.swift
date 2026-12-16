//
//  PromptSurfaceArbiterTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation

@testable import BookPlayer
@testable import BookPlayerKit
import XCTest

// MARK: - Playback failure routing

/// One surface tells the user, never two.
@MainActor
final class PlaybackFailureRoutingTests: XCTestCase {
  private final class PresenterSpy: PlaybackFailurePresenting {
    var presentedFailures: [PlaybackFailure] = []
    /// False stands in for a registered car whose interface controller has gone away.
    var canPresent = true

    func presentPlaybackFailure(_ failure: PlaybackFailure) -> Bool {
      guard canPresent else { return false }
      presentedFailures.append(failure)
      return true
    }
  }

  private let failure = PlaybackFailure(
    reason: .streamUnavailable,
    phoneTitle: "Error 1234",
    phoneMessage: "the underlying NSError dump",
    canOfferMediaServers: true
  )

  func testWithoutCarPlayTheFailureWaitsOnThePhone() {
    let playerState = PlayerState()
    let sut = PromptSurfaceArbiter(playerState: playerState, isAppActive: { false })

    sut.routeFailure(failure)

    XCTAssertEqual(playerState.pendingFailure, failure)
  }

  /// The case the whole change exists for: streaming fails in the car with the phone locked.
  /// The old code walked to a foregroundActive UIWindowScene, found none, and dropped it.
  func testCarPlayGetsTheFailureWhenTheAppIsInactive() {
    let playerState = PlayerState()
    let car = PresenterSpy()
    let sut = PromptSurfaceArbiter(playerState: playerState, isAppActive: { false })
    sut.carPlayPresenter = car

    sut.routeFailure(failure)

    XCTAssertEqual(car.presentedFailures, [failure])
    XCTAssertNil(playerState.pendingFailure, "a failure routed to the car leaves nothing behind")
  }

  /// Phone in hand with the car connected — a passenger tapping around, or parked. The car
  /// stays quiet on purpose: CPAlertTemplate is modal on the dashboard until someone taps it.
  func testThePhoneWinsWhenTheAppIsActiveEvenWithCarPlayConnected() {
    let playerState = PlayerState()
    let car = PresenterSpy()
    let sut = PromptSurfaceArbiter(playerState: playerState, isAppActive: { true })
    sut.carPlayPresenter = car

    sut.routeFailure(failure)

    XCTAssertTrue(car.presentedFailures.isEmpty)
    XCTAssertEqual(playerState.pendingFailure, failure)
  }

  /// Registered but unable to present: the interface controller went away between connect and
  /// here. An error must fall back to the phone rather than vanish.
  func testACarThatCannotPresentFallsBackToThePhone() {
    let playerState = PlayerState()
    let car = PresenterSpy()
    car.canPresent = false
    let sut = PromptSurfaceArbiter(playerState: playerState, isAppActive: { false })
    sut.carPlayPresenter = car

    sut.routeFailure(failure)

    XCTAssertTrue(car.presentedFailures.isEmpty)
    XCTAssertEqual(playerState.pendingFailure, failure, "a declined presentation is not a delivered one")
  }

  func testAReleasedPresenterFallsBackToThePhone() {
    let playerState = PlayerState()
    let sut = PromptSurfaceArbiter(playerState: playerState, isAppActive: { false })
    var car: PresenterSpy? = PresenterSpy()
    sut.carPlayPresenter = car
    car = nil

    sut.routeFailure(failure)

    XCTAssertEqual(playerState.pendingFailure, failure)
  }

  /// A newer failure replaces an older one: the second attempt is what the user just did, so
  /// its error is the relevant one.
  func testANewerFailureReplacesThePendingOne() {
    let playerState = PlayerState()
    let sut = PromptSurfaceArbiter(playerState: playerState, isAppActive: { true })
    sut.routeFailure(failure)

    let newer = PlaybackFailure(
      reason: .missingConnection,
      phoneTitle: "Error 5678",
      phoneMessage: nil,
      canOfferMediaServers: false
    )
    sut.routeFailure(newer)

    XCTAssertEqual(playerState.pendingFailure, newer)
  }
}

// MARK: - Surface-specific copy

final class PlaybackFailureCopyTests: XCTestCase {
  private static let phoneTitleSentinel = "Error 1234"
  private static let phoneMessageSentinel = "NSCocoaErrorDomain userInfo={dump}"

  private func failure(_ reason: PlaybackFailure.Reason) -> PlaybackFailure {
    PlaybackFailure(
      reason: reason,
      phoneTitle: Self.phoneTitleSentinel,
      phoneMessage: Self.phoneMessageSentinel,
      canOfferMediaServers: true
    )
  }

  /// The car never shows an error code or an NSError dump, and it points at the one device
  /// where a media server can actually be configured.
  func testTheCarGetsItsOwnLineNotTheTechnicalDetail() {
    for reason in [PlaybackFailure.Reason.missingConnection, .streamUnavailable, .other] {
      let message = failure(reason).carPlayMessage

      XCTAssertFalse(message.isEmpty)
      XCTAssertFalse(
        message.contains(Self.phoneTitleSentinel),
        "an error code has no business on a dashboard"
      )
      XCTAssertFalse(
        message.contains(Self.phoneMessageSentinel),
        "the phone's technical detail must not reach the dashboard"
      )
    }
  }

  /// A host with no saved connection is a different problem from a server that won't answer,
  /// and the car words it differently.
  ///
  /// Asserts the key RESOLVES as well as matching: `.localized` hands back the key itself when
  /// the entry is missing, so comparing two `.localized` calls alone would still pass after
  /// someone deleted the string.
  func testAMissingConnectionGetsItsOwnExplanation() {
    let missing = failure(.missingConnection).carPlayMessage
    let unavailable = failure(.streamUnavailable).carPlayMessage

    XCTAssertEqual(missing, "carplay_missing_connection_message".localized)
    XCTAssertNotEqual(missing, "carplay_missing_connection_message", "the string is missing")

    XCTAssertEqual(unavailable, "carplay_playback_failed_message".localized)
    XCTAssertNotEqual(unavailable, "carplay_playback_failed_message", "the string is missing")

    XCTAssertNotEqual(missing, unavailable, "the two problems read the same to the driver")
  }

  /// The fallback is what `.other` gets — a local file that won't open, no server involved —
  /// and what an unentitled user gets. It must not send either of them to look at a media
  /// server, which is the whole point of gating the other string.
  func testTheFallbackGivesNoMediaServerAdvice() {
    let fallback = failure(.other).carPlayMessage

    XCTAssertFalse(fallback.localizedCaseInsensitiveContains("media server"))
    XCTAssertFalse(fallback.localizedCaseInsensitiveContains("connect"))
  }

  /// The car must not tell a tier that cannot stream to go connect a server — the phone hides
  /// its shortcut for that exact user, and the two surfaces have to agree.
  func testAnUnentitledUserIsNotToldToConnectAServer() {
    let unentitled = PlaybackFailure(
      reason: .missingConnection,
      phoneTitle: Self.phoneTitleSentinel,
      phoneMessage: Self.phoneMessageSentinel,
      canOfferMediaServers: false
    )

    XCTAssertEqual(unentitled.carPlayMessage, "carplay_playback_failed_message".localized)
  }
}

// MARK: - Which copy presents

/// The failure alert hangs off two attachment points (MainView's base and the player's cover),
/// so the binding, not luck, has to decide which copy appears.
@MainActor
final class PromptBindingPrecedenceTests: XCTestCase {
  /// Only the copy in the live presentation context may present.
  func testOnlyOneContextCopyIsEverEligible() {
    let playerState = PlayerState()
    playerState.pendingFailure = PlaybackFailure(
      reason: .other,
      phoneTitle: "t",
      phoneMessage: nil,
      canOfferMediaServers: false
    )

    playerState.isShowingPlayer = false
    XCTAssertTrue(playerState.pendingFailureBinding(whenPlayerVisible: false).wrappedValue)
    XCTAssertFalse(playerState.pendingFailureBinding(whenPlayerVisible: true).wrappedValue)

    playerState.isShowingPlayer = true
    XCTAssertFalse(playerState.pendingFailureBinding(whenPlayerVisible: false).wrappedValue)
    XCTAssertTrue(playerState.pendingFailureBinding(whenPlayerVisible: true).wrappedValue)
  }

  func testClearPromptsRetiresThePendingFailure() {
    let playerState = PlayerState()
    playerState.pendingFailure = PlaybackFailure(
      reason: .other,
      phoneTitle: "t",
      phoneMessage: nil,
      canOfferMediaServers: false
    )

    playerState.clearPrompts()

    XCTAssertNil(playerState.pendingFailure)
  }
}

// MARK: - A server saved on the account

/// A book whose server the user saved on their account asks them to sign in to it, so the
/// phone looks it up before the alert shows.
@MainActor
final class SavedServerFailureTests: XCTestCase {
  private let host = PlayableChapter.UnresolvedHost(
    provider: .audiobookshelf,
    address: "https://abs.example.com",
    hostId: "https://abs.example.com"
  )
  private let saved = SavedIntegrationServer(
    hostId: "https://abs.example.com",
    providerName: "audiobookshelf",
    url: "https://abs.example.com",
    port: nil,
    username: "root",
    headers: [:]
  )

  private func missingConnection(canOfferMediaServers: Bool = true) -> PlaybackFailure {
    PlaybackFailure(
      reason: .missingConnection,
      phoneTitle: "t",
      phoneMessage: "add that server",
      canOfferMediaServers: canOfferMediaServers,
      missingServer: host
    )
  }

  /// The lookup is async: waits for the failure it leads to
  private func pendingFailure(in playerState: PlayerState) async -> PlaybackFailure? {
    for _ in 0..<100 where playerState.pendingFailure == nil {
      await Task.yield()
    }
    return playerState.pendingFailure
  }

  func testASavedServer_isCarriedToTheAlert() async {
    let playerState = PlayerState()
    var asked: [PlayableChapter.UnresolvedHost] = []
    let sut = PromptSurfaceArbiter(
      playerState: playerState,
      isAppActive: { true },
      savedServerLookup: { host in
        asked.append(host)
        return self.saved
      }
    )

    sut.routeFailure(missingConnection())

    let shown = await pendingFailure(in: playerState)
    XCTAssertEqual(shown?.savedServer, saved)
    XCTAssertEqual(asked, [host])
  }

  func testNothingSaved_showsTheUsualAlert() async {
    let playerState = PlayerState()
    let sut = PromptSurfaceArbiter(playerState: playerState, isAppActive: { true }, savedServerLookup: { _ in nil })

    sut.routeFailure(missingConnection())

    let shown = await pendingFailure(in: playerState)
    XCTAssertEqual(shown, missingConnection(), "the add-server alert, nothing saved on it")
  }

  /// A tier that can't stream gets no shortcut at all, and other failures have no server to
  /// look up: neither asks the API
  func testOnlyAMissingServerThatCanBeAdded_isLookedUp() {
    let playerState = PlayerState()
    var lookups = 0
    let sut = PromptSurfaceArbiter(
      playerState: playerState,
      isAppActive: { true },
      savedServerLookup: { _ in
        lookups += 1
        return self.saved
      }
    )
    let other = PlaybackFailure(reason: .streamUnavailable, phoneTitle: "t", phoneMessage: nil, canOfferMediaServers: true)

    sut.routeFailure(missingConnection(canOfferMediaServers: false))
    XCTAssertEqual(playerState.pendingFailure, missingConnection(canOfferMediaServers: false))
    sut.routeFailure(other)
    XCTAssertEqual(playerState.pendingFailure, other)

    XCTAssertEqual(lookups, 0)
  }

  /// A lookup that answers after a newer failure was shown doesn't replace it
  func testALateLookup_neverReplacesANewerFailure() async {
    let playerState = PlayerState()
    let (answers, continuation) = AsyncStream<SavedIntegrationServer?>.makeStream()
    let sut = PromptSurfaceArbiter(
      playerState: playerState,
      isAppActive: { true },
      savedServerLookup: { _ in
        var iterator = answers.makeAsyncIterator()
        return await iterator.next() ?? nil
      }
    )
    let newer = PlaybackFailure(reason: .other, phoneTitle: "newer", phoneMessage: nil, canOfferMediaServers: false)

    sut.routeFailure(missingConnection())
    await Task.yield()
    sut.routeFailure(newer)
    continuation.yield(saved)
    continuation.finish()
    for _ in 0..<50 { await Task.yield() }

    XCTAssertEqual(playerState.pendingFailure, newer)
  }

  /// A lookup that answers after the prompts were retired (the player opened or closed, a book
  /// started playing) shows nothing
  func testALateLookup_afterThePromptsWereCleared_showsNothing() async {
    let playerState = PlayerState()
    let (answers, continuation) = AsyncStream<SavedIntegrationServer?>.makeStream()
    let sut = PromptSurfaceArbiter(
      playerState: playerState,
      isAppActive: { true },
      savedServerLookup: { _ in
        var iterator = answers.makeAsyncIterator()
        return await iterator.next() ?? nil
      }
    )

    sut.routeFailure(missingConnection())
    await Task.yield()
    playerState.clearPrompts()
    continuation.yield(saved)
    continuation.finish()
    for _ in 0..<50 { await Task.yield() }

    XCTAssertNil(playerState.pendingFailure)
  }
}
