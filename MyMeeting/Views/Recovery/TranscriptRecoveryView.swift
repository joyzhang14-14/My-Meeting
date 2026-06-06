import SwiftUI
import GRDB

/// 崩溃恢复（REC-02）：扫描录音目录里残留 checkpoint（未正常收尾）的会议，恢复音频或丢弃。
/// 注：仅音频 checkpoint（§7 增量恢复），恢复后建空会议，用户可在详情页「重新转录」。
@MainActor @Observable
final class RecoveryModel {
    struct Recoverable: Identifiable, Sendable { let id = UUID(); let folder: URL; let name: String }
    var items: [Recoverable] = []

    func scan() {
        let root = RecordingPreferences.load().saveFolder
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { items = []; return }
        items = dirs.filter {
            ((try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true)
                && IncrementalSaver.hasAudioCheckpoints(meetingFolder: $0)
        }.map { Recoverable(folder: $0, name: $0.lastPathComponent) }
    }

    func recover(_ item: Recoverable, dbPool: DatabasePool) async -> Bool {
        let status = await IncrementalSaver.recoverAudioFromCheckpoints(meetingFolder: item.folder)
        guard status.status == "success" else { return false }
        _ = try? await TranscriptRepository(dbPool: dbPool)
            .saveTranscript(meetingTitle: item.name, segments: [], folderPath: item.folder.path)
        try? IncrementalSaver.cleanupCheckpoints(meetingFolder: item.folder)
        items.removeAll { $0.id == item.id }
        return true
    }

    func discard(_ item: Recoverable) {
        try? IncrementalSaver.cleanupCheckpoints(meetingFolder: item.folder)
        items.removeAll { $0.id == item.id }
    }
}

struct TranscriptRecoveryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("发现未完成的录音", systemImage: "arrow.uturn.backward.circle")
                .font(.title2.bold())
            Text("下列录音上次未正常结束（可能崩溃/强退）。恢复后会建成新会议，可在详情页重新转录。")
                .font(.callout).foregroundStyle(.secondary)
            if model.recovery.items.isEmpty {
                Text("没有可恢复的录音。").foregroundStyle(.secondary).padding(.vertical, 8)
            } else {
                ForEach(model.recovery.items) { item in
                    HStack {
                        Image(systemName: "waveform").foregroundStyle(Color.accentColor)
                        Text(item.name).lineLimit(1)
                        Spacer()
                        Button("恢复") { Task { _ = await model.recovery.recover(item, dbPool: model.dbPool) } }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                        Button("丢弃", role: .destructive) { model.recovery.discard(item) }.controlSize(.small)
                    }.card(10)
                }
            }
            HStack { Spacer(); Button("关闭") { dismiss() } }
        }
        .padding(20)
        .frame(width: 480)
    }
}
