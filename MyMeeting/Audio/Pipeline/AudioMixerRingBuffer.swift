import Foundation

/// 环形缓冲对齐（600ms 窗，注释说 50ms 但实为 600ms，以代码为准）。AudioPipeline 内部独占。
struct AudioMixerRingBuffer {
    var micBuffer: ContiguousArray<Float> = []
    var systemBuffer: ContiguousArray<Float> = []
    let windowSizeSamples: Int
    let maxBufferSize: Int

    init(sampleRate: Int) {
        windowSizeSamples = sampleRate * 600 / 1000          // 48k → 28800
        maxBufferSize = windowSizeSamples * 8                 // 窗 ×8
        micBuffer.reserveCapacity(maxBufferSize)
        systemBuffer.reserveCapacity(maxBufferSize)
    }

    mutating func addSamples(_ deviceType: CaptureDeviceType, _ samples: [Float]) {
        switch deviceType {
        case .microphone:
            micBuffer.append(contentsOf: samples)
            if micBuffer.count > maxBufferSize { micBuffer.removeFirst(micBuffer.count - maxBufferSize) }
        case .system:
            systemBuffer.append(contentsOf: samples)
            if systemBuffer.count > maxBufferSize { systemBuffer.removeFirst(systemBuffer.count - maxBufferSize) }
        }
    }

    /// 任一路满窗即可混音（逻辑或）。
    func canMix() -> Bool {
        micBuffer.count >= windowSizeSamples || systemBuffer.count >= windowSizeSamples
    }

    mutating func extractWindow() -> (mic: [Float], system: [Float])? {
        (mic: Self.take(&micBuffer, windowSizeSamples), system: Self.take(&systemBuffer, windowSizeSamples))
    }

    /// 取窗或零填充（零填充而非 last-sample-hold，避免重复伪影）。
    private static func take(_ buf: inout ContiguousArray<Float>, _ windowSizeSamples: Int) -> [Float] {
        if buf.count >= windowSizeSamples {
            let w = Array(buf.prefix(windowSizeSamples))
            buf.removeFirst(windowSizeSamples)
            return w
        } else if !buf.isEmpty {
            var w = Array(buf)
            w += [Float](repeating: 0, count: windowSizeSamples - w.count)
            buf.removeAll(keepingCapacity: true)
            return w
        } else {
            return [Float](repeating: 0, count: windowSizeSamples)
        }
    }
}
