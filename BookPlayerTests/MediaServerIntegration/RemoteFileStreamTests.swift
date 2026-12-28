//
//  RemoteFileStreamTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import AVFoundation
import XCTest

@testable import BookPlayerKit

/// The app reads an AudiobookShelf stream itself, since its token expires while the book plays
final class RemoteFileReaderTests: XCTestCase {
  private typealias Failure = RemoteFileReader.Failure

  private let file = Data("0123456789".utf8)
  private var authorization: AuthorizationStub!

  override func setUp() {
    super.setUp()
    authorization = AuthorizationStub()
    FileServerStub.reset()
  }

  override func tearDown() {
    FileServerStub.reset()
    super.tearDown()
  }

  private func makeReader(keepsTrying: Bool = false) -> RemoteFileReader {
    let reader = RemoteFileReader(
      url: FileServerStub.url,
      configuration: FileServerStub.configuration,
      retryDelay: { _ in .milliseconds(1) },
      authorization: { [authorization] in authorization!.headers(afterRejecting: $0) }
    )
    reader.keepsTrying = keepsTrying
    return reader
  }

  /// The bytes read, and why it stopped short
  private func read(
    _ reader: RemoteFileReader,
    from offset: Int64 = 0,
    to end: Int64? = nil
  ) async -> (text: String, failure: Failure?) {
    var data = Data()
    do {
      for try await event in reader.read(from: offset, to: end) {
        if case .data(let chunk) = event { data += chunk }
      }
      return (String(decoding: data, as: UTF8.self), nil)
    } catch {
      return (String(decoding: data, as: UTF8.self), error as? Failure)
    }
  }

  func testARange_isAskedForAndDescribed() async throws {
    FileServerStub.answer = { [file] in .serving(file, to: $0) }

    var events = [RemoteFileReader.Event]()
    for try await event in makeReader().read(from: 2, to: 5) { events.append(event) }

    XCTAssertEqual(events.first, .description(.init(mimeType: "audio/mpeg", length: 10, servesRanges: true)))
    XCTAssertEqual(events.dropFirst(), [.data(Data("234".utf8))])
    let request = try XCTUnwrap(FileServerStub.requests.first)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=2-4")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "token-1")
  }

  func testWithoutAnEnd_readsTheRestOfTheFile() async {
    FileServerStub.answer = { [file] in .serving(file, to: $0) }

    let result = await read(makeReader(), from: 6)

    XCTAssertEqual(result.text, "6789")
    XCTAssertEqual(FileServerStub.ranges, ["bytes=6-"])
  }

  /// The token expired between two requests: the read goes on with another one, and nobody notices
  func testARefusedToken_isReplaced() async {
    authorization.answers = [.headers(["Authorization": "expired"]), .headers(["Authorization": "fresh"])]
    FileServerStub.answer = { [file] request in
      request.value(forHTTPHeaderField: "Authorization") == "fresh" ? .serving(file, to: request) : .status(401)
    }

    let result = await read(makeReader())

    XCTAssertEqual(result.text, "0123456789")
    XCTAssertEqual(authorization.rejections, [nil, ["Authorization": "expired"]])
  }

  /// A long book goes through many tokens, on one read: each gets its own second chance
  func testEveryExpiry_getsAnotherToken() async {
    authorization.answers = ["a", "b", "c", "d"].map { .headers(["Authorization": $0]) }
    FileServerStub.answer = { [file] request in
      switch (request.value(forHTTPHeaderField: "Authorization"), request.value(forHTTPHeaderField: "Range")) {
      case ("b", "bytes=0-"): .serving(file.prefix(4), of: file, to: request, thenDrops: true)
      case ("d", "bytes=4-"): .serving(file, to: request)
      default: .status(401)
      }
    }

    let result = await read(makeReader(keepsTrying: true))

    XCTAssertEqual(result.text, "0123456789")
    XCTAssertEqual(authorization.rejections, [nil, ["Authorization": "a"], nil, ["Authorization": "c"]])
  }

  /// Its server was removed from the app: waiting won't bring it back
  func testAServerNoLongerSaved_isntWaitedFor() async {
    authorization.answers = [.noConnection]

    let result = await read(makeReader(keepsTrying: true))

    XCTAssertEqual(result.failure, .refused(status: nil))
    XCTAssertTrue(FileServerStub.requests.isEmpty)
  }

  func testRefusedTwice_isAnExpiredSession() async {
    FileServerStub.answer = { _ in .status(401) }

    let result = await read(makeReader(keepsTrying: true))

    XCTAssertEqual(result.failure, .sessionExpired)
    XCTAssertEqual(FileServerStub.requests.count, 2)
  }

  func testASessionThatEnded_asksTheServerNothing() async {
    authorization.answers = [.sessionExpired]

    let result = await read(makeReader(keepsTrying: true))

    XCTAssertEqual(result.failure, .sessionExpired)
    XCTAssertTrue(FileServerStub.requests.isEmpty)
  }

