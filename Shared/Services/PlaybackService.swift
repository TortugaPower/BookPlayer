//
//  PlaybackService.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 27/11/21.
//  Copyright © 2021 BookPlayer LLC. All rights reserved.
//

import Foundation

/// sourcery: AutoMockable
public protocol PlaybackServiceProtocol {
  func updatePlaybackTime(item: PlayableItem, time: Double)
  func getPlayableItem(before relativePath: String, parentFolder: String?) -> PlayableItem?
  func getPlayableItem(
    after relativePath: String,
    parentFolder: String?,
    autoplayed: Bool,
    restartFinished: Bool
  ) -> PlayableItem?
  func getFirstPlayableItem(in folder: SimpleLibraryItem, isUnfinished: Bool?) throws -> PlayableItem?
  func getPlayableItem(from item: SimpleLibraryItem) throws -> PlayableItem
  func getNextChapter(from item: PlayableItem, after chapter: PlayableChapter) -> PlayableChapter?
  /// Mark a folder path as stale when its progress calculation is deferred
  func markStaleProgress(folderPath: String)
  /// Process any deferred folder progress calculation
  /// - Returns: Boolean specifying if there were items to process or not
  func processFoldersStaleProgress() -> Bool
}

@Observable
public final class PlaybackService: PlaybackServiceProtocol {
  var libraryService: LibraryServiceProtocol!
  /// Injected in `setup`, whose default keeps watchOS on its one-argument call — the watch
  /// stores no media-server connections, so resolution there correctly finds nothing.
  var streamResolver: ExternalStreamResolving!

  public init() {}

  public func setup(
    libraryService: LibraryServiceProtocol,
    streamResolver: ExternalStreamResolving = ExternalStreamResolver()
  ) {
    self.libraryService = libraryService
    self.streamResolver = streamResolver
  }

  public func updatePlaybackTime(item: PlayableItem, time: Double) {
    let now = Date()
    item.lastPlayDate = now
    item.currentTime = time
    let progress = round((item.currentTime / item.duration) * 100)
    let percentCompleted =
      progress.isFinite
      ? progress
      : 0
    item.percentCompleted = percentCompleted
    self.libraryService.updatePlaybackTime(relativePath: item.relativePath, time: time, date: now, scheduleSave: true)
  }

  public func getNextChapter(from item: PlayableItem, after chapter: PlayableChapter) -> PlayableChapter? {
    /// The item owns chapter ordering; indexing `item.chapters` by `chapter.index` here used
    /// to overrun the array for chapter lists that are not 1-based and gapless.
    return item.nextChapter(after: chapter)
  }

  public func getPlayableItem(before relativePath: String, parentFolder: String?) -> PlayableItem? {
    /// Walk the parent's children in their EFFECTIVE (visible) order — the
    /// contract is "previous is whatever sits above this item in the list",
    /// under automatic sorts and Custom alike. Rank cursors can't express the
    /// Finder-style collation, so we index into the ordered sibling list
    /// (lightweight navigation entries — no full-row materialization).
    guard
      let siblings = self.libraryService.getOrderedSiblings(in: parentFolder),
      let currentIndex = siblings.firstIndex(where: { $0.relativePath == relativePath })
    else { return nil }

    do {
      if let previousItem = try firstPlayableItem(among: siblings[..<currentIndex].reversed(), isUnfinished: nil) {
        return previousItem
      }
    } catch {
      return nil
    }

    guard let parentFolderPath = parentFolder else { return nil }

    let containerPathForParentFolder =
      self.libraryService.getItemProperty(
        #keyPath(LibraryItem.folder.relativePath),
        relativePath: parentFolderPath
      ) as? String
    return getPlayableItem(
      before: parentFolderPath,
      parentFolder: containerPathForParentFolder
    )
  }

