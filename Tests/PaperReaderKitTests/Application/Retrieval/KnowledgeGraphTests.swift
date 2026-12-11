import CSQLite
import Foundation
import Testing

@testable import PaperReaderKit

@Test func structuralGraphExtractsCitationsCouplingNoteLinksAndPPRMultiHop() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    var pA = Paper(
        id: UUID(), title: "Attention Is All You Need", digest: "a", originalPath: "a.pdf",
        pageCount: 12, blocks: [], warnings: [], canReflow: false)
    pA.bibliographic = BibliographicMetadata(
        authors: ["Ashish Vaswani"], year: 2017, doi: "10.48550/arXiv.1706.03762", arxivID: "1706.03762")

    var pB = Paper(
        id: UUID(), title: "FlashAttention: Fast and Memory-Efficient Exact Attention", digest: "b",
        originalPath: "b.pdf", pageCount: 16, blocks: [], warnings: [], canReflow: false)
    pB.bibliographic = BibliographicMetadata(authors: ["Tri Dao"], year: 2022, arxivID: "2205.14135")

    var pC = Paper(
        id: UUID(), title: "FlashAttention-2: Faster Attention with Better Parallelism", digest: "c",
        originalPath: "c.pdf", pageCount: 14, blocks: [], warnings: [], canReflow: false)
    pC.bibliographic = BibliographicMetadata(authors: ["Tri Dao"], year: 2023, arxivID: "2307.08691")

    var pD = Paper(
        id: UUID(), title: "Ring Attention with Blockwise Transformers", digest: "d",
        originalPath: "d.pdf", pageCount: 10, blocks: [], warnings: [], canReflow: false)
    pD.bibliographic = BibliographicMetadata(authors: ["Hao Liu"], year: 2023)

    let note = ReadingNote(
        paperID: pC.id, contentVersion: "v1", anchors: [],
        markdown: "与 [Ring Attention](pagewise://open?paper=\(pD.id.uuidString)&page=1) 对比长上下文显存占用。")

    var state = LibraryState()
    state.papers = [pA, pB, pC, pD]
    state.readingNotes = [note]

    let sharedExternal1 = "Smith et al. (2020). \"Long Range Arena Benchmark.\" arXiv:2011.04006."
    let sharedExternal2 =
        "Child et al. (2019). \"Generating Long Sequences with Sparse Transformers.\" arXiv:1904.10509."
    let refs: [UUID: [String]] = [
        pB.id: [
            "Vaswani et al. (2017). \"Attention Is All You Need.\" arXiv:1706.03762.",
            sharedExternal1, sharedExternal2,
        ],
        pC.id: [
            "Dao et al. (2022). \"FlashAttention: Fast and Memory-Efficient Exact Attention.\" arXiv:2205.14135.",
            sharedExternal1, sharedExternal2,
        ],
    ]

    let snapshot = KnowledgeGraphEngine.buildStructuralSnapshot(from: state, referencesByPaper: refs)
    #expect(snapshot.nodes.count == 4)

    // Direct citations: B -> A, C -> B
    #expect(
        snapshot.edges.contains {
            $0.relation == .cites
                && $0.sourceID == KnowledgeGraphNode.paperNodeID(pB.id)
                && $0.targetID == KnowledgeGraphNode.paperNodeID(pA.id)
        })
    #expect(
        snapshot.edges.contains {
            $0.relation == .cites
                && $0.sourceID == KnowledgeGraphNode.paperNodeID(pC.id)
                && $0.targetID == KnowledgeGraphNode.paperNodeID(pB.id)
        })

    // Bibliographic coupling between B and C via 2 shared external refs
    #expect(
        snapshot.edges.contains {
            $0.relation == .bibliographicCoupling
                && $0.sourceID == KnowledgeGraphNode.paperNodeID(pB.id)
                && $0.targetID == KnowledgeGraphNode.paperNodeID(pC.id)
        })

    // Deep-link note comparison edge: C -> D
    #expect(
        snapshot.edges.contains {
            ($0.relation == .comparedWith || $0.relation == .noteLinks)
                && $0.sourceID == KnowledgeGraphNode.paperNodeID(pC.id)
                && $0.targetID == KnowledgeGraphNode.paperNodeID(pD.id)
        })

    // Multi-hop Personalized PageRank from paper A should discover B (1-hop) and C (2-hop)
    let ppr = KnowledgeGraphEngine.personalizedPageRank(
        seeds: [KnowledgeGraphNode.paperNodeID(pA.id): 1.0],
        in: snapshot, maxHops: 2, limit: 10)
    #expect(ppr.first?.paperID == pB.id)
    #expect(ppr.contains { $0.paperID == pC.id && $0.hops == 2 })

    // SQLite store persistence, rebuild consistency, and orphan cleanup on paper deletion
    let store = KnowledgeGraphStore(root: root)
    let saved = try await store.saveStructuralSnapshot(
        snapshot, validPaperIDs: Set(state.papers.map(\.id)), validNoteHashes: [:])
    let loaded = try await store.loadSnapshot()
    #expect(loaded == saved)

    // Delete paper D and verify zero orphaned edges remain after structural sync
    state.papers.removeAll { $0.id == pD.id }
    let rebuilt = KnowledgeGraphEngine.buildStructuralSnapshot(from: state, referencesByPaper: refs)
    let cleaned = try await store.saveStructuralSnapshot(
        rebuilt, validPaperIDs: Set(state.papers.map(\.id)), validNoteHashes: [:])
    #expect(!cleaned.nodes.contains { $0.paperID == pD.id })
    #expect(!cleaned.edges.contains { $0.targetID == KnowledgeGraphNode.paperNodeID(pD.id) })
}

