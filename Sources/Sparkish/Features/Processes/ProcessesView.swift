import SparkishCore
import SwiftUI

/// Processes page: a live, htop-style list for one Spark that opens into a page per process.
struct ProcessesView: View {
    @Environment(AppModel.self) private var model
    @State private var nodeID: UUID?
    @State private var monitor = ProcessMonitor()
    @State private var opened: ProcessEntry?
    // Kept here so they survive a trip to the detail page.
    @State private var selection: ProcessKey?
    @State private var filter = ""
    @State private var sortOrder = [KeyPathComparator(\ProcessEntry.cpu, order: .reverse)]

    var body: some View {
        Group {
            if model.nodes.isEmpty {
                NoNodesView()
            } else if let opened, let node = nodeID.flatMap(model.monitor) {
                ProcessDetailView(process: opened, node: node, parent: parent(of: opened)) { self.opened = nil }
                    .id(opened.id)
            } else {
                ProcessListView(monitor: monitor, nodeID: $nodeID, selection: $selection, filter: $filter,
                                sortOrder: $sortOrder) { opened = $0 }
            }
        }
        .onChange(of: nodeID) { selection = nil }
        .onChange(of: model.nodes.map(\.id)) { _, ids in
            if let nodeID, !ids.contains(nodeID) {
                self.nodeID = ids.first
                opened = nil
            }
        }
    }

    private func parent(of process: ProcessEntry) -> ProcessEntry? {
        monitor.processes.first { $0.pid == process.parentPID }
    }
}

private struct ProcessListView: View {
    @Environment(AppModel.self) private var model
    let monitor: ProcessMonitor
    @Binding var nodeID: UUID?
    @Binding var selection: ProcessKey?
    @Binding var filter: String
    @Binding var sortOrder: [KeyPathComparator<ProcessEntry>]
    let open: (ProcessEntry) -> Void

    @AppStorage("processTree") private var showsTree = false
    @AppStorage("processKernelThreads") private var showsKernelThreads = false
    @AppStorage(SettingsKey.pollInterval) private var interval = 1.0
    @State private var attempt = 0

    /// Restarts the stream when any of these change.
    private struct StreamKey: Equatable {
        var node: UUID?
        var ssh: SSHTarget?
        var interval: Double
        var attempt: Int
    }

