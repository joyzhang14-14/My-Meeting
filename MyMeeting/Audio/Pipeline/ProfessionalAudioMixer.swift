import Foundation
import Accelerate

/// 实时混音器：直接相加 + 软限幅，无 ducking（零字段）。系统音 ×1.0 不缩放。
struct ProfessionalAudioMixer {
    init(sampleRate: Int) {}

    func mixWindow(_ micWindow: [Float], _ sysWindow: [Float]) -> [Float] {
        let maxLen = max(micWindow.count, sysWindow.count)
        guard maxLen > 0 else { return [] }
        var mic = micWindow
        if mic.count < maxLen { mic += [Float](repeating: 0, count: maxLen - mic.count) }
        var sys = sysWindow
        if sys.count < maxLen { sys += [Float](repeating: 0, count: maxLen - sys.count) }

        var sum = [Float](repeating: 0, count: maxLen)
        vDSP_vadd(mic, 1, sys, 1, &sum, 1, vDSP_Length(maxLen))

        // 留 headroom：双源都有信号时直接相加会削顶（失真 + 抬高静音底→VAD 切不出段）→ ×0.7。
        // 仅单源有信号时（mic/system Off，或某刻只有一方在响）无需缩放 → ×1.0，避免单源录音平白小 30%（VAD 漏切）。
        var micMag: Float = 0, sysMag: Float = 0
        vDSP_maxmgv(mic, 1, &micMag, vDSP_Length(maxLen))
        vDSP_maxmgv(sys, 1, &sysMag, vDSP_Length(maxLen))
        var gain: Float = (micMag > 1e-6 && sysMag > 1e-6) ? 0.7 : 1.0
        vDSP_vsmul(sum, 1, &gain, &sum, 1, vDSP_Length(maxLen))
        var lo: Float = -1.0, hi: Float = 1.0
        var out = [Float](repeating: 0, count: maxLen)
        vDSP_vclip(sum, 1, &lo, &hi, &out, 1, vDSP_Length(maxLen))
        return out
    }
}
