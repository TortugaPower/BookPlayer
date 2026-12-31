//
//  MediaServerStreamsTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import os
import XCTest

@testable import BookPlayer
@testable import BookPlayerKit

/// Mirrors the Android app's `AudiobookshelfStreamFilesTest` and the naming half of
/// `VirtualImportManagerTest`: AudiobookShelf streams per file, looked up when a book plays or
/// downloads, and both apps name what a stream import creates the same way.
final class MediaServerStreamsTests: XCTestCase {
  private let serverURL = URL(string: "https://media.example.com/abs")!
  private var server: ExternalStreamServer { ExternalStreamServer(connectionID: "c1", url: serverURL) }

  // MARK: - Names

  func testANameIsMadeSafeAsOnePathComponent() {
    XCTAssertEqual(MediaServerFileNames.sanitize("AC/DC: Live?"), "AC_DC_ Live")
    XCTAssertEqual(MediaServerFileNames.sanitize("a<>b"), "a_b")
    XCTAssertEqual(MediaServerFileNames.sanitize("..hidden."), "hidden")
    XCTAssertEqual(MediaServerFileNames.sanitize("///"), "untitled_file")
  }

  func testASingleBookIsNamedAfterItsTitleAndRealExtension() {
    XCTAssertEqual(MediaServerFileNames.importFileName(title: "Dune", fileExtension: ".m4b"), "Dune.m4b")
    XCTAssertEqual(MediaServerFileNames.importFileName(title: "Dune", fileExtension: "mp3"), "Dune.mp3")
    XCTAssertEqual(MediaServerFileNames.importFileName(title: "1/2 Life", fileExtension: "mp3"), "1_2 Life.mp3")
  }

  func testAVolumesBooksAreNamedByTheirFlattenedPath() {
    XCTAssertEqual(
      MediaServerFileNames.volumeChildFileNames(["Disc 1/01.mp3", "Disc 2/01.mp3", "Bonus.mp3"]),
      ["Disc 1 - 01.mp3", "Disc 2 - 01.mp3", "Bonus.mp3"]
    )
  }

  /// Two paths that flatten to one name: the later ones get `-2`, `-3`.
  func testDuplicateFlattenedNamesGetASuffix() {
    XCTAssertEqual(
      MediaServerFileNames.volumeChildFileNames(["A/B.mp3", "A - B.mp3", "A/B.mp3", "notes"]),
      ["A - B.mp3", "A - B-2.mp3", "A - B-3.mp3", "notes"]
    )
    XCTAssertEqual(MediaServerFileNames.volumeChildFileNames(["notes", "notes"]), ["notes", "notes-2"])
  }

  /// Split at the last dot, as Android splits: an "extension" with a space is still one.
  func testASuffixGoesBeforeTheLastDotAsOnAndroid() {
    XCTAssertEqual(
      MediaServerFileNames.volumeChildFileNames(["Chapter 1. Intro", "Chapter 1. Intro"]),
      ["Chapter 1. Intro", "Chapter 1-2. Intro"]
    )
    XCTAssertEqual(MediaServerFileNames.splitExtension("Vol. 2").stem, "Vol")
    XCTAssertEqual(MediaServerFileNames.splitExtension("notes").fileExtension, "")
  }

  // MARK: - Tracks

  func testTracksStreamInIndexOrderFromTheirInode() throws {
    let files = try streamFiles(
      """
      [
        {"index": 2, "ino": "222", "duration": 20.5, "metadata": {"filename": "02.mp3", "relPath": "Disc 1/02.mp3"}},
        {"index": 1, "ino": "111", "duration": 10, "metadata": {"filename": "01.mp3", "relPath": "Disc 1/01.mp3"}}
      ]
      """
    )

    XCTAssertEqual(files, [
      ExternalStreamFile(path: "api/items/li_1/file/111", name: "Disc 1/01.mp3", duration: 10),
      ExternalStreamFile(path: "api/items/li_1/file/222", name: "Disc 1/02.mp3", duration: 20.5),
    ])
  }

