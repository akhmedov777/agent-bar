import Foundation

enum Health: Int, Comparable {
    case good, warm, hot
    static func < (a: Health, b: Health) -> Bool { a.rawValue < b.rawValue }

    var symbol: String {
        switch self {
        case .good: "gauge.with.dots.needle.33percent"
        case .warm: "thermometer.medium"
        case .hot: "flame.fill"
        }
    }
    var headline: String {
        switch self {
        case .good: "All good"
        case .warm: "Getting busy"
        case .hot: "Too hot"
        }
    }
}

/// The only things "Do it" can do. The AI picks from this list; it cannot run anything else.
enum Action: Hashable {
    case pause(Int32, String)      // pid, project
    case stop(Int32, String)
    case closeIdle(Int)            // sessions idle for more than an hour
    case quit(String)              // a normal app, by name
    case keepAwake

    var label: String {
        switch self {
        case .pause(_, let p): "Pause \(p)"
        case .stop(_, let p): "Stop \(p)"
        case .closeIdle(let n): "Close \(n) old sessions"
        case .quit(let a): "Quit \(a)"
        case .keepAwake: "Keep awake"
        }
    }

    /// Reads a tag like "[pause 1234]" at the end of an AI line.
    static func parse(_ line: String, agents: [Agent]) -> (String, Action?) {
        guard line.hasSuffix("]"), let open = line.range(of: "[", options: .backwards) else { return (line, nil) }
        let text = line[..<open.lowerBound].trimmingCharacters(in: .whitespaces)
        let tag = line[open.upperBound..<line.index(before: line.endIndex)].split(separator: " ", maxSplits: 1).map(String.init)
        guard let verb = tag.first?.lowercased() else { return (line, nil) }
        let arg = tag.count > 1 ? tag[1].trimmingCharacters(in: .whitespaces) : ""
        func agent() -> Agent? { Int32(arg).flatMap { pid in agents.first { $0.id == pid } } }
        switch verb {
        case "pause": return (text, agent().map { .pause($0.id, $0.project) })
        case "stop": return (text, agent().map { .stop($0.id, $0.project) })
        case "close_idle": return (text, .closeIdle(Advice.oldIdle(agents).count))
        case "quit": return (text, arg.isEmpty ? nil : .quit(arg))
        case "keep_awake": return (text, .keepAwake)
        default: return (text, nil)
        }
    }
}

struct Note: Identifiable, Hashable {
    enum Level { case alert, warning, tip }
    let id: String
    let level: Level
    let text: String
    var action: Action? = nil
}

extension ProcessInfo.ThermalState {
    var word: String {
        switch self {
        case .nominal: "Cool"
        case .fair: "Warm"
        case .serious: "Hot"
        case .critical: "Max"
        @unknown default: "?"
        }
    }
    var level: Double {
        switch self {
        case .nominal: 0.2
        case .fair: 0.5
        case .serious: 0.8
        case .critical: 1
        @unknown default: 0
        }
    }
}

/// Plain rules. Fast, free, always on. The AI adds to these when asked.
enum Advice {
    static func health(_ s: Snapshot) -> Health {
        if s.thermal == .serious || s.thermal == .critical || s.pressure >= 4 { return .hot }
        if let b = s.battery, !b.onAC, b.percent <= 10 { return .hot }
        if s.thermal == .fair || s.pressure >= 2 || s.cpu > 0.85 || s.swapGB > 4 { return .warm }
        if let b = s.battery, !b.onAC, b.percent <= 25 { return .warm }
        return .good
    }

    /// Idle sessions untouched for more than an hour.
    static func oldIdle(_ agents: [Agent]) -> [Agent] {
        agents.filter { !$0.isWorking && ($0.lastActive.map { Date().timeIntervalSince($0) > 3600 } ?? false) }
    }

