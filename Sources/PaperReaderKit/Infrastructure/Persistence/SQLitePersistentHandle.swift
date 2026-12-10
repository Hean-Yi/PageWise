import CSQLite
import Darwin
import Foundation

/// Shared low-level SQLite statement, binding, column extraction, and transaction helpers.
enum SQLiteHelpers {
    static var transientDestructor: sqlite3_destructor_type {
        unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    }

    static func isCorruption(_ code: Int32) -> Bool {
        let primary = code & 0xFF
        return primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB
    }

    static func isCorruption(_ db: OpaquePointer) -> Bool {
        isCorruption(sqlite3_errcode(db))
    }

    static func removeDatabaseFiles(at url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(atPath: url.path + "-wal")
        try? FileManager.default.removeItem(atPath: url.path + "-shm")
    }

    static func execute(
        _ db: OpaquePointer, _ sql: String,
        failure: any Error = ReaderError.message("书库事务失败，原有内容未被替换。")
    ) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw failure
        }
    }

    static func withImmediateTransaction<T>(
        _ db: OpaquePointer,
        failure: any Error = ReaderError.message("书库事务失败，原有内容未被替换。"),
        _ body: () throws -> T
    ) throws -> T {
        try execute(db, "BEGIN IMMEDIATE", failure: failure)
        do {
            let value = try body()
            try execute(db, "COMMIT", failure: failure)
            return value
        } catch {
            try? execute(db, "ROLLBACK", failure: failure)
            throw error
        }
    }

    static func prepare<T>(
        _ db: OpaquePointer, _ sql: String,
        failure: any Error = LibraryRecords.writeFailure,
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw failure
        }
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    static func bindText(
        _ text: String, to column: Int32, in stmt: OpaquePointer,
        failure: any Error = LibraryRecords.writeFailure
    ) throws {
        let status = text.withCString { pointer in
            sqlite3_bind_text(stmt, column, pointer, -1, transientDestructor)
        }
        guard status == SQLITE_OK else { throw failure }
    }

    static func bindOptionalText(
        _ text: String?, to column: Int32, in stmt: OpaquePointer,
        failure: any Error = LibraryRecords.writeFailure
    ) throws {
        if let text {
            try bindText(text, to: column, in: stmt, failure: failure)
        } else {
            guard sqlite3_bind_null(stmt, column) == SQLITE_OK else { throw failure }
        }
    }

    static func bindBlob(
        _ data: Data, to column: Int32, in stmt: OpaquePointer,
        failure: any Error = LibraryRecords.writeFailure
    ) throws {
        let status = data.withUnsafeBytes {
            sqlite3_bind_blob64(stmt, column, $0.baseAddress, UInt64($0.count), transientDestructor)
        }
        guard status == SQLITE_OK else { throw failure }
    }

    static func columnText(_ stmt: OpaquePointer, column: Int32) -> String? {
        guard let raw = sqlite3_column_text(stmt, column) else { return nil }
        return String(cString: raw)
    }

    static func columnBlob(_ stmt: OpaquePointer, column: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(stmt, column) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, column)))
    }

    static func integer(
        _ db: OpaquePointer, _ sql: String,
        failure: any Error = LibraryRecords.writeFailure
    ) throws -> Int64 {
        try prepare(db, sql, failure: failure) { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw failure }
            return sqlite3_column_int64(stmt, 0)
        }
    }
}

/// Thread-safe persistent SQLite WAL connection with inode/device validation.
/// Automatically closes and reopens the handle if the backing file was deleted or replaced on disk,
/// preventing silent writes to unlinked files across disposable index stores.
/// When `url` is `nil`, manages a thread-safe in-memory `:memory:` database.
final class SQLitePersistentHandle: @unchecked Sendable {
    private struct FileIdentity: Equatable {
        let dev: dev_t
        let ino: ino_t
    }

    let url: URL?
    private let openFailure: any Error
    private let configure: (OpaquePointer) throws -> Void
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var identity: FileIdentity?
    private var configured = false

    init(
        url: URL?,
        openFailure: any Error = LibraryRecords.writeFailure,
        configure: @escaping (OpaquePointer) throws -> Void
    ) {
        self.url = url
        self.openFailure = openFailure
        self.configure = configure
    }

    deinit {
        close()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
    }

    /// Closes the connection and deletes the backing SQLite file (plus `-wal`/`-shm` sidecars)
    /// so the next `withDatabase` call creates a clean database from scratch.
    func resetAndDeleteBackingFiles() {
        lock.lock()
        defer { lock.unlock() }
        closeLocked()
        if let url {
            SQLiteHelpers.removeDatabaseFiles(at: url)
        }
    }

    func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        let db = try openAndConfigureLocked()
        return try body(db)
    }

    /// Executes `body`, automatically wiping and rebuilding the backing SQLite file once if a
    /// corruption error (`SQLITE_CORRUPT` / `SQLITE_NOTADB`) is encountered during open, configure,
    /// or query execution on a file-backed disposable index.
    func withCorruptionRecovery<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        do {
            let db = try openAndConfigureLocked()
            return try body(db)
        } catch {
            guard let url else { throw error }
            let corrupted = handle.map(SQLiteHelpers.isCorruption) ?? true
            guard corrupted else { throw error }
            closeLocked()
            SQLiteHelpers.removeDatabaseFiles(at: url)
            let db = try openAndConfigureLocked()
            return try body(db)
        }
    }

    private func closeLocked() {
        if let db = handle {
            sqlite3_close_v2(db)
            handle = nil
            identity = nil
            configured = false
        }
    }

    private func openAndConfigureLocked() throws -> OpaquePointer {
        if let url {
            let currentIdentity = Self.fileIdentity(at: url.path)
            if handle != nil, currentIdentity != identity {
                closeLocked()
            }
        }
        if handle == nil {
            let path: String
            if let url {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                path = url.path
            } else {
                path = ":memory:"
            }
            var opened: OpaquePointer?
            let status = sqlite3_open_v2(
                path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
            guard status == SQLITE_OK, let db = opened else {
                if let opened { sqlite3_close_v2(opened) }
                throw openFailure
            }
            handle = db
            identity = url.flatMap { Self.fileIdentity(at: $0.path) }
            configured = false
        }
        guard let db = handle else { throw openFailure }
        if !configured {
            do {
                try configure(db)
            } catch {
                // Keep `handle` intact briefly only if caller inspects error code; otherwise reset on next open.
                configured = false
                throw error
            }
            configured = true
        }
        return db
    }

    private static func fileIdentity(at path: String) -> FileIdentity? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileIdentity(dev: info.st_dev, ino: info.st_ino)
    }
}
