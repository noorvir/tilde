#!/usr/bin/env bash
# Provisions the Ubuntu 24.04 OrbStack VM ("tilde-linux") for building, testing, and
# running Tilde Linux with an interactive X11 desktop accessible from macOS Screen Sharing.
set -euo pipefail

VM_NAME="${TILDE_LINUX_VM:-tilde-linux}"

if ! command -v orb >/dev/null 2>&1; then
    echo "OrbStack CLI (orb) not found. Install OrbStack first." >&2
    exit 1
fi

orb start >/dev/null

if ! orb list -q | grep -qx "$VM_NAME"; then
    orb create ubuntu:noble "$VM_NAME"
fi

orb -m "$VM_NAME" bash -lc '
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

sudo apt-get update
sudo apt-get install -y \
    build-essential \
    pkg-config \
    curl \
    git \
    libssl-dev \
    libwebkit2gtk-4.1-dev \
    libgtk-3-dev \
    libayatana-appindicator3-dev \
    librsvg2-dev \
    patchelf \
    libx11-dev \
    libxtst-dev \
    xvfb \
    openbox \
    xfce4 \
    xfce4-terminal \
    x11vnc \
    dbus-x11 \
    xdotool \
    wmctrl \
    x11-utils \
    at-spi2-core \
    python3-pyatspi \
    python3-tk \
    python3-pil \
    ffmpeg

if ! command -v rustc >/dev/null 2>&1; then
    curl --proto "=https" --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable
fi

if ! command -v node >/dev/null 2>&1 || [ "$(node -v | sed "s/^v//; s/\..*//")" -lt 22 ]; then
    curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -
    sudo apt-get install -y nodejs
fi

if ! command -v go >/dev/null 2>&1; then
    sudo apt-get install -y golang-go
fi

echo "Provisioned $HOSTNAME: rustc=$(~/.cargo/bin/rustc --version 2>/dev/null || rustc --version), node=$(node -v), ffmpeg=$(ffmpeg -version | head -n1)"
'
