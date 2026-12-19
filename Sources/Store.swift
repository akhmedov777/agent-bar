import AppKit
import Foundation
import IOKit.pwr_mgt
import ServiceManagement
import UserNotifications

@MainActor
final class Store: ObservableObject {
    @Published private(set) var snap = Snapshot()
    @Published private(set) var health: Health = .good
    @Published private(set) var notes: [Note] = []
    @Published private(set) var cpuHistory: [Double] = []

    @Published var keepAwake: Bool {
        didSet { UserDefaults.standard.set(keepAwake, forKey: "keepAwake"); applyAwake() }
    }
    @Published var autoAsk: Bool {
        didSet { UserDefaults.standard.set(autoAsk, forKey: "autoAsk") }
    }
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled
    /// Agents paused with "Do it". pid -> (project, every pid in its tree).
    @Published private(set) var paused: [Int32: (project: String, tree: [Int32])] = [:]
    @Published private(set) var dismissed: [String: Date] = [:]

    let ai = AIAdvisor()

    private let sampler = Sampler()
    private let queue = DispatchQueue(label: "agentbar.sample", qos: .utility)
    private var timer: Timer?
    private var assertion: IOPMAssertionID = 0
    private var lastAlertAt = Date.distantPast
    private var lastAutoAskAt = Date.distantPast
    private var sampling = false

    init() {
        let d = UserDefaults.standard
        d.register(defaults: ["keepAwake": true, "autoAsk": true])
        keepAwake = d.bool(forKey: "keepAwake")
        autoAsk = d.bool(forKey: "autoAsk")
        applyAwake()
        // If the app crashed while agents were paused, wake them up.
        for pid in (d.array(forKey: "pausedTree") as? [Int] ?? []) { kill(Int32(pid), SIGCONT) }
        d.removeObject(forKey: "pausedTree")
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resumeAll() }
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        refresh()
        setInterval(10)
    }

    /// 2 seconds while the panel is open, 10 seconds while it is closed.
    func setInterval(_ seconds: TimeInterval) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer?.tolerance = seconds * 0.2
    }

    func refresh() {
        guard !sampling else { return }
        sampling = true
        queue.async { [sampler] in
            let s = sampler.sample()
            Task { @MainActor in self.apply(s) }
        }
    }

    private func apply(_ s: Snapshot) {
        sampling = false
        let before = health
        snap = s
        health = Advice.health(s)
        notes = visible(Advice.notes(s, keepingAwake: keepAwake))
        paused = paused.filter { kill($0.key, 0) == 0 }   // forget agents that ended
        cpuHistory.append(s.cpu)
        if cpuHistory.count > 40 { cpuHistory.removeFirst(cpuHistory.count - 40) }

        if health == .hot && before != .hot {
            alert()
            if autoAsk, Date().timeIntervalSince(lastAutoAskAt) > 15 * 60 {
                lastAutoAskAt = Date()
                ask()
            }
        }
    }

    func ask(_ request: String = "") {
        var report = Advice.report(snap)
        if !paused.isEmpty { report += "\nPaused by the owner: " + paused.values.map(\.project).joined(separator: ", ") }
        ai.ask(report: report, request: request)
    }

    // MARK: Suggestions: Do it / No

    private func visible(_ notes: [Note]) -> [Note] {
        notes.filter { n in dismissed[n.id].map { Date().timeIntervalSince($0) > 3600 } ?? true }
    }

    /// "No" on a rule: hide it for an hour.
    func dismiss(_ note: Note) {
        dismissed[note.id] = Date()
        notes.removeAll { $0.id == note.id }
    }

    /// An AI line split into text and a checked action (nil when the action no longer makes sense).
    func suggestion(_ line: String) -> (text: String, action: Action?) {
        let (text, action) = Action.parse(line, agents: snap.agents)
        if case .closeIdle(let n) = action, n == 0 { return (text, nil) }
        if case .quit(let name) = action, app(named: name) == nil { return (text, nil) }
        if case .keepAwake = action, keepAwake { return (text, nil) }
        return (text, action)
    }

    func perform(_ action: Action) {
        switch action {
        case .pause(let pid, let project):
            guard let a = snap.agents.first(where: { $0.id == pid }) else { break }
            for p in a.tree { kill(p, SIGSTOP) }
            paused[pid] = (project, a.tree)
            savePaused()
        case .stop(let pid, _):
            resume(pid)
            kill(pid, SIGTERM)
        case .closeIdle:
            for a in Advice.oldIdle(snap.agents) where paused[a.id] == nil { kill(a.id, SIGTERM) }
        case .quit(let name):
            app(named: name)?.terminate()
        case .keepAwake:
            keepAwake = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.refresh() }
    }

    func resume(_ pid: Int32) {
        guard let p = paused.removeValue(forKey: pid) else { return }
        for t in p.tree.reversed() { kill(t, SIGCONT) }
        savePaused()
    }

    func resumeAll() { for pid in Array(paused.keys) { resume(pid) } }

    private func savePaused() {
        UserDefaults.standard.set(paused.values.flatMap(\.tree).map(Int.init), forKey: "pausedTree")
    }

    private func app(named name: String) -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first {
            $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier &&
            ($0.localizedName == name || $0.bundleURL?.lastPathComponent == "\(name).app")
        }
    }

    // MARK: Keep awake / lock

    private func applyAwake() {
        if keepAwake, assertion == 0 {
            IOPMAssertionCreateWithName("PreventUserIdleSystemSleep" as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "Agent Bar: agents are working" as CFString,
                                        &assertion)
        } else if !keepAwake, assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
        if !snap.agents.isEmpty { notes = visible(Advice.notes(snap, keepingAwake: keepAwake)) }
    }

    /// Locks the screen. Agents keep running because the Mac is kept awake first.
    func lockScreen() {
        if !keepAwake { keepAwake = true }
        typealias Lock = @convention(c) () -> Int32
        if let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let sym = dlsym(h, "SACLockScreenImmediate") {
            _ = unsafeBitCast(sym, to: Lock.self)()
            return
        }
        // Fallback: the Ctrl+Cmd+Q shortcut.
        NSAppleScript(source: "tell application \"System Events\" to keystroke \"q\" using {command down, control down}")?
            .executeAndReturnError(nil)
    }

    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Agent Bar: login item change failed: \(error)")
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func alert() {
        guard Date().timeIntervalSince(lastAlertAt) > 10 * 60 else { return }
        lastAlertAt = Date()
        let c = UNMutableNotificationContent()
        c.title = "Mac is \(health == .hot ? "too hot" : "busy")"
        c.body = notes.first(where: { $0.level == .alert })?.text ?? "\(snap.working.count) agents working."
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "health", content: c, trigger: nil))
    }
}

