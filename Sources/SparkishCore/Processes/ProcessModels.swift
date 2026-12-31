import Foundation

/// Identifies a process for its lifetime. Linux reuses process IDs, so the start time is part of the key.
public struct ProcessKey: Sendable, Hashable {
    public var pid: Int
    /// Clock ticks between boot and the process starting.
    public var startTicks: UInt64
}

/// One process (or thread) at one moment.
public struct ProcessEntry: Identifiable, Sendable, Hashable {
    public var id: ProcessKey
    public var parentPID: Int
    /// Kernel's short name, at most 15 characters.
    public var name: String
    /// Full command line; falls back to `name`.
    public var command: String
    public var user: String
    public var state: ProcessState
    /// 1 = one full core, so a busy multi-threaded process goes above 1.
    public var cpu: Double
    public var residentBytes: UInt64
    public var virtualBytes: UInt64
    public var threads: Int
    public var priority: Int
    public var nice: Int
    /// Core it last ran on. Only filled in on the detail page.
    public var lastCore: Int?
    public var cpuTime: TimeInterval
    public var elapsed: TimeInterval
    public var isKernelThread: Bool
    public var usesGPU = false
    /// Nil when the driver doesn't report it.
    public var gpuBytes: Double?
    /// Nesting level in the tree view; 0 in a flat list.
    public var depth = 0

    public var pid: Int { id.pid }
    /// Sort key that puts GPU processes of unknown size above those not on the GPU.
    public var gpuRank: Double { usesGPU ? (gpuBytes ?? 0) + 1 : 0 }
}

public enum ProcessState: String, Sendable, Comparable {
    case running = "Running"
    case sleeping = "Sleeping"
    case waiting = "Disk wait"
    case idle = "Idle"
    case stopped = "Stopped"
    case zombie = "Zombie"
    case unknown = "Unknown"

    init(code: Substring) {
        switch code {
        case "R": self = .running
        case "S": self = .sleeping
        case "D": self = .waiting
        case "I": self = .idle
        case "T", "t": self = .stopped
        case "Z", "X": self = .zombie
        default: self = .unknown
        }
    }

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// Everything the detail page shows about one process.
public struct ProcessDetail: Sendable {
    public var process: ProcessEntry
    public var threads: [ProcessEntry]
    public var executable: String?
    public var workingDirectory: String?
    public var controlGroup: String?
    public var openFiles: Int?
    /// Bytes per second to and from storage. Nil when the login user may not read them.
    public var readRate: Double?
    public var writeRate: Double?
    public var peakResidentBytes: UInt64?
    public var anonymousBytes: UInt64?
    public var fileBytes: UInt64?
    public var sharedBytes: UInt64?
    public var swapBytes: UInt64?
    public var allowedCores: String?
    /// Context switches per second: gave up the core, and was moved off it.
    public var voluntarySwitches: Double?
    public var involuntarySwitches: Double?
}

/// Filtering and tree layout for the process list.
public enum ProcessListing {
    /// True when `filter` is empty or found in the command, name or user, or is the process ID.
    public static func matches(_ process: ProcessEntry, _ filter: String) -> Bool {
        filter.isEmpty || String(process.pid) == filter
            || [process.command, process.name, process.user].contains { $0.localizedCaseInsensitiveContains(filter) }
    }

    /// Orders processes parent first, setting `depth`. Siblings keep their incoming order.
    /// With a filter, the ancestors of each match are kept so that it stays in context.
    public static func tree(_ processes: [ProcessEntry], filter: String = "") -> [ProcessEntry] {
        let byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var kept = Set<Int>()
        for process in processes where matches(process, filter) {
            var next: ProcessEntry? = process
            while let current = next, kept.insert(current.pid).inserted { next = byPID[current.parentPID] }
        }
        var children: [Int: [ProcessEntry]] = [:]
        var stack: [ProcessEntry] = []
        for process in processes where kept.contains(process.pid) {
            if byPID[process.parentPID] == nil { stack.append(process) } else { children[process.parentPID, default: []].append(process) }
        }
        stack.reverse()
        var rows: [ProcessEntry] = []
        while let process = stack.popLast() {
            rows.append(process)
            for var child in (children[process.pid] ?? []).reversed() {
                child.depth = process.depth + 1
                stack.append(child)
            }
        }
        return rows
    }
}
