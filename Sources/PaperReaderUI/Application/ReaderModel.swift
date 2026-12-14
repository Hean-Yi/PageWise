import Foundation
import Observation
import PaperReaderKit

enum ReaderOrigin: String {
    case library, calendar, notebooks

    var title: String {
        switch self {
        case .library: "书库"
        case .calendar: "阅读日历"
        case .notebooks: "阅读笔记"
        }
    }
}

public struct PaperAssistantFailure: Equatable, Sendable {
    public let paperID: UUID
    public let question: String
    public let message: String
}

@MainActor @Observable
public final class ReaderModel {
    public var state = LibraryState() { didSet { stateRevision &+= 1 } }
    private(set) var stateRevision: UInt64 = 0
    @ObservationIgnored var pendingWorkspaceUpdates: [String: PaperWorkspace] = [:]
    @ObservationIgnored private var paperIndexCache: (papers: [Paper], byID: [UUID: Paper])?
    @ObservationIgnored private var highlightsCache: (revision: UInt64, paperID: UUID?, items: [Highlight])?
    @ObservationIgnored private var chatsCache: (revision: UInt64, paperID: UUID?, resetAt: Date?, items: [ChatTurn])?
    @ObservationIgnored var bookmarksCache: (revision: UInt64, paperID: UUID?, items: [PageBookmark])?
    @ObservationIgnored private var derivedProfilePersistTask: Task<Void, Never>?
    @ObservationIgnored var knowledgeGraphFingerprintCache: (revision: UInt64, pending: Set<UUID>, fingerprint: String)?
    @ObservationIgnored var pendingPaperFeedback: [UUID: (turn: UUID, shelf: UUID?, lessons: [UUID])] = [:]
    @ObservationIgnored public internal(set) var lastPaperAssistantStreamUsage: StreamUsage?

    func paper(byID id: UUID) -> Paper? {
        if let cache = paperIndexCache, cache.papers == state.papers {
            return cache.byID[id]
        }
        let map = Dictionary(uniqueKeysWithValues: state.papers.map { ($0.id, $0) })
        paperIndexCache = (state.papers, map)
        return map[id]
    }

