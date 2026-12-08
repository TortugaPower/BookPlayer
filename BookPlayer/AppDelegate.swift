//
// AppDelegate.swift
// BookPlayer
//
// Created by Gianni Carlo on 7/1/16.
// Copyright © 2016 BookPlayer LLC. All rights reserved.
//

import AVFoundation
import AppIntents
import BackgroundTasks
import BookPlayerKit
import Combine
import CoreData
import Intents
import MediaPlayer
import RevenueCat
import Sentry
import StoreKit
import UIKit
import WatchConnectivity

@UIApplicationMain
class AppDelegate: UIResponder, UIApplicationDelegate, BPLogger {
  static weak var shared: AppDelegate?    

  var window: UIWindow?

  /// Internal property used as a fallback in ``activeSceneDelegate``
  var lastSceneToResignActive: SceneDelegate?
  /// Access the current (or last) active scene delegate to present VCs or alerts
  var activeSceneDelegate: SceneDelegate? {
    if let scene = UIApplication.shared.connectedScenes.first(
      where: { $0.activationState == .foregroundActive }
    ) as? UIWindowScene,
      let delegate = scene.delegate as? SceneDelegate
    {
      return delegate
    } else {
      return lastSceneToResignActive
    }
  }
  /// Reference for observers
  private var crashReportsAccessObserver: NSKeyValueObservation?
  /// Background refresh task identifier
  private lazy var refreshTaskIdentifier =
    "\(Bundle.main.configurationString(for: .bundleIdentifier)).background.refresh"
  /// Database backup task identifier
  private lazy var databaseBackupTaskIdentifier =
    "\(Bundle.main.configurationString(for: .bundleIdentifier)).background.database.backup"
  /// Answers iOS's relaunches and wakes for the background transfer sessions
  private lazy var backgroundSessionWakes = BackgroundSessionWakeCoordinator(dependencies: .live)

  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    Self.shared = self

    // Register fallback defaults before anything reads UserDefaults, so a fresh
    // install follows the system appearance instead of defaulting to light mode.
    UserDefaults.standard.register(defaults: [
      Constants.UserDefaults.systemThemeVariantEnabled: true,
      Constants.UserDefaults.videoEnabled: false,
      Constants.UserDefaults.videoPictureInPictureEnabled: false,
    ])

