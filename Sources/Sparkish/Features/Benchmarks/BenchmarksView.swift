import SparkishCore
import SwiftUI

/// Model benchmarking: speed, quality, fleet-wide decode, and saved results.
struct BenchmarksView: View {
    @Environment(AppModel.self) private var model
    @SceneStorage("benchmarks.tab") private var tab: Tab = .speed
    private let session = BenchmarkSession.shared

    enum Tab: String, CaseIterable, Identifiable {
        case speed = "Speed", quality = "Quality", fleet = "Fleet", history = "History"
        var id: String { rawValue }
    }

    var body: some View {
        Group {
            if model.nodes.isEmpty {
                NoNodesView()
            } else {
                switch tab {
                case .speed: SpeedBenchmarkTab(session: session)
                case .quality: QualityBenchmarkTab(session: session)
                case .fleet: FleetBenchmarkTab(session: session)
                case .history: BenchmarkHistoryTab(session: session)
                }
            }
        }
        .navigationTitle("Benchmarks")
        .navigationSubtitle(session.isRunning ? session.step : "")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $tab) {
                    ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 320)
            }
            if session.isRunning {
                ToolbarItem {
                    Button { session.cancel() } label: { Label("Cancel Benchmark", systemImage: "stop.fill") }
                        .help("Cancel the running benchmark")
                }
            }
        }
        .alert("Benchmark failed", isPresented: Binding(
            get: { session.error != nil },
            set: { if !$0 { session.clearError() } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(session.error ?? "")
        }
    }
}

/// Settings persisted in the store under `key`, loaded once and saved on every change.
private struct PersistedSettings<Value: Codable & Sendable & Equatable>: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var value: Value
    let key: String
    @State private var loaded = false

    func body(content: Content) -> some View {
        content
            .task {
                guard !loaded else { return }
                if let stored = await BenchmarkSettingsStore.load(Value.self, key: key, store: model.store) { value = stored }
                loaded = true
            }
            .onChange(of: value) { _, new in
                if loaded { BenchmarkSettingsStore.save(new, key: key, store: model.store) }
            }
    }
}

extension View {
    func persisted<Value: Codable & Sendable & Equatable>(_ value: Binding<Value>, key: String) -> some View {
        modifier(PersistedSettings(value: value, key: key))
    }
}

// MARK: - Speed

struct SpeedBenchmarkTab: View {
    @Environment(AppModel.self) private var model
    let session: BenchmarkSession
    @AppStorage("benchmarks.node") private var storedNode = ""
    @State private var nodeID: UUID?
    @State private var catalog = ModelCatalog()
    @State private var settings = SpeedSettings()

    private var node: SparkNode? { nodeID.flatMap(model.node) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                configuration
                if session.lastKind == .speed {
                    RunProgressCard(session: session)
                }
                if let run = session.speed {
                    SpeedResultView(run: run)
                }
            }
            .padding(20)
        }
        .nodeSelection($nodeID, stored: $storedNode)
        .task(id: CatalogKey(node: nodeID, port: node?.llmPort, host: node?.ssh)) { catalog.load(node) }
        .persisted($settings, key: "bench.speed.settings")
    }

    private var configuration: some View {
        Card(title: "Speed Test", systemImage: "speedometer", tint: Palette.gpu) {
            Text("Measures time to first token and prefill throughput at each context size from fresh, uncacheable prompts, then decode throughput with concurrent streams.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Form {
                NodePicker(selection: $nodeID)
                ModelPickerRow(catalog: catalog, node: node)
                LabeledContent("Context sizes") {
                    ChipSelector(options: SpeedSettings.availablePromptSizes, selection: $settings.promptSizes) {
                        SpeedBenchmark.tokenLabel($0)
                    }
                }
                LabeledContent("Decode streams") {
                    ChipSelector(options: SpeedSettings.availableConcurrency, selection: $settings.concurrency) { "\($0)×" }
                }
                NumberField(title: "Max tokens", value: $settings.maxTokens, range: 16...8192, step: 64)
                TemperatureSlider(value: $settings.temperature)
                ThinkingPicker(selection: $settings.thinking)
                Toggle("Ignore EOS (fixed-length decode)", isOn: $settings.ignoreEOS)
                    .help("Sends ignore_eos so every stream generates exactly max tokens (vLLM, SGLang, llama.cpp)")
            }
            .formStyle(.columns)
            .disabled(session.isRunning)
            RunButton(session: session, kind: .speed, disabledReason: disabledReason, action: run)
        }
    }

    private var disabledReason: String? {
        if node == nil { return "Choose a Spark." }
        if catalog.selected == nil { return catalog.loading ? "Loading models…" : "No model available." }
        if settings.promptSizes.isEmpty && settings.concurrency.isEmpty { return "Pick at least one context size or stream count." }
        return nil
    }

    private func run() {
        guard let node, let served = catalog.selected else { return }
        let settings = settings
        session.start(.speed, store: model.store, prepare: {
            session.speed = SpeedRun(nodeID: node.id, nodeName: node.name, model: served.id,
                                     maxContext: served.maxContext, settings: settings)
        }) { report in
            .speed(try await withLLMClient(node) { client in
                try await SpeedBenchmark.run(client: client, node: node, model: served, settings: settings, report: report)
            })
        }
    }
}

