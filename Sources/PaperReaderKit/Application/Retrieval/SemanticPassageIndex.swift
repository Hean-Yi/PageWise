import Accelerate
import CryptoKit
import Foundation

public enum SemanticTextRole: Sendable { case query, passage }
public protocol SemanticTextEncoder: Sendable {
    var identifier: String { get }
    func isInstalled() async -> Bool
    func retrievalQuery(_ text: String) async throws -> (vector: [Float], minimum: Float)?
    func encode(_ texts: [String], as role: SemanticTextRole) async throws -> [[Float]]
}

extension SemanticTextEncoder {
    public func isInstalled() async -> Bool { true }

    public func retrievalQuery(_ text: String) async throws -> (vector: [Float], minimum: Float)? {
        try await encode([text], as: .query).first.map { ($0, 0.82) }
    }
}

public enum RetrievalMode: Sendable { case lexical, semantic, hybrid }

public struct SemanticPassage: Hashable, Sendable {
    public let sourceID: UUID
    public let chunk: Int
    public let text: String

    public func hash(into hasher: inout Hasher) {
        hasher.combine(sourceID)
        hasher.combine(chunk)
        hasher.combine(text)
    }

    public init(sourceID: UUID, chunk: Int = 0, text: String) {
        self.sourceID = sourceID
        self.chunk = chunk
        self.text = text
    }
}

public struct SemanticMatch: Sendable {
    public let passage: SemanticPassage
    public let score: Float
    var rankSupport = 1.0

    static func support(_ hits: [Self]) -> [UUID: Double] {
        Dictionary(uniqueKeysWithValues: hits.map { ($0.passage.sourceID, $0.rankSupport) })
    }
}

