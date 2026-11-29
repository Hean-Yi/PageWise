import Foundation

/// Citation export style for single or batch paper references.
public enum CitationStyle: String, CaseIterable, Sendable {
    case bibTeX = "BibTeX"
    case apa = "APA"
    case ieee = "IEEE"
    case gb7714 = "GB/T 7714"
}

/// Pure BibTeX & academic citation formatter and scholarly identifier extractor for local papers.
public enum BibTeXFormatter {
    public static func citation(for paper: Paper, style: CitationStyle, tags: [String] = []) -> String {
        switch style {
        case .bibTeX:
            return entry(for: paper, tags: tags)
        case .apa:
            return formatAPA(paper)
        case .ieee:
            return formatIEEE(paper)
        case .gb7714:
            return formatGB7714(paper)
        }
    }

    public static func citations(
        for papers: [Paper], style: CitationStyle, tagsByPaper: [String: [String]] = [:]
    ) -> String {
        papers.map { paper in
            citation(for: paper, style: style, tags: tagsByPaper[paper.id.uuidString] ?? [])
        }.joined(separator: style == .bibTeX ? "\n\n" : "\n")
    }

    private static func resolvedYear(for paper: Paper) -> String {
        let meta = paper.bibliographic
        let arxivID =
            meta?.arxivID
            ?? extractArxivID(from: paper.onlineSource?.candidateID)
            ?? extractArxivID(from: paper.sourceURL)
        return meta?.year.map(String.init)
            ?? extractYear(from: arxivID)
            ?? String(Calendar(identifier: .gregorian).component(.year, from: paper.addedAt))
    }

    private static func formatAPA(_ paper: Paper) -> String {
        let meta = paper.bibliographic
        let authors = (meta?.authors ?? []).filter { !$0.isEmpty }
        let authorText = authors.isEmpty ? "Unknown Author" : authors.joined(separator: ", ")
        let year = resolvedYear(for: paper)
        let title = paper.displayTitle
        var parts = ["\(authorText) (\(year)). \(title)."]
        if let venue = meta?.venue, !venue.isEmpty { parts.append("\(venue).") }
        if let doi = meta?.doi ?? extractDOI(from: paper.sourceURL) {
            parts.append("https://doi.org/\(doi)")
        } else if let url = paper.sourceURL, !url.isEmpty {
            parts.append(url)
        }
        return parts.joined(separator: " ")
    }

    private static func formatIEEE(_ paper: Paper) -> String {
        let meta = paper.bibliographic
        let authors = (meta?.authors ?? []).filter { !$0.isEmpty }
        let authorText = authors.isEmpty ? "Unknown Author" : authors.joined(separator: ", ")
        let year = resolvedYear(for: paper)
        let title = paper.displayTitle
        var parts = ["\(authorText), \"\(title),\""]
        if let venue = meta?.venue, !venue.isEmpty { parts.append("\(venue),") }
        parts.append("\(year).")
        if let doi = meta?.doi ?? extractDOI(from: paper.sourceURL) {
            parts.append("doi: \(doi).")
        }
        return parts.joined(separator: " ")
    }

