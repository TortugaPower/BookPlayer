//
//  LibraryService+Sync.swift
//  BookPlayer
//
//  Created by gianni.carlo on 4/8/22.
//  Copyright © 2022 BookPlayer LLC. All rights reserved.
//

import AVFoundation
import Combine
import CoreData
import Foundation

public protocol LibrarySyncProtocol {
  var metadataUpdatePublisher: AnyPublisher<[String: Any], Never> { get }
  var progressUpdatePublisher: AnyPublisher<[String: Any], Never> { get }

  /// Update local items with synced info
  func updateInfo(for itemsDict: [String: SyncableItem], parentFolder: String?) async
  /// Update single local item with synced info
  func updateInfo(for item: SyncableItem) async
  func updateInfo(for item: SyncableItem, ignoreCurrentTime: Bool) async
  /// Create new items from synced info
  func storeNewItems(from itemsDict: [String: SyncableItem], parentFolder: String?) async
  /// Remove local items that were not in the remote identifiers
  func removeItems(notIn identifiers: [String], parentFolder: String?) async
  
  /// Get last played library item
  func fetchLibraryLastItem() async -> SimpleLibraryItem?
  /// Set the last played book
  func updateLibraryLastBook(with relativePath: String?) async
  /// Returns boolean determining if the item exists for the relativePath
  func itemExists(for relativePath: String) async -> Bool
  /// Fetch the stored (synced) duration for the item, read on a background context
  /// so it's safe to call off the main thread (e.g. from a download delegate queue).
  func getItemDuration(at relativePath: String) async -> Double?
  /// Load encoded chapters from file into DB
  func loadChaptersIfNeeded(relativePath: String) async
  
  /// Fetch all items and folders inside a given folder (Used for newly imported folders)
  func getAllNestedItems(inside relativePath: String) -> [SyncableItem]?
  /// Get max items count inside the specified path
  func getMaxItemsCount(at relativePath: String?) -> Int
  
  /// Get all stored bookmarks of the specified type for a book
  func getBookmarks(of type: BookmarkType, relativePath: String) -> [SimpleBookmark]?
  /// Store new synced bookmark
  func addBookmark(from bookmark: SimpleBookmark) async
    
  /// Item uuid + external resources as lightweight values, fetched on the context's queue
  func getItemResourcesSnapshot(for relativePath: String) -> (uuid: String, resources: [SyncableExternalResource])?

  /// The link of the item with `itemUuid`: a server's book can be in the library more than once
  func updateExternalResource(for item: SyncableExternalResource, itemUuid: String) async

  /// The item's current path, read on a background context (an upload in the background
  /// finds its book's file by uuid after the user moved it)
  func fetchRelativePath(forUuid uuid: String) async -> String?

  /// The item as the server would register it, found by uuid on a background context: an
  /// upload the server no longer recognizes is re-registered from the book's CURRENT state
  /// (a stale path would make the server move another item into place)
  func fetchSyncableItem(forUuid uuid: String) async -> SyncableItem?

  /// Every real uuid in the library, read on a background context: the missing-items pass
  /// asks the server about all of them. nil when the read failed (never "an empty library")
  func fetchAllUuids() async -> [String]?

  /// The items with these uuids as the server would register them, parents before children,
  /// read on a background context. nil when a read failed (never "fewer items")
  func getSyncableItems(forUuids uuids: [String]) async -> [SyncableItem]?

  /// The books, volumes and folders played after `date`, read on a background context. nil when the read failed (never
  /// "nothing played")
  func getItemsPlayed(after date: Date) async -> [SyncableItem]?

  /// Every user bookmark of the items at these paths, grouped by path, read on a background
  /// context in batches: a first sync registers the whole library
  func getUserBookmarks(forItemsAt relativePaths: [String]) async -> [String: [SimpleBookmark]]
}

