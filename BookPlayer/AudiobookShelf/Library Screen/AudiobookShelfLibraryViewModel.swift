//
//  AudiobookShelfLibraryViewModel.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 11/14/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Combine
import Foundation
import SwiftUI

enum AudiobookShelfLayout {
  enum SortBy: String {
    case recent, title

    /// What a list starts with until a sort is picked in it
    static var lastPicked: SortBy {
      get {
        UserDefaults.standard.string(forKey: Constants.UserDefaults.audiobookshelfLibraryLayoutSortBy)
          .flatMap(SortBy.init) ?? .recent
      }
      set {
        UserDefaults.standard.set(newValue.rawValue, forKey: Constants.UserDefaults.audiobookshelfLibraryLayoutSortBy)
      }
    }
  }
}

@MainActor
final class AudiobookShelfLibraryViewModel: IntegrationLibraryViewModelProtocol, BPLogger {
  let onImportConfirmed: ([SimpleExternalResource]) -> Void
  var accountService: AccountService
  
  enum Routes {
    case done
  }

  var navigation: BPNavigation
  let navigationTitle: String
  let source: AudiobookShelfLibraryViewSource

  @AppStorage(Constants.UserDefaults.audiobookshelfLibraryLayout)
  var layout: IntegrationLayout.Options = .grid

  /// This list's own sort: its pages must all come in the same one, whatever is picked in another list
  @Published var sortBy: AudiobookShelfLayout.SortBy {
    didSet {
      AudiobookShelfLayout.SortBy.lastPicked = sortBy
      connectionService.saveSort(sortBy.rawValue, for: source)
      handleSortChanged()
    }
  }

  @Published var searchQuery = ""
  @Published var items: [AudiobookShelfLibraryItem] = []
  @Published var totalItems = Int.max
  @Published var error: Error?
  @Published private(set) var isImporting = false
  @Published var pendingImportBatch: ExternalImportBatch?

  @Published var editMode: EditMode = .inactive
  @Published var selectedItems: Set<AudiobookShelfLibraryItem.ID> = []
  @Published var showingDownloadConfirmation = false
  
  var onTransition: BPTransition<Routes>?

  let connectionService: AudiobookShelfConnectionService
  private let singleFileDownloadService: SingleFileDownloadService

  /// The load under way. Whoever cancels one clears or replaces it here, so a cancelled load leaves this alone
  private var fetchTask: Task<(), any Error>?
  private var nextPage = 0
  private var allItems: [AudiobookShelfLibraryItem] = []

  private static let itemBatchSize = 20
  private static let itemFetchMargin = 3
  private static let searchResultLimit = 500

  private var disposeBag = Set<AnyCancellable>()

  var isSearchable: Bool {
    switch source {
    case .books(_, .none):
      true
    case .books(_, _), .entities(_, _), .collection(_):
      true
    case .libraries:
      false
    }
  }

  var isGridEnabled: Bool {
    switch source {
    case .libraries, .books(_, _), .collection(_), .entities(_, _):
      true
    }
  }

  var showsLayoutPreferences: Bool {
    isGridEnabled
  }

  var showsSortPreferences: Bool {
    switch source {
    case .books(_, let filter):
      // A series always shows in its own order
      filter?.group != .series
    case .libraries, .entities(_, _), .collection(_):
      false
    }
  }

  var allowsEditing: Bool {
    switch source {
    case .books(_, _), .collection(_):
      true
    case .libraries, .entities(_, _):
      false
    }
  }

  private var usesRemoteBookSearch: Bool {
    if case .books(_, .none) = source {
      return true
    }
    return false
  }

  private var usesPagedFetching: Bool {
    if case .books(_, .none) = source, searchQuery.isEmpty {
      return true
    }
    return false
  }

  private var canFetchMoreItems: Bool {
    usesPagedFetching && items.count < totalItems
  }

