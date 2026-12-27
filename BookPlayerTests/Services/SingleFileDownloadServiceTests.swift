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
  /// What each queue told once it ended
  private var failures = [String]()
  private var disposeBag = Set<AnyCancellable>()

  override func setUp() async throws {
    try await super.setUp()
    client = NetworkClientMock(mockedResponse: "")
    sut = SingleFileDownloadService(networkClient: client)
    sut.failuresPublisher
      .sink { [weak self] in self?.failures.append($0.message) }
      .store(in: &disposeBag)
  }

  override func tearDown() async throws {
    disposeBag = []
    failures = []
    sut = nil
    client = nil
    try await super.tearDown()
  }

  func testAQueuedDownloadIsPreparedAsItStarts() async throws {
    var token = "first"
    sut.handleDownload([file("1"), file("2")]) { request, _ in Self.authorized(request, token) }
    await waitUntil("the first starts") { self.client.downloadRequests.count == 1 }

    token = "second"
    finish(try currentTask(), with: URLError(.networkConnectionLost))
    await waitUntil("the second starts") { self.client.downloadRequests.count == 2 }

    XCTAssertEqual(sent, ["first", "second"], "the second one gets the token of when it starts, not of when it was queued")
  }

  /// `URLSession` reports a 401 twice, and still lists the task at the first: only the second can start another
  func testARefusedDownloadIsSentOnceMoreWithOtherCredentials() async throws {
    sut.handleDownload([file("1"), file("2")]) { request, afterRejection in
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
    XCTAssertTrue(failures.isEmpty)

    // Refused again: final, and the queue goes on
    finish(try currentTask(), with: unauthorized)
    await waitUntil("the second book starts") { self.client.downloadRequests.count == 3 }
    XCTAssertEqual(client.downloadRequests.last?.url?.lastPathComponent, "2")
    XCTAssertTrue(failures.isEmpty, "told once the queue has ended")
  }

  /// A server on the local network answers before `NetworkClient.download` has returned the task: seen in the
  /// simulator, where the refused book was reported failed and the queue never went on
  func testAnAnswerBeforeTheTaskIsReturnedIsHandled() async throws {
    client.onDownload = { [weak self] task in
      guard let self, self.client.downloadRequests.count == 1 else { return }
      self.finish(task, with: self.unauthorized)
    }
    sut.handleDownload([file("1"), file("2")]) { request, afterRejection in
      Self.authorized(request, afterRejection ? "fresh" : "old")
    }
    await waitUntil("it's sent again") { self.client.downloadRequests.count == 2 }
    XCTAssertEqual(sent, ["old", "fresh"])
    XCTAssertTrue(failures.isEmpty)

    finish(try currentTask(), with: URLError(.networkConnectionLost))
    await waitUntil("the second book starts") { self.client.downloadRequests.count == 3 }
    XCTAssertEqual(client.downloadRequests.last?.url?.lastPathComponent, "2")
  }

  /// The session is over: the user reads that, once, not an error code
  func testARefusedDownloadWithNothingElseToSendSaysWhy() async throws {
    sut.handleDownload([file("1")]) { request, afterRejection in
      guard !afterRejection else { throw MediaServerDownloadError.sessionExpired }
      return request
    }
    await waitUntil("it starts") { self.client.downloadRequests.count == 1 }

    finish(try currentTask(), with: unauthorized)
    await waitUntil("the queue ends") { !self.sut.isDownloading }

    XCTAssertEqual(failures, ["Book 1\n\("download_error_session_expired".localized)"])
    XCTAssertEqual(client.downloadRequests.count, 1)
  }

  /// `URLSession` reports a failed answer twice, and the next book starts right after the first: each book is told
  /// once, by its name, with what the answer means
  func testTheBooksThatFailedAreToldTogetherOnceTheQueueEnds() async throws {
    let statuses = [404, 403, 404]
    sut.handleDownload([file("1"), file("2"), file("3")])
    for (index, status) in statuses.enumerated() {
      await waitUntil("book \(index + 1) starts") { self.client.downloadRequests.count == index + 1 }
      XCTAssertTrue(failures.isEmpty, "told once the queue has ended")
      let task = try currentTask()
      let error = URLError(URLError.Code(rawValue: status))
      sut.progressDelegate.didFinishDownloadingTask?(task, URL(fileURLWithPath: "/tmp/error-body"), error)
      sut.progressDelegate.didFinishDownloadingTask?(task, nil, error)
    }

    let noFile = "download_error_no_server_file".localized
    let refused = "download_error_server_refused".localized
    XCTAssertEqual(failures, ["Book 1\nBook 3\n\(noFile)\n\nBook 2\n\(refused)"])
  }

  /// The next queue doesn't tell the last one's failures again
  func testAQueueTellsItsOwnFailuresOnly() async throws {
    sut.handleDownload([file("1")])
    await waitUntil("it starts") { self.client.downloadRequests.count == 1 }
    finish(try currentTask(), with: URLError(URLError.Code(rawValue: 404)))

    sut.handleDownload([file("2")])
    await waitUntil("the next queue starts") { self.client.downloadRequests.count == 2 }
    finish(try currentTask(), with: URLError(URLError.Code(rawValue: 503)))

    XCTAssertEqual(failures, [
      "Book 1\n\("download_error_no_server_file".localized)",
      "Book 2\n\("download_error_server_unreachable".localized)",
    ])
  }

  /// A link isn't a media server's: its answer isn't told as one
  func testALinkThatFailsKeepsItsOwnError() async throws {
    let refused = URLError(URLError.Code(rawValue: 403))
    sut.handleDownload(try XCTUnwrap(URL(string: "https://example.com/files/book.mp3")))
    await waitUntil("it starts") { self.client.downloadRequests.count == 1 }

    finish(try currentTask(), with: refused)

    XCTAssertEqual(failures, ["book.mp3\n\(refused.localizedDescription)"])
  }

  /// Another file with that name is waiting to be imported
  func testAFinishedDownloadThatCantBeSavedIsTold() async throws {
    let folderName = "SingleFileDownload-\(UUID().uuidString)"
    let folder = DataManager.getDocumentsFolderURL().appendingPathComponent(folderName)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("the first one".utf8).write(to: folder.appendingPathComponent("1.mp3"))
    let downloaded = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("audio".utf8).write(to: downloaded)
    defer { try? FileManager.default.removeItem(at: downloaded) }
    sut.handleDownload([file("1.mp3")], folderName: folderName)
    await waitUntil("it starts") { self.client.downloadRequests.count == 1 }

    sut.progressDelegate.didFinishDownloadingTask?(try currentTask(), downloaded, nil)

    XCTAssertEqual(failures.count, 1)
    XCTAssertTrue(failures.first?.hasPrefix("Book 1.mp3\n") == true)
    XCTAssertFalse(sut.isDownloading)
  }

  /// `URLSession` deletes the file once its callback returns
  func testAFinishedDownloadIsMovedBeforeItsCallbackReturns() async throws {
    let folderName = "SingleFileDownload-\(UUID().uuidString)"
    let folder = DataManager.getDocumentsFolderURL().appendingPathComponent(folderName)
    defer { try? FileManager.default.removeItem(at: folder) }
    let downloaded = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("audio".utf8).write(to: downloaded)
    sut.handleDownload([file("1.mp3"), file("2.mp3")], folderName: folderName)
    await waitUntil("the first starts") { self.client.downloadRequests.count == 1 }

    XCTAssertTrue(client.downloadSessions.last?.delegateQueue === OperationQueue.main, "its callbacks run on the main actor")
    sut.progressDelegate.didFinishDownloadingTask?(try currentTask(), downloaded, nil)

    XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("1.mp3")), Data("audio".utf8))
    XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.path))
    await waitUntil("the second starts") { self.client.downloadRequests.count == 2 }
    XCTAssertTrue(failures.isEmpty)
  }

  // MARK: - Helpers

  private let unauthorized = URLError(URLError.Code(rawValue: 401))

  private var sent: [String?] {
    client.downloadRequests.map { $0.value(forHTTPHeaderField: "Authorization") }
  }

  private func file(_ name: String) -> SingleFileDownload {
    SingleFileDownload(name: "Book \(name)", request: URLRequest(url: URL(string: "https://abs.example.com/\(name)")!))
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
