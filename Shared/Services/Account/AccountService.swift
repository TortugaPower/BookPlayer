//
//  AccountService.swift
//  BookPlayer
//
//  Created by gianni.carlo on 10/4/22.
//  Copyright © 2022 BookPlayer LLC. All rights reserved.
//

import CoreData
import Foundation
import RevenueCat

public enum AccountError: Error {
  /// RevenueCat can't find the products
  case emptyProducts
  /// RevenueCat didn't find an active subscription
  case inactiveSubscription
  /// iOS apps running on MacOS can't show subscription management
  case managementUnavailable
  /// Sign in with Apple didn't return identityToken
  case missingToken
  /// In-app purchases are disabled in TestFlight builds
  case testFlightPurchasesDisabled
}

public enum SecondOnboardingError: Error {
  case notApplicable
}

public enum AccessLevel: String, CaseIterable, Identifiable {
  case free, plus, lite, pro

  public var id: String { rawValue }
}

extension AccountError: LocalizedError {
  public var errorDescription: String? {
    switch self {
    case .emptyProducts:
      return "Empty products!"
    case .managementUnavailable:
      return
        "Subscription Management is not available for iOS apps running on Macs, please go to the App Store app to manage your existing subscriptions."
    case .missingToken:
      return "Identity token not available. Please sign in again."
    case .inactiveSubscription:
      return
        "We couldn't find an active subscription for your account. If you believe this is an error, please contact us at support@bookplayer.app"
    case .testFlightPurchasesDisabled:
      return "In-app purchases are disabled in TestFlight builds. Please download the app from the App Store for donations or new subscriptions."
    }
  }
}

public protocol AccountServiceProtocol {
  func getAccountId() -> String?
  func getAnonymousId() -> String?
  func getAccount() -> Account?
  func hasAccount() -> Bool
  /// Signed in, with no session token in the Keychain. The account lives in the App Group's
  /// Core Data store and moves to a new phone with the app's data, while the token, a Keychain
  /// item, can stay behind: every request to the server then fails. Tokens don't expire, so a
  /// token that's there is a working one. A Keychain that can't be read yet (before the
  /// first unlock) doesn't count as missing.
  func hasMissingSession() -> Bool
  func hasSyncEnabled() -> Bool
  func hasPlusAccess() -> Bool
  /// Whether the user holds, or ever held, a subscription they did not get refunded.
  func hasEverSubscribed() -> Bool

  @discardableResult
  func createAccount(donationMade: Bool) -> Account

  func updateAccount(from customerInfo: CustomerInfo)

  func updateAccount(
    id: String?,
    email: String?,
    donationMade: Bool?,
    hasSubscription: Bool?
  )

  func getHardcodedSubscriptionOptions() -> [PricingModel]
  func getSubscriptionOptions() async throws -> [PricingModel]
  func getAccessLevel() -> AccessLevel
  
  func subscribe(option: PricingModel) async throws -> Bool
  func restorePurchases() async throws -> CustomerInfo

  @MainActor func login(with token: String) async throws -> Account?
  /// Load up stored user into RevenueCat's SDK to start listening to events
  /// - Parameter delegate: Delegate that will handle any changes to the customer info
  func loginIfUserExists(delegate: PurchasesDelegate)

  func logout() throws
  @MainActor func deleteAccount() async throws -> String

  @MainActor func handlePasskeyLogin(response: PasskeyLoginResponse) async throws

  /// Handle credentials transferred from iPhone to Watch
  @MainActor func loginWithTransferredCredentials(
    token: String,
    accountId: String,
    email: String,
    hasSubscription: Bool,
    donationMade: Bool
  ) async throws -> Account?

  func getSecondOnboarding<T: Decodable>() async throws -> T
}

