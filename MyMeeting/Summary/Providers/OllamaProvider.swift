import Foundation
import OSLog

struct OllamaListedModel: Codable, Identifiable, Sendable {
    var name: String
    var id: String
    var size: String
    var modified: String
}

struct OllamaDownloadProgress: Sendable {
    var modelName: String
    var progress: Int
}

enum OllamaError: LocalizedError {
    case timeout, networkError(String), invalidEndpoint(String), serverError(String), noModelsFound, parseError(String)
    var errorDescription: String? {
        switch self {
        case .timeout: return "Request timed out after 5 seconds. Please check if the Ollama server is running."
        case .networkError(let m): return "Network error: \(m)"
        case .invalidEndpoint(let m): return "Invalid endpoint: \(m)"
        case .serverError(let m): return "Server error: \(m)"
        case .noModelsFound: return "No models found on the Ollama server. Please pull models using 'ollama pull <model>'."
        case .parseError(let m): return "Parse error: \(m)"
        }
    }
}

/// Ollama 本地服务客户端。
actor OllamaProvider: SummaryProvider {
    nonisolated let displayName = "Ollama"
    nonisolated let isLocal = true

    private let log = Logger(subsystem: AppConstants.bundleID, category: "llm.ollama")
    private let defaultEndpoint = "http://localhost:11434"
    private var downloadingModels: Set<String> = []
    private var endpointOverride: String?

    init(endpoint: String? = nil) { endpointOverride = (endpoint?.isEmpty == true) ? nil : endpoint }
    func setEndpoint(_ e: String?) { endpointOverride = e?.isEmpty == true ? nil : e }
    private var endpoint: String { endpointOverride ?? defaultEndpoint }

    private func isLocalhost(_ e: String?) -> Bool {
        guard let e, !e.isEmpty else { return true }
        return e.contains("localhost") || e.contains("127.0.0.1") || e.contains("::1")
    }

    // MARK: - SummaryProvider

    func listModels() async throws -> [LLMModelInfo] {
        let models = try await availableModels(endpoint: endpointOverride)
        return models.map { LLMModelInfo(id: $0.id, displayName: $0.name) }
    }

    func availableModels(endpoint: String?) async throws -> [OllamaListedModel] {
        if let e = endpoint, !e.isEmpty, !(e.hasPrefix("http://") || e.hasPrefix("https://")) {
            throw OllamaError.invalidEndpoint(e)
        }
        let base = (endpoint?.isEmpty == false ? endpoint! : defaultEndpoint)
        var req = URLRequest(url: URL(string: "\(base)/api/tags")!); req.timeoutInterval = 5
        let (data, resp): (Data, URLResponse)
        do { (data, resp) = try await URLSession.shared.data(for: req) }
        catch { throw OllamaError.networkError("\(error)") }
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw OllamaError.serverError("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        struct W: Decodable { let models: [M]; struct M: Decodable { let name: String; let model: String; let modified_at: String?; let size: Int64 } }
        guard let decoded = try? JSONDecoder().decode(W.self, from: data) else { throw OllamaError.parseError("tags") }
        let result = decoded.models.map { OllamaListedModel(name: $0.name, id: $0.model,
                                                            size: Self.formatSize($0.size), modified: $0.modified_at ?? "") }
        if result.isEmpty { throw OllamaError.noModelsFound }
        return result
    }

    func pullModel(modelName: String, endpoint: String?) -> AsyncThrowingStream<OllamaDownloadProgress, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                if await downloadingModels.contains(modelName) {
                    continuation.finish(throwing: OllamaError.serverError("Model \(modelName) is already being downloaded")); return
                }
                await insertDownloading(modelName)
                defer { Task { await self.removeDownloading(modelName) } }
                let base = (endpoint?.isEmpty == false ? endpoint! : self.defaultEndpoint)
                var req = URLRequest(url: URL(string: "\(base)/api/pull")!); req.httpMethod = "POST"
                req.timeoutInterval = 600
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONSerialization.data(withJSONObject: ["name": modelName, "stream": true])
                do {
                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                        continuation.finish(throwing: OllamaError.serverError("pull HTTP")); return
                    }
                    var lastProgress = -1
                    for try await line in bytes.lines {
                        guard let d = line.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                        if let err = obj["error"] as? String {
                            continuation.finish(throwing: OllamaError.serverError("Ollama error: \(err)")); return
                        }
                        if let completed = obj["completed"] as? Int64, let total = obj["total"] as? Int64, total > 0 {
                            let p = Int(completed * 100 / total)
                            if p != lastProgress, p - lastProgress >= 1 || p == 100 {
                                lastProgress = p
                                continuation.yield(OllamaDownloadProgress(modelName: modelName, progress: p))
                            }
                        }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func deleteModel(modelName: String, endpoint: String?) async throws {
        let base = (endpoint?.isEmpty == false ? endpoint! : defaultEndpoint)
        var req = URLRequest(url: URL(string: "\(base)/api/delete")!); req.httpMethod = "DELETE"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["name": modelName])
        let (_, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw OllamaError.serverError("Failed to delete model (HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1))")
        }
    }

    /// 查上下文窗口（不 throws，失败返回 4000）。
    func modelContext(modelName: String, endpoint: String?) async -> Int {
        let base = (endpoint?.isEmpty == false ? endpoint! : defaultEndpoint)
        var req = URLRequest(url: URL(string: "\(base)/api/show")!); req.httpMethod = "POST"; req.timeoutInterval = 5
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["name": modelName, "verbose": true])
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = obj["model_info"] as? [String: Any] else { return 4000 }
        for (k, v) in info where k.hasSuffix(".context_length") {
            if let n = v as? Int { return n }
        }
        return 4000
    }

    func generateNotes(model: String, messages: [ChatMessage], schema: JSONSchema) async throws -> SummaryResponse {
        let base = endpoint
        let body: [String: Any] = [
            "model": model,
            "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] },
            "format": schema.schemaDictionary(),
            "stream": false,
        ]
        var req = URLRequest(url: URL(string: "\(base)/api/chat")!); req.httpMethod = "POST"
        req.timeoutInterval = 600
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProviderError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
        struct R: Decodable { let message: M; struct M: Decodable { let content: String } }
        guard let decoded = try? JSONDecoder().decode(R.self, from: data) else { throw ProviderError.decodeFailed("ollama") }
        do { return try LLMJSON.decode(SummaryResponse.self, from: decoded.message.content) }
        catch { throw ProviderError.decodeFailed("\(error)") }
    }

    nonisolated func streamNotes(model: String, messages: [ChatMessage], schema: JSONSchema?) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let base = await self.endpoint
                let body: [String: Any] = [
                    "model": model,
                    "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] },
                    "format": (schema ?? .forSummaryResponse()).schemaDictionary(),
                    "stream": true,
                ]
                var req = URLRequest(url: URL(string: "\(base)/api/chat")!); req.httpMethod = "POST"
                req.timeoutInterval = 600
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONSerialization.data(withJSONObject: body)
                do {
                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                        continuation.finish(throwing: ProviderError.http((resp as? HTTPURLResponse)?.statusCode ?? -1)); return
                    }
                    for try await line in bytes.lines {
                        guard let d = line.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                        if let msg = obj["message"] as? [String: Any], let c = msg["content"] as? String { continuation.yield(c) }
                        if (obj["done"] as? Bool) == true { continuation.finish(); return }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func insertDownloading(_ name: String) { downloadingModels.insert(name) }
    private func removeDownloading(_ name: String) { downloadingModels.remove(name) }

    static func formatSize(_ size: Int64) -> String {
        let s = Double(size)
        if size < 1024 { return "\(size) B" }
        if s < 1024 * 1024 { return String(format: "%.1f KB", s / 1024) }
        if s < 1024 * 1024 * 1024 { return String(format: "%.1f MB", s / (1024 * 1024)) }
        return String(format: "%.1f GB", s / (1024 * 1024 * 1024))
    }
}
