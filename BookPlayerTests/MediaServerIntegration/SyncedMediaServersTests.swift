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
      #"{"url":"https://books.example.com","name":"Attic","type":"audiobookshelf","headers":["X-Key"],"username":"gianni"}"#
    )
    await phone.sync()

    XCTAssertEqual(phone.synced.offered.map(\.name), ["Attic"])
    XCTAssertEqual(phone.synced.offered.first?.headerNames, ["X-Key"])

    // Its name there was given by the user. Signed in to here, it keeps it
    phone.signIn(abs(url: "https://books.example.com"))
    XCTAssertEqual(phone.names, ["Attic"], "on its connection too, at once")
    await phone.sync()
    XCTAssertEqual(api.values.map { $0["name"] as? String }, ["Attic"])
  }

  /// Every screen reads the connection's name
  func testAServerSignedInToOnBothDevicesIsRenamedOnBoth() async throws {
    let (phone, tablet) = (device(), device())
    for device in devices {
      device.signIn(jellyfin)
      device.signIn(jellyfin(url: "https://outside.example.com"))
      device.signIn(abs())
      await device.sync()
    }

    phone.rename(at: "https://outside.example.com", to: "Outside")
    await phone.sync()
    let writes = api.writes
    await tablet.sync()
    XCTAssertEqual(tablet.names, ["Home", "Outside", "Books"], "only that address")
    XCTAssertEqual(api.writes, writes, "the account told the tablet, not the other way round")

    // And back, an AudiobookShelf too
    tablet.rename(at: "https://outside.example.com", to: "Tunnel")
    tablet.rename(at: "http://192.168.1.10:13378", to: "Attic")
    await tablet.sync()
    await phone.sync()
    XCTAssertEqual(phone.names, ["Home", "Tunnel", "Attic"])
    XCTAssertEqual(phone.jellyfin.connections.first?.accessToken, "s3cret-token")

    // It's what the Keychain has, too
    phone.jellyfin.setup()
    phone.audiobookshelf.setup()
    XCTAssertEqual(phone.names, ["Home", "Tunnel", "Attic"])
  }

  /// What another device knows of it, or a later version of the app wrote, isn't this one's to drop
  func testARenameLeavesTheRestOfTheEntry() async throws {
    let phone = device()
    api.put(
      SyncedMediaServer(jellyfin).key,
      #"{"url":"https://media.example.com:8920/jf/","name":"Home","type":"jellyfin","username":"Gianni","stableId":"82F33A82","headers":["X-Key"],"later":1}"#
    )
    phone.had(jellyfin(serverId: nil, url: "https://media.example.com:8920/jf/"))
    await phone.sync()

    phone.rename(at: "https://media.example.com:8920/jf/", to: "Attic")
    await phone.sync()

    XCTAssertEqual(api.values, [[
      "type": "jellyfin", "name": "Attic", "named": true, "url": "https://media.example.com:8920/jf/", "username": "Gianni",
      "stableId": "82F33A82", "headers": ["X-Key"], "later": 1,
    ] as NSDictionary])
  }

  /// Jellyfin has a name of its own, in Docker a string of letters and digits. An Android phone could rename a server before
  /// this list existed: what it's called there doesn't change when an iPhone tells the account first
  func testAServersOwnNameDoesNotReplaceTheOneGiven() async {
    let (phone, tablet) = (device(), device())
    phone.signIn(jellyfin)
    await phone.sync()
    tablet.had(JellyfinConnectionData(
      serverId: "82F33A82", url: jellyfin.url, serverName: "Attic", userID: "u1", userName: "Gianni", accessToken: "t"
    ))
    await tablet.sync()
    XCTAssertEqual(tablet.names, ["Attic"])
    XCTAssertEqual(phone.names, ["Home"])

    // Given again, it reaches the others. A sign-in after it keeps it, and the mark
    tablet.rename(at: "https://media.example.com:8920/jf/", to: "Cellar")
    await tablet.sync()
    await phone.sync()
    XCTAssertEqual(phone.names, ["Cellar"])
    let third = device()
    await third.sync()
    third.signIn(jellyfin)
    await third.sync()
    XCTAssertEqual(third.names, ["Cellar"])
    XCTAssertEqual(api.values.map { $0["named"] as? Bool }, [true])
  }

  /// AudiobookShelf has no name, so its host stands in for one. "NAS" for http://nas is still what somebody typed
  func testTheHostInCapitalsIsAName() async {
    let (phone, tablet) = (device(), device())
    for device in devices {
      device.signIn(abs(url: "http://nas:13378", name: "nas"))
      await device.sync()
    }
    phone.rename(at: "http://nas:13378", to: "NAS")
    await phone.sync()
    await tablet.sync()
    XCTAssertEqual(tablet.names, ["NAS"])
  }

  /// A host only stands in for a name, and the account keeps the last one a device gave
  func testANameIsNotReplacedByWhatIsNotOneNorByAnOlderOne() async {
    let (phone, tablet) = (device(), device())
    phone.signIn(abs(name: "192.168.1.10"))
    await phone.sync()
    tablet.had(abs(name: "Attic"))
    await tablet.sync()
    XCTAssertEqual(tablet.names, ["Attic"])

    // Given while this device was offline: the pull that comes first still has the old one
    phone.rename(at: "http://192.168.1.10:13378", to: "Cellar")
    phone.synced.afterPull()
    XCTAssertEqual(phone.names, ["Cellar"])
    await phone.sync()
    await tablet.sync()
    XCTAssertEqual(tablet.names, ["Cellar"])
  }

  /// Pulled while CarPlay, Siri or the watch had the app open, with no screen to hear of it
  func testANamePulledWithoutTheIntegrationsCountsWhenTheyStart() async {
    let (phone, tablet) = (device(), device())
    for device in devices {
      device.signIn(jellyfin)
      await device.sync()
    }
    tablet.closeIntegrations()
    phone.rename(at: "https://media.example.com:8920/jf/", to: "Attic")
    await phone.sync()
    await tablet.sync()
    XCTAssertEqual(tablet.names, ["Home"])

    tablet.openIntegrations()
    XCTAssertEqual(tablet.names, ["Attic"])
  }

  /// Connection Details of a server that isn't the active one: it stays so, and what's shown follows
  func testConnectionDetailsNamesTheServerItShows() async throws {
    let phone = device()
    phone.signIn(jellyfin)
    phone.signIn(jellyfin(url: "https://outside.example.com"))
    let active = phone.jellyfin.connection?.id
    let other = try XCTUnwrap(phone.jellyfin.connections.first { $0.id != active })
    let details = JellyfinConnectionViewModel(connectionService: phone.jellyfin, mode: .viewDetails, connectionId: other.id)

    details.handleRenameAction("  \n")
    XCTAssertEqual(details.connectionShown?.name, "Home", "no server is left without a name")
    details.handleRenameAction(" Attic ")

    XCTAssertEqual(details.connectionShown?.name, "Attic")
    XCTAssertEqual(phone.jellyfin.connection?.id, active)
    XCTAssertEqual(phone.jellyfin.connections.filter { $0.serverName == "Attic" }.map(\.id), [other.id])

    // An AudiobookShelf server's, from inside its library
    phone.signIn(abs())
    AudiobookShelfConnectionViewModel(connectionService: phone.audiobookshelf, mode: .viewDetails).handleRenameAction("Cellar")
    XCTAssertEqual(phone.audiobookshelf.connections.map(\.serverName), ["Cellar"])
  }

  /// Its books carry the id. The question for it can fail while the sign-in works
  func testTheServersIdStaysWhenASignInDoesNotTellIt() async {
    let (phone, tablet) = (device(), device())
    phone.signIn(jellyfin)
    for device in [phone, tablet] { await device.sync() }
    tablet.signIn(jellyfin(serverId: nil, url: jellyfin.url.absoluteString))
    await tablet.sync()
    XCTAssertEqual(api.values.map { $0["stableId"] as? String }, ["82F33A82"])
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

  /// The upload can fail, and nothing sent it again until the next launch
  func testAChangeThatDidNotGoUpGoesWhenTheAppIsBack() async throws {
    let phone = device()
    await phone.sync()
    phone.signIn(abs())
    XCTAssertEqual(api.writes, 0)

    NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    // Sooner than the wait after a change ends (3 s), which would send it anyway
    for _ in 0..<20 where api.writes == 0 { try await Task.sleep(for: .milliseconds(50)) }
    XCTAssertEqual(api.values.map { $0["name"] as? String }, ["Books"])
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
    XCTAssertEqual(tablet.saved, [home])
    XCTAssertEqual(phone.synced.offered.map(\.name), ["Books"])
    XCTAssertEqual(updatedLater.synced.offered.map(\.name), ["Books"])
  }

  /// The usual way to fix a connection: the others hear of both at once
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

  private let home = "http://192.168.1.10:13378"
  private let new = "https://books.example.com"

  /// Both kinds of server, on two devices signed in to one at home
  private func forBothAtHome(_ steps: (Device, Device, (Device, String) -> Void) async -> Void) async {
    for signIn in [{ $0.signIn(self.jellyfin(url: $1)) }, { $0.signIn(self.abs(url: $1)) }] as [(Device, String) -> Void] {
      api.stored = [:]
      let (phone, tablet) = (device(), device())
      signIn(phone, home)
      for device in [phone, tablet] { await device.sync() }
      signIn(tablet, home)
      await tablet.sync()
      await steps(phone, tablet, signIn)
    }
  }

  /// Where a device ends up: signed in, or offered to sign in
  private func assertServers(_ device: Device, signedIn: [String], offered: [String], line: UInt = #line) {
    XCTAssertEqual(device.saved, signedIn, line: line)
    XCTAssertEqual(device.synced.offered.map(\.url.absoluteString), offered, line: line)
  }

  /// At home and outside: each address is there for every device, and works or not wherever that one is
  func testASecondAddressIsListedBesideTheFirst() async {
    await forBothAtHome { phone, tablet, signIn in
      signIn(phone, new)
      for device in [phone, tablet] { await device.sync() }
      assertServers(phone, signedIn: [home, new], offered: [])
      assertServers(tablet, signedIn: [home], offered: [new])

      // One of them goes, the other stays
      XCTAssertTrue(phone.removesEverywhere(at: new))
      phone.remove(at: new)
      for device in [phone, tablet] { await device.sync() }
      assertServers(phone, signedIn: [home], offered: [])
      assertServers(tablet, signedIn: [home], offered: [])
    }
  }

  /// The server moved. The other device follows, whichever came first and whether it was opened in between
  func testRemovingAnAddressAndAddingAnotherReachesTheOtherDevice() async {
    for removedFirst in [true, false] {
      for openedInBetween in [true, false] {
        await forBothAtHome { phone, tablet, signIn in
          let remove = {
            XCTAssertTrue(phone.removesEverywhere(at: self.home))
            phone.remove(at: self.home)
          }
          if removedFirst { remove() } else { signIn(phone, new) }
          if openedInBetween { for device in [phone, tablet] { await device.sync() } }
          if removedFirst { signIn(phone, new) } else { remove() }
          for device in [phone, tablet] { await device.sync() }

          assertServers(phone, signedIn: [new], offered: [])
          assertServers(tablet, signedIn: [], offered: [new])
        }
      }
    }
  }

  /// The dead address, cleared away on the device that didn't move with the server
  func testRemovingAnAddressLeavesTheOthersTheirs() async {
    await forBothAtHome { phone, tablet, signIn in
      signIn(phone, new)
      for device in [phone, tablet] { await device.sync() }
      tablet.remove(at: home)
      for device in [tablet, phone] { await device.sync() }
      assertServers(phone, signedIn: [new], offered: [])
      assertServers(tablet, signedIn: [], offered: [new])
    }
  }

  /// Set up again at its address, a server has new ids for its users: the old sign-in stays beside the new one
  func testRemovingTheSignInToAServerSetUpAgainKeepsTheNewOne() async {
    let (phone, tablet) = (device(), device())
    let old = abs(userId: "u-1")
    phone.signIn(old)
    phone.signIn(abs(userId: "u-2"))
    for device in [phone, tablet] { await device.sync() }
    tablet.signIn(abs(userId: "u-2"))

    phone.rename(at: home, to: "Attic")
    XCTAssertEqual(phone.names, ["Attic", "Attic"], "it's one server on the list, twice here")

    XCTAssertFalse(phone.removesEverywhere(at: home))
    phone.audiobookshelf.deleteConnection(id: old.id)
    for device in [phone, tablet] { await device.sync() }
    XCTAssertEqual(devices.map(\.saved), [[home], [home]])

    XCTAssertTrue(phone.removesEverywhere(at: home))
    phone.remove(at: home)
    for device in [phone, tablet] { await device.sync() }
    assertGone(devices)
  }

  /// One server at two addresses has one name, and one user: only then is the address shown
  func testTheAddressIsShownWhenTwoReadTheSame() async {
    let (phone, tablet) = (device(), device())
    let (atHome, outside) = (SyncedMediaServer(jellyfin(url: home)), SyncedMediaServer(jellyfin(url: new)))
    phone.signIn(jellyfin(url: home))
    phone.signIn(abs(name: "Home", userName: "Gianni"))
    XCTAssertNil(phone.synced.address(of: atHome))

    // As Quick Connect spells it
    tablet.signIn(JellyfinConnectionData(serverId: nil, url: URL(string: new)!, serverName: "Home", userID: "u1", userName: "gianni", accessToken: "t"))
    for device in [tablet, phone, tablet] { await device.sync() }
    for device in devices { XCTAssertEqual([atHome, outside].map(device.synced.address), [home, new]) }

    phone.synced.remove(phone.synced.offered[0])
    XCTAssertNil(phone.synced.address(of: atHome))
  }

  /// The question before a removal says a server's books stop playing
  func testAServerWithAnotherAddressIsTold() {
    let phone = device()
    let home = jellyfin(url: "http://192.168.1.10:8096")
    let books = abs(url: "http://192.168.1.10:13378")
    phone.signIn(home)
    phone.signIn(jellyfin(serverId: "another", url: "https://friend.example.com"))
    phone.signIn(books)
    XCTAssertFalse(phone.synced.hasAnotherAddress(SyncedMediaServer(home)))
    XCTAssertFalse(phone.synced.hasAnotherAddress(SyncedMediaServer(books)))

    phone.signIn(jellyfin(url: "https://jelly.example.com"))
    phone.signIn(abs(url: "https://abs.example.com"))
    XCTAssertTrue(phone.synced.hasAnotherAddress(SyncedMediaServer(home)))
    XCTAssertTrue(phone.synced.hasAnotherAddress(SyncedMediaServer(books)))
  }

  // MARK: - A book whose server isn't connected here

  func testABooksServerIsKnownByItsIdOrItsAddress() async {
    let (tablet, phone) = (device(), device())
    tablet.signIn(jellyfin(serverId: "other", url: "https://other.example.com"))
    tablet.signIn(jellyfin(url: "https://jelly.example.com"))
    tablet.signIn(abs(url: "https://home.example.com"))
    tablet.signIn(abs(url: "https://friend.example.com"))
    await tablet.sync()
    await phone.sync()

    func connects(_ provider: ExternalResource.MediaServerProvider, _ hostId: String) -> String? {
      phone.synced.serverToConnect(for: .init(provider: provider, hostId: hostId))?.url.absoluteString
    }
    XCTAssertEqual(connects(.jellyfin, "82f33a82"), "https://jelly.example.com")
    XCTAssertEqual(connects(.audiobookshelf, "https://friend.example.com"), "https://friend.example.com")
    XCTAssertNil(connects(.jellyfin, "unknown"))
    XCTAssertNil(connects(.audiobookshelf, "https://moved.example.com"), "either could be it")
  }

  /// It has most likely moved since the book was added. A Jellyfin book carries its server's id, so another one isn't it
  func testTheOnlyAudiobookShelfServerIsTheBooks() async {
    let (tablet, phone) = (device(), device())
    tablet.signIn(jellyfin)
    tablet.signIn(abs(url: "https://new.example.com"))
    await tablet.sync()
    await phone.sync()

    XCTAssertEqual(
      phone.synced.serverToConnect(for: .init(provider: .audiobookshelf, hostId: "https://old.example.com"))?.url.absoluteString,
      "https://new.example.com"
    )
    XCTAssertNil(phone.synced.serverToConnect(for: .init(provider: .jellyfin, hostId: "unknown")))
  }

  func testABookAloneTellsItsServersAddress() {
    let known = SyncedMediaServer(.init(provider: .audiobookshelf, hostId: "https://abs.example.com"))
    XCTAssertEqual(known?.url.absoluteString, "https://abs.example.com")
    XCTAssertEqual(known?.account, "")
    XCTAssertNil(SyncedMediaServer(.init(provider: .jellyfin, hostId: "82f33a82")), "an id isn't an address")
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

    // Nor over what the account knows of them
    api.stored = [:]
    let renamed = device()
    renamed.signIn(abs(name: "Attic"))
    await renamed.sync()
    let updatedLater = device()
    updatedLater.had(abs())
    await updatedLater.sync()
    XCTAssertEqual(api.values.map { $0["name"] as? String }, ["Attic"])
    let writes = api.writes
    let updatedLast = device()
    updatedLast.had(abs(headers: ["X-Old": "1"]))
    await updatedLast.sync()
    XCTAssertEqual(api.writes, writes)

    // Another person signs in on this phone, where the servers of the first stay
    phone.signOutOfBookPlayer()
    api.stored = [:]
    let removed = jellyfin(url: home)
    phone.had(removed)
    phone.had(jellyfin)
    phone.jellyfin.deleteConnection(id: removed.id)
    phone.account.access = .syncing
    await phone.sync()

    XCTAssertEqual(phone.saved.count, 2)
    XCTAssertEqual(api.stored.count, 0)
  }

  // MARK: - The contract with Android

  /// Pinned, as in Android's test: another key, and each platform lists the other's servers twice
  func testTheKeyIsTheHashOfTheAddressAndUsername() {
    let books = SyncedMediaServer(abs())
    XCTAssertEqual(books.key, "media_server:91b71192ebb720661a9316ad40fb4c2ed7de12391191adc6b632e30f9fde6f4d")
    XCTAssertEqual(SyncedMediaServer(jellyfin).key, "media_server:215347edabb7d297c5180a13b39ff2c98f9396d565fc592a65d837c0beda29f5")
    XCTAssertEqual(SyncedMediaServer(abs(url: "HTTP://192.168.1.10:13378/", userName: "Gianni ", userId: "another")).key, books.key)
    XCTAssertNotEqual(SyncedMediaServer(abs(userName: "ana")).key, books.key)
    XCTAssertNotEqual(SyncedMediaServer(jellyfin(url: home)).key, SyncedMediaServer(abs(userName: "Gianni")).key)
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

  var names: [String] { jellyfin.connections.map(\.serverName) + audiobookshelf.connections.map(\.serverName) }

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

  func rename(at url: String, to name: String) {
    jellyfin.connections.first { $0.url.absoluteString == url }.map { jellyfin.renameConnection(id: $0.id, to: name) }
    audiobookshelf.connections.first { $0.url.absoluteString == url }.map { audiobookshelf.renameConnection(id: $0.id, to: name) }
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
