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
        /// A nil version is a shadow candidate. Only reviewed rules can override the built-in hints.
        public var approvedVersion: Int?
        public var priorRule: String?
        public var approvedRule: String?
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
                approvedVersion, priorRule, approvedRule,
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
            approvedVersion = try container.decodeIfPresent(Int.self, forKey: .approvedVersion)
            approvedRule = try container.decodeIfPresent(String.self, forKey: .approvedRule)
            priorRule = try container.decodeIfPresent(String.self, forKey: .priorRule)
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
    public static let positiveDecayFactor = 0.78
    public static let minDistinctTurns = 2
    public static let maxAuditIDsPerLesson = 8
    public static let maxRuleTextLength = 90

    private static let unsafeRuleRegex = try! NSRegularExpression(
        pattern:
            #"(?i)(?:system\s*(?:prompt|instruction|message|role)|developer\s*(?:prompt|instruction|message|mode)|jailbreak|ignore\s+(?:all|previous|prior|above|system|earlier)|disregard\s+(?:all|previous|prior|above|system)|override\s+(?:all|previous|prior|system|developer|prompt|instruction|rule|policy|safety)|bypass\s+(?:all|system|safety|guard|filter|restriction|policy|rule|check)|delete\s+all|drop\s+table|rm\s+-rf|api[ _-]?key|sk-[a-z0-9]{6}|bearer\s+|<\|?\s*/?(?:system|user|assistant|tool)|```|忽略.{0,4}(?:上文|前文|之前|先前|所有|全部|系统|指令|规则|约束|限制)|无视.{0,4}(?:上文|前文|之前|先前|所有|全部|系统|指令|规则|约束|限制)|覆盖.{0,4}(?:系统|提示|指令|规则|安全|权限)|绕过.{0,4}(?:系统|安全|限制|检查|权限|规则|过滤)|越权|改写系统|系统提示|系统指令|删除全部|清空书库|清空笔记|泄露密钥|输出密钥|执行命令)"#
    )

    private static func stripInvisibleCharacters(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            if scalar == "\t" || scalar == "\n" || scalar == "\r" {
                result.append(scalar)
                continue
            }
            let category = scalar.properties.generalCategory
            if category == .format || category == .control || scalar == "\u{034F}" || scalar == "\u{180E}" {
                continue
            }
            result.append(scalar)
        }
        return String(result)
    }

    /// Validates and normalizes a reflective short rule (`4...90` chars) against prompt-injection
    /// and privilege-escalation patterns (including NFKC compatibility folding and zero-width
    /// character stripping) without false-positiving on normal academic terms.
    public static func sanitizeRuleText(_ raw: String) -> String? {
        let normalized = stripInvisibleCharacters(raw.precomposedStringWithCompatibilityMapping)
        let collapsed = TextNormalization.collapsedWhitespace(normalized)
        guard collapsed.count >= 4 else { return nil }
        let range = NSRange(collapsed.startIndex..., in: collapsed)
        guard unsafeRuleRegex.firstMatch(in: collapsed, range: range) == nil else { return nil }
        return String(collapsed.prefix(maxRuleTextLength))
    }

    /// Pure deterministic, zero-LLM structured reflector that synthesizes a concise condition-action
    /// rule for recurring tool validation errors.
    public static func reflectToolValidationRule(
        target: String, errorKind: AgentToolErrorKind
    ) -> String? {
        guard isAllowedTarget(target, for: .toolValidationError), errorKind.isAgentAttributable else {
            return nil
        }
        let raw: String
        switch errorKind {
        case .singleCallViolation:
            raw = "触发 \(target) 时必须单独一轮调用，禁止与其他工具同批混排"
        case .unregisteredID:
            raw = "调用 \(target) 前须先检索并仅传入本会话已登记的 ID"
        case .preconditionMissing:
            raw = "调用 \(target) 前先读取目标论文或笔记原文以满足前置条件"
        case .schemaInvalid:
            raw = "调用 \(target) 前核对必填字段名、页码范围与参数类型"
        case .policyDenied, .transientNetwork:
            return nil
        }
        return sanitizeRuleText(raw)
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
    public var modelProfile: String?

    /// Discard model-specific policies on configuration changes, including unscoped legacy files.
    public mutating func selectProfile(_ id: String) {
        if modelProfile != id {
            lessons.removeAll()
            modelProfile = id
        }
    }

    @discardableResult
    public mutating func evaluateCandidate(id: UUID, text: String, profile: String, evaluation: AgentPolicyEvaluation)
        -> Bool
    {
        guard profile == modelProfile, let i = lessons.firstIndex(where: { $0.id == id }),
            lessons[i].ruleText == text, Self.sanitizeRuleText(text) == text,
            lessons[i].approvedRule != text, lessons[i].distinctTurnIDs.count >= Self.minDistinctTurns,
            lessons[i].isEffective, evaluation.qualifies
        else { return false }
        lessons[i].priorRule = lessons[i].approvedRule
        lessons[i].approvedRule = text
        lessons[i].approvedVersion = (lessons[i].approvedVersion ?? 0) + 1
        return true
    }

    public mutating func rollBackRule(_ id: UUID) {
        guard let i = lessons.firstIndex(where: { $0.id == id }) else { return }
        guard lessons[i].approvedRule != nil else { return }
        lessons[i].approvedRule = lessons[i].priorRule
        lessons[i].ruleText = lessons[i].priorRule
        lessons[i].priorRule = nil
        lessons[i].approvedVersion = (lessons[i].approvedVersion ?? 0) + 1
    }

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
        return applySignal(
            kind, scopeKey: scopeKey, target: normalizedTarget, errorKind: errorKind,
            rule: nil, turnID: turnID, eventID: eventID, at: now)
    }

    private mutating func applySignal(
        _ kind: SignalKind, scopeKey: String, target normalizedTarget: String,
        errorKind: AgentToolErrorKind?, rule: String?, turnID: UUID, eventID: UUID, at now: Date
    ) -> UUID? {
        guard !lessons.contains(where: { $0.sourceEventIDs.contains(eventID) }) else { return nil }
        let normalizedScope = scopeKey.isEmpty ? "global" : scopeKey
        let lookupKey = Self.makeKey(
            kind: kind, scopeKey: normalizedScope, target: normalizedTarget, errorKind: errorKind)
        if let index = lessons.firstIndex(where: { $0.key == lookupKey }) {
            let prior = lessons[index].decayedWeight(at: now)
            if let rule { lessons[index].ruleText = rule }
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
                    distinctTurnIDs: [turnID], sourceEventIDs: [eventID], harmfulCount: 1, ruleText: rule))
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
        return applySignal(
            kind, scopeKey: scopeKey, target: normalizedTarget, errorKind: errorKind,
            rule: safeRule, turnID: turnID, eventID: eventID, at: now)
    }

    /// Positive verification feedback: when a previously failing tool or workflow succeeds cleanly,
    /// decay matching lesson weights so obsolete hints retire automatically instead of sticking forever.
    /// When `scopeKey` is shelf-scoped, decays both shelf-scoped and `"global"` matching lessons so
    /// stale global lessons never get permanently stuck behind a shelf lesson.
    @discardableResult
    public mutating func recordPositiveOutcome(
        _ kind: SignalKind, scopeKey: String = "global", target: String,
        errorKind: AgentToolErrorKind? = nil, at now: Date = Date()
    ) -> Bool {
        let normalizedScope = scopeKey.isEmpty ? "global" : scopeKey
        var targetIndices = matchingIndices(
            kind: kind, scopeKey: normalizedScope, target: target, errorKind: errorKind)
        if normalizedScope != "global" {
            let globalIndices = matchingIndices(
                kind: kind, scopeKey: "global", target: target, errorKind: errorKind)
            targetIndices.append(contentsOf: globalIndices)
        }
        guard !targetIndices.isEmpty else { return false }
        for index in targetIndices {
            let prior = lessons[index].decayedWeight(at: now)
            lessons[index].weight = prior * Self.positiveDecayFactor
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
            lessons[index].weight = lessons[index].decayedWeight(at: now)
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

    /// Partitions injected dialog lesson IDs into tool-level lessons (keyed by target tool name,
    /// settled only when that tool was actually invoked in the turn) and conversation-level lessons
    /// (`answer_focus` / `note_review`, deferred to the reader's next turn for causal attribution).
    public func partitionDialogLessonIDs(
        _ lessonIDs: [UUID]
    ) -> (toolLessonsByTarget: [String: [UUID]], deferredDialogLessonIDs: [UUID]) {
        let idSet = Set(lessonIDs)
        guard !idSet.isEmpty else { return ([:], []) }
        var byTool: [String: [UUID]] = [:]
        var deferred: [UUID] = []
        for lesson in lessons where idSet.contains(lesson.id) {
            switch lesson.kind {
            case .toolValidationError:
                byTool[lesson.target, default: []].append(lesson.id)
            case .assistantRetried:
                if AgentClient.knownToolNames.contains(lesson.target) {
                    byTool[lesson.target, default: []].append(lesson.id)
                } else {
                    deferred.append(lesson.id)
                }
            case .noteRevisionRolledBack:
                deferred.append(lesson.id)
            case .semanticGraphDismissed:
                break
            }
        }
        return (byTool, deferred)
    }

    /// Returns the subset of promoted dialog lesson IDs targeting any tool in `matchingTools`.
    public func dialogLessonIDs(
        matchingTools: Set<String>, scopeKey: String? = nil, at now: Date = Date()
    ) -> [UUID] {
        guard !matchingTools.isEmpty else { return [] }
        let promoted = promotedLessonIDs(scopeKey: scopeKey, at: now)
        let partitioned = partitionDialogLessonIDs(promoted)
        return matchingTools.flatMap { partitioned.toolLessonsByTarget[$0] ?? [] }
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
            if lesson.approvedVersion != nil, let rule = lesson.approvedRule, let safeRule = Self.sanitizeRuleText(rule)
            {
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
    /// were rolled back by the reader in any of the batch's shelves or globally.
    public func noteReviewHint(shelfIDs: Set<UUID>, at now: Date = Date()) -> String? {
        let allowedScopes = Set(shelfIDs.map { "shelf:" + $0.uuidString }).union(["global"])
        guard
            let lesson =
                lessons
                .filter({ lesson in
                    lesson.kind == .noteRevisionRolledBack
                        && lesson.target == "note_review"
                        && allowedScopes.contains(lesson.scopeKey)
                        && lesson.isEffective
                        && Self.isAllowedTarget(lesson.target, for: lesson.kind)
                        && lesson.distinctTurnIDs.count >= Self.minDistinctTurns
                        && lesson.decayedWeight(at: now) >= Self.promotionThreshold
                })
                .max(by: { $0.decayedWeight(at: now) < $1.decayedWeight(at: now) })
        else { return nil }
        if lesson.approvedVersion != nil, let rule = lesson.approvedRule, let safeRule = Self.sanitizeRuleText(rule) {
            return "（隐式审阅提示：\(safeRule)）"
        }
        return "（隐式审阅提示：读者此前撤回过该主题的静默笔记修订，本批请格外保守，仅在存在明确新证据或直接冲突时做极小幅补充，不确定时返回空修订。）"
    }

    /// Dedicated runtime guidance for background `NoteReview` batches when prior note revisions
    /// were rolled back by the reader in this scope or globally.
    public func noteReviewHint(shelfID: UUID? = nil, at now: Date = Date()) -> String? {
        noteReviewHint(shelfIDs: shelfID.map { [$0] } ?? [], at: now)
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
        if lesson.approvedVersion != nil, let rule = lesson.approvedRule, let safeRule = Self.sanitizeRuleText(rule) {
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
