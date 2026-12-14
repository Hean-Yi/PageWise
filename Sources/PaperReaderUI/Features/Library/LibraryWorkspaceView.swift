import PaperReaderKit
import SwiftUI
import UniformTypeIdentifiers

// Scrolling and hovering record the visible covers without invalidating the grid.
@MainActor private final class ShelfCoverLocations {
    var frames: [UUID: CGRect] = [:]
    var paperID: UUID?

    func update(_ id: UUID, inside: Bool) {
        if inside { paperID = id } else if paperID == id { paperID = nil }
    }
}

struct ShelfSearchReveal: Identifiable {
    let id = UUID()
    let paperID: UUID
    let shelfID: UUID?

    init?(paperID: UUID, in state: LibraryState) {
        guard state.papers.contains(where: { $0.id == paperID }) else { return nil }
        self.paperID = paperID
        shelfID = state.shelfID(for: paperID)
    }
}

struct LibraryWorkspaceView: View {
    @Bindable var model: ReaderModel
    @Binding var collection: LibraryCollection
    @Binding var selectedShelfID: UUID?
    @Bindable var onlineSearch: OnlinePaperSearch
    let findRequest: Int
    var initialWidth: CGFloat = 0
    var leadingInset: CGFloat = 0
    var trailingInset: CGFloat = 0
    let openSample: () -> Void

    @State private var quickFilter: LibraryQuickFilter = .all
    @State private var selectedTags: Set<String> = []
    @State private var listingCache = ShelfListingCache()

    var body: some View {
        let state = model.state
        let listing = listingCache.resolve(
            state: state, stateRevision: model.stateRevision, collection: collection, shelfID: selectedShelfID,
            quickFilter: quickFilter, selectedTags: selectedTags)
        ShelfWorkspaceContent(
            model: model, collection: $collection, selectedShelfID: $selectedShelfID, onlineSearch: onlineSearch,
            findRequest: findRequest, initialWidth: initialWidth, leadingInset: leadingInset,
            trailingInset: trailingInset, openSample: openSample,
            quickFilter: $quickFilter, selectedTags: $selectedTags,
            listing: listing)
    }
}

@MainActor private final class ShelfListingCache {
    private struct Key: Equatable {
        let stateRevision: UInt64
        let collection: LibraryCollection
        let shelfID: UUID?
        let quickFilter: LibraryQuickFilter
        let selectedTags: Set<String>
        let sort: LibrarySort
    }

    private var key: Key?
    private var cached: ShelfListing?

    func resolve(
        state: LibraryState, stateRevision: UInt64, collection: LibraryCollection, shelfID: UUID?,
        quickFilter: LibraryQuickFilter, selectedTags: Set<String>
    ) -> ShelfListing {
        let nextKey = Key(
            stateRevision: stateRevision,
            collection: collection,
            shelfID: collection == .all ? shelfID : nil,
            quickFilter: quickFilter,
            selectedTags: selectedTags,
            sort: state.preferredSort)
        if key == nextKey, let cached {
            return cached
        }
        let listing = ShelfListing(
            state: state, collection: collection, shelfID: shelfID,
            quickFilter: quickFilter, selectedTags: selectedTags)
        key = nextKey
        cached = listing
        return listing
    }
}

// Shelf membership, reading status and ordering only change with the library or its filters.
// Keeping this work outside the interactive view avoids sorting while lifting or returning a cover.
private enum LibraryQuickFilter: String, CaseIterable, Identifiable {
    case all, unread, noted, missingMetadata
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "全部"
        case .unread: "未读"
        case .noted: "含笔记"
        case .missingMetadata: "待补全"
        }
    }
}

private struct ShelfListing {
    let entries: [(offset: Int, element: Paper)]
    let ids: [UUID]
    let firstFinishedIndex: Int?
    let recent: Paper?
    let allTags: [String]

    init(
        state: LibraryState, collection: LibraryCollection, shelfID: UUID?,
        quickFilter: LibraryQuickFilter = .all, selectedTags: Set<String> = []
    ) {
        var visible =
            collection == .all
            ? LibraryQuery.papers(onShelf: shelfID, in: state, sort: state.preferredSort)
            : LibraryQuery.papers(in: state, collection: collection, sort: state.preferredSort)
        if quickFilter != .all {
            let notedPaperIDs: Set<UUID> =
                quickFilter == .noted
                ? Set(state.readingNotes.lazy.filter { $0.deletedAt == nil }.map(\.paperID))
                : []
            visible = visible.filter { paper in
                switch quickFilter {
                case .all: return true
                case .unread:
                    let ws = state.workspace[paper.id.uuidString] ?? PaperWorkspace()
                    return ReadingProgress.resolve(paper: paper, workspace: ws).readingStatus == .unread
                case .noted:
                    return notedPaperIDs.contains(paper.id)
                case .missingMetadata:
                    return paper.bibliographic == nil || paper.bibliographic?.authors.isEmpty == true
                }
            }
        }
        if !selectedTags.isEmpty {
            let required = Set(selectedTags.map { $0.lowercased() })
            visible = visible.filter { paper in
                let paperTagSet = Set(state.tags(for: paper.id).map { $0.lowercased() })
                return required.isSubset(of: paperTagSet)
            }
        }
        entries = Array(visible.enumerated())
        ids = visible.map(\.id)
        firstFinishedIndex =
            collection == .all && quickFilter == .all && selectedTags.isEmpty
            ? visible.firstIndex {
                LibraryCollection.finished.includes(state.workspace[$0.id.uuidString] ?? PaperWorkspace(), for: $0)
            } : nil
        recent = LibraryQuery.lastOpenedPaper(in: state)
        allTags = state.allTags()
    }
}

