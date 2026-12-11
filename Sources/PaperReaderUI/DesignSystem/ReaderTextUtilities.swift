import PaperReaderKit
import SwiftUI

/// Left-aligned wrapping flow layout shared by topic shelf chips and paper tag chips.
struct FlowLayout: Layout {
    var columnSpacing: CGFloat = 4
    var rowSpacing: CGFloat = 2

    func makeCache(subviews: Subviews) -> [CGSize] { subviews.map { $0.sizeThatFits(.unspecified) } }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) -> CGSize {
        let width =
            proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? cache.reduce(0) { $0 + $1.width } + CGFloat(max(0, cache.count - 1)) * columnSpacing
        return CGSize(width: width, height: arrange(cache, width: width) { _, _ in })
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
        arrange(cache, width: bounds.width) { index, frame in
            subviews[index].place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    @discardableResult
    func arrange(_ sizes: [CGSize], width: CGFloat, place: (Int, CGRect) -> Void) -> CGFloat {
        var origin = CGPoint.zero
        var rowHeight: CGFloat = 0
        for (index, size) in sizes.enumerated() {
            let itemWidth = min(size.width, width)
            if origin.x > 0 && origin.x + itemWidth > width {
                origin.x = 0
                origin.y += rowHeight + rowSpacing
                rowHeight = 0
            }
            place(index, CGRect(origin: origin, size: CGSize(width: itemWidth, height: size.height)))
            origin.x += itemWidth + columnSpacing
            rowHeight = max(rowHeight, size.height)
        }
        return origin.y + rowHeight
    }
}

struct SearchMatchText: View {
    private let text: String
    private let matches: [Range<String.Index>]
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    init(_ text: String, query: String?) {
        self.init(text, matches: SearchTermMatches.ranges(in: text, query: query))
    }

    init(_ text: String, matches: [Range<String.Index>]) {
        self.text = text
        self.matches = matches
    }

    var body: Text {
        guard !matches.isEmpty else { return Text(verbatim: text) }
        var value = AttributedString(text)
        for match in matches {
            guard let range = Range(match, in: value) else { continue }
            value[range].backgroundColor = ReaderTheme.searchHighlight
            value[range].foregroundColor = ReaderTheme.ink
            if differentiateWithoutColor { value[range].underlineStyle = .single }
        }
        return Text(value)
    }
}

/// A bounded, plain-text sidebar label. The full note uses the reading editor's Markdown and math renderer.
@MainActor enum ReadingNoteSummary {
    private static let cache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 256
        return cache
    }()
    // Earlier close-reading formats put these field names in ordinary or bold paragraphs.
    private static let fieldNames: Set<String> = ["一句话概括", "段落作用", "通俗解释", "关键概念", "核心论点", "审读"]

    private static func cached(_ key: String, build: () -> String) -> String {
        let nsKey = key as NSString
        if let value = cache.object(forKey: nsKey) { return value as String }
        let value = build()
        cache.setObject(value as NSString, forKey: nsKey)
        return value
    }

    /// The notebook index leads with prose. Result cards elsewhere may use the heading as their label.
    static func bodyExcerpt(_ markdown: String) -> String {
        let prefix = String(markdown.prefix(4_096))
        return cached("b:" + prefix) {
            guard let parsed = try? AttributedString(markdown: prefix) else { return "" }
            for (intent, range) in parsed.runs[\.presentationIntent] where intent?.components.first?.kind == .paragraph
            {
                let paragraph = parsed[range]
                guard
                    paragraph.runs.contains(where: {
                        $0.link == nil && paragraph[$0.range].characters.contains { !$0.isWhitespace }
                    })
                else { continue }
                let words = prose(in: paragraph)
                if !words.isEmpty { return words.count > 180 ? String(words.prefix(179)) + "…" : words }
            }
            return ""
        }
    }

    private static func prose(in paragraph: AttributedSubstring) -> String {
        let words = String(paragraph.characters).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if fieldNames.contains(words) { return "" }
        if let colon = words.firstIndex(where: { $0 == "：" || $0 == ":" }) {
            let label = words[..<colon].trimmingCharacters(in: .whitespaces)
            let body = words[words.index(after: colon)...]
            if fieldNames.contains(label) { return body.trimmingCharacters(in: .whitespaces) }
            // With no space after **标签：**, CommonMark can leave the emphasis markers as literal text.
            if label.hasPrefix("**"), body.hasPrefix("**"), fieldNames.contains(String(label.dropFirst(2))) {
                return body.dropFirst(2).trimmingCharacters(in: .whitespaces)
            }
        }
        if let run = paragraph.runs.first, run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
            let label = String(paragraph[run.range].characters)
            if fieldNames.contains(label), words.hasPrefix(label + " ") {
                return String(words.dropFirst(label.count + 1))
            }
        }
        return words
    }

    static func text(_ markdown: String) -> String {
        let prefix = String(markdown.prefix(640))
        return cached("t:" + prefix) {
            let line =
                prefix.split(whereSeparator: \.isNewline).lazy
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty && !$0.hasPrefix("```") && !$0.hasPrefix("~~~") && $0 != "---" } ?? ""
            return excerpt((try? AttributedString(markdown: line)).map { String($0.characters) } ?? line)
        }
    }

    static func excerpt(_ text: String) -> String {
        let normalized = text.prefix(640).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return normalized.count > 80 ? String(normalized.prefix(79)) + "…" : normalized
    }
}
