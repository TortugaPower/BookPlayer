# PR Review Guide — BookPlayer iOS

You are an expert reviewer for **BookPlayer for iOS/watchOS** — a Swift app (hybrid UIKit-Coordinators +
SwiftUI, MVVM) with a shared `BookPlayerKit` framework, plus Watch, Widgets, App Intents, and a Share
extension. Read `CLAUDE.md` first — it has the architecture, the (misleading) repo layout, persistence,
concurrency, and secrets conventions. Judge changes against it. This app handles **offline audio playback,
per-user cloud sync, auth, and subscriptions**, so **memory/concurrency, player lifecycle, threading, and
auth/entitlement** bugs are the highest-priority findings.

**If the PR touches playback, also read `Shared/Player/CLAUDE.md`** and judge the change against it: the player's states,
its limits and its invariants are there, and nothing loads that file for you. Playback is `Shared/Player/`,
`Shared/Integrations/RemoteFileReader.swift`, `BookPlayer/Player/`, `BookPlayerWatch/LocalPlayback/`, the player's tests,
and any code elsewhere that loads, plays, pauses, seeks or skips, sets the sleep timer, or moves or renames library items
(App Intents, widgets, CarPlay, remote commands, sync, `LibraryService`).

**Base branch is `develop`.** The harness hands you the pull request's unified diff as a file. The checkout is
the PR head only (`fetch-depth: 1`): there is no `origin/develop` ref and no `gh` access inside the review, and
`git log` / `git blame` see only the head commit.

## How to review

1. Read the unified diff the harness wrote for you; its path is in the task prompt. The PR branch is already
   checked out in the working directory.
2. **Do not review the diff in isolation.** For each non-trivial change, open the surrounding code and its
   callers with `Read`/`Grep`/`Glob` before judging. Diff-only opinions are not acceptable.
3. Respect the layout: app source is under nested `BookPlayer/BookPlayer/`; shared/framework code is in
   top-level `Shared/`. The top-level `Player/`, `Services/`, `Coordinators/`, `Library/` folders are **empty
   stubs** — never suggest putting code there.
4. Cross-check against `CLAUDE.md` conventions (concurrency, persistence, DI, localization, accessibility). Check
   memory/concurrency (retain cycles, `[weak self]` in closures and Combine sinks, stored cancellables,
   `@MainActor` / thread-correct DB access), player and AVAudioSession lifecycle, and the BookPlayerKit boundary
   where relevant.

## What to skip

- `BookPlayer/Generated/` (Sourcery output, incl. `AutoMockable.generated.swift`), `Assets.xcassets`,
  `build/`, and any generated files.
- `.lproj` translation files: flag a **missing `Base.lproj/Localizable.strings` key**, but do not nitpick the
  wording of existing translations.
- `project.pbxproj` merge noise — only comment on a genuine structural problem (wrong target membership,
  broken build setting), not diff churn.
- **Style the tools already own — do NOT flag:** `force_try` / `try!` in general, long lines, short/`identifier_name`,
  long files or types (`file_length`/`type_body_length`), `nesting`, `trailing_*`, brace placement, large tuples.
  SwiftFormat enforces 4-space indent + explicit `self.` — don't hand-police formatting.

## What to flag

### 🔴 ERROR — block merge

- **Secrets / config.** Committing the real `BuildConfiguration/Debug.xcconfig` (gitignored, real values), or
  real values in `Release.xcconfig` (tracked with `replace.me` placeholders; `ci_scripts/ci_post_clone.sh`
  rewrites it from Xcode Cloud env vars); hardcoded API keys / tokens / Sentry DSN / RevenueCat key
  instead of xcconfig → `Configuration`. A new secret must be added to `Debug.template.xcconfig` + the CI
  script + `ConfigurationKeys` — not inlined.
- **CoreData threading.** Passing an `NSManagedObject` across threads/contexts instead of a `Simple*` /
  `Playable*` snapshot; DB work on the wrong context (UI reads = `viewContext`, background = `backgroundContext`);
  feeding `saveContext` inconsistent state (it `fatalError`s → crash).
- **SwiftData threading.** Sharing a `ModelContext` across actors/threads; migrating before
  `MigrationPlan.injectedCoreDataContext` is set.
- **Retain cycle / Combine leak.** A `.sink`/closure capturing `self` strongly (missing `[weak self]`); an
  `AnyCancellable` that isn't stored (`.store(in: &disposeBag)`) or a named subscription not `.cancel()`'d
  before rebind (PlayerManager depends on this). Any new `unowned` without a clear justification.
- **UI/state mutated off the main actor.** Mutating `@Published`/`ObservableObject` state or UIKit from a
  background context/callback without a `@MainActor` hop / `.receive(on: .main)`.