    /// Shared personal-context composer used by both Paper Assistant and Library Agent to avoid
    /// duplicating preference, research-memory ID, and procedural-hint assembly.
    func composePersonalContext(
        style: [MemoryItem], effective: EffectiveResearchMemory?, shelfID: UUID?, useMemory: Bool,
        memoryHeader: String
    ) -> String {
        var sections: [String] = []
        let stylePrompt = preferencePrompt(style)
        if !stylePrompt.isEmpty { sections.append(stylePrompt) }
        if let effective {
            if !effective.text.isEmpty {
                sections.append(memoryHeader + effective.text)
            }
            let memoryIDs = effective.sources.prefix(5).map {
                "\($0.id.uuidString) (revision=\($0.revisionFingerprint))"
            }
            if !memoryIDs.isEmpty {
                sections.append(
                    "可用研究记忆 ID（可直接用于 revise_memory/forget_memory，建议附带 expected_revision）：\n"
                        + memoryIDs.joined(separator: "\n"))
            }
        }
        if useMemory, let hint = proceduralProfile.runtimeHint(shelfID: shelfID) {
            sections.append(hint)
        }
        return sections.joined(separator: "\n")
    }
    public var selectedPaperID: UUID?
    public var selectedSection = "library"
    var activeShelfID: UUID?
    private(set) var readerOrigin = ReaderOrigin.library
    public var mode = "reflow"
    public var message: String?
    public var status = "仅保存在此设备"
    public var isImporting = false
    public var importProgress: String?
    public var selectionHTMLRange: [Int]?
    var notePassageSheet: NotePassageSheet?
    @ObservationIgnored var pdfInkEdit: Task<Void, Never>?
    @ObservationIgnored var pendingPDFNoteRequest: UUID?
    var pdfNoteEditor: PDFNoteEditorSession? {
        didSet { pendingPDFNoteRequest = nil }
    }
    var presentedSummaryID: UUID?
    public var requestedReadingNote: UUID?
    public var readingNoteNavigationToken = UUID()
    public var lastDeletedNoteID: UUID?
    public var noteRevision = 0
    public var savedNoteRevision = 0
    public var noteSaveFailed = false
    let paperSearchWarmup: PaperSearchWarmup
    var paperSearchIndex: LibraryAgentSearchIndex { paperSearchWarmup.index }
    let readingNoteIndex: ReadingNoteMemoryIndex
    let htmlNoteStore = HTMLReadingStore()
    @ObservationIgnored var noteSaveTask: Task<Void, Never>?
    public var htmlSelection: [HTMLTextSelection] = []
    public var usesHTMLReading: Bool { mode == "translated" && paper?.htmlReading != nil }
    public var translationDraft: TranslationDraft?
    public var translationPauseReason: String?
    public var retainedReadingID: UUID?
    public var reflowStages: [UUID: String] = [:]
    public var reflowBodyCount = 0
    @ObservationIgnored var reflowPresenting: Set<UUID> = []
    let researchMemory: ResearchMemory
    let paperEvidenceIndex: SemanticPassageIndex
    let memorySleep: MemorySleepSession
    let noteReview: NoteReviewSession
    let researchBriefMaintenance: ResearchBriefMaintenance
    let implicitFeedback: ImplicitFeedbackStore
    public private(set) var implicitFeedbackProfile = ImplicitFeedbackProfile()
    let proceduralMemory: AgentProceduralMemoryStore
    public private(set) var proceduralProfile = AgentProceduralProfile()
    public var assistantDraft: ChatTurn?
    public var assistantActivityStatus: String?
    public var lastAssistantFailure: PaperAssistantFailure?
    /// Optional per-paper cutoff timestamp so the reader can start a fresh paper discussion
    /// thread without deleting persisted close-reading reports or historical chat records.
    public var paperDiscussionResetAt: [UUID: Date] = [:]
    public var paperAssistantPinnedPaperIDs: [UUID] = []
    public var busyAI = false
    @ObservationIgnored var assistantTask: Task<Void, Never>?
    var closeReadingPaperID: UUID?
    var closeReadingProgress = ""
    @ObservationIgnored var closeReadingTask: Task<ChatTurn, Error>?
    public var translating: Set<UUID> = []
    var pausedReflows: Set<UUID> = []
    public private(set) var pendingArtifactIDs: Set<UUID> = []
    var searchablePapers: [Paper] {
        pendingImportIDs.isEmpty ? state.papers : state.papers.filter { !pendingImportIDs.contains($0.id) }
    }
    var pendingImportIDs: Set<UUID> = []
    @ObservationIgnored var lastPaperDeletion: [UUID: Date] = [:]
    @ObservationIgnored var deletedDigests: [String: Date] = [:]
    @ObservationIgnored var deletedPublications: [String: Date] = [:]
    public private(set) var modelSettings = ModelSettings()
    public internal(set) var hasConfiguredModelCredential = false
    public var selectionText = ""
    public var selectionRects: [[Double]] = []
    public var selectionPage = 0
    var pdfSelectionSpansPages = false
    var pdfSelectionRanges: [NSRange] = []
    let pdfBilingual = PDFBilingualSession()
    let pdfDocumentTranslation = PDFDocumentTranslationController()
    let pdfTranslations: PDFSentenceTranslationStore
    let previewReader = PaperPreviewReader()
    @ObservationIgnored var abstractBackfill: Task<Void, Never>?
    let translationValidation: PDFTranslationValidationConfiguration?
    public var visiblePage = 0 {
        didSet {
            if oldValue != visiblePage, mode == "original", let id = selectedPaperID {
                pdfDocumentTranslation.prioritize(id, page: visiblePage)
            }
        }
    }
    public var jumpPage: Int? {
        didSet {
            jumpOutlineItem = nil
            jumpPassageAnchors = []
        }
    }
    var jumpPassageAnchors: [NoteAnchor] = []
    var jumpOutlineItem: PaperNavigationItem?
    var outlineArrival: OutlineArrival?
    public var navigationItems: [PaperNavigationItem] = []
    var loadedNavigationDocumentID: String?
    public var navigationLoading = false
    public var vaultName = "未选择目录"
    var obsidianExportPaperID: UUID?
    var lastObsidianExport: (id: UUID, paper: UUID, date: Date)?
    public var loaded = false
    public var loadFailure: String?
    public let root: URL
    let store: LibraryStore
    let knowledgeGraph: KnowledgeGraphStore
    public var knowledgeGraphSnapshot = KnowledgeGraphSnapshot()
    let importer: PDFImporter
    let client: ModelClient
    let configurationStore: ModelConfigurationStore
    let vault: VaultService
    let outlineService = PDFOutlineService()
    let pageTextLocator: any FixedPageTextLocating
    @ObservationIgnored private var saveQueue: Task<Bool, Never>?
    @ObservationIgnored var highlightSaveTask: Task<Bool, Never>?
    @ObservationIgnored var workspaceSaveTask: Task<Void, Never>?
    @ObservationIgnored var workspaceRevision = 0
    @ObservationIgnored var savedWorkspaceRevision = 0
    @ObservationIgnored var navigationRequestID: UUID?
    @ObservationIgnored var searchNavigationRequestID: UUID?
    @ObservationIgnored var searchNavigationTask: Task<Void, Never>?
    @ObservationIgnored var translationTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var readingStart: Date?
    @ObservationIgnored var readingPaper: UUID?
    @ObservationIgnored var lastInteraction = Date()
    @ObservationIgnored var isActive = true

