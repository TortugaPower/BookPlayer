//
//  JellyfinRootView.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 7/6/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import SwiftUI
import BookPlayerKit

struct JellyfinRootView: View {
  let connectionService: JellyfinConnectionService

  @StateObject private var connectionViewModel: JellyfinConnectionViewModel

  @State private var resolvedLibrary: JellyfinLibraryItem?
  @State private var availableLibraries: [JellyfinLibraryItem]?
  @State private var loadError: Error?

  private var savedLibraryId: String? {
    connectionService.connection?.selectedLibraryId
  }

  @EnvironmentObject private var singleFileDownloadService: SingleFileDownloadService
  @EnvironmentObject private var externalImportEvents: ExternalImportEvents
  @EnvironmentObject private var theme: ThemeViewModel

  @Environment(\.dismiss) var dismiss
  @Environment(\.closeMediaServers) private var closeMediaServers

  @Environment(\.accountService) private var accountService
  
  init(connectionService: JellyfinConnectionService) {
    self.connectionService = connectionService
    self._connectionViewModel = .init(
      wrappedValue: .init(connectionService: connectionService)
    )
  }

  @State private var showLibraryPicker = false
  @State private var showConnectionForm = false
  /// Set by Sign In after an expired session: the form opens on the saved address and goes on to the password
  @State private var connectsOnOpen = false
  @State private var isLoadingLibraries = false

  private var isReady: Bool {
    resolvedLibrary != nil
  }

  private var switchLibraryAction: (() -> Void)? {
    guard let libraries = availableLibraries, libraries.count > 1 else { return nil }
    return { showLibraryPicker = true }
  }

  var body: some View {
    TabView {
      Tab("books_title", systemImage: "books.vertical.fill") {
        tabRootView
      }
      Tab("Authors", systemImage: "person.2.fill") {
        JellyfinEntityTabRoot<JellyfinPersonsListViewModel>(
          connectionService: connectionService,
          singleFileDownloadService: singleFileDownloadService,
          accountService: accountService,
          onImportConfirmed: { externalImportEvents.send($0) },
          onDismiss: { closeMediaServers() },
          onSwitchLibrary: switchLibraryAction,
          makeViewModel: { nav in
            JellyfinPersonsListViewModel(
              role: .author,
              parentID: resolvedLibrary?.id,
              connectionService: connectionService,
              singleFileDownloadService: singleFileDownloadService,
              accountService: accountService,
              navigation: nav,
              navigationTitle: "authors_title".localized
            )
          }
        )
        .id(resolvedLibrary?.id)
        .toolbarBackground(.visible, for: .tabBar)
        .toolbarBackground(theme.secondarySystemBackgroundColor, for: .tabBar)
      }
    }
    .toolbarColorScheme(theme.useDarkVariant ? .dark : .light, for: .tabBar)
    .tint(theme.linkColor)
    .disabled(!isReady)
    .loadingOverlay(isLoadingLibraries)
    .alert(
      "error_title".localized,
      isPresented: .init(get: { loadError != nil }, set: { if !$0 { loadError = nil } }),
      actions: {
        // Library/identity loads can fail for many reasons (transient network, token
        // expired, server moved, custom-header proxy issue). Offer Retry where it
        // could help, and Connection Details as the manual recovery path (shows the
        // saved-server list with sign-out, matching prod behavior).
        if (loadError as? IntegrationError)?.isSessionExpired == true {
          // Session expired: Retry would just hit the same 401, so omit it.
          // Titled "Sign In", not "Connection Details": this routes to `prepareReauth()`, which opens
          // the sign-in flow at the server-URL step, not the read-only details screen. The old title
          // described the old destination — and for VoiceOver the label *is* the whole announcement,
          // so the mismatch would leave the user in an unexpected text field.
          Button("integration_sign_in_button".localized) {
            loadError = nil
            // `prepareReauth()` rather than `signInFlow = nil`: the details screen is read-only and
            // its only button is Log out, so landing there left no way to sign back in. Connect also
            // has to run again here to rebuild the transient Jellyfin client.
            connectionViewModel.prepareReauth()
            connectsOnOpen = true
            showConnectionForm = true
          }
          Button("cancel_button".localized, role: .cancel) {
            loadError = nil
            dismiss()
          }
        } else {
          Button("integration_retry_button".localized) {
            loadError = nil
            Task { await loadLibraries() }
          }
          Button("integration_connection_details_title".localized) {
            loadError = nil
            connectionViewModel.signInFlow = nil
            connectsOnOpen = false
            showConnectionForm = true
          }
          Button("cancel_button".localized, role: .cancel) {
            loadError = nil
            dismiss()
          }
        }
      },
      message: { Text(loadError?.localizedDescription ?? "") }
    )
    .sheet(isPresented: $showConnectionForm) {
      // The flow owns its NavigationStack and its own cancel affordances (Cancel for Add Server,
      // an X otherwise) — no outer wrapping.
      IntegrationConnectionFlowView(
        viewModel: connectionViewModel,
        kind: .jellyfin,
        integrationName: "Jellyfin",
        connectsOnAppear: connectsOnOpen
      )
        .environmentObject(theme)
    }
    .sheet(isPresented: $showLibraryPicker) {
      libraryPickerSheet
    }
    .environmentObject(theme)
    .onChange(of: availableLibraries) { _, libraries in
      handleAvailableLibrariesChange(libraries)
    }
    .onChange(of: connectionService.connection?.id) { _, newValue in
      // The active connection was deleted out from under this library — signing out from the
      // details screen inside it, or from Media Servers. A library for a connection that no longer
      // exists has nothing left to show; follow the deletion out instead of stranding a dead screen.
      if newValue == nil { dismiss() }
    }
    .onChange(of: connectionViewModel.signInCompletedAt) { _, newValue in
      guard newValue != nil else { return }
      showConnectionForm = false
      resolvedLibrary = nil
      Task { await loadLibraries() }
    }
    .task {
      if connectionService.connections.isEmpty {
        connectsOnOpen = false
        showConnectionForm = true
      } else if resolvedLibrary == nil {
        await loadLibraries()
      }
    }
  }
  
