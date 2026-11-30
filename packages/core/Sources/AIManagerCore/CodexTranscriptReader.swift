import Foundation

public enum ChatMessageRole: String, Sendable, Equatable {
    case user
    case assistant
    case tool
    case other

    public var displayName: String {
        switch self {
        case .user: "Prompt"
        case .assistant: "Response"
        case .tool: "Tool"
        case .other: "Other"
        }
    }
}

public struct ChatMessage: Identifiable, Sendable, Equatable {
    public let id: String
    public let role: ChatMessageRole
    public let text: String
    public let timestamp: Date?
    /// The model that was active for this message, when the transcript names one.
    public let model: String?

    public init(id: String, role: ChatMessageRole, text: String, timestamp: Date?, model: String? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.model = model
    }
}

public enum ChatThreadSource: String, Codable, Sendable, CaseIterable {
    case codex, cli, exec, app, chrome, subagent, vscode

    public var displayLabel: String {
        switch self {
        case .codex: "Codex"
        case .cli: "Codex CLI"
        case .exec: "Codex exec"
        case .app: "Codex app"
        case .chrome: "Codex Chrome"
        case .subagent: "Subagent"
        case .vscode: "VS Code"
        }
    }

    fileprivate static func resolve(_ payload: [String: Any]) -> Self {
        if let source = payload["source"] as? [String: Any], source["subagent"] != nil { return .subagent }
        switch (payload["originator"] as? String, payload["source"] as? String) {
        case ("codex-tui", "cli"): return .cli
        case ("codex_exec", "exec"): return .exec
        case ("Codex Desktop", "vscode"): return .app
        case ("codex-chrome-extension-sidepanel", _): return .chrome
        case ("codex-tui", "vscode"): return .vscode
        default: return .codex
        }
    }
}

public struct ChatThreadSummary: Identifiable, Sendable, Equatable {
    public let id: String
    public let threadID: String
    public let title: String
    public let preview: String
    public let workingDirectory: String?
    public let updatedAt: Date
    public let archived: Bool
    public let messageCount: Int
    public let fileByteCount: Int64
    public let source: URL
    public let unreadableRecordCount: Int
    public let totalTokens: Int64?
    public let appSource: ChatThreadSource
    public let model: String?

    public init(
        id: String,
        threadID: String,
        title: String,
        preview: String,
        workingDirectory: String?,
        updatedAt: Date,
        archived: Bool,
        messageCount: Int,
        fileByteCount: Int64,
        source: URL,
        unreadableRecordCount: Int,
        totalTokens: Int64? = nil,
        appSource: ChatThreadSource = .codex,
        model: String? = nil
    ) {
        self.id = id
        self.threadID = threadID
        self.title = title
        self.preview = preview
        self.workingDirectory = workingDirectory
        self.updatedAt = updatedAt
        self.archived = archived
        self.messageCount = messageCount
        self.fileByteCount = fileByteCount
        self.source = source
        self.unreadableRecordCount = unreadableRecordCount
        self.totalTokens = totalTokens
        self.appSource = appSource
        self.model = model
    }
}

/// Reads one Codex rollout transcript on demand. Prompt backup uses it; nothing is indexed or cached.
enum CodexTranscript {
    typealias FileSignature = CodexTokenScanner.FileSignature
    typealias Candidate = CodexTokenScanner.Candidate

