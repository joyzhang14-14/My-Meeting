import Foundation
import GRDB

/// 分块摘要的输入记录（transcript_chunks）。主键兼外键 meeting_id。
struct TranscriptChunk: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var meetingId: String                // 主键兼外键（meeting_id）
    var meetingName: String?             // meeting_name（与 meetings.title 冗余）
    var transcriptText: String           // transcript_text，完整转录全文（摘要原料）
    var model: String                    // provider 标识
    var modelName: String                // model_name
    var chunkSize: Int?                  // chunk_size
    var overlap: Int?
    var createdAt: String                // created_at
    var id: String { meetingId }
    static let databaseTableName = "transcript_chunks"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}

/// get_transcript_data 的 INNER JOIN 结果（transcript_chunks × summary_processes）。
struct TranscriptDataRow: Codable, Sendable {
    var meetingId: String
    var meetingName: String?
    var transcriptText: String
    var model: String
    var modelName: String
    var chunkSize: Int?
    var overlap: Int?
    var status: String?
    var result: String?
}
