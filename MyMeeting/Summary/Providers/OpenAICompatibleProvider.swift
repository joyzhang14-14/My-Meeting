import Foundation
import OSLog

/// OpenAI 兼容 provider（Groq/OpenAI/OpenRouter/Gemini/Custom 复用）。
actor OpenAICompatibleProvider: SummaryProvider {
    enum Kind: Sendable { case groq, openai, openrouter, custom }

    nonisolated let displayName: String
    nonisolated let isLocal = false
    private let baseURL: URL
    private let keychainAccount: String
    private let extraHeaders: [String: String]
    private let kind: Kind
    private let log = Logger(subsystem: AppConstants.bundleID, category: "llm.openai")
    private var cache: (models: [LLMModelInfo], fetchedAt: Date)?
    private let cacheTTL: TimeInterval = 300

    init(displayName: String, baseURL: URL, keychainAccount: String,
         extraHeaders: [String: String] = [:], kind: ProviderKind) {
        self.displayName = displayName
        self.baseURL = baseURL
        self.keychainAccount = keychainAccount
        self.extraHeaders = extraHeaders
        switch kind {
        case .groq: self.kind = .groq
        case .openrouter: self.kind = .openrouter
        case .customOpenAI: self.kind = .custom
        default: self.kind = .openai
        }
    }

    private func apiKey() -> String? {
        let t = Keychain.get(account: keychainAccount)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (t?.isEmpty ?? true) ? nil : t
    }

    private var openaiFallback: [String] {
        ["gpt-5", "gpt-5-mini", "gpt-4o", "gpt-4.1", "gpt-4-turbo", "gpt-3.5-turbo",
         "gpt-4o-2024-11-20", "gpt-4o-mini-2024-07-18", "o4-mini-2025-04-16", "o3-mini-2025-01-31"]
    }

    func listModels() async throws -> [LLMModelInfo] {
        // OpenAI：仿 My-Portrait 用策展列表（干净可控，不在线拉一长串）。Gemini 也走 .openai，用 keychainAccount 区分。
        if kind == .openai, keychainAccount == "openai" {
            return ["gpt-5.5", "gpt-5.4", "gpt-5.4-mini", "gpt-5.3-codex", "gpt-5.2"].map { LLMModelInfo(id: $0) }
        }
        let modelsURL = baseURL.appendingPathComponent("models")
        // OpenRouter 列模型公开无鉴权、无缓存、无过滤、会 throw
        if kind == .openrouter {
            var req = URLRequest(url: modelsURL); req.timeoutInterval = 5
            for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
            let (data, resp): (Data, URLResponse)
            do { (data, resp) = try await URLSession.shared.data(for: req) }
            catch { throw ProviderError.requestFailed("\(error)") }
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw ProviderError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
            }
            struct W: Decodable {
                let data: [M]
                struct M: Decodable {
                    let id: String; let name: String?; let context_length: Int?
                    let top_provider: TP?; let pricing: P?
                    struct TP: Decodable { let context_length: Int? }
                    struct P: Decodable { let prompt: String?; let completion: String? }
                }
            }
            guard let decoded = try? JSONDecoder().decode(W.self, from: data) else {
                throw ProviderError.parse("openrouter models")
            }
            return decoded.data.map {
                LLMModelInfo(id: $0.id, displayName: $0.name ?? "Unknown", ownedBy: nil,
                             contextLength: $0.top_provider?.context_length ?? $0.context_length,
                             promptPrice: $0.pricing?.prompt, completionPrice: $0.pricing?.completion)
            }
        }

        // OpenAI/Groq/Gemini：永不报错，降级 fallback
        let fallback = kind == .groq
            ? [LLMModelInfo(id: "llama-3.3-70b-versatile")]
            : openaiFallback.map { LLMModelInfo(id: $0) }
        guard let key = apiKey() else { return fallback }
        if let c = cache, Date().timeIntervalSince(c.fetchedAt) < cacheTTL { return c.models }
        var req = URLRequest(url: modelsURL); req.timeoutInterval = 5
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return fallback }
        struct W: Decodable { let data: [M]; struct M: Decodable { let id: String; let owned_by: String? } }
        guard let decoded = try? JSONDecoder().decode(W.self, from: data) else { return fallback }
        let models = decoded.data.filter { isChatModel($0.id) }.map { LLMModelInfo(id: $0.id, ownedBy: $0.owned_by) }
        if models.isEmpty { return fallback }
        cache = (models, Date())
        return models
    }

    private func isChatModel(_ id: String) -> Bool {
        let l = id.lowercased()
        switch kind {
        case .openai, .custom:
            let prefixes = ["gpt-", "o1-", "o3-", "o4-", "chatgpt-"]
            let bad = ["embedding", "tts", "whisper", "dall-e", "babbage", "davinci", "instruct", "realtime", "audio"]
            return prefixes.contains { l.hasPrefix($0) } && !bad.contains { l.contains($0) }
        case .groq:
            return !["whisper", "embed", "guard", "tool-use"].contains { l.contains($0) }
        case .openrouter:
            return true
        }
    }

    func generateNotes(model: String, messages: [ChatMessage], schema: JSONSchema) async throws -> SummaryResponse {
        guard let key = apiKey() else { throw ProviderError.noAPIKey(keychainAccount) }
        let body: [String: Any] = [
            "model": model,
            "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] },
            "max_tokens": 4096, "temperature": 0.0, "top_p": 1.0,
            "response_format": ["type": "json_schema",
                                "json_schema": ["name": schema.name, "strict": true, "schema": schema.schemaDictionary()]],
            "stream": false,
        ]
        var req = URLRequest(url: baseURL.appendingPathComponent("chat/completions")); req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProviderError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
        struct R: Decodable { let choices: [C]; struct C: Decodable { let message: M; struct M: Decodable { let content: String } } }
        guard let decoded = try? JSONDecoder().decode(R.self, from: data), let content = decoded.choices.first?.message.content else {
            throw ProviderError.decodeFailed("no content")
        }
        do { return try LLMJSON.decode(SummaryResponse.self, from: content) }
        catch { throw ProviderError.decodeFailed("\(error)") }
    }

    nonisolated func streamNotes(model: String, messages: [ChatMessage], schema: JSONSchema?) -> AsyncThrowingStream<String, Error> {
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
}
