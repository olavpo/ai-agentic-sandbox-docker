#!/bin/bash
# Test the no-git-push hook against tests/no-git-push.cases.txt.
# Each case line is "<expected exit code>|<command>": 2 means blocked, 0 means allowed.
# Run on the host: tests/test-no-git-push.sh
# Run in the image (GNU grep): docker run --rm --entrypoint bash -v "$PWD:/repo:ro" agentic-sandbox:latest /repo/tests/test-no-git-push.sh
set -u
here=$(cd "$(dirname "$0")" && pwd)
hook="$here/../claude-managed/no-git-push.sh"
fail=0
while IFS='|' read -r want cmd; do
  [ -z "$want" ] && continue
  printf '{"tool_input":{"command":%s}}' "$(jq -Rn --arg c "$cmd" '$c')" | "$hook" 2>/dev/null
  got=$?
  if [ "$got" = "$want" ]; then echo "ok    $cmd"; else echo "FAIL  want=$want got=$got  $cmd"; fail=1; fi
done < "$here/no-git-push.cases.txt"
exit $fail