@Observable
public final class AccountService: AccountServiceProtocol {
  let monthlyLiteSubscriptionId = "com.tortugapower.audiobookplayer.subscription.lite"
  let yearlyLiteSubscriptionId = "com.tortugapower.audiobookplayer.subscription.lite.yearly"
  let monthlySubscriptionId = "com.tortugapower.audiobookplayer.subscription.pro"
  let yearlySubscriptionId = "com.tortugapower.audiobookplayer.subscription.pro.yearly"
  var dataManager: DataManager!
  var client: NetworkClientProtocol!
  var keychain: KeychainServiceProtocol!
  public var account: SimpleAccount!
  private var provider: NetworkProvider<AccountAPI>!

  public var accessLevel: AccessLevel!

  /// Awaited when a sign-in lands on another account than the one this device holds, once
  /// `.logout` is posted and before the new token is stored: what's queued belongs to the old
  /// account, and the queue reads the token on every request. `AppServices` sets it to wait for
  /// `SyncService`'s logout teardown, which turns the server lanes off and wipes the queue.
  @ObservationIgnored
  public var accountSwitchTeardown: (@MainActor () async -> Void)?

  public init() {}

  public func setup(
    dataManager: DataManager,
    client: NetworkClientProtocol = NetworkClient(),
    keychain: KeychainServiceProtocol = KeychainService()
  ) {
    self.dataManager = dataManager
    self.client = client
    self.keychain = keychain
    self.provider = NetworkProvider(client: client)
    self.accessLevel = getAccessLevel()

    let storedAccount: Account = getAccount() ?? createAccount(
      donationMade: UserDefaults.standard.bool(forKey: Constants.UserDefaults.donationMade)
    )

    self.account = SimpleAccount(account: storedAccount)
  }

  public func setDelegate(_ delegate: PurchasesDelegate) {
    Purchases.shared.delegate = delegate
  }

  public func getAccountId() -> String? {
    if let account = self.getAccount(),
      !account.id.isEmpty
    {
      return account.id
    } else {
      return nil
    }
  }

  public func getAnonymousId() -> String? {
    return Purchases.shared.cachedCustomerInfo?.id
  }

  public func getAccount() -> Account? {
    let context = self.dataManager.getContext()
    let fetch: NSFetchRequest<Account> = Account.fetchRequest()
    fetch.returnsObjectsAsFaults = false

    return (try? context.fetch(fetch).first)
  }

  public func hasAccount() -> Bool {
    let context = self.dataManager.getContext()

    if let count = try? context.count(for: Account.fetchRequest()),
      count > 0
    {
      return true
    }

    return false
  }

  public func hasMissingSession() -> Bool {
    guard getAccountId() != nil else { return false }

    do {
      let token: String? = try keychain.get(.token)
      return token?.isEmpty != false
    } catch {
      // Not "no token": an item the Keychain won't hand over yet, or another read error
      return false
    }
  }

  public func hasSyncEnabled() -> Bool {
    return Purchases.shared.cachedCustomerInfo?.entitlements.all["pro"]?.isActive == true || Purchases.shared.cachedCustomerInfo?.entitlements.all["lite"]?.isActive == true
  }
  
  /// A fresh (network) RevenueCat read of the access level, for when the server rejects the
  /// account while the cached info says otherwise. The account update it triggers posts
  /// `.accountUpdate`, so losing every sync tier runs the usual lapse path. nil = the fetch
  /// failed.
  public func refreshAccessLevel() async -> AccessLevel? {
    do {
      let customerInfo = try await Purchases.shared.customerInfo(fetchPolicy: .fetchCurrent)
      // On main, all of it: updateAccount works on the view context, and so does
      // hasPlusAccess when it falls back to the stored account. This method resumes off main
      return await MainActor.run {
        self.updateAccount(from: customerInfo)
        // From this answer, not the cache: pro first, as in getAccessLevel
        let entitlements = customerInfo.entitlements.all
        if entitlements["pro"]?.isActive == true { return .pro }
        if entitlements["lite"]?.isActive == true { return .lite }
        return self.hasPlusAccess() ? .plus : .free
      }
    } catch {
      return nil
    }
  }

