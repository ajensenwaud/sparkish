import Foundation

/// Generates the bash scripts that tune, reset and inspect a node. Every script is self-contained and runs through
/// `bash -c` (as root via sudo, or unprivileged for dry runs and status); dynamic values are validated and quoted.
///
/// Safety model: values are validated before a script is generated; before a tweak first changes anything its original
/// values are recorded in a root-only state file (first observation wins, so repeated applies keep the true originals);
/// each tweak runs in its own `set -euo pipefail` subshell; a failing tweak is rolled back from its recorded originals,
/// as are tweaks this run brought under management; a stop request (SIGTERM to the PID in `pidPath`) finishes the
/// current step and then rolls back the same way. Persistence is named `sparkish-*`.
public enum TuningScripts {
    public static let statePath = "/var/lib/sparkish/state.json"
    public static let pidPath = "/run/sparkish-tune.pid"
    public static let lockPath = "/run/sparkish-tune.lock"
    public static let cpuUnit = "sparkish-cpu.service"
    public static let cpuHelper = "/usr/local/libexec/sparkish-cpu-cap"
    public static let gpuUnit = "sparkish-gpu.service"
    public static let memoryDropIn = "/etc/sysctl.d/99-sparkish-memory.conf"
    public static let readaheadRule = "/etc/udev/rules.d/99-sparkish-readahead.rules"
    public static let fwupdTimer = "fwupd-refresh.timer"
    public static let fwupdDropIn = "/etc/systemd/system/fwupd-refresh.timer.d/sparkish-schedule.conf"
    public static let earlyoomArgs = "-m 5,3 -s 100,100"
    public static let earlyoomMarker = "# Managed by Sparkish: SIGTERM at 5% free memory, SIGKILL at 3%, swap ignored."
    static let displayGUID = "284e19b9-235f-4aab-ae4c-190456d1bd76"

    /// Files written by sparktuner, reported by status so the two tools aren't mixed up unknowingly.
    public static let sparktunerFiles: [(path: String, tweak: Tweak)] = [
        ("/etc/systemd/system/dgxgb10-cpu.service", .cpu),
        ("/etc/systemd/system/dgxgb10-gpu.service", .gpu),
        ("/etc/systemd/system/dgxgb10-gpu-clock-cap.service", .gpu),
        ("/etc/sysctl.d/99-dgxgb10-memory.conf", .memory),
        ("/etc/udev/rules.d/99-dgxgb10-readahead.rules", .storage),
        ("/etc/systemd/system/fwupd-refresh.timer.d/10-sparktuner-schedule.conf", .services),
    ]

    public enum Kind: String, Sendable { case apply, reset, clean, firmware }

    // MARK: Public builders

    /// Applies `plan`; throws when the plan doesn't validate.
    public static func apply(_ plan: TuningPlan, dryRun: Bool) throws -> String {
        let errors = plan.errors
        guard errors.isEmpty else { throw PlanValidationError(issues: errors) }
        let tweaks = plan.orderedTweaks
        var script = header(.apply, dryRun: dryRun) + parameters(plan) + library + stateHelper
        script += tweaks.map(applyFunction).joined() + tweaks.map(resetFunction).joined()
        script += titles + runner
        let reboot = tweaks.filter(\.requiresReboot)
        script += """

        # ---- main
        preflight
        check_platform
        trap request_stop TERM HUP INT
        apply_all \(tweaks.map(\.rawValue).joined(separator: " "))
        if [ "$DRY_RUN" = 1 ]; then
          say "==> dry run complete: nothing was changed"
        else
          say \(shellQuote("==> applied: " + tweaks.map(\.rawValue).joined(separator: ", ")))
        fi

        """
        if !reboot.isEmpty {
            script += "note \(shellQuote(reboot.map(\.title).joined(separator: " and ") + " take effect after the next reboot"))\n"
        }
        return script
    }

    /// Restores `tweaks` from their recorded originals and removes Sparkish's units and files.
    public static func reset(_ tweaks: [Tweak], dryRun: Bool) throws -> String {
        let ordered = Tweak.allCases.filter(tweaks.contains)
        guard !ordered.isEmpty else {
            throw PlanValidationError(issues: [PlanIssue(severity: .error, tweak: nil, message: "Select at least one tweak to reset.")])
        }
        var script = header(.reset, dryRun: dryRun) + library + stateHelper
        script += ordered.map(resetFunction).joined() + titles + runner
        script += """

        # ---- main
        preflight
        trap request_stop TERM HUP INT
        reset_all \(ordered.reversed().map(\.rawValue).joined(separator: " "))
        say "==> reset complete\(dryRun ? " (dry run: nothing was changed)" : ""); installed packages are kept"

        """
        return script
    }

