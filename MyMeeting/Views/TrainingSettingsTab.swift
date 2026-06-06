import SwiftUI
import UniformTypeIdentifiers

/// Training：声纹库管理（主动录 30s / 导入文件 / 改名 / 删除）。
struct TrainingSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var speakers: [SpeakerProfile] = []
    @State private var showAdd = false
    @State private var renameTarget: SpeakerProfile?
    @State private var renameDraft = ""

    var body: some View {
        Form {
            SwiftUI.Section {
                if speakers.isEmpty {
                    Text("No trained voices yet. Add a voice so meetings show real names instead of “Speaker 1 / 2”.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(speakers) { s in
                        HStack {
                            Image(systemName: "person.crop.circle.fill").foregroundStyle(.tint)
                            Text(s.name)
                            Spacer()
                            Button { renameTarget = s; renameDraft = s.name } label: { Image(systemName: "pencil") }
                                .buttonStyle(.borderless).help("Rename")
                            Button(role: .destructive) {
                                Task { await model.deleteSpeakerProfile(id: s.id); await reload() }
                            } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                        }
                    }
                }
            } header: { Text("Trained Voices") }
              footer: { Text("Before a meeting, pick who's expected on the recording card; after it ends, speakers are matched to these voices automatically — so you see real names, not “Speaker 1 / 2”.") }

            SwiftUI.Section {
                Button { showAdd = true } label: { Label("Add a voice", systemImage: "plus.circle.fill") }
            }
        }
        .formStyle(.grouped)
        .task { await reload() }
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
}

/// 添加声纹：录 30s 或导入文件。
struct AddSpeakerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var onDone: () async -> Void
    @State private var name = ""
    @State private var importing = false
    @State private var error: String?

    private let passage = """
    请用平常说话的语气，朗读下面这段话大约 30 秒：

    今天的会议主要讨论项目的进度安排和下一步计划。我们需要确认每个人负责的部分，并在本周内完成各自的任务。如果遇到问题，请及时同步，方便大家一起解决。谢谢大家的配合，希望这次合作顺利完成。
    """

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add a voice").font(.title2.bold())
            TextField("Name (e.g. 小王 / Boss)", text: $name).textFieldStyle(.roundedBorder)

            Text("Read this aloud for ~30 seconds:").font(.subheadline.weight(.semibold))
            ScrollView { Text(passage).font(.callout).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(height: 130).padding(10)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))

            if let p = model.trainingProgress {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Recording… keep reading").font(.caption).foregroundStyle(.secondary)
                    ProgressView(value: p)
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }

            HStack {
                Button { record() } label: { Label("Record 30s", systemImage: "record.circle") }
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || model.trainingProgress != nil)
                Button { importing = true } label: { Label("Import file", systemImage: "square.and.arrow.down") }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || model.trainingProgress != nil)
                Spacer()
                Button("Cancel") { dismiss() }
            }
        }
        .padding(20).frame(width: 470)
        .fileImporter(isPresented: $importing, allowedContentTypes: audioTypes) { result in
            if case .success(let url) = result { importFile(url) }
        }
    }

    private var audioTypes: [UTType] {
        BatchTranscriptionConstants.audioExtensions.compactMap { UTType(filenameExtension: $0) } + [.audio]
    }
    private func record() {
        error = nil
        let n = name
        Task {
            do { try await model.enrollByRecording(name: n); await onDone(); dismiss() }
            catch { self.error = "Recording failed: \(error.localizedDescription) — check microphone permission." }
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
