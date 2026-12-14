import CryptoKit
import Foundation

extension ModelSettings {
    /// Configuration identity only. Never hash or serialize the actual credential.
    public var agentProfileID: String {
        SHA256.hex([baseURL, model, fastModel ?? "", credentialID ?? ""].joined(separator: "\u{0}"))
    }
}

public struct LibraryConversationTurn: Codable, Sendable {
    public let id: UUID
    public let question: String
    public let answer: String
    public let profile: String?
    public let shelfID: UUID?
    public let sources: ChatSourceVersions?
    public let papers: [UUID: String]?

    init(displayOnly id: UUID, question: String, answer: String) {
        self.id = id
        self.question = question
        self.answer = answer
        profile = nil
        shelfID = nil
        sources = nil
        papers = nil
    }

    public init(
        turn: AgentTurn, profile: String, shelfID: UUID?, sources: ChatSourceVersions,
        papers: [UUID: String]
    ) {
        self.id = turn.id
        question = turn.question
        answer = turn.answer
        self.profile = profile
        self.shelfID = shelfID
        self.sources = sources
        self.papers = papers
    }

    public func canReplay(profile: String, shelfID: UUID?, state: LibraryState, pending: Set<UUID>) -> Bool {
        guard self.profile == profile, self.shelfID == shelfID, let sources, sources.permitsHistory,
            sources.isCurrent(in: state, excluding: pending), let papers
        else { return false }
        return papers.allSatisfy { id, revision in
            !pending.contains(id) && state.papers.first { $0.id == id }?.searchRevision == revision
        }
    }
}
