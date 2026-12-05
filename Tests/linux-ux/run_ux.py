#!/usr/bin/env python3
"""Outside-in black-box UX specs for the built Tilde Linux desktop binary on X11."""

from __future__ import annotations

import concurrent.futures
import json
import os
import stat
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Optional, Protocol

import pyatspi  # type: ignore[import-untyped]
from PIL import Image


class AccessibleExtents(Protocol):
    x: int
    y: int
    width: int
    height: int


class AccessibleComponent(Protocol):
    def getExtents(self, coord_type: int) -> AccessibleExtents: ...


class AccessibleStateSet(Protocol):
    def contains(self, state: int) -> bool: ...


class AccessibleNode(Protocol):
    name: str
    childCount: int

    def getRoleName(self) -> str: ...
    def getState(self) -> AccessibleStateSet: ...
    def queryComponent(self) -> AccessibleComponent: ...
    def __getitem__(self, index: int) -> "AccessibleNode": ...


@dataclass(frozen=True)
class ServerInfo:
    port: int
    url: str
    token: str


@dataclass(frozen=True)
class ScreenPoint:
    x: int
    y: int


def wait_until(
    description: str,
    predicate: Callable[[], Optional[object]],
    timeout_s: float = 20.0,
    interval_s: float = 0.15,
) -> object:
    deadline = time.monotonic() + timeout_s
    last_err: Optional[Exception] = None
    while time.monotonic() < deadline:
        try:
            result = predicate()
            if result is not None and result is not False:
                return result
        except Exception as err:
            last_err = err
        time.sleep(interval_s)
    detail = f" (last error: {last_err})" if last_err else ""
    raise TimeoutError(f"Timed out waiting for: {description}{detail}")


def read_server_info(state_dir: Path) -> Optional[ServerInfo]:
    path = state_dir / "server.json"
    if not path.is_file():
        return None
    raw = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        return None
    port = raw.get("port")
    url = raw.get("url")
    token = raw.get("token")
    if isinstance(port, int) and isinstance(url, str) and isinstance(token, str):
        return ServerInfo(port=port, url=url, token=token)
    return None


def mcp_request(
    server: ServerInfo,
    payload: dict[str, object],
    token: Optional[str] = None,
    session_header: Optional[str] = None,
    timeout_s: float = 30.0,
) -> tuple[int, dict[str, str], str]:
    body = json.dumps(payload).encode("utf-8")
    auth_token = server.token if token is None else token
    headers: dict[str, str] = {
        "Content-Type": "application/json",
        "Accept": "application/json",
        "Authorization": f"Bearer {auth_token}",
    }
    if session_header:
        headers["Mcp-Session-Id"] = session_header

    req = urllib.request.Request(server.url, data=body, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout_s) as resp:
            resp_headers = {k.lower(): v for k, v in resp.headers.items()}
            return resp.status, resp_headers, resp.read().decode("utf-8")
    except urllib.error.HTTPError as err:
        resp_headers = {k.lower(): v for k, v in err.headers.items()}
        return err.code, resp_headers, err.read().decode("utf-8", errors="replace")


