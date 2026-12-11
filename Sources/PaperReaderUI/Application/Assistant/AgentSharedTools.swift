import Foundation
import PaperReaderKit

/// Unified tool validation and execution helpers shared by `LibraryAgent` and `PaperAssistantAgent`.
/// Every validation failure throws a typed `ReaderError.toolValidation` so procedural memory
/// attributes agent-controllable mistakes accurately without penalizing policy denials.
extension ReaderAgentBase {
    struct ResolvedNoteHit: Sendable {
        let evidence: Evidence
        let note: ReadingNote
    }

    private func requireAllowed(_ allowed: Bool, _ message: String) throws {
        guard allowed else { throw ReaderError.toolValidation(.policyDenied, message) }
    }

    func requireMemoryEnabled(_ useMemory: Bool) throws {
        try requireAllowed(useMemory, "本轮已跳过个人记忆。")
    }

    func sharedValidateRememberPreference(
        quote: String, declarations: [String], toolAllowed: Bool
    ) throws -> String {
        try requireAllowed(toolAllowed, "本轮未开放记录回答偏好。")
        guard let declared = declarations.first(where: { ReaderPreference.sameStatement($0, quote) }) else {
            throw ReaderError.toolValidation(.preconditionMissing, "请仅引用读者本轮明确表达的长期偏好。")
        }
        return declared
    }

    func sharedBuildMemoryProposal(
        statement: String, noteResult: UUID?, quote: String, turnID: UUID, question: String,
        canPropose: Bool, resolveNote: (UUID) -> (note: ReadingNote, excerpt: String)?
    ) throws -> MemoryStatementProposal {
        try requireAllowed(canPropose, "本轮不记录新的长期记忆。")
        let proposal: MemoryStatementProposal
        if let noteResult {
            guard let resolved = resolveNote(noteResult) else {
                throw ReaderError.toolValidation(.preconditionMissing, "请先在本轮检索当前的个人阅读笔记。")
            }
            proposal = try MemoryStatementProposal(
                statement: statement, quote: quote, registeredExcerpt: resolved.excerpt, note: resolved.note)
        } else {
            proposal = try MemoryStatementProposal(
                statement: statement, readerTurnID: turnID, readerMessage: question, quote: quote)
        }
        try requireAllowed(
            MemoryStatementProposal.isEligible(proposal.item, in: reader.state, excluding: reader.pendingImportIDs),
            "线索与既有记忆重复、已撤回，或来自派生笔记。")
        return proposal
    }

    func sharedPrepareReviseMemory(
        memoryID: UUID, statement: String, expectedRevision: String?, question: String, canMutate: Bool
    ) throws -> MemoryRecordMutation {
        try requireAllowed(canMutate, "本轮没有明确要求更正已有记忆。")
        return try reader.buildMemoryRevisionMutation(
            memoryID: memoryID, statement: statement, expectedRevision: expectedRevision, question: question)
    }

    func sharedPrepareForgetMemory(
        memoryID: UUID, expectedRevision: String?, question: String, canMutate: Bool, recalledIDs: Set<UUID>
    ) throws -> MemoryRecordMutation {
        try requireAllowed(canMutate, "本轮没有明确要求删除这条记忆。")
        return try reader.buildMemoryForgetMutation(
            memoryID: memoryID, expectedRevision: expectedRevision, question: question, recalledIDs: recalledIDs)
    }

    func sharedExplorePaperGraph(
        requestedPaperID: UUID?, defaultPaperID: UUID?, allowedPaperIDs: Set<UUID>,
        unregisteredMessage: String, query: String?, depth: Int, relations: [KnowledgeGraphEdge.Relation]?,
        useMemory: Bool, shelfID: UUID?, limit: Int
    ) async throws -> KnowledgeGraphExplorationResult {
        try requireMemoryEnabled(useMemory)
        let effectivePaperID: UUID?
        if let requestedPaperID {
            guard allowedPaperIDs.contains(requestedPaperID),
                reader.state.papers.contains(where: {
                    $0.id == requestedPaperID && !reader.pendingImportIDs.contains($0.id)
                })
            else {
                throw ReaderError.toolValidation(.unregisteredID, unregisteredMessage)
            }
            effectivePaperID = requestedPaperID
        } else {
            effectivePaperID = defaultPaperID
        }
        let exploration = await reader.exploreKnowledgeGraph(
            paperID: effectivePaperID, query: query, depth: depth, relations: relations,
            shelfID: shelfID, limit: limit)
        try Task.checkCancellation()
        return exploration
    }

    func sharedReadPaper(
        rawID: String, page: Int, allowedPaper: (UUID) -> Paper?,
        unregisteredMessage: String, pageOutOfRangeMessage: String
    ) async throws -> (paper: Paper, passages: [ReaderModel.PaperPagePassage]) {
        guard let uuid = UUID(uuidString: rawID), let paper = allowedPaper(uuid) else {
            throw ReaderError.toolValidation(.unregisteredID, unregisteredMessage)
        }
        guard (1...paper.pageCount).contains(page) else {
            throw ReaderError.toolValidation(.schemaInvalid, pageOutOfRangeMessage)
        }
        let passages = try await reader.readPaperPassages(for: paper, page: page)
        try Task.checkCancellation()
        return (paper, passages)
    }

    func sharedSearchLibrary(
        query: String, excludingPaperID: UUID? = nil, limit: Int, shelfID: UUID?, useMemory: Bool = true
    ) async throws -> [AgentSearchHit] {
        try requireMemoryEnabled(useMemory)
        let matches = try await reader.searchLibraryPapersForAssistant(
            query: query, excludingPaperID: excludingPaperID, limit: limit, shelfID: shelfID)
        try Task.checkCancellation()
        return matches
    }

    func sharedSearchReadingNotes(
        query: String, excludingPaperID: UUID? = nil, limit: Int, shelfID: UUID? = nil, useMemory: Bool = true
    ) async throws -> [ResolvedNoteHit] {
        try requireMemoryEnabled(useMemory)
        let hits = try await reader.readingNoteEvidence(
            query: query, excluding: excludingPaperID, shelfID: shelfID, limit: limit)
        try Task.checkCancellation()
        return hits.compactMap { hit in
            guard let note = reader.referencedReadingNote(for: hit) else { return nil }
            return ResolvedNoteHit(evidence: hit, note: note)
        }
    }
}
