import PaperReaderKit
import SwiftUI

/// A stable, typographic cover; no network image or published PDF page is modified.
struct BookCoverView: View {
    let paper: Paper
    var progress: ReadingProgress? = nil
    var width: CGFloat? = nil
    /// Rasterizing the canonical plate lets bookshelf reflow scale on the GPU without re-running CoreText layout.
    var rasterize = false

    private static let canonicalWidth: CGFloat = 220
    private static let canonicalHeight: CGFloat = 220 / 0.70

    var body: some View {
        if let width {
            coverContent(width: width, height: width / 0.70)
        } else {
            GeometryReader { geometry in
                coverContent(width: geometry.size.width, height: geometry.size.height)
            }
            .aspectRatio(0.70, contentMode: .fit)
            .accessibilityHidden(true)
        }
    }

    private func coverContent(width: CGFloat, height: CGFloat) -> some View {
        let scale = width / Self.canonicalWidth
        return
            plateView
            .scaleEffect(scale, anchor: .topLeading)
            .frame(width: width, height: height, alignment: .topLeading)
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: 2, bottomLeadingRadius: 2, bottomTrailingRadius: 5, topTrailingRadius: 5)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 3).strokeBorder(.black.opacity(0.09), lineWidth: 0.5)
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder private var plateView: some View {
        let plate = BookCoverPlate(
            title: paper.displayTitle, digest: paper.digest, pageCount: paper.pageCount, progress: progress
        )
        .equatable()
        .frame(width: Self.canonicalWidth, height: Self.canonicalHeight)
        if rasterize {
            plate.drawingGroup(opaque: true)
        } else {
            plate
        }
    }
}

private struct BookCoverPlate: View, Equatable {
    let title: String
    let digest: String
    let pageCount: Int
    let progress: ReadingProgress?

    var body: some View {
        let palette = CoverPalette.forDigest(digest)
        ZStack(alignment: .leading) {
            palette.paper
            Rectangle().fill(palette.ink.opacity(0.12)).frame(width: 3)
            VStack(alignment: .leading, spacing: 0) {
                Rectangle().fill(palette.ink.opacity(0.65)).frame(width: 32, height: 1.5)
                    .padding(.bottom, 35)
                Text(title)
                    .font(ReaderTheme.editorial(28, weight: .medium))
                    .tracking(-0.6).lineSpacing(2)
                    .lineLimit(8).minimumScaleFactor(0.62)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 22)
                if pageCount > 0 {
                    Rectangle().fill(palette.ink.opacity(0.24)).frame(height: 0.7)
                    Text("\(pageCount) 页").font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.ink.opacity(0.8)).padding(.top, 9)
                }
            }
            .foregroundStyle(palette.ink)
            .padding(.leading, 23).padding(.trailing, 20)
            .padding(.top, 28).padding(.bottom, 19)
        }
        .overlay(alignment: .topTrailing) {
            if let progress {
                CoverProgressRing(progress: progress, ink: palette.ink)
                    .frame(width: 26, height: 26)
                    .padding(16)
            }
        }
    }
}

private struct CoverProgressRing: View {
    let progress: ReadingProgress
    let ink: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let lineWidth: CGFloat = 2
        ZStack {
            Circle().stroke(
                ink.opacity(0.22),
                style: StrokeStyle(lineWidth: lineWidth, dash: progress.fraction == nil ? [2, 3] : []))
            if let fraction = progress.fraction {
                Circle().trim(from: 0, to: fraction)
                    .stroke(ink.opacity(0.85), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                if fraction == 1 {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.4, weight: .medium))
                        .foregroundStyle(ink.opacity(0.85))
                }
            }
        }
        .padding(lineWidth / 2)
        .animation(ReaderMotion.feedback(reduceMotion), value: progress)
        .allowsHitTesting(false)
    }
}

private struct CoverPalette {
    let paper: Color
    let ink: Color

    private static let palettes: [Self] = {
        let darkInk = Color(red: 0.19, green: 0.20, blue: 0.17)
        let lightInk = Color(red: 0.99, green: 0.96, blue: 0.90)
        return [
            Self(paper: Color(red: 0.80, green: 0.81, blue: 0.71), ink: darkInk),
            Self(paper: Color(red: 0.28, green: 0.34, blue: 0.31), ink: lightInk),
            Self(paper: Color(red: 0.92, green: 0.84, blue: 0.73), ink: darkInk),
            Self(paper: Color(red: 0.61, green: 0.34, blue: 0.26), ink: lightInk),
            Self(paper: Color(red: 0.78, green: 0.82, blue: 0.83), ink: darkInk),
        ]
    }()