@Test func semanticClaimsRespectBiTemporalInvalidationWhenSourceNoteChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let paperID = UUID()
    let note = ReadingNote(
        paperID: paperID, contentVersion: "v1", anchors: [],
        markdown: "FlashAttention-2 在长序列上改进了 FlashAttention-1 的并行度。")
    let rawLLM = """
        ```json
        {
          "claims": [
            {
              "source_entity": "FlashAttention-2",
              "source_type": "method",
              "relation": "improves_over",
              "target_entity": "FlashAttention-1",
              "target_type": "method",
              "evidence_quote": "在长序列上改进了并行度"
            }
          ]
        }
        ```
        """
    let parsed = KnowledgeGraphEngine.parseSemanticClaims(
        from: rawLLM, sourcePaperID: paperID, sourceNote: note, shelfID: nil)
    #expect(parsed.nodes.count == 2)
    #expect(parsed.edges.contains { $0.relation == .improvesOver && $0.evidenceNoteID == note.id })

    let hashV1 = KnowledgeGraphEngine.noteRevisionHash(for: note)
    let store = KnowledgeGraphStore(root: root)
    let merged = try await store.mergeSemantic(
        nodes: parsed.nodes, edges: parsed.edges, validNoteHashes: [note.id: hashV1])
    #expect(merged.activeEdges.contains { $0.relation == .improvesOver })

    // Editing or deleting the note invalidates all semantic edges derived from the old revision.
    let invalidated = KnowledgeGraphEngine.invalidateStaleSemanticEdges(
        in: merged, validNoteHashes: [note.id: "newer-hash"])
    #expect(invalidated.activeEdges.isEmpty)
}

@Test func persistentFTSReusesDiskIndexAndE5ConsolidatesSemanticEntityAliases() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ftsURL = root.appendingPathComponent("DerivedIndexes/search.sqlite")
    let paperID = UUID()

    // 1. Persistent FTS5 writes to disk, skips redundant re-index on matching fingerprint, and deletes by rowid.
    do {
        let index = LibraryFTSIndex(url: ftsURL)
        #expect(index.isAvailable)
        index.replace(
            paperID: paperID, title: "Graph RAG Survey",
            passages: [(nil, 0, "Personalized PageRank enables multi-hop scholarly retrieval.")],
            fingerprint: "fp-v1")
        #expect(index.storedFingerprint(for: paperID) == "fp-v1")
        #expect(index.search(terms: ["pagerank"], limit: 5).first?.paperID == paperID)
    }
    do {
        let reopened = LibraryFTSIndex(url: ftsURL)
        #expect(reopened.storedFingerprint(for: paperID) == "fp-v1")
        #expect(reopened.search(terms: ["pagerank"], limit: 5).first?.paperID == paperID)
        reopened.remove(paperID: paperID)
        #expect(reopened.storedFingerprint(for: paperID) == nil)
        #expect(reopened.search(terms: ["pagerank"], limit: 5).isEmpty)
    }

    // 2. Semantic entity alias consolidation via SemanticTextEncoder merges synonymous entities and redirects edges.
    struct AliasEncoder: SemanticTextEncoder {
        let identifier = "alias-test"
        func isInstalled() async -> Bool { true }
        func retrievalQuery(_ text: String) async throws -> (vector: [Float], minimum: Float)? { ([1, 0], 0.1) }
        func encode(_ texts: [String], as role: SemanticTextRole) async throws -> [[Float]] {
            texts.map { label in
                if label.contains("FlashAttention-2") || label == "FA2" { return [1, 0] }
                return [0, 1]
            }
        }
    }
    let nFull = KnowledgeGraphNode(
        id: KnowledgeGraphNode.entityNodeID("flashattention2"), kind: .entity, entityType: .method,
        label: "FlashAttention-2")
    let nAlias = KnowledgeGraphNode(
        id: KnowledgeGraphNode.entityNodeID("fa2"), kind: .entity, entityType: .method, label: "FA2")
    let nOther = KnowledgeGraphNode(
        id: KnowledgeGraphNode.entityNodeID("flashattention1"), kind: .entity, entityType: .method,
        label: "FlashAttention-1")
    let eAlias = KnowledgeGraphEdge(
        sourceID: nAlias.id, targetID: nOther.id, layer: .semantic, relation: .improvesOver, weight: 1.3,
        evidencePaperID: paperID, evidenceQuote: "FA2 faster than FA1")
    let snapshot = KnowledgeGraphSnapshot(nodes: [nFull, nAlias, nOther], edges: [eAlias])
    let consolidated = await KnowledgeGraphEngine.consolidateSemanticEntities(in: snapshot, encoder: AliasEncoder())
    #expect(consolidated.nodes.count == 2)
    #expect(!consolidated.nodes.contains { $0.id == nAlias.id })
    #expect(consolidated.edges.first?.sourceID == nFull.id)
    #expect(consolidated.edges.first?.targetID == nOther.id)
}

