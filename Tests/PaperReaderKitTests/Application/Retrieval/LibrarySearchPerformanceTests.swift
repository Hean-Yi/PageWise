import CSQLite
import Foundation
import Testing

@testable import PaperReaderKit

private actor FastBenchmarkEncoder: SemanticTextEncoder {
    nonisolated let identifier = "bench-fast-v1"
    private let dimension = 64

    func encode(_ texts: [String], as role: SemanticTextRole) -> [[Float]] {
        texts.map { text in
            var vec = [Float](repeating: 0.01, count: dimension)
            if text.contains("对齐") || text.contains("alignment") { vec[0] = 1.0 }
            if text.contains("微调") || text.contains("finetune") { vec[1] = 1.0 }
            if text.contains("检索") || text.contains("retrieval") { vec[2] = 1.0 }
            if text.contains("模型") || text.contains("transformer") { vec[3] = 1.0 }
            return vec
        }
    }

    func retrievalQuery(_ text: String) async throws -> (vector: [Float], minimum: Float)? {
        encode([text], as: .query).first.map { ($0, 0.5) }
    }
}

private func makeFixturePaper(
    index: Int, title: String, blocks: [String]
) -> Paper {
    let textBlocks = blocks.enumerated().map { offset, text in
        TextBlock(sourcePage: offset, text: text)
    }
    return Paper(
        title: title, digest: "digest-\(index)", originalPath: "paper-\(index).pdf",
        pageCount: max(1, blocks.count), blocks: textBlocks, warnings: [], canReflow: true)
}

@Test func cjkTwoCharTermsHitFTS5WithoutLinearFallbackAndUpgradeFromLegacySchema() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let derivedDir = root.appendingPathComponent("DerivedIndexes", isDirectory: true)
    try FileManager.default.createDirectory(at: derivedDir, withIntermediateDirectories: true)
    let ftsURL = derivedDir.appendingPathComponent("search.sqlite")

    // Seed a legacy v0 search.sqlite schema (with paper_fts_trigram and user_version = 0)
    // to verify smooth automatic rebuild into v2 CJK 2-gram schema.
    var legacyDB: OpaquePointer?
    #expect(sqlite3_open(ftsURL.path, &legacyDB) == SQLITE_OK)
    if let db = legacyDB {
        defer { sqlite3_close(db) }
        try SQLiteHelpers.execute(
            db,
            """
            CREATE VIRTUAL TABLE paper_fts USING fts5(paper_id UNINDEXED, block_id UNINDEXED, source_page UNINDEXED, title, body);
            CREATE VIRTUAL TABLE paper_fts_trigram USING fts5(paper_id UNINDEXED, block_id UNINDEXED, source_page UNINDEXED, title, body);
            CREATE TABLE paper_fts_meta (paper_id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL);
            CREATE TABLE paper_fts_rows (paper_id TEXT NOT NULL, table_kind INTEGER NOT NULL, row_id INTEGER NOT NULL);
            PRAGMA user_version = 0;
            """)
    }

    let papers = [
        makeFixturePaper(
            index: 0, title: "大语言模型对齐综述",
            blocks: ["本文系统分析了奖励建模与偏好微调方法，并评估了跨领域检索性能。"]),
        makeFixturePaper(
            index: 1, title: "高效注意力机制研究",
            blocks: ["稀疏注意力机制显著降低了长上下文推理延迟，并在蒸馏算力受限时保持精度。"]),
        makeFixturePaper(
            index: 2, title: "模型、对齐分离测试",
            blocks: ["独立讨论模型与对齐边界，避免跨标点误匹配。"]),
    ]

    let index = LibraryAgentSearchIndex(root: root)
    try await index.refresh(papers)

    for term in ["模型", "检索", "对齐", "微调", "注意力机制", "蒸馏算力"] {
        let hits = try await index.search(term, papers: papers)
        #expect(!hits.isEmpty, "Expected FTS5 CJK hit for '\(term)'")
    }
    // Title match ("大语言模型对齐综述") should outrank body-only match for "对齐".
    let alignHits = try await index.search("对齐", papers: papers)
    #expect(alignHits.contains(where: { $0.paperID == papers[0].id }))

    // Cross-punctuation boundary ("模型、对齐") must NOT match "型对".
    let crossBoundary = try await index.search("型对", papers: papers)
    #expect(!crossBoundary.contains(where: { $0.paperID == papers[2].id }))

    // All >=2-char CJK queries must be served directly by FTS5 with zero linear fallback scans.
    #expect(await index.fallbackScanCount == 0)
}

