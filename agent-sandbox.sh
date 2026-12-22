#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || realpath "${BASH_SOURCE[0]}")")" && pwd)"
IMAGE_NAME="agentic-sandbox:latest"
VOLUME_PREFIX="agentic-sandbox"
AGENT_USER="agent"   # matches USERNAME in the Dockerfile

# Load .env file if present. Its values win over variables already set in the
# calling shell: `source` assigns them unconditionally.
if [[ -f "$SCRIPT_DIR/.env" ]]; then
    set -a
    source "$SCRIPT_DIR/.env"
    set +a
fi

usage() {
    cat <<'USAGE'
Usage: agent-sandbox <command> [options]

Commands:
  start <project-dir>    Start a new sandbox with the given project mounted
  shell [container]      Open a shell in a running sandbox (default: the only
                         running one)
  stop  [container]      Stop a running sandbox (default: the only running one)
  remove <container>     Remove a sandbox container (volumes preserved)
  recreate <container>   Remove a sandbox and create it again for the same
                         project with the options it was created with
  sudo <container> [on|off]
                         Grant or revoke the agent's general sudo in a running
                         sandbox until its next restart. No argument: show the
                         current state.
  reset-config           Wipe all agent config volumes (auth, settings, skills)
  export-sessions        Copy Claude and vibe sessions from the shared volumes
                         to the host export directories (SANDBOX_SESSIONS_DIR,
                         default ~/.agent-sessions/sandbox, and
                         SANDBOX_VIBE_SESSIONS_DIR, default
                         ~/.agent-sessions/sandbox-vibe). Never overwrites.
  list                   List running sandboxes
  build                  Rebuild the sandbox image
  extend <dockerfile>    Build a custom image extending the base sandbox
  sync-skills [container] [push|pull]  Sync skills between host and container

Options for `start`:
  -n, --name NAME        Container name (default: sbx-<project dir name>, as sbx uses).
                         An existing container is resumed only if it mounts the
                         same project directory.
  --agent NAME           claude (default), vibe, copilot, or all. Every sandbox
                         installs Claude and mounts the Claude and vibe config
                         volumes; vibe or all adds vibe, copilot or all adds
                         Copilot.
  -e, --env KEY=VAL      Pass extra environment variable (repeatable)
  --network NAME         Attach to an *additional* Docker network (repeatable).
                         The sandbox is already on `dev-net` by default; use this
                         to also join a second network.
  --no-dev-net           Skip attaching to dev-net (the default shared network).
  -p, --port HOST:CONT   Publish an additional port (repeatable). Two random ports from
                         49200-49300 are always published as SANDBOX_HOST_PORT and
                         SANDBOX_HOST_PORT_2.
  --host-network         Opt out of bridge networking and firewall. Use --network=host
                         and skip iptables. SANDBOX_HOST_PORT is not set.
  --allow-sudo           Give the agent general passwordless sudo. Off by
                         default: the agent has no root, so it cannot flush the
                         egress firewall — and cannot apt-get. Set
                         SANDBOX_ALLOW_SUDO=1 in your environment or .env to make
                         it the default. For a one-off need in a strict sandbox,
                         `agent-sandbox sudo <container> on` grants it until the
                         next restart instead.
  --no-config            Don't mount agent config directories
  --no-dhis2-broker      Don't wire up the DHIS2 instance broker (d2-broker).
                         By default, if $DHIS2_BASE/_broker/tokens.json exists
                         on the host, the agent-scoped token and broker URL are
                         passed in as DHIS2_BROKER_TOKEN / DHIS2_BROKER_URL and
                         the firewall opens that single host port.
  --no-adb               Don't wire up the host's adb server (Android emulator
                         testing). By default, if an adb server is listening on
                         the host (port 5037, override with SANDBOX_ADB_PORT),
                         ADB_SERVER_SOCKET is passed in and the firewall opens
                         that single host port. See android-testing.md.
  --writable-git-meta    Don't mount the project's .git/config and .git/hooks
                         read-only. By default they are, because both are run
                         by git on the HOST: an agent that could write them
                         could run code on your machine the next time you use
                         git in the project.

Examples:
  agent-sandbox start ~/projects/my-app                    # Claude and vibe
  agent-sandbox start ~/projects/my-app --agent all        # adds Copilot
  agent-sandbox start ~/projects/my-app -n my-sandbox -e MY_VAR=hello
  agent-sandbox start ~/projects/dhis2-app --network dev-net
  agent-sandbox start ~/projects/my-app -p 5173:5173
  agent-sandbox start ~/projects/my-app --host-network    # no firewall (legacy mode)
  agent-sandbox shell
  agent-sandbox shell my-sandbox
  agent-sandbox stop
  agent-sandbox extend ./my-extensions.Dockerfile
  agent-sandbox sync-skills              # interactive: show diff, choose direction
  agent-sandbox sync-skills push         # push host skills to any running sandbox
  agent-sandbox sync-skills pull         # pull container skills to host
  agent-sandbox sync-skills my-sandbox push  # target a specific container
USAGE
}

# Find an unused TCP port in the 49200-49300 range.
# Echoes the port number on stdout, or returns non-zero if no port is free.
# An optional first argument is a port to skip (so callers can pick a second,
# distinct port that the not-yet-bound first pick would otherwise collide with).
pick_port() {
    local exclude="${1:-}"
    local candidate
    local attempts=30
    for ((i=0; i<attempts; i++)); do
        candidate=$((49200 + RANDOM % 101))
        [[ -n "$exclude" && "$candidate" == "$exclude" ]] && continue
        # Skip ports already in use on the host (any state, not just LISTEN, to
        # avoid TIME_WAIT collisions when re-creating sandboxes quickly).
        if ! lsof -nP -iTCP:"$candidate" >/dev/null 2>&1; then
            echo "$candidate"
            return 0
        fi
    done
    return 1
}

# Rebuilding with the same tag moves ':latest' to the new image and leaves the
# previous one untagged (<none>:<none>) but still on disk — ~2.7 GB a piece,
# which is what makes them pile up in Docker Desktop. Drop the one we just
# replaced, but only if nothing references it. Deliberately targeted at this
# image rather than `docker image prune`, which would also delete unrelated
# dangling images from other projects.
prune_previous_image() {
    local old_id="$1" new_id users short
    [[ -z "$old_id" ]] && return 0
    short="${old_id#sha256:}"; short="${short:0:12}"

    new_id=$(docker image inspect -f '{{.Id}}' "$IMAGE_NAME" 2>/dev/null || true)
    # Cache hit: the rebuild produced the same image, so there is nothing to drop.
    [[ "$old_id" == "$new_id" ]] && return 0
    # Some engines (e.g. Colima's, with BuildKit) drop the untagged image on
    # their own when the tag moves; then there is nothing left to remove.
    docker image inspect "$old_id" >/dev/null 2>&1 || return 0

    # Containers still on the old image pin it — including stopped sandboxes,
    # which is why old images can legitimately survive a rebuild. `docker rmi`
    # would refuse anyway; checking first keeps the output honest.
    users=$(docker ps -a --filter "ancestor=$old_id" --format '{{.Names}}' | paste -sd' ' -)
    if [[ -n "${users// /}" ]]; then
        echo "  Previous image kept — still used by: $users"
        echo "  It is removed once those sandboxes are gone (agent-sandbox remove <name>)."
        return 0
    fi

    if docker rmi "$old_id" >/dev/null 2>&1; then
        echo "  Removed previous image ($short)."
    else
        echo "  Note: could not remove previous image ($short); left in place."
    fi
}

build_image() {
    local old_id
    old_id=$(docker image inspect -f '{{.Id}}' "$IMAGE_NAME" 2>/dev/null || true)
    echo "Building sandbox image..."
    docker build -t "$IMAGE_NAME" "$SCRIPT_DIR"
    prune_previous_image "$old_id"
}

ensure_image() {
    if ! docker image inspect "$IMAGE_NAME" &>/dev/null; then
        build_image
    fi
}

cmd_build() {
    build_image
}

