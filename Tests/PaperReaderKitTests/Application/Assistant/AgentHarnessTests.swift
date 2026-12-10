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

@MainActor
@Test func loopRunnerCachesReadOnlyToolsInvalidatesOnWriteAndReportsUsage() async throws {
    final class CachingTestClient: AgentCompleting, @unchecked Sendable {
        var round = 0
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
            let usage = StreamUsage(
                promptTokens: 100 * round, completionTokens: 20,
                promptTokensDetails: .init(cachedTokens: 50),
                completionTokensDetails: .init(reasoningTokens: 8))
            switch round {
            case 1:
                return AgentMessage(
                    role: "assistant",
                    toolCalls: [AgentToolCall(id: "c1", name: "search_library", arguments: #"{"query":"flash"}"#)],
                    usage: usage)
            case 2:
                // Exact same read-only call should hit session cache without calling executeBatch.
                return AgentMessage(
                    role: "assistant",
                    toolCalls: [AgentToolCall(id: "c2", name: "search_library", arguments: #"{"query":"flash"}"#)],
                    usage: usage)
            case 3:
                // Write tool invalidates the read-only cache.
                return AgentMessage(
                    role: "assistant",
                    toolCalls: [AgentToolCall(id: "c3", name: "create_shelf", arguments: #"{"name":"New"}"#)],
                    usage: usage)
            case 4:
                // Same read-only tool with different args after write executes fresh.
                return AgentMessage(
                    role: "assistant",
                    toolCalls: [AgentToolCall(id: "c4", name: "search_library", arguments: #"{"query":"flash2"}"#)],
                    usage: usage)
            default:
                return AgentMessage(role: "assistant", content: "finished", usage: usage)
            }
        }
    }

    let client = CachingTestClient()
    var executedCalls: [String] = []
    var recordedUsage: [StreamUsage] = []
    var finalText = ""
    try await AgentLoopRunner.run(
        client: client, settings: ModelSettings(), key: "test", limits: AgentLimits(),
        instructions: "test", userQuestion: "q", personalContext: "", priorHistory: [],
        availableTools: { ["search_library", "create_shelf"] },
        beforeRequest: {}, onPersonalContextIncluded: {}, onPartialText: { _ in }, onPartialReasoning: nil,
        onUsage: { usage in recordedUsage.append(usage) },
        onAssistantResponse: { _, _ in },
        executeBatch: { calls, _ in
            executedCalls.append(contentsOf: calls.map(\.id))
            let msgs = calls.map {
                AgentMessage(
                    role: "tool", content: #"{"ok":true,"results":[{"paper_id":"p-\#($0.id)"}]}"#, toolCallID: $0.id)
            }
            return .init(toolMessages: msgs)
        },
        onCheckpoint: { _, _, _ in },
        onFinalAnswer: { response, _, _, _ in finalText = response.content ?? "" })

    #expect(finalText == "finished")
    // c2 was served from the session read-only cache; c1, c3, c4 actually executed.
    #expect(executedCalls == ["c1", "c3", "c4"])
    #expect(recordedUsage.count == 5)
    #expect(recordedUsage.first?.cachedTokens == 50)
    #expect(recordedUsage.first?.reasoningTokens == 8)
}

@MainActor
@Test func loopRunnerTracksStallForReadPaperAndSanitizesPriorHistory() async throws {
    final class ReadPaperStallClient: AgentCompleting, @unchecked Sendable {
        var round = 0
        var sawStallWarning = false
        var firstRequestMessages: [AgentMessage] = []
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
            if round == 1 { firstRequestMessages = messages }
            if messages.contains(where: { ($0.content ?? "").contains("stall_warning") }) {
                sawStallWarning = true
            }
            if round <= 4, limits.maxToolCalls > 0 {
                return AgentMessage(
                    role: "assistant",
                    toolCalls: [
                        AgentToolCall(
                            id: "r_\(round)", name: "read_paper",
                            arguments: #"{"paper_id":"p1","source_page":\#(round)}"#)
                    ])
            }
            return AgentMessage(role: "assistant", content: "stopped cleanly")
        }
    }

    let client = ReadPaperStallClient()
    let dirtyPrior: [[AgentMessage]] = [
        [
            AgentMessage(
                role: "user",
                content: "（隐式执行经验：旧规则应被剥离）\n本轮问题：\n旧问题"),
            AgentMessage(
                role: "assistant", content: nil,
                toolCalls: [AgentToolCall(id: "old_1", name: "read_paper", arguments: "{}")],
                reasoningContent: "private"),
            AgentMessage(
                role: "tool",
                content: #"{"_system_budget":"旧预算","ok":true,"paper_id":"p0","source_page":1}"#,
                toolCallID: "old_1"),
            AgentMessage(role: "assistant", content: "旧回答"),
        ]
    ]
    var finalText = ""
    try await AgentLoopRunner.run(
        client: client, settings: ModelSettings(), key: "test", limits: AgentLimits(),
        instructions: "test", userQuestion: "q", personalContext: "", priorHistory: dirtyPrior,
        availableTools: { ["read_paper"] },
        beforeRequest: {}, onPersonalContextIncluded: {}, onPartialText: { _ in }, onPartialReasoning: nil,
        onAssistantResponse: { _, _ in },
        executeBatch: { calls, _ in
            // Always returns the exact same paper_id + source_page fingerprint to simulate no-gain looping.
            let msgs = calls.map {
                AgentMessage(
                    role: "tool", content: #"{"ok":true,"paper_id":"p1","source_page":1}"#, toolCallID: $0.id)
            }
            return .init(toolMessages: msgs)
        },
        onCheckpoint: { _, _, _ in },
        onFinalAnswer: { response, _, _, _ in finalText = response.content ?? "" })

    #expect(finalText == "stopped cleanly")
    #expect(client.sawStallWarning)
    #expect(client.round == 5)
    // AgentLoopRunner.run strips revoked procedural hints and reasoning before the first request
    // while keeping `_system_budget` bytes intact for cross-turn KV Prompt Cache stability.
    #expect(!client.firstRequestMessages.contains { ($0.content ?? "").contains("隐式执行经验") })
    #expect(client.firstRequestMessages.contains { ($0.content ?? "").contains("_system_budget") })
    #expect(!client.firstRequestMessages.contains { $0.reasoningContent != nil })
    let sanitized = AgentLoopRunner.sanitizePriorHistory(dirtyPrior)
    let sanitizedUser = sanitized.first?.first { $0.role == "user" }
    let sanitizedTool = sanitized.first?.first { $0.role == "tool" }
    let sanitizedAssistant = sanitized.first?.first { $0.role == "assistant" }
    #expect(sanitizedUser?.content?.contains("隐式执行经验") != true)
    #expect(sanitizedTool?.content?.contains("_system_budget") != true)
    #expect(sanitizedAssistant?.reasoningContent == nil)
}

@MainActor
@Test func loopRunnerAnswerOnlyTransitionNeverEmitsUserAfterTool() async throws {
    final class OverdrawClient: AgentCompleting, @unchecked Sendable {
        var round = 0
        var recordedRequests: [[AgentMessage]] = []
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
            recordedRequests.append(messages)
            switch round {
            case 1:
                return AgentMessage(
                    role: "assistant",
                    toolCalls: [AgentToolCall(id: "c1", name: "search_library", arguments: #"{"query":"a"}"#)])
            case 2:
                // Request 2 calls when only 1 call remains, forcing an overdraw -> answerOnly transition
                // while `current.last` is an already-stamped `tool` message.
                return AgentMessage(
                    role: "assistant",
                    toolCalls: [
                        AgentToolCall(id: "c2", name: "search_library", arguments: #"{"query":"b"}"#),
                        AgentToolCall(id: "c3", name: "search_library", arguments: #"{"query":"c"}"#),
                    ])
            default:
                return AgentMessage(role: "assistant", content: "final answer")
            }
        }
    }

    let client = OverdrawClient()
    var limits = AgentLimits()
    limits.maxRounds = 4
    limits.maxToolCalls = 2
    var finalText = ""
    try await AgentLoopRunner.run(
        client: client, settings: ModelSettings(), key: "test", limits: limits,
        instructions: "test", userQuestion: "q", personalContext: "", priorHistory: [],
        availableTools: { ["search_library"] },
        beforeRequest: {}, onPersonalContextIncluded: {}, onPartialText: { _ in }, onPartialReasoning: nil,
        onAssistantResponse: { _, _ in },
        executeBatch: { calls, _ in
            let msgs = calls.map {
                AgentMessage(role: "tool", content: #"{"ok":true,"results":[{"paper_id":"p1"}]}"#, toolCallID: $0.id)
            }
            return .init(toolMessages: msgs)
        },
        onCheckpoint: { _, _, _ in },
        onFinalAnswer: { response, _, _, _ in finalText = response.content ?? "" })

    #expect(finalText == "final answer")
    #expect(client.recordedRequests.count == 3)
    for request in client.recordedRequests {
        for (prev, next) in zip(request, request.dropFirst()) {
            #expect(!(prev.role == "tool" && next.role == "user"))
        }
    }
    let secondRequest = client.recordedRequests[1]
    let lastRequest = try #require(client.recordedRequests.last)
    #expect(Array(lastRequest.prefix(secondRequest.count)) == secondRequest)
    #expect(lastRequest.dropLast().last?.role == "assistant")
    #expect(lastRequest.last?.role == "user")
    #expect(lastRequest.last?.content?.contains("工具已关闭") == true)
}

@MainActor
@Test func loopRunnerDoesNotTriggerStallForSearchWebWithDistinctURLs() async throws {
    final class WebSearchClient: AgentCompleting, @unchecked Sendable {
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
            if round <= 3, limits.maxToolCalls > 0 {
                return AgentMessage(
                    role: "assistant",
                    toolCalls: [
                        AgentToolCall(
                            id: "web_\(round)", name: "search_web", arguments: #"{"query":"repo \#(round)"}"#)
                    ])
            }
            return AgentMessage(role: "assistant", content: "web done")
        }
    }

    let client = WebSearchClient()
    var urlCounter = 0
    var finalText = ""
    try await AgentLoopRunner.run(
        client: client, settings: ModelSettings(), key: "test", limits: AgentLimits(),
        instructions: "test", userQuestion: "find repos", personalContext: "", priorHistory: [],
        availableTools: { ["search_web"] },
        beforeRequest: {}, onPersonalContextIncluded: {}, onPartialText: { _ in }, onPartialReasoning: nil,
        onAssistantResponse: { _, _ in },
        executeBatch: { calls, _ in
            let msgs = calls.map { call in
                urlCounter += 1
                let payload =
                    #"{"ok":true,"results":[{"url":"https://github.com/org/repo-\#(urlCounter)","title":"Repo"}]}"#
                return AgentMessage(role: "tool", content: payload, toolCallID: call.id)
            }
            return .init(toolMessages: msgs)
        },
        onCheckpoint: { _, _, _ in },
        onFinalAnswer: { response, _, _, _ in finalText = response.content ?? "" })

    #expect(finalText == "web done")
    #expect(!client.sawStallWarning)
    #expect(client.round == 4)
}

@Test func searchWebLimitMatchesSchemaRangeAndUnknownGatewaysDisableReasoningReplay() throws {
    let valid = try AgentToolArguments.parse(
        name: "search_web", json: #"{"query":"flash attention","limit":10}"#, limits: AgentLimits())
    #expect(valid == .searchWeb("flash attention", scope: .all, limit: 10))
    #expect(throws: ReaderError.self) {
        _ = try AgentToolArguments.parse(
            name: "search_web", json: #"{"query":"flash attention","limit":11}"#, limits: AgentLimits())
    }

    var unknownGateway = ModelSettings()
    unknownGateway.baseURL = "https://gateway.example.com/v1"
    unknownGateway.model = "custom-model-v1"
    let unknownCaps = ModelCapabilities.resolve(unknownGateway)
    #expect(unknownCaps.family == .other)
    #expect(!unknownCaps.replaysReasoningInToolTurns)

    var deepSeek = ModelSettings()
    deepSeek.baseURL = "https://api.deepseek.com"
    deepSeek.model = "deepseek-reasoner"
    #expect(ModelCapabilities.resolve(deepSeek).replaysReasoningInToolTurns)
}
