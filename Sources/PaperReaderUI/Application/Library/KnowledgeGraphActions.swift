import Foundation
import PDFKit
import PaperReaderKit

public struct KnowledgeGraphExplorationResult: Sendable, Equatable {
    public let seedPaperIDs: [UUID]
    public let directNeighbors: [KnowledgeGraphNeighbor]
    public let multiHopHits: [KnowledgeGraphPPRHit]
}

/// Thread-safe in-memory cache of extracted PDF trailing reference lines keyed by `paper.digest`,
/// preventing repeated PDFKit document opens across incremental knowledge-graph refreshes.
private final class PDFReferenceEntryCache: @unchecked Sendable {
    static let shared = PDFReferenceEntryCache()
    private let lock = NSLock()
    private var entriesByDigest: [String: [String]] = [:]

    func entries(forDigest digest: String) -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        return entriesByDigest[digest]
    }

    func store(_ entries: [String], forDigest digest: String) {
        lock.lock()
        defer { lock.unlock() }
        if entriesByDigest.count >= 512 {
            entriesByDigest.removeAll(keepingCapacity: true)
        }
        entriesByDigest[digest] = entries
    }
}

/// Thread-safe in-memory cache of the prebuilt CSR `CompactGraphIndex` so repeated PPR queries
/// over an unchanged `KnowledgeGraphSnapshot` skip graph index reconstruction.
private final class CompactGraphIndexCache: @unchecked Sendable {
    private struct Key: Equatable {
        let fingerprint: String
        let nodeCount: Int
        let edgeCount: Int
        let dismissedCount: Int
        let firstEdgeID: String?
        let lastEdgeID: String?
    }

    static let shared = CompactGraphIndexCache()
    private let lock = NSLock()
    private var cachedKey: Key?
    private var cachedIndex: KnowledgeGraphEngine.CompactGraphIndex?

    func index(for snapshot: KnowledgeGraphSnapshot) -> KnowledgeGraphEngine.CompactGraphIndex {
        let key = Key(
            fingerprint: snapshot.fingerprint,
            nodeCount: snapshot.nodes.count,
            edgeCount: snapshot.edges.count,
            dismissedCount: snapshot.dismissedEdgeIDs.count,
            firstEdgeID: snapshot.edges.first?.id,
            lastEdgeID: snapshot.edges.last?.id)
        lock.lock()
        if cachedKey == key, let cachedIndex {
            lock.unlock()
            return cachedIndex
        }
        lock.unlock()

        let built = KnowledgeGraphEngine.buildCompactIndex(for: snapshot)
        lock.lock()
        cachedKey = key
        cachedIndex = built
        lock.unlock()
        return built
    }

    func invalidate() {
        lock.lock()
        cachedKey = nil
        cachedIndex = nil
        lock.unlock()
    }
}

