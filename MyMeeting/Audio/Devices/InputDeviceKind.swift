import Foundation
import CoreAudio
import OSLog

/// 设备类型识别（蓝牙/有线/未知）+ 自适应缓冲超时（对应 device_detection.rs）。
enum InputDeviceKind: Sendable, Equatable {
    case wired
    case bluetooth
    case unknown

    private static let log = Logger(subsystem: AppConstants.bundleID, category: "audio.devicekind")

    static func detect(deviceName: String, bufferSize: UInt32, sampleRate: UInt32) -> InputDeviceKind {
        if let k = detectMacOSNative(deviceName) { return k }
        if let k = detectByName(deviceName) { return k }
        if let k = detectByBufferSize(bufferSize, sampleRate) { return k }
        log.warning("device kind unknown for \(deviceName, privacy: .public)")
        return .unknown
    }

    /// Layer 1：Core Audio 传输类型（最准）。
    private static func detectMacOSNative(_ deviceName: String) -> InputDeviceKind? {
        guard let ids = try? CoreAudioDevice.allDeviceIDs() else { return nil }
        for id in ids {
            guard let name = try? CoreAudioDevice.name(of: id), name == deviceName,
                  let tt = try? CoreAudioDevice.transportType(of: id) else { continue }
            switch tt {
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return .bluetooth
            case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeBuiltIn: return .wired
            default: return nil
            }
        }
        return nil
    }

    /// Layer 2：名字启发式（三档蓝牙 + 一档虚拟）。
    private static func detectByName(_ deviceName: String) -> InputDeviceKind? {
        let lower = deviceName.lowercased()
        let tier1 = ["airpods", "airpods pro", "airpods max"]
        let tier2 = ["bluetooth", "wh-1000xm", "quietcomfort", "freebuds", "galaxy buds",
                     "surface headphones", "beats", "jabra", "plantronics"]
        let tier3 = ["bt ", " bt", "wireless"]
        let virtual = ["blackhole", "vb-audio", "virtual", "loopback", "monitor"]
        if tier1.contains(where: { lower.contains($0) }) { log.info("BT tier1: \(deviceName, privacy: .public)"); return .bluetooth }
        if tier2.contains(where: { lower.contains($0) }) { log.info("BT tier2: \(deviceName, privacy: .public)"); return .bluetooth }
        if tier3.contains(where: { lower.contains($0) }) { log.warning("BT tier3: \(deviceName, privacy: .public)"); return .bluetooth }
        if virtual.contains(where: { lower.contains($0) }) { log.info("virtual(wired): \(deviceName, privacy: .public)"); return .wired }
        return nil
    }

    /// Layer 3：缓冲大小启发式。
    private static func detectByBufferSize(_ bufferSize: UInt32, _ sampleRate: UInt32) -> InputDeviceKind? {
        guard sampleRate != 0, bufferSize != 0 else { return nil }
        let latencyMs = (Double(bufferSize) / Double(sampleRate)) * 1000
        if latencyMs > 50.0 { log.warning("buffer latency \(latencyMs)ms → bluetooth"); return .bluetooth }
        if latencyMs < 20.0 { log.debug("buffer latency \(latencyMs)ms → wired"); return .wired }
        return nil
    }

    /// 自适应缓冲超时范围。
    var bufferTimeout: (min: Duration, max: Duration) {
        switch self {
        case .wired: return (.milliseconds(20), .milliseconds(50))
        case .bluetooth: return (.milliseconds(80), .milliseconds(200))
        case .unknown: return (.milliseconds(80), .milliseconds(180))
        }
    }

    var isBluetooth: Bool { self == .bluetooth }
    var isWired: Bool { self == .wired }
}

/// 基础延迟 ×2 头余量，再夹到设备区间。
func calculateBufferTimeout(deviceKind: InputDeviceKind, bufferSize: UInt32, sampleRate: UInt32) -> Duration {
    let (lo, hi) = deviceKind.bufferTimeout
    guard sampleRate != 0, bufferSize != 0 else { return lo }
    let baseSeconds = Double(bufferSize) / Double(sampleRate)
    let withHeadroom = Duration.seconds(baseSeconds * 2.0)
    return clampDuration(withHeadroom, lo, hi)
}

private func clampDuration(_ d: Duration, _ lo: Duration, _ hi: Duration) -> Duration {
    if d < lo { return lo }
    if d > hi { return hi }
    return d
}
