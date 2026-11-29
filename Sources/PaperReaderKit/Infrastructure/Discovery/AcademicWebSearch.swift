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
        title: String, source: String, url: String, summary: String,
        stars: Int? = nil, updatedAt: String? = nil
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

    public init(transport: any HTTPTransport = NetworkTransport()) {
        self.transport = transport
    }

    private static let webSearchIntentRegex = try! NSRegularExpression(
        pattern:
            #"(?i)github|开源|代码仓|源码|官方代码|官方实现|复现|权重|huggingface|\brepo\b|openreview|审稿|评审意见|rebuttal|勘误|erratum|联网|网页搜索|\bweb\s*search\b"#
    )

    /// Only unlocks `search_web` in the Agent Harness when the reader explicitly asks for
    /// code repositories, reproductions, OpenReview reviews/rebuttals, or web lookup.
    public static func isRequested(in question: String) -> Bool {
        webSearchIntentRegex.firstMatch(
            in: question, range: NSRange(question.startIndex..., in: question)) != nil
    }

    public func search(
        _ query: String, scope: AcademicWebSearchScope = .all, limit: Int = 6
    ) async throws -> AcademicWebSearchReport {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return AcademicWebSearchReport(hits: []) }
        let bounded = max(1, min(limit, 10))
        let perSource = scope == .all ? max(2, (bounded + 1) / 2) : bounded

        var hits: [AcademicWebHit] = []
        var warnings: [String] = []

        switch scope {
        case .github:
            let gh = await fetchGitHub(query: trimmed, limit: perSource)
            hits.append(contentsOf: gh.hits)
            if let note = gh.warning { warnings.append(note) }
        case .openreview:
            let orw = await fetchOpenReview(query: trimmed, limit: perSource)
            hits.append(contentsOf: orw.hits)
            if let note = orw.warning { warnings.append(note) }
        case .all:
            async let ghTask = fetchGitHub(query: trimmed, limit: perSource)
            async let orTask = fetchOpenReview(query: trimmed, limit: perSource)
            let gh = await ghTask
            let orw = await orTask
            hits.append(contentsOf: gh.hits)
            hits.append(contentsOf: orw.hits)
            if let note = gh.warning { warnings.append(note) }
            if let note = orw.warning { warnings.append(note) }
        }

        if hits.isEmpty && !warnings.isEmpty {
            throw ReaderError.message(warnings.joined(separator: "；"))
        }
        let notice = warnings.isEmpty ? nil : "部分外部来源未完成：" + warnings.joined(separator: "；")
        return AcademicWebSearchReport(hits: Array(hits.prefix(bounded)), notice: notice)
    }

    private func fetchGitHub(query: String, limit: Int) async -> (hits: [AcademicWebHit], warning: String?) {
        var components = URLComponents(string: "https://api.github.com/search/repositories")
        components?.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "sort", value: "stars"),
            URLQueryItem(name: "per_page", value: String(limit)),
        ]
        guard let url = components?.url else { return ([], nil) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("PageWise-AcademicReader/0.5", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await transport.data(for: request)
            guard (200...299).contains(response.statusCode) else {
                let reason = response.statusCode == 403 ? "GitHub 匿名限流" : "GitHub HTTP \(response.statusCode)"
                return ([], reason)
            }
            struct Payload: Decodable {
                struct Repo: Decodable {
                    let fullName: String
                    let htmlURL: String
                    let description: String?
                    let stargazersCount: Int?
                    let updatedAt: String?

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
            let decoded = try JSONDecoder().decode(Payload.self, from: data)
            let mapped = decoded.items.prefix(limit).map { repo in
                AcademicWebHit(
                    title: String(repo.fullName.prefix(160)),
                    source: "GitHub",
                    url: repo.htmlURL,
                    summary: String((repo.description ?? "").prefix(320)),
                    stars: repo.stargazersCount,
                    updatedAt: repo.updatedAt.map { String($0.prefix(10)) })
            }
            return (Array(mapped), nil)
        } catch is CancellationError {
            return ([], nil)
        } catch {
            return ([], "GitHub 暂不可达")
        }
    }

    private func fetchOpenReview(query: String, limit: Int) async -> (hits: [AcademicWebHit], warning: String?) {
        var components = URLComponents(string: "https://api2.openreview.net/notes/search")
        components?.queryItems = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        guard let url = components?.url else { return ([], nil) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("PageWise-AcademicReader/0.5", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await transport.data(for: request)
            guard (200...299).contains(response.statusCode) else {
                return ([], "OpenReview HTTP \(response.statusCode)")
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let notes = json["notes"] as? [[String: Any]]
            else { return ([], nil) }
            var results: [AcademicWebHit] = []
            for note in notes.prefix(limit) {
                guard let forum = note["forum"] as? String ?? note["id"] as? String,
                    let content = note["content"] as? [String: Any]
                else { continue }
                let title = Self.extractOpenReviewField(content["title"]) ?? "OpenReview Submission"
                let abstract =
                    Self.extractOpenReviewField(content["tldr"])
                    ?? Self.extractOpenReviewField(content["abstract"])
                    ?? Self.extractOpenReviewField(content["comment"])
                    ?? ""
                let venue = Self.extractOpenReviewField(content["venue"])
                let prefix = venue.map { "[\($0)] " } ?? ""
                results.append(
                    AcademicWebHit(
                        title: String(title.prefix(200)),
                        source: "OpenReview",
                        url: "https://openreview.net/forum?id=\(forum)",
                        summary: String((prefix + abstract).prefix(360)),
                        stars: nil,
                        updatedAt: nil))
            }
            return (results, nil)
        } catch is CancellationError {
            return ([], nil)
        } catch {
            return ([], "OpenReview 暂不可达")
        }
    }

    private static func extractOpenReviewField(_ raw: Any?) -> String? {
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let dict = raw as? [String: Any], let value = dict["value"] as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }
}
