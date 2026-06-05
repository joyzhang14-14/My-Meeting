import SwiftUI
import Observation
import GRDB
import OSLog

/// 根状态聚合（替代原 4 个 .manage 全局 State）。各子模型/服务随对应章节增量接入。
/// 完整形态见 §2.3：db / recording / transcription / summary / notifications / analytics …
@MainActor @Observable
final class AppModel {
    let database: AppDatabase                  // §3，启动时建好（建库失败致命）
    let onboarding = OnboardingModel()         // 2.11
    let updater = UpdaterService()             // 2.12
    var languagePreference: String = "auto-translate"  // 2.3.1

    var dbPool: DatabasePool { database.dbPool }

    init() {
        let log = Logger(subsystem: AppConstants.bundleID, category: "app")
        do {
            self.database = try DatabaseSetup.bootstrap()    // 阻塞建库（启动序列第 1 步）
            log.info("database ready")
        } catch {
            // 建库失败致命（对齐原 setup 第 8 步 block_on + expect(panic)）
            log.fault("database bootstrap failed: \(error.localizedDescription, privacy: .public)")
            fatalError("Database bootstrap failed: \(error)")
        }
        AppRuntime.model = self
    }
}