  private func handleAvailableLibrariesChange(_ libraries: [JellyfinLibraryItem]?) {
    if let libraries, libraries.count > 1, resolvedLibrary == nil {
      showLibraryPicker = true
    }
  }
  
  private var tabRootView: some View {
    JellyfinTabRoot(
      library: resolvedLibrary,
      connectionService: connectionService,
      singleFileDownloadService: singleFileDownloadService,
      onImportConfirmed: { externalImportEvents.send($0) },
      accountService: accountService,
      onDismiss: { closeMediaServers() },
      onSwitchLibrary: switchLibraryAction,
      dismissAll: dismiss
    )
    .id(resolvedLibrary?.id)
    .toolbarBackground(.visible, for: .tabBar)
    .toolbarBackground(theme.secondarySystemBackgroundColor, for: .tabBar)
  }

  // MARK: - Library Picker

  private func selectLibrary(_ library: JellyfinLibraryItem) {
    resolvedLibrary = library
    connectionService.saveSelectedLibrary(id: library.id)
    showLibraryPicker = false
  }

  private var libraryPickerSheet: some View {
    NavigationStack {
      List(availableLibraries ?? []) { library in
        Button {
          selectLibrary(library)
        } label: {
          HStack {
            JellyfinLibraryItemImageView(item: library)
              .frame(width: 50, height: 50)
            Text(library.name)
              .foregroundStyle(theme.primaryColor)
            Spacer()
            if library.id == resolvedLibrary?.id {
              Image(systemName: "checkmark")
                .foregroundStyle(theme.linkColor)
            }
          }
        }
        // The card fill every ThemedSection row gets; a bare List row renders the system fill,
        // which is the one unthemed surface on this screen.
        .listRowBackground(theme.tertiarySystemBackgroundColor)
      }
      .applyListStyle(with: theme, background: theme.systemBackgroundColor)
      // Until a library is chosen there is nothing behind this sheet to land on — swiping it away
      // would strand the user on an empty integration library. Cancel remains the way out, and it
      // correctly backs out of the whole server. Once a library exists (reopening the picker to
      // switch), swipe-to-dismiss behaves normally.
      .interactiveDismissDisabled(resolvedLibrary == nil)
      .navigationTitle("library_title".localized)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("cancel_button".localized) {
            // No library chosen yet — there's nothing to browse, so back out
            // to the server picker rather than leave the user on a disabled view.
            if resolvedLibrary == nil {
              showLibraryPicker = false
              dismiss()
            } else {
              showLibraryPicker = false
            }
          }
        }
      }
    }
    .environmentObject(theme)
    .interactiveDismissDisabled(resolvedLibrary == nil)
  }

  private func loadLibraries() async {
    isLoadingLibraries = true
    defer { isLoadingLibraries = false }
    do {
      let libraries = try await connectionService.fetchTopLevelItems()
      if libraries.count == 1, let library = libraries.first {
        selectLibrary(library)
      } else if let savedId = savedLibraryId,
                let saved = libraries.first(where: { $0.id == savedId }) {
        selectLibrary(saved)
        availableLibraries = libraries
      } else {
        availableLibraries = libraries
      }
    } catch is CancellationError {
      // ignore
    } catch {
      loadError = error
    }
  }
}

