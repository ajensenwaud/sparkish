import Foundation

/// A QSFP (ConnectX-7) link between two nodes, inferred from IPv4 addresses on a shared subnet.
public struct QSFPLink: Sendable, Hashable, Identifiable {
    public var a: UUID
    public var b: UUID
    public var aInterface: String
    public var bInterface: String
    public var aAddress: String   // without prefix length
    public var bAddress: String
    public var subnet: String     // e.g. 192.168.100.0/24
    public var id: String { [a.uuidString, b.uuidString, aInterface, bInterface].joined(separator: "|") }

    /// The peer of `node` on this link, if `node` is an end.
    public func peer(of node: UUID) -> UUID? { node == a ? b : node == b ? a : nil }
}

public enum QSFPTopology {
    /// Every pair of CX-7 interfaces on different nodes whose IPv4 addresses share a subnet.
    /// Point-to-point Spark cabling is configured this way (e.g. 192.168.100.10/24 ↔ .11/24).
    public static func links(_ infos: [UUID: SystemInfo]) -> [QSFPLink] {
        struct Endpoint { var node: UUID; var iface: String; var address: UInt32; var prefix: Int; var text: String }
        var endpoints: [Endpoint] = []
        for (node, info) in infos {
            for iface in info.cx7Interfaces {
                for cidr in iface.ipv4 {
                    guard let parsed = parseCIDR(cidr) else { continue }
                    endpoints.append(Endpoint(node: node, iface: iface.name, address: parsed.address,
                                              prefix: parsed.prefix, text: parsed.text))
                }
            }
        }
        endpoints.sort { ($0.node.uuidString, $0.iface, $0.address) < ($1.node.uuidString, $1.iface, $1.address) }
        var links: [QSFPLink] = []
        for i in endpoints.indices {
            for j in endpoints.indices where j > i {
                let x = endpoints[i], y = endpoints[j]
                guard x.node != y.node else { continue }
                let prefix = min(x.prefix, y.prefix)
                let mask = maskFor(prefix)
                guard x.address & mask == y.address & mask else { continue }
                links.append(QSFPLink(
                    a: x.node, b: y.node, aInterface: x.iface, bInterface: y.iface,
                    aAddress: x.text, bAddress: y.text,
                    subnet: "\(format(x.address & mask))/\(prefix)"
                ))
            }
        }
        return links
    }

    static func maskFor(_ prefix: Int) -> UInt32 {
        prefix <= 0 ? 0 : UInt32.max << UInt32(32 - min(prefix, 32))
    }

    static func parseCIDR(_ cidr: String) -> (address: UInt32, prefix: Int, text: String)? {
        let parts = cidr.split(separator: "/")
        guard let addressPart = parts.first else { return nil }
        let octets = addressPart.split(separator: ".").compactMap { UInt32($0) }
        guard octets.count == 4, octets.allSatisfy({ $0 < 256 }) else { return nil }
        let prefix = parts.count > 1 ? Int(parts[1]) ?? 32 : 32
        let address = octets.reduce(0) { ($0 << 8) | $1 }
        return (address, prefix, String(addressPart))
    }

    static func format(_ address: UInt32) -> String {
        (0..<4).reversed().map { String((address >> (UInt32($0) * 8)) & 0xFF) }.joined(separator: ".")
    }
}