    var body: some View {
        let node = nodeID.flatMap(model.node)
        let rows = rows
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                NodePicker(selection: $nodeID).frame(maxWidth: 240)
                Toggle("Tree", isOn: $showsTree)
                    .help("Group processes under the process that started them")
                Toggle("Kernel threads", isOn: $showsKernelThreads)
                Spacer()
                Text("Double-click a process for details")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let nodeMonitor = nodeID.flatMap(model.monitor), let sample = nodeMonitor.latest, monitor.state == .live {
                ProcessMeters(sample: sample, processes: monitor.processes)
            }
            content(rows)
        }
        .padding(20)
        .navigationTitle("Processes")
        .navigationSubtitle(node?.name ?? "")
        .searchable(text: $filter, prompt: "Command, user or PID")
        .toolbar {
            ToolbarItem {
                Button {
                    if let process = rows.first(where: { $0.id == selection }) { open(process) }
                } label: {
                    Label("Show Details", systemImage: "info.circle")
                }
                .help("Show live details of the selected process")
                .disabled(!rows.contains { $0.id == selection })
            }
        }
        .task(id: StreamKey(node: nodeID, ssh: node?.ssh, interval: interval, attempt: attempt)) {
            if let node { await monitor.run(node, interval: interval) }
        }
    }

    /// GPU use comes from the node's metrics stream, so no second nvidia-smi is needed.
    private var rows: [ProcessEntry] {
        let gpu = Dictionary((nodeID.flatMap(model.monitor)?.latest?.gpuProcesses ?? []).map { ($0.pid, $0) },
                             uniquingKeysWith: { a, _ in a })
        let processes = monitor.processes
            .filter { showsKernelThreads || !$0.isKernelThread }
            .map { process in
                guard let use = gpu[process.pid] else { return process }
                var process = process
                process.usesGPU = true
                process.gpuBytes = use.usedMemoryMiB.map { $0 * 1_048_576 }
                return process
            }
            .sorted(using: sortOrder)
        return showsTree
            ? ProcessListing.tree(processes, filter: filter)
            : processes.filter { ProcessListing.matches($0, filter) }
    }

    @ViewBuilder
    private func content(_ rows: [ProcessEntry]) -> some View {
        if nodeID == nil {
            ContentUnavailableView("No Spark selected", systemImage: "server.rack")
        } else {
            switch monitor.state {
            case .live:
                table(rows)
                    .overlay {
                        if rows.isEmpty { ContentUnavailableView.search(text: filter) }
                    }
            case let .failed(message):
                ContentUnavailableView {
                    Label("Can't read processes", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(message)
                } actions: {
                    Button("Retry Now") { attempt += 1 }
                }
            case .connecting, .ended:
                ProgressView("Reading processes…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func table(_ rows: [ProcessEntry]) -> some View {
        let total = nodeID.flatMap(model.monitor)?.latest?.memTotal ?? 0
        return Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("PID", value: \.pid) { Text(String($0.pid)).monospacedDigit() }
                .width(min: 50, ideal: 60, max: 80)
            TableColumn("Command", value: \.command) { process in
                Text(process.command)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, CGFloat(process.depth) * 14)
                    .help(process.command)
            }
            .width(min: 160, ideal: 260)
            TableColumn("User", value: \.user) { Text($0.user).lineLimit(1) }
                .width(min: 50, ideal: 75, max: 140)
            TableColumn("CPU", value: \.cpu) { process in
                Text(Format.percent(process.cpu, decimals: 1))
                    .monospacedDigit()
                    .foregroundStyle(process.cpu < 0.005 ? Color.secondary : Palette.load(process.cpu))
                    .help("100% is one full core")
            }
            .width(min: 50, ideal: 60, max: 80)
            TableColumn("Memory", value: \.residentBytes) { Text(Format.bytes($0.residentBytes)).monospacedDigit() }
                .width(min: 60, ideal: 75, max: 100)
            TableColumn("Mem %", value: \.residentBytes) { process in
                Text(total == 0 ? "—" : Format.percent(Double(process.residentBytes) / Double(total), decimals: 1))
                    .monospacedDigit()
            }
            .width(min: 45, ideal: 55, max: 70)
            TableColumn("GPU mem", value: \.gpuRank) { process in
                Text(process.gpuText ?? "").monospacedDigit().foregroundStyle(Palette.gpu)
            }
            .width(min: 60, ideal: 70, max: 100)
            TableColumn("Threads", value: \.threads) { Text(String($0.threads)).monospacedDigit() }
                .width(min: 45, ideal: 55, max: 70)
            TableColumn("CPU time", value: \.cpuTime) { Text(Format.duration($0.cpuTime)).monospacedDigit() }
                .width(min: 55, ideal: 70, max: 90)
            TableColumn("State", value: \.state) { process in
                Text(process.state.rawValue).foregroundStyle(process.state.tint)
            }
            .width(min: 55, ideal: 65, max: 80)
        }
        .contextMenu(forSelectionType: ProcessKey.self) { keys in
            if let process = rows.first(where: { keys.contains($0.id) }) {
                Button("Show Details") { open(process) }
            }
        } primaryAction: { keys in
            if let process = rows.first(where: { keys.contains($0.id) }) { open(process) }
        }
    }
}

/// The htop header: a bar per core, memory, swap, and task counts.
private struct ProcessMeters: View {
    let sample: MetricSample
    let processes: [ProcessEntry]

    var body: some View {
        let tasks = processes.filter { !$0.isKernelThread }
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                caption("CPU · \(sample.coreUsage.count) cores", Format.percent(sample.cpuUsage))
                CoreBars(cores: sample.coreUsage).frame(height: 34)
            }
            VStack(alignment: .leading, spacing: 4) {
                caption("Memory", "\(Format.bytes(sample.memUsed)) of \(Format.bytes(sample.memTotal))")
                UsageBar(fraction: sample.memUsage, color: Palette.memory, height: 6)
                caption("Swap", sample.swapTotal == 0 ? "off" : "\(Format.bytes(sample.swapUsed)) of \(Format.bytes(sample.swapTotal))")
                UsageBar(fraction: sample.swapTotal == 0 ? 0 : Double(sample.swapUsed) / Double(sample.swapTotal),
                         color: Palette.disk, height: 6)
            }
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 4) {
                GridRow {
                    caption("Tasks", "\(tasks.count)")
                    caption("Running", "\(processes.filter { $0.state == .running }.count)")
                }
                GridRow {
                    caption("Threads", "\(tasks.map(\.threads).reduce(0, +))")
                    caption("Uptime", Format.duration(sample.uptime))
                }
                GridRow {
                    caption("Load", sample.load.map { String(format: "%.2f", $0) }.joined(separator: "  "))
                        .gridCellColumns(2)
                }
            }
        }
        .padding(14)
        .cardSurface(tint: Palette.cpu)
    }

    private func caption(_ label: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value).monospacedDigit()
        }
        .font(.caption)
        .lineLimit(1)
    }
}

extension ProcessState {
    var tint: Color {
        switch self {
        case .running: Palette.gpu
        case .waiting: Palette.power
        case .zombie, .stopped: Palette.temperature
        case .sleeping, .idle, .unknown: .secondary
        }
    }
}

extension ProcessEntry {
    /// Nil when the process isn't on the GPU.
    var gpuText: String? { usesGPU ? gpuBytes.map { Format.bytes($0) } ?? "In use" : nil }
}
