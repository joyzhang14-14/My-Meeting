import Foundation
import AVFoundation
import CoreAudio
import OSLog

/// 临时诊断：直接写 /tmp/mm_capture.log（os_log 在本机读不出）。
func micDiag(_ s: String) {
    let line = s + "\n"
    guard let d = line.data(using: .utf8) else { return }
    let url = URL(fileURLWithPath: "/tmp/mm_capture.log")
    if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); try? fh.write(contentsOf: d); try? fh.close() }
    else { try? d.write(to: url) }
}

/// 一次性消费 token（绕开 Swift 6 闭包内 var 捕获）。
final class ConverterInputState: @unchecked Sendable { var consumed = false }

/// 麦克风 tap 处理器：在 tap 回调（render 队列）上同步转换 16k mono → yield AudioChunk。
/// 转换状态只在 tap 队列触碰；paused/running 由 actor 设置（benign），故 @unchecked Sendable。
final class MicTapProcessor: @unchecked Sendable {
    private let target: AVAudioFormat
    private var converter: AVAudioConverter?
    private let continuation: AsyncStream<AudioChunk>.Continuation
    private let startUptime: Double
    private var counter: UInt64 = 0
    var paused = false
    var running = true

    init(inputFormat: AVAudioFormat, target: AVAudioFormat,
         continuation: AsyncStream<AudioChunk>.Continuation, startUptime: Double) {
        self.target = target
        self.continuation = continuation
        self.startUptime = startUptime
        self.converter = AVAudioConverter(from: inputFormat, to: target)
        micDiag("MicTapProcessor init: converter=\(self.converter == nil ? "NIL!" : "ok") in(sr=\(inputFormat.sampleRate),ch=\(inputFormat.channelCount),fmt=\(inputFormat.commonFormat.rawValue)) target(sr=\(target.sampleRate),ch=\(target.channelCount))")
    }

    private var tapFireCount = 0
    func process(_ buffer: AVAudioPCMBuffer) {
        tapFireCount += 1
        if tapFireCount <= 3 { micDiag("process() called #\(tapFireCount): running=\(running) paused=\(paused) converter=\(converter == nil ? "NIL" : "ok")") }
        guard running, !paused, let converter else { return }
        let outCap = AVAudioFrameCount(Double(buffer.frameLength) * 48_000 / buffer.format.sampleRate) + 256
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCap) else { return }
        var error: NSError?
        let state = ConverterInputState()
        let status = converter.convert(to: output, error: &error) { _, statusPtr in
            if state.consumed { statusPtr.pointee = .noDataNow; return nil }
            state.consumed = true
            statusPtr.pointee = .haveData
            return buffer
        }
        // DIAG: 输入缓冲电平（tap 是否真的在收麦克风音）
        if counter < 3 || counter % 100 == 0 {
            var inRms: Float = 0
            if let ich = buffer.floatChannelData {
                let n = Int(buffer.frameLength); var s: Float = 0
                for i in 0..<n { s += ich[0][i]*ich[0][i] }
                inRms = n > 0 ? (s/Float(n)).squareRoot() : 0
            }
            micDiag("mic tap #\(counter) inFrames=\(buffer.frameLength) inSR=\(buffer.format.sampleRate) inCh=\(buffer.format.channelCount) inRMS=\(inRms) outFrames=\(output.frameLength) status=\(status.rawValue)")
        }
        guard status != .error, error == nil, output.frameLength > 0, let ch = output.floatChannelData else { return }
        let samples = Array(UnsafeBufferPointer(start: ch[0], count: Int(output.frameLength)))
        counter += 1
        let ts = ProcessInfo.processInfo.systemUptime - startUptime
        continuation.yield(AudioChunk(samples: samples, sampleRate: 48_000, timestamp: ts,
                                      chunkID: counter, deviceType: .microphone))
    }
}

