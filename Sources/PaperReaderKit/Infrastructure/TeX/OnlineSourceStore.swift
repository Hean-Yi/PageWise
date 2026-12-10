import CryptoKit
import Foundation

public actor OnlineSourceStore {
    public init() {}

    /// Called inside the import's staging lifetime. The caller owns rollback until the database commits.
    public func attach(_ download: DownloadedPublication, to paper: Paper, root: URL) throws -> Paper {
        guard let candidate = download.candidate.verified, candidate.canDownload else {
            throw ReaderError.message("论文没有可验证的全文下载来源。")
        }
        var paper = paper
        var source = OnlinePaperSource(candidateID: candidate.id, notice: download.sourceNotice)
        source.abstractText = candidate.abstractText
        if candidate.source != .arxiv {
            source.originalPDFOnly = true
            source.notice = (download.sourceNotice ?? "已取得原版 PDF。") + "未取得同版本的重排源码。"
        }
        if let archive = download.texArchive {
            guard candidate.source == .arxiv, ArxivClient.versionedIdentifier(candidate.id) != nil,
                archive.count <= 50_000_000, TeXArchive.looksLikeSource(archive)
            else { throw ReaderError.message("源码包版本或格式无效。") }
            let digest = TeXPaperParser.digest(archive)
            let relative = "Papers/\(paper.id.uuidString)/source-\(digest).archive"
            let target = root.appendingPathComponent(relative)
            try Task.checkCancellation()
            if FileManager.default.fileExists(atPath: target.path) {
                guard try Self.streamSHA256Hex(at: target) == digest else {
                    throw TeXArchive.failure("已有源码文件未通过校验")
                }
            } else {
                let staging = target.deletingLastPathComponent().appendingPathComponent(".source-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: staging) }
                try archive.write(to: staging, options: .withoutOverwriting)
                try Task.checkCancellation()
                try FileManager.default.moveItem(at: staging, to: target)
            }
            source.archivePath = relative
            source.archiveDigest = digest
        }
        if paper.onlineSource?.originalPDFOnly == true, let oldNotice = paper.onlineSource?.notice {
            paper.warnings.removeAll { $0 == oldNotice }
        }
        paper.onlineSource = source
        paper.canReflow = source.originalPDFOnly != true || !paper.readingPages.isEmpty
        if let notice = source.notice, !paper.warnings.contains(notice) { paper.warnings.append(notice) }
        return paper
    }

    public func prepare(paper: Paper, root: URL, discovery: any PaperDiscovery = ArxivClient()) async throws
        -> OnlineReflowEvidence
    {
        guard let source = paper.onlineSource ?? paper.sourceURL.map({ OnlinePaperSource(candidateID: $0) }),
            let identifier = ArxivClient.versionedIdentifier(source.candidateID)
        else { throw ReaderError.message("此论文没有可用的线上源码，请阅读原版 PDF。") }
        let originalURL = root.appendingPathComponent(paper.originalPath)
        guard try Self.streamSHA256Hex(at: originalURL) == paper.digest else {
            throw ReaderError.message("原始 PDF 内容已变化，未发布新版本。")
        }
        var warnings: [String] = []
        if let path = source.archivePath {
            do {
                guard let digest = source.archiveDigest,
                    path == "Papers/\(paper.id.uuidString)/source-\(digest).archive",
                    digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
                else {
                    throw TeXArchive.failure("保存路径无效")
                }
                let data = try Data(contentsOf: root.appendingPathComponent(path))
                guard TeXPaperParser.digest(data) == source.archiveDigest else {
                    throw TeXArchive.failure("已保存源码内容发生变化")
                }
                let blocks = try await TeXPaperParser().parse(data)
                return OnlineReflowEvidence(blocks: blocks, route: "tex", warnings: [])
            } catch is CancellationError { throw CancellationError() } catch {
                try Task.checkCancellation()
                warnings.append("TeX 解析未完整通过，改用同版本其他来源。" + error.localizedDescription)
            }
        }
        let candidate = PaperCandidate(
            id: source.candidateID, title: paper.title, authors: "", year: "",
            pdfURL: URL(string: "https://arxiv.org/pdf/" + identifier)!)
        do {
            if let blocks = try await discovery.structuredContent(candidate), !blocks.isEmpty,
                !blocks.contains(where: { $0.hasImageFailure == true })
            {
                warnings.append(OnlinePaperSource.sameVersionHTMLNotice)
                return OnlineReflowEvidence(blocks: blocks, route: "html", warnings: warnings)
            }
        } catch is CancellationError { throw CancellationError() } catch {
            try Task.checkCancellation()
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
        }
        throw ReaderError.message((warnings + ["未能取得完整的 TeX 或同版本 HTML，请阅读原版 PDF。"]).joined(separator: "\n"))
    }

    /// Streams files in 256 KiB chunks to compute SHA-256 without loading large PDFs into memory.
    private static func streamSHA256Hex(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 256 * 1024
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().hexString
    }
}

public struct OnlineReflowEvidence: Sendable {
    public var blocks: [TextBlock]
    public var route: String
    public var warnings: [String]
}
