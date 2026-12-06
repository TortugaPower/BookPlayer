//
//  GoogleSignInLink.swift
//  BookPlayer
//
//  Created by Pedro Iniguez on 12/3/26.
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import AuthenticationServices
import BookPlayerKit
import SwiftUI

/// Sign in with Google, next to Sign in with Apple. Shown only when the build carries a Google
/// client id (`GoogleOAuth.isConfigured`)
struct GoogleSignInLink: View {
  @Environment(\.loadingState) private var loadingState
  @Environment(\.accountService) private var accountService
  @Environment(\.webAuthenticationSession) private var webAuthenticationSession
  @EnvironmentObject private var theme: ThemeViewModel

  var handleSignIn: (_ hasSubscription: Bool) -> Void

  var body: some View {
    Button(action: signIn) {
      GoogleSignInButtonLabel(style: theme.useDarkVariant ? .dark : .light)
    }
    .buttonStyle(.plain)
    .disabled(loadingState.show)
    .padding(.horizontal, Spacing.M)
  }

  /// Google's page in the shared browser session, so someone already signed in to Google in Safari
  /// only picks an account
  private func signIn() {
    let webAuthenticationSession = webAuthenticationSession

    Task {
      do {
        let idToken = try await GoogleOAuth.signIn { attempt in
          let redirect = try await webAuthenticationSession.authenticate(
            using: attempt.url,
            callback: .customScheme(attempt.callbackScheme),
            preferredBrowserSession: nil,
            additionalHeaderFields: [:]
          )
          /// Google's sheet is gone, but the code still has to become a token and then a sign-in:
          /// show that it's working, and keep the button from starting a second attempt meanwhile
          loadingState.show = true
          return redirect
        }

        let account = try await accountService.login(with: idToken)
        loadingState.show = false

        handleSignIn(account?.hasSubscription == true)
      } catch {
        loadingState.show = false

        /// Closing the sheet, or turning down Google's consent screen, is the user's choice: nothing to report
        if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { return }
        if (error as? GoogleOAuthError)?.isDeclined == true { return }

        loadingState.error = error
      }
    }
  }
}

/// The button as Google's branding guidelines draw it (developers.google.com/identity/branding-guidelines):
/// one of its themes' fill, stroke and text colors, the standard-color "G" at 20 pt, and its iOS
/// padding (16 before the logo, 12 between logo and text, 16 after the text). The pill shape and
/// the 46 pt height match the Sign in with Apple button above it, as the guidelines ask for
/// similar size and weight next to other sign-in buttons.
///
/// The "G" comes from Google's asset bundle (`signin-assets.zip`, iOS PNGs), cropped to the logo
/// on each theme's own fill: their SVGs draw it with masks and blurs an asset catalog can't
/// render. So the logo image must stay on its theme's `fill`. Don't recolor, redraw or resize it.
/// The text uses the system font in the guidelines' Medium weight rather than Google Sans, and
/// follows Dynamic Type
struct GoogleSignInButtonLabel: View {
  enum Style {
    case light, dark

    var fill: Color {
      switch self {
      case .light: Color(hex: 0xFFFFFF)
      case .dark: Color(hex: 0x131314)
      }
    }

    var stroke: Color {
      switch self {
      case .light: Color(hex: 0x747775)
      case .dark: Color(hex: 0x8E918F)
      }
    }

    var text: Color {
      switch self {
      case .light: Color(hex: 0x1F1F1F)
      case .dark: Color(hex: 0xE3E3E3)
      }
    }

    var logo: String {
      switch self {
      case .light: "GoogleLogoLight"
      case .dark: "GoogleLogoDark"
      }
    }
  }

  let style: Style

  var body: some View {
    HStack(spacing: 12) {
      Image(style.logo)
        .resizable()
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)

      Text("google_signin_link".localized)
        .bpFont(.body)
        .fontWeight(.medium)
        .foregroundStyle(style.text)
        .multilineTextAlignment(.center)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity, minHeight: 46)
    .background(Capsule().fill(style.fill))
    .overlay(Capsule().strokeBorder(style.stroke, lineWidth: 1))
    .contentShape(Capsule())
    .accessibilityElement(children: .combine)
  }
}

private extension Color {
  init(hex: UInt32) {
    self.init(
      red: Double((hex >> 16) & 0xFF) / 255,
      green: Double((hex >> 8) & 0xFF) / 255,
      blue: Double(hex & 0xFF) / 255
    )
  }
}

#Preview {
  VStack(spacing: 12) {
    GoogleSignInButtonLabel(style: .light)
    GoogleSignInButtonLabel(style: .dark)
  }
  .padding()
  .background(Color.gray.opacity(0.3))
}
