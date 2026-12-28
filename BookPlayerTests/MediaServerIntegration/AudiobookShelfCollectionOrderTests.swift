//
//  AudiobookShelfCollectionOrderTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import XCTest

@testable import BookPlayer
@testable import BookPlayerKit

/// The server gives a collection's books in the order its owner arranged them, and that's how they show,
/// whatever sort is saved for the library's own lists
@MainActor
final class AudiobookShelfCollectionOrderTests: XCTestCase {
  func testACollectionShowsItsOwnOrder() async throws {
    let sortKey = Constants.UserDefaults.audiobookshelfLibraryLayoutSortBy
    let savedSort = UserDefaults.standard.object(forKey: sortKey)
    defer { UserDefaults.standard.set(savedSort, forKey: sortKey) }

    for sort in [AudiobookShelfLayout.SortBy.recent, .title] {
      UserDefaults.standard.set(sort.rawValue, forKey: sortKey)
      let sut = makeSUT(source: .collection(id: "up-next"))

      sut.fetchInitialItems()
      for _ in 0..<200 where sut.items.isEmpty && sut.error == nil {
        try await Task.sleep(for: .milliseconds(10))
      }

      XCTAssertNil(sut.error)
      XCTAssertEqual(sut.items.map(\.title), ["Micro", "Dune", "Walden"], sort.rawValue)
    }
  }

  func testOnlyTheLibrarysOwnListsOfferASort() {
    let series = AudiobookShelfItemFilter(group: .series, value: "mistborn", title: "Mistborn")
    XCTAssertFalse(makeSUT(source: .collection(id: "up-next")).showsSortPreferences)
    XCTAssertFalse(makeSUT(source: .books(libraryID: "lib", filter: series)).showsSortPreferences)
    XCTAssertTrue(makeSUT(source: .books(libraryID: "lib", filter: nil)).showsSortPreferences)
  }

  private func makeSUT(source: AudiobookShelfLibraryViewSource) -> AudiobookShelfLibraryViewModel {
    let keychain = KeychainServiceMock()
    let http = CollectionHTTPStub()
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
      source: source,
      connectionService: service,
      singleFileDownloadService: SingleFileDownloadService(networkClient: NetworkClient()),
      accountService: AccountService(),
      onImportConfirmed: { _ in },
      navigation: BPNavigation(),
      navigationTitle: "Up Next"
    )
  }
}

/// Answers with one collection, in an order that is neither by title nor by date
private final class CollectionHTTPStub: IntegrationHTTPClient {
  func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let books = [("Micro", 2), ("Dune", 1), ("Walden", 3)].map { title, date in
      """
      {"id":"\(title)","libraryId":"lib","mediaType":"book","addedAt":\(date),"updatedAt":\(date),\
      "media":{"metadata":{"title":"\(title)"}}}
      """
    }
    let body = #"{"id":"up-next","libraryId":"lib","name":"Up Next","books":[\#(books.joined(separator: ","))]}"#
    return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
  }

  func redirectLocation(for request: URLRequest) async throws -> URL {
    throw URLError(.unsupportedURL)
  }
}
