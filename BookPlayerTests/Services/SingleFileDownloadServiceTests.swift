//
//  SingleFileDownloadServiceTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Combine
import XCTest

@testable import BookPlayer

/// The one-at-a-time queue downloads from a media server's browser go through. AudiobookShelf's tokens last an
/// hour: a queued book gets its token as it starts, and another one when the server refuses it.
@MainActor
final class SingleFileDownloadServiceTests: XCTestCase {
  private var client: NetworkClientMock!
  private var sut: SingleFileDownloadService!
  private var errors = [Error?]()
  private var disposeBag = Set<AnyCancellable>()

  override func setUp() async throws {
    try await super.setUp()
    client = NetworkClientMock(mockedResponse: "")
    sut = SingleFileDownloadService(networkClient: client)
    sut.eventsPublisher
      .sink { [weak self] event in
        if case .error(_, _, let error) = event {
          self?.errors.append(error)
        }
      }
      .store(in: &disposeBag)
  }

  override func tearDown() async throws {
    disposeBag = []
    errors = []
    sut = nil
    client = nil
    try await super.tearDown()
  }

  func testAQueuedDownloadIsPreparedAsItStarts() async throws {
    var token = "first"
    sut.handleDownload([request("1"), request("2")]) { request, _ in Self.authorized(request, token) }
    await waitUntil("the first starts") { self.client.downloadRequests.count == 1 }

    token = "second"
    finish(try currentTask(), with: URLError(.networkConnectionLost))
    await waitUntil("the second starts") { self.client.downloadRequests.count == 2 }

    XCTAssertEqual(sent, ["first", "second"], "the second one gets the token of when it starts, not of when it was queued")
  }

  /// `URLSession` reports a 401 twice, and still lists the task at the first: only the second can start another
  func testARefusedDownloadIsSentOnceMoreWithOtherCredentials() async throws {
    sut.handleDownload([request("1"), request("2")]) { request, afterRejection in
      Self.authorized(request, afterRejection ? "fresh" : "old")
    }
    await waitUntil("the first starts") { self.client.downloadRequests.count == 1 }
    let refused = try currentTask()

    sut.progressDelegate.didFinishDownloadingTask?(refused, URL(fileURLWithPath: "/tmp/401-body"), unauthorized)
    await settle()
    XCTAssertEqual(client.downloadRequests.count, 1, "nothing starts while the session still lists the task")

    sut.progressDelegate.didFinishDownloadingTask?(refused, nil, unauthorized)
    await waitUntil("it's sent again") { self.client.downloadRequests.count == 2 }

    XCTAssertEqual(client.downloadRequests.map { $0.url?.lastPathComponent }, ["1", "1"], "the second book waits")
    XCTAssertEqual(sent, ["old", "fresh"])
    XCTAssertTrue(errors.isEmpty)

    // Refused again: final, and the queue goes on
    finish(try currentTask(), with: unauthorized)
    await waitUntil("the second book starts") { self.client.downloadRequests.count == 3 }
    XCTAssertEqual(client.downloadRequests.last?.url?.lastPathComponent, "2")
    XCTAssertFalse(errors.isEmpty)
  }

  /// A server on the local network answers before `NetworkClient.download` has returned the task: seen in the
  /// simulator, where the refused book was reported failed and the queue never went on
  func testAnAnswerBeforeTheTaskIsReturnedIsHandled() async throws {
    client.onDownload = { [weak self] task in
      guard let self, self.client.downloadRequests.count == 1 else { return }
      self.finish(task, with: self.unauthorized)
    }
    sut.handleDownload([request("1"), request("2")]) { request, afterRejection in
      Self.authorized(request, afterRejection ? "fresh" : "old")
    }
    await waitUntil("it's sent again") { self.client.downloadRequests.count == 2 }
    XCTAssertEqual(sent, ["old", "fresh"])
    XCTAssertTrue(errors.isEmpty)

    finish(try currentTask(), with: URLError(.networkConnectionLost))
    await waitUntil("the second book starts") { self.client.downloadRequests.count == 3 }
    XCTAssertEqual(client.downloadRequests.last?.url?.lastPathComponent, "2")
  }

  /// The session is over: the user reads that, once, not an error code
  func testARefusedDownloadWithNothingElseToSendSaysWhy() async throws {
    sut.handleDownload([request("1")]) { request, afterRejection in
      guard !afterRejection else { throw MediaServerDownloadError.sessionExpired }
      return request
    }
    await waitUntil("it starts") { self.client.downloadRequests.count == 1 }

    finish(try currentTask(), with: unauthorized)
    await waitUntil("the queue ends") { !self.sut.isDownloading }

    XCTAssertEqual(errors.map { $0 as? MediaServerDownloadError }, [.sessionExpired])
    XCTAssertEqual(client.downloadRequests.count, 1)
  }

  /// `URLSession` deletes the file once its callback returns
  func testAFinishedDownloadIsMovedBeforeItsCallbackReturns() async throws {
    let folderName = "SingleFileDownload-\(UUID().uuidString)"
    let folder = DataManager.getDocumentsFolderURL().appendingPathComponent(folderName)
    defer { try? FileManager.default.removeItem(at: folder) }
    let downloaded = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("audio".utf8).write(to: downloaded)
    sut.handleDownload([request("1.mp3"), request("2.mp3")], folderName: folderName)
    await waitUntil("the first starts") { self.client.downloadRequests.count == 1 }

    XCTAssertTrue(client.downloadSessions.last?.delegateQueue === OperationQueue.main, "its callbacks run on the main actor")
    sut.progressDelegate.didFinishDownloadingTask?(try currentTask(), downloaded, nil)

    XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("1.mp3")), Data("audio".utf8))
    XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.path))
    await waitUntil("the second starts") { self.client.downloadRequests.count == 2 }
    XCTAssertTrue(errors.isEmpty)
  }

  // MARK: - Helpers

  private let unauthorized = URLError(URLError.Code(rawValue: 401))

  private var sent: [String?] {
    client.downloadRequests.map { $0.value(forHTTPHeaderField: "Authorization") }
  }

  private func request(_ name: String) -> URLRequest {
    URLRequest(url: URL(string: "https://abs.example.com/\(name)")!)
  }

  private static func authorized(_ request: URLRequest, _ token: String) -> URLRequest {
    var request = request
    request.setValue(token, forHTTPHeaderField: "Authorization")
    return request
  }

  private func currentTask() throws -> URLSessionTask {
    try XCTUnwrap(client.downloadTasks.last)
  }

  /// A failure as `URLSession` ends the task with it; a 401 also comes with its body first
  private func finish(_ task: URLSessionTask, with error: URLError) {
    if error.code.rawValue == 401 {
      sut.progressDelegate.didFinishDownloadingTask?(task, URL(fileURLWithPath: "/tmp/401-body"), error)
    }
    sut.progressDelegate.didFinishDownloadingTask?(task, nil, error)
  }

  private func waitUntil(
    _ what: String,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () -> Bool
  ) async {
    let deadline = Date().addingTimeInterval(2)
    while !condition() {
      guard Date() < deadline else {
        XCTFail("Timed out waiting until \(what)", file: file, line: line)
        return
      }
      try? await Task.sleep(nanoseconds: 5_000_000)
    }
    await settle()
  }

  /// Gives the queue's hops to the main actor time to run
  private func settle() async {
    try? await Task.sleep(nanoseconds: 50_000_000)
  }
}
