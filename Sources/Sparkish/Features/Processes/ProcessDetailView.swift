import SparkishCore
import SwiftUI

/// Live page for one process: CPU, memory, disk, scheduling, threads and where it came from.
struct ProcessDetailView: View {
    /// The process as it was when opened.
    let process: ProcessEntry
    let node: NodeMonitor
    let parent: ProcessEntry?
    let close: () -> Void

    @State private var inspector = ProcessInspector()
    @AppStorage("chartWindow") private var chartWindow = 120.0
    @AppStorage(SettingsKey.pollInterval) private var interval = 1.0

    private struct StreamKey: Equatable {
        var ssh: SSHTarget
        var interval: Double
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if let detail = inspector.latest {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 360), spacing: 16, alignment: .top)], spacing: 16) {
                        cpuCard(detail)
                        diskCard(detail)
                        memoryCard(detail)
                        schedulingCard(detail)
                    }
                    originCard(detail)
                    ThreadsCard(threads: detail.threads)
                } else if inspector.state == .connecting {
                    ProgressView("Reading process…").frame(maxWidth: .infinity, minHeight: 200)
                }
            }
            .padding(20)
        }
        .navigationTitle(process.name)
        .navigationSubtitle("PID \(String(process.pid)) on \(node.node.name)")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button(action: close) { Label("All Processes", systemImage: "chevron.left") }
                    .help("Back to all processes")
                    .keyboardShortcut("[")
            }
            ToolbarItem {
                Picker("Window", selection: $chartWindow) {
                    Text("1m").tag(60.0)
                    Text("2m").tag(120.0)
                    Text("5m").tag(300.0)
                    Text("15m").tag(900.0)
                }
                .pickerStyle(.segmented)
                .help("Chart time window")
            }
        }
        .task(id: StreamKey(ssh: node.node.ssh, interval: interval)) {
            await inspector.run(process.id, on: node.node, interval: interval)
        }
    }

    @ViewBuilder
    private var header: some View {
        let current = inspector.latest?.process ?? process
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(process.name).font(.title2.weight(.semibold))
                Text(["User \(process.user)", parent.map { "started by \($0.name) (\($0.pid))" }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            StatValue(label: "State", value: inspector.state == .ended ? "Exited" : current.state.rawValue,
                      tint: inspector.state == .ended ? .secondary : current.state.tint)
            StatValue(label: "Running for", value: Format.duration(current.elapsed))
            StatValue(label: "CPU time", value: Format.duration(current.cpuTime))
        }
        switch inspector.state {
        case .ended:
            Label(inspector.latest == nil ? "This process has exited." : "This process has exited. The last reading is shown.",
                  systemImage: "stop.circle")
                .foregroundStyle(.secondary)
        case let .failed(message):
            Label("Connection lost, retrying. \(message)", systemImage: "wifi.exclamationmark")
                .foregroundStyle(Palette.temperature)
        case .connecting, .live:
            EmptyView()
        }
    }

    private func cpuCard(_ detail: ProcessDetail) -> some View {
        Card(title: "CPU", systemImage: "cpu", tint: Palette.cpu, trailing: "100% = one core") {
            HStack(spacing: 24) {
                StatValue(label: "Usage", value: Format.percent(detail.process.cpu, decimals: 1), tint: Palette.cpu)
                StatValue(label: "Last core", value: detail.process.lastCore.map(String.init) ?? "—")
            }
            LiveChart(series: [ChartSeries(id: "cpu", color: Palette.cpu, points: inspector.charts.cpu)],
                      window: chartWindow, label: { Format.percent($0) })
                .frame(height: 90)
        }
    }

    private func memoryCard(_ detail: ProcessDetail) -> some View {
        let gpu = node.latest?.gpuProcesses.first { $0.pid == process.pid }
        return Card(title: "Memory", systemImage: "memorychip", tint: Palette.memory,
                    trailing: node.latest.map { Format.percent(Double(detail.process.residentBytes) / Double(max($0.memTotal, 1)), decimals: 1) }) {
            HStack(spacing: 24) {
                StatValue(label: "Resident", value: Format.bytes(detail.process.residentBytes), tint: Palette.memory)
                StatValue(label: "Peak", value: bytes(detail.peakResidentBytes))
                if let gpu {
                    StatValue(label: "GPU", value: gpu.usedMemoryMiB.map { Format.bytes($0 * 1_048_576) } ?? "In use",
                              tint: Palette.gpu)
                }
            }
            LiveChart(series: [ChartSeries(id: "mem", color: Palette.memory, points: inspector.charts.resident)],
                      window: chartWindow, label: { Format.bytes($0) })
                .frame(height: 90)
            FactGrid(facts: [
                ("Private", bytes(detail.anonymousBytes)), ("File-backed", bytes(detail.fileBytes)),
                ("Shared", bytes(detail.sharedBytes)), ("Swapped", bytes(detail.swapBytes)),
                ("Virtual", Format.bytes(detail.process.virtualBytes)),
            ])
        }
    }

    private func diskCard(_ detail: ProcessDetail) -> some View {
        Card(title: "Disk", systemImage: "internaldrive", tint: Palette.disk) {
            if let read = detail.readRate, let write = detail.writeRate {
                HStack(spacing: 24) {
                    StatValue(label: "Read", value: Format.byteRate(read), tint: Palette.networkRx)
                    StatValue(label: "Write", value: Format.byteRate(write), tint: Palette.disk)
                }
                LiveChart(series: [
                    ChartSeries(id: "read", color: Palette.networkRx, points: inspector.charts.read),
                    ChartSeries(id: "write", color: Palette.disk, points: inspector.charts.write),
                ], window: chartWindow, label: { Format.byteRate($0) })
                    .frame(height: 90)
            } else {
                Text("Linux only shows disk activity for your own processes. This one belongs to \(process.user).")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            }
        }
    }

    private func schedulingCard(_ detail: ProcessDetail) -> some View {
        Card(title: "Scheduling", systemImage: "timer", tint: Palette.power) {
            FactGrid(facts: [
                ("Priority", String(detail.process.priority)), ("Nice", String(detail.process.nice)),
                ("Threads", String(detail.process.threads)), ("Allowed cores", detail.allowedCores ?? "—"),
                ("Voluntary switches", perSecond(detail.voluntarySwitches)),
                ("Involuntary switches", perSecond(detail.involuntarySwitches)),
                ("Open files", detail.openFiles.map(String.init) ?? "—"),
            ])
        }
    }

    private func originCard(_ detail: ProcessDetail) -> some View {
        Card(title: "Command", systemImage: "terminal") {
            Text(detail.process.command)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            FactGrid(facts: [
                ("Executable", detail.executable ?? "—"), ("Working directory", detail.workingDirectory ?? "—"),
                ("Control group", detail.controlGroup ?? "—"),
            ])
        }
    }

    private func bytes(_ value: UInt64?) -> String { value.map { Format.bytes($0) } ?? "—" }
    private func perSecond(_ value: Double?) -> String { value.map { String(format: "%.0f/s", $0) } ?? "—" }
}

