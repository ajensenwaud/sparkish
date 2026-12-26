import Foundation
import Testing
@testable import SparkishCore

@Suite struct ManagementTests {
    // MARK: Plan validation

    private func plan(_ tweaks: Set<Tweak>, _ change: (inout TuningPlan) -> Void = { _ in }) -> TuningPlan {
        var plan = TuningPlan(tweaks: tweaks)
        change(&plan)
        return plan
    }

    private func errorTweaks(_ plan: TuningPlan) -> [Tweak?] { plan.errors.map(\.tweak) }

    @Test func recommendedAndBaselinePlansAreValid() {
        #expect(TuningPlan.recommended.isValid)
        #expect(TuningPlan.baseline.isValid)
        #expect(TuningPlan.baseline.orderedTweaks == [.time, .storage])
        #expect(TuningPlan.recommended.orderedTweaks == Tweak.allCases)
    }

    @Test func emptyPlanIsRejected() {
        #expect(!plan([]).isValid)
        // Keep desktop removes headless, leaving nothing to run.
        let headlessOnly = plan([.headless]) { $0.keepDesktop = true }
        #expect(headlessOnly.orderedTweaks.isEmpty)
        #expect(!headlessOnly.isValid)
        #expect(headlessOnly.validate().contains { $0.severity == .warning && $0.tweak == .headless })
    }

    @Test func cpuBoundsAndForceRule() {
        #expect(errorTweaks(plan([.cpu]) { $0.cpu = .mhz(1377); $0.force = true }) == [.cpu])
        #expect(errorTweaks(plan([.cpu]) { $0.cpu = .mhz(3901) }) == [.cpu])
        #expect(plan([.cpu]) { $0.cpu = .mhz(3900) }.isValid)
        #expect(plan([.cpu]) { $0.cpu = .mhz(2808) }.isValid)
        #expect(plan([.cpu]) { $0.cpu = .uncapped }.isValid)
        // Below 2808 MHz needs Force, and then only warns.
        #expect(errorTweaks(plan([.cpu]) { $0.cpu = .mhz(2807) }) == [.cpu])
        let forced = plan([.cpu]) { $0.cpu = .mhz(1378); $0.force = true }
        #expect(forced.isValid)
        #expect(forced.validate().contains { $0.severity == .warning && $0.tweak == .cpu })
    }

    @Test func gpuMemoryStorageBounds() {
        #expect(errorTweaks(plan([.gpu]) { $0.gpu = .mhz(1799) }) == [.gpu])
        #expect(errorTweaks(plan([.gpu]) { $0.gpu = .mhz(3004) }) == [.gpu])
        #expect(plan([.gpu]) { $0.gpu = .mhz(1800) }.isValid)
        #expect(plan([.gpu]) { $0.gpu = .mhz(3003) }.isValid)
        #expect(plan([.gpu]) { $0.gpu = .uncapped }.isValid)

        #expect(errorTweaks(plan([.memory]) { $0.minFreeMB = 127 }) == [.memory])
        #expect(errorTweaks(plan([.memory]) { $0.minFreeMB = 4097 }) == [.memory])
        #expect(errorTweaks(plan([.memory]) { $0.watermark = 9 }) == [.memory])
        #expect(errorTweaks(plan([.memory]) { $0.watermark = 501 }) == [.memory])
        #expect(plan([.memory]) { $0.minFreeMB = 128; $0.watermark = 500 }.isValid)

        #expect(errorTweaks(plan([.storage]) { $0.readaheadKB = 127 }) == [.storage])
        #expect(errorTweaks(plan([.storage]) { $0.readaheadKB = 32769 }) == [.storage])
        #expect(plan([.storage]) { $0.readaheadKB = 32768; $0.disk = "nvme0n1" }.isValid)
        #expect(errorTweaks(plan([.storage]) { $0.disk = "sda; rm -rf /" }) == [.storage])
        #expect(errorTweaks(plan([.storage]) { $0.disk = "../sda" }) == [.storage])
    }

