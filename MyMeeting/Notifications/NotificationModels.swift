import Foundation

enum NotificationType: Codable, Sendable, Equatable {
    case recordingStarted, recordingStopped, recordingPaused, recordingResumed
    case transcriptionComplete
    case meetingReminder(UInt64)
    case systemError(String)
    case test
}

enum NotificationPriority: Codable, Sendable { case low, normal, high, critical }
enum NotificationTimeout: Codable, Sendable { case never, seconds(UInt64), `default` }

struct NotificationAction: Codable, Sendable {
    var id: String
    var title: String
}

/// 通知模型（命名 AppNotification 避开 Foundation.Notification）。
struct AppNotification: Codable, Sendable {
    var id: String?
    var title: String
    var body: String
    var notificationType: NotificationType
    var priority: NotificationPriority = .normal
    var timeout: NotificationTimeout = .default
    var sound: Bool = true
    var actions: [NotificationAction] = []

    init(title: String, body: String, type: NotificationType) {
        self.title = title; self.body = body; self.notificationType = type
    }

    // 工厂（文案/优先级/超时照搬 §16.1.1）
    static func recordingStarted(meetingName: String?) -> AppNotification {
        let body = meetingName.map { "Recording started for meeting: \($0)" }
            ?? "Recording started. Please let participants know you are recording."
        var n = AppNotification(title: "My Meeting", body: body, type: .recordingStarted)
        n.priority = .high; n.timeout = .seconds(5); return n
    }
    static func recordingStopped() -> AppNotification {
        var n = AppNotification(title: "My Meeting", body: "Recording has been stopped and saved", type: .recordingStopped)
        n.timeout = .seconds(3); return n
    }
    static func recordingPaused() -> AppNotification {
        var n = AppNotification(title: "My Meeting", body: "Recording paused", type: .recordingPaused)
        n.timeout = .seconds(3); return n
    }
    static func recordingResumed() -> AppNotification {
        var n = AppNotification(title: "My Meeting", body: "Recording resumed", type: .recordingResumed)
        n.timeout = .seconds(3); return n
    }
    static func meetingReminder(minutesUntil: UInt64, meetingTitle: String?) -> AppNotification {
        let t = meetingTitle.map { "「\($0)」" } ?? ""
        var n = AppNotification(title: "My Meeting", body: "Meeting\(t) starts in \(minutesUntil) minutes", type: .meetingReminder(minutesUntil))
        n.priority = .high; n.timeout = .seconds(10); return n
    }
    static func transcriptionComplete(filePath: String?) -> AppNotification {
        var n = AppNotification(title: "My Meeting", body: "Transcription complete", type: .transcriptionComplete)
        n.timeout = .seconds(5); return n
    }
    static func systemError(_ error: String) -> AppNotification {
        var n = AppNotification(title: "My Meeting Error", body: error, type: .systemError(error))
        n.priority = .critical; n.timeout = .never; return n
    }
    static func testNotification() -> AppNotification {
        var n = AppNotification(title: "My Meeting", body: "Test notification", type: .test)
        n.timeout = .seconds(5); return n
    }
}

struct NotificationPreferences: Codable, Sendable {
    var showRecordingStarted = false
    var showRecordingStopped = false
    var showRecordingPaused = true
    var showRecordingResumed = true
    var showTranscriptionComplete = true
    var showMeetingReminders = true
    var showSystemErrors = true
    var meetingReminderMinutes: [UInt64] = [15, 5]
}

struct NotificationSettings: Codable, Sendable {
    var recordingNotifications = true
    var timeBasedReminders = true
    var meetingReminders = true
    var respectDoNotDisturb = true
    var notificationSound = true
    var systemPermissionGranted = false
    var consentGiven = false
    var manualDndMode = false
    var notificationPreferences = NotificationPreferences()

    static let `default` = NotificationSettings()
}
