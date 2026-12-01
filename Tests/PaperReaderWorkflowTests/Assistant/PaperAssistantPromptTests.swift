import Foundation
import PaperReaderKit
import PaperReaderTestSupport
import Testing

@testable import PaperReaderUI

private actor OversizedPromptTransport: HTTPTransport {
    private(set) var requestBytes: [Int] = []
    private(set) var requestBodies: [String] = []

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requestBytes.append(request.httpBody?.count ?? 0)
        requestBodies.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
        let body = #"{"choices":[{"message":{"content":"{\"memory\":\"\"}"},"finish_reason":"stop"}]}"#
        return (
            Data(body.utf8),
            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
    }

    func stream(for request: URLRequest, onData: @Sendable (Data) async throws -> Void) async throws
        -> HTTPURLResponse
    {
        requestBytes.append(request.httpBody?.count ?? 0)
        requestBodies.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
        let event = #"{"choices":[{"delta":{"content":"这段原文讨论对照条件 [S1]。"},"finish_reason":"stop"}]}"#
        try await onData(Data(("data: " + event + "\n\ndata: [DONE]\n\n").utf8))
        return HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }
}

@Test @MainActor func oversizedPaperSelectionIsTrimmedBeforeTheFirstRequest() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let transport = OversizedPromptTransport()
    let reader = try ReaderModel(
        root: root, client: ModelClient(transport: transport), credentials: WorkflowCredentials())
    await reader.load()
    var settings = reader.modelSettings
    settings.model = "fixture"
    try reader.saveSettings(settings, key: nil)
    let file = root.appendingPathComponent("oversized.pdf")
    try AttentionFixture.write(to: file)
    let paperID = try #require(await reader.importURLs([file]).first)
    reader.select(paperID)
    reader.captureSelection(
        text: String(repeating: "关键证据与对照条件。", count: 4_000), rects: [], page: 0)
    await reader.ask("请解释这段原文的意思。")
    let turn = try #require(reader.state.chats.last)
    #expect(!turn.answer.isEmpty)
    let sizes = await transport.requestBytes
    #expect(!sizes.isEmpty)
    // The request body includes JSON overhead plus tool schemas. The hard budget is 80 KB, so a
    // little envelope headroom is expected; an untrimmed Chinese prompt would exceed 120 KB.
    #expect(sizes.allSatisfy { $0 <= 96_000 })
    let bodies = await transport.requestBodies
    #expect(!bodies.contains { $0.contains("读者背景（非学术证据）：") })
}

private actor ScriptedPaperToolTransport: HTTPTransport {
    private let streamResponses: [String]
    private var streamIndex = 0
    private(set) var dataCallCount = 0

    init(_ streamResponses: [String]) {
        self.streamResponses = streamResponses
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        dataCallCount += 1
        let body = #"{"choices":[{"message":{"content":"{\"memory\":\"\"}"},"finish_reason":"stop"}]}"#
        return (
            Data(body.utf8),
            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
    }

    func stream(for request: URLRequest, onData: @Sendable (Data) async throws -> Void) async throws
        -> HTTPURLResponse
    {
        let payload = streamResponses[min(streamIndex, streamResponses.count - 1)]
        streamIndex += 1
        try await onData(Data(payload.utf8))
        return HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }
}

@Test @MainActor func paperAssistantRunsReadOnlyToolBatchConcurrentlyAndPreservesCitationOrder() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("attention.pdf")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try AttentionFixture.write(to: file)
    let paper = Paper(
        title: "Understanding Attention", digest: "batch-concurrent", originalPath: "attention.pdf", pageCount: 2,
        blocks: [
            TextBlock(sourcePage: 0, text: "Page one introduces attention weights."),
            TextBlock(sourcePage: 1, text: "Page two warns that weights alone do not prove causality."),
        ], warnings: [], canReflow: true)
    let note = ReadingNote(
        paperID: paper.id, contentVersion: "v", anchors: [],
        markdown: "读者手记：关于 causal attribution 需要额外消融实验。")
    let readArgs = #"{\"paper_id\":\"\#(paper.id.uuidString)\",\"source_page\":2}"#
    let noteArgs = #"{\"query\":\"causal attribution\"}"#
    let round1 =
        "data: "
        + #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_read","type":"function","function":{"name":"read_paper","arguments":"\#(readArgs)"}},{"index":1,"id":"call_notes","type":"function","function":{"name":"search_reading_notes","arguments":"\#(noteArgs)"}}]},"finish_reason":"tool_calls"}]}"#
        + "\n\ndata: [DONE]\n\n"
    let round2 =
        "data: "
        + #"{"choices":[{"delta":{"content":"第二页指出权重本身不能证明因果 [S3]，此前笔记也提到需要消融 [S4]。"},"finish_reason":"stop"}]}"#
        + "\n\ndata: [DONE]\n\n"
    let transport = ScriptedPaperToolTransport([round1, round2])
    let reader = try ReaderModel(
        root: root, client: ModelClient(transport: transport), credentials: WorkflowCredentials())
    await reader.load()
    var settings = reader.modelSettings
    settings.model = "fixture"
    try reader.saveSettings(settings, key: nil)
    reader.state.papers = [paper]
    reader.state.readingNotes = [note]
    _ = await reader.save()
    reader.select(paper.id)

    await reader.ask("请核对第 2 页和我的笔记。")
    let turn = try #require(reader.state.chats.last)
    #expect(turn.answer.contains("[S3]"))
    #expect(turn.answer.contains("[S4]"))
    #expect(turn.evidence.contains { $0.id == "S3" && $0.sourcePage == 1 })
    #expect(turn.evidence.contains { $0.id == "S4" && $0.readingNoteID == note.id })
}

