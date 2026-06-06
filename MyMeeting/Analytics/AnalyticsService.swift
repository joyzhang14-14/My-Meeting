import Foundation
import Observation
import OSLog
import PostHog

/// 分析埋点（§16.2）。默认关闭；用户开启才 initAnalytics + 发事件。PostHog 自报。
@MainActor @Observable
final class AnalyticsService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "analytics")
    // 公钥占位：发布前替换为真实 PostHog project key（phc_...）。空则只本地日志、不真上报。
    private let apiKey = ""
    private let host = "https://us.i.posthog.com"
    private(set) var isEnabled = false
    private var started = false

    init() {
        isEnabled = UserDefaults.standard.bool(forKey: "analyticsEnabled")
        if isEnabled { startIfNeeded() }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "analyticsEnabled")
        if enabled { startIfNeeded(); track("analytics_enabled") }
        else { if started { PostHogSDK.shared.optOut() }; log.info("analytics disabled") }
    }

    private func startIfNeeded() {
        guard !started, !apiKey.isEmpty else { return }
        let config = PostHogConfig(apiKey: apiKey, host: host)
        config.captureScreenViews = false
        config.captureApplicationLifecycleEvents = false
        PostHogSDK.shared.setup(config)
        started = true
    }

    func track(_ event: String, _ properties: [String: String] = [:]) {
        guard isEnabled else { return }
        if started, !apiKey.isEmpty { PostHogSDK.shared.capture(event, properties: properties) }
        else { log.info("event: \(event, privacy: .public)") }
    }

    func identify(_ userID: String) { guard isEnabled, started else { return }; PostHogSDK.shared.identify(userID) }

    // 业务事件（§16.2）
    func trackMeetingEnded(durationSeconds: Double, segmentCount: Int, deviceType: String) {
        track("meeting_ended", ["duration": String(Int(durationSeconds)), "segments": String(segmentCount), "device": deviceType])
    }
    func trackRecordingStarted() { track("recording_started") }
    func trackSummaryGenerated(provider: String) { track("summary_generated", ["provider": provider]) }
    func trackMeetingDeleted() { track("meeting_deleted") }
    func trackModelChanged(_ kind: String, _ name: String) { track("model_changed", ["kind": kind, "model": name]) }
}
