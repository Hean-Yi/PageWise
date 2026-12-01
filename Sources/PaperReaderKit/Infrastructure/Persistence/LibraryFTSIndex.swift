import CSQLite
import Foundation

/// Rebuildable SQLite FTS5 index providing BM25 passage ranking for local paper search.
/// Persists to `DerivedIndexes/search.sqlite` when given a file URL (eliminating cold-start full
/// rebuilds and RAM duplication), while falling back to `:memory:` for ephemeral tests.
final class LibraryFTSIndex {
    struct Hit: Sendable {
        let paperID: UUID
        let blockID: UUID?
        let sourcePage: Int?
        let title: String
        let excerpt: String
        let score: Int
    }

    private var db: OpaquePointer?
    private var hasTrigram = false

    init(url: URL? = nil) {
        var handle: OpaquePointer?
        let path: String
        if let url {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            path = url.path
        } else {
            path = ":memory:"
        }
        guard
            sqlite3_open_v2(
                path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
                == SQLITE_OK,
            let handle
        else {
            if let handle { sqlite3_close_v2(handle) }
            return
        }
        if url != nil {
            _ = sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil)
            _ = sqlite3_exec(handle, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
            _ = sqlite3_exec(handle, "PRAGMA busy_timeout=5000;", nil, nil, nil)
        }
        let ddl = """
            CREATE VIRTUAL TABLE IF NOT EXISTS paper_fts USING fts5(
                paper_id UNINDEXED,
                block_id UNINDEXED,
                source_page UNINDEXED,
                title,
                body,
                tokenize = 'unicode61 remove_diacritics 2'
            );
            CREATE TABLE IF NOT EXISTS paper_fts_meta (
                paper_id TEXT PRIMARY KEY,
                fingerprint TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS paper_fts_rows (
                paper_id TEXT NOT NULL,
                table_kind INTEGER NOT NULL,
                row_id INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_fts_rows_paper ON paper_fts_rows(paper_id, table_kind);
            """
        guard sqlite3_exec(handle, ddl, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close_v2(handle)
            return
        }
        let trigramDDL = """
            CREATE VIRTUAL TABLE IF NOT EXISTS paper_fts_trigram USING fts5(
                paper_id UNINDEXED,
                block_id UNINDEXED,
                source_page UNINDEXED,
                title,
                body,
                tokenize = 'trigram'
            );
            """
        hasTrigram = sqlite3_exec(handle, trigramDDL, nil, nil, nil) == SQLITE_OK
        db = handle
    }

    deinit {
        if let db { sqlite3_close_v2(db) }
    }

    var isAvailable: Bool { db != nil }

    func allPaperIDs() -> Set<UUID> {
        guard let db else { return [] }
        let sql = "SELECT paper_id FROM paper_fts_meta UNION SELECT DISTINCT paper_id FROM paper_fts_rows"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        var ids = Set<UUID>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let raw = columnText(stmt, index: 0), let id = UUID(uuidString: raw) {
                ids.insert(id)
            }
        }
        return ids
    }

