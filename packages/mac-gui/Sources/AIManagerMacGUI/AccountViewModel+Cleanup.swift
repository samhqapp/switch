import Foundation
import AIManagerCore

extension AccountViewModel {
    // MARK: Maintenance (Cleanup)

    /// One scan of a source: file metadata only.
    func cleanupScan(_ source: CleanupSource, includeImages: Bool = true) async throws -> CleanupScan {
        if let historyHelper {
            return try await Self.readUsage(historyHelper, [includeImages ? "_window-cleanup" : "_window-cleanup-first", source.id], windowReads)
        }
        return try await Task.detached(priority: .utility) {
            try AccountManager.scanCleanup(source, includeImages: includeImages)
        }.value
    }

    /// Switch's own usage samples (Codex source only).
    func cleanupSamples() async throws -> [CleanupUsageSample] {
        #if AI_MANAGER_PREVIEW
        if isDemo { return [] }
        #endif
        await prepareUsageCache()
        return try await usageCache?.cleanupSamples() ?? []
    }

    func cleanupTrash(_ source: CleanupSource) async throws -> [ConversationCleanupBatch] {
        if let manager { return try await manager.cleanupTrash(source) }
        return try ConversationCleanup(home: source.home, userHome: source.userHome).batches()
    }

    func reviewCleanup(_ source: CleanupSource, _ items: [CleanupItem]) async throws -> ConversationCleanupPlan {
        if let manager { return try await manager.reviewCleanup(source, items) }
        // Without a manager only the Preview runs cleanup, on its synthetic Mac.
        #if AI_MANAGER_PREVIEW
        if isDemo { return try ConversationCleanup(home: source.home, userHome: source.userHome).review(items) }
        #endif
        throw AIManagerError.operationFailed("Cleanup is unavailable.")
    }

    /// One notification for an All tools cleanup, in place of each tool's own.
    func announceCleanup(_ text: String) { notice = text }

    func applyCleanup(_ source: CleanupSource, plan: ConversationCleanupPlan?, samples: [CleanupUsageSample]) async throws {
        guard !isBusy else { throw AIManagerError.operationFailed("Cleanup is unavailable while another action is running.") }
        isBusy = true
        defer { isBusy = false }
        if let plan {
            if let manager {
                await prepareUsageCache()
                let ledger = usageCache
                _ = try await manager.moveToCleanupTrash(source, plan) { sources in
                    guard let ledger else { throw AIManagerError.operationFailed("The activity ledger is unavailable. Conversations were kept.") }
                    try await CodexTokenScanner.preserve(files: sources, home: source.home, ledger: ledger)
                }
            } else {
                _ = try ConversationCleanup(home: source.home, userHome: source.userHome).moveToTrash(plan)
            }
        }
        if let usageCache {
            try await usageCache.removeCleanupSamples(samples)
            await loadCachedUsage()
        }
        notice = Self.cleanupNotice(plan, samples: samples.count)
    }

    private static func cleanupNotice(_ plan: ConversationCleanupPlan?, samples: Int) -> String {
        var parts: [String] = []
        if let plan {
            let bytes = ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file)
            parts.append("\(plan.items.count.grouped) \(plan.items.count == 1 ? "item" : "items") (\(bytes)) moved to the trash")
        }
        if samples > 0 { parts.append("\(samples.grouped) usage samples cleared") }
        return parts.isEmpty ? "Cleanup finished." : parts.joined(separator: "; ") + "."
    }

    func restoreCleanup(_ source: CleanupSource, _ id: UUID) async throws {
        guard !isBusy else { throw AIManagerError.operationFailed("Another action is running.") }
        isBusy = true
        defer { isBusy = false }
        if let manager { try await manager.restoreCleanupTrash(source, id) }
        else { try ConversationCleanup(home: source.home, userHome: source.userHome).restore(id) }
        notice = "Items restored."
    }

    func emptyCleanup(_ source: CleanupSource, _ id: UUID) async throws {
        guard !isBusy else { throw AIManagerError.operationFailed("Another action is running.") }
        isBusy = true
        defer { isBusy = false }
        if let manager { try await manager.permanentlyRemoveCleanupTrash(source, id) }
        else { try ConversationCleanup(home: source.home, userHome: source.userHome).permanentlyRemove(id) }
        notice = "Items deleted for good."
    }

    /// Deletes the caches of the retired Conversations page; each launch checks, so a skipped launch costs nothing.
    nonisolated static func removeObsoleteConversationIndex(in support: URL) {
        for path in ["conversation-index.json", "cache/chat-history-v1.json", "cache/claude-chat-history-v1.json"] {
            let index = support.appending(path: path)
            guard let values = try? index.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink == false else { continue }
            // unlink cannot recursively delete a directory if the path changes after the check.
            _ = unlink(index.path)
        }
    }
}
