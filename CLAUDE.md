# BookPlayer (iOS / watchOS)

Open-source audiobook player for iOS and watchOS. Swift, **hybrid UIKit-Coordinators + SwiftUI (MVVM)**.
Companion to the Android app; both share the **BookPlayer backend** (auth, per-user cloud sync, subscriptions).
Handles **offline audio playback, background/lock-screen playback, cloud sync, auth, and paid entitlements** —
so the highest-severity defects are in **memory/concurrency, player & AVAudioSession lifecycle, thread-correct
persistence, and auth/entitlement handling**. Default branch: **`develop`**.

> This file is the **architecture & conventions ground truth**. It is read by human reviewers and by the
> automated PR reviewer (`.github/workflows/claude-review.yml`, which loads `.github/claude/review-guide.md`
> as its rubric and this file as the codebase reference). Keep it accurate; a stale claim here becomes a bad
> review. When you change an invariant described here, update this file in the same PR.
> The player's part is in `Shared/Player/CLAUDE.md`, under the same rule.

---

## ⚠️ Repo layout gotcha (read this first)

The on-disk tree is deeply misleading. Before judging *where* code should live, know this:

- **Main app source lives under the nested `BookPlayer/BookPlayer/`** directory: `Player/`, `Settings/`,
  `Profile/`, `Library/`, `Search/`, `Import/`, `Loading/`, `SecondOnboarding/`, `Coordinators/`, `Services/`,
  `Utils/`, `AppIntents/`, and the media-server integrations `Jellyfin/`, `AudiobookShelf/`, `Hardcover/`.
- **The `BookPlayerKit` framework compiles the top-level `Shared/` folder.** The `BookPlayerKit/` directory
  itself only holds `BookPlayerKit.h` + `Info.plist`. Everything cross-target lives in `Shared/` and is `public`.
- **`Shared/` is compiled into BOTH `BookPlayerKit` (iOS) and `BookPlayerWatchKit` (watchOS).** Every file in
  `Shared/` therefore has **two** `PBXBuildFile` entries — one per framework. Adding a `Shared/` file to only
  one target breaks the watch build.
- **The top-level `Player/`, `Services/`, `Coordinators/`, `Library/` folders are EMPTY STUBS — ignore them.
  Never add files there.** Real code is under `BookPlayer/BookPlayer/…` or `Shared/`.
- **Dead code to ignore:** `BookPlayer/RootViewController.swift` references `BaseViewController`/`BaseViewModel`,
  which **do not exist** in the repo — it is orphaned, not part of the live SwiftUI flow.

---

## Targets & dependency rule

Nine native targets in `BookPlayer.xcodeproj` (no `Package.swift`, no app `.xcworkspace`):

| Target | Product / type | Role | Source |
|---|---|---|---|
| `BookPlayer` | "Audiobook Player" · app | iOS app | `BookPlayer/BookPlayer/…` |
| `BookPlayerKit` | framework (iOS) | Shared framework | top-level `Shared/` |
| `BookPlayerWatchKit` | framework (watchOS) | Shared framework | top-level `Shared/` (same files) |
| `BookPlayerWatch` | app (watchOS) | Watch app | `BookPlayerWatch/` |
| `BookPlayerWidgetsPhone` | app-extension | iOS widgets | `BookPlayerWidgets/` (`Phone/` + `Shared/`) |
| `BookPlayerWidgetsWatch` | app-extension | watchOS widgets/complications | `BookPlayerWidgets/Shared/` |
| `BookPlayerShareExtension` | app-extension | Share-sheet import | `BookPlayerShareExtension/` |
| `BookPlayerTests` | "Audiobook PlayerTests" · unit-test | Unit + perf tests | `BookPlayerTests/` |
| `BookPlayerUITests` | UI-test bundle | **Release check only** (never CI), see below | `BookPlayerUITests/` |

**Deployment targets:** iOS **26.0** for every iOS target, watchOS **10.0** for the watch app, `BookPlayerWatchKit`
and the watch widgets. An `#available(iOS 18…26)` check is dead code on iOS, but `Shared/` and the shared widget
files also compile for watchOS 10, so an iOS-only API there still needs its `#if os(iOS)` / availability guard.

**Dependency rule:** app → `BookPlayerKit` (`import BookPlayerKit`). `Shared/` must **not** import app-layer
types — that breaks the framework boundary and is a 🔴 finding. Watch/shared code selects the framework with:

```swift
#if os(watchOS)
import BookPlayerWatchKit
#else
import BookPlayerKit
#endif
```

Do **not** "fix" or collapse these conditional imports — they are the mechanism that lets one shared codebase
compile for both platforms. There is no SiriKit Intents extension: its custom intents were replaced by App Intents
(decided). Shortcuts built with the old SiriKit "Sleep Timer" action don't migrate and stop working; the
`CustomSleepTimerIntent`, `EndChapterSleepTimerIntent` and `CancelSleepTimerIntent` App Intents cover it. Time Listened
widgets do migrate: `TimeListenedConfigurationIntent` adopts `CustomIntentMigratedAppIntent` (`intentClassName`
"PlayAndSleepActionIntent"), and the system carries settings over by parameter name and type (`sleepTimer`, `autoplay`)
and `SleepTimerOption` case name. Renaming any of them silently drops what people chose. Without that conformance, a
widget set up with SiriKit freezes and can't be edited until it's re-added.
SiriKit **media** (`INPlayMediaIntent`) is still SiriKit, handled in the app (see "Playback suggestions").

### Dependencies (SPM, declared inside `project.pbxproj`)

RevenueCat (`purchases-ios`, ~5.78), Sentry (`sentry-cocoa`, **exact 8.36.0**), Kingfisher (~8.10),
JellyfinAPI (`jellyfin-sdk-swift`, ~1.0), Get (~2.2), MarqueeLabel (~4.0.5), DeviceKit (~5.1),
IDZSwiftCommonCrypto (~0.13.1), Themeable (~3.0), ZipArchive (~2.3), DirectoryWatcher (~2.8.6),
BrowserDrop (`TortugaPower/SwiftBrowserDrop`, ~2.0; the Transfer from Computer server).
`BlurHashDecode.swift` is vendored (SwiftLint-excluded). RevenueCat + Kingfisher link into the **frameworks**;
most others link into the **app**. JellyfinAPI and Get link into the app, both frameworks and `BookPlayerTests`, so
Xcode builds each as one dynamic `…_PackageProduct.framework` that the app embeds: one copy of their types (an
`APIError` thrown inside BookPlayerKit matches the app's `catch`), not a static copy per binary. The watch app
(`BookPlayerWatch`) links both too, only so that it embeds them: Xcode copies a `…_PackageProduct.framework` into an
app only when that app target links the package itself, and a package linked by `BookPlayerWatchKit` alone left the
watch app without it (6.0.0: every watch died at launch, dyld "Library not loaded: @rpath/Get_…_PackageProduct").
Runs from Xcode and on the simulator hide this, since Debug builds add an absolute rpath to the build folder's
`PackageFrameworks`; the release check's bundle check (below) catches it. SwiftLint runs as a build-phase run-script; **Sourcery is run manually** (not
a build phase) and its output is committed.

---

## Build, CI & tooling (what the tools own — don't hand-police it)

