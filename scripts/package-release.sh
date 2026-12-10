#!/usr/bin/env bash
# Create the drag-to-Applications disk image and its SHA-256 checksum.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="$(cat VERSION)"
[[ "$(uname -m)" == arm64 ]] || { echo "Build releases on Apple Silicon." >&2; exit 1; }
[[ -f Assets/AppIcon.png ]] || { echo "Add the approved icon at Assets/AppIcon.png before packaging." >&2; exit 1; }
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/image" dist
./scripts/build-app.sh "$WORK/image/Vohyce.app"
ln -s /Applications "$WORK/image/Applications"
DMG="Vohyce-$VERSION-arm64.dmg"
hdiutil create -fs HFS+ -format UDZO -volname Vohyce -srcfolder "$WORK/image" "$WORK/$DMG"
hdiutil verify "$WORK/$DMG"
mv -f "$WORK/$DMG" "dist/$DMG"
(cd dist && shasum -a 256 "$DMG" > "$DMG.sha256")
echo "Created dist/$DMG"
