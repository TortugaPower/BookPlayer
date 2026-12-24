//
//  BookmarksView.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 4/10/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import SwiftUI

/// The current book's bookmarks. Whatever shows it (a sheet, the panel beside the player)
/// provides the navigation stack and the way out
struct BookmarksView: View {
  @AppStorage(Constants.UserDefaults.isAutomaticBookmarksSectionCollapsed)
  private var isAutomaticBookmarksSectionCollapsed: Bool = false
  @AppStorage(Constants.UserDefaults.bookmarksChapterContextEnabled)
  private var prefersChapterContext: Bool = false
  @StateObject private var model: Self.Model
  @StateObject private var theme = ThemeViewModel()

  @State private var showingNoteAlert: SimpleBookmark?
  @State private var bookmarkToDelete: SimpleBookmark?
  @State private var noteText: String = ""

  /// Called after a bookmark is picked, e.g. to close the sheet the list is in
  private let onSelect: () -> Void

  var deleteAlertTitle: String {
    if let bookmarkToDelete {
      return String(format: "delete_single_item_title".localized, TimeParser.formatTime(bookmarkToDelete.time))
    } else {
      return "delete_single_item_title".localized
    }
  }

  init(onSelect: @escaping () -> Void = {}, initModel: @escaping () -> Self.Model) {
    self.onSelect = onSelect
    self._model = .init(wrappedValue: initModel())
  }

  var body: some View {
    List {
      // Automatic bookmarks section
      Section(
        isExpanded: $isAutomaticBookmarksSectionCollapsed,
        content: {
          ForEach(model.automaticBookmarks) { bookmark in
            bookmarkRow(bookmark)
          }
        },
        header: {
          Text("bookmark_type_automatic_title")
            .foregroundStyle(theme.primaryColor)
        }
      )

      // User bookmarks section
      ThemedSection {
        ForEach(model.userBookmarks) { bookmark in
          bookmarkRow(bookmark)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
              Button(role: .destructive) {
                bookmarkToDelete = bookmark
              } label: {
                Image(systemName: "trash")
              }
              .tint(.red)
              .accessibilityLabel("delete_button")

              Button {
                noteText = bookmark.note ?? ""
                showingNoteAlert = bookmark
              } label: {
                Image(systemName: "pencil")
              }
              .accessibilityLabel("bookmark_note_edit_title")
            }
            .macContextMenu {
              Button {
                noteText = bookmark.note ?? ""
                showingNoteAlert = bookmark
              } label: {
                Label("bookmark_note_edit_title", systemImage: "pencil")
              }

              Button(role: .destructive) {
                bookmarkToDelete = bookmark
              } label: {
                Label("delete_button", systemImage: "trash")
              }
            }
        }
      } header: {
        Text("bookmark_type_user_title")
          .foregroundStyle(theme.primaryColor)
      }
    }
    .environmentObject(theme)
    .listStyle(.sidebar)
    .applyListStyle(with: theme, background: theme.systemBackgroundColor)
    .navigationTitle("bookmarks_title")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItemGroup(placement: .primaryAction) {
        if let currentItem = model.currentItem {
          Menu {
            Toggle("settings_chaptercontext_title", isOn: $prefersChapterContext)
          } label: {
            Label("more_title", systemImage: "ellipsis")
              .foregroundStyle(theme.linkColor)
          }

          ShareLink(
            item: BookmarksFileTransferable(
              currentItem: currentItem,
              bookmarks: model.userBookmarks,
              prefersChapterContext: prefersChapterContext
            ),
            preview: SharePreview(
              "bookmarks_title".localized + " \(currentItem.title).txt",
              image: Image(systemName: "bookmark")
            )
          ) {
            Image(systemName: "square.and.arrow.up")
              .foregroundStyle(theme.linkColor)
          }
        }
      }
    }
    .alert(
      "bookmark_note_action_title",
      isPresented: Binding(
        get: { showingNoteAlert != nil },
        set: { if !$0 { showingNoteAlert = nil; noteText = "" } }
      ),
      presenting: showingNoteAlert
    ) { bookmark in
      TextField("note_title", text: $noteText)
      Button("cancel_button", role: .cancel) {}
      Button("ok_button") {
        model.addNote(noteText, bookmark: bookmark)
      }
    }
    .alert(
      "",
      isPresented: Binding(
        get: { bookmarkToDelete != nil },
        set: { if !$0 { bookmarkToDelete = nil } }
      ),
      presenting: bookmarkToDelete
    ) { bookmark in
      Button("cancel_button", role: .cancel) {}
      Button("delete_button", role: .destructive) {
        model.deleteBookmark(bookmark)
      }
    } message: { bookmark in
      Text(String(format: "delete_single_item_title".localized, formattedTime(for: bookmark)))
    }
  }

  private func formattedTime(for bookmark: SimpleBookmark) -> String {
    TimeParser.formatTime(
      model.currentItem?.timeInContext(prefersChapterContext, at: bookmark.time) ?? bookmark.time
    )
  }

  @ViewBuilder
  private func bookmarkRow(_ bookmark: SimpleBookmark) -> some View {
    Button {
      model.handleBookmarkSelected(bookmark)
      onSelect()
    } label: {
      HStack(spacing: Spacing.S2) {
        Text(formattedTime(for: bookmark))
          .frame(minWidth: 61)
          .bpFont(.caption)
          .foregroundStyle(theme.secondaryColor)

        VStack(alignment: .leading) {
          if let note = bookmark.note {
            Text(note)
              .bpFont(.body)
              .foregroundStyle(theme.primaryColor)
          }

          if prefersChapterContext, let chapter = model.currentItem?.getChapter(at: bookmark.time) {
            Text(chapter.title)
              .bpFont(.caption)
              .foregroundStyle(theme.secondaryColor)
          }
        }

        Spacer()

        if let imageName = bookmark.getImageNameForType() {
          Image(systemName: imageName)
            .foregroundStyle(theme.secondaryColor)
        }
      }
    }
    .listRowBackground(theme.secondarySystemBackgroundColor)
  }
}

extension BookmarksView {
  @MainActor
  class Model: ObservableObject {
    @Published var automaticBookmarks = [SimpleBookmark]()
    @Published var userBookmarks = [SimpleBookmark]()
    @Published var currentItem: PlayableItem?

    init(
      automaticBookmarks: [SimpleBookmark] = [],
      userBookmarks: [SimpleBookmark] = [],
      currentItem: PlayableItem? = nil
    ) {
      self.automaticBookmarks = automaticBookmarks
      self.userBookmarks = userBookmarks
      self.currentItem = currentItem
    }

    func handleBookmarkSelected(_ bookmark: SimpleBookmark) {}
    func deleteBookmark(_ bookmark: SimpleBookmark) {}
    func addNote(_ note: String, bookmark: SimpleBookmark) {}
  }
}

#Preview {
  @Previewable var bookmark1 = SimpleBookmark(
    time: 123.45,
    note: "Important scene",
    type: .user,
    relativePath: "book1.m4b",
    uuid: UUID().uuidString
  )

  @Previewable var bookmark2 = SimpleBookmark(
    time: 456.78,
    note: nil,
    type: .user,
    relativePath: "book1.m4b",
    uuid: UUID().uuidString
  )

  @Previewable var automaticBookmark = SimpleBookmark(
    time: 789.12,
    note: "bookmark_automatic_play_title".localized,
    type: .play,
    relativePath: "book1.m4b",
    uuid: UUID().uuidString
  )

  BookmarksView {
    .init(
      automaticBookmarks: [automaticBookmark],
      userBookmarks: [bookmark1, bookmark2]
    )
  }
}
