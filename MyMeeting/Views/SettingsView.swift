import SwiftUI

/// 下载进度共享（@MainActor @Observable，供 @Sendable 回调安全更新）。
@MainActor @Observable
final class ModelDownloadState {
    var progress: [String: Double] = [:]
}

/// 设置页：5 个分段 —— Connections（keys+后端）/ Models / Training / Storage / General。转写引擎在录音卡片、摘要 provider/model 在 Summary 页。
struct SettingsPage: View {
    enum Section: String, CaseIterable, Identifiable {
        case connections = "Connections", models = "Models", training = "Training", storage = "Storage", general = "General"
        var id: String { rawValue }
    }
    @State private var section: Section = .connections

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $section) {
                ForEach(Section.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 460)
            .padding(16)
            Divider()
            switch section {
            case .connections: ConnectionsSettingsTab()
            case .models: ModelsSettingsTab()
            case .training: TrainingSettingsTab()
            case .storage: StorageSettingsTab()
            case .general: GeneralSettingsTab()
            }
        }
        .navigationTitle("Settings")
    }
}

/// 转写模型下拉项（id=模型标识，label=展示名）。录音卡片 TranscriptEngineSection 用。
struct TxModelOption: Identifiable, Hashable { let id: String; let label: String }

/// 简单换行布局（chip 平铺自动换行）。
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > maxW, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
        return CGSize(width: maxW == .infinity ? x : maxW, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxW = bounds.width
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > maxW, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
    }
}

