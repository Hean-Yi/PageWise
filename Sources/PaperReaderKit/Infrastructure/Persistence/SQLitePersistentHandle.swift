import CSQLite
import Darwin
import Foundation

/// Thread-safe persistent SQLite WAL connection with inode/device validation.
/// Automatically closes and reopens the handle if the backing file was deleted or replaced on disk,
/// preventing silent writes to unlinked files across disposable index stores.
final class SQLitePersistentHandle: @unchecked Sendable {
    private struct FileIdentity: Equatable {
        let dev: dev_t
        let ino: ino_t
    }

    let url: URL
    private let openFailure: any Error
    private let configure: (OpaquePointer) throws -> Void
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var identity: FileIdentity?
    private var configured = false

    init(
        url: URL,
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
        if let db = handle {
            sqlite3_close_v2(db)
            handle = nil
            identity = nil
            configured = false
        }
    }

    func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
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
                throw openFailure
            }
            handle = db
            identity = Self.fileIdentity(at: url.path)
            configured = false
        }
        guard let db = handle else { throw openFailure }
        if !configured {
            try configure(db)
            configured = true
        }
        return try body(db)
    }

    private static func fileIdentity(at path: String) -> FileIdentity? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileIdentity(dev: info.st_dev, ino: info.st_ino)
    }
}
