import SparkishCore
import SwiftUI

/// Every tweak with its toggle, description, trade-off, reboot badge and value controls, plus a live preview.
struct ManagementPlanCard: View {
    let controller: ManagementController
    @State private var sheet: ScriptSheet?

    private struct ScriptSheet: Identifiable {
        let title: String
        let script: String
        var id: String { title }
    }

    var body: some View {
        @Bindable var controller = controller
        let plan = controller.plan
        let issues = plan.validate()
        Card(title: "Plan", systemImage: "slider.horizontal.3", tint: Palette.memory,
             trailing: "\(plan.orderedTweaks.count) of \(Tweak.allCases.count) selected") {
            HStack(spacing: 8) {
                Text("Choose tweaks and values. Nothing runs until you use Dry Run or Apply.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Baseline") { controller.plan.tweaks = [.time, .storage] }
                    .help("Only the low-impact baseline: time sync and disk read-ahead")
                Button("Recommended") { controller.plan = .recommended }
                    .help("Every tweak with the recommended values (the full setup; firmware is never included)")
                Button("None") { controller.plan.tweaks = [] }
            }
            .controlSize(.small)

            HStack(spacing: 20) {
                Toggle("Keep the local desktop", isOn: $controller.plan.keepDesktop)
                    .help("Skips headless boot; Auto display memory is recommended with a desktop")
                Toggle("Allow non-GB10 hardware", isOn: $controller.plan.allowNonGB10)
                    .help("Run even if the node isn't recognised as a DGX Spark / GB10 system")
            }
            .toggleStyle(.checkbox)
            .font(.callout)

            VStack(spacing: 0) {
                ForEach(Tweak.allCases) { tweak in
                    ManagementTweakRow(tweak: tweak, plan: $controller.plan,
                                       issues: issues.filter { $0.tweak == tweak })
                    if tweak != Tweak.allCases.last { Divider() }
                }
            }

            ForEach(issues.filter { $0.tweak == nil }) { issue in
                Label(issue.message, systemImage: issue.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(issue.severity == .error ? .red : .orange)
            }

            preview(plan)
        }
        .sheet(item: $sheet) { ManagementScriptSheet(title: $0.title, script: $0.script) }
    }

    private func preview(_ plan: TuningPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Command Preview")
                .font(.callout.weight(.medium))
            Text(TuningScripts.preview(plan, dryRun: false))
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            HStack {
                Text(plan.summary.isEmpty ? "Nothing selected" : plan.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button("Apply Script…") { show("Apply script") { try TuningScripts.apply(plan, dryRun: false) } }
                    .disabled(!plan.isValid)
                Button("Dry-Run Script…") { show("Dry-run script") { try TuningScripts.apply(plan, dryRun: true) } }
                    .disabled(!plan.isValid)
                Button("Reset Script…") { show("Reset script") { try TuningScripts.reset(plan.orderedTweaks, dryRun: false) } }
                    .disabled(plan.orderedTweaks.isEmpty)
            }
            .controlSize(.small)
        }
    }

    private func show(_ title: String, _ build: () throws -> String) {
        do {
            sheet = ScriptSheet(title: title, script: try build())
        } catch {
            controller.banner = error.localizedDescription
        }
    }
}

/// One tweak in the plan.
struct ManagementTweakRow: View {
    let tweak: Tweak
    @Binding var plan: TuningPlan
    let issues: [PlanIssue]

