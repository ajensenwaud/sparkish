import Foundation

public enum NetworkParseError: LocalizedError, Sendable, Equatable {
    case iperf(String)
    case perftest(String)

    public var errorDescription: String? {
        switch self {
        case let .iperf(message): "iperf3: \(message)"
        case let .perftest(message): "ib_write_bw: \(message)"
        }
    }
}

private extension StringProtocol {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Splits `key: value` (first colon) into trimmed parts.
private func keyValue<S: StringProtocol>(_ line: S, separator: Character) -> (key: String, value: String)? {
    guard let index = line.firstIndex(of: separator) else { return nil }
    return (line[..<index].trimmed, line[line.index(after: index)...].trimmed)
}

// MARK: - ethtool

public enum EthtoolParser {
    /// Parses `ethtool -i`.
    public static func driverInfo(_ text: String) -> DriverInfo? {
        var info = DriverInfo()
        var found = false
        for line in text.split(whereSeparator: \.isNewline) {
            guard let (key, value) = keyValue(line, separator: ":") else { continue }
            switch key {
            case "driver": info.driver = value; found = true
            case "version": info.version = value
            case "firmware-version": info.firmware = value
            case "bus-info": info.busInfo = value
            default: break
            }
        }
        return found ? info : nil
    }

    /// Parses `ethtool -g` (old and new formats; extra rows such as `RX Buf Len` or `TCP data split` are ignored).
    public static func rings(_ text: String) -> RingParameters? {
        var maximum = RingSizes(), current = RingSizes()
        var section = 0  // 1: pre-set maximums, 2: current hardware settings
        var found = false
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmed
            if trimmed.hasPrefix("Pre-set maximums") { section = 1; continue }
            if trimmed.hasPrefix("Current hardware settings") { section = 2; continue }
            guard section > 0, let (key, value) = keyValue(trimmed, separator: ":") else { continue }
            guard key == "RX" || key == "TX" else { continue }
            let number = Int(value)
            found = found || number != nil
            switch (section, key) {
            case (1, "RX"): maximum.rx = number
            case (1, "TX"): maximum.tx = number
            case (2, "RX"): current.rx = number
            default: current.tx = number
            }
        }
        return found ? RingParameters(maximum: maximum, current: current) : nil
    }
}

// MARK: - Inspection report

public enum NetworkReportParser {
    /// Parses the output of `NetworkScripts.inspect`.
    public static func parse(_ text: String, date: Date = Date()) -> NodeNetworkReport {
        var report = NodeNetworkReport()
        report.collectedAt = date
        enum Section { case none, tools, sysctl, port, ethtoolInfo, ethtoolRings }
        var section = Section.none
        var port: PortDetails?
        var infoText = "", ringText = ""

        func finishPort() {
            guard var finished = port else { return }
            finished.driver = EthtoolParser.driverInfo(infoText)
            finished.rings = EthtoolParser.rings(ringText)
            report.ports.append(finished)
            port = nil
            infoText = ""
            ringText = ""
        }

        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("@@") {
                switch line {
                case "@@TOOLS": section = .tools
                case "@@SYSCTL": section = .sysctl
                case "@@ETHTOOL_I": section = .ethtoolInfo
                case "@@ETHTOOL_G": section = .ethtoolRings
                case "@@ENDPORT": finishPort(); section = .none
                default:
                    if line.hasPrefix("@@PORT ") {
                        finishPort()
                        port = PortDetails(name: String(line.dropFirst(7)).trimmed)
                        section = .port
                    }
                }
                continue
            }
            switch section {
            case .none:
                break
            case .ethtoolInfo:
                infoText += line + "\n"
            case .ethtoolRings:
                ringText += line + "\n"
            case .tools:
                guard let (key, value) = keyValue(line, separator: "=") else { continue }
                switch key {
                case "iperf3": report.tools.iperf3Version = value.isEmpty ? "unknown" : value
                case "iperf3_json_stream": report.tools.iperf3JSONStream = value == "1"
                case "perftest": report.tools.perftest = value == "1"
                case "ethtool": report.tools.ethtool = value == "1"
                case "netplan": report.tools.netplan = value == "1"
                case "netplan_dropin": report.tools.netplanDropIns.append(value)
                case "sysctl_file": report.tools.sysctlFile = value == "1"
                default: break
                }
            case .sysctl:
                guard let (key, value) = keyValue(line, separator: "="), !value.isEmpty else { continue }
                report.sysctls[key] = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            case .port:
                guard port != nil, let (key, value) = keyValue(line, separator: "=") else { continue }
                switch key {
                case "operstate": port?.operState = value
                case "carrier": port?.carrier = value.isEmpty ? nil : value == "1"
                case "speed": port?.speedMbps = Int(value).flatMap { $0 > 0 ? $0 : nil }
                case "mtu": port?.mtu = Int(value)
                case "maxmtu": port?.maxMTU = Int(value)
                case "mac": port?.mac = value
                case "ipv4": port?.ipv4 = value.split(separator: ",").map { $0.trimmed }.filter { !$0.isEmpty }
                case "rdma": port?.rdmaDevices.append(value)
                case "gid":
                    let fields = value.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmed }
                    guard fields.count == 4, let index = Int(fields[1]), !fields[3].isEmpty else { continue }
                    port?.gids.append(RDMAGid(device: fields[0], index: index, type: fields[2], gid: fields[3]))
                default: break
                }
            }
        }
        finishPort()
        return report
    }
}

