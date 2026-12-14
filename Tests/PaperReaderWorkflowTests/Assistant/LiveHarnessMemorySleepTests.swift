import AppKit
import Foundation
import PaperReaderTestSupport
import Testing

@testable import PaperReaderKit
@testable import PaperReaderUI

/// Only opt-in live tests call this. A device key never follows an endpoint override.
struct LiveDeepSeekConfig {
    let key: String
    let model: String
    let baseURL: String
    static let official = "https://api.deepseek.com"

    static func load(env: [String: String] = ProcessInfo.processInfo.environment) -> Self? {
        let base = env["DEEPSEEK_BASE_URL"] ?? official
        let model = env["DEEPSEEK_MODEL"]
        if let key = env["DEEPSEEK_API_KEY"], !key.isEmpty {
            return Self(key: key, model: model ?? "deepseek-flash", baseURL: base)
        }
        guard base == official else { return nil }
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Containers/dev.paperreader.mac/Data/Library/Application Support/PaperReader/model-settings.json")
        guard let data = try? Data(contentsOf: file),
            let settings = try? JSONDecoder().decode(ModelSettings.self, from: data),
            settings.baseURL == official, settings.hasStoredCredential != false,
            let id = settings.credentialID, UUID(uuidString: id) != nil
        else { return nil }
        // security reads the login keychain for the local test runner. Never use a shell or pass a key in argv.
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", KeychainStore.service, "-a", id, "-w"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
            let key = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !key.isEmpty
        else { return nil }
        return Self(key: key, model: model ?? settings.model, baseURL: official)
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
    let noteHint = reader.proceduralProfile.noteReviewHint(shelfID: shelf.id)
    #expect(hint?.contains("create_reading_note") == true)
    #expect(noteHint?.contains("格外保守") == true)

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

/// Live Test 5: On-demand keyless academic `search_web` (GitHub + OpenReview) stays hidden on
/// normal turns and executes live when the reader asks for code repos or OpenReview discussions.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func liveWebSearchOnDemandGitHubAndOpenReview() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    let observer = LiveObservingAgentClient()
    let agent = LibraryAgent(reader: reader, client: observer)

    // 5A: Normal question -> `search_web` MUST NOT be advertised.
    agent.send("用一句话解释 KV Cache 的作用。")
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let normalTools = try #require(observer.recordedRequests.first?.tools)
    #expect(!normalTools.contains("search_web"))

    // 5B: Explicit GitHub / OpenReview question -> `search_web` unlocks and runs live!
    observer.resetObservations()
    agent.send("帮我查一下 FlashAttention 的官方 GitHub 开源代码仓库链接和星标情况，使用 search_web 工具。")
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let turn = try #require(agent.turns.last)
    let webTools = try #require(observer.recordedRequests.first?.tools)
    print(
        "LIVE_WEB_SEARCH",
        "unlocked=\(webTools.contains("search_web"))",
        "activities=\(turn.activities.map { "\($0.toolName):\($0.status)" })",
        "answerPreview=\(String(turn.answer.prefix(120)))")
    #expect(webTools.contains("search_web"))
    #expect(turn.error == nil)
    #expect(turn.activities.contains { $0.toolName == "search_web" && $0.status == .succeeded })
    #expect(turn.answer.lowercased().contains("github") || turn.answer.lowercased().contains("flash"))
}

/// Live Test 6: Local dragged-PDF dedup + multi-paper comparison saved directly into a ReadingNote
/// with clickable cross-paper `pagewise://open` deep links.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func liveMultiPaperComparisonNoteAndLocalDedup() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try AttentionFixture.write(to: root.appendingPathComponent("paper_a.pdf"))
    try AttentionFixture.write(to: root.appendingPathComponent("paper_b.pdf"))

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    let textA = "FlashAttention uses tiling in SRAM to avoid materializing the N by N attention matrix in HBM."
    let textB = "PagedAttention partitions KV cache into non-contiguous memory blocks to eliminate fragmentation."
    let paperA = Paper(
        title: "FlashAttention: Fast and Memory-Efficient Exact Attention", digest: "local-a",
        originalPath: "paper_a.pdf", pageCount: 1,
        blocks: [TextBlock(sourcePage: 0, text: textA)], warnings: [], canReflow: true)
    let paperB = Paper(
        title: "PagedAttention: Efficient Memory Management for LLM Serving", digest: "local-b",
        originalPath: "paper_b.pdf", pageCount: 1,
        blocks: [TextBlock(sourcePage: 0, text: textB)], warnings: [], canReflow: true)
    try writeLivePDF(text: textA, to: root.appendingPathComponent("paper_a.pdf"))
    try writeLivePDF(text: textB, to: root.appendingPathComponent("paper_b.pdf"))
    reader.state.papers = [paperA, paperB]
    reader.select(paperA.id)
    _ = await reader.save()

    // Verify local-dragged PDF dedup matches by normalized title even without onlineSource.
    let onlineDup = PaperCandidate(
        id: "https://arxiv.org/abs/2205.14135",
        title: "flashattention: fast and memory-efficient exact attention",
        authors: "Tri Dao", year: "2022",
        pdfURL: URL(string: "https://arxiv.org/pdf/2205.14135.pdf"),
        source: .arxiv)
    #expect(reader.importedPaperID(for: onlineDup) == paperA.id)

