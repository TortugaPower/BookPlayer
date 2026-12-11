//
//  BookPlayerError.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 30/11/21.
//  Copyright © 2021 BookPlayer LLC. All rights reserved.
//

import Foundation

public enum BookPlayerError: Error {
  case runtimeError(String)
  case networkError(String)
  /// A 4xx carrying a machine-readable `error` code: the request can never succeed as sent
  case networkErrorWithCode(message: String, code: String, status: Int)
  /// A 404 whose body isn't the API's JSON error: the route itself doesn't exist on this
  /// server (an API deployed before the feature). Callers that can live without the route
  /// treat it as "nothing there"; everyone else retries, as they did a body that didn't decode
  case routeNotFound
  case cancelledTask
  case emptyResponse
}

extension BookPlayerError: LocalizedError {
  public var errorDescription: String? {
    switch self {
    case .runtimeError(let string):
      return string
    case .emptyResponse:
      return "Empty network response"
    case .networkError(let message):
      return message
    case .networkErrorWithCode(let message, _, _):
      return message
    case .routeNotFound:
      return "Not found"
    case .cancelledTask:
      return "Concurrent task was cancelled"
    }
  }
}
