//
//  ExternalStreamResolver.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation

/// Where a media-server item streams from, and what authorises the request.
public enum ExternalStreamSource: Equatable, Sendable {
  /// One URL serves the whole item (Jellyfin), requested with `headers`: the custom ones first
  /// (reverse-proxy gates like Cloudflare Access), then the integration's own Authorization, which
  /// always wins on conflict.
  case url(URL, headers: [String: String])
  /// The item's files have to be asked for when it plays or downloads (AudiobookShelf, whose
  /// file ids change when a file is replaced, and a Jellyfin server saved at several addresses, since only
  /// one may answer), and so do the headers, by the connection's id: `ExternalStreamLooking`. No `server`
  /// when none saved has the address the item was added from: the ones signed in to are asked for it.
  case lookedUpItem(server: ExternalStreamServer?, itemId: String)
}

public protocol ExternalStreamResolving {
  /// The stream source for a resource, or nil when no saved connection on THIS device can have it —
  /// which is what makes an item show as needing its server rather than silently streaming from
  /// whichever server happens to be configured.
  func streamSource(for resource: SimpleExternalResource) -> ExternalStreamSource?
}

/// Resolves against the connections saved in the keychain.
///
/// Injected rather than constructed inline so the resolution can be exercised in a test: this
/// logic used to sit in the middle of `PlaybackService.getPlayableChapters` with its own
/// `KeychainService()`, which meant nothing about streaming URLs, auth headers, or the
/// unresolved-host flag could be verified without a real keychain.
public struct ExternalStreamResolver: ExternalStreamResolving, BPLogger {
  private let keychain: KeychainServiceProtocol

  public init(keychain: KeychainServiceProtocol = KeychainService()) {
    self.keychain = keychain
  }

  /// Resolved by stable host identity ONLY — no first-connection fallback. A resource whose
  /// host matches no saved server must surface as missing (connect-your-server), not stream
  /// from another instance where its provider id means nothing, or names a different book.
  /// Shared contract with the Android app.
  public func streamSource(for resource: SimpleExternalResource) -> ExternalStreamSource? {
    switch resource.mediaServer {
    case .jellyfin:
      let connections: [JellyfinConnectionData] = (try? keychain.get(.jellyfinConnection)) ?? []
      guard let connection = IntegrationHostResolver.connection(for: resource.hostId, in: connections) else { return nil }
      if connections.candidates(at: connection.id).count > 1 {
        return .lookedUpItem(server: ExternalStreamServer(connectionID: connection.id, url: connection.url), itemId: resource.providerId)
      }
      guard let url = URL(string: connection.buildDownloadUrl(providerId: resource.providerId)) else {
        // A matched server whose URL won't build is a defect, not a missing connection — but
        // the caller can only express "no source", so say so here.
        Self.logger.error("Jellyfin connection resolved but no stream URL could be built for \(resource.providerId)")
        return nil
      }

      return .url(
        url,
        headers: connection.customHeaders.authorized(with: "MediaBrowser Token=\"\(connection.accessToken)\"")
      )

    case .audiobookshelf:
      let connections: [AudiobookShelfConnectionData] = (try? keychain.get(.audiobookshelfConnection)) ?? []
      guard !connections.isEmpty else { return nil }

      // Its item download is a zip for any book stored in a folder: files stream one by one
      let connection = IntegrationHostResolver.connection(for: resource.hostId, in: connections)
      return .lookedUpItem(server: connection.map(ExternalStreamServer.init), itemId: resource.providerId)

    case nil:
      // Hardcover, or a provider this build doesn't know: nothing to stream from.
      return nil
    }
  }
}

extension [String: String] {
  /// A connection's custom headers with the integration's own `Authorization`. Case-insensitive dedup: a
  /// user-configured lowercase "authorization" must not fight it (same rule as JellyfinHeaderInjector).
  func authorized(with authorization: String) -> [String: String] {
    var headers = filter { $0.key.caseInsensitiveCompare("Authorization") != .orderedSame }
    headers["Authorization"] = authorization

    return headers
  }
}
