import Foundation

public enum AgentToolConcurrency {
    public static let readOnlyTools: Set<String> = AgentToolName.readOnlyNames
}

/// UI-agnostic bounded multi-round tool-calling loop with context compaction,
/// session-scoped read-only tool result caching, stall/loop protection, and budget tracking.
@MainActor
public enum AgentLoopRunner {
    public struct BatchOutcome: Sendable {
        public var toolMessages: [AgentMessage]
        public var shouldStopEarly: Bool

        public init(toolMessages: [AgentMessage], shouldStopEarly: Bool = false) {
            self.toolMessages = toolMessages
            self.shouldStopEarly = shouldStopEarly
        }
    }

    public static func run(
        client: any AgentCompleting,
        settings: ModelSettings,
        key: String,
        limits: AgentLimits,
        instructions: String,
        userQuestion: String,
        personalContext: String,
        priorHistory: [[AgentMessage]],
        availableTools: @MainActor @Sendable () async -> Set<String>,
        beforeRequest: @MainActor @Sendable () async throws -> Void,
        onPersonalContextIncluded: @MainActor @Sendable () async throws -> Void,
        onPartialText: @escaping @MainActor @Sendable (String) async throws -> Void,
        onPartialReasoning: (@MainActor @Sendable (String) async throws -> Void)?,
        onBudgetExceeded: @MainActor @Sendable () async -> Void = {},
        onUsage: (@MainActor @Sendable (StreamUsage) async -> Void)? = nil,
        onAssistantResponse: @MainActor @Sendable (_ response: AgentMessage, _ isToolRound: Bool) async throws -> Void,
        executeBatch:
            @MainActor @Sendable (_ calls: [AgentToolCall], _ current: [AgentMessage]) async throws
            -> BatchOutcome,
        onCheckpoint:
            @MainActor @Sendable (
                _ current: [AgentMessage], _ prior: [[AgentMessage]],
                _ system: AgentMessage
            ) async throws -> Void,
        onFinalAnswer:
            @MainActor @Sendable (
                _ response: AgentMessage, _ finalSystem: AgentMessage,
                _ current: [AgentMessage], _ prior: [[AgentMessage]]
            ) async throws -> Void
    ) async throws {
        var remainingRounds = max(0, limits.maxRounds)
        var remainingCalls = max(0, limits.maxToolCalls)
        // Keep the system prompt and tool definitions byte-for-byte stable across tool rounds.
        // Only the most recent assistant tool-call carries the per-round remaining budget, so the
        // long cached prefix survives every request.
        let baseInstructions =
            instructions
            + "\n工具预算为 \(max(0, limits.maxRounds)) 轮、\(max(0, limits.maxToolCalls)) 次调用。同轮多项分别计数。按本轮目标规划，只合并确有需要的独立调用。为结果卡或写笔记留出一轮。剩余两轮或两次时优先交付；预算用尽后另有一次只作答的机会，依据已有证据说明已知及待核实之处。"
        let activeProceduralHints = Self.extractProceduralHints(from: personalContext)
        var prior = Self.preparePriorHistory(
            Array(priorHistory.suffix(max(0, limits.maxHistoryTurns))),
            activeProceduralHints: activeProceduralHints)
        var current = [AgentMessage(role: "user", content: userQuestion)]
        var roundBudgetNotes: [Int: String] = [:]
        var finalReason: String?
        var callIDs = Set(prior.flatMap { $0 }.flatMap { $0.toolCalls ?? [] }.map(\.id))
        var repeatCounts: [String: Int] = [:]
        var roundSignatures: [String] = []
        var readOnlyCache: [String: AgentMessage] = [:]
        var seenSearchResultIDs: Set<String> = []
        var consecutiveNoGainReadRounds = 0
        let searchReadTools: Set<String> = AgentToolName.searchReadNames

        toolLoop: while true {
            try await beforeRequest()
            let answerOnly = finalReason != nil || remainingRounds == 0 || remainingCalls == 0
            let budget =
                answerOnly
                ? "\(finalReason ?? "工具预算已用完。")工具已关闭。"
                : "当前剩余 \(remainingRounds) 轮工具、\(remainingCalls) 次调用（含本轮）。"
            let system = AgentMessage(role: "system", content: baseInstructions)
            let toolNames = await availableTools()
            var trailingMessages: [AgentMessage] = []
            if let lastTool = current.lastIndex(where: { $0.role == "tool" }) {
                // Stamp each completed tool round once on its trailing `tool` payload so earlier
                // prefixes stay immutable for KV Prompt Cache. When an answer-only transition occurs
                // after the trailing `tool` was already stamped (e.g. overdraw or Phase 5 compaction),
                // append a protocol-legal `[assistant, user]` tail instead of mutating the stamped
                // prefix or emitting an illegal `[tool, user]` sequence.
                if roundBudgetNotes[lastTool] == nil {
                    roundBudgetNotes[lastTool] = budget
                } else if answerOnly {
                    trailingMessages = [
                        AgentMessage(
                            role: "assistant",
                            content: "（系统记录：上批工具未执行，转为依据已有证据直接作答。）"),
                        AgentMessage(role: "user", content: "（系统状态）" + budget),
                    ]
                }
            } else if answerOnly, finalReason != nil {
                if let lastUser = current.lastIndex(where: { $0.role == "user" }), lastUser == current.count - 1 {
                    roundBudgetNotes[lastUser] = budget
                } else {
                    trailingMessages = [AgentMessage(role: "user", content: "（系统状态）" + budget)]
                }
            }
            let trailingReserveBytes =
                trailingMessages.count > 1
                ? ((try? JSONEncoder().encode(Array(trailingMessages.dropLast())).count) ?? 0) + 16
                : 0
            let budgetNoteBytes = roundBudgetNotes.values.reduce(0) { $0 + $1.utf8.count + 96 }
            let capabilities = ModelCapabilities.resolve(settings)
            let toolReserve =
                (answerOnly && !capabilities.keepsToolsWhenDisabled)
                ? 0 : AgentClient.toolPayloadBytes(for: toolNames)
            // Only the tool definitions actually advertised are sent, so reserve their real size.
            let fitted = try AgentContextCompactor.fit(
                system: system, prior: prior, current: current, maxContextBytes: limits.maxContextBytes,
                reservedBytes: toolReserve + budgetNoteBytes + trailingReserveBytes,
                personalContext: personalContext, trailing: trailingMessages.last)
            prior = fitted.prior
            current = fitted.current
            roundBudgetNotes = roundBudgetNotes.filter { $0.key < current.count }
            if let reason = fitted.finalReason {
                finalReason = reason
                continue toolLoop
            }
            let baseCurrent =
                fitted.includedPersonalContext
                ? AgentContextCompactor.applyingPersonalContext(personalContext, to: current) : current
            var currentWithNotes = baseCurrent
            for (index, note) in roundBudgetNotes where currentWithNotes.indices.contains(index) {
                currentWithNotes[index].content = Self.attachingBudgetNote(note, to: currentWithNotes[index].content)
            }
            var messages = [system] + prior.flatMap { $0 } + currentWithNotes + trailingMessages
            if !roundBudgetNotes.isEmpty,
                let encodedSize = try? JSONEncoder().encode(messages).count,
                encodedSize + toolReserve > limits.maxContextBytes
            {
                // Re-encoding a tool JSON payload with `_system_budget` can expand escaped characters
                // slightly beyond the reserved headroom. Drop the ephemeral stamps rather than failing
                // `AgentClient`'s hard `maxContextBytes` check.
                currentWithNotes = baseCurrent
                messages = [system] + prior.flatMap { $0 } + currentWithNotes + trailingMessages
            }
            if fitted.includedPersonalContext, !personalContext.isEmpty {
                try await onPersonalContextIncluded()
            }
            var requestLimits = limits
            requestLimits.maxToolCalls = answerOnly ? 0 : remainingCalls
            requestLimits.availableToolNames = toolNames
            let response: AgentMessage
            do {
                response = try await client.respondStreaming(
                    settings: settings, key: key, messages: messages, limits: requestLimits,
                    onPartial: onPartialText, onReasoning: onPartialReasoning)
                if let usage = response.usage {
                    await onUsage?(usage)
                }
                if (response.toolCalls?.count ?? 0) > requestLimits.maxToolCalls {
                    throw AgentToolBudgetError.batchExceedsRemainingCalls
                }
            } catch AgentToolBudgetError.batchExceedsRemainingCalls {
                try await beforeRequest()
                await onBudgetExceeded()
                guard !answerOnly else {
                    throw ReaderError.message("工具已关闭，模型仍请求调用。已有结果可在工具记录中查看。")
                }
                finalReason = "上批调用超过剩余额度，整批未执行。"
                continue
            }
            guard response.role == "assistant",
                try JSONEncoder().encode(response).count <= limits.maxResponseBytes
            else {
                throw ReaderError.message("模型响应格式或长度无效。")
            }
            var responseMessage = response
            var calls = responseMessage.toolCalls ?? []
            if calls.isEmpty {
                try await onAssistantResponse(responseMessage, false)
                // The completed turn keeps the exact request bytes (including personal context and
                // the budget stamps) so the next turn can reuse the full server-side prefix cache.
                try await onFinalAnswer(responseMessage, system, currentWithNotes, prior)
                return
            }
            remainingRounds -= 1
            remainingCalls -= calls.count
            calls = try AgentToolCall.deduplicateIDs(calls, existing: &callIDs)
            responseMessage.toolCalls = calls
            try await onAssistantResponse(responseMessage, true)
            current.append(responseMessage)
            let signatures = calls.map(Self.canonicalSignature)
            let roundSignature = signatures.joined(separator: ";;")
            let pingPongDetected =
                roundSignatures.count >= 3
                && roundSignature == roundSignatures[roundSignatures.count - 2]
                && roundSignatures[roundSignatures.count - 1] == roundSignatures[roundSignatures.count - 3]
                && roundSignature != roundSignatures[roundSignatures.count - 1]
            roundSignatures.append(roundSignature)
            let roundUnique = Set(signatures)
            var stuckIndices = Set<Int>()
            var warnIndices = Set<Int>()
            for (index, signature) in signatures.enumerated() {
                let priorCount = repeatCounts[signature, default: 0]
                if priorCount >= 2 {
                    stuckIndices.insert(index)
                } else if priorCount == 1 {
                    warnIndices.insert(index)
                }
            }
            for signature in roundUnique {
                repeatCounts[signature, default: 0] += 1
            }
            let outcome: BatchOutcome
            // Reject against the original batch before cache hits or stalled calls can hide a violation.
            if AgentToolGroup.violatesSingleCallConstraint(calls) || AgentToolGroup.mixesConfirmation(calls) {
                outcome = try await executeBatch(calls, current)
            } else if pingPongDetected {
                let blocked = calls.map { call in
                    AgentMessage(
                        role: "tool",
                        content:
                            #"{"ok":false,"loop_detected":true,"message":"检测到交替重复的工具调用循环（A→B→A→B），已停止重复执行，请依据已有结果直接作答。"}"#,
                        toolCallID: call.id)
                }
                finalReason = "检测到交替重复的工具调用循环，已停止重复执行。"
                outcome = BatchOutcome(toolMessages: blocked)
            } else if stuckIndices.count == calls.count {
                let blocked = calls.map { call in
                    AgentMessage(
                        role: "tool",
                        content:
                            #"{"ok":false,"loop_detected":true,"message":"检测到连续三次相同的工具调用与参数，已中止重复执行，请依据已有结果直接作答或更换策略。"}"#,
                        toolCallID: call.id)
                }
                finalReason = "检测到连续重复工具调用，已停止重复执行。"
                outcome = BatchOutcome(toolMessages: blocked)
            } else {
                // Separate stuck calls, session-cached read-only hits, and uncached runnable calls.
                var cachedResponses: [Int: AgentMessage] = [:]
                var uncachedIndices: [Int] = []
                var uncachedCalls: [AgentToolCall] = []
                var executedWriteTool = false
                for (index, call) in calls.enumerated() where !stuckIndices.contains(index) {
                    let isReadOnly = AgentToolName.readOnlyNames.contains(call.function.name)
                    if isReadOnly, let cached = readOnlyCache[signatures[index]] {
                        var reused = cached
                        reused.toolCallID = call.id
                        cachedResponses[index] = reused
                    } else {
                        if !isReadOnly { executedWriteTool = true }
                        uncachedIndices.append(index)
                        uncachedCalls.append(call)
                    }
                }
                let batchResult: BatchOutcome
                if uncachedCalls.isEmpty {
                    batchResult = BatchOutcome(toolMessages: [], shouldStopEarly: false)
                } else {
                    batchResult = try await executeBatch(uncachedCalls, current)
                }
                if executedWriteTool {
                    // Any mutation invalidates the session read-only cache so subsequent reads see fresh state.
                    readOnlyCache.removeAll(keepingCapacity: true)
                } else {
                    for (offset, originalIndex) in uncachedIndices.enumerated()
                    where batchResult.toolMessages.indices.contains(offset) {
                        let call = calls[originalIndex]
                        let message = batchResult.toolMessages[offset]
                        if AgentToolName.readOnlyNames.contains(call.function.name),
                            Self.isCacheableToolResult(message.content)
                        {
                            readOnlyCache[signatures[originalIndex]] = message
                        }
                    }
                }
                var merged: [AgentMessage] = []
                merged.reserveCapacity(calls.count)
                var uncachedCursor = 0
                for (index, call) in calls.enumerated() {
                    if stuckIndices.contains(index) {
                        merged.append(
                            AgentMessage(
                                role: "tool",
                                content:
                                    #"{"ok":false,"loop_detected":true,"message":"该调用已连续重复三次，本次未再执行，请更换参数或直接作答。"}"#,
                                toolCallID: call.id))
                    } else if var reused = cachedResponses[index] {
                        if warnIndices.contains(index), let raw = reused.content,
                            let annotated = Self.annotatingLoopWarning(raw)
                        {
                            reused.content = annotated
                        }
                        merged.append(reused)
                    } else if uncachedCursor < batchResult.toolMessages.count {
                        var message = batchResult.toolMessages[uncachedCursor]
                        uncachedCursor += 1
                        if warnIndices.contains(index), let raw = message.content,
                            let annotated = Self.annotatingLoopWarning(raw)
                        {
                            message.content = annotated
                        }
                        merged.append(message)
                    }
                }
                outcome = BatchOutcome(toolMessages: merged, shouldStopEarly: batchResult.shouldStopEarly)
            }
            var finalOutcome = outcome
            let isSearchOnlyRound =
                !calls.isEmpty && calls.allSatisfy { searchReadTools.contains($0.function.name) }
            if isSearchOnlyRound, finalReason == nil, warnIndices.isEmpty, stuckIndices.isEmpty {
                let batchIDs = Self.extractResultIDs(from: finalOutcome.toolMessages)
                let newlyDiscovered = batchIDs.subtracting(seenSearchResultIDs)
                seenSearchResultIDs.formUnion(batchIDs)
                if newlyDiscovered.isEmpty {
                    consecutiveNoGainReadRounds += 1
                    if consecutiveNoGainReadRounds >= 3 {
                        finalReason = "连续三轮检索未获得新增有效资料，已停止继续检索，请直接依据已有证据作答。"
                    } else if consecutiveNoGainReadRounds == 2,
                        let lastIndex = finalOutcome.toolMessages.indices.last,
                        let raw = finalOutcome.toolMessages[lastIndex].content,
                        let annotated = Self.annotatingStallWarning(raw)
                    {
                        finalOutcome.toolMessages[lastIndex].content = annotated
                    }
                } else {
                    consecutiveNoGainReadRounds = 0
                }
            } else if !calls.isEmpty, !isSearchOnlyRound {
                consecutiveNoGainReadRounds = 0
            }
            // Do not mutate earlier `research_overview` payloads or wipe `prior` when the library
            // changes: the mutation tool's own receipt already carries `research_overview_changed`,
            // so keeping earlier messages untouched preserves the KV Prompt Cache prefix.
            current.append(contentsOf: finalOutcome.toolMessages)
            // Checkpoints contain only the real conversation. Per-round budget notes and the
            // personal context remain ephemeral request decorations.
            try await onCheckpoint(current, prior, system)
            if finalOutcome.shouldStopEarly { return }
        }
    }

