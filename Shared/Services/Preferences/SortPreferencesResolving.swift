//
//  SortPreferencesResolving.swift
//  BookPlayer
//
//  Protocol for the sticky-sort resolver. Reads/writes per-location
//  sort preferences via UserDefaults, with the App-Group suite as the
//  source of truth.
//

import Combine
import Foundation

/// Identifies a location within the library that can have a sticky-sort preference.
///
/// Three states, distinguished so callers can't accidentally route a placeholder-UUID
/// folder onto the library-root preference:
///
/// - `.libraryRoot`: the top-level library list. Maps to `library_sort:default`.
/// - `.folder(LibraryItemRef)`: a folder with a real UUID. Maps to `library_sort:<uuid>`.
/// - `.unresolved`: a folder whose UUID is still the placeholder (mid-migration / not synced).
///   Reads return `.custom`; writes are silent no-ops. Distinct from `.libraryRoot`
///   to prevent accidental mutation of the root preference.
public enum SortLocation: Equatable {
  case libraryRoot
  case folder(LibraryItemRef)
  case unresolved
}

/// Remembers the sort picked in each list of a media server. `list` names the list, on every device alike
public protocol MediaServerSortStoring: AnyObject {
  func mediaServerSort(forList list: String) -> String?
  func setMediaServerSort(_ sort: String, forList list: String)
}

/// Holds the account's list of media servers, one JSON text per server, on every device alike
public protocol MediaServerListStoring: AnyObject {
  var mediaServers: [String: String] { get }
  func setMediaServer(_ server: String, forKey key: String)
  /// Only here: the account isn't told
  func forgetMediaServer(forKey key: String)
  /// Fires once a pull is stored whole. A subscriber that acts on each entry as it comes could see half of one
  var pullCompleted: PassthroughSubject<Void, Never> { get }
}

/// Reads and writes sticky-sort preferences for a library location.
///
/// Each location is independent — there is no inheritance between the
/// library root and its folders. A location with no stored preference
/// resolves to `.custom`.
public protocol SortPreferencesResolving: AnyObject {
  /// Returns the effective sort for a location.
  ///
  /// - Returns: `.automatic(SortType)` if the location has a stored preference,
  ///   `.custom` otherwise (including for `.unresolved` placeholder-UUID folders).
  func effectiveSort(forLocation location: SortLocation) -> EffectiveSort

  /// Writes the sticky-sort preference for a location.
  ///
  /// No-op when the value matches the currently stored value (idempotent).
  /// Silent no-op for `.unresolved` placeholder-UUID folders.
  func setSort(_ value: EffectiveSort, forLocation location: SortLocation)

  /// Removes any stored override for the location, returning it to `.custom`.
  /// Silent no-op for `.unresolved` placeholder-UUID folders.
  func clearOverride(forLocation location: SortLocation)
}
