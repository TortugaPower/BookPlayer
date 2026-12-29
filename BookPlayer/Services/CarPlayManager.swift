//
//  CarPlayManager.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 8/12/19.
//  Copyright © 2019 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import CarPlay
import Combine

@MainActor
class CarPlayManager: NSObject {
  var interfaceController: CPInterfaceController?
  var listSyncRefreshService: ListSyncRefreshService?
  weak var recentTemplate: CPListTemplate?
  weak var libraryTemplate: CPListTemplate?
  /// The screen opened from the player: its chapters, bookmarks or controls
  private weak var playerDetailTemplate: CPTemplate?
  /// Closes the chapters or bookmarks when the book changes
  private var playerListBookSubscription: AnyCancellable?

  /// Reference to ongoing library fetch task
  var contentsFetchTask: Task<(), Error>?

  private var disposeBag = Set<AnyCancellable>()
  /// Reference for updating boost volume title
  let boostVolumeItem = CPListItem(text: "", detailText: nil)
  /// One-shot flag: when CarPlay connects with no loaded book yet, surface the
  /// player on the next `.bookReady` (e.g. a resume-on-connect shortcut). Honors
  /// the `carPlayShowPlayerOnConnect` setting without auto-loading a book ourselves.
  private var shouldShowPlayerOnConnect = false

  override init() {
    super.init()

    self.bindObservers()
  }

  // MARK: - Lifecycle

  @MainActor
  func connect(_ interfaceController: CPInterfaceController) {
    self.interfaceController = interfaceController
    self.interfaceController?.delegate = self
    // The arbiter exists from launch, so this can't race CoreServices on a cold start into
    // the car — the subscription this replaced lived in init and silently never bound there.
    AppServices.shared.promptSurfaceArbiter.carPlayPresenter = self
    /// Reset connect-scoped state so a re-connect without a paired disconnect doesn't act on a stale flag
    self.shouldShowPlayerOnConnect = false
    self.setupNowPlayingTemplate()
    /// The root is set once per connection. Opened from CarPlay's Now Playing icon, the app gets the player pushed by
    /// CarPlay as soon as there's a root, and a second root would throw it away: pushing the player again while the
    /// first one is still on its way out crashed the app (BOOKPLAYER-YHZ)
    self.setRootTemplate { [weak self] _, _ in
      self?.initializeDataIfNeeded()
    }
  }

  /// On connect, jump to Now Playing if a book is already loaded; otherwise arm a one-shot
  /// so the next `.bookReady` (e.g. a resume-on-connect shortcut) surfaces it.
  @MainActor
  private func showPlayerOnConnectIfNeeded() {
    /// The car can disconnect while the library is being set up, as it does when the engine starts
    guard interfaceController != nil else { return }

    guard UserDefaults.standard.bool(forKey: Constants.UserDefaults.carPlayShowPlayerOnConnect) else {
      leaveEmptyPlayer()
      return
    }

    if let playerManager = AppServices.shared.coreServices?.playerManager,
       playerManager.currentItem != nil {
      /// Take over the system Now Playing slot (brief muted play) so the pushed screen shows our book
      /// instead of a blank placeholder.
      playerManager.claimNowPlayingThenPause()
      pushNowPlayingTemplate()
    } else {
      /// Nothing loaded yet; arm so the next `.bookReady` presents the player, and on a cold (killed)
      /// launch — where no main-app window restored the last book — load it so that `.bookReady` fires.
      shouldShowPlayerOnConnect = true
      loadLastPlayedBookIfAvailable()
    }
  }

  /// On iOS 26, CarPlay's Now Playing icon can open the app after the system ended it, on a player with no book in it.
  /// The library is more use there (iOS 27 goes to it by itself)
  @MainActor
  private func leaveEmptyPlayer() {
    guard
      AppServices.shared.coreServices?.playerManager.currentItem == nil,
      interfaceController?.topTemplate == CPNowPlayingTemplate.shared
    else { return }

    interfaceController?.popToRootTemplate(animated: false) { _, _ in }
  }