    @Test func valuesOfUnselectedTweaksAreIgnored() {
        let plan = plan([.time]) { $0.cpu = .mhz(100); $0.gpu = .mhz(99_999); $0.disk = "bad disk" }
        #expect(plan.isValid)
    }

    @Test func firmwareRefreshParsing() {
        #expect(FirmwareRefresh("06:00") == .daily(hour: 6, minute: 0))
        #expect(FirmwareRefresh("23:59") == .daily(hour: 23, minute: 59))
        #expect(FirmwareRefresh("Vendor") == .vendor)
        #expect(FirmwareRefresh("24:00") == nil)
        #expect(FirmwareRefresh("6:00") == nil)
        #expect(FirmwareRefresh("06:60") == nil)
        #expect(FirmwareRefresh.daily(hour: 7, minute: 5).text == "07:05")
        #expect(!plan([.services]) { $0.firmwareRefresh = .daily(hour: 25, minute: 0) }.isValid)
    }

    @Test func serviceLevels() {
        #expect(ServiceLevel.basic.units(keepDashboard: false) == ServiceLevel.baseUnits)
        #expect(ServiceLevel.standard.units(keepDashboard: false) == ServiceLevel.baseUnits + ServiceLevel.dashboardUnits)
        #expect(ServiceLevel.standard.units(keepDashboard: true) == ServiceLevel.baseUnits)
        #expect(ServiceLevel.extended.units(keepDashboard: true) == ServiceLevel.baseUnits + ServiceLevel.extraUnits)
    }

    // MARK: Generated scripts

    /// Runs `/bin/bash -n` on a script.
    private func syntaxCheck(_ script: String) async throws {
        let result = try await ProcessRunner.run("/bin/bash", arguments: ["-n"], input: Data(script.utf8), timeout: 20)
        #expect(result.succeeded, "bash -n: \(result.stderr)")
    }

    @Test func everyApplyAndResetScriptParses() async throws {
        for tweak in Tweak.allCases {
            for dryRun in [false, true] {
                try await syntaxCheck(try TuningScripts.apply(TuningPlan(tweaks: [tweak]), dryRun: dryRun))
                try await syntaxCheck(try TuningScripts.reset([tweak], dryRun: dryRun))
            }
        }
        try await syntaxCheck(try TuningScripts.apply(.recommended, dryRun: false))
        try await syntaxCheck(try TuningScripts.reset(Tweak.allCases, dryRun: true))
        try await syntaxCheck(TuningScripts.clean(dryRun: false))
        try await syntaxCheck(TuningScripts.firmware(dryRun: false))
        try await syntaxCheck(TuningScripts.status)
        try await syntaxCheck(TuningScripts.stop)
    }

    @Test func applyScriptCarriesValidatedParametersAndSafetyLines() throws {
        var plan = TuningPlan.recommended
        plan.cpu = .mhz(3200)
        plan.governor = .performance
        plan.gpu = .uncapped
        plan.minFreeMB = 1024
        plan.watermark = 150
        plan.readaheadKB = 16384
        plan.disk = "nvme1n1"
        plan.display = .auto
        plan.services = .extended
        plan.keepDashboard = true
        plan.firmwareRefresh = .vendor
        let script = try TuningScripts.apply(plan, dryRun: false)

        for line in ["DRY_RUN=0", "CPU_MHZ=3200", "CPU_GOVERNOR=performance", "GPU_MHZ=uncapped", "MIN_FREE_MB=1024",
                     "WATERMARK=150", "READAHEAD_KB=16384", "DISK=nvme1n1", "DISPLAY_CODE=0", "FWUPD_TIME=vendor",
                     "apply_all time cpu gpu memory oom storage display headless services"] {
            #expect(script.contains("\n\(line)\n"), "missing \(line)")
        }
        // Extended keeps the dashboard when asked: base units followed directly by the extra ones.
        let units = (ServiceLevel.baseUnits + ServiceLevel.extraUnits).joined(separator: " ")
        #expect(script.contains("\nSERVICE_UNITS=(\(units))\n"))
        // Safety: strict per-step subshells, root and lock checks, originals recorded before changes, rollback.
        #expect(script.contains("( set -euo pipefail; \"$fn\" ) &"))
        #expect(script.contains("flock -n 9"))
        #expect(script.contains("say \"error: root is required (sudo)\""))
        #expect(script.contains("trap request_stop TERM HUP INT"))
        #expect(script.contains("rollback_tweak \"$t\""))
        #expect(script.contains(TuningScripts.statePath))
        #expect(script.contains("os.chmod(folder, 0o700)"))
        #expect(script.contains("0o600"))
        // Firmware is never part of an apply.
        #expect(!script.contains("fwupdmgr upgrade"))
        // Reboot note for display and headless.
        #expect(script.contains("note 'Display Memory and Headless Boot take effect after the next reboot'"))
        // Services are disabled, never masked; packages never purged.
        #expect(!script.contains("systemctl mask"))
        #expect(!script.contains("apt-get purge") && !script.contains("apt-get remove"))
    }