// MARK: - AI advisor

@MainActor
final class AIAdvisor: ObservableObject {
    enum Provider: String, CaseIterable, Identifiable {
        case claude = "Claude", codex = "Codex"
        var id: String { rawValue }
    }

    @Published var provider: Provider {
        didSet { UserDefaults.standard.set(provider.rawValue, forKey: "provider") }
    }
    @Published private(set) var lines: [String] = []
    @Published private(set) var running = false
    @Published private(set) var error: String?
    @Published private(set) var askedAt: Date?

    private var process: Process?

    init() {
        provider = Provider(rawValue: UserDefaults.standard.string(forKey: "provider") ?? "") ?? .claude
    }

    func available(_ p: Provider) -> Bool { Self.binary(p) != nil }

    func ask(report: String, request: String = "") {
        guard !running else { return }
        guard let bin = Self.binary(provider) else {
            error = "\(provider.rawValue) CLI not found."
            return
        }
        running = true
        error = nil
        let task = request.isEmpty
            ? "Give 2 to 4 actions the owner should take right now to keep the Mac cool, responsive and the agents running."
            : "The owner asks: <<\(request)>>. Answer with 1 to 4 actions that do what they ask."
        let prompt = """
        You watch a Mac that runs many AI coding agents (Claude Code and Codex) at once.
        Current state:
        \(report)

        \(task)
        Rules: plain English, short sentences, one action per line, start each line with a verb, name the project when it matters.
        No intro, no headings, no numbering, no markdown. If everything is fine, say so in one line.
        The app can do some actions with one click. When a line matches one, end it with exactly one tag:
        [pause PID] pause an agent (it can be resumed), [stop PID] stop an agent, [close_idle] close sessions idle over an hour,
        [quit AppName] quit an app marked "can quit", [keep_awake] keep the Mac awake.
        Use only PIDs from the list above. Never pause or stop the agent whose title is about this Mac's agents or locking.
        Lines without a matching action get no tag.
        """
        let tmp = FileManager.default.temporaryDirectory
        let out = tmp.appendingPathComponent("agentbar-answer.txt")
        try? FileManager.default.removeItem(at: out)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.currentDirectoryURL = tmp
        switch provider {
        case .claude:
            p.arguments = ["-p", prompt, "--model", "haiku", "--tools", "",
                           "--strict-mcp-config", "--no-session-persistence"]
        case .codex:
            p.arguments = ["exec", "--skip-git-repo-check", "--ephemeral", "-s", "read-only",
                           "-o", out.path, prompt]
        }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        process = p

        let provider = provider
        DispatchQueue.global(qos: .utility).async {
            var text = ""
            var failure: String?
            do {
                try p.run()
                // Give up after 2 minutes.
                DispatchQueue.global().asyncAfter(deadline: .now() + 120) { if p.isRunning { p.terminate() } }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                text = provider == .codex
                    ? ((try? String(contentsOf: out, encoding: .utf8)) ?? "")
                    : (String(data: data, encoding: .utf8) ?? "")
                if p.terminationStatus != 0 && text.isEmpty { failure = "\(provider.rawValue) did not answer (exit \(p.terminationStatus))." }
            } catch {
                failure = error.localizedDescription
            }
            let lines = text.split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "-•*")) }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            Task { @MainActor in
                self.running = false
                self.process = nil
                if let failure { self.error = failure } else {
                    self.lines = Array(lines.prefix(5))
                    self.askedAt = Date()
                }
            }
        }
    }

    func cancel() { process?.terminate() }

    /// "No" or "Do it" on an AI line removes it.
    func remove(_ line: String) { lines.removeAll { $0 == line } }

    static func binary(_ p: Provider) -> String? {
        let name = p == .claude ? "claude" : "codex"
        let home = NSHomeDirectory()
        return ["\(home)/.local/bin/\(name)", "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)",
                "\(home)/.bun/bin/\(name)", "\(home)/.npm-global/bin/\(name)"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
