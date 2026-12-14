//
//  IntegrationServersAPI.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation

/// The media servers a user connected, kept by the BookPlayer API so another device can offer
/// the connect form already filled in (`/v1/user/integrations`, PRO and LITE only). Only what
/// the form needs is sent: never a password or token, which stay in this device's Keychain.
public enum IntegrationServersAPI {
  case servers
  case save(SavedIntegrationServer)
  case remove(hostId: String)
}

extension IntegrationServersAPI: Endpoint {
  public var path: String { "/v1/user/integrations" }

  public var method: HTTPMethod {
    switch self {
    case .servers: .get
    case .save: .put
    case .remove: .delete
    }
  }

  /// A book that can't play waits on the list before its alert shows: past this, the alert
  /// shows without it
  public var timeout: TimeInterval? {
    switch self {
    case .servers: 5
    case .save, .remove: nil
    }
  }

  public var parameters: [String: Any]? {
    switch self {
    case .servers:
      return nil
    case .save(let server):
      return [
        "hostId": server.hostId,
        "providerName": server.providerName,
        "url": server.url,
        "port": server.port.map { $0 as Any } ?? NSNull(),
        "username": server.username.map { $0 as Any } ?? NSNull(),
        "headers": server.headers,
      ]
    case .remove(let hostId):
      return ["hostId": hostId]
    }
  }
}

/// A connected server as the API keeps it: where it is and who signed in, without the secret
/// or a credential header's value.
public struct SavedIntegrationServer: Codable, Equatable, Sendable {
  /// The `hostId` the server's external resources carry (`IntegrationHostIdentifiable.stableHostId`)
  public let hostId: String
  /// `ExternalResource.ProviderName`'s raw value
  public let providerName: String
  public let url: String
  /// Only when it isn't already in `url`; this app always leaves it there
  public let port: Int?
  public let username: String?
  /// The custom headers; a credential's value is empty (`isCredentialHeader`)
  public let headers: [String: String]

  public init(
    hostId: String,
    providerName: String,
    url: String,
    port: Int? = nil,
    username: String?,
    headers: [String: String]
  ) {
    self.hostId = hostId
    self.providerName = providerName
    self.url = url
    self.port = port
    self.username = username
    self.headers = headers
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    hostId = try container.decode(String.self, forKey: .hostId)
    providerName = try container.decode(String.self, forKey: .providerName)
    url = try container.decode(String.self, forKey: .url)
    port = try container.decodeIfPresent(Int.self, forKey: .port)
    username = try container.decodeIfPresent(String.self, forKey: .username)
    headers = try container.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
  }

  /// The address to fill the form with: `url`, with `port` added when the URL has none
  public var formURL: String {
    guard
      let port,
      var components = URLComponents(string: url),
      components.port == nil
    else { return url }

    components.port = port
    return components.string ?? url
  }

  /// What a saved connection on this device would send. A custom header whose name says it
  /// carries a credential (`isCredentialHeader`) goes without its value, which the device that
  /// restores the server asks for along with the password; the rest go whole
  init<Connection: IntegrationHostIdentifiable & IntegrationConnectionPayload>(
    _ connection: Connection,
    providerName: String,
    userName: String
  ) {
    self.init(
      hostId: connection.stableHostId,
      providerName: providerName,
      url: connection.url.absoluteString,
      username: userName.isEmpty ? nil : userName,
      headers: Dictionary(
        uniqueKeysWithValues: connection.customHeaders.map { name, value in
          (name, Self.isCredentialHeader(name) ? "" : value)
        }
      )
    )
  }

  /// Words in a header's name that say its value is a credential: `CF-Access-Client-Secret`,
  /// `X-Api-Key`, `Authorization`, `Proxy-Authorization`, `Cookie`. A client id
  /// (`CF-Access-Client-Id`) is kept: alone it opens nothing
  private static let credentialWords = [
    "secret", "token", "key", "pass", "auth", "cookie", "session", "signature", "credential",
    // A signed token by another name: Cloudflare Access's `CF-Access-Jwt-Assertion`
    "jwt", "bearer", "assertion",
  ]

