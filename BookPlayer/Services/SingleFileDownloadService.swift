//
//  DownloadService.swift
//  BookPlayer
//
//  Created by Lysann Tranvouez on 2024-10-29.
//  Copyright © 2024 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Combine

final class SingleFileDownloadService: ObservableObject {
  public enum ErrorKind: Error {
    case general
    case network
  }
  public enum Events {
    case starting(url: URL)
    case progress(task: URLSessionTask, progress: Double)  // (0..1)
    case bytesWritten(task: URLSessionTask, bytesWritten: Int64)
    case finished(task: URLSessionTask)
    case error(ErrorKind, task: URLSessionTask, underlyingError: Error?)
  }

  public var eventsPublisher = PassthroughSubject<Events, Never>()

  private let networkClient: NetworkClientProtocol
  let progressDelegate = BPTaskDownloadDelegate()
  private var disposeBag = Set<AnyCancellable>()

  /// Puts the credentials on a queued request, when it starts: AudiobookShelf's tokens expire an hour
  /// after they're issued, and a queue of books can take longer than that. `afterRejection` asks for others
  /// for a request the server just answered 401 to (iOS can start or carry on a background download long
  /// after its token expired). Throws when there are none to send
  typealias PrepareRequest = @MainActor @Sendable (
    _ request: URLRequest,
    _ afterRejection: Bool
  ) async throws -> URLRequest

  struct QueuedDownload {
    let request: URLRequest
    let folderName: String?
    let prepare: PrepareRequest?
  }

  private struct CurrentDownload {
    let id = UUID()
    let item: QueuedDownload
    /// As it was sent
    var request: URLRequest
    var isRetry = false

    /// What its task is recognised by: the server can answer before `NetworkClient.download` returns the task
    var taskDescription: String { "SingleFileDownload-\(item.request.url?.absoluteString ?? "")" }
  }

  public var isDownloading: Bool { !downloadQueue.isEmpty || current != nil }
  private(set) var downloadQueue: [QueuedDownload] = []

  /// The download under way, from before its request is even prepared, so the next one waits and an answer
  /// that comes at once finds it. Changed on the main actor, read on the session's delegate queue
  private var current: CurrentDownload? {
    get { currentLock.withLock { _current } }
    set { currentLock.withLock { _current = newValue } }
  }
  private var _current: CurrentDownload?
  private let currentLock = NSLock()
  private lazy var downloadSession: URLSession = {
    URLSession(
      configuration: URLSessionConfiguration.background(withIdentifier: "SingleFileDownloadService"),
      delegate: progressDelegate,
      delegateQueue: nil
    )
  }()

  public init(networkClient: NetworkClientProtocol) {
    self.networkClient = networkClient

    bindObservers()
  }

  private func sendEvent(_ event: Events) {
    eventsPublisher.send(event)
  }

  public func handleDownload(_ url: URL) {
    handleDownload(URLRequest(url: url))
  }

  public func handleDownload(_ urls: [URL]) {
    handleDownload(urls.map { URLRequest(url: $0) })
  }

  public func handleDownload(_ url: URL, folderName: String) {
    handleDownload(URLRequest(url: url), folderName: folderName)
  }

  public func handleDownload(_ urls: [URL], folderName: String) {
    handleDownload(urls.map { URLRequest(url: $0) }, folderName: folderName)
  }

  public func handleDownload(_ request: URLRequest) {
    handleDownload([request])
  }

  func handleDownload(_ requests: [URLRequest], prepare: PrepareRequest? = nil) {
    downloadQueue.append(contentsOf: requests.map { QueuedDownload(request: $0, folderName: nil, prepare: prepare) })
    processNextDownload()
  }

  public func handleDownload(_ request: URLRequest, folderName: String) {
    handleDownload([request], folderName: folderName)
  }

  public func handleDownload(_ requests: [URLRequest], folderName: String) {
    downloadQueue.append(contentsOf: requests.map { QueuedDownload(request: $0, folderName: folderName, prepare: nil) })
    processNextDownload()
  }

  private func processNextDownload() {
    Task { @MainActor in
      guard current == nil, !downloadQueue.isEmpty else { return }

      let downloadItem = downloadQueue.removeFirst()
      var download = CurrentDownload(item: downloadItem, request: downloadItem.request)
      current = download
      /// Every `handleDownload` overload wraps a known URL, so `request.url` is non-nil.
      /// A nil here would break dedupe (task description collides) — crash early instead.
      sendEvent(.starting(url: downloadItem.request.url!))

      // Without credentials to send, the server's own answer decides
      if let request = try? await downloadItem.prepare?(downloadItem.request, false) {
        download.request = request
      }
      await send(download)
    }
  }

  @MainActor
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
    Task { @MainActor in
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
    if let error {
      sendEvent(.error(.network, task: task, underlyingError: error))
    } else if let fileURL {
      handleSingleDownloadTaskFinished(task, fileURL: fileURL)
    }

    if let finished = current(for: task) {
      Task { @MainActor in
        // A failure is reported twice: the second must not end the download that started meanwhile
        guard self.current?.id == finished.id else { return }

        self.current = nil
        self.processNextDownload()
      }
    }
  }

  private func handleSingleDownloadTaskFinished(_ task: URLSessionTask, fileURL: URL) {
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

    do {
      try FileManager.default.moveItem(at: fileURL, to: destinationURL)
    } catch {
      sendEvent(.error(.general, task: task, underlyingError: error))
    }
  }
}
