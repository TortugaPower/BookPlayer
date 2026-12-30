//
//  SyncedMediaServersTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

@testable import BookPlayer
@testable import BookPlayerKit
import RevenueCat
import XCTest

/// The account's list of media servers across its devices: each with its own Keychain and preferences, through the real
/// upload and pull, on one API. The Android app has the same tests (`SyncedMediaServersTest`)
@MainActor
final class SyncedMediaServersTests: XCTestCase {
  private var api: PreferencesAPIFake!
  private var devices: [Device] = []

  override func setUp() async throws {
    api = PreferencesAPIFake()
  }

  override func tearDown() async throws {
    devices.forEach { $0.tearDown() }
    devices = []
    api = nil
  }

  private func device(_ access: DeviceAccount.Access = .syncing) -> Device {
    let device = Device(api: api, access: access)
    devices.append(device)
    return device
  }

  private let jellyfin = JellyfinConnectionData(
    serverId: "82F33A82", url: URL(string: "https://media.example.com:8920/jf/")!, serverName: "Home", userID: "u1", userName: "Gianni",
    accessToken: "s3cret-token", customHeaders: ["CF-Access-Client-Secret": "s3cret-header", "CF-Access-Client-Id": "s3cret-id"]
  )

  private func jellyfin(id: String = UUID().uuidString, serverId: String? = "82F33A82", url: String) -> JellyfinConnectionData {
    JellyfinConnectionData(id: id, serverId: serverId, url: URL(string: url)!, serverName: "Home", userID: "u1", userName: "Gianni", accessToken: "t")
  }

  private func abs(
    id: String = UUID().uuidString,
    url: String = "http://192.168.1.10:13378",
    name: String = "Books",
    userName: String = "gianni",
    userId: String? = nil,
    headers: [String: String] = [:]
  ) -> AudiobookShelfConnectionData {
    AudiobookShelfConnectionData(
      id: id, url: URL(string: url)!, serverName: name, userID: userId ?? "u-\(userName)", userName: userName, apiToken: "abs-token",
      customHeaders: headers
    )
  }

  private func assertGone(_ devices: [Device], line: UInt = #line) {
    for device in devices {
      XCTAssertEqual(device.saved, [], line: line)
      XCTAssertEqual(device.synced.offered, [], line: line)
    }
  }

  // MARK: - Sharing

  func testServerReachesTheOtherDeviceWithEverythingButItsSecrets() async {
    let (phone, tablet) = (device(), device())

    phone.signIn(jellyfin)
    await phone.sync()
    await tablet.sync()

    XCTAssertFalse(api.log.contains("s3cret"), api.log)
    XCTAssertEqual(api.values, [[
      "type": "jellyfin", "name": "Home", "url": "https://media.example.com:8920/jf/", "username": "Gianni", "stableId": "82F33A82",
      "headers": ["CF-Access-Client-Id", "CF-Access-Client-Secret"],
    ] as NSDictionary])
    let offered = tablet.synced.offered
    XCTAssertEqual(offered.map(\.name), ["Home"])
    XCTAssertEqual(offered.first?.headerNames, ["CF-Access-Client-Id", "CF-Access-Client-Secret"])
    XCTAssertEqual(tablet.saved, [], "another device's sign-in is its own")
    XCTAssertEqual(phone.synced.offered, [], "signed in to here")

    let writes = api.writes
    tablet.signIn(jellyfin)
    await tablet.sync()
    XCTAssertEqual(tablet.synced.offered, [])
    XCTAssertEqual(api.writes, writes, "nothing the account doesn't know")
  }

  /// What an Android phone stores, its fields in the order the database gives them back
  func testReadsWhatAndroidWrites() async {
    let phone = device()
    api.put(
      SyncedMediaServer(abs(url: "https://books.example.com")).key,
      #"{"url":"https://books.example.com","name":"Attic","type":"audiobookshelf","headers":["X-Key"],"username":"gianni","userId":"U-GIANNI"}"#
    )
    await phone.sync()

    XCTAssertEqual(phone.synced.offered.map(\.name), ["Attic"])
    XCTAssertEqual(phone.synced.offered.first?.headerNames, ["X-Key"])

    // Its name there was given by the user. Signed in to here, it keeps it
    phone.signIn(abs(url: "https://books.example.com"))
    await phone.sync()
    XCTAssertEqual(api.values.map { $0["name"] as? String }, ["Attic"])
  }

