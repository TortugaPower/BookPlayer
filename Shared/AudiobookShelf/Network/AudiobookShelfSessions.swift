//
//  AudiobookShelfSessions.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation

/// An AudiobookShelf sign-in made with its JWT auth (2.26.0 and later; the only auth from 3.0.0).
///
/// Its access token lasts an hour by default, and the refresh token, 30 days, is single use:
/// every refresh hands back a new pair. A server older than 2.26.0 answers a sign-in with its
/// legacy `user.token` only, which never expires, and gets no session.
public struct AudiobookShelfSession: Codable, Equatable, Sendable {
  /// Where `/auth/refresh` is, and with `userID`, which session a request's token belongs to
  public let serverURL: URL
  public let userID: String
  public var accessToken: String
  public var refreshToken: String

  public init(serverURL: URL, userID: String, accessToken: String, refreshToken: String) {
    self.serverURL = serverURL
    self.userID = userID
    self.accessToken = accessToken
    self.refreshToken = refreshToken
  }
}

/// What an AudiobookShelf sign-in answers (`POST /login`, the OIDC callback): `user.accessToken`
/// and, asked for with `x-return-tokens: true` (the OIDC callback of a mobile client always
/// returns it), `user.refreshToken`. A server older than 2.26.0 only has the legacy `user.token`,
/// which 3.0.0 removed.
///
/// The legacy token wins when there is one (2.26.0 to 2.x): it never expires, so a stream
/// created with it plays as long as the book does, while an access token lasts an hour. The
/// refresh token is kept with it: once the server is on 3.0.0 the legacy token is refused, and
/// its 401 refreshes to an access token without signing in again.
struct AudiobookShelfSignInTokens: Equatable {
  let accessToken: String
  let refreshToken: String?