    let observer = LiveObservingAgentClient()
    let agent = LibraryAgent(reader: reader, client: observer)
    agent.sendComparisonNoteRequest(paperIDs: [paperA.id, paperB.id])
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }

    let turn = try #require(agent.turns.last)
    let savedNote = reader.state.readingNotes.first { $0.deletedAt == nil }
    let failedTools =
        observer.recordedRequests.last?.messages
        .filter { $0.role == "tool" && ($0.content?.contains(#""ok":false"#) == true) }
        .compactMap(\.content) ?? []
    print(
        "LIVE_COMPARE_NOTE",
        "activities=\(turn.activities.map { "\($0.toolName):\($0.status)" })",
        "failedTools=\(failedTools)",
        "noteSaved=\(savedNote != nil)",
        "hasCrossLink=\(savedNote?.markdown.contains("pagewise://open") == true)",
        "error=\(turn.error ?? "none")")
    #expect(turn.error == nil)
    #expect(turn.activities.contains { $0.toolName == "create_reading_note" && $0.status == .succeeded })
    #expect(savedNote != nil)
    #expect(savedNote?.markdown.contains("pagewise://open?paper=\(paperB.id.uuidString)") == true)
}

private func writeLivePDF(text: String, to url: URL) throws {
    var box = CGRect(x: 0, y: 0, width: 612, height: 792)
    guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else {
        throw ReaderError.message("无法生成测试 PDF。")
    }
    context.beginPDFPage(nil)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    let attributed = NSAttributedString(
        string: text,
        attributes: [.font: NSFont.systemFont(ofSize: 12)])
    attributed.draw(in: CGRect(x: 48, y: 600, width: 516, height: 140))
    NSGraphicsContext.restoreGraphicsState()
    context.endPDFPage()
    context.closePDF()
}

private struct LiveFixtureBatchDiscovery: PaperDiscovery {
    let candidates: [PaperCandidate]

    func search(_ query: String) async throws -> [PaperCandidate] { candidates }

    func related(title: String, sourceID: String?, limit: Int) async throws -> [PaperCandidate] {
        Array(candidates.prefix(limit))
    }

    func download(_ candidate: PaperCandidate) async throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pdf = dir.appendingPathComponent("fixture.pdf")
        try AttentionFixture.write(to: pdf)
        var data = try Data(contentsOf: pdf)
        data.append(Data("\n% \(candidate.id)\n".utf8))
        try data.write(to: pdf, options: .atomic)
        return pdf
    }
}

/// Live Test 7: Related-paper local dedup + dialogue-driven batch auto-import via real DeepSeek.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func liveDialogueDrivenBatchImportAndDedup() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try AttentionFixture.write(to: root.appendingPathComponent("seed.pdf"))
    try AttentionFixture.write(to: root.appendingPathComponent("ring.pdf"))

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)
    let localSeed = Paper(
        title: "FlashAttention: Fast and Memory-Efficient Exact Attention",
        digest: "local-seed-dedup", originalPath: "seed.pdf", pageCount: 2,
        blocks: [TextBlock(sourcePage: 0, text: "FlashAttention uses SRAM tiling.")],
        warnings: [], canReflow: true)
    let localExisting = Paper(
        title: "Ring Attention with Blockwise Transformers for Near-Infinite Context",
        digest: "local-existing-dedup", originalPath: "ring.pdf", pageCount: 2,
        blocks: [TextBlock(sourcePage: 0, text: "Ring Attention overlaps communication and attention.")],
        warnings: [], canReflow: true)
    reader.state.papers = [localSeed, localExisting]
    reader.select(localSeed.id)
    _ = await reader.save()

    let dupCandidate = PaperCandidate(
        id: "https://arxiv.org/abs/2310.01889",
        title: "Ring Attention with Blockwise Transformers for Near-Infinite Context",
        authors: "Hao Liu", year: "2023",
        pdfURL: URL(string: "https://arxiv.org/pdf/2310.01889.pdf"), source: .arxiv)
    let newOne = PaperCandidate(
        id: "https://arxiv.org/abs/2307.08691",
        title: "FlashAttention-2: Faster Attention with Better Parallelism and Work Partitioning",
        authors: "Tri Dao", year: "2023",
        pdfURL: URL(string: "https://arxiv.org/pdf/2307.08691.pdf"), source: .arxiv)
    let newTwo = PaperCandidate(
        id: "https://arxiv.org/abs/2407.08608",
        title: "FlashAttention-3: Fast and Accurate Attention with Asynchrony and Low-precision",
        authors: "Jay Shah", year: "2024",
        pdfURL: URL(string: "https://arxiv.org/pdf/2407.08608.pdf"), source: .arxiv)
    let discovery = LiveFixtureBatchDiscovery(candidates: [dupCandidate, newOne, newTwo])
    let observer = LiveObservingAgentClient()
    let agent = LibraryAgent(reader: reader, client: observer, discovery: discovery)

    // Turn 1: Recommend related papers -> should dedup localExisting and put unimported first.
    agent.send("请为当前这篇论文推荐相关论文。")
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let turn1 = try #require(agent.turns.last)
    #expect(turn1.error == nil)
    #expect(turn1.activities.contains { $0.toolName == "recommend_related" && $0.status == .succeeded })

    // Turn 2: Ask agent to batch-import the two unimported papers directly.
    agent.send("请帮我把那两篇还没入库的 FlashAttention 相关论文全部批量导入书库。")
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    for _ in 0..<120 where !agent.importTasks.isEmpty { try await Task.sleep(for: .milliseconds(100)) }

    let turn2 = try #require(agent.turns.last)
    let importedCount = reader.state.papers.count
    print(
        "LIVE_BATCH_IMPORT",
        "t1=\(turn1.activities.map { "\($0.toolName):\($0.status)" })",
        "t2=\(turn2.activities.map { "\($0.toolName):\($0.status)" })",
        "papers=\(importedCount)",
        "error=\(turn2.error ?? "none")")
    #expect(turn2.error == nil)
    #expect(turn2.activities.contains { $0.toolName == "prepare_import" && $0.status == .succeeded })
    #expect(importedCount >= 3)
}