    static func notes(_ s: Snapshot, keepingAwake: Bool) -> [Note] {
        var n: [Note] = []
        let working = s.working, idle = s.idle
        let pauseTop = working.first.map { Action.pause($0.id, $0.project) }

        switch s.thermal {
        case .critical:
            n.append(Note(id: "heat", level: .alert, text: "The Mac is at its heat limit and is slowing itself down. Pause the busiest agent now.", action: pauseTop))
        case .serious:
            n.append(Note(id: "heat", level: .alert, text: "The Mac is hot. With no fan, it will slow down soon. Pause an agent or move heavy work to the cloud.", action: pauseTop))
        case .fair:
            n.append(Note(id: "heat", level: .warning, text: "The Mac is warm. Avoid starting builds or full test runs here."))
        default: break
        }

        if s.pressure >= 4 {
            n.append(Note(id: "mem", level: .alert, text: "Memory is almost full. Apps may freeze. Close idle sessions or browser tabs."))
        } else if s.pressure >= 2 || s.swapGB > 4 {
            let swap = s.swapGB >= 0.1 ? String(format: " (%.1f GB moved to disk)", s.swapGB) : ""
            n.append(Note(id: "mem", level: .warning, text: "Memory is tight\(swap). Close sessions you don't need."))
        }

        if let b = s.battery, !b.onAC {
            let left = b.minutesLeft.map { " (about \(timeText($0)) left)" } ?? ""
            if b.percent <= 15 {
                n.append(Note(id: "batt", level: .alert, text: "Battery is at \(b.percent)%\(left). Plug in now or the agents will stop."))
            } else if !working.isEmpty && b.percent <= 40 {
                n.append(Note(id: "batt", level: .warning, text: "On battery at \(b.percent)%\(left) with agents working. Plug in."))
            } else if !working.isEmpty {
                n.append(Note(id: "batt", level: .tip, text: "Running on battery\(left). Plug in for long runs."))
            }
        }

        if !keepingAwake && !s.otherCaffeinate && !s.agents.isEmpty {
            n.append(Note(id: "sleep", level: .warning, text: "Nothing keeps the Mac awake. If it sleeps, your agents stop.", action: .keepAwake))
        }

        if s.cpu > 0.85, let top = working.first {
            let what = top.busyChild.map { "\($0) in \(top.project)" } ?? top.project
            n.append(Note(id: "cpu", level: .warning, text: "CPU is nearly full. Busiest: \(what).", action: .pause(top.id, top.project)))
        }

        let busyChildren = working.filter { $0.busyChild != nil }
        if busyChildren.count >= 2 {
            let names = busyChildren.prefix(3).map { "\($0.busyChild!) (\($0.project))" }.joined(separator: ", ")
            n.append(Note(id: "parallel", level: .warning, text: "\(busyChildren.count) heavy jobs at once: \(names). Run them one at a time."))
        }

        if let other = s.others.first, other.cpu > 60 {
            let why = systemJobs[other.name].map { " (\($0))" } ?? ""
            n.append(Note(id: "other", level: .tip, text: "\(other.name)\(why) is using \(Int(other.cpu))% CPU. It is not an agent.",
                          action: other.isApp ? .quit(other.name) : nil))
        }

        let old = oldIdle(s.agents)
        if old.count >= 3 {
            let mb = old.reduce(0) { $0 + $1.memoryMB }
            n.append(Note(id: "idle", level: s.pressure >= 2 ? .warning : .tip,
                          text: "\(old.count) sessions have been idle for over an hour and hold \(memText(mb)). You can resume them later.",
                          action: .closeIdle(old.count)))
        }
        _ = idle

        if let job = s.heavyJob {
            n.append(Note(id: "heavyjob", level: .tip, text: "Heavy job running: \(job)"))
        }
        return n
    }

    /// The text the AI reads. Short, all numbers, no secrets.
    static func report(_ s: Snapshot) -> String {
        var lines: [String] = []
        lines.append("Machine: MacBook Air M4, 16 GB, no fan. \(s.cores) cores.")
        lines.append(String(format: "CPU: %.0f%% used. Memory: %.1f of %.0f GB used, %.1f GB swap, pressure %@.",
                            s.cpu * 100, s.memUsedGB, s.memTotalGB, s.swapGB,
                            s.pressure >= 4 ? "critical" : s.pressure >= 2 ? "warning" : "normal"))
        lines.append("Heat: \(s.thermal.word).")
        if let b = s.battery {
            lines.append("Battery: \(b.percent)%, \(b.onAC ? "plugged in" : "on battery")\(b.minutesLeft.map { ", \(timeText($0)) left" } ?? "").")
        }
        lines.append("Working agents (\(s.working.count)):")
        for a in s.working.prefix(12) {
            lines.append("- pid \(a.id): \(a.kind.rawValue) in \(a.project)\(a.title.map { " (\"\($0)\")" } ?? ""): \(Int(a.cpu))% CPU, \(memText(a.memoryMB))\(a.busyChild.map { ", running \($0)" } ?? "")")
        }
        let idle = s.idle
        lines.append("Idle agent sessions: \(idle.count), holding \(memText(idle.reduce(0) { $0 + $1.memoryMB })) in total. Idle for over an hour: \(oldIdle(s.agents).count).")
        if !s.others.isEmpty {
            lines.append("Other busy processes: " + s.others.map { "\($0.name) \(Int($0.cpu))%\($0.isApp ? " (app, can quit)" : " (system, leave alone)")" }.joined(separator: ", "))
        }
        if let job = s.heavyJob { lines.append("Heavy-job lock held by: \(job)") }
        return lines.joined(separator: "\n")
    }
}

/// macOS background jobs that often show up busy, in plain words.
let systemJobs: [String: String] = [
    "deleted": "macOS freeing disk space",
    "mds_stores": "Spotlight indexing",
    "mds": "Spotlight indexing",
    "mdworker_shared": "Spotlight indexing",
    "backupd": "Time Machine backup",
    "photoanalysisd": "Photos scanning your library",
    "WindowServer": "drawing the screen",
    "bird": "iCloud Drive syncing",
    "cloudd": "iCloud syncing",
    "softwareupdated": "macOS update",
    "kernel_task": "macOS cooling the chip",
]

func memText(_ mb: Double) -> String {
    mb >= 1024 ? String(format: "%.1f GB", mb / 1024) : "\(Int(mb)) MB"
}

func timeText(_ minutes: Int) -> String {
    minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
}

func agoText(_ date: Date?) -> String {
    guard let date else { return "" }
    let s = Int(Date().timeIntervalSince(date))
    if s < 60 { return "now" }
    if s < 3600 { return "\(s / 60)m ago" }
    if s < 86400 { return "\(s / 3600)h ago" }
    return "\(s / 86400)d ago"
}
