import Foundation
import Testing
@testable import SparkishCore

@Suite struct MetricsTests {
    /// Two snapshots one second apart in the format `RemoteScripts.metricsLoop` prints on a GB10.
    static func snapshot(time: String, cpu: String, core0: String, core1: String,
                         eth: (UInt64, UInt64), qsfp: (UInt64, UInt64), nvme: (UInt64, UInt64)) -> [String] {
        """
        @@BEGIN \(time)
        @@STAT
        \(cpu)
        \(core0)
        \(core1)
        @@MEM
        MemTotal:       128000000 kB
        MemFree:         20000000 kB
        MemAvailable:    96000000 kB
        Buffers:           100000 kB
        Cached:          30000000 kB
        SwapTotal:        8000000 kB
        SwapFree:         6000000 kB
        @@LOAD
        1.50 1.25 0.75 2/900 12345
        @@UPTIME
        86523.12 1000.00
        @@NET
            lo: 1000 10 0 0 0 0 0 0 1000 10 0 0 0 0 0 0
        enP7s7: \(eth.0) 100 0 0 0 0 0 0 \(eth.1) 100 0 0 0 0 0 0
        enp1s0f0np0: \(qsfp.0) 100 0 0 0 0 0 0 \(qsfp.1) 100 0 0 0 0 0 0
        docker0: 5000 10 0 0 0 0 0 0 5000 10 0 0 0 0 0 0
        @@DISK
         259       0 nvme0n1 100 0 \(nvme.0) 0 50 0 \(nvme.1) 0 0 0 0 0 0 0 0 0 0
         259       1 nvme0n1p1 100 0 \(nvme.0) 0 50 0 \(nvme.1) 0 0 0 0 0 0 0 0 0 0
        @@DF
        /dev/nvme0n1p2 3936818806784 1181045641216 2555773165568 32% /
        /dev/nvme0n1p1 535805952 6500352 529305600 2% /boot/efi
        @@GPU
        NVIDIA GB10, 87, 61, 42.37, 2405, 4266, [N/A], [N/A], P0, 3003
        @@GPUPROC
        4242, /usr/bin/python3, [N/A]
        @@THERMAL
        acpitz 45000
        acpitz 52500
        @@FREQ
        3000000
        2000000
        @@CX7
        enp1s0f0np0 up 200000 9000
        @@END
        """.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    static let first = snapshot(time: "1000.0", cpu: "cpu  100 0 100 800 0 0 0 0 0 0",
                                core0: "cpu0 50 0 50 400 0 0 0 0 0 0", core1: "cpu1 50 0 50 400 0 0 0 0 0 0",
                                eth: (1000, 2000), qsfp: (0, 0), nvme: (0, 0))
    static let second = snapshot(time: "1001.0", cpu: "cpu  250 0 150 900 0 0 0 0 0 0",
                                 core0: "cpu0 150 0 100 400 0 0 0 0 0 0", core1: "cpu1 100 0 100 500 0 0 0 0 0 0",
                                 eth: (126_000, 2000 + 250_000), qsfp: (25_000_000_000, 1_000_000_000),
                                 nvme: (2048, 4096))

    @Test func computesRatesAndUsage() throws {
        let a = SnapshotParser.parse(Self.first)
        let b = SnapshotParser.parse(Self.second)
        let sample = try #require(MetricsCalculator.sample(previous: a, current: b))

        // Δbusy = 200, Δtotal = 300.
        #expect(abs(sample.cpuUsage - 2.0 / 3.0) < 1e-9)
        #expect(sample.coreUsage.count == 2)
        #expect(sample.coreUsage[0] == 1.0)
        #expect(abs(sample.coreUsage[1] - 0.5) < 1e-9)
        #expect(sample.cpuFrequencyMHz == 2500)
        #expect(sample.load == [1.5, 1.25, 0.75])

        #expect(sample.memTotal == 128_000_000 * 1024)
        #expect(sample.memUsed == 32_000_000 * 1024)
        #expect(sample.swapUsed == 2_000_000 * 1024)

        // Ethernet counted as network; docker and loopback excluded; CX-7 counted separately.
        #expect(sample.netRxRate == 125_000)
        #expect(sample.netTxRate == 250_000)
        #expect(sample.qsfpRxRate == 25_000_000_000)
        #expect(sample.qsfpTxRate == 1_000_000_000)
        let port = try #require(sample.interfaces.first)
        #expect(port.name == "enp1s0f0np0" && port.isCX7 && port.operUp == true)
        #expect(port.speedMbps == 200_000 && port.mtu == 9000)
        #expect(!sample.interfaces.contains { $0.name == "lo" })

        // Partitions are not double counted: 2048 sectors × 512 B.
        #expect(sample.diskReadRate == 2048 * 512)
        #expect(sample.diskWriteRate == 4096 * 512)
        #expect(sample.filesystems.map(\.mount) == ["/"])
    }

    @Test func parsesUnifiedMemoryGPU() throws {
        let snapshot = SnapshotParser.parse(Self.second)
        let gpu = try #require(snapshot.gpu)
        #expect(gpu.name == "NVIDIA GB10")
        #expect(gpu.utilization == 0.87)
        #expect(gpu.temperature == 61)
        #expect(gpu.powerWatts == 42.37)
        #expect(gpu.maxSmClockMHz == 3003)
        #expect(gpu.memUsedMiB == nil && gpu.memTotalMiB == nil)
        #expect(snapshot.gpuProcesses == [GPUProcess(pid: 4242, name: "/usr/bin/python3", usedMemoryMiB: nil)])
        #expect(snapshot.temperatures.map(\.zone) == ["acpitz", "acpitz 2"])
    }

    @Test func firstSnapshotHasNoSample() {
        #expect(MetricsCalculator.sample(previous: nil, current: SnapshotParser.parse(Self.first)) == nil)
    }

    @Test func parsesSystemInfo() {
        let info = SystemInfoParser.parse("""
        hostname=spark-01
        kernel=6.11.0-1016-nvidia
        os=Ubuntu 24.04.3 LTS
        cpu=Cortex-X925
        cores=20
        memtotal=131072000000
        gpu=NVIDIA GB10
        driver=580.95.05
        cuda=13.0
        cx7=enp1s0f0np0 4c:bb:47:00:00:01 192.168.100.10/24
        cx7=enp1s0f1np1 4c:bb:47:00:00:02\u{20}
        """)
        #expect(info.hostname == "spark-01")
        #expect(info.cpuCores == 20)
        #expect(info.cudaVersion == "13.0")
        #expect(info.cx7Interfaces.count == 2)
        #expect(info.cx7Interfaces[0].ipv4 == ["192.168.100.10/24"])
        #expect(info.cx7Interfaces[1].ipv4.isEmpty)
    }
}

@Suite struct QSFPTopologyTests {
    func info(_ addresses: [(String, [String])]) -> SystemInfo {
        var info = SystemInfo()
        info.cx7Interfaces = addresses.map { CX7Interface(name: $0.0, ipv4: $0.1, mac: "") }
        return info
    }

