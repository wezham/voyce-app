#!/usr/bin/env bash
# Assemble a signed macOS app bundle in a new output directory.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -ne 1 ]]; then
  echo "Usage: $0 /path/to/Vohyce.app" >&2
  exit 2
fi
case "$1" in
  /*) APP="$1" ;;
  *) APP="$PWD/$1" ;;
esac
if [[ -e "$APP" ]]; then
  echo "Output already exists: $APP" >&2
  exit 1
fi
VERSION="$(cat VERSION)"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/Vohyce"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Vohyce"
cp LICENSE "$APP/Contents/Resources/LICENSE.txt"

if [[ -f Assets/AppIcon.png ]]; then
  ICON_WORK="$(mktemp -d)"
  trap 'rm -rf "$ICON_WORK"' EXIT
  ICONSET="$ICON_WORK/AppIcon.iconset"
  mkdir "$ICONSET"
  for size in 16 32 128 256 512; do
    sips -z "$size" "$size" Assets/AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    retina=$((size * 2))
    sips -z "$retina" "$retina" Assets/AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
  ICON_KEY='<key>CFBundleIconFile</key><string>AppIcon</string>'
else
  ICON_KEY=''
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>dev.wes.cue</string>
  <key>CFBundleName</key><string>Vohyce</string>
  <key>CFBundleDisplayName</key><string>Vohyce</string>
  <key>CFBundleExecutable</key><string>Vohyce</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  $ICON_KEY
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Vohyce transcribes your voice on this Mac when you use its shortcut.</string>
  <key>NSContactsUsageDescription</key><string>Vohyce looks up recipients when you draft a WhatsApp message.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Vohyce reads upcoming events when you ask about your schedule.</string>
  <key>NSCalendarsWriteOnlyAccessUsageDescription</key><string>Vohyce adds events you ask for to your calendar.</string>
  <key>NSAppleEventsUsageDescription</key><string>Vohyce reads requested Chrome, Finder and Terminal information and locates existing terminal windows.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Vohyce turns your voice into commands on this Mac.</string>
</dict>
</plist>
PLIST

plutil -lint "$APP/Contents/Info.plist"
codesign --force --sign - --identifier dev.wes.cue "$APP"
codesign --verify --strict "$APP"
