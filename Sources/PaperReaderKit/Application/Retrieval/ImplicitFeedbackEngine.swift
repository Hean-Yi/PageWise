import Foundation

/// Bounded, zero-LLM-cost implicit feedback profile learned strictly from local reader actions
/// (e.g., editing/deleting close-reading dimensions or clicking lexical vs. semantic hits).
/// Stored as a disposable derived file that can be reset at any time without touching the main DB.
public struct ImplicitFeedbackProfile: Codable, Sendable, Equatable {
    public enum DimensionEvent: String, Sendable {
        case opened, edited, deleted
    }

    public struct DimensionSignal: Codable, Sendable, Equatable {
        public var opened = 0
        public var edited = 0
        public var deleted = 0

        public var total: Int { opened + edited + deleted }

        /// Positive engagement score in `[-1.0, 1.0]`. Edits weigh strongest, deletions penalize.
        public var affinity: Double {
            guard total > 0 else { return 0 }
            let positive = Double(opened) * 0.6 + Double(edited) * 1.4
            let negative = Double(deleted) * 1.2
            return max(-1.0, min(1.0, (positive - negative) / Double(total)))
        }
    }

    public struct RetrievalSignal: Codable, Sendable, Equatable {
        public var lexicalHits = 0
        public var semanticHits = 0
        public var total: Int { lexicalHits + semanticHits }
    }

    public var dimensions: [String: DimensionSignal] = [:]
    public var retrieval = RetrievalSignal()

    public init() {}

    public var totalSignals: Int {
        dimensions.values.reduce(0) { $0 + $1.total } + retrieval.total
    }

    public mutating func recordDimension(_ dimension: CloseReadingDimension, event: DimensionEvent) {
        var signal = dimensions[dimension.rawValue] ?? DimensionSignal()
        switch event {
        case .opened: signal.opened += 1
        case .edited: signal.edited += 1
        case .deleted: signal.deleted += 1
        }
        dimensions[dimension.rawValue] = signal
    }

    public mutating func recordRetrievalClick(matchedLexical: Bool, matchedSemantic: Bool) {
        guard matchedLexical != matchedSemantic else { return }
        if matchedLexical { retrieval.lexicalHits += 1 }
        if matchedSemantic { retrieval.semanticHits += 1 }
    }

    /// Bayesian-smoothed lexical RRF multiplier clamped to `[0.75, 1.35]`.
    /// Stays at `1.0` until at least 4 discriminative clicks have accumulated.
    public var lexicalWeightMultiplier: Double {
        guard retrieval.total >= 4 else { return 1.0 }
        let prior = 4.0
        let ratio = (Double(retrieval.lexicalHits) + prior) / (Double(retrieval.total) + prior * 2.0)
        return max(0.75, min(1.35, 0.5 + ratio))
    }

    /// Bayesian-smoothed semantic RRF multiplier clamped to `[0.75, 1.35]`.
    public var semanticWeightMultiplier: Double {
        guard retrieval.total >= 4 else { return 1.0 }
        let prior = 4.0
        let ratio = (Double(retrieval.semanticHits) + prior) / (Double(retrieval.total) + prior * 2.0)
        return max(0.75, min(1.35, 0.5 + ratio))
    }

    public func preferredDimensions(limit: Int = 2) -> [CloseReadingDimension] {
        CloseReadingDimension.allCases
            .compactMap { dim -> (CloseReadingDimension, Double)? in
                guard let signal = dimensions[dim.rawValue], signal.total >= 3, signal.affinity >= 0.35 else {
                    return nil
                }
                return (dim, signal.affinity)
            }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
            .map(\.0)
    }

    public func deprioritizedDimensions() -> [CloseReadingDimension] {
        CloseReadingDimension.allCases.filter { dim in
            guard let signal = dimensions[dim.rawValue], signal.total >= 3 else { return false }
            return Double(signal.deleted) / Double(signal.total) > 0.5
        }
    }

    /// Produces a compact implicit focus hint for CloseReading without mutating static system prompts.
    public func closeReadingFocusHint() -> String? {
        let preferred = preferredDimensions()
        let deprioritized = deprioritizedDimensions()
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
public actor ImplicitFeedbackStore {
    private let fileURL: URL

    public init(root: URL) {
        fileURL = root.appendingPathComponent("DerivedIndexes", isDirectory: true)
            .appendingPathComponent("implicit_feedback.json")
    }

    public func load() -> ImplicitFeedbackProfile {
        guard let data = try? Data(contentsOf: fileURL),
            let profile = try? JSONDecoder().decode(ImplicitFeedbackProfile.self, from: data)
        else { return ImplicitFeedbackProfile() }
        return profile
    }

    public func save(_ profile: ImplicitFeedbackProfile) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(profile) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    public func reset() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