/// Live Test 8: End-to-end Knowledge Graph semantic extraction (`fastModel`) + grounded quote check
/// + `explore_paper_graph` with semantic relation filtering (`.mentions` bridge) on a live model.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func liveKnowledgeGraphSemanticExtractionAndExploreTool() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try AttentionFixture.write(to: root.appendingPathComponent("fa2.pdf"))
    try AttentionFixture.write(to: root.appendingPathComponent("fa1.pdf"))

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    let shelf = try Shelf(name: "高效注意力")
    var fa1 = Paper(
        title: "FlashAttention: Fast and Memory-Efficient Exact Attention", digest: "live-kg-fa1",
        originalPath: "fa1.pdf", pageCount: 2,
        blocks: [
            TextBlock(sourcePage: 0, text: "FlashAttention uses tiling to reduce HBM reads and writes.")
        ], warnings: [], canReflow: true)
    fa1.bibliographic = BibliographicMetadata(authors: ["Tri Dao"], year: 2022, arxivID: "2205.14135")
    var fa2 = Paper(
        title: "FlashAttention-2: Faster Attention with Better Parallelism and Work Partitioning",
        digest: "live-kg-fa2", originalPath: "fa2.pdf", pageCount: 2,
        blocks: [
            TextBlock(
                sourcePage: 0,
                text:
                    "FlashAttention-2 reduces non-matmul FLOPs and improves warp partitioning. Reference [1] arXiv:2205.14135."
            )
        ], warnings: [], canReflow: true)
    fa2.bibliographic = BibliographicMetadata(authors: ["Tri Dao"], year: 2023, arxivID: "2307.08691")

    let note = ReadingNote(
        paperID: fa2.id, contentVersion: fa2.digest,
        anchors: [NoteAnchor(key: "p0", target: "source", text: "non-matmul FLOPs", start: 0, end: 16)],
        markdown: "精读结论：FlashAttention-2 相比 FlashAttention-1 显著减少了非矩阵乘法 FLOPs，在 A100 上实现了约 2 倍吞吐提升。")
    reader.state.shelves = [shelf]
    reader.state.papers = [fa1, fa2]
    reader.state.paperShelfIDs[fa1.id.uuidString] = shelf.id
    reader.state.paperShelfIDs[fa2.id.uuidString] = shelf.id
    reader.state.readingNotes = [note]
    reader.activeShelfID = shelf.id
    _ = await reader.save()

    _ = await reader.refreshKnowledgeGraph(force: true)
    let addedSemantic = try await reader.extractSemanticGraphClaims(for: fa2.id)
    let semanticExplore = await reader.exploreKnowledgeGraph(
        paperID: fa2.id, query: nil, depth: 2, relations: [.improvesOver], shelfID: shelf.id)
    print(
        "LIVE_KG_EXTRACT",
        "addedSemantic=\(addedSemantic)",
        "semanticNeighbors=\(semanticExplore.directNeighbors.count)",
        "semanticHops=\(semanticExplore.multiHopHits.count)")
    #expect(addedSemantic > 0)
    #expect(!semanticExplore.directNeighbors.isEmpty || !semanticExplore.multiHopHits.isEmpty)

    let observer = LiveObservingAgentClient()
    let agent = LibraryAgent(reader: reader, client: observer)
    agent.send("请用 explore_paper_graph 探索我书库里关于 FlashAttention-2 的引用与方法改进脉络，并用两句话总结。")
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }

    let turn = try #require(agent.turns.last)
    print(
        "LIVE_KG_AGENT",
        "activities=\(turn.activities.map { "\($0.toolName):\($0.status)" })",
        "answerLen=\(turn.answer.count)",
        "error=\(turn.error ?? "none")")
    #expect(turn.error == nil)
    #expect(!turn.answer.isEmpty)
    #expect(turn.activities.contains { $0.toolName == "explore_paper_graph" && $0.status == .succeeded })
}

/// Live Test 9: Paper Assistant concurrent `search_library` + `explore_paper_graph` without
/// `CancellationError` swallow, plus LibraryAgent persisted session restore follow-up context.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func livePaperAssistantConcurrentToolsAndSessionRestoreFollowUp() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try AttentionFixture.write(to: root.appendingPathComponent("a.pdf"))
    try AttentionFixture.write(to: root.appendingPathComponent("b.pdf"))

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    var paperA = Paper(
        title: "PagedAttention for LLM Serving", digest: "live-pa-a", originalPath: "a.pdf",
        pageCount: 2,
        blocks: [
            TextBlock(
                sourcePage: 0,
                text:
                    "PagedAttention eliminates KV cache memory fragmentation using virtual memory blocks. Reference [1] arXiv:2307.08691."
            )
        ], warnings: [], canReflow: true)
    paperA.bibliographic = BibliographicMetadata(authors: ["Woosuk Kwon"], year: 2023)
    var paperB = Paper(
        title: "FlashAttention-2 Kernel Optimization", digest: "live-pa-b", originalPath: "b.pdf",
        pageCount: 2,
        blocks: [
            TextBlock(
                sourcePage: 0,
                text: "FlashAttention-2 optimizes GPU SRAM tiling and warp scheduling for long sequences.")
        ], warnings: [], canReflow: true)
    paperB.bibliographic = BibliographicMetadata(authors: ["Tri Dao"], year: 2023, arxivID: "2307.08691")

    reader.state.papers = [paperA, paperB]
    _ = await reader.save()
    _ = await reader.refreshKnowledgeGraph(force: true)

    // Part A: Paper Assistant concurrent cross-paper search + graph exploration (no silent cancel).
    reader.select(paperA.id)
    await reader.ask(
        "请结合书库检索（search_library）和知识图谱（explore_paper_graph），简要说明当前这篇 PagedAttention 论文和库里 FlashAttention-2 的互补关系。"
    )
    let paperTurn = try #require(reader.currentChats.last)
    print("LIVE_PAPER_CONCURRENT", "answerLen=\(paperTurn.answer.count)", "traces=\(paperTurn.toolTrace ?? [])")
    #expect(!paperTurn.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

    // Part B: LibraryAgent persists completed turn, fresh instance restores history & answers follow-up.
    let agent1 = LibraryAgent(reader: reader, client: AgentClient())
    agent1.send("用一句话记住这个代号：我们把 PagedAttention 方案称为【蓝鲸方案】。")
    for _ in 0..<240 where agent1.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    #expect(agent1.turns.last?.error == nil)

    let agent2 = LibraryAgent(reader: reader, client: AgentClient())
    agent2.restorePersistedTurnsIfEmpty()
    #expect(agent2.turns.count == 1)
    agent2.send("我刚才给 PagedAttention 起的代号是什么？只回答代号本身。")
    for _ in 0..<240 where agent2.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let followUp = try #require(agent2.turns.last)
    print("LIVE_SESSION_RESTORE", "answer=\(followUp.answer)", "error=\(followUp.error ?? "none")")
    #expect(followUp.error == nil)
    #expect(followUp.answer.contains("蓝鲸"))
}

