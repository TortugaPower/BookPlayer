//
//  PlaybackFailure.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation

/// A playback failure on its way to whichever surface the user is on.
///
/// Carries the REASON rather than finished copy: the phone and the car word it differently and
/// offer different actions, so rendering belongs to the presenter. `PlayerManager` raises this
/// from two async paths — the metadata load and the player item's KVO status — long after the
/// caller that started playback has gone, which is why it cannot present the alert itself.
public struct PlaybackFailure: Equatable {
  public enum Reason: Equatable {
    /// No saved connection on this device matches the item's host: the server was never added
    /// here, or it was removed. Adding it in Media Servers is the fix.
    case missingConnection
    /// A stream URL resolved and playback still failed — server unreachable, network gone, or
    /// a token that no longer works — or the server had no file for it.
    case streamUnavailable
    /// The server rejected the saved token when asked for the item's files, and no cloud copy
    /// could play it instead. Signing in again in Media Servers is the fix.
    case sessionExpired
    /// Everything else: a local file that won't open, an unrecognized AVFoundation error.
    case other
  }

  public let reason: Reason
  /// Title and body exactly as the phone has always shown them, error code and `NSError` dump
  /// included — they are worth keeping for support threads. The exceptions say what to do
  /// instead: a missing connection whose address is known, on a tier that can stream
  /// (`canOfferMediaServers`), names the server to add; an expired session says to sign in
  /// again; and a server that was asked and didn't serve the book says so, there being no
  /// AVFoundation error to show. Neither reaches
  /// the car, which words its own single line: a domain and a `userInfo` dump is not dashboard
  /// copy.
  public let phoneTitle: String
  public let phoneMessage: String?
  /// Whether the Media Servers shortcut can actually fix this one. False when the tier cannot
  /// stream at all, since adding a server would not help.
  public let canOfferMediaServers: Bool
  /// The server the book needs, when no saved connection here matches it
  /// (`.missingConnection`): the Media Servers shortcut looks it up among the servers the user
  /// saved on the BookPlayer API, to open the connect form filled in
  public var missingServer: PlayableChapter.UnresolvedHost?
  /// `missingServer` as the user saved it on their BookPlayer account, when they did: the phone
  /// then asks them to sign in to it, the address already known. Looked up by the app before
  /// the failure is shown
  public var savedServer: SavedIntegrationServer?

  /// What the car says. One line, no error codes, and it always points at the phone — the car
  /// is never where a media server gets configured.
  ///
  /// Gated on `canOfferMediaServers` for the same reason the phone hides its shortcut: telling
  /// a tier that cannot stream to go connect a server is advice that leads nowhere. The two
  /// surfaces have to agree on that, or they hold different answers to one decision.
  public var carPlayMessage: String {
    switch reason {
    case .missingConnection where canOfferMediaServers:
      return "carplay_missing_connection_message".localized
    // A one-step fix, and the car shows the failure in place of the phone
    case .sessionExpired where canOfferMediaServers:
      return "carplay_session_expired_message".localized
    case .missingConnection, .streamUnavailable, .sessionExpired, .other:
      return "carplay_playback_failed_message".localized
    }
  }
}
