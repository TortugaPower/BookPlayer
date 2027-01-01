//
//  MainView.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 12/8/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import SwiftUI

struct MainView: View {
  let showSecondOnboarding: () -> Void
  let showImport: () -> Void

  @State private var listState = ListStateManager()
  @StateObject private var theme = ThemeViewModel()
  @StateObject private var keyboardObserver = KeyboardObserver()
  /// A wire between SwiftUI views that MainCoordinator never touches, so it's owned here.
  /// Injected below, where the library sheets and the library tab both inherit it.
  @StateObject private var externalImportEvents = ExternalImportEvents()
  /// Says, once, that the account was signed out at launch (`AccountService.signOutIfSessionIsMissing`)
  @State private var showsSignedOutNotice: Bool
  @Environment(\.libraryService) private var libraryService
  @Environment(\.playerState) private var playerState
  @Environment(\.syncService) private var syncService
  @Environment(\.jellyfinService) private var jellyfinService
  @Environment(\.audiobookshelfService) private var audiobookshelfService
  @Environment(\.playbackService) private var playbackService
  @Environment(\.colorScheme) private var scheme

  @EnvironmentObject private var listSyncRefreshService: ListSyncRefreshService
  @EnvironmentObject private var playerManager: PlayerManager
  @EnvironmentObject private var importManager: ImportManager

  init(
    wasSignedOut: Bool = false,
    showSecondOnboarding: @escaping () -> Void,
    showImport: @escaping () -> Void
  ) {
    self._showsSignedOutNotice = State(initialValue: wasSignedOut)
    self.showSecondOnboarding = showSecondOnboarding
    self.showImport = showImport
  }