  /// On a cold (killed) CarPlay launch there's no main-app window to run the last-book restore, so
  /// `currentItem` is nil. Load the last played book (paused) so `.bookReady` fires and the armed
  /// `shouldShowPlayerOnConnect` flag presents the player. Stays on the tabs if there's no last book.
  @MainActor
  private func loadLastPlayedBookIfAvailable() {
    Task { @MainActor in
      guard
        let coreServices = AppServices.shared.coreServices,
        coreServices.playerManager.currentItem == nil,
        let lastItem = coreServices.libraryService.getLibraryLastItem()
      else { return }

      do {
        try await coreServices.playerLoaderService.loadPlayer(
          lastItem.relativePath,
          intent: .idle,
          recordAsLastBook: false
        )
      } catch {
        /// The preload failed, so `.bookReady` won't fire — disarm so we don't stay armed waiting to
        /// present. Stay silent (no alert): this is an automatic preload, and the user gets the proper
        /// error if/when they tap the book themselves (same as the main app's cold-launch restore).
        shouldShowPlayerOnConnect = false
      }
    }
  }

  func disconnect() {
    AppServices.shared.promptSurfaceArbiter.carPlayPresenter = nil
    self.interfaceController = nil
    self.recentTemplate = nil
    self.libraryTemplate = nil
    self.shouldShowPlayerOnConnect = false
  }

  /// Shows the player, unless it's already on screen. CarPlay refuses it while the last one is still on its way out
  /// (a book picked right after going back), and without a completion it throws
  @MainActor
  private func pushNowPlayingTemplate() {
    guard interfaceController?.topTemplate != CPNowPlayingTemplate.shared else { return }
    interfaceController?.pushTemplate(CPNowPlayingTemplate.shared, animated: true) { _, _ in }
  }

  /// Sets up the library when the phone's screens haven't, then shows the player if Settings ask for it
  @MainActor
  func initializeDataIfNeeded() {
    guard WindowHelper.activeWindow == nil else {
      showPlayerOnConnectIfNeeded()
      return
    }

    let dataInitializerCoordinator = DataInitializerCoordinator(alertPresenter: self)

    dataInitializerCoordinator.onFinish = { [weak self] in
      /// The tabs came up before the library could be read
      self?.reloadSelectedTab()
      self?.showPlayerOnConnectIfNeeded()
      if let coreServices = AppServices.shared.coreServices {
        let listRefreshService = ListSyncRefreshService(
          playerManager: coreServices.playerManager,
          syncService: coreServices.syncService,
          playerLoaderService: coreServices.playerLoaderService,
          preferencesService: coreServices.preferencesService,
          chapterRefreshService: coreServices.mediaServerChapterService
        )
        self?.listSyncRefreshService = listRefreshService

        Task {
          await self?.syncList()
        }
      }
    }

    dataInitializerCoordinator.start()
  }

  func syncList() async {
    guard
      let syncService = AppServices.shared.coreServices?.syncService,
      await syncService.canSyncListContents(
        at: nil,
        ignoreLastTimestamp: false
      ),
      let listSyncRefreshService
    else {
      return
    }

    /// Create new task to sync the library and the last played
    await MainActor.run {
      contentsFetchTask?.cancel()
      contentsFetchTask = Task {
        do {
          try await listSyncRefreshService.syncList(at: nil)
          await MainActor.run {
            reloadRecentItems()
          }
        } catch {
          self.showAlert(
            "error_title".localized,
            message: error.localizedDescription,
            completion: nil
          )
        }
      }
    }
  }

  func bindObservers() {
    NotificationCenter.default.publisher(for: .bookReady, object: nil)
      .sink(receiveValue: { [weak self] notification in
        guard
          let self = self,
          let loaded = notification.userInfo?["loaded"] as? Bool,
          loaded == true
        else {
          return
        }

        self.reloadRecentItems()

        self.setupNowPlayingTemplate()

        if self.shouldShowPlayerOnConnect {
          self.shouldShowPlayerOnConnect = false
          AppServices.shared.coreServices?.playerManager.claimNowPlayingThenPause()
          self.pushNowPlayingTemplate()
        }
      })
      .store(in: &disposeBag)

    NotificationCenter.default.publisher(for: .chapterChange, object: nil)
      .delay(for: .seconds(0.1), scheduler: RunLoop.main, options: .none)
      .sink(receiveValue: { [weak self] _ in
        self?.setupNowPlayingTemplate()
      })
      .store(in: &disposeBag)

    self.boostVolumeItem.handler = { [weak self] (_, completion) in
      let flag = UserDefaults.standard.bool(forKey: Constants.UserDefaults.boostVolumeEnabled)

      NotificationCenter.default.post(
        name: .messageReceived,
        object: self,
        userInfo: [
          "command": Command.boostVolume.rawValue,
          "isOn": "\(!flag)",
        ]
      )

      let boostTitle =
        !flag
        ? "\("settings_boostvolume_title".localized): \("active_title".localized)"
        : "\("settings_boostvolume_title".localized): \("sleep_off_title".localized)"

      self?.boostVolumeItem.setText(boostTitle)
      completion()
    }
  }

