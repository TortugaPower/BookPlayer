//
//  AudiobookShelfSessions.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation

/// An AudiobookShelf sign-in made with its JWT auth (2.26.0 and later; the only auth from 3.0.0).
///
/// Its access token lasts an hour by default, and the refresh token 30 days (12 hours and 7 days before
/// 2.31.0). The refresh token is single use: every refresh hands back a new pair, with its full life again. A server older than 2.26.0 answers a sign-in with its
/// legacy `user.token` only, which never expires, and gets no session.
public struct AudiobookShelfSession: Codable, Equatable, Sendable {
  public let accessToken: String
  public let refreshToken: String

  public init(accessToken: String, refreshToken: String) {
    self.accessToken = accessToken
    self.refreshToken = refreshToken
  }
}

/// The answer to "what token does this connection's request go out with now?"
public enum AudiobookShelfToken: Sendable {
  case token(String)
  /// The server ended the session, or refused a token that has no session: only signing in again helps
  case signedOut
  /// The token expired and couldn't be refreshed for now (the server is unreachable, failing or slow).
  /// The session is kept, so asking later may work: never tell the user to sign in for this
  case unavailable(any Error)
}

/// What an AudiobookShelf sign-in answers (`POST /login`, the OIDC callback): `user.accessToken`
/// and, asked for with `x-return-tokens: true` (the OIDC callback of a mobile client always
/// returns it), `user.refreshToken`. A server older than 2.26.0 only has the legacy `user.token`,
/// which 3.0.0 removed. 2.26.0 to 2.x have both, and the access token is the one used: the session
/// it comes with keeps working when the server moves to 3.0.0, which refuses the legacy one.
struct AudiobookShelfSignInTokens: Equatable {
  let accessToken: String
  let refreshToken: String?