@Test func semanticClaimsEnforceGroundingMentionsBridgeShelfIsolationAndTombstones() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let paperID = UUID()
    let shelfA = UUID()
    let shelfB = UUID()
    let note = ReadingNote(
        paperID: paperID, contentVersion: "v1", anchors: [],
        markdown: "FlashAttention-2 在长序列上改进了 FlashAttention-1 的并行度。")

    let rawLLM = """
        {
          "claims": [
            {
              "source_entity": "FlashAttention-2",
              "source_type": "method",
              "relation": "improves_over",
              "target_entity": "FlashAttention-1",
              "target_type": "method",
              "evidence_quote": "在长序列上改进了 FlashAttention-1 的并行度"
            },
            {
              "source_entity": "HallucinatedNet",
              "source_type": "method",
              "relation": "conflicts_with",
              "target_entity": "FakeDataset",
              "target_type": "dataset",
              "evidence_quote": "完全编造的不存在原句证据"
            }
          ]
        }
        """

    let parsedA = KnowledgeGraphEngine.parseSemanticClaims(
        from: rawLLM, sourcePaperID: paperID, sourceNote: note, shelfID: shelfA)
    let parsedB = KnowledgeGraphEngine.parseSemanticClaims(
        from: rawLLM, sourcePaperID: paperID, sourceNote: note, shelfID: shelfB)

    // Hallucinated quote must be dropped; paper->entity bridges must use `.mentions` (never `.extends`/`.evaluatesOn`).
    #expect(parsedA.nodes.count == 2)
    #expect(!parsedA.edges.contains { $0.relation == .conflictsWith })
    #expect(parsedA.edges.contains { $0.relation == .improvesOver })
    #expect(parsedA.edges.filter { $0.relation == .mentions }.count == 2)
    #expect(!parsedA.edges.contains { $0.relation == .extends || $0.relation == .evaluatesOn })

    // Shelf-scoped entity IDs must not collide across different projects/shelves.
    #expect(Set(parsedA.nodes.map(\.id)).isDisjoint(with: Set(parsedB.nodes.map(\.id))))

    let store = KnowledgeGraphStore(root: root)
    let hash = KnowledgeGraphEngine.noteRevisionHash(for: note)
    let saved = try await store.mergeSemantic(
        nodes: parsedA.nodes, edges: parsedA.edges, validNoteHashes: [note.id: hash], scannedHashes: [hash])
    #expect(saved.scannedNoteHashes.contains(hash))

    // Dismissing a semantic edge writes a tombstone that blocks future resurrection.
    let targetEdge = try #require(saved.activeEdges.first { $0.relation == .improvesOver })
    let afterDismiss = try await store.dismissSemanticEdge(id: targetEdge.id)
    #expect(afterDismiss.dismissedEdgeIDs.contains(targetEdge.id))
    #expect(!afterDismiss.activeEdges.contains { $0.id == targetEdge.id })

    let remerged = try await store.mergeSemantic(
        nodes: parsedA.nodes, edges: parsedA.edges, validNoteHashes: [note.id: hash], scannedHashes: [hash])
    #expect(!remerged.activeEdges.contains { $0.id == targetEdge.id })

    // Empty scan recording persists revision hashes so notes with no claims are not re-scanned.
    let emptyNote = ReadingNote(paperID: paperID, contentVersion: "v1", anchors: [], markdown: "普通阅读随笔。")
    let emptyHash = KnowledgeGraphEngine.noteRevisionHash(for: emptyNote)
    let recorded = try await store.recordScannedNoteHashes(
        [emptyHash], validNoteHashes: [note.id: hash, emptyNote.id: emptyHash])
    #expect(recorded.scannedNoteHashes.contains(emptyHash))
}

