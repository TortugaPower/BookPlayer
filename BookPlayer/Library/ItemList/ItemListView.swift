//
//  ItemListView.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 2/8/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Combine
import SwiftUI

struct ItemListView: View {
  enum FocusTarget: Hashable { case primary }

  @StateObject var model: ItemListViewModel

  @State var activeAlert: ItemListAlert?
  @State var activeSheet: ItemListSheet?
  @State var activeConfirmationDialog: ConfirmationDialogType?
  @State var folderInput = FolderCreationInput()
  @State var folderNameRequest: FolderNameRequest?

  @State var showDocumentPicker = false
  @State var downloadURLInput = ""
  @State private var playingItemParentPath: String?

  @Namespace var customRotorNamespace
  @AccessibilityFocusState private var focus: FocusTarget?

  /// Set from `LibraryOptionsView`: rows, or tiles (cards or covers only)
  @AppStorage(
    wrappedValue: LibraryLayout.list,
    Constants.UserDefaults.libraryLayout,
    store: UserDefaults(suiteName: Constants.ApplicationGroupIdentifier)
  )
  var layout: LibraryLayout
  /// The narrowest a tile gets, larger with the text size
  @ScaledMetric(relativeTo: .body) var tileMinimumWidth: CGFloat = 150
  @ScaledMetric(relativeTo: .body) var coverMinimumWidth: CGFloat = 100
  /// A cover alone on a wide screen (iPad, iPhone Duo open), which would otherwise fit many small ones
  @ScaledMetric(relativeTo: .body) var wideCoverMinimumWidth: CGFloat = 140
  /// The Text Size setting on a Mac, where Dynamic Type (which scales the widths above) stays put
  @AppStorage(Constants.UserDefaults.macOSTextScale) var macOSTextScaleIndex: Double = 0.0
  @Environment(\.horizontalSizeClass) var horizontalSizeClass
  /// Where a fold runs top to bottom across the grid (iPhone Duo half open in landscape, the book
  /// pose), so its columns leave it in a gap
  @State var tileGridFold: TileGridFold?
  /// The tiles' title source, which a cover's menu names it by
  @AppStorage(
    wrappedValue: false,
    Constants.UserDefaults.libraryDisplayTitleSource,
    store: UserDefaults(suiteName: Constants.ApplicationGroupIdentifier)
  )
  var useOriginalFileName: Bool

  @Environment(\.libraryService) var libraryService
  @Environment(\.accountService) private var accountService
  @Environment(\.syncService) var syncService
  @Environment(\.syncQueueService) private var syncQueueService
  @Environment(\.hardcoverService) var hardcoverService
  @Environment(\.playerLoaderService) private var playerLoaderService
  @Environment(\.preferencesService) var preferencesService
  @Environment(\.listState) var listState
  @Environment(\.playerState) private var playerState
  @Environment(\.loadingState) private var loadingState
  @Environment(\.importOperationState) private var importOperationState
  @EnvironmentObject private var importManager: ImportManager
  @EnvironmentObject private var theme: ThemeViewModel

  /// A parked task in the sync lane: the blocked-refresh alert says sync is paused
  @State private var syncLanePaused = false

  init(initModel: @escaping () -> ItemListViewModel) {
    self._model = .init(wrappedValue: initModel())
  }

  // Computed bindings to help the compiler
  private var isAlertPresented: Binding<Bool> {
    Binding(
      get: { activeAlert != nil },
      set: { if !$0 { activeAlert = nil } }
    )
  }

  private var isFolderNamePresented: Binding<Bool> {
    Binding(
      get: { folderNameRequest != nil },
      set: { if !$0 { folderNameRequest = nil } }
    )
  }

  private var isConfirmationDialogPresented: Binding<Bool> {
    Binding(
      get: { activeConfirmationDialog != nil },
      set: { if !$0 { activeConfirmationDialog = nil } }
    )
  }

