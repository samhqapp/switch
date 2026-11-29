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
    providerUsage: [UUID: ProviderUsageState],
    usageSnapshots: [UUID: CodexAccountUsageSnapshot],
    dailyUsage: [UUID: [CodexDailyUsageSnapshot]],
    apiPrice: CodexAPIPrice?
  ) -> MenuBarAccountSnapshot {
    let providerID = account.identity.providerID
    let isCodex = providerID == .codex
    let state = providerUsage[account.id]
    // Claude profiles join once their usage arrives; other providers always have a spec.
    let supportsUsage = isCodex || providerID == .droid || ProviderCatalog.spec(providerID) != nil
      || state?.usage != nil
    let showsUsage = supportsUsage && MenuBarUsagePreferences.showsUsage(for: account.id)
    let usage: MenuBarUsageSnapshot?
    if !showsUsage {
      usage = nil
    } else if isCodex {
      usage = codexUsage(account, usageSnapshots: usageSnapshots, dailyUsage: dailyUsage, apiPrice: apiPrice)
    } else if let providerUsage = state?.usage, state?.needsSignIn != true,
              account.verification.state != .needsSignIn {
      usage = MenuBarUsageSnapshot(providerUsage: HiddenUsageRows.applying(to: providerUsage, for: account.id))
    } else {
      usage = nil
    }
    var snapshot = MenuBarAccountSnapshot(
      id: account.id,
      identity: account.identity.notificationLabel,
      detail: detail(account),
      isVerified: canSwitch(account),
      isActive: status.isDefault(account),
      usage: usage,
      showsUsage: showsUsage,
      providerID: providerID, identityIsFormatted: true,
      needsDroidAccess: providerID == .droid && state?.needsKeychainAccess == true,
      realName: account.identity.realAccountLabel)
    snapshot.barChoices = MenuBarBarPreferences.choices(for: providerID)
    snapshot.reminder = MenuBarReminder.hit(snapshot)
    return snapshot
  }

  /// The same account, read from the Accounts window's model.
  static func account(_ account: AccountRecord, _ model: AccountViewModel) -> MenuBarAccountSnapshot? {
    guard let status = model.status else { return nil }
    return self.account(account, status: status, providerUsage: model.providerUsage,
      usageSnapshots: model.usageSnapshots, dailyUsage: model.retainedDailyUsage, apiPrice: model.apiPrice)
  }

  private static func codexUsage(
    _ account: AccountRecord,
    usageSnapshots: [UUID: CodexAccountUsageSnapshot],
    dailyUsage: [UUID: [CodexDailyUsageSnapshot]],
    apiPrice: CodexAPIPrice?
  ) -> MenuBarUsageSnapshot? {
    guard account.verification.state != .needsSignIn, let snapshot = usageSnapshots[account.id] else { return nil }
    let rows = dailyUsage[account.id] ?? snapshot.dailyUsage
    let period = MenuBarTokenPeriod.selected()
    return MenuBarUsageSnapshot(
      codex: snapshot,
      hidden: HiddenUsageRows.hidden(for: account.id),
      tokenPeriodLabel: rows.isEmpty ? nil : period.summaryLabel,
      tokens: rows.isEmpty ? nil : period.tokens(in: rows, usage: snapshot),
      apiPrice: apiPrice)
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