  /// ABS 2.3–2.17 tracks don't carry `ino`: it's the end of their `contentUrl`, which carries the
  /// router base path and may have a query.
  func testAPre218TrackTakesItsInodeFromItsContentUrl() throws {
    let files = try streamFiles(
      """
      [
        {"index": 1, "ino": " ", "duration": 5, "contentUrl": "/abs/api/items/li_1/file/333?token=x", "metadata": {"filename": "a.m4b", "relPath": "  "}},
        {"index": 2, "duration": 5, "contentUrl": "/s/item/li_1/b.m4b", "metadata": {"filename": "b.m4b"}}
      ]
      """
    )

    XCTAssertEqual(files, [ExternalStreamFile(path: "api/items/li_1/file/333", name: "a.m4b", duration: 5)])
  }

  /// Built from the saved URL, so a reverse-proxy subpath survives.
  func testAFilesURLKeepsTheServersSubpath() {
    let file = ExternalStreamFile(path: "api/items/li_1/file/111", name: "a.mp3", duration: 1)

    XCTAssertEqual(file.url(on: serverURL).absoluteString, "https://media.example.com/abs/api/items/li_1/file/111")
  }

  // MARK: - Lookup

  /// Looks `li_1` up through the connection saved as `c1`, whose token is `t`
  private func files(
    _ http: StreamHTTPStub,
    customHeaders: [String: String] = [:],
    timeout: TimeInterval = 5
  ) async throws -> ExternalStreamFiles {
    let keychain = KeychainServiceMock()
    let connection = AudiobookShelfConnectionData(
      id: "c1",
      url: serverURL,
      serverName: "Home",
      userID: "u1",
      userName: "reader",
      apiToken: "t",
      customHeaders: customHeaders
    )
    try keychain.set([connection], key: .audiobookshelfConnection)

    return await AudiobookShelfStreamLookup(
      httpClient: http,
      sessions: AudiobookShelfSessions(keychain: keychain, http: http)
    ).files(ofItem: "li_1", on: server, timeout: timeout)
  }

  /// Removed since the book loaded: nothing is asked with another server's token
  func testAConnectionRemovedMeanwhileIsntAsked() async {
    let http = StreamHTTPStub(status: 200, body: Self.itemJSON)
    let keychain = KeychainServiceMock()

    let result = await AudiobookShelfStreamLookup(
      httpClient: http,
      sessions: AudiobookShelfSessions(keychain: keychain, http: http)
    ).files(ofItem: "li_1", on: server, timeout: 5)

    XCTAssertEqual(result, .unreachable)
    XCTAssertTrue(http.requests.isEmpty)
  }

  func testALookupAsksForTheExpandedItemWithTheConnectionsHeaders() async throws {
    let http = StreamHTTPStub(status: 200, body: Self.itemJSON)

    let result = try await files(http, customHeaders: ["authorization": "Basic x", "CF-Access-Client-Id": "abc"])

    XCTAssertEqual(result, .answered([ExternalStreamFile(path: "api/items/li_1/file/111", name: "01.mp3", duration: 10)], on: server))
    let request = try XCTUnwrap(http.requests.first)
    XCTAssertEqual(request.url?.absoluteString, "https://media.example.com/abs/api/items/li_1?expanded=1")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer t")
    XCTAssertEqual(request.value(forHTTPHeaderField: "CF-Access-Client-Id"), "abc")
    XCTAssertNil(request.url?.query?.range(of: "token"), "the token rides the header, never the URL")
  }

  func testOnlyA401IsAnExpiredSession() async throws {
    let rejected = try await files(StreamHTTPStub(status: 401))
    XCTAssertEqual(rejected, .sessionExpired(connectionID: "c1"))

    // ABS answers 403 when this user may not open this item (a restricted library or tag)
    let forbidden = try await files(StreamHTTPStub(status: 403))
    XCTAssertEqual(forbidden, .failed)
  }

  func testAnItemTheServerNoLongerHasHasNoFiles() async throws {
    let result = try await files(StreamHTTPStub(status: 404))

    XCTAssertEqual(result, .answered([], on: server))
  }

