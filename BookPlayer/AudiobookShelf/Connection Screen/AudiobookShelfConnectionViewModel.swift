//
//  AudiobookShelfConnectionViewModel.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 11/14/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Combine
import SwiftUI

@MainActor
final class AudiobookShelfConnectionViewModel: IntegrationConnectionViewModelProtocol, BPLogger {
  let connectionService: AudiobookShelfConnectionService

  @Published var form: IntegrationConnectionFormViewModel
  @Published var viewMode: IntegrationViewMode = .regular
  @Published var signInFlow: SignInStep?
  @Published private(set) var signInCompletedAt: Date?
  @Published var isAddingServer: Bool = false

  /// What the validated server reported it supports. Probed in `handleConnectAction` rather than
  /// assumed: AudiobookShelf-the-product speaks OIDC, but an individual server only offers it once an
  /// admin has configured a provider, so a hardcoded `true` would show most users a button that
  /// cannot possibly work.
  @Published private(set) var capabilities = AudiobookShelfConnectionService.ServerCapabilities()

  @Published var flowPath: [ConnectionFlowStep] = []

  /// The connection a re-authentication started from, so a sign-in that lands on the same account at
  /// an edited URL updates that row instead of orphaning it. Left in place after success on purpose:
  /// the row it named was just replaced, so a stale value matches nothing.
  private var reauthConnectionID: String?

  var supportsPasswordSignIn: Bool { capabilities.supportsLocal }

  /// SSO over plaintext is simply not offered — no explanatory state. The refusal reason (the
  /// authorization code, PKCE verifier, and returned token all traverse the redirect chain,
  /// RFC 6749 §10.9) lives in `isPingedURLSecure`'s doc; the scheme control on the address screen
  /// makes the `http` choice visible enough to act on.
  var alternativeSignIn: AlternativeSignInState? {
    guard capabilities.supportsOIDC, isPingedURLSecure else { return nil }
    return .oidc(buttonText: capabilities.oidcButtonText)
  }

  /// SSO is refused over plaintext: the authorization code, the PKCE verifier and the returned token
  /// all traverse the redirect chain (RFC 6749 §10.9). Password sign-in over http stays the user's
  /// own call.
  private var isPingedURLSecure: Bool {
    guard let pingedURL, let scheme = URL(string: pingedURL)?.scheme else { return false }
    return scheme.lowercased() == "https"
  }

  private var disposeBag = Set<AnyCancellable>()

  /// When non-nil, the VM operates on this specific connection (read its data on init,
  /// route logout / custom-headers updates to its id) regardless of which connection is
  /// active in the service. Used by `MediaServersView`'s per-server info sheet so editing
  /// one server doesn't change the active connection.
  let targetConnectionId: String?

  /// The server this signs in to when it's one of the account's, not signed in to here yet
  private let offered: SyncedMediaServer?

  var connectionShown: SyncedMediaServer? {
    let id = targetConnectionId ?? connectionService.connection?.id
    return connectionService.connections.first { $0.id == id }.map(SyncedMediaServer.init)
  }

  /// URL captured at `handleConnectAction` time, after normalization and a successful
  /// `pingServer`. `handleSignInAction` uses this rather than `form.serverUrl` so that
  /// any edit the user makes to the form between Connect and Sign In can't redirect the
  /// credentials to a server we never validated. Mirrors Jellyfin's `pendingServer`.
  private var pingedURL: String?

  var servers: [IntegrationServerInfo] {
    connectionService.connections.map { data in
      IntegrationServerInfo(
        id: data.id,
        serverName: data.serverName,
        serverUrl: data.url.absoluteString,
        userName: data.userName
      )
    }
  }