// MARK: - Quality

struct QualityBenchmarkTab: View {
    @Environment(AppModel.self) private var model
    let session: BenchmarkSession
    @AppStorage("benchmarks.node") private var storedNode = ""
    @State private var nodeID: UUID?
    @State private var catalog = ModelCatalog()
    @State private var settings = QualitySettings()

    private var node: SparkNode? { nodeID.flatMap(model.node) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                configuration
                if session.lastKind == .quality {
                    RunProgressCard(session: session)
                }
                if let run = session.quality {
                    QualityResultView(run: run)
                }
            }
            .padding(20)
        }
        .nodeSelection($nodeID, stored: $storedNode)
        .task(id: CatalogKey(node: nodeID, port: node?.llmPort, host: node?.ssh)) { catalog.load(node) }
        .persisted($settings, key: "bench.quality.settings")
    }

    private var configuration: some View {
        Card(title: "Quality Eval", systemImage: "checkmark.seal", tint: Palette.memory) {
            Text("Scores the model on a fixed-seed sample of a public benchmark. Datasets are downloaded once from Hugging Face and cached.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Form {
                NodePicker(selection: $nodeID)
                ModelPickerRow(catalog: catalog, node: node)
                Picker("Dataset", selection: $settings.dataset) {
                    ForEach(QualityDataset.allCases) { dataset in
                        Text(dataset.title).tag(dataset)
                    }
                }
                .pickerStyle(.segmented)
                LabeledContent("") {
                    Text(settings.dataset.summary + (DatasetLibrary.isCached(settings.dataset) ? " Cached." : " Downloads on first run."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Picker("Questions", selection: $settings.sampleCount) {
                    ForEach(QualitySettings.availableSampleCounts, id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Parallel requests", selection: $settings.concurrency) {
                    ForEach([1, 2, 4, 8, 16, 32], id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
                NumberField(title: "Max tokens", value: $settings.maxTokens, range: 256...32768, step: 256)
                TemperatureSlider(value: $settings.temperature)
                ThinkingPicker(selection: $settings.thinking)
            }
            .formStyle(.columns)
            .disabled(session.isRunning)
            RunButton(session: session, kind: .quality, disabledReason: disabledReason, action: run)
        }
    }

    private var disabledReason: String? {
        if node == nil { return "Choose a Spark." }
        if catalog.selected == nil { return catalog.loading ? "Loading models…" : "No model available." }
        return nil
    }

    private func run() {
        guard let node, let served = catalog.selected else { return }
        let settings = settings
        session.start(.quality, store: model.store, prepare: {
            session.quality = QualityRun(nodeID: node.id, nodeName: node.name, model: served.id, settings: settings)
        }) { report in
            let dataset = settings.dataset
            report(.step(DatasetLibrary.isCached(dataset) ? "Loading \(dataset.title)" : "Downloading \(dataset.title) from Hugging Face"))
            let all = try await DatasetLibrary.load(dataset) { done, total in
                report(.step("Downloading \(dataset.title): page \(done) of \(total)"))
                report(.progress(Double(done) / Double(total) * 0.05))
            }
            let questions = DatasetLibrary.sample(all, count: settings.sampleCount)
            report(.log("\(dataset.title): \(all.count) questions available, evaluating \(questions.count)"))
            return .quality(try await withLLMClient(node) { client in
                try await QualityBenchmark.run(client: client, node: node, model: served.id, questions: questions,
                                               settings: settings, report: report)
            })
        }
    }
}

// MARK: - Fleet

struct FleetBenchmarkTab: View {
    @Environment(AppModel.self) private var model
    let session: BenchmarkSession
    @State private var selected: Set<UUID> = []
    @State private var settings = FleetSettings()
    @State private var didSelectDefaults = false

    private var chosenNodes: [SparkNode] { model.nodes.filter { selected.contains($0.id) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                configuration
                if session.lastKind == .fleet {
                    RunProgressCard(session: session)
                }
                if let run = session.fleet {
                    FleetResultView(run: run)
                }
            }
            .padding(20)
        }
        .persisted($settings, key: "bench.fleet.settings")
        .onAppear(perform: selectDefaults)
        .onChange(of: model.orderedMonitors.map(\.status.isOnline)) { selectDefaults() }
    }

    /// Every online Spark, once they've had a moment to connect.
    private func selectDefaults() {
        guard !didSelectDefaults else { return }
        let online = model.orderedMonitors.filter(\.status.isOnline).map(\.id)
        guard !online.isEmpty else { return }
        selected = Set(online)
        didSelectDefaults = true
    }

    private var configuration: some View {
        Card(title: "Fleet Run", systemImage: "square.grid.3x3.fill", tint: Palette.gpu) {
            Text("Runs the same decode test on every selected Spark at the same moment, each against the first model its server lists.")
                .font(.callout)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.orderedMonitors) { monitor in
                    Toggle(isOn: Binding(
                        get: { selected.contains(monitor.id) },
                        set: { if $0 { selected.insert(monitor.id) } else { selected.remove(monitor.id) } }
                    )) {
                        HStack(spacing: 8) {
                            StatusDot(status: monitor.status)
                            Text(monitor.node.name)
                            Text("API port \(monitor.node.llmPort)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .disabled(session.isRunning)
            Form {
                Picker("Streams per Spark", selection: $settings.streamsPerNode) {
                    ForEach([1, 2, 4, 8, 16], id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
                NumberField(title: "Max tokens", value: $settings.maxTokens, range: 16...8192, step: 64)
                TemperatureSlider(value: $settings.temperature)
                ThinkingPicker(selection: $settings.thinking)
                Toggle("Ignore EOS (fixed-length decode)", isOn: $settings.ignoreEOS)
                Picker("Prefill test", selection: $settings.prefillSize) {
                    Text("Off").tag(Int?.none)
                    ForEach([2048, 8192, 16384, 32768], id: \.self) { Text(SpeedBenchmark.tokenLabel($0)).tag(Int?.some($0)) }
                }
                .pickerStyle(.segmented)
            }
            .formStyle(.columns)
            .disabled(session.isRunning)
            RunButton(session: session, kind: .fleet,
                      disabledReason: chosenNodes.isEmpty ? "Select at least one Spark." : nil, action: run)
        }
    }

    private func run() {
        let nodes = chosenNodes
        let settings = settings
        session.start(.fleet, store: model.store, prepare: {
            session.fleet = FleetRun(settings: settings)
        }) { report in
            .fleet(try await FleetBenchmark.run(nodes: nodes, settings: settings, report: report))
        }
    }
}

// MARK: - Shared controls

struct TemperatureSlider: View {
    @Binding var value: Double

    var body: some View {
        LabeledContent("Temperature") {
            HStack {
                Slider(value: $value, in: 0...1.5, step: 0.05)
                    .frame(maxWidth: 220)
                Text(String(format: "%.2f", value))
                    .font(.callout.monospacedDigit())
                    .frame(width: 40, alignment: .trailing)
            }
        }
    }
}

struct CatalogKey: Equatable {
    var node: UUID?
    var port: Int?
    var host: SSHTarget?
}

private struct NodeSelection: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var nodeID: UUID?
    @Binding var stored: String
    @State private var restored = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard !restored else { return }
                restored = true
                if let id = UUID(uuidString: stored), model.node(id) != nil {
                    nodeID = id
                } else if nodeID == nil {
                    nodeID = model.nodes.first?.id
                }
            }
            .onChange(of: nodeID) { _, id in stored = id?.uuidString ?? "" }
    }
}

extension View {
    /// Restores and remembers the Spark chosen on the speed and quality tabs.
    func nodeSelection(_ nodeID: Binding<UUID?>, stored: Binding<String>) -> some View {
        modifier(NodeSelection(nodeID: nodeID, stored: stored))
    }
}
