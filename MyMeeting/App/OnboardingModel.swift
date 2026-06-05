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

/// 引导状态持久化（UserDefaults）+ 完成时写库（顺序：先写库后置完成位）。照搬 onboarding.rs。
@MainActor @Observable
final class OnboardingModel {
    private let key = "onboardingStatus"
    private let log = Logger(subsystem: AppConstants.bundleID, category: "onboarding")

    /// 读不出/解码失败一律回退默认值（容错，永不报错）。对齐原 load_onboarding_status。
    func statusOrDefault() async -> OnboardingStatus {
        (await loadStatus()) ?? OnboardingStatus()
    }

    /// 区分「从未保存」(nil) vs「真实保存值」。对齐原 get_onboarding_status。
    func loadStatus() async -> OnboardingStatus? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(OnboardingStatus.self, from: data)
    }

    /// 更新 lastUpdated 后写 UserDefaults。
    func saveStatus(_ s: OnboardingStatus) async {
        var s = s
        s.lastUpdated = ISO8601DateFormatter().string(from: Date())
        if let data = try? JSONEncoder().encode(s) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// 删除 key。
    func resetStatus() async {
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// 完成引导（顺序很关键：先写库后置完成位）。照搬 complete_onboarding。
    /// 注：SettingsRepository 写库（步骤 1/2）在 §3 数据层接入后补全；当前仅置完成位。
    func completeOnboarding(model: String, db: DatabasePool) async throws {
        // TODO(§3): SettingsRepository.saveModelConfig(db, provider:"builtin-ai", model:model,
        //           whisperModel:"large-v3", apiKey:nil)
        // TODO(§3): SettingsRepository.saveTranscriptConfig(db, provider:"parakeet",
        //           model: AppConstants.defaultParakeetModel)
        var s = await statusOrDefault()
        s.completed = true
        s.currentStep = 4
        s.modelStatus.parakeet = "downloaded"
        s.modelStatus.summary  = "downloaded"
        await saveStatus(s)
    }
}
