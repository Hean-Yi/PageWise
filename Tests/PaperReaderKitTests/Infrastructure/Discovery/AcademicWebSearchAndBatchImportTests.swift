import Foundation
import Testing

@testable import PaperReaderKit

private final class MockWebTransport: HTTPTransport, @unchecked Sendable {
    let handler: @Sendable (URLRequest) throws -> (Data, Int)
    init(_ handler: @escaping @Sendable (URLRequest) throws -> (Data, Int)) { self.handler = handler }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, code) = try handler(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        return (data, response)
    }

    func stream(for request: URLRequest, onChunk: @escaping @Sendable (Data) async throws -> Void)
        async throws -> HTTPURLResponse
    {
        let (data, response) = try await self.data(for: request)
        try await onChunk(data)
        return response
    }
}

@Test func academicWebSearchIntentGateIsStrictlyOnDemand() {
    #expect(AcademicWebSearch.isRequested(in: "帮我查一下这篇论文的官方 GitHub 开源代码"))
    #expect(AcademicWebSearch.isRequested(in: "查一下 OpenReview 上的审稿意见和 rebuttal"))
    #expect(AcademicWebSearch.isRequested(in: "有没有开源实现或复现权重？"))
    #expect(!AcademicWebSearch.isRequested(in: "帮我总结这篇论文的核心贡献"))
    #expect(!AcademicWebSearch.isRequested(in: "对比这两篇关于注意力的论文"))
}

@Test func academicWebSearchParsesGitHubAndOpenReviewAndHandlesPartialOutage() async throws {
    let transport = MockWebTransport { request in
        let host = request.url?.host ?? ""
        if host.contains("github") {
            let json = """
                {"items":[{"full_name":"Dao-AILab/flash-attention","html_url":"https://github.com/Dao-AILab/flash-attention","description":"Fast and memory-efficient exact attention","stargazers_count":18000,"updated_at":"2026-11-01T00:00:00Z"}]}
                """
            return (Data(json.utf8), 200)
        }
        return (Data(), 503)
    }
    let search = AcademicWebSearch(transport: transport)
    let report = try await search.search("FlashAttention", scope: .all, limit: 4)
    #expect(report.hits.count == 1)
    #expect(report.hits[0].source == "GitHub")
    #expect(report.hits[0].sourceKind == "external_web")
    #expect(report.hits[0].stars == 18000)
    #expect(report.notice?.contains("OpenReview") == true)
}

@Test func toolArgumentsParseBatchPrepareImportAndSearchWeb() throws {
    let limits = AgentLimits()
    let single = try AgentToolArguments.parse(
        name: "prepare_import", json: #"{"candidate_id":"c1"}"#, limits: limits)
    #expect(single == .prepareImport(candidateIDs: ["c1"], autoStart: false, shelfID: nil))

    let shelfID = UUID()
    let batch = try AgentToolArguments.parse(
        name: "prepare_import",
        json: #"{"candidate_ids":["c1","c2","c1"],"auto_start":true,"shelf_id":"\#(shelfID.uuidString)"}"#,
        limits: limits)
    #expect(batch == .prepareImport(candidateIDs: ["c1", "c2"], autoStart: true, shelfID: shelfID))

    let web = try AgentToolArguments.parse(
        name: "search_web", json: #"{"query":"FlashAttention","source":"github","limit":4}"#, limits: limits)
    #expect(web == .searchWeb("FlashAttention", scope: .github, limit: 4))
}
