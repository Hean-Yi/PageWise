import Foundation
import Testing

@testable import PaperReaderKit

@MainActor
@Test func mixedBatchRunsReadOnlyToolsConcurrentlyAndWritesSeriallyInOriginalOrder() async throws {
    let calls = [
        AgentToolCall(id: "c0", name: "search_library", arguments: "{}"),
        AgentToolCall(id: "c1", name: "move_papers", arguments: "{}"),
        AgentToolCall(id: "c2", name: "read_paper", arguments: "{}"),
        AgentToolCall(id: "c3", name: "tag_papers", arguments: "{}"),
    ]
    var executionLog: [String] = []
    let outcomes = try await AgentBatchDispatcher.dispatch(calls: calls, canRunConcurrently: true) { index, call in
        executionLog.append("start:\(call.id)")
        if call.id == "c0" {
            try await Task.sleep(for: .milliseconds(25))
        }
        executionLog.append("end:\(call.id)")
        return "\(index):\(call.id)"
    }

    // Returned outcomes MUST match the exact original `calls` index order.
    #expect(outcomes == ["0:c0", "1:c1", "2:c2", "3:c3"])
    // Read-only c2 started before c0 ended (concurrent), and both read-only calls finished before writes started.
    let startC2 = try #require(executionLog.firstIndex(of: "start:c2"))
    let endC0 = try #require(executionLog.firstIndex(of: "end:c0"))
    let startC1 = try #require(executionLog.firstIndex(of: "start:c1"))
    let endC1 = try #require(executionLog.firstIndex(of: "end:c1"))
    let startC3 = try #require(executionLog.firstIndex(of: "start:c3"))
    #expect(startC2 < endC0)
    #expect(endC0 < startC1)
    #expect(endC1 < startC3)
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
