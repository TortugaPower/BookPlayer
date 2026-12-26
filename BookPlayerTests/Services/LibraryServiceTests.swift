//
//  LibraryServiceTests.swift
//  BookPlayerTests
//
//  Created by Gianni Carlo on 11/21/21.
//  Copyright © 2021 BookPlayer LLC. All rights reserved.
//

import Foundation

@testable import BookPlayer
@testable import BookPlayerKit
import Combine
import UIKit
import XCTest

/// Main actor: the service's view context is a main-queue context. An async test runs off the main
/// thread otherwise, and its view-context reads and saves raced the main thread (the flaky
/// InsertBooksTests crashes; Core Data's concurrency checking traps on them). Subclasses inherit it.
@MainActor
class LibraryServiceTests: XCTestCase {
  // swiftlint:disable force_cast
  var sut: LibraryService!

  override func setUp() {
    DataTestUtils.clearFolderContents(url: DataManager.getProcessedFolderURL())
    let dataManager = DataManager(coreDataStack: CoreDataStack(testPath: "/dev/null"))
    let audioMetadataService = AudioMetadataService()
    self.sut = LibraryService()
    self.sut.setup(dataManager: dataManager, audioMetadataService: audioMetadataService)
    _ = self.sut.getLibrary()
  }

  /// Every item's path with its uuid, in path order (what a sync report and the Debug export list)
  func testFetchIdentifiersWithUuids_listsEveryItemInPathOrder() {
    let second = StubFactory.book(dataManager: self.sut.dataManager, title: "b-book", duration: 100)
    let first = StubFactory.book(dataManager: self.sut.dataManager, title: "a-book", duration: 100)
    let library = self.sut.getLibraryReference()
    library.addToItems(second)
    library.addToItems(first)
    self.sut.dataManager.saveContext()

    let identifiers = self.sut.fetchIdentifiersWithUuids()

    XCTAssertEqual(identifiers.map(\.relativePath), [first.relativePath, second.relativePath])
    XCTAssertEqual(identifiers.map(\.uuid), [first.uuid, second.uuid])
  }

  func testGetExistingLibrary() {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    let newLibrary = self.sut.getLibraryReference()
    newLibrary.addToItems(book)

    let loadedLibrary = self.sut.getLibrary()
    XCTAssert(!loadedLibrary.itemsArray.isEmpty)
  }

  func testGetEmptyLibraryLastItem() {
    let lastBook = sut.getLibraryLastItem()
    XCTAssert(lastBook == nil)
  }

  /// Opening a book makes it the library's last book without stamping it, or its folder, played: only a play
  /// does, so the date stays this device's last real play, which the play-time check compares with
  func testSettingTheLastBookDoesntStampItPlayed() throws {
    let book = StubFactory.book(dataManager: sut.dataManager, title: "opened-book", duration: 100)
    let folder = try StubFactory.folder(dataManager: sut.dataManager, title: "opened-folder")
    try sut.moveItems([LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid)], inside: folder.relativePath)
    let lastPlay = Date(timeIntervalSince1970: 1_000)
    book.lastPlayDate = lastPlay
    folder.lastPlayDate = nil
    sut.dataManager.saveContext()

    sut.setLibraryLastBook(with: book.relativePath)

