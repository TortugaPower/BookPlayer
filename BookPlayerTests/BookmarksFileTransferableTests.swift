//
//  BookmarksFileTransferableTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

@testable import BookPlayer
@testable import BookPlayerKit
import XCTest

final class BookmarksFileTransferableTests: XCTestCase {
  private func makeItem(
    title: String = "book",
    chapters: [PlayableChapter],
    isBoundBook: Bool = false
  ) -> PlayableItem {
    PlayableItem(
      title: title,
      author: "author",
      chapters: chapters,
      currentTime: 0,
      duration: 7200,
      relativePath: "book.m4b",
      uuid: "uuid",
      parentFolder: nil,
      percentCompleted: 0,
      lastPlayDate: nil,
      isFinished: false,
      isBoundBook: isBoundBook
    )
  }

  private func makeChapter(
    _ title: String,
    index: Int16,
    start: TimeInterval,
    duration: TimeInterval = 3600,
    chapterOffset: TimeInterval = 0
  ) -> PlayableChapter {
    PlayableChapter(
      title: title,
      author: "author",
      start: start,
      duration: duration,
      relativePath: "book.m4b",
      remoteURL: nil,
      externalURL: nil,
      index: index,
      chapterOffset: chapterOffset
    )
  }

  private func makeBookmark(at time: TimeInterval, note: String? = nil) -> SimpleBookmark {
    SimpleBookmark(time: time, note: note, type: .user, relativePath: "book.m4b", uuid: "uuid")
  }

  private func export(_ bookmarks: [SimpleBookmark], from item: PlayableItem) -> String {
    let file = BookmarksFileTransferable(currentItem: item, bookmarks: bookmarks)

    return String(decoding: file.parseBookmarksData(), as: UTF8.self)
  }

  func testSaveDialogName_hasNoSlashes() {
    let item = makeItem(title: "11/22/63", chapters: [makeChapter("Chapter 1", index: 1, start: 0)])
    let file = BookmarksFileTransferable(currentItem: item, bookmarks: [])

    XCTAssertEqual(file.saveDialogName, "Bookmarks 11-22-63")
  }

  /// Chapters keep their titles, whatever their place: "Chapter 1" often comes after the opening credits
  func testChapters_exportsTheTimesInTheBookAndInTheChapter() {
    let item = makeItem(chapters: [
      makeChapter("Opening Credits", index: 1, start: 0),
      makeChapter("Chapter 1", index: 2, start: 3600),
    ])

    XCTAssertEqual(
      export([makeBookmark(at: 65), makeBookmark(at: 3725, note: "a note")], from: item),
      """
      00:01:05 – Opening Credits (00:01:05)
      ----
      01:02:05 – Chapter 1 (00:02:05)
      Note: a note
      ----

      """
    )
  }

  func testUntitledChapter_exportsItsNumber() {
    let item = makeItem(chapters: [
      makeChapter("", index: 1, start: 0),
      makeChapter("", index: 2, start: 3600),
    ])

    XCTAssertEqual(export([makeBookmark(at: 3725)], from: item), "01:02:05 – Chapter 2 (00:02:05)\n----\n")
  }

  func testVolume_exportsTheTimeInTheChapterAndNotInItsFile() {
    let item = makeItem(
      chapters: [
        makeChapter("Intro", index: 1, start: 0, duration: 1000),
        makeChapter("The end", index: 2, start: 1000, duration: 6200, chapterOffset: 1000),
      ],
      isBoundBook: true
    )

    XCTAssertEqual(
      export([makeBookmark(at: 1125)], from: item),
      "00:18:45 – The end (00:02:05)\n----\n"
    )
  }

  func testBookWithoutChapters_exportsOnlyTheTimeInTheBook() {
    let item = makeItem(chapters: [makeChapter("book", index: 1, start: 0, duration: 7200)])

    XCTAssertEqual(export([makeBookmark(at: 65, note: "a note")], from: item), "00:01:05\nNote: a note\n----\n")
  }

  func testClearedNote_isLeftOut() {
    let item = makeItem(chapters: [makeChapter("book", index: 1, start: 0, duration: 7200)])

    XCTAssertEqual(export([makeBookmark(at: 65, note: "")], from: item), "00:01:05\n----\n")
  }

  func testBookmarkOutsideEveryChapter_exportsOnlyTheTimeInTheBook() {
    let item = makeItem(chapters: [
      makeChapter("Chapter 1", index: 1, start: 0),
      makeChapter("The end", index: 2, start: 3600),
    ])

    XCTAssertEqual(export([makeBookmark(at: 7205)], from: item), "02:00:05\n----\n")
  }

  /// Picking a chapter lands 0.1 s into it, and the bookmark made there is saved rounded down to the second
  func testBookmarkMadeAsAChapterStarts_belongsToThatChapter() {
    let item = makeItem(chapters: [
      makeChapter("Chapter 1", index: 1, start: 0, duration: 1800.5),
      makeChapter("The end", index: 2, start: 1800.5, duration: 5399.5),
    ])

    XCTAssertEqual(
      export([makeBookmark(at: 1799), makeBookmark(at: 1800), makeBookmark(at: 1801)], from: item),
      """
      00:29:59 – Chapter 1 (00:29:59)
      ----
      00:30:00 – The end (00:00:00)
      ----
      00:30:01 – The end (00:00:00)
      ----

      """
    )
  }
}
