//
//  AudiobookShelfAudiobookDetailsViewModel.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 11/14/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Combine
import Foundation

class AudiobookShelfAudiobookDetailsViewModel: IntegrationDetailsViewModelProtocol {
  let item: AudiobookShelfLibraryItem
  let connectionService: AudiobookShelfConnectionService
  let accountService: AccountService
  let onImportConfirmed: ([SimpleExternalResource]) -> Void
  let navigation: BPNavigation
  @Published var details: AudiobookShelfAudiobookDetailsData?
  @Published var error: Error?
  @Published private(set) var isImporting = false
  @Published var pendingImportBatch: ExternalImportBatch?
  private var disposeBag = Set<AnyCancellable>()

  var allowStream: Bool { accountService.hasStreamingEnabled() }

  @MainActor
  func confirmExternalImport(_ resources: [SimpleExternalResource]) {
    // Like the list's Stream: send the batch on the import bus, then close the browser, which
    // is what lets the library show where to put it (and shows the import happened)
    onImportConfirmed(resources)
    navigation.dismiss?()
  }

  @MainActor
  func goToSubscribe() {
    navigation.showingSubscribe = true
  }
  private var singleFileDownloadService: SingleFileDownloadService

  private var fetchTask: Task<(), any Error>?

  init(
    item: AudiobookShelfLibraryItem,
    connectionService: AudiobookShelfConnectionService,
    singleFileDownloadService: SingleFileDownloadService,
    accountService: AccountService,
    onImportConfirmed: @escaping ([SimpleExternalResource]) -> Void,
    navigation: BPNavigation
  ) {
    self.item = item
    self.connectionService = connectionService
    self.singleFileDownloadService = singleFileDownloadService
    self.accountService = accountService
    self.onImportConfirmed = onImportConfirmed
    self.navigation = navigation

    // Entitlements can change while this screen is on the stack (the Stream CTA
    // pushes the subscribe flow) — re-render on account updates so the CTAs flip
    NotificationCenter.default.publisher(for: .accountUpdate)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &disposeBag)
  }

  @MainActor
  func fetchData() {
    guard fetchTask == nil else {
      return
    }

    fetchTask = Task {
      defer { fetchTask = nil }

      do {
        let details = try await connectionService.fetchItemDetails(for: item.id)

        await MainActor.run {
          self.details = details
        }
      } catch is CancellationError {
        // ignore
      } catch {
        Task { @MainActor in
          self.error = error
        }
      }
    }
  }

  @MainActor
  func cancelFetchData() {
    fetchTask?.cancel()
    fetchTask = nil
  }

  @MainActor
  func beginDownloadAudiobook(_ item: AudiobookShelfLibraryItem) throws {
    let request = try connectionService.createItemDownloadRequest(item)
    singleFileDownloadService.handleDownload(
      [SingleFileDownload(name: item.title, request: request)],
      prepare: connectionService.makeDownloadAuthorizer()
    )
  }
  
  @MainActor
  func handleImportAudiobook(_ item: AudiobookShelfLibraryItem) async throws {
    if accountService.hasStreamingEnabled() {
      await virtualImportAudiobook(item)
    } else {
      try beginDownloadAudiobook(item)
    }
  }
  
  @MainActor
  func virtualImportAudiobook(_ item: AudiobookShelfLibraryItem) async {
    // Reentrancy guard: a double-tap mid-hydration must not run two imports
    guard !isImporting else { return }
    isImporting = true
    defer { isImporting = false }

    do {
      let resources = try await VirtualImportPipeline.run(
        items: [item],
        id: \.id,
        hydrate: { ids in
          // Same contract as the bulk paths: list navigation hands us a MINIFIED
          // item, so hydrate it for the real file extension — never guessed — and
          // for the length, which an import is refused without
          let hydrated = try await self.connectionService.fetchItems(ids: ids)
          var hydratedByID: [String: HydratedItem] = [:]
          hydratedByID[item.id] = HydratedItem(
            fileExtension: hydrated.first?.fileExtension ?? item.fileExtension,
            duration: hydrated.first?.duration ?? item.duration,
            chapters: hydrated.first?.chapters ?? [],
            files: hydrated.first?.streamFiles ?? []
          )
          return hydratedByID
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
      // Stage as a VALUE for this screen's own confirmation sheet
      pendingImportBatch = ExternalImportBatch(resources: resources)
    } catch {
      self.error = error
    }
  }
}
