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

    // Shelf-isolated implicit graph relation feedback modulates PPR multipliers.
    var feedback = ImplicitFeedbackProfile()
    let now = Date()
    for _ in 0..<4 {
        feedback.recordGraphRelation(.comparedWith, dismissed: false, shelfID: shelfA, at: now)
        feedback.recordGraphRelation(.sharedAuthor, dismissed: true, shelfID: shelfA, at: now)
    }
    let multA = feedback.graphRelationWeightMultipliers(shelfID: shelfA, at: now)
    let multB = feedback.graphRelationWeightMultipliers(shelfID: shelfB, at: now)
    #expect((multA[.comparedWith] ?? 1.0) > 1.0)
    #expect((multA[.sharedAuthor] ?? 1.0) < 1.0)
    #expect(multB.isEmpty)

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
