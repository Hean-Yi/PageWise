import Foundation

/// Public bibliographic services share cache entries across discovery surfaces, but observe separate cooldowns.
actor ScholarlyIndexes {
    enum Failure: LocalizedError {
        case invalidQuery
        case unavailable(PaperSearchSource)
        case http(PaperSearchSource, Int)
        case rateLimited(PaperSearchSource, Date)
        case browserVerification
        case unknownSeed, ambiguousTitle

        var errorDescription: String? {
            switch self {
            case .invalidQuery: "检索词无效。"
            case .unavailable(let source): "\(source.label) 暂时未能提供可读取的检索结果。"
            case .http(let source, let status): "\(source.label) 暂时无法完成检索（HTTP \(status)）。"
            case .rateLimited(let source, let until):
                "\(source.label) 暂时限制请求，可在 \(until.formatted(date: .omitted, time: .standard)) 后重试。"
            case .browserVerification: "DBLP 此次要求浏览器验证，暂时无法获取检索结果。"
            case .unknownSeed: "Semantic Scholar 尚未找到这篇论文的对应记录。"
            case .ambiguousTitle: "Semantic Scholar 中有多篇同名论文，需要 DOI 或 arXiv 编号来确定推荐依据。"
            }
        }
    }

    private let transport: any HTTPTransport
    private var retryAfter: [PaperSearchSource: Date] = [:]
    private var dblpVerificationUntil: Date?
    private var cache = BoundedTTLCache<URL, [PaperCandidate]>(limit: 64)
    private let sourceLock = KeyedAsyncLock<PaperSearchSource>()

    init(transport: any HTTPTransport = NetworkTransport()) { self.transport = transport }

    func crossref(_ query: String, limit: Int) async throws -> [PaperCandidate] {
        guard let (query, count) = try Self.parameters(query, limit: limit) else { return [] }
        var items = [
            ("rows", String(count)), ("select", "DOI,title,author,issued,relation,license,link,abstract"),
        ]
        let exactDOI = PaperCandidate.queryDOI(query)
        if let doi = exactDOI {
            items.append(("filter", "doi:" + doi))
        } else {
            items.append(("query.bibliographic", query))
            items.append(("filter", "type:journal-article,type:proceedings-article,type:posted-content"))
        }
        return try await records(
            DiscoveryHTTP.url("https://api.crossref.org/works", query: items, encodePlus: true),
            source: .crossref, limit: count
        ) { data in
            try JSONCoding.decode(CrossrefPage.self, from: data).message.items.map { row in
                guard let candidate = row.candidate, exactDOI == nil || candidate.doi == exactDOI else { return nil }
                return candidate
            }
        }
    }

    func dblp(_ query: String, limit: Int) async throws -> [PaperCandidate] {
        guard let (query, count) = try Self.parameters(query, limit: limit) else { return [] }
        return try await records(
            DiscoveryHTTP.url(
                "https://dblp.org/search/publ/api",
                query: [("q", query), ("format", "json"), ("h", String(count))], encodePlus: true),
            source: .dblp, limit: count
        ) { data in
            let hits = try JSONCoding.decode(DBLPPage.self, from: data).result.hits
            guard let rows = hits.hit else {
                guard hits.total == "0" else { throw Failure.unavailable(.dblp) }
                return []
            }
            return rows.map { $0.info?.candidate }
        }
    }

    func related(to seed: String, limit: Int) async throws -> [PaperCandidate] {
        guard limit > 0 else { return [] }
        guard let identifier = Self.recommendationID(seed) else { throw Failure.unknownSeed }
        guard let encoded = DiscoveryHTTP.encodePathSegment(identifier) else { throw Failure.invalidQuery }
        var components = URLComponents(string: "https://api.semanticscholar.org")!
        components.percentEncodedPath = "/recommendations/v1/papers/forpaper/" + encoded
        components.queryItems = [
            .init(name: "limit", value: String(min(limit, 40))),
            .init(name: "fields", value: "title,authors,year,externalIds,openAccessPdf,abstract"),
        ]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return try await records(components.url, source: .semanticScholar, limit: limit) { data in
            try JSONCoding.decode(ScholarRecommendations.self, from: data).recommendedPapers.map(\.candidate)
        }
    }

    func relatedByTitle(_ title: String, limit: Int) async throws -> [PaperCandidate] {
        guard let (title, count) = try Self.parameters(title, limit: limit) else { return [] }
        let results = try await records(
            DiscoveryHTTP.url(
                "https://api.semanticscholar.org/graph/v1/paper/search",
                query: [("query", title), ("limit", "10"), ("fields", "title")], encodePlus: true),
            source: .semanticScholar, limit: 10
        ) { data in
            try JSONCoding.decode(ScholarSearchPage.self, from: data).data.map(\.candidate)
        }
        let normalizedTitle = ArxivClient.normalized(title)
        let matches = results.filter { ArxivClient.normalized($0.title) == normalizedTitle }
        guard let match = matches.first else { throw Failure.unknownSeed }
        guard matches.count == 1 else { throw Failure.ambiguousTitle }
        return try await related(to: match.id, limit: count)
    }

    private static func parameters(_ input: String, limit: Int) throws -> (String, Int)? {
        let query = DiscoveryHTTP.collapseWhitespace(input)
        guard !query.isEmpty, limit > 0 else { return nil }
        guard query.utf8.count <= 4_096 else { throw Failure.invalidQuery }
        return (query, min(limit, 40))
    }

    static func recommendationID(_ value: String) -> String? {
        if let doi = PaperCandidate.queryDOI(value) { return "DOI:" + doi }
        let landing = PaperCandidate.publicationURL(value)
        var arxiv = value
        if value.lowercased().hasPrefix("arxiv:") { arxiv = String(value.dropFirst(6)) }
        if let landing, ["arxiv.org", "export.arxiv.org"].contains(landing.host), landing.path.hasPrefix("/abs/") {
            arxiv = String(landing.path.dropFirst(5))
        }
        if let id = PaperCandidate.arxivIdentifier(arxiv) {
            return "ARXIV:" + DiscoveryHTTP.stripArxivVersion(id)
        }
        let scholarID =
            if let landing, landing.host == "www.semanticscholar.org", landing.path.hasPrefix("/paper/") {
                String(landing.path.dropFirst(7))
            } else { value }
        guard scholarID.range(of: #"^[a-fA-F0-9]{40}$"#, options: .regularExpression) != nil else { return nil }
        return scholarID.lowercased()
    }

    private func records(
        _ url: URL?, source: PaperSearchSource, limit: Int, decode: (Data) throws -> [PaperCandidate?]
    ) async throws -> [PaperCandidate] {
        try Task.checkCancellation()
        guard let url else { throw Failure.invalidQuery }
        if let cached = cache.value(for: url) { return cached }
        try await sourceLock.acquire(source)
        defer { sourceLock.release(source) }
        try Task.checkCancellation()
        if let cached = cache.value(for: url) { return cached }
        if let until = retryAfter[source], until > Date() { throw Failure.rateLimited(source, until) }
        if source == .dblp, let until = dblpVerificationUntil, until > Date() { throw Failure.browserVerification }

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.data(for: DiscoveryHTTP.request(url, timeout: 12))
        } catch {
            try DiscoveryHTTP.rethrowIfCancelled(error)
            throw Failure.unavailable(source)
        }
        try Task.checkCancellation()
        guard response.url == url else { throw Failure.unavailable(source) }
        let retry = DiscoveryHTTP.retryDate(response.value(forHTTPHeaderField: "Retry-After"))
        if response.statusCode == 429 || (response.statusCode == 503 && retry != nil) {
            let until = max(retryAfter[source] ?? .distantPast, retry ?? Date().addingTimeInterval(60))
            retryAfter[source] = until
            throw Failure.rateLimited(source, until)
        }
        if response.statusCode == 404, source == .semanticScholar { throw Failure.unknownSeed }
        if source == .dblp, [200, 202, 403].contains(response.statusCode),
            response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/html") == true
        {
            dblpVerificationUntil = Date().addingTimeInterval(60)
            throw Failure.browserVerification
        }
        guard response.statusCode == 200 else { throw Failure.http(source, response.statusCode) }
        guard data.count <= 3_000_000, let rows = try? decode(data) else { throw Failure.unavailable(source) }
        let records = DiscoveryHTTP.deduplicate(rows.compactMap { $0?.verified }, limit: limit)
        guard rows.isEmpty || !records.isEmpty else { throw Failure.unavailable(source) }
        cache.insert(records, for: url)
        return records
    }
}

