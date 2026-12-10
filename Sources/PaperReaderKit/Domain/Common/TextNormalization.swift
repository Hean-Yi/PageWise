import Foundation

/// Shared text normalization helpers and stop-word lists used across retrieval,
/// memory indexing, and preference matching to maintain a single source of truth.
public enum TextNormalization {
    /// Combined Chinese/English stop words for local note, memory, and brief lexical search.
    public static let commonStopWords: Set<String> = [
        "a", "an", "are", "as", "and", "the", "of", "at", "to", "on", "in", "for", "with", "is", "or",
        "was", "were", "it", "that", "this", "paper", "papers", "note", "notes", "my", "find", "about",
        "using", "what", "which", "how", "who", "does", "do", "did", "from", "by", "be", "have", "has",
        "的", "了", "和", "与", "在", "是", "会", "吗", "呢", "怎么", "如何", "什么", "是否", "为什么",
        "我", "你", "这", "中", "有", "对", "一个", "论文", "笔记", "研究", "阅读", "查找", "精读", "引用",
    ]

    /// Lightweight stop words for matching conditional reader preferences against user queries.
    public static let preferenceConditionStopWords: Set<String> = [
        "以后", "我", "你", "时", "当", "如果", "先", "的", "the", "when", "i", "a", "if", "for",
    ]

    /// Case- and width-folded alphanumeric projection for punctuation-tolerant quote/evidence matching.
    public static func alphanumericFolded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }

    /// Collapses contiguous whitespace/newlines into single spaces and trims both ends.
    public static func collapsedWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
