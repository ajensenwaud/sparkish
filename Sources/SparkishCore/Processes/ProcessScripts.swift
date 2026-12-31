import Foundation

/// Read-only bash loops behind the process monitor. Same framing as `RemoteScripts.metricsLoop`, but each
/// `@@BEGIN` also carries the clock tick rate and page size: `@@BEGIN <epoch> <ticks per second> <page bytes>`.
public enum ProcessScripts {
    /// Every process on the machine. Argument 1: interval in seconds.
    /// The first pause is short because CPU usage needs two frames.
    public static let list = #"""
    export LC_ALL=C
    exec 2>/dev/null
    INTERVAL="${1:-1}"; PAUSE=0.5
    UNITS="$(getconf CLK_TCK) $(getconf PAGESIZE)"
    # Cutting each stat line at the unlimited RSS limit drops unused fields and halves the traffic.
    while :; do
      echo "@@BEGIN $(date +%s.%N) $UNITS"
      echo "@@UPTIME"; cat /proc/uptime
      echo "@@STAT"; cat /proc/[0-9]*/stat | sed 's/ 18446744073709551615 .*//'
      echo "@@PS"; ps -ewwo pid=,user:32=,args= | cut -c1-400
      echo "@@END"
      sleep "$PAUSE"; PAUSE=$INTERVAL
    done
    """#

    /// One process and its threads, until it exits. Argument 1: interval in seconds; 2: process ID.
    /// I/O counters, open files and paths are only readable for the login user's own processes.
    public static let detail = #"""
    export LC_ALL=C
    exec 2>/dev/null
    INTERVAL="${1:-1}"; PAUSE=0.5
    P=/proc/$2
    UNITS="$(getconf CLK_TCK) $(getconf PAGESIZE)"
    while [ -d "$P" ]; do
      echo "@@BEGIN $(date +%s.%N) $UNITS"
      echo "@@UPTIME"; cat /proc/uptime
      echo "@@STAT"; cat "$P/stat"
      echo "@@STATUS"; cat "$P/status"
      echo "@@IO"; cat "$P/io"
      echo "@@FACTS"
      echo "command=$(head -c 8192 "$P/cmdline" | tr '\0\n' '  ')"
      echo "exe=$(readlink "$P/exe" | tr '\n' ' ')"
      echo "cwd=$(readlink "$P/cwd" | tr '\n' ' ')"
      echo "cgroup=$(sed -n 's/^0:://p' "$P/cgroup")"
      [ -r "$P/fd" ] && echo "files=$(ls "$P/fd" | wc -l)"
      echo "@@THREADS"; cat "$P"/task/[0-9]*/stat
      echo "@@END"
      sleep "$PAUSE"; PAUSE=$INTERVAL
    done
    """#
}
