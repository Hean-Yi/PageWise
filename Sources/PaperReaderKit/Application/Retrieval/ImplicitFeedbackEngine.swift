import Foundation

/// Bounded, zero-LLM-cost implicit feedback profile learned strictly from local reader actions
/// (editing/deleting close-reading dimensions and clicking lexical vs. semantic retrieval hits).
/// Uses a 30-day exponential decay half-life and optional per-shelf scoping so older habits
/// fade naturally and do not leak across unrelated research topics.
/// Stored as a disposable derived file that can be reset at any time without touching the main DB.
public struct ImplicitFeedbackProfile: Codable, Sendable, Equatable {
    public enum DimensionEvent: String, Sendable {
        case opened, edited, deleted
    }

    public static let halfLifeSeconds: TimeInterval = 30 * 24 * 3600

    public struct DimensionSignal: Codable, Sendable, Equatable {
        public var opened: Double = 0
        public var edited: Double = 0
        public var deleted: Double = 0
        public var lastUpdatedAt: Date?

        public init(opened: Double = 0, edited: Double = 0, deleted: Double = 0, lastUpdatedAt: Date? = nil) {
            self.opened = opened
            self.edited = edited
            self.deleted = deleted
            self.lastUpdatedAt = lastUpdatedAt
        }

        public var total: Double { opened + edited + deleted }

        public func decayed(at now: Date) -> DimensionSignal {
            guard let lastUpdatedAt else { return self }
            let elapsed = max(0, now.timeIntervalSince(lastUpdatedAt))
            guard elapsed > 0 else { return self }
            let factor = pow(0.5, elapsed / ImplicitFeedbackProfile.halfLifeSeconds)
            return DimensionSignal(
                opened: opened * factor, edited: edited * factor, deleted: deleted * factor, lastUpdatedAt: now)
        }

        /// Positive engagement score in `[-1.0, 1.0]`. Edits weigh strongest, deletions penalize.
        public var affinity: Double {
            guard total > 0 else { return 0 }
            let positive = opened * 0.6 + edited * 1.4
            let negative = deleted * 1.2
            return max(-1.0, min(1.0, (positive - negative) / total))
        }
    }

    public struct RetrievalSignal: Codable, Sendable, Equatable {
        public var lexicalHits: Double = 0
        public var semanticHits: Double = 0
        public var lastUpdatedAt: Date?

        public init(lexicalHits: Double = 0, semanticHits: Double = 0, lastUpdatedAt: Date? = nil) {
            self.lexicalHits = lexicalHits
            self.semanticHits = semanticHits
            self.lastUpdatedAt = lastUpdatedAt
        }

        public var total: Double { lexicalHits + semanticHits }

        public func decayed(at now: Date) -> RetrievalSignal {
            guard let lastUpdatedAt else { return self }
            let elapsed = max(0, now.timeIntervalSince(lastUpdatedAt))
            guard elapsed > 0 else { return self }
            let factor = pow(0.5, elapsed / ImplicitFeedbackProfile.halfLifeSeconds)
            return RetrievalSignal(
                lexicalHits: lexicalHits * factor, semanticHits: semanticHits * factor, lastUpdatedAt: now)
        }
    }

    public struct GraphRelationSignal: Codable, Sendable, Equatable {
        public var clicked: Double = 0
        public var dismissed: Double = 0
        public var lastUpdatedAt: Date?

        public init(clicked: Double = 0, dismissed: Double = 0, lastUpdatedAt: Date? = nil) {
            self.clicked = clicked
            self.dismissed = dismissed
            self.lastUpdatedAt = lastUpdatedAt
        }

        public var total: Double { clicked + dismissed }

        public func decayed(at now: Date) -> GraphRelationSignal {
            guard let lastUpdatedAt else { return self }
            let elapsed = max(0, now.timeIntervalSince(lastUpdatedAt))
            guard elapsed > 0 else { return self }
            let factor = pow(0.5, elapsed / ImplicitFeedbackProfile.halfLifeSeconds)
            return GraphRelationSignal(clicked: clicked * factor, dismissed: dismissed * factor, lastUpdatedAt: now)
        }
    }

