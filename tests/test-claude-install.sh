#!/usr/bin/env bash
# Tests the Claude install block of entrypoint.sh with a stubbed curl and npm.
# Needs flock (Linux): run it in a sandbox or in the sandbox image.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENTRYPOINT="${ENTRYPOINT:-$SCRIPT_DIR/../entrypoint.sh}"
command -v flock >/dev/null || { echo "skip: flock not available"; exit 0; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
check() {
    if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi
}

sed -n '/^CLAUDE_BIN=/,/^case "\$AGENT_CHOICE"/p' "$ENTRYPOINT" | sed '$d' > "$tmp/block.sh"
check "install block found" '[[ -s "$tmp/block.sh" ]]'

# The stub installer fails if another one is running on the same shared dir.
mkdir -p "$tmp/stubs" "$tmp/shared"
cat > "$tmp/stubs/curl" <<'STUB'
#!/bin/bash
[[ -n "${CURL_FAILS:-}" ]] && exit 22
cat <<'INSTALLER'
mkdir "$HOME/.claude/busy" || exit 1
sleep 1
mkdir -p "$HOME/.local/bin"
printf '#!/bin/bash\necho native\n' > "$HOME/.local/bin/claude"
chmod +x "$HOME/.local/bin/claude"
rmdir "$HOME/.claude/busy"
INSTALLER
STUB
cat > "$tmp/stubs/npm" <<'STUB'
#!/bin/bash
mkdir -p "$HOME/.npm-global/bin"
printf '#!/bin/bash\necho npm\n' > "$HOME/.npm-global/bin/claude"
chmod +x "$HOME/.npm-global/bin/claude"
STUB
chmod +x "$tmp/stubs/"*

boot() {  # boot <home>: run the block as a sandbox with this home would
    mkdir -p "$1"
    ln -sfn "$tmp/shared" "$1/.claude"
    HOME="$1" AGENT_HOME="$1" \
        PATH="$1/.local/bin:$1/.npm-global/bin:$tmp/stubs:/usr/bin:/bin" \
        bash "$tmp/block.sh" >"$1.log" 2>&1
}

boot "$tmp/a" & boot "$tmp/b" & wait
check "first concurrent install is native"  '[[ "$("$tmp/a/.local/bin/claude")" == native ]]'
check "second concurrent install is native" '[[ "$("$tmp/b/.local/bin/claude")" == native ]]'

CURL_FAILS=1 boot "$tmp/c"
check "npm fallback is linked to the native path" '[[ "$("$tmp/c/.local/bin/claude")" == npm ]]'

rm "$tmp/c/.local/bin/claude"
CURL_FAILS=1 boot "$tmp/c"
check "a restart restores a missing link" '[[ "$("$tmp/c/.local/bin/claude")" == npm ]]'

exit $fail
