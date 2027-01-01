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
  private var started = [URL]()
  private var disposeBag = Set<AnyCancellable>()

  override func setUp() async throws {
    try await super.setUp()
    client = NetworkClientMock(mockedResponse: "")
    sut = SingleFileDownloadService(networkClient: client)
    sut.eventsPublisher
      .sink { [weak self] event in
        if case .error(_, _, let error) = event {
          self?.errors.append(error)
        } else if case .starting(let url) = event {
          self?.started.append(url)
        }
      }
      .store(in: &disposeBag)
  }

  override func tearDown() async throws {
    disposeBag = []
    errors = []
    started = []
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
    await settle()
    XCTAssertEqual(client.downloadRequests.count, 1, "the session still lists the first")

    sut.progressDelegate.didFinishDownloadingTask?(try currentTask(), nil, nil)
    await waitUntil("the second starts") { self.client.downloadRequests.count == 2 }
    XCTAssertTrue(errors.isEmpty)
  }

  /// A force-quit, or too few resources: the library's downloads carry on too
  func testADownloadTheSystemStoppedCarriesOn() async throws {
    let folderName = "SingleFileDownload-\(UUID().uuidString)"
    let folder = DataManager.getDocumentsFolderURL().appendingPathComponent(folderName)
    defer { try? FileManager.default.removeItem(at: folder) }
    let downloaded = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("audio".utf8).write(to: downloaded)
    sut.handleDownload([request("1.mp3"), request("2.mp3")], folderName: folderName)
    await waitUntil("the first starts") { self.client.downloadRequests.count == 1 }
    let stopped = try currentTask()

    finish(stopped, with: stoppedBySystem(resumeData: Data("half".utf8)))
    await waitUntil("it carries on") { self.client.resumedDownloads.count == 1 }

    XCTAssertEqual(client.resumedDownloads.first?.resumeData, Data("half".utf8))
    XCTAssertEqual(client.resumedDownloads.first?.taskDescription, stopped.taskDescription)
    XCTAssertEqual(client.downloadRequests.count, 1, "the second one waits")
    XCTAssertTrue(errors.isEmpty)

    // Its answer comes as any other's: in its folder, and the queue goes on
    sut.progressDelegate.didFinishDownloadingTask?(stopped, downloaded, nil)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
    sut.progressDelegate.didFinishDownloadingTask?(stopped, nil, nil)
    await waitUntil("the second starts") { self.client.downloadRequests.count == 2 }
  }

  /// At the next launch after a force-quit, with nothing to resume from: the server can't, or it had just begun
  func testAStoppedDownloadOfAnEarlierLaunchStartsAgain() async throws {
    finish(earlierTask("1"), with: stoppedBySystem(resumeData: nil))
    await waitUntil("it starts again") { self.client.downloadRequests.count == 1 }

    XCTAssertEqual(client.downloadRequests.first?.url, request("1").url)
    XCTAssertEqual(started, [request("1").url], "it shows while it waits for its server, to be cancelled from")
    XCTAssertTrue(client.resumedDownloads.isEmpty)
    XCTAssertTrue(errors.isEmpty)
  }

  /// One whose server can't be reached never ends, and a force-quit doesn't drop it: new downloads mustn't wait for it
  func testAStoppedDownloadOfAnEarlierLaunchHoldsUpNoOther() async throws {
    finish(earlierTask("1"), with: stoppedBySystem(resumeData: Data("half".utf8)))
    await waitUntil("it carries on") { self.client.resumedDownloads.count == 1 }

    sut.handleDownload([request("2")])
    await waitUntil("the new one starts") { self.client.downloadRequests.count == 1 }

    XCTAssertEqual(client.downloadRequests.first?.url, request("2").url)
  }

  /// It goes on beside the queue, where a media server's folder can be downloading
  func testAnEarlierDownloadStaysOutOfTheFolderDownloadingNow() async throws {
    let folderName = "SingleFileDownload-\(UUID().uuidString)"
    let name = "\(UUID().uuidString).mp3"
    let documents = DataManager.getDocumentsFolderURL()
    defer {
      try? FileManager.default.removeItem(at: documents.appendingPathComponent(folderName))
      try? FileManager.default.removeItem(at: documents.appendingPathComponent(name))
    }
    let downloaded = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("audio".utf8).write(to: downloaded)
    sut.handleDownload([request("1.mp3")], folderName: folderName)
    await waitUntil("the folder's book starts") { self.client.downloadRequests.count == 1 }

    sut.progressDelegate.didFinishDownloadingTask?(earlierTask(name), downloaded, nil)

    XCTAssertTrue(FileManager.default.fileExists(atPath: documents.appendingPathComponent(name).path))
    XCTAssertTrue(sut.isDownloading, "the folder's book goes on")
  }

  func testAFileAskedForAgainDownloadsOnce() async throws {
    sut.handleDownload([request("1")])
    await waitUntil("it starts") { self.client.downloadRequests.count == 1 }

    sut.handleDownload([request("1"), request("2")])
    sut.handleDownload([request("2")])
    finish(try currentTask(), with: URLError(.badServerResponse))
    await waitUntil("the second starts") { self.client.downloadRequests.count == 2 }
    finish(try currentTask(), with: URLError(.badServerResponse))
    await waitUntil("the queue ends") { !self.sut.isDownloading }

    XCTAssertEqual(client.downloadRequests.map { $0.url?.lastPathComponent }, ["1", "2"])
  }

  /// A media server's folder is complete, with a book that's already downloading by itself
  func testAFolderGetsABookThatIsAlsoDownloadingByItself() async throws {
    sut.handleDownload([request("1")])
    await waitUntil("it starts") { self.client.downloadRequests.count == 1 }

    sut.handleDownload([request("1"), request("2")], folderName: "Series")

    XCTAssertEqual(sut.downloadQueue.map { $0.request.url?.lastPathComponent }, ["1", "2"])
  }

  func testCancellingStopsTheQueueWithNoError() async throws {
    sut.handleDownload([request("1"), request("2")])
    await waitUntil("the first starts") { self.client.downloadRequests.count == 1 }

    sut.cancelDownloads()
    finish(try currentTask(), with: URLError(.cancelled))
    await settle()

    XCTAssertFalse(sut.isDownloading)
    XCTAssertEqual(client.downloadRequests.count, 1, "the second never starts")
    XCTAssertTrue(errors.isEmpty)
  }

  /// A server that can't be reached takes a while to say so
  func testCancellingWhileCredentialsAreFetchedSendsNothing() async throws {
    let (credentials, arrive) = AsyncStream.makeStream(of: Void.self)
    var asked = false
    sut.handleDownload([request("1")]) { request, _ in
      asked = true
      for await _ in credentials { break }
      return request
    }
    await waitUntil("its credentials are asked for") { asked }

    sut.cancelDownloads()
    arrive.yield()
    await settle()

    XCTAssertTrue(client.downloadRequests.isEmpty)
    XCTAssertFalse(sut.isDownloading)
  }

  // MARK: - Helpers

  /// A task this launch didn't start, as the session hands it back
  private func earlierTask(_ name: String) -> URLSessionTask {
    let task = URLSession.shared.downloadTask(with: request(name))
    task.taskDescription = "SingleFileDownload-\(request(name).url!.absoluteString)"
    return task
  }

  private func stoppedBySystem(resumeData: Data?) -> URLError {
    var userInfo: [String: Any] = [
      NSURLErrorBackgroundTaskCancelledReasonKey: NSURLErrorCancelledReasonUserForceQuitApplication
    ]
    userInfo[NSURLSessionDownloadTaskResumeData] = resumeData
    return URLError(.cancelled, userInfo: userInfo)
  }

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
