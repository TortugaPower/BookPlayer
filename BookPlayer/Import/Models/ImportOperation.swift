//
//  BookOperation.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 8/30/18.
//  Copyright © 2018 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Foundation
import IDZSwiftCommonCrypto
import Sentry
import ZipArchive

/// Reference: https://www.avanderlee.com/swift/asynchronous-operations/
public class ImportOperation: Operation {
  public let files: [URL]
  public let libraryService: LibraryServiceProtocol
  public var processedFiles = [URL]()
  public var suggestedFolderName: String?
  /// The cover found at the top of an archive, where Audiobookshelf puts a book folder's files (its
  /// zip has no folder inside). Never imported as a book: the placement prompt makes it the cover of
  /// the folder or volume the user creates for the import, and drops it otherwise (GH #1720). Only
  /// for an import of one archive: with several, the folder is named after one book and holds them all.
  public private(set) var archiveCover: Data?
  /// A folder the files come from that this import owns, like the Transfer from Computer flow's
  /// holding folder: it never suggests a folder name, and it's removed when the import finishes.
  private let ownedSourceRoot: URL?
  /// The folders archives were unpacked into. Their files are removed as they're imported, and the
  /// folders themselves when the import finishes: nothing else ever deletes them.
  private var extractionFolders = [URL]()

  private let lockQueue = DispatchQueue(label: "com.bookplayer.asyncoperation", attributes: .concurrent)

  public override var isAsynchronous: Bool {
    return true
  }

  private var _isExecuting: Bool = false
  public override private(set) var isExecuting: Bool {
    get {
      return lockQueue.sync { () -> Bool in
        return _isExecuting
      }
    }
    set {
      willChangeValue(forKey: "isExecuting")
      lockQueue.sync(flags: [.barrier]) {
        _isExecuting = newValue
      }
      didChangeValue(forKey: "isExecuting")
    }
  }

  private var _isFinished: Bool = false
  public override private(set) var isFinished: Bool {
    get {
      return lockQueue.sync { () -> Bool in
        return _isFinished
      }
    }
    set {
      willChangeValue(forKey: "isFinished")
      lockQueue.sync(flags: [.barrier]) {
        _isFinished = newValue
      }
      didChangeValue(forKey: "isFinished")
    }
  }

  init(files: [URL],
       libraryService: LibraryServiceProtocol,
       ownedSourceRoot: URL? = nil) {
    self.files = files
    self.libraryService = libraryService
    self.ownedSourceRoot = ownedSourceRoot
  }

  public override func start() {
    guard !isCancelled else {
      finish()
      return
    }

    isFinished = false
    isExecuting = true
    main()
  }

  func finish() {
    let sortDescriptor = NSSortDescriptor(key: "path", ascending: true, selector: #selector(NSString.localizedStandardCompare(_:)))
    let orderedSet = NSOrderedSet(array: self.processedFiles)

    if let sortedFiles = orderedSet.sortedArray(using: [sortDescriptor]) as? [URL] {
      self.processedFiles = sortedFiles
    }

    if let ownedSourceRoot {
      try? FileManager.default.removeItem(at: ownedSourceRoot)
    }

    for folder in extractionFolders {
      try? FileManager.default.removeItem(at: folder)
    }
    extractionFolders.removeAll()

    isExecuting = false
    isFinished = true
  }

  func getInfo() -> [String: String] {
    var dictionary = [String: Int]()
    for file in self.files {
      dictionary[file.pathExtension] = (dictionary[file.pathExtension] ?? 0) + 1
    }
    var finalInfo = [String: String]()
    for (key, value) in dictionary {
      finalInfo[key] = "\(value)"
    }

    return finalInfo
  }

  /// Where archives are unpacked: the app's own temporary folder, on the same volume as Processed,
  /// so importing an unpacked file is a clone, not a second copy of its bytes.
  static var extractionRootURL: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("ImportArchives", isDirectory: true)
  }

  /// Removes what imports left unpacked when they never finished (a crash or a force-quit), and, in
  /// the background, the unpacked copies of every archive imported by older versions. Call it at launch,
  /// before anything can import: the import's own folder goes at once, since a new import unpacks
  /// into it.
  static func removeLeftovers() {
    try? FileManager.default.removeItem(at: extractionRootURL)
    // Those can add up to many GB over thousands of files: too long to hold the launch for. No
    // import writes there any more, so nothing races with it.
    DispatchQueue.global(qos: .utility).async {
      removeLegacyExtractionFolders()
    }
  }

  /// Removes the unpacked copies of every archive older versions imported, which were never removed
  /// (GH #1709): those went to the system's item-replacement folders inside tmp.
  static func removeLegacyExtractionFolders() {
    let fileManager = FileManager.default
    let temporaryURL = fileManager.temporaryDirectory
    guard let items = try? fileManager.contentsOfDirectory(at: temporaryURL, includingPropertiesForKeys: nil) else {
      return
    }
    for item in items where item.lastPathComponent.hasPrefix(legacyExtractionFolderPrefix) {
      try? fileManager.removeItem(at: item)
    }
  }

