//
//  ImportManager.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 9/10/18.
//  Copyright © 2018 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Combine
import Foundation
import Sentry

/**
 Handles the creation of ImportOperation objects.
 It waits a specified time wherein new files may be added before the operation is created
 */

final class ImportManager: ObservableObject {
  let queue = OperationQueue()
  private let libraryService: LibraryServiceProtocol
  /// Free bytes on the device, or nil when it can't tell
  private let availableCapacity: () -> Int64?
  private let timeout = 2.0
  private var subscription: AnyCancellable?
  private var timer: Timer?
  private var files = CurrentValueSubject<Set<URL>, Never>(Set())
  /// Files an import has taken and not finished with. They stay in their folders until the import reaches
  /// them, where a scan or a folder watcher can find them again: queued for a second import, that one raced
  /// the first, and whichever came second crashed on a file the other had already moved.
  private var takenFiles = Set<URL>()

  public var operationPublisher = PassthroughSubject<ImportOperation, Never>()
  /// The import screen is up, from when it starts appearing until it has disappeared, however it
  /// closes (set by the screen). The library's placement prompt waits for it: a presentation
  /// started under it is dropped.
  @Published var isImportScreenShown = false

  init(
    libraryService: LibraryServiceProtocol,
    availableCapacity: @escaping () -> Int64? = ImportManager.availableCapacityForUnpacking
  ) {
    self.libraryService = libraryService
    self.availableCapacity = availableCapacity
  }

  public func process(_ fileUrl: URL) {
    // Avoid processing the creation of the Processed, Inbox and Backup folder
    if fileUrl.lastPathComponent == DataManager.processedFolderName
        || fileUrl.lastPathComponent == DataManager.inboxFolderName
        || fileUrl.lastPathComponent == DataManager.backupFolderName {
      return
    }

    // One file can arrive under two spellings: the folder watchers and `notifyPendingFiles` give
    // `/var/…`, a file of ours opened from the Files app gives `/private/var/…`. Queued twice, the
    // import moved it on the first copy and crashed on the second.
    let fileUrl = fileUrl.resolvingSymlinksInPath()

    // Already taken by an import that hasn't finished
    guard !takenFiles.contains(fileUrl) else { return }

    // A file that's gone or can't be read never reaches the import screen
    guard Self.isImportable(fileUrl) else { return }

    self.files.value.insert(fileUrl)
  }

  public func hasPendingFiles() -> Bool {
    return !self.files.value.isEmpty
  }

  public func observeFiles() -> AnyPublisher<[URL], Never> {
    return self.files
      .map({ Array($0) })
      .eraseToAnyPublisher()
  }

  /// Checked once when a file is queued and once more when the import takes it, never on every
  /// change: a batch of a thousand files would check every file again for each one queued.
  private static func isImportable(_ url: URL) -> Bool {
    FileManager.default.isReadableFile(atPath: url.path)
  }

  public func removeFile(_ item: URL, updateCollection: Bool = true) throws {
    if FileManager.default.fileExists(atPath: item.path),
       FileManager.default.isDeletableFile(atPath: item.path) {
      try FileManager.default.removeItem(at: item)
    }

    if updateCollection {
      self.files.value = self.files.value.filter { $0 != item }
    }
  }

  public func removeAllFiles() throws {
    let loadedFiles = self.files.value
    self.files.value = []

    for file in loadedFiles {
      try self.removeFile(file, updateCollection: false)
    }
  }

  /// Throws when a pending archive won't fit on the device once unpacked. Checked when Import is
  /// tapped, with the import screen still up and nothing touched: unpacking until the device is full
  /// loses the archive, and leaves no space for the player to save its position meanwhile.
  /// Only the largest one counts, on purpose: each archive is deleted once unpacked, which usually makes
  /// room for the next, so adding them all up would stop imports that fit.
  public func checkSpaceForArchives() throws {
    guard
      let largest = self.files.value
        .filter(ImportOperation.shouldUnzip)
        .map({ (file: $0, size: ImportOperation.unpackedSize(of: $0)) })
        .max(by: { $0.size < $1.size }),
      let availableCapacity = availableCapacity(),
      largest.size > availableCapacity
    else { return }

    throw BookPlayerError.runtimeError(
      String.localizedStringWithFormat(
        "import_not_enough_space_description".localized,
        largest.file.lastPathComponent,
        ByteCountFormatter.string(fromByteCount: largest.size, countStyle: .file)
      )
    )
  }