  func testWhatCouldHoldAPasswordStaysHere() async {
    let phone = device()
    let withPassword = "https://gianni:hunter2@books.example.com"
    // Removed and added again, the account can't tell that it's back
    phone.signIn(abs(url: withPassword))
    phone.remove(at: withPassword)
    phone.signIn(abs(url: withPassword))
    await phone.sync()
    XCTAssertEqual(phone.saved, [withPassword])

    phone.remove(at: withPassword)
    phone.signIn(abs(headers: ["X-Api-Key: hunter2": "", "X-Api-Key": "hunter2"]))
    await phone.sync()

    XCTAssertFalse(api.log.contains("hunter2"), api.log)
    XCTAssertEqual(api.values.compactMap { $0["headers"] as? [String] }, [["X-Api-Key"]])
  }

  // MARK: - Removing

  func testRemovedOnOneDeviceItGoesFromAll() async {
    let (phone, tablet, offered) = (device(), device(), device())
    let onPhone = abs()
    phone.signIn(onPhone)
    for device in [phone, tablet, offered] { await device.sync() }
    tablet.signIn(abs())
    XCTAssertEqual(offered.synced.offered.count, 1)
    XCTAssertTrue(phone.synced.removesEverywhere(SyncedMediaServer(onPhone)))

    phone.audiobookshelf.deleteConnection(id: onPhone.id)
    await phone.sync()
    XCTAssertEqual(Set(api.values), [["removed": true]], "all that's left of it")
    for device in [tablet, offered] { await device.sync() }

    assertGone(devices)
  }

  /// CarPlay, Siri and the watch launch the app without its media servers: the pull is stored with nobody listening
  func testRemovalPulledWithoutTheIntegrationsCountsWhenTheyStart() async {
    let (phone, car) = (device(), device())
    let onPhone = abs()
    phone.signIn(onPhone)
    await phone.sync()
    await car.sync()
    car.signIn(abs())
    phone.audiobookshelf.deleteConnection(id: onPhone.id)
    await phone.sync()

    car.closeIntegrations()
    await car.preferences.bootstrap()
    XCTAssertEqual(car.saved.count, 1)
    car.openIntegrations()

    assertGone([car])
  }

  func testRemovedServerComesBackOnlyWhenItsAddedAgain() async {
    let (phone, tablet, updatedLater) = (device(), device(), device())
    let onPhone = abs()
    phone.signIn(onPhone)
    await phone.sync()
    await tablet.sync()
    let onTablet = abs()
    tablet.signIn(onTablet)
    // Signed in to before servers were synced
    updatedLater.had(abs())

    phone.audiobookshelf.deleteConnection(id: onPhone.id)
    await phone.sync()
    // Its session expired before it heard
    tablet.synced.didSave(onTablet)
    for device in [tablet, updatedLater, phone] { await device.sync() }
    assertGone(devices)

    tablet.signIn(abs())
    for device in [tablet, phone, updatedLater] { await device.sync() }
    XCTAssertEqual(tablet.saved, ["http://192.168.1.10:13378"])
    XCTAssertEqual(phone.synced.offered.map(\.name), ["Books"])
    XCTAssertEqual(updatedLater.synced.offered.map(\.name), ["Books"])
  }

  /// The usual way to fix a connection. The marks it left are still on the account when the others pull it all
  func testRemovedAndAddedAgainTheOthersStaySignedIn() async {
    let (phone, updated, back) = (device(), device(), device())
    phone.signIn(jellyfin)
    await phone.sync()
    updated.had(jellyfin)
    back.had(jellyfin)
    await back.sync()
    back.signOutOfBookPlayer()

    phone.jellyfin.deleteConnection(id: jellyfin.id)
    phone.signIn(jellyfin)
    await phone.sync()
    back.account.access = .syncing
    for device in [updated, back] { await device.sync() }

    XCTAssertEqual(devices.map(\.saved.count), [1, 1, 1])
  }

