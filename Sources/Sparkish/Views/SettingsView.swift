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

            Divider().padding(.horizontal, 30)

            VStack(spacing: 8) {
                Text("Created by")
                    .font(.headline)
                HStack(spacing: 16) {
                    Link(destination: URL(string: "https://github.com/ajensenwaud")!) {
                        Label("GitHub @ajensenwaud", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                    Link(destination: URL(string: "https://x.com/andersjw_")!) {
                        Label("X @andersjw_", systemImage: "at")
                    }
                }
            }
        }
        .padding(32)
        .frame(width: 400)
    }
}
