import SwiftUI

/// 下载进度共享（@MainActor @Observable，供 @Sendable 回调安全更新）。
@MainActor @Observable
final class ModelDownloadState {
    var progress: [String: Double] = [:]
}

/// 设置页（主窗口内，分段切换）。替代独立 Settings Scene。
struct SettingsPage: View {
    enum Section: String, CaseIterable, Identifiable { case summary = "Summary", transcription = "Transcription", models = "Models"; var id: String { rawValue } }
    @State private var section: Section = .summary

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $section) {
                ForEach(Section.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 420)
            .padding(16)
            Divider()
            ScrollView {
                Group {
                    switch section {
                    case .summary: SummarySettingsTab()
                    case .transcription: TranscriptionSettingsTab()
                    case .models: ModelsSettingsTab()
                    }
                }
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
        }
        .navigationTitle("Settings")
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
            SwiftUI.Section("AI Summary Engine") {
                Picker("Provider", selection: $provider) {
                    ForEach(providers, id: \.self) { Text($0).tag($0) }
                }
                TextField("Model", text: $modelName)
                if provider != "ollama" {
                    SecureField("API Key", text: $apiKey)
                }
            }
            SwiftUI.Section {
                Button("Save") { save() }.buttonStyle(.borderedProminent)
                if saved { Label("Saved", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption) }
            }
        }
        .formStyle(.grouped)
        .task { await load() }
        .onChange(of: provider) { _, _ in saved = false }
    }

    private func load() async {
        if let cfg = try? await SettingsRepository(dbPool: model.dbPool).getModelConfig() {
            provider = cfg.provider; modelName = cfg.model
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

    var body: some View {
        Form {
            SwiftUI.Section("Transcription Engine") {
                Picker("Provider", selection: $provider) {
                    Text("Parakeet (FluidAudio, fast)").tag("parakeet")
                    Text("Whisper (WhisperKit)").tag("localWhisper")
                }
                Text(provider == "parakeet"
                     ? "Local CoreML/ANE, 120-190× realtime, multilingual."
                     : "Local CoreML/ANE, high accuracy, supports translation.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { await load() }
        .onChange(of: provider) { _, new in save(provider: new) }
    }

    private func load() async {
        if let cfg = try? await SettingsRepository(dbPool: model.dbPool).getTranscriptConfig() { provider = cfg.provider }
    }

    private func save(provider: String) {
        let m = provider == "parakeet" ? AppConstants.defaultParakeetModel : AppConstants.defaultWhisperModel
        Task {
            try? await SettingsRepository(dbPool: model.dbPool).saveTranscriptConfig(provider: provider, model: m)
            await model.refreshModelReady()
        }
    }
}

struct ModelsSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var whisperModels: [ModelInfo] = []
    @State private var parakeetModels: [ParakeetModelInfo] = []
    @State private var dl = ModelDownloadState()

    var body: some View {
        Form {
            SwiftUI.Section("Parakeet Models (recommended)") {
                ForEach(parakeetModels) { m in
                    row(name: m.name, desc: m.description, sizeMB: m.sizeMB, available: m.status == .available, isWhisper: false)
                }
            }
            SwiftUI.Section("Whisper Models") {
                ForEach(whisperModels) { m in
                    row(name: m.name, desc: m.description, sizeMB: m.sizeMB, available: m.status == .available, isWhisper: true)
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
                Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                Button("Delete", role: .destructive) { delete(name, isWhisper: isWhisper) }
            } else {
                Button("Download") { download(name, isWhisper: isWhisper) }.buttonStyle(.borderedProminent).controlSize(.small)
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
        let cb: @Sendable (Double) -> Void = { p in Task { @MainActor in state.progress[name] = p } }
        Task {
            if isWhisper { try? await model.transcription.whisper.downloadModel(name, progress: cb) }
            else { try? await model.transcription.parakeet.downloadModel(name, progress: cb) }
            dl.progress[name] = nil
            await refresh()
            await model.refreshModelReady()
        }
    }

    private func delete(_ name: String, isWhisper: Bool) {
        Task {
            if isWhisper { _ = try? await model.transcription.whisper.deleteModel(name) }
            else { _ = try? await model.transcription.parakeet.deleteModel(name) }
            await refresh()
            await model.refreshModelReady()
        }
    }
}