  /// How iOS names an item-replacement folder (`NSIRD_<process>_<random>`), which the import used to
  /// unpack archives into
  static let legacyExtractionFolderPrefix = "NSIRD_"

  /// Unpacks the archive into a temporary folder and removes it. Returns its top-level items, for the
  /// import to take next.
  func handleZip(file: URL) -> [URL] {
    self.suggestedFolderName = file.deletingPathExtension().lastPathComponent

    let tempDirectoryURL = Self.extractionRootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: tempDirectoryURL, withIntermediateDirectories: true)
    } catch {
      // Nowhere to unpack it: leave the archive where it is rather than lose it
      return []
    }
    extractionFolders.append(tempDirectoryURL)

    let success = SSZipArchive.unzipFile(atPath: file.path, toDestination: tempDirectoryURL.path)
    try? FileManager.default.removeItem(at: file)

    guard success else {
      try? FileManager.default.removeItem(at: tempDirectoryURL)
      return []
    }

    let enumerator = FileManager.default.enumerator(
      at: tempDirectoryURL,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants], errorHandler: { (url, error) -> Bool in
        print("directoryEnumerator error at \(url): ", error)
        return true
      })!

    var files = [URL]()
    for case let fileURL as URL in enumerator {
      files.append(fileURL)
    }

    let images = files.filter(LibraryService.isImageFile)
    if extractionFolders.count == 1,
      let cover = LibraryService.preferredCover(among: images, folderName: file.deletingPathExtension().lastPathComponent) {
      archiveCover = try? Data(contentsOf: cover)
    } else {
      archiveCover = nil
    }

    // The images stay in the extraction folder, removed when the import finishes
    return files.filter { !LibraryService.isImageFile($0) }
  }

  func getNextAvailableURL(for url: URL) -> URL {
    guard FileManager.default.fileExists(atPath: url.path)  else {
      return url
    }

    let destinationBaseURL = DataManager.getProcessedFolderURL()
    let filename = url.deletingPathExtension().lastPathComponent
    let fileExt = url.pathExtension

    // set initial state for new file name
    var newFileName = ""
    var counter = 0
    var mutableURL = destinationBaseURL.appendingPathComponent(url.lastPathComponent)

    while FileManager.default.fileExists(atPath: mutableURL.path) {
      counter += 1
      newFileName = Self.numberedFileName(stem: filename, counter: counter, fileExtension: fileExt)
      mutableURL = destinationBaseURL.appendingPathComponent(newFileName)
    }

    return mutableURL
  }

  /// `<stem>-<counter>.<extension>`, within the file system's 255-byte limit on a name. A stem too long
  /// for the suffix loses characters from its middle: its start, which sorting looks at, and its end,
  /// where track numbers usually are, both stay.
  static func numberedFileName(stem: String, counter: Int, fileExtension: String) -> String {
    let suffix = "-\(counter)" + (fileExtension.isEmpty ? "" : ".\(fileExtension)")
    let stemBudget = maxFileNameBytes - suffix.utf8.count
    guard stem.utf8.count > stemBudget else { return stem + suffix }

    var head = ""
    for character in stem {
      guard head.utf8.count + character.utf8.count <= stemBudget / 2 else { break }
      head.append(character)
    }

    var tail = ""
    for character in stem.reversed() {
      guard head.utf8.count + tail.utf8.count + character.utf8.count <= stemBudget else { break }
      tail.insert(character, at: tail.startIndex)
    }

    return head + tail + suffix
  }

  private static let maxFileNameBytes = 255

  private func hasExistingBook(_ fileURL: URL) -> Bool {
    guard
      let existingFileURL = self.libraryService.findBookFileURL(matching: fileURL),
      !FileManager.default.fileExists(atPath: existingFileURL.path)
    else { return false }

    // Add support for iCloud documents
    let accessGranted = fileURL.startAccessingSecurityScopedResource()

    defer { fileURL.stopAccessingSecurityScopedResource() }

    do {
      // create parent folder if it doesn't exist
      let parentFolder = existingFileURL.deletingLastPathComponent()

      if !FileManager.default.fileExists(atPath: parentFolder.path) {
        try FileManager.default.createDirectory(at: parentFolder, withIntermediateDirectories: true, attributes: nil)
      }

      try FileManager.default.copyItem(at: fileURL, to: existingFileURL)

      if shouldRemoveSource(fileURL) {
        fileURL.disableFileProtection()
        try? FileManager.default.removeItem(at: fileURL)
      }

      existingFileURL.disableFileProtection()
    } catch {
      SentrySDK.capture(error: error) { scope in
        scope.setContext(value: [
          "source": fileURL.path,
          "destination": existingFileURL.path,
          "securityScopedAccess": accessGranted
        ], key: "import")
      }
      SentrySDK.flush(timeout: 2)
      fatalError("Existing book, fail to move file from \(fileURL) to \(existingFileURL). Error: \(error.localizedDescription)")
    }

    return true
  }

  public override func main() {
    self.detectFolderOrganization()

    // One file at a time in a loop: going on to the next file from the last one's call overflowed
    // the operation thread's stack on batches of a few hundred files. An archive's items join the end.
    var queue = self.files
    var index = 0
    while index < queue.count {
      let file = queue[index]
      index += 1
      queue.append(contentsOf: autoreleasepool { self.processFile(file) })
    }

    self.finish()
  }

  private func detectFolderOrganization() {
    guard files.count > 1 else { return }

    var topLevelImportPaths: Set<String> = [
      DataManager.getDocumentsFolderURL().resolvingSymlinksInPath().path,
      DataManager.getSharedFilesFolderURL().resolvingSymlinksInPath().path,
      DataManager.getInboxFolderURL().resolvingSymlinksInPath().path,
    ]
    if let ownedSourceRoot {
      topLevelImportPaths.insert(ownedSourceRoot.resolvingSymlinksInPath().path)
    }
    var parentFolders = Set<String>()

    for file in files {
        let parentURL = file.deletingLastPathComponent()

        guard !topLevelImportPaths.contains(parentURL.resolvingSymlinksInPath().path) else { continue }

        parentFolders.insert(parentURL.lastPathComponent)
    }

    guard parentFolders.count == 1, let folderName = parentFolders.first else { return }
    suggestedFolderName = folderName
  }

  /// What file servers and other systems leave next to a book, never part of it: Synology's
  /// `@eaDir` (thumbnails and metadata, GH #1720), the `__MACOSX` folder in a zip made on a Mac, and
  /// Windows' `Thumbs.db` and `desktop.ini`. Imported, they became a folder or a book inside the
  /// book's folder, and a folder holding a folder can't be made a volume.
  static let systemItemNames: Set<String> = ["@eadir", "__macosx", "thumbs.db", "desktop.ini"]

  static func isSystemItem(_ url: URL) -> Bool {
    systemItemNames.contains(url.lastPathComponent.lowercased())
  }

  /// Removes the system items anywhere inside a folder the import just copied into Processed
  static func removeSystemItems(in folderURL: URL) {
    guard
      let enumerator = FileManager.default.enumerator(
        at: folderURL,
        includingPropertiesForKeys: nil,
        errorHandler: { _, _ in true }
      )
    else { return }

    // Collected first and removed after: the enumeration doesn't survive removals. Nothing is skipped,
    // since `skipDescendants()` after a file skips the folder holding it; an item inside a folder
    // already removed just fails quietly.
    var systemItems = [URL]()
    for case let url as URL in enumerator where isSystemItem(url) {
      systemItems.append(url)
    }
    for url in systemItems {
      try? FileManager.default.removeItem(at: url)
    }
  }

  /// Imports one file. Returns the items it unpacked when it's an archive.
  func processFile(_ currentFile: URL) -> [URL] {
    if Self.isSystemItem(currentFile) {
      if shouldRemoveSource(currentFile) {
        try? FileManager.default.removeItem(at: currentFile)
      }
      return []
    }

    guard !self.hasExistingBook(currentFile) else { return [] }

    NotificationCenter.default.post(name: .processingFile, object: nil, userInfo: ["filename": currentFile.lastPathComponent])

    if shouldUnzip(currentFile) {
      return self.handleZip(file: currentFile)
    }

    // Add support for iCloud documents
    let accessGranted = currentFile.startAccessingSecurityScopedResource()

    defer { currentFile.stopAccessingSecurityScopedResource() }

    let destinationURL = self.getNextAvailableURL(for: currentFile)

    do {
      try FileManager.default.copyItem(at: currentFile, to: destinationURL)
      Self.removeSystemItems(in: destinationURL)

      if DataManager.isAppManagedSource(currentFile) {
        currentFile.disableFileProtection()
        try FileManager.default.removeItem(at: currentFile)
      } else if shouldRemoveSource(currentFile) {
        // An unpacked copy, already imported: one that won't go now goes with its folder when the
        // import finishes, so it's no reason to stop the import
        try? FileManager.default.removeItem(at: currentFile)
      }

      destinationURL.disableFileProtection()
    } catch {
      SentrySDK.capture(error: error) { scope in
        scope.setContext(value: [
          "source": currentFile.path,
          "destination": destinationURL.path,
          "securityScopedAccess": accessGranted
        ], key: "import")
      }
      SentrySDK.flush(timeout: 2)
      fatalError("Fail to move file from \(currentFile) to \(destinationURL). Error: \(error.localizedDescription)")
    }

    self.processedFiles.append(destinationURL)
    return []
  }

  /// A file the import brought in itself: one in the app's own folders, or unpacked from an archive.
  /// Anything else (a file opened in place in another app) stays where it is.
  private func shouldRemoveSource(_ url: URL) -> Bool {
    if DataManager.isAppManagedSource(url) { return true }
    let path = url.resolvingSymlinksInPath().path
    return extractionFolders.contains { folder in
      path.hasPrefix(folder.resolvingSymlinksInPath().path + "/")
    }
  }

  func shouldUnzip(_ file: URL) -> Bool {
    return file.pathExtension == "zip" || file.pathExtension == "lpf"
  }
}
