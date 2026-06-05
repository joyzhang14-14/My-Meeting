import Foundation
import CoreAudio
import AppKit
import OSLog

/// 系统音频活动事件。
enum SystemAudioEvent: Sendable {
    case systemAudioStarted(apps: [String])
    case systemAudioStopped
}

/// 系统音频活动检测（默认输出设备是否正在出声）。对应 system_detector.rs。
final class SystemAudioDetector: @unchecked Sendable {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.sysdetect")
    private let queue = DispatchQueue(label: "\(AppConstants.bundleID).sysaudiodetect")
    private let stream: AsyncStream<SystemAudioEvent>
    private let continuation: AsyncStream<SystemAudioEvent>.Continuation

    private var currentOutputDevice: AudioDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var systemListener: AudioObjectPropertyListenerBlock?
    private var lastState = false
    private var lastChangeTime = Date.distantPast
    private let debounceDuration: TimeInterval = 0.5
    private var started = false

    var events: AsyncStream<SystemAudioEvent> { stream }

    init() {
        (stream, continuation) = AsyncStream<SystemAudioEvent>.makeStream()
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            var sysAddr = CoreAudioDevice.address(kAudioHardwarePropertyDefaultOutputDevice)
            let sysBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.handleDefaultOutputChanged() }
            self.systemListener = sysBlock
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &sysAddr, self.queue, sysBlock)
            let dev = (try? CoreAudioDevice.defaultOutputDeviceID()) ?? AudioObjectID(kAudioObjectUnknown)
            self.attachDeviceListener(to: dev)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.detachDeviceListener()
            if let b = self.systemListener {
                var a = CoreAudioDevice.address(kAudioHardwarePropertyDefaultOutputDevice)
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, self.queue, b)
                self.systemListener = nil
            }
            self.started = false
            self.continuation.finish()
        }
    }

    deinit {
        detachDeviceListener()
    }

    private func handleDefaultOutputChanged() {
        let dev = (try? CoreAudioDevice.defaultOutputDeviceID()) ?? AudioObjectID(kAudioObjectUnknown)
        attachDeviceListener(to: dev)
    }

    private func attachDeviceListener(to device: AudioDeviceID) {
        detachDeviceListener()
        currentOutputDevice = device
        guard device != AudioObjectID(kAudioObjectUnknown) else { return }
        var addr = CoreAudioDevice.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.handleRunningChanged() }
        deviceListener = block
        AudioObjectAddPropertyListenerBlock(device, &addr, queue, block)
    }

    private func detachDeviceListener() {
        if let b = deviceListener, currentOutputDevice != AudioObjectID(kAudioObjectUnknown) {
            var addr = CoreAudioDevice.address(kAudioDevicePropertyDeviceIsRunningSomewhere)
            AudioObjectRemovePropertyListenerBlock(currentOutputDevice, &addr, queue, b)
        }
        deviceListener = nil
    }

    private func handleRunningChanged() {
        guard currentOutputDevice != AudioObjectID(kAudioObjectUnknown) else { return }
        let active = (try? CoreAudioDevice.isRunningSomewhere(currentOutputDevice)) ?? false
        guard shouldTrigger(active) else { return }
        if active {
            continuation.yield(.systemAudioStarted(apps: listSystemAudioUsingApps()))
        } else {
            continuation.yield(.systemAudioStopped)
        }
    }

    private func shouldTrigger(_ newState: Bool) -> Bool {
        if newState == lastState { return false }
        if Date().timeIntervalSince(lastChangeTime) < debounceDuration { return false }
        lastState = newState
        lastChangeTime = Date()
        return true
    }

    /// 收集正在出声的 App 名（process object 枚举，macOS 14.2+）。不可用时返回 []。
    private func listSystemAudioUsingApps() -> [String] {
        guard let processes: [AudioObjectID] = try? CoreAudioDevice.array(
            AudioObjectID(kAudioObjectSystemObject),
            CoreAudioDevice.address(kAudioHardwarePropertyProcessObjectList)) else { return [] }
        var apps: [String] = []
        for proc in processes {
            let running: UInt32 = (try? CoreAudioDevice.value(
                proc, CoreAudioDevice.address(kAudioProcessPropertyIsRunningOutput))) ?? 0
            guard running != 0 else { continue }
            let pid: pid_t = (try? CoreAudioDevice.value(
                proc, CoreAudioDevice.address(kAudioProcessPropertyPID))) ?? -1
            let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Process \(pid)"
            apps.append(name)
        }
        return apps
    }
}
