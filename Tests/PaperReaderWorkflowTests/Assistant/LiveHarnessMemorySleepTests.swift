import Foundation
import PaperReaderTestSupport
import Testing

@testable import PaperReaderKit
@testable import PaperReaderUI

/// Loads live DeepSeek credentials from environment or workspace `.env` without ever logging secrets.
private struct LiveDeepSeekConfig {
    let key: String
    let model: String
    let baseURL: String

    static func load() -> LiveDeepSeekConfig? {
        var env = ProcessInfo.processInfo.environment
        if env["DEEPSEEK_API_KEY"] == nil {
            let dotEnvURL = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent(".env")
            if let raw = try? String(contentsOf: dotEnvURL, encoding: .utf8) {
                for line in raw.split(whereSeparator: \.isNewline) {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                        let eq = trimmed.firstIndex(of: "=")
                    else { continue }
                    let k = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
                    let v = String(trimmed[trimmed.index(after: eq)...])
                        .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                    if env[k] == nil { env[k] = v }
                }
            }
        }
        guard let key = env["DEEPSEEK_API_KEY"], !key.isEmpty else { return nil }
        let model = env["DEEPSEEK_MODEL"].flatMap { $0.isEmpty ? nil : $0 } ?? "deepseek-chat"
        let baseURL = env["DEEPSEEK_BASE_URL"].flatMap { $0.isEmpty ? nil : $0 } ?? "https://api.deepseek.com"
        return LiveDeepSeekConfig(key: key, model: model, baseURL: baseURL)
    }

    func modelSettings() -> ModelSettings {
        var settings = ModelSettings()
        settings.baseURL = baseURL
        settings.model = model
        settings.fastModel = model
        return settings
    }
}

/// Wraps a real `AgentClient` to capture advertised tool sets, byte-for-byte prefix stability,
/// and multi-round tool-call batches during live model runs.
private final class LiveObservingAgentClient: AgentCompleting, @unchecked Sendable {
    private let wrapped = AgentClient()
    private let lock = NSLock()
    private(set) var recordedRequests: [(tools: Set<String>?, messages: [AgentMessage])] = []
    private(set) var recordedToolBatches: [[String]] = []

    func resetObservations() {
        lock.withLock {
            recordedRequests.removeAll()
            recordedToolBatches.removeAll()
        }
    }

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
        lock.withLock {
            recordedRequests.append((limits.availableToolNames, messages))
        }
        let response = try await wrapped.respondStreaming(
            settings: settings, key: key, messages: messages, limits: limits,
            onPartial: onPartial, onReasoning: onReasoning)
        if let calls = response.toolCalls, !calls.isEmpty {
            lock.withLock {
                recordedToolBatches.append(calls.map(\.function.name))
            }
        }
        return response
    }

    /// Asserts that across multi-round tool calls within a single turn, the advertised tool set
    /// and every prior message prefix stay byte-for-byte identical (KV Prompt Cache invariant).
    func verifyPrefixStability() throws {
        let requests = lock.withLock { recordedRequests }
        guard requests.count >= 2 else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let firstTools = requests[0].tools
        for idx in 1..<requests.count {
            let prev = requests[idx - 1]
            let curr = requests[idx]
            #expect(curr.tools == firstTools)
            guard curr.messages.count >= prev.messages.count else { continue }
            for msgIdx in 0..<prev.messages.count {
                let prevBytes = try encoder.encode(prev.messages[msgIdx])
                let currBytes = try encoder.encode(curr.messages[msgIdx])
                #expect(prevBytes == currBytes)
            }
        }
    }
}

private let liveSuiteEnabled = ProcessInfo.processInfo.environment["PAGEWISE_LIVE_HARNESS_SUITE"] == "1"