extension ReaderModel {
    /// Incrementally synchronizes the deterministic structural knowledge graph (`DerivedIndexes/knowledge_graph.sqlite`)
    /// whenever the library fingerprint changes, preserving valid bi-temporal semantic edges.
    @discardableResult
    public func refreshKnowledgeGraph(force: Bool = false) async -> KnowledgeGraphSnapshot {
        let snapshotState = state
        let snapshotPending = pendingImportIDs
        let snapshotRevision = stateRevision
        let fingerprint: String
        if let cached = knowledgeGraphFingerprintCache,
            cached.revision == snapshotRevision,
            cached.pending == snapshotPending
        {
            fingerprint = cached.fingerprint
        } else {
            let computed = await Task.detached(priority: .utility) {
                KnowledgeGraphEngine.libraryFingerprint(for: snapshotState, excluding: snapshotPending)
            }.value
            if stateRevision == snapshotRevision, pendingImportIDs == snapshotPending {
                knowledgeGraphFingerprintCache = (snapshotRevision, snapshotPending, computed)
            }
            fingerprint = computed
        }
        if !force, knowledgeGraphSnapshot.fingerprint == fingerprint, !knowledgeGraphSnapshot.nodes.isEmpty {
            return knowledgeGraphSnapshot
        }
        if !force, let loaded = try? await knowledgeGraph.loadSnapshot(),
            loaded.fingerprint == fingerprint, !loaded.nodes.isEmpty
        {
            knowledgeGraphSnapshot = loaded
            CompactGraphIndexCache.shared.invalidate()
            return loaded
        }

        var uncachedPDFDigests: [UUID: String] = [:]
        for paper in snapshotState.papers where !snapshotPending.contains(paper.id) && paper.pageCount > 0 {
            if paper.blocks.isEmpty, PDFReferenceEntryCache.shared.entries(forDigest: paper.digest) == nil {
                uncachedPDFDigests[paper.id] = paper.digest
            }
        }
        let persistedPDFRefs = await knowledgeGraph.loadPDFReferenceCache(validPaperDigests: uncachedPDFDigests)

        let snapshotRoot = root
        let buildOutput = await Task.detached(priority: .utility) {
            let extraction = Self.extractCachedReferenceEntries(
                from: snapshotState, root: snapshotRoot, excluding: snapshotPending,
                persistedPDFRefs: persistedPDFRefs)
            let structural = KnowledgeGraphEngine.buildStructuralSnapshot(
                from: snapshotState, referencesByPaper: extraction.referencesByPaper, excluding: snapshotPending)
            let validPaperIDs = Set(snapshotState.papers.filter { !snapshotPending.contains($0.id) }.map(\.id))
            let validNoteHashes = Self.activeNoteRevisionHashes(in: snapshotState)
            return (structural, validPaperIDs, validNoteHashes, extraction.newlyExtractedPDFRefs)
        }.value

        if !buildOutput.3.isEmpty {
            await knowledgeGraph.savePDFReferenceCache(buildOutput.3)
        }
        let merged =
            (try? await knowledgeGraph.saveStructuralSnapshot(
                buildOutput.0, validPaperIDs: buildOutput.1, validNoteHashes: buildOutput.2))
            ?? buildOutput.0
        knowledgeGraphSnapshot = merged
        CompactGraphIndexCache.shared.invalidate()
        return merged
    }

