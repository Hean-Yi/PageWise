import Foundation
import SwiftSoup

/// App-authored diagnoses can be shown to the reader or returned to a model without forwarding server text.
public enum ArxivQueryError: LocalizedError, Sendable {
    case http(status: Int, retryAfter: Date?)
    case cooldown(status: Int, until: Date)
    indirect case incompleteSearch(arxiv: ArxivQueryError, doiReturnedNoMatches: Bool)
    case network(URLError.Code)
    case invalidResponse
    case invalidQuery

    public var offersWebSearch: Bool {
        switch self {
        case .http(429, _), .http(500...599, _), .cooldown: true
        case .incompleteSearch(let arxiv, _): arxiv.offersWebSearch
        default: false
        }
    }

    var allowsMetadataFallback: Bool {
        switch self {
        case .http(429, _), .http(408, _), .http(500...599, _), .cooldown, .invalidResponse: true
        case .network(let code):
            [.timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost].contains(code)
        default: false
        }
    }

    public var canRefineQuery: Bool {
        switch self {
        case .invalidQuery, .http(400, _), .http(422, _): true
        case .incompleteSearch(let arxiv, let empty): empty || arxiv.canRefineQuery
        default: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .incompleteSearch(let arxiv, let empty):
            (empty ? "DataCite 的 arXiv 题名索引未命中。" : "DataCite 的 arXiv 题名索引暂时不可用。") + arxiv.localizedDescription
        case .cooldown(let status, let until):
            "上次 arXiv 请求返回 HTTP \(status)，本次仍在等待，未向 arXiv API 再发请求。" + Self.retryHint(until)
        case .http(let status, let retryAfter):
            switch status {
            case 400, 422: "arXiv 无法处理此检索式（HTTP \(status)），请调整关键词。"
            case 429:
                "arXiv 已限制请求频率（HTTP 429）。"
                    + (retryAfter.map(Self.retryHint) ?? "服务端未提供重试时间，应用会短暂等待。")
            case 408, 500...599:
                "arXiv 检索服务暂时不可用（HTTP \(status)）。" + (retryAfter.map(Self.retryHint) ?? "请稍后重试。")
            default: "arXiv 检索请求失败（HTTP \(status)）。"
            }
        case .network(let code):
            switch code {
            case .notConnectedToInternet, .dataNotAllowed: "设备当前无法联网，请检查网络连接后再检索 arXiv。"
            case .timedOut: "连接 arXiv 超时，请稍后重试。"
            case .networkConnectionLost: "连接 arXiv 时网络中断，请稍后重试。"
            case .cannotFindHost, .dnsLookupFailed: "无法解析 arXiv 的服务器地址，请检查网络或 DNS 设置。"
            case .cannotConnectToHost: "无法连接到 arXiv 服务器，请稍后重试。"
            default: "连接 arXiv 失败（网络错误 \(code.rawValue)）。"
            }
        case .invalidResponse: "arXiv 的响应格式异常，无法读取检索结果。"
        case .invalidQuery: "arXiv 无法处理此检索式，请调整关键词。"
        }
    }

    private static func retryHint(_ date: Date) -> String {
        let style = Date.FormatStyle(
            date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,
            time: .standard, locale: Locale(identifier: "zh_CN"))
        return "可在 \(date.formatted(style)) 后重试。"
    }
}