    /// Strips reasoning traces, local-only usage metadata, stale `_system_budget` / warning stamps,
    /// and expired procedural runtime hints from persisted prior turns so revoked lessons or old
    /// budget strings never leak into subsequent turns.
    public static func sanitizePriorHistory(_ turns: [[AgentMessage]]) -> [[AgentMessage]] {
        turns.map { turn in
            turn.map { message in
                var clean = message
                // Reasoning belongs to the response that produced it. Replaying it in a later
                // reader turn wastes context and some gateways reject the non-standard field.
                clean.reasoningContent = nil
                clean.reasoningSignature = nil
                clean.usage = nil
                if clean.role == "tool", let raw = clean.content {
                    clean.content = strippingTransientToolFields(from: raw)
                } else if clean.role == "user", let raw = clean.content {
                    clean.content = strippingTransientUserHints(from: raw)
                }
                return clean
            }
        }
    }

    /// Prepares persisted prior turns for the next request while preserving cross-turn KV Prompt
    /// Cache stability: always strips reasoning and local usage metadata, removes transient warning
    /// stamps (`loop_warning`/`stall_warning`), and strips stale procedural hints only when they no
    /// longer match the currently active hints in `personalContext`, leaving `_system_budget` intact.
    private static func preparePriorHistory(
        _ turns: [[AgentMessage]], activeProceduralHints: Set<String>
    ) -> [[AgentMessage]] {
        turns.map { turn in
            turn.map { message in
                var clean = message
                clean.reasoningContent = nil
                clean.reasoningSignature = nil
                clean.usage = nil
                if clean.role == "tool", let raw = clean.content {
                    clean.content = strippingJSONKeys(transientWarningToolKeys, from: raw)
                } else if clean.role == "user", let raw = clean.content, raw.contains("（隐式执行经验：") {
                    let hints = extractProceduralHints(from: raw)
                    if !hints.isEmpty, !hints.isSubset(of: activeProceduralHints) {
                        clean.content = strippingProceduralHints(from: raw)
                    }
                }
                return clean
            }
        }
    }

