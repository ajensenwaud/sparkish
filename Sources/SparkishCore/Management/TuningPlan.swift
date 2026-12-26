import Foundation

/// One system tweak for a DGX Spark / GB10 node. The tuning recommendations follow the community research collected in
/// DGX-Spark-GB10-SystemOptimiser by 0xWhiteMage; Sparkish implements them with its own scripts.
public enum Tweak: String, CaseIterable, Codable, Sendable, Identifiable, Comparable {
    // Declared in apply order.
    case time, cpu, gpu, memory, oom, storage, display, headless, services

    public var id: String { rawValue }

    public static func < (lhs: Tweak, rhs: Tweak) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }

    public var title: String {
        switch self {
        case .time: "Time Sync"
        case .cpu: "CPU P-Core Cap"
        case .gpu: "GPU Clock Cap"
        case .memory: "Memory Watermarks"
        case .oom: "EarlyOOM Guard"
        case .storage: "Disk Read-Ahead"
        case .display: "Display Memory"
        case .headless: "Headless Boot"
        case .services: "Idle Services"
        }
    }

    /// One-line description of what the tweak changes.
    public var summary: String {
        switch self {
        case .time: "Uses chrony without rtcsync so the kernel stops writing the EFI RTC, while NTP keeps the clock right."
        case .cpu: "Caps the Cortex-X925 P-cores through cpufreq with a boot-time systemd unit and sets the governor."
        case .gpu: "Locks the GPU graphics clock ceiling with nvidia-smi -lgc, re-applied at boot by a systemd unit."
        case .memory: "Raises vm.min_free_kbytes and the watermark scale so kswapd reclaims ahead of unified-memory GPU allocations."
        case .oom: "Installs earlyoom: SIGTERM at 5 % free memory, SIGKILL at 3 %, swap ignored."
        case .storage: "Raises the root disk's read-ahead (sysfs now, a udev rule for boot) for faster model loads."
        case .display: "Requests a smaller UEFI framebuffer carve-out from unified memory."
        case .headless: "Boots to multi-user.target instead of the desktop; desktop packages stay installed."
        case .services: "Disables idle services (Bluetooth, printing, snaps…) and schedules fwupd's metadata refresh."
        }
    }

    public var benefit: String {
        switch self {
        case .time: "Avoids the EC RTC latch; time stays NTP-accurate"
        case .cpu: "3000 MHz recommended; less heat"
        case .gpu: "2200 MHz balanced; less heat"
        case .memory: "512 MiB recommended for GPU allocation spikes"
        case .oom: "Stops runaway processes before the machine hangs"
        case .storage: "8192 KiB read-ahead speeds up large sequential reads"
        case .display: "Frees up to ~1.5 GiB of unified memory"
        case .headless: "Frees memory and idle power"
        case .services: "Less idle memory and background work"
        }
    }

    public var tradeoff: String {
        switch self {
        case .time: "Installs chrony, which replaces systemd-timesyncd"
        case .cpu: "Lower peak single-thread speed; below 2808 MHz hot threads move to E-cores"
        case .gpu: "Small prefill cost; decode speed similar"
        case .memory: "Applications get slightly less free memory"
        case .oom: "May kill the largest process under memory pressure"
        case .storage: "More read-ahead I/O for small random reads"
        case .display: "Takes effect at the next boot; older firmware may ignore it"
        case .headless: "No local desktop; use SSH"
        case .services: "Bluetooth, printing and snaps stop until re-enabled"
        }
    }

    /// Changes that only take effect at the next boot.
    public var requiresReboot: Bool { self == .display || self == .headless }

    /// Low-impact baseline tweaks.
    public var isBaseline: Bool { self == .time || self == .storage }
}

/// A clock ceiling in MHz, or no ceiling at all.
public enum ClockCap: Hashable, Codable, Sendable {
    case mhz(Int)
    case uncapped

    public var mhzValue: Int? {
        if case let .mhz(value) = self { return value }
        return nil
    }

    public var label: String {
        switch self {
        case let .mhz(value): "\(value) MHz"
        case .uncapped: "Uncapped"
        }
    }

    /// Value as written into the scripts.
    var scriptValue: String {
        switch self {
        case let .mhz(value): String(value)
        case .uncapped: "uncapped"
        }
    }
}

public enum CPUGovernor: String, CaseIterable, Codable, Sendable, Identifiable {
    case schedutil, performance, powersave, conservative, ondemand, userspace
    public var id: String { rawValue }
}

/// UEFI display framebuffer reservation (`NvidiaDispFrmSizeRequest` mode codes).
public enum DisplayReservation: String, CaseIterable, Codable, Sendable, Identifiable {
    case auto, halfGB, oneGB, twoGB, fourGB
    public var id: String { rawValue }

    public var code: Int {
        switch self {
        case .auto: 0
        case .halfGB: 1
        case .oneGB: 2
        case .twoGB: 3
        case .fourGB: 5
        }
    }