    XCTAssertEqual(sut.getLibraryReference().lastPlayedItem?.relativePath, book.relativePath)
    XCTAssertEqual(book.lastPlayDate, lastPlay)
    XCTAssertNil(folder.lastPlayDate)
  }

  func testGetLibraryLastBook() {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    let newLibrary = self.sut.getLibraryReference()
    XCTAssert(newLibrary.lastPlayedItem == nil)
    newLibrary.lastPlayedItem = book
    newLibrary.addToItems(book)

    self.sut.dataManager.saveContext()

    let lastBook = sut.getLibraryLastItem()
    XCTAssert(lastBook?.relativePath == book.relativePath)
  }

  func testGetLibraryCurrentTheme() {
    XCTAssert(sut.getLibraryCurrentTheme() == nil)

    self.sut.setLibraryTheme(with: SimpleTheme.getDefaultTheme())

    let currentTheme = sut.getLibraryCurrentTheme()
    XCTAssert(currentTheme?.title == "Default / Dark")
  }

  func testCreateBook() async {
    let filename = "test-book.txt"
    let bookContents = "bookcontents".data(using: .utf8)!
    let processedFolder = DataManager.getProcessedFolderURL()

    // Add test file to Processed folder
    let fileUrl = DataTestUtils.generateTestFile(name: filename, contents: bookContents, destinationFolder: processedFolder)
    let newBook = await self.sut.createBook(from: fileUrl)
    XCTAssert(newBook.title == "test-book.txt")
    XCTAssert(newBook.relativePath == "test-book.txt")
  }

  func testGetItemWithIdentifier() {
    let nilBook = self.sut.getItem(with: "test-book1")
    XCTAssert(nilBook == nil)

    let testBook = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    self.sut.dataManager.saveContext()

    let book = self.sut.getItem(with: testBook.relativePath)
    XCTAssert(testBook.relativePath == book?.relativePath)
  }

  func testFindBookFileURL_noBookHasTheFileName_isNil() {
    XCTAssertNil(self.sut.findBookFileURL(matching: URL(string: "test/url")!))
  }

  /// The import asks with the incoming file's URL: only its file name counts, in any case
  func testFindBookFileURL_returnsWhereTheMatchingBooksFileGoes() {
    let book = StubFactory.book(dataManager: self.sut.dataManager, title: "test1-book", duration: 100)
    _ = StubFactory.book(dataManager: self.sut.dataManager, title: "test2-book", duration: 100)
    self.sut.dataManager.saveContext()

    let incomingURL = DataManager.getInboxFolderURL().appendingPathComponent("TEST1-BOOK.txt")

    XCTAssertEqual(self.sut.findBookFileURL(matching: incomingURL), book.fileURL)
  }

  /// A whole file name only, at the root or in a folder: `book.txt` isn't `mybook.txt`
  func testFindBookFileURL_matchesWholeFileNamesOnly() {
    _ = StubFactory.book(dataManager: self.sut.dataManager, title: "mybook", duration: 100)
    let nested = StubFactory.book(dataManager: self.sut.dataManager, title: "other", duration: 100)
    nested.relativePath = "folder/other.txt"
    self.sut.dataManager.saveContext()
    let inbox = DataManager.getInboxFolderURL()

    XCTAssertNil(self.sut.findBookFileURL(matching: inbox.appendingPathComponent("book.txt")))
    XCTAssertEqual(
      self.sut.findBookFileURL(matching: inbox.appendingPathComponent("OTHER.txt")),
      DataManager.getProcessedFolderURL().appendingPathComponent("folder/other.txt")
    )
  }

  /// The import asks from its own queue. The answer must not need the main thread, which this test holds
  func testFindBookFileURL_fromTheImportQueue_answersWithoutTheMainThread() {
    let book = StubFactory.book(dataManager: self.sut.dataManager, title: "test1-book", duration: 100)
    self.sut.dataManager.saveContext()
    let expectedURL = book.fileURL
    let incomingURL = DataManager.getInboxFolderURL().appendingPathComponent("test1-book.txt")
    let service = self.sut!
    let answered = expectation(description: "lookup answered off the main thread")
    var foundURL: URL?

    OperationQueue().addOperation {
      XCTAssertFalse(Thread.isMainThread)
      foundURL = service.findBookFileURL(matching: incomingURL)
      answered.fulfill()
    }

    wait(for: [answered], timeout: 5)
    XCTAssertEqual(foundURL, expectedURL)
  }

  func testFindEmptyOrderedBooks() {
    let books = self.sut.getLastPlayedItems(limit: 20)!
    XCTAssert(books.isEmpty)
  }

  func testFindOrderedBooks() {
    let book1 = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test1-book",
      duration: 100
    )
    book1.lastPlayDate = Date(timeIntervalSince1970: 1637636787)

    let book2 = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test2-book",
      duration: 100
    )
    book2.lastPlayDate = Date()

    self.sut.dataManager.saveContext()

    let books = self.sut.getLastPlayedItems(limit: 20)!
    XCTAssert(books.count == 2)
    let fetchedBook1 = books.first!
    XCTAssert(fetchedBook1.relativePath == book2.relativePath)
    let fetchedBook2 = books.last!
    XCTAssert(fetchedBook2.relativePath == book1.relativePath)
  }

  func testFindEmptyFolder() {
    let folder = self.sut.getItemReference(with: "test/url")
    XCTAssert(folder == nil)
  }

  func testFindFolder() {
    _ = try! StubFactory.folder(dataManager: self.sut.dataManager, title: "test1-folder")

    self.sut.dataManager.saveContext()

    let folder = self.sut.getItemReference(with: "test1-folder")
    XCTAssert(folder?.relativePath == "test1-folder")
  }

  func testHasNoLibraryLinked() {
    let book1 = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test1-book",
      duration: 100
    )
    XCTAssert(self.sut.hasLibraryLinked(item: book1) == false)
  }

  func testHasLibraryLinked() throws {
    let library = self.sut.getLibrary()

    let book1 = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test1-book",
      duration: 100
    )
    library.addToItems(book1)

    XCTAssert(self.sut.hasLibraryLinked(item: book1) == true)

    let folder1 = try! StubFactory.folder(
      dataManager: self.sut.dataManager,
      title: "test1-folder"
    )

    try sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid)], inside: folder1.relativePath)

    XCTAssert(self.sut.hasLibraryLinked(item: folder1) == false)
    XCTAssert(self.sut.hasLibraryLinked(item: book1) == false)

    try sut.moveItems([LibraryItemRef(relativePath: folder1.relativePath, uuid: folder1.uuid)], inside: nil)

    XCTAssert(self.sut.hasLibraryLinked(item: folder1) == true)
    XCTAssert(self.sut.hasLibraryLinked(item: book1) == true)

    let folder2 = try! StubFactory.folder(
      dataManager: self.sut.dataManager,
      title: "test2-folder",
      destinationFolder: DataManager.getProcessedFolderURL().appendingPathComponent(folder1.relativePath)
    )

    XCTAssert(self.sut.hasLibraryLinked(item: folder2) == false)

    try sut.moveItems([LibraryItemRef(relativePath: folder2.relativePath, uuid: folder2.uuid)], inside: folder1.relativePath)

    XCTAssert(self.sut.hasLibraryLinked(item: folder2) == true)
    XCTAssert(self.sut.hasLibraryLinked(item: book1) == true)
    XCTAssert(self.sut.hasLibraryLinked(item: folder1) == true)

    library.removeFromItems(folder1)
    self.sut.dataManager.saveContext()

    XCTAssert(self.sut.hasLibraryLinked(item: folder2) == false)
    XCTAssert(self.sut.hasLibraryLinked(item: book1) == false)
    XCTAssert(self.sut.hasLibraryLinked(item: folder1) == false)
  }

  func testNotRemovingFolderIfNeeded() {
    let library = self.sut.getLibrary()
    let folder1 = try! StubFactory.folder(
      dataManager: self.sut.dataManager,
      title: "test1-folder"
    )
    library.addToItems(folder1)

    let fileURL = DataManager.getProcessedFolderURL().appendingPathComponent("test1-folder")

    XCTAssert(FileManager.default.fileExists(atPath: fileURL.path))

    try! self.sut.removeFolderIfNeeded(
      DataManager.getProcessedFolderURL().appendingPathComponent("test1-folder")
    )

    XCTAssert(FileManager.default.fileExists(atPath: fileURL.path))
  }

  func testRemoveFolderIfNeeded() {
    _ = try! StubFactory.folder(
      dataManager: self.sut.dataManager,
      title: "test1-folder"
    )

    let fileURL = DataManager.getProcessedFolderURL().appendingPathComponent("test1-folder")

    XCTAssert(FileManager.default.fileExists(atPath: fileURL.path))

    try! self.sut.removeFolderIfNeeded(fileURL)

    XCTAssert(FileManager.default.fileExists(atPath: fileURL.path) == false)

    let library = self.sut.getLibrary()

    let book1 = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test1-book",
      duration: 100
    )
    library.addToItems(book1)

    let folder2 = try! StubFactory.folder(
      dataManager: self.sut.dataManager,
      title: "test2-folder"
    )
    folder2.addToItems(book1)
    library.addToItems(folder2)

    let nestedURL = DataManager.getProcessedFolderURL().appendingPathComponent(folder2.relativePath)

    let folder3 = try! StubFactory.folder(
      dataManager: self.sut.dataManager,
      title: "test3-folder",
      destinationFolder: nestedURL
    )
    folder2.addToItems(folder3)

    XCTAssert(FileManager.default.fileExists(atPath: nestedURL.path))
    try! self.sut.removeFolderIfNeeded(nestedURL)
    XCTAssert(FileManager.default.fileExists(atPath: nestedURL.path))
    folder2.library = nil
    try! self.sut.removeFolderIfNeeded(nestedURL)
    XCTAssert(FileManager.default.fileExists(atPath: nestedURL.path) == false)
  }

  func testCreateFolderInLibrary() {
    _ = try! self.sut.createFolder(with: "test-folder", inside: nil)
    let folder = self.sut.getItem(with: "test-folder") as! Folder

    let library = self.sut.getLibrary()

    XCTAssert(library.itemsArray.first?.relativePath == folder.relativePath)
    XCTAssert(folder.items?.count == 0)

    _ = try! self.sut.createFolder(with: "test-folder2", inside: nil)
    let folder2 = self.sut.getItem(with: "test-folder2") as! Folder

    XCTAssert(library.itemsArray.count == 2)
    XCTAssert(library.itemsArray.contains(where: { $0.relativePath == folder.relativePath}))
    XCTAssert(library.itemsArray.contains(where: { $0.relativePath == folder2.relativePath}))

    _ = try! self.sut.createFolder(with: "test-folder3", inside: nil)
    let folder3 = self.sut.getItem(with: "test-folder3") as! Folder

    XCTAssert(library.itemsArray.count == 3)
    XCTAssert(library.itemsArray.contains(where: { $0.relativePath == folder3.relativePath}))
  }

  func testCreateFolderInFolder() {
    _ = try! self.sut.createFolder(with: "test-folder", inside: nil)
    let folder = self.sut.getItem(with: "test-folder") as! Folder
    _ = try! self.sut.createFolder(with: "test-folder2", inside: "test-folder")
    let folder2 = self.sut.getItem(with: "test-folder/test-folder2") as! Folder

    XCTAssert(folder.items?.count == 1)
    XCTAssert((folder.items?.allObjects.first as? Folder)?.relativePath == folder2.relativePath)

    _ = try! self.sut.createFolder(with: "test-folder3", inside: "test-folder")
    let folder3 = self.sut.getItem(with: "test-folder/test-folder3") as! Folder

    XCTAssert(folder.items?.count == 2)

    XCTAssert((folder.items?.allObjects as? [BookPlayerKit.LibraryItem])?
      .contains(where: { $0.relativePath == folder3.relativePath}) ?? false)

    _ = try! self.sut.createFolder(with: "test-folder4", inside: "test-folder")
    let folder4 = self.sut.getItem(with: "test-folder/test-folder4") as! Folder

    XCTAssert(folder.items?.count == 3)
    XCTAssert((folder.items?.allObjects as? [BookPlayerKit.LibraryItem])?
      .contains(where: { $0.relativePath == folder4.relativePath}) ?? false)
  }

  func testFetchContents() {
    let folder = try! self.sut.createFolder(with: "test-folder", inside: nil)
    let folder2 = try! self.sut.createFolder(with: "test-folder2", inside: "test-folder")
    let folder3 = try! self.sut.createFolder(with: "test-folder3", inside: "test-folder")
    _ = try! self.sut.createFolder(with: "test-folder4", inside: "test-folder")

    let totalResults = self.sut.fetchContents(at: "test-folder", limit: nil, offset: nil)
    XCTAssert(totalResults?.count == 3)

    let partialResults1 = self.sut.fetchContents(at: "test-folder", limit: 1, offset: nil)
    XCTAssert(partialResults1?.count == 1)
    XCTAssert(partialResults1?[0].relativePath == folder2.relativePath)

    let partialResults2 = self.sut.fetchContents(at: "test-folder", limit: 1, offset: 1)
    XCTAssert(partialResults2?.count == 1)
    XCTAssert(partialResults2?[0].relativePath == folder3.relativePath)

    let folder5 = try! self.sut.createFolder(with: "test-folder5", inside: nil)
    _ = try! self.sut.createFolder(with: "test-folder6", inside: nil)

    let totalLibraryResults = self.sut.fetchContents(at: nil, limit: nil, offset: nil)
    XCTAssert(totalLibraryResults?.count == 3)

    let partialLibraryResults1 = self.sut.fetchContents(at: nil, limit: 1, offset: nil)
    XCTAssert(partialLibraryResults1?.count == 1)
    XCTAssert(partialLibraryResults1?[0].relativePath == folder.relativePath)

    let partialLibraryResults2 = self.sut.fetchContents(at: nil, limit: 1, offset: 1)
    XCTAssert(partialLibraryResults2?.count == 1)
    XCTAssert(partialLibraryResults2?[0].relativePath == folder5.relativePath)
  }

  func testMarkAsFinished() {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    XCTAssert(book.isFinished == false)
    self.sut.markAsFinished(flag: true, relativePath: book.relativePath)
    XCTAssert(book.isFinished == true)

    _ = try! self.sut.createFolder(with: "test-folder", inside: nil)
    let folder = self.sut.getItem(with: "test-folder") as! Folder

    let book2 = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book2",
      duration: 100
    )
    book2.currentTime = 70

    let book3 = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book3",
      duration: 100
    )
    book3.currentTime = 40

    folder.addToItems(book2)
    folder.addToItems(book3)

    self.sut.dataManager.saveContext()

    XCTAssert(book2.isFinished == false)
    XCTAssert(book3.isFinished == false)
    self.sut.markAsFinished(flag: true, relativePath: folder.relativePath)
    XCTAssert(book2.isFinished == true)
    XCTAssert(book3.isFinished == true)
    self.sut.markAsFinished(flag: false, relativePath: folder.relativePath)
    XCTAssert(book2.isFinished == false)
    XCTAssert(book3.isFinished == false)
  }

  func testJumpToStart() {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )
    book.currentTime = 50

    self.sut.jumpToStart(relativePath: book.relativePath)
    XCTAssert(book.currentTime == 0)

    _ = try! self.sut.createFolder(with: "test-folder", inside: nil)
    let folder = self.sut.getItem(with: "test-folder") as! Folder

    let book2 = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book2",
      duration: 100
    )
    book2.currentTime = 70

    let book3 = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book3",
      duration: 100
    )
    book3.currentTime = 40

    folder.addToItems(book2)
    folder.addToItems(book3)

    self.sut.dataManager.saveContext()

    self.sut.jumpToStart(relativePath: folder.relativePath)

    XCTAssert(book2.currentTime == 0)
    XCTAssert(book3.currentTime == 0)
  }

  func testRecordTime() {
    let record = self.sut.getCurrentPlaybackRecord()
    XCTAssert(record.time == 0)
    self.sut.recordTime(record)
    XCTAssert(record.time == 1)
  }

  func testGetCurrentPlaybackRecord() {
    let record = self.sut.getCurrentPlaybackRecord()
    self.sut.recordTime(record)
    XCTAssert(record.time == 1)
    let record2 = self.sut.getCurrentPlaybackRecord()
    XCTAssert(record2.time == 1)
  }

  func testGetPlaybackRecordsFromDate() {
    let calendar = Calendar.current
    let startToday = calendar.startOfDay(for: Date())
    let endDate = calendar.date(byAdding: .day, value: 1, to: startToday)!

    let startFirstDay = calendar.date(byAdding: .day, value: -7, to: endDate)!
    let startSecondDay = calendar.date(byAdding: .day, value: 1, to: startFirstDay)!
    let startThirdDay = calendar.date(byAdding: .day, value: 1, to: startSecondDay)!
    let startFourthDay = calendar.date(byAdding: .day, value: 1, to: startThirdDay)!
    let startFifthDay = calendar.date(byAdding: .day, value: 1, to: startFourthDay)!
    let startSixthDay = calendar.date(byAdding: .day, value: 1, to: startFifthDay)!
    let startSeventhDay = calendar.date(byAdding: .day, value: 1, to: startSixthDay)!

    let record1 = PlaybackRecord.create(in: self.sut.dataManager.getContext())
    record1.date = startFirstDay
    record1.time = 1
    let record2 = PlaybackRecord.create(in: self.sut.dataManager.getContext())
    record2.date = startSecondDay
    record2.time = 2
    let record3 = PlaybackRecord.create(in: self.sut.dataManager.getContext())
    record3.date = startThirdDay
    record3.time = 3
    let record4 = PlaybackRecord.create(in: self.sut.dataManager.getContext())
    record4.date = startFourthDay
    record4.time = 4
    let record5 = PlaybackRecord.create(in: self.sut.dataManager.getContext())
    record5.date = startFifthDay
    record5.time = 5
    let record6 = PlaybackRecord.create(in: self.sut.dataManager.getContext())
    record6.date = startSixthDay
    record6.time = 6
    let record7 = PlaybackRecord.create(in: self.sut.dataManager.getContext())
    record7.date = startSeventhDay
    record7.time = 7

    self.sut.dataManager.saveContext()

    let firstRecord = (self.sut.getPlaybackRecords(from: startFirstDay, to: startSecondDay) ?? []).first
    XCTAssert(firstRecord?.time == 1)
    let secondRecord = (self.sut.getPlaybackRecords(from: startSecondDay, to: startThirdDay) ?? []).first
    XCTAssert(secondRecord?.time == 2)
    let thirdRecord = (self.sut.getPlaybackRecords(from: startThirdDay, to: startFourthDay) ?? []).first
    XCTAssert(thirdRecord?.time == 3)
    let fourthRecord = (self.sut.getPlaybackRecords(from: startFourthDay, to: startFifthDay) ?? []).first
    XCTAssert(fourthRecord?.time == 4)
    let fifthRecord = (self.sut.getPlaybackRecords(from: startFifthDay, to: startSixthDay) ?? []).first
    XCTAssert(fifthRecord?.time == 5)
    let sixthRecord = (self.sut.getPlaybackRecords(from: startSixthDay, to: startSeventhDay) ?? []).first
    XCTAssert(sixthRecord?.time == 6)
    let seventhRecord = (self.sut.getPlaybackRecords(from: startSeventhDay, to: endDate) ?? []).first
    XCTAssert(seventhRecord?.time == 7)
  }

  func testCreateBookmark() {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    let bookmark = self.sut.createBookmark(at: 5, relativePath: book.relativePath, uuid: book.uuid, type: .skip)!
    XCTAssert(bookmark.time == 5)
    XCTAssert(bookmark.type == .skip)
    XCTAssert(bookmark.relativePath == book.relativePath)

    let sameBookmark = self.sut.createBookmark(at: 5, relativePath: book.relativePath, uuid: book.uuid, type: .skip)!

    XCTAssert(bookmark.time == sameBookmark.time)
    XCTAssert(bookmark.type == sameBookmark.type)
    XCTAssert(bookmark.relativePath == sameBookmark.relativePath)
  }

  func testGetBookmarks() {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    XCTAssert(self.sut.getBookmarks(of: .user, relativePath: book.relativePath)!.isEmpty)

    let bookmark = Bookmark.create(in: self.sut.dataManager.getContext())
    bookmark.type = .user
    book.addToBookmarks(bookmark)

    self.sut.dataManager.saveContext()

    XCTAssert(!self.sut.getBookmarks(of: .user, relativePath: book.relativePath)!.isEmpty)
  }

  func testGetBookmarkOfType() {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    XCTAssert(self.sut.getBookmark(at: 10, relativePath: book.relativePath, type: .play) == nil)

    let bookmark = Bookmark.create(in: self.sut.dataManager.getContext())
    bookmark.type = .play
    bookmark.time = 10
    book.addToBookmarks(bookmark)

    self.sut.dataManager.saveContext()

    XCTAssert(self.sut.getBookmark(at: 10, relativePath: book.relativePath, type: .play) != nil)
  }

  func testAddNote() {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    let bookmark = self.sut.createBookmark(at: 5, relativePath: book.relativePath, uuid: book.uuid, type: .skip)!
    XCTAssert(bookmark.note == nil)
    self.sut.addNote("Test bookmark", bookmark: bookmark)
    self.sut.dataManager.saveContext()
    let fetchedBookmark = self.sut.getBookmark(at: 5, relativePath: book.relativePath, type: .skip)!
    XCTAssert(fetchedBookmark.note == "Test bookmark")
  }

  func testDeleteBookmark() {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    let bookmark = self.sut.createBookmark(at: 5, relativePath: book.relativePath, uuid: book.uuid, type: .skip)!
    self.sut.deleteBookmark(bookmark)

    let fetchedBookmark = self.sut.getBookmark(at: 5, relativePath: book.relativePath, type: .skip)
    XCTAssert(fetchedBookmark == nil)
  }

  /// The paths `bookmarksUpdatePublisher` sends while `body` runs
  private func bookmarkUpdates(during body: () async -> Void) async -> [String] {
    var paths = [String]()
    let subscription = self.sut.bookmarksUpdatePublisher.sink { paths.append($0) }
    await body()
    subscription.cancel()
    return paths
  }

  func testBookmarkWrites_sendTheBookPath() async {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    let paths = await bookmarkUpdates {
      let bookmark = self.sut.createBookmark(at: 5, relativePath: book.relativePath, uuid: book.uuid, type: .user)!
      /// Already there: nothing written
      _ = self.sut.createBookmark(at: 5, relativePath: book.relativePath, uuid: book.uuid, type: .user)
      self.sut.addNote("note", bookmark: bookmark)
      self.sut.deleteBookmark(bookmark)
    }

    XCTAssertEqual(paths, Array(repeating: book.relativePath, count: 3))
  }

  func testSyncedBookmark_sendsTheBookPathOnlyWhenItChangesSomething() async {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )
    /// Sync writes on the background context, which only sees what's saved
    self.sut.dataManager.saveContext()
    let synced = SimpleBookmark(time: 5, note: "note", type: .user, relativePath: book.relativePath, uuid: book.uuid)

    let paths = await bookmarkUpdates {
      /// New, then the same again, then with another note
      await self.sut.addBookmark(from: synced)
      await self.sut.addBookmark(from: synced)
      await self.sut.addBookmark(
        from: SimpleBookmark(time: 5, note: "edited", type: .user, relativePath: book.relativePath, uuid: book.uuid)
      )
    }

    XCTAssertEqual(paths, [book.relativePath, book.relativePath])
  }

  func testRenameBookItem() {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    sut.renameBook(at: book.relativePath, with: "rename-test")
    XCTAssert(book.title == "rename-test")
  }

  func testRenameFolderItem() throws {
    let folder = try StubFactory.folder(
      dataManager: self.sut.dataManager,
      title: "test-folder1"
    )
    let folder2 = try StubFactory.folder(
      dataManager: self.sut.dataManager,
      title: "test-folder2"
    )
    try self.sut.moveItems([LibraryItemRef(relativePath: folder2.relativePath, uuid: folder2.uuid)], inside: folder.relativePath)

    _ = try self.sut.renameFolder(at: folder.relativePath, with: "rename-test")
    XCTAssert(folder.title == "rename-test")
    XCTAssert(folder.relativePath == "rename-test")
    XCTAssert(folder.originalFileName == "rename-test")
    XCTAssert(FileManager.default.fileExists(atPath: folder.fileURL!.path))

    let fetchedFolder2 = sut.getItem(with: "rename-test/test-folder2")!
    _ = try self.sut.renameFolder(at: fetchedFolder2.relativePath, with: "rename-test2")
    XCTAssert(fetchedFolder2.title == "rename-test2")
    XCTAssert(fetchedFolder2.relativePath == "rename-test/rename-test2")
    XCTAssert(fetchedFolder2.originalFileName == "rename-test2")
    XCTAssert(FileManager.default.fileExists(atPath: fetchedFolder2.fileURL!.path))
  }

  /// The book playing has progress not saved yet when its folder is renamed: it moves with the folder like
  /// the rest, and the player is told
  func testRenameFolderMovesABookWithUnsavedChanges() throws {
    let folder = try StubFactory.folder(dataManager: sut.dataManager, title: "Before")
    let book = StubFactory.book(dataManager: sut.dataManager, title: "playing", duration: 100)
    try sut.moveItems([LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid)], inside: folder.relativePath)
    sut.dataManager.saveContext()
    book.currentTime = 42
    let posted = expectation(forNotification: .libraryPathsChanged, object: nil)

    _ = try sut.renameFolder(at: "Before", with: "After")

    XCTAssertEqual(book.relativePath, "After/playing.txt")
    XCTAssertEqual(sut.getRelativePath(forUuid: book.uuid), "After/playing.txt")
    XCTAssertTrue(FileManager.default.fileExists(atPath: book.fileURL!.path))
    wait(for: [posted], timeout: 1)
  }

  /// A cover set by hand is only in the artwork cache, under its item's path: renaming a folder or a volume takes
  /// it along, and its contents' covers
  func testRenameFolderKeepsCoversSetByHand() async throws {
    for type in [SimpleItemType.folder, .bound] {
      let old = "Before-\(UUID().uuidString)"
      let new = "After-\(UUID().uuidString)"
      let folder = try StubFactory.folder(dataManager: sut.dataManager, title: old)
      let book = StubFactory.book(dataManager: sut.dataManager, title: "inside", duration: 100)
      try sut.moveItems([LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid)], inside: old)
      try sut.updateFolder(at: old, type: type)
      let cover = try StubFactory.cover(.red)
      let bookCover = try StubFactory.cover(.blue)
      await ArtworkService.storeInCache(cover, for: old)
      await ArtworkService.storeInCache(bookCover, for: "\(old)/inside.txt")
      let moved = [new, "\(new)/inside.txt"].map { path in
        expectation(forArtworkOf: path)
      }

      _ = try sut.renameFolder(at: old, with: new)
      await fulfillment(of: moved, timeout: 5)

      XCTAssertEqual(try Data(contentsOf: ArtworkService.getCachedImageURL(for: new)), cover)
      XCTAssertEqual(try Data(contentsOf: ArtworkService.getCachedImageURL(for: "\(new)/inside.txt")), bookCover)
      XCTAssertFalse(ArtworkService.isCached(relativePath: old), "a new folder with the old name has no cover")

      await ArtworkService.removeCache(for: new)
      await ArtworkService.removeCache(for: "\(new)/inside.txt")
    }
  }

  /// A book made here gets an uppercase uuid, and a list's sync stores the server's lowercase one while the
  /// player, a waiting upload or Hardcover's auto-match still holds the uppercase one: they still find the book
  func testUuidLookupsIgnoreLetterCase() async throws {
    let book = StubFactory.book(dataManager: sut.dataManager, title: "playing", duration: 100)
    let madeHere = UUID().uuidString
    book.uuid = madeHere.lowercased()
    sut.dataManager.saveContext()

    XCTAssertEqual(sut.getRelativePath(forUuid: madeHere), book.relativePath)
    XCTAssertEqual(sut.getSimpleItem(for: madeHere)?.relativePath, book.relativePath)
    let forUpload = await sut.fetchRelativePath(forUuid: madeHere)
    XCTAssertEqual(forUpload, book.relativePath)
  }
}

// MARK: - insertBooks(from:into:or:completion:)

class InsertBooksTests: LibraryServiceTests {
  func testInsertEmptyBooksInLibrary() throws {

    let library = self.sut.getLibrary()

    try self.sut.moveItems([], inside: nil)

    XCTAssert(library.items?.count == 0)
  }

  func testInsertOneBookInLibrary() async throws {
    let library = self.sut.getLibrary()

    let filename = "file.txt"
    let bookContents = "bookcontents".data(using: .utf8)!
    let processedFolder = DataManager.getProcessedFolderURL()

    // Add test file to Processed folder
    let fileUrl = DataTestUtils.generateTestFile(name: filename, contents: bookContents, destinationFolder: processedFolder)

    let processedItems = await self.sut.insertItems(from: [fileUrl])

    XCTAssert(library.items?.count == 1)
    XCTAssert(processedItems.count == 1)
  }

  func testInsertMultipleBooksInLibrary() async throws {
    let library = self.sut.getLibrary()

    let filename1 = "file1.txt"
    let book1Contents = "book1contents".data(using: .utf8)!
    let filename2 = "file2.txt"
    let book2Contents = "book2contents".data(using: .utf8)!
    let processedFolder = DataManager.getProcessedFolderURL()

    // Add test files to Documents folder
    let file1Url = DataTestUtils.generateTestFile(name: filename1, contents: book1Contents, destinationFolder: processedFolder)
    let file2Url = DataTestUtils.generateTestFile(name: filename2, contents: book2Contents, destinationFolder: processedFolder)

    let processedItems = await self.sut.insertItems(from: [file1Url, file2Url])

    XCTAssert(library.items?.count == 2)
    XCTAssert(processedItems.count == 2)
  }

  /// Verify that items inserted via insertItems maintain their input order (sequential orderRank)
  func testInsertedItemsPreserveOrder() async throws {
    let processedFolder = DataManager.getProcessedFolderURL()
    let bookContents = "bookcontents".data(using: .utf8)!

    let file1 = DataTestUtils.generateTestFile(name: "alpha.txt", contents: bookContents, destinationFolder: processedFolder)
    let file2 = DataTestUtils.generateTestFile(name: "beta.txt", contents: bookContents, destinationFolder: processedFolder)
    let file3 = DataTestUtils.generateTestFile(name: "gamma.txt", contents: bookContents, destinationFolder: processedFolder)

    // Insert in alphabetical order
    _ = await self.sut.insertItems(from: [file1, file2, file3])

    // fetchContents returns items sorted by orderRank — should match insertion order
    let contents = self.sut.fetchContents(at: nil, limit: nil, offset: nil)
    XCTAssertEqual(contents?.count, 3)
    XCTAssertEqual(contents?[0].relativePath, "alpha.txt")
    XCTAssertEqual(contents?[1].relativePath, "beta.txt")
    XCTAssertEqual(contents?[2].relativePath, "gamma.txt")
  }

