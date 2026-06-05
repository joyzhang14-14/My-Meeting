import Foundation
import OSLog

enum GPUType: Sendable, Equatable {
    case none, metal
}

enum PerformanceTier: Sendable, Equatable {
    case low, medium, high, ultra
}

enum ChunkSizePreference: Sendable, Equatable {
    case fast, balanced, quality
}

struct AdaptiveTranscriptionConfig: Sendable {
    var beamSize: Int
    var temperature: Float
    var useGPU: Bool
    var maxThreads: Int?
    var chunkSizePreference: ChunkSizePreference
}

/// 硬件能力检测 + 自适应转录配置（对应 hardware_detector.rs）。
struct HardwareProfile: Sendable, Equatable {
    var cpuCores: UInt8
    var hasGPUAcceleration: Bool
    var gpuType: GPUType
    var memoryGB: UInt8
    var performanceTier: PerformanceTier

    private static let log = Logger(subsystem: AppConstants.bundleID, category: "hardware")

    static func detect() -> HardwareProfile {
        let cores = detectCPUCores()
        let (hasGPU, gpu) = detectGPU()
        let mem = detectMemoryGB()
        let tier = calculatePerformanceTier(cpuCores: cores, gpuType: gpu, memoryGB: mem)
        let profile = HardwareProfile(cpuCores: cores, hasGPUAcceleration: hasGPU,
                                      gpuType: gpu, memoryGB: mem, performanceTier: tier)
        log.info("hardware: cores=\(cores) gpu=\(String(describing: gpu)) memGB=\(mem) tier=\(String(describing: tier))")
        return profile
    }

    static func detectCPUCores() -> UInt8 {
        let n = ProcessInfo.processInfo.activeProcessorCount
        guard n > 0 else { return 4 }
        return UInt8(min(n, 255))
    }

    static func detectGPU() -> (Bool, GPUType) {
        #if arch(arm64)
        return (true, .metal)
        #else
        return (false, .none)
        #endif
    }

    static func detectMemoryGB() -> UInt8 {
        let bytes = ProcessInfo.processInfo.physicalMemory
        guard bytes > 0 else { return 8 }
        let gb = bytes / (1024 * 1024 * 1024)
        return UInt8(min(gb, 255))
    }

    static func calculatePerformanceTier(cpuCores: UInt8, gpuType: GPUType, memoryGB: UInt8) -> PerformanceTier {
        switch gpuType {
        case .metal:
            return (memoryGB >= 16 && cpuCores >= 8) ? .ultra : .high
        case .none:
            return (cpuCores >= 8 && memoryGB >= 16) ? .medium : .low
        }
    }

    /// 由档位生成转录配置（WhisperKit 路径不消费 beamSize/temperature，供 Parakeet/Qwen3-ASR 参考）。
    func transcriptionConfig() -> AdaptiveTranscriptionConfig {
        let cores = Int(cpuCores)
        switch performanceTier {
        case .ultra:
            return .init(beamSize: 5, temperature: 0.1, useGPU: hasGPUAcceleration,
                         maxThreads: min(cores, 8), chunkSizePreference: .quality)
        case .high:
            return .init(beamSize: 3, temperature: 0.2, useGPU: hasGPUAcceleration,
                         maxThreads: min(cores, 6), chunkSizePreference: .balanced)
        case .medium:
            return .init(beamSize: 2, temperature: 0.3, useGPU: hasGPUAcceleration,
                         maxThreads: min(cores, 4), chunkSizePreference: .balanced)
        case .low:
            return .init(beamSize: 1, temperature: 0.4, useGPU: false,
                         maxThreads: 2, chunkSizePreference: .fast)
        }
    }

    func recommendedChunkDurationMs() -> UInt32 {
        switch performanceTier {
        case .ultra: return 25000
        case .high: return 20000
        case .medium: return 15000
        case .low: return 10000
        }
    }

    func canHandleRealtime(sampleRate: UInt32, channels: UInt16) -> Bool {
        let dataRate = sampleRate * UInt32(channels)
        switch performanceTier {
        case .ultra: return dataRate <= 192000
        case .high: return dataRate <= 96000
        case .medium: return dataRate <= 48000
        case .low: return dataRate <= 22050
        }
    }
}

/// 进程内一次性缓存。
enum HardwareProfileCache {
    static let shared: HardwareProfile = HardwareProfile.detect()
}
