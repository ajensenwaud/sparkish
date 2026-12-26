import Foundation

/// A systemd unit's `is-enabled` / `is-active` pair.
public struct UnitState: Sendable, Hashable {
    public var enabled: String
    public var active: String

    /// Disabled (or masked) and not running.
    public var isOff: Bool { ["disabled", "masked"].contains(enabled) && active != "active" }

    /// Parses `"enabled active"`; `absent` and empty text give nil.
    init?(_ text: String) {
        let parts = text.split(separator: " ").map(String.init)
        guard parts.count == 2 else { return nil }
        enabled = parts[0]
        active = parts[1]
    }

    public init(enabled: String, active: String) {
        self.enabled = enabled
        self.active = active
    }
}

public struct CPUPolicyState: Sendable, Hashable {
    public var name: String
    public var hardwareMaxKHz: Int
    public var scalingMaxKHz: Int
    public var scalingMinKHz: Int
    public var governor: String

    /// Cortex-X925 P-core policies run above 3.0 GHz; the A725 E-cores top out at 2.808 GHz.
    public var isPerformanceCore: Bool { hardwareMaxKHz > 3_000_000 }
}

public struct ServiceUnitState: Sendable, Hashable {
    public var name: String
    public var state: UnitState
}

/// Everything the read-only status script reports about a node's tuning.
public struct TuningSnapshot: Sendable, Hashable {
    public var raw: String
    public var date = Date()

    public var platform: String?
    public var isGB10: Bool?
    public var hostname: String?
    public var kernel: String?
    /// Tweaks with recorded originals; nil when the state file needs root to read.
    public var managed: Set<Tweak>?

    public var chrony: String?
    public var timesyncd: String?
    /// `on`, `off`, or `missing` (no chrony configuration).
    public var rtcsync: String?
    public var rtcWritesDisarmed: Bool?

    public var cpuPolicies: [CPUPolicyState] = []
    public var cpuUnit: UnitState?
    public var cpuUnitCapMHz: Int?
    public var cpuUnitGovernor: String?

    public var gpuName: String?
    public var gpuClockMHz: Int?
    public var gpuMaxClockMHz: Int?
    public var gpuTemperature: Double?
    public var gpuPowerWatts: Double?
    public var gpuUnit: UnitState?
    public var gpuUnitCapMHz: Int?

    public var minFreeKB: Int?
    public var watermarkScale: Int?
    public var watermarkBoost: Int?
    public var memoryDropIn = false
    public var memoryAvailableMiB: Int?
    public var memoryTotalMiB: Int?

    public var earlyoomInstalled = false
    public var earlyoomService: String?
    public var earlyoomArgs: String?
    public var earlyoomManaged = false

    public var storageDevice: String?
    public var readaheadKB: Int?
    public var ruleDevice: String?
    public var ruleReadaheadKB: Int?

    /// Current UEFI display reservation mode code and size.
    public var displayMode: Int?
    public var displaySizeMiB: Int?
    /// Mode requested for the next boot.
    public var displayRequest: Int?

    public var defaultTarget: String?

    public var services: [ServiceUnitState] = []
    public var fwupdTimer: UnitState?
    /// `HH:MM` from Sparkish's drop-in, or `vendor`.
    public var fwupdTime: String?

    /// sparktuner files present on the node.
    public var foreignFiles: [String] = []
}

public enum TuningStatusError: LocalizedError, Sendable {
    case unrecognised(String)

    public var errorDescription: String? {
        switch self {
        case let .unrecognised(output):
            let tail = output.split(separator: "\n").suffix(3).joined(separator: " ")
            return "The status script returned no readable status" + (tail.isEmpty ? "." : ": \(tail)")
        }
    }
}

extension TuningScripts {
    /// Read-only status probe. Prints one `key=value` per line; keys may repeat (`cpu.policy`, `services.unit`, `foreign`).
    public static let status: String = "# Sparkish System Management: status (read-only)\nexport LC_ALL=C\n"
        + constants + probes + stateHelper + #"""