// MARK: - Books Tab (folder-based, same as original)

struct JellyfinTabRoot: View {
  let connectionService: JellyfinConnectionService
  let singleFileDownloadService: SingleFileDownloadService
  let onImportConfirmed: ([SimpleExternalResource]) -> Void
  let accountService: AccountService
  let onDismiss: () -> Void
  var onSwitchLibrary: (() -> Void)?
  var dismissAll: DismissAction?
  
  @StateObject private var navigation = BPNavigation()
  @StateObject var viewModel: JellyfinLibraryViewModel
  @State private var isEditing = false
  @State private var showConnectionDetails = false
  
  @EnvironmentObject private var theme: ThemeViewModel
  
  init(
    library: JellyfinLibraryItem?,
    connectionService: JellyfinConnectionService,
    singleFileDownloadService: SingleFileDownloadService,
    onImportConfirmed: @escaping ([SimpleExternalResource]) -> Void,
    accountService: AccountService,
    onDismiss: @escaping () -> Void,
    onSwitchLibrary: (() -> Void)? = nil,
    dismissAll: DismissAction? = nil
  ) {
    self.connectionService = connectionService
    self.singleFileDownloadService = singleFileDownloadService
    self.onImportConfirmed = onImportConfirmed
    self.accountService = accountService
    self.onDismiss = onDismiss
    self.onSwitchLibrary = onSwitchLibrary
    self.dismissAll = dismissAll
    
    let navigation = BPNavigation()
    self._navigation = .init(wrappedValue: navigation)
    self._viewModel = .init(
      wrappedValue: JellyfinLibraryViewModel(
        folderID: library?.id,
        connectionService: connectionService,
        singleFileDownloadService: singleFileDownloadService,
        onImportConfirmed: onImportConfirmed,
        accountService: accountService,
        navigation: navigation,
        navigationTitle: library?.name ?? ""
      )
    )
  }
  