  /// Verify that items inserted into a folder via insertItems maintain their order
  func testInsertedItemsPreserveOrderInFolder() async throws {
    let processedFolder = DataManager.getProcessedFolderURL()
    let bookContents = "bookcontents".data(using: .utf8)!

    // Create a folder with files inside
    let folderURL = try DataTestUtils.generateTestFolder(name: "ordered-folder", destinationFolder: processedFolder)
    DataTestUtils.generateTestFile(name: "chapter1.txt", contents: bookContents, destinationFolder: folderURL)
    DataTestUtils.generateTestFile(name: "chapter2.txt", contents: bookContents, destinationFolder: folderURL)
    DataTestUtils.generateTestFile(name: "chapter3.txt", contents: bookContents, destinationFolder: folderURL)

    _ = await self.sut.insertItems(from: [folderURL])

    // Fetch folder contents — should be sorted by filename (enumerateAndSortDirectory sorts by path)
    let contents = self.sut.fetchContents(at: "ordered-folder", limit: nil, offset: nil)
    XCTAssertEqual(contents?.count, 3)
    XCTAssertEqual(contents?[0].relativePath, "ordered-folder/chapter1.txt")
    XCTAssertEqual(contents?[1].relativePath, "ordered-folder/chapter2.txt")
    XCTAssertEqual(contents?[2].relativePath, "ordered-folder/chapter3.txt")
  }

  func testInsertEmptyBooksIntoPlaylist() async throws {
    let library = self.sut.getLibrary()

    _ = try self.sut.createFolder(with: "test-folder", inside: nil)
    let folder = self.sut.getItem(with: "test-folder") as! Folder
    XCTAssert(library.items?.count == 1)

    try? self.sut.moveItems([], inside: folder.relativePath)
    XCTAssert(folder.items?.count == 0)
  }

  func testInsertOneBookIntoPlaylist() async throws {
    let library = self.sut.getLibrary()

    _ = try self.sut.createFolder(with: "test-folder", inside: nil)
    let folder = self.sut.getItem(with: "test-folder") as! Folder

    XCTAssert(library.items?.count == 1)

    let filename = "file.txt"
    let bookContents = "bookcontents".data(using: .utf8)!
    let processedFolder = DataManager.getProcessedFolderURL()

    // Add test file to Documents folder
    let fileUrl = DataTestUtils.generateTestFile(name: filename, contents: bookContents, destinationFolder: processedFolder)

    let processedItems = await sut.insertItems(from: [fileUrl])
      .map({ LibraryItemRef(relativePath: $0.relativePath, uuid: $0.uuid) })
    try sut.moveItems(processedItems, inside: folder.relativePath)
    XCTAssert(library.items?.count == 1)
    XCTAssert(folder.items?.count == 1)
    XCTAssert(processedItems.count == 1)
  }

  func testInsertMultipleBooksIntoPlaylist() async throws {
    let library = self.sut.getLibrary()

    _ = try self.sut.createFolder(with: "test-folder", inside: nil)
    let folder = self.sut.getItem(with: "test-folder") as! Folder

    XCTAssert(library.items?.count == 1)

    let filename1 = "file1.txt"
    let book1Contents = "book1contents".data(using: .utf8)!
    let filename2 = "file2.txt"
    let book2Contents = "book2contents".data(using: .utf8)!
    let processedFolder = DataManager.getProcessedFolderURL()

    // Add test files to Documents folder
    let file1Url = DataTestUtils.generateTestFile(name: filename1, contents: book1Contents, destinationFolder: processedFolder)
    let file2Url = DataTestUtils.generateTestFile(name: filename2, contents: book2Contents, destinationFolder: processedFolder)

    let processedItems = await sut.insertItems(from: [file1Url, file2Url])
      .map({ LibraryItemRef(relativePath: $0.relativePath, uuid: $0.uuid) })
    try sut.moveItems(processedItems, inside: folder.relativePath)

    XCTAssert(library.items?.count == 1)
    XCTAssert(folder.items?.count == 2)
    XCTAssert(processedItems.count == 2)
  }

  func testInsertExistingBookFromLibraryIntoPlaylist() async throws {
    let library = self.sut.getLibrary()

    _ = try self.sut.createFolder(with: "test-folder", inside: nil)
    let folder = self.sut.getItem(with: "test-folder") as! Folder

    XCTAssert(library.items?.count == 1)

    let filename = "file.txt"
    let bookContents = "bookcontents".data(using: .utf8)!
    let processedFolder = DataManager.getProcessedFolderURL()

    // Add test file to Documents folder
    let fileUrl = DataTestUtils.generateTestFile(name: filename, contents: bookContents, destinationFolder: processedFolder)

    let processedItems = await self.sut.insertItems(from: [fileUrl])
      .map({ LibraryItemRef(relativePath: $0.relativePath, uuid: $0.uuid) })

    XCTAssert(library.items?.count == 2)
    XCTAssert(folder.items?.count == 0)

    try self.sut.moveItems(processedItems, inside: folder.relativePath)

    XCTAssert(library.items?.count == 1)
    XCTAssert(folder.items?.count == 1)
  }

  func testInsertExistingBookFromPlaylistIntoLibrary() async throws {
    let library = self.sut.getLibrary()

    _ = try self.sut.createFolder(with: "test-folder", inside: nil)
    let folder = self.sut.getItem(with: "test-folder") as! Folder

    XCTAssert(library.items?.count == 1)

    let filename = "file.txt"
    let bookContents = "bookcontents".data(using: .utf8)!
    let processedFolder = DataManager.getProcessedFolderURL()

    // Add test file to Documents folder
    let fileUrl = DataTestUtils.generateTestFile(name: filename, contents: bookContents, destinationFolder: processedFolder)

    let processedItems = await self.sut.insertItems(from: [fileUrl])
      .map({ LibraryItemRef(relativePath: $0.relativePath, uuid: $0.uuid) })

    try self.sut.moveItems(processedItems, inside: folder.relativePath)

    XCTAssert(library.items?.count == 1)
    XCTAssert(folder.items?.count == 1)
    XCTAssert(processedItems.count == 1)

    try self.sut.moveItems([LibraryItemRef(relativePath: "test-folder/file.txt", uuid: "")], inside: nil)

    XCTAssert(library.items?.count == 2)
    XCTAssert(folder.items?.count == 0)
  }

  func testInsertExistingBookFromPlaylistIntoPlaylist() async throws {
    let library = self.sut.getLibrary()

    _ = try self.sut.createFolder(with: "test-folder1", inside: nil)
    let folder1 = self.sut.getItem(with: "test-folder1") as! Folder
    _ = try self.sut.createFolder(with: "test-folder2", inside: nil)
    let folder2 = self.sut.getItem(with: "test-folder2") as! Folder

    XCTAssert(library.items?.count == 2)

    let filename = "file.txt"
    let bookContents = "bookcontents".data(using: .utf8)!
    let processedFolder = DataManager.getProcessedFolderURL()

    // Add test file to Processed folder
    let fileUrl = DataTestUtils.generateTestFile(name: filename, contents: bookContents, destinationFolder: processedFolder)

    let processedItems = await self.sut.insertItems(from: [fileUrl])
      .map({ LibraryItemRef(relativePath: $0.relativePath, uuid: $0.uuid) })

    try self.sut.moveItems(processedItems, inside: folder1.relativePath)

    XCTAssert(library.items?.count == 2)
    XCTAssert(folder1.items?.count == 1)
    XCTAssert(folder2.items?.count == 0)
    XCTAssert(processedItems.count == 1)

    try self.sut.moveItems([LibraryItemRef(relativePath: "test-folder1/file.txt", uuid: "")], inside: folder2.relativePath)

    XCTAssert(library.items?.count == 2)
    XCTAssert(folder1.items?.count == 0)
    XCTAssert(folder2.items?.count == 1)
  }
}

// MARK: - Modify Library