    static func forDigest(_ digest: String) -> Self {
        let value = digest.utf8.reduce(UInt64(5381)) { ($0 &* 33) &+ UInt64($1) }
        return palettes[Int(value % UInt64(palettes.count))]
    }
}

struct BookshelfItem: View {
    @Environment(\.requestPaperDeletion) private var requestPaperDeletion
    @Bindable var model: ReaderModel
    let paper: Paper
    var coverWidth: CGFloat? = nil
    let recordFrame: (CGRect?) -> Void
    var searchLocated = false
    let previewed: Bool
    let showPreview: (ShelfPreviewTarget) -> Void
    let releasePreview: () -> Bool
    let hoverCover: (Bool) -> Void
    var lifted = false
    var arrangementOffset = CGSize.zero
    var beginDrag: () -> Void = {}
    var endDrag: () -> Void = {}
    var acceptsDrop: (UUID) -> Bool = { _ in false }
    var hoverDrop: (UUID) -> Void = { _ in }
    var receiveDrop: (UUID) -> Bool = { _ in false }
    var moveEarlier: (() -> Void)?
    var moveLater: (() -> Void)?
    var selectionMode = false
    var isSelected = false
    var toggleSelect: (() -> Void)?
    @State private var hovered = false
    @State private var menuOpen = false
    @State private var editingMetadata = false
    @FocusState private var focus: Control?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Control: Hashable { case cover, preview, favorite, menu }
    private var workspace: PaperWorkspace { model.workspace(for: paper.id) }
    private var progress: ReadingProgress { .resolve(paper: paper, workspace: workspace) }
    private var highlighted: Bool { hovered || focus != nil || menuOpen }
    private var showsActions: Bool {
        #if os(iOS)
            true
        #else
            highlighted
        #endif
    }

