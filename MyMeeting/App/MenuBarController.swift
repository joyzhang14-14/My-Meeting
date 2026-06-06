import SwiftUI

/// 菜单栏弹窗：状态头 + 录音控制 + 快捷入口。仿 My-Portrait 的状态面板观感。
struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let rs = model.recordingState
        VStack(alignment: .leading, spacing: 0) {
            header(rs)
            Divider()

            VStack(spacing: 2) {
                switch rs.phase {
                case .idle:
                    MenuRow("Start Recording", icon: "record.circle.fill", tint: .red) {
                        activate(); Task { await model.startRecording(meetingName: nil) }
                    }
                case .recording:
                    MenuRow("Pause", icon: "pause.fill") { Task { await model.pauseResume() } }
                    MenuRow("Stop Recording", icon: "stop.fill", tint: .red) { Task { await model.stopRecording() } }
                case .paused:
                    MenuRow("Resume", icon: "play.fill") { Task { await model.pauseResume() } }
                    MenuRow("Stop Recording", icon: "stop.fill", tint: .red) { Task { await model.stopRecording() } }
                }
            }
            .padding(6)

            Divider()

            VStack(spacing: 2) {
                MenuRow("Open Main Window", icon: "macwindow") { activate() }
                MenuRow("Settings", icon: "gearshape") { activate(); model.openSettings() }
            }
            .padding(6)

            Divider()

            VStack(spacing: 2) {
                MenuRow("Quit My Meeting", icon: "power") { NSApplication.shared.terminate(nil) }
            }
            .padding(6)
        }
        .frame(width: 268)
    }

    // MARK: - 状态头

    @ViewBuilder
    private func header(_ rs: RecordingStateModel) -> some View {
        HStack(spacing: 10) {
            Circle().fill(statusColor(rs.phase)).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text("My Meeting").font(.headline)
                Text(statusText(rs)).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
            Spacer()
            Image(systemName: "waveform")
                .foregroundStyle(rs.phase == .recording ? Color.red : .secondary)
                .symbolEffect(.variableColor.iterative, isActive: rs.phase == .recording)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    private func statusColor(_ p: RecordingStateModel.Phase) -> Color {
        switch p { case .recording: return .red; case .paused: return .orange; case .idle: return .secondary }
    }
    private func statusText(_ rs: RecordingStateModel) -> String {
        switch rs.phase {
        case .idle: return "Ready"
        case .recording: return "Recording · \(formatTimestamp(rs.elapsed))"
        case .paused: return "Paused · \(formatTimestamp(rs.elapsed))"
        }
    }
    private func activate() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        openWindow(id: "main")
    }
}

/// 菜单行：图标 + 文本 + hover 高亮（替代裸 Button）。
private struct MenuRow: View {
    let title: String
    let icon: String
    var tint: Color = .primary
    let action: () -> Void
    @State private var hover = false

    init(_ title: String, icon: String, tint: Color = .primary, action: @escaping () -> Void) {
        self.title = title; self.icon = icon; self.tint = tint; self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 18).foregroundStyle(tint == .primary ? .secondary : tint)
                Text(title).foregroundStyle(tint == .red ? .red : .primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(hover ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