  func loadLibraryItems(at relativePath: String?) -> [SimpleLibraryItem] {
    guard
      let libraryService = AppServices.shared.coreServices?.libraryService
    else { return [] }

    return libraryService.fetchContents(at: relativePath, limit: nil, offset: nil) ?? []
  }

  // swiftlint:disable:next function_body_length
  func setupNowPlayingTemplate() {
    guard
      let coreServices = AppServices.shared.coreServices
    else { return }

    let libraryService = coreServices.libraryService
    let playerManager = coreServices.playerManager

    let prevButton = self.getPreviousChapterButton()

    let nextButton = self.getNextChapterButton()

    let controlsButton = CPNowPlayingImageButton(
      image: UIImage(named: "carplay.dial.max")!
    ) { [weak self] _ in
      self?.showPlaybackControlsTemplate()
    }

    let listButton = CPNowPlayingImageButton(
      image: UIImage(named: "carplay.list.bullet")!
    ) { [weak self] _ in
      let prefersBookmarks = UserDefaults.standard.bool(forKey: Constants.UserDefaults.playerListPrefersBookmarks)
      self?.openPlayerList(prefersBookmarks ? .bookmarks : .chapters)
    }

    let bookmarksButton = CPNowPlayingImageButton(
      image: UIImage(named: "toolbarIconBookmark")!
    ) { [weak self, libraryService, playerManager] _ in
      guard
        let self = self,
        let currentItem = playerManager.currentItem
      else { return }

      let alertTitle: String
      let currentTime = floor(currentItem.currentTime)

      if let bookmark = libraryService.createBookmark(
        at: currentTime,
        relativePath: currentItem.relativePath,
        uuid: currentItem.uuid,
        type: .user
      ) {
        coreServices.syncService.scheduleSetBookmark(
          relativePath: currentItem.relativePath,
          time: currentTime,
          note: nil,
          uuid: currentItem.uuid
        )
        let formattedTime = TimeParser.formatTime(bookmark.time)
        alertTitle = String.localizedStringWithFormat("bookmark_created_title".localized, formattedTime)
      } else {
        alertTitle = "file_missing_title".localized
      }

      let okAction = CPAlertAction(title: "ok_button".localized, style: .default) { _ in
        self.interfaceController?.dismissTemplate(animated: true, completion: nil)
      }
      let alertTemplate = CPAlertTemplate(titleVariants: [alertTitle], actions: [okAction])

      self.interfaceController?.presentTemplate(alertTemplate, animated: true, completion: nil)
    }

    CPNowPlayingTemplate.shared.updateNowPlayingButtons([
      prevButton, controlsButton, bookmarksButton, listButton, nextButton,
    ])
  }

  /// Setup root Tab bar template with the Recent and Library tabs
  func setRootTemplate(completion: @escaping (Bool, Error?) -> Void) {
    let recentTemplate = CPListTemplate(title: "recent_title".localized, sections: [])
    self.recentTemplate = recentTemplate
    recentTemplate.tabTitle = "recent_title".localized
    recentTemplate.tabImage = UIImage(systemName: "clock")
    let libraryTemplate = CPListTemplate(title: "library_title".localized, sections: [])
    self.libraryTemplate = libraryTemplate
    libraryTemplate.tabTitle = "library_title".localized
    libraryTemplate.tabImage = UIImage(systemName: "books.vertical")
    let tabTemplate = CPTabBarTemplate(templates: [recentTemplate, libraryTemplate])
    tabTemplate.delegate = self
    self.interfaceController?.setRootTemplate(tabTemplate, animated: false, completion: completion)
  }

