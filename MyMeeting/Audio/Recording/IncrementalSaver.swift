import Foundation
import AVFoundation
import OSLog

struct AudioRecoveryStatus: Codable, Sendable {
    var status: String                  // "success" | "partial" | "failed" | "none"
    var chunkCount: UInt32
    var estimatedDurationSeconds: Double
    var audioFilePath: String?
    var message: String
}

enum IncrementalSaverError: Error { case noCheckpoints, writeFailed(String) }

/// 增量音频保存（30s checkpoint）+ 崩溃恢复（AVAudioFile 合并）。落盘 Float32 PCM → CAF。
actor IncrementalSaver {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.incsaver")
    private var checkpointBuffer: [Float] = []
    private let checkpointIntervalSamples: Int
    private var checkpointCount: UInt32 = 0
    private let checkpointsDir: URL
    private let meetingFolder: URL
    private let sampleRate: Int

    init(meetingFolder: URL, sampleRate: Int) throws {
        self.meetingFolder = meetingFolder
        self.sampleRate = sampleRate
        self.checkpointIntervalSamples = sampleRate * 30
        self.checkpointsDir = meetingFolder.appendingPathComponent(".checkpoints", isDirectory: true)
        if !FileManager.default.fileExists(atPath: checkpointsDir.path) {
            try FileManager.default.createDirectory(at: checkpointsDir, withIntermediateDirectories: true)
        }
    }

    func addChunk(_ chunk: AudioChunk) throws {
        checkpointBuffer.append(contentsOf: chunk.samples)
        if checkpointBuffer.count >= checkpointIntervalSamples {
            try saveCheckpoint()
        }
    }

    func finalize() async throws -> URL {
        if !checkpointBuffer.isEmpty { try saveCheckpoint() }
        guard checkpointCount > 0 else { throw IncrementalSaverError.noCheckpoints }
        let output = meetingFolder.appendingPathComponent("audio.caf")
        try Self.mergeCheckpoints(dir: checkpointsDir, output: output, sampleRate: sampleRate)
        try? FileManager.default.removeItem(at: checkpointsDir)
        return output
    }

    func getMeetingFolder() -> URL { meetingFolder }
    func getCheckpointCount() -> UInt32 { checkpointCount }

    private func saveCheckpoint() throws {
        guard !checkpointBuffer.isEmpty else { return }
        let name = String(format: "audio_chunk_%03d.caf", checkpointCount)
        let url = checkpointsDir.appendingPathComponent(name)
        try Self.writeCAF(samples: checkpointBuffer, to: url, sampleRate: sampleRate)
        checkpointCount += 1
        checkpointBuffer.removeAll(keepingCapacity: true)
    }

    // MARK: - CAF 读写

    static func cafSettings(sampleRate: Int) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    static func writeCAF(samples: [Float], to url: URL, sampleRate: Int) throws {
        guard !samples.isEmpty else { return }
        let file = try AVAudioFile(forWriting: url, settings: cafSettings(sampleRate: sampleRate),
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(samples.count)),
              let ch = buffer.floatChannelData else {
            throw IncrementalSaverError.writeFailed("buffer alloc")
        }
        samples.withUnsafeBufferPointer { ptr in
            ch[0].update(from: ptr.baseAddress!, count: samples.count)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        try file.write(from: buffer)
    }

    static func mergeCheckpoints(dir: URL, output: URL, sampleRate: Int) throws {
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "caf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { throw IncrementalSaverError.noCheckpoints }
        try? FileManager.default.removeItem(at: output)
        // 输出率取第一个 checkpoint 的真实采样率（保证输入=输出），修复恢复路径硬编码 16k → 回放被拉长。
        let detected = (try? AVAudioFile(forReading: files[0]))?.processingFormat.sampleRate
        let outRate = detected.map { Int($0) } ?? sampleRate
        let outFile = try AVAudioFile(forWriting: output, settings: cafSettings(sampleRate: outRate),
                                      commonFormat: .pcmFormatFloat32, interleaved: false)
        for f in files {
            let inFile = try AVAudioFile(forReading: f)
            let cap = AVAudioFrameCount(inFile.length)
            guard cap > 0, let buf = AVAudioPCMBuffer(pcmFormat: inFile.processingFormat, frameCapacity: cap) else { continue }
            try inFile.read(into: buf)
            try outFile.write(from: buf)
        }
    }

    // MARK: - 崩溃恢复（静态，无需活动会话）

    static func recoverAudioFromCheckpoints(meetingFolder: URL) async -> AudioRecoveryStatus {
        let dir = meetingFolder.appendingPathComponent(".checkpoints", isDirectory: true)
        let cafs = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "caf" } ?? []
        guard !cafs.isEmpty else {
            return AudioRecoveryStatus(status: "none", chunkCount: 0, estimatedDurationSeconds: 0,
                                       audioFilePath: nil, message: "No checkpoints")
        }
        let output = meetingFolder.appendingPathComponent("audio.caf")
        do {
            try mergeCheckpoints(dir: dir, output: output, sampleRate: 16_000)
            return AudioRecoveryStatus(status: "success", chunkCount: UInt32(cafs.count),
                                       estimatedDurationSeconds: Double(cafs.count) * 30.0,
                                       audioFilePath: output.path, message: "Recovered")
        } catch {
            return AudioRecoveryStatus(status: "failed", chunkCount: UInt32(cafs.count),
                                       estimatedDurationSeconds: Double(cafs.count) * 30.0,
                                       audioFilePath: nil, message: "\(error)")
        }
    }

    static func cleanupCheckpoints(meetingFolder: URL) throws {
        let dir = meetingFolder.appendingPathComponent(".checkpoints", isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    static func hasAudioCheckpoints(meetingFolder: URL) -> Bool {
        let dir = meetingFolder.appendingPathComponent(".checkpoints", isDirectory: true)
        let cafs = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "caf" } ?? []
        return !cafs.isEmpty
    }
}
