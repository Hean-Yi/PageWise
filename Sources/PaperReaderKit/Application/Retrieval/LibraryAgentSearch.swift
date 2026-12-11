import Foundation

public struct AgentSearchHit: Sendable {
    public var paperID: UUID
    public var title: String
    public var blockID: UUID?
    public var sourcePage: Int?
    public var excerpt: String
    public var score: Int
    public var matchedLexical: Bool?
    public var matchedSemantic: Bool?
}

struct AgentPassageIndex: Codable {
    struct Passage: Codable {
        let blockID: UUID?
        let sourcePage: Int?
        let text: String
    }

    var passages: [Passage] = []
    var postings: [String: [Int]] = [:]

    mutating func add(blockID: UUID?, sourcePage: Int?, text: String) {
        let index = passages.count
        passages.append(Passage(blockID: blockID, sourcePage: sourcePage, text: text))
        for word in LibraryAgentSearch.terms(text) { postings[word, default: []].append(index) }
    }
}

/// Lightweight per-paper metadata held in RAM (~120 bytes/paper). Full passage prose and inverted
/// postings stay on disk inside `LibraryFTSIndex` (`DerivedIndexes/search.sqlite`), saving
/// 400 MB–1 GB of RAM on 500–2000 paper libraries.
private struct IndexedPaperMeta {
    let title: String
    let foldedTitle: String
    let contentSignature: String
    let leadBlockID: UUID?
    let leadSourcePage: Int?
    let leadExcerpt: String
}

