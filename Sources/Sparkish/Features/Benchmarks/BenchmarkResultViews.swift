import Charts
import SparkishCore
import SwiftUI

private let chartColumns = [GridItem(.adaptive(minimum: 400), spacing: 16)]

/// Any saved or live result.
struct BenchmarkResultView: View {
    let result: BenchmarkResult

    var body: some View {
        switch result {
        case let .speed(run): SpeedResultView(run: run)
        case let .quality(run): QualityResultView(run: run)
        case let .fleet(run): FleetResultView(run: run)
        }
    }
}

/// Empty chart placeholder.
private struct NoChartData: View {
    var text = "No data yet"

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private func runCaption(model: String, node: String, date: Date) -> String {
    "\(model) · \(node) · \(date.formatted(date: .abbreviated, time: .shortened))"
}

// MARK: - Speed

struct SpeedResultView: View {
    let run: SpeedRun

    private var measured: [SpeedSizePoint] { run.sizes.filter { $0.error == nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Card(title: "Speed", systemImage: "speedometer", tint: Palette.gpu,
                 trailing: runCaption(model: run.model, node: run.nodeName, date: run.date)) {
                HStack(spacing: 28) {
                    StatValue(label: "Peak prefill", value: Format.tokensPerSecond(run.peakPrefillRate), tint: Palette.cpu)
                    StatValue(label: "Decode, 1 stream", value: Format.tokensPerSecond(run.headlineDecodeRate), tint: Palette.gpu)
                    StatValue(label: "Best total decode",
                              value: Format.tokensPerSecond(run.concurrency.compactMap(\.totalRate).max()), tint: Palette.memory)
                    StatValue(label: "TTFT at \(measured.first.map { SpeedBenchmark.tokenLabel($0.targetTokens) } ?? "—")",
                              value: Format.milliseconds(measured.first?.ttft))
                    if run.duration > 0 { StatValue(label: "Duration", value: Format.duration(run.duration)) }
                    Spacer(minLength: 0)
                }
                Text(settingsSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            LazyVGrid(columns: chartColumns, spacing: 16) {
                Card(title: "Prefill Throughput", systemImage: "arrow.down.to.line", tint: Palette.cpu, trailing: "tok/s") {
                    chart(measured.isEmpty) {
                        Chart(measured) { point in
                            if let rate = point.prefillRate {
                                BarMark(x: .value("Context", SpeedBenchmark.tokenLabel(point.targetTokens)),
                                        y: .value("Prefill tok/s", rate))
                                    .foregroundStyle(Palette.cpu.gradient)
                                    .annotation(position: .top) {
                                        Text(String(format: "%.0f", rate)).font(.caption2).foregroundStyle(.secondary)
                                    }
                            }
                        }
                    }
                }
                Card(title: "Time to First Token", systemImage: "timer", tint: Palette.temperature, trailing: "seconds") {
                    chart(measured.isEmpty) {
                        Chart(measured) { point in
                            if let ttft = point.ttft {
                                LineMark(x: .value("Context", SpeedBenchmark.tokenLabel(point.targetTokens)),
                                         y: .value("TTFT (s)", ttft))
                                    .foregroundStyle(Palette.temperature)
                                PointMark(x: .value("Context", SpeedBenchmark.tokenLabel(point.targetTokens)),
                                          y: .value("TTFT (s)", ttft))
                                    .foregroundStyle(Palette.temperature)
                                    .annotation(position: .top) {
                                        Text(Format.milliseconds(ttft)).font(.caption2).foregroundStyle(.secondary)
                                    }
                            }
                        }
                    }
                }
                Card(title: "Decode vs Context", systemImage: "text.word.spacing", tint: Palette.gpu, trailing: "tok/s, 1 stream") {
                    chart(measured.allSatisfy { $0.decodeRate == nil }) {
                        Chart(measured) { point in
                            if let rate = point.decodeRate {
                                LineMark(x: .value("Context", SpeedBenchmark.tokenLabel(point.targetTokens)),
                                         y: .value("Decode tok/s", rate))
                                    .foregroundStyle(Palette.gpu)
                                PointMark(x: .value("Context", SpeedBenchmark.tokenLabel(point.targetTokens)),
                                          y: .value("Decode tok/s", rate))
                                    .foregroundStyle(Palette.gpu)
                                    .annotation(position: .top) {
                                        Text(String(format: "%.1f", rate)).font(.caption2).foregroundStyle(.secondary)
                                    }
                            }
                        }
                    }
                }
                Card(title: "Decode Concurrency", systemImage: "square.stack.3d.up", tint: Palette.memory, trailing: "tok/s") {
                    chart(run.concurrency.allSatisfy { $0.totalRate == nil }) {
                        ConcurrencyChart(points: run.concurrency)
                    }
                }
            }
            SpeedTables(run: run)
        }
    }

    private var settingsSummary: String {
        let s = run.settings
        var parts = ["max_tokens \(s.maxTokens)", String(format: "temperature %.2g", s.temperature), s.thinking.title]
        if s.ignoreEOS { parts.append("ignore EOS") }
        if let context = run.maxContext { parts.append("model context \(Format.tokens(context))") }
        return parts.joined(separator: " · ")
    }

    private func chart(_ empty: Bool, @ViewBuilder content: () -> some View) -> some View {
        Group {
            if empty { NoChartData() } else { content() }
        }
        .frame(height: 220)
    }
}

/// Grouped total vs per-stream decode bars by concurrency.
struct ConcurrencyChart: View {
    let points: [ConcurrencyPoint]

    var body: some View {
        Chart {
            ForEach(points) { point in
                if let total = point.totalRate {
                    BarMark(x: .value("Streams", "\(point.streams)×"), y: .value("tok/s", total))
                        .foregroundStyle(by: .value("Measure", "Total"))
                        .position(by: .value("Measure", "Total"))
                        .annotation(position: .top) {
                            Text(String(format: "%.0f", total)).font(.caption2).foregroundStyle(.secondary)
                        }
                }
                if let perStream = point.perStreamRate {
                    BarMark(x: .value("Streams", "\(point.streams)×"), y: .value("tok/s", perStream))
                        .foregroundStyle(by: .value("Measure", "Per stream"))
                        .position(by: .value("Measure", "Per stream"))
                }
            }
        }
        .chartForegroundStyleScale(["Total": Palette.memory, "Per stream": Palette.gpu])
        .chartLegend(position: .bottom)
    }
}

private struct SpeedTables: View {
    let run: SpeedRun

    var body: some View {
        Card(title: "Measurements", systemImage: "tablecells", tint: .secondary) {
            Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 6) {
                GridRow {
                    header("Context").gridColumnAlignment(.leading)
                    header("Prompt")
                    header("Cached")
                    header("TTFT")
                    header("Prefill")
                    header("Decode")
                    header("Generated")
                }
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(run.sizes) { point in
                    GridRow {
                        Text(SpeedBenchmark.tokenLabel(point.targetTokens)).fontWeight(.medium)
                        if let error = point.error {
                            Text(error)
                                .foregroundStyle(.red)
                                .gridCellColumns(6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .lineLimit(2)
                                .help(error)
                        } else {
                            Text(point.promptTokens.map { "\($0)\(point.promptTokensEstimated ? "≈" : "")" } ?? "—")
                            Text(point.cachedTokens.map(String.init) ?? "—")
                            Text(Format.milliseconds(point.ttft))
                            Text(Format.tokensPerSecond(point.prefillRate))
                            Text(Format.tokensPerSecond(point.decodeRate))
                            Text(point.completionTokens.map(String.init) ?? "—")
                        }
                    }
                }
            }
            .font(.callout.monospacedDigit())
            if !run.concurrency.isEmpty {
                Divider()
                Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow {
                        header("Streams").gridColumnAlignment(.leading)
                        header("Total")
                        header("Per stream")
                        header("Slowest")
                        header("Wall throughput")
                        header("Mean TTFT")
                        header("Failed")
                    }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    ForEach(run.concurrency) { point in
                        GridRow {
                            Text("\(point.streams)×").fontWeight(.medium)
                            Text(Format.tokensPerSecond(point.totalRate))
                            Text(Format.tokensPerSecond(point.perStreamRate))
                            Text(Format.tokensPerSecond(point.minPerStreamRate))
                            Text(Format.tokensPerSecond(point.wallThroughput))
                            Text(Format.milliseconds(point.meanTTFT))
                            Text(point.failedStreams == 0 ? "—" : "\(point.failedStreams)")
                                .foregroundStyle(point.failedStreams == 0 ? Color.secondary : .red)
                                .help(point.error ?? "")
                        }
                    }
                }
                .font(.callout.monospacedDigit())
            }
        }
    }

    private func header(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    }
}

/// Two (or more) speed runs side by side.
struct SpeedCompareView: View {
    let runs: [SpeedRun]

