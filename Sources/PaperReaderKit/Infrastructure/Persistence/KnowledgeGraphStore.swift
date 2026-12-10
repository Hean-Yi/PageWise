import CSQLite
import Foundation

/// Disposable SQLite store for the local scholarly knowledge graph under
/// `DerivedIndexes/knowledge_graph.sqlite`. Reuses a persistent WAL connection with inode/device
/// validation, applies incremental row diffs, and can be wiped and rebuilt deterministically from
/// the main library database.
public actor KnowledgeGraphStore {
    private let url: URL
    private let connection: SQLitePersistentHandle

    public init(root: URL) {
        let dbURL = root.appendingPathComponent("DerivedIndexes", isDirectory: true)
            .appendingPathComponent("knowledge_graph.sqlite")
        self.url = dbURL
        self.connection = SQLitePersistentHandle(url: dbURL) { db in
            try SQLiteHelpers.execute(db, "PRAGMA journal_mode=WAL")
            try SQLiteHelpers.execute(db, "PRAGMA synchronous=NORMAL")
            try SQLiteHelpers.execute(db, "PRAGMA busy_timeout=5000")
            try Self.prepareSchema(db)
        }
    }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try connection.withDatabase(body)
    }

    private static func prepareSchema(_ db: OpaquePointer) throws {
        try SQLiteHelpers.execute(
            db,
            """
            CREATE TABLE IF NOT EXISTS kg_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            )
            """)
        try SQLiteHelpers.execute(
            db,
            """
            CREATE TABLE IF NOT EXISTS kg_nodes (
                id TEXT PRIMARY KEY,
                payload BLOB NOT NULL
            )
            """)
        try SQLiteHelpers.execute(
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
        try SQLiteHelpers.execute(
            db, "CREATE INDEX IF NOT EXISTS idx_kg_edges_src ON kg_edges(source_id) WHERE invalid_at IS NULL")
        try SQLiteHelpers.execute(
            db, "CREATE INDEX IF NOT EXISTS idx_kg_edges_tgt ON kg_edges(target_id) WHERE invalid_at IS NULL")
        try SQLiteHelpers.execute(
            db, "CREATE INDEX IF NOT EXISTS idx_kg_edges_paper ON kg_edges(evidence_paper) WHERE invalid_at IS NULL")
    }

    public func loadSnapshot() throws -> KnowledgeGraphSnapshot {
        try withDatabase { db in
            var fingerprint = ""
            var scannedNoteHashes = Set<String>()
            var dismissedEdgeIDs = Set<String>()
            try SQLiteHelpers.prepare(db, "SELECT key, value FROM kg_meta") { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let key = SQLiteHelpers.columnText(stmt, column: 0),
                        let value = SQLiteHelpers.columnText(stmt, column: 1)
                    else { continue }
                    switch key {
                    case "fingerprint":
                        fingerprint = value
                    case "scanned_note_hashes":
                        if let list = try? JSONCoding.decode([String].self, from: Data(value.utf8)) {
                            scannedNoteHashes = Set(list)
                        }
                    case "dismissed_edge_ids":
                        if let list = try? JSONCoding.decode([String].self, from: Data(value.utf8)) {
                            dismissedEdgeIDs = Set(list)
                        }
                    default:
                        break
                    }
                }
            }
            var nodes: [KnowledgeGraphNode] = []
            try SQLiteHelpers.prepare(db, "SELECT payload FROM kg_nodes") { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let data = SQLiteHelpers.columnBlob(stmt, column: 0), !data.isEmpty,
                        let node = try? JSONCoding.decode(KnowledgeGraphNode.self, from: data)
                    else { continue }
                    nodes.append(node)
                }
            }
            var edges: [KnowledgeGraphEdge] = []
            try SQLiteHelpers.prepare(db, "SELECT payload FROM kg_edges") { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let data = SQLiteHelpers.columnBlob(stmt, column: 0), !data.isEmpty,
                        let edge = try? JSONCoding.decode(KnowledgeGraphEdge.self, from: data)
                    else { continue }
                    edges.append(edge)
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
        let loadedExisting = try? loadSnapshot()
        let existing = loadedExisting ?? KnowledgeGraphSnapshot()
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
        try persistSnapshot(merged, from: loadedExisting)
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
        let prior = try loadSnapshot()
        let current = KnowledgeGraphEngine.invalidateStaleSemanticEdges(
            in: prior, validNoteHashes: validNoteHashes, at: now)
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
        try persistSnapshot(merged, from: prior)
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
        try persistSnapshot(replaced, from: current)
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
        try persistSnapshot(updated, from: current)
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
        try persistSnapshot(updated, from: current)
        return updated
    }

    public func reset() {
        connection.resetAndDeleteBackingFiles()
    }

    private func persistSnapshot(_ snapshot: KnowledgeGraphSnapshot, from previous: KnowledgeGraphSnapshot?) throws {
        do {
            try writeSnapshotRows(snapshot, from: previous)
        } catch {
            // Disposable derived database: if the SQLite file was corrupted on disk, wipe and retry once.
            reset()
            try writeSnapshotRows(snapshot, from: nil)
        }
    }

    private static func hasLegacyBlobKeys(_ db: OpaquePointer) -> Bool {
        let checks = [
            "SELECT 1 FROM kg_meta WHERE typeof(key)='blob' OR typeof(value)='blob' LIMIT 1",
            "SELECT 1 FROM kg_nodes WHERE typeof(id)='blob' LIMIT 1",
            "SELECT 1 FROM kg_edges WHERE typeof(id)='blob' OR typeof(source_id)='blob' LIMIT 1",
        ]
        for sql in checks {
            if (try? SQLiteHelpers.prepare(db, sql) { sqlite3_step($0) == SQLITE_ROW }) == true {
                return true
            }
        }
        return false
    }

    private func writeSnapshotRows(_ snapshot: KnowledgeGraphSnapshot, from previous: KnowledgeGraphSnapshot?) throws {
        try withDatabase { db in
            try SQLiteHelpers.withImmediateTransaction(db) {
                let effectivePrevious = (previous != nil && !Self.hasLegacyBlobKeys(db)) ? previous : nil
                if effectivePrevious == nil {
                    try SQLiteHelpers.execute(db, "DELETE FROM kg_meta")
                    try SQLiteHelpers.execute(db, "DELETE FROM kg_nodes")
                    try SQLiteHelpers.execute(db, "DELETE FROM kg_edges")
                }

                // 1. Diff kg_meta
                var metaUpdates: [(String, String)] = []
                if effectivePrevious?.fingerprint != snapshot.fingerprint {
                    metaUpdates.append(("fingerprint", snapshot.fingerprint))
                }
                if effectivePrevious?.scannedNoteHashes != snapshot.scannedNoteHashes {
                    let scannedJSON = String(
                        decoding: (try? JSONCoding.encode(snapshot.scannedNoteHashes.sorted())) ?? Data("[]".utf8),
                        as: UTF8.self)
                    metaUpdates.append(("scanned_note_hashes", scannedJSON))
                }
                if effectivePrevious?.dismissedEdgeIDs != snapshot.dismissedEdgeIDs {
                    let dismissedJSON = String(
                        decoding: (try? JSONCoding.encode(snapshot.dismissedEdgeIDs.sorted())) ?? Data("[]".utf8),
                        as: UTF8.self)
                    metaUpdates.append(("dismissed_edge_ids", dismissedJSON))
                }
                if !metaUpdates.isEmpty {
                    try SQLiteHelpers.prepare(db, "INSERT OR REPLACE INTO kg_meta(key, value) VALUES(?, ?)") { stmt in
                        for (key, value) in metaUpdates {
                            try SQLiteHelpers.bindText(key, to: 1, in: stmt)
                            try SQLiteHelpers.bindText(value, to: 2, in: stmt)
                            guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
                            sqlite3_reset(stmt)
                        }
                    }
                }

                // 2. Diff kg_nodes
                let nodesToUpsert: [KnowledgeGraphNode]
                let nodeIDsToDelete: [String]
                if let prev = effectivePrevious {
                    var prevNodes = Dictionary(uniqueKeysWithValues: prev.nodes.map { ($0.id, $0) })
                    var changed: [KnowledgeGraphNode] = []
                    for node in snapshot.nodes {
                        if prevNodes.removeValue(forKey: node.id) != node {
                            changed.append(node)
                        }
                    }
                    nodesToUpsert = changed
                    nodeIDsToDelete = Array(prevNodes.keys)
                } else {
                    nodesToUpsert = snapshot.nodes
                    nodeIDsToDelete = []
                }

                if !nodeIDsToDelete.isEmpty {
                    try SQLiteHelpers.prepare(db, "DELETE FROM kg_nodes WHERE id = ?") { stmt in
                        for id in nodeIDsToDelete {
                            try SQLiteHelpers.bindText(id, to: 1, in: stmt)
                            guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
                            sqlite3_reset(stmt)
                        }
                    }
                }
                if !nodesToUpsert.isEmpty {
                    try SQLiteHelpers.prepare(db, "INSERT OR REPLACE INTO kg_nodes(id, payload) VALUES(?, ?)") { stmt in
                        for node in nodesToUpsert {
                            let data = try JSONCoding.encode(node)
                            try SQLiteHelpers.bindText(node.id, to: 1, in: stmt)
                            try SQLiteHelpers.bindBlob(data, to: 2, in: stmt)
                            guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
                            sqlite3_reset(stmt)
                        }
                    }
                }

                // 3. Diff kg_edges
                let edgesToUpsert: [KnowledgeGraphEdge]
                let edgeIDsToDelete: [String]
                if let prev = effectivePrevious {
                    var prevEdges = Dictionary(uniqueKeysWithValues: prev.edges.map { ($0.id, $0) })
                    var changed: [KnowledgeGraphEdge] = []
                    for edge in snapshot.edges {
                        if prevEdges.removeValue(forKey: edge.id) != edge {
                            changed.append(edge)
                        }
                    }
                    edgesToUpsert = changed
                    edgeIDsToDelete = Array(prevEdges.keys)
                } else {
                    edgesToUpsert = snapshot.edges
                    edgeIDsToDelete = []
                }

                if !edgeIDsToDelete.isEmpty {
                    try SQLiteHelpers.prepare(db, "DELETE FROM kg_edges WHERE id = ?") { stmt in
                        for id in edgeIDsToDelete {
                            try SQLiteHelpers.bindText(id, to: 1, in: stmt)
                            guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
                            sqlite3_reset(stmt)
                        }
                    }
                }
                if !edgesToUpsert.isEmpty {
                    try SQLiteHelpers.prepare(
                        db,
                        """
                        INSERT OR REPLACE INTO kg_edges(
                            id, layer, source_id, target_id, evidence_paper, evidence_note, invalid_at, payload
                        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                        """
                    ) { stmt in
                        for edge in edgesToUpsert {
                            let data = try JSONCoding.encode(edge)
                            try SQLiteHelpers.bindText(edge.id, to: 1, in: stmt)
                            try SQLiteHelpers.bindText(edge.layer.rawValue, to: 2, in: stmt)
                            try SQLiteHelpers.bindText(edge.sourceID, to: 3, in: stmt)
                            try SQLiteHelpers.bindText(edge.targetID, to: 4, in: stmt)
                            try SQLiteHelpers.bindOptionalText(edge.evidencePaperID?.uuidString, to: 5, in: stmt)
                            try SQLiteHelpers.bindOptionalText(edge.evidenceNoteID?.uuidString, to: 6, in: stmt)
                            if let invalidAt = edge.invalidAt {
                                sqlite3_bind_double(stmt, 7, invalidAt.timeIntervalSince1970)
                            } else {
                                sqlite3_bind_null(stmt, 7)
                            }
                            try SQLiteHelpers.bindBlob(data, to: 8, in: stmt)
                            guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
                            sqlite3_reset(stmt)
                        }
                    }
                }
            }
        }
    }
}