    private static func formatGB7714(_ paper: Paper) -> String {
        let meta = paper.bibliographic
        let authors = (meta?.authors ?? []).filter { !$0.isEmpty }
        let authorText: String
        if authors.isEmpty {
            authorText = "佚名"
        } else if authors.count > 3 {
            authorText = authors.prefix(3).joined(separator: ", ") + ", et al"
        } else {
            authorText = authors.joined(separator: ", ")
        }
        let year = resolvedYear(for: paper)
        let typeCode = (meta?.itemType == .inproceedings) ? "C" : "J"
        let title = paper.displayTitle
        var text = "\(authorText). \(title)[\(typeCode)]. "
        if let venue = meta?.venue, !venue.isEmpty {
            text += "\(venue), \(year)."
        } else {
            text += "\(year)."
        }
        if let doi = meta?.doi ?? extractDOI(from: paper.sourceURL) {
            text += " DOI:\(doi)."
        }
        return text
    }
    public static func entry(for paper: Paper, tags: [String] = []) -> String {
        let meta = paper.bibliographic
        let title = escape(paper.displayTitle)
        let source = paper.onlineSource
        let doi = meta?.doi ?? extractDOI(from: paper.sourceURL)
        let arxivID =
            meta?.arxivID
            ?? extractArxivID(from: source?.candidateID)
            ?? extractArxivID(from: paper.sourceURL)
        let year =
            meta?.year.map(String.init)
            ?? extractYear(from: arxivID)
            ?? String(Calendar(identifier: .gregorian).component(.year, from: paper.addedAt))
        let key = meta?.citeKey ?? citeKey(for: paper, year: year)
        let entryType: String
        if let explicit = meta?.itemType, explicit != .misc {
            entryType = explicit.bibTeXType
        } else {
            entryType = (doi != nil) ? "article" : "misc"
        }

        var fields: [(String, String)] = [
            ("title", "{\(title)}")
        ]
        if let authors = meta?.authors, !authors.isEmpty {
            fields.append(("author", authors.map(escape).joined(separator: " and ")))
        }
        fields.append(("year", year))
        if let venue = meta?.venue, !venue.isEmpty {
            let venueKey = entryType == "inproceedings" ? "booktitle" : "journal"
            fields.append((venueKey, escape(venue)))
        }
        if let arxivID {
            fields.append(("eprint", arxivID))
            fields.append(("archivePrefix", "arXiv"))
        }
        if let doi {
            fields.append(("doi", doi))
        }
        if let url = paper.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
            fields.append(("url", escape(url)))
        }
        if !tags.isEmpty {
            fields.append(("keywords", tags.map(escape).joined(separator: ", ")))
        }
        let body = fields.map { "  \($0.0) = {\($0.1)}" }.joined(separator: ",\n")
        return "@\(entryType){\(key),\n\(body)\n}"
    }

    public static func entries(for papers: [Paper], tagsByPaper: [String: [String]] = [:]) -> String {
        papers.map { paper in
            entry(for: paper, tags: tagsByPaper[paper.id.uuidString] ?? [])
        }.joined(separator: "\n\n")
    }

    public static func citeKey(for paper: Paper, year: String? = nil) -> String {
        let resolvedYear =
            year
            ?? paper.bibliographic?.year.map(String.init)
            ?? extractYear(
                from: paper.bibliographic?.arxivID
                    ?? extractArxivID(from: paper.onlineSource?.candidateID)
                    ?? extractArxivID(from: paper.sourceURL))
            ?? String(Calendar(identifier: .gregorian).component(.year, from: paper.addedAt))
        if let firstAuthor = paper.bibliographic?.firstAuthor {
            let surname =
                firstAuthor
                .split(whereSeparator: { $0.isWhitespace || $0 == "," })
                .last
                .map { String($0).lowercased().filter { $0.isASCII && $0.isLetter } }
            if let surname, surname.count >= 2 {
                let suffix = String(paper.id.uuidString.prefix(4)).lowercased()
                return "\(surname)\(resolvedYear)\(suffix)"
            }
        }
        return citeKey(title: paper.displayTitle, year: resolvedYear, fallbackID: paper.id)
    }

    /// Extracts a searchable arXiv ID or DOI from pasted clipboard text (URL or bare identifier).
    public static func extractOnlineQuery(from raw: String) -> String? {
        extractOnlineQueries(from: raw).first
    }

    /// Extracts multiple arXiv IDs or DOIs (Magic Wand batch paste: newline, comma, or space separated).
    public static func extractOnlineQueries(from raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4096 else { return [] }
        let tokens = trimmed.components(separatedBy: CharacterSet(charactersIn: "\n\r,;，； \t"))
        var seen: Set<String> = []
        var queries: [String] = []
        for token in tokens {
            let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            let found = extractArxivID(from: clean) ?? extractDOI(from: clean)
            if let found, seen.insert(found.lowercased()).inserted {
                queries.append(found)
            }
        }
        if queries.isEmpty {
            if let arxiv = extractArxivID(from: trimmed) { return [arxiv] }
            if let doi = extractDOI(from: trimmed) { return [doi] }
        }
        return queries
    }

    public static func extractArxivID(from text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        let patterns = [
            #"(?i)arxiv\.org/(?:abs|pdf|html)/([0-9]{4}\.[0-9]{4,5}(?:v\d+)?|[a-z\-]+(?:\.[A-Z]{2})?/[0-9]{7}(?:v\d+)?)"#,
            #"(?i)\barxiv[:\s]+([0-9]{4}\.[0-9]{4,5}(?:v\d+)?)"#,
            #"^([0-9]{4}\.[0-9]{4,5}(?:v\d+)?)$"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
                let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                let range = Range(match.range(at: 1), in: text)
            {
                return String(text[range])
            }
        }
        return nil
    }

    public static func extractDOI(from text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        let pattern = #"(?i)(?:https?://(?:dx\.)?doi\.org/|doi:\s*)?(10\.\d{4,9}/[^\s\"<>\]\)]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;"))
    }

    private static func extractYear(from arxivID: String?) -> String? {
        guard let arxivID, arxivID.count >= 4, let yy = Int(arxivID.prefix(2)) else { return nil }
        return String(2000 + yy)
    }

    private static func citeKey(title: String, year: String, fallbackID: UUID) -> String {
        let stopWords: Set<String> = ["a", "an", "the", "on", "of", "for", "in", "to", "with", "and"]
        let words = title.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 && !stopWords.contains($0) && $0.allSatisfy(\.isASCII) }
        let stem = words.first ?? "paper"
        let suffix = String(fallbackID.uuidString.prefix(4)).lowercased()
        return "\(stem)\(year)\(suffix)"
    }

    private static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\", with: "\\textbackslash{}")
            .replacingOccurrences(of: "&", with: "\\&")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}
