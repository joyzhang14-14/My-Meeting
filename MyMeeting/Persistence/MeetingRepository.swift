import Foundation
import GRDB

/// meetings 表访问。
struct MeetingRepository: Sendable {
    let dbPool: DatabasePool

    /// 全部会议，按 created_at DESC。
    func getMeetings() async throws -> [Meeting] {
        try await dbPool.read { db in
            try Meeting.order(Column("created_at").desc).fetchAll(db)
        }
    }

    /// 会议详情 + 全部 transcripts（按 audio_start_time ASC）。不存在返回 nil。
    func getMeeting(id meetingID: String) async throws -> MeetingDetails? {
        try await dbPool.read { db in
            guard let m = try Meeting.fetchOne(db, key: meetingID) else { return nil }
            let txs = try Transcript
                .filter(Column("meeting_id") == meetingID)
                .order(Column("audio_start_time").asc)
                .fetchAll(db)
            let items = txs.map { t in
                TranscriptItem(id: t.id, text: t.transcript, timestamp: t.timestamp,
                               audioStartTime: t.audioStartTime, audioEndTime: t.audioEndTime,
                               duration: t.duration, speaker: t.speaker, speakerLabel: t.speakerLabel)
            }
            return MeetingDetails(id: m.id, title: m.title, createdAt: m.createdAt,
                                  updatedAt: m.updatedAt, transcripts: items, templateName: m.templateName)
        }
    }

    /// 只取元数据（不含 transcripts），用于分页。
    func getMeetingMetadata(id meetingID: String) async throws -> Meeting? {
        try await dbPool.read { db in try Meeting.fetchOne(db, key: meetingID) }
    }

    /// 分页取 transcripts（audio_start_time ASC），返回 (本页, 总条数)。
    func getMeetingTranscripts(id meetingID: String, limit: Int, offset: Int)
        async throws -> (transcripts: [Transcript], total: Int) {
        try await dbPool.read { db in
            let total = try Transcript.filter(Column("meeting_id") == meetingID).fetchCount(db)
            let txs = try Transcript
                .filter(Column("meeting_id") == meetingID)
                .order(Column("audio_start_time").asc)
                .limit(limit, offset: offset)
                .fetchAll(db)
            return (txs, total)
        }
    }

    /// 只改 title + updated_at；不存在返回 false。
    func updateMeetingTitle(id meetingID: String, newTitle: String) async throws -> Bool {
        let now = isoNow()
        return try await dbPool.write { db in
            guard try Meeting.exists(db, key: meetingID) else { return false }
            try db.execute(sql: "UPDATE meetings SET title = :title, updated_at = :now WHERE id = :id",
                           arguments: ["title": newTitle, "now": now, "id": meetingID])
            return true
        }
    }

    /// 回填 meeting 的来源模板名（导入用模板时）。
    func setTemplateName(id meetingID: String, name: String) async throws {
        try await dbPool.write { db in
            try db.execute(sql: "UPDATE meetings SET template_name = :n WHERE id = :id", arguments: ["n": name, "id": meetingID])
        }
    }

    /// 同时改 meetings.title 与 transcript_chunks.meeting_name（保持冗余同步）；不存在返回 false。
    func updateMeetingName(id meetingID: String, newTitle: String) async throws -> Bool {
        let now = isoNow()
        return try await dbPool.write { db in
            guard try Meeting.exists(db, key: meetingID) else { return false }
            try db.execute(sql: "UPDATE meetings SET title = :title, updated_at = :now WHERE id = :id",
                           arguments: ["title": newTitle, "now": now, "id": meetingID])
            try db.execute(sql: "UPDATE transcript_chunks SET meeting_name = :title WHERE meeting_id = :id",
                           arguments: ["title": newTitle, "id": meetingID])
            return true
        }
    }

    /// 删会议（开外键 + ON DELETE CASCADE → 删 meetings 行即级联删子表）。
    /// 空校验失败抛错；不存在返回 false。
    func deleteMeeting(id meetingID: String) async throws -> Bool {
        guard !meetingID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PersistenceError.invalidInput("meeting_id cannot be empty")
        }
        return try await dbPool.write { db in
            guard try Meeting.exists(db, key: meetingID) else { return false }
            try Meeting.deleteOne(db, key: meetingID)
            return true
        }
    }
}
