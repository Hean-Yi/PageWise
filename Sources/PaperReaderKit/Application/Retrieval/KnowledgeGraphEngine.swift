import CryptoKit
import Foundation

/// Pure local scholarly knowledge-graph builder, Personalized PageRank (PPR) multi-hop engine,
/// and bi-temporal semantic claim parser. Zero external services required.
public enum KnowledgeGraphEngine {
    /// Extracts normalized DOI, arXiv ID, and title tokens from reference entries to establish
    /// deterministic `cites` and `bibliographicCoupling` edges with zero LLM cost.
    public struct ReferenceFingerprint: Sendable, Hashable {
        public let doi: String?
        public let arxivID: String?
        public let normalizedTitle: String?
        public let externalKey: String

        public init?(rawEntry: String) {
            let trimmed = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 16 else { return nil }
            let doi = BibTeXFormatter.extractDOI(from: trimmed)?.lowercased()
            let arxiv = BibTeXFormatter.extractArxivID(from: trimmed)?.lowercased()
            let title = Self.extractCandidateTitle(from: trimmed)
            let normalizedTitle = title.map(Self.normalizeTitle).flatMap { $0.count >= 14 ? $0 : nil }
            if doi == nil && arxiv == nil && normalizedTitle == nil { return nil }
            self.doi = doi
            self.arxivID = arxiv
            self.normalizedTitle = normalizedTitle
            if let doi {
                externalKey = "doi:" + doi
            } else if let arxiv {
                externalKey = "arxiv:" + arxiv
            } else if let normalizedTitle {
                externalKey = "title:" + normalizedTitle
            } else {
                return nil
            }
        }

        private static func extractCandidateTitle(from raw: String) -> String? {
            // Quoted title: "Attention Is All You Need" or “...”
            if let match = raw.firstMatch(of: /[“"]([^”"]{12,240})[”"]/) {
                return String(match.1)
            }
            // Standard author (year). Title. Venue.
            if let match = raw.firstMatch(of: /\(\d{4}[a-z]?\)\.?\s+([^.?!]{12,220})\./) {
                return String(match.1)
            }
            // Fallback: longest period-separated clause after the first author segment.
            let parts = raw.split(separator: ".").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if parts.count >= 2 {
                let candidates = parts.dropFirst().filter { part in
                    part.count >= 16 && part.count <= 220
                        && !part.lowercased().hasPrefix("arxiv")
                        && !part.lowercased().hasPrefix("doi")
                        && !part.lowercased().hasPrefix("http")
                }
                if let best = candidates.first { return best }
            }
            return nil
        }

        public static func normalizeTitle(_ title: String) -> String {
            title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                .unicodeScalars
                .filter { CharacterSet.alphanumerics.contains($0) }
                .map(String.init)
                .joined()
        }
    }

    public static func libraryFingerprint(for state: LibraryState, excluding pending: Set<UUID> = []) -> String {
        var hasher = SHA256()
        for paper in state.papers.filter({ !pending.contains($0.id) }).sorted(by: {
            $0.id.uuidString < $1.id.uuidString
        }) {
            hasher.update(data: Data(paper.id.uuidString.utf8))
            hasher.update(data: Data(paper.title.utf8))
            if let shelf = state.paperShelfIDs[paper.id.uuidString] {
                hasher.update(data: Data(shelf.uuidString.utf8))
            }
            if let doi = paper.bibliographic?.doi ?? BibTeXFormatter.extractDOI(from: paper.sourceURL) {
                hasher.update(data: Data(doi.lowercased().utf8))
            }
            if let arxiv = paper.bibliographic?.arxivID ?? BibTeXFormatter.extractArxivID(from: paper.sourceURL) {
                hasher.update(data: Data(arxiv.lowercased().utf8))
            }
            if let year = paper.bibliographic?.year {
                hasher.update(data: Data(String(year).utf8))
            }
            for author in (paper.bibliographic?.authors ?? []).map({
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }).sorted() {
                hasher.update(data: Data(author.utf8))
            }
            hasher.update(data: Data("blocks:\(paper.blocks.count)".utf8))
        }
        for note in state.readingNotes.filter({ $0.deletedAt == nil }).sorted(by: {
            $0.id.uuidString < $1.id.uuidString
        }) {
            hasher.update(data: Data(note.id.uuidString.utf8))
            hasher.update(data: Data(String(note.modifiedAt.timeIntervalSince1970).utf8))
        }
        return hasher.finalize().hexString
    }