  var body: some View {
    contentView
      .accessibilityFocused($focus, equals: .primary)
      .toolbar {
        mainToolbar()
      }
      .miniPlayerSafeAreaInset()
      .listStyle(.plain)
      .applyListStyle(with: theme, background: theme.systemBackgroundColor)
      .navigationTitle(model.navigationTitle)
      .sheet(item: $activeSheet) { sheet in
        sheetContent(for: sheet)
      }
      .onAppear {
        // Lazily register a KVO observer for this folder's sort key so the
        // PreferencesSyncService catches local writes (sort tap, drag-reorder).
        if case .folder(_, _, let uuid) = model.libraryNode,
           Constants.isRealUuid(uuid) {
          preferencesService.register(folderUuid: uuid)
        }
      }
      .onReceive(preferencesService.preferencesChanged.receive(on: DispatchQueue.main)) { key in
        // Server-driven sort change for the location currently on screen: the
        // pulled pref value is already stored, and order is derived from it at
        // query time — so a re-fetch here is the entire application step.
        guard model.libraryNode.matchesSortPrefKey(key) else { return }
        listState.reloadAll()
      }
      .onReceive(NotificationCenter.default.publisher(for: .bookPlayed).receive(on: DispatchQueue.main)) { notification in
        // A play stamps its book's lastPlayDate and its parent folders' (saved) before
        // this fires, and "Most recent" sorts on that at query time, so a re-fetch moves
        // the row up. Only in a list that holds the book, and not when its row is already
        // first: resuming the book that played last moves nothing. An empty list is left
        // alone: its first page, still to load, comes in the new order.
        let relativePath = (notification.userInfo?["book"] as? PlayableItem)?.relativePath
        guard
          let relativePath,
          holdsBook(at: relativePath),
          !isFirstRow(holding: relativePath),
          isSortedByMostRecent,
          !model.items.isEmpty,
          !model.isFiltering,
          !model.editMode.isEditing
        else { return }
        model.reloadItems()
      }
  }

  /// Whether the book at `relativePath` is inside this list's location: the root holds every book
  private func holdsBook(at relativePath: String) -> Bool {
    guard let folder = model.libraryNode.folderRelativePath else { return true }

    return relativePath.hasPrefix(folder + "/")
  }

  /// Whether the list's first row is the book at `relativePath`, or a folder holding it
  private func isFirstRow(holding relativePath: String) -> Bool {
    ItemListViewModel.listShows(relativePath, in: Array(model.items.prefix(1)))
  }

  private var isSortedByMostRecent: Bool {
    guard case .automatic(.mostRecent) = preferencesService.effectiveSort(forLocation: currentLocation) else {
      return false
    }
    return true
  }

  @ViewBuilder
  private var contentView: some View {
    mainContent
      .confirmationDialog(
        activeConfirmationDialog.map { confirmationDialogTitle(for: $0) } ?? "",
        isPresented: isConfirmationDialogPresented,
        titleVisibility: .visible
      ) {
        if let dialog = activeConfirmationDialog {
          confirmationDialogContent(for: dialog)
        }
      }
      .alert(
        alertTitle(for: activeAlert),
        isPresented: isAlertPresented,
        presenting: activeAlert,
        actions: alertContent,
        message: { alert in
          if let message = alertMessage(for: alert) {
            Text(message)
          }
        }
      )
      // The folder name is its own alert, on its own view: asked for from the Move alert while that
      // one closes, SwiftUI shows it once that one is gone. Switching the Move alert's contents
      // instead (nil, then the name) can be dropped mid-animation, as on iOS 27
      .background {
        Color.clear
          .alert(
            folderNameRequest.map { folderNameTitle(for: $0) } ?? "",
            isPresented: isFolderNamePresented,
            presenting: folderNameRequest
          ) { request in
            createFolderAlert(type: request.type, placeholder: request.placeholder)
          } message: { request in
            if request.type == .bound {
              Text("bound_books_create_alert_description")
            }
          }
      }
      .fileImporter(
        isPresented: $showDocumentPicker,
        allowedContentTypes: [
          .audio,
          .movie,
          .zip,
          .folder,
        ],
        allowsMultipleSelection: true
      ) { result in
        switch result {
        case .success(let files):
          let alreadyExisting = model.handleFilePickerSelection(files)
          alreadyExisting.forEach { importManager.process($0) }
        case .failure(let error):
          loadingState.error = error
        }
      }
  }

