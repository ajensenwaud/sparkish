#if DEBUG
import AppKit
import ScreenCaptureKit
import SparkishCore

/// Debug-only helpers, driven by environment variables:
/// - `SPARKISH_DEMO=4` runs with that many made-up Sparks and a throwaway database
/// - `SPARKISH_APPEARANCE=light` (or `dark`) overrides the system appearance
/// - `SPARKISH_SNAPSHOT=/path.png` saves a picture of the main window after a few seconds, then quits
@MainActor
enum DemoMode {
    private static let environment = ProcessInfo.processInfo.environment
    static let fleet = DemoSpark.fleet(min(max(environment["SPARKISH_DEMO"].flatMap(Int.init) ?? 0, 0), 99))
    static var isEnabled: Bool { !fleet.isEmpty }

    static func makeStore() throws -> HistoryStore {
        try HistoryStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("sparkish-demo-\(UUID().uuidString).sqlite"))
    }

    static func applyAppearance() {
        switch environment["SPARKISH_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
    }

    static func snapshotIfRequested() async {
        guard #available(macOS 14.4, *), let path = environment["SPARKISH_SNAPSHOT"] else { return }
        do {
            let window = NSApp.windows.first { $0.isVisible && $0.canBecomeMain }
            window?.setContentSize(NSSize(width: 1360, height: 1000))
            try await Task.sleep(for: .seconds(6))
            // Apps may capture their own windows without screen-recording permission.
            let content = try await SCShareableContent.currentProcess
            guard let target = content.windows.first(where: { Int($0.windowID) == window?.windowNumber }) else {
                throw CocoaError(.fileNoSuchFile)
            }
            let config = SCStreamConfiguration()
            config.width = Int(target.frame.width * 2)
            config.height = Int(target.frame.height * 2)
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: config)
            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: path))
        } catch {
            FileHandle.standardError.write(Data("Snapshot failed: \(error)\n".utf8))
        }
        NSApp.terminate(nil)
    }
}
#endif