    private func placedCover(_ progress: ReadingProgress) -> some View {
        BookCoverView(paper: paper, progress: progress, width: coverWidth, rasterize: true)
            .background {
                UnevenRoundedRectangle(
                    topLeadingRadius: 2, bottomLeadingRadius: 2, bottomTrailingRadius: 5, topTrailingRadius: 5
                )
                .fill(CoverPalette.forDigest(paper.digest).paper)
                .shadow(
                    color: .black.opacity(highlighted ? 0.16 : 0.09), radius: highlighted ? 10 : 4,
                    y: highlighted ? 8 : 3)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(ReaderTheme.accent, lineWidth: isSelected ? 2.5 : 2)
                    .padding(-4)
                    .opacity(searchLocated || isSelected ? 1 : 0)
                    .allowsHitTesting(false)
                    .animation(ReaderMotion.feedback(reduceMotion), value: searchLocated || isSelected)
            }
            .overlay(alignment: .topTrailing) {
                if selectionMode {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isSelected ? ReaderTheme.accent : ReaderTheme.surface)
                        .background(
                            Circle().fill(isSelected ? ReaderTheme.surface : Color.black.opacity(0.28)).padding(1)
                        )
                        .padding(7)
                        .allowsHitTesting(false)
                }
            }
    }

    var body: some View {
        let progress = self.progress
        let title = paper.displayTitle
        VStack(alignment: .leading, spacing: 15) {
            placedCover(progress)
                .opacity(previewed ? 0 : 1)
                .animation(nil, value: previewed)
                .offset(y: highlighted && !reduceMotion ? -6 : 0)
                .onGeometryChange(for: CGRect.self) { geometry in
                    geometry.frame(in: .named(ShelfCoverFlight.coordinateSpace))
                } action: { frame in
                    recordFrame(frame)
                }
                .opacity(lifted ? 0.28 : 1)
                .offset(arrangementOffset)
                .contentShape(Rectangle())
                #if os(macOS)
                    .overlay {
                        if selectionMode {
                            Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { toggleSelect?() }
                        } else {
                            NativePaperDrag(
                                paper: paper, progress: progress, reduceMotion: reduceMotion,
                                begin: beginDrag, end: endDrag, accepts: acceptsDrop, hover: hoverDrop,
                                receive: receiveDrop,
                                focus: { focus = .cover }, open: { model.select(paper.id) })
                        }
                    }
                #else
                    .overlay {
                        if selectionMode {
                            Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { toggleSelect?() }
                        } else {
                            TouchPaperDrag(
                                paper: paper, progress: progress, open: { model.select(paper.id) },
                                begin: beginDrag, end: endDrag, accepts: acceptsDrop, hover: hoverDrop,
                                receive: receiveDrop
                            )
                        }
                    }
                #endif
                .focusable().focused($focus, equals: .cover)
                .onKeyPress(.return) {
                    if selectionMode {
                        toggleSelect?()
                    } else {
                        model.select(paper.id)
                    }
                    return .handled
                }
                .onKeyPress(keys: [.space], phases: [.down, .repeat, .up]) { key in
                    guard key.modifiers.isEmpty else { return .ignored }
                    if selectionMode {
                        if key.phase == .down { toggleSelect?() }
                        return .handled
                    }
                    if key.phase == .down { showPreview(.held(paper.id)) }
                    if key.phase == .up { _ = releasePreview() }
                    return .handled
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("打开论文：\(title)")
                .accessibilityValue(progress.label)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { model.select(paper.id) }
                .accessibilityAction(named: "预览论文") { showPreview(.pinned(paper.id)) }
                .accessibilityAction(named: "删除论文") {
                    requestPaperDeletion?(PaperDeletionRequest(paper, model: model))
                }
                .help("\(title) · \(progress.label) · 按住空格预览")
                .readerContextMenu(title + "的选项", items: contextActions, width: 184)
            HStack(spacing: 7) {
                HStack(spacing: 7) {
                    Button {
                        showPreview(.pinned(paper.id))
                    } label: {
                        ReaderActionSymbol("eye").readerIconTarget(macOS: 30)
                    }
                    .readerIconButtonStyle(.plain).focused($focus, equals: .preview)
                    .foregroundStyle(ReaderTheme.muted).help("预览论文（按住空格）")
                    .accessibilityLabel("预览论文：\(title)")
                    Spacer(minLength: 0)
                    Button {
                        model.toggleFavorite(paper.id)
                    } label: {
                        ReaderIcon(.favorite, filled: workspace.isFavorite)
                            .foregroundStyle(workspace.isFavorite ? ReaderTheme.accent : ReaderTheme.muted)
                            .readerIconTarget(macOS: 30)
                    }.readerIconButtonStyle(.plain).focused($focus, equals: .favorite)
                        .help(workspace.isFavorite ? "取消收藏" : "收藏")
                        .accessibilityLabel("\(workspace.isFavorite ? "取消收藏" : "收藏") \(title)")
                }
                .opacity(showsActions ? 1 : 0)
                .allowsHitTesting(showsActions)
                ReaderPopupMenu(title + "的选项", items: actions, width: 174, isPresented: $menuOpen) {
                    ReaderActionGlyph(mark: .more, size: 17)
                        .readerIconTarget(macOS: 30)
                }.fixedSize()
                    .foregroundStyle(ReaderTheme.muted.opacity(showsActions ? 1 : 0.72)).focused($focus, equals: .menu)
                    .help("论文选项")
                    .accessibilityIdentifier("paper-options-" + paper.id.uuidString)
            }.frame(minHeight: 30).opacity(lifted ? 0 : 1)
                .allowsHitTesting(!lifted)
                .offset(arrangementOffset)
        }
        .contentShape(Rectangle())
        .onHover {
            hovered = $0
            hoverCover($0)
        }
        .onDisappear {
            hoverCover(false)
            recordFrame(nil)
        }
        .animation(ReaderMotion.feedback(reduceMotion), value: highlighted)
        .sheet(isPresented: $editingMetadata) {
            PaperMetadataEditorSheet(model: model, paper: paper)
        }
    }

    private var contextActions: [ReaderMenuItem] {
        [
            .action("预览论文", icon: .source) { showPreview(.pinned(paper.id)) },
            .action("打开论文", icon: .paper) { model.select(paper.id) },
            .action(workspace.isFavorite ? "取消收藏" : "收藏", icon: .favorite) { model.toggleFavorite(paper.id) },
            .divider,
        ] + actions
    }

    private var actions: [ReaderMenuItem] {
        let status = progress.readingStatus
        let statuses = PaperReadingStatus.allCases.map { value in
            ReaderMenuItem.action(value.title, selected: value == status) {
                model.setReadingStatus(value, for: paper.id)
            }
        }
        var items: [ReaderMenuItem] = [
            .submenu("移动到书架", icon: .library, items: shelfDestinations),
            .submenu("阅读状态", icon: .read, items: statuses),
            .action("自动补全书目信息", icon: .source) {
                Task { _ = await model.enrichBibliographicMetadata(for: paper.id) }
            },
            .action("编辑论文信息…", icon: .annotation) { editingMetadata = true },
            .submenu("复制引用", icon: .citation, items: model.citationMenuItems(for: paper)),
        ]
        if let moveEarlier { items.append(.action("向前移动") { moveEarlier() }) }
        if let moveLater { items.append(.action("向后移动") { moveLater() }) }
        items.append(.divider)
        items.append(
            .action("删除论文…", icon: .delete, enabled: requestPaperDeletion != nil, destructive: true) {
                requestPaperDeletion?(PaperDeletionRequest(paper, model: model))
            })
        return items
    }

    private var shelfDestinations: [ReaderMenuItem] {
        let current = model.state.shelfID(for: paper.id)
        let unclassified = ReaderMenuItem.action("未分类", selected: current == nil) {
            Task { await model.movePaper(paper.id, to: nil) }
        }
        return [unclassified]
            + model.state.shelves.map { shelf in
                .action(shelf.name, selected: current == shelf.id) {
                    Task { await model.movePaper(paper.id, to: shelf.id) }
                }
            }
    }
}

