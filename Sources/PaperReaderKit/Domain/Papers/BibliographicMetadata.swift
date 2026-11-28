import Foundation

/// Scholarly item classification aligned with BibTeX / CSL-JSON / Zotero conventions.
public enum BibliographicItemType: String, Codable, CaseIterable, Identifiable, Sendable {
    case article
    case inproceedings
    case preprint
    case book
    case thesis
    case misc

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .article: "期刊论文"
        case .inproceedings: "会议论文"
        case .preprint: "预印本"
        case .book: "书籍"
        case .thesis: "学位论文"
        case .misc: "其他文献"
        }
    }

    public var bibTeXType: String {
        switch self {
        case .article: "article"
        case .inproceedings: "inproceedings"
        case .preprint: "misc"
        case .book: "book"
        case .thesis: "phdthesis"
        case .misc: "misc"
        }
    }

    public var cslType: String {
        switch self {
        case .article: "article-journal"
        case .inproceedings: "paper-conference"
        case .preprint: "article"
        case .book: "book"
        case .thesis: "thesis"
        case .misc: "document"
        }
    }

    public static func fromBibTeXType(_ raw: String) -> Self {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "article": .article
        case "inproceedings", "conference", "proceedings": .inproceedings
        case "book", "inbook", "incollection": .book
        case "phdthesis", "mastersthesis", "thesis": .thesis
        case "unpublished", "preprint": .preprint
        default: .misc
        }
    }
}

/// Structured bibliographic metadata stored on a Paper without altering original PDF bytes or published pages.
public struct BibliographicMetadata: Codable, Sendable, Equatable {
    public var itemType: BibliographicItemType = .misc
    public var authors: [String] = []
    public var year: Int?
    public var venue: String?
    public var doi: String?
    public var arxivID: String?
    public var abstractText: String?
    public var citeKey: String?
    public var enrichedAt: Date?

    public init(
        itemType: BibliographicItemType = .misc,
        authors: [String] = [],
        year: Int? = nil,
        venue: String? = nil,
        doi: String? = nil,
        arxivID: String? = nil,
        abstractText: String? = nil,
        citeKey: String? = nil,
        enrichedAt: Date? = nil
    ) {
        self.itemType = itemType
        self.authors = Self.normalizeAuthors(authors)
        self.year = year
        self.venue = Self.trimmed(venue)
        self.doi = Self.trimmed(doi)?.lowercased()
        self.arxivID = Self.trimmed(arxivID)
        self.abstractText = Self.trimmed(abstractText)
        self.citeKey = Self.trimmed(citeKey)
        self.enrichedAt = enrichedAt
    }

    public var isEmpty: Bool {
        authors.isEmpty && year == nil && venue == nil && doi == nil && arxivID == nil
            && abstractText == nil && citeKey == nil && itemType == .misc
    }

    public var formattedAuthors: String {
        authors.joined(separator: ", ")
    }

    public var firstAuthor: String? {
        authors.first
    }

    public static func normalizeAuthors(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for item in raw {
            let clean = item.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                result.append(clean)
            }
        }
        return result
    }

    public static func parseAuthorList(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        // Split on BibTeX " and " or Chinese/English separators when not using "Last, First".
        let parts: [String]
        if trimmed.range(of: #"\s+and\s+"#, options: [.regularExpression, .caseInsensitive]) != nil {
            parts = trimmed.replacingOccurrences(
                of: #"\s+and\s+"#, with: "\n", options: [.regularExpression, .caseInsensitive]
            ).components(separatedBy: "\n")
        } else if trimmed.contains(";") || trimmed.contains("；") || trimmed.contains("、") {
            parts = trimmed.components(separatedBy: CharacterSet(charactersIn: ";；、"))
        } else {
            parts = trimmed.components(separatedBy: ",")
        }
        return normalizeAuthors(parts)
    }

    public static func from(candidate: PaperCandidate, enrichedAt: Date = Date()) -> Self {
        let authors = parseAuthorList(candidate.authors)
        let year = Int(candidate.year.trimmingCharacters(in: .whitespacesAndNewlines))
        let arxivID = candidate.preprintID ?? BibTeXFormatter.extractArxivID(from: candidate.id)
        let doi = candidate.doi ?? BibTeXFormatter.extractDOI(from: candidate.id)
        let itemType: BibliographicItemType
        switch candidate.source {
        case .arxiv:
            itemType = doi != nil ? .article : .preprint
        case .dblp:
            itemType = .inproceedings
        case .crossref, .semanticScholar:
            itemType = .article
        }
        return Self(
            itemType: itemType,
            authors: authors,
            year: year,
            venue: candidate.source == .arxiv ? "arXiv" : nil,
            doi: doi,
            arxivID: arxivID,
            abstractText: candidate.abstractText,
            enrichedAt: enrichedAt
        )
    }

    /// Extracts best scholarly lookup query (DOI > arXiv ID > title) from a local paper's metadata and first 2 pages.
    public static func lookupQuery(for paper: Paper) -> String {
        if let doi = paper.bibliographic?.doi ?? BibTeXFormatter.extractDOI(from: paper.sourceURL), !doi.isEmpty {
            return doi
        }
        if let arxiv = paper.bibliographic?.arxivID
            ?? BibTeXFormatter.extractArxivID(from: paper.onlineSource?.candidateID)
            ?? BibTeXFormatter.extractArxivID(from: paper.sourceURL),
            !arxiv.isEmpty
        {
            return arxiv
        }
        let frontBlocks = paper.blocks.filter { $0.sourcePage >= 0 && $0.sourcePage <= 1 }
        let frontText = frontBlocks.prefix(40).map(\.text).joined(separator: "\n")
        if let doi = BibTeXFormatter.extractDOI(from: frontText) {
            return doi
        }
        if let arxiv = BibTeXFormatter.extractArxivID(from: frontText) {
            return arxiv
        }
        return paper.displayTitle
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }
}