    // Hardcover settings live in the shared (app group) suite. Register their defaults
    // there so the service (`bool/object(forKey:)`) and the settings UI (`@AppStorage`)
    // resolve to the same value before the user explicitly saves anything.
    UserDefaults.sharedDefaults.register(defaults: [
      Constants.UserDefaults.hardcoverAutoAddWantToRead: true,
      Constants.UserDefaults.hardcoverReadingThreshold: 1.0,
    ])

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(self.messageReceived),
      name: .messageReceived,
      object: nil
    )

    // Before anything can wake a session: a session's "finished events" may arrive before
    // iOS hands over its handler, and must not find no one listening
    _ = backgroundSessionWakes
    // register background refresh tasks
    self.setupBackgroundRefreshTasks()
    // register for remote events
    self.setupMPRemoteCommands()
    // Setup RevenueCat
    self.setupRevenueCat()
    // Setup Sentry
    self.setupSentry()
    // Drop uploads left by a Transfer session the app never finished (a crash or a force-quit)
    TransferViewModel.removeLeftovers()
    // Drop archives an import unpacked and never removed (GH #1709)
    ImportOperation.removeLeftovers()
    // Setup core services
    AppServices.shared.setupCoreServices()

    // The extension-safe framework can't reach UIApplication.shared itself; the SSO flow's
    // presentation anchor comes from here, the one process that owns windows.
    WebAuthenticationSession.foregroundWindowProvider = {
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) else {
        return nil
      }
      return scene.keyWindow ?? scene.windows.first
    }

    return true
  }

  /// Stays on the app delegate with scenes (TN3187). The handler is called once the
  /// session's events are handled — for uploads, once the next parts are queued.
  func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    backgroundSessionWakes.handleEvents(forSession: identifier, completionHandler: completionHandler)
  }

  /// The system's playback suggestions, Siri and Shortcuts play books through this handler. The app
  /// declares `INPlayMediaIntent` itself (`INIntentsSupported`), so playback starts here even on a
  /// launch in the background
  func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
    guard intent is INPlayMediaIntent else { return nil }

    return PlayMediaIntentHandler()
  }

  @objc func messageReceived(_ notification: Notification) {
    guard
      let message = notification.userInfo as? [String: Any],
      let action = CommandParser.parse(message)
    else {
      return
    }

    DispatchQueue.main.async {
      ActionParserService.handleAction(action)
    }
  }

  override func accessibilityPerformMagicTap() -> Bool {
    guard
      let playerManager = AppServices.shared.coreServices?.playerManager,
      playerManager.currentItem != nil
    else {
      UIAccessibility.post(
        notification: .announcement,
        argument: "voiceover_no_title".localized
      )
      return false
    }

    playerManager.playPause()
    return true
  }

  // MARK: - Media Player Remote Commands

  func setupMPRemoteCommands() {
    Task {
      self.setupMPPlaybackRemoteCommands()
      self.setupMPSkipRemoteCommands()
    }
  }

  func setupMPPlaybackRemoteCommands() {
    let center = MPRemoteCommandCenter.shared()
    // Play / Pause
    center.togglePlayPauseCommand.isEnabled = true
    center.togglePlayPauseCommand.addTarget { (_) -> MPRemoteCommandHandlerStatus in
      guard let playerManager = AppServices.shared.coreServices?.playerManager else {
        return .commandFailed
      }

      let wasPlaying = playerManager.isPlaying
      playerManager.playPause()

      if wasPlaying,
        UIApplication.shared.applicationState == .background
      {
        self.scheduleAppRefresh()
      }
      return .success
    }

    center.playCommand.isEnabled = true
    center.playCommand.addTarget { (_) -> MPRemoteCommandHandlerStatus in
      guard let playerManager = AppServices.shared.coreServices?.playerManager else {
        return .commandFailed
      }

      let wasPlaying = playerManager.isPlaying
      playerManager.playPause()

      if wasPlaying,
        UIApplication.shared.applicationState == .background
      {
        self.scheduleAppRefresh()
      }
      return .success
    }

    center.pauseCommand.isEnabled = true
    center.pauseCommand.addTarget { (_) -> MPRemoteCommandHandlerStatus in
      guard let playerManager = AppServices.shared.coreServices?.playerManager else {
        return .commandFailed
      }

      playerManager.pause()

      if UIApplication.shared.applicationState == .background {
        self.scheduleAppRefresh()
      }

      return .success
    }

    setupChangePlaybackPositionCommand()
  }

  func setupChangePlaybackPositionCommand() {
    let center = MPRemoteCommandCenter.shared()
    center.changePlaybackPositionCommand.isEnabled = UserDefaults.standard.bool(
      forKey: Constants.UserDefaults.seekProgressBarEnabled
    )
    center.changePlaybackPositionCommand.addTarget { remoteEvent in
      guard
        let playerManager = AppServices.shared.coreServices?.playerManager,
        let currentItem = playerManager.currentItem,
        let event = remoteEvent as? MPChangePlaybackPositionCommandEvent
      else { return .commandFailed }

      var newTime = event.positionTime

      if UserDefaults.sharedDefaults.bool(forKey: Constants.UserDefaults.chapterContextEnabled),
        let currentChapter = currentItem.currentChapter
      {
        newTime += currentChapter.start
      }

      playerManager.jumpTo(newTime, recordBookmark: true)

      return .success
    }
  }

  // For now, seek forward/backward and next/previous track perform the same function
  func setupMPSkipRemoteCommands() {
    let center = MPRemoteCommandCenter.shared()
    // Forward
    if PlayerManager.isForwardChapterSkip {
      center.skipForwardCommand.isEnabled = false
    } else {
      center.skipForwardCommand.preferredIntervals = [NSNumber(value: PlayerManager.forwardInterval)]
    }
    center.skipForwardCommand.addTarget { (_) -> MPRemoteCommandHandlerStatus in
      guard let playerManager = AppServices.shared.coreServices?.playerManager else { return .commandFailed }

      playerManager.forward()
      return .success
    }

    center.nextTrackCommand.addTarget { (_) -> MPRemoteCommandHandlerStatus in
      guard let playerManager = AppServices.shared.coreServices?.playerManager else { return .commandFailed }

      playerManager.forward()
      return .success
    }

    center.seekForwardCommand.addTarget { (commandEvent) -> MPRemoteCommandHandlerStatus in
      guard let cmd = commandEvent as? MPSeekCommandEvent,
        cmd.type == .endSeeking
      else {
        return .success
      }

      guard let playerManager = AppServices.shared.coreServices?.playerManager else { return .success }

      // End seeking
      playerManager.forward()
      return .success
    }

    // Rewind
    if PlayerManager.isRewindChapterSkip {
      center.skipBackwardCommand.isEnabled = false
    } else {
      center.skipBackwardCommand.preferredIntervals = [NSNumber(value: PlayerManager.rewindInterval)]
    }
    center.skipBackwardCommand.addTarget { (_) -> MPRemoteCommandHandlerStatus in
      guard let playerManager = AppServices.shared.coreServices?.playerManager else { return .commandFailed }

      playerManager.rewind()
      return .success
    }

    center.previousTrackCommand.addTarget { (_) -> MPRemoteCommandHandlerStatus in
      guard let playerManager = AppServices.shared.coreServices?.playerManager else { return .commandFailed }

      playerManager.rewind()
      return .success
    }

    center.seekBackwardCommand.addTarget { (commandEvent) -> MPRemoteCommandHandlerStatus in
      guard
        let cmd = commandEvent as? MPSeekCommandEvent,
        cmd.type == .endSeeking
      else {
        return .success
      }

      guard let playerManager = AppServices.shared.coreServices?.playerManager else { return .success }

      // End seeking
      playerManager.rewind()
      return .success
    }
  }

  // MARK: - Third-party SDKs

  func setupRevenueCat() {
    let revenueCatApiKey: String = Bundle.main.configurationValue(
      for: .revenueCat
    )
    Purchases.logLevel = .error
    Purchases.configure(withAPIKey: revenueCatApiKey)
  }

  /// Setup observer for user preference, and setup Sentry based on initial value
  func setupSentry() {
    let userDefaults = UserDefaults.standard
    crashReportsAccessObserver = userDefaults.observe(
      \.userSettingsCrashReportsDisabled
    ) { [weak self] object, _ in
      self?.handleSentryPreference(
        isDisabled: object.userSettingsCrashReportsDisabled
      )
    }

    handleSentryPreference(
      isDisabled: userDefaults.bool(
        forKey: Constants.UserDefaults.crashReportsDisabled
      )
    )
  }

  /// Setup or stop Sentry based on flag
  /// - Parameter isDisabled: Determines user preference for crash reports
  private func handleSentryPreference(isDisabled: Bool) {
    guard !isDisabled else {
      SentrySDK.close()
      return
    }

    let sentryDSN: String = Bundle.main.configurationValue(for: .sentryDSN)
    let apiDomain: String = Bundle.main.configurationValue(for: .apiDomain)
    // Create a Sentry client
    SentrySDK.start { options in
      options.dsn = "https://\(sentryDSN)"
      options.debug = false
      options.enableCoreDataTracing = false
      options.enableFileIOTracing = false
      options.enableAppHangTracking = false
      options.tracesSampleRate = 0.5
      // Only turn OUR backend's 5xx into Sentry error events. The default
      // failedRequestTargets ([".*"]) captures every failed request — users'
      // self-hosted Jellyfin/AudiobookShelf servers, Hardcover, RevenueCat,
      // archive.org, S3 downloads — flooding one issue with noise we can't
      // act on. Scope it to the configured backend host so this stays a real
      // "our API is failing" signal (root-cause still comes from server logs).
      options.failedRequestTargets = [apiDomain]

      // Strip query strings from third-party request telemetry.
      //
      // Sentry's URLSession instrumentation records the *sanitized* URL (query removed) but then adds
      // the raw query back under `http.query`, on both network breadcrumbs and `http.client` spans.
      // Only the userinfo portion is redacted for us. That leaks real secrets from hosts we don't
      // control: AudiobookShelf's OIDC exchange has to carry `code` and `code_verifier` in the query
      // (its endpoint is GET-only). Both would be uploaded verbatim alongside the user's self-hosted
      // hostname on the next captured event.
      //
      // Our own backend authenticates with a bearer header and puts nothing sensitive in a query, so
      // its query strings are kept — that's where this data actually helps debugging.
      options.beforeBreadcrumb = { breadcrumb in
        guard
          var data = breadcrumb.data,
          data["http.query"] != nil,
          Self.isThirdPartyURL(data["url"] as? String, apiDomain: apiDomain)
        else {
          return breadcrumb
        }
        data["http.query"] = nil
        breadcrumb.data = data
        return breadcrumb
      }
      options.beforeSendSpan = { span in
        if Self.isThirdPartyURL(span.data["url"] as? String, apiDomain: apiDomain) {
          span.removeData(key: "http.query")
        }
        return span
      }
    }
  }

  /// True when `urlString` is not our configured backend. Unknown or unparseable hosts count as
  /// third-party, so the redaction fails closed.
  private static func isThirdPartyURL(_ urlString: String?, apiDomain: String) -> Bool {
    guard let urlString, let host = URL(string: urlString)?.host else { return true }
    return host.caseInsensitiveCompare(apiDomain) != .orderedSame
  }
}

