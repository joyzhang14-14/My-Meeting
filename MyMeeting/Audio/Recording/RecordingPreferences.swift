import Foundation
import AppKit

struct BackendInfo: Codable, Sendable {
    var id: String
    var name: String
    var description: String
}

/// 录音偏好持久化（UserDefaults，键 "recording.preferences"）。
struct RecordingPreferences: Codable, Sendable {
    var saveFolder: URL
    var autoSave: Bool
    var fileFormat: String                  // "caf"
    var preferredMicDevice: String?
    var preferredSystemDevice: String?
    var systemAudioBackend: String?         // "screencapturekit" | "coreaudio"

    static let storeKey = "recording.preferences"

    static func makeDefault() -> RecordingPreferences {
        RecordingPreferences(saveFolder: defaultRecordingsFolder(), autoSave: true, fileFormat: "caf",
                             preferredMicDevice: nil, preferredSystemDevice: nil,
                             systemAudioBackend: "screencapturekit")
    }

    /// 默认录音目录 ~/Movies/My Meeting Recordings。
    static func defaultRecordingsFolder() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: ".")
        return base.appendingPathComponent("My Meeting Recordings", isDirectory: true)
    }

    static func ensureRecordingsDirectory(_ url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    static func generateRecordingFilename(format: String) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmmss"
        return "recording_\(df.string(from: Date())).\(format)"
    }

    static func load() -> RecordingPreferences {
        guard let data = UserDefaults.standard.data(forKey: storeKey),
              let prefs = try? JSONDecoder().decode(RecordingPreferences.self, from: data) else {
            return makeDefault()
        }
        return prefs
    }

    static func save(_ prefs: RecordingPreferences) throws {
        try ensureRecordingsDirectory(prefs.saveFolder)
        let data = try JSONEncoder().encode(prefs)
        UserDefaults.standard.set(data, forKey: storeKey)
    }

    // MARK: - 文件名/文件夹工具

    /// 净化文件名：/ \ : * ? " < > | 与控制字符 → _。
    static func sanitizeFilename(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = name.components(separatedBy: invalid).joined(separator: "_")
        return cleaned.trimmingCharacters(in: .whitespaces)
    }

    /// 建会议文件夹 <base>/<Sanitized>_<yyyy-MM-dd_HH-mm>/，可选建 .checkpoints。
    static func createMeetingFolder(base: URL, name: String, createCheckpoints: Bool) throws -> URL {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HH-mm"
        let folderName = "\(sanitizeFilename(name))_\(df.string(from: Date()))"
        let folder = base.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if createCheckpoints {
            try FileManager.default.createDirectory(
                at: folder.appendingPathComponent(".checkpoints", isDirectory: true),
                withIntermediateDirectories: true)
        }
        return folder
    }
}
