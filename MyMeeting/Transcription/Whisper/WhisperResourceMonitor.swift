import Foundation
import OSLog

struct SystemResources: Sendable {
    var memoryUsedPercent: Float
    var cpuUsagePercent: Float
    var cpuTemperatureCelsius: Float?
    var availableMemoryMB: UInt64
    var totalMemoryMB: UInt64
    var cpuCores: Int
}

struct ResourceLimits: Sendable {
    var maxMemoryPercent: Float = 70.0
    var maxCPUPercent: Float = 80.0
    var maxCPUTemperature: Float = 85.0
    var workerMemoryBudgetMB: UInt64 = 512
}

struct ResourceStatus: Sendable {
    var canProceed: Bool
    var memoryOK: Bool
    var cpuOK: Bool
    var temperatureOK: Bool
    var warnings: [String]
}

/// 系统资源监控（ProcessInfo/sysctl）。对应 system_monitor.rs。
struct WhisperResourceMonitor: Sendable {
    private let limits = ResourceLimits()

    func currentResources() -> SystemResources {
        let pi = ProcessInfo.processInfo
        let totalBytes = pi.physicalMemory
        let totalMB = totalBytes / (1024 * 1024)
        let freeBytes = Self.freeMemoryBytes()
        let availMB = freeBytes / (1024 * 1024)
        let usedPercent = totalBytes > 0 ? Float(totalBytes - freeBytes) / Float(totalBytes) * 100 : 0
        return SystemResources(memoryUsedPercent: usedPercent, cpuUsagePercent: 0,
                               cpuTemperatureCelsius: nil, availableMemoryMB: availMB,
                               totalMemoryMB: totalMB, cpuCores: pi.activeProcessorCount)
    }

    func checkResourceConstraints() -> ResourceStatus {
        let r = currentResources()
        var warnings: [String] = []
        let memOK = r.memoryUsedPercent <= limits.maxMemoryPercent
        if !memOK { warnings.append("Memory usage high: \(Int(r.memoryUsedPercent))%") }
        let cpuOK = r.cpuUsagePercent <= limits.maxCPUPercent
        return ResourceStatus(canProceed: memOK && cpuOK, memoryOK: memOK, cpuOK: cpuOK,
                              temperatureOK: true, warnings: warnings)
    }

    /// 保守约束：每 worker 512MB，双重约束、硬上限 4、至少 1。
    func calculateSafeWorkerCount() -> Int {
        let r = currentResources()
        let memWorkers = Int(Double(r.availableMemoryMB) * Double(limits.maxMemoryPercent) / 100.0
                             / Double(limits.workerMemoryBudgetMB))
        return max(1, min(min(memWorkers, r.cpuCores), 4))
    }

    /// WhisperKit 共享模型并发度（macOS 默认 16），按档位给。
    static func optimalWorkerCount() -> Int {
        switch HardwareProfileCache.shared.performanceTier {
        case .ultra: return 16
        case .high: return 12
        case .medium: return 8
        case .low: return 4
        }
    }

    private static func freeMemoryBytes() -> UInt64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let pageSize = UInt64(getpagesize())
        let free = UInt64(stats.free_count) + UInt64(stats.inactive_count)
        return free * pageSize
    }
}