# Block until the entrypoint signals that egress is filtered. `docker run` and
# `docker start` both return before the firewall is configured, and `docker
# exec` bypasses the entrypoint's ordering, so attaching early means attaching
# to an unfiltered container. The entrypoint clears the marker on every start,
# so a restart cannot be satisfied by a stale one.
wait_for_firewall() {
    local c="$1" i
    # Sandboxes created before the handshake existed never write the marker, and
    # cannot be made to: image content is fixed at creation. Waiting on them
    # would block for the full timeout and then refuse to attach, so probe the
    # container's own entrypoint for the capability first.
    if ! docker exec "$c" grep -q sandbox-firewall-ready \
            /usr/local/bin/entrypoint.sh 2>/dev/null; then
        echo "Note: '$c' predates the firewall readiness handshake; attaching without it."
        echo "  It also lacks pinned DNS, fail-closed init and the self-healing loop."
        echo "  Recreate it to pick those up: agent-sandbox remove $c"
        return 0
    fi
    for ((i = 0; i < 90; i++)); do
        docker exec "$c" test -f /tmp/sandbox-firewall-ready 2>/dev/null && return 0
        # Firewall init fails closed, so a container that refused to come up
        # unprotected has exited rather than sitting there unfiltered.
        if ! docker ps --format '{{.Names}}' | grep -q "^${c}$"; then
            echo "Error: sandbox '$c' exited during startup." >&2
            echo "  Firewall init likely failed. Inspect with: docker logs $c" >&2
            exit 1
        fi
        sleep 1
    done
    echo "Error: firewall did not come up within 90s; refusing to attach." >&2
    echo "  Inspect with: docker logs $c" >&2
    exit 1
}

# Default container name for a project path. Same rule as `sbx`:
# sbx-<sanitised basename>, with a short path hash appended when that name
# belongs to a different project. A container from before this rule
# (agentic-sandbox-<basename>) is reused when it holds the same project.
# Keep in step with derive_container_name in sbx.
default_container_name() {
    local project_dir="$1" base name
    base=$(basename "$project_dir" \
        | LC_ALL=C tr '[:upper:]' '[:lower:]' \
        | LC_ALL=C sed -E 's/[^a-z0-9_.-]+/-/g; s/-+/-/g; s/^[-.]+//; s/[-.]+$//')
    [[ -z "$base" ]] && base="project"
    local legacy="agentic-sandbox-${base}"
    if docker ps -a --format '{{.Names}}' | grep -Fqx "$legacy" \
            && [[ "$(docker inspect -f '{{index .Config.Labels "agentic-sandbox-project"}}' "$legacy" 2>/dev/null)" == "$project_dir" ]]; then
        echo "$legacy"
        return
    fi
    name="sbx-${base}"
    if docker ps -a --format '{{.Names}}' | grep -Fqx "$name" \
            && [[ "$(docker inspect -f '{{index .Config.Labels "agentic-sandbox-project"}}' "$name" 2>/dev/null)" != "$project_dir" ]]; then
        name="${name}-$(printf '%s' "$project_dir" | shasum -a 256 | cut -c1-4)"
    fi
    echo "$name"
}