/// 麦克风捕获（AVAudioEngine tap + AVAudioConverter → 16k mono）。永远走这条路。
actor MicrophoneCaptureService {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.mic")
    nonisolated let chunks: AsyncStream<AudioChunk>
    private let continuation: AsyncStream<AudioChunk>.Continuation

    private var engine: AVAudioEngine?
    private var processor: MicTapProcessor?
    private var tapInstalled = false
    private var starting = false
    private var isRunningFlag = false
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var restartTask: Task<Void, Never>?
    private nonisolated let deviceCallbackQueue = DispatchQueue(label: "\(AppConstants.bundleID).mic.devicelistener")

    init() {
        (chunks, continuation) = AsyncStream<AudioChunk>.makeStream()
    }

    var isRunning: Bool { isRunningFlag }
    func setPaused(_ p: Bool) { processor?.paused = p }

    private var boundDevice: AudioDevice?

    func start(device: AudioDevice? = nil) async throws {
        guard engine == nil, !starting else { return }
        starting = true
        defer { starting = false }
        boundDevice = device
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        micDiag("mic start: permission granted=\(granted) device=\(device?.name ?? "default")")
        guard granted else { log.error("microphone permission denied"); return }
        try configureEngineAndStartTap()
        isRunningFlag = true
        registerDeviceChangeListener()
    }

    func stop() async {
        restartTask?.cancel(); restartTask = nil
        unregisterDeviceChangeListener()
        isRunningFlag = false
        processor?.running = false
        guard let engine else { return }
        if engine.isRunning { engine.stop() }
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        self.engine = nil
        self.processor = nil
    }

    private func configureEngineAndStartTap() throws {
        let engine = AVAudioEngine()
        self.engine = engine
        let inputNode = engine.inputNode
        // 绑定输入设备：必须在读 outputFormat / installTap 之前（之后 AU 已 initialize 再改无效）。
        bindInputDevice(inputNode: inputNode)

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            self.engine = nil
            throw AudioError.streamFailed("invalid input format (sampleRate=0)")
        }
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                   channels: 1, interleaved: false)!
        let proc = MicTapProcessor(inputFormat: inputFormat, target: target,
                                   continuation: continuation,
                                   startUptime: ProcessInfo.processInfo.systemUptime)
        self.processor = proc

        let bufferSize = selectBufferSize()
        inputNode.removeTap(onBus: 0); tapInstalled = false

        var startError: Error?
        let nsErr = ObjCTryCatch {
            inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) { buffer, _ in
                proc.process(buffer)
            }
            do { try engine.start() } catch { startError = error }
        }
        if let nsErr {
            inputNode.removeTap(onBus: 0); tapInstalled = false
            throw AudioError.streamFailed("tap/engine NSException: \(nsErr.localizedDescription)")
        }
        if let startError {
            micDiag("mic engine start FAILED: \(startError.localizedDescription)")
            inputNode.removeTap(onBus: 0); tapInstalled = false
            throw startError
        }
        tapInstalled = true
        micDiag("mic tap installed: inputFormat sr=\(inputFormat.sampleRate) ch=\(inputFormat.channelCount), engine.isRunning=\(engine.isRunning)")
    }

    /// 蓝牙输入用 8192 吸收抖动，否则 4096（按实际绑定的设备判断）。
    private func selectBufferSize() -> AVAudioFrameCount {
        let id = resolveInputDevice().flatMap { Self.inputDeviceID(named: $0.name) }
            ?? (try? CoreAudioDevice.defaultInputDeviceID())
        if let id, let tt = try? CoreAudioDevice.transportType(of: id),
           tt == kAudioDeviceTransportTypeBluetooth || tt == kAudioDeviceTransportTypeBluetoothLE {
            return 8192
        }
        return 4096
    }

    // MARK: - 输入设备绑定（setDeviceID 显式绑定，并在 Default 下避开蓝牙 HFP）

    /// 在读 outputFormat 之前把选中的输入设备绑给 AVAudioEngine 的 AUHAL。
    /// 旧式 AudioUnitSetProperty(CurrentDevice) 在已 initialize 的 AUHAL 上会被静默忽略，
    /// 必须用现代 API `auAudioUnit.setDeviceID`，引擎才会按新设备真正重配输入。
    private func bindInputDevice(inputNode: AVAudioInputNode) {
        guard let target = resolveInputDevice(),
              let deviceID = Self.inputDeviceID(named: target.name) else { return }   // nil = 跟随系统默认
        do {
            try inputNode.auAudioUnit.setDeviceID(deviceID)
            log.notice("bound mic to '\(target.name, privacy: .public)' via setDeviceID")
        } catch {
            log.warning("setDeviceID('\(target.name, privacy: .public)') failed: \(error.localizedDescription, privacy: .public) — system default")
        }
    }

    /// 决定绑哪个输入设备：用户显式选了 → 用之；选 Default 且系统默认输入是蓝牙 → 自动换内置麦
    /// （避开蓝牙 HFP 把整机音质降到电话级）；否则跟随系统默认（返回 nil 不绑定）。
    private func resolveInputDevice() -> AudioDevice? {
        if let boundDevice { return boundDevice }
        if let id = try? CoreAudioDevice.defaultInputDeviceID(),
           let tt = try? CoreAudioDevice.transportType(of: id),
           tt == kAudioDeviceTransportTypeBluetooth || tt == kAudioDeviceTransportTypeBluetoothLE,
           let builtin = try? DefaultDevices.findBuiltinInputDevice() {
            log.notice("default input is Bluetooth → preferring built-in mic to avoid HFP")
            return builtin
        }
        return nil
    }

    /// 设备名 → AudioDeviceID（扫所有有输入声道的设备找同名）。
    nonisolated static func inputDeviceID(named name: String) -> AudioDeviceID? {
        guard let ids = try? CoreAudioDevice.allDeviceIDs() else { return nil }
        for id in ids where (try? CoreAudioDevice.name(of: id)) == name {
            if ((try? CoreAudioDevice.channelCount(of: id, scope: kAudioObjectPropertyScopeInput)) ?? 0) > 0 {
                return id
            }
        }
        return nil
    }

    // MARK: - 热插拔（监听默认输入设备变化，防抖 1s 后重启 tap）

    private func registerDeviceChangeListener() {
        let sysObj = AudioObjectID(kAudioObjectSystemObject)
        var addr = CoreAudioDevice.address(kAudioHardwarePropertyDefaultInputDevice)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            Task { await self.scheduleRestart() }
        }
        deviceListenerBlock = block
        AudioObjectAddPropertyListenerBlock(sysObj, &addr, deviceCallbackQueue, block)
    }

    private func unregisterDeviceChangeListener() {
        guard let block = deviceListenerBlock else { return }
        let sysObj = AudioObjectID(kAudioObjectSystemObject)
        var addr = CoreAudioDevice.address(kAudioHardwarePropertyDefaultInputDevice)
        AudioObjectRemovePropertyListenerBlock(sysObj, &addr, deviceCallbackQueue, block)
        deviceListenerBlock = nil
    }

    private func scheduleRestart() {
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.restartForDeviceChange()
        }
    }

    private func restartForDeviceChange() async {
        guard isRunningFlag else { return }
        processor?.running = false
        if let engine {
            if engine.isRunning { engine.stop() }
            if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        }
        engine = nil; processor = nil
        do { try configureEngineAndStartTap() }
        catch { log.error("device-change restart failed: \(error.localizedDescription, privacy: .public)") }
    }
}
