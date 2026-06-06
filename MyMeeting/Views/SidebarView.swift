import SwiftUI
import UniformTypeIdentifiers

/// 侧边栏：导航（新建录音 / 设置 / 导入）+ 会议列表。
struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var showImporter = false
    @State private var deleteTarget: Meeting?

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
                ForEach(model.meetings) { m in
                    Button { model.openMeeting(m.id) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.title).lineLimit(1).foregroundStyle(.primary)
                            Text(prettyDate(m.createdAt)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(model.selectedMeetingID == m.id ? Color.accentColor.opacity(0.15) : Color.clear)
                    .contextMenu {
                        Button(role: .destructive) { deleteTarget = m } label: { Label("Delete", systemImage: "trash") }
                    }
                }
            }
        }
        .navigationTitle("My Meeting")
        .searchable(text: Binding(get: { model.searchText }, set: { model.searchText = $0 }), prompt: "搜索转录内容")
        .onChange(of: model.searchText) { _, q in Task { await model.search(q) } }
        .frame(minWidth: 230)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: audioTypes) { result in
            if case .success(let url) = result {
                let ok = url.startAccessingSecurityScopedResource()
                Task {
                    await model.importAudio(url: url)
                    if ok { url.stopAccessingSecurityScopedResource() }
                }
            }
        }
        .confirmationDialog("删除会议「\(deleteTarget?.title ?? "")」？此操作不可撤销。",
                            isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let id = deleteTarget?.id { Task { await model.deleteMeeting(id) } }
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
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

    private func prettyDate(_ iso: String) -> String {
        String(iso.prefix(16)).replacingOccurrences(of: "T", with: "  ")
    }
}