// MARK: - Background tasks

extension AppDelegate {

  func setupBackgroundRefreshTasks() {
    NotificationCenter.default.addObserver(
      forName: UIApplication.didEnterBackgroundNotification,
      object: nil,
      queue: nil
    ) { _ in
      Task { @MainActor in
        if AppServices.shared.coreServices?.playerManager.isPlaying != true {
          self.scheduleAppRefresh()
        }
      }
    }

    BGTaskScheduler.shared.register(
      forTaskWithIdentifier: refreshTaskIdentifier,
      using: nil
    ) { task in
      guard let refreshTask = task as? BGAppRefreshTask else { return }

      self.handleAppRefresh(task: refreshTask)
    }

    // At launch, so a task iOS runs for an earlier submit finds its handler
    UploadContinuationController.register { AppServices.shared.uploadContinuation }

    BGTaskScheduler.shared.register(
      forTaskWithIdentifier: databaseBackupTaskIdentifier,
      using: nil
    ) { task in
      guard let backupTask = task as? BGAppRefreshTask else { return }

      self.handleDatabaseBackup(task: backupTask)
    }

    // Schedule the first database backup
    scheduleDatabaseBackup()
  }

  func scheduleAppRefresh() {
    let request = BGAppRefreshTaskRequest(identifier: refreshTaskIdentifier)
    request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)