  private func reloadSelectedTab() {
    guard
      let tabTemplate = interfaceController?.rootTemplate as? CPTabBarTemplate,
      let selectedTemplate = tabTemplate.selectedTemplate
    else { return }

    tabBarTemplate(tabTemplate, didSelect: selectedTemplate)
  }

  /// Reload content for the root library template
  func reloadLibraryList() {
    let items = getLibraryContents()
    let section = CPListSection(items: items)
    self.libraryTemplate?.updateSections([section])
  }

  /// Push new list template with the selected folder contents
  func pushLibraryList(at relativePath: String?, templateTitle: String) {
    let items = getLibraryContents(at: relativePath)
    let section = CPListSection(items: items)
    let listTemplate = CPListTemplate(title: templateTitle, sections: [section])
    self.interfaceController?.pushTemplate(listTemplate, animated: true, completion: nil)
  }

  /// Returns the library contents at a specified level
  func getLibraryContents(at relativePath: String? = nil) -> [CPListItem] {
    guard
      let libraryService = AppServices.shared.coreServices?.libraryService
    else { return [] }

    let items = libraryService.fetchContents(at: relativePath, limit: nil, offset: nil) ?? []

    return transformItems(items)
  }

  /// Transforms the interface `SimpleLibraryItem` into CarPlay items
  func transformItems(_ items: [SimpleLibraryItem]) -> [CPListItem] {
    return items.map { simpleItem -> CPListItem in
      let item = CPListItem(
        text: simpleItem.title,
        detailText: simpleItem.details,
        image: UIImage(contentsOfFile: ArtworkService.getCachedImageURL(for: simpleItem.relativePath).path)
      )
      item.playbackProgress = CGFloat(simpleItem.percentCompleted / 100)
      item.handler = { [weak self, simpleItem] (_, completion) in
        switch simpleItem.type {
        case .book, .bound:
          self?.playItem(with: simpleItem.relativePath)
        case .folder:
          self?.pushLibraryList(at: simpleItem.relativePath, templateTitle: simpleItem.title)
        }
        completion()
      }

      return item
    }
  }

  /// Reloads the recent items tab
  func reloadRecentItems() {
    guard
      let libraryService = AppServices.shared.coreServices?.libraryService
    else { return }

    let items = libraryService.getLastPlayedItems(limit: 20) ?? []

    let cpitems = transformItems(items)

    cpitems.first?.isPlaying = true

    let section = CPListSection(items: cpitems)
    self.recentTemplate?.updateSections([section])
  }

  /// Handle playing the selected item
  func playItem(with relativePath: String) {
    Task { @MainActor in
      let alertPresenter: AlertPresenter = self
      do {
        let coreServices = try await AppServices.shared.awaitCoreServices()
        try await AppServices.shared.loadAndKeepAlive(
          relativePath: relativePath,
          playerLoaderService: coreServices.playerLoaderService
        )
        self.pushNowPlayingTemplate()
      } catch BPPlayerError.fileMissing {
        alertPresenter.showAlert(
          "file_missing_title".localized,
          message:
            "\("file_missing_description".localized)\n\(relativePath)",
          completion: nil
        )
      } catch {
        alertPresenter.showAlert(
          "error_title".localized,
          message: error.localizedDescription,
          completion: nil
        )
      }
    }
  }

  func formatSpeed(_ speed: Float) -> String {
    return (speed.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(speed))" : "\(speed)") + "×"
  }
}

// MARK: - Skip Chapter buttons

extension CarPlayManager {
  func hasChapter(before chapter: PlayableChapter?) -> Bool {
    guard
      let playerManager = AppServices.shared.coreServices?.playerManager,
      let chapter = chapter
    else { return false }

    return playerManager.currentItem?.hasChapter(before: chapter) ?? false
  }

  func hasChapter(after chapter: PlayableChapter?) -> Bool {
    guard
      let playerManager = AppServices.shared.coreServices?.playerManager,
      let chapter = chapter
    else { return false }

    return playerManager.currentItem?.hasChapter(after: chapter) ?? false
  }

