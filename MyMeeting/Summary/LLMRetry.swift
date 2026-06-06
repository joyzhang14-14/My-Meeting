import Foundation

/// LLM 调用失败分类 + 退避重试（精简自 My-Portrait ErrorClassifier）。
/// 瞬态错（网络/限流/截断/解析）自动退避重试；用户必须介入的（401/额度/模型下线/超长）直接抛出不浪费重试。
enum LLMRetry {
    /// 是否值得重试。保守：不确定就重试（宁可多试也别假装失败）。
    static func isRetryable(_ error: Error) -> Bool {
        if let ue = error as? URLError {
            if ue.code == .cancelled { return false }              // Task 取消 → 不重试
            return ue.code != .userAuthenticationRequired          // 网络类一律重试
        }
        if error is CancellationError { return false }
        if case ProviderError.noAPIKey = error { return false }   // 没配 key，重试无意义
        let msg = error.localizedDescription.lowercased()
        let userRequired = ["401", "unauthorized", "invalid api key", "api key not found", "authentication",
                            "billing", "insufficient_quota", "usage limit", "payment required",
                            "model_not_found", "model not found", "context length", "context_length",
                            "maximum context", "token limit"]
        if userRequired.contains(where: { msg.contains($0) }) { return false }
        if msg.contains("404"), msg.contains("model") { return false }
        return true   // 429 / 网络 / 截断 / 解析 / 未知 → 重试
    }

    /// 最多 maxAttempts 次，指数退避（base·2^n，封顶 8s）。仅在可重试时退避。
    static func run<T>(maxAttempts: Int = 3, baseDelayMs: UInt64 = 800,
                       _ op: @Sendable () async throws -> T) async throws -> T {
        var lastError: Error?
        for attempt in 0..<maxAttempts {
            do { return try await op() }
            catch {
                lastError = error
                guard isRetryable(error), attempt < maxAttempts - 1 else { throw error }
                let shift = min(UInt64(attempt), 13)   // 防左移溢出
                let delayMs = min(baseDelayMs << shift, 8000)
                try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            }
        }
        throw lastError ?? ProviderError.requestFailed("retry exhausted")
    }
}