    /// Drops the page cache and compacts memory once.
    public static func clean(dryRun: Bool) -> String {
        header(.clean, dryRun: dryRun) + library + stateHelper + runner + #"""

        clean_memory() {
          say "    drop the page cache and compact memory once; the node can stall briefly"
          run sync
          put 3 /proc/sys/vm/drop_caches
          put 1 /proc/sys/vm/compact_memory
        }

        # ---- main
        preflight
        trap request_stop TERM HUP INT
        step "clean memory"
        run_step strict clean_memory
        if [ "$?" -eq 0 ]; then
          say "==> clean complete"
        else
          say "==> clean failed"
          exit 1
        fi

        """#
    }

    /// Refreshes LVFS metadata and installs firmware updates (manual only; firmware can't be rolled back).
    public static func firmware(dryRun: Bool) -> String {
        header(.firmware, dryRun: dryRun) + library + stateHelper + runner + #"""

        firmware_update() {
          if ! command -v fwupdmgr >/dev/null 2>&1; then
            if [ "$DRY_RUN" = 1 ]; then warn "fwupdmgr is not installed"; else fail "fwupdmgr is not installed"; fi
          fi
          try fwupdmgr refresh --force
          show fwupdmgr upgrade --assume-yes --no-reboot-check
          if [ "$DRY_RUN" = 0 ]; then
            local rc=0
            fwupdmgr upgrade --assume-yes --no-reboot-check || rc=$?
            case $rc in
              0) say "    firmware updates installed or scheduled" ;;
              2) say "    no firmware updates are available" ;;
              *) fail "fwupdmgr upgrade failed (exit $rc)" ;;
            esac
          fi
          note "a reboot may be needed to finish installing firmware; reboot when convenient"
          note "this is NVIDIA's LVFS path for DGX Spark; OEM GB10 systems may use their maker's firmware channel"
        }

        # ---- main
        preflight
        check_platform
        trap request_stop TERM HUP INT
        step "firmware update (cannot be rolled back)"
        run_step strict firmware_update
        if [ "$?" -eq 0 ]; then
          say "==> firmware step complete"
        else
          say "==> firmware update failed"
          exit 1
        fi

        """#
    }

    /// Asks a running tuning script to stop after its current step (then it rolls back). Run as root.
    public static let stop = """
    pid=$(cat \(pidPath) 2>/dev/null); \
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then kill -TERM "$pid" && echo "stop requested"; \
    else echo "no Sparkish tuning run is active"; fi
    """

    /// The command and the exact parameter lines an apply would run with (the rest of the script is fixed).
    public static func preview(_ plan: TuningPlan, dryRun: Bool) -> String {
        let tweaks = plan.orderedTweaks.map(\.rawValue).joined(separator: " ")
        return "\(dryRun ? "" : "sudo ")bash -c '<Sparkish apply script>'\n"
            + "DRY_RUN=\(dryRun ? 1 : 0)\n" + parameters(plan) + "apply_all \(tweaks.isEmpty ? "<nothing selected>" : tweaks)"
    }

    /// Wraps a script for an unprivileged run (dry runs, status).
    public static func unprivileged(_ script: String) -> String { "bash -c \(shellQuote(script))" }

    // MARK: Script pieces

    static func header(_ kind: Kind, dryRun: Bool) -> String {
        """
        # Sparkish System Management: \(kind.rawValue)\(dryRun ? " (dry run)" : "")
        # Recommendations from the community research collected in DGX-Spark-GB10-SystemOptimiser by 0xWhiteMage.
        set -o pipefail
        trap '' PIPE
        export LC_ALL=C
        DRY_RUN=\(dryRun ? 1 : 0)
        ALLOW_NON_GB10=0

        """ + constants
    }

    static func parameters(_ plan: TuningPlan) -> String {
        """
        ALLOW_NON_GB10=\(plan.allowNonGB10 ? 1 : 0)
        CPU_MHZ=\(shellQuote(plan.cpu.scriptValue))
        CPU_GOVERNOR=\(shellQuote(plan.governor.rawValue))
        GPU_MHZ=\(shellQuote(plan.gpu.scriptValue))
        MIN_FREE_MB=\(plan.minFreeMB)
        WATERMARK=\(plan.watermark)
        READAHEAD_KB=\(plan.readaheadKB)
        DISK=\(shellQuote(plan.disk))
        DISPLAY_CODE=\(plan.display.code)
        SERVICE_UNITS=(\(plan.serviceUnits.map(shellQuote).joined(separator: " ")))
        FWUPD_TIME=\(shellQuote(plan.firmwareRefresh.text))

        """
    }

    static let constants = """
    SPARKISH_STATE=\(statePath)
    SPARKISH_PID=\(pidPath)
    SPARKISH_LOCK=\(lockPath)
    CHRONY_CONF=/etc/chrony/chrony.conf
    CPUFREQ=/sys/devices/system/cpu/cpufreq
    CPU_UNIT=\(cpuUnit)
    CPU_HELPER=\(cpuHelper)
    GPU_UNIT=\(gpuUnit)
    MEMORY_DROPIN=\(memoryDropIn)
    EARLYOOM_DEFAULT=/etc/default/earlyoom
    EARLYOOM_ARGS=\(shellQuote(earlyoomArgs))
    EARLYOOM_MARK=\(shellQuote(earlyoomMarker))
    UDEV_RULE=\(readaheadRule)
    EFIVARS=/sys/firmware/efi/efivars
    DISPLAY_REQUEST=$EFIVARS/NvidiaDispFrmSizeRequest-\(displayGUID)
    DISPLAY_STATUS=$EFIVARS/NvidiaDispFrmStatus-\(displayGUID)
    FWUPD_TIMER=\(fwupdTimer)
    FWUPD_DROPIN=\(fwupdDropIn)
    ALL_SERVICE_UNITS=(\(ServiceLevel.allUnits.joined(separator: " ")))

    """

    /// Read-only probes shared by the tuning and status scripts.
    static let probes = #"""

    # ---- probes
    unit_exists() { systemctl cat -- "$1" >/dev/null 2>&1; }
    unit_state() {
      local enabled active
      enabled=$(systemctl is-enabled -- "$1" 2>/dev/null | head -n1 || true)
      active=$(systemctl is-active -- "$1" 2>/dev/null | head -n1 || true)
      printf '%s %s' "${enabled:-unknown}" "${active:-unknown}"
    }
    detect_platform() {
      local text='' f
      for f in /proc/device-tree/model /sys/class/dmi/id/product_name /sys/class/dmi/id/sys_vendor; do
        if [ -r "$f" ]; then text+=" $(tr -d '\000' < "$f" 2>/dev/null)"; fi
      done
      if command -v nvidia-smi >/dev/null 2>&1; then
        text+=" $(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -n1)"
      fi
      PLATFORM=$(printf '%s' "$text" | tr -s ' \n\t' '   ' | sed 's/^ //; s/ $//')
      case $(printf '%s' "$PLATFORM" | tr '[:upper:]' '[:lower:]') in
        *gb10* | *'dgx spark'* | *'ascent gx10'*) return 0 ;;
      esac
      return 1
    }
    root_disk() {
      local source parent name shorter
      source=$(findmnt -n -o SOURCE / 2>/dev/null || true)
      case $source in /dev/*) ;; *) source='' ;; esac
      if [ -n "$source" ]; then
        parent=$(lsblk -no PKNAME "$source" 2>/dev/null | head -n1 | tr -d ' ' || true)
        name=${parent:-${source##*/}}
        while [ -n "$name" ] && [ ! -e "/sys/block/$name" ]; do
          shorter=$(printf '%s' "$name" | sed -E 's/p?[0-9]+$//')
          if [ "$shorter" = "$name" ]; then break; fi
          name=$shorter
        done
        if [ -n "$name" ] && [ -e "/sys/block/$name/queue/read_ahead_kb" ]; then printf '%s\n' "$name"; return 0; fi
      fi
      for name in /sys/block/nvme*n*; do
        if [ -e "$name/queue/read_ahead_kb" ]; then printf '%s\n' "${name##*/}"; return 0; fi
      done
      return 1
    }
    efi_bytes() {
      if [ -r "$1" ]; then od -An -tu1 -v -N9 -- "$1" 2>/dev/null | tr -s ' \n' '  ' | sed 's/^ //; s/ $//'; fi
    }

    """#

    /// Output, command and file helpers for the tuning scripts.
    static let library = probes + #"""

    # ---- output and command helpers
    say() { printf '%s\n' "$*" 2>/dev/null || true; }
    step() { say "==> $*"; }
    note() { say "note: $*"; }
    warn() { say "warning: $*"; }
    fail() { say "error: $*"; return 1; }
    show() {
      local line='+' arg
      for arg in "$@"; do
        case $arg in
          '' | *[!A-Za-z0-9_./:=,+@%-]*) line+=" '$arg'" ;;
          *) line+=" $arg" ;;
        esac
      done
      say "$line"
    }
    run() {
      show "$@"
      if [ "$DRY_RUN" = 1 ]; then return 0; fi
      "$@"
    }
    try() {
      show "$@"
      if [ "$DRY_RUN" = 1 ]; then return 0; fi
      local rc=0
      "$@" || rc=$?
      if [ "$rc" -ne 0 ]; then warn "exit $rc: $*"; fi
      return 0
    }
    put() {
      say "+ echo $1 > $2"
      if [ "$DRY_RUN" = 1 ]; then return 0; fi
      printf '%s' "$1" > "$2"
    }
    put_soft() { put "$@" || warn "could not write $1 to $2"; }
    write_file() {
      local path=$1 mode=$2 content tmp
      content=$(cat; printf x)
      content=${content%x}
      say "+ write $path (mode $mode)"
      if [ "$DRY_RUN" = 1 ]; then
        printf '%s' "$content" | sed 's/^/    | /' 2>/dev/null || true
        return 0
      fi
      mkdir -p -- "$(dirname -- "$path")"
      tmp=$(mktemp -- "$path.sparkish.XXXXXX")
      printf '%s' "$content" > "$tmp"
      chmod "$mode" -- "$tmp"
      mv -f -- "$tmp" "$path"
    }
    remove_file() {
      if [ -e "$1" ] || [ -L "$1" ]; then run rm -f -- "$1"; fi
      return 0
    }
    restore_unit() {
      local unit=$1 enabled=${2%% *} active=${2##* }
      if ! unit_exists "$unit"; then return 0; fi
      case $enabled in
        enabled | enabled-runtime) try systemctl enable "$unit" ;;
        disabled) try systemctl disable "$unit" ;;
      esac
      case $active in
        active) try systemctl start "$unit" ;;
        inactive | failed) try systemctl stop "$unit" ;;
      esac
      return 0
    }
    apt_install() {
      if [ "$DRY_RUN" = 0 ] && ! command -v apt-get >/dev/null 2>&1; then fail "apt-get is required to install $*"; return 1; fi
      run env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=180 update -q
      run env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=180 -o Dpkg::Options::=--force-confdef \
        -o Dpkg::Options::=--force-confold install -y -q "$@"
    }
    display_label() {
      case $1 in
        0) printf 'Auto' ;;
        1) printf '0.5 GB' ;;
        2) printf '1 GB' ;;
        3) printf '2 GB' ;;
        5) printf '4 GB' ;;
        *) printf 'mode %s' "$1" ;;
      esac
    }
    display_mode() {
      local bytes
      bytes=($(efi_bytes "$DISPLAY_STATUS"))
      if [ "${#bytes[@]}" -ge 9 ]; then printf '%s' "${bytes[4]}"; else return 1; fi
    }
    write_display_request() {
      local payload
      case $1 in
        0) payload='\007\000\000\000\000' ;;
        1) payload='\007\000\000\000\001' ;;
        2) payload='\007\000\000\000\002' ;;
        3) payload='\007\000\000\000\003' ;;
        5) payload='\007\000\000\000\005' ;;
        *) fail "invalid display mode $1"; return 1 ;;
      esac
      say "+ write $DISPLAY_REQUEST (attributes 0x7, mode $1 = $(display_label "$1"))"
      if [ "$DRY_RUN" = 1 ]; then return 0; fi
      if [ -e "$DISPLAY_REQUEST" ]; then chattr -i "$DISPLAY_REQUEST" 2>/dev/null || true; fi
      if ! printf "$payload" > "$DISPLAY_REQUEST"; then
        chattr +i "$DISPLAY_REQUEST" 2>/dev/null || true
        fail "could not write the EFI display request"
        return 1
      fi
      chattr +i "$DISPLAY_REQUEST" 2>/dev/null || true
    }
    check_platform() {
      if detect_platform; then say "platform: ${PLATFORM:-unknown}"; return 0; fi
      if [ "$ALLOW_NON_GB10" = 1 ]; then
        warn "not recognised as GB10 (${PLATFORM:-unknown}); continuing because Allow non-GB10 is on"
        return 0
      fi
      say "error: GB10 / DGX Spark not detected (${PLATFORM:-unknown}); turn on Allow non-GB10 if you are certain"
      exit 1
    }

    """#

    /// Records and restores original values in the root-only state file (JSON, first observation wins).
    static let stateHelper = #"""

    # ---- original-value state
    IFS= read -r -d '' STATE_PY <<'PY' || true
    import base64, json, os, sys, tempfile
    PATH = sys.argv[1]
    command = sys.argv[2]
    args = sys.argv[3:]

    def load():
        try:
            with open(PATH, encoding="utf-8") as handle:
                data = json.load(handle)
        except FileNotFoundError:
            data = {}
        except PermissionError:
            print("the Sparkish state file is readable by root only", file=sys.stderr)
            sys.exit(4)
        except ValueError:
            print(PATH + " is not valid JSON; refusing to touch it", file=sys.stderr)
            sys.exit(5)
        if not isinstance(data, dict) or not isinstance(data.get("originals", {}), dict):
            print(PATH + " has an unexpected layout; refusing to touch it", file=sys.stderr)
            sys.exit(5)
        data.setdefault("version", 1)
        data.setdefault("originals", {})
        return data

    def replace_file(path, raw, mode):
        folder = os.path.dirname(path) or "."
        os.makedirs(folder, exist_ok=True)
        fd, temporary = tempfile.mkstemp(prefix=".sparkish.", dir=folder)
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(raw)
            os.chmod(temporary, mode)
            os.replace(temporary, path)
        except BaseException:
            if os.path.exists(temporary):
                os.unlink(temporary)
            raise

    def save(data):
        folder = os.path.dirname(PATH)
        os.makedirs(folder, mode=0o700, exist_ok=True)
        os.chmod(folder, 0o700)
        text = json.dumps(data, indent=2, sort_keys=True) + "\n"
        replace_file(PATH, text.encode("utf-8"), 0o600)

    data = load()
    originals = data["originals"]
    if command == "remember":
        tweak, key, value = args
        entry = originals.setdefault(tweak, {})
        if key in entry:
            print("    original " + tweak + "." + key + " already recorded; keeping it")
        else:
            entry[key] = value
            save(data)
            print("    recorded original " + tweak + "." + key + " = " + value)
    elif command == "remember-file":
        tweak, key, path = args
        entry = originals.setdefault(tweak, {})
        if key in entry:
            print("    original " + path + " already recorded; keeping it")
        else:
            try:
                with open(path, "rb") as handle:
                    raw = handle.read()
                entry[key] = {"path": path, "content": base64.b64encode(raw).decode("ascii"), "mode": os.stat(path).st_mode & 0o7777}
                detail = str(len(raw)) + " bytes"
            except FileNotFoundError:
                entry[key] = {"path": path, "content": None}
                detail = "absent"
            save(data)
            print("    recorded original " + path + " (" + detail + ")")
    elif command == "get":
        tweak, key = args
        value = originals.get(tweak, {}).get(key)
        if not isinstance(value, str):
            sys.exit(3)
        print(value)
    elif command == "keys":
        tweak, prefix = args
        for key in sorted(originals.get(tweak, {})):
            if key.startswith(prefix):
                print(key)
    elif command == "has":
        sys.exit(0 if originals.get(args[0]) else 1)
    elif command == "restore-file":
        tweak, key, path = args
        record = originals.get(tweak, {}).get(key)
        if not isinstance(record, dict):
            print("    no recorded original for " + path)
            sys.exit(3)
        if record.get("content") is None:
            if os.path.lexists(path):
                os.unlink(path)
                print("+ rm -f " + path + "   (it did not exist originally)")
        else:
            replace_file(path, base64.b64decode(record["content"]), int(record.get("mode", 0o644)))
            print("+ restore " + path + " from the recorded original")
    elif command == "forget":
        if originals.pop(args[0], None) is not None:
            save(data)
            print("    cleared the recorded originals of " + args[0])
    elif command == "managed":
        print(",".join(sorted(name for name, entry in originals.items() if entry)))
    else:
        print("unknown state command " + command, file=sys.stderr)
        sys.exit(2)
    PY
    STATE_VISIBLE=1
    state() { python3 -c "$STATE_PY" "$SPARKISH_STATE" "$@"; }
    remember() {
      if [ "$DRY_RUN" = 1 ]; then say "+ record original $1.$2 = $3 (unless already recorded)"; return 0; fi
      state remember "$@"
    }
    remember_file() {
      if [ "$DRY_RUN" = 1 ]; then say "+ record original $3 (unless already recorded)"; return 0; fi
      state remember-file "$@"
    }
    remember_unit() {
      if unit_exists "$2"; then remember "$1" "unit:$2" "$(unit_state "$2")"; else remember "$1" "unit:$2" absent; fi
    }
    # Prints a recorded value. Returns 1 when nothing is recorded, 2 when a dry run can't read the root-only state.
    recall() {
      if [ "$STATE_VISIBLE" = 0 ]; then return 2; fi
      state get "$1" "$2" 2>/dev/null || return 1
    }
    restore_recorded_file() {
      if [ "$DRY_RUN" = 1 ]; then say "+ restore $3 from its recorded original, if one was recorded"; return 0; fi
      state restore-file "$@"
      return 0
    }
    # For Sparkish's own files: restore the recorded original, or remove the file when none was recorded.
    restore_owned_file() {
      if [ "$DRY_RUN" = 1 ]; then say "+ restore $3 from its recorded original, or remove it"; return 0; fi
      if ! state restore-file "$@"; then remove_file "$3"; fi
      return 0
    }
    restore_recorded_unit() {
      local value rc=0
      value=$(recall "$1" "unit:$2") || rc=$?
      case $rc in
        0)
          if [ "$value" = absent ]; then
            if unit_exists "$2"; then try systemctl disable --now "$2"; fi
          else
            restore_unit "$2" "$value"
          fi ;;
        2) say "+ restore $2 to its recorded enabled/active state" ;;
        *) say "    no recorded state for $2; leaving it as is" ;;
      esac
      return 0
    }
    forget() {
      if [ "$DRY_RUN" = 1 ]; then say "+ clear the recorded originals of $1"; return 0; fi
      state forget "$1"
    }
    preflight() {
      if [ "$DRY_RUN" = 1 ]; then
        if [ "$(id -u)" -ne 0 ] && [ ! -r "$SPARKISH_STATE" ]; then STATE_VISIBLE=0; fi
        say "Dry run: every command is printed and nothing is changed."
        return 0
      fi
      if [ "$(id -u)" -ne 0 ]; then say "error: root is required (sudo)"; exit 1; fi
      if ! command -v python3 >/dev/null 2>&1; then say "error: python3 is required to record original settings"; exit 1; fi
      exec 9>"$SPARKISH_LOCK"
      if command -v flock >/dev/null 2>&1 && ! flock -n 9; then
        say "error: another Sparkish tuning run is in progress on this node"
        exit 1
      fi
      printf '%s\n' "$$" > "$SPARKISH_PID"
      trap 'rm -f -- "$SPARKISH_PID"' EXIT
    }

    """#

    /// Human-readable step titles.
    static var titles: String {
        "\ntweak_title() {\n  case $1 in\n"
            + Tweak.allCases.map { "    \($0.rawValue)) printf '%s' \(shellQuote($0.title)) ;;\n" }.joined()
            + "    *) printf '%s' \"$1\" ;;\n  esac\n}\n"
    }

    /// Runs each step in its own subshell so a stop request only lands between steps, and rolls back on failure.
    /// `run_step strict` must be called as a plain command, never as an `if`/`||`/`&&` operand: bash ignores
    /// `set -e` in everything such a context runs, subshells included.
    static let runner = #"""

    # ---- step runner
    STOP=0
    DONE=()
    FRESH=()
    request_stop() {
      if [ "$STOP" = 0 ]; then say "!! stop requested: finishing the current step first"; fi
      STOP=1
    }
    run_step() {
      local mode=$1 fn=$2 child rc
      if [ "$mode" = strict ]; then
        ( set -euo pipefail; "$fn" ) &
      else
        ( set -uo pipefail; "$fn" ) &
      fi
      child=$!
      while :; do
        rc=0
        wait "$child" || rc=$?
        if [ "$rc" -gt 128 ] && kill -0 "$child" 2>/dev/null; then continue; fi
        return "$rc"
      done
    }
    rollback_tweak() {
      step "roll back $1 (restore its recorded originals)"
      run_step soft "reset_$1" || warn "rollback of $1 was incomplete; check the node and use Reset"
      forget "$1"
    }
    rollback_run() {
      local i t
      if [ "$DRY_RUN" = 1 ]; then return 0; fi
      for ((i = ${#FRESH[@]} - 1; i >= 0; i--)); do
        rollback_tweak "${FRESH[$i]}"
      done
      for t in "${DONE[@]}"; do
        case " ${FRESH[*]} " in
          *" $t "*) ;;
          *) note "$t was already managed by Sparkish before this run, so it stays applied; use Reset to restore its originals" ;;
        esac
      done
    }
    apply_all() {
      local t rc fresh total=$# n=0
      for t in "$@"; do
        if [ "$STOP" = 1 ]; then break; fi
        n=$((n + 1))
        fresh=0
        if [ "$DRY_RUN" = 0 ] && ! state has "$t"; then fresh=1; fi
        step "[$n/$total] $t: $(tweak_title "$t")"
        # Called as a plain command: inside `if`, `||` or `&&` bash would silently disable set -e in the step.
        run_step strict "apply_$t"
        rc=$?
        if [ "$rc" -ne 0 ]; then
          say "error: $t failed (exit $rc)"
          if [ "$DRY_RUN" = 0 ]; then
            rollback_tweak "$t"
            rollback_run
          fi
          say "==> stopped after a failure"
          exit 1
        fi
        DONE+=("$t")
        if [ "$fresh" = 1 ]; then FRESH+=("$t"); fi
      done
      if [ "$STOP" = 1 ]; then
        if [ "$DRY_RUN" = 0 ]; then say "==> rolling back this run"; fi
        rollback_run
        say "==> stopped on request"
        exit 130
      fi
    }
    reset_all() {
      local t total=$# n=0
      for t in "$@"; do
        if [ "$STOP" = 1 ]; then say "==> stopped on request"; exit 130; fi
        n=$((n + 1))
        step "[$n/$total] reset $t: $(tweak_title "$t")"
        run_step soft "reset_$t" || warn "reset of $t reported problems"
        forget "$t"
      done
    }

    """#

    // MARK: Tweaks

    static func applyFunction(_ tweak: Tweak) -> String {
        switch tweak {
        case .time: #"""

            apply_time() {
              say "    keep NTP time with chrony but stop kernel writes to the EFI RTC (no rtcsync)"
              remember_unit time systemd-timesyncd.service
              remember_unit time chrony.service
              if ! command -v chronyd >/dev/null 2>&1 && [ ! -x /usr/sbin/chronyd ]; then apt_install chrony; fi
              if [ ! -f "$CHRONY_CONF" ]; then
                if [ "$DRY_RUN" = 1 ]; then
                  say "+ comment out rtcsync in $CHRONY_CONF (once chrony is installed)"
                else
                  fail "$CHRONY_CONF is missing after installing chrony"
                fi
              else
                remember_file time chrony_conf "$CHRONY_CONF"
                if grep -Eq '^[[:space:]]*rtcsync([[:space:]]|$)' "$CHRONY_CONF"; then
                  say "+ comment out rtcsync in $CHRONY_CONF"
                  if [ "$DRY_RUN" = 0 ]; then
                    sed -E -i 's/^[[:space:]]*rtcsync([[:space:]].*)?$/# rtcsync  # disabled by Sparkish: the kernel must not write the EFI RTC/' "$CHRONY_CONF"
                  fi
                else
                  say "    rtcsync is already off in $CHRONY_CONF"
                fi
              fi
              if unit_exists systemd-timesyncd.service; then try systemctl disable --now systemd-timesyncd.service; fi
              run systemctl enable chrony.service
              run systemctl restart chrony.service
              note "an EC that already latched a bad RTC is not cleared by software: shut down, remove AC power for 1-5 minutes, then boot"
            }

            """#
        case .cpu: #"""

            pcore_policies() {
              local p
              for p in "$CPUFREQ"/policy*; do
                if [ -r "$p/cpuinfo_max_freq" ] && [ "$(cat "$p/cpuinfo_max_freq")" -gt 3000000 ]; then printf '%s\n' "${p##*/}"; fi
              done
            }
            apply_cpu() {
              local policies p
              policies=$(pcore_policies)
              if [ -z "$policies" ]; then
                if [ "$DRY_RUN" = 1 ]; then
                  warn "no Cortex-X925 P-core cpufreq policies (maximum above 3.0 GHz) found"
                else
                  fail "no Cortex-X925 P-core cpufreq policies (maximum above 3.0 GHz) found"
                fi
              fi
              for p in "$CPUFREQ"/policy*; do
                if [ -r "$p/scaling_max_freq" ]; then
                  remember cpu "policy:${p##*/}" "$(cat "$p/scaling_max_freq") $(cat "$p/scaling_min_freq") $(cat "$p/scaling_governor")"
                fi
              done
              if [ "$CPU_MHZ" = uncapped ]; then
                say "    remove the P-core cap and restore the hardware maximum"
                if unit_exists "$CPU_UNIT"; then try systemctl disable --now "$CPU_UNIT"; fi
                remove_file "/etc/systemd/system/$CPU_UNIT"
                remove_file "$CPU_HELPER"
                run systemctl daemon-reload
                for p in $policies; do put "$(cat "$CPUFREQ/$p/cpuinfo_max_freq")" "$CPUFREQ/$p/scaling_max_freq"; done
                return 0
              fi
              say "    cap P-cores (${policies//$'\n'/ }) at $CPU_MHZ MHz with the $CPU_GOVERNOR governor"
              write_file "$CPU_HELPER" 755 <<'HELPER'
            #!/bin/sh
            # Installed by Sparkish. Caps the GB10 Cortex-X925 P-core cpufreq policies and sets the governor everywhere.
            # Policies are discovered at boot, so the cap stays right if policy numbering changes.
            set -u
            mhz=${1:?MHz}
            governor=${2:-schedutil}
            khz=$((mhz * 1000))
            capped=0
            for policy in /sys/devices/system/cpu/cpufreq/policy*; do
                [ -w "$policy/scaling_max_freq" ] || continue
                case " $(cat "$policy/scaling_available_governors" 2>/dev/null) " in
                    *" $governor "*) echo "$governor" > "$policy/scaling_governor" 2>/dev/null || true ;;
                esac
                # Cortex-A725 E-core policies top out at 2.808 GHz; only faster policies are P-cores.
                [ "$(cat "$policy/cpuinfo_max_freq")" -gt 3000000 ] || continue
                if [ "$(cat "$policy/scaling_min_freq")" -gt "$khz" ]; then
                    cat "$policy/cpuinfo_min_freq" > "$policy/scaling_min_freq" 2>/dev/null || true
                fi
                if echo "$khz" > "$policy/scaling_max_freq"; then
                    capped=$((capped + 1))
                else
                    echo "sparkish-cpu-cap: cannot write $policy/scaling_max_freq" >&2
                fi
            done
            echo "sparkish-cpu-cap: capped $capped P-core policies at $mhz MHz, governor $governor"
            [ "$capped" -gt 0 ]
            HELPER
              write_file "/etc/systemd/system/$CPU_UNIT" 644 <<UNIT
            [Unit]
            Description=Sparkish: GB10 CPU P-core clock ceiling ($CPU_MHZ MHz, $CPU_GOVERNOR)
            StartLimitIntervalSec=0

            [Service]
            Type=oneshot
            ExecStart=$CPU_HELPER $CPU_MHZ $CPU_GOVERNOR
            RemainAfterExit=yes
            Restart=on-failure
            RestartSec=5
            TimeoutStartSec=60

            [Install]
            WantedBy=multi-user.target
            UNIT
              run systemctl daemon-reload
              run systemctl enable "$CPU_UNIT"
              run systemctl restart "$CPU_UNIT"
              if [ "$CPU_MHZ" -lt 2808 ]; then warn "below 2808 MHz hot threads can migrate to E-cores"; fi
            }

            """#
        case .gpu: #"""

            nvidia_smi_path() { command -v nvidia-smi 2>/dev/null || printf '/usr/bin/nvidia-smi'; }
            apply_gpu() {
              local smi
              smi=$(nvidia_smi_path)
              if [ ! -x "$smi" ]; then
                if [ "$DRY_RUN" = 1 ]; then warn "nvidia-smi was not found"; else fail "nvidia-smi was not found"; fi
              fi
              remember gpu clocks unlocked
              if [ "$GPU_MHZ" = uncapped ]; then
                say "    remove the GPU clock ceiling"
                if unit_exists "$GPU_UNIT"; then try systemctl disable --now "$GPU_UNIT"; fi
                remove_file "/etc/systemd/system/$GPU_UNIT"
                run systemctl daemon-reload
                try "$smi" -rgc
                note "firmware, power and thermal limits still apply"
                return 0
              fi
              say "    lock the GPU graphics clock to 0-$GPU_MHZ MHz now and at every boot"
              write_file "/etc/systemd/system/$GPU_UNIT" 644 <<UNIT
            [Unit]
            Description=Sparkish: GB10 GPU clock ceiling ($GPU_MHZ MHz)
            After=nvidia-persistenced.service
            Wants=nvidia-persistenced.service
            StartLimitIntervalSec=0

            [Service]
            Type=oneshot
            ExecStart=$smi -lgc 0,$GPU_MHZ
            ExecStop=-$smi -rgc
            RemainAfterExit=yes
            Restart=on-failure
            RestartSec=5
            TimeoutStartSec=60
            TimeoutStopSec=30

            [Install]
            WantedBy=multi-user.target
            UNIT
              run systemctl daemon-reload
              run systemctl enable "$GPU_UNIT"
              run systemctl restart "$GPU_UNIT"
            }

            """#
        case .memory: #"""

            apply_memory() {
              local key
              say "    reserve $MIN_FREE_MB MiB of free memory with watermark scale $WATERMARK"
              for key in vm.min_free_kbytes vm.watermark_scale_factor vm.watermark_boost_factor; do
                remember memory "sysctl:$key" "$(sysctl -n "$key")"
              done
              remember_file memory dropin "$MEMORY_DROPIN"
              write_file "$MEMORY_DROPIN" 644 <<CONF
            # Managed by Sparkish (System Management). Remove with Reset > Memory Watermarks.
            # Larger, steadier free-memory watermarks let kswapd reclaim ahead of unified-memory GPU allocations.
            vm.min_free_kbytes=$((MIN_FREE_MB * 1024))
            vm.watermark_scale_factor=$WATERMARK
            vm.watermark_boost_factor=0
            CONF
              run sysctl -w "vm.min_free_kbytes=$((MIN_FREE_MB * 1024))"
              run sysctl -w "vm.watermark_scale_factor=$WATERMARK"
              run sysctl -w vm.watermark_boost_factor=0
            }

            """#
        case .oom: #"""

            apply_oom() {
              local current=''
              say "    earlyoom: SIGTERM at 5% free memory, SIGKILL at 3%, swap ignored"
              remember_unit oom earlyoom.service
              if ! command -v earlyoom >/dev/null 2>&1 && [ ! -x /usr/bin/earlyoom ]; then apt_install earlyoom; fi
              remember_file oom default "$EARLYOOM_DEFAULT"
              if [ -f "$EARLYOOM_DEFAULT" ]; then
                current=$(grep -v -E '^[[:space:]]*EARLYOOM_ARGS=' "$EARLYOOM_DEFAULT" | grep -v -x -F -e "$EARLYOOM_MARK" || true)
              fi
              {
                if [ -n "$current" ]; then printf '%s\n\n' "$current"; fi
                printf '%s\nEARLYOOM_ARGS="%s"\n' "$EARLYOOM_MARK" "$EARLYOOM_ARGS"
              } | write_file "$EARLYOOM_DEFAULT" 644
              run systemctl enable earlyoom.service
              run systemctl restart earlyoom.service
            }

            """#
        case .storage: #"""

            apply_storage() {
              local dev=$DISK sysfs
              if [ -z "$dev" ]; then
                dev=$(root_disk) || { fail "could not find the root disk; set the disk explicitly"; return 1; }
              fi
              sysfs="/sys/block/$dev/queue/read_ahead_kb"
              if [ ! -e "$sysfs" ]; then fail "$sysfs does not exist"; return 1; fi
              say "    set read-ahead on $dev to $READAHEAD_KB KiB (currently $(cat "$sysfs") KiB)"
              remember storage "readahead:$dev" "$(cat "$sysfs")"
              remember_file storage rule "$UDEV_RULE"
              put "$READAHEAD_KB" "$sysfs"
              write_file "$UDEV_RULE" 644 <<RULE
            # Managed by Sparkish (System Management). Remove with Reset > Disk Read-Ahead.
            ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="$dev", ATTR{queue/read_ahead_kb}="$READAHEAD_KB"
            RULE
              try udevadm control --reload
            }

            """#
        case .display: #"""

            apply_display() {
              local mode
              if [ ! -d "$EFIVARS" ]; then
                if [ "$DRY_RUN" = 1 ]; then
                  warn "EFI variables are not available"
                else
                  fail "EFI variables are not available, so the display reservation cannot be set from this OS"
                fi
              fi
              if mode=$(display_mode); then
                say "    current reservation: $(display_label "$mode")"
                remember display mode "$mode"
              else
                warn "the current display reservation is unknown, so Reset cannot restore it"
              fi
              write_display_request "$DISPLAY_CODE"
              note "requested $(display_label "$DISPLAY_CODE"); UEFI applies it once at the next boot"
            }

            """#
        case .headless: #"""

            apply_headless() {
              local current
              current=$(systemctl get-default 2>/dev/null || true)
              say "    boot to multi-user.target (currently ${current:-unknown}); desktop packages stay installed"
              if [ -n "$current" ]; then remember headless default_target "$current"; fi
              run systemctl set-default multi-user.target
              note "takes effect at the next boot"
            }

            """#
        case .services: #"""

            apply_services() {
              local unit
              say "    disable idle services (${#SERVICE_UNITS[@]} candidates) and schedule fwupd's metadata refresh ($FWUPD_TIME)"
              for unit in "${SERVICE_UNITS[@]}"; do
                if ! unit_exists "$unit"; then say "    skip $unit: not installed"; continue; fi
                remember_unit services "$unit"
                try systemctl disable --now "$unit"
              done
              if ! unit_exists "$FWUPD_TIMER"; then
                say "    skip $FWUPD_TIMER: not installed"
                return 0
              fi
              remember_unit services "$FWUPD_TIMER"
              remember_file services fwupd_dropin "$FWUPD_DROPIN"
              if [ "$FWUPD_TIME" = vendor ]; then
                remove_file "$FWUPD_DROPIN"
              else
                write_file "$FWUPD_DROPIN" 644 <<TIMER
            # Managed by Sparkish (System Management). Remove with Reset > Idle Services.
            [Timer]
            OnCalendar=
            OnCalendar=*-*-* $FWUPD_TIME:00
            RandomizedDelaySec=0
            Persistent=true
            TIMER
              fi
              run systemctl daemon-reload
              run systemctl enable --now "$FWUPD_TIMER"
              try systemctl restart "$FWUPD_TIMER"
              note "firmware metadata still refreshes; updates themselves stay manual"
            }

            """#
        }
    }

    static func resetFunction(_ tweak: Tweak) -> String {
        switch tweak {
        case .time: #"""

            reset_time() {
              restore_recorded_file time chrony_conf "$CHRONY_CONF"
              restore_recorded_unit time systemd-timesyncd.service
              if ! unit_exists systemd-timesyncd.service && unit_exists chrony.service; then
                say "    keeping chrony enabled: it is the only NTP client installed"
                try systemctl enable chrony.service
                try systemctl restart chrony.service
              else
                restore_recorded_unit time chrony.service
                if [ "$(systemctl is-active chrony.service 2>/dev/null)" = active ]; then try systemctl restart chrony.service; fi
              fi
              return 0
            }

            """#
        case .cpu: #"""

            reset_cpu() {
              local p name value rc max min governor
              if unit_exists "$CPU_UNIT"; then try systemctl disable --now "$CPU_UNIT"; fi
              remove_file "/etc/systemd/system/$CPU_UNIT"
              remove_file "$CPU_HELPER"
              try systemctl daemon-reload
              for p in "$CPUFREQ"/policy*; do
                [ -r "$p/scaling_max_freq" ] || continue
                name=${p##*/}
                rc=0
                value=$(recall cpu "policy:$name") || rc=$?
                case $rc in
                  0)
                    read -r max min governor <<< "$value"
                    case "$max$min" in '' | *[!0-9]*) warn "ignoring malformed record for $name"; continue ;; esac
                    put_soft "$(cat "$p/cpuinfo_max_freq")" "$p/scaling_max_freq"
                    put_soft "$min" "$p/scaling_min_freq"
                    put_soft "$max" "$p/scaling_max_freq"
                    if [ -n "$governor" ]; then put_soft "$governor" "$p/scaling_governor"; fi ;;
                  2) say "+ restore $name scaling_max_freq, scaling_min_freq and scaling_governor to the recorded values" ;;
                esac
              done
              return 0
            }

            """#
        case .gpu: #"""

            reset_gpu() {
              local smi managed=0 rc=0
              smi=$(command -v nvidia-smi 2>/dev/null || printf '/usr/bin/nvidia-smi')
              recall gpu clocks >/dev/null || rc=$?
              if [ "$rc" -ne 1 ] || unit_exists "$GPU_UNIT"; then managed=1; fi
              if unit_exists "$GPU_UNIT"; then try systemctl disable --now "$GPU_UNIT"; fi
              remove_file "/etc/systemd/system/$GPU_UNIT"
              try systemctl daemon-reload
              if [ "$managed" = 1 ] && [ -x "$smi" ]; then try "$smi" -rgc; fi
              return 0
            }

            """#
        case .memory: #"""

            reset_memory() {
              local key value rc
              restore_owned_file memory dropin "$MEMORY_DROPIN"
              for key in vm.min_free_kbytes vm.watermark_scale_factor vm.watermark_boost_factor; do
                rc=0
                value=$(recall memory "sysctl:$key") || rc=$?
                case $rc in
                  0) try sysctl -w "$key=$value" ;;
                  2) say "+ sysctl -w $key=<recorded value>" ;;
                esac
              done
              return 0
            }

            """#
        case .oom: #"""

            reset_oom() {
              local value rc=0
              restore_recorded_file oom default "$EARLYOOM_DEFAULT"
              value=$(recall oom unit:earlyoom.service) || rc=$?
              case $rc in
                0)
                  if [ "$value" = absent ]; then
                    if unit_exists earlyoom.service; then try systemctl disable --now earlyoom.service; fi
                  else
                    restore_unit earlyoom.service "$value"
                    if [ "${value##* }" = active ]; then try systemctl restart earlyoom.service; fi
                  fi ;;
                2) say "+ restore earlyoom.service to its recorded state" ;;
                *) say "    no recorded state for earlyoom.service; leaving it as is" ;;
              esac
              return 0
            }

            """#
        case .storage: #"""

            reset_storage() {
              local key dev value
              restore_owned_file storage rule "$UDEV_RULE"
              try udevadm control --reload
              if [ "$STATE_VISIBLE" = 0 ]; then
                say "+ restore read_ahead_kb on the recorded disks"
                return 0
              fi
              for key in $(state keys storage readahead: 2>/dev/null); do
                dev=${key#readahead:}
                case $dev in '' | *[!A-Za-z0-9_-]*) continue ;; esac
                value=$(state get storage "$key" 2>/dev/null) || continue
                case $value in '' | *[!0-9]*) continue ;; esac
                if [ -e "/sys/block/$dev/queue/read_ahead_kb" ]; then put_soft "$value" "/sys/block/$dev/queue/read_ahead_kb"; fi
              done
              return 0
            }

            """#
        case .display: #"""

            reset_display() {
              local value rc=0
              value=$(recall display mode) || rc=$?
              case $rc in
                0)
                  write_display_request "$value" || warn "could not restore the display reservation"
                  note "requested the original $(display_label "$value") reservation; takes effect at the next boot" ;;
                2) say "+ write the recorded display mode to $DISPLAY_REQUEST" ;;
                *) say "    no recorded display reservation; leaving the EFI request unchanged" ;;
              esac
              return 0
            }

            """#
        case .headless: #"""

            reset_headless() {
              local value rc=0
              value=$(recall headless default_target) || rc=$?
              case $rc in
                0)
                  case $value in
                    *.target) try systemctl set-default "$value"; note "takes effect at the next boot" ;;
                    *) warn "ignoring malformed recorded target $value" ;;
                  esac ;;
                2) say "+ systemctl set-default <recorded target>" ;;
                *) say "    no recorded default target; leaving it unchanged" ;;
              esac
              return 0
            }

            """#
        case .services: #"""

            reset_services() {
              local unit
              for unit in "${ALL_SERVICE_UNITS[@]}"; do
                if unit_exists "$unit"; then restore_recorded_unit services "$unit"; fi
              done
              restore_owned_file services fwupd_dropin "$FWUPD_DROPIN"
              try systemctl daemon-reload
              if unit_exists "$FWUPD_TIMER"; then
                restore_recorded_unit services "$FWUPD_TIMER"
                if [ "$(systemctl is-active "$FWUPD_TIMER" 2>/dev/null)" = active ]; then try systemctl restart "$FWUPD_TIMER"; fi
              fi
              return 0
            }

            """#
        }
    }
}
