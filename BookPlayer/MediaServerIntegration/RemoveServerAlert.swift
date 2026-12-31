//
//  RemoveServerAlert.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import SwiftUI

extension View {
  /// Asks before `server` is removed, from the account's other devices too when that's what happens
  func removeServerAlert(_ server: Binding<SyncedMediaServer?>, onRemove: @escaping (SyncedMediaServer) -> Void) -> some View {
    modifier(RemoveServerAlert(server: server, onRemove: onRemove))
  }
}

private struct RemoveServerAlert: ViewModifier {
  @Binding var server: SyncedMediaServer?
  let onRemove: (SyncedMediaServer) -> Void

  @Environment(\.syncedMediaServers) private var syncedServers

  private var name: String { server.map { syncedServers?.address(of: $0) ?? $0.title } ?? "" }

  func body(content: Content) -> some View {
    content.alert(
      String(format: "media_servers_remove_title".localized, name),
      isPresented: Binding(get: { server != nil }, set: { if !$0 { server = nil } }),
      presenting: server
    ) { server in
      Button("cancel_button".localized, role: .cancel) {}
      Button("media_servers_remove_button".localized, role: .destructive) { onRemove(server) }
    } message: { server in
      if let message = message(for: server) {
        Text(message)
      }
    }
  }

  private func message(for server: SyncedMediaServer) -> String? {
    let everywhere = syncedServers?.removesEverywhere(server) == true
    if syncedServers?.hasAnotherAddress(server) == true {
      return everywhere ? "media_servers_remove_message_other_address".localized : nil
    }
    return everywhere ? "media_servers_remove_message_everywhere".localized : "media_servers_remove_message".localized
  }
}
