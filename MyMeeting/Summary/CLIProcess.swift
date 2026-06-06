import Foundation

/// 本地 CLI 子进程封装（终端已登录的 Claude Code / Codex）。移植自 My-Portrait ClaudeCodeAgent。
/// 在 GUI app 的窄 PATH 下定位二进制（常见安装路径 + 登录 shell `command -v` 兜底），
/// 一次性跑 prompt（stdin 传，避开 ARG_MAX），增强 PATH 让 CLI 内部 spawn node 等不失败。
enum CLIProcess {

    /// 在常见安装路径 + 登录 shell `command -v <name>` 里找可执行文件，找不到返回 nil。
    static func resolveBinary(_ name: String, extra: [String] = []) -> String? {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let candidates = extra + [
            "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)",
            "\(home)/.local/bin/\(name)", "\(home)/.npm-global/bin/\(name)",
            "\(home)/.bun/bin/\(name)", "\(home)/.cargo/bin/\(name)",
            "/usr/local/lib/node_modules/@anthropic-ai/claude-code/bin/\(name)",
        ]
        for p in candidates where fm.isExecutableFile(atPath: p) { return p }
        // 兜底：GUI app 子进程 PATH 极窄，用登录 shell 完整加载 dotfile 后解析。
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: shell)
        proc.arguments = ["-l", "-i", "-c", "command -v \(name)"]
        let out = Pipe(); proc.standardOutput = out; proc.standardError = Pipe()
        do {
            try proc.run(); proc.waitUntilExit()
            let path = (String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
                .split(separator: "\n").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            if !path.isEmpty, fm.isExecutableFile(atPath: path) { return path }
        } catch {}
        return nil
    }

    enum CLIError: LocalizedError {
        case notFound(String), failed(String)
        var errorDescription: String? {
            switch self {
            case .notFound(let n): return "\(n) not found — install it and run its login command in Terminal."
            case .failed(let m): return "CLI failed: \(m)"
            }
        }
    }

    /// 一次性跑：stdin 喂 prompt，收集 stdout，超时则杀进程。off-MainActor 后台执行。
    static func run(binary: String, args: [String], stdin: String, timeout: TimeInterval = 180) async throws -> String {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: binary)
                proc.arguments = args
                proc.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
                var env = ProcessInfo.processInfo.environment
                let home = NSHomeDirectory()
                let extra = [URL(fileURLWithPath: binary).deletingLastPathComponent().path,
                             "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin",
                             "\(home)/.npm-global/bin", "\(home)/.bun/bin"]
                env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
                proc.environment = env
                let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
                proc.standardInput = inPipe; proc.standardOutput = outPipe; proc.standardError = errPipe
                do { try proc.run() } catch { cont.resume(throwing: CLIError.failed(error.localizedDescription)); return }
                // 写 stdin（后台，避免大 prompt 阻塞）
                DispatchQueue.global().async {
                    inPipe.fileHandleForWriting.write(Data(stdin.utf8))
                    try? inPipe.fileHandleForWriting.close()
                }
                // 超时兜底：杀进程 → stdout 关闭 → 下面的 readDataToEndOfFile 返回
                let killer = DispatchWorkItem { if proc.isRunning { proc.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                killer.cancel()
                let outStr = String(data: outData, encoding: .utf8) ?? ""
                if proc.terminationStatus != 0 {
                    let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    cont.resume(throwing: CLIError.failed(errStr.isEmpty ? outStr : errStr)); return
                }
                cont.resume(returning: outStr)
            }
        }
    }
}
