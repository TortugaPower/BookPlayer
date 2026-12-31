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

/// The account's media servers, the same list on each of its devices: one synced preference per address and username
/// (`media_server:<hash>`), with what a sign-in form needs, so another device only asks for the password. A contract
/// shared with the Android app (its `SyncedMediaServers`).
///
/// It says where the servers are, and never carries a sign-in: those are the connections in the Keychain, each device's
/// own. Of what's pulled, one takes only its name (a pulled address would get its token), and a removal takes it away.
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
    takeNames()
    pulls = store.pullCompleted
      .receive(on: DispatchQueue.main)
      .sink { [weak self] in
        MainActor.assumeIsolated { self?.afterPull() }
      }
  }

  // MARK: - What's shown

  /// The account's servers this device isn't signed in to
  var offered: [SyncedMediaServer] {
    let here = Set(saved.map(\.key))
    return known.filter { !here.contains($0.key) }.sorted {
      switch $0.name.localizedCaseInsensitiveCompare($1.name) {
      case .orderedSame: $0.url.absoluteString < $1.url.absoluteString
      case let order: order == .orderedAscending
      }
    }
  }

  /// The one to connect for a book whose server isn't signed in to here: the one with its server's id or at its address,
  /// or else the only AudiobookShelf one not signed in to here, which has probably moved since the book was added. As on Android
  func serverToConnect(for host: PlayableChapter.UnresolvedHost) -> SyncedMediaServer? {
    let servers = offered.filter { $0.provider == host.provider }
    return servers.first { $0.serverId != nil && $0.serverId?.lowercased() == host.hostId?.lowercased() }
      ?? servers.first { $0.url.canonicalDedupKey == host.hostId }
      ?? (host.provider == .audiobookshelf && servers.count == 1 ? servers[0] : nil)
  }

  /// `server`'s address, when another one on the list reads the same: a Jellyfin server at two of them has one name
  func address(of server: SyncedMediaServer) -> String? {
    (saved + offered).filter { $0.reads(as: server) }.count > 1 ? server.url.absoluteString : nil
  }

  /// Whether removing `server` takes it off the account's other devices: it does with a subscription, as the rest of the
  /// sync, unless it's here twice. A server set up again at its address knows its users by new ids, so signing in to it
  /// again leaves the sign-in to the old one beside it
  func removesEverywhere(_ server: SyncedMediaServer) -> Bool {
    accountService.hasSyncEnabled() && saved.filter { $0.key == server.key }.count < 2
  }

  /// Whether its books go on playing without `server`: it's signed in to at another of its addresses too
  func hasAnotherAddress(_ server: SyncedMediaServer) -> Bool {
    jellyfin.connections.contains {
      SyncedMediaServer($0).key == server.key && jellyfin.connections.candidates(at: $0.id).count > 1
    } || audiobookshelf.connections.contains {
      SyncedMediaServer($0).key == server.key && audiobookshelf.connections.candidates(at: $0.id).count > 1
    }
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
    takeNames()
  }

  /// Its name was given here, and says so. Only that changes: another device can know more of it
  func didRename(_ server: some SavedMediaServer) {
    let server = SyncedMediaServer(server)
    let stored = store.mediaServers[server.key].flatMap { SyncedMediaServer.isRemoved($0) ? nil : $0 }
    guard let text = (stored ?? server.text()).flatMap({ SyncedMediaServer.renamed($0, to: server.name) }) else { return }
    store.setMediaServer(text, forKey: server.key)
    reload()
    takeNames()
  }

  func didRemove(_ server: some SavedMediaServer) {
    remove(SyncedMediaServer(server))
  }

  /// Removes a server that isn't signed in to here any more, or never was, from the account and so its other devices
  /// (`afterPull`). Without sync the account isn't told: it still has the server
  func remove(_ server: SyncedMediaServer) {
    guard !saved.contains(where: { $0.key == server.key }) else { return }
    if !accountService.hasSyncEnabled() {
      store.forgetMediaServer(forKey: server.key)
    } else if !SyncedMediaServer.isRemoved(store.mediaServers[server.key]) {
      store.setMediaServer(SyncedMediaServer.removed, forKey: server.key)
    }
    reload()
  }

  /// Once all of a pull is stored: signs this device out of the servers removed on another one, and gives the others the
  /// names they got there. Then, once per install, the ones saved here before servers were synced go up. Once, or those an
  /// account leaves on the phone when it signs out would go to the next one's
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
    takeNames()
  }

  // MARK: - Private

  private var saved: [SyncedMediaServer] {
    jellyfin.connections.map(SyncedMediaServer.init) + audiobookshelf.connections.map(SyncedMediaServer.init)
  }

  private func put(_ server: SyncedMediaServer) {
    let stored = store.mediaServers[server.key].flatMap(SyncedMediaServer.init(text:))
    guard let text = server.text(knownAs: stored) else { return }
    // Nothing goes up when it's what's there already
    store.setMediaServer(text, forKey: server.key)
  }

  /// The ones signed in to here get the names somebody gave them on the account, so that every screen says those
  private func takeNames() {
    func name(of connection: some SavedMediaServer) -> String? {
      let key = SyncedMediaServer(connection).key
      return known.first { $0.key == key }?.nameGiven
    }
    for connection in jellyfin.connections {
      name(of: connection).map { jellyfin.takeName($0, forConnection: connection.id) }
    }
    for connection in audiobookshelf.connections {
      name(of: connection).map { audiobookshelf.takeName($0, forConnection: connection.id) }
    }
  }

  private func dropRemoved() {
    let stored = store.mediaServers
    func isRemoved(_ connection: some SavedMediaServer) -> Bool {
      let server = SyncedMediaServer(connection)
      // Not one that isn't shared: the account can't tell whether it was added again
      return SyncedMediaServer.isRemoved(stored[server.key]) && server.text() != nil
    }
    for connection in jellyfin.connections where isRemoved(connection) {
      jellyfin.dropConnection(id: connection.id)
    }
    for connection in audiobookshelf.connections where isRemoved(connection) {
      audiobookshelf.dropConnection(id: connection.id)
    }
  }
}