private struct ShelfWorkspaceContent: View {
    @AppStorage("library.compactList") private var compactList = false
    @Bindable var model: ReaderModel
    @Binding var collection: LibraryCollection
    @Binding var selectedShelfID: UUID?
    @Bindable var onlineSearch: OnlinePaperSearch
    let findRequest: Int
    let initialWidth: CGFloat
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let openSample: () -> Void
    @Binding var quickFilter: LibraryQuickFilter
    @Binding var selectedTags: Set<String>
    let listing: ShelfListing
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrangement = CoverArrangement()
    private var sort: LibrarySort { model.state.preferredSort }
    @State private var searchReveal: ShelfSearchReveal?
    @State private var dismissSearchRequest = 0
    @State private var shelfWidth: CGFloat?
    @State private var initialWidthMeasured = false
    @State private var editionTarget: UUID?
    @State private var chooseEdition = false
    @State private var selectionMode = false
    @State private var selectedPaperIDs: Set<UUID> = []
    @State private var showBatchTagSheet = false
    @State private var showKnowledgeGraph = false
    @State private var batchTagInput = ""
    @State private var batchBusy = false

    init(
        model: ReaderModel, collection: Binding<LibraryCollection>, selectedShelfID: Binding<UUID?>,
        onlineSearch: OnlinePaperSearch, findRequest: Int, initialWidth: CGFloat, leadingInset: CGFloat,
        trailingInset: CGFloat, openSample: @escaping () -> Void,
        quickFilter: Binding<LibraryQuickFilter>, selectedTags: Binding<Set<String>>,
        listing: ShelfListing
    ) {
        self.model = model
        _collection = collection
        _selectedShelfID = selectedShelfID
        self.onlineSearch = onlineSearch
        self.findRequest = findRequest
        self.initialWidth = initialWidth
        self.leadingInset = leadingInset
        self.trailingInset = trailingInset
        self.openSample = openSample
        _quickFilter = quickFilter
        _selectedTags = selectedTags
        self.listing = listing
        _shelfWidth = State(initialValue: initialWidth > 0 ? initialWidth : nil)
    }
    private enum ScrollTarget: Hashable {
        case header
        case paper(UUID)
    }
    private struct Preview {
        var target: ShelfPreviewTarget
        var flight: ShelfCoverFlight
    }
    @State private var preview: Preview?
    @State private var previewIsEditing = false
    @State private var locations = ShelfCoverLocations()
    private struct ShelfSelection: Equatable {
        let collection: LibraryCollection
        let shelfID: UUID?
    }

    private var selection: ShelfSelection {
        ShelfSelection(collection: collection, shelfID: collection == .all ? selectedShelfID : nil)
    }

    @discardableResult private func showPreview(_ target: ShelfPreviewTarget) -> Bool {
        guard !selectionMode, arrangement.sourceID == nil, listing.ids.contains(target.paperID),
            let frame = locations.frames[target.paperID], !frame.isEmpty
        else {
            return false
        }
        if let preview {
            guard preview.target.paperID == target.paperID, preview.flight.returning else { return false }
            self.preview = Preview(target: target, flight: preview.flight.reversed(at: .now, landing: frame))
        } else {
            previewIsEditing = false
            preview = Preview(target: target, flight: ShelfCoverFlight(onShelf: frame))
        }
        return true
    }

    @discardableResult private func dismissPreview() -> Bool {
        guard let preview else { return false }
        if previewIsEditing {
            previewIsEditing = false
            return true
        }
        if preview.flight.awaitingLift || reduceMotion || locations.frames[preview.target.paperID] == nil {
            self.preview = nil
        } else if !preview.flight.returning, let frame = locations.frames[preview.target.paperID] {
            self.preview?.flight = preview.flight.reversed(at: .now, landing: frame)
        }
        return true
    }

    private func releasePreview() -> Bool {
        if case .held = preview?.target { return dismissPreview() }
        return false
    }

    var body: some View {
        ScrollViewReader { scroll in
            workspace
                .librarySearchSuggestions(
                    state: model.state, model: model, findRequest: findRequest, dismissRequest: dismissSearchRequest,
                    onSelect: { paperID in
                        guard let target = ShelfSearchReveal(paperID: paperID, in: model.state) else { return }
                        quickFilter = .all
                        selectedTags.removeAll()
                        collection = .all
                        selectedShelfID = target.shelfID
                        searchReveal = target
                    },
                    onOpenEvidence: { evidence in
                        if !model.jump(to: evidence) { model.message = "这条结果已变化，无法定位。请重新搜索。" }
                    }
                )
                .task(id: searchReveal?.id) {
                    guard let target = searchReveal else { return }
                    withAnimation(ReaderMotion.navigation(reduceMotion)) {
                        scroll.scrollTo(ScrollTarget.paper(target.paperID))
                    }
                    try? await Task.sleep(for: .seconds(2))
                    if searchReveal?.id == target.id { searchReveal = nil }
                }
                .onChange(of: findRequest) { _, _ in
                    preview = nil
                    scroll.scrollTo(ScrollTarget.header, anchor: .top)
                }
        }
    }

