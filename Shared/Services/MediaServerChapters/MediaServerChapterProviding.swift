//
//  MediaServerChapterProviding.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation

/// The list-refresh entry point `ListSyncRefreshService` drives. One method, so the refresh
/// service can be tested with a recording stub instead of providers, a keychain or a network.
public protocol MediaServerChapterRefreshing: AnyObject {
  /// Fill in the chapters of the media-server books at one library level (root when nil) that
  /// still have none. Gated to the sync entitlement inside.
  func refreshChapters(at relativePath: String?) async
}

/// Reads one provider's chapters for its items.
///
/// `Sendable` so the refresh can ask the providers concurrently: a slow server of one provider
/// delays nobody else's.
public protocol MediaServerChapterProviding: Sendable {
  /// The chapters each resource's server reports, keyed by providerId.
  ///
  /// The resources may span SEVERAL servers of the same provider, so each is resolved to its
  /// own connection and asked there — a batch is not one request. A resource no server here has,
  /// or whose server failed, is simply absent from the result. An empty
  /// list is NOT a statement that the server has no chapters, which is why the ingest only
  /// ever adds them.
  func chapters(for resources: [SimpleExternalResource]) async throws -> [String: [ChapterMetadata]]
}

extension MediaServerChapterProviding {
  /// A batch that never throws and never asks for nothing: a provider builds a connection
  /// service and reads the keychain even for an empty list, and one provider failing can't
  /// fail the refresh.
  func chaptersIgnoringFailures(for resources: [SimpleExternalResource]) async -> [String: [ChapterMetadata]] {
    guard !resources.isEmpty else { return [:] }

    return (try? await chapters(for: resources)) ?? [:]
  }

  /// Asks each server for its own books' chapters, `fetch` taking the server and its books'
  /// ids: a batch per server, with only the ones still missing. A server that fails (offline, an expired
  /// session) is left out, so it can't cost the other servers theirs.
  /// - Parameter candidates: the servers to ask for a book, given the one saved at its address, if any. That one
  ///   alone unless the provider says otherwise
  func chaptersByServer<C: IntegrationHostIdentifiable & Identifiable>(
    _ resources: [SimpleExternalResource],
    connections: [C],
    candidates: (C?) -> [C] = { $0.map { [$0] } ?? [] },
    fetch: (C, [String]) async throws -> [String: [ChapterMetadata]]
  ) async -> [String: [ChapterMetadata]] {
    let servers = resources.map { resource in
      let saved = IntegrationHostResolver.connection(for: resource.hostId, in: connections)
      return (resource.providerId, Set(candidates(saved).map(\.id)))
    }
    var chapters: [String: [ChapterMetadata]] = [:]

    for connection in connections {
      let ids = servers.filter { id, servers in servers.contains(connection.id) && chapters[id] == nil }.map(\.0)
      guard !ids.isEmpty, let serverChapters = try? await fetch(connection, ids) else { continue }

      chapters.merge(serverChapters) { _, new in new }
    }

    return chapters
  }
}

/// Stateless: the connection service is built per call rather than held.
///
/// Holding one would save a keychain read, but it is `@MainActor`-isolated and therefore not
/// `Sendable`, which the concurrent fan-out needs. The cost stays small anyway: the refresh only
/// reaches a provider for books that still have no chapters.
public struct JellyfinChapterProvider: MediaServerChapterProviding {
  public init() {}

  /// The import's own lookup, chapters included: it asks in batches, so a folder of hundreds of
  /// books can't overflow the URL.
  public func chapters(for resources: [SimpleExternalResource]) async throws -> [String: [ChapterMetadata]] {
    let service = JellyfinConnectionService()
    await service.setup()

    return await chaptersByServer(resources, connections: await service.connections) { connection, ids in
      await service.useConnection(
        try await JellyfinStreamLookup().reachable(connection, timeout: ExternalStreamLookupTimeout.playback)
      )

      return try await service.fetchItems(ids: ids).reduce(into: [:]) { $0[$1.id] = $1.chapters }
    }
  }
}

/// Same shape as `JellyfinChapterProvider`, including why it holds no connection service.
public struct AudiobookShelfChapterProvider: MediaServerChapterProviding {
  public init() {}

  /// `batch/get` returns expanded media, so the chapters are on the wire for every item.
  public func chapters(for resources: [SimpleExternalResource]) async throws -> [String: [ChapterMetadata]] {
    let service = AudiobookShelfConnectionService()
    await service.setup()
    let connections = await service.connections

    let own = Set(resources.compactMap { IntegrationHostResolver.connection(for: $0.hostId, in: connections)?.id })

    // A server answers with only the books it has
    return await chaptersByServer(resources, connections: connections, candidates: { connections.candidates(at: $0?.id) }) { connection, ids in
      await service.useConnection(connection)
      let fetch = Task<[String: [ChapterMetadata]], Never> { @MainActor in
        ((try? await service.fetchItems(ids: ids)) ?? []).reduce(into: [:]) { $0[$1.id] = $1.chapters }
      }
      defer { fetch.cancel() }

      // The library's refresh waits for this: not long for a server that may have none of them
      return own.contains(connection.id)
        ? await fetch.value
        : await AudiobookShelfSessions.value(of: fetch, within: ExternalStreamLookupTimeout.playback) ?? [:]
    }
  }
}
