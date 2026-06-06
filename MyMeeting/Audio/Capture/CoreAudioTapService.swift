import Foundation
import CoreAudio
import AudioToolbox
import OSLog

/// 备选系统音频后端：Core Audio process tap（低延迟直采，MONO）。
/// 含全零检测自动回退 SCK（奠基铁律 #3）。具体指针管理待 Xcode 实测确认。
actor CoreAudioTapService: SystemAudioService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.catap")
    private var tapID: AudioObjectID = 0
    private var aggregateID: AudioDeviceID = 0
    private var ioProcID: AudioDeviceIOProcID?
    private var tapSampleRate: Double = 48_000
    private var isRunningFlag = false
    private var paused = false
    private var chunkCounter: UInt64 = 0
    private var startUptime: Double = 0
    private var allZeroWindowCount = 0
    private var pending: [Float] = []
    private var fallbackHandler: (@Sendable () -> Void)?
    private var forwardTask: Task<Void, Never>?

    nonisolated let chunks: AsyncStream<AudioChunk>
    private let chunksContinuation: AsyncStream<AudioChunk>.Continuation
    private let floatStream: AsyncStream<[Float]>
    private let floatContinuation: AsyncStream<[Float]>.Continuation
    private nonisolated let ioQueue = DispatchQueue(label: "\(AppConstants.bundleID).catap.io", qos: .userInitiated)

    init() {
        (chunks, chunksContinuation) = AsyncStream<AudioChunk>.makeStream()
        (floatStream, floatContinuation) = AsyncStream<[Float]>.makeStream()
    }

    var isRunning: Bool { isRunningFlag }
    func setPaused(_ p: Bool) { paused = p }
    func setFallbackHandler(_ h: @escaping @Sendable () -> Void) { fallbackHandler = h }

    func start() async throws {
        guard !isRunningFlag else { return }
        try setupTapAndAggregate()
        isRunningFlag = true
        startUptime = ProcessInfo.processInfo.systemUptime
        forwardTask = Task { [weak self] in
            guard let self else { return }
            for await s in self.floatStream { await self.ingest(s) }
        }
    }

    func stop() async {
        isRunningFlag = false
        forwardTask?.cancel(); forwardTask = nil
        if let proc = ioProcID {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
            ioProcID = nil
        }
        if aggregateID != 0 { AudioHardwareDestroyAggregateDevice(aggregateID); aggregateID = 0 }
        if tapID != 0 { AudioHardwareDestroyProcessTap(tapID); tapID = 0 }
        pending.removeAll()
    }

    private func setupTapAndAggregate() throws {
        let outID = try CoreAudioDevice.defaultOutputDeviceID()
        let outUID = try CoreAudioDevice.uid(of: outID)

        let desc = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        desc.isPrivate = true
        desc.isExclusive = false

        var tap: AudioObjectID = 0
        let st = AudioHardwareCreateProcessTap(desc, &tap)
        guard st == noErr else { throw AudioError.streamFailed("CreateProcessTap \(st)") }
        tapID = tap

        // 读 tap 真实格式
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = CoreAudioDevice.address(kAudioTapPropertyFormat)
        if AudioObjectGetPropertyData(tapID, &fmtAddr, 0, nil, &size, &asbd) == noErr, asbd.mSampleRate > 0 {
            tapSampleRate = asbd.mSampleRate
        }

        // 聚合设备：只放 tap_list，不放 sub_device_list（避免回声）
        let aggUID = UUID().uuidString
        let tapUID = desc.uuid.uuidString
        let dict: [String: Any] = [
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceNameKey: "mymeeting-audio-tap",
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID]],
        ]
        var agg: AudioDeviceID = 0
        let as1 = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg)
        guard as1 == noErr else { throw AudioError.streamFailed("CreateAggregateDevice \(as1)") }
        aggregateID = agg

        let cont = floatContinuation
        var proc: AudioDeviceIOProcID?
        let cs = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, ioQueue) { _, inInputData, _, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard let buf = abl.first, let mData = buf.mData else { return }
            let count = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            guard count > 0 else { return }
            let ptr = mData.assumingMemoryBound(to: Float.self)
            cont.yield(Array(UnsafeBufferPointer(start: ptr, count: count)))
        }
        guard cs == noErr, let proc else { throw AudioError.streamFailed("CreateIOProc \(cs)") }
        ioProcID = proc
        let ss = AudioDeviceStart(aggregateID, proc)
        guard ss == noErr else { throw AudioError.streamFailed("AudioDeviceStart \(ss)") }
    }

    private func ingest(_ samples: [Float]) async {
        // 全零检测（近似全零阈值 1e-7；累计约数秒触发回退）
        var sum: Float = 0
        for s in samples { sum += s * s }
        let rms = samples.isEmpty ? 0 : (sum / Float(samples.count)).squareRoot()
        if rms < 1e-7 { allZeroWindowCount += 1 } else { allZeroWindowCount = 0 }
        if allZeroWindowCount >= 200 {
            log.warning("Core Audio tap delivering all-zero — falling back to ScreenCaptureKit")
            allZeroWindowCount = 0
            await stop()
            fallbackHandler?()
            return
        }
        pending.append(contentsOf: samples)
        while pending.count >= 1024 {
            let chunk = Array(pending.prefix(1024))
            pending.removeFirst(1024)
            emit(chunk)
        }
    }

    private func emit(_ samples: [Float]) {
        guard isRunningFlag, !paused else { return }
        chunkCounter += 1
        let ts = ProcessInfo.processInfo.systemUptime - startUptime
        chunksContinuation.yield(AudioChunk(samples: samples, sampleRate: Int(tapSampleRate),
                                            timestamp: ts, chunkID: chunkCounter, deviceType: .system))
    }
}
