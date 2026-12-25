//
//  SyncJobScheduler.swift
//  BookPlayer
//
//  Created by gianni.carlo on 4/8/22.
//  Copyright © 2022 BookPlayer LLC. All rights reserved.
//

import Foundation

public protocol JobSchedulerProtocol {
  func queuedJobsCount() async -> Int
  /// Uploads the metadata for the first time to the server
  func scheduleLibraryItemUploadJob(for item: SyncableItem) async
  /// Update existing metadata in the server
  func scheduleMetadataUpdateJob(with relativePath: String, parameters: [String: Any]) async

  func scheduleMatchUuidsJob(uuidsDict: [String: String]) async
  /// Move item to destination
  func scheduleMoveItemJob(with itemOrigin: LibraryItemRef, to parentFolder: LibraryItemRef?) async
  /// Delete item
  func scheduleDeleteJob(with relativePath: String, mode: DeleteMode, for uuid: String) async
  /// Create or update a bookmark
  func scheduleSetBookmarkJob(
    with relativePath: String,
    time: Double,
    note: String?,
    for uuid: String
  ) async
  /// Delete a bookmark
  func scheduleDeleteBookmarkJob(with relativePath: String, time: Double, for uuid: String) async
  /// Rename a folder
  func scheduleRenameFolderJob(with relativePath: String, name: String, for uuid: String) async
  /// Upload current cached artwork
  func scheduleArtworkUpload(with relativePath: String, for uuid: String) async
  /// Get all queued jobs with full parameters
  func getAllQueuedJobsWithParams() async -> [SyncTask]
  /// Cancel all stored jobs across every queue
  func cancelAllJobs()
  /// Cancel all stored sync jobs and wait for completion
  func resetAllJobs() async
  /// Check if there's an upload task queued for the item
  func hasUploadTask(for relativePath: String) async -> Bool

  func scheduleExternalResourceUpload(for externalResource: SyncableExternalResource, itemOrigin: LibraryItemRef) async
  /// Delete an external resource on the server
  func scheduleDeleteExternalResource(providerName: String, providerId: String, itemOrigin: LibraryItemRef) async

  /// Upload a downloaded media-server book's file (queued behind the item's own sync tasks)
  func scheduleResourceToDownload(with relativePath: String, for uuid: String?) async

  /// Keep the media server saved under `hostId` on the API (or remove it there): what this
  /// device has saved for it is read when the task runs
  func scheduleIntegrationServerSync(hostId: String, providerName: String) async
}

/// Scheduling facade for the serial BookPlayer-server queue: builds task parameters
/// and persists them under the `sync` queue key. Execution lives in `SyncQueueService`.
public class SyncJobScheduler: JobSchedulerProtocol, BPLogger {
  let tasksRepository: SyncQueueRepositoryProtocol

  public init(tasksRepository: SyncQueueRepositoryProtocol) {
    self.tasksRepository = tasksRepository
  }

  /// `POST /v1/library/uuids` rejects more items than this in one request (the server's
  /// MAX_RECORDS_LIMIT), with an error the queue would retry forever.
  public static let matchUuidsBatchLimit = 1000

  /// Where `scheduleLibraryItemUploadJob` hard-links a book so the upload survives the
  /// user moving it in the library.
  static func hardLinkURL(for relativePath: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(relativePath)
  }

