#!/bin/bash
# Build and install Clio as a normal local app (no Xcode UI).
#
# Usage:
#   ./scripts/install-local.sh
#   CONFIG=Debug ./scripts/install-local.sh   # faster, unoptimised build
#
# Installs to /Applications when writable, otherwise ~/Applications. The app
# keeps the same bundle identifier, so its sandbox container (recordings,
# audit log, downloaded models) is preserved across reinstalls.
#
# This is a *local* install: ad-hoc signed, not notarised, not for
# distribution to other machines. For TestFlight/NAV distribution use
# ./scripts/archive.sh and the process in docs/VERSIONING.md.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${CONFIG:-Release}"

APP="$("$PROJECT_ROOT/scripts/build-app.sh" | tail -n 1)"
[[ -d "$APP" ]] || { echo "error: build output not found: $APP" >&2; exit 1; }

if [[ -w /Applications ]]; then
    DEST="/Applications/Clio.app"
else
    mkdir -p "$HOME/Applications"
    DEST="$HOME/Applications/Clio.app"
fi

echo "→ installing to $DEST"
/usr/bin/osascript -e 'tell application "Clio" to quit' >/dev/null 2>&1 || true
sleep 1
rm -rf "$DEST"
/usr/bin/ditto "$APP" "$DEST"

# Locally built apps are not quarantined; keep this as a no-op safety net for
# copies that came from an archive/USB stick.
/usr/bin/xattr -dr com.apple.quarantine "$DEST" >/dev/null 2>&1 || true

echo "installed: $DEST"
echo "launch:    open \"$DEST\""
