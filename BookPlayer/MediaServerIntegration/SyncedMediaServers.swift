//
//  SyncedMediaServers.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Combine
import CryptoKit
import Foundation

/// The account's media servers, the same list on each of its devices: one synced preference per server
/// (`media_server:<hash>`), with what a sign-in form needs, so another device only asks for the password. A contract
/// shared with the Android app (its `SyncedMediaServers`).
///
/// It says where the servers are, and never carries a sign-in: those are the connections in the Keychain, each device's
/// own. Nothing pulled changes one (a pulled address would get its token), only a removal takes one away.
@MainActor
@Observable
final class SyncedMediaServers: MediaServerSharing {
  /// The account's servers, as last read from the store
  private var known: [SyncedMediaServer] = []

  @ObservationIgnored private let store: MediaServerListStoring
  @ObservationIgnored private let jellyfin: JellyfinConnectionService
  @ObservationIgnored private let audiobookshelf: AudiobookShelfConnectionService
  @ObservationIgnored private let accountService: AccountServiceProtocol
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private var pulls: AnyCancellable?

  init(
    store: MediaServerListStoring,
    jellyfin: JellyfinConnectionService,
    audiobookshelf: AudiobookShelfConnectionService,
    accountService: AccountServiceProtocol,
    defaults: UserDefaults = .standard
  ) {
    self.store = store
    self.jellyfin = jellyfin
    self.audiobookshelf = audiobookshelf
    self.accountService = accountService
    self.defaults = defaults
    jellyfin.sharing = self
    audiobookshelf.sharing = self
    // Launched by CarPlay, Siri or the watch, the app pulls without this: what came then is acted on now
    dropRemoved()
    reload()
    pulls = store.pullCompleted
      .receive(on: DispatchQueue.main)
      .sink { [weak self] in
        MainActor.assumeIsolated { self?.afterPull() }
      }
  }

  // MARK: - What's shown

