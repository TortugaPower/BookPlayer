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

  /// An unsigned JWT with the claim the app reads
  static func jwt(expiresAt: Date?, issuedAt: Date? = nil) -> String {
    var claims: [String: Any] = ["userId": "u1", "type": "access"]
    if let issuedAt {
      claims["iat"] = Int(issuedAt.timeIntervalSince1970)
    }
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
      AudiobookShelfSession(accessToken: accessToken, refreshToken: refreshToken),
      for: id
    )
  }

  /// What `token(for:)` answered, in a form tests can compare
  private enum Answer: Equatable {
    case token(String)
    case signedOut
    case unavailable
  }

  private func token(
    for connection: AudiobookShelfConnectionData? = nil,
    afterRejecting rejected: String? = nil,
    within timeout: TimeInterval? = nil
  ) async -> Answer {
    switch await sut.token(for: connection ?? self.connection(), afterRejecting: rejected, within: timeout) {
    case .token(let token): .token(token)
    case .signedOut: .signedOut
    case .unavailable: .unavailable
    }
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

  /// 2.26.0 to 2.x answer with both: the access token's session goes on when the server moves to 3.0.0
  func testSignInTokens_prefersTheAccessTokenToTheLegacyOne() {
    let tokens = AudiobookShelfSignInTokens(user: ["token": "legacy", "accessToken": "a", "refreshToken": "r"])

    XCTAssertEqual(tokens?.accessToken, "a")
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

  func testTokenClaims_readsTheExpiry() {
    XCTAssertEqual(AudiobookShelfTokenClaims(token: Self.jwt(expiresAt: now))?.expiresAt, now)
    XCTAssertNil(AudiobookShelfTokenClaims(token: "not-a-jwt"))
  }

  // MARK: - Tokens

  func testToken_withoutASessionIsTheConnectionsOwn() async {
    let answer = await token()

    XCTAssertEqual(answer, .token("sign-in-token"))
    XCTAssertTrue(http.requests.isEmpty)
  }

  /// An access token has an hour; one without an expiry is taken as good
  func testToken_stillGoodIsSentAsItIs() async {
    for good in [Self.jwt(expiresAt: nil), Self.jwt(expiresAt: now.addingTimeInterval(3600))] {
      await storeSession(accessToken: good)

      let answer = await token()

      XCTAssertEqual(answer, .token(good))
    }
    XCTAssertTrue(http.requests.isEmpty)
  }

  /// The refresh token goes in `x-refresh-token` (no cookies), behind the server's custom headers,
  /// and the rotated pair replaces the stored one
  func testToken_aboutToExpireIsRefreshedAndTheNewPairKept() async throws {
    await storeSession(accessToken: Self.jwt(expiresAt: now.addingTimeInterval(60)))
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-2") }

    let answer = await token(for: connection(headers: ["CF-Access-Client-Id": "abc"]))

    XCTAssertEqual(answer, .token(fresh))
    let request = try XCTUnwrap(http.requests.first)
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.url?.absoluteString, "https://abs.example.com/audiobookshelf/auth/refresh")
    XCTAssertEqual(request.value(forHTTPHeaderField: "x-refresh-token"), "refresh-1")
    XCTAssertEqual(request.value(forHTTPHeaderField: "CF-Access-Client-Id"), "abc")
    XCTAssertFalse(request.httpShouldHandleCookies, "the cookie the answer sets is shared by every account on the host")
    let stored: [String: AudiobookShelfSession]? = try keychain.get(.audiobookshelfSessions)
    XCTAssertEqual(stored?["c1"], AudiobookShelfSession(accessToken: fresh, refreshToken: "refresh-2"))
  }

  /// A refresh token is single use: callers arriving together share one refresh
  func testToken_concurrentCallersShareOneRefresh() async {
    await storeSession(accessToken: Self.jwt(expiresAt: now.addingTimeInterval(60)))
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.delay = 50_000_000
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-2") }

    async let first = token()
    async let second = token()
    let answers = await [first, second]

    XCTAssertEqual(answers, [.token(fresh), .token(fresh)])
    XCTAssertEqual(http.requests.count, 1)
  }

  /// A 401 from the refresh means the session is over (expired, revoked): sign in again
  func testRefreshRejected_endsTheSession() async {
    let expired = Self.jwt(expiresAt: now.addingTimeInterval(-60))
    await storeSession(accessToken: expired)
    http.answer = { _ in (401, Data(#"{"error":"Invalid refresh token"}"#.utf8)) }

    let answer = await token()

    XCTAssertEqual(answer, .signedOut)
    let session = await sut.session(for: "c1")
    XCTAssertNil(session)
    let afterRejection = await token(afterRejecting: expired)
    XCTAssertEqual(afterRejection, .signedOut, "without a session there's nothing to refresh")
  }

  /// Unreachable is not signed out: the session stays for the next try, and a token refreshed ahead of time
  /// is still good meanwhile
  func testRefreshUnreachable_usesTheTokenWhileItLasts() async {
    let expiring = Self.jwt(expiresAt: now.addingTimeInterval(60))
    await storeSession(accessToken: expiring)
    http.failure = URLError(.notConnectedToInternet)

    let answer = await token()

    XCTAssertEqual(answer, .token(expiring))
    let session = await sut.session(for: "c1")
    XCTAssertEqual(session?.refreshToken, "refresh-1")
  }

  /// The server is unreachable or restarting (a proxy's 502) with the token already expired: neither is a
  /// reason to ask for the password
  func testRefreshFailing_withTheTokenExpiredIsNotSignedOut() async {
    let expired = Self.jwt(expiresAt: now.addingTimeInterval(-60))
    await storeSession(accessToken: expired)

    http.answer = { _ in (502, Data("<html>Bad Gateway</html>".utf8)) }
    let restarting = await token()
    let restartingAfterA401 = await token(afterRejecting: expired)
    http.failure = URLError(.timedOut)
    let unreachable = await token()

    XCTAssertEqual([restarting, restartingAfterA401, unreachable], [.unavailable, .unavailable, .unavailable])
    let session = await sut.session(for: "c1")
    XCTAssertEqual(session?.refreshToken, "refresh-1")
  }

  /// Playback waits 5 s in all: past its limit it goes on without the token, and the refresh still finishes
  /// and is kept for the next caller
  func testToken_stopsWaitingForASlowRefreshButKeepsItsResult() async {
    await storeSession(accessToken: Self.jwt(expiresAt: now.addingTimeInterval(-60)))
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.delay = 500_000_000
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-2") }

    let started = Date()
    let answer = await token(within: 0.05)

    XCTAssertEqual(answer, .unavailable)
    XCTAssertLessThan(Date().timeIntervalSince(started), 0.4, "didn't wait for the refresh")

    // The refresh carries on: the next caller joins it instead of sending the spent token again
    let later = await token()
    XCTAssertEqual(later, .token(fresh))
    XCTAssertEqual(http.requests.count, 1)
  }

  // MARK: - After a 401

  /// A token refused before its expiry (the server's clock is ahead) is refreshed
  func testRejectedToken_isRefreshed() async {
    let refused = Self.jwt(expiresAt: now.addingTimeInterval(1800))
    await storeSession(accessToken: refused)
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-2") }

    let answer = await token(afterRejecting: refused)

    XCTAssertEqual(answer, .token(fresh))
  }

  /// Another caller refreshed since the request was sent: its token, without another refresh
  func testRejectedToken_takesTheSessionsNewerOne() async {
    let current = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    await storeSession(accessToken: current)

    let answer = await token(afterRejecting: Self.jwt(expiresAt: now.addingTimeInterval(-60)))

    XCTAssertEqual(answer, .token(current))
    XCTAssertTrue(http.requests.isEmpty)
  }

  /// Refused after hours in iOS's download queue: the session's newer token has expired as well since, or the
  /// request went out without one because a refresh failed. Neither old token is worth another try
  func testRejectedToken_isntReplacedByOneThatExpired() async {
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-2") }

    for rejected in [Self.jwt(expiresAt: now.addingTimeInterval(-7200)), ""] {
      await storeSession(accessToken: Self.jwt(expiresAt: now.addingTimeInterval(-60)))

      let answer = await token(afterRejecting: rejected)

      XCTAssertEqual(answer, .token(fresh))
    }
    XCTAssertEqual(http.requests.count, 2)
  }

  // MARK: - Sessions nothing uses

  private func jwt(issued hoursAgo: Double) -> String {
    let issuedAt = now.addingTimeInterval(-hoursAgo * 3600)
    return Self.jwt(expiresAt: issuedAt.addingTimeInterval(3600), issuedAt: issuedAt)
  }

  /// Weeks of downloaded books: opening the app keeps the server's session alive, once a day
  func testRenewingUnusedSessions_refreshesTheOnesADayOld() async throws {
    try keychain.set([connection(id: "old"), connection(id: "today"), connection(id: "legacy")], key: .audiobookshelfConnection)
    let today = jwt(issued: 23)
    let fresh = jwt(issued: 0)
    await storeSession(accessToken: jwt(issued: 25), refreshToken: "refresh-old", id: "old")
    await storeSession(accessToken: today, refreshToken: "refresh-today", id: "today")
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-new") }

    await sut.renewUnused()
    await sut.renewUnused()

    XCTAssertEqual(http.requests.map { $0.value(forHTTPHeaderField: "x-refresh-token") }, ["refresh-old"])
    let old = await sut.session(for: "old")
    XCTAssertEqual(old, AudiobookShelfSession(accessToken: fresh, refreshToken: "refresh-new"))
    let untouched = await sut.session(for: "today")
    XCTAssertEqual(untouched, AudiobookShelfSession(accessToken: today, refreshToken: "refresh-today"))
  }

  /// Opened away from home: the session is kept, and the next opening tries again
  func testRenewingUnusedSessions_keepsOneWhoseServerIsAway() async throws {
    try keychain.set([connection()], key: .audiobookshelfConnection)
    let old = jwt(issued: 48)
    await storeSession(accessToken: old)
    http.answer = { _ in (502, Data()) }

    await sut.renewUnused()
    await sut.renewUnused()

    XCTAssertEqual(http.requests.count, 2)
    let session = await sut.session(for: "c1")
    XCTAssertEqual(session, AudiobookShelfSession(accessToken: old, refreshToken: "refresh-1"))
  }

  // MARK: - Stream and download lookups

  private func lookUpFiles(timeout: TimeInterval = 5) async throws -> ExternalStreamFiles {
    try keychain.set([connection()], key: .audiobookshelfConnection)

    return await AudiobookShelfStreamLookup(httpClient: http, sessions: sut)
      .files(ofItem: "li_1", on: ExternalStreamServer(connectionID: "c1", url: serverURL), timeout: timeout)
  }

  /// A token refused before any refresh is due (the server's clock is ahead): the lookup is asked once more with a refreshed one, and the book plays instead of asking to sign in
  func testLookupRefused_isAskedAgainWithARefreshedToken() async throws {
    await storeSession(accessToken: Self.jwt(expiresAt: nil))
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.answer = { request in
      if request.url?.lastPathComponent == "refresh" {
        return self.refreshAnswer(access: fresh, refresh: "refresh-2")
      }
      guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(fresh)" else { return (401, Data()) }
      return (200, Data(#"{"media":{"tracks":[]}}"#.utf8))
    }

    let answer = try await lookUpFiles()

    XCTAssertEqual(answer, .answered([], on: ExternalStreamServer(connectionID: "c1", url: serverURL)))
    XCTAssertEqual(http.requests.map { $0.url?.lastPathComponent }, ["li_1", "refresh", "li_1"])
  }

  /// Removed since the book loaded or its download was queued: no answer for it, and nothing to sign in to again
  func testAConnectionThatWasRemoved_hasNoHeaders() async throws {
    try keychain.set([connection()], key: .audiobookshelfConnection)
    let lookup = AudiobookShelfStreamLookup(httpClient: http, sessions: sut)

    let headers = await lookup.headers(forConnection: "removed", timeout: 5)
    let files = await lookup.files(ofItem: "li_1", on: ExternalStreamServer(connectionID: "removed", url: serverURL), timeout: 5)

    XCTAssertEqual(headers, .noConnection)
    XCTAssertEqual(files, .unreachable)
    XCTAssertTrue(http.requests.isEmpty)
  }

  /// Refused again with the new token: no third try
  func testLookupRefusedTwice_isAnExpiredSession() async throws {
    await storeSession(accessToken: Self.jwt(expiresAt: nil))
    http.answer = { request in
      request.url?.lastPathComponent == "refresh"
        ? self.refreshAnswer(access: Self.jwt(expiresAt: self.now.addingTimeInterval(3600)), refresh: "refresh-2")
        : (401, Data())
    }

    let answer = try await lookUpFiles()

    XCTAssertEqual(answer, .sessionExpired(connectionID: "c1"))
    XCTAssertEqual(http.requests.count, 3)
  }

  /// The token has expired and the server is restarting: the cloud copy may play, and nobody is asked for a
  /// password
  func testLookupWithTheRefreshFailing_isUnreachable() async throws {
    await storeSession(accessToken: Self.jwt(expiresAt: now.addingTimeInterval(-60)))
    http.answer = { _ in (502, Data()) }

    let answer = try await lookUpFiles()

    XCTAssertEqual(answer, .unreachable)
    XCTAssertEqual(http.requests.map { $0.url?.lastPathComponent }, ["refresh"])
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
    XCTAssertEqual(session, AudiobookShelfSession(accessToken: access, refreshToken: "r1"))
  }

  /// 2.26.0 to 2.x answer with the legacy token too: the session is the one a 3.0.0 server would give
  @MainActor
  func testPasswordSignIn_againstA2xServerKeepsTheSession() async throws {
    let access = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    http.answer = { _ in
      (200, Data(#"{"user":{"id":"u1","username":"reader","token":"legacy","accessToken":"\#(access)","refreshToken":"r1"}}"#.utf8))
    }
    let service = makeService()

    try await service.signIn(username: "reader", password: "pw", serverUrl: serverURL.absoluteString, serverName: "Home")

    let connection = try XCTUnwrap(service.connections.first)
    XCTAssertEqual(connection.apiToken, access)
    let session = await sut.session(for: connection.id)
    XCTAssertEqual(session, AudiobookShelfSession(accessToken: access, refreshToken: "r1"))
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

  /// ABS ends the session of a `refresh_token` cookie before the header's, and every account on a host shares
  /// the cookie: removing one account must send only its own token
  @MainActor
  func testRemovingAServer_endsItsOwnSession() async throws {
    try keychain.set([connection()], key: .audiobookshelfConnection)
    await storeSession(accessToken: "access", refreshToken: "refresh-1")
    let service = makeService()
    service.setup()

    service.deleteConnection(id: "c1")
    let deadline = Date().addingTimeInterval(2)
    while http.requests.isEmpty, Date() < deadline {
      try await Task.sleep(nanoseconds: 5_000_000)
    }

    let request = try XCTUnwrap(http.requests.first)
    XCTAssertEqual(request.url?.lastPathComponent, "logout")
    XCTAssertEqual(request.value(forHTTPHeaderField: "x-refresh-token"), "refresh-1")
    XCTAssertFalse(request.httpShouldHandleCookies)
    let session = await sut.session(for: "c1")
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

  /// The refresh fails while the token has expired: the caller hears why, not to sign in again, so a
  /// progress push is retried instead of dropped
  @MainActor
  func testRequest_withTheRefreshFailingIsntAnExpiredSession() async throws {
    try keychain.set([connection()], key: .audiobookshelfConnection)
    await storeSession(accessToken: Self.jwt(expiresAt: now.addingTimeInterval(-60)))
    http.failure = URLError(.timedOut)
    let service = makeService()
    service.setup()

    do {
      try await service.updateProgress(for: "item", progress: 0.5, currentTime: 10, lastUpdate: nil)
      XCTFail("expected the refresh's error")
    } catch {
      XCTAssertEqual((error as? URLError)?.code, .timedOut)
    }
    XCTAssertEqual(http.requests.map { $0.url?.lastPathComponent }, ["refresh"], "sent nothing that would only get a 401")
  }

  /// A download's request is built without a token and gets the current one as it starts, then another one
  /// after a 401
  @MainActor
  func testDownload_isAuthorizedWhenItStartsAndAfterA401() async throws {
    let current = Self.jwt(expiresAt: now.addingTimeInterval(3600))
    let fresh = Self.jwt(expiresAt: now.addingTimeInterval(7200))
    await storeSession(accessToken: current)
    http.answer = { _ in self.refreshAnswer(access: fresh, refresh: "refresh-2") }
    let service = makeService()
    let request = URLRequest(url: serverURL.appendingPathComponent("api/items/li_1/download"))

    let first = try await service.authorizingDownload(request, afterRejection: false, for: connection())
    let second = try await service.authorizingDownload(first, afterRejection: true, for: connection())

    XCTAssertEqual(first.value(forHTTPHeaderField: "Authorization"), "Bearer \(current)")
    XCTAssertEqual(second.value(forHTTPHeaderField: "Authorization"), "Bearer \(fresh)")
  }

  /// The session is over: the download says so instead of "NSURLErrorDomain error 401"
  @MainActor
  func testDownload_withTheSessionOverSaysSo() async throws {
    let service = makeService()
    let request = URLRequest(url: serverURL.appendingPathComponent("api/items/li_1/download"))

    do {
      _ = try await service.authorizingDownload(request, afterRejection: true, for: connection())
      XCTFail("expected the session to have expired")
    } catch {
      XCTAssertEqual(error as? MediaServerDownloadError, .sessionExpired)
    }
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