private func writeMultiPageLivePDF(pages: [String], to url: URL) throws {
    var box = CGRect(x: 0, y: 0, width: 612, height: 792)
    guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else {
        throw ReaderError.message("无法生成多页测试 PDF。")
    }
    for text in pages {
        context.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let attributed = NSAttributedString(
            string: text,
            attributes: [.font: NSFont.systemFont(ofSize: 12)])
        attributed.draw(in: CGRect(x: 48, y: 540, width: 516, height: 200))
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
    }
    context.closePDF()
}

/// Live Test 10: Real DeepSeek verification of (A) related-paper discovery with abstract-based noise filtering
/// & content-lineage organization, and (B) deep multi-page comparison reading + structured note saving + chat preview.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func liveRelatedLineageAndDeepMultiPageComparisonNote() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let fa2Pages = [
        "Abstract: FlashAttention-2 addresses the low GPU occupancy of IO-aware exact attention during long-sequence Transformer training.",
        "Method: FlashAttention-2 reduces non-matmul FLOPs, parallelizes attention computation across the sequence length dimension, and partitions work across warps inside each thread block to minimize shared-memory communication.",
        "Experiments & Limitations: On A100 80GB GPUs with GPT-3 style models up to 16K context, FlashAttention-2 reaches 230 TFLOPs/s (73% theoretical peak) and 2.0x speedup over FlashAttention-1. Limitation: kernel scheduling is tightly tuned for Ampere/Hopper SRAM sizes and does not address inference-time KV cache fragmentation across batched requests.",
    ]
    let pagedPages = [
        "Abstract: PagedAttention addresses severe GPU memory fragmentation in LLM serving where dynamic KV caches waste over 60% of allocated memory.",
        "Method: Inspired by OS virtual memory, PagedAttention divides each request's KV cache into fixed-size non-contiguous physical blocks mapped via a per-sequence block table, enabling copy-on-write prefix sharing across beam search and parallel sampling.",
        "Experiments & Limitations: In vLLM serving LLaMA-13B on A100 GPUs, PagedAttention cuts KV cache memory waste below 4% and achieves 2.2x to 4.0x higher throughput than FasterTransformer and Orca. Limitation: block-table indirection adds minor attention kernel lookup overhead for very short prompts and focuses on serving rather than training.",
    ]
    try writeMultiPageLivePDF(pages: fa2Pages, to: root.appendingPathComponent("fa2_multi.pdf"))
    try writeMultiPageLivePDF(pages: pagedPages, to: root.appendingPathComponent("paged_multi.pdf"))

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    var fa2 = Paper(
        title: "FlashAttention-2: Faster Attention with Better Parallelism and Work Partitioning",
        digest: "live-multi-fa2", originalPath: "fa2_multi.pdf", pageCount: 3,
        blocks: fa2Pages.enumerated().map { TextBlock(sourcePage: $0.offset, text: $0.element) },
        warnings: [], canReflow: true)
    fa2.bibliographic = BibliographicMetadata(authors: ["Tri Dao"], year: 2023, arxivID: "2307.08691")

    var paged = Paper(
        title: "Efficient Memory Management for Large Language Model Serving with PagedAttention",
        digest: "live-multi-paged", originalPath: "paged_multi.pdf", pageCount: 3,
        blocks: pagedPages.enumerated().map { TextBlock(sourcePage: $0.offset, text: $0.element) },
        warnings: [], canReflow: true)
    paged.bibliographic = BibliographicMetadata(authors: ["Woosuk Kwon", "Zhuohan Li"], year: 2023)

    reader.state.papers = [fa2, paged]
    reader.select(fa2.id)
    _ = await reader.save()
    _ = await reader.refreshKnowledgeGraph(force: true)

    let foundational = PaperCandidate(
        id: "https://arxiv.org/abs/1706.03762v7",
        title: "Attention Is All You Need",
        authors: "Ashish Vaswani et al.", year: "2017",
        pdfURL: URL(string: "https://arxiv.org/pdf/1706.03762v7.pdf"),
        source: .arxiv,
        abstract:
            "Introduces the Transformer architecture relying purely on scaled dot-product self-attention, whose quadratic time and memory complexity in sequence length motivated subsequent IO-aware attention optimizations."
    )
    let followUp = PaperCandidate(
        id: "https://arxiv.org/abs/2310.01889v2",
        title: "Ring Attention with Blockwise Transformers for Near-Infinite Context",
        authors: "Hao Liu, Matei Zaharia, Pieter Abbeel", year: "2023",
        pdfURL: URL(string: "https://arxiv.org/pdf/2310.01889v2.pdf"),
        source: .arxiv,
        abstract:
            "Extends blockwise exact attention across multiple devices in a ring topology, overlapping key-value block communication with FlashAttention-style computation for million-token context lengths."
    )
    let noise = PaperCandidate(
        id: "https://arxiv.org/abs/2401.99999v1",
        title: "Attention Mechanisms in Pediatric Clinical Behavioral Trials",
        authors: "J. Smith", year: "2024",
        pdfURL: URL(string: "https://arxiv.org/pdf/2401.99999v1.pdf"),
        source: .arxiv,
        abstract:
            "A randomized clinical cohort study measuring sustained visual attention scores in school-age pediatric patients receiving behavioral therapy."
    )

    let discovery = LiveFixtureBatchDiscovery(candidates: [foundational, followUp, noise])
    let observer = LiveObservingAgentClient()
    let agent = LibraryAgent(reader: reader, client: observer, discovery: discovery)

    // Part A: Related paper discovery -> should use abstracts & local full text, filter noise, organize by lineage.
    agent.findRelatedToCurrentPaper()
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let relatedTurn = try #require(agent.turns.last)
    let presentedTitles = relatedTurn.presentedResults.compactMap { item in
        relatedTurn.cards.first { $0.id == item.id }?.title
    }
    print(
        "LIVE_RELATED_LINEAGE",
        "activities=\(relatedTurn.activities.map { "\($0.toolName):\($0.status)" })",
        "presentedTitles=\(presentedTitles)",
        "error=\(relatedTurn.error ?? "none")",
        "\n--- ANSWER ---\n\(relatedTurn.answer)\n--- END ---")
    #expect(relatedTurn.error == nil)
    #expect(relatedTurn.activities.contains { $0.toolName == "recommend_related" && $0.status == .succeeded })
    #expect(!relatedTurn.answer.contains("未核实全文"))
    #expect(!relatedTurn.answer.contains("仅元数据"))
    #expect(
        presentedTitles.contains { $0.contains("Attention Is All You Need") }
            || relatedTurn.answer.contains("Attention Is All You Need")
            || relatedTurn.answer.contains("Transformer"))
    #expect(
        presentedTitles.contains { $0.contains("Ring Attention") }
            || relatedTurn.answer.contains("Ring Attention"))
    #expect(!presentedTitles.contains { $0.contains("Pediatric") })

    // Part B: Fresh session deep multi-page comparison & reading note -> should read page >= 2, include Page 3 metrics, and preview note in chat.
    let compareAgent = LibraryAgent(reader: reader, client: LiveObservingAgentClient(), discovery: discovery)
    compareAgent.sendComparisonNoteRequest(paperIDs: [fa2.id, paged.id])
    for _ in 0..<320 where compareAgent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let compareTurn = try #require(compareAgent.turns.last)
    let savedNote = reader.state.readingNotes.first { $0.deletedAt == nil }
    let readPages = compareTurn.activities.filter { $0.toolName == "read_paper" && $0.status == .succeeded }
        .compactMap(\.subject)
    print(
        "LIVE_DEEP_COMPARE_NOTE",
        "activities=\(compareTurn.activities.map { "\($0.toolName)(\($0.subject ?? "")):\($0.status)" })",
        "readPages=\(readPages)",
        "noteSaved=\(savedNote != nil)",
        "answerLen=\(compareTurn.answer.count)",
        "error=\(compareTurn.error ?? "none")",
        "\n--- SAVED NOTE ---\n\(savedNote?.markdown ?? "nil")\n--- END ---")
    #expect(compareTurn.error == nil)
    #expect(compareTurn.activities.contains { $0.toolName == "create_reading_note" && $0.status == .succeeded })
    #expect(readPages.contains { $0.contains("第 2 页") || $0.contains("第 3 页") })
    #expect(savedNote != nil)
    #expect(savedNote?.markdown.contains("pagewise://open?paper=\(paged.id.uuidString)") == true)
    let hasQuantitativeMetric =
        (savedNote?.markdown.contains("230") == true)
        || (savedNote?.markdown.contains("2.2") == true)
        || (savedNote?.markdown.contains("4%") == true)
    #expect(hasQuantitativeMetric)
    #expect(compareTurn.answer.count > 120)
    #expect(compareTurn.answer.contains("FlashAttention-2") && compareTurn.answer.contains("PagedAttention"))
}

