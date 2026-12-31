import Foundation

/// Counters from one `/proc/<pid>/stat` line.
struct ProcessStat: Sendable {
    var key: ProcessKey
    var name: String
    var state: ProcessState
    var parentPID: Int
    var flags: UInt64
    var ticks: UInt64
    var priority: Int
    var nice: Int
    var threads: Int
    var virtualBytes: UInt64
    var residentPages: UInt64
    var lastCore: Int?

    /// The name sits in parentheses and may itself contain spaces and parentheses.
    init?(_ line: String) {
        guard let open = line.firstIndex(of: "("), let close = line.lastIndex(of: ")"), open < close,
              let pid = Int(line[..<open].trimmingCharacters(in: .whitespaces)) else { return nil }
        let f = line[line.index(after: close)...].split(separator: " ")
        guard f.count >= 22, let start = UInt64(f[19]) else { return nil }
        key = ProcessKey(pid: pid, startTicks: start)
        name = String(line[line.index(after: open)..<close])
        state = ProcessState(code: f[0])
        parentPID = Int(f[1]) ?? 0
        flags = UInt64(f[6]) ?? 0
        ticks = (UInt64(f[11]) ?? 0) + (UInt64(f[12]) ?? 0)
        priority = Int(f[15]) ?? 0
        nice = Int(f[16]) ?? 0
        threads = Int(f[17]) ?? 1
        virtualBytes = UInt64(f[20]) ?? 0
        residentPages = UInt64(f[21]) ?? 0
        lastCore = f.count > 36 ? Int(f[36]) : nil
    }
}

/// One `@@BEGIN … @@END` block from either of the `ProcessScripts`, before deltas are taken.
public struct ProcessFrame: Sendable {
    var time: TimeInterval = 0
    var ticksPerSecond = 100.0
    var pageSize: UInt64 = 4096
    var uptime: TimeInterval = 0
    var stats: [ProcessStat] = []
    var owners: [Int: (user: String, command: String)] = [:]
    // Detail script only.
    var threads: [ProcessStat] = []
    var status: [String: String] = [:]
    var io: [String: UInt64] = [:]
    var facts: [String: String] = [:]

    /// Parses the lines between `@@BEGIN` (inclusive) and `@@END` (exclusive).
    public init(_ lines: [String]) {
        var section = ""
        for line in lines {
            if line.hasPrefix("@@") {
                let parts = line.dropFirst(2).split(separator: " ")
                section = parts.first.map(String.init) ?? ""
                if section == "BEGIN", parts.count >= 4 {
                    time = Double(parts[1]) ?? 0
                    ticksPerSecond = Double(parts[2]) ?? 100
                    pageSize = UInt64(parts[3]) ?? 4096
                }
                continue
            }
            switch section {
            case "UPTIME": uptime = line.split(separator: " ").first.flatMap { Double($0) } ?? 0
            case "STAT": if let stat = ProcessStat(line) { stats.append(stat) }
            case "THREADS": if let stat = ProcessStat(line) { threads.append(stat) }
            case "PS":
                let f = line.split(separator: " ", maxSplits: 2)
                guard f.count == 3, let pid = Int(f[0]) else { continue }
                owners[pid] = (String(f[1]), f[2].trimmingCharacters(in: .whitespaces))
            case "STATUS": if let (key, value) = Self.pair(line, ":") { status[key] = value }
            case "IO": if let (key, value) = Self.pair(line, ":") { io[key] = UInt64(value) }
            case "FACTS": if let (key, value) = Self.pair(line, "="), !value.isEmpty { facts[key] = value }
            default: break
            }
        }
    }

    private static func pair(_ line: String, _ separator: Character) -> (String, String)? {
        guard let index = line.firstIndex(of: separator) else { return nil }
        return (String(line[..<index]), line[line.index(after: index)...].trimmingCharacters(in: .whitespaces))
    }

