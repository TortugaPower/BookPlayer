# Player · audio · sleep timer

The ground truth for the player: this folder, and the code around it that has to follow it, `RemoteFileReader`
(`Shared/Integrations/`), the video surfaces and `PhonePlayerPlatform` (`BookPlayer/Player/`), and the watch's
`LocalPlayback/`. The root `CLAUDE.md` covers the rest of the app, with what code outside the player has to know about
it. When you change an invariant described here, update this file in the same PR.

`PlayerManager.swift` is `@MainActor public final class PlayerManager: NSObject, PlayerManagerProtocol,
ObservableObject` (~2000 lines), in both Kits: the phone and the watch play through the same core. It is the
highest-risk file in the app. The load, the engine and every callback into them run on the main actor, and so does
`PlayerManagerProtocol`, which every caller (the widget and the App Intents included) reaches from the main actor.
The four skip-interval statics are `nonisolated`.

## The Kit and the two apps

- **What each app supplies, behind `PlayerPlatform`** (`PhonePlayerPlatform` in the app target,
  `WatchPlayerPlatform` in the watch app): starting and ending the audio session; whether folder progress waits
  (the phone in the background, the watch always); the artwork for a book without a cover (the theme-coloured
  default on the phone, none on the watch); shake to resume (the phone only); and the autoplay settings (the phone's
  Settings › Autoplay, off while unset; the watch autoplays unless its player's toggle is off and always restarts
  finished books). The Kits are extension-safe only, so `UIApplication`, `ThemeManager`, Sentry and
  `ShakeMotionService` stay out of them. The watch passes `hasStreamingEnabled: { false }` (a media-server book
  plays its cloud copy there), and its `presentFailure` fills the player screen's alert (`PlaybackErrorPresenter`,
  with the phone's wording).
- **Only the public API leaves the Kit.** The engine-taking initializer and `PlaybackEngine` are internal; tests
  reach them through `@testable import BookPlayerKit`.
- Related services (protocols marked `/// sourcery: AutoMockable`): `SpeedService` (per-book vs global speed),
  `ShakeMotionService`, `PlayerLoaderService`, `WidgetReloadService`. `PlayerManagerProtocol` is AutoMockable but
  its mock does **not** reproduce `ObservableObject`/`@Published` — Combine-dependent tests need the concrete class.

## The state machine

