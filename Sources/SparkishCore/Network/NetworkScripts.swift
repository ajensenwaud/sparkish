import Foundation

/// Remote programs and command lines for the QSFP page. Reads need no root; tuning goes through `SSH.runSudo`.
public enum NetworkScripts {
    /// Inspects every mlx5 (ConnectX-7) netdev, the test tooling and the TCP buffer sysctls. Read-only, no root.
    /// Output: `@@TOOLS`/`@@SYSCTL` sections of `key=value` lines, then per port `@@PORT <if>` with `key=value`
    /// lines, `@@ETHTOOL_I` and `@@ETHTOOL_G` raw blocks, closed by `@@ENDPORT`.
    public static let inspect = #"""
    export LC_ALL=C
    export PATH="$PATH:/usr/sbin:/sbin"
    echo "@@TOOLS"
    if command -v iperf3 >/dev/null 2>&1; then
      echo "iperf3=$(iperf3 --version 2>/dev/null | head -1 | awk '{print $2}')"
      iperf3 --help 2>&1 | grep -q -- '--json-stream' && echo "iperf3_json_stream=1"
    fi
    command -v ib_write_bw >/dev/null 2>&1 && echo "perftest=1"
    command -v ethtool >/dev/null 2>&1 && echo "ethtool=1"
    if command -v netplan >/dev/null 2>&1 && ls /etc/netplan/*.yaml >/dev/null 2>&1; then echo "netplan=1"; fi
    for f in /etc/netplan/99-sparkish-*.yaml; do [ -e "$f" ] && echo "netplan_dropin=$f"; done
    [ -e /etc/sysctl.d/99-sparkish-qsfp.conf ] && echo "sysctl_file=1"
    echo "@@SYSCTL"
    for k in net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.core.netdev_max_backlog; do
      echo "$k=$(sysctl -n "$k" 2>/dev/null | tr -s '[:space:]' ' ')"
    done
    for d in /sys/class/net/*; do
      drv=$(readlink -f "$d/device/driver" 2>/dev/null)
      [ "${drv##*/}" = mlx5_core ] || continue
      i=${d##*/}
      echo "@@PORT $i"
      echo "operstate=$(cat "$d/operstate" 2>/dev/null)"
      echo "carrier=$(cat "$d/carrier" 2>/dev/null)"
      echo "speed=$(cat "$d/speed" 2>/dev/null)"
      echo "mtu=$(cat "$d/mtu" 2>/dev/null)"
      echo "maxmtu=$(ip -d link show dev "$i" 2>/dev/null | sed -n 's/.* maxmtu \([0-9]*\).*/\1/p' | head -1)"
      echo "mac=$(cat "$d/address" 2>/dev/null)"
      echo "ipv4=$(ip -4 -o addr show dev "$i" 2>/dev/null | awk '{print $4}' | paste -sd, -)"
      for r in "$d"/device/infiniband/*; do
        [ -e "$r" ] || continue
        rd=${r##*/}
        echo "rdma=$rd"
        p=/sys/class/infiniband/$rd/ports/1
        for g in "$p"/gid_attrs/ndevs/*; do
          n=${g##*/}
          nd=$(cat "$g" 2>/dev/null) || continue
          [ "$nd" = "$i" ] || continue
          echo "gid=$rd|$n|$(cat "$p/gid_attrs/types/$n" 2>/dev/null)|$(cat "$p/gids/$n" 2>/dev/null)"
        done
      done
      if command -v ethtool >/dev/null 2>&1; then
        echo "@@ETHTOOL_I"; ethtool -i "$i" 2>&1
        echo "@@ETHTOOL_G"; ethtool -g "$i" 2>&1
      fi
      echo "@@ENDPORT"
    done
    """#

    /// Starts a test server detached from the SSH session, killed by `timeout` after a lifetime, and waits until
    /// it listens. Arguments: port, lifetime seconds, then the server command line. Prints `ready <pgid>`.
    public static let startServer = #"""
    export LC_ALL=C
    export PATH="$PATH:/usr/sbin:/sbin"
    PORT="$1"; LIFETIME="$2"; shift 2
    LOG="/tmp/sparkish-net-$PORT.log"
    nohup setsid timeout "$LIFETIME" "$@" >"$LOG" 2>&1 </dev/null &
    PID=$!
    for _ in $(seq 1 80); do
      if ss -Hltn "sport = :$PORT" 2>/dev/null | grep -q .; then echo "ready $PID"; exit 0; fi
      kill -0 "$PID" 2>/dev/null || break
      sleep 0.1
    done
    echo "The test server did not start listening on port $PORT:" >&2
    cat "$LOG" >&2
    kill -TERM -- "-$PID" 2>/dev/null
    rm -f "$LOG"
    exit 1
    """#

    /// Stops a server started by `startServer` (its process group) and removes its log.
    /// Arguments: process group id, port.
    public static let stopServer = #"""
    kill -TERM -- "-$1" 2>/dev/null
    rm -f "/tmp/sparkish-net-$2.log"
    exit 0
    """#

    /// Stops a test client still running after its SSH session was cancelled. Arguments: tool, port.
    /// The bracketed first letter keeps the pattern from matching this script's own command line.
    public static let stopClient = #"""
    TOOL="$1"; PORT="$2"
    pkill -f -- "[${TOOL:0:1}]${TOOL:1} .*-p $PORT( |\$)" 2>/dev/null
    exit 0
    """#

    // MARK: Command lines

    /// One-off iperf3 server bound to the link address.
    public static func iperfServer(address: String, port: Int) -> [String] {
        ["iperf3", "-s", "-1", "-B", address, "-p", String(port)]
    }

    /// iperf3 client from `source` to `server`. `jsonStream` (iperf3 ≥ 3.17) emits one JSON event per line.
    public static func iperfClient(server: String, source: String, port: Int, config: SpeedTestConfig,
                                   jsonStream: Bool) -> String {
        var args = ["timeout", String(config.duration + 30), "iperf3", "-c", server, "-B", source,
                    "-p", String(port), "-P", String(config.parallel), "-t", String(config.duration)]
        switch config.direction {
        case .forward: break
        case .reverse: args.append("-R")
        case .bidirectional: args.append("--bidir")
        }
        args += jsonStream ? ["--json-stream", "--forceflush"] : ["-J"]
        return args.map(shellQuote).joined(separator: " ")
    }

    /// perftest `ib_write_bw` arguments shared by server and client (they must agree).
    public static func ibWriteBW(endpoint: RDMAEndpoint, port: Int, config: SpeedTestConfig,
                                 server: String? = nil) -> [String] {
        var args = ["ib_write_bw", "-d", endpoint.device]
        if let gid = endpoint.gidIndex { args += ["-x", String(gid)] }
        args += ["--report_gbits", "-F", "-q", String(config.parallel), "-D", String(config.duration),
                 "-p", String(port)]
        if config.direction == .bidirectional { args.append("-b") }
        if let server { args.append(server) }
        return args
    }

    /// `ib_write_bw` client wrapped in a timeout, stderr merged so connection errors are captured.
    public static func ibWriteBWClient(endpoint: RDMAEndpoint, server: String, port: Int,
                                       config: SpeedTestConfig) -> String {
        let args = ["timeout", String(config.duration + 40)]
            + ibWriteBW(endpoint: endpoint, port: port, config: config, server: server)
        return args.map(shellQuote).joined(separator: " ") + " 2>&1"
    }

    /// Latency (or, with `payload`, don't-fragment) pings out of a specific interface.
    public static func ping(interface: String, address: String, count: Int, payload: Int? = nil) -> String {
        var args = ["ping", "-c", String(count), "-i", "0.2", "-W", "2"]
        if let payload { args += ["-M", "do", "-s", String(payload)] }
        args += ["-I", interface, address]
        return "LC_ALL=C " + args.map(shellQuote).joined(separator: " ") + " 2>&1"
    }

    /// Installs Debian packages non-interactively, refreshing the package index if the first attempt fails.
    public static func install(packages: [String]) -> String {
        let list = packages.map(shellQuote).joined(separator: " ")
        return "export DEBIAN_FRONTEND=noninteractive; apt-get install -y \(list) || { apt-get update && apt-get install -y \(list); }"
    }

    /// Writes `contents` to a root-owned file without using stdin (sudo reads the password from it).
    public static func writeFile(_ path: String, contents: String, mode: String) -> String {
        let encoded = Data(contents.utf8).base64EncodedString()
        let p = shellQuote(path)
        return "echo \(encoded) | base64 -d > \(p) && chmod \(mode) \(p)"
    }
}
