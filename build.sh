#!/bin/sh
# Builds dist/CritterCue.app for Apple silicon and Intel. `build.sh --install` also installs and opens it.
# Needs Apple's command line tools: xcode-select --install
set -e
cd "$(dirname "$0")"
OUT=dist/CritterCue.app
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
# Assemble and sign in the temporary folder: in a folder synced by iCloud, macOS adds attributes
# to the app that codesign refuses.
APP="$TMP/CritterCue.app"
rm -rf "$OUT"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
build() {
  swiftc -O -swift-version 5 -target arm64-apple-macosx13.0 "$1" -o "$TMP/$2-arm64" & A=$!
  swiftc -O -swift-version 5 -target x86_64-apple-macosx13.0 "$1" -o "$TMP/$2-x86_64" & B=$!
  wait $A; wait $B
  lipo -create "$TMP/$2-arm64" "$TMP/$2-x86_64" -output "$APP/Contents/MacOS/$2"
  strip -S -x "$APP/Contents/MacOS/$2" 2>/dev/null
}
build pet.swift CritterCue
build hook.swift crittercue-hook

"$APP/Contents/MacOS/CritterCue" --icon "$TMP/icon.png"
mkdir "$TMP/icon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon.png" --out "$TMP/icon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$TMP/icon.png" --out "$TMP/icon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$TMP/icon.iconset" -o "$APP/Contents/Resources/icon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.crittercue</string>
<key>CFBundleName</key><string>CritterCue</string>
<key>CFBundleExecutable</key><string>CritterCue</string>
<key>CFBundleIconFile</key><string>icon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>2.3.1</string>
<key>CFBundleVersion</key><string>10</string>
<key>CFBundleDevelopmentRegion</key><string>zh_TW</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hant</string></array>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
# Quiet when it works, but shows why when it fails.
sign() { MSG=$(codesign --force --sign - "$1" 2>&1) || { echo "$MSG" >&2; exit 1; }; }
sign "$APP/Contents/MacOS/crittercue-hook"
sign "$APP"
codesign --verify --deep --strict "$APP"
mkdir -p dist; ditto "$APP" "$OUT"
echo "built: $OUT"
if [ "$1" = --install ]; then
  # Replace the copy that is already there, since the hooks point at its location.
  DEST="$HOME/Applications"
  if [ -d /Applications/CritterCue.app ]; then DEST=/Applications; fi
  pkill -x CritterCue || true
  mkdir -p "$DEST"; rm -rf "$DEST/CritterCue.app"
  ditto "$APP" "$DEST/CritterCue.app"
  open "$DEST/CritterCue.app"
  echo "installed: $DEST/CritterCue.app"
fi