    static func prompts(at url: URL) throws -> (ChatThreadSummary, [ChatMessage]) {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let candidate = Candidate(url: url, archived: false,
            signature: FileSignature(byteCount: Int64(values.fileSize ?? 0), modifiedAt: values.contentModificationDate ?? .distantPast))
        let parsed = try TranscriptParser.parse(candidate, includeMessages: true)
        guard parsed.summary.unreadableRecordCount == 0 else { throw BackupError.changed(url.lastPathComponent) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let messages = try parsed.references.filter { $0.role == .user }.map { reference in
            try Task.checkCancellation()
            guard let message = try TranscriptParser.message(reference, handle: handle, path: url.path) else {
                throw BackupError.changed(url.lastPathComponent)
            }
            return message
        }
        return (parsed.summary, messages)
    }
}

private struct TranscriptSummaryMessageState: Codable, Sendable {
    let sequence: Int
    let text: String
}

private struct TranscriptMessageStatsState: Codable, Sendable {
    let count: Int
    let meaningfulCount: Int
    let firstMeaningful: TranscriptSummaryMessageState?
    let lastMeaningful: TranscriptSummaryMessageState?
    let last: TranscriptSummaryMessageState?
}

private struct TranscriptParseState: Codable, Sendable {
    let parsedByteCount: Int64
    let boundaryByteCount: Int
    let boundaryDigest: String
    let endedAtRecordBoundary: Bool
    let sequence: Int
    let threadID: String?
    let workingDirectory: String?
    let latestDate: Date
    let responseUsers: TranscriptMessageStatsState
    let eventUsers: TranscriptMessageStatsState
    let assistants: TranscriptMessageStatsState
    let tools: TranscriptMessageStatsState
    let others: TranscriptMessageStatsState
    let unreadableRecords: Int
    let tokenTotals: CodexTokenScanner.Totals
    let inheritedHistory: Bool
    let hasSessionMetadata: Bool
    var currentModel: String? = nil
    var appSource: ChatThreadSource = .codex
}

private struct ChatMessageReference: Sendable {
    let sequence: Int
    let offset: UInt64
    let byteCount: Int
    let role: ChatMessageRole
    let timestamp: Date?
    let model: String?
}

private struct ParsedTranscript: Sendable {
    let summary: ChatThreadSummary
    let searchText: String
    let references: [ChatMessageReference]
    let parseState: TranscriptParseState?
    let parsedByteCount: Int64
    let wasIncremental: Bool
}

private enum TranscriptParser {
    private struct RawMessage {
        let sequence: Int
        let role: ChatMessageRole
        let text: String
        let timestamp: Date?
        var model: String? = nil
    }

    private struct MessageStats {
        var count = 0
        var first: RawMessage?
        var last: RawMessage?
        var meaningfulCount = 0
        var firstMeaningful: RawMessage?
        var lastMeaningful: RawMessage?
        var references: [ChatMessageReference] = []

        init() {}

        init(state: TranscriptMessageStatsState, role: ChatMessageRole) {
            count = state.count
            meaningfulCount = state.meaningfulCount
            firstMeaningful = state.firstMeaningful.map {
                RawMessage(sequence: $0.sequence, role: role, text: $0.text, timestamp: nil)
            }
            lastMeaningful = state.lastMeaningful.map {
                RawMessage(sequence: $0.sequence, role: role, text: $0.text, timestamp: nil)
            }
            last = state.last.map {
                RawMessage(sequence: $0.sequence, role: role, text: $0.text, timestamp: nil)
            }
        }

        mutating func record(_ message: RawMessage, offset: UInt64, byteCount: Int, indexed: Bool) {
            count += 1
            if first == nil { first = message }
            last = message
            if !ChatTitlePolicy.isBootstrapContext(message.text) {
                meaningfulCount += 1
                if firstMeaningful == nil { firstMeaningful = message }
                lastMeaningful = message
            }
            if indexed, message.role != .user || !ChatTitlePolicy.isBootstrapContext(message.text) {
                references.append(ChatMessageReference(sequence: message.sequence, offset: offset,
                    byteCount: byteCount, role: message.role, timestamp: message.timestamp, model: message.model))
            }
        }

        func persistentState() -> TranscriptMessageStatsState {
            func message(_ value: RawMessage?) -> TranscriptSummaryMessageState? {
                guard let value,
                      let text = ChatTitlePolicy.compact(value.text, maximumCharacters: 180)
                else { return nil }
                return TranscriptSummaryMessageState(sequence: value.sequence, text: text)
            }
            return TranscriptMessageStatsState(
                count: count,
                meaningfulCount: meaningfulCount,
                firstMeaningful: message(firstMeaningful),
                lastMeaningful: message(lastMeaningful),
                last: message(last))
        }
    }

    static func resumableState(
        candidate: CodexTranscript.Candidate,
        previousSignature: CodexTranscript.FileSignature?,
        previousState: TranscriptParseState?
    ) throws -> TranscriptParseState? {
        guard let previousSignature,
              let previousState,
              candidate.signature.byteCount > previousSignature.byteCount,
              previousState.parsedByteCount == previousSignature.byteCount,
              previousState.endedAtRecordBoundary,
              previousState.boundaryByteCount <= previousSignature.byteCount,
              let digest = try? boundaryDigest(
                url: candidate.url,
                endOffset: previousSignature.byteCount,
                byteCount: previousState.boundaryByteCount),
              digest == previousState.boundaryDigest
        else { return nil }
        return previousState
    }