  func getPreviousChapterButton() -> CPNowPlayingImageButton {
    let prevChapterImageName =
      self.hasChapter(before: AppServices.shared.coreServices?.playerManager.currentItem?.currentChapter)
      ? "carplay.chevron.left"
      : "carplay.chevron.left.2"

    return CPNowPlayingImageButton(
      image: UIImage(named: prevChapterImageName)!
    ) { _ in
      guard let playerManager = AppServices.shared.coreServices?.playerManager else { return }

      if let currentChapter = playerManager.currentItem?.currentChapter,
        let previousChapter = playerManager.currentItem?.previousChapter(before: currentChapter)
      {
        playerManager.jumpToChapter(previousChapter)
      } else {
        playerManager.playPreviousItem()
      }
    }
  }

  func getNextChapterButton() -> CPNowPlayingImageButton {
    let nextChapterImageName =
      self.hasChapter(after: AppServices.shared.coreServices?.playerManager.currentItem?.currentChapter)
      ? "carplay.chevron.right"
      : "carplay.chevron.right.2"

    return CPNowPlayingImageButton(
      image: UIImage(named: nextChapterImageName)!
    ) { _ in
      guard let playerManager = AppServices.shared.coreServices?.playerManager else { return }

      if let currentChapter = playerManager.currentItem?.currentChapter,
        let nextChapter = playerManager.currentItem?.nextChapter(after: currentChapter)
      {
        playerManager.jumpToChapter(nextChapter)
      } else {
        playerManager.playNextItem(autoPlayed: false, shouldAutoplay: true)
      }
    }
  }
}

// MARK: - Chapter and Bookmark Lists

extension CarPlayManager {
  /// The lists of the current book, which the player opens with one button
  enum PlayerList {
    case chapters, bookmarks

    var title: String {
      switch self {
      case .chapters: "chapters_title".localized
      case .bookmarks: "bookmarks_title".localized
      }
    }

    var other: PlayerList {
      switch self {
      case .chapters: .bookmarks
      case .bookmarks: .chapters
      }
    }
  }

  /// Settings choose which list the player's button opens, and the button in its navigation bar swaps it for the other.
  /// Both share one screen, titled with the book since CarPlay can't change a title: swapping two screens would show
  /// the player in between, and stacking them could go over the five an audio app is allowed
  func openPlayerList(_ list: PlayerList) {
    guard
      let playerManager = AppServices.shared.coreServices?.playerManager,
      let currentItem = playerManager.currentItem
    else { return }

    let listTemplate = CPListTemplate(title: currentItem.title, sections: [])
    show(list, in: listTemplate)

    /// The next book can start with the list still open, and neither its title nor its chapters would be the book's.
    /// A new book is current before its file is found, which can take a while or fail, so this doesn't wait for that
    playerListBookSubscription = playerManager.currentItemPublisher()
      .compactMap { $0?.relativePath }
      .first { $0 != currentItem.relativePath }
      .sink { [weak self, weak listTemplate] _ in
        guard let self, let listTemplate, interfaceController?.topTemplate === listTemplate else { return }

        interfaceController?.popTemplate(animated: true) { _, _ in }
      }
    pushFromPlayer(listTemplate)
  }

  private func pushFromPlayer(_ template: CPTemplate) {
    playerDetailTemplate = template
    updateMiniPlayer(for: template)
    /// Without a completion, CarPlay throws when it can't do what it's asked
    interfaceController?.pushTemplate(template, animated: true) { _, _ in }
  }

  private func show(_ list: PlayerList, in listTemplate: CPListTemplate) {
    guard
      let coreServices = AppServices.shared.coreServices,
      let currentItem = coreServices.playerManager.currentItem
    else { return }

    switch list {
    case .chapters:
      showChapters(of: currentItem, in: listTemplate)
    case .bookmarks:
      let model = BookmarksViewModel(
        playerManager: coreServices.playerManager,
        libraryService: coreServices.libraryService,
        syncService: coreServices.syncService
      )
      showBookmarks(of: model, in: listTemplate)
    }

    listTemplate.trailingNavigationBarButtons = [
      CPBarButton(title: list.other.title) { [weak self, weak listTemplate] _ in
        guard let listTemplate else { return }

        self?.show(list.other, in: listTemplate)
      }
    ]
  }

