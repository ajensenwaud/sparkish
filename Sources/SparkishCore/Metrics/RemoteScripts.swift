import Foundation

/// Bash programs Sparkish runs on a Spark. They use only stock tools (coreutils, procfs/sysfs, nvidia-smi, iproute2).
public enum RemoteScripts {
    /// Streams one snapshot per interval, each framed by `@@BEGIN <epoch>` … `@@END`.
    /// Argument 1: interval in seconds.
    public static let metricsLoop = #"""
    export LC_ALL=C
    INTERVAL="${1:-1}"
    cx7_ifaces() {
      for d in /sys/class/net/*; do
        drv=$(readlink -f "$d/device/driver" 2>/dev/null)
        [ "${drv##*/}" = mlx5_core ] && echo "${d##*/}"
      done
    }
    CX7=$(cx7_ifaces)
    while :; do
      echo "@@BEGIN $(date +%s.%N)"
      echo "@@STAT"; grep '^cpu' /proc/stat
      echo "@@MEM"; cat /proc/meminfo
      echo "@@LOAD"; cat /proc/loadavg
      echo "@@UPTIME"; cat /proc/uptime
      echo "@@NET"; tail -n +3 /proc/net/dev
      echo "@@DISK"; cat /proc/diskstats
      echo "@@DF"; df -B1 -P -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs 2>/dev/null | tail -n +2
      echo "@@GPU"
      nvidia-smi --query-gpu=name,utilization.gpu,temperature.gpu,power.draw,clocks.sm,clocks.mem,memory.used,memory.total,pstate,clocks.max.sm --format=csv,noheader,nounits 2>/dev/null
      echo "@@GPUPROC"
      nvidia-smi --query-compute-apps=pid,process_name,used_memory --format=csv,noheader,nounits 2>/dev/null
      echo "@@THERMAL"
      for z in /sys/class/thermal/thermal_zone*; do
        [ -r "$z/temp" ] && echo "$(cat "$z/type" 2>/dev/null) $(cat "$z/temp" 2>/dev/null)"
      done
      echo "@@FREQ"; cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq 2>/dev/null
      echo "@@CX7"
      for i in $CX7; do
        d=/sys/class/net/$i
        echo "$i $(cat $d/operstate 2>/dev/null) $(cat $d/speed 2>/dev/null || echo -1) $(cat $d/mtu 2>/dev/null)"
      done
      echo "@@END"
      sleep "$INTERVAL"
    done
    """#

    /// Prints static system facts as `key=value` lines plus `cx7=<iface> <mac> <cidr,cidr>` lines.
    public static let systemInfo = #"""
    export LC_ALL=C
    echo "hostname=$(hostname)"
    echo "kernel=$(uname -r)"
    . /etc/os-release 2>/dev/null && echo "os=$PRETTY_NAME"
    echo "cpu=$(lscpu 2>/dev/null | awk -F: '/Model name/ {gsub(/^ +/, "", $2); print $2; exit}')"
    echo "cores=$(nproc)"
    echo "memtotal=$(awk '/MemTotal/ {print $2 * 1024}' /proc/meminfo)"
    if command -v nvidia-smi >/dev/null; then
      echo "gpu=$(nvidia-smi --query-gpu=name --format=csv,noheader | head -1)"
      echo "driver=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1)"
      echo "cuda=$(nvidia-smi | sed -n 's/.*CUDA Version: *\([0-9.]*\).*/\1/p' | head -1)"
    fi
    for d in /sys/class/net/*; do
      drv=$(readlink -f "$d/device/driver" 2>/dev/null)
      [ "${drv##*/}" = mlx5_core ] || continue
      i=${d##*/}
      addrs=$(ip -4 -o addr show dev "$i" 2>/dev/null | awk '{print $4}' | paste -sd, -)
      echo "cx7=$i $(cat $d/address) $addrs"
    done
    """#
}
