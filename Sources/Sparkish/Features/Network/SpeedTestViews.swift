import Charts
import SparkishCore
import SwiftUI

/// TCP (iperf3) and RDMA (ib_write_bw) speed tests across one link.
struct QSFPSpeedTestCard: View {
    let ends: QSFPLinkEnds
    let controller: NetworkController
    @AppStorage("network.test.kind") private var kind: SpeedTestKind = .tcp
    @AppStorage("network.test.direction") private var direction: SpeedTestDirection = .forward
    @AppStorage("network.test.parallel") private var parallel = 4
    @AppStorage("network.test.duration") private var duration = 10

    private var config: SpeedTestConfig {
        SpeedTestConfig(kind: kind, direction: direction, parallel: parallel, duration: duration)
    }

    private var isRunning: Bool {
        controller.activity?.linkID == ends.link.id && controller.activity?.expected != nil
    }

    var body: some View {
        Card(title: "Speed Test", systemImage: "speedometer", tint: Palette.qsfp) {
            controls
            missingTools
            if isRunning, let activity = controller.activity {
                progress(activity)
            } else if let record = controller.latest[ends.link.id] {
                QSFPSpeedResultView(record: record)
            } else {
                Text("Run a test to measure throughput between \(ends.a.name) and \(ends.b.name). Tests send up to line-rate traffic over this link for their duration.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Picker("Test", selection: $kind) {
                    ForEach(SpeedTestKind.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Picker("Direction", selection: $direction) {
                    Text("\(ends.a.name) → \(ends.b.name)").tag(SpeedTestDirection.forward)
                    Text("\(ends.b.name) → \(ends.a.name)").tag(SpeedTestDirection.reverse)
                    Text("Both ways").tag(SpeedTestDirection.bidirectional)
                }
                .fixedSize()
                Spacer()
            }
            HStack(spacing: 16) {
                Stepper(value: $parallel, in: 1...32) {
                    Text("\(kind == .tcp ? "Streams" : "Queue pairs"): \(parallel)")
                        .monospacedDigit()
                }
                .fixedSize()
                .help(kind == .tcp ? "Parallel TCP streams (iperf3 -P)" : "RDMA queue pairs (ib_write_bw -q)")
                Picker("Duration", selection: $duration) {
                    ForEach([5, 10, 20, 30, 60], id: \.self) { Text("\($0) s").tag($0) }
                }
                .fixedSize()
                Spacer()
                if isRunning {
                    Button("Cancel Test") { controller.cancel() }
                } else {
                    Button {
                        controller.runSpeedTest(ends, config: config)
                    } label: {
                        Label("Start Test", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.isBusy || !missingNodes.isEmpty)
                }
            }
        }
    }

    /// Ends whose inspection shows the selected test's tool missing.
    private var missingNodes: [SparkNode] {
        [ends.a, ends.b].filter { node in
            guard let tools = controller.reports[node.id]?.tools else { return false }
            return kind == .tcp ? !tools.iperf3 : !tools.perftest
        }
    }

    @ViewBuilder
    private var missingTools: some View {
        let missing = missingNodes
        if !missing.isEmpty {
            let tool = kind == .tcp ? "iperf3" : "perftest (ib_write_bw)"
            let names = missing.map(\.name).joined(separator: " and ")
            HStack {
                Label("\(tool) isn't installed on \(names).", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Spacer()
                Button("Install on \(names)") { controller.installTools(on: missing) }
                    .disabled(controller.isBusy)
                    .help("sudo apt-get install -y iperf3 perftest")
            }
            .font(.callout)
        }
    }

    private func progress(_ activity: NetworkActivity) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TimelineView(.periodic(from: activity.started, by: 0.25)) { timeline in
                let elapsed = timeline.date.timeIntervalSince(activity.started)
                ProgressView(value: min(elapsed / (activity.expected ?? 1), 1)) {
                    Text("Testing \(config.kind.shortTitle) for \(duration) s…")
                        .font(.callout)
                }
            }
            if kind == .tcp {
                if controller.liveIntervals.isEmpty {
                    Text(streamsLive ? "Waiting for the first interval…"
                         : "This iperf3 can't stream results (needs 3.17+); the interval chart appears when the run ends. Watch Live Throughput meanwhile.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    QSFPIperfIntervalChart(intervals: controller.liveIntervals, duration: Double(duration),
                                       forward: forwardLabel, reverse: "\(ends.b.name) → \(ends.a.name)")
                }
            } else {
                Text("ib_write_bw reports when the run ends; watch Live Throughput meanwhile.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var streamsLive: Bool { controller.reports[ends.a.id]?.tools.iperf3JSONStream == true }

    private var forwardLabel: String {
        direction == .reverse ? "\(ends.b.name) → \(ends.a.name)" : "\(ends.a.name) → \(ends.b.name)"
    }
}

/// A finished test: gauge against line rate, key numbers and the interval chart.
struct QSFPSpeedResultView: View {
    let record: SpeedTestRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 22) {
                RingGauge(fraction: record.lineRateFraction, color: Palette.qsfp,
                          label: "Gb/s", value: String(format: "%.1f", record.bitsPerSecond / 1e9), size: 112)
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.directionLabel).font(.headline)
                        Text("\(record.config.kind.title) · \(parallelText) · \(record.config.duration) s · \(record.date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    stats
                }
            }
            if let tcp = record.tcp, !tcp.intervals.isEmpty {
                QSFPIperfIntervalChart(intervals: tcp.intervals, duration: Double(record.config.duration),
                                   forward: forwardLabel, reverse: "\(record.bName) → \(record.aName)")
            }
        }
    }

    private var parallelText: String {
        "\(record.config.parallel) \(record.config.kind == .tcp ? "stream" : "QP")\(record.config.parallel == 1 ? "" : "s")"
    }

    private var forwardLabel: String {
        record.config.direction == .reverse ? "\(record.bName) → \(record.aName)" : "\(record.aName) → \(record.bName)"
    }

    private func gbps(_ bitsPerSecond: Double?) -> String {
        bitsPerSecond.map { String(format: "%.1f Gb/s", $0 / 1e9) } ?? "—"
    }

    @ViewBuilder
    private var stats: some View {
        let lineRate = record.linkSpeedMbps.map { "of \(Format.linkSpeed($0))\(record.config.direction == .bidirectional ? " × 2" : "")" }
        Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 8) {
            if let tcp = record.tcp {
                GridRow {
                    StatValue(label: "Line rate " + (lineRate ?? ""), value: Format.percent(record.lineRateFraction),
                              tint: Palette.qsfp)
                    StatValue(label: record.config.direction == .bidirectional ? "\(forwardLabel) received" : "Received",
                              value: gbps(tcp.receivedBitsPerSecond))
                    StatValue(label: "Sent", value: gbps(tcp.sentBitsPerSecond))
                }
                GridRow {
                    if let reverse = tcp.reverseReceivedBitsPerSecond {
                        StatValue(label: "\(record.bName) → \(record.aName) received", value: gbps(reverse))
                    }
                    StatValue(label: "Retransmits",
                              value: tcp.retransmits.map { String($0 + (tcp.reverseRetransmits ?? 0)) } ?? "—",
                              tint: (tcp.retransmits ?? 0) > 0 ? .orange : .primary)
                    StatValue(label: "CPU local / remote",
                              value: "\(tcp.hostCPUPercent.map { String(format: "%.0f%%", $0) } ?? "—") / \(tcp.remoteCPUPercent.map { String(format: "%.0f%%", $0) } ?? "—")")
                }
            } else if let rdma = record.rdma {
                GridRow {
                    StatValue(label: "Line rate " + (lineRate ?? ""), value: Format.percent(record.lineRateFraction),
                              tint: Palette.qsfp)
                    StatValue(label: "Average", value: String(format: "%.2f Gb/s", rdma.averageGbps))
                    StatValue(label: "Message rate", value: rdma.messageRateMpps.map { String(format: "%.3f Mpps", $0) } ?? "—")
                }
                GridRow {
                    StatValue(label: "Message size", value: Format.bytes(Double(rdma.messageBytes), decimals: 0))
                    StatValue(label: "RoCE MTU", value: rdma.mtu?.replacingOccurrences(of: "[B]", with: " B") ?? "—")
                    StatValue(label: "Device", value: [rdma.device, rdma.gidIndex.map { "GID \($0)" }].compactMap { $0 }.joined(separator: " · "))
                }
            }
        }
    }
}

/// Per-interval iperf3 throughput.
struct QSFPIperfIntervalChart: View {
    let intervals: [IperfInterval]
    let duration: Double
    let forward: String
    let reverse: String

