#!/bin/sh
# Removes Tilde from this Mac, then installs a release as on a Mac that never had it: for a
# test of the first install, with every permission question and the agent setup.
#   scripts/fresh-install.sh              the newest release on GitHub, a pre-release included
#   scripts/fresh-install.sh v0.3.12      that release
#   scripts/fresh-install.sh --local      the app built from this checkout
#   scripts/fresh-install.sh --wipe-only  removes Tilde and installs nothing
# --yes skips the question. --no-quarantine leaves out the mark of a download from the web,
# so Gatekeeper does not check the app.
#
# Removed: the app, its settings, caches, logs, browser data (cookies, logins, site data),
# ~/.tilde (token, links to remote machines), its MCP server and skill in every agent app, and
# its permissions (Screen Recording, Accessibility, Camera, Microphone, files).
# Kept: past sessions (~/Library/Application Support/Tilde/Sessions), which a new install must
# show again, and the installer's backups of agent files beside them.
# Not touched: Tilde on remote machines.
set -eu
cd "$(dirname "$0")/.."

bundle_id=dev.tilde.app
app=/Applications/Tilde.app
support="$HOME/Library/Application Support/Tilde"

source=release
tag=
ask=true
quarantine=true
for argument in "$@"; do
    case "$argument" in
        --local) source=local ;;
        --wipe-only) source=none ;;
        --yes) ask=false ;;
        --no-quarantine) quarantine=false ;;
        v[0-9]*) tag=$argument ;;
        *)
            sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//' >&2
            exit 2
            ;;
    esac
done

if [ "$source" = release ]; then
    command -v gh >/dev/null || { echo "The GitHub CLI (gh) downloads the release: install it, or use --local." >&2; exit 2; }
    if [ -z "$tag" ]; then
        tag=$(gh release list --limit 1 --json tagName --jq '.[0].tagName')
    fi
    [ -n "$tag" ] || { echo "No release found on GitHub." >&2; exit 2; }
    install="release $tag from GitHub"
elif [ "$source" = local ]; then
    install="the app built from this checkout"
else
    install="nothing"
fi

if $ask; then
    echo "This removes Tilde, its settings, browser data, agent setup and permissions from this Mac."
    echo "Past sessions stay. Then it installs: $install."
    printf "Continue? [y/N] "
    read -r answer
    case "$answer" in
        y | Y | yes) ;;
        *) echo "Nothing changed."; exit 1 ;;
    esac
fi

# The download first: a failure here leaves the Mac as it was.
work=$(mktemp -d)
trap 'hdiutil detach -quiet "$work/volume" 2>/dev/null || true; rm -rf "$work"' EXIT
if [ "$source" = release ]; then
    gh release download "$tag" --pattern '*.dmg' --dir "$work"
    dmg=$(ls "$work"/*.dmg)
    if $quarantine; then
        # As a browser marks a download, so Gatekeeper checks the app at its first start.
        xattr -w com.apple.quarantine "0083;$(printf '%x' "$(date +%s)");Safari;$(uuidgen)" "$dmg"
    fi
elif [ "$source" = local ]; then
    scripts/build-app.sh
fi

osascript -e 'quit app "Tilde"' 2>/dev/null || true
for _ in 1 2 3 4 5; do
    pgrep -x Tilde >/dev/null || break
    sleep 1
done
pkill -x Tilde 2>/dev/null || true

# The app's own tool takes its MCP server and skill out of every agent app.
if [ -x "$app/Contents/MacOS/tilde-mcp" ]; then
    "$app/Contents/MacOS/tilde-mcp" install --all --uninstall 2>/dev/null || echo "Warning: the agent setup was not removed." >&2
else
    echo "Warning: no Tilde in /Applications, so its agent setup, if any, stays." >&2
fi

# Before the app goes: tccutil knows the bundle ID only while the app is on the Mac.
tccutil reset All "$bundle_id" >/dev/null || echo "Warning: the permissions were not reset." >&2
rm -rf "$app"
defaults delete "$bundle_id" 2>/dev/null || true
rm -rf \
    "$HOME/Library/Preferences/$bundle_id.plist" \
    "$HOME/Library/Caches/$bundle_id" "$HOME/Library/Caches/$bundle_id.sparkle" \
    "$HOME/Library/HTTPStorages/$bundle_id" "$HOME/Library/HTTPStorages/$bundle_id.binarycookies" \
    "$HOME/Library/WebKit/$bundle_id" \
    "$HOME/Library/Saved Application State/$bundle_id.savedState" \
    "$HOME/Library/Logs/Tilde" \
    "$HOME/.tilde"
# Everything in the app's folder but the sessions and the backups.
if [ -d "$support" ]; then
    find "$support" -mindepth 1 -maxdepth 1 ! -name Sessions ! -name Backups -exec rm -rf {} +
fi
echo "Removed Tilde. Past sessions stay in $support/Sessions."

if [ "$source" = release ]; then
    mkdir "$work/volume"
    hdiutil attach -quiet -nobrowse -mountpoint "$work/volume" "$dmg"
    # ditto keeps the download's mark on the copy.
    ditto "$work/volume/Tilde.app" "$app"
    hdiutil detach -quiet "$work/volume"
elif [ "$source" = local ]; then
    ditto build/Tilde.app "$app"
fi
if [ "$source" != none ]; then
    echo "Installed $install in $app. Open it as a new user does."
fi