@Test func libraryFingerprintTracksAuthorsArxivAndBlocksAndSelfImprovementSteersGraph() {
    let shelfA = UUID()
    let shelfB = UUID()
    var p1 = Paper(
        id: UUID(), title: "Paper One", digest: "1", originalPath: "1.pdf",
        pageCount: 4, blocks: [], warnings: [], canReflow: false)
    var state = LibraryState()
    state.papers = [p1]
    let fpInitial = KnowledgeGraphEngine.libraryFingerprint(for: state)

    p1.bibliographic = BibliographicMetadata(authors: ["Alice"], arxivID: "2401.00001")
    state.papers = [p1]
    let fpWithBib = KnowledgeGraphEngine.libraryFingerprint(for: state)
    #expect(fpWithBib != fpInitial)

    p1.blocks = [TextBlock(sourcePage: 0, text: "Reference [1] arXiv:1706.03762")]
    state.papers = [p1]
    let fpWithBlocks = KnowledgeGraphEngine.libraryFingerprint(for: state)
    #expect(fpWithBlocks != fpWithBib)

    // Shelf-isolated implicit graph relation feedback modulates PPR multipliers:
    // cold shelves inherit global priors, while warm shelves isolate their own signal.
    var feedback = ImplicitFeedbackProfile()
    let now = Date()
    for _ in 0..<4 {
        feedback.recordGraphRelation(.comparedWith, dismissed: false, shelfID: shelfA, at: now)
        feedback.recordGraphRelation(.sharedAuthor, dismissed: true, shelfID: shelfA, at: now)
    }
    let multA = feedback.graphRelationWeightMultipliers(shelfID: shelfA, at: now)
    let multBCold = feedback.graphRelationWeightMultipliers(shelfID: shelfB, at: now)
    #expect((multA[.comparedWith] ?? 1.0) > 1.0)
    #expect((multA[.sharedAuthor] ?? 1.0) < 1.0)
    #expect(multBCold == multA)
    for _ in 0..<4 {
        feedback.recordGraphRelation(.comparedWith, dismissed: true, shelfID: shelfB, at: now)
    }
    let multBWarm = feedback.graphRelationWeightMultipliers(shelfID: shelfB, at: now)
    #expect((multBWarm[.comparedWith] ?? 1.0) < 1.0)

    // Procedural semantic graph dismissal hint requires >= 2 distinct turns and decays on positive outcome.
    var procedural = AgentProceduralProfile()
    #expect(procedural.semanticGraphHint(shelfID: shelfA, at: now) == nil)
    procedural.record(
        .semanticGraphDismissed, scopeKey: "shelf:\(shelfA.uuidString)", target: "semantic_graph", at: now)
    #expect(procedural.semanticGraphHint(shelfID: shelfA, at: now) == nil)
    procedural.record(
        .semanticGraphDismissed, scopeKey: "shelf:\(shelfA.uuidString)", target: "semantic_graph", at: now)
    #expect(procedural.semanticGraphHint(shelfID: shelfA, at: now) != nil)
    #expect(procedural.semanticGraphHint(shelfID: shelfB, at: now) == nil)
    procedural.recordPositiveOutcome(
        .semanticGraphDismissed, scopeKey: "shelf:\(shelfA.uuidString)", target: "semantic_graph", at: now)
    #expect(procedural.semanticGraphHint(shelfID: shelfA, at: now) == nil)
}

private struct ConstantTestEncoder: SemanticTextEncoder {
    let identifier = "test-constant-v1"
    func isInstalled() async -> Bool { true }
    func encode(_ texts: [String], as _: SemanticTextRole) async throws -> [[Float]] {
        texts.map { _ in [1.0, 0.0, 0.0] }
    }
}