    static func summary(
        path: String,
        archived: Bool,
        signature: CodexTranscript.FileSignature,
        state: TranscriptParseState
    ) -> ChatThreadSummary {
        let users = state.eventUsers.count > 0 ? state.eventUsers : state.responseUsers
        let lastMessage = [users.lastMeaningful, state.assistants.last]
            .compactMap { $0 }
            .max { $0.sequence < $1.sequence }
        let source = URL(fileURLWithPath: path)
        return ChatThreadSummary(
            id: path,
            threadID: state.threadID ?? source.deletingPathExtension().lastPathComponent,
            title: ChatTitlePolicy.resolvedTitle(
                explicitName: nil,
                databaseTitle: nil,
                transcriptTitle: users.firstMeaningful?.text,
                workingDirectory: state.workingDirectory),
            preview: ChatTitlePolicy.meaningfulCompact(
                lastMessage?.text, maximumCharacters: 180)
                ?? ChatTitlePolicy.projectLabel(workingDirectory: state.workingDirectory),
            workingDirectory: state.workingDirectory,
            updatedAt: state.latestDate,
            archived: archived,
            messageCount: users.meaningfulCount
                + state.assistants.count
                + state.tools.count
                + state.others.count,
            fileByteCount: signature.byteCount,
            source: source,
            unreadableRecordCount: state.unreadableRecords,
            totalTokens: state.inheritedHistory ? nil : state.tokenTotals.display,
            appSource: state.appSource, model: state.currentModel)
    }

