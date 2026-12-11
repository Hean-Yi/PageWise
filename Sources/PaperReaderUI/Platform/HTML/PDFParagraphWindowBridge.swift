import PaperReaderKit
import WebKit

extension PDFParagraphPage {
    func outlineElement(for item: PaperNavigationItem) -> String? {
        guard item.sourcePage == index else { return nil }
        if let range = item.sourceRange,
            let sentence = sentences.first(where: {
                $0.characterRanges.contains { NSIntersectionRange($0, range).length > 0 }
            })
        {
            return sentence.id
        }
        guard let point = item.sourcePoint else { return nil }
        func distance(to rect: CGRect) -> CGFloat {
            hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY))
        }
        var candidates = illustrations.map { (id: $0.id, distance: distance(to: $0.sourceBounds)) }
        for sentence in sentences {
            for box in sentence.rects where box.count == 4 {
                candidates.append(
                    (sentence.id, distance(to: CGRect(x: box[0], y: box[1], width: box[2], height: box[3]))))
            }
        }
        return candidates.min { $0.distance < $1.distance }?.id
    }
}

/// Send only page deltas to the shared reading surface. In particular, new translations do not resend PNGs.
@MainActor struct PDFParagraphWindowBridge {
    private(set) var paperID: UUID?
    private var pages: [Int: PDFParagraphPage] = [:]
    private var jumpRevision: Int?
    private var fontSize: Int?
    private var pageCount = 0

    mutating func update(_ window: PDFSentenceTextCanvas.Continuous, fontSize: Int, view: WKWebView) -> Bool {
        let reset = paperID != window.paperID || pageCount != window.pageCount
        if reset { pages.removeAll() }
        let removed = pages.keys.filter { window.pages[$0] == nil }
        var updates: [[String: Any]] = []
        for (index, page) in window.pages where page != pages[index] {
            var entry: [String: Any] = [
                "index": index, "notice": page.notice ?? "",
                "rows": PDFSentenceTextCanvas.Coordinator.rows(
                    page.sentences, translations: page.translations, paragraph: true),
            ]
            if page.illustrations != pages[index]?.illustrations {
                entry["figures"] = page.illustrations.map(PDFSentenceTextCanvas.Coordinator.figure)
            }
            updates.append(entry)
        }
        guard
            reset || !removed.isEmpty || !updates.isEmpty || jumpRevision != window.jumpRevision
                || self.fontSize != fontSize
        else { return false }
        let element = window.outlineItem.flatMap { window.pages[window.targetPage]?.outlineElement(for: $0) }
        view.callClient(
            "window.sentenceReader.pageWindow(paper, count, updates, removed, target, revision, size, element)",
            [
                "paper": window.paperID.uuidString, "count": window.pageCount, "updates": updates, "removed": removed,
                "target": window.targetPage, "revision": window.jumpRevision, "size": fontSize,
                "element": element ?? "",
            ])
        pages = window.pages
        paperID = window.paperID
        pageCount = window.pageCount
        jumpRevision = window.jumpRevision
        self.fontSize = fontSize
        return true
    }
}
