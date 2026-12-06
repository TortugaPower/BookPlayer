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
      /// The same style as the Sign in with Apple button above it, so the two read as a pair of equal options
      GoogleSignInButtonLabel(style: theme.useDarkVariant ? .white : .black)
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

/// Drawn to match the Sign in with Apple button above it, as Google's branding guidelines ask for
/// similar size and weight next to other sign-in buttons (developers.google.com/identity/branding-guidelines):
/// the same pill and 46 pt height, a pure black or white fill and title, the title Apple draws at this
/// height (18 pt Medium), and Apple's logo size and gap (its logo is 13 pt tall, 7 pt before the title),
/// all measured on device. That departs from Google's own button on purpose (decided): its #131314 and
/// #1F1F1F tones and grey border looked dim next to Apple's, and its 20 pt "G" dwarfed Apple's logo.
///
/// The "G" is the standard-color logo from Google's asset bundle (`signin-assets.zip`, iOS PNGs; its
/// SVGs draw it with masks and blurs an asset catalog can't render). The bundle's copies on the light
/// and dark fills were combined into one transparent image, so it sits on either fill. Don't recolor
/// or redraw it. The title uses the system font rather than Google Sans and, unlike Apple's, grows
/// with Dynamic Type
struct GoogleSignInButtonLabel: View {
  /// Named like `SignInWithAppleButton.Style`: white on dark backgrounds, black on light ones
  enum Style {
    case white, black

    var fill: Color { self == .white ? .white : .black }
    var title: Color { self == .white ? .black : .white }
  }

  let style: Style

  @ScaledMetric(relativeTo: .body) private var titleSize: CGFloat = 18

  var body: some View {
    HStack(spacing: 7) {
      Image("GoogleLogo")
        .resizable()
        .frame(width: 14, height: 14)
        .accessibilityHidden(true)

      Text("google_signin_link".localized)
        .font(.system(size: titleSize, weight: .medium))
        .foregroundStyle(style.title)
        .multilineTextAlignment(.center)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity, minHeight: 46)
    .background(Capsule().fill(style.fill))
    .contentShape(Capsule())
    .accessibilityElement(children: .combine)
  }
}

#Preview {
  VStack(spacing: 12) {
    GoogleSignInButtonLabel(style: .white)
    GoogleSignInButtonLabel(style: .black)
  }
  .padding()
  .background(Color.gray.opacity(0.3))
}