@Test @MainActor func paperAssistantProposesMemoryThroughToolWithoutExtraExtractionAndLinksTurnForRevocation()
    async throws
{
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("proposal.pdf")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try AttentionFixture.write(to: file)
    let question = "我接下来打算长期比较等算力下的蒸馏与剪枝效果，这篇方法符合等算力设定吗？"
    let proposeArgs =
        #"{\"statement\":\"长期比较等算力下的蒸馏与剪枝效果\",\"quote\":\"我接下来打算长期比较等算力下的蒸馏与剪枝效果\"}"#
    let round1 =
        "data: "
        + #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_mem","type":"function","function":{"name":"propose_memory","arguments":"\#(proposeArgs)"}}]},"finish_reason":"tool_calls"}]}"#
        + "\n\ndata: [DONE]\n\n"
    let round2 =
        "data: "
        + #"{"choices":[{"delta":{"content":"文中仅说明了注意力机制示例，未给出等算力对照 [S1]。"},"finish_reason":"stop"}]}"#
        + "\n\ndata: [DONE]\n\n"
    let transport = ScriptedPaperToolTransport([round1, round2])
    let reader = try ReaderModel(
        root: root, client: ModelClient(transport: transport), credentials: WorkflowCredentials())
    await reader.load()
    var settings = reader.modelSettings
    settings.model = "fixture"
    try reader.saveSettings(settings, key: nil)
    let paperID = try #require(await reader.importURLs([file]).first)
    reader.select(paperID)

    await reader.ask(question)
    let turn = try #require(reader.state.chats.last)
    let memory = try #require(reader.state.memories.first { !$0.deleted && $0.text.contains("蒸馏与剪枝") })
    #expect(memory.sourceID == turn.id)
    #expect(await transport.dataCallCount == 0)
    #expect(turn.backgroundSources?.memoryIDs.contains(memory.id) == true)

    reader.deleteMemory(memory.id)
    let refreshed = try #require(reader.state.chats.first { $0.id == turn.id })
    #expect(refreshed.backgroundSources?.isCurrent(in: reader.state, excluding: []) == false)
}

@Test @MainActor func localMemoryRevisionCommandPreservesBiTemporalHistoryWithoutEscalatingUserEdited() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()

    let auto = MemoryItem(
        agentStatement: "优先比较吞吐量指标", sourceID: UUID(), source: .reader(quote: "优先比较吞吐量指标"))
    reader.state.memories = [auto]
    #expect(await reader.save())

    let reply = await reader.respondToMemoryCommand("请把吞吐量指标改成优先比较等算力准确率。")
    #expect(reply == "已更正这条研究记忆。")
    let oldRecord = try #require(reader.state.memories.first { $0.id == auto.id })
    #expect(!oldRecord.isActive)
    #expect(oldRecord.invalidAt != nil)
    #expect(oldRecord.supersededBy != nil)
    let replacement = try #require(reader.state.memories.first { $0.id == oldRecord.supersededBy })
    #expect(!replacement.userEdited)
    #expect(replacement.text == MemoryItem.automaticPrefix + "优先比较等算力准确率")

    // A subsequent local command must not match the already-superseded old record.
    let staleAttempt = await reader.respondToMemoryCommand("请忘掉吞吐量指标。")
    #expect(staleAttempt == nil)
}