  @ViewBuilder
  private var mainContent: some View {
    Group {
      if model.isListEmpty {
        EmptyListView(node: model.libraryNode) {
          activeConfirmationDialog = .addOptions
        }
        .acceptsDroppedFiles()
      } else {
        ScrollViewReader { scrollView in
          Group {
            if layout != .list {
              tileGrid
            } else {
              List(selection: $model.selectedSetItems) {
                ForEach(model.filteredResults, id: \.id) { item in
                  rowView(item)
                    .accessibilityRotorEntry(id: item.id, in: customRotorNamespace)
                    .moveDisabled(model.isFiltering)
                }
                .onMove { source, destination in
                  model.reorderItems(source: source, destination: destination)
                }

                if model.canLoadMore {
                  loadMoreView()
                }
              }
              .macContextMenu(forSelectionType: SimpleLibraryItem.ID.self) { itemIDs in
                let _ = { model.selectedSetItems = itemIDs }()
                if !model.selectedItems.isEmpty {
                  contextMenuContent(for: model.selectedItems)
                }
              }
              .acceptsDroppedFiles()
            }
          }
          .overlay {
            if model.isFiltering && model.filteredResults.isEmpty {
              if model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                /// Scope-only filter (e.g. "Folders") with no matches — no query text to echo.
                ContentUnavailableView.search
              } else {
                ContentUnavailableView.search(text: model.query)
              }
            }
          }
          .accessibilityElement(children: .contain)
          .accessibilityRotor("books_title") {
            customBookRotor(with: scrollView)
          }
          .accessibilityRotor("folders_title") {
            customFolderRotor(with: scrollView)
          }
          .bpSearchable(
            text: $model.query,
            isSearchFocused: $model.isSearchFocused,
            prompt: "search_title".localized + " \(model.libraryNode.title)",
            selectedScope: $model.scope
          )
          .environment(\.editMode, $model.editMode)
          .refreshable {
            importManager.notifyPendingFiles()
            do {
              try await model.refreshListState()
            } catch {
              self.activeAlert = .queuedTasks(paused: syncLanePaused)
            }
          }
          .environment(\.playingItemParentPath, playingItemParentPath)
          .environment(\.libraryNode, model.libraryNode)
        }
      }
    }
    // Once while the list is up: `observeQueueCounts()` is a new publisher on every call, so
    // `.onReceive` subscribed again (and took a replayed snapshot) on every render
    .task {
      for await counts in syncQueueService.observeQueueCounts().values {
        // Blocked too: an account-level pause from an upload holds this lane with none of its
        // own tasks parked
        syncLanePaused = counts.isBlocked(TaskQueueKey.sync) || counts.pausedCount(in: TaskQueueKey.sync) > 0
      }
    }
    .onReceive(
      model.singleFileDownloadService.eventsPublisher
        .throttle(for: .seconds(1), scheduler: DispatchQueue.main, latest: true)
    ) { event in
      switch event {
      case .starting:
        importOperationState.showDownload(
          totalFiles: model.singleFileDownloadService.downloadQueue.count + 1
        )
      case .progress(_, let progress):
        importOperationState.showDownload(
          totalFiles: model.singleFileDownloadService.downloadQueue.count + 1,
          progress: String(format: "%.2f%%", progress * 100)
        )
      case .bytesWritten(_, let bytesWritten):
        importOperationState.showDownload(
          totalFiles: model.singleFileDownloadService.downloadQueue.count + 1,
          progress: ByteCountFormatter.string(
            fromByteCount: bytesWritten,
            countStyle: ByteCountFormatter.CountStyle.file
          )
        )
      case .finished:
        importOperationState.isOperationActive = false
        importOperationState.processingTitle = ""
      case .error:
        if model.singleFileDownloadService.downloadQueue.count == 0 {
          importOperationState.isOperationActive = false
          importOperationState.processingTitle = ""
        }
      }
    }
    // Not throttled: another download's progress would take its place
    .onReceive(model.singleFileDownloadService.eventsPublisher) { event in
      guard case .error(let errorKind, let task, let underlyingError) = event else { return }

      model.handleSingleFileDownloadError(errorKind, task: task, underlyingError: underlyingError)
    }
    .task {
      focus = .primary
      await model.syncList()
    }
    .task(id: playerState.loadedBookRelativePath) {
      playingItemParentPath = model.getPathForParentOfPlayingItem(playerState.loadedBookRelativePath)
    }
    // The library asks the folder on screen when the app comes back (`LibraryRootView`)
    .onChange(of: listState.syncToken(for: model.reloadScope), initial: false) {
      Task {
        await model.syncList()
      }
    }
    .onChange(of: listState.token(for: .all), initial: false) {
      let padding = listState.padding(for: .all)
      model.reloadItems(with: padding)
    }
    .onChange(of: listState.token(for: model.reloadScope), initial: false) {
      let padding = listState.padding(for: model.reloadScope)
      model.reloadItems(with: padding)
    }
  }

  @ViewBuilder
  private func rowView(_ item: SimpleLibraryItem) -> some View {
    Group {
      if item.type == .folder {
        FolderView(item: item) {
          handleArtworkTap(for: item)
        }
      } else {
        BookView(item: item) {
          handleArtworkTap(for: item)
        }
        .onTapGesture {
          handleTap(on: item)
        }
        .accessibilityAction {
          guard !model.editMode.isEditing else {
            toggleSelection(of: item)
            return
          }

          handleTap(on: item)
        }
      }
    }
    /// For the release-check UI tests: the row's label includes its progress, so they find it by path
    .accessibilityIdentifier("library.row.\(item.relativePath)")
    .onAppear {
      Task {
        await model.prefetchIfNeeded(for: item)
      }
    }
    .swipeActions(edge: .trailing) {
      Button {
        model.selectedSetItems = [item.id]
        activeConfirmationDialog = .itemOptions
      } label: {
        Text("options_button")
      }
      Button("delete_button", role: .destructive) {
        model.selectedSetItems = [item.id]
        activeAlert = .delete
      }
      .tint(.red)
    }
    .listRowBackground(theme.systemBackgroundColor)
    .allowsHitTesting(!model.editMode.isEditing)
  }

  @ViewBuilder
  private func loadMoreView() -> some View {
    HStack {
      Spacer()
      ProgressView()
      Spacer()
    }
    .listRowBackground(theme.systemBackgroundColor)
    .accessibilityHidden(true)
    .task { await model.loadNextPage() }
  }

  /// Current location: `.libraryRoot`, `.folder(ref)`, or `.unresolved`.
  /// Read by the library-options sheet to (a) decide which sort key the checkmark
  /// reflects, and (b) tell the sticky-sort write path which folder is being changed.
  ///
  /// `.book` and folders with placeholder UUIDs map to `.unresolved` — distinct
  /// from `.libraryRoot` so writes never accidentally mutate the root pref.
  var currentLocation: SortLocation {
    switch model.libraryNode {
    case .root:
      return .libraryRoot
    case .book:
      return .unresolved
    case .folder(_, let relativePath, let uuid):
      guard Constants.isRealUuid(uuid) else { return .unresolved }
      return .folder(LibraryItemRef(relativePath: relativePath, uuid: uuid))
    }
  }


  @ViewBuilder
  func addFilesOptions() -> some View {
    Button("import_button", systemImage: "square.and.arrow.down") {
      showDocumentPicker = true
    }
    Button("download_from_url_title", systemImage: "link") {
      activeAlert = .downloadURL("")
    }
    Button("transfer_title", systemImage: "laptopcomputer.and.arrow.down") {
      listState.activeLibrarySheet = .transferFromComputer
    }
    Button("media_servers_title".localized, systemImage: "server.rack") {
      listState.activeLibrarySheet = .mediaServers
    }
    Button("create_playlist_button", systemImage: "folder.badge.plus") {
      /// Clean up just in case due to how List(selection:) works under the hood
      model.selectedSetItems.removeAll()
      folderInput.prepareForFolder()
      folderNameRequest = FolderNameRequest(folderInput)
    }
  }

  // MARK: - Toolbar
  @ToolbarContentBuilder
  private func mainToolbar() -> some ToolbarContent {
    if !model.editMode.isEditing {
      regularToolbarItems()
    } else {
      ToolbarItemGroup(placement: .confirmationAction) {
        editingToolbarTrailing()
      }
    }

    if model.editMode.isEditing {
      ToolbarItem(placement: .cancellationAction) {
        Button(
          model.selectedSetItems.count == model.items.count
            ? "deselect_all_title"
            : "select_all_title"
        ) {
          if model.selectedSetItems.count == model.items.count {
            model.selectedSetItems.removeAll()
          } else {
            model.handleSelectAll()
          }
        }
      }
      ToolbarItemGroup(placement: .bottomBar) {
        editingBottomBar()
      }
    }
  }

  /// iOS 26 Liquid Glass toolbar layout: separate `ToolbarItem`s connected by
  /// `ToolbarSpacer(.fixed, ...)` render as one shared capsule. Without the
  /// fixed spacer (or with `.flexible`), each item gets its own pill — which is
  /// what the cascading `.tint(theme.linkColor)` from `LibraryRootView` was
  /// producing previously.
  @ToolbarContentBuilder
  private func regularToolbarItems() -> some ToolbarContent {
    if importOperationState.isOperationActive {
      ToolbarItem(placement: .topBarTrailing) {
        importOperationButton
      }
      ToolbarSpacer(.fixed, placement: .topBarTrailing)
    }

    ToolbarItem(placement: .topBarTrailing) {
      libraryOptionsButton
    }

    ToolbarSpacer(.fixed, placement: .topBarTrailing)

    ToolbarItem(placement: .topBarTrailing) {
      ellipsisMenu
    }
  }

  @ViewBuilder
  private var importOperationButton: some View {
    Menu {
      Text(importOperationState.processingTitle)

      if importOperationState.isDownload {
        Button(role: .destructive) {
          cancelDownloads()
        } label: {
          Label("cancel_download_title", systemImage: "xmark.circle")
        }
        .tint(.red)
      }
    } label: {
      Image(systemName: "square.and.arrow.down")
        .symbolEffect(.pulse.wholeSymbol, options: .repeating)
        .foregroundStyle(theme.linkColor)
        // Without the progress, which changes every second
        .accessibilityLabel(importOperationState.processingTitle.components(separatedBy: "\n")[0])
    }
  }

  private func cancelDownloads() {
    model.singleFileDownloadService.cancelDownloads()
    importOperationState.isOperationActive = false
    importOperationState.processingTitle = ""
    // What a media server's folder had already downloaded waited for the rest to be offered
    importManager.notifyPendingFiles()
  }

  @ViewBuilder
  private var libraryOptionsButton: some View {
    Button {
      activeSheet = .libraryOptions
    } label: {
      Label("options_button", systemImage: "square.grid.2x2")
    }
  }

  @ViewBuilder
  private var ellipsisMenu: some View {
    Menu {
      ThemedSection {
        Button {
          withAnimation {
            model.selectedSetItems.removeAll()
            model.editMode = .active
          }
        } label: {
          Label("select_title".localized, systemImage: "checkmark.circle")
        }
      }

      ThemedSection {
        addFilesOptions()
      } header: {
        Text("playlist_add_title")
      }
    } label: {
      Label("more_title".localized, systemImage: "ellipsis")
    }
  }

  @ViewBuilder
  private func editingToolbarTrailing() -> some View {
    Button {
      withAnimation {
        model.editMode = .inactive
        model.selectedSetItems.removeAll()
      }
    } label: {
      Text("done_title".localized).bold()
    }
  }

  @ViewBuilder
  private func editingBottomBar() -> some View {
    let item = model.selectedItems.first
    let isSingle = model.selectedItems.count == 1

    // Left group: Edit, Move, Delete
    HStack {
      Button {
        activeSheet = .itemDetails(item!)
      } label: {
        Image(systemName: "square.and.pencil")
          .frame(width: 44, height: 44)
      }
      .disabled(!isSingle)

      Button {
        activeAlert = .moveOptions
      } label: {
        Image(systemName: "folder")
          .frame(width: 44, height: 44)
      }
      .disabled(model.selectedItems.isEmpty)

      Button {
        activeAlert = .delete
      } label: {
        Image(systemName: "trash")
          .frame(width: 44, height: 44)
      }
      .disabled(model.selectedItems.isEmpty)
    }

    Spacer()

    // Right: More options
    if model.selectedItems.isEmpty {
      Image(systemName: "ellipsis")
        .foregroundStyle(.secondary)
    } else {
      Menu {
        itemOptionsMenu()
      } label: {
        Image(systemName: "ellipsis")
      }
    }
  }

  private func handleArtworkTap(for item: SimpleLibraryItem) {
    switch syncService.getDownloadState(for: item) {
    case .notDownloaded:
      model.startDownload(of: item)
    case .downloading:
      cancelDownload(of: item.id)
    case .downloaded:
      switch item.type {
      case .folder:
        if let relativePath = model.getNextPlayableBookPath(in: item) {
          loadPlayer(with: relativePath)
        }
      case .bound, .book:
        loadPlayer(with: item.relativePath)
      }
    }
  }

  /// A book's tap: play it and open the player, or offer to cancel its download
  func handleTap(on item: SimpleLibraryItem) {
    switch syncService.getDownloadState(for: item) {
    case .downloading:
      cancelDownload(of: item.id)
    case .downloaded, .notDownloaded:
      loadPlayer(with: item.relativePath)
    }
  }

  func toggleSelection(of item: SimpleLibraryItem) {
    if model.selectedSetItems.contains(item.id) {
      model.selectedSetItems.remove(item.id)
    } else {
      model.selectedSetItems.insert(item.id)
    }
  }

  func cancelDownload(of relativePath: String) {
    model.selectedSetItems = [relativePath]
    if let item = model.selectedItems.first {
      activeAlert = .cancelDownload(item)
    }
  }

  func loadPlayer(with relativePath: String) {
    Task {
      do {
        try await playerLoaderService.loadPlayer(relativePath, intent: .wantsToPlay(.user))
        playerState.showPlayerBinding.wrappedValue = true
      } catch {
        loadingState.error = error
      }
    }
  }

  // Helper to unwrap optional alert for title
  private func alertTitle(for alert: ItemListAlert?) -> String {
    guard let alert = alert else { return "" }
    return alertTitle(for: alert)
  }

  // Helper to unwrap optional alert for message
  private func alertMessage(for alert: ItemListAlert?) -> String? {
    guard let alert = alert else { return nil }
    return alertMessage(for: alert)
  }
}

