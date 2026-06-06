import Foundation
import GRDB

/// 转写 provider/模型配置（transcript_settings）。列名 camelCase，同样不转换。
struct TranscriptSettings: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String                       // 固定单行 '1'
    var provider: String
    var model: String
    var whisperApiKey: String?
    var deepgramApiKey: String?
    var elevenLabsApiKey: String?
    var groqApiKey: String?
    var openaiApiKey: String?
    static let databaseTableName = "transcript_settings"
}
