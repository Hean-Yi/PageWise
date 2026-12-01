import CSQLite
import Foundation

/// Disposable SQLite store for the local scholarly knowledge graph under
/// `DerivedIndexes/knowledge_graph.sqlite`. Reuses a persistent WAL connection with inode/device
/// validation and can be wiped and rebuilt deterministically from the main library database.
public actor KnowledgeGraphStore {
    private let url: URL
    private let connection: SQLitePersistentHandle

    public init(root: URL) {
        let dbURL = root.appendingPathComponent("DerivedIndexes", isDirectory: true)
            .appendingPathComponent("knowledge_graph.sqlite")
        self.url = dbURL
        self.connection = SQLitePersistentHandle(url: dbURL) { db in
            try LibraryStore.execute(db, "PRAGMA journal_mode=WAL")
            try LibraryStore.execute(db, "PRAGMA synchronous=NORMAL")
            try LibraryStore.execute(db, "PRAGMA busy_timeout=5000")
            try Self.prepareSchema(db)
        }
    }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try connection.withDatabase(body)
    }

    private static func prepareSchema(_ db: OpaquePointer) throws {
        try LibraryStore.execute(
            db,
            """
            CREATE TABLE IF NOT EXISTS kg_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            )
            """)
        try LibraryStore.execute(
            db,
            """
            CREATE TABLE IF NOT EXISTS kg_nodes (
                id TEXT PRIMARY KEY,
                payload BLOB NOT NULL
            )
            """)
        try LibraryStore.execute(
            db,
            """
            CREATE TABLE IF NOT EXISTS kg_edges (
                id TEXT PRIMARY KEY,
                layer TEXT NOT NULL,
                source_id TEXT NOT NULL,
                target_id TEXT NOT NULL,
                evidence_paper TEXT,
                evidence_note TEXT,
                invalid_at REAL,
                payload BLOB NOT NULL
            )
            """)
        try LibraryStore.execute(
            db, "CREATE INDEX IF NOT EXISTS idx_kg_edges_src ON kg_edges(source_id) WHERE invalid_at IS NULL")
        try LibraryStore.execute(
            db, "CREATE INDEX IF NOT EXISTS idx_kg_edges_tgt ON kg_edges(target_id) WHERE invalid_at IS NULL")
        try LibraryStore.execute(
            db, "CREATE INDEX IF NOT EXISTS idx_kg_edges_paper ON kg_edges(evidence_paper) WHERE invalid_at IS NULL")
    }

    public func loadSnapshot() throws -> KnowledgeGraphSnapshot {
        try withDatabase { db in
            let decoder = JSONDecoder()
            var fingerprint = ""
            var scannedNoteHashes = Set<String>()
            var dismissedEdgeIDs = Set<String>()
            try LibraryRecords.statement(db, "SELECT key, value FROM kg_meta") { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let kPtr = sqlite3_column_text(stmt, 0), let vPtr = sqlite3_column_text(stmt, 1) else {
                        continue
                    }
                    let key = String(cString: kPtr)
                    let value = String(cString: vPtr)
                    switch key {
                    case "fingerprint":
                        fingerprint = value
                    case "scanned_note_hashes":
                        if let list = try? decoder.decode([String].self, from: Data(value.utf8)) {
                            scannedNoteHashes = Set(list)
                        }
                    case "dismissed_edge_ids":
                        if let list = try? decoder.decode([String].self, from: Data(value.utf8)) {
                            dismissedEdgeIDs = Set(list)
                        }
                    default:
                        break
                    }
                }
            }
            var nodes: [KnowledgeGraphNode] = []
            try LibraryRecords.statement(db, "SELECT payload FROM kg_nodes") { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let count = Int(sqlite3_column_bytes(stmt, 0))
                    guard count > 0, let bytes = sqlite3_column_blob(stmt, 0) else { continue }
                    if let node = try? decoder.decode(
                        KnowledgeGraphNode.self, from: Data(bytes: bytes, count: count))
                    {
                        nodes.append(node)
                    }
                }
            }
            var edges: [KnowledgeGraphEdge] = []
            try LibraryRecords.statement(db, "SELECT payload FROM kg_edges") { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let count = Int(sqlite3_column_bytes(stmt, 0))
                    guard count > 0, let bytes = sqlite3_column_blob(stmt, 0) else { continue }
                    if let edge = try? decoder.decode(
                        KnowledgeGraphEdge.self, from: Data(bytes: bytes, count: count))
                    {
                        edges.append(edge)
                    }
                }
            }
            return KnowledgeGraphSnapshot(
                nodes: nodes.sorted { $0.id < $1.id },
                edges: edges.sorted { $0.id < $1.id },
                fingerprint: fingerprint,
                scannedNoteHashes: scannedNoteHashes,
                dismissedEdgeIDs: dismissedEdgeIDs)
        }
    }

    /// Replaces the deterministic structural layer atomically while preserving valid semantic edges
    /// whose grounding notes remain current and removing any orphaned paper nodes/edges.
    public func saveStructuralSnapshot(
        _ structural: KnowledgeGraphSnapshot,
        validPaperIDs: Set<UUID>,
        validNoteHashes: [UUID: String],
        now: Date = Date()
    ) throws -> KnowledgeGraphSnapshot {
        let existing = (try? loadSnapshot()) ?? KnowledgeGraphSnapshot()
        let dismissed = existing.dismissedEdgeIDs
        let preservedSemantic = KnowledgeGraphEngine.invalidateStaleSemanticEdges(
            in: KnowledgeGraphSnapshot(
                nodes: existing.nodes.filter { $0.kind == .entity },
                edges: existing.edges.filter { edge in
                    edge.layer == .semantic
                        && !dismissed.contains(edge.id)
                        && edge.evidencePaperID.map(validPaperIDs.contains) ?? false
                },
                dismissedEdgeIDs: dismissed),
            validNoteHashes: validNoteHashes,
            at: now)

        // Prune invalidated semantic edges on structural sync so stale claims do not accumulate
        // unboundedly across rebuilds.
        let liveSemanticEdges = preservedSemantic.activeEdges
        let activeSemanticNodeIDs = Set(
            liveSemanticEdges.flatMap { [$0.sourceID, $0.targetID] })
        let liveEntityNodes = preservedSemantic.nodes.filter { activeSemanticNodeIDs.contains($0.id) }
        let liveNoteHashValues = Set(validNoteHashes.values)
        let retainedScanned = existing.scannedNoteHashes.intersection(liveNoteHashValues)

        let merged = KnowledgeGraphSnapshot(
            nodes: (structural.nodes + liveEntityNodes).sorted { $0.id < $1.id },
            edges: (structural.edges + liveSemanticEdges).sorted { $0.id < $1.id },
            fingerprint: structural.fingerprint,
            scannedNoteHashes: retainedScanned,
            dismissedEdgeIDs: dismissed)
        try persistFullSnapshot(merged)
        return merged
    }

    /// Merges newly extracted semantic entity nodes and edges into the store atomically,
    /// respecting user-dismissed edge tombstones and recording scanned note revision hashes.
    public func mergeSemantic(
        nodes newNodes: [KnowledgeGraphNode],
        edges newEdges: [KnowledgeGraphEdge],
        validNoteHashes: [UUID: String],
        scannedHashes: Set<String> = [],
        at now: Date = Date()
    ) throws -> KnowledgeGraphSnapshot {
        var current = try loadSnapshot()
        current = KnowledgeGraphEngine.invalidateStaleSemanticEdges(
            in: current, validNoteHashes: validNoteHashes, at: now)
        let dismissed = current.dismissedEdgeIDs
        var nodeMap = Dictionary(uniqueKeysWithValues: current.nodes.map { ($0.id, $0) })
        for node in newNodes { nodeMap[node.id] = node }
        var edgeMap = Dictionary(
            uniqueKeysWithValues: current.activeEdges.map { ($0.id, $0) })
        for edge in newEdges where !dismissed.contains(edge.id) {
            edgeMap[edge.id] = edge
        }
        let activeNodeIDs = Set(edgeMap.values.flatMap { [$0.sourceID, $0.targetID] })
        let prunedNodes = nodeMap.values.filter { $0.kind != .entity || activeNodeIDs.contains($0.id) }
        let liveNoteHashValues = Set(validNoteHashes.values)
        let retainedScanned = current.scannedNoteHashes.union(scannedHashes).intersection(liveNoteHashValues)
        let merged = KnowledgeGraphSnapshot(
            nodes: prunedNodes.sorted { $0.id < $1.id },
            edges: edgeMap.values.sorted { $0.id < $1.id },
            fingerprint: current.fingerprint,
            scannedNoteHashes: retainedScanned,
            dismissedEdgeIDs: dismissed)
        try persistFullSnapshot(merged)
        return merged
    }

    /// Atomically replaces the entire semantic layer (entity nodes and semantic edges) while
    /// preserving the structural skeleton, scanned note hashes, and dismissed tombstones.
    /// Used after entity alias consolidation so absorbed aliases and superseded edges are removed
    /// instead of coexisting with their canonical replacements.
    public func replaceSemanticLayer(
        nodes semanticNodes: [KnowledgeGraphNode],
        edges semanticEdges: [KnowledgeGraphEdge],
        validNoteHashes: [UUID: String],
        at now: Date = Date()
    ) throws -> KnowledgeGraphSnapshot {
        let current = try loadSnapshot()
        let dismissed = current.dismissedEdgeIDs
        let structuralNodes = current.nodes.filter { $0.kind != .entity }
        let structuralEdges = current.edges.filter { $0.layer != .semantic }
        let candidateSemantic = KnowledgeGraphEngine.invalidateStaleSemanticEdges(
            in: KnowledgeGraphSnapshot(
                nodes: semanticNodes.filter { $0.kind == .entity },
                edges: semanticEdges.filter { $0.layer == .semantic && !dismissed.contains($0.id) },
                dismissedEdgeIDs: dismissed),
            validNoteHashes: validNoteHashes,
            at: now)
        let activeSemanticEdges = candidateSemantic.activeEdges
        let activeEntityIDs = Set(activeSemanticEdges.flatMap { [$0.sourceID, $0.targetID] })
        let liveEntityNodes = candidateSemantic.nodes.filter { activeEntityIDs.contains($0.id) }
        let liveNoteHashValues = Set(validNoteHashes.values)
        let retainedScanned = current.scannedNoteHashes.intersection(liveNoteHashValues)
        let replaced = KnowledgeGraphSnapshot(
            nodes: (structuralNodes + liveEntityNodes).sorted { $0.id < $1.id },
            edges: (structuralEdges + activeSemanticEdges).sorted { $0.id < $1.id },
            fingerprint: current.fingerprint,
            scannedNoteHashes: retainedScanned,
            dismissedEdgeIDs: dismissed)
        try persistFullSnapshot(replaced)
        return replaced
    }

    /// Records note revision hashes that were scanned for semantic claims (including empty results)
    /// so repeated extraction triggers never burn tokens on already-inspected notes.
    public func recordScannedNoteHashes(
        _ hashes: Set<String>,
        validNoteHashes: [UUID: String]
    ) throws -> KnowledgeGraphSnapshot {
        guard !hashes.isEmpty else { return try loadSnapshot() }
        let current = try loadSnapshot()
        let liveNoteHashValues = Set(validNoteHashes.values)
        let retainedScanned = current.scannedNoteHashes.union(hashes).intersection(liveNoteHashValues)
        let updated = KnowledgeGraphSnapshot(
            nodes: current.nodes,
            edges: current.edges,
            fingerprint: current.fingerprint,
            scannedNoteHashes: retainedScanned,
            dismissedEdgeIDs: current.dismissedEdgeIDs)
        try persistFullSnapshot(updated)
        return updated
    }

    /// Permanently dismisses a semantic edge via a tombstone ID so it is removed immediately and
    /// cannot be resurrected by future extraction passes.
    public func dismissSemanticEdge(id edgeID: String) throws -> KnowledgeGraphSnapshot {
        let current = try loadSnapshot()
        var dismissed = current.dismissedEdgeIDs
        dismissed.insert(edgeID)
        if dismissed.count > 500 {
            dismissed = Set(dismissed.sorted().suffix(500))
        }
        let remainingEdges = current.edges.filter { $0.id != edgeID }
        let activeNodeIDs = Set(remainingEdges.filter(\.isActive).flatMap { [$0.sourceID, $0.targetID] })
        let remainingNodes = current.nodes.filter { $0.kind != .entity || activeNodeIDs.contains($0.id) }
        let updated = KnowledgeGraphSnapshot(
            nodes: remainingNodes.sorted { $0.id < $1.id },
            edges: remainingEdges.sorted { $0.id < $1.id },
            fingerprint: current.fingerprint,
            scannedNoteHashes: current.scannedNoteHashes,
            dismissedEdgeIDs: dismissed)
        try persistFullSnapshot(updated)
        return updated
    }

    public func reset() {
        connection.close()
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(atPath: url.path + "-wal")
        try? FileManager.default.removeItem(atPath: url.path + "-shm")
    }

    private func persistFullSnapshot(_ snapshot: KnowledgeGraphSnapshot) throws {
        do {
            try writeSnapshotRows(snapshot)
        } catch {
            // Disposable derived database: if the SQLite file was corrupted on disk, wipe and retry once.
            reset()
            try writeSnapshotRows(snapshot)
        }
    }

    private func writeSnapshotRows(_ snapshot: KnowledgeGraphSnapshot) throws {
        let encoder = JSONEncoder()
        try withDatabase { db in
            try LibraryStore.transaction(db) {
                try LibraryStore.execute(db, "DELETE FROM kg_nodes")
                try LibraryStore.execute(db, "DELETE FROM kg_edges")
                try LibraryRecords.statement(db, "INSERT OR REPLACE INTO kg_meta(key, value) VALUES(?, ?)") { stmt in
                    let scannedJSON = String(
                        decoding: (try? encoder.encode(snapshot.scannedNoteHashes.sorted())) ?? Data("[]".utf8),
                        as: UTF8.self)
                    let dismissedJSON = String(
                        decoding: (try? encoder.encode(snapshot.dismissedEdgeIDs.sorted())) ?? Data("[]".utf8),
                        as: UTF8.self)
                    let metaPairs: [(String, String)] = [
                        ("fingerprint", snapshot.fingerprint),
                        ("scanned_note_hashes", scannedJSON),
                        ("dismissed_edge_ids", dismissedJSON),
                    ]
                    for (k, v) in metaPairs {
                        try LibraryRecords.bind(Data(k.utf8), to: 1, in: stmt)
                        try LibraryRecords.bind(Data(v.utf8), to: 2, in: stmt)
                        guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
                        sqlite3_reset(stmt)
                    }
                }
                try LibraryRecords.statement(db, "INSERT INTO kg_nodes(id, payload) VALUES(?, ?)") { stmt in
                    for node in snapshot.nodes {
                        let data = try encoder.encode(node)
                        try LibraryRecords.bind(Data(node.id.utf8), to: 1, in: stmt)
                        try LibraryRecords.bind(data, to: 2, in: stmt)
                        guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
                        sqlite3_reset(stmt)
                    }
                }
                try LibraryRecords.statement(
                    db,
                    """
                    INSERT INTO kg_edges(id, layer, source_id, target_id, evidence_paper, evidence_note, invalid_at, payload)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                    """
                ) { stmt in
                    for edge in snapshot.edges {
                        let data = try encoder.encode(edge)
                        try LibraryRecords.bind(Data(edge.id.utf8), to: 1, in: stmt)
                        try LibraryRecords.bind(Data(edge.layer.rawValue.utf8), to: 2, in: stmt)
                        try LibraryRecords.bind(Data(edge.sourceID.utf8), to: 3, in: stmt)
                        try LibraryRecords.bind(Data(edge.targetID.utf8), to: 4, in: stmt)
                        if let paperID = edge.evidencePaperID {
                            try LibraryRecords.bind(Data(paperID.uuidString.utf8), to: 5, in: stmt)
                        } else {
                            sqlite3_bind_null(stmt, 5)
                        }
                        if let noteID = edge.evidenceNoteID {
                            try LibraryRecords.bind(Data(noteID.uuidString.utf8), to: 6, in: stmt)
                        } else {
                            sqlite3_bind_null(stmt, 6)
                        }
                        if let invalidAt = edge.invalidAt {
                            sqlite3_bind_double(stmt, 7, invalidAt.timeIntervalSince1970)
                        } else {
                            sqlite3_bind_null(stmt, 7)
                        }
                        try LibraryRecords.bind(data, to: 8, in: stmt)
                        guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
                        sqlite3_reset(stmt)
                    }
                }
            }
        }
    }
}