  func testAnAnswerThatIsntAnItemFails() async throws {
    let result = try await files(StreamHTTPStub(status: 200, body: "<html>Sign in</html>"))

    XCTAssertEqual(result, .failed)
  }

  func testAServerThatCantBeReachedIsUnreachable() async throws {
    let result = try await files(StreamHTTPStub(error: URLError(.cannotConnectToHost)))

    XCTAssertEqual(result, .unreachable)
  }

  /// The request's own timeout bounds only the gaps between packets: the lookup bounds the whole
  /// answer, so an unreachable home server falls through to the cloud copy quickly.
  func testALookupGivesUpAfterItsTimeout() async throws {
    let started = Date()
    let result = try await files(StreamHTTPStub(status: 200, body: Self.itemJSON, delay: 10), timeout: 0.2)

    XCTAssertEqual(result, .unreachable)
    XCTAssertLessThan(Date().timeIntervalSince(started), 5)
  }

  // MARK: - Which server has a book (Android's MediaServerStreamsTest)

  /// Asks for `li_1` on the servers `answers` names by host, each signed in to under its host as its id
  private func files(
    savedAt host: String?,
    users: [String: String] = [:],
    toRenew: String? = nil,
    timeout: TimeInterval = 5,
    _ answers: KeyValuePairs<String, HostsHTTPStub.Answer>
  ) async throws -> (files: ExternalStreamFiles, asked: Set<String>) {
    let keychain = KeychainServiceMock()
    let connections = answers.map { host, _ in
      AudiobookShelfConnectionData(
        id: host, url: URL(string: "https://\(host)")!, serverName: host, userID: users[host] ?? "user-of-\(host)", userName: "reader", apiToken: "t"
      )
    }
    try keychain.set(connections, key: .audiobookshelfConnection)
    let http = HostsHTTPStub(answers: Dictionary(uniqueKeysWithValues: answers.map { ($0, $1) }))

    let sessions = AudiobookShelfSessions(keychain: keychain, http: http)
    if let toRenew {
      let expired = "h.\(Data(#"{"exp":1}"#.utf8).base64EncodedString()).s"
      await sessions.set(AudiobookShelfSession(accessToken: expired, refreshToken: "r"), for: toRenew)
    }

    let files = await AudiobookShelfStreamLookup(httpClient: http, sessions: sessions)
      .files(ofItem: "li_1", on: host.map(saved), timeout: timeout)
    return (files, http.hosts)
  }

  private func saved(_ host: String) -> ExternalStreamServer {
    ExternalStreamServer(connectionID: host, url: URL(string: "https://\(host)")!)
  }

  private var oneFile: [ExternalStreamFile] { [ExternalStreamFile(path: "api/items/li_1/file/111", name: "01.mp3", duration: 10)] }

  /// Its server moved, or it was added at another of its addresses: whoever has the item is its server
  func testABookOfNoSavedAddressIsAskedForOnEveryServer() async throws {
    let result = try await files(savedAt: nil, ["friend": .status(404), "moved": .item])

    XCTAssertEqual(result.files, .answered(oneFile, on: saved("moved")))
    XCTAssertEqual(result.asked, ["friend", "moved"])
  }

  /// One of them doesn't answer, or not even to renew its session: who has the book is waited for, not everyone
  func testABookFoundDoesntWaitForTheOtherServers() async throws {
    for toRenew in [nil, "away"] {
      let started = Date()
      let result = try await files(savedAt: nil, toRenew: toRenew, timeout: 10, ["away": .silence, "moved": .item])

      XCTAssertEqual(result.files, .answered(oneFile, on: saved("moved")))
      XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }
  }

  /// Which one to say: a server that couldn't tell may be the one that has it
  func testABookFoundOnNoServerSaysWhatToDo() async throws {
    let cases: [(KeyValuePairs<String, HostsHTTPStub.Answer>, ExternalStreamFiles)] = [
      (["a": .status(404), "b": .status(404)], .missingServer),
      (["a": .status(404), "b": .unreachable], .unreachable),
      (["a": .status(404), "b": .status(403)], .failed),
      (["a": .unreachable, "b": .status(401)], .sessionExpired(connectionID: "b")),
    ]
    for (answers, expected) in cases {
      let result = try await files(savedAt: nil, answers)
      XCTAssertEqual(result.files, expected)
    }
  }

