//
//  ContinueWithPasskeyButton.swift
//  BookPlayer
//
//  Created by Claude on 1/10/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import SwiftUI

struct ContinueWithPasskeyButton: View {
  @EnvironmentObject private var theme: ThemeViewModel

  var action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: Spacing.S) {
        Image(systemName: "person.badge.key.fill")
        Text("passkey_continue_button".localized)
      }
      .bpFont(.body)
      /// The same row height as the sign-in buttons above it, so the three keep one rhythm, and a
      /// tap target over the 44 pt minimum. Grows with Dynamic Type
      .frame(maxWidth: .infinity, minHeight: 46)
      .contentShape(Rectangle())
      .foregroundColor(theme.linkColor)
    }
    .padding(.horizontal, Spacing.M)
  }
}

#Preview {
  ContinueWithPasskeyButton { }
    .environmentObject(ThemeViewModel())
}
