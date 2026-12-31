//
//  JellyfinStreamLookup.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation
import os

/// A Jellyfin server saved at several addresses: which one answers now, with a sign-in it takes. One saved at a single
/// address has nothing to look up, and its books carry their URL.
///
/// Its addresses share one sign-in, until a password typed at one of them ends the others': a refused token is followed by
/// theirs. Nothing here is saved: each connection service writes its whole list back.
public final class JellyfinStreamLookup: ExternalStreamLooking, BPLogger {
  enum Answer {
    /// It answers, and takes the token this one carries
    case connection(JellyfinConnectionData)
    /// It answers, and refuses every token
    case sessionExpired(connectionID: String)
    case unreachable
  }

  private let httpClient: IntegrationHTTPClient
  private let keychain: KeychainServiceProtocol
  /// The tokens each connection's address refused since it was last asked
  private let refused = OSAllocatedUnfairLock(initialState: [String: Set<String>]())

  public init(
    httpClient: IntegrationHTTPClient = IntegrationURLSessionClient(),
    keychain: KeychainServiceProtocol = KeychainService()
  ) {
    self.httpClient = httpClient
    self.keychain = keychain
  }

  func knows(connectionID: String) -> Bool {
    connections().contains { $0.id == connectionID }
  }

  /// `connection` as it is when its server is saved at one address, or else at the one that answers. On another network a
  /// home address can be somebody else's device, whose answer mustn't count
  func reachable(_ connection: JellyfinConnectionData, timeout: TimeInterval) async throws -> JellyfinConnectionData {
    guard connections().candidates(at: connection.id).count > 1 else { return connection }

    switch await self.connection(for: connection.id, timeout: timeout) {
    case .connection(let answering): return answering
    case .sessionExpired: throw IntegrationError.sessionExpired(serverName: connection.serverName)
    case .unreachable: throw URLError(.cannotConnectToHost)
    }
  }

  /// Every address of the server is asked at once, and the first to answer as that server serves the book
  func connection(for connectionID: String, timeout: TimeInterval) async -> Answer {
    let candidates = connections().candidates(at: connectionID)
    return await withTaskGroup(of: Answer?.self) { group in
      for candidate in candidates {
        group.addTask { await self.ask(candidate, sharing: candidates, timeout: timeout) }
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(timeout))
        return nil
      }
      defer { group.cancelAll() }

      var expired: Answer?
      for _ in candidates {
        guard let answer = await group.next() ?? nil else { break }
        switch answer {
        case .connection: return answer
        case .sessionExpired: expired = expired ?? answer
        case .unreachable: break
        }
      }
      return expired ?? .unreachable
    }
  }

  // MARK: - ExternalStreamLooking

  /// One URL serves a whole item, the same at each address
  public func files(
    ofItem itemId: String,
    on server: ExternalStreamServer?,
    timeout: TimeInterval
  ) async -> ExternalStreamFiles {
    guard let server else { return .missingServer }

    switch await connection(for: server.connectionID, timeout: timeout) {
    case .connection(let connection):
      return .answered(
        [ExternalStreamFile(path: "items/\(itemId)/Download", name: itemId, duration: 0)],
        on: ExternalStreamServer(connectionID: connection.id, url: connection.url)
      )
    case .sessionExpired(let connectionID):
      return .sessionExpired(connectionID: connectionID)
    case .unreachable:
      return .unreachable
    }
  }

  public func headers(
    forConnection connectionID: String,
    afterRejecting rejected: [String: String]?,
    timeout: TimeInterval
  ) async -> ExternalStreamHeaders {
    let candidates = connections().candidates(at: connectionID)
    guard let connection = candidates.first else { return .noConnection }

    let tokens = candidates.tokens
    if let token = tokens.first(where: { Self.authorization($0) == rejected?["Authorization"] }) {
      refuse(token, at: connectionID)
    }
    let refused = refused.withLock { $0[connectionID] ?? [] }
    guard let token = tokens.first(where: { !refused.contains($0) }) else { return .sessionExpired }

    return .headers(connection.customHeaders.authorized(with: Self.authorization(token)))
  }

  // MARK: - Private

  private func connections() -> [JellyfinConnectionData] {
    (try? keychain.get(.jellyfinConnection)) ?? []
  }

  private static func authorization(_ token: String) -> String { "MediaBrowser Token=\"\(token)\"" }

  private func refuse(_ token: String, at connectionID: String) {
    refused.withLock { _ = $0[connectionID, default: []].insert(token) }
  }

  private func ask(
    _ connection: JellyfinConnectionData,
    sharing candidates: [JellyfinConnectionData],
    timeout: TimeInterval
  ) async -> Answer {
    // Without a token: on another network, a home address can be somebody else's device. Its custom headers do go, as with
    // every request to it: a proxy can want them first
    let info = await send("System/Info/Public", to: connection, headers: connection.customHeaders, timeout: timeout)
    guard
      let info,
      let id = (try? JSONDecoder().decode(ServerInfo.self, from: info.data))?.Id,
      id.caseInsensitiveCompare(connection.serverId ?? "") == .orderedSame
    else { return .unreachable }

    refused.withLock { $0[connection.id] = nil }
    // Its own first: a copy of the server, on another machine, only takes that one
    let own = connection.accessToken
    for token in [own] + candidates.tokens.filter({ $0 != own }) {
      let headers = connection.customHeaders.authorized(with: Self.authorization(token))
      switch await send("Users/Me", to: connection, headers: headers, timeout: timeout)?.status {
      case 200:
        return .connection(connection.signedIn(with: token))
      case 401:
        refuse(token, at: connection.id)
      default:
        // A 403 too: it's outside the hours a parent set, and signing in again wouldn't change that. Progress waits
        return .unreachable
      }
    }
    return .sessionExpired(connectionID: connection.id)
  }

  private func send(
    _ path: String,
    to connection: JellyfinConnectionData,
    headers: [String: String],
    timeout: TimeInterval
  ) async -> (data: Data, status: Int)? {
    var request = URLRequest(url: connection.url.appendingPathComponent(path))
    request.timeoutInterval = timeout
    for (field, value) in headers {
      request.setValue(value, forHTTPHeaderField: field)
    }
    do {
      let (data, response) = try await httpClient.data(for: request)
      return (data, response.statusCode)
    } catch {
      if !Task.isCancelled {
        Self.logger.info("A Jellyfin server didn't answer at one of its addresses: \(error.localizedDescription)")
      }
      return nil
    }
  }

  private struct ServerInfo: Decodable {
    let Id: String?
  }
}

