//
//  IntegrationConnectionFlowView.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 8/8/26.
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import SwiftUI

/// The redesigned add-server flow: one pushed screen per decision.
///
/// Address (root) → method chooser (only when there's another way than the password) →
/// password form. Quick Connect and SSO present modally from wherever they're started — they hand off
/// to an external authority and come back, which is what a modal says and a push doesn't.
///
/// Owns its `NavigationStack`, with the path living on the view model — the routing decision (what
/// Connect lands on) is view-model logic under test, and success/cancel clear the path there so no
/// pushed screen can outlive the flow. Presenters therefore must NOT wrap this in another stack.
struct IntegrationConnectionFlowView<VM: IntegrationConnectionViewModelProtocol>: View {
  @ObservedObject var viewModel: VM

  /// Which integration this flow signs into. Placeholders and defaults key off this, not off the
  /// display string — a renamed `integrationName` must never silently flip them.
  let kind: IntegrationKind

  let integrationName: String

  @State private var isLoading = false
  @State private var error: Error?

  /// In-flight connect/sign-in/alternative task, cancelled when the flow disappears so dismissing
  /// the sheet can't let a stale attempt persist a connection the user gave up on.
  @State private var actionTask: Task<Void, Never>?

  @EnvironmentObject var theme: ThemeViewModel
  @Environment(\.dismiss) private var dismiss

  private var isQuickConnectSheetPresented: Binding<Bool> {
    Binding(
      get: { viewModel.quickConnectStatus != nil },
      set: { if !$0 { viewModel.handleCancelAlternativeSignIn() } }
    )
  }

  var body: some View {
    NavigationStack(path: $viewModel.flowPath) {
      IntegrationAddressScreen(
        viewModel: viewModel,
        kind: kind,
        integrationName: integrationName,
        isLoading: isLoading,
        onConnect: onConnect
      )
      .navigationDestination(for: ConnectionFlowStep.self) { step in
        switch step {
        case .method:
          IntegrationMethodScreen(
            viewModel: viewModel,
            isLoading: isLoading,
            onShareSignIn: { id in run(showsOverlay: true) { try viewModel.handleShareSignInAction(id: id) } },
            onStartAlternative: onStartAlternativeSignIn
          )
        case .password:
          IntegrationPasswordScreen(
            viewModel: viewModel,
            isLoading: isLoading,
            onSignIn: onSignIn
          )
        case .headersDetail:
          IntegrationHeadersDetailScreen(headers: viewModel.form.customHeaders)
        }
      }
    }
    .tint(theme.linkColor)
    .errorAlert(error: $error)
    .sheet(isPresented: isQuickConnectSheetPresented) {
      IntegrationQuickConnectSheetView(
        status: viewModel.quickConnectStatus ?? .retrievingCode,
        serverUrl: viewModel.form.serverUrl,
        onCancel: { viewModel.handleCancelAlternativeSignIn() }
      )
      .environmentObject(theme)
    }
    .overlay {
      if isLoading {
        ProgressView()
          .tint(.white)
          .padding()
          .background(Color.black.opacity(0.9).clipShape(RoundedRectangle(cornerRadius: 10)))
      }
    }
    .onAppear {
      // This can run twice: opened from the player's alert, the sheet may appear, go away and appear again.
      // The first attempt is cancelled and leaves the step at `.reconnecting`, so the second one connects
      guard viewModel.signInFlow == .reconnecting else { return }

      run(showsOverlay: true) { try await viewModel.reconnect() }
    }
    .onDisappear {
      actionTask?.cancel()
      actionTask = nil
      isLoading = false
      viewModel.handleCancelAlternativeSignIn()
    }
  }

  // MARK: - Actions

  /// Runs `work` in the tracked task with the shared cancellation treatment: a cancelled attempt —
  /// whichever spelling it surfaces as — stays silent instead of popping an alert over its successor.
  private func run(showsOverlay: Bool, _ work: @escaping () async throws -> Void) {
    actionTask?.cancel()
    isLoading = showsOverlay
    actionTask = Task { @MainActor in
      // Not a cancelled one: by then the spinner is its successor's, or the flow is gone
      defer { if !Task.isCancelled { isLoading = false } }
      do {
        try await work()
        try Task.checkCancellation()
      } catch let error as URLError where error.code == .cancelled {
        return
      } catch is CancellationError {
        return
      } catch {
        self.error = error
      }
    }
  }