    static func parse(
        _ candidate: CodexTranscript.Candidate,
        includeMessages: Bool,
        resuming state: TranscriptParseState? = nil
    ) throws -> ParsedTranscript {
        let startOffset = state?.parsedByteCount ?? 0
        let reader = try JSONLReader(url: candidate.url, startingAt: UInt64(startOffset))
        let fractionalDateParser: ISO8601DateFormatter?
        let wholeSecondDateParser: ISO8601DateFormatter?
        do {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            fractionalDateParser = fractional
            let wholeSecond = ISO8601DateFormatter()
            wholeSecond.formatOptions = [.withInternetDateTime]
            wholeSecondDateParser = wholeSecond
        }
        var tokenTotals = state?.tokenTotals ?? CodexTokenScanner.Totals()
        var currentModel = state?.currentModel
        var appSource = state?.appSource ?? .codex
        var inheritedHistory = state?.inheritedHistory ?? false
        var hasSessionMetadata = state?.hasSessionMetadata ?? false
        var threadID = state?.threadID
        var workingDirectory = state?.workingDirectory
        var latestDate = max(state?.latestDate ?? .distantPast, candidate.signature.modifiedAt)
        var responseUsers = state.map {
            MessageStats(state: $0.responseUsers, role: .user)
        } ?? MessageStats()
        var eventUsers = state.map {
            MessageStats(state: $0.eventUsers, role: .user)
        } ?? MessageStats()
        var assistants = state.map {
            MessageStats(state: $0.assistants, role: .assistant)
        } ?? MessageStats()
        var tools = state.map {
            MessageStats(state: $0.tools, role: .tool)
        } ?? MessageStats()
        var others = state.map {
            MessageStats(state: $0.others, role: .other)
        } ?? MessageStats()
        var unreadableRecords = state?.unreadableRecords ?? 0
        var sequence = state?.sequence ?? 0

        while let rawRecord = try reader.next() {
            sequence += 1
            if sequence.isMultiple(of: 64) { try Task.checkCancellation() }
            var record = rawRecord
            if sequence == 1, record.starts(with: [0xEF, 0xBB, 0xBF]) {
                record.removeFirst(3)
            }
            guard record.count <= 64 * 1_024 * 1_024 else {
                tokenTotals.complete = false
                continue
            }
            if record.count > 64 * 1_024, !mayContainVisibleMessage(record) { continue }
            guard let object = try? JSONSerialization.jsonObject(with: record) as? [String: Any]
            else {
                unreadableRecords += 1
                continue
            }
            let type = object["type"] as? String
            let payload = object["payload"] as? [String: Any]
            let tokenEvent = type == "event_msg" && payload?["type"] as? String == "token_count"
            let timestamp = includeMessages || tokenEvent ? parseDate(
                object["timestamp"], fractional: fractionalDateParser,
                wholeSecond: wholeSecondDateParser) : nil
            if let timestamp, timestamp > latestDate { latestDate = timestamp }
            if type == "session_meta", let payload = object["payload"] as? [String: Any] {
                guard !hasSessionMetadata else { continue }
                hasSessionMetadata = true
                appSource = ChatThreadSource.resolve(payload)
                threadID = nonempty(payload["id"] as? String)
                    ?? nonempty(payload["session_id"] as? String)
                    ?? threadID
                workingDirectory = nonempty(payload["cwd"] as? String) ?? workingDirectory
                inheritedHistory = CodexTokenScanner.inherited(payload)
                continue
            }

            if type == "turn_context" {
                if let model = nonempty(payload?["model"] as? String) { currentModel = String(model.prefix(256)) }
                continue
            }

            if tokenEvent {
                _ = tokenTotals.observe(object, at: timestamp, inherited: inheritedHistory)
                continue
            }

            if threadID == nil, sequence == 1 {
                threadID = nonempty(object["id"] as? String)
            }

            if type == "event_msg", let payload = object["payload"] as? [String: Any],
               payload["type"] as? String == "user_message",
               let text = nonempty(payload["message"] as? String)
            {
                let message = RawMessage(
                    sequence: sequence, role: .user, text: text, timestamp: timestamp, model: currentModel)
                eventUsers.record(message, offset: reader.lastRecordOffset,
                    byteCount: rawRecord.count, indexed: includeMessages)
                continue
            }

            let messageObject: [String: Any]?
            if type == "response_item" {
                messageObject = object["payload"] as? [String: Any]
            } else if type == "message" {
                messageObject = object
            } else {
                messageObject = nil
            }
            guard let messageObject else { continue }
            let itemType = messageObject["type"] as? String ?? type
            if itemType == "message" || type == "message" {
                guard let roleName = messageObject["role"] as? String,
                      let role = ChatMessageRole(rawValue: roleName),
                      let text = messageText(messageObject), !text.isEmpty
                else { continue }
                let message = RawMessage(
                    sequence: sequence, role: role, text: text, timestamp: timestamp, model: currentModel)
                switch role {
                case .user:
                    responseUsers.record(message, offset: reader.lastRecordOffset,
                        byteCount: rawRecord.count, indexed: includeMessages)
                case .assistant:
                    assistants.record(message, offset: reader.lastRecordOffset,
                        byteCount: rawRecord.count, indexed: includeMessages)
                case .tool:
                    tools.record(message, offset: reader.lastRecordOffset,
                        byteCount: rawRecord.count, indexed: includeMessages)
                case .other:
                    others.record(message, offset: reader.lastRecordOffset,
                        byteCount: rawRecord.count, indexed: includeMessages)
                }
                continue
            }
            if let text = toolText(messageObject, type: itemType) {
                let message = RawMessage(
                    sequence: sequence, role: .tool, text: text, timestamp: timestamp, model: currentModel)
                tools.record(message, offset: reader.lastRecordOffset,
                    byteCount: rawRecord.count, indexed: includeMessages)
                continue
            }
            if itemType == "reasoning", let text = reasoningSummary(messageObject) {
                let message = RawMessage(
                    sequence: sequence, role: .other, text: text, timestamp: timestamp, model: currentModel)
                others.record(message, offset: reader.lastRecordOffset,
                    byteCount: rawRecord.count, indexed: includeMessages)
            }
        }

        let users = eventUsers.count > 0 ? eventUsers : responseUsers
        let lastMessage = [users.lastMeaningful, assistants.last]
            .compactMap { $0 }
            .max { $0.sequence < $1.sequence }
        let resolvedThreadID = threadID ?? candidate.url.deletingPathExtension().lastPathComponent
        let title = ChatTitlePolicy.resolvedTitle(
            explicitName: nil,
            databaseTitle: nil,
            transcriptTitle: users.firstMeaningful?.text,
            workingDirectory: workingDirectory)
        let preview = ChatTitlePolicy.meaningfulCompact(
            lastMessage?.text, maximumCharacters: 180)
            ?? ChatTitlePolicy.projectLabel(workingDirectory: workingDirectory)
        let path = candidate.url.path
        let summary = ChatThreadSummary(
            id: path,
            threadID: resolvedThreadID,
            title: title,
            preview: preview,
            workingDirectory: workingDirectory,
            updatedAt: latestDate,
            archived: candidate.archived,
            messageCount: users.meaningfulCount + assistants.count + tools.count + others.count,
            fileByteCount: candidate.signature.byteCount,
            source: candidate.url,
            unreadableRecordCount: unreadableRecords,
            totalTokens: inheritedHistory ? nil : tokenTotals.display,
            appSource: appSource, model: currentModel)
        let references = (users.references + assistants.references + tools.references + others.references)
            .sorted { $0.sequence < $1.sequence }
        let searchText = [title, preview, workingDirectory, resolvedThreadID]
            .compactMap { $0 }
            .joined(separator: "\n")
            .lowercased()
        let current = try? candidate.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let unchanged = Int64(current?.fileSize ?? -1) == candidate.signature.byteCount
            && current?.contentModificationDate == candidate.signature.modifiedAt
        let parsedByteCount = max(0, candidate.signature.byteCount - startOffset)
        let parseState: TranscriptParseState?
        if !includeMessages, unchanged {
            let boundaryByteCount = min(4_096, Int(candidate.signature.byteCount))
            parseState = TranscriptParseState(
                parsedByteCount: candidate.signature.byteCount,
                boundaryByteCount: boundaryByteCount,
                boundaryDigest: try boundaryDigest(
                    url: candidate.url,
                    endOffset: candidate.signature.byteCount,
                    byteCount: boundaryByteCount),
                endedAtRecordBoundary: reader.lastRecordEndedWithNewline,
                sequence: sequence,
                threadID: threadID,
                workingDirectory: workingDirectory,
                latestDate: latestDate,
                responseUsers: responseUsers.persistentState(),
                eventUsers: eventUsers.persistentState(),
                assistants: assistants.persistentState(),
                tools: tools.persistentState(),
                others: others.persistentState(),
                unreadableRecords: unreadableRecords,
                tokenTotals: tokenTotals,
                inheritedHistory: inheritedHistory,
                hasSessionMetadata: hasSessionMetadata,
                currentModel: currentModel,
                appSource: appSource)
        } else {
            parseState = nil
        }
        return ParsedTranscript(
            summary: summary, searchText: searchText, references: references,
            parseState: parseState,
            parsedByteCount: parsedByteCount,
            wasIncremental: state != nil)
    }

