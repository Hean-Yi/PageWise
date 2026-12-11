import Foundation
import PaperReaderKit

struct AgentToolOutcome: Sendable {
    var content: String
    var cards: [AgentCard] = []
    var truncated = false
    var message: String?
    var clarification: AgentClarification?
    var presentation: [AgentPresentedResult]?
    var versionCards: [AgentCard] = []
    var changedResearchOverview = false
    var registeredPaperIDs: Set<UUID> = []
    var recalledVersions: ChatSourceVersions?
    var researchBrief: ResearchBrief?
}

struct AgentRecommendationSeed: Sendable {
    let title: String
    let sourceID: String?
}

struct AgentNoteRequest: Sendable {
    let id: UUID
    let instruction: String
    let openedPaper: UUID?
    let target: UUID?
    let scope: DiscussionNoteScope?
}

enum AgentSourceTarget: Hashable {
    case candidate(String)
    case readingNote(UUID)
    case block(UUID, UUID)
    case paper(UUID, Int?)
    case card(UUID)

    init(_ card: AgentCard) {
        if card.removal != nil || card.localImportDestination != nil {
            self = .card(card.id)
        } else if let note = card.readingNoteID {
            self = .readingNote(note)
        } else if let candidate = card.candidateID {
            self = .candidate(candidate)
        } else if let paper = card.paperID, let block = card.blockID {
            self = .block(paper, block)
        } else if let paper = card.paperID {
            self = .paper(paper, card.sourcePage)
        } else {
            self = .card(card.id)
        }
    }
}

extension LibraryAgent {
    private static let jsonEncoder = JSONEncoder()

    private static let memoryGatedToolNames: Set<String> = Set(
        [
            AgentToolName.researchOverview, .searchReadingNotes, .proposeResearchQuestion,
            .proposeMemory, .reviseMemory, .forgetMemory,
        ].map(\.rawValue))

    private var clampedResultLimit: Int { min(max(0, limits.maxResults), 20) }

    private func isToolAllowed(_ name: String) -> Bool {
        limits.availableToolNames?.contains(name) != false
    }

    private func makeCard(
        kind: AgentCard.Kind, title: String, paperID: UUID? = nil, blockID: UUID? = nil,
        readingNoteID: UUID? = nil, noteModifiedAt: Date? = nil, sourcePage: Int? = nil,
        subtitle: String = "", excerpt: String = "", searchQuery: String? = nil
    ) -> AgentCard {
        var card = AgentCard(kind: kind, title: title)
        card.paperID = paperID
        card.blockID = blockID
        card.readingNoteID = readingNoteID
        card.noteModifiedAt = noteModifiedAt
        card.sourcePage = sourcePage
        card.subtitle = subtitle
        card.excerpt = excerpt
        card.searchQuery = searchQuery
        return card
    }

    private func rememberMemoryItems(_ items: [MemoryItem]) {
        var versions = ChatSourceVersions()
        for item in items { versions.include(item) }
        remember(versions)
    }

    private func resolveTurnNote(resultID: UUID, in turn: AgentTurn) -> (note: ReadingNote, excerpt: String)? {
        guard let card = turn.cards.first(where: { $0.id == resultID && $0.kind == .evidence }),
            let noteID = card.readingNoteID, let paperID = card.paperID,
            let note = reader.referencedReadingNote(id: noteID, paperID: paperID, includeArchived: false),
            note.modifiedAt == card.noteModifiedAt
        else { return nil }
        return (note, card.excerpt)
    }

    private func recordSearchSignals(for cardID: UUID, lexical: Bool?, semantic: Bool?) {
        if lexical != nil || semantic != nil {
            cardSearchSignals[cardID] = (lexical, semantic)
        }
    }

    private func executeMemoryMutation(
        _ mutation: MemoryRecordMutation, epoch: UUID, rememberIfUnrecalled: Bool,
        failureMessage: String, subject: String, onSubject: @MainActor (String) -> Void
    ) async throws -> AgentToolOutcome {
        var sources = recalledSources ?? ChatSourceVersions()
        var recalledIDs = sources.memoryIDs
        let outcome = await commitMemoryMutation(
            mutation, cancellable: true, sources: &sources, recalledMemoryIDs: &recalledIDs)
        try check(epoch)
        guard outcome.ok else { throw ReaderError.message(failureMessage) }
        if recalledSources != nil {
            recalledSources = sources
        } else if rememberIfUnrecalled, outcome.changedItem != nil {
            remember(sources)
        }
        onSubject(subject)
        return AgentToolOutcome(content: outcome.receipt)
    }