    @Test func eachTweakRecordsOriginalsBeforeChanging() throws {
        let expectations: [Tweak: [String]] = [
            .time: ["remember_unit time systemd-timesyncd.service", "remember_file time chrony_conf", "run systemctl restart chrony.service"],
            .cpu: ["remember cpu \"policy:", "write_file \"$CPU_HELPER\" 755", "ExecStart=$CPU_HELPER $CPU_MHZ $CPU_GOVERNOR",
                   "run systemctl restart \"$CPU_UNIT\""],
            .gpu: ["remember gpu clocks unlocked", "ExecStart=$smi -lgc 0,$GPU_MHZ", "ExecStop=-$smi -rgc"],
            .memory: ["remember memory \"sysctl:$key\"", "remember_file memory dropin", "vm.min_free_kbytes=$((MIN_FREE_MB * 1024))",
                      "run sysctl -w vm.watermark_boost_factor=0"],
            .oom: ["remember_unit oom earlyoom.service", "apt_install earlyoom", "EARLYOOM_ARGS=\"%s\""],
            .storage: ["remember storage \"readahead:$dev\"", "put \"$READAHEAD_KB\" \"$sysfs\"",
                       "ATTR{queue/read_ahead_kb}=\"$READAHEAD_KB\""],
            .display: ["remember display mode", "write_display_request \"$DISPLAY_CODE\""],
            .headless: ["remember headless default_target", "run systemctl set-default multi-user.target"],
            .services: ["remember_unit services \"$unit\"", "try systemctl disable --now \"$unit\"", "OnCalendar=*-*-* $FWUPD_TIME:00"],
        ]
        for (tweak, needles) in expectations {
            let script = try TuningScripts.apply(TuningPlan(tweaks: [tweak]), dryRun: false)
            for needle in needles { #expect(script.contains(needle), "\(tweak): missing \(needle)") }
            // Rollback needs the tweak's reset function in the same script.
            #expect(script.contains("reset_\(tweak.rawValue)() {"))
        }
    }

    @Test func persistenceIsNamedSparkish() {
        for path in [TuningScripts.cpuUnit, TuningScripts.cpuHelper, TuningScripts.gpuUnit, TuningScripts.memoryDropIn,
                     TuningScripts.readaheadRule, TuningScripts.fwupdDropIn] {
            #expect((path as NSString).lastPathComponent.contains("sparkish-"), "\(path)")
        }
    }

    @Test func resetScriptRestoresAndForgets() throws {
        let script = try TuningScripts.reset([.services, .cpu, .memory], dryRun: false)
        #expect(script.contains("\nreset_all services memory cpu\n"))
        #expect(script.contains("forget \"$t\""))
        #expect(script.contains("restore_owned_file memory dropin \"$MEMORY_DROPIN\""))
        #expect(script.contains("remove_file \"/etc/systemd/system/$CPU_UNIT\""))
        #expect(!script.contains("apply_cpu() {"))
        #expect(throws: PlanValidationError.self) { try TuningScripts.reset([], dryRun: false) }
    }

    @Test func invalidPlanProducesNoScript() {
        #expect(throws: PlanValidationError.self) {
            try TuningScripts.apply(TuningPlan(tweaks: [.cpu]) { $0.cpu = .mhz(2000) }, dryRun: true)
        }
    }