    private static func boundaryDigest(
        url: URL,
        endOffset: Int64,
        byteCount: Int
    ) throws -> String {
        guard endOffset >= 0,
              byteCount >= 0,
              Int64(byteCount) <= endOffset
        else { throw AIManagerError.sourceChanged }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(endOffset - Int64(byteCount)))
        guard let data = try handle.read(upToCount: byteCount), data.count == byteCount else {
            throw AIManagerError.sourceChanged
        }
        return CoreSupport.digest(data)
    }

    static func message(_ reference: ChatMessageReference, handle: FileHandle, path: String) throws -> ChatMessage? {
        try handle.seek(toOffset: reference.offset)
        guard var data = try handle.read(upToCount: reference.byteCount), data.count == reference.byteCount else {
            return nil
        }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data.removeFirst(3) }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let payload = object["payload"] as? [String: Any]
        let messageObject = object["type"] as? String == "response_item" ? payload : object
        let text: String?
        if object["type"] as? String == "event_msg", reference.role == .user {
            text = payload?["message"] as? String
        } else if let messageObject {
            if messageObject["type"] as? String == "message" {
                text = messageText(messageObject)
            } else {
                switch reference.role {
                case .user, .assistant: text = messageText(messageObject)
                case .tool: text = toolText(messageObject, type: messageObject["type"] as? String)
                case .other: text = reasoningSummary(messageObject)
                }
            }
        } else { text = nil }
        guard let text else { return nil }
        return ChatMessage(id: "\(path)#\(reference.sequence)", role: reference.role,
            text: text, timestamp: reference.timestamp, model: reference.model)
    }

    private static func messageText(_ object: [String: Any]) -> String? {
        if let text = nonempty(object["content"] as? String) { return text }
        guard let content = object["content"] as? [[String: Any]] else { return nil }
        let pieces = content.compactMap { item -> String? in
            guard let type = item["type"] as? String,
                  type == "input_text" || type == "output_text" || type == "text"
            else { return nil }
            return nonempty(item["text"] as? String)
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: "\n")
    }

    private static func toolText(_ object: [String: Any], type: String?) -> String? {
        let title: String
        let body: String?
        switch type {
        case "function_call":
            title = nonempty(object["name"] as? String) ?? "Function call"
            body = nonempty(object["arguments"] as? String)
        case "custom_tool_call":
            title = nonempty(object["name"] as? String) ?? "Tool call"
            body = nonempty(object["input"] as? String)
        case "function_call_output", "custom_tool_call_output":
            title = "Tool result"
            body = nonempty(object["output"] as? String)
        case "local_shell_call":
            title = "Shell command"
            guard let action = object["action"] as? [String: Any] else { return title }
            if let command = nonempty(action["command"] as? String) {
                body = command
            } else if let command = action["command"] as? [String] {
                body = nonempty(command.joined(separator: " "))
            } else {
                body = nil
            }
        case "web_search_call":
            title = "Web search"
            if let action = object["action"] as? [String: Any] {
                body = nonempty(action["query"] as? String)
                    ?? nonempty(action["url"] as? String)
            } else {
                body = nonempty(object["query"] as? String)
            }
        default:
            return nil
        }
        return body.map { "\(title)\n\($0)" } ?? title
    }

    private static func reasoningSummary(_ object: [String: Any]) -> String? {
        guard let summary = object["summary"] as? [[String: Any]] else { return nil }
        let pieces = summary.compactMap { item -> String? in
            guard let type = item["type"] as? String,
                  type == "summary_text" || type == "text"
            else { return nil }
            return nonempty(item["text"] as? String)
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: "\n")
    }

    private static func parseDate(
        _ value: Any?,
        fractional: ISO8601DateFormatter?,
        wholeSecond: ISO8601DateFormatter?
    ) -> Date? {
        guard let value = value as? String else { return nil }
        return fractional?.date(from: value) ?? wholeSecond?.date(from: value)
    }

    private static func mayContainVisibleMessage(_ record: Data) -> Bool {
        let markers = ["session_meta", "turn_context", "user_message", "message", "user", "assistant",
            "function_call", "function_call_output", "custom_tool_call", "custom_tool_call_output",
            "local_shell_call", "web_search_call", "reasoning"].map { Data("\"\($0)\"".utf8) }
        return markers.contains { record.range(of: $0) != nil }
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

}

