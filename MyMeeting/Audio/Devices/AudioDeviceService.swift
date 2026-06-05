import Foundation
import AVFoundation
import CoreAudio
import OSLog

/// 设备枚举 + 麦克风权限触发 + 设备解析。
struct AudioDeviceService: Sendable {
    private static let log = Logger(subsystem: AppConstants.bundleID, category: "audio.devices")

    /// 设备枚举（输入全收；输出经 shouldIncludeOutputDevice 过滤）。
    func availableDevices() throws -> [AudioDevice] {
        let ids = try CoreAudioDevice.allDeviceIDs()
        var devices: [AudioDevice] = []
        var seen = Set<String>()
        for id in ids {
            guard let name = try? CoreAudioDevice.name(of: id) else { continue }
            if ((try? CoreAudioDevice.channelCount(of: id, scope: kAudioObjectPropertyScopeInput)) ?? 0) > 0 {
                let d = AudioDevice(name: name, deviceType: .input)
                if seen.insert(d.id).inserted { devices.append(d) }
            }
            if ((try? CoreAudioDevice.channelCount(of: id, scope: kAudioObjectPropertyScopeOutput)) ?? 0) > 0,
               shouldIncludeOutputDevice(name) {
                let d = AudioDevice(name: name, deviceType: .output)
                if seen.insert(d.id).inserted { devices.append(d) }
            }
        }
        return devices
    }

    /// 触发麦克风权限弹窗（官方 API，无需开流 hack）。
    func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted: return false
        @unknown default: return false
        }
    }

    /// 按名字 + 方向精确匹配，读出 ID/UID/采样率/通道数。
    func resolve(_ device: AudioDevice) throws -> ResolvedDevice {
        let ids = try CoreAudioDevice.allDeviceIDs()
        let scope: AudioObjectPropertyScope = device.deviceType == .input
            ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        for id in ids {
            guard let name = try? CoreAudioDevice.name(of: id), name == device.name else { continue }
            let ch = (try? CoreAudioDevice.channelCount(of: id, scope: scope)) ?? 0
            guard ch > 0 else { continue }
            let rate = (try? CoreAudioDevice.nominalSampleRate(of: id)) ?? 48000
            let uid = (try? CoreAudioDevice.uid(of: id)) ?? ""
            return ResolvedDevice(deviceID: id, uid: uid, nominalSampleRate: rate, channelCount: ch)
        }
        throw AudioDeviceError.deviceNotFound(name: device.name)
    }

    /// 仅当名字（小写）不含 "speakers" 时才包含（过滤内置 Speakers，AirPods 等放行）。
    private func shouldIncludeOutputDevice(_ name: String) -> Bool {
        !name.lowercased().contains("speakers")
    }
}
