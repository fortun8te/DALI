#!/bin/bash
# Live check: the running DALI main window must read as deep black in a
# screenshot, matching the corrected promo capture (docs/images/dali-main-window.png).
# Captures the window in the background (no focus change) and measures the
# window ground, the primary button and the footer. Read-only.
set -euo pipefail
OUT="${1:-${TMPDIR:-/tmp}/dali-window-blacks.png}"
WID=$(swift - <<'EOF'
import CoreGraphics
let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
for w in l where (w["kCGWindowOwnerName"] as? String) == "DALI" {
    let b = w["kCGWindowBounds"] as? [String: Any] ?? [:]
    if let h = b["Height"] as? Double, h > 300 { print(w["kCGWindowNumber"]!); break }
}
EOF
)
[ -n "$WID" ] || { echo "DALI main window is not on screen"; exit 2; }
screencapture -x -o -l"$WID" "$OUT"
python3 -I - "$OUT" <<'EOF'
import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert("L")
w, h = im.size
def region(fx0, fy0, fx1, fy1):
    px = [im.getpixel((x, y)) for x in range(int(w*fx0), int(w*fx1), 2)
                              for y in range(int(h*fy0), int(h*fy1), 2)]
    px.sort()
    return px[len(px)//2]
# Fractions of the 328x540 pt window (layout is fixed, see PanelMetrics).
checks = [
    ("window ground (left gutter)", region(0.01, 0.30, 0.04, 0.80), 6),
    ("window ground (under footer)", region(0.10, 0.985, 0.90, 0.995), 8),
    ("primary button",              region(0.12, 0.15, 0.30, 0.20), 30),
    ("footer",                      region(0.35, 0.92, 0.70, 0.96), 30),
]
bad = 0
for name, v, limit in checks:
    ok = v <= limit
    bad += not ok
    print(f"{'PASS' if ok else 'FAIL'} {name}: {v}/255 (limit {limit})")
sys.exit(1 if bad else 0)
EOF