struct ModelsSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var whisperModels: [ModelInfo] = []
    @State private var parakeetModels: [ParakeetModelInfo] = []
    @State private var dl = ModelDownloadState()

    enum Kind { case whisper, parakeet, qwen }
    @State private var qwenReady: [String: Bool] = [:]
    @State private var diarizationReady = false
    @State private var onnxReady: [String: Bool] = [:]   // ONNX 说话人模型 per-choice 就绪
    @State private var disabledProviders: Set<String> = []   // 禁用的 AI provider（从 Summary picker 隐藏）

    var body: some View {
        Form {
            SwiftUI.Section {
                ForEach(ConnectionsSettingsTab.summary) { c in
                    HStack(spacing: 10) {
                        ConnectionIcon(conn: c, size: 24)
                        Text(c.name)
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { !disabledProviders.contains(c.id) },
                            set: { on in
                                if on { disabledProviders.remove(c.id) } else { disabledProviders.insert(c.id) }
                                let d = Array(disabledProviders)
                                ConfigStore.shared.update { $0.summary.disabledProviders = d }
                            })).labelsHidden()
                    }
                }
            } header: { Text("AI Providers") }
              footer: { Text("Turn a provider off to hide it from the per-meeting Summary picker (it stays connected). Connect providers in Settings → Connections.") }

            SwiftUI.Section("Qwen3-ASR Models (best for Chinese)") {
                ForEach(Array(QwenEngine.catalog.enumerated()), id: \.offset) { _, m in
                    row(name: m.id, label: m.label, desc: "MLX · Chinese / mixed Chinese-English", sizeMB: m.sizeMB,
                        available: qwenReady[m.id] ?? false, kind: .qwen)
                }
            }
            SwiftUI.Section("Parakeet Models") {
                ForEach(parakeetModels) { m in
                    row(name: m.name, label: m.name, desc: m.description, sizeMB: m.sizeMB,
                        available: m.status == .available, corrupted: isCorrupted(m.status), kind: .parakeet)
                }
            }
            SwiftUI.Section("Whisper Models") {
                ForEach(whisperModels) { m in
                    row(name: m.name, label: m.name, desc: m.description, sizeMB: m.sizeMB,
                        available: m.status == .available, corrupted: isCorrupted(m.status), kind: .whisper)
                }
            }
            SwiftUI.Section("Speaker Diarization") {
                HStack {
                    VStack(alignment: .leading) {
                        Text("Speaker separation model")
                        Text("FluidAudio · identifies who spoke in a meeting · used by Identify Speakers")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let p = dl.progress["diarization"] {
                        HStack(spacing: 6) { ProgressView(value: p).frame(width: 90); Text("\(Int(p*100))%").font(.caption).foregroundStyle(.secondary) }
                    } else if diarizationReady {
                        Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                        Button("Delete", role: .destructive) { deleteDiarization() }
                    } else {
                        Button("Download") { downloadDiarization() }.buttonStyle(.borderedProminent).controlSize(.small)
                    }
                }
            }
            SwiftUI.Section {
                ForEach(SpeakerOnnxModel.embeddingOptions) { opt in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(opt.label)
                            Text(opt.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        let key = "onnx-\(opt.id)"
                        if let p = dl.progress[key] {
                            HStack(spacing: 6) { ProgressView(value: p).frame(width: 90); Text("\(Int(p*100))%").font(.caption).foregroundStyle(.secondary) }
                        } else if onnxReady[opt.id] == true {
                            Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                            Button("Delete", role: .destructive) {
                                Task { await OnnxDiarizationService.deleteModels(choice: opt.id); onnxReady[opt.id] = OnnxDiarizationService.isDownloaded(choice: opt.id) }
                            }
                        } else {
                            Button("Download") { downloadOnnx(opt.id) }.buttonStyle(.borderedProminent).controlSize(.small)
                        }
                    }
                }
            } header: { Text("Speaker Model (ONNX)") }
              footer: { Text("Pick which one to use in Settings → Training → Speaker model. Chinese models are far more accurate for Chinese speakers.") }
        }
        .formStyle(.grouped)
        .task { await refresh() }
    }

    private func downloadOnnx(_ choice: String) {
        let key = "onnx-\(choice)"; dl.progress[key] = 0
        let state = dl
        Task {
            try? await OnnxDiarizationService.downloadModels(choice: choice, progress: { p in Task { @MainActor in state.progress[key] = p } })
            dl.progress[key] = nil
            onnxReady[choice] = OnnxDiarizationService.isDownloaded(choice: choice)
        }
    }

    private func downloadDiarization() {
        dl.progress["diarization"] = 0
        let state = dl
        Task {
            try? await DiarizationService.downloadModels(progress: { p in Task { @MainActor in state.progress["diarization"] = p } })
            dl.progress["diarization"] = nil
            diarizationReady = DiarizationService.isDownloaded
        }
    }
    private func deleteDiarization() {
        DiarizationService.deleteModels()
        diarizationReady = false
    }

    private func isCorrupted(_ s: ParakeetModelStatus) -> Bool { if case .corrupted = s { return true }; return false }
    private func isCorrupted(_ s: WhisperModelStatus) -> Bool { if case .corrupted = s { return true }; return false }

    @ViewBuilder
    private func row(name: String, label: String, desc: String, sizeMB: UInt32, available: Bool, corrupted: Bool = false, kind: Kind) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(label)
                Text("\(desc) · \(sizeMB) MB").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let p = dl.progress[name] {
                HStack(spacing: 6) { ProgressView(value: p).frame(width: 90); Text("\(Int(p*100))%").font(.caption).foregroundStyle(.secondary) }
            } else if available {
                Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                Button("Delete", role: .destructive) { delete(name, kind: kind) }
            } else if corrupted {
                Label("Corrupted", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption)
                Button("Repair") { delete(name, kind: kind); download(name, kind: kind) }.buttonStyle(.borderedProminent).controlSize(.small)
            } else {
                Button("Download") { download(name, kind: kind) }.buttonStyle(.borderedProminent).controlSize(.small)
            }
        }
    }

    private func refresh() async {
        whisperModels = (try? await model.transcription.whisper.discoverModels()) ?? []
        parakeetModels = await model.transcription.parakeet.discoverModels()
        var q: [String: Bool] = [:]
        for m in QwenEngine.catalog { q[m.id] = QwenEngine.isOnDisk(modelId: m.id) }
        qwenReady = q
        diarizationReady = DiarizationService.isDownloaded
        var o: [String: Bool] = [:]
        for opt in SpeakerOnnxModel.embeddingOptions { o[opt.id] = OnnxDiarizationService.isDownloaded(choice: opt.id) }
        onnxReady = o
        disabledProviders = Set(ConfigStore.snapshot.summary.disabledProviders)
    }

    private func download(_ name: String, kind: Kind) {
        dl.progress[name] = 0
        let state = dl
        let cb: @Sendable (Double) -> Void = { p in Task { @MainActor in state.progress[name] = p } }
        Task {
            switch kind {
            case .whisper: try? await model.transcription.whisper.downloadModel(name, progress: cb)
            case .parakeet: try? await model.transcription.parakeet.downloadModel(name, progress: cb)
            case .qwen: try? await model.transcription.qwen.downloadModel(name, progress: cb)
            }
            dl.progress[name] = nil
            await refresh()
            await model.refreshModelReady()
        }
    }

    private func delete(_ name: String, kind: Kind) {
        Task {
            switch kind {
            case .whisper: _ = try? await model.transcription.whisper.deleteModel(name)
            case .parakeet: _ = try? await model.transcription.parakeet.deleteModel(name)
            case .qwen: try? await model.transcription.qwen.deleteModel(name)
            }
            await refresh()
            await model.refreshModelReady()
        }
    }
}
