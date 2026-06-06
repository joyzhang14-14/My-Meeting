import SwiftUI
import AppKit

/// Storage：存储位置 + 占用 + 录音偏好。分组卡片。
struct StorageSettingsTab: View {
    @State private var prefs = RecordingPreferences.load()
    @State private var recordingsSize = "—"
    @State private var appDataSize = "—"
    @State private var qwenCacheSize = "—"

    var body: some View {
        Form {
            SwiftUI.Section("Location") {
                locationRow("Recordings", prefs.saveFolder)
                locationRow("App data (database + models)", URL(fileURLWithPath: DatabaseSetup.databaseDirectory()))
            }
            SwiftUI.Section("Usage") {
                usageRow("Recordings", recordingsSize)
                usageRow("Database + models", appDataSize)
                usageRow("Qwen cache", qwenCacheSize)
            }
            SwiftUI.Section("Recording") {
                Toggle("Auto-save recordings", isOn: Binding(
                    get: { prefs.autoSave }, set: { prefs.autoSave = $0; try? RecordingPreferences.save(prefs) }))
                Text("Format: \(prefs.fileFormat.uppercased()) · 48 kHz").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { await computeSizes() }
    }

    private func locationRow(_ title: String, _ url: URL) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(url.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("Open") { NSWorkspace.shared.open(url) }
        }
    }

    private func usageRow(_ title: String, _ value: String) -> some View {
        HStack { Text(title); Spacer(); Text(value).foregroundStyle(.secondary).monospacedDigit() }
    }

    private func computeSizes() async {
        let rec = prefs.saveFolder
        let app = URL(fileURLWithPath: DatabaseSetup.databaseDirectory())
        let qwen = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("qwen3-speech")
        let (r, a, q): (String, String, String) = await Task.detached {
            (Self.dirSizeString(rec), Self.dirSizeString(app), qwen.map(Self.dirSizeString) ?? "0 B")
        }.value
        recordingsSize = r; appDataSize = a; qwenCacheSize = q
    }

    nonisolated private static func dirSizeString(_ url: URL) -> String {
        guard let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return "0 B" }
        var total: Int64 = 0
        for case let f as URL in en { total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }
}

/// General：通知 + 勿扰 + Beta + 关于 + 隐私。分组卡片。
struct GeneralSettingsTab: View {
    @Environment(AppModel.self) private var model
    @State private var s = NotificationSettings.default
    @State private var loaded = false
    @State private var testMsg: String?
    @State private var importBeta = BetaFeatures.importAndRetranscribe
    @State private var analytics = UserDefaults.standard.bool(forKey: "analyticsEnabled")
    @State private var showMenuBar = ConfigStore.snapshot.general.showInMenuBar
    @State private var retentionDays = ConfigStore.snapshot.general.retentionDays
    @State private var hasCustomIcon = !ConfigStore.snapshot.general.customIconPath.isEmpty

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    var body: some View {
        Form {
            SwiftUI.Section("Notifications") {
                Toggle("Recording started", isOn: bind(\.notificationPreferences.showRecordingStarted))
                Toggle("Recording stopped", isOn: bind(\.notificationPreferences.showRecordingStopped))
                Toggle("Transcription complete", isOn: bind(\.notificationPreferences.showTranscriptionComplete))
                Toggle("Sound", isOn: bind(\.notificationSound))
                Toggle("Do Not Disturb (suppress non-critical)", isOn: bind(\.manualDndMode))
                HStack {
                    Button("Send Test Notification") {
                        Task {
                            switch await model.notifications.showTestNotification() {
                            case .granted: testMsg = "✅ Test notification sent"
                            case .denied: testMsg = "⚠️ Notifications not allowed. Enable in System Settings → Notifications → My Meeting."
                            case .failed: testMsg = "✗ Failed to send"
                            }
                        }
                    }
                    if let testMsg { Text(testMsg).font(.caption).foregroundStyle(.secondary) }
                }
            }

            SwiftUI.Section("General") {
                Toggle("Show menu bar icon", isOn: Binding(
                    get: { showMenuBar },
                    set: { v in showMenuBar = v; ConfigStore.shared.update { $0.general.showInMenuBar = v } }))
                Picker("Auto-delete recordings older than", selection: Binding(
                    get: { retentionDays },
                    set: { v in retentionDays = v; ConfigStore.shared.update { $0.general.retentionDays = v } })) {
                    Text("Never").tag(0)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                    Text("180 days").tag(180)
                    Text("1 year").tag(365)
                }
                HStack {
                    Text("App icon")
                    Spacer()
                    Button(hasCustomIcon ? "Change…" : "Customize…") {
                        if IconCustomizer.pickAndApply() { hasCustomIcon = true }
                    }
                    if hasCustomIcon { Button("Reset") { IconCustomizer.reset(); hasCustomIcon = false } }
                }
            }

            SwiftUI.Section("Beta Features") {
                Toggle(isOn: Binding(get: { importBeta }, set: { importBeta = $0; BetaFeatures.importAndRetranscribe = $0 })) {
                    VStack(alignment: .leading) {
                        Text("Audio Import & Re-transcribe · BETA")
                        Text("Import external audio files and re-transcribe existing meetings.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            SwiftUI.Section("Privacy") {
                Toggle("Allow anonymous usage analytics (off by default)", isOn: Binding(
                    get: { analytics }, set: { analytics = $0; model.analytics.setEnabled($0) }))
                Text("Events are collected only when enabled; audio and transcripts are never uploaded.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            SwiftUI.Section("About") {
                LabeledContent("My Meeting", value: version)
                Button("Check for Updates…") { model.updater.checkForUpdates() }
                    .disabled(!model.updater.canCheckForUpdates)
                Text("Local-first meeting assistant · Record / Transcribe / AI Summary").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { if !loaded { s = await model.notifications.getSettings(); loaded = true } }
    }

    private func bind(_ kp: WritableKeyPath<NotificationSettings, Bool>) -> Binding<Bool> {
        Binding(get: { s[keyPath: kp] }, set: { s[keyPath: kp] = $0; let snap = s; Task { await model.notifications.setSettings(snap) } })
    }
}
