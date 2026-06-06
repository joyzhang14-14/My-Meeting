import Foundation
import GRDB

/// 摘要状态机（§15.10）。
enum SummaryStatus: Sendable {
    case notFound
    case processing
    case failed(String?)
    case completed(SummaryResponse)
    case internalError
}

/// 会议门面（§15.2）：聚合 Repository 的 async 接口（替代原 15 个 HTTP 端点）。
struct MeetingService: Sendable {
    let dbPool: DatabasePool

    func getMeetings() async throws -> [Meeting] { try await MeetingRepository(dbPool: dbPool).getMeetings() }
    func getMeeting(_ id: String) async throws -> MeetingDetails? { try await MeetingRepository(dbPool: dbPool).getMeeting(id: id) }
    func deleteMeeting(_ id: String) async throws -> Bool { try await MeetingRepository(dbPool: dbPool).deleteMeeting(id: id) }
    func saveMeetingTitle(_ id: String, _ title: String) async throws -> Bool {
        try await MeetingRepository(dbPool: dbPool).updateMeetingTitle(id: id, newTitle: title)
    }
    func searchTranscripts(_ q: String) async throws -> [TranscriptSearchResult] {
        try await TranscriptRepository(dbPool: dbPool).searchTranscripts(query: q)
    }
}

extension SummaryService {
    /// 查询会议摘要状态（§15.10）。
    func summary(meetingID: String) async -> SummaryStatus {
        guard let proc = try? await SummaryRepository(dbPool: dbPool).getSummaryData(meetingID: meetingID) else { return .notFound }
        switch proc.status.lowercased() {
        case "pending", "processing", "started": return .processing
        case "failed", "cancelled": return .failed(proc.error)
        case "completed":
            if let r = proc.result, let d = r.data(using: .utf8),
               let s = try? JSONDecoder().decode(SummaryResponse.self, from: d) { return .completed(s) }
            return .internalError
        default: return .internalError
        }
    }
}
