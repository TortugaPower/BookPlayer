//
//  DownloadService.swift
//  BookPlayer
//
//  Created by Lysann Tranvouez on 2024-10-29.
//  Copyright © 2024 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Combine

/// A file to download, and what to call it if that fails: its address only has the server's id for the book
struct SingleFileDownload {
  let name: String
  let request: URLRequest
  var isFromMediaServer = true
}

/// The downloads of a queue that failed, for one alert
struct DownloadFailures {
  private var namesByReason = [(reason: String, names: [String])]()

  var isEmpty: Bool { namesByReason.isEmpty }

  /// Each reason once, under the names of the files it's about
  var message: String {
    namesByReason
      .map { ($0.names + [$0.reason]).joined(separator: "\n") }
      .joined(separator: "\n\n")
  }

  mutating func add(_ name: String, _ error: Error) {
    let reason = error.localizedDescription
    if let index = namesByReason.firstIndex(where: { $0.reason == reason }) {
      namesByReason[index].names.append(name)
    } else {
      namesByReason.append((reason, [name]))
    }
  }
}

@MainActor
final class SingleFileDownloadService: ObservableObject {
  public enum Events {
    case starting(url: URL)
    case progress(task: URLSessionTask, progress: Double)  // (0..1)
    case bytesWritten(task: URLSessionTask, bytesWritten: Int64)
    case finished(task: URLSessionTask)
  }

  /// How the queue is doing. The list only reads the latest one of each second
  public var eventsPublisher = PassthroughSubject<Events, Never>()
  /// What failed, once the queue has ended. Apart from the events: the next download starts right after a failure,
  /// and would take its place there
  let failuresPublisher = PassthroughSubject<DownloadFailures, Never>()
  private var failures = DownloadFailures()

  private let networkClient: NetworkClientProtocol
  let progressDelegate = BPTaskDownloadDelegate()
  private var disposeBag = Set<AnyCancellable>()

  /// Puts the credentials on a queued request, when it starts: AudiobookShelf's tokens expire an hour
  /// after they're issued, and a queue of books can take longer than that. `afterRejection` asks for others
  /// for a request the server just answered 401 to (iOS can start or carry on a background download long
  /// after its token expired). Throws when there are none to send
  typealias PrepareRequest = @MainActor (_ request: URLRequest, _ afterRejection: Bool) async throws -> URLRequest

  struct QueuedDownload {
    let file: SingleFileDownload
    let folderName: String?
    let prepare: PrepareRequest?
  }

  private struct CurrentDownload {
    let item: QueuedDownload
    /// As it was sent
    var request: URLRequest
    var isRetry = false

    /// What its task is recognised by: the server can answer before `NetworkClient.download` returns the task
    var taskDescription: String { "SingleFileDownload-\(item.file.request.url?.absoluteString ?? "")" }
  }

  public var isDownloading: Bool { !downloadQueue.isEmpty || current != nil }
  private(set) var downloadQueue: [QueuedDownload] = []

  /// The download under way, from before its request is even prepared, so the next one waits and an answer
  /// that comes at once finds it
  private var current: CurrentDownload?
  private lazy var downloadSession: URLSession = {
    URLSession(
      configuration: URLSessionConfiguration.background(withIdentifier: "SingleFileDownloadService"),
      delegate: progressDelegate,
      // Where this class runs. Hopping there from another queue would be too late for a finished download: its
      // file is gone once the callback returns
      delegateQueue: .main
    )
  }()

  public init(networkClient: NetworkClientProtocol) {
    self.networkClient = networkClient

    bindObservers()
  }

  private func sendEvent(_ event: Events) {
    eventsPublisher.send(event)
  }

  /// A link, from "Download from URL" or another app
  func handleDownload(_ url: URL) {
    handleDownload([
      SingleFileDownload(name: url.lastPathComponent, request: URLRequest(url: url), isFromMediaServer: false)
    ])
  }

  func handleDownload(_ downloads: [SingleFileDownload], folderName: String? = nil, prepare: PrepareRequest? = nil) {
    downloadQueue.append(contentsOf: downloads.map { QueuedDownload(file: $0, folderName: folderName, prepare: prepare) })
    processNextDownload()
  }

