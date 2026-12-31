//
//  PlaybackAlerts.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import SwiftUI

/// Every alert the player raises, declared once and attached twice.
///
/// A `fullScreenCover` is its own presentation context: an alert attached beneath it cannot
/// present over it, and one attached inside it does not exist while the player is closed —
/// and playback starts (and fails) from the mini-player, CarPlay, remote commands and
/// last-book restore, not just from the open player. So both copies have to exist, and
/// `whenPlayerVisible` is what guarantees exactly one of them is ever eligible.
///
/// Bundling them keeps the number of attachment points at two no matter how many alerts the
/// player grows.
struct PlaybackAlerts: ViewModifier {
  let playerState: PlayerState
  /// Which of the two presentation contexts this copy lives in.
  let whenPlayerVisible: Bool

  @Environment(\.syncedMediaServers) private var syncedServers

  func body(content: Content) -> some View {
    /// Read the flag in `body`, not only inside the Binding getter: with `@Observable`, the
    /// thing that registers this modifier as a dependency is a read during body evaluation,
    /// and this is the only state that makes it present at all.
    _ = playerState.pendingFailure

    return content
      .alert(
        playerState.pendingFailure?.phoneTitle ?? "",
        isPresented: playerState.pendingFailureBinding(whenPlayerVisible: whenPlayerVisible),
        presenting: playerState.pendingFailure
      ) { failure in
        /// No `.cancel` role, matching `BPActionItem.okAction` and the CarPlay copy: the role
        /// would emphasize Media Servers over OK and add outside-tap dismissal, neither of
        /// which the UIKit alert this replaced did.
        Button("ok_button") {}
        if failure.canOfferMediaServers {
          /// An expired session goes straight to that server's sign-in, on to the password
          if failure.reason == .sessionExpired, let connectionID = failure.expiredConnectionID {
            Button("integration_sign_in_button") {
              NotificationCenter.default.post(name: .signInToMediaServer, object: connectionID)
            }
          /// So does a server that isn't connected here
          } else if let host = failure.missingHost, host.provider != nil {
            Button("integration_connect_button") {
              NotificationCenter.default.post(name: .connectMediaServer, object: host)
            }
          } else {
            Button("media_servers_title") {
              NotificationCenter.default.post(name: .showMediaServers, object: nil)
            }
          }
        }
      } message: { failure in
        if let message = message(for: failure) {
          Text(message)
        }
      }
  }

  /// With the address the account has for the server Connect opens: a Jellyfin book only carries its server's id, and a
  /// server can have moved since the book was added
  private func message(for failure: PlaybackFailure) -> String? {
    guard
      let host = failure.missingHost,
      let provider = host.provider,
      let server = syncedServers?.serverToConnect(for: host)
    else { return failure.phoneMessage }

    return String(
      format: "integration_error_missing_connection_address".localized,
      provider.displayName,
      server.url.absoluteString
    )
  }
}

extension View {
  func playbackAlerts(
    playerState: PlayerState,
    whenPlayerVisible: Bool
  ) -> some View {
    modifier(
      PlaybackAlerts(
        playerState: playerState,
        whenPlayerVisible: whenPlayerVisible
      )
    )
  }
}
