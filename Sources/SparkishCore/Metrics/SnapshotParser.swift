import Foundation

/// Counters and gauges from one `@@BEGIN … @@END` block, before deltas are taken.
public struct RawSnapshot: Sendable {
    public struct CPUTimes: Sendable, Equatable {
        public var busy: UInt64
        public var total: UInt64
    }

    public struct NetCounters: Sendable {
        public var rx: UInt64
        public var tx: UInt64
    }

    public struct CX7State: Sendable {
        public var up: Bool
        public var speedMbps: Int?
        public var mtu: Int?
    }

    public var time: TimeInterval = 0
    public var cpuTotal: CPUTimes?
    public var cores: [CPUTimes] = []
    public var meminfo: [String: UInt64] = [:]   // bytes
    public var load: [Double] = []
    public var uptime: TimeInterval = 0
    public var net: [(name: String, counters: NetCounters)] = []
    /// Sectors read/written per whole physical disk.
    public var disks: [String: (read: UInt64, written: UInt64)] = [:]
    public var filesystems: [FilesystemUsage] = []
    public var gpu: GPUReading?
    public var gpuProcesses: [GPUProcess] = []
    public var temperatures: [Temperature] = []
    public var frequenciesKHz: [Double] = []
    public var cx7: [String: CX7State] = [:]
}

