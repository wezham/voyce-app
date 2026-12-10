#!/usr/bin/env bash
# Build and install a local development copy.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
./scripts/build-app.sh "$WORK/Vohyce.app"
APP="$HOME/Applications/Vohyce.app"
mkdir -p "$HOME/Applications"
pkill -x Vohyce 2>/dev/null || true
if [[ -d "$APP" ]]; then
  mv "$APP" "$WORK/previous.app"
fi
if ! mv "$WORK/Vohyce.app" "$APP"; then
  if [[ -d "$WORK/previous.app" ]]; then mv "$WORK/previous.app" "$APP"; fi
  exit 1
fi
open "$APP"
echo "Installed $APP"
