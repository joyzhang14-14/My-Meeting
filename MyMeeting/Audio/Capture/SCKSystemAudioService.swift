import Foundation
import AVFoundation
import ScreenCaptureKit
import CoreMedia
import OSLog

/// SCK 音频输出对象（在 sampleQueue 串行回调，CMSampleBuffer → 16k mono [Float]）。
final class SCKAudioOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var continuation: AsyncStream<[Float]>.Continuation?
    var onStopped: (@Sendable (String) -> Void)?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                       channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?

    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sb.isValid, sb.numSamples > 0 else { return }
        guard let samples = convert(sb), !samples.isEmpty else { return }
        continuation?.yield(samples)
    }

    func stream(_ s: SCStream, didStopWithError error: Error) {
        onStopped?(String(describing: error))
    }

    private func convert(_ sb: CMSampleBuffer) -> [Float]? {
        let r: [Float]?? = try? sb.withAudioBufferList { abl, _ -> [Float]? in
            guard let asbd = sb.formatDescription?.audioStreamBasicDescription else { return nil }
            var asbdVar = asbd
            guard let inFormat = AVAudioFormat(streamDescription: &asbdVar),
                  let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, bufferListNoCopy: abl.unsafePointer, deallocator: nil)
            else { return nil }
            if converter == nil || !(converter!.inputFormat.isEqual(inBuf.format)) {
                converter = AVAudioConverter(from: inBuf.format, to: target)
            }
            guard let converter else { return nil }
            let ratio = target.sampleRate / inBuf.format.sampleRate
            let cap = AVAudioFrameCount(Double(inBuf.frameLength) * ratio) + 256
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return nil }
            var err: NSError?
            let state = ConverterInputState()
            let status = converter.convert(to: out, error: &err) { _, statusPtr in
                if state.consumed { statusPtr.pointee = .noDataNow; return nil }
                state.consumed = true
                statusPtr.pointee = .haveData
                return inBuf
            }
            guard status != .error, err == nil, out.frameLength > 0, let ch = out.floatChannelData else { return nil }
            return Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
        }
        return r ?? nil
    }
}

/// 默认系统音频后端：ScreenCaptureKit（系统混音层，最稳）。
actor SCKSystemAudioService: SystemAudioService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.sck")
    private var stream: SCStream?
    private let output = SCKAudioOutput()
    private let sampleQueue = DispatchQueue(label: "\(AppConstants.bundleID).sysaudio.sck", qos: .userInitiated)
    private var restartTask: Task<Void, Never>?
    private var forwardTask: Task<Void, Never>?
    private var isRunningFlag = false
    private var paused = false
    private var chunkCounter: UInt64 = 0
    private var startUptime: Double = 0

    nonisolated let chunks: AsyncStream<AudioChunk>
    private let chunksContinuation: AsyncStream<AudioChunk>.Continuation
    private let floatStream: AsyncStream<[Float]>
    private let floatContinuation: AsyncStream<[Float]>.Continuation

    init() {
        (chunks, chunksContinuation) = AsyncStream<AudioChunk>.makeStream()
        (floatStream, floatContinuation) = AsyncStream<[Float]>.makeStream()
    }

    var isRunning: Bool { isRunningFlag }
    func setPaused(_ p: Bool) { paused = p }

    func start() async throws {
        guard !isRunningFlag else { return }
        output.continuation = floatContinuation
        output.onStopped = { [weak self] err in Task { await self?.handleStreamStopped(err) } }
        try await buildStream()
        isRunningFlag = true
        startUptime = ProcessInfo.processInfo.systemUptime
        forwardTask = Task { [weak self] in
            guard let self else { return }
            for await samples in self.floatStream {
                await self.emitSamples(samples)
            }
        }
    }

    func stop() async {
        isRunningFlag = false
        restartTask?.cancel(); restartTask = nil
        forwardTask?.cancel(); forwardTask = nil
        output.onStopped = nil
        output.continuation = nil
        if let s = stream { try? await s.stopCapture() }
        stream = nil
    }

    private func emitSamples(_ samples: [Float]) {
        guard isRunningFlag, !paused else { return }
        chunkCounter += 1
        let ts = ProcessInfo.processInfo.systemUptime - startUptime
        chunksContinuation.yield(AudioChunk(samples: samples, sampleRate: 16_000, timestamp: ts,
                                            chunkID: chunkCounter, deviceType: .system))
    }

    private func buildStream() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw AudioError.streamFailed("no SCK display")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.sampleRate = 48_000
        cfg.channelCount = 2
        cfg.excludesCurrentProcessAudio = true
        cfg.width = 2; cfg.height = 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        cfg.showsCursor = false
        cfg.queueDepth = 5

        let s = SCStream(filter: filter, configuration: cfg, delegate: output)
        try s.addStreamOutput(output, type: .audio, sampleHandlerQueue: sampleQueue)
        try await s.startCapture()
        stream = s
    }

    private func handleStreamStopped(_ err: String) {
        guard isRunningFlag else { return }
        log.warning("SCK stream stopped: \(err, privacy: .public); will rebuild")
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, await self.isRunning else { return }
            await self.rebuild()
        }
    }

    private func rebuild() async {
        if let s = stream { try? await s.stopCapture() }
        stream = nil
        do { try await buildStream() }
        catch { log.error("SCK rebuild failed: \(error.localizedDescription, privacy: .public)") }
    }
}
