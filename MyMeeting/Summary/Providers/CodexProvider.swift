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

    /// Connect = 登录：运行 `codex login`（开浏览器走 OAuth，子进程等其完成）。退出 0 即成功。
    static func login() async -> Bool {
        guard let bin = binaryPath else { return false }
        let ok = (try? await CLIProcess.run(binary: bin, args: ["login"], stdin: "", timeout: 300)) != nil
        return ok
    }
    /// 验证是否已登录（codex login status / 退出码）。
    static func verify() async -> Bool {
        guard let bin = binaryPath else { return false }
        return (try? await CLIProcess.run(binary: bin, args: ["login", "status"], stdin: "", timeout: 20)) != nil
    }

    func listModels() async throws -> [LLMModelInfo] {
        ["gpt-5.5", "gpt-5.4", "gpt-5.4-mini", "gpt-5.3-codex", "gpt-5.2"].map { LLMModelInfo(id: $0) }
    }

    func generateNotes(model: String, messages: [ChatMessage], schema: JSONSchema) async throws -> SummaryResponse {
        guard let bin = Self.binaryPath else {
            throw ProviderError.requestFailed("Codex CLI (`codex`) not found — install it and run `codex login` in Terminal.")
        }
        let prompt = messages.map(\.content).joined(separator: "\n\n")
        // home 目录非 git 仓库 → codex exec 默认拒绝，须加 --skip-git-repo-check
        var args = ["exec", "--skip-git-repo-check"]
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
