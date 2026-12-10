//
//  ListStateManager.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 21/8/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import SwiftUI

@Observable
final class ListStateManager {
  enum Scope: Hashable {
    case all
    case path(String)
  }

  private(set) var globalToken: Int = 0
  private var tokens: [Scope: Int] = [:]
  private var payloads: [Scope: Int] = [:]
  private var syncTokens: [Scope: Int] = [:]

  public var isSearching = false
  public var isEditing = false

  /// A sheet over the library, presented at MainView level for state preservation.
  /// `mediaServers`: MediaServersView is the unified entry point — per-integration libraries
  /// are pushed on top of it as sub-sheets when the user taps a server row.
  /// `transferFromComputer`: the add menu's upload from a computer's browser (not an integration).
  /// `audiobookshelfSignIn`, `jellyfinSignIn`: signing in again to a connection after its session expired
  /// `connectMediaServer`: signing in to the server a book needs, which isn't connected here
  /// `signIn`: the login screen, from the launch prompt for an account whose session token
  /// didn't come along to this device (`AccountService.hasMissingSession`).
  enum LibrarySheet: Hashable, Identifiable {
    case mediaServers
    case transferFromComputer
    case audiobookshelfSignIn(connectionID: String)
    case jellyfinSignIn(connectionID: String)
    case connectMediaServer(PlayableChapter.UnresolvedHost)
    case signIn
    var id: Self { self }
  }
  var activeLibrarySheet: LibrarySheet?

  /// What can cover the library from the main view.
  enum Cover: Hashable {
    case mediaServers
    case transferFromComputer
    case signIn
    case player
  }

  /// The covers on screen, from the moment their content appears until their dismissal has
  /// finished. SwiftUI drops a presentation started from the library while one is up or still
  /// leaving, so the import's placement prompt waits for this to be empty.
  var coversOnScreen = Set<Cover>()

  func reloadAll(padding: Int = 0) {
    payloads[.all] = padding
    globalToken += 1
  }

  func reload(_ scope: Scope, padding: Int = 0) {
    payloads[scope] = padding
    tokens[scope, default: 0] += 1
  }

  func token(for scope: Scope) -> Int {
    switch scope {
    case .all:
      return globalToken
    default:
      return tokens[scope, default: 0]
    }
  }

  func padding(for scope: Scope) -> Int { payloads[scope] ?? 0 }

  /// Asks the list showing `scope` to sync its folder with the cloud. Coming back to the app, the library
  /// asks only the folder on screen, as the Android app does.
  func requestSync(_ scope: Scope) {
    syncTokens[scope, default: 0] += 1
  }

  func syncToken(for scope: Scope) -> Int { syncTokens[scope, default: 0] }
}
