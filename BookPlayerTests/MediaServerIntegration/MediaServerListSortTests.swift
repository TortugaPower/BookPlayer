//
//  MediaServerListSortTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import JellyfinAPI
import XCTest

@testable import BookPlayer
@testable import BookPlayerKit

/// Several lists of a media server are open at once (its tabs, a folder and its parent), and each loads its items in
/// pages. A list whose pages come in two sorts repeats some items and never shows others
@MainActor
final class MediaServerListSortTests: XCTestCase {
  /// The lists' services hold it weakly, as the app's do
  private var preferences: PreferencesSyncService?
  private var sortSuiteName = ""

  func testAudiobookShelfListsKeepTheirOwnSort() {
    forgetSavedSorts()
    let books = makeAudiobookShelfList()
    let narrator = makeAudiobookShelfList(filter: AudiobookShelfItemFilter(group: .narrators, value: "n", title: "n"))

    narrator.sortBy = .title

    XCTAssertEqual(books.sortBy, .recent)
    XCTAssertEqual(makeAudiobookShelfList().sortBy, .title, "a new list starts with the last one picked")
  }

  func testJellyfinListsKeepTheirOwnSort() {
    forgetSavedSorts()
    let parent = makeJellyfinList()
    let folder = makeJellyfinList()

    folder.sortBy = .recent

    XCTAssertEqual(parent.sortBy, .smart)
    XCTAssertEqual(makeJellyfinList().sortBy, .recent, "a new list starts with the last one picked")
  }

  func testAListOpensInTheSortItWasLeftIn() {
    forgetSavedSorts()
    rememberSorts()
    let narrator = AudiobookShelfItemFilter(group: .narrators, value: "n", title: "n")
    makeAudiobookShelfList().sortBy = .title
    makeAudiobookShelfList(filter: narrator).sortBy = .recent
    pickSort(.name, in: makeJellyfinList(folderID: "books"))
    pickSort(.recent, in: makeJellyfinList(folderID: "author"))

    XCTAssertEqual(makeAudiobookShelfList().sortBy, .title)
    XCTAssertEqual(makeAudiobookShelfList(filter: narrator).sortBy, .recent)
    XCTAssertEqual(makeJellyfinList(folderID: "books").sortBy, .name)
    XCTAssertEqual(makeJellyfinList(folderID: "author").sortBy, .recent)
    XCTAssertEqual(makeJellyfinList(folderID: "another").sortBy, .recent, "never sorted: the last one picked")
  }

  func testOpeningAListSavesNothing() {
    forgetSavedSorts()
    rememberSorts()
    makeAudiobookShelfList().sortBy = .title
    let saved = savedSorts()

    _ = makeAudiobookShelfList(filter: AudiobookShelfItemFilter(group: .authors, value: "a", title: "a"))
    _ = makeJellyfinList(folderID: "books")

    XCTAssertEqual(saved.count, 1)
    XCTAssertEqual(savedSorts(), saved)
    XCTAssertNil(UserDefaults.standard.string(forKey: Constants.UserDefaults.jellyfinLibraryLayoutSortBy))
  }

  /// Jellyfin makes a folder's id out of its path: two servers with the same folders have the same ids
  func testTwoJellyfinServersKeepTheirSortsApart() {
    forgetSavedSorts()
    rememberSorts()
    pickSort(.name, in: makeJellyfinList(folderID: "books", serverID: "home"))
    pickSort(.recent, in: makeJellyfinList(folderID: "books", serverID: "friend"))

    XCTAssertEqual(makeJellyfinList(folderID: "books", serverID: "home").sortBy, .name)
  }

  /// A connection saved before 6.0.0 has no server id: the server's items tell it
  func testAJellyfinConnectionWithoutAServerIDKeepsItsSorts() async throws {
    forgetSavedSorts()
    rememberSorts()
    let list = makeJellyfinList(folderID: "books", serverID: nil)
    list.connectionService.client = UserViewsStub.makeClient()
    _ = try await list.connectionService.fetchTopLevelItems()
    pickSort(.name, in: list)
    pickSort(.recent, in: makeJellyfinList(folderID: "another"))

    let signedInAgain = makeJellyfinList(folderID: "books", serverID: UserViewsStub.serverID)

    XCTAssertEqual(signedInAgain.sortBy, .name)
  }