    public init?(code: Int) {
        guard let match = Self.allCases.first(where: { $0.code == code }) else { return nil }
        self = match
    }

    public var title: String {
        switch self {
        case .auto: "Auto"
        case .halfGB: "0.5 GB"
        case .oneGB: "1 GB"
        case .twoGB: "2 GB"
        case .fourGB: "4 GB"
        }
    }
}

/// How many idle services to disable.
public enum ServiceLevel: String, CaseIterable, Codable, Sendable, Identifiable {
    case basic, standard, extended
    public var id: String { rawValue }

    public static let baseUnits = [
        "bluetooth.service", "cups.service", "cups.socket", "cups-browsed.service",
        "snapd.service", "snapd.socket", "snapd.seeded.service", "snapd.snap-repair.timer",
    ]
    public static let dashboardUnits = ["dgx-dashboard.service", "dgx-dashboard-admin.service"]
    public static let extraUnits = ["avahi-daemon.service", "avahi-daemon.socket", "ModemManager.service", "apport.service"]
    /// Every unit any level may touch; Reset and status cover all of them.
    public static let allUnits = baseUnits + dashboardUnits + extraUnits

    public func units(keepDashboard: Bool) -> [String] {
        var units = Self.baseUnits
        if self != .basic && !keepDashboard { units += Self.dashboardUnits }
        if self == .extended { units += Self.extraUnits }
        return units
    }

    public var title: String { rawValue.capitalized }

    public var detail: String {
        switch self {
        case .basic: "Bluetooth, printing and snaps"
        case .standard: "Basic plus DGX Dashboard"
        case .extended: "Standard plus Avahi, ModemManager and apport"
        }
    }
}

/// When fwupd refreshes its firmware metadata.
public enum FirmwareRefresh: Hashable, Codable, Sendable {
    case vendor
    case daily(hour: Int, minute: Int)

    /// Parses `vendor` or `HH:MM`.
    public init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespaces).lowercased()
        if text == "vendor" { self = .vendor; return }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let hour = Int(parts[0]), let minute = Int(parts[1]), (0...23).contains(hour), (0...59).contains(minute)
        else { return nil }
        self = .daily(hour: hour, minute: minute)
    }

    public var isValid: Bool {
        if case let .daily(hour, minute) = self { return (0...23).contains(hour) && (0...59).contains(minute) }
        return true
    }

    /// `vendor` or `HH:MM`.
    public var text: String {
        switch self {
        case .vendor: "vendor"
        case let .daily(hour, minute): String(format: "%02d:%02d", hour, minute)
        }
    }
}

public struct PlanIssue: Hashable, Sendable, Identifiable {
    public enum Severity: Sendable { case error, warning }
    public var severity: Severity
    public var tweak: Tweak?
    public var message: String
    public var id: String { "\(tweak?.rawValue ?? "plan"):\(message)" }
}

public struct PlanValidationError: LocalizedError, Sendable {
    public var issues: [PlanIssue]
    public var errorDescription: String? { issues.map(\.message).joined(separator: "\n") }
}

/// The tweaks to apply and their parameters.
public struct TuningPlan: Hashable, Codable, Sendable {
    public static let cpuRange = 1378...3900
    /// Below this the Cortex-X925 cap pushes hot threads onto the A725 E-cores.
    public static let cpuForceThreshold = 2808
    public static let gpuRange = 1800...3003
    public static let minFreeRange = 128...4096
    public static let watermarkRange = 10...500
    public static let readaheadRange = 128...32768

    public static let cpuPresets: [ClockCap] = [.mhz(2808), .mhz(3000), .mhz(3200), .mhz(3400), .mhz(3900), .uncapped]
    public static let gpuPresets: [ClockCap] = [.mhz(1800), .mhz(2000), .mhz(2200), .mhz(2400), .mhz(2600), .mhz(3003), .uncapped]
    public static let minFreePresets = [256, 512, 1024, 2048]
    public static let readaheadPresets = [1024, 4096, 8192, 16384, 32768]

    public static let recommendedCPU = ClockCap.mhz(3000)
    public static let recommendedGPU = ClockCap.mhz(2200)
    public static let recommendedMinFree = 512
    public static let recommendedWatermark = 100
    public static let recommendedReadahead = 8192
    public static let recommendedServices = ServiceLevel.standard

    public var tweaks: Set<Tweak>
    public var cpu: ClockCap = recommendedCPU
    public var governor: CPUGovernor = .schedutil
    /// Allows CPU caps below 2808 MHz.
    public var force = false
    public var gpu: ClockCap = recommendedGPU
    public var minFreeMB = recommendedMinFree
    public var watermark = recommendedWatermark
    public var readaheadKB = recommendedReadahead
    /// Block device for read-ahead such as `nvme0n1`; empty picks the root disk.
    public var disk = ""
    public var display: DisplayReservation = .halfGB
    public var services: ServiceLevel = recommendedServices
    /// Keeps the graphical boot target: headless is skipped.
    public var keepDesktop = false
    /// Leaves DGX Dashboard enabled.
    public var keepDashboard = false
    public var firmwareRefresh: FirmwareRefresh = .daily(hour: 6, minute: 0)
    /// Runs even when the node isn't recognised as a GB10 system.
    public var allowNonGB10 = false