  /// Whether `name` looks like it carries a credential, so its value stays on the device
  public static func isCredentialHeader(_ name: String) -> Bool {
    let name = name.lowercased()
    return credentialWords.contains { name.contains($0) }
  }
}

public struct SavedIntegrationServersResponse: Decodable {
  public let integrations: [SavedIntegrationServer]
}

/// What the API holds for one server, decided when the queued task runs rather than when the
/// change was made: whatever this device has saved under the host by then is sent (`PUT`), or
/// the server is removed (`DELETE`) when nothing is left under it. So a queue that holds several
/// changes for one server still ends with the API matching this device, and a server shared by
/// two accounts on this device isn't removed while one of them remains.
public enum IntegrationServerSync {
  public enum Request: Equatable {
    case save(SavedIntegrationServer)
    case remove(hostId: String)
  }

  /// The request for `hostId`, read from the connections saved in `keychain`. Throws when the
  /// Keychain can't be read (before the first unlock): that must retry, never read as "nothing
  /// saved" and remove the server
  public static func request(
    hostId: String,
    providerName: String,
    keychain: KeychainServiceProtocol
  ) throws -> Request {
    let server: SavedIntegrationServer? =
      switch ExternalResource.ProviderName(rawValue: providerName)?.mediaServer {
      case .jellyfin:
        try savedServer(hostId: hostId, providerName: providerName, key: .jellyfinConnection, keychain: keychain) {
          (connection: JellyfinConnectionData) in connection.userName
        }
      case .audiobookshelf:
        try savedServer(hostId: hostId, providerName: providerName, key: .audiobookshelfConnection, keychain: keychain) {
          (connection: AudiobookShelfConnectionData) in connection.userName
        }
      case nil:
        nil
      }

    return server.map(Request.save) ?? .remove(hostId: hostId)
  }

  /// Sends `request`. An API without the route (a 404 that isn't one of its own answers) has
  /// nothing to keep in step, so that counts as done
  public static func send(_ request: Request, client: NetworkClientProtocol) async throws {
    let provider = NetworkProvider<IntegrationServersAPI>(client: client)
    do {
      switch request {
      case .save(let server):
        let _: Empty = try await provider.request(.save(server))
      case .remove(let hostId):
        let _: Empty = try await provider.request(.remove(hostId: hostId))
      }
    } catch BookPlayerError.routeNotFound {
      return
    }
  }

  /// Every server saved on this device, by host: what an account that has never sent them
  /// (connected before this existed, or on another account) sends once
  public static func savedHosts(keychain: KeychainServiceProtocol) throws -> [(hostId: String, providerName: String)] {
    let jellyfin: [JellyfinConnectionData] = try keychain.get(.jellyfinConnection) ?? []
    let audiobookshelf: [AudiobookShelfConnectionData] = try keychain.get(.audiobookshelfConnection) ?? []
    let hosts =
      jellyfin.map { ($0.stableHostId, ExternalResource.ProviderName.jellyfin.rawValue) }
      + audiobookshelf.map { ($0.stableHostId, ExternalResource.ProviderName.audiobookshelf.rawValue) }

    var seen = Set<String>()
    return hosts
      .filter { seen.insert("\($0.1)|\($0.0)").inserted }
      .map { (hostId: $0.0, providerName: $0.1) }
  }

  private static func savedServer<Connection: IntegrationHostIdentifiable & IntegrationConnectionPayload>(
    hostId: String,
    providerName: String,
    key: KeychainKeys,
    keychain: KeychainServiceProtocol,
    userName: (Connection) -> String
  ) throws -> SavedIntegrationServer? {
    let connections: [Connection] = try keychain.get(key) ?? []
    // The same host identity the connection itself reports, not the resolver's looser match:
    // a server saved under its URL is a different entry from one saved under its id
    guard let connection = connections.first(where: { $0.stableHostId == hostId }) else { return nil }

    return SavedIntegrationServer(connection, providerName: providerName, userName: userName(connection))
  }
}
