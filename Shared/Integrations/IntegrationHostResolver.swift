//
//  IntegrationHostResolver.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation

/// A saved media-server connection that can be matched against a synced external resource's
/// `hostId`. Both `JellyfinConnectionData` and `AudiobookShelfConnectionData` conform.
public protocol IntegrationHostIdentifiable {
  /// The server's own stable id (Jellyfin `System/Info.Id`), captured at sign-in. Nil for a
  /// Jellyfin connection saved before the server ever reported one, and always nil for
  /// AudiobookShelf, which has no per-instance id: its address is its identity.
  var serverId: String? { get }
  var url: URL { get }
  /// Addresses this server had before `url`, as `canonicalDedupKey`s: it moved, or one only works at home. Books added
  /// from there carry it as their `hostId` and find the server by it
  var oldAddresses: [String] { get }
}

/// A server signed in to on this device, as the account's other devices can know it (`MediaServerSharing`)
public protocol SavedMediaServer: IntegrationHostIdentifiable {
  static var provider: ExternalResource.MediaServerProvider { get }
  var id: String { get }
  var serverName: String { get }
  var userName: String { get }
  var customHeaders: [String: String] { get }
}

/// Hears of the servers signed in to and removed on this device, to tell the account's other devices
@MainActor
public protocol MediaServerSharing: AnyObject {
  func didSave(_ server: some SavedMediaServer)
  func didRemove(_ server: some SavedMediaServer)
}

extension IntegrationHostIdentifiable {
  /// The value written as `hostId` on external resources this connection imports — the
  /// cross-device server identity. Contract shared with the Android app (its
  /// `ExternalServiceUtils.stableHostId`): the server GUID when known, else the canonical
  /// URL key (never the raw absolute string, so trailing-slash/port/case variants of one
  /// logical server produce the same identity on every device). AudiobookShelf books always
  /// get the URL key.
  public var stableHostId: String {
    serverId ?? url.canonicalDedupKey
  }

  /// The addresses to remember for a sign-in at `url`: the ones of the connection it `replaces` and of the server it
  /// `startedFrom`, since the user may have corrected the address on the way
  static func oldAddresses(replaces: Self?, startedFrom: [String], signingInAt url: URL) -> [String] {
    var seen: Set = [url.canonicalDedupKey]
    let replaced = replaces.map { $0.oldAddresses + [$0.url.canonicalDedupKey] } ?? []
    return (replaced + startedFrom).filter { seen.insert($0).inserted }
  }
}

/// Mirrors the Android app's `ExternalServiceUtils.serverForResource` resolution contract:
///  1. stable server GUID, case-insensitive (casing must never break the match). Only Jellyfin
///     reports one;
///  2. else canonical URL key (every AudiobookShelf server, and Jellyfin servers that never
///     reported a GUID). A legacy `"server-settings"` hostId, which Android 1.1.3–1.2.x stored
///     for every ABS server, matches neither and resolves to nil;
///  3. else an address the server had before (`oldAddresses`);
///  4. else **nil** — deliberately NO first-connection fallback. Guessing a server streams the
///     wrong file or pushes progress to the wrong server when ids collide across instances;
///     an unresolvable host must surface as "connect your server", not silently misroute.
public enum IntegrationHostResolver {
  public static func connection<C: IntegrationHostIdentifiable>(
    for hostId: String?,
    in connections: [C]
  ) -> C? {
    guard let hostId, !hostId.isEmpty else { return nil }
    if let byServerId = connections.first(where: {
      $0.serverId?.caseInsensitiveCompare(hostId) == .orderedSame
    }) {
      return byServerId
    }
    return connections.first(where: { $0.url.canonicalDedupKey == hostId })
      ?? connections.first(where: { $0.oldAddresses.contains(hostId) })
  }

  /// Display strings for each resource's host, keyed by providerId: the saved connection's
  /// URL when the host resolves, else the raw `hostId` — which is all a device that never
  /// added the server knows about it.
  ///
  /// Each provider decodes its own connection type from its own keychain key; the generic
  /// `hostURL` is what lets one switch cover them all.
  public static func hostDisplayStrings(
    for resources: [SimpleExternalResource],
    keychain: KeychainServiceProtocol
  ) -> [String: String] {
    resources.reduce(into: [:]) { hosts, resource in
      let hostId = resource.hostId ?? ""
      let url: URL? =
        switch resource.mediaServer {
        case .jellyfin:
          hostURL(for: hostId, key: .jellyfinConnection, of: [JellyfinConnectionData].self, keychain: keychain)
        case .audiobookshelf:
          hostURL(for: hostId, key: .audiobookshelfConnection, of: [AudiobookShelfConnectionData].self, keychain: keychain)
        case nil:
          // Hardcover, or a provider this build doesn't know: no host to show but its own id.
          nil
        }
      hosts[resource.providerId] = url?.absoluteString ?? hostId
    }
  }

  private static func hostURL<T: IntegrationHostIdentifiable & Decodable>(
    for hostId: String,
    key: KeychainKeys,
    of type: [T].Type,
    keychain: KeychainServiceProtocol
  ) -> URL? {
    let connections: [T] = (try? keychain.get(key)) ?? []
    return connection(for: hostId, in: connections)?.url
  }
}
