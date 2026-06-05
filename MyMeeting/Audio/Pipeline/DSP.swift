import Foundation
import Accelerate

/// vDSP 工具箱（对应 audio_processing.rs；重采样/mono/文件写出已移交 §5/§7）。
enum DSP {
    static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var result: Float = 0
        vDSP_rmsqv(samples, 1, &result, vDSP_Length(samples.count))
        return result
    }

    static func peak(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var result: Float = 0
        vDSP_maxmgv(samples, 1, &result, vDSP_Length(samples.count))
        return result
    }

    /// 等长两路相加（不等长由调用方先补零）。
    static func mix(_ a: [Float], _ b: [Float]) -> [Float] {
        let n = min(a.count, b.count)
        guard n > 0 else { return [] }
        var out = [Float](repeating: 0, count: n)
        vDSP_vadd(a, 1, b, 1, &out, 1, vDSP_Length(n))
        return out
    }

    static func gain(_ samples: [Float], _ scalar: Float) -> [Float] {
        guard !samples.isEmpty else { return [] }
        var s = scalar
        var out = [Float](repeating: 0, count: samples.count)
        vDSP_vsmul(samples, 1, &s, &out, 1, vDSP_Length(samples.count))
        return out
    }

    static func clip(_ samples: [Float], low: Float, high: Float) -> [Float] {
        guard !samples.isEmpty else { return [] }
        var lo = low, hi = high
        var out = [Float](repeating: 0, count: samples.count)
        vDSP_vclip(samples, 1, &lo, &hi, &out, 1, vDSP_Length(samples.count))
        return out
    }

    /// 静态 RMS+Peak 归一化（工具函数，实时不走）。
    static func normalizeV2(_ audio: [Float]) -> [Float] {
        guard !audio.isEmpty else { return audio }
        let r = rms(audio), p = peak(audio)
        guard r > 0, p > 0 else { return audio }
        let scale = max(min(0.9 / r, 0.95 / p), 1.5)
        var out = gain(audio, scale)
        for i in out.indices {
            let x = out[i]
            if x > 0.95 { out[i] = 0.95 + (x - 0.95) * 0.05 }
            else if x < -0.95 { out[i] = -0.95 + (x + 0.95) * 0.05 }
        }
        return out
    }
}

/// 一阶 IIR 高通（去隆隆）。
struct HighPassFilter {
    private let alpha: Float
    private var prevInput: Float = 0
    private var prevOutput: Float = 0
    private var hasPrev = false

    init(sampleRate: Int, cutoffHz: Float) {
        let rc = 1 / (2 * Float.pi * cutoffHz)
        let dt = 1 / Float(sampleRate)
        alpha = rc / (rc + dt)
    }

    mutating func process(_ samples: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: samples.count)
        for i in samples.indices {
            let x = samples[i]
            if !hasPrev { out[i] = x; prevInput = x; prevOutput = x; hasPrev = true; continue }
            let y = alpha * (prevOutput + x - prevInput)
            out[i] = y; prevInput = x; prevOutput = y
        }
        return out
    }

    mutating func reset() { prevInput = 0; prevOutput = 0; hasPrev = false }
}

/// 简化真峰限幅器（-1 dBTP，逐样本钳；前瞻精确复刻非必需，常量照搬）。
struct TruePeakLimiter {
    private let limit: Float = Float(pow(10.0, -1.0 / 20.0))
    init(sampleRate: Int) {}
    mutating func process(_ samples: [Float]) -> [Float] {
        var out = samples
        for i in out.indices {
            let a = abs(out[i])
            if a > limit { out[i] = out[i] / a * limit }
        }
        return out
    }
}

/// EBU R128 响度归一化（vDSP 近似，非基线精确；目标 -23 LUFS）。
struct LoudnessNormalizer {
    private let targetLUFS: Float = -23.0
    private let analyzeChunkSize = 512
    private var limiter: TruePeakLimiter
    private var buffer: [Float] = []
    private var gainLinear: Float = 1.0

    init(channels: Int, sampleRate: Int) {
        limiter = TruePeakLimiter(sampleRate: sampleRate)
    }

    mutating func normalizeLoudness(_ samples: [Float]) -> [Float] {
        buffer.append(contentsOf: samples)
        while buffer.count >= analyzeChunkSize {
            let block = Array(buffer.prefix(analyzeChunkSize))
            buffer.removeFirst(analyzeChunkSize)
            let r = DSP.rms(block)
            if r > 0 {
                let currentLUFS = 20 * log10(r)
                if currentLUFS.isFinite, currentLUFS < 0 {
                    gainLinear = Float(pow(10.0, Double(targetLUFS - currentLUFS) / 20.0))
                }
            }
        }
        return limiter.process(DSP.gain(samples, gainLinear))
    }
}

/// 降噪（可选，默认关闭：rnnoiseApplyEnabled=false）。当前为透传。
struct NoiseSuppressor {
    init(sampleRate: Int) throws {}
    mutating func process(_ samples: [Float]) -> [Float] { samples }
    func bufferedSamples() -> Int { 0 }
    mutating func flush() -> [Float] { [] }
}