class ModifyLibraryTests: LibraryServiceTests {
  func testMoveItemsIntoFolder() throws {
    let library = self.sut.getLibrary()
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    library.addToItems(book1)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    library.addToItems(book2)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    library.addToItems(folder)

    self.sut.dataManager.saveContext()

    XCTAssert(library.items?.count == 3)

    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)], inside: folder.relativePath)

    XCTAssert(library.items?.count == 1)
    XCTAssert(folder.items?.count == 2)

    let book3 = StubFactory.book(dataManager: self.sut.dataManager, title: "book3", duration: 100)
    let book4 = StubFactory.book(dataManager: self.sut.dataManager, title: "book4", duration: 100)
    let folder2 = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder2")
    library.addToItems(folder2)
    folder2.addToItems(book3)
    folder2.addToItems(book4)

    self.sut.dataManager.saveContext()

    XCTAssert(library.items?.count == 2)

    try self.sut.moveItems([LibraryItemRef(relativePath: folder2.relativePath, uuid: folder2.uuid)], inside: folder.relativePath)

    XCTAssert(library.items?.count == 1)
    XCTAssert(folder.items?.count == 3)
  }

  func testMoveItemsIntoLibrary() throws {
    let library = self.sut.getLibrary()
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")

    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid), LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: nil)
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)], inside: folder.relativePath)

    let book3 = StubFactory.book(dataManager: self.sut.dataManager, title: "book3", duration: 100)
    let book4 = StubFactory.book(dataManager: self.sut.dataManager, title: "book4", duration: 100)
    let folder2 = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder2")

    try self.sut.moveItems([LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid), LibraryItemRef(relativePath: book4.relativePath, uuid: book4.uuid), LibraryItemRef(relativePath: folder2.relativePath, uuid: folder2.uuid)], inside: nil)
    try self.sut.moveItems([LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid), LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid), LibraryItemRef(relativePath: book4.relativePath, uuid: book4.uuid)], inside: folder2.relativePath)

    XCTAssert(library.items?.count == 1)
    XCTAssert(folder2.items?.count == 3)

    try self.sut.moveItems([LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: nil)

    XCTAssert(library.items?.count == 2)
    XCTAssert(folder.items?.count == 2)

    try self.sut.moveItems([LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid), LibraryItemRef(relativePath: book4.relativePath, uuid: book4.uuid)], inside: nil)

    XCTAssert(library.items?.count == 4)
    XCTAssert(folder2.items?.count == 0)
  }

  /// A move never lands on a taken name (as on Android): that item stays where it is, the rest move
  func testAMoveLeavesAnItemWhoseNameIsTakenThere() throws {
    let folder = try StubFactory.folder(dataManager: sut.dataManager, title: "shelf")
    let shelfDune = StubFactory.book(dataManager: sut.dataManager, title: "dune", duration: 100)
    let emma = StubFactory.book(dataManager: sut.dataManager, title: "emma", duration: 100)
    try sut.moveItems(
      [LibraryItemRef(relativePath: shelfDune.relativePath, uuid: shelfDune.uuid), LibraryItemRef(relativePath: emma.relativePath, uuid: emma.uuid)],
      inside: folder.relativePath
    )
    let rootDune = StubFactory.book(dataManager: sut.dataManager, title: "dune", duration: 100)
    sut.dataManager.saveContext()

    let outcome = try sut.moveItems(
      [LibraryItemRef(relativePath: shelfDune.relativePath, uuid: shelfDune.uuid), LibraryItemRef(relativePath: emma.relativePath, uuid: emma.uuid)],
      inside: nil
    )

    XCTAssertEqual(outcome.notMoved.map(\.uuid), [shelfDune.uuid])
    XCTAssertEqual(outcome.moved.map(\.uuid), [emma.uuid])
    XCTAssertEqual(shelfDune.relativePath, "shelf/dune.txt")
    XCTAssertEqual(emma.relativePath, "emma.txt")
    XCTAssertEqual(rootDune.relativePath, "dune.txt")
  }

  /// Never into the root under the path of a folder that's gone
  func testAMoveIntoAFolderThatIsGoneThrows() throws {
    let book = StubFactory.book(dataManager: sut.dataManager, title: "book", duration: 100)
    sut.dataManager.saveContext()

    XCTAssertThrowsError(try sut.moveItems([LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid)], inside: "gone"))
    XCTAssertEqual(book.relativePath, "book.txt")
  }

  /// The rest of a folder an item left is ranked again, each rank update naming its item: the
  /// update task needs the uuid (without one that order never synced, and the queue trapped)
  func testMovingOutOfAFolderRanksTheRestWithTheirUuids() throws {
    let book1 = StubFactory.book(dataManager: sut.dataManager, title: "book1", duration: 100)
    let book2 = StubFactory.book(dataManager: sut.dataManager, title: "book2", duration: 100)
    let folder = try StubFactory.folder(dataManager: sut.dataManager, title: "folder")
    try sut.moveItems(
      [LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)],
      inside: folder.relativePath
    )

    var emissions: [[String: Any]] = []
    let subscription = sut.immediateProgressUpdatePublisher.sink { emissions.append($0) }
    try sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid)], inside: nil)
    subscription.cancel()

    let remainingRanks = emissions.filter {
      $0["relativePath"] as? String == book2.relativePath && $0["orderRank"] != nil
    }
    XCTAssertFalse(remainingRanks.isEmpty)
    XCTAssertTrue(remainingRanks.allSatisfy { $0["uuid"] as? String == book2.uuid })
  }

  /// Only the ranks that change are sent: each is a sync request
  func testMovingTheLastItemOutSendsNoRankForTheRest() throws {
    let book1 = StubFactory.book(dataManager: sut.dataManager, title: "book1", duration: 100)
    let book2 = StubFactory.book(dataManager: sut.dataManager, title: "book2", duration: 100)
    let folder = try StubFactory.folder(dataManager: sut.dataManager, title: "folder")
    try sut.moveItems(
      [LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)],
      inside: folder.relativePath
    )

    var emissions: [[String: Any]] = []
    let subscription = sut.immediateProgressUpdatePublisher.sink { emissions.append($0) }
    try sut.moveItems([LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)], inside: nil)
    subscription.cancel()

    XCTAssertFalse(emissions.contains { $0["relativePath"] as? String == book1.relativePath && $0["orderRank"] != nil })
  }

  func testFolderShallowDeleteWithOneBook() throws {
    let library = self.sut.getLibrary()
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid)], inside: folder.relativePath)
    let folder2 = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder2")
    try self.sut.moveItems([LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: folder2.relativePath)
    try self.sut.moveItems([LibraryItemRef(relativePath: folder2.relativePath, uuid: folder2.uuid)], inside: nil)

    try self.sut.delete([SimpleLibraryItem(from: folder2)], mode: .shallow)

    XCTAssert((library.items?.allObjects as? [BookPlayerKit.LibraryItem])?.first == folder)

    try self.sut.delete([SimpleLibraryItem(from: folder)], mode: .shallow)

    XCTAssert((library.items?.allObjects as? [BookPlayerKit.LibraryItem])?.first == book1)
  }

  func testFolderShallowDeleteWithMultipleBooks() throws {
    let library = self.sut.getLibrary()
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid)], inside: nil)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    let book3 = StubFactory.book(dataManager: self.sut.dataManager, title: "book3", duration: 100)
    let book4 = StubFactory.book(dataManager: self.sut.dataManager, title: "book4", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    try self.sut.moveItems([LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)], inside: folder.relativePath)
    try self.sut.moveItems([LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid)], inside: folder.relativePath)
    let folder2 = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder2")
    try self.sut.moveItems([LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: folder2.relativePath)
    try self.sut.moveItems([LibraryItemRef(relativePath: book4.relativePath, uuid: book4.uuid)], inside: folder2.relativePath)
    try self.sut.moveItems([LibraryItemRef(relativePath: folder2.relativePath, uuid: folder2.uuid)], inside: nil)

    try self.sut.delete([SimpleLibraryItem(from: folder2)], mode: .shallow)

    XCTAssert(library.itemsArray
      .contains(where: { $0.relativePath == book1.relativePath}))
    XCTAssert(library.itemsArray
      .contains(where: { $0.relativePath == book4.relativePath}))

    try self.sut.delete([SimpleLibraryItem(from: folder)], mode: .shallow)

    XCTAssert(library.items?.allObjects is [Book])
    XCTAssert(library.items?.count == 4)
  }

  func testFolderDeepDeleteWithOneBook() throws {
    let library = self.sut.getLibrary()
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    let folder2 = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder2")

    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid), LibraryItemRef(relativePath: folder2.relativePath, uuid: folder2.uuid)], inside: nil)
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid)], inside: folder.relativePath)
    try self.sut.moveItems([LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: folder2.relativePath)

    XCTAssert(folder2.items?.count == 1)

    try self.sut.delete([SimpleLibraryItem(from: folder)], mode: .deep)

    XCTAssert(folder2.items?.count == 0)
    XCTAssert(library.items?.count == 1)

    try self.sut.delete([SimpleLibraryItem(from: folder2)], mode: .deep)

    XCTAssert(library.items?.count == 0)
  }

  func testFolderDeepDeleteWithMultipleBooks() throws {
    let library = self.sut.getLibrary()
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    library.addToItems(book1)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    library.addToItems(book2)
    let book3 = StubFactory.book(dataManager: self.sut.dataManager, title: "book3", duration: 100)
    library.addToItems(book3)
    let book4 = StubFactory.book(dataManager: self.sut.dataManager, title: "book4", duration: 100)
    library.addToItems(book4)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    library.addToItems(folder)
    let folder2 = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder2")
    library.addToItems(folder2)

    try self.sut.moveItems([LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid), LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid)], inside: folder.relativePath)
    try self.sut.moveItems([LibraryItemRef(relativePath: book4.relativePath, uuid: book4.uuid), LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: folder2.relativePath)

    XCTAssert(folder2.items?.count == 2)

    try self.sut.delete([SimpleLibraryItem(from: folder)], mode: .deep)

    XCTAssert(folder2.items?.count == 1)
    XCTAssert(library.items?.count == 2)

    try self.sut.delete([SimpleLibraryItem(from: folder2)], mode: .deep)

    XCTAssert(library.items?.count == 1)
    XCTAssert((library.items?.allObjects as? [BookPlayerKit.LibraryItem])?.first == book1)
  }

  func testGetMaxItemsCount() throws {
    XCTAssert(self.sut.getMaxItemsCount(at: nil) == 0)
    let library = self.sut.getLibrary()
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    library.addToItems(book1)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    library.addToItems(book2)
    let book3 = StubFactory.book(dataManager: self.sut.dataManager, title: "book3", duration: 100)
    library.addToItems(book3)
    let book4 = StubFactory.book(dataManager: self.sut.dataManager, title: "book4", duration: 100)
    library.addToItems(book4)

    XCTAssert(self.sut.getMaxItemsCount(at: nil) == 4)

    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    library.addToItems(folder)

    sut.dataManager.saveContext()

    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid),LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid), LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid), LibraryItemRef(relativePath: book4.relativePath, uuid: book4.uuid)], inside: folder.relativePath)

    XCTAssert(self.sut.getMaxItemsCount(at: nil) == 1)
    XCTAssert(self.sut.getMaxItemsCount(at: "folder") == 4)
  }

  func testGetBookCount_countsABoundBookOnce() throws {
    let library = sut.getLibrary()
    library.addToItems(StubFactory.book(dataManager: sut.dataManager, title: "book", duration: 100))

    let folder = try StubFactory.folder(dataManager: sut.dataManager, title: "folder")
    library.addToItems(folder)
    folder.addToItems(StubFactory.book(dataManager: sut.dataManager, title: "folder-book", duration: 100))

    let bound = try StubFactory.folder(dataManager: sut.dataManager, title: "bound")
    bound.type = .bound
    library.addToItems(bound)
    bound.addToItems(StubFactory.book(dataManager: sut.dataManager, title: "part-1", duration: 100))
    bound.addToItems(StubFactory.book(dataManager: sut.dataManager, title: "part-2", duration: 100))
    sut.dataManager.saveContext()

    XCTAssertEqual(sut.getBookCount(), 3, "the root book, the one in a folder, and the bound book once")
  }

  func testReplaceOrderItems() throws {
    let book4 = StubFactory.book(dataManager: self.sut.dataManager, title: "book4", duration: 100)
    let book3 = StubFactory.book(dataManager: self.sut.dataManager, title: "book3", duration: 100)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)

    try sut.moveItems([LibraryItemRef(relativePath: book4.relativePath, uuid: book4.uuid), LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid), LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid)], inside: nil)

    let originalContents = sut.fetchContents(at: nil, limit: nil, offset: nil)

    XCTAssert(originalContents?[0].title == book4.title)
    XCTAssert(originalContents?[3].title == book1.title)

    self.sut.sortContents(at: nil, by: .metadataTitle)

    let sortedContents = sut.fetchContents(at: nil, limit: nil, offset: nil)

    XCTAssert(sortedContents?[0].title == book1.title)
    XCTAssert(sortedContents?[3].title == book4.title)

    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    try sut.moveItems([LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: nil)
    try self.sut.moveItems([LibraryItemRef(relativePath: book4.relativePath, uuid: book4.uuid), LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid), LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid)], inside: folder.relativePath)

    let folderContents = sut.fetchContents(at: folder.relativePath, limit: nil, offset: nil)
    XCTAssert(folderContents?[0].title == book4.title)
    XCTAssert(folderContents?[3].title == book1.title)

    self.sut.sortContents(at: folder.relativePath, by: .metadataTitle)

    let sortedFolderContents = sut.fetchContents(at: folder.relativePath, limit: nil, offset: nil)
    XCTAssert(sortedFolderContents?[0].title == book1.title)
    XCTAssert(sortedFolderContents?[3].title == book4.title)
  }

  func testReorderItems() throws {
    let book3 = StubFactory.book(dataManager: self.sut.dataManager, title: "book3", duration: 100)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)

    try sut.moveItems([LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid), LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid)], inside: nil)

    let contents = sut.fetchContents(at: nil, limit: nil, offset: nil)
    XCTAssert(contents?[0].title == book3.title)
    XCTAssert(contents?[2].title == book1.title)

    self.sut.reorderItems(
      inside: nil,
      fromOffsets: IndexSet(integer: 0),
      toOffset: 3
    )

    let sortedContents = sut.fetchContents(at: nil, limit: nil, offset: nil)

    XCTAssert(sortedContents?[0].title == book2.title)
    XCTAssert(sortedContents?[2].title == book3.title)

    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")

    try sut.moveItems([LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: nil)
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid), LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid)], inside: folder.relativePath)

    let folderContents = sut.fetchContents(at: folder.relativePath, limit: nil, offset: nil)
    XCTAssert(folderContents?[0].title == book1.title)
    XCTAssert(folderContents?[2].title == book3.title)

    self.sut.reorderItems(
      inside: folder.relativePath,
      fromOffsets: IndexSet(integer: 2),
      toOffset: 0
    )

    let sortedFolderContents = sut.fetchContents(at: folder.relativePath, limit: nil, offset: nil)
    XCTAssert(sortedFolderContents?[0].title == book3.title)
    XCTAssert(sortedFolderContents?[2].title == book2.title)
  }

  func testUpdateBookSpeed() throws {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    try self.sut.moveItems([LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid)], inside: folder.relativePath)

    self.sut.updateBookSpeed(at: book.relativePath, speed: 2.0)

    XCTAssert(book.speed == 2.0)
    XCTAssert(folder.speed == 2.0)
  }

  func testSetLibraryLastPlayedItem() {
    let library = self.sut.getLibrary()
    XCTAssert(library.lastPlayedItem == nil)

    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    self.sut.setLibraryLastBook(with: book.relativePath)

    XCTAssert(library.lastPlayedItem?.relativePath == book.relativePath)

    self.sut.setLibraryLastBook(with: nil)

    XCTAssert(library.lastPlayedItem == nil)
  }

  func testUpdateBookLastPlayDate() throws {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    try self.sut.moveItems([LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid)], inside: folder.relativePath)

    let now = Date()
    self.sut.updatePlaybackTime(
      relativePath: book.relativePath,
      time: 50,
      date: now,
      scheduleSave: false
    )

    XCTAssert(book.lastPlayDate == now)
    XCTAssert(book.currentTime == 50)
  }

  /// A cover or a cue sheet can't be played, so it can't hold a finished book's folder back. It's still
  /// one of the folder's files.
  func testFolderProgressLeavesOutSupportingFiles() throws {
    let book = StubFactory.book(dataManager: self.sut.dataManager, title: "test-book1", duration: 100)
    let cueSheet = StubFactory.book(dataManager: self.sut.dataManager, title: "test-cue", duration: 0)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    let scans = try StubFactory.folder(dataManager: self.sut.dataManager, title: "scans")
    try self.sut.moveItems(
      [
        LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid),
        LibraryItemRef(relativePath: cueSheet.relativePath, uuid: cueSheet.uuid),
        LibraryItemRef(relativePath: scans.relativePath, uuid: scans.uuid),
      ],
      inside: folder.relativePath
    )

    self.sut.updatePlaybackTime(relativePath: book.relativePath, time: 50, date: Date(), scheduleSave: false)
    self.sut.recursiveFolderProgressUpdate(from: folder.relativePath)
    XCTAssertEqual(folder.percentCompleted, 50)

    // Marked as finished along with its folder, the cue sheet doesn't add to the progress either
    self.sut.markAsFinished(flag: true, relativePath: cueSheet.relativePath)
    self.sut.recursiveFolderProgressUpdate(from: folder.relativePath)
    XCTAssertEqual(folder.percentCompleted, 50)

    self.sut.markAsFinished(flag: true, relativePath: book.relativePath)
    self.sut.rebuildFolderDetails(folder.relativePath)
    XCTAssertEqual(folder.percentCompleted, 100)
    XCTAssertEqual(folder.details, String.localizedStringWithFormat("files_title".localized, 3))
  }

  // swiftlint:disable:next function_body_length
  func testUpdateFolderProgress() throws {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )
    let book2 = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book2",
      duration: 100
    )
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    try self.sut.moveItems(
      [LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)],
      inside: folder.relativePath
    )

    let now = Date()
    self.sut.updatePlaybackTime(
      relativePath: book.relativePath,
      time: 50,
      date: now,
      scheduleSave: false
    )
    self.sut.recursiveFolderProgressUpdate(from: folder.relativePath)

    XCTAssert(book.percentCompleted == 50)
    XCTAssert(folder.percentCompleted == 25)

    self.sut.updatePlaybackTime(
      relativePath: book2.relativePath,
      time: 50,
      date: now,
      scheduleSave: false
    )
    self.sut.recursiveFolderProgressUpdate(from: folder.relativePath)

    XCTAssert(book2.percentCompleted == 50)
    XCTAssert(folder.percentCompleted == 50)

    self.sut.markAsFinished(flag: true, relativePath: book2.relativePath)
    self.sut.recursiveFolderProgressUpdate(from: folder.relativePath)

    XCTAssert(folder.percentCompleted == 75)

    self.sut.markAsFinished(flag: true, relativePath: book.relativePath)
    self.sut.recursiveFolderProgressUpdate(from: folder.relativePath)

    XCTAssert(folder.percentCompleted == 100)

    self.sut.markAsFinished(flag: false, relativePath: book.relativePath)
    book.percentCompleted = .nan
    self.sut.dataManager.saveContext()
    self.sut.recursiveFolderProgressUpdate(from: folder.relativePath)

    XCTAssert(folder.percentCompleted == 50)

    self.sut.markAsFinished(flag: false, relativePath: book2.relativePath)
    book2.percentCompleted = .nan
    self.sut.dataManager.saveContext()
    self.sut.recursiveFolderProgressUpdate(from: folder.relativePath)

    XCTAssert(folder.percentCompleted == 0)

    book2.percentCompleted = .infinity
    self.sut.dataManager.saveContext()
    self.sut.recursiveFolderProgressUpdate(from: folder.relativePath)

    XCTAssert(folder.percentCompleted == 0)
  }

  func testGetItemSpeed() throws {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    try self.sut.moveItems([LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid)], inside: folder.relativePath)

    XCTAssert(book.speed == 1.0)
    XCTAssert(folder.speed == 1.0)

    let speed0 = self.sut.getItemSpeed(at: "")

    XCTAssert(speed0 == 1.0)

    let speed1 = self.sut.getItemSpeed(at: book.relativePath)

    XCTAssert(speed1 == 1.0)

    self.sut.updateBookSpeed(at: book.relativePath, speed: 3.0)

    let speed2 = self.sut.getItemSpeed(at: book.relativePath)

    XCTAssert(speed2 == 3.0)

    let speed3 = self.sut.getItemSpeed(at: folder.relativePath)

    XCTAssert(speed3 == 3.0)
  }

  func testGetChapters() {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    let chapters = [
      StubFactory.chapter(dataManager: self.sut.dataManager, index: 0),
      StubFactory.chapter(dataManager: self.sut.dataManager, index: 1),
      StubFactory.chapter(dataManager: self.sut.dataManager, index: 2)
    ]

    book.chapters = NSOrderedSet(array: chapters)
    self.sut.dataManager.saveContext()

    let fetchedChapters = self.sut.getChapters(from: book.relativePath)

    XCTAssert(fetchedChapters?.first?.index == 0)
    XCTAssert(fetchedChapters?[1].index == 1)
    XCTAssert(fetchedChapters?.last?.index == 2)
  }

  /// The missing-items pass reads every uuid, then the items the server asked about
  func testUuidFetches_readTheWholeLibraryAndRegisterParentsFirst() async throws {
    let emptyUuids = await self.sut.fetchAllUuids()
    XCTAssertEqual(emptyUuids, [])

    let folder = try self.sut.createFolder(with: "test-folder", inside: nil)
    let nested = try self.sut.createFolder(with: "nested", inside: folder.relativePath)
    let other = try self.sut.createFolder(with: "test-folder2", inside: nil)

    let uuids = await self.sut.fetchAllUuids()
    XCTAssertEqual(Set(uuids ?? []), [folder.uuid, nested.uuid, other.uuid])

    let items = await self.sut.getSyncableItems(forUuids: [nested.uuid, folder.uuid])
    XCTAssertEqual(items?.map(\.relativePath), ["test-folder", "test-folder/nested"])
    let none = await self.sut.getSyncableItems(forUuids: [])
    XCTAssertEqual(none?.isEmpty, true)

    // Read 500 uuids per fetch: items in different chunks all come back
    let spread = [folder.uuid] + (0..<600).map { _ in UUID().uuidString } + [other.uuid]
    let found = await self.sut.getSyncableItems(forUuids: spread)
    XCTAssertEqual(found?.map(\.relativePath), ["test-folder", "test-folder2"])
  }

  func testGetItemProperty() {
    let book = StubFactory.book(
      dataManager: self.sut.dataManager,
      title: "test-book1",
      duration: 100
    )

    self.sut.dataManager.saveContext()
    let fetchedTitle = self.sut.getItemProperty("title", relativePath: book.relativePath) as? String
    XCTAssert(fetchedTitle == "test-book1")
    let fetchedDuration = self.sut.getItemProperty("duration", relativePath: book.relativePath) as? Double
    XCTAssert(fetchedDuration == 100)
    let fetchedIsFinished = self.sut.getItemProperty("isFinished", relativePath: book.relativePath) as? Bool
    XCTAssert(fetchedIsFinished == false)
  }

  /// Previous-item navigation walks the visible order, hopping up to the
  /// parent folder at boundaries (replaces the old `beforeRank` cursor).
  func testFindPreviousPlayableItem() throws {
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid), LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: nil)
    let book3 = StubFactory.book(dataManager: self.sut.dataManager, title: "book3", duration: 100)
    let book4 = StubFactory.book(dataManager: self.sut.dataManager, title: "book4", duration: 100)
    try self.sut.moveItems([LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid), LibraryItemRef(relativePath: book4.relativePath, uuid: book4.uuid)], inside: folder.relativePath)
    let playbackService = PlaybackService()
    playbackService.setup(libraryService: self.sut)

    let previousOfBook2 = playbackService.getPlayableItem(before: book2.relativePath, parentFolder: nil)
    XCTAssertEqual(previousOfBook2?.relativePath, book1.relativePath)

    let previousOfBook4 = playbackService.getPlayableItem(before: book4.relativePath, parentFolder: folder.relativePath)
    XCTAssertEqual(previousOfBook4?.relativePath, book3.relativePath)

    // First item of the folder: hops up and resolves the sibling above the folder.
    let previousOfBook3 = playbackService.getPlayableItem(before: book3.relativePath, parentFolder: folder.relativePath)
    XCTAssertEqual(previousOfBook3?.relativePath, book2.relativePath)

    let previousOfFirst = playbackService.getPlayableItem(before: book1.relativePath, parentFolder: nil)
    XCTAssertNil(previousOfFirst)
  }

  /// Next-item navigation walks the visible order with the autoplay
  /// unfinished filter (replaces the old `afterRank` cursor).
  func testFindNextPlayableItem() throws {
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid), LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: nil)
    let book3 = StubFactory.book(dataManager: self.sut.dataManager, title: "book3", duration: 100)
    let book4 = StubFactory.book(dataManager: self.sut.dataManager, title: "book4", duration: 100)
    try self.sut.moveItems([LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid), LibraryItemRef(relativePath: book4.relativePath, uuid: book4.uuid)], inside: folder.relativePath)

    book3.isFinished = true
    self.sut.dataManager.saveContext()
    let playbackService = PlaybackService()
    playbackService.setup(libraryService: self.sut)

    let nextOfBook1 = playbackService.getPlayableItem(
      after: book1.relativePath, parentFolder: nil, autoplayed: false, restartFinished: false
    )
    XCTAssertEqual(nextOfBook1?.relativePath, book2.relativePath)

    // Next of book2 is the folder: descends to its first child.
    let nextOfBook2 = playbackService.getPlayableItem(
      after: book2.relativePath, parentFolder: nil, autoplayed: false, restartFinished: false
    )
    XCTAssertEqual(nextOfBook2?.relativePath, book3.relativePath)

    // Autoplay skips finished items when descending.
    let nextOfBook2Autoplay = playbackService.getPlayableItem(
      after: book2.relativePath, parentFolder: nil, autoplayed: true, restartFinished: false
    )
    XCTAssertEqual(nextOfBook2Autoplay?.relativePath, book4.relativePath)

    // Last item of the last folder: hops up, nothing after the folder → nil.
    let nextOfLast = playbackService.getPlayableItem(
      after: book4.relativePath, parentFolder: folder.relativePath, autoplayed: false, restartFinished: false
    )
    XCTAssertNil(nextOfLast)
  }

  func testFilterBookItems() throws {
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid), LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: nil)
    let book3 = StubFactory.book(dataManager: self.sut.dataManager, title: "book3", duration: 100)
    let book4 = StubFactory.book(dataManager: self.sut.dataManager, title: "book4", duration: 100)
    try self.sut.moveItems([LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid), LibraryItemRef(relativePath: book4.relativePath, uuid: book4.uuid)], inside: folder.relativePath)
    self.sut.dataManager.saveContext()

    let fetchedNilBooks = self.sut.filterContents(at: nil, query: "book21", scope: .book, limit: nil, offset: nil)

    XCTAssert(fetchedNilBooks?.count == 0)

    let fetchedAllBooks = self.sut.filterContents(at: nil, query: "book", scope: .book, limit: nil, offset: nil)

    XCTAssert(fetchedAllBooks?.count == 4)

    let fetchedResults = self.sut.filterContents(at: nil, query: "book1", scope: .book, limit: nil, offset: nil)

    XCTAssert(fetchedResults?.count == 1)
    XCTAssert(fetchedResults?.first?.relativePath == book1.relativePath)
  }

  func testFilterFolderItems() throws {
    let now = Date().timeIntervalSince1970
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    book1.lastPlayDate = Date(timeIntervalSince1970: now + 1)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    book2.lastPlayDate = Date(timeIntervalSince1970: now + 2)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    folder.lastPlayDate = Date(timeIntervalSince1970: now + 3)
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid), LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: nil)
    let book3 = StubFactory.book(dataManager: self.sut.dataManager, title: "book3", duration: 100)
    book3.lastPlayDate = Date(timeIntervalSince1970: now + 4)
    let book4 = StubFactory.book(dataManager: self.sut.dataManager, title: "book4", duration: 100)
    book4.lastPlayDate = Date(timeIntervalSince1970: now + 5)
    try self.sut.moveItems([LibraryItemRef(relativePath: book3.relativePath, uuid: book3.uuid), LibraryItemRef(relativePath: book4.relativePath, uuid: book4.uuid)], inside: folder.relativePath)
    self.sut.dataManager.saveContext()

    let fetchedNilFolders = self.sut.filterContents(at: nil, query: "folder2", scope: .folder, limit: nil, offset: nil)

    XCTAssert(fetchedNilFolders?.count == 0)

    let fetchedFolders = self.sut.filterContents(at: nil, query: "folder", scope: .folder, limit: nil, offset: nil)

    XCTAssert(fetchedFolders?.count == 1)

    let fetchedResults = self.sut.filterContents(
      at: folder.relativePath,
      query: nil,
      scope: .book,
      limit: nil,
      offset: nil
    )

    XCTAssert(fetchedResults?.count == 2)
    XCTAssert(fetchedResults?.first?.relativePath == book4.relativePath)
    XCTAssert(fetchedResults?.last?.relativePath == book3.relativePath)
  }

  func testFilterContentsSearchesFolderSubtreeRecursively() throws {
    let parent = try StubFactory.folder(dataManager: self.sut.dataManager, title: "Parent")
    try self.sut.moveItems([LibraryItemRef(relativePath: parent.relativePath, uuid: parent.uuid)], inside: nil)

    let child = try StubFactory.folder(dataManager: self.sut.dataManager, title: "Child")
    try self.sut.moveItems([LibraryItemRef(relativePath: child.relativePath, uuid: child.uuid)], inside: parent.relativePath)

    let nestedBook = StubFactory.book(dataManager: self.sut.dataManager, title: "nestedBook", duration: 100)
    try self.sut.moveItems([LibraryItemRef(relativePath: nestedBook.relativePath, uuid: nestedBook.uuid)], inside: child.relativePath)
    self.sut.dataManager.saveContext()

    // A book two levels deep is found when searching the parent folder (recursive subtree).
    let nestedResults = self.sut.filterContents(at: parent.relativePath, query: "nestedBook", scope: .book, limit: nil, offset: nil)

    XCTAssert(nestedResults?.count == 1)
    XCTAssert(nestedResults?.first?.relativePath == nestedBook.relativePath)
  }

  func testFilterContentsExcludesSiblingFolderWithSharedPrefix() throws {
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "Folder")
    let folderTwo = try StubFactory.folder(dataManager: self.sut.dataManager, title: "FolderTwo")
    try self.sut.moveItems([
      LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid),
      LibraryItemRef(relativePath: folderTwo.relativePath, uuid: folderTwo.uuid),
    ], inside: nil)

    let bookA = StubFactory.book(dataManager: self.sut.dataManager, title: "bookA", duration: 100)
    try self.sut.moveItems([LibraryItemRef(relativePath: bookA.relativePath, uuid: bookA.uuid)], inside: folder.relativePath)
    let bookB = StubFactory.book(dataManager: self.sut.dataManager, title: "bookB", duration: 100)
    try self.sut.moveItems([LibraryItemRef(relativePath: bookB.relativePath, uuid: bookB.uuid)], inside: folderTwo.relativePath)
    self.sut.dataManager.saveContext()

    // Scoping to "Folder" must not leak items from the prefix-sharing sibling "FolderTwo".
    let results = self.sut.filterContents(at: folder.relativePath, query: nil, scope: .book, limit: nil, offset: nil)

    XCTAssert(results?.count == 1)
    XCTAssert(results?.first?.relativePath == bookA.relativePath)
  }

  func testFilterContentsGlobalSearchAcrossFolders() throws {
    let rootBook = StubFactory.book(dataManager: self.sut.dataManager, title: "alphaRoot", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    try self.sut.moveItems([
      LibraryItemRef(relativePath: rootBook.relativePath, uuid: rootBook.uuid),
      LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid),
    ], inside: nil)
    let nestedBook = StubFactory.book(dataManager: self.sut.dataManager, title: "alphaNested", duration: 100)
    try self.sut.moveItems([LibraryItemRef(relativePath: nestedBook.relativePath, uuid: nestedBook.uuid)], inside: folder.relativePath)
    self.sut.dataManager.saveContext()

    // A nil path searches the whole library, matching books at the root and inside folders.
    let results = self.sut.filterContents(at: nil, query: "alpha", scope: .book, limit: nil, offset: nil)

    XCTAssert(results?.count == 2)
  }

  func testFilterContentsNilScopeReturnsBooksAndFolders() throws {
    let book = StubFactory.book(dataManager: self.sut.dataManager, title: "matchBook", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "matchFolder")
    try self.sut.moveItems([
      LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid),
      LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid),
    ], inside: nil)
    self.sut.dataManager.saveContext()

    // A nil scope matches all item types.
    let all = self.sut.filterContents(at: nil, query: "match", scope: nil, limit: nil, offset: nil)
    XCTAssert(all?.count == 2)

    let onlyBooks = self.sut.filterContents(at: nil, query: "match", scope: .book, limit: nil, offset: nil)
    XCTAssert(onlyBooks?.count == 1)
    XCTAssert(onlyBooks?.first?.relativePath == book.relativePath)

    let onlyFolders = self.sut.filterContents(at: nil, query: "match", scope: .folder, limit: nil, offset: nil)
    XCTAssert(onlyFolders?.count == 1)
    XCTAssert(onlyFolders?.first?.relativePath == folder.relativePath)
  }

  func testFilterContentsMatchesOriginalFileName() throws {
    let book = StubFactory.book(dataManager: self.sut.dataManager, title: "Pride and Prejudice", duration: 100)
    try self.sut.moveItems([LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid)], inside: nil)
    self.sut.dataManager.saveContext()

    // The title/details don't contain ".txt"; the match comes from originalFileName.
    let results = self.sut.filterContents(at: nil, query: ".txt", scope: .book, limit: nil, offset: nil)

    XCTAssert(results?.count == 1)
    XCTAssert(results?.first?.relativePath == book.relativePath)
  }
  // swiftlint:enable force_cast
}

