//
//  LibraryRootView.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 10/8/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import DirectoryWatcher
import SwiftUI

struct LibraryRootView: View {
  let showSecondOnboarding: () -> Void
  let showImport: () -> Void

  @State private var path = [LibraryNode]()

  @State private var newFolderName: String = ""
  @State private var isFirstLoad = true
  /// The Library tab is on screen: an import's placement prompt can't be presented from a hidden tab
  @State private var isVisible = false

  @State private var importOperationState = ImportOperationState()
  @State private var loadingState = LoadingOverlayState()

  @StateObject private var documentFolderWatcher = DirectoryWatcher.watch(
    DataManager.getDocumentsFolderURL(),
    ignoreDirectories: false
  )!
  @StateObject private var sharedFolderWatcher = DirectoryWatcher.watch(
    DataManager.getSharedFilesFolderURL(),
    ignoreDirectories: false
  )!

  /// Environment
  @StateObject private var theme = ThemeViewModel()

  @EnvironmentObject private var playerManager: PlayerManager
  @EnvironmentObject private var importManager: ImportManager
  @EnvironmentObject private var externalImportEvents: ExternalImportEvents
  @EnvironmentObject private var singleFileDownloadService: SingleFileDownloadService
  @EnvironmentObject private var listSyncRefreshService: ListSyncRefreshService

  @Environment(\.listState) private var listState
  @Environment(\.playerState) private var playerState
  @Environment(\.libraryService) private var libraryService
  @Environment(\.playbackService) private var playbackService
  @Environment(\.syncService) private var syncService
  @Environment(\.hardcoverService) private var hardcoverService