  /// Saved here at its home address and at the one for outside: the book was added at home, and we're out
  func testTheSameServerIsAskedAtItsOtherAddress() async throws {
    let result = try await files(
      savedAt: "home",
      users: ["home": "u1", "outside": "u1", "friend": "u2"],
      ["home": .unreachable, "outside": .item, "friend": .item]
    )

    XCTAssertEqual(result.files, .answered(oneFile, on: saved("outside")))
    XCTAssertFalse(result.asked.contains("friend"), "the book's server is known")
  }

  func testABookItsOwnServerNoLongerHasIsAskedForNowhereElse() async throws {
    let result = try await files(savedAt: "home", ["home": .status(404), "friend": .item])

    XCTAssertEqual(result.files, .answered([], on: saved("home")))
    XCTAssertEqual(result.asked, ["home"])

    // Its other address says so for the dead one
    let gone = try await files(savedAt: "home", users: ["home": "u1", "outside": "u1"], ["home": .unreachable, "outside": .status(404)])
    XCTAssertEqual(gone.files, .answered([], on: saved("outside")))
    // A proxy left behind at the address it moved from can answer 404 to anything
    let there = try await files(savedAt: "home", users: ["home": "u1", "outside": "u1"], ["home": .status(404), "outside": .item])
    XCTAssertEqual(there.files, .answered(oneFile, on: saved("outside")))
  }

  // MARK: - Which file a book plays (Android's MediaServerStreamsTest)

  private let threeFiles = [
    ExternalStreamFile(path: "api/items/li_1/file/1", name: "Disc 1/01.mp3", duration: 10),
    ExternalStreamFile(path: "api/items/li_1/file/2", name: "Disc 2/01.mp3", duration: 10),
    ExternalStreamFile(path: "api/items/li_1/file/3", name: "Disc 1 - 01.mp3", duration: 10),
  ]

  private func lookup(_ member: PlayableChapter.StreamLookup.Member) -> PlayableChapter.StreamLookup {
    PlayableChapter.StreamLookup(server: server, itemId: "li_1", member: member)
  }

  /// A book plays one file. An item with several imported as one book (before volumes) has none
  /// of its own: playing only the first would be worse than saying it can't play.
  func testALinkedBookPlaysTheItemsOnlyFile() {
    XCTAssertEqual(lookup(.item).file(in: [threeFiles[0]]), threeFiles[0])
    XCTAssertNil(lookup(.item).file(in: threeFiles))
    XCTAssertNil(lookup(.item).file(in: []))
  }

  /// By the name it was imported under, rebuilt from the server's current files: a `-2` name
  /// still finds its file.
  func testAVolumesBookFindsTheFileItWasNamedAfter() {
    XCTAssertEqual(
      lookup(.volumeBook(fileName: "Disc 1 - 01-2.mp3", position: 0, bookCount: 3)).file(in: threeFiles),
      threeFiles[2]
    )
    XCTAssertEqual(
      lookup(.volumeBook(fileName: "Disc 2 - 01.mp3", position: 0, bookCount: 3)).file(in: threeFiles),
      threeFiles[1]
    )
  }

  /// Renamed on the server: the book at the same position, but only while the counts match.
  func testAVolumesBookFallsBackToItsPositionWhenTheCountsMatch() {
    XCTAssertEqual(
      lookup(.volumeBook(fileName: "renamed.mp3", position: 1, bookCount: 3)).file(in: threeFiles),
      threeFiles[1]
    )
    XCTAssertNil(lookup(.volumeBook(fileName: "renamed.mp3", position: 1, bookCount: 2)).file(in: threeFiles))
  }

  // MARK: - Playback: a volume lends its link to its books

  private struct ResolverStub: ExternalStreamResolving {
    let source: ExternalStreamSource?
    func streamSource(for resource: SimpleExternalResource) -> ExternalStreamSource? { source }
  }

