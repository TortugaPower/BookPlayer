//
//  AudiobookShelfSessionsTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import XCTest

@testable import BookPlayerKit

/// AudiobookShelf 3.0.0 removed the legacy user token: a sign-in answers with an access token that
/// expires (an hour by default) and a single-use refresh token, and the server refuses the old
/// tokens saved connections held.
final class AudiobookShelfSessionsTests: XCTestCase {
  private let serverURL = URL(string: "https://abs.example.com/audiobookshelf")!
  private let now = Date(timeIntervalSince1970: 1_800_000_000)
  private var keychain: KeychainServiceMock!
  private var http: ABSAuthHTTPStub!
  private var sut: AudiobookShelfSessions!

  override func setUp() {
    super.setUp()
    keychain = KeychainServiceMock()
    http = ABSAuthHTTPStub()
    let now = self.now
    sut = AudiobookShelfSessions(keychain: keychain, http: http, now: { now })
  }

  // MARK: - Helpers

  /// An unsigned JWT with the claims the app reads
  static func jwt(userID: String = "u1", expiresAt: Date?) -> String {
    var claims: [String: Any] = ["userId": userID, "type": "access"]
    if let expiresAt {
      claims["exp"] = Int(expiresAt.timeIntervalSince1970)
    }
    func encode(_ object: [String: Any]) -> String {
      try! JSONSerialization.data(withJSONObject: object).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    }
    return "\(encode(["alg": "HS256", "typ": "JWT"])).\(encode(claims)).signature"
  }

  private func connection(id: String = "c1", headers: [String: String] = [:]) -> AudiobookShelfConnectionData {
    AudiobookShelfConnectionData(
      id: id,
      url: serverURL,
      serverName: "Home",
      userID: "u1",
      userName: "reader",
      apiToken: "sign-in-token",
      customHeaders: headers
    )
  }

  private func storeSession(accessToken: String, refreshToken: String = "refresh-1", id: String = "c1") async {
    await sut.set(
      AudiobookShelfSession(serverURL: serverURL, userID: "u1", accessToken: accessToken, refreshToken: refreshToken),
      for: id
    )
  }

