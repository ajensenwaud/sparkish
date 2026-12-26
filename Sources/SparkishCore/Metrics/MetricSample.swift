import Foundation

/// One computed reading of a node, derived from two consecutive raw snapshots.
public struct MetricSample: Sendable, Hashable, Codable {
    public var timestamp: Date

    // CPU
    public var cpuUsage: Double            // 0…1 across all cores
    public var coreUsage: [Double]         // 0…1 per core
    public var cpuFrequencyMHz: Double?    // mean of scaling_cur_freq
    public var load: [Double]              // 1, 5, 15 minute load averages
    public var uptime: TimeInterval

    // Unified memory (bytes)
    public var memTotal: UInt64
    public var memAvailable: UInt64
    public var memCached: UInt64
    public var swapTotal: UInt64
    public var swapUsed: UInt64
    public var memUsed: UInt64 { memTotal &- min(memTotal, memAvailable) }
    public var memUsage: Double { memTotal == 0 ? 0 : Double(memUsed) / Double(memTotal) }

    // GPU
    public var gpu: GPUReading?
    public var gpuProcesses: [GPUProcess]

    // Thermal (°C by zone type)
    public var temperatures: [Temperature]

    // Network (bytes/s)
    public var interfaces: [InterfaceRate]
    /// Sum over non-loopback, non-CX-7, non-virtual interfaces.
    public var netRxRate: Double
    public var netTxRate: Double
    /// Sum over CX-7 (QSFP) interfaces.
    public var qsfpRxRate: Double
    public var qsfpTxRate: Double

    // Storage
    public var diskReadRate: Double        // bytes/s across physical disks
    public var diskWriteRate: Double
    public var filesystems: [FilesystemUsage]

    /// Hottest non-GPU thermal zone; the GB10 exposes its SoC sensors as ACPI/thermal zones.
    public var cpuTemperature: Double? {
        temperatures.filter { !$0.zone.lowercased().contains("gpu") }.map(\.celsius).max()
    }
}

public struct GPUReading: Sendable, Hashable, Codable {
    public var name: String
    public var utilization: Double?        // 0…1
    public var temperature: Double?        // °C
    public var powerWatts: Double?
    public var smClockMHz: Double?
    public var memClockMHz: Double?
    public var maxSmClockMHz: Double?
    /// Dedicated memory; the GB10 reports N/A because memory is unified.
    public var memUsedMiB: Double?
    public var memTotalMiB: Double?
    public var pstate: String
}

public struct GPUProcess: Sendable, Hashable, Codable, Identifiable {
    public var pid: Int
    public var name: String
    public var usedMemoryMiB: Double?
    public var id: Int { pid }
}

public struct Temperature: Sendable, Hashable, Codable, Identifiable {
    public var zone: String
    public var celsius: Double
    public var id: String { zone }
}

public struct InterfaceRate: Sendable, Hashable, Codable, Identifiable {
    public var name: String
    public var rxRate: Double
    public var txRate: Double
    public var rxTotal: UInt64
    public var txTotal: UInt64
    public var isCX7: Bool
    /// Link state and speed are known only for CX-7 ports.
    public var operUp: Bool?
    public var speedMbps: Int?
    public var mtu: Int?
    public var id: String { name }
}

public struct FilesystemUsage: Sendable, Hashable, Codable, Identifiable {
    public var device: String
    public var mount: String
    public var total: UInt64
    public var used: UInt64
    public var usage: Double { total == 0 ? 0 : Double(used) / Double(total) }
    public var id: String { mount }
}
