//
//  CustomSkipForwardIntent.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 29/7/24.
//  Copyright © 2024 BookPlayer LLC. All rights reserved.
//

import AppIntents
import BookPlayerKit
import Foundation

/// Not an `AudioPlaybackIntent`, as a skip never starts audio: for one, Siri ends its interruption telling the app not
/// to resume, and the book stays paused (seen on iOS 27.3; GH #1691)
@available(macOS 14.0, watchOS 10.0, tvOS 16.0, *)
struct CustomSkipForwardIntent: AppIntent {
  static var title: LocalizedStringResource = "intent_custom_skipforward_title"

  @Parameter(
    title: LocalizedStringResource("intent_custom_interval_title"),
    requestValueDialog: IntentDialog(LocalizedStringResource("intent_custom_skip_request_title"))
  )
  var interval: Measurement<UnitDuration>

  static var parameterSummary: some ParameterSummary {
    Summary("Skip forward \(\.$interval)")
  }

  @MainActor
  func perform() async throws -> some IntentResult {
    let coreServices = try await AppServices.shared.awaitCoreServices()
    let playerLoaderService = coreServices.playerLoaderService
    let seconds = interval.converted(to: .seconds).value

    if !playerLoaderService.playerManager.hasLoadedBook(),
      let book = coreServices.libraryService.getLastPlayedItems(limit: 1)?.first
    {
      try await playerLoaderService.loadPlayer(book.relativePath, intent: .idle)
    }

    playerLoaderService.playerManager.skip(by: seconds)

    return .result()
  }
}
