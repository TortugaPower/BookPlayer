//
//  ActionParserService.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 4/5/20.
//  Copyright © 2020 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import Foundation
import Intents

@MainActor
class ActionParserService {
  public class func process(_ url: URL) {
    guard let action = CommandParser.parse(url) else { return }

    self.handleAction(action)
  }

  public class func process(_ activity: NSUserActivity) {
    /// The system can open the app with a media intent instead of handing it to the handler in the
    /// background: it plays the book the intent names, not just the last one
    if let intent = activity.interaction?.intent as? INPlayMediaIntent {
      Task { _ = await PlayMediaIntentHandler().handle(intent: intent) }
      return
    }

    guard let action = CommandParser.parse(activity) else { return }

    self.handleAction(action)
  }

  public class func handleAction(_ action: Action) {
    let appServices = AppServices.shared

    /// A download and an opened file don't wait for the library to be on screen. The rest act on the player, once
    /// the library has loaded its last book
    guard appServices.coreServices != nil || action.command == .download || action.command == .fileImport else {
      appServices.pendingURLActions.append(action)
      return
    }

    switch action.command {
    case .play:
      self.handlePlayAction(action)
    case .pause:
      self.handlePauseAction(action)
    case .playbackToggle:
      self.handlePlaybackToggleAction(action)
    case .download:
      self.handleDownloadAction(action)
    case .sleep:
      self.handleSleepAction(action)
    case .refresh:
      appServices.coreServices?.watchService.sendApplicationContext()
      self.removeAction(action)
    case .skipRewind:
      self.handleRewindAction(action)
    case .skipForward:
      self.handleForwardAction(action)
    case .widget:
      self.handleWidgetAction(action)
    case .fileImport:
      self.handleFileImportAction(action)
    case .boostVolume:
      self.handleBoostVolumeAction(action)
    case .speed:
      self.handleSpeedRateAction(action)
    case .chapter:
      self.handleChapterAction(action)
    }
  }

  private class func handleRewindAction(_ action: Action) {
    guard
      let playerManager = AppServices.shared.coreServices?.playerManager
    else {
      return
    }

    if let valueString = action.getQueryValue(for: "interval"),
      let interval = Double(valueString)
    {
      playerManager.skip(by: -interval)
    } else {
      playerManager.rewind()
    }
  }

  private class func handleForwardAction(_ action: Action) {
    guard
      let playerManager = AppServices.shared.coreServices?.playerManager
    else {
      return
    }

    if let valueString = action.getQueryValue(for: "interval"),
      let interval = Double(valueString)
    {
      playerManager.skip(by: interval)
    } else {
      playerManager.forward()
    }
  }

  private class func handleChapterAction(_ action: Action) {
    guard
      let valueString = action.getQueryValue(for: "start"),
      let chapterStart = Double(valueString),
      let playerManager = AppServices.shared.coreServices?.playerManager
    else {
      return
    }

    playerManager.jumpTo(chapterStart + 0.05, recordBookmark: false)
  }

  private class func handleSpeedRateAction(_ action: Action) {
    guard
      let valueString = action.getQueryValue(for: "rate"),
      let speedRate = Float(valueString)
    else {
      return
    }

    let roundedValue = round(speedRate * 100) / 100.0

    guard
      let playerManager = AppServices.shared.coreServices?.playerManager
    else {
      return
    }

    playerManager.setSpeed(roundedValue)
  }

  private class func handleBoostVolumeAction(_ action: Action) {
    guard let valueString = action.getQueryValue(for: "isOn") else { return }

    let isOn = valueString == "true"

    guard
      let playerManager = AppServices.shared.coreServices?.playerManager
    else {
      return
    }

    UserDefaults.standard.set(
      isOn,
      forKey: Constants.UserDefaults.boostVolumeEnabled
    )
    playerManager.setBoostVolume(isOn)
  }

  private class func handleFileImportAction(_ action: Action) {
    guard let urlString = action.getQueryValue(for: "url") else { return }

    let url = action.fileURL ?? URL(fileURLWithPath: urlString)

