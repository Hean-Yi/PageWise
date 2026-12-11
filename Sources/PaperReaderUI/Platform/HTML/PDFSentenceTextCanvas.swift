import PaperReaderKit
import SwiftUI
import WebKit

/// Paragraph text remains selectable while sentence IDs connect translated text to stable local anchors.
@MainActor struct PDFSentenceTextCanvas {
    enum Layout: String { case split, paragraph }
    let sentences: [PDFSourceSentence]
    let translations: [String: String]
    let layout: Layout
    let fontSize: Int
    let onSelection: ([String]) -> Void
    var illustrations: [PDFReadingIllustration] = []
    var onRevealIllustration: ((PDFReadingIllustration) -> Void)?
    var copyTableText: (String) -> Bool = { ReaderClipboard.copy($0) }

    var continuous: Continuous?
    var inlineNotes: [PDFInlineNote] = []
    var onOpenNote: (UUID) -> Void = { _ in }
    var onOpenHighlight: (UUID) -> Void = { _ in }
    var inlineHighlights: [PDFInlineNote] = []
    var onTextSelection: ([PDFReflowTextSelection]) -> Void = { _ in }
    var onSelectionAction: (PDFReflowSelectionAction, [PDFReflowTextSelection]) -> Void = { _, _ in }
    var noteModel: ReaderModel?
    var sidebarOpen = true

    struct Continuous {
        let paperID: UUID
        let pageCount: Int
        let pages: [Int: PDFParagraphPage]
        let targetPage: Int
        let jumpRevision: Int
        var outlineItem: PaperNavigationItem? = nil
        let onVisiblePage: (Int) -> Void
        let onOpenOriginalPage: (Int) -> Void
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private var latest: PDFSentenceTextCanvas
        private var renderedSentences: [PDFSourceSentence] = []
        private var renderedIllustrations: [PDFReadingIllustration] = []
        private var translated: [String: String] = [:]
        private var displayedLayout: Layout?
        private var displayedFontSize: Int?
        private var displayedNotes: [PDFInlineNote] = []
        private var displayedHighlights: [PDFInlineNote] = []
        private var ready = false
        private var paragraphWindow = PDFParagraphWindowBridge()
        private var noteBridge: HTMLNoteBridge?
        private var notePaperID: UUID?
        private var projectedNotes: [UUID: [NoteAnchor]] = [:]

        init(_ parent: PDFSentenceTextCanvas) { latest = parent }

        func makeView() -> WKWebView {
            let config = WKWebViewConfiguration.nonPersistent(allowContentJS: true)
            let hasNotes = latest.noteModel != nil
            let script =
                HTMLImagePreviewScript.source + "\n" + PDFSentenceTextCanvas.script
                + (hasNotes ? WebCanvasSupport.noteBundleScript : "")
            config.userContentController.installClient(
                handler: self, names: hasNotes ? ["sentence", "reader"] : ["sentence"], scripts: [script])
            let view = WKWebView(frame: .zero, configuration: config)
            view.navigationDelegate = self
            view.loadHTMLString(PDFSentenceTextCanvas.document, baseURL: nil)
            return view
        }

        func stop(_ view: WKWebView) {
            ready = false
            view.navigationDelegate = nil
            view.configuration.userContentController.removeClientHandlers(["sentence", "reader"])
            noteBridge?.stop()
            view.stopLoading()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            update(latest, view: webView)
        }

