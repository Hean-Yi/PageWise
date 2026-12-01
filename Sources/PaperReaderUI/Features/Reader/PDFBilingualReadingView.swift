import PaperReaderKit
import SwiftUI

enum PDFBilingualLayoutPreference: RawRepresentable, Equatable {
    case paragraph, split

    init?(rawValue: String) {
        switch rawValue {
        case "split": self = .split
        case "paragraph", "stacked", "auto": self = .paragraph
        default: return nil
        }
    }

    var rawValue: String {
        switch self {
        case .split: "split"
        case .paragraph: "paragraph"
        }
    }

    func resolved(at width: CGFloat) -> PDFSentenceTextCanvas.Layout {
        resolved(allowsSplit: width >= 570)
    }

    func resolved(allowsSplit: Bool) -> PDFSentenceTextCanvas.Layout {
        self == .split && allowsSplit ? .split : .paragraph
    }
}

@MainActor private final class SplitWidthBox {
    var width: CGFloat = 900
}

struct PDFBilingualReadingView: View {
    let model: ReaderModel
    let penEnabled: Bool
    let sidebarOpen: Bool
    let openSettings: () -> Void

    @Binding var layout: PDFBilingualLayoutPreference
    @Binding var peekingAtOriginal: Bool
    @AppStorage("PDFBilingualFontSize") private var fontSize = 16
    @SceneStorage("PDFBilingualOriginalFraction") private var originalFraction = 0.53
    @State private var dragStart: Double?
    @State private var allowsSplit = true
    @State private var splitWidth: CGFloat = 900
    @State private var measuredSplitWidth = SplitWidthBox()
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var session: PDFBilingualSession { model.pdfBilingual }

    private var paragraphVisible: Bool { session.isOpen && !peekingAtOriginal }

    var body: some View {
        let textLayout = layout.resolved(allowsSplit: allowsSplit)
        let historicalInk =
            textLayout == .paragraph && !peekingAtOriginal ? session.historicalHighlights(in: model) : []
        let spread = textLayout == .split && session.isOpen && !peekingAtOriginal
        let pdfVisible = !session.isOpen || peekingAtOriginal || spread
        let pdfWidth: CGFloat? = spread ? min(splitWidth - 268, max(240, splitWidth * originalFraction)) : nil
        return readingSurface(
            textLayout: textLayout, spread: spread, pdfVisible: pdfVisible,
            pdfWidth: pdfWidth, splitWidth: splitWidth
        )
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: { width in
            measuredSplitWidth.width = width
            let canSplit = width >= 570
            if allowsSplit != canSplit { allowsSplit = canSplit }
            if spread && abs(splitWidth - width) > 0.5 { splitWidth = width }
        }
        .onChange(of: spread) { _, isSpread in
            if isSpread && abs(splitWidth - measuredSplitWidth.width) > 0.5 {
                splitWidth = measuredSplitWidth.width
            }
        }
        .overlay(alignment: .topTrailing) {
            ZStack {
                if session.isOpen && peekingAtOriginal {
                    Button {
                        peekingAtOriginal = false
                    } label: {
                        Label("返回双语重排", systemImage: "arrow.uturn.backward").labelStyle(
                            ReaderSymbolLabelStyle(motion: .left)
                        )
                        .font(.callout.weight(.medium))
                    }
                    .readerFloatingButton(.capsule).padding(16)
                    .transition(.opacity)
                }
            }
            .animation(ReaderMotion.feedback(reduceMotion), value: peekingAtOriginal)
            .allowsHitTesting(session.isOpen && peekingAtOriginal)
        }
        .onChange(of: session.isOpen && textLayout == .paragraph && !peekingAtOriginal, initial: true) {
            _, visible in
            if visible {
                session.prepareParagraphReading(model)
                session.consumeParagraphJump(model)
            }
        }
        .onChange(of: model.jumpPage) { _, _ in
            if paragraphVisible && textLayout == .paragraph { session.consumeParagraphJump(model) }
        }
        .task(id: historicalInk) { await session.locateHistoricalInk(historicalInk, model: model) }
        .onChange(of: model.outlineArrival?.revision) { _, _ in
            if paragraphVisible && textLayout == .paragraph { session.consumeParagraphJump(model) }
        }
        .onChange(of: session.isOpen) { _, open in
            peekingAtOriginal = false
            if !open, model.pdfNoteEditor?.usesReflowMargin == true { model.closePDFReadingNote() }
        }
        .onChange(of: model.readingNoteNavigationToken) { _, _ in
            if model.pdfNoteEditor?.usesReflowMargin == true { peekingAtOriginal = false }
        }
        .onChange(of: session.selectionRequestRevision) { _, _ in peekingAtOriginal = false }
        .onChange(of: layout) { _, newLayout in
            peekingAtOriginal = false
            if session.isOpen { session.setParagraphLayout(newLayout == .paragraph, model: model) }
        }
    }

