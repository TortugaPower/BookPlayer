//
//  ArtworkService.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 23/2/21.
//  Copyright © 2021 BookPlayer LLC. All rights reserved.
//

import Combine
import CryptoKit
import Foundation
import Kingfisher
import UIKit

public class ArtworkService: BPLogger {
  static public var cache: ImageCache = {
    let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Constants.ApplicationGroupIdentifier)!

    let cache = try! ImageCache(name: "BookPlayer", cacheDirectoryURL: url)
    cache.diskStorage.config.expiration = .never
    return cache
  }()

  static public var cacheDirectoryURL: URL = {
    return cache.diskStorage.directoryURL
  }()

  static private var manager: KingfisherManager {
    return KingfisherManager(downloader: .default, cache: ArtworkService.cache)
  }

  /// Passthrough publisher for emitting artwork update events
  static public private(set) var artworkUpdatePublisher = PassthroughSubject<String, Never>()

  /// Background dispatch queue to handle moving cached artwork
  static private let artworkQueue = DispatchQueue(label: "com.bookplayer.artworkservices", target: .global())

  static let baseDefaultColor = UIColor(hex: "#5FBFD5").rgbColor()!
  static let leftLuminanceGradientOffset: CGFloat = -27.779
  static let leftChromaGradientOffset: CGFloat = 12.363
  static let leftHueGradientOffset: CGFloat = 29.722

  static let rightLuminanceGradientOffset: CGFloat = -30.874
  static let rightChromaGradientOffset: CGFloat = 19.337
  static let rightHueGradientOffset: CGFloat = 38.85

  public class func retrieveImageFromCache(for relativePath: String, completionHandler: @escaping (Result<RetrieveImageResult, KingfisherError>) -> Void) {
    _ = self.manager.retrieveImage(
      with: .provider(self.getArtworkProvider(for: relativePath)),
      options: [.targetCache(Self.cache)],
      completionHandler: completionHandler
    )
  }

  public class func getCachedImageURL(for relativePath: String) -> URL {
    let path = self.cache.cachePath(forKey: relativePath)

    return URL(fileURLWithPath: path)
  }

  public class func isCached(relativePath: String) -> Bool {
    return self.cache.isCached(forKey: relativePath)
  }

  /// Grid tiles decode artwork at this size: the widest tile on an iPhone, a one-column card at the
  /// large text sizes (408 pt on a Pro Max). Wider one-column windows (iPad, the closed iPhone Duo at
  /// the accessibility sizes) draw it slightly larger. Kingfisher caches that copy apart from the
  /// original, under the processor's identifier, so whatever replaces or removes an item's artwork
  /// drops it too
  public static let tileProcessor = DownsamplingImageProcessor(size: CGSize(width: 420, height: 420))

  public class func removeCache(for relativePath: String) async {
    await withCheckedContinuation { continuation in
      cache.removeImage(forKey: relativePath) {
        cache.removeImage(forKey: relativePath, processorIdentifier: tileProcessor.identifier) {
          continuation.resume()
        }
      }
    }
  }

  public class func removeCache(for relativePath: String) {
    self.cache.removeImage(forKey: relativePath)
    self.cache.removeImage(forKey: relativePath, processorIdentifier: tileProcessor.identifier)
  }

  public class func storeInCache(_ data: Data, for relativePath: String, completionHandler: (() -> Void)? = nil) {
    removeDecodedCopies(for: relativePath) {
      self.cache.storeToDisk(data, forKey: relativePath) { _ in
        DispatchQueue.main.async {
          artworkUpdatePublisher.send(relativePath)
          completionHandler?()
        }
      }
    }
  }

  public class func storeInCache(_ data: Data, for relativePath: String) async {
    await withCheckedContinuation { continuation in
      removeDecodedCopies(for: relativePath) {
        cache.storeToDisk(data, forKey: relativePath) { _ in
          DispatchQueue.main.async {
            artworkUpdatePublisher.send(relativePath)
            continuation.resume()
          }
        }
      }
    }
  }

  /// What was decoded from the artwork about to be replaced: the original's copy in memory (only the
  /// file is rewritten) and the tiles' copy, so the update notification loads the new artwork
  private class func removeDecodedCopies(
    for relativePath: String,
    completionHandler: @escaping @Sendable () -> Void
  ) {
    cache.removeImage(forKey: relativePath, fromDisk: false)
    cache.removeImage(
      forKey: relativePath,
      processorIdentifier: tileProcessor.identifier,
      completionHandler: completionHandler
    )
  }

  public class func moveCachedImage(from relativePath: String, to finalRelativePath: String) {
    artworkQueue.async {
      guard
        Self.isCached(relativePath: relativePath),
        let cachedImageData = try? Data(contentsOf: Self.getCachedImageURL(for: relativePath))
      else { return }

      Self.storeInCache(cachedImageData, for: finalRelativePath)
      Self.removeCache(for: relativePath)
    }
  }

  public class func moveCachedImage(from relativePath: String, to finalRelativePath: String) async {
    guard
      isCached(relativePath: relativePath),
      let cachedImageData = try? Data(contentsOf: getCachedImageURL(for: relativePath))
    else { return }

    await storeInCache(cachedImageData, for: finalRelativePath)
    await removeCache(for: relativePath)
  }

  /// The name Kingfisher 7 gave a key's cached file: the hex MD5 of its UTF-8 bytes, no extension
  static func legacyCacheFileName(forKey key: String) -> String {
    Insecure.MD5.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// 6.0.0 moved to Kingfisher 8, which names a cached file by its key's SHA-256 where Kingfisher 7
  /// used the MD5, so every artwork cached before it was left under a name nothing reads. Embedded
  /// covers were just extracted again, but a cover set by hand only ever lived in this cache, and
  /// those items showed their embedded artwork instead. Stores each key's old file under its current
  /// name, replacing what 6.0.0 cached there (decided: the pre-6.0.0 cover wins, even over one set
  /// again since), and drops what was decoded from the replaced one. Old files of keys that are no
  /// longer in the library stay where they are.
  /// - Returns: The keys restored, and whether every old file could be stored (a failure leaves
  ///   it in place, to be tried again).
  @discardableResult
  public class func restoreLegacyCacheFiles(
    for keys: [String],
    in cache: ImageCache = ArtworkService.cache
  ) -> (restored: [String], complete: Bool) {
    let fileManager = FileManager.default
    let directory = cache.diskStorage.directoryURL
    var restored = [String]()
    var complete = true

    for key in Set(keys) {
      let legacyURL = directory.appendingPathComponent(legacyCacheFileName(forKey: key))
      guard fileManager.fileExists(atPath: legacyURL.path) else { continue }

      do {
        // Through the disk storage, never a file move: it lists the folder once at launch and
        // reads a name it hasn't seen as not cached, which would extract the embedded cover again
        // over the restored one
        try cache.diskStorage.store(value: Data(contentsOf: legacyURL), forKey: key)
      } catch {
        // Tried again on the next launch: say why, or a restore that never finishes leaves no trace
        Self.logger.error(
          "Couldn't restore the artwork cached for \(key, privacy: .private): \(error.localizedDescription, privacy: .public)"
        )
        complete = false
        continue
      }
      try? fileManager.removeItem(at: legacyURL)
      cache.removeImage(forKey: key, fromDisk: false)
      cache.removeImage(forKey: key, processorIdentifier: tileProcessor.identifier)
      restored.append(key)
    }

    DispatchQueue.main.async {
      restored.forEach { artworkUpdatePublisher.send($0) }
    }
    return (restored, complete)
  }

  public class func getArtworkProvider(
    for relativePath: String,
    remoteURL: URL? = nil
  ) -> AVAudioAssetImageDataProvider {
    let fileURL = DataManager.getProcessedFolderURL().appendingPathComponent(relativePath)

    return AVAudioAssetImageDataProvider(
      fileURL: fileURL,
      remoteURL: remoteURL,
      cacheKey: relativePath
    )
  }
}

