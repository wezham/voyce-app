#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos26.0" \
  Sources/Vohyce/{Actions,Context,Intent,Hotkey,Notifications}.swift scripts/ContextChecks.swift -o "$work/check"
export VOHYCE_CONFIG_PATH="$work/config.json"
cat > "$work/cmux" <<'MOCK'
#!/bin/bash
case "$*" in
  *"list-panels --workspace 00000000-0000-0000-0000-000000000001") echo '{"surfaces":[{"type":"terminal","id":"00000000-0000-0000-0000-000000000002"}]}' ;;
  *"list-panels --workspace 00000000-0000-0000-0000-000000000003") echo '{"surfaces":[{"type":"terminal","id":"00000000-0000-0000-0000-000000000002"},{"type":"terminal","id":"00000000-0000-0000-0000-000000000004"}]}' ;;
  *list-windows) echo '[{"id":"w"}]' ;;
  *"workspace list --window w") echo '{"workspaces":[{"id":"a","title":"Paper Kite","current_directory":"/tmp/paper-kite"},{"id":"b","title":"Other"}]}' ;;
  *list-notifications)
    if [[ -f "$0.done" ]]; then
      echo '[{"id":"new","workspace_id":"a","body":"Agent finished"}]'
    else
      echo '[{"id":"old","workspace_id":"a","body":"Approval required"},{"id":"other","workspace_id":"b","body":"Task complete"}]'
    fi ;;
  "read-screen --workspace 00000000-0000-0000-0000-000000000001 --surface 00000000-0000-0000-0000-000000000002 --lines 24") echo 'Fixed the checkout timeout. All tests passed.' ;;
  "read-screen --window w --workspace a --lines 120") echo 'Fixed a checkout timeout. All twelve tests passed.' ;;
  *) exit 1 ;;
esac
MOCK
chmod +x "$work/cmux"
printf '{"cmuxBinary":"%s/cmux"}' "$work" > "$VOHYCE_CONFIG_PATH"
"$work/check" "$@"
if [[ "${1:-}" == "--speech" ]]; then
    (sleep 2; touch "$work/cmux.done") &
    .build/debug/Vohyce --run "notify me when the agent working on Paper Kite finishes"
fi
