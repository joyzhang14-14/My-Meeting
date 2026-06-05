import Foundation
import GRDB

/// transcript_chunks 访问。
struct TranscriptChunkRepository: Sendable {
    let dbPool: DatabasePool

    /// upsert（主键 meeting_id）。入参校验照搬后端（10MB 上限等）。INSERT 不写 meeting_name。
    func saveTranscriptData(meetingID: String, text: String, model: String, modelName: String,
                            chunkSize: Int, overlap: Int) async throws {
        guard !meetingID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PersistenceError.invalidInput("meeting_id cannot be empty")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PersistenceError.invalidInput("transcript_text cannot be empty")
        }
        guard chunkSize > 0, overlap >= 0 else {
            throw PersistenceError.invalidInput("Invalid chunk_size or overlap values")
        }
        guard text.count <= 10_000_000 else {
            throw PersistenceError.invalidInput("Transcript text too large (>10MB)")
        }
        let now = isoNow()
        try await dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO transcript_chunks
                    (meeting_id, transcript_text, model, model_name, chunk_size, overlap, created_at)
                VALUES (:mid, :text, :model, :mn, :cs, :ov, :now)
                ON CONFLICT(meeting_id) DO UPDATE SET
                    transcript_text = excluded.transcript_text,
                    model = excluded.model,
                    model_name = excluded.model_name,
                    chunk_size = excluded.chunk_size,
                    overlap = excluded.overlap,
                    created_at = excluded.created_at
                """,
                arguments: ["mid": meetingID, "text": text, "model": model, "mn": modelName,
                            "cs": chunkSize, "ov": overlap, "now": now])
        }
    }

    /// INNER JOIN transcript_chunks × summary_processes。
    func getTranscriptData(meetingID: String) async throws -> TranscriptDataRow? {
        try await dbPool.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT tc.meeting_id AS mid, tc.meeting_name AS mn, tc.transcript_text AS txt,
                       tc.model AS model, tc.model_name AS model_name,
                       tc.chunk_size AS cs, tc.overlap AS ov,
                       sp.status AS status, sp.result AS result
                FROM transcript_chunks tc
                JOIN summary_processes sp ON tc.meeting_id = sp.meeting_id
                WHERE tc.meeting_id = :mid
                """, arguments: ["mid": meetingID])
            guard let row else { return nil }
            return TranscriptDataRow(
                meetingId: row["mid"], meetingName: row["mn"], transcriptText: row["txt"],
                model: row["model"], modelName: row["model_name"],
                chunkSize: row["cs"], overlap: row["ov"],
                status: row["status"], result: row["result"])
        }
    }
}
