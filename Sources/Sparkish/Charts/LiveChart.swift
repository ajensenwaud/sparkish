import SparkishCore
import SwiftUI

struct ChartPoint: Sendable {
    var time: Date
    var value: Double
}

struct ChartSeries: Identifiable {
    var id: String
    var color: Color
    var points: [ChartPoint]
    var fill: Bool = true
}

/// Real-time scrolling line chart, drawn by Metal. Hover to read values off the curve.
struct LiveChart: View {
    var series: [ChartSeries]
    /// Visible time span.
    var window: TimeInterval = 120
    /// Fixed upper bound (e.g. 1 for fractions). `nil` scales to the visible data.
    var maxValue: Double?
    /// Formats the top-of-scale label and hover values; `nil` hides both.
    var label: ((Double) -> String)?
    var lineWidth: CGFloat = 1.6
    var showsGrid = true
    @AppStorage(SettingsKey.pollInterval) private var interval = 1.0

    /// How far behind "now" the right edge sits. A curve segment is only final once the sample after it
    /// has arrived, so two intervals keep the visible line from wobbling.
    private var lag: TimeInterval { interval * 2.1 }

    var body: some View {
        let top = max(maxValue ?? niceCeiling(visiblePeak), .leastNormalMagnitude)
        ChartSurface(series: series, window: window, top: top, lag: lag, gap: max(interval * 5, 5), lineWidth: lineWidth)
            .background { if showsGrid { ChartGrid() } }
            .overlay(alignment: .topLeading) {
                if let label {
                    Text(label(top))
                        .font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.leading, 2)
                }
            }
            .overlay {
                if let label { ChartCursor(series: series, window: window, lag: lag, format: label) }
            }
    }

    private var visiblePeak: Double {
        let start = Date().addingTimeInterval(-window - lag)
        return series.flatMap(\.points).lazy.filter { $0.time >= start }.map(\.value).max() ?? 0
    }

    /// Rounds up to 1, 2, 2.5 or 5 × 10ⁿ so the scale doesn't jitter with every sample.
    private func niceCeiling(_ value: Double) -> Double {
        guard value > 0 else { return 1 }
        let exponent = floor(log10(value))
        let base = pow(10, exponent)
        for step in [1, 2, 2.5, 5, 10] where value <= step * base { return step * base }
        return 10 * base
    }
}

/// Quarter lines behind a chart.
private struct ChartGrid: View {
    var body: some View {
        Canvas { context, size in
            var grid = Path()
            for i in 1...3 {
                let y = size.height * CGFloat(i) / 4
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(grid, with: .color(.secondary.opacity(0.15)), style: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
        }
    }
}

/// Crosshair with the value of each series at the pointer. Keeps its own state so hovering
/// doesn't rebuild the chart.
private struct ChartCursor: View {
    var series: [ChartSeries]
    var window: TimeInterval
    var lag: TimeInterval
    var format: (Double) -> String
    @State private var x: CGFloat?

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width - ChartRenderer.inset, 1)
            Color.clear
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case let .active(point) = phase { x = min(max(point.x, 0), width) } else { x = nil }
                }
            if let x {
                TimelineView(.periodic(from: .now, by: 0.2)) { timeline in
                    let age = window * Double(1 - x / width)
                    let time = timeline.date.addingTimeInterval(-lag - age)
                    let onRight = x > geo.size.width / 2
                    ZStack(alignment: onRight ? .topTrailing : .topLeading) {
                        Rectangle().fill(.secondary.opacity(0.5)).frame(width: 1)
                        readout(at: time, age: age)
                            .fixedSize()
                            .offset(x: onRight ? -8 : 8)
                    }
                    .frame(width: 1, height: geo.size.height, alignment: onRight ? .topTrailing : .topLeading)
                    .offset(x: x)
                }
                .allowsHitTesting(false)
            }
        }
    }

    private func readout(at time: Date, age: TimeInterval) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(age < 1 ? "now" : "\(Format.duration(age)) ago").foregroundStyle(.secondary)
            ForEach(series) { s in
                if let value = value(of: s, at: time) {
                    HStack(spacing: 4) {
                        Circle().fill(s.color).frame(width: 6, height: 6)
                        Text(format(value))
                    }
                }
            }
        }
        .font(.system(size: 10, weight: .medium).monospacedDigit())
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    /// The real sample nearest `time`; nothing if the node was silent then.
    private func value(of series: ChartSeries, at time: Date) -> Double? {
        let nearest = series.points.min { abs($0.time.timeIntervalSince(time)) < abs($1.time.timeIntervalSince(time)) }
        guard let nearest, abs(nearest.time.timeIntervalSince(time)) < max(lag, 3) else { return nil }
        return nearest.value
    }
}

/// Animated ring gauge for a 0…1 value.
struct RingGauge: View {
    var fraction: Double?
    var color: Color
    var label: String
    var value: String
    var size: CGFloat = 86

    var body: some View {
        let lineWidth = max(size * 0.1, 5)
        ZStack {
            Circle()
                .inset(by: lineWidth / 2)
                .stroke(color.opacity(0.15), lineWidth: lineWidth)
            RingArc(fraction: min(max(fraction ?? 0, 0), 1), color: color, lineWidth: lineWidth)
            VStack(spacing: 0) {
                Text(value)
                    .font(.system(size: size * 0.2, weight: .semibold, design: .rounded).monospacedDigit())
                Text(label)
                    .font(.system(size: size * 0.11))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
    }
}

/// Horizontal usage bar.
struct UsageBar: View {
    var fraction: Double
    var color: Color
    var height: CGFloat = 8

    var body: some View {
        LayerBars(bars: [.init(fraction: fraction, color: color)], axis: .horizontal,
                  track: color.opacity(0.15), cornerRadius: height / 2)
            .frame(height: height)
    }
}

/// Per-core utilisation as a strip of vertical bars.
struct CoreBars: View {
    var cores: [Double]

    var body: some View {
        LayerBars(bars: cores.map { .init(fraction: $0, color: Palette.load($0)) }, axis: .vertical,
                  track: Palette.cpu.opacity(0.12), spacing: 3)
    }
}

extension Array where Element == MetricSample {
    /// Builds a chart series from a value extracted from each sample.
    func series(id: String, color: Color, fill: Bool = true, _ value: (MetricSample) -> Double?) -> ChartSeries {
        ChartSeries(id: id, color: color, points: compactMap { s in value(s).map { ChartPoint(time: s.timestamp, value: $0) } }, fill: fill)
    }
}
