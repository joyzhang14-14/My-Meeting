import Foundation
import CoreAudio
import Observation

/// 实时设备列表（热插拔自动刷新 + transport 图标）。仿 My-Portrait AudioDevicesMonitor 精简版。
@MainActor @Observable
final class DeviceListMonitor {
    private(set) var inputs: [AudioDevice] = []
    private(set) var outputs: [AudioDevice] = []
    private var transport: [String: UInt32] = [:]   // device.id → transportType
    private var listening = false
    private var block: AudioObjectPropertyListenerBlock?

    func start() {
        guard !listening else { return }
        listening = true
        refresh()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let b: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
        block = b
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, b)
    }

    func stop() {
        guard listening, let b = block else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, b)
        block = nil; listening = false
    }

    func refresh() {
        let all = (try? AudioDeviceService().availableDevices()) ?? []
        inputs = all.filter { $0.deviceType == .input }
        outputs = all.filter { $0.deviceType == .output }
        var nameToID: [String: AudioDeviceID] = [:]
        for id in (try? CoreAudioDevice.allDeviceIDs()) ?? [] {
            if let name = try? CoreAudioDevice.name(of: id) { nameToID[name] = id }
        }
        transport = [:]
        for d in all {
            if let id = nameToID[d.name], let tt = try? CoreAudioDevice.transportType(of: id) {
                transport[d.id] = tt
            }
        }
    }

    /// SF Symbol：蓝牙 / USB / 内置。
    func icon(for device: AudioDevice) -> String {
        switch transport[device.id] {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "wave.3.right"
        case kAudioDeviceTransportTypeUSB: return "cable.connector"
        case kAudioDeviceTransportTypeBuiltIn: return device.deviceType == .input ? "mic.fill" : "speaker.wave.2.fill"
        default: return device.deviceType == .input ? "mic" : "speaker.wave.2"
        }
    }
}