// MARK: - ping

public enum PingParser {
    /// Parses iputils `ping` output (summary and rtt lines; first `ping:` diagnostic kept as the message).
    public static func parse(_ text: String, payloadBytes: Int) -> PingResult {
        var result = PingResult(payloadBytes: payloadBytes)
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmed
            if line.contains("packets transmitted") {
                for part in line.split(separator: ",") {
                    let words = part.split(separator: " ")
                    guard let number = words.first.flatMap({ Int($0.replacingOccurrences(of: "+", with: "")) }),
                          words.count > 1 else { continue }
                    switch words[1] {
                    case "packets": result.transmitted = number
                    case "received": result.received = number
                    case "errors": result.errors = number
                    default: break
                    }
                }
            } else if line.hasPrefix("rtt ") || line.hasPrefix("round-trip ") {
                guard let (_, value) = keyValue(line, separator: "=") else { continue }
                let numbers = value.split(separator: " ").first?.split(separator: "/").compactMap { Double($0) } ?? []
                if numbers.count >= 3 {
                    result.minMs = numbers[0]
                    result.avgMs = numbers[1]
                    result.maxMs = numbers[2]
                    result.mdevMs = numbers.count > 3 ? numbers[3] : nil
                }
            } else if result.message == nil,
                      line.hasPrefix("ping:") || line.contains("Frag needed") || line.contains("Destination") {
                result.message = line
            }
        }
        return result
    }
}

// MARK: - iperf3

/// One line of `iperf3 --json-stream` output.
public enum IperfStreamEvent: Sendable, Equatable {
    case start
    case interval(IperfInterval)
    case end
    case error(String)
}

public enum IperfParser {
    /// Parses the document printed by `iperf3 -J`.
    public static func parse(_ json: String) throws -> IperfResult {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            let snippet = json.trimmed
            throw NetworkParseError.iperf(snippet.isEmpty ? "no output" : String(snippet.suffix(300)))
        }
        return try parse(object: object)
    }

    /// Classifies one `--json-stream` line; `nil` for blank or non-JSON lines.
    public static func streamEvent(_ line: String) -> IperfStreamEvent? {
        guard let object = jsonObject(line), let event = object["event"] as? String else { return nil }
        switch event {
        case "start": return .start
        case "interval": return (object["data"] as? [String: Any]).flatMap(interval).map(IperfStreamEvent.interval)
        case "end": return .end
        case "error": return .error(String(describing: object["data"] ?? "unknown error"))
        default: return nil
        }
    }

    /// Assembles a result from `--json-stream` lines.
    public static func parse(streamLines lines: [String]) throws -> IperfResult {
        var intervals: [Any] = []
        var end: Any?
        var start: Any?
        var error: String?
        for line in lines {
            guard let object = jsonObject(line), let event = object["event"] as? String else { continue }
            switch event {
            case "start": start = object["data"]
            case "interval": if let data = object["data"] { intervals.append(data) }
            case "end": end = object["data"]
            case "error": error = error ?? String(describing: object["data"] ?? "unknown error")
            default: break
            }
        }
        var document: [String: Any] = ["intervals": intervals]
        if let start { document["start"] = start }
        if let end { document["end"] = end }
        if let error { document["error"] = error }
        return try parse(object: document)
    }

    static func parse(object: [String: Any]) throws -> IperfResult {
        if let error = object["error"] as? String { throw NetworkParseError.iperf(error) }
        guard let end = object["end"] as? [String: Any],
              let sent = end["sum_sent"] as? [String: Any],
              let received = end["sum_received"] as? [String: Any],
              let sentRate = double(sent["bits_per_second"]),
              let receivedRate = double(received["bits_per_second"])
        else { throw NetworkParseError.iperf("the test ended without a summary") }
        let reverseSent = end["sum_sent_bidir_reverse"] as? [String: Any]
        let reverseReceived = end["sum_received_bidir_reverse"] as? [String: Any]
        let cpu = end["cpu_utilization_percent"] as? [String: Any]
        let intervals = (object["intervals"] as? [[String: Any]] ?? []).compactMap(interval)
        return IperfResult(
            sentBitsPerSecond: sentRate,
            receivedBitsPerSecond: receivedRate,
            retransmits: int(sent["retransmits"]),
            reverseSentBitsPerSecond: double(reverseSent?["bits_per_second"]),
            reverseReceivedBitsPerSecond: double(reverseReceived?["bits_per_second"]),
            reverseRetransmits: int(reverseSent?["retransmits"]),
            hostCPUPercent: double(cpu?["host_total"]),
            remoteCPUPercent: double(cpu?["remote_total"]),
            seconds: double(received["seconds"]) ?? double(sent["seconds"]) ?? intervals.last?.end ?? 0,
            intervals: intervals
        )
    }

    static func interval(_ data: [String: Any]) -> IperfInterval? {
        guard let sum = data["sum"] as? [String: Any],
              let start = double(sum["start"]), let end = double(sum["end"]),
              let rate = double(sum["bits_per_second"])
        else { return nil }
        if (sum["omitted"] as? Bool) == true { return nil }
        let reverse = data["sum_bidir_reverse"] as? [String: Any]
        return IperfInterval(start: start, end: end, bitsPerSecond: rate,
                             reverseBitsPerSecond: double(reverse?["bits_per_second"]),
                             retransmits: int(sum["retransmits"]))
    }

    private static func jsonObject(_ line: String) -> [String: Any]? {
        let trimmed = line.trimmed
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func double(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
    private static func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }
}

