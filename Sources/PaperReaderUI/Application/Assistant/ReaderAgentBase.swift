import Foundation
import PaperReaderKit

extension NSRegularExpression {
    func hasMatch(in text: String) -> Bool {
        firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    func firstCaptures(in text: String) -> [String]? {
        guard let match = firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
    }
}

extension ChatSourceVersions {
    init(memories: [MemoryItem]) {
        self.init()
        for item in memories { include(item) }
    }

    init(note: ReadingNote) {
        self.init()
        include(note)
    }
}

/// Shared `@MainActor` base harness for both `LibraryAgent` and `PaperAssistantAgent`.
/// Centralizes foreground maintenance coordination, personal memory & Sleep context assembly,
/// agent loop orchestration, memory tool gating/mutation, error sanitization, and procedural feedback.
@MainActor
open class ReaderAgentBase {
    static let jsonEncoder = JSONEncoder()
    static let snakeCaseEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }()
    static let memoryGatedToolNames: Set<String> = Set(
        [
            AgentToolName.researchOverview, .searchReadingNotes, .proposeResearchQuestion,
            .proposeMemory, .reviseMemory, .forgetMemory,
        ].map(\.rawValue))

    struct TurnLoopState {
        var succeeded: Set<String> = []
        var unsuccessful: Set<String> = []
        var scopes: [String: UUID] = [:]
        var failures: [String: Set<AgentToolErrorKind>] = [:]
    }

    typealias ToolExecutionOutcome = AgentAttempt.Outcome
    public private(set) var attempts: [AgentAttempt] = []
    private var attempt: AgentAttempt?

    public unowned let reader: ReaderModel
    public private(set) var lastStreamUsage: StreamUsage?

    public init(reader: ReaderModel) { self.reader = reader }
    func recordStreamUsage(_ usage: StreamUsage) { lastStreamUsage = usage }

    /// Pauses background MemorySleep & NoteReview work for the duration of a foreground Agent turn.
    func withForegroundWork<T>(_ operation: () async throws -> T) async rethrows -> T {
        reader.touch()
        let (sleep, noteReview) = (reader.memorySleep, reader.noteReview)
        sleep.beginForegroundWork()
        noteReview.beginForegroundWork()
        defer {
            sleep.endForegroundWork()
            noteReview.endForegroundWork()
        }
        return try await operation()
    }