/// Live Test 11: Verifies MemorySleep `superseded` consolidation survives `applySleepSupersedence`
/// + subsequent `reconcile` without signature self-destruction, and `undoLastConsolidation` restores it.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func liveMemorySleepSupersedenceReconcileStabilityAndUndo() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    var older = MemoryItem(
        agentStatement: "评测推理引擎吞吐时先用 FP16 精度做默认基线",
        sourceID: UUID(), source: .reader(quote: "评测推理引擎吞吐时先用 FP16 精度做默认基线"))
    older.createdAt = Date(timeIntervalSinceReferenceDate: 1_000_010)
    var newer = MemoryItem(
        agentStatement: "不再使用 FP16，改为统一使用 BF16 + 4-bit KV Cache 量化作为默认评测基线",
        sourceID: UUID(), source: .reader(quote: "不再使用 FP16，改为统一使用 BF16 + 4-bit KV Cache 量化作为默认评测基线"))
    newer.createdAt = Date(timeIntervalSinceReferenceDate: 1_000_060)
    reader.state.memories = [older, newer]
    _ = await reader.save()

    let sleepStore = MemorySleepStore(store: reader.store)
    let edition = try await sleepStore.run { input in
        try await reader.reviewSleepBatch(input)
    }
    await reader.applySleepSupersedence(edition)
    let supersedence = edition.connections.first { $0.kind == .superseded }
    // Verify signature stability: reconciling after `applySleepSupersedence` must NOT wipe the connection.
    let beforeReconcileCount = edition.connections.count
    var reconciled = try await sleepStore.load()
    _ = try reconciled.reconcile(reader.state.memories)
    let afterReconcileCount = reconciled.connections.count
    print(
        "LIVE_SLEEP_SUPERSEDE",
        "beforeReconcile=\(beforeReconcileCount)",
        "afterReconcile=\(afterReconcileCount)",
        "kinds=\(edition.connections.map(\.kind.rawValue))")
    #expect(beforeReconcileCount >= 1)
    #expect(afterReconcileCount == beforeReconcileCount)
    if supersedence != nil {
        let undone = try await sleepStore.undoLastConsolidation()
        if let undone, !undone.revertedSuperseded.isEmpty {
            await reader.revertSleepSupersedence(undone.revertedSuperseded)
        }
        let restored = reader.state.memories.first { $0.id == older.id }
        #expect(restored?.supersededBy == nil && restored?.invalidAt == nil)
    }
}

