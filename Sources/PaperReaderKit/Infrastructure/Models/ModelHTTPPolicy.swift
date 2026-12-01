import Foundation

/// Shared HTTP retry policy, `Retry-After` parsing, and status-code error mapping for
/// `ModelClient`, `AgentClient`, and `ChatCompletionStream`.
enum ModelHTTPPolicy {
    struct RetrySignal: Error {
        let delayMilliseconds: Int
    }

    static func withTransientRetries<T>(
        maxRetries: Int,
        exhaustedMessage: String = "模型服务暂时不可用，重试后仍未恢复。",
        operation: (_ canRetry: Bool) async throws -> T
    ) async throws -> T {
        let bounded = max(0, min(3, maxRetries))
        var attempt = 0
        while true {
            do {
                return try await operation(attempt < bounded)
            } catch let retry as RetrySignal {
                attempt += 1
                guard attempt <= bounded else {
                    throw ReaderError.message(exhaustedMessage)
                }
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(retry.delayMilliseconds))
            }
        }
    }

    static func isTransientNetworkError(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
            .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    static func retryAfterMilliseconds(_ response: HTTPURLResponse, fallback: Int) -> Int? {
        guard
            let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(
                in: .whitespacesAndNewlines),
            let seconds = Double(raw)
        else { return fallback }
        guard seconds <= 10 else { return nil }
        return max(100, Int((seconds * 1000).rounded()))
    }

    static func authDeniedError() -> ReaderError {
        .message("模型服务拒绝访问，请检查密钥、模型权限和 API 地址。")
    }
}
