import Foundation
import GRDB

/// settings + transcript_settings 访问。
/// 重构：**非密配置（provider/模型/端点）改存 ConfigStore（~/.mymeeting/config.toml）**；
/// API key 仍进 Keychain；会议内容仍在 GRDB。方法签名保持不变，消费方无需改动。
/// （dbPool 字段保留以兼容构造，本类已不再读写 settings/transcript_settings 表。）
struct SettingsRepository: Sendable {
    let dbPool: DatabasePool

    // MARK: - 摘要侧 settings（config.summary）

    /// 由 ConfigStore 快照构造一个 Settings 记录（兼容旧返回类型）。密钥列留空（key 在 Keychain）。
    func getModelConfig() async throws -> Settings? {
        let s = ConfigStore.snapshot.summary
        return Settings(id: "1", provider: s.provider, model: s.model, whisperModel: s.whisperModel,
                        groqApiKey: nil, openaiApiKey: nil, anthropicApiKey: nil, ollamaApiKey: nil,
                        openRouterApiKey: nil, ollamaEndpoint: s.ollamaEndpoint,
                        customOpenAIConfig: customOpenAIJSON(s.customOpenAI), geminiApiKey: nil)
    }

    func saveModelConfig(provider: String, model: String, whisperModel: String,
                         ollamaEndpoint: String?) async throws {
        await ConfigStore.shared.update {
            $0.summary.provider = provider
            $0.summary.model = model
            $0.summary.whisperModel = whisperModel
            $0.summary.ollamaEndpoint = ollamaEndpoint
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

    /// 实际从 Keychain 读。custom-openai 从配置取 apiKey；builtin-ai 返回 nil。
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
            Keychain.delete(account: "custom-openai")
            await ConfigStore.shared.update { $0.summary.customOpenAI = nil }
        default:
            _ = try summaryColumn(for: provider)
            Keychain.delete(account: provider)
        }
    }

    // MARK: - custom OpenAI（非密配置进 config.summary.customOpenAI；apiKey 进 Keychain）

    func getCustomOpenAIConfig() async throws -> CustomOpenAIConfig? {
        guard let co = ConfigStore.snapshot.summary.customOpenAI else { return nil }
        return CustomOpenAIConfig(endpoint: co.endpoint, apiKey: Keychain.get(account: "custom-openai") ?? "",
                                  model: co.model, maxTokens: co.maxTokens,
                                  temperature: co.temperature, topP: co.topP)
    }

    func saveCustomOpenAIConfig(_ config: CustomOpenAIConfig) async throws {
        Keychain.set(config.apiKey, account: "custom-openai")   // 密钥进 Keychain
        await ConfigStore.shared.update {
            $0.summary.provider = "custom-openai"
            $0.summary.customOpenAI = Config.CustomOpenAI(endpoint: config.endpoint, model: config.model,
                maxTokens: config.maxTokens, temperature: config.temperature, topP: config.topP)
        }
    }

    /// 把非密 customOpenAI + Keychain 里的 apiKey 拼回 JSON 字符串（兼容 Settings.customOpenAIConfigValue()）。
    private func customOpenAIJSON(_ co: Config.CustomOpenAI?) -> String? {
        guard let co else { return nil }
        let cfg = CustomOpenAIConfig(endpoint: co.endpoint, apiKey: Keychain.get(account: "custom-openai") ?? "",
                                     model: co.model, maxTokens: co.maxTokens,
                                     temperature: co.temperature, topP: co.topP)
        guard let data = try? JSONEncoder().encode(cfg) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - 转写侧 transcript_settings（config.transcription）

    /// 无配置返回默认 provider='localWhisper', model='large-v3'（与旧行为一致）。
    func getTranscriptConfig() async throws -> TranscriptSettings {
        let t = ConfigStore.snapshot.transcription
        return TranscriptSettings(id: "1", provider: t.provider, model: t.model,
                                  whisperApiKey: nil, deepgramApiKey: nil, elevenLabsApiKey: nil,
                                  groqApiKey: nil, openaiApiKey: nil)
    }

    func saveTranscriptConfig(provider: String, model: String) async throws {
        await ConfigStore.shared.update {
            $0.transcription.provider = provider
            $0.transcription.model = model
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

    // MARK: - provider → 列名映射（白名单校验，沿用）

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
        case "elevenlabs": return "elevenLabsApiKey"
        case "assemblyai": return "whisperApiKey"
        case "groq": return "groqApiKey"
        case "openai": return "openaiApiKey"
        default: throw PersistenceError.invalidInput("Invalid transcript provider: \(provider)")
        }
    }
}
