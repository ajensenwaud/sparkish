import Foundation
import Observation
import SparkishCore

/// Runs one benchmark at a time off the main actor and mirrors its progress, live text and partial results for the UI.
@MainActor
@Observable
final class BenchmarkSession {
    /// One session for the app, so a run keeps going (and is saved) while the user visits other pages.
    static let shared = BenchmarkSession()

    struct LogLine: Identifiable {
        let id: Int
        let date: Date
        let text: String
    }

    /// Longest live preview kept per stream.
    static let laneLimit = 4000
    static let logLimit = 2000

    private(set) var running: BenchmarkKind?
    /// Kind of the current or most recent run; its tab shows the progress card and log.
    private(set) var lastKind: BenchmarkKind?
    private(set) var step = ""
    private(set) var progress: Double = 0
    private(set) var log: [LogLine] = []
    /// Live generated text, one lane per concurrent stream.
    private(set) var lanes: [String] = []
    private(set) var error: String?

    /// Results of the current or latest run of each kind; partial while running.
    var speed: SpeedRun?
    var quality: QualityRun?
    var fleet: FleetRun?

    /// Bumped whenever a run is saved, so the history tab reloads.
    private(set) var savedCount = 0

    @ObservationIgnored private var worker: Task<BenchmarkResult, Error>?
    @ObservationIgnored private var cancelled = false
    @ObservationIgnored private var tokenTimes: [Date] = []
    @ObservationIgnored private var nextLogID = 0

    var isRunning: Bool { running != nil }

    /// Approximate generation rate over the last two seconds (stream deltas ≈ tokens).
    func liveRate(at now: Date) -> Double? {
        guard isRunning, let first = tokenTimes.first else { return nil }
        let window = min(2, max(now.timeIntervalSince(first), 0.25))
        let recent = tokenTimes.reversed().prefix { now.timeIntervalSince($0) <= window }.count
        return Double(recent) / window
    }

    func clearError() { error = nil }

    func cancel() {
        guard let worker else { return }
        cancelled = true
        step = "Cancelling…"
        worker.cancel()
    }

    /// Starts `work` with a reporter; saves its result to `store` when it completes.
    func start(
        _ kind: BenchmarkKind,
        store: HistoryStore,
        prepare: () -> Void,
        work: @escaping @Sendable (@escaping BenchmarkReporter) async throws -> BenchmarkResult
    ) {
        guard running == nil else { return }
        running = kind
        lastKind = kind
        step = "Starting…"
        progress = 0
        error = nil
        lanes = []
        log = []
        tokenTimes = []
        cancelled = false
        prepare()
        append("Started \(kind.title.lowercased()) benchmark")

        let (events, continuation) = AsyncStream<BenchmarkEvent>.makeStream(bufferingPolicy: .unbounded)
        let worker = Task.detached {
            defer { continuation.finish() }
            return try await work { continuation.yield($0) }
        }
        self.worker = worker
        Task { [weak self] in
            // Apply every event in order before handling the outcome.
            for await event in events { self?.apply(event) }
            let outcome = await worker.result
            self?.finish(outcome, store: store)
        }
    }

    private func finish(_ outcome: Result<BenchmarkResult, Error>, store: HistoryStore) {
        defer {
            running = nil
            worker = nil
            tokenTimes = []
        }
        switch outcome {
        case let .success(result):
            switch result {
            case let .speed(run): speed = run
            case let .quality(run): quality = run
            case let .fleet(run): fleet = run
            }
            progress = 1
            step = "Finished"
            append("Finished — saved to history")
            Task {
                do {
                    try await store.save(result.record())
                    savedCount += 1
                } catch {
                    self.error = "Couldn't save the result: \(error.localizedDescription)"
                }
            }
        case let .failure(failure):
            if failure is CancellationError || cancelled {
                step = "Cancelled"
                append("Cancelled")
            } else {
                step = "Failed"
                error = failure.localizedDescription
                append("Error: \(failure.localizedDescription)")
            }
        }
    }

    private func apply(_ event: BenchmarkEvent) {
        switch event {
        case let .step(text):
            step = text
            append(text)
        case let .log(text):
            append(text)
        case let .progress(value):
            progress = value
        case let .streamsStarted(count):
            lanes = Array(repeating: "", count: count)
            tokenTimes.removeAll(keepingCapacity: true)
        case let .text(stream, text):
            while lanes.count <= stream { lanes.append("") }
            var lane = lanes[stream] + text
            if lane.count > Self.laneLimit { lane = String(lane.suffix(Self.laneLimit)) }
            lanes[stream] = lane
            let now = Date()
            tokenTimes.append(now)
            if let cut = tokenTimes.firstIndex(where: { now.timeIntervalSince($0) <= 2 }), cut > 0 {
                tokenTimes.removeFirst(cut)
            }
        case let .speedSize(point):
            speed?.sizes.append(point)
        case let .speedConcurrency(point):
            speed?.concurrency.append(point)
        case let .qualityItem(item):
            quality?.items.append(item)
        case let .fleetNode(result):
            if let index = fleet?.nodes.firstIndex(where: { $0.nodeID == result.nodeID }) {
                fleet?.nodes[index] = result
            } else {
                fleet?.nodes.append(result)
            }
        }
    }

    private func append(_ text: String) {
        log.append(LogLine(id: nextLogID, date: Date(), text: text))
        nextLogID += 1
        if log.count > Self.logLimit { log.removeFirst(log.count - Self.logLimit) }
    }
}

/// Models served on the selected node, loaded through a short-lived tunnel.
@MainActor
@Observable
final class ModelCatalog {
    private(set) var models: [ServedModel] = []
    private(set) var loading = false
    private(set) var error: String?
    private(set) var nodeID: UUID?
    var selection: String?

    var selected: ServedModel? { models.first { $0.id == selection } }

    @ObservationIgnored private var task: Task<Void, Never>?

    func load(_ node: SparkNode?) {
        task?.cancel()
        nodeID = node?.id
        models = []
        error = nil
        guard let node else { loading = false; return }
        loading = true
        task = Task {
            do {
                let found = try await fetchModels(on: node)
                guard !Task.isCancelled else { return }
                models = found
                if selection == nil || !found.contains(where: { $0.id == selection }) { selection = found.first?.id }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }
}

/// Loads and saves a settings value under a `bench.` key.
@MainActor
enum BenchmarkSettingsStore {
    static func load<T: Codable & Sendable>(_ type: T.Type, key: String, store: HistoryStore) async -> T? {
        try? await store.value(type, forKey: key)
    }

    static func save<T: Codable & Sendable>(_ value: T, key: String, store: HistoryStore) {
        Task { try? await store.setValue(value, forKey: key) }
    }
}
