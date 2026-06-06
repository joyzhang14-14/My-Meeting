import Accelerate
import Foundation

/// 转录前音频预处理（移植自 My-Portrait，复刻 screenpipe normalize_v2 + filter_music + spectral_subtract）。
/// 用在转录路径（处理完整 segment 缓冲，16kHz mono）：归一化让安静会议电平一致、谱减去底噪、可选滤背景音乐。
enum AudioPreprocessor {

    /// 归一化 →（可选）音乐过滤。
    /// 注：原 screenpipe 谱减降噪经审查为 no-op（标量噪声功率 vs vDSP 缩放后的 bin 功率量纲不匹配，gain≈1），
    /// 已移除该无效且耗 CPU 的步骤；如需真降噪需改逐频段噪声谱估计（后续）。
    static func process(_ samples: [Float], filterMusic: Bool) -> [Float] {
        var out = normalizeV2(samples)
        if filterMusic { filterMusicFrames(&out) }
        return out
    }

    // MARK: - normalize_v2（RMS 0.2 / 峰值 0.95，取较小缩放比保留动态）

    static func normalizeV2(_ audio: [Float]) -> [Float] {
        guard !audio.isEmpty else { return audio }
        var rms: Float = 0; vDSP_rmsqv(audio, 1, &rms, vDSP_Length(audio.count))
        var peak: Float = 0; vDSP_maxmgv(audio, 1, &peak, vDSP_Length(audio.count))
        guard rms > .ulpOfOne, peak > .ulpOfOne else { return audio }
        var scale = min(0.2 / rms, 0.95 / peak)
        var out = [Float](repeating: 0, count: audio.count)
        vDSP_vsmul(audio, 1, &scale, &out, 1, vDSP_Length(audio.count))
        return out
    }

    // MARK: - 音乐过滤

    private static let windowSize = 8000           // 0.5s @ 16kHz
    private static let numSubFrames = 10
    private static let silenceThreshold: Float = 0.01
    private static let evrThreshold: Float = 0.30
    private static let zcrVarThreshold: Float = 0.04
    private static let sfVetoThreshold: Float = 0.70
    private static let voteMajority = 3
    private static let voteWindow = 5

    static func filterMusicFrames(_ audio: inout [Float]) {
        guard audio.count >= windowSize else { return }
        let numWindows = audio.count / windowSize
        var candidates = [Bool](repeating: false, count: numWindows)
        for i in 0..<numWindows {
            candidates[i] = isMusicCandidate(Array(audio[i * windowSize ..< (i + 1) * windowSize]))
        }
        var confirmed = [Bool](repeating: false, count: numWindows)
        for i in 0..<numWindows {
            let lo = i >= voteWindow / 2 ? i - voteWindow / 2 : 0
            let hi = min(i + voteWindow / 2 + 1, numWindows)
            confirmed[i] = candidates[lo..<hi].filter { $0 }.count >= voteMajority
        }
        for i in 0..<numWindows where confirmed[i] {
            for j in i * windowSize ..< (i + 1) * windowSize { audio[j] = 0 }
        }
    }

    private static func isMusicCandidate(_ window: [Float]) -> Bool {
        if rms(window) < silenceThreshold { return false }
        return spectralFlatness(window) < sfVetoThreshold
            && energyVarianceRatio(window) < evrThreshold
            && zcrVariance(window) < zcrVarThreshold
    }

    private static func rms(_ s: [Float]) -> Float {
        guard !s.isEmpty else { return 0 }
        var r: Float = 0; vDSP_rmsqv(s, 1, &r, vDSP_Length(s.count)); return r
    }

    private static func energyVarianceRatio(_ samples: [Float]) -> Float {
        let sub = samples.count / numSubFrames
        guard sub > 0 else { return 1.0 }
        let rmsValues = (0..<numSubFrames).map { i -> Float in
            rms(Array(samples[i * sub ..< min(i * sub + sub, samples.count)]))
        }
        let mean = rmsValues.reduce(0, +) / Float(rmsValues.count)
        guard mean > 0 else { return 1.0 }
        let variance = rmsValues.reduce(Float(0)) { $0 + ($1 - mean) * ($1 - mean) } / Float(rmsValues.count)
        return variance.squareRoot() / mean
    }

    private static func zcrVariance(_ samples: [Float]) -> Float {
        let sub = samples.count / numSubFrames
        guard sub >= 2 else { return 1.0 }
        let zcr = (0..<numSubFrames).map { i -> Float in
            let start = i * sub, end = min(start + sub, samples.count)
            var crossings = 0
            for k in (start + 1)..<end where (samples[k - 1] >= 0) != (samples[k] >= 0) { crossings += 1 }
            return Float(crossings) / Float(max(1, end - start - 1))
        }
        let mean = zcr.reduce(0, +) / Float(zcr.count)
        let variance = zcr.reduce(Float(0)) { $0 + ($1 - mean) * ($1 - mean) } / Float(zcr.count)
        return variance.squareRoot()
    }