// MARK: - Import Directory Tests

class ImportDirectoryTests: LibraryServiceTests {
  /// Test that importing a directory creates a Folder entity and attaches its file contents
  func testImportDirectoryCreatesFolderWithContents() async throws {
    let library = self.sut.getLibrary()
    let processedFolder = DataManager.getProcessedFolderURL()

    // Create a directory with files inside in the processed folder
    let folderURL = try DataTestUtils.generateTestFolder(name: "test-audiobook", destinationFolder: processedFolder)
    let bookContents = "bookcontents".data(using: .utf8)!
    DataTestUtils.generateTestFile(name: "chapter1.txt", contents: bookContents, destinationFolder: folderURL)
    DataTestUtils.generateTestFile(name: "chapter2.txt", contents: bookContents, destinationFolder: folderURL)
    DataTestUtils.generateTestFile(name: "chapter3.txt", contents: bookContents, destinationFolder: folderURL)

    let processedItems = await self.sut.insertItems(from: [folderURL])

    // Should create 1 folder at library level
    XCTAssertEqual(processedItems.count, 1)
    XCTAssertEqual(processedItems.first?.type, .folder)
    XCTAssertEqual(library.items?.count, 1)

    // The folder should contain 3 books
    let folder = self.sut.getItem(with: "test-audiobook") as? Folder
    XCTAssertNotNil(folder)
    XCTAssertEqual(folder?.items?.count, 3)

    // Verify contents are fetchable
    let contents = self.sut.fetchContents(at: "test-audiobook", limit: nil, offset: nil)
    XCTAssertEqual(contents?.count, 3)
  }

  /// Test that importing a single directory with one file works correctly
  func testImportDirectoryWithSingleFile() async throws {
    let library = self.sut.getLibrary()
    let processedFolder = DataManager.getProcessedFolderURL()

    let folderURL = try DataTestUtils.generateTestFolder(name: "single-book-folder", destinationFolder: processedFolder)
    let bookContents = "bookcontents".data(using: .utf8)!
    DataTestUtils.generateTestFile(name: "book.txt", contents: bookContents, destinationFolder: folderURL)

    let processedItems = await self.sut.insertItems(from: [folderURL])

    XCTAssertEqual(processedItems.count, 1)
    XCTAssertEqual(library.items?.count, 1)

    let folder = self.sut.getItem(with: "single-book-folder") as? Folder
    XCTAssertNotNil(folder)
    XCTAssertEqual(folder?.items?.count, 1)
  }

  /// Test that importing a directory and then moving it into another folder works correctly
  /// (no ghost folder at root, correct file count)
  func testImportDirectoryThenMoveToFolder() async throws {
    let library = self.sut.getLibrary()
    let processedFolder = DataManager.getProcessedFolderURL()

    // Create destination folder
    _ = try self.sut.createFolder(with: "destination", inside: nil)
    XCTAssertEqual(library.items?.count, 1)

    // Import a directory with files
    let folderURL = try DataTestUtils.generateTestFolder(name: "imported-folder", destinationFolder: processedFolder)
    let bookContents = "bookcontents".data(using: .utf8)!
    DataTestUtils.generateTestFile(name: "file1.txt", contents: bookContents, destinationFolder: folderURL)
    DataTestUtils.generateTestFile(name: "file2.txt", contents: bookContents, destinationFolder: folderURL)

    let processedItems = await self.sut.insertItems(from: [folderURL])
    let itemIdentifiers = processedItems.map { LibraryItemRef(relativePath: $0.relativePath, uuid: $0.uuid) }

    XCTAssertEqual(library.items?.count, 2) // destination + imported-folder

    // Move imported items into destination folder
    try self.sut.moveItems(itemIdentifiers, inside: "destination")

    // Library should only have the destination folder (no ghost)
    XCTAssertEqual(library.items?.count, 1)

    let destination = self.sut.getItem(with: "destination") as? Folder
    XCTAssertNotNil(destination)
    XCTAssertEqual(destination?.items?.count, 1)

    // The moved folder should still have its contents
    let movedFolder = self.sut.getItem(with: "destination/imported-folder") as? Folder
    XCTAssertNotNil(movedFolder)
    XCTAssertEqual(movedFolder?.items?.count, 2)

    // Verify folder details are rebuilt correctly
    let contents = self.sut.fetchContents(at: "destination/imported-folder", limit: nil, offset: nil)
    XCTAssertEqual(contents?.count, 2)
  }

  /// Test that importing multiple files and a directory together works correctly
  func testImportMixedFilesAndDirectory() async throws {
    let library = self.sut.getLibrary()
    let processedFolder = DataManager.getProcessedFolderURL()

    let bookContents = "bookcontents".data(using: .utf8)!

    // Create a standalone file
    let standaloneFile = DataTestUtils.generateTestFile(name: "standalone.txt", contents: bookContents, destinationFolder: processedFolder)

    // Create a directory with files
    let folderURL = try DataTestUtils.generateTestFolder(name: "album", destinationFolder: processedFolder)
    DataTestUtils.generateTestFile(name: "track1.txt", contents: bookContents, destinationFolder: folderURL)
    DataTestUtils.generateTestFile(name: "track2.txt", contents: bookContents, destinationFolder: folderURL)

    let processedItems = await self.sut.insertItems(from: [standaloneFile, folderURL])

    // Should have 2 items at library level: 1 book + 1 folder
    XCTAssertEqual(processedItems.count, 2)
    XCTAssertEqual(library.items?.count, 2)

    let folder = self.sut.getItem(with: "album") as? Folder
    XCTAssertNotNil(folder)
    XCTAssertEqual(folder?.items?.count, 2)
  }
}

// MARK: - Relationship Cleanup Tests

class RelationshipCleanupTests: LibraryServiceTests {
  /// Test that hasItemProperty correctly detects the library relationship
  func testHasItemPropertyDetectsLibraryRelationship() {
    let library = self.sut.getLibrary()
    let book = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    library.addToItems(book)
    self.sut.dataManager.saveContext()

    let context = self.sut.dataManager.getContext()
    let hasLibrary = self.sut.hasItemProperty(
      "library",
      relativePath: book.relativePath,
      context: context
    )
    XCTAssertTrue(hasLibrary)
  }

  /// Test that hasItemProperty correctly returns false when item has no library relationship
  func testHasItemPropertyReturnsFalseWithoutLibraryRelationship() throws {
    let book = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    folder.addToItems(book)
    self.sut.dataManager.saveContext()

    let context = self.sut.dataManager.getContext()
    let hasLibrary = self.sut.hasItemProperty(
      "library",
      relativePath: book.relativePath,
      context: context
    )
    XCTAssertFalse(hasLibrary)
  }

  /// Test that hasItemProperty correctly detects the folder relationship
  func testHasItemPropertyDetectsFolderRelationship() throws {
    let book = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    folder.addToItems(book)
    self.sut.dataManager.saveContext()

    let context = self.sut.dataManager.getContext()
    let hasFolder = self.sut.hasItemProperty(
      "folder",
      relativePath: book.relativePath,
      context: context
    )
    XCTAssertTrue(hasFolder)
  }

  /// Test that moving an item from library to folder clears the library relationship
  func testMoveToFolderClearsLibraryRelationship() throws {
    let library = self.sut.getLibrary()
    let book = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    library.addToItems(book)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")
    library.addToItems(folder)
    self.sut.dataManager.saveContext()

    XCTAssertNotNil(book.library)
    XCTAssertEqual(library.items?.count, 2)

    try self.sut.moveItems([LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid)], inside: folder.relativePath)

