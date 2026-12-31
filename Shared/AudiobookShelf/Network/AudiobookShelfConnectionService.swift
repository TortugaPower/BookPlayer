//
//  AudiobookShelfConnectionService.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 14/11/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import Foundation

@MainActor
@Observable
public class AudiobookShelfConnectionService: BPLogger {
  /// `nonisolated` so the `nonisolated init` below can read it without crossing isolation.
  private nonisolated static let activeConnectionIDKey = "audiobookshelf_active_connection_id"

  /// Keychain persistence, de-duplication and active-selection bookkeeping, shared with Jellyfin.
  /// Reads below forward into it so views keep observing through this service.
  private let store: IntegrationConnectionStore<AudiobookShelfConnectionData>

  public var connections: [AudiobookShelfConnectionData] { store.connections }
  /// The server this instance was pinned to with ``useConnection(_:)``: it overrides the UI's
  /// active selection for the rest of the instance's life (there is no unpin).
  private var manualConnection: AudiobookShelfConnectionData?
  public var connection: AudiobookShelfConnectionData? {
    if let manualConnection { return manualConnection }
    return store.active
  }

  /// Pins `connection` for the rest of this instance's life. Only for the per-call instances
  /// BookPlayerKit builds to reach one specific server (progress pushes, chapter lookups);
  /// `internal` so the app's shared instance, which the UI reads, can't be redirected. ABS
  /// clients are stateless, so no rebuild is needed.
  func useConnection(_ connection: AudiobookShelfConnectionData) {
    manualConnection = connection
  }
  private let urlSession: URLSession

  /// Redirect-aware HTTP client for the OIDC handshake. Separate from `urlSession` because the
  /// handshake needs a client that can decline redirects *and* share one cookie jar across its two
  /// server calls — see ``AudiobookShelfOIDCFlow``.
  private nonisolated let httpClient: IntegrationHTTPClient
#if !os(watchOS)
  /// `nonisolated` (not `nonisolated(unsafe)`) because `WebAuthenticating` is `Sendable`: the compiler
  /// checks that holding one here is safe, instead of the safety resting on a comment that a future
  /// edit could invalidate. Browser-based SSO is iOS-only — the watch never signs in by itself.
  private nonisolated let webAuthenticator: WebAuthenticating
#endif

  /// The JWT sessions of every saved connection, shared by the whole process: see
  /// ``AudiobookShelfSessions``
  private let sessions: AudiobookShelfSessions

  public var activeConnectionID: String? { store.activeConnectionID }

  /// Remembers the sort of each list. Injected by the app; without it, lists start with the last one picked
  @ObservationIgnored public weak var sortStore: MediaServerSortStoring?

  /// Tells the account's other devices. Injected by the app: the copies made for one call have none
  @ObservationIgnored public weak var sharing: MediaServerSharing?

#if os(watchOS)
  public nonisolated init(
    keychainService: KeychainServiceProtocol = KeychainService(),
    httpClient: IntegrationHTTPClient = IntegrationURLSessionClient(),
    sessions: AudiobookShelfSessions = .shared,
    defaults: UserDefaults = .standard
  ) {
    self.store = IntegrationConnectionStore(
      keychainKey: .audiobookshelfConnection,
      activeIDDefaultsKey: Self.activeConnectionIDKey,
      keychain: keychainService,
      defaults: defaults
    )
    self.httpClient = httpClient
    self.sessions = sessions
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 15
    self.urlSession = URLSession(configuration: configuration)
  }
#else
  public nonisolated init(
    keychainService: KeychainServiceProtocol = KeychainService(),
    httpClient: IntegrationHTTPClient = IntegrationURLSessionClient(),
    webAuthenticator: WebAuthenticating = WebAuthenticationSession(),
    sessions: AudiobookShelfSessions = .shared,
    defaults: UserDefaults = .standard
  ) {
    self.store = IntegrationConnectionStore(
      keychainKey: .audiobookshelfConnection,
      activeIDDefaultsKey: Self.activeConnectionIDKey,
      keychain: keychainService,
      defaults: defaults
    )
    self.httpClient = httpClient
    self.sessions = sessions
    self.webAuthenticator = webAuthenticator
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 15
    self.urlSession = URLSession(configuration: configuration)
  }
#endif

  public func setup() {
    store.reload()
  }