// MARK: - perftest

public enum PerftestParser {
    /// Parses `ib_write_bw` output: the parameter block and the `#bytes … BW average … MsgRate` table.
    public static func parse(_ text: String) throws -> RDMAResult {
        var device: String?, gidIndex: Int?, qps: Int?, linkType: String?, mtu: String?
        var header: String?
        var row: [Double]?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if header == nil {
                if line.contains("BW average") {
                    header = line
                    continue
                }
                // Parameter rows hold one or two `Key : Value` cells separated by tabs.
                for cell in line.split(separator: "\t").map({ $0.trimmed }) where cell.contains(" : ") || cell.contains(": ") {
                    guard let (key, value) = keyValue(cell, separator: ":") else { continue }
                    switch key {
                    case "Device": device = value
                    case "GID index": gidIndex = Int(value)
                    case "Number of qps": qps = Int(value)
                    case "Link type": linkType = value
                    case "Mtu": mtu = value
                    default: break
                    }
                }
            } else if row == nil {
                let numbers = line.split(whereSeparator: \.isWhitespace).compactMap { Double($0) }
                if numbers.count >= 4 { row = numbers }
            }
        }
        guard let header, let row else {
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmed }.filter { !$0.isEmpty && !$0.hasPrefix("---") }
            let detail = lines.suffix(3).joined(separator: " · ")
            throw NetworkParseError.perftest(detail.isEmpty ? "no output" : detail)
        }
        // Columns: #bytes #iterations [BW peak] BW average [MsgRate].
        let hasPeak = header.contains("BW peak")
        let averageIndex = hasPeak ? 3 : 2
        guard row.count > averageIndex else { throw NetworkParseError.perftest("unrecognised result table") }
        let scale = header.contains("Gb/sec") ? 1.0 : 8 * 1_048_576 / 1e9  // MiB/s otherwise
        let peak = hasPeak ? row[2] * scale : nil
        return RDMAResult(
            messageBytes: Int(row[0]),
            iterations: Int(row[1]),
            peakGbps: peak.flatMap { $0 > 0 ? $0 : nil },
            averageGbps: row[averageIndex] * scale,
            messageRateMpps: row.count > averageIndex + 1 ? row[averageIndex + 1] : nil,
            device: device, gidIndex: gidIndex, queuePairs: qps, linkType: linkType, mtu: mtu
        )
    }
}

// MARK: - netplan

public enum NetplanParser {
    /// Finds the netplan definition ID that configures `interface` in `netplan get ethernets` output: an ID equal
    /// to the interface name, or one whose `match` names it (exact name or MAC) or that renames to it.
    public static func definitionID(forInterface interface: String, mac: String? = nil, in yaml: String) -> String? {
        var currentID: String?
        var candidates: [String] = []
        let mac = mac?.lowercased()
        for raw in yaml.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            guard !line.trimmed.isEmpty, !line.trimmed.hasPrefix("#") else { continue }
            if !line.hasPrefix(" "), !line.hasPrefix("-"), line.hasSuffix(":") {
                currentID = unquote(String(line.dropLast()))
                if currentID == interface { return interface }
                continue
            }
            guard let id = currentID, let (key, value) = keyValue(line.trimmed, separator: ":") else { continue }
            let v = unquote(value)
            switch key {
            case "name", "set-name":
                if v == interface { candidates.append(id) }
            case "macaddress":
                if let mac, v.lowercased() == mac { candidates.append(id) }
            default:
                break
            }
        }
        return candidates.first
    }

    private static func unquote(_ value: String) -> String {
        var v = value.trimmed
        if v.count >= 2, let first = v.first, first == "\"" || first == "'", v.last == first {
            v = String(v.dropFirst().dropLast())
        }
        return v
    }
}
