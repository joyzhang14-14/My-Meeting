import SwiftUI

/// 录音设备选择（UI-REC-01）：麦克风 + 系统音频输出，刷新按钮。"默认"=nil。
struct DeviceSelectionView: View {
    @Environment(AppModel.self) private var model
    @State private var inputs: [AudioDevice] = []
    @State private var outputs: [AudioDevice] = []

    var body: some View {
        HStack(spacing: 14) {
            picker("麦克风", systemImage: "mic.fill", devices: inputs,
                   selection: Binding(get: { model.selectedMic }, set: { model.selectedMic = $0 }))
            picker("系统音频", systemImage: "speaker.wave.2.fill", devices: outputs,
                   selection: Binding(get: { model.selectedSystem }, set: { model.selectedSystem = $0 }))
            Button { refresh() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).help("刷新设备列表")
        }
        .task { refresh() }
    }

    @ViewBuilder
    private func picker(_ title: String, systemImage: String, devices: [AudioDevice],
                        selection: Binding<AudioDevice?>) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage).foregroundStyle(.secondary)
            Picker(title, selection: selection) {
                Text("默认").tag(AudioDevice?.none)
                ForEach(devices) { d in
                    Text(d.name + (isBluetooth(d.name) ? " ᯤ" : "")).tag(AudioDevice?.some(d))
                }
            }
            .labelsHidden()
            .frame(minWidth: 160)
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
