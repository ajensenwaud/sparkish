import Foundation
import Testing
@testable import SparkishCore

@Suite struct NetworkTests {
    // Captured from a DGX Spark (Ubuntu 24.04, ethtool 6.7, mlx5_core 7.0.0-1025-nvidia).
    static let ethtoolRings = """
    Ring parameters for enp1s0f0np0:
    Pre-set maximums:
    RX:\t\t\t8192
    RX Mini:\t\tn/a
    RX Jumbo:\t\tn/a
    TX:\t\t\t8192
    TX push buff len:\tn/a
    Current hardware settings:
    RX:\t\t\t1024
    RX Mini:\t\tn/a
    RX Jumbo:\t\tn/a
    TX:\t\t\t1024
    RX Buf Len:\t\tn/a
    CQE Size:\t\tn/a
    TX Push:\t\toff
    RX Push:\t\toff
    TX push buff len:\tn/a
    TCP data split:\t\tn/a
    """

    static let ethtoolInfo = """
    driver: mlx5_core
    version: 7.0.0-1025-nvidia
    firmware-version: 28.50.1002 (NVD0000000087)
    expansion-rom-version: 
    bus-info: 0000:01:00.0
    supports-statistics: yes
    supports-test: yes
    supports-eeprom-access: no
    supports-register-dump: no
    supports-priv-flags: yes
    """

    @Test func parsesEthtoolRings() throws {
        let rings = try #require(EthtoolParser.rings(Self.ethtoolRings))
        #expect(rings.maximum == RingSizes(rx: 8192, tx: 8192))
        #expect(rings.current == RingSizes(rx: 1024, tx: 1024))
        #expect(!rings.isAtMaximum)
    }

    @Test func parsesLegacyEthtoolRingsAndRejectsErrors() throws {
        let legacy = """
        Ring parameters for eth0:
        Pre-set maximums:
        RX:             4096
        RX Mini:        0
        RX Jumbo:       0
        TX:             4096
        Current hardware settings:
        RX:             4096
        RX Mini:        0
        RX Jumbo:       0
        TX:             4096
        """
        let rings = try #require(EthtoolParser.rings(legacy))
        #expect(rings.isAtMaximum)
        #expect(EthtoolParser.rings("netlink error: Operation not supported") == nil)
    }

    @Test func parsesEthtoolDriverInfo() throws {
        let info = try #require(EthtoolParser.driverInfo(Self.ethtoolInfo))
        #expect(info.driver == "mlx5_core")
        #expect(info.version == "7.0.0-1025-nvidia")
        #expect(info.firmware == "28.50.1002 (NVD0000000087)")
        #expect(info.busInfo == "0000:01:00.0")
        #expect(EthtoolParser.driverInfo("Cannot get driver information: No such device") == nil)
    }