    private struct SidebarInsets: Equatable {
        let leading: CGFloat
        let trailing: CGFloat
    }

    private var workspace: some View {
        let sidebarInsets = SidebarInsets(leading: leadingInset, trailing: trailingInset)
        let effectiveWidth = max(
            1, (shelfWidth ?? (initialWidth > 0 ? initialWidth : 960)) - leadingInset - trailingInset)
        let metrics = ShelfGridMetrics.compute(width: effectiveWidth)
        let compact = metrics.compact
        let inset = metrics.inset
        let count = metrics.columns
        let ready = initialWidthMeasured && shelfWidth != nil
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header(compact: compact).padding(.bottom, compact ? 20 : 28).id(ScrollTarget.header)
                if let recent = listing.recent {
                    continueReading(recent)
                        .scrollTransition(
                            topLeading: reduceMotion ? .identity : .interactive,
                            bottomTrailing: .identity, axis: .vertical
                        ) { card, phase in
                            card.opacity(phase.isIdentity ? 1 : 0.55)
                                .offset(y: phase.isIdentity ? 0 : -4)
                        }
                        .padding(.bottom, 18)
                }
                if collection == .all {
                    TopicShelvesView(
                        model: model, selectedShelfID: $selectedShelfID, dragActive: arrangement.sourceID != nil
                    ) {
                        HStack(spacing: 6) {
                            knowledgeGraphButton
                            layoutButton
                            batchSelectButton
                            sortMenu
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        knowledgeGraphButton
                        layoutButton
                        batchSelectButton
                        sortMenu
                    }.frame(height: 44)
                }
                Rectangle().fill(ReaderTheme.line).frame(height: 1)
                    .padding(.bottom, shouldShowFilterBar ? 12 : 24)
                if shouldShowFilterBar {
                    smartFilterBar
                        .padding(.bottom, 16)
                }
                if onlineSearch.isExpanded {
                    SearchView(search: onlineSearch, targetName: onlineTargetName)
                        .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: -8)))
                        .padding(.bottom, 26)
                }
                shelfGrid(metrics: metrics)
                    .padding(.top, 5)
                    .animation(ReaderMotion.disclosure(reduceMotion), value: sort)
                    .animation(ReaderMotion.navigation(reduceMotion), value: selection)
                    .animation(ready ? ReaderMotion.sidebar(reduceMotion) : nil, value: count)
                    .animation(ready ? ReaderMotion.sidebar(reduceMotion) : nil, value: sidebarInsets)
                if model.state.papers.isEmpty && collection == .all {
                    HStack(spacing: 14) {
                        Text("也可以拖入 PDF").foregroundStyle(ReaderTheme.muted)
                        Button("试读内置示例", action: openSample)
                            .disabled(model.isImporting)
                            .buttonStyle(.plain).foregroundStyle(ReaderTheme.accent)
                    }.font(.system(size: 12)).padding(.top, 22)
                } else if listing.entries.isEmpty {
                    let hasActiveFilters = quickFilter != .all || !selectedTags.isEmpty
                    let emptyText: String =
                        if hasActiveFilters {
                            "当前筛选条件下没有匹配的论文"
                        } else if collection == .favorites {
                            "还没有收藏论文"
                        } else if collection == .finished {
                            "还没有已读论文"
                        } else if selectedShelfID != nil {
                            "这个书架还没有论文"
                        } else {
                            "当前视图没有论文"
                        }
                    HStack(spacing: 12) {
                        Text(emptyText).foregroundStyle(ReaderTheme.muted)
                        if hasActiveFilters {
                            Button("清除筛选") {
                                quickFilter = .all
                                selectedTags.removeAll()
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(ReaderTheme.accent)
                        }
                    }
                    .font(.system(size: 12)).padding(.top, 22)
                }
            }.padding(.leading, inset + leadingInset).padding(.trailing, inset + trailingInset)
                .padding(.top, compact ? 22 : 30).padding(.bottom, 44)
                .animation(ReaderMotion.disclosure(reduceMotion), value: onlineSearch.isExpanded)
                .animation(ready ? ReaderMotion.sidebar(reduceMotion) : nil, value: compact)
                .animation(ready ? ReaderMotion.sidebar(reduceMotion) : nil, value: sidebarInsets)
        }
        .contentMargins(.trailing, trailingInset, for: .scrollIndicators)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: { width in
            guard width > 0 else { return }
            if !initialWidthMeasured {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    if shelfWidth == nil || abs((shelfWidth ?? 0) - width) > 0.5 {
                        shelfWidth = width
                    }
                    initialWidthMeasured = true
                }
                return
            }
            if shelfWidth == nil || abs((shelfWidth ?? 0) - width) > 0.5 {
                shelfWidth = width
            }
        }
        .onChange(of: count) { _, _ in
            if preview != nil { _ = dismissPreview() }
        }
        .allowsHitTesting(preview == nil)
        .accessibilityHidden(preview != nil)
        .overlay {
            if let preview, let paper = model.state.papers.first(where: { $0.id == preview.target.paperID }) {
                ShelfPaperPreview(
                    paper: paper, model: model, flight: preview.flight,
                    leadingInset: leadingInset, trailingInset: trailingInset,
                    isEditing: $previewIsEditing
                ) {
                    if self.preview?.flight == preview.flight, preview.flight.awaitingLift {
                        self.preview?.flight = preview.flight.lifted(at: .now)
                    }
                } dismiss: {
                    dismissPreview()
                } landed: {
                    if self.preview?.flight == preview.flight { self.preview = nil }
                } open: {
                    self.preview = nil
                    model.select(paper.id)
                }
                .id(paper.id)
                .transition(.identity)
            }
        }
        .background {
            ShelfPreviewKeys(
                hovered: { point in
                    guard !compactList else { return nil }
                    return listing.ids.first { locations.frames[$0]?.contains(point) == true } ?? locations.paperID
                        ?? (preview?.flight.returning == true ? preview?.target.paperID : nil)
                },
                press: { showPreview(.held($0)) }, release: releasePreview, dismiss: dismissPreview)
        }
        .coordinateSpace(.named(ShelfCoverFlight.coordinateSpace))
        .onChange(of: selection, initial: true) { previous, current in
            if onlineSearch.isExpanded { onlineSearch.open(shelfID: current.shelfID) }
            guard previous != current else { return }
            dismissSearchRequest += 1
            arrangement.end()
            preview = nil
            previewIsEditing = false
            selectedPaperIDs.removeAll()
        }
        .onChange(of: sort) { _, _ in arrangement.end() }
        .onChange(of: listing.ids) { _, ids in
            if let preview, !ids.contains(preview.target.paperID) {
                self.preview = nil
                previewIsEditing = false
            }
            if !selectedPaperIDs.isEmpty {
                selectedPaperIDs.formIntersection(ids)
            }
            if arrangement.sourceID != nil { arrangement.end() }
        }
        .onDisappear {
            arrangement.end()
            preview = nil
        }
        .onChange(of: onlineSearch.isExpanded) { _, expanded in if expanded { dismissSearchRequest += 1 } }
        .onChange(of: model.state.shelves, initial: true) { _, shelves in
            if let selectedShelfID, !shelves.contains(where: { $0.id == selectedShelfID }) {
                self.selectedShelfID = nil
            }
        }
        .overlay(alignment: .bottom) {
            if selectionMode {
                batchActionBar
                    .padding(.leading, leadingInset + 16)
                    .padding(.trailing, trailingInset + 16)
                    .padding(.bottom, 18)
                    .transition(reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .fileImporter(isPresented: $chooseEdition, allowedContentTypes: [.pdf]) { selection in
            guard let target = editionTarget else { return }
            editionTarget = nil
            switch selection {
            case .success(let url):
                Task {
                    do {
                        let id = try await model.importEdition(url, of: target)
                        model.select(id)
                    } catch is CancellationError { return } catch { model.message = error.localizedDescription }
                }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { model.message = error.localizedDescription }
            }
        }
        .sheet(isPresented: $showKnowledgeGraph) {
            let scopeTitle: String =
                if collection == .all, let shelfID = selectedShelfID,
                    let shelf = model.state.shelves.first(where: { $0.id == shelfID })
                {
                    shelf.name
                } else {
                    collection.title
                }
            ShelfKnowledgeGraphView(
                model: model, scopeTitle: scopeTitle, paperIDs: listing.ids,
                onOpenPaper: { model.select($0) })
        }
        .sheet(isPresented: $showBatchTagSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Text("为已选 \(selectedPaperIDs.count) 篇论文添加标签")
                    .font(ReaderTheme.editorial(19, weight: .medium))
                TextField("输入标签（多个用逗号分隔）", text: $batchTagInput)
                    .textFieldStyle(.plain).font(.body)
                    .padding(10)
                    .background(ReaderTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ReaderTheme.line))
                    .onSubmit(commitBatchTags)
                HStack {
                    Spacer()
                    Button("取消") { showBatchTagSheet = false }
                        .buttonStyle(.borderless).foregroundStyle(ReaderTheme.muted)
                    Button("添加", action: commitBatchTags)
                        .buttonStyle(.borderedProminent).tint(ReaderTheme.accent)
                        .disabled(batchTagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20).frame(width: 360)
            .background(ReaderTheme.canvas).foregroundStyle(ReaderTheme.ink)
        }
    }

    // The add tile occupies the first slot but is never a reorder destination.
    private var leadingCoverCount: Int { collection == .reading || collection == .finished ? 0 : 1 }

    @ViewBuilder private func shelfGrid(metrics: ShelfGridMetrics) -> some View {
        // Use a flat custom Layout for typical shelves so SwiftUI smoothly interpolates every cover's
        // frame when the sidebars slide open or closed; fall back to LazyVGrid for very large shelves.
        if compactList {
            LazyVStack(alignment: .leading, spacing: 0) {
                if leadingCoverCount != 0 {
                    Button("在线查找论文") { onlineSearch.open(shelfID: selection.shelfID) }.padding(.vertical, 8)
                }
                ForEach(listing.entries, id: \.element.id) { _, paper in
                    compactRow(paper).id(ScrollTarget.paper(paper.id))
                    Divider()
                }
            }
        } else if listing.entries.count <= 60 {
            ShelfBookGridLayout(
                columns: metrics.columns, spacing: metrics.spacing, rowSpacing: metrics.rowSpacing,
                cellWidth: metrics.cellWidth
            ) {
                shelfGridItems(metrics: metrics)
            }
        } else {
            let gridColumns = Array(
                repeating: GridItem(
                    .fixed(metrics.cellWidth), spacing: metrics.spacing, alignment: .top),
                count: metrics.columns)
            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: metrics.rowSpacing) {
                shelfGridItems(metrics: metrics)
            }
        }
    }

    private func compactRow(_ paper: Paper) -> some View {
        let metadata = paper.bibliographic
        let detail = [
            metadata?.authors.prefix(3).joined(separator: "、"), metadata?.year.map { String($0) },
            "\(paper.pageCount) 页",
        ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return Button {
            if selectionMode { togglePaperSelection(paper.id) } else { model.select(paper.id) }
        } label: {
            HStack(spacing: 10) {
                if selectionMode {
                    Image(systemName: selectedPaperIDs.contains(paper.id) ? "checkmark.circle.fill" : "circle")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(paper.displayTitle).font(.body.weight(.medium)).lineLimit(2)
                    Text(paper.editionGroupID == nil ? detail : "已关联版本 · " + detail).font(.caption).foregroundStyle(
                        ReaderTheme.muted
                    ).lineLimit(1)
                }
                Spacer()
                if !selectionMode { Image(systemName: "chevron.right").foregroundStyle(ReaderTheme.muted) }
            }.padding(.vertical, 9).padding(.horizontal, 6).contentShape(Rectangle())
                .background(searchReveal?.paperID == paper.id ? ReaderTheme.accent.opacity(0.12) : Color.clear)
        }.buttonStyle(.plain)
            .readerContextMenu(paper.displayTitle + "的版本", items: editionActions(for: paper), width: 220)
    }

    private func editionActions(for paper: Paper) -> [ReaderMenuItem] {
        var items: [ReaderMenuItem] = [
            .action("导入其他版本…", icon: .paper) {
                editionTarget = paper.id
                chooseEdition = true
            }
        ]
        if paper.editionGroupID != nil {
            let others = model.state.relatedEditions(of: paper)
            for edition in others {
                items.append(.action("打开 " + edition.displayTitle) { model.select(edition.id) })
            }
            items.append(.divider)
            items.append(.action("解除此版本关联") { Task { await model.detachEdition(paper) } })
        }
        return items
    }

    @ViewBuilder private func shelfGridItems(metrics: ShelfGridMetrics) -> some View {
        if leadingCoverCount != 0 {
            AddPaperCover { onlineSearch.open(shelfID: selection.shelfID) }
        }
        ForEach(listing.entries, id: \.element.id) { index, paper in
            bookshelfItem(
                paper, index: index, columns: metrics.columns,
                width: metrics.cellWidth, spacing: metrics.spacing, rowSpacing: metrics.rowSpacing
            )
            .id(ScrollTarget.paper(paper.id))
            .transition(
                reduceMotion
                    ? .identity
                    : ShelfBookArrival.transition(position: index + leadingCoverCount, columns: metrics.columns))
        }
    }

    private func bookshelfItem(
        _ paper: Paper, index: Int, columns: Int, width: CGFloat, spacing: CGFloat, rowSpacing: CGFloat
    ) -> some View {
        let destination = index + arrangement.offset(for: paper.id)
        let from = index + leadingCoverCount
        let to = destination + leadingCoverCount
        let offset = CGSize(
            width: CGFloat(to % columns - from % columns) * (width + spacing),
            height: CGFloat(to / columns - from / columns) * (width / 0.70 + 45 + rowSpacing))
        return BookshelfItem(
            model: model, paper: paper,
            coverWidth: width,
            recordFrame: { locations.frames[paper.id] = $0 },
            searchLocated: searchReveal?.paperID == paper.id,
            previewed: preview?.target.paperID == paper.id && preview?.flight.awaitingLift == false,
            showPreview: { showPreview($0) }, releasePreview: releasePreview,
            hoverCover: { locations.update(paper.id, inside: $0) }, lifted: arrangement.sourceID == paper.id,
            arrangementOffset: offset,
            beginDrag: {
                arrangement.begin(
                    paper.id, visible: listing.ids, firstFinishedIndex: listing.firstFinishedIndex,
                    unfinishedFirst: collection == .all)
            },
            endDrag: { arrangement.end() },
            acceptsDrop: { arrangement.accepts($0, at: paper.id) },
            hoverDrop: { arrangement.hover($0, at: paper.id) },
            receiveDrop: { id in
                guard arrangement.accepts(id, at: paper.id), arrangement.reserveDrop() else { return false }
                Task { await arrangement.commit(model: model) }
                return true
            },
            moveEarlier: orderAction(at: index, delta: -1),
            moveLater: orderAction(at: index, delta: 1),
            selectionMode: selectionMode,
            isSelected: selectedPaperIDs.contains(paper.id),
            toggleSelect: { togglePaperSelection(paper.id) }, editionOptions: { editionActions(for: paper) }
        )
        .animation(ReaderMotion.disclosure(reduceMotion), value: arrangement.destinationIndex)
        .animation(ReaderMotion.feedback(reduceMotion), value: arrangement.sourceID)
    }

    private func orderAction(at index: Int, delta: Int) -> (() -> Void)? {
        let ids = listing.ids
        let destination = index + delta
        guard !arrangement.committing, ids.indices.contains(destination) else { return nil }
        if let boundary = listing.firstFinishedIndex, (index < boundary) != (destination < boundary) { return nil }
        return {
            var reordered = ids
            reordered.swapAt(index, destination)
            Task { await model.arrangePapers(original: ids, reordered: reordered, unfinishedFirst: collection == .all) }
        }
    }

    private var onlineTargetName: String {
        guard let id = onlineSearch.targetShelfID else { return "未分类论文" }
        return model.state.shelves.first { $0.id == id }?.name ?? "原书架已删除"
    }

    @ViewBuilder private func header(compact: Bool) -> some View {
        if compact {
            VStack(alignment: .leading, spacing: 18) {
                heading
                LibrarySearchField()
            }
        } else {
            HStack(alignment: .center, spacing: 16) {
                heading
                Spacer(minLength: 12)
                LibrarySearchField().frame(minWidth: 160, idealWidth: 220, maxWidth: 250)
            }
        }
    }

    private var heading: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(collection.title).font(ReaderTheme.editorial(36))
                .contentTransition(reduceMotion ? .identity : .opacity)
                .foregroundStyle(ReaderTheme.ink).accessibilityAddTraits(.isHeader)
            Text(
                "\(collection == .all ? model.state.papers.count : listing.entries.count) 篇"
            ).font(.callout).foregroundStyle(ReaderTheme.muted)
        }
    }

    private func continueReading(_ paper: Paper) -> some View {
        Button {
            model.select(paper.id)
        } label: {
            HStack(spacing: 16) {
                BookCoverView(paper: paper).frame(width: 34)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("继续阅读").font(.caption.weight(.semibold)).foregroundStyle(ReaderTheme.accent)
                        if let position = model.workspace(for: paper.id).position {
                            Text(positionLabel(position, in: paper)).font(.caption).foregroundStyle(ReaderTheme.muted)
                        }
                    }
                    Text(paper.displayTitle).font(ReaderTheme.editorial(20, weight: .medium))
                        .foregroundStyle(ReaderTheme.ink).lineLimit(2).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                ReaderIcon(.openNote, size: 18)
                    .foregroundStyle(ReaderTheme.accent).frame(width: 34, height: 34)
            }.padding(.horizontal, 16).padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ReaderTheme.surface, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(ReaderTheme.line) }
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }.readerIconButtonStyle(.plain).accessibilityLabel("继续阅读 \(paper.displayTitle)")
    }

    private func positionLabel(_ position: ReaderPosition, in paper: Paper) -> String {
        let isSection =
            paper.htmlReading?.sections.contains { $0.id.uuidString == position.pageKey } == true
            || paper.retainedReadings?.contains { version in
                version.html?.sections.contains { $0.id.uuidString == position.pageKey } == true
            } == true
        return "\(readingModeTitle(position.mode)) · 第 \(position.pageIndex + 1) \(isSection ? "段" : "页")"
    }

    private var shouldShowFilterBar: Bool {
        !model.state.papers.isEmpty
            && (quickFilter != .all || !selectedTags.isEmpty || !listing.allTags.isEmpty || selectionMode)
    }

    @ViewBuilder private var knowledgeGraphButton: some View {
        if listing.entries.count >= 2 {
            Button {
                showKnowledgeGraph = true
            } label: {
                Label("脉络", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ReaderTheme.muted)
            }
            .buttonStyle(.plain)
            .help("按年份查看当前范围的跨论文关联脉络")
        }
    }

    private var layoutButton: some View {
        Button {
            compactList.toggle()
        } label: {
            Image(systemName: compactList ? "square.grid.2x2" : "list.bullet")
                .frame(width: 26, height: 26)
        }.buttonStyle(.plain)
            .help(compactList ? "切换为封面" : "切换为列表")
            .accessibilityLabel(compactList ? "切换为封面" : "切换为列表")
    }

    private var batchSelectButton: some View {
        Button {
            withAnimation(ReaderMotion.feedback(reduceMotion)) {
                selectionMode.toggle()
                if !selectionMode { selectedPaperIDs.removeAll() }
            }
        } label: {
            Text(selectionMode ? "完成" : "多选")
                .font(.caption.weight(.medium))
                .foregroundStyle(selectionMode ? ReaderTheme.accent : ReaderTheme.muted)
        }
        .buttonStyle(.plain)
        .help(selectionMode ? "退出多选模式" : "批量选择论文")
    }

    private var smartFilterBar: some View {
        let allTags = listing.allTags
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(LibraryQuickFilter.allCases) { filter in
                    let active = quickFilter == filter
                    Button {
                        withAnimation(ReaderMotion.feedback(reduceMotion)) { quickFilter = filter }
                    } label: {
                        Text(filter.title)
                            .font(.caption.weight(active ? .semibold : .regular))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(
                                active ? ReaderTheme.accent.opacity(0.14) : ReaderTheme.elevated.opacity(0.7),
                                in: Capsule()
                            )
                            .foregroundStyle(active ? ReaderTheme.accent : ReaderTheme.muted)
                    }
                    .buttonStyle(.plain)
                }
                if !allTags.isEmpty {
                    Divider().frame(height: 14).padding(.horizontal, 2)
                    ForEach(allTags, id: \.self) { tag in
                        let active = selectedTags.contains(tag)
                        Button {
                            withAnimation(ReaderMotion.feedback(reduceMotion)) {
                                if active { selectedTags.remove(tag) } else { selectedTags.insert(tag) }
                            }
                        } label: {
                            Text("#\(tag)")
                                .font(.caption.weight(active ? .semibold : .regular))
                                .padding(.horizontal, 9).padding(.vertical, 5)
                                .background(
                                    active ? ReaderTheme.accent.opacity(0.16) : ReaderTheme.elevated.opacity(0.5),
                                    in: Capsule()
                                )
                                .foregroundStyle(active ? ReaderTheme.accent : ReaderTheme.ink.opacity(0.8))
                        }
                        .buttonStyle(.plain)
                    }
                }
                if quickFilter != .all || !selectedTags.isEmpty {
                    Button("清除筛选") {
                        withAnimation(ReaderMotion.feedback(reduceMotion)) {
                            quickFilter = .all
                            selectedTags.removeAll()
                        }
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(ReaderTheme.accent)
                    .padding(.leading, 4)
                }
            }
        }
    }

    private var batchActionBar: some View {
        let visibleIDs = Set(listing.ids)
        let chosen = model.state.papers.filter { visibleIDs.contains($0.id) && selectedPaperIDs.contains($0.id) }
        let allSelected = !visibleIDs.isEmpty && visibleIDs.isSubset(of: selectedPaperIDs)
        return HStack(spacing: 12) {
            Text("已选 \(chosen.count) 篇")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ReaderTheme.ink)
            Button(allSelected ? "取消全选" : "全选") {
                if allSelected {
                    selectedPaperIDs.removeAll()
                } else {
                    selectedPaperIDs = visibleIDs
                }
            }
            .font(.caption).buttonStyle(.plain).foregroundStyle(ReaderTheme.accent)

            Divider().frame(height: 14)

            Menu("移动书架") {
                Button("未分类论文") { runBatchMove(to: nil) }
                ForEach(model.state.shelves) { shelf in
                    Button(shelf.name) { runBatchMove(to: shelf.id) }
                }
            }
            .font(.caption)
            .disabled(chosen.isEmpty || batchBusy)

            Button("加标签") {
                batchTagInput = ""
                showBatchTagSheet = true
            }
            .font(.caption).buttonStyle(.plain).foregroundStyle(ReaderTheme.ink)
            .disabled(chosen.isEmpty || batchBusy)

            if chosen.count >= 2 {
                Button("关联版本") {
                    let ids = Set(chosen.map(\.id))
                    batchBusy = true
                    Task {
                        if await model.linkEditions(ids) {
                            selectedPaperIDs.removeAll()
                            selectionMode = false
                        }
                        batchBusy = false
                    }
                }.font(.caption).buttonStyle(.plain).disabled(batchBusy)
                    .help("将所选论文标为同一作品的不同版本，保留各自原件与批注")
            }
            Button("自动补全") {
                let ids = chosen.map(\.id)
                batchBusy = true
                Task {
                    _ = await model.enrichBibliographicMetadata(for: ids)
                    batchBusy = false
                }
            }
            .font(.caption).buttonStyle(.plain).foregroundStyle(ReaderTheme.ink)
            .disabled(chosen.isEmpty || batchBusy)

            Menu("复制引用") {
                Button("复制 BibTeX") {
                    model.copyBibTeX(for: chosen)
                }
                .font(.caption).buttonStyle(.plain).foregroundStyle(ReaderTheme.ink)
                .disabled(chosen.isEmpty)

                Button("复制 CSL-JSON") {
                    if let data = try? model.exportCSLJSON(papers: chosen),
                        let json = String(data: data, encoding: .utf8)
                    {
                        ReaderClipboard.copy(json)
                        model.status = "已复制 \(chosen.count) 篇论文的 CSL-JSON"
                    }
                }
                .font(.caption).buttonStyle(.plain).foregroundStyle(ReaderTheme.muted)
                .disabled(chosen.isEmpty)

            }.font(.caption).disabled(chosen.isEmpty || batchBusy)
            Spacer(minLength: 4)
            if batchBusy { ProgressView().controlSize(.mini) }
            Button("完成") {
                withAnimation(ReaderMotion.feedback(reduceMotion)) {
                    selectionMode = false
                    selectedPaperIDs.removeAll()
                }
            }
            .font(.caption.weight(.semibold)).buttonStyle(.plain).foregroundStyle(ReaderTheme.accent)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(ReaderTheme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(ReaderTheme.line))
        .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
    }

    private func togglePaperSelection(_ id: UUID) {
        if selectedPaperIDs.contains(id) {
            selectedPaperIDs.remove(id)
        } else {
            selectedPaperIDs.insert(id)
        }
    }

    private func runBatchMove(to shelfID: UUID?) {
        let ids = Array(selectedPaperIDs)
        guard !ids.isEmpty else { return }
        batchBusy = true
        Task {
            _ = await model.movePapers(ids, to: shelfID)
            batchBusy = false
            selectedPaperIDs.removeAll()
        }
    }

    private func commitBatchTags() {
        let tags =
            batchTagInput
            .components(separatedBy: CharacterSet(charactersIn: ",，;；"))
            .compactMap(LibraryState.normalizedTag)
        let ids = Array(selectedPaperIDs)
        showBatchTagSheet = false
        guard !tags.isEmpty, !ids.isEmpty else { return }
        Task { _ = await model.addTags(tags, to: ids) }
    }

    private var sortMenu: some View {
        ReaderPopupMenu(
            "排序，" + sort.title,
            items: LibrarySort.allCases.map { item in
                .action(item.title, selected: item == sort) {
                    Task { await model.selectLibrarySort(item) }
                }
            }
        ) {
            Label(sort.title, systemImage: "arrow.up.arrow.down").labelStyle(ReaderSymbolLabelStyle()).font(.caption)
        }.fixedSize().foregroundStyle(ReaderTheme.muted)
    }
}

