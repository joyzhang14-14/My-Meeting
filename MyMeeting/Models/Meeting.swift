import Foundation
import GRDB

/// 会议主表（meetings）。snake_case 列 ↔ camelCase 属性（用转换策略）。
struct Meeting: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String                       // "meeting-{uuid}"
    var title: String
    var createdAt: String                // ISO 8601（created_at）
    var updatedAt: String                // updated_at
    var folderPath: String?              // folder_path（M3）
    var templateName: String? = nil      // template_name：本会议用的录音模板名（标题下小字显示）
    static let databaseTableName = "meetings"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}

/// 会议详情（get_meeting 返回，字段名 load-bearing）。
struct MeetingDetails: Codable, Sendable {
    var id: String
    var title: String
    var createdAt: String
    var updatedAt: String
    var transcripts: [TranscriptItem]
    var templateName: String? = nil
}

struct TranscriptItem: Codable, Sendable {
    var id: String            // 真实 transcripts.id（transcript-{uuid}）
    var text: String          // = transcripts.transcript
    var timestamp: String
    var audioStartTime: Double?
    var audioEndTime: Double?
    var duration: Double?
    var speaker: String?
    var speakerLabel: String?   // 说话人分离结果（Speaker N / 真名）
}
