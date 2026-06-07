import Foundation
import Observation
import OSLog
import TOMLKit

/// 用户设置（持久化到 ~/.mymeeting/config.toml，人类可读、可手编）。
///
/// 只放「用户设置」：是否完成引导、配置的转录/摘要 provider 与模型、语言、音频后端、beta 开关。
/// **不放**：API key（→ Keychain，密钥不落明文）、会议内容（→ GRDB）。
/// 后续更复杂功能新增设置，只需在此加字段 + 在对应小节加默认值（解码用 decodeIfPresent 向后兼容）。
struct Config: Codable, Sendable, Equatable {
    var onboarding = Onboarding()
    var transcription = Transcription()
    var summary = Summary()
    var audio = Audio()
    var beta = Beta()
    var general = General()

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self); let def = Self()
        onboarding = try c.decodeIfPresent(Onboarding.self, forKey: .onboarding) ?? def.onboarding
        transcription = try c.decodeIfPresent(Transcription.self, forKey: .transcription) ?? def.transcription
        summary = try c.decodeIfPresent(Summary.self, forKey: .summary) ?? def.summary
        audio = try c.decodeIfPresent(Audio.self, forKey: .audio) ?? def.audio
        beta = try c.decodeIfPresent(Beta.self, forKey: .beta) ?? def.beta
        general = try c.decodeIfPresent(General.self, forKey: .general) ?? def.general
    }

    /// 通用：菜单栏显示 / 旧录音保留期 / 自定义图标。
    struct General: Codable, Sendable, Equatable {
        var showInMenuBar = true
        var retentionDays = 0          // 0 = 永不删
        var customIconPath = ""
        var speakerModel = "fluidaudio"   // fluidaudio(多语言,默认) / en_campplus / zh_campplus / zh_eres2netv2
        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let def = Self()
            showInMenuBar = try c.decodeIfPresent(Bool.self, forKey: .showInMenuBar) ?? def.showInMenuBar
            retentionDays = try c.decodeIfPresent(Int.self, forKey: .retentionDays) ?? def.retentionDays
            customIconPath = try c.decodeIfPresent(String.self, forKey: .customIconPath) ?? def.customIconPath
            speakerModel = try c.decodeIfPresent(String.self, forKey: .speakerModel) ?? def.speakerModel
        }
    }

    /// 首启引导。
    struct Onboarding: Codable, Sendable, Equatable {
        var completed = false
        var version = "1.0"
        var currentStep = 1
        var parakeetModelDownloaded = false
        var summaryModelDownloaded = false
        var lastUpdated = ""
        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let def = Self()
            completed = try c.decodeIfPresent(Bool.self, forKey: .completed) ?? def.completed
            version = try c.decodeIfPresent(String.self, forKey: .version) ?? def.version
            currentStep = try c.decodeIfPresent(Int.self, forKey: .currentStep) ?? def.currentStep
            parakeetModelDownloaded = try c.decodeIfPresent(Bool.self, forKey: .parakeetModelDownloaded) ?? def.parakeetModelDownloaded
            summaryModelDownloaded = try c.decodeIfPresent(Bool.self, forKey: .summaryModelDownloaded) ?? def.summaryModelDownloaded
            lastUpdated = try c.decodeIfPresent(String.self, forKey: .lastUpdated) ?? def.lastUpdated
        }
    }

    /// 转录引擎/provider + 模型 + 语言。
    struct Transcription: Codable, Sendable, Equatable {
        var provider = "parakeet"
        var model = AppConstants.defaultParakeetModel
        var language = "auto-translate"
        var customVocabulary = ""           // 逗号/换行分隔的术语，转写时偏置
        var languages: [String] = []        // 多选语言（空=用单选 language）
        var vadMode = "rms"                 // 切音模型：rms(能量,默认) | silero(语音检测,能滤音乐/噪声)
        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let def = Self()
            provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? def.provider
            model = try c.decodeIfPresent(String.self, forKey: .model) ?? def.model
            language = try c.decodeIfPresent(String.self, forKey: .language) ?? def.language
            customVocabulary = try c.decodeIfPresent(String.self, forKey: .customVocabulary) ?? def.customVocabulary
            languages = try c.decodeIfPresent([String].self, forKey: .languages) ?? def.languages
            vadMode = try c.decodeIfPresent(String.self, forKey: .vadMode) ?? def.vadMode
        }
    }

    /// 摘要 provider + 模型（+ Ollama 端点 / 自定义 OpenAI 端点的非密配置；apiKey 在 Keychain）。
    struct Summary: Codable, Sendable, Equatable {
        var provider = "ollama"            // 止血默认 ollama（builtin-ai MLX 见缺口报告）
        var model = "gemma3:1b"
        var whisperModel = "large-v3"
        var ollamaEndpoint: String?
        var customOpenAI: CustomOpenAI?
        var disabledProviders: [String] = []   // 在 Models 页禁用的 AI provider（从 Summary picker 隐藏，不断连接）
        var disabledModels: [String] = []      // 禁用的具体模型，条目 "provider|model"（从 Summary model picker 隐藏）
        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let def = Self()
            provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? def.provider
            model = try c.decodeIfPresent(String.self, forKey: .model) ?? def.model
            whisperModel = try c.decodeIfPresent(String.self, forKey: .whisperModel) ?? def.whisperModel
            ollamaEndpoint = try c.decodeIfPresent(String.self, forKey: .ollamaEndpoint)
            customOpenAI = try c.decodeIfPresent(CustomOpenAI.self, forKey: .customOpenAI)
            disabledProviders = try c.decodeIfPresent([String].self, forKey: .disabledProviders) ?? def.disabledProviders
            disabledModels = try c.decodeIfPresent([String].self, forKey: .disabledModels) ?? def.disabledModels
        }
    }

    /// 自定义 OpenAI 兼容端点的非密配置（apiKey 不在此，在 Keychain）。
    struct CustomOpenAI: Codable, Sendable, Equatable {
        var endpoint = ""
        var model = ""
        var maxTokens: Int?
        var temperature: Double?
        var topP: Double?
        init() {}
        init(endpoint: String, model: String, maxTokens: Int?, temperature: Double?, topP: Double?) {
            self.endpoint = endpoint; self.model = model
            self.maxTokens = maxTokens; self.temperature = temperature; self.topP = topP
        }
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let def = Self()
            endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint) ?? def.endpoint
            model = try c.decodeIfPresent(String.self, forKey: .model) ?? def.model
            maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens)
            temperature = try c.decodeIfPresent(Double.self, forKey: .temperature)
            topP = try c.decodeIfPresent(Double.self, forKey: .topP)
        }
    }

    /// 系统音频捕获后端（AudioBackend.rawValue）。
    struct Audio: Codable, Sendable, Equatable {
        var backend = "screenCaptureKit"
        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let def = Self()
            backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? def.backend
        }
    }

    /// Beta 功能开关。
    struct Beta: Codable, Sendable, Equatable {
        var importAndRetranscribe = true
        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let def = Self()
            importAndRetranscribe = try c.decodeIfPresent(Bool.self, forKey: .importAndRetranscribe) ?? def.importAndRetranscribe
        }
    }
}

