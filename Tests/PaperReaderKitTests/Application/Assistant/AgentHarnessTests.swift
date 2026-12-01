import Foundation
import Testing

@testable import PaperReaderKit

@MainActor
@Test func mixedBatchRunsContiguousReadsConcurrentlyWithWriteBarriersInOriginalOrder() async throws {
    let calls = [
        AgentToolCall(id: "c0", name: "search_library", arguments: "{}"),
        AgentToolCall(id: "c1", name: "read_paper", arguments: "{}"),
        AgentToolCall(id: "c2", name: "move_papers", arguments: "{}"),
        AgentToolCall(id: "c3", name: "search_reading_notes", arguments: "{}"),
        AgentToolCall(id: "c4", name: "list_library", arguments: "{}"),
        AgentToolCall(id: "c5", name: "tag_papers", arguments: "{}"),
    ]
    var executionLog: [String] = []
    let outcomes = try await AgentBatchDispatcher.dispatch(calls: calls, canRunConcurrently: true) { index, call in
        executionLog.append("start:\(call.id)")
        if call.id == "c0" || call.id == "c3" {
            try await Task.sleep(for: .milliseconds(25))
        }
        executionLog.append("end:\(call.id)")
        return "\(index):\(call.id)"
    }

    // Returned outcomes MUST match the exact original `calls` index order.
    #expect(outcomes == ["0:c0", "1:c1", "2:c2", "3:c3", "4:c4", "5:c5"])
    let startC1 = try #require(executionLog.firstIndex(of: "start:c1"))
    let endC0 = try #require(executionLog.firstIndex(of: "end:c0"))
    let startC2 = try #require(executionLog.firstIndex(of: "start:c2"))
    let endC2 = try #require(executionLog.firstIndex(of: "end:c2"))
    let startC3 = try #require(executionLog.firstIndex(of: "start:c3"))
    let startC4 = try #require(executionLog.firstIndex(of: "start:c4"))
    let endC3 = try #require(executionLog.firstIndex(of: "end:c3"))
    let startC5 = try #require(executionLog.firstIndex(of: "start:c5"))
    // First read segment [c0, c1] runs concurrently before write barrier c2.
    #expect(startC1 < endC0)
    #expect(endC0 < startC2)
    // Second read segment [c3, c4] runs only AFTER write barrier c2 finishes, and concurrently with each other.
    #expect(endC2 < startC3)
    #expect(endC2 < startC4)
    #expect(startC4 < endC3)
    #expect(endC3 < startC5)
}

