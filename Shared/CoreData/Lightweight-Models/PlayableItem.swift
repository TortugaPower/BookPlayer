//
//  PlayableItem.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 27/11/21.
//  Copyright © 2021 BookPlayer LLC. All rights reserved.
//

import Combine
import Foundation

public final class PlayableItem: NSObject, Identifiable {
  public var id: String {
    // Legacy watch payloads predating the uuid field decode to a placeholder (either
    // generation, or empty) — colliding Identifiable ids break SwiftUI lists, so fall
    // back to the path. isRealUuid covers the whole placeholder triad.
    if !Constants.isRealUuid(uuid) { return relativePath }
    return uuid
  }
  public let title: String
  public let author: String
  public let chapters: [PlayableChapter]
  public var currentTime: TimeInterval
  public let duration: TimeInterval
  @objc dynamic public let relativePath: String
  @objc dynamic public let uuid: String
  public let parentFolder: String?
  @objc dynamic public var percentCompleted: Double
  @objc dynamic public var lastPlayDate: Date?
  public var isFinished: Bool
  // This property is explicitly set for bound books, for seeking purposes
  public let isBoundBook: Bool

  @Published public var currentChapter: PlayableChapter!

  public var progressPercentage: Double {
    guard self.duration > 0 else { return 0 }

    return self.currentTime / self.duration
  }

  public var fileURL: URL {
    return DataManager.getProcessedFolderURL().appendingPathComponent(self.relativePath)
  }

  public lazy var filename: String = {
    fileURL.lastPathComponent
  }()

  enum CodingKeys: String, CodingKey {
    case title, author, chapters, currentTime, duration,
      relativePath, uuid, parentFolder, percentCompleted, lastPlayDate, isFinished, isBoundBook
  }

  public init(
    title: String,
    author: String,
    chapters: [PlayableChapter],
    currentTime: TimeInterval,
    duration: TimeInterval,
    relativePath: String,
    uuid: String,
    parentFolder: String?,
    percentCompleted: Double,
    lastPlayDate: Date?,
    isFinished: Bool,
    isBoundBook: Bool
  ) {
    self.title = title
    self.author = author
    self.chapters = chapters
    self.currentTime = currentTime
    self.duration = duration
    self.relativePath = relativePath
    self.parentFolder = parentFolder
    self.percentCompleted = percentCompleted
    self.lastPlayDate = lastPlayDate
    self.isFinished = isFinished
    self.isBoundBook = isBoundBook
    self.uuid = uuid
    
    super.init()

    self.currentChapter = self.getChapter(at: self.currentTime) ?? chapters[0]
  }

  public func getChapterTime(in chapter: PlayableChapter, for globalTime: TimeInterval) -> TimeInterval {
    return globalTime - chapter.start + chapter.chapterOffset
  }

  public func getChapter(at globalTime: Double) -> PlayableChapter? {
    if let lastChapter = chapters.last,
      lastChapter.end == globalTime
    {
      return lastChapter
    }

    return self.chapters.first { globalTime < $0.end && $0.start <= globalTime }
  }

  /// The chapter a bookmark falls in, and the time inside that chapter (without its offset in its file, unlike
  /// `getChapterTime(in:for:)`). Nil when no chapter covers it, or when the book has only one, which would just
  /// repeat the book's title and time.
  ///
  /// Bookmarks are saved rounded down to the second, so one made as a chapter starts (picking a chapter lands
  /// 0.1 s into it) is saved just before it: a chapter that starts within the bookmark's second is its chapter
  public func chapterPosition(
    ofBookmarkAt time: TimeInterval
  ) -> (chapter: PlayableChapter, time: TimeInterval)? {
    guard
      chapters.count > 1,
      let chapter = chapters.first(where: { time < $0.start && $0.start < time + 1 }) ?? getChapter(at: time)
    else { return nil }

    return (chapter, max(0, time - chapter.start))
  }

  public func currentTimeInContext(_ prefersChapterContext: Bool) -> TimeInterval {
    return prefersChapterContext
      ? self.currentTime - self.currentChapter.start
      : self.currentTime
  }

  public func maxTimeInContext(
    prefersChapterContext: Bool,
    prefersRemainingTime: Bool,
    at speedRate: Float
  ) -> TimeInterval {
    guard prefersChapterContext else {
      if prefersRemainingTime {
        let time = self.currentTimeInContext(prefersChapterContext) - self.duration
        return time / Double(speedRate)
      } else {
        return self.duration
      }
    }

    if prefersRemainingTime {
      let time = self.currentTimeInContext(prefersChapterContext) - self.currentChapter.duration
      return time / Double(speedRate)
    } else {
      return self.currentChapter.duration
    }
  }

  public func durationTimeInContext(_ prefersChapterContext: Bool) -> TimeInterval {
    return prefersChapterContext
      ? self.currentChapter.duration
      : self.duration
  }

