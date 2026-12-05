#!/usr/bin/env bash
# Runs the full Linux test and outside-in X11 UX suite against the real built tilde-desktop binary.
# On macOS, builds the static frontend once and delegates Linux build and X11 tests into OrbStack.
# On Linux, runs inside an isolated Xvfb + Openbox + D-Bus + AT-SPI2 session.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VM_NAME="${TILDE_LINUX_VM:-tilde-linux}"
TIME_LIMIT="${TILDE_UX_LIMIT:-180}"

if [ "$(uname -s)" = "Darwin" ]; then
    if ! command -v orb >/dev/null 2>&1; then
        echo "OrbStack CLI (orb) not found. Run scripts/linux-vm-setup.sh first." >&2
        exit 1
    fi

    cd "$REPO_ROOT/desktop"
    if [ ! -d node_modules ]; then
        npm install
    fi
    npm run sync-drawing
    npm run build

    orb start >/dev/null
    exec orb -m "$VM_NAME" bash -lc "export PATH=\"\$HOME/.cargo/bin:\$PATH\" TILDE_SKIP_FRONTEND_BUILD=1 CARGO_TARGET_DIR=\"\$HOME/.cache/tilde-target\"; cd \"$REPO_ROOT\" && exec ./scripts/linux-ux.sh"
fi

export PATH="$HOME/.cargo/bin:$PATH"
export GOTOOLCHAIN="${GOTOOLCHAIN:-go1.27.3}"
TARGET_DIR="${CARGO_TARGET_DIR:-$REPO_ROOT/target}"
cd "$REPO_ROOT"

if [ "${TILDE_SKIP_FRONTEND_BUILD:-0}" != "1" ]; then
    cd "$REPO_ROOT/desktop"
    if [ ! -d node_modules ]; then
        npm install
    fi
    npm run sync-drawing
    npm run build
    cd "$REPO_ROOT"
fi

cargo test --workspace --no-run
cargo build --bin tilde-desktop --features custom-protocol

# Run unit, Swift contract, X11 backend integration, Go tproxy, and outside-in black-box UX specs.
started="$(date +%s)"
xvfb-run -a -s "-screen 0 1280x800x24 -ac" dbus-run-session -- bash -euo pipefail -c "
export GTK_MODULES=gail:atk-bridge
export ACCESSIBILITY_ENABLED=1
export NO_AT_BRIDGE=0
export WEBKIT_DISABLE_DMABUF_RENDERER=1

gsettings set org.gnome.desktop.interface toolkit-accessibility true 2>/dev/null || true

if [ -x /usr/libexec/at-spi-bus-launcher ]; then
    /usr/libexec/at-spi-bus-launcher --launch-immediately >/dev/null 2>&1 &
fi

openbox >/tmp/tilde-openbox.log 2>&1 &
wm_pid=\$!
trap 'kill \$wm_pid 2>/dev/null || true' EXIT

for _ in \$(seq 1 40); do
    if xprop -root _NET_SUPPORTING_WM_CHECK 2>/dev/null | grep -q 'window id'; then
        break
    fi
    sleep 0.1
done

cargo test --workspace
(cd \"$REPO_ROOT/proxy\" && go test ./...)
python3 \"$REPO_ROOT/Tests/linux-ux/run_ux.py\" \"$TARGET_DIR/debug/tilde-desktop\"
"

took="$(($(date +%s) - started))"
echo "Linux UX suite finished in ${took}s (limit ${TIME_LIMIT}s)."
if [ "$took" -gt "$TIME_LIMIT" ]; then
    echo "Exceeded time budget (${took}s > ${TIME_LIMIT}s)." >&2
    exit 4
fi