    private func label(_ index: Int) -> String {
        let run = runs[index]
        return "\(["A", "B", "C", "D"][min(index, 3)]): \(run.model) · \(run.nodeName) · \(run.date.formatted(date: .numeric, time: .shortened))"
    }

    private struct Row: Identifiable {
        var id: String { "\(run)-\(x)" }
        var run: String
        var x: String
        var value: Double
    }

    private func sizeRows(_ value: (SpeedSizePoint) -> Double?) -> [Row] {
        runs.indices.flatMap { index in
            runs[index].sizes.compactMap { point in
                value(point).map { Row(run: label(index), x: SpeedBenchmark.tokenLabel(point.targetTokens), value: $0) }
            }
        }
    }

    private func concurrencyRows(_ value: (ConcurrencyPoint) -> Double?) -> [Row] {
        runs.indices.flatMap { index in
            runs[index].concurrency.compactMap { point in
                value(point).map { Row(run: label(index), x: "\(point.streams)×", value: $0) }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Card(title: "Comparison", systemImage: "rectangle.split.2x1", tint: .accentColor) {
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 6) {
                    GridRow {
                        Text("")
                        Text("Peak prefill").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text("Decode, 1 stream").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text("Best total").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    ForEach(runs.indices, id: \.self) { index in
                        GridRow {
                            HStack(spacing: 6) {
                                Circle().fill(Palette.series(index)).frame(width: 8, height: 8)
                                Text(label(index)).lineLimit(1)
                            }
                            Text(Format.tokensPerSecond(runs[index].peakPrefillRate))
                            Text(Format.tokensPerSecond(runs[index].headlineDecodeRate))
                            Text(Format.tokensPerSecond(runs[index].concurrency.compactMap(\.totalRate).max()))
                        }
                        .font(.callout.monospacedDigit())
                    }
                }
            }
            LazyVGrid(columns: chartColumns, spacing: 16) {
                compareCard("Prefill Throughput", "arrow.down.to.line", unit: "tok/s", rows: sizeRows(\.prefillRate), x: "Context")
                compareCard("Time to First Token", "timer", unit: "seconds", rows: sizeRows(\.ttft), x: "Context")
                compareCard("Decode vs Context", "text.word.spacing", unit: "tok/s", rows: sizeRows(\.decodeRate), x: "Context")
                compareCard("Total Decode by Concurrency", "square.stack.3d.up", unit: "tok/s",
                            rows: concurrencyRows(\.totalRate), x: "Streams", bars: true)
                compareCard("Per-Stream Decode by Concurrency", "line.3.horizontal", unit: "tok/s",
                            rows: concurrencyRows(\.perStreamRate), x: "Streams", bars: true)
            }
        }
    }

    private func compareCard(_ title: String, _ icon: String, unit: String, rows: [Row], x: String, bars: Bool = false) -> some View {
        Card(title: title, systemImage: icon, tint: .accentColor, trailing: unit) {
            Group {
                if rows.isEmpty {
                    NoChartData()
                } else {
                    Chart(rows) { row in
                        if bars {
                            BarMark(x: .value(x, row.x), y: .value(unit, row.value))
                                .foregroundStyle(by: .value("Run", row.run))
                                .position(by: .value("Run", row.run))
                        } else {
                            LineMark(x: .value(x, row.x), y: .value(unit, row.value))
                                .foregroundStyle(by: .value("Run", row.run))
                            PointMark(x: .value(x, row.x), y: .value(unit, row.value))
                                .foregroundStyle(by: .value("Run", row.run))
                        }
                    }
                    .chartForegroundStyleScale(domain: runs.indices.map(label), range: runs.indices.map(Palette.series))
                    .chartLegend(.hidden)
                }
            }
            .frame(height: 220)
        }
    }
}

// MARK: - Quality

struct QualityResultView: View {
    let run: QualityRun
    @State private var filter: ItemFilter = .all
    @State private var expanded: Set<Int> = []

