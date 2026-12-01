import Foundation
import PDFKit
import PaperReaderKit

public struct KnowledgeGraphExplorationResult: Sendable, Equatable {
    public let seedPaperIDs: [UUID]
    public let directNeighbors: [KnowledgeGraphNeighbor]
    public let multiHopHits: [KnowledgeGraphPPRHit]
}

extension ReaderModel {
    /// Incrementally synchronizes the deterministic structural knowledge graph (`DerivedIndexes/knowledge_graph.sqlite`)
    /// whenever the library fingerprint changes, preserving valid bi-temporal semantic edges.
    @discardableResult
    public func refreshKnowledgeGraph(force: Bool = false) async -> KnowledgeGraphSnapshot {
        let fingerprint = KnowledgeGraphEngine.libraryFingerprint(for: state, excluding: pendingImportIDs)
        if !force, knowledgeGraphSnapshot.fingerprint == fingerprint, !knowledgeGraphSnapshot.nodes.isEmpty {
            return knowledgeGraphSnapshot
        }
        if !force, let loaded = try? await knowledgeGraph.loadSnapshot(),
            loaded.fingerprint == fingerprint, !loaded.nodes.isEmpty
        {
            knowledgeGraphSnapshot = loaded
            return loaded
        }
        let referencesByPaper = Self.extractCachedReferenceEntries(
            from: state, root: root, excluding: pendingImportIDs)
        let structural = KnowledgeGraphEngine.buildStructuralSnapshot(
            from: state, referencesByPaper: referencesByPaper, excluding: pendingImportIDs)
        let validPaperIDs = Set(state.papers.filter { !pendingImportIDs.contains($0.id) }.map(\.id))
        let validNoteHashes = Self.activeNoteRevisionHashes(in: state)
        let merged =
            (try? await knowledgeGraph.saveStructuralSnapshot(
                structural, validPaperIDs: validPaperIDs, validNoteHashes: validNoteHashes))
            ?? structural
        knowledgeGraphSnapshot = merged
        return merged
    }

    public func knowledgeGraphNeighbors(for paperID: UUID, limit: Int = 8) async -> [KnowledgeGraphNeighbor] {
        let snapshot = await refreshKnowledgeGraph()
        return KnowledgeGraphEngine.neighbors(of: paperID, in: snapshot, limit: limit)
    }

    public func exploreKnowledgeGraph(
        paperID: UUID?, query: String?, depth: Int = 2,
        relations: [KnowledgeGraphEdge.Relation]? = nil, shelfID: UUID? = nil, limit: Int = 10
    ) async -> KnowledgeGraphExplorationResult {
        let snapshot = await refreshKnowledgeGraph()
        let allowed = relations.map(Set.init)
        let resolvedShelfID = shelfID ?? paperID.flatMap { state.paperShelfIDs[$0.uuidString] } ?? activeShelfID
        var seeds: [String: Double] = [:]
        var seedPaperIDs: [UUID] = []

        if let paperID, state.papers.contains(where: { $0.id == paperID && !pendingImportIDs.contains($0.id) }) {
            seeds[KnowledgeGraphNode.paperNodeID(paperID)] = 1.0
            seedPaperIDs.append(paperID)
        }
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let activePapers = state.papers.filter { !pendingImportIDs.contains($0.id) }
            let lexWeight = implicitFeedbackProfile.lexicalWeightMultiplier(shelfID: resolvedShelfID)
            let semWeight = implicitFeedbackProfile.semanticWeightMultiplier(shelfID: resolvedShelfID)
            if let matches = try? await paperSearchIndex.search(
                query, papers: activePapers, limit: 5, lexicalWeight: lexWeight, semanticWeight: semWeight)
            {
                for (rank, hit) in matches.enumerated() {
                    let weight = 1.0 / Double(1 + rank)
                    let nodeID = KnowledgeGraphNode.paperNodeID(hit.paperID)
                    seeds[nodeID, default: 0] += weight
                    if !seedPaperIDs.contains(hit.paperID) { seedPaperIDs.append(hit.paperID) }
                }
            }
            // Also seed matching semantic entity nodes scoped to the active shelf (or global).
            let queryKey = KnowledgeGraphEngine.canonicalEntityKey(query)
            if queryKey.count >= 2 {
                for node in snapshot.nodes where node.kind == .entity {
                    if let resolvedShelfID, let nodeShelf = node.shelfID, nodeShelf != resolvedShelfID {
                        continue
                    }
                    let nodeKey = KnowledgeGraphEngine.canonicalEntityKey(node.label)
                    if nodeKey.contains(queryKey) || queryKey.contains(nodeKey) {
                        seeds[node.id, default: 0] += 0.9
                    }
                }
            }
        }

