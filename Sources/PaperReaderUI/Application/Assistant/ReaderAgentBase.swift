import Foundation
import PaperReaderKit

/// Shared `@MainActor` base harness for both `LibraryAgent` and `PaperAssistantAgent`.
/// Centralizes foreground maintenance coordination, personal memory & Sleep context assembly,
/// memory tool gating/mutation, error sanitization, tool status formatting, and procedural feedback.
@MainActor
open class ReaderAgentBase {
    public unowned let reader: ReaderModel

    public init(reader: ReaderModel) {
        self.reader = reader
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
    }

    func preparePersonalMemoryContext(
        question: String,
        paperID: UUID?,
        shelfID: UUID?,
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
            style: preferences, effective: effectiveMemory, shelfID: shelfID,
            useMemory: useMemory && includeProceduralHints,
            memoryHeader: memoryHeader)
        return PreparedPersonalContext(
            useMemory: useMemory, effective: effectiveMemory, preferences: preferences,
            versions: versions, personalContext: personalContext,
            recalledMemoryIDs: Set(effectiveMemory?.sources.map(\.id) ?? []))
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
        if canRevise && (canProposeMemory || hasActiveResearchMemory || ReaderModel.hasExplicitRevisionIntent(question))
        {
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

    // MARK: - Procedural Feedback & Error Sanitization

    func recordToolProceduralFeedback(
        toolName: String, errorKind: AgentToolErrorKind?, shelfID: UUID?, turnID: UUID
    ) {
        if let errorKind, errorKind.isAgentAttributable {
            reader.recordProceduralSignal(
                .toolValidationError, shelfID: shelfID, target: toolName, errorKind: errorKind, turnID: turnID)
        } else if errorKind == nil {
            reader.recordProceduralPositiveOutcome(.toolValidationError, shelfID: shelfID, target: toolName)
        }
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