  /// Pings the server to verify it exists and returns the server version
  public func pingServer(
    at absolutePath: String,
    customHeaders: [String: String] = [:]
  ) async throws -> String {
    guard let url = URL(string: absolutePath) else {
      throw IntegrationError.urlMalformed(nil)
    }

    // Use the public /ping endpoint which doesn't require authentication
    let pingURL = url.appendingPathComponent("ping")
    var request = URLRequest(url: pingURL)
    request.httpMethod = "GET"
    request.timeoutInterval = 10
    applyCustomHeaders(to: &request, headers: customHeaders)

    // Goes through the injected client, like the rest of the connect/auth path, so the whole
    // Connect → capabilities → sign-in sequence can be driven in tests without a server.
    let (data, httpResponse) = try await httpClient.data(for: request)

    // `pingServer` is an unauthenticated probe (typically for Add Server). Do NOT route
    // its non-2xx responses through `validateAuthenticatedResponse`, which would mis-throw
    // `.sessionExpired(serverName: <some-other-saved-server>)` and push the user toward
    // re-authenticating an unrelated connection.
    guard (200...299).contains(httpResponse.statusCode) else {
      throw IntegrationError.unexpectedResponse(code: httpResponse.statusCode)
    }

    // Try to parse server info - /ping returns a simple success message
    // Return the server URL as the "name" since /ping doesn't return version info
    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let success = json["success"] as? Bool, success
    {
      // Return a friendly server name based on the URL
      let host = url.host ?? "Audiobookshelf Server"
      return host
    }

    return "Unknown"
  }

  /// What a server told us it can do, so the UI only offers sign-in methods that can actually work.
  public struct ServerCapabilities: Equatable {
    public init(supportsOIDC: Bool = false, oidcButtonText: String? = nil, supportsLocal: Bool = true) {
      self.supportsOIDC = supportsOIDC
      self.oidcButtonText = oidcButtonText
      self.supportsLocal = supportsLocal
    }
    public var supportsOIDC: Bool = false
    /// The provider button label ABS's own web UI shows, e.g. "Login with OpenId". Preferring the
    /// server's wording means a user sees the same label here as in the browser.
    public var oidcButtonText: String?
    /// Whether the server accepts username/password sign-in at all. ABS admins can disable local
    /// auth outright (SSO-only servers), and `authMethods` then omits `"local"` — a case the probe
    /// used to ignore, leaving those users a password form that cannot possibly work. Defaults to
    /// `true` because that is the failure-safe direction: when the probe can't answer, offering a
    /// password form that might work beats hiding the only sign-in path a server may have.
    public var supportsLocal: Bool = true
  }

  /// Best-effort capability probe against `/status`.
  ///
  /// Deliberately non-throwing: a server that doesn't answer `/status`, or answers something we don't
  /// recognise, simply isn't offered SSO — the safe default. Failing the whole connect step over a
  /// capability probe would block password sign-in for no good reason.
  public func fetchCapabilities(
    at absolutePath: String,
    customHeaders: [String: String] = [:]
  ) async -> ServerCapabilities {
    guard let url = URL(string: absolutePath)?.appendingPathComponent("status") else {
      return ServerCapabilities()
    }

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.timeoutInterval = 10
    applyCustomHeaders(to: &request, headers: customHeaders)

    guard
      let (data, http) = try? await httpClient.data(for: request),
      (200...299).contains(http.statusCode),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else {
      return ServerCapabilities()
    }

    let methods = (json["authMethods"] as? [String]) ?? []
    let buttonText = (json["authFormData"] as? [String: Any])?["authOpenIDButtonText"] as? String

    return ServerCapabilities(
      supportsOIDC: methods.contains("openid"),
      oidcButtonText: buttonText?.isEmpty == false ? buttonText : nil,
      // An absent or empty `authMethods` means the server predates the field or answered something
      // unexpected — treat local auth as available rather than locking the user out of the form.
      supportsLocal: methods.isEmpty || methods.contains("local")
    )
  }

  /// Sign into the server and store the connection data
  public func signIn(
    username: String,
    password: String,
    serverUrl: String,
    serverName: String,
    customHeaders: [String: String] = [:],
    replacingID: String? = nil
  ) async throws {
    guard let url = URL(string: serverUrl) else {
      throw IntegrationError.urlMalformed(nil)
    }

    let loginURL = url.appendingPathComponent("login")
    var request = URLRequest(url: loginURL)
    request.httpMethod = "POST"
    applyCustomHeaders(to: &request, headers: customHeaders)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    // The refresh token in the body rather than a cookie: how ABS (2.26.0+) serves mobile apps
    request.setValue("true", forHTTPHeaderField: "x-return-tokens")

    let credentials = ["username": username, "password": password]
    request.httpBody = try JSONSerialization.data(withJSONObject: credentials)

    // Through the injected client, like the OIDC exchange — the one path that still used the
    // service's private URLSession couldn't be exercised by tests at all, which is how the
    // moved-server re-auth behavior went unpinned.
    let (data, httpResponse) = try await httpClient.data(for: request)
    // Bail out before persisting if the caller cancelled while the auth round-trip was
    // in flight (e.g. the user swiped the sheet down). Otherwise the cancelled sign-in
    // still ends up saved.
    try Task.checkCancellation()

    guard (200...299).contains(httpResponse.statusCode) else {
      if httpResponse.statusCode == 401 {
        throw URLError(.userAuthenticationRequired)
      }
      throw IntegrationError.unexpectedResponse(code: httpResponse.statusCode)
    }

    // Parse response. ABS 3.0.0 answers with `accessToken` + `refreshToken` only, older servers
    // with the legacy `token` too (or only, before 2.26.0)
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let user = json["user"] as? [String: Any],
      let tokens = AudiobookShelfSignInTokens(user: user),
      let userID = user["id"] as? String
    else {
      throw IntegrationError.unexpectedResponse(code: nil)
    }

    await persist(
      url: url,
      serverName: serverName,
      userID: userID,
      userName: username,
      apiToken: tokens.accessToken,
      refreshToken: tokens.refreshToken,
      customHeaders: customHeaders,
      replacingID: replacingID
    )
  }

