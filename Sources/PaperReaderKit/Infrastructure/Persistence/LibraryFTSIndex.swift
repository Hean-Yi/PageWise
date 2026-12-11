import CSQLite
import Foundation

/// Rebuildable SQLite FTS5 index providing BM25 passage ranking for local paper search.
/// Persists to `DerivedIndexes/search.sqlite` when given a file URL (eliminating cold-start full
/// rebuilds and RAM duplication), while falling back to `:memory:` for ephemeral tests.
/// Uses `SQLitePersistentHandle` for thread safety, inode validation, and automatic corruption recovery.
final class LibraryFTSIndex: @unchecked Sendable {
    struct Hit: Sendable {
        let paperID: UUID
        let blockID: UUID?
        let sourcePage: Int?
        let title: String
        let excerpt: String
        let score: Int
    }

    struct BatchUpsert: Sendable {
        let paperID: UUID
        let title: String
        let passages: [(blockID: UUID?, sourcePage: Int?, text: String)]
        let fingerprint: String?
    }

    struct PassageRecord: Sendable {
        let blockID: UUID?
        let sourcePage: Int?
        let text: String
    }

    private static let schemaVersion: Int32 = 2

    private let connection: SQLitePersistentHandle
    private var available = false
    private(set) var writeTransactionCount = 0

    init(url: URL? = nil) {
        let isFileBacked = url != nil
        self.connection = SQLitePersistentHandle(url: url) { db in
            if isFileBacked {
                try SQLiteHelpers.execute(db, "PRAGMA journal_mode=WAL")
                try SQLiteHelpers.execute(db, "PRAGMA synchronous=NORMAL")
                try SQLiteHelpers.execute(db, "PRAGMA busy_timeout=5000")
            }
            let currentVersion = try SQLiteHelpers.prepare(db, "PRAGMA user_version") { stmt -> Int32 in
                sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int(stmt, 0) : 0
            }
            if currentVersion != Self.schemaVersion {
                try SQLiteHelpers.execute(
                    db,
                    """
                    DROP TABLE IF EXISTS paper_fts;
                    DROP TABLE IF EXISTS paper_fts_trigram;
                    DROP TABLE IF EXISTS paper_fts_meta;
                    DROP TABLE IF EXISTS paper_fts_rows;
                    """)
            }
            let ddl = """
                CREATE VIRTUAL TABLE IF NOT EXISTS paper_fts USING fts5(
                    paper_id UNINDEXED,
                    block_id UNINDEXED,
                    source_page UNINDEXED,
                    title,
                    body,
                    title_cjk2,
                    body_cjk2,
                    tokenize = 'unicode61 remove_diacritics 2'
                );
                CREATE TABLE IF NOT EXISTS paper_fts_meta (
                    paper_id TEXT PRIMARY KEY,
                    fingerprint TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS paper_fts_rows (
                    paper_id TEXT NOT NULL,
                    row_id INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_fts_rows_paper ON paper_fts_rows(paper_id);
                PRAGMA user_version = \(Self.schemaVersion);
                """
            try SQLiteHelpers.execute(db, ddl)
        }
        // Eagerly initialize schema with corruption auto-recovery so corrupt files are wiped & rebuilt immediately.
        if (try? connection.withCorruptionRecovery { _ in () }) != nil {
            self.available = true
        }
    }

    var isAvailable: Bool { available }

