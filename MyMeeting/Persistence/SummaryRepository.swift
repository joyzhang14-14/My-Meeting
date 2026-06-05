import Foundation
import GRDB

/// summary_processes 访问（含备份/恢复机制）。
struct SummaryRepository: Sendable {
    let dbPool: DatabasePool

    /// 取摘要进度记录。
    func getSummaryData(meetingID: String) async throws -> SummaryProcess? {
        try await dbPool.read { db in try SummaryProcess.fetchOne(db, key: meetingID) }
    }

    /// 仅当会议同时有 transcript_chunks 与 summary_processes 行时返回。
    func getSummaryDataForMeeting(meetingID: String) async throws -> SummaryProcess? {
        try await dbPool.read { db in
            let exists = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM transcript_chunks tc
                    JOIN summary_processes sp ON tc.meeting_id = sp.meeting_id
                    WHERE tc.meeting_id = :mid)
                """, arguments: ["mid": meetingID]) ?? false
            guard exists else { return nil }
            return try SummaryProcess.fetchOne(db, key: meetingID)
        }
    }

    /// upsert 为 'PENDING'；冲突时把现有 result 备份到 result_backup。
    func createOrResetProcess(meetingID: String) async throws {
        let now = isoNow()
        try await dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO summary_processes
                    (meeting_id, status, created_at, updated_at, start_time, result, error)
                VALUES (:mid, 'PENDING', :now, :now, :now, NULL, NULL)
                ON CONFLICT(meeting_id) DO UPDATE SET
                    status = 'PENDING',
                    updated_at = excluded.updated_at,
                    start_time = excluded.start_time,
                    result_backup = result,
                    result_backup_timestamp = excluded.updated_at,
                    result = result,
                    error = NULL
                """,
                arguments: ["mid": meetingID, "now": now])
        }
    }

    /// completed：写 result/chunk_count/processing_time/end_time，清空备份（单重编码）。
    func updateProcessCompleted<T: Encodable & Sendable>(
        meetingID: String, result: T, chunkCount: Int, processingTime: Double) async throws {
        let json = String(data: try JSONEncoder().encode(result), encoding: .utf8) ?? "{}"
        let now = isoNow()
        try await dbPool.write { db in
            try db.execute(sql: """
                UPDATE summary_processes SET
                    status = 'completed', result = :result, chunk_count = :cc,
                    processing_time = :pt, updated_at = :now, end_time = :now,
                    result_backup = NULL, result_backup_timestamp = NULL, error = NULL
                WHERE meeting_id = :mid
                """,
                arguments: ["result": json, "cc": chunkCount, "pt": processingTime,
                            "now": now, "mid": meetingID])
        }
    }

    /// failed：result 从 COALESCE(result_backup, result) 恢复，清空备份。error 净化 + 截断 1000。
    func updateProcessFailed(meetingID: String, error: String) async throws {
        let sanitized = error.replacingOccurrences(of: "\n", with: " ")
                             .replacingOccurrences(of: "\r", with: "")
        let truncated = String(sanitized.prefix(1000))
        let now = isoNow()
        try await dbPool.write { db in
            try db.execute(sql: """
                UPDATE summary_processes SET
                    result = COALESCE(result_backup, result),
                    status = 'failed', error = :err, updated_at = :now, end_time = :now,
                    result_backup = NULL, result_backup_timestamp = NULL
                WHERE meeting_id = :mid
                """,
                arguments: ["err": truncated, "now": now, "mid": meetingID])
        }
    }

    /// cancelled：从备份恢复，error 置 'Generation was cancelled by user'。
    func updateProcessCancelled(meetingID: String) async throws {
        let now = isoNow()
        try await dbPool.write { db in
            try db.execute(sql: """
                UPDATE summary_processes SET
                    result = COALESCE(result_backup, result),
                    status = 'cancelled', error = 'Generation was cancelled by user',
                    updated_at = :now, end_time = :now,
                    result_backup = NULL, result_backup_timestamp = NULL
                WHERE meeting_id = :mid
                """,
                arguments: ["now": now, "mid": meetingID])
        }
    }

    /// 把 summary 写入 result 列并更新双方 updated_at。会议不存在返回 false（单重编码）。
    func updateMeetingSummary<T: Encodable & Sendable>(meetingID: String, summary: T) async throws -> Bool {
        let json = String(data: try JSONEncoder().encode(summary), encoding: .utf8) ?? "{}"
        let now = isoNow()
        return try await dbPool.write { db in
            guard try Meeting.exists(db, key: meetingID) else { return false }
            try db.execute(sql: """
                INSERT INTO summary_processes (meeting_id, status, created_at, updated_at, result)
                VALUES (:mid, 'completed', :now, :now, :r)
                ON CONFLICT(meeting_id) DO UPDATE SET result = :r, updated_at = :now
                """,
                arguments: ["mid": meetingID, "now": now, "r": json])
            try db.execute(sql: "UPDATE meetings SET updated_at = :now WHERE id = :mid",
                           arguments: ["now": now, "mid": meetingID])
            return true
        }
    }
}