@Test func entityConsolidationRespectsShelfIsolationAndReplaceSemanticLayerRemovesOldAliases() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let shelfA = UUID()
    let shelfB = UUID()
    let paperA = UUID()
    let paperB = UUID()
    let noteA = ReadingNote(paperID: paperA, contentVersion: "v1", anchors: [], markdown: "FA2 and FlashAttention-2")
    let noteB = ReadingNote(paperID: paperB, contentVersion: "v1", anchors: [], markdown: "FlashAttention-2")
    let hashA = KnowledgeGraphEngine.noteRevisionHash(for: noteA)
    let hashB = KnowledgeGraphEngine.noteRevisionHash(for: noteB)
    let validHashes = [noteA.id: hashA, noteB.id: hashB]

    let canonicalA = KnowledgeGraphNode(
        id: KnowledgeGraphNode.entityNodeID("flashattention 2", shelfID: shelfA),
        kind: .entity, entityType: .method, label: "FlashAttention-2", shelfID: shelfA)
    let aliasA = KnowledgeGraphNode(
        id: KnowledgeGraphNode.entityNodeID("fa2", shelfID: shelfA),
        kind: .entity, entityType: .method, label: "FA2", shelfID: shelfA)
    let entityB = KnowledgeGraphNode(
        id: KnowledgeGraphNode.entityNodeID("flashattention 2", shelfID: shelfB),
        kind: .entity, entityType: .method, label: "FlashAttention-2", shelfID: shelfB)

    let edgeCanonicalA = KnowledgeGraphEdge(
        sourceID: KnowledgeGraphNode.paperNodeID(paperA), targetID: canonicalA.id,
        layer: .semantic, relation: .mentions, weight: 0.9,
        evidencePaperID: paperA, evidenceNoteID: noteA.id, sourceRevisionHash: hashA)
    let edgeAliasA = KnowledgeGraphEdge(
        sourceID: KnowledgeGraphNode.paperNodeID(paperA), targetID: aliasA.id,
        layer: .semantic, relation: .mentions, weight: 0.8,
        evidencePaperID: paperA, evidenceNoteID: noteA.id, sourceRevisionHash: hashA)
    let edgeB = KnowledgeGraphEdge(
        sourceID: KnowledgeGraphNode.paperNodeID(paperB), targetID: entityB.id,
        layer: .semantic, relation: .mentions, weight: 0.9,
        evidencePaperID: paperB, evidenceNoteID: noteB.id, sourceRevisionHash: hashB)

    let store = KnowledgeGraphStore(root: root)
    let initial = try await store.mergeSemantic(
        nodes: [canonicalA, aliasA, entityB],
        edges: [edgeCanonicalA, edgeAliasA, edgeB],
        validNoteHashes: validHashes,
        scannedHashes: [hashA, hashB])
    #expect(initial.nodes.filter { $0.kind == .entity }.count == 3)

    let consolidated = await KnowledgeGraphEngine.consolidateSemanticEntities(
        in: initial, encoder: ConstantTestEncoder())
    let consolidatedEntities = consolidated.nodes.filter { $0.kind == .entity }
    // Shelf A's FA2 merges into Shelf A's FlashAttention-2, while Shelf B remains strictly isolated.
    #expect(consolidatedEntities.count == 2)
    #expect(consolidatedEntities.contains { $0.id == canonicalA.id })
    #expect(!consolidatedEntities.contains { $0.id == aliasA.id })
    #expect(consolidatedEntities.contains { $0.id == entityB.id })
    #expect(consolidated.scannedNoteHashes == initial.scannedNoteHashes)

    // Replacing the semantic layer must remove absorbed alias nodes & superseded edges instead of duplicating them.
    let persisted = try await store.replaceSemanticLayer(
        nodes: consolidatedEntities,
        edges: consolidated.edges.filter { $0.layer == .semantic },
        validNoteHashes: validHashes)
    #expect(persisted.nodes.filter { $0.kind == .entity }.count == 2)
    #expect(!persisted.nodes.contains { $0.id == aliasA.id })
    #expect(persisted.activeEdges.count == 2)
}

@Test func persistentFTSPrunesDeletedPapersAcrossColdRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let keeper = Paper(
        id: UUID(), title: "Sparse Attention Mechanisms", digest: "k1", originalPath: "k1.pdf",
        pageCount: 1, blocks: [TextBlock(sourcePage: 0, text: "Sparse attention scales to long context.")],
        warnings: [], canReflow: false)
    let doomed = Paper(
        id: UUID(), title: "Quantum Frobnication Protocol", digest: "d1", originalPath: "d1.pdf",
        pageCount: 1, blocks: [TextBlock(sourcePage: 0, text: "Unique xylophonic frobnication benchmark.")],
        warnings: [], canReflow: false)

    let firstIndex = LibraryAgentSearchIndex(root: root, encoder: nil)
    let initialHits = try await firstIndex.search("frobnication", papers: [keeper, doomed], limit: 5)
    #expect(initialHits.map(\.paperID) == [doomed.id])

    // Simulate a cold restart after `doomed` was deleted from the library.
    let restartedIndex = LibraryAgentSearchIndex(root: root, encoder: nil)
    let ghostHits = try await restartedIndex.search("frobnication", papers: [keeper], limit: 5)
    #expect(ghostHits.isEmpty)

    let liveHits = try await restartedIndex.search("sparse", papers: [keeper], limit: 5)
    #expect(liveHits.map(\.paperID) == [keeper.id])
}