/// Label and value pairs, one per row.
private struct FactGrid: View {
    let facts: [(label: String, value: String)]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
            ForEach(facts, id: \.label) { fact in
                GridRow {
                    Text(fact.label).foregroundStyle(.secondary)
                    Text(fact.value)
                        .monospacedDigit()
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.callout)
    }
}

/// The busiest threads, like `htop` with threads shown.
private struct ThreadsCard: View {
    let threads: [ProcessEntry]
    private static let limit = 20

    var body: some View {
        let busiest = threads.sorted { ($0.cpu, $0.cpuTime) > ($1.cpu, $1.cpuTime) }.prefix(Self.limit)
        Card(title: "Threads", systemImage: "line.3.horizontal", tint: Palette.cpu,
             trailing: threads.count > Self.limit ? "busiest \(Self.limit) of \(threads.count)" : "\(threads.count)") {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Text("TID"); Text("Name"); Text("State"); Text("Core"); Text("CPU time"); Text("CPU")
                    Color.clear.frame(height: 1)
                }
                .foregroundStyle(.secondary)
                Divider()
                ForEach(Array(busiest)) { thread in
                    GridRow {
                        Text(String(thread.pid))
                        Text(thread.name).lineLimit(1)
                        Text(thread.state.rawValue).foregroundStyle(thread.state.tint)
                        Text(thread.lastCore.map(String.init) ?? "—")
                        Text(Format.duration(thread.cpuTime))
                        Text(Format.percent(thread.cpu, decimals: 1))
                        UsageBar(fraction: min(thread.cpu, 1), color: Palette.load(thread.cpu), height: 6)
                    }
                }
            }
            .font(.caption.monospacedDigit())
        }
    }
}