enum ChatTitlePolicy {
    static func resolvedTitle(
        explicitName: String?,
        databaseTitle: String?,
        transcriptTitle: String?,
        workingDirectory: String?
    ) -> String {
        if let explicitName = compact(explicitName, maximumCharacters: 96) {
            return explicitName
        }
        return meaningfulCompact(databaseTitle, maximumCharacters: 96)
            ?? meaningfulCompact(transcriptTitle, maximumCharacters: 96)
            ?? projectLabel(workingDirectory: workingDirectory)
    }

    static func meaningfulCompact(_ value: String?, maximumCharacters: Int) -> String? {
        guard let value = nonempty(value), !isBootstrapContext(value) else { return nil }
        return compact(value, maximumCharacters: maximumCharacters)
    }

    static func projectLabel(workingDirectory: String?) -> String {
        guard let workingDirectory = nonempty(workingDirectory) else { return "Untitled chat" }
        let project = URL(fileURLWithPath: workingDirectory).lastPathComponent
        guard !project.isEmpty, project != "/" else { return "Untitled chat" }
        return "Conversation in \(project)"
    }

    static func isBootstrapContext(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefixes = [
            "# agents.md instructions for ",
            "<instructions>",
            "# global codex instructions",
            "<environment_context>",
            "<skills_instructions>",
            "<permissions instructions>",
        ]
        if prefixes.contains(where: normalized.hasPrefix) { return true }
        return normalized.hasPrefix("you are codex")
            && normalized.contains("system, developer, and direct user instructions")
    }

    static func nonempty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func compact(_ value: String?, maximumCharacters: Int) -> String? {
        guard let value = nonempty(value) else { return nil }
        let compacted = value
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !compacted.isEmpty else { return nil }
        if compacted.count <= maximumCharacters { return compacted }
        return String(compacted.prefix(maximumCharacters - 1)) + "…"
    }
}
