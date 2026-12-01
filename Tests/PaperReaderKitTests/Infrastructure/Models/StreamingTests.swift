import Foundation
import Testing

@testable import PaperReaderKit

private actor StreamCapture {
    var text: [String] = []
    func partial(_ value: String) { text.append(value) }
}

@Test func streamDecodesSplitUTF8AndNeverAcceptsTruncatedResponse() async throws {
    let capture = StreamCapture()
    let decoder = ChatCompletionStreamDecoder { await capture.partial($0) }
    let events = "data: {\"choices\":[{\"delta\":{\"content\":\"中文\"},\"finish_reason\":null}]}\r\n\r\n"
    for byte in events.utf8 { try await decoder.consume(Data([byte])) }
    #expect(await capture.text == ["中文"])
    await #expect(throws: (any Error).self) { try await decoder.finish() }
    try await decoder.consume(
        Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8))
    #expect(try await decoder.finish() == "中文")
}

@Test func streamingToolArgumentsAreJoinedBeforeExecution() async throws {
    let decoder = ChatCompletionStreamDecoder(maxToolCalls: 1) { _ in }
    let events = [
        #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-a","type":"function","extra_content":{"google":{"thought_signature":"saved-signature"}},"function":{"name":"search_library","arguments":"{\"query\":"}}]}}]}"#,
        #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"attention\"}"}}]},"finish_reason":"tool_calls"}]}"#,
    ]
    try await decoder.consume(Data(("data: " + events[0] + "\n\n").utf8))
    await #expect(throws: (any Error).self) { try await decoder.finishMessage() }
    try await decoder.consume(Data(("data: " + events[1] + "\n\ndata: [DONE]\n\n").utf8))
    let (message, reason) = try await decoder.finishMessage()
    #expect(reason == "tool_calls")
    let roundTrip = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
    let tool = try #require((roundTrip["tool_calls"] as? [[String: Any]])?.first)
    let extra = try #require(tool["extra_content"] as? [String: [String: String]])
    #expect(extra["google"]?["thought_signature"] == "saved-signature")
    #expect(message.toolCalls?.first?.function.arguments == #"{"query":"attention"}"#)
}

private struct AgentErrorTransport: HTTPTransport {
    let body: String?
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let body else { throw URLError(.timedOut) }
        return (
            Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
    }
}

