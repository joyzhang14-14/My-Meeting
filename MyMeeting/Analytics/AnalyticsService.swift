import Foundation
import Observation
import OSLog

/// 分析埋点（consent-gated）。PostHog 未引依赖，基线为本地日志桩（见 BUILD-LOG）。
@MainActor @Observable
final class AnalyticsService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "analytics")
    private(set) var isEnabled = false

    init() {
        isEnabled = UserDefaults.standard.bool(forKey: "analyticsEnabled")
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "analyticsEnabled")
    }

    func track(_ event: String, _ properties: [String: String] = [:]) {
        guard isEnabled else { return }
        log.info("event: \(event, privacy: .public) props=\(properties.count)")
    }

    func identify(_ userID: String) { guard isEnabled else { return } }

    // 业务事件（语义保留，§16）
    func trackMeetingEnded(durationSeconds: Double, segmentCount: Int, deviceType: String) {
        track("meeting_ended", ["duration": String(Int(durationSeconds)), "segments": String(segmentCount), "device": deviceType])
    }
    func trackRecordingStarted() { track("recording_started") }
    func trackSummaryGenerated(provider: String) { track("summary_generated", ["provider": provider]) }
}
