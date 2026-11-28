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
