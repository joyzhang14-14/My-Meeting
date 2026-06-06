import Foundation

// 摘要结构化输出契约（奠基 §3.3）。键名大小写/拼写不可改——聚合逻辑与 UI 按精确键名匹配。

enum BlockType: String, Codable, Sendable {
    case text, bullet, heading1, heading2
}

struct Block: Codable, Identifiable, Sendable {
    var id: String
    var type: BlockType       // 'bullet'|'heading1'|'heading2'|'text'
    var content: String
    var color: String         // 仅 "gray" 或 ""（默认色）有意义
}

struct SummarySection: Codable, Sendable {
    var title: String
    var blocks: [Block]
}

struct MeetingNotes: Codable, Sendable {
    var meeting_name: String
    var sections: [SummarySection]
}

struct People: Codable, Sendable {  // 与 SummarySection 同形
    var title: String
    var blocks: [Block]
}

/// 每个 chunk 调 LLM 返回的对象（不是整篇最终结果）。键名 PascalCase 不可改（铁律 #8）。
struct SummaryResponse: Codable, Sendable {
    var MeetingName: String
    var People: People
    var SessionSummary: SummarySection
    var CriticalDeadlines: SummarySection
    var KeyItemsDecisions: SummarySection
    var ImmediateActionItems: SummarySection
    var NextSteps: SummarySection
    var MeetingNotes: MeetingNotes
}