// MARK: - Options dialog
extension ItemListView {
  private var itemOptionsTitle: String {
    let isSingle: Bool = model.selectedItems.count == 1
    let title: String = isSingle ? (model.selectedItems.first?.title ?? "") : "options_button".localized
    return title
  }

  // MARK: - Item Options (Dialog order: top to bottom)

  @ViewBuilder
  func itemOptionsDialog() -> some View {
    let items = model.selectedItems
    detailsOption(for: items, forMenu: false)
    moveOption(for: items, forMenu: false)
    shareOption(for: items, forMenu: false)
    jumpToStartOption(for: items, forMenu: false)
    markFinishedOption(for: items, forMenu: false)
    boundBooksOption(for: items, forMenu: false)
    downloadOption(for: items, forMenu: false)
    deleteOption(for: items, forMenu: false)
  }

  /// Menu version with reversed order (Menu displays first item at bottom)
  @ViewBuilder
  func itemOptionsMenu() -> some View {
    let items = model.selectedItems
    deleteOption(for: items, forMenu: true)
    downloadOption(for: items, forMenu: true)
    boundBooksOption(for: items, forMenu: true)
    markFinishedOption(for: items, forMenu: true)
    jumpToStartOption(for: items, forMenu: true)
    shareOption(for: items, forMenu: true)
    moveOption(for: items, forMenu: true)
    detailsOption(for: items, forMenu: true)
  }

