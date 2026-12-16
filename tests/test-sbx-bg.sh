#!/usr/bin/env bash
# Unit tests for sbx bg and sbx stop helpers and argument checks. No docker required.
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

# bg_ids_in_json: every background id, finished or not; interactive skipped.
assert_eq "ids of all bg sessions" "a1 a2 a3 a5" \
    "$(echo "[$working,$done_,$waiting,$held,$interactive]" | bg_ids_in_json | tr '\n' ' ' | sed 's/ $//')"
assert_eq "no ids from empty list" "" "$(echo '[]' | bg_ids_in_json)"
assert_eq "no ids from invalid json" "" "$(echo 'nope' | bg_ids_in_json)"

# session_id_from_paths: newest-first `ls -t` output of a history folder.
u1=68e53c5c-8e98-487a-9841-60a857ec8dd2
u2=58de9d2d-faae-407d-b9cd-b369ff414e52
assert_eq "newest uuid picked" "$u1" \
    "$(printf '/h/p/%s.jsonl\n/h/p/%s.jsonl\n' "$u1" "$u2" | session_id_from_paths)"
assert_eq "non-uuid files skipped" "$u2" \
    "$(printf '/h/p/notes.jsonl\n/h/p/%s.jsonl\n' "$u2" | session_id_from_paths)"
assert_eq "no files gives nothing" "" "$(printf '' | session_id_from_paths)"

# session_in_json: shapes from `claude agents --json` (Claude Code 2.1.337).
bg_open="{\"pid\":1,\"id\":\"68e53c5c\",\"kind\":\"background\",\"sessionId\":\"$u1\",\"state\":\"done\"}"
ia_open="{\"pid\":2,\"kind\":\"interactive\",\"sessionId\":\"$u2\",\"status\":\"idle\"}"
assert_eq "open background session" "background 68e53c5c" "$(echo "[$bg_open,$ia_open]" | session_in_json "$u1")"
assert_eq "open interactive session" "interactive" "$(echo "[$bg_open,$ia_open]" | session_in_json "$u2")"
assert_eq "session not listed" "" "$(echo "[$bg_open]" | session_in_json "$u2")"
assert_eq "invalid json gives nothing" "" "$(echo 'nope' | session_in_json "$u1")"

# ask_open_session without a terminal picks a new empty session.
assert_eq "no terminal picks new" "new" "$(ask_open_session 58de9d2d </dev/null 2>/dev/null)"

# count_interactive_ptys: ps output modelled on a sandbox with the entrypoint
# (pts/0), a daemon holding PTYs, and optionally a person attached (pts/1).
ps_idle='    1     0 pts/0    /bin/bash
  743     1 pts/0    /bin/bash /usr/local/bin/entrypoint.sh /bin/bash
 1024     1 ?        /home/agent/.local/bin/claude daemon run --origin transient
 1034  1024 ?        claude bg-pty-host --bg-pty-host /tmp/x.sock
 1046  1034 pts/2    claude bg-spare --bg-spare /tmp/y.sock
 1050  1034 pts/3    claude --bg session'
ps_attached="$ps_idle
 2000     0 pts/1    /bin/bash -lc exec claude
 2001  2000 pts/1    claude"
assert_eq "daemon PTYs ignored"      "1" "$(printf '%s\n' "$ps_idle" | count_interactive_ptys)"
assert_eq "attached person counted"  "2" "$(printf '%s\n' "$ps_attached" | count_interactive_ptys)"
assert_eq "empty ps gives 0"         "0" "$(printf '' | count_interactive_ptys)"
# A pty host whose daemon exited hangs off PID 1; its session is still not
# a person attached.
ps_orphan="$ps_idle
 5954     1 ?        claude bg-pty-host --bg-pty-host /tmp/z.sock
 5965  5954 pts/4    claude bg-spare --bg-spare /tmp/w.sock"
assert_eq "orphaned pty host ignored" "1" "$(printf '%s\n' "$ps_orphan" | count_interactive_ptys)"

# Argument checks run before any docker call.
out=$("$SBX" bg "  " 2>&1); rc=$?
assert_eq "bg with empty brief fails" "1" "$rc"
out=$("$SBX" bg one two 2>&1); rc=$?
assert_eq "bg with two briefs fails" "1" "$rc"
out=$("$SBX" bg --bogus x 2>&1); rc=$?
assert_eq "bg with unknown option fails" "1" "$rc"
out=$("$SBX" bg -C /nonexistent/dir x 2>&1); rc=$?
assert_eq "bg with missing dir fails" "1" "$rc"
out=$("$SBX" bg --resume 2>&1); rc=$?
assert_eq "bg --resume without id fails" "1" "$rc"
out=$("$SBX" bg --resume abc "a brief" 2>&1); rc=$?
assert_eq "bg --resume with a brief fails" "1" "$rc"
out=$("$SBX" bg --new --resume abc 2>&1); rc=$?
assert_eq "bg --resume with --new fails" "1" "$rc"

out=$("$SBX" stop --bogus 2>&1); rc=$?
assert_eq "stop with unknown argument fails" "1" "$rc"
out=$("$SBX" stop -C /nonexistent/dir 2>&1); rc=$?
assert_eq "stop with missing dir fails" "1" "$rc"

exit $fail