  public func hasLiteEnabled() -> Bool {
    return Purchases.shared.cachedCustomerInfo?.entitlements.all["lite"]?.isActive == true
  }

  public func hasPlusAccess() -> Bool {
    guard let cachedInfo = Purchases.shared.cachedCustomerInfo else {
      return getAccount()?.donationMade == true
    }

    let entitlements = cachedInfo.entitlements.all
    if entitlements["plus"]?.isActive == true
      || entitlements["pro"]?.isActive == true
        || entitlements["lite"]?.isActive == true
    {
      return true
    }

    if entitlements["pro"]?.isActive == false,
      let subscriptionInfo = getSubscriptionInfo(from: cachedInfo),
      subscriptionInfo.refundedAt != nil
    {
      return false
    }
    
    if entitlements["lite"]?.isActive == false,
      let subscriptionInfo = getSubscriptionInfo(from: cachedInfo),
      subscriptionInfo.refundedAt != nil
    {
      return false
    }

    return getAccount()?.donationMade == true
  }

  /// Whether the user holds, or ever held, a subscription they did not get refunded — the
  /// "has paid at some point" half of streaming access, which outlives the subscription.
  ///
  /// Family-shared and sandbox rows would also qualify, since neither carries a refund date.
  /// Neither is filtered: every product in `IAP-Configuration.storekit` is
  /// `familyShareable: false`, and sandbox subscriptions only reach developers and QA
  /// (purchases are disabled on TestFlight via `AppEnvironment.isPurchaseEnabled`).
  ///
  /// Reads `subscriptionsByProductIdentifier` directly rather than going through
  /// `getSubscriptionInfo(from:)`: that helper breaks on the first `PricingOption` match, so it
  /// answers about ONE subscription chosen by enum order, and would deny someone who had a
  /// refunded pro alongside a legitimately lapsed lite. Reading the dictionary also covers a
  /// legacy product id that predates the enum.
  public func hasEverSubscribed() -> Bool {
    guard let cachedInfo = Purchases.shared.cachedCustomerInfo else { return false }

    return Self.hasUnrefundedSubscription(
      refundDates: cachedInfo.subscriptionsByProductIdentifier.values.map(\.refundedAt)
    )
  }

  /// The streaming rule, taking plain values so the composition is testable: the inputs come
  /// from RevenueCat and CoreData, neither of which a unit test can stand up.
  static func resolveStreamingAccess(
    isSignedIn: Bool,
    hasPlusAccess: Bool,
    hasEverSubscribed: Bool
  ) -> Bool {
    isSignedIn && (hasPlusAccess || hasEverSubscribed)
  }

  /// The rule behind `hasEverSubscribed()`, taking the refund dates rather than the
  /// subscriptions: `SubscriptionInfo`'s initializer is internal to RevenueCat, so a test
  /// cannot build one.
  static func hasUnrefundedSubscription(refundDates: [Date?]) -> Bool {
    refundDates.contains { $0 == nil }
  }

  public func getAccessLevel() -> AccessLevel {
    // The pro entitlement is checked explicitly first: a user holding BOTH pro and lite
    // (e.g. mid-crossgrade) must resolve to the higher tier, not fall through to lite.
    if Purchases.shared.cachedCustomerInfo?.entitlements.all["pro"]?.isActive == true {
      return .pro
    } else if hasLiteEnabled() {
      return .lite
    } else if hasPlusAccess() {
      return .plus
    } else {
      return .free
    }
  }

  private func getSubscriptionInfo(from customerInfo: CustomerInfo) -> SubscriptionInfo? {
    var currentSubscription: SubscriptionInfo?

    for option in PricingOption.allCases {
      if let subscription = customerInfo.subscriptionsByProductIdentifier[option.rawValue] {
        currentSubscription = subscription
        break
      }
    }

    return currentSubscription
  }

  @discardableResult
  public func createAccount(donationMade: Bool) -> Account {
    let context = self.dataManager.getContext()
    let account = Account.create(in: context)
    account.id = ""
    account.email = ""
    account.hasSubscription = false
    account.donationMade = donationMade
    self.dataManager.saveContext()

    return account
  }

