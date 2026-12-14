import Foundation
import Testing

@testable import PaperReaderKit

@Test func librarySurvivesRestart() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try LibraryStore(directory: dir)
    var state = LibraryState()
    state.memories = [MemoryItem(text: "Research direction", sourceID: UUID())]
    try await store.save(state)
    let reopened = try LibraryStore(directory: dir)
    let loaded = try await reopened.load()
    #expect(loaded.memories.first?.text == "Research direction")
}

@Test func staleLibraryInstanceCannotOverwriteAnInterveningCommit() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try LibraryStore(directory: root)
    let second = try LibraryStore(directory: root)
    var a = try await first.load()
    var b = try await second.load()
    a.memories = [MemoryItem(text: "First window", sourceID: UUID())]
    b.memories = [MemoryItem(text: "Second window", sourceID: UUID())]
    try await first.save(a)
    await #expect(throws: (any Error).self) { try await second.save(b) }
    var current = try await second.load()
    #expect(current.memories == a.memories)
    current.memories += b.memories
    try await second.save(current)
    #expect(try await first.load().memories == a.memories + b.memories)
}

@Test func backupSnapshotProducesConsistentCopyAndMigrationCreatesPreMigrationBackup() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try LibraryStore(directory: dir)
    var state = LibraryState()
    state.memories = [MemoryItem(text: "Snapshot test memory", sourceID: UUID())]
    try await store.save(state)

    // 1. Explicit online backup snapshot
    let backupDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: backupDir) }
    try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
    let backupURL = backupDir.appendingPathComponent("library.sqlite")
    try await store.backupSnapshot(to: backupURL)
    let restored = try LibraryStore(directory: backupDir)
    let restoredState = try await restored.load()
    #expect(restoredState.memories.first?.text == "Snapshot test memory")

    // 2. Simulate a pre-migration database (user_version = 2) and verify pre-migration backup is created.
    let dbURL = dir.appendingPathComponent("library.sqlite")
    let rawHandle = SQLitePersistentHandle(url: dbURL) { _ in }
    try rawHandle.withDatabase { db in
        try SQLiteHelpers.execute(db, "PRAGMA user_version=2")
    }
    rawHandle.close()

    let migrating = try LibraryStore(directory: dir)
    let migratedState = try await migrating.load()
    #expect(migratedState.memories.first?.text == "Snapshot test memory")
    let preMigrationBackup = dir.appendingPathComponent("library.sqlite.pre-migration.bak")
    #expect(FileManager.default.fileExists(atPath: preMigrationBackup.path))
}

@Test func highFrequencyWorkspaceAndBookmarkSavesReuseStatementsAndStayFast() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try LibraryStore(directory: dir)
    let largeText = String(repeating: "benchmark ", count: 4_096)
    var state = LibraryState()
    state.papers = (0..<20).map { index in
        Paper(
            title: "Paper \(index)", digest: "digest-\(index)", originalPath: "unused.pdf", pageCount: 10,
            blocks: [TextBlock(sourcePage: 0, text: largeText)], warnings: [], canReflow: false)
    }
    let paper = state.papers[0]
    try await store.save(state)

    let clock = ContinuousClock()
    let workspaceElapsed = try await clock.measure {
        for page in 0..<50 {
            state.workspace[paper.id.uuidString] = PaperWorkspace(
                isFavorite: page.isMultiple(of: 2), status: .reading, lastOpenedAt: Date(),
                position: ReaderPosition(mode: "original", pageKey: "original-\(page)", pageIndex: page))
            try await store.save(state)
        }
    }
    let bookmarkElapsed = try await clock.measure {
        for page in 0..<50 {
            state.bookmarks.append(
                PageBookmark(paperID: paper.id, pageKey: "original-\(page)", pageIndex: page, mode: "original"))
            try await store.save(state)
        }
    }
    // Batch research event insertion reusing prepared statement
    let batchEventsElapsed = try await clock.measure {
        for index in 0..<25 {
            state.memories.append(MemoryItem(text: "Research insight \(index)", sourceID: paper.id))
        }
        try await store.save(state)
    }

    let reloaded = try await LibraryStore(directory: dir).load()
    #expect(reloaded.workspace[paper.id.uuidString]?.position?.pageIndex == 49)
    #expect(reloaded.bookmarks.count == 50)
    #expect(reloaded.memories.count == 25)
    #expect(try await store.researchEventCounts().total >= 25)
    print(
        "High-frequency save benchmark: 50x workspace=\(workspaceElapsed), 50x bookmark=\(bookmarkElapsed), 25-memory batch=\(batchEventsElapsed)"
    )
}

