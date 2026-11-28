import Foundation

/// Pure BibTeX citation formatter and scholarly identifier extractor for local papers.
public enum BibTeXFormatter {
    public static func entry(for paper: Paper) -> String {
        let title = escape(paper.displayTitle)
        let source = paper.onlineSource
        let doi = extractDOI(from: paper.sourceURL)
        let arxivID = extractArxivID(from: source?.candidateID) ?? extractArxivID(from: paper.sourceURL)
        let year =
            extractYear(from: arxivID)
            ?? String(Calendar(identifier: .gregorian).component(.year, from: paper.addedAt))
        let key = citeKey(title: paper.displayTitle, year: year, fallbackID: paper.id)
        let entryType = (doi != nil) ? "article" : "misc"

        var fields: [(String, String)] = [
            ("title", "{\(title)}"),
            ("year", year),
        ]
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
        let body = fields.map { "  \($0.0) = {\($0.1)}" }.joined(separator: ",\n")
        return "@\(entryType){\(key),\n\(body)\n}"
    }

    /// Extracts a searchable arXiv ID or DOI from pasted clipboard text (URL or bare identifier).
    public static func extractOnlineQuery(from raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 512 else { return nil }
        if let arxiv = extractArxivID(from: text) {
            return arxiv
        }
        if let doi = extractDOI(from: text) {
            return doi
        }
        return nil
    }

    private static func extractArxivID(from text: String?) -> String? {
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

    private static func extractDOI(from text: String?) -> String? {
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
