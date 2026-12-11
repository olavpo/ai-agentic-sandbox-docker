#!/usr/bin/env bash
# Unit tests for sbx's agent launch commands. No docker required: the
# history checks are stubbed.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SBX_TEST=1 source "$SCRIPT_DIR/../sbx"
set +e  # sbx enables -e when sourced; tests manage their own failures

fail=0
assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        echo "ok: $desc"
    else
        echo "FAIL: $desc — expected '$expected', got '$actual'"
        fail=1
    fi
}

claude="/home/agent/.local/bin/claude --dangerously-skip-permissions"
vibe="/home/agent/.local/bin/vibe --yolo"

has_claude_history() { return 0; }
has_vibe_history() { return 0; }
assert_eq "claude continues with history" "$claude --continue" "$(agent_command claude default c)"
assert_eq "vibe continues with history"   "$vibe --continue"   "$(agent_command vibe default c)"
assert_eq "claude new starts fresh"       "$claude"            "$(agent_command claude new c)"
assert_eq "vibe new starts fresh"         "$vibe"              "$(agent_command vibe new c)"

has_claude_history() { return 1; }
has_vibe_history() { return 1; }
assert_eq "claude without history"        "$claude"            "$(agent_command claude default c)"
assert_eq "vibe without history"          "$vibe"              "$(agent_command vibe default c)"
assert_eq "copilot unchanged"             "copilot"            "$(agent_command copilot default c)"

exit $fail