    private struct Point: Identifiable {
        var time: Double
        var gbps: Double
        var series: String
        var id: String { "\(series)-\(time)" }
    }

    /// Bidirectional runs carry a second series; the labels are distinct then.
    private var hasReverse: Bool { intervals.contains { $0.reverseBitsPerSecond != nil } && forward != reverse }

    private var points: [Point] {
        let includeReverse = hasReverse
        return intervals.flatMap { interval -> [Point] in
            var result = [Point(time: interval.end, gbps: interval.bitsPerSecond / 1e9, series: forward)]
            if includeReverse, let reverseRate = interval.reverseBitsPerSecond {
                result.append(Point(time: interval.end, gbps: reverseRate / 1e9, series: reverse))
            }
            return result
        }
    }

    var body: some View {
        Chart(points) { point in
            AreaMark(x: .value("Seconds", point.time), y: .value("Gb/s", point.gbps), stacking: .unstacked)
                .foregroundStyle(by: .value("Direction", point.series))
                .opacity(0.18)
                .interpolationMethod(.monotone)
            LineMark(x: .value("Seconds", point.time), y: .value("Gb/s", point.gbps))
                .foregroundStyle(by: .value("Direction", point.series))
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
        }
        .chartForegroundStyleScale(domain: hasReverse ? [forward, reverse] : [forward],
                                   range: hasReverse ? [Palette.qsfp, Palette.cpu] : [Palette.qsfp])
        .chartXScale(domain: 0...max(duration, intervals.last?.end ?? 0))
        .chartXAxisLabel("seconds")
        .chartYAxisLabel("Gb/s")
        .chartLegend(hasReverse ? .visible : .hidden)
        .frame(height: 150)
        .animation(.smooth, value: intervals.count)
    }
}

/// Saved speed tests for the link's node pair.
struct QSFPSpeedHistoryCard: View {
    let ends: QSFPLinkEnds
    let controller: NetworkController

