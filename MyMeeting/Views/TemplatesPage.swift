import SwiftUI
import GRDB
import UniformTypeIdentifiers

/// Templates 主页（录音从模板开始）：卡片网格（仿 My-Portrait Connections）。
/// 每个模板一张卡（Start recording / 编辑 / 删除）+ 「New template」卡 + 「Import audio」卡。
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
    private let columns = [GridItem(.adaptive(minimum: 260), spacing: 16)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Templates").font(.largeTitle.bold())
                    Text("Pick a template to start recording, or create one.").font(.callout).foregroundStyle(.secondary)
                }
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(templates) { t in templateCard(t) }
                    createCard
                    if BetaFeatures.importAndRetranscribe { importCard }
                }
            }
            .padding(24)
        }
        .navigationTitle("Templates")
        .task { await reload(); startObserving() }
        .onDisappear { observation?.cancel(); observation = nil }
        .sheet(isPresented: $showEditor) { TemplateEditorView(editing: editTarget) { await reload() }.environment(model) }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: audioTypes) { result in
            if case .success(let url) = result { pendingImport = PendingImport(url: url) }
        }
        .sheet(item: $pendingImport) { p in ImportAudioDialog(pending: p).environment(model) }
    }

    // MARK: - 卡片

    private func templateCard(_ t: RecordingTemplate) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.stack.fill").foregroundStyle(.tint)
                Text(t.name).font(.headline).lineLimit(1)
                Spacer()
                Menu {
                    Button { editTarget = t; showEditor = true } label: { Label("Edit", systemImage: "pencil") }
                    Button(role: .destructive) { Task { await model.deleteTemplate(id: t.id) } } label: { Label("Delete", systemImage: "trash") }
                } label: { Image(systemName: "ellipsis").foregroundStyle(.secondary) }
                    .menuStyle(.borderlessButton).fixedSize()
            }
            Text(summary(t)).font(.caption).foregroundStyle(.secondary)
                .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
            Button { Task { await model.startRecordingFromTemplate(t) } } label: {
                Label("Start recording", systemImage: "record.circle.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).tint(.red).controlSize(.small)
            .disabled(model.startingRecording)
        }
        .padding(14)
        .frame(height: 160, alignment: .top)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.separator.opacity(0.5)))
    }

    private var createCard: some View {
        Button { editTarget = nil; showEditor = true } label: {
            VStack(spacing: 8) {
                Image(systemName: "plus.circle.fill").font(.largeTitle).foregroundStyle(.tint)
                Text("New template").font(.headline)
            }
            .frame(maxWidth: .infinity).frame(height: 160)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6])).foregroundStyle(.separator))
        }
        .buttonStyle(.plain)
    }

    private var importCard: some View {
        Button { showImporter = true } label: {
            VStack(spacing: 8) {
                Image(systemName: "square.and.arrow.down").font(.largeTitle).foregroundStyle(.secondary)
                Text("Import audio").font(.headline)
                Text("Transcribe an existing file").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity).frame(height: 160)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6])).foregroundStyle(.separator))
        }
        .buttonStyle(.plain).disabled(model.importing)
    }

    // MARK: - 数据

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
