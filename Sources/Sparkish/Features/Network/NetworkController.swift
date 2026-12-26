import Foundation
import Observation
import SparkishCore

/// What the QSFP page shows below the topology.
enum NetworkSelection: Hashable {
    case link(String)
    case node(UUID)
}

/// A QSFP link with both nodes resolved.
struct QSFPLinkEnds {
    let link: QSFPLink
    let a: SparkNode
    let b: SparkNode
}

struct NetworkLogLine: Identifiable {
    enum Style { case command, output, info, success, failure }
    let id: Int
    let text: String
    let style: Style
}

/// The single remote operation in flight.
struct NetworkActivity {
    var title: String
    var started = Date()
    /// Known run time (speed tests), for a determinate progress bar.
    var expected: TimeInterval?
    var linkID: String?
}

/// A netplan drop-in awaiting the user's confirmation.
struct QSFPNetplanProposal: Identifiable {
    var node: SparkNode
    var interface: String
    var definitionID: String
    var path: String
    var contents: String
    var id: String { node.id.uuidString + path }
}

struct QSFPSpeedHistoryEntry: Identifiable {
    let id: UUID
    let record: SpeedTestRecord
}

struct NetworkFailure: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

/// State and remote operations behind the QSFP page. Shared so results, the log and an in-flight test survive
/// navigating away; the sudo password lives only here, in memory.
@MainActor
@Observable
final class NetworkController {
    static let shared = NetworkController()

    private(set) var reports: [UUID: NodeNetworkReport] = [:]
    private(set) var inspecting: Set<UUID> = []
    private(set) var inspectionErrors: [UUID: String] = [:]
    var sudoPassword = ""
    private(set) var log: [NetworkLogLine] = []
    private(set) var activity: NetworkActivity?
    private(set) var connectivity: [String: ConnectivityResult] = [:]
    private(set) var latest: [String: SpeedTestRecord] = [:]
    /// Intervals of the running (or last) TCP test.
    private(set) var liveIntervals: [IperfInterval] = []
    private(set) var history: [QSFPSpeedHistoryEntry] = []
    private(set) var originals: [UUID: NetworkOriginals] = [:]
    var netplanProposal: QSFPNetplanProposal?
    var banner: String?

    @ObservationIgnored private var store: HistoryStore?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var nextLogID = 0

    private static let logCapacity = 4000

    var isBusy: Bool { activity != nil }
    private var password: String? { sudoPassword.isEmpty ? nil : sudoPassword }

    func attach(store: HistoryStore) {
        guard self.store == nil else { return }
        self.store = store
        Task { await loadHistory() }
    }

    // MARK: Log

    func clearLog() { log.removeAll() }

    private func append(_ text: String, _ style: NetworkLogLine.Style) {
        nextLogID += 1
        log.append(NetworkLogLine(id: nextLogID, text: text, style: style))
        if log.count > Self.logCapacity { log.removeFirst(log.count - Self.logCapacity) }
    }

    private func logCommand(_ node: SparkNode, _ command: String) { append("\(node.name)$ \(command)", .command) }
    private func logOutput(_ text: String) { append(text, .output) }
    private func logInfo(_ text: String) { append(text, .info) }

    // MARK: Inspection

    /// Inspects `node` in the background unless an inspection is already running.
    func inspect(_ node: SparkNode) {
        guard !inspecting.contains(node.id) else { return }
        Task { _ = try? await inspectNow(node) }
    }

    @discardableResult
    private func inspectNow(_ node: SparkNode) async throws -> NodeNetworkReport {
        inspecting.insert(node.id)
        defer { inspecting.remove(node.id) }
        do {
            let report = try await NetworkOperations.inspect(node.ssh)
            reports[node.id] = report
            inspectionErrors[node.id] = nil
            if originals[node.id] == nil { await loadOriginals(node.id) }
            return report
        } catch {
            inspectionErrors[node.id] = error.localizedDescription
            throw error
        }
    }

    /// The cached report, or a fresh one.
    private func report(_ node: SparkNode) async throws -> NodeNetworkReport {
        if let report = reports[node.id] { return report }
        return try await inspectNow(node)
    }

    // MARK: Operation runner

    func cancel() { task?.cancel() }

