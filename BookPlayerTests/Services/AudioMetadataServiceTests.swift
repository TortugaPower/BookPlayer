//
//  AudioMetadataServiceTests.swift
//  BookPlayerTests
//
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import AVFoundation
@testable import BookPlayer
@testable import BookPlayerKit
import XCTest

final class AudioMetadataServiceTests: XCTestCase {
  var sut: AudioMetadataService!

  override func setUp() {
    super.setUp()
    sut = AudioMetadataService()
  }

  private func fixtureURL(_ name: String, _ ext: String) throws -> URL {
    let url = Bundle(for: Self.self).url(forResource: name, withExtension: ext)
    return try XCTUnwrap(url, "Missing fixture \(name).\(ext)")
  }

  // MARK: - extractMetadata (native-first, with manual fallbacks)

  func testExtractMetadata_wellFormedM4B_returnsChaptersViaNative() async throws {
    let url = try fixtureURL("m4b_WELLFORMED", "m4b")
    let metadata = await sut.extractMetadata(from: url)
    XCTAssertEqual(metadata?.chapters?.count, 4)
    XCTAssertEqual(metadata?.chapters?.first?.title, "Chapter One – Intro")
  }

  func testExtractMetadata_mp3WithCTOC_returnsChaptersViaNative() async throws {
    let url = try fixtureURL("mp3_WITH_toc", "mp3")
    let metadata = await sut.extractMetadata(from: url)
    XCTAssertEqual(metadata?.chapters?.count, 4)
  }

  func testExtractMetadata_malformedM4B_recoversViaQuickTimeFallback() async throws {
    // AVFoundation reports no chapters for this file; extractMetadata must fall through to the
    // manual QuickTime text-track parser.
    let url = try fixtureURL("m4b_MALFORMED", "m4b")
    let metadata = await sut.extractMetadata(from: url)
    XCTAssertEqual(metadata?.chapters?.count, 4)
  }

  func testExtractMetadata_mp3WithoutCTOC_recoversViaID3Fallback() async throws {
    // No CTOC frame, so AVFoundation exposes nothing; the ID3 CHAP parser recovers them.
    let url = try fixtureURL("mp3_NO_toc_v23", "mp3")
    let metadata = await sut.extractMetadata(from: url)
    XCTAssertEqual(metadata?.chapters?.count, 4)
  }

  func testExtractMetadata_noChapters_returnsNilChapters() async throws {
    let url = try fixtureURL("mp3_NO_chapters", "mp3")
    let metadata = await sut.extractMetadata(from: url)
    XCTAssertNil(metadata?.chapters)
  }

  // MARK: - extractManualChapters (bypasses AVFoundation native)

  func testExtractManualChapters_malformedM4B() async throws {
    let url = try fixtureURL("m4b_MALFORMED", "m4b")
    let chapters = await sut.extractManualChapters(from: url)
    XCTAssertEqual(chapters?.count, 4)
  }

  func testExtractManualChapters_mp3NoCTOC_v23() async throws {
    let url = try fixtureURL("mp3_NO_toc_v23", "mp3")
    let chapters = await sut.extractManualChapters(from: url)
    XCTAssertEqual(chapters?.count, 4)
  }

  func testExtractManualChapters_mp3NoCTOC_v24() async throws {
    let url = try fixtureURL("mp3_NO_toc_v24", "mp3")
    let chapters = await sut.extractManualChapters(from: url)
    XCTAssertEqual(chapters?.count, 4)
  }

  func testExtractManualChapters_wellFormedM4B_isChronologicalAndTitled() async throws {
    let url = try fixtureURL("m4b_WELLFORMED", "m4b")
    let parsed = await sut.extractManualChapters(from: url)
    let chapters = try XCTUnwrap(parsed)
    XCTAssertEqual(chapters.count, 4)
    XCTAssertEqual(chapters.map(\.start), chapters.map(\.start).sorted())
    XCTAssertFalse(chapters.contains { $0.title.isEmpty })
  }