  /// The account's servers this device isn't signed in to
  var offered: [SyncedMediaServer] {
    // The same one can be there twice: at an address it had before, or from a Jellyfin sign-in that didn't keep its id.
    // Where it is now goes first, with its id
    let movedAway = Set(known.flatMap(\.oldAddresses))
    func rank(_ server: SyncedMediaServer) -> Int {
      (movedAway.contains(server.url.canonicalDedupKey) ? 2 : 0) + (server.serverId == nil ? 1 : 0)
    }
    var seen = saved
    return known.map(asKnown).sorted { (rank($0), $0.key) < (rank($1), $1.key) }
      .filter { server in
        defer { seen.append(server) }
        return !seen.contains { $0.isSame(as: server) }
      }
      .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  /// Whether removing `server` takes it off the account's other devices: it does with a subscription, as the rest of the
  /// sync, unless it's also saved here at another address
  func removesEverywhere(_ server: SyncedMediaServer) -> Bool {
    let server = asKnown(server)
    return accountService.hasSyncEnabled() && saved.filter { $0.isSame(as: server) }.count < 2
  }

  /// Signing out of BookPlayer empties the store without a word
  func reload() {
    known = store.mediaServers.values.compactMap(SyncedMediaServer.init(text:))
  }

  // MARK: - What happens here

  func didSave(_ server: some SavedMediaServer) {
    put(SyncedMediaServer(server))
    reload()
  }

  func didRemove(_ server: some SavedMediaServer) {
    remove(SyncedMediaServer(server))
  }

  /// Removes a server that isn't signed in to here any more, or never was, from the account and so its other devices
  /// (`afterPull`). Without sync the account isn't told: it still has the server
  func remove(_ server: SyncedMediaServer) {
    defer { reload() }
    let server = asKnown(server)
    if let other = saved.first(where: { $0.isSame(as: server) }) {
      // Signed out, it stays out of the next account's list
      if accountService.getAccountId() != nil { put(other) }
      return
    }
    let stored = store.mediaServers
    let same = stored.filter { SyncedMediaServer(text: $0.value)?.isSame(as: server) == true }.keys
    // By each address too: a device that hasn't synced yet can have it at one it had before
    let keys = Set(same).union([server.key]).union(server.addresses.map(server.key(atAddress:)))
    let syncs = accountService.hasSyncEnabled()
    for key in keys {
      if !syncs {
        store.forgetMediaServer(forKey: key)
      } else if !SyncedMediaServer.isRemoved(stored[key]) {
        store.setMediaServer(SyncedMediaServer.removed, forKey: key)
      }
    }
  }

  /// Once all of a pull is stored: signs this device out of the servers removed on another one. Then, once per install,
  /// the ones saved here before servers were synced go up. Once, or those an account leaves on the phone when it signs
  /// out would go to the next one's
  func afterPull() {
    dropRemoved()
    if !defaults.bool(forKey: Constants.UserDefaults.savedMediaServersSent) {
      let stored = store.mediaServers
      saved.filter { stored[$0.key] == nil }.forEach(put)
      defaults.set(true, forKey: Constants.UserDefaults.savedMediaServersSent)
    }
    reload()
  }

  // MARK: - Private

  private var saved: [SyncedMediaServer] {
    jellyfin.connections.map(SyncedMediaServer.init) + audiobookshelf.connections.map(SyncedMediaServer.init)
  }

  /// With every address the account knows it had: signed in to here where it is now, this device never heard of the
  /// others, and a server that moved twice is linked one move at a time
  private func asKnown(_ server: SyncedMediaServer) -> SyncedMediaServer {
    var server = server
    var others = store.mediaServers.values.compactMap(SyncedMediaServer.init(text:))
    while let index = others.firstIndex(where: { $0.isSame(as: server) }) {
      server.addOldAddresses(others.remove(at: index).addresses)
    }
    return server
  }

  private func put(_ server: SyncedMediaServer) {
    var server = server
    let stored = store.mediaServers[server.key].flatMap(SyncedMediaServer.init(text:))
    // This device can know less than the account: added here by hand, it has no address from before, nor the one
    // another device is at (one entry for both, with Jellyfin's id)
    server.addOldAddresses(stored?.addresses ?? [])
    // A name it has there is the user's: only Android can change one
    guard let text = server.text(name: stored?.givenName) else { return }
    // Nothing goes up when it's what's there already
    store.setMediaServer(text, forKey: server.key)
  }

  private func dropRemoved() {
    let stored = store.mediaServers
    let live = stored.values.compactMap(SyncedMediaServer.init(text:))
    func isRemoved(_ connection: some SavedMediaServer) -> Bool {
      let server = SyncedMediaServer(connection)
      // Not one added again: by now the account can have its id, and this connection only its address
      return SyncedMediaServer.isRemoved(stored[server.key]) && !live.contains { $0.isSame(as: server) }
    }
    for connection in jellyfin.connections where isRemoved(connection) {
      jellyfin.dropConnection(id: connection.id)
    }
    for connection in audiobookshelf.connections where isRemoved(connection) {
      audiobookshelf.dropConnection(id: connection.id)
    }
  }
}

/// A server as the account's devices share it: `{"type", "name", "url", "username", "stableId", "oldAddresses",
/// "headers"}`, or `{"removed": true}`. Field by field, so that nothing secret comes along with a connection: no token,
/// and of the custom headers, often a proxy's passwords, only the names
struct SyncedMediaServer: Equatable, Identifiable {
  let provider: ExternalResource.MediaServerProvider
  let name: String
  let url: URL
  let username: String
  let serverId: String?
  private(set) var oldAddresses: [String]
  let headerNames: [String]

  var id: String { key }
  var givenName: String? { name.isEmpty ? nil : name }
  var title: String { givenName ?? url.absoluteString }

  init(_ connection: some SavedMediaServer) {
    provider = type(of: connection).provider
    name = connection.serverName
    url = connection.url
    username = connection.userName
    serverId = connection.serverId
    oldAddresses = connection.oldAddresses
    headerNames = connection.customHeaders.keys.sorted()
  }

