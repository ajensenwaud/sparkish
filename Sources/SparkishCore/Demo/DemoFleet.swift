#if DEBUG
import Foundation

/// Made-up Sparks for working on the interface without hardware. Debug builds only.
public struct DemoSpark: Sendable {
    public var node: SparkNode
    public var info: SystemInfo
    public var isOnline: Bool
    private var seed: Double
    private var busy: Double

    /// Repeats a pattern of four: two Sparks sharing a model over QSFP, one idling, one switched off.
    public static func fleet(_ count: Int) -> [DemoSpark] {
        (0..<count).map { i in
            let number = i + 1, group = i / 4, suffix = group == 0 ? "" : "-\(group + 1)"
            return switch i % 4 {
            case 0: DemoSpark(number, "holly" + suffix, busy: 0.9, address: "192.168.\(100 + group).10/24")
            case 1: DemoSpark(number, "kryten" + suffix, busy: 0.68, address: "192.168.\(100 + group).11/24")
            case 2: DemoSpark(number, "starbug" + suffix, busy: 0.12, address: nil)
            default: DemoSpark(number, "talkie" + suffix, busy: 0, address: nil, online: false)
            }
        }
    }

    private init(_ number: Int, _ name: String, busy: Double, address: String?, online: Bool = true) {
        let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", number))!
        node = SparkNode(id: id, name: name, ssh: SSHTarget(host: "\(name).demo"), sortOrder: number)
        info = SystemInfo()
        info.hostname = name
        info.os = "DGX OS 7 (demo)"
        info.gpuName = "NVIDIA GB10"
        info.cpuCores = 20
        info.cx7Interfaces = address.map { [CX7Interface(name: "enp1s0f0np0", ipv4: [$0], mac: "")] } ?? []
        isOnline = online
        seed = Double(number) * 17
        self.busy = busy
    }

    public func sample(at date: Date) -> MetricSample {
        let t = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1e6) + seed * 100
        func wave(_ period: Double, _ phase: Double = 0) -> Double { 0.5 + 0.5 * sin(t / period * 2 * .pi + phase + seed) }
        func noise(_ salt: Double) -> Double { abs((sin(t * 12.9898 + salt * 78.233 + seed) * 43758.5453).truncatingRemainder(dividingBy: 1)) }
        // Bursts of work with pauses, like a server answering prompts.
        let burst = wave(47) > 0.22 ? 1.0 : 0.15
        let gpu = min(max(busy * burst * (0.85 + 0.2 * wave(11)) + 0.04 * noise(1), 0), 1)
        let peak = 0.15 + 0.7 * busy
        let cores = (0..<20).map { (core: Int) -> Double in
            let level = noise(Double(core) + 2) * (0.3 + 0.7 * wave(23, Double(core)))
            return min(0.04 + peak * level, 1)
        }
        let total: UInt64 = 128 << 30
        let link = info.cx7Interfaces.isEmpty ? 0 : 9e9 * gpu
        let heat = 44 + 34 * busy * (0.8 + 0.2 * wave(90))
        return MetricSample(
            timestamp: date, cpuUsage: cores.reduce(0, +) / 20, coreUsage: cores, cpuFrequencyMHz: 2800 + 900 * gpu,
            load: [8 * busy, 7 * busy, 6 * busy], uptime: 400_000 + t,
            memTotal: total, memAvailable: UInt64(Double(total) * (0.94 - 0.8 * busy - 0.02 * wave(31))),
            memCached: 9 << 30, swapTotal: 0, swapUsed: 0,
            gpu: GPUReading(name: "NVIDIA GB10", utilization: gpu, temperature: heat, powerWatts: 5 + 82 * gpu,
                            smClockMHz: 600 + 1800 * gpu, memClockMHz: nil, maxSmClockMHz: 3003,
                            memUsedMiB: nil, memTotalMiB: nil, pstate: gpu > 0.2 ? "P0" : "P8"),
            gpuProcesses: busy > 0.5 ? [GPUProcess(pid: 4242, name: "python3", usedMemoryMiB: 91_000)] : [],
            temperatures: [Temperature(zone: "acpitz-0", celsius: heat - 3), Temperature(zone: "acpitz-1", celsius: heat - 8)],
            interfaces: info.cx7Interfaces.map {
                InterfaceRate(name: $0.name, rxRate: link * 0.8, txRate: link, rxTotal: 1 << 40, txTotal: 1 << 40,
                              isCX7: true, operUp: true, speedMbps: 200_000, mtu: 9000)
            },
            netRxRate: 2e6 * wave(7) * busy, netTxRate: 5e6 * wave(9) * busy, qsfpRxRate: link * 0.8, qsfpTxRate: link,
            diskReadRate: 4e8 * wave(37) * busy, diskWriteRate: 3e7 * wave(13),
            filesystems: [FilesystemUsage(device: "/dev/nvme0n1p2", mount: "/", total: 3_900 << 30, used: 1_700 << 30)]
        )
    }
}
#endif