    public init(
        root: URL? = nil, client: ModelClient = ModelClient(),
        credentials: any ModelCredentialStore = DeviceModelCredentials(),
        pageTextLocator: any FixedPageTextLocating = PDFPageTextLocator(),
        translationValidation: PDFTranslationValidationConfiguration? = nil,
        useSemanticModel: Bool = false
    ) throws {
        self.client = client
        self.pageTextLocator = pageTextLocator
        let location =
            root
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PaperReader", isDirectory: true)
        self.root = location
        pdfTranslations = PDFSentenceTranslationStore(root: location)
        self.translationValidation = translationValidation ?? PDFTranslationValidationConfiguration.load(root: location)
        let hasSemanticModel =
            useSemanticModel
            && (ProcessInfo.processInfo.environment["PAGEWISE_DISABLE_BUNDLED_MODEL"] != "1")
        let semanticEncoder: (any SemanticTextEncoder)? = hasSemanticModel ? DeviceSemanticEncoder.shared : nil
        self.paperSearchWarmup = PaperSearchWarmup(
            root: location, encoder: semanticEncoder, minimumScore: hasSemanticModel ? 0.15 : nil)
        store = try LibraryStore(directory: location)
        memorySleep = MemorySleepSession(
            store: store, root: location, encoder: semanticEncoder,
            minimumScore: hasSemanticModel ? 0.15 : nil)
        noteReview = NoteReviewSession(
            store: store, root: location, encoder: semanticEncoder,
            minimumScore: hasSemanticModel ? 0.15 : nil)
        let indexDirectory = location.appendingPathComponent("DerivedIndexes", isDirectory: true)
        let unifiedVectors = indexDirectory.appendingPathComponent("vectors.sqlite")
        readingNoteIndex = ReadingNoteMemoryIndex(
            encoder: semanticEncoder, cacheURL: unifiedVectors,
            minimumScore: hasSemanticModel ? 0.15 : nil)
        researchMemory = ResearchMemory(
            encoder: semanticEncoder, cacheURL: unifiedVectors, namespace: "memories",
            minimumScore: hasSemanticModel ? 0.15 : nil)
        paperEvidenceIndex = SemanticPassageIndex(
            encoder: semanticEncoder, cacheURL: unifiedVectors, namespace: "paper-evidence",
            minimumScore: hasSemanticModel ? 0.15 : nil)
        researchBriefMaintenance = ResearchBriefMaintenance(
            store: store, notes: readingNoteIndex, memories: researchMemory)
        implicitFeedback = ImplicitFeedbackStore(root: location)
        proceduralMemory = AgentProceduralMemoryStore(root: location)
        knowledgeGraph = KnowledgeGraphStore(root: location)
        importer = PDFImporter(root: location)
        vault = VaultService(root: location)
        configurationStore = ModelConfigurationStore(directory: location, credentials: credentials)
        let saved = try configurationStore.load()
        modelSettings = saved.model.isEmpty ? self.translationValidation?.settings ?? saved : saved
        hasConfiguredModelCredential =
            self.translationValidation?.key(for: modelSettings) != nil
            || (saved.hasStoredCredential ?? !saved.model.isEmpty)
    }

    var currentEdition: Paper? {
        guard let id = selectedPaperID else { return nil }
        return paper(byID: id)
    }
    public var paper: Paper? {
        guard let current = currentEdition else { return nil }
        if let version = current.retainedReadings?.first(where: { $0.id == retainedReadingID }) {
            return version.projecting(current)
        }
        return current
    }
    public var showingReflowLoading: Bool {
        mode == "translated" && retainedReadingID == nil
            && (paper?.reflowJob?.supportsContinuation == true
                || selectedPaperID.map { translating.contains($0) || pausedReflows.contains($0) } == true)
            && paper?.reflowJob?.hasPresentedContent != true
    }
    var showsPDFCanvas: Bool {
        paper != nil && !usesHTMLReading && !showingReflowLoading
    }
    public var activePages: [PageArtifact] {
        guard let paper else { return [] }
        let pages = mode == "translated" ? paper.readingPages : paper.previewPages
        return pendingArtifactIDs.isEmpty ? pages : pages.filter { !pendingArtifactIDs.contains($0.id) }
    }
    public var pageURLs: [URL] {
        guard let paper else { return [] }
        if mode == "original" || !paper.canReflow { return [root.appendingPathComponent(paper.originalPath)] }
        return activePages.map { root.appendingPathComponent($0.relativePath) }
    }
    var displayedPageKeys: LazyMapCollection<Range<Int>, String> {
        if let paper, mode == "original" || !paper.canReflow {
            return (0..<paper.pageCount).lazy.map { "original-\($0)" }
        }
        let pages = activePages
        return pages.indices.lazy.map { pages[$0].id.uuidString }
    }
    public var pageKeys: [String] { Array(displayedPageKeys) }
    public var currentHighlights: [Highlight] {
        if let cache = highlightsCache, cache.revision == stateRevision, cache.paperID == selectedPaperID {
            return cache.items
        }
        let items = state.highlights.filter { $0.paperID == selectedPaperID }
        highlightsCache = (stateRevision, selectedPaperID, items)
        return items
    }

    public var currentChats: [ChatTurn] {
        guard let id = selectedPaperID else { return [] }
        let resetAt = paperDiscussionResetAt[id]
        if let cache = chatsCache, cache.revision == stateRevision, cache.paperID == id, cache.resetAt == resetAt {
            return cache.items
        }
        let items = state.chats.filter { turn in
            guard turn.paperID == id else { return false }
            if let resetAt, turn.closeReadingVersion == nil, turn.createdAt <= resetAt { return false }
            return true
        }
        chatsCache = (stateRevision, id, resetAt, items)
        return items
    }

    private func enqueueDerivedProfileWrite(_ operation: @escaping @Sendable () async -> Void) {
        let previous = derivedProfilePersistTask
        derivedProfilePersistTask = Task(priority: .utility) {
            _ = await previous?.value
            await operation()
        }
    }

    public func recordImplicitDimension(
        _ dimension: CloseReadingDimension, event: ImplicitFeedbackProfile.DimensionEvent, paperID: UUID? = nil
    ) {
        let shelfID = paperID.flatMap { state.paperShelfIDs[$0.uuidString] }
        let now = Date()
        implicitFeedbackProfile.recordDimension(dimension, event: event, shelfID: shelfID, at: now)
        let store = implicitFeedback
        enqueueDerivedProfileWrite {
            await store.recordDimension(dimension, event: event, shelfID: shelfID, at: now)
        }
    }

    public func recordImplicitRetrievalClick(
        matchedLexical: Bool?, matchedSemantic: Bool?, paperID: UUID? = nil, shelfID: UUID? = nil
    ) {
        guard let matchedLexical, let matchedSemantic, matchedLexical != matchedSemantic else { return }
        let resolvedShelf = shelfID ?? paperID.flatMap { state.paperShelfIDs[$0.uuidString] } ?? activeShelfID
        let now = Date()
        implicitFeedbackProfile.recordRetrievalClick(
            matchedLexical: matchedLexical, matchedSemantic: matchedSemantic, shelfID: resolvedShelf, at: now)
        let store = implicitFeedback
        enqueueDerivedProfileWrite {
            await store.recordRetrievalClick(
                matchedLexical: matchedLexical, matchedSemantic: matchedSemantic, shelfID: resolvedShelf, at: now)
        }
    }