        func update(_ parent: PDFSentenceTextCanvas, view: WKWebView) {
            latest = parent
            guard ready else { return }
            let continuous = parent.layout == .paragraph ? parent.continuous : nil
            let paperID = parent.noteModel?.selectedPaperID
            let changedPaper = notePaperID != paperID
            if changedPaper {
                notePaperID = paperID
                noteBridge?.stop()
                noteBridge = parent.noteModel.map { HTMLNoteBridge(model: $0) }
                projectedNotes = [:]
                view.callClient(
                    "if(document.body.dataset.paperId) window.paperNotes?.reset(); document.body.dataset.paperId = paper",
                    ["paper": paperID?.uuidString ?? ""])
            }
            let leftDocument = continuous == nil && paragraphWindow.paperID != nil
            let changed =
                continuous == nil
                && (leftDocument || renderedSentences != parent.sentences || translated != parent.translations)
            let windowChanged =
                continuous.map { paragraphWindow.update($0, fontSize: parent.fontSize, view: view) } ?? false
            let layoutChanged = displayedLayout != parent.layout
            let paragraph = parent.layout == .paragraph
            let illustrations = paragraph ? parent.illustrations : []
            let illustrationsChanged = leftDocument || renderedIllustrations != illustrations
            if continuous == nil && (changed || layoutChanged || illustrationsChanged) {
                paragraphWindow = PDFParagraphWindowBridge()
                var arguments: [String: Any] = [
                    "rows": Self.rows(parent.sentences, translations: parent.translations, paragraph: paragraph),
                    "layout": parent.layout.rawValue, "figures": NSNull(),
                ]
                if illustrationsChanged {
                    arguments["figures"] = illustrations.map(Self.figure)
                    renderedIllustrations = illustrations
                }
                view.callClient("window.sentenceReader.render(rows, layout, figures)", arguments)
                renderedSentences = parent.sentences
                translated = parent.translations
            }
            var notes = parent.inlineNotes
            let editor = parent.noteModel?.pdfNoteEditor
            if let editor, editor.usesReflowMargin, editor.note.paperID == paperID,
                !notes.contains(where: { $0.id == editor.id })
            {
                notes.append(
                    PDFInlineNote(id: editor.id, anchors: editor.note.anchors, color: editor.note.dimension?.color))
            }
            if (changedPaper || changed || windowChanged || layoutChanged || displayedNotes != notes
                || displayedHighlights != parent.inlineHighlights)
                && (!displayedNotes.isEmpty || !notes.isEmpty
                    || !displayedHighlights.isEmpty || !parent.inlineHighlights.isEmpty)
            {
                let sentences =
                    continuous.map { $0.pages.sorted { $0.key < $1.key }.flatMap { $0.value.sentences } }
                    ?? parent.sentences
                let translations =
                    continuous.map { window in
                        window.pages.values.reduce(into: [String: String]()) {
                            $0.merge($1.translations) { _, new in new }
                        }
                    } ?? parent.translations
                let marks = Self.noteMarks(in: sentences, notes: notes, translations: translations)
                let highlights = Self.noteMarks(
                    in: sentences, notes: parent.inlineHighlights, translations: translations)
                view.callClient(
                    "window.sentenceReader.markNotes(marks, highlights, inlineEditor)",
                    ["marks": marks, "highlights": highlights, "inlineEditor": noteBridge != nil])
                if noteBridge != nil {
                    projectedNotes = Self.cardAnchors(
                        marks, sentences: sentences, translations: translations, paragraph: paragraph)
                }
                displayedNotes = notes
                displayedHighlights = parent.inlineHighlights
            }
            if let noteBridge {
                noteBridge.updatePDF(view, sidebarOpen: parent.sidebarOpen, projection: projectedNotes)
                if let editor, editor.usesReflowMargin, editor.note.paperID == paperID,
                    projectedNotes[editor.id] == nil,
                    let page = editor.note.anchors.first?.readingPageIndex,
                    let model = parent.noteModel,
                    continuous.map({ $0.pages[page] != nil })
                        ?? (model.pdfBilingual.pageIndex == page && !model.pdfBilingual.isLoading)
                {
                    Task { [weak self, weak model] in
                        guard let self, self.ready, self.notePaperID == paperID, self.projectedNotes[editor.id] == nil
                        else { return }
                        model?.useOriginalPDFNoteCard(for: editor.id)
                    }
                }
            }
            if changed || windowChanged || layoutChanged || displayedFontSize != parent.fontSize {
                view.callClient("window.sentenceReader.show(fontSize)", ["fontSize": parent.fontSize])
                displayedLayout = parent.layout
                displayedFontSize = parent.fontSize
            }
        }

        static func rows(_ sentences: [PDFSourceSentence], translations: [String: String], paragraph: Bool)
            -> [[String: String]]
        {
            sentences.compactMap { sentence in
                let translation = translations[sentence.id]
                guard paragraph || translation != nil else { return nil }
                return [
                    "id": sentence.id, "paragraph": paragraph ? sentence.readingParagraphID : sentence.paragraphID,
                    "en": sentence.text, "zh": translation ?? "",
                    "anchorable": sentence.characterRanges.isEmpty ? "" : "1",
                ]
            }
        }