  init(
    source: AudiobookShelfLibraryViewSource,
    connectionService: AudiobookShelfConnectionService,
    singleFileDownloadService: SingleFileDownloadService,
    accountService: AccountService,
    onImportConfirmed: @escaping ([SimpleExternalResource]) -> Void,
    navigation: BPNavigation,
    navigationTitle: String
  ) {
    self.source = source
    self._sortBy = Published(
      initialValue: connectionService.savedSort(for: source).flatMap(AudiobookShelfLayout.SortBy.init) ?? .lastPicked
    )
    self.connectionService = connectionService
    self.singleFileDownloadService = singleFileDownloadService
    self.accountService = accountService
    self.onImportConfirmed = onImportConfirmed
    self.navigation = navigation
    self.navigationTitle = navigationTitle

    $searchQuery
      .debounce(for: .milliseconds(350), scheduler: RunLoop.main)
      .removeDuplicates()
      .dropFirst()
      .sink { [weak self] _ in
        self?.onSearchQueryChanged()
      }
      .store(in: &disposeBag)
  }

  func fetchInitialItems() {
    guard items.isEmpty, fetchTask == nil else { return }
    // Don't fetch if source has an empty library ID (library not yet resolved)
    guard !source.libraryID.isEmpty else { return }
    fetchSourceItems()
  }

  func fetchMoreItemsIfNeeded(currentItem: AudiobookShelfLibraryItem) {
    guard canFetchMoreItems,
          items.count >= Self.itemFetchMargin,
          let idx = items.firstIndex(where: { $0.id == currentItem.id })
    else { return }
    let thresholdIndex = items.count - Self.itemFetchMargin
    if idx >= thresholdIndex {
      fetchBooksPage()
    }
  }

  func cancelFetchItems() {
    fetchTask?.cancel()
    fetchTask = nil
  }

  func destination(for item: AudiobookShelfLibraryItem) -> AudiobookShelfLibraryLevelData? {
    switch item.kind {
    case .audiobook:
      return .details(data: item)
    case .library:
      return nil
    case .browseCategory:
      return nil
    case .collection:
      return .library(source: .collection(id: item.id), title: item.title)
    case .author, .series, .narrator:
      guard let filter = item.filter else { return nil }
      return .library(source: .books(libraryID: item.libraryId, filter: filter), title: item.title)
    }
  }

  @MainActor
  func handleDoneAction() {
    onTransition?(.done)
  }

  @MainActor
  func onEditToggleSelectTapped() {
    guard allowsEditing else { return }

    withAnimation {
      editMode = editMode.isEditing ? .inactive : .active
    }

    if !editMode.isEditing {
      selectedItems.removeAll()
    }
  }

  @MainActor
  func onSelectTapped(for item: AudiobookShelfLibraryItem) {
    guard item.isDownloadable else { return }

    if let index = selectedItems.firstIndex(of: item.id) {
      selectedItems.remove(at: index)
    } else {
      selectedItems.insert(item.id)
    }
  }

  @MainActor
  func onSelectAllTapped() {
    guard allowsEditing else { return }

    if selectedItems.isEmpty {
      let ids = items.compactMap { item in
        item.isDownloadable ? item.id : nil
      }
      selectedItems = Set(ids)
    } else {
      selectedItems.removeAll()
    }
  }
  
  /// Stream never downloads: without the entitlement it sells the entitlement.
  @MainActor
  func onStreamTapped(useSelectedItems: Bool) {
    guard accountService.hasStreamingEnabled() else {
      goToSubscribe()
      return
    }
    Task { await virtualImportFolderAudiobooks(useSelectedItems: useSelectedItems) }
  }
  
