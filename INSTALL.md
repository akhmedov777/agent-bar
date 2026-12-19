# Install Agent Bar

Agent Bar is a small app that sits in the menu bar at the top of the screen. It shows how hard your Mac is working and which agents are running.

## Steps

1. Download `AgentBar.dmg` from https://github.com/akhmedov777/agent-bar/releases/latest and double-click it.
2. Drag **Agent Bar** onto the **Applications** folder in the window that opens.
3. Open **Applications** and double-click **Agent Bar**.
4. If the Mac says it "cannot verify" the app:
   open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**.
   You only need to do this once.
5. Look at the menu bar at the top of the screen. The Agent Bar icon is there. Click it to open the panel.

## Start it when the Mac starts (optional)

Click the icon, open the **•••** menu, and turn on **Open at login**.

## Make a new installer after changing the code

```bash
cd ~/Documents/start-up/agent-bar
heavy ./build.sh --dmg
```
