//
//  GoogleOAuthTests.swift
//  BookPlayerTests
//
//  Created by Pedro Iniguez on 12/3/26.
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

@testable import BookPlayer
import XCTest

class GoogleOAuthTests: XCTestCase {
  private let clientId = "123456-abcdef.apps.googleusercontent.com"

  // MARK: - Redirect scheme

  func testCallbackSchemeIsTheReversedClientId() {
    XCTAssertEqual(GoogleOAuth.callbackScheme(for: clientId), "com.googleusercontent.apps.123456-abcdef")
    XCTAssertEqual(
      GoogleOAuth.redirectURI(for: clientId),
      "com.googleusercontent.apps.123456-abcdef:/oauth2redirect"
    )
  }

  // MARK: - Authorize URL

  func testAuthorizationURLCarriesPKCEAndState() throws {
    let attempt = GoogleOAuth.makeAuthorization(
      clientId: clientId,
      randomBytes: { [UInt8](repeating: 0, count: $0) }
    )

    XCTAssertEqual(attempt.codeVerifier, String(repeating: "A", count: 43))
    XCTAssertEqual(attempt.state, String(repeating: "A", count: 22))
    XCTAssertEqual(attempt.callbackScheme, "com.googleusercontent.apps.123456-abcdef")

    let components = try XCTUnwrap(URLComponents(url: attempt.url, resolvingAgainstBaseURL: false))
    XCTAssertEqual(components.host, "accounts.google.com")
    XCTAssertEqual(components.path, "/o/oauth2/v2/auth")

    let params = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    XCTAssertEqual(params["response_type"], "code")
    XCTAssertEqual(params["client_id"], clientId)
    XCTAssertEqual(params["redirect_uri"], "com.googleusercontent.apps.123456-abcdef:/oauth2redirect")
    XCTAssertEqual(params["scope"], "openid email")
    XCTAssertEqual(params["state"], attempt.state)
    XCTAssertEqual(params["code_challenge"], "DwBzhbb51LfusnSGBa_hqYSgo7-j8BTQnip4TOnlzRo")
    XCTAssertEqual(params["code_challenge_method"], "S256")
    XCTAssertEqual(params["prompt"], "select_account")
  }

  func testEachAttemptGetsItsOwnVerifierAndState() {
    let first = GoogleOAuth.makeAuthorization(clientId: clientId)
    let second = GoogleOAuth.makeAuthorization(clientId: clientId)

    XCTAssertNotEqual(first.codeVerifier, second.codeVerifier)
    XCTAssertNotEqual(first.state, second.state)
  }

  // MARK: - Redirect

  private lazy var attempt = GoogleAuthorizationAttempt(
    url: GoogleOAuth.authorizeURL,
    state: "S1",
    codeVerifier: "verifier",
    clientId: clientId
  )

  private func code(from query: String) throws -> String {
    let redirect = URL(string: "com.googleusercontent.apps.123456-abcdef:/oauth2redirect?\(query)")!
    return try GoogleOAuth.authorizationCode(from: redirect, for: attempt)
  }

  func testRedirectGivesItsCode() throws {
    XCTAssertEqual(try code(from: "state=S1&code=4/0Ab&scope=email"), "4/0Ab")
  }

  func testRedirectFromAnotherAttemptIsRefused() {
    XCTAssertThrowsError(try code(from: "state=other&code=C")) {
      XCTAssertEqual($0 as? GoogleOAuthError, .stateMismatch)
    }
    XCTAssertThrowsError(try code(from: "code=C")) {
      XCTAssertEqual($0 as? GoogleOAuthError, .stateMismatch)
    }
  }

  func testAnErrorWithTheWrongStateIsAStateMismatch() {
    XCTAssertThrowsError(try code(from: "state=other&error=access_denied")) {
      XCTAssertEqual($0 as? GoogleOAuthError, .stateMismatch)
    }
  }

  func testDeclinedConsentIsQuiet() {
    XCTAssertThrowsError(try code(from: "state=S1&error=access_denied")) {
      let error = $0 as? GoogleOAuthError
      XCTAssertEqual(error, .server(code: "access_denied", description: nil))
      XCTAssertEqual(error?.isDeclined, true)
    }
    XCTAssertFalse(GoogleOAuthError.server(code: "invalid_request", description: nil).isDeclined)
  }