    private func perform(_ title: String, expected: TimeInterval? = nil, linkID: String? = nil,
                         _ body: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        banner = nil
        activity = NetworkActivity(title: title, expected: expected, linkID: linkID)
        append("▶ \(title)", .info)
        task = Task { [weak self] in
            do {
                try await body()
                try Task.checkCancellation()
                self?.append("✓ \(title)", .success)
            } catch {
                if Task.isCancelled || error is CancellationError {
                    self?.append("✕ \(title) cancelled", .failure)
                } else {
                    self?.append("✕ \(error.localizedDescription)", .failure)
                    self?.banner = "\(title) failed: \(error.localizedDescription)"
                }
            }
            self?.activity = nil
            self?.task = nil
        }
    }

    /// Runs a root command, streaming its output into the log.
    private func sudo(_ node: SparkNode, _ command: String) async throws {
        logCommand(node, "sudo \(command)")
        do {
            for try await line in SSH.sudoLines(node.ssh, command, password: password) { logOutput(line) }
        } catch let CommandError.failed(_, stderr)
            where stderr.contains("a password is required") || stderr.contains("incorrect password") {
            throw NetworkFailure(message: sudoPassword.isEmpty
                ? "sudo on \(node.name) needs a password. Enter it in the toolbar's sudo field."
                : "sudo on \(node.name) rejected the password (\(stderr)).")
        }
        try Task.checkCancellation()
    }

    /// Runs cleanup that must finish even when the operation was cancelled.
    private func cleanup(_ work: @escaping @Sendable () async -> Void) async {
        await Task.detached(operation: work).value
    }

    // MARK: Tools

    func installTools(on nodes: [SparkNode]) {
        perform("Install iperf3 and perftest") { [self] in
            for node in nodes {
                let missing = try await inspectNow(node).tools.missingPackages
                guard !missing.isEmpty else {
                    logInfo("\(node.name): iperf3 and perftest already installed")
                    continue
                }
                try await sudo(node, NetworkScripts.install(packages: missing))
                try await inspectNow(node)
            }
        }
    }

    // MARK: Connectivity

    func checkConnectivity(_ ends: QSFPLinkEnds) {
        let link = ends.link
        perform("Connectivity check \(ends.a.name) ↔ \(ends.b.name)", linkID: link.id) { [self] in
            let reportA = try await inspectNow(ends.a), reportB = try await inspectNow(ends.b)
            logCommand(ends.a, NetworkScripts.ping(interface: link.aInterface, address: link.bAddress, count: 5))
            let latency = try await NetworkOperations.ping(ends.a.ssh, interface: link.aInterface,
                                                           address: link.bAddress, count: 5)
            logOutput("\(latency.received)/\(latency.transmitted) replies, avg \(latency.avgMs.map { String(format: "%.3f ms", $0) } ?? "—")")
            try Task.checkCancellation()

            let mtuA = reportA.port(link.aInterface)?.mtu, mtuB = reportB.port(link.bInterface)?.mtu
            var jumbo: PingResult?
            var jumboSource: UUID?
            if let mtuA, let mtuB {
                // Probe from the end with the larger MTU so a mismatch shows up as lost frames.
                let fromB = mtuB > mtuA
                let source = fromB ? ends.b : ends.a
                let interface = fromB ? link.bInterface : link.aInterface
                let target = fromB ? link.aAddress : link.bAddress
                let payload = max(mtuA, mtuB) - 28
                logCommand(source, NetworkScripts.ping(interface: interface, address: target, count: 3, payload: payload))
                let probe = try await NetworkOperations.ping(source.ssh, interface: interface, address: target,
                                                             count: 3, payload: payload)
                logOutput(probe.passed
                    ? "\(probe.frameBytes)-byte frames pass unfragmented"
                    : "\(probe.frameBytes)-byte frames fail: \(probe.message ?? "\(probe.received)/\(probe.transmitted) replies")")
                jumbo = probe
                jumboSource = source.id
            }
            connectivity[link.id] = ConnectivityResult(source: ends.a.id, latency: latency, jumbo: jumbo,
                                                       jumboSource: jumboSource, mtuA: mtuA, mtuB: mtuB)
        }
    }

    // MARK: Speed tests

