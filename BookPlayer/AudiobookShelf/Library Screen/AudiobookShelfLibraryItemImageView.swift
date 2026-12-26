//
//  AudiobookShelfLibraryItemImageView.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 11/14/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import SwiftUI
import Kingfisher
import BookPlayerKit

struct AudiobookShelfLibraryItemImageView: View {
  let item: AudiobookShelfLibraryItem
  @Environment(\.audiobookshelfService) var connectionService: AudiobookShelfConnectionService
  @Environment(\.displayScale) private var displayScale

  /// Browsing covers (collections, etc.) are downloaded as low-res thumbnails so
  /// navigating large libraries stays snappy. Audiobook/podcast covers stay full-res
  /// because they're shown larger and again on the details screen.
  private var isThumbnail: Bool {
    !item.isDownloadable
  }

  var body: some View {
    GeometryReader { proxy in
      let hasSize = proxy.size.width > 0 && proxy.size.height > 0
      let imageSize = IntegrationImageSizing.bucketedSize(
        for: proxy.size,
        displayScale: displayScale,
        isThumbnail: isThumbnail
      )
      AudiobookShelfLibraryItemImageViewWrapper(
        item: item,
        url: hasSize ? connectionService.createItemImageURL(item, size: imageSize) : nil,
        connection: connectionService.connection,
        connectionService: connectionService,
        imageSize: imageSize
      )
      .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
    .aspectRatio(1.0, contentMode: .fit)
  }
}

/// Utility for AudiobookShelfLibraryItemImageView to avoid reloading the image when the size changes
fileprivate struct AudiobookShelfLibraryItemImageViewWrapper: View, Equatable {
  let item: AudiobookShelfLibraryItem
  let url: URL?
  let connection: AudiobookShelfConnectionData?
  /// Where a current token comes from: AudiobookShelf's access tokens expire after an hour
  let connectionService: AudiobookShelfConnectionService
  let imageSize: CGSize

  @EnvironmentObject var themeViewModel: ThemeViewModel

  var body: some View {
    KFImage
      .url(url)
      .requestModifier(CoverRequestModifier(connection: connection, connectionService: connectionService))
      .cancelOnDisappear(true)
      .resizable()
      .placeholder { placeholderImageView() }
      .fade(duration: 0.5)
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    return lhs.item.id == rhs.item.id
      && lhs.url == rhs.url
      && lhs.connection?.id == rhs.connection?.id
      && lhs.connection?.apiToken == rhs.connection?.apiToken
      && lhs.connection?.customHeaders == rhs.connection?.customHeaders
  }
  
  @ViewBuilder
  private func placeholderImageView() -> some View {
    ZStack {
      themeViewModel.linkColor
      Image(systemName: placeholderImageName)
        .resizable()
        .foregroundStyle(.white)
        .aspectRatio(contentMode: .fit)
        .padding()
        .frame(maxWidth: 200)
    }
  }

  private var placeholderImageName: String {
    item.placeholderImageName
  }
}

/// Custom headers, then a token that's still good, asked for as each cover downloads
private struct CoverRequestModifier: AsyncImageDownloadRequestModifier {
  let connection: AudiobookShelfConnectionData?
  let connectionService: AudiobookShelfConnectionService

  var onDownloadTaskStarted: (@Sendable (DownloadTask?) -> Void)? { nil }

  func modified(for request: URLRequest) async -> URLRequest? {
    var request = request
    guard let connection else { return request }

    for (key, value) in connection.customHeaders {
      request.setValue(value, forHTTPHeaderField: key)
    }
    if let token = await connectionService.currentAccessToken(for: connection) {
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    return request
  }
}