extension LibraryService: LibrarySyncProtocol {
  public func updateLibraryLastBook(with relativePath: String?) async {
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        setLibraryLastBook(with: relativePath, context: context)
        continuation.resume()
      }
    }
  }

  public func fetchLibraryLastItem() async -> SimpleLibraryItem? {
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        let lastItem = getLibraryLastItem(context: context)
        continuation.resume(returning: lastItem)
      }
    }
  }

  public func itemExists(for relativePath: String) async -> Bool {
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        let storedItem = getItemReference(with: relativePath, context: context)

        continuation.resume(returning: storedItem != nil)
      }
    }
  }

  public func fetchRelativePath(forUuid uuid: String) async -> String? {
    guard Constants.isRealUuid(uuid) else { return nil }
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [context] in
        let fetchRequest = NSFetchRequest<NSDictionary>(entityName: "LibraryItem")
        // Ignoring letter case, as in `getRelativePath(forUuid:)`: a list's sync can lowercase the
        // book's uuid while its upload waits
        fetchRequest.predicate = NSPredicate(format: "%K ==[c] %@", #keyPath(LibraryItem.uuid), uuid)
        fetchRequest.propertiesToFetch = [#keyPath(LibraryItem.relativePath)]
        fetchRequest.resultType = .dictionaryResultType
        fetchRequest.fetchLimit = 1

        do {
          let relativePath = try context.fetch(fetchRequest).first?[#keyPath(LibraryItem.relativePath)] as? String
          continuation.resume(returning: relativePath)
        } catch {
          Self.logger.error("Failed to look up the item \(uuid): \(error)")
          continuation.resume(returning: nil)
        }
      }
    }
  }

  public func fetchSyncableItem(forUuid uuid: String) async -> SyncableItem? {
    guard Constants.isRealUuid(uuid) else { return nil }
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        let fetchRequest = NSFetchRequest<NSDictionary>(entityName: "LibraryItem")
        fetchRequest.propertiesToFetch = SyncableItem.fetchRequestProperties
        fetchRequest.resultType = .dictionaryResultType
        fetchRequest.predicate = NSPredicate(format: "%K == %@", #keyPath(LibraryItem.uuid), uuid)
        fetchRequest.fetchLimit = 1

        let results = try? context.fetch(fetchRequest) as? [[String: Any]]
        continuation.resume(returning: parseSyncableItems(from: results, context: context)?.first)
      }
    }
  }

  public func fetchAllUuids() async -> [String]? {
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [context] in
        let fetchRequest = NSFetchRequest<NSDictionary>(entityName: "LibraryItem")
        fetchRequest.propertiesToFetch = [#keyPath(LibraryItem.uuid)]
        fetchRequest.resultType = .dictionaryResultType

        do {
          let uuids = try context.fetch(fetchRequest).compactMap { $0[#keyPath(LibraryItem.uuid)] as? String }
          continuation.resume(returning: uuids.filter(Constants.isRealUuid))
        } catch {
          Self.logger.error("Failed to read the library's uuids: \(error)")
          continuation.resume(returning: nil)
        }
      }
    }
  }

  public func getSyncableItems(forUuids uuids: [String]) async -> [SyncableItem]? {
    guard !uuids.isEmpty else { return [] }
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        var items = [SyncableItem]()
        // A few hundred per IN list keeps each fetch well under SQLite's bound-variable limit
        for start in stride(from: 0, to: uuids.count, by: 500) {
          let fetchRequest = NSFetchRequest<NSDictionary>(entityName: "LibraryItem")
          fetchRequest.propertiesToFetch = SyncableItem.fetchRequestProperties
          fetchRequest.resultType = .dictionaryResultType
          fetchRequest.predicate = NSPredicate(
            format: "%K IN %@",
            #keyPath(LibraryItem.uuid),
            Array(uuids[start..<min(start + 500, uuids.count)])
          )
          do {
            let results = try context.fetch(fetchRequest) as? [[String: Any]]
            items += parseSyncableItems(from: results, context: context) ?? []
          } catch {
            Self.logger.error("Failed to read items by uuid: \(error)")
            continuation.resume(returning: nil)
            return
          }
        }
        // A folder's path sorts before its contents', so it's registered first
        items.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        continuation.resume(returning: items)
      }
    }
  }

  public func getItemsPlayed(after date: Date) async -> [SyncableItem]? {
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        let fetchRequest = NSFetchRequest<NSDictionary>(entityName: "LibraryItem")
        fetchRequest.propertiesToFetch = SyncableItem.fetchRequestProperties
        fetchRequest.resultType = .dictionaryResultType
        fetchRequest.predicate = NSPredicate(
          format: "%K > %@",
          #keyPath(LibraryItem.lastPlayDate),
          date as NSDate
        )
        do {
          let results = try context.fetch(fetchRequest) as? [[String: Any]]
          continuation.resume(returning: parseSyncableItems(from: results, context: context))
        } catch {
          Self.logger.error("Failed to read the items played: \(error)")
          continuation.resume(returning: nil)
        }
      }
    }
  }

  public func getUserBookmarks(forItemsAt relativePaths: [String]) async -> [String: [SimpleBookmark]] {
    guard !relativePaths.isEmpty else { return [:] }
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        var bookmarks = [String: [SimpleBookmark]]()
        for start in stride(from: 0, to: relativePaths.count, by: 500) {
          let fetchRequest = NSFetchRequest<NSDictionary>(entityName: "Bookmark")
          fetchRequest.propertiesToFetch = SimpleBookmark.fetchRequestProperties
          fetchRequest.resultType = .dictionaryResultType
          fetchRequest.predicate = NSPredicate(
            format: "%K IN %@ && type == %d",
            #keyPath(Bookmark.item.relativePath),
            Array(relativePaths[start..<min(start + 500, relativePaths.count)]),
            BookmarkType.user.rawValue
          )
          fetchRequest.sortDescriptors = [NSSortDescriptor(key: #keyPath(Bookmark.time), ascending: true)]
          do {
            let results = try context.fetch(fetchRequest) as? [[String: Any]]
            for bookmark in parseFetchedBookmarks(from: results) ?? [] {
              bookmarks[bookmark.relativePath, default: []].append(bookmark)
            }
          } catch {
            // Registration goes on without these bookmarks: make the loss traceable
            Self.logger.error("Failed to read bookmarks for registration: \(error)")
          }
        }
        continuation.resume(returning: bookmarks)
      }
    }
  }

  public func getItemDuration(at relativePath: String) async -> Double? {
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        let duration = self.getItemProperty(
          #keyPath(LibraryItem.duration),
          relativePath: relativePath,
          context: context
        ) as? Double

        continuation.resume(returning: duration)
      }
    }
  }

  public func updateInfo(for itemsDict: [String: SyncableItem], parentFolder: String?) async {
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        guard let storedItems = getItems(in: Array(itemsDict.keys), parentFolder: parentFolder, context: context) else {
          continuation.resume()
          return
        }

        for storedItem in storedItems {
          guard let item = itemsDict[storedItem.relativePath] else { continue }

          updateInfo(for: item, context: context, shouldSaveContext: false)
        }

        dataManager.saveSyncContext(context)
        continuation.resume()
      }
    }
  }

  public func updateInfo(for item: SyncableItem) async {
    return await updateInfo(for: item, ignoreCurrentTime: false)
  }

  public func updateInfo(for item: SyncableItem, ignoreCurrentTime: Bool) async {
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        updateInfo(
          for: item,
          context: context,
          shouldSaveContext: true,
          ignoreCurrentTime: ignoreCurrentTime
        )
        continuation.resume()
      }
    }
  }

  private func updateInfo(
    for item: SyncableItem,
    context: NSManagedObjectContext,
    shouldSaveContext: Bool,
    ignoreCurrentTime: Bool = false
  ) {
    guard let storedItem = getItem(with: item.relativePath, context: context) else { return }

    storedItem.title = item.title
    storedItem.details = item.details
    storedItem.duration = item.duration
    storedItem.orderRank = Int16(item.orderRank)
    if !ignoreCurrentTime {
      storedItem.currentTime = item.currentTime
      storedItem.percentCompleted = item.percentCompleted
      storedItem.isFinished = item.isFinished

      if let timestamp = item.lastPlayDateTimestamp {
        storedItem.lastPlayDate = Date(timeIntervalSince1970: timestamp)
      } else {
        storedItem.lastPlayDate = nil
      }
    }

    storedItem.remoteURL = item.remoteURL
    storedItem.artworkURL = item.artworkURL
    storedItem.type = item.type.itemType
    storedItem.speed = Float(item.speed ?? 1.0)
    
    if !item.uuid.isEmpty {
      storedItem.uuid = item.uuid
    }
    
    if let remoteExternalResources = item.externalResources {
      // Resource identity is the (providerName, providerId) PAIR — the contract
      // everywhere else in this feature (setExternalResource dedup, findResource
      // scoping): the same providerId can legitimately exist under BOTH providers,
      // so diffing on providerId alone mis-reconciles cross-provider collisions.
      struct ResourceKey: Hashable {
        let providerName: String
        let providerId: String
      }
      let remoteByKey = Dictionary(
        remoteExternalResources.map {
          (ResourceKey(providerName: $0.providerName, providerId: $0.providerId), $0)
        },
        uniquingKeysWith: { first, _ in first }
      )
      let localKeys = Set(storedItem.resourcesArray.map {
        ResourceKey(providerName: $0.providerName, providerId: $0.providerId)
      })
      let keysToAdd = Set(remoteByKey.keys).subtracting(localKeys)

      for localResource in storedItem.resourcesArray {
        let key = ResourceKey(
          providerName: localResource.providerName,
          providerId: localResource.providerId
        )
        if let remoteData = remoteByKey[key] {
          if remoteData.syncStatus != localResource.syncStatus {
            localResource.syncStatus = remoteData.syncStatus
          }
        } else if localResource.syncStatus != ExternalResource.SyncStatus.notSynced.rawValue {
          // Only reconcile-away resources the server has SEEN: a locally-created link
          // whose upload task hasn't run yet is legitimately absent from the server
          // payload, and deleting it here loses the link before it ever syncs.
          storedItem.removeFromExternalResources(localResource)
          context.delete(localResource)
        }
      }

      for keyToAdd in keysToAdd {
        guard let remoteData = remoteByKey[keyToAdd] else {
          continue
        }
        
        let resourceEntity = NSEntityDescription.entity(forEntityName: "ExternalResource", in: context)!
        let external = ExternalResource(entity: resourceEntity, insertInto: context)
        
        external.providerId = remoteData.providerId
        external.providerName = remoteData.providerName
        external.syncStatus = remoteData.syncStatus
        external.lastSyncedAt = remoteData.lastSyncedAt
        external.processedFile = remoteData.processedFile
        // The cross-device server identity — without it IntegrationHostResolver returns nil
        // and a synced-down resource can never resolve to a saved connection on this device.
        external.hostId = remoteData.hostId
        
        external.libraryItem = storedItem
        storedItem.addToExternalResources(external)
      }
    }
    
    if let allExternalItems = self.findResourceEntities(for: storedItem.uuid, context: context),
       allExternalItems.count > storedItem.resourcesArray.count {
      let allSet = Set(allExternalItems)
      let keepSet = Set(storedItem.resourcesArray)
      
      // 2. Find the difference (things in 'all' but NOT in 'keep')
      let toDelete = allSet.subtracting(keepSet)
      
      // 3. Delete them from the context
      toDelete.forEach { resource in
        context.delete(resource)
      }
    }

    if shouldSaveContext {
      dataManager.saveSyncContext(context)
    }
  }
  
  public func updateExternalResource(for item: SyncableExternalResource, itemUuid: String) async {
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        let externalResource = self.findResourceEntities(for: itemUuid, context: context)?.first {
          $0.providerName == item.providerName && $0.providerId == item.providerId
        }
        if let externalResource {
          externalResource.syncStatus = item.syncStatus
          externalResource.processedFile = item.processedFile
          dataManager.saveSyncContext(context)
        }
        continuation.resume()
      }
    }
  }

  public func storeNewItems(from itemsDict: [String: SyncableItem], parentFolder: String?) async {
    await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        let incomingKeys = Set(itemsDict.keys)
        let storedKeys = Set(getItemIdentifiers(in: parentFolder, context: context) ?? [])
        let newKeys = incomingKeys.subtracting(storedKeys)

        for key in newKeys {
          guard let item = itemsDict[key] else { continue }

          switch item.type {
          case .book:
            addBook(from: item, parentFolder: parentFolder, context: context)
          case .folder, .bound:
            addFolder(from: item, parentFolder: parentFolder, context: context)
          }
        }

        dataManager.saveSyncContext(context)
        continuation.resume()
      }
    }

    // No re-sort needed: an automatically-sorted parent derives its order from
    // the rule at query time, so the server ranks these inserts carry have no
    // visible effect there. (Custom parents intentionally follow server ranks.)
  }

  func addBook(from item: SyncableItem, parentFolder: String?, context: NSManagedObjectContext) {
    let newBook = Book(
      syncItem: item,
      context: context
    )
    
    if let externalResources = item.externalResources, externalResources.count > 0 {
      for externalResource in externalResources {
        let resourceEntity = NSEntityDescription.entity(forEntityName: "ExternalResource", in: context)!
        let external = ExternalResource(entity: resourceEntity, insertInto: context)
        
        external.providerId = externalResource.providerId
        external.providerName = externalResource.providerName
        external.syncStatus = externalResource.syncStatus
        external.lastSyncedAt = externalResource.lastSyncedAt
        external.processedFile = externalResource.processedFile
        external.hostId = externalResource.hostId
        
        external.libraryItem = newBook
        newBook.addToExternalResources(external)
      }
    }

    if let relativePath = parentFolder,
      let folder = getItem(with: relativePath, context: context) as? Folder
    {
      folder.addToItems(newBook)
    } else {
      let library = getLibraryReference(context: context)
      library.addToItems(newBook)
    }
  }

  func addFolder(from item: SyncableItem, parentFolder: String?, context: NSManagedObjectContext) {
    // This shouldn't fail
    try? createFolderOnDisk(title: item.title, inside: parentFolder, context: context)

    let newFolder = Folder(
      syncItem: item,
      context: context
    )

    // insert into existing folder or library at index
    if let relativePath = parentFolder,
      let folder = getItemReference(with: relativePath, context: context) as? Folder
    {
      folder.addToItems(newFolder)
    } else {
      let library = getLibraryReference(context: context)
      library.addToItems(newFolder)
    }
  }

  public func addBookmark(from bookmark: SimpleBookmark) async {
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        /// A listing mostly repeats what's here already, which isn't news to anyone watching
        var isChanged = false
        if let fetchedBookmark = getBookmarkReference(from: bookmark, context: context) {
          isChanged = fetchedBookmark.note != bookmark.note
          fetchedBookmark.note = bookmark.note
        } else if let item = getItemReference(with: bookmark.relativePath, context: context) {
          let newBookmark = Bookmark(with: bookmark.time, type: bookmark.type, context: context)
          newBookmark.note = bookmark.note
          item.addToBookmarks(newBookmark)
          isChanged = true
        }

        dataManager.saveSyncContext(context)
        if isChanged {
          bookmarksPassthroughPublisher.send(bookmark.relativePath)
        }
        continuation.resume()
      }
    }
  }

  public func getAllNestedItems(inside relativePath: String) -> [SyncableItem]? {
    let fetchRequest: NSFetchRequest<NSDictionary> = NSFetchRequest<NSDictionary>(entityName: "LibraryItem")
    fetchRequest.propertiesToFetch = SyncableItem.fetchRequestProperties
    fetchRequest.resultType = .dictionaryResultType
    fetchRequest.predicate = NSPredicate(
      format: "%K BEGINSWITH %@",
      #keyPath(LibraryItem.folder.relativePath),
      relativePath
    )

    let context = self.dataManager.getBackgroundContext()
    var items: [SyncableItem]?
    context.performAndWait {
      let results = try? context.fetch(fetchRequest) as? [[String: Any]]
      items = parseSyncableItems(from: results, context: context)
    }

    return items
  }

  func parseSyncableItems(from results: [[String: Any]]?, context: NSManagedObjectContext) -> [SyncableItem]? {
    // One grouped fetch for all rows — a per-item fetch here is an N+1 on the sync path.
    let resourcesByUuid = findResourcesGrouped(
      forUuids: results?.compactMap { $0["uuid"] as? String } ?? [],
      context: context
    )
    let volumeProviders = mediaServerVolumeProviders(
      forBooksAt: results?.compactMap { row in
        (row["type"] as? Int16) == ItemType.book.rawValue ? row["relativePath"] as? String : nil
      } ?? [],
      context: context
    )
    return results?.compactMap({ dictionary -> SyncableItem? in
      guard
        let uuid = dictionary["uuid"] as? String,
        let relativePath = dictionary["relativePath"] as? String,
        let originalFileName = dictionary["originalFileName"] as? String,
        let title = dictionary["title"] as? String,
        let details = dictionary["details"] as? String,
        let speed = dictionary["speed"] as? Double,
        let currentTime = dictionary["currentTime"] as? Double,
        let duration = dictionary["duration"] as? Double,
        let percentCompleted = dictionary["percentCompleted"] as? Double,
        let isFinished = dictionary["isFinished"] as? Bool,
        let orderRank = dictionary["orderRank"] as? Int,
        let rawType = dictionary["type"] as? Int16,
        let type = SimpleItemType(rawValue: rawType)
      else { return nil }

      var lastPlayDateTimestamp: Double?

      if let lastPlayDate = dictionary["lastPlayDate"] as? Date {
        lastPlayDateTimestamp = lastPlayDate.timeIntervalSince1970
      }
      
      let externalResources = resourcesByUuid[uuid]

      return SyncableItem(
        relativePath: relativePath,
        remoteURL: dictionary["remoteURL"] as? URL,
        artworkURL: dictionary["artworkURL"] as? URL,
        originalFileName: originalFileName,
        title: title,
        details: details,
        speed: speed,
        currentTime: currentTime,
        duration: duration,
        percentCompleted: percentCompleted,
        isFinished: isFinished,
        orderRank: orderRank,
        lastPlayDateTimestamp: lastPlayDateTimestamp,
        type: type,
        uuid: uuid,
        externalResources: externalResources?.map({
          SyncableExternalResource(
            providerName: $0.providerName,
            providerId: $0.providerId,
            syncStatus: $0.syncStatus,
            lastSyncedAt: $0.lastSyncedAt,
            processedFile: $0.processedFile,
            hostId: $0.hostId
          )
        }),
        volumeMediaServerProviderName: type == .book ? Self.parentPath(of: relativePath).flatMap { volumeProviders[$0] } : nil
      )
    })
  }

  /// The media server each streamed volume among the books' parents streams from, keyed by the
  /// volume's path. One fetch for all of them.
  func mediaServerVolumeProviders(forBooksAt relativePaths: [String], context: NSManagedObjectContext) -> [String: String] {
    let parentPaths = Set(relativePaths.compactMap(Self.parentPath(of:)))
    guard !parentPaths.isEmpty else { return [:] }

    let fetchRequest: NSFetchRequest<LibraryItem> = LibraryItem.fetchRequest()
    fetchRequest.predicate = NSPredicate(
      format: "%K == %d AND %K IN %@",
      #keyPath(LibraryItem.type), ItemType.bound.rawValue,
      #keyPath(LibraryItem.relativePath), Array(parentPaths)
    )

    return ((try? context.fetch(fetchRequest)) ?? []).reduce(into: [:]) { providers, volume in
      let provider = volume.resourcesArray
        .map(\.providerName)
        .filter { ExternalResource.ProviderName(rawValue: $0)?.mediaServer != nil }
        .sorted()
        .first
      if let provider, let path = volume.relativePath {
        providers[path] = provider
      }
    }
  }

  static func parentPath(of relativePath: String) -> String? {
    guard let slash = relativePath.lastIndex(of: "/") else { return nil }

    return String(relativePath[..<slash])
  }

  public func removeItems(notIn identifiers: [String], parentFolder: String?) async {
    return await withCheckedContinuation { continuation in
      let context = dataManager.getBackgroundContext()
      context.perform { [unowned self, context] in
        guard
          let items = getItems(notIn: identifiers, parentFolder: parentFolder, context: context)
        else {
          continuation.resume()
          return
        }

        let backupFolderURL = DataManager.getBackupFolderURL()
        let processedFolderURL = DataManager.getProcessedFolderURL()

        /// Try to move files to backup folder before deleting
        for item in items {
          createBackup(
            for: item,
            parentFolder: parentFolder,
            processedFolderURL: processedFolderURL,
            backupFolderURL: backupFolderURL
          )
        }

        try? delete(items, mode: .deep, context: context)
        continuation.resume()
      }
    }
  }
  
  public func getItemResourcesSnapshot(for relativePath: String) -> (uuid: String, resources: [SyncableExternalResource])? {
    let context = self.dataManager.getBackgroundContext()

    var snapshot: (uuid: String, resources: [SyncableExternalResource])?
    context.performAndWait {
      let fetchRequest: NSFetchRequest<LibraryItem> = LibraryItem.fetchRequest()
      fetchRequest.predicate = NSPredicate(format: "%K == %@", #keyPath(LibraryItem.relativePath), relativePath)
      fetchRequest.fetchLimit = 1

      guard let item = try? context.fetch(fetchRequest).first else { return }

      let resources = item.resourcesArray.map {
        SyncableExternalResource(
          providerName: $0.providerName,
          providerId: $0.providerId,
          syncStatus: $0.syncStatus,
          lastSyncedAt: $0.lastSyncedAt,
          processedFile: $0.processedFile,
          hostId: $0.hostId
        )
      }

      snapshot = (uuid: item.uuid, resources: resources)
    }

    return snapshot
  }
  
  func getItemReference(with relativePath: String, context: NSManagedObjectContext) -> LibraryItem? {
    let fetchRequest: NSFetchRequest<LibraryItem> = LibraryItem.fetchRequest()
    fetchRequest.predicate = NSPredicate(format: "%K == %@", #keyPath(LibraryItem.relativePath), relativePath)
    fetchRequest.fetchLimit = 1
    fetchRequest.propertiesToFetch = [
      #keyPath(LibraryItem.relativePath),
      #keyPath(LibraryItem.originalFileName),
    ]

    return try? context.fetch(fetchRequest).first
  }

  private func createBackup(
    for item: SimpleLibraryItem,
    parentFolder: String?,
    processedFolderURL: URL,
    backupFolderURL: URL
  ) {
    let fileURL = processedFolderURL.appendingPathComponent(item.relativePath)

    guard FileManager.default.fileExists(atPath: fileURL.path) else { return }

    if let parentFolder {
      try? createFolderIfNeeded(for: parentFolder, inside: backupFolderURL)
    }

    let destinationURL = backupFolderURL.appendingPathComponent(item.relativePath)
    try? FileManager.default.moveItem(atPath: fileURL.path, toPath: destinationURL.path)
  }

  private func createFolderIfNeeded(for folderPath: String, inside folderURL: URL) throws {
    let url = folderURL.appendingPathComponent(folderPath)

    if !FileManager.default.fileExists(atPath: url.path) {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
  }

  public func loadChaptersIfNeeded(relativePath: String) async {
    let fileURL = DataManager.getProcessedFolderURL().appendingPathComponent(relativePath)

    await loadChaptersIfNeeded(relativePath: relativePath, asset: AVAsset(url: fileURL))
  }
}