  /// Saves a freshly authenticated connection, whatever the sign-in method was.
  ///
  /// The store handles de-duplication on canonical-url + userID (so trailing-slash, port and
  /// scheme-case variants of one logical server don't accumulate) and carries the existing `id` +
  /// `selectedLibraryId` forward on re-auth, so the user resumes in the same library context with
  /// the same outbound references instead of getting a fresh record. Revoking a replaced token is
  /// the integration-specific part, so it stays here.
  private func persist(
    url: URL,
    serverName: String,
    userID: String,
    userName: String,
    apiToken: String,
    refreshToken: String?,
    customHeaders: [String: String],
    replacingID: String? = nil
  ) async {
    let result = store.upsert(url: url, userID: userID, replacingID: replacingID) { existing in
      AudiobookShelfConnectionData(
        id: existing?.id ?? UUID().uuidString,
        // AudiobookShelf has no per-instance id, so the server's address is its identity
        // (`stableHostId` falls back to the canonical URL key). Never read the login response's
        // `serverSettings.id`: it's the constant "server-settings" on every server, and storing
        // it made every book resolve to whichever ABS server was saved first.
        serverId: nil,
        url: url,
        serverName: existing?.name(orElse: serverName) ?? serverName,
        userID: userID,
        userName: userName,
        apiToken: apiToken,
        selectedLibraryId: existing?.selectedLibraryId,
        customHeaders: customHeaders
      )
    }

    sharing?.didSave(result.saved)

    // The sign-in's session replaces the old one's, if any: a re-auth keeps the connection's id
    let staleSession = await sessions.session(for: result.saved.id)
    await sessions.set(
      refreshToken.map { AudiobookShelfSession(accessToken: apiToken, refreshToken: $0) },
      for: result.saved.id
    )

    // If we replaced a previous token for this same logical server, revoke the old one server-side
    // so it doesn't linger in ABS's token list. A server older than 2.26.0 answers every sign-in
    // with the same one.
    if let stale = result.replaced, stale.apiToken != apiToken {
      revokeTokenInBackground(connection: stale, session: staleSession)
    }
  }

#if !os(watchOS)
  /// Sign in via AudiobookShelf's native OpenID Connect ("SSO") flow and store the connection.
  ///
  /// The handshake itself lives in ``AudiobookShelfOIDCFlow`` — the hop ordering there is subtle and
  /// worth reading before changing anything. On success the flow hands back the same tokens the
  /// password path gets, so persistence, de-duplication and re-auth all reuse
  /// ``persist(url:serverName:userID:userName:apiToken:refreshToken:customHeaders:replacingID:)``.
  public func signInWithOIDC(
    serverUrl: String,
    serverName: String,
    customHeaders: [String: String] = [:],
    replacingID: String? = nil
  ) async throws {
    guard let baseURL = URL(string: serverUrl) else {
      throw IntegrationError.urlMalformed(nil)
    }

    let flow = AudiobookShelfOIDCFlow(http: httpClient, webAuth: webAuthenticator)
    // Use a fresh browser session when this server already has a connection saved: otherwise the
    // provider's live SSO cookie signs the *existing* user straight back in, making it impossible to
    // add a second account.
    let hasExistingConnection = connections.contains {
      $0.url.canonicalDedupKey == baseURL.canonicalDedupKey
    }

    let credentials = try await flow.run(
      baseURL: baseURL,
      serverName: serverName,
      customHeaders: customHeaders,
      prefersEphemeralSession: hasExistingConnection
    )
    try Task.checkCancellation()

    await persist(
      url: baseURL,
      serverName: serverName,
      userID: credentials.userID,
      userName: credentials.userName,
      apiToken: credentials.apiToken,
      refreshToken: credentials.refreshToken,
      customHeaders: customHeaders,
      replacingID: replacingID
    )
  }

#endif

  public func updateCustomHeaders(_ headers: [String: String]) {
    guard let activeID = connection?.id else { return }
    updateCustomHeaders(id: activeID, headers)
  }

  /// Persist `headers` to the connection with the given id, regardless of which is active.
  public func updateCustomHeaders(id: String, _ headers: [String: String]) {
    guard store.updateCustomHeaders(id: id, headers) else { return }
    connections.first { $0.id == id }.map { sharing?.didSave($0) }
  }

  public func saveSelectedLibrary(id: String?) {
    guard let activeID = connection?.id else { return }
    store.setSelectedLibrary(id: activeID, libraryId: id)
  }