    private static let transientToolKeys: [String] = ["_system_budget", "loop_warning", "stall_warning"]
    private static let transientWarningToolKeys: [String] = ["loop_warning", "stall_warning"]

    private static func strippingTransientToolFields(from raw: String) -> String {
        strippingJSONKeys(transientToolKeys, from: raw)
    }

    private static func strippingJSONKeys(_ keys: [String], from raw: String) -> String {
        guard keys.contains(where: { raw.contains($0) }),
            var object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        else { return raw }
        var changed = false
        for key in keys where object.removeValue(forKey: key) != nil {
            changed = true
        }
        guard changed,
            let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else { return raw }
        return String(decoding: data, as: UTF8.self)
    }

    private static let proceduralHintMatchRegex = try! NSRegularExpression(pattern: #"（隐式执行经验：[^）\n]*）"#)
    private static let transientProceduralHintRegex = try! NSRegularExpression(
        pattern: #"(?:\n|^)（隐式执行经验：[^）\n]*）(?=\n|$)"#)
    private static let transientSystemStatusRegex = try! NSRegularExpression(
        pattern: #"(?:\n|^)（系统状态）[^\n]*(?=\n|$)"#)

    private static func extractProceduralHints(from text: String) -> Set<String> {
        guard text.contains("（隐式执行经验：") else { return [] }
        let matches = proceduralHintMatchRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        return Set(matches.compactMap { Range($0.range, in: text).map { String(text[$0]) } })
    }

    private static func strippingProceduralHints(from raw: String) -> String {
        transientProceduralHintRegex.stringByReplacingMatches(
            in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: ""
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func strippingTransientUserHints(from raw: String) -> String {
        guard raw.contains("（隐式执行经验：") || raw.contains("（系统状态）") else { return raw }
        var updated = transientProceduralHintRegex.stringByReplacingMatches(
            in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: "")
        updated = transientSystemStatusRegex.stringByReplacingMatches(
            in: updated, range: NSRange(updated.startIndex..., in: updated), withTemplate: "")
        return updated.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isCacheableToolResult(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty,
            let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        else { return false }
        if let ok = object["ok"] as? Bool, !ok { return false }
        return true
    }

    private static func canonicalSignature(_ call: AgentToolCall) -> String {
        let trimmed = call.function.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data),
            JSONSerialization.isValidJSONObject(object),
            let canonical = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        {
            return call.function.name + "|" + String(decoding: canonical, as: UTF8.self)
        }
        return call.function.name + "|" + trimmed
    }

    private static func injectingJSONField(_ key: String, value: String, into raw: String) -> String? {
        guard var object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
            return nil
        }
        object[key] = value
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func attachingBudgetNote(_ note: String, to raw: String?) -> String {
        let existing = raw ?? ""
        if let injected = injectingJSONField("_system_budget", value: note, into: existing) {
            return injected
        }
        return existing + (existing.isEmpty ? "" : "\n") + "（系统状态）" + note
    }

    private static func annotatingLoopWarning(_ raw: String) -> String? {
        injectingJSONField(
            "loop_warning",
            value: "此工具与参数已在前序轮次调用过，请勿重复相同查询；可直接作答或更换参数。",
            into: raw)
    }

    private static func annotatingStallWarning(_ raw: String) -> String? {
        injectingJSONField(
            "stall_warning",
            value: "连续两轮检索未发现新的有效资料，请更换完全不同的检索策略或直接依据已有证据作答。",
            into: raw)
    }

    private static func extractResultIDs(from toolMessages: [AgentMessage]) -> Set<String> {
        var ids = Set<String>()
        let rowKeys = [
            "paper_id", "candidate_id", "reading_note_id", "memory_id", "block_id", "result_id", "citation_id",
            "node_id", "id", "url", "doi", "arxiv_id",
        ]
        for message in toolMessages {
            guard let raw = message.content,
                let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
            else { continue }
            // `read_paper` page-level fingerprint: paper_id + source_page/page.
            if let paperID = object["paper_id"] as? String, !paperID.isEmpty {
                if let page = object["source_page"] as? Int ?? object["page"] as? Int {
                    ids.insert("read_page:\(paperID):\(page)")
                } else {
                    ids.insert("paper_id:\(paperID)")
                }
            }
            // Standard list-bearing search/graph/reading arrays (`results`, `nodes`, `related`, `blocks`).
            for arrayKey in ["results", "nodes", "related", "blocks"] {
                guard let rows = object[arrayKey] as? [[String: Any]] else { continue }
                for row in rows {
                    for key in rowKeys {
                        if let value = row[key] as? String, !value.isEmpty {
                            ids.insert("\(key):\(value)")
                            break
                        }
                    }
                }
            }
            // Graph edges fingerprint (`source_id -> target_id : relation`).
            if let edges = object["edges"] as? [[String: Any]] {
                for edge in edges {
                    let src = (edge["source_id"] as? String) ?? (edge["from"] as? String) ?? ""
                    let dst = (edge["target_id"] as? String) ?? (edge["to"] as? String) ?? ""
                    let rel = (edge["relation"] as? String) ?? ""
                    if !src.isEmpty || !dst.isEmpty {
                        ids.insert("edge:\(src)->\(dst):\(rel)")
                    }
                }
            }
        }
        return ids
    }
}
