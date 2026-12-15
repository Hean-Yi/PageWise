import AppKit
import PaperReaderKit
import SwiftUI

private struct SearchInput {
    let query: Binding<String>
    let focus: FocusState<Bool>.Binding
    let step: @MainActor (Int) -> KeyPress.Result
    let submit: @MainActor () -> KeyPress.Result
    let dismiss: @MainActor () -> Void
}

extension EnvironmentValues {
    @Entry fileprivate var librarySearchInput: SearchInput?
}

private struct SearchFieldAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct LibrarySearchField: View {
    @Environment(\.librarySearchInput) private var input
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let input {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(ReaderTheme.muted)
                TextField("搜标题、正文和笔记", text: input.query)
                    .textFieldStyle(.plain).focused(input.focus).submitLabel(.search)
                    .accessibilityLabel("搜索书库").accessibilityIdentifier("library-search-field")
                    .onSubmit { _ = input.submit() }
                    .onKeyPress(keys: [.upArrow, .downArrow, .return, .escape], phases: [.down, .repeat]) { key in
                        guard key.modifiers.intersection([.shift, .option, .command, .control]).isEmpty else {
                            return .ignored
                        }
                        if let editor = NSApplication.shared.keyWindow?.firstResponder as? NSTextInputClient,
                            editor.hasMarkedText()
                        {
                            return .ignored
                        }
                        if key.key == .escape {
                            input.dismiss()
                            return .handled
                        }
                        if key.key == .return { return input.submit() }
                        return input.step(key.key == .downArrow ? 1 : -1)
                    }
                if !input.query.wrappedValue.isEmpty {
                    Button {
                        input.query.wrappedValue = ""
                        input.focus.wrappedValue = true
                    } label: {
                        ReaderIcon(.close, size: 13).readerIconTarget(macOS: 22)
                    }
                    .readerPlainButton(cornerRadius: 6).foregroundStyle(ReaderTheme.muted)
                    .help("清除搜索").accessibilityLabel("清除搜索")
                } else {
                    Text("⌘ F").font(.system(size: 10)).foregroundStyle(ReaderTheme.muted)
                        .accessibilityHidden(true)
                }
            }
            .font(.callout).padding(.horizontal, 12).frame(minHeight: 36)
            .readerGlassSurface(in: RoundedRectangle(cornerRadius: 10), bordered: true)
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(ReaderTheme.accent.opacity(input.focus.wrappedValue ? 1 : 0))
                    .animation(ReaderMotion.feedback(reduceMotion), value: input.focus.wrappedValue)
                    .allowsHitTesting(false)
            }
            .anchorPreference(key: SearchFieldAnchor.self, value: .bounds) { $0 }
        }
    }
}

extension View {
    func librarySearchSuggestions(
        state: LibraryState, model: ReaderModel? = nil, findRequest: Int, dismissRequest: Int = 0,
        onSelect: @escaping (UUID) -> Void, onOpenEvidence: ((Evidence) -> Void)? = nil
    ) -> some View {
        modifier(
            LibrarySearchSuggestions(
                state: state, model: model,
                titles: state.papers.map { LibraryTitleIndex.Document($0, tags: state.tags(for: $0.id)) },
                findRequest: findRequest, dismissRequest: dismissRequest,
                onSelect: onSelect, onOpenEvidence: onOpenEvidence))
    }
}

enum LibrarySearchTarget: Hashable {
    case title(UUID)
    case evidence(String)

    static func move(_ selection: Self?, delta: Int, in options: [Self]) -> Self? {
        guard !options.isEmpty else { return nil }
        let index = selection.flatMap { options.firstIndex(of: $0) } ?? 0
        return options[min(max(0, index + delta), options.count - 1)]
    }
}

/// Preserve the complete evidence for navigation and feedback. Only the row uses the short preview.
struct LibraryEvidenceRow: Identifiable {
    let evidence: Evidence
    let preview: String
    private let rank: Int
    var id: String { evidence.id }

    @MainActor static func ranked(_ hits: [Evidence], query: String) -> [Self] {
        let term = query.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var seen: Set<String> = []
        let rows = hits.map { hit in
            let text = hit.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let exact = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
            let match = exact ?? SearchTermMatches.ranges(in: text, query: term).first
            let preview =
                match.map { PaperTextSearch.excerpt(text, around: $0, leading: 22, length: 90) }
                ?? (hit.readingNoteID == nil ? ReadingNoteSummary.excerpt(text) : ReadingNoteSummary.text(hit.text))
            let rank = exact != nil ? 0 : (match != nil || hit.matchedLexical == true ? 1 : 2)
            return Self(evidence: hit, preview: preview, rank: rank)
        }
        return Array(rows.sorted { $0.rank < $1.rank }.filter { seen.insert($0.id).inserted }.prefix(6))
    }
}

private struct LibrarySearchSuggestions: ViewModifier {
    struct Request: Equatable {
        let query: String
        let titles: [LibraryTitleIndex.Document]
    }