    @Test func pairsNodesOnSharedSubnet() throws {
        let a = UUID(), b = UUID(), c = UUID()
        let links = QSFPTopology.links([
            a: info([("enp1s0f0np0", ["192.168.100.10/24"])]),
            b: info([("enp1s0f0np0", ["192.168.100.11/24"])]),
            c: info([("enp1s0f0np0", ["192.168.200.12/24"])]),
        ])
        let link = try #require(links.first)
        #expect(links.count == 1)
        #expect(Set([link.a, link.b]) == [a, b])
        #expect(link.subnet == "192.168.100.0/24")
        #expect(link.peer(of: a) == b && link.peer(of: c) == nil)
    }

    @Test func ignoresSameNodeAndMissingAddresses() {
        let a = UUID()
        let links = QSFPTopology.links([
            a: info([("p0", ["10.0.0.1/30"]), ("p1", ["10.0.0.2/30"])]),
            UUID(): info([("p0", [])]),
        ])
        #expect(links.isEmpty)
    }
}

@Suite struct HistoryStoreTests {
    @Test func roundTripsNodesSamplesAndRecords() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sparkish-\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try HistoryStore(url: url)

        let node = SparkNode(name: "spark-01", ssh: SSHTarget(host: "spark-01.local", port: 2222, user: "nvidia"), llmPort: 8888)
        try await store.save(node)
        let loaded = try #require(try await store.loadNodes().first)
        #expect(loaded.id == node.id && loaded.name == node.name && loaded.ssh == node.ssh && loaded.llmPort == 8888)

        let a = SnapshotParser.parse(MetricsTests.first), b = SnapshotParser.parse(MetricsTests.second)
        var sample = try #require(MetricsCalculator.sample(previous: a, current: b))
        sample.timestamp = Date()
        try await store.record(sample, node: node.id)
        let points = try await store.history(node: node.id, metric: .gpuUtil,
                                             from: Date().addingTimeInterval(-60), to: Date().addingTimeInterval(1))
        #expect(points.count == 1)
        #expect(points.first?.average == 0.87)

        let record = StoredRecord(nodeID: node.id, kind: "test", title: "Run", payload: Data("{}".utf8))
        try await store.save(record)
        #expect(try await store.records(kind: "test").map(\.id) == [record.id])

        try await store.deleteNode(node.id)
        #expect(try await store.loadNodes().isEmpty)
        #expect(try await store.records(kind: "test").isEmpty)
        #expect(try await store.statistics().sampleCount == 0)
    }
}
