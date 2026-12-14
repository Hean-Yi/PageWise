import Foundation
import PaperReaderKit

indirect enum BibliographyMutation: Sendable {
    case updatePaper(paperID: UUID, title: String?, metadata: BibliographicMetadata)
    case setTags(paperID: UUID, tags: [String])
    case addTags(paperIDs: [UUID], tags: [String])
    case removeTags(paperIDs: [UUID], tags: [String])
    case linkEditions(Set<UUID>, UUID)
    case detachEdition(UUID, UUID)
    case batch([BibliographyMutation])

    @discardableResult
    func apply(to state: inout LibraryState) -> Bool {
        switch self {
        case .updatePaper(let paperID, let title, let metadata):
            guard let index = state.papers.firstIndex(where: { $0.id == paperID }) else { return false }
            if let title {
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    state.papers[index].title = trimmed
                }
            }
            state.papers[index].bibliographic = metadata.isEmpty ? nil : metadata
            return true
        case .setTags(let paperID, let tags):
            guard state.papers.contains(where: { $0.id == paperID }) else { return false }
            state.setTags(tags, for: paperID)
            return true
        case .addTags(let paperIDs, let tags):
            var changed = false
            for paperID in paperIDs where state.papers.contains(where: { $0.id == paperID }) {
                state.addTags(tags, to: paperID)
                changed = true
            }
            return changed
        case .removeTags(let paperIDs, let tags):
            var changed = false
            for paperID in paperIDs where state.papers.contains(where: { $0.id == paperID }) {
                state.removeTags(tags, from: paperID)
                changed = true
            }
            return changed
        case .linkEditions(let ids, let group):
            return state.linkEditions(ids, group: group)
        case .detachEdition(let id, let group):
            guard let index = state.papers.firstIndex(where: { $0.id == id && $0.editionGroupID == group }) else {
                return false
            }
            state.detachEdition(at: index)
            return true
        case .batch(let mutations):
            var changed = false
            for mutation in mutations {
                if mutation.apply(to: &state) {
                    changed = true
                }
            }
            return changed
        }
    }
}

public struct BibTeXImportSummary: Sendable, Equatable {
    public let totalRecords: Int
    public let importedPDFs: Int
    public let enrichedExisting: Int
    public let taggedPapers: Int
}

extension ReaderModel {
    @discardableResult
    func linkEditions(_ ids: Set<UUID>) async -> Bool {
        let groups = Set(state.papers.filter { ids.contains($0.id) }.compactMap(\.editionGroupID))
        guard groups.count <= 1 else {
            message = "所选论文已属于不同版本组，请先解除原有关联。"
            return false
        }
        let saved = await save(bibliographyMutation: .linkEditions(ids, groups.first ?? UUID()))
        if saved { status = "已关联为同一论文的不同版本，各版本批注独立保留。" } else { message = "无法关联版本，请重新选择两份不同的原始 PDF。" }
        return saved
    }

    func detachEdition(_ paper: Paper) async {
        guard let group = paper.editionGroupID else { return }
        if await save(bibliographyMutation: .detachEdition(paper.id, group)) { status = "已解除版本关联，原件和批注均保留。" }
    }

    @discardableResult
    public func updateBibliographicMetadata(
        for paperID: UUID, title: String? = nil, metadata: BibliographicMetadata
    ) async -> Bool {
        let saved = await save(bibliographyMutation: .updatePaper(paperID: paperID, title: title, metadata: metadata))
        if saved { status = "已保存书目信息" }
        return saved
    }

    @discardableResult
    public func setTags(_ tags: [String], for paperID: UUID) async -> Bool {
        let saved = await save(bibliographyMutation: .setTags(paperID: paperID, tags: tags))
        if saved { status = "已更新标签" }
        return saved
    }

    @discardableResult
    public func addTags(_ tags: [String], to paperIDs: [UUID]) async -> Bool {
        guard !paperIDs.isEmpty, !tags.isEmpty else { return false }
        let saved = await save(bibliographyMutation: .addTags(paperIDs: paperIDs, tags: tags))
        if saved { status = "已为 \(paperIDs.count) 篇论文添加标签" }
        return saved
    }

    @discardableResult
    public func removeTags(_ tags: [String], from paperIDs: [UUID]) async -> Bool {
        guard !paperIDs.isEmpty, !tags.isEmpty else { return false }
        let saved = await save(bibliographyMutation: .removeTags(paperIDs: paperIDs, tags: tags))
        if saved { status = "已更新标签" }
        return saved
    }

    /// Queries scholarly indexes (DOI > arXiv ID > title) to fill both the canonical title and bibliographic metadata.
    /// Never modifies the original PDF file or any published reading pages.
    @discardableResult
    public func enrichBibliographicMetadata(
        for paperID: UUID, discovery: any PaperDiscovery = FederatedPaperDiscovery.shared
    ) async -> Bool {
        guard let paper = state.papers.first(where: { $0.id == paperID }) else { return false }
        let query = BibliographicMetadata.lookupQuery(for: paper)
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        status = "正在自动补全书目信息…"
        do {
            let result = try await discovery.discover(query, scope: .all, limit: 5) { _ in }
            guard let candidate = result.candidates.compactMap(\.verified).first else {
                status = "未在学术索引中找到匹配书目"
                return false
            }
            var enriched = BibliographicMetadata.from(candidate: candidate)
            if let existing = paper.bibliographic {
                if enriched.citeKey == nil { enriched.citeKey = existing.citeKey }
                if enriched.venue == nil { enriched.venue = existing.venue }
                if enriched.doi == nil { enriched.doi = existing.doi }
                if enriched.arxivID == nil { enriched.arxivID = existing.arxivID }
                if enriched.abstractText == nil { enriched.abstractText = existing.abstractText }
            }
            let canonicalTitle = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let saved = await save(
                bibliographyMutation: .updatePaper(
                    paperID: paperID,
                    title: canonicalTitle.isEmpty ? nil : canonicalTitle,
                    metadata: enriched
                ))
            if saved { status = "已自动补全标题与书目信息" }
            return saved
        } catch is CancellationError {
            return false
        } catch {
            status = "书目补全失败：\(error.localizedDescription)"
            return false
        }
    }