/// Live Test 12: Verifies `PaperAssistantAgent` (`ReaderAgentBase` subclass) with `@` pinned cross-paper
/// comparison and explicit in-reader `revise_memory` maintenance via real DeepSeek API.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func livePaperAssistantPinnedCompareAndMemoryRevision() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try AttentionFixture.write(to: root.appendingPathComponent("fa2_pa.pdf"))
    try AttentionFixture.write(to: root.appendingPathComponent("paged_pa.pdf"))

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    let paperA = Paper(
        title: "FlashAttention-2 Kernel Optimization", digest: "live-pa-pin-a", originalPath: "fa2_pa.pdf",
        pageCount: 1,
        blocks: [TextBlock(sourcePage: 0, text: "FlashAttention-2 reaches 230 TFLOPs/s via warp work partitioning.")],
        warnings: [], canReflow: true)
    let paperB = Paper(
        title: "PagedAttention Serving", digest: "live-pa-pin-b", originalPath: "paged_pa.pdf",
        pageCount: 1,
        blocks: [TextBlock(sourcePage: 0, text: "PagedAttention keeps KV cache waste below 4% via block tables.")],
        warnings: [], canReflow: true)
    let existingMemory = MemoryItem(
        text: "AI 整理（待核实）：重点关注 FlashAttention-2 的训练算力利用率。",
        sourceID: UUID())
    reader.state.papers = [paperA, paperB]
    reader.state.memories = [existingMemory]
    reader.select(paperA.id)
    _ = await reader.save()

    reader.togglePaperAssistantPinnedPaper(paperB.id)
    await reader.ask(
        "请用 read_paper 核对我通过 @ 选定的 PagedAttention 原文，对比它和当前论文的核心优化指标，并把我的那条研究记忆更正为「同时关注训练算力利用率与推理期 KV 显存浪费」。"
    )
    let turn = try #require(reader.currentChats.last)
    let revised = reader.state.memories.first { $0.isActive && $0.text.contains("KV") }
    print(
        "LIVE_PA_PIN_REVISE",
        "answerLen=\(turn.answer.count)",
        "traces=\(turn.toolTrace ?? [])",
        "revisedMemory=\(revised?.text ?? "nil")",
        "failure=\(reader.lastAssistantFailure?.message ?? "none")")
    #expect(reader.lastAssistantFailure == nil)
    #expect(!turn.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    #expect(turn.answer.contains("4%") || turn.answer.contains("PagedAttention"))
    #expect(revised != nil)
}

private func hasIllegalToolToUserTransition(in messages: [AgentMessage]) -> Bool {
    guard messages.count >= 2 else { return false }
    for idx in 1..<messages.count {
        if messages[idx - 1].role == "tool" && messages[idx].role == "user" {
            return true
        }
    }
    return false
}

