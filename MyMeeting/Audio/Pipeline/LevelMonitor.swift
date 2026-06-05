import Foundation
import AVFoundation
import os
import OSLog

/// 电平结果共享盒（tap 回调写、定时器读），避免 tap 回调捕获 actor self。
final class LevelBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [AudioLevelData]())
    func set(_ v: [AudioLevelData]) { lock.withLock { $0 = v } }
    func get() -> [AudioLevelData] { lock.withLock { $0 } }
}

struct AudioLevelData: Codable, Sendable {
    var deviceName: String
    var deviceType: String     // "input" | "output"
    var rmsLevel: Float
    var peakLevel: Float
    var isActive: Bool
}

struct AudioLevelUpdate: Codable, Sendable {
    var timestamp: UInt64      // 毫秒 Unix
    var levels: [AudioLevelData]
}

/// 真实电平监控（vDSP RMS→dB）。默认不接命令（命令接 SimpleLevelMonitor）。
actor LevelMonitor {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "audio.level")
    private var engine: AVAudioEngine?
    private var isMonitoringFlag = false
    private var continuation: AsyncStream<AudioLevelUpdate>.Continuation?
    private var timerTask: Task<Void, Never>?
    private let box = LevelBox()

    var isMonitoring: Bool { isMonitoringFlag }

    func start(deviceNames: [String]) async throws -> AsyncStream<AudioLevelUpdate> {
        await stop()
        let (stream, cont) = AsyncStream<AudioLevelUpdate>.makeStream()
        continuation = cont
        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { throw AudioError.streamFailed("no input device") }
        let name = deviceNames.first ?? "input"
        let box = self.box

        var startError: Error?
        let nsErr = ObjCTryCatch {
            input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { buffer, _ in
                guard let ch = buffer.floatChannelData else { return }
                let n = Int(buffer.frameLength)
                let chCount = Int(buffer.format.channelCount)
                var mono = [Float](repeating: 0, count: n)
                for c in 0..<chCount {
                    let p = ch[c]
                    for i in 0..<n { mono[i] += p[i] }
                }
                if chCount > 1 { for i in 0..<n { mono[i] /= Float(chCount) } }
                let r = min(DSP.rms(mono), 1.0)
                let pk = min(DSP.peak(mono), 1.0)
                box.set([AudioLevelData(deviceName: name, deviceType: "input",
                                        rmsLevel: r, peakLevel: pk, isActive: r > 0.001)])
            }
            do { try engine.start() } catch { startError = error }
        }
        if let nsErr { self.engine = nil; throw AudioError.streamFailed("level tap NSException: \(nsErr.localizedDescription)") }
        if let startError { self.engine = nil; throw startError }

        isMonitoringFlag = true
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                await self?.emitUpdate()
            }
        }
        return stream
    }

    func stop() async {
        timerTask?.cancel(); timerTask = nil
        if let engine {
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
        }
        engine = nil
        continuation?.finish(); continuation = nil
        isMonitoringFlag = false
        box.set([])
    }

    private func emitUpdate() {
        let ts = UInt64(Date().timeIntervalSince1970 * 1000)
        continuation?.yield(AudioLevelUpdate(timestamp: ts, levels: box.get()))
    }
}

/// 命令实际路由到此：发 sin() 伪造电平驱动 UI。
actor SimpleLevelMonitor {
    private var isMonitoringFlag = false
    private var task: Task<Void, Never>?
    private var continuation: AsyncStream<AudioLevelUpdate>.Continuation?

    var isMonitoring: Bool { isMonitoringFlag }

    func start(deviceNames: [String]) async -> AsyncStream<AudioLevelUpdate> {
        await stop()
        try? await Task.sleep(for: .milliseconds(100))
        isMonitoringFlag = true
        let (stream, cont) = AsyncStream<AudioLevelUpdate>.makeStream()
        continuation = cont
        task = Task { [weak self] in
            var counter = 0.0
            while !Task.isCancelled {
                counter += 0.1
                await self?.emitFake(counter: counter, deviceNames: deviceNames)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        return stream
    }

    func stop() async {
        task?.cancel(); task = nil
        continuation?.finish(); continuation = nil
        isMonitoringFlag = false
    }

    private func emitFake(counter: Double, deviceNames: [String]) {
        let fake = abs(sin(counter)) * 0.8
        let levels = deviceNames.map {
            AudioLevelData(deviceName: $0, deviceType: "input",
                           rmsLevel: Float(fake), peakLevel: Float(fake * 1.2), isActive: fake > 0.1)
        }
        let ts = UInt64(Date().timeIntervalSince1970 * 1000)
        continuation?.yield(AudioLevelUpdate(timestamp: ts, levels: levels))
    }
}
