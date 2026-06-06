import Foundation

/// 一段连续语音 + 音色向量 + 局部说话人标签。移植自 My-Portrait。
struct SpeakerSpeechSegment {
    var start: Double
    var end: Double
    var samples: [Float]
    var localSpeaker: Int
    var embedding: [Float]
}

/// 一次 diarize 内的临时说话人聚类（内存，给 chunk 内语音段打局部 id）。
final class EmbeddingManager {
    private var speakers: [Int: [Float]] = [:]
    private var nextId = 1
    private let maxSpeakers: Int
    init(maxSpeakers: Int = Int.max) { self.maxSpeakers = maxSpeakers }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 0 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in 0..<a.count { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
        let denom = na.squareRoot() * nb.squareRoot()
        return denom > 0 ? dot / denom : 0
    }
    func searchSpeaker(embedding: [Float], threshold: Float) -> Int {
        var bestId: Int?, bestSim = threshold
        for (id, emb) in speakers {
            let sim = Self.cosine(embedding, emb)
            if sim > bestSim { bestId = id; bestSim = sim }
        }
        if let id = bestId { return id }
        if speakers.count < maxSpeakers {
            let id = nextId; nextId += 1; speakers[id] = embedding; return id
        }
        if let closest = closestSpeaker(embedding) { return closest }
        let id = nextId; nextId += 1; speakers[id] = embedding; return id
    }
    private func closestSpeaker(_ embedding: [Float]) -> Int? {
        var bestId: Int?, bestSim = -Float.greatestFiniteMagnitude
        for (id, emb) in speakers {
            let sim = Self.cosine(embedding, emb)
            if sim > bestSim { bestId = id; bestSim = sim }
        }
        return bestId
    }
}

/// 把一段音频切成多个说话人语音段：pyannote 逐 10s 窗 → 每帧 argmax（0=静音）→ 截段抽向量 → 局部聚类 → 相邻同人合并。
enum SpeakerSegmenter {
    private static let frameSize = 270
    private static let frameStart = 721
    private static let clusterThreshold: Float = 0.45
    private static let minSegmentSamples = 1600

    static func segments(samples: [Float], sampleRate: Int,
                         segmentation: SpeakerSegmentationModel,
                         embedding: SpeakerEmbeddingExtractor,
                         manager: EmbeddingManager) -> [SpeakerSpeechSegment] {
        guard !samples.isEmpty else { return [] }
        let windowSize = sampleRate * 10
        var padded = samples
        let rem = samples.count % windowSize
        if rem != 0 { padded.append(contentsOf: [Float](repeating: 0, count: windowSize - rem)) }

        var offset = frameStart
        var startOffset = 0.0
        var isSpeeching = false
        var current: SpeakerSpeechSegment?
        var result: [SpeakerSpeechSegment] = []
        var pos = 0
        while pos < padded.count {
            let end = min(pos + windowSize, padded.count)
            let window = Array(padded[pos..<end])
            let frames = (try? segmentation.process(window: window)) ?? []
            for classes in frames {
                let speech = argmax(classes) != 0
                if speech {
                    if !isSpeeching { startOffset = Double(offset); isSpeeching = true }
                } else if isSpeeching {
                    if let seg = makeSegment(startOffset: startOffset, offset: offset, sampleRate: sampleRate,
                                             samples: samples, padded: padded, embedding: embedding, manager: manager) {
                        if var prev = current {
                            if prev.localSpeaker == seg.localSpeaker {
                                if seg.samples.count > prev.samples.count { prev.embedding = seg.embedding }
                                prev.end = seg.end
                                prev.samples.append(contentsOf: seg.samples)
                                current = prev
                            } else { result.append(prev); current = seg }
                        } else { current = seg }
                    }
                    isSpeeching = false
                }
                offset += frameSize
            }
            pos += windowSize
        }
        if let last = current { result.append(last) }
        return result
    }

    private static func argmax(_ v: [Float]) -> Int {
        guard !v.isEmpty else { return 0 }
        var bestIdx = 0, best = v[0]
        for i in 1..<v.count where v[i] > best { best = v[i]; bestIdx = i }
        return bestIdx
    }

    private static func makeSegment(startOffset: Double, offset: Int, sampleRate: Int,
                                    samples: [Float], padded: [Float],
                                    embedding: SpeakerEmbeddingExtractor, manager: EmbeddingManager) -> SpeakerSpeechSegment? {
        let start = startOffset / Double(sampleRate)
        let end = Double(offset) / Double(sampleRate)
        let floorIdx = samples.count > minSegmentSamples ? samples.count - minSegmentSamples : 0
        let startIdx = Int(min(start * Double(sampleRate), Double(floorIdx)))
        var endIdx = Int(min(end * Double(sampleRate), Double(samples.count)))
        guard endIdx > startIdx else { return nil }
        let segmentSamples: [Float]
        if endIdx - startIdx < minSegmentSamples {
            let diff = minSegmentSamples - (endIdx - startIdx)
            if endIdx + diff <= padded.count { endIdx += diff; segmentSamples = Array(padded[startIdx..<endIdx]) }
            else if startIdx >= diff { segmentSamples = Array(padded[(startIdx - diff)..<endIdx]) }
            else { var v = Array(padded[startIdx..<endIdx]); v.append(contentsOf: [Float](repeating: 0, count: minSegmentSamples - v.count)); segmentSamples = v }
        } else { segmentSamples = Array(padded[startIdx..<endIdx]) }
        guard let emb = embedding.embed(segmentSamples) else { return nil }
        let speaker = manager.searchSpeaker(embedding: emb, threshold: clusterThreshold)
        return SpeakerSpeechSegment(start: start, end: end, samples: segmentSamples, localSpeaker: speaker, embedding: emb)
    }
}