  /// Nil for a removed one, or none this app can use
  init?(text: String) {
    let fields = Self.fields(text)
    guard
      fields["removed"] as? Bool != true,
      let provider = (fields["type"] as? String).flatMap(ExternalResource.MediaServerProvider.init(type:)),
      let url = (fields["url"] as? String).flatMap(URL.init(string:)),
      Self.canBeShared(url)
    else { return nil }

    self.provider = provider
    self.name = fields["name"] as? String ?? ""
    self.url = url
    self.username = fields["username"] as? String ?? ""
    self.serverId = fields["stableId"] as? String
    self.oldAddresses = fields["oldAddresses"] as? [String] ?? []
    self.headerNames = fields["headers"] as? [String] ?? []
  }

  /// Under another `name`, if given. Nil for an address saved with a password inside (`https://user:password@…`), which
  /// stays here
  func text(name given: String? = nil) -> String? {
    guard Self.canBeShared(url) else { return nil }
    var fields: [String: Any] = ["type": provider.type, "name": given ?? name, "url": url.absoluteString, "username": username]
    fields["stableId"] = serverId
    let addresses = oldAddresses.filter { URL(string: $0).map(Self.canBeShared) == true }
    if !addresses.isEmpty { fields["oldAddresses"] = addresses }
    // The names that would be sent: one that wouldn't can be a whole header typed as its name
    let headers = headerNames.filter { CustomHeaderEntry(key: $0, value: "-").normalized != nil }
    if !headers.isEmpty { fields["headers"] = headers }
    return Self.text(fields)
  }

  // MARK: - Which server it is

  /// The same server and account on every device, Android's too: SHA-256 of `type|server|username`, since a key can't
  /// hold an address. The server is its own id when it has one (Jellyfin), or else its address
  var key: String { key(ofServer: serverId ?? url.canonicalDedupKey) }

  func key(atAddress address: String) -> String { key(ofServer: address) }

  var addresses: [String] { oldAddresses + [url.canonicalDedupKey] }

  mutating func addOldAddresses(_ more: [String]) {
    oldAddresses += more.filter { !addresses.contains($0) }
  }

  /// The same account on the same server: by its id, or by any address it has or had when one of them has none
  func isSame(as other: SyncedMediaServer) -> Bool {
    guard provider == other.provider, account == other.account else { return false }
    if let serverId, let otherId = other.serverId {
      return serverId.caseInsensitiveCompare(otherId) == .orderedSame
    }
    return !Set(addresses).isDisjoint(with: other.addresses)
  }

  /// Trimmed: keyboards add a space after a name, and AudiobookShelf's sign-in works with it
  private var account: String { username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

  private func key(ofServer server: String) -> String {
    let identity = [provider.type, server.lowercased(), account].joined(separator: "|")
    let hash = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    return Constants.UserDefaults.mediaServerPrefix + hash
  }

  // MARK: - Text

  /// Stands in for a removed server, everything else gone, so that the other devices hear of it
  static let removed = text(["removed": true]) ?? ""

  static func isRemoved(_ text: String?) -> Bool {
    text.map(fields)?["removed"] as? Bool == true
  }

  private static func canBeShared(_ url: URL) -> Bool {
    ["http", "https"].contains(url.scheme?.lowercased()) && url.host() != nil && url.user() == nil && url.password() == nil
  }

  private static func fields(_ text: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
  }

  private static func text(_ fields: [String: Any]) -> String? {
    (try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)).flatMap { String(data: $0, encoding: .utf8) }
  }
}

private extension ExternalResource.MediaServerProvider {
  /// Its name in the account's list and its keys, the same on every platform
  var type: String {
    switch self {
    case .jellyfin: "jellyfin"
    case .audiobookshelf: "audiobookshelf"
    }
  }

  init?(type: String) {
    switch type {
    case "jellyfin": self = .jellyfin
    case "audiobookshelf": self = .audiobookshelf
    default: return nil
    }
  }
}
