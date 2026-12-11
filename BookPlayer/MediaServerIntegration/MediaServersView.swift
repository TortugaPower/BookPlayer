//
//  MediaServersView.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 5/26/26.
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import SwiftUI
import BookPlayerKit

/// Unified screen for media-server integrations. Has two presentation styles:
///
/// - `.libraryEntry`: sheet presented from the Library tab. Tap a row to activate
///   that server and open its library; `(i)` row accessory opens Connection Details
///   without changing the active connection.
/// - `.settings`: pushed into the Settings navigation stack. Row tap opens
///   Connection Details directly (no library entry from here); `(i)` is hidden
///   because the whole row is the same action.
///
/// In both styles: per-section `[+]` button to add a server, Edit mode + swipe-to-
/// delete to remove servers.
struct MediaServersView: View {
  enum Style {
    /// Sheet from Library tab. Row tap activates + opens library. `(i)` is visible.
    case libraryEntry
    /// Pushed into Settings nav stack. Row tap opens Connection Details. `(i)` hidden.
    case settings
  }

  let jellyfinService: JellyfinConnectionService
  let audiobookshelfService: AudiobookShelfConnectionService
  let style: Style
  /// A server a book couldn't play without: when the user saved it on the BookPlayer API from
  /// another device, Add Server opens with it filled in, leaving only the password
  let restoring: PlayableChapter.UnresolvedHost?
  let savedServers: SavedIntegrationServers

  init(
    jellyfinService: JellyfinConnectionService,
    audiobookshelfService: AudiobookShelfConnectionService,
    style: Style = .libraryEntry,
    restoring: PlayableChapter.UnresolvedHost? = nil,
    savedServers: SavedIntegrationServers = SavedIntegrationServers()
  ) {
    self.jellyfinService = jellyfinService
    self.audiobookshelfService = audiobookshelfService
    self.style = style
    self.restoring = restoring
    self.savedServers = savedServers
  }

  /// Single sheet-presentation state, driven by an enum so SwiftUI only ever sees
  /// one `.sheet(item:)` modifier. Stacking multiple sibling `.sheet(item:)` lets
  /// the second presentation drop silently when state changes happen back-to-back.
  @State private var presentedSheet: SheetRoute?

  /// Which integration finished signing in inside the Add Server sheet. Recorded there and consumed
  /// in the sheet's `onDismiss`, so the freshly added library presents *after* the dismissal has
  /// completed — presenting alongside it is the classic present-while-dismissing race, and the
  /// library sheet would silently never appear.
  @State private var completedSignInKind: IntegrationKind?
  @State private var editMode: EditMode = .inactive
  /// `restoring` is looked up once per presentation
  @State private var didLookUpRestore = false