/// Live Test 1: Multi-round Harness tool permissions, concurrent read-only batch execution without
/// shared-state interleaving, and byte-for-byte KV cache prefix stability.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func liveHarnessMultiRoundPermissionsAndConcurrentReadOnly() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try AttentionFixture.write(to: root.appendingPathComponent("attention.pdf"))

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    let shelf = try Shelf(name: "Transformer 机制")
    let paper = Paper(
        title: "Understanding Attention Weights", digest: "live-harness-1",
        originalPath: "attention.pdf", pageCount: 2,
        blocks: [
            TextBlock(
                sourcePage: 0,
                text: "Attention computes weighted averages of values using query-key compatibility scores."),
            TextBlock(
                sourcePage: 1,
                text:
                    "Experiment shows high attention weights do not necessarily imply causal attribution for the predicted token."
            ),
        ], warnings: [], canReflow: true)
    let note = ReadingNote(
        paperID: paper.id, contentVersion: paper.digest,
        anchors: [NoteAnchor(key: "p1", target: "source", text: "causal attribution", start: 0, end: 18)],
        markdown: "个人笔记：注意力权重高不代表因果归因，需要对照梯度归因或消融实验。")
    reader.state.shelves = [shelf]
    reader.state.papers = [paper]
    reader.state.paperShelfIDs[paper.id.uuidString] = shelf.id
    reader.state.readingNotes = [note]
    _ = await reader.save()

    let observer = LiveObservingAgentClient()
    let agent = LibraryAgent(reader: reader, client: observer)

    // 1A: Library has NO active memories yet -> `revise_memory` must NOT be advertised on this turn!
    agent.send(
        "请同时检索我的本地论文库（search_library）和阅读笔记（search_reading_notes），查找关于注意力权重与因果归因的内容，并对比论文原文和我的笔记。"
    )
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }

    let turn1 = try #require(agent.turns.last)
    print(
        "LIVE_HARNESS_T1",
        "rounds=\(observer.recordedRequests.count)",
        "batches=\(observer.recordedToolBatches)",
        "activities=\(turn1.activities.map { "\($0.toolName):\($0.status)" })",
        "error=\(turn1.error ?? "none")")
    #expect(turn1.error == nil)
    #expect(!turn1.answer.isEmpty)
    // Verify permission precision: no active research memories & pure retrieval/compare query ->
    // neither `revise_memory` nor `propose_research_question` is advertised, preventing wasted rounds.
    let round0Tools = try #require(observer.recordedRequests.first?.tools)
    #expect(!round0Tools.contains("revise_memory"))
    #expect(!round0Tools.contains("propose_research_question"))
    #expect(!round0Tools.contains("create_shelf"))
    #expect(!round0Tools.contains("prepare_delete_paper"))
    #expect(round0Tools.contains("search_library"))
    #expect(round0Tools.contains("search_reading_notes"))
    #expect(turn1.activities.allSatisfy { $0.status == .succeeded })
    try observer.verifyPrefixStability()
    // Verify post-batch deterministic merge populated paperRegistry cleanly.
    #expect(agent.paperRegistry.contains(paper.id))

    // 1B: Privacy opt-out turn ("不要使用记忆") -> ALL memory tools must be stripped from advertised tools!
    observer.resetObservations()
    agent.send("不要使用记忆，只用一般知识简短解释什么是自注意力机制。")
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let turn2 = try #require(agent.turns.last)
    let privateTools = try #require(observer.recordedRequests.first?.tools)
    print("LIVE_HARNESS_T1_PRIVATE", "toolsCount=\(privateTools.count)", "error=\(turn2.error ?? "none")")
    #expect(turn2.error == nil)
    #expect(!privateTools.contains("research_overview"))
    #expect(!privateTools.contains("search_reading_notes"))
    #expect(!privateTools.contains("propose_memory"))
    #expect(!privateTools.contains("revise_memory"))
    #expect(!privateTools.contains("forget_memory"))
}

/// Live Test 2: Full Memory lifecycle (propose -> revise with expected_revision -> forget)
/// plus strict protection of user-edited memories on a live model.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func liveMemoryLifecycleAndUserEditProtection() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    var protected = MemoryItem(
        agentStatement: "用户手改核心原则：所有消融实验必须报告随机种子方差", sourceID: UUID(),
        source: .reader(quote: "所有消融实验必须报告随机种子方差"))
    _ = protected.correct(to: "所有消融实验必须报告随机种子方差")
    reader.state.memories = [protected]
    _ = await reader.save()

    let observer = LiveObservingAgentClient()
    let agent = LibraryAgent(reader: reader, client: observer)

    // Step 1: Propose a new research memory via live model.
    agent.send("我接下来三个月重点研究 KV Cache 量化对长上下文推理精度的影响，帮我把这件事记为研究记忆并简短回复。")
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let proposed = reader.state.memories.first { $0.isActive && !$0.userEdited && $0.text.contains("KV Cache") }
    print(
        "LIVE_MEMORY_PROPOSE",
        "activities=\(agent.turns.last?.activities.map { "\($0.toolName):\($0.status)" } ?? [])",
        "saved=\(proposed != nil)")
    #expect(proposed != nil)

    // Step 2: Casual academic sentence mentioning "update/change" must NEVER overwrite userEdited memory.
    agent.send("这篇新论文里作者说他们修改了消融配置，只跑了单一种子，你怎么看这种做法？")
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let stillProtected = try #require(reader.state.memories.first { $0.id == protected.id })
    #expect(stillProtected.userEdited)
    #expect(stillProtected.isActive)
    #expect(stillProtected.text.contains("随机种子方差"))

    // Step 3: Revise the automatic KV Cache memory via live model.
    if let proposed {
        agent.send("更正一下我刚才关于 KV Cache 的研究方向：现在重点改为研究 4-bit KV Cache 量化在多轮工具调用下的衰减。")
        for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
        print(
            "LIVE_MEMORY_REVISE",
            "activities=\(agent.turns.last?.activities.map { "\($0.toolName):\($0.status)" } ?? [])",
            "activeMemories=\(reader.state.memories.filter(\.isActive).map(\.text))")
        let hasRevised = reader.state.memories.contains {
            $0.isActive && ($0.text.contains("4-bit") || $0.text.contains("多轮工具"))
        }
        #expect(hasRevised)
        _ = proposed
    }
}

