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
      var body: [String: Any] = [
        "hostId": server.hostId,
        "providerName": server.providerName,
        "url": server.url,
        "port": server.port.map { $0 as Any } ?? NSNull(),
        "username": server.username.map { $0 as Any } ?? NSNull(),
        "headers": server.headers,
      ]
      if let uuid = server.uuid {
        body["uuid"] = uuid
      }
      return body
    case .remove(let hostId):
      return ["hostId": hostId]
    }
  }
}

/// A connected server as the API keeps it: where it is and who signed in, without the secret
/// or a header's value the user didn't choose to sync.
public struct SavedIntegrationServer: Codable, Equatable, Sendable {
  /// The server's identifier on the account, lowercase: made by the device that first saved it,
  /// and kept by the API from then on. Nil from an API that doesn't keep one yet
  public let uuid: String?
  /// The `hostId` the server's external resources carry (`IntegrationHostIdentifiable.stableHostId`)
  public let hostId: String
  /// `ExternalResource.ProviderName`'s raw value
  public let providerName: String
  public let url: String
  /// Only when it isn't already in `url`; this app always leaves it there
  public let port: Int?
  public let username: String?
  /// The custom headers, by name: this app always sends their values empty
  public let headers: [String: String]

  public init(
    uuid: String? = nil,
    hostId: String,
    providerName: String,
    url: String,
    port: Int? = nil,
    username: String?,
    headers: [String: String]
  ) {
    self.uuid = uuid?.lowercased()
    self.hostId = hostId
    self.providerName = providerName
    self.url = url
    self.port = port
    self.username = username
    self.headers = headers
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    uuid = try container.decodeIfPresent(String.self, forKey: .uuid)?.lowercased()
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

  /// What a saved connection on this device would send. Custom headers go by name only, each
  /// with an empty value: they're often a proxy's credentials. The device that restores the
  /// server asks for their values along with the password
  init<Connection: IntegrationHostIdentifiable & IntegrationConnectionPayload>(
    _ connection: Connection,
    providerName: String,
    userName: String
  ) {
    self.init(
      uuid: connection.uuid,
      hostId: connection.stableHostId,
      providerName: providerName,
      url: Self.uploadableURL(connection.url),
      username: userName.isEmpty ? nil : userName,
      headers: connection.customHeaders.mapValues { _ in "" }
    )
  }

  /// This server under another uuid
  func withUUID(_ uuid: String) -> SavedIntegrationServer {
    SavedIntegrationServer(
      uuid: uuid,
      hostId: hostId,
      providerName: providerName,
      url: url,
      port: port,
      username: username,
      headers: headers
    )
  }

  /// `url` without what can carry a secret: a user and password (a basic-auth proxy) or a query
  /// (`?api_key=`), nor a trailing `/`, so one server reads the same from every device. The rest
  /// is the address the user typed
  static func uploadableURL(_ url: URL) -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return url.absoluteString
    }
    components.user = nil
    components.password = nil
    components.query = nil
    components.fragment = nil
    while components.path.hasSuffix("/") {
      components.path.removeLast()
    }
    return components.string ?? url.absoluteString
  }

  /// Whether this entry names `hostId`: its own hostId (a Jellyfin id's casing never breaks the
  /// match, `IntegrationHostResolver`), or its address, which is what a book imported before
  /// its Jellyfin server reported an id carries, as `IntegrationHostResolver` matches a connection
  public func matches(hostId: String) -> Bool {
    if self.hostId.caseInsensitiveCompare(hostId) == .orderedSame { return true }
    return URL(string: url).map { $0.canonicalDedupKey == hostId } ?? false
  }

  /// The hostId older Android builds (1.1.3–1.2.x) and iOS dev builds before 6.0.0 gave every
  /// AudiobookShelf server: AudiobookShelf's `serverSettings.id`. It names no server
  public static let legacyAudiobookShelfHostId = "server-settings"
}

public struct SavedIntegrationServersResponse: Decodable {
  public let integrations: [SavedIntegrationServer]
}

/// What a PUT answers: the server as the account keeps it, with the uuid it stored
public struct SavedIntegrationServerResponse: Decodable {
  public let integration: SavedIntegrationServer?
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

  /// Gives the connections saved here under a host the account's uuid for it:
  /// `(uuid, hostId, providerName)`
  public typealias AdoptUUID = @Sendable (_ uuid: String, _ hostId: String, _ providerName: String) async -> Void

  /// Sends `request`. An API without the route (a 404 that isn't one of its own answers) has
  /// nothing to keep in step, so that counts as done.
  ///
  /// The account keeps the uuid the first device sent for a host, so a save answered with another
  /// one (another device connected the same server first) adopts it here. A `uuid_conflict` (the
  /// uuid already names another of the user's servers) gets a new uuid here and is sent once more
  public static func send(
    _ request: Request,
    client: NetworkClientProtocol,
    adoptUUID: AdoptUUID = { _, _, _ in }
  ) async throws {
    let provider = NetworkProvider<IntegrationServersAPI>(client: client)
    do {
      switch request {
      case .save(let server):
        do {
          try await save(server, provider: provider, adoptUUID: adoptUUID)
        } catch BookPlayerError.networkErrorWithCode(_, let code, _) where code == "uuid_conflict" {
          let renamed = server.withUUID(makeIntegrationServerUUID())
          await adoptUUID(renamed.uuid!, server.hostId, server.providerName)
          try await save(renamed, provider: provider, adoptUUID: adoptUUID)
        }
      case .remove(let hostId):
        let _: Empty = try await provider.request(.remove(hostId: hostId))
      }
    } catch BookPlayerError.routeNotFound {
      return
    }
  }

  private static func save(
    _ server: SavedIntegrationServer,
    provider: NetworkProvider<IntegrationServersAPI>,
    adoptUUID: AdoptUUID
  ) async throws {
    let response: SavedIntegrationServerResponse = try await provider.request(.save(server))
    guard
      let stored = response.integration?.uuid,
      stored.caseInsensitiveCompare(server.uuid ?? "") != .orderedSame
    else { return }
    await adoptUUID(stored, server.hostId, server.providerName)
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

  /// The servers in `local` the account no longer keeps: another device removed them. Only
  /// meaningful once every change made here has reached the account (nothing queued), since a
  /// server saved here and not sent yet isn't on the account either
  public static func removedFromAccount(
    local: [(hostId: String, providerName: String)],
    account: [SavedIntegrationServer]
  ) -> [(hostId: String, providerName: String)] {
    local.filter { host in
      !account.contains {
        $0.providerName == host.providerName
          // A Jellyfin id's casing must never break the match (`IntegrationHostResolver`)
          && $0.hostId.caseInsensitiveCompare(host.hostId) == .orderedSame
      }
    }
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