    private var entries: [QSFPSpeedHistoryEntry] {
        let key = SpeedTestRecord.pairKey(ends.a.id, ends.b.id)
        return controller.history.filter { $0.record.pairKey == key }
    }

    var body: some View {
        let entries = entries
        Card(title: "Results History", systemImage: "clock.arrow.circlepath", tint: .secondary,
             trailing: entries.isEmpty ? nil : "\(entries.count) run\(entries.count == 1 ? "" : "s")") {
            if entries.isEmpty {
                Text("Speed test results between \(ends.a.name) and \(ends.b.name) are saved here.")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            } else {
                if entries.count > 1 { trend(entries) }
                VStack(spacing: 0) {
                    ForEach(entries.prefix(30)) { entry in
                        row(entry)
                        if entry.id != entries.prefix(30).last?.id { Divider() }
                    }
                }
            }
        }
    }

    private func trend(_ entries: [QSFPSpeedHistoryEntry]) -> some View {
        Chart(entries.prefix(100)) { entry in
            LineMark(x: .value("Date", entry.record.date), y: .value("Gb/s", entry.record.bitsPerSecond / 1e9))
                .foregroundStyle(by: .value("Test", entry.record.config.kind.shortTitle))
                .interpolationMethod(.monotone)
            PointMark(x: .value("Date", entry.record.date), y: .value("Gb/s", entry.record.bitsPerSecond / 1e9))
                .foregroundStyle(by: .value("Test", entry.record.config.kind.shortTitle))
        }
        .chartForegroundStyleScale(["TCP": Palette.qsfp, "RDMA": Palette.gpu])
        .chartYAxisLabel("Gb/s")
        .frame(height: 120)
    }

    private func row(_ entry: QSFPSpeedHistoryEntry) -> some View {
        let record = entry.record
        return HStack(spacing: 12) {
            Text(record.config.kind.shortTitle)
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background((record.config.kind == .tcp ? Palette.qsfp : Palette.gpu).opacity(0.18), in: Capsule())
                .frame(width: 48)
            VStack(alignment: .leading, spacing: 1) {
                Text(record.directionLabel).font(.callout)
                Text("\(record.config.parallel) \(record.config.kind == .tcp ? "streams" : "QPs") · \(record.config.duration) s · \(record.aInterface) ↔ \(record.bInterface)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            UsageBar(fraction: record.lineRateFraction ?? 0, color: Palette.qsfp, height: 6)
                .frame(width: 80)
            Text(String(format: "%.1f Gb/s", record.bitsPerSecond / 1e9))
                .font(.callout.monospacedDigit().weight(.medium))
                .frame(width: 86, alignment: .trailing)
            Text(record.date.formatted(.relative(presentation: .named)))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .trailing)
            Button {
                controller.deleteHistory(entry.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete this result")
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { controller.show(record, for: ends.link.id) }
        .contextMenu {
            Button("Show Details") { controller.show(record, for: ends.link.id) }
            Button("Delete", role: .destructive) { controller.deleteHistory(entry.id) }
        }
    }
}
