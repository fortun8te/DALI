#!/bin/bash
# Build DALI, sign it with the certificate its permissions belong to, and swap it into /Applications.
# Never while music plays. The app it replaces is kept in ~/Projects/_backups.
# With --built it installs the archive build-release.sh already made, so DALI is only closed for the swap.
set -euo pipefail
cd "$(dirname "$0")/.."
[ "$(app-identity dali-playing)" = quiet ] || { echo 'DALI is playing. Install when the music has stopped.' >&2; exit 1; }
[ "${1:-}" = --built ] || ./scripts/build-release.sh
work=$(mktemp -d /private/tmp/dali-install.XXXXXX); trap 'rm -rf "$work"' EXIT
ditto -x -k "${DALI_RELEASE_DIR:-build/distribution}/DALI-${DALI_ARCH:-arm64}.zip" "$work"
codesign --verify --deep --strict \
  -R='identifier "com.fortun8te.dali" and certificate root = H"9292b0c587a8c9730b85b9a9f22fd7a2bd9f4569"' "$work/DALI.app"
good="$HOME/.local/share/app-identity/DALI.app"
mkdir -p "$(dirname "$good")"; rm -rf "$good"; ditto "$work/DALI.app" "$good"
app-identity restore DALI
