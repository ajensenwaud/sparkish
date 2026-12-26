import SparkishCore
import SwiftUI

/// Model picker fed by `/v1/models`, with refresh and a clear unreachable-server state.
struct ModelPickerRow: View {
    @Environment(AppModel.self) private var model
    @Bindable var catalog: ModelCatalog
    let node: SparkNode?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Picker("Model", selection: $catalog.selection) {
                    if catalog.models.isEmpty {
                        Text(catalog.loading ? "Loading…" : "No models").tag(String?.none)
                    }
                    ForEach(catalog.models) { served in
                        Text(served.id).tag(String?.some(served.id))
                    }
                }
                .disabled(catalog.models.isEmpty)
                if catalog.loading {
                    ProgressView().controlSize(.small)
                } else {
                    Button { catalog.load(node) } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Reload the model list from the server")
                        .disabled(node == nil)
                }
            }
            if let context = catalog.selected?.maxContext {
                Text("Max context \(Format.tokens(context))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let error = catalog.error, let node {
                ServerErrorBanner(message: error, node: node) { catalog.load(node) }
            }
        }
    }
}

/// Explains why the model server can't be reached and offers retry / edit.
struct ServerErrorBanner: View {
    @Environment(AppModel.self) private var model
    let message: String
    let node: SparkNode
    var retry: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Text("Sparkish reaches the server through an SSH port forward to 127.0.0.1:\(node.llmPort) on \(node.name).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    if let retry { Button("Retry", action: retry) }
                    Button("Edit API Port…") { model.editingNode = node }
                }
                .controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Thinking mode picker (`chat_template_kwargs.enable_thinking`).
struct ThinkingPicker: View {
    @Binding var selection: ThinkingMode

    var body: some View {
        Picker("Thinking", selection: $selection) {
            ForEach(ThinkingMode.allCases) { Text($0.title).tag($0) }
        }
        .help("Sent as chat_template_kwargs.enable_thinking; “Server default” omits it")
    }
}

/// A row of button-style toggles for picking several values.
struct ChipSelector: View {
    let options: [Int]
    @Binding var selection: [Int]
    var label: (Int) -> String

    var body: some View {
        HStack(spacing: 6) {
            ForEach(options, id: \.self) { option in
                Toggle(label(option), isOn: Binding(
                    get: { selection.contains(option) },
                    set: { isOn in
                        if isOn { selection = (selection + [option]).sorted() } else { selection.removeAll { $0 == option } }
                    }
                ))
                .toggleStyle(.button)
                .controlSize(.small)
            }
        }
    }
}

/// Numeric field with a stepper.
struct NumberField: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField(title, value: $value, format: .number)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 70)
                    .onChange(of: value) { _, new in value = min(max(new, range.lowerBound), range.upperBound) }
                Stepper(title, value: $value, in: range, step: step).labelsHidden()
            }
        }
    }
}

/// Run / Cancel button pair.
struct RunButton: View {
    let session: BenchmarkSession
    let kind: BenchmarkKind
    let disabledReason: String?
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if session.running == kind {
                Button(role: .cancel) { session.cancel() } label: {
                    Label("Cancel", systemImage: "stop.fill")
                }
                .keyboardShortcut(.cancelAction)
            } else {
                Button(action: action) {
                    Label("Run \(kind.title) Benchmark", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(disabledReason != nil || session.isRunning)
            }
            if session.isRunning, session.running != kind {
                Text("A \(session.running!.title.lowercased()) benchmark is running.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if let disabledReason, !session.isRunning {
                Text(disabledReason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Live progress: step, progress bar, live tok/s, streamed text preview and log.
struct RunProgressCard: View {
    let session: BenchmarkSession

    var body: some View {
        Card(title: session.isRunning ? "Running" : "Last Run", systemImage: "waveform.path.ecg",
             tint: Palette.gpu, trailing: Format.percent(session.progress)) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if session.isRunning { ProgressView().controlSize(.small) }
                        Text(session.step)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                    }
                    ProgressView(value: session.progress)
                        .progressViewStyle(.linear)
                        .tint(Palette.gpu)
                }
                TimelineView(.periodic(from: .now, by: 0.25)) { context in
                    StatValue(label: "live generation", value: Format.tokensPerSecond(session.liveRate(at: context.date)),
                              tint: Palette.gpu)
                        .frame(width: 130, alignment: .trailing)
                }
            }
            if session.isRunning, session.lanes.contains(where: { !$0.isEmpty }) {
                PreviewLanes(lanes: session.lanes)
            }
            LogView(lines: session.log)
                .frame(height: 120)
        }
    }
}

/// Streaming reply preview; one pane per concurrent stream.
struct PreviewLanes: View {
    let lanes: [String]

    var body: some View {
        let visible = Array(lanes.prefix(8).enumerated())
        LazyVGrid(columns: [GridItem(.adaptive(minimum: visible.count == 1 ? 600 : 260), spacing: 8)], spacing: 8) {
            ForEach(visible, id: \.offset) { index, text in
                VStack(alignment: .leading, spacing: 4) {
                    if visible.count > 1 {
                        Text("Stream \(index + 1)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    AutoScrollingText(text: text)
                        .frame(height: visible.count == 1 ? 110 : 80)
                }
            }
        }
    }
}

/// Text pinned to its bottom while it grows.
struct AutoScrollingText: View {
    let text: String

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(text.isEmpty ? " " : text)
                    .font(.system(size: 11.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                Color.clear.frame(height: 1).id("end")
            }
            .padding(6)
            .background(.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.separator.opacity(0.5)))
            .onChange(of: text) { proxy.scrollTo("end", anchor: .bottom) }
        }
    }
}

/// Monospaced, auto-scrolling log.
struct LogView: View {
    let lines: [BenchmarkSession.LogLine]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(lines) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(line.date, format: .dateTime.hour().minute().second())
                                .foregroundStyle(.tertiary)
                            Text(line.text)
                                .foregroundStyle(line.text.hasPrefix("Error") ? .red : .primary)
                        }
                        .id(line.id)
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(8)
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.separator.opacity(0.5)))
            .onChange(of: lines.last?.id) { _, id in
                if let id { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
    }
}

extension Format {
    /// "32K tokens", "512 tokens".
    static func tokens(_ count: Int) -> String {
        "\(SpeedBenchmark.tokenLabel(count)) tokens"
    }
}