    # ---- status
    kv() { printf '%s=%s\n' "$1" "$(printf '%s' "$2" | tr '\n\r\t' '   ')"; }
    svc_active() { if unit_exists "$1"; then systemctl is-active "$1" 2>/dev/null | head -n1; else printf 'missing'; fi; }
    unit_line() { if unit_exists "$1"; then unit_state "$1"; else printf 'absent'; fi; }

    kv sparkish.status 1
    if detect_platform; then kv platform.gb10 1; else kv platform.gb10 0; fi
    kv platform.description "${PLATFORM:-unknown}"
    kv platform.hostname "$(hostname 2>/dev/null)"
    kv platform.kernel "$(uname -r 2>/dev/null)"
    if [ "$(id -u)" -eq 0 ] || [ -r "$SPARKISH_STATE" ]; then
      kv state.readable 1
      kv state.managed "$(state managed 2>/dev/null)"
    else
      kv state.readable 0
    fi

    kv time.chrony "$(svc_active chrony.service)"
    kv time.timesyncd "$(svc_active systemd-timesyncd.service)"
    if [ -r "$CHRONY_CONF" ]; then
      if grep -Eq '^[[:space:]]*rtcsync([[:space:]]|$)' "$CHRONY_CONF"; then kv time.rtcsync on; else kv time.rtcsync off; fi
    else
      kv time.rtcsync missing
    fi
    kv time.sta_unsync "$(python3 -c 'import ctypes; b = ctypes.create_string_buffer(512); r = ctypes.CDLL(None).adjtimex(b); print("unknown" if r < 0 else (1 if int.from_bytes(b.raw[40:44], "little") & 64 else 0))' 2>/dev/null || printf unknown)"

    for p in "$CPUFREQ"/policy*; do
      if [ -r "$p/cpuinfo_max_freq" ]; then
        kv cpu.policy "${p##*/} $(cat "$p/cpuinfo_max_freq" 2>/dev/null) $(cat "$p/scaling_max_freq" 2>/dev/null) $(cat "$p/scaling_min_freq" 2>/dev/null) $(cat "$p/scaling_governor" 2>/dev/null)"
      fi
    done
    kv cpu.unit "$(unit_line "$CPU_UNIT")"
    if [ -r "/etc/systemd/system/$CPU_UNIT" ]; then
      kv cpu.unit_cap "$(sed -n 's/^ExecStart=[^ ]* \([0-9][0-9]*\) \([a-z]*\)$/\1 \2/p' "/etc/systemd/system/$CPU_UNIT" | head -n1)"
    fi

    if command -v nvidia-smi >/dev/null 2>&1; then
      kv gpu.query "$(nvidia-smi --query-gpu=name,clocks.current.graphics,clocks.max.graphics,temperature.gpu,power.draw --format=csv,noheader,nounits 2>/dev/null | head -n1)"
    else
      kv gpu.query missing
    fi
    kv gpu.unit "$(unit_line "$GPU_UNIT")"
    if [ -r "/etc/systemd/system/$GPU_UNIT" ]; then
      kv gpu.unit_cap "$(sed -n 's/^ExecStart=.*-lgc 0,\([0-9][0-9]*\).*$/\1/p' "/etc/systemd/system/$GPU_UNIT" | head -n1)"
    fi

    for key in vm.min_free_kbytes vm.watermark_scale_factor vm.watermark_boost_factor; do
      kv "memory.${key#vm.}" "$(sysctl -n "$key" 2>/dev/null)"
    done
    if [ -e "$MEMORY_DROPIN" ]; then kv memory.dropin present; else kv memory.dropin absent; fi
    kv memory.available_mib "$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null)"
    kv memory.total_mib "$(awk '/^MemTotal:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null)"

