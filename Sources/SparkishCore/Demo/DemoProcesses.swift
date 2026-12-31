#if DEBUG
import Foundation

/// Made-up processes for the demo fleet.
extension DemoSpark {
    /// PID, parent, user, name, command, share of one core, resident MiB, threads.
    private static let cast: [(Int, Int, String, String, String, Double, Double, Int)] = [
        (1, 0, "root", "systemd", "/sbin/init splash", 0.002, 14, 1),
        (2, 0, "root", "kthreadd", "[kthreadd]", 0, 0, 1),
        (57, 2, "root", "kworker/3:1", "[kworker/3:1-events]", 0.01, 0, 1),
        (812, 1, "root", "nvidia-persiste", "/usr/bin/nvidia-persistenced --user nvidia-persistenced", 0.001, 6, 1),
        (1044, 1, "root", "sshd", "sshd: /usr/sbin/sshd -D [listener]", 0, 9, 1),
        (1310, 1, "root", "dockerd", "/usr/bin/dockerd -H fd://", 0.03, 96, 34),
        (4180, 1, "root", "containerd-shim", "/usr/bin/containerd-shim-runc-v2 -namespace moby", 0.004, 14, 12),
        (4242, 4180, "root", "python3", "/usr/bin/python3 -m vllm.entrypoints.openai.api_server --model demo/model --port 8000", 3.4, 21_400, 188),
        (4390, 4242, "root", "python3", "/usr/bin/python3 -c from multiprocessing.spawn import spawn_main", 1.2, 6_200, 64),
        (6021, 1044, "rimmer", "bash", "-bash", 0.001, 5, 1),
        (6100, 6021, "rimmer", "htop", "htop", 0.02, 7, 1),
    ]

    private func wobble(_ date: Date, _ salt: Double) -> Double {
        let t = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1e5)
        return 0.75 + 0.25 * sin(t / (5 + salt.truncatingRemainder(dividingBy: 7)) + salt)
    }

    public func processes(at date: Date) -> [ProcessEntry] {
        let work = sample(at: date).gpu?.utilization ?? 0
        return Self.cast.compactMap { pid, parent, user, name, command, load, mebibytes, threads in
            let isModel = pid == 4242 || pid == 4390
            if isModel, info.cx7Interfaces.isEmpty { return nil }
            let cpu = load * wobble(date, Double(pid)) * (isModel ? work : 1)
            let resident = UInt64(mebibytes * wobble(date, Double(pid) + 3) * 1_048_576)
            return ProcessEntry(
                id: ProcessKey(pid: pid, startTicks: UInt64(pid) * 100), parentPID: parent, name: name, command: command,
                user: user, state: cpu > 0.3 ? .running : .sleeping, cpu: cpu, residentBytes: resident,
                virtualBytes: resident * 3, threads: threads, priority: 20, nice: 0, lastCore: pid % 20,
                cpuTime: load * 90_000, elapsed: 400_000 - Double(pid), isKernelThread: pid == 2 || parent == 2)
        }
    }

    public func processDetail(_ pid: Int, at date: Date) -> ProcessDetail? {
        guard let process = processes(at: date).first(where: { $0.pid == pid }) else { return nil }
        let threads = (0..<process.threads).map { index in
            var thread = process
            thread.id.pid = pid + index
            thread.cpu = min(process.cpu * 0.5 * pow(0.5, Double(index)) * wobble(date, Double(index)), 1)
            thread.cpuTime = process.cpuTime * pow(0.5, Double(index + 1))
            thread.state = thread.cpu > 0.2 ? .running : .sleeping
            thread.lastCore = index % 20
            return thread
        }
        let isMine = process.user == "rimmer"
        return ProcessDetail(
            process: process, threads: threads, executable: isMine ? "/usr/bin/\(process.name)" : nil,
            workingDirectory: isMine ? "/home/rimmer" : nil, controlGroup: "/system.slice/demo.service",
            openFiles: isMine ? 6 : nil, readRate: isMine ? 2e6 * wobble(date, 1) : nil,
            writeRate: isMine ? 4e5 * wobble(date, 2) : nil, peakResidentBytes: process.residentBytes * 5 / 4,
            anonymousBytes: process.residentBytes * 3 / 4, fileBytes: process.residentBytes / 4, sharedBytes: 0,
            swapBytes: 0, allowedCores: "0-19", voluntarySwitches: 240 * wobble(date, 4), involuntarySwitches: 12)
    }
}
#endif
