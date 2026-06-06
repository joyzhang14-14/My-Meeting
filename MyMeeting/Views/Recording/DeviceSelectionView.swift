import SwiftUI

/// 录音设备选择（UI-REC-01）：麦克风 + 系统音频，竖排两行 + 刷新。"Default"=nil。
struct DeviceSelectionView: View {
    @Environment(AppModel.self) private var model
    @State private var inputs: [AudioDevice] = []
    @State private var outputs: [AudioDevice] = []

    var body: some View {
        VStack(spacing: 8) {
            deviceRow("Microphone", systemImage: "mic.fill", devices: inputs, showRefresh: true,
                      selection: Binding(get: { model.selectedMic }, set: { model.selectedMic = $0 }))
            deviceRow("System Audio", systemImage: "speaker.wave.2.fill", devices: outputs, showRefresh: false,
                      selection: Binding(get: { model.selectedSystem }, set: { model.selectedSystem = $0 }))
        }
        .task { refresh() }
    }

    @ViewBuilder
    private func deviceRow(_ title: String, systemImage: String, devices: [AudioDevice],
                           showRefresh: Bool, selection: Binding<AudioDevice?>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage).foregroundStyle(.secondary).frame(width: 18)
            Picker(title, selection: selection) {
                Text("Default").tag(AudioDevice?.none)
                ForEach(devices) { d in
                    Text(d.name + (isBluetooth(d.name) ? " ᯤ" : "")).tag(AudioDevice?.some(d))
                }
            }
            .labelsHidden()
            if showRefresh {
                Button { refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Refresh devices")
            } else {
                Color.clear.frame(width: 16, height: 1)   // 对齐占位
            }
        }
    }

    private func refresh() {
        let all = (try? AudioDeviceService().availableDevices()) ?? []
        inputs = all.filter { $0.deviceType == .input }
        outputs = all.filter { $0.deviceType == .output }
    }

    private func isBluetooth(_ name: String) -> Bool {
        let l = name.lowercased()
        return l.contains("airpods") || l.contains("bluetooth") || l.contains("wh-") || l.contains("buds")
    }
}