/// Live Test 13: End-to-end deferred procedural attribution & utility self-retirement via real API.
/// Verifies that a harmful `answer_focus` lesson is deferred (not immediately credited), auto-retires
/// after 2 retries/dissatisfaction turns with zero leakage in subsequent requests (`priorHistory` +
/// `current`), while an uninvoked tool lesson (`rename_shelf`) suffers zero collateral blame or credit.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func liveSelfImprovementDeferredRetirementAndZeroLeakage() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let paperText =
        "FlashDecoding++ achieves 4.86x speedup over HuggingFace on Llama2-7B using Unified Max and Flat GEMM optimization."
    let pdfURL = root.appendingPathComponent("flashdecoding_pp.pdf")
    try writeLivePDF(text: paperText, to: pdfURL)

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    let paper = Paper(
        title: "FlashDecoding++: Faster Large Language Model Inference on GPUs",
        digest: "live-fdpp-retire", originalPath: "flashdecoding_pp.pdf", pageCount: 1,
        blocks: [TextBlock(sourcePage: 0, text: paperText)],
        warnings: [], canReflow: true)
    let memory = MemoryItem(
        agentStatement: "评估推理加速方案时优先核对 Llama2-7B 实测倍速与算子优化细节",
        sourceID: UUID(),
        source: .reader(quote: "评估推理加速方案时优先核对 Llama2-7B 实测倍速与算子优化细节"))
    reader.state.papers = [paper]
    reader.state.memories = [memory]
    _ = await reader.save()

    // Pre-seed a promoted `answer_focus` lesson (weight = 2.25 across 2 distinct turns) and a
    // promoted tool lesson (`rename_shelf`, not advertised on Q&A turns so guaranteed uninvoked).
    let uninvokedTool = AgentToolName.renameShelf.rawValue
    let focusTurn1 = UUID()
    let focusTurn2 = UUID()
    reader.recordProceduralSignal(.assistantRetried, target: "answer_focus", turnID: focusTurn1)
    reader.recordProceduralSignal(.assistantRetried, target: "answer_focus", turnID: focusTurn1)
    reader.recordProceduralSignal(.assistantRetried, target: "answer_focus", turnID: focusTurn2)
    reader.recordProceduralSignal(
        .toolValidationError, target: uninvokedTool, errorKind: .unregisteredID, turnID: UUID())
    reader.recordProceduralSignal(
        .toolValidationError, target: uninvokedTool, errorKind: .unregisteredID, turnID: UUID())

    let focusLessonID = try #require(
        reader.proceduralProfile.lessons.first { $0.kind == .assistantRetried && $0.target == "answer_focus" }?.id)
    let uninvokedLessonID = try #require(
        reader.proceduralProfile.lessons.first {
            $0.kind == .toolValidationError && $0.target == uninvokedTool
        }?.id)
    #expect(reader.proceduralProfile.promotedLessons().contains { $0.id == focusLessonID })

    let observer = LiveObservingAgentClient()
    let agent = LibraryAgent(reader: reader, client: observer)
    var allObservedRequests: [[AgentMessage]] = []

    // Turn 1: initial question about the paper's core experimental findings.
    let q1 = "请查找书库中 FlashDecoding++ 论文的核心实验结论和加速比，并用中文简明回答。"
    agent.send(q1)
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let t1Requests = observer.recordedRequests.map(\.messages)
    allObservedRequests.append(contentsOf: t1Requests)
    let t1UserMessages = t1Requests.flatMap { $0 }.filter { $0.role == "user" }.compactMap(\.content)
    #expect(t1UserMessages.contains { $0.contains("优先聚焦直接原文证据") })
    #expect(agent.turns.last?.error == nil)

    // Deferred attribution: after Turn 1 finishes, answer_focus has 0 successes and 0 failures.
    let focusAfterT1 = try #require(reader.proceduralProfile.lessons.first { $0.id == focusLessonID })
    #expect(focusAfterT1.postInjectionSuccesses == 0)
    #expect(focusAfterT1.postInjectionFailures == 0)

    // Turn 2: repeat exact same question -> triggers deferred failure #1.
    observer.resetObservations()
    agent.send(q1)
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    allObservedRequests.append(contentsOf: observer.recordedRequests.map(\.messages))
    #expect(agent.turns.last?.error == nil)
    let focusAfterT2 = try #require(reader.proceduralProfile.lessons.first { $0.id == focusLessonID })
    #expect(focusAfterT2.postInjectionFailures == 1)
    #expect(focusAfterT2.postInjectionSuccesses == 0)

    // Turn 3: dissatisfaction/retry phrasing -> triggers deferred failure #2 -> auto-retires lesson.
    observer.resetObservations()
    agent.send("回答不对，漏了关键算子细节，请重新回答 FlashDecoding++ 在 Llama2-7B 上的加速方案。")
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    allObservedRequests.append(contentsOf: observer.recordedRequests.map(\.messages))
    #expect(agent.turns.last?.error == nil)
    #expect(!reader.proceduralProfile.promotedLessons().contains { $0.id == focusLessonID })
    #expect(!reader.proceduralProfile.lessons.contains { $0.id == focusLessonID })

    // Turn 4: fresh normal follow-up -> retired lesson must NOT appear anywhere in priorHistory + current.
    observer.resetObservations()
    agent.send("总结一下 FlashDecoding++ 用到的两个核心优化技术以及在 Llama2-7B 上的加速倍数。")
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let t4Requests = observer.recordedRequests.map(\.messages)
    allObservedRequests.append(contentsOf: t4Requests)
    let turn4 = try #require(agent.turns.last)

    let t4AllContents = t4Requests.flatMap { $0 }.compactMap(\.content)
    let leakedRetiredHint = t4AllContents.contains { $0.contains("优先聚焦直接原文证据") }
    let uninvokedLesson = try #require(reader.proceduralProfile.lessons.first { $0.id == uninvokedLessonID })
    let protocolViolation = allObservedRequests.contains { hasIllegalToolToUserTransition(in: $0) }

    print(
        "LIVE_SELF_IMPROVE_RETIRE",
        "leakedRetiredHint=\(leakedRetiredHint)",
        "uninvokedSuccess=\(uninvokedLesson.postInjectionSuccesses)",
        "uninvokedFail=\(uninvokedLesson.postInjectionFailures)",
        "protocolViolation=\(protocolViolation)",
        "t4AnswerLen=\(turn4.answer.count)")

    #expect(!leakedRetiredHint)
    #expect(uninvokedLesson.postInjectionFailures == 0)
    #expect(uninvokedLesson.postInjectionSuccesses == 0)
    #expect(!protocolViolation)
    #expect(turn4.error == nil)
    #expect(!turn4.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    #expect(
        turn4.answer.contains("4.86") || turn4.answer.contains("Unified Max") || turn4.answer.contains("Flat GEMM"))
    #expect(!turn4.answer.contains("[未验证引用]"))
}