    public func knowledgeGraphNeighbors(for paperID: UUID, limit: Int = 8) async -> [KnowledgeGraphNeighbor] {
        let snapshot = await refreshKnowledgeGraph()
        return await Task.detached(priority: .userInitiated) {
            KnowledgeGraphEngine.neighbors(of: paperID, in: snapshot, limit: limit)
        }.value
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
        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedQuery.isEmpty {
            let activePapers = state.papers.filter { !pendingImportIDs.contains($0.id) }
            let lexWeight = implicitFeedbackProfile.lexicalWeightMultiplier(shelfID: resolvedShelfID)
            let semWeight = implicitFeedbackProfile.semanticWeightMultiplier(shelfID: resolvedShelfID)
            if let matches = try? await paperSearchIndex.search(
                trimmedQuery, papers: activePapers, limit: 5, lexicalWeight: lexWeight, semanticWeight: semWeight)
            {
                for (rank, hit) in matches.enumerated() {
                    let weight = 1.0 / Double(1 + rank)
                    let nodeID = KnowledgeGraphNode.paperNodeID(hit.paperID)
                    seeds[nodeID, default: 0] += weight
                    if !seedPaperIDs.contains(hit.paperID) { seedPaperIDs.append(hit.paperID) }
                }
            }
        }

        let initialSeeds = seeds
        let relMultipliers = implicitFeedbackProfile.graphRelationWeightMultipliers(shelfID: resolvedShelfID)
        let clampedDepth = max(1, min(2, depth))
        let computed = await Task.detached(priority: .userInitiated) {
            var localSeeds = initialSeeds
            if !trimmedQuery.isEmpty {
                // Also seed matching semantic entity nodes scoped to the active shelf (or global).
                let queryKey = KnowledgeGraphEngine.canonicalEntityKey(trimmedQuery)
                if queryKey.count >= 2 {
                    for node in snapshot.nodes where node.kind == .entity {
                        if let resolvedShelfID, let nodeShelf = node.shelfID, nodeShelf != resolvedShelfID {
                            continue
                        }
                        let nodeKey = KnowledgeGraphEngine.canonicalEntityKey(node.label)
                        if nodeKey.contains(queryKey) || queryKey.contains(nodeKey) {
                            localSeeds[node.id, default: 0] += 0.9
                        }
                    }
                }
            }
            let direct =
                paperID.map {
                    KnowledgeGraphEngine.neighbors(of: $0, in: snapshot, allowedRelations: allowed, limit: limit)
                } ?? []
            let compactIndex = CompactGraphIndexCache.shared.index(for: snapshot)
            let ppr = KnowledgeGraphEngine.personalizedPageRank(
                seeds: localSeeds, in: compactIndex, maxHops: clampedDepth,
                allowedRelations: allowed, relationWeightMultipliers: relMultipliers,
                preferredShelfID: resolvedShelfID, limit: limit)
            return (direct, ppr)
        }.value

        return KnowledgeGraphExplorationResult(
            seedPaperIDs: seedPaperIDs, directNeighbors: computed.0, multiHopHits: computed.1)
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
            CompactGraphIndexCache.shared.invalidate()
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
                knowledgeGraphSnapshot = try await knowledgeGraph.replaceSemanticLayer(
                    nodes: consolidated.nodes.filter { $0.kind == .entity },
                    edges: consolidated.edges.filter { $0.layer == .semantic },
                    validNoteHashes: validHashes)
                CompactGraphIndexCache.shared.invalidate()
            }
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
            CompactGraphIndexCache.shared.invalidate()
        }
        return knowledgeGraphSnapshot
    }

    /// Wipes the disposable knowledge graph database (including semantic claims & tombstones)
    /// and rebuilds the deterministic structural skeleton from the main library.
    public func resetKnowledgeGraph() async {
        await knowledgeGraph.reset()
        knowledgeGraphSnapshot = KnowledgeGraphSnapshot()
        CompactGraphIndexCache.shared.invalidate()
        _ = await refreshKnowledgeGraph(force: true)
        status = "已重建本地知识图谱"
    }

    public struct GraphExplorationPayload: Sendable {
        public let json: String
        public let truncated: Bool
        public let registeredPaperIDs: Set<UUID>
        public let recalledNotes: [ReadingNote]
    }

    /// Serializes a `KnowledgeGraphExplorationResult` into a byte-bounded JSON tool response shared by
    /// both `LibraryAgent` and the paper-level assistant, avoiding duplicate row formatting.
    public func buildGraphExplorationPayload(
        exploration: KnowledgeGraphExplorationResult,
        activeShelfID: UUID?,
        maxBytes: Int,
        includeSeedPaperIDs: Bool,
        nonEmptyHint: String
    ) throws -> GraphExplorationPayload {
        var registered = Set(exploration.seedPaperIDs)
        var recalledNotes: [ReadingNote] = []
        var recalledNoteIDs = Set<UUID>()
        let noteByID = Dictionary(
            uniqueKeysWithValues: state.readingNotes
                .filter { $0.deletedAt == nil }
                .map { ($0.id, $0) })
        var rows: [[String: Any]] = []
        var seenPaperIDs = Set<UUID>()
        for neighbor in exploration.directNeighbors {
            var row: [String: Any] = [
                "result_id": neighbor.id,
                "node_kind": neighbor.node.kind.rawValue,
                "title": neighbor.node.label,
                "relation": neighbor.relation.rawValue,
                "relation_label": neighbor.relation.displayTitle,
                "direction": neighbor.direction.rawValue,
                "hops": 1,
            ]
            if let targetPaperID = neighbor.node.paperID {
                row["paper_id"] = targetPaperID.uuidString
                registered.insert(targetPaperID)
                seenPaperIDs.insert(targetPaperID)
                if let activeShelfID,
                    let targetShelf = state.paperShelfIDs[targetPaperID.uuidString],
                    targetShelf != activeShelfID
                {
                    row["cross_shelf"] = true
                }
            }
            if let noteID = neighbor.evidenceNoteID, let note = noteByID[noteID],
                recalledNoteIDs.insert(noteID).inserted
            {
                recalledNotes.append(note)
            }
            if let page = neighbor.evidencePage { row["source_page"] = page }
            if let quote = neighbor.evidenceQuote { row["evidence"] = quote }
            rows.append(row)
        }
        for hit in exploration.multiHopHits {
            if let pid = hit.paperID, seenPaperIDs.contains(pid) { continue }
            var row: [String: Any] = [
                "result_id": hit.nodeID,
                "title": hit.label,
                "hops": hit.hops,
                "score": (hit.score * 1000).rounded() / 1000,
                "via": hit.viaRelations.map(\.displayTitle).joined(separator: " → "),
            ]
            if let pid = hit.paperID {
                row["paper_id"] = pid.uuidString
                registered.insert(pid)
                seenPaperIDs.insert(pid)
                if let activeShelfID,
                    let targetShelf = state.paperShelfIDs[pid.uuidString],
                    targetShelf != activeShelfID
                {
                    row["cross_shelf"] = true
                }
            }
            rows.append(row)
        }
        var truncated = false
        func buildPayload(_ currentRows: [[String: Any]]) -> [String: Any] {
            var body: [String: Any] = [
                "ok": true,
                "data_only": true,
                "results": currentRows,
                "truncated": truncated,
                "message": currentRows.isEmpty
                    ? "当前本地图谱中未找到直接或二跳关联论文。"
                    : "已从本地学术图谱召回 \(currentRows.count) 条关联线索；\(nonEmptyHint)",
            ]
            if includeSeedPaperIDs {
                body["seed_paper_ids"] = exploration.seedPaperIDs.map(\.uuidString)
            }
            return body
        }
        var data = try JSONSerialization.data(withJSONObject: buildPayload(rows), options: [.sortedKeys])
        while data.count > maxBytes, !rows.isEmpty {
            rows.removeLast()
            truncated = true
            data = try JSONSerialization.data(withJSONObject: buildPayload(rows), options: [.sortedKeys])
        }
        return GraphExplorationPayload(
            json: String(decoding: data, as: UTF8.self),
            truncated: truncated,
            registeredPaperIDs: registered,
            recalledNotes: recalledNotes)
    }

    nonisolated private static func activeNoteRevisionHashes(in state: LibraryState) -> [UUID: String] {
        Dictionary(
            uniqueKeysWithValues: state.readingNotes
                .filter { $0.deletedAt == nil }
                .map { ($0.id, KnowledgeGraphEngine.noteRevisionHash(for: $0)) })
    }

    nonisolated private static func extractCachedReferenceEntries(
        from state: LibraryState,
        root: URL,
        excluding pending: Set<UUID>,
        persistedPDFRefs: [UUID: [String]]
    ) -> (
        referencesByPaper: [UUID: [String]],
        newlyExtractedPDFRefs: [(paperID: UUID, digest: String, references: [String])]
    ) {
        var result: [UUID: [String]] = [:]
        var newlyExtracted: [(paperID: UUID, digest: String, references: [String])] = []
        for paper in state.papers where !pending.contains(paper.id) {
            var entries: [String] = paper.blocks.suffix(80).compactMap { block -> String? in
                let trimmed = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.count >= 24, trimmed.count <= 600 else { return nil }
                return Self.looksLikeReferenceEntry(trimmed) ? trimmed : nil
            }
            // For pure-original PDFs without extracted blocks, check memory cache -> persisted SQLite
            // `kg_pdf_refs` cache -> fallback to scanning the last 3 PDF pages once per immutable digest.
            if entries.isEmpty, paper.pageCount > 0 {
                if let cached = PDFReferenceEntryCache.shared.entries(forDigest: paper.digest) {
                    entries = cached
                } else if let persisted = persistedPDFRefs[paper.id] {
                    entries = persisted
                    PDFReferenceEntryCache.shared.store(persisted, forDigest: paper.digest)
                } else {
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
                    PDFReferenceEntryCache.shared.store(entries, forDigest: paper.digest)
                    newlyExtracted.append((paperID: paper.id, digest: paper.digest, references: entries))
                }
            }
            if !entries.isEmpty {
                result[paper.id] = entries
            }
        }
        return (result, newlyExtracted)
    }

    nonisolated private static func looksLikeReferenceEntry(_ text: String) -> Bool {
        text.contains("arXiv:") || text.contains("arxiv.org")
            || text.contains("10.") || text.first == "["
            || text.contains("(20") || text.contains("(19")
    }
}
