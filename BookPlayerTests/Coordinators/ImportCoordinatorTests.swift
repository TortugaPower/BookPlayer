//
//  ImportCoordinatorTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Combine
import XCTest
import ZipArchive

@testable import BookPlayer
@testable import BookPlayerKit

/// A fast import (one small file) used to finish while the import screen was still closing, and
/// the library's placement prompt, presented then, was dropped. The import now starts once the
/// screen has closed.
@MainActor
final class ImportCoordinatorTests: XCTestCase {
  private var file: URL!

  override func setUpWithError() throws {
    file = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString).mp3")
    try Data("audio".utf8).write(to: file)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: file)
    super.tearDown()
  }

  func testConfirmingStartsTheImportOnlyOnceTheScreenHasClosed() throws {
    let importManager = ImportManager(libraryService: LibraryServiceProtocolMock())
    importManager.process(file)
    var startedImports = 0
    let subscription = importManager.operationPublisher.sink { _ in startedImports += 1 }
    defer { subscription.cancel() }

    let flow = HeldDismissalFlow()
    let coordinator = ImportCoordinator(flow: flow, importManager: importManager)
    coordinator.start()
    let screen = try XCTUnwrap(flow.presented as? ImportViewController)

    try screen.viewModel.createOperation()

    XCTAssertTrue(flow.isDismissing)
    XCTAssertEqual(startedImports, 0, "the screen is still closing")

    flow.finishDismissal()

    XCTAssertEqual(startedImports, 1)
  }

  /// The import takes its files when Import is tapped: the closing screen's Cancel can no longer
  /// discard them.
  func testCancellingWhileTheScreenClosesKeepsTheConfirmedFiles() throws {
    let importManager = ImportManager(libraryService: LibraryServiceProtocolMock())
    importManager.process(file)
    var imported = [URL]()
    let subscription = importManager.operationPublisher.sink { imported.append(contentsOf: $0.files) }
    defer { subscription.cancel() }

    let flow = HeldDismissalFlow()
    let coordinator = ImportCoordinator(flow: flow, importManager: importManager)
    coordinator.start()
    let screen = try XCTUnwrap(flow.presented as? ImportViewController)

    try screen.viewModel.createOperation()
    try screen.viewModel.discardImportOperation()
    flow.finishDismissal()

    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    XCTAssertEqual(imported, [file])
  }

  /// An archive that won't fit once unpacked is stopped with the screen still up and nothing touched.
  func testAnArchiveThatWontFitKeepsTheScreenUp() throws {
    let archive = try makeArchive(holding: 4_000)
    defer { try? FileManager.default.removeItem(at: archive) }
    var availableCapacity: Int64 = 3_999
    let importManager = ImportManager(
      libraryService: LibraryServiceProtocolMock(),
      availableCapacity: { availableCapacity }
    )
    importManager.process(archive)
    importManager.process(file)

    let flow = HeldDismissalFlow()
    let coordinator = ImportCoordinator(flow: flow, importManager: importManager)
    coordinator.start()
    let screen = try XCTUnwrap(flow.presented as? ImportViewController)

    XCTAssertThrowsError(try screen.viewModel.createOperation()) { error in
      XCTAssertTrue(error.localizedDescription.contains(archive.lastPathComponent), error.localizedDescription)
    }
    XCTAssertFalse(flow.isDismissing)
    XCTAssertEqual(screen.viewModel.files.count, 2)
    XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))

    // Space freed: the same tap goes through
    availableCapacity = 4_000
    try screen.viewModel.createOperation()
    XCTAssertTrue(flow.isDismissing)
  }

  private func makeArchive(holding bytes: Int) throws -> URL {
    let contents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: contents) }
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    try Data(count: bytes).write(to: contents.appendingPathComponent("book.m4b"))
    let archive = FileManager.default.temporaryDirectory.appendingPathComponent("archive-\(UUID().uuidString).zip")
    XCTAssertTrue(SSZipArchive.createZipFile(atPath: archive.path, withContentsOfDirectory: contents.path))
    return archive
  }

  /// The library's placement prompt waits for the import screen, however it closes: Import, Cancel,
  /// swiped down, or taken down with what it was presented over.
  func testTheScreenCountsAsShownUntilItHasDisappeared() throws {
    let importManager = ImportManager(libraryService: LibraryServiceProtocolMock())
    importManager.process(file)
    let flow = HeldDismissalFlow()
    let coordinator = ImportCoordinator(flow: flow, importManager: importManager)
    coordinator.start()
    let screen = try XCTUnwrap(flow.presented as? ImportViewController)

    screen.beginAppearanceTransition(true, animated: false)
    XCTAssertTrue(importManager.isImportScreenShown)
    screen.endAppearanceTransition()

    screen.beginAppearanceTransition(false, animated: false)
    XCTAssertTrue(importManager.isImportScreenShown, "still leaving")
    screen.endAppearanceTransition()

    XCTAssertFalse(importManager.isImportScreenShown)
  }

  /// The chapter is often at the end of the name, so it wraps instead of being cut (#1660).
  func testALongFileNameIsShownWhole() throws {
    let longNamedFile = FileManager.default.temporaryDirectory
      .appendingPathComponent("A Rather Long Author Name - A Book Title That Fills the Line - Chapter 12.mp3")
    try Data("audio".utf8).write(to: longNamedFile)
    defer { try? FileManager.default.removeItem(at: longNamedFile) }
    let importManager = ImportManager(libraryService: LibraryServiceProtocolMock())
    importManager.process(longNamedFile)
    let flow = HeldDismissalFlow()
    let coordinator = ImportCoordinator(flow: flow, importManager: importManager)
    coordinator.start()
    let screen = try XCTUnwrap(flow.presented as? ImportViewController)

    screen.view.frame = CGRect(x: 0, y: 0, width: 375, height: 667)
    screen.view.layoutIfNeeded()

    let cell = try XCTUnwrap(screen.tableView.cellForRow(at: IndexPath(row: 0, section: 0)) as? ImportTableViewCell)
    let label = try XCTUnwrap(cell.filenameLabel)
    XCTAssertEqual(label.text, longNamedFile.lastPathComponent)
    let wholeName = label.sizeThatFits(CGSize(width: label.bounds.width, height: .greatestFiniteMagnitude))
    XCTAssertGreaterThan(wholeName.height, label.font.lineHeight * 1.5, "it takes more than one line")
    XCTAssertGreaterThanOrEqual(label.bounds.height + 0.5, wholeName.height, "none of them is cut")
  }

  /// Cancelling discards the files and never imports.
  func testCancellingNeverImports() throws {
    let importManager = ImportManager(libraryService: LibraryServiceProtocolMock())
    importManager.process(file)
    var startedImports = 0
    let subscription = importManager.operationPublisher.sink { _ in startedImports += 1 }
    defer { subscription.cancel() }

    let flow = HeldDismissalFlow()
    let coordinator = ImportCoordinator(flow: flow, importManager: importManager)
    coordinator.start()
    let screen = try XCTUnwrap(flow.presented as? ImportViewController)

    screen.viewModel.dismiss()
    flow.finishDismissal()

    XCTAssertEqual(startedImports, 0)
  }
}

/// A presentation flow whose dismissal finishes only when the test says so, as an animated one
/// finishes after its transition.
private final class HeldDismissalFlow: BPCoordinatorPresentationFlow {
  let navigationController = UINavigationController()
  private(set) var presented: UIViewController?
  private(set) var isDismissing = false
  private var pendingCompletion: (() -> Void)?

  func startPresentation(_ viewController: UIViewController, animated: Bool) {
    presented = viewController
  }

  func finishPresentation(animated: Bool, completion: (() -> Void)?) {
    isDismissing = true
    pendingCompletion = completion
  }

  func finishDismissal() {
    pendingCompletion?()
    pendingCompletion = nil
  }
}
