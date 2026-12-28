//
//  CarPlayBookmarkListTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

@testable import BookPlayer
@testable import BookPlayerKit
import CarPlay
import Combine
import XCTest

@MainActor
final class CarPlayBookmarkListTests: XCTestCase {
  private var playerManagerMock: PlayerManagerProtocolMock!
  private var libraryServiceMock: LibraryServiceProtocolMock!
  private var syncServiceMock: SyncServiceProtocolMock!
  /// What the library sends when it writes a book's bookmarks
  private var bookmarksUpdates: PassthroughSubject<String, Never>!
  /// What the library has saved for the book
  private var savedBookmarks: [SimpleBookmark] = []

  override func setUp() async throws {
    try await super.setUp()
    playerManagerMock = PlayerManagerProtocolMock()
    libraryServiceMock = LibraryServiceProtocolMock()
    syncServiceMock = SyncServiceProtocolMock()
    bookmarksUpdates = PassthroughSubject<String, Never>()
    libraryServiceMock.bookmarksUpdatePublisher = bookmarksUpdates.eraseToAnyPublisher()
    libraryServiceMock.getBookmarksOfRelativePathClosure = { [unowned self] type, _ in
      savedBookmarks.filter { $0.type == type }
    }
    loadBook(chapterStarts: [0, 1800.5])
  }

  @discardableResult
  private func loadBook(chapterStarts: [Double]) -> PlayableItem {
    let duration = 3600.0
    let ends = chapterStarts.dropFirst() + [duration]
    let item = PlayableItem(
      title: "title",
      author: "author",
      chapters: zip(chapterStarts, ends).enumerated().map { index, chapter in
        PlayableChapter(
          title: "Part \(index + 1)",
          author: "author",
          start: chapter.0,
          duration: chapter.1 - chapter.0,
          relativePath: "book.m4b",
          remoteURL: nil,
          externalURL: nil,
          index: Int16(index + 1)
        )
      },
      currentTime: 0,
      duration: duration,
      relativePath: "book.m4b",
      uuid: "uuid",
      parentFolder: nil,
      percentCompleted: 0,
      lastPlayDate: nil,
      isFinished: false,
      isBoundBook: false
    )
    playerManagerMock.currentItemPublisherReturnValue = Just(item).eraseToAnyPublisher()
    return item
  }

  private func makeModel() -> BookmarksViewModel {
    BookmarksViewModel(
      playerManager: playerManagerMock,
      libraryService: libraryServiceMock,
      syncService: syncServiceMock
    )
  }

  private func bookmark(_ type: BookmarkType, at time: Double, note: String? = nil) -> SimpleBookmark {
    SimpleBookmark(time: time, note: note, type: type, relativePath: "book.m4b", uuid: "uuid")
  }

  /// Each section's header and rows, as the car gets them
  private func content(of listTemplate: CPListTemplate) -> [[String?]] {
    listTemplate.sections.map { section in
      [section.header] + section.items.flatMap { [$0.text, ($0 as? CPListItem)?.detailText] }
    }
  }

  func testListenersBookmarksComeFirst_thenEveryAutomaticOne() {
    savedBookmarks = [
      bookmark(.play, at: 60, note: "play"),
      bookmark(.skip, at: 30, note: "skip"),
      bookmark(.sleep, at: 60, note: "sleep"),
      bookmark(.user, at: 1860, note: "a note"),
    ]
    let manager = CarPlayManager()

    let listTemplate = CPListTemplate(title: "title", sections: [])
    manager.showBookmarks(of: makeModel(), in: listTemplate)

    XCTAssertEqual(
      content(of: listTemplate),
      [
        ["bookmark_type_user_title".localized, "a note", "31:00 · Part 2 · 00:59"],
        [
          "bookmark_type_automatic_title".localized,
          "skip", "00:30 · Part 1 · 00:30",
          "play", "01:00 · Part 1 · 01:00",
          "sleep", "01:00 · Part 1 · 01:00",
        ],
      ]
    )
  }

  /// The car's bookmark button can't ask for a note, so its bookmarks never have one
  func testBookmarkWithoutANote_isTitledWithItsChapter() {
    savedBookmarks = [bookmark(.user, at: 1860), bookmark(.user, at: 1920, note: "")]
    let manager = CarPlayManager()

    let listTemplate = CPListTemplate(title: "title", sections: [])
    manager.showBookmarks(of: makeModel(), in: listTemplate)

    XCTAssertEqual(
      content(of: listTemplate),
      [["bookmark_type_user_title".localized, "Part 2 · 00:59", "31:00", "Part 2 · 01:59", "32:00"]]
    )
  }