    @Test func dryRunExecutesWithoutChangingAnything() async throws {
        var plan = TuningPlan(tweaks: [.memory, .headless, .gpu])
        plan.allowNonGB10 = true
        let script = try TuningScripts.apply(plan, dryRun: true)
        #expect(script.contains("\nDRY_RUN=1\n"))
        let result = try await ProcessRunner.run("/bin/bash", arguments: ["-c", script], timeout: 60)
        let output = result.stdout
        #expect(result.status == 0, "\(output)\n\(result.stderr)")
        #expect(output.contains("Dry run: every command is printed and nothing is changed."))
        #expect(output.contains("==> [1/3] gpu: GPU Clock Cap"))
        #expect(output.contains("+ sysctl -w vm.min_free_kbytes=524288"))
        #expect(output.contains("+ write /etc/sysctl.d/99-sparkish-memory.conf (mode 644)"))
        #expect(output.contains("    | vm.watermark_scale_factor=100"))
        #expect(output.contains("+ systemctl set-default multi-user.target"))
        #expect(output.contains("+ record original memory.sysctl:vm.min_free_kbytes"))
        #expect(output.contains("==> dry run complete: nothing was changed"))
    }

    @Test func failingStepStopsTheRun() async throws {
        // On a Mac there is no root disk in /sys/block, so storage fails and headless never runs.
        var plan = TuningPlan(tweaks: [.storage, .headless])
        plan.allowNonGB10 = true
        let script = try TuningScripts.apply(plan, dryRun: true)
        let result = try await ProcessRunner.run("/bin/bash", arguments: ["-c", script], timeout: 60)
        #expect(result.status == 1)
        #expect(result.stdout.contains("error: storage failed"))
        #expect(result.stdout.contains("==> stopped after a failure"))
        #expect(!result.stdout.contains("set-default"))
    }