@Test func largeLibraryPPRBenchmarkAndDeterminism() {
    let shelves = (0..<4).map { _ in UUID() }
    var nodes: [KnowledgeGraphNode] = []
    var edges: [KnowledgeGraphEdge] = []
    var paperIDs: [UUID] = []
    for i in 0..<200 {
        let pid = UUID()
        paperIDs.append(pid)
        let shelf = shelves[i % shelves.count]
        nodes.append(
            KnowledgeGraphNode(
                id: KnowledgeGraphNode.paperNodeID(pid), kind: .paper,
                label: "Paper \(i)", paperID: pid, shelfID: shelf, year: 2020 + (i % 6)))
    }
    // Create ~1,000 deterministic structural edges (within-shelf citations + cross-shelf links).
    for i in 0..<200 {
        for step in [1, 4, 8, 12, 17] {
            let targetIndex = (i + step) % 200
            edges.append(
                KnowledgeGraphEdge(
                    sourceID: KnowledgeGraphNode.paperNodeID(paperIDs[i]),
                    targetID: KnowledgeGraphNode.paperNodeID(paperIDs[targetIndex]),
                    layer: .structural, relation: step == 17 ? .sharedAuthor : .cites,
                    weight: step == 17 ? 0.5 : 1.0, evidencePaperID: paperIDs[i]))
        }
    }
    let snapshot = KnowledgeGraphSnapshot(nodes: nodes, edges: edges, fingerprint: "bench-200")
    let seed = [KnowledgeGraphNode.paperNodeID(paperIDs[0]): 1.0]
    let preferredShelf = shelves[0]

    let start = ContinuousClock.now
    let run1 = KnowledgeGraphEngine.personalizedPageRank(
        seeds: seed, in: snapshot, maxHops: 2, preferredShelfID: preferredShelf, limit: 12)
    let coldElapsed = ContinuousClock.now - start
    let run2 = KnowledgeGraphEngine.personalizedPageRank(
        seeds: seed, in: snapshot, maxHops: 2, preferredShelfID: preferredShelf, limit: 12)

    let indexBuildStart = ContinuousClock.now
    let compactIndex = KnowledgeGraphEngine.buildCompactIndex(for: snapshot)
    let indexBuildElapsed = ContinuousClock.now - indexBuildStart

    let compactPPRStart = ContinuousClock.now
    let runCompact = KnowledgeGraphEngine.personalizedPageRank(
        seeds: seed, in: compactIndex, maxHops: 2, preferredShelfID: preferredShelf, limit: 12)
    let compactPPRElapsed = ContinuousClock.now - compactPPRStart

    // Also benchmark 200-paper structural graph construction with sparse references (inverted index coupling).
    var benchState = LibraryState()
    var benchRefs: [UUID: [String]] = [:]
    let sharedPool = (0..<120).map { idx in
        "Author et al. (2022). \"Reference Paper Number \(idx).\" arXiv:2201.\(String(format: "%05d", idx))."
    }
    for i in 0..<200 {
        var paper = Paper(
            id: paperIDs[i], title: "Benchmark Paper \(i)", digest: "d-\(i)", originalPath: "p\(i).pdf",
            pageCount: 12, blocks: [], warnings: [], canReflow: false)
        paper.bibliographic = BibliographicMetadata(authors: ["Researcher \(i % 35)"], year: 2020 + (i % 6))
        benchState.papers.append(paper)
        let base = (i * 3) % sharedPool.count
        benchRefs[paper.id] = (0..<25).map { offset in
            sharedPool[(base + offset) % sharedPool.count]
        }
    }
    let buildStart = ContinuousClock.now
    let builtSnapshot = KnowledgeGraphEngine.buildStructuralSnapshot(
        from: benchState, referencesByPaper: benchRefs)
    let buildElapsed = ContinuousClock.now - buildStart

    print(
        "[KG Benchmark 200p/1000e] buildStructural=\(buildElapsed), "
            + "pprCold=\(coldElapsed), csrBuild=\(indexBuildElapsed), pprCompact=\(compactPPRElapsed), "
            + "builtEdges=\(builtSnapshot.edges.count)")

    #expect(run1 == run2)
    #expect(run1 == runCompact)
    #expect(run1.count == 12)
    #expect(coldElapsed < .milliseconds(500))
    #expect(compactPPRElapsed < .milliseconds(100))
    #expect(builtSnapshot.nodes.count == 200)
    // Same-shelf direct citation (index 4, shelf 0) should outrank cross-shelf citation (index 1, shelf 1).
    let idxSameShelf = run1.firstIndex { $0.paperID == paperIDs[4] }
    let idxCrossShelf = run1.firstIndex { $0.paperID == paperIDs[1] }
    if let same = idxSameShelf, let cross = idxCrossShelf {
        #expect(same < cross)
    }
}

