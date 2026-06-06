import Accelerate
import Foundation

/// Kaldi 风格 log-mel filterbank（给 wespeaker/CAM++ 喂特征）。移植自 My-Portrait。
/// 16kHz / 帧长25ms(400) / 帧移10ms(160) / FFT512 / 80 mel(20–8000Hz) / preemph0.97 / Povey窗。
/// 风险：手写复刻 Kaldi DSP，数值精度需真音频回归验证。非 Sendable（持 FFTSetup），由 actor 独占。
final class FbankExtractor {
    private static let sampleRate: Float = 16000
    private static let frameLength = 400
    private static let frameShift = 160
    private static let fftSize = 512
    private static let log2n: vDSP_Length = 9
    private static let numFftBins = 256
    static let numMelBins = 80
    private static let preemph: Float = 0.97
    private static let lowFreq: Float = 20
    private static let highFreq: Float = 8000

    private let window: [Float]
    private let melFilters: [[Float]]
    private let fftSetup: FFTSetup

    init() {
        let n = FbankExtractor.frameLength
        let a = 2.0 * Float.pi / Float(n - 1)
        window = (0..<n).map { powf(0.5 - 0.5 * cosf(a * Float($0)), 0.85) }
        melFilters = FbankExtractor.buildMelFilters()
        fftSetup = vDSP_create_fftsetup(FbankExtractor.log2n, FFTRadix(kFFTRadix2))!
    }
    deinit { vDSP_destroy_fftsetup(fftSetup) }

    private static func mel(_ f: Float) -> Float { 1127.0 * logf(1.0 + f / 700.0) }

    private static func buildMelFilters() -> [[Float]] {
        let melLow = mel(lowFreq), melHigh = mel(highFreq)
        let delta = (melHigh - melLow) / Float(numMelBins + 1)
        let fftBinWidth = sampleRate / Float(fftSize)
        var filters: [[Float]] = []; filters.reserveCapacity(numMelBins)
        for bin in 0..<numMelBins {
            let left = melLow + Float(bin) * delta
            let center = melLow + Float(bin + 1) * delta
            let right = melLow + Float(bin + 2) * delta
            var row = [Float](repeating: 0, count: numFftBins)
            for i in 0..<numFftBins {
                let m = mel(fftBinWidth * Float(i))
                if m > left && m < right {
                    row[i] = m <= center ? (m - left) / (center - left) : (right - m) / (right - center)
                }
            }
            filters.append(row)
        }
        return filters
    }

    /// 16kHz mono float → [num_frames][80] log-mel。样本不足一帧返回空。
    func compute(_ samples: [Float]) -> [[Float]] {
        let total = samples.count
        guard total >= FbankExtractor.frameLength else { return [] }
        let numFrames = 1 + (total - FbankExtractor.frameLength) / FbankExtractor.frameShift
        var result: [[Float]] = []; result.reserveCapacity(numFrames)
        var realp = [Float](repeating: 0, count: FbankExtractor.fftSize / 2)
        var imagp = [Float](repeating: 0, count: FbankExtractor.fftSize / 2)
        var padded = [Float](repeating: 0, count: FbankExtractor.fftSize)

        for f in 0..<numFrames {
            let start = f * FbankExtractor.frameShift
            var frame = Array(samples[start ..< start + FbankExtractor.frameLength])
            var mean: Float = 0
            vDSP_meanv(frame, 1, &mean, vDSP_Length(frame.count))
            var negMean = -mean
            vDSP_vsadd(frame, 1, &negMean, &frame, 1, vDSP_Length(frame.count))
            for i in stride(from: FbankExtractor.frameLength - 1, through: 1, by: -1) {
                frame[i] -= FbankExtractor.preemph * frame[i - 1]
            }
            frame[0] -= FbankExtractor.preemph * frame[0]
            vDSP_vmul(frame, 1, window, 1, &frame, 1, vDSP_Length(FbankExtractor.frameLength))
            for i in 0..<FbankExtractor.fftSize {
                padded[i] = i < FbankExtractor.frameLength ? frame[i] : 0
            }
            let power: [Float] = realp.withUnsafeMutableBufferPointer { rp in
                imagp.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    padded.withUnsafeBufferPointer { pb in
                        pb.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: FbankExtractor.fftSize / 2) { cb in
                            vDSP_ctoz(cb, 2, &split, 1, vDSP_Length(FbankExtractor.fftSize / 2))
                        }
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, FbankExtractor.log2n, FFTDirection(FFT_FORWARD))
                    var pw = [Float](repeating: 0, count: FbankExtractor.numFftBins)
                    pw[0] = (rp[0] * 0.5) * (rp[0] * 0.5)
                    for k in 1..<FbankExtractor.numFftBins {
                        let re = rp[k] * 0.5, im = ip[k] * 0.5
                        pw[k] = re * re + im * im
                    }
                    return pw
                }
            }
            var melFrame = [Float](repeating: 0, count: FbankExtractor.numMelBins)
            for bin in 0..<FbankExtractor.numMelBins {
                var energy: Float = 0
                vDSP_dotpr(melFilters[bin], 1, power, 1, &energy, vDSP_Length(FbankExtractor.numFftBins))
                melFrame[bin] = logf(max(energy, Float.ulpOfOne))
            }
            result.append(melFrame)
        }
        return result
    }
}
