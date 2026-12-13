#!/bin/sh
# Builds Tilde.app as a release upgrade and installs it in /Applications, keeping permissions,
# browser data, agent setup, shortcuts, and sessions intact while resetting version-upgrade state
# so you see what an existing user upgrading from the previous release sees (changelog toast,
# release tour offer if any, and updated Changelog page).
#   scripts/upgrade-install.sh              upgrades to the newest version in releases.json
#   scripts/upgrade-install.sh 0.3.13       upgrades to that version
#   scripts/upgrade-install.sh --force      installs even if a session is in progress
set -eu

cd "$(dirname "$0")/.."
export TILDE_STRICT=1
bundle_id=dev.tilde.app
sessions="${TILDE_SESSIONS:-$HOME/Library/Application Support/Tilde/Sessions}"
releases="Sources/TildeOnboarding/Resources/releases.json"

force=false
target_version=
for argument in "$@"; do
    case "$argument" in
        --force) force=true ;;
        [0-9]*) target_version=$argument ;;
        *)
            sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' >&2
            exit 2
            ;;
    esac
done

if ! $force && pgrep -x Tilde >/dev/null; then
    active=$(python3 - "$sessions" <<'PY'
import json, os, sys, time
from datetime import datetime
root = sys.argv[1]
for name in os.listdir(root) if os.path.isdir(root) else []:
    try:
        record = json.load(open(os.path.join(root, name, "session.json")))
    except Exception:
        continue
    updated = datetime.fromisoformat(record["updated"].replace("Z", "+00:00")).timestamp()
    if record.get("state") == "active" and time.time() - updated < 30:
        print(f'{record["id"]} ({len(record.get("notes", []))} notes, for {record["client"]})')
PY
)
    if [ -n "$active" ]; then
        echo "A session is in progress in Tilde: $active" >&2
        echo "Not installing. Wait until it is sent or cancelled, or pass --force." >&2
        exit 2
    fi
fi

versions=$(python3 - "$releases" "$target_version" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
rels = [r["version"] for r in data.get("releases", [])]
if not rels:
    sys.exit("No releases in releases.json")
target = sys.argv[2] or rels[0]
prev = next((v for v in rels if v != target), "0.0.0")
if target in rels:
    idx = rels.index(target)
    prev = rels[idx + 1] if idx + 1 < len(rels) else "0.0.0"
print(target)
print(prev)
PY
)
target_version=$(printf '%s\n' "$versions" | sed -n '1p')
prev_version=$(printf '%s\n' "$versions" | sed -n '2p')

TILDE_VERSION="$target_version" scripts/build-app.sh

osascript -e 'quit app "Tilde"' 2>/dev/null || true
for _ in 1 2 3 4 5; do
    pgrep -x Tilde >/dev/null || break
    sleep 1
done
pkill -x Tilde 2>/dev/null || true

# Simulate an existing user upgrading from prev_version -> target_version without touching
# permissions, browser data, agent setup, or sessions.
if ! defaults read "$bundle_id" LastMode >/dev/null 2>&1; then
    defaults write "$bundle_id" LastMode -string annotating
fi
defaults write "$bundle_id" SetupPending -bool false
defaults write "$bundle_id" OnboardingWelcomePending -bool false
defaults write "$bundle_id" LastLaunchedVersion -string "$prev_version"

# Clear any seen-release entries for target_version (or newer) so release tours also replay.
python3 - "$bundle_id" "$target_version" <<'PY'
import plistlib, subprocess, sys
bundle_id, target = sys.argv[1], sys.argv[2]
def parse(v):
    return tuple(int(p) for p in v.split(".") if p.isdigit())
exported = subprocess.run(["defaults", "export", bundle_id, "-"], capture_output=True)
if exported.returncode != 0 or not exported.stdout:
    sys.exit(0)
prefs = plistlib.loads(exported.stdout)
seen = prefs.get("OnboardingSeenReleases")
if isinstance(seen, list):
    kept = [item for item in seen if not isinstance(item, dict) or parse(str(item.get("version", ""))) < parse(target)]
    if len(kept) != len(seen):
        prefs["OnboardingSeenReleases"] = kept
        subprocess.run(["defaults", "import", bundle_id, "-"], input=plistlib.dumps(prefs), check=True)
PY

rm -rf /Applications/Tilde.app
cp -R build/Tilde.app /Applications/
open /Applications/Tilde.app
echo "Installed Tilde $target_version in /Applications/Tilde.app as an upgrade from $prev_version"