    public init(tweaks: Set<Tweak>) {
        self.tweaks = tweaks
    }

    /// Low-impact baseline: time and storage.
    public static let baseline = TuningPlan(tweaks: [.time, .storage])
    /// The full recommended setup (firmware is never part of it).
    public static let recommended = TuningPlan(tweaks: Set(Tweak.allCases))

    /// Tweaks that will run, in apply order (headless is skipped while keeping the desktop).
    public var orderedTweaks: [Tweak] {
        Tweak.allCases.filter { tweaks.contains($0) && !(keepDesktop && $0 == .headless) }
    }

    /// Services the plan disables.
    public var serviceUnits: [String] { services.units(keepDashboard: keepDashboard) }

    public static func isValidDiskName(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-")
        }
    }

    /// Bounds and consistency checks for the selected tweaks.
    public func validate() -> [PlanIssue] {
        var issues: [PlanIssue] = []
        func error(_ tweak: Tweak?, _ message: String) { issues.append(PlanIssue(severity: .error, tweak: tweak, message: message)) }
        func warning(_ tweak: Tweak?, _ message: String) { issues.append(PlanIssue(severity: .warning, tweak: tweak, message: message)) }

        let selected = orderedTweaks
        if selected.isEmpty { error(nil, "Select at least one tweak.") }
        if keepDesktop && tweaks.contains(.headless) {
            warning(.headless, "Headless boot is skipped because Keep desktop is on.")
        }
        if selected.contains(.cpu), case let .mhz(mhz) = cpu {
            if !Self.cpuRange.contains(mhz) {
                error(.cpu, "CPU cap must be Uncapped or \(Self.cpuRange.lowerBound)–\(Self.cpuRange.upperBound) MHz.")
            } else if mhz < Self.cpuForceThreshold {
                if force {
                    warning(.cpu, "Below \(Self.cpuForceThreshold) MHz hot threads can migrate to E-cores.")
                } else {
                    error(.cpu, "A CPU cap below \(Self.cpuForceThreshold) MHz can shift hot threads to E-cores; turn on Force if intentional.")
                }
            }
        }
        if selected.contains(.gpu), case let .mhz(mhz) = gpu, !Self.gpuRange.contains(mhz) {
            error(.gpu, "GPU cap must be Uncapped or \(Self.gpuRange.lowerBound)–\(Self.gpuRange.upperBound) MHz.")
        }
        if selected.contains(.memory) {
            if !Self.minFreeRange.contains(minFreeMB) {
                error(.memory, "Memory reserve must be \(Self.minFreeRange.lowerBound)–\(Self.minFreeRange.upperBound) MiB.")
            }
            if !Self.watermarkRange.contains(watermark) {
                error(.memory, "Watermark scale must be \(Self.watermarkRange.lowerBound)–\(Self.watermarkRange.upperBound).")
            }
        }
        if selected.contains(.storage) {
            if !Self.readaheadRange.contains(readaheadKB) {
                error(.storage, "Read-ahead must be \(Self.readaheadRange.lowerBound)–\(Self.readaheadRange.upperBound) KiB.")
            }
            if !disk.isEmpty && !Self.isValidDiskName(disk) {
                error(.storage, "Disk must be a block device name such as nvme0n1 (letters, digits, _ and -).")
            }
        }
        if selected.contains(.display) && keepDesktop && display == .halfGB {
            warning(.display, "With a local desktop, Auto is the recommended display reservation.")
        }
        if selected.contains(.services) && !firmwareRefresh.isValid {
            error(.services, "Firmware refresh time must be HH:MM or the vendor schedule.")
        }
        return issues
    }

    public var errors: [PlanIssue] { validate().filter { $0.severity == .error } }
    public var isValid: Bool { errors.isEmpty }

    /// Human-readable value of a tweak's parameters.
    public func valueDescription(_ tweak: Tweak) -> String {
        switch tweak {
        case .time: "chrony, rtcsync off"
        case .cpu: cpu == .uncapped ? "Uncapped" : "\(cpu.label) · \(governor.rawValue)"
        case .gpu: gpu.label
        case .memory: "\(minFreeMB) MiB reserve · watermark \(watermark)"
        case .oom: "TERM 5 % · KILL 3 %"
        case .storage: "\(readaheadKB) KiB" + (disk.isEmpty ? " · root disk" : " · \(disk)")
        case .display: display.title
        case .headless: "multi-user.target"
        case .services: "\(services.title)" + (keepDashboard ? " · keep dashboard" : "") + " · fwupd \(firmwareRefresh.text)"
        }
    }

    /// One-line description of the run, for previews and run history.
    public var summary: String {
        orderedTweaks.map { "\($0.rawValue) (\(valueDescription($0)))" }.joined(separator: ", ")
    }
}