    // MARK: - 谱减法降噪（FFT twiddle 表跨段复用，带能量护栏异常退回原帧）

    nonisolated(unsafe) private static let fftSetupLog2n11 = vDSP_create_fftsetup(11, FFTRadix(kFFTRadix2))
    nonisolated(unsafe) private static let fftSetupLog2n12 = vDSP_create_fftsetup(12, FFTRadix(kFFTRadix2))

    private static func spectralSubtract(_ audio: [Float]) -> [Float] {
        let frameSize = 1600, fftSize = 2048
        let log2n: vDSP_Length = 11
        guard audio.count >= frameSize, let setup = Self.fftSetupLog2n11 else { return audio }
        let numFrames = audio.count / frameSize
        var noisePower = Float.greatestFiniteMagnitude
        for f in 0..<numFrames {
            var p: Float = 0
            for i in (f * frameSize)..<((f + 1) * frameSize) { p += audio[i] * audio[i] }
            noisePower = min(noisePower, p / Float(frameSize))
        }
        guard noisePower > 0, noisePower.isFinite else { return audio }
        var out = audio
        for f in 0..<numFrames {
            let start = f * frameSize
            let frame = Array(audio[start..<(start + frameSize)])
            if let processed = subtractFrame(frame, fftSize: fftSize, log2n: log2n, setup: setup, noisePower: noisePower) {
                for i in 0..<frameSize { out[start + i] = processed[i] }
            }
        }
        return out
    }

    private static func subtractFrame(_ frame: [Float], fftSize: Int, log2n: vDSP_Length,
                                      setup: FFTSetup, noisePower: Float) -> [Float]? {
        let half = fftSize / 2
        var padded = frame + [Float](repeating: 0, count: fftSize - frame.count)
        var realp = [Float](repeating: 0, count: half)
        var imagp = [Float](repeating: 0, count: half)
        var result: [Float] = []
        realp.withUnsafeMutableBufferPointer { rp in
            imagp.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                padded.withUnsafeMutableBufferPointer { pb in
                    pb.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cb in
                        vDSP_ctoz(cb, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                for k in 0..<half {
                    let re = rp[k], im = ip[k]
                    let power = re * re + im * im
                    let gain: Float = power > 0 ? max(0, 1 - noisePower / power).squareRoot() : 0
                    rp[k] = re * gain; ip[k] = im * gain
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
                var outReal = [Float](repeating: 0, count: fftSize)
                outReal.withUnsafeMutableBufferPointer { ob in
                    ob.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cb in
                        vDSP_ztoc(&split, 1, cb, 2, vDSP_Length(half))
                    }
                }
                var scale = Float(1.0 / (2.0 * Double(fftSize)))
                vDSP_vsmul(outReal, 1, &scale, &outReal, 1, vDSP_Length(fftSize))
                result = Array(outReal[0..<frame.count])
            }
        }
        guard result.allSatisfy({ $0.isFinite }) else { return nil }
        var inEnergy: Float = 0, outEnergy: Float = 0
        vDSP_svesq(frame, 1, &inEnergy, vDSP_Length(frame.count))
        vDSP_svesq(result, 1, &outEnergy, vDSP_Length(result.count))
        guard outEnergy <= inEnergy * 2 + .ulpOfOne else { return nil }
        return result
    }

    private static func spectralFlatness(_ window: [Float]) -> Float {
        let n = 4096
        guard window.count >= n, let setup = Self.fftSetupLog2n12 else { return 1.0 }
        let log2n: vDSP_Length = 12
        let slice = Array(window[0..<n])
        var realp = [Float](repeating: 0, count: n / 2)
        var imagp = [Float](repeating: 0, count: n / 2)
        var mags = [Float](repeating: 0, count: n / 2)
        realp.withUnsafeMutableBufferPointer { rp in
            imagp.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                slice.withUnsafeBufferPointer { sb in
                    sb.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { cb in
                        vDSP_ctoz(cb, 2, &split, 1, vDSP_Length(n / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                for k in 1..<(n / 2) {
                    let re = rp[k] * 0.5, im = ip[k] * 0.5
                    mags[k] = (re * re + im * im).squareRoot()
                }
            }
        }
        let valid = Array(mags[1...])
        let arith = valid.reduce(0, +) / Float(valid.count)
        guard arith > 0 else { return 1.0 }
        let logSum = valid.reduce(Float(0)) { $0 + Foundation.log(max($1, 1e-10)) }
        let geo = Foundation.exp(logSum / Float(valid.count))
        return min(max(geo / arith, 0), 1)
    }
}
