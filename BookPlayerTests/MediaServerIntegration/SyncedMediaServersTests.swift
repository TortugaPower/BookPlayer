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
    userName: String = "gianni",
    headers: [String: String] = [:],
    oldAddresses: [String] = []
  ) -> AudiobookShelfConnectionData {
    AudiobookShelfConnectionData(
      id: id, url: URL(string: url)!, serverName: "Books", userID: "u-\(userName)", userName: userName, apiToken: "abs-token",
      customHeaders: headers, oldAddresses: oldAddresses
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
      #"{"url":"https://books.example.com","name":"Attic","type":"audiobookshelf","headers":["X-Key"],"username":"gianni","oldAddresses":["http://192.168.1.10:13378"]}"#
    )
    await phone.sync()

    XCTAssertEqual(phone.synced.offered.map(\.name), ["Attic"])
    XCTAssertEqual(phone.synced.offered.first?.addresses, ["http://192.168.1.10:13378", "https://books.example.com"])
    XCTAssertEqual(phone.synced.offered.first?.headerNames, ["X-Key"])

    // Its name there was given by the user. Signed in to here, it keeps it
    phone.signIn(abs(url: "https://books.example.com"))
    await phone.sync()
    XCTAssertEqual(api.values.map { $0["name"] as? String }, ["Attic"])
  }

  func testWhatCouldHoldAPasswordStaysHere() async {
    let phone = device()
    phone.signIn(abs(url: "https://gianni:hunter2@books.example.com"))
    phone.signIn(abs(headers: ["X-Api-Key: hunter2": "", "X-Api-Key": "hunter2"], oldAddresses: ["https://gianni:hunter2@books"]))
    await phone.sync()

    XCTAssertFalse(api.log.contains("hunter2"), api.log)
    XCTAssertEqual(api.values.map { $0["headers"] as? [String] }, [["X-Api-Key"]])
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
    XCTAssertEqual(api.values, [["removed": true]], "all that's left of it")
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

  /// A home address and one for outside, on one phone: taking one away isn't taking the server away
  func testRemovingOneOfAServersTwoAddressesKeepsTheOther() async {
    let (phone, tablet) = (device(), device())
    let home = jellyfin(url: "http://192.168.1.10:8096")
    phone.signIn(jellyfin)
    phone.signIn(home)
    await phone.sync()
    await tablet.sync()
    tablet.signIn(jellyfin)
    XCTAssertFalse(phone.synced.removesEverywhere(SyncedMediaServer(home)))

    phone.jellyfin.deleteConnection(id: home.id)
    for device in [phone, tablet] { await device.sync() }
    XCTAssertEqual(devices.map(\.saved), [[jellyfin.url.absoluteString], [jellyfin.url.absoluteString]])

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

  func testOneServerAtTwoAddressesIsOneByItsId() async {
    let (phone, tablet, new) = (device(), device(), device())
    phone.signIn(jellyfin)
    await phone.sync()
    await tablet.sync()
    tablet.signIn(jellyfin(url: "http://192.168.1.10:8096"))
    for device in [tablet, phone, new] { await device.sync() }
    XCTAssertEqual(devices.map(\.synced.offered.count), [0, 0, 1])

    phone.jellyfin.deleteConnection(id: jellyfin.id)
    for device in [phone, tablet, new] { await device.sync() }
    assertGone(devices)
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

  /// Home and away, and an old sign-in that knows the server by its home address alone
  func testEachAddressOfAServerWithAnIdStaysKnown() async {
    let (phone, tablet, old) = (device(), device(), device())
    phone.signIn(jellyfin(url: "http://192.168.1.10:8096"))
    for device in [phone, tablet] { await device.sync() }
    tablet.signIn(jellyfin)
    await tablet.sync()
    old.had(jellyfin(serverId: nil, url: "http://192.168.1.10:8096"))
    for device in [old, phone, tablet] { await device.sync() }
    XCTAssertEqual(devices.map(\.synced.offered.count), [0, 0, 0])

    tablet.jellyfin.deleteConnection(id: jellyfin.id)
    for device in [tablet, phone, old] { await device.sync() }
    assertGone(devices)
  }

  /// The keys come back in either order: the old address first for one name, the new one for the other
  func testServerThatMovedIsOfferedWhereItIsNow() async {
    for userName in ["bruno", "gianni"] {
      api.stored = [:]
      let (phone, tablet, new, updatedLater) = (device(), device(), device(), device())
      let before = abs(userName: userName)
      phone.signIn(before)
      await phone.sync()
      await tablet.sync()
      tablet.signIn(abs(userName: userName))
      updatedLater.had(abs(userName: userName))

      phone.audiobookshelf.dropConnection(id: before.id)
      let moved = abs(id: before.id, url: "https://books.example.com", userName: userName, oldAddresses: ["http://192.168.1.10:13378"])
      phone.signIn(moved)
      for device in [phone, tablet, new] { await device.sync() }
      XCTAssertEqual(tablet.saved.count, 1, "still good at the old address")
      XCTAssertEqual([phone, tablet, new].map(\.synced.offered.count), [0, 0, 1])
      XCTAssertEqual(new.synced.offered.first?.url.absoluteString, "https://books.example.com")

      phone.audiobookshelf.deleteConnection(id: moved.id)
      for device in [phone, tablet, new, updatedLater, phone] { await device.sync() }
      assertGone([phone, tablet, new, updatedLater])
    }
  }

  /// It hasn't synced since the server moved, so the account never had it at that address
  func testARemovalReachesADeviceAtTheAddressTheServerHad() async {
    let (phone, updatedLater) = (device(), device())
    let moved = abs(url: "https://books.example.com", oldAddresses: ["http://192.168.1.10:13378"])
    phone.signIn(moved)
    await phone.sync()
    updatedLater.had(abs())

    phone.audiobookshelf.deleteConnection(id: moved.id)
    for device in [phone, updatedLater, phone] { await device.sync() }
    assertGone(devices)
  }

  /// Added there by hand, that device never knew the address it had before. The account does
  func testADeviceThatOnlyKnowsTheNewAddressCountsTheOldOneToo() async {
    let (phone, tablet, new) = (device(), device(), device())
    let before = abs()
    phone.signIn(before)
    phone.audiobookshelf.dropConnection(id: before.id)
    phone.signIn(abs(id: before.id, url: "https://books.example.com", oldAddresses: ["http://192.168.1.10:13378"]))
    for device in [phone, tablet] { await device.sync() }

    let onTablet = abs(url: "https://books.example.com")
    tablet.signIn(onTablet)
    for device in [tablet, phone, new] { await device.sync() }
    XCTAssertEqual(devices.map(\.synced.offered.count), [0, 0, 1])
    XCTAssertEqual(new.synced.offered.first?.addresses, ["http://192.168.1.10:13378", "https://books.example.com"])

    XCTAssertTrue(tablet.synced.removesEverywhere(SyncedMediaServer(onTablet)))
    tablet.audiobookshelf.deleteConnection(id: onTablet.id)
    for device in [tablet, phone, new] { await device.sync() }
    assertGone(devices)
  }

  /// It moved, was added at its new address by hand, and the sign-in at the old one is cleared away
  func testClearingAwayTheOldAddressKeepsTheServer() async {
    let (phone, tablet) = (device(), device())
    let before = abs()
    phone.signIn(before)
    await phone.sync()
    let onTablet = abs()
    tablet.had(onTablet)
    await tablet.sync()
    phone.audiobookshelf.dropConnection(id: before.id)
    phone.signIn(abs(id: before.id, url: "https://books.example.com", oldAddresses: ["http://192.168.1.10:13378"]))
    for device in [phone, tablet] { await device.sync() }
    tablet.signIn(abs(url: "https://books.example.com"))
    for device in [tablet, phone, tablet] { await device.sync() }

    XCTAssertFalse(tablet.synced.removesEverywhere(SyncedMediaServer(onTablet)))
    tablet.audiobookshelf.deleteConnection(id: onTablet.id)
    for device in [tablet, phone] { await device.sync() }
    XCTAssertEqual(devices.map(\.saved), [["https://books.example.com"], ["https://books.example.com"]])
    XCTAssertEqual(devices.map(\.synced.offered.count), [0, 0])
  }

  /// Moved on one device, then again on another that hadn't known of the first time
  func testAServerThatMovedTwiceIsStillOne() async {
    for userName in ["bruno", "gianni", "ana"] {
      api.stored = [:]
      let (phone, tablet, new) = (device(), device(), device())
      let (home, name, last) = ("http://192.168.1.10:13378", "https://books.example.com", "https://abs.example.com")
      phone.signIn(abs(url: home, userName: userName))
      await phone.sync()
      phone.audiobookshelf.connections.forEach { phone.audiobookshelf.dropConnection(id: $0.id) }
      phone.signIn(abs(url: name, userName: userName, oldAddresses: [home]))
      for device in [phone, tablet] { await device.sync() }
      let onTablet = abs(url: last, userName: userName, oldAddresses: [name])
      tablet.signIn(onTablet)
      for device in [tablet, phone, new] { await device.sync() }
      XCTAssertEqual([phone, tablet, new].map(\.synced.offered.count), [0, 0, 1])
      XCTAssertEqual(new.synced.offered.first?.url.absoluteString, last)
      XCTAssertEqual(new.synced.offered.first.map { Set($0.addresses) }, [home, name, last], "books added at any of them find it")

      tablet.audiobookshelf.deleteConnection(id: onTablet.id)
      for device in [tablet, phone, new] { await device.sync() }
      assertGone([phone, tablet, new])
    }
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
  func testTheKeyIsTheHashOfTypeServerAndUsername() {
    XCTAssertEqual(SyncedMediaServer(jellyfin).key, "media_server:682e2ba23d115c894a5ad0ae8f5b07152a2cadb1921f28f4e4d673cf4e99a0fb")
    XCTAssertEqual(SyncedMediaServer(abs()).key, "media_server:91b71192ebb720661a9316ad40fb4c2ed7de12391191adc6b632e30f9fde6f4d")
    XCTAssertEqual(SyncedMediaServer(abs(url: "HTTP://192.168.1.10:13378/", userName: "Gianni ")).key, SyncedMediaServer(abs()).key)
    XCTAssertNotEqual(SyncedMediaServer(abs(userName: "ana")).key, SyncedMediaServer(abs()).key)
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