    private func readingSurface(
        textLayout: PDFSentenceTextCanvas.Layout, spread: Bool, pdfVisible: Bool, pdfWidth: CGFloat?,
        splitWidth: CGFloat
    ) -> some View {
        ZStack(alignment: .leading) {
            PDFCanvas(model: model, penEnabled: pdfVisible && penEnabled, isReaderVisible: pdfVisible)
                .frame(maxWidth: spread ? .infinity : 820)
                .frame(width: pdfWidth)
                .frame(maxWidth: spread ? nil : .infinity)
                .allowsHitTesting(pdfVisible)
                .accessibilityHidden(!pdfVisible)
            ZStack {
                if session.isOpen && (!peekingAtOriginal || textLayout == .paragraph) {
                    HStack(spacing: 0) {
                        if spread, let pdfWidth {
                            Color.clear.frame(width: pdfWidth).allowsHitTesting(false)
                            splitter(width: splitWidth).frame(width: 8)
                        }
                        pane(textLayout: textLayout)
                    }
                    // Fade the surface as a unit. PDFKit and WebKit lay out once at their final widths.
                    .transaction { $0.animation = nil }
                    .opacity(peekingAtOriginal ? 0 : 1)
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(ReaderMotion.navigation(reduceMotion), value: session.isOpen)
            .animation(ReaderMotion.navigation(reduceMotion), value: peekingAtOriginal)
            .allowsHitTesting(session.isOpen && !peekingAtOriginal)
            .accessibilityHidden(!session.isOpen || peekingAtOriginal)
            .quickStartTarget(session.isOpen && !peekingAtOriginal ? .annotation : nil)
        }
    }

    private func splitter(width: CGFloat) -> some View {
        Rectangle().fill(ReaderTheme.canvas)
            .overlay(
                Rectangle().fill(dragStart == nil ? ReaderTheme.line : ReaderTheme.accent)
                    .frame(width: dragStart == nil ? 1 : 2)
            )
            .overlay(Capsule().fill(ReaderTheme.muted.opacity(0.45)).frame(width: 3, height: 28))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStart == nil { dragStart = originalFraction }
                    }
                    .onEnded { value in
                        let start = dragStart ?? originalFraction
                        dragStart = nil
                        let offset = value.translation.width * (layoutDirection == .rightToLeft ? -1 : 1)
                        let minFraction = max(0.32, 240 / width)
                        let maxFraction = min(0.68, 1 - 260 / width)
                        originalFraction = min(maxFraction, max(minFraction, start + offset / width))
                    }
            )
            .accessibilityLabel("调整原页和译文宽度")
            .accessibilityAdjustableAction { direction in
                originalFraction = min(0.62, max(0.42, originalFraction + (direction == .increment ? 0.03 : -0.03)))
            }
    }

