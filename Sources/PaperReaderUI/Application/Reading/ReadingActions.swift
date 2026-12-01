import Foundation
import PaperReaderKit

extension ReaderModel {
    public func touch() {
        lastInteraction = Date()
        if memorySleep.running { memorySleep.interrupt() }
        if noteReview.running { noteReview.interrupt() }
        if readingStart == nil && isActive { beginReading() }
    }
    public func beginReading() {
        guard isActive, !showingReflowLoading, selectedSection == "library",
            let id = selectedPaperID, readingStart == nil
        else { return }
        readingPaper = id
        readingStart = Date()
        lastInteraction = Date()
        recordPaperEngagement(.opened)
    }

    /// Reading and translation are evidence that the reader engaged with a paper. Record a
    /// deduplicated observation and let idle maintenance decide whether it becomes memory.
    func recordPaperEngagement(_ engagement: ResearchEngagement) {
        guard let paperID = selectedPaperID else { return }
        Task { [weak self] in
            guard let self else { return }
            let inserted = (try? await store.recordPaperEngagement(engagement, paperID: paperID)) ?? false
            if engagement != .opened {
                await ensurePaperMemory(paperID: paperID)
            }
            if inserted {
                researchBriefMaintenance.sourcesChanged()
                memorySleep.sourcesChanged()
            }
        }
    }
    public func endReading() {
        if selectedPaperID != nil || !pendingWorkspaceUpdates.isEmpty {
            updateReadingPosition()
            flushPendingWorkspaceUpdates()
            scheduleWorkspaceSave(immediately: true)
        }
        guard let start = readingStart, let id = readingPaper else { return }
        let end = min(Date(), lastInteraction.addingTimeInterval(300))
        readingStart = nil
        readingPaper = nil
        if end > start {
            state.reading.append(ReadingEntry(paperID: id, start: start, end: end))
            Task { await save() }
        }
    }
    public func setActive(_ active: Bool, suspendTranslation: Bool = true) {
        isActive = active
        researchBriefMaintenance.setActive(active)
        #if os(iOS)
            if !active {
                memorySleep.interrupt()
                noteReview.interrupt()
            }
        #endif
        if active {
            pdfDocumentTranslation.activate(session: pdfBilingual)
            beginReading()
        } else {
            Task { await flushReadingNotes() }
            invalidateSearchNavigation()
            endReading()
            if suspendTranslation {
                pdfBilingual.pause()
                pdfDocumentTranslation.suspend()
            }
            if suspendTranslation, !translationTasks.isEmpty {
                translationPauseReason = "应用进入后台，翻译已暂停"
                for id in translationTasks.keys { pauseReflow(id) }
            }
        }
    }
    public func tick() {
        if isActive { researchBriefMaintenance.tick() }
        if memorySleep.enabled { memorySleep.run(reader: self, automatic: true, withModel: true) }
        if noteReview.enabled && !memorySleep.running {
            noteReview.run(reader: self, automatic: true, withModel: true)
        }
        if Date().timeIntervalSince(lastInteraction) > 300 {
            endReading()
        } else if readingStart != nil {
            // Persist at most one minute of unsaved reading time across an unexpected exit.
            let previousInteraction = lastInteraction
            endReading()
            beginReading()
            lastInteraction = previousInteraction
        }
    }

    /// Handles `pagewise://open?paper=<uuid>&page=<1-based>&note=<uuid>` and
    /// `pagewise://import?query=<arXiv/DOI/URL>` (also accepts `url`, `arxiv`, or `doi`).
    @discardableResult
    public func handleDeepLink(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "pagewise",
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return false }
        let items = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
                item.value.map { (item.name.lowercased(), $0) }
            })
        if url.host?.lowercased() == "import" {
            let rawQuery = items["query"] ?? items["url"] ?? items["arxiv"] ?? items["doi"] ?? ""
            let cleaned =
                BibTeXFormatter.extractOnlineQuery(from: rawQuery)
                ?? rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return false }
            select(nil)
            selectedSection = "library"
            Task { @MainActor [weak self] in
                await self?.importFromDeepLinkQuery(cleaned)
            }
            return true
        }
        guard let rawPaper = items["paper"], let paperID = UUID(uuidString: rawPaper),
            let paper = state.papers.first(where: { $0.id == paperID })
        else { return false }
        select(paperID)
        if let rawNote = items["note"], let noteID = UUID(uuidString: rawNote),
            let note = referencedReadingNote(id: noteID, paperID: paperID)
        {
            openReadingNote(note)
            return true
        }
        if let rawPage = items["page"], let oneBased = Int(rawPage), (1...max(1, paper.pageCount)).contains(oneBased) {
            navigateToPage(oneBased - 1)
        }
        return true
    }

    private func importFromDeepLinkQuery(
        _ query: String, discovery: any PaperDiscovery = FederatedPaperDiscovery.shared
    ) async {
        status = "正在从链接抓取论文：\(query)"
        do {
            let result = try await discovery.discover(query, scope: .all, limit: 3) { _ in }
            guard let candidate = result.candidates.compactMap(\.verified).first else {
                status = "未找到匹配论文：\(query)"
                return
            }
            let downloaded = try await discovery.download(candidate)
            defer { try? FileManager.default.removeItem(at: downloaded) }
            _ = await importURLs(
                [downloaded], selectAfterImport: true, metadata: candidate, shelfID: activeShelfID)
        } catch is CancellationError {
        } catch {
            status = "链接抓取失败：\(error.localizedDescription)"
        }
    }

    /// Manually edits a paper's display title and/or source URL (e.g. DOI / arXiv link).
    @discardableResult
    public func updatePaperMetadata(paperID: UUID, title: String, sourceURL: String?) async -> Bool {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, let index = state.papers.firstIndex(where: { $0.id == paperID }) else {
            return false
        }
        let trimmedSource = sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSource = trimmedSource?.isEmpty == true ? nil : trimmedSource
        let previous = state.papers[index]
        guard previous.title != trimmedTitle || previous.sourceURL != normalizedSource else { return true }
        state.papers[index].title = trimmedTitle
        state.papers[index].sourceURL = normalizedSource
        if await save() {
            paperSearchWarmup.enqueue([state.papers[index]])
            status = "已更新论文信息"
            return true
        }
        if let current = state.papers.firstIndex(where: { $0.id == paperID }) {
            state.papers[current] = previous
        }
        return false
    }
}
