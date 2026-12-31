//
//  JellyfinStreamLookupTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

@testable import BookPlayer
@testable import BookPlayerKit
import os
import XCTest

/// A Jellyfin server saved at home and outside: its books play from the address that answers
final class JellyfinStreamLookupTests: XCTestCase {
  private var http: JellyfinHTTPStub!
  private let keychain = KeychainServiceMock()

  override func setUp() {
    http = JellyfinHTTPStub(hosts: [
      "home": .init(serverId: "server", tokens: ["token": "gianni"]),
      "outside": .init(serverId: "SERVER", tokens: ["token": "gianni"]),
    ])
  }

  // MARK: - Where a book streams from

  func testOneAddressKeepsItsURL() throws {
    try keychain.set([row("home"), row("other", serverId: "another")], key: .jellyfinConnection)

    guard case .url(let url, _)? = ExternalStreamResolver(keychain: keychain).streamSource(for: book) else {
      return XCTFail("nothing to look up")
    }
    XCTAssertEqual(url.absoluteString, "http://home/items/item/Download")
  }

  func testSeveralAddressesAreLookedUp() throws {
    try keychain.set([row("home"), row("outside")], key: .jellyfinConnection)

    XCTAssertEqual(
      ExternalStreamResolver(keychain: keychain).streamSource(for: book),
      .lookedUpItem(server: ExternalStreamServer(connectionID: "home", url: URL(string: "http://home")!), itemId: "item")
    )
  }

  /// Whose account a book is played on can't change with the network
  func testAnotherUsersAddressIsNotOne() throws {
    let rows = [row("home"), row("outside", userID: "partner")]
    XCTAssertEqual(rows.candidates(at: "home").map(\.id), ["home"])
    XCTAssertEqual([row("home", serverId: nil), row("outside", serverId: nil)].candidates(at: "home").map(\.id), ["home"])
  }

  // MARK: - Which address answers

  func testAwayFromHomeTheOutsideAddressServesTheBook() async throws {
    http.unreachable = ["home"]
    let sut = try makeSUT([row("home"), row("outside", headers: ["X-Outside": "key"])])

    let files = await sut.files(ofItem: "item", on: server("home"), timeout: 5)

    guard case .answered(let found, let answering) = files else { return XCTFail("\(files)") }
    XCTAssertEqual(found.map { $0.url(on: answering.url).absoluteString }, ["http://outside/items/item/Download"])
    let headers = await sut.headers(forConnection: answering.connectionID, timeout: 5)
    XCTAssertEqual(headers, .headers(["X-Outside": "key", "Authorization": "MediaBrowser Token=\"token\""]))
  }

  func testAnAddressThatNeverAnswersIsNotWaitedFor() async throws {
    http.silent = ["home"]
    let sut = try makeSUT([row("home"), row("outside")])

    let start = Date()
    let files = await sut.files(ofItem: "item", on: server("home"), timeout: 5)

    guard case .answered(_, let answering) = files else { return XCTFail("\(files)") }
    XCTAssertEqual(answering.connectionID, "outside")
    XCTAssertLessThan(Date().timeIntervalSince(start), 2)
  }

  func testNoneAnsweringIsAServerThatIsAway() async throws {
    http.unreachable = ["home"]
    http.silent = ["outside"]
    let files = await try makeSUT([row("home"), row("outside")]).files(ofItem: "item", on: server("home"), timeout: 0.3)
    XCTAssertEqual(files, .unreachable)
  }

  /// On somebody else's network, the home address is another device
  func testAnotherDeviceAtAnAddressIsNeverSentTheSignIn() async throws {
    http.hosts["home"] = .init(serverId: "a friend's", tokens: ["token": "gianni"])
    http.hosts["outside"] = .init(serverId: "a router", tokens: [:])
    let sut = try makeSUT([row("home"), row("outside")])

    let files = await sut.files(ofItem: "item", on: server("home"), timeout: 5)

    XCTAssertEqual(files, .unreachable)
    XCTAssertEqual(http.tokensSent, [])
  }

  // MARK: - Which sign-in it takes

  /// A password typed at one address ends the other's sign-in
  func testARefusedSignInIsFollowedByTheOtherAddresss() async throws {
    http.unreachable = ["outside"]
    http.hosts["home"]?.tokens = ["new": "gianni"]
    let sut = try makeSUT([row("home", token: "ended"), row("outside", token: "new")])

    let files = await sut.files(ofItem: "item", on: server("home"), timeout: 5)
    let headers = await sut.headers(forConnection: "home", timeout: 5)

    guard case .answered(_, let answering) = files else { return XCTFail("\(files)") }
    XCTAssertEqual(answering.connectionID, "home")
    XCTAssertEqual(headers, .headers(["Authorization": "MediaBrowser Token=\"new\""]))
    let saved: [JellyfinConnectionData]? = try keychain.get(.jellyfinConnection)
    XCTAssertEqual(saved?.map(\.accessToken), ["ended", "new"], "only a sign-in saves one")
  }

  /// The old and the new machine both on: each takes only its own
  func testACopyOfTheServerKeepsItsOwnSignIn() async throws {
    http.hosts["outside"]?.tokens = ["copys": "gianni"]
    http.unreachable = ["home"]
    let sut = try makeSUT([row("home"), row("outside", token: "copys")])

    _ = await sut.files(ofItem: "item", on: server("home"), timeout: 5)

    XCTAssertEqual(http.tokensSent, ["copys"])
  }