func readingModeTitle(_ mode: String) -> String {
    switch mode {
    case "original": "原文"
    case "translated": "双语"
    default: "重排"
    }
}

private struct ShelfGridMetrics: Equatable {
    let compact: Bool
    let inset: CGFloat
    let spacing: CGFloat
    let rowSpacing: CGFloat
    let columns: Int
    let cellWidth: CGFloat

    static func compute(width: CGFloat) -> Self {
        let compact = width < 500
        let inset: CGFloat = width < 500 ? 20 : (width < 700 ? 28 : 40)
        let spacing: CGFloat = compact ? 20 : (width < 700 ? 24 : 28)
        let rowSpacing: CGFloat = compact ? 24 : 30
        let available = max(144, width - inset * 2)
        let columns = max(1, Int((available + spacing) / (170 + spacing)))
        let rawCell = (available - CGFloat(columns - 1) * spacing) / CGFloat(columns)
        let cellWidth = min(210, max(144, rawCell))
        return Self(
            compact: compact, inset: inset, spacing: spacing, rowSpacing: rowSpacing,
            columns: columns, cellWidth: cellWidth)
    }
}

/// Flat grid layout that lets SwiftUI smoothly interpolate every cover's position when columns change.
private struct ShelfBookGridLayout: Layout {
    let columns: Int
    let spacing: CGFloat
    let rowSpacing: CGFloat
    let cellWidth: CGFloat

