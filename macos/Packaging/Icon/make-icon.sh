#!/bin/zsh
# Regenerates Packaging/AppIcon.icns and the browser extension's icons from draw-icon.swift.
# Only needed after changing the drawing.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
swiftc -O "$HERE/draw-icon.swift" -o "$WORK/draw-icon"
"$WORK/draw-icon" "$WORK/AppIcon.iconset" "$HERE/../../BrowserIntegration/extension/icons"
iconutil -c icns "$WORK/AppIcon.iconset" -o "$HERE/../AppIcon.icns"
echo "Wrote $HERE/../AppIcon.icns and BrowserIntegration/extension/icons/"
