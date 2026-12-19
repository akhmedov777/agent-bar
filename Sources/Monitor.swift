import Foundation
import Darwin
import IOKit.ps

// MARK: - Data

enum AgentKind: String {
    case claude = "Claude"
    case codex = "Codex"
}

struct Agent: Identifiable, Hashable {
    let id: Int32            // pid of the agent process
    let kind: AgentKind
    let path: String         // working folder
    let project: String      // short folder name
    let title: String?       // session title, when Claude wrote one
    let cpu: Double          // percent of one core, agent + everything it started
    let memoryMB: Double
    let busyChild: String?   // the heaviest thing it started, when that is busy
    let lastActive: Date?
    let isWorking: Bool
    var tree: [Int32] = []   // the agent and everything it started
}

struct OtherProcess: Identifiable, Hashable {
    let id: Int32
    let name: String
    let cpu: Double
    let isApp: Bool          // a normal app (safe to quit), not a system process
}

struct Battery: Hashable {
    let percent: Int
    let onAC: Bool
    let charging: Bool
    let minutesLeft: Int?
}

struct Snapshot {
    var cpu: Double = 0                 // 0...1, whole machine
    var cores: Int = ProcessInfo.processInfo.activeProcessorCount
    var memUsedGB: Double = 0
    var memTotalGB: Double = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    var swapGB: Double = 0
    var pressure: Int = 1               // 1 normal, 2 warning, 4 critical
    var thermal: ProcessInfo.ThermalState = .nominal
    var battery: Battery?
    var agents: [Agent] = []
    var others: [OtherProcess] = []
    var heavyJob: String?               // what holds the `heavy` lock right now
    var otherCaffeinate = false         // a caffeinate started outside this app
    var takenAt = Date()

    var working: [Agent] { agents.filter(\.isWorking).sorted { $0.cpu > $1.cpu } }
    var idle: [Agent] { agents.filter { !$0.isWorking }.sorted { ($0.lastActive ?? .distantPast) > ($1.lastActive ?? .distantPast) } }
}

// MARK: - Sampler (runs on a background queue)

final class Sampler {
    private var lastTicks: (busy: UInt64, total: UInt64)?
    private var titleCache: [String: (title: String?, at: Date)] = [:]
    private var cwdCache: [Int32: String] = [:]
    private let home = FileManager.default.homeDirectoryForCurrentUser.path
    private let myPID = getpid()

    func sample() -> Snapshot {
        var s = Snapshot()
        s.cpu = cpuUsage()
        (s.memUsedGB, s.swapGB) = memory()
        s.pressure = Int(sysctlInt32("kern.memorystatus_vm_pressure_level") ?? 1)
        s.thermal = ProcessInfo.processInfo.thermalState
        s.battery = battery()
        if let owner = try? String(contentsOfFile: "/tmp/claude-heavy.owner", encoding: .utf8) {
            let t = owner.trimmingCharacters(in: .whitespacesAndNewlines)
            s.heavyJob = t.isEmpty ? nil : t
        }
        processes(into: &s)
        s.takenAt = Date()
        return s
    }

    // MARK: CPU

    private func cpuUsage() -> Double {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard r == KERN_SUCCESS else { return 0 }
        let user = UInt64(info.cpu_ticks.0), sys = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        let busy = user + sys + nice, total = busy + idle
        defer { lastTicks = (busy, total) }
        guard let last = lastTicks, total > last.total else { return 0 }
        return Double(busy - last.busy) / Double(total - last.total)
    }

    // MARK: Memory

    private func memory() -> (Double, Double) {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let r = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        var used = 0.0
        if r == KERN_SUCCESS {
            // Same sum Activity Monitor shows as "Memory Used".
            let pages = UInt64(stats.internal_page_count) - UInt64(stats.purgeable_count)
                + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
            used = Double(pages) * Double(vm_kernel_page_size) / 1_073_741_824
        }
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let swapGB = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0
            ? Double(swap.xsu_used) / 1_073_741_824 : 0
        return (used, swapGB)
    }