    /// Emits space-separated CJK 2-grams (plus standalone 1-char CJK runs) for FTS5 `unicode61` indexing.
    /// Pure ASCII text returns `""` in O(n) with zero allocations; non-CJK gaps insert an `"x"` boundary
    /// token so adjacent CJK runs cannot falsely match across punctuation or Latin words.
    static func cjkBigrams(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return "" }
        var output = ""
        var prev: UnicodeScalar?
        var runLength = 0
        func flushRun(addBoundary: Bool) {
            if runLength == 1, let single = prev {
                if !output.isEmpty { output.append(" ") }
                output.unicodeScalars.append(single)
            }
            if runLength > 0, addBoundary {
                output.append(" x")
            }
            prev = nil
            runLength = 0
        }
        for scalar in text.unicodeScalars {
            if scalar.properties.isIdeographic {
                if let previous = prev {
                    if !output.isEmpty { output.append(" ") }
                    output.unicodeScalars.append(previous)
                    output.unicodeScalars.append(scalar)
                }
                prev = scalar
                runLength += 1
            } else {
                flushRun(addBoundary: true)
            }
        }
        flushRun(addBoundary: false)
        return output
    }

    private func withRecoveredDB<T>(_ body: (OpaquePointer) throws -> T) -> T? {
        guard available else { return nil }
        return try? connection.withCorruptionRecovery(body)
    }

    func allPaperIDs() -> Set<UUID> {
        withRecoveredDB { db in
            let sql = "SELECT paper_id FROM paper_fts_meta UNION SELECT DISTINCT paper_id FROM paper_fts_rows"
            return try SQLiteHelpers.prepare(db, sql) { stmt in
                var ids = Set<UUID>()
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let raw = SQLiteHelpers.columnText(stmt, column: 0), let id = UUID(uuidString: raw) {
                        ids.insert(id)
                    }
                }
                return ids
            }
        } ?? []
    }

    func allFingerprints() -> [UUID: String] {
        withRecoveredDB { db in
            try SQLiteHelpers.prepare(db, "SELECT paper_id, fingerprint FROM paper_fts_meta") { stmt in
                var result: [UUID: String] = [:]
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let raw = SQLiteHelpers.columnText(stmt, column: 0),
                        let id = UUID(uuidString: raw),
                        let fp = SQLiteHelpers.columnText(stmt, column: 1)
                    {
                        result[id] = fp
                    }
                }
                return result
            }
        } ?? [:]
    }

    func storedFingerprint(for paperID: UUID) -> String? {
        withRecoveredDB { db in
            try Self.storedFingerprintLocked(for: paperID, in: db)
        } ?? nil
    }

    private static func storedFingerprintLocked(for paperID: UUID, in db: OpaquePointer) throws -> String? {
        try SQLiteHelpers.prepare(db, "SELECT fingerprint FROM paper_fts_meta WHERE paper_id = ?") { stmt in
            try SQLiteHelpers.bindText(paperID.uuidString, to: 1, in: stmt)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return SQLiteHelpers.columnText(stmt, column: 0)
        }
    }

    func remove(paperID: UUID) {
        _ = withRecoveredDB { db in
            try SQLiteHelpers.withImmediateTransaction(db) {
                try Self.removeLocked(paperID: paperID, in: db)
            }
            writeTransactionCount += 1
        }
    }

    private static func removeLocked(paperID: UUID, in db: OpaquePointer) throws {
        // Use indexed rowid mapping to avoid full-table FTS scans on UNINDEXED `paper_id`.
        let deleteFTSSQL = "DELETE FROM paper_fts WHERE rowid IN (SELECT row_id FROM paper_fts_rows WHERE paper_id = ?)"
        try SQLiteHelpers.prepare(db, deleteFTSSQL) { stmt in
            try SQLiteHelpers.bindText(paperID.uuidString, to: 1, in: stmt)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
        }
        try SQLiteHelpers.prepare(db, "DELETE FROM paper_fts_rows WHERE paper_id = ?") { stmt in
            try SQLiteHelpers.bindText(paperID.uuidString, to: 1, in: stmt)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
        }
        try SQLiteHelpers.prepare(db, "DELETE FROM paper_fts_meta WHERE paper_id = ?") { stmt in
            try SQLiteHelpers.bindText(paperID.uuidString, to: 1, in: stmt)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
        }
    }

    func replace(
        paperID: UUID, title: String, passages: [(blockID: UUID?, sourcePage: Int?, text: String)],
        fingerprint: String? = nil
    ) {
        replaceBatch(
            removing: [],
            upserting: [BatchUpsert(paperID: paperID, title: title, passages: passages, fingerprint: fingerprint)])
    }

    /// Reconciles removals and upserts inside a single `BEGIN IMMEDIATE ... COMMIT` transaction,
    /// avoiding per-paper fsync overhead when refreshing medium-to-large libraries (500–2000 papers).
    func replaceBatch(removing: [UUID], upserting: [BatchUpsert]) {
        guard !removing.isEmpty || !upserting.isEmpty else { return }
        _ = withRecoveredDB { db in
            try SQLiteHelpers.withImmediateTransaction(db) {
                for paperID in removing {
                    try Self.removeLocked(paperID: paperID, in: db)
                }
                for item in upserting {
                    if let fp = item.fingerprint,
                        try Self.storedFingerprintLocked(for: item.paperID, in: db) == fp
                    {
                        continue
                    }
                    try Self.removeLocked(paperID: item.paperID, in: db)
                    let rows =
                        item.passages.isEmpty
                        ? [(blockID: UUID?.none, sourcePage: Int?.none, text: "")]
                        : item.passages
                    try Self.insertRowsLocked(paperID: item.paperID, title: item.title, rows: rows, in: db)
                    if let fp = item.fingerprint {
                        try SQLiteHelpers.prepare(
                            db, "INSERT OR REPLACE INTO paper_fts_meta(paper_id, fingerprint) VALUES (?, ?)"
                        ) { stmt in
                            try SQLiteHelpers.bindText(item.paperID.uuidString, to: 1, in: stmt)
                            try SQLiteHelpers.bindText(fp, to: 2, in: stmt)
                            guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
                        }
                    }
                }
            }
            writeTransactionCount += 1
        }
    }

    private static func insertRowsLocked(
        paperID: UUID, title: String, rows: [(blockID: UUID?, sourcePage: Int?, text: String)],
        in db: OpaquePointer
    ) throws {
        let sql =
            "INSERT INTO paper_fts(paper_id, block_id, source_page, title, body, title_cjk2, body_cjk2) VALUES (?, ?, ?, ?, ?, ?, ?)"
        let mapSQL = "INSERT INTO paper_fts_rows(paper_id, row_id) VALUES (?, ?)"
        let titleCJK2 = cjkBigrams(title)
        try SQLiteHelpers.prepare(db, sql) { stmt in
            try SQLiteHelpers.prepare(db, mapSQL) { mapStmt in
                for row in rows {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    try SQLiteHelpers.bindText(paperID.uuidString, to: 1, in: stmt)
                    try SQLiteHelpers.bindOptionalText(row.blockID?.uuidString, to: 2, in: stmt)
                    if let page = row.sourcePage {
                        sqlite3_bind_int(stmt, 3, Int32(page))
                    } else {
                        sqlite3_bind_null(stmt, 3)
                    }
                    try SQLiteHelpers.bindText(title, to: 4, in: stmt)
                    try SQLiteHelpers.bindText(row.text, to: 5, in: stmt)
                    try SQLiteHelpers.bindText(titleCJK2, to: 6, in: stmt)
                    try SQLiteHelpers.bindText(cjkBigrams(row.text), to: 7, in: stmt)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
                    let rowID = sqlite3_last_insert_rowid(db)
                    sqlite3_reset(mapStmt)
                    try SQLiteHelpers.bindText(paperID.uuidString, to: 1, in: mapStmt)
                    sqlite3_bind_int64(mapStmt, 2, rowID)
                    guard sqlite3_step(mapStmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
                }
            }
        }
    }

    /// Reads persisted passages for a single paper in insertion order using the indexed rowid map.
    func passages(for paperID: UUID) -> [PassageRecord] {
        withRecoveredDB { db in
            let sql = """
                SELECT f.block_id, f.source_page, f.body
                FROM paper_fts_rows r
                JOIN paper_fts f ON f.rowid = r.row_id
                WHERE r.paper_id = ?
                ORDER BY r.row_id ASC
                """
            return try SQLiteHelpers.prepare(db, sql) { stmt in
                try SQLiteHelpers.bindText(paperID.uuidString, to: 1, in: stmt)
                var result: [PassageRecord] = []
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let blockID = SQLiteHelpers.columnText(stmt, column: 0).flatMap(UUID.init(uuidString:))
                    let sourcePage =
                        sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 1))
                    let text = SQLiteHelpers.columnText(stmt, column: 2) ?? ""
                    if blockID == nil && sourcePage == nil && text.isEmpty { continue }
                    result.append(PassageRecord(blockID: blockID, sourcePage: sourcePage, text: text))
                }
                return result
            }
        } ?? []
    }

    /// Reads the single passage at `chunk` offset for a paper (used to resolve semantic hit anchors on demand).
    func passage(for paperID: UUID, chunk: Int) -> PassageRecord? {
        guard chunk >= 0 else { return nil }
        return withRecoveredDB { db in
            let sql = """
                SELECT f.block_id, f.source_page, f.body
                FROM paper_fts_rows r
                JOIN paper_fts f ON f.rowid = r.row_id
                WHERE r.paper_id = ?
                ORDER BY r.row_id ASC
                LIMIT 1 OFFSET ?
                """
            return try SQLiteHelpers.prepare(db, sql) { stmt in
                try SQLiteHelpers.bindText(paperID.uuidString, to: 1, in: stmt)
                sqlite3_bind_int(stmt, 2, Int32(chunk))
                guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
                let blockID = SQLiteHelpers.columnText(stmt, column: 0).flatMap(UUID.init(uuidString:))
                let sourcePage =
                    sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 1))
                let text = SQLiteHelpers.columnText(stmt, column: 2) ?? ""
                if blockID == nil && sourcePage == nil && text.isEmpty { return nil }
                return PassageRecord(blockID: blockID, sourcePage: sourcePage, text: text)
            }
        } ?? nil
    }

    func search(terms: Set<String>, requireAllTerms: Bool = true, limit: Int) -> [Hit] {
        guard available, limit > 0 else { return [] }
        let sanitized = terms.compactMap { raw -> String? in
            let clean = raw.filter { $0.isLetter || $0.isNumber }
            guard !clean.isEmpty else { return nil }
            return "{title body} : \"\(clean)\"*"
        }.sorted()
        guard !sanitized.isEmpty else { return [] }
        let matchQuery = sanitized.joined(separator: requireAllTerms ? " AND " : " OR ")
        return withRecoveredDB { db in
            try Self.runQueryLocked(matchQuery: matchQuery, limit: limit, in: db)
        } ?? []
    }

    /// CJK 2-gram BM25 lookup supporting 2-character terms (`"模型"`, `"对齐"`) and >=3-character
    /// phrase queries (`"注意 意力 力机 机制"`) directly via SQLite FTS5 without linear scans.
    func searchCJK(terms: Set<String>, requireAllTerms: Bool = false, limit: Int) -> [Hit] {
        guard available, limit > 0 else { return [] }
        let clauses = terms.compactMap { raw -> String? in
            let runs = Self.cjkBigrams(raw)
                .split(separator: "x")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !runs.isEmpty else { return nil }
            if runs.count == 1 {
                return "{title_cjk2 body_cjk2} : \"\(runs[0])\""
            }
            return "(" + runs.map { "{title_cjk2 body_cjk2} : \"\($0)\"" }.joined(separator: " AND ") + ")"
        }.sorted()
        guard !clauses.isEmpty else { return [] }
        let matchQuery = clauses.joined(separator: requireAllTerms ? " AND " : " OR ")
        return withRecoveredDB { db in
            try Self.runQueryLocked(matchQuery: matchQuery, limit: limit, in: db)
        } ?? []
    }

    private static func runQueryLocked(
        matchQuery: String, limit: Int, in db: OpaquePointer
    ) throws -> [Hit] {
        let sql = """
            SELECT paper_id, block_id, source_page, title, body,
                   bm25(paper_fts, 0.0, 0.0, 0.0, 5.0, 1.0, 5.0, 1.0) AS rank
            FROM paper_fts
            WHERE paper_fts MATCH ?
            ORDER BY rank ASC, paper_id ASC, rowid ASC
            LIMIT ?
            """
        return try SQLiteHelpers.prepare(db, sql) { stmt in
            try SQLiteHelpers.bindText(matchQuery, to: 1, in: stmt)
            sqlite3_bind_int(stmt, 2, Int32(min(max(limit * 8, 32), 512)))

            var seenPapers = Set<UUID>()
            var hits: [Hit] = []
            while true {
                let status = sqlite3_step(stmt)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw LibraryRecords.writeFailure }
                guard let rawPaper = SQLiteHelpers.columnText(stmt, column: 0),
                    let paperID = UUID(uuidString: rawPaper),
                    seenPapers.insert(paperID).inserted
                else { continue }
                let blockID = SQLiteHelpers.columnText(stmt, column: 1).flatMap(UUID.init(uuidString:))
                let sourcePage =
                    sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 2)) + 1
                let title = SQLiteHelpers.columnText(stmt, column: 3) ?? ""
                let body = SQLiteHelpers.columnText(stmt, column: 4) ?? ""
                let bm25Score = sqlite3_column_double(stmt, 5)
                // FTS5 bm25() returns negative scores where more negative indicates a stronger match.
                let normalizedScore = max(1, Int(((-bm25Score) * 100).rounded()))
                hits.append(
                    Hit(
                        paperID: paperID, blockID: blockID, sourcePage: sourcePage, title: title,
                        excerpt: String(body.prefix(1_400)), score: normalizedScore))
                if hits.count >= limit { break }
            }
            return hits
        }
    }
}
