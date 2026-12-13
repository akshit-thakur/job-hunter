#!/bin/zsh
# Scripted equivalent of JobHunter > Settings > Install Browser Helper.
# Usage: install-browser-host.sh [app-path] [browser] [extension-id]
# browser: firefox (also writes Zen's folder when Zen is installed), chrome, chrome-canary, chromium,
# edge, brave, arc, vivaldi. Chromium browsers need the extension's 32-letter id.
set -euo pipefail

# Absolute (zsh :A), because browsers refuse a manifest whose path is relative.
APP="${${1:-/Applications/JobHunter.app}:A}"
BROWSER="${2:-firefox}"
EXTENSION_ID="${3:-job-tracker-quick-add@local}"
HOST="$APP/Contents/MacOS/NativeMessagingHost"
SUPPORT="$HOME/Library/Application Support"

# The path is written into JSON as is.
if [[ "$HOST" == *[\"\\]* ]]; then
  echo "The app path must not contain quotes or backslashes: $APP" >&2
  exit 2
fi
if [[ ! -x "$HOST" ]]; then
  echo "Build or install JobHunter.app first: $APP" >&2
  exit 1
fi

DESTS=()
case "$BROWSER" in
  firefox)
    KEY="allowed_extensions"; VALUE="\"$EXTENSION_ID\""
    DESTS+=("$SUPPORT/Mozilla/NativeMessagingHosts")
    [[ -d "$SUPPORT/zen" ]] && DESTS+=("$SUPPORT/zen/NativeMessagingHosts")
    ;;
  chrome) DESTS+=("$SUPPORT/Google/Chrome/NativeMessagingHosts") ;;
  chrome-canary) DESTS+=("$SUPPORT/Google/Chrome Canary/NativeMessagingHosts") ;;
  chromium) DESTS+=("$SUPPORT/Chromium/NativeMessagingHosts") ;;
  edge) DESTS+=("$SUPPORT/Microsoft Edge/NativeMessagingHosts") ;;
  brave) DESTS+=("$SUPPORT/BraveSoftware/Brave-Browser/NativeMessagingHosts") ;;
  arc) DESTS+=("$SUPPORT/Arc/User Data/NativeMessagingHosts") ;;
  vivaldi) DESTS+=("$SUPPORT/Vivaldi/NativeMessagingHosts") ;;
  *) echo "Usage: $0 [app-path] [firefox|chrome|chrome-canary|chromium|edge|brave|arc|vivaldi] [extension-id]" >&2; exit 2 ;;
esac

if [[ "$BROWSER" == "firefox" ]]; then
  # The id is written into JSON, so refuse anything that could break out of the string.
  if [[ ! "$EXTENSION_ID" =~ '^[A-Za-z0-9._@{}-]{3,100}$' ]]; then
    echo "Invalid extension id: $EXTENSION_ID" >&2
    exit 2
  fi
else
  KEY="allowed_origins"; VALUE="\"chrome-extension://$EXTENSION_ID/\""
  if [[ ! "$EXTENSION_ID" =~ '^[a-p]{32}$' ]]; then
    echo "A Chromium extension id is 32 letters from a to p: $EXTENSION_ID" >&2
    exit 2
  fi
fi

for DEST in "${DESTS[@]}"; do
  mkdir -p "$DEST"
  MANIFEST="$DEST/com.jobhunter.native.json"
  cat > "$MANIFEST" <<JSON
{
  "name": "com.jobhunter.native",
  "description": "JobHunter native quick capture bridge",
  "path": "$HOST",
  "type": "stdio",
  "$KEY": [$VALUE]
}
JSON
  echo "Installed $MANIFEST"
done