@MainActor
@Test func loopRunnerDoesNotTriggerStallCircuitBreakerWhenCitationIDsAdvance() async throws {
    final class MultiRoundCitationClient: AgentCompleting, @unchecked Sendable {
        var round = 0
        var sawStallWarning = false
        func respond(settings: ModelSettings, key: String, messages: [AgentMessage], limits: AgentLimits)
            async throws -> AgentMessage
        {
            try await respondStreaming(
                settings: settings, key: key, messages: messages, limits: limits,
                onPartial: { _ in }, onReasoning: nil)
        }
        func respondStreaming(
            settings: ModelSettings, key: String, messages: [AgentMessage], limits: AgentLimits,
            onPartial: @escaping @Sendable (String) async throws -> Void
        ) async throws -> AgentMessage {
            try await respondStreaming(
                settings: settings, key: key, messages: messages, limits: limits,
                onPartial: onPartial, onReasoning: nil)
        }
        func respondStreaming(
            settings: ModelSettings, key: String, messages: [AgentMessage], limits: AgentLimits,
            onPartial: @escaping @Sendable (String) async throws -> Void,
            onReasoning: (@Sendable (String) async throws -> Void)?
        ) async throws -> AgentMessage {
            if messages.contains(where: { ($0.content ?? "").contains("stall_warning") }) {
                sawStallWarning = true
            }
            round += 1
            if round <= 3 {
                return AgentMessage(
                    role: "assistant",
                    toolCalls: [
                        AgentToolCall(
                            id: "call_\(round)", name: "search_library", arguments: #"{"query":"q\#(round)"}"#)
                    ])
            }
            return AgentMessage(role: "assistant", content: "all clear")
        }
    }

    let client = MultiRoundCitationClient()
    var finalText = ""
    var citationCounter = 0
    try await AgentLoopRunner.run(
        client: client, settings: ModelSettings(), key: "test", limits: AgentLimits(),
        instructions: "test", userQuestion: "hi", personalContext: "", priorHistory: [],
        availableTools: { ["search_library"] },
        beforeRequest: {}, onPersonalContextIncluded: {}, onPartialText: { _ in }, onPartialReasoning: nil,
        onAssistantResponse: { _, _ in },
        executeBatch: { calls, _ in
            let msgs = calls.map { call in
                citationCounter += 1
                return AgentMessage(
                    role: "tool",
                    content: #"{"ok":true,"results":[{"citation_id":"S\#(citationCounter)","title":"Paper"}]}"#,
                    toolCallID: call.id)
            }
            return .init(toolMessages: msgs)
        },
        onCheckpoint: { _, _, _ in },
        onFinalAnswer: { response, _, _, _ in finalText = response.content ?? "" })

    #expect(finalText == "all clear")
    #expect(!client.sawStallWarning)
    #expect(client.round == 4)
}

@MainActor
@Test func loopRunnerSaltsDuplicateToolCallIDsAcrossRounds() async throws {
    final class ReusingIDClient: AgentCompleting, @unchecked Sendable {
        var round = 0
        var seenCallIDs: [String] = []
        func respond(settings: ModelSettings, key: String, messages: [AgentMessage], limits: AgentLimits)
            async throws -> AgentMessage
        {
            try await respondStreaming(
                settings: settings, key: key, messages: messages, limits: limits,
                onPartial: { _ in }, onReasoning: nil)
        }
        func respondStreaming(
            settings: ModelSettings, key: String, messages: [AgentMessage], limits: AgentLimits,
            onPartial: @escaping @Sendable (String) async throws -> Void
        ) async throws -> AgentMessage {
            try await respondStreaming(
                settings: settings, key: key, messages: messages, limits: limits,
                onPartial: onPartial, onReasoning: nil)
        }
        func respondStreaming(
            settings: ModelSettings, key: String, messages: [AgentMessage], limits: AgentLimits,
            onPartial: @escaping @Sendable (String) async throws -> Void,
            onReasoning: (@Sendable (String) async throws -> Void)?
        ) async throws -> AgentMessage {
            round += 1
            if round == 1 {
                return AgentMessage(
                    role: "assistant",
                    toolCalls: [AgentToolCall(id: "call_0", name: "search_library", arguments: #"{"query":"a"}"#)])
            }
            if round == 2 {
                // Gateway reuses `call_0` in round 2 with a different query.
                return AgentMessage(
                    role: "assistant",
                    toolCalls: [AgentToolCall(id: "call_0", name: "search_library", arguments: #"{"query":"b"}"#)])
            }
            seenCallIDs = messages.flatMap { $0.toolCalls ?? [] }.map(\.id)
            return AgentMessage(role: "assistant", content: "done")
        }
    }

    let client = ReusingIDClient()
    var finalText = ""
    try await AgentLoopRunner.run(
        client: client, settings: ModelSettings(), key: "test", limits: AgentLimits(),
        instructions: "test", userQuestion: "hi", personalContext: "", priorHistory: [],
        availableTools: { ["search_library"] },
        beforeRequest: {}, onPersonalContextIncluded: {}, onPartialText: { _ in }, onPartialReasoning: nil,
        onAssistantResponse: { _, _ in },
        executeBatch: { calls, _ in
            let msgs = calls.map {
                AgentMessage(role: "tool", content: #"{"ok":true,"results":[]}"#, toolCallID: $0.id)
            }
            return .init(toolMessages: msgs)
        },
        onCheckpoint: { _, _, _ in },
        onFinalAnswer: { response, _, _, _ in finalText = response.content ?? "" })

    #expect(finalText == "done")
    #expect(client.seenCallIDs.count == 2)
    #expect(client.seenCallIDs[0] == "call_0")
    #expect(client.seenCallIDs[1] == "call_0__r2")
}

@Test func toolGroupCoversAllKnownToolsAndEnforcesSingleCallConstraint() {
    let grouped = AgentToolGroup.allCases.reduce(into: Set<String>()) { $0.formUnion($1.toolNames) }
    #expect(grouped == AgentClient.knownToolNames)
    #expect(grouped.contains("search_web"))
    #expect(grouped.contains("explore_paper_graph"))
    #expect(AgentToolConcurrency.readOnlyTools.contains("explore_paper_graph"))

    let parsed = try? AgentToolArguments.parse(
        name: "explore_paper_graph",
        json: #"{"query":"FlashAttention","depth":2,"relations":["cites","conflicts_with"]}"#,
        limits: AgentLimits())
    if case .explorePaperGraph(let paperID, let query, let depth, let relations) = parsed {
        #expect(paperID == nil)
        #expect(query == "FlashAttention")
        #expect(depth == 2)
        #expect(relations == [.cites, .conflictsWith])
    } else {
        Issue.record("Expected explorePaperGraph parsed arguments")
    }

    let mixedMemory = [
        AgentToolCall(id: "c1", name: "search_library", arguments: "{}"),
        AgentToolCall(id: "c2", name: "propose_memory", arguments: "{}"),
    ]
    #expect(AgentToolGroup.violatesSingleCallConstraint(mixedMemory))

    let pureReads = [
        AgentToolCall(id: "c1", name: "search_library", arguments: "{}"),
        AgentToolCall(id: "c2", name: "read_paper", arguments: "{}"),
    ]
    #expect(!AgentToolGroup.violatesSingleCallConstraint(pureReads))
}