  public func updateAccount(from customerInfo: CustomerInfo) {
    self.updateAccount(
      hasSubscription: !customerInfo.activeSubscriptions.isEmpty
    )
  }

  public func updateAccount(
    id: String? = nil,
    email: String? = nil,
    donationMade: Bool? = nil,
    hasSubscription: Bool? = nil
  ) {
    guard let account = self.getAccount() else { return }

    if let id = id {
      account.id = id
    }

    if let email = email {
      account.email = email
    }

    if let donationMade = donationMade {
      account.donationMade = donationMade
    }

    if let hasSubscription = hasSubscription {
      account.hasSubscription = hasSubscription
    }

    self.dataManager.saveContext()

    DispatchQueue.main.async {
      self.accessLevel = self.getAccessLevel()
      self.account = .init(account: account)
      NotificationCenter.default.post(name: .accountUpdate, object: self)
    }
  }

  public func getHardcodedSubscriptionOptions() -> [PricingModel] {
    return [
      PricingModel(
        id: yearlySubscriptionId,
        title: "49.99 USD \("yearly_title".localized)",
        price: 49.99
      ),
      PricingModel(
        id: monthlySubscriptionId,
        title: "4.99 USD \("monthly_title".localized)",
        price: 4.99
      ),
    ]
  }

  public func getSubscriptionOptions() async throws -> [PricingModel] {
    let products = await Purchases.shared.products([yearlySubscriptionId, monthlySubscriptionId])

    var options = [PricingModel]()

    if let product = products.first(where: { $0.productIdentifier == yearlySubscriptionId }) {
      options.append(
        PricingModel(
          id: product.productIdentifier,
          title: "\(product.localizedPriceString) \("yearly_title".localized)",
          price: product.priceDecimalNumber.doubleValue
        )
      )
    }

    if let product = products.first(where: { $0.productIdentifier == monthlySubscriptionId }) {
      options.append(
        PricingModel(
          id: product.productIdentifier,
          title: "\(product.localizedPriceString) \("monthly_title".localized)",
          price: product.priceDecimalNumber.doubleValue
        )
      )
    }

    if options.isEmpty {
      throw AccountError.emptyProducts
    }

    return options
  }
  
  public func getLiteSubscriptionOptions() async throws -> [PricingModel] {
    let products = await Purchases.shared.products([yearlyLiteSubscriptionId, monthlyLiteSubscriptionId])

    var options = [PricingModel]()

    if let product = products.first(where: { $0.productIdentifier == yearlyLiteSubscriptionId }) {
      options.append(
        PricingModel(
          id: product.productIdentifier,
          title: "\(product.localizedPriceString) \("yearly_title".localized)",
          price: product.priceDecimalNumber.doubleValue
        )
      )
    }

    if let product = products.first(where: { $0.productIdentifier == monthlyLiteSubscriptionId }) {
      options.append(
        PricingModel(
          id: product.productIdentifier,
          title: "\(product.localizedPriceString) \("monthly_title".localized)",
          price: product.priceDecimalNumber.doubleValue
        )
      )
    }

    if options.isEmpty {
      throw AccountError.emptyProducts
    }

    return options
  }

  public func subscribe(option: PricingModel) async throws -> Bool {
    return try await subscribe(productId: option.id)
  }

  private func subscribe(productId: String) async throws -> Bool {
    guard AppEnvironment.isPurchaseEnabled else {
      throw AccountError.testFlightPurchasesDisabled
    }
    
    let products = await Purchases.shared.products([productId])

    guard let product = products.first else {
      throw AccountError.emptyProducts
    }

    let result = try await Purchases.shared.purchase(product: product)

    if !result.userCancelled {
      self.updateAccount(donationMade: true, hasSubscription: true)
    }

    return result.userCancelled
  }

