import SwiftUI
import AppKit

/// 录音偏好（REC-01 / UI-REC-06）：保存目录 + 自动保存 + 音频后端（SCK/CoreAudio tap）。
struct RecordingSettingsTab: View {
    @State private var prefs = RecordingPreferences.load()
    @State private var backend = AudioBackendStore.shared.current

    var body: some View {
        Form {
            SwiftUI.Section("Recordings") {
                HStack {
                    Text(prefs.saveFolder.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Open Folder") { NSWorkspace.shared.open(prefs.saveFolder) }
                }
                Toggle("Auto-save recordings", isOn: Binding(get: { prefs.autoSave }, set: { prefs.autoSave = $0; try? RecordingPreferences.save(prefs) }))
                Text("Format: \(prefs.fileFormat.uppercased()) · 48 kHz").font(.caption).foregroundStyle(.secondary)
            }
            SwiftUI.Section("System Audio Backend") {
                Picker("Backend", selection: $backend) {
                    ForEach(AudioBackend.available, id: \.self) { Text($0.name).tag($0) }
                }
                .onChange(of: backend) { _, new in AudioBackendStore.shared.current = new }
                Text(backend.description).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// 通知设置（NOTIF-SETTINGS-UI / NOTIF-01）。
struct NotificationsSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var s = NotificationSettings.default
    @State private var loaded = false

    var body: some View {
        Form {
            SwiftUI.Section("Notifications") {
                Toggle("Recording started", isOn: bind(\.notificationPreferences.showRecordingStarted))
                Toggle("Recording stopped", isOn: bind(\.notificationPreferences.showRecordingStopped))
                Toggle("Transcription complete", isOn: bind(\.notificationPreferences.showTranscriptionComplete))
                Toggle("Sound", isOn: bind(\.notificationSound))
            }
            SwiftUI.Section("Do Not Disturb") {
                Toggle("Manual Do Not Disturb (suppress non-critical)", isOn: bind(\.manualDndMode))
            }
            SwiftUI.Section {
                Button("发送测试通知") {
                    Task {
                        switch await model.notifications.showTestNotification() {
                        case .granted: testMsg = "✅ 已发送测试通知"
                        case .denied: testMsg = "⚠️ 系统未允许通知。请到 系统设置 → 通知 → My Meeting 打开。"
                        case .failed: testMsg = "✗ 发送失败"
                        }
                    }
                }
                if let testMsg { Text(testMsg).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .task { if !loaded { s = await model.notifications.getSettings(); loaded = true } }
    }

    @State private var testMsg: String?

    private func bind(_ kp: WritableKeyPath<NotificationSettings, Bool>) -> Binding<Bool> {
        Binding(get: { s[keyPath: kp] }, set: { s[keyPath: kp] = $0; let snap = s; Task { await model.notifications.setSettings(snap) } })
    }
}

/// Beta 功能（BETA-01）。
struct BetaSettingsTab: View {
    @State private var importBeta = BetaFeatures.importAndRetranscribe
    var body: some View {
        Form {
            SwiftUI.Section("Beta Features") {
                Toggle(isOn: Binding(get: { importBeta }, set: { importBeta = $0; BetaFeatures.importAndRetranscribe = $0 })) {
                    VStack(alignment: .leading) {
                        Text("Audio Import & Re-transcribe  ·  BETA")
                        Text("导入外部音频文件转录、对已有会议重转录。").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// 关于 + 分析同意（ABOUT-01 / ANL-01）。
struct AboutTab: View {
    @Environment(AppModel.self) private var model
    @State private var analytics = UserDefaults.standard.bool(forKey: "analyticsEnabled")

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    var body: some View {
        Form {
            SwiftUI.Section("About") {
                LabeledContent("My Meeting", value: version)
                Button("Check for Updates…") { model.updater.checkForUpdates() }
                    .disabled(!model.updater.canCheckForUpdates)
                Text("本地优先会议助手 · 录音 / 转写 / AI 摘要").font(.caption).foregroundStyle(.secondary)
            }
            SwiftUI.Section("Privacy / Analytics") {
                Toggle("允许匿名使用分析（默认关闭）", isOn: Binding(
                    get: { analytics },
                    set: { analytics = $0; model.analytics.setEnabled($0) }))
                Text("仅在你开启时采集匿名事件；音频与转录内容永不上传。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
