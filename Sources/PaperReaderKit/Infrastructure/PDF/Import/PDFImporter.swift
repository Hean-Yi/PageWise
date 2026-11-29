import CryptoKit
import Foundation
import PDFKit

public actor PDFImporter {
    private let root: URL
    public init(root: URL) { self.root = root }
    /// Standalone original without a pending library transaction (e.g. the local renderer).
    public func storeOriginal(at url: URL) throws -> Paper {
        let pending = try prepareOriginal(at: url)
        pending.commit()
        return pending.paper
    }

    /// Import performs no structure conversion, OCR, resource downloads or model requests.
    public func prepareOriginal(at url: URL) throws -> PendingPDFImport {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        guard url.isFileURL else { throw ReaderError.message("请选择本地 PDF 文件。") }
        let digest = try Self.streamPDFDigest(at: url)
        let id = UUID()
        let directory = root.appendingPathComponent("Papers", isDirectory: true)
        let staging = directory.appendingPathComponent(".import-\(id.uuidString)", isDirectory: true)
        let destination = directory.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        guard let lock = try ImportDirectoryLock(staging) else { throw ReaderError.message("导入目录正在使用中。") }
        try Data().write(to: PendingPDFImport.marker(in: staging, id: id), options: .withoutOverwriting)
        let stagedPDF = staging.appendingPathComponent("original.pdf")
        try FileManager.default.copyItem(at: url, to: stagedPDF)
        try Task.checkCancellation()
        guard let document = PDFDocument(url: stagedPDF), document.pageCount > 0, !document.isLocked else {
            throw ReaderError.message("无法读取 PDF，请先确认文件完整且已解锁。")
        }
        try FileManager.default.moveItem(at: staging, to: destination)
        let metadata = (document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let paper = Paper(
            id: id, title: metadata.flatMap { $0.isEmpty ? nil : $0 } ?? url.deletingPathExtension().lastPathComponent,
            digest: digest,
            originalPath: "Papers/\(id.uuidString)/original.pdf", pageCount: document.pageCount,
            blocks: [], warnings: [], canReflow: false)
        return PendingPDFImport(paper: paper, directory: destination, lock: lock)
    }

    /// Streams the PDF in 256 KiB chunks to validate the `%PDF-` header and compute SHA-256
    /// without loading large textbooks or monographs entirely into memory.
    private static func streamPDFDigest(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var headerChecked = false
        var headerBuffer = Data()
        let chunkSize = 256 * 1024
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            if !headerChecked {
                headerBuffer.append(chunk.prefix(1_024 - headerBuffer.count))
                if headerBuffer.count >= 1_024 {
                    guard headerBuffer.range(of: Data("%PDF-".utf8)) != nil else {
                        throw ReaderError.message("无法读取 PDF，请先确认文件完整且已解锁。")
                    }
                    headerChecked = true
                }
            }
            hasher.update(data: chunk)
        }
        if !headerChecked {
            guard headerBuffer.range(of: Data("%PDF-".utf8)) != nil else {
                throw ReaderError.message("无法读取 PDF，请先确认文件完整且已解锁。")
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