    public func recordImplicitGraphRelation(
        _ relation: KnowledgeGraphEdge.Relation, dismissed: Bool = false, shelfID: UUID? = nil
    ) {
        let resolvedShelf = shelfID ?? activeShelfID
        let now = Date()
        implicitFeedbackProfile.recordGraphRelation(
            relation, dismissed: dismissed, shelfID: resolvedShelf, at: now)
        if !dismissed, relation.isSemantic {
            recordProceduralPositiveOutcome(.semanticGraphDismissed, shelfID: resolvedShelf, target: "semantic_graph")
        }
        let store = implicitFeedback
        enqueueDerivedProfileWrite {
            await store.recordGraphRelation(relation, dismissed: dismissed, shelfID: resolvedShelf, at: now)
        }
    }

    func flushDerivedProfiles() async { await derivedProfilePersistTask?.value }

    /// Internal evaluation entry point. The model and its tool dispatcher cannot submit scores.
    func applyPolicyEvaluation(lessonID: UUID, text: String, profile: String, evaluation: AgentPolicyEvaluation) -> Bool
    {
        guard proceduralProfile.evaluateCandidate(id: lessonID, text: text, profile: profile, evaluation: evaluation)
        else { return false }
        persistProceduralProfile()
        return true
    }

    func rollBackPolicy(_ id: UUID) {
        proceduralProfile.rollBackRule(id)
        persistProceduralProfile()
    }

    private func persistProceduralProfile() {
        let snapshot = proceduralProfile
        let store = proceduralMemory
        enqueueDerivedProfileWrite { await store.save(snapshot) }
    }

    public func recordProceduralSignal(
        _ kind: AgentProceduralProfile.SignalKind, shelfID: UUID? = nil, target: String,
        errorKind: AgentToolErrorKind? = nil, turnID: UUID = UUID()
    ) {
        let scope = shelfID.map { "shelf:" + $0.uuidString } ?? "global"
        let now = Date()
        let eventID = UUID()
        guard
            proceduralProfile.record(
                kind, scopeKey: scope, target: target, errorKind: errorKind,
                turnID: turnID, eventID: eventID, at: now) != nil
        else { return }
        persistProceduralProfile()
    }

    public func recordProceduralReflectedLesson(
        kind: AgentProceduralProfile.SignalKind, shelfID: UUID? = nil, target: String,
        errorKind: AgentToolErrorKind? = nil, ruleText: String, turnID: UUID = UUID()
    ) {
        let scope = shelfID.map { "shelf:" + $0.uuidString } ?? "global"
        let now = Date()
        let eventID = UUID()
        guard
            proceduralProfile.recordReflectedLesson(
                kind: kind, scopeKey: scope, target: target, errorKind: errorKind,
                ruleText: ruleText, turnID: turnID, eventID: eventID, at: now) != nil
        else { return }
        persistProceduralProfile()
    }

    public func recordProceduralPositiveOutcome(
        _ kind: AgentProceduralProfile.SignalKind, shelfID: UUID? = nil, target: String
    ) {
        let scope = shelfID.map { "shelf:" + $0.uuidString } ?? "global"
        guard proceduralProfile.hasActiveLesson(kind, scopeKey: scope, target: target, includeGlobalFallback: true)
        else { return }
        let now = Date()
        proceduralProfile.recordPositiveOutcome(kind, scopeKey: scope, target: target, at: now)
        persistProceduralProfile()
    }

    public func recordProceduralInjectionOutcome(lessonIDs: [UUID], succeeded: Bool) {
        guard !lessonIDs.isEmpty else { return }
        let now = Date()
        guard proceduralProfile.recordInjectionOutcome(lessonIDs: lessonIDs, succeeded: succeeded, at: now) else {
            return
        }
        persistProceduralProfile()
    }

    public func resetImplicitFeedback() {
        implicitFeedbackProfile = ImplicitFeedbackProfile()
        proceduralProfile = AgentProceduralProfile()
        proceduralProfile.selectProfile(modelSettings.agentProfileID)
        let feedbackStore = implicitFeedback
        let procStore = proceduralMemory
        enqueueDerivedProfileWrite {
            await feedbackStore.reset()
            await procStore.reset()
        }
        status = "已重置隐式阅读习惯"
    }

    private(set) var conversation: [LibraryConversationTurn] = []
    @ObservationIgnored private var conversationWrite: Task<Void, Never>?
    @ObservationIgnored var startupWarmup: Task<Void, Never>?

    func setConversation(_ turns: [LibraryConversationTurn]) {
        conversation = turns
        let previous = conversationWrite
        conversationWrite = Task { [weak self, store] in
            await previous?.value
            do { try await store.saveConversation(turns) } catch { self?.message = "书库会话保存失败。" }
        }
    }

    func flushConversation() async { await conversationWrite?.value }

