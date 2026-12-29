//
//  MediaServerProgressPushTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

@testable import BookPlayerKit
import XCTest

/// A progress push carries when the position was reached (the book's `lastPlayDate`), as the Android
/// app's does: Jellyfin stores a date only when a client sends one, and AudiobookShelf otherwise records
/// the moment the push landed.
final class ExternalUpdateLastPlayedDateTests: XCTestCase {
  func testTheTaskTimestampBecomesTheDate() {
    XCTAssertEqual(
      ExternalUpdateProgressOperation.lastPlayedDate(fromTimestamp: 1_790_000_000.5),
      Date(timeIntervalSince1970: 1_790_000_000.5)
    )
  }

  /// The timestamp is persisted with the task, so a value no date has must be dropped, not converted:
  /// the AudiobookShelf push turns it into an integer, which traps on NaN or infinity on every pop.
  func testValuesNoRealDateHasAreLeftOut() {
    for timestamp in [nil, .nan, .infinity, -.infinity, -1, 1e12] as [Double?] {
      XCTAssertNil(
        ExternalUpdateProgressOperation.lastPlayedDate(fromTimestamp: timestamp),
        "\(String(describing: timestamp))"
      )
    }
  }
}

@MainActor
final class AudiobookShelfProgressPushTests: XCTestCase {
  private var http: ProgressHTTPStub!
  private var service: AudiobookShelfConnectionService!

  override func setUp() {
    super.setUp()
    http = ProgressHTTPStub()
    let keychain = KeychainServiceMock()
    service = AudiobookShelfConnectionService(
      keychainService: keychain,
      httpClient: http,
      sessions: AudiobookShelfSessions(keychain: keychain, http: http)
    )
    service.useConnection(
      AudiobookShelfConnectionData(
        url: URL(string: "https://abs.example.com")!,
        serverName: "ABS",
        userID: "u1",
        userName: "reader",
        apiToken: "t"
      )
    )
  }

  override func tearDown() {
    http = nil
    service = nil
    super.tearDown()
  }

  private func sentBody() throws -> [String: Any] {
    let request = try XCTUnwrap(http.requests.first)
    XCTAssertEqual(request.httpMethod, "PATCH")
    XCTAssertEqual(request.url?.path, "/api/me/progress/li_1")
    let body = try XCTUnwrap(request.httpBody)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
  }

  func testThePushSendsWhenThePositionWasReachedInMilliseconds() async throws {
    try await service.updateProgress(
      for: "li_1",
      progress: 0.5,
      currentTime: 120,
      lastUpdate: Date(timeIntervalSince1970: 1_790_000_000.123)
    )

    let body = try sentBody()
    XCTAssertEqual(body["lastUpdate"] as? Int64, 1_790_000_000_123)
    XCTAssertEqual(body["progress"] as? Double, 0.5)
    XCTAssertEqual(body["currentTime"] as? Double, 120)
  }

  /// Without a date the key is left out, so the server stamps the push itself rather than reading a null.
  func testAPushWithoutADateLeavesTheKeyOut() async throws {
    try await service.updateProgress(for: "li_1", progress: 0.5, currentTime: 120, lastUpdate: nil)

    let body = try sentBody()
    XCTAssertNil(body["lastUpdate"])
    XCTAssertEqual(body["progress"] as? Double, 0.5)
  }
}

/// A book whose address no saved server has: its server moved, or it was added at another of its addresses
@MainActor
final class AudiobookShelfProgressPushServerTests: XCTestCase {
  private var http: ProgressHTTPStub!
  private var service: AudiobookShelfConnectionService!

  /// Signed in to a friend's server, then to one at its home address and at the one for outside
  override func setUpWithError() throws {
    try super.setUpWithError()
    http = ProgressHTTPStub()
    let keychain = KeychainServiceMock()
    try keychain.set(
      [("friend", "u-friend"), ("home", "u1"), ("outside", "u1")].map { host, userID in
        AudiobookShelfConnectionData(
          id: host, url: URL(string: "https://\(host)")!, serverName: host, userID: userID, userName: "reader", apiToken: "t"
        )
      },
      key: .audiobookshelfConnection
    )
    service = AudiobookShelfConnectionService(
      keychainService: keychain, httpClient: http, sessions: AudiobookShelfSessions(keychain: keychain, http: http)
    )
    service.setup()
  }

  override func tearDown() {
    http = nil
    service = nil
    super.tearDown()
  }

  private var asked: [String?] { http.requests.map { $0.url?.host() } }

  private func push(addedAt hostId: String?) async throws {
    try await service.updateProgress(for: "li_1", addedAt: hostId, progress: 0.5, currentTime: 120, lastUpdate: nil)
  }

  func testThePushGoesToTheServerTheBookWasAddedFrom() async throws {
    try await push(addedAt: "https://home")

    XCTAssertEqual(asked, ["home"])
  }

  /// Every other server answers 404 and changes nothing
  func testWithoutThatAddressItGoesToTheServerThatHasTheBook() async throws {
    http.answers = ["friend": 404]

    try await push(addedAt: "http://192.168.1.10:13378")

    XCTAssertEqual(asked, ["friend", "home"])
  }

  /// Nothing answers at home, or a proxy left behind there does
  func testAwayFromHomeItGoesToTheSameServersOtherAddress() async throws {
    try await push(addedAt: "https://home", home: nil)
    try await push(addedAt: "https://home", home: 404)

    XCTAssertEqual(asked, ["home", "outside", "home", "outside"])
  }

  private func push(addedAt hostId: String, home: Int?) async throws {
    http.answers["home"] = .some(home)
    try await push(addedAt: hostId)
  }

  /// Retried while the server known to have the book is away, dropped when none is known to: it would hold back the others
  func testOnlyAPushItsServerDidntTakeFails() async throws {
    http.answers = ["friend": 404, "home": nil, "outside": nil]

    try await push(addedAt: "http://192.168.1.10:13378")
    XCTAssertEqual(asked, ["friend", "home", "outside"])

    do {
      try await push(addedAt: "https://home")
      XCTFail("it's sent again later")
    } catch {
      XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost)
    }
  }

  /// The server left its home address, still saved here, and the book is gone from it, or its session is over: tried
  /// again until that address answers, the push would hold back the others for good
  func testWhatTheServerSaysCountsOverADeadAddress() async {
    for (status, expected) in [(404, false), (401, true)] {
      http.answers = ["home": nil, "outside": status]

      do {
        try await push(addedAt: "https://home")
        XCTFail("it says so")
      } catch {
        XCTAssertEqual((error as? IntegrationError)?.isSessionExpired, expected)
      }
    }
  }
}

/// `@unchecked Sendable`: a test double read from one task at a time.
private final class ProgressHTTPStub: IntegrationHTTPClient, @unchecked Sendable {
  private(set) var requests = [URLRequest]()
  /// The status each host answers, 200 for one that isn't here. Nil doesn't answer
  var answers: [String: Int?] = [:]

  func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    requests.append(request)
    guard let status = answers[request.url?.host() ?? "", default: 200] else { throw URLError(.cannotConnectToHost) }
    return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
  }

  func redirectLocation(for request: URLRequest) async throws -> URL {
    throw URLError(.unsupportedURL)
  }
}