  @MainActor
  func virtualImportFolderAudiobooks(useSelectedItems: Bool) async {
    // Reentrancy guard: a double-tap mid-hydration must not run two imports
    guard !isImporting else { return }
    // Both branches filter on isDownloadable so a selection can never carry something
    // the whole-level branch would have skipped
    let audiobooks = useSelectedItems
      ? selectedItems.compactMap({ id in
        self.items.first(where: { $0.id == id && $0.isDownloadable })
      })
      : self.items.filter { $0.isDownloadable }
    
    guard !audiobooks.isEmpty else { return }
    isImporting = true
    defer { isImporting = false }

    do {
      let resources = try await VirtualImportPipeline.run(
        items: audiobooks,
        id: \.id,
        hydrate: { ids in
          // batch/get returns EXPANDED items (list endpoints are minified without
          // audioFiles); one round-trip for the whole selection
          let hydrated = try await self.connectionService.fetchItems(ids: ids)
          return hydrated.reduce(into: [:]) {
            $0[$1.id] = HydratedItem(
              fileExtension: $1.fileExtension,
              duration: $1.duration,
              chapters: $1.chapters,
              files: $1.streamFiles
            )
          }
        },
        buildResource: { item, hydrated in
          item.asVirtualImportResource(
            fileExtension: hydrated.fileExtension,
            duration: hydrated.duration,
            chapters: hydrated.chapters,
            files: hydrated.files,
            connectionService: self.connectionService,
            artworkSize: CGSize(width: 300, height: 300)
          )
        }
      )
      guard !resources.isEmpty else {
        self.error = BookPlayerError.runtimeError("import_no_audio_files_alert".localized)
        return
      }
      if resources.count < audiobooks.count {
        Self.logger.warning("Virtual import skipped \(audiobooks.count - resources.count) item(s) with no audio-file metadata or no server-measured length")
      }
      // Stage as a VALUE for this screen's own confirmation sheet — the browser
      // stays open beneath it; dismissal happens on confirm
      pendingImportBatch = ExternalImportBatch(resources: resources)
    } catch {
      self.error = error
    }
  }
  
  @MainActor
  func onDownloadFolderTapped() {
    showingDownloadConfirmation = true
  }
  
  @MainActor
  func confirmDownloadFolder() {
   var requests = [URLRequest]()
    // Same filter as virtualImportFolderAudiobooks: folder/collection rows at this
    // level would each throw in createItemDownloadRequest (last error wins) while
    // the rest of the loop proceeds — a confusing partial download
    for item in self.items where item.isDownloadable {
      do {
        let request = try connectionService.createItemDownloadRequest(item)
        requests.append(request)
      } catch {
        self.error = error
      }
    }

    guard !requests.isEmpty else { return }
    singleFileDownloadService.handleDownload(requests, prepare: connectionService.makeDownloadAuthorizer())
    navigation.dismiss?()
  }

  @MainActor
  func onDownloadTapped() {
    let items = selectedItems.compactMap { id in
      self.items.first(where: { $0.id == id && $0.isDownloadable })
    }

    var requests = [URLRequest]()
    for item in items {
      do {
        let request = try connectionService.createItemDownloadRequest(item)
        requests.append(request)
      } catch {
        self.error = error
      }
    }

    guard !requests.isEmpty else { return }
    singleFileDownloadService.handleDownload(requests, prepare: connectionService.makeDownloadAuthorizer())
    navigation.dismiss?()
  }
  
  @MainActor
  func goToSubscribe() {
    navigation.showingSubscribe = true
  }

  @MainActor
  func confirmExternalImport(_ resources: [SimpleExternalResource]) {
    // Bulk imports land you in the library (today's destination): send the batch on
    // the import bus, then close the browser
    onImportConfirmed(resources)
    navigation.dismiss?()
  }

  private func handleSortChanged() {
    // With no items yet, a page on its way was asked for in the old sort
    guard !items.isEmpty || fetchTask != nil else { return }

    switch source {
    case .books(let libraryID, .none):
      resetForFreshFetch()
      fetchBookItems(libraryID: libraryID, filter: nil)
    default:
      applyLocalSearchAndSort()
    }
  }

  private func fetchSourceItems() {
    switch source {
    case .libraries:
      fetchLibraries()
    case .books(let libraryID, let filter):
      fetchBookItems(libraryID: libraryID, filter: filter)
    case .entities(let libraryID, let category):
      fetchEntityItems(libraryID: libraryID, category: category)
    case .collection(let id):
      fetchCollectionItems(collectionID: id)
    }
  }

