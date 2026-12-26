import Foundation

// MARK: - Port inspection

/// RX/TX ring sizes reported by `ethtool -g`. `nil` when the driver reports `n/a`.
public struct RingSizes: Sendable, Hashable, Codable {
    public var rx: Int?
    public var tx: Int?

    public init(rx: Int? = nil, tx: Int? = nil) {
        self.rx = rx
        self.tx = tx
    }
}

/// `ethtool -g`: hardware maximums and current ring sizes.
public struct RingParameters: Sendable, Hashable, Codable {
    public var maximum: RingSizes
    public var current: RingSizes

    public init(maximum: RingSizes, current: RingSizes) {
        self.maximum = maximum
        self.current = current
    }

    /// Whether both rings already use the hardware maximum (rings the driver doesn't report count as satisfied).
    public var isAtMaximum: Bool {
        (maximum.rx == nil || current.rx == maximum.rx) && (maximum.tx == nil || current.tx == maximum.tx)
    }
}

/// `ethtool -i`: driver and firmware identification.
public struct DriverInfo: Sendable, Hashable, Codable {
    public var driver: String = ""
    public var version: String = ""
    public var firmware: String = ""
    public var busInfo: String = ""

    public init(driver: String = "", version: String = "", firmware: String = "", busInfo: String = "") {
        self.driver = driver
        self.version = version
        self.firmware = firmware
        self.busInfo = busInfo
    }
}

/// One entry of an RDMA device's GID table that belongs to a netdev.
public struct RDMAGid: Sendable, Hashable, Codable {
    public var device: String
    public var index: Int
    /// `RoCE v2` or `IB/RoCE v1`.
    public var type: String
    public var gid: String

    public init(device: String, index: Int, type: String, gid: String) {
        self.device = device
        self.index = index
        self.type = type
        self.gid = gid
    }

    public var isRoCEv2: Bool { type.lowercased().contains("v2") }

    /// The IPv4 address of an IPv4-mapped GID (`::ffff:a.b.c.d`), else `nil`.
    public var ipv4: String? {
        let groups = gid.split(separator: ":", omittingEmptySubsequences: false)
        guard groups.count == 8,
              groups[0..<5].allSatisfy({ Int($0, radix: 16) == 0 }),
              groups[5].lowercased() == "ffff",
              let high = UInt32(groups[6], radix: 16), let low = UInt32(groups[7], radix: 16)
        else { return nil }
        return [high >> 8, high & 0xFF, low >> 8, low & 0xFF].map(String.init).joined(separator: ".")
    }
}

/// The RDMA device (and RoCE v2 GID index) to use for traffic on one netdev.
public struct RDMAEndpoint: Sendable, Hashable, Codable {
    public var device: String
    public var gidIndex: Int?

    public init(device: String, gidIndex: Int?) {
        self.device = device
        self.gidIndex = gidIndex
    }
}

/// Everything Sparkish knows about one ConnectX-7 netdev.
public struct PortDetails: Sendable, Hashable, Codable, Identifiable {
    public var name: String
    public var operState: String = ""
    public var carrier: Bool?
    public var speedMbps: Int?
    public var mtu: Int?
    public var maxMTU: Int?
    public var mac: String = ""
    /// CIDR form, e.g. `192.168.100.10/24`.
    public var ipv4: [String] = []
    public var driver: DriverInfo?
    public var rings: RingParameters?
    /// RDMA devices on this netdev's PCI function (`/sys/class/net/<if>/device/infiniband/*`).
    public var rdmaDevices: [String] = []
    public var gids: [RDMAGid] = []

    public init(name: String) { self.name = name }

    public var id: String { name }
    public var isUp: Bool { operState == "up" }

    /// IPv4 addresses without prefix length.
    public var addresses: [String] { ipv4.map { String($0.split(separator: "/").first ?? "") } }

