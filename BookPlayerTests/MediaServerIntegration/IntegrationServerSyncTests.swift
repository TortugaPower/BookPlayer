//
//  IntegrationServerSyncTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Combine
import Security
import SwiftData
import XCTest

@testable import BookPlayer
@testable import BookPlayerKit

/// Keeping connected media servers on the BookPlayer API (`/v1/user/integrations`): what is
/// sent, how answers are read, and what the queue does with each failure.
final class IntegrationServerSyncTests: XCTestCase {
  private let jellyfinURL = URL(string: "https://jf.example.com:8096")!
  private let absURL = URL(string: "https://abs.example.com")!

  private func jellyfin(
    serverId: String? = "8f2a",
    userName: String = "reader",
    headers: [String: String] = [:]
  ) -> JellyfinConnectionData {
    JellyfinConnectionData(
      id: "jf",
      serverId: serverId,
      url: jellyfinURL,
      serverName: "Home",
      userID: "u1",
      userName: userName,
      accessToken: "secret-token",
      customHeaders: headers
    )
  }

  private func audiobookshelf(headers: [String: String] = [:]) -> AudiobookShelfConnectionData {
    AudiobookShelfConnectionData(
      id: "abs",
      url: absURL,
      serverName: "Shelf",
      userID: "u2",
      userName: "listener",
      apiToken: "secret-api-token",
      customHeaders: headers
    )
  }

  // MARK: - PUT

  func testSave_sendsEveryField() throws {
    let server = SavedIntegrationServer(
      uuid: "1b9d6bcd-bbfd-4b2d-9b5d-ab8dfbbd4bed",
      hostId: "8f2a",
      providerName: "jellyfin",
      url: "https://jf.example.com",
      port: 8096,
      username: "reader",
      headers: ["X-Api-Key": "k"]
    )

    let body = try sentBody(for: .save(server), method: .put)

    XCTAssertEqual(body["hostId"] as? String, "8f2a")
    XCTAssertEqual(body["providerName"] as? String, "jellyfin")
    XCTAssertEqual(body["url"] as? String, "https://jf.example.com")
    XCTAssertEqual(body["port"] as? Int, 8096)
    XCTAssertEqual(body["username"] as? String, "reader")
    XCTAssertEqual(body["headers"] as? [String: String], ["X-Api-Key": "k"])
    XCTAssertEqual(body["uuid"] as? String, "1b9d6bcd-bbfd-4b2d-9b5d-ab8dfbbd4bed")
    XCTAssertEqual(Set(body.keys), ["uuid", "hostId", "providerName", "url", "port", "username", "headers"])
  }

  /// A missing port or user travels as JSON null, not as an absent key or a string
  func testSave_sendsNullPortAndUsername_andEmptyHeaders() throws {
    let server = SavedIntegrationServer(
      hostId: "https://abs.example.com",
      providerName: "audiobookshelf",
      url: "https://abs.example.com",
      username: nil,
      headers: [:]
    )

    let body = try sentBody(for: .save(server), method: .put)

    XCTAssertTrue(body["port"] is NSNull)
    XCTAssertTrue(body["username"] is NSNull)
    XCTAssertEqual(body["headers"] as? [String: String], [:])
  }

  func testRemove_sendsOnlyTheHost() throws {
    let body = try sentBody(for: .remove(hostId: "8f2a"), method: .delete)

    XCTAssertEqual(body as NSDictionary, ["hostId": "8f2a"])
  }

  /// An address carrying a secret (a basic-auth user, a token in the query) goes without it
  func testSavedConnection_sendsItsAddressWithoutCredentials() {
    let connection = JellyfinConnectionData(
      serverId: "8f2a",
      url: URL(string: "https://user:pass@jf.example.com:8096/jellyfin?api_key=k#top")!,
      serverName: "Home",
      userID: "u1",
      userName: "reader",
      accessToken: "secret-token"
    )

    let server = SavedIntegrationServer(connection, providerName: "jellyfin", userName: "reader")

    XCTAssertEqual(server.url, "https://jf.example.com:8096/jellyfin")
  }

