import AppKit
import SwiftUI

struct Panel: View {
    @EnvironmentObject var store: Store
    @ObservedObject var ai: AIAdvisor
    @State private var request = ""
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            stats
            if !warnings.isEmpty { notes }
            agents
            if !store.paused.isEmpty { pausedList }
            if ai.running || ai.error != nil || !ai.lines.isEmpty { answer }
            promptField
            lockButton
        }
        .padding(16)
        .frame(width: 320)
        .onAppear { store.refresh(); store.setInterval(2) }
        .onDisappear { store.setInterval(10) }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Circle().fill(store.health.color).frame(width: 9, height: 9)
            Text(store.health.headline).font(.headline)
            Text("\(store.snap.working.count) working")
                .font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            settings
        }
    }

    private var settings: some View {
        Menu {
            Toggle("Keep Mac awake", isOn: $store.keepAwake)
            Toggle("Ask AI when the Mac gets too hot", isOn: $store.autoAsk)
            Toggle("Open at login", isOn: Binding(get: { store.openAtLogin }, set: { store.setOpenAtLogin($0) }))
            Picker("Ask with", selection: $ai.provider) {
                ForEach(AIAdvisor.Provider.allCases) { Text($0.rawValue).tag($0) }
            }
            Divider()
            Button("Activity Monitor") {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
            }
            Button("Quit Agent Bar") { NSApp.terminate(nil) }
        } label: {
            Image(systemName: "ellipsis.circle").foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    // MARK: Numbers

    private var stats: some View {
        let s = store.snap
        return HStack(spacing: 0) {
            Stat(value: "\(Int(s.cpu * 100))%", label: "CPU",
                 color: s.cpu >= 0.85 ? .red : s.cpu >= 0.6 ? .orange : .primary)
            Stat(value: String(format: "%.0f GB", s.memUsedGB), label: "Memory",
                 color: s.pressure >= 4 ? .red : s.pressure >= 2 ? .orange : .primary)
            Stat(value: s.thermal.word, label: "Heat",
                 color: s.thermal == .nominal ? .primary : s.thermal == .fair ? .orange : .red)
            if let b = s.battery {
                Stat(value: "\(b.percent)%", label: b.onAC ? "Plugged in" : "Battery",
                     color: !b.onAC && b.percent <= 20 ? .red : .primary)
            }
        }
    }

    // MARK: Warnings (tips stay out of the way)

    private var warnings: [Note] { store.notes.filter { $0.level != .tip || $0.action != nil }.prefix(3).map { $0 } }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(warnings) { n in
                Label {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(.init(n.text)).fixedSize(horizontal: false, vertical: true)
                        DoItRow(action: n.action, perform: store.perform, dismiss: { store.dismiss(n) })
                    }
                } icon: {
                    Image(systemName: n.level.symbol).foregroundStyle(n.level.color)
                }
                .font(.callout)
            }
        }
    }

    private var pausedList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(store.paused.keys.sorted(), id: \.self) { pid in
                HStack {
                    Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
                    Text("\(store.paused[pid]?.project ?? "Agent") is paused")
                    Spacer()
                    Button("Resume") { store.resume(pid) }.controlSize(.small)
                }
                .font(.callout)
            }
        }
    }

    // MARK: Agents

    private var agents: some View {
        let working = store.snap.working, idle = store.snap.idle
        return VStack(alignment: .leading, spacing: 2) {
            if working.isEmpty {
                Text("No agents working right now.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(working.prefix(6)) { AgentRow(agent: $0) }
            if working.count > 6 {
                Text("+ \(working.count - 6) more working").font(.caption).foregroundStyle(.secondary)
            }
            if !idle.isEmpty {
                Text("\(idle.count) idle · \(memText(idle.reduce(0) { $0 + $1.memoryMB }))")
                    .font(.caption).foregroundStyle(.tertiary)
                    .padding(.top, 4)
            }
        }
    }

    // MARK: AI answer

    private var answer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if ai.running {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Asking \(ai.provider.rawValue)…").foregroundStyle(.secondary)
                }
            } else if let e = ai.error {
                Text(e).foregroundStyle(.red)
            } else {
                ForEach(ai.lines, id: \.self) { line in
                    let s = store.suggestion(line)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("• " + s.text).fixedSize(horizontal: false, vertical: true)
                        DoItRow(action: s.action,
                                perform: { store.perform($0); ai.remove(line) },
                                dismiss: { ai.remove(line) })
                    }
                    .padding(.bottom, 4)
                }
            }
        }
        .font(.callout)
        .textSelection(.enabled)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
    }

    // MARK: Prompt and lock

    private var promptField: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles").foregroundStyle(.purple)
            TextField("Ask \(ai.provider.rawValue), or tell it what to do…", text: $request)
                .textFieldStyle(.plain)
                .focused($typing)
                .onSubmit(send)
            if ai.running {
                Button { ai.cancel() } label: { Image(systemName: "stop.circle.fill") }
                    .buttonStyle(.borderless).help("Stop")
            } else {
                Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title3) }
                    .buttonStyle(.borderless)
                    .disabled(!ai.available(ai.provider))
                    .help(request.isEmpty ? "Ask for suggestions" : "Send")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
    }

    private func send() {
        guard !ai.running else { return }
        store.ask(request.trimmingCharacters(in: .whitespacesAndNewlines))
        request = ""
    }

    private var lockButton: some View {
        Button { store.lockScreen() } label: {
            Label("Lock screen, keep agents running", systemImage: "lock.fill").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .keyboardShortcut("l")
    }
}

// MARK: - Pieces

/// "Do it" (when there is something the app can do) and "No".
struct DoItRow: View {
    let action: Action?
    let perform: (Action) -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if let action {
                Button("Do it: \(action.label)") { perform(action) }
                    .buttonStyle(.borderedProminent).tint(.accentColor)
            }
            Button("No", action: dismiss)
        }
        .controlSize(.small)
        .lineLimit(1)
    }
}

struct Stat: View {
    let value: String
    let label: String
    var color: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.system(.title3, design: .rounded).weight(.semibold))
                .foregroundStyle(color).monospacedDigit()
                .contentTransition(.numericText())
                .animation(.smooth, value: value)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AgentRow: View {
    let agent: Agent

    var body: some View {
        HStack(spacing: 8) {
            Text(agent.title ?? agent.project).lineLimit(1)
            Spacer(minLength: 6)
            Text(agent.kind == .codex ? "Codex · \(Int(agent.cpu.rounded()))%" : "\(Int(agent.cpu.rounded()))%")
                .foregroundStyle(agent.cpu >= 80 ? .red : agent.cpu >= 40 ? .orange : .secondary)
                .monospacedDigit()
        }
        .font(.callout)
        .padding(.vertical, 3)
        .help("\(agent.project) · \(memText(agent.memoryMB))\(agent.busyChild.map { " · running \($0)" } ?? "")")
        .contextMenu {
            Button("Show Folder in Finder") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: agent.path)
            }
        }
    }
}

extension Health {
    var color: Color {
        switch self {
        case .good: .green
        case .warm: .orange
        case .hot: .red
        }
    }
}

extension Note.Level {
    var symbol: String {
        switch self {
        case .alert: "exclamationmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .tip: "lightbulb.fill"
        }
    }
    var color: Color {
        switch self {
        case .alert: .red
        case .warning: .orange
        case .tip: .yellow
        }
    }
}