  /// What the system can clear for something the user asked for (caches) counts as free, so only an
  /// archive that clearly won't fit is stopped
  static func availableCapacityForUnpacking() -> Int64? {
    let values = try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [
      .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
    ])
    return [values?.volumeAvailableCapacityForImportantUsage, values?.volumeAvailableCapacity.map(Int64.init)]
      .compactMap { $0 }
      .max()
  }

  /// The import of the pending files, which it takes: files arriving afterwards wait for the next
  /// import, and discarding the pending files no longer touches these. They aren't queued again until
  /// it has finished (`start(_:)`). Start it by sending it on `operationPublisher`, once the import
  /// screen has closed: the library's placement prompt relies on every import being confirmed there.
  public func prepareOperation() -> ImportOperation? {
    // A file gone since it was listed is left out
    let importableFiles = self.files.value.filter(Self.isImportable)
    self.files.value = []

    guard !importableFiles.isEmpty else {
      return nil
    }

    takenFiles.formUnion(importableFiles)

    let sortDescriptor = NSSortDescriptor(key: "path", ascending: true, selector: #selector(NSString.localizedStandardCompare(_:)))
    let orderedSet = NSOrderedSet(set: importableFiles)
    // swiftlint:disable force_cast
    let sortedFiles = orderedSet.sortedArray(using: [sortDescriptor]) as! [URL]
    // swiftlint:enable force_cast

    return ImportOperation(files: sortedFiles,
                           libraryService: self.libraryService)
  }

  public func start(_ operation: Operation) {
    if let importOperation = operation as? ImportOperation {
      // Wrapped: the library sets its own completion before starting. Its files are released before that
      // completion runs, as the import is done with them.
      let completion = importOperation.completionBlock
      let files = importOperation.files
      importOperation.completionBlock = { [weak self] in
        DispatchQueue.main.async {
          self?.takenFiles.subtract(files)
        }
        completion?()
      }
    }

    self.queue.addOperation(operation)
  }

  @MainActor
  public func notifyPendingFiles() {
    // Get reference of all the files located inside the Documents, Shared and Inbox folders
    let documentsURLs =
      ((try? FileManager.default.contentsOfDirectory(
        at: DataManager.getDocumentsFolderURL(),
        includingPropertiesForKeys: nil,
        options: .skipsSubdirectoryDescendants
      )) ?? [])
      .filter {
        $0.lastPathComponent != DataManager.processedFolderName
          && $0.lastPathComponent != DataManager.inboxFolderName
          && $0.lastPathComponent != DataManager.backupFolderName
          && $0.lastPathComponent != DataManager.trashFolderName
      }

    let sharedURLs =
      (try? FileManager.default.contentsOfDirectory(
        at: DataManager.getSharedFilesFolderURL(),
        includingPropertiesForKeys: nil,
        options: .skipsSubdirectoryDescendants
      )) ?? []

    let inboxURLs =
      (try? FileManager.default.contentsOfDirectory(
        at: DataManager.getInboxFolderURL(),
        includingPropertiesForKeys: nil,
        options: .skipsSubdirectoryDescendants
      )) ?? []

    let urls = documentsURLs + sharedURLs + inboxURLs

    guard !urls.isEmpty else {
      return
    }

    processFiles(urls: urls)
  }

  func processFiles(urls: [URL]) {
    let temporaryDirectoryPath = FileManager.default.temporaryDirectory.absoluteString
    let documentsFolder = DataManager.getDocumentsFolderURL()

    for url in urls {
      /// At some point (iOS 17?), the OS stopped sending the picked files to the Documents/Inbox folder, instead
      /// it's now sent to a temp folder that can't be relied on to keep the file existing until the import is finished
      if url.absoluteString.contains(temporaryDirectoryPath) {
        let destinationURL = documentsFolder.appendingPathComponent(url.lastPathComponent)
        if !FileManager.default.fileExists(atPath: destinationURL.path) {
          try! FileManager.default.copyItem(at: url, to: destinationURL)
          destinationURL.disableFileProtection()
        }
      } else {
        process(url)
      }
    }
  }

  /// A file handed over from outside the app goes into Documents now, as picked and dropped ones do, and the
  /// Documents watcher queues the copy for import, or the scan at launch if the library isn't on screen yet.
  /// The system's own copy sits in a temporary folder that may not last until the import is done (since
  /// iOS 17?), and a file another app opened in place (iCloud Drive, On My iPhone) can only be read while
  /// this URL's access is held. Off the main thread: a file in iCloud Drive that isn't downloaded yet
  /// downloads before the copy. A file that can't be copied is left out, with no alert: the import screen
  /// shows what is really imported. Sentry still gets it.
  static func copyIntoDocuments(_ url: URL) {
    let documentsFolder = DataManager.getDocumentsFolderURL()

    Task.detached(priority: .userInitiated) {
      do {
        try copyFile(url, into: documentsFolder)
      } catch {
        SentrySDK.capture(error: error) { scope in
          scope.setContext(value: [
            "source": url.path,
            "destination": documentsFolder.appendingPathComponent(url.lastPathComponent).path
          ], key: "import")
        }
      }
    }
  }

  /// Copies a file handed over from outside the app into `folder`, unless a file of that name is already
  /// there. Blocks until the copy is done.
  static func copyFile(_ url: URL, into folder: URL) throws {
    let accessGranted = url.startAccessingSecurityScopedResource()
    defer {
      if accessGranted { url.stopAccessingSecurityScopedResource() }
    }

    let destinationURL = folder.appendingPathComponent(url.lastPathComponent)
    guard !FileManager.default.fileExists(atPath: destinationURL.path) else { return }

    // Copied into a folder of its own first and moved in whole. The Documents watcher reports a file once
    // its size stops changing, which a copy stalled on a slow source (a download, a network drive) would fake.
    let stagingFolder = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: stagingFolder) }

    try FileManager.default.createDirectory(at: stagingFolder, withIntermediateDirectories: true)
    let stagedURL = stagingFolder.appendingPathComponent(url.lastPathComponent)

    // A coordinated read has the file's provider (iCloud Drive, another app's storage) download it first and
    // waits for it. A plain read of a file that isn't downloaded yet times out on a slow download.
    var coordinationError: NSError?
    var copyError: Error?
    NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readURL in
      do {
        try FileManager.default.copyItem(at: readURL, to: stagedURL)
      } catch {
        copyError = error
      }
    }
    if let error = coordinationError ?? copyError { throw error }

    try FileManager.default.moveItem(at: stagedURL, to: destinationURL)
    destinationURL.disableFileProtection()
  }
}
