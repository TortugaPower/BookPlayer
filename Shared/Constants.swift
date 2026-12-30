//
//  Constants.swift
//  BookPlayer

import Foundation

public enum Constants {
  public enum UserDefaults {
    // Application information
    public static let completedFirstLaunch = "userSettingsCompletedFirstLaunch"
    public static let appIcon = "userSettingsAppIcon"
    public static let donationMade = "userSettingsDonationMade"
    public static let showPlayer = "userSettingsShowPlayer"
    /// Deprecated
    public static let syncTasksQueue = "userSyncTasksQueue"
    public static let lastSyncTimestamp = "lastSyncTimestamp"
    public static let hasScheduledLibraryContents = "hasScheduledLibraryContents"
    /// When the missing-items pass last completed (the weekly run)
    public static let missingItemsPassLastRun = "missingItemsPassLastRun"
    /// JSON-encoded `[String: PlayableChapter.StreamLookup]`: how to find each AudiobookShelf download in flight
    /// again, by its path
    public static let mediaServerDownloads = "mediaServerDownloads"
    /// The account became PRO: the next pass runs right away and starts the continued task
    public static let missingItemsPassPending = "missingItemsPassPending"
    /// The tier the last account update reported, to notice LITE → PRO
    public static let lastKnownProAccess = "lastKnownProAccess"
    /// Artwork cached by Kingfisher 7 (before 6.0.0) was moved to Kingfisher 8's file names
    public static let legacyArtworkRestored = "legacyArtworkRestored"

    /// Armed when a book finishes playing; consumed on the next review-prompt evaluation
    public static let pendingReviewPrompt = "userPendingReviewPrompt"
    /// Date of the last App Store review prompt request
    public static let lastReviewRequestDate = "userLastReviewRequestDate"
    /// App version of the last App Store review prompt request
    public static let lastReviewRequestVersion = "userLastReviewRequestVersion"

    // User preferences
    public static let themeBrightnessEnabled = "userSettingsBrightnessEnabled"
    public static let themeBrightnessThreshold = "userSettingsBrightnessThreshold"
    public static let themeDarkVariantEnabled = "userSettingsThemeDarkVariant"
    public static let systemThemeVariantEnabled = "userSettingsSystemThemeVariant"
    public static let chapterContextEnabled = "userSettingsChapterContext"
    public static let remainingTimeEnabled = "userSettingsRemainingTime"
    public static let bookRemainingTimeEnabled = "userSettingsBookRemainingTime"
    public static let smartRewindEnabled = "userSettingsSmartRewind"
    public static let smartRewindMaxInterval = "userSettingsSmartRewindMaxInterval"
    public static let boostVolumeEnabled = "userSettingsBoostVolume"
    public static let globalSpeedEnabled = "userSettingsGlobalSpeed"
    public static let seekProgressBarEnabled = "userSettingsSeekProgressBar"
    public static let autoplayEnabled = "userSettingsAutoplay"
    public static let autoplayRestartEnabled = "userSettingsAutoplayRestart"
    public static let allowCellularData = "userSettingsAllowCellularData"
    public static let iCloudBackupsEnabled = "userSettingsiCloudBackupsEnabled"
    public static let crashReportsDisabled = "userSettingsCrashReportsDisabled"
    public static let skanAttributionDisabled = "userSettingsSKANAttributionDisabled"
    public static let orientationLock = "userSettingsOrientationLock"
    public static let autolockDisabled = "userSettingsDisableAutolock"
    public static let autolockDisabledOnlyWhenPowered = "userSettingsAutolockOnlyWhenPowered"
    public static let playerListPrefersBookmarks = "userSettingsPlayerListPrefersBookmarks"
    public static let carPlayShowPlayerOnConnect = "userSettingsCarPlayShowPlayerOnConnect"
    public static let openPlayerOnAppLaunch = "userSettingsOpenPlayerOnAppLaunch"
    public static let storageFilesSortOrder = "userSettingsStorageFilesSortOrder"
    public static let customSleepTimerDuration = "userSettingsCustomSleepTimerDuration"
    public static let autoTimerEnabled = "userSettingsAutoTimerEnabled"
    /// Render video (the picture) for video files; off by default (audiobook-first)
    public static let videoEnabled = "userSettingsVideoEnabled"
    /// Continue video in Picture in Picture when leaving the app from the player screen
    public static let videoPictureInPictureEnabled = "userSettingsVideoPictureInPicture"
    public static let lastEnabledTimer = "userSettingsLastEnabledTimer"
    public static let repeatEnabledSuffix = "_repeatEnabled"
    public static let isAutomaticBookmarksSectionCollapsed = "userSettingsIsAutomaticBookmarksSectionCollapsed"

    public static let rewindInterval = "userSettingsRewindInterval"
    public static let forwardInterval = "userSettingsForwardInterval"

    public static let updateProgress = "userSettingsUpdateProgress"

    /// Key to store an array of identifiers that need their progress recalculated
    public static let staleProgressIdentifiers = "staleProgressIdentifiers"

    // One-time migrations
    public static let fileProtectionMigration = "userFileProtectionMigration"

