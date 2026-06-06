import Foundation
import GRDB

/// 会议期间用户手记（meeting_notes，Markdown + JSON 双存）。
struct MeetingNote: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var meetingId: String                // 主键（meeting_id）
    var notesMarkdown: String?           // notes_markdown
    var notesJson: String?               // notes_json
    var createdAt: String
    var updatedAt: String
    var id: String { meetingId }
    static let databaseTableName = "meeting_notes"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}
