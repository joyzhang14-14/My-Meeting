import Foundation
import AVFoundation
import ScreenCaptureKit
import CoreMedia
import OSLog

/// SCK 音频输出对象（在 sampleQueue 串行回调，CMSampleBuffer → 48k mono [Float]）。
/// 同时处理系统音(.audio)与麦克风(.microphone，macOS 15+)，用 isMic 区分回流。
final class SCKAudioOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// (isMic, samples)：true=麦克风，false=系统音。
    var continuation: AsyncStream<(Bool, [Float])>.Continuation?
    var onStopped: (@Sendable (String) -> Void)?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                       channels: 1, interleaved: false)!
    private var sysConverter: AVAudioConverter?
    private var micConverter: AVAudioConverter?

    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        let isMic: Bool
        if #available(macOS 15.0, *), type == .microphone { isMic = true }
        else if type == .audio { isMic = false }
        else { return }
        guard sb.isValid, sb.numSamples > 0 else { return }
        guard let samples = convert(sb, isMic: isMic), !samples.isEmpty else { return }
        continuation?.yield((isMic, samples))
    }

    func stream(_ s: SCStream, didStopWithError error: Error) {
        onStopped?(String(describing: error))
    }

    private func convert(_ sb: CMSampleBuffer, isMic: Bool) -> [Float]? {
        let r: [Float]?? = try? sb.withAudioBufferList { abl, _ -> [Float]? in
            guard let asbd = sb.formatDescription?.audioStreamBasicDescription else { return nil }
            var asbdVar = asbd
            guard let inFormat = AVAudioFormat(streamDescription: &asbdVar),
                  let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, bufferListNoCopy: abl.unsafePointer, deallocator: nil)
            else { return nil }
            // 麦克风/系统音格式不同，各自缓存一个 converter，避免互相重建抖动。
            var conv = isMic ? micConverter : sysConverter
            if conv == nil || !(conv!.inputFormat.isEqual(inBuf.format)) {
                conv = AVAudioConverter(from: inBuf.format, to: target)
                if isMic { micConverter = conv } else { sysConverter = conv }
            }
            guard let converter = conv else { return nil }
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
/// macOS 15+ 可在同一条流里同时抓麦克风（captureMicrophone），避开 AVAudioEngine+SCK 并发冲突。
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
    private var captureMic = false              // 是否在同一条流里抓麦克风

    nonisolated let chunks: AsyncStream<AudioChunk>
    private let chunksContinuation: AsyncStream<AudioChunk>.Continuation
    private let floatStream: AsyncStream<(Bool, [Float])>
    private let floatContinuation: AsyncStream<(Bool, [Float])>.Continuation

    init() {
        (chunks, chunksContinuation) = AsyncStream<AudioChunk>.makeStream()
        (floatStream, floatContinuation) = AsyncStream<(Bool, [Float])>.makeStream()
    }

    var isRunning: Bool { isRunningFlag }
    func setPaused(_ p: Bool) { paused = p }

    /// 在 start() 前调用：让这条 SCK 流同时抓麦克风。
    func setCaptureMicrophone(_ on: Bool) { captureMic = on }

    func start() async throws {
        guard !isRunningFlag else { return }
        output.continuation = floatContinuation
        output.onStopped = { [weak self] err in Task { await self?.handleStreamStopped(err) } }
        try await buildStream()
        isRunningFlag = true
        startUptime = ProcessInfo.processInfo.systemUptime
        forwardTask = Task { [weak self] in
            guard let self else { return }
            for await (isMic, samples) in self.floatStream {
                await self.emitSamples(isMic: isMic, samples)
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

    private func emitSamples(isMic: Bool, _ samples: [Float]) {
        guard isRunningFlag, !paused else { return }
        chunkCounter += 1
        let ts = ProcessInfo.processInfo.systemUptime - startUptime
        chunksContinuation.yield(AudioChunk(samples: samples, sampleRate: 48_000, timestamp: ts,
                                            chunkID: chunkCounter,
                                            deviceType: isMic ? .microphone : .system))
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
        if captureMic, #available(macOS 15.0, *) {
            cfg.captureMicrophone = true          // 同一条流抓麦克风（默认输入设备）
        }

        let s = SCStream(filter: filter, configuration: cfg, delegate: output)
        try s.addStreamOutput(output, type: .audio, sampleHandlerQueue: sampleQueue)
        if captureMic, #available(macOS 15.0, *) {
            try s.addStreamOutput(output, type: .microphone, sampleHandlerQueue: sampleQueue)
        }
        try await s.startCapture()
        stream = s
        log.notice("SCK stream started (captureMic=\(self.captureMic))")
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
