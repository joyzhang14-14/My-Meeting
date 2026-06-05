import SwiftUI

/// 菜单栏内容（替代 tray.rs）。照搬 2.5。
struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let rs = model.recordingState
        Text("Meetily").font(.headline)
        Divider()
        switch rs.phase {
        case .idle:
            Button("Start Recording") { toggle() }
        case .recording:
            Button("⏸ Pause Recording") { Task { try? await model.recordingManager.pause() } }
            Button("⏹ Stop Recording") { toggle() }
        case .paused:
            Button("▶ Resume Recording") { Task { try? await model.recordingManager.resume() } }
            Button("⏹ Stop Recording") { toggle() }
        }
        Divider()
        Button("Open Main Window") {
            NSApplication.shared.activate(ignoringOtherApps: true)
            openWindow(id: "main")
        }
        SettingsLink { Text("Settings") }
        Button("Check for Updates") { model.updater.checkForUpdates() }
            .disabled(!model.updater.canCheckForUpdates)
        Divider()
        Button("Quit") { NSApplication.shared.terminate(nil) }
    }

    private func toggle() {
        let rs = model.recordingState
        Task {
            if rs.isRecording {
                _ = try? await model.recordingManager.stop()
            } else {
                NSApplication.shared.activate(ignoringOtherApps: true)
                openWindow(id: "main")
                try? await model.recordingManager.start(mic: nil, system: nil, meetingName: nil)
            }
        }
    }
}
