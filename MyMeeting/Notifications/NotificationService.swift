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

    /// macOS 无公开 Focus/DND 查询 API → 返回 false（§14/§16）。
    func isDNDActive() async -> Bool { settings.manualDndMode }

    func show(_ n: AppNotification) async {
        guard settings.consentGiven else { return }
        let content = UNMutableNotificationContent()
        content.title = n.title
        content.body = n.body
        if n.sound, settings.notificationSound { content.sound = .default }
        if case .critical = n.priority { content.interruptionLevel = .critical }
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
    func showTestNotification() async { await show(.testNotification()) }
    func showSystemError(_ error: String) async { await show(.systemError(error)) }
}