cmd_start() {
    local project_dir=""
    local container_name=""
    local extra_envs=()
    local mount_config=true
    local extra_networks=()
    local extra_ports=()
    local host_network=false
    local use_devnet=true
    local use_dhis2_broker=true
    local use_adb=true
    local protect_git_meta=true
    local agent_choice="claude"
    # Whether the agent gets general passwordless sudo in this sandbox. Strict
    # (no sudo) unless SANDBOX_ALLOW_SUDO=1 — from the environment or .env, which
    # is sourced above — so setting it there flips the default for every
    # sandbox, including the ones `sbx` creates, without any flag plumbing in
    # `sbx` itself.
    local allow_sudo="${SANDBOX_ALLOW_SUDO:-0}"
    if [[ "${SANDBOX_STRICT_SUDO:-}" == "1" ]]; then
        echo "Note: SANDBOX_STRICT_SUDO is ignored — strict is now the default. Use SANDBOX_ALLOW_SUDO=1 to opt in." >&2
    fi

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -n|--name) container_name="$2"; shift 2 ;;
            -e|--env) extra_envs+=(-e "$2"); shift 2 ;;
            --network) extra_networks+=("$2"); shift 2 ;;
            --no-dev-net) use_devnet=false; shift ;;
            -p|--port|--publish) extra_ports+=(-p "$2"); shift 2 ;;
            --host-network) host_network=true; shift ;;
            --no-config) mount_config=false; shift ;;
            --no-dhis2-broker) use_dhis2_broker=false; shift ;;
            --no-adb) use_adb=false; shift ;;
            --writable-git-meta) protect_git_meta=false; shift ;;
            --allow-sudo) allow_sudo=1; shift ;;
            --strict-sudo|--no-strict-sudo)
                echo "Error: $1 was removed — strict sudo is now the default." >&2
                echo "  Use --allow-sudo to give the agent general sudo." >&2
                exit 1 ;;
            --agent)
                agent_choice="$2"
                case "$agent_choice" in
                    claude|copilot|vibe|all) ;;
                    *) echo "Error: --agent must be one of: claude, copilot, vibe, all" >&2; exit 1 ;;
                esac
                shift 2
                ;;
            -*) echo "Unknown option: $1"; usage; exit 1 ;;
            *)
                if [[ -z "$project_dir" ]]; then
                    project_dir="$1"
                elif [[ -z "$container_name" ]]; then
                    container_name="$1"
                fi
                shift ;;
        esac
    done

    if [[ -z "$project_dir" ]]; then
        echo "Error: project directory required"
        usage
        exit 1
    fi

    project_dir="$(cd "$project_dir" && pwd -P)"

    if ! [[ -d "$project_dir" ]]; then
        echo "Error: $project_dir is not a directory"
        exit 1
    fi

    # Default the name from the project directory, so starting a second project
    # never lands in the first project's container.
    if [[ -z "$container_name" ]]; then
        container_name=$(default_container_name "$project_dir")
    fi

    ensure_image

    # A container with this name may belong to another project (an explicit
    # --name reused across projects, or a container from before names were
    # derived from the project). Refuse rather than resume the wrong mount.
    if docker ps -a --format '{{.Names}}' | grep -Fqx "$container_name"; then
        local existing_dir
        existing_dir=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$container_name" \
            | sed -n 's/^PROJECT_DIR=//p')
        if [[ -n "$existing_dir" && "$existing_dir" != "$project_dir" ]]; then
            echo "Error: sandbox '$container_name' already exists for a different project:" >&2
            echo "  $existing_dir" >&2
            echo "  Use another name (-n NAME), or remove it: agent-sandbox remove $container_name" >&2
            exit 1
        fi
    fi

    # If a container with this name already exists, resume it if stopped, or warn if running.
    # Resuming reuses the container as created: the sudo mode and the capabilities the
    # wrapper needs are fixed by `docker run`, so --allow-sudo cannot be applied after
    # the fact. Say so rather than appearing to honour it.
    if docker ps -a --format '{{.Names}}' | grep -q "^${container_name}$"; then
        if [[ "$allow_sudo" == "1" ]]; then
            echo "Note: --allow-sudo only applies when a sandbox is created; '$container_name' already exists."
            echo "  For this session: agent-sandbox sudo $container_name on (lasts until restart)."
            echo "  To switch it for good: agent-sandbox remove $container_name, then start again with --allow-sudo."
        fi
        if docker ps --format '{{.Names}}' | grep -q "^${container_name}$"; then
            echo "Sandbox '$container_name' is already running."
            echo "  Attach with: agent-sandbox shell $container_name"
            return
        fi
        echo "Resuming stopped sandbox '$container_name'..."
        docker start "$container_name" >/dev/null
        wait_for_firewall "$container_name"
        echo "Sandbox running. Attach with:"
        echo "  agent-sandbox shell $container_name"
        return
    fi

    local project_name
    project_name="$(basename "$project_dir")"
    # Mount the project at its full host path. The in-container path is what
    # keys Claude Code's per-project session history (in the shared config
    # volume), so it must be unique per project — basenames alone collide.
    local volumes=(-v "$project_dir:$project_dir")

    # --- Git metadata guard ---
    # The project mount is read-write, and git on the HOST executes what is in
    # .git/hooks and acts on .git/config (core.hooksPath, core.fsmonitor,
    # core.sshCommand, filter/diff drivers, aliases …). An agent that could
    # write either could run code on the host the next time the user runs git
    # in the project — including the signing rebase the sandbox brief asks for.
    # Mounting both read-only over the project mount closes that path while
    # leaving commits, branches, fetch, pull and checkout working (none of
    # them write these files). Commands that do write .git/config fail inside
    # the sandbox instead: `git remote add`, `git branch -u`, local
    # `git config`, and creating a branch that tracks a remote one
    # (`git switch <remote-branch>`; `--no-track` avoids it).
    #
    # The hooks dir is created on the host first: if it were missing, git's
    # default hooks path would be an agent-creatable directory.
    #
    # Caveat: a bind-mounted file pins its inode. Git rewrites .git/config by
    # rename, so a `git config` run on the host is not seen inside a running
    # sandbox until it restarts. Not covered: submodules' own git dirs under
    # .git/modules, and worktrees (`.git` is a file; their git dir lives
    # outside the mount, so git does not work in the sandbox anyway).
    local sessions_active=""
    local vibe_sessions_active=""
    local git_meta_protected=""
    if $protect_git_meta && [[ -d "$project_dir/.git" ]]; then
        mkdir -p "$project_dir/.git/hooks"
        volumes+=(-v "$project_dir/.git/hooks:$project_dir/.git/hooks:ro")
        if [[ -f "$project_dir/.git/config" ]]; then
            volumes+=(-v "$project_dir/.git/config:$project_dir/.git/config:ro")
        fi
        git_meta_protected=1
    fi

    if $mount_config; then
        # gh config is generic (git auth); always mount it.
        volumes+=(-v "${VOLUME_PREFIX}-gh:/home/agent/.config/gh")

        # Every sandbox gets Claude and vibe, so both config volumes are
        # always mounted: an agent started later in the same container then
        # finds its auth, settings, brief and skills. Copilot is opt-in. Each
        # is a named volume, shared by all sandboxes, so auth and state
        # persist across sandbox restarts.
        volumes+=(-v "${VOLUME_PREFIX}-claude:/home/agent/.claude")
        # Per-project background-session state over the shared volume; see
        # prepare_claude_bg_volumes.
        prepare_claude_bg_volumes "$project_dir"
        volumes+=(-v "$(claude_bg_volume "$project_dir" jobs):/home/agent/.claude/jobs")
        volumes+=(-v "$(claude_bg_volume "$project_dir" daemon):/home/agent/.claude/daemon")
        volumes+=(-v "${VOLUME_PREFIX}-vibe:/home/agent/.vibe")

        # --- Claude Code session export ---
        # Bind-mount one host directory over ~/.claude/projects (the session
        # transcripts), on top of the shared config volume, so host tools such
        # as agentsview can read sandbox sessions. Only the transcripts leave
        # the volume; credentials, settings and skills stay in it. One
        # directory for all sandboxes, matching the shared volume: each project
        # already gets its own subdirectory, named after its full path.
        # Active only when the host directory exists, like the lessons dir.
        # A directory mount survives what broke the CLAUDE.md file mount
        # (replacement by rename), as long as nothing removes `projects` itself.
        local sessions_dir
        sessions_dir="$(sessions_export_dir)"
        if [[ -d "$sessions_dir" ]]; then
            volumes+=(-v "$sessions_dir:/home/agent/.claude/projects")
            sessions_active="$sessions_dir"
        fi
        # The same for vibe: its session store is ~/.vibe/logs/session
        # (the `unified/<session-id>/` folders), which agentsview reads.
        local vibe_sessions_dir
        vibe_sessions_dir="$(vibe_sessions_export_dir)"
        if [[ -d "$vibe_sessions_dir" ]]; then
            volumes+=(-v "$vibe_sessions_dir:/home/agent/.vibe/logs/session")
            vibe_sessions_active="$vibe_sessions_dir"
        fi
        case "$agent_choice" in
            copilot|all) volumes+=(-v "${VOLUME_PREFIX}-copilot:/home/agent/.copilot") ;;
        esac
    fi

    # --- Shared infrastructure-lessons directory ---
    # One host directory, mounted read-WRITE at the same path in every sandbox,
    # so the infra-lessons skill can keep a single LESSONS.md plus a per-sandbox
    # lessons-scratch-<hostname>.md. Deliberately under /mnt and NOT inside the
    # project mount or /workspaces: project tooling that walks the tree (prettier,
    # eslint) must never find it. Only mounted when the host directory exists, so
    # a checkout without one is unaffected.
    local lessons_dir="${SANDBOX_LESSONS_DIR:-$HOME/Repos/ai-agent-lessons}"
    local lessons_active=""
    if [[ -d "$lessons_dir" ]]; then
        volumes+=(-v "$lessons_dir:/mnt/lessons")
        lessons_active="$lessons_dir"
    fi

    # NOTE: a per-sandbox CLAUDE.md bind-mounted over the shared volume's copy
    # was tried and rejected. It works until any container replaces the shared
    # volume's CLAUDE.md by rename — which every sandbox built before that change
    # does on boot — at which point the nested mount is orphaned and running
    # sandboxes silently fall back to the shared file. Silent is worse than
    # wrong, so per-sandbox facts are handled in the brief instead: it tells the
    # agent to check its own sudo rather than asserting a mode. See entrypoint.sh.

    # --- Host-managed CLAUDE.md addendum ---
    # Read-only so the agent cannot rewrite the host's copy. entrypoint.sh splices
    # it into ~/.claude/CLAUDE.md inside the sandbox brief's markers, which means
    # it is refreshed on every boot and cannot drift from the host file. Kept out
    # of this repo on purpose: private guidance should not live in a public repo.
    local host_claude_md="${SANDBOX_CLAUDE_MD:-$HOME/.claude/sandbox-CLAUDE.md}"
    local host_claude_md_active=""
    if [[ -f "$host_claude_md" ]]; then
        volumes+=(-v "$host_claude_md:/mnt/host-claude-md:ro")
        host_claude_md_active="$host_claude_md"
    fi

    # Pass through API keys if set on host
    local env_args=(
        -e "PROJECT_NAME=$project_name"
        -e "PROJECT_DIR=$project_dir"
        -e "SSH_AUTH_SOCK="
        -e "AGENT_CHOICE=$agent_choice"
        # Remote Control is on for every session (managed settings). Name the
        # sessions after the project so they are easy to find in the app.
        -e "CLAUDE_REMOTE_CONTROL_SESSION_NAME_PREFIX=SBX: $project_name"
    )
    [[ -n "${ANTHROPIC_API_KEY:-}" ]] && env_args+=(-e "ANTHROPIC_API_KEY=$ANTHROPIC_API_KEY")
    [[ -n "${OPENAI_API_KEY:-}" ]]    && env_args+=(-e "OPENAI_API_KEY=$OPENAI_API_KEY")
    [[ -n "${MISTRAL_API_KEY:-}" ]]   && env_args+=(-e "MISTRAL_API_KEY=$MISTRAL_API_KEY")
    # Git identity, so sandbox commits carry the user's name instead of the
    # entrypoint's "Agent Sandbox" fallback. GIT_* variables set on the host
    # win; otherwise use the identity the host's git config gives this
    # project (includeIf rules apply, so work repos get the work email).
    local git_name git_email
    git_name="${GIT_AUTHOR_NAME:-$(git -C "$project_dir" config user.name 2>/dev/null || true)}"
    git_email="${GIT_AUTHOR_EMAIL:-$(git -C "$project_dir" config user.email 2>/dev/null || true)}"
    if [[ -n "$git_name" ]]; then
        env_args+=(-e "GIT_AUTHOR_NAME=$git_name" -e "GIT_COMMITTER_NAME=${GIT_COMMITTER_NAME:-$git_name}")
    fi
    if [[ -n "$git_email" ]]; then
        env_args+=(-e "GIT_AUTHOR_EMAIL=$git_email" -e "GIT_COMMITTER_EMAIL=${GIT_COMMITTER_EMAIL:-$git_email}")
    fi
    # GitHub access: ONLY the dedicated read-only sandbox token. Never fall
    # back to the user's personal GITHUB_TOKEN — agents must not inherit
    # broader scopes than the sandbox token grants.
    if [[ -n "${SANDBOX_GITHUB_TOKEN:-}" ]]; then
        env_args+=(-e "GITHUB_TOKEN=$SANDBOX_GITHUB_TOKEN")
    elif [[ -n "${GITHUB_TOKEN:-}" ]]; then
        echo "Note: GITHUB_TOKEN is set but ignored — sandboxes only get the" >&2
        echo "      dedicated read-only token. Set SANDBOX_GITHUB_TOKEN to grant GitHub access." >&2
    fi

    # --- DHIS2 instance broker (d2-broker from dhis2-docker-tools) ---
    # If the host runs the broker, pass the agent-scoped token (restricted to
    # agent-* instances and curated seeds) plus the URL into the sandbox. The
    # in-container firewall reads DHIS2_BROKER_URL and opens egress to that
    # single host:port.
    # DHIS2_BASE is exported in ~/.zprofile, which only login shells read.
    # Finder Quick Actions, `sbx bg` run from a Claude session and other
    # non-login callers don't have it, so fall back to the default location.
    local dhis2_base="${DHIS2_BASE:-$HOME/dhis2}"
    local dhis2_broker_active=""
    if $use_dhis2_broker && [[ -f "$dhis2_base/_broker/tokens.json" ]]; then
        local broker_agent_token
        broker_agent_token=$(python3 -c \
            'import json,sys; print(json.load(open(sys.argv[1]))["agent"]["token"])' \
            "$dhis2_base/_broker/tokens.json" 2>/dev/null || true)
        if [[ -n "$broker_agent_token" ]]; then
            local broker_url="${DHIS2_BROKER_URL:-http://host.docker.internal:${D2_BROKER_PORT:-9300}}"
            env_args+=(-e "DHIS2_BROKER_URL=$broker_url")
            env_args+=(-e "DHIS2_BROKER_TOKEN=$broker_agent_token")
            dhis2_broker_active="$broker_url"
        fi
    fi

    # --- Android emulator / adb on the host (android-testing.md) ---
    # If an adb server is listening on the host, pass its socket into the
    # sandbox so the in-container adb client (and anything built on it) can
    # drive the host's Android emulator. Docker Desktop forwards
    # host.docker.internal traffic from the host's loopback, so the default
    # loopback-bound adb server is reachable — no all-interfaces bind needed.
    # The in-container firewall reads ADB_SERVER_SOCKET and opens egress to
    # that single host:port.
    local adb_active=""
    if $use_adb; then
        local adb_port="${SANDBOX_ADB_PORT:-5037}"
        if lsof -nP -iTCP:"$adb_port" -sTCP:LISTEN >/dev/null 2>&1; then
            local adb_socket="${SANDBOX_ADB_SERVER:-tcp:host.docker.internal:${adb_port}}"
            env_args+=(-e "ADB_SERVER_SOCKET=$adb_socket")
            adb_active="$adb_socket"
        fi
    fi

    # --- Networking + ports ---
    # Default: bridge (default Docker network), egress firewall on, plus a
    # random pre-published host port (SANDBOX_HOST_PORT) so the agent can
    # bind something the user can open in their host browser.
    #
    # Opt-out: --host-network uses --network=host and skips the firewall.
    # This is the legacy behavior; loses egress restrictions.
    #
    # Joining a user-defined network: pass --network NAME (repeatable). docker
    # run only accepts one --network, so the first goes into the run command
    # and any extras are attached afterward via `docker network connect`.
    local net_args=()
    # SYS_PTRACE lets the root privileged-boot wrapper read /proc/1/environ,
    # which is how it gets its config from a source the container cannot forge.
    # Reading another uid's environ is a ptrace-mode access, so plain root is not
    # enough and Docker's default capability set omits this one. It grants the
    # agent nothing: capabilities belong to processes, and the agent is not root
    # (strict mode) or already has root anyway (permissive mode).
    local cap_args=(--cap-add=SYS_PTRACE)
    local port_args=()
    local sandbox_port=""
    local sandbox_port2=""

    # Read by sandbox-privileged-boot.sh from /proc/1/environ at every boot, so
    # the mode is fixed for the life of the container but re-applied on each
    # start rather than being a one-way change to its filesystem. Absent means
    # strict.
    if [[ "$allow_sudo" == "1" ]]; then
        env_args+=(-e "SANDBOX_ALLOW_SUDO=1")
    fi

    if $host_network; then
        net_args=(--network=host)
        env_args+=(-e "SANDBOX_SKIP_FIREWALL=1")
    else
        cap_args+=(--cap-add=NET_ADMIN --cap-add=NET_RAW)
        # Two host-visible ports by default: enough for an App Platform app that
        # serves a dev server on one and its proxy on the other, without the
        # user having to remember explicit -p flags. Use -p for a third+.
        if ! sandbox_port=$(pick_port); then
            echo "Error: could not find a free port in 49200-49300 on the host." >&2
            exit 1
        fi
        port_args+=(-p "${sandbox_port}:${sandbox_port}")
        env_args+=(-e "SANDBOX_HOST_PORT=$sandbox_port")

        if ! sandbox_port2=$(pick_port "$sandbox_port"); then
            echo "Error: could not find a second free port in 49200-49300 on the host." >&2
            exit 1
        fi
        port_args+=(-p "${sandbox_port2}:${sandbox_port2}")
        env_args+=(-e "SANDBOX_HOST_PORT_2=$sandbox_port2")

        # Build the effective network list: dev-net (default) + any user --network entries.
        # docker run only accepts one --network, so the first one goes there
        # and any others are attached after the container starts.
        local -a all_networks=()
        if $use_devnet; then
            # Auto-create dev-net if missing. Idempotent.
            docker network inspect dev-net &>/dev/null \
                || docker network create dev-net >/dev/null
            all_networks+=("dev-net")
        fi
        all_networks+=("${extra_networks[@]+"${extra_networks[@]}"}")

        if [[ ${#all_networks[@]} -gt 0 ]]; then
            net_args=(--network="${all_networks[0]}")
        fi
    fi

    # Append any user-specified explicit port forwards.
    port_args+=("${extra_ports[@]+"${extra_ports[@]}"}")

    # --- Stable, distinct hostname ---
    # Without --hostname a container reports a random short ID, which the
    # infra-lessons skill would turn into a new lessons-scratch-<hostname>.md on
    # every recreation. Use the sandbox name so the scratch file is stable and
    # identifiable. Container names allow '_' and '.', which are not valid in a
    # hostname, so map anything outside [a-z0-9-] to '-', collapse repeats, trim
    # leading/trailing '-' and cap at the 63-char DNS label limit.
    local sandbox_hostname
    sandbox_hostname=$(printf '%s' "$container_name" \
        | LC_ALL=C tr '[:upper:]' '[:lower:]' \
        | LC_ALL=C sed -E 's/[^a-z0-9-]+/-/g; s/-+/-/g; s/^-+//; s/-+$//' \
        | cut -c1-63 | LC_ALL=C sed -E 's/-+$//')
    [[ -z "$sandbox_hostname" ]] && sandbox_hostname="sandbox"

    # Record the options this sandbox was created with, so `recreate` can
    # build it again the same way. The sudo mode is recorded as it took
    # effect, including a default from SANDBOX_ALLOW_SUDO.
    local -a opts=(--agent "$agent_choice")
    opts+=("${extra_envs[@]+"${extra_envs[@]}"}")
    local net
    for net in "${extra_networks[@]+"${extra_networks[@]}"}"; do
        opts+=(--network "$net")
    done
    $use_devnet || opts+=(--no-dev-net)
    opts+=("${extra_ports[@]+"${extra_ports[@]}"}")
    $host_network && opts+=(--host-network)
    $mount_config || opts+=(--no-config)
    $use_dhis2_broker || opts+=(--no-dhis2-broker)
    $use_adb || opts+=(--no-adb)
    $protect_git_meta || opts+=(--writable-git-meta)
    [[ "$allow_sudo" == "1" ]] && opts+=(--allow-sudo)
    local start_opts
    start_opts=$(printf '%q ' "${opts[@]}")

    echo "Starting sandbox '$container_name'..."
    echo "  Project: $project_dir (mounted at the same path in the container)"
    case "$agent_choice" in
        all)     echo "  Agents: claude, vibe, copilot" ;;
        vibe)    echo "  Agents: claude, vibe" ;;
        copilot) echo "  Agents: claude, copilot" ;;
        *)       echo "  Agents: claude" ;;
    esac
    $mount_config && echo "  Agent configs: named volumes (isolated)"
    if $host_network; then
        echo "  Network: host (firewall disabled)"
    else
        echo "  Network: ${all_networks[*]:-bridge} (firewall on, egress allowlisted)"
        echo "  Host-visible ports: http://localhost:$sandbox_port (\$SANDBOX_HOST_PORT), http://localhost:$sandbox_port2 (\$SANDBOX_HOST_PORT_2)"
    fi
    if [[ "$allow_sudo" == "1" ]]; then
        echo "  Sudo: passwordless (--allow-sudo; agent can also flush the firewall)"
    else
        echo "  Sudo: strict (no general root for the agent; grant for one session with: agent-sandbox sudo $container_name on)"
    fi
    if [[ -n "$dhis2_broker_active" ]]; then
        echo "  DHIS2 broker: $dhis2_broker_active (agent-scoped token)"
    elif $use_dhis2_broker; then
        echo "  DHIS2 broker: not wired up (no agent token in $dhis2_base/_broker/tokens.json)"
    fi
    [[ -n "$adb_active" ]] && echo "  Android adb: $adb_active"
    echo "  Hostname: $sandbox_hostname"
    [[ -n "$lessons_active" ]] && echo "  Lessons: $lessons_active -> /mnt/lessons (read-write)"
    [[ -n "$sessions_active" ]] && echo "  Claude sessions: $sessions_active -> ~/.claude/projects (read-write)"
    [[ -n "$vibe_sessions_active" ]] && echo "  Vibe sessions: $vibe_sessions_active -> ~/.vibe/logs/session (read-write)"
    echo "  Claude background sessions: per project (~/.claude/jobs and ~/.claude/daemon)"
    if [[ -n "$git_meta_protected" ]]; then
        echo "  Git metadata: .git/config and .git/hooks read-only (--writable-git-meta to allow writes)"
    fi
    [[ -n "$host_claude_md_active" ]] && echo "  CLAUDE.md addendum: $host_claude_md_active (read-only)"

    # Create, connect every network, THEN start. init-firewall.sh allowlists
    # each attached subnet from `ip route` once, at boot; a network connected
    # after `docker run` races that read, and if it loses, the sibling
    # containers on it stay blocked until the sandbox restarts.
    docker create -it \
        --name "$container_name" \
        --hostname "$sandbox_hostname" \
        --label "agentic-sandbox=true" \
        --label "agentic-sandbox-agent=$agent_choice" \
        --label "agentic-sandbox-project=$project_dir" \
        --label "agentic-sandbox-start-opts=$start_opts" \
        "${net_args[@]+"${net_args[@]}"}" \
        "${cap_args[@]+"${cap_args[@]}"}" \
        "${port_args[@]+"${port_args[@]}"}" \
        --memory=8g \
        --shm-size=1g \
        "${volumes[@]}" \
        ${env_args[@]+"${env_args[@]}"} \
        "${extra_envs[@]+"${extra_envs[@]}"}" \
        "$IMAGE_NAME" >/dev/null

    # Attach any additional networks beyond the first (docker create, like
    # docker run, accepts only one --network).
    if ! $host_network && [[ ${#all_networks[@]} -gt 1 ]]; then
        for net in "${all_networks[@]:1}"; do
            docker network connect "$net" "$container_name"
            echo "  Attached additional network: $net"
        done
    fi

    docker start "$container_name" >/dev/null

    # Wait for the firewall before anything attaches.
    wait_for_firewall "$container_name"

    # Wait for the agents to be installed. The entrypoint installs Claude in
    # every sandbox, vibe for --agent vibe|all and Copilot for
    # --agent copilot|all; we wait for their binaries on PATH.
    # Claude must be at the path sbx starts it from: after an npm fallback, the
    # entrypoint links it there as the last step.
    local check_bins="claude"
    case "$agent_choice" in
        vibe)    check_bins="$check_bins vibe" ;;
        copilot) check_bins="$check_bins copilot" ;;
        all)     check_bins="$check_bins vibe copilot" ;;
    esac
    # One `command -v` per binary: given several names, `command -v`
    # succeeds when any one of them is found.
    local check_cmd="" bin
    for bin in $check_bins; do
        [[ "$bin" == "claude" ]] && bin="/home/agent/.local/bin/claude"
        check_cmd+="${check_cmd:+ && }command -v $bin"
    done
    echo -n "Installing agents ($check_bins)..."
    # The Claude Code binary is about 385 MB; on a 1 MB/s link the download
    # alone takes over 6 minutes.
    local max_wait=900
    local waited=0
    local installed=false
    while [[ $waited -lt $max_wait ]]; do
        if docker exec "$container_name" bash -l -c "$check_cmd" &>/dev/null; then
            installed=true
            break
        fi
        echo -n "."
        sleep 2
        waited=$((waited + 2))
    done
    if $installed; then
        echo " done."
    else
        echo " timeout."
        echo "Install may still be running. Check with:"
        echo "  docker logs $container_name"
        echo "  docker exec $container_name ls /home/agent/.local/bin"
    fi

    # Auto-sync host skills into the sandbox if either agent's skills dir is
    # empty. The config volumes are shared across all sandboxes, so this
    # naturally only runs once per machine — later sandboxes inherit skills
    # from the already-populated volumes.
    if [[ -d "$HOME/.claude/skills" ]] && $installed; then
        local skills_populated
        skills_populated=$(docker exec "$container_name" sh -c '
            c=$(find /home/agent/.claude/skills -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
            v=$(find /home/agent/.vibe/skills -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
            [ "$c" -gt 0 ] && [ "$v" -gt 0 ] && echo 1 || echo 0' \
            2>/dev/null | tr -d ' ')
        if [[ "$skills_populated" == "0" ]]; then
            echo "Syncing host skills into sandbox..."
            cmd_sync_skills "$container_name" push >/dev/null 2>&1 || \
                echo "  (skill sync failed; run 'agent-sandbox sync-skills push' manually)"
        fi
    fi

    echo ""
    echo "Sandbox ready. Attach with:"
    echo "  agent-sandbox shell $container_name"
}

# With no name given, use the only running sandbox; with several, make the
# caller pick one rather than guess.
default_sandbox() {
    local running
    running=$(docker ps --filter "label=agentic-sandbox=true" --format '{{.Names}}')
    if [[ $(printf '%s' "$running" | grep -c .) -eq 1 ]]; then
        printf '%s' "$running"
        return
    fi
    if [[ -z "$running" ]]; then
        echo "Error: no sandbox is running" >&2
    else
        echo "Error: several sandboxes are running; name one:" >&2
        printf '  %s\n' $running >&2
    fi
    exit 1
}

cmd_shell() {
    local container_name="${1:-}"
    if [[ -z "$container_name" ]]; then
        container_name=$(default_sandbox) || exit 1
    fi
    if ! docker ps --format '{{.Names}}' | grep -q "^${container_name}$"; then
        echo "Error: container '$container_name' is not running"
        echo "Running containers:"
        docker ps --filter "ancestor=$IMAGE_NAME" --format "  {{.Names}}  ({{.Status}})"
        exit 1
    fi
    # Prefer the full-path mount (PROJECT_DIR); fall back to the legacy
    # /<basename> mount for containers created before PROJECT_DIR existed.
    local workdir
    workdir=$(docker exec "$container_name" printenv PROJECT_DIR 2>/dev/null || true)
    if [[ -z "$workdir" ]]; then
        local project_name
        project_name=$(docker exec "$container_name" printenv PROJECT_NAME 2>/dev/null || true)
        [[ -n "$project_name" ]] && workdir="/$project_name"
    fi
    if [[ -n "$workdir" ]]; then
        docker exec -it -w "$workdir" "$container_name" /bin/bash -l
    else
        docker exec -it "$container_name" /bin/bash -l
    fi
}

cmd_stop() {
    local container_name="${1:-}"
    if [[ -z "$container_name" ]]; then
        container_name=$(default_sandbox) || exit 1
    fi
    echo "Stopping '$container_name'..."
    docker stop "$container_name" >/dev/null
    echo "Done. (Container preserved — use 'start' to resume, or 'remove' to delete.)"
}

cmd_remove() {
    local container_name="${1:-}"
    if [[ -z "$container_name" ]]; then
        echo "Error: container name required"
        echo "Usage: agent-sandbox remove <container-name>"
        exit 1
    fi
    if ! docker ps -a --format '{{.Names}}' | grep -q "^${container_name}$"; then
        echo "Error: container '$container_name' does not exist"
        exit 1
    fi
    echo "Removing '$container_name'..."
    docker rm -f "$container_name" &>/dev/null
    echo "Done. (Named volumes preserved — use 'reset-config' to wipe them.)"
}

# Remove a sandbox and create it again for the same project, with the
# options it was created with (the agentic-sandbox-start-opts label). A
# sandbox created before that label existed gets its agent back and the
# defaults for everything else. Volumes are kept, as with `remove`.
cmd_recreate() {
    local container_name="${1:-}"
    if [[ -z "$container_name" ]]; then
        echo "Error: container name required"
        echo "Usage: agent-sandbox recreate <container-name>"
        exit 1
    fi
    if ! docker ps -a --format '{{.Names}}' | grep -Fqx "$container_name"; then
        echo "Error: container '$container_name' does not exist"
        exit 1
    fi
    local project_dir recorded agent
    project_dir=$(docker inspect --format '{{index .Config.Labels "agentic-sandbox-project"}}' "$container_name")
    recorded=$(docker inspect --format '{{index .Config.Labels "agentic-sandbox-start-opts"}}' "$container_name")
    agent=$(docker inspect --format '{{index .Config.Labels "agentic-sandbox-agent"}}' "$container_name")
    if [[ -z "$project_dir" || ! -d "$project_dir" ]]; then
        echo "Error: the project directory of '$container_name' is unknown or gone: ${project_dir:-(no label)}" >&2
        exit 1
    fi
    local -a opts=()
    if [[ -n "$recorded" ]]; then
        # Written by cmd_start with printf %q on the host; the agent inside
        # the container cannot change a container's labels.
        eval "opts=($recorded)"
    else
        echo "Note: '$container_name' predates recorded options: recreating it with the defaults (agent: ${agent:-claude})."
        [[ -n "$agent" ]] && opts=(--agent "$agent")
    fi
    cmd_remove "$container_name"
    cmd_start "$project_dir" -n "$container_name" "${opts[@]+"${opts[@]}"}"
}

# Flip the agent's general sudo in a RUNNING sandbox, from the host. The change
# is deliberately temporary: sandbox-privileged-boot.sh re-applies the mode the
# container was created with on every `docker start`, so a grant lasts until the
# next restart and strict remains the resting state. Sticky would need a second
# source of truth for a security setting, on a filesystem the agent can write.
cmd_sudo() {
    local container_name="${1:-}" action="${2:-}"
    if [[ -z "$container_name" ]]; then
        echo "Error: container name required"
        echo "Usage: agent-sandbox sudo <container> [on|off]"
        exit 1
    fi
    case "$action" in
        ""|on|off) ;;
        *) echo "Error: expected 'on' or 'off', got '$action'"; exit 1 ;;
    esac
    if ! docker ps -a --format '{{.Names}}' | grep -q "^${container_name}$"; then
        echo "Error: container '$container_name' does not exist"
        exit 1
    fi
    if ! docker ps --format '{{.Names}}' | grep -q "^${container_name}$"; then
        echo "Error: '$container_name' is not running. Start it first — a start re-applies"
        echo "  the mode it was created with, so grant sudo after it is up."
        exit 1
    fi

    # "Created as" comes from PID 1's environment, which is what the boot script
    # re-applies on restart. Containers from before strict became the default
    # run the old boot script (image content is fixed at creation), for which
    # an absent variable meant passwordless — probe for that so the answer is
    # about the container in front of us, not the current launcher.
    local created="strict" env_dump
    env_dump=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$container_name")
    if grep -qx 'SANDBOX_ALLOW_SUDO=1' <<<"$env_dump"; then
        created="passwordless (--allow-sudo)"
    elif ! docker exec "$container_name" grep -q SANDBOX_ALLOW_SUDO \
            /usr/local/bin/sandbox-privileged-boot.sh 2>/dev/null \
         && ! grep -qx 'SANDBOX_STRICT_SUDO=1' <<<"$env_dump"; then
        created="passwordless (pre-dates the strict default; recreate to get strict)"
    fi
    local sudoers="/etc/sudoers.d/$AGENT_USER"
    local current="strict"
    if docker exec -u root "$container_name" test -f "$sudoers"; then
        current="passwordless"
    fi

    if [[ -z "$action" ]]; then
        echo "Sudo in '$container_name': $current now; created as $created."
        return
    fi

    # Runs as root inside the container. The value and paths are passed as
    # positional arguments rather than interpolated into the script, and
    # /etc/sandbox-info is rewritten so the agent's own check stays truthful.
    docker exec -u root "$container_name" sh -c '
        user="$1"; sudoers="$2"; allow="$3"; info=/etc/sandbox-info
        if [ "$allow" = 1 ]; then
            echo "$user ALL=(ALL) NOPASSWD:ALL" > "$sudoers" && chmod 0440 "$sudoers"
        else
            rm -f "$sudoers"
        fi
        { [ -f "$info" ] && grep -v "^SANDBOX_ALLOW_SUDO=" "$info"; echo "SANDBOX_ALLOW_SUDO=$allow"; } > "$info.tmp" \
            && mv "$info.tmp" "$info" && chmod 0644 "$info"
    ' _ "$AGENT_USER" "$sudoers" "$([[ "$action" == on ]] && echo 1 || echo 0)"

    if [[ "$action" == "on" ]]; then
        echo "Sudo granted in '$container_name' until its next restart (created as $created)."
        echo "  The agent can now also flush the egress firewall. Revoke with: agent-sandbox sudo $container_name off"
    else
        echo "Sudo revoked in '$container_name' (created as $created)."
        if [[ "$created" != strict ]]; then
            echo "  It comes back on the next restart; recreate without --allow-sudo to make strict permanent."
        fi
    fi
}

