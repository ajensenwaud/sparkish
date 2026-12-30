import SparkishCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(SettingsKey.pollInterval) private var pollInterval = 1.0
    @AppStorage(SettingsKey.retentionDays) private var retentionDays = 7
    @AppStorage(SettingsKey.historyEnabled) private var historyEnabled = true

    var body: some View {
        Form {
            Section("Monitoring") {
                Picker("Sample every", selection: $pollInterval) {
                    Text("0.5 seconds").tag(0.5)
                    Text("1 second").tag(1.0)
                    Text("2 seconds").tag(2.0)
                    Text("5 seconds").tag(5.0)
                }
                .onChange(of: pollInterval) { model.restartMonitors() }
            }
            Section("History") {
                Toggle("Record metric history", isOn: $historyEnabled)
                Stepper("Keep history for \(retentionDays) days", value: $retentionDays, in: 1...365)
                LabeledContent("Database") {
                    Text(model.store.url.path)
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .padding(.vertical, 8)
    }
}

struct AboutView: View {
    private static let repository = URL(string: "https://github.com/ajensenwaud/sparkish")!

    /// Copied into the app by Scripts/bundle.sh; nil when run as a bare SwiftPM executable.
    private static let licence = Bundle.main.url(forResource: "LICENSE", withExtension: nil)
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(LinearGradient(colors: [Palette.gpu, Color(red: 0.1, green: 0.35, blue: 0.1)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "bolt.fill")
                    .font(.system(size: 46, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 96, height: 96)
            .shadow(color: Palette.gpu.opacity(0.4), radius: 12, y: 4)

            Text("Sparkish")
                .font(.system(size: 26, weight: .bold, design: .rounded))
            Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text("Monitoring and management for NVIDIA DGX Spark machines.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link("View Sparkish on GitHub", destination: Self.repository)

            Divider().padding(.horizontal, 30)

            VStack(spacing: 8) {
                Text("Credits")
                    .font(.headline)
                Text("Created by Anders Jensen-Waud")
                HStack(spacing: 16) {
                    Link(destination: URL(string: "https://github.com/ajensenwaud")!) {
                        Label("GitHub @ajensenwaud", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                    Link(destination: URL(string: "https://x.com/andersjw_")!) {
                        Label("X @andersjw_", systemImage: "at")
                    }
                }
                Text("Tuning recommendations from [Local AI System Optimiser](https://github.com/0xWhiteMage/local-ai-system-optimiser) by 0xWhiteMage.")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider().padding(.horizontal, 30)

            VStack(spacing: 8) {
                Text("Licence")
                    .font(.headline)
                if let licence = Self.licence {
                    ScrollView {
                        Text(licence)
                            .font(.caption)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(height: 130)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                } else {
                    Link("BSD 3-Clause License", destination: Self.repository.appending(path: "blob/main/LICENSE"))
                }
            }
        }
        .padding(32)
        .frame(width: 400)
    }
}