  func testANarratorKeepsASortPerLibrary() {
    forgetSavedSorts()
    rememberSorts()
    let narrator = AudiobookShelfItemFilter(group: .narrators, value: "n", title: "n")
    makeAudiobookShelfList(libraryID: "fiction", filter: narrator).sortBy = .title
    makeAudiobookShelfList(libraryID: "essays", filter: narrator).sortBy = .recent

    XCTAssertEqual(makeAudiobookShelfList(libraryID: "fiction", filter: narrator).sortBy, .title)
  }

  func testEveryBookShowsAfterAnotherListsSortChanges() async throws {
    forgetSavedSorts()
    let books = makeAudiobookShelfList()
    books.fetchInitialItems()
    try await wait { books.items.count == 20 }

    makeAudiobookShelfList().sortBy = .title
    try await scrollToTheEnd(of: books)

    XCTAssertEqual(Set(books.items.map(\.id)).count, PagedLibraryStub.bookCount)
  }

  func testASortPickedWhileTheFirstPageLoadsRestartsIt() async throws {
    forgetSavedSorts()
    let books = makeAudiobookShelfList(http: PagedLibraryStub(unanswered: 1))
    books.fetchInitialItems()
    try await Task.sleep(for: .milliseconds(50))

    books.sortBy = .title
    try await wait { !books.items.isEmpty }
    try await scrollToTheEnd(of: books)

    XCTAssertEqual(books.items.map(\.title), books.items.map(\.title).sorted())
    XCTAssertEqual(Set(books.items.map(\.id)).count, PagedLibraryStub.bookCount)
    XCTAssertNil(books.error)
  }

  func testTheLastSortPickedWhileTheFirstPageLoadsWins() async throws {
    forgetSavedSorts()
    let books = makeAudiobookShelfList(http: PagedLibraryStub(unanswered: 2))
    books.fetchInitialItems()
    for sort in [AudiobookShelfLayout.SortBy.title, .recent] {
      try await Task.sleep(for: .milliseconds(50))
      books.sortBy = sort
    }
    try await wait { !books.items.isEmpty }
    try await scrollToTheEnd(of: books)

    let dates = books.items.compactMap(\.addedAt)
    XCTAssertEqual(dates, dates.sorted(by: >))
    XCTAssertEqual(Set(books.items.map(\.id)).count, PagedLibraryStub.bookCount)
  }

  func testLeavingAListWhileItLoadsIsNoError() async throws {
    let books = makeAudiobookShelfList(http: PagedLibraryStub(unanswered: 1))
    books.fetchInitialItems()
    try await Task.sleep(for: .milliseconds(50))

    books.cancelFetchItems()
    try await Task.sleep(for: .milliseconds(50))

    XCTAssertNil(books.error)
  }

  // MARK: - Helpers