    // Book should no longer have a library relationship
    XCTAssertNil(book.library)
    // Book should be inside the folder
    XCTAssertNotNil(book.folder)
    XCTAssertEqual(library.items?.count, 1)
    XCTAssertEqual(folder.items?.count, 1)
  }

  /// Test that moving an item from folder back to library clears the folder relationship
  func testMoveToLibraryClearsFolderRelationship() throws {
    let library = self.sut.getLibrary()
    let book = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder")

    // Use moveItems to properly set up relationships and relativePaths
    try self.sut.moveItems([LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid), LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: nil)
    try self.sut.moveItems([LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid)], inside: folder.relativePath)

    XCTAssertNotNil(book.folder)
    XCTAssertEqual(library.items?.count, 1)
    XCTAssertEqual(folder.items?.count, 1)

    try self.sut.moveItems([LibraryItemRef(relativePath: "folder/book1.txt", uuid: "")], inside: nil)

    // Book should no longer have a folder relationship
    XCTAssertNil(book.folder)
    // Book should be in the library
    XCTAssertNotNil(book.library)
    XCTAssertEqual(library.items?.count, 2)
    XCTAssertEqual(folder.items?.count, 0)
  }

  /// Test that a folder with contents moved into another folder keeps its count
  func testMoveFolderKeepsItsCount() throws {
    let library = self.sut.getLibrary()

    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    let innerFolder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "inner")
    let outerFolder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "outer")

    try self.sut.moveItems(
      [LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid), LibraryItemRef(relativePath: innerFolder.relativePath, uuid: innerFolder.uuid), LibraryItemRef(relativePath: outerFolder.relativePath, uuid: outerFolder.uuid)],
      inside: nil
    )
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)], inside: innerFolder.relativePath)

    XCTAssertEqual(innerFolder.items?.count, 2)

    // Move inner folder into outer folder
    try self.sut.moveItems([LibraryItemRef(relativePath: innerFolder.relativePath, uuid: innerFolder.uuid)], inside: outerFolder.relativePath)

    XCTAssertEqual(library.items?.count, 1)
    XCTAssertEqual(outerFolder.items?.count, 1)

    let movedFolder = self.sut.getItem(with: "outer/inner") as? Folder
    XCTAssertNotNil(movedFolder)
    XCTAssertNotNil(movedFolder?.details)
    XCTAssert(movedFolder?.details?.contains("2") == true)
  }

  /// A volume's author and progress are its own. A move used to replace them with its file count and its files'
  /// progress, and sent that to the user's other devices
  func testMovingAVolumeKeepsItsAuthorAndProgress() throws {
    _ = sut.getLibrary()
    let volume = try makeVolume("Dune", files: 2)
    _ = try sut.createFolder(with: "Shelf", inside: nil)
    XCTAssertEqual(sut.getSimpleItem(with: "Dune")?.details, String.localizedStringWithFormat("files_title".localized, 2))
    sut.updateDetails(at: "Dune", details: "Frank Herbert")
    sut.updatePlaybackTime(relativePath: "Dune", time: 64, date: Date(), scheduleSave: false)
    var updatedPaths = [String]()
    let subscription = sut.immediateProgressUpdatePublisher.sink { update in
      if let path = update["relativePath"] as? String { updatedPaths.append(path) }
    }
    defer { subscription.cancel() }

    for (from, folder) in [("Dune", "Shelf"), ("Shelf/Dune", nil)] {
      try sut.moveItems([LibraryItemRef(relativePath: from, uuid: volume.uuid)], inside: folder)

      let moved = try XCTUnwrap(sut.getSimpleItem(with: folder.map { "\($0)/Dune" } ?? "Dune"))
      XCTAssertEqual(moved.details, "Frank Herbert")
      XCTAssertEqual(moved.percentCompleted, 32)
      XCTAssertEqual(moved.duration, 200)
    }

    // Nothing about the volume is sent: another device may have a newer author. The folder it was in is recounted
    XCTAssertEqual(Set(updatedPaths), ["Shelf"])
    XCTAssertEqual(sut.getSimpleItem(with: "Shelf")?.details, String.localizedStringWithFormat("files_title".localized, 0))
  }

  /// A folder synced from another device has no contents here until it's opened: a move counted 0 files in it, and
  /// sent that to the user's other devices
  func testMovingAFolderNotOpenedYetKeepsItsCount() throws {
    _ = sut.getLibrary()
    let synced = try StubFactory.folder(dataManager: sut.dataManager, title: "Fantasy")
    synced.details = "40 Files"
    synced.percentCompleted = 25
    synced.duration = 1_000
    sut.getLibrary().addToItems(synced)
    _ = try sut.createFolder(with: "Shelf", inside: nil)

    try sut.moveItems([LibraryItemRef(relativePath: "Fantasy", uuid: synced.uuid)], inside: "Shelf")

    let moved = try XCTUnwrap(sut.getSimpleItem(with: "Shelf/Fantasy"))
    XCTAssertEqual(moved.details, "40 Files")
    XCTAssertEqual(moved.percentCompleted, 25)
    XCTAssertEqual(moved.duration, 1_000)
    // The folder it landed in counts it as it is
    let shelf = try XCTUnwrap(sut.getSimpleItem(with: "Shelf"))
    XCTAssertEqual(shelf.details, String.localizedStringWithFormat("files_title".localized, 1))
    XCTAssertEqual(shelf.percentCompleted, 25)
    XCTAssertEqual(shelf.duration, 1_000)
  }

  /// A volume made as the app does: a folder, its files moved in, then turned into one
  private func makeVolume(_ title: String, files: Int) throws -> SimpleLibraryItem {
    let folder = try sut.createFolder(with: title, inside: nil)
    let books = (1...files).map {
      StubFactory.book(dataManager: sut.dataManager, title: "\(title) \($0)", duration: 100)
    }
    try sut.moveItems(
      books.map { LibraryItemRef(relativePath: $0.relativePath, uuid: $0.uuid) },
      inside: folder.relativePath
    )
    try sut.updateFolder(at: folder.relativePath, type: .bound)
    sut.rebuildFolderDetails(folder.relativePath)
    return folder
  }

  /// Test moving between folders doesn't create ghost items
  func testMoveBetweenFoldersNoGhostItems() throws {
    let library = self.sut.getLibrary()

    let book = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    let folder1 = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder1")
    let folder2 = try StubFactory.folder(dataManager: self.sut.dataManager, title: "folder2")

    try self.sut.moveItems(
      [LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid), LibraryItemRef(relativePath: folder1.relativePath, uuid: folder1.uuid), LibraryItemRef(relativePath: folder2.relativePath, uuid: folder2.uuid)],
      inside: nil
    )
    try self.sut.moveItems([LibraryItemRef(relativePath: book.relativePath, uuid: book.uuid)], inside: folder1.relativePath)

    XCTAssertEqual(library.items?.count, 2)
    XCTAssertEqual(folder1.items?.count, 1)
    XCTAssertEqual(folder2.items?.count, 0)

    // Move book from folder1 to folder2
    try self.sut.moveItems([LibraryItemRef(relativePath: "folder1/book1.txt", uuid: "")], inside: folder2.relativePath)

    // No ghost items — library should still have exactly 2 folders
    XCTAssertEqual(library.items?.count, 2)
    XCTAssertEqual(folder1.items?.count, 0)
    XCTAssertEqual(folder2.items?.count, 1)

    // Verify the book is not still linked to the library
    let context = self.sut.dataManager.getContext()
    let hasLibrary = self.sut.hasItemProperty(
      "library",
      relativePath: "folder2/book1.txt",
      context: context
    )
    XCTAssertFalse(hasLibrary)
  }
}

// MARK: - Search Tests

class SearchTests: LibraryServiceTests {
  func testSearchAllBooksReturnsEmptyForNoMatches() throws {
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid)], inside: nil)
    self.sut.dataManager.saveContext()

    let results = self.sut.searchAllBooks(query: "nonexistent", limit: nil, offset: nil)

    XCTAssert(results?.count == 0)
  }

  func testSearchAllBooksByTitle() throws {
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "Swift Programming", duration: 100)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "Python Guide", duration: 100)
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)], inside: nil)
    self.sut.dataManager.saveContext()

    let results = self.sut.searchAllBooks(query: "Swift", limit: nil, offset: nil)

    XCTAssert(results?.count == 1)
    XCTAssert(results?.first?.title == "Swift Programming")
  }

  func testSearchAllBooksByAuthorDetails() throws {
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    book1.details = "John Smith"
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    book2.details = "Jane Doe"
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)], inside: nil)
    self.sut.dataManager.saveContext()

    let results = self.sut.searchAllBooks(query: "John", limit: nil, offset: nil)

    XCTAssert(results?.count == 1)
    XCTAssert(results?.first?.details == "John Smith")
  }

  func testSearchAllBooksMatchesBothTitleAndDetails() throws {
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "John's Adventures", duration: 100)
    book1.details = "Unknown Author"
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "Mystery Book", duration: 100)
    book2.details = "John Smith"
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)], inside: nil)
    self.sut.dataManager.saveContext()

    let results = self.sut.searchAllBooks(query: "John", limit: nil, offset: nil)

    XCTAssert(results?.count == 2)
  }

  func testSearchAllBooksExcludesFolders() throws {
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "test-book", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "test-folder")
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: nil)
    self.sut.dataManager.saveContext()

    let results = self.sut.searchAllBooks(query: "test", limit: nil, offset: nil)

    XCTAssert(results?.count == 1)
    XCTAssert(results?.first?.type == .book)
  }

  func testSearchAllBooksIncludesBoundBooks() throws {
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "chapter1", duration: 100)
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "chapter2", duration: 100)
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "bound-book")
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)], inside: folder.relativePath)
    try self.sut.moveItems([LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: nil)

    // Convert folder to bound book
    try self.sut.updateFolder(at: folder.relativePath, type: .bound)
    self.sut.dataManager.saveContext()

    let results = self.sut.searchAllBooks(query: "bound", limit: nil, offset: nil)

    XCTAssert(results?.count == 1)
    XCTAssert(results?.first?.type == .bound)
  }

  func testSearchAllBooksFindsChildrenInsideBoundBooks() throws {
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "chapter1", duration: 100)
    book1.details = "Famous Author"
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "chapter2", duration: 100)
    book2.details = "Famous Author"
    let folder = try StubFactory.folder(dataManager: self.sut.dataManager, title: "bound-book")
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)], inside: folder.relativePath)
    try self.sut.moveItems([LibraryItemRef(relativePath: folder.relativePath, uuid: folder.uuid)], inside: nil)

    // Convert folder to bound book
    try self.sut.updateFolder(at: folder.relativePath, type: .bound)
    self.sut.dataManager.saveContext()

    // Search by author should find child books inside bound folder
    let results = self.sut.searchAllBooks(query: "Famous Author", limit: nil, offset: nil)

    XCTAssert(results?.count == 2)
    XCTAssert(results?.allSatisfy { $0.details == "Famous Author" } == true)
  }

  func testFilterContentsByAuthorDetails() throws {
    let book1 = StubFactory.book(dataManager: self.sut.dataManager, title: "book1", duration: 100)
    book1.details = "Stephen King"
    let book2 = StubFactory.book(dataManager: self.sut.dataManager, title: "book2", duration: 100)
    book2.details = "J.K. Rowling"
    try self.sut.moveItems([LibraryItemRef(relativePath: book1.relativePath, uuid: book1.uuid), LibraryItemRef(relativePath: book2.relativePath, uuid: book2.uuid)], inside: nil)
    self.sut.dataManager.saveContext()

    let results = self.sut.filterContents(at: nil, query: "Stephen", scope: .book, limit: nil, offset: nil)

    XCTAssert(results?.count == 1)
    XCTAssert(results?.first?.details == "Stephen King")
  }
}

class RegisterExistingProcessedItemsTests: LibraryServiceTests {
  /// File sideloaded into Processed root: registration creates a single Book at the library root.
  func testRegisterFileAtProcessedRoot() async throws {
    let processedFolder = DataManager.getProcessedFolderURL()
    let bookContents = "bookcontents".data(using: .utf8)!
    let fileURL = DataTestUtils.generateTestFile(
      name: "sideloaded.txt",
      contents: bookContents,
      destinationFolder: processedFolder
    )

    let registered = await self.sut.registerExistingProcessedItems(at: [fileURL])

    XCTAssertEqual(registered.count, 1)
    XCTAssertEqual(registered.first?.relativePath, "sideloaded.txt")
    XCTAssertNotNil(self.sut.getItem(with: "sideloaded.txt"))
  }

  /// File sideloaded into a nested directory whose parents are not yet in CoreData: registration
  /// creates the missing ancestor folders and inserts the leaf under the deepest one.
  func testRegisterFileWithMissingAncestorFolders() async throws {
    let processedFolder = DataManager.getProcessedFolderURL()
    let bookContents = "bookcontents".data(using: .utf8)!

    let authorsFolder = try DataTestUtils.generateTestFolder(name: "Authors", destinationFolder: processedFolder)
    let joeFolder = try DataTestUtils.generateTestFolder(name: "Joe", destinationFolder: authorsFolder)
    let fileURL = DataTestUtils.generateTestFile(
      name: "Book.txt",
      contents: bookContents,
      destinationFolder: joeFolder
    )

    let registered = await self.sut.registerExistingProcessedItems(at: [fileURL])

    XCTAssertEqual(registered.count, 1)
    XCTAssertEqual(registered.first?.relativePath, "Authors/Joe/Book.txt")
    XCTAssertNotNil(self.sut.getItem(with: "Authors") as? Folder)
    XCTAssertNotNil(self.sut.getItem(with: "Authors/Joe") as? Folder)
    XCTAssertNotNil(self.sut.getItem(with: "Authors/Joe/Book.txt"))
  }

  /// Registering a URL that already has a CoreData entry returns nothing and creates no duplicates.
  func testRegisterAlreadyRegisteredFileIsNoOp() async throws {
    let processedFolder = DataManager.getProcessedFolderURL()
    let bookContents = "bookcontents".data(using: .utf8)!
    let fileURL = DataTestUtils.generateTestFile(
      name: "already.txt",
      contents: bookContents,
      destinationFolder: processedFolder
    )

    let firstPass = await self.sut.insertItems(from: [fileURL])
    XCTAssertEqual(firstPass.count, 1)

    let secondPass = await self.sut.registerExistingProcessedItems(at: [fileURL])
    XCTAssertEqual(secondPass.count, 0)

    let library = self.sut.getLibrary()
    XCTAssertEqual(library.items?.count, 1)
  }

  /// Picking a registered folder whose disk contains an unregistered child should add the child
  /// without creating a duplicate folder entry.
  func testRegisterRegisteredFolderRecursesIntoUnregisteredChildren() async throws {
    let processedFolder = DataManager.getProcessedFolderURL()
    let bookContents = "bookcontents".data(using: .utf8)!

    let folderURL = try DataTestUtils.generateTestFolder(name: "Mistborn", destinationFolder: processedFolder)
    _ = DataTestUtils.generateTestFile(name: "book1.txt", contents: bookContents, destinationFolder: folderURL)

    _ = await self.sut.insertItems(from: [folderURL])
    XCTAssertNotNil(self.sut.getItem(with: "Mistborn") as? Folder)
    XCTAssertNotNil(self.sut.getItem(with: "Mistborn/book1.txt"))

    // Drop a second file into the existing folder *after* the initial import.
    _ = DataTestUtils.generateTestFile(name: "book2.txt", contents: bookContents, destinationFolder: folderURL)

    let registered = await self.sut.registerExistingProcessedItems(at: [folderURL])

    XCTAssertEqual(registered.count, 1)
    XCTAssertEqual(registered.first?.relativePath, "Mistborn/book2.txt")
    XCTAssertNotNil(self.sut.getItem(with: "Mistborn/book2.txt"))

    // No duplicate folder, registered child is untouched.
    let library = self.sut.getLibrary()
    XCTAssertEqual(library.items?.count, 1)
    let folder = self.sut.getItem(with: "Mistborn") as? Folder
    XCTAssertEqual(folder?.items?.count, 2)
  }

  /// An orphaned Book (entity with valid relativePath but no library/folder relationship)
  /// should be relinked to the library hierarchy when registered.
  func testRegisterRelinksOrphanedBook() async throws {
    let processedFolder = DataManager.getProcessedFolderURL()
    let bookContents = "bookcontents".data(using: .utf8)!
    let fileURL = DataTestUtils.generateTestFile(
      name: "orphan.txt",
      contents: bookContents,
      destinationFolder: processedFolder
    )

    // Insert normally, then detach from library to simulate the orphan state.
    let initial = await self.sut.insertItems(from: [fileURL])
    XCTAssertEqual(initial.count, 1)
    let book = try XCTUnwrap(self.sut.getItem(with: "orphan.txt") as? Book)
    let library = self.sut.getLibrary()
    library.removeFromItems(book)
    book.library = nil
    self.sut.dataManager.saveContext()

    XCTAssertNil(book.getLibrary())
    XCTAssertEqual(library.items?.count, 0)

    // Picking the same file via the register flow should reattach the orphan.
    let registered = await self.sut.registerExistingProcessedItems(at: [fileURL])

    XCTAssertEqual(registered.count, 1)
    XCTAssertEqual(registered.first?.relativePath, "orphan.txt")
    XCTAssertNotNil(book.getLibrary())
    XCTAssertEqual(library.items?.count, 1)
  }
}

/// External-resource service logic: link/dedup, removal, provider-scoped lookup,
/// and the two-way progress sync (add/remove/reconcile paths for the media-server
/// ExternalResource entity added in model v12).
@MainActor
class LibraryServiceExternalResourceTests: XCTestCase {
  var sut: LibraryService!

  override func setUp() {
    DataTestUtils.clearFolderContents(url: DataManager.getProcessedFolderURL())
    let dataManager = DataManager(coreDataStack: CoreDataStack(testPath: "/dev/null"))
    self.sut = LibraryService()
    self.sut.setup(dataManager: dataManager, audioMetadataService: AudioMetadataService())
    _ = self.sut.getLibrary()
  }

  private func makeBook(_ title: String, duration: Double = 100) -> Book {
    let book = StubFactory.book(dataManager: sut.dataManager, title: title, duration: duration)
    sut.getLibraryReference().addToItems(book)
    sut.dataManager.saveContext()
    return book
  }