  var body: some View {
    NavigationStack(path: $path) {
      ItemListView {
        ItemListViewModel(
          libraryNode: .root,
          libraryService: libraryService,
          playbackService: playbackService,
          playerManager: playerManager,
          syncService: syncService,
          listSyncRefreshService: listSyncRefreshService,
          loadingState: loadingState,
          listState: listState,
          singleFileDownloadService: singleFileDownloadService
        )
      }
      .navigationDestination(for: LibraryNode.self) { node in
        ItemListView {
          ItemListViewModel(
            libraryNode: node,
            libraryService: libraryService,
            playbackService: playbackService,
            playerManager: playerManager,
            syncService: syncService,
            listSyncRefreshService: listSyncRefreshService,
            loadingState: loadingState,
            listState: listState,
            singleFileDownloadService: singleFileDownloadService
          )
        }
        .navigationBarTitleDisplayMode(.inline)
        .errorAlert(error: $loadingState.error)
      }
      .errorAlert(error: $loadingState.error)
      .loadingOverlay(loadingState.show, message: loadingState.message)
      .onAppear {
        guard isFirstLoad else { return }

        isFirstLoad = false

        Task {
          await handleLibraryLoaded()
        }
      }
      // Coming back to the app. UIKit's notification, not `scenePhase`: the app hosts SwiftUI in a
      // `UIHostingController`, where `scenePhase` doesn't change when the app goes to the background.
      .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
        // The folder watchers miss what arrives while the app is suspended, like a file shared from another
        // app (the share extension writes it into the shared folder), so look in the folders again
        importManager.notifyPendingFiles()
        // As below: a download still writing into Documents is offered once it has finished
        if !singleFileDownloadService.isDownloading {
          showImport()
        }

        // The folder on screen syncs with the cloud, as on Android: not the folders behind it, and not while
        // another tab is up (a list syncs when it appears). Folder progress held back in the background is
        // applied first, whichever folder is open.
        guard isVisible else { return }
        if playbackService.processFoldersStaleProgress() {
          listState.reloadAll()
        }
        listState.requestSync((path.last ?? .root).listScope)
      }
      .onReceive(syncService.downloadErrorPublisher) { (relativePath, error) in
        let errorMessage = "\(relativePath)\n\(error.localizedDescription)"
        loadingState.error = BookPlayerError.networkError(errorMessage)
      }
      .onReceive(importManager.observeFiles()) { files in
        guard !files.isEmpty, !singleFileDownloadService.isDownloading else { return }

        showImport()
      }
      .onReceive(documentFolderWatcher.newFilesPublisher) { files in
        files.forEach { importManager.process($0) }
      }
      .onReceive(sharedFolderWatcher.newFilesPublisher) { files in
        files.forEach { importManager.process($0) }
      }
      .onReceive(importManager.operationPublisher) { operation in
        importOperationState.isOperationActive = true
        importOperationState.processingTitle = String.localizedStringWithFormat(
          "import_processing_description".localized,
          operation.files.count
        )
        operation.completionBlock = {
          DispatchQueue.main.async {
            self.importOperationState.isOperationActive = false
            self.importOperationState.processingTitle = ""
            self.handleOperationCompletion(
              .local(files: operation.processedFiles),
              suggestedFolderName: operation.suggestedFolderName,
              cover: operation.archiveCover
            )
          }
        }

        importManager.start(operation)
      }
      .onReceive(externalImportEvents.confirmedBatches) { externalResources in
        Task {
          self.handleOperationCompletion(.external(files: externalResources), suggestedFolderName: nil)
        }
      }
    }
    .modifier(
      ImportPlacementPrompt(
        model: ImportPlacementModel(
          libraryService: libraryService,
          syncService: syncService,
          playerManager: playerManager
        ),
        importOperationState: importOperationState,
        loadingState: loadingState,
        isLibraryVisible: isVisible,
        isImportScreenShown: importManager.isImportScreenShown
      )
    )
    .onAppear { isVisible = true }
    .onDisappear { isVisible = false }
    .tint(theme.linkColor)
    .environmentObject(theme)
    .environment(\.loadingState, loadingState)
    .environment(\.importOperationState, importOperationState)
  }

  func handleLibraryLoaded() async {
    await loadLastBookIfNeeded()
    importManager.notifyPendingFiles()
    /// Open the player on launch when enabled and a book is loaded. Checked here, after the load above,
    /// so it covers both a plain cold launch (where `loadLastBookIfNeeded` just loaded the last book)
    /// and the case where the book was already loaded by another scene (e.g. CarPlay) — which makes the
    /// `currentItem == nil` guard inside `loadLastBookIfNeeded` return early. Files waiting to be
    /// imported take the screen instead: their import screen and the player can't both present
    if UserDefaults.standard.bool(forKey: Constants.UserDefaults.openPlayerOnAppLaunch),
       playerManager.currentItem != nil,
       !importManager.hasPendingFiles() {
      playerState.showPlayer = true
    }
    showSecondOnboarding()

    let pendingActions = AppServices.shared.pendingURLActions
    AppServices.shared.pendingURLActions.removeAll()
    for action in pendingActions {
      ActionParserService.handleAction(action)
    }
  }

  func loadLastBookIfNeeded() async {
    guard
      playerManager.currentItem == nil,
      let libraryItem = libraryService.getLibraryLastItem()
    else { return }

    do {
      try await AppServices.shared.coreServices?.playerLoaderService.loadPlayer(
        libraryItem.relativePath,
        intent: .idle,
        recordAsLastBook: false
      )
      if UserDefaults.standard.bool(forKey: Constants.UserActivityPlayback) {
        UserDefaults.standard.removeObject(forKey: Constants.UserActivityPlayback)
        playerManager.play()
      }

      if UserDefaults.standard.bool(forKey: Constants.UserDefaults.showPlayer) {
        UserDefaults.standard.removeObject(forKey: Constants.UserDefaults.showPlayer)
        playerState.showPlayer = true
      }
    } catch BPPlayerError.fileMissing {
      // Silent preload: if the last-played file is missing on disk,
      // swallow the error. The user will see the proper alert if/when
      // they explicitly try to play this book. Surfacing it here would
      // race with other cold-launch presentations (e.g. the import sheet).
    } catch {
      loadingState.error = error
    }
  }

  /// The import's items, and the uuids of its folders that got a cover found among their files
  private func insertFiles(_ files: [URL]) async -> ([SimpleLibraryItem], [String]) {
    let items = await libraryService.insertImportedItems(from: files)
    return (items, libraryService.takeFoldersWithImportedCovers())
  }

  /// Sends the covers an import found in its folders (`LibraryService` stored them as each folder's
  /// artwork) as a cover set by hand is sent. Run once the import's moves are done: the upload reads
  /// the artwork at the path it's given when it runs, after the folder's own upload.
  private func scheduleFolderCoverUploads(forFolders uuids: [String]) {
    for folder in libraryService.getItemRefs(forUuids: uuids) {
      syncService.scheduleUploadArtwork(relativePath: folder.relativePath, uuid: folder.uuid)
    }
  }

  func handleOperationCompletion(_ importSource: ImportSource, suggestedFolderName: String?, cover: Data? = nil) {
    let (filesCount, isStream): (Int, Bool) = switch importSource {
    case .local(let files): (files.count, false)
    case .external(let externals): (externals.count, true)
    }

    guard filesCount > 0 else {
      return
    }

    /// Where the import lands: the location browsed now, not after the network calls below
    let importNode = path.last ?? .root

    let streamTitle = String.localizedStringWithFormat("import_processing_description".localized, filesCount)
    if isStream {
      // A file import shows its copying; a stream import has none, so its insert and Hardcover's
      // match get the same spinner
      importOperationState.isOperationActive = true
      importOperationState.processingTitle = streamTitle
    }

    Task { @MainActor in
      defer {
        // Unless a file import or a download has taken the spinner over since
        if isStream, importOperationState.processingTitle == streamTitle {
          importOperationState.isOperationActive = false
          importOperationState.processingTitle = ""
        }
      }

      /// The browsed folder as it is now: a sync pull can rename it while it's open, or replace it
      /// (the folder at its path then has another uuid, which the sync move must name), or delete
      /// it, which lands the import at the root
      func currentFolder(uuid: String, path: String) -> SimpleLibraryItem? {
        let currentPath = libraryService.getItemRefs(forUuids: [uuid]).first?.relativePath ?? path
        return libraryService.getSimpleItem(with: currentPath).flatMap { $0.type == .folder ? $0 : nil }
      }
      let landing = importNode.folderRelativePath.flatMap { currentFolder(uuid: importNode.uuid, path: $0) }
      /// Where the import ends up: a stream is created there, a file import is moved there below
      var landed = isStream ? landing : nil

      let processedItems: [SimpleLibraryItem]
      var foldersWithCovers = [String]()
      switch importSource {
      case .local(let files):
        (processedItems, foldersWithCovers) = await insertFiles(files)
      case .external(let externals):
        // Created in the browsed folder; file imports are copied to the root and moved there below
        processedItems = await libraryService.insertItems(
          fromResources: externals,
          inside: landing?.relativePath
        )
      }

      /// Nothing created (no item in the batch could become a book): nothing to place
      guard !processedItems.isEmpty else { return }

      var itemIdentifiers = processedItems.map({ $0.relativePath })
      let itemIdentifiersPairs = processedItems.map({ LibraryItemRef(relativePath: $0.relativePath, uuid: $0.uuid) })
      var nameTakenError: Error?
      do {
        await syncService.scheduleUpload(items: processedItems)
        /// Move imported files to current selected folder so the user can see them. Found again
        /// here, with nothing awaited before the moves: the copy and insert above can take seconds
        if !isStream,
          let landing,
          let destination = currentFolder(uuid: landing.uuid, path: landing.relativePath) {
          let folderRelativePath = destination.relativePath
          // One whose name is taken in that folder stays at the root
          let outcome = try libraryService.moveItems(itemIdentifiersPairs, inside: folderRelativePath)
          if !outcome.moved.isEmpty {
            syncService.scheduleMove(
              items: outcome.moved,
              to: LibraryItemRef(relativePath: folderRelativePath, uuid: destination.uuid)
            )
          }
          /// Update identifiers after moving for the follow up action alert
          let movedPaths = Set(outcome.moved.map(\.relativePath))
          itemIdentifiers = itemIdentifiers.map { movedPaths.contains($0) ? "\(folderRelativePath)/\($0)" : $0 }
          nameTakenError = outcome.notMoved.first.map {
            LibraryService.nameTakenError(moving: $0.relativePath, into: folderRelativePath)
          }
          landed = destination
        }
      } catch {
        loadingState.error = error
        return
      }

      scheduleFolderCoverUploads(forFolders: foldersWithCovers)

      /// Reload all items
      listState.reloadAll(padding: itemIdentifiers.count)

      await hardcoverService.processAutoMatch(for: processedItems)

      /// Some names were taken in the folder, so the batch is split between it and the root: said
      /// instead of the placement prompt
      if let nameTakenError {
        loadingState.error = nameTakenError
        return
      }

      let availableFolders =
        self.libraryService.getItems(
          notIn: itemIdentifiers,
          parentFolder: landed?.relativePath
        )?.filter({ $0.type == .folder }) ?? []

      let singleFolder: SimpleLibraryItem? =
        processedItems.count == 1 && processedItems.allSatisfy({ $0.type == .folder })
        ? processedItems.first : nil

      var firstTitle: String?
      if let suggestedFolderName {
        firstTitle = suggestedFolderName
      } else if let relativePath = itemIdentifiers.first {
        /// Xcode Cloud is throwing an error on #keyPath(BookPlayerKit.LibraryItem.title)
        firstTitle =
          libraryService.getItemProperty(
            "title",
            relativePath: relativePath
          ) as? String
      }

      importOperationState.pendingPlacement = ImportPlacement(
        itemUuids: processedItems.map(\.uuid),
        hasOnlyBooks: processedItems.allSatisfy({ $0.type == .book }),
        singleFolderUuid: singleFolder?.uuid,
        availableFolders: availableFolders,
        suggestedFolderName: firstTitle,
        node: landed.map { .folder(title: $0.title, relativePath: $0.relativePath, uuid: $0.uuid) } ?? .root,
        cover: cover
      )
    }
  }
}

extension LibraryRootView {
  @MainActor
  final class Model {
    init() {}
  }
}

#Preview {
  LibraryRootView {
  } showImport: {
  }
}
