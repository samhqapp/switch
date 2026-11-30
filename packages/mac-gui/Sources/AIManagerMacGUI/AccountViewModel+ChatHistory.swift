import Foundation
import AIManagerCore

extension AccountViewModel {
    // MARK: Maintenance (Cleanup)

    /// One scan of a source: file metadata only. Codex also reads its conversation index for titles and dates.
    func cleanupScan(_ source: CleanupSource) async throws -> CleanupScan {
        var summaries: [ChatThreadSummary] = []
        var readsIndex = source.tool == .codex
        #if AI_MANAGER_PREVIEW
        if isDemo { readsIndex = false }
        #endif
        if readsIndex {
            _ = try await chatHistoryProvider?.refresh(query: "")
            summaries = await chatHistoryProvider?.cleanupSummaries() ?? []
        }
        return try await Task.detached(priority: .utility) {
            try AccountManager.scanCleanup(source, summaries: summaries)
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

    func applyCleanup(_ source: CleanupSource, plan: ConversationCleanupPlan?, samples: [CleanupUsageSample], clearIndex: Bool) async throws {
        guard !isBusy else { throw AIManagerError.operationFailed("Cleanup is unavailable while another action is running.") }
        isBusy = true
        defer { isBusy = false }
        if let plan {
            if let manager {
                let provider = chatHistoryProvider
                _ = try await manager.moveToCleanupTrash(source, plan) { sources in
                    guard let provider else { throw AIManagerError.operationFailed("The activity ledger is unavailable. Conversations were kept.") }
                    try await provider.preserveActivity(for: sources)
                }
            } else {
                _ = try ConversationCleanup(home: source.home, userHome: source.userHome).moveToTrash(plan)
            }
        }
        guard let usageCache, let chatHistoryProvider else {
            notice = Self.cleanupNotice(plan, samples: samples.count, clearIndex: false)
            return
        }
        if plan != nil, source.tool == .codex {
            chatDetailTask?.cancel()
            chatSelectionGeneration += 1
            selectedChat = nil
            selectedChatID = nil
            chatPresentations = [:]
            hasScannedChatHistory = false
        }
        try await usageCache.removeCleanupSamples(samples)
        await loadCachedUsage()
        if clearIndex {
            try await chatHistoryProvider.clearCache()
            chatHistory = ChatHistorySnapshot()
            selectedChat = nil
            selectedChatID = nil
            chatPresentations = [:]
            hasScannedChatHistory = false
        }
        notice = Self.cleanupNotice(plan, samples: samples.count, clearIndex: clearIndex)
    }

    private static func cleanupNotice(_ plan: ConversationCleanupPlan?, samples: Int, clearIndex: Bool) -> String {
        var parts: [String] = []
        if let plan {
            let bytes = ByteCountFormatter.string(fromByteCount: plan.bytes, countStyle: .file)
            parts.append("\(plan.items.count.formatted()) \(plan.items.count == 1 ? "item" : "items") (\(bytes)) moved to the trash")
        }
        if samples > 0 { parts.append("\(samples.formatted()) usage samples cleared") }
        if clearIndex { parts.append("conversation index cleared") }
        return parts.isEmpty ? "Cleanup finished." : parts.joined(separator: "; ") + "."
    }

    func restoreCleanup(_ source: CleanupSource, _ id: UUID) async throws {
        guard !isBusy else { throw AIManagerError.operationFailed("Another action is running.") }
        isBusy = true
        defer { isBusy = false }
        if let manager { try await manager.restoreCleanupTrash(source, id) }
        else { try ConversationCleanup(home: source.home, userHome: source.userHome).restore(id) }
        if source.tool == .codex { hasScannedChatHistory = false }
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

    func clearConversationIndex() async {
        await perform(failure: "Couldn’t clear the conversation index.") {
            chatDetailTask?.cancel()
            chatSelectionGeneration += 1
            try await chatHistoryProvider?.clearCache()
            hasScannedChatHistory = false
            appliedChatHistoryQuery = nil
            chatHistory = ChatHistorySnapshot()
            selectedChatID = nil
            selectedChat = nil
            chatPresentations = [:]
            isChatHistoryLoading = false
            isChatLoading = false
            chatHistoryError = nil
            notice = "Conversation index cleared."
        }
    }

    nonisolated static func removeObsoleteConversationIndex(in support: URL) {
        let index = support.appending(path: "conversation-index.json")
        guard let values = try? index.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false else { return }
        // unlink cannot recursively delete a directory if the path changes after the check.
        _ = unlink(index.path)
    }

    func watchActivity() async {
        #if AI_MANAGER_PREVIEW
        if isDemo { return }
        #endif
        await prepareUsageCache()
        guard let chatHistoryMonitor, let chatHistoryProvider else { return }
        await indexActivity()
        for await _ in chatHistoryMonitor.changes() {
            guard !Task.isCancelled else { return }
            await indexActivity()
        }

        func indexActivity() async {
            do {
                let (query, sources) = (requestedChatHistoryQuery, requestedChatHistorySources)
                let snapshot = try await chatHistoryProvider.refresh(query: query, sources: sources)
                guard !Task.isCancelled else { return }
                if hasScannedChatHistory {
                    applyChatHistory(snapshot, query: query, sources: sources)
                    await selectVisibleChat()
                }
            } catch is CancellationError {
                return
            } catch {
                chatHistoryError = "Activity could not be saved. \(error.localizedDescription)"
            }
        }
    }

    /// `sources` is the History app filter (empty shows all); the index applies it before its list limit.
    func searchChatHistory(query: String, sources: Set<ChatThreadSource> = []) async {
        if !query.isEmpty {
            do { try await Task.sleep(for: .milliseconds(120)) }
            catch { return }
        }
        guard !Task.isCancelled else { return }
        requestedChatHistoryQuery = query
        requestedChatHistorySources = sources
        #if AI_MANAGER_PREVIEW
        if isDemo {
            await refreshChatHistory(query: query, sources: sources)
            return
        }
        #endif
        guard hasScannedChatHistory, let chatHistoryProvider else { return }
        let snapshot = await chatHistoryProvider.search(query: query, sources: sources)
        guard !Task.isCancelled, requestedChatHistoryQuery == query, requestedChatHistorySources == sources else { return }
        applyChatHistory(snapshot, query: query, sources: sources)
        await selectVisibleChat()
    }

    func refreshChatHistory(query: String, sources: Set<ChatThreadSource> = []) async {
        requestedChatHistoryQuery = query
        requestedChatHistorySources = sources
        let showsLoader = chatHistory.threads.isEmpty
        if showsLoader && !isChatHistoryLoading { isChatHistoryLoading = true }
        defer { if showsLoader { isChatHistoryLoading = false } }
        #if AI_MANAGER_PREVIEW
        if isDemo {
            let terms = query.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
            let all = scenario == .empty
                ? [] : (scenario == .historyStress ? DemoData.stressChatThreads : DemoData.chatThreads)
            let found = terms.isEmpty ? all : all.filter { thread in
                let text = [thread.title, thread.preview, thread.workingDirectory, thread.threadID]
                    .compactMap { $0 }.joined(separator: "\n").lowercased()
                return terms.allSatisfy(text.contains)
            }
            let matches = sources.isEmpty ? found : found.filter { sources.contains($0.appSource) }
            var demo = ChatHistorySnapshot(
                threads: matches,
                totalThreadCount: all.count,
                matchingThreadCount: matches.count)
            demo.sourceCounts = found.reduce(into: [:]) { $0[$1.appSource, default: 0] += 1 }
            applyChatHistory(demo, query: query, sources: sources)
            await selectVisibleChat()
            return
        }
        #endif
        guard let chatHistoryProvider else {
            let message = unavailableReason ?? "The chat library is unavailable."
            if chatHistoryError != message { chatHistoryError = message }
            return
        }
        do {
            await chatHistoryProvider.addClaudeRoots(
                Array(UsageHistory.claudeProfileHomes(accounts: status?.accounts ?? []).values))
            let snapshot = try await chatHistoryProvider.refresh(query: query, sources: sources)
            guard !Task.isCancelled else { return }
            hasScannedChatHistory = true
            applyChatHistory(snapshot, query: query, sources: sources)
            if chatHistoryError != nil { chatHistoryError = nil }
            await selectVisibleChat()
        } catch is CancellationError {
            return
        } catch {
            hasScannedChatHistory = true
            let message = "The chat library could not refresh. \(error.localizedDescription)"
            if chatHistoryError != message { chatHistoryError = message }
        }
    }

    private func applyChatHistory(_ snapshot: ChatHistorySnapshot, query: String, sources: Set<ChatThreadSource>) {
        guard appliedChatHistoryQuery != query
                || appliedChatHistorySources != sources
                || snapshot.sourceCounts != chatHistory.sourceCounts
                || snapshot.libraryRevision != chatHistory.libraryRevision
                || snapshot.totalThreadCount != chatHistory.totalThreadCount
                || snapshot.matchingThreadCount != chatHistory.matchingThreadCount
                || snapshot.skippedFileCount != chatHistory.skippedFileCount
                || snapshot.unreadableRecordCount != chatHistory.unreadableRecordCount
        else { return }
        chatHistory = snapshot
        appliedChatHistoryQuery = query
        appliedChatHistorySources = sources
    }

    func selectChat(_ id: String) async {
        guard selectedChatID != id || selectedChat?.thread.id != id else { return }
        selectedChatID = id
        selectedChat = nil
        chatPresentations = [:]
        selectedChatQuery = ""
        selectedChatFilter = .all
        isChatPageLoading = false
        await loadSelectedChat(id)
    }

    func searchChatMessages(query: String, filter: ChatMessageFilter) async {
        guard let id = selectedChatID,
              selectedChatQuery != query || selectedChatFilter != filter else { return }
        selectedChatQuery = query
        selectedChatFilter = filter
        await loadSelectedChat(id)
    }

    func loadMoreChatMessages() async {
        guard !isChatPageLoading, chatDetailTask == nil,
              let id = selectedChatID, selectedChat?.nextOffset != nil else { return }
        await loadSelectedChat(id, appending: true)
    }

    private func selectVisibleChat() async {
        let visible = chatHistory.threads
        if let selectedChatID {
            if let summary = visible.first(where: { $0.id == selectedChatID }),
               selectedChat?.thread != summary {
                await loadSelectedChat(selectedChatID)
            } else if requestedChatHistoryQuery.isEmpty, requestedChatHistorySources.isEmpty, selectedChat == nil,
                      !visible.isEmpty,
                      !visible.contains(where: { $0.id == selectedChatID }) {
                // The remembered conversation is gone: open the newest one instead.
                self.selectedChatID = visible[0].id
                await loadSelectedChat(visible[0].id)
            }
            return
        }
        guard !visible.isEmpty else {
            return
        }
        let nextID = visible[0].id
        selectedChatID = nextID
        await loadSelectedChat(nextID)
    }

    private func loadSelectedChat(_ id: String, appending: Bool = false) async {
        chatDetailTask?.cancel()
        chatSelectionGeneration += 1
        let generation = chatSelectionGeneration
        let previous = selectedChat
        let offset = appending ? previous?.nextOffset ?? 0 : 0
        let query = selectedChatQuery
        let filter = selectedChatFilter
        if appending { isChatPageLoading = true }
        let showsLoader = selectedChat == nil
        if showsLoader { isChatLoading = true }
        defer {
            if generation == chatSelectionGeneration { isChatPageLoading = false }
            if showsLoader, generation == chatSelectionGeneration { isChatLoading = false }
        }
        #if AI_MANAGER_PREVIEW
        if isDemo {
            let detail = DemoData.chatDetail(id).map { detail in
                let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
                let matches = detail.messages.filter {
                    filter.includes($0.role) && terms.allSatisfy($0.text.lowercased().contains)
                }
                return ChatThreadDetail(thread: detail.thread,
                    messages: matches, omittedMessageCount: 0, matchingMessageCount: matches.count)
            }
            chatPresentations = (try? await ChatMessagePresenter.render(messages: detail?.messages ?? [])) ?? [:]
            selectedChat = detail
            return
        }
        #endif
        guard let chatHistoryProvider else { return }
        let task = Task { try await chatHistoryProvider.page(for: id, offset: offset, query: query, filter: filter) }
        chatDetailTask = task
        do {
            let detail = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            let rendered = try await ChatMessagePresenter.render(messages: detail?.messages ?? [])
            guard !Task.isCancelled,
                  generation == chatSelectionGeneration,
                  selectedChatID == id else { return }
            if appending, let detail, let previous {
                chatPresentations.merge(rendered) { _, new in new }
                selectedChat = ChatThreadDetail(thread: detail.thread,
                    messages: previous.messages + detail.messages, omittedMessageCount: 0,
                    matchingMessageCount: detail.matchingMessageCount, nextOffset: detail.nextOffset)
            } else {
                chatPresentations = rendered
                if detail != selectedChat { selectedChat = detail }
            }
            chatDetailTask = nil
        } catch is CancellationError {
            return
        } catch {
            guard generation == chatSelectionGeneration else { return }
            chatDetailTask = nil
            let message = "The selected chat could not open. \(error.localizedDescription)"
            if chatHistoryError != message { chatHistoryError = message }
        }
    }
}
