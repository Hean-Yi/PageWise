import Foundation

/// All Agent source pages are one-based; stored TextBlock pages remain zero-based.
public struct AgentCard: Identifiable, Sendable {
    public enum Kind: String, Sendable { case localPaper, evidence, onlineCandidate, navigation }
    public var id = UUID()
    public var kind: Kind
    public var title: String
    public var displayTitle: String {
        if case .shelf = removal { return title }
        return localImportDestination == nil ? PaperTitle.display(title) : title
    }
    /// Query that produced this result, scoped to this card's occurrence in the conversation.
    public var searchQuery: String?
    public var subtitle = ""
    public var authors: String? = nil
    public var year: String? = nil
    public var excerpt = ""
    public var sourcePage: Int?
    public var paperID: UUID?
    public var blockID: UUID?
    public var readingNoteID: UUID?
    public var researchMemoryID: UUID?
    public var noteModifiedAt: Date?
    public var candidateID: String?
    public var sourceURL: URL?
    public var sourceName: String?
    public var alternateVersionIDs: [UUID] = []
    public var hasDownload = false
    public var canLookUpFullText = false
    public var canAttemptDownload: Bool { hasDownload || canLookUpFullText }
    public var importState: AgentImportState = .unprepared
    public enum Removal: Sendable, Equatable {
        case paper(UUID)
        case shelf(UUID, members: Set<UUID>)
    }
    public enum ImportDestination: Sendable, Equatable {
        case unfiled
        case shelf(UUID)
    }
    public var localImportDestination: ImportDestination?
    public var removal: Removal?
    public var removalGeneration: Date?
    public var removalCompleted = false
    public var importError: String?
    public var canImport: Bool {
        canAttemptDownload && candidateID != nil && [.unprepared, .ready, .failed, .cancelled].contains(importState)
    }
    public var canOpen: Bool { paperID != nil }
    public init(kind: Kind, title: String) {
        self.kind = kind
        self.title = title
    }
}

public enum AgentImportState: String, Sendable {
    case unprepared, ready, queued, downloading, importing, imported, failed, cancelled
}

public struct AgentActivity: Identifiable, Sendable {
    public enum Status: String, Sendable { case running, succeeded, failed, cancelled }
    public let id = UUID()
    public var toolName: String
    public var subject: String?
    public var status: Status = .running
    public var cardIDs: [UUID] = []
    public var resultCount: Int? { status == .succeeded ? cardIDs.count : nil }
    public var isTruncated = false
    public var message: String?
    public init(toolName: String) { self.toolName = toolName }
}

public struct AgentPresentedResult: Identifiable, Sendable {
    public enum Purpose: String, Sendable {
        case recommendation, citation, match, navigation, importAction, readingNote, removal, localImport
    }
    /// The identifier of the registered card, which owns the source and any subsequent import state.
    public let id: UUID
    public let purpose: Purpose
    public let reason: String?
    public init(id: UUID, purpose: Purpose, reason: String? = nil) {
        self.id = id
        self.purpose = purpose
        self.reason = reason
    }
}

public struct AgentProcessNote: Identifiable, Sendable {
    public enum Kind: Sendable { case progress, thinking }
    public let id = UUID()
    public let beforeActivityCount: Int
    public let kind: Kind
    public let text: String
    public init(beforeActivityCount: Int, kind: Kind, text: String) {
        self.beforeActivityCount = beforeActivityCount
        self.kind = kind
        self.text = text
    }
}

public struct AgentClarification: Sendable, Equatable {
    public let question: String
    public let options: [String]
    public var reply: String?

    public init(question: String, options: [String]) {
        self.question = question
        self.options = options
    }
}

public struct AgentTurn: Identifiable, Sendable {
    public var id = UUID()
    public var question: String
    public var referencedCardID: UUID?
    public var referencedCardTitle: String?
    public var clarification: AgentClarification?
    public var answer = ""
    public var activities: [AgentActivity] = []
    public var suppliedPreferences: ChatSourceVersions?
    public var processNotes: [AgentProcessNote] = []
    public var presentedResults: [AgentPresentedResult] = []
    public var cards: [AgentCard] = []
    public var error: String?
    public var isCancelled = false
    public init(question: String) { self.question = question }