@Test func failedAgentCompletionsDistinguishNetworkFailuresFromModelResponses() async throws {
    var settings = ModelSettings()
    settings.baseURL = ModelServicePreset.deepSeek.baseURL
    settings.model = ModelServicePreset.deepSeek.defaultModel
    let cases: [(data: String?, stream: Bool, expected: String)] = [
        (nil, true, "网络请求未完成"),
        ("data: not-json\n\n", true, "格式不兼容"),
        ("data: [DONE]\n\n", true, "流式响应中断"),
        ("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n\n", true, "输出长度上限"),
        ("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"content_filter\"}]}\n\n", true, "过滤"),
        (#"{"choices":[{"message":{"role":"assistant"},"finish_reason":"length"}]}"#, false, "输出长度上限"),
    ]
    for sample in cases {
        let agent = AgentClient(transport: AgentErrorTransport(body: sample.data))
        let messages = [AgentMessage(role: "user", content: "fixture")]
        do {
            if sample.stream {
                _ = try await agent.respondStreaming(
                    settings: settings, key: "fixture", messages: messages, limits: .init()
                ) { _ in }
            } else {
                _ = try await agent.respond(settings: settings, key: "fixture", messages: messages, limits: .init())
            }
            Issue.record("Expected the incomplete response to fail")
        } catch let error as ReaderError {
            #expect(error.localizedDescription.contains(sample.expected))
        }
    }
}

private actor ReasoningCapture {
    var text: [String] = []
    var reasoning: [String] = []
    func partial(_ value: String) { text.append(value) }
    func thought(_ value: String) { reasoning.append(value) }
}

@Test func streamReportsProviderReasoningIncrementallyAndRetainsTheFinalReasoning() async throws {
    let capture = ReasoningCapture()
    let decoder = ChatCompletionStreamDecoder(
        onPartial: { await capture.partial($0) },
        onReasoning: { await capture.thought($0) })
    let events = [
        #"{"choices":[{"delta":{"reasoning_content":"先核对"}}]}"#,
        #"{"choices":[{"delta":{"reasoning_content":"预算是否匹配。"}}]}"#,
        #"{"choices":[{"delta":{"content":"答案"}}]}"#,
        #"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#,
    ]
    for event in events { try await decoder.consume(Data(("data: " + event + "\n\n").utf8)) }
    try await decoder.consume(Data("data: [DONE]\n\n".utf8))
    let (message, reason) = try await decoder.finishMessage()
    #expect(reason == "stop")
    #expect(await capture.reasoning == ["先核对", "先核对预算是否匹配。"])
    #expect(await capture.text == ["答案"])
    #expect(message.reasoningContent == "先核对预算是否匹配。")
    #expect(message.content == "答案")
}

@Test func streamSplitsInlineThinkBlocksAcrossChunksWithoutLeakingThemIntoTheAnswer() async throws {
    let capture = ReasoningCapture()
    let decoder = ChatCompletionStreamDecoder(
        onPartial: { await capture.partial($0) },
        onReasoning: { await capture.thought($0) })
    let deltas = ["<thi", "nk>内部", "推理</th", "ink>正文"]
    for delta in deltas {
        let event = String(
            decoding: try JSONSerialization.data(withJSONObject: [
                "choices": [["delta": ["content": delta]]]
            ]), as: UTF8.self)
        try await decoder.consume(Data(("data: " + event + "\n\n").utf8))
    }
    let stop = #"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#
    try await decoder.consume(Data(("data: " + stop + "\n\ndata: [DONE]\n\n").utf8))
    let (message, reason) = try await decoder.finishMessage()
    #expect(reason == "stop")
    let thoughts = await capture.reasoning
    #expect(thoughts.last == "内部推理")
    #expect(thoughts.allSatisfy { "内部推理".hasPrefix($0) })
    #expect(await capture.text == ["正文"])
    #expect(message.reasoningContent == "内部推理")
    #expect(message.content == "正文")
}

@Test func streamRecognizesThoughtTagVariantsWithoutLeakingThemIntoTheAnswer() async throws {
    let capture = ReasoningCapture()
    let decoder = ChatCompletionStreamDecoder(
        onPartial: { await capture.partial($0) },
        onReasoning: { await capture.thought($0) })
    let deltas = ["<thou", "ght>先检查", "表格单位</thou", "ght>正文"]
    for delta in deltas {
        let event = String(
            decoding: try JSONSerialization.data(withJSONObject: [
                "choices": [["delta": ["content": delta]]]
            ]), as: UTF8.self)
        try await decoder.consume(Data(("data: " + event + "\n\n").utf8))
    }
    let stop = #"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#
    try await decoder.consume(Data(("data: " + stop + "\n\ndata: [DONE]\n\n").utf8))
    let (message, _) = try await decoder.finishMessage()
    #expect(message.content == "正文")
    #expect(message.reasoningContent == "先检查表格单位")
}

@Test func streamCoalescesLongCumulativeSnapshotsButKeepsTheFirstToken() async throws {
    let capture = StreamCapture()
    let decoder = ChatCompletionStreamDecoder(emissionStride: 128) { await capture.partial($0) }
    let chunks = (0..<20).map { _ in String(repeating: "字", count: 32) }
    for chunk in chunks {
        let event = String(
            decoding: try JSONSerialization.data(withJSONObject: [
                "choices": [["delta": ["content": chunk]]]
            ]), as: UTF8.self)
        try await decoder.consume(Data(("data: " + event + "\n\n").utf8))
    }
    let stop = #"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#
    try await decoder.consume(Data(("data: " + stop + "\n\ndata: [DONE]\n\n").utf8))
    _ = try await decoder.finish()
    let snapshots = await capture.text
    #expect(snapshots.first == chunks[0])
    #expect(snapshots.last == chunks.joined())
    #expect(snapshots.count < chunks.count)
    #expect(snapshots.dropFirst().allSatisfy { $0.hasPrefix(chunks[0]) })
}

@Test func streamExtractsMidStreamThinkBlocksAndPreservesLiteralLessThanSigns() async throws {
    let capture = ReasoningCapture()
    let decoder = ChatCompletionStreamDecoder(
        onPartial: { await capture.partial($0) },
        onReasoning: { await capture.thought($0) })
    let deltas = ["前置正文 p < 0.05 ", "<thi", "nk>中途复核", "对照表</th", "ink>后续正文"]
    for delta in deltas {
        let event = String(
            decoding: try JSONSerialization.data(withJSONObject: [
                "choices": [["delta": ["content": delta]]]
            ]), as: UTF8.self)
        try await decoder.consume(Data(("data: " + event + "\n\n").utf8))
    }
    let stop = #"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#
    try await decoder.consume(Data(("data: " + stop + "\n\ndata: [DONE]\n\n").utf8))
    let (message, _) = try await decoder.finishMessage()
    #expect(message.content == "前置正文 p < 0.05 后续正文")
    #expect(message.reasoningContent == "中途复核对照表")
}

@Test func streamDeliversTrueIncrementalDeltasWithoutRepeatingPrefixes() async throws {
    let capture = ReasoningCapture()
    let decoder = ChatCompletionStreamDecoder(
        onPartial: { _ in },
        onReasoning: nil,
        onTextDelta: { await capture.partial($0) },
        onReasoningDelta: { await capture.thought($0) })
    let events = [
        #"{"choices":[{"delta":{"reasoning_content":"先查"}}]}"#,
        #"{"choices":[{"delta":{"reasoning_content":"对照组"}}]}"#,
        #"{"choices":[{"delta":{"content":"结论"}}]}"#,
        #"{"choices":[{"delta":{"content":"成立。"}}]}"#,
        #"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#,
    ]
    for event in events { try await decoder.consume(Data(("data: " + event + "\n\n").utf8)) }
    try await decoder.consume(Data("data: [DONE]\n\n".utf8))
    let (message, _) = try await decoder.finishMessage()
    #expect(await capture.reasoning == ["先查", "对照组"])
    #expect(await capture.text == ["结论", "成立。"])
    #expect(message.reasoningContent == "先查对照组")
    #expect(message.content == "结论成立。")
}

@Test func streamPreservesThinkTagsInsideCodeFencesAndInlineCodeAcrossArbitrarySplits() async throws {
    let capture = ReasoningCapture()
    let decoder = ChatCompletionStreamDecoder(
        onPartial: { await capture.partial($0) },
        onReasoning: { await capture.thought($0) })
    let full = "<think>私有思考</think>论文讨论了 `<think>` 标签：\n```xml\n<think>示例内容</think>\n```\n结论不变。"
    // Split every 2 characters to stress fence and tag boundary transitions.
    var index = full.startIndex
    while index < full.endIndex {
        let next = full.index(index, offsetBy: 2, limitedBy: full.endIndex) ?? full.endIndex
        let piece = String(full[index..<next])
        let event = String(
            decoding: try JSONSerialization.data(withJSONObject: [
                "choices": [["delta": ["content": piece]]]
            ]), as: UTF8.self)
        try await decoder.consume(Data(("data: " + event + "\n\n").utf8))
        index = next
    }
    try await decoder.consume(
        Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8))
    let (message, _) = try await decoder.finishMessage()
    #expect(message.reasoningContent == "私有思考")
    #expect(message.content?.contains("`<think>`") == true)
    #expect(message.content?.contains("<think>示例内容</think>") == true)
    #expect(message.content?.hasSuffix("结论不变。") == true)
}

