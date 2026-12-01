import Foundation

/// Lightweight local L1 → L2 → L3 procedural self-improvement memory stored as a disposable
/// derived file under `DerivedIndexes/procedural_memory.json`.
///
/// Design inspired by Reflexion, LangMem, and Mem0 procedural memory, adapted for local-first
/// privacy and KV Prompt Cache stability:
/// - **L1 (Attributed Events)**: Captures strictly attributable local execution signals
///   (`noteRevisionRolledBack`, `toolValidationError`, `assistantRetried`) with allowlisted targets
///   and auditable event IDs; filters out network/permission/transient faults.
/// - **L2 (Cross-Turn Lessons)**: Aggregates deduplicated lessons with 30-day exponential decay,
///   cross-turn deduplication (`distinctTurnIDs`), positive-outcome decay (`recordPositiveOutcome`),
///   and a bounded cap (at most 12 active lessons).
/// - **L3 (Shadow / Non-Authoritative Runtime Hints)**: Promotes a lesson ONLY when its decayed
///   weight reaches `>= 1.8` AND it has recurred across at least `2` distinct turns (preventing
///   single-turn batch errors from amplifying into long-term behavior). Injected strictly into
///   ephemeral user-side `personalContext` with double allowlist verification.
public struct AgentProceduralProfile: Codable, Sendable, Equatable {
    public enum SignalKind: String, Codable, Sendable {
        case noteRevisionRolledBack
        case toolValidationError
        case assistantRetried
    }

    public struct Lesson: Codable, Sendable, Equatable, Identifiable {
        public let id: UUID
        public let kind: SignalKind
        public let scopeKey: String
        public let target: String
        public var weight: Double
        public var lastUpdatedAt: Date
        public var distinctTurnIDs: [UUID]
        public var sourceEventIDs: [UUID]
        public var positiveCount: Double

        public init(
            id: UUID = UUID(), kind: SignalKind, scopeKey: String, target: String, weight: Double,
            lastUpdatedAt: Date, distinctTurnIDs: [UUID] = [], sourceEventIDs: [UUID] = [],
            positiveCount: Double = 0
        ) {
            self.id = id
            self.kind = kind
            self.scopeKey = scopeKey
            self.target = target
            self.weight = weight
            self.lastUpdatedAt = lastUpdatedAt
            self.distinctTurnIDs = distinctTurnIDs
            self.sourceEventIDs = sourceEventIDs
            self.positiveCount = positiveCount
        }

        private enum CodingKeys: String, CodingKey {
            case id, kind, scopeKey, target, weight, lastUpdatedAt, distinctTurnIDs, sourceEventIDs, positiveCount
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            kind = try container.decode(SignalKind.self, forKey: .kind)
            scopeKey = try container.decode(String.self, forKey: .scopeKey)
            target = try container.decode(String.self, forKey: .target)
            weight = try container.decode(Double.self, forKey: .weight)
            lastUpdatedAt = try container.decode(Date.self, forKey: .lastUpdatedAt)
            distinctTurnIDs = try container.decodeIfPresent([UUID].self, forKey: .distinctTurnIDs) ?? []
            sourceEventIDs = try container.decodeIfPresent([UUID].self, forKey: .sourceEventIDs) ?? []
            positiveCount = try container.decodeIfPresent(Double.self, forKey: .positiveCount) ?? 0
        }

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
    public static let minDistinctTurns = 2
    public static let maxAuditIDsPerLesson = 8

    public static let allowedInternalTargets: Set<String> = ["note_review", "answer_focus"]

    /// Validates that a target belongs to the static allowlist (known `AgentClient` tools or fixed
    /// internal identifiers), blocking prompt injection or unknown tool strings from L1/L3.
    public static func isAllowedTarget(_ target: String, for kind: SignalKind) -> Bool {
        switch kind {
        case .toolValidationError:
            return AgentClient.knownToolNames.contains(target)
        case .noteRevisionRolledBack:
            return target == "note_review"
        case .assistantRetried:
            return target == "answer_focus" || AgentClient.knownToolNames.contains(target)
        }
    }

    /// Distinguishes agent-attributable parameter/schema/batch errors from network, rate-limit,
    /// or reader-policy permission denials.
    public static func isAgentAttributableToolError(_ message: String) -> Bool {
        let nonAgentFragments = ["网络", "超时", "限流", "取消", "需要读者", "已跳过", "权限", "未连接"]
        if nonAgentFragments.contains(where: { message.contains($0) }) { return false }
        return message.contains("参数") || message.contains("单独调用") || message.contains("未登记")
    }