  private func onConnect() {
    run(showsOverlay: true) { try await viewModel.handleConnectAction() }
  }

  private func onSignIn() {
    run(showsOverlay: true) { try await viewModel.handleSignInAction() }
  }

  private func onStartAlternativeSignIn() {
    guard let method = viewModel.alternativeSignIn else { return }
    // OIDC's token exchange hides behind the system browser sheet, so the overlay covers it.
    // Quick Connect presents a sheet with its own progress UI — an overlay would stack spinners.
    let showsOverlay: Bool
    switch method {
    case .oidc: showsOverlay = true
    case .quickConnect: showsOverlay = false
    }
    run(showsOverlay: showsOverlay) { try await viewModel.handleStartAlternativeSignIn() }
  }
}

// MARK: - Screen 1 · Address

/// Server address as explicit fields — scheme, host (carrying any reverse-proxy subpath), port — plus
/// the custom headers, which are editable here and only here. Connect flows after the content as the
/// form's final section, like every action button in this flow.
struct IntegrationAddressScreen<VM: IntegrationConnectionViewModelProtocol>: View {
  @ObservedObject var viewModel: VM

  let kind: IntegrationKind
  let integrationName: String
  let isLoading: Bool
  var onConnect: () -> Void

  /// The fields, seeded from the form's URL so re-auth and edit-connection arrive prefilled. Written
  /// back as an assembled string only on Connect — the form stays the single source the services read.
  @State private var address: IntegrationServerAddress

  /// The port as typed. Kept as text so emptying the field is representable; parsed on change.
  @State private var portText: String

  /// The host field's display text: what the user typed, as its own state rather than a binding to
  /// the model's computed `hostField`. Two reasons. A focused `TextField` shows its live edit buffer
  /// and won't re-read a computed binding whose setter changed the value — so a decomposed paste kept
  /// displaying the full URL until focus left; a plain `@State` is something the field does refresh
  /// from immediately. And the model normalizes for assembly (subpath slashes, encoding, IPv6
  /// brackets), which must not be echoed into the field while typing — it deleted a just-typed `/`.
  @State private var hostText: String

  /// Whether the host field has focus. Typed text that carries a scheme or port is laid out across
  /// the fields when the field loses focus, not while it is being typed.
  @FocusState private var isHostFocused: Bool

  @EnvironmentObject var theme: ThemeViewModel
  @Environment(\.dismiss) private var dismiss

  init(
    viewModel: VM,
    kind: IntegrationKind,
    integrationName: String,
    isLoading: Bool,
    onConnect: @escaping () -> Void
  ) {
    self.viewModel = viewModel
    self.kind = kind
    self.integrationName = integrationName
    self.isLoading = isLoading
    self.onConnect = onConnect
    let parsed = IntegrationServerAddress(parsing: viewModel.form.serverUrl)
      ?? IntegrationServerAddress(scheme: .https, host: "")
    self._address = State(initialValue: parsed)
    self._portText = State(initialValue: parsed.port.map(String.init) ?? "")
    self._hostText = State(initialValue: parsed.hostField)
  }

  /// The usual port for this integration, shown as a placeholder example — never substituted.
  /// An empty field means no port, exactly as in a browser.
  private var usualPort: String {
    switch kind {
    case .jellyfin: return "8096"
    case .audiobookshelf: return "13378"
    }
  }

  private var hostPlaceholder: String {
    switch kind {
    case .jellyfin: return "jellyfin.example.com"
    case .audiobookshelf: return "audiobookshelf.example.com"
    }
  }

