//
//  ContentsResponse.swift
//  BookPlayer
//
//  Created by gianni.carlo on 8/7/22.
//  Copyright © 2022 BookPlayer LLC. All rights reserved.
//

import Foundation

struct ContentsResponse: Decodable {
  let content: [SyncableItem]
  /// Only returns when querying the root level
  let lastItemPlayed: SyncableItem?

  /// The same listing with `plays`, this device's own that the server hasn't heard of yet, where they're newer: as the
  /// server will answer once it has them. Until then an older one would put the book back here
  func keepingNewer(_ plays: [SyncableItem]) -> ContentsResponse {
    let playsByPath = Dictionary(plays.map { ($0.relativePath, $0) }) { first, _ in first }

    return ContentsResponse(
      content: content.map { item in
        guard let play = playsByPath[item.relativePath], play.wasPlayedLater(than: item) else { return item }
        return item.copy(play: play)
      },
      /// With a newer play here, this device is already on the book the server will name. Folders don't count there
      lastItemPlayed: lastItemPlayed.flatMap { item in
        plays.contains { $0.type != .folder && $0.wasPlayedLater(than: item) } ? nil : item
      }
    )
  }
}
