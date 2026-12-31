import Foundation
import Observation
import SparkishCore

/// Whether a process stream is delivering.
enum ProcessStreamState: Equatable {
    case connecting
    case live
    case failed(String)
    /// The process being watched has exited.
    case ended
}

/// Runs one of the `ProcessScripts` and hands over each frame, reconnecting after errors.
/// Returns when the script finishes, `onFrame` returns false or the task is cancelled.
@MainActor
private func followFrames(_ target: SSHTarget, _ script: String, _ arguments: [String],
                          onError: (String) -> Void, onFrame: (ProcessFrame) -> Bool) async {
    var backoff = 2.0
    while !Task.isCancelled {
        do {
            var block: [String] = []
            for try await line in SSH.scriptLines(target, script, arguments: arguments) {
                if line == "@@END" {
                    guard onFrame(ProcessFrame(block)) else { return }
                    backoff = 2
                    block.removeAll(keepingCapacity: true)
                } else {
                    block.append(line)
                }
            }
            return
        } catch {
            if Task.isCancelled { return }
            onError(error.localizedDescription)
        }
        try? await Task.sleep(for: .seconds(backoff))
        backoff = min(backoff * 2, 30)
    }
}

/// Live process list of one Spark. Streams only while `run` is running, and nothing is stored.
@MainActor
@Observable
final class ProcessMonitor {
    private(set) var state = ProcessStreamState.connecting
    private(set) var processes: [ProcessEntry] = []

    func run(_ node: SparkNode, interval: Double) async {
        state = .connecting
        processes = []
        #if DEBUG
        if let spark = DemoMode.fleet.first(where: { $0.node.id == node.id }) {
            guard spark.isOnline else { return state = .failed("Switched off (demo)") }
            while !Task.isCancelled {
                processes = spark.processes(at: Date())
                state = .live
                try? await Task.sleep(for: .seconds(interval))
            }
            return
        }
        #endif
        var previous: ProcessFrame?
        await followFrames(node.ssh, ProcessScripts.list, [String(interval)]) { message in
            state = .failed(message)
            processes = []
        } onFrame: { frame in
            if let current = ProcessCalculator.processes(previous: previous, current: frame) {
                processes = current
                state = .live
            }
            previous = frame
            return true
        }
        // The list script never finishes by itself, so the connection was closed.
        if !Task.isCancelled { state = .failed("Connection closed") }
    }
}

/// Live detail of one process, with a short in-memory buffer for its charts.
@MainActor
@Observable
final class ProcessInspector {
    private(set) var state = ProcessStreamState.connecting
    private(set) var latest: ProcessDetail?
    private(set) var charts = Charts()

    /// Chart points, newest last.
    struct Charts {
        var cpu: [ChartPoint] = []
        var resident: [ChartPoint] = []
        var read: [ChartPoint] = []
        var write: [ChartPoint] = []
    }

    func run(_ process: ProcessKey, on node: SparkNode, interval: Double) async {
        #if DEBUG
        if let spark = DemoMode.fleet.first(where: { $0.node.id == node.id }) {
            while !Task.isCancelled {
                guard let detail = spark.processDetail(process.pid, at: Date()) else { return state = .ended }
                ingest(detail)
                try? await Task.sleep(for: .seconds(interval))
            }
            return
        }
        #endif
        var previous: ProcessFrame?
        await followFrames(node.ssh, ProcessScripts.detail, [String(interval), String(process.pid)]) { message in
            state = .failed(message)
        } onFrame: { frame in
            if let detail = ProcessCalculator.detail(previous: previous, current: frame) {
                // Same ID, different start time: the process exited and its ID was reused.
                guard detail.process.id == process else { return false }
                ingest(detail)
            }
            previous = frame
            return true
        }
        if !Task.isCancelled { state = .ended }
    }

    private func ingest(_ detail: ProcessDetail) {
        let now = Date()
        func add(_ value: Double?, to points: inout [ChartPoint]) {
            guard let value else { return }
            points.append(ChartPoint(time: now, value: value))
            if points.count > NodeMonitor.capacity { points.removeFirst(points.count - NodeMonitor.capacity) }
        }
        add(detail.process.cpu, to: &charts.cpu)
        add(Double(detail.process.residentBytes), to: &charts.resident)
        add(detail.readRate, to: &charts.read)
        add(detail.writeRate, to: &charts.write)
        latest = detail
        state = .live
    }
}