    /// Cards remain owned by the turn so later imports update every appearance of a candidate.
    public func cards(for activity: AgentActivity) -> [AgentCard] {
        activity.cardIDs.compactMap { id in cards.first { $0.id == id } }
    }
}

public struct AgentLimits: Sendable {
    /// Rounds in which the model may request tools. One answer-only request may follow.
    public var maxRounds = 16
    public var maxToolCalls = 48
    public var maxArgumentBytes = 4_096

    public func maxArgumentBytes(for toolName: String) -> Int {
        AgentToolName(rawValue: toolName)?.maxArgumentBytes(default: maxArgumentBytes) ?? maxArgumentBytes
    }
    public var maxResponseBytes = 1_000_000
    public var maxContextBytes = 80_000
    public var maxToolResultBytes = 12_000
    public var maxResults = 12
    public var maxQuestionBytes = 8_000
    public var maxHistoryTurns = 6
    public var maxTransientRetries = 2
    /// Tool definitions to advertise on this request. Standalone clients default to the full catalog.
    public var availableToolNames: Set<String>?
    public init() {}
}

public enum AgentToolBudgetError: Error {
    case batchExceedsRemainingCalls
}

public struct AgentToolCall: Codable, Sendable, Equatable {
    // The Gemini compatibility endpoint attaches a signed continuation to individual tool calls.
    struct ExtraContent: Codable, Sendable, Equatable {
        struct Google: Codable, Sendable, Equatable {
            let thoughtSignature: String
            enum CodingKeys: String, CodingKey { case thoughtSignature = "thought_signature" }
        }
        let google: Google?
    }

    public struct Function: Codable, Sendable, Equatable {
        public var name: String
        public var arguments: String
        public init(name: String, arguments: String) {
            self.name = name
            self.arguments = arguments
        }
    }
    public var id: String
    public var type: String
    public var function: Function
    var extraContent: ExtraContent?
    enum CodingKeys: String, CodingKey {
        case id, type, function
        case extraContent = "extra_content"
    }
    public init(id: String, name: String, arguments: String) {
        self.id = id
        type = "function"
        function = .init(name: name, arguments: arguments)
    }

    /// Validates tool call IDs and disambiguates cross-round ID collisions using `__r<n>` suffixes.
    public static func deduplicateIDs(
        _ calls: [AgentToolCall], existing: inout Set<String>,
        validateArguments: ((AgentToolCall) -> Bool)? = nil,
        errorMessage: String = "工具调用标识重复或格式无效。"
    ) throws -> [AgentToolCall] {
        var result = calls
        var batchIDs = Set<String>()
        for index in result.indices {
            let call = result[index]
            guard call.type == "function", !call.id.isEmpty, call.id.utf8.count <= 128,
                !call.id.contains(where: \.isWhitespace), batchIDs.insert(call.id).inserted,
                validateArguments?(call) ?? true
            else { throw ReaderError.message(errorMessage) }
            if !existing.insert(call.id).inserted {
                var salt = 2
                let base = String(call.id.prefix(112))
                var candidate = "\(base)__r\(salt)"
                while !existing.insert(candidate).inserted {
                    salt += 1
                    candidate = "\(base)__r\(salt)"
                }
                result[index].id = candidate
            }
        }
        return result
    }
}

/// Encodes a list-bearing tool payload within `maxBytes`, trimming trailing items if needed.
public func encodeBoundedToolJSON<Item>(
    items: [Item], initialTruncated: Bool = false, maxBytes: Int,
    oversizedError: String = "工具结果长度上限过小，无法提供结果。",
    encode: ([Item], Bool) throws -> Data
) throws -> (data: Data, kept: [Item], truncated: Bool) {
    var kept = items
    var truncated = initialTruncated
    while true {
        let data = try encode(kept, truncated)
        if data.count <= maxBytes { return (data, kept, truncated) }
        guard !kept.isEmpty else { throw ReaderError.message(oversizedError) }
        kept.removeLast()
        truncated = true
    }
}