    if DataManager.isAppManagedSource(url) {
      /// Already in one of the app's folders. With no main screen yet, the library's scan at launch finds it
      AppDelegate.shared?.activeSceneDelegate?.mainCoordinator?.importManager.process(url)
    } else {
      ImportManager.copyIntoDocuments(url)
    }
  }

  private class func handleSleepAction(_ action: Action) {
    guard let value = action.getQueryValue(for: "seconds"),
      let seconds = Double(value)
    else {
      return
    }

    switch seconds {
    case -1:
      SleepTimer.shared.setTimer(.off)
    case -2:
      SleepTimer.shared.setTimer(.endOfChapter)
    default:
      SleepTimer.shared.setTimer(.countdown(seconds))
    }
  }

  private class func handlePlaybackToggleAction(_ action: Action) {
    guard
      let playerManager = AppServices.shared.coreServices?.playerManager
    else {
      return
    }

    if let bookIdentifier = action.getQueryValue(for: "identifier"),
      playerManager.currentItem?.relativePath != bookIdentifier
    {
      self.removeAction(action)
      self.play(bookIdentifier)
    } else {
      self.removeAction(action)
      playerManager.playPause()
    }
  }

  private class func handlePauseAction(_ action: Action) {
    guard
      let playerManager = AppServices.shared.coreServices?.playerManager
    else {
      return
    }

    self.removeAction(action)
    playerManager.pause()
  }

  private class func handlePlayAction(_ action: Action) {
    guard
      let playerManager = AppServices.shared.coreServices?.playerManager
    else {
      return
    }

    if let value = action.getQueryValue(for: "showPlayer"),
      let showPlayer = Bool(value),
      showPlayer
    {
      AppServices.shared.showPlayer()
    }

    if let value = action.getQueryValue(for: "autoplay"),
      let autoplay = Bool(value),
      !autoplay
    {
      return
    }

    guard let bookIdentifier = action.getQueryValue(for: "identifier") else {
      self.removeAction(action)
      AppServices.shared.playLastBook()
      return
    }

    if let loadedItem = playerManager.currentItem,
      loadedItem.relativePath == bookIdentifier
    {
      self.removeAction(action)
      playerManager.play()
      return
    }

    self.removeAction(action)
    self.play(bookIdentifier)
  }

  /// Plays a book the player doesn't have, on the player screen when there is a main screen to show it
  private class func play(_ bookIdentifier: String) {
    guard
      let mainCoordinator = AppDelegate.shared?.activeSceneDelegate?.mainCoordinator
    else {
      /// As when the watch launches the closed app
      AppServices.shared.playInBackground(bookIdentifier)
      return
    }

    mainCoordinator.loadPlayer(
      bookIdentifier,
      intent: .wantsToPlay(.user),
      showPlayer: true
    )
  }

  private class func handleDownloadAction(_ action: Action) {
    guard
      let urlString = action.getQueryValue(for: "url")?.replacingOccurrences(of: "\"", with: "")
    else {
      return
    }

    guard let url = URL(string: urlString) else {
      AppDelegate.shared?.activeSceneDelegate?.mainCoordinator?.showAlert(
        "error_title".localized,
        message: String.localizedStringWithFormat("invalid_url_title".localized, urlString)
      )
      return
    }

    Task {
      guard
        let downloadService = try? await AppServices.shared.awaitCoreServices().singleFileDownloadService
      else {
        return
      }

      downloadService.handleDownload(url)
    }
  }

  private class func handleWidgetAction(_ action: Action) {
    if action.getQueryValue(for: "autoplay") != nil {
      let playAction = Action(command: .play, parameters: action.parameters)
      self.handleAction(playAction)
    }

    if action.getQueryValue(for: "playbackToggle") != nil {
      let playAction = Action(command: .playbackToggle, parameters: action.parameters)
      self.handleAction(playAction)
    }

    if action.getQueryValue(for: "seconds") != nil {
      let sleepAction = Action(command: .sleep, parameters: action.parameters)
      self.handleAction(sleepAction)
    }

    self.removeAction(action)
  }

  public class func removeAction(_ action: Action) {
    guard
      let index = AppServices.shared.pendingURLActions.firstIndex(of: action)
    else {
      return
    }

    AppServices.shared.pendingURLActions.remove(at: index)
  }
}
