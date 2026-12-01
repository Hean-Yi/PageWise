import PaperReaderKit
import SwiftUI

enum ShelfPreviewTarget: Equatable {
    case held(UUID)
    case pinned(UUID)

    var paperID: UUID {
        switch self {
        case .held(let id), .pinned(let id): id
        }
    }
}

struct ShelfPaperPreview: View {
    let paper: Paper
    let model: ReaderModel
    let flight: ShelfCoverFlight
    let lift: () -> Void
    let dismiss: () -> Void
    let landed: () -> Void
    let open: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var content: PaperPreviewContent?
    @State private var graphNeighbors: [KnowledgeGraphNeighbor] = []
    @State private var useLiveCover = false
    @State private var revealProgress: CGFloat = 0

    @State private var isEditing = false
    @State private var isEnriching = false
    @State private var isSaving = false
    @State private var newTagText = ""

    @State private var draftTitle = ""
    @State private var draftAuthors = ""
    @State private var draftYear = ""
    @State private var draftVenue = ""
    @State private var draftItemType: BibliographicItemType = .misc
    @State private var draftDOI = ""
    @State private var draftArxivID = ""
    @State private var draftCiteKey = ""

    private var currentPaper: Paper {
        model.state.papers.first(where: { $0.id == paper.id }) ?? paper
    }

    private var tags: [String] {
        model.state.tags(for: paper.id)
    }

    private var shelfName: String {
        guard let shelfID = model.state.shelfID(for: paper.id) else { return "未分类论文" }
        return model.state.shelves.first(where: { $0.id == shelfID })?.name ?? "未分类论文"
    }