/// Token accounting reported by streaming or non-streaming Chat Completions endpoints.
public struct StreamUsage: Codable, Sendable, Equatable {
    public struct PromptDetails: Codable, Sendable, Equatable {
        public let cachedTokens: Int?
        public init(cachedTokens: Int? = nil) { self.cachedTokens = cachedTokens }
        enum CodingKeys: String, CodingKey { case cachedTokens = "cached_tokens" }
    }
    public struct CompletionDetails: Codable, Sendable, Equatable {
        public let reasoningTokens: Int?
        public init(reasoningTokens: Int? = nil) { self.reasoningTokens = reasoningTokens }
        enum CodingKeys: String, CodingKey { case reasoningTokens = "reasoning_tokens" }
    }

    public let promptTokens: Int?
    public let completionTokens: Int?
    public let promptTokensDetails: PromptDetails?
    public let completionTokensDetails: CompletionDetails?

    public var cachedTokens: Int? { promptTokensDetails?.cachedTokens }
    public var reasoningTokens: Int? { completionTokensDetails?.reasoningTokens }

    public init(
        promptTokens: Int? = nil, completionTokens: Int? = nil,
        promptTokensDetails: PromptDetails? = nil, completionTokensDetails: CompletionDetails? = nil
    ) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.promptTokensDetails = promptTokensDetails
        self.completionTokensDetails = completionTokensDetails
    }

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case promptTokensDetails = "prompt_tokens_details"
        case completionTokensDetails = "completion_tokens_details"
    }
}

public struct AgentMessage: Codable, Sendable, Equatable {
    public var role: String
    public var content: String?
    public var toolCalls: [AgentToolCall]?
    public var toolCallID: String?
    public var reasoningContent: String?
    public var reasoningSignature: String?
    /// Local-only token telemetry captured from the provider response; intentionally excluded
    /// from `CodingKeys` so it is never serialized into outbound Chat Completions requests.
    public var usage: StreamUsage? = nil
    public init(
        role: String, content: String? = nil, toolCalls: [AgentToolCall]? = nil, toolCallID: String? = nil,
        reasoningContent: String? = nil, reasoningSignature: String? = nil, usage: StreamUsage? = nil
    ) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.reasoningContent = reasoningContent
        self.reasoningSignature = reasoningSignature
        self.usage = usage
    }
    enum CodingKeys: String, CodingKey {
        case role, content
        case toolCalls = "tool_calls"
        case toolCallID = "tool_call_id"
        case reasoningContent = "reasoning_content"
        case reasoningSignature = "reasoning_signature"
    }
}

public protocol AgentCompleting: Sendable {
    func respond(settings: ModelSettings, key: String, messages: [AgentMessage], limits: AgentLimits) async throws
        -> AgentMessage
    func respondStreaming(
        settings: ModelSettings, key: String, messages: [AgentMessage], limits: AgentLimits,
        onPartial: @escaping @Sendable (String) async throws -> Void
    ) async throws -> AgentMessage
    func respondStreaming(
        settings: ModelSettings, key: String, messages: [AgentMessage], limits: AgentLimits,
        onPartial: @escaping @Sendable (String) async throws -> Void,
        onReasoning: (@Sendable (String) async throws -> Void)?
    ) async throws -> AgentMessage
}

extension AgentCompleting {
    public func respondStreaming(
        settings: ModelSettings, key: String, messages: [AgentMessage], limits: AgentLimits,
        onPartial: @escaping @Sendable (String) async throws -> Void
    ) async throws -> AgentMessage {
        let result = try await respond(settings: settings, key: key, messages: messages, limits: limits)
        if let text = result.content { try await onPartial(text) }
        return result
    }

    public func respondStreaming(
        settings: ModelSettings, key: String, messages: [AgentMessage], limits: AgentLimits,
        onPartial: @escaping @Sendable (String) async throws -> Void,
        onReasoning: (@Sendable (String) async throws -> Void)?
    ) async throws -> AgentMessage {
        let result = try await respondStreaming(
            settings: settings, key: key, messages: messages, limits: limits, onPartial: onPartial)
        if let onReasoning, let thought = result.reasoningContent, !thought.isEmpty {
            try await onReasoning(thought)
        }
        return result
    }
}
