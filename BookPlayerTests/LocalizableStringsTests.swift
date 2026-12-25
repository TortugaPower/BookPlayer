//
//  LocalizableStringsTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

import XCTest

final class LocalizableStringsTests: XCTestCase {
  /// A translation with `%@` where the app passes a number crashes `String(format:)`: it reads the number as an
  /// object's address. "Queued sync tasks (%d)" was translated that way in Norwegian, Greek and Catalan, and the
  /// Profile tab crashed.
  func testTranslationsDoNotReadNumbersAsObjects() throws {
    let base = try strings(for: "Base")
    let languages = Bundle.main.localizations.filter { $0 != "Base" }
    XCTAssertFalse(languages.isEmpty)

    for language in languages {
      let translations = try strings(for: language)

      for (key, original) in base {
        guard let translation = translations[key] else { continue }
        let translatedTypes = argumentTypes(in: translation)

        for (position, type) in argumentTypes(in: original) where type != "@" {
          XCTAssertNotEqual(translatedTypes[position], "@", "\(language): \"\(key)\" = \"\(translation)\"")
        }
      }
    }
  }

  private func strings(for language: String) throws -> [String: String] {
    let url = try XCTUnwrap(
      Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: language)
    )
    return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
  }

  /// The type each argument is read as, by position: "%1$d of %@" is [1: "d", 2: "@"]
  private func argumentTypes(in format: String) -> [Int: String] {
    var types = [Int: String]()
    var nextPosition = 1

    for match in format.matches(of: /%(?:(\d+)\$)?[-+ #0-9.]*(?:hh|h|ll|l|q|z)?([a-zA-Z@%])/) where match.2 != "%" {
      if let position = match.1.flatMap({ Int($0) }) {
        types[position] = String(match.2)
      } else {
        types[nextPosition] = String(match.2)
        nextPosition += 1
      }
    }

    return types
  }
}
