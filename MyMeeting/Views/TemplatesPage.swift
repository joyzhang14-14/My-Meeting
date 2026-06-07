import SwiftUI
import GRDB
import UniformTypeIdentifiers

/// Templates 主页（录音从模板开始）：列出模板，每个可 Start / Edit / Delete；右上 Create 弹出编辑器。
struct TemplatesPage: View {
    @Environment(AppModel.self) private var model
    @State private var templates: [RecordingTemplate] = []
    @State private var speakerNames: [String: String] = [:]
    @State private var observation: AnyDatabaseCancellable?
    @State private var showEditor = false
    @State private var editTarget: RecordingTemplate?   // nil + showEditor → 新建
    @State private var showImporter = false
    @State private var pendingImport: PendingImport?

    private var audioTypes: [UTType] {
        BatchTranscriptionConstants.audioExtensions.compactMap { UTType(filenameExtension: $0) } + [.audio]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Templates").font(.largeTitle.bold())
                    Text("Pick a template to start recording, or create one.").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if BetaFeatures.importAndRetranscribe {
                    Button { showImporter = true } label: { Label("Import audio", systemImage: "square.and.arrow.down") }
                        .buttonStyle(.bordered).disabled(model.importing)
                }
                Button { editTarget = nil; showEditor = true } label: { Label("Create template", systemImage: "plus") }
                    .buttonStyle(.borderedProminent)
            }.padding(20)
            Divider()
            if templates.isEmpty {
                ContentUnavailableView {
                    Label("No templates yet", systemImage: "rectangle.stack")
                } description: {
                    Text("Create a template (engine, audio sources, languages, attendees) — then start meetings from it in one click.")
                } actions: {
                    Button("Create template") { editTarget = nil; showEditor = true }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(templates) { t in row(t).listRowSeparator(.hidden) }
                }.listStyle(.plain)
            }
        }
        .navigationTitle("Templates")
        .task { await reload(); startObserving() }
        .onDisappear { observation?.cancel(); observation = nil }
        .sheet(isPresented: $showEditor) {
            TemplateEditorView(editing: editTarget) { await reload() }.environment(model)
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: audioTypes) { result in
            if case .success(let url) = result { pendingImport = PendingImport(url: url) }
        }
        .sheet(item: $pendingImport) { p in ImportAudioDialog(pending: p).environment(model) }
    }

    private func row(_ t: RecordingTemplate) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "rectangle.stack.fill").font(.title2).foregroundStyle(.tint).frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(t.name).font(.headline)
                Text(summary(t)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { Task { await model.startRecordingFromTemplate(t) } } label: {
                Label("Start", systemImage: "record.circle.fill")
            }
            .buttonStyle(.borderedProminent).tint(.red).controlSize(.small)
            .disabled(model.startingRecording)
            Button { editTarget = t; showEditor = true } label: { Image(systemName: "pencil") }
                .buttonStyle(.borderless).help("Edit")
            Button(role: .destructive) { Task { await model.deleteTemplate(id: t.id) } }
                label: { Image(systemName: "trash") }.buttonStyle(.borderless)
        }
        .padding(.vertical, 8).padding(.horizontal, 12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .padding(.vertical, 2)
    }

    private func reload() async {
        templates = await model.recordingTemplates()
        let sp = await model.enrolledSpeakers()
        speakerNames = Dictionary(sp.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    }

    private func summary(_ t: RecordingTemplate) -> String {
        var parts: [String] = [t.transcriptProvider, "VAD \(t.vadMode)"]
        parts.append(t.languages.isEmpty ? "Auto language" : t.languages.map { Languages.name(for: $0) }.joined(separator: "/"))
        parts.append("mic \(t.micEnabled ? "on" : "off")")
        parts.append("system \(t.systemEnabled ? "on" : "off")")
        if !t.attendeeIds.isEmpty {
            let names = t.attendeeIds.compactMap { speakerNames[$0] }
            parts.append("attendees: " + (names.isEmpty ? "\(t.attendeeIds.count)" : names.joined(separator: ", ")))
        }
        return parts.joined(separator: " · ")
    }

    private func startObserving() {
        observation?.cancel()
        let obs = ValueObservation.tracking { db -> Int in try RecordingTemplate.fetchAll(db).count }
        observation = obs.start(in: model.dbPool, scheduling: .async(onQueue: .main),
            onError: { _ in }, onChange: { _ in Task { @MainActor in await reload() } })
    }
}
