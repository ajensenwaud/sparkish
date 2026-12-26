import SparkishCore
import SwiftUI

/// Multi-pane fleet view: totals, one metric compared across every Spark, and a live card per node.
struct OverviewView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("overviewMetric") private var metric: FleetMetric = .gpuUtil
    @AppStorage("chartWindow") private var chartWindow: Double = 120

    var body: some View {
        Group {
            if model.nodes.isEmpty {
                NoNodesView()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        FleetStage()
                        FleetSummary(monitors: model.orderedMonitors)
                        compareCard
                        if !model.qsfpLinks.isEmpty { linksCard }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 16, alignment: .top)], spacing: 16) {
                            ForEach(Array(model.orderedMonitors.enumerated()), id: \.element.id) { index, monitor in
                                NodeTile(monitor: monitor, color: Palette.series(index), window: chartWindow,
                                         peers: model.peers(of: monitor.id).compactMap { model.node($0)?.name })
                                    .onTapGesture { model.selection = .node(monitor.id) }
                            }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .navigationTitle("Overview")
        .navigationSubtitle("\(model.orderedMonitors.filter(\.status.isOnline).count) of \(model.nodes.count) online")
    }

    private var compareCard: some View {
        let monitors = model.orderedMonitors
        return Card(title: "Fleet · \(metric.title)", systemImage: "chart.xyaxis.line", tint: metric.color) {
            Picker("Metric", selection: $metric) {
                ForEach(FleetMetric.allCases) { Text($0.shortTitle).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            LiveChart(
                series: monitors.enumerated().map { index, monitor in
                    monitor.samples.series(id: monitor.id.uuidString, color: Palette.series(index), fill: monitors.count == 1) {
                        metric.value($0)
                    }
                },
                window: chartWindow, maxValue: metric.fixedMax, label: metric.format, lineWidth: 2
            )
            .frame(height: 180)
            HStack(spacing: 16) {
                ForEach(Array(monitors.enumerated()), id: \.element.id) { index, monitor in
                    HStack(spacing: 5) {
                        Circle().fill(Palette.series(index)).frame(width: 8, height: 8)
                        Text(monitor.node.name)
                        Text(monitor.latest.flatMap(metric.value).map(metric.format) ?? "—")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .font(.caption)
                }
            }
        }
    }

    private var linksCard: some View {
        Card(title: "QSFP Pairs", systemImage: "cable.connector.horizontal", tint: Palette.qsfp) {
            ForEach(model.qsfpLinks) { link in
                HStack(spacing: 8) {
                    Text(model.node(link.a)?.name ?? "?").fontWeight(.medium)
                    Text("\(link.aInterface) \(link.aAddress)").foregroundStyle(.secondary)
                    Image(systemName: "arrow.left.and.right").foregroundStyle(Palette.qsfp)
                    Text(model.node(link.b)?.name ?? "?").fontWeight(.medium)
                    Text("\(link.bInterface) \(link.bAddress)").foregroundStyle(.secondary)
                    Spacer()
                    Text(link.subnet).foregroundStyle(.secondary)
                }
                .font(.callout.monospacedDigit())
            }
        }
    }
}

/// Metrics comparable across the fleet.
enum FleetMetric: String, CaseIterable, Identifiable {
    case gpuUtil, cpu, memory, gpuPower, gpuTemp, qsfp

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gpuUtil: "GPU Utilisation"
        case .cpu: "CPU Usage"
        case .memory: "Unified Memory"
        case .gpuPower: "GPU Power"
        case .gpuTemp: "GPU Temperature"
        case .qsfp: "QSFP Throughput"
        }
    }

    var shortTitle: String {
        switch self {
        case .gpuUtil: "GPU"
        case .cpu: "CPU"
        case .memory: "Memory"
        case .gpuPower: "Power"
        case .gpuTemp: "Temp"
        case .qsfp: "QSFP"
        }
    }

    var color: Color {
        switch self {
        case .gpuUtil: Palette.gpu
        case .cpu: Palette.cpu
        case .memory: Palette.memory
        case .gpuPower: Palette.power
        case .gpuTemp: Palette.temperature
        case .qsfp: Palette.qsfp
        }
    }

    var fixedMax: Double? {
        switch self {
        case .gpuUtil, .cpu, .memory: 1
        case .gpuTemp: 100
        case .gpuPower, .qsfp: nil
        }
    }

    func value(_ s: MetricSample) -> Double? {
        switch self {
        case .gpuUtil: s.gpu?.utilization
        case .cpu: s.cpuUsage
        case .memory: s.memUsage
        case .gpuPower: s.gpu?.powerWatts
        case .gpuTemp: s.gpu?.temperature
        case .qsfp: s.qsfpRxRate + s.qsfpTxRate
        }
    }

    func format(_ v: Double) -> String {
        switch self {
        case .gpuUtil, .cpu, .memory: Format.percent(v)
        case .gpuPower: Format.watts(v)
        case .gpuTemp: Format.celsius(v)
        case .qsfp: Format.bitRate(v)
        }
    }
}

