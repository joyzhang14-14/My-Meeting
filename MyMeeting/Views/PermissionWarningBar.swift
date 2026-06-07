import SwiftUI
import AppKit
import AVFoundation

/// 权限缺失常驻警告卡（UI-REC-07 / WARN-01）。麦克风/屏幕录制缺失时显示，齐备时隐藏。
struct PermissionWarningBar: View {
    @Environment(AppModel.self) private var model
    @State private var micGranted = false
    @State private var screenGranted = false

    var body: some View {
        // 只在该声源实际要用、却缺权限时警告（mic/system Off 不提示）
        let micMissing = !micGranted && model.micEnabled
        let screenMissing = !screenGranted && model.systemEnabled
        return Group {
            if micMissing || screenMissing {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Permissions Incomplete", systemImage: "exclamationmark.triangle.fill").font(.headline).foregroundStyle(.orange)
                    if micMissing {
                        row(text: "Microphone permission missing (cannot record)", button: "Open Microphone Settings",
                            url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                    }
                    if screenMissing {
                        HStack {
                            Text("Screen Recording permission missing (cannot capture system audio)").font(.callout)
                            Spacer()
                            Button("Request Access") {
                                Task {
                                    // 主动调 SCShareableContent 触发注册（让 My Meeting 进入"屏幕录制"列表）
                                    _ = await PermissionService.requestScreenRecording()
                                    try? await Task.sleep(for: .milliseconds(400))
                                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                        NSWorkspace.shared.open(u)
                                    }
                                    refresh()
                                }
                            }.controlSize(.small)
                        }
                        Text("After granting access, quit and reopen My Meeting completely for it to take effect. If the list still only shows Terminal/Xcode, the app was launched as their child process — please double-click the .app in Finder to run it standalone.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Button("Re-check") { refresh() }.font(.caption)
                }
                .padding(12)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.orange.opacity(0.3)))
            }
        }
        .task { refresh() }
    }

    private func row(text: String, button: String, url: String) -> some View {
        HStack {
            Text(text).font(.callout)
            Spacer()
            Button(button) {
                if let u = URL(string: url) { NSWorkspace.shared.open(u) }
            }.controlSize(.small)
        }
    }

    private func refresh() {
        micGranted = PermissionService.microphoneStatus() == .authorized
        screenGranted = PermissionService.screenRecordingGranted()
    }
}