/// A server as the account's devices share it: `{"type", "name", "named", "url", "username", "stableId", "headers"}`, or
/// `{"removed": true}`. Field by field, so that nothing secret comes along with a connection: no token, and of the custom
/// headers, often a proxy's passwords, only the names
struct SyncedMediaServer: Equatable, Identifiable {
  let provider: ExternalResource.MediaServerProvider
  let name: String
  /// Marks a name somebody gave it
  private(set) var isNamed = false
  let url: URL
  let username: String
  /// Jellyfin's id of the server, which its books carry
  let serverId: String?
  let headerNames: [String]

  var id: String { key }
  /// AudiobookShelf has no name for a server: its host stands in for one, and stays behind when the server moves
  var givenName: String? { name.isEmpty || name == url.host ? nil : name }
  /// The name it has, when `address` is its own: signing in to it again can end at another server
  func givenName(at address: String) -> String? {
    URL(string: address)?.canonicalDedupKey == url.canonicalDedupKey ? givenName : nil
  }
  /// The name somebody gave it, which its other devices take. Jellyfin has one of its own, in Docker often a string of
  /// letters and digits, so theirs is marked. AudiobookShelf has none: whatever isn't its host was given
  var nameGiven: String? {
    if isNamed { return name.isEmpty ? nil : name }
    return provider == .audiobookshelf ? givenName : nil
  }
  var title: String { name.isEmpty ? url.absoluteString : name }

  func reads(as other: SyncedMediaServer) -> Bool {
    provider == other.provider && title == other.title && account == other.account
  }

  init(_ connection: some SavedMediaServer) {
    provider = type(of: connection).provider
    name = connection.serverName
    url = connection.url
    username = connection.userName
    serverId = connection.serverId
    headerNames = connection.customHeaders.keys.sorted()
  }

  /// What a book tells of its server. Nil when that isn't an address
  init?(_ host: PlayableChapter.UnresolvedHost) {
    guard let provider = host.provider, let url = host.address.flatMap(URL.init(string:)) else { return nil }

    self.provider = provider
    self.name = ""
    self.url = url
    self.username = ""
    self.serverId = nil
    self.headerNames = []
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
    self.headerNames = fields["headers"] as? [String] ?? []
    self.isNamed = fields["named"] as? Bool == true
  }

  /// With what's `known` of it on the account: a name given there is the user's, and Jellyfin doesn't always tell its id. Nil
  /// for an address saved with a password inside (`https://user:password@…`), which stays here
  func text(knownAs known: SyncedMediaServer? = nil) -> String? {
    guard Self.canBeShared(url) else { return nil }
    var fields: [String: Any] = [
      "type": provider.type, "name": known?.nameGiven ?? known?.givenName ?? name, "url": url.absoluteString, "username": username,
    ]
    if known?.isNamed == true { fields["named"] = true }
    fields["stableId"] = serverId ?? known?.serverId
    // The names that would be sent: one that wouldn't can be a whole header typed as its name
    let headers = headerNames.filter { CustomHeaderEntry(key: $0, value: "-").normalized != nil }
    if !headers.isEmpty { fields["headers"] = headers }
    return Self.text(fields)
  }

  // MARK: - Which server it is

  /// An address and who signs in there, the same on every device, Android's too. As a hash: a key can't hold what it's
  /// made of
  var key: String {
    let identity = "\(provider.type)|\(url.canonicalDedupKey)|\(account)".lowercased()
    let hash = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    return Constants.UserDefaults.mediaServerPrefix + hash
  }

  /// Trimmed: keyboards add a space after a name, and AudiobookShelf's sign-in works with it. In one case: Jellyfin's
  /// Quick Connect tells its own spelling
  var account: String { username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

  // MARK: - Text

  /// Stands in for a removed server, everything else gone, so that the other devices hear of it
  static let removed = text(["removed": true]) ?? ""

  /// An entry with the name somebody gave it, whatever else is in it
  static func renamed(_ text: String, to name: String) -> String? {
    Self.text(fields(text).merging(["name": name, "named": true]) { $1 })
  }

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
