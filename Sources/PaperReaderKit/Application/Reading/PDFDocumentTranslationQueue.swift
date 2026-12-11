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

/// Translates one original PDF, prioritizing the visible page first and running background pages with bounded concurrency.
/// Only the sentence store survives a new reading session.
public actor PDFDocumentTranslationQueue {
    private struct PageOutcome: Sendable {
        let pageIndex: Int
        let skipped: Bool
        let partial: Bool
    }

    public static let defaultMaxConcurrentPages = 3

    private let url: URL
    private let documentHash: String
    private let store: PDFSentenceTranslationStore
    private let settings: ModelSettings
    private let client: ModelClient
    private let key: @Sendable () async throws -> String
    private let maxConcurrentPages: Int
    private var remaining: IndexSet
    private var inFlight: IndexSet = []
    private var partial: IndexSet = []
    private var priorityPage: Int?
    private var progress: PDFDocumentTranslationProgress
    private var isRunning = false

    public init(
        url: URL, documentHash: String, pageCount: Int, store: PDFSentenceTranslationStore,
        settings: ModelSettings, client: ModelClient, key: @escaping @Sendable () async throws -> String,
        maxConcurrentPages: Int = defaultMaxConcurrentPages
    ) {
        self.url = url
        self.documentHash = documentHash
        self.store = store
        self.settings = settings
        self.client = client
        self.key = key
        self.maxConcurrentPages = max(1, maxConcurrentPages)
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
        onUpdate: @escaping @Sendable (Int, [String: String]) async -> Void
    ) async throws {
        guard !isRunning else { throw ReaderError.message("全文翻译正在进行中。") }
        isRunning = true
        defer {
            isRunning = false
            inFlight.removeAll()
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

        // Prioritize the current visible page(s) exclusively before fanning out background pages.
        while let index = takePriorityPage() {
            try Task.checkCancellation()
            if try await reuseCompletedPageIfAvailable(index, onUpdate: onUpdate) { continue }
            progress.activePageIndex = index
            await onProgress(progress)
            try Task.checkCancellation()
            let sentences = try extractSentences(for: index, cachedDocument: &cachedDocument)
            let outcome = try await Self.translatePage(
                documentHash: documentHash, pageIndex: index, sentences: sentences, store: store,
                settings: settings, client: client, key: key, onUpdate: onUpdate)
            finishPage(outcome)
        }

        // Translate remaining background pages with bounded concurrency while keeping PDFDocument actor-isolated.
        if !remaining.isEmpty {
            let documentHash = self.documentHash
            let store = self.store
            let settings = self.settings
            let client = self.client
            let key = self.key
            let concurrency = self.maxConcurrentPages
            try await withThrowingTaskGroup(of: PageOutcome.self) { group in
                var activeCount = 0
                do {
                    while true {
                        while activeCount < concurrency, let index = nextSchedulablePage() {
                            try Task.checkCancellation()
                            if try await reuseCompletedPageIfAvailable(index, onUpdate: onUpdate) { continue }
                            progress.activePageIndex = index
                            await onProgress(progress)
                            try Task.checkCancellation()
                            let sentences = try extractSentences(for: index, cachedDocument: &cachedDocument)
                            inFlight.insert(index)
                            activeCount += 1
                            group.addTask {
                                try await Self.translatePage(
                                    documentHash: documentHash, pageIndex: index, sentences: sentences,
                                    store: store, settings: settings, client: client, key: key,
                                    onUpdate: onUpdate)
                            }
                        }
                        guard activeCount > 0, let outcome = try await group.next() else { break }
                        activeCount -= 1
                        inFlight.remove(outcome.pageIndex)
                        finishPage(outcome)
                    }
                } catch {
                    group.cancelAll()
                    throw error
                }
            }
        }
        progress.activePageIndex = nil
        await onProgress(progress)
    }

    private func takePriorityPage() -> Int? {
        guard let index = priorityPage, remaining.contains(index), !inFlight.contains(index) else { return nil }
        priorityPage = nil
        return index
    }

    private func nextSchedulablePage() -> Int? {
        if let preferred = takePriorityPage() { return preferred }
        return remaining.first { !inFlight.contains($0) }
    }

    private func reuseCompletedPageIfAvailable(
        _ index: Int, onUpdate: @Sendable (Int, [String: String]) async -> Void
    ) async throws -> Bool {
        guard
            let saved = try await store.completedPage(
                documentHash: documentHash, pageIndex: index, settings: settings)
        else { return false }
        if saved.isEmpty { progress.skippedPages += 1 }
        remaining.remove(index)
        if priorityPage == index { priorityPage = nil }
        progress.processedPages += 1
        await onUpdate(index, saved)
        return true
    }

    private func extractSentences(for index: Int, cachedDocument: inout PDFDocument?) throws -> [PDFSourceSentence] {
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
        return try autoreleasepool {
            try PDFSentenceExtractor.extractPage(
                document: document, pageIndex: index, illustrations: .translation, allowOCR: true
            )
            .paragraphSentences
        }
    }

    private func finishPage(_ outcome: PageOutcome) {
        if outcome.partial {
            partial.insert(outcome.pageIndex)
            progress.partialPages = partial.count
        } else if outcome.skipped {
            progress.skippedPages += 1
        }
        remaining.remove(outcome.pageIndex)
        if priorityPage == outcome.pageIndex { priorityPage = nil }
        progress.processedPages += 1
    }

    private static func translatePage(
        documentHash: String, pageIndex: Int, sentences: [PDFSourceSentence], store: PDFSentenceTranslationStore,
        settings: ModelSettings, client: ModelClient, key: @escaping @Sendable () async throws -> String,
        onUpdate: @escaping @Sendable (Int, [String: String]) async -> Void
    ) async throws -> PageOutcome {
        do {
            try await store.translate(
                documentHash: documentHash, pageIndex: pageIndex, entirePage: true, sentences: sentences,
                settings: settings, client: client, key: key,
                onUpdate: { values in await onUpdate(pageIndex, values) })
            return PageOutcome(pageIndex: pageIndex, skipped: sentences.isEmpty, partial: false)
        } catch ReaderError.pdfTranslationIncomplete {
            return PageOutcome(pageIndex: pageIndex, skipped: false, partial: true)
        }
    }
}
