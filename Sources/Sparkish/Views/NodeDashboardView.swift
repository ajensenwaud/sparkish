import SparkishCore
import SwiftUI

/// Live dashboard for one Spark.
struct NodeDashboardView: View {
    @Environment(AppModel.self) private var model
    let monitor: NodeMonitor
    @AppStorage("chartWindow") private var chartWindow: Double = 120

    var body: some View {
        Group {
            if let sample = monitor.latest {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        header
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 360), spacing: 16, alignment: .top)], spacing: 16) {
                            GPUCard(samples: monitor.samples, sample: sample, window: chartWindow)
                            CPUCard(samples: monitor.samples, sample: sample, window: chartWindow)
                            MemoryCard(samples: monitor.samples, sample: sample, window: chartWindow)
                            ThermalCard(samples: monitor.samples, sample: sample, window: chartWindow)
                            NetworkCard(samples: monitor.samples, sample: sample, window: chartWindow)
                            QSFPCard(samples: monitor.samples, sample: sample, window: chartWindow,
                                     peers: peerNames)
                            StorageCard(samples: monitor.samples, sample: sample, window: chartWindow)
                            ProcessesCard(sample: sample)
                        }
                    }
                    .padding(20)
                }
            } else {
                connectionState
            }
        }
        .navigationTitle(monitor.node.name)
        .navigationSubtitle(monitor.info?.hostname ?? monitor.node.ssh.destination)
        .toolbar {
            ToolbarItemGroup {
                Picker("Window", selection: $chartWindow) {
                    Text("1m").tag(60.0)
                    Text("2m").tag(120.0)
                    Text("5m").tag(300.0)
                    Text("15m").tag(900.0)
                }
                .pickerStyle(.segmented)
                .help("Chart time window")
                Button { monitor.restart() } label: { Label("Reconnect", systemImage: "arrow.clockwise") }
                Button { model.editingNode = monitor.node } label: { Label("Edit", systemImage: "pencil") }
            }
        }
    }

    private var peerNames: [String] {
        model.peers(of: monitor.id).compactMap { model.node($0)?.name }.sorted()
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    StatusDot(status: monitor.status)
                    Text(monitor.info?.gpuName.isEmpty == false ? monitor.info!.gpuName : "DGX Spark")
                        .font(.title2.weight(.semibold))
                }
                if let info = monitor.info {
                    Text([info.os, "Linux \(info.kernel)", info.cpuModel.isEmpty ? nil : "\(info.cpuModel) × \(info.cpuCores)"]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(["Driver \(info.driverVersion)", info.cudaVersion.isEmpty ? nil : "CUDA \(info.cudaVersion)"]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let sample = monitor.latest {
                HStack(spacing: 24) {
                    StatValue(label: "Uptime", value: Format.duration(sample.uptime))
                    StatValue(label: "Load (1m)", value: sample.load.first.map { String(format: "%.2f", $0) } ?? "—")
                    if !peerNames.isEmpty {
                        StatValue(label: "QSFP peer", value: peerNames.joined(separator: ", "), tint: Palette.qsfp)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var connectionState: some View {
        switch monitor.status {
        case let .offline(message):
            ContentUnavailableView {
                Label("Can't reach \(monitor.node.name)", systemImage: "wifi.exclamationmark")
            } description: {
                Text(message)
            } actions: {
                Button("Retry Now") { monitor.restart() }
                Button("Edit Connection…") { model.editingNode = monitor.node }
            }
        default:
            VStack(spacing: 12) {
                ProgressView()
                Text("Connecting to \(monitor.node.ssh.destination)…")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Cards

private struct GPUCard: View {
    let samples: [MetricSample]
    let sample: MetricSample
    let window: TimeInterval

    var body: some View {
        let gpu = sample.gpu
        Card(title: "GPU", systemImage: "cpu.fill", tint: Palette.gpu, trailing: gpu?.pstate) {
            HStack(spacing: 18) {
                RingGauge(fraction: gpu?.utilization, color: Palette.gpu, label: "utilisation",
                          value: Format.percent(gpu?.utilization))
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                    GridRow {
                        StatValue(label: "Power", value: Format.watts(gpu?.powerWatts), tint: Palette.power)
                        StatValue(label: "Temperature", value: Format.celsius(gpu?.temperature), tint: Palette.temperature)
                    }
                    GridRow {
                        StatValue(label: "SM clock", value: Format.mhz(gpu?.smClockMHz))
                        StatValue(label: "Max SM clock", value: Format.mhz(gpu?.maxSmClockMHz))
                    }
                }
            }
            LiveChart(series: [samples.series(id: "util", color: Palette.gpu) { $0.gpu?.utilization }],
                      window: window, maxValue: 1, label: { Format.percent($0) })
                .frame(height: 90)
            LiveChart(series: [samples.series(id: "power", color: Palette.power) { $0.gpu?.powerWatts }],
                      window: window, label: { Format.watts($0) })
                .frame(height: 50)
        }
    }
}

private struct CPUCard: View {
    let samples: [MetricSample]
    let sample: MetricSample
    let window: TimeInterval

    var body: some View {
        Card(title: "CPU", systemImage: "cpu", tint: Palette.cpu, trailing: "\(sample.coreUsage.count) cores") {
            HStack(spacing: 18) {
                RingGauge(fraction: sample.cpuUsage, color: Palette.cpu, label: "usage",
                          value: Format.percent(sample.cpuUsage))
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                    GridRow {
                        StatValue(label: "Frequency (avg)", value: Format.mhz(sample.cpuFrequencyMHz))
                        StatValue(label: "Temperature", value: Format.celsius(sample.cpuTemperature), tint: Palette.temperature)
                    }
                    GridRow {
                        StatValue(label: "Load 1 / 5 / 15",
                                  value: sample.load.map { String(format: "%.1f", $0) }.joined(separator: " / "))
                            .gridCellColumns(2)
                    }
                }
            }
            LiveChart(series: [samples.series(id: "cpu", color: Palette.cpu) { $0.cpuUsage }],
                      window: window, maxValue: 1, label: { Format.percent($0) })
                .frame(height: 90)
            CoreBars(cores: sample.coreUsage)
                .frame(height: 36)
        }
    }
}

private struct MemoryCard: View {
    let samples: [MetricSample]
    let sample: MetricSample
    let window: TimeInterval

    var body: some View {
        Card(title: "Unified Memory", systemImage: "memorychip", tint: Palette.memory,
             trailing: Format.bytes(sample.memTotal)) {
            HStack(spacing: 18) {
                RingGauge(fraction: sample.memUsage, color: Palette.memory, label: "in use",
                          value: Format.percent(sample.memUsage))
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                    GridRow {
                        StatValue(label: "Used", value: Format.bytes(sample.memUsed), tint: Palette.memory)
                        StatValue(label: "Available", value: Format.bytes(sample.memAvailable))
                    }
                    GridRow {
                        StatValue(label: "Cache + buffers", value: Format.bytes(sample.memCached))
                        StatValue(label: "Swap used", value: sample.swapTotal == 0 ? "off" : Format.bytes(sample.swapUsed))
                    }
                }
            }
            LiveChart(series: [samples.series(id: "mem", color: Palette.memory) { Double($0.memUsed) }],
                      window: window, maxValue: Double(max(sample.memTotal, 1)),
                      label: { Format.bytes($0, decimals: 0) })
                .frame(height: 90)
            let gpuMem = sample.gpuProcesses.compactMap(\.usedMemoryMiB).reduce(0, +)
            if gpuMem > 0 {
                HStack {
                    Text("GPU processes").foregroundStyle(.secondary)
                    Spacer()
                    Text(Format.bytes(gpuMem * 1_048_576)).monospacedDigit()
                }
                .font(.caption)
            }
        }
    }
}

private struct ThermalCard: View {
    let samples: [MetricSample]
    let sample: MetricSample
    let window: TimeInterval

    var body: some View {
        Card(title: "Temperature", systemImage: "thermometer.medium", tint: Palette.temperature) {
            HStack(spacing: 24) {
                StatValue(label: "GPU", value: Format.celsius(sample.gpu?.temperature), tint: Palette.temperature)
                StatValue(label: "CPU (hottest zone)", value: Format.celsius(sample.cpuTemperature), tint: Palette.cpu)
            }
            LiveChart(series: [
                samples.series(id: "gpu", color: Palette.temperature, fill: false) { $0.gpu?.temperature },
                samples.series(id: "cpu", color: Palette.cpu, fill: false) { $0.cpuTemperature },
            ], window: window, maxValue: 100, label: { Format.celsius($0) })
                .frame(height: 90)
            let zones = sample.temperatures.sorted { $0.celsius > $1.celsius }.prefix(6)
            if !zones.isEmpty {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    ForEach(Array(zones)) { zone in
                        GridRow {
                            Text(zone.zone).foregroundStyle(.secondary).lineLimit(1)
                            UsageBar(fraction: zone.celsius / 100, color: Palette.load(zone.celsius / 100), height: 6)
                            Text(Format.celsius(zone.celsius)).monospacedDigit()
                                .gridColumnAlignment(.trailing)
                        }
                    }
                }
                .font(.caption)
            }
        }
    }
}

private struct NetworkCard: View {
    let samples: [MetricSample]
    let sample: MetricSample
    let window: TimeInterval

    var body: some View {
        Card(title: "Network", systemImage: "network", tint: Palette.networkRx) {
            HStack(spacing: 24) {
                StatValue(label: "Receive", value: Format.bitRate(sample.netRxRate), tint: Palette.networkRx)
                StatValue(label: "Transmit", value: Format.bitRate(sample.netTxRate), tint: Palette.networkTx)
            }
            LiveChart(series: [
                samples.series(id: "rx", color: Palette.networkRx) { $0.netRxRate },
                samples.series(id: "tx", color: Palette.networkTx) { $0.netTxRate },
            ], window: window, label: { Format.bitRate($0) })
                .frame(height: 90)
            let interfaces = sample.interfaces.filter { !$0.isCX7 && ($0.rxTotal + $0.txTotal) > 0 }.prefix(5)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                ForEach(Array(interfaces)) { iface in
                    GridRow {
                        Text(iface.name).lineLimit(1)
                        Text("↓ " + Format.bitRate(iface.rxRate)).foregroundStyle(Palette.networkRx)
                        Text("↑ " + Format.bitRate(iface.txRate)).foregroundStyle(Palette.networkTx)
                    }
                }
            }
            .font(.caption.monospacedDigit())
        }
    }
}

private struct QSFPCard: View {
    let samples: [MetricSample]
    let sample: MetricSample
    let window: TimeInterval
    let peers: [String]

    var body: some View {
        let ports = sample.interfaces.filter(\.isCX7)
        Card(title: "QSFP / ConnectX-7", systemImage: "cable.connector", tint: Palette.qsfp,
             trailing: peers.isEmpty ? nil : "↔ " + peers.joined(separator: ", ")) {
            if ports.isEmpty {
                Text("No ConnectX-7 interfaces detected.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                HStack(spacing: 24) {
                    StatValue(label: "Receive", value: Format.bitRate(sample.qsfpRxRate), tint: Palette.networkRx)
                    StatValue(label: "Transmit", value: Format.bitRate(sample.qsfpTxRate), tint: Palette.qsfp)
                }
                LiveChart(series: [
                    samples.series(id: "rx", color: Palette.networkRx) { $0.qsfpRxRate },
                    samples.series(id: "tx", color: Palette.qsfp) { $0.qsfpTxRate },
                ], window: window, label: { Format.bitRate($0) })
                    .frame(height: 90)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    ForEach(ports) { port in
                        GridRow {
                            Circle().fill(port.operUp == true ? Color.green : Color.secondary.opacity(0.4))
                                .frame(width: 7, height: 7)
                            Text(port.name).lineLimit(1)
                            Text(port.operUp == true ? Format.linkSpeed(port.speedMbps) : "down")
                                .foregroundStyle(.secondary)
                            Text(port.mtu.map { "MTU \($0)" } ?? "").foregroundStyle(.secondary)
                            Text("↓ " + Format.bitRate(port.rxRate)).foregroundStyle(Palette.networkRx)
                            Text("↑ " + Format.bitRate(port.txRate)).foregroundStyle(Palette.qsfp)
                        }
                    }
                }
                .font(.caption.monospacedDigit())
            }
        }
    }
}

private struct StorageCard: View {
    let samples: [MetricSample]
    let sample: MetricSample
    let window: TimeInterval

    var body: some View {
        Card(title: "Storage", systemImage: "internaldrive", tint: Palette.disk) {
            HStack(spacing: 24) {
                StatValue(label: "Read", value: Format.byteRate(sample.diskReadRate), tint: Palette.networkRx)
                StatValue(label: "Write", value: Format.byteRate(sample.diskWriteRate), tint: Palette.disk)
            }
            LiveChart(series: [
                samples.series(id: "read", color: Palette.networkRx) { $0.diskReadRate },
                samples.series(id: "write", color: Palette.disk) { $0.diskWriteRate },
            ], window: window, label: { Format.byteRate($0) })
                .frame(height: 70)
            ForEach(sample.filesystems.prefix(4)) { fs in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(fs.mount).lineLimit(1)
                        Spacer()
                        Text("\(Format.bytes(fs.used)) of \(Format.bytes(fs.total))")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption.monospacedDigit())
                    UsageBar(fraction: fs.usage, color: Palette.load(fs.usage), height: 6)
                }
            }
        }
    }
}

private struct ProcessesCard: View {
    let sample: MetricSample

    var body: some View {
        Card(title: "GPU Processes", systemImage: "list.bullet.rectangle", tint: Palette.gpu,
             trailing: "\(sample.gpuProcesses.count)") {
            if sample.gpuProcesses.isEmpty {
                Text("No compute processes on the GPU.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        Text("PID"); Text("Process"); Text("Memory").gridColumnAlignment(.trailing)
                    }
                    .foregroundStyle(.secondary)
                    Divider()
                    ForEach(sample.gpuProcesses) { proc in
                        GridRow {
                            Text(String(proc.pid)).monospacedDigit()
                            Text((proc.name as NSString).lastPathComponent).lineLimit(1).help(proc.name)
                            Text(proc.usedMemoryMiB.map { Format.bytes($0 * 1_048_576) } ?? "—").monospacedDigit()
                        }
                    }
                }
                .font(.caption)
            }
        }
    }
}
