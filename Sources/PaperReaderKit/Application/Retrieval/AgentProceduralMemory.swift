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
        case semanticGraphDismissed
    }

    public struct Lesson: Codable, Sendable, Equatable, Identifiable {
        public let id: UUID
        public let kind: SignalKind
        public let scopeKey: String
        public let target: String
        public var errorKind: AgentToolErrorKind?
        public var weight: Double
        public var lastUpdatedAt: Date
        public var distinctTurnIDs: [UUID]
        public var sourceEventIDs: [UUID]
        public var positiveCount: Double
        public var harmfulCount: Double

        public init(
            id: UUID = UUID(), kind: SignalKind, scopeKey: String, target: String,
            errorKind: AgentToolErrorKind? = nil, weight: Double,
            lastUpdatedAt: Date, distinctTurnIDs: [UUID] = [], sourceEventIDs: [UUID] = [],
            positiveCount: Double = 0, harmfulCount: Double = 1
        ) {
            self.id = id
            self.kind = kind
            self.scopeKey = scopeKey
            self.target = target
            self.errorKind = errorKind
            self.weight = weight
            self.lastUpdatedAt = lastUpdatedAt
            self.distinctTurnIDs = distinctTurnIDs
            self.sourceEventIDs = sourceEventIDs
            self.positiveCount = positiveCount
            self.harmfulCount = harmfulCount
        }

        private enum CodingKeys: String, CodingKey {
            case id, kind, scopeKey, target, errorKind, weight, lastUpdatedAt, distinctTurnIDs, sourceEventIDs,
                positiveCount, harmfulCount
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            kind = try container.decode(SignalKind.self, forKey: .kind)
            scopeKey = try container.decode(String.self, forKey: .scopeKey)
            target = try container.decode(String.self, forKey: .target)
            errorKind = try container.decodeIfPresent(AgentToolErrorKind.self, forKey: .errorKind)
            weight = try container.decode(Double.self, forKey: .weight)
            lastUpdatedAt = try container.decode(Date.self, forKey: .lastUpdatedAt)
            distinctTurnIDs = try container.decodeIfPresent([UUID].self, forKey: .distinctTurnIDs) ?? []
            sourceEventIDs = try container.decodeIfPresent([UUID].self, forKey: .sourceEventIDs) ?? []
            positiveCount = try container.decodeIfPresent(Double.self, forKey: .positiveCount) ?? 0
            harmfulCount = try container.decodeIfPresent(Double.self, forKey: .harmfulCount) ?? 1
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

    public static let allowedInternalTargets: Set<String> = ["note_review", "answer_focus", "semantic_graph"]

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
        case .semanticGraphDismissed:
            return target == "semantic_graph"
        }
    }

    /// Structured attribution: prefers typed `ReaderError.toolValidation` / `AgentToolValidationError`,
    /// falling back to conservative classification for untyped errors while excluding network/policy denials.
    public static func classifyToolError(_ error: any Error) -> AgentToolErrorKind? {
        if let typed = error as? AgentToolValidationError {
            return typed.kind.isAgentAttributable ? typed.kind : nil
        }
        if case ReaderError.toolValidation(let kind, _) = error {
            return kind.isAgentAttributable ? kind : nil
        }
        guard let readerError = error as? ReaderError, let message = readerError.errorDescription else {
            return nil
        }
        return classifyToolErrorMessage(message)
    }

    public static func classifyToolErrorMessage(_ message: String) -> AgentToolErrorKind? {
        let nonAgentFragments = ["网络", "超时", "限流", "取消", "需要读者", "已跳过", "权限", "未连接", "本轮不", "本轮未开放"]
        if nonAgentFragments.contains(where: { message.contains($0) }) { return nil }
        if message.contains("单独调用") || message.contains("拆分后重新调用") || message.contains("再单独请求确认卡") {
            return .singleCallViolation
        }
        if message.contains("未登记") || message.contains("已登记") || message.contains("不属于本次会话") {
            return .unregisteredID
        }
        if message.contains("请先读取") || message.contains("请先在本轮检索") || message.contains("请先在线检索") {
            return .preconditionMissing
        }
        if message.contains("参数") || message.contains("正整数") || message.contains("上限") {
            return .schemaInvalid
        }
        return nil
    }

    /// Distinguishes agent-attributable parameter/schema/batch errors from network, rate-limit,
    /// or reader-policy permission denials.
    public static func isAgentAttributableToolError(_ message: String) -> Bool {
        classifyToolErrorMessage(message) != nil
    }

    public var lessons: [Lesson] = []

    public init() {}

    /// Records an attributable execution signal. Returns the recorded `eventID` when accepted, or
    /// `nil` if rejected by the target allowlist. Repeated failures within the same `turnID` do not
    /// satisfy the cross-turn promotion gate (`minDistinctTurns`).
    @discardableResult
    public mutating func record(
        _ kind: SignalKind, scopeKey: String = "global", target: String,
        errorKind: AgentToolErrorKind? = nil,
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
            if let errorKind { lessons[index].errorKind = errorKind }
            if isNewTurn {
                lessons[index].harmfulCount += 1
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
                    errorKind: errorKind, weight: 1.0, lastUpdatedAt: now,
                    distinctTurnIDs: [turnID], sourceEventIDs: [eventID], harmfulCount: 1))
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
                switch lesson.errorKind {
                case .singleCallViolation:
                    return "\(lesson.target) 必须单独一轮调用，勿与其他工具混排"
                case .unregisteredID:
                    return "调用 \(lesson.target) 仅使用本会话检索返回的已登记 ID"
                case .preconditionMissing:
                    return "调用 \(lesson.target) 前先读取对应论文或笔记原文"
                case .schemaInvalid, .policyDenied, .transientNetwork, nil:
                    return "调用 \(lesson.target) 前核对必填参数、范围与已登记 ID"
                }
            case .assistantRetried:
                return "回答优先聚焦直接原文证据，先给结论再列可定位出处"
            case .semanticGraphDismissed:
                return nil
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

    /// Dedicated runtime guidance for background `NoteReview` batches when prior note revisions
    /// were rolled back by the reader in this scope or globally.
    public func noteReviewHint(shelfID: UUID? = nil, at now: Date = Date()) -> String? {
        let scope = shelfID.map { "shelf:" + $0.uuidString }
        let hasRollbackLesson = promotedLessons(scopeKey: scope, at: now).contains {
            $0.kind == .noteRevisionRolledBack && $0.target == "note_review"
        }
        guard hasRollbackLesson else { return nil }
        return "（隐式审阅提示：读者此前撤回过该主题的静默笔记修订，本批请格外保守，仅在存在明确新证据或直接冲突时做极小幅补充，不确定时返回空修订。）"
    }

    /// Dedicated runtime guidance for `extractSemanticGraphClaims` when prior semantic graph edges
    /// were dismissed by the reader in this scope or globally.
    public func semanticGraphHint(shelfID: UUID? = nil, at now: Date = Date()) -> String? {
        let scope = shelfID.map { "shelf:" + $0.uuidString }
        let hasDismissalLesson = promotedLessons(scopeKey: scope, at: now).contains {
            $0.kind == .semanticGraphDismissed && $0.target == "semantic_graph"
        }
        guard hasDismissalLesson else { return nil }
        return "（隐式抽取提示：读者此前驳回过该主题下过于宽泛或不准确的语义关联；本次请格外严格，仅在笔记中明确出现原句对比或冲突论断时才输出 claims，宁缺毋滥。）"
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
        errorKind: AgentToolErrorKind? = nil,
        turnID: UUID = UUID(), eventID: UUID = UUID(), at now: Date = Date()
    ) -> AgentProceduralProfile {
        var current = load()
        _ = current.record(
            kind, scopeKey: scopeKey, target: target, errorKind: errorKind,
            turnID: turnID, eventID: eventID, at: now)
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
