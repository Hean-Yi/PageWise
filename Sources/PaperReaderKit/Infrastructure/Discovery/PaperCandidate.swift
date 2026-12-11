import Foundation
import PDFKit
import SwiftSoup

public enum PaperSearchSource: String, Sendable, CaseIterable {
    case arxiv, crossref, dblp, semanticScholar

    public var label: String {
        switch self {
        case .arxiv: "arXiv"
        case .crossref: "Crossref"
        case .dblp: "DBLP"
        case .semanticScholar: "Semantic Scholar"
        }
    }
}

public enum PaperSearchScope: String, Sendable, CaseIterable {
    case all, arxiv, crossref, dblp

    var sources: [PaperSearchSource] {
        switch self {
        case .all: [.arxiv, .crossref, .dblp]
        case .arxiv: [.arxiv]
        case .crossref: [.crossref]
        case .dblp: [.dblp]
        }
    }
}

public struct PaperCandidate: Identifiable, Sendable {
    public var id: String
    public var title: String
    public var displayTitle: String { PaperTitle.display(title) }
    public var authors: String
    public var year: String
    public var pdfURL: URL?
    /// A public copy found by an exact identifier lookup after the reader requested a download.
    var indexedCopy: IndexedOpenCopy?
    public var source: PaperSearchSource
    public var doi: String?
    public var abstractText: String?
    /// Explicit identifier supplied by a scholarly index for the corresponding preprint.
    public var relatedArxivID: String?
    public var alternateVersions: [PaperCandidate] = []
    public var indexedByDataCite = false

    public init(
        id: String, title: String, authors: String, year: String, pdfURL: URL? = nil,
        source: PaperSearchSource = .arxiv, doi: String? = nil, relatedArxivID: String? = nil, abstract: String? = nil
    ) {
        self.id = id
        self.title = title
        self.authors = authors
        self.year = year
        self.pdfURL = pdfURL
        self.source = source
        self.doi = doi
        self.relatedArxivID = relatedArxivID
        if let abstract, !abstract.isEmpty, abstract.utf8.count <= 48_000 {
            let plain = abstract.contains("<") ? (try? SwiftSoup.parseBodyFragment(abstract).text()) : abstract
            self.abstractText = plain.map(DiscoveryHTTP.collapseWhitespace)
        }
    }

    public var verified: Self? {
        guard var record = verifiedRecord else { return nil }
        record.alternateVersions = alternateVersions.compactMap(\.verifiedRecord)
        return record
    }

    public var landingURL: URL? { verifiedRecord.flatMap { URL(string: $0.id) } }
    public var landingPageLabel: String { Self.landingPageLabel(for: landingURL) }
    public static func landingPageLabel(for url: URL?) -> String { url?.host == "doi.org" ? "查看出版页" : "查看来源页" }
    public var canDownload: Bool { verifiedRecord?.pdfURL != nil }
    public var canAttemptDownload: Bool {
        guard let record = verifiedRecord else { return false }
        return record.pdfURL != nil || record.doi != nil || record.source == .semanticScholar
    }

