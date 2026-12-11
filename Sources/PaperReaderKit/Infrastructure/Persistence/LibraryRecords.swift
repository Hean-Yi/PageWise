import CSQLite
import Foundation

/// A collection's order lives in a small, separate row. Prepending an imported paper never
/// rewrites the accumulated blocks, translations or notes of the papers that shift one slot.
struct LibraryRecords {
    let db: OpaquePointer

    init(_ db: OpaquePointer) { self.db = db }

    func read(into state: inout LibraryState) throws {
        state.papers = try ordered("papers")
        state.readingNotes = try ordered("notes")
        state.highlights = try ordered("highlights")
        state.chats = try ordered("chats")
        state.memories = try ordered("memories")
        state.reading = try ordered("reading")
        state.bookmarks = try ordered("bookmarks")
        try enumerate("workspace") { key, data in
            state.workspace[key] = try JSONCoding.decode(PaperWorkspace.self, from: data)
        }
    }

    @discardableResult func write(from old: LibraryState, to state: LibraryState) throws -> Bool {
        var writer = RecordWriter(db)
        defer { writer.finalize() }
        let titles = try sync("papers", old.papers, state.papers, writer: &writer) { $0.title != $1.title }
        let notes = try sync("notes", old.readingNotes, state.readingNotes, writer: &writer)
        try sync("highlights", old.highlights, state.highlights, writer: &writer)
        let chats = try sync("chats", old.chats, state.chats, writer: &writer)
        let memories = try sync("memories", old.memories, state.memories, writer: &writer) {
            !$0.sameResearchContent(as: $1)
        }
        try sync("reading", old.reading, state.reading, writer: &writer)
        try sync("bookmarks", old.bookmarks, state.bookmarks, writer: &writer)
        if old.workspace != state.workspace {
            for (key, value) in state.workspace where old.workspace[key] != value {
                try writer.put("workspace", key, JSONCoding.encode(value))
            }
            for key in old.workspace.keys where state.workspace[key] == nil {
                try writer.remove("workspace", key)
            }
        }
        return titles || notes || chats || memories
    }

    private func ordered<T: Decodable & Identifiable>(_ kind: String) throws -> [T] where T.ID == UUID {
        var order = [UUID]()
        var records = [UUID: T]()
        try enumerate(kind) { key, data in
            if key.isEmpty {
                order = try JSONCoding.decode([UUID].self, from: data)
            } else {
                let value = try JSONCoding.decode(T.self, from: data)
                guard value.id.uuidString == key else { throw Self.inconsistent }
                records[value.id] = value
            }
        }
        guard order.count == records.count else { throw Self.inconsistent }
        return try order.map { id in
            guard let value = records.removeValue(forKey: id) else { throw Self.inconsistent }
            return value
        }
    }

    @discardableResult private func sync<T: Encodable & Equatable & Identifiable>(
        _ kind: String, _ old: [T], _ new: [T], writer: inout RecordWriter,
        affectsResearch: (T, T) -> Bool = { _, _ in true }
    ) throws -> Bool where T.ID == UUID {
        // Swift Array equality immediately succeeds for the shared COW buffer of untouched collections.
        guard old != new else { return false }
        if old.count == new.count && zip(old, new).allSatisfy({ $0.id == $1.id }) {
            var changed = false
            for (prior, next) in zip(old, new) where prior != next {
                if affectsResearch(prior, next) { changed = true }
                try writer.put(kind, next.id.uuidString, JSONCoding.encode(next))
            }
            return changed
        }
        if new.count == old.count + 1 {
            if let added = new.last,
                old.isEmpty || old[0].id == new[0].id,
                !old.contains(where: { $0.id == added.id }),
                zip(old, new).allSatisfy({ $0 == $1 })
            {
                try writer.put(kind, added.id.uuidString, JSONCoding.encode(added))
                try writer.put(kind, "", JSONCoding.encode(new.map(\.id)))
                return true
            }
            if let added = new.first,
                !old.isEmpty, old[0].id == new[1].id,
                !old.contains(where: { $0.id == added.id }),
                zip(old, new.dropFirst()).allSatisfy({ $0 == $1 })
            {
                try writer.put(kind, added.id.uuidString, JSONCoding.encode(added))
                try writer.put(kind, "", JSONCoding.encode(new.map(\.id)))
                return true
            }
        }
        var remaining = [UUID: T](minimumCapacity: old.count)
        for record in old { remaining[record.id] = record }
        var ids = [UUID]()
        ids.reserveCapacity(new.count)
        var seen = Set<UUID>(minimumCapacity: new.count)
        for record in new {
            guard seen.insert(record.id).inserted else { throw Self.inconsistent }
            ids.append(record.id)
        }
        for record in new where remaining.removeValue(forKey: record.id) != record {
            try writer.put(kind, record.id.uuidString, JSONCoding.encode(record))
        }
        for id in remaining.keys { try writer.remove(kind, id.uuidString) }
        try writer.put(kind, "", JSONCoding.encode(ids))
        return true
    }