  /// Removes an upload's temp hard link once nothing will read it. Only ever deletes a regular
  /// file inside the temp directory: never a real Processed-folder file, never the temp
  /// directory itself, and never a directory (a folder item's `linkItem` mirrors its whole
  /// tree, and its children's queued uploads still read those links).
  static func removeHardLink(at url: URL?) {
    let tempPath = FileManager.default.temporaryDirectory.path
    guard
      let url,
      url.path.hasPrefix(tempPath.hasSuffix("/") ? tempPath : tempPath + "/"),
      (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    else { return }
    try? FileManager.default.removeItem(at: url)
  }

  private func createHardLink(for item: SyncableItem) {
    let hardLinkURL = Self.hardLinkURL(for: item.relativePath)

    let fileURL = DataManager.getProcessedFolderURL().appendingPathComponent(item.relativePath)

    /// Clean up in case hard link path is already used
    if FileManager.default.fileExists(atPath: hardLinkURL.path) {
      try? FileManager.default.removeItem(at: hardLinkURL)
    }

    /// Don't throw and let the rest of the items queue up
    try? FileManager.default.linkItem(at: fileURL, to: hardLinkURL)
  }

  public func scheduleLibraryItemUploadJob(for item: SyncableItem) async {
    /// Create hard link to file location in case the user moves the item around in the library
    createHardLink(for: item)

    var parameters: [String: Any] = [
      "id": UUID().uuidString,
      "uuid": item.uuid,
      "relativePath": item.relativePath,
      "originalFileName": item.originalFileName,
      "title": item.title,
      "details": item.details,
      "currentTime": item.currentTime,
      "duration": item.duration,
      "percentCompleted": item.percentCompleted,
      "isFinished": item.isFinished,
      "orderRank": item.orderRank,
      "type": item.type.rawValue,
      "jobType": SyncJobType.upload.rawValue,
    ]

    if let lastPlayTimestamp = item.lastPlayDateTimestamp {
      parameters["lastPlayDateTimestamp"] = Int(lastPlayTimestamp)
    } else {
      parameters["lastPlayDateTimestamp"] = nil
    }

    if let speed = item.speed {
      parameters["speed"] = speed
    }

    // Media-server books upload their file once downloaded (the pipe job), not from this
    // job's answer
    if let provider = item.mediaServerProviderName {
      parameters["provider"] = provider
    }

    await persistTask(parameters: parameters)
  }

  public func scheduleExternalResourceUpload(for externalResource: SyncableExternalResource, itemOrigin: LibraryItemRef) async {
    let parameters: [String: Any] = [
      "id": UUID().uuidString,
      "providerId": externalResource.providerId,
      "providerName": externalResource.providerName,
      "lastSyncedAt": externalResource.lastSyncedAt as Any,
      "processedFile": externalResource.processedFile,
      "syncStatus": externalResource.syncStatus,
      "hostId": externalResource.hostId as Any,
      "jobType": SyncJobType.externalResource.rawValue,
      "uuid": itemOrigin.uuid,
      "relativePath": itemOrigin.relativePath
    ]

    await persistTask(parameters: parameters)
  }

  public func scheduleDeleteExternalResource(
    providerName: String,
    providerId: String,
    itemOrigin: LibraryItemRef
  ) async {
    let parameters: [String: Any] = [
      "id": UUID().uuidString,
      "providerName": providerName,
      "providerId": providerId,
      "jobType": SyncJobType.deleteExternalResource.rawValue,
      "uuid": itemOrigin.uuid,
      "relativePath": itemOrigin.relativePath
    ]

    await persistTask(parameters: parameters)
  }

  public func scheduleMoveItemJob(with itemOrigin: LibraryItemRef, to parentFolder: LibraryItemRef?) async {
    let useUuids = Constants.isRealUuid(itemOrigin.uuid)

    let parameters: [String: Any] = [
      "id": UUID().uuidString,
      "relativePath": itemOrigin.relativePath,
      "origin": useUuids ? itemOrigin.uuid : itemOrigin.relativePath,
      "destination": useUuids ? (parentFolder?.uuid ?? "") : (parentFolder?.relativePath ?? ""),
      "jobType": SyncJobType.move.rawValue,
      "uuid": itemOrigin.uuid
    ]

    await persistTask(parameters: parameters)
  }

  /// Note: folder renames originalFilename property
  public func scheduleMetadataUpdateJob(with relativePath: String, parameters: [String: Any]) async {
    var parameters = parameters
    parameters["jobType"] = SyncJobType.update.rawValue
    parameters["id"] = UUID().uuidString

    await persistTask(parameters: parameters)
  }

  public func scheduleMatchUuidsJob(uuidsDict: [String: String]) async {
    guard !uuidsDict.isEmpty else { return }

    /// One task per server-sized batch: a larger request can never succeed
    let paths = uuidsDict.keys.sorted()
    for start in stride(from: 0, to: paths.count, by: Self.matchUuidsBatchLimit) {
      let batch = paths[start..<min(start + Self.matchUuidsBatchLimit, paths.count)]
      let parameters: [String: Any] = [
        "jobType": SyncJobType.matchUuid.rawValue,
        "id": UUID().uuidString,
        "relativePath": "",
        "uuid": "",
        "uuids": Dictionary(uniqueKeysWithValues: batch.map { ($0, uuidsDict[$0]!) })
      ]
      await persistTask(parameters: parameters)
    }
  }

  public func scheduleDeleteJob(with relativePath: String, mode: DeleteMode, for uuid: String) async {
    let jobType: SyncJobType

    switch mode {
    case .deep:
      jobType = SyncJobType.delete
    case .shallow:
      jobType = SyncJobType.shallowDelete
    }

    let parameters: [String: Any] = [
      "id": UUID().uuidString,
      "uuid": uuid,
      "relativePath": relativePath,
      "jobType": jobType.rawValue,
    ]

    await persistTask(parameters: parameters)
  }

  public func scheduleDeleteBookmarkJob(with relativePath: String, time: Double, for uuid: String) async {
    let parameters: [String: Any] = [
      "id": UUID().uuidString,
      "uuid": uuid,
      "relativePath": relativePath,
      "time": time,
      "jobType": SyncJobType.deleteBookmark.rawValue,
    ]

    await persistTask(parameters: parameters)
  }

  public func scheduleSetBookmarkJob(
    with relativePath: String,
    time: Double,
    note: String?,
    for uuid: String
  ) async {
    var params: [String: Any] = [
      "id": UUID().uuidString,
      "uuid": uuid,
      "relativePath": relativePath,
      "time": time,
      "jobType": SyncJobType.setBookmark.rawValue,
    ]

    if let note {
      params["note"] = note
    }

    await persistTask(parameters: params)
  }

  public func scheduleRenameFolderJob(with relativePath: String, name: String, for uuid: String) async {
    let params: [String: Any] = [
      "id": UUID().uuidString,
      "uuid": uuid,
      "relativePath": relativePath,
      "name": name,
      "jobType": SyncJobType.renameFolder.rawValue,
    ]

    await persistTask(parameters: params)
  }

  public func scheduleArtworkUpload(with relativePath: String, for uuid: String) async {
    let params: [String: Any] = [
      "id": UUID().uuidString,
      "uuid": uuid,
      "relativePath": relativePath,
      "jobType": SyncJobType.uploadArtwork.rawValue,
    ]

    await persistTask(parameters: params)
  }

  public func scheduleResourceToDownload(with relativePath: String, for uuid: String?) async {
    var params: [String: Any] = [
      "id": UUID().uuidString,
      "relativePath": relativePath,
      "jobType": SyncJobType.externalResourceToDownload.rawValue,
    ]

    if let uuid = uuid {
      params["uuid"] = uuid
    }

    await persistTask(parameters: params)
  }

  public func getAllQueuedJobsWithParams() async -> [SyncTask] {
    return await tasksRepository.getAllTasksWithParams(in: TaskQueueKey.sync)
  }

  public func cancelAllJobs() {
    Task {
      // Subscription lapse (pro/lite → free while signed in), NOT logout: the
      // provider-keyed externalUpdate queues must survive — progress pushes to the
      // user's OWN media server stay enabled on every tier (accessPolicy). Only the
      // BookPlayer-server queue and the pro-gated upload queue are wiped; logout
      // goes through resetAllJobs(), which clears everything.
      try? await tasksRepository.clearAll(in: TaskQueueKey.sync)
      try? await tasksRepository.clearAll(in: TaskQueueKey.uploadFile)
    }
  }

  public func resetAllJobs() async {
    // Logout must wipe EVERY queue, not just the serial sync queue (develop parity):
    // surviving uploadFile/externalUpdate tasks would run under the NEXT signed-in
    // account, pushing the previous user's items with the new account's token.
    try? await tasksRepository.clearAll()
  }

  public func queuedJobsCount() async -> Int {
    return await tasksRepository.getTasksCount(in: TaskQueueKey.sync)
  }

  public func scheduleIntegrationServerSync(hostId: String, providerName: String) async {
    let displayName = ExternalResource.ProviderName(rawValue: providerName)?.mediaServer?.displayName ?? providerName
    let parameters: [String: Any] = [
      "id": UUID().uuidString,
      "hostId": hostId,
      "providerName": providerName,
      "jobType": SyncJobType.integrationServer.rawValue,
      // Names the row on the Queued Tasks screen
      "relativePath": displayName
    ]

    await persistTask(parameters: parameters)
  }

  private func persistTask(parameters: [String: Any]) async {
    var parameters = parameters
    parameters["queueKey"] = TaskQueueKey.sync
    do {
      try await tasksRepository.storeTask(parameters: parameters)
    } catch {
      Self.logger.error("Failed to persist task \(error): \(parameters.description)")
    }
  }

  /// Check if there's an upload task queued for the item
  public func hasUploadTask(for relativePath: String) async -> Bool {
    return await tasksRepository.hasUploadTask(for: relativePath)
  }
}
