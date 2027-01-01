//
//  AccountView.swift
//  BookPlayer
//
//  Created by Gianni Carlo on 2/8/25.
//  Copyright © 2025 BookPlayer LLC. All rights reserved.
//

import BookPlayerKit
import RevenueCat
import SwiftUI

struct AccountView: View {
  @State private var showDeleteAlert: Bool = false
  /// Whether the delete alert warns that the subscription outlives the account
  @State private var subscriptionRenews: Bool = false
  @State private var accountDeletedMessage: String = ""
  @State private var showAccountDeletedAlert: Bool = false
  @State private var showCompleteAccount: Bool = false
  @State private var loadingState = LoadingOverlayState()

  @Environment(\.accountService) private var accountService
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var theme: ThemeViewModel

  var body: some View {
    Form {
      if !accountService.account.hasSubscription {
        AccountPerksSectionView {
          showCompleteAccount = true
        }
      } else if !ProcessInfo.processInfo.isiOSAppOnMac {
        AccountManageProSectionView(action: manageSubscriptions)
      }
      AccountTermsConditionsSectionView()
      AccountPasskeySectionView()
      AccountLogoutSectionView()
      AccountDeleteSectionView(action: confirmDeletion)
    }
    .navigationTitle(accountService.account.email)
    .navigationBarTitleDisplayMode(.inline)
    .miniPlayerSafeAreaInset()
    .applyListStyle(with: theme, background: theme.systemBackgroundColor)
    .errorAlert(error: $loadingState.error)
    .loadingOverlay(loadingState.show)
    .alert("delete_account_title", isPresented: $showDeleteAlert) {
      Button("cancel_button", role: .cancel) {}
      if subscriptionRenews {
        Button("manage_subscription_button") {
          Task {
            await manageSubscriptions()
          }
        }
      }
      Button(subscriptionRenews ? "delete_account_anyway_button" : "delete_button", role: .destructive) {
        Task {
          await deleteAccount()
        }
      }
    } message: {
      if subscriptionRenews {
        Text(verbatim: "\("delete_account_subscription_warning".localized)\n\n\("delete_account_warning".localized)")
      } else {
        Text("delete_account_warning")
      }
    }
    .alert(accountDeletedMessage, isPresented: $showAccountDeletedAlert) {
      Button("ok_button") {
        dismiss()
      }
    }
    .sheet(isPresented: $showCompleteAccount) {
      SettingsCompleteAccountView()
        .presentationDetents([.medium])
    }
  }

  /// Asks RevenueCat each time: whoever has just cancelled, as the alert suggests, mustn't read that it still renews
  func confirmDeletion() async {
    guard !loadingState.show else { return }

    loadingState.show = true
    let customerInfo = try? await Purchases.shared.customerInfo(fetchPolicy: .fetchCurrent)
    subscriptionRenews = (customerInfo ?? Purchases.shared.cachedCustomerInfo)?.hasRenewingSubscription == true
    loadingState.show = false
    showDeleteAlert = true
  }

  func manageSubscriptions() async {
    loadingState.show = true
    do {
      try await Purchases.shared.showManageSubscriptions()
      loadingState.show = false
    } catch {
      loadingState.show = false
      loadingState.error = error
    }
  }

  func deleteAccount() async {
    loadingState.show = true

    do {
      let result = try await accountService.deleteAccount()
      loadingState.show = false
      accountDeletedMessage = result
      showAccountDeletedAlert = true
    } catch {
      loadingState.show = false
      loadingState.error = error
    }
  }
}

extension CustomerInfo {
  /// Whether a store goes on charging for one: not a lifetime or a gifted plan, nor one already cancelled. Deleting the
  /// account doesn't stop it. After a failed payment the store keeps trying, though RevenueCat says the plan won't renew,
  /// and `isActive` may leave out the store's grace period
  var hasRenewingSubscription: Bool {
    subscriptionsByProductIdentifier.values.contains {
      let paymentFailed = $0.billingIssuesDetectedAt != nil && $0.unsubscribeDetectedAt == nil
      let isInGracePeriod = ($0.gracePeriodExpiresDate ?? .distantPast) > Date()
      return ($0.isActive && $0.willRenew) || (paymentFailed && ($0.isActive || isInGracePeriod))
    }
  }
}

#Preview {
  NavigationStack {
    AccountView()
  }
  .environmentObject(ThemeViewModel())
}