    private func enumerate(_ kind: String, row: (String, Data) throws -> Void) throws {
        try SQLiteHelpers.prepare(db, "SELECT record_key,payload FROM library_records WHERE kind=?") { statement in
            try SQLiteHelpers.bindText(kind, to: 1, in: statement)
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { return }
                guard status == SQLITE_ROW, let key = SQLiteHelpers.columnText(statement, column: 0),
                    let data = SQLiteHelpers.columnBlob(statement, column: 1)
                else { throw Self.inconsistent }
                try row(key, data)
            }
        }
    }

    func updateMemories(_ items: [MemoryItem]) throws {
        guard !items.isEmpty else { return }
        var writer = RecordWriter(db)
        defer { writer.finalize() }
        for item in items {
            try writer.put("memories", item.id.uuidString, JSONCoding.encode(item))
        }
    }

    private struct RecordWriter {
        let db: OpaquePointer
        private var putStmt: OpaquePointer?
        private var removeStmt: OpaquePointer?

        init(_ db: OpaquePointer) { self.db = db }

        mutating func finalize() {
            if let stmt = putStmt {
                sqlite3_finalize(stmt)
                putStmt = nil
            }
            if let stmt = removeStmt {
                sqlite3_finalize(stmt)
                removeStmt = nil
            }
        }

        mutating func put(_ kind: String, _ key: String, _ value: Data) throws {
            let stmt = try Self.reusableStatement(
                &putStmt, db: db,
                sql: "INSERT OR REPLACE INTO library_records(kind,record_key,payload) VALUES(?,?,?)"
            )
            try SQLiteHelpers.bindText(kind, to: 1, in: stmt)
            try SQLiteHelpers.bindText(key, to: 2, in: stmt)
            try SQLiteHelpers.bindBlob(value, to: 3, in: stmt)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
        }

        mutating func remove(_ kind: String, _ key: String) throws {
            let stmt = try Self.reusableStatement(
                &removeStmt, db: db,
                sql: "DELETE FROM library_records WHERE kind=? AND record_key=?"
            )
            try SQLiteHelpers.bindText(kind, to: 1, in: stmt)
            try SQLiteHelpers.bindText(key, to: 2, in: stmt)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryRecords.writeFailure }
        }

        private static func reusableStatement(
            _ slot: inout OpaquePointer?, db: OpaquePointer, sql: String
        ) throws -> OpaquePointer {
            if let existing = slot {
                sqlite3_reset(existing)
                sqlite3_clear_bindings(existing)
                return existing
            }
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
                throw LibraryRecords.writeFailure
            }
            slot = prepared
            return prepared
        }
    }

    static func blob(_ stmt: OpaquePointer, column: Int32) throws -> Data {
        guard let data = SQLiteHelpers.columnBlob(stmt, column: column) else { throw inconsistent }
        return data
    }

    private static var inconsistent: ReaderError { .message("书库记录或顺序无效，原资料已保留。") }
    static var writeFailure: ReaderError { .message("无法完成书库事务，请检查磁盘空间和读写权限。") }
}