- **Three values are the player's state machine, and each answers one question.** `ItemLoad`: how far the chapter's file
  got. `PlayIntent`: whether a play is waiting for it, and who asked. `ClockState`: whether to believe the player's clock.
  A new fact goes into one of them, never into a flag beside them (the two limits below only count). What the engine alone knows about a `.ready` file (it
  failed since, its server is away) is asked when a play comes, `engine.itemHasFailed` and `itemIsWaitingForServer`.

  | `ItemLoad` from | to | when |
  |---|---|---|
  | any | `.resolving` | `loadChapterMetadata`, the only way to load a file: finds it (`resolveSource(for:forceRefresh:)`: on disk, a cloud URL, a media server's stream) |
  | `.resolving` | `.loading` | found, and handed to the engine |
  | `.resolving` | `.failed` | not found: the alert (for a media server's failure, only if a play was wanted). None for a request cancelled underneath, nor for a chapter without a duration (`.bookReady` with `loaded: false`) |
  | `.loading` | `.ready` | the engine can play it: starts if `PlayIntent` wants it to |
  | `.loading` | `.resolving` or `.failed` | the engine can't: again while `RetryBudget` allows, else the alert |
  | `.ready` | `.resolving` or `.failed` | a stream can't go on, its server having refused the rest: out of audio (`.ranOut`), or found so by a play. Reloaded (`reloadRefusedStream`), else the alert |
  | `.resolving` | `.empty` | a pause |
  | any | `.empty` | stop, a new book, a media-services reset |

  - **Every reload the player makes by itself has a limit**, or it can ask a server for ever (12 times a second, seen in
    the app): `RetryBudget` before a file is ready (one cloud-URL refresh, one stream retry; every play refills it),
    `reloadRefusedStream` after (once per spot, 10 s around it). Only what's asked for from outside, `play(origin:)` and
    `load(_:intent:)`, clears that spot: the play that follows a load becoming ready is still the same request.
  - Leaving a state cancels what it holds (its `didSet`), except a resolve handing its file to the engine and a load
    becoming ready. A pause lets an engine load finish silently.
  - A play reloads the book on `.empty`/`.failed` (and on a stream that failed after it was ready), waits on this
    chapter's file resolving or loading, loads this chapter's file when the state holds another, and plays on `.ready`.
  - The 1 s tick only counts in `.ready`.

## Plays

- **Every play says who asked for it.** `load(_:intent:)` and `loadPlayer(_:intent:)` take a `PlayIntent`
  (`.idle` or `.wantsToPlay(.user / .system / .autoplay)`), and the origin is kept through the load. Only a user play
  arms the remembered sleep timer (`handleAutoTimer`), which restarts a running countdown; a start the player makes
  on the book it has (an interruption ending, a bound book's next file, a sync reload, the CarPlay Now Playing
  claim) passes `.system`, and autoplay into the next book `.autoplay`, which acts as `.system` except that it asks
  the server first. A user play on a finished book that is still loaded (the player at its end) starts it over from
  the first chapter; any other play leaves it at the end. Facts about a pending play live in the intent and go with
  it when a pause, a stop or a failed load sets it back to `.idle`: no side flags.
- **The play-time check** (decided 2026-11-21, revised 2026-12-01/02): a play the user starts (`.user`, on the
  phone and the watch, which sends its plays to the server too) and autoplay into the next book (`.autoplay`, from
  `playNextItem`: another book) first ask the server for that book (`SyncService.newerPlay`,
  `GET /v1/library?relativePath&uuid&noLastItemPlayed=true`). The request gives up after 2 s without an answer
  (`LibraryAPI.item`'s `timeout`, set as `URLRequest.timeoutInterval`, which counts silence: on a warm connection
  that's 2 s in all, while a slow connection setup can stretch it; kept, decided 2026-12-02), and the play then
  starts from here: an answer later than that is dropped, never applied mid-playback (decided 2026-12-02). A pause
  cancels the request with the play. A strictly newer play elsewhere, in whole seconds, both cut down as the server
  stores them, moves the book there
  with `jumpTo` before it starts, leaving the skip bookmark a seek does at this device's spot (decided
  2026-12-02). The book's own `lastPlayDate` is what it compares with, which only a play stamps. Uuids compare
  ignoring case: a book made on this device keeps its uppercase `UUID().uuidString` until a list's sync stores the
  server's lowercase one (`LibraryService.updateInfo`). A book whose uuid
  is still a placeholder doesn't ask (`Constants.isRealUuid`). Nothing waits for a list's fetch in flight any
  more (the old `PlaybackSyncProgressDelegate`, removed 2026-12-02): the check covers the book being played, and
  a fetch landing after the play stamped the book finds it newest, so it neither reloads nor replaces it. The
  player's other own plays go on with the same book and don't ask: an interruption ending, a bound book's or
  volume's next file, repeat, a sync reload, the CarPlay Now Playing claim; nor does the play that waited for the
  other file a check moved into (`.wantsToPlay(origin, movedToNewerPlay: true)`, which only the player sets). A
  plain folder of parts asks at each part. A failed request plays from here.

## The engine and the streams it plays

- **Only the engine and the video surfaces touch `AVPlayer`.** `PlayerManager` drives playback through
  `PlaybackEngine` (`AVPlayerEngine`): items (`load(_ source:events:)`, `unload()`), play, pause, rate, seeks, the
  clock, volume, the periodic and boundary time observers and the status publisher. A `PlaybackSource` is an
  `AVURLAsset` AVFoundation reads by itself, or a `.remoteFile` the app reads (next bullet). A load reports `.ready` or
  `.failed` once, then `.ended` (or `.ranOut`, a `.remoteFile` that stopped short), on the main queue and never before
  `load` returns, and only for the engine's own item; cancelling or releasing its `EngineLoad` stops them. The engine makes **exactly one `AVPlayer` at a time** and replaces it with `rebuild()` on
  `mediaServicesWereReset` and on `.failed`; it moves its time observers to the new player and keeps
  `statusPublisher` the same, so subscribers survive. After a reset `PlayerManager` also drops the loaded item, which
  the new player doesn't have, so the next play loads it again. Video gets the player from `getAVPlayer()`
  (`engine.videoPlayer`) and re-attaches on view updates.
- **The app reads AudiobookShelf streams itself**, on the phone: their token lasts an hour, AVPlayer keeps the headers it
  was given, and a 401 mid-stream never fails its item (it stays ready with no error and waits for good). Two parts, kept
  apart so that the first outlives AVPlayer:
  - `RemoteFileReader` (`Shared/Integrations/`) reads byte ranges of one file, and knows nothing about who plays them:
    keep AVFoundation out of it. It asks for the headers on every request, and for others after a 401. Once `keepsTrying`
    is on it waits out a dropped connection or a server that's away (network errors, 408, 429, 5xx, a token that can't be
    refreshed yet), up to 10 s between tries, going on from the last byte (20 s without one and the connection counts as
    dropped); what asking again won't change ends the read (`Failure.sessionExpired`, `.refused`, a server no longer
    saved included). It has its own ephemeral `URLSession`: no cache and no cookies.
  - `StreamAssetLoader` (`Shared/Player/`) passes AVPlayer's requests on to it (`AVAssetResourceLoaderDelegate`, on an asset
    whose URL has a scheme of ours). Until the item is ready a failure ends the request, so the load fails as any other
    and gets its retry; the engine reports the reader's error, since AVFoundation replaces it with one of its own.
    After that the refused request stays open and `failure` holds why.
  - AVPlayer can have an hour of audio by then, so the engine reports `.ranOut` only when `failure` is set and the player is
    waiting with nothing left to play, never while paused. "Nothing left" is `hasAudioLeft`, not `isPlaybackBufferEmpty`
    alone, which goes back to false after a skip past what an MP3 has loaded. With a little left it tells AVPlayer to
    play that: once it has run dry, AVPlayer waits for more than the seconds that came before the refusal, in silence.
    `PlayerManager` then loads the book again (`reloadRefusedStream`),
    rebuilt from the library, where it stopped (`reloadBookInPlayer`): that finds a file replaced on the server or a
    server removed and added back, the cloud copy, or the Sign In alert. It isn't `load(_:intent:)`, which stops playback,
    ends an end-of-chapter timer and starts from the saved position, up to 2 s old.
  - A server that's away is waited for without end, so a play the user asks for while nothing is left to play
    (`itemIsWaitingForServer`) loads the book again too: the cloud copy, or the alert. Other plays (a call ending) go on
    waiting.
  - An asset holds its loader weakly and a `URLSession` is only freed once invalidated: the `EngineLoad` keeps the loader and
    closes it.
  - Not for a Jellyfin server saved at one address, whose token doesn't expire: AVFoundation gets its headers
    (`AVURLAssetHTTPHeaderFieldsKey`). One saved at several streams this way too, from the address that answers. The watch
    streams from no media server, and its AVPlayer couldn't be fed by the app (`AVAssetResourceLoader` is unavailable there).