  func testBookmarkWithoutANoteOrChapters_isTitledWithItsTime() {
    loadBook(chapterStarts: [0])
    savedBookmarks = [bookmark(.user, at: 1860), bookmark(.user, at: 1920, note: "a note")]
    let manager = CarPlayManager()

    let listTemplate = CPListTemplate(title: "title", sections: [])
    manager.showBookmarks(of: makeModel(), in: listTemplate)

    XCTAssertEqual(
      content(of: listTemplate),
      [["bookmark_type_user_title".localized, "31:00", nil, "a note", "32:00"]]
    )
  }

  /// A bookmark made as a chapter starts is saved rounded down, just before it
  func testPickingABookmark_opensItInItsChapter() throws {
    savedBookmarks = [bookmark(.user, at: 1800)]
    let manager = CarPlayManager()
    let listTemplate = CPListTemplate(title: "title", sections: [])
    manager.showBookmarks(of: makeModel(), in: listTemplate)
    let item = try XCTUnwrap(listTemplate.sections.first?.items.first as? CPListItem)
    var isCompleted = false

    item.handler?(item) { isCompleted = true }

    XCTAssertEqual(playerManagerMock.jumpToRecordBookmarkReceivedInvocations.map(\.time), [1800.51])
    XCTAssertEqual(playerManagerMock.jumpToRecordBookmarkReceivedInvocations.map(\.recordBookmark), [false])
    XCTAssertTrue(isCompleted)
  }

  private func waitForSections(of listTemplate: CPListTemplate) async throws {
    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline, listTemplate.sections.isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  func testBookmarkSavedWhileTheListIsOpen_showsUp() async throws {
    let manager = CarPlayManager()
    let listTemplate = CPListTemplate(title: "title", sections: [])
    manager.showBookmarks(of: makeModel(), in: listTemplate)
    XCTAssertTrue(listTemplate.sections.isEmpty)

    savedBookmarks = [bookmark(.user, at: 60, note: "a note")]
    bookmarksUpdates.send("book.m4b")

    try await waitForSections(of: listTemplate)
    XCTAssertEqual(
      content(of: listTemplate),
      [["bookmark_type_user_title".localized, "a note", "01:00 · Part 1 · 01:00"]]
    )
  }

  func testBookmarkMadeOnAnotherDevice_isFetchedAsTheListOpens() async throws {
    syncServiceMock.syncBookmarksListRelativePathReturnValue = [bookmark(.user, at: 60, note: "a note")]
    let manager = CarPlayManager()

    let listTemplate = CPListTemplate(title: "title", sections: [])
    manager.showBookmarks(of: makeModel(), in: listTemplate)

    try await waitForSections(of: listTemplate)
    XCTAssertEqual(syncServiceMock.syncBookmarksListRelativePathReceivedInvocations, ["book.m4b"])
    XCTAssertEqual(
      content(of: listTemplate),
      [["bookmark_type_user_title".localized, "a note", "01:00 · Part 1 · 01:00"]]
    )
  }

  /// Both lists share a screen, so the bookmarks stop updating it once it shows the chapters
  func testBookmarkSavedAfterSwappingToChapters_leavesTheChapters() async throws {
    let item = loadBook(chapterStarts: [0, 1800])
    let manager = CarPlayManager()
    let listTemplate = CPListTemplate(title: "title", sections: [])
    manager.showBookmarks(of: makeModel(), in: listTemplate)

    manager.showChapters(of: item, in: listTemplate)
    let chapters = content(of: listTemplate)
    savedBookmarks = [bookmark(.user, at: 60)]
    bookmarksUpdates.send("book.m4b")
    try await Task.sleep(for: .milliseconds(300))

    XCTAssertEqual(chapters.map(\.first), ["chapters_title".localized])
    XCTAssertEqual(chapters.first?.filter { $0?.hasPrefix("Part") == true }, ["Part 1", "Part 2"])
    XCTAssertEqual(content(of: listTemplate), chapters)
  }

  /// CarPlay drops a list when the driver leaves it, and its model goes with it
  func testClosedList_stopsListeningForBookmarks() {
    savedBookmarks = [bookmark(.user, at: 60)]
    let manager = CarPlayManager()
    var model: BookmarksViewModel? = makeModel()
    let isModelAlive = { [weak model] in model != nil }
    var listTemplate: CPListTemplate? = CPListTemplate(title: "title", sections: [])
    manager.showBookmarks(of: model!, in: listTemplate!)
    model = nil
    XCTAssertTrue(isModelAlive())

    withExtendedLifetime(listTemplate) {}
    autoreleasepool { listTemplate = nil }

    XCTAssertFalse(isModelAlive())
  }
}