  /// The secret never leaves the device: what a saved connection sends has no token in it,
  /// under any key, and no header value: headers go by name only
  func testSavedConnection_sendsItsDetailsWithoutTheSecret() throws {
    let keychain = KeychainServiceMock()
    let connection = jellyfin(headers: ["CF-Access-Client-Id": "abc", "CF-Access-Client-Secret": "s3cret"])
    try keychain.set([connection], key: .jellyfinConnection)

    let request = try IntegrationServerSync.request(hostId: "8f2a", providerName: "jellyfin", keychain: keychain)

    guard case .save(let server) = request else { return XCTFail("expected a save, got \(request)") }
    XCTAssertEqual(server.hostId, "8f2a")
    XCTAssertEqual(server.url, jellyfinURL.absoluteString)
    XCTAssertNil(server.port, "the port is already in the URL")
    XCTAssertEqual(server.username, "reader")
    XCTAssertEqual(
      server.headers,
      ["CF-Access-Client-Id": "", "CF-Access-Client-Secret": ""],
      "names only"
    )

    let body = try JSONSerialization.data(
      withJSONObject: try XCTUnwrap(IntegrationServersAPI.save(server).parameters)
    )
    XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("secret-token"))
    XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("s3cret"))
    XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("abc"))
  }

  /// An AudiobookShelf server is saved under its address, as its books are
  func testAudiobookShelfConnection_isSavedUnderItsAddress() throws {
    let keychain = KeychainServiceMock()
    let connection = audiobookshelf()
    try keychain.set([connection], key: .audiobookshelfConnection)

    let request = try IntegrationServerSync.request(
      hostId: connection.stableHostId,
      providerName: "audiobookshelf",
      keychain: keychain
    )

    guard case .save(let server) = request else { return XCTFail("expected a save, got \(request)") }
    XCTAssertEqual(server.providerName, "audiobookshelf")
    XCTAssertEqual(server.username, "listener")
  }

  /// A connection saved by a dev build before 6.0.0 kept ABS's "server-settings" constant as its
  /// id: it's never read back, so the server is still saved under its address
  func testAudiobookShelfConnection_ignoresAStoredServerSettingsId() throws {
    let stored = Data(
      #"{"id":"abs","serverId":"server-settings","url":"https://abs.example.com:8443/","serverName":"Shelf","userID":"u2","userName":"listener","apiToken":"t"}"#
        .utf8
    )

    let connection = try JSONDecoder().decode(AudiobookShelfConnectionData.self, from: stored)

    XCTAssertNil(connection.serverId)
    XCTAssertEqual(connection.stableHostId, "https://abs.example.com:8443")
  }

  /// One server reads the same from every device, however its address was typed
  func testSavedConnection_sendsItsAddressWithoutATrailingSlash() {
    XCTAssertEqual(
      SavedIntegrationServer.uploadableURL(URL(string: "https://abs.example.com:8443/")!),
      "https://abs.example.com:8443"
    )
    XCTAssertEqual(
      SavedIntegrationServer.uploadableURL(URL(string: "https://abs.example.com/audiobookshelf/")!),
      "https://abs.example.com/audiobookshelf"
    )
  }

  /// Nothing left under the host by the time the task runs: the API forgets the server
  func testNoConnectionLeftUnderTheHost_removesIt() throws {
    let keychain = KeychainServiceMock()
    try keychain.set([jellyfin(serverId: "other")], key: .jellyfinConnection)

    XCTAssertEqual(
      try IntegrationServerSync.request(hostId: "8f2a", providerName: "jellyfin", keychain: keychain),
      .remove(hostId: "8f2a")
    )
  }

  /// A locked Keychain must retry, never read as "nothing saved" and remove the server
  func testUnreadableKeychain_throwsInsteadOfRemoving() {
    XCTAssertThrowsError(
      try IntegrationServerSync.request(hostId: "8f2a", providerName: "jellyfin", keychain: UnreadableKeychain())
    )
  }

  // MARK: - GET

  func testServers_decodeNullsAndEmptyHeaders() throws {
    let json = """
    { "integrations": [
      { "uuid": "1B9D6BCD-BBFD-4B2D-9B5D-AB8DFBBD4BED",
        "hostId": "8f2a", "providerName": "jellyfin", "url": "https://jf.example.com",
        "port": 8096, "username": "reader", "headers": { "X-Api-Key": "k" },
        "updatedAt": "2026-12-11T10:00:00.000Z" },
      { "hostId": "https://abs.example.com", "providerName": "audiobookshelf",
        "url": "https://abs.example.com", "port": null, "username": null, "headers": {},
        "updatedAt": "2026-12-11T10:00:00.000Z" }
    ] }
    """

    let response = try JSONDecoder().decode(SavedIntegrationServersResponse.self, from: Data(json.utf8))

    XCTAssertEqual(response.integrations, [
      SavedIntegrationServer(
        uuid: "1b9d6bcd-bbfd-4b2d-9b5d-ab8dfbbd4bed",
        hostId: "8f2a",
        providerName: "jellyfin",
        url: "https://jf.example.com",
        port: 8096,
        username: "reader",
        headers: ["X-Api-Key": "k"]
      ),
      SavedIntegrationServer(
        hostId: "https://abs.example.com",
        providerName: "audiobookshelf",
        url: "https://abs.example.com",
        port: nil,
        username: nil,
        headers: [:]
      ),
    ])
  }

  /// The form gets the port the API kept apart, but never a second one
  func testFormURL_addsTheSavedPortOnlyWhenTheURLHasNone() {
    func server(url: String, port: Int?) -> SavedIntegrationServer {
      SavedIntegrationServer(hostId: "h", providerName: "jellyfin", url: url, port: port, username: nil, headers: [:])
    }

    XCTAssertEqual(server(url: "https://jf.example.com", port: 8096).formURL, "https://jf.example.com:8096")
    XCTAssertEqual(server(url: "https://jf.example.com:8920", port: 8096).formURL, "https://jf.example.com:8920")
    XCTAssertEqual(server(url: "https://jf.example.com", port: nil).formURL, "https://jf.example.com")
  }

  func testSavedServers_anAPIWithoutTheRoute_hasNone() async throws {
    let servers = SavedIntegrationServers(client: ScriptedNetworkClient(answers: [.failure(BookPlayerError.routeNotFound)]))

    let all = try await servers.all()

    XCTAssertEqual(all, [])
  }

  /// A failed read is never "nothing saved": it throws, and the lookup falls back to the empty form
  func testSavedServers_aServerError_isNotAnEmptyList() async {
    let failure = BookPlayerError.networkError("Internal error")
    let servers = SavedIntegrationServers(client: ScriptedNetworkClient(answers: [.failure(failure), .failure(failure)]))

    do {
      _ = try await servers.all()
      XCTFail("a 500 must not read as no servers")
    } catch {}

    let host = PlayableChapter.UnresolvedHost(provider: .jellyfin, address: nil, hostId: "8f2a")
    let match = await servers.server(for: host)
    XCTAssertNil(match)
  }

  func testSavedServers_findTheBooksServerByHostAndProvider() async {
    let saved = [
      SavedIntegrationServer(hostId: "8F2A", providerName: "jellyfin", url: "https://jf.example.com", username: "reader", headers: [:]),
      SavedIntegrationServer(hostId: "8f2a", providerName: "audiobookshelf", url: "https://wrong.example.com", username: nil, headers: [:]),
    ]
    let servers = SavedIntegrationServers(client: ScriptedNetworkClient(answers: [.success(SavedIntegrationServersResponse(integrations: saved))]))

    let match = await servers.server(for: PlayableChapter.UnresolvedHost(provider: .jellyfin, address: nil, hostId: "8f2a"))

    XCTAssertEqual(match?.url, "https://jf.example.com", "same provider, host matched ignoring case")
  }

  /// A book imported before its Jellyfin server reported an id carries the server's address:
  /// it still finds the server, saved under its id, by that address
  func testSavedServers_findTheBooksServerByItsAddress() async {
    let saved = [
      SavedIntegrationServer(
        hostId: "de62232491f04dd8b7df28e951f4e825",
        providerName: "jellyfin",
        url: "http://192.168.100.157:8096",
        username: "reader",
        headers: [:]
      )
    ]
    let servers = SavedIntegrationServers(client: ScriptedNetworkClient(answers: [.success(SavedIntegrationServersResponse(integrations: saved))]))

    let match = await servers.server(
      for: PlayableChapter.UnresolvedHost(provider: .jellyfin, address: nil, hostId: "http://192.168.100.157:8096")
    )

    XCTAssertEqual(match?.hostId, "de62232491f04dd8b7df28e951f4e825")
  }

  /// The legacy "server-settings" entry names no server: it's never offered
  func testSavedServers_leaveOutTheLegacyAudiobookShelfEntry() async throws {
    let saved = [
      SavedIntegrationServer(hostId: "server-settings", providerName: "audiobookshelf", url: "https://abs.example.com/", username: nil, headers: [:]),
      SavedIntegrationServer(hostId: "https://abs.example.com", providerName: "audiobookshelf", url: "https://abs.example.com", username: nil, headers: [:]),
    ]
    let servers = SavedIntegrationServers(client: ScriptedNetworkClient(answers: [.success(SavedIntegrationServersResponse(integrations: saved))]))

    let all = try await servers.all()

    XCTAssertEqual(all.map(\.hostId), ["https://abs.example.com"])
  }

  // MARK: - The queued task

  func testTask_putsTheSavedServer() async throws {
    let keychain = KeychainServiceMock()
    let connection = jellyfin()
    try keychain.set([connection], key: .jellyfinConnection)
    let client = ScriptedNetworkClient(answers: [.success(SavedIntegrationServerResponse(integration: nil))])

    let operation = try await run(hostId: "8f2a", client: client, keychain: keychain)

    XCTAssertTrue(operation.didSucceed)
    XCTAssertEqual(client.requests.map { $0.method }, [.put])
    XCTAssertEqual(client.requests.first?.path, "/v1/user/integrations")
    XCTAssertEqual(client.requests.first?.parameters?["uuid"] as? String, connection.uuid)
  }

  // MARK: - The server's uuid

  /// Records the uuids `send` hands back to this device
  private actor Adoptions {
    var uuids = [(uuid: String, hostId: String, providerName: String)]()
    func add(_ uuid: String, _ hostId: String, _ providerName: String) { uuids.append((uuid, hostId, providerName)) }
  }

  private func savedServer(uuid: String) -> SavedIntegrationServer {
    SavedIntegrationServer(uuid: uuid, hostId: "8f2a", providerName: "jellyfin", url: "https://jf.example.com", username: "reader", headers: [:])
  }

  /// Another device saved the server first: the account keeps its uuid, and this device takes it
  func testSave_answeredWithAnotherUUID_adoptsIt() async throws {
    let stored = savedServer(uuid: "aaaaaaaa-0000-4000-8000-000000000000")
    let client = ScriptedNetworkClient(answers: [.success(SavedIntegrationServerResponse(integration: stored))])
    let adoptions = Adoptions()

    try await IntegrationServerSync.send(
      .save(savedServer(uuid: "bbbbbbbb-0000-4000-8000-000000000000")),
      client: client,
      adoptUUID: { await adoptions.add($0, $1, $2) }
    )

    let adopted = await adoptions.uuids
    XCTAssertEqual(adopted.map(\.uuid), ["aaaaaaaa-0000-4000-8000-000000000000"])
    XCTAssertEqual(adopted.first?.hostId, "8f2a")
    XCTAssertEqual(adopted.first?.providerName, "jellyfin")
  }

  /// The same uuid in another casing is the same uuid
  func testSave_answeredWithTheSameUUIDInCapitals_adoptsNothing() async throws {
    let stored = savedServer(uuid: "AAAAAAAA-0000-4000-8000-000000000000")
    let client = ScriptedNetworkClient(answers: [.success(SavedIntegrationServerResponse(integration: stored))])
    let adoptions = Adoptions()

    try await IntegrationServerSync.send(
      .save(savedServer(uuid: "aaaaaaaa-0000-4000-8000-000000000000")),
      client: client,
      adoptUUID: { await adoptions.add($0, $1, $2) }
    )

    let adopted = await adoptions.uuids
    XCTAssertTrue(adopted.isEmpty)
  }

  /// The uuid already names another of the user's servers: a new one is made here and the save
  /// goes again with it
  func testSave_uuidConflict_makesANewUUIDAndSendsAgain() async throws {
    let conflict = BookPlayerError.networkErrorWithCode(message: "uuid taken", code: "uuid_conflict", status: 409)
    let client = ScriptedNetworkClient(answers: [
      .failure(conflict),
      .success(SavedIntegrationServerResponse(integration: nil)),
    ])
    let adoptions = Adoptions()

    try await IntegrationServerSync.send(
      .save(savedServer(uuid: "bbbbbbbb-0000-4000-8000-000000000000")),
      client: client,
      adoptUUID: { await adoptions.add($0, $1, $2) }
    )

    let adopted = await adoptions.uuids
    XCTAssertEqual(adopted.count, 1)
    let renamed = try XCTUnwrap(adopted.first?.uuid)
    XCTAssertNotEqual(renamed, "bbbbbbbb-0000-4000-8000-000000000000")
    XCTAssertEqual(renamed, renamed.lowercased())
    XCTAssertEqual(client.requests.map { $0.method }, [.put, .put])
    XCTAssertEqual(client.requests.last?.parameters?["uuid"] as? String, renamed)
  }

  /// A connection saved before uuids existed gets one when it's read, marked so the store saves it
  func testAConnectionSavedWithoutAUUID_getsOneWhenRead() throws {
    let stored = Data(
      #"{"id":"jf","serverId":"8f2a","url":"https://jf.example.com","serverName":"Home","userID":"u1","userName":"reader","accessToken":"t"}"#
        .utf8
    )

    let connection = try JSONDecoder().decode(JellyfinConnectionData.self, from: stored)

    XCTAssertTrue(connection.uuidWasGenerated)
    XCTAssertEqual(connection.uuid, connection.uuid.lowercased())
    XCTAssertNotNil(UUID(uuidString: connection.uuid))
    let again = try JSONDecoder().decode(JellyfinConnectionData.self, from: JSONEncoder().encode(connection))
    XCTAssertEqual(again.uuid, connection.uuid)
    XCTAssertFalse(again.uuidWasGenerated)
  }

  func testTask_deletesAServerNoLongerSaved() async throws {
    let client = ScriptedNetworkClient(answers: [.success(BookPlayerKit.Empty())])

    let operation = try await run(hostId: "8f2a", client: client, keychain: KeychainServiceMock())

    XCTAssertTrue(operation.didSucceed)
    XCTAssertEqual(client.requests.map { $0.method }, [.delete])
    XCTAssertEqual(client.requests.first?.parameters as? [String: String], ["hostId": "8f2a"])
  }

  /// An API deployed before this feature answers its own 404: nothing to keep in step
  func testTask_anAPIWithoutTheRoute_finishes() async throws {
    let keychain = KeychainServiceMock()
    try keychain.set([jellyfin()], key: .jellyfinConnection)
    let client = ScriptedNetworkClient(answers: [.failure(BookPlayerError.routeNotFound)])

    let operation = try await run(hostId: "8f2a", client: client, keychain: keychain)

    XCTAssertTrue(operation.didSucceed)
  }

  /// A server error retries, and the connections on this device are left as they were
  func testTask_aServerError_retriesAndLeavesTheSavedServerAlone() async throws {
    let keychain = KeychainServiceMock()
    try keychain.set([jellyfin()], key: .jellyfinConnection)
    let saved = keychain.entries
    let client = ScriptedNetworkClient(answers: [.failure(BookPlayerError.networkError("Internal error"))])

    let operation = try await run(hostId: "8f2a", client: client, keychain: keychain)

    XCTAssertFalse(operation.didSucceed)
    XCTAssertEqual(
      SyncFailurePolicy.action(for: operation.error, jobType: .integrationServer, parkingEnabled: true),
      .retry
    )
    XCTAssertEqual(keychain.entries, saved)
  }

  /// The API refused the details as sent: no retry, no paused row
  func testTask_invalidRequest_isDropped() async throws {
    let keychain = KeychainServiceMock()
    try keychain.set([jellyfin()], key: .jellyfinConnection)
    let refused = BookPlayerError.networkErrorWithCode(message: "url must be a valid http(s) URL", code: "invalid_request", status: 422)
    let client = ScriptedNetworkClient(answers: [.failure(refused)])

    let operation = try await run(hostId: "8f2a", client: client, keychain: keychain)

    XCTAssertEqual(
      SyncFailurePolicy.action(for: operation.error, jobType: .integrationServer, parkingEnabled: true),
      .drop
    )
  }

  /// Any other coded refusal drops it too: parked, it would hold the library's pulls, and the
  /// account check sends again what the account is missing
  func testTask_anyOtherCodedRefusal_isDropped() {
    let refused = BookPlayerError.networkErrorWithCode(message: "Conflict", code: "conflict", status: 409)
    XCTAssertEqual(SyncFailurePolicy.action(for: refused, jobType: .integrationServer, parkingEnabled: true), .drop)
  }

  /// The account codes go through the account check, as on `/v1/library`
  func testTask_accountCodes_verifyTheAccount() {
    for (code, status) in [("not_subscribed", 400), ("tier_required", 403)] {
      let error = BookPlayerError.networkErrorWithCode(message: "", code: code, status: status)
      XCTAssertEqual(
        SyncFailurePolicy.action(for: error, jobType: .integrationServer, parkingEnabled: true),
        .verifyAccount
      )
    }
  }

  func testTask_lockedKeychain_retries() async throws {
    let client = ScriptedNetworkClient(answers: [])

    let operation = try await run(hostId: "8f2a", client: client, keychain: UnreadableKeychain())

    XCTAssertFalse(operation.didSucceed)
    XCTAssertTrue(client.requests.isEmpty, "nothing is sent, a removal least of all")
    XCTAssertEqual(
      SyncFailurePolicy.action(for: operation.error, jobType: .integrationServer, parkingEnabled: true),
      .retry
    )
  }

  // MARK: - Helpers

  private func sentBody(for endpoint: IntegrationServersAPI, method: HTTPMethod) throws -> [String: Any] {
    XCTAssertEqual(endpoint.method, method)
    XCTAssertEqual(endpoint.path, "/v1/user/integrations")
    let request = try NetworkClient(keychain: KeychainServiceMock()).buildURLRequest(
      path: endpoint.path,
      method: endpoint.method,
      parameters: endpoint.parameters
    )
    let body = try XCTUnwrap(request.httpBody)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
  }

  private func run(
    hostId: String,
    client: NetworkClientProtocol,
    keychain: KeychainServiceProtocol
  ) async throws -> LibraryItemSyncOperation {
    let operation = LibraryItemSyncOperation(
      client: client,
      task: SyncTask(
        id: "server",
        uuid: "",
        relativePath: "Jellyfin",
        jobType: .integrationServer,
        parameters: ["id": "server", "hostId": hostId, "providerName": "jellyfin"]
      ),
      canUploadFiles: true,
      keychain: keychain
    )

    let done = expectation(description: "finished")
    let observer = operation.observe(\.isFinished, options: [.initial, .new]) { op, _ in
      if op.isFinished { done.fulfill() }
    }
    operation.start()
    await fulfillment(of: [done], timeout: 3)
    observer.invalidate()
    return operation
  }
}

