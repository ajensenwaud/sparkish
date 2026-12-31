import Foundation
import Testing
@testable import SparkishCore

@Suite struct ProcessTests {
    static func stat(_ pid: Int, _ name: String = "worker", state: String = "S", parent: Int = 1, flags: Int = 0,
                     ticks: Int, start: Int = 1000) -> String {
        "\(pid) (\(name)) \(state) \(parent) 1 1 0 -1 \(flags) 0 0 0 0 \(ticks) 50 0 0 20 -5 4 0 \(start) 8192000 100"
    }

    static func frame(_ time: Double, _ sections: String) -> ProcessFrame {
        ProcessFrame("@@BEGIN \(time) 100 65536\n@@UPTIME\n\(time) 1.0\n\(sections)".components(separatedBy: "\n"))
    }

    @Test func measuresUsageBetweenFrames() throws {
        let ps = "@@PS\n     42 rimmer        /usr/bin/python3 -m  serve --port 80"
        let a = Self.frame(100, "@@STAT\n\(Self.stat(42, "a (b) c", ticks: 100))\n\(ps)")
        let b = Self.frame(102, "@@STAT\n\(Self.stat(42, "a (b) c", state: "R", ticks: 500))\n\(ps)")
        #expect(ProcessCalculator.processes(previous: nil, current: a) == nil)
        let process = try #require(ProcessCalculator.processes(previous: a, current: b)?.first)
        // 400 ticks at 100 Hz over 2 s is two full cores.
        #expect(process.cpu == 2)
        #expect(process.name == "a (b) c")
        #expect(process.command == "/usr/bin/python3 -m  serve --port 80")
        #expect(process.user == "rimmer")
        #expect(process.state == .running)
        #expect(process.residentBytes == 100 * 65536)
        #expect(process.threads == 4 && process.priority == 20 && process.nice == -5)
        #expect(process.cpuTime == 5.5)
        #expect(process.elapsed == 92)
        #expect(!process.isKernelThread)
    }

    @Test func reusedPIDStartsFromZero() throws {
        let a = Self.frame(100, "@@STAT\n\(Self.stat(42, ticks: 100))")
        let b = Self.frame(101, "@@STAT\n\(Self.stat(42, ticks: 900, start: 5000))")
        let process = try #require(ProcessCalculator.processes(previous: a, current: b)?.first)
        #expect(process.cpu == 0)
        #expect(process.id != ProcessKey(pid: 42, startTicks: 1000))
    }

    @Test func dropsProcessesThatExitedMidFrame() {
        let b = Self.frame(101, "@@STAT\n\(Self.stat(42, ticks: 0))\n\(Self.stat(43, "cat", ticks: 0))\n@@PS\n42 root serve")
        #expect(ProcessCalculator.processes(previous: Self.frame(100, ""), current: b)?.map(\.pid) == [42])
    }

    @Test func recognisesKernelThreads() throws {
        let a = Self.frame(100, "@@STAT\n\(Self.stat(57, "kworker/3:1", flags: 0x0420_8060, ticks: 0))")
        #expect(try #require(ProcessCalculator.processes(previous: Self.frame(99, ""), current: a)?.first).isKernelThread)
    }

    @Test func readsProcessDetail() throws {
        func detail(_ time: Double, ticks: Int, read: Int, switches: Int) -> ProcessFrame {
            Self.frame(time, """
            @@STAT
            \(Self.stat(42, ticks: ticks))
            @@STATUS
            VmHWM:\t    2048 kB
            VmSwap:\t       0 kB
            Cpus_allowed_list:\t0-19
            voluntary_ctxt_switches:\t\(switches)
            @@IO
            read_bytes: \(read)
            write_bytes: 0
            @@FACTS
            command=serve --flag=@@END
            exe=/opt/serve
            files=7
            @@THREADS
            \(Self.stat(42, ticks: ticks))
            \(Self.stat(43, "io", ticks: 10))
            """)
        }
        let result = try #require(ProcessCalculator.detail(previous: detail(100, ticks: 0, read: 0, switches: 10),
                                                           current: detail(101, ticks: 50, read: 4096, switches: 30)))
        #expect(result.process.cpu == 0.5 && result.process.command == "serve --flag=@@END")
        #expect(result.threads.map(\.name) == ["worker", "io"] && result.threads.map(\.cpu) == [0.5, 0])
        #expect(result.readRate == 4096 && result.writeRate == 0)
        #expect(result.peakResidentBytes == 2048 * 1024 && result.swapBytes == 0)
        #expect(result.voluntarySwitches == 20 && result.involuntarySwitches == nil)
        #expect(result.allowedCores == "0-19" && result.executable == "/opt/serve" && result.openFiles == 7)
        #expect(result.workingDirectory == nil)
    }

    @Test func hidesDiskRatesItMayNotRead() throws {
        let a = Self.frame(100, "@@STAT\n\(Self.stat(42, ticks: 0))\n@@IO")
        let b = Self.frame(101, "@@STAT\n\(Self.stat(42, ticks: 0))\n@@IO")
        let result = try #require(ProcessCalculator.detail(previous: a, current: b))
        #expect(result.readRate == nil && result.writeRate == nil)
        // Exited between the directory check and the read.
        #expect(ProcessCalculator.detail(previous: b, current: Self.frame(102, "@@STAT")) == nil)
    }

    @Test func buildsTree() throws {
        let stats = [Self.stat(9, "leaf", parent: 5, ticks: 0), Self.stat(7, "other", parent: 1, ticks: 0),
                     Self.stat(5, "middle", parent: 1, ticks: 0), Self.stat(1, "init", parent: 0, ticks: 0)]
        let list = try #require(ProcessCalculator.processes(
            previous: Self.frame(99, ""), current: Self.frame(100, "@@STAT\n" + stats.joined(separator: "\n"))))
        let tree = ProcessListing.tree(list)
        #expect(tree.map(\.pid) == [1, 7, 5, 9])
        #expect(tree.map(\.depth) == [0, 1, 1, 2])
        // Ancestors of a match stay; unrelated branches go.
        #expect(ProcessListing.tree(list, filter: "LEAF").map(\.pid) == [1, 5, 9])
        #expect(ProcessListing.tree(list, filter: "nothing").isEmpty)
        #expect(ProcessListing.matches(list[0], "9") && !ProcessListing.matches(list[0], "5"))
    }
}
