import CSQLite
import Foundation
import PaperReaderKit
import Testing

@testable import PaperReaderUI

@Test @MainActor func pagingFavoriteAndNoteEditingWriteOnlyTheirChangedRecords() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let seed = try LibraryStore(directory: root)
    let text = String(repeating: "fixture ", count: 16_384)
    var state = LibraryState()
    state.papers = (0..<12).map {
        Paper(
            title: "Fixture \($0)", digest: "digest-\($0)", originalPath: "unused.pdf", pageCount: 3,
            blocks: [TextBlock(sourcePage: 0, text: text)], warnings: [], canReflow: false)
    }
    let paper = state.papers[0]
    var note = ReadingNote(
        paperID: paper.id, contentVersion: paper.digest + ":original-0", anchors: [], markdown: "Initial")
    note.placement = .documentEnd
    state.readingNotes = [note]
    try await seed.save(state)
    let reader = try ReaderModel(root: root)
    await reader.load()
    reader.select(paper.id)
    await reader.workspaceSaveTask?.value

    var handle: OpaquePointer?
    #expect(sqlite3_open(root.appendingPathComponent("library.sqlite").path, &handle) == SQLITE_OK)
    let db = try #require(handle)
    defer { sqlite3_close(db) }
    let audit = """
        CREATE TABLE audit(kind TEXT,n INTEGER);
        CREATE TRIGGER records_changed AFTER INSERT ON library_records BEGIN
            INSERT INTO audit VALUES(NEW.kind,length(NEW.payload));
        END;
        CREATE TRIGGER catalog_changed AFTER INSERT ON library BEGIN
            INSERT INTO audit VALUES('catalog',length(NEW.payload));
        END;
        """
    try #require(sqlite3_exec(db, audit, nil, nil, nil) == SQLITE_OK)
    reader.recordVisiblePage(1)
    await reader.workspaceSaveTask?.value
    reader.toggleFavorite(paper.id)
    await reader.workspaceSaveTask?.value
    reader.openReadingNote(note)
    #expect(reader.updateDocumentSummary(id: note.id, markdown: "Edited at the source"))
    await reader.flushReadingNotes()
    #expect(reader.savedNoteRevision == reader.noteRevision)

    let persisted = try await LibraryStore(directory: root).load()
    #expect(persisted.workspace[paper.id.uuidString]?.position?.pageIndex == 1)
    #expect(persisted.workspace[paper.id.uuidString]?.isFavorite == true)
    #expect(persisted.readingNotes.first?.markdown == "Edited at the source")
    var statement: OpaquePointer?
    try #require(sqlite3_prepare_v2(db, "SELECT kind,n FROM audit ORDER BY rowid", -1, &statement, nil) == SQLITE_OK)
    defer { sqlite3_finalize(statement) }
    var kinds = [String]()
    var bytes: Int64 = 0
    while sqlite3_step(statement) == SQLITE_ROW {
        kinds.append(String(cString: sqlite3_column_text(statement, 0)))
        bytes += sqlite3_column_int64(statement, 1)
    }
    #expect(kinds == ["workspace", "workspace", "notes"])
    #expect(bytes < 2048)
    print(
        "Persistence fixture: snapshot \(try JSONEncoder().encode(state).count) bytes; three record writes \(bytes) bytes."
    )
}

@Test @MainActor func readerModelSaveCoalescesStateRevisionAndAvoidsRedundantRefreshes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let seed = try LibraryStore(directory: root)
    var state = LibraryState()
    let paper = Paper(
        title: "Revision Test", digest: "rev-digest", originalPath: "unused.pdf", pageCount: 5,
        blocks: [TextBlock(sourcePage: 0, text: "Hello")], warnings: [], canReflow: false)
    state.papers = [paper]
    try await seed.save(state)

    let reader = try ReaderModel(root: root)
    await reader.load()

    // 1. Plain save() with no mutations should trigger 0 stateRevision increments.
    let revisionBeforeNoOp = reader.stateRevision
    #expect(await reader.save())
    #expect(reader.stateRevision == revisionBeforeNoOp)

    // 2. High-frequency workspace saves (50x) should not trigger extra save()-side stateRevision storms.
    let clock = ContinuousClock()
    let elapsed = await clock.measure {
        for page in 0..<50 {
            reader.pendingWorkspaceUpdates[paper.id.uuidString] = PaperWorkspace(
                isFavorite: false, status: .reading, lastOpenedAt: Date(),
                position: ReaderPosition(mode: "original", pageKey: "original-\(page)", pageIndex: page))
            let before = reader.stateRevision
            #expect(await reader.save())
            // flushPendingWorkspaceUpdates updates state once; save() commit phase adds 0 extra revisions.
            #expect(reader.stateRevision == before + 1)
        }
    }

    // 3. A catalog-mutating save (shelf create + sort change) should coalesce into a single stateRevision increment.
    let revisionBeforeShelf = reader.stateRevision
    #expect(await reader.save(shelfChange: .create(try Shelf(name: "Systems"))))
    #expect(reader.stateRevision == revisionBeforeShelf + 1)

    let revisionBeforeSort = reader.stateRevision
    #expect(await reader.save(orderChange: .select(.title)))
    #expect(reader.stateRevision == revisionBeforeSort + 1)

    let persisted = try await LibraryStore(directory: root).load()
    #expect(persisted.shelves.map(\.name) == ["Systems"])
    #expect(persisted.preferredSort == .title)
    #expect(persisted.workspace[paper.id.uuidString]?.position?.pageIndex == 49)
    print("ReaderModel 50x workspace save benchmark: \(elapsed)")
}
