import Foundation
import GRDB

/// settings + transcript_settings 访问。密钥实际进 Keychain（列保留兼容但不写真实 key）。
struct SettingsRepository: Sendable {
    let dbPool: DatabasePool

    // MARK: - 摘要侧 settings（id='1'）

    func getModelConfig() async throws -> Settings? {
        try await dbPool.read { db in try Settings.fetchOne(db, key: "1") }
    }

    func saveModelConfig(provider: String, model: String, whisperModel: String,
                         ollamaEndpoint: String?) async throws {
        try await dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO settings (id, provider, model, whisperModel, ollamaEndpoint)
                VALUES ('1', :p, :m, :wm, :oe)
                ON CONFLICT(id) DO UPDATE SET
                    provider = :p, model = :m, whisperModel = :wm, ollamaEndpoint = :oe
                """,
                arguments: ["p": provider, "m": model, "wm": whisperModel, "oe": ollamaEndpoint])
        }
    }

    /// 实际写 Keychain（account=provider）。builtin-ai 无 key；custom-openai 改用 saveCustomOpenAIConfig。
    func saveApiKey(provider: String, apiKey: String) async throws {
        switch provider {
        case "builtin-ai": return
        case "custom-openai":
            throw PersistenceError.invalidInput("Use saveCustomOpenAIConfig for custom-openai")
        default:
            _ = try summaryColumn(for: provider)  // 校验 provider 合法
            Keychain.set(apiKey, account: provider)
        }
    }

    /// 实际从 Keychain 读。custom-openai 从 JSON 取 apiKey；builtin-ai 返回 nil。
    func getApiKey(provider: String) async throws -> String? {
        switch provider {
        case "builtin-ai": return nil
        case "custom-openai": return try await getCustomOpenAIConfig()?.apiKey
        default:
            _ = try summaryColumn(for: provider)
            return Keychain.get(account: provider)
        }
    }

    func deleteApiKey(provider: String) async throws {
        switch provider {
        case "builtin-ai": return
        case "custom-openai":
            try await dbPool.write { db in
                try db.execute(sql: "UPDATE settings SET customOpenAIConfig = NULL WHERE id = '1'")
            }
        default:
            _ = try summaryColumn(for: provider)
            Keychain.delete(account: provider)
        }
    }

    // MARK: - custom OpenAI（JSON 配置存 customOpenAIConfig 列）

    func getCustomOpenAIConfig() async throws -> CustomOpenAIConfig? {
        try await getModelConfig()?.customOpenAIConfigValue()
    }

    func saveCustomOpenAIConfig(_ config: CustomOpenAIConfig) async throws {
        let json = String(data: try JSONEncoder().encode(config), encoding: .utf8) ?? "{}"
        try await dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO settings (id, provider, model, whisperModel, customOpenAIConfig)
                VALUES ('1', 'custom-openai', :model, 'large-v3', :json)
                ON CONFLICT(id) DO UPDATE SET provider = 'custom-openai', customOpenAIConfig = :json
                """,
                arguments: ["model": config.model, "json": json])
        }
    }

    // MARK: - 转写侧 transcript_settings（id='1'）

    /// 无行返回默认 provider='localWhisper', model='large-v3'。
    func getTranscriptConfig() async throws -> TranscriptSettings {
        try await dbPool.read { db in
            try TranscriptSettings.fetchOne(db, key: "1")
                ?? TranscriptSettings(id: "1", provider: "localWhisper", model: "large-v3",
                                      whisperApiKey: nil, deepgramApiKey: nil, elevenLabsApiKey: nil,
                                      groqApiKey: nil, openaiApiKey: nil)
        }
    }

    func saveTranscriptConfig(provider: String, model: String) async throws {
        try await dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO transcript_settings (id, provider, model)
                VALUES ('1', :p, :m)
                ON CONFLICT(id) DO UPDATE SET provider = :p, model = :m
                """,
                arguments: ["p": provider, "m": model])
        }
    }

    func saveTranscriptApiKey(provider: String, apiKey: String) async throws {
        guard try transcriptColumn(for: provider) != nil else { return }  // parakeet 无 key
        Keychain.set(apiKey, account: "transcript:\(provider)")
    }

    func getTranscriptApiKey(provider: String) async throws -> String? {
        guard try transcriptColumn(for: provider) != nil else { return nil }
        return Keychain.get(account: "transcript:\(provider)")
    }

    // MARK: - provider → 列名映射（魔法映射，白名单）

    private func summaryColumn(for provider: String) throws -> String? {
        switch provider {
        case "openai": return "openaiApiKey"
        case "claude": return "anthropicApiKey"     // provider 名 claude，列名 anthropic
        case "groq": return "groqApiKey"
        case "ollama": return "ollamaApiKey"
        case "openrouter": return "openRouterApiKey"
        case "gemini": return "geminiApiKey"
        case "builtin-ai": return nil
        case "custom-openai": return nil
        default: throw PersistenceError.invalidInput("Invalid provider: \(provider)")
        }
    }

    private func transcriptColumn(for provider: String) throws -> String? {
        switch provider {
        case "localWhisper": return "whisperApiKey"
        case "parakeet", "qwen3-asr": return nil
        case "deepgram": return "deepgramApiKey"
        case "elevenlabs": return "elevenLabsApiKey"           // T-07：统一小写
        case "assemblyai": return "whisperApiKey"             // 无专列，复用作存在性标记；key 实读 Keychain（§12.7）
        case "groq": return "groqApiKey"
        case "openai": return "openaiApiKey"
        default: throw PersistenceError.invalidInput("Invalid transcript provider: \(provider)")
        }
    }
}