struct AddPaperCover: View {
    let action: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var revealed: Bool {
        #if os(iOS)
            true
        #else
            hovered || focused
        #endif
    }

    var body: some View {
        VStack(spacing: 15) {
            Button(action: action) {
                RoundedRectangle(cornerRadius: 5)
                    .fill(ReaderTheme.ink.opacity(revealed ? 0.035 : 0.012))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5).strokeBorder(
                            revealed ? ReaderTheme.accent.opacity(0.65) : ReaderTheme.ink.opacity(0.17),
                            style: StrokeStyle(lineWidth: 1.2, dash: [6, 5]))
                    }
                    .overlay {
                        ZStack {
                            ReaderIcon(.add, size: 31)
                                .offset(y: revealed ? -25 : 0)
                            Text("拖拽 PDF 至此\n或点击在线查找")
                                .font(.system(size: 12)).lineSpacing(7).multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .opacity(revealed ? 1 : 0)
                                .offset(y: revealed ? 24 : 32)
                        }.foregroundStyle(revealed ? ReaderTheme.accent : ReaderTheme.muted)
                    }.aspectRatio(0.70, contentMode: .fit)
                    .contentShape(Rectangle())
            }.readerIconButtonStyle(.plain).focused($focused).onHover { hovered = $0 }
                .animation(ReaderMotion.disclosure(reduceMotion), value: revealed)
                .help("拖拽 PDF 至此，或点击在线查找").accessibilityLabel("在线查找论文")
                .accessibilityHint("也可以拖拽 PDF 至此添加")
            Color.clear.frame(height: ReaderTheme.iconTarget(30)).accessibilityHidden(true)
        }
    }
}

private struct PaperMetadataEditorSheet: View {
    let model: ReaderModel
    let paper: Paper
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var sourceURL: String
    @State private var saving = false

    init(model: ReaderModel, paper: Paper) {
        self.model = model
        self.paper = paper
        _title = State(initialValue: paper.title)
        _sourceURL = State(initialValue: paper.sourceURL ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("编辑论文信息").font(ReaderTheme.editorial(20, weight: .medium))
            VStack(alignment: .leading, spacing: 6) {
                Text("标题").font(.caption.weight(.semibold))
                TextField("论文标题", text: $title, axis: .vertical)
                    .textFieldStyle(.plain).font(.body).lineLimit(1...4)
                    .padding(10)
                    .background(ReaderTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ReaderTheme.line))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("来源链接或 DOI（可选）").font(.caption.weight(.semibold))
                TextField("https://arxiv.org/abs/... 或 10.xxxx/...", text: $sourceURL)
                    .textFieldStyle(.plain).font(.body)
                    .padding(10)
                    .background(ReaderTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ReaderTheme.line))
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.buttonStyle(.borderless).foregroundStyle(ReaderTheme.muted)
                Button(saving ? "保存中…" : "保存") {
                    saving = true
                    Task {
                        _ = await model.updatePaperMetadata(paperID: paper.id, title: title, sourceURL: sourceURL)
                        saving = false
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent).tint(ReaderTheme.accent)
                .disabled(saving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 420)
        .background(ReaderTheme.canvas).foregroundStyle(ReaderTheme.ink)
    }
}
