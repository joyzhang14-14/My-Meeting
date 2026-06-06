import SwiftUI

/// 文件选择结果（.sheet(item:) 用，URL 不 Identifiable）。
struct PendingImport: Identifiable {
    let id = UUID()
    let url: URL
}

/// 导入音频对话框（IMP-01）：文件信息 + 语言选择 + 开始。进度走全局浮层（IMP-02）。
struct ImportAudioDialog: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let pending: PendingImport
    @State private var language = "auto"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("导入音频").font(.title2.bold())
            HStack(spacing: 10) {
                Image(systemName: "waveform").font(.title).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(pending.url.lastPathComponent).lineLimit(1).fontWeight(.medium)
                    Text(fileMeta).font(.caption).foregroundStyle(.secondary)
                }
            }.card(10)

            VStack(alignment: .leading, spacing: 6) {
                Text("语言").font(.headline)
                Picker("语言", selection: $language) {
                    ForEach(Languages.long) { Text($0.name).tag($0.code) }
                }.labelsHidden()
                Text("用当前转录引擎（设置→转译）转写。Parakeet 引擎固定自动检测。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("开始导入") {
                    let url = pending.url, lang = language
                    dismiss()
                    Task { await model.importAudio(url: url, languageOverride: lang) }
                }.buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { language = model.languagePreference }
    }

    private var fileMeta: String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: pending.url.path)
        let bytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mb = Double(bytes) / 1_048_576
        return "\(pending.url.pathExtension.uppercased()) · \(String(format: "%.1f", mb)) MB"
    }
}
