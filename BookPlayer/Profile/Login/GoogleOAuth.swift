//
//  GoogleOAuth.swift
//  BookPlayer
//
//  Created by Pedro Iniguez on 12/3/26.
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Foundation

/// Sign in with Google for a native app: authorization code + PKCE (S256) in the system browser,
/// then the code traded for an ID token, which `/v1/user/login` verifies (it tells Google's tokens
/// from Apple's by their issuer). No SDK: an iOS OAuth client has no secret, so the exchange is
/// one form POST. The PKCE helpers are Hardcover's (`HardcoverOAuth`), which does the same dance
enum GoogleOAuth {
  /// The iOS OAuth client in BookPlayer's Google Cloud project (`<number>-<hash>.apps.googleusercontent.com`).
  /// Set per build in the xcconfig's `BP_GOOGLE_CLIENT_ID` (Xcode Cloud writes it from its
  /// environment), always set. The server only accepts ID tokens for the clients in its
  /// `GOOGLE_CLIENT_ID`, so this one must be listed there too. Read without the crashing
  /// `configurationValue(for:)`, like Hardcover's, so a local xcconfig copied before the key existed
  /// still launches; signing in with Google just fails there
  static let clientId: String =
    (try? Bundle.main.configurationValue(for: ConfigurationKeys.googleClientId.rawValue)) ?? ""

  static let authorizeURL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
  static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!

  /// `email` because the server refuses a Google sign-in without one
  static let scopes = ["openid", "email"]

  /// Google's redirect scheme for an iOS client: its id with the dot-separated parts reversed,
  /// `com.googleusercontent.apps.<number>-<hash>`. Google accepts any path under it
  static func callbackScheme(for clientId: String) -> String {
    clientId.split(separator: ".").reversed().joined(separator: ".")
  }

  static func redirectURI(for clientId: String) -> String {
    "\(callbackScheme(for: clientId)):/oauth2redirect"
  }
}

/// One sign-in attempt: open `url`, then read the redirect with the attempt that asked for it
struct GoogleAuthorizationAttempt: Equatable {
  let url: URL
  let state: String
  let codeVerifier: String
  let clientId: String

  var callbackScheme: String { GoogleOAuth.callbackScheme(for: clientId) }
  var redirectURI: String { GoogleOAuth.redirectURI(for: clientId) }
}

enum GoogleOAuthError: Error, Equatable {
  /// The redirect doesn't belong to this attempt: its code must never be exchanged
  case stateMismatch
  case missingCode
  /// The token endpoint answered without an `id_token`
  case missingIDToken
  /// Google's `error` from the redirect or the token endpoint (`access_denied` when the user declined)
  case server(code: String, description: String?)
  case http(Int)

  /// The user turned the consent screen down: as quiet as closing the sheet
  var isDeclined: Bool {
    if case .server(code: "access_denied", _) = self { return true }
    return false
  }
}

extension GoogleOAuthError: LocalizedError {
  var errorDescription: String? {
    "google_signin_failed_message".localized
  }
}

// MARK: - Authorize request, redirect and token exchange

extension GoogleOAuth {
  /// Builds the authorize URL with a fresh PKCE verifier and `state`.
  /// `randomBytes` is injectable so tests get a known verifier
  static func makeAuthorization(
    clientId: String = clientId,
    randomBytes: (Int) -> [UInt8] = HardcoverOAuth.secureRandomBytes
  ) -> GoogleAuthorizationAttempt {
    let codeVerifier = HardcoverOAuth.base64URL(Data(randomBytes(32)))
    let state = HardcoverOAuth.base64URL(Data(randomBytes(16)))

    var components = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)!
    components.queryItems = [
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "client_id", value: clientId),
      URLQueryItem(name: "redirect_uri", value: redirectURI(for: clientId)),
      URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
      URLQueryItem(name: "state", value: state),
      URLQueryItem(name: "code_challenge", value: HardcoverOAuth.codeChallenge(for: codeVerifier)),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
      /// Lets someone signed in to several Google accounts pick which one
      URLQueryItem(name: "prompt", value: "select_account"),
    ]

    return GoogleAuthorizationAttempt(
      url: components.url!,
      state: state,
      codeVerifier: codeVerifier,
      clientId: clientId
    )
  }

  /// The authorization code in the redirect back to the app. `state` is checked before anything
  /// else, errors included, so a forged redirect can't pass for this attempt's
  static func authorizationCode(
    from redirect: URL,
    for attempt: GoogleAuthorizationAttempt
  ) throws -> String {
    let queryItems = URLComponents(url: redirect, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func value(_ name: String) -> String? {
      queryItems.first(where: { $0.name == name })?.value
    }

    guard value("state") == attempt.state else {
      throw GoogleOAuthError.stateMismatch
    }

    if let error = value("error") {
      throw GoogleOAuthError.server(code: error, description: value("error_description"))
    }

    guard let code = value("code"), !code.isEmpty else {
      throw GoogleOAuthError.missingCode
    }

    return code
  }

  static func tokenRequest(code: String, attempt: GoogleAuthorizationAttempt) -> URLRequest {
    let body = HardcoverOAuth.formEncode([
      "grant_type": "authorization_code",
      "code": code,
      "code_verifier": attempt.codeVerifier,
      "client_id": attempt.clientId,
      "redirect_uri": attempt.redirectURI,
    ])

    var request = URLRequest(url: tokenURL)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.httpBody = Data(body.utf8)
    return request
  }

  /// The ID token in a token endpoint answer
  static func idToken(from data: Data, response: URLResponse) throws -> String {
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    let body = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]

    guard (200...299).contains(status) else {
      if let error = body["error"] as? String {
        throw GoogleOAuthError.server(code: error, description: body["error_description"] as? String)
      }
      throw GoogleOAuthError.http(status)
    }

    guard let idToken = body["id_token"] as? String, !idToken.isEmpty else {
      throw GoogleOAuthError.missingIDToken
    }

    return idToken
  }

  /// Runs the whole sign-in and returns Google's ID token for `/v1/user/login`.
  /// - Parameters:
  ///   - authenticate: opens the authorize page and returns the redirect back to the app
  ///   - send: performs the token request
  static func signIn(
    clientId: String = clientId,
    authenticate: (GoogleAuthorizationAttempt) async throws -> URL,
    send: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
  ) async throws -> String {
    let attempt = makeAuthorization(clientId: clientId)
    let redirect = try await authenticate(attempt)
    let code = try authorizationCode(from: redirect, for: attempt)
    let (data, response) = try await send(tokenRequest(code: code, attempt: attempt))
    return try idToken(from: data, response: response)
  }
}
