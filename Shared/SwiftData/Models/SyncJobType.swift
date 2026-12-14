//
//  SyncJobType.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 6/9/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import Foundation

public enum SyncJobType: String, CaseIterable, Codable {
  case upload
  case update
  case move
  case renameFolder
  case delete
  case shallowDelete
  case setBookmark
  case deleteBookmark
  case uploadArtwork
  case matchUuid
  case externalResource
  case externalResourceToDownload
  case deleteExternalResource
  /// Progress update pushed to an external provider (Jellyfin/AudiobookShelf/Hardcover)
  case externalUpdate
  /// File upload to the BookPlayer server storage
  case uploadFile
  /// Keeps a connected media server (address, user, custom headers, their values only when synced; never a secret) on the
  /// BookPlayer API for the user's other devices
  case integrationServer
}

/// Queue keys for the tasks container. The `sync` queue serially runs the
/// BookPlayer-server jobs; every other key (provider names, `uploadFile`)
/// runs concurrently with the rest.
public enum TaskQueueKey {
  public static let sync = "sync"
  public static let uploadFile = "uploadFile"

  /// The lanes that talk to the BookPlayer server: gated on the sync entitlement, and held
  /// by an account-level pause
  public static func isServerLane(_ queueKey: String) -> Bool {
    queueKey == sync || queueKey == uploadFile
  }
}
