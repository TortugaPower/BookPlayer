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
  private func makeItem(isBoundBook: Bool = false, chapterOffset: TimeInterval = 0) -> PlayableItem {
    PlayableItem(
      title: "book",
      author: "author",
      chapters: [
        makeChapter("Chapter 1", index: 1, start: 0),
        makeChapter("The end", index: 2, start: 3600, chapterOffset: chapterOffset),
      ],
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
    chapterOffset: TimeInterval = 0
  ) -> PlayableChapter {
    PlayableChapter(
      title: title,
      author: "author",
      start: start,
      duration: 3600,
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

  private func export(
    _ bookmarks: [SimpleBookmark],
    from item: PlayableItem,
    prefersChapterContext: Bool
  ) -> String {
    let file = BookmarksFileTransferable(
      currentItem: item,
      bookmarks: bookmarks,
      prefersChapterContext: prefersChapterContext
    )

    return String(decoding: file.parseBookmarksData(), as: UTF8.self)
  }

  func testBookTimes_countFromTheStartOfTheBook() {
    let contents = export(
      [makeBookmark(at: 65), makeBookmark(at: 3725, note: "a note")],
      from: makeItem(),
      prefersChapterContext: false
    )

    XCTAssertEqual(
      contents,
      """
      Chapter 1 / 00:01:05
      ----
      Chapter 2 – The end / 01:02:05
      Note: a note
      ----

      """
    )
  }

  func testChapterTimes_countFromTheStartOfTheChapter() {
    let contents = export(
      [makeBookmark(at: 65), makeBookmark(at: 3725, note: "a note")],
      from: makeItem(),
      prefersChapterContext: true
    )

    XCTAssertEqual(
      contents,
      """
      Chapter 1 / 00:01:05
      ----
      Chapter 2 – The end / 00:02:05
      Note: a note
      ----

      """
    )
  }

  func testVolume_exportsBothKindsOfTimes() {
    let item = makeItem(isBoundBook: true, chapterOffset: 1000)

    XCTAssertEqual(
      export([makeBookmark(at: 3725)], from: item, prefersChapterContext: false),
      "Chapter 2 / 01:02:05\nTitle: The end\n----\n"
    )
    XCTAssertEqual(
      export([makeBookmark(at: 3725)], from: item, prefersChapterContext: true),
      "Chapter 2 / 00:02:05\nTitle: The end\n----\n"
    )
  }

  func testBookmarkOutsideEveryChapter_isExportedWithTheBookTime() {
    for prefersChapterContext in [false, true] {
      XCTAssertEqual(
        export([makeBookmark(at: 7205)], from: makeItem(), prefersChapterContext: prefersChapterContext),
        "02:00:05\n----\n"
      )
    }
  }
}