    private func sysctlInt32(_ name: String) -> Int32? {
        var v: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &v, &size, nil, 0) == 0 ? v : nil
    }

    // MARK: Battery

    private func battery() -> Battery? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  d["Type"] as? String == "InternalBattery" else { continue }
            let cur = d["Current Capacity"] as? Int ?? 0
            let max = d["Max Capacity"] as? Int ?? 100
            let toEmpty = d["Time to Empty"] as? Int
            return Battery(
                percent: max > 0 ? cur * 100 / max : cur,
                onAC: d["Power Source State"] as? String == "AC Power",
                charging: d["Is Charging"] as? Bool ?? false,
                minutesLeft: (toEmpty ?? -1) > 0 ? toEmpty : nil
            )
        }
        return nil
    }

    // MARK: Processes and agents

    private struct Row {
        let pid: Int32, ppid: Int32, cpu: Double, rssKB: Double
        let command: String
        var exe: String { (command.split(separator: " ").first.map(String.init) ?? command) }
        var exeName: String { (exe as NSString).lastPathComponent }
    }

    private func processes(into s: inout Snapshot) {
        let rows = readPS()
        var children: [Int32: [Row]] = [:]
        var byPID: [Int32: Row] = [:]
        for r in rows {
            children[r.ppid, default: []].append(r)
            byPID[r.pid] = r
        }

        func kind(_ r: Row) -> AgentKind? {
            if r.pid == myPID || r.ppid == myPID { return nil }   // our own "Ask AI" runs
            let parts = r.command.split(separator: " ").map(String.init)
            let name = r.exeName
            if name == "claude" { return .claude }
            if name == "codex" { return .codex }
            if name == "node" || name == "bun", parts.count > 1 {
                let script = (parts[1] as NSString).lastPathComponent
                if script.hasPrefix("codex") { return .codex }
                if script == "claude" || script == "cli.js" && parts[1].contains("claude-code") { return .claude }
            }
            return nil
        }

        // Agent roots: agent processes with no agent above them.
        func hasAgentAncestor(_ r: Row) -> Bool {
            var p = r.ppid, hops = 0
            while p > 1, let up = byPID[p], hops < 64 {
                if kind(up) != nil { return true }
                p = up.ppid; hops += 1
            }
            return false
        }

        var inAgentTree = Set<Int32>()
        var agents: [Agent] = []
        var caffeinate = false

        for r in rows where r.exeName == "caffeinate" && r.ppid != myPID {
            // Short `caffeinate -t 300` runs belong to Claude Code itself; only count long ones.
            if !r.command.contains("-t 300") { caffeinate = true }
        }

        for r in rows {
            guard let k = kind(r), !hasAgentAncestor(r) else { continue }
            var cpu = r.cpu, mem = r.rssKB
            var busiest: Row?
            var tree = [r.pid]
            var stack = children[r.pid] ?? []
            inAgentTree.insert(r.pid)
            while let c = stack.popLast() {
                inAgentTree.insert(c.pid)
                tree.append(c.pid)
                cpu += c.cpu; mem += c.rssKB
                if c.exeName != "caffeinate", c.cpu > (busiest?.cpu ?? 0) { busiest = c }
                stack.append(contentsOf: children[c.pid] ?? [])
            }
            let path = cwd(r.pid) ?? home
            let session = k == .claude ? claudeSession(r, path: path) : nil
            let lastActive = session?.modified
            let recent = lastActive.map { Date().timeIntervalSince($0) < 75 } ?? false
            agents.append(Agent(
                id: r.pid, kind: k, path: path, project: projectName(path),
                title: session?.title,
                cpu: cpu, memoryMB: mem / 1024,
                busyChild: (busiest?.cpu ?? 0) >= 15 ? busiest.map(label) : nil,
                lastActive: lastActive,
                isWorking: cpu >= 4 || recent,
                tree: tree
            ))
        }

        s.agents = agents
        s.otherCaffeinate = caffeinate
        s.others = rows
            .filter { !inAgentTree.contains($0.pid) && $0.pid != myPID && $0.cpu >= 20 && $0.exeName != "kernel_task" }
            .sorted { $0.cpu > $1.cpu }
            .prefix(3)
            .map { OtherProcess(id: $0.pid, name: label($0), cpu: $0.cpu, isApp: $0.exe.contains(".app/Contents/MacOS/")) }

        let alive = Set(rows.map(\.pid))
        cwdCache = cwdCache.filter { alive.contains($0.key) }
    }

    private func readPS() -> [Row] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,ppid=,pcpu=,rss=,command="]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
            guard f.count == 5, let pid = Int32(f[0]), let ppid = Int32(f[1]),
                  let cpu = Double(f[2]), let rss = Double(f[3]) else { return nil }
            return Row(pid: pid, ppid: ppid, cpu: cpu, rssKB: rss, command: String(f[4]))
        }
    }

    /// "tsc", "bun test", "next build" — enough to tell what a busy child is.
    private func label(_ r: Row) -> String {
        if let range = r.exe.range(of: ".app/") {
            return ((r.exe[..<range.lowerBound]) as NSString).lastPathComponent
        }
        let parts = r.command.split(separator: " ").map(String.init)
        let name = r.exeName
        if ["node", "bun", "python3", "python", "npx", "bunx", "pnpm", "npm"].contains(name), parts.count > 1 {
            let next = parts[1].hasPrefix("-") ? (parts.count > 2 ? parts[2] : "") : parts[1]
            let n = (next as NSString).lastPathComponent
            return n.isEmpty ? name : "\(name) \(n)"
        }
        return name
    }

    private func cwd(_ pid: Int32) -> String? {
        if let c = cwdCache[pid] { return c }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard !path.isEmpty else { return nil }
        cwdCache[pid] = path
        return path
    }

    private func projectName(_ path: String) -> String {
        if path == home { return "~" }
        return (path as NSString).lastPathComponent
    }

    // MARK: Claude session files

    private func claudeSession(_ r: Row, path: String) -> (title: String?, modified: Date?)? {
        let encoded = String(path.map { $0.isLetter && $0.isASCII || $0.isNumber ? $0 : "-" })
        let dir = "\(home)/.claude/projects/\(encoded)"
        let fm = FileManager.default
        var file: String?

        let parts = r.command.split(separator: " ").map(String.init)
        if let i = parts.firstIndex(where: { $0 == "--resume" || $0 == "-r" || $0 == "--session-id" }),
           i + 1 < parts.count, parts[i + 1].count == 36 {
            let f = "\(dir)/\(parts[i + 1]).jsonl"
            if fm.fileExists(atPath: f) { file = f }
        }
        if file == nil, let names = try? fm.contentsOfDirectory(atPath: dir) {
            // No session id on the command line: use the newest session in that folder.
            file = names.filter { $0.hasSuffix(".jsonl") }
                .map { "\(dir)/\($0)" }
                .max { modDate($0) ?? .distantPast < modDate($1) ?? .distantPast }
        }
        guard let f = file else { return nil }
        return (title(of: f), modDate(f))
    }

    private func modDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// Latest "aiTitle" in the session file. Reads only the end of the file, at most every two minutes.
    private func title(of file: String) -> String? {
        if let c = titleCache[file], Date().timeIntervalSince(c.at) < 120 { return c.title }
        var found: String?
        if let h = FileHandle(forReadingAtPath: file) {
            defer { try? h.close() }
            let end = (try? h.seekToEnd()) ?? 0
            for window: UInt64 in [262_144, 4_194_304] {
                try? h.seek(toOffset: end > window ? end - window : 0)
                if let data = try? h.readToEnd(), let text = String(data: data, encoding: .utf8) {
                    found = lastMatch(in: text)
                }
                if found != nil || end <= window { break }
            }
        }
        titleCache[file] = (found, Date())
        return found
    }

    private func lastMatch(in text: String) -> String? {
        let marker = "\"aiTitle\":\""
        guard let r = text.range(of: marker, options: .backwards) else { return nil }
        let rest = text[r.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
}