  var body: some View {
    TabView {
      Tab("library_title", systemImage: "books.vertical") {
        LibraryRootView(
          showSecondOnboarding: showSecondOnboarding,
          showImport: showImport
        )
        .toolbarBackground(.visible, for: .tabBar)
        .toolbarBackground(theme.systemBackgroundColor, for: .tabBar)
        .toolbar(listState.isEditing ? .hidden : .visible, for: .tabBar)
      }
      Tab("profile_title", systemImage: "person.crop.circle") {
        ProfileView()
      }
      Tab("settings_title", systemImage: "gearshape") {
        SettingsView()
      }
      Tab("search_title", systemImage: "magnifyingglass", role: .search) {
        SearchView {
          SearchViewModel(libraryService: libraryService)
        }
      }

    }
    /// Selecting the Search tab focuses its field right away; dismissing search returns to the previous tab
    .tabViewSearchActivation(.searchTabSelection)
    .miniPlayer(isEnabled: showsMiniPlayer) {
      if let relativePath = playerState.loadedBookRelativePath {
        MiniPlayerAccessoryView(relativePath: relativePath, showPlayer: showPlayer)
      }
    }
    .sheet(item: $listState.activeLibrarySheet, onDismiss: {
      listState.coversOnScreen.remove(.mediaServers)
      listState.coversOnScreen.remove(.transferFromComputer)
      listState.coversOnScreen.remove(.signIn)
    }) { sheet in
      switch sheet {
      case .mediaServers:
        NavigationStack {
          MediaServersView(
            jellyfinService: jellyfinService,
            audiobookshelfService: audiobookshelfService,
            style: .libraryEntry
          )
        }
        .environment(\.closeMediaServers, CloseMediaServersAction { listState.activeLibrarySheet = nil })
        .onAppear { listState.coversOnScreen.insert(.mediaServers) }
      case .audiobookshelfSignIn(let connectionID):
        AudiobookShelfSignInSheet(connectionService: audiobookshelfService, connectionId: connectionID) {
          listState.activeLibrarySheet = nil
          /// The book that couldn't play: its failed load reloads with the new session
          playerManager.play()
        }
        .onAppear { listState.coversOnScreen.insert(.mediaServers) }
      case .jellyfinSignIn(let connectionID):
        JellyfinSignInSheet(connectionService: jellyfinService, connectionId: connectionID) {
          listState.activeLibrarySheet = nil
          playerManager.play()
        }
        .onAppear { listState.coversOnScreen.insert(.mediaServers) }
      case .connectMediaServer(let host):
        ConnectMediaServerSheet(
          jellyfinService: jellyfinService,
          audiobookshelfService: audiobookshelfService,
          host: host
        ) {
          listState.activeLibrarySheet = nil
          /// Built again from the library, the book finds the server
          playerManager.play()
        }
        .onAppear { listState.coversOnScreen.insert(.mediaServers) }
      case .transferFromComputer:
        TransferView {
          TransferViewModel(importManager: importManager, libraryService: libraryService)
        }
        .onAppear { listState.coversOnScreen.insert(.transferFromComputer) }
      case .signIn:
        NavigationStack {
          LoginView()
        }
        .onAppear { listState.coversOnScreen.insert(.signIn) }
      }
    }
    .fullScreenCover(isPresented: playerState.isShowingPlayerBinding, onDismiss: {
      listState.coversOnScreen.remove(.player)
    }) {
      PlayerView {
        PlayerViewModel(
          libraryService: libraryService,
          playbackService: playbackService,
          playerManager: playerManager,
          syncService: syncService,
        )
      }
      .presentationBackground(.clear)
      .onAppear { listState.coversOnScreen.insert(.player) }
      .playbackAlerts(playerState: playerState, whenPlayerVisible: true)
    }
    // Posted by the failure alert's Media Servers button (PlaybackAlerts) when a book can't
    // play because its media server isn't configured here. Lives at this level because both
    // pieces of state it writes are owned above: the cover has to come down before the sheet
    // can present, since the sheet is attached underneath it.
    .onReceive(NotificationCenter.default.publisher(for: .showMediaServers)) { _ in
      playerState.isShowingPlayer = false
      listState.activeLibrarySheet = .mediaServers
    }
    // The failure alert's Sign In after a session expired: that server's sign-in, or Media Servers when it was
    // removed meanwhile
    .onReceive(NotificationCenter.default.publisher(for: .signInToMediaServer)) { notification in
      playerState.isShowingPlayer = false
      let connectionID = notification.object as? String ?? ""
      if audiobookshelfService.connections.contains(where: { $0.id == connectionID }) {
        listState.activeLibrarySheet = .audiobookshelfSignIn(connectionID: connectionID)
      } else if jellyfinService.connections.contains(where: { $0.id == connectionID }) {
        listState.activeLibrarySheet = .jellyfinSignIn(connectionID: connectionID)
      } else {
        listState.activeLibrarySheet = .mediaServers
      }
    }
    // The failure alert's Connect, for a book whose server isn't connected here
    .onReceive(NotificationCenter.default.publisher(for: .connectMediaServer)) { notification in
      guard let host = notification.object as? PlayableChapter.UnresolvedHost else { return }
      playerState.isShowingPlayer = false
      listState.activeLibrarySheet = .connectMediaServer(host)
    }
    // Sibling copy (see PlaybackAlerts): playback also starts with the player CLOSED —
    // mini-player, CarPlay, remote commands, last-book restore — and the copy inside the cover
    // isn't in the hierarchy then, silently dropping the prompt.
    .playbackAlerts(playerState: playerState, whenPlayerVisible: false)
    // A prompt belongs to the context that raised it and is NOT handed over when the player
    // opens or closes — a deliberate product decision, not a workaround. The two-copy gate
    // exists so exactly one copy can present, not so a prompt can migrate: an alert raised
    // against a closed player, re-appearing over an open one after something else (a widget,
    // an intent, Siri) opened it, has lost the context that made it make sense.
    // Dropping it is the conservative half of that trade, and the alert is re-raised by the
    // next attempt anyway.
    .onChange(of: playerState.isShowingPlayer) {
      playerState.clearPrompts()
    }
    // A failure raised while backgrounded outlives the attempt that caused it, so playback
    // succeeding in the meantime has to retire it — otherwise coming back to the app shows an
    // error for something that is playing right now.
    .onReceive(NotificationCenter.default.publisher(for: .bookPlayed)) { _ in
      playerState.pendingFailure = nil
    }
    .alert("signed_out_title", isPresented: $showsSignedOutNotice) {
      Button("signed_out_signin_button") {
        /// Right away, or the import's placement prompt would show in between and take the login screen's place
        listState.coversOnScreen.insert(.signIn)
        listState.activeLibrarySheet = .signIn
      }
      Button("not_now_button", role: .cancel) {}
    } message: {
      Text("signed_out_message")
    }
    /// The app can be launched by opening a file: its placement prompt would otherwise replace the notice
    .onChange(of: showsSignedOutNotice, initial: true) {
      if showsSignedOutNotice {
        listState.coversOnScreen.insert(.signedOutNotice)
      } else {
        listState.coversOnScreen.remove(.signedOutNotice)
      }
    }
    .accessibilityAction(.magicTap) {
      playerManager.playPause()
    }
    .environmentObject(theme)
    .environmentObject(externalImportEvents)
    .environment(\.listState, listState)
    .tint(theme.linkColor)
    .onChange(of: scheme) {
      ThemeManager.shared.checkSystemMode()
    }
    .onChange(of: playerState.showPlayer) {
      if playerState.showPlayer {
        showPlayer()
        playerState.showPlayer = false
      }
    }
    // SyncService owns the active/inactive decision (it observes account/subscription
    // changes itself). The view only reacts to sync becoming active to refresh the
    // library list — it no longer writes `isActive`.
    .onChange(of: syncService.isActive) { _, isActive in
      guard isActive else { return }
      Task {
        try? await listSyncRefreshService.syncList(at: nil)
        listState.reloadAll()
      }
    }
  }
  
  private var showsMiniPlayer: Bool {
    playerState.loadedBookRelativePath != nil
      && !listState.isSearching
      && !listState.isEditing
      && !keyboardObserver.isKeyboardVisible
  }

  func showPlayer() {
    /// The import screen is a UIKit presentation from the same screen as the player's cover, so the
    /// cover can't present over it, and `isShowingPlayer` would stay true with no player showing,
    /// leaving every later request (the mini player included) a no-op. The import wins
    /// So does the notice at launch, which would otherwise go away unread with "open the player on launch"
    guard !importManager.isImportScreenShown, !showsSignedOutNotice else { return }
    playerState.isShowingPlayer = true
  }
  
  func hasPlayerShown() -> Bool {
    return playerState.isShowingPlayer
  }
}

#Preview {
  MainView {
  } showImport: {
  }
}
