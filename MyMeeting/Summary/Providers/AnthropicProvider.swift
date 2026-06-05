import Foundation
import OSLog

/// Claude（Anthropic）provider。
actor AnthropicProvider: SummaryProvider {
    nonisolated let displayName = "Claude"
    nonisolated let isLocal = false

    private let log = Logger(subsystem: AppConstants.bundleID, category: "llm.anthropic")
    private let modelsURL = URL(string: "https://api.anthropic.com/v1/models")!
    private let messagesURL = URL(string: "https://api.anthropic.com/v1/messages")!
    private let anthropicVersion = "2023-06-01"
    private var cache: (models: [LLMModelInfo], fetchedAt: Date)?
    private let cacheTTL: TimeInterval = 300

    private let fallback: [LLMModelInfo] = [
        .init(id: "claude-opus-4-8", displayName: "Claude Opus 4.8"),
        .init(id: "claude-sonnet-4-6", displayName: "Claude Sonnet 4.6"),
        .init(id: "claude-haiku-4-5", displayName: "Claude Haiku 4.5"),
    ]

    private func apiKey() -> String? {
        let k = Keychain.get(account: "claude") ?? Keychain.get(account: "anthropic")
        let t = k?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t?.isEmpty ?? true) ? nil : t
    }

    func listModels() async throws -> [LLMModelInfo] {
        guard let key = apiKey() else { return fallback }
        if let c = cache, Date().timeIntervalSince(c.fetchedAt) < cacheTTL { return c.models }
        var req = URLRequest(url: modelsURL); req.timeoutInterval = 5
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return fallback }
        struct Wrap: Decodable { let data: [M]; struct M: Decodable { let id: String; let display_name: String? } }
        guard let decoded = try? JSONDecoder().decode(Wrap.self, from: data) else { return fallback }
        let models = decoded.data.filter { $0.id.lowercased().hasPrefix("claude-") }
            .map { LLMModelInfo(id: $0.id, displayName: $0.display_name) }
        if models.isEmpty { return fallback }
        cache = (models, Date())
        return models
    }

    func generateNotes(model: String, messages: [ChatMessage], schema: JSONSchema) async throws -> SummaryResponse {
        guard let key = apiKey() else { throw ProviderError.noAPIKey("claude") }
        let systemText = messages.filter { $0.role == .system }.map(\.content).joined(separator: "\n")
        let chat = messages.filter { $0.role != .system }.map { ["role": $0.role.rawValue, "content": $0.content] }
        var body: [String: Any] = [
            "model": model, "max_tokens": 2048,
            "messages": chat.isEmpty ? [["role": "user", "content": systemText]] : chat,
            "output_config": ["format": ["type": "json_schema", "schema": schema.schemaDictionary()]],
            "stream": false,
        ]
        if !systemText.isEmpty, !chat.isEmpty { body["system"] = systemText }
        var req = URLRequest(url: messagesURL); req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProviderError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let text = Self.extractText(data)
        guard let jsonData = text.data(using: .utf8) else { throw ProviderError.decodeFailed("empty") }
        do { return try JSONDecoder().decode(SummaryResponse.self, from: jsonData) }
        catch { throw ProviderError.decodeFailed("\(error)") }
    }

    nonisolated func streamNotes(model: String, messages: [ChatMessage], schema: JSONSchema?) -> AsyncThrowingStream<String, Error> {
        // 非流式回退（generateNotes 一次性）。Anthropic SSE 见 §14.3，基线不强制流式。
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let r = try await self.generateNotes(model: model, messages: messages,
                                                         schema: schema ?? .forSummaryResponse())
                    let data = try JSONEncoder().encode(r)
                    continuation.yield(String(data: data, encoding: .utf8) ?? "")
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 从 {content:[{type:"text",text} | {type:"tool_use",input}]} 取文本。
    private static func extractText(_ data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = obj["content"] as? [[String: Any]] else { return "" }
        for item in content {
            if (item["type"] as? String) == "text", let t = item["text"] as? String { return t }
            if (item["type"] as? String) == "tool_use", let input = item["input"],
               let d = try? JSONSerialization.data(withJSONObject: input),
               let s = String(data: d, encoding: .utf8) { return s }
        }
        return ""
    }
}
