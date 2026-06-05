import Foundation
import CoreAudio
import OSLog

/// 设备热插拔事件（暴露给上层）。
enum DeviceEvent: Sendable {
    case deviceDisconnected(deviceName: String, deviceType: DeviceMonitorType)
    case deviceReconnected(deviceName: String, deviceType: DeviceMonitorType)
    case deviceListChanged
    case defaultDeviceChanged(deviceType: DeviceMonitorType, newDeviceName: String?)
}

/// 业务层语义命名。
enum DeviceMonitorType: Sendable, Equatable {
    case microphone
    case systemAudio
}

enum AudioMonitorError: Error { case noDevices }

private struct MonitoredDevice {
    var name: String
    var deviceType: DeviceMonitorType
    var consecutiveMissing: UInt32 = 0
    var isBluetooth: Bool

    init(name: String, deviceType: DeviceMonitorType) {
        self.name = name
        self.deviceType = deviceType
        let lower = name.lowercased()
        self.isBluetooth = lower.contains("airpods") || lower.contains("bluetooth") || lower.contains("wireless")
    }

    var disconnectThreshold: UInt32 { isBluetooth ? 3 : 2 }
    var reconnectInterval: Duration { isBluetooth ? .seconds(5) : .seconds(3) }
}

/// 热插拔监控（Core Audio 事件监听 + 原轮询计数语义）。
final class AudioDeviceMonitor: @unchecked Sendable {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.monitor")
    private let queue = DispatchQueue(label: "\(AppConstants.bundleID).devicemonitor")
    private let stream: AsyncStream<DeviceEvent>
    private let continuation: AsyncStream<DeviceEvent>.Continuation
    private let deviceService = AudioDeviceService()

    private var monitored: [MonitoredDevice] = []
    private var lastDeviceCount = 0
    private var isMonitoring = false
    private var devicesBlock: AudioObjectPropertyListenerBlock?
    private var defInBlock: AudioObjectPropertyListenerBlock?
    private var defOutBlock: AudioObjectPropertyListenerBlock?
    private var debounceWorkItem: DispatchWorkItem?

    var deviceEvents: AsyncStream<DeviceEvent> { stream }

    init() {
        (stream, continuation) = AsyncStream<DeviceEvent>.makeStream()
    }

    func startMonitoring(microphone: AudioDevice?, systemAudio: AudioDevice?) throws {
        if isMonitoring { log.warning("already monitoring"); return }
        var list: [MonitoredDevice] = []
        if let m = microphone { list.append(MonitoredDevice(name: m.name, deviceType: .microphone)) }
        if let s = systemAudio { list.append(MonitoredDevice(name: s.name, deviceType: .systemAudio)) }
        guard !list.isEmpty else { throw AudioMonitorError.noDevices }
        monitored = list
        lastDeviceCount = (try? deviceService.availableDevices().count) ?? 0
        isMonitoring = true

        let sysObj = AudioObjectID(kAudioObjectSystemObject)

        var devAddr = CoreAudioDevice.address(kAudioHardwarePropertyDevices)
        let devBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.scheduleReconcile() }
        devicesBlock = devBlock
        AudioObjectAddPropertyListenerBlock(sysObj, &devAddr, queue, devBlock)

        var inAddr = CoreAudioDevice.address(kAudioHardwarePropertyDefaultInputDevice)
        let inBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.handleDefaultChanged(.microphone) }
        defInBlock = inBlock
        AudioObjectAddPropertyListenerBlock(sysObj, &inAddr, queue, inBlock)

        var outAddr = CoreAudioDevice.address(kAudioHardwarePropertyDefaultOutputDevice)
        let outBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.handleDefaultChanged(.systemAudio) }
        defOutBlock = outBlock
        AudioObjectAddPropertyListenerBlock(sysObj, &outAddr, queue, outBlock)
    }

    func stopMonitoring() async {
        removeListeners()
        continuation.finish()
    }

    private func removeListeners() {
        let sysObj = AudioObjectID(kAudioObjectSystemObject)
        if let b = devicesBlock {
            var a = CoreAudioDevice.address(kAudioHardwarePropertyDevices)
            AudioObjectRemovePropertyListenerBlock(sysObj, &a, queue, b); devicesBlock = nil
        }
        if let b = defInBlock {
            var a = CoreAudioDevice.address(kAudioHardwarePropertyDefaultInputDevice)
            AudioObjectRemovePropertyListenerBlock(sysObj, &a, queue, b); defInBlock = nil
        }
        if let b = defOutBlock {
            var a = CoreAudioDevice.address(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(sysObj, &a, queue, b); defOutBlock = nil
        }
        isMonitoring = false
    }

    deinit { removeListeners() }

    /// 轻量去抖 500ms，合并蓝牙抖动期的多次通知。
    private func scheduleReconcile() {
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.reconcile() }
        debounceWorkItem = item
        queue.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    /// 设备对账（保留原 monitor_loop 计数语义）。
    private func reconcile() {
        guard let current = try? deviceService.availableDevices() else { log.error("availableDevices failed"); return }
        if current.count != lastDeviceCount { continuation.yield(.deviceListChanged) }
        lastDeviceCount = current.count
        for i in monitored.indices {
            let found = current.contains { $0.name == monitored[i].name }
            if found {
                if monitored[i].consecutiveMissing > 0 {
                    continuation.yield(.deviceReconnected(deviceName: monitored[i].name, deviceType: monitored[i].deviceType))
                    monitored[i].consecutiveMissing = 0
                }
            } else {
                monitored[i].consecutiveMissing += 1
                if monitored[i].consecutiveMissing == monitored[i].disconnectThreshold {
                    log.warning("device disconnected: \(self.monitored[i].name, privacy: .public)")
                    continuation.yield(.deviceDisconnected(deviceName: monitored[i].name, deviceType: monitored[i].deviceType))
                }
            }
        }
    }

    private func handleDefaultChanged(_ type: DeviceMonitorType) {
        let name: String?
        do {
            let id = type == .microphone
                ? try CoreAudioDevice.defaultInputDeviceID()
                : try CoreAudioDevice.defaultOutputDeviceID()
            name = try? CoreAudioDevice.name(of: id)
        } catch { name = nil }
        continuation.yield(.defaultDeviceChanged(deviceType: type, newDeviceName: name))
    }
}
