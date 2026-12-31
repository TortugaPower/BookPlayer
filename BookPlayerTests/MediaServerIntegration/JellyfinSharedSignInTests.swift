//
//  JellyfinSharedSignInTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

@testable import BookPlayer
@testable import BookPlayerKit
import os
import XCTest

/// One Jellyfin server at several addresses: Jellyfin keeps one sign-in per user and device, so its addresses share it
@MainActor
final class JellyfinSharedSignInTests: XCTestCase {
  private var service: JellyfinConnectionService!
  private let home = "https://home.example.com"
  private let outside = "https://outside.example.com"

  override func setUp() async throws {
    let server = JellyfinStub.Server(id: "server", tokens: ["home-token": "gianni"])
    JellyfinStub.state.withLock {
      $0 = .init(servers: [server], hosts: ["home.example.com": 0, "outside.example.com": 0])
    }
  }

  override func tearDown() async throws {
    service = nil
  }

  func testAServerOfTheAccountNeedsNoPassword() async throws {
    try save([connection(home, token: "home-token")])
    let viewModel = JellyfinConnectionViewModel(
      connectionService: service,
      mode: .addServer,
      offered: offered(outside, username: "Gianni ")
    )

    try await viewModel.reconnect()

    XCTAssertNotNil(viewModel.signInCompletedAt)
    XCTAssertEqual(tokens, [home: "home-token", outside: "home-token"])
    XCTAssertEqual(service.connection?.url.absoluteString, outside)
    XCTAssertEqual(service.client?.accessToken, "home-token")
    XCTAssertFalse(requests.contains { $0.path.hasPrefix("/Users/Authenticate") })
  }

  /// The screen that asks how to sign in says the name somebody gave it, not Jellyfin's own
  func testSigningInAgainKeepsTheNameItHas() async throws {
    try save([connection(home, token: "spent")])
    service.renameConnection(id: service.connections[0].id, to: "Attic")
    let viewModel = JellyfinConnectionViewModel(connectionService: service, mode: .viewDetails)
    viewModel.prepareReauth()

    try await viewModel.reconnect()
    XCTAssertEqual(viewModel.form.serverName, "Attic")

    // The address can be typed over, with another server's
    JellyfinStub.state.withLock {
      $0.servers.append(.init(id: "a friend's", tokens: [:]))
      $0.hosts["outside.example.com"] = 1
    }
    viewModel.form.serverUrl = outside
    try await viewModel.handleConnectAction()
    XCTAssertEqual(viewModel.form.serverName, "Jelly")
  }

  func testAnAddressTypedInOffersTheSignInAndTheOtherWays() async throws {
    try save([connection(home, token: "home-token")])
    let viewModel = JellyfinConnectionViewModel(connectionService: service, mode: .addServer)
    viewModel.form.serverUrl = outside

    try await viewModel.handleConnectAction()

    XCTAssertNil(viewModel.signInCompletedAt, "someone else may be signing in")
    XCTAssertEqual(viewModel.sharedSignIns.map(\.userName), ["gianni"])
    XCTAssertEqual(viewModel.flowPath, [.method])

    try viewModel.handleShareSignInAction(id: viewModel.sharedSignIns[0].id)

    XCTAssertNotNil(viewModel.signInCompletedAt)
    XCTAssertEqual(tokens, [home: "home-token", outside: "home-token"])
    XCTAssertEqual(service.connection?.serverId, "server")
  }

  /// A book only tells its server's address, not who listens there
  func testABooksServerOffersTheSignInToo() async throws {
    try save([connection(home, token: "home-token")])
    let viewModel = JellyfinConnectionViewModel(
      connectionService: service,
      mode: .addServer,
      offered: SyncedMediaServer(.init(provider: .jellyfin, hostId: outside))
    )

    try await viewModel.reconnect()

    XCTAssertEqual(viewModel.sharedSignIns.map(\.userName), ["gianni"])
    XCTAssertEqual(viewModel.flowPath, [.method])
  }