    enum ItemFilter: String, CaseIterable, Identifiable {
        case all = "All", incorrect = "Incorrect", correct = "Correct", errors = "Errors"
        var id: String { rawValue }

        func includes(_ item: QualityItem) -> Bool {
            switch self {
            case .all: true
            case .incorrect: !item.correct
            case .correct: item.correct
            case .errors: item.error != nil
            }
        }
    }

    var body: some View {
        let categories = run.categories
        VStack(alignment: .leading, spacing: 16) {
            Card(title: run.settings.dataset.title, systemImage: "checkmark.seal", tint: Palette.gpu,
                 trailing: runCaption(model: run.model, node: run.nodeName, date: run.date)) {
                HStack(spacing: 28) {
                    RingGauge(fraction: run.items.isEmpty ? nil : run.accuracy, color: Palette.load(1 - run.accuracy),
                              label: "accuracy", value: Format.percent(run.items.isEmpty ? nil : run.accuracy, decimals: 1))
                    Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 10) {
                        GridRow {
                            StatValue(label: "Correct", value: "\(run.correctCount) / \(run.items.count)", tint: Palette.gpu)
                            StatValue(label: "Unanswered",
                                      value: "\(run.items.filter { $0.got == nil }.count)")
                            StatValue(label: "Errors", value: "\(run.items.filter { $0.error != nil }.count)",
                                      tint: run.items.contains { $0.error != nil } ? .red : .primary)
                        }
                        GridRow {
                            StatValue(label: "Generated", value: "\(run.completionTokens) tok")
                            StatValue(label: "Duration", value: run.duration > 0 ? Format.duration(run.duration) : "—")
                            StatValue(label: "Sample", value: "\(run.settings.sampleCount) × \(run.settings.concurrency) parallel")
                        }
                    }
                    Spacer(minLength: 0)
                }
                Text("max_tokens \(run.settings.maxTokens) · temperature \(String(format: "%.2g", run.settings.temperature)) · \(run.settings.thinking.title) · fixed-seed sample")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !categories.isEmpty {
                Card(title: "Accuracy by Category", systemImage: "chart.bar.xaxis", tint: Palette.memory) {
                    Chart(categories.sorted { $0.accuracy > $1.accuracy }) { score in
                        BarMark(x: .value("Accuracy", score.accuracy), y: .value("Category", score.category.capitalized))
                            .foregroundStyle(Palette.memory.gradient)
                            .annotation(position: .trailing) {
                                Text("\(Format.percent(score.accuracy)) (\(score.correct)/\(score.total))")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                    }
                    .chartXScale(domain: 0...1)
                    .chartXAxis {
                        AxisMarks(values: [0, 0.25, 0.5, 0.75, 1]) { value in
                            AxisGridLine()
                            AxisValueLabel { Text(Format.percent(value.as(Double.self))) }
                        }
                    }
                    .frame(height: CGFloat(max(categories.count, 2)) * 26 + 30)
                }
            }
            Card(title: "Questions", systemImage: "list.bullet.rectangle", tint: .secondary) {
                Picker("Show", selection: $filter) {
                    ForEach(ItemFilter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 360)
                let items = run.items.filter(filter.includes)
                if items.isEmpty {
                    NoChartData(text: "No questions").frame(height: 60)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(items) { item in
                            QualityItemRow(item: item, isExpanded: Binding(
                                get: { expanded.contains(item.index) },
                                set: { if $0 { expanded.insert(item.index) } else { expanded.remove(item.index) } }
                            ))
                            Divider()
                        }
                    }
                }
            }
        }
    }
}

private struct QualityItemRow: View {
    let item: QualityItem
    @Binding var isExpanded: Bool

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                Text(item.question)
                    .font(.callout)
                    .textSelection(.enabled)
                if let error = item.error {
                    Text(error).font(.callout).foregroundStyle(.red)
                }
                if !item.reply.isEmpty {
                    Text(item.reply)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                HStack(spacing: 12) {
                    if let tokens = item.completionTokens { Text("\(tokens) tokens") }
                    if let reason = item.finishReason { Text("finish: \(reason)") }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.error != nil ? "exclamationmark.triangle.fill"
                      : item.correct ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(item.error != nil ? .orange : item.correct ? .green : .red)
                Text("#\(item.index)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 52, alignment: .leading)
                Text(item.question.replacingOccurrences(of: "\n", with: " "))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let category = item.category {
                    Text(category.capitalized)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text("expected \(item.expected)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text("got \(item.got ?? "—")")
                    .font(.callout.monospacedDigit().weight(.medium))
                    .foregroundStyle(item.correct ? .green : .primary)
                    .frame(minWidth: 70, alignment: .leading)
            }
            .padding(.vertical, 4)
        }
    }
}

// MARK: - Fleet

struct FleetResultView: View {
    let run: FleetRun

    private var decoded: [FleetNodeResult] { run.nodes.filter { $0.decode?.totalRate != nil } }
    private var prefilled: [FleetNodeResult] { run.nodes.filter { $0.prefill?.prefillRate != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Card(title: "Fleet", systemImage: "square.grid.3x3.fill", tint: Palette.gpu,
                 trailing: run.date.formatted(date: .abbreviated, time: .shortened)) {
                HStack(spacing: 28) {
                    StatValue(label: "Aggregate decode", value: Format.tokensPerSecond(decoded.isEmpty ? nil : run.aggregateDecodeRate),
                              tint: Palette.gpu)
                    if run.settings.prefillSize != nil {
                        StatValue(label: "Aggregate prefill", value: Format.tokensPerSecond(run.aggregatePrefillRate), tint: Palette.cpu)
                    }
                    StatValue(label: "Sparks", value: "\(decoded.count) / \(run.nodes.count)")
                    StatValue(label: "Streams per Spark", value: "\(run.settings.streamsPerNode)")
                    if run.duration > 0 { StatValue(label: "Duration", value: Format.duration(run.duration)) }
                    Spacer(minLength: 0)
                }
                Text("max_tokens \(run.settings.maxTokens) · \(run.settings.thinking.title)"
                    + (run.settings.prefillSize.map { " · prefill at \(Format.tokens($0))" } ?? ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            LazyVGrid(columns: chartColumns, spacing: 16) {
                Card(title: "Decode per Spark", systemImage: "chart.bar.fill", tint: Palette.gpu, trailing: "tok/s") {
                    Group {
                        if decoded.isEmpty {
                            NoChartData()
                        } else {
                            Chart(decoded) { node in
                                BarMark(x: .value("Spark", node.nodeName), y: .value("tok/s", node.decode?.totalRate ?? 0))
                                    .foregroundStyle(color(node).gradient)
                                    .annotation(position: .top) {
                                        Text(Format.tokensPerSecond(node.decode?.totalRate)).font(.caption2).foregroundStyle(.secondary)
                                    }
                            }
                        }
                    }
                    .frame(height: 220)
                }
                if run.settings.prefillSize != nil {
                    Card(title: "Prefill per Spark", systemImage: "arrow.down.to.line", tint: Palette.cpu, trailing: "tok/s") {
                        Group {
                            if prefilled.isEmpty {
                                NoChartData()
                            } else {
                                Chart(prefilled) { node in
                                    BarMark(x: .value("Spark", node.nodeName), y: .value("tok/s", node.prefill?.prefillRate ?? 0))
                                        .foregroundStyle(color(node).gradient)
                                        .annotation(position: .top) {
                                            Text(Format.tokensPerSecond(node.prefill?.prefillRate)).font(.caption2).foregroundStyle(.secondary)
                                        }
                                }
                            }
                        }
                        .frame(height: 220)
                    }
                }
            }
            Card(title: "Sparks", systemImage: "tablecells", tint: .secondary) {
                Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow {
                        header("Spark").gridColumnAlignment(.leading)
                        header("Model").gridColumnAlignment(.leading)
                        header("Decode total")
                        header("Per stream")
                        header("TTFT")
                        header("Prefill")
                    }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    ForEach(run.nodes) { node in
                        GridRow {
                            HStack(spacing: 6) {
                                Circle().fill(color(node)).frame(width: 8, height: 8)
                                Text(node.nodeName).fontWeight(.medium)
                            }
                            if let error = node.error {
                                Text(error)
                                    .foregroundStyle(.red)
                                    .lineLimit(2)
                                    .gridCellColumns(5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .help(error)
                            } else {
                                Text(node.model ?? "—").lineLimit(1).frame(maxWidth: 260, alignment: .leading)
                                Text(Format.tokensPerSecond(node.decode?.totalRate))
                                Text(Format.tokensPerSecond(node.decode?.perStreamRate))
                                Text(Format.milliseconds(node.decode?.meanTTFT))
                                Text(node.prefill?.error != nil ? "failed" : Format.tokensPerSecond(node.prefill?.prefillRate))
                                    .help(node.prefill?.error ?? "")
                            }
                        }
                    }
                }
                .font(.callout.monospacedDigit())
            }
        }
    }

    private func color(_ node: FleetNodeResult) -> Color {
        Palette.series(run.nodes.firstIndex { $0.nodeID == node.nodeID } ?? 0)
    }

    private func header(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    }
}
