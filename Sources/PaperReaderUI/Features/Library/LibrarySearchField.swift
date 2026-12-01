import PaperReaderKit
import SwiftUI

#if os(macOS)
    import AppKit
#endif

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
                TextField("搜索书库", text: input.query)
                    .textFieldStyle(.plain).focused(input.focus).submitLabel(.search)
                    .accessibilityLabel("搜索书库").accessibilityIdentifier("library-search-field")
                    .onSubmit { _ = input.submit() }
                    .onKeyPress(keys: [.upArrow, .downArrow, .return, .escape], phases: [.down, .repeat]) { key in
                        guard key.modifiers.intersection([.shift, .option, .command, .control]).isEmpty else {
                            return .ignored
                        }
                        #if os(macOS)
                            if let editor = NSApplication.shared.keyWindow?.firstResponder as? NSTextInputClient,
                                editor.hasMarkedText()
                            {
                                return .ignored
                            }
                        #endif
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
                    #if os(macOS)
                        Text("⌘ F").font(.system(size: 10)).foregroundStyle(ReaderTheme.muted)
                            .accessibilityHidden(true)
                    #endif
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
    @State private var selection: UUID?
    @State private var keyboardScrollTarget: UUID?
    @State private var index = LibraryTitleIndex()
    @State private var resultRequest: Request?
    @State private var results: [LibraryTitleIndex.Match] = []
    @State private var deepHits: [Evidence] = []
    @State private var submitWhenReady = false

    func body(content: Content) -> some View {
        let showing = focused && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let request = showing ? Request(query: query, titles: titles) : nil
        let ready = request != nil && resultRequest == request
        let matches = ready ? results : []
        content
            .environment(
                \.librarySearchInput,
                SearchInput(
                    query: Binding(
                        get: { query },
                        set: {
                            guard query != $0 else { return }
                            submitWhenReady = false
                            query = $0
                            selection = nil
                            keyboardScrollTarget = nil
                        }), focus: $focused,
                    step: { delta in
                        guard !matches.isEmpty else { return .ignored }
                        let index = selection.flatMap { id in matches.firstIndex { $0.id == id } } ?? 0
                        let next = matches[min(max(index + delta, 0), matches.count - 1)].id
                        selection = next
                        keyboardScrollTarget = next
                        return .handled
                    },
                    submit: {
                        guard showing else { return .ignored }
                        guard ready else {
                            submitWhenReady = true
                            return .handled
                        }
                        guard let id = activeID(in: matches) else { return .ignored }
                        choose(id)
                        return .handled
                    }, dismiss: dismiss
                )
            )
            .overlayPreferenceValue(SearchFieldAnchor.self) { anchor in
                if ready, let anchor {
                    GeometryReader { proxy in
                        panel(in: proxy.size, field: proxy[anchor], matches: matches, current: activeID(in: matches))
                    }
                    .transition(.opacity)
                }
            }
            .animation(ReaderMotion.feedback(reduceMotion), value: showing)
            .task(id: request) {
                guard let request, let updated = try? await index.search(request.query, in: request.titles),
                    !Task.isCancelled, focused, query == request.query
                else { return }
                results = updated
                resultRequest = request
                if submitWhenReady {
                    submitWhenReady = false
                    if let id = activeID(in: updated) { choose(id) }
                }
                if let model, onOpenEvidence != nil {
                    let papers = state.papers.filter { !model.pendingImportIDs.contains($0.id) }
                    let activeShelf = model.activeShelfID
                    let lexW = model.implicitFeedbackProfile.lexicalWeightMultiplier(shelfID: activeShelf)
                    let semW = model.implicitFeedbackProfile.semanticWeightMultiplier(shelfID: activeShelf)
                    async let passageHits = try? model.paperSearchIndex.search(
                        request.query, papers: papers, limit: 4, lexicalWeight: lexW, semanticWeight: semW)
                    async let noteHits = try? model.readingNoteEvidence(
                        query: request.query, shelfID: activeShelf, limit: 4)
                    let passages = (await passageHits ?? []).map { hit in
                        Evidence(
                            id: "passage-\(hit.paperID)-\(hit.sourcePage ?? 0)",
                            title: hit.title, text: hit.excerpt, paperID: hit.paperID,
                            blockID: hit.blockID, sourcePage: hit.sourcePage.map { $0 - 1 },
                            matchedLexical: hit.matchedLexical, matchedSemantic: hit.matchedSemantic)
                    }
                    let notes = await noteHits ?? []
                    guard !Task.isCancelled, focused, query == request.query else { return }
                    let titleIDs = Set(updated.map(\.id))
                    let filteredPassages = passages.filter { hit in
                        hit.sourcePage != nil || !titleIDs.contains(hit.paperID ?? UUID())
                    }
                    deepHits = Array((notes + filteredPassages).prefix(6))
                } else {
                    deepHits = []
                }
            }
            .onChange(of: findRequest) { _, _ in focused = true }
            .onChange(of: dismissRequest) { _, _ in dismiss() }
    }

    @ViewBuilder private func panel(in size: CGSize, field: CGRect, matches: [LibraryTitleIndex.Match], current: UUID?)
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
                    Label("没有匹配的论文或笔记", systemImage: "magnifyingglass")
                        .font(.callout).foregroundStyle(ReaderTheme.muted)
                } else {
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(matches) { paper in
                                    row(paper, selected: current == paper.id)
                                        .frame(height: rowHeight).id(paper.id)
                                }
                                if !deepHits.isEmpty {
                                    if !matches.isEmpty { Divider().padding(.vertical, 4) }
                                    ForEach(deepHits) { hit in
                                        evidenceRow(hit).frame(height: rowHeight)
                                    }
                                }
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .onChange(of: keyboardScrollTarget) { _, id in
                            if let id { scroll.scrollTo(id) }
                        }
                        .onChange(of: query, initial: true) { _, _ in
                            if let first = matches.first { scroll.scrollTo(first.id, anchor: .top) }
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
                selection = paper.id
                keyboardScrollTarget = nil
            }
        }
        .accessibilityLabel("\(title)，\(shelf)").accessibilityHint("在书架定位")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("library-search-result-\(paper.id)")
    }

    private func evidenceRow(_ hit: Evidence) -> some View {
        let isNote = hit.readingNoteID != nil
        let badge = isNote ? "阅读笔记" : (hit.sourcePage.map { "原文第 \($0 + 1) 页" } ?? "正文段落")
        return Button {
            model?.recordImplicitRetrievalClick(
                matchedLexical: hit.matchedLexical, matchedSemantic: hit.matchedSemantic, paperID: hit.paperID)
            dismiss()
            onOpenEvidence?(hit)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(badge).font(.caption2.weight(.semibold)).foregroundStyle(ReaderTheme.accent)
                    Text(hit.displayTitle).font(.caption).foregroundStyle(ReaderTheme.muted).lineLimit(1)
                }
                Text(ReadingNoteSummary.text(hit.text))
                    .font(.callout).foregroundStyle(ReaderTheme.ink).lineLimit(2).multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .readerIconButtonStyle(.plain).focusable(false)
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

    private func activeID(in matches: [LibraryTitleIndex.Match]) -> UUID? {
        selection.flatMap { id in matches.contains { $0.id == id } ? id : nil } ?? matches.first?.id
    }

    private func dismiss() {
        submitWhenReady = false
        query = ""
        selection = nil
        keyboardScrollTarget = nil
        focused = false
    }
}
