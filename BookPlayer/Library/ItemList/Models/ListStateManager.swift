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
  enum LibrarySheet: String, Identifiable {
    case mediaServers
    /// Signs in to `savedServerToSignIn`, a server saved on the account that a book needs
    case mediaServerSignIn
    case transferFromComputer
    var id: String { rawValue }
  }
  var activeLibrarySheet: LibrarySheet?
  /// The server a book can't play without, saved on the user's account: `.mediaServerSignIn`
  /// signs in to it. Cleared when the sheet closes
  var savedServerToSignIn: SavedIntegrationServer?
  /// The book that couldn't play without `savedServerToSignIn`: it plays once signed in, if it's
  /// still the one loaded
  var bookAwaitingSignIn: String?

  /// What can cover the library from the main view.
  enum Cover: Hashable {
    case mediaServers
    case transferFromComputer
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