  public func restorePurchases() async throws -> CustomerInfo {
    guard AppEnvironment.isPurchaseEnabled else {
      throw AccountError.testFlightPurchasesDisabled
    }
    
    return try await Purchases.shared.restorePurchases()
  }

  /// On the main actor, like the other sign-ins and deleteAccount(): the account is read and
  /// updated on the view context. Only the requests run off the main thread
  @MainActor
  public func login(with token: String) async throws -> Account? {
    let response: LoginResponse = try await provider.request(.login(token: token))

    await endPreviousAccount(ifSwitchingTo: response.email)
    try self.keychain.set(response.token, key: .token)

    // Identify to RevenueCat with the server's canonical id (the account's
    // external_id) as the single source of truth, so a user signing in with
    // Apple lands on the same RevenueCat user as their other credentials, and the
    // server checks entitlements against the same customer
    let rcUserId = response.revenuecatId
    let (customerInfo, _) = try await Purchases.shared.logIn(rcUserId)
    UserDefaults.sharedDefaults.set(rcUserId, forKey: "rcUserId")

    if let existingAccount = self.getAccount() {
      // Preserve donation made flag from stored account
      let donationMade = existingAccount.donationMade || !customerInfo.nonSubscriptions.isEmpty

      self.updateAccount(
        id: rcUserId,
        email: response.email,
        donationMade: donationMade,
        hasSubscription: !customerInfo.activeSubscriptions.isEmpty
      )
    }

    return self.getAccount()
  }

  @MainActor
  public func handlePasskeyLogin(response: PasskeyLoginResponse) async throws {
    await endPreviousAccount(ifSwitchingTo: response.email)
    // Store the token
    try self.keychain.set(response.token, key: .token)

    // Use revenuecat_id for RevenueCat (Apple ID if exists, otherwise public_id)
    let userId = response.revenuecatId
    let (customerInfo, _) = try await Purchases.shared.logIn(userId)
    UserDefaults.sharedDefaults.set(userId, forKey: "rcUserId")

    // Update local account with subscription status from server
    let existingDonationMade = self.getAccount()?.donationMade ?? false
    self.updateAccount(
      id: userId,
      email: response.email,
      donationMade: existingDonationMade || !customerInfo.nonSubscriptions.isEmpty,
      hasSubscription: !customerInfo.activeSubscriptions.isEmpty
    )
  }

  @MainActor
  public func loginWithTransferredCredentials(
    token: String,
    accountId: String,
    email: String,
    hasSubscription: Bool,
    donationMade: Bool
  ) async throws -> Account? {
    // Store the token
    try self.keychain.set(token, key: .token)
    // Log in to RevenueCat
    let (customerInfo, _) = try await Purchases.shared.logIn(accountId)
    UserDefaults.sharedDefaults.set(accountId, forKey: "rcUserId")

    // Update local account
    self.updateAccount(
      id: accountId,
      email: email,
      donationMade: donationMade || !customerInfo.nonSubscriptions.isEmpty,
      hasSubscription: hasSubscription || !customerInfo.activeSubscriptions.isEmpty
    )

    return self.getAccount()
  }

  /// Whether a sign-in to the account with this email replaces another account this device
  /// still holds, as when an account came over without its token (`hasMissingSession`) and the
  /// user signs in with a different method. Told by email: the server finds accounts by email,
  /// links a new sign-in method to the account with the same one, and answers every sign-in
  /// with the account's own, so one account always has one email. Not by `id`: before June
  /// 2026 it held the Apple user id rather than the server's, so the same person could look
  /// like someone else. A stored account without an email can't be told apart: it's kept.
  func isSwitchingAccount(toEmail email: String) -> Bool {
    guard
      let account = getAccount(),
      !account.id.isEmpty
    else { return false }

    let storedEmail = account.email.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !storedEmail.isEmpty else { return false }

    let newEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
    return storedEmail.caseInsensitiveCompare(newEmail) != .orderedSame
  }