  func testEveryTokenRefusedAsksToSignIn() async throws {
    http.hosts["home"]?.tokens = [:]
    http.unreachable = ["outside"]
    let sut = try makeSUT([row("home"), row("outside", token: "another")])

    let files = await sut.files(ofItem: "item", on: server("home"), timeout: 5)
    let headers = await sut.headers(forConnection: "home", timeout: 5)

    XCTAssertEqual(files, .sessionExpired(connectionID: "home"))
    XCTAssertEqual(headers, .sessionExpired)
  }

  /// While a book streams, with nobody asking for its files
  func testATokenRefusedWhilePlayingGivesTheNext() async throws {
    let sut = try makeSUT([row("home", token: "ended"), row("outside", token: "new")])

    let rejected = ["Authorization": "MediaBrowser Token=\"ended\""]
    let next = await sut.headers(forConnection: "home", afterRejecting: rejected, timeout: 5)
    XCTAssertEqual(next, .headers(["Authorization": "MediaBrowser Token=\"new\""]))

    let none = await sut.headers(
      forConnection: "home",
      afterRejecting: ["Authorization": "MediaBrowser Token=\"new\""],
      timeout: 5
    )
    XCTAssertEqual(none, .sessionExpired)
  }

  // MARK: - Progress

  func testProgressWaitsWhenNoAddressIsTheServer() async throws {
    http.hosts["home"] = .init(serverId: "a router", tokens: ["token": "gianni"])
    http.unreachable = ["outside"]
    let sut = try makeSUT([row("home"), row("outside")])

    do {
      _ = try await sut.reachable(row("home"), timeout: 1)
      XCTFail("a stranger's answer would count as saved")
    } catch {
      XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost, "kept, and tried again")
    }
  }

  func testOneAddressIsNotAskedFirst() async throws {
    let sut = try makeSUT([row("home")])
    let connection = try await sut.reachable(row("home"), timeout: 1)
    XCTAssertEqual(connection.id, "home")
    XCTAssertEqual(http.requests, 0)
  }

  // MARK: - Helpers

  private let book = SimpleExternalResource(
    providerName: "jellyfin",
    providerId: "item",
    syncStatus: "stream",
    lastSyncedAt: nil,
    hostId: "server"
  )

  private func makeSUT(_ rows: [JellyfinConnectionData]) throws -> JellyfinStreamLookup {
    try keychain.set(rows, key: .jellyfinConnection)
    return JellyfinStreamLookup(httpClient: http, keychain: keychain)
  }

  private func server(_ id: String) -> ExternalStreamServer {
    ExternalStreamServer(connectionID: id, url: URL(string: "http://\(id)")!)
  }

  private func row(
    _ host: String,
    serverId: String? = "server",
    userID: String = "gianni",
    token: String = "token",
    headers: [String: String] = [:]
  ) -> JellyfinConnectionData {
    JellyfinConnectionData(
      id: host,
      serverId: serverId,
      url: URL(string: "http://\(host)")!,
      serverName: "Jelly",
      userID: userID,
      userName: userID,
      accessToken: token,
      customHeaders: headers
    )
  }
}

/// Used from the test, and by the lookup's requests at once
private final class JellyfinHTTPStub: IntegrationHTTPClient, @unchecked Sendable {
  struct Host {
    let serverId: String
    var tokens: [String: String]
  }

  private struct State {
    var hosts: [String: Host]
    var unreachable = Set<String>()
    var silent = Set<String>()
    var tokensSent = [String]()
    var requests = 0
  }

  private let state: OSAllocatedUnfairLock<State>

  init(hosts: [String: Host]) { state = .init(initialState: State(hosts: hosts)) }

  var hosts: [String: Host] {
    get { state.withLock { $0.hosts } }
    set { state.withLock { $0.hosts = newValue } }
  }
  var unreachable: Set<String> {
    get { state.withLock { $0.unreachable } }
    set { state.withLock { $0.unreachable = newValue } }
  }
  var silent: Set<String> {
    get { state.withLock { $0.silent } }
    set { state.withLock { $0.silent = newValue } }
  }
  var tokensSent: [String] { state.withLock { $0.tokensSent } }
  var requests: Int { state.withLock { $0.requests } }

  func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let url = request.url!
    let name = url.host()!
    let token = request.value(forHTTPHeaderField: "Authorization")?.split(separator: "\"").dropFirst().first.map(String.init)
    let current = state.withLock {
      $0.requests += 1
      if let token { $0.tokensSent.append(token) }
      return $0
    }
    if current.silent.contains(name) { try await Task.sleep(for: .seconds(60)) }
    guard !current.unreachable.contains(name), let host = current.hosts[name] else { throw URLError(.cannotConnectToHost) }

    let isInfo = url.path() == "/System/Info/Public"
    let isKnown = isInfo || token.flatMap { host.tokens[$0] } != nil
    let response = HTTPURLResponse(url: url, statusCode: isKnown ? 200 : 401, httpVersion: nil, headerFields: nil)!
    return (Data((isInfo ? #"{"Id":"\#(host.serverId)"}"# : #"{"Id":"gianni"}"#).utf8), response)
  }

  func redirectLocation(for request: URLRequest) async throws -> URL { throw URLError(.unsupportedURL) }
}