  init(
    connectionService: AudiobookShelfConnectionService,
    mode: IntegrationViewMode = .regular,
    connectionId: String? = nil,
    offered: SyncedMediaServer? = nil
  ) {
    self.connectionService = connectionService
    // The active one stays the one its details are for: it can go while they're up, removed on another device, and
    // another server is the active one then
    self.targetConnectionId = connectionId ?? (mode == .viewDetails ? connectionService.connection?.id : nil)
    self.offered = offered
    self._viewMode = .init(initialValue: mode)
    let form = IntegrationConnectionFormViewModel()

    switch mode {
    case .addServer:
      // Dedicated Add Server flow: start clean, no pre-population from active connection. One of the account's
      // servers fills it in, and is checked by itself like a saved one, unless its proxy wants a header first.
      if let offered {
        form.setValues(
          url: offered.url.absoluteString,
          serverName: offered.name,
          userName: offered.username,
          customHeaders: Dictionary(offered.headerNames.map { ($0, "") }) { first, _ in first }
        )
      }
      let isReady = offered?.headerNames.isEmpty == true
      self._signInFlow = .init(initialValue: isReady ? .reconnecting : .enteringServerURL)
      self._isAddingServer = .init(initialValue: true)
    case .regular, .viewDetails:
      // If `connectionId` is provided, pull from that specific saved connection so this VM
      // can edit a non-active server. Otherwise fall back to whichever one is active.
      let data = connectionId.flatMap { id in
        connectionService.connections.first(where: { $0.id == id })
      } ?? connectionService.connection

      if let data {
        form.setValues(
          url: data.url.absoluteString,
          serverName: data.serverName,
          userName: data.userName,
          customHeaders: data.customHeaders
        )
        self._signInFlow = .init(initialValue: nil)
      } else {
        self._signInFlow = .init(initialValue: .enteringServerURL)
      }
    }

    self._form = .init(initialValue: form)
  }

  @MainActor
  func handleConnectAction() async throws {
    let normalizedURL = Self.normalizedServerURL(form.serverUrl)
    // Reflect the normalization back into the form so the user sees what we actually used.
    if normalizedURL != form.serverUrl {
      form.serverUrl = normalizedURL
    }
    let serverName = try await connectionService.pingServer(
      at: normalizedURL,
      customHeaders: form.customHeadersDictionary()
    )
    pingedURL = normalizedURL
    // Ask the server which sign-in methods it actually offers before showing the credentials step.
    // Non-throwing by design — an unavailable probe just means no SSO button.
    capabilities = await connectionService.fetchCapabilities(
      at: normalizedURL,
      customHeaders: form.customHeadersDictionary()
    )
    // A server that only offers SSO, reached over plaintext, has no usable sign-in method at all:
    // we refuse SSO over http, and the password form cannot authenticate. Routing anywhere would be
    // a silent dead-end — fail Connect instead, with the reason, while the user is still on the
    // address screen where the https toggle that fixes it lives.
    if !capabilities.supportsLocal, alternativeSignIn == nil, capabilities.supportsOIDC {
      throw IntegrationError.insecureTransport
    }
    signInFlow = .enteringCredentials
    flowPath = [stepAfterConnect]
    // It keeps the name it has: one of the account's, or a saved one signed in to again
    let saved = connectionService.connections.first { $0.id == reauthConnectionID }.map(SyncedMediaServer.init)
    form.serverName = offered?.givenName ?? saved?.givenName(at: form.serverUrl) ?? serverName
  }

  @MainActor
  func handleSignInAction() async throws {
    guard let serverUrl = pingedURL else {
      throw IntegrationError.urlMalformed(nil)
    }
    do {
      // ABS auth doesn't trim whitespace server-side, so iOS autocorrect inserting a trailing
      // space on the username is enough to silently reject otherwise-correct credentials.
      let username = form.username.trimmingCharacters(in: .whitespacesAndNewlines)
      let password = form.password.trimmingCharacters(in: .whitespacesAndNewlines)
      try await connectionService.signIn(
        username: username,
        password: password,
        serverUrl: serverUrl,
        serverName: form.serverName,
        customHeaders: form.customHeadersDictionary(),
        replacingID: reauthConnectionID
      )

      // Drop the captured URL only once the connection is persisted. Clearing it on every
      // exit (an unconditional `defer`) stranded the user after a wrong password: the sheet
      // stays on the credentials step, so the retry hit the `guard` above and threw
      // `urlMalformed(nil)` instead of re-attempting sign-in. Keeping it across a failure
      // preserves the safety property — credentials still only go to the pinged URL, and a
      // form edit in between still can't redirect them.
      pingedURL = nil
      capabilities = .init()
      isAddingServer = false

      if let data = connectionService.connection {
        form.setValues(
          url: data.url.absoluteString,
          serverName: data.serverName,
          userName: data.userName,
          customHeaders: data.customHeaders
        )
      }
      signInFlow = nil
      flowPath = []
      signInCompletedAt = Date()
    } catch let error as IntegrationError {
      throw error
    } catch {
      throw error
    }
  }

