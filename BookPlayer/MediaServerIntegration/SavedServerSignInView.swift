//
//  SavedServerSignInView.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import SwiftUI

/// Signs in to a server the user saved on their BookPlayer account, from a book that streams
/// from it or from its row in Media Servers. The account has its address, username and the
/// custom headers (values only where synced), so mostly only the password is asked for: the server is reached behind
/// a spinner first, and the flow opens on the step that follows (the password, or the server's
/// own sign-in choice). A server that can't be reached opens on its address instead, with the
/// error, so the user can correct it.
///
/// A server with custom headers can't be reached without their values, which the account never
/// keeps: one screen asks for them along with the password, then connects and signs in.
struct SavedServerSignInView: View {
  let server: SavedIntegrationServer
  let kind: IntegrationKind
  let jellyfinService: JellyfinConnectionService
  let audiobookshelfService: AudiobookShelfConnectionService
  /// Called once the server is saved on this device, before the sheet dismisses
  var onSignedIn: () -> Void = {}

  /// The headers that arrive without their value (today, all of them)
  private var headersToAsk: Set<String> {
    Set(server.headers.filter { $0.value.isEmpty }.keys)
  }

  var body: some View {
    switch kind {
    case .jellyfin:
      SavedServerSignInFlow(
        kind: .jellyfin,
        integrationName: "Jellyfin",
        headersToAsk: headersToAsk,
        onSignedIn: {
          // Kept under the account's uuid, so it and the account name the same server
          if let uuid = server.uuid {
            jellyfinService.adoptUUID(uuid, hostId: server.hostId)
          }
          onSignedIn()
        }
      ) {
        let viewModel = JellyfinConnectionViewModel(connectionService: jellyfinService, mode: .addServer)
        viewModel.prefill(with: server)
        return viewModel
      }
    case .audiobookshelf:
      SavedServerSignInFlow(
        kind: .audiobookshelf,
        integrationName: "Audiobookshelf",
        headersToAsk: headersToAsk,
        onSignedIn: {
          // Kept under the account's uuid, so it and the account name the same server
          if let uuid = server.uuid {
            audiobookshelfService.adoptUUID(uuid, hostId: server.hostId)
          }
          onSignedIn()
        }
      ) {
        let viewModel = AudiobookShelfConnectionViewModel(connectionService: audiobookshelfService, mode: .addServer)
        viewModel.prefill(with: server)
        return viewModel
      }
    }
  }
}

private struct SavedServerSignInFlow<VM: IntegrationConnectionViewModelProtocol>: View {
  private enum Phase {
    /// The headers' values and the password, asked for before connecting
    case credentials
    case connecting
    /// The error is set when the server couldn't be reached
    case ready(Error?)
  }

  let kind: IntegrationKind
  let integrationName: String
  /// Asked for along with the password, by name
  let headersToAsk: Set<String>
  var onSignedIn: () -> Void

  @StateObject private var viewModel: VM
  @State private var phase: Phase
  @State private var isSigningIn = false
  @State private var error: Error?
  @State private var signInTask: Task<Void, Never>?

  @EnvironmentObject private var theme: ThemeViewModel
  @Environment(\.dismiss) private var dismiss

  init(
    kind: IntegrationKind,
    integrationName: String,
    headersToAsk: Set<String>,
    onSignedIn: @escaping () -> Void,
    makeViewModel: @escaping () -> VM
  ) {
    self.kind = kind
    self.integrationName = integrationName
    self.onSignedIn = onSignedIn
    self.headersToAsk = headersToAsk
    self._phase = State(initialValue: headersToAsk.isEmpty ? .connecting : .credentials)
    // An autoclosure: built once, not on every re-creation of this view
    self._viewModel = StateObject(wrappedValue: makeViewModel())
  }

  var body: some View {
    Group {
      switch phase {
      case .credentials:
        credentials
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

  /// The header values are all it takes: the password is only needed if the server signs in
  /// with one, and without it the flow opens on the password step (or on Quick Connect / SSO)
  private var canSignIn: Bool {
    !isSigningIn && viewModel.form.customHeaders.allSatisfy { $0.normalized != nil }
  }

  private var credentials: some View {
    NavigationStack {
      Form {
        ThemedSection {
          ForEach($viewModel.form.customHeaders) { $header in
            if headersToAsk.contains(header.key) {
              VStack(alignment: .leading, spacing: 4) {
                Text(header.key)
                  .bpFont(.footnote)
                  .foregroundStyle(theme.secondaryColor)
                SecureField("integration_custom_headers_value_placeholder".localized, text: $header.value)
                  .textInputAutocapitalization(.never)
                  .autocorrectionDisabled()
                  .accessibilityLabel(Text(header.key))
              }
            }
          }
        } header: {
          Text("integration_custom_headers_title".localized)
            .foregroundStyle(theme.secondaryColor)
        } footer: {
          Text("integration_saved_server_headers_footer".localized)
            .foregroundStyle(theme.secondaryColor)
        }

        IntegrationServerFoundView(
          username: $viewModel.form.username,
          password: $viewModel.form.password,
          // The header values come first
          autoFocusesUsername: false,
          onCommit: signIn
        )

        IntegrationFlowButtonsSection {
          PrimaryButton(text: "integration_sign_in_button".localized, action: signIn)
            .disabled(!canSignIn)
        }
      }
      .scrollDismissesKeyboard(.immediately)
      .applyListStyle(with: theme, background: theme.systemBackgroundColor)
      .navigationTitle(integrationName)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("cancel_button".localized) {
            signInTask?.cancel()
            viewModel.handleCancelAddServerAction()
            dismiss()
          }
          .foregroundStyle(theme.linkColor)
        }
      }
    }
    .errorAlert(error: $error)
    // Swiped away mid sign-in: the attempt goes with it, as the flow's own does
    .onDisappear { signInTask?.cancel() }
    .overlay {
      if isSigningIn {
        ProgressView()
          .tint(.white)
          .padding()
          .background(Color.black.opacity(0.9).clipShape(RoundedRectangle(cornerRadius: 10)))
      }
    }
  }

  /// Connects with the headers just typed, then signs in with the password. A server that
  /// offers another way in (Quick Connect, SSO) opens on that choice instead, and one that
  /// can't be reached on its address, with the error
  private func signIn() {
    guard canSignIn else { return }

    signInTask?.cancel()
    isSigningIn = true
    signInTask = Task { @MainActor in
      defer { isSigningIn = false }
      do {
        try await viewModel.handleConnectAction()
      } catch is CancellationError {
        return
      } catch let error as URLError where error.code == .cancelled {
        return
      } catch {
        phase = .ready(error)
        return
      }

      guard
        viewModel.flowPath == [.password],
        !viewModel.form.username.isEmpty,
        !viewModel.form.password.isEmpty
      else {
        phase = .ready(nil)
        return
      }

      do {
        try await viewModel.handleSignInAction()
      } catch is CancellationError {
        return
      } catch let error as URLError where error.code == .cancelled {
        return
      } catch {
        // A wrong password: stays here to try again
        self.error = error
      }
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