  public func activateConnection(id: String) {
    store.setActive(id: id)
  }

  /// The user removed it: from this device, and with sync from the account's others
  public func deleteConnection(id: String) {
    dropConnection(id: id).map { sharing?.didRemove($0) }
  }

  /// Signs this device out of it, and says nothing to the account
  @discardableResult
  public func dropConnection(id: String) -> AudiobookShelfConnectionData? {
    guard let removed = store.remove(id: id) else { return nil }
    // Revoke the dropped connection's token server-side so ABS doesn't accumulate orphans.
    Task { [sessions] in
      let session = await sessions.remove(connectionID: removed.id)
      revokeTokenInBackground(connection: removed, session: session)
    }
    return removed
  }

  public func deleteConnection() {
    if let id = connection?.id {
      deleteConnection(id: id)
    }
  }

  /// The sort `source` was left in, on this device or another
  public func savedSort(for source: AudiobookShelfLibraryViewSource) -> String? {
    sortedListName(for: source).flatMap { sortStore?.mediaServerSort(forList: $0) }
  }

  public func saveSort(_ sort: String, for source: AudiobookShelfLibraryViewSource) {
    guard let list = sortedListName(for: source) else { return }
    sortStore?.setMediaServerSort(sort, forList: list)
  }

  /// Without the server: it has no id of its own, its address can change, and a library's id is a random UUID
  private func sortedListName(for source: AudiobookShelfLibraryViewSource) -> String? {
    guard case .books(let libraryID, let filter) = source, !libraryID.isEmpty else { return nil }
    let list = ["audiobookshelf", libraryID] + (filter.map { [$0.group.rawValue, $0.value] } ?? [])
    return list.joined(separator: "/")
  }

  public func fetchLibraries() async throws -> [AudiobookShelfLibrary] {
    guard let connection else {
      throw URLError(.userAuthenticationRequired)
    }

    let url = connection.url
      .appendingPathComponent("api")
      .appendingPathComponent("libraries")
    var request = URLRequest(url: url)
    try await applyAuthenticatedHeaders(to: &request, connection: connection)

    let (data, response) = try await authenticatedData(for: request, connection: connection)

    _ = try validateAuthenticatedResponse(response)

    let decoder = JSONDecoder()
    let librariesResponse = try decoder.decode(AudiobookShelfLibrariesResponse.self, from: data)
    return librariesResponse.libraries
  }

  public func fetchItems(
    in libraryId: String,
    limit: Int? = nil,
    page: Int? = nil,
    sortBy: String? = "media.metadata.title",
    desc: Bool? = nil,
    filter: AudiobookShelfItemFilter? = nil
  ) async throws -> (items: [AudiobookShelfLibraryItem], total: Int) {
    guard let connection else {
      throw URLError(.userAuthenticationRequired)
    }

    guard
      var urlComponents = URLComponents(
        url: connection.url
          .appendingPathComponent("api")
          .appendingPathComponent("libraries")
          .appendingPathComponent(libraryId)
          .appendingPathComponent("items"),
        resolvingAgainstBaseURL: false
      )
    else {
      throw URLError(.badURL)
    }

    var queryItems: [URLQueryItem] = []

    if let limit {
      queryItems.append(URLQueryItem(name: "limit", value: "\(limit)"))
    }
    if let page {
      queryItems.append(URLQueryItem(name: "page", value: "\(page)"))
    }
    if let sortBy {
      queryItems.append(URLQueryItem(name: "sort", value: sortBy))
      if let desc {
        queryItems.append(URLQueryItem(name: "desc", value: desc ? "1" : "0"))
      }
    }

    if !queryItems.isEmpty {
      urlComponents.queryItems = queryItems
    }

    // Append the filter param via `percentEncodedQuery` rather than
    // `URLQueryItem`. The filter value is `<group>.<base64>`, and base64 can
    // include `+` / `/`. `URLQueryItem` leaves both unencoded, but Express on
    // the ABS server interprets `+` in a query value as a space (form-encoding
    // convention) which silently corrupts the base64-encoded ID — typically
    // collapsing it to a 0- or 1-match. Only `+` and `/` need fixing; `=`
    // padding is already escaped by URLComponents elsewhere.
    if let filter {
      let safeValue = filter.queryValue
        .replacingOccurrences(of: "+", with: "%2B")
        .replacingOccurrences(of: "/", with: "%2F")
      let existingQuery = urlComponents.percentEncodedQuery ?? ""
      urlComponents.percentEncodedQuery = existingQuery.isEmpty
        ? "filter=\(safeValue)"
        : "\(existingQuery)&filter=\(safeValue)"
    }

    guard let url = urlComponents.url else {
      throw IntegrationError.urlFromComponents(urlComponents)
    }

    var request = URLRequest(url: url)
    try await applyAuthenticatedHeaders(to: &request, connection: connection)

    let (data, response) = try await authenticatedData(for: request, connection: connection, viaHTTPClient: true)

    _ = try validateAuthenticatedResponse(response)

    let decoder = JSONDecoder()
    let itemsResponse = try decoder.decode(AudiobookShelfItemsResponse.self, from: data)

    let items = itemsResponse.results.compactMap { AudiobookShelfLibraryItem(apiItem: $0) }

    return (items, itemsResponse.total)
  }