  /// CarPlay's mini player shares the navigation bar with the title and the buttons, and on a small screen leaves no
  /// room for them. The screens opened from the player are one tap from it, so they go without; the library keeps it
  private func updateMiniPlayer(for template: CPTemplate) {
    guard #available(iOS 27.0, *) else { return }

    CPNowPlayingTemplate.shared.allowsMiniPlayer = template !== playerDetailTemplate
  }

  func showChapters(of currentItem: PlayableItem, in listTemplate: CPListTemplate) {
    let chapterItems = currentItem.chapters.enumerated().map({ (index, chapter) -> CPListItem in
      let chapterTitle =
        chapter.title == ""
        ? String.localizedStringWithFormat("chapter_number_title".localized, index + 1)
        : chapter.title

      let chapterDetail = String.localizedStringWithFormat(
        "chapters_item_description".localized,
        TimeParser.formatTime(chapter.start),
        TimeParser.formatTime(chapter.duration)
      )

      let item = CPListItem(text: chapterTitle, detailText: chapterDetail)

      if currentItem.currentChapter.index == chapter.index {
        item.isPlaying = true
      }

      item.handler = { [weak self] (_, completion) in
        NotificationCenter.default.post(
          name: .messageReceived,
          object: self,
          userInfo: [
            "command": Command.chapter.rawValue,
            "start": "\(chapter.start)",
          ]
        )
        completion()
        self?.interfaceController?.popTemplate(animated: true, completion: nil)
      }
      return item
    })

    /// Ends the bookmarks' subscription, which would put them back
    listTemplate.userInfo = nil
    listTemplate.updateSections([
      CPListSection(items: chapterItems, header: PlayerList.chapters.title, sectionIndexTitle: nil)
    ])
  }

  /// The same bookmarks as on the phone, kept up to date while they're on screen
  func showBookmarks(of model: BookmarksViewModel, in listTemplate: CPListTemplate) {
    /// The template keeps the subscription, and the subscription the model: both go away with the list
    listTemplate.userInfo = model.$userBookmarks
      .combineLatest(model.$automaticBookmarks)
      .sink { [weak self, weak listTemplate] userBookmarks, automaticBookmarks in
        guard let self else { return }

        /// CarPlay can't collapse a section like the phone does with the automatic ones, so the listener's own go first
        listTemplate?.updateSections([
          CPListSection(
            items: userBookmarks.map { self.makeBookmarkItem(for: $0, model: model) },
            header: "bookmark_type_user_title".localized,
            sectionIndexTitle: nil
          ),
          CPListSection(
            items: automaticBookmarks.map { self.makeBookmarkItem(for: $0, model: model) },
            header: "bookmark_type_automatic_title".localized,
            sectionIndexTitle: nil
          ),
        ])
      }
  }

  private func makeBookmarkItem(for bookmark: SimpleBookmark, model: BookmarksViewModel) -> CPListItem {
    let time = TimeParser.formatTime(bookmark.time)
    let chapter = model.chapterDescription(for: bookmark)
    let item: CPListItem

    if let note = bookmark.note, !note.isEmpty {
      item = CPListItem(text: note, detailText: [time, chapter].compactMap { $0 }.joined(separator: " · "))
    } else {
      /// The ones made in the car have no note, and a row needs a title
      item = CPListItem(text: chapter ?? time, detailText: chapter == nil ? nil : time)
    }

    if let imageName = bookmark.getImageNameForType() {
      item.setAccessoryImage(UIImage(systemName: imageName))
    }

    item.handler = { [weak self] _, completion in
      model.handleBookmarkSelected(bookmark)
      completion()
      self?.interfaceController?.popTemplate(animated: true) { _, _ in }
    }

    return item
  }
}

// MARK: - Playback Controls