  /// When a sign-in replaces another account, tear the old one down as a logout does (its queued
  /// tasks would otherwise run under the new account's token) and wait for the queue to be
  /// wiped. The account row itself is overwritten by the sign-in that follows.
  @MainActor
  func endPreviousAccount(ifSwitchingTo email: String) async {
    guard isSwitchingAccount(toEmail: email) else { return }

    NotificationCenter.default.post(name: .logout, object: self)
    await accountSwitchTeardown?()
  }

  public func loginIfUserExists(delegate: PurchasesDelegate) {
    guard let account = self.getAccount(), !account.id.isEmpty else {
      Purchases.shared.delegate = delegate
      return
    }

    Purchases.shared.logIn(account.id) { [weak self] customerInfo, _, _ in
      defer {
        Purchases.shared.delegate = delegate
      }

      guard let customerInfo = customerInfo else { return }

      self?.updateAccount(from: customerInfo)
    }
  }

  public func logout() throws {
    try self.keychain.remove(.token)

    self.updateAccount(
      id: "",
      email: "",
      hasSubscription: false
    )

    Purchases.shared.logOut { _, _ in }
    UserDefaults.sharedDefaults.removeObject(forKey: "rcUserId")

    NotificationCenter.default.post(name: .logout, object: self)
  }

  /// On the main actor: logout() reads and updates the account on the view context and posts
  /// `.logout`. Only the request itself runs off the main thread
  @MainActor
  public func deleteAccount() async throws -> String {
    let response: DeleteResponse = try await provider.request(.delete)

    try logout()

    return response.message
  }

  public func getSecondOnboarding<T: Decodable>() async throws -> T {
    guard
      let customerInfo = Purchases.shared.cachedCustomerInfo,
      let countryCode = await Storefront.currentStorefront?.countryCode
    else {
      throw SecondOnboardingError.notApplicable
    }

    let entitlements = customerInfo.entitlements.all

    if entitlements["plus"]?.isActive == true
      || entitlements["pro"]?.isActive == true
    {
      throw SecondOnboardingError.notApplicable
    }

    /// Verify that it wasn't refunded
    if entitlements["pro"]?.isActive == false,
      let subscriptionInfo = getSubscriptionInfo(from: customerInfo),
      subscriptionInfo.refundedAt == nil
    {
      throw SecondOnboardingError.notApplicable
    }

    return try await provider.request(
      .secondOnboarding(
        anonymousId: customerInfo.id,
        firstSeen: customerInfo.firstSeen.timeIntervalSince1970,
        region: countryCode,
        version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
      )
    )
  }
}


extension AccountServiceProtocol {
  /// Whether media-server streaming is available: signed in, AND has paid at some point —
  /// broader than `hasSyncEnabled()` on the second half, on purpose. Streaming reaches the
  /// user's own Jellyfin/AudiobookShelf and never our servers, so it survives a subscription
  /// ending, while sync, S3 and the chapter refresh stay behind an active lite/pro subscription.
  ///
  /// `getAccountId()`, not `hasAccount()`: logout blanks the account's fields but leaves the
  /// row, so `hasAccount()` stays true afterwards — `AccountServiceTests` asserts it is still
  /// true even after `deleteAccount()`. Only the id going empty marks a signed-out user, and
  /// without this check a tip alone reopened streaming after sign-out, since `donationMade`
  /// deliberately outlives logout.
  ///
  /// Both remaining clauses are load-bearing:
  /// - `hasPlusAccess()` — an active tier, or a one-time tip. A tip is not read separately:
  ///   RevenueCat attaches `plus` to non-subscription purchases, and that check short-circuits
  ///   before the refund handling, so `hasPlusAccess()` already answers for tippers.
  /// - `hasEverSubscribed()` — a subscription that expired without being refunded, which no
  ///   entitlement reports any more.
  public func hasStreamingEnabled() -> Bool {
    return AccountService.resolveStreamingAccess(
      isSignedIn: getAccountId() != nil,
      hasPlusAccess: hasPlusAccess(),
      hasEverSubscribed: hasEverSubscribed()
    )
  }
}