    /// Builds the zero-LLM deterministic structural graph from library papers, parsed references,
    /// cross-paper note links (`ReadingNote.citations` & `pagewise://open`), and shared authors.
    public static func buildStructuralSnapshot(
        from state: LibraryState,
        referencesByPaper: [UUID: [String]] = [:],
        excluding pending: Set<UUID> = [],
        now: Date = Date()
    ) -> KnowledgeGraphSnapshot {
        let papers = state.papers.filter { !pending.contains($0.id) }
        let paperByID = Dictionary(uniqueKeysWithValues: papers.map { ($0.id, $0) })

        var nodes: [KnowledgeGraphNode] = []
        var edgesByID: [String: KnowledgeGraphEdge] = [:]

        var doiLookup: [String: UUID] = [:]
        var arxivLookup: [String: UUID] = [:]
        var titleLookup: [String: UUID] = [:]
        var authorPapers: [String: [UUID]] = [:]

        for paper in papers {
            let shelfID = state.paperShelfIDs[paper.id.uuidString]
            let year = paper.bibliographic?.year
            nodes.append(
                KnowledgeGraphNode(
                    id: KnowledgeGraphNode.paperNodeID(paper.id),
                    kind: .paper,
                    label: PaperTitle.display(paper.title),
                    paperID: paper.id,
                    shelfID: shelfID,
                    year: year,
                    updatedAt: paper.addedAt))

            if let doi = (paper.bibliographic?.doi ?? BibTeXFormatter.extractDOI(from: paper.sourceURL))?
                .lowercased(), !doi.isEmpty
            {
                doiLookup[doi] = paper.id
            }
            if let arxiv = (paper.bibliographic?.arxivID ?? BibTeXFormatter.extractArxivID(from: paper.sourceURL))?
                .lowercased(), !arxiv.isEmpty
            {
                arxivLookup[arxiv] = paper.id
            }
            let normTitle = ReferenceFingerprint.normalizeTitle(PaperTitle.display(paper.title))
            if normTitle.count >= 14 {
                titleLookup[normTitle] = paper.id
            }
            for author in paper.bibliographic?.authors ?? [] {
                let normAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if normAuthor.count >= 3 {
                    authorPapers[normAuthor, default: []].append(paper.id)
                }
            }
        }

        // 1. Direct citations (`cites`) & external reference fingerprints for bibliographic coupling.
        var externalRefsByPaper: [UUID: Set<String>] = [:]
        for paper in papers {
            let rawRefs = referencesByPaper[paper.id] ?? []
            guard !rawRefs.isEmpty else { continue }
            var externalKeys = Set<String>()
            for raw in rawRefs {
                guard let fp = ReferenceFingerprint(rawEntry: raw) else { continue }
                externalKeys.insert(fp.externalKey)
                let matchedTarget: UUID? =
                    fp.doi.flatMap { doiLookup[$0] }
                    ?? fp.arxivID.flatMap { arxivLookup[$0] }
                    ?? fp.normalizedTitle.flatMap { titleLookup[$0] }
                if let targetID = matchedTarget, targetID != paper.id {
                    let edge = KnowledgeGraphEdge(
                        sourceID: KnowledgeGraphNode.paperNodeID(paper.id),
                        targetID: KnowledgeGraphNode.paperNodeID(targetID),
                        layer: .structural,
                        relation: .cites,
                        weight: 1.5,
                        evidencePaperID: paper.id,
                        evidenceQuote: String(raw.prefix(160)),
                        validFrom: paper.addedAt)
                    edgesByID[edge.id] = edge
                }
            }
            if !externalKeys.isEmpty {
                externalRefsByPaper[paper.id] = externalKeys
            }
        }

        // 2. Bibliographic coupling (`bib_coupled`): two library papers citing >= 2 shared references.
        let coupledPaperIDs = externalRefsByPaper.keys.sorted { $0.uuidString < $1.uuidString }
        for i in 0..<coupledPaperIDs.count {
            let leftID = coupledPaperIDs[i]
            guard let leftRefs = externalRefsByPaper[leftID] else { continue }
            for j in (i + 1)..<coupledPaperIDs.count {
                let rightID = coupledPaperIDs[j]
                guard let rightRefs = externalRefsByPaper[rightID] else { continue }
                let sharedCount = leftRefs.intersection(rightRefs).count
                guard sharedCount >= 2 else { continue }
                let unionCount = max(1, leftRefs.count + rightRefs.count - sharedCount)
                let jaccard = Double(sharedCount) / Double(unionCount)
                let weight = min(1.15, 0.55 + Double(sharedCount) * 0.1 + jaccard * 0.4)
                let quote = "共同引用 \(sharedCount) 篇文献"
                let forward = KnowledgeGraphEdge(
                    sourceID: KnowledgeGraphNode.paperNodeID(leftID),
                    targetID: KnowledgeGraphNode.paperNodeID(rightID),
                    layer: .structural,
                    relation: .bibliographicCoupling,
                    weight: weight,
                    evidencePaperID: leftID,
                    evidenceQuote: quote,
                    validFrom: now)
                let backward = KnowledgeGraphEdge(
                    sourceID: KnowledgeGraphNode.paperNodeID(rightID),
                    targetID: KnowledgeGraphNode.paperNodeID(leftID),
                    layer: .structural,
                    relation: .bibliographicCoupling,
                    weight: weight,
                    evidencePaperID: rightID,
                    evidenceQuote: quote,
                    validFrom: now)
                edgesByID[forward.id] = forward
                edgesByID[backward.id] = backward
            }
        }

        // 3. Cross-paper reading note citations & `pagewise://open?paper=` deep links (`note_links` / `compared_with`).
        let deepLinkPattern = /pagewise:\/\/open\?paper=([0-9a-fA-F-]{36})/
        for note in state.readingNotes where note.deletedAt == nil {
            guard paperByID[note.paperID] != nil else { continue }
            let sourceNode = KnowledgeGraphNode.paperNodeID(note.paperID)
            let excerpt = String(ReadingNoteMemoryIndex.searchableBody(note.markdown).prefix(140))

            for citation in note.citations ?? [] where citation.paperID != note.paperID {
                guard paperByID[citation.paperID] != nil else { continue }
                let edge = KnowledgeGraphEdge(
                    sourceID: sourceNode,
                    targetID: KnowledgeGraphNode.paperNodeID(citation.paperID),
                    layer: .structural,
                    relation: .noteLinks,
                    weight: 1.4,
                    evidencePaperID: note.paperID,
                    evidenceNoteID: note.id,
                    evidenceQuote: citation.quote.isEmpty
                        ? (excerpt.isEmpty ? nil : excerpt) : String(citation.quote.prefix(140)),
                    validFrom: note.modifiedAt)
                edgesByID[edge.id] = edge
            }

            let deepMatches = note.markdown.matches(of: deepLinkPattern)
            let linkedPaperIDs = Set(deepMatches.compactMap { UUID(uuidString: String($0.1)) })
                .filter { $0 != note.paperID && paperByID[$0] != nil }
            let isComparison = linkedPaperIDs.count >= 2 || note.markdown.contains("对比")
            for targetID in linkedPaperIDs {
                let relation: KnowledgeGraphEdge.Relation = isComparison ? .comparedWith : .noteLinks
                let edge = KnowledgeGraphEdge(
                    sourceID: sourceNode,
                    targetID: KnowledgeGraphNode.paperNodeID(targetID),
                    layer: .structural,
                    relation: relation,
                    weight: isComparison ? 1.35 : 1.25,
                    evidencePaperID: note.paperID,
                    evidenceNoteID: note.id,
                    evidenceQuote: excerpt.isEmpty ? nil : excerpt,
                    validFrom: note.modifiedAt)
                edgesByID[edge.id] = edge
            }
        }

        // 4. Shared authors (`shared_author`) as a lightweight structural bridge.
        for (author, ids) in authorPapers where ids.count >= 2 && ids.count <= 20 {
            let unique = Array(Set(ids)).sorted { $0.uuidString < $1.uuidString }
            for i in 0..<unique.count {
                for j in (i + 1)..<unique.count {
                    let left = KnowledgeGraphNode.paperNodeID(unique[i])
                    let right = KnowledgeGraphNode.paperNodeID(unique[j])
                    let forward = KnowledgeGraphEdge(
                        sourceID: left, targetID: right, layer: .structural, relation: .sharedAuthor,
                        weight: 0.45, evidencePaperID: unique[i], evidenceQuote: "共同作者：\(author)", validFrom: now)
                    let backward = KnowledgeGraphEdge(
                        sourceID: right, targetID: left, layer: .structural, relation: .sharedAuthor,
                        weight: 0.45, evidencePaperID: unique[j], evidenceQuote: "共同作者：\(author)", validFrom: now)
                    edgesByID[forward.id] = forward
                    edgesByID[backward.id] = backward
                }
            }
        }

        let sortedNodes = nodes.sorted { $0.id < $1.id }
        let sortedEdges = edgesByID.values.sorted { $0.id < $1.id }
        return KnowledgeGraphSnapshot(
            nodes: sortedNodes, edges: sortedEdges,
            fingerprint: libraryFingerprint(for: state, excluding: pending))
    }

