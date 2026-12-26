import Foundation

/// A kernel setting Sparkish recommends for 200 Gb/s links.
public struct SysctlRecommendation: Sendable, Hashable, Identifiable {
    public var key: String
    public var value: String
    public var purpose: String
    public var id: String { key }
}

/// Recommended settings for ConnectX-7 QSFP links and the files that persist them.
public enum QSFPTuning {
    /// Jumbo frames; the CX-7 allows up to 9978 but 9000 is the interoperable convention.
    public static let jumboMTU = 9000
    public static let sysctlPath = "/etc/sysctl.d/99-sparkish-qsfp.conf"

    /// TCP buffer limits from ESnet's host tuning guide for 100 Gb/s+ hosts (fasterdata.es.net/host-tuning/linux):
    /// let sockets grow to 2 GiB-1 and autotune up to 1 GiB, keeping Linux's default initial sizes so idle sockets
    /// stay small. The single-stream bandwidth-delay product at 200 Gb/s and ~0.5 ms RTT is ~12.5 MB, well inside.
    public static let sysctls: [SysctlRecommendation] = [
        SysctlRecommendation(key: "net.core.rmem_max", value: "2147483647",
                             purpose: "Largest receive buffer a socket may request"),
        SysctlRecommendation(key: "net.core.wmem_max", value: "2147483647",
                             purpose: "Largest send buffer a socket may request"),
        SysctlRecommendation(key: "net.ipv4.tcp_rmem", value: "4096 131072 1073741824",
                             purpose: "TCP receive autotuning: min, default, max"),
        SysctlRecommendation(key: "net.ipv4.tcp_wmem", value: "4096 16384 1073741824",
                             purpose: "TCP send autotuning: min, default, max"),
        SysctlRecommendation(key: "net.core.netdev_max_backlog", value: "250000",
                             purpose: "Packets queued per CPU before the stack drops them"),
    ]

    /// Contents of `sysctlPath`.
    public static var sysctlFile: String {
        var text = """
        # Written by Sparkish: TCP buffer sizes for 200 Gb/s ConnectX-7 QSFP links.
        # Source: ESnet host tuning for 100G+ hosts. Remove this file and run `sysctl --system` to undo.

        """
        for item in sysctls { text += "\(item.key) = \(item.value)\n" }
        return text
    }

    /// Whether `current` already meets `recommendation`. Single values compare numerically; triplets compare the
    /// maximum (last) field, the one that limits throughput.
    public static func isSatisfied(_ recommendation: SysctlRecommendation, current: String?) -> Bool {
        guard let current else { return false }
        let have = current.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        let want = recommendation.value.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        guard !want.isEmpty, have.count == want.count, let haveLast = have.last, let wantLast = want.last else {
            return false
        }
        return haveLast >= wantLast
    }

    /// MTU to set on a port: jumbo, capped by what the hardware allows.
    public static func targetMTU(maxMTU: Int?) -> Int {
        min(jumboMTU, maxMTU ?? jumboMTU)
    }

    /// Netplan drop-in path for one interface. Sorts after distribution (`50-…`, `90-NM-…`) and vendor
    /// (`99-nvidia-…`) files so its `mtu` merges over their definition.
    public static func netplanDropInPath(interface: String) -> String {
        "/etc/netplan/99-sparkish-\(interface).yaml"
    }

    /// Netplan drop-in setting `mtu` on an existing definition (netplan merges definitions with the same ID).
    public static func netplanDropIn(definitionID: String, mtu: Int) -> String {
        """
        # Written by Sparkish: jumbo frames on the ConnectX-7 QSFP link.
        # Merges into the existing "\(definitionID)" definition; delete this file and run `netplan generate` to undo.
        network:
          version: 2
          ethernets:
            "\(definitionID)":
              mtu: \(mtu)

        """
    }
}