/// Read only explicit preprint identifiers and official landing pages from an index's relationship metadata.
private func indexedArxivID(_ raw: String) -> String? {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = value.lowercased()
    let prefix = "10.48550/arxiv."
    if lower.hasPrefix(prefix) { return PaperCandidate.arxivIdentifier(String(value.dropFirst(prefix.count))) }
    if lower.hasPrefix("arxiv:") { return PaperCandidate.arxivIdentifier(String(value.dropFirst(6))) }
    if let url = DiscoveryHTTP.cleanURL(value, schemes: ["http", "https"]) {
        if url.host == "arxiv.org", url.path.hasPrefix("/abs/") {
            return PaperCandidate.arxivIdentifier(String(url.path.dropFirst(5)))
        }
        if url.host == "doi.org", url.path.lowercased().hasPrefix("/" + prefix) {
            return PaperCandidate.arxivIdentifier(String(url.path.dropFirst(1 + prefix.count)))
        }
    }
    return PaperCandidate.arxivIdentifier(value)
}

private struct CrossrefPage: Decodable {
    let message: Message
    struct Message: Decodable { let items: [Record] }

    struct Record: Decodable {
        struct Author: Decodable {
            let given, family, name: String?
            var displayName: String? {
                if let name, !name.isEmpty { return name }
                let pieces = [given, family].compactMap { $0 }.filter { !$0.isEmpty }
                return pieces.isEmpty ? nil : pieces.joined(separator: " ")
            }
        }
        struct Issued: Decodable {
            let parts: [[Int?]]?
            enum CodingKeys: String, CodingKey { case parts = "date-parts" }
        }
        struct Relation: Decodable { let id: String? }
        struct License: Decodable {
            struct Start: Decodable { let timestamp: Double? }
            let url, version: String?
            let start: Start?
            enum CodingKeys: String, CodingKey {
                case url = "URL"
                case version = "content-version"
                case start
            }

