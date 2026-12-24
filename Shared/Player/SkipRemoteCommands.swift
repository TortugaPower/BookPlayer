//
//  SkipRemoteCommands.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Combine
import Foundation
import MediaPlayer

/// The system's skip commands, on the phone and the watch: from the Lock Screen, Control Center, CarPlay and
/// headphones, and from Siri when the amount is said up front ("rewind 10 minutes")
@MainActor
public final class SkipRemoteCommands {
  /// `nil` until the player exists
  private let player: @MainActor () -> PlayerManagerProtocol?
  private var disposeBag = Set<AnyCancellable>()

  /// Create it once: each one adds its own targets to the shared command center
  public init(player: @escaping @MainActor () -> PlayerManagerProtocol?) {
    self.player = player

    let center = MPRemoteCommandCenter.shared()
    follow(\.userSettingsForwardInterval, on: center.skipForwardCommand) { PlayerManager.forwardInterval }
    follow(\.userSettingsRewindInterval, on: center.skipBackwardCommand) { PlayerManager.rewindInterval }

    center.skipForwardCommand.addTarget { [weak self] event in
      self?.skipForward((event as? MPSkipIntervalCommandEvent)?.interval) ?? .commandFailed
    }
    center.skipBackwardCommand.addTarget { [weak self] event in
      self?.skipBackward((event as? MPSkipIntervalCommandEvent)?.interval) ?? .commandFailed
    }

    // Next and previous track, and the end of a seek, are presses of the skip buttons
    center.nextTrackCommand.addTarget { [weak self] _ in
      self?.perform { $0.forward() } ?? .commandFailed
    }
    center.previousTrackCommand.addTarget { [weak self] _ in
      self?.perform { $0.rewind() } ?? .commandFailed
    }
    center.seekForwardCommand.addTarget { [weak self] event in
      guard (event as? MPSeekCommandEvent)?.type == .endSeeking else { return .success }
      return self?.perform { $0.forward() } ?? .commandFailed
    }
    center.seekBackwardCommand.addTarget { [weak self] event in
      guard (event as? MPSeekCommandEvent)?.type == .endSeeking else { return .success }
      return self?.perform { $0.rewind() } ?? .commandFailed
    }
  }

  /// Keeps the system's button on the interval in Settings, now and whenever it changes. `interval` reads it, as the
  /// observed key is 0 until the user picks one
  private func follow(
    _ setting: KeyPath<UserDefaults, TimeInterval>,
    on command: MPSkipIntervalCommand,
    interval: @escaping () -> TimeInterval
  ) {
    UserDefaults.standard.publisher(for: setting)
      .receive(on: DispatchQueue.main)
      .sink { _ in
        let interval = interval()
        /// A whole chapter: next and previous track take the button's place
        let skipsChapters = interval == Constants.SkipInterval.chapterSkipValue
        command.isEnabled = !skipsChapters
        if !skipsChapters {
          command.preferredIntervals = [NSNumber(value: interval)]
        }
      }
      .store(in: &disposeBag)
  }

  /// A press of the system's button sends the interval in Settings. Any other amount is one the user said to Siri,
  /// and is exact. Nothing tells a press from the same amount said (decided: a press), and a plain "skip forward"
  /// arrives as Siri's own 15 s (decided: moved as sent)
  func skipForward(_ interval: TimeInterval?) -> MPRemoteCommandHandlerStatus {
    perform { player in
      if let interval, interval != PlayerManager.forwardInterval {
        player.skip(by: interval)
      } else {
        player.forward()
      }
    }
  }

  func skipBackward(_ interval: TimeInterval?) -> MPRemoteCommandHandlerStatus {
    perform { player in
      if let interval, interval != PlayerManager.rewindInterval {
        player.skip(by: -interval)
      } else {
        player.rewind()
      }
    }
  }

  private func perform(_ action: (PlayerManagerProtocol) -> Void) -> MPRemoteCommandHandlerStatus {
    guard let player = player() else { return .commandFailed }

    action(player)
    return .success
  }
}