  func testSetExternalResourceLinksAndSkipsDuplicates() async {
    let book = makeBook("external-1")

    let linked = await sut.setExternalResource(providerName: "jellyfin", providerId: "prov-1", hostId: nil, for: book.uuid)
    XCTAssertEqual(linked?.providerId, "prov-1")

    // Linking the same (provider, providerId) again is a no-op
    let duplicate = await sut.setExternalResource(providerName: "jellyfin", providerId: "prov-1", hostId: nil, for: book.uuid)
    XCTAssertNil(duplicate)

    let resources = await sut.getExternalResources(for: book.relativePath)
    XCTAssertEqual(resources.count, 1)
    XCTAssertEqual(resources.first?.providerName, "jellyfin")
  }

  func testSetExternalResourceForUnknownUuidReturnsNil() async {
    let missing = await sut.setExternalResource(providerName: "jellyfin", providerId: "prov-x", hostId: nil, for: UUID().uuidString)
    XCTAssertNil(missing)
  }

  func testRemoveExternalResource() async {
    let book = makeBook("external-2")
    _ = await sut.setExternalResource(providerName: "audiobookshelf", providerId: "abs-1", hostId: nil, for: book.uuid)

    let removedId = await sut.removeExternalResource(providerName: "audiobookshelf", for: book.uuid)
    XCTAssertEqual(removedId, "abs-1")

    let resources = await sut.getExternalResources(for: book.relativePath)
    XCTAssertTrue(resources.isEmpty)

    // Removing again is a no-op
    let second = await sut.removeExternalResource(providerName: "audiobookshelf", for: book.uuid)
    XCTAssertNil(second)
  }

  // MARK: - Media-server chapters

  private func chapters(_ spans: [(TimeInterval, TimeInterval)]) -> [ChapterMetadata] {
    spans.enumerated().map { index, span in
      ChapterMetadata(title: "Chapter \(index + 1)", start: span.0, duration: span.1, index: index + 1)
    }
  }

  func testStoreChaptersIfNeededFillsABookWithNone() async {
    let book = makeBook("external-chapters-1", duration: 1500)

    await sut.storeChaptersIfNeeded(relativePath: book.relativePath, chapters: chapters([(0, 600), (600, 900)]))

    sut.dataManager.getContext().refresh(book, mergeChanges: true)
    XCTAssertEqual(sut.getChapters(from: book.relativePath)?.map(\.title), ["Chapter 1", "Chapter 2"])
  }

  func testStoreChaptersIfNeededNeverReplacesAList() async {
    let book = makeBook("external-chapters-2", duration: 1500)
    await sut.storeChaptersIfNeeded(relativePath: book.relativePath, chapters: chapters([(0, 1500)]))

    await sut.storeChaptersIfNeeded(relativePath: book.relativePath, chapters: chapters([(0, 600), (600, 900)]))

    sut.dataManager.getContext().refresh(book, mergeChanges: true)
    XCTAssertEqual(
      sut.getChapters(from: book.relativePath)?.count,
      1,
      "a parsed list on a downloaded copy must not be overwritten by a later server refresh"
    )
  }

  func testStoreChaptersIfNeededNeverClearsAListWithAnEmptyAnswer() async {
    let book = makeBook("external-chapters-3", duration: 1500)
    await sut.storeChaptersIfNeeded(relativePath: book.relativePath, chapters: chapters([(0, 600), (600, 900)]))

    // A server that reports no chapters must not wipe what the item already has.
    await sut.storeChaptersIfNeeded(relativePath: book.relativePath, chapters: [])

    sut.dataManager.getContext().refresh(book, mergeChanges: true)
    XCTAssertEqual(sut.getChapters(from: book.relativePath)?.count, 2)
  }

  func testFindChapterlessMediaServerResourcesSkipsTheBooksWithChapters() async {
    let chaptered = makeBook("needs-nothing", duration: 1500)
    let bare = makeBook("needs-chapters", duration: 1500)
    _ = await sut.setExternalResource(providerName: "jellyfin", providerId: "jf-chaptered", hostId: nil, for: chaptered.uuid)
    _ = await sut.setExternalResource(providerName: "jellyfin", providerId: "jf-bare", hostId: nil, for: bare.uuid)
    await sut.storeChaptersIfNeeded(relativePath: chaptered.relativePath, chapters: chapters([(0, 1500)]))

    let resources = await sut.findChapterlessMediaServerResources(at: nil)

    XCTAssertEqual(
      resources.map(\.providerId),
      ["jf-bare"],
      "a book that already has chapters must not make the refresh ask for them again"
    )
  }

  func testStoreMediaServerChaptersFillsTheLinkedBook() async {
    let book = makeBook("external-chapters-4", duration: 1500)
    _ = await sut.setExternalResource(providerName: "jellyfin", providerId: "jelly-ch", hostId: nil, for: book.uuid)
    sut.dataManager.getContext().refreshAllObjects()

    sut.storeMediaServerChapters(
      providerName: "jellyfin",
      chaptersByProviderId: ["jelly-ch": chapters([(0, 600), (600, 900)])]
    )

    sut.dataManager.getContext().refresh(book, mergeChanges: true)
    XCTAssertEqual(sut.getChapters(from: book.relativePath)?.map(\.title), ["Chapter 1", "Chapter 2"])
  }

  /// The predicate filters on the provider name it was handed, so one provider's answers can
  /// never land on another provider's rows — a provider id only means something to the server
  /// that issued it.
  func testStoreMediaServerChaptersOnlyTouchesTheNamedProvider() async {
    let book = makeBook("external-7", duration: 200)
    _ = await sut.setExternalResource(providerName: "jellyfin", providerId: "shared-id", hostId: nil, for: book.uuid)
    sut.dataManager.getContext().refreshAllObjects()

    // Same providerId, different provider: an ABS batch must not fill the Jellyfin-linked book
    sut.storeMediaServerChapters(
      providerName: "audiobookshelf",
      chaptersByProviderId: ["shared-id": chapters([(0, 100), (100, 100)])]
    )

    sut.dataManager.getContext().refresh(book, mergeChanges: true)
    XCTAssertEqual(sut.getChapters(from: book.relativePath)?.count ?? 0, 0, "another provider's answer is not ours")
  }

  func testInsertItemsFromResourcesCreatesExternalBooks() async throws {
    let simpleItem = SimpleLibraryItem(
      title: "remote-book",
      details: "remote-author",
      speed: 1.0,
      currentTime: 0,
      duration: 300,
      percentCompleted: 0,
      isFinished: false,
      relativePath: "jellyfin/remote-book.m4b",
      remoteURL: nil,
      artworkURL: nil,
      orderRank: 0,
      parentFolder: nil,
      originalFileName: "remote-book.m4b",
      lastPlayDate: nil,
      type: .book,
      uuid: UUID().uuidString
    )
    let resource = SimpleExternalResource(
      providerName: "jellyfin",
      providerId: "insert-1",
      syncStatus: ExternalResource.SyncStatus.notSynced.rawValue,
      lastSyncedAt: nil,
      libraryItem: simpleItem
    )
    // A resource without a libraryItem cannot become a book row and must be skipped
    let orphan = SimpleExternalResource(
      providerName: "jellyfin",
      providerId: "insert-orphan",
      syncStatus: ExternalResource.SyncStatus.notSynced.rawValue,
      lastSyncedAt: nil
    )

    let inserted = await sut.insertItems(fromResources: [resource, orphan], inside: nil)

    XCTAssertEqual(inserted.count, 1)
    XCTAssertEqual(inserted.first?.title, "remote-book")

    // createExternalBook deliberately mints a fresh local uuid (matchUuid reconciles
    // against the server later) and names the book `<title>.<ext>`, as Android does
    XCTAssertEqual(inserted.first?.relativePath, "remote-book.m4b")
    let book = try XCTUnwrap(inserted.first)
    XCTAssertEqual(sut.findResources(for: book.uuid)?.map(\.providerId), ["insert-1"])
  }

  /// Streaming a book already in the library makes another copy, as importing a file again does:
  /// its own row, link and name (a name never has two rows: relativePath is the library's key)
  func testStreamingABookAgainMakesASeparateCopy() async throws {
    let simpleItem = SimpleLibraryItem(
      title: "twin-book",
      details: "author",
      speed: 1.0,
      currentTime: 0,
      duration: 300,
      percentCompleted: 0,
      isFinished: false,
      relativePath: "jellyfin/twin-book.m4b",
      remoteURL: nil,
      artworkURL: nil,
      orderRank: 0,
      parentFolder: nil,
      originalFileName: "twin-book.m4b",
      lastPlayDate: nil,
      type: .book,
      uuid: UUID().uuidString
    )
    let resource = SimpleExternalResource(
      providerName: "jellyfin",
      providerId: "twin-1",
      syncStatus: ExternalResource.SyncStatus.notSynced.rawValue,
      lastSyncedAt: nil,
      libraryItem: simpleItem
    )

    let firstImport = await sut.insertItems(fromResources: [resource], inside: nil)
    let secondImport = await sut.insertItems(fromResources: [resource], inside: nil)
    let first = try XCTUnwrap(firstImport.first)
    let second = try XCTUnwrap(secondImport.first)

    XCTAssertNotEqual(second.uuid, first.uuid)
    XCTAssertEqual(first.relativePath, "twin-book.m4b")
    XCTAssertEqual(second.relativePath, "twin-book-\(second.uuid.prefix(8)).m4b")
    XCTAssertEqual(sut.findResources(for: first.uuid)?.map(\.providerId), ["twin-1"])
    XCTAssertEqual(sut.findResources(for: second.uuid)?.map(\.providerId), ["twin-1"])
  }

  // MARK: - Stream imports: names and volumes (Android's VirtualImportManagerTest)

  private func streamResource(
    providerId: String,
    title: String,
    fileName: String,
    files: [ExternalStreamFile] = [],
    providerName: String = "audiobookshelf"
  ) -> SimpleExternalResource {
    SimpleExternalResource(
      providerName: providerName,
      providerId: providerId,
      syncStatus: ExternalResource.SyncStatus.stream.rawValue,
      lastSyncedAt: nil,
      hostId: "https://abs.example.com",
      libraryItem: SimpleLibraryItem(
        title: title,
        details: "The Author",
        speed: 1,
        currentTime: 0,
        duration: 300,
        percentCompleted: 0,
        isFinished: false,
        relativePath: "",
        remoteURL: nil,
        artworkURL: nil,
        orderRank: 0,
        parentFolder: nil,
        originalFileName: fileName,
        lastPlayDate: nil,
        type: .book,
        uuid: UUID().uuidString
      ),
      files: files
    )
  }

