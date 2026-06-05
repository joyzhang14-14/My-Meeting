import SwiftUI
import Observation
import GRDB
import OSLog

/// 根状态聚合（替代原 7 个 React Context）。功能完整但简化版（见 BUILD-LOG）。
@MainActor @Observable
final class AppModel {
    let database: AppDatabase                   // §3
    let onboarding = OnboardingModel()          // 2.11
    let updater = UpdaterService()              // 2.12
    let recordingState: RecordingStateModel     // §7/§17
    let transcription: TranscriptionService     // §9-§12
    let recordingManager: RecordingManager      // §7
    let summary: SummaryService                 // §13-§15
    let notifications = NotificationService()    // §16
    let analytics = AnalyticsService()           // §16
    var languagePreference: String = "auto-translate"  // 2.3.1

    // 全局导航
    var selectedMeetingID: String?
    var meetings: [Meeting] = []

    var dbPool: DatabasePool { database.dbPool }

    private var meetingsObservation: AnyDatabaseCancellable?

    init() {
        let log = Logger(subsystem: AppConstants.bundleID, category: "app")
        do {
            self.database = try DatabaseSetup.bootstrap()
            log.info("database ready")
        } catch {
            log.fault("database bootstrap failed: \(error.localizedDescription, privacy: .public)")
            fatalError("Database bootstrap failed: \(error)")
        }
        let sm = RecordingStateModel()
        self.recordingState = sm
        let ts = TranscriptionService(dbPool: database.dbPool)
        self.transcription = ts
        self.recordingManager = RecordingManager(stateModel: sm, transcription: ts)
        self.summary = SummaryService(dbPool: database.dbPool)
        AppRuntime.model = self
        startMeetingsObservation()
    }

    /// 启动检查（预热引擎；通知授权；onboarding 状态）。RootView.task 调用。
    func bootstrap() async {
        await notifications.initialize()
        await notifications.setConsent(true)        // 首启默认 consent=true（§2.4）
        _ = await notifications.requestAuthorization()
        try? await transcription.prewarm()
    }

    private func startMeetingsObservation() {
        let observation = ValueObservation.tracking { db in
            try Meeting.order(Column("created_at").desc).fetchAll(db)
        }
        meetingsObservation = observation.start(
            in: database.dbPool,
            scheduling: .immediate,
            onError: { _ in },
            onChange: { [weak self] meetings in
                MainActor.assumeIsolated { self?.meetings = meetings }
            })
    }
}
