#!/bin/bash
# The automatic call switch, end to end, against a fake amp and fake outputs. Touches no speaker and no sound setting.
set -euo pipefail
cd "$(dirname "$0")/../.."
T="$(mktemp -d /tmp/dali-call-router.XXXXXX)"; PORT=$((20000 + RANDOM % 20000)); NAME="DALI TEST AMP $PORT"
python3 scripts/tests/fake-amp.py $PORT & A=$!; dns-sd -R "$NAME" _musc._tcp local $PORT >/dev/null 2>&1 & B=$!
trap 'kill $A $B 2>/dev/null; wait 2>/dev/null; rm -rf "$T"' EXIT
sed -n '1,/^extension DALIStore {/p' Sources/DALI/VideoMode.swift | sed '$d' > "$T/VideoModeState.swift"
xcrun swiftc -swift-version 6 -strict-concurrency=minimal -parse-as-library "$T/VideoModeState.swift" Sources/DALI/AmpInput.swift Sources/DALI/CallRouter.swift \
  Sources/BeamCapture/*.swift scripts/tests/call-router.swift -o "$T/t"
"$T/t" "$NAME" $PORT
