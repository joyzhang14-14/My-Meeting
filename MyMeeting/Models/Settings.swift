import Foundation
import GRDB

/// 摘要 provider/模型配置（settings）。列名本就是 camelCase，**不要**用转换策略（属性名 = 列名）。
struct Settings: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String                       // 固定单行 '1'
    var provider: String
    var model: String
    var whisperModel: String             // camelCase 列名
    var groqApiKey: String?
    var openaiApiKey: String?
    var anthropicApiKey: String?         // provider 'claude' → 列 anthropicApiKey
    var ollamaApiKey: String?
    var openRouterApiKey: String?        // M2
    var ollamaEndpoint: String?          // M4
    var customOpenAIConfig: String?      // M6（JSON）
    var geminiApiKey: String?            // M10
    static let databaseTableName = "settings"
    // 不设转换策略 → 默认按属性名映射列名（camelCase 原样）
}

extension Settings {
    func customOpenAIConfigValue() -> CustomOpenAIConfig? {
        guard let json = customOpenAIConfig, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CustomOpenAIConfig.self, from: data)
    }
}