@Test @MainActor func paperAssistantSanitizerFlagsUnverifiedNumbersWhileAllowingGroundedClaimsAndPageLocators() {
    let evidence = [
        Evidence(id: "S1", title: "Study", text: "Accuracy improved by 3.2% under matched compute.", sourcePage: 1)
    ]
    let grounded = ReaderModel.sanitizeAssistantAnswer("第 2 页表明在等算力下准确率提升 3.2% [S1]。", evidence: evidence)
    #expect(grounded == "第 2 页表明在等算力下准确率提升 3.2% [S1]。")

    let ungrounded = ReaderModel.sanitizeAssistantAnswer(
        "实验准确率提升 99.4% [S1]，且表 5 数据见 [S99]。", evidence: evidence)
    #expect(ungrounded.contains("[S1]（数值待核对）"))
    #expect(ungrounded.contains("[未验证引用]"))
    #expect(!ungrounded.contains("[S99]"))
}

@Test @MainActor func paperAssistantCanCrossReferenceOtherLibraryPaperReadOnly() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("attention.pdf")
    try AttentionFixture.write(to: file)

    let currentPaper = Paper(
        title: "Understanding Attention", digest: "cross-cur", originalPath: "attention.pdf", pageCount: 2,
        blocks: [TextBlock(sourcePage: 0, text: "Attention weights combine values using queries and keys.")],
        warnings: [], canReflow: true)
    let otherPaper = Paper(
        title: "KV Cache Quantization", digest: "cross-other", originalPath: "kv.pdf", pageCount: 2,
        blocks: [
            TextBlock(
                sourcePage: 0,
                text: "Per-channel INT4 key quantization reduces memory footprint by 75% on 128K context.")
        ],
        warnings: [], canReflow: true)
    let searchArgs = #"{\"query\":\"INT4 quantization\"}"#
    let round1 =
        "data: "
        + #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_lib","type":"function","function":{"name":"search_library","arguments":"\#(searchArgs)"}}]},"finish_reason":"tool_calls"}]}"#
        + "\n\ndata: [DONE]\n\n"
    let round2 =
        "data: "
        + #"{"choices":[{"delta":{"content":"当前论文介绍注意力权重 [S1]；书库中另一篇论文指出 INT4 量化可降低 75% 显存占用 [S2]。"},"finish_reason":"stop"}]}"#
        + "\n\ndata: [DONE]\n\n"
    let transport = ScriptedPaperToolTransport([round1, round2])
    let reader = try ReaderModel(
        root: root, client: ModelClient(transport: transport), credentials: WorkflowCredentials())
    await reader.load()
    var settings = reader.modelSettings
    settings.model = "fixture"
    try reader.saveSettings(settings, key: nil)
    reader.state.papers = [currentPaper, otherPaper]
    #expect(await reader.save())
    reader.select(currentPaper.id)

    await reader.ask("这篇论文和书库里 KV Cache 量化论文有什么关系？")
    let turn = try #require(reader.state.chats.last)
    #expect(turn.answer.contains("[S2]"))
    #expect(!turn.answer.contains("数值待核对"))
    #expect(turn.evidence.contains { $0.id == "S2" && $0.paperID == otherPaper.id })
}

@Test func memorySleepStoreSupportsUndoingLastConsolidation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(directory: root)
    var state = LibraryState()
    let m1 = MemoryItem(agentStatement: "关注等算力下的蒸馏效率", sourceID: UUID(), source: .reader(quote: "关注等算力下的蒸馏效率"))
    let m2 = MemoryItem(
        agentStatement: "评估等算力蒸馏在验证集上的稳定性", sourceID: UUID(), source: .reader(quote: "评估等算力蒸馏在验证集上的稳定性"))
    state.memories = [m1, m2]
    _ = try await store.save(state)

    let sleepStore = MemorySleepStore(store: store)
    let consolidated = try await sleepStore.run { _ in
        #"{"groups":[{"kind":"related","members":["\#(m1.id.uuidString)","\#(m2.id.uuidString)"],"summary":"聚焦等算力蒸馏的效率与稳定性"}]}"#
    }
    #expect(consolidated.connections.count == 1)
    #expect(consolidated.canUndoConsolidation)

    let undone = try await sleepStore.undoLastConsolidation()
    let restored = try #require(undone).edition
    #expect(restored.connections.isEmpty)
    #expect(!restored.canUndoConsolidation)
    let reloaded = try await sleepStore.load()
    #expect(reloaded.connections.isEmpty)
}