    @Test func parsesInspectionReport() throws {
        let text = """
        @@TOOLS
        perftest=1
        ethtool=1
        netplan=1
        @@SYSCTL
        net.core.rmem_max=4194304 
        net.ipv4.tcp_rmem=4096 131072 33554432 
        net.core.netdev_max_backlog=
        @@PORT enP2p1s0f0np0
        operstate=down
        carrier=0
        speed=-1
        mtu=1500
        maxmtu=9978
        mac=30:c5:99:3f:5e:05
        ipv4=
        rdma=roceP2p1s0f0
        gid=roceP2p1s0f0|0|IB/RoCE v1|fe80:0000:0000:0000:32c5:99ff:fe3f:5e05
        gid=roceP2p1s0f0|1|RoCE v2|fe80:0000:0000:0000:32c5:99ff:fe3f:5e05
        @@ENDPORT
        @@PORT enp1s0f1np1
        operstate=up
        carrier=1
        speed=200000
        mtu=1500
        maxmtu=9978
        mac=30:c5:99:3f:5e:02
        ipv4=10.100.240.2/24
        rdma=rocep1s0f1
        gid=rocep1s0f1|0|IB/RoCE v1|fe80:0000:0000:0000:32c5:99ff:fe3f:5e02
        gid=rocep1s0f1|1|RoCE v2|fe80:0000:0000:0000:32c5:99ff:fe3f:5e02
        gid=rocep1s0f1|2|IB/RoCE v1|0000:0000:0000:0000:0000:ffff:0a64:f002
        gid=rocep1s0f1|3|RoCE v2|0000:0000:0000:0000:0000:ffff:0a64:f002
        @@ETHTOOL_I
        \(Self.ethtoolInfo)
        @@ETHTOOL_G
        \(Self.ethtoolRings)
        @@ENDPORT
        """
        let report = NetworkReportParser.parse(text)
        #expect(report.tools.perftest)
        #expect(!report.tools.iperf3)
        #expect(report.tools.missingPackages == ["iperf3"])
        #expect(report.tools.netplan)
        #expect(report.sysctls["net.core.rmem_max"] == "4194304")
        #expect(report.sysctls["net.ipv4.tcp_rmem"] == "4096 131072 33554432")
        #expect(report.sysctls["net.core.netdev_max_backlog"] == nil)
        #expect(report.ports.map(\.name) == ["enP2p1s0f0np0", "enp1s0f1np1"])

        let down = try #require(report.port("enP2p1s0f0np0"))
        #expect(!down.isUp)
        #expect(down.speedMbps == nil)
        #expect(down.ipv4.isEmpty)
        #expect(down.rings == nil)

        let up = try #require(report.port("enp1s0f1np1"))
        #expect(up.isUp)
        #expect(up.carrier == true)
        #expect(up.speedMbps == 200_000)
        #expect(up.maxMTU == 9978)
        #expect(up.addresses == ["10.100.240.2"])
        #expect(up.driver?.firmware == "28.50.1002 (NVD0000000087)")
        #expect(up.rings?.maximum.rx == 8192)
        #expect(up.rdmaEndpoint(for: "10.100.240.2") == RDMAEndpoint(device: "rocep1s0f1", gidIndex: 3))
        // Without an IPv4 GID, the link-local RoCE v2 entry is the fallback.
        #expect(down.rdmaEndpoint(for: nil) == RDMAEndpoint(device: "roceP2p1s0f0", gidIndex: 1))
    }

    @Test func decodesIPv4MappedGIDs() {
        let mapped = RDMAGid(device: "d", index: 3, type: "RoCE v2", gid: "0000:0000:0000:0000:0000:ffff:c0a8:640a")
        #expect(mapped.ipv4 == "192.168.100.10")
        #expect(mapped.isRoCEv2)
        let linkLocal = RDMAGid(device: "d", index: 1, type: "RoCE v2", gid: "fe80:0000:0000:0000:32c5:99ff:fe3f:5e02")
        #expect(linkLocal.ipv4 == nil)
    }

    // MARK: ping

    @Test func parsesPing() {
        let text = """
        PING 10.100.240.2 (10.100.240.2) from 10.100.240.1 enp1s0f0np0: 56(84) bytes of data.
        64 bytes from 10.100.240.2: icmp_seq=1 ttl=64 time=0.510 ms
        64 bytes from 10.100.240.2: icmp_seq=2 ttl=64 time=0.914 ms

        --- 10.100.240.2 ping statistics ---
        5 packets transmitted, 5 received, 0% packet loss, time 819ms
        rtt min/avg/max/mdev = 0.510/0.675/0.914/0.138 ms
        """
        let result = PingParser.parse(text, payloadBytes: 56)
        #expect(result.transmitted == 5)
        #expect(result.received == 5)
        #expect(result.passed)
        #expect(result.loss == 0)
        #expect(result.avgMs == 0.675)
        #expect(result.mdevMs == 0.138)
        #expect(result.message == nil)
    }

    @Test func parsesFailedJumboPing() {
        let text = """
        PING 10.100.240.2 (10.100.240.2) from 10.100.240.1 enp1s0f0np0: 8972(9000) bytes of data.
        ping: local error: message too long, mtu=1500
        ping: local error: message too long, mtu=1500
        ping: local error: message too long, mtu=1500

        --- 10.100.240.2 ping statistics ---
        3 packets transmitted, 0 received, +3 errors, 100% packet loss, time 413ms
        """
        let result = PingParser.parse(text, payloadBytes: 8972)
        #expect(result.transmitted == 3)
        #expect(result.received == 0)
        #expect(result.errors == 3)
        #expect(!result.passed)
        #expect(result.loss == 1)
        #expect(result.avgMs == nil)
        #expect(result.frameBytes == 9000)
        #expect(result.message == "ping: local error: message too long, mtu=1500")
    }

