# Agent Bar

A small native macOS menu bar app (SwiftUI) that watches the Claude Code and Codex agents on this Mac.

- **Menu bar icon:** shows the Mac's health (a gauge when it's fine, a thermometer when it's busy, a flame when it's hot) and the number of agents working.
- **Gauges:** CPU, memory, heat (macOS thermal state) and battery.
- **Agents:** every Claude and Codex session, with its project, session title, CPU and memory. The CPU and memory include everything the agent started, such as `tsc` or `bun test`. Working agents are listed first, and idle ones are folded away.
- **Warnings and suggestions:** built-in rules that run all the time and cost nothing. **Ask** sends the numbers to Claude (Haiku) or Codex for advice. It can also ask by itself when the Mac gets too hot.
- **Do it / No** on every suggestion. "Do it" can only run actions from a fixed list: pause or resume an agent, stop an agent, close sessions idle for over an hour, quit a normal app, or keep the Mac awake. "No" hides a suggestion for an hour. Paused agents are resumed when the app quits.
- **Text box:** type a request such as "free up memory". Claude or Codex answers with suggestions that have the same buttons.
- **Lock screen, keep agents running:** keeps the Mac awake, then locks the screen. The shortcut is ⌘L while the panel is open.
- **Keep Mac awake:** stops idle sleep while the app runs. Closing the lid still puts the Mac to sleep.

## Build

```bash
heavy ./build.sh --install   # builds, copies to ~/Applications, starts it
"build/Agent Bar.app/Contents/MacOS/AgentBar" --dump   # print what it sees, then exit
```

It checks the Mac every 2 seconds while the panel is open and every 10 seconds while it's closed. It uses about 60 MB of memory.