  /// It signed in before the server's id was kept (6.0.0), and its token never expires
  func testRemovedAndAddedAgainADeviceWithoutTheIdStaysSignedIn() async {
    let (phone, tablet) = (device(), device())
    let withoutId = jellyfin(serverId: nil, url: jellyfin.url.absoluteString)
    phone.had(withoutId)
    tablet.had(jellyfin(serverId: nil, url: jellyfin.url.absoluteString))
    for device in [phone, tablet] { await device.sync() }

    phone.jellyfin.deleteConnection(id: withoutId.id)
    phone.signIn(jellyfin)
    for device in [phone, tablet] { await device.sync() }
    XCTAssertEqual(devices.map(\.saved.count), [1, 1])

    phone.jellyfin.deleteConnection(id: jellyfin.id)
    for device in [phone, tablet] { await device.sync() }
    assertGone(devices)
  }

  /// As the question before it says. The account still has the server, so subscribed again it's offered here
  func testWithoutASubscriptionARemovalStaysOnTheDevice() async {
    let (phone, tablet) = (device(), device())
    let onPhone = abs()
    phone.signIn(onPhone)
    await phone.sync()
    await tablet.sync()
    tablet.signIn(abs())

    phone.account.access = .free
    XCTAssertFalse(phone.synced.removesEverywhere(SyncedMediaServer(onPhone)))
    phone.audiobookshelf.deleteConnection(id: onPhone.id)
    assertGone([phone])

    phone.account.access = .syncing
    for device in [phone, tablet] { await device.sync() }
    XCTAssertEqual(tablet.saved.count, 1)
    XCTAssertEqual(phone.synced.offered.map(\.name), ["Books"])
  }

