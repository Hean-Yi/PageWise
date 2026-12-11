import CoreFoundation
import Foundation
import NaturalLanguage

enum PDFEnglishLineBreak {
    case space, joined, removeHyphen

    static func separator(after text: String, before next: String, spellings: Set<String>) -> Self {
        guard let last = text.last, let first = next.first else { return .space }
        if last == "\u{ad}" { return .removeHyphen }
        if "([{".contains(last) || ".,;:!?)]}".contains(first) { return .joined }
        guard "-‐‑".contains(last) else { return .space }
        let left = text.dropLast().reversed().prefix { $0.isLetter || $0.isNumber }.reversed()
        let right = next.prefix { $0.isLetter || $0.isNumber }
        guard !left.isEmpty, !right.isEmpty else {
            return text.dropLast().last?.isWhitespace == true ? .space : .joined
        }
        let prefix = String(left).lowercased()
        let suffix = right.lowercased()
        // Suspended compounds ("short- and long-term") retain the space before the conjunction.
        if ["and", "or"].contains(suffix), next.dropFirst(right.count).first != "-" { return .space }
        guard last != "‑", first.isLowercase, left.allSatisfy(\.isLetter), right.allSatisfy(\.isLetter) else {
            return .joined
        }
        if spellings.contains(prefix + "-" + suffix) { return .joined }
        let word = prefix + suffix
        if spellings.contains(word) { return .removeHyphen }
        if [
            "tion", "tions", "ation", "ations", "uation", "ments", "ment", "tive", "tives", "ity", "ities",
            "ing", "ously", "ization",
        ].contains(suffix) {
            return .removeHyphen
        }
        // A permissible break in an attested English word helps when this paper uses it only once.
        // When both halves are words, the publisher may have intended a compound.
        guard word.utf8.count <= 64, word.utf8.allSatisfy({ (97...122).contains($0) }),
            let vocabulary = NLEmbedding.wordEmbedding(for: .english), vocabulary.contains(word),
            !(vocabulary.contains(prefix) && vocabulary.contains(suffix))
        else { return .joined }
        let boundary = prefix.utf8.count
        let locale = Locale(identifier: "en_US") as CFLocale
        let permitted = CFStringGetHyphenationLocationBeforeIndex(
            word as CFString, boundary + 1, CFRange(location: 0, length: word.utf8.count), 0, locale, nil)
        return permitted == boundary ? .removeHyphen : .joined
    }

    static func append(_ next: String, to text: inout String, spellings: Set<String> = []) {
        if !text.isEmpty {
            switch separator(after: text, before: next, spellings: spellings) {
            case .space: text += " "
            case .removeHyphen: text.removeLast()
            case .joined: break
            }
        }
        text += next
    }
}

extension String {
    var pdfTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var containsUnreadablePDFGlyph: Bool {
        unicodeScalars.contains { $0 == "\u{fffd}" || $0.properties.generalCategory == .privateUse }
    }
}

extension CGRect {
    var isFiniteNonEmpty: Bool {
        !isNull && !isInfinite && !isEmpty && minX.isFinite && minY.isFinite && width.isFinite && height.isFinite
    }

    func horizontalOverlap(with other: CGRect) -> CGFloat {
        min(maxX, other.maxX) - max(minX, other.minX)
    }
}

extension Sequence {
    func clusterByBaseline(
        bounds: (Element) -> CGRect, tolerance: (CGRect, CGRect) -> CGFloat
    ) -> [[Element]] {
        let descending = sorted {
            let a = bounds($0)
            let b = bounds($1)
            return a.midY == b.midY ? a.minX < b.minX : a.midY > b.midY
        }
        var rows: [[Element]] = []
        for item in descending {
            if let first = rows.last?.first,
                abs(bounds(first).midY - bounds(item).midY) <= tolerance(bounds(first), bounds(item))
            {
                rows[rows.count - 1].append(item)
            } else {
                rows.append([item])
            }
        }
        return rows
    }
}
