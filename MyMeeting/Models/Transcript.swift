import Foundation
import GRDB

/// 转录片段（transcripts）。snake_case 列 ↔ camelCase 属性。
struct Transcript: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String                       // "transcript-{uuid}"
    var meetingId: String                // meeting_id（外键）
    var transcript: String               // 该段转录文本
    var timestamp: String
    var summary: String?
    var actionItems: String?             // action_items
    var keyPoints: String?               // key_points
    var audioStartTime: Double?          // audio_start_time（M3）
    var audioEndTime: Double?            // audio_end_time（M3）
    var duration: Double?                // 片段时长秒（M3）
    var speaker: String?                 // 'mic' | 'system'（M8）
    var speakerLabel: String? = nil      // speaker_label：说话人分离结果（Speaker N / 真名）
    static let databaseTableName = "transcripts"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}
