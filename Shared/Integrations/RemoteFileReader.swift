//
//  RemoteFileReader.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation
import os

/// Reads a file on a media server by byte ranges, with headers asked for on every request: a stream
/// outlives its AudiobookShelf token, which lasts an hour.
///
/// It knows nothing about who plays the bytes, on purpose: `StreamAssetLoader` hands them to AVPlayer,
/// and another engine could read through it too. Keep AVFoundation out of this file.
final class RemoteFileReader: BPLogger, Sendable {
  enum Event: Equatable, Sendable {
    /// What the server says about the file, before its bytes. Again after each reconnection
    case description(Description)
    case data(Data)
  }

  struct Description: Equatable, Sendable {
    let mimeType: String?
    /// The whole file's, whatever range was asked for
    let length: Int64?
    /// Whether the server serves any part of it, or only all of it from the start
    let servesRanges: Bool
  }

  enum Failure: Error, Equatable {
    /// The session is over: only signing in again helps
    case sessionExpired
    /// An answer that asking again won't change: a file that's gone (AudiobookShelf's ids are inodes) or
    /// not this user's, or a server that can't start where it was asked to. Without a status, the server
    /// itself is no longer saved here
    case refused(status: Int?)
    /// No answer, or a server that can't give one now
    case unavailable
  }

  /// The headers for a request. `rejected` are the ones the server just answered 401 to, nil at first
  typealias Authorization = @Sendable (_ rejected: [String: String]?) async -> ExternalStreamHeaders

  let url: URL
  private let authorization: Authorization
  private let retryDelay: @Sendable (_ failures: Int) -> Duration

  /// What the reads share with whoever plays the file, on several threads at once
  private struct State {
    var keepsTrying = false
    var readsWaiting = 0
    /// Nil once closed: a task can't be made in an invalidated session
    var session: URLSession?
  }
  private let state: OSAllocatedUnfairLock<State>

  /// Whether a read waits out a dropped connection or a server that's restarting, for as long as it's
  /// wanted. Off until the file can play: until then a failure is for whoever opens it to act on (the
  /// cloud copy, an alert).
  var keepsTrying: Bool {
    get { state.withLock { $0.keepsTrying } }
    set { state.withLock { $0.keepsTrying = newValue } }
  }

  /// Whether a read is waiting out a server that doesn't answer
  var isWaitingForServer: Bool {
    state.withLock { $0.readsWaiting > 0 }
  }

  init(
    url: URL,
    configuration: URLSessionConfiguration = .ephemeral,
    retryDelay: @escaping @Sendable (Int) -> Duration = { .seconds(min(1 << min($0 - 1, 4), 10)) },
    authorization: @escaping Authorization
  ) {
    self.url = url
    self.retryDelay = retryDelay
    self.authorization = authorization
    // Audio is kept by whoever plays it, and AudiobookShelf's cookies belong to one account per host
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    self.state = OSAllocatedUnfairLock(initialState: State(session: URLSession(configuration: configuration)))
  }

  deinit {
    state.withLock { $0.session?.invalidateAndCancel() }
  }

  /// Ends every read, and any later one
  func close() {
    state.withLock {
      $0.session?.invalidateAndCancel()
      $0.session = nil
    }
  }

  /// The bytes from `offset` to `end` (not included), or to the end of the file, as they arrive.
  ///
  /// A connection that drops goes on from the last byte it got. Ends with a `Failure` when the server
  /// refuses, or, while `keepsTrying` is off, when it doesn't answer. Letting the sequence go stops the read.
  func read(from offset: Int64, to end: Int64? = nil) -> AsyncThrowingStream<Event, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          try await self.read(from: offset, to: end) { continuation.yield($0) }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  // MARK: - Reading

  /// A 401, with the headers it answered
  private struct Rejection: Error {
    let headers: [String: String]
  }

