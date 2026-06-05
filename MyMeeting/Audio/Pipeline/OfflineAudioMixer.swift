import Foundation

/// 是否做降噪（默认 false，转录引擎自带噪声鲁棒性）。被 §5/§6 用于决定降噪。
let rnnoiseApplyEnabled: Bool = false

struct BufferStats: Sendable {
    var deviceName: String
    var deviceKind: InputDeviceKind
    var bufferSize: Int
    var bufferLatencyMs: Double
    var chunksReceived: UInt64
    var gapsDetected: UInt32
    var silenceInsertedMs: Double
}

/// 自适应混音器（带 RMS ducking），离线/导入用，**不接实时管线**。对应 ffmpeg_mixer.rs。
struct OfflineAudioMixer {
    private let sampleRate: Int
    private let mixingWindowSamples: Int
    private let micName: String
    private let sysName: String
    private let micKind: InputDeviceKind
    private let sysKind: InputDeviceKind
    private var micBuf: [Float] = []
    private var sysBuf: [Float] = []
    private var micChunks: UInt64 = 0
    private var sysChunks: UInt64 = 0

    // ducking 常量
    private let micDucking: Float = 1.0
    private let systemDucking: Float = 0.60
    private let speechThreshold: Float = 0.01

    init(micDeviceName: String, micDeviceKind: InputDeviceKind,
         systemDeviceName: String, systemDeviceKind: InputDeviceKind, sampleRate: Int) {
        self.micName = micDeviceName
        self.micKind = micDeviceKind
        self.sysName = systemDeviceName
        self.sysKind = systemDeviceKind
        self.sampleRate = sampleRate
        self.mixingWindowSamples = Int(Double(sampleRate) * 0.050)   // 50ms
    }

    mutating func pushMic(_ samples: [Float]) { micBuf.append(contentsOf: samples); micChunks += 1 }
    mutating func pushSystem(_ samples: [Float]) { sysBuf.append(contentsOf: samples); sysChunks += 1 }

    func hasDataReady() -> Bool {
        micBuf.count >= mixingWindowSamples || sysBuf.count >= mixingWindowSamples
    }

    mutating func popMixed() -> [Float]? {
        guard hasDataReady() else { return nil }
        let n = mixingWindowSamples
        let mic = Self.take(&micBuf, n)
        let sys = Self.take(&sysBuf, n)
        let micRMS = DSP.rms(mic)
        let systemGain: Float = micRMS > speechThreshold ? systemDucking : 1.0
        let mixed = DSP.mix(DSP.gain(mic, micDucking), DSP.gain(sys, systemGain))
        return DSP.clip(mixed, low: -1.0, high: 1.0)
    }

    private static func take(_ buf: inout [Float], _ n: Int) -> [Float] {
        if buf.count >= n {
            let w = Array(buf.prefix(n)); buf.removeFirst(n); return w
        } else {
            var w = buf; w += [Float](repeating: 0, count: n - w.count); buf.removeAll(); return w
        }
    }

    func micBufferSize() -> Int { micBuf.count }
    func systemBufferSize() -> Int { sysBuf.count }

    func stats() -> (mic: BufferStats, system: BufferStats) {
        let latency = sampleRate > 0 ? Double(mixingWindowSamples) / Double(sampleRate) * 1000 : 0
        return (
            BufferStats(deviceName: micName, deviceKind: micKind, bufferSize: micBuf.count,
                        bufferLatencyMs: latency, chunksReceived: micChunks, gapsDetected: 0, silenceInsertedMs: 0),
            BufferStats(deviceName: sysName, deviceKind: sysKind, bufferSize: sysBuf.count,
                        bufferLatencyMs: latency, chunksReceived: sysChunks, gapsDetected: 0, silenceInsertedMs: 0)
        )
    }
}