    // MARK: iperf3

    static func iperfSum(start: Double, end: Double, bps: Double, retransmits: Int? = nil, sender: Bool = true) -> String {
        let retr = retransmits.map { "\"retransmits\": \($0), " } ?? ""
        return """
        {"start": \(start), "end": \(end), "seconds": \(end - start), "bytes": \(Int(bps * (end - start) / 8)), \
        "bits_per_second": \(bps), \(retr)"omitted": false, "sender": \(sender)}
        """
    }

    static let iperfJSON = """
    {
      "start": {"connected": [], "version": "iperf 3.16", "test_start": {"protocol": "TCP", "num_streams": 4, "duration": 2}},
      "intervals": [
        {"streams": [], "sum": \(iperfSum(start: 0, end: 1.000041, bps: 9.21e10, retransmits: 12))},
        {"streams": [], "sum": \(iperfSum(start: 1.000041, end: 2.000032, bps: 9.43e10, retransmits: 0))}
      ],
      "end": {
        "streams": [],
        "sum_sent": \(iperfSum(start: 0, end: 2.000032, bps: 9.32e10, retransmits: 12)),
        "sum_received": \(iperfSum(start: 0, end: 2.000514, bps: 9.31e10, sender: true)),
        "cpu_utilization_percent": {"host_total": 41.5, "host_user": 1.2, "host_system": 40.3,
                                    "remote_total": 63.25, "remote_user": 2, "remote_system": 61.25},
        "sender_tcp_congestion": "cubic", "receiver_tcp_congestion": "cubic"
      }
    }
    """

    @Test func parsesIperfJSON() throws {
        let result = try IperfParser.parse(Self.iperfJSON)
        #expect(result.sentBitsPerSecond == 9.32e10)
        #expect(result.receivedBitsPerSecond == 9.31e10)
        #expect(result.totalBitsPerSecond == 9.31e10)
        #expect(result.retransmits == 12)
        #expect(result.hostCPUPercent == 41.5)
        #expect(result.remoteCPUPercent == 63.25)
        #expect(result.reverseReceivedBitsPerSecond == nil)
        #expect(result.intervals.count == 2)
        #expect(result.intervals[1].bitsPerSecond == 9.43e10)
        #expect(result.intervals[0].retransmits == 12)
        #expect(abs(result.seconds - 2.000514) < 1e-9)
    }

    @Test func parsesBidirectionalIperfJSON() throws {
        let json = """
        {"intervals": [{"streams": [], "sum": \(Self.iperfSum(start: 0, end: 1, bps: 8e10, retransmits: 3)),
                        "sum_bidir_reverse": \(Self.iperfSum(start: 0, end: 1, bps: 7e10, retransmits: 1, sender: false))}],
         "end": {"sum_sent": \(Self.iperfSum(start: 0, end: 1, bps: 8e10, retransmits: 3)),
                 "sum_received": \(Self.iperfSum(start: 0, end: 1, bps: 7.9e10)),
                 "sum_sent_bidir_reverse": \(Self.iperfSum(start: 0, end: 1, bps: 7e10, retransmits: 1, sender: false)),
                 "sum_received_bidir_reverse": \(Self.iperfSum(start: 0, end: 1, bps: 6.9e10, sender: false))}}
        """
        let result = try IperfParser.parse(json)
        #expect(result.reverseSentBitsPerSecond == 7e10)
        #expect(result.reverseRetransmits == 1)
        #expect(result.totalBitsPerSecond == 7.9e10 + 6.9e10)
        #expect(result.intervals.first?.reverseBitsPerSecond == 7e10)
    }