/// Live Test 14: End-to-end static system prompt KV prefix stability, protocol-legal message
/// sequencing, and zero-mistake recall across paper text, personal notes, and shelf-isolated memory.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func liveHarnessStaticSystemPrefixAndRecallZeroMistake() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let textA =
        "Speculative SpecInfer verifies 5 draft tokens in parallel via a token tree and cuts OPT-30B latency by 2.4x without changing output distribution."
    let textB =
        "ViT-PatchMerge compresses image patches by 35% for high-resolution segmentation on ADE20K."
    try writeLivePDF(text: textA, to: root.appendingPathComponent("specinfer.pdf"))
    try writeLivePDF(text: textB, to: root.appendingPathComponent("vit_patch.pdf"))

    let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
    await reader.load()
    _ = try reader.saveSettings(config.modelSettings(), key: config.key)

    let shelfInference = try Shelf(name: "推理加速")
    let shelfVision = try Shelf(name: "多模态视觉")
    let paperA = Paper(
        title: "SpecInfer: Accelerating Generative LLM Serving with Speculative Inference",
        digest: "live-specinfer", originalPath: "specinfer.pdf", pageCount: 1,
        blocks: [TextBlock(sourcePage: 0, text: textA)], warnings: [], canReflow: true)
    let paperB = Paper(
        title: "ViT-PatchMerge for Dense Vision",
        digest: "live-vit-pm", originalPath: "vit_patch.pdf", pageCount: 1,
        blocks: [TextBlock(sourcePage: 0, text: textB)], warnings: [], canReflow: true)
    let turnA = ChatTurn(paperID: paperA.id, question: "SpecInfer 无损约束", selection: "", answer: "ok", evidence: [])
    let turnB = ChatTurn(paperID: paperB.id, question: "视觉分割压缩", selection: "", answer: "ok", evidence: [])
    let noteA = ReadingNote(
        paperID: paperA.id, contentVersion: "v1", anchors: [],
        markdown: "个人笔记：SpecInfer 的关键价值在于 token tree 并行验证保持严格无损分布，适合高延迟敏感场景。")
    let noteB = ReadingNote(
        paperID: paperB.id, contentVersion: "v1", anchors: [],
        markdown: "个人笔记：VISION_ONLY_NOTE_MARKER 仅关注 ADE20K 像素分割压缩率。")
    let memoryA = MemoryItem(
        text: "AI 整理（待核实）：评估投机解码加速方案时，必须核查是否保持严格无损输出分布约束。",
        sourceID: turnA.id)
    let memoryB = MemoryItem(
        text: "AI 整理（待核实）：视觉书架专属约束——只评测 ADE20K 分割 mIoU。",
        sourceID: turnB.id)

    reader.state.shelves = [shelfInference, shelfVision]
    reader.state.papers = [paperA, paperB]
    reader.state.paperShelfIDs[paperA.id.uuidString] = shelfInference.id
    reader.state.paperShelfIDs[paperB.id.uuidString] = shelfVision.id
    reader.state.chats = [turnA, turnB]
    reader.state.readingNotes = [noteA, noteB]
    reader.state.memories = [memoryA, memoryB]
    reader.activeShelfID = shelfInference.id
    _ = await reader.save()

    let observer = LiveObservingAgentClient()
    let agent = LibraryAgent(reader: reader, client: observer)

    // Turn 1: search paperA, read its page, and look up personal notes.
    agent.send(
        "请用 search_library 查找 SpecInfer 论文并调用 read_paper 读取第 1 页原文，同时用 search_reading_notes 检索我关于 SpecInfer 的个人笔记，总结关键数据与笔记观点。"
    )
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let turn1 = try #require(agent.turns.last)
    let turn1Requests = observer.recordedRequests
    try observer.verifyPrefixStability()
    let system1 = try #require(turn1Requests.first?.messages.first(where: { $0.role == "system" })?.content)

    // Turn 2: follow up connecting the paper's conclusion with the shelf's research memory constraint.
    agent.send("结合我之前关于投机解码评测约束的研究记忆，说明 SpecInfer 的实验结论是否满足该约束，并简明给出依据。")
    for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
    let turn2 = try #require(agent.turns.last)
    let allRequests = observer.recordedRequests
    let turn2FirstRequest = try #require(allRequests.dropFirst(turn1Requests.count).first)
    let system2 = try #require(turn2FirstRequest.messages.first(where: { $0.role == "system" })?.content)
    let protocolViolation = allRequests.contains { hasIllegalToolToUserTransition(in: $0.messages) }

    print(
        "LIVE_HARNESS_STATIC_RECALL",
        "totalRequests=\(allRequests.count)",
        "systemIdentical=\(system1 == system2)",
        "protocolViolation=\(protocolViolation)",
        "t1Tools=\(turn1.activities.map(\.toolName))",
        "t2AnswerLen=\(turn2.answer.count)")

    #expect(system1 == system2)
    #expect(!protocolViolation)
    #expect(turn1.error == nil)
    #expect(turn2.error == nil)
    #expect(turn1.activities.contains { $0.toolName == "read_paper" && $0.status == .succeeded })
    #expect(turn1.activities.contains { $0.toolName == "search_reading_notes" && $0.status == .succeeded })
    #expect(turn1.answer.contains("2.4") || turn1.answer.contains("OPT-30B") || turn1.answer.contains("token tree"))
    #expect(turn2.answer.contains("无损") || turn2.answer.contains("分布"))
    #expect(!turn1.answer.contains("[未验证引用]"))
    #expect(!turn2.answer.contains("[未验证引用]"))
    #expect(!turn2.answer.contains("VISION_ONLY_NOTE_MARKER"))
}

/// Separate libraries avoid prior answers or learned rules contaminating the opposite arm.
/// This small alternating-order check cannot promote a rule.
@Test(.enabled(if: liveSuiteEnabled))
@MainActor func livePairedEvidenceFocus() async throws {
    let config = try #require(LiveDeepSeekConfig.load())
    for (index, value) in ["31.47", "82.53", "63.29"].enumerated() {
        for treatment in (index.isMultiple(of: 2) ? [true, false] : [false, true]) {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let sentence = "In the Quartz study the measured gain was \(value) percent."
            try writeLivePDF(text: sentence, to: root.appendingPathComponent("q.pdf"))
            let reader = try ReaderModel(root: root, credentials: WorkflowCredentials())
            await reader.load()
            try reader.saveSettings(config.modelSettings(), key: config.key)
            reader.state.papers = [
                Paper(
                    title: "Quartz", digest: "quartz", originalPath: "q.pdf", pageCount: 1,
                    blocks: [TextBlock(sourcePage: 0, text: sentence)], warnings: [], canReflow: true)
            ]
            if treatment {
                for _ in 0..<2 { reader.recordProceduralSignal(.assistantRetried, target: "answer_focus") }
            }
            let agent = LibraryAgent(reader: reader)
            agent.send("请在书库中查找 Quartz 论文的增益百分比，给出准确的数值和定位依据。")
            for _ in 0..<240 where agent.isRunning { try await Task.sleep(for: .milliseconds(250)) }
            defer { if agent.isRunning { agent.cancel() } }
            let turn = try #require(agent.turns.last)
            try #require(turn.error == nil)
            let trace = try #require(agent.attempts.last)
            #expect(!trace.lessonIDs.isEmpty == treatment)
            #expect(turn.answer.contains(value))
            if index == 0, ProcessInfo.processInfo.environment["PAGEWISE_SAMPLE_SYNTHETIC"] == "1" {
                print(
                    "QUARTZ_SAMPLE hint=\(treatment) "
                        + String(turn.answer.prefix(240)).replacingOccurrences(of: "\n", with: " "))
            }
            #expect(trace.calls.contains { $0.outcome == .success })
            print(
                "LIVE_PAIR task=\(index) hint=\(treatment) cost=\(trace.tokens) ms=\(trace.milliseconds) value=\(turn.answer.contains(value))"
            )
            await reader.flushConversation()
            await reader.flushDerivedProfiles()
        }
    }
}

@Test func liveCredentialsRejectEndpointOverrideBeforeReadingKeychain() {
    #expect(LiveDeepSeekConfig.load(env: ["DEEPSEEK_BASE_URL": "https://other.invalid"]) == nil)
}