public actor LibraryAgentSearchIndex {
    private var entries: [UUID: IndexedPaperMeta] = [:]
    private var cachedPassagesByPaper: [UUID: [SemanticPassage]] = [:]
    private var cachedCorpus: [SemanticPassage] = []
    private var corpusDirty = true
    private var corpusRevision: UInt64 = 0
    private var ftsReconciled = false

    private let root: URL?

    private let fts: LibraryFTSIndex
    private let semantic: SemanticPassageIndex
    private var generation: UInt64 = 0

    private(set) var fallbackScanCount = 0
    private(set) var corpusBuildCount = 0
    var ftsWriteTransactionCount: Int { fts.writeTransactionCount }

    func semanticReconcileCount() async -> Int {
        await semantic.reconcileCount
    }

    public init(
        root: URL? = nil, encoder: (any SemanticTextEncoder)? = nil, minimumScore: Float? = nil
    ) {
        self.root = root
        fts = LibraryFTSIndex(url: root?.appendingPathComponent("DerivedIndexes/search.sqlite"))
        semantic = SemanticPassageIndex(
            encoder: encoder, cacheURL: root?.appendingPathComponent("DerivedIndexes/vectors.sqlite"),
            namespace: "papers", minimumScore: minimumScore)
    }

    /// O(1) metadata & sampled-block fingerprint so hot searches never hash every block's full text.
    private static func contentSignature(for paper: Paper) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        @inline(__always)
        func mix(_ value: UInt64) {
            hash ^= value
            hash &*= 1_099_511_628_211
        }
        @inline(__always)
        func mixUUID(_ id: UUID) {
            withUnsafeBytes(of: id.uuid) { bytes in
                mix(bytes.loadUnaligned(fromByteOffset: 0, as: UInt64.self))
                mix(bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            }
        }
        @inline(__always)
        func mixString(_ text: String) {
            for byte in text.utf8 { mix(UInt64(byte)) }
            mix(0xFF)
        }
        @inline(__always)
        func mixBlockSample(_ block: TextBlock) {
            mixUUID(block.id)
            mix(UInt64(bitPattern: Int64(block.sourcePage)))
            mix(block.richContent != nil ? 1 : 0)
            let utf8 = block.text.utf8
            let count = utf8.count
            mix(UInt64(count))
            var sampled = 0
            for byte in utf8 {
                mix(UInt64(byte))
                sampled += 1
                if sampled == 32 { break }
            }
            if count > 32 {
                let tailStart = utf8.index(utf8.endIndex, offsetBy: -32)
                for byte in utf8[tailStart...] { mix(UInt64(byte)) }
            }
        }
        mixString(paper.digest)
        mixString(paper.title)
        mix(UInt64(bitPattern: Int64(paper.pageCount)))
        let blockCount = paper.blocks.count
        mix(UInt64(blockCount))
        if blockCount <= 4 {
            for block in paper.blocks { mixBlockSample(block) }
        } else {
            mixBlockSample(paper.blocks[0])
            mixBlockSample(paper.blocks[blockCount / 2])
            mixBlockSample(paper.blocks[blockCount - 1])
        }
        if let html = paper.htmlReading {
            mix(1)
            if let editionID = html.editionID { mixUUID(editionID) }
            mixString(html.relativePath)
        } else {
            mix(0)
        }
        let pages = paper.readingPages
        mix(UInt64(pages.count))
        if let firstPage = pages.first { mixUUID(firstPage.id) }
        if let lastPage = pages.last, pages.count > 1 { mixUUID(lastPage.id) }
        return "\(paper.digest)|\(blockCount)|\(paper.pageCount)|\(String(hash, radix: 16))"
    }

    private static func makeMeta(
        for paper: Paper, signature: String,
        lead: (blockID: UUID?, sourcePage: Int?, text: String)?
    ) -> IndexedPaperMeta {
        IndexedPaperMeta(
            title: paper.title,
            foldedTitle: LibraryAgentSearch.fold(paper.title),
            contentSignature: signature,
            leadBlockID: lead?.blockID,
            leadSourcePage: lead?.sourcePage,
            leadExcerpt: lead.map { String($0.text.prefix(400)) } ?? "")
    }

    private static func semanticPassages(
        for paperID: UUID, extracted: [(blockID: UUID?, sourcePage: Int?, text: String)]
    ) -> [SemanticPassage] {
        extracted.enumerated().map { offset, passage in
            SemanticPassage(sourceID: paperID, chunk: offset, text: passage.text)
        }
    }

    private func ensureCorpus(
        papersByID: [UUID: Paper]? = nil
    ) -> (passages: [SemanticPassage], revision: UInt64) {
        if !corpusDirty {
            return (cachedCorpus, corpusRevision)
        }
        corpusBuildCount += 1
        var result: [SemanticPassage] = []
        for id in entries.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            if let cached = cachedPassagesByPaper[id] {
                result.append(contentsOf: cached)
                continue
            }
            let built: [SemanticPassage]
            if let paper = papersByID?[id], !paper.blocks.isEmpty,
                let extracted = try? LibraryAgentSearch.extractPassages(for: paper, root: nil), !extracted.isEmpty
            {
                built = Self.semanticPassages(for: id, extracted: extracted)
            } else {
                built = fts.passages(for: id).enumerated().map { offset, passage in
                    SemanticPassage(sourceID: id, chunk: offset, text: passage.text)
                }
            }
            cachedPassagesByPaper[id] = built
            result.append(contentsOf: built)
        }
        cachedCorpus = result
        corpusDirty = false
        return (cachedCorpus, corpusRevision)
    }

    public func warmVectors() async throws {
        guard await semantic.isAvailable() else { return }
        let corpus = ensureCorpus()
        try await semantic.prepare(corpus.passages, corpusRevision: corpus.revision)
    }

    private func changed() {
        generation &+= 1
        corpusRevision &+= 1
        corpusDirty = true
    }

    private func ingest(
        _ papers: [Paper], onlyMissing: Bool
    ) throws -> (upserts: [LibraryFTSIndex.BatchUpsert], didChange: Bool) {
        var batchUpserts: [LibraryFTSIndex.BatchUpsert] = []
        var didChange = false
        var storedFingerprints: [UUID: String]?
        for paper in papers {
            try Task.checkCancellation()
            if onlyMissing, entries[paper.id] != nil { continue }
            let signature = Self.contentSignature(for: paper)
            if !onlyMissing, entries[paper.id]?.contentSignature == signature { continue }
            if fts.isAvailable {
                let stored: String?
                if let cached = storedFingerprints {
                    stored = cached[paper.id]
                } else if papers.count > 4 {
                    let all = fts.allFingerprints()
                    storedFingerprints = all
                    stored = all[paper.id]
                } else {
                    stored = fts.storedFingerprint(for: paper.id)
                }
                if stored == signature {
                    let lead = fts.passage(for: paper.id, chunk: 0).map { ($0.blockID, $0.sourcePage, $0.text) }
                    entries[paper.id] = Self.makeMeta(for: paper, signature: signature, lead: lead)
                    cachedPassagesByPaper.removeValue(forKey: paper.id)
                    didChange = true
                    continue
                }
            }
            let extracted = try LibraryAgentSearch.extractPassages(for: paper, root: root)
            try Task.checkCancellation()
            entries[paper.id] = Self.makeMeta(for: paper, signature: signature, lead: extracted.first)
            cachedPassagesByPaper[paper.id] = Self.semanticPassages(for: paper.id, extracted: extracted)
            batchUpserts.append(
                LibraryFTSIndex.BatchUpsert(
                    paperID: paper.id, title: paper.title, passages: extracted, fingerprint: signature))
            didChange = true
        }
        return (batchUpserts, didChange)
    }

    /// Idle prewarming may race with a newer user query. It can only fill missing entries.
    public func prepareIfAbsent(_ paper: Paper) throws {
        try prepareBatchIfAbsent([paper])
    }

    /// Batches cold-start warmup indexing into a single SQLite write transaction.
    public func prepareBatchIfAbsent(_ papers: [Paper]) throws {
        try Task.checkCancellation()
        guard !papers.isEmpty else { return }
        let (upserts, didChange) = try ingest(papers, onlyMissing: true)
        if !upserts.isEmpty {
            fts.replaceBatch(removing: [], upserting: upserts)
        }
        if didChange { changed() }
    }

    public func discard(_ id: UUID) async {
        entries[id] = nil
        cachedPassagesByPaper.removeValue(forKey: id)
        fts.remove(paperID: id)
        changed()
        await semantic.removeSources([id])
    }

    var indexedPaperIDs: Set<UUID> { Set(entries.keys) }

    /// Pass a complete library snapshot. Deletions, edited source text and newly published passages
    /// are reconciled in a single SQLite transaction.
    public func refresh(_ papers: [Paper]) throws {
        try Task.checkCancellation()
        let live = Set(papers.map(\.id))
        let knownIDs: Set<UUID>
        if ftsReconciled {
            knownIDs = Set(entries.keys)
        } else {
            knownIDs = Set(entries.keys).union(fts.allPaperIDs())
            ftsReconciled = true
        }
        let staleIDs = knownIDs.subtracting(live)
        var didChange = false
        for id in staleIDs {
            if entries.removeValue(forKey: id) != nil { didChange = true }
            cachedPassagesByPaper.removeValue(forKey: id)
        }
        let (upserts, ingested) = try ingest(papers, onlyMissing: false)
        if ingested { didChange = true }
        if !staleIDs.isEmpty || !upserts.isEmpty {
            fts.replaceBatch(removing: Array(staleIDs), upserting: upserts)
            didChange = true
        }
        if didChange { changed() }
    }

    /// Unified three-way local retrieval fusing SQLite FTS5 BM25, 4-bit Core ML E5 semantic
    /// vectors, and (when provided) 1-2 hop Knowledge Graph Personalized PageRank via one RRF pipeline.
    public func search(
        _ query: String, papers: [Paper], excludingPaperIDs: Set<UUID> = [], limit: Int = 8,
        lexicalWeight: Double = 1.0, semanticWeight: Double = 1.0,
        graph: KnowledgeGraphSnapshot? = nil, graphWeight: Double = 0.65,
        preferredShelfID: UUID? = nil,
        relationWeightMultipliers: [KnowledgeGraphEdge.Relation: Double] = [:]
    ) async throws -> [AgentSearchHit] {
        try await searchInternal(
            query, papers: papers, excludingPaperIDs: excludingPaperIDs, limit: limit,
            lexicalWeight: lexicalWeight, semanticWeight: semanticWeight,
            graph: graph, graphWeight: graphWeight,
            preferredShelfID: preferredShelfID,
            relationWeightMultipliers: relationWeightMultipliers,
            allowRetryOnRefresh: true)
    }

    private func searchInternal(
        _ query: String, papers: [Paper], excludingPaperIDs: Set<UUID>, limit: Int,
        lexicalWeight: Double, semanticWeight: Double,
        graph: KnowledgeGraphSnapshot?, graphWeight: Double,
        preferredShelfID: UUID?,
        relationWeightMultipliers: [KnowledgeGraphEdge.Relation: Double],
        allowRetryOnRefresh: Bool
    ) async throws -> [AgentSearchHit] {
        let terms = LibraryAgentSearch.terms(PaperCandidate.queryDOI(query) ?? query)
        guard !terms.isEmpty, limit > 0 else { return [] }
        try refresh(papers)
        let bounded = min(limit, 64)
        let eligibleEntries =
            excludingPaperIDs.isEmpty
            ? entries
            : entries.filter { !excludingPaperIDs.contains($0.key) }
        guard !eligibleEntries.isEmpty else { return [] }
        let papersByID = Dictionary(
            uniqueKeysWithValues: papers.filter { eligibleEntries[$0.id] != nil }.map { ($0.id, $0) })
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let identifier = SearchTermMatches.isIdentifierQuery(key) ? key : nil
        let latinTerms = Set(terms.filter { !$0.unicodeScalars.contains { $0.properties.isIdeographic } })
        let cjkTerms = terms.subtracting(latinTerms)
        let lexical: [AgentSearchHit]
        if identifier == nil, fts.isAvailable {
            func toAgentHits(_ hits: [LibraryFTSIndex.Hit]) -> [AgentSearchHit] {
                hits.compactMap { hit in
                    guard eligibleEntries[hit.paperID] != nil else { return nil }
                    return AgentSearchHit(
                        paperID: hit.paperID, title: hit.title, blockID: hit.blockID,
                        sourcePage: hit.sourcePage, excerpt: hit.excerpt, score: hit.score)
                }
            }
            var combined: [UUID: AgentSearchHit] = [:]
            func merge(_ incoming: [AgentSearchHit]) {
                for hit in incoming {
                    if let existing = combined[hit.paperID] {
                        let prefersIncoming =
                            hit.score > existing.score
                            || (existing.blockID == nil && existing.sourcePage == nil
                                && (hit.blockID != nil || hit.sourcePage != nil))
                        var merged = prefersIncoming ? hit : existing
                        merged.score = max(existing.score, hit.score) + min(existing.score, hit.score) / 2
                        combined[hit.paperID] = merged
                    } else {
                        combined[hit.paperID] = hit
                    }
                }
            }
            if !latinTerms.isEmpty {
                let strictLatin = toAgentHits(fts.search(terms: latinTerms, requireAllTerms: true, limit: bounded * 2))
                if !strictLatin.isEmpty {
                    merge(strictLatin)
                } else {
                    let exactFallback = try scanFallback(
                        terms: latinTerms, eligibleIDs: Set(eligibleEntries.keys), papersByID: papersByID,
                        limit: bounded * 2, identifier: nil)
                    merge(
                        exactFallback.isEmpty
                            ? toAgentHits(fts.search(terms: latinTerms, requireAllTerms: false, limit: bounded * 2))
                            : exactFallback)
                }
            }
            if !cjkTerms.isEmpty {
                let indexedCJK = Set(cjkTerms.filter { $0.count >= 2 })
                if !indexedCJK.isEmpty {
                    let strictCJK = toAgentHits(
                        fts.searchCJK(terms: indexedCJK, requireAllTerms: true, limit: bounded * 2))
                    if !strictCJK.isEmpty {
                        merge(strictCJK)
                    } else if indexedCJK.count > 1 {
                        merge(
                            toAgentHits(
                                fts.searchCJK(terms: indexedCJK, requireAllTerms: false, limit: bounded * 2)))
                    }
                }
                let singleCharCJK = cjkTerms.subtracting(indexedCJK)
                if !singleCharCJK.isEmpty {
                    merge(
                        try scanFallback(
                            terms: singleCharCJK, eligibleIDs: Set(eligibleEntries.keys), papersByID: papersByID,
                            limit: bounded * 2, identifier: nil))
                }
            }
            lexical = combined.values.sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.paperID.uuidString < $1.paperID.uuidString
            }.prefix(bounded * 2).map { $0 }
        } else {
            var candidateIDs = Set(eligibleEntries.keys)
            if let identifier, fts.isAvailable {
                let ftsCandidates = Set(fts.search(terms: terms, requireAllTerms: true, limit: 64).map(\.paperID))
                    .intersection(candidateIDs)
                let titleCandidates = Set(
                    eligibleEntries.compactMap { id, meta in
                        SearchTermMatches.ranges(in: meta.title, query: identifier).isEmpty ? nil : id
                    })
                let narrowed = ftsCandidates.union(titleCandidates)
                if !narrowed.isEmpty { candidateIDs = narrowed }
            }
            lexical = try scanFallback(
                terms: terms, eligibleIDs: candidateIDs, papersByID: papersByID,
                limit: bounded * 2, identifier: identifier)
        }
        let revision = generation
        let semanticHits: [SemanticMatch]
        if identifier == nil, await semantic.isAvailable() {
            let corpus = revision == generation ? ensureCorpus(papersByID: papersByID) : nil
            let rawHits: [SemanticMatch]
            if let corpus {
                rawHits = try await semantic.matches(
                    query, passages: corpus.passages, allowed: Set(eligibleEntries.keys),
                    limit: bounded * 2, corpusRevision: corpus.revision)
            } else {
                rawHits = []
            }
            if revision != generation {
                if allowRetryOnRefresh {
                    return try await searchInternal(
                        query, papers: papers, excludingPaperIDs: excludingPaperIDs, limit: limit,
                        lexicalWeight: lexicalWeight, semanticWeight: semanticWeight,
                        graph: graph, graphWeight: graphWeight,
                        preferredShelfID: preferredShelfID,
                        relationWeightMultipliers: relationWeightMultipliers,
                        allowRetryOnRefresh: false)
                }
                semanticHits = []
            } else {
                semanticHits = rawHits
            }
        } else {
            semanticHits = []
        }
        let lexicalSet = Set(lexical.map(\.paperID))
        let semanticSet = Set(semanticHits.map(\.passage.sourceID))
        var byID = Dictionary(
            uniqueKeysWithValues: lexical.map { hit -> (UUID, AgentSearchHit) in
                var tagged = hit
                tagged.matchedLexical = true
                tagged.matchedSemantic = semanticSet.contains(hit.paperID)
                return (hit.paperID, tagged)
            })
        for hit in semanticHits {
            let key = hit.passage
            guard let entry = eligibleEntries[key.sourceID] else { continue }
            if let old = byID[key.sourceID], old.blockID != nil || old.sourcePage != nil { continue }
            let resolved = resolvePassage(paperID: key.sourceID, chunk: key.chunk, papersByID: papersByID)
            let excerptText = resolved?.text ?? key.text
            byID[key.sourceID] = AgentSearchHit(
                paperID: key.sourceID, title: entry.title, blockID: resolved?.blockID,
                sourcePage: resolved?.sourcePage.map { $0 + 1 }, excerpt: String(excerptText.prefix(1400)),
                score: byID[key.sourceID]?.score ?? 1,
                matchedLexical: lexicalSet.contains(key.sourceID), matchedSemantic: true)
        }
        let fusedBase = SemanticPassageIndex.fused(
            lexical: lexical.map(\.paperID), semantic: semanticHits.map(\.passage.sourceID),
            lexicalWeight: lexicalWeight, semanticWeight: semanticWeight)
        guard identifier == nil, let graph, !graph.activeEdges.isEmpty, graphWeight > 0, !fusedBase.isEmpty else {
            return fusedBase.prefix(bounded).compactMap { byID[$0] }
        }
        // Seed PPR with the top fused lexical+semantic hits so multi-hop cited/conflicting/note-linked
        // papers merge naturally into the same ranked list without a separate parallel pipeline.
        var seeds: [String: Double] = [:]
        for (rank, pid) in fusedBase.prefix(6).enumerated() {
            seeds[KnowledgeGraphNode.paperNodeID(pid)] = 1.0 / Double(1 + rank)
        }
        let pprHits = KnowledgeGraphEngine.personalizedPageRank(
            seeds: seeds, in: graph, maxHops: 2,
            relationWeightMultipliers: relationWeightMultipliers,
            preferredShelfID: preferredShelfID, limit: bounded)
        var graphRankedIDs: [UUID] = []
        for hit in pprHits {
            guard let pid = hit.paperID, let entry = eligibleEntries[pid] else { continue }
            graphRankedIDs.append(pid)
            if byID[pid] == nil {
                let via = hit.viaRelations.map(\.displayTitle).joined(separator: " → ")
                let prefix = via.isEmpty ? "" : "（图谱关联：\(via)）"
                byID[pid] = AgentSearchHit(
                    paperID: pid, title: entry.title, blockID: entry.leadBlockID,
                    sourcePage: entry.leadSourcePage.map { $0 + 1 },
                    excerpt: prefix + entry.leadExcerpt, score: 1,
                    matchedLexical: false, matchedSemantic: false)
            }
        }
        guard !graphRankedIDs.isEmpty else {
            return fusedBase.prefix(bounded).compactMap { byID[$0] }
        }
        // Unified 3-way RRF: lexical + semantic + graph PPR.
        let fusedThreeWay = SemanticPassageIndex.fused(
            lists: [
                (ids: lexical.map(\.paperID), weight: lexicalWeight, support: [:]),
                (ids: semanticHits.map(\.passage.sourceID), weight: semanticWeight, support: [:]),
                (ids: graphRankedIDs, weight: graphWeight, support: [:]),
            ],
            k: 60)
        return fusedThreeWay.prefix(bounded).compactMap { byID[$0] }
    }

    private func resolvePassage(
        paperID: UUID, chunk: Int, papersByID: [UUID: Paper]
    ) -> (blockID: UUID?, sourcePage: Int?, text: String)? {
        if let paper = papersByID[paperID], !paper.blocks.isEmpty,
            let extracted = try? LibraryAgentSearch.extractPassages(for: paper, root: nil),
            extracted.indices.contains(chunk)
        {
            return extracted[chunk]
        }
        return fts.passage(for: paperID, chunk: chunk).map { ($0.blockID, $0.sourcePage, $0.text) }
    }

    /// Lightweight on-demand lexical scan used only when FTS5 cannot directly serve the query
    /// (exact identifier lookups, 1-character CJK terms, or unavailable FTS). Does not retain any
    /// in-memory inverted postings.
    private func scanFallback(
        terms: Set<String>, eligibleIDs: Set<UUID>, papersByID: [UUID: Paper], limit: Int, identifier: String?
    ) throws -> [AgentSearchHit] {
        fallbackScanCount += 1
        var hits: [AgentSearchHit] = []
        for id in eligibleIDs {
            try Task.checkCancellation()
            guard let meta = entries[id] else { continue }
            let passages: [(blockID: UUID?, sourcePage: Int?, text: String)]
            if let paper = papersByID[id], !paper.blocks.isEmpty {
                passages = try LibraryAgentSearch.extractPassages(for: paper, root: nil)
            } else if fts.isAvailable {
                passages = fts.passages(for: id).map { ($0.blockID, $0.sourcePage, $0.text) }
            } else if let paper = papersByID[id] {
                passages = try LibraryAgentSearch.extractPassages(for: paper, root: root)
            } else {
                passages = []
            }
            if let hit = try LibraryAgentSearch.scorePassages(
                paperID: id, title: meta.title, foldedTitle: meta.foldedTitle, passages: passages,
                terms: terms, identifier: identifier)
            {
                hits.append(hit)
            }
        }
        hits.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.paperID.uuidString < $1.paperID.uuidString
        }
        return Array(hits.prefix(limit))
    }
}