  // MARK: - Context Menu (a tile's long press, and right-click on macOS)

  /// For `items`, which a tile's long press hasn't selected: each option selects them before it
  /// acts, since the actions and the alerts they open work on the selection
  @ViewBuilder
  func contextMenuContent(for items: [SimpleLibraryItem]) -> some View {
    detailsOption(for: items, forMenu: false)
    moveOption(for: items, forMenu: false)
    shareOption(for: items, forMenu: false)
    jumpToStartOption(for: items, forMenu: false)
    markFinishedOption(for: items, forMenu: false)
    boundBooksOption(for: items, forMenu: false)
    downloadOption(for: items, forMenu: false)
    Divider()
    deleteOption(for: items, forMenu: false)
  }

  private func select(_ items: [SimpleLibraryItem]) {
    model.selectedSetItems = Set(items.map(\.id))
  }

  // MARK: - Individual Option Builders

  @ViewBuilder
  private func detailsOption(for items: [SimpleLibraryItem], forMenu: Bool) -> some View {
    let item = items.first
    let isSingle = items.count == 1

    Button {
      select(items)
      activeSheet = .itemDetails(item!)
    } label: {
      Label("details_title", systemImage: "square.and.pencil")
    }
    .menuTint(theme.primaryColor.opacity(!isSingle ? 0.3 : 1.0), enabled: forMenu)
    .disabled(!isSingle)
  }