  public var body: some View {
    NavigationStack(path: $navigation.path) {
      JellyfinLibraryView(viewModel: viewModel)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: JellyfinLibraryLevelData.self) { destination in
          destinationView(for: destination)
        }
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            cogMenu
          }
          if let onSwitchLibrary {
            ToolbarItem(placement: .topBarTrailing) {
              Button {
                onSwitchLibrary()
              } label: {
                Image(systemName: "building.columns")
                  .foregroundStyle(theme.linkColor)
              }
              .accessibilityLabel("Switch Library")
            }
          }
        }
    }
    .environment(\.tabEditing, $isEditing)
    .toolbar((isEditing || !navigation.path.isEmpty) ? .hidden : .visible, for: .tabBar)
    .tint(theme.linkColor)
    .sheet(isPresented: $showConnectionDetails) {
      connectionDetailsSheet
    }
    .sheet(isPresented: $navigation.showingSubscribe) {
      NavigationStack {
        MediaServersLoginView()
      }
      .tint(theme.linkColor)
      .environmentObject(theme)
    }
    .task {
      navigation.dismiss = onDismiss
    }
  }
    
  @ViewBuilder
  func destinationView(for destination: JellyfinLibraryLevelData) -> some View {
    switch destination {
    case .topLevel(let libraryName):
      JellyfinLibraryView(
        viewModel: JellyfinLibraryViewModel(
          folderID: nil,
          connectionService: connectionService,
          singleFileDownloadService: singleFileDownloadService,
          onImportConfirmed: onImportConfirmed,
          accountService: accountService,
          navigation: navigation,
          navigationTitle: libraryName
        )
      )
    case .folder(let item):
      JellyfinLibraryView(
        viewModel: JellyfinLibraryViewModel(
          folderID: item.id,
          connectionService: connectionService,
          singleFileDownloadService: singleFileDownloadService,
          onImportConfirmed: onImportConfirmed,
          accountService: accountService,
          navigation: navigation,
          navigationTitle: item.name
        )
      )
    case .authorBooks(let authorID, let authorName, let parentID):
      JellyfinLibraryView(
        viewModel: JellyfinPersonBooksViewModel(
          role: .author,
          personID: authorID,
          parentID: parentID,
          connectionService: connectionService,
          singleFileDownloadService: singleFileDownloadService,
          onImportConfirmed: onImportConfirmed,
          accountService: accountService,
          navigation: navigation,
          navigationTitle: authorName
        )
      )
    case .narratorBooks(let personID, let personName, let parentID):
      JellyfinLibraryView(
        viewModel: JellyfinPersonBooksViewModel(
          role: .narrator,
          personID: personID,
          parentID: parentID,
          connectionService: connectionService,
          singleFileDownloadService: singleFileDownloadService,
          onImportConfirmed: onImportConfirmed,
          accountService: accountService,
          navigation: navigation,
          navigationTitle: personName
        )
      )
    case .details(let item):
      JellyfinAudiobookDetailsView(
        initModel: {
          JellyfinAudiobookDetailsViewModel(
            item: item,
            connectionService: connectionService,
            singleFileDownloadService: singleFileDownloadService,
            accountService: accountService,
            onImportConfirmed: onImportConfirmed,
            navigation: navigation,
            navigationTitle: item.name
          )
        }
      ) {
        onDismiss()
      }
    }
  }
  
  var cogMenu: some View {
    Menu {
      Button {
        showConnectionDetails = true
      } label: {
        Label("integration_connection_details_title".localized, systemImage: "server.rack")
      }
      Button {
        onDismiss()
      } label: {
        Label("voiceover_close_button", systemImage: "xmark")
      }
    } label: {
      Image(systemName: "gearshape")
        .foregroundStyle(theme.linkColor)
    }
    .accessibilityLabel("settings_title")
  }
  
  var connectionDetailsSheet: some View {
    NavigationStack {
      IntegrationSettingsView(integrationName: "Jellyfin") {
        JellyfinConnectionViewModel(
          connectionService: connectionService,
          mode: .viewDetails
        )
      }
      .toolbar {
        if connectionService.connection == nil {
          ToolbarItemGroup(placement: .cancellationAction) {
            Button {
              onDismiss()
            } label: {
              Image(systemName: "xmark")
                .foregroundStyle(theme.linkColor)
            }
          }
        } else {
          ToolbarItemGroup(placement: .confirmationAction) {
            Button("done_title".localized) {
              showConnectionDetails = false
            }
          }
        }
      }
    }
    .tint(theme.linkColor)
    .environmentObject(theme)
  }
}
  