public enum LibraryAgentSearch {
    /// One-off lookup retained for callers without a library session.
    public static func search(_ query: String, papers: [Paper], limit: Int = 8) -> [AgentSearchHit] {
        let terms = terms(PaperCandidate.queryDOI(query) ?? query)
        guard !terms.isEmpty, limit > 0 else { return [] }
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let identifier = SearchTermMatches.isIdentifierQuery(key) ? key : nil
        var hits: [AgentSearchHit] = []
        do {
            for paper in papers {
                try Task.checkCancellation()
                let passages = try extractPassages(for: paper, root: nil)
                if let hit = try scorePassages(
                    paperID: paper.id, title: paper.title, foldedTitle: fold(paper.title), passages: passages,
                    terms: terms, identifier: identifier)
                {
                    hits.append(hit)
                }
            }
        } catch {
            return []
        }
        hits.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.paperID.uuidString < $1.paperID.uuidString
        }
        return Array(hits.prefix(limit))
    }

    fileprivate static func extractPassages(
        for paper: Paper, root: URL?
    ) throws -> [(blockID: UUID?, sourcePage: Int?, text: String)] {
        guard paper.pageCount > 0 else { return [] }
        let published = Set(paper.readingPages.flatMap(\.blockIDs))
        var result: [(blockID: UUID?, sourcePage: Int?, text: String)] = []
        result.reserveCapacity(paper.blocks.count)
        for block in paper.blocks {
            try Task.checkCancellation()
            guard
                (0..<paper.pageCount).contains(block.sourcePage)
                    || (block.sourcePage == -1 && (block.richContent != nil || published.contains(block.id)))
            else { continue }
            result.append(
                (blockID: block.id, sourcePage: block.sourcePage >= 0 ? block.sourcePage : nil, text: block.text))
        }
        if result.isEmpty, let root {
            let loaded = try PDFSearchPassages.load(paper, root: root)
            result = loaded.passages.map { ($0.blockID, $0.sourcePage, $0.text) }
        }
        return result
    }

    fileprivate static func scorePassages(
        paperID: UUID, title: String, foldedTitle: String,
        passages: [(blockID: UUID?, sourcePage: Int?, text: String)],
        terms: Set<String>, identifier: String?
    ) throws -> AgentSearchHit? {
        if let identifier {
            let inTitle = !SearchTermMatches.ranges(in: title, query: identifier).isEmpty
            var found: (blockID: UUID?, sourcePage: Int?, text: String)?
            var excerpt = ""
            for passage in passages {
                try Task.checkCancellation()
                if let match = SearchTermMatches.ranges(in: passage.text, query: identifier).first {
                    let start =
                        passage.text.index(match.lowerBound, offsetBy: -200, limitedBy: passage.text.startIndex)
                        ?? passage.text.startIndex
                    found = passage
                    excerpt = String(passage.text[start...].prefix(1_400))
                    break
                }
            }
            guard inTitle || found != nil else { return nil }
            return AgentSearchHit(
                paperID: paperID, title: title, blockID: found?.blockID,
                sourcePage: found?.sourcePage.map { $0 + 1 }, excerpt: excerpt,
                score: (inTitle ? 5 : 0) + (found == nil ? 0 : 1))
        }
        let titleScore = terms.filter { foldedTitle.contains($0) }.count * 5
        var bestScore = 0
        var bestIndex: Int?
        for (index, passage) in passages.enumerated() {
            try Task.checkCancellation()
            let foldedBody = fold(passage.text)
            var matched = 0
            for term in terms where foldedBody.contains(term) {
                matched += 1
            }
            if matched > bestScore {
                bestScore = matched
                bestIndex = index
            }
        }
        guard titleScore > 0 || bestIndex != nil else { return nil }
        let block = bestIndex.map { passages[$0] }
        return AgentSearchHit(
            paperID: paperID, title: title, blockID: block?.blockID,
            sourcePage: block?.sourcePage.map { $0 + 1 },
            excerpt: String((block?.text ?? "").prefix(1_400)), score: titleScore + bestScore)
    }

    fileprivate static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    fileprivate static func terms(_ text: String) -> Set<String> {
        Set(fold(text).split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }
}
