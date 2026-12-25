//
//  SwiftDataModels+Extensions.swift
//  BookPlayer
//
//  Created by Gianni Carlo on [Current Date].
//  Copyright © 2024 BookPlayer LLC. All rights reserved.
//

import Foundation
import SwiftData

// MARK: - Dictionary Conversion Protocol

public protocol DictionaryConvertible {
  func toDictionaryPayload() -> [String: Any]
}

// MARK: - Extensions for SwiftData Models

extension UploadTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    var dict: [String: Any] = [
      "id": id,
      "relativePath": relativePath,
      "originalFileName": originalFileName,
      "title": title,
      "details": details,
      "currentTime": currentTime,
      "duration": duration,
      "percentCompleted": percentCompleted,
      "isFinished": isFinished,
      "orderRank": orderRank,
      "type": type,
    ]
    
    if Constants.isRealUuid(uuid) {
      dict["uuid"] = uuid
    }

    // Handle optional values and sanitize infinite values
    if let speed = speed, speed.isFinite {
      dict["speed"] = speed
    }

    if let lastPlayDateTimestamp = lastPlayDateTimestamp, lastPlayDateTimestamp.isFinite {
      dict["lastPlayDateTimestamp"] = lastPlayDateTimestamp
    }

    /// Media-server books upload no file from this job's answer: it goes up once
    /// downloaded, through the `externalResourceToDownload` job — see
    /// `SyncQueueService.handleFinishedOperation`
    if let provider {
      dict["provider"] = provider
    }

    return dict
  }
}

extension UpdateTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    var dict: [String: Any] = [
      "id": id,
      "relativePath": relativePath,
    ]

    if Constants.isRealUuid(uuid) {
      dict["uuid"] = uuid
    }
    
    if let title = title { dict["title"] = title }
    if let details = details { dict["details"] = details }
    if let speed = speed, speed.isFinite { dict["speed"] = speed }
    if let currentTime = currentTime { dict["currentTime"] = currentTime }
    if let duration = duration { dict["duration"] = duration }
    if let percentCompleted = percentCompleted { dict["percentCompleted"] = percentCompleted }
    if let isFinished = isFinished { dict["isFinished"] = isFinished }
    if let orderRank = orderRank { dict["orderRank"] = orderRank }
    if let lastPlayDateTimestamp = lastPlayDateTimestamp, lastPlayDateTimestamp.isFinite {
      dict["lastPlayDateTimestamp"] = lastPlayDateTimestamp
    }
    if let type = type { dict["type"] = type }
    return dict
  }
}

extension MoveTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    var dict: [String: Any] = [
      "id": id,
      "relativePath": relativePath,
      "origin": origin,
      "destination": destination,
    ]
    if Constants.isRealUuid(uuid) {
      dict["uuid"] = uuid
    }
    return dict
  }
}

extension DeleteTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    var dict: [String: Any] = [
      "id": id,
      "jobType": jobType.rawValue,
      "relativePath": relativePath,
    ]
    if Constants.isRealUuid(uuid) {
      dict["uuid"] = uuid
    }
    return dict
  }
}

extension DeleteBookmarkTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    var dict: [String: Any] = [
      "id": id,
      "time": time,
      "relativePath": relativePath,
    ]
    if Constants.isRealUuid(uuid) {
      dict["uuid"] = uuid
    }
    return dict
  }
}

extension SetBookmarkTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    var dict: [String: Any] = [
      "id": id,
      "relativePath": relativePath,
      "time": time
    ]

    if Constants.isRealUuid(uuid) {
      dict["uuid"] = uuid
    }

    if let note = note {
      dict["note"] = note
    }

    return dict
  }
}

extension RenameFolderTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    var dict: [String: Any] = [
      "id": id,
      "name": name,
      "relativePath": relativePath,
    ]
    if Constants.isRealUuid(uuid) {
      dict["uuid"] = uuid
    }
    return dict
  }
}

extension ArtworkUploadTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    var dict: [String: Any] = [
      "id": id,
      "relativePath": relativePath,
    ]
    if Constants.isRealUuid(uuid) {
      dict["uuid"] = uuid
    }
    return dict
  }
}

extension MatchUuidsTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    return [
      "id": id,
      "uuids": uuids
    ]
  }
}

extension UploadExternalResourceTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    var dictionary: [String: Any] = [
      "id": id,
      "uuid": uuid,
      "providerId": providerId,
      "providerName": providerName,
      "processedFile": processedFile,
      "syncStatus": syncStatus,
    ]
    // A raw Date is NOT a valid JSONSerialization object — including it crashes the upload
    // with an uncatchable NSInvalidArgumentException. Epoch seconds travel instead; nil is
    // simply omitted (the server owns the authoritative lastSyncedAt anyway).
    if let lastSyncedAt {
      dictionary["lastSyncedAt"] = lastSyncedAt.timeIntervalSince1970
    }
    if let hostId {
      dictionary["hostId"] = hostId
    }
    return dictionary
  }
}

extension ExternalResourceToDownloadTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    return [
      "id": id,
      "uuid": uuid,
    ]
  }
}

extension DeleteExternalResourceTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    return [
      "id": id,
      "uuid": uuid,
      "relativePath": relativePath,
      "providerName": providerName,
      "providerId": providerId
    ]
  }
}

extension IntegrationServerTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    return [
      "id": id,
      "hostId": hostId,
      "providerName": providerName
    ]
  }
}

extension ExternalUpdateTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    var dictionary: [String: Any] = [
      "id": id,
      "providerId": providerId,
      "providerName": providerName
    ]

    if let hostId {
      dictionary["hostId"] = hostId
    }
    
    if let title {
      dictionary["title"] = title
    }
    
    if let details {
      dictionary["details"] = details
    }
    
    if let currentTime {
      dictionary["currentTime"] = currentTime
    }
    
    if let percentCompleted {
      dictionary["percentCompleted"] = percentCompleted
    }
    
    if let isFinished {
      dictionary["isFinished"] = isFinished
    }
    
    if let lastPlayDateTimestamp {
      dictionary["lastPlayDateTimestamp"] = lastPlayDateTimestamp
    }
    
    return dictionary
  }
}

extension UploadFileTaskModel: DictionaryConvertible {
  public func toDictionaryPayload() -> [String: Any] {
    var dictionary: [String: Any] = [
      "id": id,
      "uuid": uuid,
      "filePath": filePath,
      "partSize": partSize,
      "fileSize": fileSize,
      "restartCount": restartCount,
    ]

    if let uploadId {
      dictionary["uploadId"] = uploadId
    }

    return dictionary
  }
}
