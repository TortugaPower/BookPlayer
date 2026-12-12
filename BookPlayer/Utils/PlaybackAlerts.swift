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

  func body(content: Content) -> some View {
    /// Read the flag in `body`, not only inside the Binding getter: with `@Observable`, the
    /// thing that registers this modifier as a dependency is a read during body evaluation,
    /// and this is the only state that makes it present at all.
    _ = playerState.pendingFailure

    return content
      .alert(
        playerState.pendingFailure?.alertTitle ?? "",
        isPresented: playerState.pendingFailureBinding(whenPlayerVisible: whenPlayerVisible),
        presenting: playerState.pendingFailure
      ) { failure in
        /// No `.cancel` role, matching `BPActionItem.okAction` and the CarPlay copy: the role
        /// would emphasize Media Servers over OK and add outside-tap dismissal, neither of
        /// which the UIKit alert this replaced did.
        if let server = failure.savedServer {
          Button("cancel_button") {}
          Button("integration_sign_in_button") {
            NotificationCenter.default.post(name: .showMediaServerSignIn, object: server)
          }
        } else {
          Button("ok_button") {}
          if failure.canOfferMediaServers {
            Button("media_servers_title") {
              NotificationCenter.default.post(name: .showMediaServers, object: nil)
            }
          }
        }
      } message: { failure in
        if let message = failure.alertMessage {
          Text(message)
        }
      }
  }
}

private extension PlaybackFailure {
  /// A server saved on the user's account only needs its password here: said in place of
  /// "add that server"
  var alertTitle: String {
    guard savedServer != nil, let provider = missingServer?.provider else { return phoneTitle }
    return String(format: "integration_saved_server_signin_title".localized, provider.displayName)
  }

  var alertMessage: String? {
    guard let savedServer else { return phoneMessage }
    return String(format: "integration_saved_server_signin_message".localized, savedServer.formURL)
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