    @Test func stopRequestFinishesTheCurrentStepThenStops() async throws {
        let script = "DRY_RUN=1\n" + TuningScripts.constants + TuningScripts.library + TuningScripts.stateHelper
            + TuningScripts.titles + TuningScripts.runner + """
            apply_slow() { sleep 1; say slow-done; }
            apply_next() { say next-ran; }
            trap request_stop TERM HUP INT
            ( sleep 0.3; kill -TERM $$ ) &
            apply_all slow next
            say finished
            """
        let result = try await ProcessRunner.run("/bin/bash", arguments: ["-c", script], timeout: 30)
        #expect(result.status == 130, "\(result.stdout)\n\(result.stderr)")
        #expect(result.stdout.contains("!! stop requested"))
        #expect(result.stdout.contains("slow-done"))
        #expect(result.stdout.contains("==> stopped on request"))
        #expect(!result.stdout.contains("next-ran"))
        #expect(!result.stdout.contains("finished"))
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
    func failureRollsBackOnlyWhatThisRunBroughtUnderManagement() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sparkish-rollback-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = "DRY_RUN=0\n" + TuningScripts.constants + "SPARKISH_STATE=\(shellQuote(dir.path + "/state.json"))\n"
            + TuningScripts.library + TuningScripts.stateHelper + TuningScripts.titles + TuningScripts.runner + """
            remember c key before-this-run
            apply_c() { say apply-c; }
            apply_a() { remember a key original; say apply-a; }
            apply_b() { remember b key original; false; say unreachable; }
            reset_a() { say reset-a; }
            reset_b() { say reset-b; }
            reset_c() { say reset-c; }
            trap 'say "managed=$(state managed)"' EXIT
            apply_all c a b
            """
        let result = try await ProcessRunner.run("/bin/bash", arguments: ["-c", script], timeout: 30)
        let output = result.stdout
        #expect(result.status == 1, "\(output)\n\(result.stderr)")
        #expect(output.contains("error: b failed (exit 1)"))
        #expect(!output.contains("unreachable"))
        // The failed tweak first, then this run's new tweaks in reverse; previously managed ones stay.
        let resets = output.split(separator: "\n").filter { $0.hasPrefix("reset-") }
        #expect(resets == ["reset-b", "reset-a"])
        #expect(output.contains("note: c was already managed by Sparkish before this run"))
        #expect(output.contains("managed=c"))
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
    func stateFileKeepsFirstOriginalsAndRestoresFiles() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sparkish-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let statePath = dir.appendingPathComponent("state/state.json").path
        let file = dir.appendingPathComponent("conf").path
        let absent = dir.appendingPathComponent("absent").path
        let script = "DRY_RUN=0\nSPARKISH_STATE=\(shellQuote(statePath))\nsay() { printf '%s\\n' \"$*\"; }\n"
            + "unit_exists() { return 1; }\nremove_file() { rm -f -- \"$1\"; }\n"
            + TuningScripts.stateHelper + """
            remember cpu policy:policy0 '3900000 1378000 schedutil'
            remember cpu policy:policy0 '3000000 1378000 performance'
            echo "got=$(recall cpu policy:policy0)"
            recall cpu policy:missing; echo "missing=$?"
            printf 'original\\n' > \(shellQuote(file))
            remember_file memory dropin \(shellQuote(file))
            remember_file memory other \(shellQuote(absent))
            printf 'changed\\n' > \(shellQuote(file))
            touch \(shellQuote(absent))
            restore_owned_file memory dropin \(shellQuote(file))
            restore_owned_file memory other \(shellQuote(absent))
            echo "content=$(cat \(shellQuote(file)))"
            if [ -e \(shellQuote(absent)) ]; then echo absent=present; else echo absent=removed; fi
            echo "managed=$(state managed)"
            state has cpu && echo has-cpu
            forget cpu
            echo "managed=$(state managed)"
            """
        let result = try await ProcessRunner.run("/bin/bash", arguments: ["-c", script], timeout: 30)
        let output = result.stdout
        #expect(result.status == 0, "\(output)\n\(result.stderr)")
        #expect(output.contains("got=3900000 1378000 schedutil"))
        #expect(output.contains("already recorded; keeping it"))
        #expect(output.contains("missing=1"))
        #expect(output.contains("content=original"))
        #expect(output.contains("absent=removed"))
        #expect(output.contains("managed=cpu,memory"))
        #expect(output.contains("has-cpu"))
        #expect(output.contains("managed=memory"))
        let attributes = try FileManager.default.attributesOfItem(atPath: statePath)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        let folder = try FileManager.default.attributesOfItem(atPath: (statePath as NSString).deletingLastPathComponent)
        #expect((folder[.posixPermissions] as? Int) == 0o700)
    }

    // MARK: Status parsing

    static let statusFixture = """
    sparkish.status=1
    platform.gb10=1
    platform.description=NVIDIA DGX Spark NVIDIA NVIDIA GB10
    platform.hostname=spark-a
    platform.kernel=6.11.0-1016-nvidia
    state.readable=1
    state.managed=cpu,memory,time
    time.chrony=active
    time.timesyncd=missing
    time.rtcsync=off
    time.sta_unsync=1
    cpu.policy=policy0 2808000 2808000 338000 schedutil
    cpu.policy=policy5 3900000 3000000 338000 schedutil
    cpu.policy=policy10 2808000 2808000 338000 schedutil
    cpu.policy=policy15 3900000 3000000 338000 schedutil
    cpu.unit=enabled active
    cpu.unit_cap=3000 schedutil
    gpu.query=NVIDIA GB10, 2405, 3003, 47, 11.62
    gpu.unit=absent
    memory.min_free_kbytes=524288
    memory.watermark_scale_factor=100
    memory.watermark_boost_factor=0
    memory.dropin=present
    memory.available_mib=118230
    memory.total_mib=124546
    oom.installed=0
    oom.service=missing
    storage.device=nvme0n1
    storage.readahead_kb=128
    storage.rule=absent
    display.status=7 0 0 0 0 0 6 0 0
    display.request=7 0 0 0 1
    headless.default_target=graphical.target
    services.unit=bluetooth.service enabled active
    services.unit=cups.service disabled inactive
    services.unit=snapd.service enabled active
    services.fwupd_timer=enabled active
    services.fwupd_time=vendor
    foreign=/etc/systemd/system/dgxgb10-gpu.service
    sparkish.end=1
    """