        /// DOM ranges position cards only. All note writes use their verified original PDF anchors.
        private static func cardAnchors(
            _ marks: [[String: Any]], sentences: [PDFSourceSentence], translations: [String: String], paragraph: Bool
        ) -> [UUID: [NoteAnchor]] {
            let bySentence = Dictionary(grouping: marks) { $0["sentence"] as? String ?? "" }
            var result: [UUID: [NoteAnchor]] = [:]
            for sentence in sentences {
                for mark in bySentence[sentence.id] ?? [] {
                    guard let raw = mark["note"] as? String, let id = UUID(uuidString: raw),
                        let ranges = mark["ranges"] as? [[Int]]
                    else { continue }
                    let english = mark["language"] as? String == "en"
                    guard paragraph || !english,
                        let text = (english ? sentence.text : translations[sentence.id]) as NSString?
                    else { continue }
                    for range in ranges where range.count == 2 {
                        let (start, end) = (range[0], range[1])
                        guard start >= 0, start < end, end <= text.length else { continue }
                        let part = text.substring(with: NSRange(location: start, length: end - start))
                        result[id, default: []].append(
                            NoteAnchor(
                                key: sentence.id, target: english ? "source" : "translation",
                                text: part, start: start, end: end))
                    }
                }
            }
            return result
        }

        /// Intersections are computed in the immutable PDF character space. Reflowed text receives ink
        /// only when the overlapping glyphs also identify a unique substring of the rendered sentence.
        static func noteMarks(
            in sentences: [PDFSourceSentence], notes: [PDFInlineNote], translations: [String: String] = [:]
        ) -> [[String: Any]] {
            let byPage = Dictionary(grouping: sentences, by: \.pageIndex)
            var translatedSentences: [String: PDFSourceSentence] = [:]
            if notes.contains(where: { $0.anchors.contains { $0.pdfTranslationPageIndex != nil } }) {
                for sentence in sentences {
                    guard let text = translations[sentence.id] else { continue }
                    translatedSentences[NoteAnchor.pdfTranslationTarget(sentenceID: sentence.id, translation: text)] =
                        sentence
                }
            }
            var output: [[String: Any]] = []
            for note in notes {
                var hits: [String: [[Int]]] = [:]
                var chinese: [String: [[Int]]] = [:]
                for anchor in note.anchors {
                    if let page = anchor.pdfTranslationPageIndex {
                        guard let sentence = translatedSentences[anchor.target], sentence.pageIndex == page,
                            let text = translations[sentence.id] as NSString?, anchor.start >= 0,
                            anchor.end > anchor.start, anchor.end <= text.length,
                            text.substring(with: NSRange(location: anchor.start, length: anchor.end - anchor.start))
                                == anchor.text
                        else { continue }
                        chinese[sentence.id, default: []].append([anchor.start, anchor.end])
                        continue
                    }
                    guard let page = anchor.pdfPageIndex, anchor.start >= 0, anchor.end > anchor.start,
                        anchor.end - anchor.start == anchor.text.utf16.count
                    else { continue }
                    let source = NSRange(location: anchor.start, length: anchor.end - anchor.start)
                    for sentence in byPage[page] ?? [] {
                        let english = sentence.text as NSString
                        var sourceOffset = 0
                        for (runIndex, run) in sentence.characterRanges.enumerated() {
                            defer { sourceOffset += run.length }
                            let overlap = NSIntersectionRange(source, run)
                            guard overlap.length > 0 else { continue }
                            if hits[sentence.id] == nil { hits[sentence.id] = [] }
                            let piece = (anchor.text as NSString).substring(
                                with: NSRange(location: overlap.location - source.location, length: overlap.length))
                            if let mapped = sentence.renderedRanges {
                                guard mapped.count == sentence.characterRanges.count else { continue }
                                let field = mapped[runIndex]
                                guard field.location >= 0, field.location <= english.length, field.length > 0,
                                    field.length <= english.length - field.location, field.length <= run.length
                                else { continue }
                                let visible = NSIntersectionRange(
                                    overlap, NSRange(location: run.location, length: field.length))
                                guard visible.length > 0 else { continue }
                                let start = field.location + visible.location - run.location
                                if english.substring(with: NSRange(location: start, length: visible.length))
                                    == (piece as NSString).substring(to: visible.length)
                                {
                                    hits[sentence.id, default: []].append([start, start + visible.length])
                                }
                                continue
                            }
                            let offset = sourceOffset + overlap.location - run.location
                            let low = max(0, offset - runIndex)
                            let high = min(english.length, offset + runIndex)
                            guard low <= high else { continue }
                            var match: NSRange?
                            for start in low...high {
                                let remaining = english.length - start
                                var length = overlap.length
                                if length > remaining
                                    || english.substring(with: NSRange(location: start, length: length)) != piece
                                {
                                    guard NSMaxRange(overlap) == NSMaxRange(run),
                                        ["-", "‐", "\u{00ad}"].contains(String(piece.suffix(1))),
                                        length > 1, length - 1 <= remaining,
                                        english.substring(with: NSRange(location: start, length: length - 1))
                                            == String(piece.dropLast())
                                    else { continue }
                                    length -= 1
                                }
                                if match != nil {
                                    match = nil
                                    break
                                }
                                match = NSRange(location: start, length: length)
                            }
                            if let match { hits[sentence.id, default: []].append([match.location, NSMaxRange(match)]) }
                        }
                    }
                }
                for (language, entries) in [("en", hits), ("zh", chinese)] {
                    for (sentenceID, ranges) in entries {
                        output.append([
                            "note": note.id.uuidString, "sentence": sentenceID, "ranges": ranges,
                            "language": language, "color": note.color?.rawValue ?? "yellow",
                            "style": note.style?.rawValue ?? "highlight",
                        ])
                    }
                }
            }
            return output
        }