@Test func streamPromotesUnclosedInlineThinkOnStopInsteadOfDroppingAnswer() async throws {
    let capture = ReasoningCapture()
    let decoder = ChatCompletionStreamDecoder(
        onPartial: { await capture.partial($0) },
        onReasoning: { await capture.thought($0) })
    let event = #"{"choices":[{"delta":{"content":"<think>模型忘记闭合标签但给出了正文结论。"},"finish_reason":"stop"}]}"#
    try await decoder.consume(Data(("data: " + event + "\n\ndata: [DONE]\n\n").utf8))
    let (message, reason) = try await decoder.finishMessage()
    #expect(reason == "stop")
    #expect(message.content == "模型忘记闭合标签但给出了正文结论。")
    #expect(message.reasoningContent == nil)
    #expect(await capture.reasoning.last == "")
    #expect(await capture.text.last == "模型忘记闭合标签但给出了正文结论。")
}

@Test func streamHandlesUnterminatedDoneLineUsageChunkAndSafeErrorFrames() async throws {
    let decoder = ChatCompletionStreamDecoder(onPartial: { _ in })
    let body =
        "data: {\"choices\":[{\"delta\":{\"content\":\"完整\"},\"finish_reason\":\"stop\"}]}\n\n"
        + "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20,\"prompt_tokens_details\":{\"cached_tokens\":80},\"completion_tokens_details\":{\"reasoning_tokens\":5}}}\n\n"
        + "data: [DONE]"
    try await decoder.consume(Data(body.utf8))
    let (message, reason) = try await decoder.finishMessage()
    #expect(reason == "stop")
    #expect(message.content == "完整")
    let usage = await decoder.lastUsage
    #expect(usage?.promptTokensDetails?.cachedTokens == 80)
    #expect(usage?.completionTokensDetails?.reasoningTokens == 5)

    let errorDecoder = ChatCompletionStreamDecoder(onPartial: { _ in })
    do {
        try await errorDecoder.consume(
            Data("data: {\"error\":{\"type\":\"rate_limit_error\",\"message\":\"secret internal quota\"}}\n\n".utf8))
        Issue.record("Expected stream error frame to throw")
    } catch let error as ModelStreamFailure {
        #expect(error == .rateLimited)
        #expect(error.localizedDescription.contains("限流"))
        #expect(!error.localizedDescription.contains("secret"))
    }
}

@Test func streamToleratesOmittedToolIndexAndExtractsNonStreamingInlineThink() async throws {
    let decoder = ChatCompletionStreamDecoder(maxToolCalls: 2) { _ in }
    let events = [
        #"{"choices":[{"delta":{"tool_calls":[{"id":"call-omit","type":"function","function":{"name":"search_library","arguments":"{\"query\":"}}]}}]}"#,
        #"{"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"\"graph\"}"}}]},"finish_reason":"tool_calls"}]}"#,
    ]
    for event in events {
        try await decoder.consume(Data(("data: " + event + "\n\n").utf8))
    }
    try await decoder.consume(Data("data: [DONE]\n\n".utf8))
    let (message, reason) = try await decoder.finishMessage()
    #expect(reason == "tool_calls")
    #expect(message.toolCalls?.count == 1)
    #expect(message.toolCalls?.first?.id == "call-omit")
    #expect(message.toolCalls?.first?.function.arguments == #"{"query":"graph"}"#)

    let split = await ChatCompletionStreamDecoder.extractInlineThink(
        from: "<think>先核对实验条件。</think>结论：方法 A 占优。")
    #expect(split.reasoning == "先核对实验条件。")
    #expect(split.content == "结论：方法 A 占优。")
}
