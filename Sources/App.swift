import SwiftUI

@main
struct AgentBarApp: App {
    @StateObject private var store = Store()

    init() {
        // `AgentBar --dump` prints what the app sees and exits. Handy for checking detection.
        if CommandLine.arguments.contains("--dump") {
            let sampler = Sampler()
            _ = sampler.sample()
            Thread.sleep(forTimeInterval: 1)
            let s = sampler.sample()
            print(Advice.report(s))
            print("Health: \(Advice.health(s))")
            for n in Advice.notes(s, keepingAwake: true) { print("[\(n.level)] \(n.text)") }
            for a in s.agents.sorted(by: { $0.cpu > $1.cpu }).prefix(8) {
                print("  \(a.kind.rawValue) pid \(a.id) \(a.project) \(a.title ?? "-") \(Int(a.cpu))% \(memText(a.memoryMB)) \(agoText(a.lastActive)) working=\(a.isWorking)")
            }
            exit(0)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            Panel(ai: store.ai).environmentObject(store)
        } label: {
            MenuLabel(store: store)
        }
        .menuBarExtraStyle(.window)
    }
}

/// The icon in the menu bar: a symbol for the Mac's health and the number of working agents.
struct MenuLabel: View {
    @ObservedObject var store: Store

    private static let mark: NSImage? = {
        guard let p = Bundle.main.path(forResource: "menubar", ofType: "png"),
              let img = NSImage(contentsOfFile: p) else { return nil }
        img.isTemplate = true
        return img
    }()

    var body: some View {
        let n = store.snap.working.count
        HStack(spacing: 3) {
            if let m = MenuLabel.mark {
                Image(nsImage: m).renderingMode(.template).foregroundStyle(store.health.color)
            } else {
                Image(systemName: store.health.symbol)
            }
            if n > 0 { Text("\(n)") }
        }
    }
}