    @Test func parsesStatusOutput() throws {
        let snapshot = try TuningStatusParser.parse(Self.statusFixture)
        #expect(snapshot.isGB10 == true)
        #expect(snapshot.hostname == "spark-a")
        #expect(snapshot.managed == [.cpu, .memory, .time])
        #expect(snapshot.chrony == "active")
        #expect(snapshot.timesyncd == nil)
        #expect(snapshot.rtcWritesDisarmed == true)
        #expect(snapshot.cpuPolicies.count == 4)
        #expect(snapshot.cpuPolicies.filter(\.isPerformanceCore).map(\.name) == ["policy5", "policy15"])
        #expect(snapshot.cpuUnit == UnitState(enabled: "enabled", active: "active"))
        #expect(snapshot.cpuUnitCapMHz == 3000)
        #expect(snapshot.gpuName == "NVIDIA GB10")
        #expect(snapshot.gpuClockMHz == 2405)
        #expect(snapshot.gpuMaxClockMHz == 3003)
        #expect(snapshot.gpuPowerWatts == 11.62)
        #expect(snapshot.gpuUnit == nil)
        #expect(snapshot.minFreeKB == 524_288)
        #expect(snapshot.memoryDropIn)
        #expect(!snapshot.earlyoomInstalled)
        #expect(snapshot.storageDevice == "nvme0n1")
        #expect(snapshot.readaheadKB == 128)
        #expect(snapshot.ruleDevice == nil)
        #expect(snapshot.displayMode == 0)
        #expect(snapshot.displaySizeMiB == 1536)
        #expect(snapshot.displayRequest == 1)
        #expect(snapshot.defaultTarget == "graphical.target")
        #expect(snapshot.services.count == 3)
        #expect(snapshot.services[1].state.isOff)
        #expect(snapshot.fwupdTime == "vendor")
        #expect(snapshot.foreignFiles == ["/etc/systemd/system/dgxgb10-gpu.service"])
    }

    @Test func statusRowsCompareWithThePlan() throws {
        let snapshot = try TuningStatusParser.parse(Self.statusFixture)
        var plan = TuningPlan(tweaks: [.time, .cpu, .gpu, .memory, .storage, .display, .services])
        plan.cpu = .mhz(3000)
        let rows = Dictionary(uniqueKeysWithValues: snapshot.statuses(for: plan).map { ($0.tweak, $0) })
        #expect(rows.count == Tweak.allCases.count)
        #expect(rows[.time]?.state == .applied)
        #expect(rows[.time]?.managed == true)
        #expect(rows[.cpu]?.state == .applied)
        #expect(rows[.cpu]?.matchesPlan == true)
        #expect(rows[.cpu]?.current == "3000 MHz · schedutil")
        #expect(rows[.gpu]?.state == .stock)
        #expect(rows[.gpu]?.notes.contains("sparktuner file present: /etc/systemd/system/dgxgb10-gpu.service") == true)
        #expect(rows[.memory]?.state == .applied)
        #expect(rows[.oom]?.state == .stock)
        #expect(rows[.storage]?.state == .stock)
        // Display: 0.5 GB requested for the next boot, which is what the plan wants.
        #expect(rows[.display]?.state == .applied)
        #expect(rows[.display]?.notes.first == "Next boot: 0.5 GB (reboot pending).")
        #expect(rows[.headless]?.state == .stock)
        #expect(rows[.headless]?.matchesPlan == nil)
        #expect(rows[.services]?.state == .differs)
        #expect(rows[.services]?.notes.first?.contains("bluetooth.service") == true)

        plan.cpu = .mhz(3400)
        let differing = snapshot.statuses(for: plan).first { $0.tweak == .cpu }
        #expect(differing?.state == .differs)
        #expect(differing?.matchesPlan == false)
        // Not selected: tuned shows as applied, with no plan comparison.
        plan.tweaks.remove(.cpu)
        let unselected = snapshot.statuses(for: plan).first { $0.tweak == .cpu }
        #expect(unselected?.state == .applied)
        #expect(unselected?.matchesPlan == nil)
    }