// MARK: - Queue storage

/// The task in the store: one per server waiting, and the store upgrade that adds it
final class IntegrationServerQueueTests: XCTestCase {
  private var repository: SyncQueueRepository!

  override func setUpWithError() throws {
    let container = try ModelContainer(
      for: Schema(versionedSchema: SchemaV4.self),
      configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
    )
    repository = SyncQueueRepository(tasksDataManager: TasksDataManager(container: container))
  }

  override func tearDown() {
    repository = nil
    super.tearDown()
  }

  /// The task reads the server's details when it runs, so a second change to the same server
  /// while one waits adds nothing
  func testChangesToOneServer_shareOneTask() async throws {
    let scheduler = SyncJobScheduler(tasksRepository: repository)

    await scheduler.scheduleIntegrationServerSync(hostId: "8f2a", providerName: "jellyfin")
    await scheduler.scheduleIntegrationServerSync(hostId: "8f2a", providerName: "jellyfin")
    await scheduler.scheduleIntegrationServerSync(hostId: "https://abs.example.com", providerName: "audiobookshelf")

    let tasks = await repository.getAllTasks()
    XCTAssertEqual(tasks.map(\.jobType), [.integrationServer, .integrationServer])
    XCTAssertEqual(tasks.map(\.queueKey), [TaskQueueKey.sync, TaskQueueKey.sync])
    XCTAssertEqual(tasks.map(\.relativePath), ["Jellyfin", "Audiobookshelf"])

    let params = await repository.getAllTasksWithParams(in: TaskQueueKey.sync).map(\.parameters)
    XCTAssertEqual(params.first?["hostId"] as? String, "8f2a")
    XCTAssertEqual(params.first?["providerName"] as? String, "jellyfin")
  }