@Test func invertedIndexBibliographicCouplingMatchesExactJaccardAndThresholds() {
    let pA = Paper(
        id: UUID(), title: "Paper Alpha", digest: "a", originalPath: "a.pdf",
        pageCount: 8, blocks: [], warnings: [], canReflow: false)
    let pB = Paper(
        id: UUID(), title: "Paper Beta", digest: "b", originalPath: "b.pdf",
        pageCount: 8, blocks: [], warnings: [], canReflow: false)
    let pC = Paper(
        id: UUID(), title: "Paper Gamma", digest: "c", originalPath: "c.pdf",
        pageCount: 8, blocks: [], warnings: [], canReflow: false)
    let pD = Paper(
        id: UUID(), title: "Paper Delta", digest: "d", originalPath: "d.pdf",
        pageCount: 8, blocks: [], warnings: [], canReflow: false)

    var state = LibraryState()
    state.papers = [pA, pB, pC, pD]

    let r1 = "Author (2020). \"Shared Reference One.\" arXiv:2001.00001."
    let r2 = "Author (2020). \"Shared Reference Two.\" arXiv:2001.00002."
    let r3 = "Author (2020). \"Shared Reference Three.\" arXiv:2001.00003."
    let r4 = "Author (2021). \"Unique Reference Four.\" arXiv:2101.00004."
    let r5 = "Author (2021). \"Unique Reference Five.\" arXiv:2101.00005."

    let refs: [UUID: [String]] = [
        pA.id: [r1, r2, r3, r4],
        pB.id: [r1, r2, r3, r5],
        pC.id: [r1, r5],  // shares 1 ref with A (<2, no edge), 2 refs with B (r1, r5 -> edge)
        pD.id: [r1, r1, r1],  // duplicate same ref in one paper must deduplicate to count=1 (<2, no edge)
    ]

    let snapshot = KnowledgeGraphEngine.buildStructuralSnapshot(from: state, referencesByPaper: refs)
    let couplingEdges = snapshot.edges.filter { $0.relation == .bibliographicCoupling }

    // Exactly 2 pairs coupled: (A, B) and (B, C) => 4 directed edges.
    #expect(couplingEdges.count == 4)

    let edgeAB = couplingEdges.first {
        $0.sourceID == KnowledgeGraphNode.paperNodeID(pA.id)
            && $0.targetID == KnowledgeGraphNode.paperNodeID(pB.id)
    }
    #expect(edgeAB != nil)
    #expect(edgeAB?.evidenceQuote == "共同引用 3 篇文献")
    let expectedABWeight = min(1.15, 0.55 + 3.0 * 0.1 + (3.0 / 5.0) * 0.4)
    #expect(edgeAB?.weight == expectedABWeight)

    let edgeBC = couplingEdges.first {
        $0.sourceID == KnowledgeGraphNode.paperNodeID(pB.id)
            && $0.targetID == KnowledgeGraphNode.paperNodeID(pC.id)
    }
    #expect(edgeBC != nil)
    #expect(edgeBC?.evidenceQuote == "共同引用 2 篇文献")
    let expectedBCWeight = min(1.15, 0.55 + 2.0 * 0.1 + (2.0 / 4.0) * 0.4)
    #expect(edgeBC?.weight == expectedBCWeight)

    // Neither (A, C) nor anything involving D should be coupled.
    #expect(
        !couplingEdges.contains {
            $0.sourceID == KnowledgeGraphNode.paperNodeID(pA.id)
                && $0.targetID == KnowledgeGraphNode.paperNodeID(pC.id)
        })
    #expect(
        !couplingEdges.contains {
            $0.sourceID == KnowledgeGraphNode.paperNodeID(pD.id)
                || $0.targetID == KnowledgeGraphNode.paperNodeID(pD.id)
        })
}

@Test func incrementalWritesAndPersistentPDFReferenceCacheSurviveColdReopen() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let paper1 = UUID()
    let paper2 = UUID()
    let note1 = UUID()
    let note2 = UUID()
    let hash1 = "rev-hash-1"
    let hash2 = "rev-hash-2"

    let paperNode1 = KnowledgeGraphNode(
        id: KnowledgeGraphNode.paperNodeID(paper1), kind: .paper, label: "Paper 1", paperID: paper1)
    let entityA = KnowledgeGraphNode(
        id: KnowledgeGraphNode.entityNodeID("flashattention2"), kind: .entity, entityType: .method,
        label: "FlashAttention-2")
    let entityB = KnowledgeGraphNode(
        id: KnowledgeGraphNode.entityNodeID("flashattention1"), kind: .entity, entityType: .method,
        label: "FlashAttention-1")
    let semEdge = KnowledgeGraphEdge(
        sourceID: entityA.id, targetID: entityB.id, layer: .semantic, relation: .improvesOver,
        weight: 1.3, evidencePaperID: paper1, evidenceNoteID: note1,
        evidenceQuote: "FA2 improves FA1", sourceRevisionHash: hash1)

    let store = KnowledgeGraphStore(root: root)
    _ = try await store.saveStructuralSnapshot(
        KnowledgeGraphSnapshot(nodes: [paperNode1], edges: [], fingerprint: "fp-inc"),
        validPaperIDs: [paper1],
        validNoteHashes: [note1: hash1, note2: hash2])
    _ = try await store.mergeSemantic(
        nodes: [entityA, entityB], edges: [semEdge],
        validNoteHashes: [note1: hash1, note2: hash2], scannedHashes: [hash1])

    // 1. Incremental scanned-hash write & targeted semantic edge dismissal.
    let incStart = ContinuousClock.now
    let afterScan = try await store.recordScannedNoteHashes(
        [hash2], validNoteHashes: [note1: hash1, note2: hash2])
    let afterDismiss = try await store.dismissSemanticEdge(id: semEdge.id)
    let incElapsed = ContinuousClock.now - incStart
    print("[KG Benchmark] incremental recordScannedNoteHashes + dismissSemanticEdge = \(incElapsed)")

    #expect(afterScan.scannedNoteHashes == Set([hash1, hash2]))
    #expect(afterDismiss.dismissedEdgeIDs.contains(semEdge.id))
    #expect(afterDismiss.edges.isEmpty)
    // Both entityA and entityB became orphaned after dismissing the sole semantic edge; paperNode1 stays.
    #expect(afterDismiss.nodes.map(\.id) == [paperNode1.id])

    // 2. Persistent PDF reference cache round-trip across cold reopen.
    let sampleRefs = [
        "Vaswani et al. (2017). \"Attention Is All You Need.\" arXiv:1706.03762.",
        "Dao et al. (2022). \"FlashAttention.\" arXiv:2205.14135.",
    ]
    await store.savePDFReferenceCache([
        (paperID: paper1, digest: "digest-p1-v1", references: sampleRefs),
        (paperID: paper2, digest: "digest-p2-v1", references: []),
    ])

    // Simulate cold app restart with a fresh `KnowledgeGraphStore` instance.
    let reopened = KnowledgeGraphStore(root: root)
    let reloadedSnapshot = try await reopened.loadSnapshot()
    #expect(reloadedSnapshot == afterDismiss)

    let cachedMap = await reopened.loadPDFReferenceCache(validPaperDigests: [
        paper1: "digest-p1-v1",
        paper2: "digest-p2-v2",  // digest changed -> must be invalidated
    ])
    #expect(cachedMap[paper1] == sampleRefs)
    #expect(cachedMap[paper2] == nil)
    #expect(await reopened.cachedPDFReferences(for: paper1, digest: "digest-p1-v1") == sampleRefs)
    #expect(await reopened.cachedPDFReferences(for: paper1, digest: "wrong-digest") == nil)
}