  private func fetchLibraries() {
    fetchTask?.cancel()
    fetchTask = Task { @MainActor in
      defer { if !Task.isCancelled { self.fetchTask = nil } }

      do {
        let libraries = try await connectionService.fetchLibraries()
        let libraryItems = libraries
          .filter { $0.mediaType == "book" }
          .map(AudiobookShelfLibraryItem.init(library:))
        loadLocalItems(libraryItems)
      } catch where error.isCancellation {
        // ignore
      } catch {
        self.error = error
      }
    }
  }

  private func fetchEntityItems(libraryID: String, category: AudiobookShelfBrowseCategory) {
    fetchTask?.cancel()
    fetchTask = Task { @MainActor in
      defer { if !Task.isCancelled { self.fetchTask = nil } }

      do {
        switch category {
        case .books:
          loadLocalItems([])
        case .authors:
          let filterData = try await connectionService.fetchFilterData(in: libraryID)
          loadLocalItems(filterData.authors.map { AudiobookShelfLibraryItem(author: $0, libraryId: libraryID) })
        case .series:
          let filterData = try await connectionService.fetchFilterData(in: libraryID)
          loadLocalItems(filterData.series.map { AudiobookShelfLibraryItem(series: $0, libraryId: libraryID) })
        case .narrators:
          let filterData = try await connectionService.fetchFilterData(in: libraryID)
          loadLocalItems(filterData.narrators.map { AudiobookShelfLibraryItem(narrator: $0, libraryId: libraryID) })
        case .collections:
          let collections = try await connectionService.fetchCollections(in: libraryID)
          loadLocalItems(collections.map(AudiobookShelfLibraryItem.init(collection:)))
        }
      } catch where error.isCancellation {
        // ignore
      } catch {
        self.error = error
      }
    }
  }

  private func fetchCollectionItems(collectionID: String) {
    fetchTask?.cancel()
    fetchTask = Task { @MainActor in
      defer { if !Task.isCancelled { self.fetchTask = nil } }

      do {
        let collection = try await connectionService.fetchCollection(id: collectionID)
        let books = collection.books.compactMap(AudiobookShelfLibraryItem.init(apiItem:))
        loadLocalItems(books)
      } catch where error.isCancellation {
        // ignore
      } catch {
        self.error = error
      }
    }
  }

  private func fetchBookItems(libraryID: String, filter: AudiobookShelfItemFilter?) {
    resetSelectionState()

    if filter == nil, usesRemoteBookSearch, searchQuery.isEmpty {
      fetchBooksPage()
    } else if filter == nil, usesRemoteBookSearch {
      searchLibraryItems(libraryID: libraryID, query: searchQuery)
    } else {
      fetchAllFilteredBooks(libraryID: libraryID, filter: filter)
    }
  }

  private func fetchBooksPage() {
    guard case .books(let libraryID, let filter) = source else { return }
    guard filter == nil, fetchTask == nil, canFetchMoreItems else { return }

    fetchTask = Task { @MainActor in
      defer { if !Task.isCancelled { self.fetchTask = nil } }

      do {
        let (items, totalItems) = try await connectionService.fetchItems(
          in: libraryID,
          limit: Self.itemBatchSize,
          page: nextPage,
          sortBy: sortParameter,
          desc: sortDescending,
          filter: nil
        )

        self.nextPage += 1
        self.totalItems = totalItems
        self.items.append(contentsOf: items)
      } catch where error.isCancellation {
        // ignore
      } catch {
        self.error = error
      }
    }
  }