  func testRedirectWithoutACodeIsRefused() {
    XCTAssertThrowsError(try code(from: "state=S1")) {
      XCTAssertEqual($0 as? GoogleOAuthError, .missingCode)
    }
    XCTAssertThrowsError(try code(from: "state=S1&code=")) {
      XCTAssertEqual($0 as? GoogleOAuthError, .missingCode)
    }
  }

  // MARK: - Token exchange

  func testTokenRequestSendsTheCodeVerifierAndNoSecret() throws {
    let request = GoogleOAuth.tokenRequest(code: "4/0Ab", attempt: attempt)

    XCTAssertEqual(request.url, GoogleOAuth.tokenURL)
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")

    let body = try XCTUnwrap(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
    let params = Dictionary(uniqueKeysWithValues: body.split(separator: "&").map {
      let pair = $0.split(separator: "=", maxSplits: 1).map(String.init)
      return (pair[0], pair[1].removingPercentEncoding ?? "")
    })
    XCTAssertEqual(params["grant_type"], "authorization_code")
    XCTAssertEqual(params["code"], "4/0Ab")
    XCTAssertEqual(params["code_verifier"], "verifier")
    XCTAssertEqual(params["client_id"], clientId)
    XCTAssertEqual(params["redirect_uri"], "com.googleusercontent.apps.123456-abcdef:/oauth2redirect")
    XCTAssertNil(params["client_secret"])
  }

  private func response(_ status: Int) -> URLResponse {
    HTTPURLResponse(url: GoogleOAuth.tokenURL, statusCode: status, httpVersion: nil, headerFields: nil)!
  }

  func testTokenAnswerGivesTheIDToken() throws {
    let data = Data(#"{"access_token":"ya29","id_token":"eyJ.id.token","expires_in":3599}"#.utf8)
    XCTAssertEqual(try GoogleOAuth.idToken(from: data, response: response(200)), "eyJ.id.token")
  }

  func testTokenAnswerWithoutAnIDTokenIsRefused() {
    let data = Data(#"{"access_token":"ya29"}"#.utf8)
    XCTAssertThrowsError(try GoogleOAuth.idToken(from: data, response: response(200))) {
      XCTAssertEqual($0 as? GoogleOAuthError, .missingIDToken)
    }
  }

  func testTokenEndpointErrorsAreReported() {
    let data = Data(#"{"error":"invalid_grant","error_description":"Bad Request"}"#.utf8)
    XCTAssertThrowsError(try GoogleOAuth.idToken(from: data, response: response(400))) {
      XCTAssertEqual($0 as? GoogleOAuthError, .server(code: "invalid_grant", description: "Bad Request"))
    }
    XCTAssertThrowsError(try GoogleOAuth.idToken(from: Data(), response: response(503))) {
      XCTAssertEqual($0 as? GoogleOAuthError, .http(503))
    }
  }

  func testSignInRunsTheWholeFlow() async throws {
    var openedAttempt: GoogleAuthorizationAttempt?
    var sentRequest: URLRequest?

    let idToken = try await GoogleOAuth.signIn(
      clientId: clientId,
      authenticate: { attempt in
        openedAttempt = attempt
        return URL(string: "\(attempt.redirectURI)?state=\(attempt.state)&code=C1")!
      },
      send: { request in
        sentRequest = request
        return (Data(#"{"id_token":"ID1"}"#.utf8), self.response(200))
      }
    )

    XCTAssertEqual(idToken, "ID1")
    let body = try XCTUnwrap(sentRequest?.httpBody.flatMap { String(data: $0, encoding: .utf8) })
    XCTAssertTrue(body.contains("code=C1"))
    /// The verifier of the attempt Google saw the challenge for, or Google refuses the code
    let verifier = try XCTUnwrap(openedAttempt?.codeVerifier)
    XCTAssertTrue(body.contains("code_verifier=\(verifier)"))
  }
}
