//
//  SchemaV4SyncTasksModels.swift
//  BookPlayer
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import Foundation
import SwiftData

// MARK: - Schema V4

/// V3 plus `IntegrationServerTaskModel`: keeping a connected media server on the BookPlayer
/// API. Every V3 model is unchanged and reused as is, so V3 → V4 is a lightweight stage that
/// only adds the new entity.
public enum SchemaV4: VersionedSchema {
  public static var versionIdentifier = Schema.Version(4, 0, 0)

  public static var models: [any PersistentModel.Type] {
    SchemaV3.models + [IntegrationServerTaskModel.self]
  }

  /// Sends what this device has saved for one media server to the API, or removes it there
  /// when nothing is left under the host: decided when the task runs
  /// (`IntegrationServerSync.request`), so it carries no server details, and never a secret.
  @Model
  public class IntegrationServerTaskModel {
    @Attribute(.unique) public var id: String
    /// `IntegrationHostIdentifiable.stableHostId`
    public var hostId: String
    /// `ExternalResource.ProviderName`'s raw value
    public var providerName: String

    public init(id: String, hostId: String, providerName: String) {
      self.id = id
      self.hostId = hostId
      self.providerName = providerName
    }
  }
}