/// 配置中心：唯一事实源，落盘 ~/.mymeeting/config.toml。仿 My-Portrait 的 ConfigStore。
/// - UI 用 `@Environment` 注入本实例，读 `config`、改用 `update {}`，SwiftUI 自动刷新。
/// - 非 MainActor（如后台 actor/服务）用 `ConfigStore.snapshot` 读不可变快照（NSLock 保护）。
@MainActor @Observable
final class ConfigStore {
    static let shared = ConfigStore()

    private(set) var config: Config {
        didSet {
            guard config != oldValue else { return }
            Self.setSnapshot(config)
            persist(config)
        }
    }

    static var fileURL: URL { DatabasePaths.dataRoot.appendingPathComponent("config.toml") }
    private let log = Logger(subsystem: AppConstants.bundleID, category: "config")

    // 跨线程只读快照
    nonisolated(unsafe) private static let lock = NSLock()
    nonisolated(unsafe) private static var _snapshot = Config()
    /// 任意线程读的不可变配置快照（off-MainActor 安全）。
    nonisolated static var snapshot: Config { lock.lock(); defer { lock.unlock() }; return _snapshot }
    nonisolated private static func setSnapshot(_ c: Config) { lock.lock(); _snapshot = c; lock.unlock() }

    init() {
        let loaded = Self.read()
        config = loaded ?? Config()        // didSet 不在 init 首次赋值时触发
        Self.setSnapshot(config)
        if loaded == nil { persist(config) }  // 首次写出默认 config.toml
    }

    /// 在 MainActor 上修改并落盘（didSet → 更新快照 + 写 TOML）。
    func update(_ mutate: (inout Config) -> Void) {
        var c = config; mutate(&c); config = c
    }

    private func persist(_ c: Config) {
        do {
            try FileManager.default.createDirectory(at: DatabasePaths.dataRoot, withIntermediateDirectories: true)
            let toml = try TOMLEncoder().encode(c)
            try toml.write(to: Self.fileURL, atomically: true, encoding: .utf8)
        } catch {
            log.error("Failed to write config.toml: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func read() -> Config? {
        guard let s = try? String(contentsOf: fileURL, encoding: .utf8), !s.isEmpty else { return nil }
        return try? TOMLDecoder().decode(Config.self, from: s)
    }
}