    /// Bytes from a `VmRSS:  1234 kB` style status line.
    func statusBytes(_ key: String) -> UInt64? {
        status[key]?.split(separator: " ").first.flatMap { UInt64($0) }.map { $0 * 1024 }
    }
}

/// Turns consecutive frames into live process readings.
public enum ProcessCalculator {
    /// Every process in `current`. Nil without an earlier frame to measure CPU usage against.
    public static func processes(previous: ProcessFrame?, current: ProcessFrame) -> [ProcessEntry]? {
        guard let previous, current.time > previous.time else { return nil }
        // `ps` runs last, so a process it didn't list has already exited, like the script's own helpers.
        let alive = current.owners.isEmpty ? current.stats : current.stats.filter { current.owners[$0.key.pid] != nil }
        return entries(alive, before: previous.stats, previous, current)
    }

    /// The process a detail frame describes. Nil without an earlier frame, or if it exited mid-frame.
    public static func detail(previous: ProcessFrame?, current: ProcessFrame) -> ProcessDetail? {
        guard let previous, var process = processes(previous: previous, current: current)?.first else { return nil }
        let elapsed = current.time - previous.time
        func rate(_ before: UInt64?, _ now: UInt64?) -> Double? {
            guard let before, let now else { return nil }
            return now >= before ? Double(now - before) / elapsed : 0
        }
        func switches(_ key: String) -> Double? {
            rate(previous.status[key].flatMap { UInt64($0) }, current.status[key].flatMap { UInt64($0) })
        }
        if let command = current.facts["command"] { process.command = command }
        return ProcessDetail(
            process: process,
            threads: entries(current.threads, before: previous.threads, previous, current),
            executable: current.facts["exe"],
            workingDirectory: current.facts["cwd"],
            controlGroup: current.facts["cgroup"],
            openFiles: current.facts["files"].flatMap { Int($0) },
            readRate: rate(previous.io["read_bytes"], current.io["read_bytes"]),
            writeRate: rate(previous.io["write_bytes"], current.io["write_bytes"]),
            peakResidentBytes: current.statusBytes("VmHWM"),
            anonymousBytes: current.statusBytes("RssAnon"),
            fileBytes: current.statusBytes("RssFile"),
            sharedBytes: current.statusBytes("RssShmem"),
            swapBytes: current.statusBytes("VmSwap"),
            allowedCores: current.status["Cpus_allowed_list"],
            voluntarySwitches: switches("voluntary_ctxt_switches"),
            involuntarySwitches: switches("nonvoluntary_ctxt_switches")
        )
    }

    /// Kernel's `PF_KTHREAD` process flag.
    private static let kernelThreadFlag: UInt64 = 0x0020_0000

    private static func entries(_ stats: [ProcessStat], before: [ProcessStat],
                                _ previous: ProcessFrame, _ current: ProcessFrame) -> [ProcessEntry] {
        let ticksBefore = Dictionary(before.map { ($0.key, $0.ticks) }, uniquingKeysWith: { a, _ in a })
        let elapsed = current.time - previous.time
        return stats.map { stat in
            // A process seen for the first time reads 0 until the next frame, as in htop.
            let used = stat.ticks - min(ticksBefore[stat.key] ?? stat.ticks, stat.ticks)
            let owner = current.owners[stat.key.pid]
            return ProcessEntry(
                id: stat.key, parentPID: stat.parentPID, name: stat.name,
                command: owner?.command ?? stat.name, user: owner?.user ?? "", state: stat.state,
                cpu: Double(used) / current.ticksPerSecond / elapsed,
                residentBytes: stat.residentPages * current.pageSize, virtualBytes: stat.virtualBytes,
                threads: stat.threads, priority: stat.priority, nice: stat.nice, lastCore: stat.lastCore,
                cpuTime: Double(stat.ticks) / current.ticksPerSecond,
                elapsed: max(current.uptime - Double(stat.key.startTicks) / current.ticksPerSecond, 0),
                isKernelThread: stat.flags & kernelThreadFlag != 0
            )
        }
    }
}
