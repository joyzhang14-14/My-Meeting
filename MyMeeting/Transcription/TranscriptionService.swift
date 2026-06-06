import Foundation
import Observation
import GRDB
import OSLog

/// 转录服务协调者：按 transcript_settings.provider 选择/初始化引擎、校验模型就绪。
/// 实际转录在引擎 actor 上跑（off-main）。
@MainActor @Observable
final class TranscriptionService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "transcription")
    private(set) var engine: (any TranscriptionEngine)?
    private let dbPool: DatabasePool?
    let whisper = WhisperEngine()
    let parakeet = ParakeetEngine()
    let qwen = QwenEngine()

    var loadingModel: String?
    var loadError: String?

    init(dbPool: DatabasePool?) {
        self.dbPool = dbPool
    }

    /// 首启/OS 升级后预热（若有配置模型则加载触发 prewarm）。
    func prewarm() async throws {
        try? await validateModelReady()
    }

    /// 校验当前 provider 的模型已就绪。
    func validateModelReady() async throws {
        let provider = await currentProvider()
        switch provider {
        case "localWhisper":
            try await ensureWhisperReady()
        case "parakeet":
            try await ensureParakeetReady()
        case "qwen3-asr":
            try await ensureQwenReady()
        case "elevenlabs", "assemblyai", "deepgram":
            return   // 云端流式，§12 处理
        default:
            throw TranscriptionError.engineFailed(
                "Provider '\(provider)' is not supported for local transcription. Please select 'localWhisper' or 'parakeet'.")
        }
    }

    /// 取得（必要时初始化）当前 provider 的引擎。
    func resolveEngine() async throws -> any TranscriptionEngine {
        try await validateModelReady()
        return engine ?? whisper
    }

    func unloadCurrent() async {
        await engine?.unloadModel()
    }

    /// 当前 provider 的模型是否本地就绪（不触发下载）。
    func isModelAvailable() async -> Bool {
        switch await currentProvider() {
        case "parakeet": return await parakeet.hasAvailableModels()
        case "localWhisper": return await whisper.hasAvailableModels()
        case "qwen3-asr": return await qwen.hasAvailableModels()
        default: return true   // 云端流式无需本地模型
        }
    }

    func currentProviderName() async -> String { await currentProvider() }

    /// 当前是否云端流式 provider（§12）。
    func isStreamingProvider() async -> Bool {
        ["elevenlabs", "assemblyai", "deepgram"].contains(await currentProvider())
    }

    /// 构造云端流式引擎 + 配置（key 取自 Keychain）。非流式返回 nil。
    func makeStreamingEngine(language: String?) async -> (engine: any StreamingTranscriptionEngine, config: StreamingConfig)? {
        let p = await currentProvider()
        guard ["elevenlabs", "assemblyai", "deepgram"].contains(p) else { return nil }
        var key: String? = nil
        if let dbPool { key = (try? await SettingsRepository(dbPool: dbPool).getTranscriptApiKey(provider: p)) ?? nil }
        let engine: any StreamingTranscriptionEngine
        switch p {
        case "deepgram": engine = DeepgramStreamingEngine()
        case "assemblyai": engine = AssemblyAIStreamingEngine()
        default: engine = ElevenLabsStreamingEngine()
        }
        let lang = (language == "auto" || language == "auto-translate") ? nil : language
        return (engine, StreamingConfig(apiKey: key ?? "", language: lang))
    }

    private func currentProvider() async -> String {
        guard let dbPool else { return "parakeet" }
        let cfg = try? await SettingsRepository(dbPool: dbPool).getTranscriptConfig()
        return cfg?.provider ?? "parakeet"
    }

    private func ensureWhisperReady() async throws {
        let models = (try? await whisper.discoverModels()) ?? []
        let available = models.filter { $0.status == .available }

        var target: String?
        if let dbPool {
            let cfg = try? await SettingsRepository(dbPool: dbPool).getTranscriptConfig()
            if cfg?.provider == "localWhisper", let m = cfg?.model, !m.isEmpty,
               available.contains(where: { $0.name == m }) {
                target = m
            }
        }
        if target == nil { target = available.first?.name }
        guard let modelName = target else {
            throw TranscriptionError.engineFailed("No Whisper models are available. Please download a model first.")
        }
        loadingModel = modelName
        defer { loadingModel = nil }
        do {
            try await whisper.loadModel(modelName)
            engine = whisper
        } catch {
            loadError = "\(error)"
            throw error
        }
    }

    /// 仅当本地已有 Parakeet 模型才加载（不在校验时自动下载 670MB）。
    private func ensureParakeetReady() async throws {
        guard await parakeet.hasAvailableModels() else {
            throw TranscriptionError.engineFailed("No Parakeet model available. Please download a model first.")
        }
        _ = try await parakeet.validateModelReady()
        engine = parakeet
    }

    /// 仅当本地已有 Qwen 模型才加载（手动下载语义）。
    private func ensureQwenReady() async throws {
        guard await qwen.hasAvailableModels() else {
            throw TranscriptionError.engineFailed("No Qwen model available. Please download a model first.")
        }
        _ = try await qwen.validateModelReady()
        engine = qwen
    }
}
