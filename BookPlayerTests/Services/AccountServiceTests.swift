//
//  AccountServiceTests.swift
//  BookPlayerTests
//
//  Created by gianni.carlo on 23/4/22.
//  Copyright © 2022 BookPlayer LLC. All rights reserved.
//

import Foundation

@testable import BookPlayer
@testable import BookPlayerKit
import Combine
import XCTest

/// Main actor: the tests use the main-queue view context (see LibraryServiceTests).
@MainActor
class AccountServiceTests: XCTestCase {
  var sut: AccountService!
  var mockKeychain: KeychainServiceProtocol!

  override func setUp() {
    DataTestUtils.clearFolderContents(url: DataManager.getProcessedFolderURL())
    let dataManager = DataManager(coreDataStack: CoreDataStack(testPath: "/dev/null"))
    self.mockKeychain = KeychainServiceMock()
    self.sut = AccountService()
    self.sut.setup(
      dataManager: dataManager,
      client: NetworkClientMock(mockedResponse: Empty()),
      keychain: self.mockKeychain
    )
    self.sut.dataManager.saveContext()
  }

  func testUpdateAccount() {
    self.sut.updateAccount(
      id: "1",
      email: "test@email.com",
      donationMade: true,
      hasSubscription: true
    )

    let storedAccount = sut.getAccount()
    XCTAssert(storedAccount?.id == "1")
    XCTAssert(storedAccount?.email == "test@email.com")
    XCTAssert(storedAccount?.donationMade == true)
    XCTAssert(storedAccount?.hasSubscription == true)
  }

  func testGetId() {
    self.sut.updateAccount(id: "2")
    XCTAssert(self.sut.getAccountId() == "2")
  }

  // MARK: - Missing session (an account moved to a new phone without its Keychain token)

  func testMissingSession_signedOut_isNotMissing() {
    XCTAssertFalse(sut.hasMissingSession())
  }

  func testMissingSession_signedInWithToken_isNotMissing() throws {
    sut.updateAccount(id: "1")
    try mockKeychain.set("jwt", key: .token)

    XCTAssertFalse(sut.hasMissingSession())
  }

  func testMissingSession_signedInWithoutToken_isMissing() {
    sut.updateAccount(id: "1")

    XCTAssertTrue(sut.hasMissingSession())
  }

  func testMissingSession_emptyToken_isMissing() throws {
    sut.updateAccount(id: "1")
    try mockKeychain.set("", key: .token)

    XCTAssertTrue(sut.hasMissingSession())
  }

  func testMissingSession_unreadableKeychain_isNotMissing() {
    // Before the first unlock the Keychain refuses to hand items over: that isn't a lost token
    let dataManager = DataManager(coreDataStack: CoreDataStack(testPath: "/dev/null"))
    let service = AccountService()
    service.setup(
      dataManager: dataManager,
      client: NetworkClientMock(mockedResponse: Empty()),
      keychain: UnreadableKeychain()
    )
    service.updateAccount(id: "1")

    XCTAssertFalse(service.hasMissingSession())
  }

  // MARK: - Signing in to another account than the one this device holds

  func testSwitchingAccount_sameEmailInAnyCase_isNotASwitch() {
    sut.updateAccount(id: "1", email: "Reader@Example.com")

    XCTAssertFalse(sut.isSwitchingAccount(toEmail: " reader@example.com "))
  }

  func testSwitchingAccount_anotherEmail_isASwitch() {
    sut.updateAccount(id: "1", email: "reader@example.com")

    XCTAssertTrue(sut.isSwitchingAccount(toEmail: "someone.else@example.com"))
  }

  func testSwitchingAccount_signedOut_isNotASwitch() {
    // Logout blanks the id and email: a normal sign-in replaces nothing
    XCTAssertFalse(sut.isSwitchingAccount(toEmail: "reader@example.com"))
  }

  func testSwitchingAccount_storedAccountWithoutEmail_isNotASwitch() {
    sut.updateAccount(id: "1", email: "")

    XCTAssertFalse(sut.isSwitchingAccount(toEmail: "reader@example.com"))
  }

  func testEndPreviousAccount_onASwitch_logsOutAndWaitsForTheTeardown() async {
    sut.updateAccount(id: "1", email: "reader@example.com")
    let loggedOut = expectation(forNotification: .logout, object: nil)
    var tornDown = false
    sut.accountSwitchTeardown = { tornDown = true }

    await sut.endPreviousAccount(ifSwitchingTo: "someone.else@example.com")

    await fulfillment(of: [loggedOut], timeout: 1)
    XCTAssertTrue(tornDown)
  }

  func testEndPreviousAccount_sameAccount_keepsEverything() async {
    sut.updateAccount(id: "1", email: "reader@example.com")
    let loggedOut = expectation(forNotification: .logout, object: nil)
    loggedOut.isInverted = true
    var tornDown = false
    sut.accountSwitchTeardown = { tornDown = true }

    await sut.endPreviousAccount(ifSwitchingTo: "reader@example.com")

    await fulfillment(of: [loggedOut], timeout: 0.2)
    XCTAssertFalse(tornDown)
  }