    public var lessons: [Lesson] = []

    public init() {}

    /// Records an attributable execution signal. Returns the recorded `eventID` when accepted, or
    /// `nil` if rejected by the target allowlist. Repeated failures within the same `turnID` do not
    /// satisfy the cross-turn promotion gate (`minDistinctTurns`).
    @discardableResult
    public mutating func record(
        _ kind: SignalKind, scopeKey: String = "global", target: String,
        turnID: UUID = UUID(), eventID: UUID = UUID(), at now: Date = Date()
    ) -> UUID? {
        let normalizedTarget = String(target.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !normalizedTarget.isEmpty, Self.isAllowedTarget(normalizedTarget, for: kind) else { return nil }
        let normalizedScope = scopeKey.isEmpty ? "global" : scopeKey
        let lookupKey = "\(kind.rawValue)|\(normalizedScope)|\(normalizedTarget)"
        if let index = lessons.firstIndex(where: { $0.key == lookupKey }) {
            let prior = lessons[index].decayedWeight(at: now)
            let isNewTurn = !lessons[index].distinctTurnIDs.contains(turnID)
            let delta = isNewTurn ? 1.0 : 0.25
            lessons[index].weight = min(20.0, prior + delta)
            lessons[index].lastUpdatedAt = now
            if isNewTurn {
                lessons[index].distinctTurnIDs.append(turnID)
                if lessons[index].distinctTurnIDs.count > Self.maxAuditIDsPerLesson {
                    lessons[index].distinctTurnIDs.removeFirst(
                        lessons[index].distinctTurnIDs.count - Self.maxAuditIDsPerLesson)
                }
            }
            if !lessons[index].sourceEventIDs.contains(eventID) {
                lessons[index].sourceEventIDs.append(eventID)
                if lessons[index].sourceEventIDs.count > Self.maxAuditIDsPerLesson {
                    lessons[index].sourceEventIDs.removeFirst(
                        lessons[index].sourceEventIDs.count - Self.maxAuditIDsPerLesson)
                }
            }
        } else {
            lessons.append(
                Lesson(
                    kind: kind, scopeKey: normalizedScope, target: normalizedTarget,
                    weight: 1.0, lastUpdatedAt: now,
                    distinctTurnIDs: [turnID], sourceEventIDs: [eventID]))
        }
        prune(at: now)
        return eventID
    }

    /// Positive verification feedback: when a previously failing tool or workflow succeeds cleanly,
    /// decay the lesson weight so obsolete hints retire automatically instead of sticking forever.
    public mutating func recordPositiveOutcome(
        _ kind: SignalKind, scopeKey: String = "global", target: String, at now: Date = Date()
    ) {
        let normalizedScope = scopeKey.isEmpty ? "global" : scopeKey
        let lookupKey = "\(kind.rawValue)|\(normalizedScope)|\(target)"
        guard let index = lessons.firstIndex(where: { $0.key == lookupKey }) else { return }
        let prior = lessons[index].decayedWeight(at: now)
        lessons[index].weight = prior * 0.65
        lessons[index].positiveCount += 1
        lessons[index].lastUpdatedAt = now
        prune(at: now)
    }

    /// Revokes a specific lesson by ID for audit/reset control.
    @discardableResult
    public mutating func revokeLesson(id: UUID) -> Bool {
        let before = lessons.count
        lessons.removeAll { $0.id == id }
        return lessons.count != before
    }

    /// Revokes a single source event by ID, decrementing the lesson's weight and pruning if empty.
    @discardableResult
    public mutating func revokeEvent(id eventID: UUID, at now: Date = Date()) -> Bool {
        guard let index = lessons.firstIndex(where: { $0.sourceEventIDs.contains(eventID) }) else { return false }
        lessons[index].sourceEventIDs.removeAll { $0 == eventID }
        lessons[index].weight = max(0, lessons[index].decayedWeight(at: now) - 1.0)
        lessons[index].lastUpdatedAt = now
        if lessons[index].sourceEventIDs.isEmpty || lessons[index].weight < 0.25 {
            lessons.remove(at: index)
        }
        return true
    }

    public func hasActiveLesson(_ kind: SignalKind, scopeKey: String = "global", target: String) -> Bool {
        let normalizedScope = scopeKey.isEmpty ? "global" : scopeKey
        let lookupKey = "\(kind.rawValue)|\(normalizedScope)|\(target)"
        return lessons.contains { $0.key == lookupKey }
    }

    public mutating func prune(at now: Date = Date()) {
        lessons.removeAll {
            $0.decayedWeight(at: now) < 0.25 || !Self.isAllowedTarget($0.target, for: $0.kind)
        }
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
                let meetsTurnGate = lesson.distinctTurnIDs.count >= Self.minDistinctTurns
                return matchesScope
                    && Self.isAllowedTarget(lesson.target, for: lesson.kind)
                    && meetsTurnGate
                    && lesson.decayedWeight(at: now) >= Self.promotionThreshold
            }
            .sorted { $0.decayedWeight(at: now) > $1.decayedWeight(at: now) }
    }