  /// Fetch the books linked to a specific author via the dedicated author endpoint.
  ///
  /// The `/items?filter=authors.<base64>` route joins through the `bookAuthors`
  /// table. ABS rewrites author IDs on dedup/import, which can leave that table
  /// pointing some books at stale author IDs — the filter endpoint then returns
  /// only the one book still attached to the current ID. `/api/authors/:id?include=items`
  /// hydrates `libraryItems` from the author record itself and is what the
  /// official Vue web client uses on the author-detail page.
  public func fetchAuthorItems(authorID: String) async throws -> [AudiobookShelfLibraryItem] {
    guard let connection else {
      throw URLError(.userAuthenticationRequired)
    }

    guard
      var urlComponents = URLComponents(
        url: connection.url
          .appendingPathComponent("api")
          .appendingPathComponent("authors")
          .appendingPathComponent(authorID),
        resolvingAgainstBaseURL: false
      )
    else {
      throw URLError(.badURL)
    }

    urlComponents.queryItems = [URLQueryItem(name: "include", value: "items")]

    guard let url = urlComponents.url else {
      throw IntegrationError.urlFromComponents(urlComponents)
    }

    var request = URLRequest(url: url)
    try await applyAuthenticatedHeaders(to: &request, connection: connection)

    let (data, response) = try await authenticatedData(for: request, connection: connection)

    _ = try validateAuthenticatedResponse(response)

    let decoder = JSONDecoder()
    let authorResponse = try decoder.decode(AudiobookShelfAuthorWithItemsResponse.self, from: data)
    return (authorResponse.libraryItems ?? []).compactMap { AudiobookShelfLibraryItem(apiItem: $0) }
  }

  /// Hydrates the given item ids via POST /api/items/batch/get (one round-trip): list
  /// endpoints return MINIFIED items without `audioFiles`, and virtual import requires
  /// the REAL file extension — items without one are skipped by the importer, never
  /// guessed.
  public func fetchItems(ids: [String]) async throws -> [AudiobookShelfLibraryItem] {
    guard !ids.isEmpty else { return [] }
    guard let connection else {
      throw URLError(.userAuthenticationRequired)
    }

    let url = connection.url
      .appendingPathComponent("api")
      .appendingPathComponent("items")
      .appendingPathComponent("batch")
      .appendingPathComponent("get")

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpBody = try JSONEncoder().encode(["libraryItemIds": ids])
    try await applyAuthenticatedHeaders(to: &request, connection: connection)
    // After the auth headers: the integration's own values win on conflict, but
    // Content-Type is ours to set
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")

    let (data, response) = try await authenticatedData(for: request, connection: connection)
    _ = try validateAuthenticatedResponse(response)

    let decoded = try JSONDecoder().decode(AudiobookShelfBatchItemsResponse.self, from: data)
    return (decoded.libraryItems ?? []).compactMap { AudiobookShelfLibraryItem(apiItem: $0) }
  }

  public func fetchFilterData(in libraryId: String) async throws -> AudiobookShelfLibraryFilterData {
    guard let connection else {
      throw URLError(.userAuthenticationRequired)
    }

    let url = connection.url
      .appendingPathComponent("api")
      .appendingPathComponent("libraries")
      .appendingPathComponent(libraryId)
      .appendingPathComponent("filterdata")

    var request = URLRequest(url: url)
    try await applyAuthenticatedHeaders(to: &request, connection: connection)

    let (data, response) = try await authenticatedData(for: request, connection: connection)

    _ = try validateAuthenticatedResponse(response)

    let decoder = JSONDecoder()
    return try decoder.decode(AudiobookShelfLibraryFilterData.self, from: data)
  }

  public func fetchCollections(in libraryId: String) async throws -> [AudiobookShelfCollection] {
    guard let connection else {
      throw URLError(.userAuthenticationRequired)
    }

    guard
      var urlComponents = URLComponents(
        url: connection.url
          .appendingPathComponent("api")
          .appendingPathComponent("libraries")
          .appendingPathComponent(libraryId)
          .appendingPathComponent("collections"),
        resolvingAgainstBaseURL: false
      )
    else {
      throw URLError(.badURL)
    }

    urlComponents.queryItems = [
      URLQueryItem(name: "minified", value: "1")
    ]

    guard let url = urlComponents.url else {
      throw IntegrationError.urlFromComponents(urlComponents)
    }

    var request = URLRequest(url: url)
    try await applyAuthenticatedHeaders(to: &request, connection: connection)

    let (data, response) = try await authenticatedData(for: request, connection: connection)

    _ = try validateAuthenticatedResponse(response)

    let decoder = JSONDecoder()
    let collectionsResponse = try decoder.decode(AudiobookShelfCollectionsResponse.self, from: data)
    return collectionsResponse.results
  }

