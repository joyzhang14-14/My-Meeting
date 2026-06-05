import Foundation
import AVFoundation
import OSLog

/// 诊断日志（只打日志）。对应 diagnostics.rs。
enum AudioDiagnostics {
    private static let log = Logger(subsystem: AppConstants.bundleID, category: "AudioDiagnostics")

    static func logDeviceCapabilities(_ device: AudioDevice, config: AVAudioFormat, detectedKind: InputDeviceKind) {
        log.info("Device \(device.name, privacy: .public): \(config.sampleRate)Hz ch=\(config.channelCount) kind=\(String(describing: detectedKind))")
        if config.sampleRate != 48000 { log.info("non-48kHz → will resample") }
        if config.channelCount > 1 { log.info("multi-channel → will downmix to mono") }
    }

    static func logDetectionSummary(deviceName: String, detectedKind: InputDeviceKind, bufferSize: UInt32, sampleRate: UInt32) {
        let latency = sampleRate > 0 ? Double(bufferSize) / Double(sampleRate) * 1000 : 0
        log.info("Detection \(deviceName, privacy: .public): kind=\(String(describing: detectedKind)) latency=\(latency)ms")
    }

    static func logBufferHealth(deviceName: String, deviceKind: InputDeviceKind, currentBufferSize: Int, maxBufferSize: Int, droppedFrames: UInt64) {
        let util = maxBufferSize > 0 ? Double(currentBufferSize) / Double(maxBufferSize) * 100 : 0
        if util > 80 { log.warning("\(deviceName, privacy: .public) buffer high \(util)%") }
        if currentBufferSize == 0, droppedFrames > 0 { log.warning("\(deviceName, privacy: .public) underrun, dropped=\(droppedFrames)") }
    }

    static func logMixerStatus(micBuffered: Int, systemBuffered: Int, gapsDetected: UInt32, silenceInsertedMs: Double) {
        log.debug("mixer mic=\(micBuffered) sys=\(systemBuffered) gaps=\(gapsDetected) silence=\(silenceInsertedMs)ms")
    }

    static func logPerformanceSummary(totalChunksProcessed: UInt64, averageLatencyMs: Double, bufferOverflows: UInt32, deviceReconnects: UInt32) {
        log.info("perf chunks=\(totalChunksProcessed) avgLatency=\(averageLatencyMs)ms overflows=\(bufferOverflows) reconnects=\(deviceReconnects)")
    }
}
