import Foundation

/// Local, self-contained exports. Neither preferences nor the Keychain are part of the archive.
public enum LibraryArchive {
    private static let database = "library.sqlite"
    private static let manifest = "PageWise.json"
    private static var files: FileManager { FileManager.default }
    private struct Inventory: Codable, Equatable {
        let format: Int
        let hashes: [String: String]
    }
    private static var invalid: ReaderError {
        .message("书库文件缺失、内容不符或包含不支持的链接。请检查原始 PDF 和备份目录。")
    }

    private static func check(_ file: URL, directory: Bool = false) throws {
        let info = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
        guard info.isSymbolicLink == false, directory ? info.isDirectory == true : info.isRegularFile == true
        else { throw invalid }
    }

    public static func problems(in root: URL, papers: [Paper]) async throws -> [String] {
        var missing = [String]()
        for paper in papers {
            try Task.checkCancellation()
            do {
                let relative = "Papers/\(paper.id.uuidString)/original.pdf"
                guard relative == paper.originalPath else { throw invalid }
                let pdf = root.appendingPathComponent(relative)
                try check(root.appendingPathComponent("Papers"), directory: true)
                try check(pdf.deletingLastPathComponent(), directory: true)
                try check(pdf)
                guard try PDFImporter.streamPDFDigest(at: pdf) == paper.digest else { throw invalid }
            } catch is CancellationError { throw CancellationError() } catch { missing.append(paper.displayTitle) }
        }
        return missing
    }

    private static func inventory(_ root: URL, copyingTo target: URL? = nil) throws -> Inventory {
        try check(root, directory: true)
        var hashes = [String: String]()
        func visit(_ relative: String) throws {
            try Task.checkCancellation()
            let url = root.appendingPathComponent(relative)
            let dest = target?.appendingPathComponent(relative)
            let directory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            try check(url, directory: directory)
            if directory {
                if let dest { try files.createDirectory(at: dest, withIntermediateDirectories: false) }
                for name in try files.contentsOfDirectory(atPath: url.path) {
                    if relative == "Papers", UUID(uuidString: name) == nil { continue }
                    try visit(relative + "/" + name)
                }
            } else {
                if let dest { try files.copyItem(at: url, to: dest) }
                hashes[relative] = try PDFImporter.streamPDFDigest(at: dest ?? url, requirePDF: false)
            }
        }
        try visit(database)
        if files.fileExists(atPath: root.appendingPathComponent("Papers").path) { try visit("Papers") }
        return Inventory(format: 1, hashes: hashes)
    }

    /// Read on a separate copy so migrations and WAL setup never mutate the signed-off bytes.
    private static func readState(_ root: URL) async throws -> LibraryState {
        let scratch = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: scratch) }
        try files.copyItem(at: root.appendingPathComponent(database), to: scratch.appendingPathComponent(database))
        let store = try LibraryStore(directory: scratch)
        return try await store.load()
    }

    public static func export(store: LibraryStore, to parent: URL) async throws -> URL {
        let sourcePath = store.directory.appendingPathComponent("Papers").resolvingSymlinksInPath().path + "/"
        guard !(parent.resolvingSymlinksInPath().path + "/").hasPrefix(sourcePath) else { throw invalid }
        return try await publish(parent: parent, prefix: "PageWise-Backup") { stage in
            try await store.backupSnapshot(to: stage.appendingPathComponent(database))
            let state = try await readState(stage)
            let source = store.directory.appendingPathComponent("Papers")
            let papers = stage.appendingPathComponent("Papers")
            try files.createDirectory(at: papers, withIntermediateDirectories: false)
            if !state.papers.isEmpty { try check(source, directory: true) }
            for paper in state.papers {
                try Task.checkCancellation()
                let folder = source.appendingPathComponent(paper.id.uuidString)
                try check(folder, directory: true)
                try files.copyItem(at: folder, to: papers.appendingPathComponent(paper.id.uuidString))
            }
            let snapshot = try inventory(stage)
            guard try await problems(in: stage, papers: state.papers).isEmpty else { throw invalid }
            try JSONEncoder().encode(snapshot).write(
                to: stage.appendingPathComponent(manifest), options: .withoutOverwriting)
        }
    }

    public static func restore(from backup: URL, to parent: URL) async throws -> URL {
        try check(backup, directory: true)
        guard !(parent.resolvingSymlinksInPath().path + "/").hasPrefix(backup.resolvingSymlinksInPath().path + "/")
        else { throw invalid }
        let url = backup.appendingPathComponent(manifest)
        try check(url)
        let expected = try JSONDecoder().decode(Inventory.self, from: Data(contentsOf: url))
        return try await publish(parent: parent, prefix: "PageWise-Restored") { stage in
            guard try inventory(backup, copyingTo: stage) == expected else { throw invalid }
            let state = try await readState(stage)
            guard try await problems(in: stage, papers: state.papers).isEmpty else { throw invalid }
        }
    }

    private static func publish(parent: URL, prefix: String, populate: (URL) async throws -> Void) async throws -> URL {
        let nonce = UUID().uuidString
        let stage = parent.appendingPathComponent(".PageWise-\(nonce)")
        try files.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: stage) }
        try await populate(stage)
        try Task.checkCancellation()
        let result = parent.appendingPathComponent("\(prefix)-\(nonce)")
        try files.moveItem(at: stage, to: result)
        return result
    }
}