  var body: some View {
    Form {
        ThemedSection {
          Picker("", selection: $address.scheme) {
            // Protocol identifiers, not words — deliberately unlocalized.
            ForEach(IntegrationServerAddress.Scheme.allCases, id: \.self) {
              Text($0.rawValue).tag($0)
            }
          }
          .pickerStyle(.segmented)
          .accessibilityLabel(Text("integration_address_scheme_label".localized))

          HStack {
            Text("integration_address_host_label".localized)
              .foregroundStyle(theme.primaryColor)
            // The label rides INSIDE the component, scoped to the text field alone. Labelling the
            // compound from out here propagated "Host" into the clear button as well.
            ClearableTextField(
              hostPlaceholder,
              text: $hostText,
              accessibilityLabel: "integration_address_host_label".localized
            )
            .focused($isHostFocused)
            .multilineTextAlignment(.trailing)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onChange(of: hostText) { oldValue, newValue in
              // The model takes every edit, so the port row and the footer's URL stay current. The
              // field keeps the typed text and is rewritten only when the edit moved something into
              // another field — a URL's scheme and port, a `host:port`'s port — which
              // `applyHostField` reports by returning the remaining host + subpath. A paste, which
              // lands several characters at once, is rewritten right away; typed text when the field
              // loses focus. Rewriting while typing took a port's first digit: `host:8` became
              // `host` and port 8, and the rest of the port went into the host. Settles in one extra
              // pass: re-applying the rewritten value changes nothing.
              let port = address.port
              let display = address.applyHostField(newValue)
              if address.port != port {
                portText = address.port.map(String.init) ?? ""
              }
              if display != newValue, newValue.count > oldValue.count + 1 {
                hostText = display
              }
            }
            .onChange(of: isHostFocused) { _, isFocused in
              guard !isFocused else { return }
              let display = address.applyHostField(hostText)
              if display != hostText {
                hostText = display
              }
            }
          }

          HStack {
            Text("integration_address_port_label".localized)
              .foregroundStyle(theme.primaryColor)
            TextField(usualPort, text: $portText)
              .multilineTextAlignment(.trailing)
              .keyboardType(.numberPad)
              // Same association gap — and here the placeholder is a bare number, so an unlabelled
              // field announces as "8096", which is meaningless.
              .accessibilityLabel(Text("integration_address_port_label".localized))
              // A port that arrives through the host field is copied into this text by the host
              // field's handler, not by observing `address.port`: ordinary port typing (including an
              // invalid value mid-edit, which maps to nil) must never rewrite the user's text.
              .onChange(of: portText) { _, newValue in
                address.port = Int(newValue).flatMap { (1...65535).contains($0) ? $0 : nil }
              }
          }
        } header: {
          Text("integration_server_section_header".localized)
            .foregroundStyle(theme.secondaryColor)
        } footer: {
          // The assembled URL, so what Connect will actually dial is visible before tapping it —
          // the part that makes a split address field trustworthy.
          if let urlString = address.urlString {
            Text(verbatim: urlString)
              .foregroundStyle(theme.secondaryColor)
          }
        }

        IntegrationCustomHeadersSectionView(customHeaders: $viewModel.form.customHeaders)

        IntegrationFlowButtonsSection {
          PrimaryButton(text: "integration_connect_button".localized) {
            hideKeyboard()
            viewModel.form.serverUrl = address.urlString ?? ""
            onConnect()
          }
          .disabled(address.url == nil || isLoading)
        }
    }
    .scrollDismissesKeyboard(.immediately)
    .applyListStyle(with: theme, background: theme.systemBackgroundColor)
    .navigationTitle(integrationName)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        // Add Server gets a worded Cancel that also tears down the in-flight VM state; the
        // initial-connect and re-auth presentations get the X the old sheet wrappers injected —
        // the flow owns its NavigationStack now, so the affordance has to live here.
        if viewModel.isAddingServer {
          Button("cancel_button".localized) {
            viewModel.handleCancelAddServerAction()
            dismiss()
          }
          .foregroundStyle(theme.linkColor)
        } else {
          Button {
            dismiss()
          } label: {
            Image(systemName: "xmark")
              .foregroundStyle(theme.linkColor)
          }
          .accessibilityLabel(Text("cancel_button".localized))
        }
      }
    }
  }

}

