import Foundation

public enum AcademicWebSearchScope: String, Sendable, CaseIterable {
    case all, github, openreview
}

public struct AcademicWebHit: Sendable, Equatable, Codable {
    public let title: String
    public let source: String
    public let url: String
    public let summary: String
    public let stars: Int?
    public let updatedAt: String?
    public let sourceKind: String

    public init(
        title: String, source: String, url: String, summary: String, stars: Int? = nil, updatedAt: String? = nil
    ) {
        self.title = title
        self.source = source
        self.url = url
        self.summary = summary
        self.stars = stars
        self.updatedAt = updatedAt
        self.sourceKind = "external_web"
    }
}

public struct AcademicWebSearchReport: Sendable, Equatable {
    public let hits: [AcademicWebHit]
    public let notice: String?
    public init(hits: [AcademicWebHit], notice: String? = nil) {
        self.hits = hits
        self.notice = notice
    }
}

public protocol AcademicWebSearching: Sendable {
    func search(_ query: String, scope: AcademicWebSearchScope, limit: Int) async throws -> AcademicWebSearchReport
}

/// Keyless academic web extension searching GitHub (official implementations / checkpoints)
/// and OpenReview (peer reviews / rebuttals / venue submissions). Results are strictly tagged
/// as `external_web` references and never treated as primary paper evidence.
public struct AcademicWebSearch: AcademicWebSearching {
    public static let shared = AcademicWebSearch()
    private let transport: any HTTPTransport

    public init(transport: any HTTPTransport = NetworkTransport()) { self.transport = transport }

    private static let webSearchIntentRegex = try! NSRegularExpression(
        pattern:
            #"(?i)github|开源|代码仓|源码|官方代码|官方实现|复现|权重|huggingface|\brepo\b|openreview|审稿|评审意见|rebuttal|勘误|erratum|联网|网页搜索|\bweb\s*search\b"#
    )

    /// Only unlocks `search_web` in the Agent Harness when the reader explicitly asks for
    /// code repositories, reproductions, OpenReview reviews/rebuttals, or web lookup.
    public static func isRequested(in question: String) -> Bool {
        webSearchIntentRegex.firstMatch(in: question, range: NSRange(question.startIndex..., in: question)) != nil
    }

    public func search(
        _ query: String, scope: AcademicWebSearchScope = .all, limit: Int = 6
    ) async throws -> AcademicWebSearchReport {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return AcademicWebSearchReport(hits: []) }
        let bounded = max(1, min(limit, 10))
        let perSource = scope == .all ? max(2, (bounded + 1) / 2) : bounded

        let batches: [(hits: [AcademicWebHit], warning: String?)]
        switch scope {
        case .github: batches = [await fetchGitHub(query: trimmed, limit: perSource)]
        case .openreview: batches = [await fetchOpenReview(query: trimmed, limit: perSource)]
        case .all:
            async let gh = fetchGitHub(query: trimmed, limit: perSource)
            async let orw = fetchOpenReview(query: trimmed, limit: perSource)
            batches = await [gh, orw]
        }
        let hits = batches.flatMap(\.hits)
        let warnings = batches.compactMap(\.warning)
        if hits.isEmpty && !warnings.isEmpty { throw ReaderError.message(warnings.joined(separator: "；")) }
        let notice = warnings.isEmpty ? nil : "部分外部来源未完成：" + warnings.joined(separator: "；")
        return AcademicWebSearchReport(hits: Array(hits.prefix(bounded)), notice: notice)
    }

    private func fetchSource(
        name: String, base: String, query: [(String, String)], accept: String,
        statusMessage: (Int) -> String = { _ in "" }, parse: (Data) throws -> [AcademicWebHit]
    ) async -> (hits: [AcademicWebHit], warning: String?) {
        guard let url = DiscoveryHTTP.url(base, query: query) else { return ([], nil) }
        let request = DiscoveryHTTP.request(url, accept: accept, userAgent: "PageWise-AcademicReader/0.5", timeout: 8)
        do {
            let (data, response) = try await transport.data(for: request)
            guard (200...299).contains(response.statusCode) else {
                let custom = statusMessage(response.statusCode)
                return ([], custom.isEmpty ? "\(name) HTTP \(response.statusCode)" : custom)
            }
            return (try parse(data), nil)
        } catch is CancellationError {
            return ([], nil)
        } catch {
            return ([], "\(name) 暂不可达")
        }
    }

    private func fetchGitHub(query: String, limit: Int) async -> (hits: [AcademicWebHit], warning: String?) {
        struct Payload: Decodable {
            struct Repo: Decodable {
                let fullName, htmlURL: String
                let description, updatedAt: String?
                let stargazersCount: Int?
                enum CodingKeys: String, CodingKey {
                    case fullName = "full_name"
                    case htmlURL = "html_url"
                    case description
                    case stargazersCount = "stargazers_count"
                    case updatedAt = "updated_at"
                }
            }
            let items: [Repo]
        }
        return await fetchSource(
            name: "GitHub", base: "https://api.github.com/search/repositories",
            query: [("q", query), ("sort", "stars"), ("per_page", String(limit))],
            accept: "application/vnd.github+json",
            statusMessage: { $0 == 403 ? "GitHub 匿名限流" : "" },
            parse: { data in
                try JSONCoding.decode(Payload.self, from: data).items.prefix(limit).map { repo in
                    AcademicWebHit(
                        title: String(repo.fullName.prefix(160)), source: "GitHub", url: repo.htmlURL,
                        summary: String((repo.description ?? "").prefix(320)), stars: repo.stargazersCount,
                        updatedAt: repo.updatedAt.map { String($0.prefix(10)) })
                }
            })
    }

    private func fetchOpenReview(query: String, limit: Int) async -> (hits: [AcademicWebHit], warning: String?) {
        await fetchSource(
            name: "OpenReview", base: "https://api2.openreview.net/notes/search",
            query: [("query", query), ("limit", String(limit))], accept: "application/json"
        ) { data in
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let notes = json["notes"] as? [[String: Any]]
            else { return [] }
            return notes.prefix(limit).compactMap { note in
                guard let forum = note["forum"] as? String ?? note["id"] as? String,
                    let content = note["content"] as? [String: Any]
                else { return nil }
                let title = Self.extractOpenReviewField(content["title"]) ?? "OpenReview Submission"
                let abstract =
                    ["tldr", "abstract", "comment"].lazy.compactMap { Self.extractOpenReviewField(content[$0]) }.first
                    ?? ""
                let prefix = Self.extractOpenReviewField(content["venue"]).map { "[\($0)] " } ?? ""
                return AcademicWebHit(
                    title: String(title.prefix(200)), source: "OpenReview",
                    url: "https://openreview.net/forum?id=\(forum)", summary: String((prefix + abstract).prefix(360)))
            }
        }
    }

    private static func extractOpenReviewField(_ raw: Any?) -> String? {
        let value = (raw as? String) ?? ((raw as? [String: Any])?["value"] as? String)
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
