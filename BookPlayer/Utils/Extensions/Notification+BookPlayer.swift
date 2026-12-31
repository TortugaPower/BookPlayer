//
// Extensions.swift
// BookPlayer
//
// Created by Gianni Carlo on 3/10/17.
// Copyright © 2017 BookPlayer LLC. All rights reserved.
//

import UIKit

extension Notification.Name {
  static let processingFile = Notification.Name("\(Bundle.main.configurationString(for: .bundleIdentifier)).file.process")
  static let downloadProgress = Notification.Name("\(Bundle.main.configurationString(for: .bundleIdentifier)).download.progress")
  static let downloadEnd = Notification.Name("\(Bundle.main.configurationString(for: .bundleIdentifier)).download.end")
  static let requestReview = Notification.Name("\(Bundle.main.configurationString(for: .bundleIdentifier)).requestreview")
  static let donationMade = Notification.Name("\(Bundle.main.configurationString(for: .bundleIdentifier)).donation.made")
  /// Posted when the fullscreen video controller finishes tearing down. The inline
  /// surface shares the same `AVPlayer`; the fullscreen surface takes over its video
  /// output, so the inline surface must reclaim rendering once fullscreen is gone.
  static let videoFullscreenDidDismiss = Notification.Name("\(Bundle.main.configurationString(for: .bundleIdentifier)).video.fullscreen.dismissed")
  /// Posted to deep-link into Settings → Media Servers (e.g. from the missing-server
  /// prompt when a synced-down external resource has no matching connection on this device).
  static let showMediaServers = Notification.Name("\(Bundle.main.configurationString(for: .bundleIdentifier)).show.mediaservers")
  /// Posted by the failure alert's Sign In button after an AudiobookShelf session expired, with its connection's id
  static let signInToMediaServer = Notification.Name("\(Bundle.main.configurationString(for: .bundleIdentifier)).signin.mediaserver")
  /// Posted by the failure alert's Connect button when a book's server isn't connected here, with its `UnresolvedHost`
  static let connectMediaServer = Notification.Name("\(Bundle.main.configurationString(for: .bundleIdentifier)).connect.mediaserver")
}