    Self.submitBackgroundTask(request)
  }

  /// `submit(_:)` is deprecated from iOS 27 in favor of `submitTaskRequest`.
  static func submitBackgroundTask(
    _ request: BGTaskRequest,
    completion: @escaping @Sendable ((any Error)?) -> Void = { _ in }
  ) {
    if #available(iOS 27, *) {
      // Its header: not from the main thread
      DispatchQueue.global(qos: .utility).async {
        BGTaskScheduler.shared.submitTaskRequest(request, completionHandler: completion)
      }
    } else {
      do {
        try BGTaskScheduler.shared.submit(request)
        completion(nil)
      } catch {
        completion(error)
      }
    }
  }

  func handleAppRefresh(task: BGAppRefreshTask) {
    // On a cold launch into this task the services can still be loading, and returning
    // without them would leave the task never completed
    Task { @MainActor in
      guard let syncQueueService = try? await AppServices.shared.awaitCoreServices().syncQueueService else {
        self.scheduleAppRefresh()
        task.setTaskCompleted(success: false)
        return
      }

      self.runAppRefresh(task, syncQueueService: syncQueueService)
    }
  }

  private func runAppRefresh(_ task: BGAppRefreshTask, syncQueueService: SyncQueueService) {
    // A gated sync lane (sync off) never drains, so waiting on it would only hold the
    // window open until expiration
    guard syncQueueService.serverLanesEnabled else {
      task.setTaskCompleted(success: true)
      return
    }

    // Sync lane only: metadata pushes are what the refresh window is for. Provider pushes
    // retry forever against an unreachable home server, and S3 uploads already run on a
    // background URLSession — neither should keep the process awake until expiration.
    let refreshOperation = RefreshTaskOperation(
      queueDrained: syncQueueService.observeQueueCounts().laneDrained(TaskQueueKey.sync)
    )

    refreshOperation.completionBlock = { [weak self] in
      let success = !refreshOperation.isCancelled

      if !success {
        self?.scheduleAppRefresh()
      }

      task.setTaskCompleted(success: success)
    }

    task.expirationHandler = {
      refreshOperation.cancel()
      refreshOperation.finish()
    }

    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 1

    queue.addOperation(refreshOperation)
  }

  // MARK: - Database Backup

  func scheduleDatabaseBackup() {
    let request = BGAppRefreshTaskRequest(identifier: databaseBackupTaskIdentifier)

    // Schedule for midnight
    let calendar = Calendar.current
    let now = Date()
    var components = calendar.dateComponents([.year, .month, .day], from: now)

    // Set time to midnight
    components.hour = 0
    components.minute = 0
    components.second = 0

    // Get next midnight if it's already past midnight today
    if let midnight = calendar.date(from: components) {
      let nextMidnight =
        midnight > now
        ? midnight
        : calendar.date(byAdding: .day, value: 1, to: midnight)
          ?? Date(timeIntervalSinceNow: 24 * 60 * 60)
      request.earliestBeginDate = nextMidnight
    } else {
      // Fallback: schedule for 24 hours from now
      request.earliestBeginDate = Date(timeIntervalSinceNow: 24 * 60 * 60)
    }

    let scheduledFor = request.earliestBeginDate?.description ?? "unknown"
    Self.submitBackgroundTask(request) { error in
      if let error {
        Self.logger.error("Failed to schedule database backup: \(error.localizedDescription)")
      } else {
        Self.logger.info("Database backup scheduled for: \(scheduledFor)")
      }
    }
  }

  func handleDatabaseBackup(task: BGAppRefreshTask) {
    let backupOperation = BackupDatabaseOperation()

    backupOperation.completionBlock = { [weak self] in
      // Always reschedule for next day
      self?.scheduleDatabaseBackup()

      // Always mark as completed to prevent iOS throttling
      task.setTaskCompleted(success: true)
    }

    task.expirationHandler = {
      backupOperation.cancel()
      backupOperation.finish()
    }

    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 1

    queue.addOperation(backupOperation)
  }
}