// MARK: - Screen 2 · Method

/// "How do you want to sign in?" — rendered only when there's another way than the password. A sign-in this device
/// already has on the server is primary, or else the server's alternative; the password path, when the server accepts
/// one at all, is secondary.
struct IntegrationMethodScreen<VM: IntegrationConnectionViewModelProtocol>: View {
  @ObservedObject var viewModel: VM

  let isLoading: Bool
  var onShareSignIn: (String) -> Void
  var onStartAlternative: () -> Void

  @EnvironmentObject var theme: ThemeViewModel

  var body: some View {
    Form {
      // The server-reported name, under its own header — the address identifies the server in the
      // title, the name is a fact the server told us. Hidden when the admin never set one.
      if !viewModel.form.serverName.isEmpty {
        ThemedSection {
          Text(viewModel.form.serverName)
            .bpFont(.body)
            .foregroundStyle(theme.primaryColor)
        } header: {
          Text("integration_server_name_label".localized)
            .foregroundStyle(theme.secondaryColor)
        }
      }
      if !viewModel.form.customHeaders.isEmpty {
        ThemedSection {
          NavigationLink(value: ConnectionFlowStep.headersDetail) {
            HStack {
              Text("integration_custom_headers_title".localized)
                .foregroundStyle(theme.primaryColor)
              Spacer()
              Text("\(viewModel.form.customHeaders.count)")
                .foregroundStyle(theme.secondaryColor)
            }
          }
        }
      }
      IntegrationFlowButtonsSection {
        ForEach(viewModel.sharedSignIns) { server in
          PrimaryButton(
            text: String.localizedStringWithFormat("integration_continue_as_button".localized, server.userName)
          ) {
            onShareSignIn(server.id)
          }
          .disabled(isLoading)
        }
        if let alternativeTitle {
          if viewModel.sharedSignIns.isEmpty {
            PrimaryButton(text: alternativeTitle) {
              onStartAlternative()
            }
            .disabled(isLoading)
          } else {
            secondaryButton(alternativeTitle, action: onStartAlternative)
              .disabled(isLoading)
          }
        }
        if viewModel.supportsPasswordSignIn {
          secondaryButton("integration_password_signin_button".localized) {
            viewModel.flowPath.append(.password)
          }
        }
      }
    }
    .applyListStyle(with: theme, background: theme.systemBackgroundColor)
    .navigationTitle(navigationTitle)
    .navigationBarTitleDisplayMode(.inline)
  }

  /// The address, scheme stripped — it identifies which server this is, while the name the server
  /// reports is data about it, shown in the body. A title has no room for "https://".
  private var navigationTitle: String {
    guard let address = IntegrationServerAddress(parsing: viewModel.form.serverUrl) else {
      return viewModel.form.serverUrl
    }
    let port = address.port.map { ":\($0)" } ?? ""
    return address.host + port + address.path
  }

  private func secondaryButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title)
        .bpFont(.body)
        .frame(maxWidth: .infinity)
        .foregroundColor(theme.linkColor)
    }
  }

  private var alternativeTitle: String? {
    switch viewModel.alternativeSignIn {
    case .oidc(let buttonText):
      return buttonText ?? "integration_sso_button".localized
    case .quickConnect:
      return "integration_quick_connect_button".localized
    case nil:
      return nil
    }
  }
}

// MARK: - Screen 3 · Password

struct IntegrationPasswordScreen<VM: IntegrationConnectionViewModelProtocol>: View {
  @ObservedObject var viewModel: VM

  let isLoading: Bool
  var onSignIn: () -> Void

  @EnvironmentObject var theme: ThemeViewModel