  func testClearAll_removesTheTask() async throws {
    let scheduler = SyncJobScheduler(tasksRepository: repository)
    await scheduler.scheduleIntegrationServerSync(hostId: "8f2a", providerName: "jellyfin")

    try await repository.clearAll()

    let remaining = await repository.getAllTasks()
    XCTAssertTrue(remaining.isEmpty)
  }
}

// MARK: - Test doubles

/// Answers each request with the next scripted result, recording what was asked
private final class ScriptedNetworkClient: NetworkClientMock, @unchecked Sendable {
  enum Answer {
    case success(Decodable)
    case failure(Error)
  }

  private let lock = NSLock()
  private var answers: [Answer]

  init(answers: [Answer]) {
    self.answers = answers
    super.init(mockedResponse: BookPlayerKit.Empty())
  }

  override func request<T: Decodable>(path: String, method: HTTPMethod, parameters: [String: Any]?) async throws -> T {
    let answer: Answer? = lock.withLock { answers.isEmpty ? nil : answers.removeFirst() }
    switch answer {
    case .success(let value)?:
      // swiftlint:disable:next force_cast
      return value as! T
    case .failure(let error)?:
      throw error
    case nil:
      throw URLError(.notConnectedToInternet)
    }
  }
}

/// The Keychain before the first unlock: every read fails
private final class UnreadableKeychain: KeychainServiceProtocol, @unchecked Sendable {
  var valueUpdatedPublisher = PassthroughSubject<KeychainUpdateValue, Never>()