    public func load() async {
        guard !loaded else { return }
        do {
            state = try await store.load()
            do { conversation = try await store.loadConversation() } catch { message = "无法恢复书库会话，已保留原始记录。" }
            do {
                try await store.recoverManagedFiles()
            } catch {
                status = "部分临时文件暂未清理，将在下次打开时重试。"
            }
            if let folder = try? await vault.directory() { vaultName = folder.lastPathComponent }
            implicitFeedbackProfile = await implicitFeedback.load()
            proceduralProfile = await proceduralMemory.load()
            proceduralProfile.selectProfile(modelSettings.agentProfileID)
            loaded = true
            await memorySleep.restore()
            await noteReview.restoreCursor()
            researchBriefMaintenance.sourcesChanged()
            // Stagger secondary background warmups after the initial frame so startup stays responsive.
            startupWarmup = Task(priority: .utility) { [weak self] in
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, self.loaded else { return }
                self.backfillLibraryAbstracts()
                self.paperSearchWarmup.enqueue(self.state.papers)
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard self.loaded else { return }
                let notes = self.state.readingNotes
                let titles = Dictionary(
                    self.state.papers.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
                await self.readingNoteIndex.warm(notes: notes, paperTitles: titles)
                try? await self.researchMemory.prepare(self.state)
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard self.loaded else { return }
                _ = await self.refreshKnowledgeGraph()
            }
        } catch {
            loadFailure = error.localizedDescription
            message = error.localizedDescription
        }
    }

    public func select(_ id: UUID?) {
        if let id, pendingImportIDs.contains(id) { return }
        if let id, !state.papers.contains(where: { $0.id == id }) { return }
        if id == nil {
            readerOrigin = .library
        } else if selectedPaperID == nil || selectedSection != "library" {
            readerOrigin = ReaderOrigin(rawValue: selectedSection) ?? .library
        }
        Task { await flushReadingNotes() }
        closeDocumentSummary()
        pdfNoteEditor = nil
        requestedReadingNote = nil
        let changedPaper = selectedPaperID != id
        if changedPaper {
            outlineArrival = nil
            assistantTask?.cancel()
            lastAssistantFailure = nil
            closeReadingTask?.cancel()
            pdfBilingual.close()
            translationPauseReason = nil
        }
        invalidateSearchNavigation()
        endReading()
        selectedPaperID = id
        retainedReadingID = nil
        reflowBodyCount = 0
        if let paper = currentEdition, !paper.blocks.isEmpty {
            let index = paperEvidenceIndex
            let passages = paper.blocks.prefix(2_000).map {
                SemanticPassage(sourceID: $0.id, text: String($0.text.prefix(900)))
            }
            Task(priority: .utility) { try? await index.prepare(Array(passages)) }
        }
        if let current = currentEdition {
            let position = workspace(for: current.id).position
            if let key = position?.pageKey, !current.readingPages.contains(where: { $0.id.uuidString == key }) {
                retainedReadingID =
                    current.retainedReadings?.first(where: { $0.readingPages.contains { $0.id.uuidString == key } })?.id
            }
        }
        selectionText = ""
        selectionRects = []
        visiblePage = 0
        jumpPage = nil
        if changedPaper {
            loadedNavigationDocumentID = nil
            navigationRequestID = nil
            navigationLoading = false
            navigationItems = []
        }
        selectedSection = "library"
        restoreWorkspace()
        beginReading()
    }

    func returnFromReader() {
        let destination = readerOrigin
        select(nil)
        selectedSection = destination.rawValue
    }

    private struct SaveMutations {
        var importedPaper: Paper?
        var requestedAt: Date?
        var publicationID: String?
        var deletingPaper: UUID?
        var shelfChange: ShelfChange?
        var importShelfID: UUID?
        var orderChange: LibraryOrderChange?
        var publication: Paper?
        var priorDeletion: Date?
        var link: (paperID: UUID, url: String)?
        var fillingSourceAbstract: PublicationAbstractFill?
        var presentingReflow: (paperID: UUID, jobID: UUID)?
        var insertingNote: AnchoredNoteInsertion?
        var closeReading: (notes: [AnchoredNoteInsertion], report: ChatTurn)?
        var obsidianBinding: ObsidianNoteBinding?
        var proposingQuestion: ResearchQuestionProposal?
        var proposingMemory: MemoryStatementProposal?
        var memoryMutation: MemoryRecordMutation?
        var memoryMutations: [MemoryRecordMutation] = []
        var noteRevisionMutation: NoteRevisionMutation?
        var preferenceChange: ReaderPreferenceChange?
        var bibliographyMutation: BibliographyMutation?

        var hasAnyMutation: Bool {
            importedPaper != nil || deletingPaper != nil || shelfChange != nil || orderChange != nil
                || publication != nil || link != nil || fillingSourceAbstract != nil || presentingReflow != nil
                || insertingNote != nil || closeReading != nil || obsidianBinding != nil || proposingQuestion != nil
                || proposingMemory != nil || memoryMutation != nil || !memoryMutations.isEmpty
                || noteRevisionMutation != nil || preferenceChange != nil || bibliographyMutation != nil
        }
    }

    private struct PreparedSaveWork {
        var removed: Paper?
        var switchedToSourceReflowID: UUID?
        var additions: [ReadingNote] = []
        var noteMarks: [Highlight] = []
        var report: ChatTurn?
        var appliedMemoryMutations: [MemoryRecordMutation] = []
    }

    /// Single source of truth for applying save mutations to both the pre-write `snapshot` and
    /// post-commit `self.state`, eliminating duplicate mutation branches.
    private func applySaveMutations(
        to target: inout LibraryState,
        _ mutations: SaveMutations,
        prepared: inout PreparedSaveWork,
        isCommitPhase: Bool
    ) throws -> Bool {
        if let preferenceChange = mutations.preferenceChange, !preferenceChange.apply(to: &target) { return false }
        if let bibliographyMutation = mutations.bibliographyMutation, !bibliographyMutation.apply(to: &target) {
            return false
        }
        if let memoryMutation = mutations.memoryMutation {
            guard memoryMutation.apply(to: &target) else { return false }
            if !isCommitPhase { prepared.appliedMemoryMutations.append(memoryMutation) }
        }
        if !mutations.memoryMutations.isEmpty {
            var appliedBatch: [MemoryRecordMutation] = []
            for item in mutations.memoryMutations where item.apply(to: &target) {
                appliedBatch.append(item)
            }
            guard !appliedBatch.isEmpty else { return false }
            if !isCommitPhase { prepared.appliedMemoryMutations.append(contentsOf: appliedBatch) }
        }
        if let noteRevisionMutation = mutations.noteRevisionMutation,
            noteRevisionMutation.apply(to: &target, excluding: pendingImportIDs) == 0
        {
            return false
        }
        if let proposingQuestion = mutations.proposingQuestion {
            guard proposingQuestion.isEligible(in: target, excluding: pendingImportIDs) else { return false }
            target.memories.append(proposingQuestion.item)
        }
        if let proposingMemory = mutations.proposingMemory {
            guard
                MemoryStatementProposal.isEligible(
                    proposingMemory.item, in: target, excluding: pendingImportIDs)
            else { return false }
            target.memories.append(proposingMemory.item)
            if let chatIndex = target.chats.firstIndex(where: { $0.id == proposingMemory.item.sourceID }) {
                target.chats[chatIndex].backgroundSources?.include(proposingMemory.item)
            }
        }
        if let deletingPaper = mutations.deletingPaper {
            if isCommitPhase {
                if let removed = prepared.removed {
                    try target.removePaper(removed.id)
                }
            } else {
                prepared.removed = try target.removePaper(deletingPaper)
            }
        }
        if let importedPaper = mutations.importedPaper {
            if !isCommitPhase, let requestedAt = mutations.requestedAt,
                wasPaperDeleted(
                    since: requestedAt, digest: importedPaper.digest, publicationID: mutations.publicationID)
            {
                throw ReaderError.message("这次导入期间论文已被删除，请重新选择下载。")
            }
            target.papers.insert(importedPaper, at: 0)
            if let importShelfID = mutations.importShelfID {
                try target.apply(.move(paperID: importedPaper.id, shelfID: importShelfID))
            }
        }
        mutations.obsidianBinding?.apply(to: &target)
        if let shelfChange = mutations.shelfChange {
            if isCommitPhase {
                switch shelfChange {
                case .delete(let id), .deleteIfUnchanged(let id, _, _):
                    target.removePreferences(forDeletedShelf: id)
                default: break
                }
            } else {
                try target.apply(shelfChange)
            }
        }
        if !isCommitPhase, let orderChange = mutations.orderChange {
            try target.apply(orderChange)
        }
        mutations.fillingSourceAbstract?.apply(to: &target)
        if let link = mutations.link {
            guard let index = target.papers.firstIndex(where: { $0.id == link.paperID }) else {
                if !isCommitPhase { throw ReaderError.message("论文已不在书库中。") }
                return true
            }
            var urls = target.papers[index].linkedPublicationURLs ?? []
            if !urls.contains(link.url) { urls.append(link.url) }
            target.papers[index].linkedPublicationURLs = urls
        }
        if let publication = mutations.publication {
            if !isCommitPhase {
                guard lastPaperDeletion[publication.id] == mutations.priorDeletion else { throw CancellationError() }
            }
            if let index = target.papers.firstIndex(where: { $0.id == publication.id }) {
                let wasLocal = isCommitPhase && !target.papers[index].usesSourceReflow
                Self.applyReflow(publication, to: &target.papers[index])
                if wasLocal, target.papers[index].usesSourceReflow {
                    prepared.switchedToSourceReflowID = publication.id
                }
            } else if !isCommitPhase {
                throw ReaderError.message("论文已不在书库中，未发布页面。")
            }
        }
        if let presentingReflow = mutations.presentingReflow {
            if let index = target.papers.firstIndex(where: { $0.id == presentingReflow.paperID }),
                target.papers[index].reflowJob?.id == presentingReflow.jobID
            {
                target.papers[index].reflowJob?.hasPresentedContent = true
            } else if !isCommitPhase {
                throw CancellationError()
            }
        }
        if isCommitPhase {
            if !prepared.additions.isEmpty { target.readingNotes.append(contentsOf: prepared.additions) }
            if !prepared.noteMarks.isEmpty { target.highlights.append(contentsOf: prepared.noteMarks) }
            if let report = prepared.report { target.chats.append(report) }
        } else {
            var report = mutations.closeReading?.report
            let priorIDs: Set<UUID> =
                report.map { next in
                    Set(
                        target.chats.filter {
                            $0.paperID == next.paperID && $0.closeReadingVersion == next.closeReadingVersion
                                && $0.question == next.question
                        }.flatMap { $0.closeReadingNoteIDs ?? [] })
                } ?? []
            let insertions = mutations.closeReading?.notes ?? mutations.insertingNote.map { [$0] } ?? []
            for insertion in insertions {
                // Respect edits and deletions when a new run revisits the exact passage.
                if !priorIDs.isEmpty, !insertion.note.isDocumentSummary,
                    let index = report?.closeReadingNoteIDs?.firstIndex(of: insertion.note.id),
                    let previous = target.readingNotes.last(where: {
                        priorIDs.contains($0.id) && $0.contentVersion == insertion.note.contentVersion
                            && $0.anchors == insertion.note.anchors
                            && ($0.deletedAt != nil || $0.createdAt != $0.modifiedAt)
                    })
                {
                    if previous.deletedAt != nil {
                        report?.closeReadingNoteIDs?.remove(at: index)
                    } else {
                        report?.closeReadingNoteIDs?[index] = previous.id
                    }
                    continue
                }
                try validateLocalPassageTargets(insertion.note.citations ?? [])
                if let scope = insertion.scope {
                    try validateDiscussionScope(
                        scope, usesHTMLAnchor: insertion.note.anchors.first?.target != "pdf")
                }
                if let existing = try insertion.existing(in: target.readingNotes) {
                    if report?.readingNoteID == insertion.note.id { report?.readingNoteID = existing.id }
                    if let index = report?.closeReadingNoteIDs?.firstIndex(of: insertion.note.id) {
                        report?.closeReadingNoteIDs?[index] = existing.id
                    }
                    continue
                }
                let marks = insertion.newHighlights(in: target.highlights)
                prepared.additions.append(insertion.note)
                prepared.noteMarks += marks
                target.readingNotes.append(insertion.note)
                target.highlights += marks
            }
            if let report {
                prepared.report = report
                target.chats.append(report)
            }
        }
        return true
    }

    @discardableResult func save(
        cancellable: Bool = false, adding importedPaper: Paper? = nil, requestedAt: Date? = nil,
        publicationID: String? = nil, deletingPaper: UUID? = nil,
        shelfChange: ShelfChange? = nil, importShelfID: UUID? = nil,
        orderChange: LibraryOrderChange? = nil, publishingReflow publication: Paper? = nil,
        linkingPublication link: (paperID: UUID, url: String)? = nil,
        fillingSourceAbstract: PublicationAbstractFill? = nil,
        presentingReflow: (paperID: UUID, jobID: UUID)? = nil, insertingNote: AnchoredNoteInsertion? = nil,
        closeReading: (notes: [AnchoredNoteInsertion], report: ChatTurn)? = nil,
        obsidianBinding: ObsidianNoteBinding? = nil, proposingQuestion: ResearchQuestionProposal? = nil,
        proposingMemory: MemoryStatementProposal? = nil, memoryMutation: MemoryRecordMutation? = nil,
        memoryMutations: [MemoryRecordMutation] = [],
        noteRevisionMutation: NoteRevisionMutation? = nil, preferenceChange: ReaderPreferenceChange? = nil,
        bibliographyMutation: BibliographyMutation? = nil
    ) async -> Bool {
        guard loaded else { return false }
        let previous = saveQueue
        let mutations = SaveMutations(
            importedPaper: importedPaper, requestedAt: requestedAt, publicationID: publicationID,
            deletingPaper: deletingPaper, shelfChange: shelfChange, importShelfID: importShelfID,
            orderChange: orderChange, publication: publication,
            priorDeletion: publication.flatMap { lastPaperDeletion[$0.id] }, link: link,
            fillingSourceAbstract: fillingSourceAbstract, presentingReflow: presentingReflow,
            insertingNote: insertingNote, closeReading: closeReading, obsidianBinding: obsidianBinding,
            proposingQuestion: proposingQuestion, proposingMemory: proposingMemory,
            memoryMutation: memoryMutation, memoryMutations: memoryMutations,
            noteRevisionMutation: noteRevisionMutation, preferenceChange: preferenceChange,
            bibliographyMutation: bibliographyMutation)
        let store = store
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self else { return false }
            do {
                if cancellable { try Task.checkCancellation() }
                // Take the latest state after preceding writes. Uncommitted imports never enter
                // public state or unrelated queued snapshots, and are published only after commit.
                if let deletingPaper {
                    self.pendingWorkspaceUpdates.removeValue(forKey: deletingPaper.uuidString)
                    if self.readingPaper == deletingPaper { self.endReading() }
                }
                self.flushPendingWorkspaceUpdates()
                var snapshot = self.state
                var prepared = PreparedSaveWork()
                let hasMutation = mutations.hasAnyMutation
                if hasMutation {
                    guard
                        try self.applySaveMutations(
                            to: &snapshot, mutations, prepared: &prepared, isCommitPhase: false)
                    else { return false }
                }
                let changes = try await store.save(
                    snapshot, respectingCancellation: cancellable, deleting: prepared.removed)
                var nextState = self.state
                var stateChanged = false
                if hasMutation {
                    guard
                        try self.applySaveMutations(
                            to: &nextState, mutations, prepared: &prepared, isCommitPhase: true)
                    else {
                        // Concurrent state changed during disk I/O; reconcile disk with live state.
                        try await store.save(self.state)
                        return false
                    }
                    stateChanged = true
                }
                if nextState.shelves != snapshot.shelves {
                    nextState.shelves = snapshot.shelves
                    stateChanged = true
                }
                if nextState.paperShelfIDs != snapshot.paperShelfIDs {
                    nextState.paperShelfIDs = snapshot.paperShelfIDs
                    stateChanged = true
                }
                if nextState.paperTags != snapshot.paperTags {
                    nextState.paperTags = snapshot.paperTags
                    stateChanged = true
                }
                if nextState.manualPaperIDs != snapshot.manualPaperIDs {
                    nextState.manualPaperIDs = snapshot.manualPaperIDs
                    stateChanged = true
                }
                if nextState.preferredSort != snapshot.preferredSort {
                    nextState.preferredSort = snapshot.preferredSort
                    stateChanged = true
                }
                if stateChanged {
                    self.state = nextState
                }
                if let removed = prepared.removed { self.didDeletePaper(removed) }
                if let importedPaper = mutations.importedPaper { self.paperSearchWarmup.enqueue([importedPaper]) }
                if let switchedID = prepared.switchedToSourceReflowID {
                    self.pdfDocumentTranslation.discard(switchedID)
                    if self.selectedPaperID == switchedID { self.pdfBilingual.close() }
                }
                for applied in prepared.appliedMemoryMutations {
                    if let trigger = applied.auditTrigger {
                        try? await store.recordMemoryAudit(
                            memoryID: applied.memoryID, action: applied.auditAction, trigger: trigger)
                    }
                }
                if changes.researchSourcesChanged {
                    self.researchBriefMaintenance.sourcesChanged()
                    self.memorySleep.sourcesChanged()
                }
                if let removed = prepared.removed { await self.removeDeletedFiles(removed) }
                return true
            } catch is CancellationError {
                return false
            } catch {
                self.message = "本地保存失败：\(error.localizedDescription)"
                return false
            }
        }
        saveQueue = task
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            if cancellable { task.cancel() }
        }
    }

    private static func applyReflow(_ publication: Paper, to paper: inout Paper) {
        let alreadyPresented =
            paper.reflowJob?.id == publication.reflowJob?.id && paper.reflowJob?.hasPresentedContent == true
        paper.reflowJob = publication.reflowJob
        if paper.onlineSource?.archivePath == nil, var source = publication.onlineSource {
            if let prior = paper.onlineSource, prior.candidateID == source.candidateID,
                let text = prior.abstractText, !text.isEmpty
            {
                source.abstractText = text
            }
            paper.onlineSource = source
        }
        if alreadyPresented { paper.reflowJob?.hasPresentedContent = true }
        paper.retainedReadings = publication.retainedReadings
        paper.canReflow = publication.canReflow
        paper.warnings = publication.warnings
        paper.blocks = publication.blocks
        paper.translations = publication.translations
        paper.translatedPages = publication.translatedPages
        paper.htmlReading = publication.htmlReading
        paper.translatedBlockCount = publication.translatedBlockCount
    }

    public func captureSelection(
        text: String, rects: [[Double]], page: Int, spansPages: Bool = false, ranges: [NSRange] = []
    ) {
        if mode == "original", !text.isEmpty { pdfBilingual.selectFromTranslation([]) }
        pdfSelectionRanges = ranges
        pdfSelectionSpansPages = spansPages
        selectionHTMLRange = nil
        htmlSelection = []
        selectionText = text
        selectionRects = rects
        selectionPage = page
        touch()
    }

    public func highlightSelection() {
        guard let id = selectedPaperID, !selectionText.isEmpty, pageKeys.indices.contains(selectionPage) else { return }
        if usesHTMLReading, !htmlSelection.isEmpty {
            for part in htmlSelection {
                guard let index = pageKeys.firstIndex(of: part.pageKey) else { continue }
                let start = part.highlightStart ?? part.start
                let end = part.highlightEnd ?? part.end
                guard start >= part.start, end <= part.end, end > start else { continue }
                let text = (part.text as NSString).substring(
                    with: NSRange(location: start - part.start, length: end - start))
                var highlight = Highlight(
                    paperID: id, pageKey: part.pageKey, pageIndex: index, text: text, rects: [])
                highlight.textRange = [start, end]
                highlight.contentVersion = htmlAnnotationVersion
                highlight.htmlTarget = part.target
                state.highlights.append(highlight)
            }
        } else {
            var highlight = Highlight(
                paperID: id, pageKey: pageKeys[selectionPage], pageIndex: selectionPage, text: selectionText,
                rects: selectionRects)
            if usesHTMLReading { highlight.contentVersion = htmlAnnotationVersion }
            highlight.textRange = selectionHTMLRange
            // PDFCanvas reads this quote from the source PDF at the recorded range before publishing the selection.
            if mode == "original", highlight.pageKey == "original-\(selectionPage)", !pdfSelectionSpansPages,
                pdfSelectionRanges.count == 1, let range = pdfSelectionRanges.first,
                range.length == selectionText.utf16.count, range.location >= 0,
                range.location <= Int.max - range.length
            {
                highlight.pdfTextStart = range.location
            }
            state.highlights.append(highlight)
        }
        highlightSaveTask = Task { await save() }
    }

    @discardableResult
    public func saveSettings(_ draft: ModelSettings, key: String?, removeKey: Bool = false) throws -> String? {
        let result = try configurationStore.save(draft, key: key, removeKey: removeKey)
        let changed = modelSettings != result.settings || removeKey || key?.isEmpty == false
        let previous = modelSettings
        modelSettings = result.settings
        if previous.agentProfileID != modelSettings.agentProfileID {
            proceduralProfile.selectProfile(modelSettings.agentProfileID)
            pendingPaperFeedback.removeAll()
            persistProceduralProfile()
        }
        if usesLocalModelKey(for: result.settings) {
            hasConfiguredModelCredential = true
        } else if let stored = result.settings.hasStoredCredential {
            hasConfiguredModelCredential = stored
        } else if removeKey {
            hasConfiguredModelCredential = false
        } else {
            hasConfiguredModelCredential = !result.settings.model.isEmpty
        }
        if changed {
            pdfBilingual.settingsChanged(self, previous: previous, credentialRemoved: removeKey)
            for id in translationTasks.keys { pauseReflow(id) }
        }
        status = result.warning ?? "模型设置已保存，下次模型请求将使用新配置"
        return result.warning
    }

    public func hasObsidianDirectory() async -> Bool {
        (try? await vault.directory()) != nil
    }

    @discardableResult
    public func selectVault(_ url: URL) async -> Bool {
        do {
            try await vault.select(url)
            vaultName = url.lastPathComponent
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

}
