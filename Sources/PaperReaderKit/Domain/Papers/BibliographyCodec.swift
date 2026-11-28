import Foundation

/// Parsed BibTeX record for Zotero / Better BibTeX interoperability.
public struct ImportedBibTeXRecord: Sendable, Equatable {
    public var citeKey: String
    public var title: String
    public var metadata: BibliographicMetadata
    public var sourceURL: String?
    public var tags: [String]
    public var localPDFPaths: [String]

    public init(
        citeKey: String,
        title: String,
        metadata: BibliographicMetadata,
        sourceURL: String? = nil,
        tags: [String] = [],
        localPDFPaths: [String] = []
    ) {
        self.citeKey = citeKey
        self.title = title
        self.metadata = metadata
        self.sourceURL = sourceURL
        self.tags = tags
        self.localPDFPaths = localPDFPaths
    }
}

/// Pure Swift BibTeX importer and CSL-JSON exporter (zero external dependencies).
public enum BibliographyCodec {
    // MARK: - BibTeX Parser (supports Zotero & Better BibTeX)

    public static func parseBibTeX(_ raw: String) -> [ImportedBibTeXRecord] {
        let chars = Array(raw)
        let count = chars.count
        var index = 0
        var records: [ImportedBibTeXRecord] = []

        while index < count {
            guard chars[index] == "@" else {
                index += 1
                continue
            }
            index += 1
            let typeStart = index
            while index < count, chars[index].isLetter || chars[index].isNumber {
                index += 1
            }
            let entryType = String(chars[typeStart..<index]).lowercased()
            skipWhitespace(chars, &index)
            guard index < count, chars[index] == "{" || chars[index] == "(" else { continue }
            let openDelim = chars[index]
            let closeDelim: Character = openDelim == "{" ? "}" : ")"
            index += 1

            if entryType == "comment" || entryType == "preamble" || entryType == "string" {
                skipBalanced(chars, &index, open: openDelim, close: closeDelim)
                continue
            }

            skipWhitespace(chars, &index)
            let keyStart = index
            while index < count, chars[index] != ",", chars[index] != closeDelim, !chars[index].isWhitespace {
                index += 1
            }
            let citeKey = String(chars[keyStart..<index]).trimmingCharacters(in: .whitespacesAndNewlines)
            skipWhitespace(chars, &index)
            if index < count, chars[index] == "," { index += 1 }

            var fields: [String: String] = [:]
            while index < count {
                skipWhitespace(chars, &index)
                if index >= count || chars[index] == closeDelim {
                    if index < count { index += 1 }
                    break
                }
                let nameStart = index
                while index < count,
                    chars[index].isLetter || chars[index].isNumber || chars[index] == "_" || chars[index] == "-"
                {
                    index += 1
                }
                let fieldName = String(chars[nameStart..<index]).lowercased()
                skipWhitespace(chars, &index)
                guard !fieldName.isEmpty, index < count, chars[index] == "=" else {
                    while index < count, chars[index] != ",", chars[index] != closeDelim { index += 1 }
                    if index < count, chars[index] == "," { index += 1 }
                    continue
                }
                index += 1
                skipWhitespace(chars, &index)
                let value = readFieldValue(chars, &index, stopAt: closeDelim)
                if !value.isEmpty {
                    fields[fieldName] = unescapeBibTeX(value)
                }
                skipWhitespace(chars, &index)
                if index < count, chars[index] == "," { index += 1 }
            }

            guard let title = fields["title"]?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
                continue
            }
            let authors = fields["author"].map(BibliographicMetadata.parseAuthorList) ?? []
            let year = fields["year"].flatMap { Int($0.filter(\.isNumber).prefix(4)) }
            let venue = fields["booktitle"] ?? fields["journal"] ?? fields["publisher"]
            let doi =
                fields["doi"].flatMap { BibTeXFormatter.extractDOI(from: $0) }
                ?? fields["url"].flatMap { BibTeXFormatter.extractDOI(from: $0) }
            let arxivID =
                fields["eprint"].flatMap { BibTeXFormatter.extractArxivID(from: $0) ?? $0 }
                ?? fields["url"].flatMap { BibTeXFormatter.extractArxivID(from: $0) }
            let keywords = parseKeywords(fields["keywords"] ?? fields["tags"])
            let pdfPaths = parseBetterBibTeXFiles(fields["file"])
            var itemType = BibliographicItemType.fromBibTeXType(entryType)
            if itemType == .misc, arxivID != nil, doi == nil {
                itemType = .preprint
            }

            let metadata = BibliographicMetadata(
                itemType: itemType,
                authors: authors,
                year: year,
                venue: venue,
                doi: doi,
                arxivID: arxivID,
                abstractText: fields["abstract"],
                citeKey: citeKey.isEmpty ? nil : citeKey,
                enrichedAt: Date()
            )
            records.append(
                ImportedBibTeXRecord(
                    citeKey: citeKey,
                    title: title,
                    metadata: metadata,
                    sourceURL: fields["url"],
                    tags: keywords,
                    localPDFPaths: pdfPaths
                ))
        }
        return records
    }

    // MARK: - CSL-JSON Exporter (compatible with Zotero / Pandoc / Typst)

    public static func encodeCSLJSON(papers: [Paper], tagsByPaper: [String: [String]] = [:]) throws -> Data {
        var items: [[String: Any]] = []
        for paper in papers {
            let meta = paper.bibliographic
            let id = meta?.citeKey ?? BibTeXFormatter.citeKey(for: paper)
            var item: [String: Any] = [
                "id": id,
                "type": (meta?.itemType ?? (meta?.doi != nil ? .article : .misc)).cslType,
                "title": paper.displayTitle,
            ]
            if let authors = meta?.authors, !authors.isEmpty {
                item["author"] = authors.map(cslAuthor(from:))
            }
            if let year = meta?.year {
                item["issued"] = ["date-parts": [[year]]]
            }
            if let venue = meta?.venue, !venue.isEmpty {
                item["container-title"] = venue
            }
            if let doi = meta?.doi ?? BibTeXFormatter.extractDOI(from: paper.sourceURL) {
                item["DOI"] = doi
            }
            if let url = paper.sourceURL, !url.isEmpty {
                item["URL"] = url
            }
            if let abstract = meta?.abstractText ?? paper.onlineSource?.abstractText, !abstract.isEmpty {
                item["abstract"] = abstract
            }
            if let tags = tagsByPaper[paper.id.uuidString], !tags.isEmpty {
                item["keyword"] = tags.joined(separator: ", ")
            }
            items.append(item)
        }
        return try JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted, .sortedKeys])
    }

    private static func cslAuthor(from name: String) -> [String: String] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(",") {
            let parts = trimmed.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty {
                return ["family": parts[0], "given": parts[1]]
            }
        }
        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.count >= 2, let family = words.last {
            let given = words.dropLast().joined(separator: " ")
            return ["family": family, "given": given]
        }
        return ["literal": trimmed]
    }

    // MARK: - Helpers

    private static func skipWhitespace(_ chars: [Character], _ index: inout Int) {
        while index < chars.count, chars[index].isWhitespace { index += 1 }
    }

    private static func skipBalanced(_ chars: [Character], _ index: inout Int, open: Character, close: Character) {
        var depth = 1
        while index < chars.count, depth > 0 {
            if chars[index] == open { depth += 1 } else if chars[index] == close { depth -= 1 }
            index += 1
        }
    }

    private static func readFieldValue(_ chars: [Character], _ index: inout Int, stopAt closeDelim: Character) -> String
    {
        guard index < chars.count else { return "" }
        if chars[index] == "{" {
            index += 1
            let start = index
            var depth = 1
            while index < chars.count, depth > 0 {
                if chars[index] == "{" { depth += 1 } else if chars[index] == "}" { depth -= 1 }
                if depth > 0 { index += 1 }
            }
            let result = String(chars[start..<index])
            if index < chars.count, chars[index] == "}" { index += 1 }
            return result
        } else if chars[index] == "\"" {
            index += 1
            let start = index
            var escaped = false
            while index < chars.count {
                let c = chars[index]
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    break
                }
                index += 1
            }
            let result = String(chars[start..<index])
            if index < chars.count, chars[index] == "\"" { index += 1 }
            return result
        } else {
            let start = index
            while index < chars.count, chars[index] != ",", chars[index] != closeDelim {
                index += 1
            }
            return String(chars[start..<index]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func unescapeBibTeX(_ raw: String) -> String {
        var value =
            raw
            .replacingOccurrences(of: #"\{|\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\&", with: "&")
            .replacingOccurrences(of: "\\%", with: "%")
            .replacingOccurrences(of: "\\_", with: "_")
        value = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseKeywords(_ raw: String?) -> [String] {
        guard let raw, !raw.isEmpty else { return [] }
        let parts = raw.components(separatedBy: CharacterSet(charactersIn: ",;，；\n"))
        var seen: Set<String> = []
        var result: [String] = []
        for part in parts {
            let clean = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean.lowercased()).inserted else { continue }
            result.append(clean)
        }
        return result
    }

    /// Parses Zotero / Better BibTeX `file = {desc:/path/to/paper.pdf:application/pdf;...}` entries.
    private static func parseBetterBibTeXFiles(_ raw: String?) -> [String] {
        guard let raw, !raw.isEmpty else { return [] }
        let entries = raw.components(separatedBy: ";")
        var paths: [String] = []
        for entry in entries {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.components(separatedBy: ":")
            let candidate: String
            if parts.count >= 3 {
                // Format: description:path:mime/type
                candidate = parts[1..<(parts.count - 1)].joined(separator: ":")
            } else {
                candidate = trimmed
            }
            let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.lowercased().hasSuffix(".pdf") {
                paths.append(clean)
            }
        }
        return paths
    }
}
