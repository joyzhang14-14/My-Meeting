import Foundation
import CoreAudio
import OSLog

/// 默认/内置麦克风与扬声器（对应 microphone.rs + speakers.rs）。
enum DefaultDevices {
    private static let log = Logger(subsystem: AppConstants.bundleID, category: "audio.devices")

    static func defaultInputDevice() throws -> AudioDevice {
        let id = try CoreAudioDevice.defaultInputDeviceID()
        guard id != AudioObjectID(kAudioObjectUnknown) else { throw AudioDeviceError.noDefaultInputDevice }
        return AudioDevice(name: try CoreAudioDevice.name(of: id), deviceType: .input)
    }

    static func defaultOutputDevice() throws -> AudioDevice {
        let id = try CoreAudioDevice.defaultOutputDeviceID()
        guard id != AudioObjectID(kAudioObjectUnknown) else { throw AudioDeviceError.noDefaultOutputDevice }
        return AudioDevice(name: try CoreAudioDevice.name(of: id), deviceType: .output)
    }

    /// 找内置/有线麦克风（规避蓝牙采样率不稳）。
    static func findBuiltinInputDevice() throws -> AudioDevice? {
        let patterns = ["macbook", "built-in microphone", "internal microphone"]
        let exclude = ["bluetooth", "airpods", "wireless"]
        let ids = try CoreAudioDevice.allDeviceIDs()
        for id in ids {
            guard ((try? CoreAudioDevice.channelCount(of: id, scope: kAudioObjectPropertyScopeInput)) ?? 0) > 0,
                  let name = try? CoreAudioDevice.name(of: id) else { continue }
            let lower = name.lowercased()
            if patterns.contains(where: { lower.contains($0) }),
               !exclude.contains(where: { lower.contains($0) }) {
                return AudioDevice(name: name, deviceType: .input)
            }
        }
        log.warning("no builtin input device found")
        return nil
    }

    /// 找内置/有线扬声器（额外排除虚拟设备）。
    static func findBuiltinOutputDevice() throws -> AudioDevice? {
        let patterns = ["macbook", "built-in speakers", "built-in output", "internal speakers"]
        let exclude = ["bluetooth", "airpods", "wireless", "blackhole", "vb-audio", "virtual", "loopback"]
        let ids = try CoreAudioDevice.allDeviceIDs()
        for id in ids {
            guard ((try? CoreAudioDevice.channelCount(of: id, scope: kAudioObjectPropertyScopeOutput)) ?? 0) > 0,
                  let name = try? CoreAudioDevice.name(of: id) else { continue }
            let lower = name.lowercased()
            if patterns.contains(where: { lower.contains($0) }),
               !exclude.contains(where: { lower.contains($0) }) {
                return AudioDevice(name: name, deviceType: .output)
            }
        }
        log.warning("no builtin output device found")
        return nil
    }
}