// MARK: - Entity Tab Root (Authors / Narrators)
// Reuses JellyfinTabRoot structure but with a list-specific ViewModel
struct JellyfinEntityTabRoot<ViewModel: IntegrationLibraryViewModelProtocol>: View
where ViewModel.Item == JellyfinLibraryItem {
  let connectionService: JellyfinConnectionService
  let singleFileDownloadService: SingleFileDownloadService
  let accountService: AccountService
  let onImportConfirmed: ([SimpleExternalResource]) -> Void
  let onDismiss: () -> Void
  var onSwitchLibrary: (() -> Void)?
  var dismissAll: DismissAction?
  
  @StateObject private var navigation = BPNavigation()
  @StateObject var viewModel: ViewModel
  @State private var isEditing = false
  @State private var showConnectionDetails = false
  
  @EnvironmentObject private var theme: ThemeViewModel
  
  init(
    connectionService: JellyfinConnectionService,
    singleFileDownloadService: SingleFileDownloadService,
    accountService: AccountService,
    onImportConfirmed: @escaping ([SimpleExternalResource]) -> Void,
    onDismiss: @escaping () -> Void,
    onSwitchLibrary: (() -> Void)? = nil,
    dismissAll: DismissAction? = nil,
    makeViewModel: (BPNavigation) -> ViewModel
  ) {
    self.connectionService = connectionService
    self.singleFileDownloadService = singleFileDownloadService
    self.accountService = accountService
    self.onImportConfirmed = onImportConfirmed
    self.onDismiss = onDismiss
    self.onSwitchLibrary = onSwitchLibrary
    self.dismissAll = dismissAll
    
    let navigation = BPNavigation()
    let vm = makeViewModel(navigation)
    self._navigation = .init(wrappedValue: navigation)
    self._viewModel = .init(wrappedValue: vm)
  }
  
  var body: some View {
    NavigationStack(path: $navigation.path) {
      JellyfinLibraryView(viewModel: viewModel)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: JellyfinLibraryLevelData.self) { destination in
          JellyfinTabRoot.sharedDestinationView(
            for: destination,
            connectionService: connectionService,
            singleFileDownloadService: singleFileDownloadService,
            onImportConfirmed: onImportConfirmed,
            accountService: accountService,
            navigation: navigation,
            onDismiss: onDismiss
          )
        }
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            JellyfinTabRoot.cogMenuView(
              theme: theme,
              connectionService: connectionService,
              showConnectionDetails: $showConnectionDetails,
              onDismiss: onDismiss
            )
          }
          if let onSwitchLibrary {
            ToolbarItem(placement: .topBarTrailing) {
              Button {
                onSwitchLibrary()
              } label: {
                Image(systemName: "building.columns")
                  .foregroundStyle(theme.linkColor)
              }
              .accessibilityLabel("Switch Library")
            }
          }
        }
    }
    .environment(\.tabEditing, $isEditing)
    .toolbar((isEditing || !navigation.path.isEmpty) ? .hidden : .visible, for: .tabBar)
    .tint(theme.linkColor)
    .sheet(isPresented: $showConnectionDetails) {
      JellyfinTabRoot.connectionDetailsSheetView(
        connectionService: connectionService,
        showConnectionDetails: $showConnectionDetails,
        theme: theme,
        dismissAll: dismissAll
      )
    }
    .sheet(isPresented: $navigation.showingSubscribe) {
      NavigationStack {
        MediaServersLoginView()
      }
      .tint(theme.linkColor)
      .environmentObject(theme)
    }
    .task {
      navigation.dismiss = onDismiss
    }
  }
}