    let state: LibraryState
    let model: ReaderModel?
    let titles: [LibraryTitleIndex.Document]
    let findRequest: Int
    let dismissRequest: Int
    let onSelect: (UUID) -> Void
    let onOpenEvidence: ((Evidence) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 64
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var selection: LibrarySearchTarget?
    @State private var searchingContent = false
    @State private var incomplete = false
    @State private var keyboardScrollTarget: LibrarySearchTarget?
    @State private var index = LibraryTitleIndex()
    @State private var resultRequest: Request?
    @State private var results: [LibraryTitleIndex.Match] = []
    @State private var deepHits: [LibraryEvidenceRow] = []
    @State private var submitWhenReady = false

    func body(content: Content) -> some View {
        let showing = focused && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let request = showing ? Request(query: query, titles: titles) : nil
        let ready = request != nil && resultRequest == request
        let matches = ready ? results : []
        let options = matches.map { LibrarySearchTarget.title($0.id) } + deepHits.map { .evidence($0.id) }
        let active = LibrarySearchTarget.move(selection, delta: 0, in: options)
        content
            .environment(
                \.librarySearchInput,
                SearchInput(
                    query: Binding(
                        get: { query },
                        set: {
                            guard query != $0 else { return }
                            submitWhenReady = false
                            deepHits = []
                            query = $0
                            selection = nil
                            keyboardScrollTarget = nil
                        }), focus: $focused,
                    step: { delta in
                        guard ready, let next = LibrarySearchTarget.move(selection, delta: delta, in: options) else {
                            return .ignored
                        }
                        selection = next
                        keyboardScrollTarget = next
                        return .handled
                    },
                    submit: {
                        guard showing else { return .ignored }
                        guard ready, active != nil || !searchingContent else {
                            submitWhenReady = true
                            return .handled
                        }
                        guard let active else { return .handled }
                        activate(active)
                        return .handled
                    }, dismiss: dismiss
                )
            )
            .overlayPreferenceValue(SearchFieldAnchor.self) { anchor in
                if ready, let anchor {
                    GeometryReader { proxy in
                        panel(in: proxy.size, field: proxy[anchor], matches: matches, current: active)
                    }
                    .transition(.opacity)
                }
            }
            .animation(ReaderMotion.feedback(reduceMotion), value: showing)
            .task(id: request) {
                deepHits = []
                searchingContent = false
                incomplete = false
                resultRequest = nil
                guard let request, let updated = try? await index.search(request.query, in: request.titles),
                    !Task.isCancelled, focused, query == request.query
                else { return }
                results = updated
                resultRequest = request
                if submitWhenReady, let paper = updated.first {
                    choose(paper.id)
                    return
                }
                if let model, onOpenEvidence != nil {
                    searchingContent = true
                    let papers = model.searchablePapers
                    let activeShelf = model.activeShelfID
                    let lexW = model.implicitFeedbackProfile.lexicalWeightMultiplier(shelfID: activeShelf)
                    let semW = model.implicitFeedbackProfile.semanticWeightMultiplier(shelfID: activeShelf)
                    async let passageHits = try? model.paperSearchIndex.search(
                        request.query, papers: papers, limit: 4, lexicalWeight: lexW, semanticWeight: semW)
                    async let noteHits = try? model.readingNoteEvidence(
                        query: request.query, limit: 4)
                    let (passageResults, noteResults) = await (passageHits, noteHits)
                    guard !Task.isCancelled, focused, query == request.query else { return }
                    searchingContent = false
                    incomplete = passageResults == nil || noteResults == nil
                    let passages = (passageResults ?? []).map { hit in
                        Evidence(
                            id: "passage-\(hit.paperID)-\(hit.blockID?.uuidString ?? String(hit.sourcePage ?? 0))",
                            title: hit.title, text: hit.excerpt, paperID: hit.paperID,
                            blockID: hit.blockID, sourcePage: hit.sourcePage.map { $0 - 1 },
                            matchedLexical: hit.matchedLexical, matchedSemantic: hit.matchedSemantic)
                    }
                    let notes = noteResults ?? []
                    let titleIDs = Set(updated.map(\.id))
                    let filteredPassages = passages.filter { hit in
                        hit.sourcePage != nil || !titleIDs.contains(hit.paperID ?? UUID())
                    }
                    deepHits = LibraryEvidenceRow.ranked(notes + filteredPassages, query: request.query)
                    if submitWhenReady, let hit = deepHits.first { activate(.evidence(hit.id)) }
                }
                submitWhenReady = false
            }
            .onChange(of: findRequest) { _, _ in focused = true }
            .onChange(of: dismissRequest) { _, _ in dismiss() }
    }

    @ViewBuilder private func panel(
        in size: CGSize, field: CGRect, matches: [LibraryTitleIndex.Match], current: LibrarySearchTarget?
    )
        -> some View
    {
        let bounds = CGRect(origin: .zero, size: size)
        let gap: CGFloat = 6
        let below = size.height - field.maxY - gap
        let above = field.minY - gap
        let placeBelow = below >= rowHeight * 2 || below >= above
        let totalRows = matches.count + deepHits.count
        let height = min(max(0, placeBelow ? below : above), min(6.5, CGFloat(max(totalRows, 1))) * rowHeight + 8)
        let width = min(max(0, size.width - 16), max(field.width, 356))
        if field.intersects(bounds), height > 0 {
            let backdrop = Path { path in
                path.addRect(bounds)
                path.addRect(field.intersection(bounds))
            }
            backdrop.fill(.clear, style: FillStyle(eoFill: true))
                .contentShape(backdrop, eoFill: true).onTapGesture(perform: dismiss)
                .accessibilityHidden(true)
            Group {
                if matches.isEmpty && deepHits.isEmpty {
                    Label(
                        searchingContent ? "正在检索正文和笔记…" : incomplete ? "部分检索失败，请重试" : "没有匹配的论文或笔记",
                        systemImage: "magnifyingglass"
                    )
                    .font(.callout).foregroundStyle(ReaderTheme.muted)
                } else {
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(matches) { paper in
                                    row(paper, selected: current == .title(paper.id))
                                        .frame(height: rowHeight).id(LibrarySearchTarget.title(paper.id))
                                }
                                if !deepHits.isEmpty {
                                    if !matches.isEmpty { Divider().padding(.vertical, 4) }
                                    ForEach(deepHits) { hit in
                                        evidenceRow(hit, selected: current == .evidence(hit.id)).frame(
                                            height: rowHeight
                                        ).id(LibrarySearchTarget.evidence(hit.id))
                                    }
                                }
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .onChange(of: keyboardScrollTarget) { _, id in
                            if let id { scroll.scrollTo(id) }
                        }
                        .onChange(of: query, initial: true) { _, _ in
                            if let first = matches.first {
                                scroll.scrollTo(LibrarySearchTarget.title(first.id), anchor: .top)
                            }
                        }
                    }.padding(4)
                }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .readerGlassSurface(in: RoundedRectangle(cornerRadius: 12), bordered: true)
            .accessibilityElement(children: .contain).accessibilityLabel("书库搜索结果")
            .position(
                x: min(max(field.maxX - width, 8), size.width - width - 8) + width / 2,
                y: placeBelow ? field.maxY + gap + height / 2 : field.minY - gap - height / 2)
        }
    }

    private func row(_ paper: LibraryTitleIndex.Match, selected: Bool) -> some View {
        let shelf = state.shelfID(for: paper.id).flatMap { id in state.shelves.first { $0.id == id }?.name } ?? "未分类论文"
        let title = paper.displayTitle
        return Button {
            choose(paper.id)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                SearchMatchText(title, matches: titleMatches(in: title))
                    .font(.callout.weight(.medium)).foregroundStyle(ReaderTheme.ink)
                    .lineLimit(2).multilineTextAlignment(.leading)
                Label {
                    Text(shelf)
                } icon: {
                    ReaderIcon(.library, size: 13)
                }
                .font(.caption).foregroundStyle(ReaderTheme.muted).lineLimit(1)
            }
            .padding(.horizontal, 10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(selected ? ReaderTheme.elevated : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .readerIconButtonStyle(.plain).focusable(false)
        .onHover { inside in
            if inside {
                selection = .title(paper.id)
                keyboardScrollTarget = nil
            }
        }
        .accessibilityLabel("\(title)，\(shelf)").accessibilityHint("在书架定位")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("library-search-result-\(paper.id)")
    }

    private func evidenceRow(_ row: LibraryEvidenceRow, selected: Bool) -> some View {
        let hit = row.evidence
        let isNote = hit.readingNoteID != nil
        let badge = isNote ? "阅读笔记" : (hit.sourcePage.map { "原文第 \($0 + 1) 页" } ?? "正文段落")
        return Button {
            dismiss()
            onOpenEvidence?(hit)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(badge).font(.caption2.weight(.semibold)).foregroundStyle(ReaderTheme.accent)
                    Text(hit.displayTitle).font(.caption).foregroundStyle(ReaderTheme.muted).lineLimit(1)
                }
                Text(row.preview)
                    .font(.callout).foregroundStyle(ReaderTheme.ink).lineLimit(2).multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(selected ? ReaderTheme.elevated : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .readerIconButtonStyle(.plain).focusable(false)
        .onHover {
            if $0 {
                selection = .evidence(hit.id)
                keyboardScrollTarget = nil
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(isNote ? "打开笔记" : "定位原文")
    }

    private func titleMatches(in title: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        for term in Set(PaperTitle.display(query).split(whereSeparator: \.isWhitespace)) {
            var remainder = title[...]
            while let range = remainder.localizedStandardRange(of: term), !range.isEmpty {
                ranges.append(range)
                remainder = remainder[range.upperBound...]
            }
        }
        return ranges
    }

    private func choose(_ id: UUID) {
        dismiss()
        onSelect(id)
    }

    private func activate(_ target: LibrarySearchTarget) {
        switch target {
        case .title(let id): choose(id)
        case .evidence(let id):
            guard let hit = deepHits.first(where: { $0.id == id })?.evidence else { return }
            dismiss()
            onOpenEvidence?(hit)
        }
    }

    private func dismiss() {
        submitWhenReady = false
        deepHits = []
        query = ""
        selection = nil
        keyboardScrollTarget = nil
        focused = false
    }
}