    private var verifiedRecord: Self? {
        var record = self
        record.alternateVersions = []
        if source == .arxiv { return ArxivClient.verified(record) }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, title.utf8.count <= 2_000,
            authors.utf8.count <= 8_000, year.utf8.count <= 16,
            let url = Self.publicationURL(id), let host = url.host
        else { return nil }
        record.doi = doi.flatMap(Self.normalizedDOI)
        record.relatedArxivID = relatedArxivID.flatMap(Self.arxivIdentifier)
        switch host {
        case "doi.org":
            guard let identifier = Self.normalizedDOI(String(url.path.dropFirst())),
                doi == nil || record.doi == identifier
            else { return nil }
            record.doi = identifier
        case "dblp.org":
            guard source == .dblp,
                url.path.range(of: #"^/rec/[A-Za-z0-9_./-]+$"#, options: .regularExpression) != nil
            else { return nil }
        case "www.semanticscholar.org":
            guard source == .semanticScholar,
                url.path.range(of: #"^/paper/[a-fA-F0-9]{40}$"#, options: .regularExpression) != nil
            else { return nil }
        default: return nil
        }
        record.pdfURL = OpenAccessPDFDownloader.verifiedURL(for: record)
        return record
    }

    static func publicationURL(_ id: String) -> URL? {
        guard id.utf8.count <= 2_048 else { return nil }
        return DiscoveryHTTP.cleanURL(id)
    }

    static func queryDOI(_ value: String) -> String? {
        if let url = publicationURL(value), url.host == "doi.org" {
            return normalizedDOI(String(url.path.dropFirst()))
        }
        let raw = value.lowercased().hasPrefix("doi:") ? String(value.dropFirst(4)) : value
        return normalizedDOI(raw)
    }

    static func normalizedDOI(_ raw: String) -> String? {
        let doi = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard doi.utf8.count <= 1_024, !doi.contains("\\"), !doi.contains("%"),
            doi.range(of: #"^10\.[0-9]{4,9}/[^\s\p{C}?#]+$"#, options: .regularExpression) != nil
        else { return nil }
        return doi
    }

    static func arxivIdentifier(_ raw: String) -> String? {
        guard
            raw.range(
                of: #"^(?:[0-9]{4}\.[0-9]{4,5}|[A-Za-z-]+(?:\.[A-Za-z-]+)?/[0-9]{7})(?:v[1-9][0-9]*)?$"#,
                options: .regularExpression) != nil
        else { return nil }
        return raw
    }

    var preprintID: String? {
        if source == .arxiv, let url = URL(string: id), url.path.hasPrefix("/abs/") {
            return Self.arxivIdentifier(String(url.path.dropFirst(5)))
        }
        return relatedArxivID.flatMap(Self.arxivIdentifier)
    }

    var linkedPreprint: Self? {
        guard source != .arxiv, let identifier = preprintID else { return nil }
        return Self(
            id: "https://arxiv.org/abs/" + identifier, title: title, authors: authors, year: year,
            pdfURL: URL(string: "https://arxiv.org/pdf/" + identifier))
    }
}

public struct OnlineDiscoveryResult: Sendable {
    public let candidates: [PaperCandidate]
    public let notice: String?
    public init(candidates: [PaperCandidate], notice: String? = nil) {
        self.candidates = candidates
        self.notice = notice
    }
}

/// Bounded in-memory TTL cache with oldest-entry eviction shared by discovery actors.
struct BoundedTTLCache<Key: Hashable, Value> {
    private var entries: [Key: (expires: Date, value: Value)] = [:]
    let limit: Int
    let lifetime: TimeInterval

    init(limit: Int, lifetime: TimeInterval = 600) {
        self.limit = limit
        self.lifetime = lifetime
    }

    func value(for key: Key, now: Date = Date()) -> Value? {
        guard let entry = entries[key], entry.expires > now else { return nil }
        return entry.value
    }

    mutating func insert(_ value: Value, for key: Key, now: Date = Date()) {
        if entries[key] == nil, entries.count >= limit,
            let oldest = entries.min(by: { $0.value.expires < $1.value.expires })
        {
            entries.removeValue(forKey: oldest.key)
        }
        entries[key] = (now.addingTimeInterval(lifetime), value)
    }
}

/// Shared HTTP, URL, identifier and PDF file helpers for discovery clients.
enum DiscoveryHTTP {
    private static let pathAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~:"))

    static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func stripArxivVersion(_ id: String) -> String {
        id.replacingOccurrences(of: #"v[1-9][0-9]*$"#, with: "", options: .regularExpression)
    }

    static func singleUnique(_ values: [String]) -> String? {
        let unique = Set(values)
        return unique.count == 1 ? unique.first : nil
    }

    static func deduplicate(_ candidates: [PaperCandidate], limit: Int) -> [PaperCandidate] {
        var seen = Set<String>()
        return Array(candidates.filter { seen.insert($0.id).inserted }.prefix(limit))
    }

    static func encodePathSegment(_ value: String) -> String? {
        value.addingPercentEncoding(withAllowedCharacters: pathAllowed)
    }

    static func rethrowIfCancelled(_ error: Error) throws {
        try Task.checkCancellation()
        if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
    }

    static func cleanURL(_ raw: String, schemes: [String] = ["https"], allowQuery: Bool = false) -> URL? {
        guard let url = URL(string: raw), let scheme = url.scheme, schemes.contains(scheme),
            url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
            allowQuery || url.query == nil,
            !url.pathComponents.contains(".."), !url.pathComponents.contains(".")
        else { return nil }
        return url
    }

    static func url(_ base: String, query: [(String, String)], encodePlus: Bool = false) -> URL? {
        guard var components = URLComponents(string: base) else { return nil }
        components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        if encodePlus {
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return components.url
    }

    static func request(
        _ url: URL, accept: String = "application/json",
        userAgent: String? = "PageWise (+https://github.com/Hean-Yi/PageWise)", timeout: TimeInterval = 12
    ) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        return request
    }

    static func retryDate(_ header: String?, now: Date = Date()) -> Date? {
        guard let value = header?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = Double(value) {
            return now.addingTimeInterval(min(seconds, max(0, Date.distantFuture.timeIntervalSince(now))))
        }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss 'GMT'"
        return format.date(from: value)
    }

    static func moveVerifiedPDF(
        from file: URL, verifyDocument: Bool, invalidMessage: String
    ) throws -> URL {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard try handle.read(upToCount: 1_024)?.range(of: Data("%PDF-".utf8)) != nil else {
            throw ReaderError.message(invalidMessage)
        }
        if verifyDocument {
            guard let document = PDFDocument(url: file), !document.isLocked, document.pageCount > 0 else {
                throw ReaderError.message(invalidMessage)
            }
        }
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        do {
            try FileManager.default.moveItem(at: file, to: target)
            try Task.checkCancellation()
            return target
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }
}