  @MainActor
  func prepareReauth() {
    let data = targetConnectionId.flatMap { id in
      connectionService.connections.first(where: { $0.id == id })
    } ?? connectionService.connection

    if let data {
      reauthConnectionID = data.id
      form.setValues(
        url: data.url.absoluteString,
        serverName: data.serverName,
        userName: data.userName,
        customHeaders: data.customHeaders
      )
    }
    // Anything captured for a previous attempt is stale now.
    pingedURL = nil
    capabilities = .init()
    // Without a saved server there's no address to go on from
    signInFlow = data == nil ? .enteringServerURL : .reconnecting
    flowPath = []
  }

  /// Normalize the user-typed server URL before we send a request:
  ///   - Trim whitespace.
  ///   - Prepend `https://` if no scheme is present, so `URL(string:)` parses it as an absolute
  ///     URL rather than a relative path. Without this, "abs.example.com" becomes a URL with
  ///     a nil host and the eventual /ping POST fails with an opaque URLError.
  static func normalizedServerURL(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return trimmed }
    let lowered = trimmed.lowercased()
    if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") {
      return trimmed
    }
    return "https://" + trimmed
  }

  @MainActor
  func handleRenameAction(_ name: String) {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, let id = targetConnectionId ?? connectionService.connection?.id else { return }
    connectionService.renameConnection(id: id, to: name)
  }

  @MainActor
  func handleSignOutAction() {
    // If this VM was scoped to a specific connection, route the deletion there.
    // Otherwise act on the active one (the cog → Connection Details flow).
    if let targetId = targetConnectionId {
      connectionService.deleteConnection(id: targetId)
    } else {
      connectionService.deleteConnection()
    }
    form = IntegrationConnectionFormViewModel()
    // Signing out never redraws a sign-in form in place — the presenting details screen dismisses,
    // and reconnecting happens through Add Server.
    signInFlow = nil
    flowPath = []
    if let data = connectionService.connection {
      form.setValues(
        url: data.url.absoluteString,
        serverName: data.serverName,
        userName: data.userName,
        customHeaders: data.customHeaders
      )
    }
  }

  func handleSignOutAction(id: String) {
    connectionService.deleteConnection(id: id)
    if connectionService.connections.isEmpty {
      form = IntegrationConnectionFormViewModel()
      // Same rule as above: no in-place redraw; the presenter dismisses.
      signInFlow = nil
      flowPath = []
    } else if let data = connectionService.connection {
      form.setValues(
        url: data.url.absoluteString,
        serverName: data.serverName,
        userName: data.userName,
        customHeaders: data.customHeaders
      )
    }
  }

  func handleActivateAction(id: String) {
    connectionService.activateConnection(id: id)
    if let data = connectionService.connection {
      form.setValues(
        url: data.url.absoluteString,
        serverName: data.serverName,
        userName: data.userName,
        customHeaders: data.customHeaders
      )
    }
  }

  func handleAddServerAction() {
    isAddingServer = true
    signInFlow = .enteringServerURL
    flowPath = []
    form = IntegrationConnectionFormViewModel()
  }

  func handleCancelAddServerAction() {
    isAddingServer = false
    signInFlow = nil
    flowPath = []
    // Drop any URL captured from a half-finished Connect → Sign In flow so a stale
    // value can't get reused by a later sign-in attempt.
    pingedURL = nil
    capabilities = .init()
    if let data = connectionService.connection {
      form.setValues(
        url: data.url.absoluteString,
        serverName: data.serverName,
        userName: data.userName,
        customHeaders: data.customHeaders
      )
    }
  }


  // MARK: - SSO (OpenID Connect)

  /// Starts the native ABS OpenID Connect flow against the validated `pingedURL`, then
  /// transitions form/state to match a successful password sign-in. The system web-auth sheet
  /// drives the IdP handshake; on user cancellation the service throws `CancellationError`,
  /// which the shared view swallows.
  @MainActor
  func handleStartAlternativeSignIn() async throws {
    guard let serverUrl = pingedURL else {
      throw IntegrationError.urlMalformed(nil)
    }
    try await connectionService.signInWithOIDC(
      serverUrl: serverUrl,
      serverName: form.serverName,
      customHeaders: form.customHeadersDictionary(),
      replacingID: reauthConnectionID
    )
    // Only drop the validated URL once sign-in succeeded.
    pingedURL = nil
    capabilities = .init()
    isAddingServer = false
    if let data = connectionService.connection {
      form.setValues(
        url: data.url.absoluteString,
        serverName: data.serverName,
        userName: data.userName,
        customHeaders: data.customHeaders
      )
    }
    signInFlow = nil
    flowPath = []
    signInCompletedAt = Date()
  }
}
