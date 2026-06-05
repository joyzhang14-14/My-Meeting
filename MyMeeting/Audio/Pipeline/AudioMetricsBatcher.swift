import Foundation

struct AudioMetric: Sendable {
    var timestamp: ContinuousClock.Instant
    var chunkID: UInt64
    var sampleCount: Int
    var durationMs: Double
    var averageLevel: Float
}

struct AudioMetricsSummary: Sendable {
    var totalChunks: Int
    var totalSamples: Int
    var totalDurationMs: Double
    var averageLevel: Float
    var timespan: Duration
    var chunksPerSecond: Double
}

/// 指标批处理（收集每块指标但不逐块打日志）。对应 batch_processor.rs。
actor AudioMetricsBatcher {
    private let batchSize = 50
    private let timeout: Duration = .seconds(5)
    private var batch: [AudioMetric] = []
    private var summariesStore: [AudioMetricsSummary] = []
    private var lastProcess = ContinuousClock.now

    init() {}

    func addMetric(chunkID: UInt64, sampleCount: Int, durationMs: Double, averageLevel: Float) {
        batch.append(AudioMetric(timestamp: .now, chunkID: chunkID, sampleCount: sampleCount,
                                 durationMs: durationMs, averageLevel: averageLevel))
        if batch.count >= batchSize || ContinuousClock.now - lastProcess >= timeout {
            flushBatch()
        }
    }

    func summaries() async -> [AudioMetricsSummary] { summariesStore }
    func clearSummaries() async { summariesStore.removeAll() }

    private func flushBatch() {
        guard !batch.isEmpty else { return }
        let totalChunks = batch.count
        let totalSamples = batch.reduce(0) { $0 + $1.sampleCount }
        let totalDurationMs = batch.reduce(0) { $0 + $1.durationMs }
        let avgLevel = batch.reduce(Float(0)) { $0 + $1.averageLevel } / Float(totalChunks)
        let span = batch.first!.timestamp.duration(to: batch.last!.timestamp)
        let seconds = Double(span.components.seconds) + Double(span.components.attoseconds) / 1e18
        let cps = seconds > 0 ? Double(totalChunks) / seconds : 0
        summariesStore.append(AudioMetricsSummary(
            totalChunks: totalChunks, totalSamples: totalSamples, totalDurationMs: totalDurationMs,
            averageLevel: avgLevel, timespan: span, chunksPerSecond: cps))
        batch.removeAll(keepingCapacity: true)
        lastProcess = .now
    }
}