@Test func corruptedKnowledgeGraphStoreAutoRecoversOnRebuild() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let dbDir = root.appendingPathComponent("DerivedIndexes", isDirectory: true)
    try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
    let dbURL = dbDir.appendingPathComponent("knowledge_graph.sqlite")
    try Data("NOT A VALID SQLITE DATABASE HEADER CORRUPTED BYTES".utf8).write(to: dbURL)

    let store = KnowledgeGraphStore(root: root)
    let paperID = UUID()
    let structural = KnowledgeGraphSnapshot(
        nodes: [
            KnowledgeGraphNode(
                id: KnowledgeGraphNode.paperNodeID(paperID), kind: .paper,
                label: "Recovered Paper", paperID: paperID)
        ],
        edges: [],
        fingerprint: "recovered-fp")
    let saved = try await store.saveStructuralSnapshot(
        structural, validPaperIDs: [paperID], validNoteHashes: [:])
    #expect(saved.nodes.count == 1)
    let reloaded = try await store.loadSnapshot()
    #expect(reloaded.fingerprint == "recovered-fp")
    #expect(reloaded.nodes.count == 1)

    // Verify all TEXT columns are stored with SQLite TEXT affinity (not BLOB).
    let rawHandle = SQLitePersistentHandle(url: dbURL) { _ in }
    defer { rawHandle.close() }
    let nodeIDType = try rawHandle.withDatabase { db in
        try SQLiteHelpers.prepare(db, "SELECT typeof(id) FROM kg_nodes LIMIT 1") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { return "" }
            return SQLiteHelpers.columnText(stmt, column: 0) ?? ""
        }
    }
    let metaKeyType = try rawHandle.withDatabase { db in
        try SQLiteHelpers.prepare(db, "SELECT typeof(key) FROM kg_meta LIMIT 1") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { return "" }
            return SQLiteHelpers.columnText(stmt, column: 0) ?? ""
        }
    }
    #expect(nodeIDType == "text")
    #expect(metaKeyType == "text")
}

@Test func corruptedLibraryFTSIndexAutoRebuildsAndBatchReplaces() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ftsURL = root.appendingPathComponent("DerivedIndexes/search.sqlite")
    try FileManager.default.createDirectory(
        at: ftsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("CORRUPTED_FTS5_HEADER_BYTES_NOT_A_DATABASE".utf8).write(to: ftsURL)

    let index = LibraryFTSIndex(url: ftsURL)
    #expect(index.isAvailable)
    let p1 = UUID()
    let p2 = UUID()
    index.replaceBatch(
        removing: [],
        upserting: [
            .init(
                paperID: p1, title: "Attention Is All You Need",
                passages: [(nil, 0, "Transformer self-attention replaces recurrence.")],
                fingerprint: "fp1"),
            .init(
                paperID: p2, title: "FlashAttention Fast Exact Attention",
                passages: [(nil, 0, "IO-aware tiling minimizes HBM reads and writes.")],
                fingerprint: "fp2"),
        ])
    let hits = index.search(terms: ["tiling"], limit: 5)
    #expect(hits.map(\.paperID) == [p2])
    #expect(index.storedFingerprint(for: p1) == "fp1")
}
