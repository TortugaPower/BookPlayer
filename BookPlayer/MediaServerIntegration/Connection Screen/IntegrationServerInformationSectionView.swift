//
//  IntegrationServerInformationSectionView.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 4/5/26.
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import SwiftUI

struct IntegrationServerInformationSectionView: View {
  let serverName: String
  let serverUrl: String
  /// Nil when its name can't be changed here
  var onRename: ((String) -> Void)?

  @EnvironmentObject var theme: ThemeViewModel

  @State private var isRenaming = false
  @State private var newName = ""

  var body: some View {
    ThemedSection {
      if let onRename {
        Button {
          newName = serverName
          isRenaming = true
        } label: {
          HStack {
            nameRow
            Image(systemName: "pencil")
              .foregroundStyle(theme.linkColor)
              .accessibilityHidden(true)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("rename_button".localized)
        .alert("rename_button".localized, isPresented: $isRenaming) {
          TextField("integration_server_name_label".localized, text: $newName)
          Button("cancel_button".localized, role: .cancel) {}
          Button("save_button".localized) { onRename(newName) }
            .disabled(["", serverName].contains(newName.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
      } else {
        nameRow
      }
      HStack {
        Text("integration_server_url_label".localized)
          .foregroundStyle(theme.secondaryColor)
        Spacer()
        Text(serverUrl)
      }
    } header: {
      Text("integration_section_server".localized)
        .foregroundStyle(theme.secondaryColor)
    }
  }

  private var nameRow: some View {
    HStack {
      Text("integration_server_name_label".localized)
        .foregroundStyle(theme.secondaryColor)
      Spacer()
      Text(serverName)
    }
  }
}