extension CarPlayManager {
  func showPlaybackControlsTemplate() {
    let boostTitle =
      UserDefaults.standard.bool(forKey: Constants.UserDefaults.boostVolumeEnabled)
      ? "\("settings_boostvolume_title".localized): \("active_title".localized)"
      : "\("settings_boostvolume_title".localized): \("sleep_off_title".localized)"

    boostVolumeItem.setText(boostTitle)

    let section1 = CPListSection(items: [boostVolumeItem])

    let currentSpeed = AppServices.shared.coreServices?.playerManager.currentSpeed ?? 1
    let formattedSpeed = formatSpeed(currentSpeed)

    let speedItems = self.getSpeedOptions()
      .map({ interval -> CPListItem in
        let item = CPListItem(text: formatSpeed(interval), detailText: nil)
        item.handler = { [weak self] (_, completion) in
          let roundedValue = round(interval * 100) / 100.0

          NotificationCenter.default.post(
            name: .messageReceived,
            object: self,
            userInfo: [
              "command": Command.speed.rawValue,
              "rate": "\(roundedValue)",
            ]
          )

          self?.interfaceController?.popTemplate(animated: true, completion: nil)
          completion()
        }
        return item
      })

    let section2 = CPListSection(
      items: speedItems,
      header: "\("player_speed_title".localized): \(formattedSpeed)",
      sectionIndexTitle: nil
    )

    pushFromPlayer(CPListTemplate(title: "settings_controls_title".localized, sections: [section1, section2]))
  }

  public func getSpeedOptions() -> [Float] {
    return [
      0.5, 0.6, 0.7, 0.8, 0.9,
      1.0, 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 1.8, 1.9,
      2.0, 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 2.9,
      3.0, 3.1, 3.2, 3.3, 3.4, 3.5, 3.6, 3.7, 3.8, 3.9,
      4.0,
    ]
  }
}

extension CarPlayManager: CPInterfaceControllerDelegate {
  func templateWillAppear(_ aTemplate: CPTemplate, animated: Bool) {
    updateMiniPlayer(for: aTemplate)
  }
}

extension CarPlayManager: AlertPresenter {
  func showLoader() {}
  func stopLoader() {}

  public func showAlert(_ title: String? = nil, message: String? = nil, completion: (() -> Void)? = nil) {
    let okAction = CPAlertAction(title: "ok_button".localized, style: .default) { _ in
      self.interfaceController?.dismissTemplate(animated: true, completion: nil)
      completion?()
    }

    var completeMessage = ""

    if let title = title {
      completeMessage += title
    }

    if let message = message {
      completeMessage += ": \(message)"
    }

    let alertTemplate = CPAlertTemplate(titleVariants: [completeMessage], actions: [okAction])

    self.interfaceController?.presentTemplate(alertTemplate, animated: true, completion: nil)
  }

  public func showAlert(_ content: BPAlertContent) {
    let actions = content.actionItems.map({ item in
      return CPAlertAction(
        title: item.title,
        style: .default,
        handler: { _ in
          self.interfaceController?.dismissTemplate(animated: true, completion: nil)
          item.handler()
        }
      )
    })

    var completeMessage = ""

    if let title = content.title {
      completeMessage += title
    }

    if let message = content.message {
      completeMessage += ": \(message)"
    }

    let alertTemplate = CPAlertTemplate(titleVariants: [completeMessage], actions: actions)

    self.interfaceController?.presentTemplate(alertTemplate, animated: true, completion: nil)
  }
}

extension CarPlayManager: CPTabBarTemplateDelegate {
  func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
    switch selectedTemplate {
    case selectedTemplate where selectedTemplate == self.recentTemplate:
      reloadRecentItems()
    case selectedTemplate where selectedTemplate == self.libraryTemplate:
      reloadLibraryList()
    default:
      break
    }
  }
}

extension CarPlayManager {
  /// Whether a modal template would actually reach the screen: connected, and nothing already
  /// presented. Reporting an optimistic `true` here would drop the prompt entirely, which is
  /// the failure the surface arbiter exists to prevent.
  var canPresentTemplate: Bool {
    guard let interfaceController else { return false }

    return interfaceController.presentedTemplate == nil
  }
}

extension CarPlayManager: PlaybackFailurePresenting {
  /// One line and an OK. The phone's copy prints the underlying error and offers the Media
  /// Servers shortcut; neither belongs on a dashboard, so the car points at the phone instead.
  func presentPlaybackFailure(_ failure: PlaybackFailure) -> Bool {
    guard canPresentTemplate else { return false }

    showAlert(
      BPAlertContent(
        title: failure.carPlayMessage,
        style: .alert,
        actionItems: [BPActionItem.okAction]
      )
    )

    return true
  }
}
