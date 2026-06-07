import Foundation
import GRDB

/// transcripts 落盘 + 全文搜索。
struct TranscriptRepository: Sendable {
    let dbPool: DatabasePool

    // MARK: - 说话人标签（说话人分离结果写回）

    /// 取某会议各转写段的时间轴（id + 起止秒），按起始排序。
    func segmentTimes(meetingID: String) async throws -> [(id: String, start: Double, end: Double)] {
        try await dbPool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, COALESCE(audio_start_time, 0) AS s, COALESCE(audio_end_time, 0) AS e
                FROM transcripts WHERE meeting_id = :mid ORDER BY s
                """, arguments: ["mid": meetingID])
                .map { (id: $0["id"], start: $0["s"], end: $0["e"]) }
        }
    }

    /// 取某会议里指定说话人标签的所有发言时间区间（被动标注建档用）。
    func speakerSegmentTimes(meetingID: String, label: String) async throws -> [(start: Double, end: Double)] {
        try await dbPool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT COALESCE(audio_start_time, 0) AS s, COALESCE(audio_end_time, 0) AS e
                FROM transcripts WHERE meeting_id = :mid AND speaker_label = :label ORDER BY s
                """, arguments: ["mid": meetingID, "label": label])
                .map { (start: $0["s"], end: $0["e"]) }
        }
    }

    /// 所有标注过某说话人名字的会议 id（换模型后用现有录音重训用）。
    func meetingsWithSpeakerLabel(_ label: String) async throws -> [String] {
        try await dbPool.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT meeting_id FROM transcripts WHERE speaker_label = :l", arguments: ["l": label])
        }
    }

    /// 批量写 speaker_label（id → 标签）。
    func setSpeakerLabels(_ labels: [String: String]) async throws {
        guard !labels.isEmpty else { return }
        try await dbPool.write { db in
            for (id, label) in labels {
                try db.execute(sql: "UPDATE transcripts SET speaker_label = :l WHERE id = :id",
                               arguments: ["l": label, "id": id])
            }
        }
    }

    /// 重命名某会议里的说话人标签（命名后回溯：把该说话人所有发言一起改名）。
    func renameSpeakerLabel(meetingID: String, from: String, to: String) async throws {
        try await dbPool.write { db in
            try db.execute(sql: "UPDATE transcripts SET speaker_label = :to WHERE meeting_id = :mid AND speaker_label = :from",
                           arguments: ["to": to, "mid": meetingID, "from": from])
        }
    }

    /// 事务保存：新建一条 meeting + 逐条插 transcripts。返回新建的 meeting_id。
    func saveTranscript(meetingTitle: String, segments: [TranscriptSegment],
                        folderPath: String?, templateName: String? = nil) async throws -> String {
        let meetingID = "meeting-\(UUID().uuidString)"
        let now = isoNow()
        try await dbPool.write { db in
            try Meeting(id: meetingID, title: meetingTitle, createdAt: now, updatedAt: now,
                        folderPath: folderPath, templateName: templateName).insert(db)
            for seg in segments {
                let t = Transcript(id: "transcript-\(UUID().uuidString)",
                                   meetingId: meetingID,
                                   transcript: seg.text, timestamp: now,
                                   summary: nil, actionItems: nil, keyPoints: nil,
                                   audioStartTime: seg.audioStartTime, audioEndTime: seg.audioEndTime,
                                   duration: seg.duration, speaker: seg.speaker)
                try t.insert(db)
            }
        }
        return meetingID
    }

    /// 重转录覆盖写（§8.5.5）：单事务内 DELETE 旧 transcripts + 插入新段。meeting 不动。
    func replaceTranscripts(meetingID: String, segments: [TranscriptSegment]) async throws {
        let now = isoNow()
        try await dbPool.write { db in
            try db.execute(sql: "DELETE FROM transcripts WHERE meeting_id = :mid", arguments: ["mid": meetingID])
            for seg in segments {
                let t = Transcript(id: "transcript-\(UUID().uuidString)",
                                   meetingId: meetingID,
                                   transcript: seg.text, timestamp: now,
                                   summary: nil, actionItems: nil, keyPoints: nil,
                                   audioStartTime: seg.audioStartTime, audioEndTime: seg.audioEndTime,
                                   duration: seg.duration, speaker: seg.speaker)
                try t.insert(db)
            }
        }
    }

    /// 录音实时追加单段：直接插一条 transcripts，不新建 meeting。
    func appendTranscript(meetingID: String, transcript: String, timestamp: String,
                          summary: String = "", actionItems: String = "", keyPoints: String = "",
                          audioStartTime: Double? = nil, audioEndTime: Double? = nil,
                          duration: Double? = nil, speaker: String? = nil) async throws {
        try await dbPool.write { db in
            let t = Transcript(id: "transcript-\(UUID().uuidString)",
                               meetingId: meetingID,
                               transcript: transcript, timestamp: timestamp,
                               summary: summary, actionItems: actionItems, keyPoints: keyPoints,
                               audioStartTime: audioStartTime, audioEndTime: audioEndTime,
                               duration: duration, speaker: speaker)
            try t.insert(db)
        }
    }

    /// 全文搜索（FTS5），返回带上下文片段的结果。
    func searchTranscripts(query: String) async throws -> [TranscriptSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return try await dbPool.read { db in
            // 短查询（<3 字符）trigram 无法匹配 → LIKE 兜底
            if trimmed.count < 3 {
                let escaped = trimmed.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
                let rows = try Row.fetchAll(db, sql: """
                    SELECT m.id AS mid, m.title AS title, t.transcript AS transcript, t.timestamp AS ts
                    FROM transcripts t JOIN meetings m ON m.id = t.meeting_id
                    WHERE t.transcript LIKE :like ESCAPE '\\' ORDER BY t.timestamp DESC LIMIT 100
                    """, arguments: ["like": "%\(escaped)%"])
                return rows.map { row in
                    TranscriptSearchResult(id: row["mid"], title: row["title"],
                        matchContext: makeMatchContext(row["transcript"], query: trimmed), timestamp: row["ts"])
                }
            }
            guard let pattern = FTS5Pattern(matchingPhrase: trimmed) else { return [] }
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.id AS mid, m.title AS title,
                       snippet(transcript_ft, 0, '【', '】', '…', 24) AS snip, t.timestamp AS ts
                FROM transcript_ft
                JOIN transcripts t ON t.rowid = transcript_ft.rowid
                JOIN meetings m    ON m.id = t.meeting_id
                WHERE transcript_ft MATCH :pattern
                ORDER BY rank LIMIT 100
                """,
                arguments: ["pattern": pattern])
            return rows.map { row in
                TranscriptSearchResult(
                    id: row["mid"], title: row["title"],
                    matchContext: (row["snip"] as String?) ?? "",
                    timestamp: row["ts"])
            }
        }
    }
}

/// 匹配点前后各 100 字符的上下文片段（Unicode 安全，按 Character 切）。
func makeMatchContext(_ transcript: String, query: String) -> String {
    let chars = Array(transcript)
    let lower = transcript.lowercased()
    if let r = lower.range(of: query.lowercased()) {
        let matchStart = lower.distance(from: lower.startIndex, to: r.lowerBound)
        let start = max(0, matchStart - 100)
        let end = min(chars.count, matchStart + query.count + 100)
        guard start < end else { return String(chars.prefix(200)) }
        var ctx = String(chars[start..<end])
        if start > 0 { ctx = "..." + ctx }
        if end < chars.count { ctx = ctx + "..." }
        return ctx
    } else {
        return String(chars.prefix(200))
    }
}