    private func pane(textLayout: PDFSentenceTextCanvas.Layout) -> some View {
        let paragraphs = textLayout == .paragraph
        let documentStatus = model.selectedPaperID.flatMap { model.pdfDocumentTranslation.status(for: $0) }
        let showsPageAction = !paragraphs && (documentStatus == nil || documentStatus?.phase == .completed)
        let sentences = paragraphs ? session.paragraphSentences : session.sentences
        let cached = session.translations
        let translations =
            paragraphs
            ? Dictionary(
                uniqueKeysWithValues: sentences.compactMap { sentence in
                    cached[sentence.id].map { (sentence.id, $0) }
                }) : cached
        return VStack(alignment: .leading, spacing: 0) {
            if !paragraphs, let notice = session.notice {
                Text(notice).font(.caption).foregroundStyle(ReaderTheme.muted)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 20).padding(.top, 8)
            }
            if paragraphs && translations.isEmpty && !sentences.isEmpty && !model.isModelReadyForRequests
                && session.error == nil
            {
                HStack(spacing: 10) {
                    Image(systemName: "slider.horizontal.3").foregroundStyle(ReaderTheme.accent)
                    Text("当前先展示英文重排段落 · 配置模型服务后自动生成中文对照")
                        .font(.caption).foregroundStyle(ReaderTheme.muted)
                    Spacer(minLength: 4)
                    Button("模型设置", action: openSettings)
                        .buttonStyle(.borderless).font(.caption.weight(.medium)).fixedSize()
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(ReaderTheme.elevated)
                Divider()
            }
            if let error = session.error {
                HStack(alignment: .firstTextBaseline) {
                    Text(error).font(.callout).textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button("模型设置", action: openSettings).fixedSize()
                }
                .padding(12).background(ReaderTheme.accent.opacity(0.07))
            }
            if let source = session.selectionSource {
                selectionResult(source)
            }
            if !paragraphs && translations.isEmpty {
                emptyPage(hasSentences: !sentences.isEmpty, showsPageAction: showsPageAction)
                    .onChange(of: unlocatedSplitNote, initial: true) { _, id in
                        if let id { model.useOriginalPDFNoteCard(for: id) }
                    }
            } else {
                PDFSentenceTextCanvas(
                    sentences: sentences, translations: translations,
                    layout: textLayout, fontSize: fontSize,
                    onSelection: model.selectBilingualSentences,
                    illustrations: session.illustrations,
                    onRevealIllustration: { item in
                        if paragraphs {
                            session.revealParagraphIllustration(item, model: model)
                        } else {
                            session.revealIllustration(item)
                        }
                        peekingAtOriginal = true
                    }, continuous: paragraphs ? paragraphDocument : nil,
                    inlineNotes: model.reflowInlinePDFNotes,
                    onOpenNote: { id in
                        guard let note = model.currentReadingNotes.first(where: { $0.id == id }) else { return }
                        model.openReadingNote(note, onOriginalPDF: true)
                    },
                    onOpenHighlight: { id in
                        guard let mark = model.currentHighlights.first(where: { $0.id == id }) else { return }
                        model.openPDFHighlightNote(mark, inReflow: true)
                    }, inlineHighlights: model.inlinePDFHighlights,
                    onTextSelection: { session.reflowTextSelection = $0 },
                    onSelectionAction: { action, selection in
                        let paperID = model.paper?.id
                        Task {
                            guard let paperID, model.paper?.id == paperID else { return }
                            await model.performReflowSelectionAction(action, selection: selection)
                        }
                    }, noteModel: model, sidebarOpen: sidebarOpen)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ReaderTheme.surface)
    }

    // The untranslated side-by-side pane has no WebKit surface to resolve a saved note.
    private var unlocatedSplitNote: UUID? {
        guard !session.isLoading, let editor = model.pdfNoteEditor, editor.usesReflowMargin,
            editor.note.anchors.first?.readingPageIndex == session.pageIndex
        else { return nil }
        return editor.id
    }

    private var paragraphDocument: PDFSentenceTextCanvas.Continuous? {
        guard let paper = model.paper else { return nil }
        return PDFSentenceTextCanvas.Continuous(
            paperID: paper.id, pageCount: paper.pageCount, pages: session.paragraphPages,
            targetPage: session.paragraphJumpPage, jumpRevision: session.paragraphJumpRevision,
            outlineItem: session.paragraphJumpItem,
            onVisiblePage: { page in
                if paragraphVisible { session.paragraphDidScroll(to: page, model: model) }
            },
            onOpenOriginalPage: { page in
                session.revealParagraphPage(page, model: model)
                peekingAtOriginal = true
            })
    }

    private func emptyPage(hasSentences: Bool, showsPageAction: Bool) -> some View {
        VStack(spacing: 14) {
            if session.isLoading {
                ProgressView().controlSize(.small)
                Text("正在读取本页文字").font(.callout).foregroundStyle(ReaderTheme.muted)
            } else if !hasSentences {
                Image(systemName: "doc.text.viewfinder").font(.title2).foregroundStyle(ReaderTheme.muted)
                Text("本页暂无可重排的文字").font(.headline)
                if layout != .paragraph {
                    Button("查看原页") { peekingAtOriginal = true }.buttonStyle(.bordered)
                }
            } else {
                Image(systemName: "text.bubble").font(.system(size: 26, weight: .light)).foregroundStyle(
                    ReaderTheme.accent)
                if showsPageAction {
                    PDFPageTranslationAction(model: model, openSettings: openSettings)
                        .buttonStyle(.borderedProminent).tint(ReaderTheme.accent)
                    if !session.isTranslating { serviceDisclosure.multilineTextAlignment(.center) }
                } else {
                    Text("本页译文就绪后会在这里显示").font(.callout).foregroundStyle(ReaderTheme.muted)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(24)
    }

    private var serviceDisclosure: some View {
        let name = model.modelSettings.model
        return Text(name.isEmpty ? "配置模型后可翻译本页英文" : "本页英文将发送至 \(name)")
            .font(.caption).foregroundStyle(ReaderTheme.muted).textSelection(.enabled)
    }

    private func selectionResult(_ source: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("选区译文").font(.caption.weight(.semibold)).foregroundStyle(ReaderTheme.accent)
                if session.isTranslating && session.selectionTranslation == nil {
                    ProgressView().controlSize(.small)
                    Text("正在翻译选区").font(.caption).foregroundStyle(ReaderTheme.muted)
                }
                Spacer()
                Button {
                    session.dismissSelection()
                } label: {
                    ReaderIcon(.close, size: 14).padding(4)
                }
                .readerIconButtonStyle(.plain).foregroundStyle(ReaderTheme.muted)
                .accessibilityLabel("关闭选区译文").help("关闭选区译文")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    Text(source).font(.callout.italic()).foregroundStyle(ReaderTheme.muted).textSelection(.enabled)
                    if let result = session.selectionTranslation {
                        Text(result).font(.body).lineSpacing(4).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 140).fixedSize(horizontal: false, vertical: true)

        }.padding(16).background(ReaderTheme.accent.opacity(0.045))
    }
}
