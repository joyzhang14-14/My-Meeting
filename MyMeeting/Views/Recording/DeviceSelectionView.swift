import SwiftUI

/// 录音设备选择（UI-REC-01）：麦克风 + 系统音频，竖排两行 + transport 图标，热插拔自动刷新。
/// 每个下拉含 Default / Off / 具体设备。Off=不录该声源（只录另一个）。
struct DeviceSelectionView: View {
    @Environment(AppModel.self) private var model
    @State private var monitor = DeviceListMonitor()

    var body: some View {
        VStack(spacing: 8) {
            deviceRow("Microphone", devices: monitor.inputs, showRefresh: true,
                      selection: Binding(get: { model.selectedMic }, set: { model.selectedMic = $0 }),
                      enabled: Binding(get: { model.micEnabled }, set: { model.micEnabled = $0 }))
            deviceRow("System Audio", devices: monitor.outputs, showRefresh: false,
                      selection: Binding(get: { model.selectedSystem }, set: { model.selectedSystem = $0 }),
                      enabled: Binding(get: { model.systemEnabled }, set: { model.systemEnabled = $0 }))
        }
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }

    @ViewBuilder
    private func deviceRow(_ title: String, devices: [AudioDevice], showRefresh: Bool,
                           selection: Binding<AudioDevice?>, enabled: Binding<Bool>) -> some View {
        // 单一下拉编码三态：off / default(nil) / 具体设备 id。
        let tag = Binding<String>(
            get: { !enabled.wrappedValue ? "off" : (selection.wrappedValue?.id ?? "default") },
            set: { v in
                if v == "off" { enabled.wrappedValue = false; selection.wrappedValue = nil }
                else { enabled.wrappedValue = true; selection.wrappedValue = (v == "default") ? nil : devices.first { $0.id == v } }
            })
        let mic = title == "Microphone"
        HStack(spacing: 8) {
            Image(systemName: !enabled.wrappedValue ? (mic ? "mic.slash.fill" : "speaker.slash.fill")
                                                    : (mic ? "mic.fill" : "speaker.wave.2.fill"))
                .foregroundStyle(enabled.wrappedValue ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange)).frame(width: 18)
            Text(title).foregroundStyle(.secondary).frame(width: 92, alignment: .leading)
            Picker(title, selection: tag) {
                Text("Default").tag("default")
                Text("Off").tag("off")
                Divider()
                ForEach(devices) { d in
                    Label(d.name, systemImage: monitor.icon(for: d)).tag(d.id)
                }
            }
            .labelsHidden()
            if showRefresh {
                Button { monitor.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Refresh devices")
            } else {
                Color.clear.frame(width: 16, height: 1)
            }
        }
    }
}
