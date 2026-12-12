//
//  TasksDataManager.swift
//  BookPlayer
//
//  Created by Gianni Carlo on [Current Date].
//  Copyright © 2024 BookPlayer LLC. All rights reserved.
//

import Combine
import CoreData
import Foundation
import SwiftData

public final class TasksDataManager: BPLogger {
  public let container: ModelContainer
  private let queueCountsSubject = CurrentValueSubject<QueueCounts, Never>(QueueCounts())

  public convenience init() {
    self.init(storeURL: DataManager.getSyncTasksSwiftDataURL())
  }

  /// Opens (or creates) the task store at `storeURL`, running `MigrationPlan` when needed.
  ///
  /// A store written by a schema the plan does not know can never be opened — dev builds
  /// between schema edits, or an older build launched over a newer store (TestFlight
  /// rollback). Left alone that is a permanent launch crash-loop, so it is set aside FIRST,
  /// decided from the store's own metadata: SwiftData wraps the Cocoa error (134504/134100)
  /// opaquely, so the code cannot be matched after the fact. Only that case is recoverable.
  /// Anything else that fails to load — a bug in a custom migration stage, a corrupt file, a
  /// fresh store that will not open — is a programming error and still crashes: the store is
  /// healthy, and nuking it would silently discard queued tasks a code fix could still migrate.
  init(storeURL: URL) {
    let schema = Schema(versionedSchema: SchemaV4.self)
    let modelConfiguration = ModelConfiguration(url: storeURL, cloudKitDatabase: .none)

    if Self.storeIsUnknownToMigrationPlan(at: storeURL) {
      Self.logger.error("Sync-tasks store matches no schema in the migration plan; setting aside: \(storeURL.path)")
      Self.setAsideStore(at: storeURL)
    }

    do {
      container = try ModelContainer(for: schema, migrationPlan: MigrationPlan.self, configurations: [modelConfiguration])
    } catch {
      fatalError("Sync-tasks container failed to load: \(error)")
    }

    // Initialize task count from database
    initializeTasksCount()
  }

