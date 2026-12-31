import SparkishCore
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 320)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $model.isAddingNode) {
            NodeEditorView(node: nil)
        }
        .sheet(item: $model.editingNode) { node in
            NodeEditorView(node: node)
        }
        .alert("Sparkish", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch model.selection ?? .overview {
        case .overview:
            OverviewView()
        case let .node(id):
            if let monitor = model.monitor(id) {
                NodeDashboardView(monitor: monitor)
                    .id(id)
            } else {
                ContentUnavailableView("No Spark selected", systemImage: "server.rack")
            }
        case .processes:
            ProcessesView()
        case .benchmarks:
            BenchmarksView()
        case .management:
            ManagementView()
        case .network:
            NetworkView()
        case .history:
            HistoryView()
        }
    }
}

/// Node picker used by tool pages that act on one Spark.
struct NodePicker: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: UUID?
    var title = "Spark"

    var body: some View {
        Picker(title, selection: $selection) {
            Text("Choose…").tag(UUID?.none)
            ForEach(model.nodes) { node in
                HStack {
                    Text(node.name)
                }
                .tag(UUID?.some(node.id))
            }
        }
        .onAppear {
            if selection == nil { selection = model.nodes.first?.id }
        }
    }
}

/// Shown on tool pages when no Spark has been added yet.
struct NoNodesView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ContentUnavailableView {
            Label("No Sparks yet", systemImage: "server.rack")
        } description: {
            Text("Add a DGX Spark reachable over SSH to get started.")
        } actions: {
            Button("Add Spark…") { model.isAddingNode = true }
                .buttonStyle(.borderedProminent)
        }
    }
}
