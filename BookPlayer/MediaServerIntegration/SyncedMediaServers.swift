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
    // The same one can be there twice, once from a sign-in saved without its id: the one with it goes first
    var seen = saved
    return known.sorted { ($0.identity == nil ? 1 : 0, $0.key) < ($1.identity == nil ? 1 : 0, $1.key) }
      .filter { server in
        defer { seen.append(server) }
        return !seen.contains { $0.isSame(as: server) }
      }
      .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }

  /// Whether removing `server` takes it off the account's other devices: it does with a subscription, as the rest of the
  /// sync, unless it's also saved here at another address, or the account has it at one
  func removesEverywhere(_ server: SyncedMediaServer) -> Bool {
    accountService.hasSyncEnabled() && saved.filter { $0.isSame(as: server) }.count < 2 && !isElsewhere(server)
  }

  /// Signing out of BookPlayer empties the store without a word
  func reload() {
    known = store.mediaServers.values.compactMap(SyncedMediaServer.init(text:))
  }

  // MARK: - What happens here

  /// Signed out of BookPlayer too: whoever signs in to a server is most likely who signs in to BookPlayer here next, and
  /// they mean to have it, whatever their account says of it from before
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
    if let other = saved.first(where: { $0.isSame(as: server) }) {
      // Signed out, it stays out of the next account's list
      if accountService.getAccountId() != nil { put(other) }
      return
    }
    guard !isElsewhere(server) else { return }
    let stored = store.mediaServers
    let same = stored.filter { SyncedMediaServer(text: $0.value)?.isSame(as: server) == true }.keys
    // By its address too: a device can have it from a sign-in saved without its id, and the account not know of that one
    let keys = Set(same).union([server.key, server.addressKey])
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
    // They signed out as it ended: what's saved here isn't the next account's
    guard accountService.getAccountId() != nil else { return }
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

  /// The account has it at another address, from another device: the server moved, and clearing away the sign-in that no
  /// longer works here must leave the others theirs. It's offered here at that address next. Signed out of BookPlayer,
  /// the entry is this device's own
  private func isElsewhere(_ server: SyncedMediaServer) -> Bool {
    guard accountService.getAccountId() != nil else { return false }
    let stored = store.mediaServers[server.key].flatMap(SyncedMediaServer.init(text:))
    return stored.map { $0.url.canonicalDedupKey != server.url.canonicalDedupKey } ?? false
  }

  private func put(_ server: SyncedMediaServer) {
    let stored = store.mediaServers[server.key].flatMap(SyncedMediaServer.init(text:))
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
      // Not one added again: by now the account can have its id, and this connection only its address. Nor one that
      // isn't shared, added again or not, since the account can't tell
      return SyncedMediaServer.isRemoved(stored[server.key]) && !live.contains { $0.isSame(as: server) } && server.text() != nil
    }
    for connection in jellyfin.connections where isRemoved(connection) {
      jellyfin.dropConnection(id: connection.id)
    }
    for connection in audiobookshelf.connections where isRemoved(connection) {
      audiobookshelf.dropConnection(id: connection.id)
    }
  }
}

/// A server as the account's devices share it: `{"type", "name", "url", "username", "stableId", "userId",
/// "headers"}`, or `{"removed": true}`. Field by field, so that nothing secret comes along with a connection: no token,
/// and of the custom headers, often a proxy's passwords, only the names
struct SyncedMediaServer: Equatable, Identifiable {
  let provider: ExternalResource.MediaServerProvider
  let name: String
  let url: URL
  let username: String
  /// Jellyfin's id of the server
  let serverId: String?
  /// AudiobookShelf's id of the signed-in user: it has none for the server
  let userId: String?
  let headerNames: [String]

  var id: String { key }
  /// AudiobookShelf has no name for a server: its host stands in for one, and stays behind when the server moves
  var givenName: String? { name.isEmpty || name == url.host ? nil : name }
  var title: String { name.isEmpty ? url.absoluteString : name }

  init(_ connection: some SavedMediaServer) {
    provider = type(of: connection).provider
    name = connection.serverName
    url = connection.url
    username = connection.userName
    serverId = connection.serverId
    userId = provider == .audiobookshelf ? connection.userID : nil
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
    self.userId = fields["userId"] as? String
    self.headerNames = fields["headers"] as? [String] ?? []
  }

  /// Under another `name`, if given. Nil for an address saved with a password inside (`https://user:password@…`), which
  /// stays here
  func text(name given: String? = nil) -> String? {
    guard Self.canBeShared(url) else { return nil }
    var fields: [String: Any] = ["type": provider.type, "name": given ?? name, "url": url.absoluteString, "username": username]
    fields["stableId"] = serverId
    fields["userId"] = userId
    // The names that would be sent: one that wouldn't can be a whole header typed as its name
    let headers = headerNames.filter { CustomHeaderEntry(key: $0, value: "-").normalized != nil }
    if !headers.isEmpty { fields["headers"] = headers }
    return Self.text(fields)
  }

  // MARK: - Which server it is

  /// The same server and account on every device, Android's too, as a hash: a key can't hold what it's made of
  var key: String { identity.map(key(of:)) ?? addressKey }

  /// How a sign-in saved without its id is known
  var addressKey: String { key(of: "\(url.canonicalDedupKey)|\(account)") }

  /// What tells the account on that server from any other, wherever the server is reached from: Jellyfin's id of the
  /// server and the username, or AudiobookShelf's id of the user, a random one in the server's database. Nil for a
  /// sign-in saved before the app kept it
  var identity: String? {
    switch provider {
    case .jellyfin: serverId.map { "\($0)|\(account)" }
    case .audiobookshelf: userId
    }
  }

  func isSame(as other: SyncedMediaServer) -> Bool {
    guard provider == other.provider else { return false }
    if let identity, let otherIdentity = other.identity {
      return identity.caseInsensitiveCompare(otherIdentity) == .orderedSame
    }
    return addressKey == other.addressKey
  }

  /// Trimmed: keyboards add a space after a name, and AudiobookShelf's sign-in works with it
  private var account: String { username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

  private func key(of identity: String) -> String {
    let hash = SHA256.hash(data: Data("\(provider.type)|\(identity.lowercased())".utf8)).map { String(format: "%02x", $0) }.joined()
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
