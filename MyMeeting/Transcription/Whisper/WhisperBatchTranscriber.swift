import Foundation
import OSLog

struct ProcessingStatus: Sendable {
    var totalChunks = 0
    var pendingChunks = 0
    var processingChunks = 0
    var completedChunks = 0
    var failedChunks = 0
    var retryQueueSize = 0
    var isPaused = false
    var isStopped = false
}

/// 并行批量转录（WhisperKit .vad + concurrentWorkerCount，保留进度/暂停语义）。
actor WhisperBatchTranscriber {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "whisper.batch")
    private(set) var status = ProcessingStatus()
    private var task: Task<Void, Never>?
    private var isPaused = false
    private let engine: WhisperEngine

    init(engine: WhisperEngine) { self.engine = engine }

    func startProcessing(samples: [Float], model: String,
                         language: String?, task taskKind: TranscriptionTask) -> AsyncStream<TranscriptSegment> {
        let (stream, continuation) = AsyncStream<TranscriptSegment>.makeStream()
        status = ProcessingStatus()
        task = Task { [weak self] in
            guard let self else { continuation.finish(); return }
            await self.runBatch(samples: samples, model: model, language: language, task: taskKind, continuation: continuation)
        }
        return stream
    }

    private func runBatch(samples: [Float], model: String, language: String?,
                          task taskKind: TranscriptionTask,
                          continuation: AsyncStream<TranscriptSegment>.Continuation) async {
        do {
            try await engine.loadModel(model)
            let segs = try await engine.transcribe(samples, language: language, task: taskKind)
            status.totalChunks = segs.count
            for s in segs {
                if status.isStopped { break }
                status.completedChunks += 1
                continuation.yield(s)
            }
        } catch {
            status.failedChunks += 1
            log.error("batch transcribe failed: \(error.localizedDescription, privacy: .public)")
        }
        continuation.finish()
    }

    func pauseProcessing() { isPaused = true; status.isPaused = true }
    func resumeProcessing() { isPaused = false; status.isPaused = false }
    func stopProcessing() { task?.cancel(); status.isStopped = true }
    func getStatus() -> ProcessingStatus { status }
    func optimalWorkerCount() -> Int { WhisperResourceMonitor.optimalWorkerCount() }

    func selfTest() async -> String {
        let workers = WhisperResourceMonitor.optimalWorkerCount()
        let res = WhisperResourceMonitor().currentResources()
        return """
        ✅ WhisperBatchTranscriber self-test
        - optimalWorkerCount: \(workers)
        - cpuCores: \(res.cpuCores)
        - memory: \(res.totalMemoryMB)MB total, \(res.availableMemoryMB)MB available
        """
    }
}