        let direct =
            paperID.map {
                KnowledgeGraphEngine.neighbors(of: $0, in: snapshot, allowedRelations: allowed, limit: limit)
            } ?? []
        let relMultipliers = implicitFeedbackProfile.graphRelationWeightMultipliers(shelfID: resolvedShelfID)
        let ppr = KnowledgeGraphEngine.personalizedPageRank(
            seeds: seeds, in: snapshot, maxHops: max(1, min(2, depth)),
            allowedRelations: allowed, relationWeightMultipliers: relMultipliers,
            preferredShelfID: resolvedShelfID, limit: limit)
        return KnowledgeGraphExplorationResult(
            seedPaperIDs: seedPaperIDs, directNeighbors: direct, multiHopHits: ppr)
    }

    /// M3: Incrementally extracts grounded bi-temporal semantic academic claims from a paper's
    /// reading notes / close-reading summary using `fastModelSettings`.
    @discardableResult
    public func extractSemanticGraphClaims(for paperID: UUID) async throws -> Int {
        guard let paper = paper(byID: paperID) else { return 0 }
        let notes = state.readingNotes.filter { $0.paperID == paperID && $0.deletedAt == nil }
        guard !notes.isEmpty else { return 0 }
        let config = fastModelSettings
        let key = try await modelKey(for: config)
        guard !key.isEmpty else { throw ReaderError.message("请在设置中连接模型服务。") }

        let snapshot = await refreshKnowledgeGraph()
        let existingNoteHashes = Set(
            snapshot.activeEdges
                .filter { $0.layer == .semantic && $0.evidencePaperID == paperID }
                .compactMap(\.sourceRevisionHash)
        ).union(snapshot.scannedNoteHashes)
        let pendingNotes = notes.filter { !existingNoteHashes.contains(KnowledgeGraphEngine.noteRevisionHash(for: $0)) }
        guard !pendingNotes.isEmpty else { return 0 }

        let shelfID = state.paperShelfIDs[paperID.uuidString]
        let validHashes = Self.activeNoteRevisionHashes(in: state)
        let proceduralHint = proceduralProfile.semanticGraphHint(shelfID: shelfID)
        var addedEdgeCount = 0
        var emptyScannedHashes = Set<String>()

        for note in pendingNotes.prefix(4) {
            try Task.checkCancellation()
            let revHash = KnowledgeGraphEngine.noteRevisionHash(for: note)
            let body = String(ReadingNoteMemoryIndex.searchableBody(note.markdown).prefix(1_600))
            guard body.count >= 24 else {
                emptyScannedHashes.insert(revHash)
                continue
            }
            var prompt = """
                论文标题：\(PaperTitle.display(paper.title))
                读者笔记：
                \(body)
                """
            if let proceduralHint {
                prompt += "\n\n" + proceduralHint
            }
            let maxTokens = ModelCapabilities.resolve(config).structuredOutputTokenLimit(requested: 600)
            let raw = try await client.complete(
                settings: config, key: key,
                system: """
                    你是学术知识图谱抽取器。仅从给定的读者笔记中抽取明确出现的学术方法、数据集、任务或指标之间的强语义关系。
                    严格输出 JSON：{"claims":[{"source_entity":"实体A","source_type":"method|dataset|task|metric","relation":"improves_over|conflicts_with|evaluates_on|extends|reproduces","target_entity":"实体B","target_type":"method|dataset|task|metric","evidence_quote":"笔记中的简短原句依据"}]}。
                    evidence_quote 必须直接摘自上方读者笔记原文；若笔记中没有明确的实体对比、评测、扩展、复现或冲突论断，输出 {"claims":[]}。绝不臆造笔记未提及的实体或结论。
                    """, user: prompt, jsonOutput: true, maxOutputTokens: maxTokens)
            let parsed = KnowledgeGraphEngine.parseSemanticClaims(
                from: raw, sourcePaperID: paperID, sourceNote: note, shelfID: shelfID)
            if parsed.edges.isEmpty {
                emptyScannedHashes.insert(revHash)
                continue
            }
            knowledgeGraphSnapshot = try await knowledgeGraph.mergeSemantic(
                nodes: parsed.nodes, edges: parsed.edges, validNoteHashes: validHashes,
                scannedHashes: [revHash])
            addedEdgeCount += parsed.edges.count
        }
        if !emptyScannedHashes.isEmpty {
            knowledgeGraphSnapshot =
                (try? await knowledgeGraph.recordScannedNoteHashes(emptyScannedHashes, validNoteHashes: validHashes))
                ?? knowledgeGraphSnapshot
        }
        if addedEdgeCount > 0 {
            let consolidated = await KnowledgeGraphEngine.consolidateSemanticEntities(
                in: knowledgeGraphSnapshot, encoder: DeviceSemanticEncoder.shared)
            if consolidated != knowledgeGraphSnapshot {
                knowledgeGraphSnapshot = try await knowledgeGraph.mergeSemantic(
                    nodes: consolidated.nodes.filter { $0.kind == .entity },
                    edges: consolidated.edges.filter { $0.layer == .semantic },
                    validNoteHashes: validHashes)
            }
            recordProceduralPositiveOutcome(.semanticGraphDismissed, shelfID: shelfID, target: "semantic_graph")
        }
        return addedEdgeCount
    }

    /// Permanently dismisses a semantic graph edge via a tombstone and feeds a negative signal
    /// into both `ImplicitFeedbackProfile` and `AgentProceduralMemory`.
    @discardableResult
    public func dismissSemanticGraphEdge(
        id edgeID: String, relation: KnowledgeGraphEdge.Relation, shelfID: UUID? = nil
    ) async -> KnowledgeGraphSnapshot {
        let resolvedShelf = shelfID ?? activeShelfID
        recordImplicitGraphRelation(relation, dismissed: true, shelfID: resolvedShelf)
        recordProceduralSignal(.semanticGraphDismissed, shelfID: resolvedShelf, target: "semantic_graph")
        if let updated = try? await knowledgeGraph.dismissSemanticEdge(id: edgeID) {
            knowledgeGraphSnapshot = updated
        }
        return knowledgeGraphSnapshot
    }

    /// Wipes the disposable knowledge graph database (including semantic claims & tombstones)
    /// and rebuilds the deterministic structural skeleton from the main library.
    public func resetKnowledgeGraph() async {
        await knowledgeGraph.reset()
        knowledgeGraphSnapshot = KnowledgeGraphSnapshot()
        _ = await refreshKnowledgeGraph(force: true)
        status = "已重建本地知识图谱"
    }

    private static func activeNoteRevisionHashes(in state: LibraryState) -> [UUID: String] {
        Dictionary(
            uniqueKeysWithValues: state.readingNotes
                .filter { $0.deletedAt == nil }
                .map { ($0.id, KnowledgeGraphEngine.noteRevisionHash(for: $0)) })
    }

    private static func extractCachedReferenceEntries(
        from state: LibraryState, root: URL, excluding pending: Set<UUID>
    ) -> [UUID: [String]] {
        var result: [UUID: [String]] = [:]
        for paper in state.papers where !pending.contains(paper.id) {
            var entries: [String] = paper.blocks.suffix(80).compactMap { block -> String? in
                let trimmed = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.count >= 24, trimmed.count <= 600 else { return nil }
                return Self.looksLikeReferenceEntry(trimmed) ? trimmed : nil
            }
            // For pure-original PDFs without extracted blocks, scan up to the last 3 PDF pages once.
            if entries.isEmpty, paper.pageCount > 0 {
                let pdfURL = root.appendingPathComponent(paper.originalPath)
                if let document = PDFDocument(url: pdfURL) {
                    let startPage = max(0, document.pageCount - 3)
                    for pageIndex in startPage..<document.pageCount {
                        guard let text = document.page(at: pageIndex)?.string else { continue }
                        for rawLine in text.components(separatedBy: .newlines) {
                            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard line.count >= 24, line.count <= 600, Self.looksLikeReferenceEntry(line) else {
                                continue
                            }
                            entries.append(line)
                            if entries.count >= 120 { break }
                        }
                        if entries.count >= 120 { break }
                    }
                }
            }
            if !entries.isEmpty {
                result[paper.id] = entries
            }
        }
        return result
    }

    private static func looksLikeReferenceEntry(_ text: String) -> Bool {
        text.contains("arXiv:") || text.contains("arxiv.org")
            || text.contains("10.") || text.first == "["
            || text.contains("(20") || text.contains("(19")
    }
}
