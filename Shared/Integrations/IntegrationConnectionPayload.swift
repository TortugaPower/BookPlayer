//
//  IntegrationConnectionPayload.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 25/7/26.
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation

/// A saved media-server connection, as persisted in the Keychain.
///
/// `token` is deliberately a **computed** projection of each integration's own stored property
/// (`apiToken` for AudiobookShelf, `accessToken` for Jellyfin) rather than a stored member of this
/// protocol. Both integrations have already shipped, so renaming or introducing a stored property
/// would change the `Codable` representation and silently fail to decode the records already in
/// users' Keychains — signing everyone out. Conformance must stay purely additive: a new stored
/// property is decoded with `decodeIfPresent` and a fallback, and no `CodingKeys` case is renamed.
protocol IntegrationConnectionPayload: Codable, Identifiable {
  var id: String { get }
  var url: URL { get }
  var userID: String { get }
  /// The integration's bearer/access token. Computed — never encoded under this name.
  var token: String { get }
  var selectedLibraryId: String? { get set }
  var customHeaders: [String: String] { get set }
  /// The server's identifier on the user's BookPlayer account, lowercase
  var uuid: String { get set }
  /// A record saved before uuids existed, given one while loading: it must be saved once
  var uuidWasGenerated: Bool { get }
}

/// A new server's identifier on the BookPlayer account: a random v4 uuid, lowercase, as library
/// item uuids are made
func makeIntegrationServerUUID() -> String {
  UUID().uuidString.lowercased()
}

extension IntegrationConnectionPayload {
  /// A record with no user or no token can't authenticate, so it is dropped when loading.
  var isUsable: Bool { !userID.isEmpty && !token.isEmpty }

  /// Two records describe the same account when the canonicalized server URL and the user match.
  /// Goes through `canonicalDedupKey` so `https://host:443/` and `https://host` don't produce
  /// duplicate connections for one account.
  func isSameAccount(as otherURL: URL, userID otherUserID: String) -> Bool {
    url.canonicalDedupKey == otherURL.canonicalDedupKey && userID == otherUserID
  }
}
