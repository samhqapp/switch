import AIManagerCore
import SwiftUI

struct AccountDeletionDelay {
  static let seconds = 5
  let start: ContinuousClock.Instant

  func remaining(at now: ContinuousClock.Instant) -> Int {
    let elapsed = max(0, start.duration(to: now).components.seconds)
    return max(0, Self.seconds - Int(elapsed))
  }
}

struct AccountDeletionConfirmation: View {
  @ObservedObject var model: AccountViewModel
  let account: AccountRecord
  @Binding var pending: AccountRecord?
  @State private var delay: AccountDeletionDelay?
  @State private var remaining = AccountDeletionDelay.seconds

  private var available: Bool {
    pending?.id == account.id && !model.isBusy && model.canDeleteAccount(account.id)
  }

  var body: some View {
    AIMAppSheet(
      icon: .provider(account.identity.providerID), title: "Delete \(account.identity.accountLabel)?",
      subtitle: account.identity.providerID.guiName,
      actionTitle: remaining > 0 ? "Delete account (\(remaining)s)" : "Delete account",
      tone: .danger, actionDisabled: remaining > 0 || !available,
      action: {
        guard available, delay?.remaining(at: .now) == 0 else { return }
        pending = nil
        Task { await model.deleteAccount(account.id) }
      },
      cancel: { pending = nil }
    ) {
      AIMSheetMessage(text: AccountDeletionAlert.message(for: account, model: model))
    }
    .task {
      let timer = AccountDeletionDelay(start: .now)
      delay = timer
      remaining = AccountDeletionDelay.seconds
      for second in 1...AccountDeletionDelay.seconds {
        do { try await Task.sleep(until: timer.start.advanced(by: .seconds(second)), clock: .continuous) }
        catch { return }
        remaining = timer.remaining(at: .now)
        if remaining == 0 { return }
      }
    }
  }
}
