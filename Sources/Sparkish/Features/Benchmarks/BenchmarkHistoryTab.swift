import SparkishCore
import SwiftUI

/// Saved benchmark runs: filter, inspect, compare two speed runs, delete.
struct BenchmarkHistoryTab: View {
    @Environment(AppModel.self) private var model
    let session: BenchmarkSession
    @State private var entries: [Entry] = []
    @State private var kindFilter: BenchmarkKind?
    @State private var nodeFilter: UUID?
    @State private var selection: Set<UUID> = []
    @State private var loading = false
    @State private var confirmDelete = false

    struct Entry: Identifiable, Hashable {
        var record: StoredRecord
        var result: BenchmarkResult
        var id: UUID { record.id }
    }

    private struct QueryKey: Equatable {
        var kind: BenchmarkKind?
        var node: UUID?
        var saved: Int
    }

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 280, idealWidth: 330, maxWidth: 460)
            detail
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: QueryKey(kind: kindFilter, node: nodeFilter, saved: session.savedCount)) { await reload() }
        .confirmationDialog(selection.count == 1 ? "Delete this benchmark run?" : "Delete \(selection.count) benchmark runs?",
                            isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { delete(selection) }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Picker("Kind", selection: $kindFilter) {
                    Text("All").tag(BenchmarkKind?.none)
                    ForEach(BenchmarkKind.allCases) { Text($0.title).tag(BenchmarkKind?.some($0)) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Picker("Spark", selection: $nodeFilter) {
                    Text("All Sparks").tag(UUID?.none)
                    ForEach(model.nodes) { Text($0.name).tag(UUID?.some($0.id)) }
                }
            }
            .padding(10)
            Divider()
            List(selection: $selection) {
                ForEach(entries) { entry in
                    HistoryRow(entry: entry)
                        .tag(entry.id)
                        .contextMenu {
                            Button("Delete", role: .destructive) {
                                if selection.contains(entry.id) { confirmDelete = true } else { delete([entry.id]) }
                            }
                        }
                }
            }
            .listStyle(.inset)
            .overlay {
                if entries.isEmpty, !loading {
                    ContentUnavailableView("No saved runs", systemImage: "chart.bar.doc.horizontal",
                                           description: Text("Finished benchmarks are saved here automatically."))
                }
            }
            .onDeleteCommand { if !selection.isEmpty { confirmDelete = true } }
            Divider()
            HStack {
                Text("⌘-click two speed runs to compare")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button { confirmDelete = true } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .disabled(selection.isEmpty)
                    .help("Delete the selected runs")
            }
            .padding(8)
        }
    }

    @ViewBuilder
    private var detail: some View {
        let chosen = entries.filter { selection.contains($0.id) }
        if chosen.isEmpty {
            ContentUnavailableView("Select a run", systemImage: "chart.bar.xaxis",
                                   description: Text("Pick a saved benchmark to see its charts."))
        } else if chosen.count == 1 {
            ScrollView {
                BenchmarkResultView(result: chosen[0].result)
                    .padding(20)
            }
        } else {
            let speedRuns = chosen.compactMap { entry -> SpeedRun? in
                if case let .speed(run) = entry.result { return run } else { return nil }
            }
            if speedRuns.count == chosen.count, speedRuns.count <= 4 {
                ScrollView {
                    SpeedCompareView(runs: speedRuns.sorted { $0.date < $1.date })
                        .padding(20)
                }
            } else {
                ContentUnavailableView("Can't compare these", systemImage: "rectangle.split.2x1",
                                       description: Text("Select two to four speed runs to compare them side by side."))
            }
        }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        let kinds = kindFilter.map { [$0] } ?? BenchmarkKind.allCases
        var loaded: [Entry] = []
        do {
            for kind in kinds {
                // Fleet runs have no single node; filter them by participation instead.
                let records = try await model.store.records(kind: kind.rawValue, node: kind == .fleet ? nil : nodeFilter)
                for record in records {
                    guard let result = BenchmarkResult(record: record) else { continue }
                    if let nodeFilter, case let .fleet(run) = result, !run.nodes.contains(where: { $0.nodeID == nodeFilter }) {
                        continue
                    }
                    loaded.append(Entry(record: record, result: result))
                }
            }
        } catch {
            model.errorMessage = error.localizedDescription
        }
        entries = loaded.sorted { $0.record.date > $1.record.date }
        selection = selection.filter { id in entries.contains { $0.id == id } }
    }

    private func delete(_ ids: Set<UUID>) {
        let store = model.store
        Task {
            do {
                for id in ids { try await store.deleteRecord(id) }
            } catch {
                model.errorMessage = error.localizedDescription
            }
            entries.removeAll { ids.contains($0.id) }
            selection.subtract(ids)
        }
    }
}

private struct HistoryRow: View {
    let entry: BenchmarkHistoryTab.Entry

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.record.title)
                    .lineLimit(1)
                Text(entry.record.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Text(headline)
                .font(.callout.monospacedDigit().weight(.medium))
                .foregroundStyle(tint)
        }
        .padding(.vertical, 2)
    }

    private var icon: String {
        switch entry.result.kind {
        case .speed: "speedometer"
        case .quality: "checkmark.seal"
        case .fleet: "square.grid.3x3.fill"
        }
    }

    private var tint: Color {
        switch entry.result.kind {
        case .speed: Palette.gpu
        case .quality: Palette.memory
        case .fleet: Palette.cpu
        }
    }

    private var headline: String {
        switch entry.result {
        case let .speed(run): Format.tokensPerSecond(run.headlineDecodeRate)
        case let .quality(run): Format.percent(run.accuracy, decimals: 1)
        case let .fleet(run): Format.tokensPerSecond(run.aggregateDecodeRate)
        }
    }
}