@Test @MainActor func undoingSleepConsolidationRestoresSupersededMemoryToRecallableActiveState() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()

    var older = MemoryItem(
        agentStatement: "优先对比稀疏注意力在长上下文的显存占用", sourceID: UUID(),
        source: .reader(quote: "优先对比稀疏注意力"))
    older.createdAt = Date(timeIntervalSince1970: 1_700_000_000)
    older.validFrom = older.createdAt
    var newer = MemoryItem(
        agentStatement: "现在改为重点评估线性注意力在长上下文的吞吐", sourceID: UUID(),
        source: .reader(quote: "改为重点评估线性注意力"))
    newer.createdAt = Date(timeIntervalSince1970: 1_700_100_000)
    newer.validFrom = newer.createdAt
    var protectedEdited = MemoryItem(
        agentStatement: "手工保留的核心基线假设", sourceID: UUID(), source: .reader(quote: "核心基线"))
    protectedEdited.createdAt = Date(timeIntervalSince1970: 1_700_000_500)
    protectedEdited.userEdited = true
    reader.state.memories = [older, newer, protectedEdited]
    _ = await reader.save()

    let olderID = older.id
    let newerID = newer.id
    let sleepStore = MemorySleepStore(store: reader.store)
    let consolidated = try await sleepStore.run { _ in
        #"{"groups":[{"kind":"superseded","members":["\#(olderID.uuidString)","\#(newerID.uuidString)"],"current":"\#(newerID.uuidString)","summary":"已转向评估线性注意力吞吐"}]}"#
    }
    let applied = await reader.applySleepSupersedence(consolidated)
    #expect(applied == 1)
    let supersededOlder = try #require(reader.state.memories.first { $0.id == olderID })
    #expect(supersededOlder.invalidAt != nil && supersededOlder.supersededBy == newerID)
    let recallWhileSuperseded = try await reader.researchMemory.relevant(to: "稀疏注意力 显存", state: reader.state)
    #expect(!recallWhileSuperseded.contains { $0.id == olderID })

    // Undo consolidation -> must revert BOTH connections AND main MemoryItem invalidAt/supersededBy.
    let undoResult = try #require(try await sleepStore.undoLastConsolidation())
    #expect(undoResult.revertedSuperseded == [.init(oldID: olderID, replacementID: newerID)])
    // Include an already-active/nonexistent pair to verify partial-failure idempotent recovery.
    let mixedPairs = undoResult.revertedSuperseded + [.init(oldID: UUID(), replacementID: newerID)]
    let revertedCount = await reader.revertSleepSupersedence(mixedPairs)
    #expect(revertedCount == 1)

    let restoredOlder = try #require(reader.state.memories.first { $0.id == olderID })
    #expect(restoredOlder.isActive && restoredOlder.invalidAt == nil && restoredOlder.supersededBy == nil)
    let recallAfterUndo = try await reader.researchMemory.relevant(to: "稀疏注意力 显存", state: reader.state)
    #expect(recallAfterUndo.contains { $0.id == olderID })
}

@Test func bibTeXFormatterFormatsEntryAndExtractsClipboardIdentifiers() {
    var paper = Paper(
        title: "Attention Is All You Need", digest: "attn-bib", originalPath: "attn.pdf", pageCount: 15,
        blocks: [], warnings: [], canReflow: true)
    paper.sourceURL = "https://arxiv.org/abs/1706.03762v5"
    let bib = BibTeXFormatter.entry(for: paper)
    #expect(bib.contains("title = {{Attention Is All You Need}}"))
    #expect(bib.contains("eprint = {1706.03762v5}"))
    #expect(bib.contains("archivePrefix = {arXiv}"))
    #expect(bib.contains("year = {2017}"))

    #expect(BibTeXFormatter.extractOnlineQuery(from: "https://arxiv.org/pdf/2305.12345v2") == "2305.12345v2")
    #expect(
        BibTeXFormatter.extractOnlineQuery(from: "https://doi.org/10.1145/1234567.8901234") == "10.1145/1234567.8901234"
    )
    #expect(BibTeXFormatter.extractOnlineQuery(from: "plain text without id") == nil)
}