    func runAgentLoop(
        client: any AgentCompleting, settings: ModelSettings, key: String, limits: AgentLimits,
        instructions: String, userQuestion: String, personalContext: String,
        promotedLessonIDs: [UUID], recalledMemoryIDs: @MainActor @Sendable () -> Set<UUID>,
        priorHistory: [[AgentMessage]], availableTools: @MainActor @Sendable () -> Set<String>,
        validateContext: @MainActor @Sendable () throws -> Void,
        onRoundStart: @MainActor @Sendable () -> Void = {},
        onFirstPersonalContext: @MainActor @Sendable () -> Void,
        onAfterPersonalContext: @MainActor @Sendable () -> Void = {},
        onDraftText: @escaping @MainActor @Sendable (String) throws -> Void,
        onDraftReasoning: @escaping @MainActor @Sendable (String) -> Void,
        onBudgetExceeded: @MainActor @Sendable () -> Void,
        onUsage: (@MainActor @Sendable (StreamUsage) -> Void)? = nil,
        onAssistantResponse: @MainActor @Sendable (AgentMessage, Bool) throws -> Void,
        executeBatch:
            @MainActor @Sendable ([AgentToolCall], [AgentMessage], inout TurnLoopState) async throws
            -> AgentLoopRunner.BatchOutcome,
        onCheckpoint: @MainActor @Sendable ([AgentMessage], [[AgentMessage]], AgentMessage) throws -> Void = {
            _, _, _ in
        },
        onFinalAnswer: @MainActor @Sendable (String, AgentMessage, [AgentMessage], [[AgentMessage]]) throws -> Void
    ) async throws -> [UUID] {
        attempt = AgentAttempt(settings: settings)
        var completion = AgentAttempt.Completion.interrupted
        defer {
            if var trace = attempt {
                trace.finish(Task.isCancelled ? .cancelled : completion)
                attempts = Array(attempts.suffix(63)) + [trace]
                attempt = nil
            }
        }
        var textCadence = AssistantDraftCadence()
        var reasoningCadence = AssistantDraftCadence()
        var (didIncludePersonal, didRecordRecall) = (false, false)
        var injectedLessonIDs: [UUID] = []
        var loopState = TurnLoopState()
        try await AgentLoopRunner.run(
            client: client, settings: settings, key: key, limits: limits,
            instructions: instructions, userQuestion: userQuestion, personalContext: personalContext,
            priorHistory: priorHistory, availableTools: { @MainActor in availableTools() },
            beforeRequest: { @MainActor in
                try validateContext()
                textCadence = AssistantDraftCadence()
                reasoningCadence = AssistantDraftCadence()
                self.attempt?.request()
                onRoundStart()
            },
            onPersonalContextIncluded: { @MainActor in
                guard !personalContext.isEmpty else { return }
                if !didIncludePersonal {
                    didIncludePersonal = true
                    onFirstPersonalContext()
                    injectedLessonIDs = promotedLessonIDs
                    self.attempt?.include(promotedLessonIDs)
                }
                try validateContext()
                onAfterPersonalContext()
                if !didRecordRecall {
                    let ids = recalledMemoryIDs()
                    if !ids.isEmpty {
                        didRecordRecall = true
                        self.reader.recordMemoryRecall(ids)
                    }
                }
            },
            onPartialText: { text in
                try Task.checkCancellation()
                if textCadence.shouldPublish(text) { try onDraftText(text) }
            },
            onPartialReasoning: { thought in
                try Task.checkCancellation()
                if reasoningCadence.shouldPublish(thought) { onDraftReasoning(thought) }
            },
            onBudgetExceeded: { @MainActor in onBudgetExceeded() },
            onUsage: { @MainActor usage in
                self.attempt?.consume(usage)
                self.recordStreamUsage(usage)
                onUsage?(usage)
            },
            onAssistantResponse: { @MainActor response, isToolRound in
                try onAssistantResponse(response, isToolRound)
            },
            executeBatch: { @MainActor calls, current in try await executeBatch(calls, current, &loopState) },
            onCheckpoint: { @MainActor current, prior, system in try onCheckpoint(current, prior, system) },
            onFinalAnswer: { @MainActor response, system, current, prior in
                guard let text = response.content?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
                else { throw ReaderError.message("模型没有返回完整回答。") }
                try onFinalAnswer(text, system, current, prior)
                completion = loopState.unsuccessful.isSubset(of: loopState.succeeded) ? .answered : .incomplete
            })
        if completion == .interrupted { completion = .awaitingOrApplied }
        guard settings.agentProfileID == reader.modelSettings.agentProfileID else { return [] }
        for tool in loopState.succeeded.subtracting(loopState.unsuccessful) {
            reader.recordProceduralPositiveOutcome(.toolValidationError, shelfID: loopState.scopes[tool], target: tool)
        }
        let partition = reader.proceduralProfile.partitionDialogLessonIDs(injectedLessonIDs)
        for (tool, ids) in partition.toolLessonsByTarget {
            if let errors = loopState.failures[tool] {
                let failed = reader.proceduralProfile.lessons.filter {
                    ids.contains($0.id) && ($0.errorKind.map(errors.contains) ?? true)
                }
                reportProceduralInjectionOutcome(lessonIDs: failed.map(\.id), succeeded: false)
            } else if loopState.succeeded.contains(tool), !loopState.unsuccessful.contains(tool) {
                reportProceduralInjectionOutcome(lessonIDs: ids, succeeded: true)
            }
        }
        return partition.deferredDialogLessonIDs
    }

    // MARK: - Personal Memory & Sleep Context

    struct PreparedPersonalContext {
        var useMemory: Bool
        var effective: EffectiveResearchMemory?
        var preferences: [MemoryItem]
        var versions: ChatSourceVersions
        var personalContext: String
        var recalledMemoryIDs: Set<UUID>
        var promotedLessonIDs: [UUID]
    }

    func recallEffectiveMemory(
        question: String, paperID: UUID?, shelfID: UUID?, scope: ResearchBrief.Scope = .library,
        excluding: Set<UUID> = [], filterLiveMemories: Bool = false,
        beforeSleepValidation: (() throws -> Void)? = nil
    ) async throws -> EffectiveResearchMemory {
        let found = try await reader.researchMemory.relevant(
            to: question, paperID: paperID, shelfID: shelfID, scope: scope, state: reader.state,
            excluding: excluding,
            lexicalWeight: reader.implicitFeedbackProfile.lexicalWeightMultiplier(shelfID: shelfID),
            semanticWeight: reader.implicitFeedbackProfile.semanticWeightMultiplier(shelfID: shelfID))
        try beforeSleepValidation?()
        let liveFound =
            filterLiveMemories
            ? found.filter { candidate in
                reader.state.memories.contains { $0.id == candidate.id && !$0.deleted && $0.text == candidate.text }
            } : found
        return try await reader.effectiveSleepMemory(
            question: question, paperID: paperID, recalled: liveFound, scope: scope)
    }