  private func fetchAllFilteredBooks(libraryID: String, filter: AudiobookShelfItemFilter?) {
    fetchTask?.cancel()
    fetchTask = Task { @MainActor in
      defer { if !Task.isCancelled { self.fetchTask = nil } }

      do {
        let items: [AudiobookShelfLibraryItem]
        if let filter, filter.group == .authors {
          // The items+filter endpoint joins through `bookAuthors`, which can
          // hold stale rows after ABS dedups authors on import. The dedicated
          // author endpoint hydrates books from the author record directly
          // and is what the official web client uses on the author-detail page.
          items = try await connectionService.fetchAuthorItems(authorID: filter.value)
        } else {
          let (fetched, _) = try await connectionService.fetchItems(
            in: libraryID,
            limit: 0,
            page: 0,
            sortBy: sortParameter,
            desc: sortDescending,
            filter: filter
          )
          items = fetched
        }

        loadLocalItems(items)
      } catch where error.isCancellation {
        // ignore
      } catch {
        self.error = error
      }
    }
  }

  private func searchLibraryItems(libraryID: String, query: String) {
    fetchTask?.cancel()
    fetchTask = Task { @MainActor in
      defer { if !Task.isCancelled { self.fetchTask = nil } }

      do {
        let items = try await connectionService.searchItems(
          in: libraryID,
          query: query,
          limit: Self.searchResultLimit
        )

        self.totalItems = items.count
        self.items = sortItems(items)
      } catch where error.isCancellation {
        // ignore
      } catch {
        self.error = error
      }
    }
  }

  private func onSearchQueryChanged() {
    switch source {
    case .books(let libraryID, .none):
      resetForFreshFetch()

      if searchQuery.isEmpty {
        fetchBookItems(libraryID: libraryID, filter: nil)
      } else {
        searchLibraryItems(libraryID: libraryID, query: searchQuery)
      }
    default:
      applyLocalSearchAndSort()
    }
  }

  private func loadLocalItems(_ items: [AudiobookShelfLibraryItem]) {
    allItems = items
    applyLocalSearchAndSort()
  }

  private func applyLocalSearchAndSort() {
    let normalizedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let filteredItems = normalizedQuery.isEmpty
      ? allItems
      : allItems.filter { item in
        item.title.localizedCaseInsensitiveContains(normalizedQuery)
          || item.subtitle?.localizedCaseInsensitiveContains(normalizedQuery) == true
          || item.authorName?.localizedCaseInsensitiveContains(normalizedQuery) == true
          || item.narratorName?.localizedCaseInsensitiveContains(normalizedQuery) == true
      }

    let sortedItems = sortItems(filteredItems)
    totalItems = sortedItems.count
    items = sortedItems
  }