  /// Seconds from a chapter's start within which the playhead is still considered to be "at the start".
  /// Shared by rewind clamping and the previous-chapter button so they stay in lockstep.
  private static let chapterStartThreshold: TimeInterval = 3

  /// Whether the playhead is close enough to the current chapter's start that a backward action
  /// should step into the previous chapter rather than restart the current one.
  public var isNearChapterStart: Bool {
    guard let chapter = self.currentChapter else { return false }

    return self.currentTime < chapter.start + Self.chapterStartThreshold
  }

  public func getInterval(from proposedInterval: TimeInterval) -> TimeInterval {
    let interval =
      proposedInterval > 0
      ? self.getForwardInterval(from: proposedInterval)
      : self.getRewindInterval(from: proposedInterval)

    return interval
  }

  private func getRewindInterval(from proposedInterval: TimeInterval) -> TimeInterval {
    guard let chapter = self.currentChapter else { return proposedInterval }

    if self.currentTime + proposedInterval > chapter.start {
      return proposedInterval
    }

    if self.isNearChapterStart {
      return proposedInterval
    }

    return -(self.currentTime - chapter.start)
  }

  private func getForwardInterval(from proposedInterval: TimeInterval) -> TimeInterval {
    guard let chapter = self.currentChapter else { return proposedInterval }

    if self.currentTime + proposedInterval < chapter.end {
      return proposedInterval
    }

    if chapter.end < currentTime {
      return proposedInterval
    }

    return chapter.end - self.currentTime + 0.01
  }

  public func hasChapter(after chapter: PlayableChapter) -> Bool {
    return self.nextChapter(after: chapter) != nil
  }

  public func hasChapter(before chapter: PlayableChapter) -> Bool {
    return self.previousChapter(before: chapter) != nil
  }

  public func nextChapter(after chapter: PlayableChapter) -> PlayableChapter? {
    guard let position = self.position(of: chapter) else { return nil }

    let next = self.chapters.index(after: position)

    return next < self.chapters.endIndex ? self.chapters[next] : nil
  }

  public func previousChapter(before chapter: PlayableChapter) -> PlayableChapter? {
    guard
      let position = self.position(of: chapter),
      position > self.chapters.startIndex
    else { return nil }

    return self.chapters[self.chapters.index(before: position)]
  }

  /// Where `chapter` sits in `chapters`.
  ///
  /// `PlayableChapter.index` is display metadata produced by several sources (embedded chapter
  /// tracks, folder walks, media servers) and is not guaranteed to be 1-based, unique, or in step
  /// with this list, so it is never used as an array offset. A chapter that is not in the list
  /// (for example one captured before "reload chapters" rebuilt the item) is placed by the
  /// chapter that now covers its start time; a chapter outside this book's timeline has no position.
  private func position(of chapter: PlayableChapter) -> Int? {
    if let exact = self.chapters.firstIndex(of: chapter) {
      return exact
    }

    return self.chapters.firstIndex { chapter.start < $0.end && $0.start <= chapter.start }
  }
}

extension PlayableItem: Codable {
  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(self.title, forKey: .title)
    try container.encode(self.author, forKey: .author)
    try container.encode(self.chapters, forKey: .chapters)
    try container.encode(self.currentTime, forKey: .currentTime)
    try container.encode(self.duration, forKey: .duration)
    try container.encode(self.relativePath, forKey: .relativePath)
    try? container.encode(self.uuid, forKey: .uuid)
    try? container.encode(self.parentFolder, forKey: .parentFolder)
    try container.encode(self.percentCompleted, forKey: .percentCompleted)
    try? container.encode(self.lastPlayDate, forKey: .lastPlayDate)
    try container.encode(self.isFinished, forKey: .isFinished)
    try container.encode(self.isBoundBook, forKey: .isBoundBook)
  }

  public convenience init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      title: try values.decode(String.self, forKey: .title),
      author: try values.decode(String.self, forKey: .author),
      chapters: try values.decode([PlayableChapter].self, forKey: .chapters),
      currentTime: try values.decode(TimeInterval.self, forKey: .currentTime),
      duration: try values.decode(TimeInterval.self, forKey: .duration),
      relativePath: try values.decode(String.self, forKey: .relativePath),
      uuid: try values.decodeIfPresent(String.self, forKey: .uuid) ?? Constants.uuidPlaceholder,
      parentFolder: try? values.decode(String?.self, forKey: .parentFolder),
      percentCompleted: try values.decode(Double.self, forKey: .percentCompleted),
      lastPlayDate: try? values.decode(Date.self, forKey: .lastPlayDate),
      isFinished: try values.decode(Bool.self, forKey: .isFinished),
      isBoundBook: try values.decode(Bool.self, forKey: .isBoundBook)
    )
  }
}