private struct FleetSummary: View {
    let monitors: [NodeMonitor]

    var body: some View {
        let samples = monitors.filter(\.status.isOnline).compactMap(\.latest)
        let gpuUtils = samples.compactMap { $0.gpu?.utilization }
        let power = samples.compactMap { $0.gpu?.powerWatts }.reduce(0, +)
        let memUsed = samples.map(\.memUsed).reduce(0, +)
        let memTotal = samples.map(\.memTotal).reduce(0, +)
        let hottest = samples.compactMap { $0.gpu?.temperature }.max()
        HStack(spacing: 12) {
            SummaryTile(title: "Online", value: "\(samples.count)/\(monitors.count)", systemImage: "server.rack", tint: .green)
            SummaryTile(title: "Avg GPU", value: Format.percent(gpuUtils.isEmpty ? nil : gpuUtils.reduce(0, +) / Double(gpuUtils.count)),
                        systemImage: "cpu.fill", tint: Palette.gpu)
            SummaryTile(title: "GPU Power", value: Format.watts(samples.isEmpty ? nil : power), systemImage: "bolt.fill", tint: Palette.power)
            SummaryTile(title: memTotal == 0 ? "Memory" : "of \(Format.bytes(memTotal, decimals: 0))",
                        value: memTotal == 0 ? "—" : Format.bytes(memUsed, decimals: 0),
                        systemImage: "memorychip", tint: Palette.memory)
            SummaryTile(title: "Peak GPU", value: Format.celsius(hottest), systemImage: "thermometer.medium", tint: Palette.temperature)
        }
    }
}

private struct SummaryTile: View {
    var title: String
    var value: String
    var systemImage: String
    var tint: Color

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(tint)
                .frame(width: 24)
            StatValue(label: title, value: value)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .cardSurface(tint: tint)
    }
}

/// Compact live card for one node in the fleet grid.
private struct NodeTile: View {
    let monitor: NodeMonitor
    let color: Color
    let window: TimeInterval
    let peers: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                StatusDot(status: monitor.status)
                Text(monitor.node.name).font(.headline)
                if !peers.isEmpty {
                    Label(peers.joined(separator: ", "), systemImage: "link")
                        .font(.caption)
                        .foregroundStyle(Palette.qsfp)
                        .lineLimit(1)
                }
                Spacer()
                Circle().fill(color).frame(width: 8, height: 8)
            }
            if let s = monitor.latest, monitor.status.isOnline {
                HStack(spacing: 14) {
                    RingGauge(fraction: s.gpu?.utilization, color: Palette.gpu, label: "GPU",
                              value: Format.percent(s.gpu?.utilization), size: 64)
                    RingGauge(fraction: s.cpuUsage, color: Palette.cpu, label: "CPU",
                              value: Format.percent(s.cpuUsage), size: 64)
                    RingGauge(fraction: s.memUsage, color: Palette.memory, label: "Memory",
                              value: Format.percent(s.memUsage), size: 64)
                    VStack(alignment: .leading, spacing: 4) {
                        Label(Format.watts(s.gpu?.powerWatts), systemImage: "bolt.fill").foregroundStyle(Palette.power)
                        Label(Format.celsius(s.gpu?.temperature), systemImage: "thermometer.medium").foregroundStyle(Palette.temperature)
                        Label(Format.bitRate(s.qsfpRxRate + s.qsfpTxRate), systemImage: "cable.connector").foregroundStyle(Palette.qsfp)
                    }
                    .font(.caption.monospacedDigit())
                    .labelStyle(.titleAndIcon)
                }
                LiveChart(series: [
                    monitor.samples.series(id: "gpu", color: Palette.gpu) { $0.gpu?.utilization },
                    monitor.samples.series(id: "cpu", color: Palette.cpu, fill: false) { $0.cpuUsage },
                ], window: window, maxValue: 1, label: nil, lineWidth: 1.4, showsGrid: false)
                    .frame(height: 44)
            } else {
                Text(statusText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 108, alignment: .center)
            }
        }
        .padding(14)
        .cardSurface(tint: color)
        .contentShape(Rectangle())
    }

    private var statusText: String {
        switch monitor.status {
        case let .offline(message): "Offline — \(message)"
        case .connecting: "Connecting…"
        default: "Waiting for data…"
        }
    }
}
