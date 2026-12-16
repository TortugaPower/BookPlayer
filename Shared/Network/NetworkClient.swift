//
//  NetworkClient.swift
//  BookPlayer
//
//  Created by gianni.carlo on 23/4/22.
//  Copyright © 2022 BookPlayer LLC. All rights reserved.
//

import Foundation

public protocol NetworkClientProtocol {
  func request<T: Decodable>(
    url: URL,
    method: HTTPMethod,
    parameters: [String: Any]?,
    useKeychain: Bool
  ) async throws -> T

  func request<T: Decodable>(
    path: String,
    method: HTTPMethod,
    parameters: [String: Any]?
  ) async throws -> T

  /// `timeout`: how long the request may wait for data before it fails, nil for URLSession's default (60 s)
  func request<T: Decodable>(
    path: String,
    method: HTTPMethod,
    parameters: [String: Any]?,
    timeout: TimeInterval?
  ) async throws -> T

  func upload(
    _ data: Data,
    remoteURL: URL
  ) async throws

  func uploadTask(
    _ fileURL: URL,
    remoteURL: URL,
    taskDescription: String?,
    session: URLSession
  ) async -> URLSessionTask

  /// Managed download by an existing URLSession
  func download(
    url: URL,
    taskDescription: String?,
    session: URLSession
  ) async -> URLSessionTask

  /// Managed download using a fully-built URLRequest (e.g. to carry custom HTTP headers
  /// for integrations behind Cloudflare Access / Authelia / reverse-proxy auth).
  func download(
    request: URLRequest,
    taskDescription: String?,
    session: URLSession
  ) async -> URLSessionTask

  /// Carries a stopped download on from where it stopped
  func download(
    resumeData: Data,
    taskDescription: String?,
    session: URLSession
  ) -> URLSessionTask
}

extension NetworkClientProtocol {
  /// A client that doesn't apply timeouts (the test fakes) sends the plain request
  public func request<T: Decodable>(
    path: String,
    method: HTTPMethod,
    parameters: [String: Any]?,
    timeout: TimeInterval?
  ) async throws -> T {
    try await request(path: path, method: method, parameters: parameters)
  }
}

public class NetworkClient: NetworkClientProtocol, BPLogger {
  /// Http or Https
  let scheme: String = Bundle.main.configurationValue(for: .apiScheme)
  /// Domain
  let host: String = Bundle.main.configurationValue(for: .apiDomain)
  /// Port
  let port: String = Bundle.main.configurationValue(for: .apiPort)
  /// Keychain service for the access token
  let keychain: KeychainServiceProtocol
  /// response decoder
  private let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }()

  public init(keychain: KeychainServiceProtocol = KeychainService()) {
    self.keychain = keychain
  }

  public func request<T: Decodable>(
    url: URL,
    method: HTTPMethod,
    parameters: [String: Any]?,
    useKeychain: Bool
  ) async throws -> T {
    let request = try buildURLRequest(
      url: url,
      method: method,
      parameters: parameters,
      useKeychain: useKeychain
    )

    return try await executeRequest(request, method: method, parameters: parameters)
  }

  public func request<T: Decodable>(
    path: String,
    method: HTTPMethod,
    parameters: [String: Any]?
  ) async throws -> T {
    try await request(path: path, method: method, parameters: parameters, timeout: nil)
  }

  public func request<T: Decodable>(
    path: String,
    method: HTTPMethod,
    parameters: [String: Any]?,
    timeout: TimeInterval?
  ) async throws -> T {
    let request = try buildURLRequest(path: path, method: method, parameters: parameters, timeout: timeout)

    return try await executeRequest(request, method: method, parameters: parameters)
  }

  public func download(
    url: URL,
    taskDescription: String?,
    session: URLSession
  ) async -> URLSessionTask {
    await download(
      request: URLRequest(url: url),
      taskDescription: taskDescription,
      session: session
    )
  }

  public func download(
    request: URLRequest,
    taskDescription: String?,
    session: URLSession
  ) async -> URLSessionTask {
    let allTasks = await session.allTasks

    /// Avoid creating a new task if one exists already to avoid double downloads
    if let existingTask = allTasks.first(where: { task in
      task.taskDescription == taskDescription
    }) {
      Self.logger.trace("Existing request for: \(request.url?.path ?? "")")
      return existingTask
    } else {
      Self.logger.trace("[Request] Download \(request.url?.path ?? "")")

      let task = session.downloadTask(with: request)
      task.taskDescription = taskDescription
      task.resume()

      return task
    }
  }

  public func download(
    resumeData: Data,
    taskDescription: String?,
    session: URLSession
  ) -> URLSessionTask {
    Self.logger.trace("[Request] Resume download: \(taskDescription ?? "")")

    let task = session.downloadTask(withResumeData: resumeData)
    task.taskDescription = taskDescription
    task.resume()

    return task
  }

  public func upload(
    _ data: Data,
    remoteURL: URL
  ) async throws {
    var request = URLRequest(url: remoteURL)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.httpMethod = HTTPMethod.put.rawValue
    
    // .path only: presigned URLs carry AWS credentials in the query string.
    Self.logger.trace("[Request] PUT \(remoteURL.path)")
    
    let (responseData, response) = try await URLSession.shared.upload(for: request, from: data)
    
    // Cast the response to HTTPURLResponse to check the status code
    if let httpResponse = response as? HTTPURLResponse {
      if !(200...299).contains(httpResponse.statusCode) {
        let errorMessage = String(data: responseData, encoding: .utf8) ?? "No error body"
        // Typed like the rest of the client, so upload failures surface consistently
        throw BookPlayerError.networkError("Upload failed (HTTP \(httpResponse.statusCode)): \(errorMessage)")
      }
    }
  }

  public func uploadTask(
    _ fileURL: URL,
    remoteURL: URL,
    taskDescription: String?,
    session: URLSession
  ) async -> URLSessionTask {
    var request = URLRequest(url: remoteURL)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.httpMethod = HTTPMethod.put.rawValue

    let allTasks = await session.allTasks
    
    /// Avoid creating a new task if one exists already to avoid double uploads
    if let existingTask = allTasks.first(where: { task in
      task.taskDescription == taskDescription
    }) {
      Self.logger.trace("Existing request for: \(remoteURL.path)")
      return existingTask
    } else {
      Self.logger.trace("[Request] PUT \(remoteURL.path)")

      let task = session.uploadTask(with: request, fromFile: fileURL)
      task.taskDescription = taskDescription
      
      return task
    }
  }

  func executeRequest<T: Decodable>(
    _ request: URLRequest,
    method: HTTPMethod,
    parameters: [String: Any]?
  ) async throws -> T {

    Self.logger.trace("[Request] \(method.rawValue) \(request.url?.path)\nParameters: \(parameters?.description)")

    let (data, response) = try await URLSession.shared.data(for: request)

    guard let httpURLResponse = response as? HTTPURLResponse else {
      throw URLError(.badServerResponse)
    }

    Self.logger.trace("[Response] Status \(httpURLResponse.statusCode)\n\(String(data: data, encoding: .utf8))")

    switch httpURLResponse.statusCode {
    case 400...499:
      let error: ErrorResponse
      do {
        error = try self.decoder.decode(ErrorResponse.self, from: data)
      } catch where httpURLResponse.statusCode == 404 {
        // Express's own "Cannot GET …" page: no route here, not a coded answer from one
        throw BookPlayerError.routeNotFound
      }
      if let code = error.error {
        throw BookPlayerError.networkErrorWithCode(
          message: error.message,
          code: code,
          status: httpURLResponse.statusCode
        )
      } else {
        throw BookPlayerError.networkError(error.message)
      }
    case 500...599:
      if let error = try? self.decoder.decode(ErrorResponse.self, from: data) {
        throw BookPlayerError.networkError(error.message)
      } else {
        throw URLError(.badServerResponse)
      }
    default:
      guard !data.isEmpty else {
        guard
          let emptyResponseType = T.self as? EmptyResponse.Type,
          let emptyValue = emptyResponseType.emptyValue() as? T
        else {
          throw URLError(.cannotParseResponse)
        }

        return emptyValue
      }

      return try self.decoder.decode(T.self, from: data)
    }
  }

  func buildURLRequest(
    url: URL,
    method: HTTPMethod,
    parameters: [String: Any]?,
    useKeychain: Bool = true
  ) throws -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = method.rawValue
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
#if os(watchOS)
    request.setValue("watch.bookplayer.app", forHTTPHeaderField: "origin")
    request.setValue("2022-12-12", forHTTPHeaderField: "accept-version")