    func preparePersonalMemoryContext(
        question: String, paperID: UUID?, shelfID: UUID?, proceduralShelfID: UUID?,
        overrides: Set<ReaderPreference.Aspect>, scope: ResearchBrief.Scope?,
        includeMemory: Bool, includeProceduralHints: Bool = true,
        filterLiveMemories: Bool, memoryHeader: String,
        beforeSleepValidation: (() throws -> Void)? = nil
    ) async throws -> PreparedPersonalContext {
        let useMemory = ReaderPreference.permitsRecall(question)
        let preferences = reader.preferences(for: question, paperID: paperID, overrides: overrides)
        var versions = ChatSourceVersions(memories: preferences)
        var effectiveMemory: EffectiveResearchMemory?
        if useMemory, includeMemory {
            let effective = try await recallEffectiveMemory(
                question: question, paperID: paperID, shelfID: shelfID, scope: scope ?? .library,
                excluding: scope == nil ? reader.pendingImportIDs : [],
                filterLiveMemories: filterLiveMemories, beforeSleepValidation: beforeSleepValidation)
            if !effective.sources.isEmpty { versions.sleepRevision = reader.memorySleep.edition.revision }
            for source in effective.sources { versions.include(source) }
            effectiveMemory = effective
        }
        let includeHints = useMemory && includeProceduralHints
        let personalContext = reader.composePersonalContext(
            style: preferences, effective: effectiveMemory, shelfID: proceduralShelfID,
            useMemory: includeHints, memoryHeader: memoryHeader)
        let promotedLessonIDs =
            includeHints
            ? reader.proceduralProfile.promotedLessonIDs(scopeKey: proceduralShelfID.map { "shelf:" + $0.uuidString })
            : []
        return PreparedPersonalContext(
            useMemory: useMemory, effective: effectiveMemory, preferences: preferences,
            versions: versions, personalContext: personalContext,
            recalledMemoryIDs: Set(effectiveMemory?.sources.map(\.id) ?? []),
            promotedLessonIDs: promotedLessonIDs)
    }

