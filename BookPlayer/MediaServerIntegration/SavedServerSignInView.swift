//
//  SavedServerSignInView.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import SwiftUI

/// Signs in to a server the user saved on their BookPlayer account, from a book that streams
/// from it or from its row in Media Servers. The account has its address, username and
/// headers, so only the password is asked for: the server is reached behind a spinner first,
/// and the flow opens on the step that follows (the password, or the server's own sign-in
/// choice). A server that can't be reached opens on its address instead, with the error, so
/// the user can correct it.
struct SavedServerSignInView: View {
  let server: SavedIntegrationServer
  let kind: IntegrationKind
  let jellyfinService: JellyfinConnectionService
  let audiobookshelfService: AudiobookShelfConnectionService
  /// Called once the server is saved on this device, before the sheet dismisses
  var onSignedIn: () -> Void = {}

  var body: some View {
    switch kind {
    case .jellyfin:
      SavedServerSignInFlow(kind: .jellyfin, integrationName: "Jellyfin", onSignedIn: onSignedIn) {
        let viewModel = JellyfinConnectionViewModel(connectionService: jellyfinService, mode: .addServer)
        viewModel.prefill(with: server)
        return viewModel
      }
    case .audiobookshelf:
      SavedServerSignInFlow(kind: .audiobookshelf, integrationName: "Audiobookshelf", onSignedIn: onSignedIn) {
        let viewModel = AudiobookShelfConnectionViewModel(connectionService: audiobookshelfService, mode: .addServer)
        viewModel.prefill(with: server)
        return viewModel
      }
    }
  }
}

private struct SavedServerSignInFlow<VM: IntegrationConnectionViewModelProtocol>: View {
  private enum Phase {
    case connecting
    /// The error is set when the server couldn't be reached
    case ready(Error?)
  }

  let kind: IntegrationKind
  let integrationName: String
  var onSignedIn: () -> Void

  @StateObject private var viewModel: VM
  @State private var phase = Phase.connecting

  @EnvironmentObject private var theme: ThemeViewModel
  @Environment(\.dismiss) private var dismiss

  init(
    kind: IntegrationKind,
    integrationName: String,
    onSignedIn: @escaping () -> Void,
    makeViewModel: @escaping () -> VM
  ) {
    self.kind = kind
    self.integrationName = integrationName
    self.onSignedIn = onSignedIn
    // An autoclosure: built once, not on every re-creation of this view
    self._viewModel = StateObject(wrappedValue: makeViewModel())
  }

  var body: some View {
    Group {
      switch phase {
      case .connecting:
        connecting
      case .ready(let error):
        // Inserted with its path already set, so it opens on that step without pushing to it
        IntegrationConnectionFlowView(
          viewModel: viewModel,
          kind: kind,
          integrationName: integrationName,
          initialError: error
        )
      }
    }
    .environmentObject(theme)
    .onChange(of: viewModel.signInCompletedAt) { _, newValue in
      guard newValue != nil else { return }
      onSignedIn()
      dismiss()
    }
  }

  private var connecting: some View {
    NavigationStack {
      ProgressView()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.systemBackgroundColor)
        .navigationTitle(integrationName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("cancel_button".localized) {
              viewModel.handleCancelAddServerAction()
              dismiss()
            }
            .foregroundStyle(theme.linkColor)
          }
        }
    }
    .task {
      do {
        try await viewModel.handleConnectAction()
        phase = .ready(nil)
      } catch is CancellationError {
        // Closed while connecting
      } catch let error as URLError where error.code == .cancelled {
        // Closed while connecting
      } catch {
        phase = .ready(error)
      }
    }
  }
}