    /// RDMA device and GID index for RoCE v2 traffic sourced from `address`: the RoCE v2 GID mapped from that
    /// IPv4 address, then any IPv4-mapped RoCE v2 GID, then any RoCE v2 GID; `nil` index lets perftest choose.
    public func rdmaEndpoint(for address: String?) -> RDMAEndpoint? {
        let v2 = gids.filter(\.isRoCEv2)
        let pick = v2.first { address != nil && $0.ipv4 == address }
            ?? v2.first { $0.ipv4 != nil }
            ?? v2.first
        if let pick { return RDMAEndpoint(device: pick.device, gidIndex: pick.index) }
        return rdmaDevices.first.map { RDMAEndpoint(device: $0, gidIndex: nil) }
    }
}

/// Test and configuration tooling present on a node.
public struct NetworkTools: Sendable, Hashable, Codable {
    /// e.g. `3.16`; `nil` when iperf3 isn't installed.
    public var iperf3Version: String?
    /// iperf3 ≥ 3.17 can stream JSON events (`--json-stream`), enabling live interval charts.
    public var iperf3JSONStream = false
    /// perftest's `ib_write_bw`.
    public var perftest = false
    public var ethtool = false
    /// `netplan` is installed and `/etc/netplan` holds YAML.
    public var netplan = false
    /// Sparkish netplan drop-ins already present.
    public var netplanDropIns: [String] = []
    /// `/etc/sysctl.d/99-sparkish-qsfp.conf` exists.
    public var sysctlFile = false

    public init() {}

    public var iperf3: Bool { iperf3Version != nil }

    /// Debian packages still needed for the speed tests.
    public var missingPackages: [String] {
        (iperf3 ? [] : ["iperf3"]) + (perftest ? [] : ["perftest"])
    }
}

/// Result of inspecting one node's ConnectX-7 ports, tooling and TCP buffer sysctls.
public struct NodeNetworkReport: Sendable, Hashable, Codable {
    public var ports: [PortDetails] = []
    public var tools = NetworkTools()
    /// Current values keyed by sysctl name, whitespace-normalised (`4096 131072 6291456`).
    public var sysctls: [String: String] = [:]
    public var collectedAt = Date()

    public init() {}

    public func port(_ name: String) -> PortDetails? { ports.first { $0.name == name } }
}

// MARK: - Connectivity

/// Summary of a `ping` run.
public struct PingResult: Sendable, Hashable, Codable {
    public var transmitted: Int = 0
    public var received: Int = 0
    public var errors: Int = 0
    public var minMs: Double?
    public var avgMs: Double?
    public var maxMs: Double?
    public var mdevMs: Double?
    /// ICMP payload size (`-s`), 56 by default.
    public var payloadBytes: Int
    /// First diagnostic line, e.g. `ping: local error: message too long, mtu=1500`.
    public var message: String?

    public init(payloadBytes: Int) { self.payloadBytes = payloadBytes }

    public var loss: Double { transmitted == 0 ? 1 : 1 - Double(received) / Double(transmitted) }
    public var passed: Bool { transmitted > 0 && received == transmitted }
    /// Frame size on the wire (IP + ICMP headers).
    public var frameBytes: Int { payloadBytes + 28 }
}

/// Latency check plus a don't-fragment jumbo-frame probe across one link.
public struct ConnectivityResult: Sendable, Hashable, Codable {
    public var date: Date
    /// Node that sent the latency pings.
    public var source: UUID
    public var latency: PingResult
    /// Probe sent at the larger of the two ends' MTUs; `nil` when the MTUs are unknown.
    public var jumbo: PingResult?
    public var jumboSource: UUID?
    public var mtuA: Int?
    public var mtuB: Int?

    public init(date: Date = Date(), source: UUID, latency: PingResult, jumbo: PingResult?, jumboSource: UUID?,
                mtuA: Int?, mtuB: Int?) {
        self.date = date
        self.source = source
        self.latency = latency
        self.jumbo = jumbo
        self.jumboSource = jumboSource
        self.mtuA = mtuA
        self.mtuB = mtuB
    }