    func resolveMemoryToolAdditions(
        for question: String, hasActiveResearchMemory: Bool, allowExplicitKeywordPropose: Bool
    ) -> (additions: Set<String>, canProposeMemory: Bool, canMutateMemory: Bool) {
        let declarations = ReaderPreference.declaredClauses(in: question)
        var additions: Set<String> = declarations.isEmpty ? [] : [AgentToolName.rememberPreference.rawValue]
        guard ReaderPreference.permitsRecall(question), !ResearchQuestionProposal.isRecallRequest(question) else {
            return (additions, false, false)
        }
        let explicitKeyword =
            allowExplicitKeywordPropose
            && (ResearchQuestionProposal.isWriteRequest(question)
                || ReaderPreference.hasResearchIntentClause(in: question)
                || question.range(of: #"(?i)记忆|记住|记录|更正|修订|memory"#, options: .regularExpression) != nil)
        let canProposeMemory =
            ReaderPreference.permitsExtraction(question)
            && (explicitKeyword || (!ResearchQuestionProposal.isOperational(question) && declarations.isEmpty))
        if canProposeMemory { additions.insert(AgentToolName.proposeMemory.rawValue) }
        let canForget = hasActiveResearchMemory || ReaderModel.hasExplicitForgetIntent(question)
        let canRevise = hasActiveResearchMemory || ReaderModel.hasExplicitRevisionIntent(question)
        if canForget { additions.insert(AgentToolName.forgetMemory.rawValue) }
        if canRevise { additions.insert(AgentToolName.reviseMemory.rawValue) }
        return (additions, canProposeMemory, canForget || canRevise)
    }

    // MARK: - Shared Memory Mutation & Procedural Feedback

    func commitMemoryMutation(
        _ mutation: MemoryRecordMutation, cancellable: Bool,
        sources: inout ChatSourceVersions, recalledMemoryIDs: inout Set<UUID>
    ) async -> (ok: Bool, receipt: String, changedItem: MemoryItem?) {
        guard await reader.save(cancellable: cancellable, memoryMutation: mutation) else {
            return (false, AgentMemoryToolExecutor.errorPayload("研究记忆状态已变化或保存失败，请重新核对最新版本。"), nil)
        }
        switch mutation.operation {
        case .revise(let oldID, _, _, _, let replacementID, _):
            let updated =
                reader.state.memories.first { $0.id == replacementID && $0.isActive }
                ?? reader.state.memories.first { $0.id == oldID && $0.isActive }
            recalledMemoryIDs.remove(oldID)
            if let updated {
                sources.replaceMemory(oldID, with: updated)
                recalledMemoryIDs.insert(updated.id)
            } else {
                sources.removeMemory(oldID)
            }
            return (true, AgentMemoryToolExecutor.reviseReceipt(oldID: oldID, updated: updated), updated)
        case .forget(let oldID, _, _):
            sources.removeMemory(oldID)
            recalledMemoryIDs.remove(oldID)
            return (true, AgentMemoryToolExecutor.forgetReceipt(memoryID: oldID), nil)
        case .supersede, .unsupersede:
            return (false, AgentMemoryToolExecutor.errorPayload("不支持的记忆变更操作。"), nil)
        }
    }

    func recordToolInvocation(
        toolName: String, outcome: ToolExecutionOutcome, shelfID: UUID?, turnID: UUID,
        loopState: inout TurnLoopState
    ) {
        attempt?.record(toolName, outcome: outcome)
        if let attempt, attempt.profile != reader.modelSettings.agentProfileID { return }
        switch outcome {
        case .cancelled: loopState.unsuccessful.insert(toolName)
        case .success:
            loopState.succeeded.insert(toolName)
            loopState.scopes[toolName] = shelfID
        case .failure(let kind):
            loopState.unsuccessful.insert(toolName)
            guard let errorKind = kind, errorKind.isAgentAttributable,
                loopState.failures[toolName, default: []].insert(errorKind).inserted
            else { return }
            let scope = shelfID.map { "shelf:" + $0.uuidString } ?? "global"
            if reader.proceduralProfile.hasActiveLesson(
                .toolValidationError, scopeKey: scope, target: toolName, errorKind: errorKind,
                includeGlobalFallback: false),
                let reflectedRule = AgentProceduralProfile.reflectToolValidationRule(
                    target: toolName, errorKind: errorKind)
            {
                reader.recordProceduralReflectedLesson(
                    kind: .toolValidationError, shelfID: shelfID, target: toolName,
                    errorKind: errorKind, ruleText: reflectedRule, turnID: turnID)
            } else {
                reader.recordProceduralSignal(
                    .toolValidationError, shelfID: shelfID, target: toolName, errorKind: errorKind, turnID: turnID)
            }
        }
    }

    func reportProceduralInjectionOutcome(lessonIDs: [UUID], succeeded: Bool) {
        if !lessonIDs.isEmpty { reader.recordProceduralInjectionOutcome(lessonIDs: lessonIDs, succeeded: succeeded) }
    }

    static func shouldAttributeBatchViolation(
        toolName: String, invalidSingleCallBatch: Bool, mixedCardBatch: Bool,
        pendingCardTools: Set<String> = []
    ) -> Bool {
        (invalidSingleCallBatch && AgentToolName.singleCallNames.contains(toolName))
            || (mixedCardBatch && pendingCardTools.contains(toolName))
    }

    static func isTransientOrConfigError(_ message: String) -> Bool {
        ["网络", "超时", "限流", "取消", "密钥", "拒绝访问", "HTTP ", "未连接", "未配置"].contains { message.contains($0) }
    }

    private static let dissatisfactionOrCorrectionRegex = try! NSRegularExpression(
        pattern:
            #"(?i)(?:^|你的|刚才的|上次的|上一个)(?:回答|答案|回复|解释|引用)(?:有误|不对|错了|不准确|不完整|偏题)(?=[，。！？,!?、\s]|$)|^(?:还是)?不对(?:[，。！,!\s]|$)|答非所问|(?:请|^)(?:重新回答|重答|再试一次)|你(?:漏了|遗漏了|没回答|搞错了)|\b(?:your (?:answer|response) (?:is |was )?(?:wrong|incorrect|inaccurate)|try again|you missed)\b"#
    )

    static func hasCorrectionOrDissatisfactionIntent(_ question: String) -> Bool {
        dissatisfactionOrCorrectionRegex.hasMatch(in: question)
    }

    func evaluateTurnRetryFeedback(
        previousQuestion: String?, previousError: String?, currentQuestion: String,
        isExplicitRetry: Bool = false, shelfID: UUID?, turnID: UUID,
        previousInjectedLessonIDs: [UUID] = []
    ) {
        guard let previousQuestion else { return }
        let normalizedPrev = previousQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCurr = currentQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPrev.isEmpty, !normalizedCurr.isEmpty else { return }
        if isExplicitRetry || normalizedPrev == normalizedCurr
            || Self.hasCorrectionOrDissatisfactionIntent(normalizedCurr)
        {
            if let previousError, Self.isTransientOrConfigError(previousError) { return }
            reader.recordProceduralSignal(.assistantRetried, shelfID: shelfID, target: "answer_focus", turnID: turnID)
            reportProceduralInjectionOutcome(lessonIDs: previousInjectedLessonIDs, succeeded: false)
        }
    }

    // MARK: - Citation Sanitizer, Errors & Formatting

    private static let citationRegex = try! NSRegularExpression(pattern: #"\[(S\d+)\]"#)
    private static let sentenceRegex = try! NSRegularExpression(pattern: #"[^。！？!?\n]+[。！？!?\n]*"#)
    private static let locatorRegex = try! NSRegularExpression(
        pattern:
            #"(?i)第\s*\d+\s*[页章节步组条篇轮次段]|\b(?:page|p\.?|section|sec\.?|step|round)\s*\d+\b|\[(?:前轮)?S\d+\]|\[未验证引用\]"#
    )
    private static let hasDigitRegex = try! NSRegularExpression(pattern: #"\d"#)

    public static func sanitizeAssistantAnswer(_ answer: String, evidence: [Evidence]) -> String {
        let byID = Dictionary(uniqueKeysWithValues: evidence.map { ($0.id, $0) })
        var sanitized = answer
        for match in citationRegex.matches(in: answer, range: NSRange(answer.startIndex..., in: answer)).reversed() {
            if let range = Range(match.range(at: 1), in: answer), byID[String(answer[range])] == nil,
                let full = Range(match.range, in: sanitized)
            {
                sanitized.replaceSubrange(full, with: "[未验证引用]")
            }
        }
        guard !byID.isEmpty else { return sanitized }
        var result = sanitized
        for sentenceMatch in sentenceRegex.matches(
            in: sanitized, range: NSRange(sanitized.startIndex..., in: sanitized)
        ).reversed() {
            guard let sentenceRange = Range(sentenceMatch.range, in: result) else { continue }
            let sentence = String(result[sentenceRange])
            let cites = citationRegex.matches(in: sentence, range: NSRange(sentence.startIndex..., in: sentence))
            guard let lastCite = cites.last else { continue }
            let citedTexts = cites.compactMap { cite -> String? in
                Range(cite.range(at: 1), in: sentence).flatMap { byID[String(sentence[$0])]?.text }
            }
            guard !citedTexts.isEmpty else { continue }
            let stripped = locatorRegex.stringByReplacingMatches(
                in: sentence, range: NSRange(sentence.startIndex..., in: sentence), withTemplate: " ")
            guard hasDigitRegex.hasMatch(in: stripped),
                !CloseReadingEngine.numbersAreGrounded(stripped, in: citedTexts.joined(separator: "\n")),
                let localEnd = Range(lastCite.range, in: sentence)?.upperBound
            else { continue }
            let offset = sentence.distance(from: sentence.startIndex, to: localEnd)
            result.insert(contentsOf: "（数值待核对）", at: result.index(sentenceRange.lowerBound, offsetBy: offset))
        }
        return result
    }

    public static func safeUserError(_ error: any Error, fallback: String) -> String {
        (error as? ReaderError)?.errorDescription ?? (error as? ArxivQueryError)?.errorDescription
            ?? (error as? FederatedSearchError)?.errorDescription ?? fallback
    }

    static func togglePinnedID(_ id: UUID, in ids: inout [UUID], limit: Int) {
        if let index = ids.firstIndex(of: id) { ids.remove(at: index) } else if ids.count < limit { ids.append(id) }
    }

    static func formatPinnedPapersSection(papers: [Paper], header: String) -> String {
        guard !papers.isEmpty else { return "" }
        let lines = papers.map { "- 《\($0.displayTitle)》（paper_id=\($0.id.uuidString)，共 \($0.pageCount) 页）" }
        return "\n\n\(header)\n" + lines.joined(separator: "\n")
    }

    static func activityStatusLabel(for calls: [AgentToolCall]) -> String {
        guard let first = calls.first else { return "正在处理工具请求…" }
        if calls.count > 1 { return "正在并行检索 \(calls.count) 项资料…" }
        if first.function.name == AgentToolName.readPaper.rawValue,
            let data = first.function.arguments.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let page = object["source_page"] as? Int
        {
            return "正在阅读原文第 \(page) 页…"
        }
        return AgentToolName(rawValue: first.function.name).map { "正在\($0.displayTitle)…" } ?? "正在处理请求…"
    }
}