  private func read(from offset: Int64, to end: Int64?, onEvent: (Event) -> Void) async throws {
    var position = offset
    var length: Int64?
    var rejected: [String: String]?
    var failures = 0
    defer {
      if failures > 0 { state.withLock { $0.readsWaiting -= 1 } }
    }

    while true {
      do {
        let headers = try await headers(afterRejecting: rejected)
        for try await answer in answers(to: request(from: position, to: end, headers: headers)) {
          switch answer {
          case .response(let response):
            if response.statusCode == 401, rejected == nil {
              throw Rejection(headers: headers)
            }
            let description = try Self.description(of: response, from: position)
            rejected = nil
            length = description.length
            onEvent(.description(description))
          case .data(let data):
            // A server that ignores ranges sends the whole file
            let wanted = end.map { data.prefix(Int(clamping: $0 - position)) } ?? data
            position += Int64(wanted.count)
            if failures > 0 {
              failures = 0
              state.withLock { $0.readsWaiting -= 1 }
            }
            onEvent(.data(wanted))
            if position == end { return }
          }
        }
        try Task.checkCancellation()
        return
      } catch let rejection as Rejection {
        rejected = rejection.headers
      } catch let closed as CancellationError {
        throw closed
      } catch {
        try Task.checkCancellation()
        // Dropped right after the last byte: there's nothing left to ask for
        if let length, position >= length { return }

        let failure = error as? Failure ?? .unavailable
        guard failure == .unavailable, keepsTrying else { throw failure }

        failures += 1
        if failures == 1 {
          state.withLock { $0.readsWaiting += 1 }
          Self.logger.warning("A stream stopped at byte \(position), trying again: \(error.localizedDescription)")
        }
        try await Task.sleep(for: retryDelay(failures))
      }
    }
  }

  private func headers(afterRejecting rejected: [String: String]?) async throws -> [String: String] {
    switch await authorization(rejected) {
    case .headers(let headers):
      return headers
    case .sessionExpired:
      throw Failure.sessionExpired
    case .noConnection:
      throw Failure.refused(status: nil)
    case .unreachable:
      throw Failure.unavailable
    }
  }

  private func request(from position: Int64, to end: Int64?, headers: [String: String]) -> URLRequest {
    var request = URLRequest(url: url)
    // Without a byte in this long the connection is taken for dead, and another one goes on from there. The
    // default minute would be a minute of silence after a skip on a bad signal; a disk needs a few to wake up
    request.timeoutInterval = 20
    for (field, value) in headers {
      request.setValue(value, forHTTPHeaderField: field)
    }
    request.setValue("bytes=\(position)-\(end.map { String($0 - 1) } ?? "")", forHTTPHeaderField: "Range")
    // Compressed, the bytes wouldn't be the file's
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    return request
  }

  private static func description(of response: HTTPURLResponse, from position: Int64) throws -> Description {
    switch response.statusCode {
    case 206:
      // "bytes 0-1/1234"
      let length = response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) }
      return Description(mimeType: response.mimeType, length: length, servesRanges: true)
    case 200 where position == 0:
      let length = response.expectedContentLength
      return Description(mimeType: response.mimeType, length: length > 0 ? length : nil, servesRanges: false)
    case 401:
      throw Failure.sessionExpired
    case 408, 429, 500...599:
      throw Failure.unavailable
    default:
      throw Failure.refused(status: response.statusCode)
    }
  }

  // MARK: - Requests

  private enum Answer: Sendable {
    case response(HTTPURLResponse)
    case data(Data)
  }

  private func answers(to request: URLRequest) -> AsyncThrowingStream<Answer, Error> {
    AsyncThrowingStream { continuation in
      guard let task = state.withLock({ $0.session?.dataTask(with: request) }) else {
        continuation.finish(throwing: CancellationError())
        return
      }
      task.delegate = TaskDelegate(continuation: continuation)
      continuation.onTermination = { _ in task.cancel() }
      task.resume()
    }
  }

  private final class TaskDelegate: NSObject, URLSessionDataDelegate {
    private let continuation: AsyncThrowingStream<Answer, Error>.Continuation

    init(continuation: AsyncThrowingStream<Answer, Error>.Continuation) {
      self.continuation = continuation
    }

    func urlSession(
      _ session: URLSession,
      dataTask: URLSessionDataTask,
      didReceive response: URLResponse
    ) async -> URLSession.ResponseDisposition {
      guard let response = response as? HTTPURLResponse else { return .cancel }

      continuation.yield(.response(response))
      return .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      continuation.yield(.data(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
      continuation.finish(throwing: error)
    }
  }
}
