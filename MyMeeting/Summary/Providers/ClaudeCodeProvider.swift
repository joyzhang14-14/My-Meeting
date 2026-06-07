import Foundation

/// Claude Code（终端已登录的 `claude` CLI，凭 Pro/Max 订阅，免 API key）。移植自 My-Portrait。
/// 一次性 `claude --print`，prompt 经 stdin 传，输出文本里抠 JSON（LLMJSON）。
struct ClaudeCodeProvider: SummaryProvider {
    var displayName: String { "Claude Code" }
    var isLocal: Bool { true }

    static var binaryPath: String? {
        if let o = ProcessInfo.processInfo.environment["MYMEETING_CLAUDE_PATH"], FileManager.default.isExecutableFile(atPath: o) { return o }
        return CLIProcess.resolveBinary("claude", extra: ["\(NSHomeDirectory())/.claude/local/claude"])
    }
    static var isInstalled: Bool { binaryPath != nil }

    /// Connect 验证：给 Claude Code 发一条消息，能回就算连上（凭终端 `claude login`）。
    static func verify() async -> Bool {
        guard let bin = binaryPath else { return false }
        let out = (try? await CLIProcess.run(
            binary: bin,
            args: ["--print", "--permission-mode", "bypassPermissions", "--model", "sonnet"],
            stdin: "Reply with the single word: OK", timeout: 60)) ?? ""
        return !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func listModels() async throws -> [LLMModelInfo] {
        [LLMModelInfo(id: "sonnet", displayName: "Claude Sonnet (latest)"),
         LLMModelInfo(id: "opus", displayName: "Claude Opus (latest)"),
         LLMModelInfo(id: "haiku", displayName: "Claude Haiku (latest)")]
    }

    func generateNotes(model: String, messages: [ChatMessage], schema: JSONSchema) async throws -> SummaryResponse {
        guard let bin = Self.binaryPath else {
            throw ProviderError.requestFailed("Claude Code CLI (`claude`) not found — install it and run `claude login` in Terminal.")
        }
        let prompt = messages.map(\.content).joined(separator: "\n\n")
        let out = try await CLIProcess.run(
            binary: bin,
            args: ["--print", "--permission-mode", "bypassPermissions", "--model", model.isEmpty ? "sonnet" : model],
            stdin: prompt)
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
