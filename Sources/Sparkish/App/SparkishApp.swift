import AppKit
import SparkishCore
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare SwiftPM executable rather than from the .app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct SparkishApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel? = {
        do {
            #if DEBUG
            if DemoMode.isEnabled { return AppModel(store: try DemoMode.makeStore()) }
            #endif
            return AppModel(store: try HistoryStore())
        } catch {
            return nil
        }
    }()

    var body: some Scene {
        WindowGroup("Sparkish", id: "main") {
            if let model {
                ContentView()
                    .environment(model)
                    .task {
                        #if DEBUG
                        DemoMode.applyAppearance()
                        #endif
                        await model.load()
                        #if DEBUG
                        await DemoMode.snapshotIfRequested()
                        #endif
                    }
                    .frame(minWidth: 1000, minHeight: 640)
            } else {
                ContentUnavailableView(
                    "Database unavailable",
                    systemImage: "externaldrive.badge.xmark",
                    description: Text("Sparkish could not open \(HistoryStore.defaultURL().path).")
                )
            }
        }
        .windowToolbarStyle(.unified)
        .commands {
            AboutCommands()
            SidebarCommands()
            if let model { NodeCommands(model: model) }
        }

        Window("About Sparkish", id: "about") {
            AboutView()
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)

        Settings {
            if let model {
                SettingsView().environment(model)
            }
        }
    }
}

private struct AboutCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Sparkish") { openWindow(id: "about") }
        }
    }
}

private struct NodeCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Add Spark…") { model.isAddingNode = true }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandMenu("Go") {
            Button("Overview") { model.selection = .overview }.keyboardShortcut("0")
            Divider()
            ForEach(Array(model.nodes.prefix(9).enumerated()), id: \.element.id) { index, node in
                Button(node.name) { model.selection = .node(node.id) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            }
            Divider()
            Button("Processes") { model.selection = .processes }
            Button("Benchmarks") { model.selection = .benchmarks }
            Button("System Management") { model.selection = .management }
            Button("QSFP / CX-7") { model.selection = .network }
            Button("History") { model.selection = .history }
        }
    }
}