# --- Per-project background-session state ---
# ~/.claude is one volume shared by every sandbox. Claude Code keeps its
# background-session list (jobs/) and its daemon's worker roster (daemon/) in
# it, so every sandbox listed every project's background sessions, and those
# from other projects failed because their folder is not mounted there. Each
# project gets its own volume over those two folders instead.
# Still shared: daemon.lock and the other top-level daemon.* files. They are
# single files that Claude Code replaces by rename, which a file mount does
# not survive, and Claude Code has no setting to move them.
claude_bg_volume() { # <project_dir> <jobs|daemon>
    local slug hash
    slug=$(basename "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' \
        | LC_ALL=C sed -E 's/[^a-z0-9_.-]+/-/g; s/-+/-/g; s/^[-.]+//; s/[-.]+$//')
    hash=$(printf '%s' "$1" | shasum -a 256 | cut -c1-8)
    printf '%s' "${VOLUME_PREFIX}-claude-$2-${slug}-${hash}"
}

# Create the project's jobs/ and daemon/ volumes on first use. Copies the
# project's existing jobs from the shared volume (matched on the job's cwd),
# so open background sessions survive the switch. The shared volume is
# mounted read-only and left as it is.
prepare_claude_bg_volumes() { # <project_dir>
    local project_dir="$1" jobs_vol daemon_vol uid
    jobs_vol=$(claude_bg_volume "$project_dir" jobs)
    daemon_vol=$(claude_bg_volume "$project_dir" daemon)
    if docker volume inspect "$jobs_vol" &>/dev/null \
        && docker volume inspect "$daemon_vol" &>/dev/null; then
        return 0
    fi
    for vol in "$jobs_vol" "$daemon_vol"; do
        docker volume create --label agentic-sandbox-claude-bg=true \
            --label "agentic-sandbox-project=$project_dir" "$vol" >/dev/null
    done
    uid=$(docker run --rm --network none --entrypoint id "$IMAGE_NAME" -u "$AGENT_USER")
    # New volumes mounted below another volume start out owned by root; the
    # chown makes them writable for the agent.
    docker run --rm --network none --user 0 --entrypoint bash \
        -e "PROJECT_DIR=$project_dir" -e "AGENT_UID=$uid" \
        -v "${VOLUME_PREFIX}-claude:/src:ro" \
        -v "$jobs_vol:/jobs" -v "$daemon_vol:/daemon" \
        "$IMAGE_NAME" -c '
            n=0
            for d in /src/jobs/*/; do
                [[ -f "$d/state.json" ]] || continue
                [[ "$(jq -r ".cwd // empty" "$d/state.json" 2>/dev/null)" == "$PROJECT_DIR" ]] || continue
                cp -a "$d" /jobs/ && n=$((n + 1))
            done
            chown -R "$AGENT_UID:$AGENT_UID" /jobs /daemon
            echo "Background-session volumes created; copied $n existing job(s) for this project."
        '
}

# Host directory that receives sandbox Claude Code sessions.
sessions_export_dir() {
    printf '%s' "${SANDBOX_SESSIONS_DIR:-$HOME/.agent-sessions/sandbox}"
}

# Host directory that receives sandbox vibe sessions.
vibe_sessions_export_dir() {
    printf '%s' "${SANDBOX_VIBE_SESSIONS_DIR:-$HOME/.agent-sessions/sandbox-vibe}"
}

# One-off (repeatable) copy of the sessions already in the shared config
# volumes to the host export directories. Needed once: the bind mounts hide
# whatever the volumes hold under ~/.claude/projects and ~/.vibe/logs/session.
# Never overwrites a file on the host.
cmd_export_sessions() {
    _export_volume_sessions claude projects "$(sessions_export_dir)" SANDBOX_SESSIONS_DIR
    _export_volume_sessions vibe logs/session "$(vibe_sessions_export_dir)" SANDBOX_VIBE_SESSIONS_DIR
    echo "Sandboxes created from now on write sessions to the host."
    echo "Existing sandboxes keep their old mounts: remove and start them again"
    echo "(agent-sandbox remove <container>; sbx) to switch them over."
}

# <volume suffix> <session path in the volume> <host dir> <env var name>
_export_volume_sessions() {
    local vol="${VOLUME_PREFIX}-$1" src="$2" dest="$3" var="$4"
    if [[ "$dest" != /* ]]; then
        echo "$var must be an absolute path (got: $dest)" >&2
        exit 1
    fi
    if ! docker volume inspect "$vol" &>/dev/null; then
        echo "Volume $vol does not exist; no $1 sessions to export."
        return
    fi
    mkdir -p "$dest"
    echo "Copying $1 sessions from $vol to $dest ..."
    # No network, volume read-only, the image's entrypoint (firewall) skipped.
    # --update=none: keep the host copy when both exist.
    docker run --rm --network none --user "$AGENT_USER" --entrypoint bash \
        -v "$vol:/src:ro" \
        -v "$dest:/dst" \
        "$IMAGE_NAME" -c '
            if [[ ! -d "/src/$1" ]]; then echo "  No sessions in the volume."; exit 0; fi
            cp -a --update=none "/src/$1/." /dst/
            echo "  Folders on the host: $(find /dst -mindepth 1 -maxdepth 1 -type d | wc -l)"
        ' _ "$src"
}

cmd_reset_config() {
    echo "This will delete all agent config volumes:"
    echo "  - ${VOLUME_PREFIX}-claude   (Claude Code auth, settings, skills)"
    echo "  - ${VOLUME_PREFIX}-copilot  (Copilot config)"
    echo "  - ${VOLUME_PREFIX}-vibe     (Vibe config)"
    echo "  - ${VOLUME_PREFIX}-gh       (GitHub CLI auth)"
    echo "  - ${VOLUME_PREFIX}-claude-{jobs,daemon}-*  (per-project background sessions)"
    echo ""
    echo "Any running sandboxes will be stopped first."
    read -rp "Continue? [y/N] " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "Cancelled."
        return
    fi

    # Stop any running sandboxes
    local running
    running=$(docker ps --filter "label=agentic-sandbox=true" -q)
    if [[ -n "$running" ]]; then
        echo "Stopping running sandboxes..."
        docker rm -f $running &>/dev/null
    fi

    for vol in claude copilot vibe gh; do
        docker volume rm "${VOLUME_PREFIX}-${vol}" 2>/dev/null \
            && echo "  Removed ${VOLUME_PREFIX}-${vol}" \
            || echo "  ${VOLUME_PREFIX}-${vol} (not present)"
    done
    local bg_vols
    bg_vols=$(docker volume ls -q --filter "label=agentic-sandbox-claude-bg=true")
    if [[ -n "$bg_vols" ]]; then
        # shellcheck disable=SC2086
        docker volume rm $bg_vols >/dev/null \
            && echo "  Removed $(wc -w <<<"$bg_vols" | tr -d ' ') per-project background-session volume(s)"
    fi
    echo "Done."
}

cmd_list() {
    echo "Sandboxes:"
    docker ps -a --filter "label=agentic-sandbox=true" --format "  {{.Names}}\t{{.Status}}"
    local count
    count=$(docker ps -a --filter "label=agentic-sandbox=true" -q | wc -l | tr -d ' ')
    if [[ "$count" -eq 0 ]]; then
        echo "  (none)"
    fi
}

cmd_extend() {
    local custom_dockerfile="${1:-}"
    if [[ -z "$custom_dockerfile" || ! -f "$custom_dockerfile" ]]; then
        echo "Error: provide a valid Dockerfile path"
        echo "The Dockerfile should start with: FROM agentic-sandbox:latest"
        exit 1
    fi

    ensure_image

    local custom_name
    custom_name="agentic-sandbox-custom:$(basename "$custom_dockerfile" .Dockerfile | tr '.' '-')"

    echo "Building extended image '$custom_name' from $custom_dockerfile..."
    docker build -t "$custom_name" -f "$custom_dockerfile" "$(dirname "$custom_dockerfile")"
    echo ""
    echo "Done. Use it with:"
    echo "  docker run -dit --name my-sandbox -v /path/to/project:/workspace $custom_name"
}

cmd_sync_skills() {
    local direction=""
    local container_name=""
    local container_skills_dir="/home/agent/.claude/skills"
    local host_skills_dir="$HOME/.claude/skills"

    # Parse args: optional container name and optional direction (push/pull)
    for arg in "$@"; do
        case "$arg" in
            push|pull) direction="$arg" ;;
            *) container_name="$arg" ;;
        esac
    done

    # Auto-detect a running sandbox if none specified
    if [[ -z "$container_name" ]]; then
        container_name=$(docker ps --filter "label=agentic-sandbox=true" --format '{{.Names}}' | head -1)
        if [[ -z "$container_name" ]]; then
            echo "Error: no running sandbox found"
            exit 1
        fi
    fi

    if ! docker ps --format '{{.Names}}' | grep -q "^${container_name}$"; then
        echo "Error: container '$container_name' is not running"
        exit 1
    fi

    # Ensure the container skills dirs exist. Claude's dir is the reference
    # for the status and for pull; push writes the same skills to both, so
    # vibe sees what Claude sees.
    local vibe_skills_dir="/home/agent/.vibe/skills"
    docker exec "$container_name" mkdir -p "$container_skills_dir" "$vibe_skills_dir"

    if [[ "$direction" == "push" ]]; then
        _sync_push "$container_name" "$container_skills_dir" "$host_skills_dir"
        _sync_push "$container_name" "$vibe_skills_dir" "$host_skills_dir"
        return
    elif [[ "$direction" == "pull" ]]; then
        _sync_pull "$container_name" "$container_skills_dir" "$host_skills_dir"
        return
    fi

    # Default: show status and offer both directions
    local host_list container_list
    host_list=$(_list_host_skills "$host_skills_dir")
    container_list=$(docker exec "$container_name" find "$container_skills_dir" -maxdepth 1 -mindepth 1 -printf '%f\n' 2>/dev/null | sort || true)
    # Hide container skills that exist on host but aren't syncable (e.g. a
    # stray real directory) — they'd otherwise nag as "pull to sync" forever.
    if [[ -n "$container_list" ]]; then
        container_list=$(while IFS= read -r s; do
            [[ -n "$s" ]] || continue
            if [[ -e "$host_skills_dir/$s" || -L "$host_skills_dir/$s" ]] \
                    && ! _skill_syncable "$host_skills_dir" "$s"; then
                continue
            fi
            echo "$s"
        done <<< "$container_list")
    fi

    local only_host only_container both
    only_host=$(comm -23 <(echo "$host_list") <(echo "$container_list") | grep -v '^$' || true)
    only_container=$(comm -13 <(echo "$host_list") <(echo "$container_list") | grep -v '^$' || true)
    both=$(comm -12 <(echo "$host_list") <(echo "$container_list") | grep -v '^$' || true)

    local any_diff=false

    if [[ -n "$only_host" ]]; then
        any_diff=true
        echo "Skills only on host (push to sync):"
        while IFS= read -r s; do echo "  + $s"; done <<< "$only_host"
    fi

    if [[ -n "$only_container" ]]; then
        any_diff=true
        echo "Skills only in container (pull to sync):"
        while IFS= read -r s; do echo "  + $s"; done <<< "$only_container"
    fi

    if [[ -n "$both" ]]; then
        echo "Skills in both: $(echo "$both" | wc -l | tr -d ' ')"
    fi

    if ! $any_diff; then
        echo "Skills are in sync ($(echo "$both" | wc -l | tr -d ' ') skills)."
        return
    fi

    echo ""
    echo "Options: [p]ush host→container, pu[l]l container→host, [b]oth, [s]kip"
    read -rp "Choice: " choice
    case "$choice" in
        p|P)
            _sync_push "$container_name" "$container_skills_dir" "$host_skills_dir"
            _sync_push "$container_name" "$vibe_skills_dir" "$host_skills_dir"
            ;;
        l|L) _sync_pull "$container_name" "$container_skills_dir" "$host_skills_dir" ;;
        b|B)
            _sync_push "$container_name" "$container_skills_dir" "$host_skills_dir"
            _sync_push "$container_name" "$vibe_skills_dir" "$host_skills_dir"
            _sync_pull "$container_name" "$container_skills_dir" "$host_skills_dir"
            ;;
        *) echo "Skipped." ;;
    esac
}

# Only symlinked skills sync into sandboxes. A skill is enabled by symlinking it
# (e.g. from ~/Repos/Skills/<repo>/<skill>) into ~/.claude/skills, so a
# symlink means "deliberately enabled" — that includes direct symlinks to
# other repos (dhis2-instances, dhis2-android-testing).
#
# Real (non-symlink) directories are NOT synced. On the host these are
# plugin-materialized skills or strays; sandboxes
# get plugin skills natively instead — the entrypoint installs the same
# plugins via `claude plugin install` from the marketplace — so copying the
# materialized dirs would just duplicate them. See entrypoint.sh.
_skill_syncable() {
    local dir="$1" name="$2"
    [[ -L "$dir/$name" ]]
}

# List syncable skill names on host (skips hidden files and non-syncable dirs)
_list_host_skills() {
    local dir="$1"
    [[ -d "$dir" ]] || return
    for entry in "$dir"/*; do
        [[ -e "$entry" || -L "$entry" ]] || continue
        local name
        name="$(basename "$entry")"
        [[ "$name" == .* ]] && continue
        _skill_syncable "$dir" "$name" || continue
        echo "$name"
    done | sort
}

# Push host skills → container (resolves symlinks via temp dir)
_sync_push() {
    local container_name="$1" container_dir="$2" host_dir="$3"
    [[ -d "$host_dir" ]] || { echo "No host skills directory."; return; }

    local tmpdir
    tmpdir=$(mktemp -d)
    trap "rm -rf '$tmpdir'" RETURN

    local count=0
    for entry in "$host_dir"/*; do
        [[ -e "$entry" || -L "$entry" ]] || continue
        local name
        name="$(basename "$entry")"
        [[ "$name" == .* ]] && continue
        _skill_syncable "$host_dir" "$name" || continue
        # cp -rL dereferences symlinks and copies content
        cp -rL "$entry" "$tmpdir/$name"
        count=$((count + 1))
    done

    if [[ $count -eq 0 ]]; then
        echo "No host skills to push."
        return
    fi

    docker cp "$tmpdir/." "$container_name:$container_dir/"
    # Fix ownership (needs sudo since container runs as non-root)
    docker exec -u root "$container_name" chown -R agent:agent "$container_dir"
    echo "Pushed $count skills to $container_dir."
}

# Pull container skills → host
_sync_pull() {
    local container_name="$1" container_dir="$2" host_dir="$3"
    mkdir -p "$host_dir"

    local skills
    skills=$(docker exec "$container_name" find "$container_dir" -maxdepth 1 -mindepth 1 -printf '%f\n' 2>/dev/null || true)

    local count=0
    while IFS= read -r skill; do
        [[ -z "$skill" || "$skill" == .* ]] && continue
        # Skip if host already has this skill (as file, dir, or symlink)
        [[ -e "$host_dir/$skill" || -L "$host_dir/$skill" ]] && continue
        docker cp "$container_name:$container_dir/$skill" "$host_dir/$skill"
        count=$((count + 1))
    done <<< "$skills"

    if [[ $count -eq 0 ]]; then
        echo "No new container skills to pull."
    else
        echo "Pulled $count new skills to host."
    fi
}

# Main dispatch
# Dispatch from a function, with `exit` on the same line as the call. Bash
# reads a script as it runs it, so editing this file while a command runs from
# it (e.g. a long `build`) would otherwise make bash resume at a stale offset
# in the new text once the command returns.
main() {
    case "${1:-}" in
        start)       shift; cmd_start "$@" ;;
        shell)       shift; cmd_shell "$@" ;;
        stop)        shift; cmd_stop "$@" ;;
        remove|rm)   shift; cmd_remove "$@" ;;
        recreate)    shift; cmd_recreate "$@" ;;
        sudo)        shift; cmd_sudo "$@" ;;
        reset-config) shift; cmd_reset_config "$@" ;;
        export-sessions) shift; cmd_export_sessions "$@" ;;
        list)        shift; cmd_list "$@" ;;
        build)       shift; cmd_build "$@" ;;
        extend)      shift; cmd_extend "$@" ;;
        sync-skills) shift; cmd_sync_skills "$@" ;;
        -h|--help|help|"") usage ;;
        *) echo "Unknown command: $1"; usage; exit 1 ;;
    esac
}

main "$@"; exit