  private func absResource(hostId: String = "https://abs.example.com") -> SimpleExternalResource {
    SimpleExternalResource(
      providerName: "audiobookshelf",
      providerId: "li_1",
      syncStatus: ExternalResource.SyncStatus.stream.rawValue,
      lastSyncedAt: nil,
      hostId: hostId
    )
  }

  private func item(
    _ relativePath: String,
    type: SimpleItemType,
    uuid: String = UUID().uuidString,
    resources: [SimpleExternalResource]? = nil
  ) -> SimpleLibraryItem {
    SimpleLibraryItem(
      title: (relativePath as NSString).lastPathComponent,
      details: "Author",
      speed: 1,
      currentTime: 0,
      duration: 10,
      percentCompleted: 0,
      isFinished: false,
      relativePath: relativePath,
      remoteURL: nil,
      artworkURL: nil,
      orderRank: 0,
      parentFolder: nil,
      originalFileName: (relativePath as NSString).lastPathComponent,
      lastPlayDate: nil,
      type: type,
      uuid: uuid,
      externalResources: resources
    )
  }

  /// Counts the resolves: each one reads the keychain
  private final class CountingResolver: ExternalStreamResolving {
    let source: ExternalStreamSource?
    private(set) var calls = 0

    init(source: ExternalStreamSource?) {
      self.source = source
    }

    func streamSource(for resource: SimpleExternalResource) -> ExternalStreamSource? {
      calls += 1
      return source
    }
  }

  private func playableChapters(
    of folder: SimpleLibraryItem,
    source: ExternalStreamSource?,
    resolver: ExternalStreamResolving? = nil
  ) throws -> [PlayableChapter] {
    let libraryService = LibraryServiceProtocolMock()
    libraryService.getChaptersFromReturnValue = [SimpleChapter(title: "Chapter", start: 0, duration: 10, index: 1)]
    libraryService.fetchContentsAtLimitOffsetReturnValue = [
      item("Vol/Disc 1 - 01.mp3", type: .book, uuid: "b1"),
      item("Vol/Disc 2 - 01.mp3", type: .book, uuid: "b2"),
    ]
    let sut = PlaybackService()
    sut.setup(libraryService: libraryService, streamResolver: resolver ?? ResolverStub(source: source))

    return try sut.getPlayableChapters(folder: folder)
  }

  /// The volume's link is resolved once per load, not once per book
  func testAVolumesLinkIsResolvedOncePerLoad() throws {
    let resolver = CountingResolver(source: .audiobookshelfItem(server: server, itemId: "li_1"))

    let chapters = try playableChapters(
      of: item("Vol", type: .bound, resources: [absResource()]),
      source: nil,
      resolver: resolver
    )

    XCTAssertEqual(chapters.count, 2)
    XCTAssertTrue(chapters.allSatisfy(\.isStreamed))
    XCTAssertEqual(resolver.calls, 1)
  }

  func testAVolumesBooksStreamThroughTheVolumesLink() throws {
    let source = ExternalStreamSource.audiobookshelfItem(server: server, itemId: "li_1")

    let chapters = try playableChapters(of: item("Vol", type: .bound, resources: [absResource()]), source: source)

    XCTAssertEqual(chapters.map(\.streamLookup), [
      lookup(.volumeBook(fileName: "Disc 1 - 01.mp3", position: 0, bookCount: 2)),
      lookup(.volumeBook(fileName: "Disc 2 - 01.mp3", position: 1, bookCount: 2)),
    ])
    XCTAssertEqual(chapters.first?.externalHeaders, [:], "no token kept with the chapter: it would expire there")
    XCTAssertTrue(chapters.allSatisfy { $0.isStreamed && !$0.hasUnresolvedExternalHost })
  }

  /// No saved server for the volume's link: its books say which server to add.
  func testAVolumeWithoutItsServerNamesItForEveryBook() throws {
    let chapters = try playableChapters(of: item("Vol", type: .bound, resources: [absResource()]), source: nil)

    XCTAssertTrue(chapters.allSatisfy { !$0.isStreamed })
    XCTAssertEqual(chapters.map(\.unresolvedHost?.address), ["https://abs.example.com", "https://abs.example.com"])
  }

