import SwiftUI
import UniformTypeIdentifiers

/// 侧边栏：导航（新建录音 / 设置 / 导入）+ 会议列表。
struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var showImporter = false
    @State private var pendingImport: PendingImport?
    @State private var deleteTarget: Meeting?
    @State private var renameTarget: Meeting?
    @State private var renameText = ""

    private var audioTypes: [UTType] {
        BatchTranscriptionConstants.audioExtensions.compactMap { UTType(filenameExtension: $0) } + [.audio]
    }

    var body: some View {
        List {
            Section {
                navRow(title: "New Recording", systemImage: "mic.circle.fill",
                       selected: !model.showSettings && model.selectedMeetingID == nil) {
                    model.openHome()
                }
                if BetaFeatures.importAndRetranscribe {
                    Button {
                        showImporter = true
                    } label: {
                        Label {
                            HStack {
                                Text("Import Audio")
                                if model.importing { Spacer(); ProgressView().controlSize(.small) }
                            }
                        } icon: { Image(systemName: "square.and.arrow.down") }
                    }
                    .buttonStyle(.plain)
                    .disabled(model.importing)
                }
                navRow(title: "Settings", systemImage: "gearshape.fill", selected: model.showSettings) {
                    model.openSettings()
                }
            }

            if !model.searchText.isEmpty {
                Section("Search Results") {
                    if model.searchResults.isEmpty {
                        Text("No matches").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(model.searchResults) { r in
                        Button { model.openMeeting(r.id) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.title).lineLimit(1).foregroundStyle(.primary)
                                Text(r.matchContext).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }.buttonStyle(.plain)
                    }
                }
            }

            Section("Meetings") {
                if model.meetings.isEmpty {
                    Text("No meetings yet").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(model.meetings) { m in meetingRow(m) }
            }
        }
        .navigationTitle("My Meeting")
        .searchable(text: Binding(get: { model.searchText }, set: { model.searchText = $0 }), prompt: "Search transcripts")
        .onChange(of: model.searchText) { _, q in Task { await model.search(q) } }
        .frame(minWidth: 230)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: audioTypes) { result in
            if case .success(let url) = result { pendingImport = PendingImport(url: url) }
        }
        .sheet(item: $pendingImport) { p in ImportAudioDialog(pending: p) }
        .sheet(item: $renameTarget) { m in
            VStack(alignment: .leading, spacing: 14) {
                Text("Rename Meeting").font(.headline)
                TextField("Title", text: $renameText).textFieldStyle(.roundedBorder).frame(width: 320)
                    .onSubmit { commitRename(m) }
                HStack {
                    Spacer()
                    Button("Cancel") { renameTarget = nil }
                    Button("Save") { commitRename(m) }.buttonStyle(.borderedProminent)
                        .disabled(renameText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }.padding(20)
        }
        .confirmationDialog("Delete meeting \"\(deleteTarget?.title ?? "")\"? This action cannot be undone.",
                            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let id = deleteTarget?.id { Task { await model.deleteMeeting(id) } }
                deleteTarget = nil
            }
            Button("Cancel", role: .cancel) { deleteTarget = nil }
        }
    }

    @ViewBuilder
    private func meetingRow(_ m: Meeting) -> some View {
        Button { model.openMeeting(m.id) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(m.title).lineLimit(1).foregroundStyle(.primary)
                Text(prettyDate(m.createdAt)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .listRowBackground(model.selectedMeetingID == m.id ? Color.accentColor.opacity(0.15) : Color.clear)
        .contextMenu {
            Button { renameTarget = m; renameText = m.title } label: { Label("Rename", systemImage: "pencil") }
            Button {
                if let p = m.folderPath { NSWorkspace.shared.open(URL(fileURLWithPath: p)) }
            } label: { Label("Open Folder", systemImage: "folder") }
            .disabled(m.folderPath == nil)
            Divider()
            Button(role: .destructive) { deleteTarget = m } label: { Label("Delete", systemImage: "trash") }
        }
    }

    @ViewBuilder
    private func navRow(title: String, systemImage: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .foregroundStyle(selected ? Color.accentColor : .primary)
        }
        .buttonStyle(.plain)
        .listRowBackground(selected ? Color.accentColor.opacity(0.15) : Color.clear)
    }

    private func commitRename(_ m: Meeting) {
        let t = renameText
        Task { await model.renameMeeting(m.id, to: t) }
        renameTarget = nil
    }

    private func prettyDate(_ iso: String) -> String {
        String(iso.prefix(16)).replacingOccurrences(of: "T", with: "  ")
    }
}