/// Parses the output of `RemoteScripts.metricsLoop`.
public enum SnapshotParser {
    /// Parses the lines between `@@BEGIN` (inclusive) and `@@END` (exclusive).
    public static func parse<S: Sequence>(_ lines: S) -> RawSnapshot where S.Element == String {
        var snapshot = RawSnapshot()
        var section = ""
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("@@") {
                let parts = line.dropFirst(2).split(separator: " ", maxSplits: 1)
                section = parts.first.map(String.init) ?? ""
                if section == "BEGIN", parts.count > 1 { snapshot.time = Double(parts[1]) ?? 0 }
                continue
            }
            if line.isEmpty { continue }
            switch section {
            case "STAT": parseStat(line, into: &snapshot)
            case "MEM": parseMeminfo(line, into: &snapshot)
            case "LOAD": snapshot.load = line.split(separator: " ").prefix(3).compactMap { Double($0) }
            case "UPTIME": snapshot.uptime = line.split(separator: " ").first.flatMap { Double($0) } ?? 0
            case "NET": parseNet(line, into: &snapshot)
            case "DISK": parseDisk(line, into: &snapshot)
            case "DF": parseDF(line, into: &snapshot)
            case "GPU": if snapshot.gpu == nil { snapshot.gpu = parseGPU(line) }
            case "GPUPROC": if let proc = parseGPUProcess(line) { snapshot.gpuProcesses.append(proc) }
            case "THERMAL": parseThermal(line, into: &snapshot)
            case "FREQ": if let khz = Double(line) { snapshot.frequenciesKHz.append(khz) }
            case "CX7": parseCX7(line, into: &snapshot)
            default: break
            }
        }
        return snapshot
    }

    static func fields(_ line: String) -> [Substring] {
        line.split(whereSeparator: { $0 == " " || $0 == "\t" })
    }

    static func parseStat(_ line: String, into s: inout RawSnapshot) {
        let f = fields(line)
        guard f.count >= 5 else { return }
        let values = f.dropFirst().compactMap { UInt64($0) }
        guard values.count >= 4 else { return }
        // user nice system idle iowait irq softirq steal (guest time is already in user/nice)
        let idle = values[3] + (values.count > 4 ? values[4] : 0)
        let total = values.prefix(8).reduce(0, +)
        let times = RawSnapshot.CPUTimes(busy: total - idle, total: total)
        if f[0] == "cpu" { s.cpuTotal = times } else { s.cores.append(times) }
    }

    static func parseMeminfo(_ line: String, into s: inout RawSnapshot) {
        guard let colon = line.firstIndex(of: ":") else { return }
        let key = String(line[..<colon])
        let rest = fields(String(line[line.index(after: colon)...]))
        guard let value = rest.first.flatMap({ UInt64($0) }) else { return }
        s.meminfo[key] = rest.count > 1 && rest[1] == "kB" ? value * 1024 : value
    }

    static func parseNet(_ line: String, into s: inout RawSnapshot) {
        guard let colon = line.firstIndex(of: ":") else { return }
        let name = line[..<colon].trimmingCharacters(in: .whitespaces)
        let f = fields(String(line[line.index(after: colon)...]))
        guard f.count >= 9, let rx = UInt64(f[0]), let tx = UInt64(f[8]) else { return }
        s.net.append((name, .init(rx: rx, tx: tx)))
    }

    /// Whole NVMe / SCSI / virtio disks only; partitions would double count.
    static func isWholeDisk(_ name: String) -> Bool {
        if name.hasPrefix("nvme") { return name.range(of: #"^nvme\d+n\d+$"#, options: .regularExpression) != nil }
        if name.hasPrefix("sd") || name.hasPrefix("vd") { return name.range(of: #"^[sv]d[a-z]+$"#, options: .regularExpression) != nil }
        return false
    }

    static func parseDisk(_ line: String, into s: inout RawSnapshot) {
        let f = fields(line)
        guard f.count >= 10 else { return }
        let name = String(f[2])
        guard isWholeDisk(name), let read = UInt64(f[5]), let written = UInt64(f[9]) else { return }
        s.disks[name] = (read, written)
    }

    static func parseDF(_ line: String, into s: inout RawSnapshot) {
        let f = fields(line)
        guard f.count >= 6, let total = UInt64(f[1]), let used = UInt64(f[2]), total > 0 else { return }
        let mount = f[5...].joined(separator: " ")
        guard !mount.hasPrefix("/boot"), !mount.hasPrefix("/snap") else { return }
        s.filesystems.append(FilesystemUsage(device: String(f[0]), mount: mount, total: total, used: used))
    }

    static func number(_ field: Substring) -> Double? {
        Double(field.trimmingCharacters(in: .whitespaces))
    }

    static func parseGPU(_ line: String) -> GPUReading? {
        let f = line.split(separator: ",", omittingEmptySubsequences: false)
        guard f.count >= 10 else { return nil }
        return GPUReading(
            name: f[0].trimmingCharacters(in: .whitespaces),
            utilization: number(f[1]).map { $0 / 100 },
            temperature: number(f[2]),
            powerWatts: number(f[3]),
            smClockMHz: number(f[4]),
            memClockMHz: number(f[5]),
            maxSmClockMHz: number(f[9]),
            memUsedMiB: number(f[6]),
            memTotalMiB: number(f[7]),
            pstate: f[8].trimmingCharacters(in: .whitespaces)
        )
    }

    static func parseGPUProcess(_ line: String) -> GPUProcess? {
        let f = line.split(separator: ",", omittingEmptySubsequences: false)
        guard f.count >= 3, let pid = Int(f[0].trimmingCharacters(in: .whitespaces)) else { return nil }
        return GPUProcess(pid: pid, name: f[1].trimmingCharacters(in: .whitespaces), usedMemoryMiB: number(f[2]))
    }

    static func parseThermal(_ line: String, into s: inout RawSnapshot) {
        let f = fields(line)
        guard f.count >= 2, let milli = Double(f[f.count - 1]) else { return }
        let celsius = milli / 1000
        guard celsius > -40, celsius < 150 else { return }
        var zone = f[0..<(f.count - 1)].joined(separator: " ")
        // Several zones can share a type; keep them distinct.
        if s.temperatures.contains(where: { $0.zone == zone }) {
            var n = 2
            while s.temperatures.contains(where: { $0.zone == "\(zone) \(n)" }) { n += 1 }
            zone = "\(zone) \(n)"
        }
        s.temperatures.append(Temperature(zone: zone, celsius: celsius))
    }

    static func parseCX7(_ line: String, into s: inout RawSnapshot) {
        let f = fields(line)
        guard f.count >= 2 else { return }
        let speed = f.count > 2 ? Int(f[2]).flatMap { $0 > 0 ? $0 : nil } : nil
        let mtu = f.count > 3 ? Int(f[3]) : nil
        s.cx7[String(f[0])] = .init(up: f[1] == "up", speedMbps: speed, mtu: mtu)
    }
}

/// Turns consecutive raw snapshots into `MetricSample`s.
public enum MetricsCalculator {
    static let virtualPrefixes = ["lo", "docker", "veth", "br-", "virbr", "cni", "flannel", "tailscale", "tun", "zt"]

    /// Returns nil when `previous` is missing or the snapshots are not in time order.
    public static func sample(previous: RawSnapshot?, current: RawSnapshot) -> MetricSample? {
        guard let previous else { return nil }
        let dt = current.time - previous.time
        guard dt > 0.05 else { return nil }

        func usage(_ a: RawSnapshot.CPUTimes?, _ b: RawSnapshot.CPUTimes?) -> Double {
            guard let a, let b, b.total > a.total else { return 0 }
            let busy = Double(b.busy &- a.busy), total = Double(b.total - a.total)
            return min(max(busy / total, 0), 1)
        }
        let coreUsage = zip(previous.cores, current.cores).map { usage($0, $1) }

        let prevNet = Dictionary(previous.net.map { ($0.name, $0.counters) }, uniquingKeysWith: { a, _ in a })
        var interfaces: [InterfaceRate] = []
        var netRx = 0.0, netTx = 0.0, qRx = 0.0, qTx = 0.0
        for (name, counters) in current.net {
            guard let before = prevNet[name] else { continue }
            let rx = counters.rx >= before.rx ? Double(counters.rx - before.rx) / dt : 0
            let tx = counters.tx >= before.tx ? Double(counters.tx - before.tx) / dt : 0
            let cx7 = current.cx7[name]
            let isVirtual = virtualPrefixes.contains { name.hasPrefix($0) }
            if cx7 != nil { qRx += rx; qTx += tx } else if !isVirtual { netRx += rx; netTx += tx }
            if name == "lo" { continue }
            interfaces.append(InterfaceRate(
                name: name, rxRate: rx, txRate: tx, rxTotal: counters.rx, txTotal: counters.tx,
                isCX7: cx7 != nil, operUp: cx7?.up, speedMbps: cx7?.speedMbps, mtu: cx7?.mtu
            ))
        }

        var diskRead = 0.0, diskWrite = 0.0
        for (name, now) in current.disks {
            guard let before = previous.disks[name] else { continue }
            if now.read >= before.read { diskRead += Double(now.read - before.read) * 512 / dt }
            if now.written >= before.written { diskWrite += Double(now.written - before.written) * 512 / dt }
        }

        let mem = current.meminfo
        let memTotal = mem["MemTotal"] ?? 0
        let memAvailable = mem["MemAvailable"] ?? mem["MemFree"] ?? 0
        let swapTotal = mem["SwapTotal"] ?? 0
        let freq = current.frequenciesKHz.isEmpty
            ? nil : current.frequenciesKHz.reduce(0, +) / Double(current.frequenciesKHz.count) / 1000

        return MetricSample(
            timestamp: Date(timeIntervalSince1970: current.time),
            cpuUsage: usage(previous.cpuTotal, current.cpuTotal),
            coreUsage: coreUsage,
            cpuFrequencyMHz: freq,
            load: current.load,
            uptime: current.uptime,
            memTotal: memTotal,
            memAvailable: memAvailable,
            memCached: (mem["Cached"] ?? 0) + (mem["Buffers"] ?? 0),
            swapTotal: swapTotal,
            swapUsed: swapTotal - min(swapTotal, mem["SwapFree"] ?? swapTotal),
            gpu: current.gpu,
            gpuProcesses: current.gpuProcesses,
            temperatures: current.temperatures,
            interfaces: interfaces.sorted { ($0.isCX7 ? 0 : 1, $0.name) < ($1.isCX7 ? 0 : 1, $1.name) },
            netRxRate: netRx,
            netTxRate: netTx,
            qsfpRxRate: qRx,
            qsfpTxRate: qTx,
            diskReadRate: diskRead,
            diskWriteRate: diskWrite,
            filesystems: current.filesystems
        )
    }
}

/// Parses the output of `RemoteScripts.systemInfo`.
public enum SystemInfoParser {
    public static func parse(_ text: String) -> SystemInfo {
        var info = SystemInfo()
        for line in text.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq]
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "hostname": info.hostname = value
            case "kernel": info.kernel = value
            case "os": info.os = value
            case "cpu": info.cpuModel = value
            case "cores": info.cpuCores = Int(value) ?? 0
            case "memtotal": info.memTotalBytes = UInt64(value) ?? 0
            case "gpu": info.gpuName = value
            case "driver": info.driverVersion = value
            case "cuda": info.cudaVersion = value
            case "cx7":
                let f = value.split(separator: " ")
                guard f.count >= 2 else { continue }
                let addrs = f.count > 2 ? f[2].split(separator: ",").map(String.init) : []
                info.cx7Interfaces.append(CX7Interface(name: String(f[0]), ipv4: addrs, mac: String(f[1])))
            default: break
            }
        }
        return info
    }
}