@Test func libraryArchiveRoundTripIncludesInkAndRejectsCorruptCopies() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("live")
    let store = try LibraryStore(directory: source)
    let id = UUID()
    let folder = "Papers/\(id.uuidString)"
    let pdf = folder + "/original.pdf"
    let ink = folder + "/Ink/1"
    try FileManager.default.createDirectory(
        at: source.appendingPathComponent(folder + "/Ink"), withIntermediateDirectories: true)
    let original = source.appendingPathComponent(pdf)
    try Data("%PDF-test".utf8).write(to: original)
    try Data([1, 2]).write(to: source.appendingPathComponent(ink))
    let paper = Paper(
        id: id, title: "Example", digest: try PDFImporter.streamPDFDigest(at: original), originalPath: pdf,
        pageCount: 1, blocks: [], warnings: [], canReflow: false)
    var state = LibraryState()
    state.papers = [paper]
    state.readingNotes = [ReadingNote(paperID: id, contentVersion: "v", anchors: [], markdown: "保留")]
    try await store.save(state)
    let copy = try await LibraryArchive.export(store: store, to: root)
    let restored = try await LibraryArchive.restore(from: copy, to: root)
    let reopened = try LibraryStore(directory: restored)
    let actual = try await reopened.load()
    #expect(actual.papers.first == paper)
    #expect(actual.readingNotes.first?.markdown == "保留")
    #expect(try Data(contentsOf: restored.appendingPathComponent(ink)) == Data([1, 2]))
    try Data().write(to: copy.appendingPathComponent(ink))
    await #expect(throws: (any Error).self) { try await LibraryArchive.restore(from: copy, to: root) }
    try FileManager.default.removeItem(at: copy.appendingPathComponent(ink))
    try FileManager.default.createSymbolicLink(at: copy.appendingPathComponent(ink), withDestinationURL: original)
    await #expect(throws: (any Error).self) { try await LibraryArchive.restore(from: copy, to: root) }
    #expect(try await LibraryArchive.problems(in: source, papers: [paper]).isEmpty)
    try Data().write(to: original)
    #expect(try await LibraryArchive.problems(in: source, papers: [paper]) == ["Example"])
    await #expect(throws: (any Error).self) { try await LibraryArchive.export(store: store, to: root) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 3)
}

@Test func libraryIndexSyntheticScale() async throws {
    for count in [1000, 5000, 10000] {
        let index = LibraryAgentSearchIndex()
        var papers = (0..<count).map { i in
            Paper(
                title: "Paper \(i)", digest: String(i), originalPath: "", pageCount: 1,
                blocks: [TextBlock(sourcePage: 0, text: i == 0 ? "quartz" : "abstract")], warnings: [], canReflow: true)
        }
        let cold = try await ContinuousClock().measure { try await index.refresh(papers) }
        let hot = try await ContinuousClock().measure {
            for _ in 0..<50 { try await index.refresh(papers) }
        }
        papers[0].blocks[0].text = "revised"
        let edit = try await ContinuousClock().measure { try await index.refresh(papers) }
        #expect(await index.indexedPaperIDs.count == count)
        let hits = try await index.search("revised", papers: papers)
        #expect(hits.first?.paperID == papers.first?.id)
        print("SCALE count=\(count) cold=\(cold) warm50=\(hot) oneEdit=\(edit)")
    }
}

@Test func legacyAgentHistoryIgnoresExtraFieldsAndMigratesOnce() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try LibraryStore(directory: root)
    _ = try await store.load()
    let file = root.appendingPathComponent("DerivedIndexes/agent_sessions.json")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let old = (0..<23).map { index in
        LibraryConversationTurn(
            turn: AgentTurn(question: String(index)), profile: "unknown",
            shelfID: nil, sources: ChatSourceVersions(), papers: [:])
    }
    try JSONCoding.encode(old).write(to: file)
    let result = try await store.loadConversation()
    #expect(result.count == 20)
    #expect(result.first?.question == "3")
    #expect(result.allSatisfy { $0.profile == nil && $0.papers == nil && $0.sources == nil })
    #expect(!FileManager.default.fileExists(atPath: file.path))
    let next = try LibraryStore(directory: root)
    _ = try await next.load()
    #expect(try await next.loadConversation().map(\.id) == result.map(\.id))
}

@Test func restoredAgentEvidenceRequiresExactPaperAndContextVersion() throws {
    let paper = Paper(
        title: "Example", digest: "digest", originalPath: "", pageCount: 1,
        blocks: [TextBlock(sourcePage: 0, text: "before")], warnings: [], canReflow: true)
    var state = LibraryState()
    state.papers = [paper]
    let shelf = UUID()
    let item = LibraryConversationTurn(
        turn: AgentTurn(question: "prior"), profile: "A",
        shelfID: shelf, sources: ChatSourceVersions(), papers: [paper.id: paper.searchRevision])
    #expect(item.canReplay(profile: "A", shelfID: shelf, state: state, pending: []))
    #expect(!item.canReplay(profile: "B", shelfID: shelf, state: state, pending: []))
    #expect(!item.canReplay(profile: "A", shelfID: nil, state: state, pending: []))
    #expect(!item.canReplay(profile: "A", shelfID: shelf, state: state, pending: [paper.id]))
    state.papers[0].blocks[0].text = "changed"
    #expect(!item.canReplay(profile: "A", shelfID: shelf, state: state, pending: []))
}
