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
  let savedServers: SavedIntegrationServers

  init(
    jellyfinService: JellyfinConnectionService,
    audiobookshelfService: AudiobookShelfConnectionService,
    style: Style = .libraryEntry,
    savedServers: SavedIntegrationServers = SavedIntegrationServers()
  ) {
    self.jellyfinService = jellyfinService
    self.audiobookshelfService = audiobookshelfService
    self.style = style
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
  /// The servers saved on the user's BookPlayer account, read as the list opens. Those this
  /// device has no connection to are listed in their section, to sign in to
  @State private var savedOnAccount: [SavedIntegrationServer] = []

  @EnvironmentObject private var theme: ThemeViewModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.accountService) private var accountService
  @Environment(\.syncService) private var syncService

  var body: some View {
    Form {
      section(
        title: "Jellyfin",
        kind: .jellyfin,
        servers: jellyfinService.connections.map(ServerRow.init),
        savedOnly: savedOnly(.jellyfin, connected: jellyfinService.connections.map { ($0.stableHostId, $0.url) })
      )
      section(
        title: "Audiobookshelf",
        kind: .audiobookshelf,
        servers: audiobookshelfService.connections.map(ServerRow.init),
        savedOnly: savedOnly(.audiobookshelf, connected: audiobookshelfService.connections.map { ($0.stableHostId, $0.url) })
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
    .task { await loadSavedServers() }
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
      case .addServer(let kind):
        addServerSheet(for: kind)
      case .signIn(let server, let kind):
        SavedServerSignInView(
          server: server,
          kind: kind,
          jellyfinService: jellyfinService,
          audiobookshelfService: audiobookshelfService
        ) {
          completedSignInKind = kind
        }
        .environmentObject(theme)
      case .library(let kind):
        librarySheet(for: kind)
      case .connectionDetails(let connectionId, let kind):
        connectionDetailsSheet(connectionId: connectionId, kind: kind)
      }
    }
  }

  // MARK: - Section builder

  @ViewBuilder
  private func section(
    title: String,
    kind: IntegrationKind,
    servers: [ServerRow],
    savedOnly: [SavedIntegrationServer]
  ) -> some View {
    ThemedSection {
      ForEach(servers) { server in
        rowView(server, kind: kind)
      }
      .onDelete { indexSet in
        for index in indexSet {
          delete(servers[index], kind: kind)
        }
      }
      ForEach(savedOnly, id: \.hostId) { server in
        savedRowView(server, kind: kind)
      }
      .onDelete { indexSet in
        for index in indexSet {
          removeFromAccount(savedOnly[index])
        }
      }
    } header: {
      HStack {
        Text(title)
          .foregroundStyle(theme.secondaryColor)
        Spacer()
        Button {
          presentedSheet = .addServer(kind)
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

  /// A server saved on the account with no connection here: tapping it asks for the password
  @ViewBuilder
  private func savedRowView(_ server: SavedIntegrationServer, kind: IntegrationKind) -> some View {
    Button {
      presentedSheet = .signIn(server, kind)
    } label: {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text(server.formURL)
            .foregroundStyle(theme.primaryColor)
          if let username = server.username, !username.isEmpty {
            Text(username)
              .bpFont(.caption)
              .foregroundStyle(theme.secondaryColor)
          }
          Text("integration_saved_server_caption".localized)
            .bpFont(.caption)
            .foregroundStyle(theme.linkColor)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Where a connected server has its (i): this one needs signing in first
        Image(systemName: "key.fill")
          .imageScale(.large)
          .foregroundStyle(theme.linkColor)
          .accessibilityHidden(true)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .swipeActions(edge: .trailing) {
      Button(role: .destructive) {
        removeFromAccount(server)
      } label: {
        Label("delete_button".localized, systemImage: "trash")
      }
    }
  }

  // MARK: - Actions

  /// Reads the servers saved on the account; PRO and LITE only. A failed read lists none
  private func loadSavedServers() async {
    // The same gate as the removal a swipe queues: a row offered here can always be removed
    guard accountService.hasSyncEnabled(), syncService.isActive else { return }
    if let servers = try? await savedServers.all() {
      savedOnAccount = servers
    }
  }

  /// The servers of `kind` saved on the account that this device has no connection to: none
  /// under its hostId, nor at its address (a Jellyfin server saved here before it reported its
  /// id, and under that id on another device, is the same server)
  private func savedOnly(_ kind: IntegrationKind, connected: [(hostId: String, url: URL)]) -> [SavedIntegrationServer] {
    savedOnAccount.filter { server in
      let address = URL(string: server.url)?.canonicalDedupKey
      return server.integrationKind == kind
        && !connected.contains {
          server.matches(hostId: $0.hostId) || $0.url.canonicalDedupKey == address
        }
    }
  }

  /// No connection here holds it, so its sync task removes it from the account
  private func removeFromAccount(_ server: SavedIntegrationServer) {
    savedOnAccount.removeAll { $0.hostId == server.hostId && $0.providerName == server.providerName }
    syncService.scheduleIntegrationServerSync(hostId: server.hostId, providerName: server.providerName)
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
    // Its sync task removes it from the account too: it mustn't show up as saved meanwhile
    savedOnAccount.removeAll { $0.hostId.caseInsensitiveCompare(server.hostId) == .orderedSame }
    switch kind {
    case .jellyfin:
      jellyfinService.deleteConnection(id: server.id)
    case .audiobookshelf:
      audiobookshelfService.deleteConnection(id: server.id)
    }
  }

  // MARK: - Sheets

  @ViewBuilder
  private func addServerSheet(for kind: IntegrationKind) -> some View {
    switch kind {
    case .jellyfin:
      AddServerJellyfinSheet(connectionService: jellyfinService) {
        completedSignInKind = .jellyfin
      }
      .environmentObject(theme)
    case .audiobookshelf:
      AddServerAudiobookShelfSheet(connectionService: audiobookshelfService) {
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
  case addServer(IntegrationKind)
  /// A server saved on the user's account, with no connection here yet
  case signIn(SavedIntegrationServer, IntegrationKind)
  case library(IntegrationKind)
  case connectionDetails(connectionId: String, kind: IntegrationKind)

  var id: String {
    switch self {
    case .addServer(let kind):
      return "add-\(kind.rawValue)"
    case .signIn(let server, let kind):
      return "signin-\(kind.rawValue)-\(server.hostId)"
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
  /// What the account keeps it under (`stableHostId`)
  let hostId: String
  let serverName: String
  let serverUrl: String
  let userName: String
  let customHeaders: [String: String]

  init(_ data: JellyfinConnectionData) {
    self.id = data.id
    self.hostId = data.stableHostId
    self.serverName = data.serverName
    self.serverUrl = data.url.absoluteString
    self.userName = data.userName
    self.customHeaders = data.customHeaders
  }

  init(_ data: AudiobookShelfConnectionData) {
    self.id = data.id
    self.hostId = data.stableHostId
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

  init(connectionService: JellyfinConnectionService, onSignedIn: @escaping () -> Void) {
    self.connectionService = connectionService
    self.onSignedIn = onSignedIn
    self._viewModel = .init(
      wrappedValue: JellyfinConnectionViewModel(
        connectionService: connectionService,
        mode: .addServer
      )
    )
  }

  var body: some View {
    IntegrationConnectionFlowView(viewModel: viewModel, kind: .jellyfin, integrationName: "Jellyfin")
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

  init(connectionService: AudiobookShelfConnectionService, onSignedIn: @escaping () -> Void) {
    self.connectionService = connectionService
    self.onSignedIn = onSignedIn
    self._viewModel = .init(
      wrappedValue: AudiobookShelfConnectionViewModel(
        connectionService: connectionService,
        mode: .addServer
      )
    )
  }

  var body: some View {
    IntegrationConnectionFlowView(viewModel: viewModel, kind: .audiobookshelf, integrationName: "Audiobookshelf")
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
