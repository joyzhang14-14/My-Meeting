import SwiftUI
import Observation

/// 根状态聚合（替代原 4 个 .manage 全局 State）。各子模型/服务随对应章节增量接入。
/// 完整形态见 §2.3：db / recording / transcription / summary / notifications / analytics …
@MainActor @Observable
final class AppModel {
    let onboarding = OnboardingModel()        // 2.11
    let updater = UpdaterService()            // 2.12
    var languagePreference: String = "auto-translate"  // 2.3.1

    init() {}
}