  public func fetchCollection(id: String) async throws -> AudiobookShelfCollection {
    guard let connection else {
      throw URLError(.userAuthenticationRequired)
    }

    let url = connection.url
      .appendingPathComponent("api")
      .appendingPathComponent("collections")
      .appendingPathComponent(id)

    var request = URLRequest(url: url)
    try await applyAuthenticatedHeaders(to: &request, connection: connection)

    let (data, response) = try await authenticatedData(for: request, connection: connection, viaHTTPClient: true)

    _ = try validateAuthenticatedResponse(response)

    let decoder = JSONDecoder()
    return try decoder.decode(AudiobookShelfCollection.self, from: data)
  }

  public func searchItems(
    in libraryId: String,
    query: String,
    limit: Int? = nil
  ) async throws -> [AudiobookShelfLibraryItem] {
    guard let connection else {
      throw URLError(.userAuthenticationRequired)
    }

    guard
      var urlComponents = URLComponents(
        url: connection.url
          .appendingPathComponent("api")
          .appendingPathComponent("libraries")
          .appendingPathComponent(libraryId)
          .appendingPathComponent("search"),
        resolvingAgainstBaseURL: false
      )
    else {
      throw URLError(.badURL)
    }

    var queryItems: [URLQueryItem] = [
      URLQueryItem(name: "q", value: query)
    ]

    if let limit {
      queryItems.append(URLQueryItem(name: "limit", value: "\(limit)"))
    }

    urlComponents.queryItems = queryItems

    guard let url = urlComponents.url else {
      throw IntegrationError.urlFromComponents(urlComponents)
    }

    var request = URLRequest(url: url)
    try await applyAuthenticatedHeaders(to: &request, connection: connection)

    let (data, response) = try await authenticatedData(for: request, connection: connection)

    _ = try validateAuthenticatedResponse(response)

    let decoder = JSONDecoder()
    let searchResponse = try decoder.decode(AudiobookShelfSearchResponse.self, from: data)

    return searchResponse.book.compactMap { AudiobookShelfLibraryItem(apiItem: $0.libraryItem) }
  }

  public func fetchItemDetails(for id: String) async throws -> AudiobookShelfAudiobookDetailsData {
    guard let connection else {
      throw URLError(.userAuthenticationRequired)
    }

    let url = connection.url
      .appendingPathComponent("api")
      .appendingPathComponent("items")
      .appendingPathComponent(id)
      .appending(queryItems: [URLQueryItem(name: "expanded", value: "1")])

    var request = URLRequest(url: url)
    try await applyAuthenticatedHeaders(to: &request, connection: connection)

    let (data, response) = try await authenticatedData(for: request, connection: connection)

    _ = try validateAuthenticatedResponse(response)

    let decoder = JSONDecoder()
    let detailsResponse = try decoder.decode(AudiobookShelfItemDetailsResponse.self, from: data)

    return AudiobookShelfAudiobookDetailsData(apiResponse: detailsResponse)
  }

  /// Builds the download URL. The token is deliberately **not** appended as a query
  /// parameter: ABS documents `Authorization: Bearer` as the primary scheme (`?token=`
  /// is only an optional convenience for GETs), and a token-bearing URL leaks into
  /// proxy/CDN access logs and into the download task's persisted `taskDescription`.
  ///
  /// Kept private because the returned URL is *not* self-authenticating — handing it
  /// straight to `URLSession`/`AVURLAsset` would 401. Go through
  /// `createItemDownloadRequest(_:)`, then `authorizingDownload(_:afterRejection:for:)`, which adds the bearer.
  private func createItemDownloadUrl(
    _ item: AudiobookShelfLibraryItem,
    connection: AudiobookShelfConnectionData
  ) -> URL {
    return connection.url
      .appendingPathComponent("api")
      .appendingPathComponent("items")
      .appendingPathComponent(item.id)
      .appendingPathComponent("download")
  }

  /// Pushes playback progress to the server an item was added from, or, without one saved at that address (`hostId`), to
  /// the one signed in to here that has it: any other answers 404 and changes nothing, since item ids are random.
  /// - Throws: what the server saved at that address said, at any of its addresses. Without one, a push nobody took is dropped, as
  ///   Jellyfin's is: retried until a server that may not even have the item answers, it would hold back every other's
  public func updateProgress(
    for id: String,
    addedAt hostId: String?,
    progress: Double,
    currentTime: Double,
    lastUpdate: Date?
  ) async throws {
    let saved = IntegrationHostResolver.connection(for: hostId, in: connections)
    var failure: Error?
    for candidate in connections.candidates(at: saved?.id) {
      useConnection(candidate)
      do {
        return try await updateProgress(for: id, progress: progress, currentTime: currentTime, lastUpdate: lastUpdate)
      } catch {
        // An answer says more than a dead address: the item is gone from the server, or its session is over
        if failure == nil || error is IntegrationError { failure = error }
      }
    }

    guard let failure else { return }
    if saved != nil { throw failure }
    Self.logger.warning("Progress push for \(id) dropped, no server took it: \(failure.localizedDescription)")
  }