#if os(iOS)
extension ArtworkService {
  public class func generateDefaultArtwork(from color: UIColor?, with size: CGSize = CGSize(width: 50, height: 50)) -> UIImage? {
    let baseColorLCH = self.getLCHColor(from: color)

    let blankspace = UIView()

    let stackView = UIStackView(arrangedSubviews: [blankspace])
    stackView.frame = CGRect(x: 0, y: 0, width: size.width, height: size.height)
    stackView.axis = .vertical
    stackView.backgroundColor = baseColorLCH.toRGB().color()
    stackView.spacing = 2

    let leftGradientLayer = CAGradientLayer()
    leftGradientLayer.frame = stackView.frame
    leftGradientLayer.type = .radial
    leftGradientLayer.startPoint = CGPoint(x: 0, y: 0)
    leftGradientLayer.endPoint = CGPoint(x: 1, y: 1)
    let rightGradientLayer = CAGradientLayer()
    rightGradientLayer.frame = stackView.frame
    rightGradientLayer.type = .radial
    rightGradientLayer.startPoint = CGPoint(x: 1, y: 0)
    rightGradientLayer.endPoint = CGPoint(x: 0, y: 1)

    leftGradientLayer.colors = self.getLeftGradiants(for: baseColorLCH)
    rightGradientLayer.colors = self.getRightGradiants(for: baseColorLCH)