  private var locked: Error { NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed)) }

  func set(_ value: String, key: KeychainKeys) throws { throw locked }
  func set<T: Encodable>(_ value: T, key: KeychainKeys) throws { throw locked }
  func get(_ key: KeychainKeys) throws -> String? { throw locked }
  func get<T: Decodable>(_ key: KeychainKeys) throws -> T? { throw locked }
  func remove(_ key: KeychainKeys) throws { throw locked }
}

// MARK: - A route the API doesn't have

/// Express answers a route it doesn't have with its own HTML page, which used to surface as a
/// decoding error. It now reads as `routeNotFound`; the API's own coded 404s are unchanged
final class RouteNotFoundTests: XCTestCase {
  override func setUp() {
    super.setUp()
    URLProtocol.registerClass(CannedResponseProtocol.self)
  }

  override func tearDown() {
    URLProtocol.unregisterClass(CannedResponseProtocol.self)
    CannedResponseProtocol.answer = nil
    super.tearDown()
  }

  func testExpresssOwn404_isRouteNotFound() async {
    CannedResponseProtocol.answer = (404, Data("<!DOCTYPE html><pre>Cannot GET /v1/user/integrations</pre>".utf8))

    do {
      let _: SavedIntegrationServersResponse = try await NetworkClient(keychain: KeychainServiceMock())
        .request(path: "/v1/user/integrations", method: .get, parameters: nil)
      XCTFail("expected an error")
    } catch BookPlayerError.routeNotFound {
    } catch {
      XCTFail("expected routeNotFound, got \(error)")
    }
  }

  func testTheAPIsCoded404_staysCoded() async {
    CannedResponseProtocol.answer = (404, Data(#"{"message":"Item not found","error":"item_not_found"}"#.utf8))

    do {
      let _: BookPlayerKit.Empty = try await NetworkClient(keychain: KeychainServiceMock())
        .request(path: "/v1/library", method: .delete, parameters: ["uuid": "u"])
      XCTFail("expected an error")
    } catch BookPlayerError.networkErrorWithCode(_, let code, let status) {
      XCTAssertEqual(code, "item_not_found")
      XCTAssertEqual(status, 404)
    } catch {
      XCTFail("expected the coded error, got \(error)")
    }
  }
}

private final class CannedResponseProtocol: URLProtocol {
  nonisolated(unsafe) static var answer: (status: Int, body: Data)?

  override class func canInit(with request: URLRequest) -> Bool { answer != nil }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let answer = Self.answer, let url = request.url else { return }
    let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: answer.body)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