  /// Pushes playback progress for one library item (`PATCH /api/me/progress/{id}`), mirroring
  /// what the Android app's external-update task sends. `lastUpdate` is when this position was
  /// reached, so ABS records our play time rather than when the push landed; ABS honors it when
  /// updating an existing entry, while the first write for a book still takes the server's clock.
  public func updateProgress(
    for id: String,
    progress: Double,
    currentTime: Double,
    lastUpdate: Date?
  ) async throws {
    guard let connection else {
      throw URLError(.userAuthenticationRequired)
    }

    let url = connection.url
      .appendingPathComponent("api")
      .appendingPathComponent("me")
      .appendingPathComponent("progress")
      .appendingPathComponent(id)

    var request = URLRequest(url: url)
    request.httpMethod = "PATCH"
    try await applyAuthenticatedHeaders(to: &request, connection: connection)
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    var body: [String: Any] = [
      "progress": progress,
      "currentTime": currentTime,
    ]
    if let lastUpdate {
      // Epoch milliseconds
      body["lastUpdate"] = Int64((lastUpdate.timeIntervalSince1970 * 1000).rounded())
    }
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let (_, response) = try await authenticatedData(for: request, connection: connection, viaHTTPClient: true)
    _ = try validateAuthenticatedResponse(response)
  }

  /// Returns a URLRequest for downloading a library item, with the user-defined custom HTTP headers
  /// (needed for servers behind Cloudflare Access etc.). The token isn't in it: a queue of books can
  /// outlast one, so `authorizingDownload(_:afterRejection:for:)` adds it as each download starts.
  public func createItemDownloadRequest(_ item: AudiobookShelfLibraryItem) throws -> URLRequest {
    guard let connection else {
      throw URLError(.userAuthenticationRequired)
    }
    let url = createItemDownloadUrl(item, connection: connection)
    var request = URLRequest(url: url)
    applyCustomHeaders(to: &request, headers: connection.customHeaders)
    return request
  }

  /// Fire-and-forget POST to ABS's `/logout` to revoke a connection's apiToken server-side.
  /// Called after we drop a connection locally (delete, or re-auth replacing a stale token)
  /// so the server doesn't accumulate orphan tokens. Failures are intentionally swallowed —
  /// the local state has already moved on and there's no UX-meaningful recovery.
  ///
  /// With a JWT session, its refresh token goes in `x-refresh-token`: that is what ABS (2.26.0+)
  /// ends the session by.
  private func revokeTokenInBackground(connection: AudiobookShelfConnectionData, session: AudiobookShelfSession?) {
    let url = connection.url.appendingPathComponent("logout")
    let apiToken = session?.accessToken ?? connection.apiToken
    let refreshToken = session?.refreshToken
    let headers = connection.customHeaders
    Task { [httpClient] in
      var request = URLRequest(url: url)
      request.httpMethod = "POST"
      // ABS ends the session of a `refresh_token` cookie before the header's, and the jar holds one per
      // host: with two accounts on a server, that can be the other one's
      request.httpShouldHandleCookies = false
      // Custom headers first, bearer last — same precedence as applyAuthenticatedHeaders,
      // so a user-defined header named Authorization can't clobber the token being revoked
      for (key, value) in headers {
        request.setValue(value, forHTTPHeaderField: key)
      }
      request.setValue("Bearer \(apiToken)", forHTTPHeaderField: "Authorization")
      if let refreshToken {
        request.setValue(refreshToken, forHTTPHeaderField: "x-refresh-token")
      }
      _ = try? await httpClient.data(for: request)
    }
  }

  /// Validates the HTTP response from an authenticated data-fetch call.
  ///
  /// - Returns the `HTTPURLResponse` on 2xx.
  /// - Throws `IntegrationError.sessionExpired` on 401/403 **when a saved connection exists**,
  ///   so the UI can offer a Sign-In-only recovery path. Pre-sign-in probes (`pingServer`)
  ///   fall through to the generic path instead of pretending a session expired.
  /// - Throws `IntegrationError.unexpectedResponse` otherwise.
  private func validateAuthenticatedResponse(_ response: URLResponse) throws -> HTTPURLResponse {
    guard let http = response as? HTTPURLResponse else {
      throw IntegrationError.unexpectedResponse(code: nil)
    }
    if let serverName = connection?.serverName,
       http.statusCode == 401 || http.statusCode == 403 {
      throw IntegrationError.sessionExpired(serverName: serverName)
    }
    guard (200...299).contains(http.statusCode) else {
      throw IntegrationError.unexpectedResponse(code: http.statusCode)
    }
    return http
  }

  /// Apply user-defined custom headers (e.g. Cloudflare Access Service Tokens) to an outgoing request.
  /// Called before integration-specific headers (Authorization, Content-Type) so the integration's
  /// own values always win on conflict.
  private func applyCustomHeaders(to request: inout URLRequest, headers: [String: String]) {
    for (key, value) in headers {
      request.setValue(value, forHTTPHeaderField: key)
    }
  }