  init?(user: [String: Any]) {
    guard
      let accessToken = (user["accessToken"] as? String).flatMap({ $0.isEmpty ? nil : $0 })
        ?? (user["token"] as? String).flatMap({ $0.isEmpty ? nil : $0 })
    else { return nil }

    self.accessToken = accessToken
    self.refreshToken = (user["refreshToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
  }
}

/// When an AudiobookShelf token was issued and when it expires, read without checking its signature (the
/// server does). A legacy token has no expiry.
struct AudiobookShelfTokenClaims: Equatable {
  let issuedAt: Date?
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

    self.issuedAt = (json["iat"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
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
  /// How long a session goes without a refresh before `renewUnused` gives it one
  static let renewalInterval: TimeInterval = 24 * 60 * 60

  private let keychain: KeychainServiceProtocol
  private let http: IntegrationHTTPClient
  private let now: @Sendable () -> Date
  /// Nil until read. A Keychain that can't be read (before the first unlock) isn't cached, so
  /// nothing is saved over the sessions it holds
  private var cache: [String: AudiobookShelfSession]?
  private var refreshes: [String: Task<Refresh, Never>] = [:]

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

  /// The connection saved as `id`, as it is now: a chapter or a download carries only its id. Nil
  /// once it's removed
  func connection(id: String) throws -> AudiobookShelfConnectionData? {
    try connections().first { $0.id == id }
  }

  func connections() throws -> [AudiobookShelfConnectionData] {
    try keychain.get(.audiobookshelfConnection) ?? []
  }

  // MARK: - Tokens

  /// The token to send for `connection` now: its session's, refreshed first when it's about to
  /// expire, or the connection's own one without a session.
  ///
  /// - Parameter rejected: the token the server just answered 401 to. Another one is given: the one
  ///   another caller's refresh got since, or a refreshed one.
  /// - Parameter timeout: how long to wait for a refresh, nil for as long as it takes. Past it, the
  ///   refresh carries on for the next caller: playback gives an unreachable server 5 s in all
  ///   before it plays the cloud copy.
  public func token(
    for connection: AudiobookShelfConnectionData,
    afterRejecting rejected: String? = nil,
    within timeout: TimeInterval? = nil
  ) async -> AudiobookShelfToken {
    guard let session = session(for: connection.id) else {
      return rejected == nil ? .token(connection.apiToken) : .signedOut
    }

    if session.accessToken != rejected, timeLeft(of: session.accessToken) >= Self.refreshMargin {
      return .token(session.accessToken)
    }

    switch await refresh(session, of: connection, within: timeout) {
    case .refreshed(let refreshed):
      return .token(refreshed.accessToken)
    case .ended:
      return .signedOut
    case .failed(let error):
      // Refreshed ahead of time, the token in hand is still good
      return session.accessToken != rejected && timeLeft(of: session.accessToken) > 0
        ? .token(session.accessToken)
        : .unavailable(error)
    }
  }

  /// Refreshes the sessions nothing has refreshed for a day, each time the app is opened: a server that's saved
  /// but not listened to (everything downloaded, or another server in use) would otherwise ask for the password
  /// once its refresh token expired. Nobody waits for it, and nothing is said: a server that's away is tried again
  /// next time, and a session that has ended is told when it's needed.
  public func renewUnused() async {
    guard
      let sessions = sessions(), !sessions.isEmpty,
      let connections: [AudiobookShelfConnectionData] = try? keychain.get(.audiobookshelfConnection)
    else { return }

    await withTaskGroup(of: Void.self) { group in
      for connection in connections {
        guard
          let session = sessions[connection.id],
          let issuedAt = AudiobookShelfTokenClaims(token: session.accessToken)?.issuedAt,
          now().timeIntervalSince(issuedAt) >= Self.renewalInterval
        else { continue }

        group.addTask { _ = await self.refresh(session, of: connection, within: nil) }
      }
    }
  }

  // MARK: - Refreshing

  private enum Refresh: Sendable {
    case refreshed(AudiobookShelfSession)
    /// The server refused the refresh token: the session is over
    case ended
    /// No answer, or not one that says anything about the session
    case failed(any Error)
  }

  private func timeLeft(of token: String) -> TimeInterval {
    guard let expiresAt = AudiobookShelfTokenClaims(token: token)?.expiresAt else { return .infinity }

    return expiresAt.timeIntervalSince(now())
  }

  /// One refresh per session at a time: a caller arriving while one runs gets its task. The task
  /// clears itself when it ends, so a caller that stopped waiting doesn't end it for the others
  private func refresh(
    _ session: AudiobookShelfSession,
    of connection: AudiobookShelfConnectionData,
    within timeout: TimeInterval?
  ) async -> Refresh {
    // Runs on this actor, so it can't end before it's recorded
    let task = refreshes[connection.id] ?? Task {
      // The server replaces the refresh token as it answers: suspended before the new one is saved (a refresh
      // as playback pauses in the background), the app would be left with a spent one, and signed out
      let result = await withoutSuspension("AudiobookShelf session refresh") {
        await self.performRefresh(of: session, connection: connection)
      }
      self.refreshes[connection.id] = nil
      return result
    }
    refreshes[connection.id] = task

    guard let timeout else { return await task.value }

    return await Self.value(of: task, within: timeout) ?? .failed(URLError(.timedOut))
  }

  /// The task's value, or nil when it takes longer than `timeout`, or the caller is cancelled: another server had the
  /// book. The task keeps running
  static func value<T: Sendable>(of task: Task<T, Never>, within timeout: TimeInterval) async -> T? {
    let once = ResumeOnce<T?>()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        once.set(continuation)
        if Task.isCancelled { once.resume(returning: nil) }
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
    } onCancel: {
      once.resume(returning: nil)
    }
  }

  /// `POST /auth/refresh` with the refresh token in `x-refresh-token`, which also gets the new
  /// one back in the body. A 401 ends the session (expired, revoked, or the user is gone); any
  /// other failure keeps it, to try again on the next request
  private func performRefresh(
    of session: AudiobookShelfSession,
    connection: AudiobookShelfConnectionData
  ) async -> Refresh {
    var request = URLRequest(url: connection.url.appendingPathComponent("auth").appendingPathComponent("refresh"))
    request.httpMethod = "POST"
    request.timeoutInterval = 15
    // The answer also sets the new refresh token as a cookie, one per host: kept, it would go out with
    // the next request to that server, whichever account that one is for
    request.httpShouldHandleCookies = false
    for (field, value) in connection.customHeaders {
      request.setValue(value, forHTTPHeaderField: field)
    }
    request.setValue(session.refreshToken, forHTTPHeaderField: "x-refresh-token")

    let data: Data
    let response: HTTPURLResponse
    do {
      (data, response) = try await http.data(for: request)
    } catch {
      Self.logger.warning("Couldn't refresh an AudiobookShelf session: \(error.localizedDescription)")
      return .failed(error)
    }

    // Removed or signed in again meanwhile: what this refresh brings back isn't the session now
    let current = self.session(for: connection.id)
    guard current?.refreshToken == session.refreshToken else {
      return current.map(Refresh.refreshed) ?? .ended
    }

    switch response.statusCode {
    case 200...299:
      guard
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let user = json["user"] as? [String: Any],
        let tokens = AudiobookShelfSignInTokens(user: user)
      else {
        Self.logger.warning("An AudiobookShelf refresh answered without tokens")
        return .failed(IntegrationError.unexpectedResponse(code: nil))
      }

      let refreshed = AudiobookShelfSession(
        accessToken: tokens.accessToken,
        refreshToken: tokens.refreshToken ?? session.refreshToken
      )
      set(refreshed, for: connection.id)
      return .refreshed(refreshed)
    case 401:
      Self.logger.info("An AudiobookShelf session ended: the user has to sign in again")
      remove(connectionID: connection.id)
      return .ended
    default:
      Self.logger.warning("An AudiobookShelf refresh answered \(response.statusCode)")
      return .failed(IntegrationError.unexpectedResponse(code: response.statusCode))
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

/// Runs `work` where its caller runs, asking iOS not to suspend the app until it's done. It gives about 30 s
private func withoutSuspension<T>(
  _ reason: String,
  isolation: isolated (any Actor)? = #isolation,
  _ work: () async -> T
) async -> T {
  let done = DispatchSemaphore(value: 0)
  // The app can be suspended once this block returns. It's called a second time, while the first call waits, if
  // the time runs out
  ProcessInfo.processInfo.performExpiringActivity(withReason: reason) { isExpiring in
    if isExpiring {
      done.signal()
    } else {
      done.wait()
    }
  }
  defer { done.signal() }

  return await work()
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