    func storedFingerprint(for paperID: UUID) -> String? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard
            sqlite3_prepare_v2(db, "SELECT fingerprint FROM paper_fts_meta WHERE paper_id = ?", -1, &stmt, nil)
                == SQLITE_OK, let stmt
        else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(paperID.uuidString, at: 1, in: stmt)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnText(stmt, index: 0)
    }

    func remove(paperID: UUID) {
        guard let db else { return }
        deleteRows(paperID: paperID, table: "paper_fts", tableKind: 0, in: db)
        if hasTrigram { deleteRows(paperID: paperID, table: "paper_fts_trigram", tableKind: 1, in: db) }
        var clearRows: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM paper_fts_rows WHERE paper_id = ?", -1, &clearRows, nil) == SQLITE_OK,
            let clearRows
        {
            bindText(paperID.uuidString, at: 1, in: clearRows)
            _ = sqlite3_step(clearRows)
            sqlite3_finalize(clearRows)
        }
        var clearMeta: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM paper_fts_meta WHERE paper_id = ?", -1, &clearMeta, nil) == SQLITE_OK,
            let clearMeta
        {
            bindText(paperID.uuidString, at: 1, in: clearMeta)
            _ = sqlite3_step(clearMeta)
            sqlite3_finalize(clearMeta)
        }
    }

    private func deleteRows(paperID: UUID, table: String, tableKind: Int32, in db: OpaquePointer) {
        // Use indexed rowid mapping to avoid full-table FTS scans on UNINDEXED `paper_id`.
        let sql = """
            DELETE FROM \(table) WHERE rowid IN (
                SELECT row_id FROM paper_fts_rows WHERE paper_id = ? AND table_kind = ?
            )
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(paperID.uuidString, at: 1, in: stmt)
        sqlite3_bind_int(stmt, 2, tableKind)
        _ = sqlite3_step(stmt)
    }

    func replace(
        paperID: UUID, title: String, passages: [(blockID: UUID?, sourcePage: Int?, text: String)],
        fingerprint: String? = nil
    ) {
        guard let db else { return }
        if let fingerprint, storedFingerprint(for: paperID) == fingerprint {
            return
        }
        _ = sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        remove(paperID: paperID)
        let rows =
            passages.isEmpty
            ? [(blockID: UUID?.none, sourcePage: Int?.none, text: "")]
            : passages
        guard insertRows(paperID: paperID, title: title, rows: rows, table: "paper_fts", tableKind: 0, in: db) else {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return
        }
        if hasTrigram {
            _ = insertRows(
                paperID: paperID, title: title, rows: rows, table: "paper_fts_trigram", tableKind: 1, in: db)
        }
        if let fingerprint {
            var metaStmt: OpaquePointer?
            if sqlite3_prepare_v2(
                db, "INSERT OR REPLACE INTO paper_fts_meta(paper_id, fingerprint) VALUES (?, ?)",
                -1, &metaStmt, nil) == SQLITE_OK, let metaStmt
            {
                bindText(paperID.uuidString, at: 1, in: metaStmt)
                bindText(fingerprint, at: 2, in: metaStmt)
                _ = sqlite3_step(metaStmt)
                sqlite3_finalize(metaStmt)
            }
        }
        _ = sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    private func insertRows(
        paperID: UUID, title: String, rows: [(blockID: UUID?, sourcePage: Int?, text: String)],
        table: String, tableKind: Int32, in db: OpaquePointer
    ) -> Bool {
        var stmt: OpaquePointer?
        let sql = "INSERT INTO \(table)(paper_id, block_id, source_page, title, body) VALUES (?, ?, ?, ?, ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        var mapStmt: OpaquePointer?
        let mapSQL = "INSERT INTO paper_fts_rows(paper_id, table_kind, row_id) VALUES (?, ?, ?)"
        guard sqlite3_prepare_v2(db, mapSQL, -1, &mapStmt, nil) == SQLITE_OK, let mapStmt else { return false }
        defer { sqlite3_finalize(mapStmt) }
        for row in rows {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            bindText(paperID.uuidString, at: 1, in: stmt)
            if let blockID = row.blockID {
                bindText(blockID.uuidString, at: 2, in: stmt)
            } else {
                sqlite3_bind_null(stmt, 2)
            }
            if let page = row.sourcePage {
                sqlite3_bind_int(stmt, 3, Int32(page))
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            bindText(title, at: 4, in: stmt)
            bindText(row.text, at: 5, in: stmt)
            guard sqlite3_step(stmt) == SQLITE_DONE else { continue }
            let rowID = sqlite3_last_insert_rowid(db)
            sqlite3_reset(mapStmt)
            bindText(paperID.uuidString, at: 1, in: mapStmt)
            sqlite3_bind_int(mapStmt, 2, tableKind)
            sqlite3_bind_int64(mapStmt, 3, rowID)
            _ = sqlite3_step(mapStmt)
        }
        return true
    }

    func search(terms: Set<String>, requireAllTerms: Bool = true, limit: Int) -> [Hit] {
        guard let db, limit > 0 else { return [] }
        let sanitized = terms.compactMap { raw -> String? in
            let clean = raw.filter { $0.isLetter || $0.isNumber }
            guard !clean.isEmpty else { return nil }
            return "\"\(clean)\"*"
        }.sorted()
        guard !sanitized.isEmpty else { return [] }
        let matchQuery = sanitized.joined(separator: requireAllTerms ? " AND " : " OR ")
        return runQuery(table: "paper_fts", matchQuery: matchQuery, limit: limit, in: db)
    }

    /// Trigram BM25 lookup for >=3-character CJK or substring terms so mixed Chinese/English
    /// queries do not bypass SQLite FTS5 indexing.
    func searchTrigram(terms: Set<String>, requireAllTerms: Bool = false, limit: Int) -> [Hit] {
        guard let db, hasTrigram, limit > 0 else { return [] }
        let sanitized = terms.compactMap { raw -> String? in
            let clean = raw.filter { $0.isLetter || $0.isNumber }
            guard clean.count >= 3 else { return nil }
            return "\"\(clean)\""
        }.sorted()
        guard !sanitized.isEmpty else { return [] }
        let matchQuery = sanitized.joined(separator: requireAllTerms ? " AND " : " OR ")
        return runQuery(table: "paper_fts_trigram", matchQuery: matchQuery, limit: limit, in: db)
    }

    private func runQuery(table: String, matchQuery: String, limit: Int, in db: OpaquePointer) -> [Hit] {
        let sql = """
            SELECT paper_id, block_id, source_page, title, body, bm25(\(table), 0.0, 0.0, 0.0, 5.0, 1.0) AS rank
            FROM \(table)
            WHERE \(table) MATCH ?
            ORDER BY rank ASC, paper_id ASC, rowid ASC
            LIMIT ?
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(matchQuery, at: 1, in: stmt)
        sqlite3_bind_int(stmt, 2, Int32(min(max(limit * 8, 32), 512)))

        var seenPapers = Set<UUID>()
        var hits: [Hit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let rawPaper = columnText(stmt, index: 0), let paperID = UUID(uuidString: rawPaper),
                seenPapers.insert(paperID).inserted
            else { continue }
            let blockID = columnText(stmt, index: 1).flatMap(UUID.init(uuidString:))
            let sourcePage = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 2)) + 1
            let title = columnText(stmt, index: 3) ?? ""
            let body = columnText(stmt, index: 4) ?? ""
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

    private func bindText(_ value: String, at index: Int32, in stmt: OpaquePointer) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        value.withCString { pointer in
            _ = sqlite3_bind_text(stmt, index, pointer, -1, transient)
        }
    }

    private func columnText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard let raw = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: raw)
    }
}
