import Foundation

/// Codex（终端已登录的 `codex` CLI，凭 ChatGPT 订阅，免 API key）。
/// 一次性 `codex exec`，prompt 经 stdin，输出文本里抠 JSON（LLMJSON）。
/// 注：codex exec 的确切参数/输出格式需真机验证（不同版本略有差异，必要时调 args）。
struct CodexProvider: SummaryProvider {
    var displayName: String { "Codex" }
    var isLocal: Bool { true }

    static var binaryPath: String? {
        if let o = ProcessInfo.processInfo.environment["MYMEETING_CODEX_PATH"], FileManager.default.isExecutableFile(atPath: o) { return o }
        return CLIProcess.resolveBinary("codex")
    }
    static var isInstalled: Bool { binaryPath != nil }

    func listModels() async throws -> [LLMModelInfo] {
        [LLMModelInfo(id: "gpt-5-codex", displayName: "GPT-5 Codex"),
         LLMModelInfo(id: "gpt-5", displayName: "GPT-5"),
         LLMModelInfo(id: "o3", displayName: "o3")]
    }

    func generateNotes(model: String, messages: [ChatMessage], schema: JSONSchema) async throws -> SummaryResponse {
        guard let bin = Self.binaryPath else {
            throw ProviderError.requestFailed("Codex CLI (`codex`) not found — install it and run `codex login` in Terminal.")
        }
        let prompt = messages.map(\.content).joined(separator: "\n\n")
        var args = ["exec"]
        if !model.isEmpty { args += ["--model", model] }
        let out = try await CLIProcess.run(binary: bin, args: args, stdin: prompt)
        do { return try LLMJSON.decode(SummaryResponse.self, from: out) }
        catch { throw ProviderError.decodeFailed("\(error)") }
    }

    nonisolated func streamNotes(model: String, messages: [ChatMessage], schema: JSONSchema?) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let r = try await generateNotes(model: model, messages: messages, schema: schema ?? .forSummaryResponse())
                    continuation.yield(String(data: try JSONEncoder().encode(r), encoding: .utf8) ?? "")
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