/// arXiv's legacy metadata API allows one connection and one request every three seconds across clients.
actor ArxivMetadataRequests {
    static let shared = ArxivMetadataRequests()
    private struct CacheEntry {
        let results: [PaperCandidate]
        let limit: Int
    }
    private enum Queue: Hashable, Sendable {
        case search(String)
        case doi, atom
    }

    private let spacing: Duration
    private var cache: BoundedTTLCache<String, CacheEntry>
    private let maxAutomaticWait: TimeInterval
    private let throttleDelay: TimeInterval
    private var earliestStart = ContinuousClock.now
    private var cooldown: (until: Date, status: Int)?
    private var doiRetryAt: Date?
    private let queueLock = KeyedAsyncLock<Queue>()

    init(
        spacing: Duration = .seconds(3), maxAutomaticWait: TimeInterval = 15, throttleDelay: TimeInterval = 30,
        cacheLifetime: Duration = .seconds(600)
    ) {
        self.spacing = spacing
        self.maxAutomaticWait = maxAutomaticWait
        self.throttleDelay = throttleDelay
        let seconds = Double(cacheLifetime.components.seconds) + Double(cacheLifetime.components.attoseconds) / 1e18
        self.cache = BoundedTTLCache(limit: 32, lifetime: seconds)
    }

    func results(
        for url: URL, using transport: any HTTPTransport, searchKey: String?, limit: Int, doiQuery: String? = nil
    ) async throws -> [PaperCandidate] {
        try Task.checkCancellation()
        guard let searchKey else {
            let results = try await lookup(url, doiQuery: doiQuery, limit: limit, transport: transport)
            try Task.checkCancellation()
            return results
        }
        if let cached = cachedResults(for: searchKey, limit: limit) { return cached }
        try await queueLock.acquire(.search(searchKey))
        defer { queueLock.release(.search(searchKey)) }
        try Task.checkCancellation()
        // A preceding caller may have filled this entry while this request was queued.
        if let cached = cachedResults(for: searchKey, limit: limit) { return cached }

        let results = try await lookup(url, doiQuery: doiQuery, limit: limit, transport: transport)
        try Task.checkCancellation()
        let selected = Array(results.prefix(limit))
        if !selected.isEmpty { cache.insert(CacheEntry(results: selected, limit: limit), for: searchKey) }
        return selected
    }

    private func lookup(_ url: URL, doiQuery: String?, limit: Int, transport: any HTTPTransport) async throws
        -> [PaperCandidate]
    {
        var doiReturnedNoMatches = false
        if let doiQuery {
            try await queueLock.acquire(.doi)
            defer { queueLock.release(.doi) }
            try Task.checkCancellation()
            if doiRetryAt.map({ $0 <= Date() }) ?? true {
                do {
                    let records = try await ArxivDOISearch.search(doiQuery, limit: limit, using: transport)
                    try Task.checkCancellation()
                    if !records.isEmpty { return records }
                    doiReturnedNoMatches = true
                } catch is CancellationError {
                    throw CancellationError()
                } catch ArxivDOISearch.Failure.rateLimited(let until) {
                    doiRetryAt = until
                } catch {
                    try Task.checkCancellation()
                }
            }
        }
        do {
            return try ArxivClient.parseMetadata(await data(for: url, using: transport))
        } catch let error as ArxivQueryError where doiQuery != nil {
            throw ArxivQueryError.incompleteSearch(arxiv: error, doiReturnedNoMatches: doiReturnedNoMatches)
        }
    }

    private func cachedResults(for key: String, limit: Int) -> [PaperCandidate]? {
        guard let entry = cache.value(for: key), entry.limit >= limit else { return nil }
        return Array(entry.results.prefix(limit))
    }

    private func data(for url: URL, using transport: any HTTPTransport) async throws -> Data {
        try await queueLock.acquire(.atom)
        defer { queueLock.release(.atom) }
        let request = DiscoveryHTTP.request(url, accept: "application/atom+xml", userAgent: nil, timeout: 90)
        for attempt in 1...3 {
            try await waitForSlot(maxWait: maxAutomaticWait)
            do {
                defer { earliestStart = .now + spacing }
                let (data, response) = try await transport.data(for: request)
                try Task.checkCancellation()
                guard response.url == url else { throw ArxivQueryError.invalidResponse }
                let status = response.statusCode
                if status == 200 {
                    guard data.count <= 2_000_000 else { throw ArxivQueryError.invalidResponse }
                    return data
                }
                let transient = [408, 429, 500, 502, 503, 504].contains(status)
                // arXiv may reply 429 without Retry-After. Back off across all callers in that case too.
                let retryAfter = Self.retryDate(response.value(forHTTPHeaderField: "Retry-After"))
                if status == 429 {
                    cooldown = (retryAfter ?? Date().addingTimeInterval(throttleDelay), status)
                    throw ArxivQueryError.http(status: status, retryAfter: retryAfter)
                } else if transient, let until = retryAfter {
                    cooldown = (until, status)
                }
                guard transient, attempt < 3 else { throw ArxivQueryError.http(status: status, retryAfter: retryAfter) }
            } catch let error as URLError {
                try Task.checkCancellation()
                if error.code == .cancelled { throw CancellationError() }
                guard [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code),
                    attempt < 3
                else { throw ArxivQueryError.network(error.code) }
            }
            earliestStart = .now + spacing * attempt
        }
        throw ArxivQueryError.invalidResponse
    }

    private func waitForSlot(maxWait: TimeInterval) async throws {
        try Task.checkCancellation()
        if let cooldown {
            let remaining = cooldown.until.timeIntervalSinceNow
            if remaining > 0 && (cooldown.status == 429 || remaining > maxWait) {
                throw ArxivQueryError.cooldown(status: cooldown.status, until: cooldown.until)
            }
            if remaining > 0 { earliestStart = max(earliestStart, .now + .seconds(remaining)) }
        }
        try await ContinuousClock().sleep(until: earliestStart)
        try Task.checkCancellation()
        self.cooldown = nil
    }

    static func retryDate(_ header: String?, now: Date = Date()) -> Date? {
        DiscoveryHTTP.retryDate(header, now: now)
    }
}