  private func forgetSavedSorts() {
    for key in [
      Constants.UserDefaults.audiobookshelfLibraryLayoutSortBy,
      Constants.UserDefaults.jellyfinLibraryLayoutSortBy,
    ] {
      let saved = UserDefaults.standard.string(forKey: key)
      addTeardownBlock { UserDefaults.standard.set(saved, forKey: key) }
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  /// The real store, with preferences of its own
  private func rememberSorts() {
    let suiteName = "MediaServerListSortTests.\(UUID().uuidString)"
    addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
    let service = PreferencesSyncService()
    service.setup(
      accountService: AccountServiceMock(account: nil),
      libraryService: LibraryServiceProtocolMock(),
      defaults: UserDefaults(suiteName: suiteName)!,
      client: NetworkClientMock(mockedResponse: Empty())
    )
    preferences = service
    sortSuiteName = suiteName
  }

  private func savedSorts() -> [String: String] {
    let saved = UserDefaults.standard.persistentDomain(forName: sortSuiteName) ?? [:]
    return saved.filter { $0.key.hasPrefix(Constants.UserDefaults.mediaServerSortPrefix) }.compactMapValues { $0 as? String }
  }

  /// Without asking the server for the folder again
  private func pickSort(_ sort: JellyfinLayout.SortBy, in list: JellyfinLibraryViewModel) {
    list.sortBy = sort
    list.cancelFetchItems()
  }

  private func wait(until condition: () -> Bool) async throws {
    for _ in 0..<200 where !condition() {
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  private func scrollToTheEnd(of list: AudiobookShelfLibraryViewModel) async throws {
    while let last = list.items.last, list.items.count < PagedLibraryStub.bookCount {
      let shown = list.items.count
      list.fetchMoreItemsIfNeeded(currentItem: last)
      try await wait { list.items.count > shown }
      guard list.items.count > shown else { return XCTFail("the next page never came") }
    }
  }

  private func makeAudiobookShelfList(
    libraryID: String = "lib",
    filter: AudiobookShelfItemFilter? = nil,
    http: PagedLibraryStub = PagedLibraryStub()
  ) -> AudiobookShelfLibraryViewModel {
    let keychain = KeychainServiceMock()
    let service = AudiobookShelfConnectionService(
      keychainService: keychain,
      httpClient: http,
      sessions: AudiobookShelfSessions(keychain: keychain, http: http)
    )
    service.useConnection(
      AudiobookShelfConnectionData(
        url: URL(string: "https://abs.example.com")!,
        serverName: "ABS",
        userID: "u1",
        userName: "reader",
        apiToken: "t"
      )
    )
    service.sortStore = preferences
    return AudiobookShelfLibraryViewModel(
      source: .books(libraryID: libraryID, filter: filter),
      connectionService: service,
      singleFileDownloadService: SingleFileDownloadService(networkClient: NetworkClient()),
      accountService: AccountService(),
      onImportConfirmed: { _ in },
      navigation: BPNavigation(),
      navigationTitle: "Books"
    )
  }

  /// Without a folder it never asks the server for anything
  private func makeJellyfinList(folderID: String? = nil, serverID: String? = "server") -> JellyfinLibraryViewModel {
    let service = JellyfinConnectionService(keychainService: KeychainServiceMock())
    service.useConnection(
      JellyfinConnectionData(
        serverId: serverID,
        url: URL(string: "https://jellyfin.example.com")!,
        serverName: "Jellyfin",
        userID: "u1",
        userName: "reader",
        accessToken: "t"
      )
    )
    service.sortStore = preferences
    return JellyfinLibraryViewModel(
      folderID: folderID,
      connectionService: service,
      singleFileDownloadService: SingleFileDownloadService(networkClient: NetworkClient()),
      onImportConfirmed: { _ in },
      accountService: AccountService(),
      navigation: BPNavigation(),
      navigationTitle: "Books"
    )
  }
}

/// A library that answers page by page, in the sort it's asked for. By date is a different order than by title
private actor PagedLibraryStub: IntegrationHTTPClient {
  static let bookCount = 46
  /// How many requests to leave waiting, as a slow server does
  private var unanswered: Int

  init(unanswered: Int = 0) {
    self.unanswered = unanswered
  }

  func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    if unanswered > 0 {
      unanswered -= 1
      // As `URLSession` does when the request is cancelled
      do { try await Task.sleep(for: .seconds(60)) } catch { throw URLError(.cancelled) }
    }

    let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
    let books = (1...Self.bookCount).sorted {
      value("sort") == "addedAt" ? Self.date(of: $0) > Self.date(of: $1) : $0 < $1
    }
    let limit = Int(value("limit") ?? "") ?? 0
    let page = books.dropFirst((Int(value("page") ?? "") ?? 0) * limit).prefix(limit)
    let results = page.map { book in
      """
      {"id":"\(book)","libraryId":"lib","mediaType":"book","addedAt":\(Self.date(of: book)),\
      "media":{"metadata":{"title":"Book \(String(format: "%02d", book))"}}}
      """
    }
    return (
      Data(#"{"results":[\#(results.joined(separator: ","))],"total":\#(Self.bookCount)}"#.utf8),
      HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    )
  }

  func redirectLocation(for request: URLRequest) async throws -> URL {
    throw URLError(.unsupportedURL)
  }

  private static func date(of book: Int) -> Int { (book * 17) % 47 }
}

/// A Jellyfin server with one library
private final class UserViewsStub: URLProtocol {
  static let serverID = "home"

  static func makeClient() -> JellyfinClient {
    let session = URLSessionConfiguration.ephemeral
    session.protocolClasses = [UserViewsStub.self]
    return JellyfinClient(
      configuration: .init(
        url: URL(string: "https://jellyfin.example.com")!,
        client: "BookPlayer",
        deviceName: "iPhone",
        deviceID: "1",
        version: "1"
      ),
      sessionConfiguration: session
    )
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    let body = #"{"Items":[{"Id":"books","Name":"Books","ServerId":"\#(Self.serverID)"}],"TotalRecordCount":1}"#
    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: 200,
      httpVersion: nil,
      headerFields: ["Content-Type": "application/json"]
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
