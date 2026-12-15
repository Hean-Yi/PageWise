import Foundation
import PaperReaderTestSupport
import Testing

@testable import PaperReaderKit
@testable import PaperReaderUI

@MainActor @Test(arguments: [false, true])
func paperSearchPrewarmsCommittedPDFPagesAcrossRestartAndForgetsDeletedPapers(downloaded: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = try ReaderModel(root: root)
    await reader.load()
    let file = root.appendingPathComponent("fixture.pdf")
    try AttentionFixture.write(to: file)
    let candidate = PaperCandidate(
        id: "https://doi.org/10.18653/v1/2025.acl-long.12", title: "Search fixture", authors: "", year: "2025",
        source: .crossref)
    let ids = await reader.importURLs([file], selectAfterImport: false, metadata: downloaded ? candidate : nil)
    let id = try #require(ids.first)
    await reader.paperSearchWarmup.worker?.value
    #expect(await reader.paperSearchIndex.indexedPaperIDs == [id])
    let paper = try #require(reader.state.papers.first)
    #expect(paper.blocks.isEmpty)
    let cache = root.appendingPathComponent(paper.originalPath).deletingLastPathComponent()
        .appendingPathComponent("search-passages-v1.json")
    let modified = try cache.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    let reopened = try ReaderModel(root: root)
    await reopened.load()
    await reopened.startupWarmup?.value
    await reopened.paperSearchWarmup.worker?.value
    #expect(await reopened.paperSearchIndex.indexedPaperIDs == [id])
    let hit = try #require(
        try await reopened.paperSearchIndex.search("interpreted", papers: reopened.state.papers).first)
    #expect(hit.sourcePage == 1 && hit.blockID == nil && hit.excerpt.localizedStandardContains("interpreted"))
    #expect(try cache.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == modified)
    #expect(await reopened.deletePaper(id))
    #expect(await reopened.paperSearchIndex.indexedPaperIDs.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: cache.path))
}

@Test func libraryKeyboardMovesAcrossTitlesNotesAndPassages() {
    typealias Target = LibrarySearchTarget
    let options: [Target] = [.title(UUID()), .evidence("note"), .evidence("passage")]
    #expect(Target.move(nil, delta: 0, in: []) == nil)
    #expect(Target.move(nil, delta: 0, in: options) == options[0])
    #expect(Target.move(options[0], delta: 1, in: options) == options[1])
    #expect(Target.move(options[1], delta: 1, in: options) == options[2])
    #expect(Target.move(options[2], delta: 1, in: options) == options[2])
    #expect(Target.move(options[2], delta: -1, in: options) == options[1])
    #expect(Target.move(.evidence("old"), delta: 0, in: Array(options.dropFirst())) == options[1])
}

@Test @MainActor func librarySearchRanksOriginalBeforeSemanticNoteAndShowsMatchingContext() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = try ReaderModel(root: root)
    await reader.load()
    _ = await reader.openBundledSample()
    let papers = reader.searchablePapers
    let hits = try await reader.paperSearchIndex.search("denominator", papers: papers)
    let hit = try #require(hits.first)
    #expect(hit.sourcePage == 2)
    let passage = Evidence(id: "pdf", title: hit.title, text: hit.excerpt, paperID: hit.paperID, sourcePage: 1)
    let note = Evidence(id: "note", title: "", text: "分组复核", readingNoteID: UUID(), matchedSemantic: true)
    let rows = LibraryEvidenceRow.ranked([note, passage, passage], query: " DENOMINATOR ")
    #expect(rows.map(\.id) == ["pdf", "note"])
    #expect(rows.first?.evidence == passage)
    #expect(rows.first?.preview.contains("look for the denominator") == true)
    await reader.flushReadingPosition()
}

@Test @MainActor func librarySearchRanksExactNoteBeforeLimitAndFindsLateMultilineMatch() throws {
    let hits = (0..<7).map { Evidence(id: String($0), title: "", text: "semantic", matchedSemantic: true) }
    let note = Evidence(
        id: "exact", title: "", text: "# 摘要\n" + String(repeating: "背景", count: 400) + "关键实验\n结果在此",
        readingNoteID: UUID())
    let rows = LibraryEvidenceRow.ranked(hits + [note], query: "关键实验 结果")
    #expect(rows.map(\.id) == ["exact", "0", "1", "2", "3", "4"])
    #expect(rows.first?.preview.contains("关键实验 结果") == true)
}