    @Test func surfacesIperfErrors() {
        let json = """
        {"start": {"connected": []}, "intervals": [], "end": {},
         "error": "unable to connect to server - server may have stopped running or use a different port, firewall issue, etc.: Connection refused"}
        """
        #expect(throws: NetworkParseError.self) { try IperfParser.parse(json) }
        #expect(throws: NetworkParseError.self) { try IperfParser.parse("iperf3: error - unable to connect") }
    }

    @Test func parsesIperfJSONStream() throws {
        let lines = [
            #"{"event":"start","data":{"version":"iperf 3.17"}}"#,
            #"{"event":"interval","data":{"streams":[],"sum":\#(Self.iperfSum(start: 0, end: 1, bps: 9e10, retransmits: 4))}}"#,
            "",
            #"{"event":"interval","data":{"streams":[],"sum":\#(Self.iperfSum(start: 1, end: 2, bps: 9.4e10, retransmits: 0))}}"#,
            #"{"event":"end","data":{"sum_sent":\#(Self.iperfSum(start: 0, end: 2, bps: 9.2e10, retransmits: 4)),"sum_received":\#(Self.iperfSum(start: 0, end: 2, bps: 9.19e10))}}"#,
        ]
        #expect(IperfParser.streamEvent(lines[0]) == .start)
        #expect(IperfParser.streamEvent(lines[1]) == .interval(IperfInterval(start: 0, end: 1, bitsPerSecond: 9e10, retransmits: 4)))
        #expect(IperfParser.streamEvent(lines[2]) == nil)
        #expect(IperfParser.streamEvent(lines[4]) == .end)
        #expect(IperfParser.streamEvent(#"{"event":"error","data":"unable to connect"}"#) == .error("unable to connect"))

        let result = try IperfParser.parse(streamLines: lines)
        #expect(result.intervals.map(\.bitsPerSecond) == [9e10, 9.4e10])
        #expect(result.receivedBitsPerSecond == 9.19e10)
        #expect(throws: NetworkParseError.iperf("unable to connect")) {
            try IperfParser.parse(streamLines: [#"{"event":"error","data":"unable to connect"}"#])
        }
    }

    // MARK: perftest

    // Captured from ib_write_bw 6.20 between two DGX Sparks (4 QPs, 5 s duration mode).
    static let ibWriteBW = """
     WARNING: BW peak won't be measured in this run.
    ---------------------------------------------------------------------------------------
                        RDMA_Write BW Test
     Dual-port       : OFF\t\tDevice         : rocep1s0f0
     Number of qps   : 4\t\tTransport type : IB
     Connection type : RC\t\tUsing SRQ      : OFF
     PCIe relax order: ON
     ibv_wr* API     : ON
     TX depth        : 128
     CQ Moderation   : 1
     Mtu             : 1024[B]
     Link type       : Ethernet
     GID index       : 3
     Max inline data : 0[B]
     rdma_cm QPs\t : OFF
     Data ex. method : Ethernet
    ---------------------------------------------------------------------------------------
     local address: LID 0000 QPN 0x6623 PSN 0x20c7d2 RKey 0x18cd00 VAddr 0x00ff70ee64d000
     GID: 00:00:00:00:00:00:00:00:00:00:255:255:10:100:240:01
     remote address: LID 0000 QPN 0x6723 PSN 0xb741e8 RKey 0x1d8300 VAddr 0x00f1a13c5bd000
     GID: 00:00:00:00:00:00:00:00:00:00:255:255:10:100:240:02
    ---------------------------------------------------------------------------------------
     #bytes     #iterations    BW peak[Gb/sec]    BW average[Gb/sec]   MsgRate[Mpps]
     65536      635863           0.00               111.12 \t\t   0.211953
    ---------------------------------------------------------------------------------------
    """

    @Test func parsesIbWriteBW() throws {
        let result = try PerftestParser.parse(Self.ibWriteBW)
        #expect(result.messageBytes == 65536)
        #expect(result.iterations == 635_863)
        #expect(result.peakGbps == nil)
        #expect(result.averageGbps == 111.12)
        #expect(result.messageRateMpps == 0.211953)
        #expect(result.device == "rocep1s0f0")
        #expect(result.gidIndex == 3)
        #expect(result.queuePairs == 4)
        #expect(result.linkType == "Ethernet")
        #expect(result.mtu == "1024[B]")
    }

    @Test func parsesIbWriteBWInMiB() throws {
        let text = """
         #bytes     #iterations    BW peak[MB/sec]    BW average[MB/sec]   MsgRate[Mpps]
         65536      5000             11000.50            10900.00  \t\t   0.174400
        """
        let result = try PerftestParser.parse(text)
        #expect(abs(result.averageGbps - 10900 * 8 * 1_048_576 / 1e9) < 1e-9)
        #expect(result.peakGbps != nil)
    }

    @Test func surfacesIbWriteBWConnectionErrors() {
        let text = """
        Couldn't connect to 10.100.240.2:18599
        Unable to open file descriptor for socket connection
         Unable to init the socket connection
        """
        #expect(throws: NetworkParseError.perftest(
            "Couldn't connect to 10.100.240.2:18599 · Unable to open file descriptor for socket connection · Unable to init the socket connection"
        )) { try PerftestParser.parse(text) }
    }

    // MARK: netplan & tuning

    // `sudo netplan get ethernets` on a Spark whose CX-7 links were configured through NetworkManager.
    static let netplanEthernets = """
    enP2p1s0f0np0:
      addresses:
      - "10.100.241.1/24"
      dhcp4: false
      networkmanager:
        uuid: "52bbae20-17b3-47f3-9b7e-2d64a5e80554"
    enp1s0f0np0:
      addresses:
      - "10.100.240.1/24"
      dhcp4: false
      networkmanager:
        uuid: "eae0b24c-d135-484d-b23e-53b81e205538"
    NM-1c2d:
      renderer: NetworkManager
      match:
        name: "enp1s0f1np1"
      networkmanager:
        uuid: "1c2d"
    """

    @Test func findsNetplanDefinitions() {
        #expect(NetplanParser.definitionID(forInterface: "enp1s0f0np0", in: Self.netplanEthernets) == "enp1s0f0np0")
        #expect(NetplanParser.definitionID(forInterface: "enp1s0f1np1", in: Self.netplanEthernets) == "NM-1c2d")
        #expect(NetplanParser.definitionID(forInterface: "enP2p1s0f1np1", in: Self.netplanEthernets) == nil)
        #expect(NetplanParser.definitionID(forInterface: "enp1s0f0np0", in: "null") == nil)
    }

    @Test func judgesSysctls() throws {
        let rmem = try #require(QSFPTuning.sysctls.first { $0.key == "net.ipv4.tcp_rmem" })
        #expect(!QSFPTuning.isSatisfied(rmem, current: "4096 131072 33554432"))
        #expect(QSFPTuning.isSatisfied(rmem, current: "4096 87380 2147483647"))
        #expect(!QSFPTuning.isSatisfied(rmem, current: nil))
        let rmemMax = try #require(QSFPTuning.sysctls.first { $0.key == "net.core.rmem_max" })
        #expect(!QSFPTuning.isSatisfied(rmemMax, current: "4194304"))
        #expect(QSFPTuning.isSatisfied(rmemMax, current: "2147483647"))
        #expect(QSFPTuning.targetMTU(maxMTU: 9978) == 9000)
        #expect(QSFPTuning.targetMTU(maxMTU: 4200) == 4200)
    }

    @Test func scoresSpeedTests() {
        let a = UUID(), b = UUID()
        var record = SpeedTestRecord(
            config: SpeedTestConfig(kind: .rdma, direction: .bidirectional, parallel: 4, duration: 5),
            aNode: a, bNode: b, aName: "spark-a", bName: "spark-b", aInterface: "enp1s0f0np0", bInterface: "enp1s0f1np1",
            aAddress: "10.100.240.1", bAddress: "10.100.240.2", linkSpeedMbps: 200_000,
            rdma: RDMAResult(messageBytes: 65536, iterations: 1, peakGbps: nil, averageGbps: 200, messageRateMpps: nil))
        #expect(record.lineRateFraction == 0.5)
        record.config.direction = .forward
        #expect(record.lineRateFraction == 1)
        #expect(record.pairKey == SpeedTestRecord.pairKey(b, a))
    }
}