extension [JellyfinConnectionData] {
  /// The connections a server can be asked at: the one with this id, and its user's at the server's other addresses. Never
  /// another user's: whose account the book is played on would change with the network
  public func candidates(at connectionID: String?) -> [JellyfinConnectionData] {
    guard let saved = first(where: { $0.id == connectionID }) else { return [] }

    return [saved] + filter {
      $0.id != saved.id && $0.serverId != nil && $0.serverId == saved.serverId && $0.userID == saved.userID
    }
  }

  fileprivate var tokens: [String] {
    reduce(into: []) { if !$0.contains($1.accessToken) { $0.append($1.accessToken) } }
  }
}

/// Asks the server a book streams from, by the connection it goes by
public struct MediaServerStreamLookup: ExternalStreamLooking {
  private let audiobookshelf: ExternalStreamLooking
  private let jellyfin: JellyfinStreamLookup

  public init(
    audiobookshelf: ExternalStreamLooking = AudiobookShelfStreamLookup(),
    jellyfin: JellyfinStreamLookup = JellyfinStreamLookup()
  ) {
    self.audiobookshelf = audiobookshelf
    self.jellyfin = jellyfin
  }

  public func files(
    ofItem itemId: String,
    on server: ExternalStreamServer?,
    timeout: TimeInterval
  ) async -> ExternalStreamFiles {
    await lookup(for: server?.connectionID).files(ofItem: itemId, on: server, timeout: timeout)
  }

  public func headers(
    forConnection connectionID: String,
    afterRejecting rejected: [String: String]?,
    timeout: TimeInterval
  ) async -> ExternalStreamHeaders {
    await lookup(for: connectionID)
      .headers(forConnection: connectionID, afterRejecting: rejected, timeout: timeout)
  }

  private func lookup(for connectionID: String?) -> ExternalStreamLooking {
    guard let connectionID, jellyfin.knows(connectionID: connectionID) else { return audiobookshelf }

    return jellyfin
  }
}
