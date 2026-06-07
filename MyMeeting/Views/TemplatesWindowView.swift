import SwiftUI
import GRDB

/// 独立窗口：录音模板管理（改名 / 删除）。模板从 New Recording 卡片「存为模板」创建。
struct TemplatesWindowView: View {
    @Environment(AppModel.self) private var model
    @State private var templates: [RecordingTemplate] = []
    @State private var speakerNames: [String: String] = [:]   // 声纹 id → 名字
    @State private var observation: AnyDatabaseCancellable?
    @State private var renameTarget: RecordingTemplate?
    @State private var renameDraft = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "rectangle.stack").foregroundStyle(.tint)
                Text("Recording Templates").font(.title2.bold())
                Spacer()
            }.padding()
            Divider()
            if templates.isEmpty {
                ContentUnavailableView("No templates yet", systemImage: "rectangle.stack",
                    description: Text("Create one from New Recording → Save as template."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(templates) { t in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(t.name).font(.headline)
                                Spacer()
                                Button { renameTarget = t; renameDraft = t.name } label: { Image(systemName: "pencil") }
                                    .buttonStyle(.borderless).help("Rename")
                                Button(role: .destructive) { Task { await model.deleteTemplate(id: t.id) } }
                                    label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                            }
                            Text(summary(t)).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2).listRowSeparator(.hidden)
                    }
                }.listStyle(.plain)
            }
        }
        .frame(minWidth: 560, minHeight: 380)
        .task { await reload(); startObserving() }
        .onDisappear { observation?.cancel(); observation = nil }
        .alert("Rename template", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("Name", text: $renameDraft)
            Button("Save") {
                if let t = renameTarget, !renameDraft.trimmingCharacters(in: .whitespaces).isEmpty {
                    let id = t.id, n = renameDraft
                    Task { await model.renameTemplate(id: id, name: n) }
                }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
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
        let obs = ValueObservation.tracking { db -> Int in
            try RecordingTemplate.fetchAll(db).count   // 读全行（含 name）→ rename(UPDATE) 也触发，不只增删
        }
        observation = obs.start(in: model.dbPool, scheduling: .async(onQueue: .main),
            onError: { _ in }, onChange: { _ in Task { @MainActor in await reload() } })
    }
}
