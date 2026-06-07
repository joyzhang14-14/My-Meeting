import SwiftUI

/// 模板编辑器（弹出 sheet）：复用录音配置组件，操作全局态作为草稿，Save 时快照成模板。
/// editing=nil → 新建（以当前配置为起点）；否则编辑该模板（先 applyTemplate 载入）。
struct TemplateEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let editing: RecordingTemplate?
    var onSaved: () async -> Void

    @State private var name = ""
    @State private var enrolled: [SpeakerProfile] = []
    @State private var loaded = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(editing == nil ? "New Template" : "Edit Template").font(.title2.bold())
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    let nm = name
                    Task { _ = await model.saveTemplate(id: editing?.id, name: nm, createdAt: editing?.createdAt); await onSaved(); dismiss() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }.padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    field("Template name") {
                        TextField("e.g. Standup with A & B", text: $name).textFieldStyle(.roundedBorder)
                    }
                    field("Audio sources") { DeviceSelectionView() }
                    field("Transcription") { TranscriptEngineSection() }
                    field("Languages") { LanguageMultiSelect() }
                    if !enrolled.isEmpty {
                        field("Expected attendees (trained voices)") { attendees }
                    }
                }
                .padding(20).frame(maxWidth: 540, alignment: .leading)
            }
        }
        .frame(minWidth: 580, minHeight: 540)
        .task {
            if !loaded {
                loaded = true
                if let t = editing { await model.applyTemplate(t); name = t.name }   // 载入到全局草稿
            }
            enrolled = await model.enrolledSpeakers()
        }
    }

    private var attendees: some View {
        FlowLayout(spacing: 6) {
            ForEach(enrolled) { s in
                let on = model.expectedSpeakerIDs.contains(s.id)
                Button {
                    if on { model.expectedSpeakerIDs.remove(s.id) } else { model.expectedSpeakerIDs.insert(s.id) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: on ? "checkmark.circle.fill" : "person.crop.circle")
                        Text(s.name)
                    }
                    .font(.caption).padding(.horizontal, 8).padding(.vertical, 3)
                    .background((on ? Color.accentColor : Color.secondary).opacity(0.15), in: Capsule())
                    .foregroundStyle(on ? Color.accentColor : .secondary).contentShape(Capsule())
                }.buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func field<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }
}