  /// A server restored on another machine has the same id, and doesn't know the other one's sign-ins
  func testACopyOfTheServerAsksForThePassword() async throws {
    JellyfinStub.state.withLock {
      $0.servers.append(.init(id: "server", tokens: [:]))
      $0.hosts["outside.example.com"] = 1
    }
    try save([connection(home, token: "home-token")])
    let viewModel = JellyfinConnectionViewModel(
      connectionService: service,
      mode: .addServer,
      offered: offered(outside, username: "gianni")
    )

    try await viewModel.reconnect()
    XCTAssertEqual(viewModel.flowPath, [.password])

    viewModel.form.password = "x"
    try await viewModel.handleSignInAction()

    XCTAssertEqual(tokens[home], "home-token", "the first one's still works, and stays")
    XCTAssertEqual(tokens[outside], "new-token")
  }

  func testAnotherServerIsNeverSentTheSignIn() async throws {
    JellyfinStub.state.withLock {
      $0.servers.append(.init(id: "a friend's", tokens: [:]))
      $0.hosts["outside.example.com"] = 1
    }
    try save([connection(home, token: "home-token")])
    let viewModel = JellyfinConnectionViewModel(connectionService: service, mode: .addServer)
    viewModel.form.serverUrl = outside

    try await viewModel.handleConnectAction()

    XCTAssertEqual(viewModel.flowPath, [.password])
    XCTAssertFalse(requests.contains { $0.authorization.contains("home-token") })
  }

  func testAnotherPersonsSignInIsNotUsed() async throws {
    try save([connection(home, token: "home-token")])
    let viewModel = JellyfinConnectionViewModel(
      connectionService: service,
      mode: .addServer,
      offered: offered(outside, username: "partner")
    )

    try await viewModel.reconnect()

    XCTAssertNil(viewModel.signInCompletedAt)
    XCTAssertEqual(viewModel.flowPath, [.password])
    XCTAssertEqual(tokens, [home: "home-token"])
  }

  func testAnExpiredAddressTakesTheOneThatWorks() async throws {
    try save([connection(home, token: "ended"), connection(outside, token: "home-token")])
    let homeID = try XCTUnwrap(service.connections.first?.id)
    let viewModel = JellyfinConnectionViewModel(connectionService: service, connectionId: homeID)
    viewModel.prepareReauth()

    try await viewModel.reconnect()

    XCTAssertNotNil(viewModel.signInCompletedAt)
    XCTAssertEqual(tokens, [home: "home-token", outside: "home-token"])
    XCTAssertEqual(service.connections.map(\.url.absoluteString), [home, outside])
    XCTAssertEqual(service.connection?.id, homeID)
  }

  /// The server can refuse a request from a sign-in it knows: trying that one again would only come back here
  func testTheRefusedSignInIsNotTriedAgain() async throws {
    try save([connection(home, token: "home-token"), connection(outside, token: "home-token")])
    let viewModel = JellyfinConnectionViewModel(
      connectionService: service,
      connectionId: try XCTUnwrap(service.connections.first?.id)
    )
    viewModel.prepareReauth()

    try await viewModel.reconnect()

    XCTAssertNil(viewModel.signInCompletedAt)
    XCTAssertEqual(viewModel.flowPath, [.password])
  }

  /// They can hold a proxy's password, and are for the address they were saved with
  func testAnAddressGetsOnlyItsOwnHeaders() async throws {
    try save([connection(home, token: "home-token", headers: ["X-Home": "secret"])])
    let viewModel = JellyfinConnectionViewModel(connectionService: service, mode: .addServer)
    viewModel.form.setValues(url: outside, serverName: "", userName: "", customHeaders: ["X-Outside": "mine"])

    try await viewModel.handleConnectAction()
    try viewModel.handleShareSignInAction(id: viewModel.sharedSignIns[0].id)

    let sent = requests.filter { $0.host == "outside.example.com" }
    XCTAssertFalse(sent.isEmpty)
    XCTAssertTrue(sent.allSatisfy { $0.headers["X-Home"] == nil && $0.headers["X-Outside"] == "mine" })
    XCTAssertEqual(service.connection?.customHeaders, ["X-Outside": "mine"])
  }

  func testTheSignInEndsWithTheLastAddress() async throws {
    try save([connection(home, token: "home-token"), connection(outside, token: "home-token")])

    service.deleteConnection(id: service.connections[0].id)
    service.deleteConnection(id: service.connections[0].id)

    try await waitForLogout()
    XCTAssertEqual(logouts, ["outside.example.com"])
  }

  func testAServerThatIsNotTheActiveOneIsSignedOutOfToo() async throws {
    try save([connection(home, token: "home-token"), connection(outside, token: "another")])

    service.deleteConnection(id: service.connections[1].id)

    try await waitForLogout()
    XCTAssertEqual(logouts, ["outside.example.com"])
    XCTAssertEqual(service.client?.accessToken, "home-token")
  }