/// Pins an unversioned catalog record using the official abstract's identity and current version.
enum ArxivAbstractVersion {
    static func resolve(_ candidate: PaperCandidate, identifier: String, using transport: any HTTPTransport)
        async throws -> PaperCandidate
    {
        let url = URL(string: "https://arxiv.org/abs/" + identifier)!
        try Task.checkCancellation()
        let (data, response) = try await transport.data(for: URLRequest(url: url))
        try Task.checkCancellation()
        guard response.statusCode == 200, response.url == url, data.count <= 2_000_000,
            let html = String(data: data, encoding: .utf8)
        else { throw ReaderError.message("无法读取 arXiv 摘要页以确认论文版本。") }
        return try parse(html, candidate: candidate, identifier: identifier)
    }

    static func parse(_ html: String, candidate: PaperCandidate, identifier: String) throws -> PaperCandidate {
        let invalid = ReaderError.message("arXiv 摘要页未能确认这篇论文的版本。")
        let document = try SwiftSoup.parse(html)
        guard let head = document.head(),
            try head.select("meta[name=citation_arxiv_id]").attr("content") == identifier
        else { throw invalid }

        var versions = Set<String>()
        if let permalink = try head.select("meta[property=og:url]").first() {
            let value = try permalink.attr("content")
            if value != "https://arxiv.org/abs/" + identifier {
                guard let id = ArxivClient.versionedIdentifier(value), id.hasPrefix(identifier + "v") else {
                    throw invalid
                }
                versions.insert(id)
            }
        }
        // The current version is plain bold text. Earlier versions are links inside bold tags.
        for marker in try document.select(".submission-history strong, #submission-history strong") {
            let label = marker.ownText()
            if label.range(of: #"^\[v[1-9][0-9]*\]$"#, options: .regularExpression) != nil {
                versions.insert(identifier + label.dropFirst().dropLast())
            }
        }
        guard versions.count == 1, let id = versions.first else { throw invalid }
        let title = try head.select("meta[name=citation_title]").attr("content")
        let abstract = try document.select("blockquote.abstract").first()
        try abstract?.select(".descriptor").remove()
        let pinned = PaperCandidate(
            id: "https://arxiv.org/abs/" + id, title: title.isEmpty ? candidate.title : title,
            authors: candidate.authors, year: candidate.year, pdfURL: URL(string: "https://arxiv.org/pdf/" + id)!,
            abstract: try abstract?.text())
        guard let verified = ArxivClient.verified(pinned) else { throw invalid }
        return verified
    }
}

/// Searches DOI metadata deposited by arXiv and cross-checks each DOI against its arXiv landing URL.
enum ArxivDOISearch {
    enum Failure: LocalizedError {
        case unavailable
        case rateLimited(until: Date)

        var errorDescription: String? {
            switch self {
            case .unavailable: "DataCite 的 arXiv 元数据暂时不可用。"
            case .rateLimited: "DataCite 暂时限制了检索频率。"
            }
        }
    }

