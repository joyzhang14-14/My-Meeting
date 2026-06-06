import Foundation

/// 自定义 OpenAI 兼容端点配置（存 settings.customOpenAIConfig 列的 JSON）。
/// JSON: {endpoint, apiKey, model, maxTokens, temperature, topP}。详见 §14。
struct CustomOpenAIConfig: Codable, Sendable {
    var endpoint: String
    var apiKey: String
    var model: String
    var maxTokens: Int?
    var temperature: Double?
    var topP: Double?
}