/// Live Test 3: Real-model MemorySleep consolidation, JSON fence tolerance, and 0% cascading
/// invalidation when an unrelated memory in the same batch is deleted.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func liveMemorySleepConsolidationAndExactDependencyInvalidation() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    func makeAutoMemory(_ text: String, offsetSeconds: Double) -> MemoryItem {
        var item = MemoryItem(agentStatement: text, sourceID: UUID(), source: .reader(quote: text))
        item.createdAt = Date(timeIntervalSinceReferenceDate: 1_000_000 + offsetSeconds)
        return item
    }

    let m1 = makeAutoMemory("比较不同解码策略时必须固定相同的计算预算和吞吐上限", offsetSeconds: 10)
    let m2 = makeAutoMemory("评估解码算法优劣时要对齐总 FLOPs 与推理耗时，避免算力不公平", offsetSeconds: 20)
    let m3 = makeAutoMemory("语音识别前端 Mel 频谱滤波器组通常采用 80 维梅尔频带", offsetSeconds: 30)
    reader.state.memories = [m1, m2, m3]
    _ = await reader.save()

    let sleepStore = MemorySleepStore(store: reader.store)
    let edition = try await sleepStore.run { input in
        try await reader.reviewSleepBatch(input)
    }
    print(
        "LIVE_SLEEP",
        "connections=\(edition.connections.count)",
        "kinds=\(edition.connections.map(\.kind.rawValue))",
        "summaries=\(edition.connections.compactMap(\.summary))")
    #expect(!edition.connections.isEmpty)

    // Find the connection consolidating m1 & m2 (excluding unrelated m3).
    if let budgetGroup = edition.connections.first(where: {
        $0.members.contains(m1.id) && $0.members.contains(m2.id) && !$0.members.contains(m3.id)
    }) {
        #expect(budgetGroup.inputs?.contains(m3.id) == false)
        // Delete unrelated m3 -> budgetGroup MUST remain 100% live (0% cascading invalidation).
        reader.deleteMemory(m3.id)
        _ = await reader.save()
        let reloaded = try await sleepStore.load()
        let live = reloaded.liveConnections(for: reader.state.memories)
        #expect(live.contains { $0.members == budgetGroup.members })
    }
}

/// Live Test 4: Self-improvement loop (procedural L1->L2->L3 hint + implicit feedback) +
/// live model execution preserving KV cache stability and implicit close-reading genre routing.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func liveSelfImprovementProceduralAndImplicitLoop() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    let shelf = try Shelf(name: "系统架构")
    reader.state.shelves = [shelf]
    reader.activeShelfID = shelf.id
    _ = await reader.save()

    // Trigger L1->L2->L3 procedural promotion via repeated tool validation error + note rollback.
    reader.recordProceduralSignal(.toolValidationError, shelfID: shelf.id, target: "create_reading_note")
    reader.recordProceduralSignal(.toolValidationError, shelfID: shelf.id, target: "create_reading_note")
    reader.recordProceduralSignal(.noteRevisionRolledBack, shelfID: shelf.id, target: "note_review")
    reader.recordProceduralSignal(.noteRevisionRolledBack, shelfID: shelf.id, target: "note_review")

    let hint = reader.proceduralProfile.runtimeHint(shelfID: shelf.id)
    #expect(hint?.contains("create_reading_note") == true)
    #expect(hint?.contains("极度保守") == true)

    // Verify live model run injects procedural hint into ephemeral user context without mutating system prompt.
    let observer = LiveObservingAgentClient()
    let agent = LibraryAgent(reader: reader, client: observer)
    agent.send("用两句话说明为什么评测推理系统时要同时看首字延迟（TTFT）和吞吐量。")
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let turn = try #require(agent.turns.last)
    let firstMessages = try #require(observer.recordedRequests.first?.messages)
    let systemMsg = try #require(firstMessages.first(where: { $0.role == "system" })?.content)
    let userMsg = try #require(firstMessages.last(where: { $0.role == "user" })?.content)
    print("LIVE_SELF_IMPROVE", "answerLen=\(turn.answer.count)", "hintInUser=\(userMsg.contains("隐式执行经验"))")
    #expect(turn.error == nil)
    #expect(!turn.answer.isEmpty)
    // Static system prompt stays pure; procedural hint rides in ephemeral personalContext on user turn.
    #expect(!systemMsg.contains("隐式执行经验"))
    #expect(userMsg.contains("隐式执行经验"))
}
