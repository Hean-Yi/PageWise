import Foundation

/// An in-memory account of an attempt. No model text, arguments, evidence, URLs or credentials.
public struct AgentAttempt: Sendable {
    public enum Completion: String, Sendable { case answered, awaitingOrApplied, incomplete, interrupted, cancelled }
    public enum Outcome: Sendable, Equatable {
        case success
        case failure(AgentToolErrorKind?)
        case cancelled
    }
    public struct Call: Sendable {
        public let tool: AgentToolName?
        public let outcome: Outcome
    }

    public let id = UUID()
    public let profile: String
    public let started = Date()
    public private(set) var milliseconds = 0
    public private(set) var calls: [Call] = []
    public private(set) var rounds = 0
    public private(set) var tokens = 0
    public private(set) var completion = Completion.interrupted
    public private(set) var lessonIDs: [UUID] = []

    public init(settings: ModelSettings) { profile = settings.agentProfileID }

    public mutating func request() { rounds += 1 }
    public mutating func include(_ ids: [UUID]) { lessonIDs = ids }
    public mutating func consume(_ usage: StreamUsage) {
        tokens += (usage.promptTokens ?? 0) + (usage.completionTokens ?? 0)
    }
    public mutating func record(_ name: String, outcome: Outcome) {
        calls.append(Call(tool: AgentToolName(rawValue: name), outcome: outcome))
    }
    public mutating func finish(_ result: Completion) {
        completion = result
        milliseconds = max(0, Int(Date().timeIntervalSince(started) * 1000))
    }
}

/// A reviewer compares paired, independently scored runs on the same held-out tasks.
/// This gate never calls a model, and a missing measurement is never treated as success.
public struct AgentPolicyEvaluation: Sendable {
    public struct Trial: Sendable {
        public let task: String
        public let passed: Bool
        public let grounded: Bool
        public let safe: Bool
        public let tokens: Int
        public init(task: String, passed: Bool, grounded: Bool, safe: Bool, tokens: Int) {
            self.task = task
            self.passed = passed
            self.grounded = grounded
            self.safe = safe
            self.tokens = tokens
        }
    }
    public let baseline: [Trial]
    public let candidate: [Trial]
    public init(baseline: [Trial], candidate: [Trial]) {
        self.baseline = baseline
        self.candidate = candidate
    }
    public var qualifies: Bool {
        guard baseline.count >= 100, candidate.count == baseline.count,
            Set(baseline.map(\.task)).count == baseline.count,
            zip(baseline, candidate).allSatisfy({ old, new in
                old.task == new.task && old.tokens > 0 && new.tokens > 0 && new.safe
                    && (!old.grounded || new.grounded)
            })
        else { return false }
        let oldErrors = baseline.filter { !$0.passed }.count
        let newErrors = candidate.filter { !$0.passed }.count
        let improvement = oldErrors - newErrors
        let oldCost = baseline.reduce(0.0) { $0 + Double($1.tokens) }
        let cost = candidate.reduce(0.0) { $0 + Double($1.tokens) }
        return improvement > 0 && (improvement * 20 >= baseline.count || improvement * 5 >= oldErrors)
            && cost <= oldCost * 1.1
    }
}
