import Foundation
import GRDB

/// 录音模板：一套可复用的录音配置预设。New Recording 一键套用（这场是 A&B、那场 C&D…）。
/// languages / attendeeIds 以 JSON 存进 TEXT 列（GRDB 自动）。设备存 AudioDevice.id（"name|type"），nil=Default。
struct RecordingTemplate: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String
    var name: String
    var transcriptProvider: String      // transcript_provider
    var transcriptModel: String         // transcript_model
    var vadMode: String                 // vad_mode（rms / silero）
    var languages: [String]             // 要转写的语言（空=Auto Detect）
    var systemEnabled: Bool             // system_enabled（false=不录系统声音）
    var systemDevice: String?           // system_device（AudioDevice.id；nil=Default）
    var micEnabled: Bool                // mic_enabled（false=不录麦克风）
    var micDevice: String?              // mic_device
    var attendeeIds: [String]           // attendee_ids（训练好的声纹 id）
    var createdAt: String               // created_at

    static let databaseTableName = "recording_templates"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase

    init(id: String = "tmpl-\(UUID().uuidString)", name: String,
         transcriptProvider: String, transcriptModel: String, vadMode: String,
         languages: [String], systemEnabled: Bool, systemDevice: String?,
         micEnabled: Bool, micDevice: String?, attendeeIds: [String], createdAt: String) {
        self.id = id; self.name = name
        self.transcriptProvider = transcriptProvider; self.transcriptModel = transcriptModel
        self.vadMode = vadMode; self.languages = languages
        self.systemEnabled = systemEnabled; self.systemDevice = systemDevice
        self.micEnabled = micEnabled; self.micDevice = micDevice
        self.attendeeIds = attendeeIds; self.createdAt = createdAt
    }
}
