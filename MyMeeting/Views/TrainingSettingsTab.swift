import SwiftUI
import UniformTypeIdentifiers
import GRDB

/// Training：声纹库管理（主动录 30s / 导入文件 / 改名 / 删除）。
struct TrainingSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var speakers: [SpeakerProfile] = []
    @State private var showAdd = false
    @State private var renameTarget: SpeakerProfile?
    @State private var renameDraft = ""
    @State private var speakerModel = ConfigStore.snapshot.general.speakerModel
    @State private var observation: AnyDatabaseCancellable?   // 实时刷新：观察 speakers 表写入
    @State private var retraining: Set<String> = []          // 正在重训的声纹 id

    var body: some View {
        Form {
            SwiftUI.Section {
                Picker("Speaker model", selection: $speakerModel) {
                    Text("Multilingual (FluidAudio · built-in)").tag("fluidaudio")
                    ForEach(SpeakerOnnxModel.embeddingOptions) { opt in
                        Text(opt.label).tag(opt.id)
                    }
                }
                .onChange(of: speakerModel) { _, new in
                    ConfigStore.shared.update { $0.general.speakerModel = new }
                }
                if speakerModel != "fluidaudio" {
                    Text("ONNX model — download it in Settings → Models before use. Chinese models are far more accurate for Chinese speakers.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: { Text("Speaker model") }
              footer: { Text("Switching the model invalidates existing voice profiles (different fingerprint) — retrain your speakers after changing.") }

            SwiftUI.Section {
                if speakers.isEmpty {
                    Text("No trained voices yet. Add a voice so meetings show real names instead of “Speaker 1 / 2”.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(speakers) { s in
                        let stale = s.model != speakerModel   // 为别的模型训练的 → 维度不符，需重训
                        HStack {
                            Image(systemName: "person.crop.circle.fill").foregroundStyle(stale ? Color.secondary : Color.accentColor)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(s.name)
                                if stale {
                                    Text("Trained for \(modelLabel(s.model)) — retrain for the current model")
                                        .font(.caption2).foregroundStyle(.orange)
                                }
                            }
                            Spacer()
                            if stale {
                                if retraining.contains(s.id) {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Button("Retrain") {
                                        let id = s.id, nm = s.name
                                        Task { retraining.insert(id); _ = await model.retrainSpeaker(name: nm); retraining.remove(id) }
                                    }
                                    .buttonStyle(.bordered).controlSize(.small)
                                    .help("Re-extract this voice with the current model from saved audio / past meetings")
                                }
                            }
                            Button { renameTarget = s; renameDraft = s.name } label: { Image(systemName: "pencil") }
                                .buttonStyle(.borderless).help("Rename")
                            Button(role: .destructive) {
                                Task { await model.deleteSpeakerProfile(id: s.id); await reload() }
                            } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                        }
                    }
                }
            } header: {
                let ready = speakers.filter { $0.model == speakerModel }.count
                Text(speakers.isEmpty ? "Trained Voices"
                     : "Trained Voices — \(ready) of \(speakers.count) ready for \(modelLabel(speakerModel))")
            }
              footer: { Text("Before a meeting, pick who's expected on the recording card; after it ends, speakers are matched to these voices automatically — so you see real names, not “Speaker 1 / 2”.") }

            SwiftUI.Section {
                Button { showAdd = true } label: { Label("Add a voice", systemImage: "plus.circle.fill") }
            }
        }
        .formStyle(.grouped)
        .task { await reload(); startObserving() }
        .onDisappear { observation?.cancel(); observation = nil }
        .sheet(isPresented: $showAdd) { AddSpeakerSheet { await reload() } }
        .alert("Rename voice", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("Name", text: $renameDraft)
            Button("Save") {
                if let t = renameTarget, !renameDraft.trimmingCharacters(in: .whitespaces).isEmpty {
                    let id = t.id, name = renameDraft
                    Task { await model.renameSpeakerProfile(id: id, name: name); await reload() }
                }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
    }

    private func reload() async { speakers = await model.enrolledSpeakers() }

    /// 观察 speakers 表写入 → 自动重载（会议里改名触发的被动建档也即时出现，无需重开）。
    private func startObserving() {
        observation?.cancel()
        let obs = ValueObservation.tracking { db -> Int in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM speakers") ?? 0
        }
        observation = obs.start(in: model.dbPool, scheduling: .async(onQueue: .main),
            onError: { _ in },
            onChange: { _ in Task { @MainActor in await reload() } })
    }

    /// 模型 id → 友好名（列表里标注声纹是为哪个模型训练的）。
    private func modelLabel(_ id: String) -> String {
        if id == "fluidaudio" { return "Multilingual (FluidAudio)" }
        return SpeakerOnnxModel.embeddingOptions.first { $0.id == id }?.label ?? id
    }
}

/// Voice training (ported from My-Portrait): name → Start training → read the passage for ~30s → extract.
struct AddSpeakerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var onDone: () async -> Void
    @State private var name = ""
    @State private var importing = false
    @State private var error: String?

    // Reading passage — same as My-Portrait.
    private let passage = "The morning light moved slowly across the kitchen floor. I poured a cup of coffee and watched the rain trace thin lines down the window. Somewhere outside a dog barked twice, then the street was quiet again. Days like this feel unhurried, as if the clock had quietly agreed to wait for me."

    private var recording: Bool { model.trainingProgress != nil }
    private var processing: Bool { (model.trainingProgress ?? 0) >= 0.7 }
    private var secondsLeft: Int {
        let p = min(model.trainingProgress ?? 0, 0.7)
        return max(0, 30 - Int((p / 0.7) * 30))
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: "mic.badge.plus").foregroundStyle(.purple)
                Text("Voice Training").font(.title2.bold())
                Spacer()
            }
            if recording { recordingView } else { idleView }
            if let error { Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(24).frame(width: 460)
        .fileImporter(isPresented: $importing, allowedContentTypes: audioTypes) { result in
            if case .success(let url) = result { importFile(url) }
        }
    }

    // Idle: name + description + actions.
    private var idleView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Read a short passage aloud for ~30 seconds. My Meeting will briefly turn on your microphone for the training session and turn it back off when it's done.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text("Speaker name").foregroundStyle(.secondary)
                TextField("e.g. Louis", text: $name).textFieldStyle(.roundedBorder)
            }
            HStack {
                Button { start() } label: { Label("Start training", systemImage: "mic.fill") }
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                Button { importing = true } label: { Label("Import file", systemImage: "square.and.arrow.down") }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                Spacer()
                Button("Cancel") { dismiss() }
            }
        }
    }

    // Recording: read the passage + live countdown; or extracting.
    private var recordingView: some View {
        VStack(spacing: 16) {
            HStack(spacing: 6) {
                Circle().fill(.red).frame(width: 8, height: 8)
                Text(processing ? "processing" : "recording · \(30 - secondsLeft)s")
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if processing {
                ProgressView()
                Text("Extracting voice signature…").font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Read this aloud").font(.headline)
                Text(passage).font(.callout).multilineTextAlignment(.center)
                    .foregroundStyle(.primary.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
                Text("\(secondsLeft)")
                    .font(.system(size: 40, weight: .semibold, design: .rounded)).monospacedDigit()
                Button("Done") { Task { await model.stopTraining() } }.buttonStyle(.borderedProminent)
            }
        }.frame(maxWidth: .infinity)
    }

    private var audioTypes: [UTType] {
        BatchTranscriptionConstants.audioExtensions.compactMap { UTType(filenameExtension: $0) } + [.audio]
    }
    private func start() {
        error = nil
        let n = name
        Task {
            do { try await model.enrollByRecording(name: n); await onDone(); dismiss() }
            catch { self.error = "Training failed: \(error.localizedDescription) — check microphone permission." }
        }
    }
    private func importFile(_ url: URL) {
        error = nil
        let n = name
        Task {
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            do { try await model.enrollByFile(url: url, name: n); await onDone(); dismiss() }
            catch { self.error = "Import failed: \(error.localizedDescription)" }
        }
    }
}
