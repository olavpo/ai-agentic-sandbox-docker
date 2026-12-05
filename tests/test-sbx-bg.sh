#!/usr/bin/env bash
# Unit tests for sbx bg helpers and argument checks. No docker required.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SBX="$SCRIPT_DIR/../sbx"
SBX_TEST=1 source "$SBX"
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

# count_bg_in_json: shape taken from `claude agents --json` (Claude Code 2.1.337).
working='{"id":"a1","kind":"background","status":"busy","state":"working"}'
done_='{"id":"a2","kind":"background","status":"idle","state":"done"}'
waiting='{"id":"a3","kind":"background","status":"idle","state":"needs_input"}'
held='{"id":"a5","kind":"background","status":"waiting","waitingFor":"permission prompt","state":"done"}'
interactive='{"id":"a4","kind":"interactive","status":"busy","state":"working"}'

assert_eq "empty list"              "0" "$(echo '[]' | count_bg_in_json)"
assert_eq "one working bg"          "1" "$(echo "[$working]" | count_bg_in_json)"
assert_eq "finished bg not counted" "0" "$(echo "[$done_]" | count_bg_in_json)"
assert_eq "waiting bg counted"      "1" "$(echo "[$waiting]" | count_bg_in_json)"
assert_eq "done but waiting counted" "1" "$(echo "[$held]" | count_bg_in_json)"
assert_eq "interactive not counted" "0" "$(echo "[$interactive]" | count_bg_in_json)"
assert_eq "mixed list"              "2" "$(echo "[$working,$done_,$waiting,$interactive]" | count_bg_in_json)"
assert_eq "invalid json gives 0"    "0" "$(echo 'not json' | count_bg_in_json)"
assert_eq "empty input gives 0"     "0" "$(printf '' | count_bg_in_json)"

# Argument checks run before any docker call.
out=$("$SBX" bg 2>&1); rc=$?
assert_eq "bg without brief fails" "1" "$rc"
out=$("$SBX" bg one two 2>&1); rc=$?
assert_eq "bg with two briefs fails" "1" "$rc"
out=$("$SBX" bg --bogus x 2>&1); rc=$?
assert_eq "bg with unknown option fails" "1" "$rc"
out=$("$SBX" bg -C /nonexistent/dir x 2>&1); rc=$?
assert_eq "bg with missing dir fails" "1" "$rc"

exit $fail
