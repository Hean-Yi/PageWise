import Foundation
import os

/// Structured error attribution for Agent tool invocations. Distinguishes agent-controllable
/// validation/ordering mistakes from transient network faults or reader policy denials.
public enum AgentToolErrorKind: String, Codable, Sendable, Equatable {
    case schemaInvalid
    case unregisteredID
    case singleCallViolation
    case preconditionMissing
    case policyDenied
    case transientNetwork

    public var isAgentAttributable: Bool {
        switch self {
        case .schemaInvalid, .unregisteredID, .singleCallViolation, .preconditionMissing:
            true
        case .policyDenied, .transientNetwork:
            false
        }
    }
}

/// Composable capability groups so different Agent modes (Library, Paper, future Survey/Review)
/// share one Harness and Tool Registry while declaring distinct tool budgets and prompts.
public enum AgentToolGroup: String, CaseIterable, Sendable, Hashable {
    case reading
    case librarySearch
    case onlineDiscovery
    case webExtension
    case presentation
    case memoryMaintenance
    case closeReading
    case libraryOrganization

    /// Tools that must execute alone in their own round so side effects, confirmations, or
    /// memory writes cannot interleave with unrelated calls.
    public static let singleCallOnlyTools: Set<String> = AgentToolName.singleCallNames

    public static func violatesSingleCallConstraint(_ calls: [AgentToolCall]) -> Bool {
        guard calls.count > 1 else { return false }
        return calls.contains { singleCallOnlyTools.contains($0.function.name) }
    }

    public static let confirmationTools: Set<String> = [
        "prepare_delete_paper", "prepare_delete_shelf", "prepare_local_import",
    ]

    public static func mixesConfirmation(_ calls: [AgentToolCall]) -> Bool {
        let names = Set(calls.map(\.function.name))
        return !names.isDisjoint(with: confirmationTools) && !names.isSubset(of: confirmationTools)
    }

    public var tools: Set<AgentToolName> {
        switch self {
        case .reading:
            [.readPaper]
        case .librarySearch:
            [.searchLibrary, .searchReadingNotes, .listLibrary, .researchOverview, .explorePaperGraph]
        case .onlineDiscovery:
            [.searchOnline, .recommendRelated, .prepareImport]
        case .webExtension:
            [.searchWeb]
        case .presentation:
            [.presentResults, .openPaper, .askUser]
        case .memoryMaintenance:
            [.rememberPreference, .proposeMemory, .reviseMemory, .forgetMemory, .proposeResearchQuestion]
        case .closeReading:
            [.closeReadPaper, .createReadingNote]
        case .libraryOrganization:
            [
                .createShelf, .renameShelf, .movePapers, .tagPapers, .prepareDeleteShelf,
                .prepareDeletePaper, .prepareLocalImport,
            ]
        }
    }

    public var toolNames: Set<String> {
        Set(tools.map(\.rawValue))
    }
}

/// Declarative mode profile for the unified Agent Harness.
/// Adding a new assistant mode only requires declaring a new profile rather than a new loop.
public struct AgentProfile: Sendable {
    public let id: String
    public let limits: AgentLimits
    public let baseToolGroups: Set<AgentToolGroup>

    public init(id: String, limits: AgentLimits, baseToolGroups: Set<AgentToolGroup>) {
        self.id = id
        self.limits = limits
        self.baseToolGroups = baseToolGroups
    }

    public func resolveTools(
        additions: Set<String> = [], exclusions: Set<String> = [], hardCap: Set<String>? = nil
    ) -> Set<String> {
        var resolved = baseToolGroups.reduce(into: Set<String>()) { $0.formUnion($1.toolNames) }
        resolved.formUnion(additions)
        resolved.subtract(exclusions)
        if let hardCap { resolved.formIntersection(hardCap) }
        return resolved
    }

    public static func library(limits: AgentLimits = .init()) -> AgentProfile {
        AgentProfile(
            id: "library",
            limits: limits,
            baseToolGroups: [.reading, .librarySearch, .onlineDiscovery, .presentation])
    }

    public static func paper(maxRounds: Int = 3, maxToolCalls: Int = 6, maxHistoryTurns: Int = 6) -> AgentProfile {
        var limits = AgentLimits()
        limits.maxRounds = maxRounds
        limits.maxToolCalls = maxToolCalls
        limits.maxHistoryTurns = maxHistoryTurns
        return AgentProfile(
            id: "paper",
            limits: limits,
            baseToolGroups: [.reading])
    }
}

/// Shared concurrent/sequential batch dispatcher used by all Agent profiles.
/// Runs contiguous read-only segments concurrently while treating write calls as causal barriers,
/// always preserving the original call order in the returned outcomes.
@MainActor
public enum AgentBatchDispatcher {
    public static func dispatch<Outcome: Sendable>(
        calls: [AgentToolCall],
        canRunConcurrently: Bool,
        run: @escaping @MainActor @Sendable (_ index: Int, _ call: AgentToolCall) async throws -> Outcome
    ) async throws -> [Outcome] {
        guard calls.count > 1 else {
            guard let first = calls.first else { return [] }
            try Task.checkCancellation()
            return [try await run(0, first)]
        }
        guard canRunConcurrently else {
            var sequential: [Outcome] = []
            sequential.reserveCapacity(calls.count)
            for (index, call) in calls.enumerated() {
                try Task.checkCancellation()
                sequential.append(try await run(index, call))
            }
            return sequential
        }
        var ordered = [Outcome?](repeating: nil, count: calls.count)
        var readSegment: [Int] = []

        func flushReadSegment() async throws {
            guard !readSegment.isEmpty else { return }
            let segment = readSegment
            readSegment.removeAll(keepingCapacity: true)
            if segment.count == 1, let index = segment.first {
                try Task.checkCancellation()
                ordered[index] = try await run(index, calls[index])
                return
            }
            let tasks = segment.map { index in
                let call = calls[index]
                return (
                    index,
                    Task { @MainActor in
                        try await run(index, call)
                    }
                )
            }
            try await withTaskCancellationHandler {
                do {
                    for (index, task) in tasks {
                        ordered[index] = try await task.value
                    }
                } catch {
                    for (_, task) in tasks { task.cancel() }
                    throw error
                }
            } onCancel: {
                for (_, task) in tasks { task.cancel() }
            }
        }

        for index in calls.indices {
            if AgentToolConcurrency.readOnlyTools.contains(calls[index].function.name) {
                readSegment.append(index)
            } else {
                try await flushReadSegment()
                try Task.checkCancellation()
                ordered[index] = try await run(index, calls[index])
            }
        }
        try await flushReadSegment()
        try Task.checkCancellation()
        return ordered.compactMap { $0 }
    }
}

/// Thread-safe byte-size cache for serialized tool definitions so multi-round loops do not
/// re-encode the JSON schema catalog on every request.
public enum AgentToolCatalogCache {
    private static let cache = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])

    public static func payloadBytes(for names: Set<String>?, compute: () -> Int) -> Int {
        let key = names.map { $0.sorted().joined(separator: ",") } ?? "*"
        if let hit = cache.withLock({ $0[key] }) { return hit }
        let bytes = compute()
        cache.withLock { store in
            if store.count > 64 { store.removeAll(keepingCapacity: true) }
            store[key] = bytes
        }
        return bytes
    }
}