    public var dimensions: [String: DimensionSignal] = [:]
    public var scopedDimensions: [String: [String: DimensionSignal]] = [:]
    public var retrieval = RetrievalSignal()
    public var scopedRetrieval: [String: RetrievalSignal] = [:]
    public var graphRelations: [String: GraphRelationSignal] = [:]
    public var scopedGraphRelations: [String: [String: GraphRelationSignal]] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case dimensions, scopedDimensions, retrieval, scopedRetrieval, graphRelations, scopedGraphRelations
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dimensions = try container.decodeIfPresent([String: DimensionSignal].self, forKey: .dimensions) ?? [:]
        scopedDimensions =
            try container.decodeIfPresent([String: [String: DimensionSignal]].self, forKey: .scopedDimensions) ?? [:]
        retrieval = try container.decodeIfPresent(RetrievalSignal.self, forKey: .retrieval) ?? RetrievalSignal()
        scopedRetrieval =
            try container.decodeIfPresent([String: RetrievalSignal].self, forKey: .scopedRetrieval) ?? [:]
        graphRelations =
            try container.decodeIfPresent([String: GraphRelationSignal].self, forKey: .graphRelations) ?? [:]
        scopedGraphRelations =
            try container.decodeIfPresent([String: [String: GraphRelationSignal]].self, forKey: .scopedGraphRelations)
            ?? [:]
    }

    public var totalSignals: Int {
        let dimSum = dimensions.values.reduce(0.0) { $0 + $1.total }
        let graphSum = graphRelations.values.reduce(0.0) { $0 + $1.total }
        return Int((dimSum + retrieval.total + graphSum).rounded())
    }

    public mutating func recordDimension(
        _ dimension: CloseReadingDimension, event: DimensionEvent, shelfID: UUID? = nil, at now: Date = Date()
    ) {
        Self.applyDimension(event, to: &dimensions, key: dimension.rawValue, at: now)
        if let shelfID {
            var table = scopedDimensions[shelfID.uuidString] ?? [:]
            Self.applyDimension(event, to: &table, key: dimension.rawValue, at: now)
            scopedDimensions[shelfID.uuidString] = table
        }
    }

    private static func applyDimension(
        _ event: DimensionEvent, to table: inout [String: DimensionSignal], key: String, at now: Date
    ) {
        var signal = (table[key] ?? DimensionSignal()).decayed(at: now)
        switch event {
        case .opened: signal.opened += 1
        case .edited: signal.edited += 1
        case .deleted: signal.deleted += 1
        }
        signal.lastUpdatedAt = now
        table[key] = signal
    }

    public mutating func recordRetrievalClick(
        matchedLexical: Bool, matchedSemantic: Bool, shelfID: UUID? = nil, at now: Date = Date()
    ) {
        guard matchedLexical != matchedSemantic else { return }
        var decayed = retrieval.decayed(at: now)
        if matchedLexical { decayed.lexicalHits += 1 }
        if matchedSemantic { decayed.semanticHits += 1 }
        decayed.lastUpdatedAt = now
        retrieval = decayed
        if let shelfID {
            let key = shelfID.uuidString
            var scoped = (scopedRetrieval[key] ?? RetrievalSignal()).decayed(at: now)
            if matchedLexical { scoped.lexicalHits += 1 }
            if matchedSemantic { scoped.semanticHits += 1 }
            scoped.lastUpdatedAt = now
            scopedRetrieval[key] = scoped
        }
    }

    private func effectiveRetrieval(shelfID: UUID?, at now: Date) -> RetrievalSignal {
        if let shelfID {
            return (scopedRetrieval[shelfID.uuidString] ?? RetrievalSignal()).decayed(at: now)
        }
        return retrieval.decayed(at: now)
    }

    /// Bayesian-smoothed lexical RRF multiplier clamped to `[0.75, 1.35]`.
    /// Stays at `1.0` until at least 4 decayed discriminative clicks have accumulated in the target scope.
    public var lexicalWeightMultiplier: Double {
        lexicalWeightMultiplier(shelfID: nil, at: Date())
    }

    public func lexicalWeightMultiplier(shelfID: UUID? = nil, at now: Date = Date()) -> Double {
        let current = effectiveRetrieval(shelfID: shelfID, at: now)
        guard current.total >= 4 else { return 1.0 }
        let prior = 4.0
        let ratio = (current.lexicalHits + prior) / (current.total + prior * 2.0)
        return max(0.75, min(1.35, 0.5 + ratio))
    }

    /// Bayesian-smoothed semantic RRF multiplier clamped to `[0.75, 1.35]`.
    public var semanticWeightMultiplier: Double {
        semanticWeightMultiplier(shelfID: nil, at: Date())
    }

    public func semanticWeightMultiplier(shelfID: UUID? = nil, at now: Date = Date()) -> Double {
        let current = effectiveRetrieval(shelfID: shelfID, at: now)
        guard current.total >= 4 else { return 1.0 }
        let prior = 4.0
        let ratio = (current.semanticHits + prior) / (current.total + prior * 2.0)
        return max(0.75, min(1.35, 0.5 + ratio))
    }

    private func effectiveDimensions(shelfID: UUID?, at now: Date) -> [String: DimensionSignal] {
        if let shelfID, let scoped = scopedDimensions[shelfID.uuidString] {
            let decayedScoped = scoped.mapValues { $0.decayed(at: now) }
            let scopedTotal = decayedScoped.values.reduce(0.0) { $0 + $1.total }
            if scopedTotal >= 3 { return decayedScoped }
        }
        return dimensions.mapValues { $0.decayed(at: now) }
    }

    public func preferredDimensions(limit: Int = 2, shelfID: UUID? = nil, at now: Date = Date())
        -> [CloseReadingDimension]
    {
        let table = effectiveDimensions(shelfID: shelfID, at: now)
        return CloseReadingDimension.allCases
            .compactMap { dim -> (CloseReadingDimension, Double)? in
                guard let signal = table[dim.rawValue], signal.total >= 3, signal.affinity >= 0.35 else {
                    return nil
                }
                return (dim, signal.affinity)
            }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
            .map(\.0)
    }

    public func deprioritizedDimensions(shelfID: UUID? = nil, at now: Date = Date()) -> [CloseReadingDimension] {
        let table = effectiveDimensions(shelfID: shelfID, at: now)
        return CloseReadingDimension.allCases.filter { dim in
            guard let signal = table[dim.rawValue], signal.total >= 3 else { return false }
            return signal.deleted / signal.total > 0.5
        }
    }

    public mutating func recordGraphRelation(
        _ relation: KnowledgeGraphEdge.Relation, dismissed: Bool = false, shelfID: UUID? = nil, at now: Date = Date()
    ) {
        Self.applyGraphRelation(dismissed: dismissed, to: &graphRelations, key: relation.rawValue, at: now)
        if let shelfID {
            var table = scopedGraphRelations[shelfID.uuidString] ?? [:]
            Self.applyGraphRelation(dismissed: dismissed, to: &table, key: relation.rawValue, at: now)
            scopedGraphRelations[shelfID.uuidString] = table
        }
    }

    private static func applyGraphRelation(
        dismissed: Bool, to table: inout [String: GraphRelationSignal], key: String, at now: Date
    ) {
        var signal = (table[key] ?? GraphRelationSignal()).decayed(at: now)
        if dismissed {
            signal.dismissed += 1
        } else {
            signal.clicked += 1
        }
        signal.lastUpdatedAt = now
        table[key] = signal
    }

    /// Shelf-isolated Bayesian-smoothed PPR edge weight multipliers clamped to `[0.75, 1.35]`.
    public func graphRelationWeightMultipliers(shelfID: UUID? = nil, at now: Date = Date())
        -> [KnowledgeGraphEdge.Relation: Double]
    {
        let rawTable: [String: GraphRelationSignal] =
            if let shelfID {
                scopedGraphRelations[shelfID.uuidString] ?? [:]
            } else {
                graphRelations
            }
        var result: [KnowledgeGraphEdge.Relation: Double] = [:]
        for relation in KnowledgeGraphEdge.Relation.allCases {
            guard let raw = rawTable[relation.rawValue] else { continue }
            let decayed = raw.decayed(at: now)
            guard decayed.total >= 2 else { continue }
            let prior = 2.0
            let ratio = (decayed.clicked + prior) / (decayed.total + prior * 2.0)
            result[relation] = max(0.75, min(1.35, 0.5 + ratio))
        }
        return result
    }

    /// Produces a compact implicit focus hint for CloseReading without mutating static system prompts.
    public func closeReadingFocusHint(shelfID: UUID? = nil, at now: Date = Date()) -> String? {
        let preferred = preferredDimensions(shelfID: shelfID, at: now)
        let deprioritized = deprioritizedDimensions(shelfID: shelfID, at: now)
        var clauses: [String] = []
        if !preferred.isEmpty {
            clauses.append("优先展开" + preferred.map(\.title).joined(separator: "、") + "维度")
        }
        if !deprioritized.isEmpty {
            clauses.append("适度精简" + deprioritized.map(\.title).joined(separator: "、") + "维度的常规铺陈")
        }
        guard !clauses.isEmpty else { return nil }
        return "（隐式阅读侧重：" + clauses.joined(separator: "；") + "）"
    }
}

