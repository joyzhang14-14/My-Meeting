import SwiftUI

/// 下载进度共享（@MainActor @Observable，供 @Sendable 回调安全更新）。
@MainActor @Observable
final class ModelDownloadState {
    var progress: [String: Double] = [:]
}

/// 设置（标签页式）。功能版：转写 provider + 模型管理（完整设置面板见 §19）。
struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Summary", systemImage: "sparkles") {
                SummarySettingsTab()
            }
            Tab("Transcription", systemImage: "waveform") {
                TranscriptionSettingsTab()
            }
            Tab("Models", systemImage: "shippingbox") {
                ModelsSettingsTab()
            }
        }
        .frame(width: 640, height: 480)
    }
}

struct SummarySettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var provider = "claude"
    @State private var modelName = "claude-sonnet-4-6"
    @State private var apiKey = ""
    @State private var saved = false

    private let providers = ["claude", "openai", "groq", "openrouter", "ollama", "gemini"]

    var body: some View {
        Form {
            Section("AI Summary Engine") {
                Picker("Provider", selection: $provider) {
                    ForEach(providers, id: \.self) { Text($0).tag($0) }
                }
                TextField("Model", text: $modelName)
                if provider != "ollama" {
                    SecureField("API Key", text: $apiKey)
                }
            }
            Section {
                Button("Save") { save() }
                if saved { Text("Saved ✓").foregroundStyle(.green).font(.caption) }
            }
        }
        .formStyle(.grouped)
        .task { await load() }
        .onChange(of: provider) { _, _ in saved = false }
    }

    private func load() async {
        if let cfg = try? await SettingsRepository(dbPool: model.dbPool).getModelConfig() {
            provider = cfg.provider
            modelName = cfg.model
        }
        let k = try? await SettingsRepository(dbPool: model.dbPool).getApiKey(provider: provider)
        apiKey = (k ?? nil) ?? ""
    }

    private func save() {
        let p = provider, m = modelName, k = apiKey
        Task {
            let repo = SettingsRepository(dbPool: model.dbPool)
            try? await repo.saveModelConfig(provider: p, model: m, whisperModel: "large-v3", ollamaEndpoint: nil)
            if p != "ollama", !k.isEmpty { try? await repo.saveApiKey(provider: p, apiKey: k) }
            saved = true
        }
    }
}

struct TranscriptionSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var provider = "parakeet"
    @State private var language = "auto-translate"

    var body: some View {
        Form {
            Section("Engine") {
                Picker("Provider", selection: $provider) {
                    Text("Parakeet (FluidAudio)").tag("parakeet")
                    Text("Whisper (WhisperKit)").tag("localWhisper")
                }
                Picker("Language", selection: $language) {
                    Text("Auto-detect + translate").tag("auto-translate")
                    Text("Auto-detect").tag("auto")
                    Text("中文").tag("zh")
                    Text("English").tag("en")
                }
            }
        }
        .formStyle(.grouped)
        .task { await load() }
        .onChange(of: provider) { _, new in save(provider: new) }
    }

    private func load() async {
        if let cfg = try? await SettingsRepository(dbPool: model.dbPool).getTranscriptConfig() {
            provider = cfg.provider
        }
    }

    private func save(provider: String) {
        let m = provider == "parakeet" ? AppConstants.defaultParakeetModel : AppConstants.defaultWhisperModel
        Task { try? await SettingsRepository(dbPool: model.dbPool).saveTranscriptConfig(provider: provider, model: m) }
    }
}

struct ModelsSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var whisperModels: [ModelInfo] = []
    @State private var parakeetModels: [ParakeetModelInfo] = []
    @State private var dl = ModelDownloadState()

    var body: some View {
        Form {
            Section("Parakeet Models") {
                ForEach(parakeetModels) { m in
                    row(name: m.name, desc: m.description, sizeMB: m.sizeMB,
                        available: m.status == .available, isWhisper: false)
                }
            }
            Section("Whisper Models") {
                ForEach(whisperModels) { m in
                    row(name: m.name, desc: m.description, sizeMB: m.sizeMB,
                        available: m.status == .available, isWhisper: true)
                }
            }
        }
        .formStyle(.grouped)
        .task { await refresh() }
    }

    @ViewBuilder
    private func row(name: String, desc: String, sizeMB: UInt32, available: Bool, isWhisper: Bool) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(name)
                Text("\(desc) · \(sizeMB) MB").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let p = dl.progress[name] {
                ProgressView(value: p).frame(width: 90)
            } else if available {
                Button("Delete", role: .destructive) { delete(name, isWhisper: isWhisper) }
            } else {
                Button("Download") { download(name, isWhisper: isWhisper) }
            }
        }
    }

    private func refresh() async {
        whisperModels = (try? await model.transcription.whisper.discoverModels()) ?? []
        parakeetModels = await model.transcription.parakeet.discoverModels()
    }

    private func download(_ name: String, isWhisper: Bool) {
        dl.progress[name] = 0
        let state = dl
        let cb: @Sendable (Double) -> Void = { p in
            Task { @MainActor in state.progress[name] = p }
        }
        Task {
            if isWhisper {
                try? await model.transcription.whisper.downloadModel(name, progress: cb)
            } else {
                try? await model.transcription.parakeet.downloadModel(name, progress: cb)
            }
            dl.progress[name] = nil
            await refresh()
        }
    }

    private func delete(_ name: String, isWhisper: Bool) {
        Task {
            if isWhisper { _ = try? await model.transcription.whisper.deleteModel(name) }
            else { _ = try? await model.transcription.parakeet.deleteModel(name) }
            await refresh()
        }
    }
}