  /// Its address isn't saved here, but a server signed in to may have it: it's asked for as it plays, and if none does,
  /// its books still say which server to add
  func testAVolumeOfNoSavedAddressIsAskedFor() throws {
    let source = ExternalStreamSource.audiobookshelfItem(server: nil, itemId: "li_1")

    let chapters = try playableChapters(of: item("Vol", type: .bound, resources: [absResource()]), source: source)

    XCTAssertTrue(chapters.allSatisfy(\.isStreamed))
    XCTAssertEqual(chapters.map(\.unresolvedHost?.address), ["https://abs.example.com", "https://abs.example.com"])
  }

  /// A plain folder's books are separate items: its link, if any, isn't theirs.
  func testAPlainFolderDoesntLendItsLink() throws {
    let source = ExternalStreamSource.audiobookshelfItem(server: server, itemId: "li_1")

    let chapters = try playableChapters(of: item("Vol", type: .folder, resources: [absResource()]), source: source)

    XCTAssertTrue(chapters.allSatisfy { $0.streamLookup == nil && !$0.hasUnresolvedExternalHost })
  }

  /// One Jellyfin URL serves a whole item, so a volume's books can't play it.
  func testAJellyfinURLIsntLentToAVolumesBooks() throws {
    let source = ExternalStreamSource.url(URL(string: "https://jelly.example.com/stream")!, headers: [:])

    let chapters = try playableChapters(of: item("Vol", type: .bound, resources: [absResource()]), source: source)

    XCTAssertTrue(chapters.allSatisfy { !$0.isStreamed })
  }

  // MARK: - Downloads (Android's DownloadFileProcessorTest)

  private func planner(
    source: ExternalStreamSource?,
    answer: ExternalStreamFiles,
    books: [SyncableItem] = [],
    headers: ExternalStreamHeaders = .headers(["Authorization": "Bearer t"])
  ) -> (MediaServerDownloadPlanner, LookupStub) {
    let lookup = LookupStub(answer: answer, headers: headers)
    return (
      MediaServerDownloadPlanner(streamResolver: ResolverStub(source: source), streamLookup: lookup, volumeBooks: { _ in books }),
      lookup
    )
  }

  private let absSource = ExternalStreamSource.audiobookshelfItem(
    server: ExternalStreamServer(connectionID: "c1", url: URL(string: "https://media.example.com/abs")!),
    itemId: "li_1"
  )

  private func syncBook(_ relativePath: String, rank: Int) -> SyncableItem {
    SyncableItem(
      relativePath: relativePath,
      remoteURL: nil,
      artworkURL: nil,
      originalFileName: (relativePath as NSString).lastPathComponent,
      title: "t",
      details: "d",
      speed: nil,
      currentTime: 0,
      duration: 10,
      percentCompleted: 0,
      isFinished: false,
      orderRank: rank,
      lastPlayDateTimestamp: nil,
      type: .book,
      uuid: relativePath
    )
  }

  /// A volume downloads all its books with one lookup, each with the volume's server auth, and
  /// gets a folder to land them in.
  func testAVolumeDownloadsEveryBookFromOneLookup() async throws {
    let (sut, lookup) = planner(
      source: absSource,
      answer: .answered(Array(threeFiles.prefix(2)), on: server),
      books: [syncBook("Vol/Disc 2 - 01.mp3", rank: 1), syncBook("Vol/Disc 1 - 01.mp3", rank: 0)]
    )

    let downloads = try await sut.downloads(for: item("Vol", type: .bound, resources: [absResource()]), resource: absResource())

    XCTAssertEqual(lookup.calls, 1)
    XCTAssertEqual(lookup.timeouts, [ExternalStreamLookupTimeout.download], "a download's lookup waits longer than playback's")
    XCTAssertEqual(downloads.map(\.remoteURL.relativePath), ["Vol", "Vol/Disc 1 - 01.mp3", "Vol/Disc 2 - 01.mp3"])
    XCTAssertEqual(downloads[1].remoteURL.url.absoluteString, "https://media.example.com/abs/api/items/li_1/file/1")
    XCTAssertEqual(downloads[2].remoteURL.headers?["Authorization"], "Bearer t")
    XCTAssertNotNil(downloads[1].lookup, "a replaced file can be looked up again")
  }