    struct Cache {
        var measuredWidth: CGFloat = -1
        var heights: [CGFloat] = []
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        if cache.heights.count != subviews.count { cache.measuredWidth = -1 }
    }

    private func ensureMeasured(_ cache: inout Cache, subviews: Subviews) {
        guard cache.heights.count != subviews.count || abs(cache.measuredWidth - cellWidth) > 0.01 else { return }
        let itemProposal = ProposedViewSize(width: cellWidth, height: nil)
        cache.heights = subviews.map { $0.sizeThatFits(itemProposal).height }
        cache.measuredWidth = cellWidth
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width =
            proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? CGFloat(columns) * cellWidth + CGFloat(max(0, columns - 1)) * spacing
        guard !subviews.isEmpty else { return CGSize(width: width, height: 0) }
        ensureMeasured(&cache, subviews: subviews)
        let safeColumns = max(1, columns)
        var totalHeight: CGFloat = 0
        var rowHeight: CGFloat = 0
        for (index, height) in cache.heights.enumerated() {
            rowHeight = max(rowHeight, height)
            let isRowEnd = (index % safeColumns) == (safeColumns - 1) || index == cache.heights.count - 1
            if isRowEnd {
                totalHeight += rowHeight
                if index != cache.heights.count - 1 { totalHeight += rowSpacing }
                rowHeight = 0
            }
        }
        return CGSize(width: width, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard !subviews.isEmpty else { return }
        ensureMeasured(&cache, subviews: subviews)
        let safeColumns = max(1, columns)
        var y = bounds.minY
        var index = 0
        while index < subviews.count {
            let rowEnd = min(index + safeColumns, subviews.count)
            var rowHeight: CGFloat = 0
            for i in index..<rowEnd {
                rowHeight = max(rowHeight, cache.heights[i])
            }
            for offset in 0..<(rowEnd - index) {
                let x = bounds.minX + CGFloat(offset) * (cellWidth + spacing)
                let height = cache.heights[index + offset]
                subviews[index + offset].place(
                    at: CGPoint(x: x, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: cellWidth, height: height))
            }
            y += rowHeight + rowSpacing
            index = rowEnd
        }
    }
}