/// Disposable local store for `ImplicitFeedbackProfile` under `DerivedIndexes/implicit_feedback.json`.
/// Serializes all read-modify-write mutations inside the actor so concurrent UI signals never lose updates.
public actor ImplicitFeedbackStore {
    private let fileURL: URL
    private var cached: ImplicitFeedbackProfile?

    public init(root: URL) {
        fileURL = root.appendingPathComponent("DerivedIndexes", isDirectory: true)
            .appendingPathComponent("implicit_feedback.json")
    }

    public func load() -> ImplicitFeedbackProfile {
        if let cached { return cached }
        guard let data = try? Data(contentsOf: fileURL),
            let profile = try? JSONDecoder().decode(ImplicitFeedbackProfile.self, from: data)
        else {
            let empty = ImplicitFeedbackProfile()
            cached = empty
            return empty
        }
        cached = profile
        return profile
    }

    public func save(_ profile: ImplicitFeedbackProfile) {
        cached = profile
        persist(profile)
    }

    @discardableResult
    public func recordDimension(
        _ dimension: CloseReadingDimension, event: ImplicitFeedbackProfile.DimensionEvent,
        shelfID: UUID? = nil, at now: Date = Date()
    ) -> ImplicitFeedbackProfile {
        var current = load()
        current.recordDimension(dimension, event: event, shelfID: shelfID, at: now)
        cached = current
        persist(current)
        return current
    }

    @discardableResult
    public func recordRetrievalClick(
        matchedLexical: Bool, matchedSemantic: Bool, shelfID: UUID? = nil, at now: Date = Date()
    ) -> ImplicitFeedbackProfile {
        var current = load()
        current.recordRetrievalClick(
            matchedLexical: matchedLexical, matchedSemantic: matchedSemantic, shelfID: shelfID, at: now)
        cached = current
        persist(current)
        return current
    }

    @discardableResult
    public func recordGraphRelation(
        _ relation: KnowledgeGraphEdge.Relation, dismissed: Bool = false, shelfID: UUID? = nil, at now: Date = Date()
    ) -> ImplicitFeedbackProfile {
        var current = load()
        current.recordGraphRelation(relation, dismissed: dismissed, shelfID: shelfID, at: now)
        cached = current
        persist(current)
        return current
    }

    public func reset() {
        cached = ImplicitFeedbackProfile()
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func persist(_ profile: ImplicitFeedbackProfile) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(profile) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
