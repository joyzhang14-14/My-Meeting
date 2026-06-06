import SwiftUI
import AppKit
import AVFoundation

/// 权限缺失常驻警告卡（UI-REC-07 / WARN-01）。麦克风/屏幕录制缺失时显示，齐备时隐藏。
struct PermissionWarningBar: View {
    @State private var micGranted = false
    @State private var screenGranted = false

    var body: some View {
        Group {
            if !micGranted || !screenGranted {
                VStack(alignment: .leading, spacing: 8) {
                    Label("权限不完整", systemImage: "exclamationmark.triangle.fill").font(.headline).foregroundStyle(.orange)
                    if !micGranted {
                        row(text: "缺少麦克风权限（无法录音）", button: "打开麦克风设置",
                            url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                    }
                    if !screenGranted {
                        row(text: "缺少屏幕录制权限（无法采集系统音频）", button: "打开屏幕录制设置",
                            url: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                    }
                    Button("重新检查") { refresh() }.font(.caption)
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
