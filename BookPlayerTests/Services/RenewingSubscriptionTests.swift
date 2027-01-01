//
//  RenewingSubscriptionTests.swift
//  BookPlayerTests
//
//  Copyright © 2026 BookPlayer LLC. All rights reserved.
//

@testable import BookPlayer
import RevenueCat
import XCTest

/// Who is told, before deleting their account, that the store goes on charging. Each subscription as RevenueCat sends it
final class RenewingSubscriptionTests: XCTestCase {
  private let past = "2026-01-01T00:00:00Z"

  func testOnlyASubscriptionThatWillBeChargedAgainRenews() throws {
    let cases: [(name: String, changes: [String: Any], renews: Bool)] = [
      ("renewing", [:], true),
      ("on a trial", ["period_type": "trial"], true),
      ("bought on Android", ["store": "play_store"], true),
      ("its last payment failed", ["billing_issues_detected_at": past], true),
      (
        "its last payment failed, in the store's grace period",
        ["billing_issues_detected_at": past, "expires_date": past, "grace_period_expires_date": "2099-01-01T00:00:00Z"], true
      ),
      (
        "its last payment failed, and the grace period is over",
        ["billing_issues_detected_at": past, "expires_date": past, "grace_period_expires_date": past], false
      ),
      (
        "its last payment failed, then cancelled",
        ["billing_issues_detected_at": past, "unsubscribe_detected_at": past], false
      ),
      ("cancelled, until the period ends", ["unsubscribe_detected_at": past], false),
      ("over", ["expires_date": past], false),
      ("a gift", ["store": "promotional"], false),
      ("a lifetime plan", ["expires_date": NSNull()], false),
      ("prepaid", ["period_type": "prepaid"], false),
    ]

    for (name, changes, renews) in cases {
      XCTAssertEqual(try customer(["pro_yearly": subscription(changes)]).hasRenewingSubscription, renews, name)
    }
    XCTAssertFalse(try customer([:]).hasRenewingSubscription)
    XCTAssertTrue(
      try customer(["old": subscription(["expires_date": past]), "lite_monthly": subscription()]).hasRenewingSubscription
    )
  }

  private func subscription(_ changes: [String: Any] = [:]) -> [String: Any] {
    [
      "purchase_date": past, "original_purchase_date": past, "expires_date": "2099-01-01T00:00:00Z",
      "store": "app_store", "period_type": "normal", "ownership_type": "PURCHASED", "is_sandbox": false,
    ].merging(changes) { $1 }
  }

  private func customer(_ subscriptions: [String: Any]) throws -> CustomerInfo {
    let json: [String: Any] = [
      "request_date": "2027-01-01T00:00:00Z",
      "subscriber": ["original_app_user_id": "user", "first_seen": past, "subscriptions": subscriptions],
    ]
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(CustomerInfo.self, from: JSONSerialization.data(withJSONObject: json))
  }
}
