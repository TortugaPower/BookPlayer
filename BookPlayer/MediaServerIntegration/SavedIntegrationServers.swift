//
//  SavedIntegrationServers.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Foundation

/// The media servers the user saved on the BookPlayer API from their other devices, read when
/// a book needs a server this device doesn't have: its details fill the connect form, and only
/// the password (or token) is left to type.
struct SavedIntegrationServers {
  private let provider: NetworkProvider<IntegrationServersAPI>

  init(client: NetworkClientProtocol = NetworkClient()) {
    self.provider = NetworkProvider(client: client)
  }

  /// Every saved server. An API without the route has none; any other failure throws, and
  /// must never read as "nothing saved"
  func all() async throws -> [SavedIntegrationServer] {
    do {
      let response: SavedIntegrationServersResponse = try await provider.request(.servers)
      // An entry under the legacy constant can't be told from another ABS server's: it's never
      // offered (the same server is on the account under its address once a fixed build saves it)
      return response.integrations.filter { $0.hostId != SavedIntegrationServer.legacyAudiobookShelfHostId }
    } catch BookPlayerError.routeNotFound {
      return []
    }
  }

  /// The saved server `host` names, or nil when there's none or it can't be read now: the
  /// caller then shows the usual empty form
  func server(for host: PlayableChapter.UnresolvedHost) async -> SavedIntegrationServer? {
    guard
      let hostId = host.hostId,
      let providerName = host.provider?.providerName
    else { return nil }

    do {
      let saved = try await all().filter { $0.providerName == providerName.rawValue }
      // Its own hostId first: an address match is the fallback, as in `IntegrationHostResolver`
      return saved.first { $0.hostId.caseInsensitiveCompare(hostId) == .orderedSame }
        ?? saved.first { $0.matches(hostId: hostId) }
    } catch {
      return nil
    }
  }
}

extension SavedIntegrationServer {
  /// The integration screen that signs in to it; nil for a provider this app doesn't know
  var integrationKind: IntegrationKind? {
    IntegrationKind(rawValue: providerName)
  }
}

extension ExternalResource.MediaServerProvider {
  /// The provider as `ExternalResource.providerName` stores it
  var providerName: ExternalResource.ProviderName {
    switch self {
    case .jellyfin: .jellyfin
    case .audiobookshelf: .audiobookshelf
    }
  }
}

extension IntegrationConnectionViewModelProtocol where FormVM == IntegrationConnectionFormViewModel {
  /// Fills the add-server form with a server saved on the API: everything but the secret and
  /// the header values that weren't synced
  func prefill(with server: SavedIntegrationServer) {
    form.setValues(
      url: server.formURL,
      serverName: "",
      userName: server.username ?? "",
      customHeaders: server.headers
    )
  }
}
