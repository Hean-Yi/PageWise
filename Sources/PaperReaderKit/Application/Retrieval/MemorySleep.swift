import CryptoKit
import Foundation

/// Model summaries are derivative. Every input in the model call must still be valid.
public struct MemorySleepEdition: Codable, Equatable, Sendable {
    public struct Connection: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case duplicate, related, compare, superseded, refine }
        public let kind: Kind
        public let members: [UUID]
        public var summary: String?
        public var inputs: [UUID]?
        public var current: UUID?
    }

    public struct SupersededPair: Codable, Equatable, Hashable, Sendable {
        public let oldID: UUID
        public let replacementID: UUID

        public init(oldID: UUID, replacementID: UUID) {
            self.oldID = oldID
            self.replacementID = replacementID
        }
    }

    public private(set) var revision: UUID?
    public private(set) var connections: [Connection] = []
    private var previousConnections: [Connection]?
    private var lastSupersededPairs: [SupersededPair]?
    private var versions: [UUID: Data] = [:]
    private var reviewed: Set<UUID> = []
    private var retryOnce: Set<UUID>?
    private var lastReviewedScope: String?
    public var hasPendingReview: Bool { reviewed.count < versions.count }
    public var canUndoConsolidation: Bool { previousConnections != nil }

    /// Superseded `(oldID, replacementID)` pairs captured at consolidation time so they survive
    /// subsequent `reconcile` passes after main records are marked `invalidAt`.
    public var undoableSupersededPairs: [SupersededPair] {
        if let lastSupersededPairs { return lastSupersededPairs }
        guard let previous = previousConnections else { return [] }
        let priorPairs = Self.supersededPairs(in: previous)
        let currentPairs = Self.supersededPairs(in: connections)
        return Array(currentPairs.subtracting(priorPairs)).sorted {
            if $0.oldID != $1.oldID { return $0.oldID.uuidString < $1.oldID.uuidString }
            return $0.replacementID.uuidString < $1.replacementID.uuidString
        }
    }

    private static func supersededPairs(in list: [Connection]) -> Set<SupersededPair> {
        var result = Set<SupersededPair>()
        for group in list where group.kind == .superseded {
            guard let current = group.current else { continue }
            for member in group.members where member != current {
                result.insert(SupersededPair(oldID: member, replacementID: current))
            }
        }
        return result
    }

    public mutating func undoLastConsolidation() -> Bool {
        guard let previous = previousConnections else { return false }
        connections = previous
        previousConnections = nil
        lastSupersededPairs = nil
        revision = UUID()
        return true
    }

    public init() {}

    static func signature(_ item: MemoryItem) throws -> Data {
        // Recall telemetry (`lastRecalledAt`, `recallCount`) is salience metadata, not a content
        // revision. Exclude it so reading a memory never invalidates consolidated connections.
        var normalized = item
        normalized.lastRecalledAt = nil
        normalized.recallCount = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: try encoder.encode(normalized)))
    }

    public func liveConnections(for items: [MemoryItem]) -> [Connection] {
        guard !connections.isEmpty else { return [] }
        let valid = Set(
            items.compactMap { item -> UUID? in
                guard !item.deleted, let saved = versions[item.id], (try? Self.signature(item)) == saved else {
                    return nil
                }
                return item.id
            })
        return connections.compactMap {
            guard Set($0.inputs ?? $0.members).isSubset(of: valid) else { return nil }
            return $0
        }
    }

    /// A related topic can share the current decision. Resolve every obsolete ID to the
    /// terminal decision before ranking so recalling the oldest wording cannot revive it.
    public func recallConnections(for items: [MemoryItem]) -> [Connection] {
        let live = liveConnections(for: items)
        let changes = live.filter { $0.kind == .superseded && $0.current != nil }
        guard !changes.isEmpty else { return live }
        let byCurrent = Dictionary(grouping: changes) { $0.current! }
        let obsolete = Set(changes.flatMap { change in change.members.filter { $0 != change.current } })
        var result = live.filter { $0.kind != .superseded && obsolete.isDisjoint(with: $0.members) }
        for current in byCurrent.keys.sorted(by: { $0.uuidString < $1.uuidString }) where !obsolete.contains(current) {
            guard let latest = byCurrent[current]?.last else { continue }
            var pending = [current]
            var members = Set([current])
            var inputs = Set<UUID>()
            while let id = pending.popLast() {
                for step in byCurrent[id] ?? [] {
                    inputs.formUnion(step.inputs ?? step.members)
                    for earlier in step.members where members.insert(earlier).inserted { pending.append(earlier) }
                }
            }
            result.append(
                Connection(
                    kind: .superseded, members: members.sorted { $0.uuidString < $1.uuidString },
                    summary: latest.summary, inputs: Array(inputs), current: current))
        }
        return result
    }

    struct Candidate: Encodable {
        let id: UUID
        let text: String
        let preference: ReaderPreference?
        let protected: Bool
        let source: String
        let scope: String
        let shelf: String?
        let recorded: Date
    }

    /// Resolve the project/shelf isolation key for any research memory. Memories originating from
    /// papers on different shelves must never be batched, merged or superseded across projects.
    static func scopeKey(
        for item: MemoryItem, origins: ResearchMemoryOrigins, state: LibraryState
    ) -> (key: String, shelfName: String?) {
        if let scope = item.preference?.scope {
            switch scope {
            case .library:
                return ("library", nil)
            case .shelf(let id):
                let name = state.shelves.first { $0.id == id }?.name
                return ("shelf:" + id.uuidString, name)
            case .paper(let id):
                if let shelfID = state.paperShelfIDs[id.uuidString] {
                    let name = state.shelves.first { $0.id == shelfID }?.name
                    return ("shelf:" + shelfID.uuidString, name)
                }
                return ("paper:" + id.uuidString, nil)
            }
        }
        switch origins.resolve(item) {
        case .reader:
            return ("library", nil)
        case .paper(let paperID):
            if let shelfID = state.paperShelfIDs[paperID.uuidString] {
                let name = state.shelves.first { $0.id == shelfID }?.name
                return ("shelf:" + shelfID.uuidString, name)
            }
            return ("unfiled", nil)
        case nil:
            return ("unknown", nil)
        }
    }

    static func eligible(_ state: LibraryState) -> [MemoryItem] {
        let origins = ResearchMemoryOrigins(state: state, excluding: [])
        return state.memories.filter { $0.isActive && !$0.isResponsePreference && origins.resolve($0) != nil }.sorted {
            let left = scopeKey(for: $0, origins: origins, state: state).key
            let right = scopeKey(for: $1, origins: origins, state: state).key
            if left != right { return left < right }
            return $0.createdAt != $1.createdAt ? $0.createdAt < $1.createdAt : $0.id.uuidString < $1.id.uuidString
        }
    }

    mutating func reconcile(_ items: [MemoryItem]) throws {
        let next = try Dictionary(uniqueKeysWithValues: items.map { ($0.id, try Self.signature($0)) })
        guard next != versions else { return }
        let revised = liveConnections(for: items)
        let connectionsBefore = connections
        if revised != connections { revision = UUID() }
        connections = revised
        reviewed = reviewed.filter { next[$0] != nil && next[$0] == versions[$0] }
        let retries = retryOnce?.filter { next[$0] != nil && next[$0] == versions[$0] }
        retryOnce = retries?.isEmpty == false ? retries : nil
        // A changed input invalidates the generated statements that used it, even when the
        // surviving members had no edits. Let the next idle batch reconstruct those records.
        for group in connectionsBefore where !revised.contains(group) {
            reviewed.subtract(group.members)
        }
        versions = next
    }

    func batch(_ items: [MemoryItem], state: LibraryState, semantic: SemanticPassageIndex? = nil) async -> [Candidate] {
        guard hasPendingReview else { return [] }
        let remaining = items.filter { !reviewed.contains($0.id) }
        guard !remaining.isEmpty else { return [] }
        let origins = ResearchMemoryOrigins(state: state, for: items)
        let pendingScopes = Array(Set(remaining.map { Self.scopeKey(for: $0, origins: origins, state: state).key }))
            .sorted()
        guard let targetScope = Self.nextFairScope(in: pendingScopes, after: lastReviewedScope) else { return [] }
        let changed = Array(
            remaining.filter { Self.scopeKey(for: $0, origins: origins, state: state).key == targetScope }.prefix(20))
        let earlier = items.filter {
            reviewed.contains($0.id) && Self.scopeKey(for: $0, origins: origins, state: state).key == targetScope
        }
        var semanticScores: [UUID: Double] = [:]
        if let semantic, !changed.isEmpty, !earlier.isEmpty {
            let passages = items.map {
                SemanticPassage(sourceID: $0.id, text: String($0.text.prefix(400)))
            }
            if await semantic.isAvailable() {
                try? await semantic.prepare(passages)
            }
            let allowedEarlier = Set(earlier.map(\.id))
            // Query per changed item and fuse via RRF so unrelated topics in the same batch do not
            // smear into a single averaged embedding vector.
            for item in changed.prefix(12) {
                let query = String(item.text.prefix(400))
                let matches =
                    (try? await semantic.matches(
                        query, passages: passages, allowed: allowedEarlier, limit: 6)) ?? []
                for (rank, match) in matches.enumerated() {
                    semanticScores[match.passage.sourceID, default: 0] += 1.0 / Double(10 + rank)
                }
            }
        }
        let anchors = Self.anchorOrder(changed: changed, earlier: earlier, semanticScores: semanticScores)
        let selected = changed + anchors
        return selected.map { item in
            let source: String
            switch origins.resolve(item) {
            case .reader: source = "reader"
            case .paper(let id): source = "paper/" + id.uuidString
            case nil: source = "unknown"
            }
            let resolvedScope = Self.scopeKey(for: item, origins: origins, state: state)
            return Candidate(
                id: item.id, text: String(item.text.prefix(400)), preference: item.preference,
                protected: item.userEdited || item.isResponsePreference, source: source, scope: resolvedScope.key,
                shelf: resolvedScope.shelfName, recorded: item.createdAt)
        }
    }

    /// Lexical and semantic recall both nominate anchors. Semantic neighbours come first so a
    /// Chinese memory can meet its English paraphrase during idle consolidation.
    static func anchorOrder(
        changed: [MemoryItem], earlier: [MemoryItem], semanticScores: [UUID: Double]
    ) -> [MemoryItem] {
        let terms = changed.reduce(into: Set<String>()) { $0.formUnion(Retriever.expandedTokens($1.text)) }
        let scored = earlier.map { item -> (item: MemoryItem, semantic: Double, overlap: Int) in
            (
                item, semanticScores[item.id] ?? 0,
                Retriever.expandedTokens(item.text).intersection(terms).count
            )
        }
        return scored.sorted { left, right in
            if (left.semantic > 0) != (right.semantic > 0) { return left.semantic > 0 }
            if left.semantic != right.semantic { return left.semantic > right.semantic }
            if left.overlap != right.overlap { return left.overlap > right.overlap }
            if left.item.createdAt != right.item.createdAt { return left.item.createdAt > right.item.createdAt }
            return left.item.id.uuidString < right.item.id.uuidString
        }.prefix(8).map(\.item)
    }

    static func nextFairScope(in sortedScopes: [String], after last: String?) -> String? {
        guard !sortedScopes.isEmpty else { return nil }
        if let last, let next = sortedScopes.first(where: { $0 > last }) {
            return next
        }
        return sortedScopes.first
    }

    /// A service may return a malformed response or suggest only nonexistent records.
    /// Give each unchanged input one additional attempt, even after an app restart.
    private mutating func finishReview(_ batch: [Candidate], accepted: Bool) {
        let pending = Set(batch.map(\.id)).subtracting(reviewed)
        var retries = retryOnce ?? []
        let finished = accepted ? pending : pending.intersection(retries)
        reviewed.formUnion(finished)
        retries.formUnion(pending.subtracting(finished))
        retries.subtract(finished)
        retryOnce = retries.isEmpty ? nil : retries
        if let scope = batch.first?.scope {
            lastReviewedScope = scope
        }
    }

    /// Extract a JSON object payload even when a lightweight model wraps it in Markdown code fences
    /// or adds brief surrounding prose.
    public static func extractJSONObject(from raw: String) -> Data? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.first == "{" && trimmed.last == "}" {
            return Data(trimmed.utf8)
        }
        var candidate = trimmed
        if candidate.hasPrefix("```") {
            if let firstNewline = candidate.firstIndex(of: "\n") {
                candidate = String(candidate[candidate.index(after: firstNewline)...])
            }
            if let closingFence = candidate.range(of: "```", options: .backwards) {
                candidate = String(candidate[..<closingFence.lowerBound])
            }
            candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.first == "{" && candidate.last == "}" {
                return Data(candidate.utf8)
            }
        }
        guard let start = candidate.firstIndex(of: "{"), let end = candidate.lastIndex(of: "}"), start < end else {
            return nil
        }
        return Data(candidate[start...end].utf8)
    }

    mutating func accept(_ response: String, batch: [Candidate], prior: [Connection]) {
        struct Report: Decodable {
            let groups: [Connection]
            let retire: [[UUID]]?
        }
        guard let jsonData = Self.extractJSONObject(from: response),
            let parsed = try? JSONDecoder().decode(Report.self, from: jsonData)
        else {
            finishReview(batch, accepted: false)
            return
        }
        let available = Dictionary(uniqueKeysWithValues: batch.map { ($0.id, $0) })
        let before = connections
        let retirements = (parsed.retire ?? []).prefix(12).map { Set($0) }
        connections.removeAll { entry in
            prior.contains(entry) && retirements.contains(Set(entry.members))
        }
        var accepted = connections.count != before.count || (parsed.groups.isEmpty && retirements.isEmpty)
        for group in parsed.groups.prefix(12) {
            let members = Array(Set(group.members)).sorted { $0.uuidString < $1.uuidString }
            guard (group.kind == .refine ? 1...1 : 2...6).contains(members.count),
                let summary = group.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
                !summary.isEmpty, summary.count <= 240,
                let first = available[members[0]],
                members.allSatisfy({
                    available[$0] != nil && available[$0]?.scope == first.scope
                        && available[$0]?.preference?.scope == first.preference?.scope
                }),
                group.kind != .refine || first.protected == false
            else { continue }
            let updated = Set(members)
            if group.kind == .superseded {
                guard let id = group.current, let current = available[id], members.contains(id),
                    members.allSatisfy({
                        $0 == id || (available[$0]?.protected == false && available[$0]!.recorded < current.recorded)
                    })
                else { continue }
                // An older entry has only one successor. Replacing that decision requires
                // retiring its visible relation. B -> C can extend A -> B independently.
                let outgoing = updated.subtracting([id])
                guard
                    !connections.contains(where: { prior in
                        prior.kind == .superseded && prior.current != id
                            && !outgoing.isDisjoint(with: prior.members.filter { $0 != prior.current })
                    })
                else { continue }
            }
            // Scope invalidation strictly to this group's members and any overlapping existing
            // connections, so editing an unrelated memory in the same batch never invalidates this
            // group while genuine transitive chains stay protected.
            let groupInputs = Set(
                members
                    + connections.filter { !updated.isDisjoint(with: $0.members) }.flatMap { $0.inputs ?? $0.members }
            ).sorted { $0.uuidString < $1.uuidString }
            connections.removeAll { existing in
                if existing.kind == .superseded {
                    return group.kind == .superseded && existing.current == group.current
                        && Set(existing.members) == updated
                }
                return group.kind != .superseded && !updated.isDisjoint(with: existing.members)
            }
            connections.append(
                Connection(
                    kind: group.kind, members: members, summary: summary, inputs: groupInputs,
                    current: group.current))
            accepted = true
        }
        if before != connections {
            previousConnections = before
            let addedSuperseded = Self.supersededPairs(in: connections).subtracting(Self.supersededPairs(in: before))
            lastSupersededPairs = Array(addedSuperseded).sorted {
                if $0.oldID != $1.oldID { return $0.oldID.uuidString < $1.oldID.uuidString }
                return $0.replacementID.uuidString < $1.replacementID.uuidString
            }
            revision = UUID()
        }
        finishReview(batch, accepted: accepted)
    }
}