  /// Added and removed before subscribing: the account's own entry, older than both, still counts
  func testNothingIsLeftOfAServerRemovedWithoutASubscription() async {
    let phone = device(.free)
    api.put(SyncedMediaServer(abs()).key, #"{"type":"audiobookshelf","url":"http://192.168.1.10:13378","username":"gianni","name":"Attic"}"#)
    let onPhone = abs()
    phone.signIn(onPhone)
    phone.audiobookshelf.deleteConnection(id: onPhone.id)

    phone.account.access = .syncing
    await phone.sync()
    XCTAssertEqual(phone.synced.offered.map(\.name), ["Attic"])
    XCTAssertEqual(api.writes, 0)
  }

  // MARK: - Which server is which

  /// It moved, or one address only works at home. AudiobookShelf has no id for the server, but it has one for the user
  func testAServerIsOneAtAnyAddress() async {
    let home = "http://192.168.1.10:13378"
    let away = "https://books.example.com"
    for signIn in [
      { ($0 as Device).signIn(self.jellyfin(url: $1)) }, { ($0 as Device).signIn(self.abs(url: $1)) },
    ] as [(Device, String) -> Void] {
      api.stored = [:]
      let (phone, tablet, new, updatedLater) = (device(), device(), device(), device())
      signIn(phone, home)
      for device in [phone, tablet] { await device.sync() }
      signIn(tablet, away)
      for device in [tablet, phone, new] { await device.sync() }
      XCTAssertEqual([phone, tablet, new].map(\.synced.offered.count), [0, 0, 1])
      XCTAssertEqual(new.synced.offered.first?.url.absoluteString, away, "the last one it was signed in to at")
      XCTAssertEqual(api.stored.count, 1)

      // Added there by hand too, then the one that no longer answers is cleared away
      signIn(phone, away)
      let onPhone = phone.saved
      XCTAssertFalse(phone.removesEverywhere(at: home))
      phone.remove(at: home)
      for device in [phone, tablet, new] { await device.sync() }
      XCTAssertEqual(onPhone.count, 2)
      XCTAssertEqual([phone, tablet].map(\.saved), [[away], [away]])

      signIn(updatedLater, home)
      XCTAssertTrue(phone.removesEverywhere(at: away))
      phone.remove(at: away)
      await phone.sync()
      for device in [tablet, new, updatedLater, phone] { await device.sync() }
      assertGone([phone, tablet, new])
    }
  }

  /// Signed in to again on one device, it's cleared away on the other, which hears of the new address that way
  func testClearingAwayTheAddressAServerLeftKeepsItOnTheOtherDevices() async throws {
    let home = "http://192.168.1.10:13378"
    let moved = "https://books.example.com"
    for signIn in [
      { ($0 as Device).signIn(self.jellyfin(url: $1)) }, { ($0 as Device).signIn(self.abs(url: $1)) },
    ] as [(Device, String) -> Void] {
      api.stored = [:]
      let (phone, tablet) = (device(), device())
      signIn(phone, home)
      for device in [phone, tablet] { await device.sync() }
      signIn(tablet, home)
      phone.remove(at: home)
      signIn(phone, moved)
      for device in [phone, tablet] { await device.sync() }

      XCTAssertEqual(tablet.saved, [home])
      XCTAssertFalse(tablet.removesEverywhere(at: home))
      tablet.remove(at: home)
      for device in [tablet, phone] { await device.sync() }
      XCTAssertEqual([phone, tablet].map(\.saved), [[moved], []])
      let offered = try XCTUnwrap(tablet.synced.offered.first)
      XCTAssertEqual(offered.url.absoluteString, moved)

      // From there it does go from both
      XCTAssertTrue(tablet.synced.removesEverywhere(offered))
      tablet.synced.remove(offered)
      for device in [tablet, phone] { await device.sync() }
      assertGone([phone, tablet])
    }
  }

  /// Home and outside here, and it moved again: the other device is signed in where it is now
  func testClearingAwayBothAddressesAServerLeftKeepsItOnTheOtherDevices() async {
    let (home, away, moved) = ("http://192.168.1.10:13378", "https://books.example.com", "https://new.example.com")
    for signIn in [
      { ($0 as Device).signIn(self.jellyfin(url: $1)) }, { ($0 as Device).signIn(self.abs(url: $1)) },
    ] as [(Device, String) -> Void] {
      api.stored = [:]
      let (phone, tablet) = (device(), device())
      signIn(phone, home)
      signIn(phone, away)
      await phone.sync()
      signIn(tablet, moved)
      for device in [tablet, phone] { await device.sync() }

      for url in [home, away] {
        XCTAssertFalse(phone.removesEverywhere(at: url))
        phone.remove(at: url)
        for device in [phone, tablet] { await device.sync() }
        XCTAssertEqual(api.values.map { $0["url"] as? String }, [moved])
      }
      XCTAssertEqual([phone, tablet].map(\.saved), [[], [moved]])
      XCTAssertEqual(phone.synced.offered.map(\.url.absoluteString), [moved])
    }
  }

  /// AudiobookShelf tells no name, so its host is one: not for the server at another address
  func testAHostIsNoNameForAnotherAddress() async {
    let (phone, tablet) = (device(), device())
    phone.signIn(abs(name: "192.168.1.10"))
    for device in [phone, tablet] { await device.sync() }
    tablet.signIn(abs(url: "https://books.example.com", name: "books.example.com"))
    for device in [tablet, phone] { await device.sync() }
    XCTAssertEqual(api.values.map { $0["name"] as? String }, ["books.example.com"])
  }

  /// A Jellyfin connection saved before 6.0.0 has no id: such a device knows the server by its address alone
  func testSignInWithoutTheServersIdIsTheSameServerAtTheSameAddress() async {
    let (old, tablet, new) = (device(), device(), device())
    let withoutId = jellyfin(serverId: nil, url: jellyfin.url.absoluteString)
    old.had(withoutId)
    await old.sync()
    tablet.had(jellyfin)
    for device in [tablet, old, new] { await device.sync() }
    XCTAssertEqual(devices.map(\.synced.offered.count), [0, 0, 1])
    XCTAssertEqual(new.synced.offered.first?.serverId, "82F33A82", "with the id, so its books find it")

    old.jellyfin.deleteConnection(id: withoutId.id)
    for device in [old, tablet, new] { await device.sync() }
    assertGone(devices)
  }

  /// Its app hasn't been updated yet, so the account never heard of that sign-in
  func testARemovalReachesASignInWithoutItsIdOnceItsDeviceUpdates() async {
    let (phone, updatedLater) = (device(), device())
    phone.signIn(jellyfin)
    await phone.sync()
    phone.jellyfin.deleteConnection(id: jellyfin.id)
    await phone.sync()

    updatedLater.had(jellyfin(serverId: nil, url: jellyfin.url.absoluteString))
    for device in [updatedLater, phone] { await device.sync() }
    assertGone(devices)
  }

  /// Android kept no id of the user before 1.2.0: such a sign-in is known by its address and username
  func testASignInWithoutTheUsersIdIsTheSameServerAtTheSameAddress() async {
    let (phone, new) = (device(), device())
    let withoutId = #"{"type":"audiobookshelf","url":"http://192.168.1.10:13378","username":"Gianni ","name":"Attic"}"#
    let key = SyncedMediaServer(text: withoutId)!.key
    api.put(key, withoutId)
    let onPhone = abs()
    await phone.sync()
    phone.signIn(onPhone)
    for device in [phone, new] { await device.sync() }
    XCTAssertNotEqual(key, SyncedMediaServer(onPhone).key)
    XCTAssertEqual(devices.map(\.synced.offered.count), [0, 1])
    XCTAssertEqual(new.synced.offered.first?.userId, "u-gianni")

    phone.audiobookshelf.deleteConnection(id: onPhone.id)
    for device in [phone, new] { await device.sync() }
    XCTAssertEqual(api.values, [["removed": true], ["removed": true]], "it reaches that Android phone")
    assertGone(devices)
  }

  /// Two servers can have been at one address, and each has a "gianni"
  func testAnotherServerAtTheSameAddressIsAnotherServer() async {
    let (phone, tablet) = (device(), device())
    let old = abs(userId: "u-1")
    phone.signIn(old)
    for device in [phone, tablet] { await device.sync() }
    tablet.signIn(abs(userId: "u-2"))
    for device in [tablet, phone] { await device.sync() }
    XCTAssertEqual(phone.synced.offered.map(\.userId), ["u-2"])

    phone.audiobookshelf.deleteConnection(id: old.id)
    for device in [phone, tablet] { await device.sync() }
    XCTAssertEqual(tablet.saved.count, 1)
  }

  func testAnotherAccountOnTheSameServerIsAnotherServer() async {
    let (phone, tablet) = (device(), device())
    let anas = abs(userName: "ana")
    phone.signIn(anas)
    await phone.sync()
    await tablet.sync()
    tablet.signIn(abs(userName: "Bruno"))
    XCTAssertEqual(tablet.synced.offered.map(\.username), ["ana"])

    await tablet.sync()
    phone.audiobookshelf.deleteConnection(id: anas.id)
    for device in [phone, tablet] { await device.sync() }
    XCTAssertEqual(tablet.saved.count, 1)
    XCTAssertEqual(phone.synced.offered.map(\.username), ["Bruno"])
  }

  // MARK: - Accounts

  /// The account isn't there to be changed: its other devices keep the server
  func testSignedOutARemovalStaysOnTheDevice() async {
    let (phone, tablet) = (device(), device())
    let onPhone = abs()
    phone.signIn(onPhone)
    await phone.sync()
    await tablet.sync()
    tablet.signIn(abs())

    phone.signOutOfBookPlayer()
    XCTAssertEqual(phone.saved.count, 1, "a sign-in is the device's")
    phone.audiobookshelf.deleteConnection(id: onPhone.id)
    phone.account.access = .syncing
    for device in [phone, tablet] { await device.sync() }

    XCTAssertEqual(tablet.saved.count, 1)
    XCTAssertEqual(phone.synced.offered.map(\.name), ["Books"])
  }

  /// Its answer comes once they have signed out: it isn't for whoever uses the phone next
  func testAPullThatOutlivesTheAccountLeavesNothing() async {
    let (tablet, phone) = (device(), device())
    tablet.signIn(abs())
    await tablet.sync()

    api.beforeAnswering = { await phone.signOutOfBookPlayer() }
    await phone.preferences.pullFromServer(force: true)
    phone.synced.reload()
    XCTAssertEqual(phone.synced.offered, [])
  }

  /// A new phone: the server is added first, then the account it was removed from once
  func testAServerSignedInToWhileSignedOutIsTheAccountsNext() async {
    let (old, new) = (device(), device(.signedOut))
    let before = abs()
    old.signIn(before)
    old.audiobookshelf.deleteConnection(id: before.id)
    await old.sync()

    new.signIn(abs())
    new.account.access = .syncing
    for device in [new, old] { await device.sync() }
    XCTAssertEqual(new.saved.count, 1)
    XCTAssertEqual(old.synced.offered.map(\.name), ["Books"])
  }

  /// Signed in to at two addresses, and removed at both, before signing in to BookPlayer
  func testAServerRemovedWhileSignedOutStaysRemoved() async {
    let phone = device(.signedOut)
    let away = "https://books.example.com"
    phone.signIn(abs())
    phone.signIn(abs(url: away))
    phone.remove(at: away)
    phone.remove(at: abs().url.absoluteString)
    assertGone([phone])

    phone.account.access = .syncing
    await phone.sync()
    assertGone([phone])
    XCTAssertEqual(api.writes, 0)
  }

  func testServersSavedBeforeGoUpOnceNeverToTheNextAccount() async {
    let phone = device()
    phone.had(abs())
    await phone.sync()
    XCTAssertEqual(api.stored.count, 1)

    // Nor over what the account knows: this one's address may only work at home
    api.stored = [:]
    let away = device()
    away.signIn(jellyfin)
    await away.sync()
    let atHome = device()
    atHome.had(jellyfin(url: "http://192.168.1.10:8096"))
    await atHome.sync()
    XCTAssertEqual(api.values.map { $0["url"] as? String }, [jellyfin.url.absoluteString])

    // Another person signs in on this phone, where the servers of the first stay
    phone.signOutOfBookPlayer()
    api.stored = [:]
    let home = jellyfin(url: "http://192.168.1.10:8096")
    phone.had(home)
    phone.had(jellyfin)
    phone.jellyfin.deleteConnection(id: home.id)
    phone.account.access = .syncing
    await phone.sync()

    XCTAssertEqual(phone.saved.count, 2)
    XCTAssertEqual(api.stored.count, 0)
  }

  // MARK: - The contract with Android

  /// Pinned, as in Android's test: another key, and each platform lists the other's servers twice
  func testTheKeyIsTheHashOfTheServersIdentity() {
    XCTAssertEqual(SyncedMediaServer(jellyfin).key, "media_server:682e2ba23d115c894a5ad0ae8f5b07152a2cadb1921f28f4e4d673cf4e99a0fb")
    let user = "108A9D33-10a4-47ee-bf33-6a9153913ab5"
    let onAbs = SyncedMediaServer(abs(userId: user))
    XCTAssertEqual(onAbs.key, "media_server:862f0018e495b02324c23b8ee3bb60af8ec9e9401d6d626c16d2d4731081dc5b")
    XCTAssertEqual(SyncedMediaServer(abs(url: "https://books.example.com", userName: "g", userId: user)).key, onAbs.key)
    // Saved without the user's id: by its address and username
    XCTAssertEqual(onAbs.addressKey, "media_server:91b71192ebb720661a9316ad40fb4c2ed7de12391191adc6b632e30f9fde6f4d")
    XCTAssertEqual(SyncedMediaServer(abs(url: "HTTP://192.168.1.10:13378/", userName: "Gianni ")).addressKey, onAbs.addressKey)
    XCTAssertNotEqual(SyncedMediaServer(abs(userName: "ana")).addressKey, onAbs.addressKey)
  }

  func testAPulledValueNobodyCanSignInWithIsRefused() {
    for text in [
      "", "{}", #"{"type":"plex","url":"https://plex.example.com"}"#, #"{"type":"jellyfin","url":"javascript:alert(1)"}"#,
      #"{"type":"jellyfin","url":["https://jf.example.com"]}"#, #"{"type":"jellyfin","url":"https://a:b@jf.example.com"}"#,
      #"{"removed":true}"#,
    ] {
      XCTAssertNil(SyncedMediaServer(text: text), text)
    }
    XCTAssertTrue(SyncedMediaServer.isRemoved(#"{"removed":true}"#))
    XCTAssertFalse(SyncedMediaServer.isRemoved(#"{"removed":"yes"}"#))
    XCTAssertFalse(SyncedMediaServer.isRemoved(nil))
  }
}

// MARK: - A device

@MainActor
private final class Device {
  let keychain = KeychainServiceMock()
  let account: DeviceAccount
  let preferences = PreferencesSyncService()
  let jellyfin: JellyfinConnectionService
  let audiobookshelf: AudiobookShelfConnectionService
  private(set) var synced: SyncedMediaServers!

  private let suiteName = "SyncedMediaServersTests.\(UUID().uuidString)"
  private let defaults: UserDefaults

  init(api: PreferencesAPIFake, access: DeviceAccount.Access) {
    account = DeviceAccount(access: access)
    defaults = UserDefaults(suiteName: suiteName)!
    preferences.setup(accountService: account, libraryService: LibraryServiceProtocolMock(), defaults: defaults, client: api)
    let http = NoHTTP()
    jellyfin = JellyfinConnectionService(keychainService: keychain)
    audiobookshelf = AudiobookShelfConnectionService(
      keychainService: keychain, httpClient: http, sessions: AudiobookShelfSessions(keychain: keychain, http: http), defaults: defaults
    )
    openIntegrations()
  }

  /// As `MainCoordinator` does with the main screen
  func openIntegrations() {
    jellyfin.setup()
    audiobookshelf.setup()
    synced = SyncedMediaServers(
      store: preferences, jellyfin: jellyfin, audiobookshelf: audiobookshelf, accountService: account, defaults: defaults
    )
  }

  func closeIntegrations() { synced = nil }

  var saved: [String] { (jellyfin.connections.map(\.url) + audiobookshelf.connections.map(\.url)).map(\.absoluteString) }

  /// Saved, and nothing said of it, as before servers were synced
  func had(_ connection: JellyfinConnectionData) {
    try? keychain.set(jellyfin.connections + [connection], key: .jellyfinConnection)
    jellyfin.setup()
  }

  func had(_ connection: AudiobookShelfConnectionData) {
    try? keychain.set(audiobookshelf.connections + [connection], key: .audiobookshelfConnection)
    audiobookshelf.setup()
  }

  func signIn(_ connection: JellyfinConnectionData) {
    had(connection)
    synced.didSave(connection)
  }

  func signIn(_ connection: AudiobookShelfConnectionData) {
    had(connection)
    synced.didSave(connection)
  }

  func removesEverywhere(at url: String) -> Bool {
    let servers = jellyfin.connections.map(SyncedMediaServer.init) + audiobookshelf.connections.map(SyncedMediaServer.init)
    return servers.first { $0.url.absoluteString == url }.map(synced.removesEverywhere) ?? false
  }

  func remove(at url: String) {
    jellyfin.connections.first { $0.url.absoluteString == url }.map { jellyfin.deleteConnection(id: $0.id) }
    audiobookshelf.connections.first { $0.url.absoluteString == url }.map { audiobookshelf.deleteConnection(id: $0.id) }
  }

  func signOutOfBookPlayer() {
    account.access = .signedOut
    preferences.handleLogout()
    synced.reload()
  }

  /// What waits goes up, with a pull before it as at a launch, and again for what the pull made
  func sync() async {
    for _ in 0..<2 {
      await preferences.bootstrap()
      // The integrations hear of the pull on the main queue
      await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }
  }

  func tearDown() {
    synced = nil
    preferences.handleLogout()
    defaults.removePersistentDomain(forName: suiteName)
  }
}

private struct NoHTTP: IntegrationHTTPClient {
  func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
  func redirectLocation(for request: URLRequest) async throws -> URL { throw URLError(.notConnectedToInternet) }
}

// MARK: - The account and its API

private final class DeviceAccount: AccountServiceProtocol {
  enum Access { case signedOut, free, syncing }

  var access: Access

  init(access: Access) { self.access = access }

  func hasSyncEnabled() -> Bool { access == .syncing }
  func getAccountId() -> String? { access == .signedOut ? nil : "u" }
  func hasAccount() -> Bool { access != .signedOut }

  func hasPlusAccess() -> Bool { false }
  func hasEverSubscribed() -> Bool { false }
  func getAccount() -> Account? { nil }
  func getAnonymousId() -> String? { nil }
  func createAccount(donationMade: Bool) -> Account { Account() }
  func updateAccount(from customerInfo: CustomerInfo) {}
  func updateAccount(id: String?, email: String?, donationMade: Bool?, hasSubscription: Bool?) {}
  func setDelegate(_ delegate: PurchasesDelegate) {}
  func loginIfUserExists(delegate: PurchasesDelegate) {}
  func login(with token: String) async throws -> Account? { nil }
  func loginWithTransferredCredentials(
    token: String, accountId: String, email: String, hasSubscription: Bool, donationMade: Bool
  ) async throws -> Account? { nil }
  func handlePasskeyLogin(response: PasskeyLoginResponse) async throws {}
  func getHardcodedSubscriptionOptions() -> [PricingModel] { [] }
  func getSubscriptionOptions() async throws -> [PricingModel] { [] }
  func getSecondOnboarding<T: Decodable>() async throws -> T { throw BookPlayerError.cancelledTask }
  func subscribe(option: PricingModel) async throws -> Bool { false }
  func subscribe(option: PricingOption) async throws -> Bool { false }
  func restorePurchases() async throws -> CustomerInfo { throw BookPlayerError.cancelledTask }
  func logout() throws {}
  func deleteAccount() async throws -> String { "" }
  func getAccessLevel() -> BookPlayerKit.AccessLevel { .free }
}

/// `/v1/user/preferences`: takes a batch, gives everything back by key, each with when it came. Used from the main actor,
/// one request at a time
private final class PreferencesAPIFake: NetworkClientProtocol, @unchecked Sendable {
  struct Entry {
    let value: String
    let updatedAt: String
  }

  var stored: [String: Entry] = [:]
  private(set) var writes = 0
  /// Everything ever sent
  private(set) var log = ""
  /// What happens while a pull waits for its answer
  var beforeAnswering: (() async -> Void)?

  var values: [NSDictionary] {
    stored.sorted { $0.key < $1.key }.compactMap {
      try? JSONSerialization.jsonObject(with: Data($0.value.value.utf8)) as? NSDictionary
    }
  }

  func put(_ key: String, _ value: String) {
    // Later than any change made before it, to the millisecond the API keeps
    usleep(2_000)
    stored[key] = Entry(value: value, updatedAt: Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    usleep(2_000)
  }

  func request<T: Decodable>(path: String, method: HTTPMethod, parameters: [String: Any]?) async throws -> T {
    XCTAssertEqual(path, "/v1/user/preferences")
    if method == .patch {
      for entry in parameters?["entries"] as? [[String: Any]] ?? [] {
        let key = try XCTUnwrap(entry["key"] as? String)
        XCTAssertNotNil(key.wholeMatch(of: /[a-z0-9_:.\-]{1,128}/.ignoresCase()), "the API takes no other keys: \(key)")
        let value = String(decoding: try JSONSerialization.data(withJSONObject: try XCTUnwrap(entry["value"])), as: UTF8.self)
        log += value
        writes += 1
        put(key, value)
      }
      return try JSONDecoder().decode(T.self, from: Data(#"{"success":true}"#.utf8))
    }
    XCTAssertEqual(method, .get, "a removal is a change, not a delete")
    await beforeAnswering?()
    let entries = stored.sorted { $0.key < $1.key }.map {
      #"{"key":"\#($0.key)","value":\#($0.value.value),"updated_at":"\#($0.value.updatedAt)"}"#
    }
    return try JSONDecoder().decode(T.self, from: Data(#"{"entries":[\#(entries.joined(separator: ","))]}"#.utf8))
  }

  func request<T: Decodable>(url: URL, method: HTTPMethod, parameters: [String: Any]?, useKeychain: Bool) async throws -> T {
    throw URLError(.unsupportedURL)
  }

  func upload(_ data: Data, remoteURL: URL) async throws {}
  func uploadTask(_ fileURL: URL, remoteURL: URL, taskDescription: String?, session: URLSession) async -> URLSessionTask {
    fatalError("not here")
  }
  func download(url: URL, taskDescription: String?, session: URLSession) async -> URLSessionTask { fatalError("not here") }
  func download(request: URLRequest, taskDescription: String?, session: URLSession) async -> URLSessionTask { fatalError("not here") }
  func download(resumeData: Data, taskDescription: String?, session: URLSession) -> URLSessionTask { fatalError("not here") }
}