        static func figure(_ item: PDFReadingIllustration) -> [String: Any] {
            var result: [String: Any] = [
                "id": item.id, "label": item.label, "before": item.insertBeforeSentenceID ?? "",
                "presentation": item.presentation.rawValue,
            ]
            if let original = item.originalText {
                result["originalKind"] = original.kind.rawValue
                result["paragraphs"] = original.paragraphs
                return result
            }
            if let table = item.table {
                func runs(_ values: [PDFReadingTable.Run]) -> [[String: Any]] {
                    values.map {
                        ["text": $0.text, "baseline": $0.baseline.rawValue, "bold": $0.bold, "italic": $0.italic]
                    }
                }
                let styled: [[String: Any]] = table.styledCells.map {
                    ["row": $0.row, "column": $0.column, "runs": runs($0.runs)]
                }
                let headers: [[[String: Any]]] = table.headerRows.map { row in
                    row.map {
                        [
                            "text": $0.text, "column": $0.column, "rowSpan": $0.rowSpan,
                            "columnSpan": $0.columnSpan, "runs": runs($0.runs),
                        ]
                    }
                }
                var data: [String: Any] = [
                    "header": table.header, "rows": table.rows, "styledCells": styled, "headerRows": headers,
                ]
                if !table.sourceCellBounds.isEmpty, item.imagePNG != nil {
                    let s = item.sourceBounds
                    data["cellBounds"] = table.sourceCellBounds.map { boxes in
                        boxes.map {
                            [
                                ($0.minX - s.minX) / s.width, (s.maxY - $0.maxY) / s.height,
                                $0.width / s.width, $0.height / s.height,
                            ]
                        }
                    }
                    result["sourceWidth"] = s.width
                }
                result["table"] = data
                if data["cellBounds"] == nil { return result }
            }
            result["png"] = item.imagePNG?.base64EncodedString() ?? ""
            if item.presentation == .excerpt { result["sourceWidth"] = item.sourceBounds.width }
            if let data = item.imagePNG, data.count >= 24 {
                let dimensions = data.dropFirst(16).prefix(8)
                result["width"] = dimensions.prefix(4).reduce(0) { $0 * 256 + Int($1) }
                result["height"] = dimensions.suffix(4).reduce(0) { $0 * 256 + Int($1) }
            }
            return result
        }

        private func isDisplayed(_ id: String) -> Bool {
            if let continuous = latest.continuous {
                return continuous.pages.values.contains { $0.sentences.contains { $0.id == id } }
            }
            return latest.translations[id] != nil
                || (latest.layout == .paragraph && latest.sentences.contains { $0.id == id })
        }