  /// Custom headers, then a current token (``AudiobookShelfSessions``).
  /// - Throws: `IntegrationError.sessionExpired` once the session ended, or why its token couldn't be
  ///   renewed: the request would only get a 401, and that isn't a reason to sign in again
  private func applyAuthenticatedHeaders(
    to request: inout URLRequest,
    connection: AudiobookShelfConnectionData
  ) async throws {
    applyCustomHeaders(to: &request, headers: connection.customHeaders)
    request.setValue(bearer(try await currentToken(for: connection)), forHTTPHeaderField: "Authorization")
  }

  private func bearer(_ token: String) -> String { "Bearer \(token)" }

  /// The token `request` was sent with
  private func token(of request: URLRequest) -> String? {
    guard
      let authorization = request.value(forHTTPHeaderField: "Authorization"),
      authorization.hasPrefix("Bearer ")
    else { return nil }

    return String(authorization.dropFirst("Bearer ".count))
  }

  private func currentToken(
    for connection: AudiobookShelfConnectionData,
    afterRejecting rejected: String? = nil
  ) async throws -> String {
    switch await sessions.token(for: connection, afterRejecting: rejected) {
    case .token(let token):
      return token
    case .signedOut:
      throw IntegrationError.sessionExpired(serverName: connection.serverName)
    case .unavailable(let error):
      throw error
    }
  }

  /// The token to send for `connection` right now, for a request this service doesn't make
  /// (cover images). Nil when there's none that would work
  public func currentAccessToken(for connection: AudiobookShelfConnectionData) async -> String? {
    try? await currentToken(for: connection)
  }

  /// A queued download's `request` with `connection`'s current token, as it starts.
  ///
  /// - Parameter afterRejection: the server just answered `request` with a 401, so another token is put in it
  /// - Throws: `MediaServerDownloadError`, when there's none to send
  public func authorizingDownload(
    _ request: URLRequest,
    afterRejection: Bool,
    for connection: AudiobookShelfConnectionData
  ) async throws -> URLRequest {
    do {
      // Without a token (the session had ended, or its refresh failed) the request was refused as well
      let rejected = afterRejection ? token(of: request) ?? "" : nil
      let token = try await currentToken(for: connection, afterRejecting: rejected)
      var request = request
      request.setValue(bearer(token), forHTTPHeaderField: "Authorization")
      return request
    } catch IntegrationError.sessionExpired {
      throw MediaServerDownloadError.sessionExpired
    } catch {
      throw MediaServerDownloadError.unreachable
    }
  }

  /// Sends an authenticated request. A 401 on a session's token refreshes it and sends the
  /// request once more: the token can be revoked or expire early (a server whose clock is ahead).
  /// Without a session, or when the server ended it, the caller hears the session expired.
  private func authenticatedData(
    for request: URLRequest,
    connection: AudiobookShelfConnectionData,
    viaHTTPClient: Bool = false
  ) async throws -> (Data, URLResponse) {
    let send: (URLRequest) async throws -> (Data, URLResponse) = { [urlSession, httpClient] request in
      viaHTTPClient ? try await httpClient.data(for: request) : try await urlSession.data(for: request)
    }

    let (data, response) = try await send(request)
    guard (response as? HTTPURLResponse)?.statusCode == 401 else { return (data, response) }

    var retry = request
    let token = try await currentToken(for: connection, afterRejecting: token(of: request))
    retry.setValue(bearer(token), forHTTPHeaderField: "Authorization")
    return try await send(retry)
  }

  /// Creates an image URL for a library item. The API token is delivered via the
  /// `Authorization: Bearer` header — applied in the Kingfisher `requestModifier`
  /// inside `AudiobookShelfLibraryItemImageViewWrapper` — rather than in the URL,
  /// so that rotated tokens don't leave stale entries in Kingfisher's disk cache.
  public func createItemImageURL(_ item: AudiobookShelfLibraryItem, size: CGSize) -> URL? {
    guard let connection = connection else { return nil }

    let baseURL = connection.url
    guard let itemID = item.coverItemId ?? (item.isDownloadable ? item.id : nil) else {
      return nil
    }

    // AudiobookShelf image endpoint: /api/items/:id/cover
    // appendingPathComponent normalizes a trailing slash in the stored server URL —
    // string concatenation yields "host//api/…", which some reverse proxies 404
    // (same fix as the download-URL builders)
    let coverURL = baseURL.appendingPathComponent("api/items/\(itemID)/cover")
    var components = URLComponents(url: coverURL, resolvingAgainstBaseURL: false)
    components?.queryItems = [
      URLQueryItem(name: "width", value: String(Int(size.width))),
      URLQueryItem(name: "height", value: String(Int(size.height))),
      URLQueryItem(name: "format", value: "webp"),
    ]

    return components?.url
  }
}
