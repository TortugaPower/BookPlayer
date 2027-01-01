//
//  SyncableItem.swift
//  BookPlayer
//
//  Created by gianni.carlo on 8/7/22.
//  Copyright © 2022 BookPlayer LLC. All rights reserved.
//

import Foundation

public struct SyncableItem {
  public let relativePath: String
  public let remoteURL: URL?
  public let artworkURL: URL?
  let originalFileName: String
  let title: String
  let details: String
  let speed: Double?
  public let currentTime: Double
  let duration: Double
  let percentCompleted: Double
  let isFinished: Bool
  let orderRank: Int
  public let lastPlayDateTimestamp: Double?
  let type: SimpleItemType
  let uuid: String
  var externalResources: [SyncableExternalResource]?
  /// For a book inside a streamed volume: the media server the volume streams from. The book
  /// has no link of its own, and plays and downloads through the volume's. Never on the wire.
  var volumeMediaServerProviderName: String? = nil

  static var fetchRequestProperties = [
    "relativePath",
    "remoteURL",
    "artworkURL",
    "originalFileName",
    "title",
    "details",
    "speed",
    "currentTime",
    "duration",
    "percentCompleted",
    "isFinished",
    "orderRank",
    "lastPlayDate",
    "type",
    "uuid"
  ]
}

extension SyncableItem: Decodable {
  enum CodingKeys: String, CodingKey {
    case relativePath
    case remoteURL = "url"
    case artworkURL = "thumbnail"
    case originalFileName
    case title
    case details
    case speed
    case currentTime
    case duration
    case percentCompleted
    case isFinished
    case orderRank
    case lastPlayDateTimestamp
    case type
    case uuid
    case externalResources
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let myUuid = try? container.decode(String.self, forKey: .uuid)
    self.relativePath = try container.decode(String.self, forKey: .relativePath)
    self.remoteURL = try? container.decode(URL.self, forKey: .remoteURL)
    self.artworkURL = try? container.decode(URL.self, forKey: .artworkURL)
    self.originalFileName = try container.decode(String.self, forKey: .originalFileName)
    self.title = try container.decode(String.self, forKey: .title)
    self.details = try container.decodeIfPresent(String.self, forKey: .details) ?? ""
    self.speed = try container.decodeIfPresent(Double.self, forKey: .speed)
    self.currentTime = try container.decodeIfPresent(Double.self, forKey: .currentTime) ?? 0.0
    self.duration = try container.decodeIfPresent(Double.self, forKey: .duration) ?? 0.0
    self.percentCompleted = try container.decodeIfPresent(Double.self, forKey: .percentCompleted) ?? 0.0
    self.isFinished = try container.decode(Bool.self, forKey: .isFinished)
    self.orderRank = try container.decodeIfPresent(Int.self, forKey: .orderRank) ?? 0
    self.lastPlayDateTimestamp = try container.decodeIfPresent(Double.self, forKey: .lastPlayDateTimestamp)
    self.type = try container.decode(SimpleItemType.self, forKey: .type)
    // Lossy per-element decode: SyncableExternalResource has required fields, so one
    // malformed element in the server payload must drop THAT element, not silently
    // discard every external resource the item has.
    self.externalResources = (
      try? container.decode(LossyDecodableArray<SyncableExternalResource>.self, forKey: .externalResources)
    )?.elements
    self.uuid = myUuid ?? ""
  }
}

/// Decodes each array element independently, skipping the ones that fail.
struct LossyDecodableArray<Element: Decodable>: Decodable {
  let elements: [Element]

  init(from decoder: Decoder) throws {
    var container = try decoder.unkeyedContainer()
    var elements: [Element] = []
    while !container.isAtEnd {
      if let element = try? container.decode(Element.self) {
        elements.append(element)
      } else {
        // A failed decode does NOT advance the index — consume the malformed
        // element with an always-succeeding decode or this loops forever
        _ = try? container.decode(AnyDecodableValue.self)
      }
    }
    self.elements = elements
  }

  private struct AnyDecodableValue: Decodable {
    init(from decoder: Decoder) throws {}
  }
}

extension SyncableItem {
  public init(from item: SimpleLibraryItem) {
    self.relativePath = item.relativePath
    self.remoteURL = item.remoteURL
    self.artworkURL = item.artworkURL
    self.originalFileName = item.originalFileName
    self.title = item.title
    self.details = item.details
    self.speed = item.speed
    self.currentTime = item.currentTime
    self.duration = item.duration
    self.percentCompleted = item.percentCompleted
    self.isFinished = item.isFinished
    self.orderRank = Int(item.orderRank)
    self.lastPlayDateTimestamp = item.lastPlayDate?.timeIntervalSince1970
    self.type = item.type
    self.uuid = item.uuid
    self.externalResources = item.externalResources?.map({
      SyncableExternalResource(from: $0)
    })
  }
  
  /// - Parameter play: another copy of the item, whose position, progress and play date it takes
  public func copy(
    uuid: String? = nil,
    play: SyncableItem? = nil
  ) -> SyncableItem {
    let play = play ?? self
    return SyncableItem(
      relativePath: self.relativePath,
      remoteURL: self.remoteURL,
      artworkURL: self.artworkURL,
      originalFileName: self.originalFileName,
      title: self.title,
      details: self.details,
      speed: self.speed,
      currentTime: play.currentTime,
      duration: self.duration,
      percentCompleted: play.percentCompleted,
      isFinished: play.isFinished,
      orderRank: self.orderRank,
      lastPlayDateTimestamp: play.lastPlayDateTimestamp,
      type: self.type,
      uuid: uuid ?? self.uuid,
      // Every field must survive a copy: the synthesized default silently dropped the
      // external resources for items whose uuid gets minted in processContentsResponse.
      externalResources: self.externalResources,
      volumeMediaServerProviderName: self.volumeMediaServerProviderName
    )
  }
}

extension SyncableItem {
  /// In whole seconds, as the server stores them: this device's own play read back is never earlier
  func wasPlayedLater(than other: SyncableItem?) -> Bool {
    Int(lastPlayDateTimestamp ?? 0) > Int(other?.lastPlayDateTimestamp ?? 0)
  }

  /// The media server this book streams from, if any: its own link's, or its streamed volume's.
  /// A Hardcover link is not one: it has no file, so it must never keep the book's own file
  /// from uploading.
  public var mediaServerProviderName: String? {
    externalResources?
      .first { ExternalResource.ProviderName(rawValue: $0.providerName)?.mediaServer != nil }?
      .providerName
      ?? volumeMediaServerProviderName
  }
}