        private func textSelection(_ event: [String: Any]) -> [PDFReflowTextSelection] {
            guard let pieces = event["pieces"] as? [[String: Any]] else { return [] }
            var result: [PDFReflowTextSelection] = []
            var seen = Set<String>()
            for piece in pieces {
                guard let id = piece["id"] as? String,
                    let language = piece["language"] as? String, language == "en" || language == "zh",
                    (result.first?.language ?? language) == language, seen.insert(id).inserted,
                    let start = piece["start"] as? Int, let end = piece["end"] as? Int,
                    let text = piece["text"] as? String, start >= 0, end > start
                else { return [] }
                let page = latest.continuous?.pages.values.first { $0.sentences.contains { $0.id == id } }
                guard latest.continuous == nil || page != nil,
                    let sentence = (page?.sentences ?? latest.sentences).first(where: { $0.id == id }),
                    !sentence.characterRanges.isEmpty,
                    let displayed = language == "en" ? sentence.text : (page?.translations ?? latest.translations)[id]
                else { return [] }
                let range = NSRange(location: start, length: end - start)
                let source = displayed as NSString
                guard end <= source.length, source.substring(with: range) == text else { return [] }
                result.append(.init(sentence: sentence, language: language, range: range, text: text))
            }
            return result
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard ready, message.frameInfo.isMainFrame, let event = message.body as? [String: Any] else { return }
            if message.name == "reader" {
                guard let model = latest.noteModel, model.mode == "original", model.pdfBilingual.isOpen,
                    let paperID = notePaperID, model.selectedPaperID == paperID,
                    event["paperID"] as? String == paperID.uuidString,
                    let view = message.webView
                else { return }
                noteBridge?.receive(event, view: view)
                return
            }
            if let stamp = event["paper"] as? String {
                guard let window = latest.continuous, stamp == window.paperID.uuidString,
                    event["revision"] as? Int == window.jumpRevision
                else { return }
                if let index = event["page"] as? Int, (0..<window.pageCount).contains(index) {
                    switch event["action"] as? String {
                    case "viewport":
                        window.onVisiblePage(index)
                        return
                    case "original":
                        window.onOpenOriginalPage(index)
                        return
                    default: break
                    }
                }
            } else if latest.continuous != nil {
                return
            }
            switch event["action"] as? String {
            case "annotate":
                let tool: PDFReflowSelectionAction
                switch event["tool"] as? String {
                case "note": tool = .note
                case "bookmark": tool = .bookmark
                case "mark":
                    guard let color = (event["color"] as? String).flatMap(AnnotationColor.init(rawValue:)),
                        let style = (event["style"] as? String).flatMap(AnnotationStyle.init(rawValue:)),
                        let removing = event["remove"] as? Bool
                    else { return }
                    tool = .mark(color: color, style: style, removing: removing)
                default: return
                }
                let selection = textSelection(event)
                guard !selection.isEmpty else { return }
                latest.onSelectionAction(tool, selection)
            case "note":
                if let raw = event["id"] as? String, let id = UUID(uuidString: raw),
                    latest.inlineNotes.contains(where: { $0.id == id })
                {
                    latest.onOpenNote(id)
                }
            case "openHighlight":
                if let raw = event["id"] as? String, let id = UUID(uuidString: raw),
                    latest.inlineHighlights.contains(where: { $0.id == id })
                {
                    latest.onOpenHighlight(id)
                }
            case "illustration", "copyTable":
                guard latest.layout == .paragraph, let id = event["id"] as? String,
                    let item = latest.continuous?.pages.values.lazy.compactMap({
                        $0.illustrations.first(where: { $0.id == id })
                    }).first ?? latest.illustrations.first(where: { $0.id == id })
                else { return }
                if event["action"] as? String == "illustration" {
                    latest.onRevealIllustration?(item)
                } else if let table = item.table {
                    let copied = latest.copyTableText(table.tabSeparatedText)
                    message.webView?.callClient(
                        "window.sentenceReader.tableCopied(id, copied)", ["id": id, "copied": copied])
                }
            case "selection":
                if let ids = event["ids"] as? [String], ids.allSatisfy({ isDisplayed($0) }) {
                    latest.onSelection(ids)
                    latest.onTextSelection(textSelection(event))
                }
            default: break
            }
        }
    }
}

extension PDFSentenceTextCanvas: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { context.coordinator.makeView() }
    func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.update(self, view: view) }
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) { coordinator.stop(view) }
}
