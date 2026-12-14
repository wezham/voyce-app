#!/bin/bash
set -euo pipefail

check_route() {
    local plan
    plan=$(.build/debug/Vohyce --dry-run "$2")
    echo "$plan"
    if [[ "$1" == voice ]]; then
        [[ "$plan" == *"Speak reply"* ]]
    else
        [[ "$plan" != *"Speak reply"* ]]
    fi
}

check_route voice "ask codex why the tests failed"
check_route silent "ask codex to fix the tests"
check_route silent "ask codex why the tests failed, text only"
check_route voice "open chrome and tell me when done"
check_route silent "can you open chrome"
check_route silent "type in Notes: tell me what happened"
check_route voice "go to cmux and tell me what the agent working on Paper Kite did as a summary"
