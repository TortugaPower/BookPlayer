//
//  BookmarksFileTransferable.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 5/10/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import SwiftUI

struct BookmarksFileTransferable: Transferable {
  static var transferRepresentation: some TransferRepresentation {
    DataRepresentation(exportedContentType: .text) { file in
      return file.parseBookmarksData()
    }
    .suggestedFileName { file in
      return "bookmarks_title".localized + " \(file.currentItem.title).txt"
    }
  }

  let currentItem: PlayableItem
  let bookmarks: [SimpleBookmark]

  /// Each bookmark's time in the book, then its chapter and the time inside it
  func parseBookmarksData() -> Data {
    var fileContents = ""

    for bookmark in bookmarks {
      fileContents += formattedTime(bookmark.time)

      if let (chapter, chapterTime) = currentItem.chapterPosition(ofBookmarkAt: bookmark.time) {
        fileContents += " – \(chapter.displayTitle) (\(formattedTime(chapterTime)))"
      }
      fileContents += "\n"
      if let note = bookmark.note, !note.isEmpty {
        fileContents += "\("note_title".localized): \(note)\n"
      }
      fileContents += "----\n"
    }

    return fileContents.data(using: .utf8)!
  }

  private func formattedTime(_ time: TimeInterval) -> String {
    TimeParser.formatTime(time, units: [.hour, .minute, .second])
  }
}

extension PlayableChapter {
  /// The chapter's name in the bookmarks list and in the file shared from it: its title, or "Chapter 2" without one
  var displayTitle: String {
    title.isEmpty
      ? String.localizedStringWithFormat("chapter_number_title".localized, index)
      : title
  }
}
