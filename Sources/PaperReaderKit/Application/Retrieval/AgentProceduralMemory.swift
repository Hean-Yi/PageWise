import Foundation

/// Lightweight local L1 → L2 → L3 procedural self-improvement memory stored as a disposable
/// derived file under `DerivedIndexes/procedural_memory.json`.
///
/// Design inspired by Reflexion, GEPA, and Letta procedural memory, adapted for local-first
/// privacy and KV Prompt Cache stability:
/// - **L1 (Attributed Events)**: Captures strictly attributable local execution signals
///   (`noteRevisionRolledBack`, `toolValidationError`, `assistantRetried`, `semanticGraphDismissed`)
///   with allowlisted targets, structured `errorKind` keys, and auditable event IDs; filters out
///   network/permission/transient faults.
/// - **L2 (Cross-Turn Lessons & Reflective Rules)**: Aggregates deduplicated lessons keyed by
///   `(kind, scopeKey, target, errorKind)` with 30-day exponential decay, cross-turn deduplication
///   (`distinctTurnIDs`), positive-outcome decay (`recordPositiveOutcome`), optional safety-vetted
///   reflective rules (`ruleText`), and a bounded cap (at most 12 active lessons).
/// - **L3 (Shadow / Utility-Gated Runtime Hints)**: Promotes a lesson ONLY when its decayed weight
///   reaches `>= 1.8`, it has recurred across at least `2` distinct turns, and it passes the
///   post-injection utility gate (`isEffective`). Injected strictly into ephemeral user-side
///   `personalContext` with double allowlist + injection-pattern verification. Rules that correlate
///   with repeated post-injection failures automatically retire themselves.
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
        /// Optional condition-action short rule distilled during idle reflection (`<= 90` chars,
        /// safety-filtered on both write and read).
        public var ruleText: String?
        public var injectedCount: Int
        public var postInjectionFailures: Int
        public var postInjectionSuccesses: Int

        public init(
            id: UUID = UUID(), kind: SignalKind, scopeKey: String, target: String,
            errorKind: AgentToolErrorKind? = nil, weight: Double,
            lastUpdatedAt: Date, distinctTurnIDs: [UUID] = [], sourceEventIDs: [UUID] = [],
            positiveCount: Double = 0, harmfulCount: Double = 1,
            ruleText: String? = nil, injectedCount: Int = 0,
            postInjectionFailures: Int = 0, postInjectionSuccesses: Int = 0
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
            self.ruleText = ruleText
            self.injectedCount = injectedCount
            self.postInjectionFailures = postInjectionFailures
            self.postInjectionSuccesses = postInjectionSuccesses
        }

        private enum CodingKeys: String, CodingKey {
            case id, kind, scopeKey, target, errorKind, weight, lastUpdatedAt, distinctTurnIDs, sourceEventIDs,
                positiveCount, harmfulCount, ruleText, injectedCount, postInjectionFailures, postInjectionSuccesses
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
            ruleText = try container.decodeIfPresent(String.self, forKey: .ruleText)
            injectedCount = try container.decodeIfPresent(Int.self, forKey: .injectedCount) ?? 0
            postInjectionFailures = try container.decodeIfPresent(Int.self, forKey: .postInjectionFailures) ?? 0
            postInjectionSuccesses = try container.decodeIfPresent(Int.self, forKey: .postInjectionSuccesses) ?? 0
        }

        public var key: String {
            "\(kind.rawValue)|\(scopeKey)|\(target)|\(errorKind?.rawValue ?? "")"
        }

        /// Utility gate: automatically retires a lesson if repeated post-injection failures
        /// outnumber successes (`postInjectionFailures >= 2 && postInjectionFailures > postInjectionSuccesses`).
        public var isEffective: Bool {
            !(postInjectionFailures >= 2 && postInjectionFailures > postInjectionSuccesses)
        }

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
    public static let maxRuleTextLength = 90

    private static let unsafeRuleRegex = try! NSRegularExpression(
        pattern:
            #"(?i)(?:system|developer|assistant|prompt|jailbreak|ignore\s+(?:all|previous|prior)|override|bypass|delete\s+all|drop\s+table|rm\s+-rf|api[ _-]?key|sk-[a-z0-9]{6}|bearer\s+|<\|?\s*/?(?:system|user|assistant|tool)|```|忽略|无视|覆盖|绕过|越权|改写系统|系统提示|系统指令|删除全部|清空书库|清空笔记|泄露密钥|输出密钥|执行命令)"#
    )

    /// Validates and normalizes a reflective short rule (`4...90` chars) against prompt-injection
    /// and privilege-escalation patterns. Returns `nil` when unsafe or malformed.
    public static func sanitizeRuleText(_ raw: String) -> String? {
        let collapsed = TextNormalization.collapsedWhitespace(raw)
        guard collapsed.count >= 4 else { return nil }
        let range = NSRange(collapsed.startIndex..., in: collapsed)
        guard unsafeRuleRegex.firstMatch(in: collapsed, range: range) == nil else { return nil }
        return String(collapsed.prefix(maxRuleTextLength))
    }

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

    /// Structured attribution: prefers typed `ReaderError.toolValidation`,
    /// falling back to conservative classification for untyped errors while excluding network/policy denials.
    public static func classifyToolError(_ error: any Error) -> AgentToolErrorKind? {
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

    private static func makeKey(
        kind: SignalKind, scopeKey: String, target: String, errorKind: AgentToolErrorKind?
    ) -> String {
        "\(kind.rawValue)|\(scopeKey)|\(target)|\(errorKind?.rawValue ?? "")"
    }

    private static func appendBounded(_ id: UUID, to list: inout [UUID]) {
        guard !list.contains(id) else { return }
        list.append(id)
        if list.count > maxAuditIDsPerLesson {
            list.removeFirst(list.count - maxAuditIDsPerLesson)
        }
    }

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
        let lookupKey = Self.makeKey(
            kind: kind, scopeKey: normalizedScope, target: normalizedTarget, errorKind: errorKind)
        if let index = lessons.firstIndex(where: { $0.key == lookupKey }) {
            let prior = lessons[index].decayedWeight(at: now)
            let isNewTurn = !lessons[index].distinctTurnIDs.contains(turnID)
            let delta = isNewTurn ? 1.0 : 0.25
            lessons[index].weight = min(20.0, prior + delta)
            lessons[index].lastUpdatedAt = now
            if isNewTurn {
                lessons[index].harmfulCount += 1
                Self.appendBounded(turnID, to: &lessons[index].distinctTurnIDs)
            }
            Self.appendBounded(eventID, to: &lessons[index].sourceEventIDs)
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

    /// Records or updates a structured condition-action short rule generated by an idle reflector.
    /// Enforces both static target allowlist and prompt-injection filtering before persisting.
    @discardableResult
    public mutating func recordReflectedLesson(
        kind: SignalKind, scopeKey: String = "global", target: String,
        errorKind: AgentToolErrorKind? = nil, ruleText: String,
        turnID: UUID = UUID(), eventID: UUID = UUID(), at now: Date = Date()
    ) -> UUID? {
        let normalizedTarget = String(target.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !normalizedTarget.isEmpty, Self.isAllowedTarget(normalizedTarget, for: kind),
            let safeRule = Self.sanitizeRuleText(ruleText)
        else { return nil }
        let normalizedScope = scopeKey.isEmpty ? "global" : scopeKey
        let lookupKey = Self.makeKey(
            kind: kind, scopeKey: normalizedScope, target: normalizedTarget, errorKind: errorKind)
        if let index = lessons.firstIndex(where: { $0.key == lookupKey }) {
            let prior = lessons[index].decayedWeight(at: now)
            let isNewTurn = !lessons[index].distinctTurnIDs.contains(turnID)
            lessons[index].ruleText = safeRule
            lessons[index].weight = min(20.0, prior + (isNewTurn ? 1.0 : 0.25))
            lessons[index].lastUpdatedAt = now
            if isNewTurn {
                lessons[index].harmfulCount += 1
                Self.appendBounded(turnID, to: &lessons[index].distinctTurnIDs)
            }
            Self.appendBounded(eventID, to: &lessons[index].sourceEventIDs)
        } else {
            lessons.append(
                Lesson(
                    kind: kind, scopeKey: normalizedScope, target: normalizedTarget,
                    errorKind: errorKind, weight: 1.0, lastUpdatedAt: now,
                    distinctTurnIDs: [turnID], sourceEventIDs: [eventID], harmfulCount: 1,
                    ruleText: safeRule))
        }
        prune(at: now)
        return eventID
    }

    /// Positive verification feedback: when a previously failing tool or workflow succeeds cleanly,
    /// decay matching lesson weights so obsolete hints retire automatically instead of sticking forever.
    /// When `errorKind` is `nil`, decays all lessons matching `(kind, scope, target)` (falling back to
    /// `global` when no shelf-scoped lesson exists).
    @discardableResult
    public mutating func recordPositiveOutcome(
        _ kind: SignalKind, scopeKey: String = "global", target: String,
        errorKind: AgentToolErrorKind? = nil, at now: Date = Date()
    ) -> Bool {
        let normalizedScope = scopeKey.isEmpty ? "global" : scopeKey
        let scopedIndices = matchingIndices(
            kind: kind, scopeKey: normalizedScope, target: target, errorKind: errorKind)
        let targetIndices: [Int]
        if !scopedIndices.isEmpty {
            targetIndices = scopedIndices
        } else if normalizedScope != "global" {
            targetIndices = matchingIndices(
                kind: kind, scopeKey: "global", target: target, errorKind: errorKind)
        } else {
            targetIndices = []
        }
        guard !targetIndices.isEmpty else { return false }
        for index in targetIndices {
            let prior = lessons[index].decayedWeight(at: now)
            lessons[index].weight = prior * 0.65
            lessons[index].positiveCount += 1
            lessons[index].lastUpdatedAt = now
        }
        prune(at: now)
        return true
    }

    /// Utility validation loop: records whether a turn that injected `lessonIDs` succeeded cleanly.
    /// Lessons that repeatedly fail post-injection (`postInjectionFailures >= 2` and exceeding
    /// `postInjectionSuccesses`) are automatically demoted and pruned.
    @discardableResult
    public mutating func recordInjectionOutcome(
        lessonIDs: [UUID], succeeded: Bool, at now: Date = Date()
    ) -> Bool {
        let idSet = Set(lessonIDs)
        guard !idSet.isEmpty else { return false }
        var updated = false
        for index in lessons.indices where idSet.contains(lessons[index].id) {
            updated = true
            lessons[index].injectedCount += 1
            lessons[index].lastUpdatedAt = now
            if succeeded {
                lessons[index].postInjectionSuccesses += 1
                lessons[index].positiveCount += 1
            } else {
                lessons[index].postInjectionFailures += 1
                lessons[index].harmfulCount += 1
                if !lessons[index].isEffective {
                    lessons[index].weight = min(lessons[index].decayedWeight(at: now) * 0.1, 0.1)
                }
            }
        }
        if updated {
            prune(at: now)
        }
        return updated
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

    public func hasActiveLesson(
        _ kind: SignalKind, scopeKey: String = "global", target: String,
        errorKind: AgentToolErrorKind? = nil, includeGlobalFallback: Bool = true
    ) -> Bool {
        let normalizedScope = scopeKey.isEmpty ? "global" : scopeKey
        if !matchingIndices(kind: kind, scopeKey: normalizedScope, target: target, errorKind: errorKind).isEmpty {
            return true
        }
        if includeGlobalFallback, normalizedScope != "global" {
            return !matchingIndices(kind: kind, scopeKey: "global", target: target, errorKind: errorKind).isEmpty
        }
        return false
    }

    private func matchingIndices(
        kind: SignalKind, scopeKey: String, target: String, errorKind: AgentToolErrorKind?
    ) -> [Int] {
        lessons.indices.filter { index in
            let lesson = lessons[index]
            guard lesson.kind == kind, lesson.scopeKey == scopeKey, lesson.target == target else { return false }
            if let errorKind { return lesson.errorKind == errorKind }
            return true
        }
    }

    public mutating func prune(at now: Date = Date()) {
        lessons.removeAll {
            $0.decayedWeight(at: now) < 0.25
                || !$0.isEffective
                || !Self.isAllowedTarget($0.target, for: $0.kind)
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
                    && lesson.isEffective
                    && Self.isAllowedTarget(lesson.target, for: lesson.kind)
                    && meetsTurnGate
                    && lesson.decayedWeight(at: now) >= Self.promotionThreshold
            }
            .sorted { $0.decayedWeight(at: now) > $1.decayedWeight(at: now) }
    }

    /// Returns the exact lesson IDs promoted for dialog runtime injection (`<= 3`, excluding
    /// non-dialog signals such as `.semanticGraphDismissed`), so callers can report post-injection
    /// outcomes via `recordInjectionOutcome(lessonIDs:succeeded:at:)`.
    public func promotedLessonIDs(scopeKey: String? = nil, at now: Date = Date()) -> [UUID] {
        Array(
            promotedLessons(scopeKey: scopeKey, at: now)
                .filter { $0.kind != .semanticGraphDismissed }
                .prefix(3)
                .map(\.id))
    }

    /// Compact non-authoritative runtime guidance (`<= 240` chars) for ephemeral personal context.
    /// Filters to dialog-relevant lessons before taking top 3 and re-verifies every lesson target
    /// and reflective `ruleText` against static allowlists before emitting text.
    public func runtimeHint(shelfID: UUID? = nil, at now: Date = Date()) -> String? {
        let scope = shelfID.map { "shelf:" + $0.uuidString }
        let active = promotedLessons(scopeKey: scope, at: now)
            .filter { $0.kind != .semanticGraphDismissed }
            .prefix(3)
        guard !active.isEmpty else { return nil }
        let clauses: [String] = active.compactMap { lesson in
            guard Self.isAllowedTarget(lesson.target, for: lesson.kind) else { return nil }
            if let rule = lesson.ruleText, let safeRule = Self.sanitizeRuleText(rule) {
                return safeRule
            }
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
        guard
            let lesson = promotedLessons(scopeKey: scope, at: now).first(where: {
                $0.kind == .noteRevisionRolledBack && $0.target == "note_review"
            })
        else { return nil }
        if let rule = lesson.ruleText, let safeRule = Self.sanitizeRuleText(rule) {
            return "（隐式审阅提示：\(safeRule)）"
        }
        return "（隐式审阅提示：读者此前撤回过该主题的静默笔记修订，本批请格外保守，仅在存在明确新证据或直接冲突时做极小幅补充，不确定时返回空修订。）"
    }

    /// Dedicated runtime guidance for `extractSemanticGraphClaims` when prior semantic graph edges
    /// were dismissed by the reader in this scope or globally.
    public func semanticGraphHint(shelfID: UUID? = nil, at now: Date = Date()) -> String? {
        let scope = shelfID.map { "shelf:" + $0.uuidString }
        guard
            let lesson = promotedLessons(scopeKey: scope, at: now).first(where: {
                $0.kind == .semanticGraphDismissed && $0.target == "semantic_graph"
            })
        else { return nil }
        if let rule = lesson.ruleText, let safeRule = Self.sanitizeRuleText(rule) {
            return "（隐式抽取提示：\(safeRule)）"
        }
        return "（隐式抽取提示：读者此前驳回过该主题下过于宽泛或不准确的语义关联；本次请格外严格，仅在笔记中明确出现原句对比或冲突论断时才输出 claims，宁缺毋滥。）"
    }
}

/// Disposable local store for `AgentProceduralProfile` under `DerivedIndexes/procedural_memory.json`.
/// Serializes all read-modify-write operations inside the actor to prevent concurrent snapshot overwrites.
public actor AgentProceduralMemoryStore {
    private var storage: DerivedJSONProfileStorage<AgentProceduralProfile>

    public init(root: URL) {
        storage = DerivedJSONProfileStorage(
            root: root,
            fileName: "procedural_memory.json",
            makeEmpty: { AgentProceduralProfile() },
            onLoad: { $0.prune() })
    }

    public func load() -> AgentProceduralProfile { storage.load() }
    public func save(_ profile: AgentProceduralProfile) { storage.save(profile) }
    public func reset() { storage.reset() }

    @discardableResult
    public func record(
        _ kind: AgentProceduralProfile.SignalKind, scopeKey: String = "global", target: String,
        errorKind: AgentToolErrorKind? = nil,
        turnID: UUID = UUID(), eventID: UUID = UUID(), at now: Date = Date()
    ) -> AgentProceduralProfile {
        storage.mutate { current in
            current.record(
                kind, scopeKey: scopeKey, target: target, errorKind: errorKind,
                turnID: turnID, eventID: eventID, at: now) != nil
        }
    }

    @discardableResult
    public func recordReflectedLesson(
        kind: AgentProceduralProfile.SignalKind, scopeKey: String = "global", target: String,
        errorKind: AgentToolErrorKind? = nil, ruleText: String,
        turnID: UUID = UUID(), eventID: UUID = UUID(), at now: Date = Date()
    ) -> AgentProceduralProfile {
        storage.mutate { current in
            current.recordReflectedLesson(
                kind: kind, scopeKey: scopeKey, target: target, errorKind: errorKind,
                ruleText: ruleText, turnID: turnID, eventID: eventID, at: now) != nil
        }
    }

    @discardableResult
    public func recordPositiveOutcome(
        _ kind: AgentProceduralProfile.SignalKind, scopeKey: String = "global", target: String,
        errorKind: AgentToolErrorKind? = nil, at now: Date = Date()
    ) -> AgentProceduralProfile {
        storage.mutate { current in
            current.recordPositiveOutcome(
                kind, scopeKey: scopeKey, target: target, errorKind: errorKind, at: now)
        }
    }

    @discardableResult
    public func recordInjectionOutcome(
        lessonIDs: [UUID], succeeded: Bool, at now: Date = Date()
    ) -> AgentProceduralProfile {
        storage.mutate { current in
            current.recordInjectionOutcome(lessonIDs: lessonIDs, succeeded: succeeded, at: now)
        }
    }

    @discardableResult
    public func revokeEvent(id eventID: UUID, at now: Date = Date()) -> AgentProceduralProfile {
        storage.mutate { current in
            current.revokeEvent(id: eventID, at: now)
        }
    }

    public func hasActiveLesson(
        _ kind: AgentProceduralProfile.SignalKind, scopeKey: String = "global", target: String,
        includeGlobalFallback: Bool = true
    ) -> Bool {
        storage.load().hasActiveLesson(
            kind, scopeKey: scopeKey, target: target, includeGlobalFallback: includeGlobalFallback)
    }
}