            var coversPublishedVersion: Bool {
                guard version == "vor", let timestamp = start?.timestamp,
                    Date(timeIntervalSince1970: timestamp / 1000) <= Date(),
                    let url = url.flatMap({ DiscoveryHTTP.cleanURL($0, schemes: ["http", "https"], allowQuery: true) }),
                    ["creativecommons.org", "www.creativecommons.org"].contains(url.host),
                    url.path.range(
                        of:
                            #"^/(?:licenses/by(?:-nc)?(?:-sa|-nd)?/(?:[1-4]\.0|2\.5)(?:/[a-z]{2})?|publicdomain/zero/1\.0)/?$"#,
                        options: .regularExpression) != nil
                else { return false }
                return true
            }
        }
        struct FullTextLink: Decodable {
            let url, contentType, version: String?
            enum CodingKeys: String, CodingKey {
                case url = "URL"
                case contentType = "content-type"
                case version = "content-version"
            }
        }

        let doi, abstract: String?
        let title: [String]?
        let author: [Author]?
        let issued: Issued?
        let relation: [String: [Relation]]?
        let license: [License]?
        let link: [FullTextLink]?
        enum CodingKeys: String, CodingKey {
            case doi = "DOI"
            case title, author, issued, relation, license, link, abstract
        }

        var candidate: PaperCandidate? {
            guard let doi = doi.flatMap(PaperCandidate.normalizedDOI), let title = title?.first else { return nil }
            let arxivID =
                indexedArxivID(doi)
                ?? DiscoveryHTTP.singleUnique(
                    (relation?["has-preprint"] ?? []).compactMap { $0.id.flatMap(indexedArxivID) })
            let year = issued?.parts?.first?.first.flatMap { $0 }
            var paper = PaperCandidate(
                id: "https://doi.org/" + doi, title: DiscoveryHTTP.collapseWhitespace(title),
                authors: (author ?? []).compactMap(\.displayName).joined(separator: ", "),
                year: year.map(String.init) ?? "", source: .crossref, doi: doi, relatedArxivID: arxivID,
                abstract: abstract)
            if license?.contains(where: \.coversPublishedVersion) == true {
                for link in link ?? [] where link.version == "vor" && link.contentType == "application/pdf" {
                    paper.pdfURL = link.url.flatMap(URL.init(string:))
                    if let checked = OpenAccessPDFDownloader.verifiedURL(for: paper) {
                        paper.pdfURL = checked
                        return paper
                    }
                }
                paper.pdfURL = nil
            }
            return paper
        }
    }
}