  var body: some View {
    Form {
      // Typing is the only thing this screen does, so the username field always auto-focuses.
      IntegrationServerFoundView(
        username: $viewModel.form.username,
        password: $viewModel.form.password,
        autoFocusesUsername: true,
        onCommit: onSignIn
      )
      IntegrationFlowButtonsSection {
        PrimaryButton(text: "integration_sign_in_button".localized, action: onSignIn)
          .disabled(viewModel.form.username.isEmpty || viewModel.form.password.isEmpty || isLoading)
      }
    }
    .scrollDismissesKeyboard(.immediately)
    .applyListStyle(with: theme, background: theme.systemBackgroundColor)
    .navigationTitle("integration_sign_in_button".localized)
    .navigationBarTitleDisplayMode(.inline)
  }
}

// MARK: - Headers detail

/// Read-only view of the headers the connection carries. A pushed screen rather than an alert:
/// alerts don't scroll, truncate long values, and can't be copied — and these are frequently secrets,
/// which is the whole reason custom headers exist. Values render in full; nothing in a
/// `[String: String]` says which value is a credential, so any masking rule would be guesswork.
struct IntegrationHeadersDetailScreen: View {
  let headers: [CustomHeaderEntry]

  @EnvironmentObject var theme: ThemeViewModel

  var body: some View {
    Form {
      IntegrationHeadersReadOnlySection(headers: headers)
    }
    .applyListStyle(with: theme, background: theme.systemBackgroundColor)
    .navigationTitle("integration_custom_headers_title".localized)
    .navigationBarTitleDisplayMode(.inline)
  }
}

/// Read-only rendering of a connection's custom headers — shared by the flow's pushed detail and the
/// connection-details screen, whose editor is gone (edits happen on the flow's address screen).
struct IntegrationHeadersReadOnlySection: View {
  let headers: [CustomHeaderEntry]

  @EnvironmentObject var theme: ThemeViewModel

  var body: some View {
    if !headers.isEmpty {
      ThemedSection {
        ForEach(headers) { header in
          VStack(alignment: .leading, spacing: 4) {
            Text(header.key)
              .bpFont(.footnote)
              .foregroundStyle(theme.secondaryColor)
            Text(header.value)
              .bpFont(.body)
              .foregroundStyle(theme.primaryColor)
              .textSelection(.enabled)
          }
        }
      } header: {
        Text("integration_custom_headers_title".localized)
          .foregroundStyle(theme.secondaryColor)
      } footer: {
        Text("integration_headers_detail_footer".localized)
          .foregroundStyle(theme.secondaryColor)
      }
    }
  }
}

// MARK: - Shared chrome

/// Drops the keyboard by resigning whatever holds first-responder status.
///
/// Called before pushing off the address screen: if the keyboard rides through the push, popping back
/// can leave the bottom button behind it — keyboard safe-area avoidance doesn't reliably re-apply
/// after a pop. Dismissing before navigating sidesteps the glitch instead of fighting it. Scroll
/// drags also dismiss (`scrollDismissesKeyboard`); a Form-wide tap gesture was tried and reverted —
/// it stole taps from the buttons inside the list rows.
private func hideKeyboard() {
  UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

/// Hosts a screen's action buttons as the form's final section, flowing after the content rather
/// than pinned to the bottom edge — short screens (the method chooser) otherwise strand the buttons
/// across a gulf of empty space, and in-flow buttons ride the scroll view's native keyboard avoidance.
///
/// The buttons live in a section FOOTER, not in rows — the third shape this view has taken, each
/// retreating further from List's row machinery after a device finding:
/// - Buttons sharing one row fire *together* on a row tap (choosing "Username & Password" also
///   launched Quick Connect), and row-tap forwarding swallows direct hits.
/// - Rows are clipped to the section container's shape. Clear backgrounds and zero insets don't
///   escape it: the container's corner radius (large, on current list styling) shears the button's
///   own corners — square-cut tops on an otherwise rounded button.
/// Footers render outside the card container: never clipped, no row-tap semantics, plainly hit-tested.
struct IntegrationFlowButtonsSection<Content: View>: View {
  @ViewBuilder var content: Content

  var body: some View {
    Section {
      EmptyView()
    } footer: {
      VStack(spacing: Spacing.S) {
        content
      }
      .frame(maxWidth: .infinity)
      .listRowInsets(EdgeInsets())
    }
  }
}