#endif

    if useKeychain,
       let accessToken: String = try? keychain.get(.token) {
      request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    }

    if let parameters = parameters {
      switch method {
      case .post, .put, .delete, .patch:
        request.httpBody = try JSONSerialization.data(withJSONObject: parameters)
      case .get:
        break
      }
    }

    return request
  }

  func buildURLRequest(
    path: String,
    method: HTTPMethod,
    parameters: [String: Any]?,
    timeout: TimeInterval? = nil
  ) throws -> URLRequest {
    var components = URLComponents()
    components.scheme = scheme
    components.host = host
    if let parsedPort = Int(port) {
      components.port = parsedPort
    }
    components.path = path

    if case .get = method,
       let parameters = parameters {
      // Optionals stored as `Any` interpolate as `Optional("…")`, which is what the
      // API had been receiving for every GET `uuid` (it silently failed the server's
      // UUID check and fell back to a path lookup). Unwrap them, and drop absent
      // values instead of sending the literal string "nil".
      components.queryItems = parameters.compactMap { key, value in
        guard let unwrapped = Self.unwrapOptional(value) else { return nil }
        return URLQueryItem(name: key, value: "\(unwrapped)")
      }
      // URLComponents leaves `+` as is, and the API (Express/qs) decodes a literal `+` in
      // a query value as a space: "A+B.mp3" arrived as "A B.mp3", and an S3 upload id
      // carrying `+` would be reported as not found
      components.percentEncodedQuery = components.percentEncodedQuery?
        .replacingOccurrences(of: "+", with: "%2B")
    }

    guard let url = components.url else {
      throw URLError(.badURL)
    }

    var request = try buildURLRequest(url: url, method: method, parameters: parameters)
    if let timeout {
      request.timeoutInterval = timeout
    }
    return request
  }

  /// `nil` for a nil optional, the wrapped value for a non-nil one, the value itself otherwise.
  private static func unwrapOptional(_ value: Any) -> Any? {
    if case Optional<Any>.none = value { return nil }
    if case Optional<Any>.some(let inner) = value { return inner }
    return value
  }
}

/// Default error message structure
struct ErrorResponse: Decodable {
  let message: String
  let error: String?
}