- **CI** (`.github/workflows/ci.yml`): runner `xcode-27` (GitHub's preview image), **Xcode 27.1**
  (`/Applications/Xcode_27.1.app`, set with `xcode-select`). Xcode 27.1 is required: the upload code calls iOS 27
  SDK APIs behind `#available` (`BGTaskScheduler.submitTaskRequest`), which Xcode 26 can't compile, and the player
  uses the iOS 27.1 SDK's `ArrangementView` (`PlayerListPanel`), which Xcode 27.0 can't. It copies
  `Debug.template.xcconfig` → `Debug.xcconfig`, resolves SPM, resets the simulators, then `build-for-testing` and
  `test-without-building` with the **`Unit Tests`** test plan, `-only-testing:BookPlayerTests`, simulator
  `iPhone 17`. Triggers on push to `main`/`develop` and PRs to `develop`. Release builds come from Xcode Cloud
  (`ci_scripts/`), whose Xcode version is set in App Store Connect and must be 27.1 too.
- **Release check** (`scripts/release-check/release_check.py`): run locally by the iOS release skill before a
  release is tagged, **never by CI**. It builds the **Release** configuration for the simulator through the shared
  `ReleaseCheck` scheme (CI's `BookPlayer` scheme and `Unit Tests` plan don't include `BookPlayerUITests`). Before
  any simulator, `missing_frameworks` reads the built bundle with `otool`: every app and extension in it (the
  embedded watch app and its widgets included, which no scenario launches) must find each library it loads, resolved
  through its rpaths as dyld does, inside its own app (the watch app is installed alone, so the iPhone app's
  `Frameworks/` doesn't count) and ignoring rpaths outside the bundle. A miss fails the check at once. It then runs
  four scenarios per supported iOS major (deployment target → SDK, minus the script's `SKIPPED_MAJORS`): fresh
  launch, import, playback, and upgrade from the previous release (cached in `~/Library/Caches/BookPlayerReleaseCheck/`).
  A failure with a crash report fails at once; one without gets a single retry on a reset simulator and is
  reported as "passed on retry" if it then passes (simulators flake; a crash never gets a second chance). If the
  *previous* release crashes on an iOS version, the upgrade there starts from the release before it (its users never
  had data in the crashing one), and is reported as not tested if that one crashes too. It exists because 5.22.1
  crashed at launch on iOS < 27 while every check ran on iOS 27. The tests find the UI by four
  `accessibilityIdentifier`s (`library.row.<relativePath>`, `miniPlayer.info`, `player.playPause`,
  `player.currentTime`) and by the English labels "Done" (Import sheet) and "Library" (placement prompt); keep
  `BookPlayerUITests/ReleaseCheckUITests.swift` in step when changing those.
  The upgrade scenario drives the *previous* release with labels only, since older builds lack the identifiers,
  and runs it on the frameworks it embeds: its copy of the `.xctestrun` drops the candidate's `DYLD_*` paths, or a
  symbol the candidate removed from `BookPlayerKit` would stop the old app at launch.
- **Sentry releases** (`ci_scripts/ci_post_xcodebuild.sh`): Xcode Cloud uploads every archive's dSYMs with Sentry
  CLI v4 (`sentry debug-files upload`), pinned in the script: https://sentry.io/get-cli/ switched to v4 on its own in
  December 2026 and broke the v3 `sentry-cli` call (release build 194). For an
  archive of a `release-*` branch, `ci_scripts/sentry_release_commits.py` also creates the Sentry release
  (`<bundle id>@<version>+<build>`, as the SDK names it: the bundle id and version from the archived app, the build
  from `$CI_BUILD_NUMBER`, since the archive still carries the project's build 1) and sends it every commit
  after the previous version tag as one list. Xcode Cloud's clone has no tags or history, so the tag comes from
  `git ls-remote` and the script first fetches the history it reads, from the same public URL (no build
  credentials): commits and trees, no file contents (about 2 s and 14 MB on the build machine). Not GitHub's API: without a token it allows 60 requests an
  hour per IP, which Xcode Cloud's machines share. Don't hand Sentry a ref range
  instead (`sentry-cli releases set-commits --auto`, `--commit A..B`): it keeps only the newest 100 commits (6.0.0
  had 103). With the commits attached, a `Fixes BOOKPLAYER-<id>` line (see Conventions) resolves the issue in that
  release. A failure here only prints a warning: this metadata never blocks a release. The script is the same file
  as the Android repo's `scripts/sentry-commits/` (change both); `--dry-run` reads everything and sends nothing, and
  CI runs its tests (`python3 -I -B -m unittest discover -s ci_scripts`).
- **Lint/format is enforced by tools — do NOT flag style they own.** `.swiftlint.yml` **disables**: `line_length`,
  `identifier_name`, `type_name`, `type_body_length`, `file_length`, `nesting`, `force_try`, `trailing_comma`,
  `trailing_newline`, `trailing_whitespace`, `switch_case_alignment`, `private_over_fileprivate`, `opening_brace`,
  `large_tuple`, `orphaned_doc_comment`, `todo`. Excludes `BookPlayer/Generated/AutoMockable.generated.swift`,
  `BookPlayerTests`, `BlurHashDecode.swift`.
- **SwiftFormat** (`.swiftformat`): 4-space indent, explicit `self` (`--self insert`), `--wraparguments afterfirst`,
  `--ifdef noindent`. A second Apple `swift-format` config (`.swift-format`) says 2-space / 120-col. **The two
  formatters disagree on indentation — do not flag indentation width.**
- **`force_try` / `try!` is allowed by lint in general.** Only flag it on **untrusted/remote/decoded data**
  (network, JSON, S3, server payloads), where a bad payload crashes the app.

---

## Architecture

### Boot sequence (UIKit → SwiftUI handoff)

1. `BookPlayer/AppDelegate.swift` (`@UIApplicationMain`): registers defaults, notification observers,
   background-refresh tasks, `MPRemoteCommandCenter` targets, RevenueCat, Sentry, and calls
   `AppServices.shared.setupCoreServices()` (async DI). It does **not** create the window (scene-based).
2. `BookPlayer/SceneDelegate.swift`: strongly owns `startingNavigationController` and a
   `LoadingCoordinator`; builds the `UIWindow`, calls `coordinator.start()`, sets the nav controller as root.
3. `LoadingViewController` → `LoadingViewModel.initializeDataIfNeeded()` → `DataInitializerCoordinator`
   (`@MainActor`) awaits `AppServices.shared.setupCoreServicesTask`, handles CoreData errors / backup restore,
   runs one-time first-launch defaults, then fires `onFinish`.
4. `LoadingCoordinator.didFinishLoadingSequence()` force-unwraps `AppServices.shared.coreServices!`, builds
   `MainCoordinator`, retains it, and calls `start()`.
5. `MainCoordinator.start()` hosts SwiftUI `MainView` inside `AppHostingViewController` (a `UIHostingController`
   subclass that only overrides orientation) and **modally presents it full-screen** over the loading nav
   controller. `MainView` is a `TabView` (Library / Profile / Settings / Search, on every device) with the mini
   player as the native tab bottom accessory and a `.fullScreenCover` for the player. From iOS 26.1 an
   accessory with empty content still shows as an empty bar, so its visibility goes through
   `tabViewBottomAccessory(isEnabled:)` (`MiniPlayerModifier`), never through emptying the content.

**Invariant:** the strong chain `SceneDelegate → LoadingCoordinator.mainCoordinator → MainCoordinator` is the
only thing keeping `MainCoordinator` alive — don't sever it. Boot ordering matters: several call sites
force-unwrap `AppServices.shared.coreServices!`, relying on `DataInitializerCoordinator` having awaited setup
first. Reordering boot risks a launch crash.

### Dependency injection — `BookPlayer/Utils/AppServices.swift`

- `@MainActor final class AppServices` with `static let shared` + `private init()`. Owns the async
  `setupCoreServicesTask`, the `DatabaseInitializer`, and a shared `PlayerState`.
- `CoreServices` (`BookPlayer/Utils/CoreServices.swift`) is a struct of exactly **13 services**: `accountService`,
  `syncQueueService`, `mediaServerChapterService` (`MediaServerChapterRefreshService`: fills in the chapters of
  streamed books that arrived through sync with none, for lite/pro accounts; `ListSyncRefreshService.syncList`
  drives it per level through the one-method `MediaServerChapterRefreshing` seam),
  `dataManager`, `hardcoverService`, `libraryService`, `playbackService`, `playerLoaderService`, `playerManager`,
  `preferencesService` (`PreferencesSyncService`), `singleFileDownloadService` (`SingleFileDownloadService`: one for
  the app, so a download link needs no screen, and several iPad windows don't each open its background session),
  `syncService`, `watchService` (`PhoneWatchConnectivityService`).
- **Two-step `init()` + `setup(...)` DI pattern:** services are created empty then configured, e.g.
  ```swift
  let service = LibraryService()
  service.setup(dataManager: dataManager, audioMetadataService: audioMetadataService)
  ```
  A new service should follow this pattern and be wired through `AppServices`/`CoreServices` — not instantiated
  ad hoc in a view. (`PlayerManager`, `PhoneWatchConnectivityService` and
  `SingleFileDownloadService` take everything via `init`.)
- **Services → coordinators:** `CoreServices` is passed whole into `MainCoordinator.init(...)`, which also builds
  coordinator-scoped services (`ImportManager`, `ListSyncRefreshService`, `JellyfinConnectionService`,
  `AudiobookShelfConnectionService`).
  `ListSyncRefreshService.syncList(at:)` is the ONE list-refresh entry point (list appear, pull-to-refresh, sync
  activation, CarPlay, and returning to the app: `LibraryRootView` asks only the folder on screen, `path.last`, through
  `ListStateManager.requestSync`, while the Library tab is up, as on Android; decided, through the same
  once-a-minute-per-level throttle): cloud contents for the level → the level's media-server chapter refresh → preferences
  pull. Media-server positions are never pulled (decided; Android never had it): progress only goes out, and a
  streamed book starts at zero.
  A folder's cloud step is skipped until the first sync has run (`SyncService.hasRunFirstSync`, backed by
  `hasScheduledLibraryContents`): its listing would delete local items the server hasn't seen yet. The root refresh then asks, without waiting, for
  `SyncService.scheduleMissingItemsIfNeeded()` (the weekly / became-PRO missing-items pass).
  The chapter refresh runs strictly AFTER the cloud step and never alongside it (cloud writes on the background
  context, the chapters ingest on the view context; no merge policy), whatever the cloud outcome. It is
  resource-first: `LibraryService.findChapterlessMediaServerResources(at:)` fetches only the media-server
  `ExternalResource` rows of the level's books that still have no chapters (direct children, providers filtered in
  SQL from `ProviderName.mediaServerRawValues`) on the background context, so in the steady state nothing is asked
  and the main thread does nothing but the ingest. A book streamed on this device gets its chapters at import. `ExternalResource.ProviderName.mediaServer` — which maps a
  provider onto the `ExternalResource.MediaServerProvider` sub-enum (`jellyfin`, `audiobookshelf`) — is the single
  exhaustive "is this a media server" switch; `isMediaServer`, `SimpleExternalResource.mediaServer`, the SQL filter,
  and every server-only switch (stream source, host display, progress push, the library-row glyph) derive from it.
- **Services → SwiftUI:** `ObservableObject`s (`playerManager`, `importManager`, `singleFileDownloadService`,
  `listSyncRefreshService`) via `.environmentObject`, plus `externalImportEvents`, which `MainView` owns as a
  `@StateObject` and injects itself — the coordinator builds services, not SwiftUI-internal wires; the rest via `.environment(\.key, …)`.
  `ExternalImportEvents` is a stateless wire (integrations send confirmed virtual-import batches; `LibraryRootView`
  consumes and inserts) that conforms to `ObservableObject` solely for the loud-injection contract — `ImportManager`
  itself carries no external-import state or publishers. The environment keys
  live in `BookPlayer/Utils/Extensions/Environment+BookPlayer.swift` (`@Entry`). **Each `@Entry` default is a
  throwaway placeholder (an un-`setup()` service).** A view that reads the environment default instead of the
  injected instance gets a non-functional service: stored-property reads return inert defaults, but METHODS that
  touch un-`setup()` dependencies trap on their implicitly-unwrapped optionals
  (`SyncQueueService.observeQueueCounts` and siblings all behave this way — it is the pattern, not a
  defect). Verify real injection by `MainCoordinator`; previews that exercise such views must construct and
  inject set-up services (see `ProfileSyncTasksSectionView`'s preview), never rely on the defaults.
- **App Intents DI:** only `playerLoaderService` and `libraryService` are registered via
  `AppDependencyManager.shared.add(...)` in `setupCoreServices()`. The **extension** targets consume them with
  `@Dependency` (under `#if !MAIN_APP`); the **main app** instead resolves via
  `await AppServices.shared.awaitCoreServices()`. A new `@Dependency` type must be `add()`-ed or intents trap.
  **Every App Intent's `perform()` is `@MainActor`, and so are `BookEntityQuery`'s methods** (Siri's book lookup
  and the Shortcuts picker). The system calls them from the cooperative pool, and they read and write Core Data's
  view context and set `SleepTimer.shared`, whose publishers make the player write its sleep bookmark: off main,
  those crashed in `saveContext` and in the bookmark writes.
  **Only an intent that starts or stops audio is an `AudioPlaybackIntent`.** The skip intents were, and Siri ended
  its interruption before running them, telling the app not to resume: the book stayed paused (GH #1691). As plain
  `AppIntent`s, the interruption ends after they run, with `.shouldResume` (seen on iOS 27.3, not documented by
  Apple). Their interval stays required: with an optional one, Siri ran them for "skip forward 15 seconds in
  BookPlayer" and dropped the amount. An amount said up front reaches the app as a remote skip command
  instead (`SkipRemoteCommands`).

### Coordinators — `BookPlayer/Coordinators/`

- `@MainActor protocol Coordinator: AnyObject { var flow: BPCoordinatorPresentationFlow; func start() }`.
- `BPCoordinatorPresentationFlow` has three concrete variants (factory sugar in parens): `BPPushPresentationFlow`
  (`.pushFlow`), `BPModalPresentationFlow` (`.modalFlow`), `BPModalOnlyPresentationFlow` (`.modalOnlyFlow`, whose
  `navigationController` getter is a `fatalError` trap). All back-references (`navigationController`,
  `presentingController`) are **`unowned`** — presenting a flow whose presenter was dismissed crashes.
- Live coordinators: `MainCoordinator` (the SwiftUI bridge — a `NSObject`, **not** `Coordinator`-conforming,
  also `PurchasesDelegate`/`Themeable`/`AlertPresenter`), `LoadingCoordinator`, `DataInitializerCoordinator`,
  `ImportCoordinator`, `SecondOnboardingCoordinator`, `SupportFlowCoordinator`. **`LibraryListCoordinator` /
  `PlayerCoordinator` / `ItemListCoordinator` no longer exist** — those flows are SwiftUI now.
- `MainCoordinator.importCoordinator` is **`weak`** — the presented VC/flow must retain the import coordinator.
- Keep new coordinators and view models `@MainActor`.

### ViewModels

- **SwiftUI-era (dominant):** `@MainActor class XViewModel: XViewModelProtocol` where the protocol is
  `@MainActor …: ObservableObject`. VMs live **next to their view** in the feature folder. **Services are
  constructor-injected**, sourced from the view's `@Environment`. Navigation uses `var onTransition:
  BPTransition<Routes>?` with a nested `enum Routes` (`BPTransition<T> = (T) -> Void`).
- **UIKit-era (legacy, mostly `Loading*`):** `MVVMControllerProtocol` + `@MainActor ViewModelProtocol` with a
  `weak var coordinator`. The generic `BaseViewController`/`BaseViewModel` base classes are **not in the repo**.

### NotificationCenter cross-cutting bus

Custom `Notification.Name`s (namespaced with the bundle id at runtime) are the app ⇄ `BookPlayerKit` ⇄ Watch ⇄
CarPlay event bus. Declared in `Shared/Extensions/Notification+BookPlayerKit.swift` (framework-wide):
`.chapterChange`, `.bookReady`, `.bookPlayed`, `.bookPaused`, `.bookEnd`, `.bookPlaying`, `.accountUpdate`,
`.logout`, `.messageReceived`, `.folderProgressUpdated`, `.uploadProgressUpdated`, `.uploadCompleted`,
`.listeningProgressChanged`, `.syncTaskPaused`, `.backgroundSessionFinishedEvents`, `.bookUploadsQueued`,
`.libraryPathsChanged`; and app-internal ones in `BookPlayer/Utils/Extensions/Notification+BookPlayer.swift`.

- **`PlayerManager` is the dominant publisher** of playback events; `PhoneWatchConnectivityService` and
  `CarPlayManager` are the dominant cross-target subscribers; `AccountService` is the auth/account hub.
  `PhoneWatchConnectivityService` is `@MainActor`: WatchConnectivity calls its delegate on a queue of its own, so
  each `WCSessionDelegate` method is `nonisolated` and hops to main before reading the library, the account or the
  player.
- **The watch app as the phone's remote** (the screens a watch without cloud sync shows): iOS launches a closed iPhone app
  in the background for a watch message, with no screen, and holds the message until the `WCSession` is active. So the
  session starts with the core services (`AppServices.createCoreServicesIfNeeded`), never from a screen. No screen has
  loaded the last book then, so the phone sends its context only once a book loads, or from the library screen when it
  has none to load: an empty one would clear the book the watch shows. A play with no `MainCoordinator` (or a
  `playbackToggle` link that names another book) goes through `AppServices.playInBackground`. A play that fails, before it reaches the player or in it, tells the watch
  (`playFailed()`), which shows a book as playing from the press on. Before the first play no
  book is loaded, so skips and chapters do nothing, and a speed is only kept with the global speed setting on.
- **`.logout`** (posted by `AccountService.logout()`) fans out teardown to `SyncService`,
  `PreferencesSyncService`, and Watch/Profile views. **`.accountUpdate`** propagates subscription state.
- Because these names cross target/process boundaries, **renaming a name or its raw string silently breaks
  cross-process delivery** — treat renames as behavior changes.

---

## Persistence — CoreData **and** SwiftData (two stores, two locations)

### Library data = CoreData — `Shared/CoreData/`

- **Store lives in the App Group container:** `containerURL(forSecurityApplicationGroupIdentifier:
  Constants.ApplicationGroupIdentifier)! + "BookPlayer.sqlite"` (shared with widgets/watch/extension). The
  force-unwrap crashes if the App Group entitlement is misconfigured.
- `CoreDataStack.swift`: `shouldInferMappingModelAutomatically = false` (migrations are **manual**),
  `shouldMigrateStoreAutomatically = true`. `viewContext` for UI reads; a **single cached** lazy
  `backgroundContext` for background work — both `automaticallyMergesChangesFromParent = true`. `DataManager` is
  the facade (`getContext()`, `getBackgroundContext()`, `saveSyncContext`, debounced `scheduleSaveContext`).
- **`saveContext` `fatalError`s on any save failure** — feeding it inconsistent state (e.g. a unique-constraint
  conflict) is a hard crash. **No merge policy is set anywhere** → the default `NSErrorMergePolicy` turns write
  conflicts into crashes rather than reconciling them.
- **Never pass an `NSManagedObject` across threads/contexts or out of a service.** Convert to a thread-safe value
  snapshot first (`Shared/CoreData/Lightweight-Models/`): `SimpleLibraryItem`, `SimpleChapter`, `SimpleBookmark`,
  `SimpleTheme`, `SimpleAccount`, `SimplePlaybackRecord`, `SimpleHardcoverBook`, `SimpleItemType`, `LibraryItemRef`,
  `PlayableChapter`. **`PlayableItem` is the one exception — a `final class: NSObject` (mutable, `Codable`), not
  an immutable struct** — scrutinize its mutation/threading.
- Entities (`Shared/CoreData/Backed-Models/`): abstract `LibraryItem` (its `encode`/`init(from:)` `fatalError` —
  concrete subclasses `Book`/`Folder` must be used), plus `Library`, `Bookmark`, `Chapter`, `Account`, `Theme`,
  `PlaybackRecord`, `HardcoverBook`. `ItemType: Int16 { folder, bound, book }`.
- **Migration is manual and staged** (`Shared/CoreData/Migrations/DataMigrationManager.swift` + `DBVersion.swift`,
  currently `v1…v12`, current model `Audiobook Player 12` — v12 adds the `ExternalResource` entity + the
  `LibraryItem.externalResources` relationship for media-server items). It migrates **one version at a time** using explicit
  `.xcmappingmodel`s where present (`v1→v2 … v3→v4`, `v7→v8 … v11→v12`; the v4–v7 hops rely on inference). A model
  change requires: **(1)** new `.xcdatamodel` version + bump `.xccurrentversion`; **(2)** new `DBVersion` case +
  `model()`; **(3)** a mapping model registered in `mappingModelName()` (inference is OFF, so anything
  non-trivial fails without one); **(4)** any custom data population added to the post-migration step; **(5)**
  bundled resources. `DatabaseInitializer` + `DatabaseBackupService` are the only safety net for a failed
  migration (the migrator deletes the old store before moving the new one into place — interruption = data loss).

### Sync task queue = SwiftData — `Shared/SwiftData/`

- `TasksDataManager.swift` owns the `ModelContainer`. **Store is `applicationSupportDirectory/bp-synctasks.sqlite`
  — the app-support dir, NOT the App Group**, separate from the CoreData store. CloudKit disabled.
  Before the container is built, `storeIsUnknownToMigrationPlan(at:)` checks the store's own metadata against
  every `MigrationPlan.schemas` model; a store none of them can open (dev builds between schema edits, an older
  build over a newer store) is MOVED aside (`.incompatible` suffix, never deleted) and a fresh one is created.
  Don't match Cocoa codes (134504/134100) on the thrown error instead — SwiftData wraps them opaquely, so that
  guard never fired. Any load failure that remains — a custom-migration-stage bug, a corrupt file, a fresh store
  that won't open — still crashes (`fatalError`).
- Versioned schema: `SchemaV1` (10 models) → `SchemaV2` (11 models, adds `MatchUuidsTaskModel` + a `uuid` field)
  → `SchemaV3` (unified concurrent-task container: `QueuedTaskReferenceModel` with per-queue keys, plus
  `ExternalUpdateTaskModel`/`UploadFileTaskModel` payloads). App code always uses the V3 typealiases.
- `MigrationPlan.swift` (`SchemaMigrationPlan`) has a **custom `v1ToV2` stage that reads UUIDs out of the CoreData
  `LibraryItem` table** — it requires `MigrationPlan.injectedCoreDataContext` to be set first, else
  **`fatalError`** (the `v2ToV3` stage also uses the injected context, but degrades gracefully when absent).
  This is the coupling between the two stores; set it before the `ModelContainer` is built.
- **`ModelContext` is per-actor and not `Sendable`.** All task-queue reads/writes go through
  `public actor SyncQueueRepository: ModelActor` (`Shared/Services/SyncQueue/`) with a single
  confined `ModelContext` (it replaced the old `SyncTasksStorage` actor). Do not share/pass a `ModelContext`
  across actors or threads. Execution lives in `SyncQueueService` (OperationQueue): the `sync` queue key runs
  BookPlayer-server jobs serially; provider-named keys (externalUpdate pushes) and `uploadFile` run concurrently.
  **The engine is the single owner of queue counts:** `observeQueueCounts()` publishes one per-lane `QueueCounts`
  snapshot (the Profile row shows its `total`; the single Queued Tasks screen — one `DisclosureGroup` per lane,
  sync first — reads `count(in:)` for its headers and lists every lane through `getOrderedQueuedJobs`).
  `SyncService.canSyncListContents` gates list refresh on the `sync` lane only (repository `getTasksCount(in:)`),
  and `AppDelegate.handleAppRefresh` waits on `laneDrained(TaskQueueKey.sync)` — S3 uploads and provider pushes
  never block a refresh or hold a background window open (pushes retry forever against an unreachable server).
  Parked tasks count toward that pull gate on purpose, as on Android: a task the server keeps refusing, a leaf
  `update`/`uploadArtwork` included, holds every pull (and a pending first sync) until it's resolved. There is no
  Skip (decided), so the way out is the parked row's Report, which reaches support.
  **Server-lane gate:** the BookPlayer-server lanes (`sync`, `uploadFile`) run only while
  `SyncQueueService.serverLanesEnabled` is on. It starts off (workers wake in `setup`, before `SyncService` is
  set up) and mirrors `SyncService.isActive` — `SyncService` is the ONLY writer: `setup` in the same synchronous
  call as `isActive`, `updateSyncEnabled` and `logout` inside the main-actor block that writes `isActive` (so a
  fast re-login can't be overwritten by a late logout write). Workers check it before every pop, so a lapse stops
  a running lane after its current task. Gated tasks are **held, never cleared**: RevenueCat's cached info is nil
  before the first fetch, so a paying subscriber can read inactive at launch. Provider lanes ignore the gate, and
  `handleAppRefresh` completes immediately while it's off (a gated lane never drains).
  On a cold launch into the refresh task, `handleAppRefresh` first awaits the core services and only then sets its
  expiration handler. That's deliberate: `BGTask.h` says a task without an expiration handler is marked complete
  and unsuccessful by the system when its time runs out (the app isn't killed for it), so the only cost of a load
  that outlasts the window (a big migration, once per model version) is one skipped resubmit. A provisional handler
  would need a cross-thread once-flag so the refresh can't complete the task twice: decided not worth it.
  **Parking:** a failed task parks ONLY on a coded failure — `SyncFailurePolicy.codedFailure` returns a
  `CodedFailure` for the server's coded 4xx (`BookPlayerError.networkErrorWithCode`, its `error` key) and for the
  app's own `UploadFileError.fileTooLarge` (`file_too_large`, no HTTP status); anything uncoded (network, 5xx,
  the engine's retry-later) keeps the 5 s retry. Errors from both `LibraryItemSyncOperation` and
  `FileUploadOperation` reach it. `SyncFailurePolicy` owns the rules: leaf tasks (`update`,
  `uploadArtwork`, `uploadFile`) park alone (`TaskPauseScope.task`, the lane keeps running); every other
  sync-lane task is structural and stops its lane (`.lane`); `not_subscribed`/`tier_required` park `.account`
  (holds every server lane) and trigger a fresh RevenueCat read of the access level, judged by the task's route
  (`SyncFailurePolicy.accountVerdict`): no sync tier left runs the normal lapse path; LITE at a PRO-only S3 route
  (book file, artwork) drops the task, since the server was right; PRO, LITE at any other route, or a failed read
  keeps the tasks held and reports; `externalUpdate` keeps its own handling. The watch sets
  `parkingEnabled = false` (no UI there), so task-level coded failures drop. The pause lives on
  `QueuedTaskReferenceModel` (`pauseScope`, code, message, status, `pausedAt`, `sentryEventId`);
  `SyncQueueRepository.getNextTask` skips `.task` rows and stops at a `.lane`/`.account` head, and
  `TasksDataManager.queueCounts` mirrors those rules (paused counts, blocked lanes; `laneDrained` counts a lane
  with nothing runnable as drained). Parked tasks and the running task (tracked by id in the repository — a Retry
  can put a resumed task ahead of it) are never coalescing targets. Retry = one automatic resume at
  launch (`setup`) plus `retryPausedTask(id:)`; there is deliberately no Skip. A first park posts
  `.syncTaskPaused`, skipped when the row already carries a `sentryEventId` (recorded via `recordPauseReport`;
  it survives resumes) and for a too-large book (decided: an expected limit, nothing to act on). The app-target `SyncPauseReporter` (owned by `AppServices`) turns it into ONE Sentry
  warning per task, fingerprint `["sync-paused", jobType, errorCode]`, with a minimal payload (job type, code,
  status, lane, scope, item uuid) — **never the server message or a path: both embed file names**. The Queued
  Tasks row of a parked task shows the server's message with Retry and Report; Report mails (or, without Mail,
  shares) `SyncPauseReport`: the paused task, every queued task with its state, and the local library tree with
  uuids. A too-large book (`file_too_large`) instead shows the app's own message and a **Dismiss** action — the
  only dismissible pause (`dismissPausedTask(id:)` refuses anything else; server-refused tasks never get a Skip).
  A blocked lane's header turns red, Profile's "Queued sync tasks" title turns red with a warning icon while
  anything is parked (its caption keeps showing last sync / progress), and a blocked pull-to-refresh says sync
  is paused.
- **Realm is gone** (Realm → SwiftData migration is complete). Only inert remnants remain
  (`DataManager.getSyncTasksRealmURL()` is dead; a stale comment in `LibraryService`). Don't reintroduce it.

---

## Player · audio · sleep timer — `Shared/Player/`

**The player has its own file, [`Shared/Player/CLAUDE.md`](Shared/Player/CLAUDE.md). Read it before changing or reviewing
anything that loads, plays, pauses, seeks or skips, sets the sleep timer, or moves or renames library items,** wherever
that code is: Claude Code loads it by itself only along with a file from that folder, and the PR reviewer opens it because
its guide says to. `PlayerManager.swift`, one `@MainActor` class for the phone and the watch, is the highest-risk file in
the app.

What it explains, in short, for the code around it:

- **Its state is three values:** `ItemLoad`, `PlayIntent` and `ClockState`. A new fact goes into one of them, never into a
  flag beside them, and every reload the player makes by itself has a limit.
- **Every play says who asked for it** (`load(_:intent:)`, `play(origin:)`): `.user` only for a play the user starts, since
  it arms the remembered sleep timer.
- **Two kinds of time skip:** `forward()`/`rewind()` for a press of a skip button, `skip(by:)` for an amount the user
  stated.
- **Only the engine and the video surfaces touch `AVPlayer`.** Inside `PlayerManager`, every seek goes through
  `seekPlayer(to:recoveries:)`, and every `currentItem` reassignment is followed by `bindPlayableChapterSubscription`.
- **What differs between the two apps goes through `PlayerPlatform`,** the audio session included. On the phone, a session
  that can't be activated is a `fatalError` in production.

What lives outside that folder:

- **Background task pairing** lives in `AppServices.loadAndKeepAlive(...)`:
  `beginBackgroundTask(withName: "streaming-playback")` must be matched by `endBackgroundTask` on **all three
  paths** — error, success, and the expiration handler — guarded by the `.invalid` sentinel to avoid a
  double-end. Any new begin without a matching end on every path (incl. errors) is a 🔴 leak/expiration crash.
- **`MPRemoteCommandCenter`** targets are wired **once** per app: play, pause, toggle and change-position in each app
  delegate, and everything that skips (skip, next/previous track, the end of a seek) in `SkipRemoteCommands`
  (`Shared/Player/`, one per app delegate); re-adding targets duplicates actions.
  `MPNowPlayingInfoCenter` is pushed after every relevant mutation.
- **Playback suggestions** (what the Lock Screen, Control Center and Home app offer while nothing plays) come only
  from SiriKit media; App Intents, iOS 27's `.audio` schemas included, has no equivalent. `MediaSuggestionsController`
  (app target, owned by `AppServices`) donates an `INPlayMediaIntent` when a book starts (`.bookPlayed`, once per
  book until another plays or it's finished), sets the 5 most recent unfinished books as
  `INUpcomingMediaManager` suggestions, and makes an `INMediaUserContext` current once per launch: book count, and
  `.subscribed` for PRO/LITE only, anyone else left `.unknown`, never `.notSubscribed` (decided: free users play
  their whole library). Every intent names the book as `mediaContainer` alone, and `Intents.intentdefinition`'s
  PlayMedia must keep its `mediaContainer`-only supported combination: that combination is the opt-in. PlayMedia is the
  definition's only entry, compiled into the app target alone (no generated classes). The definition lives in
  `Base.lproj`, with its titles translated in every language's `Intents.strings` (keyed by the definition's IDs): a
  new app language needs one too, or App Store Connect flags the upload with ITMS-90626. A book is
  named by its uuid, or its path without a real one (`PlayableItem.id`, `SimpleLibraryItem.stableIdentifier`).
  Its donations are deleted when it's finished (`metadataUpdatePublisher`) or deleted (`LibraryService.delete`),
  and when an id played from one is gone, no longer a book (a bound book made a plain folder), or now plays as another
  item (a part donated before its folder was bound plays the bound book; a path id, the book's uuid). The upcoming
  list is rebuilt only at launch, when a different book starts and when one is finished or marked unfinished, so a
  deleted book (or one finished through sync) stays in it until then (decided: no deletion signal).
  `PlayMediaIntentHandler` plays them: the app declares the intent (`INIntentsSupported`, Audiobooks media category)
  and returns the handler from `application(_:handlerFor:)`, so a suggestion, Siri or a Shortcut starts playback
  through `awaitCoreServices` + `loadAndKeepAlive`, cold launch included. A media intent the system opens the app
  with instead (a user activity, at launch or later) goes through the same handler (`ActionParserService`), never
  `CommandParser`'s play-the-last-book. A spoken title or author plays the most
  recently played of up to 50 matches, a part of a bound book counting as the bound book (as in the Search tab), even
  over an exact title match (decided: "Play Dune" while in "Dune Messiah" plays Messiah).

---

## Networking · sync · downloads — `Shared/Network/`, `Shared/Services/Sync/`

- `NetworkClient.swift` (URLSession): base URL from Info.plist config (`scheme`/`domain`/`port`). **Bearer token
  pulled from Keychain (`.token`) per request** — but only when `useKeychain == true` (the default). Errors map
  to `BookPlayerError` (`4xx` decode `ErrorResponse` → `.networkError`/`.networkErrorWithCode`, `5xx` →
  `.networkError`). Decoder is `.iso8601`. An `Endpoint` can set its own `timeout` (`URLRequest.timeoutInterval`:
  how long the request may wait for data); nil keeps URLSession's 60 s. Only the play-time check's `.item` sets
  one (2 s). Clients that don't apply timeouts (the test fakes) get `NetworkClientProtocol`'s default, which
  sends the plain request.
- **The bearer token must never be attached to S3/presigned or third-party (Jellyfin/ABS/Hardcover) URLs.**
  S3 presigned PUTs through `NetworkClient` (folders and bound books in `handleUploadJob`, artwork) use
  `useKeychain: false` (the URL carries its own auth); book files never go through `NetworkClient` — their parts
  are header-less background upload tasks (below). Media-server calls use
  their own connection tokens. Any new `request(url:...)` must set `useKeychain` deliberately — the default
  `true` attaches the JWT to whatever host is passed.
- **Background `URLSession`s** (`Shared/Network/BPURLSession.swift`): two sessions (`.background` and
  `.background.cellular`) chosen by the `allowCellularData` default; downloads via `BPDownloadURLSession`.
  They carry multipart upload PARTS, one upload task each, described `<uuid>#<partNumber>@<uploadId>`
  (`BackgroundPartUploadTransport`); `progressPublisher` emits `(task, bytesSent)`.
  **Background wakes:** `AppDelegate.application(_:handleEventsForBackgroundURLSession:)` hands iOS's completion
  handler to `BackgroundSessionWakeCoordinator` (names in `BackgroundTransferSessions`). For the upload sessions it
  recreates them and answers only after `SyncQueueService.settleUploads()` — the running upload has handled the
  delivered parts and queued the next ones (`FileUploadOperation.settle()`) — under `beginBackgroundTask`, with a
  25 s cap; calling the handler earlier suspends the app mid-request. The downloads session waits the same way
  for `SyncService.settleDownloads()` (each finished download's follow-up: chapters, verification, scheduling —
  Core Data in the App Group container — or the resume of a stopped one); any other session (single-file
  downloads: links and media-server files) is answered right away, and after the app was closed iOS holds its outcome
  until the library screen opens that session (`SingleFileDownloadService.restoreDownloads()`), which is where its file
  and errors show. Both delegates post `.backgroundSessionFinishedEvents` from SERIAL delegate queues (so it follows the last completion); either order of handler and events works. The single-file
  downloads' service (`SingleFileDownloadService`) is `@MainActor`, and its session calls it back on the main queue: a
  finished download's file is gone once the callback returns, so a hop from another queue would be too late to move it.
  Its queue goes on only as the task ends, not when the file arrives: until then the session still lists the task, and
  `NetworkClient.download` would hand it back to another download of the same URL, which would get no file.
  The coordinator is created in `didFinishLaunching`, before anything can wake a session. These session names are NOT
  `BGTaskSchedulerPermittedIdentifiers`. The coordinator lives in `Shared/` and each app supplies its `Dependencies`:
  the phone's `.live` (app target: a UIKit background task, 25 s) and the watch's in `ExtensionDelegate`, which
  completes its `WKURLSessionRefreshBackgroundTask` through it (downloads only, no background task, 10 s), so a
  download finishes or resumes while the watch app is closed (decided).
  **Continued task:** `UploadContinuationController` (app target, owned by `AppServices`, registered at launch as
  `<bundle>.uploads.continued`) runs ONE `BGContinuedProcessingTask` for the whole upload queue, so uploads keep
  full speed in the background (Live Activity "Uploading files", "(x / n) <file name>", progress in bytes). It is
  submitted whenever books are queued for upload — `.bookUploadsQueued` (posted by `SyncService.handleItemsToUpload`
  for an import, and by the missing-items pass for the first sync and on becoming PRO, never its weekly run;
  decided: always, no size threshold), on a parked
  task's Retry, and from the "Continue in background" buttons (the Queued Tasks File Uploads header, a
  borderless button under Profile's Queued Tasks link; shown only when `isOfferAvailable`) — only from
  the foreground, with S3 access, when the Wi-Fi-only setting allows the current network, and when some waiting
  book sits in a lane that can run (not all behind a blocked lane). Its books come from
  `SyncQueueService.pendingBookUploads()` (one repository read of both lanes: the sync lane's book `.upload`s —
  not media-server ones, which carry no file — and pipe jobs, then the upload lane; parked ones counted apart);
  refreshes are coalesced (one in flight). It ends when the queue stays empty for a moment (a book between
  lanes can look absent; the upload task is stored BEFORE the sync `.upload` is popped), unsuccessfully if only
  parked uploads remain or nothing can move (no S3 access, every waiting book behind a blocked lane). On expiry
  or a Live Activity cancel it answers `setTaskCompleted(false)` in the handler and the parts carry on in the
  background sessions. A task iOS launches before the services exist is held, not failed; a request iOS dropped
  (`pendingTaskRequests`) no longer blocks the next submit. While a task runs, Profile's caption reads "Uploading in background · N%"
  (`runningPercent`); Profile stays two lines (no Wi-Fi caption there — the banner is Queued Tasks only).
- **Book uploads are S3 multipart** (`FileUploadOperation`, the `uploadFile` lane; contract in
  bookplayer-api `docs/multipart-uploads.md`). A non-nil `url` from `PUT /v1/library` only means "the server
  needs the bytes" — the client never PUTs to it. **The server sets `synced` at `/upload/complete`; the client
  never confirms a book upload it made** (folders and bound books are confirmed after their presigned PUT). A nil `url` is confirmed with `synced:true` for folders and bound books on
  every tier, but for a book only when the tier has S3 access (`LibraryItemSyncOperation.canUploadFiles`, from
  `accessPolicy[.uploadFile]` when `createOperation` builds it): there it means the file is already in S3, while on
  LITE it only means the tier stores no file, so LITE books stay `synced=false` and the missing-items pass (below)
  queues their files on becoming PRO. S3 is the source of truth: every run rebuilds from `GET /upload/parts` plus
  the session's tasks for the current `uploadId`, so a relaunch or a lost event resumes without re-sending. The
  resumable state (`uploadId`, `partSize`, `fileSize`, `restartCount`) lives on `UploadFileTaskModel`; parts are
  sliced to `tmp/uploads/<uuid>/`; 64 MiB parts, 8 in flight (fewer on low disk; with room for none it waits, checking again on the 30 s reconcile), fresh part URLs every top-up
  (403 = expired), up to 3 restarts (`upload_not_found`/`invalid_parts`/NoSuchUpload) before the task parks with
  the server's code — the dead upload is forgotten and the budget reset first, so a Retry starts fresh. `complete`
  answering `parts_missing` gets one pass that re-reads S3's list and re-sends the gaps; if that list shows every
  part (`complete` reads the same list), or `complete` still answers `parts_missing`, the task parks at once the
  same way, never restarting to re-send the whole file; books over 10 GiB park as
  `file_too_large`. A missing or empty file drops the task before any server call (as on Android): `start`
  refuses a size of 0 with `invalid_request`, which parked such uploads for good. The source is the temp hard link, else the book's
  current Processed file found by uuid (`LibrarySyncProtocol.fetchRelativePath(forUuid:)`) — never deleted. A
  cellular-setting change cancels the parts in flight so they resend through the session that now applies.
  `item_not_found` from the upload routes is not parked the first time: the book is re-registered through the sync
  lane from its CURRENT state (`LibrarySyncProtocol.fetchSyncableItem(forUuid:)`) — item, external resources,
  bookmarks, like `SyncService.handleItemsToUpload` — before the task is popped, or dropped when it's gone locally
  too. Always re-register (decided): a book deleted on another device mid-upload can come back. A SECOND
  `item_not_found` for the same uuid in a session parks it (re-registering didn't help: e.g. another uuid holds
  its key on the server). A Retry of that parked upload clears the mark (decided: the user asked for the upload),
  so the book is registered once more instead of parking again. Only a MEDIA-SERVER link (`SyncableItem.mediaServerProviderName`, never Hardcover) marks an
  `.upload` as provider-backed (its answer then schedules no file); such a book's file goes up once downloaded
  through the sync-lane `externalResourceToDownload` job, which just schedules the upload, on the phone only (the
  watch keeps no media-server connections, so what it downloads came from the cloud). The old `external_set`
  route is gone; `complete` marks the resources downloaded.
- **Missing-items pass** (`SyncService.runMissingItemsPass`; contract in bookplayer-api `docs/multipart-uploads.md`):
  sends every local uuid in ONE `POST /v1/library/status` and gets `{ unknown, unsynced }` back. Unknown items
  (no server row, active or deleted) are first matched by path INLINE (`POST /uuids`, conflicts adopted in the
  library and the queue via `applyUuidConflicts`, items re-read) — `PUT /` at a path the server holds under no uuid
  or another one would never store ours, and a queued match job could rewrite uuids while the registrations were
  still being stored — then registered like an import (`handleItemsToUpload`, parents first). Unsynced books (PRO only: `accessPolicy[.uploadFile]`) go straight to the upload lane BY UUID
  (`scheduleMissingFileUploads`, the Processed file as source), never re-PUT: a stale path would move them back.
  It skips media-server books (no backfill), books without a local file, with an empty one or over 10 GiB, and any book with an upload
  already queued, parked included (`storeFileUploadsIfAbsent`: checked and stored in one actor turn, one save). It IS
  the first sync's registration step (`syncLibraryContents`: the pass, then a root pull that never deletes); `/keys`
  is deprecated and no longer called. **The newest play wins at sign-in** (decided 2027-01-01): between the two, the first
  sync sends what was played here while sync was off (`queueUnsentPlays`): played after the root's last refresh, which
  only runs with an empty lane, and newer than the server's copy. That last comparison (one listing per folder with such
  a play) matters: a play already sent keeps its date when the book is marked finished or put back to its start
  elsewhere, the server applies an update of the same second, and sending it again would undo that. The root listing was
  read before the server has those plays, so it doesn't put the older ones back (`ContentsResponse.keepingNewer`); every
  later pull waits for the lane. Marks as finished and jumps to start made while sync was off aren't plays: the server's
  stand. The first sync never clears queued work: it waits until the sync lane is
  empty (the flag stays off, the next root refresh retries), and every run of the pass is single-flight. A run
  remembers the sync session it began in: sync going off (`logout`, a lapse) bumps it and clears the flag in one
  locked step, so a logout+sign-in during a pass can't let the old run mark the first sync done after its teardown
  wiped what it queued. Registration reads bookmarks in batches on a background context (`getUserBookmarks`). A lapse (`updateSyncEnabled(false)`, or `setup` finding a signed-in account —
  `getAccountId() != nil` — that isn't syncing: the entitlement expired while the app was closed, or a stale cached
  read, which is harmless) clears `hasScheduledLibraryContents`, so coming back runs a first sync: books imported meanwhile aren't on the server, and a plain listing would delete
  them. `scheduleMissingItemsIfNeeded()` runs it again on LITE → PRO (the `.accountUpdate` sink's `noteProAccess`
  sets `missingItemsPassPending` on a change of `lastKnownProAccess` — its first reading, e.g. after an app update,
  only seeds it — cleared only by a run that could queue files, i.e. once the queue had its PRO policy) and weekly
  (`missingItemsPassLastRun`), only once the first sync ran, while sync is on and with an empty sync lane; a tier
  change arriving during a weekly run runs right after it; only a pending (tier-change) run posts
  `.bookUploadsQueued`. Its state lives in the `UserDefaults` given to `setup` (`.standard`; tests inject a suite). Phone only: `setup(runsMissingItemsPass:)` is true in
  `AppServices` alone (the watch has downloaded files of its own); without it the first sync throws and the other
  entry points return. Accepted: a pre-March-2026 item that another
  device deleted under its own uuid, or none, reads as unknown and comes back. The Settings › Debug export is
  local only (tree with uuids, no server call).
- `SyncService.swift` is `@Observable`. **`isActive` is `public private(set)` and must be mutated only via
  `updateSyncEnabled(_:)` / `logout()`** (both hop to `@MainActor`). It is driven by `.logout` (→ teardown, clears
  scheduled-contents flag, resets jobs) and `.accountUpdate` (→ `updateSyncEnabled(hasSyncEnabled())`)
  notifications. A `teardownTask` is **awaited** at the top of the sync-contents entry points so a fast
  logout→login can't let a late `resetAllJobs()` wipe freshly-scheduled jobs — preserve this ordering. Every
  `schedule*` method short-circuits on `guard isActive`.
- **Sync = the `pro` OR `lite` entitlement** (`hasSyncEnabled()`); `lite` gets DB-backed sync only —
  S3 file uploads are gated per-job via `SyncQueueService.accessPolicy` (`.uploadFile` is pro-only, and it also
  gates `SyncService.scheduleUploadArtwork`, since artwork goes to S3 too and its route refuses LITE;
  `.externalUpdate` — progress pushes to the USER'S OWN media server — is available on every tier,
  matching the Android app). The policy is set in the queue's `setup`, then refreshed only by `SyncService`'s
  `.accountUpdate` listener (`refreshAccessPolicy()`), first thing as the update arrives, before the main-actor step
  that turns the lanes on: the queue has no listener of its own, so a worker can't take a held upload under the
  previous tier's policy and drop it. Nothing pulls a media server's position back. The media-server chapter refresh is
  gated on `accountService.hasSyncEnabled()` (lite/pro), read live on every refresh: only a synced library
  brings streamed books without chapters.
  Job types (`SyncJobType`): `upload, update, move, renameFolder, delete, shallowDelete, setBookmark,
  deleteBookmark, uploadArtwork, matchUuid, externalResource, externalResourceToDownload, deleteExternalResource`
  (sync lane), `uploadFile` (upload lane), `externalUpdate` (provider lanes).
- **Download verification:** `verifyDownloadedFile` rejects truncated files by comparing `AVURLAsset` duration to
  the stored duration (tolerance `max(2, expected*0.02)`); completion is broadcast only after verification.
  Don't skip it — it prevents promoting a truncated book.
- **Downloads the system cancelled carry on** (`SyncService.handleFinishedDownload` → `resumeDownload`). A
  background session already carries a download through a dropped connection by itself. A download the system
  cancels — `.cancelled` with `NSURLErrorBackgroundTaskCancelledReasonKey`: a force-quit (delivered at the next
  launch, after the session's restore has listed the stopped task), background updates turned off, too few
  resources — resumes from its `downloadTaskResumeData` under a new task (`NetworkClient.download(resumeData:)`)
  in the stopped one's place, with no error published, after a force-quit too (decided, as on Android). Every
  other failure fails as before, even one that carries resume data (decided: a write a full disk refused would fail
  again on every resume, with the row stuck on downloading), and so does the user's cancel (no reason key). A
  resumed task's byte counts and `didWriteData` totals cover the whole file, so `verifyDownloadIsComplete` and the
  progress % hold (checked in the simulator). Single-file downloads carry on the same way
  (`SingleFileDownloadService.carryOn`), from the start when there's no resume data. One of an earlier launch goes on
  outside the queue: in it, one whose server can't be reached would hold up every new download. "Cancel download", in
  the toolbar icon's menu, stops them all (decided: with no cancel, a force-quit was the only way to stop one), and the
  user's own cancel shows no error. The queue and its folder name live only in memory: after a relaunch, only the
  download under way is left, and it lands in Documents itself.

---

## Auth · secrets · Keychain · subscriptions

### Secrets / config: xcconfig → Info.plist → `Configuration`

- `BuildConfiguration/*.xcconfig` define `BP_*` keys; `Info.plist` substitutes them (`$(BP_…)`);
  `Shared/Configuration.swift` (`ConfigurationKeys`) reads them. **`Bundle.configurationValue(for:)` uses `try!`
  — a missing key crashes at launch.** Keys: API scheme/domain/port, bundle id, RevenueCat key, Sentry DSN, Hardcover client id
  (`BP_HARDCOVER_CLIENT_ID`, read without `try!`: always set, as signing in is the only way to connect Hardcover; a local xcconfig without it still launches, but signing in fails), Google client id
  (`BP_GOOGLE_CLIENT_ID`, also read without `try!` and always set: the iOS OAuth client alone, not the server's list; a local xcconfig without it still launches, but signing in with Google fails).
- **`Debug.xcconfig` and `Release.xcconfig` are gitignored and hold the working-tree real values —
  never commit or overwrite them.** Nuance a reviewer should know: `Debug.xcconfig` is untracked and holds real
  prod secrets; `Release.xcconfig` is *also* gitignored **but is already tracked** with placeholder values
  (`replace.me`) — CI (`ci_scripts/ci_post_clone.sh`) rewrites it from Xcode Cloud env vars at build time. A new
  secret must be added to **the template (`Debug.template.xcconfig`) + the CI script + `Info.plist` +
  `ConfigurationKeys`** in lockstep, never inlined — or the `try!` crashes Release builds. Hardcoded API keys /
  tokens / Sentry DSN / RevenueCat key are a 🔴 finding.

### Keychain — `Shared/Services/KeychainService.swift`

- `kSecClassGenericPassword`, service = the bundle identifier, accessibility
  **`kSecAttrAccessibleAfterFirstUnlock`** (so background sync/downloads work while locked). Stores JWT `.token`,
  `.jellyfinConnection`, `.audiobookshelfConnection`, `.audiobookshelfSessions`, `.hardcoverToken`, `.hardcoverSession`.
- **Correction to older docs: the Keychain is NOT scoped via an App Group / `kSecAttrAccessGroup`** — there is no
  access group set; sharing relies on the default app access group. (The App Group
  `group.$(BP_BUNDLE_IDENTIFIER).files` is used for `UserDefaults.sharedDefaults` and file storage, **not** the
  Keychain.)
- Every mutation emits `valueUpdatedPublisher.send((key, deleted:))`; `HardcoverService` observes it to
  start/stop tracking on token changes.

### Subscriptions & entitlements — `Shared/Services/Account/AccountService.swift`

- RevenueCat entitlements `AccessLevel { free, plus, lite, pro }`. `hasSyncEnabled()` = `pro` OR `lite` active
  (pro wins when both are held);
  `hasPlusAccess()` = `plus` OR `pro` OR `lite` (all paid tiers unlock plus perks; local `donationMade` fallback when cached info is nil).
- **These are client-side cached RevenueCat reads — UX gating only.** Never let `hasSyncEnabled()`/`isActive`
  become the sole gate for a server-billed resource; the server validates the entitlement. Purchases are guarded
  by `AppEnvironment.isPurchaseEnabled` (disabled on TestFlight).
- Deleting the account doesn't stop a store from charging, so the alert before it (`AccountView`) warns whoever has a
  subscription that renews, read afresh from RevenueCat, and still lets them delete, as on Android (decided 2026-12-31).
- `login(with:)` stores the JWT then `Purchases.logIn(revenuecatId)`: the account's `external_id`, which every
  login answer carries (one without it fails to decode rather than signing in to another RevenueCat customer).
  `logout()` removes the token, resets the account, `Purchases.logOut`, and posts `.logout`.
- **An account can arrive without its token, and is signed out** (decided 2027-01-01, as Pocket Casts does). The account
  (Core Data, App Group) moves to a new phone with the app's data, but an iCloud backup gives the Keychain back only to
  the device it came from, and without the token every request fails (a 400 with no code, which the queue retries).
  Tokens don't expire, so the check is "an account id and no token"; a Keychain that can't be read yet (before first
  unlock) doesn't count. `MainCoordinator.start` runs it (`AccountService.signOutIfSessionIsMissing`), so only with a
  screen, and `MainView` says so once, with the login screen behind Sign In. While that notice is up the player
  doesn't open by itself, and that launch skips the second onboarding. The queue goes with the sign-out: the phone the
  backup came from has sent it, and what was played here is sent by the first sync (Sync section).
- Auth entry points: Apple and Google sign-in (`Profile/Login/`; Google is `GoogleOAuth`, code + PKCE through
  `ASWebAuthenticationSession`, no SDK, its ID token sent to the same `/v1/user/login`, which tells it from Apple's by
  issuer; its client id, `BP_GOOGLE_CLIENT_ID`, must also be in the server's `GOOGLE_CLIENT_ID` list),
  Passkeys/WebAuthn (`Profile/Passkey/`, relying
  party `bookplayer.app`, endpoints `/v1/passkey/*`), Watch credential transfer.

---

## Media-server integrations

All three store secrets in the **Keychain** (never `UserDefaults`), persist custom headers alongside connection
data, and share the error type `MediaServerIntegration/IntegrationError.swift` (note `sessionExpired(serverName:)`
+ `isSessionExpired`). Jellyfin & AudiobookShelf share the `MediaServerIntegration/` protocol + UI layer.

- **Each list of a server keeps its own sort,** as the library's folders do: its pages must all come in one order, so a
  list holds its `sortBy` from the moment it opens, and a sort pulled from another device shows the next time it's opened.
  Picking one saves it for that list in `PreferencesSyncService` (`media_server_sort:<hash>`, synced), through
  `MediaServerSortStoring`, which `MainCoordinator` hands to both connection services. A list never sorted starts with the
  last sort picked in any (`SortBy.lastPicked`, this device only). The connection service names the list: Jellyfin's with
  the server's id, since a folder's id there comes from its path and two servers can share one; it's read from the
  items, as a connection saved before 6.0.0 has none. The name is hashed: the API takes few characters in a key, and one
  bad key gets every change sent with it refused. A collection and a series always show in their own order, with no menu.
  Jellyfin's author and narrator lists have no menu either: they load at once, in the last sort picked.
- **The account's devices share where their servers are, never their sign-ins** (`SyncedMediaServers`, a contract shared
  with the Android app): one synced preference per address and username, `media_server:<hash>` → `{"type", "name", "named",
  "url", "username", "stableId", "headers"}`, on the preferences store on purpose (decided 2026-12-28: our server never talks to a
  media server).
  - **Each address is a server of its own on the list** (decided 2026-12-30), also when two lead to the same one: at home and
    outside, or before and after a move. Adding one lists it on every device, removing it takes it off every device, and
    neither says anything of the other address, so no order of the two leaves a device behind. Keying the entries by the
    server's or the user's id was tried and dropped: adding the new address then undid the removal of the old one. The key is
    the SHA-256 (hex), all lowercase, of `<type>|<canonical address>|<username, trimmed>`, pinned by a test on each platform.
  - `stableId` is Jellyfin's id of the server, which its books carry. It's no part of the key.
  - Never a password, a token or a custom header's value, which is often a proxy's password: only its name goes, and the
    sign-in asks for the value on each device. An address with a password inside isn't shared at all.
  - Removing one of a server's addresses says its books stop playing only when no other is signed in to here.
  - Media Servers lists the ones not signed in to here with Sign In: the add-server flow, filled in. A row shows its address
    only when another one reads the same, as a Jellyfin server's two addresses do, and so does the question before a removal.
  - **Removing a server removes it from every device,** sign-in included (decided 2026-12-28; Log out is the same): its
    entry becomes `{"removed": true}`, since a deleted one would go unnoticed, and each device signs out of the servers
    marked so. That happens after a pull is stored whole (`pullCompleted`), never entry by entry, and when the
    integrations start: they come with the main screen, so a pull at a CarPlay, Siri or watch launch has nobody listening.
    Without a subscription, only that connection goes. So it does when the address is here twice: a server set up again
    knows its users by new ids, so signing in again leaves the old sign-in beside the new one.
  - Only a removal takes an address off the list. A sign-in that moves a connection to another address (typed over the old one
    after its session expired) adds that one, and the old one stays listed with Sign In: another device may still use it.
  - **A server renamed on one device is renamed on all** (Connection Details, as on Android). A rename marks the entry
    (`"named": true`), and a connection takes a marked name after a pull and as it's signed in to (`takeNames`). An unmarked
    one is Jellyfin's own, in Docker often a string of letters and digits: it mustn't replace a name given on an Android phone
    before the list existed. AudiobookShelf tells no name, so its host stands in for one, and any other was given
    (`SyncedMediaServer.nameGiven`). The connection's `serverName` is the only one screens read, so they all say the same.
    Each address has its own name.
  - The connection services tell it (`MediaServerSharing`): `renameConnection` and `deleteConnection` are the user's,
    `takeName` and `dropConnection` follow another device's and tell nobody. Nothing else pulled changes a connection.
  - The servers saved before this existed go up once per install, after a pull, so an older device that updates doesn't
    bring back a removed one, and the ones an account leaves on the phone don't go to the next one's. One signed in to
    while signed out of BookPlayer does: that's who signs in to BookPlayer there next, and their latest word on it.
- **A Jellyfin server's addresses share one sign-in** (decided 2026-12-30; `JellyfinConnectionService.signIns(for:)`). Each
  address is a connection of its own, but Jellyfin keeps one sign-in per user and device: signing in at a second address
  ended the first one's, while one token works at all of them (seen on 12.4). So once Connect has read the server's id, the
  token of a connection with the same `serverId` is tried at the new address, with that address's own headers, before
  anything is asked.
  - For one person (a server of the account's list, or an expired session) the flow ends there. For an address typed in it
    offers "Continue as …" next to the other ways: someone else may be signing in.
  - Only a token the address accepts is saved there, and a new sign-in is never written over other connections: a server
    restored on another machine has the same id, and refuses the other one's sign-ins.
  - Removing a connection ends its sign-in on the server only when no other uses it, with `Paths.reportSessionEnded`: the
    SDK's `signOut()` deletes API keys and ends nothing.
  - A connection from before 6.0.0 has no `serverId` until its library is opened (`fetchTopLevelItems`).
  - **Its books play from the address that answers** (`JellyfinStreamLookup`), as do downloads, progress and chapters: the
    connection a book resolves to and the same user's at the server's other addresses are asked for the server's id at once,
    without a token (a home address is somebody else's device on another network), and then whether they take the sign-in.
    A refused token is followed by the other addresses', and none of that is saved. It goes through AudiobookShelf's
    lookup, so Play finds the other address after leaving home. With one address nothing is asked, and the book carries its
    URL as before.
  - AudiobookShelf has none of this: each of its sign-ins stands alone.
- **Media Servers opens from two places:** the Library tab (`MainView`'s sheet) and an item's details, stacked over
  the editor so unsaved edits survive; both use the `.libraryEntry` style. The details' **Integrations** section
  (`ItemDetailsIntegrationsSectionView`, titled as in Settings) holds the Hardcover row and one "<integration>
  <host>" row per media server the item streams from. Tapping that row opens the Media Servers list only, never a
  server's library directly (decided: landing in a library there looks like picking another book for the item).
  The server browsers end the flow (their Close, and the close after a confirmed import) through the
  `closeMediaServers` environment action, which each presenter supplies; never through `listState` directly. A new
  presenter must set it and, as a cover over the library, register `.mediaServers` in `coversOnScreen` (see the
  import placement prompt). Settings has a Media Servers page too (`.settings` style). It opens a server's library only
  after adding the server, and `MediaServersView` closes that one itself; the import's prompt waits for the Library tab.

- **A streamed book whose server isn't connected here** says so when it's played, and the alert's Connect opens that server's
  sign-in, then plays the book (`PlaybackFailure.missingHost`, `ConnectMediaServerSheet`; Android's `serverToConnect`). It's
  filled in with the account's entry, which the alert names too: the one with the book's server id or address, or else the
  account's only AudiobookShelf server not signed in to here, which has most likely moved. Without one, with the address the book carries, or a
  blank form for a Jellyfin book, whose id says nothing. The player builds the book again on the next play (`reloadable`),
  so it finds the new connection.

- **Session-expiry contract:** a 401/403 from an **authenticated** call maps to `sessionExpired(serverName:)` (a
  recoverable "sign in again" path that **preserves** the connection). Pre-sign-in probes (`findServer`/`ping`)
  must **bypass** this mapping — otherwise an unrelated saved server gets mis-thrown into re-auth, and users land
  in the duplicate-connection trap.
- **Jellyfin** (`Jellyfin/`, `@MainActor @Observable JellyfinConnectionService`, backed by `jellyfin-sdk-swift`):
  add-server validates via a transient `PendingServer` **without mutating the live `client`**; `rebuildClient` is
  the single client-construction choke point and must forward `customHeaders`; the `JellyfinHeaderInjector` must
  **never overwrite `Authorization`** (so Cloudflare-Access headers can't clobber the token). Downloads are
  delegated to `SingleFileDownloadService`.
- **AudiobookShelf** (`AudiobookShelf/`, `@MainActor @Observable`, hand-rolled URLSession): `Authorization: Bearer`
  applied *after* custom headers; re-auth/delete fire a fire-and-forget `/logout` to avoid orphan tokens; image
  URLs keep the token in the header (Kingfisher `requestModifier`), not the URL, so a rotated token can't poison
  the disk cache. **URL-encoding footgun:** the `filter` param is manually percent-encoded (`+`→`%2B`, `/`→`%2F`)
  because ABS/Express corrupts `+` in a query value — don't route it through `URLQueryItem`.
  - **JWT sessions** (ABS 2.26.0+, the only auth from 3.0.0, which removed the legacy `user.token`):
    sign-in sends `x-return-tokens: true` and keeps `user.accessToken` (an hour by default) as the
    connection's `apiToken` (on 2.26.0 to 2.x too, which also answer the legacy `user.token`: the session goes on when
    the server moves to 3.0.0), plus an `AudiobookShelfSession` (its two
    tokens) in `AudiobookShelfSessions` (`KeychainKeys.audiobookshelfSessions`, by connection id, never in the
    connection record: every store instance saves its whole list and would write a rotated token back). With a
    session, `apiToken` is only the sign-in's first token: never authorise a request with it.
    - **`AudiobookShelfSessions.token(for:afterRejecting:within:)` is the only source of a token** (one
      process-wide actor, `.shared`): it refreshes one with under 5 minutes left before it's used, one refresh
      per session at a time, and after a 401 gives another one. A refresh holds off the app's suspension until the new
      pair is saved: the server has already replaced the old one. The refresh token (30 days, single use) goes in
      `x-refresh-token` to `/auth/refresh` and `/logout`.
    - **Its answer tells a session that ended from one that couldn't be refreshed.** Only `.signedOut` (a 401
      from the refresh, or a refused token without a session) asks for the password. `.unavailable` (unreachable,
      5xx, or slower than the caller waits) keeps the session: a lookup counts as `.unreachable`, a progress push
      retries.
    - **A session nothing uses is renewed when the app is opened**, once a day (`renewUnused`, from
      `SceneDelegate.sceneDidBecomeActive`), so a server that's only saved doesn't ask for the password after 30 days
      without a request (7 before 2.31.0). Decided 2026-12-26, instead of falling back to 2.x's legacy token. Not from the
      background refresh: iOS barely runs it for an app that isn't opened, and an answer cut off by a suspension loses the
      refresh token the server just replaced.
    - **Chapters and downloads carry the connection's `id`, never its token** (`ExternalStreamServer`, in
      `ExternalStreamSource.lookedUpItem` and `PlayableChapter.StreamLookup`): `ExternalStreamLooking` gives the item's
      files and the headers for one when they're needed. The id is this device's sign-in: kept by signing in again, new when
      a server is removed and added back (the book is rebuilt when it next loads).
    - **`/auth/refresh` and `/logout` send and keep no cookies**: ABS sets the refresh token as a cookie, one per
      host, and `/logout` ends the cookie's session before the header's, so with two accounts on a server it could
      sign out the other one.
    - A download answered 401 is sent once more: by `SyncService` through a new lookup (`mediaServerDownloads`, kept
      in `UserDefaults` because iOS carries downloads on across launches), by the one-at-a-time queue
      (`SingleFileDownloadService`, whose `prepare` puts the token on each request as it starts) at the task's second
      delegate callback, since at the first the session still lists it and `NetworkClient.download` hands it back.
    - A stream asks for its token on every request (`RemoteFileReader`, see `Shared/Player/CLAUDE.md`), so it plays past the hour.
    - A server older than 2.26.0 answers only the legacy token, which never expires, and gets no session.
  - **Has no instance id:** sign-in stores `serverId: nil` (its login's `serverSettings.id` is the constant
    `"server-settings"`), so an ABS book's `hostId` is the server's canonical address (`URL.canonicalDedupKey`,
    which must equal what Android phones store: AOSP's `java.net.URI` allows `_` in hosts).
  - **A book of no saved address is asked for on every AudiobookShelf server signed in to here** (a contract shared with
    the Android app, decided 2026-12-29 over keeping a history of addresses): its server moved, or it was added at another
    of its addresses. Its item id is random (a UUID in the server's database), so only the server that has it answers, and
    asking any other is harmless. Nothing is stored: the link keeps the address it was added from, which other devices and
    older versions may still need, and the next play asks again.
    - Playing and downloading ask with the request that finds the file (`AudiobookShelfStreamLookup.files(ofItem:on:)`, no
      `server`): all at once, and the first with files is the book's server, within the same 5 s. Nobody has it: an expired
      session is said first, then a server that didn't answer, since either may be the book's, and only then which server to
      add. A download waits 5 s too, not 30, before the cloud copy.
    - A progress push goes to each in turn until one takes it, and is dropped when none does. The chapters are asked of
      each, which answers with only the books it has.
    - A server saved here at two addresses (one user id) is asked at both, so a book added at home plays away from it.
    - **Never Jellyfin:** it makes item ids from the files' paths, so two servers can share one. Its books carry its
      server's id.
  - **Streams per file** (a contract shared with the Android app): the item
    download is a zip for any book in a folder, and a file's id is its inode, which changes when the file is
    replaced. So a chapter carries `PlayableChapter.StreamLookup` and `PlayerManager.serverFile` asks
    `GET api/items/{id}?expanded=1` (`AudiobookShelfStreamLookup`) when the chapter loads, once per item (a
    volume's books share it), never ahead of time. It plays `api/items/{id}/file/{ino}` relative to the saved
    URL, token in the header. Time limits: 5 s on playback (an unreachable server falls through to the cloud
    copy), 30 s for downloads. Only a 401 is an expired session (its own `PlaybackFailure.Reason`, said only for
    a play that was asked for or one under way, and when no cloud copy plays the book); a 403 means this user can't open that item.
    A cloud copy counts only if it loads (`cloudAssetIfAvailable`): the API signs a URL for a streamed book that never
    uploaded a file, and S3's 404 for it used to replace the server's failure ("URL not found" instead of Sign In).
    A stored URL that doesn't load gets one fresh URL first, since it may only have expired.
    That alert's button is Sign In, not Media Servers: it opens the connection's own sign-in (`AudiobookShelfSignInSheet`,
    from `PlaybackFailure.expiredConnectionID`), which checks the saved address by itself and lands on the password, then
    plays the book. The library's Sign In after an expired session does the same, on both integrations: `prepareReauth()`
    starts the flow at `SignInStep.reconnecting`, and the flow connects whenever it appears in that step. It leaves the step
    only once the server has answered or failed, since the sheet opens as the player closes, which can cancel a first attempt.
  - **Multi-file items import as volumes** (`LibraryService.createExternalVolume`): a bound folder named after
    the title holding the link, one book per file named by its flattened path
    (`MediaServerFileNames.volumeChildFileNames`). The books have no link of their own: playback
    (`PlaybackService.VolumeStream`), downloads (`MediaServerDownloadPlanner`, one more lookup after a 404), sync
    registration (`SyncableItem.volumeMediaServerProviderName`, so no file is asked for) all go through the
    volume's. A downloaded volume book's file is NOT queued for upload on download: it goes up through the weekly
    missing-items pass, which doesn't skip it (it has no link of its own). Decided: the volume's link stays
    `stream`, so queuing on download would repeat on every later download from the server. Single books are named
    `<title>.<ext>` (no provider prefix), with `-<uuid prefix>` when a book anywhere already has that name.
  - **Downloads go to the media server first** (it keeps the S3 egress down), as playback does, and to the cloud
    copy when the server can't serve them on this device: no server signed in to has it (always the case on the
    watch), or a failure (unreachable, session expired, file gone, refused). As on Android. Without a cloud copy
    the server's error stands (`SyncService.mediaServerOrCloudFileURLs`).
  - **A stream import is created in the folder being browsed** (Android's `basePath`), and streaming a book
    already in the library makes another copy (decided; Android to follow), as a file imported again does.
    So a server's book can have several rows: find a link through its item (`findResources(for:)`), never by
    `(providerName, providerId)` alone. Each copy pushes its progress to the same server item, and the chapter
    refresh fills every copy linked to it.
- **Hardcover** (`Hardcover/`, `@Observable HardcoverService`, GraphQL): two-way **reading-progress** sync, not a
  media server. Status `HardcoverBook.Status { local=0, library=1, reading=2, read=3 }`; **only 1/2/3 are ever
  POSTed** (`.local` is a local-only marker). Monotonic guards prevent backwards writes; auto-match on import has
  explicit duplicate detection. Progress goes on the book's read in progress (`update_user_book_read`), only while it's Currently Reading there, since that status starts the read: the percentage carried onto the read's own edition, seconds or pages by its `reading_format_id`, only forward, and kept short of the end, which would finish the read (finishing stays the Read status). A read whose edition has no length gets no progress (logged): no other edition is picked for it, since the edition on a user's read is theirs (decided). BookPlayer only chooses an edition when it adds the book to the user's library: its audiobook edition — `insert_user_book` with `edition_id`, found first by `libraryEntryQuery`: the default audiobook edition with a duration, else the most read one — since the read Hardcover starts takes the entry's edition; a book the user already has keeps theirs, and without an audiobook edition Hardcover gives the entry its default print edition. Sent whenever the book's whole-number percentage changes (`HardcoverProgressChanges`), off the 10 s progress feed: about 20 requests an hour on a 10-hour book, against Hardcover's per-user 5,000 a day / 60 a minute, shared with the user's other apps and keys (decided over a fixed cadence: a 10 s one would be ~720 an hour). API failures are log-and-swallowed so a Hardcover outage never blocks local
  playback. **One account at a time** (decided), connected one of two ways; neither connected → subscriptions torn
  down. Settings shows only Sign In until the user signs in (OAuth), then its toggles, which apply as they change
  (`@AppStorage`, no Save). An API key in Keychain `.hardcoverToken`, the bare key (`hc_pat_…`), can no longer be
  entered: one saved by an earlier version keeps syncing, but Settings shows Sign In for it, and signing in
  replaces it. `HardcoverService.apiKey(from:)`
  drops a pasted `Bearer ` (older tokens were copied with it, and ones saved that way read without it), and
  requests send `Authorization: Bearer <key>`, which the API requires. Or an OAuth sign-in (`HardcoverOAuth`):
  authorization code + PKCE through `ASWebAuthenticationSession` in a private (`.ephemeral`) browser session, so Hardcover's login form always shows and a logged-out user can switch accounts (Hardcover advertises no `prompt` values), redirect `bookplayer://hardcover/callback`,
  scopes `read:catalog read:library write:library read:me`, public client id `HardcoverOAuth.clientId` from `BP_HARDCOVER_CLIENT_ID` (no secret). Its tokens are one `HardcoverTokenSet` in `.hardcoverSession`, owned by the
  `HardcoverOAuthSession` actor: access tokens last a week, refresh tokens rotate on every use and a spent one sent
  again revokes the whole sign-in, so refreshes run one at a time and are never retried; only `invalid_grant` ends
  the sign-in. A refresh keeps the scopes first granted, so adding one to `HardcoverOAuth.scopes` leaves existing sign-ins without it
  (`HardcoverTokenSet.missingScopes`): calls that need it are skipped, not sent to a 403. Settings has no Sign In Again prompt yet (logging out and signing in again grants the scope): add one along with the first new scope. A sign-in replaces the key; OAuth wins if both exist. A link records the account's Hardcover user id
  (`me`, cached in `hardcoverUserId`) as its `hostId`; links made before that, or offline, have none. The
  server identifies a link by (item, provider, providerId) without the host, so letting several accounts link one
  item would need a server change first.

---

## Import · library · search · settings

- **Import** (`Import/`): files enter from the document picker / drag-drop, the **share extension** (writes into
  the App Group folder, picked up by a `DirectoryWatcher`), URL-open/intents, and remote downloads — all
  converging on `ImportManager` (`ObservableObject`). The folder watchers miss what arrives while the app is
  suspended, so `LibraryRootView` also scans Documents, the shared folder and the Inbox
  (`ImportManager.notifyPendingFiles()`) at launch, whenever the app becomes active (UIKit's
  `didBecomeActiveNotification`: `scenePhase` doesn't change in the app's `UIHostingController`), and on
  pull-to-refresh.
  A `bookplayer://download` link and a file opened from outside the app never wait for a screen or look for a scene
  (GH #1773): iOS can deliver them before the scene is active, or to an app already running with no screen. The link
  waits only for `awaitCoreServices()`, and `LibraryRootView` shows a download that began before it; the file is copied
  at once, and the scan finds it. (An opened file already in the app's folders is queued by the main screen when there
  is one, or found by the scan.) Other links that come before the services wait in `AppServices.pendingURLActions`
  until `LibraryRootView` has loaded the last book.
  Picked, dropped and opened files are first copied into
  Documents while their URLs still carry access, and the Documents watcher queues the copy. A file another app
  opens in place (iCloud Drive, On My iPhone) travels as the URL the system handed over (`Action.fileURL`; one
  rebuilt from its path can't read it) to `ImportManager.copyIntoDocuments`, which copies it off the main thread
  along with the system's temporary-folder copies (`copyFile(_:into:)`: a coordinated read, so iCloud Drive and
  other providers download the file first, staged in `tmp` and moved into Documents whole). A file that fails to
  copy is left out with no alert (the import screen shows what is really imported) and reported to Sentry.
  `ImportOperation` (async `Operation`, thread-safe via a
  barrier `lockQueue`) detects folder organization, handles zip/lpf (SSZipArchive: unpacked into
  `tmp/ImportArchives/<uuid>/`, a folder removed when the import finishes; `ImportOperation.removeLeftovers()` at
  launch clears what a crash left and, on a background queue (they can hold many GB), the `NSIRD_*` folders older
  versions never removed, GH #1709), drops system items wherever they sit in what it imports
  (`ImportOperation.systemItemNames`: Synology's `@eaDir`, `__MACOSX`, `Thumbs.db`, `desktop.ini`; imported, they
  became a folder or a book among the book's files, and a volume can't hold a folder, GH #1720),
  collision-safe-copies into the Processed folder (a taken name gets `-N`; a stem that would then pass the 255-byte name limit loses characters
  from its middle, keeping its start and end), and uses balanced `start/stopAccessingSecurityScopedResource`. It
  takes its files in a loop, an archive's items joining the end: a recursive call per file overflowed the operation
  thread's stack on batches of a few hundred. **A copy failure `SentrySDK.capture`s then `fatalError`s** —
  intentional (decided: the crash tells the user the batch isn't healthy), so fix what makes healthy batches fail
  rather than removing it. `ImportManager` queues a file once by its resolved path (the folder watchers' `/var/…`
  and the Files app's `/private/var/…` are one file), and not again while an import that took it runs
  (`prepareOperation` remembers its files until `start(_:)`'s completion): the import moves them out of their folders
  one at a time, so a scan could find the rest and offer them to a second import racing the first. A file gone or
  unreadable when queued never reaches the import
  screen, and one gone by the time Import is tapped is left out (checked at those two points only, not on every
  change to the queue). An archive that won't fit once unpacked stops the import there too, with an alert over the
  import screen (`ImportManager.checkSpaceForArchives()`); one that fails to unpack later is still deleted with no
  message. Book/folder
  records are created via `LibraryService.createBook/createFolder`; artwork is extracted lazily by
  `ArtworkService`, not inline. App-managed source files are removed after copy.
  **The import screen can't be swiped away** (`isModalInPresentation` in `ImportCoordinator`; the SwiftUI shell
  uses `interactiveDismissDisabled`): ✕ discards the queued files for good (`ImportManager.removeAllFiles`), and a
  swipe used to count as ✕. It landed on the sheet when the sheet came up just as the player was swiped closed.
  **Files that can't be played stay in the library** (decided 2026-12-26): covers, `.cue`, talking-book files
  (`.smil`, `ncc.html`), PDFs. They're imported, listed and backed up like any other, since the app may use them later
  (`.cue` chapters, GH #1195), so don't drop or hide them on import (only `systemItemNames` are). Playback passes over
  them (`SimpleLibraryItem.isSupportingFile`: no length, and a type that isn't audio or video) in one place,
  `PlaybackService.firstPlayableItem`, which next, previous, autoplay and a tap on a folder's artwork all go through; a
  folder's progress leaves them out, while its "N Files" counts them. An image in a folder is its cover until one is
  set (`AVAudioAssetImageDataProvider`: `cover`/`folder`/`front`, then the folder's name, then the first by name).
  **The artwork cache** (`ArtworkService.cache`) is Kingfisher's disk cache in the App Group, keyed by the item's
  `relativePath`, with no expiry; a cover set by hand lives only there, so it moves with its item
  (`LibraryService.changePath`). Kingfisher names each file by a hash of
  the key (MD5 in 7.x, SHA-256 since 8.x), so a Kingfisher update that changes it hides every cached cover: 6.0.0
  did, and covers set by hand fell back to the embedded ones. `AppServices` restores 7.x files once at launch,
  off the main thread but before any screen shows artwork (`ArtworkService.restoreLegacyCacheFiles`, flag `legacyArtworkRestored`;
  decided: the old cover wins). Write to the cache through Kingfisher, never by moving files into its folder:
  the disk storage lists the folder once at launch and treats a name it hasn't seen as not cached.
  **The import's "where should these go?" prompt is `ImportPlacementPrompt`, owned by `LibraryRootView`, not
  one of the list's alerts.** SwiftUI drops a presentation started while something covers the library or is
  still leaving it, and a dropped value in the list's single `activeAlert` slot used to block every later list
  alert until relaunch. So: the import screen starts the import only once it has closed
  (`finishPresentation(animated:completion:)`); the prompt waits until `ListStateManager.coversOnScreen` is
  empty (covers register in their content's `onAppear` and leave in the presentation's `onDismiss`: a new cover
  over the library must do the same), the import screen is gone (`ImportManager.isImportScreenShown`) and the
  Library tab is on screen; and it carries the imported items' uuids, reading their current paths when an
  option is picked (`LibraryService.getItemRefs(forUuids:)`). The list's own sheets and alerts aren't waited
  for: the prompt closes one (seen with a sheet), or is dropped under it, lost, and cleared when the next
  import screen or cover closes (streams are confirmed in the media-server browser) so it can't block later
  prompts. Its actions and the list's multi-select share
  `LibraryOrganizer`. An alert that leads to another (Move → the folder name) uses a separate alert, set from
  the first one's button: switching one alert's contents (nil, then the next) can be dropped mid-animation.
  **Transfer from Computer** (library add menu → `Import/TransferView`, `MainView`'s library sheet): a
  BrowserDrop session (an upload-only HTTP server on the local network, port 80, then 8080, then any
  free port, no password by design) lives exactly as long as the sheet, which owns `TransferViewModel`. The sheet is the
  `ImportConfirmationView` shell: its `emptyState` shows the address until the first file arrives, then the
  files are listed like an import, removable (`BrowserDropServer.removeReceivedItem(at:)`). Uploads wait in
  BrowserDrop's `tmp` staging and only complete files count; progress shows on the web page only. An upload
  that would take a name the session already uses in another form (a file where a folder is, the reverse, or
  another case on a Mac) is refused by BrowserDrop with 409, and the page says so. Done never goes through
  Documents or the import screen: `BrowserDropServer.finish()` hands over the session folder (the uploaded
  tree; BrowserDrop never touches it again) and an `ImportOperation(files:libraryService:ownedSourceRoot:)`
  with that folder as its owned root goes on `ImportManager.operationPublisher`, as the import screen's own
  Done does, so the library runs it and shows the placement prompt once the sheet's cover is gone. The
  operation removes that folder when it finishes and suggests no folder named after it. Cancel, closing the
  sheet any other way, or the app being killed, wipes staging (`TransferViewModel.removeLeftovers()` at
  launch clears BrowserDrop's staging root, an unfinished handed-over folder included); going to
  the background suspends the server and coming back resumes it on the same port, keeping what arrived. The
  sheet keeps the screen awake, restoring the previous `isIdleTimerDisabled` (the player sets it too).
- **Library** (`Library/ItemList/…`, backed by `Shared/Services/LibraryService.swift`): the main list, folders,
  and drag-drop reordering. **Ordering model (query-time sort):** `orderRank` means ONLY the user's custom
  arrangement (written by drag/reverse/Custom-freeze/one-shot sorts and by sync; never by an automatic sort).
  An automatic sticky sort is applied at fetch time — `resolveSortDescriptors` in `LibraryService` maps the
  location's effective sort to `SortType.sortDescriptors` (`localizedStandardCompare:` + `orderRank` tie-break);
  sync may overwrite ranks freely — the rendered order only follows ranks where the effective sort resolves to
  rank order: Custom, `.unresolved`/bound locations, and any target with no `preferencesService` wired.
  **watchOS wires a pull-only `PreferencesSyncService`** (constructed in `ExtensionDelegate`, bootstrapped at
  launch, refreshed before each list sync in `RemoteItemListViewModel`), so the watch renders the same sticky
  sort as the phone; nothing on the watch writes sort prefs, and the pull is gated on the sync entitlement so
  free accounts never make the request. Rank
  updates always sync (no auto-sort suppression exists anymore). **Both mutation invariants live in
  `freezeVisibleOrder(at:transform:)`** — the single core of `reorderItems`/`reverseContents`/
  `adoptCurrentOrderAsCustom`: (1) capture-before-flip — the effective (visible) descriptors are resolved
  **before** the pref flips to `.custom`, else the mutation acts on rank order instead of what the user sees;
  (2) the `.custom` pref write precedes the rank rebuild so the next fetch doesn't re-sort the user's
  arrangement away. Route any new user-arrangement rank mutation through that helper (the one-shot
  materialization for `.unresolved` locations in `sortContents` is the deliberate exception — it has no pref
  key to flip). Playback prev/next walks
  `getOrderedSiblings` (visible order, lightweight entries), not rank cursors. A correct fetch order doesn't
  update a list already on screen: `ItemListView` holds fetched rows, so under "Most recent" it re-fetches when
  a book starts playing (`.bookPlayed`), when it holds that book and its first row isn't already the book or a
  folder holding it. Only a play stamps a book played: `play(origin:)` stamps
  the book and its parent folders as it starts and saves at once (the list's dictionary fetch reads only saved
  rows), not at the progress tick's delayed save, and the CarPlay Now Playing claim doesn't. Opening a book
  (`setLibraryLastBook`) only makes it the library's last book: a date stamped there read as this device's newest
  play and hid a newer one from another device. On logout,
  `PreferencesSyncService` freezes automatically-sorted locations into ranks before wiping `library_sort:*`,
  so sign-out doesn't visibly re-scramble the library.
  UI reads on `viewContext`, background on `backgroundContext`, only `Simple*` snapshots cross back to UI.
  **The item menus read the download state as the list draws.** A tile's long-press menu and a row's swipe
  actions ask `syncService.getDownloadState`, which SwiftUI can't observe, so `ItemListViewModel` sends
  `objectWillChange` when one of its items finishes, fails or cancels a download (`bindDownloadStateChanges`,
  matched by the file's own path: a download resumed after a relaunch is filed under its top-level folder) and
  when it offloads one; without that the menu kept a stale action ("Cancel download" on a downloaded book, "Remove
  from device" on an offloaded one) until something else redrew the list. The tile's badge follows the download
  publishers on its own (`ItemArtworkView`).
  **A move never lands on a taken name** (as on Android): `LibraryService.moveItems` moves each item under its
  current name (its path's last component, at the root too) and leaves one whose name another item or a file
  already has at the destination where it is, returning it (a streamed item has no file, so the library is
  asked). Callers sync only what moved and report the clash with `LibraryService.nameTakenError`, the error
  `FileManager` itself throws, worded and localized by iOS. "Delete folder only" is refused when a child's name
  is taken in the folder's parent: nothing moves and the folder stays. A move recounts the folders items left and
  landed in, never a moved folder or volume: a volume's `details` can be the author someone typed and its progress is
  its own position, and a synced folder has no contents here until it's opened, so it would count as empty.
  **An item's path changes in one place, `LibraryService.changePath`,** for a move and a rename alike: it takes along
  the item's cover, then a folder's contents with theirs. The file on disk, the widgets and `.libraryPathsChanged` are
  its callers' job (`moveItems`, `renameFolder`). It fetches the contents BEFORE changing the folder's path: a child
  with unsaved changes (the book playing) is matched in memory against the folder's new path and was skipped, keeping
  the old path while its file moved. Code that holds an item across a rename or a move has to find it again: by the
  path `renameFolder` returns (the details screen's save), or by uuid (a waiting cover upload, Hardcover's auto-match).
  **Layouts:** List, Grid (cards) or Covers (`LibraryLayout`, synced as `library_layout:style`); the grid is
  `ItemListView+Grid.swift` + `LibraryTileView`. A tile dragged on from a long press (its menu open, or while
  selecting) reorders, through iOS 27's `reorderable()`/`reorderContainer`; on iOS 26 only the List reorders. A
  `dropConfiguration` makes other apps' files a copy (the "+" badge) and tile drags a move. Two iOS 27.0 SwiftUI bugs shape it: a reorderable item whose view comes down to an
  `if`/`switch` with only modifiers above it crashes on lift (the tile wrapper is a `ZStack`), and a drop
  destination on any ancestor of the reorder container (the old tab-wide `onDrop`, or even the grid's scroll view)
  misplaces where a tile lands. So files dropped from other apps are accepted per screen
  (`acceptsDroppedFiles()` on the grid itself, right after `reorderContainer`; on the List; on the empty state),
  never on an ancestor of the grid.
  `LazyVGrid` sizes each row to its tallest tile, and a card fills its row (`frame(maxHeight: .infinity)`), so
  a row lines up while each card fits its own text (title up to two lines, three at the accessibility sizes;
  author up to two). A folder is a stack inside a book's square: two dimmed leaves of the default artwork
  above a shorter front cover, its artwork fitted on a blurred copy of itself (`ItemArtworkView`'s `aspectRatio`
  and `contentMode`). The tile's content shapes go around the stack, so a folder lifts into its menu or a drag
  with its leaves. The progress mark is the list's own (`CircularProgressView` / `PercentageProgressView`): a
  card scales the wheel (15% of its width), never the percentage label, which grows with Dynamic Type only.
  Covers use 100 pt tiles, 140 pt in a regular-width window (iPad, iPhone Duo open). On a Mac ("Designed for
  iPad", drawn at 77%) every tile minimum is 1.3× and follows the Text Size setting, the Mac's stand-in for
  Dynamic Type (`BPFontModifier.macOSScaleFactor`). Across a fold running top
  to bottom (iPhone Duo half open in landscape, read from `reservedRegions(kind: .division)`, iOS 27.1) the
  grid switches to fixed columns that leave the fold in a gap (`FoldedTileColumns`): one tile width on both
  sides, so rows still line up, with the leftover space at the outer edges.
- **Search** (`Search/`): **local-only** CoreData search (`LibraryService.searchAllBooks`), 0.3s debounce,
  results grouped by parent folder. Remote search lives in the integration view models, **not** here — don't
  expect network calls in `Search/`. The Search tab finds books only, across the library; selecting it focuses
  its field (`tabViewSearchActivation(.searchTabSelection)`). Each library level also has its own search with
  All / Books / Folders scopes (`bpSearchable`, `LibraryService.filterContents`, recursive over the folder's
  subtree). Closing that search resets the scope to All: the scope bar hides with search, so a leftover scope
  would keep the list filtered with nothing on screen saying so.
- **Settings** (`Settings/`): SwiftUI `Form` + `SettingsScreen` route enum; gating reads
  `accountService.accessLevel`. Integrations entry is `SettingsIntegrationsSectionView` → `MediaServersView` /
  Hardcover.

---

## Conventions

- **Prefer native Apple / SwiftUI APIs** over custom implementations.
- **Localization:** every user-facing string via `"key".localized`
  (`Shared/Extensions/String+BookPlayer.swift` → `NSLocalizedString`; no SwiftGen/`L10n`). New keys go in
  `BookPlayer/Base.lproj/Localizable.strings`; ~27 locales are community-translated — flag a **missing Base key** or a
  hardcoded literal, but do **not** nitpick the wording of existing translations.
- **Accessibility is first-class** (audiobook app, many low-vision users). New interactive SwiftUI controls need
  `accessibilityLabel` (and `accessibilityValue` where stateful) and must respect Dynamic Type — use the
  `bpFont(_:)` modifier, not fixed `.font(.system(size:))`. `Services/VoiceOverService.swift` builds VoiceOver
  strings; live content uses the `DynamicAccessibilityLabel` mechanism, not a static snapshot.
- **Mocks are Sourcery `AutoMockable`:** mark a protocol `/// sourcery: AutoMockable`; output is
  `BookPlayer/Generated/AutoMockable.generated.swift` (**DO NOT EDIT**, SwiftLint-excluded, regenerate via
  Sourcery over `Templates/AutoMockable.stencil`). A protocol change needs regeneration or the test target won't
  build. Install it with `brew install sourcery` (2.4.1; its output matched 2.3.0's but for the header) and run
  `sourcery` at the repo root, which reads `.sourcery.yml`. **New service logic should come with a test** in `BookPlayerTests/` (XCTest only — no Swift Testing).
- **App Group correctness:** data/defaults/files shared with widgets/watch/extension must use the App Group
  container / `UserDefaults.sharedDefaults`, not `.standard`. The App Group id
  `group.$(BP_BUNDLE_IDENTIFIER).files` must stay consistent across the app, watch, widgets, and share-extension
  entitlements — it is the sole data channel for widgets and the share extension.
- **Combine:** long-lived subscriptions → `private var disposeBag = Set<AnyCancellable>()` + `.store(in:)`;
  single-purpose → a named `AnyCancellable?` that is `.cancel()`'d before rebind. `[weak self]` in sinks/closures
  is the norm — match it. A sink that touches UI needs `.receive(on: DispatchQueue.main)`.
- **`@MainActor` is the UI/service isolation convention.** Off-main → main hops are explicit
  (`Task { @MainActor in … }` / `.receive(on:)`).
- **Write new code for Swift 6's concurrency rules.** The project still builds in Swift 5 mode, so a clean build says
  nothing about them; strict mode will be turned on later (decided 2026-12-27). Lines a change adds or edits must have
  no warning under complete checking. To see them, build with it on, in a derived data folder of its own (the setting
  rebuilds everything), for each scheme touched (`BookPlayer`, and `BookPlayerWatchKit` for `Shared/`):
  `xcodebuild … SWIFT_STRICT_CONCURRENCY=complete -derivedDataPath <folder> build`. Warnings that were there before are
  left for that migration.
  - `nonisolated` on a stored `let` of a `Sendable` type (an actor included) is only for a `public` one that another
    module reads off its actor. Inside the module it's implicit (SE-0434), so on a private or internal `let` it says
    nothing. Functions and computed properties do need it.
  - An async helper that takes a closure runs where its caller does with
    `isolation: isolated (any Actor)? = #isolation`; without it, the closure is sent to another executor, an error in
    Swift 6 (`withoutSuspension` in `AudiobookShelfSessions.swift`).
  - `@unchecked Sendable`, `nonisolated(unsafe)` and `@preconcurrency` switch the check off: say in a comment what
    makes it safe (a lock, one queue).
  - State that several threads need at once, without waiting for an actor, goes inside an
    `OSAllocatedUnfairLock(initialState:)` (`RemoteFileReader`): nothing reaches it without the lock, so the class is
    `Sendable` with the check on, unlike with an `NSLock` beside it. Not `Mutex` until watchOS 10 is dropped (decided
    2026-12-27).
- **Coming back to the foreground: UIKit's notifications, never `scenePhase`.** The app hosts SwiftUI in a
  `UIHostingController` (`AppHostingViewController`), where `scenePhase` doesn't change when the app goes to the
  background or comes back, so an `onChange(of: scenePhase)` never runs (checked 2026-11-24 on both tabs).
  Use `UIApplication.didBecomeActiveNotification` (or `willEnterForeground…`/`didEnterBackground…`) through
  `.onReceive(NotificationCenter.default.publisher(for:))`.
- **Crash fixes carry a Sentry trailer.** When a commit fixes a crash tracked in Sentry, put
  `Fixes BOOKPLAYER-<id>` on its own line in the **commit message** (the short id is in the Sentry issue URL; one
  per line). Sentry's GitHub integration then resolves the issue in the release that ships the commit, so a crash
  from that release or later reopens it and one from an older build doesn't. PRs land as merge commits or
  squashes: keep the line in the fix commit, or in the squash commit's message. A PR description alone never
  reaches git history. Don't plain-"Resolve" an issue in the Sentry UI, since any older build's crash reopens it.
  A fix that shipped without the line is backfilled with
  `PUT /api/0/organizations/tortuga-power/issues/<id>/` and
  `{"status":"resolved","statusDetails":{"inRelease":"com.tortugapower.audiobookplayer@X.Y.Z+build"}}`.

---

## High-risk invariants — reviewer hotlist

The crash surfaces and invariants most likely to be broken by a change. (The full severity rubric lives in
`.github/claude/review-guide.md`; this is the architecture-backed "why".)

1. **CoreData threading:** never pass an `NSManagedObject` across threads — use `Simple*` / `Playable*` snapshots;
   UI on `viewContext`, background on `backgroundContext`. `saveContext` `fatalError`s; there is no merge policy,
   so conflicts crash.
2. **CoreData model change without the full 5-step manual-migration ritual** (auto-inference is OFF) → crashes
   existing installs.
3. **SwiftData:** don't share a `ModelContext` across actors; the sync-queue lives behind the
   `SyncQueueRepository` actor; `MigrationPlan.injectedCoreDataContext` must be set before the container
   is built.
4. **Retain cycles / Combine leaks:** missing `[weak self]` in a sink; an `AnyCancellable` not stored; a named
   subscription not `.cancel()`'d before rebind (`PlayerManager` depends on this).
5. **UI/state mutated off the main actor** without a `@MainActor` hop / `.receive(on: .main)`.
6. **Player / AVAudioSession lifecycle:** `currentItem` swap without re-binding the chapter subscription;
   unbalanced KVO on player-item status; unhandled interruption / `mediaServicesWereReset`; a `beginBackgroundTask`
   without a matching `endBackgroundTask` on **every** path including errors. The rest is in `Shared/Player/CLAUDE.md`.
7. **`SyncService.isActive`** assigned directly instead of via `updateSyncEnabled(_:)` / `logout()`, or the
   `.logout` / `.accountUpdate` / `teardownTask`-await contract broken.
8. **Entitlement gating** that trusts client-only RevenueCat state for a server-billed resource, or gates sync
   without going through `AccountService`.
9. **Secrets:** committing/overwriting real `Debug.xcconfig` / `Release.xcconfig`, or hardcoding a key instead of
   the xcconfig → `Configuration` path.
10. **Force-unwrap / `try!` on remote or decoded data** (network / JSON / S3) — a bad payload crashes.
11. **App Group correctness** for anything consumed by widgets/watch/extension.
12. **`BookPlayerKit` boundary:** `Shared/` importing app-layer types.
13. **Integration session-expiry / token contracts** (see the integrations section).
14. Hand-editing `Generated/AutoMockable.generated.swift`; adding code to a top-level **empty stub** folder.
15. **SDK-only result-builder content:** an `if` or several statements inside a `ForEach` that builds rotor or toolbar
    content uses `Optional`/`TupleContent` conformances that, with the iOS 27 SDK, exist only on iOS 27 → launch
    crash on older iOS (5.22.1). Filter the data before the `ForEach` instead.
