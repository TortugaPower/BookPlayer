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

  init(
    jellyfinService: JellyfinConnectionService,
    audiobookshelfService: AudiobookShelfConnectionService,
    style: Style = .libraryEntry
  ) {
    self.jellyfinService = jellyfinService
    self.audiobookshelfService = audiobookshelfService
    self.style = style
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

  @EnvironmentObject private var theme: ThemeViewModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.closeMediaServers) private var closeMediaServers
  @Environment(\.syncedMediaServers) private var syncedServers

  /// The server the removal alert asks about, with its connection when it's signed in to here
  @State private var removing: SyncedMediaServer?
  @State private var removingConnection: (id: String, kind: IntegrationKind)?

  var body: some View {
    Form {
      section(
        title: "Jellyfin",
        kind: .jellyfin,
        servers: jellyfinService.connections.map(ServerRow.init),
        offered: syncedServers?.offered.filter { $0.provider == .jellyfin } ?? []
      )
      section(
        title: "Audiobookshelf",
        kind: .audiobookshelf,
        servers: audiobookshelfService.connections.map(ServerRow.init),
        offered: syncedServers?.offered.filter { $0.provider == .audiobookshelf } ?? []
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
    .removeServerAlert($removing, onRemove: remove)
    .onAppear { syncedServers?.reload() }
    .tint(theme.linkColor)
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
      case .addServer(let kind, let offered):
        addServerSheet(for: kind, offered: offered)
      case .library(let kind):
        librarySheet(for: kind)
          .environment(\.closeMediaServers, closeLibrary)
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
    offered: [SyncedMediaServer]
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
      ForEach(offered) { server in
        offeredRowView(server, kind: kind)
      }
      .onDelete { indexSet in
        for index in indexSet {
          delete(offered[index])
        }
      }
    } header: {
      HStack {
        Text(title)
          .foregroundStyle(theme.secondaryColor)
        Spacer()
        Button {
          presentedSheet = .addServer(kind, offered: nil)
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
        texts(server.serverName, address: syncedServers?.address(of: server.synced), userName: server.userName)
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
      // No destructive role: the row would leave before the alert is answered
      Button {
        delete(server, kind: kind)
      } label: {
        Label("logout_title".localized, systemImage: "trash")
      }
      .tint(.red)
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

  /// One of the account's servers this device isn't signed in to
  private func offeredRowView(_ server: SyncedMediaServer, kind: IntegrationKind) -> some View {
    Button {
      presentedSheet = .addServer(kind, offered: server)
    } label: {
      HStack {
        texts(server.title, address: syncedServers?.address(of: server), userName: server.username)
        Text("integration_sign_in_button".localized)
          .foregroundStyle(theme.linkColor)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .swipeActions(edge: .trailing) {
      Button {
        delete(server)
      } label: {
        Label("media_servers_remove_button".localized, systemImage: "trash")
      }
      .tint(.red)
    }
  }

  private func texts(_ name: String, address: String?, userName: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(name)
        .foregroundStyle(theme.primaryColor)
      Group {
        if let address { Text(address) }
        Text(userName)
      }
      .font(.caption)
      .foregroundStyle(theme.secondaryColor)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  // MARK: - Actions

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
    removingConnection = (server.id, kind)
    removing = server.synced
  }

  private func delete(_ server: SyncedMediaServer) {
    removingConnection = nil
    removing = server
  }

  private func remove(_ server: SyncedMediaServer) {
    switch removingConnection {
    case (let id, .jellyfin)?:
      jellyfinService.deleteConnection(id: id)
    case (let id, .audiobookshelf)?:
      audiobookshelfService.deleteConnection(id: id)
    case nil:
      syncedServers?.remove(server)
    }
  }

  // MARK: - Sheets

  /// What a server's library calls to close. In Settings, Media Servers is a page and not a sheet, so only the
  /// library closes
  private var closeLibrary: CloseMediaServersAction {
    switch style {
    case .libraryEntry: closeMediaServers
    case .settings: CloseMediaServersAction { presentedSheet = nil }
    }
  }

  @ViewBuilder
  private func addServerSheet(for kind: IntegrationKind, offered: SyncedMediaServer?) -> some View {
    switch kind {
    case .jellyfin:
      AddServerJellyfinSheet(connectionService: jellyfinService, offered: offered) {
        completedSignInKind = .jellyfin
      }
      .environmentObject(theme)
    case .audiobookshelf:
      AddServerAudiobookShelfSheet(connectionService: audiobookshelfService, offered: offered) {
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
  /// With one of the account's servers, the sign-in to it
  case addServer(IntegrationKind, offered: SyncedMediaServer?)
  case library(IntegrationKind)
  case connectionDetails(connectionId: String, kind: IntegrationKind)

  var id: String {
    switch self {
    case .addServer(let kind, let offered):
      return "add-\(kind.rawValue)-\(offered?.id ?? "")"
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
  let synced: SyncedMediaServer

  init(_ data: JellyfinConnectionData) {
    self.id = data.id
    self.synced = SyncedMediaServer(data)
    self.serverName = data.serverName
    self.serverUrl = data.url.absoluteString
    self.userName = data.userName
    self.customHeaders = data.customHeaders
  }

  init(_ data: AudiobookShelfConnectionData) {
    self.id = data.id
    self.synced = SyncedMediaServer(data)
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

  init(connectionService: JellyfinConnectionService, offered: SyncedMediaServer?, onSignedIn: @escaping () -> Void) {
    self.connectionService = connectionService
    self.onSignedIn = onSignedIn
    self._viewModel = .init(
      wrappedValue: JellyfinConnectionViewModel(
        connectionService: connectionService,
        mode: .addServer,
        offered: offered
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

  init(
    connectionService: AudiobookShelfConnectionService,
    offered: SyncedMediaServer?,
    onSignedIn: @escaping () -> Void
  ) {
    self.connectionService = connectionService
    self.onSignedIn = onSignedIn
    self._viewModel = .init(
      wrappedValue: AudiobookShelfConnectionViewModel(
        connectionService: connectionService,
        mode: .addServer,
        offered: offered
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

// MARK: - Connecting a book's server

/// Connects the server a book needs (the playback alert's Connect), with what's known of it filled in: the account's entry,
/// or else the address the book carries. `onSignedIn` closes it
struct ConnectMediaServerSheet: View {
  let jellyfinService: JellyfinConnectionService
  let audiobookshelfService: AudiobookShelfConnectionService
  let host: PlayableChapter.UnresolvedHost
  var onSignedIn: () -> Void

  @Environment(\.syncedMediaServers) private var syncedServers

  var body: some View {
    let server = syncedServers?.serverToConnect(for: host) ?? SyncedMediaServer(host)
    switch host.provider {
    case .jellyfin:
      AddServerJellyfinSheet(connectionService: jellyfinService, offered: server, onSignedIn: onSignedIn)
    case .audiobookshelf:
      AddServerAudiobookShelfSheet(connectionService: audiobookshelfService, offered: server, onSignedIn: onSignedIn)
    case nil:
      EmptyView()
    }
  }
}

// MARK: - Signing in again

/// Signs in again to one AudiobookShelf connection whose session expired (the playback alert's Sign In):
/// the saved address is checked on its own and the flow lands on the password. `onSignedIn` closes it
struct AudiobookShelfSignInSheet: View {
  @StateObject private var viewModel: AudiobookShelfConnectionViewModel
  @EnvironmentObject private var theme: ThemeViewModel

  var onSignedIn: () -> Void

  init(connectionService: AudiobookShelfConnectionService, connectionId: String, onSignedIn: @escaping () -> Void) {
    self.onSignedIn = onSignedIn
    self._viewModel = .init(
      wrappedValue: {
        let viewModel = AudiobookShelfConnectionViewModel(
          connectionService: connectionService,
          mode: .viewDetails,
          connectionId: connectionId
        )
        viewModel.prepareReauth()
        return viewModel
      }()
    )
  }

  var body: some View {
    IntegrationConnectionFlowView(viewModel: viewModel, kind: .audiobookshelf, integrationName: "Audiobookshelf")
      .environmentObject(theme)
      .onChange(of: viewModel.signInCompletedAt) { _, newValue in
        guard newValue != nil else { return }
        onSignedIn()
      }
  }
}

/// The same for a Jellyfin connection, when its server refuses the sign-in at each of its addresses
struct JellyfinSignInSheet: View {
  @StateObject private var viewModel: JellyfinConnectionViewModel
  @EnvironmentObject private var theme: ThemeViewModel

  var onSignedIn: () -> Void

  init(connectionService: JellyfinConnectionService, connectionId: String, onSignedIn: @escaping () -> Void) {
    self.onSignedIn = onSignedIn
    self._viewModel = .init(
      wrappedValue: {
        let viewModel = JellyfinConnectionViewModel(
          connectionService: connectionService,
          mode: .viewDetails,
          connectionId: connectionId
        )
        viewModel.prepareReauth()
        return viewModel
      }()
    )
  }

  var body: some View {
    IntegrationConnectionFlowView(viewModel: viewModel, kind: .jellyfin, integrationName: "Jellyfin")
      .environmentObject(theme)
      .onChange(of: viewModel.signInCompletedAt) { _, newValue in
        guard newValue != nil else { return }
        onSignedIn()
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