## The book in the player

- **Invariant — every `currentItem` reassignment must be followed by `bindPlayableChapterSubscription`** (4 call
  sites: `load`, `loadRemoteURLAsset`, `reloadCurrentItem`, `reloadBookInPlayer`). Missing it silently breaks the end-of-chapter sleep
  timer and the Now Playing chapter title (the `.chapterChange` notification is posted from that sink).
- **Named single-purpose cancellables**, each `.cancel()`'d before rebind (distinct from the multi-sink
  `disposeBag`): `playableChapterSubscription`, `isPlayingSubscription`, `nowPlayingClaimSubscription`. Match this
  pattern; don't convert a named rebind-able subscription into a `disposeBag` entry.
- **A move or rename of the book playing reloads it.** `PlayableItem` and `PlayableChapter` keep the paths they
  were built with, and the player saves progress, speed, bookmarks and the finish through them, so after
  `LibraryService.renameFolder` or `moveItems` changed them those saves found nothing. Both post
  `.libraryPathsChanged` once saved; `reloadCurrentItemIfMoved` compares the book's stored path, found by its uuid
  (ignoring letter case: a book made here keeps its uppercase uuid in the player after a list's sync stores the
  server's lowercase one), with the one it holds, rebuilds the item at the new one, and points the loaded file's `ItemLoad` at it, so
  nothing reloads. It then observes the chapter ends again (`handleChapterEnd` compares chapters, paths
  included, so the old observer would never end the end-of-chapter timer) and stores the moved book for the
  widgets (the move pruned its old path).

## Seeks, chapter ends and skips

- **Invariant — every `PlayerManager` seek goes through `seekPlayer(to:recoveries:)`**, never `engine.seek`
  directly. Until the latest seek completes, `clockState` is `.seeking` and `updateTime()` drops readings, which
  are still the position being left. Recording one makes a landing near the file start look like the iOS 27
  snap-back (`PlayerTimeSample`), and the clock recovery seeks back over it (GH #1641). The completion then runs
  `updateTime()` once: a paused player sends its only tick for the seek before it lands, so without that call the
  player screen and Now Playing keep the old position.
- **Chapter ends are observed, not polled.** When a file reaches the player, `observeChapterEnds(inFileOf:)`
  registers engine boundary observers at the ends of the chapters in that file, all but its last, which
  `playerDidFinishPlaying` takes. With the end-of-chapter timer on, a crossing (`handleChapterEnd`) saves the next
  chapter's start plus 10 ms (`chapterParkLead`), moves `currentChapter` (which ends the timer and pauses) and parks
  there with a **precise** seek. Exactly on the start is a tie: `start + duration` can round past the next start, so
  a book rebuilt from the saved time reopens in the ended chapter, and a precise seek reads back up to 1 ns early; a
  default seek can land milliseconds early. Any of those makes the resume cross the end again (GH #1486). AVPlayer
  also reports a crossing when playback starts exactly on a boundary (after Smart Rewind back to a chapter's start),
  so `handleChapterEnd` acts only while `currentChapter` is still the chapter that ended; re-setting `currentChapter`
  publishes again and would end the re-armed timer at once. Smart Rewind skips rewinds under 0.1 s, and
  `reloadCurrentItem` re-registers the ends. Chapter titles still follow the 1 s tick.
- **Two kinds of time skip** (decided 2026-12-23). `forward()`/`rewind()` are a press of a skip button: the interval
  in Settings, stopping at the chapter's limits (a rewind passes the start only from within 3 s of it), or a whole
  chapter when Settings says so. `skip(by:)` is an amount the user stated (the Siri intents, Shortcuts, a URL's
  `interval`, an amount in a remote skip command): exact, across chapters, and it never plays or pauses. A time skip
  of either kind that reaches the book's end lands 2 s before it, so a playing book plays out and finishes by the
  usual path, autoplay included, and a paused one stays there, paused.
- **A remote skip command says how far.** The system's button sends the interval in Settings, and Siri the amount it
  heard ("rewind 10 minutes" → 600), so an interval equal to the one in Settings is a press (`forward()`/`rewind()`)
  and any other is exact (`skip(by:)`). Decided 2026-12-23: the same amount said to Siri counts as a press, since
  nothing tells them apart, and a plain "skip forward", which Siri sends as 15 s of its own, moves 15 s: no special
  case for it. So the button must always send the current setting: `SkipRemoteCommands` alone sets
  `preferredIntervals`, and follows the setting wherever it's changed.
  A button set to skip chapters turns its skip command off, so that next/previous track take its place, and Siri then
  doesn't send an amount said up front: asked to rewind 10 minutes, it read out what was playing (seen on iOS 27.3).
  The Siri intents, which ask for the amount, don't depend on the setting.

## Audio session and sleep timer

- **AVAudioSession:** activated in `play()` through the platform (`.playback` / `.spokenAudio`; the watch adds
  `.longFormAudio` and awaits `activate()`, which shows the route picker until Bluetooth headphones are chosen);
  deactivated through the platform ~0.1s after `.paused` (delay avoids clipping). An activation that finishes after
  its play was cancelled (a pause during the watch's picker, whose deactivation already ran) deactivates again.
  Interruption observer is **kept** on `.began` (so `.ended`+`.shouldResume` can resume) and removed on user
  pause/stop. `mediaServicesWereReset` re-applies the category and recreates the player.
  **Session-activation failure `fatalError`s in production on the phone** (only downgraded to a Sentry capture on
  TestFlight) — a real crash surface. On the watch a failure shows the error and the play goes on.
- `SleepTimer.swift` is a **singleton** (`.shared`) with `@Published state` (`.off / .countdown / .endOfChapter`).
  Countdown uses a `Timer.publish` subscription; `.endOfChapter` observes `.chapterChange`/`.bookEnd`. `reset()`
  cancels the subscription and removes observers, and `setTimer` always resets first. It emits three publishers
  consumed by `PlayerManager` (threshold volume-fade, end→pause, turned-on→`.sleep` bookmark; shake-to-resume via
  `PlayerPlatform`, `ShakeMotionService` on iOS, none on the watch).

## Tests

- **Characterization tests pin load and playback** (`PlayerManagerCharacterizationTests`). They inject
  `ControlledPlayer` / `ControlledPlayerItem` (`BookPlayerTests/Support/PlayerTestDoubles.swift`) through the
  `engine` init parameter (an `AVPlayerEngine(makePlayer:makePlayerItem:)`), and every test ends checking each item's
  `status` observers were added and removed in pairs. Known bugs are asserted correct inside `XCTExpectFailure`; a fix makes
  that expectation fail, so remove it in the same change.