@Test func obsidianShelfMOCMarkdownIncludesWikilinksAndDeepLinks() throws {
    let shelf = try Shelf(name: "推理加速")
    let paper = Paper(
        title: "KV Cache Quantization", digest: "moc-1", originalPath: "kv.pdf", pageCount: 2,
        blocks: [], warnings: [], canReflow: true)
    var state = LibraryState()
    state.shelves = [shelf]
    state.papers = [paper]
    state.paperShelfIDs[paper.id.uuidString] = shelf.id
    let moc = ObsidianReadingDocument.shelfMOCMarkdown(
        shelf: shelf, exported: [(paper: paper, filename: "KV Cache Quantization.md")], in: state)
    #expect(moc.contains("title: \"推理加速 - MOC\""))
    #expect(moc.contains("[[KV Cache Quantization|KV Cache Quantization]]"))
    #expect(moc.contains("pagewise://open?paper=\(paper.id.uuidString)"))
}

@Test @MainActor func unifiedAgentHarnessProfilesBatchDispatcherAndCatalogCacheWorkConsistently() async throws {
    let libraryTools = AgentProfile.library().resolveTools(
        additions: ["propose_memory"], exclusions: ["recommend_related"])
    #expect(libraryTools.contains("search_library"))
    #expect(libraryTools.contains("propose_memory"))
    #expect(!libraryTools.contains("recommend_related"))

    let paperTools = AgentProfile.paper().resolveTools(additions: ["search_reading_notes"])
    #expect(paperTools == ["read_paper", "search_reading_notes"])
    #expect(AgentToolGroup.risk(for: "search_library") == .readOnly)
    #expect(AgentToolGroup.risk(for: "propose_memory") == .memoryWrite)
    #expect(AgentToolGroup.risk(for: "prepare_delete_paper") == .confirmationGated)

    let firstBytes = AgentClient.toolPayloadBytes(for: paperTools)
    let cachedBytes = AgentClient.toolPayloadBytes(for: paperTools)
    #expect(firstBytes > 0)
    #expect(firstBytes == cachedBytes)

    let calls = [
        AgentToolCall(id: "c1", name: "search_library", arguments: #"{"query":"a"}"#),
        AgentToolCall(id: "c2", name: "search_reading_notes", arguments: #"{"query":"b"}"#),
    ]
    let results = try await AgentBatchDispatcher.dispatch(calls: calls, canRunConcurrently: true) { index, call in
        "\(index):\(call.id)"
    }
    #expect(results == ["0:c1", "1:c2"])
}

@Test func implicitFeedbackProfileLearnsBoundedPreferencesAndResetsCleanly() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ImplicitFeedbackStore(root: root)

    var profile = ImplicitFeedbackProfile()
    #expect(profile.lexicalWeightMultiplier == 1.0)
    #expect(profile.semanticWeightMultiplier == 1.0)
    #expect(profile.closeReadingFocusHint() == nil)

    for _ in 0..<4 { profile.recordDimension(.method, event: .edited) }
    for _ in 0..<4 { profile.recordDimension(.concept, event: .deleted) }
    for _ in 0..<8 { profile.recordRetrievalClick(matchedLexical: false, matchedSemantic: true) }

    #expect(profile.preferredDimensions() == [.method])
    #expect(profile.deprioritizedDimensions() == [.concept])
    let hint = try #require(profile.closeReadingFocusHint())
    #expect(hint.contains("方法"))
    #expect(hint.contains("概念"))
    #expect(profile.semanticWeightMultiplier > profile.lexicalWeightMultiplier)
    #expect((0.75...1.35).contains(profile.semanticWeightMultiplier))
    #expect((0.75...1.35).contains(profile.lexicalWeightMultiplier))

    let a = UUID()
    let b = UUID()
    let fused = SemanticPassageIndex.fused(
        lexical: [a, b], semantic: [b, a],
        lexicalWeight: profile.lexicalWeightMultiplier,
        semanticWeight: profile.semanticWeightMultiplier)
    #expect(fused.first == b)

    await store.save(profile)
    #expect(await store.load() == profile)
    await store.reset()
    #expect(await store.load() == ImplicitFeedbackProfile())
}
