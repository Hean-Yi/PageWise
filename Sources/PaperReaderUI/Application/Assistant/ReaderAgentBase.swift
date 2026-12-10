import Foundation
import PaperReaderKit

/// Shared `@MainActor` base harness for both `LibraryAgent` and `PaperAssistantAgent`.
/// Centralizes foreground maintenance coordination, personal memory & Sleep context assembly,
/// memory tool gating/mutation, error sanitization, tool status formatting, and procedural feedback.
@MainActor
open class ReaderAgentBase {
    public unowned let reader: ReaderModel
    public private(set) var lastStreamUsage: StreamUsage?

    public init(reader: ReaderModel) {
        self.reader = reader
    }

    func recordStreamUsage(_ usage: StreamUsage) {
        lastStreamUsage = usage
    }

    // MARK: - Foreground Maintenance Coordination

    /// Pauses background MemorySleep & NoteReview work for the duration of a foreground Agent turn.
    func withForegroundWork<T>(_ operation: () async throws -> T) async rethrows -> T {
        reader.touch()
        let sleep = reader.memorySleep
        let noteReview = reader.noteReview
        sleep.beginForegroundWork()
        noteReview.beginForegroundWork()
        defer {
            sleep.endForegroundWork()
            noteReview.endForegroundWork()
        }
        return try await operation()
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

    func preparePersonalMemoryContext(
        question: String,
        paperID: UUID?,
        shelfID: UUID?,
        proceduralShelfID: UUID?,
        overrides: Set<ReaderPreference.Aspect>,
        scope: ResearchBrief.Scope?,
        includeMemory: Bool,
        includeProceduralHints: Bool = true,
        filterLiveMemories: Bool,
        memoryHeader: String,
        beforeSleepValidation: (() throws -> Void)? = nil
    ) async throws -> PreparedPersonalContext {
        let useMemory = ReaderPreference.permitsRecall(question)
        let preferences = reader.preferences(for: question, paperID: paperID, overrides: overrides)
        var versions = ChatSourceVersions()
        for preference in preferences { versions.include(preference) }

        var effectiveMemory: EffectiveResearchMemory?
        if useMemory, includeMemory {
            let found: [MemoryItem]
            if let scope {
                found = try await reader.researchMemory.relevant(
                    to: question, paperID: paperID, shelfID: shelfID, scope: scope, state: reader.state,
                    lexicalWeight: reader.implicitFeedbackProfile.lexicalWeightMultiplier(shelfID: shelfID),
                    semanticWeight: reader.implicitFeedbackProfile.semanticWeightMultiplier(shelfID: shelfID))
            } else {
                found = try await reader.researchMemory.relevant(
                    to: question, paperID: paperID, shelfID: shelfID, state: reader.state,
                    excluding: reader.pendingImportIDs,
                    lexicalWeight: reader.implicitFeedbackProfile.lexicalWeightMultiplier(shelfID: shelfID),
                    semanticWeight: reader.implicitFeedbackProfile.semanticWeightMultiplier(shelfID: shelfID))
            }
            try beforeSleepValidation?()
            let liveFound =
                filterLiveMemories
                ? found.filter { candidate in
                    reader.state.memories.contains {
                        $0.id == candidate.id && !$0.deleted && $0.text == candidate.text
                    }
                } : found
            let effective: EffectiveResearchMemory
            if let scope {
                effective = try await reader.effectiveSleepMemory(
                    question: question, paperID: paperID, recalled: liveFound, scope: scope)
            } else {
                effective = try await reader.effectiveSleepMemory(
                    question: question, paperID: paperID, recalled: liveFound)
            }
            if !effective.sources.isEmpty { versions.sleepRevision = reader.memorySleep.edition.revision }
            for source in effective.sources { versions.include(source) }
            effectiveMemory = effective
        }

        let personalContext = reader.composePersonalContext(
            style: preferences, effective: effectiveMemory, shelfID: proceduralShelfID,
            useMemory: useMemory && includeProceduralHints,
            memoryHeader: memoryHeader)
        let promotedLessonIDs: [UUID] =
            (useMemory && includeProceduralHints)
            ? reader.proceduralProfile.promotedLessonIDs(
                scopeKey: proceduralShelfID.map { "shelf:" + $0.uuidString })
            : []
        return PreparedPersonalContext(
            useMemory: useMemory, effective: effectiveMemory, preferences: preferences,
            versions: versions, personalContext: personalContext,
            recalledMemoryIDs: Set(effectiveMemory?.sources.map(\.id) ?? []),
            promotedLessonIDs: promotedLessonIDs)
    }

    /// Unified memory-tool permission gate shared by both `LibraryAgent` and `PaperAssistantAgent`.
    func resolveMemoryToolAdditions(
        for question: String, hasActiveResearchMemory: Bool, allowExplicitKeywordPropose: Bool
    ) -> (additions: Set<String>, canProposeMemory: Bool, canMutateMemory: Bool) {
        let useMemory = ReaderPreference.permitsRecall(question)
        let declarations = ReaderPreference.declaredClauses(in: question)
        let isRecall = ResearchQuestionProposal.isRecallRequest(question)
        var additions: Set<String> = []
        if !declarations.isEmpty {
            additions.insert(AgentToolName.rememberPreference.rawValue)
        }
        guard useMemory, !isRecall else { return (additions, false, false) }
        let explicitKeyword =
            allowExplicitKeywordPropose
            && (ResearchQuestionProposal.isWriteRequest(question)
                || ReaderPreference.hasResearchIntentClause(in: question)
                || question.range(of: #"(?i)记忆|记住|记录|更正|修订|memory"#, options: .regularExpression) != nil)
        let canProposeMemory =
            ReaderPreference.permitsExtraction(question)
            && (explicitKeyword
                || (!ResearchQuestionProposal.isOperational(question) && declarations.isEmpty))
        if canProposeMemory {
            additions.insert(AgentToolName.proposeMemory.rawValue)
        }
        let canForget = hasActiveResearchMemory || ReaderModel.hasExplicitForgetIntent(question)
        let canRevise = hasActiveResearchMemory || ReaderModel.hasExplicitRevisionIntent(question)
        if canForget { additions.insert(AgentToolName.forgetMemory.rawValue) }
        if canRevise {
            additions.insert(AgentToolName.reviseMemory.rawValue)
        }
        return (additions, canProposeMemory, canForget || canRevise)
    }

    // MARK: - Shared Memory Mutation Execution & Version Sync

    func commitMemoryMutation(
        _ mutation: MemoryRecordMutation,
        cancellable: Bool,
        sources: inout ChatSourceVersions,
        recalledMemoryIDs: inout Set<UUID>
    ) async -> (ok: Bool, receipt: String, changedItem: MemoryItem?) {
        guard await reader.save(cancellable: cancellable, memoryMutation: mutation) else {
            return (
                false,
                AgentMemoryToolExecutor.errorPayload("研究记忆状态已变化或保存失败，请重新核对最新版本。"),
                nil
            )
        }
        switch mutation.operation {
        case .revise(let oldID, _, _, _, let replacementID, _):
            let updated =
                reader.state.memories.first { $0.id == replacementID && $0.isActive }
                ?? reader.state.memories.first { $0.id == oldID && $0.isActive }
            if let updated {
                sources.replaceMemory(oldID, with: updated)
                recalledMemoryIDs.remove(oldID)
                recalledMemoryIDs.insert(updated.id)
            } else {
                sources.removeMemory(oldID)
                recalledMemoryIDs.remove(oldID)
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

    // MARK: - Procedural Feedback, Retry Attribution & Error Sanitization

    func recordToolProceduralFeedback(
        toolName: String, errorKind: AgentToolErrorKind?, shelfID: UUID?, turnID: UUID
    ) {
        if let errorKind, errorKind.isAgentAttributable {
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
        } else if errorKind == nil {
            reader.recordProceduralPositiveOutcome(.toolValidationError, shelfID: shelfID, target: toolName)
        }
    }

    func reportProceduralInjectionOutcome(lessonIDs: [UUID], succeeded: Bool) {
        guard !lessonIDs.isEmpty else { return }
        reader.recordProceduralInjectionOutcome(lessonIDs: lessonIDs, succeeded: succeeded)
    }

    /// Settles tool-level injected lessons strictly for tools that were actually invoked in this
    /// turn (preventing uninvoked tools from receiving unearned credit or collateral blame), and
    /// returns conversation-level lesson IDs to defer until the reader's next turn.
    func settleTurnToolProceduralOutcomes(
        injectedLessonIDs: [UUID],
        invokedTools: Set<String>,
        failedTools: Set<String>
    ) -> [UUID] {
        guard !injectedLessonIDs.isEmpty else { return [] }
        let partitioned = reader.proceduralProfile.partitionDialogLessonIDs(injectedLessonIDs)
        var succeededIDs: [UUID] = []
        var failedIDs: [UUID] = []
        for (toolName, ids) in partitioned.toolLessonsByTarget {
            guard invokedTools.contains(toolName) else { continue }
            if failedTools.contains(toolName) {
                failedIDs.append(contentsOf: ids)
            } else {
                succeededIDs.append(contentsOf: ids)
            }
        }
        if !succeededIDs.isEmpty {
            reportProceduralInjectionOutcome(lessonIDs: succeededIDs, succeeded: true)
        }
        if !failedIDs.isEmpty {
            reportProceduralInjectionOutcome(lessonIDs: failedIDs, succeeded: false)
        }
        return partitioned.deferredDialogLessonIDs
    }

    static func shouldAttributeBatchViolation(
        toolName: String, invalidSingleCallBatch: Bool, mixedCardBatch: Bool,
        pendingCardTools: Set<String> = []
    ) -> Bool {
        if invalidSingleCallBatch && AgentToolName.singleCallNames.contains(toolName) {
            return true
        }
        if mixedCardBatch && pendingCardTools.contains(toolName) {
            return true
        }
        return false
    }

    static func isTransientOrConfigError(_ message: String) -> Bool {
        let nonAgent = ["网络", "超时", "限流", "取消", "密钥", "拒绝访问", "HTTP ", "未连接", "未配置"]
        return nonAgent.contains { message.contains($0) }
    }

    private static let dissatisfactionOrCorrectionRegex = try! NSRegularExpression(
        pattern:
            #"(?i)不对|错了|答非所问|没回答|没有回答|没说到|漏了|遗漏|重新(?:回答|查|找|做|生成|整理)|重答|重来|再试|胡说|编造|不准确|不完整|偏题|搞错|\b(?:wrong|incorrect|retry|try\s+again|didn'?t\s+answer|missed|inaccurate|hallucinat)\b"#
    )

    static func hasCorrectionOrDissatisfactionIntent(_ question: String) -> Bool {
        dissatisfactionOrCorrectionRegex.firstMatch(
            in: question, range: NSRange(question.startIndex..., in: question)) != nil
    }

    /// Unified retry/satisfaction feedback shared by both `LibraryAgent` and `PaperAssistantAgent`:
    /// - Explicit retry, repeating the exact same question, or expressing dissatisfaction/correction
    ///   (excluding transient/config errors) records a negative `.assistantRetried` signal and marks
    ///   deferred conversation-level procedural lessons from the previous turn as unhelpful.
    /// - Moving to a distinct new question without correction/dissatisfaction cues (after a clean
    ///   prior turn) settles deferred conversation-level lessons as helpful and decays
    ///   `.assistantRetried` positively.
    func evaluateTurnRetryFeedback(
        previousQuestion: String?,
        previousError: String?,
        currentQuestion: String,
        isExplicitRetry: Bool = false,
        shelfID: UUID?,
        turnID: UUID,
        previousInjectedLessonIDs: [UUID] = []
    ) {
        guard let previousQuestion else { return }
        let normalizedPrev = previousQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCurr = currentQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPrev.isEmpty, !normalizedCurr.isEmpty else { return }
        let isSameQuestion = normalizedPrev == normalizedCurr
        let isDissatisfied = Self.hasCorrectionOrDissatisfactionIntent(normalizedCurr)
        if isExplicitRetry || isSameQuestion || isDissatisfied {
            if let previousError, Self.isTransientOrConfigError(previousError) { return }
            reader.recordProceduralSignal(
                .assistantRetried, shelfID: shelfID, target: "answer_focus", turnID: turnID)
            reportProceduralInjectionOutcome(lessonIDs: previousInjectedLessonIDs, succeeded: false)
        } else if previousError == nil {
            reportProceduralInjectionOutcome(lessonIDs: previousInjectedLessonIDs, succeeded: true)
            reader.recordProceduralPositiveOutcome(
                .assistantRetried, shelfID: shelfID, target: "answer_focus")
        }
    }

    // MARK: - Post-Response Citation & Numeric Grounding Sanitizer

    private static let citationRegex = try! NSRegularExpression(pattern: #"\[(S\d+)\]"#)
    private static let sentenceRegex = try! NSRegularExpression(pattern: #"[^。！？!?\n]+[。！？!?\n]*"#)
    private static let locatorRegex = try! NSRegularExpression(
        pattern:
            #"(?i)第\s*\d+\s*[页章节步组条篇轮次段]|\b(?:page|p\.?|section|sec\.?|step|round)\s*\d+\b|\[(?:前轮)?S\d+\]|\[未验证引用\]"#
    )
    private static let hasDigitRegex = try! NSRegularExpression(pattern: #"\d"#)

    /// Sanitizes fabricated `[S#]` markers and verifies that numeric claims attached to valid
    /// citations appear in the cited evidence passages (shared by both Paper Assistant and Library Agent).
    public static func sanitizeAssistantAnswer(_ answer: String, evidence: [Evidence]) -> String {
        let byID = Dictionary(uniqueKeysWithValues: evidence.map { ($0.id, $0) })
        let citationRegex = Self.citationRegex
        var sanitized = answer
        for match in citationRegex.matches(in: answer, range: NSRange(answer.startIndex..., in: answer)).reversed() {
            if let range = Range(match.range(at: 1), in: answer), byID[String(answer[range])] == nil,
                let full = Range(match.range, in: sanitized)
            {
                sanitized.replaceSubrange(full, with: "[未验证引用]")
            }
        }
        guard !byID.isEmpty else {
            return sanitized
        }
        let sentenceRegex = Self.sentenceRegex
        let locatorRegex = Self.locatorRegex
        let hasDigitRegex = Self.hasDigitRegex
        let matches = sentenceRegex.matches(in: sanitized, range: NSRange(sanitized.startIndex..., in: sanitized))
        var result = sanitized
        for sentenceMatch in matches.reversed() {
            guard let sentenceRange = Range(sentenceMatch.range, in: result) else { continue }
            let sentence = String(result[sentenceRange])
            let cites = citationRegex.matches(in: sentence, range: NSRange(sentence.startIndex..., in: sentence))
            guard let lastCite = cites.last else { continue }
            var citedTexts: [String] = []
            for cite in cites {
                if let idRange = Range(cite.range(at: 1), in: sentence),
                    let item = byID[String(sentence[idRange])]
                {
                    citedTexts.append(item.text)
                }
            }
            guard !citedTexts.isEmpty else { continue }
            let stripped = locatorRegex.stringByReplacingMatches(
                in: sentence, range: NSRange(sentence.startIndex..., in: sentence), withTemplate: " ")
            guard hasDigitRegex.firstMatch(in: stripped, range: NSRange(stripped.startIndex..., in: stripped)) != nil
            else { continue }
            let combinedEvidence = citedTexts.joined(separator: "\n")
            if !CloseReadingEngine.numbersAreGrounded(stripped, in: combinedEvidence),
                let localEnd = Range(lastCite.range, in: sentence)?.upperBound
            {
                let offset = sentence.distance(from: sentence.startIndex, to: localEnd)
                let insertIndex = result.index(sentenceRange.lowerBound, offsetBy: offset)
                result.insert(contentsOf: "（数值待核对）", at: insertIndex)
            }
        }
        return result
    }

    /// Formats reader-facing errors without leaking raw underlying URL/gateway stack details.
    public static func safeUserError(_ error: any Error, fallback: String) -> String {
        if let readerError = error as? ReaderError, let text = readerError.errorDescription { return text }
        if let queryError = error as? ArxivQueryError, let text = queryError.errorDescription { return text }
        if let federated = error as? FederatedSearchError, let text = federated.errorDescription { return text }
        return fallback
    }

    // MARK: - Shared Pinned-Paper Prompt Formatting & Tool Status

    static func formatPinnedPapersSection(papers: [Paper], header: String) -> String {
        guard !papers.isEmpty else { return "" }
        let lines = papers.map { paper in
            "- 《\(paper.displayTitle)》（paper_id=\(paper.id.uuidString)，共 \(paper.pageCount) 页）"
        }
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
        guard let tool = AgentToolName(rawValue: first.function.name) else { return "正在处理请求…" }
        return "正在\(tool.displayTitle)…"
    }
}
