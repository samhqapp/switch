import AIManagerCore
import Foundation
import SwitchAppModel

/// One account as the menu bar popover shows it. The popover and the At a glance card both build their
/// account here, so hidden rows, sign-in prompts and Codex limits match.
@MainActor
enum MenuBarAccountBuilder {
  static func account(
    _ account: AccountRecord,
    status: ManagerStatus,
    usageState: ProviderUsageState?,
    apiPrice: CodexAPIPrice?
  ) -> MenuBarAccountSnapshot {
    let providerID = account.identity.providerID
    let supportsUsage = providerID.showsMenuUsageControls || usageState?.usage != nil
    let showsUsage = supportsUsage && MenuBarUsagePreferences.showsUsage(for: account.id)
    let usage: MenuBarUsageSnapshot?
    if !showsUsage || account.verification.state == .needsSignIn {
      usage = nil
    } else if let snapshot = usageState?.codexSnapshot {
      let rows = usageState?.retainedDaily ?? snapshot.dailyUsage
      let period = MenuBarTokenPeriod.selected()
      let tokens = usageState?.menuTotals[period] ?? (rows.isEmpty ? nil : period.tokens(in: rows, usage: snapshot))
      usage = MenuBarUsageSnapshot(codex: snapshot, hidden: HiddenUsageRows.hidden(for: account.id),
        tokenPeriodLabel: tokens == nil ? nil : period.summaryLabel, tokens: tokens, apiPrice: apiPrice)
    } else if let providerUsage = usageState?.usage, usageState?.needsSignIn != true {
      usage = MenuBarUsageSnapshot(providerUsage: HiddenUsageRows.applying(to: providerUsage, for: account.id))
    } else {
      usage = nil
    }
    var snapshot = MenuBarAccountSnapshot(
      id: account.id,
      identity: account.identity.notificationLabel,
      detail: detail(account),
      isVerified: canSwitch(account) && usageState?.needsSignIn != true,
      isActive: status.isDefault(account),
      usage: usage,
      showsUsage: showsUsage,
      providerID: providerID, identityIsFormatted: true,
      needsDroidAccess: providerID == .droid && usageState?.needsKeychainAccess == true,
      realName: account.identity.realAccountLabel)
    snapshot.barChoices = MenuBarBarPreferences.choices(for: providerID)
    if providerID == .antigravityCLI, showsUsage, usage == nil, let failure = usageState?.error {
      snapshot.limitsHelp = AntigravityLimits.help(for: failure) ?? "The agy usage check failed. Try refreshing."
    }
    snapshot.reminder = MenuBarReminder.hit(snapshot)
    return snapshot
  }

  /// The same account, read from the Accounts window's model.
  static func account(_ account: AccountRecord, _ model: AccountViewModel) -> MenuBarAccountSnapshot? {
    guard let status = model.status else { return nil }
    return self.account(account, status: status, usageState: model.providerUsage[account.id], apiPrice: model.apiPrice)
  }

  private static func detail(_ account: AccountRecord) -> String {
    let workspace = account.identity.workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines)
    return [account.identity.providerID.guiName, workspace]
      .compactMap { value in
        guard let value, !value.isEmpty else { return nil }
        return value
      }
      .joined(separator: " · ")
  }

  static func canSwitch(_ account: AccountRecord) -> Bool {
    switch account.verification.state {
    case .imported, .verifiedLocally, .verifiedWithCodex: return true
    case .needsSignIn, .unsupported: return false
    }
  }
}
