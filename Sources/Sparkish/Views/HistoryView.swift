import Charts
import SparkishCore
import SwiftUI

/// Stored metric history from SQLite, with retention controls.
struct HistoryView: View {
    @Environment(AppModel.self) private var model
    @State private var nodeID: UUID?
    @State private var metric: HistoryMetric = .gpuUtil
    @State private var range: HistoryRange = .hour
    @State private var points: [HistoryPoint] = []
    @State private var compare: [UUID: [HistoryPoint]] = [:]
    @State private var allNodes = false
    @State private var stats: StoreStatistics?
    @State private var confirmClear = false
    @State private var loading = false
    @State private var domain = Date().addingTimeInterval(-3600)...Date()
    @AppStorage(SettingsKey.retentionDays) private var retentionDays = 7

    var body: some View {
        Group {
            if model.nodes.isEmpty {
                NoNodesView()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        controls
                        Card(title: metric.title, systemImage: "chart.xyaxis.line", tint: .accentColor,
                             trailing: range.title) {
                            chart.frame(height: 320)
                        }
                        storageCard
                    }
                    .padding(20)
                }
            }
        }
        .navigationTitle("History")
        .task(id: QueryKey(node: nodeID, metric: metric, range: range, all: allNodes)) { await reload() }
        .task { await loadStats() }
        .confirmationDialog("Delete all stored metric history?", isPresented: $confirmClear) {
            Button("Delete History", role: .destructive) { clear() }
        } message: {
            Text("Live charts and saved benchmark results are kept.")
        }
    }

    private struct QueryKey: Equatable {
        var node: UUID?
        var metric: HistoryMetric
        var range: HistoryRange
        var all: Bool
    }

    private var controls: some View {
        HStack(spacing: 16) {
            NodePicker(selection: $nodeID).frame(maxWidth: 240).disabled(allNodes)
            Toggle("All Sparks", isOn: $allNodes).toggleStyle(.switch)
            Picker("Metric", selection: $metric) {
                ForEach(HistoryMetric.allCases) { Text($0.title).tag($0) }
            }
            .frame(maxWidth: 260)
            Picker("Range", selection: $range) {
                ForEach(HistoryRange.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 320)
            if loading { ProgressView().controlSize(.small) }
        }
    }

    @ViewBuilder
    private var chart: some View {
        if allNodes {
            let nodes = model.nodes.filter { compare[$0.id]?.isEmpty == false }
            if nodes.isEmpty {
                emptyChart
            } else {
                Chart {
                    ForEach(nodes) { node in
                        ForEach(compare[node.id] ?? []) { p in
                            LineMark(x: .value("Time", p.time), y: .value(metric.title, p.average))
                                .foregroundStyle(by: .value("Spark", node.name))
                                .interpolationMethod(.monotone)
                        }
                    }
                }
                .chartYAxis { yAxis }
                .chartXScale(domain: domain)
            }
        } else if points.isEmpty {
            emptyChart
        } else {
            Chart(points) { p in
                AreaMark(x: .value("Time", p.time), yStart: .value("Min", p.minimum), yEnd: .value("Max", p.maximum))
                    .foregroundStyle(Color.accentColor.opacity(0.18))
                    .interpolationMethod(.monotone)
                LineMark(x: .value("Time", p.time), y: .value(metric.title, p.average))
                    .foregroundStyle(Color.accentColor)
                    .interpolationMethod(.monotone)
            }
            .chartYAxis { yAxis }
            .chartXScale(domain: domain)
        }
    }

    private var emptyChart: some View {
        ContentUnavailableView("No data in this range", systemImage: "chart.line.downtrend.xyaxis",
                               description: Text("History is recorded while Sparkish is connected."))
    }

    private var yAxis: some AxisContent {
        AxisMarks { value in
            AxisGridLine()
            AxisValueLabel {
                if let v = value.as(Double.self) { Text(format(v)) }
            }
        }
    }

    private var storageCard: some View {
        Card(title: "Storage", systemImage: "externaldrive", tint: Palette.disk) {
            HStack(spacing: 24) {
                StatValue(label: "Samples", value: stats.map { $0.sampleCount.formatted() } ?? "—")
                StatValue(label: "Database size", value: stats.map { Format.bytes(Double($0.fileSizeBytes)) } ?? "—")
                StatValue(label: "Oldest sample", value: stats?.oldestSample.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "—")
                Spacer()
                Stepper("Keep \(retentionDays) days", value: $retentionDays, in: 1...365)
                    .fixedSize()
                Button("Clear History…", role: .destructive) { confirmClear = true }
            }
        }
    }

    private func format(_ v: Double) -> String {
        switch metric {
        case .cpu, .gpuUtil: Format.percent(v)
        case .memUsed: Format.bytes(v, decimals: 0)
        case .gpuTemp, .cpuTemp: Format.celsius(v)
        case .gpuPower: Format.watts(v)
        case .gpuClock: Format.mhz(v)
        case .netRx, .netTx, .qsfpRx, .qsfpTx: Format.bitRate(v)
        case .diskRead, .diskWrite: Format.byteRate(v)
        }
    }

    private func reload() async {
        let end = Date(), start = end.addingTimeInterval(-range.seconds)
        domain = start...end
        loading = true
        defer { loading = false }
        do {
            if allNodes {
                var result: [UUID: [HistoryPoint]] = [:]
                for node in model.nodes {
                    result[node.id] = try await model.store.history(node: node.id, metric: metric, from: start, to: end)
                }
                compare = result
            } else if let nodeID {
                points = try await model.store.history(node: nodeID, metric: metric, from: start, to: end)
            } else {
                points = []
            }
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    private func loadStats() async {
        stats = try? await model.store.statistics()
    }

    private func clear() {
        Task {
            do {
                try await model.store.clearHistory()
                await reload()
                await loadStats()
            } catch {
                model.errorMessage = error.localizedDescription
            }
        }
    }
}

enum HistoryRange: String, CaseIterable, Identifiable {
    case fifteen, hour, sixHours, day, week, month

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fifteen: "15m"
        case .hour: "1h"
        case .sixHours: "6h"
        case .day: "24h"
        case .week: "7d"
        case .month: "30d"
        }
    }

    var seconds: TimeInterval {
        switch self {
        case .fifteen: 900
        case .hour: 3600
        case .sixHours: 21600
        case .day: 86400
        case .week: 604_800
        case .month: 2_592_000
        }
    }
}