  func testExtractManualChapters_noChapters_returnsNil() async throws {
    let url = try fixtureURL("mp3_NO_chapters", "mp3")
    let chapters = await sut.extractManualChapters(from: url)
    XCTAssertNil(chapters)
  }

  // MARK: - Nero chapters (GH #1710)

  // Both fixtures are 60 s files that ffmpeg gave 14 chapters, 4 s apart (the last one 8 s),
  // from an ffmetadata file listing them alphabetically: Intro, Prologue, Chapter 1, 10, 11,
  // 12, 2, …, 9. ffmpeg's QuickTime chapter track then has "Chapter 1" spanning 36 s and a run
  // of zero-length chapters, while its Nero list keeps each start. NERO_only is the same file
  // with the track's `chap` reference renamed, so only the Nero list is left.

  private let sortedNeroTitles = ["Intro", "Prologue"] + (1...12).map { "Chapter \($0)" }

  private func assertNeroChapters(_ chapters: [ChapterMetadata]?, file: StaticString = #filePath, line: UInt = #line) throws {
    let chapters = try XCTUnwrap(chapters, file: file, line: line)
    XCTAssertEqual(chapters.map(\.title), sortedNeroTitles, file: file, line: line)
    assertTimes(chapters.map(\.start), (0..<14).map { TimeInterval($0 * 4) }, file: file, line: line)
    XCTAssertEqual(chapters.map(\.index), Array(1...14), file: file, line: line)
    XCTAssertEqual(chapters.last?.duration ?? 0, 8, accuracy: 0.1, file: file, line: line)
    XCTAssertFalse(AudioMetadataService.hasEmptyChapters(chapters), file: file, line: line)
  }

  func testExtractMetadata_brokenQuickTimeTrack_usesNeroChapters() async throws {
    let url = try fixtureURL("m4b_NERO_unsorted", "m4b")
    let metadata = await sut.extractMetadata(from: url)
    try assertNeroChapters(metadata?.chapters)
  }

  func testExtractManualChapters_brokenQuickTimeTrack_usesNeroChapters() async throws {
    let url = try fixtureURL("m4b_NERO_unsorted", "m4b")
    let chapters = await sut.extractManualChapters(from: url)
    try assertNeroChapters(chapters)
  }

  func testExtractMetadata_neroOnly_readsNeroChapters() async throws {
    let url = try fixtureURL("m4b_NERO_only", "m4b")
    let metadata = await sut.extractMetadata(from: url)
    try assertNeroChapters(metadata?.chapters)
  }

  func testPreferredChapters_keepsAHealthyTrackWithoutReadingNero() {
    let track = [
      ChapterMetadata(title: "One", start: 0, duration: 10, index: 1),
      ChapterMetadata(title: "Two", start: 10, duration: 10, index: 2)
    ]
    let chosen = AudioMetadataService.preferredChapters(track: track) {
      XCTFail("A healthy track shouldn't read the Nero list")
      return nil
    }
    XCTAssertEqual(chosen, track)
  }

  func testPreferredChapters_keepsABrokenTrackWhenNeroIsBrokenToo() {
    let track = [
      ChapterMetadata(title: "One", start: 0, duration: 0, index: 1),
      ChapterMetadata(title: "Two", start: 0, duration: 20, index: 2)
    ]
    let nero = [
      ChapterMetadata(title: "A", start: 0, duration: 0, index: 1),
      ChapterMetadata(title: "B", start: 0, duration: 20, index: 2)
    ]
    XCTAssertEqual(AudioMetadataService.preferredChapters(track: track) { nero }, track)
  }
}

private func assertTimes(
  _ actual: [TimeInterval],
  _ expected: [TimeInterval],
  accuracy: TimeInterval = 0.01,
  file: StaticString = #filePath,
  line: UInt = #line
) {
  XCTAssertEqual(actual.count, expected.count, "count", file: file, line: line)
  for (lhs, rhs) in zip(actual, expected) {
    XCTAssertEqual(lhs, rhs, accuracy: accuracy, file: file, line: line)
  }
}