  private func processNextDownload() {
    Task {
      guard current == nil, !downloadQueue.isEmpty else { return }

      let downloadItem = downloadQueue.removeFirst()
      var download = CurrentDownload(item: downloadItem, request: downloadItem.file.request)
      current = download
      /// Every `handleDownload` overload wraps a known URL, so `request.url` is non-nil.
      /// A nil here would break dedupe (task description collides) — crash early instead.
      sendEvent(.starting(url: downloadItem.file.request.url!))

      // Without credentials to send, the server's own answer decides
      if let request = try? await downloadItem.prepare?(downloadItem.file.request, false) {
        download.request = request
      }
      await send(download)
    }
  }

  private func send(_ download: CurrentDownload) async {
    current = download
    _ = await networkClient.download(
      request: download.request,
      taskDescription: download.taskDescription,
      session: downloadSession
    )
  }

  /// Sends a download the server answered 401 to once more, with other credentials, or reports it failed
  private func retry(_ rejected: CurrentDownload, task: URLSessionTask, prepare: @escaping PrepareRequest) {
    Task {
      do {
        var download = rejected
        download.request = try await prepare(rejected.request, true)
        download.isRetry = true
        await send(download)
      } catch {
        finishDownload(task, fileURL: nil, error: error)
      }
    }
  }

  private func bindObservers() {
    progressDelegate.downloadProgressUpdated = { [weak self] task, progress in
      self?.sendEvent(.progress(task: task, progress: progress))
    }

    progressDelegate.downloadBytesWrittenUpdated = { [weak self] task, bytesWritten in
      self?.sendEvent(.bytesWritten(task: task, bytesWritten: bytesWritten))
    }

    progressDelegate.didFinishDownloadingTask = { [weak self] task, fileURL, error in
      guard let self, fileURL != nil || error != nil else { return }

      if let current = self.current(for: task),
        !current.isRetry,
        let prepare = current.item.prepare,
        (error as? URLError)?.code.rawValue == 401
      {
        // Reported twice: with the body of the 401, then as the task ends. Retried at the second: until
        // then the session still lists the task, and `NetworkClient.download` would hand it back
        if fileURL == nil {
          self.retry(current, task: task, prepare: prepare)
        }
        return
      }

      self.finishDownload(task, fileURL: fileURL, error: error)
    }
  }

  private func current(for task: URLSessionTask) -> CurrentDownload? {
    current.flatMap { $0.taskDescription == task.taskDescription ? $0 : nil }
  }

  private func finishDownload(_ task: URLSessionTask, fileURL: URL?, error: Error?) {
    sendEvent(.finished(task: task))

    var failure = error
    if error == nil, let fileURL {
      do {
        try save(fileURL, of: task)
      } catch {
        failure = error
      }
    }

    // A failure is reported twice: the second isn't told again, and must not end the download that started meanwhile
    guard let file = current(for: task)?.item.file else { return }

    if let failure {
      let reason = file.isFromMediaServer ? MediaServerDownloadError(download: failure) : nil
      failures.add(file.name, reason ?? failure)
    }
    current = nil

    if !isDownloading, !failures.isEmpty {
      failuresPublisher.send(failures)
      failures = DownloadFailures()
    }
    processNextDownload()
  }

  /// Moves a finished download into Documents, where it's offered for import
  private func save(_ fileURL: URL, of task: URLSessionTask) throws {
    let filename =
      task.response?.suggestedFilename
      ?? task.originalRequest?.url?.lastPathComponent
      ?? fileURL.lastPathComponent

    var destinationURL: URL
    if let folderName = current?.item.folderName {
      let folderURL = DataManager.getDocumentsFolderURL().appendingPathComponent(folderName)
      destinationURL = folderURL.appendingPathComponent(filename)

      do {
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true, attributes: nil)
      } catch {
        destinationURL = DataManager.getDocumentsFolderURL().appendingPathComponent(filename)
      }
    } else {
      destinationURL = DataManager.getDocumentsFolderURL().appendingPathComponent(filename)
    }

    try FileManager.default.moveItem(at: fileURL, to: destinationURL)
  }
}