  /// Two copies of a server's book (streamed twice), and the same id under the other provider
  private func streamCopies() async throws -> (copy1: SimpleLibraryItem, copy2: SimpleLibraryItem, jellyfin: SimpleLibraryItem) {
    let resource = streamResource(providerId: "li_d", title: "Dune", fileName: "Dune.m4b")
    let first = await sut.insertItems(fromResources: [resource], inside: nil)
    let second = await sut.insertItems(fromResources: [resource], inside: nil)
    let jellyfin = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_d", title: "Emma", fileName: "Emma.m4b", providerName: "jellyfin")],
      inside: nil
    )
    return (try XCTUnwrap(first.first), try XCTUnwrap(second.first), try XCTUnwrap(jellyfin.first))
  }

  /// A finished download marks its own book's link, not another copy's or the other provider's
  func testADownloadMarksOnlyItsOwnBooksLink() async throws {
    let (copy1, copy2, jellyfin) = try await streamCopies()

    await sut.updateExternalResource(
      for: SyncableExternalResource(
        providerName: "audiobookshelf",
        providerId: "li_d",
        syncStatus: ExternalResource.SyncStatus.stream.rawValue,
        lastSyncedAt: nil,
        processedFile: true,
        hostId: nil
      ),
      itemUuid: copy2.uuid
    )

    // Read where the update saved: the view context merges it a moment later
    let context = sut.dataManager.getBackgroundContext()
    let service: LibraryService = sut
    let processed = { (uuid: String) in
      context.performAndWait { (service.findResourceEntities(for: uuid, context: context) ?? []).map(\.processedFile) }
    }
    XCTAssertEqual(processed(copy2.uuid), [true])
    XCTAssertEqual(processed(copy1.uuid), [false])
    XCTAssertEqual(processed(jellyfin.uuid), [false])
  }

  /// Copies of a server's book share its server item, so its chapters reach every copy
  func testServerChaptersReachEveryCopy() async throws {
    let (copy1, copy2, jellyfin) = try await streamCopies()

    sut.storeMediaServerChapters(
      providerName: "audiobookshelf",
      chaptersByProviderId: ["li_d": chapters([(0, 150), (150, 150)])]
    )

    XCTAssertEqual(sut.getChapters(from: copy1.relativePath)?.count, 2)
    XCTAssertEqual(sut.getChapters(from: copy2.relativePath)?.count, 2)
    XCTAssertEqual(sut.getChapters(from: jellyfin.relativePath)?.count ?? 0, 0, "the same id under the other provider")
  }

  /// relativePath is the library's key, and an offloaded book is restored by its file name, so
  /// a name a book already has anywhere gets part of the new book's uuid.
  func testAStreamedBookWhoseNameIsTakenGetsPartOfItsUuid() async throws {
    let folder = try sut.createFolder(with: "Shelf", inside: nil)
    let first = await sut.insertItems(fromResources: [streamResource(providerId: "li_1", title: "Dune", fileName: "Dune.m4b")], inside: nil)
    try sut.moveItems([LibraryItemRef(relativePath: "Dune.m4b", uuid: first[0].uuid)], inside: folder.relativePath)

    let second = await sut.insertItems(fromResources: [streamResource(providerId: "li_2", title: "Dune", fileName: "Dune.m4b")], inside: nil)

    let path = try XCTUnwrap(second.first?.relativePath)
    XCTAssertEqual(path, "Dune-\(second[0].uuid.prefix(8)).m4b")
    XCTAssertEqual(second.first?.originalFileName, "Dune.m4b")
  }

  /// Android compares names ignoring case, and so does the restore-by-name lookup
  func testANameTakenInAnotherCaseIsTaken() async throws {
    _ = await sut.insertItems(fromResources: [streamResource(providerId: "li_a", title: "dune", fileName: "dune.m4b")], inside: nil)

    let second = await sut.insertItems(fromResources: [streamResource(providerId: "li_b", title: "Dune", fileName: "Dune.m4b")], inside: nil)

    XCTAssertEqual(second.first?.relativePath, "Dune-\(second[0].uuid.prefix(8)).m4b")
  }

  /// A streamed volume has no folder on disk: renaming it must still move its books' paths.
  func testAStreamedVolumeCanBeRenamed() async throws {
    let files = [
      ExternalStreamFile(path: "api/items/li_r/file/1", name: "01.mp3", duration: 10),
      ExternalStreamFile(path: "api/items/li_r/file/2", name: "02.mp3", duration: 10),
    ]
    let inserted = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_r", title: "Old", fileName: "Old.mp3", files: files)],
      inside: nil
    )
    let volume = try XCTUnwrap(inserted.first)

    let newPath = try sut.renameFolder(at: volume.relativePath, with: "New")

    XCTAssertEqual(newPath, "New")
    XCTAssertEqual(
      sut.fetchContents(at: "New", limit: nil, offset: nil)?.map(\.relativePath),
      ["New/01.mp3", "New/02.mp3"]
    )

    // Without a folder on disk to clash with, the library is what stops a twin path
    _ = try sut.createFolder(with: "Taken", inside: nil)
    XCTAssertThrowsError(try sut.renameFolder(at: "New", with: "Taken"))
    XCTAssertEqual(sut.fetchContents(at: "New", limit: nil, offset: nil)?.count, 2)
  }

  /// An item made of several files is a volume: a bound folder named after the title holding
  /// the link, one book per file in the server's order, named by its flattened path.
  func testAnItemWithSeveralFilesImportsAsAVolume() async throws {
    let files = [
      ExternalStreamFile(path: "api/items/li_v/file/1", name: "Disc 1/01.mp3", duration: 10),
      ExternalStreamFile(path: "api/items/li_v/file/2", name: "Disc 2/01.mp3", duration: 20),
      ExternalStreamFile(path: "api/items/li_v/file/3", name: "Disc 1 - 01.mp3", duration: 5),
    ]

    let inserted = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_v", title: "Big: Book", fileName: "Big: Book.mp3", files: files)],
      inside: nil
    )

    let volume = try XCTUnwrap(inserted.first)
    XCTAssertEqual(volume.type, .bound)
    XCTAssertEqual(volume.relativePath, "Big_ Book")
    XCTAssertEqual(volume.title, "Big: Book")
    XCTAssertEqual(volume.duration, 35, accuracy: 0.01)
    XCTAssertEqual(sut.findResources(for: volume.uuid)?.map(\.providerId), ["li_v"])

    let books = try XCTUnwrap(sut.fetchContents(at: volume.relativePath, limit: nil, offset: nil))
    XCTAssertEqual(books.map(\.relativePath), [
      "Big_ Book/Disc 1 - 01.mp3",
      "Big_ Book/Disc 2 - 01.mp3",
      "Big_ Book/Disc 1 - 01-2.mp3",
    ])
    XCTAssertEqual(books.map(\.title), ["Disc 1 - 01", "Disc 2 - 01", "Disc 1 - 01-2"])
    XCTAssertEqual(books.map(\.duration), [10, 20, 5])
    XCTAssertEqual(books.map(\.details), ["The Author", "The Author", "The Author"])
    XCTAssertTrue(books.allSatisfy { $0.externalResources?.isEmpty ?? true }, "the link is on the volume only")
  }

  func testAVolumeWhosePathIsTakenGetsPartOfItsUuid() async throws {
    _ = try sut.createFolder(with: "Golf", inside: nil)
    let files = [
      ExternalStreamFile(path: "api/items/li_g/file/1", name: "01.mp3", duration: 10),
      ExternalStreamFile(path: "api/items/li_g/file/2", name: "02.mp3", duration: 10),
    ]

    let inserted = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_g", title: "Golf", fileName: "Golf.mp3", files: files)],
      inside: nil
    )

    let volume = try XCTUnwrap(inserted.first)
    XCTAssertEqual(volume.relativePath, "Golf-\(volume.uuid.prefix(8))")
    XCTAssertEqual(sut.fetchContents(at: volume.relativePath, limit: nil, offset: nil)?.count, 2)
  }

  /// A stream import made inside a folder is created there (Android's `basePath`), not at the
  /// root and then moved: one registration each, and the folder's count includes it.
  func testAStreamedBookIsCreatedInTheBrowsedFolder() async throws {
    let shelf = try sut.createFolder(with: "Shelf", inside: nil)

    let inserted = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_f", title: "Dune", fileName: "Dune.m4b")],
      inside: shelf.relativePath
    )

    XCTAssertEqual(inserted.map(\.relativePath), ["Shelf/Dune.m4b"])
    XCTAssertEqual(sut.fetchContents(at: "Shelf", limit: nil, offset: nil)?.map(\.relativePath), ["Shelf/Dune.m4b"])
    XCTAssertNil(sut.getSimpleItem(with: "Dune.m4b"))
    XCTAssertEqual(
      sut.getSimpleItem(with: "Shelf")?.details,
      String.localizedStringWithFormat("files_title".localized, 1)
    )
  }

  /// A file name is still unique across the whole library (an offloaded book is restored by it)
  func testABookNameTakenElsewhereIsTakenInTheFolderToo() async throws {
    let shelf = try sut.createFolder(with: "Shelf", inside: nil)
    _ = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_1", title: "Dune", fileName: "Dune.m4b")],
      inside: nil
    )

    let inserted = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_2", title: "Dune", fileName: "Dune.m4b")],
      inside: shelf.relativePath
    )

    XCTAssertEqual(inserted.first?.relativePath, "Shelf/Dune-\(inserted[0].uuid.prefix(8)).m4b")
  }

  /// A volume's path is checked where it's created: a same-named item elsewhere doesn't matter
  func testAStreamedVolumeIsCreatedInTheBrowsedFolder() async throws {
    let shelf = try sut.createFolder(with: "Shelf", inside: nil)
    _ = try sut.createFolder(with: "Golf", inside: nil)
    let files = [
      ExternalStreamFile(path: "api/items/li_g/file/1", name: "01.mp3", duration: 10),
      ExternalStreamFile(path: "api/items/li_g/file/2", name: "02.mp3", duration: 10),
    ]

    let first = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_g", title: "Golf", fileName: "Golf.mp3", files: files)],
      inside: shelf.relativePath
    )
    let second = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_h", title: "Golf", fileName: "Golf.mp3", files: files)],
      inside: shelf.relativePath
    )

    let volume = try XCTUnwrap(first.first)
    XCTAssertEqual(volume.relativePath, "Shelf/Golf")
    XCTAssertEqual(volume.originalFileName, "Golf")
    XCTAssertEqual(
      sut.fetchContents(at: "Shelf/Golf", limit: nil, offset: nil)?.map(\.relativePath),
      ["Shelf/Golf/01.mp3", "Shelf/Golf/02.mp3"]
    )
    let twin = try XCTUnwrap(second.first)
    XCTAssertEqual(twin.relativePath, "Shelf/Golf-\(twin.uuid.prefix(8))")
    XCTAssertEqual(sut.fetchContents(at: "Shelf", limit: nil, offset: nil)?.count, 2)
  }

  /// A streamed copy moves to the root under its own name, not its originalFileName (the name the
  /// first copy has there)
  func testAStreamedCopyMovesToTheRootUnderItsOwnName() async throws {
    let shelf = try sut.createFolder(with: "Shelf", inside: nil)
    let resource = streamResource(providerId: "li_m", title: "Dune", fileName: "Dune.m4b")
    _ = await sut.insertItems(fromResources: [resource], inside: nil)
    let shelfImport = await sut.insertItems(fromResources: [resource], inside: shelf.relativePath)
    let copy = try XCTUnwrap(shelfImport.first)

    let outcome = try sut.moveItems([LibraryItemRef(relativePath: copy.relativePath, uuid: copy.uuid)], inside: nil)

    XCTAssertTrue(outcome.notMoved.isEmpty)
    XCTAssertEqual(sut.getItemRefs(forUuids: [copy.uuid]).first?.relativePath, "Dune-\(copy.uuid.prefix(8)).m4b")
  }

  /// Two streamed volumes named Golf: one at the root, one inside `parent`
  private func golfVolumes(inside parent: String) async throws -> SimpleLibraryItem {
    let files = [
      ExternalStreamFile(path: "api/items/li_g/file/1", name: "01.mp3", duration: 10),
      ExternalStreamFile(path: "api/items/li_g/file/2", name: "02.mp3", duration: 10),
    ]
    _ = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_g", title: "Golf", fileName: "Golf.mp3", files: files)],
      inside: nil
    )
    let inner = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_h", title: "Golf", fileName: "Golf.mp3", files: files)],
      inside: parent
    )
    return try XCTUnwrap(inner.first)
  }

  /// A streamed item has no file in the way: the library is asked whether its name is taken
  func testAStreamedVolumeWhoseNameIsTakenAtTheRootStaysWhereItIs() async throws {
    let shelf = try sut.createFolder(with: "Shelf", inside: nil)
    let volume = try await golfVolumes(inside: shelf.relativePath)
    XCTAssertEqual(volume.relativePath, "Shelf/Golf")

    let outcome = try sut.moveItems([LibraryItemRef(relativePath: volume.relativePath, uuid: volume.uuid)], inside: nil)

    XCTAssertEqual(outcome.notMoved.map(\.uuid), [volume.uuid])
    XCTAssertEqual(sut.getItemRefs(forUuids: [volume.uuid]).first?.relativePath, "Shelf/Golf")
  }

  /// "Delete folder only" is refused when a child's name is taken where they go: nothing moves, and
  /// the folder, which would take that child with it, isn't deleted
  func testDeleteFolderOnlyIsRefusedWhenAChildsNameIsTaken() async throws {
    let box = try sut.createFolder(with: "Box", inside: nil)
    _ = try await golfVolumes(inside: box.relativePath)
    let boxItem = try XCTUnwrap(sut.getSimpleItem(with: "Box"))

    XCTAssertThrowsError(try sut.delete([boxItem], mode: .shallow)) { error in
      XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
    }
    XCTAssertNotNil(sut.getSimpleItem(with: "Box"))
    XCTAssertNotNil(sut.getSimpleItem(with: "Box/Golf"))
  }

  /// The browsed folder deleted by a sync pull while the import ran: the root
  func testAStreamImportIntoAFolderThatIsGoneLandsAtTheRoot() async throws {
    let inserted = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_x", title: "Dune", fileName: "Dune.m4b")],
      inside: "Gone"
    )

    XCTAssertEqual(inserted.map(\.relativePath), ["Dune.m4b"])
    XCTAssertNotNil(sut.getSimpleItem(with: "Dune.m4b"))
  }

  /// A volume's books have no link of their own, but their files come from its media server:
  /// their registration must not ask for a file, as a linked book's doesn't.
  func testAVolumesBooksAreMediaServerBooksForSync() async throws {
    let files = [
      ExternalStreamFile(path: "api/items/li_s/file/1", name: "01.mp3", duration: 10),
      ExternalStreamFile(path: "api/items/li_s/file/2", name: "02.mp3", duration: 10),
    ]
    let insertedVolume = await sut.insertItems(
      fromResources: [streamResource(providerId: "li_s", title: "Sync", fileName: "Sync.mp3", files: files)],
      inside: nil
    )
    let volume = try XCTUnwrap(insertedVolume.first)
    let plainFolder = try sut.createFolder(with: "Plain", inside: nil)
    let plainBook = await sut.insertItems(fromResources: [streamResource(providerId: "li_p", title: "Plain Book", fileName: "Plain Book.mp3")], inside: nil)
    try sut.moveItems([LibraryItemRef(relativePath: plainBook[0].relativePath, uuid: plainBook[0].uuid)], inside: plainFolder.relativePath)
    let localBook = StubFactory.book(dataManager: sut.dataManager, title: "Local", duration: 10)
    sut.dataManager.saveContext()
    try sut.moveItems([LibraryItemRef(relativePath: localBook.relativePath, uuid: localBook.uuid)], inside: plainFolder.relativePath)
    // The sync records are read on the background context
    sut.dataManager.saveContext()

    let volumeBooks = try XCTUnwrap(sut.getAllNestedItems(inside: volume.relativePath))
    XCTAssertEqual(volumeBooks.map(\.mediaServerProviderName), ["audiobookshelf", "audiobookshelf"])

    // A plain folder lends nothing: its streamed book has its own link, its local book none
    let folderBooks = try XCTUnwrap(sut.getAllNestedItems(inside: plainFolder.relativePath))
    XCTAssertEqual(folderBooks.first { $0.title == "Plain Book" }?.mediaServerProviderName, "audiobookshelf")
    XCTAssertNil(folderBooks.first { $0.title == "Local" }?.mediaServerProviderName)
  }

  // MARK: - findChapterlessMediaServerResources(at:) — the level query behind the chapter refresh

  /// Root level: every media-server link on a root item, Hardcover filtered out in the query.
  func testFindChapterlessMediaServerResourcesAtRootSkipsHardcover() async {
    let first = makeBook("root-a")
    let second = makeBook("root-b")
    _ = await sut.setExternalResource(providerName: "jellyfin", providerId: "jf-1", hostId: nil, for: first.uuid)
    _ = await sut.setExternalResource(providerName: "hardcover", providerId: "hc-1", hostId: nil, for: first.uuid)
    _ = await sut.setExternalResource(providerName: "audiobookshelf", providerId: "abs-1", hostId: nil, for: second.uuid)

    let resources = await sut.findChapterlessMediaServerResources(at: nil)

    XCTAssertEqual(Set(resources.map(\.providerId)), ["jf-1", "abs-1"])
    XCTAssertFalse(resources.contains { $0.providerName == "hardcover" })
  }

  /// A level is its direct children only, like the list: a book moved into a folder leaves the
  /// root result and appears in the folder's, and the folder row itself has no links.
  func testFindChapterlessMediaServerResourcesAtFolderReturnsDirectChildrenOnly() async throws {
    let inFolder = makeBook("folder-book")
    let atRoot = makeBook("root-book")
    // Structure first, on the view context; the links after, on the background context.
    // No merge policy is set anywhere, so a view-context save over a row the background
    // context just changed is a hard crash, not a conflict to resolve (CLAUDE.md hotlist #1).
    let folder = try sut.createFolder(with: "Series", inside: nil)
    try sut.moveItems([LibraryItemRef(relativePath: inFolder.relativePath, uuid: inFolder.uuid)], inside: folder.relativePath)
    _ = await sut.setExternalResource(providerName: "jellyfin", providerId: "in-folder", hostId: nil, for: inFolder.uuid)
    _ = await sut.setExternalResource(providerName: "jellyfin", providerId: "at-root", hostId: nil, for: atRoot.uuid)

    let folderResources = await sut.findChapterlessMediaServerResources(at: folder.relativePath)
    let rootResources = await sut.findChapterlessMediaServerResources(at: nil)

    XCTAssertEqual(folderResources.map(\.providerId), ["in-folder"])
    XCTAssertEqual(rootResources.map(\.providerId), ["at-root"], "the moved book no longer belongs to root")
  }

  func testFindChapterlessMediaServerResourcesAtEmptyLevelIsEmpty() async {
    _ = makeBook("unlinked")

    let resources = await sut.findChapterlessMediaServerResources(at: nil)
    let missingFolder = await sut.findChapterlessMediaServerResources(at: "Nowhere")

    XCTAssertTrue(resources.isEmpty)
    XCTAssertTrue(missingFolder.isEmpty)
  }

  // MARK: - The progress push names the media-server link

  /// A matched book also has a Hardcover link. Picking it (the links are an unordered set) queued
  /// the push in a lane that drops it, so the server never got the position.
  func testProgressOfADualLinkedBookIsPushedToItsMediaServer() async throws {
    let inserted = await sut.insertItems(
      fromResources: [streamResource(providerId: "jf-dual", title: "Dual", fileName: "dual.m4b", providerName: "jellyfin")],
      inside: nil
    )
    let book = try XCTUnwrap(inserted.first)
    _ = await sut.setExternalResource(providerName: "hardcover", providerId: "hc-dual", hostId: nil, for: book.uuid)

    let params = try await publishedProgress(afterPlaying: book.relativePath)

    XCTAssertEqual(params["providerName"] as? String, "jellyfin")
    XCTAssertEqual(params["providerId"] as? String, "jf-dual")
    XCTAssertEqual(params["hostId"] as? String, "https://abs.example.com")
  }

  /// A book linked only to Hardcover has no server to push to, so its progress names no provider
  func testProgressOfAHardcoverOnlyBookNamesNoProvider() async throws {
    let book = makeBook("hardcover-only")
    _ = await sut.setExternalResource(providerName: "hardcover", providerId: "hc-only", hostId: nil, for: book.uuid)

    let params = try await publishedProgress(afterPlaying: book.relativePath)

    XCTAssertNil(params["providerName"])
    XCTAssertNil(params["providerId"])
  }

  /// Plays `relativePath` to 10 s and returns the progress the push is scheduled from
  private func publishedProgress(afterPlaying relativePath: String) async throws -> [String: Any] {
    // The links were written on the background context. No merge policy is set, so saving the
    // view context over that change before it merged would crash
    sut.dataManager.getContext().refreshAllObjects()

    var received: [String: Any]?
    let published = expectation(description: "progress published")
    let subscription = sut.progressUpdatePublisher.sink { params in
      received = params
      published.fulfill()
    }
    defer { subscription.cancel() }

    sut.updatePlaybackTime(relativePath: relativePath, time: 10, date: Date(), scheduleSave: false)

    await fulfillment(of: [published], timeout: 2)
    return try XCTUnwrap(received)
  }
}

// MARK: - Hardcover stub repair

@MainActor
final class SimpleHardcoverBookRepairTests: XCTestCase {
  /// The merge rule behind the device-B stub repair: metadata comes from the fetched
  /// copy, monotonic state stays local. getBook(id:) always returns status .local and
  /// no userBookID (metadata-only query), so taking state from the fetch would regress
  /// reading progress already pushed to Hardcover and break the unlink flow's
  /// userBookID check.
  func testRepairKeepsLocalMonotonicStateAndTakesFetchedMetadata() {
    let stub = SimpleHardcoverBook(
      id: 445742,
      artworkURL: nil,
      title: "",
      author: "",
      status: .reading,
      userBookID: 99
    )
    let fetched = SimpleHardcoverBook(
      id: 445742,
      artworkURL: URL(string: "https://assets.hardcover.app/books/445742/cover.jpg"),
      title: "Awaken Online: Catharsis",
      author: "Travis Bagwell",
      status: .local,
      userBookID: nil
    )

    let repaired = stub.repairingMetadata(from: fetched)

    XCTAssertEqual(repaired.title, "Awaken Online: Catharsis")
    XCTAssertEqual(repaired.author, "Travis Bagwell")
    XCTAssertNotNil(repaired.artworkURL)
    XCTAssertEqual(repaired.status, .reading, "repair must not regress the pushed reading status")
    XCTAssertEqual(repaired.userBookID, 99, "losing userBookID would break the unlink removal call")
  }
}

// MARK: - Hardcover cover download

/// The cache stores whatever bytes it's given, so only a real image may become a book's cover
final class HardcoverCoverDownloadTests: XCTestCase {
  private let url = URL(string: "https://assets.hardcover.app/cover.jpg")!

  private func response(_ status: Int) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
  }

  private var imageData: Data {
    UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
      UIColor.red.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
    }
  }

  func testAnImageThatDownloadedIsTheCover() {
    XCTAssertEqual(HardcoverService.coverImageData(imageData, response: response(200)), imageData)
  }

  /// An expired URL or a CDN error: the page's HTML must not become the cover
  func testAnErrorAnswerIsNotACover() {
    XCTAssertNil(HardcoverService.coverImageData(Data("<html>Forbidden</html>".utf8), response: response(403)))
    XCTAssertNil(HardcoverService.coverImageData(imageData, response: response(404)))
  }

  /// A proxy or captive portal can answer 200 with a page of its own
  func testASuccessfulAnswerThatIsntAnImageIsNotACover() {
    XCTAssertNil(HardcoverService.coverImageData(Data("<html>Sign in</html>".utf8), response: response(200)))
  }
}
