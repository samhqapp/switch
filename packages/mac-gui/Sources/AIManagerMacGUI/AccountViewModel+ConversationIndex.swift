import AIManagerCore
import Combine
import Foundation

/// The counts of the last successful scan of the chat files on this Mac.
struct ChatIndexStatus: Equatable, Sendable {
    var files: Int
    var changed: Int
    var skipped: Int
    var unavailable: Int
    var lastScan: Date
}

/// Runs one index call at a time, so a scan and a status read never overlap.
private actor ChatIndexGate {
    static let shared = ChatIndexGate()
    func run<Value: Sendable>(_ work: @Sendable () throws -> Value) throws -> Value { try work() }
}

/// What a manual refresh is doing, and the result of the last chat file scan. It is separate from the
/// model, so its progress redraws only the refresh button and the Chat index line.
@MainActor final class ManualRefreshStore: ObservableObject {
    typealias Scan = @Sendable (_ full: Bool) throws -> ChatIndexStatus
    typealias Read = @Sendable () throws -> ChatIndexStatus?
    enum Scope { case changed, full }
    struct Failure: Equatable { let title, detail: String }

    @Published fileprivate(set) var isRefreshingUsage = false
    @Published private(set) var scanning: Scope?
    /// The last successful scan. A failed scan keeps it.
    @Published private(set) var status: ChatIndexStatus?
    @Published private(set) var failure: Failure?
    @Published private(set) var hasReadStatus = false

    private let scan: Scan?
    private let read: Read?
    private var startedRead = false

    /// Without `scan` and `read` (demo and isolated modes) the store never touches the disk.
    init(scan: Scan? = nil, read: Read? = nil) {
        self.scan = scan
        self.read = read
    }

    var isRunning: Bool { isRefreshingUsage || scanning != nil }

    /// Starts one scan and returns at once. A request during a scan is dropped.
    @discardableResult
    func startScan(full: Bool = false) -> Task<Void, Never>? {
        guard let scan, scanning == nil else { return nil }
        scanning = full ? .full : .changed
        failure = nil
        // Utility here too: a more urgent waiting task would raise the scan's own priority.
        return Task(priority: .utility) {
            let result = await Self.detached { try scan(full) }
            switch result {
            case .success(let next): status = next
            case .failure(let error):
                failure = Failure(title: "Last scan failed", detail: error.localizedDescription)
            }
            scanning = nil
        }
    }

    /// Reads the saved counts once. It never starts a scan.
    func loadStatus() async {
        guard let read, !startedRead else { return }
        startedRead = true
        let result = await Self.detached(read)
        hasReadStatus = true
        // A scan that started meanwhile has newer news.
        guard status == nil, scanning == nil, failure == nil else { return }
        switch result {
        case .success(let saved): status = saved
        case .failure(let error):
            failure = Failure(title: "Couldn’t read the chat index", detail: error.localizedDescription)
        }
    }

    private nonisolated static func detached<Value: Sendable>(
        _ work: @escaping @Sendable () throws -> Value
    ) async -> Result<Value, Error> {
        await Task.detached(priority: .utility) {
            do { return .success(try await ChatIndexGate.shared.run(work)) } catch { return .failure(error) }
        }.value
    }

    // MARK: Text

    /// One line for the Accounts page. It says that indexed files are not backups.
    var summary: String {
        switch scanning {
        case .changed?: return "Checking for new and changed chat files…"
        case .full?: return "Looking for chat files on local drives…"
        case nil: break
        }
        guard let status else {
            if let failure { return failure.title }
            return hasReadStatus || read == nil ? "Not scanned yet" : ""
        }
        var parts = ["\(status.files.grouped) chat \(status.files == 1 ? "file" : "files") indexed, not backed up"]
        let date = status.lastScan.formatted(date: .abbreviated, time: .shortened)
        if let failure {
            parts.insert(failure.title, at: 0)
            parts.append("Last good scan \(date)")
        } else {
            if status.unavailable > 0 { parts.append("\(status.unavailable.grouped) unavailable") }
            parts.append("Scanned \(date)")
        }
        return parts.joined(separator: " · ")
    }

    /// The tooltip: the full line, the counts of the last scan, and the reason of a failure.
    var detail: String {
        var lines = [summary]
        if scanning == nil {
            if let failure { lines.append(EmailPrivacy.display(failure.detail)) }
            if let status {
                lines.append("Last good scan: \(status.changed.grouped) changed, \(status.skipped.grouped) skipped, "
                    + "\(status.unavailable.grouped) unavailable.")
            }
        }
        lines.append("The index lists chat files where your AI tools keep them. Saved chats lists the copies that Switch archived.")
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var needsAttention: Bool { scanning == nil && (failure != nil || (status?.unavailable ?? 0) > 0) }
}

extension ManualRefreshStore {
    /// The real index. Demo has no manager and an isolated home must not be scanned, so both get none.
    convenience init(paths: ManagerPaths, hasManager: Bool) {
        guard hasManager, paths.isolationRoot == nil else { self.init(); return }
        self.init(
            scan: { ChatIndexStatus(try ConversationIndex.refresh(paths: paths, full: $0)) },
            read: { try ConversationIndex.summary(paths: paths).map { ChatIndexStatus($0) } })
    }
}

private extension ChatIndexStatus {
    init(_ summary: ConversationIndex.Summary) {
        self.init(files: summary.total, changed: summary.changed, skipped: summary.skipped,
                  unavailable: summary.unavailable, lastScan: summary.lastScan)
    }
}

extension AccountViewModel {
    /// A refresh the user asked for: every account's usage, plus the chat files that changed (or all of
    /// them). Automatic refreshes never come here.
    func refreshEverything(fullIndex: Bool = false) async {
        manualRefresh.startScan(full: fullIndex)
        guard !manualRefresh.isRefreshingUsage else { return }
        manualRefresh.isRefreshingUsage = true
        defer { manualRefresh.isRefreshingUsage = false }
        await refreshAllUsage()
    }
}