    if command -v earlyoom >/dev/null 2>&1 || [ -x /usr/bin/earlyoom ]; then kv oom.installed 1; else kv oom.installed 0; fi
    kv oom.service "$(svc_active earlyoom.service)"
    if [ -r "$EARLYOOM_DEFAULT" ]; then
      kv oom.args "$(sed -n 's/^[[:space:]]*EARLYOOM_ARGS=["]\{0,1\}\([^"]*\)["]\{0,1\}[[:space:]]*$/\1/p' "$EARLYOOM_DEFAULT" | tail -n1)"
      if grep -qxF -e "$EARLYOOM_MARK" "$EARLYOOM_DEFAULT"; then kv oom.managed 1; else kv oom.managed 0; fi
    fi

    disk=$(root_disk 2>/dev/null || true)
    if [ -n "$disk" ]; then
      kv storage.device "$disk"
      kv storage.readahead_kb "$(cat "/sys/block/$disk/queue/read_ahead_kb" 2>/dev/null)"
    else
      kv storage.device unknown
    fi
    if [ -r "$UDEV_RULE" ]; then
      kv storage.rule "$(sed -n 's/.*KERNEL=="\([^"]*\)".*read_ahead_kb}="\([0-9]*\)".*/\1 \2/p' "$UDEV_RULE" | head -n1)"
    else
      kv storage.rule absent
    fi

    kv display.status "$(efi_bytes "$DISPLAY_STATUS")"
    kv display.request "$(efi_bytes "$DISPLAY_REQUEST")"

    kv headless.default_target "$(systemctl get-default 2>/dev/null)"

    for unit in "${ALL_SERVICE_UNITS[@]}"; do
      if unit_exists "$unit"; then kv services.unit "$unit $(unit_state "$unit")"; fi
    done
    kv services.fwupd_timer "$(unit_line "$FWUPD_TIMER")"
    if [ -r "$FWUPD_DROPIN" ]; then
      kv services.fwupd_time "$(sed -n 's/^OnCalendar=\*-\*-\* \([0-9][0-9]:[0-9][0-9]\):00$/\1/p' "$FWUPD_DROPIN" | head -n1)"
    else
      kv services.fwupd_time vendor
    fi

    """# + sparktunerFiles.map { "if [ -e \(shellQuote($0.path)) ]; then kv foreign \(shellQuote($0.path)); fi\n" }.joined()
        + "kv sparkish.end 1\n"
}

public enum TuningStatusParser {
    /// Parses the status script's output.
    public static func parse(_ text: String) throws -> TuningSnapshot {
        var values: [String: [String]] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<equals]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            values[key, default: []].append(value)
        }
        guard values["sparkish.status"]?.first == "1" else { throw TuningStatusError.unrecognised(text) }

        func first(_ key: String) -> String? {
            guard let value = values[key]?.first, !value.isEmpty, value != "unknown" else { return nil }
            return value
        }
        func int(_ key: String) -> Int? { first(key).flatMap { Int($0) } }
        func flag(_ key: String) -> Bool? { first(key).flatMap { $0 == "1" ? true : $0 == "0" ? false : nil } }
        func service(_ key: String) -> String? {
            guard let value = first(key), value != "missing" else { return nil }
            return value
        }

        var snapshot = TuningSnapshot(raw: text)
        snapshot.platform = first("platform.description")
        snapshot.isGB10 = flag("platform.gb10")
        snapshot.hostname = first("platform.hostname")
        snapshot.kernel = first("platform.kernel")
        if flag("state.readable") == true {
            let names = (values["state.managed"]?.first ?? "").split(separator: ",")
            snapshot.managed = Set(names.compactMap { Tweak(rawValue: String($0)) })
        }

        snapshot.chrony = service("time.chrony")
        snapshot.timesyncd = service("time.timesyncd")
        snapshot.rtcsync = first("time.rtcsync")
        snapshot.rtcWritesDisarmed = flag("time.sta_unsync")

        snapshot.cpuPolicies = (values["cpu.policy"] ?? []).compactMap { line in
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count == 5, let hardware = Int(parts[1]), let maximum = Int(parts[2]), let minimum = Int(parts[3])
            else { return nil }
            return CPUPolicyState(name: parts[0], hardwareMaxKHz: hardware, scalingMaxKHz: maximum,
                                  scalingMinKHz: minimum, governor: parts[4])
        }
        snapshot.cpuUnit = first("cpu.unit").flatMap(UnitState.init)
        if let cap = first("cpu.unit_cap")?.split(separator: " "), cap.count == 2 {
            snapshot.cpuUnitCapMHz = Int(cap[0])
            snapshot.cpuUnitGovernor = String(cap[1])
        }

        if let query = first("gpu.query"), query != "missing" {
            let fields = query.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            func number(_ index: Int) -> Double? { fields.indices.contains(index) ? Double(fields[index]) : nil }
            snapshot.gpuName = fields.first.flatMap { $0.isEmpty ? nil : $0 }
            snapshot.gpuClockMHz = number(1).map { Int($0) }
            snapshot.gpuMaxClockMHz = number(2).map { Int($0) }
            snapshot.gpuTemperature = number(3)
            snapshot.gpuPowerWatts = number(4)
        }
        snapshot.gpuUnit = first("gpu.unit").flatMap(UnitState.init)
        snapshot.gpuUnitCapMHz = int("gpu.unit_cap")

        snapshot.minFreeKB = int("memory.min_free_kbytes")
        snapshot.watermarkScale = int("memory.watermark_scale_factor")
        snapshot.watermarkBoost = int("memory.watermark_boost_factor")
        snapshot.memoryDropIn = first("memory.dropin") == "present"
        snapshot.memoryAvailableMiB = int("memory.available_mib")
        snapshot.memoryTotalMiB = int("memory.total_mib")

        snapshot.earlyoomInstalled = flag("oom.installed") ?? false
        snapshot.earlyoomService = service("oom.service")
        snapshot.earlyoomArgs = first("oom.args")
        snapshot.earlyoomManaged = flag("oom.managed") ?? false

        snapshot.storageDevice = first("storage.device")
        snapshot.readaheadKB = int("storage.readahead_kb")
        if let rule = first("storage.rule"), rule != "absent" {
            let parts = rule.split(separator: " ")
            if parts.count == 2 {
                snapshot.ruleDevice = String(parts[0])
                snapshot.ruleReadaheadKB = Int(parts[1])
            }
        }

        let status = efiBytes(first("display.status"))
        if status.count >= 9 {
            snapshot.displayMode = status[4]
            snapshot.displaySizeMiB = status[5] | status[6] << 8 | status[7] << 16 | status[8] << 24
        }
        let request = efiBytes(first("display.request"))
        if request.count >= 5 { snapshot.displayRequest = request[4] }

        snapshot.defaultTarget = first("headless.default_target")

        snapshot.services = (values["services.unit"] ?? []).compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, let state = UnitState(parts[1]) else { return nil }
            return ServiceUnitState(name: parts[0], state: state)
        }
        snapshot.fwupdTimer = first("services.fwupd_timer").flatMap(UnitState.init)
        snapshot.fwupdTime = first("services.fwupd_time")

        snapshot.foreignFiles = values["foreign"] ?? []
        return snapshot
    }

    private static func efiBytes(_ text: String?) -> [Int] {
        (text ?? "").split(separator: " ").compactMap { Int($0) }
    }
}

/// One tweak's current state on a node, compared with the plan.
public struct TweakStatus: Sendable, Hashable, Identifiable {
    public enum State: String, Sendable {
        /// Tuned, and matching the plan when the tweak is selected.
        case applied
        /// Stock / untouched.
        case stock
        /// Tuned, but not to the plan's values.
        case differs
        /// Not enough information.
        case unknown
    }

    public var tweak: Tweak
    public var state: State
    /// Current value in words.
    public var current: String
    /// Whether Sparkish recorded originals for it; nil when the state file needs root to read.
    public var managed: Bool?
    /// Whether the node matches the plan's values for this tweak; nil when unknown.
    public var matchesPlan: Bool?
    public var notes: [String]
    public var id: Tweak { tweak }
}

extension TuningSnapshot {
    /// Display label for a UEFI display reservation code.
    public static func displayLabel(_ code: Int) -> String {
        DisplayReservation(code: code)?.title ?? "mode \(code)"
    }

    /// Per-tweak state, compared with `plan` for the tweaks it selects.
    public func statuses(for plan: TuningPlan) -> [TweakStatus] {
        let selected = Set(plan.orderedTweaks)
        return Tweak.allCases.map { tweak in
            var status = evaluate(tweak, plan: plan)
            status.managed = managed.map { $0.contains(tweak) }
            if status.managed == true && status.state == .stock {
                // Recorded originals mean Sparkish changed it, even if the live values look stock.
                status.state = .applied
            }
            if !selected.contains(tweak) { status.matchesPlan = nil }
            if selected.contains(tweak), status.state == .applied, status.matchesPlan == false { status.state = .differs }
            if !selected.contains(tweak), status.state == .differs { status.state = .applied }
            for path in foreignFiles where TuningScripts.sparktunerFiles.contains(where: { $0.path == path && $0.tweak == tweak }) {
                status.notes.append("sparktuner file present: \(path)")
            }
            return status
        }
    }

    private func status(_ tweak: Tweak, stock: Bool?, matches: Bool?, current: String, notes: [String] = []) -> TweakStatus {
        let state: TweakStatus.State
        switch stock {
        case nil: state = .unknown
        case true?: state = .stock
        case false?: state = matches == false ? .differs : .applied
        }
        return TweakStatus(tweak: tweak, state: state, current: current, managed: nil, matchesPlan: matches, notes: notes)
    }

    private func evaluate(_ tweak: Tweak, plan: TuningPlan) -> TweakStatus {
        switch tweak {
        case .time:
            guard let rtcsync else { return status(tweak, stock: nil, matches: nil, current: "Unknown") }
            if rtcsync == "missing" {
                return status(tweak, stock: true, matches: false,
                              current: "chrony not installed · timesyncd \(timesyncd ?? "missing")")
            }
            var notes: [String] = []
            if rtcsync == "off", rtcWritesDisarmed == false {
                notes.append("The kernel may still write the RTC until chrony restarts.")
            }
            let rtc = rtcWritesDisarmed.map { $0 ? "RTC writes disarmed" : "RTC writes may be armed" } ?? "RTC state unknown"
            return status(tweak, stock: rtcsync == "on",
                          matches: rtcsync == "off" && chrony == "active",
                          current: "chrony \(chrony ?? "missing") · rtcsync \(rtcsync) · \(rtc)", notes: notes)

        case .cpu:
            let cores = cpuPolicies.filter(\.isPerformanceCore)
            guard !cores.isEmpty else { return status(tweak, stock: nil, matches: nil, current: "cpufreq unavailable") }
            let uncapped = cores.allSatisfy { $0.scalingMaxKHz >= $0.hardwareMaxKHz }
            let caps = Array(Set(cores.map { $0.scalingMaxKHz / 1000 })).sorted()
            let governors = Array(Set(cpuPolicies.map(\.governor))).sorted()
            let matches: Bool = switch plan.cpu {
            case let .mhz(mhz):
                cores.allSatisfy { $0.scalingMaxKHz == mhz * 1000 } && governors == [plan.governor.rawValue]
            case .uncapped:
                uncapped && cpuUnit == nil
            }
            var notes: [String] = []
            if let cap = cpuUnitCapMHz {
                notes.append("Boot unit caps P-cores at \(cap) MHz (\(cpuUnitGovernor ?? "?")), \(cpuUnit?.active ?? "unknown").")
            }
            let capText = uncapped ? "Uncapped (\(cores[0].hardwareMaxKHz / 1000) MHz)"
                : caps.map { "\($0) MHz" }.joined(separator: " / ")
            return status(tweak, stock: cpuUnit == nil && uncapped, matches: matches,
                          current: "\(capText) · \(governors.joined(separator: ", "))", notes: notes)

        case .gpu:
            guard gpuName != nil else { return status(tweak, stock: nil, matches: nil, current: "nvidia-smi unavailable") }
            let matches: Bool = switch plan.gpu {
            case let .mhz(mhz): gpuUnitCapMHz == mhz && gpuUnit?.active == "active"
            case .uncapped: gpuUnit == nil
            }
            var notes: [String] = []
            if let clock = gpuClockMHz {
                notes.append("Now \(clock) MHz" + (gpuMaxClockMHz.map { " of \($0) MHz max" } ?? "")
                    + (gpuTemperature.map { String(format: " · %.0f °C", $0) } ?? "")
                    + (gpuPowerWatts.map { String(format: " · %.1f W", $0) } ?? ""))
            }
            if let unit = gpuUnit, unit.active != "active" { notes.append("Clock cap unit is \(unit.active).") }
            let current = gpuUnitCapMHz.map { "Capped at \($0) MHz" } ?? (gpuUnit == nil ? "Uncapped" : "Cap unit present")
            return status(tweak, stock: gpuUnit == nil, matches: matches, current: current, notes: notes)

        case .memory:
            guard let minFreeKB, let watermarkScale else { return status(tweak, stock: nil, matches: nil, current: "Unknown") }
            let matches = minFreeKB == plan.minFreeMB * 1024 && watermarkScale == plan.watermark && watermarkBoost == 0
            var notes: [String] = []
            if let available = memoryAvailableMiB {
                notes.append("\(available) MiB available" + (memoryTotalMiB.map { " of \($0) MiB" } ?? ""))
            }
            return status(tweak, stock: !memoryDropIn, matches: matches,
                          current: "\(minFreeKB / 1024) MiB reserve · watermark \(watermarkScale) · boost \(watermarkBoost.map(String.init) ?? "?")",
                          notes: notes)

        case .oom:
            guard earlyoomInstalled else {
                return status(tweak, stock: true, matches: false, current: "earlyoom not installed")
            }
            let ours = earlyoomArgs == TuningScripts.earlyoomArgs
            return status(tweak, stock: !(earlyoomManaged || ours),
                          matches: ours && earlyoomService == "active",
                          current: "earlyoom \(earlyoomService ?? "unknown") · \(earlyoomArgs ?? "default arguments")")

        case .storage:
            guard let storageDevice, let readaheadKB else {
                return status(tweak, stock: nil, matches: nil, current: "Root disk unknown")
            }
            let device = plan.disk.isEmpty ? storageDevice : plan.disk
            let matches: Bool = if device == storageDevice {
                readaheadKB == plan.readaheadKB && ruleReadaheadKB == plan.readaheadKB
            } else {
                ruleDevice == device && ruleReadaheadKB == plan.readaheadKB
            }
            var notes: [String] = []
            if let ruleDevice, let ruleReadaheadKB {
                notes.append("Boot rule sets \(ruleDevice) to \(ruleReadaheadKB) KiB.")
            }
            return status(tweak, stock: ruleDevice == nil, matches: matches,
                          current: "\(storageDevice) · \(readaheadKB) KiB", notes: notes)

        case .display:
            guard let displayMode else { return status(tweak, stock: nil, matches: nil, current: "Reservation unavailable") }
            var notes: [String] = []
            if let displayRequest, displayRequest != displayMode {
                notes.append("Next boot: \(Self.displayLabel(displayRequest)) (reboot pending).")
            }
            let effective = displayRequest ?? displayMode
            let current = Self.displayLabel(displayMode) + (displaySizeMiB.map { " · \($0) MiB reserved" } ?? "")
            return status(tweak, stock: effective == DisplayReservation.auto.code,
                          matches: effective == plan.display.code, current: current, notes: notes)

        case .headless:
            guard let defaultTarget else { return status(tweak, stock: nil, matches: nil, current: "Unknown") }
            let stock = defaultTarget == "graphical.target" || managed.map { !$0.contains(.headless) } == true
            return status(tweak, stock: stock, matches: defaultTarget == "multi-user.target", current: defaultTarget)

        case .services:
            let present = Dictionary(services.map { ($0.name, $0.state) }, uniquingKeysWith: { first, _ in first })
            let planned = plan.serviceUnits.filter { present[$0] != nil }
            let stillOn = planned.filter { present[$0]?.isOff == false }
            let offCount = services.filter(\.state.isOff).count
            let time = fwupdTime ?? "vendor"
            let fwupdMatches = fwupdTimer == nil || time == plan.firmwareRefresh.text
            var notes: [String] = []
            if !stillOn.isEmpty { notes.append("Still enabled: \(stillOn.joined(separator: ", "))") }
            if fwupdTimer == nil { notes.append("fwupd-refresh.timer not installed.") }
            return status(tweak, stock: offCount == 0 && time == "vendor",
                          matches: stillOn.isEmpty && fwupdMatches,
                          current: "\(offCount) of \(services.count) idle services off · fwupd refresh \(time)", notes: notes)
        }
    }
}
