//
//  SceneDelegate.swift
//  BookPlayer
//
//  Created by gianni.carlo on 25/3/22.
//  Copyright © 2022 BookPlayer LLC. All rights reserved.
//

import AVFoundation
import BookPlayerKit
import Intents
import UIKit

class SceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?
  /// Hold strong reference
  var startingNavigationController = UINavigationController()
  lazy var coordinator = LoadingCoordinator(
    flow: .pushFlow(navigationController: startingNavigationController)
  )

  var mainCoordinator: MainCoordinator? {
    coordinator.getMainCoordinator()
  }

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
    if let activity = connectionOptions.userActivities.first {
      if activity.activityType == Constants.UserActivityPlayback {
        playLastBook()
      } else if activity.interaction?.intent is INPlayMediaIntent {
        /// Launched with a media intent: `scene(_:continue:)` only gets the ones that arrive later
        ActionParserService.process(activity)
      }
    }

    if connectionOptions.shortcutItem != nil {
      /// Launched from the app icon's "Continue last book": `windowScene(_:performActionFor:)` only gets the ones that
      /// arrive later. As a play link does, it waits for the library to load its last book
      ActionParserService.handleAction(Action(command: .play))
    }

    handleOpening(URLContexts: connectionOptions.urlContexts)

    guard let windowScene = (scene as? UIWindowScene) else { return }

    let appWindow = UIWindow(frame: windowScene.coordinateSpace.bounds)
    appWindow.windowScene = windowScene

    coordinator.start()

    appWindow.rootViewController = startingNavigationController
    appWindow.makeKeyAndVisible()

    window = appWindow
  }

  // Handles audio file urls, like when receiving files through AirDrop
  // Also handles custom URL scheme 'bookplayer://'
  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    handleOpening(URLContexts: URLContexts)
  }

  func handleOpening(URLContexts: Set<UIOpenURLContext>) {
    for context in URLContexts {
      ActionParserService.process(context.url)
    }
  }

  func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
    playLastBook()
    completionHandler(true)
  }

  func sceneWillResignActive(_ scene: UIScene) {
    /// Store last delegate to be active (when airdropping, all scenes resign active)
    AppDelegate.shared?.lastSceneToResignActive = self
  }

  func sceneDidBecomeActive(_ scene: UIScene) {
    Task { await AudiobookShelfSessions.shared.renewUnused() }

    guard
      let mainCoordinator
    else {
      return
    }

    // Check if the app is on the PlayerViewController
    if mainCoordinator.hasPlayerShown() {
      // Notify controller to see if it should ask for review
      NotificationCenter.default.post(name: .requestReview, object: nil)
    }
  }

  func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
    ActionParserService.process(userActivity)
  }
}

extension SceneDelegate {
  func playLastBook() {
    AppServices.shared.playLastBook()
  }
}