  public func getPlayableItem(
    after relativePath: String,
    parentFolder: String?,
    autoplayed: Bool,
    restartFinished: Bool
  ) -> PlayableItem? {
    var isUnfinished: Bool?

    if autoplayed == true,
      !restartFinished
    {
      isUnfinished = true
    }

    /// Same visible-order walk as `getPlayableItem(before:)` — "next" is
    /// whatever sits below this item in the list. The unfinished filter (set
    /// only for autoplay without restart-finished) skips finished siblings,
    /// folders included, matching the old rank-cursor predicate.
    guard
      let siblings = self.libraryService.getOrderedSiblings(in: parentFolder),
      let currentIndex = siblings.firstIndex(where: { $0.relativePath == relativePath })
    else {
      /// Current item unknown here (deleted/moved mid-playback): stop, same
      /// as `getPlayableItem(before:)` — never hop out of a stale folder.
      return nil
    }

    do {
      if let nextItem = try firstPlayableItem(
        among: siblings[siblings.index(after: currentIndex)...],
        isUnfinished: isUnfinished
      ) {
        return nextItem
      }
    } catch {
      return nil
    }

    guard let parentFolderPath = parentFolder else { return nil }

    let containerPathForParentFolder =
      self.libraryService.getItemProperty(
        #keyPath(LibraryItem.folder.relativePath),
        relativePath: parentFolderPath
      ) as? String
    return getPlayableItem(
      after: parentFolderPath,
      parentFolder: containerPathForParentFolder,
      autoplayed: autoplayed,
      restartFinished: restartFinished
    )
  }

  public func getFirstPlayableItem(in folder: SimpleLibraryItem, isUnfinished: Bool?) throws -> PlayableItem? {
    guard let contents = self.libraryService.getOrderedSiblings(in: folder.relativePath) else { return nil }

    return try firstPlayableItem(among: contents, isUnfinished: isUnfinished)
  }

  /// The first of `entries` that can be played, descending into plain folders (`.bound` plays as a
  /// single unit). Passes over supporting files (a cover, a cue sheet) and folders with nothing left
  /// to play. Nil when there's nothing; throws when it can't tell or can't prepare what it found, so
  /// playback stops there instead of jumping over a book.
  private func firstPlayableItem(
    among entries: some Sequence<SimpleNavigationItem>,
    isUnfinished: Bool?
  ) throws -> PlayableItem? {
    for entry in entries where isUnfinished == nil || !entry.isFinished {
      guard let item = self.libraryService.getSimpleItem(with: entry.relativePath) else { continue }

      switch item.type {
      case .folder:
        // An empty folder may only be one whose contents haven't been synced to this device yet
        guard
          let contents = self.libraryService.getOrderedSiblings(in: item.relativePath),
          !contents.isEmpty
        else { throw BPPlayerError.fileMissing(relativePath: item.relativePath) }

        if let playableItem = try firstPlayableItem(among: contents, isUnfinished: isUnfinished) {
          return playableItem
        }
      case .bound:
        return try self.getPlayableItemFrom(folder: item)
      case .book:
        guard !item.isSupportingFile else { continue }

        return try self.getPlayableItemFrom(book: item)
      }
    }

    return nil
  }

  public func getPlayableItem(from item: SimpleLibraryItem) throws -> PlayableItem {
    switch item.type {
    case .folder, .bound:
      return try self.getPlayableItemFrom(folder: item)
    case .book:
      return try self.getPlayableItemFrom(book: item)
    }
  }

  func getPlayableItemFrom(book: SimpleLibraryItem) throws -> PlayableItem {
    let chapters = try self.getPlayableChapters(book: book)

    return PlayableItem(
      title: book.title,
      author: book.details,
      chapters: chapters,
      currentTime: book.currentTime,
      duration: book.duration,
      relativePath: book.relativePath,
      uuid: book.uuid,
      parentFolder: book.parentFolder,
      percentCompleted: book.percentCompleted,
      lastPlayDate: book.lastPlayDate,
      isFinished: book.isFinished,
      isBoundBook: false
    )
  }

  /// A streamed volume's link, lent to its books: they have none of their own.
  struct VolumeStream {
    let resource: SimpleExternalResource
    /// The volume's books in play order
    let bookUuids: [String]
    /// `resource` resolved once for the whole load: every resolve reads the keychain, and a
    /// volume can hold a hundred books
    let source: ExternalStreamSource?