@Test func incrementalCorpusCacheAvoidsRebuildAndReconcileOnHotQueries() async throws {
    let encoder = FastBenchmarkEncoder()
    let index = LibraryAgentSearchIndex(encoder: encoder, minimumScore: 0.5)
    var papers = (0..<60).map { i in
        makeFixturePaper(
            index: i,
            title: i == 7 ? "Alignment Protocol Study" : "Background Paper \(i)",
            blocks: (0..<20).map { j in
                if i == 7 && j == 5 {
                    return "Target passage on alignment and 模型微调 under equal compute."
                }
                return "Generic background paragraph \(j) in paper \(i) about distributed systems."
            })
    }

    try await index.refresh(papers)
    try await index.warmVectors()
    #expect(await index.corpusBuildCount == 1)
    #expect(await index.semanticReconcileCount() == 1)

    for query in ["alignment", "微调", "模型", "alignment", "微调", "alignment"] {
        let hits = try await index.search(query, papers: papers)
        #expect(hits.first?.paperID == papers[7].id)
    }
    // Hot searches over unchanged library must reuse cached corpus and short-circuit reconcile in O(1).
    #expect(await index.corpusBuildCount == 1)
    #expect(await index.semanticReconcileCount() == 1)
    #expect(await index.fallbackScanCount == 0)

    // Editing one paper's title/block invalidates only that entry and triggers exactly one rebuild.
    papers[12].title = "Updated 检索 Architecture"
    papers[12].blocks[0].text = "Updated passage discussing 检索 and retrieval latency."
    let updatedHits = try await index.search("检索", papers: papers)
    #expect(updatedHits.first?.paperID == papers[12].id)
    #expect(await index.corpusBuildCount == 2)
    #expect(await index.fallbackScanCount == 0)
}

@Test func coldStartBatchWarmupUsesSingleSQLiteTransaction() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let papers = (0..<80).map { i in
        makeFixturePaper(
            index: i,
            title: "Paper \(i) on Retrieval and 检索",
            blocks: (0..<20).map { j in
                "Section \(j) of paper \(i) covering FTS5 indexing and 模型推理."
            })
    }

    let index = LibraryAgentSearchIndex(root: root)
    try await index.prepareBatchIfAbsent(papers)
    #expect(await index.ftsWriteTransactionCount == 1)

    // Repeat call is a complete no-op.
    try await index.prepareBatchIfAbsent(papers)
    #expect(await index.ftsWriteTransactionCount == 1)

    // Reopening on the same disk directory reuses stored fingerprints with zero write transactions.
    let reopened = LibraryAgentSearchIndex(root: root)
    try await reopened.refresh(papers)
    #expect(await reopened.ftsWriteTransactionCount == 0)
    let hits = try await reopened.search("检索", papers: papers)
    #expect(!hits.isEmpty)
    #expect(await reopened.fallbackScanCount == 0)
}

@Test func thousandPassageHotSearchLatencyBenchmark() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let paperCount = 100
    let blocksPerPaper = 20
    let papers = (0..<paperCount).map { i in
        makeFixturePaper(
            index: i,
            title: i == 42 ? "Sparse Alignment & 模型微调" : "Systems Paper \(i)",
            blocks: (0..<blocksPerPaper).map { j in
                if i == 42 && j == 10 {
                    return "Comprehensive evaluation of transformer alignment, 模型微调, and 检索 scaling."
                }
                return "Passage \(j) in paper \(i) describing empirical benchmarks and ablation curves."
            })
    }

    let clock = ContinuousClock()
    let index = LibraryAgentSearchIndex(root: root, encoder: FastBenchmarkEncoder(), minimumScore: 0.5)

    let coldBatchDuration = try await clock.measure {
        try await index.prepareBatchIfAbsent(papers)
    }
    try await index.warmVectors()

    // Warm up one query, then measure 20 hot Latin + 20 hot 2-char CJK hybrid queries.
    _ = try await index.search("alignment", papers: papers)
    let iterations = 20
    let latinDuration = try await clock.measure {
        for _ in 0..<iterations {
            let hits = try await index.search("transformer alignment", papers: papers)
            #expect(hits.first?.paperID == papers[42].id)
        }
    }
    let cjkDuration = try await clock.measure {
        for _ in 0..<iterations {
            let hits = try await index.search("微调", papers: papers)
            #expect(hits.first?.paperID == papers[42].id)
        }
    }

    func millis(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15
    }
    let batchMs = millis(coldBatchDuration)
    let latinAvgMs = millis(latinDuration) / Double(iterations)
    let cjkAvgMs = millis(cjkDuration) / Double(iterations)
    print(
        String(
            format:
                "[PerfBench 2000 passages] coldBatch=%.2fms (tx=%d) | hotLatinAvg=%.2fms | hotCJK2Avg=%.2fms | fallbacks=%d | corpusBuilds=%d",
            batchMs, await index.ftsWriteTransactionCount, latinAvgMs, cjkAvgMs,
            await index.fallbackScanCount, await index.corpusBuildCount))

    #expect(await index.ftsWriteTransactionCount == 1)
    #expect(await index.fallbackScanCount == 0)
    #expect(await index.corpusBuildCount == 1)
    #expect(await index.semanticReconcileCount() == 1)
    #expect(latinAvgMs < 50.0)
    #expect(cjkAvgMs < 50.0)
}