    stackView.layer.insertSublayer(leftGradientLayer, at: 0)
    stackView.layer.insertSublayer(rightGradientLayer, at: 0)

    return self.image(with: stackView)
  }

  private class func getLCHColor(from color: UIColor?) -> LCHColor {
    let baseColorLCH: LCHColor
    if let color = color,
       let rgbColor = color.rgbColor() {
      baseColorLCH = rgbColor.toLCH()
    } else {
      baseColorLCH = self.baseDefaultColor.toLCH()
    }

    return baseColorLCH
  }

  public class func getLeftGradiants(for color: UIColor) -> [CGColor] {
    return self.getLeftGradiants(for: self.getLCHColor(from: color))
  }

  private class func getLeftGradiants(for baseColorLCH: LCHColor) -> [CGColor] {
    let leftColor = LCHColor(l: baseColorLCH.l + self.leftLuminanceGradientOffset, c: baseColorLCH.c + self.leftChromaGradientOffset, h: baseColorLCH.h + self.leftHueGradientOffset, alpha: baseColorLCH.alpha)
    let leftBlankColor = LCHColor(l: baseColorLCH.l + self.leftLuminanceGradientOffset, c: baseColorLCH.c + self.leftChromaGradientOffset, h: baseColorLCH.h + self.leftHueGradientOffset, alpha: 0)

    return [leftColor.toRGB().color().cgColor, leftBlankColor.toRGB().color().cgColor]
  }

  public class func getRightGradiants(for color: UIColor) -> [CGColor] {
    return self.getRightGradiants(for: self.getLCHColor(from: color))
  }

  private class func getRightGradiants(for baseColorLCH: LCHColor) -> [CGColor] {
    let rightColor = LCHColor(l: baseColorLCH.l + self.rightLuminanceGradientOffset, c: baseColorLCH.c + self.rightChromaGradientOffset, h: baseColorLCH.h + self.rightHueGradientOffset, alpha: baseColorLCH.alpha)
    let rightBlankColor = LCHColor(l: baseColorLCH.l + self.rightLuminanceGradientOffset, c: baseColorLCH.c + self.rightChromaGradientOffset, h: baseColorLCH.h + self.rightHueGradientOffset, alpha: 0)

    return [rightColor.toRGB().color().cgColor, rightBlankColor.toRGB().color().cgColor]
  }

  private class func image(with view: UIView) -> UIImage? {
    UIGraphicsBeginImageContextWithOptions(view.bounds.size, view.isOpaque, 0.0)
    defer { UIGraphicsEndImageContext() }
    if let context = UIGraphicsGetCurrentContext() {
      view.layer.render(in: context)
      let image = UIGraphicsGetImageFromCurrentImageContext()
      return image
    } else {
      return nil
    }
  }
}
#endif
