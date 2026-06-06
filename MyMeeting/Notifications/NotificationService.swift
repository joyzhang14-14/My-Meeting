import Foundation
import UserNotifications
import OSLog

/// 通知设置落盘（Application Support/<bundleID>/notifications.json）。
struct NotificationConsentStore: Sendable {
    private var url: URL { DatabasePaths.appDataDir.appendingPathComponent("notifications.json") }

    func load() throws -> NotificationSettings {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(NotificationSettings.self, from: data)
    }

    func save(_ s: NotificationSettings) throws {
        try? FileManager.default.createDirectory(at: DatabasePaths.appDataDir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted
        try enc.encode(s).write(to: url)
    }
}

/// 通知协调器（UserNotifications）。对应 NotificationManager + commands。
actor NotificationService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "notifications")
    private var settings = NotificationSettings.default
    private var initialized = false
    private let store = NotificationConsentStore()
    private let center = UNUserNotificationCenter.current()

    func initialize() async {
        settings = (try? store.load()) ?? .default
        initialized = true
    }

    /// 首启默认 consent=true（对齐 §2.4 第 2 步），请求系统授权。
    func requestAuthorization() async -> Bool {
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        settings.systemPermissionGranted = granted
        try? store.save(settings)
        return granted
    }

    func setConsent(_ given: Bool) async { settings.consentGiven = given; try? store.save(settings) }
    func getSettings() async -> NotificationSettings { settings }
    func setSettings(_ s: NotificationSettings) async { settings = s; try? store.save(s) }
    func setManualDnd(_ on: Bool) async { settings.manualDndMode = on; try? store.save(settings) }

    /// macOS 无公开 Focus/DND 查询 API → 用手动开关。
    func isDNDActive() async -> Bool { settings.manualDndMode }

    /// 门控判定链（§16.1.4）。.test 恒放行。
    private func shouldShow(_ n: AppNotification) -> Bool {
        guard settings.consentGiven, settings.systemPermissionGranted else {
            if case .test = n.notificationType { return settings.consentGiven } else { return false }
        }
        let p = settings.notificationPreferences
        switch n.notificationType {
        case .recordingStarted: return p.showRecordingStarted
        case .recordingStopped: return p.showRecordingStopped
        case .recordingPaused: return p.showRecordingPaused
        case .recordingResumed: return p.showRecordingResumed
        case .transcriptionComplete: return p.showTranscriptionComplete
        case .meetingReminder: return p.showMeetingReminders
        case .systemError: return p.showSystemErrors
        case .test: return true
        }
    }

    func show(_ n: AppNotification) async {
        guard shouldShow(n) else { return }
        // DND 活跃：仅 critical 放行，其余降级 passive 让系统 Focus 兜底（§16.1.3）
        let isCritical: Bool = { if case .critical = n.priority { return true }; return false }()
        if settings.manualDndMode, !isCritical { return }
        let content = UNMutableNotificationContent()
        content.title = n.title
        content.body = n.body
        if n.sound, settings.notificationSound { content.sound = .default }
        if case .critical = n.priority { content.interruptionLevel = .critical }
        else if settings.respectDoNotDisturb { content.interruptionLevel = .passive }
        let id = n.id ?? UUID().uuidString
        let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        do {
            try await center.add(req)
            if case .seconds(let s) = n.timeout {
                Task {
                    try? await Task.sleep(for: .seconds(Double(s)))
                    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
                }
            }
        } catch {
            log.warning("notification add failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func showRecordingStarted(meetingName: String?) async { await show(.recordingStarted(meetingName: meetingName)) }
    func showRecordingStopped() async { await show(.recordingStopped()) }
    func showRecordingPaused() async { await show(.recordingPaused()) }
    func showRecordingResumed() async { await show(.recordingResumed()) }
    func showTranscriptionComplete(filePath: String?) async { await show(.transcriptionComplete(filePath: filePath)) }
    /// 发送测试通知（明确意图）：当场请求授权再发，绕过偏好门控。返回结果供 UI 反馈。
    /// .granted=已发送；.denied=系统未允许（需去系统设置）；.failed=投递失败。
    enum TestResult: Sendable { case granted, denied, failed }
    func showTestNotification() async -> TestResult {
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        settings.systemPermissionGranted = granted
        settings.consentGiven = true
        try? store.save(settings)
        guard granted else { return .denied }
        let content = UNMutableNotificationContent()
        content.title = "My Meeting"
        content.body = "测试通知 ✅ Test notification"
        if settings.notificationSound { content.sound = .default }
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        do { try await center.add(req); return .granted } catch { return .failed }
    }
    func showSystemError(_ error: String) async { await show(.systemError(error)) }
    func clearNotifications() async {
        center.removeAllDeliveredNotifications(); center.removeAllPendingNotificationRequests()
    }
}
