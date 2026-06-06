import Foundation
import GRDB

/// 摘要处理状态与结果（summary_processes）。主键兼外键 meeting_id（既是 process_id）。
struct SummaryProcess: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var meetingId: String                // 主键兼外键（meeting_id）
    var status: String                   // 'PENDING'|'completed'|'failed'|'cancelled'（大小写不统一，原样）
    var createdAt: String
    var updatedAt: String
    var error: String?
    var result: String?                  // 聚合摘要 JSON 字符串
    var startTime: String?               // start_time
    var endTime: String?                 // end_time
    var chunkCount: Int                  // chunk_count（默认 0）
    var processingTime: Double           // processing_time（默认 0.0）
    var metadata: String?                // JSON 字符串
    var resultBackup: String?            // result_backup（M5）
    var resultBackupTimestamp: String?   // result_backup_timestamp（M5）
    var id: String { meetingId }
    static let databaseTableName = "summary_processes"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}
