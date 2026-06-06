import Foundation

/// 全文搜索结果（每条带上下文片段）。
struct TranscriptSearchResult: Codable, Sendable, Identifiable {
    var id: String            // meeting_id
    var title: String
    var matchContext: String  // 匹配点前后各 100 字符片段
    var timestamp: String
}

/// 遗留库检测结果（Homebrew 路径等）。
struct DatabaseCheckResult: Codable, Sendable {
    var exists: Bool
    var size: UInt64
}
