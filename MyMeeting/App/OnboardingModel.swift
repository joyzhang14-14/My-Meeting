import Foundation
import Observation
import GRDB
import OSLog

/// 引导期模型下载状态（照搬默认值）。
struct ModelStatus: Codable, Sendable {
    var parakeet: String = "not_downloaded"  // "downloaded"|"not_downloaded"|"downloading"
    var summary:  String = "not_downloaded"
}

/// 首启引导状态（照搬默认值）。
struct OnboardingStatus: Codable, Sendable {
    var version: String = "1.0"
    var completed: Bool = false
    var currentStep: Int = 1
    var modelStatus: ModelStatus = .init()
    var lastUpdated: String = ISO8601DateFormatter().string(from: Date())
}

/// 首启引导状态持久化。重构：改存 ConfigStore（~/.mymeeting/config.toml 的 [onboarding] 段）。
/// 方法签名不变；完成时仍先写配置（摘要/转写）再置完成位。
@MainActor @Observable
final class OnboardingModel {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "onboarding")

    /// 读不出一律回退默认值（容错）。
    func statusOrDefault() async -> OnboardingStatus {
        fromConfig(ConfigStore.snapshot.onboarding)
    }

    /// 区分「从未保存」(nil) vs「真实保存值」：用默认初始态（未完成 + step1 + 无 lastUpdated）判定未保存。
    func loadStatus() async -> OnboardingStatus? {
        let o = ConfigStore.snapshot.onboarding
        if !o.completed && o.currentStep == 1 && o.lastUpdated.isEmpty { return nil }
        return fromConfig(o)
    }

    /// 更新 lastUpdated 后写 config.toml。
    func saveStatus(_ s: OnboardingStatus) async {
        ConfigStore.shared.update { $0.onboarding = toConfig(s) }
    }

    /// 重置为默认。
    func resetStatus() async {
        ConfigStore.shared.update { $0.onboarding = Config.Onboarding() }
    }

    /// 完成引导（顺序很关键：先写配置后置完成位）。
    func completeOnboarding(model: String, db: DatabasePool) async throws {
        // 1/2. 先写摘要配置 + parakeet 转写配置（→ config.toml）
        // SUM-01 止血：默认 provider 用 ollama（本地免费），builtin-ai MLX 见缺口报告。
        let settings = SettingsRepository(dbPool: db)
        try await settings.saveModelConfig(provider: "ollama", model: model,
                                           whisperModel: "large-v3", ollamaEndpoint: nil)
        try await settings.saveTranscriptConfig(provider: "parakeet",
                                                model: AppConstants.defaultParakeetModel)
        // 3. 以上成功后才置完成位
        ConfigStore.shared.update {
            $0.onboarding.completed = true
            $0.onboarding.currentStep = 4
            $0.onboarding.parakeetModelDownloaded = true
            $0.onboarding.summaryModelDownloaded = true
            $0.onboarding.lastUpdated = isoNow()
        }
    }

    // MARK: - OnboardingStatus ↔ Config.Onboarding 映射

    private func fromConfig(_ o: Config.Onboarding) -> OnboardingStatus {
        OnboardingStatus(version: o.version, completed: o.completed, currentStep: o.currentStep,
                         modelStatus: ModelStatus(parakeet: o.parakeetModelDownloaded ? "downloaded" : "not_downloaded",
                                                  summary: o.summaryModelDownloaded ? "downloaded" : "not_downloaded"),
                         lastUpdated: o.lastUpdated)
    }

    private func toConfig(_ s: OnboardingStatus) -> Config.Onboarding {
        var o = Config.Onboarding()
        o.version = s.version
        o.completed = s.completed
        o.currentStep = s.currentStep
        o.parakeetModelDownloaded = (s.modelStatus.parakeet == "downloaded")
        o.summaryModelDownloaded = (s.modelStatus.summary == "downloaded")
        o.lastUpdated = isoNow()
        return o
    }
}
