import Foundation
import Observation
import SparkishCore

/// Streams live metrics from one Spark over a single long-lived SSH session and keeps a rolling buffer.
@MainActor
@Observable
final class NodeMonitor: Identifiable {
    enum Status: Equatable {
        case idle
        case connecting
        case online
        case offline(String)

        var isOnline: Bool { self == .online }
    }

    /// Rolling buffer length: 15 minutes at the default 1 s interval.
    static let capacity = 900

    private(set) var node: SparkNode
    private(set) var status: Status = .idle
    private(set) var info: SystemInfo?
    private(set) var latest: MetricSample?
    private(set) var samples: [MetricSample] = []
    private(set) var lastUpdate: Date?

    nonisolated let id: UUID

    @ObservationIgnored private let store: HistoryStore
    @ObservationIgnored private var task: Task<Void, Never>?

    init(node: SparkNode, store: HistoryStore) {
        self.node = node
        self.id = node.id
        self.store = store
    }

    var interval: Double {
        let value = UserDefaults.standard.double(forKey: SettingsKey.pollInterval)
        return value > 0 ? value : 1
    }

    var recordsHistory: Bool {
        UserDefaults.standard.object(forKey: SettingsKey.historyEnabled) as? Bool ?? true
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel()
        task = nil
        status = .idle
    }

    func restart() {
        stop()
        start()
    }

    /// Applies an edited node; reconnects when the SSH target changed.
    func update(_ node: SparkNode) {
        let reconnect = node.ssh != self.node.ssh
        self.node = node
        if reconnect {
            info = nil
            samples.removeAll()
            latest = nil
            restart()
        }
    }

    private func run() async {
        #if DEBUG
        if let spark = DemoMode.fleet.first(where: { $0.node.id == id }) { return await play(spark) }
        #endif
        var backoff: Double = 2
        while !Task.isCancelled {
            status = .connecting
            do {
                let infoResult = try await SSH.runScript(node.ssh, RemoteScripts.systemInfo, timeout: 30).check()
                info = SystemInfoParser.parse(infoResult.stdout)
                try await stream()
                if Task.isCancelled { return }
                status = .offline("Connection closed")
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                status = .offline(error.localizedDescription)
            }
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 30)
        }
    }

    #if DEBUG
    /// Plays made-up samples, starting with a full buffer of history.
    private func play(_ spark: DemoSpark) async {
        guard spark.isOnline else { return status = .offline("Switched off (demo)") }
        info = spark.info
        let now = Date()
        samples = (1..<Self.capacity).reversed().map { spark.sample(at: now.addingTimeInterval(-Double($0) * interval)) }
        while !Task.isCancelled {
            ingest(spark.sample(at: Date()))
            try? await Task.sleep(for: .seconds(interval))
        }
    }
    #endif

    /// Consumes `@@BEGIN … @@END` frames until the session ends.
    private func stream() async throws {
        var block: [String] = []
        var previous: RawSnapshot?
        let lines = SSH.scriptLines(node.ssh, RemoteScripts.metricsLoop, arguments: [String(interval)])
        for try await line in lines {
            if line.hasPrefix("@@BEGIN") {
                block = [line]
            } else if line == "@@END" {
                let snapshot = SnapshotParser.parse(block)
                block.removeAll(keepingCapacity: true)
                if let sample = MetricsCalculator.sample(previous: previous, current: snapshot) {
                    ingest(sample)
                }
                previous = snapshot
            } else {
                block.append(line)
            }
        }
    }

    private func ingest(_ remote: MetricSample) {
        // Timestamp on the Mac's clock so fleet charts line up regardless of node clock skew.
        var sample = remote
        sample.timestamp = Date()
        status = .online
        latest = sample
        lastUpdate = Date()
        samples.append(sample)
        if samples.count > Self.capacity { samples.removeFirst(samples.count - Self.capacity) }
        guard recordsHistory else { return }
        let store = store, nodeID = node.id
        Task.detached(priority: .utility) {
            try? await store.record(sample, node: nodeID)
        }
    }
}