  private func sortItems(_ items: [AudiobookShelfLibraryItem]) -> [AudiobookShelfLibraryItem] {
    // The user orders a collection by hand on the server, which returns the books in that order.
    // The saved sort belongs to the library's own lists, so it never applies here
    if case .collection(_) = source {
      return items
    }

    if let seriesID = activeSeriesID {
      return items.sorted { lhs, rhs in
        compareSeriesItems(lhs, rhs, seriesID: seriesID)
      }
    }

    switch sortBy {
    case .recent:
      return items.sorted { lhs, rhs in
        let lhsDate = lhs.updatedAt ?? lhs.addedAt ?? 0
        let rhsDate = rhs.updatedAt ?? rhs.addedAt ?? 0
        if lhsDate == rhsDate {
          return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
        return lhsDate > rhsDate
      }
    case .title:
      return items.sorted {
        $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
      }
    }
  }

  private var activeSeriesID: String? {
    guard case .books(_, let filter?) = source,
          filter.group == .series
    else {
      return nil
    }

    return filter.value
  }

  private func compareSeriesItems(
    _ lhs: AudiobookShelfLibraryItem,
    _ rhs: AudiobookShelfLibraryItem,
    seriesID: String
  ) -> Bool {
    let lhsSortValue = seriesSortValue(lhs.seriesSequence(for: seriesID))
    let rhsSortValue = seriesSortValue(rhs.seriesSequence(for: seriesID))

    switch (lhsSortValue, rhsSortValue) {
    case let (.some(lhsValue), .some(rhsValue)):
      if lhsValue != rhsValue {
        return lhsValue < rhsValue
      }
    case (.some, .none):
      return true
    case (.none, .some):
      return false
    case (.none, .none):
      break
    }

    let lhsSequence = lhs.seriesSequence(for: seriesID) ?? lhs.title
    let rhsSequence = rhs.seriesSequence(for: seriesID) ?? rhs.title
    let fallbackComparison = lhsSequence.localizedStandardCompare(rhsSequence)
    if fallbackComparison != .orderedSame {
      return fallbackComparison == .orderedAscending
    }

    return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
  }

  private func seriesSortValue(_ sequence: String?) -> Decimal? {
    guard let trimmedSequence = sequence?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmedSequence.isEmpty
    else {
      return nil
    }

    if let decimal = Decimal(string: trimmedSequence) {
      return decimal
    }

    if let wordValue = seriesWordSortValue(trimmedSequence) {
      return wordValue
    }

    let pattern = #"[-+]?\d+(?:\.\d+)?"#
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(
            in: trimmedSequence,
            range: NSRange(trimmedSequence.startIndex..., in: trimmedSequence)
          ),
          let range = Range(match.range, in: trimmedSequence)
    else {
      return nil
    }

    return Decimal(string: String(trimmedSequence[range]))
  }

  private static let seriesWordValues: [String: Decimal] = [
    "minus": -1,
    "negative": -1,
    "zero": 0,
    "one": 1,
    "first": 1,
    "two": 2,
    "second": 2,
    "three": 3,
    "third": 3,
    "four": 4,
    "fourth": 4,
    "five": 5,
    "fifth": 5,
    "six": 6,
    "sixth": 6,
    "seven": 7,
    "seventh": 7,
    "eight": 8,
    "eighth": 8,
    "nine": 9,
    "ninth": 9,
    "ten": 10,
    "tenth": 10,
    "eleven": 11,
    "eleventh": 11,
    "twelve": 12,
    "twelfth": 12,
    "thirteen": 13,
    "thirteenth": 13,
    "fourteen": 14,
    "fourteenth": 14,
    "fifteen": 15,
    "fifteenth": 15,
    "sixteen": 16,
    "sixteenth": 16,
    "seventeen": 17,
    "seventeenth": 17,
    "eighteen": 18,
    "eighteenth": 18,
    "nineteen": 19,
    "nineteenth": 19,
    "twenty": 20,
    "twentieth": 20,
    "half": Decimal(string: "0.5")!
  ]

  private func seriesWordSortValue(_ sequence: String) -> Decimal? {
    let normalized = sequence
      .lowercased()
      .replacingOccurrences(of: "-", with: " ")
      .replacingOccurrences(of: "_", with: " ")

    let tokens = normalized
      .components(separatedBy: CharacterSet.alphanumerics.inverted)
      .filter { !$0.isEmpty }

    for (index, token) in tokens.enumerated() {
      guard var value = Self.seriesWordValues[token] else { continue }

      if index > 0 {
        let previous = tokens[index - 1]
        if previous == "minus" || previous == "negative" {
          value *= -1
        }
      }

      return value
    }

    return nil
  }

  private func resetSelectionState() {
    editMode = .inactive
    selectedItems.removeAll()
  }

  private func resetForFreshFetch() {
    fetchTask?.cancel()
    fetchTask = nil
    resetSelectionState()
    items = []
    totalItems = Int.max
    nextPage = 0
  }

  private var sortParameter: String {
    switch sortBy {
    case .recent:
      "addedAt"
    case .title:
      "media.metadata.title"
    }
  }

  private var sortDescending: Bool? {
    switch sortBy {
    case .recent:
      true
    case .title:
      nil
    }
  }
}

extension AudiobookShelfConnectionService {
  /// What puts the active connection's current token on each queued download, as it starts. Nil without a
  /// connection
  func makeDownloadAuthorizer() -> SingleFileDownloadService.PrepareRequest? {
    guard let connection else { return nil }

    return { [self] request, afterRejection in
      try await authorizingDownload(request, afterRejection: afterRejection, for: connection)
    }
  }
}