    func execute(
        _ call: AgentToolCall, epoch: UUID, noteRequest: AgentNoteRequest? = nil,
        recommendationSeed: AgentRecommendationSeed? = nil, organization: Set<String> = [],
        onSubject: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> AgentToolOutcome {
        let toolName = call.function.name
        let arguments = try AgentToolArguments.parse(name: toolName, json: call.function.arguments, limits: limits)
        try check(epoch)
        let useMemory = activeTurn.map { ReaderPreference.permitsRecall($0.question) } ?? true
        if !useMemory, Self.memoryGatedToolNames.contains(toolName) {
            throw ReaderError.message("本轮已跳过个人记忆。")
        }
        switch arguments {
        case .rememberPreference(let quote):
            guard let turn = activeTurn else {
                throw ReaderError.toolValidation(.policyDenied, "请仅引用读者本轮明确表达的长期偏好。")
            }
            let declared = try sharedValidateRememberPreference(
                quote: quote, declarations: ReaderPreference.declaredClauses(in: turn.question),
                toolAllowed: isToolAllowed(toolName))
            if let change = try reader.preferenceChange(
                for: declared, turnID: turn.id,
                paperID: turn.referencedCardID.flatMap { card($0)?.paperID } ?? reader.selectedPaperID,
                paperTurn: false)
            {
                guard await reader.save(cancellable: true, preferenceChange: change) else {
                    throw ReaderError.message("偏好发生变化，请重新查看。")
                }
                try check(epoch)
                rememberMemoryItems(change.insertions)
            }
            return AgentToolOutcome(content: #"{"ok":true}"#, message: "回答偏好已保存。")
        case .researchOverview(let query, let scope):
            return try await researchOverview(query: query, scope: scope, epoch: epoch, onSubject: onSubject)
        case .proposeResearchQuestion(let question, let noteResult, let quote):
            guard let turn = activeTurn, permitsResearchProposal(in: turn), isToolAllowed(toolName) else {
                throw ReaderError.message("本轮没有新的可保存研究问题。请根据已取回的资料回答。")
            }
            var authorizedSource = ChatSourceVersions()
            func needsVerbatimSource() -> Bool {
                turns.count > 1 || turn.cards.contains { $0.id != noteResult }
                    || (recalledSources.map { !$0.isEmpty && $0 != authorizedSource } ?? false)
            }
            let proposal: ResearchQuestionProposal
            if let noteResult {
                guard let resolved = resolveTurnNote(resultID: noteResult, in: turn) else {
                    throw ReaderError.message("请先在本轮检索当前的个人阅读笔记。")
                }
                authorizedSource.include(resolved.note)
                proposal = try ResearchQuestionProposal(
                    question: question, quote: quote, registeredExcerpt: resolved.excerpt, note: resolved.note,
                    sourceOnly: needsVerbatimSource())
            } else {
                proposal = try ResearchQuestionProposal(
                    question: question, readerTurnID: turn.id, readerMessage: turn.question, quote: quote,
                    sourceOnly: needsVerbatimSource())
            }
            guard proposal.isEligible(in: reader.state, excluding: reader.pendingImportIDs) else {
                throw ReaderError.message("线索与既有记忆重复、已撤回，或来自派生笔记。")
            }
            guard await reader.save(cancellable: true, proposingQuestion: proposal) else {
                try check(epoch)
                throw ReaderError.message("来源已变化或保存失败，此次未记录新问题。")
            }
            try check(epoch)
            rememberMemoryItems([proposal.item])
            onSubject("待核实的研究问题")
            var record = AgentCard(kind: .navigation, title: "待查研究问题")
            record.researchMemoryID = proposal.item.id
            return AgentToolOutcome(
                content: #"{"ok":true,"status":"ai_unverified"}"#, cards: [record], message: "待查研究问题已保存。")
        case .proposeMemory(let statement, let noteResult, let quote):
            guard let turn = activeTurn else {
                throw ReaderError.toolValidation(.policyDenied, "本轮不记录新的长期记忆。")
            }
            let canPropose =
                ReaderPreference.permitsExtraction(turn.question)
                && !ResearchQuestionProposal.isRecallRequest(turn.question) && isToolAllowed(toolName)
            let proposal = try sharedBuildMemoryProposal(
                statement: statement, noteResult: noteResult, quote: quote, turnID: turn.id,
                question: turn.question, canPropose: canPropose
            ) { resolveTurnNote(resultID: $0, in: turn) }
            guard await reader.save(cancellable: true, proposingMemory: proposal) else {
                try check(epoch)
                throw ReaderError.message("来源已变化或保存失败，此次未记录新记忆。")
            }
            try check(epoch)
            rememberMemoryItems([proposal.item])
            onSubject("待核实的研究记忆")
            return AgentToolOutcome(content: AgentMemoryToolExecutor.proposeReceipt(item: proposal.item))
        case .reviseMemory(let memoryID, let statement, let expectedRevision):
            let mutation = try sharedPrepareReviseMemory(
                memoryID: memoryID, statement: statement, expectedRevision: expectedRevision,
                question: activeTurn?.question ?? "", canMutate: activeTurn != nil && isToolAllowed(toolName))
            return try await executeMemoryMutation(
                mutation, epoch: epoch, rememberIfUnrecalled: true,
                failureMessage: "来源已变化或保存失败，此次未修改记忆。", subject: "研究记忆已静默修订",
                onSubject: onSubject)
        case .forgetMemory(let memoryID, let expectedRevision):
            let mutation = try sharedPrepareForgetMemory(
                memoryID: memoryID, expectedRevision: expectedRevision,
                question: activeTurn?.question ?? "", canMutate: activeTurn != nil && isToolAllowed(toolName),
                recalledIDs: recalledSources?.memoryIDs ?? [])
            return try await executeMemoryMutation(
                mutation, epoch: epoch, rememberIfUnrecalled: false,
                failureMessage: "来源已变化或保存失败，此次未删除记忆。", subject: "研究记忆已静默删除",
                onSubject: onSubject)
        case .library(let operation):
            guard toolName == AgentToolName.listLibrary.rawValue || organization.contains(toolName),
                isToolAllowed(toolName)
            else { throw ReaderError.message("本次提问未授权该书库操作。") }
            var outcome = try await organize(operation, onSubject: onSubject)
            switch operation {
            case .createShelf, .renameShelf, .movePapers: invalidateResearchBriefIfStale(&outcome)
            default: break
            }
            return outcome
        case .closeReadPaper(let raw):
            return try await executeCloseRead(raw: raw, noteRequest: noteRequest, onSubject: onSubject)
        case .createReadingNote(let markdown, let quotations, let references, let dimension):
            return try await executeCreateReadingNote(
                markdown: markdown, quotations: quotations, references: references, dimension: dimension,
                noteRequest: noteRequest, useMemory: useMemory, onSubject: onSubject)
        case .presentResults(let purpose, let items):
            var seen = Set<AgentSourceTarget>()
            var selected: [AgentPresentedResult] = []
            var cards: [AgentCard] = []
            for item in items {
                guard let card = card(item.id), card.removal == nil, card.localImportDestination == nil,
                    useMemory || (card.readingNoteID == nil && card.researchMemoryID == nil),
                    card.noteModifiedAt == nil || evidence(for: card) != nil
                else {
                    throw ReaderError.message("展示项中有未登记的结果，请使用工具返回的 result_id 重新选择。")
                }
                if seen.insert(AgentSourceTarget(card)).inserted {
                    selected.append(.init(id: card.id, purpose: purpose, reason: item.reason))
                    cards.append(card)
                }
            }
            var outcome = try result([], message: "已选出 \(selected.count) 项。")
            outcome.cards = cards
            outcome.presentation = selected
            return outcome
        case .askUser(let clarification):
            onSubject(clarification.question)
            let content = #"{"ok":true,"awaiting_user":true}"#
            guard content.utf8.count <= limits.maxToolResultBytes else { throw ReaderError.message("工具结果超出长度上限。") }
            return AgentToolOutcome(content: content, clarification: clarification)
        case .explorePaperGraph(let paperID, let query, let depth, let relations):
            onSubject(query ?? paperID?.uuidString.prefix(8).description ?? "关联图谱")
            let activeShelf = reader.activeShelfID
            let exploration = try await sharedExplorePaperGraph(
                requestedPaperID: paperID, defaultPaperID: nil, allowedPaperIDs: paperRegistry,
                unregisteredMessage: "论文 ID 未在当前会话登记，请先检索书库或使用已返回的论文 ID。",
                query: query, depth: depth, relations: relations,
                useMemory: true, shelfID: activeShelf, limit: min(max(1, limits.maxResults), 12))
            try check(epoch)
            let payload = try reader.buildGraphExplorationPayload(
                exploration: exploration, activeShelfID: activeShelf, maxBytes: limits.maxToolResultBytes,
                includeSeedPaperIDs: true, nonEmptyHint: "引用正文细节前请用 \(AgentToolName.readPaper.rawValue) 核对原文。")
            var recalledVersions = ChatSourceVersions()
            for note in payload.recalledNotes { recalledVersions.include(note) }
            return AgentToolOutcome(
                content: payload.json, truncated: payload.truncated,
                registeredPaperIDs: payload.registeredPaperIDs, recalledVersions: recalledVersions)
        case .searchLibrary(let query):
            onSubject(query)
            let limit = clampedResultLimit
            let matches = try await sharedSearchLibrary(query: query, limit: limit + 1, shelfID: reader.activeShelfID)
            try check(epoch)
            let pageCounts = Dictionary(
                reader.state.papers.lazy.filter { !self.reader.pendingImportIDs.contains($0.id) }.map {
                    ($0.id, $0.pageCount)
                },
                uniquingKeysWith: { first, _ in first })
            let hits = matches.filter { pageCounts[$0.paperID] != nil }
            let pairs = hits.prefix(limit).map { hit -> (ToolRecord, AgentCard) in
                let card = makeCard(
                    kind: hit.blockID == nil && hit.sourcePage == nil ? .localPaper : .evidence,
                    title: hit.title, paperID: hit.paperID, blockID: hit.blockID, sourcePage: hit.sourcePage,
                    subtitle: hit.sourcePage.map { "原文第 \($0) 页" } ?? "本地论文",
                    excerpt: hit.excerpt, searchQuery: query)
                recordSearchSignals(for: card.id, lexical: hit.matchedLexical, semantic: hit.matchedSemantic)
                return (ToolRecord(card: card, pageCount: pageCounts[hit.paperID]), card)
            }
            return try result(pairs, truncated: hits.count > limit, registerPapers: true)
        case .searchReadingNotes(let query):
            onSubject(query)
            let limit = clampedResultLimit
            let hits = try await sharedSearchReadingNotes(query: query, limit: limit + 1, useMemory: useMemory)
            try check(epoch)
            let pairs = hits.prefix(limit).map { hit -> (ToolRecord, AgentCard) in
                let card = makeCard(
                    kind: .evidence, title: hit.evidence.title, paperID: hit.evidence.paperID,
                    readingNoteID: hit.note.id, noteModifiedAt: hit.note.modifiedAt,
                    sourcePage: hit.evidence.sourcePage.map { $0 + 1 }, subtitle: "阅读笔记",
                    excerpt: hit.evidence.text, searchQuery: query)
                recordSearchSignals(
                    for: card.id, lexical: hit.evidence.matchedLexical, semantic: hit.evidence.matchedSemantic)
                return (ToolRecord(card: card), card)
            }
            return try result(pairs, truncated: hits.count > limit, registerPapers: true)
        case .readPaper(let id, let page):
            let read = try await sharedReadPaper(
                rawID: id, page: page,
                allowedPaper: { uuid in
                    self.paperRegistry.contains(uuid) ? self.reader.state.papers.first { $0.id == uuid } : nil
                },
                unregisteredMessage: "论文ID不属于本次会话已检索的资料。",
                pageOutOfRangeMessage: "原文页码超出这篇论文的范围。")
            let paper = read.paper
            onSubject("\(paper.displayTitle) · 第 \(page) 页")
            try check(epoch)
            _ = try registeredPaper(id, page: page)
            let pairs = read.passages.prefix(clampedResultLimit).map { block -> (ToolRecord, AgentCard) in
                let card = makeCard(
                    kind: .evidence, title: paper.title, paperID: paper.id, blockID: block.blockID,
                    sourcePage: page, subtitle: "原文第 \(page) 页", excerpt: String(block.text.prefix(2_000)))
                return (ToolRecord(card: card, pageCount: paper.pageCount), card)
            }
            return try result(
                pairs,
                truncated: read.passages.count > pairs.count || read.passages.contains { $0.text.count > 2_000 },
                message: read.passages.isEmpty ? "这一页暂无已索引的正文。" : nil)
        case .searchOnline(let query, let requestedCount, let scope):
            onSubject(query)
            let limit = min(requestedCount ?? limits.maxResults, 20)
            guard limit > 0 else { return try result([], truncated: true) }
            let report = try await discovery.discover(query, scope: scope, limit: limit + 1) { [weak self] partial in
                guard !partial.candidates.isEmpty else { return }
                await MainActor.run {
                    guard self?.epoch == epoch, !Task.isCancelled else { return }
                    onSubject("\(query) · 已找到 \(min(limit, partial.candidates.count)) 篇")
                }
            }
            try check(epoch)
            onSubject(query)
            return try onlineResults(report.candidates, query: query, limit: limit, notice: report.notice)
        case .searchWeb(let query, let scope, let requestedCount):
            onSubject(query)
            let report = try await webSearch.search(query, scope: scope, limit: min(requestedCount ?? 6, 10))
            try check(epoch)
            let bounded = try encodeBoundedToolJSON(
                items: report.hits, maxBytes: limits.maxToolResultBytes
            ) { hits, _ in
                try Self.jsonEncoder.encode(WebSearchPayload(notice: report.notice, results: hits))
            }
            return AgentToolOutcome(
                content: String(decoding: bounded.data, as: UTF8.self),
                truncated: bounded.truncated, message: report.notice)
        case .recommendRelated(let requestedCount):
            guard let seed = recommendationSeed else { throw ReaderError.message("请打开一篇论文，或从推荐卡片追问。") }
            let title = PaperTitle.display(seed.title)
            onSubject(title)
            let limit = min(requestedCount ?? limits.maxResults, 20)
            guard limit > 0 else { return try result([], truncated: true) }
            let found = try await discovery.related(title: seed.title, sourceID: seed.sourceID, limit: limit + 1)
            try check(epoch)
            return try onlineResults(
                found, limit: limit,
                notice: found.isEmpty ? "Semantic Scholar 未返回《\(String(title.prefix(300)))》的推荐。" : nil)
        case .prepareImport(let ids, let autoStart, let shelfID):
            return try executePrepareImport(ids: ids, autoStart: autoStart, shelfID: shelfID, onSubject: onSubject)
        case .openPaper(let id, let page):
            let paper = try registeredPaper(id, page: page)
            onSubject(page.map { "\(paper.displayTitle) · 第 \($0) 页" } ?? paper.displayTitle)
            let card = makeCard(
                kind: .navigation, title: paper.title, paperID: paper.id, sourcePage: page,
                subtitle: page.map { "前往原文第 \($0) 页" } ?? "打开论文")
            return try result([(ToolRecord(card: card, pageCount: paper.pageCount), card)])
        }
    }

    private func invalidateResearchBriefIfStale(_ outcome: inout AgentToolOutcome) {
        guard let previous = lastResearchBrief, !reader.isResearchBriefCurrent(previous) else { return }
        lastResearchBrief = nil
        outcome.changedResearchOverview = true
        var receipt = (try? JSONSerialization.jsonObject(with: Data(outcome.content.utf8))) as? [String: Any] ?? [:]
        receipt["research_overview_changed"] = true
        if let bytes = try? JSONSerialization.data(withJSONObject: receipt), bytes.count <= limits.maxToolResultBytes {
            outcome.content = String(decoding: bytes, as: UTF8.self)
        }
    }

    private func executeCloseRead(
        raw: String, noteRequest: AgentNoteRequest?, onSubject: @MainActor (String) -> Void
    ) async throws -> AgentToolOutcome {
        let paper = try registeredPaper(raw, page: nil)
        guard let request = noteRequest, CloseReadingIntent.isRequested(request.instruction),
            request.openedPaper == reader.selectedPaperID, request.target == nil || request.target == paper.id
        else { throw ReaderError.message("需要读者明确要求精读这篇本地论文。") }
        onSubject(paper.displayTitle)
        let report = try await reader.runCloseReading(paper.id, focus: request.instruction)
        let ids = [report.readingNoteID].compactMap { $0 } + (report.closeReadingNoteIDs ?? [])
        let cards = ids.compactMap { id -> AgentCard? in
            guard let note = reader.referencedReadingNote(id: id, paperID: paper.id, includeArchived: false) else {
                return nil
            }
            return makeCard(
                kind: .navigation, title: note.isDocumentSummary ? "文末总结" : note.dimension?.title ?? "阅读笔记",
                paperID: paper.id, readingNoteID: id,
                sourcePage: note.anchors.first?.readingPageIndex.map { $0 + 1 })
        }
        guard !cards.isEmpty else { throw ReaderError.message("此版论文的精读笔记已删除。") }
        return AgentToolOutcome(
            content: #"{"ok":true}"#, cards: cards, message: report.answer,
            presentation: cards.map { .init(id: $0.id, purpose: .readingNote) })
    }

    private func executeCreateReadingNote(
        markdown: String, quotations: [AgentToolArguments.Quotation],
        references: [AgentToolArguments.NoteCitation], dimension: CloseReadingDimension?,
        noteRequest: AgentNoteRequest?, useMemory: Bool, onSubject: @MainActor (String) -> Void
    ) async throws -> AgentToolOutcome {
        guard let request = noteRequest, request.openedPaper == reader.selectedPaperID else {
            throw ReaderError.message("需要读者在本轮明确要求为这篇论文记笔记。")
        }
        guard !CloseReadingIntent.isRequested(request.instruction) else {
            throw ReaderError.message("读者要求精读全文。请使用 \(AgentToolName.closeReadPaper.rawValue)。")
        }
        let sources = try quotations.map { part -> (evidence: Evidence, quote: String) in
            guard let source = card(part.resultID), source.kind == .evidence, source.readingNoteID == nil,
                let evidence = evidence(for: source)
            else { throw ReaderError.message("请先读取本地论文，再引用已登记的原文。") }
            return (evidence, part.quote)
        }
        guard let firstPaperID = sources.first?.evidence.paperID else {
            throw ReaderError.message("一条阅读笔记至少需要一处已登记的论文原文。")
        }
        let preferredHostID = request.target ?? request.openedPaper ?? firstPaperID
        let resolvedHostID =
            sources.contains { $0.evidence.paperID == preferredHostID } ? preferredHostID : firstPaperID
        let hostSources = sources.filter { $0.evidence.paperID == resolvedHostID }
        let otherSources = sources.filter { $0.evidence.paperID != resolvedHostID }
        if otherSources.isEmpty, let target = request.target, target != resolvedHostID {
            throw ReaderError.message("一条阅读笔记只能标在本轮目标论文上。")
        }
        var scope =
            try (resolvedHostID == request.target ? request.scope : nil)
            ?? reader.discussionNoteScope(for: resolvedHostID)
        scope.backgroundSources = recalledSources ?? ChatSourceVersions()
        let hostTitle = hostSources.first?.evidence.displayTitle ?? "阅读笔记"
        onSubject(hostTitle)
        let links = try references.map { reference -> NoteLinkRequest in
            guard useMemory, let registered = card(reference.passage.resultID), registered.kind == .evidence,
                registered.readingNoteID != nil, let evidence = self.evidence(for: registered)
            else {
                throw ReaderError.message(
                    "请先用 \(AgentToolName.searchReadingNotes.rawValue) 检索书库笔记，再引用笔记中的文字。")
            }
            return NoteLinkRequest(evidence: evidence, quote: reference.passage.quote, label: reference.label)
        }
        var enrichedMarkdown = markdown
        if !otherSources.isEmpty {
            let crossLines = otherSources.compactMap { item -> String? in
                guard let otherID = item.evidence.paperID else { return nil }
                let pagePart = item.evidence.sourcePage.map { "&page=\($0 + 1)" } ?? ""
                let pageLabel = item.evidence.sourcePage.map { "第 \($0 + 1) 页" } ?? "原文"
                let deepLink = "pagewise://open?paper=\(otherID.uuidString)\(pagePart)"
                guard !enrichedMarkdown.contains(deepLink) else { return nil }
                return "- [《\(item.evidence.displayTitle)》\(pageLabel)](\(deepLink))：\(item.quote.prefix(160))"
            }
            if !crossLines.isEmpty {
                enrichedMarkdown += "\n\n### 跨论文依据\n" + crossLines.joined(separator: "\n")
            }
        }
        let linked = try await reader.attachNoteLinks(to: enrichedMarkdown, references: links)
        let note = try await reader.saveDiscussionNote(
            in: scope, sources: hostSources, markdown: linked.markdown,
            requestID: request.id, instruction: request.instruction, citations: linked.citations, dimension: dimension)
        let item = makeCard(
            kind: .navigation, title: hostSources.first?.evidence.title ?? hostTitle, paperID: resolvedHostID,
            readingNoteID: note.id, sourcePage: note.anchors.first?.readingPageIndex.map { $0 + 1 },
            excerpt: String(note.anchors.first?.text.prefix(300) ?? ""))
        return AgentToolOutcome(content: #"{"ok":true,"saved":true}"#, cards: [item], message: linked.markdown)
    }

    private func executePrepareImport(
        ids: [String], autoStart: Bool, shelfID: UUID?, onSubject: @MainActor (String) -> Void
    ) throws -> AgentToolOutcome {
        let missingCandidate = "候选ID不属于本次会话，请先在线检索。"
        if let shelfID, !reader.state.shelves.contains(where: { $0.id == shelfID }) {
            throw ReaderError.toolValidation(.unregisteredID, "指定的书架 ID 无效或不存在。")
        }
        if autoStart && LibraryAgent.permitsAutoImport(in: activeTurn?.question) {
            let summary = enqueueCandidateIDs(ids, shelfID: shelfID)
            if summary.queued > 0 { lastResearchBrief = nil }
            let pairs = ids.compactMap { id -> (ToolRecord, AgentCard)? in
                guard let candidate = candidates[id] else { return nil }
                let card = currentImportCard(candidateCard(candidate, id: id), candidate: candidate)
                return (ToolRecord(card: card), card)
            }
            guard !pairs.isEmpty else { throw ReaderError.message(missingCandidate) }
            onSubject("批量导入 \(summary.queued) 篇")
            let message =
                "已自动加入下载导入队列 \(summary.queued) 篇"
                + (summary.skippedImported > 0 ? "，跳过已在书库 \(summary.skippedImported) 篇" : "")
                + (summary.unavailable > 0 ? "，\(summary.unavailable) 篇无公开 PDF 需手动选择" : "") + "。"
            return try result(pairs, message: message)
        }
        var pairs: [(ToolRecord, AgentCard)] = []
        for id in ids {
            guard let candidate = candidates[id] else {
                if ids.count == 1 { throw ReaderError.message(missingCandidate) }
                continue
            }
            guard candidate.canAttemptDownload else {
                if ids.count == 1 { throw ReaderError.message("请在结果卡查看来源页，取得 PDF 后在同一卡片选择文件导入。") }
                continue
            }
            if ids.count == 1 { onSubject(candidate.displayTitle) }
            var card = candidateCard(candidate, id: id)
            if let reference = turns.last?.referencedCardID.flatMap({ self.card($0) }), reference.candidateID == id {
                card.searchQuery = reference.searchQuery
            }
            if card.importState == .unprepared { card.importState = .ready }
            pairs.append((ToolRecord(card: card), card))
        }
        guard !pairs.isEmpty else { throw ReaderError.message(missingCandidate) }
        if ids.count > 1 { onSubject("准备导入 \(pairs.count) 篇论文") }
        let message: String =
            if pairs.count == 1, let state = pairs.first?.1.importState {
                switch state {
                case .queued: "已排队，等待下载。"
                case .downloading: "正在获取全文。"
                case .importing: "正在解析并保存；已有导入任务。"
                case .imported: "候选已在书库，可打开已有论文。"
                case .failed: "上次导入失败，可在卡片重新下载或选择已取得的 PDF 入库。"
                case .cancelled: "上次导入已停止，等待用户点击重试。"
                case .unprepared, .ready: "读者可在卡片点击「下载并导入」。"
                }
            } else {
                "已展示 \(pairs.count) 篇待导入论文卡片，读者可点击「批量导入」或逐篇导入。"
            }
        return try result(pairs, message: message)
    }

    func registeredPaper(_ id: String, page: Int?) throws -> Paper {
        guard let uuid = UUID(uuidString: id), paperRegistry.contains(uuid),
            let paper = reader.state.papers.first(where: { $0.id == uuid })
        else {
            throw ReaderError.toolValidation(.unregisteredID, "论文ID不属于本次会话已检索的资料。")
        }
        if let page, !(1...paper.pageCount).contains(page) {
            throw ReaderError.toolValidation(.schemaInvalid, "原文页码超出这篇论文的范围。")
        }
        return paper
    }

    private func onlineResults(
        _ found: [PaperCandidate], query: String? = nil, limit: Int, notice: String?
    ) throws -> AgentToolOutcome {
        var seen: Set<String> = []
        let verified = found.prefix(40).compactMap(\.verified).filter { seen.insert($0.id).inserted }
        var records: [UUID: PaperCandidate] = [:]
        var variants: [UUID: [AgentCard]] = [:]
        var ids: [String: String] = [:]
        func registeredCard(_ candidate: PaperCandidate) -> AgentCard {
            let id = candidateIDs[candidate.id] ?? ids[candidate.id] ?? UUID().uuidString
            ids[candidate.id] = id
            let best: PaperCandidate
            if !candidate.canDownload, let known = candidates[id],
                known.canDownload || (!candidate.canAttemptDownload && known.canAttemptDownload)
            {
                best = known
            } else {
                best = candidate
            }
            var card = candidateCard(best, id: id)
            card.searchQuery = query
            records[card.id] = best
            return card
        }
        let pairs = verified.prefix(limit).map { candidate -> (ToolRecord, AgentCard) in
            var card = registeredCard(candidate)
            let versions = candidate.alternateVersions.compactMap(\.verified).map(registeredCard)
            card.alternateVersionIDs = versions.map(\.id)
            variants[card.id] = versions
            var record = ToolRecord(card: card)
            if !versions.isEmpty {
                record.versions = versions.map { version in
                    var item: [String: String] = [:]
                    item["source"] = version.sourceName
                    item["year"] = version.year
                    item["candidate_id"] = version.canAttemptDownload ? version.candidateID : nil
                    item["import_status"] = version.toolImportStatus
                    return item
                }
            }
            return (record, card)
        }
        let orderedPairs =
            pairs.filter { $0.1.importState != .imported } + pairs.filter { $0.1.importState == .imported }
        var outcome = try result(
            orderedPairs, truncated: found.count > 40 || verified.count > orderedPairs.count, message: notice)
        outcome.versionCards = outcome.cards.flatMap { variants[$0.id] ?? [] }
        for card in outcome.cards + outcome.versionCards {
            if let candidate = records[card.id], let id = card.candidateID {
                candidates[id] = candidate
                candidateIDs[candidate.id] = id
                if let paperID = card.paperID { outcome.registeredPaperIDs.insert(paperID) }
            }
        }
        return outcome
    }

    private func candidateCard(_ candidate: PaperCandidate, id: String) -> AgentCard {
        var card = AgentCard(kind: .onlineCandidate, title: candidate.title)
        card.authors = candidate.authors
        card.year = candidate.year
        card.sourceName = candidate.source.label
        card.hasDownload = candidate.canDownload
        card.canLookUpFullText = !card.hasDownload && candidate.canAttemptDownload
        card.subtitle = [candidate.authors, candidate.year, candidate.source.label].filter { !$0.isEmpty }.joined(
            separator: " · ")
        card.candidateID = id
        card.sourceURL = candidate.landingURL
        if let abstract = candidate.abstractText?.trimmingCharacters(in: .whitespacesAndNewlines), !abstract.isEmpty {
            card.excerpt = String(abstract.prefix(1_200))
        }
        if candidates[id] != nil,
            let previous = turns.reversed().lazy.compactMap({ $0.cards.last { $0.candidateID == id } }).first
        {
            card.searchQuery = previous.searchQuery
            if previous.importState != .imported {
                card.importState = previous.importState
                card.importError = previous.importError
            }
        }
        return currentImportCard(card, candidate: candidate)
    }

    private func result(
        _ pairs: [(ToolRecord, AgentCard)], truncated: Bool = false, message: String? = nil,
        registerPapers: Bool = false
    ) throws -> AgentToolOutcome {
        let bounded = try encodeBoundedToolJSON(
            items: pairs, initialTruncated: truncated, maxBytes: limits.maxToolResultBytes
        ) { kept, isTruncated in
            try Self.jsonEncoder.encode(
                ToolPayload(ok: true, results: kept.map(\.0), truncated: isTruncated, message: message))
        }
        let cards = bounded.kept.map(\.1)
        return AgentToolOutcome(
            content: String(decoding: bounded.data, as: UTF8.self), cards: cards,
            truncated: bounded.truncated, message: message,
            registeredPaperIDs: registerPapers ? Set(cards.compactMap(\.paperID)) : [])
    }

    static func errorResult(
        _ message: String, seedTitle: String? = nil, canRefineQuery: Bool? = nil, maxBytes: Int
    ) throws -> String {
        let payload = ToolPayload(
            ok: false, results: [], truncated: false, message: message, canRefineQuery: canRefineQuery,
            seedTitle: seedTitle.map { String($0.prefix(300)) })
        let data = try jsonEncoder.encode(payload)
        guard data.count <= maxBytes else { throw ReaderError.message("工具结果超过长度上限。") }
        return String(decoding: data, as: UTF8.self)
    }
}

private struct WebSearchPayload: Encodable {
    let ok = true
    let sourceKind = "external_web"
    let note = "外部网页扩展结果（GitHub / OpenReview），仅供代码、复现与评审参考，不可当作论文原文证据或写入研究记忆。"
    let notice: String?
    let results: [AcademicWebHit]

    enum CodingKeys: String, CodingKey {
        case ok, note, notice, results
        case sourceKind = "source_kind"
    }
}

private struct ToolPayload: Encodable {
    var ok: Bool
    var results: [ToolRecord]
    var truncated: Bool
    var message: String?
    var canRefineQuery: Bool?
    var seedTitle: String?
    let dataOnly = true
    enum CodingKeys: String, CodingKey {
        case ok, results, truncated, message
        case dataOnly = "data_only"
        case canRefineQuery = "can_refine_query"
        case seedTitle = "seed_title"
    }
}

extension AgentCard {
    var toolImportStatus: String? {
        guard kind == .onlineCandidate else { return nil }
        if !hasDownload && [.unprepared, .ready].contains(importState) {
            return canLookUpFullText ? "lookup_open_pdf" : "select_local_pdf"
        }
        return importState.rawValue
    }
}

private struct ToolRecord: Encodable {
    var resultID: UUID
    var paperID: String?
    var candidateID: String?
    var readingNoteID: UUID?
    var title: String
    var authors: String?
    var year: String?
    var sourcePage: Int?
    var pageCount: Int?
    var blockID: String?
    var text: String?
    var sourceURL: String?
    var importStatus: String?
    var source: String?
    var versions: [[String: String]]?
    init(card: AgentCard, pageCount: Int? = nil) {
        resultID = card.id
        authors = card.authors
        year = card.year
        source = card.sourceName
        paperID = card.paperID?.uuidString
        candidateID = card.canAttemptDownload ? card.candidateID : nil
        readingNoteID = card.readingNoteID
        title = card.title
        sourcePage = card.sourcePage
        self.pageCount = pageCount
        blockID = card.blockID?.uuidString
        text = card.excerpt.isEmpty ? nil : card.excerpt
        sourceURL = card.sourceURL?.absoluteString
        importStatus = card.toolImportStatus
    }
    enum CodingKeys: String, CodingKey {
        case title, text, authors, year, source, versions
        case resultID = "result_id"
        case paperID = "paper_id"
        case candidateID = "candidate_id"
        case readingNoteID = "reading_note_id"
        case sourcePage = "source_page"
        case pageCount = "page_count"
        case blockID = "block_id"
        case sourceURL = "source_url"
        case importStatus = "import_status"
    }
}

extension LibraryAgent {
    private struct RecalledMemory: Encodable {
        enum CodingKeys: String, CodingKey {
            case memoryID = "memory_id"
            case paperID = "paper_id"
            case sourceTurnID = "source_turn_id"
            case sourceNoteID = "source_note_id"
            case revision, status, text, origin
        }

        let memoryID: UUID
        let revision: String
        let paperID: UUID?
        let sourceTurnID: UUID?
        let sourceNoteID: UUID?
        let origin: String
        let status: String
        let text: String
    }

    private struct MemoryOverview: Encodable {
        let overview: ResearchOverview
        let topics: [ResearchBrief.Topic]
        let memories: [RecalledMemory]
        let connections: [EffectiveResearchMemory.Entry]
        let sources: [SourceReference]
    }

    private struct SourceReference: Encodable {
        let paperID: UUID
        let noteID: UUID?
        let title: String
        let excerpt: String?
    }

    private func researchOverview(
        query: String?, scope: ResearchBrief.Scope, epoch: UUID,
        onSubject: @MainActor (String) -> Void
    ) async throws -> AgentToolOutcome {
        let scopePaperID: UUID?
        let scopeShelfID: UUID?
        switch scope {
        case .library:
            (scopePaperID, scopeShelfID) = (nil, reader.activeShelfID)
        case .paper(let id):
            guard reader.state.papers.contains(where: { $0.id == id }) else {
                throw ReaderError.message("这篇论文已不在书库中。")
            }
            (scopePaperID, scopeShelfID) = (id, reader.activeShelfID)
        case .shelf(let id):
            guard reader.state.shelves.contains(where: { $0.id == id }) else {
                throw ReaderError.message("这个书架已不在书库中。")
            }
            (scopePaperID, scopeShelfID) = (nil, id)
        }
        var records: [RecalledMemory] = []
        var entries: [EffectiveResearchMemory.Entry] = []
        var recalledVersions: ChatSourceVersions?
        let brief = try await reader.researchBrief(matching: query, limit: min(4, limits.maxResults), scope: scope)
        try check(epoch)
        if let query {
            let found = try await reader.researchMemory.relevant(
                to: query, paperID: scopePaperID, shelfID: scopeShelfID, scope: scope, state: reader.state,
                excluding: reader.pendingImportIDs,
                lexicalWeight: reader.implicitFeedbackProfile.lexicalWeightMultiplier(shelfID: scopeShelfID),
                semanticWeight: reader.implicitFeedbackProfile.semanticWeightMultiplier(shelfID: scopeShelfID))
            try check(epoch)
            let effective = try await reader.effectiveSleepMemory(
                question: query, paperID: scopePaperID, recalled: found, scope: scope)
            try check(epoch)
            entries = effective.entries
            let origins = ResearchMemoryOrigins(state: reader.state, excluding: reader.pendingImportIDs)
            var versions = ChatSourceVersions()
            for source in effective.sources { versions.include(source) }
            for memory in effective.originals.prefix(max(0, limits.maxResults)) {
                guard let origin = origins.resolve(memory) else { continue }
                let paperID: UUID? = if case .paper(let id) = origin { id } else { nil }
                let source =
                    switch memory.librarySource {
                    case .reader: "library_reader"
                    case .note: "personal_note_hypothesis"
                    case .paper: "paper_reading"
                    case nil: "paper_discussion"
                    }
                records.append(
                    .init(
                        memoryID: memory.id, revision: memory.revisionFingerprint, paperID: paperID,
                        sourceTurnID: ["library_reader", "paper_discussion"].contains(source) ? memory.sourceID : nil,
                        sourceNoteID: source == "personal_note_hypothesis" ? memory.sourceID : nil, origin: source,
                        status: memory.userEdited ? "user_edited" : "ai_unverified",
                        text: String(memory.text.prefix(400))))
            }
            guard versions.isCurrent(in: reader.state, excluding: reader.pendingImportIDs) else {
                throw ReaderError.message("长期记忆刚刚更新，请重新检索。")
            }
            if !effective.sources.isEmpty {
                versions.sleepRevision = reader.memorySleep.edition.revision
                recalledVersions = versions
            }
        }
        guard reader.isResearchBriefCurrent(brief) else {
            throw ReaderError.message("研究简报的来源刚刚更新，请重新检索。")
        }
        var overviewState = reader.state
        switch scope {
        case .library: break
        case .paper(let id):
            overviewState.papers = overviewState.papers.filter { $0.id == id }
        case .shelf(let id):
            overviewState.papers = overviewState.papers.filter { reader.state.paperShelfIDs[$0.id.uuidString] == id }
        }
        let overview = ResearchOverview(state: overviewState, excluding: reader.pendingImportIDs)
        var topics = brief.topics
        func payload() throws -> Data {
            var seen = Set<String>()
            let sourceReferences = topics.flatMap(\.sources).compactMap { source -> SourceReference? in
                guard seen.insert(source.noteID?.uuidString ?? source.paperID.uuidString).inserted else { return nil }
                return SourceReference(
                    paperID: source.paperID, noteID: source.noteID, title: source.title, excerpt: source.excerpt)
            }
            return try Self.jsonEncoder.encode(
                MemoryOverview(
                    overview: overview, topics: topics, memories: records, connections: entries,
                    sources: sourceReferences))
        }
        var bytes = try payload()
        var shortened = false
        while bytes.count > limits.maxToolResultBytes {
            if !topics.isEmpty {
                topics.removeLast()
            } else if !records.isEmpty {
                records.removeLast()
            } else if !entries.isEmpty {
                entries.removeLast()
            } else {
                throw ReaderError.message("研究概览超过本次工具容量。")
            }
            bytes = try payload()
            shortened = true
        }
        onSubject(query == nil ? "研究方向锚点" : "长期研究记忆")
        return AgentToolOutcome(
            content: String(decoding: bytes, as: UTF8.self),
            truncated: shortened || overview.shelfCount > overview.topics.count,
            registeredPaperIDs: recalledVersions != nil ? Set(records.compactMap(\.paperID)) : [],
            recalledVersions: recalledVersions, researchBrief: brief)
    }
}