extension JellyfinTabRoot {
  @ViewBuilder
  static func sharedDestinationView(
    for destination: JellyfinLibraryLevelData,
    connectionService: JellyfinConnectionService,
    singleFileDownloadService: SingleFileDownloadService,
    onImportConfirmed: @escaping ([SimpleExternalResource]) -> Void,
    accountService: AccountService,
    navigation: BPNavigation,
    onDismiss: @escaping () -> Void
  ) -> some View {
    switch destination {
    case .topLevel(let libraryName):
      JellyfinLibraryView(
        viewModel: JellyfinLibraryViewModel(
          folderID: nil,
          connectionService: connectionService,
          singleFileDownloadService: singleFileDownloadService,
          onImportConfirmed: onImportConfirmed,
          accountService: accountService,
          navigation: navigation,
          navigationTitle: libraryName
        )
      )
    case .folder(let item):
      JellyfinLibraryView(
        viewModel: JellyfinLibraryViewModel(
          folderID: item.id,
          connectionService: connectionService,
          singleFileDownloadService: singleFileDownloadService,
          onImportConfirmed: onImportConfirmed,
          accountService: accountService,
          navigation: navigation,
          navigationTitle: item.name
        )
      )
    case .authorBooks(let authorID, let authorName, let parentID):
      JellyfinLibraryView(
        viewModel: JellyfinPersonBooksViewModel(
          role: .author,
          personID: authorID,
          parentID: parentID,
          connectionService: connectionService,
          singleFileDownloadService: singleFileDownloadService,
          onImportConfirmed: onImportConfirmed,
          accountService: accountService,
          navigation: navigation,
          navigationTitle: authorName
        )
      )
    case .narratorBooks(let personID, let personName, let parentID):
      JellyfinLibraryView(
        viewModel: JellyfinPersonBooksViewModel(
          role: .narrator,
          personID: personID,
          parentID: parentID,
          connectionService: connectionService,
          singleFileDownloadService: singleFileDownloadService,
          onImportConfirmed: onImportConfirmed,
          accountService: accountService,
          navigation: navigation,
          navigationTitle: personName
        )
      )
    case .details(let item):
      JellyfinAudiobookDetailsView(
        initModel: {
          JellyfinAudiobookDetailsViewModel(
            item: item,
            connectionService: connectionService,
            singleFileDownloadService: singleFileDownloadService,
            accountService: accountService,
            onImportConfirmed: onImportConfirmed,
            navigation: navigation,
            navigationTitle: item.name
          )
        }
      ) {
        onDismiss()
      }
    }
  }
  
  static func cogMenuView(
    theme: ThemeViewModel,
    connectionService: JellyfinConnectionService,
    showConnectionDetails: Binding<Bool>,
    onDismiss: @escaping () -> Void
  ) -> some View {
    Menu {
      Button {
        showConnectionDetails.wrappedValue = true
      } label: {
        Label("integration_connection_details_title".localized, systemImage: "server.rack")
      }
      Button {
        onDismiss()
      } label: {
        Label("voiceover_close_button", systemImage: "xmark")
      }
    } label: {
      Image(systemName: "gearshape")
        .foregroundStyle(theme.linkColor)
    }
    .accessibilityLabel("settings_title")
  }
  
  static func connectionDetailsSheetView(
    connectionService: JellyfinConnectionService,
    showConnectionDetails: Binding<Bool>,
    theme: ThemeViewModel,
    dismissAll: DismissAction? = nil
  ) -> some View {
    NavigationStack {
      IntegrationSettingsView(integrationName: "Jellyfin") {
        JellyfinConnectionViewModel(
          connectionService: connectionService,
          mode: .viewDetails
        )
      }
      .toolbar {
        if connectionService.connection == nil {
          ToolbarItemGroup(placement: .cancellationAction) {
            Button {
              dismissAll?()
            } label: {
              Image(systemName: "xmark")
                .foregroundStyle(theme.linkColor)
            }
          }
        } else {
          ToolbarItemGroup(placement: .confirmationAction) {
            Button("done_title".localized) {
              showConnectionDetails.wrappedValue = false
            }
          }
        }
      }
    }
    .tint(theme.linkColor)
    .environmentObject(theme)
  }
}
