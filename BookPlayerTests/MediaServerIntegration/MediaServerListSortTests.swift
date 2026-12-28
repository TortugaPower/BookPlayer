//
//  MediaServerListSortTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import XCTest

@testable import BookPlayer
@testable import BookPlayerKit

/// Several lists of a media server are open at once (its tabs, a folder and its parent), and each loads its items in
/// pages. A list whose pages come in two sorts repeats some items and never shows others
@MainActor
final class MediaServerListSortTests: XCTestCase {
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
    return AudiobookShelfLibraryViewModel(
      source: .books(libraryID: "lib", filter: filter),
      connectionService: service,
      singleFileDownloadService: SingleFileDownloadService(networkClient: NetworkClient()),
      accountService: AccountService(),
      onImportConfirmed: { _ in },
      navigation: BPNavigation(),
      navigationTitle: "Books"
    )
  }

  /// Without a folder it never asks the server for anything
  private func makeJellyfinList() -> JellyfinLibraryViewModel {
    JellyfinLibraryViewModel(
      folderID: nil,
      connectionService: JellyfinConnectionService(keychainService: KeychainServiceMock()),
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