public actor MemorySleepStore {
    public struct ReviewInput: Sendable {
        public let json: String
        fileprivate let versions: [UUID: Data]

        public func isCurrent(in state: LibraryState, excluding pending: Set<UUID> = []) -> Bool {
            let items = state.memories.filter { versions[$0.id] != nil }
            let origins = ResearchMemoryOrigins(state: state, excluding: pending, for: items)
            return items.count == versions.count
                && items.allSatisfy {
                    origins.resolve($0) != nil && (try? MemorySleepEdition.signature($0)) == versions[$0.id]
                }
        }
    }

    private let store: LibraryStore
    private let semantic: SemanticPassageIndex?
    public init(store: LibraryStore, semantic: SemanticPassageIndex? = nil) {
        self.store = store
        self.semantic = semantic
    }
    public typealias Review = @Sendable (ReviewInput) async throws -> String

    public func load() async throws -> MemorySleepEdition {
        guard let data = try await store.readResearchCheckpoint(.sleep),
            let edition = try? JSONDecoder().decode(MemorySleepEdition.self, from: data)
        else { return MemorySleepEdition() }
        return edition
    }

    public struct UndoResult: Sendable, Equatable {
        public let edition: MemorySleepEdition
        public let revertedSuperseded: [MemorySleepEdition.SupersededPair]
    }

    public func undoLastConsolidation() async throws -> UndoResult? {
        guard let (_, revision) = await store.committedResearchState() else { return nil }
        let previousBytes = try await store.readResearchCheckpoint(.sleep)
        guard let previousBytes,
            var edition = try? JSONDecoder().decode(MemorySleepEdition.self, from: previousBytes)
        else { return nil }
        let reverted = edition.undoableSupersededPairs
        guard edition.undoLastConsolidation() else { return nil }
        let payload = try JSONEncoder().encode(edition)
        guard
            try await store.publishResearchCheckpoint(
                payload, revision: revision, table: .sleep, previousPayload: previousBytes)
        else { return nil }
        return UndoResult(edition: edition, revertedSuperseded: reverted)
    }

    public func run(review: Review? = nil) async throws -> MemorySleepEdition {
        guard let (state, revision) = await store.committedResearchState() else { return MemorySleepEdition() }
        let previousBytes = try await store.readResearchCheckpoint(.sleep)
        let previous =
            previousBytes.flatMap { try? JSONDecoder().decode(MemorySleepEdition.self, from: $0) }
            ?? MemorySleepEdition()
        var edition = previous
        let items = MemorySleepEdition.eligible(state)
        try edition.reconcile(items)
        let batch = await edition.batch(items, state: state, semantic: semantic)
        if let review, !batch.isEmpty {
            try Task.checkCancellation()
            struct Input: Encodable {
                let records: [MemorySleepEdition.Candidate]
                let active: [MemorySleepEdition.Connection]
            }
            let ids = Set(batch.map(\.id))
            let prior = Array(edition.connections.filter { Set($0.members).isSubset(of: ids) }.prefix(12))
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let active = prior.map { connection in
                var visible = connection
                visible.inputs = nil
                return visible
            }
            let input = try encoder.encode(Input(records: batch, active: active))
            let dependencies = ids.union(prior.flatMap { $0.inputs ?? $0.members })
            let versions = try Dictionary(
                uniqueKeysWithValues: items.filter { dependencies.contains($0.id) }.map {
                    ($0.id, try MemorySleepEdition.signature($0))
                })
            let result = try await review(ReviewInput(json: String(decoding: input, as: UTF8.self), versions: versions))
            edition.accept(result, batch: batch, prior: prior)
        }
        try Task.checkCancellation()
        if edition != previous {
            let payload = try JSONEncoder().encode(edition)
            guard
                try await store.publishResearchCheckpoint(
                    payload, revision: revision, table: .sleep, previousPayload: previousBytes)
            else {
                throw ReaderError.message("整理期间来源有更新，将按新来源重新整理。")
            }
        }
        return edition
    }
}
