#!/bin/bash
# PreToolUse hook for Bash: refuse any command that pushes to a remote.
# Installed root-owned by the Dockerfile and wired up in
# /etc/claude-code/managed-settings.json, so the agent cannot edit or remove it.
# Blocks "git ... push" in any form (git -C dir push, git -c k=v push, chained
# with && or ;) and gh commands that push or open pull requests.
# Allows look-alikes such as "git stash push" and "git log --grep push".
# Exit 2 blocks the tool call; the message on stderr goes back to the agent.
cmd=$(jq -r '.tool_input.command // empty')
if printf '%s' "$cmd" | grep -Eq '(^|[^[:alnum:]_-])git(([[:space:]]+-[A-Za-z][[:space:]]+[^-[:space:]][^[:space:]]*)|([[:space:]]+--?[^[:space:]]+))*[[:space:]]+push([[:space:]]|$|[;&|)])'; then
  echo "Blocked: git push is never allowed in the sandbox. The user pushes from the host. Give them the exact command instead." >&2
  exit 2
fi
if printf '%s' "$cmd" | grep -Eq '(^|[^[:alnum:]_-])gh[[:space:]]+(pr[[:space:]]+(create|merge)|repo[[:space:]]+sync|release[[:space:]]+create)'; then
  echo "Blocked: gh commands that push or open pull requests are not allowed in the sandbox. The user does this from the host." >&2
  exit 2
fi
exit 0