  @EnvironmentObject private var theme: ThemeViewModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.accountService) private var accountService

  var body: some View {
    Form {
      section(
        title: "Jellyfin",
        kind: .jellyfin,
        servers: jellyfinService.connections.map(ServerRow.init)
      )
      section(
        title: "Audiobookshelf",
        kind: .audiobookshelf,
        servers: audiobookshelfService.connections.map(ServerRow.init)
      )
    }
    .applyListStyle(with: theme, background: theme.systemBackgroundColor)
    .navigationTitle("media_servers_title".localized)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if style == .libraryEntry {
        // In settings, the parent NavigationStack provides a back button — no X needed.
        ToolbarItem(placement: .cancellationAction) {
          Button { dismiss() } label: {
            Image(systemName: "xmark")
              .foregroundStyle(theme.linkColor)
          }
        }
      }
      ToolbarItem(placement: .primaryAction) {
        EditButton()
      }
    }
    .environment(\.editMode, $editMode)
    .tint(theme.linkColor)
    .task { await restoreIfNeeded() }
    .sheet(
      item: $presentedSheet,
      onDismiss: {
        if let kind = completedSignInKind {
          completedSignInKind = nil
          presentedSheet = .library(kind)
        }
      }
    ) { route in
      switch route {
      case .addServer(let kind, let prefill):
        addServerSheet(for: kind, prefill: prefill)
      case .library(let kind):
        librarySheet(for: kind)
      case .connectionDetails(let connectionId, let kind):
        connectionDetailsSheet(connectionId: connectionId, kind: kind)
      }
    }
  }

  // MARK: - Section builder

  @ViewBuilder
  private func section(title: String, kind: IntegrationKind, servers: [ServerRow]) -> some View {
    ThemedSection {
      ForEach(servers) { server in
        rowView(server, kind: kind)
      }
      .onDelete { indexSet in
        for index in indexSet {
          delete(servers[index], kind: kind)
        }
      }
    } header: {
      HStack {
        Text(title)
          .foregroundStyle(theme.secondaryColor)
        Spacer()
        Button {
          presentedSheet = .addServer(kind, prefill: nil)
        } label: {
          Image(systemName: "plus.circle.fill")
            .imageScale(.large)
            .foregroundStyle(theme.linkColor)
        }
        .accessibilityLabel("integration_add_server_button".localized)
      }
    }
  }

  @ViewBuilder
  private func rowView(_ server: ServerRow, kind: IntegrationKind) -> some View {
    HStack {
      Button {
        switch style {
        case .libraryEntry:
          select(server, kind: kind)
        case .settings:
          // In Settings we don't navigate into the server; the row IS the
          // Connection Details action.
          presentedSheet = .connectionDetails(connectionId: server.id, kind: kind)
        }
      } label: {
        VStack(alignment: .leading, spacing: 2) {
          Text(server.serverName)
            .foregroundStyle(theme.primaryColor)
          Text(server.userName)
            .font(.caption)
            .foregroundStyle(theme.secondaryColor)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if style == .libraryEntry {
        Button {
          // Show Connection Details scoped to THIS server (without activating it,
          // so the user's current active connection isn't changed by tapping info).
          presentedSheet = .connectionDetails(connectionId: server.id, kind: kind)
        } label: {
          Image(systemName: "info.circle")
            .imageScale(.large)
            .foregroundStyle(theme.linkColor)
        }
        .buttonStyle(.borderless)
        .accessibilityHidden(true)
      }
    }
    .swipeActions(edge: .trailing) {
      Button(role: .destructive) {
        delete(server, kind: kind)
      } label: {
        Label("logout_title".localized, systemImage: "trash")
      }
    }
    // In `.libraryEntry` mode, VoiceOver merges the row's main button + trailing
    // `(i)` button into a single element, hiding the info action. Surface it via
    // the actions rotor. (In `.settings`, row tap already opens Connection Details.)
    .accessibilityActions {
      if style == .libraryEntry {
        Button("integration_connection_details_title".localized) {
          presentedSheet = .connectionDetails(connectionId: server.id, kind: kind)
        }
      }
    }
  }

  // MARK: - Actions

  /// Opens Add Server filled in with the saved server `restoring` names. Nothing saved (or a
  /// failed read, or a tier the API doesn't keep servers for) leaves the list as it is, where
  /// [+] opens the usual empty form
  private func restoreIfNeeded() async {
    guard
      !didLookUpRestore,
      let restoring,
      let provider = restoring.provider,
      accountService.hasSyncEnabled()
    else { return }
    didLookUpRestore = true

    guard
      let server = await savedServers.server(for: restoring),
      presentedSheet == nil
    else { return }

    presentedSheet = .addServer(provider.integrationKind, prefill: server)
  }

  private func select(_ server: ServerRow, kind: IntegrationKind) {
    switch kind {
    case .jellyfin:
      jellyfinService.activateConnection(id: server.id)
    case .audiobookshelf:
      audiobookshelfService.activateConnection(id: server.id)
    }
    presentedSheet = .library(kind)
  }

  private func delete(_ server: ServerRow, kind: IntegrationKind) {
    switch kind {
    case .jellyfin:
      jellyfinService.deleteConnection(id: server.id)
    case .audiobookshelf:
      audiobookshelfService.deleteConnection(id: server.id)
    }
  }

  // MARK: - Sheets

  @ViewBuilder
  private func addServerSheet(for kind: IntegrationKind, prefill: SavedIntegrationServer?) -> some View {
    switch kind {
    case .jellyfin:
      AddServerJellyfinSheet(connectionService: jellyfinService, prefill: prefill) {
        completedSignInKind = .jellyfin
      }
      .environmentObject(theme)
    case .audiobookshelf:
      AddServerAudiobookShelfSheet(connectionService: audiobookshelfService, prefill: prefill) {
        completedSignInKind = .audiobookshelf
      }
      .environmentObject(theme)
    }
  }

  @ViewBuilder
  private func librarySheet(for kind: IntegrationKind) -> some View {
    switch kind {
    case .jellyfin:
      JellyfinRootView(connectionService: jellyfinService)
    case .audiobookshelf:
      AudiobookShelfRootView(connectionService: audiobookshelfService)
    }
  }

  @ViewBuilder
  private func connectionDetailsSheet(connectionId: String, kind: IntegrationKind) -> some View {
    switch kind {
    case .jellyfin:
      ConnectionDetailsJellyfinSheet(
        connectionService: jellyfinService,
        connectionId: connectionId
      )
      .environmentObject(theme)
    case .audiobookshelf:
      ConnectionDetailsAudiobookShelfSheet(
        connectionService: audiobookshelfService,
        connectionId: connectionId
      )
      .environmentObject(theme)
    }
  }
}

/// Unified route enum driving the single `.sheet(item:)` modifier on MediaServersView.
private enum SheetRoute: Identifiable {
  /// `prefill`: a server saved on the API, offered filled in
  case addServer(IntegrationKind, prefill: SavedIntegrationServer?)
  case library(IntegrationKind)
  case connectionDetails(connectionId: String, kind: IntegrationKind)

  var id: String {
    switch self {
    case .addServer(let kind, _):
      return "add-\(kind.rawValue)"
    case .library(let kind):
      return "lib-\(kind.rawValue)"
    case .connectionDetails(let connectionId, let kind):
      return "details-\(kind.rawValue)-\(connectionId)"
    }
  }
}

// MARK: - Helper types

enum IntegrationKind: String, Identifiable {
  case jellyfin
  case audiobookshelf
  var id: String { rawValue }
}

private struct ServerRow: Identifiable {
  let id: String
  let serverName: String
  let serverUrl: String
  let userName: String
  let customHeaders: [String: String]

  init(_ data: JellyfinConnectionData) {
    self.id = data.id
    self.serverName = data.serverName
    self.serverUrl = data.url.absoluteString
    self.userName = data.userName
    self.customHeaders = data.customHeaders
  }

  init(_ data: AudiobookShelfConnectionData) {
    self.id = data.id
    self.serverName = data.serverName
    self.serverUrl = data.url.absoluteString
    self.userName = data.userName
    self.customHeaders = data.customHeaders
  }
}


// MARK: - Add Server sheets
// Each wraps the pushed flow with a fresh VM constructed in `.addServer` mode, so its in-flight
// state is fully isolated from the active library session. `onSignedIn` fires BEFORE dismiss so the
// parent can record which library to present once the dismissal completes — presenting alongside a
// dismissal is the classic present-while-dismissing race, and the modal silently never appears.

private struct AddServerJellyfinSheet: View {
  let connectionService: JellyfinConnectionService
  @StateObject private var viewModel: JellyfinConnectionViewModel
  @EnvironmentObject private var theme: ThemeViewModel
  @Environment(\.dismiss) private var dismiss

  var onSignedIn: () -> Void
  /// Filled in from a server saved on the API: Connect runs on its own, leaving the password
  private let connectsOnAppear: Bool

  init(
    connectionService: JellyfinConnectionService,
    prefill: SavedIntegrationServer? = nil,
    onSignedIn: @escaping () -> Void
  ) {
    self.connectionService = connectionService
    self.onSignedIn = onSignedIn
    self.connectsOnAppear = prefill != nil
    // Inside the autoclosure, so it's built once, not on every re-creation of this view
    self._viewModel = .init(
      wrappedValue: {
        let viewModel = JellyfinConnectionViewModel(
          connectionService: connectionService,
          mode: .addServer
        )
        if let prefill {
          viewModel.prefill(with: prefill)
        }
        return viewModel
      }()
    )
  }

  var body: some View {
    IntegrationConnectionFlowView(
      viewModel: viewModel,
      kind: .jellyfin,
      integrationName: "Jellyfin",
      connectsOnAppear: connectsOnAppear
    )
      .environmentObject(theme)
      .onChange(of: viewModel.signInCompletedAt) { _, newValue in
        guard newValue != nil else { return }
        onSignedIn()
        dismiss()
      }
  }
}

private struct AddServerAudiobookShelfSheet: View {
  let connectionService: AudiobookShelfConnectionService
  @StateObject private var viewModel: AudiobookShelfConnectionViewModel
  @EnvironmentObject private var theme: ThemeViewModel
  @Environment(\.dismiss) private var dismiss

  var onSignedIn: () -> Void
  /// Filled in from a server saved on the API: Connect runs on its own, leaving the password
  private let connectsOnAppear: Bool

  init(
    connectionService: AudiobookShelfConnectionService,
    prefill: SavedIntegrationServer? = nil,
    onSignedIn: @escaping () -> Void
  ) {
    self.connectionService = connectionService
    self.onSignedIn = onSignedIn
    self.connectsOnAppear = prefill != nil
    // Inside the autoclosure, so it's built once, not on every re-creation of this view
    self._viewModel = .init(
      wrappedValue: {
        let viewModel = AudiobookShelfConnectionViewModel(
          connectionService: connectionService,
          mode: .addServer
        )
        if let prefill {
          viewModel.prefill(with: prefill)
        }
        return viewModel
      }()
    )
  }

  var body: some View {
    IntegrationConnectionFlowView(
      viewModel: viewModel,
      kind: .audiobookshelf,
      integrationName: "Audiobookshelf",
      connectsOnAppear: connectsOnAppear
    )
      .environmentObject(theme)
      .onChange(of: viewModel.signInCompletedAt) { _, newValue in
        guard newValue != nil else { return }
        onSignedIn()
        dismiss()
      }
  }
}

// MARK: - Connection details sheets (per-server, scoped via `connectionId`)
// Reuses `IntegrationConnectionView`'s saved-list rendering (signInFlow == nil),
// but the VM is initialized with a specific `connectionId` so the form data and
// the destructive actions (logout, customHeaders update) target THAT server
// rather than the service's active connection.

private struct ConnectionDetailsJellyfinSheet: View {
  let connectionService: JellyfinConnectionService
  @StateObject private var viewModel: JellyfinConnectionViewModel
  @EnvironmentObject private var theme: ThemeViewModel
  @Environment(\.dismiss) private var dismiss

  init(connectionService: JellyfinConnectionService, connectionId: String) {
    self.connectionService = connectionService
    self._viewModel = .init(
      wrappedValue: JellyfinConnectionViewModel(
        connectionService: connectionService,
        mode: .viewDetails,
        connectionId: connectionId
      )
    )
  }

  var body: some View {
    NavigationStack {
      IntegrationConnectionView(viewModel: viewModel, integrationName: "Jellyfin")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button("done_title".localized) { dismiss() }
              .foregroundStyle(theme.linkColor)
          }
        }
    }
    .tint(theme.linkColor)
    .environmentObject(theme)
  }
}

private struct ConnectionDetailsAudiobookShelfSheet: View {
  let connectionService: AudiobookShelfConnectionService
  @StateObject private var viewModel: AudiobookShelfConnectionViewModel
  @EnvironmentObject private var theme: ThemeViewModel
  @Environment(\.dismiss) private var dismiss

  init(connectionService: AudiobookShelfConnectionService, connectionId: String) {
    self.connectionService = connectionService
    self._viewModel = .init(
      wrappedValue: AudiobookShelfConnectionViewModel(
        connectionService: connectionService,
        mode: .viewDetails,
        connectionId: connectionId
      )
    )
  }

  var body: some View {
    NavigationStack {
      IntegrationConnectionView(viewModel: viewModel, integrationName: "Audiobookshelf")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button("done_title".localized) { dismiss() }
              .foregroundStyle(theme.linkColor)
          }
        }
    }
    .tint(theme.linkColor)
    .environmentObject(theme)
  }
}
