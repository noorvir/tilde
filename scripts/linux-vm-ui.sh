#!/usr/bin/env bash
# Starts an interactive XFCE X11 desktop inside the OrbStack VM ("tilde-linux") with x11vnc
# and launches the built Tilde Linux desktop app inside it. Open vnc://<vm>.orb.local:5900
# in macOS Screen Sharing to interact with Tilde Linux directly from your Mac.
set -euo pipefail

VM_NAME="${TILDE_LINUX_VM:-tilde-linux}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VNC_PORT="${TILDE_LINUX_VNC_PORT:-5900}"

if [ "$(uname -s)" = "Darwin" ]; then
    cd "$REPO_ROOT/desktop"
    if [ ! -d node_modules ]; then
        npm install
    fi
    npm run sync-drawing
    npm run build

    orb start >/dev/null
    orb -m "$VM_NAME" bash -lc "export PATH=\"\$HOME/.cargo/bin:\$PATH\" CARGO_TARGET_DIR=\"\$HOME/.cache/tilde-target\" TILDE_LINUX_VNC_PORT=\"$VNC_PORT\"; exec \"$REPO_ROOT/scripts/linux-vm-ui.sh\""

    echo "Tilde Linux desktop is running inside OrbStack VM '$VM_NAME'."
    echo "Connect from macOS Screen Sharing: vnc://${VM_NAME}.orb.local:${VNC_PORT}"
    if [ "${TILDE_OPEN_VNC:-1}" = "1" ] && command -v open >/dev/null 2>&1; then
        open "vnc://${VM_NAME}.orb.local:${VNC_PORT}"
    fi
    exit 0
fi

export PATH="$HOME/.cargo/bin:$PATH"
TARGET_DIR="${CARGO_TARGET_DIR:-$REPO_ROOT/target}"
PID_FILE="/tmp/tilde-vm-ui.pids"

cd "$REPO_ROOT"
cargo build --bin tilde-desktop --features custom-protocol

if [ -f "$PID_FILE" ]; then
    while read -r pid; do
        [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
    done < "$PID_FILE"
    rm -f "$PID_FILE"
    sleep 0.4
fi

setsid Xvfb :1 -screen 0 1440x900x24 -ac >/tmp/tilde-xvfb.log 2>&1 </dev/null &
echo $! >> "$PID_FILE"

for _ in $(seq 1 40); do
    if DISPLAY=:1 xdpyinfo >/dev/null 2>&1; then
        break
    fi
    sleep 0.15
done

eval "$(dbus-launch --sh-syntax)"
export DBUS_SESSION_BUS_ADDRESS
export DBUS_SESSION_BUS_PID
echo "$DBUS_SESSION_BUS_PID" >> "$PID_FILE"

setsid env DISPLAY=:1 DBUS_SESSION_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS" startxfce4 >/tmp/tilde-xfce.log 2>&1 </dev/null &
echo $! >> "$PID_FILE"
sleep 1.5

setsid x11vnc -display :1 -rfbport "$VNC_PORT" -listen 0.0.0.0 -forever -shared -nopw >/tmp/tilde-vnc.log 2>&1 </dev/null &
echo $! >> "$PID_FILE"

for _ in $(seq 1 30); do
    if ss -ltn | grep -q ":${VNC_PORT} "; then
        break
    fi
    sleep 0.2
done

setsid env \
    DISPLAY=:1 \
    DBUS_SESSION_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS" \
    GTK_MODULES=gail:atk-bridge \
    ACCESSIBILITY_ENABLED=1 \
    NO_AT_BRIDGE=0 \
    WEBKIT_DISABLE_DMABUF_RENDERER=1 \
    "$TARGET_DIR/debug/tilde-desktop" >/tmp/tilde-desktop.log 2>&1 </dev/null &
echo $! >> "$PID_FILE"

for _ in $(seq 1 40); do
    if DISPLAY=:1 xdotool search --onlyvisible --name "^Tilde Settings$" >/dev/null 2>&1; then
        break
    fi
    sleep 0.25
done