  @ViewBuilder
  private func moveOption(for items: [SimpleLibraryItem], forMenu: Bool) -> some View {
    Button {
      select(items)
      activeAlert = .moveOptions
    } label: {
      Label("move_title", systemImage: "folder")
    }
    .menuTint(theme.primaryColor, enabled: forMenu)
  }

  @ViewBuilder
  private func shareOption(for items: [SimpleLibraryItem], forMenu: Bool) -> some View {
    let item = items.first
    let isSingle = items.count == 1

    if isSingle, let item {
      ShareLink(
        item: item,
        preview: SharePreview(
          item.relativePath,
          image: Image(systemName: item.type == .book ? "waveform" : "folder")
        )
      ) {
        Label("export_button", systemImage: "square.and.arrow.up")
      }
      .menuTint(theme.primaryColor, enabled: forMenu)
    }
  }

  @ViewBuilder
  private func jumpToStartOption(for items: [SimpleLibraryItem], forMenu: Bool) -> some View {
    Button {
      select(items)
      model.handleResetPlaybackPosition()
    } label: {
      Label("jump_start_title", systemImage: "backward.end")
    }
    .menuTint(theme.primaryColor, enabled: forMenu)
  }

  @ViewBuilder
  private func markFinishedOption(for items: [SimpleLibraryItem], forMenu: Bool) -> some View {
    let areAllFinished = items.allSatisfy { $0.isFinished }
    let markTitle =
      areAllFinished
      ? "mark_unfinished_title".localized
      : "mark_finished_title".localized
    let markIcon = areAllFinished ? "circle" : "checkmark.circle"

    Button {
      select(items)
      model.handleMarkAsFinished(flag: !areAllFinished)
    } label: {
      Label(markTitle, systemImage: markIcon)
    }
    .menuTint(theme.primaryColor, enabled: forMenu)
  }