  private func refreshAnswer(access: String, refresh: String) -> (Int, Data) {
    (200, Data(#"{"user":{"id":"u1","accessToken":"\#(access)","refreshToken":"\#(refresh)"}}"#.utf8))
  }

  // MARK: - Sign-in answers

  func testSignInTokens_readsThe300Answer() {
    let tokens = AudiobookShelfSignInTokens(user: ["id": "u1", "accessToken": "a", "refreshToken": "r"])

    XCTAssertEqual(tokens, AudiobookShelfSignInTokens(user: ["accessToken": "a", "refreshToken": "r"]))
    XCTAssertEqual(tokens?.accessToken, "a")
    XCTAssertEqual(tokens?.refreshToken, "r")
  }

  /// 2.26.0 to 2.x answer with both: the legacy token never expires, so a stream outlasts the hour an
  /// access token gets. The refresh token stays, for the 401 once the server is on 3.0.0
  func testSignInTokens_prefersTheLegacyTokenAndKeepsTheRefreshToken() {
    let tokens = AudiobookShelfSignInTokens(user: ["token": "legacy", "accessToken": "a", "refreshToken": "r"])

    XCTAssertEqual(tokens?.accessToken, "legacy")
    XCTAssertEqual(tokens?.refreshToken, "r")
  }

  /// Before 2.26.0 there's only the legacy token, which doesn't expire
  func testSignInTokens_takesTheLegacyTokenFromAnOldServer() {
    let tokens = AudiobookShelfSignInTokens(user: ["token": "legacy"])

    XCTAssertEqual(tokens?.accessToken, "legacy")
    XCTAssertNil(tokens?.refreshToken)
  }

  func testSignInTokens_noTokenIsNoSignIn() {
    XCTAssertNil(AudiobookShelfSignInTokens(user: ["id": "u1", "token": ""]))
  }

  func testTokenClaims_readsTheUserAndTheExpiry() {
    let claims = AudiobookShelfTokenClaims(token: Self.jwt(userID: "u9", expiresAt: now))

    XCTAssertEqual(claims?.userID, "u9")
    XCTAssertEqual(claims?.expiresAt, now)
    XCTAssertNil(AudiobookShelfTokenClaims(token: "not-a-jwt"))
  }

  // MARK: - Tokens

  func testAccessToken_withoutASessionIsTheConnectionsOwn() async {
    let token = await sut.accessToken(for: connection())

    XCTAssertEqual(token, "sign-in-token")
    XCTAssertTrue(http.requests.isEmpty)
  }

  func testAccessToken_stillGoodIsSentAsItIs() async {
    let good = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    await storeSession(accessToken: good)

    let token = await sut.accessToken(for: connection())

    XCTAssertEqual(token, good)
    XCTAssertTrue(http.requests.isEmpty)
  }

  /// The refresh token goes in `x-refresh-token` (no cookies), behind the server's custom headers,
  /// and the rotated pair replaces the stored one
  func testAccessToken_aboutToExpireIsRefreshedAndTheNewPairKept() async throws {
    await storeSession(accessToken: Self.jwt(expiresAt: now.addingTimeInterval(60)))
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-2") }

    let token = await sut.accessToken(for: connection(headers: ["CF-Access-Client-Id": "abc"]))

    XCTAssertEqual(token, fresh)
    let request = try XCTUnwrap(http.requests.first)
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.url?.absoluteString, "https://abs.example.com/audiobookshelf/auth/refresh")
    XCTAssertEqual(request.value(forHTTPHeaderField: "x-refresh-token"), "refresh-1")
    XCTAssertEqual(request.value(forHTTPHeaderField: "CF-Access-Client-Id"), "abc")
    let stored: [String: AudiobookShelfSession]? = try keychain.get(.audiobookshelfSessions)
    XCTAssertEqual(stored?["c1"]?.accessToken, fresh)
    XCTAssertEqual(stored?["c1"]?.refreshToken, "refresh-2")
  }

  /// A refresh token is single use: callers arriving together share one refresh
  func testAccessToken_concurrentCallersShareOneRefresh() async {
    await storeSession(accessToken: Self.jwt(expiresAt: now.addingTimeInterval(60)))
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.delay = 50_000_000
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-2") }
    let connection = connection()

    async let first = sut.accessToken(for: connection)
    async let second = sut.accessToken(for: connection)
    let tokens = await [first, second]

    XCTAssertEqual(tokens, [fresh, fresh])
    XCTAssertEqual(http.requests.count, 1)
  }

  /// A 401 from the refresh means the session is over (expired, revoked): the next request's 401
  /// asks the user to sign in again
  func testRefreshRejected_endsTheSession() async throws {
    let expiring = Self.jwt(expiresAt: now.addingTimeInterval(60))
    await storeSession(accessToken: expiring)
    http.answer = { _ in (401, Data(#"{"error":"Invalid refresh token"}"#.utf8)) }

    let token = await sut.accessToken(for: connection())

    XCTAssertEqual(token, expiring)
    let session = await sut.session(for: "c1")
    XCTAssertNil(session)
    let afterRejection = await sut.tokenAfterRejecting(expiring, for: connection())
    XCTAssertNil(afterRejection)
  }

  /// Unreachable is not signed out: the session stays for the next try
  func testRefreshUnreachable_keepsTheSession() async {
    let expiring = Self.jwt(expiresAt: now.addingTimeInterval(60))
    await storeSession(accessToken: expiring)
    http.failure = URLError(.notConnectedToInternet)

    let token = await sut.accessToken(for: connection())

    XCTAssertEqual(token, expiring)
    let session = await sut.session(for: "c1")
    XCTAssertEqual(session?.refreshToken, "refresh-1")
  }

  /// A token the server rejected before its expiry (revoked, a clock ahead) is refreshed once
  func testTokenAfterRejecting_refreshesTheRejectedToken() async {
    let rejected = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    await storeSession(accessToken: rejected)
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(7200))
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-2") }

    let token = await sut.tokenAfterRejecting(rejected, for: connection())

    XCTAssertEqual(token, fresh)
  }

  // MARK: - Headers built ahead of time

  /// A chapter's or a download's headers carry the token of when they were built
  func testCurrentHeaders_replaceAnExpiringTokenOfThatServersSession() async {
    let expiring = Self.jwt(expiresAt: now.addingTimeInterval(60))
    await storeSession(accessToken: expiring)
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-2") }

    let headers = await sut.currentHeaders(
      ["CF-Access-Client-Id": "abc", "Authorization": "Bearer \(expiring)"],
      on: URL(string: "https://ABS.example.com/audiobookshelf/")!
    )

    XCTAssertEqual(headers, ["CF-Access-Client-Id": "abc", "Authorization": "Bearer \(fresh)"])
    XCTAssertEqual(http.requests.first?.value(forHTTPHeaderField: "CF-Access-Client-Id"), "abc")
    XCTAssertNil(http.requests.first?.value(forHTTPHeaderField: "Authorization"))
  }

  /// Playback gives the refresh only part of its 5 s: past the limit the headers come back as
  /// they were, and the refresh still finishes and is kept for the next caller
  func testCurrentHeaders_stopWaitingForASlowRefreshButKeepItsResult() async throws {
    let expiring = Self.jwt(expiresAt: now.addingTimeInterval(60))
    await storeSession(accessToken: expiring)
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.delay = 500_000_000
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-2") }

    let started = Date()
    let headers = await sut.currentHeaders(["Authorization": "Bearer \(expiring)"], on: serverURL, timeout: 0.05)

    XCTAssertEqual(headers, ["Authorization": "Bearer \(expiring)"])
    XCTAssertLessThan(Date().timeIntervalSince(started), 0.4, "didn't wait for the refresh")

    // The refresh carries on: the next caller joins it instead of sending the spent token again
    let later = await sut.currentHeaders(["Authorization": "Bearer \(expiring)"], on: serverURL)
    XCTAssertEqual(later, ["Authorization": "Bearer \(fresh)"])
    XCTAssertEqual(http.requests.count, 1)
    let session = await sut.session(for: "c1")
    XCTAssertEqual(session?.refreshToken, "refresh-2")
  }

  /// Built before another caller's refresh: the session's newer token, without another refresh
  func testCurrentHeaders_takeTheSessionsNewerToken() async {
    let current = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    await storeSession(accessToken: current)
    let old = Self.jwt(expiresAt: now.addingTimeInterval(-60))

    let headers = await sut.currentHeaders(["Authorization": "Bearer \(old)"], on: serverURL)

    XCTAssertEqual(headers, ["Authorization": "Bearer \(current)"])
    XCTAssertTrue(http.requests.isEmpty)
  }

  func testCurrentHeaders_leaveOtherServersAndLegacyTokensAlone() async {
    await storeSession(accessToken: Self.jwt(expiresAt: now.addingTimeInterval(60)))
    let token = Self.jwt(expiresAt: now.addingTimeInterval(60))

    let otherServer = await sut.currentHeaders(
      ["Authorization": "Bearer \(token)"],
      on: URL(string: "https://other.example.com")!
    )
    let legacy = await sut.currentHeaders(["Authorization": "Bearer legacy"], on: serverURL)

    XCTAssertEqual(otherServer, ["Authorization": "Bearer \(token)"])
    XCTAssertEqual(legacy, ["Authorization": "Bearer legacy"])
    XCTAssertTrue(http.requests.isEmpty)
  }

  // MARK: - Headers after a 401

  /// A 2.x legacy token (no expiry) refused once its server is on 3.0.0: refreshed to an access token
  func testHeadersAfterRejecting_refreshTheRefusedToken() async {
    let legacy = Self.jwt(expiresAt: nil)
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    await storeSession(accessToken: legacy)
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-2") }

    let headers = await sut.headersAfterRejecting(["Authorization": "Bearer \(legacy)"], on: serverURL, timeout: 5)

    XCTAssertEqual(headers, ["Authorization": "Bearer \(fresh)"])
    XCTAssertEqual(http.requests.map { $0.url?.lastPathComponent }, ["refresh"])
  }

  /// Another caller refreshed since these headers were built: its token, without another refresh
  func testHeadersAfterRejecting_takeTheSessionsNewerToken() async {
    let current = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    await storeSession(accessToken: current)

    let headers = await sut.headersAfterRejecting(["Authorization": "Bearer \(Self.jwt(expiresAt: nil))"], on: serverURL, timeout: 5)

    XCTAssertEqual(headers, ["Authorization": "Bearer \(current)"])
    XCTAssertTrue(http.requests.isEmpty)
  }

  /// The server ended the session, or there's none: nothing else to try
  func testHeadersAfterRejecting_nothingWhenTheSessionIsOverOrMissing() async {
    let legacy = Self.jwt(expiresAt: nil)
    let noSession = await sut.headersAfterRejecting(["Authorization": "Bearer \(legacy)"], on: serverURL, timeout: 5)
    XCTAssertNil(noSession)

    await storeSession(accessToken: legacy)
    http.answer = { _ in (401, Data("{}".utf8)) }
    let ended = await sut.headersAfterRejecting(["Authorization": "Bearer \(legacy)"], on: serverURL, timeout: 5)
    XCTAssertNil(ended)
  }

  // MARK: - The connection service

  @MainActor
  private func makeService() -> AudiobookShelfConnectionService {
    AudiobookShelfConnectionService(
      keychainService: keychain,
      httpClient: http,
      sessions: sut,
      defaults: UserDefaults(suiteName: "ABSSessionsTests.\(UUID().uuidString)")!
    )
  }

  /// A 3.0.0 server answers without `user.token`: the sign-in asks for the refresh token in the
  /// body and keeps the session
  @MainActor
  func testPasswordSignIn_againstA300Server() async throws {
    let access = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.answer = { _ in
      (200, Data(#"{"user":{"id":"u1","username":"reader","accessToken":"\#(access)","refreshToken":"r1"}}"#.utf8))
    }
    let service = makeService()

    try await service.signIn(username: "reader", password: "pw", serverUrl: serverURL.absoluteString, serverName: "Home")

    XCTAssertEqual(http.requests.first?.value(forHTTPHeaderField: "x-return-tokens"), "true")
    let connection = try XCTUnwrap(service.connections.first)
    XCTAssertEqual(connection.apiToken, access)
    let session = await sut.session(for: connection.id)
    XCTAssertEqual(session, AudiobookShelfSession(serverURL: serverURL, userID: "u1", accessToken: access, refreshToken: "r1"))
  }

  /// 2.26.0 to 2.x: the connection keeps the legacy token, which never expires, and the session keeps
  /// the refresh token for when the server moves to 3.0.0
  @MainActor
  func testPasswordSignIn_againstA2xServerKeepsTheLegacyToken() async throws {
    let access = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.answer = { _ in
      (200, Data(#"{"user":{"id":"u1","username":"reader","token":"legacy","accessToken":"\#(access)","refreshToken":"r1"}}"#.utf8))
    }
    let service = makeService()

    try await service.signIn(username: "reader", password: "pw", serverUrl: serverURL.absoluteString, serverName: "Home")

    let connection = try XCTUnwrap(service.connections.first)
    XCTAssertEqual(connection.apiToken, "legacy")
    let session = await sut.session(for: connection.id)
    XCTAssertEqual(session, AudiobookShelfSession(serverURL: serverURL, userID: "u1", accessToken: "legacy", refreshToken: "r1"))
  }

  /// The playback alert's Sign In finds the connection by the book's server, matched as books match their host
  @MainActor
  func testConnectionForServer_matchesTheSavedAddressInAnyForm() async throws {
    http.answer = { _ in (200, Data(#"{"user":{"id":"u1","username":"reader","token":"legacy"}}"#.utf8)) }
    let service = makeService()
    try await service.signIn(username: "reader", password: "pw", serverUrl: serverURL.absoluteString, serverName: "Home")
    let connection = try XCTUnwrap(service.connections.first)

    XCTAssertEqual(service.connectionID(forServerAt: serverURL.appendingPathComponent("")), connection.id)
    XCTAssertNil(service.connectionID(forServerAt: URL(string: "https://other.example.com")!))
  }

  /// A server older than 2.26.0 keeps working on its legacy token, with no session
  @MainActor
  func testPasswordSignIn_againstALegacyServerKeepsNoSession() async throws {
    http.answer = { _ in (200, Data(#"{"user":{"id":"u1","username":"reader","token":"legacy"}}"#.utf8)) }
    let service = makeService()

    try await service.signIn(username: "reader", password: "pw", serverUrl: serverURL.absoluteString, serverName: "Home")

    let connection = try XCTUnwrap(service.connections.first)
    XCTAssertEqual(connection.apiToken, "legacy")
    let session = await sut.session(for: connection.id)
    XCTAssertNil(session)
  }

  /// A request the server answers 401 is sent once more with a refreshed token
  @MainActor
  func testRequestRejected_isSentAgainWithARefreshedToken() async throws {
    let rejected = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(7200))
    try keychain.set([connection()], key: .audiobookshelfConnection)
    await storeSession(accessToken: rejected)
    http.answer = { request in
      if request.url?.path.hasSuffix("/auth/refresh") == true {
        return self.refreshAnswer(access: fresh, refresh: "refresh-2")
      }
      let authorized = request.value(forHTTPHeaderField: "Authorization") == "Bearer \(fresh)"
      return (authorized ? 200 : 401, Data("{}".utf8))
    }
    let service = makeService()
    service.setup()

    try await service.updateProgress(for: "item", progress: 0.5, currentTime: 10, lastUpdate: nil)

    XCTAssertEqual(
      http.requests.map { $0.url?.lastPathComponent },
      ["item", "refresh", "item"]
    )
  }

  /// A session the server ended still surfaces as an expired session: sign in again
  @MainActor
  func testRequestRejected_withTheSessionOverIsAnExpiredSession() async throws {
    let rejected = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    try keychain.set([connection()], key: .audiobookshelfConnection)
    await storeSession(accessToken: rejected)
    http.answer = { _ in (401, Data("{}".utf8)) }
    let service = makeService()
    service.setup()

    do {
      try await service.updateProgress(for: "item", progress: 0.5, currentTime: 10, lastUpdate: nil)
      XCTFail("expected the session to have expired")
    } catch IntegrationError.sessionExpired {
      // expected
    }
  }
}

/// `@unchecked Sendable`: set up before use, like `KeychainServiceMock`
private final class ABSAuthHTTPStub: IntegrationHTTPClient, @unchecked Sendable {
  private let lock = NSLock()
  private var _requests = [URLRequest]()
  var requests: [URLRequest] { lock.withLock { _requests } }
  var answer: (URLRequest) -> (Int, Data) = { _ in (200, Data("{}".utf8)) }
  var failure: Error?
  /// Nanoseconds each answer takes
  var delay: UInt64 = 0

  func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    lock.withLock { _requests.append(request) }
    if delay > 0 {
      try await Task.sleep(nanoseconds: delay)
    }
    if let failure { throw failure }

    let (status, data) = answer(request)
    return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
  }

  func redirectLocation(for request: URLRequest) async throws -> URL {
    throw URLError(.unsupportedURL)
  }
}