    /// Compact non-authoritative runtime guidance (`<= 240` chars) for ephemeral personal context.
    /// Re-verifies every lesson target against the static allowlist before emitting text.
    public func runtimeHint(shelfID: UUID? = nil, at now: Date = Date()) -> String? {
        let scope = shelfID.map { "shelf:" + $0.uuidString }
        let active = promotedLessons(scopeKey: scope, at: now).prefix(3)
        guard !active.isEmpty else { return nil }
        let clauses: [String] = active.compactMap { lesson in
            guard Self.isAllowedTarget(lesson.target, for: lesson.kind) else { return nil }
            switch lesson.kind {
            case .noteRevisionRolledBack:
                return "对该主题笔记保持保守，仅在确有新证据时微调"
            case .toolValidationError:
                return "调用 \(lesson.target) 前核对必填参数与已登记 ID，需单独调用时勿混排"
            case .assistantRetried:
                return "回答优先聚焦直接原文证据，先给结论再列可定位出处"
            }
        }
        var unique: [String] = []
        for clause in clauses where !unique.contains(clause) {
            unique.append(clause)
        }
        guard !unique.isEmpty else { return nil }
        let body = "（隐式执行经验：" + unique.joined(separator: "；") + "）"
        return String(body.prefix(240))
    }
}

/// Disposable local store for `AgentProceduralProfile` under `DerivedIndexes/procedural_memory.json`.
/// Serializes all read-modify-write operations inside the actor to prevent concurrent snapshot overwrites.
public actor AgentProceduralMemoryStore {
    private let fileURL: URL
    private var cached: AgentProceduralProfile?

    public init(root: URL) {
        fileURL = root.appendingPathComponent("DerivedIndexes", isDirectory: true)
            .appendingPathComponent("procedural_memory.json")
    }

    public func load() -> AgentProceduralProfile {
        if let cached { return cached }
        guard let data = try? Data(contentsOf: fileURL),
            var profile = try? JSONDecoder().decode(AgentProceduralProfile.self, from: data)
        else {
            let empty = AgentProceduralProfile()
            cached = empty
            return empty
        }
        profile.prune()
        cached = profile
        return profile
    }

    public func save(_ profile: AgentProceduralProfile) {
        cached = profile
        persist(profile)
    }

    @discardableResult
    public func record(
        _ kind: AgentProceduralProfile.SignalKind, scopeKey: String = "global", target: String,
        turnID: UUID = UUID(), eventID: UUID = UUID(), at now: Date = Date()
    ) -> AgentProceduralProfile {
        var current = load()
        _ = current.record(kind, scopeKey: scopeKey, target: target, turnID: turnID, eventID: eventID, at: now)
        cached = current
        persist(current)
        return current
    }

    @discardableResult
    public func recordPositiveOutcome(
        _ kind: AgentProceduralProfile.SignalKind, scopeKey: String = "global", target: String,
        at now: Date = Date()
    ) -> AgentProceduralProfile {
        var current = load()
        current.recordPositiveOutcome(kind, scopeKey: scopeKey, target: target, at: now)
        cached = current
        persist(current)
        return current
    }

    @discardableResult
    public func revokeLesson(id: UUID) -> AgentProceduralProfile {
        var current = load()
        if current.revokeLesson(id: id) {
            cached = current
            persist(current)
        }
        return current
    }

    public func reset() {
        cached = AgentProceduralProfile()
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func persist(_ profile: AgentProceduralProfile) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(profile) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