  @ViewBuilder
  private func boundBooksOption(for items: [SimpleLibraryItem], forMenu: Bool) -> some View {
    let item = items.first
    let isSingle = items.count == 1
    let allAreBound = items.allSatisfy { $0.type == .bound }
    let multipleBooks = items.count > 1 && items.allSatisfy { $0.type == .book }
    let singleFolder = isSingle && (item?.type == .folder)
    let canCreateBound = multipleBooks || singleFolder

    if allAreBound {
      Button {
        select(items)
        model.updateFolders(items, type: .folder)
      } label: {
        Label("bound_books_undo_alert_title", systemImage: "rectangle.stack.badge.minus")
      }
      .menuTint(theme.primaryColor, enabled: forMenu)
    } else {
      Button {
        select(items)
        if isSingle {
          model.updateFolders(items, type: .bound)
        } else {
          folderInput.prepareForBound(title: item?.title)
          folderNameRequest = FolderNameRequest(folderInput)
        }
      } label: {
        Label("bound_books_create_button", systemImage: "books.vertical")
      }
      .menuTint(theme.primaryColor.opacity(!canCreateBound ? 0.3 : 1.0), enabled: forMenu)
      .disabled(!canCreateBound)
    }
  }

  @ViewBuilder
  private func downloadOption(for items: [SimpleLibraryItem], forMenu: Bool) -> some View {
    let item = items.first
    let isSingle = items.count == 1

    if let item, syncService.isActive {
      switch syncService.getDownloadState(for: item) {
      case .notDownloaded:
        Button {
          select(items)
          model.startDownload(of: item)
        } label: {
          Label("download_title", systemImage: "arrow.down.circle")
        }
        .menuTint(theme.primaryColor.opacity(!isSingle ? 0.3 : 1.0), enabled: forMenu)
        .disabled(!isSingle)
      case .downloading:
        Button {
          select(items)
          activeAlert = .cancelDownload(item)
        } label: {
          Label("cancel_download_title", systemImage: "xmark.circle")
        }
        .menuTint(theme.primaryColor.opacity(!isSingle ? 0.3 : 1.0), enabled: forMenu)
        .disabled(!isSingle)
      case .downloaded:
        Button {
          select(items)
          Task {
            if await syncService.hasUploadTask(for: item.relativePath) {
              activeAlert = .warningOffload(item)
            } else {
              model.handleOffloading(of: item)
            }
          }
        } label: {
          Label("remove_downloaded_file_title", systemImage: "icloud.slash")
        }
        .menuTint(theme.primaryColor.opacity(!isSingle ? 0.3 : 1.0), enabled: forMenu)
        .disabled(!isSingle)
      }
    }
  }