    public var mtuMismatch: Bool {
        guard let mtuA, let mtuB else { return false }
        return mtuA != mtuB
    }
}

// MARK: - Speed tests

/// One second (or so) of an iperf3 run.
public struct IperfInterval: Sendable, Hashable, Codable {
    public var start: Double
    public var end: Double
    public var bitsPerSecond: Double
    /// The server→client half of a `--bidir` run.
    public var reverseBitsPerSecond: Double?
    public var retransmits: Int?

    public init(start: Double, end: Double, bitsPerSecond: Double, reverseBitsPerSecond: Double? = nil,
                retransmits: Int? = nil) {
        self.start = start
        self.end = end
        self.bitsPerSecond = bitsPerSecond
        self.reverseBitsPerSecond = reverseBitsPerSecond
        self.retransmits = retransmits
    }
}

/// Summary of an iperf3 TCP run.
public struct IperfResult: Sendable, Hashable, Codable {
    public var sentBitsPerSecond: Double
    public var receivedBitsPerSecond: Double
    public var retransmits: Int?
    /// `--bidir`: the server→client direction.
    public var reverseSentBitsPerSecond: Double?
    public var reverseReceivedBitsPerSecond: Double?
    public var reverseRetransmits: Int?
    public var hostCPUPercent: Double?
    public var remoteCPUPercent: Double?
    public var seconds: Double
    public var intervals: [IperfInterval]

    public init(sentBitsPerSecond: Double, receivedBitsPerSecond: Double, retransmits: Int?,
                reverseSentBitsPerSecond: Double? = nil, reverseReceivedBitsPerSecond: Double? = nil,
                reverseRetransmits: Int? = nil, hostCPUPercent: Double? = nil, remoteCPUPercent: Double? = nil,
                seconds: Double, intervals: [IperfInterval]) {
        self.sentBitsPerSecond = sentBitsPerSecond
        self.receivedBitsPerSecond = receivedBitsPerSecond
        self.retransmits = retransmits
        self.reverseSentBitsPerSecond = reverseSentBitsPerSecond
        self.reverseReceivedBitsPerSecond = reverseReceivedBitsPerSecond
        self.reverseRetransmits = reverseRetransmits
        self.hostCPUPercent = hostCPUPercent
        self.remoteCPUPercent = remoteCPUPercent
        self.seconds = seconds
        self.intervals = intervals
    }

    /// Goodput delivered across the link: received rate, plus the reverse direction for `--bidir`.
    public var totalBitsPerSecond: Double { receivedBitsPerSecond + (reverseReceivedBitsPerSecond ?? 0) }
}

/// Summary of a perftest `ib_write_bw` run.
public struct RDMAResult: Sendable, Hashable, Codable {
    public var messageBytes: Int
    public var iterations: Int
    /// `nil` in duration mode (perftest reports 0.00).
    public var peakGbps: Double?
    public var averageGbps: Double
    public var messageRateMpps: Double?
    public var device: String?
    public var gidIndex: Int?
    public var queuePairs: Int?
    public var linkType: String?
    /// Active RoCE path MTU, e.g. `4096[B]`.
    public var mtu: String?

    public init(messageBytes: Int, iterations: Int, peakGbps: Double?, averageGbps: Double, messageRateMpps: Double?,
                device: String? = nil, gidIndex: Int? = nil, queuePairs: Int? = nil, linkType: String? = nil,
                mtu: String? = nil) {
        self.messageBytes = messageBytes
        self.iterations = iterations
        self.peakGbps = peakGbps
        self.averageGbps = averageGbps
        self.messageRateMpps = messageRateMpps
        self.device = device
        self.gidIndex = gidIndex
        self.queuePairs = queuePairs
        self.linkType = linkType
        self.mtu = mtu
    }
}

public enum SpeedTestKind: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case tcp
    case rdma

    public var id: String { rawValue }
    public var title: String { self == .tcp ? "TCP · iperf3" : "RDMA · ib_write_bw" }
    public var shortTitle: String { self == .tcp ? "TCP" : "RDMA" }
}

