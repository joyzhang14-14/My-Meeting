import Foundation
import CoreAudio
import os

/// 物理方向（底层设备层命名）。序列化必须首字母大写 "Input"/"Output"（UI 设备选择按此过滤）。
enum DeviceType: String, Codable, Hashable, Sendable {
    case input  = "Input"
    case output = "Output"
}

/// 音频设备。JSON: { "name": "...", "deviceType": "Input"|"Output" }。
struct AudioDevice: Codable, Hashable, Sendable, Identifiable, CustomStringConvertible {
    var name: String
    var deviceType: DeviceType

    var id: String { "\(name)|\(deviceType.rawValue)" }

    init(name: String, deviceType: DeviceType) {
        self.name = name
        self.deviceType = deviceType
    }

    /// 从 id（"name|Input"/"name|Output"）还原（模板存设备用）。name 含 "|" 时按最后一个分隔。
    init?(id: String) {
        guard let i = id.lastIndex(of: "|") else { return nil }
        let n = String(id[..<i]), t = String(id[id.index(after: i)...])
        guard !n.isEmpty, let dt = DeviceType(rawValue: t) else { return nil }
        self.name = n; self.deviceType = dt
    }

    /// 从带后缀字符串解析（照抄原 from_name 的微妙不对称：判断用 lowercased，去后缀用原始常量）。
    init(fromName name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw AudioDeviceError.emptyDeviceName }
        let lower = trimmed.lowercased()
        if lower.hasSuffix("(input)") {
            self.name = String(trimmed.dropLast("(input)".count)).trimmingCharacters(in: .whitespaces)
            self.deviceType = .input
        } else if lower.hasSuffix("(output)") {
            self.name = String(trimmed.dropLast("(output)".count)).trimmingCharacters(in: .whitespaces)
            self.deviceType = .output
        } else {
            throw AudioDeviceError.deviceTypeNotSpecified
        }
    }

    var description: String {
        "\(name) (\(deviceType == .input ? "input" : "output"))"
    }
}

/// 运行/暂停标志（被 §7 录音状态使用）。
struct DeviceControl: Sendable {
    var isRunning: Bool
    var isPaused: Bool
}

/// 设备配置历史遗留枚举（转录引擎统一抽象见 §9）。
enum AudioTranscriptionEngine: String, Codable, Sendable {
    case deepgram
    case whisperTiny
    case whisperDistilLargeV3
    case whisperLargeV3Turbo
    case whisperLargeV3

    var displayName: String {
        switch self {
        case .deepgram: return "Deepgram"
        case .whisperTiny: return "WhisperTiny"
        case .whisperDistilLargeV3: return "WhisperLarge"   // 注意：不是 WhisperDistilLargeV3
        case .whisperLargeV3Turbo: return "WhisperLargeV3Turbo"
        case .whisperLargeV3: return "WhisperLargeV3"
        }
    }

    static let `default` = AudioTranscriptionEngine.whisperLargeV3Turbo
}

/// 进程级「最近一次音频捕获 UNIX 秒时间戳」。
enum LastAudioCapture {
    private static let _value = OSAllocatedUnfairLock(initialState: UInt64(Date().timeIntervalSince1970))
    static var seconds: UInt64 { _value.withLock { $0 } }
    static func update(to ts: UInt64 = UInt64(Date().timeIntervalSince1970)) {
        _value.withLock { $0 = ts }
    }
}

/// 设备解析结果（供 §5 捕获 / §6 管线对齐采样率）。
struct ResolvedDevice: Sendable {
    var deviceID: AudioDeviceID
    var uid: String
    var nominalSampleRate: Double
    var channelCount: Int
}
