//
//  NetworkClientMock.swift
//  BookPlayerTests
//
//  Created by gianni.carlo on 23/4/22.
//  Copyright © 2022 BookPlayer LLC. All rights reserved.
//

import Foundation
import BookPlayerKit

/// `@unchecked`: each test makes its own, and reads what it recorded once the calls are over
class NetworkClientMock: NetworkClientProtocol, @unchecked Sendable {
  func upload(_ data: Data, remoteURL: URL) async throws { }

  func uploadTask(
    _ fileURL: URL,
    remoteURL: URL,
    taskDescription: String?,
    session: URLSession
  ) async -> URLSessionTask {
    return session.uploadTask(with: URLRequest(url: URL(string: "https://google.com")!), from: Data())
  }

  typealias RawResponse = Decodable
  let mockedResponse: RawResponse

  init(mockedResponse: RawResponse) {
    self.mockedResponse = mockedResponse
  }

  func request<T: RawResponse>(
    url: URL,
    method: HTTPMethod,
    parameters: [String: Any]?,
    useKeychain: Bool
  ) async throws -> T {
    // swiftlint:disable:next force_cast
    return self.mockedResponse as! T
  }

  /// What each request sent through a `NetworkProvider` asked for, in order
  private(set) var requests = [(path: String, method: HTTPMethod, parameters: [String: Any]?, timeout: TimeInterval?)]()

  func request<T: RawResponse>(
    path: String,
    method: HTTPMethod,
    parameters: [String: Any]?
  ) async throws -> T {
    // swiftlint:disable:next force_cast
    return self.mockedResponse as! T
  }

  /// Records the request, then answers as `request(path:method:parameters:)` does, which subclasses override
  func request<T: RawResponse>(
    path: String,
    method: HTTPMethod,
    parameters: [String: Any]?,
    timeout: TimeInterval?
  ) async throws -> T {
    requests.append((path, method, parameters, timeout))
    return try await request(path: path, method: method, parameters: parameters)
  }

  func upload(
    _ fileURL: URL,
    remoteURL: URL,
    identifier: String,
    method: HTTPMethod
  ) async throws -> (Data, URLResponse) {
    return (Data(), URLResponse())
  }

  func download(url: URL, delegate: BPTaskDownloadDelegate) {}

  func download(url: URL, taskDescription: String?, session: URLSession) async -> URLSessionTask {
    return URLSession.shared.downloadTask(with: URLRequest(url: URL(string: "https://google.com")!))
  }

  /// The request of each download started from one, in order
  var downloadRequests = [URLRequest]()
  private(set) var downloadTasks = [URLSessionTask]()
  private(set) var downloadSessions = [URLSession]()
  /// Runs before the task is returned, as an answer that comes at once does
  var onDownload: (@MainActor (URLSessionTask) -> Void)?

  func download(request: URLRequest, taskDescription: String?, session: URLSession) async -> URLSessionTask {
    downloadRequests.append(request)
    let task = URLSession.shared.downloadTask(with: request)
    task.taskDescription = taskDescription
    downloadTasks.append(task)
    downloadSessions.append(session)
    await onDownload?(task)
    return task
  }

  /// The resume data each resumed download was given, in order
  var resumedDownloads = [(resumeData: Data, taskDescription: String?)]()

  func download(resumeData: Data, taskDescription: String?, session: URLSession) -> URLSessionTask {
    resumedDownloads.append((resumeData, taskDescription))
    let task = URLSession.shared.downloadTask(with: URL(string: "https://example.com/resumed")!)
    task.taskDescription = taskDescription
    return task
  }
}