    /// Personalized PageRank (HippoRAG 2 style) over the sparse active graph.
    /// Runs in pure Swift in-memory (< 2 ms for thousands of papers) with zero LLM calls.
    public static func personalizedPageRank(
        seeds: [String: Double],
        in snapshot: KnowledgeGraphSnapshot,
        alpha: Double = 0.5,
        iterations: Int = 18,
        maxHops: Int = 2,
        allowedRelations: Set<KnowledgeGraphEdge.Relation>? = nil,
        relationWeightMultipliers: [KnowledgeGraphEdge.Relation: Double] = [:],
        preferredShelfID: UUID? = nil,
        limit: Int = 12
    ) -> [KnowledgeGraphPPRHit] {
        let orderedNodes = snapshot.nodes.sorted { $0.id < $1.id }
        var indexByID: [String: Int] = Dictionary(minimumCapacity: orderedNodes.count)
        for (idx, node) in orderedNodes.enumerated() {
            indexByID[node.id] = idx
        }
        let sortedValidSeeds: [(index: Int, id: String, weight: Double)] =
            seeds
            .compactMap { id, weight -> (Int, String, Double)? in
                guard let idx = indexByID[id], weight > 0 else { return nil }
                return (idx, id, weight)
            }
            .sorted { $0.0 < $1.0 }
        let seedSum = sortedValidSeeds.reduce(0.0) { $0 + $1.weight }
        guard seedSum > 0 else { return [] }
        let normalizedSeeds: [(index: Int, weight: Double)] = sortedValidSeeds.map {
            ($0.index, $0.weight / seedSum)
        }
        let seedIndexSet = Set(normalizedSeeds.map(\.index))

        // When filtering by semantic claim relations (e.g. `conflicts_with`, `improves_over`),
        // automatically allow `.mentions` bridge edges so paper nodes remain connected to entities.
        let effectiveAllowed: Set<KnowledgeGraphEdge.Relation>? = allowedRelations.map { set in
            set.contains(where: \.isSemantic) ? set.union([.mentions]) : set
        }

        // Build weighted undirected-friendly adjacency (outgoing gets full weight, reverse gets 0.7x
        // so citing papers and cited papers can mutually discover each other in multi-hop search).
        let nodeCount = orderedNodes.count
        var adjacency = [[(target: Int, weight: Double, relation: KnowledgeGraphEdge.Relation)]](
            repeating: [], count: nodeCount)
        var outgoingWeightSum = [Double](repeating: 0, count: nodeCount)
        for edge in snapshot.activeEdges.sorted(by: { $0.id < $1.id }) {
            if let effectiveAllowed, !effectiveAllowed.contains(edge.relation) { continue }
            guard let srcIdx = indexByID[edge.sourceID], let tgtIdx = indexByID[edge.targetID],
                edge.weight > 0
            else { continue }
            let srcNode = orderedNodes[srcIdx]
            let tgtNode = orderedNodes[tgtIdx]
            let relBoost = max(0.5, min(1.5, relationWeightMultipliers[edge.relation] ?? 1.0))
            let baseWeight = edge.weight * relBoost
            let fwdShelfFactor: Double =
                if let preferredShelfID, let tgtShelf = tgtNode.shelfID, tgtShelf != preferredShelfID {
                    0.35
                } else {
                    1.0
                }
            let revShelfFactor: Double =
                if let preferredShelfID, let srcShelf = srcNode.shelfID, srcShelf != preferredShelfID {
                    0.35
                } else {
                    1.0
                }
            let fwdWeight = baseWeight * fwdShelfFactor
            let revWeight = baseWeight * 0.7 * revShelfFactor
            adjacency[srcIdx].append((tgtIdx, fwdWeight, edge.relation))
            outgoingWeightSum[srcIdx] += fwdWeight
            adjacency[tgtIdx].append((srcIdx, revWeight, edge.relation))
            outgoingWeightSum[tgtIdx] += revWeight
        }

        // BFS to record hop distance and strongest connecting relation from seeds within `maxHops`.
        var hopDistance = [Int](repeating: -1, count: nodeCount)
        var bestRelations = [[KnowledgeGraphEdge.Relation]](repeating: [], count: nodeCount)
        var frontier = normalizedSeeds.map(\.index)
        for seedIdx in frontier { hopDistance[seedIdx] = 0 }
        var currentHop = 0
        while !frontier.isEmpty && currentHop < maxHops {
            currentHop += 1
            var nextFrontier: [Int] = []
            for sourceIdx in frontier {
                let priorRels = bestRelations[sourceIdx]
                for step in adjacency[sourceIdx] where hopDistance[step.target] < 0 {
                    hopDistance[step.target] = currentHop
                    bestRelations[step.target] = priorRels + [step.relation]
                    nextFrontier.append(step.target)
                }
            }
            frontier = nextFrontier
        }

        // Power iteration for Personalized PageRank over deterministic index order.
        var scores = [Double](repeating: 0, count: nodeCount)
        for seed in normalizedSeeds { scores[seed.index] = seed.weight }
        for _ in 0..<max(1, iterations) {
            var next = [Double](repeating: 0, count: nodeCount)
            for seed in normalizedSeeds {
                next[seed.index] += alpha * seed.weight
            }
            for nodeIdx in 0..<nodeCount {
                let score = scores[nodeIdx]
                guard score > 1e-9 else { continue }
                let total = outgoingWeightSum[nodeIdx]
                guard total > 0 else {
                    // Dangling node teleports back to seeds.
                    let share = (1.0 - alpha) * score
                    for seed in normalizedSeeds {
                        next[seed.index] += share * seed.weight
                    }
                    continue
                }
                let share = (1.0 - alpha) * score
                for step in adjacency[nodeIdx] {
                    next[step.target] += share * (step.weight / total)
                }
            }
            scores = next
        }

        var hits: [KnowledgeGraphPPRHit] = []
        hits.reserveCapacity(nodeCount)
        for idx in 0..<nodeCount {
            let score = scores[idx]
            let hops = hopDistance[idx]
            guard score > 0, !seedIndexSet.contains(idx), hops >= 1, hops <= maxHops else { continue }
            let node = orderedNodes[idx]
            hits.append(
                KnowledgeGraphPPRHit(
                    nodeID: node.id,
                    paperID: node.paperID,
                    label: node.label,
                    score: score,
                    hops: hops,
                    viaRelations: bestRelations[idx]))
        }
        return
            hits
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                if $0.hops != $1.hops { return $0.hops < $1.hops }
                return $0.nodeID < $1.nodeID
            }
            .prefix(limit)
            .map { $0 }
    }

    /// Returns direct 1-hop neighbors of a paper for preview panels and agent subgraph inspection.
    public static func neighbors(
        of paperID: UUID, in snapshot: KnowledgeGraphSnapshot,
        allowedRelations: Set<KnowledgeGraphEdge.Relation>? = nil, limit: Int = 12
    ) -> [KnowledgeGraphNeighbor] {
        let targetID = KnowledgeGraphNode.paperNodeID(paperID)
        let nodeByID = Dictionary(uniqueKeysWithValues: snapshot.nodes.map { ($0.id, $0) })
        let effectiveAllowed: Set<KnowledgeGraphEdge.Relation>? = allowedRelations.map { set in
            set.contains(where: \.isSemantic) ? set.union([.mentions]) : set
        }
        var bestByKey: [String: KnowledgeGraphNeighbor] = [:]

        for edge in snapshot.activeEdges {
            if let effectiveAllowed, !effectiveAllowed.contains(edge.relation) { continue }
            let direction: KnowledgeGraphNeighbor.Direction
            let otherID: String
            if edge.sourceID == targetID {
                direction = .outgoing
                otherID = edge.targetID
            } else if edge.targetID == targetID {
                direction = .incoming
                otherID = edge.sourceID
            } else {
                continue
            }
            guard let otherNode = nodeByID[otherID] else { continue }
            let dedupKey = "\(otherID)|\(edge.relation.rawValue)|\(direction.rawValue)"
            let candidate = KnowledgeGraphNeighbor(
                id: edge.id,
                node: otherNode,
                relation: edge.relation,
                direction: direction,
                weight: edge.weight,
                evidenceNoteID: edge.evidenceNoteID,
                evidencePage: edge.evidencePage,
                evidenceQuote: edge.evidenceQuote)
            if let existing = bestByKey[dedupKey], existing.weight >= candidate.weight { continue }
            bestByKey[dedupKey] = candidate
        }

        return bestByKey.values
            .sorted {
                if $0.weight != $1.weight { return $0.weight > $1.weight }
                if $0.relation.rawValue != $1.relation.rawValue {
                    return $0.relation.rawValue < $1.relation.rawValue
                }
                return $0.node.label < $1.node.label
            }
            .prefix(limit)
            .map { $0 }
    }

    // MARK: - M3 Semantic Claim Parsing & Bi-Temporal Validation

    public struct ExtractedSemanticClaim: Codable, Sendable, Equatable {
        public let sourceEntity: String
        public let sourceType: KnowledgeGraphNode.EntityType
        public let relation: KnowledgeGraphEdge.Relation
        public let targetEntity: String
        public let targetType: KnowledgeGraphNode.EntityType
        public let evidenceQuote: String

        enum CodingKeys: String, CodingKey {
            case sourceEntity = "source_entity"
            case sourceType = "source_type"
            case relation
            case targetEntity = "target_entity"
            case targetType = "target_type"
            case evidenceQuote = "evidence_quote"
        }
    }

    public static func canonicalEntityKey(_ label: String) -> String {
        let normalized =
            label.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
        return String(normalized.prefix(64))
    }

    public static func noteRevisionHash(for note: ReadingNote) -> String {
        let raw = "\(note.id.uuidString)|\(note.modifiedAt.timeIntervalSince1970)|\(note.markdown)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.hexString
    }

    /// Verifies that an LLM-emitted `evidence_quote` is genuinely grounded in the source note body,
    /// blocking hallucinated quotes from entering the semantic graph layer.
    public static func isGroundedQuote(_ quote: String, in noteBody: String) -> Bool {
        let normQuote = canonicalEntityKey(quote)
        let normBody = canonicalEntityKey(noteBody)
        guard normQuote.count >= 4, !normBody.isEmpty else { return false }
        if normBody.contains(normQuote) { return true }
        let quoteTokens = Retriever.tokens(quote)
        let bodyTokens = Retriever.tokens(noteBody)
        if !quoteTokens.isEmpty {
            let overlap = quoteTokens.intersection(bodyTokens).count
            if Double(overlap) / Double(quoteTokens.count) >= 0.6 { return true }
        }
        // Fallback for CJK phrasing with minor punctuation/wording edits: 2-char shingle overlap.
        let qChars = Array(normQuote)
        if qChars.count >= 6 {
            let qBigrams = Set((0..<(qChars.count - 1)).map { String(qChars[$0...($0 + 1)]) })
            let bChars = Array(normBody)
            let bBigrams = Set((0..<max(0, bChars.count - 1)).map { String(bChars[$0...($0 + 1)]) })
            if !qBigrams.isEmpty, Double(qBigrams.intersection(bBigrams).count) / Double(qBigrams.count) >= 0.55 {
                return true
            }
        }
        return false
    }

    /// Parses model-emitted semantic academic claims (tolerating Markdown JSON fences) and turns
    /// them into bi-temporal entity nodes & grounded edges tied to a specific reading note revision.
    public static func parseSemanticClaims(
        from rawResponse: String,
        sourcePaperID: UUID,
        sourceNote: ReadingNote,
        shelfID: UUID?,
        at now: Date = Date()
    ) -> (nodes: [KnowledgeGraphNode], edges: [KnowledgeGraphEdge]) {
        struct Envelope: Decodable {
            let claims: [ExtractedSemanticClaim]
        }
        guard let jsonData = MemorySleepEdition.extractJSONObject(from: rawResponse),
            let envelope = try? JSONDecoder().decode(Envelope.self, from: jsonData)
        else { return ([], []) }

        let noteBody = ReadingNoteMemoryIndex.searchableBody(sourceNote.markdown)
        let revHash = noteRevisionHash(for: sourceNote)
        var nodesByID: [String: KnowledgeGraphNode] = [:]
        var edges: [KnowledgeGraphEdge] = []
        let paperNode = KnowledgeGraphNode.paperNodeID(sourcePaperID)

        for claim in envelope.claims.prefix(8) where claim.relation.isSemantic {
            let srcLabel = String(claim.sourceEntity.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            let tgtLabel = String(claim.targetEntity.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            let quote = String(claim.evidenceQuote.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
            let srcKey = canonicalEntityKey(srcLabel)
            let tgtKey = canonicalEntityKey(tgtLabel)
            guard !srcKey.isEmpty, !tgtKey.isEmpty, srcKey != tgtKey, !quote.isEmpty,
                isGroundedQuote(quote, in: noteBody)
            else { continue }

            let srcNodeID = KnowledgeGraphNode.entityNodeID(srcKey, shelfID: shelfID)
            let tgtNodeID = KnowledgeGraphNode.entityNodeID(tgtKey, shelfID: shelfID)
            nodesByID[srcNodeID] = KnowledgeGraphNode(
                id: srcNodeID, kind: .entity, entityType: claim.sourceType, label: srcLabel,
                paperID: nil, shelfID: shelfID, updatedAt: now)
            nodesByID[tgtNodeID] = KnowledgeGraphNode(
                id: tgtNodeID, kind: .entity, entityType: claim.targetType, label: tgtLabel,
                paperID: nil, shelfID: shelfID, updatedAt: now)

            // Entity -> Entity semantic relation edge
            edges.append(
                KnowledgeGraphEdge(
                    sourceID: srcNodeID, targetID: tgtNodeID, layer: .semantic, relation: claim.relation,
                    weight: claim.relation == .conflictsWith ? 1.6 : 1.3,
                    evidencePaperID: sourcePaperID, evidenceNoteID: sourceNote.id,
                    evidenceQuote: quote, validFrom: now, sourceRevisionHash: revHash))

            // Paper -> Entity grounding edges using dedicated `.mentions` so PPR can bridge papers
            // sharing the same method/dataset without mislabeling them as `.extends`/`.evaluatesOn`.
            edges.append(
                KnowledgeGraphEdge(
                    sourceID: paperNode, targetID: srcNodeID, layer: .semantic, relation: .mentions,
                    weight: 0.95, evidencePaperID: sourcePaperID, evidenceNoteID: sourceNote.id,
                    evidenceQuote: quote, validFrom: now, sourceRevisionHash: revHash))
            edges.append(
                KnowledgeGraphEdge(
                    sourceID: paperNode, targetID: tgtNodeID, layer: .semantic, relation: .mentions,
                    weight: 0.9, evidencePaperID: sourcePaperID, evidenceNoteID: sourceNote.id,
                    evidenceQuote: quote, validFrom: now, sourceRevisionHash: revHash))
        }
        return (Array(nodesByID.values), edges)
    }

    /// Marks semantic edges invalid whenever their grounding note was deleted or edited.
    public static func invalidateStaleSemanticEdges(
        in snapshot: KnowledgeGraphSnapshot,
        validNoteHashes: [UUID: String],
        at now: Date = Date()
    ) -> KnowledgeGraphSnapshot {
        var updated = snapshot
        for index in updated.edges.indices {
            let edge = updated.edges[index]
            guard edge.layer == .semantic, edge.invalidAt == nil, let noteID = edge.evidenceNoteID else { continue }
            if validNoteHashes[noteID] != edge.sourceRevisionHash {
                updated.edges[index].invalidAt = now
            }
        }
        return updated
    }

    /// Reuses the bundled 4-bit E5 `SemanticTextEncoder` (zero LLM tokens) to merge synonymous
    /// semantic entity nodes (e.g. "FlashAttention-2" vs "FA2" or bilingual aliases) of the same
    /// `EntityType` whose cosine similarity meets `similarityThreshold`, redirecting all edges.
    public static func consolidateSemanticEntities(
        in snapshot: KnowledgeGraphSnapshot,
        encoder: (any SemanticTextEncoder)?,
        similarityThreshold: Float = 0.88
    ) async -> KnowledgeGraphSnapshot {
        guard let encoder, await encoder.isInstalled() else { return snapshot }
        let entities = snapshot.nodes.filter { $0.kind == .entity }.sorted { lhs, rhs in
            if lhs.label.count != rhs.label.count { return lhs.label.count > rhs.label.count }
            return lhs.id < rhs.id
        }
        guard entities.count >= 2 else { return snapshot }
        guard let rawVectors = try? await encoder.encode(entities.map(\.label), as: .passage),
            rawVectors.count == entities.count
        else { return snapshot }

        let unitVectors: [[Float]] = rawVectors.map { vec in
            let norm = sqrt(vec.reduce(0) { $0 + $1 * $1 })
            guard norm > 1e-6 else { return vec }
            return vec.map { $0 / norm }
        }

        // Greedy union-find by descending label length so canonical fuller names absorb short aliases.
        var canonicalByID: [String: String] = [:]
        for i in 0..<entities.count {
            let target = entities[i]
            if canonicalByID[target.id] != nil { continue }
            for j in (i + 1)..<entities.count {
                let candidate = entities[j]
                guard canonicalByID[candidate.id] == nil,
                    candidate.entityType == target.entityType,
                    candidate.shelfID == target.shelfID,
                    unitVectors[i].count == unitVectors[j].count,
                    !unitVectors[i].isEmpty
                else { continue }
                var dot: Float = 0
                for k in 0..<unitVectors[i].count { dot += unitVectors[i][k] * unitVectors[j][k] }
                if dot >= similarityThreshold {
                    canonicalByID[candidate.id] = target.id
                }
            }
        }
        guard !canonicalByID.isEmpty else { return snapshot }

        let mergedNodes = snapshot.nodes.filter { canonicalByID[$0.id] == nil }
        var dedupEdges: [String: KnowledgeGraphEdge] = [:]
        for edge in snapshot.edges {
            let newSource = canonicalByID[edge.sourceID] ?? edge.sourceID
            let newTarget = canonicalByID[edge.targetID] ?? edge.targetID
            guard newSource != newTarget else { continue }
            let redirected = KnowledgeGraphEdge(
                sourceID: newSource, targetID: newTarget, layer: edge.layer, relation: edge.relation,
                weight: edge.weight, evidencePaperID: edge.evidencePaperID,
                evidenceNoteID: edge.evidenceNoteID, evidencePage: edge.evidencePage,
                evidenceQuote: edge.evidenceQuote, validFrom: edge.validFrom,
                invalidAt: edge.invalidAt, sourceRevisionHash: edge.sourceRevisionHash)
            if let existing = dedupEdges[redirected.id], existing.weight >= redirected.weight { continue }
            dedupEdges[redirected.id] = redirected
        }
        return KnowledgeGraphSnapshot(
            nodes: mergedNodes.sorted { $0.id < $1.id },
            edges: dedupEdges.values.sorted { $0.id < $1.id },
            fingerprint: snapshot.fingerprint,
            scannedNoteHashes: snapshot.scannedNoteHashes,
            dismissedEdgeIDs: snapshot.dismissedEdgeIDs)
    }
}