    var body: some View {
        GeometryReader { viewport in
            let size = viewport.size
            let panelWidth = min(940, max(0, size.width - (size.width > 650 ? 56 : 24)))
            let wide = panelWidth >= 575
            let panelHeight = min(max(0, size.height - 32), wide ? 560 : 720)
            let coverWidth =
                wide
                ? min(ShelfCoverFlight.maximumPreviewWidth, panelWidth * 0.32, max(0, panelHeight - 64) * 0.7)
                : min(200, panelWidth * 0.52, panelHeight * 0.30)

            let panel = CGRect(
                x: (size.width - panelWidth) / 2, y: (size.height - panelHeight) / 2,
                width: panelWidth, height: panelHeight)
            let coverHeight = coverWidth / 0.7
            let destination = CGRect(
                x: wide ? panel.minX + 26 : panel.midX - coverWidth / 2,
                y: wide ? panel.midY - coverHeight / 2 : panel.minY + 18, width: coverWidth, height: coverHeight)

            ZStack {
                Color.black.opacity(0.22)
                    .modifier(PreviewFade(progress: revealProgress, range: 0...0.7))
                    .contentShape(Rectangle()).onTapGesture(perform: dismiss).accessibilityHidden(true)
                previewPanel(wide: wide, size: panel.size, cover: destination.size)
                    .modifier(PreviewFade(progress: revealProgress, range: 0.13...0.78))
                    .allowsHitTesting(!flight.returning)
                let reading = ReadingProgress.resolve(paper: currentPaper, workspace: model.workspace(for: paper.id))
                if reduceMotion || useLiveCover {
                    BookCoverView(paper: currentPaper, progress: reading)
                        .frame(width: coverWidth, height: coverHeight)
                        .position(x: destination.midX, y: destination.midY).allowsHitTesting(false)
                        .opacity(flight.awaitingLift ? 0 : 1)
                        .onAppear { if flight.awaitingLift { lift() } }
                } else {
                    ShelfFlyingCover(
                        paper: currentPaper, reading: reading, flight: flight, destination: destination,
                        reduceMotion: reduceMotion
                    ) { rendered in
                        useLiveCover = !rendered
                        lift()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(flight.awaitingLift ? 0 : 1)
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("书目预览，" + currentPaper.displayTitle)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, dismiss)
        .task(id: paper.id) {
            async let valueTask = model.previewContent(for: paper.id)
            async let neighborsTask = model.knowledgeGraphNeighbors(for: paper.id, limit: 6)
            let (value, neighbors) = await (valueTask, neighborsTask)
            guard !Task.isCancelled else { return }
            withAnimation(ReaderMotion.feedback(reduceMotion)) {
                content = value
                graphNeighbors = neighbors
            }
        }
        .task(id: flight) {
            guard !flight.awaitingLift else { return }
            let remaining = max(0, flight.endsAt.timeIntervalSinceNow)
            let moving = !reduceMotion && !useLiveCover
            withAnimation(moving ? .linear(duration: remaining) : nil) {
                revealProgress = flight.returning ? 0 : 1
            }
            if flight.returning {
                if moving { try? await Task.sleep(for: .seconds(remaining)) }
                guard !Task.isCancelled else { return }
                landed()
            }
        }
    }

    private func previewPanel(wide: Bool, size: CGSize, cover: CGSize) -> some View {
        let space = Color.clear.frame(width: cover.width, height: cover.height)
            .accessibilityElement(children: .ignore).accessibilityLabel(currentPaper.displayTitle)
            .accessibilityAddTraits(.isHeader)
        let text = details.modifier(PreviewFade(progress: revealProgress, range: 0.37...0.93))
        return Group {
            if wide {
                HStack(spacing: 0) {
                    space.padding(.horizontal, 26)
                    Divider().overlay(ReaderTheme.line)
                    text.padding(.leading, 26).padding(.trailing, 30)
                }
            } else {
                VStack(spacing: 12) {
                    space.padding(.top, 18)
                    text.padding(.horizontal, 20)
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .background {
            RoundedRectangle(cornerRadius: 16).fill(ReaderTheme.surface)
                .shadow(color: .black.opacity(0.16), radius: 22, y: 9)
        }
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(ReaderTheme.line).allowsHitTesting(false) }
        .overlay(alignment: .topTrailing) {
            Button(action: dismiss) { Label("关闭书目预览", readerIcon: .close, size: 15) }
                .labelStyle(.iconOnly).readerFloatingButton(.circle)
                .padding(6).help("关闭预览")
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if isEditing {
                        bibliographyEditor
                    } else {
                        bibliographyHeader
                        tagsSection
                        Divider().padding(.vertical, 2)
                        summaryAndAbstract
                        if !graphNeighbors.isEmpty {
                            Divider().padding(.vertical, 2)
                            knowledgeGraphSection
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 6)
            }
            Divider().padding(.vertical, 10)
            footerActions
        }
        .foregroundStyle(ReaderTheme.ink)
        .padding(.top, 26).padding(.bottom, 18)
    }

    private var bibliographyHeader: some View {
        let meta = currentPaper.bibliographic
        let doi = meta?.doi ?? BibTeXFormatter.extractDOI(from: currentPaper.sourceURL)
        let arxivID =
            meta?.arxivID
            ?? BibTeXFormatter.extractArxivID(from: currentPaper.onlineSource?.candidateID)
            ?? BibTeXFormatter.extractArxivID(from: currentPaper.sourceURL)
        let citeKey = meta?.citeKey ?? BibTeXFormatter.citeKey(for: currentPaper)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                badge(shelfName, icon: "books.vertical")
                if let type = meta?.itemType, type != .misc {
                    badge(type.displayName, icon: "doc.text")
                }
            }
            Text(currentPaper.displayTitle)
                .font(ReaderTheme.editorial(21, weight: .semibold))
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                if let authors = meta?.formattedAuthors, !authors.isEmpty {
                    metaRow(label: "作者", value: authors)
                }
                let yearVenue = [meta?.year.map(String.init), meta?.venue].compactMap { $0 }.joined(separator: " · ")
                if !yearVenue.isEmpty {
                    metaRow(label: "发表", value: yearVenue)
                }
                if let doi {
                    copyableMetaRow(label: "DOI", value: doi)
                }
                if let arxivID {
                    copyableMetaRow(label: "arXiv", value: arxivID)
                }
                copyableMetaRow(label: "CiteKey", value: citeKey)
                metaRow(label: "加入", value: currentPaper.addedAt.formatted(date: .abbreviated, time: .omitted))
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ReaderTheme.elevated.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(ReaderTheme.line.opacity(0.7))
            }
        }
    }

    private var knowledgeGraphSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.caption)
                    .foregroundStyle(ReaderTheme.accent)
                Text("库内关联脉络")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ReaderTheme.muted)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(graphNeighbors) { item in
                    Button {
                        if let targetID = item.node.paperID {
                            let shelf = model.state.paperShelfIDs[paper.id.uuidString]
                            model.recordImplicitGraphRelation(item.relation, dismissed: false, shelfID: shelf)
                            dismiss()
                            model.select(targetID)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(item.relation.displayTitle)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(ReaderTheme.accent)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(ReaderTheme.accent.opacity(0.1), in: Capsule())
                                Text(item.node.label)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(ReaderTheme.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if item.node.paperID != nil {
                                    Image(systemName: "arrow.up.right")
                                        .font(.caption2)
                                        .foregroundStyle(ReaderTheme.muted)
                                }
                            }
                            if let quote = item.evidenceQuote, !quote.isEmpty {
                                Text(quote)
                                    .font(.caption2)
                                    .foregroundStyle(ReaderTheme.muted)
                                    .lineLimit(2)
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ReaderTheme.elevated.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ReaderTheme.line.opacity(0.6)))
                    }
                    .buttonStyle(.plain)
                    .disabled(item.node.paperID == nil)
                }
            }
        }
    }

    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "tag")
                    .font(.caption)
                    .foregroundStyle(ReaderTheme.muted)
                Text("标签")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ReaderTheme.muted)
            }
            FlowTagLayout(spacing: 6) {
                ForEach(tags, id: \.self) { tag in
                    HStack(spacing: 4) {
                        Text("#\(tag)")
                            .font(.caption)
                        Button {
                            Task { _ = await model.removeTags([tag], from: [paper.id]) }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(ReaderTheme.muted)
                        .help("移除标签 \(tag)")
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(ReaderTheme.accent.opacity(0.10), in: Capsule())
                    .foregroundStyle(ReaderTheme.accent)
                }
                TextField("+ 添加标签", text: $newTagText)
                    .textFieldStyle(.plain)
                    .font(.caption)
                    .frame(minWidth: 76, maxWidth: 130)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(ReaderTheme.elevated, in: Capsule())
                    .overlay(Capsule().strokeBorder(ReaderTheme.line))
                    .onSubmit(submitNewTag)
            }
        }
    }

    private var summaryAndAbstract: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let sentence = content?.oneSentence {
                Label("一句话概括", systemImage: "sparkles")
                    .font(.caption.weight(.semibold)).foregroundStyle(ReaderTheme.accent)
                Text(sentence).font(ReaderTheme.editorial(19, weight: .medium)).lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
                Divider().padding(.vertical, 2)
            }
            let abstractText = content?.abstract ?? currentPaper.bibliographic?.abstractText
            Text(content?.isChineseAbstract == false && abstractText != nil ? "Abstract" : "摘要")
                .font(ReaderTheme.editorial(20, weight: .medium)).accessibilityAddTraits(.isHeader)
            if let text = abstractText, !text.isEmpty {
                Text(text).font(ReaderTheme.editorial(16)).lineSpacing(6)
                    .fixedSize(horizontal: false, vertical: true)
            } else if content == nil {
                ProgressView().controlSize(.small).accessibilityLabel("正在读取摘要")
            } else {
                Text("未能从这篇论文中识别出摘要，可尝试点击下方「自动补全」。")
                    .font(.callout).foregroundStyle(ReaderTheme.muted)
            }
        }
    }

    private var bibliographyEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("编辑书目信息")
                .font(ReaderTheme.editorial(20, weight: .medium))
            editorField("标题", text: $draftTitle, multiline: true)
            editorField("作者（逗号或 and 分隔）", text: $draftAuthors)
            HStack(spacing: 10) {
                editorField("年份", text: $draftYear)
                    .frame(width: 96)
                VStack(alignment: .leading, spacing: 4) {
                    Text("文献类型").font(.caption.weight(.semibold)).foregroundStyle(ReaderTheme.muted)
                    Picker("文献类型", selection: $draftItemType) {
                        ForEach(BibliographicItemType.allCases) { type in
                            Text(type.displayName).tag(type)
                        }
                    }
                    .labelsHidden()
                }
            }
            editorField("期刊 / 会议（Venue）", text: $draftVenue)
            HStack(spacing: 10) {
                editorField("DOI", text: $draftDOI)
                editorField("arXiv ID", text: $draftArxivID)
            }
            editorField("Citation Key（可选）", text: $draftCiteKey)
        }
    }

    private var footerActions: some View {
        HStack(spacing: 12) {
            if isEditing {
                Button("取消") { isEditing = false }
                    .buttonStyle(.borderless).foregroundStyle(ReaderTheme.muted)
                Spacer(minLength: 0)
                Button(isSaving ? "保存中…" : "保存修改") { saveEdits() }
                    .buttonStyle(.borderedProminent).tint(ReaderTheme.accent)
                    .disabled(isSaving || draftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Button(action: open) {
                    HStack(spacing: 6) {
                        Text("打开论文")
                        ReaderIcon(.openNote, size: 15)
                    }
                    .font(.callout.weight(.medium)).foregroundStyle(ReaderTheme.accent)
                }.readerIconButtonStyle(.plain)

                Spacer(minLength: 0)

                Button {
                    enrichMetadata()
                } label: {
                    HStack(spacing: 4) {
                        if isEnriching {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "wand.and.stars")
                        }
                        Text(isEnriching ? "补全中…" : "自动补全")
                    }
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(ReaderTheme.ink)
                .disabled(isEnriching)
                .help("从学术索引自动补全标题、作者、年份、会议与 DOI")

                Button {
                    beginEditing()
                } label: {
                    Label("编辑书目", systemImage: "pencil")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(ReaderTheme.ink)

                Button {
                    model.copyBibTeX(for: currentPaper)
                } label: {
                    Label("BibTeX", systemImage: "quote.opening")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(ReaderTheme.muted)
                .help("复制 BibTeX 引用")
            }
        }
    }

    private func badge(_ text: String, icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 10))
            Text(text).font(.caption2.weight(.medium)).lineLimit(1)
        }
        .foregroundStyle(ReaderTheme.muted)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(ReaderTheme.elevated, in: Capsule())
    }

    private func metaRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(ReaderTheme.muted)
                .frame(width: 48, alignment: .leading)
            Text(value)
                .font(.caption)
                .foregroundStyle(ReaderTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func copyableMetaRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(ReaderTheme.muted)
                .frame(width: 48, alignment: .leading)
            Button {
                ReaderClipboard.copy(value)
                model.status = "已复制 \(label)"
            } label: {
                HStack(spacing: 4) {
                    Text(value).font(.caption.monospaced()).lineLimit(1)
                    Image(systemName: "doc.on.doc").font(.system(size: 9)).foregroundStyle(ReaderTheme.muted)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(ReaderTheme.ink)
            .help("点击复制 \(label)")
        }
    }

    private func editorField(_ label: String, text: Binding<String>, multiline: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(ReaderTheme.muted)
            Group {
                if multiline {
                    TextField(label, text: text, axis: .vertical).lineLimit(1...3)
                } else {
                    TextField(label, text: text)
                }
            }
            .textFieldStyle(.plain).font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(ReaderTheme.canvas, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ReaderTheme.line))
        }
    }

    private func beginEditing() {
        let p = currentPaper
        let meta = p.bibliographic
        draftTitle = p.title
        draftAuthors = meta?.formattedAuthors ?? ""
        draftYear = meta?.year.map(String.init) ?? ""
        draftVenue = meta?.venue ?? ""
        draftItemType = meta?.itemType ?? .misc
        draftDOI = meta?.doi ?? BibTeXFormatter.extractDOI(from: p.sourceURL) ?? ""
        draftArxivID =
            meta?.arxivID
            ?? BibTeXFormatter.extractArxivID(from: p.onlineSource?.candidateID)
            ?? BibTeXFormatter.extractArxivID(from: p.sourceURL) ?? ""
        draftCiteKey = meta?.citeKey ?? ""
        isEditing = true
    }

    private func saveEdits() {
        isSaving = true
        let updatedMeta = BibliographicMetadata(
            itemType: draftItemType,
            authors: BibliographicMetadata.parseAuthorList(draftAuthors),
            year: Int(draftYear.trimmingCharacters(in: .whitespacesAndNewlines)),
            venue: draftVenue,
            doi: draftDOI,
            arxivID: draftArxivID,
            abstractText: currentPaper.bibliographic?.abstractText,
            citeKey: draftCiteKey,
            enrichedAt: currentPaper.bibliographic?.enrichedAt
        )
        let title = draftTitle
        Task {
            _ = await model.updateBibliographicMetadata(for: paper.id, title: title, metadata: updatedMeta)
            isSaving = false
            isEditing = false
        }
    }

    private func enrichMetadata() {
        guard !isEnriching else { return }
        isEnriching = true
        Task {
            _ = await model.enrichBibliographicMetadata(for: paper.id)
            isEnriching = false
        }
    }

    private func submitNewTag() {
        let raw = newTagText
        newTagText = ""
        let parts = raw.components(separatedBy: CharacterSet(charactersIn: ",，;；"))
            .compactMap(LibraryState.normalizedTag)
        guard !parts.isEmpty else { return }
        Task { _ = await model.addTags(parts, to: [paper.id]) }
    }
}

/// Compact wrapping layout for tag chips inside the preview panel and filter bar.
struct FlowTagLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : x, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// The background, panel and text retrace the cover's progress even when Space reverses mid-flight.
private struct PreviewFade: ViewModifier, Animatable {
    nonisolated var progress: CGFloat
    let range: ClosedRange<CGFloat>

    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.opacity(Double(ShelfCoverFlight.ease(progress, from: range.lowerBound, to: range.upperBound)))
    }
}