public enum SpeedTestDirection: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    /// A sends to B.
    case forward
    /// B sends to A.
    case reverse
    case bidirectional

    public var id: String { rawValue }
}

public struct SpeedTestConfig: Sendable, Hashable, Codable {
    public var kind: SpeedTestKind
    public var direction: SpeedTestDirection
    /// iperf3 parallel streams (`-P`) or perftest queue pairs (`-q`).
    public var parallel: Int
    public var duration: Int

    public init(kind: SpeedTestKind = .tcp, direction: SpeedTestDirection = .forward, parallel: Int = 4,
                duration: Int = 10) {
        self.kind = kind
        self.direction = direction
        self.parallel = parallel
        self.duration = duration
    }
}

/// A finished speed test across one QSFP link; the payload of `network.speed` records.
public struct SpeedTestRecord: Sendable, Hashable, Codable {
    public static let recordKind = "network.speed"

    public var date: Date
    public var config: SpeedTestConfig
    public var aNode: UUID
    public var bNode: UUID
    public var aName: String
    public var bName: String
    public var aInterface: String
    public var bInterface: String
    public var aAddress: String
    public var bAddress: String
    /// Negotiated link speed (lower of the two ends), for scoring against line rate.
    public var linkSpeedMbps: Int?
    public var tcp: IperfResult?
    public var rdma: RDMAResult?

    public init(date: Date = Date(), config: SpeedTestConfig, aNode: UUID, bNode: UUID, aName: String, bName: String,
                aInterface: String, bInterface: String, aAddress: String, bAddress: String, linkSpeedMbps: Int?,
                tcp: IperfResult? = nil, rdma: RDMAResult? = nil) {
        self.date = date
        self.config = config
        self.aNode = aNode
        self.bNode = bNode
        self.aName = aName
        self.bName = bName
        self.aInterface = aInterface
        self.bInterface = bInterface
        self.aAddress = aAddress
        self.bAddress = bAddress
        self.linkSpeedMbps = linkSpeedMbps
        self.tcp = tcp
        self.rdma = rdma
    }

    /// Order-independent identity of the node pair.
    public static func pairKey(_ a: UUID, _ b: UUID) -> String {
        [a.uuidString, b.uuidString].sorted().joined(separator: "|")
    }

    public var pairKey: String { Self.pairKey(aNode, bNode) }

    /// Headline throughput in bit/s.
    public var bitsPerSecond: Double {
        if let tcp { return tcp.totalBitsPerSecond }
        if let rdma { return rdma.averageGbps * 1e9 }
        return 0
    }

    /// Fraction of line rate achieved (bidirectional tests are scored against both directions' capacity).
    public var lineRateFraction: Double? {
        guard let linkSpeedMbps, linkSpeedMbps > 0 else { return nil }
        let capacity = Double(linkSpeedMbps) * 1e6 * (config.direction == .bidirectional ? 2 : 1)
        return bitsPerSecond / capacity
    }

    public var directionLabel: String {
        switch config.direction {
        case .forward: "\(aName) → \(bName)"
        case .reverse: "\(bName) → \(aName)"
        case .bidirectional: "\(aName) ⇄ \(bName)"
        }
    }

    public var title: String {
        "\(config.kind.shortTitle) \(directionLabel) \(String(format: "%.1f", bitsPerSecond / 1e9)) Gb/s"
    }
}

// MARK: - Tuning state

/// Values a node had before Sparkish tuned it, so Revert can restore them. Stored under `network.originals.<node>`.
public struct NetworkOriginals: Sendable, Hashable, Codable {
    public var mtu: [String: Int] = [:]
    public var rings: [String: RingSizes] = [:]
    public var sysctls: [String: String] = [:]

    public init() {}

    public static func key(for node: UUID) -> String { "network.originals.\(node.uuidString)" }

    public var isEmpty: Bool { mtu.isEmpty && rings.isEmpty && sysctls.isEmpty }
}