  @ViewBuilder
  private func deleteOption(for items: [SimpleLibraryItem], forMenu: Bool) -> some View {
    Button(role: .destructive) {
      select(items)
      activeAlert = .delete
    } label: {
      Label("delete_button", systemImage: "trash")
    }
    .menuTint(.red, enabled: forMenu)
  }
}

// MARK: - Custom Rotors
extension ItemListView {
  /// Filter the items before the `ForEach` instead of using an `if` inside it: built with the iOS 27 SDK, an `if`
  /// there makes `Optional<AccessibilityRotorEntry>`, whose rotor conformance only exists on iOS 27, so the list
  /// crashes at launch on earlier versions.
  @AccessibilityRotorContentBuilder
  private func customBookRotor(with scrollView: ScrollViewProxy) -> some AccessibilityRotorContent {
    ForEach(model.filteredResults.filter { $0.type != .folder }, id: \.id) { item in
      AccessibilityRotorEntry(item.title, item.id, in: customRotorNamespace) {
        scrollView.scrollTo(item.id)
      }
    }
  }

  @AccessibilityRotorContentBuilder
  private func customFolderRotor(with scrollView: ScrollViewProxy) -> some AccessibilityRotorContent {
    ForEach(model.filteredResults.filter { $0.type == .folder }, id: \.id) { item in
      AccessibilityRotorEntry(item.title, item.id, in: customRotorNamespace) {
        scrollView.scrollTo(item.id)
      }
    }
  }
}
