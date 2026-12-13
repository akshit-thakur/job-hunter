#!/bin/zsh
# Builds JobHunter.app, with its Safari extension. Usage: macos/Packaging/build-app.sh [output-path]
# JOBHUNTER_ARCHS="arm64 x86_64" (default) builds a universal app; set it to one value for a single-arch build.
# JOBHUNTER_SIGN_IDENTITY picks the signing certificate; by default the first "Apple Development" one
# (a free Apple ID is enough). Without one the app is signed ad hoc and Safari will not keep the
# extension enabled.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/.build/JobHunter.app}"
# The output is deleted and rebuilt, so refuse anything that is not an app bundle path.
if [[ "$OUT" != *.app ]]; then
  print -u2 "build-app.sh: the output path must end in .app (got: $OUT)"
  exit 64
fi
ARCH_FLAGS=()
for arch in ${=JOBHUNTER_ARCHS:-arm64 x86_64}; do ARCH_FLAGS+=(--arch "$arch"); done

swift build -c release --package-path "$ROOT" "${ARCH_FLAGS[@]}" --product JobHunter
swift build -c release --package-path "$ROOT" "${ARCH_FLAGS[@]}" --product NativeMessagingHost
BIN="$(swift build -c release --package-path "$ROOT" "${ARCH_FLAGS[@]}" --show-bin-path)"

rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp "$BIN/JobHunter" "$OUT/Contents/MacOS/JobHunter"
cp "$BIN/NativeMessagingHost" "$OUT/Contents/MacOS/NativeMessagingHost"
cp "$ROOT/Packaging/Info.plist" "$OUT/Contents/Info.plist"
cp "$ROOT/Packaging/AppIcon.icns" "$OUT/Contents/Resources/AppIcon.icns"
chmod +x "$OUT/Contents/MacOS/JobHunter" "$OUT/Contents/MacOS/NativeMessagingHost"
plutil -lint "$OUT/Contents/Info.plist" >/dev/null

# Safari extension, compiled straight from source (no Xcode project). It shares Handoff.swift with the
# native-messaging helper, so Safari and the other browsers get the same checks and answers.
APPEX="$OUT/Contents/PlugIns/JobHunterSafari.appex"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$APPEX/Contents/MacOS" "$APPEX/Contents/Resources"
SLICES=()
for arch in ${=JOBHUNTER_ARCHS:-arm64 x86_64}; do
  swiftc -O -parse-as-library -swift-version 5 -module-name JobHunterSafari \
    -target "$arch-apple-macos14.0" -application-extension -Xlinker -e -Xlinker _NSExtensionMain \
    "$ROOT/Sources/NativeMessagingHost/Handoff.swift" "$ROOT/SafariExtension/SafariWebExtensionHandler.swift" \
    -o "$WORK/JobHunterSafari-$arch"
  SLICES+=("$WORK/JobHunterSafari-$arch")
done
lipo -create "${SLICES[@]}" -output "$APPEX/Contents/MacOS/JobHunterSafari"
cp "$ROOT/SafariExtension/Info.plist" "$APPEX/Contents/Info.plist"
cp -R "$ROOT/BrowserIntegration/extension/." "$APPEX/Contents/Resources/"

# Sign inside out: helper, extension (sandboxed), then the app.
# By SHA-1, not by name: two certificates with the same name make codesign refuse as ambiguous.
CERT_LINE="$(security find-identity -v -p codesigning | awk '/Apple Development/ {print; exit}')"
IDENTITY="${JOBHUNTER_SIGN_IDENTITY:-$(print -r -- "$CERT_LINE" | awk '{print $2}')}"
SIGNER="${JOBHUNTER_SIGN_IDENTITY:-$(print -r -- "$CERT_LINE" | awk -F'"' '{print $2}')}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="-"
  SIGNER="ad hoc"
  echo "warning: no Apple Development certificate; signing ad hoc, so Safari will not keep the extension on" >&2
fi
codesign --force --sign "$IDENTITY" "$OUT/Contents/MacOS/NativeMessagingHost"
codesign --force --sign "$IDENTITY" --entitlements "$ROOT/SafariExtension/Extension.entitlements" "$APPEX"
codesign --force --sign "$IDENTITY" "$OUT"
codesign --verify --strict "$OUT"
echo "Built $OUT (signed: ${SIGNER%%:*})"
lipo -archs "$OUT/Contents/MacOS/JobHunter" | sed 's/^/Architectures: /'