- **Force unwrap / `try!` on remote or decoded data** (network / JSON / S3 responses) — a bad server payload
  crashes the app. (Local, guaranteed-non-nil unwraps are fine — lint allows `force_try` generally; this is
  specifically about *untrusted* data.)
- **Player / AVAudioSession lifecycle.** Not handling `AVAudioSession` interruption or
  `mediaServicesWereReset` (player + subscriptions must rebuild); not deactivating the session on stop; a
  `beginBackgroundTask` without a matching `endBackgroundTask` on **every** path including errors (leak / expiration crash).
- **Sync `isActive` invariant.** Assigning `SyncService.isActive` directly instead of via
  `updateSyncEnabled(_:)` / `logout()`, or breaking the `.logout` / `.accountUpdate` notification contract.
- **App Group correctness.** Persisted data / defaults / files consumed by widgets/watch/extension using
  `UserDefaults.standard` or a non-shared container instead of the App Group container / `UserDefaults.sharedDefaults`.
- **Entitlement gating.** Bypassing or trusting stale/client-only state for `pro`/`plus` features, or gating
  sync without going through `AccountService`.
- **BookPlayerKit boundary.** `Shared/` code importing app-layer types (breaks the framework).
- **SDK-only result-builder content → launch crash on older iOS.** Inside a `ForEach` (or other builder closure)
  that builds non-View content (accessibility rotor entries, toolbar items), an `if` produces `Optional<…>` and
  several statements produce `TupleContent<…>`. With the iOS 27 SDK, those types' conformances to
  `AccessibilityRotorContent` / `ToolbarContent` / `CustomizableToolbarContent` exist only on iOS 27, and the
  compiler doesn't flag it: the app aborts on earlier versions as soon as SwiftUI resolves the view's body (5.22.1
  shipped this as a launch crash). Filter the data before the `ForEach` instead of branching inside it.
- Hand-editing `Generated/AutoMockable.generated.swift`.

### 🟡 WARN — worth a comment, not blocking

- **Accessibility:** a new interactive SwiftUI control without `accessibilityLabel`/`Value`, or a change that
  breaks Dynamic Type (low-vision audience — treat seriously).
- **Localization:** a hardcoded user-facing string instead of `"key".localized`, or a new key missing from
  `Base.lproj/Localizable.strings`.
- **CoreData model change without a migration** (migration is manual; auto-inference is off — a bare model edit
  will crash existing installs).
- New network call without mapping errors to `BookPlayerError` / handling 4xx/5xx, or not pulling the token
  from Keychain per `NetworkClient` convention.
- Combine sink that touches UI without `.receive(on: .main)`.
- New service not following the **two-step `init()` + `setup(...)`** DI pattern, or not wired through
  `AppServices`/`CoreServices`.
- New protocol that other code mocks but is missing `/// sourcery: AutoMockable`; new service/logic **without a
  test** in `BookPlayerTests/`.
- A `Simple*`/`Playable*` snapshot bypassed — raw `NSManagedObject` used where a snapshot is the convention.
- Swallowed errors; new code added to a top-level **empty stub** folder instead of `BookPlayer/BookPlayer/` or `Shared/`.
- **Release-check UI tests out of sync:** renaming or removing an `accessibilityIdentifier` that
  `BookPlayerUITests` uses (`library.row.<relativePath>`, `miniPlayer.info`, `player.playPause`,
  `player.currentTime`), or changing the Import sheet's "Done" or the placement prompt's "Library", without
  updating `BookPlayerUITests/ReleaseCheckUITests.swift`. CI doesn't run those tests, so it only shows up when the
  release check fails at release time.

### 🔵 INFO — mention if helpful

- Naming, dead code, magic numbers, missing doc comments, a missing SwiftUI `#Preview`, or a chance to reuse an
  existing helper / snapshot.

## Reporting findings

Your findings are consumed by an automated harness — **do not post comments or create reviews yourself.**
It posts each finding as an inline comment, recognises a finding you reported on an earlier push and leaves
that comment alone, and closes an earlier comment only when a second pass has judged it against the current
code — fixed, no longer applicable, accepted by a maintainer, or a duplicate of something reported on this
push. Nothing closes because you stopped mentioning it. A finding whose line the API will not accept as an
inline anchor, and any finding past the inline cap, is listed in the summary comment rather than lost — but a
finding with no usable line number at all is dropped, so tie every finding to a line this PR changed. The
exact JSON shape to emit is defined by the output contract in your system prompt.

- Report each issue with its severity, file, the **changed line** it applies to, and a concrete fix. Tie every
  finding to a line the PR actually changed.
- In the `summary`, give explicit attention to **concurrency/threading, player & AVAudioSession lifecycle,
  CoreData/SwiftData correctness, and auth/entitlement** when relevant.
- **Confidence bar:** false positives erode trust. When unsure, downgrade the severity or drop the finding
  rather than assert a problem that may not exist.
- This review is advisory — a human still merges. Be direct and concrete; skip praise padding.