    static func search(_ query: String, limit: Int, using transport: any HTTPTransport) async throws -> [PaperCandidate]
    {
        try Task.checkCancellation()
        let limit = min(40, limit)
        let words = query.split { !$0.isLetter && !$0.isNumber }.prefix(16)
        guard limit > 0, !words.isEmpty else { return [] }
        let terms = words.map { "\"\($0)\"" }.joined(separator: " AND ")
        guard
            let url = DiscoveryHTTP.url(
                "https://api.datacite.org/dois",
                query: [
                    ("prefix", "10.48550"),
                    ("query", "titles.title:(\(terms)) OR descriptions.description:(\(terms))"),
                    ("sort", "relevance"), ("page[size]", String(limit)), ("disable-facets", "true"),
                    ("fields[dois]", "doi,titles,creators,publicationYear,url,version,relatedIdentifiers,descriptions"),
                ])
        else { throw ArxivQueryError.invalidQuery }
        let request = DiscoveryHTTP.request(url, accept: "application/vnd.api+json", userAgent: nil, timeout: 20)
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch {
            try DiscoveryHTTP.rethrowIfCancelled(error)
            throw Failure.unavailable
        }
        try Task.checkCancellation()
        guard response.url == url else { throw Failure.unavailable }
        if response.statusCode == 429 {
            let until = DiscoveryHTTP.retryDate(response.value(forHTTPHeaderField: "Retry-After"))
            throw Failure.rateLimited(until: until ?? Date().addingTimeInterval(60))
        }
        guard response.statusCode == 200, data.count <= 2_000_000,
            let page = try? JSONCoding.decode(Page.self, from: data)
        else { throw Failure.unavailable }
        let candidates = DiscoveryHTTP.deduplicate(page.data.compactMap(\.candidate), limit: limit)
        guard page.data.isEmpty || !candidates.isEmpty else { throw Failure.unavailable }
        return candidates
    }

    private struct Page: Decodable { let data: [Record] }

    private struct Record: Decodable {
        struct Attributes: Decodable {
            struct Title: Decodable { let title: String, titleType: String? }
            struct RelatedIdentifier: Decodable {
                let relatedIdentifier, relatedIdentifierType, relationType: String?
            }
            struct Creator: Decodable {
                let name: String
                let givenName, familyName: String?
                var displayName: String {
                    if let givenName, let familyName, !givenName.isEmpty, !familyName.isEmpty {
                        return givenName + " " + familyName
                    }
                    return name
                }
            }
            struct Description: Decodable { let description, descriptionType: String? }

            let doi, url, version: String?
            let titles: [Title]?
            let creators: [Creator]?
            let publicationYear: Int?
            let relatedIdentifiers: [RelatedIdentifier]?
            let descriptions: [Description]?
        }

        let id, type: String
        let attributes: Attributes

        var candidate: PaperCandidate? {
            let prefix = "10.48550/arxiv."
            let doi = id.lowercased()
            guard type == "dois", doi.hasPrefix(prefix), attributes.doi?.lowercased() == doi,
                let landing = attributes.url.flatMap({ DiscoveryHTTP.cleanURL($0, schemes: ["https", "http"]) }),
                landing.host == "arxiv.org", landing.path.hasPrefix("/abs/"),
                let title = attributes.titles?.first(where: { $0.titleType == nil })?.title,
                let year = attributes.publicationYear, (1000...9999).contains(year)
            else { return nil }

            let identifier = String(doi.dropFirst(prefix.count))
            let landingID = String(landing.path.dropFirst(5))
            let base = DiscoveryHTTP.stripArxivVersion(landingID)
            guard base.lowercased() == identifier else { return nil }
            var resolved = landingID
            if let version = attributes.version {
                guard let number = Int(version), number > 0, String(number) == version else { return nil }
                resolved = base + "v" + version
                guard base == landingID || resolved == landingID else { return nil }
            }
            guard let pdf = URL(string: "https://arxiv.org/pdf/" + resolved) else { return nil }
            var record = PaperCandidate(
                id: "https://arxiv.org/abs/" + resolved, title: DiscoveryHTTP.collapseWhitespace(title),
                authors: (attributes.creators ?? []).map(\.displayName).joined(separator: ", "),
                year: String(year), pdfURL: pdf,
                abstract: attributes.descriptions?.first(where: { $0.descriptionType == "Abstract" })?.description)
            record.doi = DiscoveryHTTP.singleUnique(
                (attributes.relatedIdentifiers ?? []).compactMap { link in
                    guard link.relatedIdentifierType == "DOI",
                        ["IsVersionOf", "IsPreprintOf", "IsIdenticalTo"].contains(link.relationType),
                        let doi = link.relatedIdentifier.flatMap(PaperCandidate.normalizedDOI),
                        !doi.hasPrefix(prefix)
                    else { return nil }
                    return doi
                })
            record.indexedByDataCite = true
            return ArxivClient.verified(record)
        }
    }
}
