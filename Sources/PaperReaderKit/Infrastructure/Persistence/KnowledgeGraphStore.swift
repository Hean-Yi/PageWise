import CSQLite
import Darwin
import Foundation

/// Disposable SQLite store for the local scholarly knowledge graph under
/// `DerivedIndexes/knowledge_graph.sqlite`. Reuses a persistent WAL connection with inode/device
/// validation and can be wiped and rebuilt deterministically from the main library database.
public actor KnowledgeGraphStore {
    private struct FileIdentity: Equatable {
        let dev: dev_t
        let ino: ino_t
    }

    private let url: URL
    private nonisolated(unsafe) var handle: OpaquePointer?
    private var identity: FileIdentity?
    private var configured = false

    public init(root: URL) {
        url = root.appendingPathComponent("DerivedIndexes", isDirectory: true)
            .appendingPathComponent("knowledge_graph.sqlite")
    }

    deinit {
        if let db = handle {
            sqlite3_close_v2(db)
            handle = nil
        }
    }

    private static func fileIdentity(at path: String) -> FileIdentity? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileIdentity(dev: info.st_dev, ino: info.st_ino)
    }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        let currentIdentity = Self.fileIdentity(at: url.path)
        if let db = handle, currentIdentity != identity {
            sqlite3_close_v2(db)
            handle = nil
            identity = nil
            configured = false
        }
        if handle == nil {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var opened: OpaquePointer?
            guard
                sqlite3_open_v2(
                    url.path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
                    == SQLITE_OK,
                let db = opened
            else {
                if let opened { sqlite3_close_v2(opened) }
                throw LibraryRecords.writeFailure
            }
            handle = db
            identity = Self.fileIdentity(at: url.path)
            configured = false
        }
        guard let db = handle else { throw LibraryRecords.writeFailure }
        if !configured {
            try LibraryStore.execute(db, "PRAGMA journal_mode=WAL")
            try LibraryStore.execute(db, "PRAGMA synchronous=NORMAL")
            try LibraryStore.execute(db, "PRAGMA busy_timeout=5000")
            try Self.prepareSchema(db)
            configured = true
        }
        return try body(db)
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
            try LibraryRecords.statement(db, "SELECT value FROM kg_meta WHERE key='fingerprint'") { stmt in
                if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
                    fingerprint = String(cString: ptr)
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
                fingerprint: fingerprint)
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
        let preservedSemantic = KnowledgeGraphEngine.invalidateStaleSemanticEdges(
            in: KnowledgeGraphSnapshot(
                nodes: existing.nodes.filter { $0.kind == .entity },
                edges: existing.edges.filter { edge in
                    edge.layer == .semantic
                        && edge.evidencePaperID.map(validPaperIDs.contains) ?? false
                }),
            validNoteHashes: validNoteHashes,
            at: now)

        let activeSemanticNodeIDs = Set(
            preservedSemantic.activeEdges.flatMap { [$0.sourceID, $0.targetID] })
        let liveEntityNodes = preservedSemantic.nodes.filter { activeSemanticNodeIDs.contains($0.id) }

        let merged = KnowledgeGraphSnapshot(
            nodes: (structural.nodes + liveEntityNodes).sorted { $0.id < $1.id },
            edges: (structural.edges + preservedSemantic.edges).sorted { $0.id < $1.id },
            fingerprint: structural.fingerprint)
        try persistFullSnapshot(merged)
        return merged
    }

    /// Merges newly extracted semantic entity nodes and edges into the store atomically.
    public func mergeSemantic(
        nodes newNodes: [KnowledgeGraphNode],
        edges newEdges: [KnowledgeGraphEdge],
        validNoteHashes: [UUID: String],
        at now: Date = Date()
    ) throws -> KnowledgeGraphSnapshot {
        var current = try loadSnapshot()
        current = KnowledgeGraphEngine.invalidateStaleSemanticEdges(
            in: current, validNoteHashes: validNoteHashes, at: now)
        var nodeMap = Dictionary(uniqueKeysWithValues: current.nodes.map { ($0.id, $0) })
        for node in newNodes { nodeMap[node.id] = node }
        var edgeMap = Dictionary(uniqueKeysWithValues: current.edges.map { ($0.id, $0) })
        for edge in newEdges { edgeMap[edge.id] = edge }
        let merged = KnowledgeGraphSnapshot(
            nodes: nodeMap.values.sorted { $0.id < $1.id },
            edges: edgeMap.values.sorted { $0.id < $1.id },
            fingerprint: current.fingerprint)
        try persistFullSnapshot(merged)
        return merged
    }

    public func reset() {
        if let db = handle {
            sqlite3_close_v2(db)
            handle = nil
            identity = nil
            configured = false
        }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(atPath: url.path + "-wal")
        try? FileManager.default.removeItem(atPath: url.path + "-shm")
    }

    private func persistFullSnapshot(_ snapshot: KnowledgeGraphSnapshot) throws {
        let encoder = JSONEncoder()
        try withDatabase { db in
            try LibraryStore.transaction(db) {
                try LibraryStore.execute(db, "DELETE FROM kg_nodes")
                try LibraryStore.execute(db, "DELETE FROM kg_edges")
                try LibraryRecords.statement(db, "INSERT OR REPLACE INTO kg_meta(key, value) VALUES('fingerprint', ?)")
                {
                    stmt in
                    try LibraryRecords.bind(Data(snapshot.fingerprint.utf8), to: 1, in: stmt)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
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
