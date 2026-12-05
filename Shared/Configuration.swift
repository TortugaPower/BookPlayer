//
//  Configuration.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 5/17/21.
//  Copyright © 2021 BookPlayer LLC. All rights reserved.
//

import Foundation

public enum Configuration {
  enum Error: Swift.Error {
    case missingKey, invalidValue
  }

  static func value<T>(for key: String, bundle: Bundle = .main) throws -> T where T: LosslessStringConvertible {
    guard let object = bundle.object(forInfoDictionaryKey: key) else {
      throw Error.missingKey
    }

    switch object {
    case let value as T:
      return value
    case let string as String:
      guard let value = T(string) else { fallthrough }
      return value
    default:
      throw Error.invalidValue
    }
  }
}

public enum ConfigurationKeys: String, RawRepresentable {
  case bundleIdentifier = "BP_BUNDLE_IDENTIFIER"
  case sentryDSN = "BP_SENTRY_DSN"
  case revenueCat = "BP_REVENUECAT_KEY"
  case apiScheme = "BP_API_SCHEME"
  case apiDomain = "BP_API_DOMAIN"
  case apiPort = "BP_API_PORT"
  case hardcoverClientId = "BP_HARDCOVER_CLIENT_ID"
  case googleClientId = "BP_GOOGLE_CLIENT_ID"
}
