# Linux outside-in UX tests

Black-box specs of the built `tilde-desktop` Linux binary running on a real X11 desktop
(`Xvfb` + `openbox` + `dbus-run-session` + `at-spi-bus-launcher`). Tests drive the app
only through public interfaces: AT-SPI2 accessible roles and names, real X11 pointer and
keyboard events (`xdotool`), loopback MCP HTTP requests, and files written to disk.

## Run

From macOS (runs inside the `tilde-linux` OrbStack VM) or directly on Linux:

```sh
scripts/linux-ux.sh
```

To inspect and test the live Linux desktop UI from macOS Screen Sharing:

```sh
scripts/linux-vm-setup.sh
scripts/linux-vm-ui.sh
```

## Flows

| Story | What the real Linux app proves |
| --- | --- |
| `Settings window opens and exposes an authenticated MCP server` | Built binary renders `Tilde Settings`, writes mode-0600 `server.json`, rejects unauthenticated calls with 401, and answers MCP `initialize` and `tools/list`. |
| `Settings connects and disconnects an agent harness on disk` | Clicking `Connect Claude Code` and `Disconnect Claude Code` by accessible name updates `~/.claude.json` and `~/.claude/skills/tilde/SKILL.md` with the live MCP URL and token. |
| `An MCP agent starts a session, the user drags over another X11 app, notes it, and sends a report with a real screenshot` | External MCP `start_annotation` opens `Tilde HUD` and `Tilde Overlay` over a real X11 fixture app (`Tilde UX Fixture`); dragging a region, typing a comment, and clicking `Send` returns the Markdown report to `wait_for_annotation` and saves a PNG containing the fixture window pixels. |
| `Recording a screen clip with FFmpeg delivers a playable MP4 and poster PNG to the agent` | Clicking `Record` and `Stop recording` on `Tilde HUD`, then `Send`, saves a valid H.264 MP4 (verified by `ffprobe`) and poster PNG in the inbox folder. |
| `Closing a session cancels the waiting MCP agent and hides overlays` | Clicking `Close session` on `Tilde HUD` resolves a concurrent `wait_for_annotation` call with `"The user cancelled."` and hides `Tilde HUD` and `Tilde Overlay`. |

## Not covered

- **Wayland compositor plugins:** Standard Wayland restricts global pointer positions, overlay placement, window-stack reads, and synthetic scroll without compositor-specific plugins (GNOME Shell, KWin, or wlroots).
- **Wired iPhone USB capture:** Requires an external `usbmuxd` stream helper on Linux.
- **Audio microphone capture:** Headless `Xvfb` has no physical microphone device; video recording runs with `include_mic: false`.
