import Foundation
import OSLog

/// 蓝牙→内置设备回退策略（mic 回退、speaker 不回退）。对应 fallback.rs。
struct DeviceFallback: Sendable {
    private static let log = Logger(subsystem: AppConstants.bundleID, category: "audio.fallback")

    /// 返回最终录音设备对（mic 与 speaker 独立评估）。
    func safeRecordingDevices() throws -> (microphone: AudioDevice?, systemAudio: AudioDevice?) {
        let defaultMic = try? DefaultDevices.defaultInputDevice()
        let defaultSpeaker = try? DefaultDevices.defaultOutputDevice()

        var finalMic: AudioDevice?
        var finalSpeaker: AudioDevice?

        // 麦克风：蓝牙 → 回退内置
        if let mic = defaultMic {
            let kind = InputDeviceKind.detect(deviceName: mic.name, bufferSize: 512, sampleRate: 48000)
            if kind.isBluetooth {
                Self.log.warning("bluetooth microphone: \(mic.name, privacy: .public)")
                if let builtin = (try? DefaultDevices.findBuiltinInputDevice()) ?? nil {
                    Self.log.info("fallback to builtin mic: \(builtin.name, privacy: .public)")
                    finalMic = builtin
                } else {
                    Self.log.warning("no builtin mic; keep bluetooth (may desync)")
                    finalMic = mic
                }
            } else {
                finalMic = mic
            }
        } else {
            Self.log.warning("no default microphone")
        }

        // 扬声器/系统音频：蓝牙也不回退（ScreenCaptureKit 从音频实际流向的输出设备捕获）
        if let speaker = defaultSpeaker {
            let kind = InputDeviceKind.detect(deviceName: speaker.name, bufferSize: 512, sampleRate: 48000)
            if kind.isBluetooth {
                Self.log.info("bluetooth speaker kept (SCK captures at output): \(speaker.name, privacy: .public)")
            }
            finalSpeaker = speaker
        } else {
            Self.log.warning("no default speaker; system audio not recordable")
        }

        return (finalMic, finalSpeaker)
    }
}