  func testAServerSavedWithoutItsIdLearnsIt() async throws {
    try save([connection(home, token: "home-token", serverId: nil)])

    _ = try await service.fetchTopLevelItems()

    XCTAssertEqual(service.connections.map(\.serverId), ["server"])
  }

  // MARK: - Helpers

  private var tokens: [String: String] {
    Dictionary(uniqueKeysWithValues: service.connections.map { ($0.url.absoluteString, $0.accessToken) })
  }

  private var requests: [JellyfinStub.Sent] { JellyfinStub.state.withLock { $0.requests } }

  private var logouts: [String] { requests.filter { $0.path == "/Sessions/Logout" }.map(\.host) }

  /// Nobody waits for it in the app
  private func waitForLogout() async throws {
    for _ in 0..<100 where logouts.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
  }

  private func save(_ connections: [JellyfinConnectionData]) throws {
    let keychain = KeychainServiceMock()
    try keychain.set(connections, key: .jellyfinConnection)
    let session = URLSessionConfiguration.ephemeral
    session.protocolClasses = [JellyfinStub.self]
    service = JellyfinConnectionService(keychainService: keychain, sessionConfiguration: session)
    service.setup()
    service.activateConnection(id: connections[0].id)
  }

  private func connection(
    _ url: String,
    token: String,
    serverId: String? = "server",
    headers: [String: String] = [:]
  ) -> JellyfinConnectionData {
    JellyfinConnectionData(
      serverId: serverId,
      url: URL(string: url)!,
      serverName: "Jelly",
      userID: "gianni",
      userName: "gianni",
      accessToken: token,
      customHeaders: headers
    )
  }

  private func offered(_ url: String, username: String) -> SyncedMediaServer {
    SyncedMediaServer(
      JellyfinConnectionData(
        url: URL(string: url)!,
        serverName: "Jelly",
        userID: "",
        userName: username,
        accessToken: ""
      )
    )
  }
}

/// Jellyfin as 12.4 was seen to behave: a user's new sign-in ends the device's previous one
private final class JellyfinStub: URLProtocol {
  struct Server {
    let id: String
    /// Whose each one is
    var tokens: [String: String]
  }

  struct Sent {
    let host: String
    let path: String
    let headers: [String: String]
    var authorization: String { headers["Authorization"] ?? "" }
  }

  struct State {
    var servers = [Server]()
    /// Which server each host leads to
    var hosts = [String: Int]()
    var requests = [Sent]()
  }

  static let state = OSAllocatedUnfairLock(initialState: State())

  override class func canInit(with request: URLRequest) -> Bool {
    state.withLock { $0.hosts[request.url?.host() ?? ""] != nil }
  }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    let url = request.url!
    let sent = Sent(host: url.host()!, path: url.path(), headers: request.allHTTPHeaderFields ?? [:])
    let body = Self.state.withLock { $0.answer(sent) }
    let response = HTTPURLResponse(
      url: url,
      statusCode: body == nil ? 401 : 200,
      httpVersion: nil,
      headerFields: ["Content-Type": "application/json"]
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data((body ?? "").utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

extension JellyfinStub.State {
  /// Nil when it's refused
  fileprivate mutating func answer(_ sent: JellyfinStub.Sent) -> String? {
    requests.append(sent)
    let index = hosts[sent.host]!
    let id = servers[index].id
    let token = servers[index].tokens.keys.first { sent.authorization.contains($0) }

    switch sent.path {
    case "/System/Info/Public":
      return #"{"Id":"\#(id)","ServerName":"Jelly"}"#
    case "/QuickConnect/Enabled":
      return "false"
    case "/Users/AuthenticateByName":
      servers[index].tokens = ["new-token": "gianni"]
      return #"{"AccessToken":"new-token","User":{"Id":"gianni","Name":"gianni"}}"#
    default:
      guard let token, let user = servers[index].tokens[token] else { return nil }
      if sent.path == "/Sessions/Logout" { servers[index].tokens[token] = nil }
      return sent.path == "/Users/Me"
        ? #"{"Id":"\#(user)","Name":"\#(user)"}"#
        : #"{"Items":[{"Id":"books","Name":"Books","ServerId":"\#(id)"}],"TotalRecordCount":1}"#
    }
  }
}