    /// Shared widget currently playing relative path
    public static let sharedWidgetNowPlayingPath = "sharedWidgetNowPlayingPath"

    /// Key to store the last played items
    public static let sharedWidgetLastPlayedItems = "sharedWidgetLastPlayedItems"

    /// Key to store the playback records
    public static let sharedWidgetPlaybackRecords = "sharedWidgetPlaybackRecords"

    /// Key to store the current theme
    public static let sharedWidgetTheme = "sharedWidgetTheme"

    /// Jellyfin
    public static let jellyfinLibraryLayout = "jellyfinLibraryLayout"
    public static let jellyfinLibraryLayoutSortBy = "jellyfinLibraryLayoutSortBy"

    /// AudiobookShelf
    public static let audiobookshelfLibraryLayout = "audiobookshelfLibraryLayout"
    public static let audiobookshelfLibraryLayoutSortBy = "audiobookshelfLibraryLayoutSortBy"

    /// Hardcover
    public static let hardcoverAutoMatch = "hardcoverAutoMatch"
    public static let hardcoverAutoAddWantToRead = "hardcoverAutoAddWantToRead"
    public static let hardcoverReadingThreshold = "hardcoverReadingThreshold"
    /// The connected account's Hardcover user id and username, read from `me` after signing in
    public static let hardcoverUserId = "hardcoverUserId"
    public static let hardcoverUsername = "hardcoverUsername"

    /// Speed controls
    public static let quickSpeedFirstPreference = "quickSpeedFirstPreference"
    public static let quickSpeedSecondPreference = "quickSpeedSecondPreference"
    public static let quickSpeedThirdPreference = "quickSpeedThirdPreference"

    /// macOS text scaling
    public static let macOSTextScale = "userSettingsMacOSTextScale"

    /// Library tab sticky sort: library-root default
    public static let librarySortDefault = "library_sort:default"

    /// Library tab sticky sort: per-folder override key
    public static func librarySort(folderUuid: String) -> String {
      "library_sort:\(folderUuid)"
    }

    /// Prefix used to enumerate / clear all library sticky-sort keys
    public static let librarySortPrefix = "library_sort:"

    /// Library tab display style: progress indicator (false = wheel, true = percentage)
    public static let libraryDisplayProgressStyle = "library_display:progress_style"

    /// Library tab display style: title source (false = parsed title, true = original filename)
    public static let libraryDisplayTitleSource = "library_display:title_source"

    /// Prefix used to enumerate / sync library display preferences
    public static let libraryDisplayPrefix = "library_display:"

    /// Library tab layout: a `LibraryLayout` raw value (list, grid of cards, or covers)
    public static let libraryLayout = "library_layout:style"

    /// Prefix used to enumerate / sync the library layout preference
    public static let libraryLayoutPrefix = "library_layout:"

    /// Prefix of the sorts picked in a media server's lists, one key per list
    public static let mediaServerSortPrefix = "media_server_sort:"

    /// Prefix of the account's media servers, one key per address and username
    public static let mediaServerPrefix = "media_server:"

    /// Whether the servers signed in to before they were synced went up. Not a synced one: it outlives a sign-out
    public static let savedMediaServersSent = "savedMediaServersSent"

    /// JSON-encoded `[String: ISO-8601-Date]` of synced-pref keys awaiting server flush
    public static let userPreferencesDirty = "userPreferences.dirty"

    /// Beta-only audio-session recovery telemetry: epoch seconds of the last activation failure
    public static let audioSessionFailureTimestamp = "audioSession.failureTimestamp"
    /// Beta-only audio-session recovery telemetry: error code of the last activation failure
    public static let audioSessionFailureCode = "audioSession.failureCode"
  }

  public enum SkipInterval {
    /// Sentinel value indicating "skip to next/previous chapter" mode
    public static let chapterSkipValue: TimeInterval = -1.0
  }

  public enum SmartRewind {
    public static let threshold: TimeInterval = 60 * 60 // 60 minutes
    public static let minRewind: TimeInterval = 2
  }

  public enum Volume {
    public static let normal: Float = 1.0
    public static let boosted: Float = 2.0
  }

  public static let UserActivityPlayback = Bundle.main.bundleIdentifier! + ".activity.playback"
  public static let ApplicationGroupIdentifier = "group.\(Bundle.main.configurationString(for: .bundleIdentifier)).files"

  public enum Widgets: String {
    case sharedNowPlayingWidget = "com.bookplayer.shared.widget"
    case sharedIconWidget = "com.bookplayer.shared.icon.widget"
    case lastPlayedWidget = "com.bookplayer.widget.small.lastPlayed"
    case timeListenedWidget = "com.bookplayer.widget.small.timeListened"
  }
  
  public static let uuidPlaceholder: String = "LOCAL-UUID-PLACEHOLDER"
  public static let legacyUuidPlaceholder: String = "LEGACY_UUID_PLACEHOLDER"

  /// True when `uuid` is non-empty and not one of the known migration placeholders.
  public static func isRealUuid(_ uuid: String) -> Bool {
    !uuid.isEmpty && uuid != uuidPlaceholder && uuid != legacyUuidPlaceholder
  }
}