    func member(for book: SimpleLibraryItem) -> PlayableChapter.StreamLookup.Member {
      .volumeBook(
        originalFileName: book.originalFileName,
        relativePath: book.relativePath,
        uuid: book.uuid,
        bookUuids: bookUuids
      )
    }
  }

  func getPlayableChapters(book: SimpleLibraryItem, volume: VolumeStream? = nil) throws -> [PlayableChapter] {
    guard
      var chapters = self.libraryService.getChapters(from: book.relativePath)
    else {
      throw BookPlayerError.runtimeError(
        String.localizedStringWithFormat(
          "error_loading_chapters".localized,
          String(describing: book.relativePath)
        )
      )
    }

    /// Ignore chapters that don't have the duration set properly
    chapters = chapters.filter { $0.duration > 0 }

    // Resolution — which server, which URL, which auth headers — belongs to the resolver;
    // this only records the outcome onto the chapters. A book streams through its own link,
    // or, inside a streamed volume, through the volume's.
    let ownResource = book.externalResources?.streamingResource
    let externalResource = ownResource ?? volume?.resource
    let member: PlayableChapter.StreamLookup.Member = ownResource == nil
      ? volume?.member(for: book) ?? .item
      : .item
    let streamSource: ExternalStreamSource?
    if let ownResource {
      streamSource = streamResolver.streamSource(for: ownResource)
    } else {
      streamSource = volume?.source
    }
    var externalUrl: URL?
    var externalHeaders: [String: String] = [:]
    var streamLookup: PlayableChapter.StreamLookup?
    var hasServer = false
    switch streamSource {
    case .url(let url, let headers):
      hasServer = true
      // One URL serves a whole item, so only the item's own book plays it
      externalUrl = member == .item ? url : nil
      externalHeaders = headers
    case .audiobookshelfItem(let server, let itemId):
      hasServer = server != nil
      streamLookup = PlayableChapter.StreamLookup(server: server, itemId: itemId, member: member)
    case nil:
      break
    }

    // The resource exists but no saved connection matched its host (or no stream source could be built for it).
    // Unless an AudiobookShelf server signed in to here has it, the file can't be streamed or re-downloaded on this
    // device until its server is added.
    let unresolvedHost = hasServer
      ? nil
      : externalResource.map(PlayableChapter.UnresolvedHost.init(resource:))

    // If no chapters, create a single one using the book metadata
    guard !chapters.isEmpty else {
      return [
        PlayableChapter(
          title: book.title,
          author: book.details,
          start: 0.0,
          duration: book.duration,
          relativePath: book.relativePath,
          remoteURL: book.remoteURL,
          externalURL: externalUrl,
          index: 1,
          externalHeaders: externalHeaders,
          streamLookup: streamLookup,
          unresolvedHost: unresolvedHost
        )
      ]
    }

    // Map existing chapters and apply resolved connection info
    return chapters.enumerated()
      .map({ (index, chapter) in
        return PlayableChapter(
          title: chapter.title,
          author: book.details,
          start: chapter.start,
          duration: chapter.duration,
          relativePath: book.relativePath,
          remoteURL: book.remoteURL,
          externalURL: externalUrl,
          index: Int16(index + 1),
          externalHeaders: externalHeaders,
          streamLookup: streamLookup,
          unresolvedHost: unresolvedHost
        )
      })
  }

  func getPlayableItemFrom(folder: SimpleLibraryItem) throws -> PlayableItem {
    let chapters = try self.getPlayableChapters(folder: folder)

    var duration: TimeInterval?

    if let lastChapter = chapters.last {
      duration = lastChapter.start + lastChapter.duration
    }

    var percentCompleted = folder.percentCompleted

    if percentCompleted.isNaN || percentCompleted.isInfinite {
      percentCompleted = 0
    }

    return PlayableItem(
      title: folder.title,
      author: chapters.first?.author ?? folder.details,
      chapters: chapters,
      currentTime: folder.currentTime,
      duration: duration ?? folder.duration,
      relativePath: folder.relativePath,
      uuid: folder.uuid,
      parentFolder: folder.parentFolder,
      percentCompleted: percentCompleted,
      lastPlayDate: folder.lastPlayDate,
      isFinished: folder.isFinished,
      isBoundBook: true
    )
  }