  func testMissingSession_afterContinuingWithoutAccount_isNotMissing() throws {
    sut.updateAccount(id: "1")
    XCTAssertTrue(sut.hasMissingSession())

    try sut.logout()

    XCTAssertFalse(sut.hasMissingSession())
  }

  func testLogout() throws {
    self.sut.updateAccount(
      id: "1",
      email: "test@email.com",
      donationMade: true,
      hasSubscription: true
    )

    try self.sut.logout()

    XCTAssert(try mockKeychain.get(.token) == nil)
    let account = self.sut.getAccount()
    XCTAssert(account?.donationMade == true)
    XCTAssert(account?.hasSubscription == false)
    XCTAssert(account?.id.isEmpty == true)
    XCTAssert(account?.email.isEmpty == true)
  }

  func testDeleteAccoount() async throws {
    let dataManager = DataManager(coreDataStack: CoreDataStack(testPath: "/dev/null"))
    let mockResponse = DeleteResponse(message: "success")
    let keychainMock = KeychainServiceMock()

    self.sut = AccountService()
    self.sut.setup(
      dataManager: dataManager,
      client: NetworkClientMock(mockedResponse: mockResponse),
      keychain: keychainMock
    )

    XCTAssert(self.sut.hasAccount() == true)
    let result = try await self.sut.deleteAccount()
    XCTAssert(result == "success")
    XCTAssert(self.sut.hasAccount() == true)
    XCTAssert(self.sut.getAccount()?.hasSubscription == false)
    XCTAssert(try keychainMock.get(.token) == nil)
  }
}

// MARK: - Streaming access

/// Media-server streaming is granted to anyone who has EVER paid, so the rule has to answer
/// correctly for a history rather than for the current subscription.
final class StreamingAccessTests: XCTestCase {
  func testAnUnrefundedSubscriptionCounts() {
    XCTAssertTrue(AccountService.hasUnrefundedSubscription(refundDates: [nil]))
  }

  func testARefundOnlyHistoryDoesNot() {
    XCTAssertFalse(AccountService.hasUnrefundedSubscription(refundDates: [Date()]))
  }

  /// The reason this reads the whole dictionary instead of `getSubscriptionInfo(from:)`, which
  /// breaks on the first `PricingOption` match: a refunded pro alongside a legitimately lapsed
  /// lite must still grant access, whichever one the enum happens to list first.
  func testARefundAlongsideAGenuineSubscriptionStillCounts() {
    XCTAssertTrue(AccountService.hasUnrefundedSubscription(refundDates: [Date(), nil]))
    XCTAssertTrue(AccountService.hasUnrefundedSubscription(refundDates: [nil, Date()]))
  }

  func testNoPurchaseHistoryDoesNot() {
    XCTAssertFalse(AccountService.hasUnrefundedSubscription(refundDates: []))
  }

  // MARK: composing the rule

  func testEitherPaidClauseGrantsAccessWhenSignedIn() {
    XCTAssertTrue(
      AccountService.resolveStreamingAccess(isSignedIn: true, hasPlusAccess: true, hasEverSubscribed: false)
    )
    XCTAssertTrue(
      AccountService.resolveStreamingAccess(isSignedIn: true, hasPlusAccess: false, hasEverSubscribed: true)
    )
  }

  /// The case that prompted the sign-in clause: `donationMade` deliberately outlives logout,
  /// so a past tipper who signs out still satisfies `hasPlusAccess()` — and used to keep
  /// streaming with no account at all.
  func testPayingIsNotEnoughWhileSignedOut() {
    XCTAssertFalse(
      AccountService.resolveStreamingAccess(isSignedIn: false, hasPlusAccess: true, hasEverSubscribed: false),
      "a tip that survived logout must not reopen streaming"
    )
    XCTAssertFalse(
      AccountService.resolveStreamingAccess(isSignedIn: false, hasPlusAccess: false, hasEverSubscribed: true)
    )
  }

  /// Signing in is necessary, not sufficient — streaming is still something you have to buy.
  func testSigningInAloneDeniesAccess() {
    XCTAssertFalse(
      AccountService.resolveStreamingAccess(isSignedIn: true, hasPlusAccess: false, hasEverSubscribed: false)
    )
  }

  func testNothingPaidAndSignedOutDeniesAccess() {
    XCTAssertFalse(
      AccountService.resolveStreamingAccess(isSignedIn: false, hasPlusAccess: false, hasEverSubscribed: false)
    )
  }
}

/// A Keychain that can't be read, as before the device's first unlock (errSecInteractionNotAllowed)
private final class UnreadableKeychain: KeychainServiceProtocol, @unchecked Sendable {
  var valueUpdatedPublisher = PassthroughSubject<KeychainUpdateValue, Never>()

  private var error: Error { NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed)) }

  func set(_ value: String, key: KeychainKeys) throws { throw error }
  func set<T: Encodable>(_ value: T, key: KeychainKeys) throws { throw error }
  func get(_ key: KeychainKeys) throws -> String? { throw error }
  func get<T: Decodable>(_ key: KeychainKeys) throws -> T? { throw error }
  func remove(_ key: KeychainKeys) throws { throw error }
}