    public func enrichBibliographicMetadata(
        for paperIDs: [UUID], discovery: any PaperDiscovery = FederatedPaperDiscovery.shared
    ) async -> Int {
        var succeeded = 0
        for id in paperIDs {
            if await enrichBibliographicMetadata(for: id, discovery: discovery) {
                succeeded += 1
            }
        }
        status = succeeded > 0 ? "已补全 \(succeeded)/\(paperIDs.count) 篇论文书目" : "未找到可补全的书目信息"
        return succeeded
    }

    public func copyBibTeX(for papers: [Paper]) {
        copyCitations(for: papers, style: .bibTeX)
    }

    public func exportBibTeX(papers: [Paper]) -> String {
        BibTeXFormatter.entries(for: papers, tagsByPaper: state.paperTags)
    }

    public func exportCSLJSON(papers: [Paper]) throws -> Data {
        try BibliographyCodec.encodeCSLJSON(papers: papers, tagsByPaper: state.paperTags)
    }

    /// Imports a Zotero / Better BibTeX `.bib` file: enriches & tags matching papers and imports accessible local PDFs.
    @discardableResult
    public func importBibTeXFile(at url: URL, shelfID: UUID? = nil) async -> BibTeXImportSummary {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
            message = "无法读取 BibTeX 文件。"
            return BibTeXImportSummary(totalRecords: 0, importedPDFs: 0, enrichedExisting: 0, taggedPapers: 0)
        }
        let records = BibliographyCodec.parseBibTeX(raw)
        guard !records.isEmpty else {
            message = "BibTeX 文件中未识别到有效文献条目。"
            return BibTeXImportSummary(totalRecords: 0, importedPDFs: 0, enrichedExisting: 0, taggedPapers: 0)
        }
        let baseDir = url.deletingLastPathComponent()
        var importedPDFs = 0
        var pendingEnrichedExisting = 0
        var pendingTaggedPapers = 0
        var batchMutations: [BibliographyMutation] = []

        for record in records {
            if let existing = matchPaper(for: record) {
                var merged = record.metadata
                if merged.citeKey == nil { merged.citeKey = existing.bibliographic?.citeKey }
                if merged.abstractText == nil { merged.abstractText = existing.bibliographic?.abstractText }
                batchMutations.append(.updatePaper(paperID: existing.id, title: record.title, metadata: merged))
                pendingEnrichedExisting += 1
                if !record.tags.isEmpty {
                    batchMutations.append(.addTags(paperIDs: [existing.id], tags: record.tags))
                    pendingTaggedPapers += 1
                }
                continue
            }
            if let pdfURL = resolveLocalPDF(for: record, relativeTo: baseDir) {
                let ids = await importURLs([pdfURL], selectAfterImport: false, shelfID: shelfID)
                if let newID = ids.first {
                    importedPDFs += 1
                    batchMutations.append(
                        .updatePaper(paperID: newID, title: record.title, metadata: record.metadata))
                    if !record.tags.isEmpty {
                        batchMutations.append(.addTags(paperIDs: [newID], tags: record.tags))
                        pendingTaggedPapers += 1
                    }
                }
            }
        }
        var enrichedExisting = 0
        var taggedPapers = 0
        if !batchMutations.isEmpty, await save(bibliographyMutation: .batch(batchMutations)) {
            enrichedExisting = pendingEnrichedExisting
            taggedPapers = pendingTaggedPapers
        }
        let summary = BibTeXImportSummary(
            totalRecords: records.count,
            importedPDFs: importedPDFs,
            enrichedExisting: enrichedExisting,
            taggedPapers: taggedPapers
        )
        status = "BibTeX 处理完成：导入 \(importedPDFs) 篇 PDF，补全 \(enrichedExisting) 篇，标注 \(taggedPapers) 篇"
        return summary
    }

    private func matchPaper(for record: ImportedBibTeXRecord) -> Paper? {
        if let doi = record.metadata.doi?.lowercased() {
            if let match = state.papers.first(where: {
                ($0.bibliographic?.doi ?? BibTeXFormatter.extractDOI(from: $0.sourceURL))?.lowercased() == doi
            }) {
                return match
            }
        }
        if let arxiv = record.metadata.arxivID?.lowercased() {
            if let match = state.papers.first(where: {
                ($0.bibliographic?.arxivID
                    ?? BibTeXFormatter.extractArxivID(from: $0.onlineSource?.candidateID)
                    ?? BibTeXFormatter.extractArxivID(from: $0.sourceURL))?.lowercased() == arxiv
            }) {
                return match
            }
        }
        return LibraryQuery.paper(named: record.title, in: state)
    }

    private func resolveLocalPDF(for record: ImportedBibTeXRecord, relativeTo baseDir: URL) -> URL? {
        let fm = FileManager.default
        for rawPath in record.localPDFPaths {
            let expanded = (rawPath as NSString).expandingTildeInPath
            let direct = URL(fileURLWithPath: expanded)
            if fm.fileExists(atPath: direct.path) { return direct }
            let relative = baseDir.appendingPathComponent(rawPath)
            if fm.fileExists(atPath: relative.path) { return relative }
        }
        return nil
    }
}
