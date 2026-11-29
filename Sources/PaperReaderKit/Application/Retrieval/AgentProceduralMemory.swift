import Foundation

/// Lightweight local L1 → L2 → L3 procedural self-improvement memory stored as a disposable
/// derived file under `DerivedIndexes/procedural_memory.json`.
///
/// - **L1 (Events)**: Captures real local negative-feedback signals (e.g. rolling back an AI note
///   revision, repeated tool validation errors, retrying an assistant failure).
/// - **L2 (Lessons)**: Aggregates deduplicated lessons with 30-day exponential decay and a bounded
///   table cap (at most 12 active lessons).
/// - **L3 (Runtime Hints)**: Promotes lessons whose decayed weight reaches `>= 2.0` into a compact,
///   non-authoritative runtime guidance clause injected into ephemeral user-side context (never
///   mutating static system prompt invariants or breaking KV Prompt Cache prefixes).
public struct AgentProceduralProfile: Codable, Sendable, Equatable {
    public enum SignalKind: String, Codable, Sendable {
        case noteRevisionRolledBack
        case toolValidationError
        case assistantRetried
    }

    public struct Lesson: Codable, Sendable, Equatable {
        public let kind: SignalKind
        public let scopeKey: String
        public let target: String
        public var weight: Double
        public var lastUpdatedAt: Date

        public var key: String { "\(kind.rawValue)|\(scopeKey)|\(target)" }

        public func decayedWeight(at now: Date) -> Double {
            let elapsed = max(0, now.timeIntervalSince(lastUpdatedAt))
            guard elapsed > 0 else { return weight }
            return weight * pow(0.5, elapsed / AgentProceduralProfile.halfLifeSeconds)
        }
    }

    public static let halfLifeSeconds: TimeInterval = 30 * 24 * 3600
    public static let maxLessons = 12
    public static let promotionThreshold = 1.8

    public var lessons: [Lesson] = []

    public init() {}

    public mutating func record(
        _ kind: SignalKind, scopeKey: String = "global", target: String, at now: Date = Date()
    ) {
        let normalizedTarget = String(target.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !normalizedTarget.isEmpty else { return }
        let normalizedScope = scopeKey.isEmpty ? "global" : scopeKey
        let lookupKey = "\(kind.rawValue)|\(normalizedScope)|\(normalizedTarget)"
        if let index = lessons.firstIndex(where: { $0.key == lookupKey }) {
            let prior = lessons[index].decayedWeight(at: now)
            lessons[index].weight = min(20.0, prior + 1.0)
            lessons[index].lastUpdatedAt = now
        } else {
            lessons.append(
                Lesson(
                    kind: kind, scopeKey: normalizedScope, target: normalizedTarget,
                    weight: 1.0, lastUpdatedAt: now))
        }
        prune(at: now)
    }

    public mutating func prune(at now: Date = Date()) {
        lessons.removeAll { $0.decayedWeight(at: now) < 0.25 }
        if lessons.count > Self.maxLessons {
            lessons.sort { $0.decayedWeight(at: now) > $1.decayedWeight(at: now) }
            lessons = Array(lessons.prefix(Self.maxLessons))
        }
    }

    public func promotedLessons(scopeKey: String? = nil, at now: Date = Date()) -> [Lesson] {
        lessons
            .filter { lesson in
                let matchesScope =
                    lesson.scopeKey == "global" || (scopeKey != nil && lesson.scopeKey == scopeKey)
                return matchesScope && lesson.decayedWeight(at: now) >= Self.promotionThreshold
            }
            .sorted { $0.decayedWeight(at: now) > $1.decayedWeight(at: now) }
    }

    /// Compact non-authoritative runtime guidance (`<= 240` chars) for ephemeral personal context.
    public func runtimeHint(shelfID: UUID? = nil, at now: Date = Date()) -> String? {
        let scope = shelfID.map { "shelf:" + $0.uuidString }
        let active = promotedLessons(scopeKey: scope, at: now).prefix(3)
        guard !active.isEmpty else { return nil }
        let clauses: [String] = active.map { lesson in
            switch lesson.kind {
            case .noteRevisionRolledBack:
                return "对该主题笔记保持极度保守，仅在确有新证据时微调"
            case .toolValidationError:
                return "调用 \(lesson.target) 前严格核对必填参数与已登记 ID，需单独调用时勿混排"
            case .assistantRetried:
                return "回答聚焦 \(lesson.target) 的直接证据，先给结论再列可定位出处"
            }
        }
        var unique: [String] = []
        for clause in clauses where !unique.contains(clause) {
            unique.append(clause)
        }
        let body = "（隐式执行经验：" + unique.joined(separator: "；") + "）"
        return String(body.prefix(240))
    }
}

/// Disposable local store for `AgentProceduralProfile` under `DerivedIndexes/procedural_memory.json`.
public actor AgentProceduralMemoryStore {
    private let fileURL: URL

    public init(root: URL) {
        fileURL = root.appendingPathComponent("DerivedIndexes", isDirectory: true)
            .appendingPathComponent("procedural_memory.json")
    }

    public func load() -> AgentProceduralProfile {
        guard let data = try? Data(contentsOf: fileURL),
            let profile = try? JSONDecoder().decode(AgentProceduralProfile.self, from: data)
        else { return AgentProceduralProfile() }
        return profile
    }

    public func save(_ profile: AgentProceduralProfile) {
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
