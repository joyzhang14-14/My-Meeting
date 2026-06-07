import Foundation

/// 给设置界面的模型条目（LLM，区别于 WhisperEngine.ModelInfo）。
struct LLMModelInfo: Codable, Identifiable, Sendable, Hashable {
    var id: String
    var displayName: String?
    var ownedBy: String?
    var contextLength: Int?
    var promptPrice: String?
    var completionPrice: String?
}

struct ChatMessage: Codable, Sendable {
    enum Role: String, Codable, Sendable { case system, user, assistant }
    var role: Role
    var content: String
}

/// 结构化输出 schema（name + 按需构建 dict，dict 只在 provider 内本地用，不跨并发边界）。
struct JSONSchema: Sendable {
    var name: String
    static func forSummaryResponse() -> JSONSchema { JSONSchema(name: "summary_response") }
    func schemaDictionary() -> [String: Any] { summaryResponseSchemaDict() }
}

enum ProviderError: Error, LocalizedError {
    case noAPIKey(String)
    case http(Int)
    case requestFailed(String)
    case parse(String)
    case decodeFailed(String)

    var errorDescription: String? {
        switch self {
        case .noAPIKey(let p): return "Missing API key for \(p)"
        case .http(let s): return "HTTP request failed with status: \(s)"
        case .requestFailed(let m): return "Failed to make HTTP request: \(m)"
        case .parse(let m): return "Failed to parse JSON response: \(m)"
        case .decodeFailed(let m): return "Failed to decode structured output: \(m)"
        }
    }
}

/// 统一提供商抽象：元信息查询 + 推理调用。
protocol SummaryProvider: Sendable {
    var displayName: String { get }
    var isLocal: Bool { get }
    func listModels() async throws -> [LLMModelInfo]
    func generateNotes(model: String, messages: [ChatMessage], schema: JSONSchema) async throws -> SummaryResponse
    func streamNotes(model: String, messages: [ChatMessage], schema: JSONSchema?) -> AsyncThrowingStream<String, Error>
}

enum ProviderKind: String, Sendable, CaseIterable {
    case openai, claude, groq, ollama, openrouter, builtinAI, customOpenAI, gemini, claudeCode, codex
    static func from(_ s: String) -> ProviderKind? {
        switch s.lowercased() {
        case "openai": return .openai
        case "claude": return .claude
        case "groq": return .groq
        case "ollama": return .ollama
        case "openrouter": return .openrouter
        case "builtin-ai", "local-llama", "localllama": return .builtinAI
        case "custom-openai": return .customOpenAI
        case "gemini": return .gemini
        case "claude-code", "claudecode": return .claudeCode
        case "codex": return .codex
        default: return nil
        }
    }
}

/// 按 kind 造对应 SummaryProvider 实例。builtinAI 走 §13 MLX（此处 nil）。
struct ProviderRegistry: Sendable {
    func provider(for kind: ProviderKind) -> SummaryProvider? {
        switch kind {
        case .claude: return AnthropicProvider()
        case .openai: return OpenAICompatibleProvider(displayName: "OpenAI",
                          baseURL: URL(string: "https://api.openai.com/v1")!, keychainAccount: "openai", kind: .openai)
        case .groq: return OpenAICompatibleProvider(displayName: "Groq",
                          baseURL: URL(string: "https://api.groq.com/openai/v1")!, keychainAccount: "groq", kind: .groq)
        case .openrouter: return OpenAICompatibleProvider(displayName: "OpenRouter",
                          baseURL: URL(string: "https://openrouter.ai/api/v1")!, keychainAccount: "openrouter",
                          extraHeaders: ["HTTP-Referer": "https://mymeeting.app", "X-Title": "My Meeting"], kind: .openrouter)
        case .gemini: return OpenAICompatibleProvider(displayName: "Gemini",
                          baseURL: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai")!,
                          keychainAccount: "gemini", kind: .openai)
        case .ollama: return OllamaProvider(endpoint: ConfigStore.snapshot.summary.ollamaEndpoint)   // 接上用户配的 endpoint
        case .customOpenAI: return nil   // 需 customOpenAIConfig（§15 处理）
        case .builtinAI: return nil       // 进程内 MLX（§13）
        case .claudeCode: return ClaudeCodeProvider()   // 终端已登录的 claude CLI
        case .codex: return CodexProvider()             // 终端已登录的 codex CLI
        }
    }
}

/// SummaryResponse 的 JSON Schema dict（§14.9，键名照 §3.3）。
func summaryResponseSchemaDict() -> [String: Any] {
    let block: [String: Any] = [
        "type": "object", "additionalProperties": false,
        "properties": [
            "id": ["type": "string"],
            "type": ["type": "string", "enum": ["text", "bullet", "heading1", "heading2"]],
            "content": ["type": "string"],
            "color": ["type": "string"],
        ],
        "required": ["id", "type", "content", "color"],
    ]
    let section: [String: Any] = [
        "type": "object", "additionalProperties": false,
        "properties": [
            "title": ["type": "string"],
            "blocks": ["type": "array", "items": ["$ref": "#/$defs/Block"]],
        ],
        "required": ["title", "blocks"],
    ]
    return [
        "type": "object", "additionalProperties": false,
        "properties": [
            "MeetingName": ["type": "string"],
            "People": section,
            "SessionSummary": ["$ref": "#/$defs/Section"],
            "CriticalDeadlines": ["$ref": "#/$defs/Section"],
            "KeyItemsDecisions": ["$ref": "#/$defs/Section"],
            "ImmediateActionItems": ["$ref": "#/$defs/Section"],
            "NextSteps": ["$ref": "#/$defs/Section"],
            "MeetingNotes": [
                "type": "object", "additionalProperties": false,
                "properties": [
                    "meeting_name": ["type": "string"],
                    "sections": ["type": "array", "items": ["$ref": "#/$defs/Section"]],
                ],
                "required": ["meeting_name", "sections"],
            ],
        ],
        "required": ["MeetingName", "People", "SessionSummary", "CriticalDeadlines",
                     "KeyItemsDecisions", "ImmediateActionItems", "NextSteps", "MeetingNotes"],
        "$defs": ["Block": block, "Section": section],
    ]
}