  /// `true` when a store exists at `storeURL` whose model matches none of `MigrationPlan.schemas`
  /// — the same check SwiftData's staged migration makes before failing with "unknown model
  /// version". A missing or unreadable store is NOT unknown: SwiftData gets to report it.
  static func storeIsUnknownToMigrationPlan(at storeURL: URL) -> Bool {
    guard
      FileManager.default.fileExists(atPath: storeURL.path),
      let metadata = try? NSPersistentStoreCoordinator.metadataForPersistentStore(type: .sqlite, at: storeURL)
    else { return false }

    return !MigrationPlan.schemas.contains { versionedSchema in
      guard let model = NSManagedObjectModel.makeManagedObjectModel(for: versionedSchema.models) else {
        return false
      }
      return model.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata)
    }
  }

  /// Move ASIDE, never delete: pending deletes and bookmarks in the store are not
  /// re-derivable, and the copy survives for the eventual re-upgrade (or support recovery).
  /// Only one generation is kept.
  static func setAsideStore(at storeURL: URL) {
    let fm = FileManager.default
    for suffix in ["", "-wal", "-shm"] {
      let src = URL(fileURLWithPath: storeURL.path + suffix)
      let dst = URL(fileURLWithPath: storeURL.path + suffix + ".incompatible")
      try? fm.removeItem(at: dst)
      try? fm.moveItem(at: src, to: dst)
    }
  }

  /// Test-only init that accepts a pre-built container (e.g. in-memory for unit tests).
  internal init(container: ModelContainer) {
    self.container = container
    initializeTasksCount()
  }

  /// The latest snapshot, read now (thread-safe)
  public var currentQueueCounts: QueueCounts { queueCountsSubject.value }

  /// Pending-task counts per queue key, delivered on main. Replays the latest snapshot on
  /// subscribe, then emits after every store/pop.
  public func observeQueueCounts() -> AnyPublisher<QueueCounts, Never> {
    return queueCountsSubject
      .receive(on: DispatchQueue.main)
      .eraseToAnyPublisher()
  }

  /// Recount every lane from the unified container and publish the snapshot.
  public func notifyTasksChanged(context: ModelContext) {
    let descriptor = FetchDescriptor<SyncQueueContainer>()

    do {
      let tasks = try context.fetch(descriptor).first?.tasks ?? []
      queueCountsSubject.send(Self.queueCounts(for: tasks))
    } catch {
      queueCountsSubject.send(QueueCounts())
    }
  }

  /// Same blocking rules as `SyncQueueRepository.getNextTask`
  static func queueCounts(for tasks: [QueuedTaskReferenceModel]) -> QueueCounts {
    let lanes = Dictionary(grouping: tasks, by: { $0.queueKey })
    let accountPaused = tasks.contains { $0.pauseScopeValue == .account }
    var blocked = Set<String>()
    for (queueKey, laneTasks) in lanes {
      let head = laneTasks
        .sorted { $0.position < $1.position }
        .first { $0.pauseScopeValue != .task }
      if (accountPaused && TaskQueueKey.isServerLane(queueKey))
        || head?.pauseScopeValue == .lane
        || head?.pauseScopeValue == .account {
        blocked.insert(queueKey)
      }
    }
    return QueueCounts(
      byQueueKey: lanes.mapValues(\.count),
      pausedByQueueKey: lanes
        .mapValues { $0.filter { $0.pauseScope != nil }.count }
        .filter { $0.value > 0 },
      blockedQueueKeys: blocked
    )
  }

  public func deleteAllTasks(with context: ModelContext) throws {
    // Task payload models are standalone (no relationships), so a store-level
    // batch delete is safe and fast.
    try context.delete(model: UploadTaskModel.self)
    try context.delete(model: UpdateTaskModel.self)
    try context.delete(model: MoveTaskModel.self)
    try context.delete(model: DeleteTaskModel.self)
    try context.delete(model: DeleteBookmarkTaskModel.self)
    try context.delete(model: SetBookmarkTaskModel.self)
    try context.delete(model: RenameFolderTaskModel.self)
    try context.delete(model: ArtworkUploadTaskModel.self)
    try context.delete(model: MatchUuidsTaskModel.self)
    try context.delete(model: UploadExternalResourceTaskModel.self)
    try context.delete(model: ExternalResourceToDownloadTaskModel.self)
    try context.delete(model: DeleteExternalResourceTaskModel.self)
    try context.delete(model: IntegrationServerTaskModel.self)

    try context.delete(model: UploadFileTaskModel.self)
    try context.delete(model: ExternalUpdateTaskModel.self)

    // QueuedTaskReferenceModel.container participates in a cascade relationship
    // with SyncQueueContainer. A store-level batch delete runs below the object
    // graph and skips relationship-maintenance (cascade/nullify) entirely, which trips
    // a constraint-trigger / optimistic-lock error on that inverse. Delete through the
    // object graph instead: removing each container cascades to its task references.
    let containers = try context.fetch(FetchDescriptor<SyncQueueContainer>())
    for container in containers {
      context.delete(container)
    }
    // Defensively clear any references that aren't attached to a container.
    let orphanedReferences = try context.fetch(FetchDescriptor<QueuedTaskReferenceModel>())
    for reference in orphanedReferences {
      context.delete(reference)
    }

    try context.save()

    notifyTasksChanged(context: context)
  }

  // One case per job type: it grows with each one
  // swiftlint:disable:next function_body_length
  public func deleteTaskModel(
    with id: String,
    jobType: SyncJobType,
    context: ModelContext
  ) throws {
    switch jobType {
    case .upload:
      let descriptor = FetchDescriptor<UploadTaskModel>(
        predicate: #Predicate<UploadTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }

    case .update:
      let descriptor = FetchDescriptor<UpdateTaskModel>(
        predicate: #Predicate<UpdateTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }

    case .move:
      let descriptor = FetchDescriptor<MoveTaskModel>(
        predicate: #Predicate<MoveTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }

    case .delete, .shallowDelete:
      let descriptor = FetchDescriptor<DeleteTaskModel>(
        predicate: #Predicate<DeleteTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }

    case .deleteBookmark:
      let descriptor = FetchDescriptor<DeleteBookmarkTaskModel>(
        predicate: #Predicate<DeleteBookmarkTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }

    case .setBookmark:
      let descriptor = FetchDescriptor<SetBookmarkTaskModel>(
        predicate: #Predicate<SetBookmarkTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }

    case .renameFolder:
      let descriptor = FetchDescriptor<RenameFolderTaskModel>(
        predicate: #Predicate<RenameFolderTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }

    case .uploadArtwork:
      let descriptor = FetchDescriptor<ArtworkUploadTaskModel>(
        predicate: #Predicate<ArtworkUploadTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }
    case .matchUuid:
      let descriptor = FetchDescriptor<MatchUuidsTaskModel>(
        predicate: #Predicate<MatchUuidsTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }
    case .externalResource:
      let descriptor = FetchDescriptor<UploadExternalResourceTaskModel>(
        predicate: #Predicate<UploadExternalResourceTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }
    case .externalResourceToDownload:
      let descriptor = FetchDescriptor<ExternalResourceToDownloadTaskModel>(
        predicate: #Predicate<ExternalResourceToDownloadTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }
    case .deleteExternalResource:
      let descriptor = FetchDescriptor<DeleteExternalResourceTaskModel>(
        predicate: #Predicate<DeleteExternalResourceTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }
    case .integrationServer:
      let descriptor = FetchDescriptor<IntegrationServerTaskModel>(
        predicate: #Predicate<IntegrationServerTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }
    case .externalUpdate:
      let descriptor = FetchDescriptor<ExternalUpdateTaskModel>(
        predicate: #Predicate<ExternalUpdateTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }
    case .uploadFile:
      let descriptor = FetchDescriptor<UploadFileTaskModel>(
        predicate: #Predicate<UploadFileTaskModel> { task in task.id == id }
      )
      if let task = try context.fetch(descriptor).first {
        context.delete(task)
      }
    }
  }


  // swiftlint:disable force_cast
  // One case per job type: it grows with each one
  // swiftlint:disable:next function_body_length
  public func createTaskModel(
    for jobType: SyncJobType,
    with parameters: [String: Any],
    in context: ModelContext
  ) {
    switch jobType {
    case .upload:
      context.insert(buildUploadTask(parameters))
    case .update:
      let task = UpdateTaskModel(
        id: parameters["id"] as! String,
        uuid: parameters["uuid"] as! String,
        relativePath: parameters["relativePath"] as! String,
        title: parameters["title"] as? String,
        details: parameters["details"] as? String,
        speed: parameters["speed"] as? Float,
        currentTime: parameters["currentTime"] as? Double,
        duration: parameters["duration"] as? Double,
        percentCompleted: parameters["percentCompleted"] as? Double,
        isFinished: parameters["isFinished"] as? Bool,
        orderRank: parameters["orderRank"] as? Int16,
        lastPlayDateTimestamp: parameters["lastPlayDateTimestamp"] as? Double,
        type: parameters["type"] as? Int16,
      )
      context.insert(task)

    case .move:
      let task = MoveTaskModel(
        id: parameters["id"] as! String,
        uuid: parameters["uuid"] as! String,
        relativePath: parameters["relativePath"] as! String,
        origin: parameters["origin"] as! String,
        destination: parameters["destination"] as! String,
      )
      context.insert(task)

    case .delete, .shallowDelete:
      let task = DeleteTaskModel(
        id: parameters["id"] as! String,
        uuid: parameters["uuid"] as! String,
        relativePath: parameters["relativePath"] as! String,
        jobType: SyncJobType(rawValue: parameters["jobType"] as! String)!,
      )
      context.insert(task)

    case .deleteBookmark:
      let task = DeleteBookmarkTaskModel(
        id: parameters["id"] as! String,
        uuid: parameters["uuid"] as! String,
        relativePath: parameters["relativePath"] as! String,
        time: parameters["time"] as! Double,
      )
      context.insert(task)

    case .setBookmark:
      let task = SetBookmarkTaskModel(
        id: parameters["id"] as! String,
        uuid: parameters["uuid"] as! String,
        relativePath: parameters["relativePath"] as! String,
        time: parameters["time"] as! Double,
        note: parameters["note"] as? String,
      )
      context.insert(task)

    case .renameFolder:
      let task = RenameFolderTaskModel(
        id: parameters["id"] as! String,
        uuid: parameters["uuid"] as! String,
        relativePath: parameters["relativePath"] as! String,
        name: parameters["name"] as! String,
      )
      context.insert(task)

    case .uploadArtwork:
      let task = ArtworkUploadTaskModel(
        id: parameters["id"] as! String,
        uuid: parameters["uuid"] as! String,
        relativePath: parameters["relativePath"] as! String,
      )
      context.insert(task)
    case .matchUuid:
      let task = MatchUuidsTaskModel(
        id: parameters["id"] as! String,
        uuids: parameters["uuids"] as! [String: String]
      )
      context.insert(task)
    case .externalResource:
      context.insert(buildUploadExternalResourceTask(parameters))
    case .externalResourceToDownload:
      let task = ExternalResourceToDownloadTaskModel(
        id: parameters["id"] as! String,
        // The producer types uuid as String? and only inserts it `if let` — match
        // storeTask's defensive read instead of trapping on a persisted absence
        uuid: parameters["uuid"] as? String ?? ""
      )
      context.insert(task)
    case .deleteExternalResource:
      context.insert(buildDeleteExternalResourceTask(parameters))
    case .integrationServer:
      context.insert(
        IntegrationServerTaskModel(
          id: parameters["id"] as! String,
          hostId: parameters["hostId"] as! String,
          providerName: parameters["providerName"] as! String
        )
      )
    case .externalUpdate:
      context.insert(buildExternalUpdateTask(parameters))
    case .uploadFile:
      let task = UploadFileTaskModel(
        id: parameters["id"] as! String,
        uuid: parameters["uuid"] as! String,
        filePath: parameters["filePath"] as! String
      )
      context.insert(task)
    }
  }

  private func buildExternalUpdateTask(_ parameters: [String: Any]) -> ExternalUpdateTaskModel {
    return ExternalUpdateTaskModel(
      id: parameters["id"] as! String,
      providerName: parameters["providerName"] as! String,
      providerId: parameters["providerId"] as! String,
      title: parameters["title"] as? String,
      details: parameters["details"] as? String,
      currentTime: parameters["currentTime"] as? Double,
      percentCompleted: parameters["percentCompleted"] as? Double,
      isFinished: parameters["isFinished"] as? Bool,
      lastPlayDateTimestamp: parameters["lastPlayDateTimestamp"] as? Double,
      hostId: parameters["hostId"] as? String,
    )
  }

  private func buildUploadExternalResourceTask(_ parameters: [String: Any]) -> UploadExternalResourceTaskModel {
    return UploadExternalResourceTaskModel(
      id: parameters["id"] as! String,
      uuid: parameters["uuid"] as! String,
      providerId: parameters["providerId"] as! String,
      providerName: parameters["providerName"] as! String,
      lastSyncedAt: parameters["lastSyncedAt"] as? Date,
      syncStatus: parameters["syncStatus"] as! String,
      processedFile: parameters["processedFile"] as! Bool,
      hostId: parameters["hostId"] as? String
    )
  }

  private func buildDeleteExternalResourceTask(_ parameters: [String: Any]) -> DeleteExternalResourceTaskModel {
    return DeleteExternalResourceTaskModel(
      id: parameters["id"] as! String,
      uuid: parameters["uuid"] as! String,
      relativePath: parameters["relativePath"] as! String,
      providerName: parameters["providerName"] as! String,
      providerId: parameters["providerId"] as! String
    )
  }

  private func buildUploadTask(_ parameters: [String: Any]) -> UploadTaskModel {
    return UploadTaskModel(
      id: parameters["id"] as! String,
      uuid: parameters["uuid"] as! String,
      relativePath: parameters["relativePath"] as! String,
      originalFileName: parameters["originalFileName"] as! String,
      title: parameters["title"] as! String,
      details: parameters["details"] as! String,
      speed: parameters["speed"] as? Float,
      currentTime: parameters["currentTime"] as! Double,
      duration: parameters["duration"] as! Double,
      percentCompleted: parameters["percentCompleted"] as! Double,
      isFinished: parameters["isFinished"] as! Bool,
      orderRank: parameters["orderRank"] as! Int,
      lastPlayDateTimestamp: parameters["lastPlayDateTimestamp"] as? Double,
      type: parameters["type"] as! Int16,
      provider: parameters["provider"] as? String
    )
  }

  // swiftlint:enable force_cast

  public func getTaskModel(
    with id: String,
    jobType: SyncJobType,
    in context: ModelContext
  ) -> (any DictionaryConvertible)? {
    do {
      switch jobType {
      case .upload:
        let descriptor = FetchDescriptor<UploadTaskModel>(
          predicate: #Predicate<UploadTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first

      case .update:
        let descriptor = FetchDescriptor<UpdateTaskModel>(
          predicate: #Predicate<UpdateTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first

      case .move:
        let descriptor = FetchDescriptor<MoveTaskModel>(
          predicate: #Predicate<MoveTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first

      case .delete, .shallowDelete:
        let descriptor = FetchDescriptor<DeleteTaskModel>(
          predicate: #Predicate<DeleteTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first

      case .deleteBookmark:
        let descriptor = FetchDescriptor<DeleteBookmarkTaskModel>(
          predicate: #Predicate<DeleteBookmarkTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first

      case .setBookmark:
        let descriptor = FetchDescriptor<SetBookmarkTaskModel>(
          predicate: #Predicate<SetBookmarkTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first

      case .renameFolder:
        let descriptor = FetchDescriptor<RenameFolderTaskModel>(
          predicate: #Predicate<RenameFolderTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first

      case .uploadArtwork:
        let descriptor = FetchDescriptor<ArtworkUploadTaskModel>(
          predicate: #Predicate<ArtworkUploadTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first
      case .matchUuid:
        let descriptor = FetchDescriptor<MatchUuidsTaskModel>(
          predicate: #Predicate<MatchUuidsTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first
      case .externalResource:
        let descriptor = FetchDescriptor<UploadExternalResourceTaskModel>(
          predicate: #Predicate<UploadExternalResourceTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first
      case .externalResourceToDownload:
        let descriptor = FetchDescriptor<ExternalResourceToDownloadTaskModel>(
          predicate: #Predicate<ExternalResourceToDownloadTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first
      case .deleteExternalResource:
        let descriptor = FetchDescriptor<DeleteExternalResourceTaskModel>(
          predicate: #Predicate<DeleteExternalResourceTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first
      case .integrationServer:
        let descriptor = FetchDescriptor<IntegrationServerTaskModel>(
          predicate: #Predicate<IntegrationServerTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first
      case .externalUpdate:
        let descriptor = FetchDescriptor<ExternalUpdateTaskModel>(
          predicate: #Predicate<ExternalUpdateTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first
      case .uploadFile:
        let descriptor = FetchDescriptor<UploadFileTaskModel>(
          predicate: #Predicate<UploadFileTaskModel> { task in task.id == id }
        )
        return try context.fetch(descriptor).first
      }
    } catch {
      return nil
    }
  }

  public func updateTaskModel(_ task: UpdateTaskModel, with parameters: [String: Any]) {
    if let title = parameters["title"] as? String { task.title = title }
    if let details = parameters["details"] as? String { task.details = details }
    // The scheduler boxes a Swift Float here (LibraryItem.speed) and an Any-boxed Float
    // fails `as? Double` — which silently dropped every COALESCED speed change (the
    // create paths read `as? Float` and were fine). NSNumber bridging accepts both.
    if let speed = parameters["speed"] as? NSNumber { task.speed = speed.doubleValue }
    if let currentTime = parameters["currentTime"] as? Double { task.currentTime = currentTime }
    if let duration = parameters["duration"] as? Double { task.duration = duration }
    if let percentCompleted = parameters["percentCompleted"] as? Double { task.percentCompleted = percentCompleted }
    if let isFinished = parameters["isFinished"] as? Bool { task.isFinished = isFinished }
    if let orderRank = parameters["orderRank"] as? Int16 { task.orderRank = orderRank }
    if let lastPlayDateTimestamp = parameters["lastPlayDateTimestamp"] as? Double {
      task.lastPlayDateTimestamp = lastPlayDateTimestamp
    }
    if let type = parameters["type"] as? Int16 { task.type = type }
  }
  
  /// Initialize both task counts from the database on startup
  private func initializeTasksCount() {
    let context = ModelContext(container)
    notifyTasksChanged(context: context)
  }
  
  public func updateExternalUpdateTaskModel(
    for task: ExternalUpdateTaskModel,
    with parameters: [String: Any],
    in context: ModelContext
  ) {
    if let title = parameters["title"] as? String { task.title = title }
    if let details = parameters["details"] as? String { task.details = details }
    if let currentTime = parameters["currentTime"] as? Double { task.currentTime = currentTime }
    if let percentCompleted = parameters["percentCompleted"] as? Double { task.percentCompleted = percentCompleted }
    if let isFinished = parameters["isFinished"] as? Bool { task.isFinished = isFinished }
    if let lastPlayDateTimestamp = parameters["lastPlayDateTimestamp"] as? Double {
      task.lastPlayDateTimestamp = lastPlayDateTimestamp
    }
    if let hostId = parameters["hostId"] as? String { task.hostId = hostId }
  }
}
