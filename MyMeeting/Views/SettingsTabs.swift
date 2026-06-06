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
                Button("Send Test Notification") {
                    Task {
                        switch await model.notifications.showTestNotification() {
                        case .granted: testMsg = "✅ Test notification sent"
                        case .denied: testMsg = "⚠️ Notifications are not allowed. Open System Settings → Notifications → My Meeting to enable them."
                        case .failed: testMsg = "✗ Failed to send"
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
                        Text("Import external audio files to transcribe, or re-transcribe existing meetings.").font(.caption).foregroundStyle(.secondary)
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
                Text("Local-first meeting assistant · Recording / Transcription / AI summaries").font(.caption).foregroundStyle(.secondary)
            }
            SwiftUI.Section("Privacy / Analytics") {
                Toggle("Allow anonymous usage analytics (off by default)", isOn: Binding(
                    get: { analytics },
                    set: { analytics = $0; model.analytics.setEnabled($0) }))
                Text("Anonymous events are collected only when you opt in; audio and transcripts are never uploaded.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
