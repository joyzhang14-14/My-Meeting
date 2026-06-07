import SwiftUI

/// Connections：API keys（AI 摘要 + 云端转写）+ 音频后端。
/// 转写引擎/模型/VAD 在 New Recording 卡片；摘要 provider/model 在每条会议的 Summary 页。
struct ConnectionsSettingsTab: View {
    @Environment(AppModel.self) private var model
    // AI 摘要 key
    @State private var sumKeyProvider = "claude"
    @State private var sumKey = ""
    @State private var sumEndpoint = ""
    @State private var sumSaved = false
    // 云端转写 key
    @State private var txKeyProvider = "elevenlabs"
    @State private var txKey = ""
    @State private var txSaved = false
    // 本地 Ollama endpoint
    @State private var ollamaEndpoint = ConfigStore.snapshot.summary.ollamaEndpoint ?? ""
    @State private var ollamaSaved = false
    // 音频后端
    @State private var backend = AudioBackendStore.shared.current

    private let sumKeyProviders = ["claude", "openai", "groq", "openrouter", "gemini", "custom-openai"]
    private let txKeyProviders = ["elevenlabs", "assemblyai", "deepgram"]
    private func label(_ p: String) -> String {
        switch p {
        case "claude": return "Anthropic API"
        case "openai": return "OpenAI"
        case "custom-openai": return "Custom OpenAI-compatible"
        case "elevenlabs": return "ElevenLabs"
        case "assemblyai": return "AssemblyAI"
        case "deepgram": return "Deepgram"
        default: return p.capitalized
        }
    }

    var body: some View {
        Form {
            SwiftUI.Section("AI Summary Keys") {
                Picker("Provider", selection: $sumKeyProvider) {
                    ForEach(sumKeyProviders, id: \.self) { Text(label($0)).tag($0) }
                }
                if sumKeyProvider == "custom-openai" {
                    TextField("Endpoint (OpenAI-compatible, e.g. https://host/v1)", text: $sumEndpoint)
                }
                SecureField("API Key", text: $sumKey)
                HStack {
                    Button("Save") { saveSum() }.buttonStyle(.borderedProminent)
                    if sumSaved { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption) }
                }
                Text("Pick the summary model per meeting on its Summary tab. Claude Code / Codex use your terminal login (no key); Ollama is local.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            SwiftUI.Section("Cloud Transcription Keys") {
                Picker("Provider", selection: $txKeyProvider) {
                    ForEach(txKeyProviders, id: \.self) { Text(label($0)).tag($0) }
                }
                SecureField("API Key", text: $txKey)
                HStack {
                    Button("Save") { saveTx() }.buttonStyle(.bordered).controlSize(.small)
                    if txSaved { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption) }
                }
                Text("Choose the transcription engine on the New Recording card. These keys are only for the cloud engines.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            SwiftUI.Section("Local AI (Ollama)") {
                TextField("Endpoint (default http://localhost:11434/v1)", text: $ollamaEndpoint)
                HStack {
                    Button("Save") { saveOllama() }.buttonStyle(.bordered).controlSize(.small)
                    if ollamaSaved { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption) }
                }
            }

            SwiftUI.Section("System Audio Backend") {
                Picker("Backend", selection: $backend) {
                    ForEach(AudioBackend.available, id: \.self) { Text($0.name).tag($0) }
                }
                .onChange(of: backend) { _, new in AudioBackendStore.shared.current = new }
                Text(backend.description).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { await loadSum(); await loadTx() }
        .onChange(of: sumKeyProvider) { _, _ in sumSaved = false; Task { await loadSum() } }
        .onChange(of: txKeyProvider) { _, _ in txSaved = false; Task { await loadTx() } }
    }

    private func loadSum() async {
        let repo = SettingsRepository(dbPool: model.dbPool)
        if sumKeyProvider == "custom-openai", let c = try? await repo.getCustomOpenAIConfig() {
            sumEndpoint = c.endpoint; sumKey = c.apiKey
        } else {
            sumKey = ((try? await repo.getApiKey(provider: sumKeyProvider)) ?? nil) ?? ""
        }
    }
    private func loadTx() async {
        txKey = ((try? await SettingsRepository(dbPool: model.dbPool).getTranscriptApiKey(provider: txKeyProvider)) ?? nil) ?? ""
    }
    private func saveSum() {
        let p = sumKeyProvider, k = sumKey, ep = sumEndpoint
        Task {
            let repo = SettingsRepository(dbPool: model.dbPool)
            if p == "custom-openai" {
                let existing = try? await repo.getCustomOpenAIConfig()   // 保留已设的 model 等
                try? await repo.saveCustomOpenAIConfig(CustomOpenAIConfig(endpoint: ep, apiKey: k, model: existing?.model ?? "",
                                                                         maxTokens: existing?.maxTokens, temperature: existing?.temperature, topP: existing?.topP))
            } else if !k.isEmpty {
                try? await repo.saveApiKey(provider: p, apiKey: k)
            }
            sumSaved = true
        }
    }
    private func saveTx() {
        let p = txKeyProvider, k = txKey
        Task { try? await SettingsRepository(dbPool: model.dbPool).saveTranscriptApiKey(provider: p, apiKey: k); txSaved = true }
    }
    private func saveOllama() {
        let e = ollamaEndpoint.trimmingCharacters(in: .whitespaces)
        ConfigStore.shared.update { $0.summary.ollamaEndpoint = e.isEmpty ? nil : e }
        ollamaSaved = true
    }
}