  /// A connection that drops, then a server restarting: the read goes on from the byte it had reached
  func testADroppedConnection_goesOnFromTheLastByte() async {
    FileServerStub.answer = { [file] request in
      switch FileServerStub.requests.count {
      case 1: .serving(file.prefix(4), of: file, to: request, thenDrops: true)
      case 2, 3: .status(502)
      default: .serving(file, to: request)
      }
    }

    let result = await read(makeReader(keepsTrying: true))

    XCTAssertEqual(result.text, "0123456789")
    XCTAssertEqual(FileServerStub.ranges, ["bytes=0-", "bytes=4-", "bytes=4-", "bytes=4-"])
  }

  /// The token can't be refreshed while the server restarts: that's waited for too, never taken for a
  /// session that ended
  func testATokenThatCantBeRefreshedYet_isWaitedFor() async {
    authorization.answers = [.unreachable, .unreachable, .headers(["Authorization": "t"])]
    FileServerStub.answer = { [file] in .serving(file, to: $0) }

    let result = await read(makeReader(keepsTrying: true))

    XCTAssertEqual(result.text, "0123456789")
  }

  /// Before the file can play, whoever opens it decides what to do (the cloud copy, an alert)
  func testUntilItKeepsTrying_aServerThatsAwayIsAFailure() async {
    FileServerStub.answer = { _ in .status(502) }

    let result = await read(makeReader())

    XCTAssertEqual(result.failure, .unavailable)
    XCTAssertEqual(FileServerStub.requests.count, 1)
  }

  /// AudiobookShelf's file ids are inodes: a file replaced on the server is gone at the old one
  func testAFileThatsGone_isntAskedForAgain() async {
    FileServerStub.answer = { _ in .status(404) }

    let result = await read(makeReader(keepsTrying: true))

    XCTAssertEqual(result.failure, .refused(status: 404))
    XCTAssertEqual(FileServerStub.requests.count, 1)
  }

  /// A proxy that ignores ranges answers 200 with the whole file: right only from its start
  func testAServerThatIgnoresRanges_countsOnlyFromTheStart() async {
    FileServerStub.answer = { [file] _ in .init(status: 200, headers: ["Content-Length": "10"], data: file) }

    let start = await read(makeReader(), from: 0, to: 3)
    let middle = await read(makeReader(), from: 3, to: 6)

    XCTAssertEqual(start.text, "012")
    XCTAssertEqual(middle.text, "")
    XCTAssertEqual(middle.failure, .refused(status: 200))
  }

  /// The book was closed while its server was away
  func testClosing_endsAReadThatsWaiting() async {
    let reader = makeReader(keepsTrying: true)
    let asked = expectation(description: "the server was asked")
    asked.assertForOverFulfill = false
    FileServerStub.answer = { _ in
      asked.fulfill()
      return .status(502)
    }
    let ended = expectation(description: "the read ended")
    Task {
      _ = await read(reader)
      ended.fulfill()
    }
    await fulfillment(of: [asked], timeout: 2)
    await waitUntil { reader.isWaitingForServer }
    XCTAssertTrue(reader.isWaitingForServer)

    reader.close()

    await fulfillment(of: [ended], timeout: 2)
    XCTAssertFalse(reader.isWaitingForServer)
  }

  /// The server is back: nothing is waited for once bytes come again
  func testAServerThatComesBack_isntWaitedForAnyMore() async throws {
    let reader = makeReader(keepsTrying: true)
    FileServerStub.answer = { [file] request in
      FileServerStub.requests.count == 1 ? .status(502) : .serving(file, to: request)
    }

    for try await event in reader.read(from: 0) {
      if case .data = event { XCTAssertFalse(reader.isWaitingForServer) }
    }
    XCTAssertEqual(FileServerStub.requests.count, 2)
  }
}

/// AVFoundation itself asks the loader for the bytes here: only the server is a stub
final class StreamAssetLoaderTests: XCTestCase {
  override func setUp() {
    super.setUp()
    FileServerStub.reset()
  }

  override func tearDown() {
    FileServerStub.reset()
    super.tearDown()
  }

  private func makeLoader() -> StreamAssetLoader {
    StreamAssetLoader(
      reader: RemoteFileReader(
        url: FileServerStub.url,
        configuration: FileServerStub.configuration,
        retryDelay: { _ in .milliseconds(1) },
        authorization: { _ in .headers([:]) }
      )
    )
  }

  /// A second of silence: 8 kHz, mono, 16 bit
  private static let wav: Data = {
    func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    let samples = Data(count: 16_000)
    var data = Data("RIFF".utf8) + bytes(UInt32(36 + samples.count)) + Data("WAVEfmt ".utf8)
    data += bytes(UInt32(16)) + bytes(UInt16(1)) + bytes(UInt16(1)) + bytes(UInt32(8_000)) + bytes(UInt32(16_000))
    data += bytes(UInt16(2)) + bytes(UInt16(16)) + Data("data".utf8) + bytes(UInt32(samples.count))
    return data + samples
  }()