  func getPlayableChapters(folder: SimpleLibraryItem) throws -> [PlayableChapter] {
    guard let items = self.libraryService.fetchContents(at: folder.relativePath, limit: nil, offset: nil) else {
      throw BookPlayerError.runtimeError(
        String.localizedStringWithFormat("error_loading_chapters".localized, String(describing: folder.relativePath))
      )
    }

    guard !items.isEmpty else {
      throw BookPlayerError.runtimeError(
        String.localizedStringWithFormat("error_empty_chapters".localized, String(describing: folder.title))
      )
    }

    var currentDuration = 0.0
    var index: Int16 = 0

    // Only a volume lends its link: a plain folder's books are separate items
    let volume = folder.type == .bound
      ? folder.externalResources?.streamingResource.map {
        VolumeStream(
          resource: $0,
          bookUuids: items.filter { $0.type == .book }.map(\.uuid),
          source: streamResolver.streamSource(for: $0)
        )
      }
      : nil

    var chapters = [PlayableChapter]()
    for book in items {
      let nestedChapters = try getPlayableChapters(book: book, volume: volume)
      /// Nested chapters need to calculate the offset they'll use as a reference
      var localDuration: TimeInterval = 0
      var localCurrentDuration: TimeInterval = 0

      for nestedChapter in nestedChapters {
        /// If file is not audiovisual content, don't include it as part of the playback item
        guard !nestedChapter.fileURL.isNotAudiovisual else { continue }

        let truncatedDuration = TimeParser.truncateTime(nestedChapter.duration)
        localDuration = truncatedDuration
        index += 1

        let chapter = PlayableChapter(
          title: nestedChapter.title,
          author: nestedChapter.author,
          start: currentDuration,
          duration: truncatedDuration,
          relativePath: nestedChapter.relativePath,
          remoteURL: nestedChapter.remoteURL,
          externalURL: nestedChapter.externalUrl,
          index: index,
          chapterOffset: nestedChapters.count == 1 ? 0 : localCurrentDuration,
          // Without the headers a streamed chapter inside a bound book hits the media
          // server unauthenticated and 401s.
          externalHeaders: nestedChapter.externalHeaders,
          streamLookup: nestedChapter.streamLookup,
          unresolvedHost: nestedChapter.unresolvedHost
        )
        currentDuration = TimeParser.truncateTime(currentDuration + truncatedDuration)
        localCurrentDuration = TimeParser.truncateTime(localCurrentDuration + localDuration)

        chapters.append(chapter)
      }
    }

    guard !chapters.isEmpty else {
      throw BookPlayerError.runtimeError(
        String.localizedStringWithFormat("error_empty_chapters".localized, String(describing: folder.title))
      )
    }

    return chapters
  }

  /// Mark a folder path as stale when its progress calculation is deferred
  public func markStaleProgress(folderPath: String) {
    let defaults = UserDefaults.standard

    var staleIdentifiers =
      defaults.stringArray(
        forKey: Constants.UserDefaults.staleProgressIdentifiers
      ) ?? []

    guard !staleIdentifiers.contains(folderPath) else { return }

    staleIdentifiers.append(folderPath)
    defaults.set(staleIdentifiers, forKey: Constants.UserDefaults.staleProgressIdentifiers)
  }

  /// Process any deferred folder progress calculation
  /// - Returns: Boolean specifying if there were items to process or not
  public func processFoldersStaleProgress() -> Bool {
    let defaults = UserDefaults.standard

    guard
      let staleIdentifiers = defaults.stringArray(
        forKey: Constants.UserDefaults.staleProgressIdentifiers
      ),
      !staleIdentifiers.isEmpty
    else { return false }

    for staleIdentifier in staleIdentifiers {
      libraryService.recursiveFolderProgressUpdate(from: staleIdentifier)
    }

    defaults.removeObject(forKey: Constants.UserDefaults.staleProgressIdentifiers)
    return true
  }
}
