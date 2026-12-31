import AIManagerCore
import SwiftUI
import SwitchAppModel

/// The upcoming resets of every account on one shared time axis, soonest account first.
struct ResetTimeline: Equatable {
  struct Row: Identifiable, Equatable {
    let id: UUID
    /// Windows with a reset still ahead, soonest first.
    let windows: [UsageWindow]
  }

  let now: Date
  let rows: [Row]
  /// Accounts whose service reported no reset that is still ahead.
  let missing: Int
  /// The last reset, where the axis ends.
  let end: Date

  init(_ accounts: [(id: UUID, windows: [UsageWindow])], now: Date) {
    func time(_ window: UsageWindow) -> Date { window.resetsAt ?? .distantPast }
    rows = accounts.map { account in
      Row(id: account.id, windows: account.windows.filter { time($0) > now }.sorted { time($0) < time($1) })
    }
    .filter { !$0.windows.isEmpty }
    .sorted { time($0.windows[0]) < time($1.windows[0]) }
    self.now = now
    missing = accounts.count - rows.count
    end = rows.flatMap(\.windows).map(time).max() ?? now
  }

  /// Where a reset sits on the axis: 0 is now, 1 is the last reset.
  func position(_ reset: Date) -> Double {
    guard end > now else { return 0 }
    return min(max(reset.timeIntervalSince(now) / end.timeIntervalSince(now), 0), 1)
  }

  /// "Session in 2h 5m · Weekly in 3d 4h", or exact times when Settings shows those.
  func text(_ row: Row, exact: Bool? = nil) -> String {
    row.windows.compactMap { window in
      window.resetsAt.map {
        TrayPresentation.displayTitle(window.title) + " " + OverviewFormat.compactReset($0, now: now, exact: exact)
      }
    }.joined(separator: " · ")
  }
}

/// More menu > Compare Resets: one line per account, with a dot at each reset.
struct ResetTimelineSheet: View {
  @ObservedObject var model: AccountViewModel
  let close: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("Compare resets").aimText(.heading)
        .accessibilityAddTraits(.isHeader)
        .padding([.horizontal, .top], AIMTheme.pageMargin)
      TimelineView(.periodic(from: .now, by: 60)) { context in
        let accounts = model.status?.accounts ?? []
        let timeline = ResetTimeline(
          accounts.map { ($0.id, AccountUsageSummary.windows(for: $0, model: model)) }, now: context.date)
        ViewThatFits(in: .vertical) {
          content(timeline, accounts: accounts)
          AIMScrollView { content(timeline, accounts: accounts) }
        }
      }
      HStack {
        Spacer()
        AIMButton(title: "Done", tone: .primary, action: close).keyboardShortcut(.defaultAction)
      }
      .padding([.horizontal, .bottom], AIMTheme.pageMargin)
    }
    .frame(width: 480, alignment: .leading)
    .frame(maxHeight: AIMAppSheet<EmptyView>.maxHeight)
    .background(AIMTheme.card)
    .focusEffectDisabled(!AIMFocus.showsSystemRings)
    .onExitCommand(perform: close)
  }

  private func content(_ timeline: ResetTimeline, accounts: [AccountRecord]) -> some View {
    VStack(alignment: .leading, spacing: AIMTheme.sectionSpacing) {
      if timeline.rows.isEmpty {
        Text("No upcoming resets reported yet.").aimText(.secondary)
      } else {
        ForEach(timeline.rows) { row in
          if let account = accounts.first(where: { $0.id == row.id }) {
            line(row, account: account, timeline: timeline)
          }
        }
        HStack {
          Text("Now").aimText(.secondary)
          Spacer()
          Text(OverviewFormat.compactReset(timeline.end, now: timeline.now)).aimText(.secondary).monospacedDigit()
        }
        .accessibilityHidden(true)
        if timeline.missing > 0 {
          Text("\(timeline.missing) \(timeline.missing == 1 ? "account has" : "accounts have") no upcoming reset reported.")
            .aimText(.secondary)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, AIMTheme.pageMargin)
    .padding(.vertical, AIMTheme.sectionSpacing)
  }

  private func line(_ row: ResetTimeline.Row, account: AccountRecord, timeline: ResetTimeline) -> some View {
    let name = account.identity.accountLabel
    let text = timeline.text(row)
    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: AIMTheme.rowSpacing) {
        ProviderMark(providerID: account.identity.providerID, size: 16)
        Text(name).aimText(.body).lineLimit(1).truncationMode(.middle).help(name)
        Spacer(minLength: AIMTheme.rowSpacing)
        Text(text).aimText(.secondary).monospacedDigit().lineLimit(1).help(text)
          .frame(maxWidth: 260, alignment: .trailing)
      }
      track(row, providerID: account.identity.providerID, timeline: timeline)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(name), \(account.identity.providerID.guiName)")
    .accessibilityValue(text)
  }

  private func track(_ row: ResetTimeline.Row, providerID: ProviderID, timeline: ResetTimeline) -> some View {
    GeometryReader { geometry in
      ZStack(alignment: .leading) {
        Capsule().fill(AIMTheme.track.opacity(0.5)).frame(height: 2)
        ForEach(Array(row.windows.enumerated()), id: \.offset) { _, window in
          if let reset = window.resetsAt {
            Circle()
              .fill(UsageBarColor.color(usedPercent: window.usedPercent, providerID: providerID) ?? UsageBarColor.neutral)
              .frame(width: 8, height: 8)
              .offset(x: (geometry.size.width - 8) * timeline.position(reset))
              .help("\(TrayPresentation.displayTitle(window.title)): \(UsageResetLabel.text(until: reset, now: timeline.now))")
          }
        }
      }
    }
    .frame(height: 8)
  }
}