    private var skipped: Bool { tweak == .headless && plan.keepDesktop }
    private var selected: Bool { plan.tweaks.contains(tweak) && !skipped }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Toggle(tweak.title, isOn: Binding(
                get: { selected },
                set: { if $0 { plan.tweaks.insert(tweak) } else { plan.tweaks.remove(tweak) } }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(skipped)
            .padding(.top, 2)

            Image(systemName: tweak.systemImage)
                .font(.system(size: 15))
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .frame(width: 22)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(tweak.title)
                        .font(.headline)
                    if tweak.isBaseline { ManagementTag(text: "Baseline", tint: .green) }
                    if tweak.requiresReboot {
                        ManagementTag(text: "Reboot", systemImage: "restart", tint: .orange)
                            .help("Takes effect at the next boot")
                    }
                    if skipped { ManagementTag(text: "Skipped: keeping desktop", tint: .secondary) }
                    Spacer()
                    if selected {
                        Text(plan.valueDescription(tweak))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Text(tweak.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    Label(tweak.benefit, systemImage: "plus.circle")
                    Label(tweak.tradeoff, systemImage: "minus.circle")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if selected {
                    controls
                        .padding(.top, 4)
                }
                ForEach(issues) { issue in
                    Label(issue.message, systemImage: issue.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(issue.severity == .error ? .red : .orange)
                }
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var controls: some View {
        switch tweak {
        case .cpu:
            HStack(spacing: 16) {
                ClockCapPicker(title: "P-core cap", value: $plan.cpu, presets: TuningPlan.cpuPresets,
                               recommended: TuningPlan.recommendedCPU, range: TuningPlan.cpuRange)
                Picker("Governor", selection: $plan.governor) {
                    ForEach(CPUGovernor.allCases) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                if let mhz = plan.cpu.mhzValue, mhz < TuningPlan.cpuForceThreshold {
                    Toggle("Force (below \(TuningPlan.cpuForceThreshold) MHz)", isOn: $plan.force)
                        .toggleStyle(.checkbox)
                }
            }
        case .gpu:
            ClockCapPicker(title: "GPU ceiling", value: $plan.gpu, presets: TuningPlan.gpuPresets,
                           recommended: TuningPlan.recommendedGPU, range: TuningPlan.gpuRange)
        case .memory:
            HStack(spacing: 16) {
                IntPresetPicker(title: "Reserve", value: $plan.minFreeMB, presets: TuningPlan.minFreePresets,
                                recommended: TuningPlan.recommendedMinFree, unit: "MiB", range: TuningPlan.minFreeRange)
                Stepper(value: $plan.watermark, in: TuningPlan.watermarkRange, step: 10) {
                    Text("Watermark scale \(plan.watermark)")
                        .monospacedDigit()
                }
                .help("vm.watermark_scale_factor (\(TuningPlan.watermarkRange.lowerBound)–\(TuningPlan.watermarkRange.upperBound); 100 recommended)")
            }
        case .storage:
            HStack(spacing: 16) {
                IntPresetPicker(title: "Read-ahead", value: $plan.readaheadKB, presets: TuningPlan.readaheadPresets,
                                recommended: TuningPlan.recommendedReadahead, unit: "KiB", range: TuningPlan.readaheadRange)
                LabeledContent("Disk") {
                    TextField("root disk", text: $plan.disk)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                }
                .help("Block device such as nvme0n1; leave empty to use the disk holding /")
            }
        case .display:
            Picker("Reservation", selection: $plan.display) {
                ForEach(DisplayReservation.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
        case .services:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 16) {
                    Picker("Level", selection: $plan.services) {
                        ForEach(ServiceLevel.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    Toggle("Keep DGX Dashboard", isOn: $plan.keepDashboard)
                        .toggleStyle(.checkbox)
                        .disabled(plan.services == .basic)
                }
                Text(plan.services.detail + (plan.services == .standard ? " (recommended)" : "") + ": "
                    + plan.serviceUnits.joined(separator: ", "))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                FirmwareRefreshPicker(value: $plan.firmwareRefresh)
            }
        case .time, .oom, .headless:
            EmptyView()
        }
    }
}

/// Preset clock caps, Uncapped, or a custom MHz value.
struct ClockCapPicker: View {
    let title: String
    @Binding var value: ClockCap
    let presets: [ClockCap]
    let recommended: ClockCap
    let range: ClosedRange<Int>
    @State private var custom = false

    var body: some View {
        HStack(spacing: 8) {
            Picker(title, selection: Binding<String>(
                get: { custom || !presets.contains(value) ? "custom" : tag(value) },
                set: { selection in
                    if selection == "custom" {
                        custom = true
                    } else if let preset = presets.first(where: { tag($0) == selection }) {
                        custom = false
                        value = preset
                    }
                }
            )) {
                ForEach(presets, id: \.self) { preset in
                    Text(preset.label + (preset == recommended ? " (recommended)" : "")).tag(tag(preset))
                }
                Divider()
                Text("Custom…").tag("custom")
            }
            .fixedSize()
            if custom || !presets.contains(value) {
                TextField("MHz", value: Binding(
                    get: { value.mhzValue ?? recommended.mhzValue ?? range.lowerBound },
                    set: { value = .mhz($0) }
                ), format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder)
                .frame(width: 70)
                Text("MHz (\(range.lowerBound)–\(range.upperBound))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func tag(_ cap: ClockCap) -> String { cap.mhzValue.map(String.init) ?? "uncapped" }
}

/// Preset integer values or a custom one.
struct IntPresetPicker: View {
    let title: String
    @Binding var value: Int
    let presets: [Int]
    let recommended: Int
    let unit: String
    let range: ClosedRange<Int>
    @State private var custom = false

    var body: some View {
        HStack(spacing: 8) {
            Picker(title, selection: Binding<Int>(
                get: { custom || !presets.contains(value) ? -1 : value },
                set: { selection in
                    if selection == -1 {
                        custom = true
                    } else {
                        custom = false
                        value = selection
                    }
                }
            )) {
                ForEach(presets, id: \.self) { preset in
                    Text("\(preset) \(unit)" + (preset == recommended ? " (recommended)" : "")).tag(preset)
                }
                Divider()
                Text("Custom…").tag(-1)
            }
            .fixedSize()
            if custom || !presets.contains(value) {
                TextField(unit, value: $value, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                Text("\(unit) (\(range.lowerBound)–\(range.upperBound))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Vendor schedule or a daily HH:MM for fwupd's metadata refresh.
struct FirmwareRefreshPicker: View {
    @Binding var value: FirmwareRefresh

    var body: some View {
        HStack(spacing: 10) {
            Toggle("Schedule firmware metadata refresh daily at", isOn: Binding(
                get: { value != .vendor },
                set: { value = $0 ? .daily(hour: 6, minute: 0) : .vendor }
            ))
            .toggleStyle(.checkbox)
            if case let .daily(hour, minute) = value {
                DatePicker("", selection: Binding(
                    get: {
                        Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? Date()
                    },
                    set: { date in
                        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                        value = .daily(hour: parts.hour ?? 6, minute: parts.minute ?? 0)
                    }
                ), displayedComponents: .hourAndMinute)
                .labelsHidden()
                .fixedSize()
            } else {
                Text("(vendor fwupd schedule)")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .help("When fwupd refreshes its firmware metadata. Updates themselves stay manual.")
    }
}
