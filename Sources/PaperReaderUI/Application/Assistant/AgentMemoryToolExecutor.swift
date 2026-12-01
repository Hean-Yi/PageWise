import Foundation
import PaperReaderKit

/// Shared receipt encoding for memory maintenance tools across LibraryAgent and Paper Assistant,
/// ensuring identical protocol payloads and revision tracking.
enum AgentMemoryToolExecutor {
    static func proposeReceipt(item: MemoryItem) -> String {
        "{\"ok\":true,\"status\":\"ai_unverified\",\"memory_id\":\"\(item.id.uuidString)\",\"revision\":\"\(item.revisionFingerprint)\"}"
    }

    static func reviseReceipt(oldID: UUID, updated: MemoryItem?) -> String {
        let activeID = updated?.id ?? oldID
        let revision = updated?.revisionFingerprint ?? ""
        let supersededPart = activeID != oldID ? ",\"superseded_memory_id\":\"\(oldID.uuidString)\"" : ""
        return "{\"ok\":true,\"memory_id\":\"\(activeID.uuidString)\",\"revision\":\"\(revision)\"\(supersededPart)}"
    }

    static func forgetReceipt(memoryID: UUID) -> String {
        "{\"ok\":true,\"memory_id\":\"\(memoryID.uuidString)\"}"
    }

    static func errorPayload(_ message: String) -> String {
        let payload: [String: Any] = ["ok": false, "message": message]
        return (try? String(decoding: JSONSerialization.data(withJSONObject: payload), as: UTF8.self))
            ?? #"{"ok":false}"#
    }
}

extension ReaderModel {
    /// Unified local fast-path for memory lookup/forget/remember commands shared by
    /// `LibraryAgent` and Paper Assistant.
    func respondToLocalMemoryOrRememberCommand(_ question: String, turnID: UUID) async -> String? {
        if let memoryReply = await respondToMemoryCommand(question) {
            return memoryReply
        }
        return await respondToRememberCommand(question, turnID: turnID)
    }

    /// Unified three-way local paper search (FTS5 + 4-bit E5 + Knowledge Graph PPR) with
    /// shelf-scoped implicit feedback weights, shared by `LibraryAgent` and Paper Assistant.
    func searchLibraryPapersForAssistant(
        query: String, excludingPaperID: UUID? = nil, limit: Int, shelfID: UUID?
    ) async throws -> [AgentSearchHit] {
        let papers = state.papers.filter {
            !pendingImportIDs.contains($0.id) && $0.id != excludingPaperID
        }
        guard !papers.isEmpty else { return [] }
        let graphSnapshot = knowledgeGraphSnapshot
        return try await paperSearchIndex.search(
            query, papers: papers, limit: limit,
            lexicalWeight: implicitFeedbackProfile.lexicalWeightMultiplier(shelfID: shelfID),
            semanticWeight: implicitFeedbackProfile.semanticWeightMultiplier(shelfID: shelfID),
            graph: graphSnapshot.activeEdges.isEmpty ? nil : graphSnapshot)
    }
}