  /// The lookup went through, but there's no token to download with: it says so instead of sending a request
  /// that would only get a 401
  func testADownloadWithoutATokenSaysWhy() async {
    for (headers, expected) in [
      (ExternalStreamHeaders.sessionExpired, MediaServerDownloadError.sessionExpired),
      (.unreachable, .unreachable),
    ] {
      let (sut, _) = planner(source: absSource, answer: .answered([threeFiles[0]], on: server), headers: headers)
      do {
        _ = try await sut.downloads(for: item("Book.mp3", type: .book), resource: absResource())
        XCTFail("expected \(expected)")
      } catch {
        XCTAssertEqual(error as? MediaServerDownloadError, expected)
      }
    }
  }

  /// It downloads from the server that has it. On none, it's for the caller to look in the cloud, which a server that
  /// doesn't answer can't hold back for the 30 s of a server known to have it
  func testADownloadOfNoSavedAddressComesFromWhoeverHasIt() async throws {
    let anywhere = ExternalStreamSource.audiobookshelfItem(server: nil, itemId: "li_1")
    let (sut, lookup) = planner(source: anywhere, answer: .answered([threeFiles[0]], on: saved("moved")))
    let download = try await sut.downloads(for: item("Book.mp3", type: .book), resource: absResource()).first
    XCTAssertEqual(download?.remoteURL.url.absoluteString, "https://moved/api/items/li_1/file/1")
    XCTAssertEqual(download?.lookup?.server, saved("moved"), "where its file is looked up again")
    XCTAssertEqual(lookup.headerRequests.map(\.connectionID), ["moved"])
    XCTAssertEqual(lookup.timeouts, [ExternalStreamLookupTimeout.playback])

    let (none, _) = planner(source: anywhere, answer: .missingServer)
    let downloads = try await none.downloads(for: item("Book.mp3", type: .book), resource: absResource())
    XCTAssertTrue(downloads.isEmpty)
  }

  /// Asking again won't change these: the download is refused, not retried.
  func testAnItemTheServerNoLongerHasOrAMultiFileBookHasNothingToDownload() async {
    for answer in [ExternalStreamFiles.answered([], on: server), .answered(threeFiles, on: server)] {
      let (sut, _) = planner(source: absSource, answer: answer)
      do {
        _ = try await sut.downloads(for: item("Book.mp3", type: .book), resource: absResource())
        XCTFail("expected no file for \(answer)")
      } catch {
        XCTAssertEqual(error as? MediaServerDownloadError, .noFile)
      }
    }
  }

  /// Each failed lookup says why, in the app's words rather than a URL error code.
  func testAFailedLookupSaysWhyTheDownloadCantStart() async {
    for (answer, expected) in [
      (ExternalStreamFiles.unreachable, MediaServerDownloadError.unreachable),
      (.sessionExpired(connectionID: "c1"), .sessionExpired),
      (.failed, .refused),
    ] {
      let (sut, _) = planner(source: absSource, answer: answer)
      do {
        _ = try await sut.downloads(for: item("Book.mp3", type: .book), resource: absResource())
        XCTFail("expected \(expected)")
      } catch {
        XCTAssertEqual(error as? MediaServerDownloadError, expected)
        XCTAssertNotNil((error as? LocalizedError)?.errorDescription)
      }
    }
  }

  func testADownloadSaysWhenTheSessionExpired() async {
    let (sut, _) = planner(source: absSource, answer: .sessionExpired(connectionID: "c1"))

    do {
      _ = try await sut.downloads(for: item("Book.mp3", type: .book), resource: absResource())
      XCTFail("expected an expired session")
    } catch {
      XCTAssertEqual(error as? MediaServerDownloadError, .sessionExpired)
    }
  }