    @Test func unprivilegedStatusLeavesManagedUnknown() throws {
        let text = Self.statusFixture.replacingOccurrences(of: "state.readable=1\nstate.managed=cpu,memory,time\n",
                                                           with: "state.readable=0\n")
        let snapshot = try TuningStatusParser.parse(text)
        #expect(snapshot.managed == nil)
        #expect(snapshot.statuses(for: .baseline).allSatisfy { $0.managed == nil })
    }

    @Test func rejectsOutputWithoutStatusMarker() {
        #expect(throws: TuningStatusError.self) { try TuningStatusParser.parse("bash: line 1: python3: command not found\n") }
    }

    // MARK: apt and power

    @Test func parsesAptUpgradableList() {
        let text = """
        Listing... Done
        libnvidia-compute-580/noble-updates 580.95.05-0ubuntu1 arm64 [upgradable from: 580.82.07-0ubuntu1]
        openssl/noble-updates,noble-security 3.0.13-0ubuntu3.6 arm64 [upgradable from: 3.0.13-0ubuntu3.5]
        tzdata/noble-updates 2025b-0ubuntu0.24.04.1 all [upgradable from: 2025a-0ubuntu0.24.04]
        """
        let packages = AptParser.upgradable(text)
        #expect(packages.map(\.name) == ["libnvidia-compute-580", "openssl", "tzdata"])
        #expect(packages[0].newVersion == "580.95.05-0ubuntu1")
        #expect(packages[0].currentVersion == "580.82.07-0ubuntu1")
        #expect(packages[0].architecture == "arm64")
        #expect(!packages[0].isSecurity)
        #expect(packages[1].suites == ["noble-updates", "noble-security"])
        #expect(packages[1].isSecurity)
        #expect(packages[2].architecture == "all")
        #expect(AptParser.upgradable("Listing... Done\n").isEmpty)
    }

    @Test func powerActionAcceptsDroppedConnection() {
        #expect(PowerAction.accepted(CommandResult(status: 0, stdout: "", stderr: "")))
        #expect(PowerAction.accepted(CommandResult(status: 255, stdout: "",
                                                   stderr: "Connection to spark-a closed by remote host.")))
        #expect(!PowerAction.accepted(CommandResult(status: 255, stdout: "", stderr: "ssh: connect to host spark-a port 22: Connection refused")))
        #expect(!PowerAction.accepted(CommandResult(status: 1, stdout: "", stderr: "sudo: a password is required")))
    }

    @Test func runRecordRoundTrips() throws {
        var run = ManagementRun(nodeID: UUID(), nodeName: "spark-a", action: .apply, tweaks: [.cpu],
                                commandLine: "apply cpu", script: "true", dryRun: true)
        run.exitStatus = 0
        run.duration = 3.5
        run.outputTail = ["==> done"]
        let decoded = try JSONDecoder().decode(ManagementRun.self, from: JSONEncoder().encode(run))
        #expect(decoded == run)
        #expect(decoded.succeeded)
        #expect(decoded.title == "Apply (dry run) on spark-a")
    }
}

private extension TuningPlan {
    init(tweaks: Set<Tweak>, _ change: (inout TuningPlan) -> Void) {
        self.init(tweaks: tweaks)
        change(&self)
    }
}