// DBLP serializes one author or edition as an object/string, several as an array.
private struct OneOrMany<Element: Decodable>: Decodable {
    let values: [Element]
    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        values = try (try? value.decode([Element].self)) ?? [value.decode(Element.self)]
    }
}

private struct DBLPPage: Decodable {
    let result: Result
    struct Result: Decodable { let hits: Hits }
    struct Hits: Decodable {
        let total: String?
        let hit: [Hit]?
        enum CodingKeys: String, CodingKey {
            case total = "@total"
            case hit
        }
    }
    struct Hit: Decodable { let info: Record? }

    struct Record: Decodable {
        struct Author: Decodable {
            let name: String
            enum CodingKeys: String, CodingKey { case text }
            init(from decoder: any Decoder) throws {
                name =
                    try (try? decoder.singleValueContainer().decode(String.self))
                    ?? decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .text)
            }
        }
        struct Authors: Decodable { fileprivate let author: OneOrMany<Author>? }

        let title, key, year, doi: String?
        let authors: Authors?
        private let ee: OneOrMany<String>?

        var candidate: PaperCandidate? {
            guard let title else { return nil }
            let editions = ee?.values ?? []
            let editionDOIs = editions.compactMap { edition -> String? in
                guard let url = PaperCandidate.publicationURL(edition), url.host == "doi.org" else { return nil }
                return PaperCandidate.normalizedDOI(String(url.path.dropFirst()))
            }
            let doi = doi.flatMap(PaperCandidate.normalizedDOI) ?? DiscoveryHTTP.singleUnique(editionDOIs)
            guard let id = doi.map({ "https://doi.org/" + $0 }) ?? key.map({ "https://dblp.org/rec/" + $0 }) else {
                return nil
            }
            let arxivID = doi.flatMap(indexedArxivID) ?? DiscoveryHTTP.singleUnique(editions.compactMap(indexedArxivID))
            return PaperCandidate(
                id: id, title: title, authors: (authors?.author?.values ?? []).map(\.name).joined(separator: ", "),
                year: year ?? "", source: .dblp, doi: doi, relatedArxivID: arxivID)
        }
    }
}

private struct ScholarSearchPage: Decodable { let data: [ScholarRecord] }
private struct ScholarRecommendations: Decodable { let recommendedPapers: [ScholarRecord] }

struct ScholarRecord: Decodable {
    struct Author: Decodable { let name: String? }
    struct ExternalIDs: Decodable {
        let doi, arxiv: String?
        enum CodingKeys: String, CodingKey {
            case doi = "DOI"
            case arxiv = "ArXiv"
        }
    }
    struct OpenPDF: Decodable { let url: String? }

    let paperId, title, abstract: String?
    let authors: [Author]?
    let year: Int?
    let externalIds: ExternalIDs?
    let openAccessPdf: OpenPDF?

    var candidate: PaperCandidate? {
        guard let title, let paperId, paperId.range(of: #"^[0-9a-fA-F]{40}$"#, options: .regularExpression) != nil
        else { return nil }
        let doi = externalIds?.doi.flatMap(PaperCandidate.normalizedDOI)
        let arxivID = externalIds?.arxiv.flatMap(indexedArxivID) ?? doi.flatMap(indexedArxivID)
        return PaperCandidate(
            id: doi.map { "https://doi.org/" + $0 } ?? "https://www.semanticscholar.org/paper/" + paperId.lowercased(),
            title: title, authors: (authors ?? []).compactMap(\.name).joined(separator: ", "),
            year: year.map(String.init) ?? "", pdfURL: openAccessPdf?.url.flatMap(URL.init(string:)),
            source: .semanticScholar, doi: doi, relatedArxivID: arxivID, abstract: abstract)
    }
}