def x11_window_ids(title: str) -> list[str]:
    proc = subprocess.run(
        ["xdotool", "search", "--onlyvisible", "--name", f"^{title}$"],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return []
    return [line.strip() for line in proc.stdout.splitlines() if line.strip()]


def wait_for_window(title: str, visible: bool = True, timeout_s: float = 15.0) -> str:
    if visible:
        found = wait_until(
            f"X11 window '{title}' visible",
            lambda: x11_window_ids(title)[0] if x11_window_ids(title) else None,
            timeout_s=timeout_s,
        )
        assert isinstance(found, str)
        return found

    wait_until(
        f"X11 window '{title}' hidden",
        lambda: True if not x11_window_ids(title) else None,
        timeout_s=timeout_s,
    )
    return ""


def iter_atspi_nodes(root: AccessibleNode) -> list[AccessibleNode]:
    stack: list[AccessibleNode] = [root]
    visited: list[AccessibleNode] = []
    while stack:
        node = stack.pop()
        visited.append(node)
        try:
            count = node.childCount
        except Exception:
            continue
        for idx in range(count - 1, -1, -1):
            try:
                child = node[idx]
                if child is not None:
                    stack.append(child)
            except Exception:
                continue
    return visited


def find_accessible_control(
    app_name_substr: str,
    role_names: set[str],
    accessible_name: str,
    require_enabled: bool = True,
) -> Optional[AccessibleNode]:
    desktop = pyatspi.Registry.getDesktop(0)
    for app_idx in range(desktop.childCount):
        try:
            app = desktop[app_idx]
        except Exception:
            continue
        if app is None:
            continue
        if app_name_substr.lower() not in (app.name or "").lower():
            continue
        for node in iter_atspi_nodes(app):
            try:
                role = node.getRoleName()
                name = (node.name or "").strip()
            except Exception:
                continue
            if role not in role_names or name != accessible_name:
                continue
            try:
                states = node.getState()
                showing = states.contains(pyatspi.STATE_SHOWING)
                enabled = states.contains(pyatspi.STATE_ENABLED)
                sensitive = states.contains(pyatspi.STATE_SENSITIVE)
            except Exception:
                continue
            if not showing:
                continue
            if require_enabled and (not enabled or not sensitive):
                continue
            return node
    return None


def control_center(node: AccessibleNode) -> Optional[ScreenPoint]:
    try:
        ext = node.queryComponent().getExtents(pyatspi.DESKTOP_COORDS)
    except Exception:
        return None
    if ext.width <= 0 or ext.height <= 0:
        return None
    return ScreenPoint(x=int(ext.x + ext.width // 2), y=int(ext.y + ext.height // 2))


def click_accessible_button(name: str, timeout_s: float = 15.0) -> None:
    def locate() -> Optional[ScreenPoint]:
        node = find_accessible_control(
            "tilde",
            {"push button", "button", "link", "page tab"},
            name,
            require_enabled=True,
        )
        if node is None:
            return None
        return control_center(node)

    pt = wait_until(f"enabled accessible control '{name}'", locate, timeout_s=timeout_s)
    assert isinstance(pt, ScreenPoint)
    subprocess.run(
        ["xdotool", "mousemove", "--sync", str(pt.x), str(pt.y), "click", "1"],
        check=True,
    )


def wait_for_accessible_text(name: str, role_names: set[str], timeout_s: float = 15.0) -> None:
    wait_until(
        f"accessible node '{name}'",
        lambda: find_accessible_control("tilde", role_names, name, require_enabled=False),
        timeout_s=timeout_s,
    )


def drag_region(x1: int, y1: int, x2: int, y2: int) -> None:
    subprocess.run(
        [
            "xdotool",
            "mousemove",
            "--sync",
            str(x1),
            str(y1),
            "mousedown",
            "1",
            "mousemove",
            "--sync",
            str(x2),
            str(y2),
            "mouseup",
            "1",
        ],
        check=True,
    )


def focus_and_type(text: str) -> None:
    subprocess.run(["xdotool", "type", "--delay", "12", "--", text], check=True)


def run_suite(binary: Path, repo_root: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="tilde-linux-ux-") as tmp_str:
        tmp = Path(tmp_str)
        home_dir = tmp / "home"
        state_dir = tmp / "state"
        inbox_dir = tmp / "inbox"
        home_dir.mkdir(parents=True, exist_ok=True)

        env = os.environ.copy()
        env["TILDE_HOME"] = str(home_dir)
        env["TILDE_STATE_DIR"] = str(state_dir)
        env["TILDE_INBOX"] = str(inbox_dir)
        env["GTK_MODULES"] = "gail:atk-bridge"
        env["ACCESSIBILITY_ENABLED"] = "1"
        env["NO_AT_BRIDGE"] = "0"
        env["WEBKIT_DISABLE_DMABUF_RENDERER"] = "1"

        fixture_script = repo_root / "Tests" / "linux-ux" / "fixture_window.py"
        fixture_proc = subprocess.Popen([sys.executable, str(fixture_script)], env=env)
        app_log_path = tmp / "tilde-desktop.log"
        app_log = app_log_path.open("wb")
        app_proc = subprocess.Popen(
            [str(binary)],
            env=env,
            stdout=app_log,
            stderr=subprocess.STDOUT,
        )

        try:
            # Story 1: Settings window opens and exposes an authenticated MCP server.
            print("[1/5] Settings window opens and exposes an authenticated MCP server")
            wait_for_window("Tilde UX Fixture", visible=True)
            wait_for_window("Tilde Settings", visible=True)

            server_obj = wait_until("server.json created", lambda: read_server_info(state_dir))
            assert isinstance(server_obj, ServerInfo)
            server = server_obj

            mode = stat.S_IMODE((state_dir / "server.json").stat().st_mode)
            assert mode == 0o600, f"Expected server.json mode 0600, got {oct(mode)}"

            unauth_code, _, _ = mcp_request(
                server,
                {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
                token="wrong-token",
            )
            assert unauth_code == 401, f"Expected 401 for bad token, got {unauth_code}"

            init_code, init_headers, init_body = mcp_request(
                server,
                {
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "initialize",
                    "params": {
                        "protocolVersion": "2025-11-25",
                        "clientInfo": {"name": "linux-ux-test"},
                    },
                },
            )
            assert init_code == 200, f"initialize failed: {init_code} {init_body}"
            mcp_session = init_headers.get("mcp-session-id")
            assert mcp_session, "Missing Mcp-Session-Id header"

            tools_code, _, tools_body = mcp_request(
                server,
                {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
                session_header=mcp_session,
            )
            assert tools_code == 200, f"tools/list failed: {tools_code}"
            assert "start_annotation" in tools_body
            assert "wait_for_annotation" in tools_body

            # Story 2: Settings connects and disconnects an agent harness on disk.
            print("[2/5] Settings connects and disconnects an agent harness on disk")
            click_accessible_button("Connect Claude Code")

            claude_cfg = home_dir / ".claude.json"
            claude_skill = home_dir / ".claude" / "skills" / "tilde" / "SKILL.md"
            wait_until("Claude Code config written", lambda: claude_cfg.is_file() or None)
            assert server.url in claude_cfg.read_text(encoding="utf-8")
            assert claude_skill.is_file(), "Claude Code SKILL.md missing"

            wait_for_accessible_text("Disconnect Claude Code", {"push button", "button"})
            click_accessible_button("Disconnect Claude Code")
            wait_until(
                "Claude Code entry removed",
                lambda: server.url not in claude_cfg.read_text(encoding="utf-8") or None,
            )
            wait_until("Claude Code skill removed", lambda: (not claude_skill.exists()) or None)

            # Story 3: MCP agent starts session, user drags over fixture app, adds note, sends report with real PNG.
            print("[3/5] MCP agent starts session, user drags over X11 fixture app, notes it, and sends screenshot")
            fixture_wid = wait_for_window("Tilde UX Fixture", visible=True)
            subprocess.run(["xdotool", "windowactivate", "--sync", fixture_wid], check=True)

            start_code, _, start_body = mcp_request(
                server,
                {
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {"name": "start_annotation", "arguments": {"wait_seconds": 0}},
                },
                session_header=mcp_session,
            )
            assert start_code == 200, f"start_annotation failed: {start_code} {start_body}"
            start_json = json.loads(start_body)
            start_text = start_json["result"]["content"][0]["text"]
            session_id = ""
            for line in start_text.splitlines():
                if "session_id:" in line:
                    session_id = line.split("session_id:", 1)[1].strip().split()[0].strip(".,`")
                    break
            assert len(session_id) == 8, f"Could not parse session_id from: {start_text}"

            wait_for_window("Tilde HUD", visible=True)
            overlay_wid = wait_for_window("Tilde Overlay", visible=True)
            subprocess.run(["xdotool", "windowactivate", "--sync", overlay_wid], check=True)

            # Drag a 180x110 box directly over the magenta fixture window at (140..600, 160..460).
            drag_region(190, 210, 370, 320)

            # Click the inline comment field by its accessible label, type feedback, and click Add Note.
            def locate_comment_box() -> Optional[ScreenPoint]:
                node = find_accessible_control(
                    "tilde",
                    {"entry", "text", "paragraph"},
                    "Note for Region",
                    require_enabled=True,
                )
                if node is None:
                    return None
                return control_center(node)

            box_pt = wait_until("accessible comment field 'Note for Region'", locate_comment_box)
            assert isinstance(box_pt, ScreenPoint)
            subprocess.run(
                ["xdotool", "mousemove", "--sync", str(box_pt.x), str(box_pt.y), "click", "1"],
                check=True,
            )
            focus_and_type("Increase contrast on the hero banner")
            click_accessible_button("Add Note")

            # Wait for the note count badge to enable Send, then start concurrent MCP waiter and click Send.
            wait_until(
                "Send button enabled",
                lambda: find_accessible_control("tilde", {"push button", "button"}, "Send", require_enabled=True),
            )

            with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
                wait_future = pool.submit(
                    mcp_request,
                    server,
                    {
                        "jsonrpc": "2.0",
                        "id": 4,
                        "method": "tools/call",
                        "params": {
                            "name": "wait_for_annotation",
                            "arguments": {"session_id": session_id, "wait_seconds": 25},
                        },
                    },
                    None,
                    mcp_session,
                    30.0,
                )
                click_accessible_button("Send")
                wait_code, _, wait_body = wait_future.result(timeout=30.0)

            assert wait_code == 200, f"wait_for_annotation failed: {wait_code} {wait_body}"
            assert "Increase contrast on the hero banner" in wait_body, f"Comment missing in MCP reply: {wait_body}"

            wait_for_window("Tilde Overlay", visible=False)
            wait_for_window("Tilde HUD", visible=False)

            report_dirs = sorted(p for p in inbox_dir.iterdir() if p.is_dir() and p.name.endswith(f"_{session_id}"))
            assert len(report_dirs) == 1, f"Expected 1 report folder for {session_id}, got {report_dirs}"
            report_dir = report_dirs[0]
            md_text = (report_dir / "feedback.md").read_text(encoding="utf-8")
            assert "Increase contrast on the hero banner" in md_text

            png_path = report_dir / "annotation-1.png"
            assert png_path.is_file(), "annotation-1.png missing"
            with Image.open(png_path) as img:
                width, height = img.size
                assert 160 <= width <= 200 and 90 <= height <= 130, f"Unexpected capture size: {width}x{height}"
                rgb_pixels = list(img.convert("RGB").getdata())
                magenta_count = sum(
                    1
                    for r, g, b in rgb_pixels
                    if abs(r - 0xCC) <= 6 and abs(g - 0x22) <= 6 and abs(b - 0x88) <= 6
                )
                assert magenta_count > 500, (
                    f"Captured screenshot did not capture fixture window behind overlay (magenta pixels={magenta_count})"
                )

            # Story 4: Recording a screen clip with FFmpeg delivers a playable MP4 and poster PNG.
            print("[4/5] Recording a screen clip with FFmpeg delivers a playable MP4 and poster PNG")
            rec_code, _, rec_body = mcp_request(
                server,
                {
                    "jsonrpc": "2.0",
                    "id": 5,
                    "method": "tools/call",
                    "params": {"name": "start_annotation", "arguments": {"wait_seconds": 0}},
                },
                session_header=mcp_session,
            )
            assert rec_code == 200
            rec_text = json.loads(rec_body)["result"]["content"][0]["text"]
            rec_session_id = ""
            for line in rec_text.splitlines():
                if "session_id:" in line:
                    rec_session_id = line.split("session_id:", 1)[1].strip().split()[0].strip(".,`")
                    break
            assert len(rec_session_id) == 8

            wait_for_window("Tilde HUD", visible=True)
            click_accessible_button("Record")
            wait_for_accessible_text("Stop recording", {"push button", "button"})
            # Allow FFmpeg to encode real frames from Xvfb before stopping.
            time.sleep(1.0)
            click_accessible_button("Stop recording")

            wait_until(
                "Send enabled after clip",
                lambda: find_accessible_control("tilde", {"push button", "button"}, "Send", require_enabled=True),
            )
            with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
                rec_wait_future = pool.submit(
                    mcp_request,
                    server,
                    {
                        "jsonrpc": "2.0",
                        "id": 6,
                        "method": "tools/call",
                        "params": {
                            "name": "wait_for_annotation",
                            "arguments": {"session_id": rec_session_id, "wait_seconds": 25},
                        },
                    },
                    None,
                    mcp_session,
                    30.0,
                )
                click_accessible_button("Send")
                rec_wait_code, _, rec_wait_body = rec_wait_future.result(timeout=30.0)

            assert rec_wait_code == 200
            assert "annotation-1.mp4" in rec_wait_body, f"Video link missing: {rec_wait_body}"

            rec_dirs = sorted(p for p in inbox_dir.iterdir() if p.is_dir() and p.name.endswith(f"_{rec_session_id}"))
            assert len(rec_dirs) == 1
            mp4_path = rec_dirs[0] / "annotation-1.mp4"
            assert mp4_path.is_file() and mp4_path.stat().st_size > 512, "Recorded MP4 missing or empty"
            probe = subprocess.run(
                [
                    "ffprobe",
                    "-v",
                    "error",
                    "-select_streams",
                    "v:0",
                    "-show_entries",
                    "stream=codec_name",
                    "-of",
                    "default=nw=1:nk=1",
                    str(mp4_path),
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            assert probe.stdout.strip() == "h264", f"Expected h264 stream, got: {probe.stdout!r}"
            assert (rec_dirs[0] / "annotation-1.png").is_file(), "Recording poster PNG missing"

            # Story 5: Closing a session cancels the waiting MCP agent and hides overlays.
            print("[5/5] Closing a session cancels the waiting MCP agent and hides overlays")
            cancel_code, _, cancel_body = mcp_request(
                server,
                {
                    "jsonrpc": "2.0",
                    "id": 7,
                    "method": "tools/call",
                    "params": {"name": "start_annotation", "arguments": {"wait_seconds": 0}},
                },
                session_header=mcp_session,
            )
            assert cancel_code == 200
            cancel_text = json.loads(cancel_body)["result"]["content"][0]["text"]
            cancel_session_id = ""
            for line in cancel_text.splitlines():
                if "session_id:" in line:
                    cancel_session_id = line.split("session_id:", 1)[1].strip().split()[0].strip(".,`")
                    break
            assert len(cancel_session_id) == 8

            wait_for_window("Tilde HUD", visible=True)
            with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
                cancel_future = pool.submit(
                    mcp_request,
                    server,
                    {
                        "jsonrpc": "2.0",
                        "id": 8,
                        "method": "tools/call",
                        "params": {
                            "name": "wait_for_annotation",
                            "arguments": {"session_id": cancel_session_id, "wait_seconds": 20},
                        },
                    },
                    None,
                    mcp_session,
                    25.0,
                )
                click_accessible_button("Close session")
                done_code, _, done_body = cancel_future.result(timeout=25.0)

            assert done_code == 200
            assert "cancelled" in done_body.lower(), f"Expected cancellation notice, got: {done_body}"
            wait_for_window("Tilde HUD", visible=False)
            wait_for_window("Tilde Overlay", visible=False)

            print("All 5 Linux outside-in UX stories passed.")
        except Exception:
            app_log.flush()
            log_tail = app_log_path.read_text(encoding="utf-8", errors="replace")[-3000:]
            print("\n--- tilde-desktop log tail ---\n" + log_tail, file=sys.stderr)
            raise
        finally:
            app_proc.terminate()
            fixture_proc.terminate()
            try:
                app_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                app_proc.kill()
            try:
                fixture_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                fixture_proc.kill()
            app_log.close()


def main() -> None:
    if len(sys.argv) != 2:
        print("Usage: run_ux.py <path-to-tilde-desktop-binary>", file=sys.stderr)
        sys.exit(2)
    binary = Path(sys.argv[1]).resolve()
    if not binary.is_file():
        print(f"Binary not found: {binary}", file=sys.stderr)
        sys.exit(2)
    repo_root = Path(__file__).resolve().parents[2]
    run_suite(binary, repo_root)


if __name__ == "__main__":
    main()