    func runSpeedTest(_ ends: QSFPLinkEnds, config: SpeedTestConfig) {
        let link = ends.link
        let title = "\(config.kind.shortTitle) speed test \(ends.a.name) ↔ \(ends.b.name)"
        perform(title, expected: TimeInterval(config.duration) + 4, linkID: link.id) { [self] in
            liveIntervals = []
            let reportA = try await report(ends.a), reportB = try await report(ends.b)
            let speeds = [reportA.port(link.aInterface)?.speedMbps, reportB.port(link.bInterface)?.speedMbps]
            var record = SpeedTestRecord(
                config: config, aNode: ends.a.id, bNode: ends.b.id, aName: ends.a.name, bName: ends.b.name,
                aInterface: link.aInterface, bInterface: link.bInterface, aAddress: link.aAddress,
                bAddress: link.bAddress, linkSpeedMbps: speeds.compactMap { $0 }.min())
            switch config.kind {
            case .tcp: record.tcp = try await runIperf(ends, config: config, reportA: reportA, reportB: reportB)
            case .rdma: record.rdma = try await runRDMA(ends, config: config, reportA: reportA, reportB: reportB)
            }
            record.date = Date()
            latest[link.id] = record
            logInfo("Result: \(Format.bitRate(record.bitsPerSecond / 8))"
                + (record.lineRateFraction.map { " (\(Format.percent($0)) of line rate)" } ?? ""))
            try await save(record)
        }
    }

    private func runIperf(_ ends: QSFPLinkEnds, config: SpeedTestConfig, reportA: NodeNetworkReport,
                          reportB: NodeNetworkReport) async throws -> IperfResult {
        for (node, report) in [(ends.a, reportA), (ends.b, reportB)] where !report.tools.iperf3 {
            throw NetworkFailure(message: "iperf3 isn't installed on \(node.name). Use Install Tools first.")
        }
        let link = ends.link
        let port = NetworkOperations.randomPort(base: 5210)
        let serverCommand = NetworkScripts.iperfServer(address: link.bAddress, port: port)
        logCommand(ends.b, serverCommand.joined(separator: " ") + "  (detached)")
        let group = try await NetworkOperations.startServer(ends.b.ssh, port: port, lifetime: config.duration + 60,
                                                            command: serverCommand)
        let serverTarget = ends.b.ssh, clientTarget = ends.a.ssh
        do {
            let result = try await iperfClient(ends, config: config, port: port,
                                               jsonStream: reportA.tools.iperf3JSONStream)
            await cleanup { await NetworkOperations.stopServer(serverTarget, group: group, port: port) }
            return result
        } catch {
            await cleanup {
                await NetworkOperations.stopClient(clientTarget, tool: "iperf3", port: port)
                await NetworkOperations.stopServer(serverTarget, group: group, port: port)
            }
            throw error
        }
    }