  /// A WAV on purpose: an asset made with `AVURLAssetPreferPreciseDurationAndTimingKey` at false can't read one
  func testAVFoundation_readsTheFileThroughTheApp() async throws {
    FileServerStub.answer = { .serving(Self.wav, to: $0, mimeType: "audio/wav") }
    let loader = makeLoader()

    let duration = try await loader.asset.load(.duration)

    XCTAssertEqual(duration.seconds, 1, accuracy: 0.01)
    XCTAssertNil(loader.failure.value)
  }

  /// Until the item can play AVFoundation has to hear of the failure, or the load would never end
  func testBeforeItCanPlay_aFailureEndsTheLoad() async {
    FileServerStub.answer = { _ in .status(502) }
    let loader = makeLoader()

    do {
      _ = try await loader.asset.load(.duration)
      XCTFail("the load should fail")
    } catch {
      XCTAssertEqual(loader.failure.value as? RemoteFileReader.Failure, .unavailable)
    }
  }

  /// From then on AVFoundation goes on waiting, and the refusal is kept for when the audio runs out
  func testOnceItCanPlay_aRefusalLeavesAVFoundationWaiting() async {
    FileServerStub.answer = { _ in .status(404) }
    let loader = makeLoader()
    loader.itemCanPlay()

    let load = Task {
      defer { XCTAssertTrue(Task.isCancelled, "AVFoundation was told") }
      return try await loader.asset.load(.duration)
    }
    await waitUntil { loader.failure.value != nil }
    try? await Task.sleep(for: .milliseconds(100))

    XCTAssertEqual(loader.failure.value as? RemoteFileReader.Failure, .refused(status: 404))
    load.cancel()
  }
}

// MARK: - Doubles

private func waitUntil(_ condition: () -> Bool) async {
  let deadline = Date().addingTimeInterval(2)
  while !condition(), Date() < deadline {
    try? await Task.sleep(for: .milliseconds(5))
  }
}

/// Gives the headers in `answers`, in order and then the last one, recording the ones it was told were refused
private final class AuthorizationStub: @unchecked Sendable {
  private let lock = NSLock()
  private var given = 0
  private(set) var rejections = [[String: String]?]()
  var answers: [ExternalStreamHeaders] = [.headers(["Authorization": "token-1"])]

  func headers(afterRejecting rejected: [String: String]?) -> ExternalStreamHeaders {
    lock.withLock {
      rejections.append(rejected)
      defer { given += 1 }
      return answers[min(given, answers.count - 1)]
    }
  }
}

/// The media server. `URLSession` makes its own instance for each request, so what it answers is shared
private final class FileServerStub: URLProtocol {
  struct Answer {
    var status: Int
    var headers = [String: String]()
    var data = Data()
    var drops = false

    static func status(_ status: Int) -> Answer { Answer(status: status) }

    /// The range asked for, out of `file`. `served` is how much of the file there is to give before it drops
    static func serving(
      _ served: Data,
      of file: Data? = nil,
      to request: URLRequest,
      mimeType: String = "audio/mpeg",
      thenDrops drops: Bool = false
    ) -> Answer {
      let range = request.value(forHTTPHeaderField: "Range")!.dropFirst("bytes=".count).split(separator: "-")
      let size = (file ?? served).count
      let start = Int(range[0])!
      let end = range.count > 1 ? min(Int(range[1])!, size - 1) : size - 1
      return Answer(
        status: 206,
        headers: [
          "Content-Type": mimeType,
          "Content-Range": "bytes \(start)-\(end)/\(size)",
          "Content-Length": "\(end - start + 1)",
        ],
        data: Data(served[start..<min(end + 1, served.count)]),
        drops: drops
      )
    }
  }

  static let url = URL(string: "https://abs.example.com/api/items/li_1/file/1")!
  static var configuration: URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FileServerStub.self]
    return configuration
  }

  private static let lock = NSLock()
  private static var _requests = [URLRequest]()
  private static var _answer: (URLRequest) -> Answer = { _ in .status(500) }

  static var requests: [URLRequest] { lock.withLock { _requests } }
  static var ranges: [String?] { requests.map { $0.value(forHTTPHeaderField: "Range") } }
  static var answer: (URLRequest) -> Answer {
    get { lock.withLock { _answer } }
    set { lock.withLock { _answer = newValue } }
  }

  static func reset() {
    lock.withLock {
      _requests = []
      _answer = { _ in .status(500) }
    }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    Self.lock.withLock { Self._requests.append(request) }
    let answer = Self.answer(request)
    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: answer.status,
      httpVersion: "HTTP/1.1",
      headerFields: answer.headers
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if !answer.data.isEmpty {
      client?.urlProtocol(self, didLoad: answer.data)
    }
    if answer.drops {
      // Later: an error at once would discard the data
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
        self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
      }
    } else {
      client?.urlProtocolDidFinishLoading(self)
    }
  }

  override func stopLoading() {}
}
