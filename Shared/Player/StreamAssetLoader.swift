//
//  StreamAssetLoader.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

// AVPlayer on the watch can't be fed by the app
#if !os(watchOS)
import AVFoundation
import Combine
import Foundation
import UniformTypeIdentifiers

/// Feeds AVPlayer a file the app reads itself. AVPlayer still decides which bytes it wants and how far
/// ahead, and does the rest: this only passes them on from `RemoteFileReader`.
///
/// The engine keeps it for as long as its item is loaded: an asset holds its resource loader's delegate
/// weakly.
///
/// `@unchecked`: what changes in it is only touched on `queue`.
final class StreamAssetLoader: NSObject, AVAssetResourceLoaderDelegate, BPLogger, @unchecked Sendable {
  let asset: AVURLAsset

  /// Why the server refused bytes AVPlayer asked for: its answer to the rest of the file too, since it's about
  /// the file or the session. Nil until then.
  ///
  /// Once the item can play AVPlayer isn't told: it would only stall when its buffer runs out, and ask again
  /// every few seconds until then. It can have an hour of audio by then, so this can be known long before the
  /// listener would notice: act on it when the audio stops, not before.
  let failure = CurrentValueSubject<Error?, Never>(nil)

  var isWaitingForServer: Bool { reader.isWaitingForServer }

  private let reader: RemoteFileReader
  /// Where AVFoundation makes its requests, and where they're answered and the state below is read
  private let queue = DispatchQueue(label: "com.bookplayer.stream-asset-loader")
  private var reads = [ObjectIdentifier: Task<Void, Never>]()
  private var canPlay = false

  init(reader: RemoteFileReader) {
    self.reader = reader
    // AVFoundation only asks the app for the URLs it can't load
    var components = URLComponents(url: reader.url, resolvingAgainstBaseURL: false)
    components?.scheme = "bookplayer-stream"
    // Without options: `AVURLAssetPreferPreciseDurationAndTimingKey` set to false, its default, makes WAV, AIFF
    // and CAF files fail (-17770) when they're read through a loader
    self.asset = AVURLAsset(url: components?.url ?? reader.url)
    super.init()
    asset.resourceLoader.setDelegate(self, queue: queue)
  }

  /// The item is ready. From here on a server that's away is waited for, and one that refuses is `failure`
  func itemCanPlay() {
    reader.keepsTrying = true
    // At once: the play that follows looks at `failure`
    queue.sync {
      canPlay = true
      // A server that was away for a moment as the file opened hasn't refused anything: from here on it's waited for
      if failure.value as? RemoteFileReader.Failure == .unavailable {
        failure.send(nil)
      }
    }
  }

  func close() {
    reader.close()
    queue.async {
      self.reads.values.forEach { $0.cancel() }
      self.reads.removeAll()
    }
  }

  // MARK: - AVAssetResourceLoaderDelegate

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
  ) -> Bool {
    guard let range = loadingRequest.dataRequest else { return false }

    let start = range.requestedOffset
    let end = range.requestsAllDataToEndOfResource ? nil : start + Int64(range.requestedLength)
    let request = Request(loadingRequest)
    reads[ObjectIdentifier(loadingRequest)] = Task { [reader, queue] in
      do {
        for try await event in reader.read(from: start, to: end) {
          queue.async { self.deliver(event, to: request.value) }
        }
        guard !Task.isCancelled else { return }

        queue.async { self.finish(request.value) }
      } catch is CancellationError {
        // AVPlayer let the request go, or the load is over
      } catch {
        queue.async { self.fail(request.value, with: error) }
      }
    }
    return true
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    didCancel loadingRequest: AVAssetResourceLoadingRequest
  ) {
    reads.removeValue(forKey: ObjectIdentifier(loadingRequest))?.cancel()
  }

  // MARK: - Answering, on `queue`

  /// AVFoundation's request, only touched on `queue`
  private struct Request: @unchecked Sendable {
    let value: AVAssetResourceLoadingRequest

    init(_ value: AVAssetResourceLoadingRequest) {
      self.value = value
    }
  }

  private func deliver(_ event: RemoteFileReader.Event, to request: AVAssetResourceLoadingRequest) {
    guard !request.isCancelled, !request.isFinished else { return }

    switch event {
    case .description(let description):
      guard let information = request.contentInformationRequest else { return }

      information.contentType = description.mimeType.flatMap { UTType(mimeType: $0)?.identifier }
      information.contentLength = description.length ?? 0
      information.isByteRangeAccessSupported = description.servesRanges
    case .data(let data):
      request.dataRequest?.respond(with: data)
    }
  }

  private func finish(_ request: AVAssetResourceLoadingRequest) {
    reads[ObjectIdentifier(request)] = nil
    guard !request.isCancelled, !request.isFinished else { return }

    request.finishLoading()
  }

  private func fail(_ request: AVAssetResourceLoadingRequest, with error: Error) {
    reads[ObjectIdentifier(request)] = nil
    guard !request.isCancelled, !request.isFinished else { return }

    Self.logger.warning("A stream was refused, \(self.canPlay ? "while it plays" : "before it could play"): \(error)")
    failure.send(error)
    // Left open once it can play: AVPlayer plays what it has
    if !canPlay {
      request.finishLoading(with: error)
    }
  }
}
#endif
