//
//  JellyfinConnectionData.swift
//  BookPlayer
//
//  Created by Lysann Tranvouez on 2024-11-20.
//  Copyright © 2024 BookPlayer LLC. All rights reserved.
//

import Foundation

public struct JellyfinConnectionData: Codable, Identifiable, IntegrationHostIdentifiable {
  public let id: String
  public let serverId: String?
  public let url: URL
  public let serverName: String
  public let userID: String
  public let userName: String
  public let accessToken: String
  public var selectedLibraryId: String?
  public var customHeaders: [String: String] = [:]
  /// The custom headers whose values the user chose to sync ("Sync value"): only those reach the
  /// BookPlayer account, the rest go by name (`SavedIntegrationServer`)
  public var syncedHeaderNames: Set<String> = []

  enum CodingKeys: String, CodingKey {
    case id, serverId, url, serverName, userID, userName, accessToken, selectedLibraryId, customHeaders,
      syncedHeaderNames
  }

  init(
    id: String = UUID().uuidString,
    serverId: String? = nil,
    url: URL,
    serverName: String,
    userID: String,
    userName: String,
    accessToken: String,
    selectedLibraryId: String? = nil,
    customHeaders: [String: String] = [:]
  ) {
    self.id = id
    self.serverId = serverId
    self.url = url
    self.serverName = serverName
    self.userID = userID
    self.userName = userName
    self.accessToken = accessToken
    self.selectedLibraryId = selectedLibraryId
    self.customHeaders = customHeaders
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.id = (try? container.decode(String.self, forKey: .id)) ?? UUID().uuidString
    self.serverId = try? container.decodeIfPresent(String.self, forKey: .serverId)
    self.url = try container.decode(URL.self, forKey: .url)
    self.serverName = try container.decode(String.self, forKey: .serverName)
    self.userID = try container.decode(String.self, forKey: .userID)
    self.userName = try container.decode(String.self, forKey: .userName)
    self.accessToken = try container.decode(String.self, forKey: .accessToken)
    self.selectedLibraryId = try container.decodeIfPresent(String.self, forKey: .selectedLibraryId)
    self.customHeaders = try container.decodeIfPresent([String: String].self, forKey: .customHeaders) ?? [:]
    self.syncedHeaderNames = try container.decodeIfPresent(Set<String>.self, forKey: .syncedHeaderNames) ?? []
  }
}

extension JellyfinConnectionData: IntegrationConnectionPayload {
  /// Computed on purpose — see `IntegrationConnectionPayload`. Renaming or adding a stored property
  /// here would change the `Codable` shape and stop existing Keychain records from decoding.
  var token: String { accessToken }
}

extension JellyfinConnectionData: CustomDebugStringConvertible {
  public var debugDescription: String {
    let accessTokenDebugDesc = accessToken.isEmpty ? "<empty>" : "<redacted>"
    let serverIdDesc = serverId ?? "<none>"
    return "JellyfinConnectionData(\(url), serverId: \(serverIdDesc), \(serverName), \(userID), \(userName), \(accessTokenDebugDesc))"
  }
  
  public func buildDownloadUrl(providerId: String) -> String {
    // appendingPathComponent normalizes the trailing slash a user may have typed in
    // the server URL — string concatenation yields "host//items/…", which some reverse
    // proxies (nginx/Cloudflare) 404
    return self.url.appendingPathComponent("items/\(providerId)/Download").absoluteString
  }
}
