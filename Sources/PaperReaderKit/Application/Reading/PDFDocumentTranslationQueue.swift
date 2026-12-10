import Foundation
import PDFKit

public struct PDFDocumentTranslationProgress: Equatable, Sendable {
    public let pageCount: Int
    public fileprivate(set) var processedPages = 0
    public fileprivate(set) var skippedPages = 0
    public fileprivate(set) var partialPages = 0
    public fileprivate(set) var activePageIndex: Int?

    public init(pageCount: Int) {
        self.pageCount = max(0, pageCount)
    }
}

/// Translates one original PDF a page at a time. Only the sentence store survives a new reading session.
public actor PDFDocumentTranslationQueue {
    private let url: URL
    private let documentHash: String
    private let store: PDFSentenceTranslationStore
    private let settings: ModelSettings
    private let client: ModelClient
    private let key: @Sendable () async throws -> String
    private var remaining: IndexSet
    private var partial: IndexSet = []
    private var priorityPage: Int?
    private var progress: PDFDocumentTranslationProgress
    private var isRunning = false

    public init(
        url: URL, documentHash: String, pageCount: Int, store: PDFSentenceTranslationStore,
        settings: ModelSettings, client: ModelClient, key: @escaping @Sendable () async throws -> String
    ) {
        self.url = url
        self.documentHash = documentHash
        self.store = store
        self.settings = settings
        self.client = client
        self.key = key
        progress = PDFDocumentTranslationProgress(pageCount: pageCount)
        remaining = IndexSet(integersIn: 0..<progress.pageCount)
    }

    /// Apply navigation at the next page boundary. Never interrupt an in-flight model request to reorder pages.
    public func prioritize(_ pageIndex: Int) {
        priorityPage = remaining.contains(pageIndex) ? pageIndex : nil
    }

    public func run(
        prioritizing pageIndex: Int,
        onProgress: @Sendable (PDFDocumentTranslationProgress) async -> Void,
        onUpdate: @Sendable (Int, [String: String]) async -> Void
    ) async throws {
        guard !isRunning else { throw ReaderError.message("全文翻译正在进行中。") }
        isRunning = true
        defer {
            isRunning = false
            progress.activePageIndex = nil
        }
        // Starting again after a full pass is an explicit retry of only unverified pages.
        if remaining.isEmpty, !partial.isEmpty {
            remaining = partial
            progress.processedPages -= partial.count
            partial.removeAll()
            progress.partialPages = 0
        }
        prioritize(pageIndex)
        var cachedDocument: PDFDocument?
        while let index = priorityPage ?? remaining.first {
            try Task.checkCancellation()
            priorityPage = nil
            if let saved = try await store.completedPage(
                documentHash: documentHash, pageIndex: index, settings: settings)
            {
                if saved.isEmpty { progress.skippedPages += 1 }
                remaining.remove(index)
                if priorityPage == index { priorityPage = nil }
                progress.processedPages += 1
                await onUpdate(index, saved)
                continue
            }
            progress.activePageIndex = index
            await onProgress(progress)
            try Task.checkCancellation()
            // Reuse a single `PDFDocument` across pages to avoid re-parsing the cross-reference
            // table on every page, while still releasing per-page rendered crops in `autoreleasepool`.
            let document: PDFDocument
            if let opened = cachedDocument {
                document = opened
            } else {
                guard let opened = PDFDocument(url: url) else {
                    throw ReaderError.message("无法读取原始 PDF 的这一页。")
                }
                cachedDocument = opened
                document = opened
            }
            let sentences = try autoreleasepool {
                try PDFSentenceExtractor.extractPage(
                    document: document, pageIndex: index, illustrations: .translation, allowOCR: true
                )
                .paragraphSentences
            }
            do {
                try await store.translate(
                    documentHash: documentHash, pageIndex: index, entirePage: true, sentences: sentences,
                    settings: settings, client: client, key: key, onUpdate: { values in await onUpdate(index, values) })
                if sentences.isEmpty { progress.skippedPages += 1 }
            } catch ReaderError.pdfTranslationIncomplete {
                partial.insert(index)
                progress.partialPages = partial.count
            }
            remaining.remove(index)
            if priorityPage == index { priorityPage = nil }
            progress.processedPages += 1
        }
        progress.activePageIndex = nil
        await onProgress(progress)
    }
}