/// One instance per library and evidence class. The caller supplies the full authoritative
/// corpus, then restricts eligible sources for this query. SQLite never supplies source prose.
public actor SemanticPassageIndex {
    /// Compact fixed-size key (`sourceID + chunk + text length + dual 64-bit content hashes`)
    /// so the fingerprint lookup table never retains or hashes full passage strings as dictionary keys.
    private struct PassageKey: Hashable, Sendable {
        let sourceID: UUID
        let chunk: Int
        let byteCount: Int
        let fnvHash: UInt64
        let mixHash: UInt64

        init(_ passage: SemanticPassage) {
            self.sourceID = passage.sourceID
            self.chunk = passage.chunk
            var count = 0
            var h1: UInt64 = 14_695_981_039_346_656_037
            var h2: UInt64 = 5_381
            for byte in passage.text.utf8 {
                let b = UInt64(byte)
                h1 ^= b
                h1 &*= 1_099_511_628_211
                h2 = ((h2 &<< 5) &+ h2) ^ b
                count += 1
            }
            self.byteCount = count
            self.fnvHash = h1
            self.mixHash = h2
        }
    }

    private let encoder: (any SemanticTextEncoder)?
    private let disk: SemanticVectorCache?
    private let writer = UUID().uuidString
    private var opened = false
    private var passages: [SemanticPassage] = []
    private var passageKeys: [Data] = []
    private var keys: [PassageKey: Data] = [:]
    private var vectors = SemanticVectorMatrix()
    /// Matrix row per entry of `passages` (`-1` until encoded) and its source ordinal.
    private var passageRows: [Int] = []
    private var passageSources: [Int] = []
    private var sourceIDs: [UUID] = []
    private var readyKeys = 0
    private var rowsDirty = true
    private var generation: UInt64 = 0
    private var lastCorpusRevision: UInt64?
    private(set) var reconcileCount = 0
    private var cancelledWarmups = 0
    private var warmer: Task<Void, Error>?
    private let minimumScore: Float?

    public func warmupCancellationCount() -> Int { cancelledWarmups }

    public init(
        encoder: (any SemanticTextEncoder)? = nil, cacheURL: URL? = nil, namespace: String = "default",
        minimumScore: Float? = nil
    ) {
        self.encoder = encoder
        self.disk = cacheURL.map { SemanticVectorCache(url: $0, namespace: namespace) }
        self.minimumScore = minimumScore
    }

    private func reconcile(_ next: [SemanticPassage], encoderID: String, corpusRevision: UInt64? = nil) {
        if !opened {
            vectors = (try? disk?.load(writer: writer)) ?? SemanticVectorMatrix()
            opened = true
            rowsDirty = true
        } else if let corpusRevision, corpusRevision == lastCorpusRevision, next.count == passages.count {
            return
        } else if next == passages {
            if let corpusRevision { lastCorpusRevision = corpusRevision }
            return
        }
        reconcileCount += 1
        lastCorpusRevision = corpusRevision
        rowsDirty = true
        if let existing = warmer {
            existing.cancel()
            cancelledWarmups += 1
            warmer = nil
        }
        generation &+= 1
        passages = next
        var wanted: [PassageKey: Data] = [:]
        wanted.reserveCapacity(next.count)
        var nextKeys: [Data] = []
        nextKeys.reserveCapacity(next.count)
        for p in next {
            let pKey = PassageKey(p)
            let fingerprint =
                keys[pKey] ?? wanted[pKey]
                ?? Data(SHA256.hash(data: Data("\(encoderID)/v1/\(p.sourceID)/\(p.chunk)/\(p.text)".utf8)))
            wanted[pKey] = fingerprint
            nextKeys.append(fingerprint)
        }
        keys = wanted
        passageKeys = nextKeys
        let stale = Set(vectors.keys).subtracting(wanted.values)
        if !stale.isEmpty {
            for key in stale { vectors.remove(key) }
            try? disk?.update(adding: [:], removing: stale, writer: writer)
        }
    }

    /// A clean installation can skip creation of the corpus entirely. On uninstall, erase
    /// existing derived vectors without walking the paper or note texts.
    public func isAvailable() async -> Bool {
        guard let encoder else { return false }
        if await encoder.isInstalled() { return true }
        if !passages.isEmpty || (!opened && disk.map { FileManager.default.fileExists(atPath: $0.url.path) } == true) {
            reconcile([], encoderID: encoder.identifier)
        }
        return false
    }

    public func isWarm() -> Bool {
        refreshRows()
        return !keys.isEmpty && readyKeys == keys.count
    }

    /// Fraction of the current corpus whose semantic vectors are ready in memory (`0.0 ... 1.0`).
    public func coverage() -> Double {
        guard !keys.isEmpty else { return 1.0 }
        refreshRows()
        return Double(readyKeys) / Double(keys.count)
    }

    public func removeSources(_ ids: Set<UUID>) {
        guard opened, !ids.isEmpty, let encoder, passages.contains(where: { ids.contains($0.sourceID) }) else { return }
        reconcile(passages.filter { !ids.contains($0.sourceID) }, encoderID: encoder.identifier)
    }

    public func prepare(_ passages: [SemanticPassage], corpusRevision: UInt64? = nil) async throws {
        guard let encoder else { return }
        reconcile(passages, encoderID: encoder.identifier, corpusRevision: corpusRevision)
        let version = generation
        guard await encoder.isInstalled(), version == generation else { return }
        try await warmup(encoder, version: version).value
    }

    private func warmup(_ encoder: any SemanticTextEncoder, version: UInt64) -> Task<Void, Error> {
        if let warmer { return warmer }
        let task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                try await self.fill(encoder, generation: version)
            } catch {
                await self.finished(version)
                throw error
            }
            await self.finished(version)
        }
        warmer = task
        return task
    }

    private func fill(_ encoder: any SemanticTextEncoder, generation version: UInt64) async throws {
        let missingIndices = passages.indices.filter { !vectors.contains(passageKeys[$0]) }
        var pendingDiskAdditions: [Data: [Float]] = [:]
        let diskFlushThreshold = 64
        defer {
            if !pendingDiskAdditions.isEmpty {
                try? disk?.update(adding: pendingDiskAdditions, removing: [], writer: writer)
            }
        }
        for start in stride(from: 0, to: missingIndices.count, by: 4) {
            try Task.checkCancellation()
            guard version == generation else { return }
            let batchIndices = missingIndices[start..<min(start + 4, missingIndices.count)].filter {
                !vectors.contains(passageKeys[$0])
            }
            guard !batchIndices.isEmpty else { continue }
            let output = try await encoder.encode(batchIndices.map { passages[$0].text }, as: .passage)
            try Task.checkCancellation()
            guard version == generation, output.count == batchIndices.count else { return }
            for (index, raw) in zip(batchIndices, output) {
                let key = passageKeys[index]
                guard let unit = Self.unit(raw), vectors.insert(key, unit) else { continue }
                pendingDiskAdditions[key] = unit
            }
            rowsDirty = true
            if pendingDiskAdditions.count >= diskFlushThreshold {
                let toWrite = pendingDiskAdditions
                pendingDiskAdditions.removeAll(keepingCapacity: true)
                try? disk?.update(adding: toWrite, removing: [], writer: writer)
            }
            await Task.yield()
        }
    }

    /// Rebuilds per-passage matrix rows and source ordinals after the corpus or vectors change,
    /// so each query walks plain arrays instead of hashing every passage text and fingerprint.
    private func refreshRows() {
        guard rowsDirty else { return }
        var ordinal: [UUID: Int] = [:]
        sourceIDs = []
        passageSources = passages.map { p in
            if let known = ordinal[p.sourceID] { return known }
            ordinal[p.sourceID] = sourceIDs.count
            sourceIDs.append(p.sourceID)
            return sourceIDs.count - 1
        }
        passageRows = passageKeys.map { vectors.row(of: $0) ?? -1 }
        readyKeys = keys.values.reduce(into: 0) { count, key in
            if vectors.contains(key) { count += 1 }
        }
        rowsDirty = false
    }

    public func matches(
        _ query: String, passages: [SemanticPassage], allowed: Set<UUID>, limit: Int,
        corpusRevision: UInt64? = nil, includeSecondary: Bool = false
    ) async throws -> [SemanticMatch] {
        guard let encoder else { return [] }
        reconcile(passages, encoderID: encoder.identifier, corpusRevision: corpusRevision)
        let version = generation
        guard !allowed.isEmpty, limit > 0, !query.isEmpty, await encoder.isInstalled(), version == generation else {
            return []
        }
        do {
            if !isWarm() {
                if keys.count <= 4 {
                    // A tiny corpus finishes within a single encoding batch; await it so cold
                    // small libraries do not race with background warmup.
                    try await warmup(encoder, version: version).value
                } else if coverage() < 0.85 {
                    // Never mix a heavily under-warmed vector subset into RRF. Warm in the
                    // background and let callers serve a consistent lexical ranking until >=85%
                    // coverage is ready; incremental single-note edits on a warm library keep
                    // serving existing vectors while filling only the delta in the background.
                    _ = warmup(encoder, version: version)
                    return []
                } else {
                    _ = warmup(encoder, version: version)
                }
            }
            guard isWarm() || coverage() >= 0.85, version == generation,
                let encoded = try await encoder.retrievalQuery(String(query.prefix(1_600))),
                let queryVector = Self.unit(encoded.vector), version == generation,
                queryVector.count == vectors.dimension
            else { return [] }
            refreshRows()
            let eligibleSource = sourceIDs.map(allowed.contains)
            var candidates = 0
            for i in passages.indices where passageRows[i] >= 0 && eligibleSource[passageSources[i]] { candidates += 1 }
            // One matrix-vector product beats per-row dot products unless few rows are eligible.
            let allScores = candidates * 4 >= vectors.rowCount ? vectors.scores(queryVector) : nil
            let primary = minimumScore ?? encoded.minimum
            let broaden =
                includeSecondary && minimumScore == nil && encoder is DeviceSemanticEncoder
                && primary == DeviceSemanticEncoder.calibratedMinimum
            let threshold = broaden ? DeviceSemanticEncoder.secondaryMinimum : primary
            var best = [(score: Float, index: Int)?](repeating: nil, count: sourceIDs.count)
            for i in passages.indices {
                if i & 4_095 == 0 { try Task.checkCancellation() }
                let row = passageRows[i]
                let source = passageSources[i]
                guard row >= 0, eligibleSource[source] else { continue }
                let score = allScores?[row] ?? vectors.score(row: row, queryVector)
                guard score >= threshold else { continue }
                if let current = best[source],
                    current.score > score
                        || (current.score == score && passages[current.index].chunk <= passages[i].chunk)
                {
                    continue
                }
                best[source] = (score, i)
            }
            let ranked = best.compactMap { $0 }.map { SemanticMatch(passage: passages[$0.index], score: $0.score) }
                .sorted {
                    if $0.score != $1.score { return $0.score > $1.score }
                    return $0.passage.sourceID.uuidString < $1.passage.sourceID.uuidString
                }
            return Self.accepted(ranked, minimum: primary, limit: limit, calibrated: broaden)
        } catch {
            try Task.checkCancellation()
            return []
        }
    }

    /// The top result must pass the original gate. At most the first five ranks can
    /// include a weaker alternative. No relaxed results for memory or background jobs.
    static func accepted(_ ranked: [SemanticMatch], minimum: Float, limit: Int, calibrated: Bool = false)
        -> [SemanticMatch]
    {
        guard limit > 0, let first = ranked.first, first.score >= minimum else { return [] }
        var hits = [SemanticMatch]()
        for hit in ranked.prefix(limit) {
            if hit.score < minimum && hits.count >= 5 { break }
            var candidate = hit
            if calibrated, first.score > 0 {
                // RRF alone gives an almost equal vote to a tail hit and the strongest match.
                let relative = Double(hit.score / first.score)
                candidate.rankSupport = hit.score < minimum ? 0.25 * relative : relative
            }
            hits.append(candidate)
        }
        return hits
    }

    private func finished(_ version: UInt64) {
        if version == generation { warmer = nil }
    }

    private static func unit(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty, vector.count <= 4096 else { return nil }
        let norm = sqrt(vDSP.sumOfSquares(vector))
        guard norm.isFinite, norm > 0 else { return nil }
        return vDSP.divide(vector, norm)
    }

    public nonisolated static func fused(
        lexical: [UUID], semantic: [UUID], lexicalSupport: [UUID: Double] = [:], semanticSupport: [UUID: Double] = [:],
        lexicalWeight: Double = 1.0, semanticWeight: Double = 1.0
    ) -> [UUID] {
        if semantic.isEmpty { return lexical }
        if lexical.isEmpty { return semantic }
        return fused(
            lists: [
                (ids: lexical, weight: lexicalWeight, support: lexicalSupport),
                (ids: semantic, weight: semanticWeight, support: semanticSupport),
            ],
            k: 31,
            tieBreakOrder: lexical)
    }

    /// Unified multi-way Reciprocal Rank Fusion shared across 2-way (lexical + semantic) and
    /// 3-way (lexical + semantic + knowledge graph PPR) retrieval pipelines.
    public nonisolated static func fused(
        lists: [(ids: [UUID], weight: Double, support: [UUID: Double])],
        k: Double = 60,
        tieBreakOrder: [UUID]? = nil
    ) -> [UUID] {
        var scores: [UUID: Double] = [:]
        for list in lists where list.weight > 0 && !list.ids.isEmpty {
            for (rank, id) in list.ids.enumerated() {
                let boost = list.support[id] ?? 1.0
                scores[id, default: 0] += list.weight * boost / (k + Double(rank))
            }
        }
        let exactOrder = tieBreakOrder.map { Dictionary(uniqueKeysWithValues: $0.enumerated().map { ($1, $0) }) }
        return scores.keys.sorted { lhs, rhs in
            if scores[lhs] != scores[rhs] { return scores[lhs]! > scores[rhs]! }
            if let exactOrder {
                return (exactOrder[lhs] ?? Int.max) < (exactOrder[rhs] ?? Int.max)
            }
            return lhs.uuidString < rhs.uuidString
        }
    }
}
