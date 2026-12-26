import SwiftUI

/// Metric colours, shared by every chart so a metric reads the same everywhere.
enum Palette {
    static let cpu = Color(red: 0.25, green: 0.55, blue: 1.0)
    static let gpu = Color(red: 0.46, green: 0.73, blue: 0.0)      // NVIDIA green
    static let memory = Color(red: 0.62, green: 0.40, blue: 0.95)
    static let temperature = Color(red: 1.0, green: 0.55, blue: 0.15)
    static let power = Color(red: 0.98, green: 0.78, blue: 0.10)
    static let networkRx = Color(red: 0.10, green: 0.75, blue: 0.80)
    static let networkTx = Color(red: 0.95, green: 0.35, blue: 0.55)
    static let qsfp = Color(red: 0.95, green: 0.30, blue: 0.75)
    static let disk = Color(red: 0.45, green: 0.60, blue: 0.75)

    /// Distinct colours for per-node series in fleet charts.
    static let series: [Color] = [
        Color(red: 0.46, green: 0.73, blue: 0.0), Color(red: 0.25, green: 0.55, blue: 1.0),
        Color(red: 1.0, green: 0.55, blue: 0.15), Color(red: 0.62, green: 0.40, blue: 0.95),
        Color(red: 0.10, green: 0.75, blue: 0.80), Color(red: 0.95, green: 0.35, blue: 0.55),
        Color(red: 0.98, green: 0.78, blue: 0.10), Color(red: 0.55, green: 0.55, blue: 0.60),
    ]

    static func series(_ index: Int) -> Color { series[index % series.count] }

    /// Green → yellow → red as `fraction` rises.
    static func load(_ fraction: Double) -> Color {
        let f = min(max(fraction, 0), 1)
        if f < 0.6 { return gpu }
        if f < 0.85 { return power }
        return Color(red: 0.95, green: 0.27, blue: 0.23)
    }
}

extension View {
    /// The shared card look, with a whisper of the metric's colour at the top.
    func cardSurface(tint: Color = .clear) -> some View {
        modifier(CardSurface(tint: tint))
    }
}

private struct CardSurface: ViewModifier {
    var tint: Color
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let dark = colorScheme == .dark
        content
            .background {
                shape.fill(.background.secondary)
                    .overlay(shape.fill(LinearGradient(colors: [tint.opacity(dark ? 0.09 : 0.05), .clear],
                                                       startPoint: .top, endPoint: .center)))
                    .shadow(color: .black.opacity(dark ? 0.25 : 0.06), radius: 5, y: 2)
            }
            // A plain colour on purpose: a gradient stroke gets repainted on the CPU while content animates.
            .overlay { shape.strokeBorder(.primary.opacity(dark ? 0.12 : 0.08)) }
    }
}

/// Rounded card container used across dashboards.
struct Card<Content: View>: View {
    var title: String
    var systemImage: String
    var tint: Color = .accentColor
    var trailing: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .foregroundStyle(tint)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            content
        }
        .padding(14)
        .cardSurface(tint: tint)
    }
}

/// Big number with a caption.
struct StatValue: View {
    var label: String
    var value: String
    var tint: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 20, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(tint)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
    }
}

/// Status dot for a node.
struct StatusDot: View {
    var status: NodeMonitor.Status

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .overlay {
                if status == .connecting {
                    Circle().stroke(color.opacity(0.5), lineWidth: 2).scaleEffect(1.8)
                        .phaseAnimator([0.3, 1.0]) { view, phase in view.opacity(phase) }
                }
            }
            .help(help)
    }

    private var color: Color {
        switch status {
        case .online: .green
        case .connecting: .yellow
        case .offline: .red
        case .idle: .gray
        }
    }

    private var help: String {
        switch status {
        case .online: "Online"
        case .connecting: "Connecting…"
        case let .offline(message): "Offline: \(message)"
        case .idle: "Idle"
        }
    }
}