  /// No saved server for the link: nothing to plan, and the caller says which server is missing.
  func testADownloadWithoutItsServerPlansNothing() async throws {
    let (sut, lookup) = planner(source: nil, answer: .answered(threeFiles, on: server))

    let downloads = try await sut.downloads(for: item("Book.mp3", type: .book), resource: absResource())

    XCTAssertTrue(downloads.isEmpty)
    XCTAssertEqual(lookup.calls, 0)
  }

  // MARK: - Helpers

  fileprivate static let itemJSON = """
    {"id": "li_1", "media": {"tracks": [{"index": 1, "ino": "111", "duration": 10, "metadata": {"filename": "01.mp3"}}]}}
    """

  private func streamFiles(_ tracksJSON: String) throws -> [ExternalStreamFile] {
    let tracks = try JSONDecoder().decode([AudiobookShelfAPIItem.Media.Track].self, from: Data(tracksJSON.utf8))

    return AudiobookShelfAPIItem.Media.Track.streamFiles(itemId: "li_1", tracks: tracks)
  }
}

/// `@unchecked Sendable`: a test double whose knobs are set before use; the lookup reads it from
/// one task at a time.
private final class StreamHTTPStub: IntegrationHTTPClient, @unchecked Sendable {
  private let status: Int
  private let body: String
  private let error: Error?
  private let delay: TimeInterval
  private(set) var requests = [URLRequest]()

  init(status: Int = 200, body: String = "", error: Error? = nil, delay: TimeInterval = 0) {
    self.status = status
    self.body = body
    self.error = error
    self.delay = delay
  }

  func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    requests.append(request)
    if delay > 0 {
      try await Task.sleep(for: .seconds(delay))
    }
    if let error {
      throw error
    }

    return (
      Data(body.utf8),
      HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    )
  }

  func redirectLocation(for request: URLRequest) async throws -> URL {
    throw URLError(.unsupportedURL)
  }
}

/// Several servers, each answering as its host says
private final class HostsHTTPStub: IntegrationHTTPClient, @unchecked Sendable {
  enum Answer {
    case item
    case status(Int)
    case unreachable
    /// Never answers, not even to a cancelled request
    case silence
  }

  private let answers: [String: Answer]
  private let asked = OSAllocatedUnfairLock(initialState: Set<String>())
  var hosts: Set<String> { asked.withLock { $0 } }

  init(answers: [String: Answer]) {
    self.answers = answers
  }

  func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let host = request.url?.host() ?? ""
    asked.withLock { _ = $0.insert(host) }
    let response = { (status: Int) in HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)! }
    switch answers[host] {
    case .item:
      return (Data(MediaServerStreamsTests.itemJSON.utf8), response(200))
    case .status(let status):
      return (Data(), response(status))
    case .silence:
      try await Task.sleep(for: .seconds(60))
      throw URLError(.timedOut)
    case .unreachable, nil:
      throw URLError(.cannotConnectToHost)
    }
  }

  func redirectLocation(for request: URLRequest) async throws -> URL {
    throw URLError(.unsupportedURL)
  }
}

/// Answers every lookup and every request for headers the same way, recording them.
final class LookupStub: ExternalStreamLooking, @unchecked Sendable {
  private let answer: ExternalStreamFiles
  private let headers: ExternalStreamHeaders
  private(set) var calls = 0
  private(set) var timeouts = [TimeInterval]()
  /// The saved server each lookup was for
  private(set) var connectionIDs = [String?]()
  private(set) var headerRequests = [(connectionID: String, timeout: TimeInterval)]()

  init(answer: ExternalStreamFiles, headers: ExternalStreamHeaders = .headers(["Authorization": "Bearer t"])) {
    self.answer = answer
    self.headers = headers
  }

  func files(
    ofItem itemId: String,
    on server: ExternalStreamServer?,
    timeout: TimeInterval
  ) async -> ExternalStreamFiles {
    calls += 1
    timeouts.append(timeout)
    connectionIDs.append(server?.connectionID)
    return answer
  }

  func headers(
    forConnection connectionID: String,
    afterRejecting rejected: [String: String]?,
    timeout: TimeInterval
  ) async -> ExternalStreamHeaders {
    headerRequests.append((connectionID, timeout))
    return headers
  }
}
