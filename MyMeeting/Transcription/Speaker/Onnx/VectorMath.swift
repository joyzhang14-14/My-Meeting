import Accelerate
import Foundation

/// 向量数学（声纹归一化 + 余弦相似度）。
enum VectorMath {
    /// 就地 L2 归一化。
    static func l2Normalize(_ v: inout [Float]) {
        var sumSq: Float = 0
        vDSP_svesq(v, 1, &sumSq, vDSP_Length(v.count))
        let norm = sumSq.squareRoot()
        guard norm > .ulpOfOne else { return }
        var inv = 1 / norm
        vDSP_vsmul(v, 1, &inv, &v, 1, vDSP_Length(v.count))
    }

    /// 余弦相似度（两向量已 L2 归一化时即点积）。
    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return dot
    }
}
