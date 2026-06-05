import Foundation
import GRDB

/// meeting_notes 访问。
struct MeetingNoteRepository: Sendable {
    let dbPool: DatabasePool

    func getNote(meetingID: String) async throws -> MeetingNote? {
        try await dbPool.read { db in try MeetingNote.fetchOne(db, key: meetingID) }
    }

    /// upsert by meeting_id。
    func saveNote(meetingID: String, markdown: String?, json: String?) async throws {
        let now = isoNow()
        try await dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO meeting_notes (meeting_id, notes_markdown, notes_json, created_at, updated_at)
                VALUES (:mid, :md, :json, :now, :now)
                ON CONFLICT(meeting_id) DO UPDATE SET
                    notes_markdown = :md, notes_json = :json, updated_at = :now
                """,
                arguments: ["mid": meetingID, "md": markdown, "json": json, "now": now])
        }
    }
}