    private func iperfClient(_ ends: QSFPLinkEnds, config: SpeedTestConfig, port: Int,
                             jsonStream: Bool) async throws -> IperfResult {
        let link = ends.link
        let command = NetworkScripts.iperfClient(server: link.bAddress, source: link.aAddress, port: port,
                                                 config: config, jsonStream: jsonStream)
        logCommand(ends.a, command)
        if jsonStream {
            var lines: [String] = []
            do {
                for try await line in SSH.lines(ends.a.ssh, command) {
                    lines.append(line)
                    switch IperfParser.streamEvent(line) {
                    case let .interval(interval)?:
                        liveIntervals.append(interval)
                        logOutput(describe(interval))
                    case let .error(message)?:
                        append(message, .failure)
                    default:
                        break
                    }
                }
            } catch {
                try Task.checkCancellation()
                // iperf3 exits non-zero on failure; its JSON error explains more than the exit status.
                _ = try IperfParser.parse(streamLines: lines)
                throw error
            }
            try Task.checkCancellation()
            return try IperfParser.parse(streamLines: lines)
        }
        let output = try await SSH.run(ends.a.ssh, command, timeout: TimeInterval(config.duration + 45))
        try Task.checkCancellation()
        if output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CommandError.failed(status: output.status, stderr: output.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let result = try IperfParser.parse(output.stdout)
        liveIntervals = result.intervals
        result.intervals.forEach { logOutput(describe($0)) }
        return result
    }

    private func describe(_ interval: IperfInterval) -> String {
        var text = String(format: "%5.1f–%5.1f s  %@", interval.start, interval.end,
                          Format.bitRate(interval.bitsPerSecond / 8))
        if let reverse = interval.reverseBitsPerSecond { text += "  ⇄ \(Format.bitRate(reverse / 8))" }
        if let retransmits = interval.retransmits { text += "  retr \(retransmits)" }
        return text
    }

    private func runRDMA(_ ends: QSFPLinkEnds, config: SpeedTestConfig, reportA: NodeNetworkReport,
                         reportB: NodeNetworkReport) async throws -> RDMAResult {
        for (node, report) in [(ends.a, reportA), (ends.b, reportB)] where !report.tools.perftest {
            throw NetworkFailure(message: "perftest (ib_write_bw) isn't installed on \(node.name). Use Install Tools first.")
        }
        let link = ends.link
        // ib_write_bw moves data from client to server, so the sender runs the client.
        let reverse = config.direction == .reverse
        let sender = reverse ? ends.b : ends.a, receiver = reverse ? ends.a : ends.b
        let senderReport = reverse ? reportB : reportA, receiverReport = reverse ? reportA : reportB
        let senderInterface = reverse ? link.bInterface : link.aInterface
        let receiverInterface = reverse ? link.aInterface : link.bInterface
        let senderAddress = reverse ? link.bAddress : link.aAddress
        let receiverAddress = reverse ? link.aAddress : link.bAddress
        guard let senderEnd = senderReport.port(senderInterface)?.rdmaEndpoint(for: senderAddress) else {
            throw NetworkFailure(message: "No RDMA device maps to \(senderInterface) on \(sender.name).")
        }
        guard let receiverEnd = receiverReport.port(receiverInterface)?.rdmaEndpoint(for: receiverAddress) else {
            throw NetworkFailure(message: "No RDMA device maps to \(receiverInterface) on \(receiver.name).")
        }
        let port = NetworkOperations.randomPort(base: 18520)
        let serverCommand = NetworkScripts.ibWriteBW(endpoint: receiverEnd, port: port, config: config)
        logCommand(receiver, serverCommand.joined(separator: " ") + "  (detached)")
        let group = try await NetworkOperations.startServer(receiver.ssh, port: port,
                                                            lifetime: config.duration + 60, command: serverCommand)
        let serverTarget = receiver.ssh, clientTarget = sender.ssh
        do {
            let command = NetworkScripts.ibWriteBWClient(endpoint: senderEnd, server: receiverAddress, port: port,
                                                         config: config)
            logCommand(sender, command)
            var text = ""
            do {
                for try await line in SSH.lines(sender.ssh, command) {
                    text += line + "\n"
                    logOutput(line)
                }
            } catch {
                try Task.checkCancellation()
                // Non-zero exit: perftest's own message (merged into stdout) is the useful part.
                _ = try PerftestParser.parse(text)
                throw error
            }
            try Task.checkCancellation()
            let result = try PerftestParser.parse(text)
            await cleanup { await NetworkOperations.stopServer(serverTarget, group: group, port: port) }
            return result
        } catch {
            await cleanup {
                await NetworkOperations.stopClient(clientTarget, tool: "ib_write_bw", port: port)
                await NetworkOperations.stopServer(serverTarget, group: group, port: port)
            }
            throw error
        }
    }

    // MARK: History

    func loadHistory() async {
        guard let store else { return }
        do {
            let records = try await store.records(kind: SpeedTestRecord.recordKind, limit: 500)
            let decoder = JSONDecoder()
            history = records.compactMap { stored in
                (try? decoder.decode(SpeedTestRecord.self, from: stored.payload)).map {
                    QSFPSpeedHistoryEntry(id: stored.id, record: $0)
                }
            }
            .sorted { $0.record.date > $1.record.date }
        } catch {
            banner = "Couldn't load speed test history: \(error.localizedDescription)"
        }
    }

    /// Shows a saved result as the link's current result.
    func show(_ record: SpeedTestRecord, for linkID: String) {
        guard !isBusy else { return }
        latest[linkID] = record
    }

    func deleteHistory(_ id: UUID) {
        guard let store else { return }
        history.removeAll { $0.id == id }
        Task {
            do { try await store.deleteRecord(id) } catch { banner = error.localizedDescription }
        }
    }

    private func save(_ record: SpeedTestRecord) async throws {
        guard let store else { return }
        let stored = StoredRecord(nodeID: record.aNode, date: record.date, kind: SpeedTestRecord.recordKind,
                                  title: record.title, payload: try JSONEncoder().encode(record))
        try await store.save(stored)
        history.insert(QSFPSpeedHistoryEntry(id: stored.id, record: record), at: 0)
    }

    // MARK: Originals

    private func loadOriginals(_ node: UUID) async {
        guard let store else { return }
        if let saved = try? await store.value(NetworkOriginals.self, forKey: NetworkOriginals.key(for: node)) {
            originals[node] = saved
        } else if originals[node] == nil {
            originals[node] = NetworkOriginals()
        }
    }

    private func updateOriginals(_ node: UUID, _ change: (inout NetworkOriginals) -> Void) async throws {
        if originals[node] == nil { await loadOriginals(node) }
        var value = originals[node] ?? NetworkOriginals()
        change(&value)
        originals[node] = value
        try await store?.setValue(value, forKey: NetworkOriginals.key(for: node))
    }

    // MARK: Tuning: MTU

    /// Jumbo MTU both ends can carry.
    func targetMTU(_ ends: QSFPLinkEnds) -> Int {
        min(QSFPTuning.targetMTU(maxMTU: reports[ends.a.id]?.port(ends.link.aInterface)?.maxMTU),
            QSFPTuning.targetMTU(maxMTU: reports[ends.b.id]?.port(ends.link.bInterface)?.maxMTU))
    }

    /// MTU, ring buffers and TCP buffers on both ends, in one go (netplan persistence needs its own review).
    func applyAll(_ ends: QSFPLinkEnds) {
        perform("Apply recommended tuning on \(ends.a.name) ↔ \(ends.b.name)", linkID: ends.link.id) { [self] in
            try await setJumboMTU(ends)
            try await maximiseRings(ends)
            try await writeSysctls([ends.a, ends.b])
        }
    }

    func applyMTU(_ ends: QSFPLinkEnds) {
        perform("Enable jumbo frames on \(ends.a.name) ↔ \(ends.b.name)", linkID: ends.link.id) { [self] in
            try await setJumboMTU(ends)
        }
    }

    private func setJumboMTU(_ ends: QSFPLinkEnds) async throws {
        try await inspectNow(ends.a)
        try await inspectNow(ends.b)
        let target = targetMTU(ends)
        for (node, interface) in [(ends.a, ends.link.aInterface), (ends.b, ends.link.bInterface)] {
            guard let current = reports[node.id]?.port(interface)?.mtu else {
                throw NetworkFailure(message: "\(interface) on \(node.name) has no MTU reading.")
            }
            if current == target {
                logInfo("\(node.name) \(interface): MTU already \(target)")
                continue
            }
            try await updateOriginals(node.id) { if $0.mtu[interface] == nil { $0.mtu[interface] = current } }
            try await sudo(node, "ip link set dev \(shellQuote(interface)) mtu \(target)")
            try await inspectNow(node)
        }
    }

    func revertMTU(_ ends: QSFPLinkEnds) {
        perform("Restore MTU on \(ends.a.name) ↔ \(ends.b.name)", linkID: ends.link.id) { [self] in
            for (node, interface) in [(ends.a, ends.link.aInterface), (ends.b, ends.link.bInterface)] {
                guard let original = originals[node.id]?.mtu[interface] else { continue }
                try await sudo(node, "ip link set dev \(shellQuote(interface)) mtu \(original)")
                try await updateOriginals(node.id) { $0.mtu[interface] = nil }
                try await inspectNow(node)
            }
        }
    }

    // MARK: Tuning: rings

    func applyRings(_ ends: QSFPLinkEnds) {
        perform("Maximise ring buffers on \(ends.a.name) ↔ \(ends.b.name)", linkID: ends.link.id) { [self] in
            try await maximiseRings(ends)
        }
    }

    private func maximiseRings(_ ends: QSFPLinkEnds) async throws {
        for (node, interface) in [(ends.a, ends.link.aInterface), (ends.b, ends.link.bInterface)] {
            guard let rings = try await inspectNow(node).port(interface)?.rings else {
                throw NetworkFailure(message: "ethtool reports no ring sizes for \(interface) on \(node.name).")
            }
            var args: [String] = []
            if let max = rings.maximum.rx, rings.current.rx != max { args += ["rx", String(max)] }
            if let max = rings.maximum.tx, rings.current.tx != max { args += ["tx", String(max)] }
            guard !args.isEmpty else {
                logInfo("\(node.name) \(interface): rings already at maximum")
                continue
            }
            try await updateOriginals(node.id) { if $0.rings[interface] == nil { $0.rings[interface] = rings.current } }
            try await sudo(node, "ethtool -G \(shellQuote(interface)) \(args.joined(separator: " "))")
            try await inspectNow(node)
        }
    }

    func revertRings(_ ends: QSFPLinkEnds) {
        perform("Restore ring buffers on \(ends.a.name) ↔ \(ends.b.name)", linkID: ends.link.id) { [self] in
            for (node, interface) in [(ends.a, ends.link.aInterface), (ends.b, ends.link.bInterface)] {
                guard let original = originals[node.id]?.rings[interface] else { continue }
                var args: [String] = []
                if let rx = original.rx { args += ["rx", String(rx)] }
                if let tx = original.tx { args += ["tx", String(tx)] }
                if !args.isEmpty {
                    try await sudo(node, "ethtool -G \(shellQuote(interface)) \(args.joined(separator: " "))")
                }
                try await updateOriginals(node.id) { $0.rings[interface] = nil }
                try await inspectNow(node)
            }
        }
    }

    // MARK: Tuning: sysctls

    func applySysctls(_ nodes: [SparkNode]) {
        perform("Tune TCP buffers on \(nodes.map(\.name).joined(separator: ", "))") { [self] in
            try await writeSysctls(nodes)
        }
    }

    private func writeSysctls(_ nodes: [SparkNode]) async throws {
        for node in nodes {
            let current = try await inspectNow(node).sysctls
            try await updateOriginals(node.id) { originals in
                for item in QSFPTuning.sysctls where originals.sysctls[item.key] == nil {
                    if let value = current[item.key] { originals.sysctls[item.key] = value }
                }
            }
            let path = shellQuote(QSFPTuning.sysctlPath)
            try await sudo(node, NetworkScripts.writeFile(QSFPTuning.sysctlPath, contents: QSFPTuning.sysctlFile, mode: "644")
                + " && { sysctl --system >/dev/null 2>&1; sysctl -p \(path); }")
            try await inspectNow(node)
        }
    }

    func revertSysctls(_ nodes: [SparkNode]) {
        perform("Restore TCP buffers on \(nodes.map(\.name).joined(separator: ", "))") { [self] in
            for node in nodes {
                let saved = originals[node.id]?.sysctls ?? [:]
                var command = "rm -f \(shellQuote(QSFPTuning.sysctlPath)) && sysctl --system >/dev/null 2>&1"
                for (key, value) in saved.sorted(by: { $0.key < $1.key }) {
                    command += "; sysctl -w \(shellQuote("\(key)=\(value)"))"
                }
                try await sudo(node, command)
                try await updateOriginals(node.id) { $0.sysctls = [:] }
                try await inspectNow(node)
            }
        }
    }

    // MARK: Tuning: netplan persistence

    /// Reads netplan to find the interface's definition, then proposes a drop-in for review.
    func proposeNetplan(_ node: SparkNode, interface: String, mtu: Int) {
        perform("Read netplan configuration on \(node.name)") { [self] in
            logCommand(node, "sudo netplan get ethernets")
            let yaml = try await NetworkOperations.netplanEthernets(node.ssh, password: password)
            let mac = reports[node.id]?.port(interface)?.mac
            guard let id = NetplanParser.definitionID(forInterface: interface, mac: mac, in: yaml) else {
                throw NetworkFailure(message: "\(interface) isn't defined in netplan on \(node.name), so Sparkish won't "
                    + "add a definition that could take the interface over. The runtime MTU stays until reboot.")
            }
            logInfo("\(interface) is netplan definition “\(id)”")
            let path = QSFPTuning.netplanDropInPath(interface: interface)
            netplanProposal = QSFPNetplanProposal(node: node, interface: interface, definitionID: id, path: path,
                                              contents: QSFPTuning.netplanDropIn(definitionID: id, mtu: mtu))
        }
    }

    func writeNetplan(_ proposal: QSFPNetplanProposal) {
        netplanProposal = nil
        perform("Persist MTU on \(proposal.node.name) \(proposal.interface)") { [self] in
            let path = shellQuote(proposal.path)
            try await sudo(proposal.node, NetworkScripts.writeFile(proposal.path, contents: proposal.contents, mode: "600")
                + " && { netplan generate || { rm -f \(path); exit 1; }; }")
            try await inspectNow(proposal.node)
        }
    }

    func removeNetplan(_ node: SparkNode, interface: String) {
        perform("Remove persisted MTU on \(node.name) \(interface)") { [self] in
            let path = shellQuote(QSFPTuning.netplanDropInPath(interface: interface))
            try await sudo(node, "rm -f \(path) && netplan generate")
            try await inspectNow(node)
        }
    }
}
