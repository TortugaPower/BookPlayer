//
//  AccountManageProSectionView.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 2/8/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import SwiftUI

struct AccountManageProSectionView: View {
  let action: () async -> Void

  @EnvironmentObject private var theme: ThemeViewModel

  var body: some View {
    ThemedSection {
      Button {
        Task {
          await action()
        }
      } label: {
        Label {
          Text("manage_title")
            .bpFont(.body)
            .foregroundStyle(theme.primaryColor)
        } icon: {
          Image(systemName: "gearshape.2")
            .foregroundStyle(theme.linkColor)
        }
      }
    }
  }
}

#Preview {
  AccountManageProSectionView {}
    .environmentObject(ThemeViewModel())
}