  init?(user: [String: Any]) {
    guard
      let accessToken = (user["token"] as? String).flatMap({ $0.isEmpty ? nil : $0 })
        ?? (user["accessToken"] as? String).flatMap({ $0.isEmpty ? nil : $0 })
    else { return nil }

    self.accessToken = accessToken
    self.refreshToken = (user["refreshToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
  }
}

/// The claims of an AudiobookShelf token this app reads, without checking its signature (the
/// server does): when it expires, and whose it is. A legacy token has no expiry.
struct AudiobookShelfTokenClaims: Equatable {
  let userID: String?
  let expiresAt: Date?

  init?(token: String) {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }

    var payload = parts[1]
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
    guard
      let data = Data(base64Encoded: payload),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }

    self.userID = json["userId"] as? String
    self.expiresAt = (json["exp"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
  }
}

/// Keeps the AudiobookShelf sessions, one per saved connection (by its id), and hands out access
/// tokens that are still good, refreshing them first when they're about to expire.
///
/// One instance for the whole process (`shared`): the app's connection service, the per-call
/// instances BookPlayerKit builds (progress pushes, chapter lookups), playback and downloads all
/// come through here, so a refresh runs once per session at a time and every caller sees the
/// token it produced. A refresh token sent twice only works within ABS's short grace period.
///
/// Stored apart from the connections (`KeychainKeys.audiobookshelfSessions`): every
/// `IntegrationConnectionStore` saves its whole list, so a token rotated into a connection record
/// would be written back over by any other instance holding an older copy.
public actor AudiobookShelfSessions: BPLogger {
  public static let shared = AudiobookShelfSessions()

  /// A token with less than this left is refreshed before it's used: long enough for a stream to
  /// start and a lookup to finish on it
  static let refreshMargin: TimeInterval = 5 * 60

  private let keychain: KeychainServiceProtocol
  private let http: IntegrationHTTPClient
  private let now: @Sendable () -> Date
  /// Nil until read. A Keychain that can't be read (before the first unlock) isn't cached, so
  /// nothing is saved over the sessions it holds
  private var cache: [String: AudiobookShelfSession]?
  private var refreshes: [String: Task<AudiobookShelfSession?, Never>] = [:]

  public init(
    keychain: KeychainServiceProtocol = KeychainService(),
    http: IntegrationHTTPClient = IntegrationURLSessionClient(),
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.keychain = keychain
    self.http = http
    self.now = now
  }

  // MARK: - Sessions

  public func session(for connectionID: String) -> AudiobookShelfSession? {
    sessions()?[connectionID]
  }

  /// Keeps `session` for a connection, or forgets it (a server older than 2.26.0)
  public func set(_ session: AudiobookShelfSession?, for connectionID: String) {
    guard var all = sessions() else { return }

    all[connectionID] = session
    persist(all)
  }

  /// Forgets a connection's session, returning it so its refresh token can be revoked
  @discardableResult
  public func remove(connectionID: String) -> AudiobookShelfSession? {
    guard var all = sessions(), let removed = all.removeValue(forKey: connectionID) else { return nil }

    persist(all)
    return removed
  }

  // MARK: - Tokens

  /// The token to send for `connection`: its session's, refreshed first when it's about to
  /// expire, or the connection's own one without a session
  public func accessToken(for connection: AudiobookShelfConnectionData) async -> String {
    guard let session = session(for: connection.id) else { return connection.apiToken }

    guard isAboutToExpire(session.accessToken) else { return session.accessToken }

    let refreshed = await refresh(connectionID: connection.id, customHeaders: connection.customHeaders)
    return refreshed?.accessToken ?? session.accessToken
  }

  /// After the server rejected `rejectedToken` (a 401): a new token, or nil when there's no
  /// session to refresh or the server ended it. Another caller's refresh since counts
  public func tokenAfterRejecting(_ rejectedToken: String, for connection: AudiobookShelfConnectionData) async -> String? {
    guard let session = session(for: connection.id) else { return nil }

    guard session.accessToken == rejectedToken else { return session.accessToken }

    return await refresh(connectionID: connection.id, customHeaders: connection.customHeaders)?.accessToken
  }

  /// `headers` with a current token, for a request built ahead of time (a playback chapter, a
  /// download): its `Authorization` is replaced when the token it carries belongs to a session on
  /// `serverURL` that has a newer one, or is about to expire. Returned as they are otherwise.
  ///
  /// - Parameter timeout: how long to wait for a refresh, nil for as long as it takes. Past it,
  ///   the token in hand is used and the refresh carries on for the next caller: playback gives an
  ///   unreachable server 5 s in all before it plays the cloud copy.
  public func currentHeaders(
    _ headers: [String: String],
    on serverURL: URL,
    timeout: TimeInterval? = nil
  ) async -> [String: String] {
    guard let match = sessionMatching(headers, on: serverURL) else { return headers }

    var current = match.session.accessToken
    if isAboutToExpire(current),
       let refreshed = await refreshedSession(for: match, headers: headers, timeout: timeout) {
      current = refreshed.accessToken
    }

    var updated = headers
    updated[match.authorizationKey] = "Bearer \(current)"
    return updated
  }

  /// `headers` with another token after the server refused the one they carry (a 401 on a request
  /// built ahead of time): the session's newer one, or a refreshed one, as `tokenAfterRejecting`
  /// does for the service's own requests. Nil without a session, when the server ended it, or past
  /// `timeout` (the refresh carries on for the next caller)
  public func headersAfterRejecting(
    _ headers: [String: String],
    on serverURL: URL,
    timeout: TimeInterval
  ) async -> [String: String]? {
    guard let match = sessionMatching(headers, on: serverURL) else { return nil }

    var token = match.session.accessToken
    if token == match.token {
      guard let refreshed = await refreshedSession(for: match, headers: headers, timeout: timeout) else { return nil }
      token = refreshed.accessToken
    }

    var updated = headers
    updated[match.authorizationKey] = "Bearer \(token)"
    return updated
  }

  /// The session `headers`' bearer token belongs to on `serverURL`, by the user it names
  private func sessionMatching(
    _ headers: [String: String],
    on serverURL: URL
  ) -> (authorizationKey: String, token: String, connectionID: String, session: AudiobookShelfSession)? {
    guard
      let authorization = headers.first(where: { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame }),
      authorization.value.hasPrefix("Bearer ")
    else { return nil }

    let token = String(authorization.value.dropFirst("Bearer ".count))
    guard
      let userID = AudiobookShelfTokenClaims(token: token)?.userID,
      let (connectionID, session) = sessions()?.first(where: {
        $0.value.userID == userID && $0.value.serverURL.canonicalDedupKey == serverURL.canonicalDedupKey
      })
    else { return nil }

    return (authorization.key, token, connectionID, session)
  }

  /// Refreshes `match`'s session with `headers`' other headers (a proxy's), waiting at most `timeout`
  private func refreshedSession(
    for match: (authorizationKey: String, token: String, connectionID: String, session: AudiobookShelfSession),
    headers: [String: String],
    timeout: TimeInterval?
  ) async -> AudiobookShelfSession? {
    var customHeaders = headers
    customHeaders.removeValue(forKey: match.authorizationKey)
    guard let task = refreshTask(connectionID: match.connectionID, customHeaders: customHeaders) else { return nil }

    if let timeout {
      return await Self.value(of: task, within: timeout) ?? nil
    }
    return await task.value
  }

  // MARK: - Refreshing

  private func isAboutToExpire(_ token: String) -> Bool {
    guard let expiresAt = AudiobookShelfTokenClaims(token: token)?.expiresAt else { return false }

    return expiresAt.timeIntervalSince(now()) < Self.refreshMargin
  }

  private func refresh(connectionID: String, customHeaders: [String: String]) async -> AudiobookShelfSession? {
    await refreshTask(connectionID: connectionID, customHeaders: customHeaders)?.value
  }

  /// One refresh per session at a time: a caller arriving while one runs gets its task. The task
  /// clears itself when it ends, so a caller that stopped waiting doesn't end it for the others
  private func refreshTask(
    connectionID: String,
    customHeaders: [String: String]
  ) -> Task<AudiobookShelfSession?, Never>? {
    if let running = refreshes[connectionID] {
      return running
    }
    guard let session = session(for: connectionID) else { return nil }

    // Runs on this actor, so it can't end before it's recorded
    let task = Task {
      let result = await self.performRefresh(of: session, connectionID: connectionID, customHeaders: customHeaders)
      self.refreshes[connectionID] = nil
      return result
    }
    refreshes[connectionID] = task
    return task
  }

  /// The task's value, or nil when it takes longer than `timeout`. The task keeps running
  static func value<T: Sendable>(of task: Task<T, Never>, within timeout: TimeInterval) async -> T? {
    let once = ResumeOnce<T?>()
    return await withCheckedContinuation { continuation in
      once.set(continuation)
      let timer = Task {
        try? await Task.sleep(for: .seconds(timeout))
        once.resume(returning: nil)
      }
      Task {
        let value = await task.value
        // Resumed before the timer is cancelled: a cancelled sleep ends the timer at once, and
        // it would race to resume with nil
        once.resume(returning: value)
        timer.cancel()
      }
    }
  }

  /// `POST /auth/refresh` with the refresh token in `x-refresh-token`, which also gets the new
  /// one back in the body. A 401 ends the session (expired, revoked, or the user is gone); any
  /// other failure keeps it, to try again on the next request
  private func performRefresh(
    of session: AudiobookShelfSession,
    connectionID: String,
    customHeaders: [String: String]
  ) async -> AudiobookShelfSession? {
    var request = URLRequest(url: session.serverURL.appendingPathComponent("auth").appendingPathComponent("refresh"))
    request.httpMethod = "POST"
    request.timeoutInterval = 15
    for (field, value) in customHeaders {
      request.setValue(value, forHTTPHeaderField: field)
    }
    request.setValue(session.refreshToken, forHTTPHeaderField: "x-refresh-token")

    let data: Data
    let response: HTTPURLResponse
    do {
      (data, response) = try await http.data(for: request)
    } catch {
      Self.logger.warning("Couldn't refresh an AudiobookShelf session: \(error.localizedDescription)")
      return nil
    }

    // Removed or signed in again meanwhile: what this refresh brings back isn't the session now
    guard self.session(for: connectionID)?.refreshToken == session.refreshToken else {
      return self.session(for: connectionID)
    }

    switch response.statusCode {
    case 200...299:
      guard
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let user = json["user"] as? [String: Any],
        let tokens = AudiobookShelfSignInTokens(user: user)
      else {
        Self.logger.warning("An AudiobookShelf refresh answered without tokens")
        return nil
      }

      var refreshed = session
      refreshed.accessToken = tokens.accessToken
      refreshed.refreshToken = tokens.refreshToken ?? session.refreshToken
      set(refreshed, for: connectionID)
      return refreshed
    case 401:
      Self.logger.info("An AudiobookShelf session ended: the user has to sign in again")
      remove(connectionID: connectionID)
      return nil
    default:
      Self.logger.warning("An AudiobookShelf refresh answered \(response.statusCode)")
      return nil
    }
  }

  // MARK: - Storage

  private func sessions() -> [String: AudiobookShelfSession]? {
    if let cache { return cache }

    do {
      let stored: [String: AudiobookShelfSession]? = try keychain.get(.audiobookshelfSessions)
      cache = stored ?? [:]
    } catch is DecodingError {
      // Unreadable data, not a locked Keychain: start over rather than never saving again
      cache = [:]
    } catch {
      Self.logger.warning("Couldn't read the AudiobookShelf sessions: \(error.localizedDescription)")
      return nil
    }
    return cache
  }

  private func persist(_ all: [String: AudiobookShelfSession]) {
    cache = all
    do {
      if all.isEmpty {
        try keychain.remove(.audiobookshelfSessions)
      } else {
        try keychain.set(all, key: .audiobookshelfSessions)
      }
    } catch {
      Self.logger.error("Couldn't save the AudiobookShelf sessions: \(error.localizedDescription)")
    }
  }
}

/// Resumes a continuation with whichever answer comes first
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<T, Never>?

  func set(_ continuation: CheckedContinuation<T, Never>) {
    lock.withLock { self.continuation = continuation }
  }

  func resume(returning value: T) {
    let continuation = lock.withLock {
      let continuation = self.continuation
      self.continuation = nil
      return continuation
    }
    continuation?.resume(returning: value)
  }
}
