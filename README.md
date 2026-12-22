# Agentic Sandbox

A Docker-based sandbox for running AI coding agents (Claude Code, GitHub Copilot, Mistral Vibe) in isolated containers. Agents get a full dev environment without touching your host.

## Status

This repo currently uses the **Docker setup at the root** as the active path. A lighter `sandbox-runtime`-based alternative is parked under `sandbox-runtime/` and will be promoted to the active path once [upstream issue #76](https://github.com/anthropic-experimental/sandbox-runtime/issues/76) (TTY passthrough on macOS) is resolved. See `sandbox-runtime/KNOWN-ISSUES.md` for the details.

## Features

- Isolated Docker containers with resource limits (8 GB RAM, 1 GB `/dev/shm` for Chromium; no CPU limit, so a sandbox can use all the Docker VM's CPUs)
- **Egress firewall** dropping outbound traffic to anything outside an allowlist (Anthropic, GitHub, npm, pypi, dhis2.org, dev CDNs)
- Pre-installed runtimes: Python 3 (with `uv`), Node.js 22 LTS, npm/pnpm/yarn, Go (pinned in the Dockerfile, native architecture; module downloads via `proxy.golang.org`)
- Pre-installed Playwright + chromium with all Ubuntu 24.04 system deps; the browsers directory is agent-writable so projects can add the revision their npm Playwright pins
- Python libraries the DHIS2 skills' scripts import (`requests`, `httpx`, `python-dotenv`, `psycopg2-binary`, `lxml`, `defusedxml`), plus `ffmpeg`, a headless Java 17 runtime and `poppler-utils`
- Windows-installer and TPM tooling: `nsis` (`makensis`), `osslsigncode`, `p7zip`, `swtpm`/`swtpm_setup`
- Optional language extensions: Go, Java, Rust
- Multiple AI providers: Anthropic, OpenAI, Mistral, GitHub
- Non-root `agent` user with no general sudo by default, so the agent cannot remove its own firewall; `--allow-sudo` opts a sandbox in, and `agent-sandbox sudo <container> on` grants it to a running one until restart
- Named Docker volumes for persistent, isolated agent config
- Bidirectional skill sync between host and container (`sync-skills`) — pushes only *symlinked* skills (skills you have enabled by symlinking them into `~/.claude/skills`); marketplace plugins named in `SANDBOX_CLAUDE_PLUGINS` are installed natively in the container instead (see "Claude plugins")
- HTTPS-only git access (SSH disabled for security)
- The project's `.git/config` and `.git/hooks` mounted read-only, so an agent cannot plant code that git runs on the host
- Pre-published host port (`SANDBOX_HOST_PORT`) for agent-started servers the user wants to open in their browser
- Claude Code and Mistral Vibe in every sandbox, set up the same way: config volume, sandbox brief, skills and session export (see "Choosing an agent")
- Optional session export: sandbox Claude Code and vibe transcripts mounted to host directories, for host tools such as agentsview (see "Session export")
- Joinable to user-defined Docker networks for reaching dev containers (DHIS2, etc.) by name
- Optional DHIS2 instance broker integration: agents can create/reset/delete disposable `agent-*` DHIS2 test instances through a token-scoped HTTP API on the host (see "DHIS2 test instances")
- Optional Android emulator testing: agents drive an emulator on the host through its adb server — install APKs, take screenshots, tap/swipe/type (see `android-testing.md`)

## Requirements

- Docker with BuildKit (the Dockerfile uses `COPY --chmod`). Docker Desktop has it built in; with Colima or another Homebrew-installed CLI, install the plugin: `brew install docker-buildx`, and make sure `~/.docker/config.json` lists `"cliPluginsExtraDirs": ["/opt/homebrew/lib/docker/cli-plugins"]`
- With Colima, keep projects under `$HOME` (the only directory Colima shares by default) and give the VM at least 8 GB, which is each sandbox's memory limit. Sandboxes have no CPU limit; the VM's CPU count is what they share
- API keys for the agents you want to use

## Quick Start

```bash
# 1. Copy and fill in your API keys
cp .env.example .env

# 2. Build the sandbox image
agent-sandbox build

# 3. cd to your project and launch — sandbox is created/resumed automatically
cd ~/projects/my-app
sbx

# 4. Log in to your agents (first time only)
claude login
gh auth login
```

Put the two commands on your PATH with symlinks into this checkout. `~/.local/bin` needs no sudo; use `/usr/local/bin` instead if you prefer and it exists:

```bash
# from the root of this repo
mkdir -p ~/.local/bin
ln -sfn "$PWD/agent-sandbox.sh" ~/.local/bin/agent-sandbox
ln -sfn "$PWD/sbx" ~/.local/bin/sbx
```

## Usage

```
agent-sandbox.sh <command> [options]

Commands:
  start <project-dir>       Launch a new sandbox for the given project
  shell [container]         Open an interactive shell in a running sandbox
  stop [container]          Stop a running sandbox (preserves container)
  remove <container>        Remove a sandbox container (preserves volumes)
  recreate <container>      Remove a sandbox and create it again with the
                            options it was created with (preserves volumes)
  sudo <container> [on|off] Grant/revoke the agent's sudo until the next restart
  list                      List all sandboxes
  build                     Build (or rebuild) the sandbox image, dropping the
                            image it replaces when nothing still uses it
  extend <dockerfile>       Build an extended image from a language Dockerfile
  sync-skills [push|pull]   Sync ~/.claude/skills between container and host
  reset-config              Wipe all agent config volumes (with confirmation)

Options (for `start`):
  -n, --name <name>         Custom container name
  --agent <name>            claude (default), vibe, copilot, or all
  -e, --env <VAR=value>     Pass extra environment variables
  --network <name>          Attach to a Docker network (repeatable)
  -p, --port HOST:CONT      Publish an additional port (repeatable)
  --host-network            Opt out of bridge+firewall (legacy mode)
  --allow-sudo              General passwordless sudo for the agent (see "Sudo modes")
  --no-config               Skip mounting agent config volumes
  --writable-git-meta       Don't mount .git/config and .git/hooks read-only (see "Security")
```

## Sudo modes

By default the agent has **no general `sudo`** inside the container. Passwordless sudo would be convenient — runtime `apt-get`, system tweaks — but it also lets the agent remove the egress firewall that is meant to contain it:

```bash
sudo iptables -P OUTPUT ACCEPT && sudo iptables -F OUTPUT   # unrestricted internet
sudo ipset add allowed-domains <ip>                         # allowlist any host
```

`--allow-sudo` opts a sandbox in at creation:

```bash
agent-sandbox start ~/Repos/my-app --allow-sudo
```

Set `SANDBOX_ALLOW_SUDO=1` in your shell environment or `.env` to make that the default for every sandbox — including the ones `sbx` creates, since `sbx` goes through `agent-sandbox start`.

For a one-off need in a strict sandbox, grant sudo to the running container from the host instead of recreating it:

```bash
agent-sandbox sudo my-sandbox on     # agent has sudo from now on
agent-sandbox sudo my-sandbox off    # take it back
agent-sandbox sudo my-sandbox        # show current state and the mode it was created with
```

The grant is temporary by design: the next `stop`/`start` re-applies the mode the sandbox was created with, so strict stays the resting state and there is no second source of truth for the setting. If you keep granting the same sandbox sudo to install the same package, that package belongs in the image.

| | Default (strict) | `--allow-sudo` |
|---|---|---|
| `sudo` for the agent | denied | passwordless, unrestricted |
| Firewall removable by the agent | no | yes |
| Runtime `apt-get` | **not available** (grant temporarily, or install from the host) | works |
| Runtime `npm install -g` | works (agent-writable prefix) | works |

**The tradeoff is runtime package installs.** A curated sudo allowlist is not a middle ground: `apt-get install` runs maintainer scripts as root, so any package-manager entry is equivalent to full root. In a strict sandbox anything the agent needs has to be in the image already, added via `agent-sandbox extend`, granted for the session with `agent-sandbox sudo <container> on`, or installed from the host:

```bash
docker exec -u root <container> apt-get update && apt-get install -y <pkg>
```

That path goes through the same egress firewall, which is why the Ubuntu/Debian mirrors stay on the allowlist in `init-firewall.sh`.

The agent is told how to find out which mode it is in: the in-container brief describes both and gives the one-line test (`sudo -n true`), and `/etc/sandbox-info` records `SANDBOX_ALLOW_SUDO=0|1` for this container. `agent-sandbox sudo` updates that file too, so a strict sandbox's agent doesn't waste turns on `sudo apt-get` and misread the failures.

### How it works

Privileged boot happens in `sandbox-privileged-boot.sh`, the single command the agent may run as root. It applies the sudo policy, publishes `/etc/sandbox-info` and initialises the firewall — and it takes **no** instructions from its caller. Two things make that necessary:

- Passing the broker/adb host:port config through `sudo env VAR=… init-firewall.sh` would require authorising `env`, which is equivalent to full root.
- Passing it as arguments would be worse: the agent can run the wrapper whenever it likes, so `--broker-url=http://attacker:80` would let it punch its own hole in the firewall.

So the wrapper reads its config from `/proc/1/environ`. PID 1's environment is fixed by `docker run` at container creation and cannot be altered from inside, which is what makes it trustworthy. Reading another user's environ is a ptrace-mode access, so the container is given `SYS_PTRACE`; that grants the agent nothing, since capabilities belong to processes and the agent is either not root (strict, the default) or already root (`--allow-sudo`).

The mode is re-applied on every boot rather than being a one-way change to the container. That matters twice over: the container filesystem persists across `stop`/`start`, so a sandbox that dropped sudo once and never restored the sudoers entry would fail its next firewall init — and with the firewall failing closed, would never boot again. And it is what makes `agent-sandbox sudo <container> on` safe to offer: the grant is a host-side root exec that writes the sudoers file, and the next boot removes it again. The image itself ships no general sudoers entry.

## Everyday use: `sbx`

`sbx` is the daily driver: cd to a project, run `sbx`, land in Claude Code.

```bash
cd ~/projects/my-app
sbx                # create-or-resume "sbx-my-app", launch claude
                   #   (--continue when the project has session history)
sbx new            # fresh claude session (no --continue)
sbx shell          # bash shell instead of claude
sbx list           # all sandboxes: name, status, project path
sbx --agent vibe   # launch vibe instead (--yolo; continues like claude)
sbx bg "<brief>"   # background claude session; returns at once
sbx bg             # resume the latest conversation in the background
sbx stop           # end background sessions, then stop the sandbox
```

Sandboxes are named after the project directory (`~/projects/my-app` →
`sbx-my-app`); the absolute project path is stored as a Docker label, and a
short path hash is appended if two projects share a basename. `agent-sandbox
start` uses the same names, so both commands reach the same sandbox; a
container named `agentic-sandbox-<project>` from before this is still resumed. When the last
interactive session exits, the sandbox is **stopped automatically** — not
removed, so container state and volumes persist and the next `sbx` resumes
where you left off.

Inside the container the project is mounted at its full host path (e.g.
`/Users/you/projects/my-app`), so Claude's per-project session history —
which is keyed by path in the shared config volume — never collides between
projects, even when two projects share a basename.

### Background sessions: `sbx bg`

`sbx bg` starts a Claude background session (`claude --bg`) in the
project's sandbox and returns at once. It needs no terminal, so another
Claude session or a script can call it.

```bash
sbx bg "Fix the failing date test and commit on a fix/ branch."
sbx bg -n date-fix "..."            # name the session
sbx bg -C ~/projects/my-app "..."   # project other than the current directory
cat brief.md | sbx bg -             # read the brief from stdin
```

The command prints the session id. The session has Remote Control on, so it
appears in the Claude app as `SBX: <project>`. You can also open it with
`sbx shell` and then `claude attach <id>`.

Without a brief, `sbx bg` resumes the project's latest conversation in the
background, so you can carry on from the Claude app:

```bash
sbx bg          # resume the latest conversation, or start an empty session
sbx bg --new    # always start an empty session
sbx bg --resume <session-id>   # resume that conversation instead of the latest
```

What happens depends on the latest conversation:

| Latest conversation | `sbx bg` without a brief |
|---|---|
| None in this project | Starts an empty session. Prompt it from the Claude app. |
| Closed | Resumes it under its own id. A former background session keeps its saved options, including its name, so `-n` is ignored. |
| Already running in the background | Starts nothing and prints the session id. |
| Open in an interactive `sbx` session | Asks whether to start a new empty session (the default), a copy of the conversation, or nothing. Without a terminal, it starts a new empty session. |

A copy starts with the same history as the open session, and both can then
edit the same files. The latest conversation is the one whose history was
written last; a session that was never prompted has no history yet.

Note the following:

- `sbx bg` trusts the project automatically. A background session cannot
  show the workspace trust prompt, so on the first `sbx bg` in a project the
  prompt is recorded as accepted in the sandbox's Claude config. The
  container is the trust boundary; this does not change trust on the host.
- You can close the terminal: the session runs inside the container.
  Nothing stops the sandbox when a background session finishes. Stop it
  with `sbx stop` in the project (or `sbx stop -C <dir>`). It ends each
  background session with `claude stop`, so no offline entries are left in
  the Claude app, then stops the container. Conversations are kept.
- When an interactive `sbx` session exits, the sandbox is stopped only if
  no background session is working or waiting for input.
- Other Claude sessions can send instructions to a sandbox session: the
  managed settings set `crossSessionInbound` to `accept`, so messages
  arrive without an approval step. Messages from a sandbox session to a
  host session are still held, because the sandbox skips permission
  prompts and the host session does not; in the Claude app they cannot be
  approved and expire after five minutes. Have the brief name where the
  result goes (a branch or a file) instead of asking for a reply.

### Start a session from Finder

Two Finder Quick Actions start a background session in the selected
folder, with Remote Control on, so it appears in the Code section of the
Claude app:

| Quick Action | Runs |
|---|---|
| Claude Session Here | `claude --bg` on the host, under the host's Claude settings and sandbox |
| Claude Sandbox Session Here | `sbx bg` in the folder's Docker sandbox |

Both continue the folder's latest conversation. They start an empty session
when there is no earlier conversation, or when the latest one is open in a
terminal or the Claude app. If the latest one already runs in the
background, they start nothing.

Install them once:

```bash
finder/install.sh
```

The script writes both workflows to `~/Library/Services` and links
`finder/claude-here` into `~/.local/bin`. Right-click a folder, then choose
Quick Actions (or Services) and the action. A notification says what
happened; details go to `~/Library/Logs/claude-here.log`. The sandbox
action starts Docker Desktop first if it is not running.

Note the following:

- The host action marks the folder as trusted in `~/.claude.json`, as
  accepting the trust prompt would. A background session cannot show the
  prompt, so choosing the action on a folder is the decision to trust it.
- A host session fails in Desktop, Documents and Downloads unless the
  Claude background daemon may read that folder. macOS checks the
  permission of the app that started the daemon; when the Claude app
  started it, give Claude access in System Settings > Privacy & Security >
  Files and Folders. The sandbox action is not affected.
- The first sandbox action in a folder creates its sandbox, which takes a
  few minutes. The notification comes when the session has started.
- The script turns both actions on in the Services settings, because
  macOS has hidden them after a restart. If one is still missing, run
  `finder/install.sh` again and relaunch Finder, or turn it on in System
  Settings > Keyboard > Keyboard Shortcuts > Services > Files and Folders.
- `finder/install.sh --uninstall` removes both.

Management stays in `agent-sandbox` (`build`, `stop`, `remove`,
`sync-skills`, `reset-config`). To create a sandbox with non-default options
(extra networks, ports), use `agent-sandbox start -n <name>` with the name
`sbx` would derive — `sbx` will then find and reuse it.

## Choosing an agent

Every sandbox installs Claude Code at first start and mounts the Claude and vibe config volumes. `--agent NAME` picks which agent `sbx` launches; `sbx --agent vibe` installs Mistral Vibe the first time it runs in a sandbox that does not have it. `--agent copilot` or `all` also installs GitHub Copilot and mounts its volume.

| Agent | Install | Config volume | Instructions file | Skills folder |
|---|---|---|---|---|
| `claude` (default) | `curl https://claude.ai/install.sh \| bash`, one sandbox at a time; npm fallback, linked to `~/.local/bin/claude` | `agentic-sandbox-claude` → `~/.claude` | `~/.claude/CLAUDE.md` | `~/.claude/skills` |
| `vibe` | `uv tool install mistral-vibe` | `agentic-sandbox-vibe` → `~/.vibe` | `~/.vibe/AGENTS.md` | `~/.vibe/skills` |
| `copilot` | `npm install -g @github/copilot` | `agentic-sandbox-copilot` → `~/.copilot` | none | none |

Claude and vibe are set up the same way:

- The entrypoint writes the same sandbox brief, plus the host addendum, to each agent's instructions file on every boot.
- `agent-sandbox sync-skills push` copies the host skills to both skills folders.
- `sbx` launches both without approval prompts (`claude --dangerously-skip-permissions`, `vibe --yolo`) and continues the project's last session unless you run `sbx new`.
- Session export works for both (see "Session export").

Two things stay Claude-only: the per-project background-session volumes and the marketplace plugins. Vibe has no equivalent of either.

Containers created before this change have only the Claude volume, and `sbx --agent vibe` warns about it. Copy any vibe sessions out of such a container first (see "Session export"), then remove it and run `sbx` again.

## Networking and host-visible ports

By default the sandbox uses **bridge networking with an egress firewall** that drops outbound traffic to anything not on the allowlist. The container starts an iptables firewall at boot (verified by trying to reach `example.com`, which must fail, and `api.anthropic.com`, which must succeed).

The firewall **fails closed**: if init fails (no `NET_ADMIN`, a DNS hiccup, an unreachable GitHub API), the container refuses to start rather than coming up with unrestricted egress. Use `--host-network` when you deliberately want no firewall.

The launchers also **wait for the firewall before attaching**. `docker start` returns before the entrypoint has finished configuring iptables, and `docker exec` bypasses the entrypoint's ordering entirely, so without this a session could be live while egress was still open — a 2–4 s window on every start, not just first creation. The entrypoint clears `/tmp/sandbox-firewall-ready` on boot and writes it once egress is filtered; `sbx` and `agent-sandbox` block on that marker (90 s timeout).

**DNS is restricted to the container's own resolver.** A rule matching only on port 53 would let any unprivileged process reach any nameserver on the internet and tunnel data out past the allowlist. On a user-defined network (`dev-net`) the resolver is Docker's embedded one on `127.0.0.11`, reached over loopback; on the default bridge the external resolver from `/etc/resolv.conf` gets an explicit rule. Residual risk worth knowing: that resolver is recursive, so lookups of an attacker-controlled domain are still forwarded upstream. Pinning the destination removes the trivial channel, not DNS tunnelling in general — closing that needs a filtering resolver, not iptables.

To make a server the agent starts visible in your host browser, `agent-sandbox start` pre-publishes a random port from `49200–49300` and exposes it inside the container as:

- the `SANDBOX_HOST_PORT` environment variable
- `/etc/sandbox-info` (a single-line plain-text dump for tools that don't read env)

```bash
# Inside the sandbox:
python -m http.server "$SANDBOX_HOST_PORT"
# Then on the host: open http://localhost:<that-port>
```

The port is **container-scoped**, not written into the shared `~/.claude` volume — each sandbox gets its own random port and won't clobber another sandbox's hint. To tell Claude about the port, either mention it in your prompt ("start the visual companion on `$SANDBOX_HOST_PORT`") or add a hint to a project-level `CLAUDE.md` in repos that regularly need it.

The sandbox is automatically attached to a Docker user-defined network called **`dev-net`** (auto-created on first start). Put any sibling dev containers (DHIS2, dev DBs, MCP servers wrapped in containers) on the same network and the sandbox reaches them by container name:

```bash
docker run -d --name dhis2 --network dev-net dhis2/core:...
agent-sandbox start ~/Repos/dhis2-app
# Inside: curl http://dhis2:8080/api/me   (resolves via Docker DNS)
```

Pass `--no-dev-net` to skip this and use only the default Docker bridge. Pass `--network OTHER` to attach to additional networks on top of dev-net.

See `dev-net.md` for the full design including DHIS2 docker-compose patterns and CORS/auth notes.

### MCP servers

Stdio-type MCP servers configured on the host (e.g. `python -m my_mcp` spawned by Claude) cannot be invoked across the container boundary — the host's paths and binaries aren't visible inside the container.

Two practical patterns inside the sandbox:

- **Install the MCP server inside the container.** Add the pip/npm install to the Dockerfile or run it manually inside the sandbox; configure Claude's `mcpServers` to point at the in-container binary. Auth/state goes in the agent's named volume.
- **Wrap the MCP server as a container on `dev-net`.** Run it once with `--network dev-net --name my-mcp`. Switch it to an HTTP transport and configure Claude to reach `http://my-mcp:PORT`.

See `dev-net.md` for the full discussion.

### Claude plugins

Marketplace plugins (from e.g. [claude-plugins-official](https://github.com/anthropics/claude-plugins-official)) are installed **natively** in the container, not synced from the host. On first `claude`/`all` start the entrypoint runs `claude plugin marketplace add` + `claude plugin install` for a configurable set; the marketplace is a public GitHub repo, which the egress firewall already allows. Skills then load namespaced (`<plugin>:<skill>`) and update with the plugin. Plugin state persists in the `agentic-sandbox-claude` volume, and the install commands are idempotent so they're cheap to re-run each boot.

No plugins are installed by default. Name them at start:

```bash
# space-separated plugin@marketplace ids
agent-sandbox start ~/Repos/app -e SANDBOX_CLAUDE_PLUGINS="some-plugin@claude-plugins-official other@mkt"
```

Removing a plugin from this list does not uninstall it: the install persists in the shared `agentic-sandbox-claude` volume. To remove one, run `claude plugin uninstall <plugin>@<marketplace>` in any Claude sandbox.

This is why `sync-skills` only pushes *symlinked* skills: the real (non-symlink) directories in `~/.claude/skills` are plugin-materialized copies, and the sandbox gets those from the plugin instead.

### DHIS2 test instances (d2-broker)

If the host runs [`d2-broker`](https://github.com/olavpo/dhis2-docker-tools) (from the dhis2-docker-tools repo), agents in the sandbox can ask the host to create, reset, start/stop and delete **disposable DHIS2 test instances** — without any host shell or Docker access.

Wiring is automatic: when `$DHIS2_BASE/_broker/tokens.json` exists on the host, `agent-sandbox start` passes the **agent-scoped** token into the container (`DHIS2_BROKER_URL` + `DHIS2_BROKER_TOKEN`), and the firewall opens egress to that single `host.docker.internal` port only. Opt out with `--no-dhis2-broker`.

The agent token is restricted by the broker itself: only instances named `agent-*`, only curated seed databases from `$DHIS2_BASE/_seeds/` (never real-data backups, host paths, or URLs), and a cap on concurrent instances. Created instances join `dev-net`, so the agent reaches them at `http://dhis2-<name>:8080`. See section 9 of `dev-net.md` and `broker.md` in dhis2-docker-tools.

One-time host setup:

```bash
d2-broker install    # launchd service on port 9300 + tokens + Claude skill
```

### Android emulator testing (adb)

If an adb server is listening on the host (port 5037), `agent-sandbox start` passes `ADB_SERVER_SOCKET=tcp:host.docker.internal:5037` into the container and the firewall opens egress to that single port. The in-container `adb` client reads the variable natively, so the agent can install APKs on the host's Android emulator, take screenshots, inspect the UI hierarchy and tap/swipe/type — enough to test the DHIS2 Android app against a broker-created DHIS2 instance (which the app reaches at `http://10.0.2.2:<http_port>`). Opt out with `--no-adb`.

Host setup (emulator install, adb launchd service, getting the APK): see `android-testing.md`.

If you need a specific extra port forwarded:

```bash
agent-sandbox start ~/Repos/my-app -p 5173:5173
```

To bypass the firewall entirely (e.g. for debugging, or when you need broad network access):

```bash
agent-sandbox start ~/Repos/my-app --host-network
# This re-enables --network=host and disables the firewall.
# SANDBOX_HOST_PORT is not set in this mode (no port forwarding needed).
```

## Agent Authentication

Each agent's auth lives in its named Docker volume. Log in once from any sandbox and it persists across all later sandboxes.

| Agent | `--agent` | Login command | Config volume |
|---|---|---|---|
| Claude Code | `claude` (default) | `claude login` | `agentic-sandbox-claude` |
| GitHub Copilot | `copilot` | `copilot` then follow prompts | `agentic-sandbox-copilot` |
| Mistral Vibe | `vibe` | `MISTRAL_API_KEY` in `.env` | `agentic-sandbox-vibe` |

## GitHub Token

The container uses HTTPS for git operations (SSH is not installed).

Sandboxes only ever receive the dedicated `SANDBOX_GITHUB_TOKEN` from your `.env`. Your personal `GITHUB_TOKEN` is **never** passed in — if it's set but `SANDBOX_GITHUB_TOKEN` isn't, the launcher prints a note and the sandbox gets no GitHub access. This guarantees agents can't inherit broader scopes than the dedicated token grants.

### Creating the read-only token

To prevent the agent from pushing or merging, use a **fine-grained** GitHub PAT:

1. GitHub Settings → Developer settings → **Fine-grained tokens**
2. **Repository access**: All repositories
3. **Permissions → Contents**: **Read-only**
4. Set as `SANDBOX_GITHUB_TOKEN` in your `.env`

Local git ops (commit, branch, diff, log) and clone/fetch/pull still work — only remote pushes are blocked, enforced server-side.

## Skill Sync

Claude Code skills (slash commands) live in `~/.claude/skills/` on host and container. Host skills are often symlinks to other repos, so they're resolved and copied via `sync-skills` rather than mounted:

```bash
agent-sandbox sync-skills              # interactive: shows diff, choose direction
agent-sandbox sync-skills push         # push host skills into running sandbox
agent-sandbox sync-skills pull         # pull container skills back to host
```

After starting a new sandbox, run `agent-sandbox sync-skills push` to populate it.

## Session export

Sandbox sessions live in the shared config volumes, inside the Docker VM, where host tools cannot read them. Session export bind-mounts host directories over the session folders in every sandbox:

| Agent | Folder in the sandbox | Host directory | Setting in `.env` |
|---|---|---|---|
| Claude Code | `~/.claude/projects` | `~/.agent-sessions/sandbox` | `SANDBOX_SESSIONS_DIR` |
| Mistral Vibe | `~/.vibe/logs/session` | `~/.agent-sessions/sandbox-vibe` | `SANDBOX_VIBE_SESSIONS_DIR` |

Only the session transcripts leave the volumes. Credentials, settings and skills stay in them.

Use it to search or archive sandbox sessions on the host, for example with [agentsview](https://github.com/kenn-io/agentsview).

### Turn it on

> **Warning:** a new mount hides the sessions already in the volume. Run the export command before you start any sandbox with export turned on.

1. Copy the existing sessions to the host. This also creates the export directories, which turns the mounts on:

   ```bash
   agent-sandbox export-sessions
   ```

2. Remove and start each existing sandbox again. A container keeps the mounts it was created with:

   ```bash
   agent-sandbox remove <container>
   cd <project> && sbx
   ```

Each mount is active only when its host directory exists. Delete a directory to turn its export off. Settings in `.env` must be absolute paths.

`export-sessions` never overwrites a file on the host, so you can run it again at any time. It copies from the config volumes only. A container created without the vibe volume keeps its vibe sessions in the container itself; copy them with:

```bash
docker cp <container>:/home/agent/.vibe/logs/session/unified ~/.agent-sessions/sandbox-vibe/
```

The project is mounted at its host path, so each project's session folder has the same name in the sandbox and on the host.

### Read the sessions with agentsview

Run agentsview on the host, not in a sandbox. Add the export directories to `~/.agentsview/config.toml`:

```toml
disable_update_check = true

[agents.claude]
dirs = ["~/.claude/projects", "~/.agent-sessions/sandbox"]

[agents.vibe]
dirs = ["~/.vibe/logs/session", "~/.agent-sessions/sandbox-vibe"]
```

A non-empty `dirs` list replaces the default, so keep each agent's default folder in it. Cowork sessions are read from their default macOS location without extra configuration.

## Background sessions

Claude Code keeps its list of background sessions in `~/.claude/jobs` and its daemon state in `~/.claude/daemon`. Each project gets its own volume for these two folders, so a sandbox only lists the background sessions of its own project. The volumes are named `agentic-sandbox-claude-jobs-<project>-<hash>` and `agentic-sandbox-claude-daemon-<project>-<hash>`.

When the volumes are created, the sandbox copies the project's existing background sessions from the shared volume into them. The shared volume is not changed. A container keeps the mounts it was created with: remove and start existing sandboxes again to switch them over.

`daemon.lock` and the other `~/.claude/daemon.*` files stay shared by all sandboxes. Claude Code replaces them by rename, which a file mount does not survive. If two sandboxes run at the same time, their daemons use the same lock file.

`agent-sandbox reset-config` also deletes these volumes.

## Language Extensions

```bash
agent-sandbox extend extensions/java.Dockerfile
agent-sandbox extend extensions/rust.Dockerfile
```

## Configuration

### API Keys

Copy `.env.example` to `.env`:

```
ANTHROPIC_API_KEY=sk-ant-...
OPENAI_API_KEY=sk-...
MISTRAL_API_KEY=...
SANDBOX_GITHUB_TOKEN=github_pat_...
```

### Image housekeeping

Rebuilding moves the `agentic-sandbox:latest` tag to the new image and leaves the previous one untagged — a `<none>:<none>` entry of ~2.7 GB in Docker Desktop. `build` now removes the image it replaced automatically.

It can only do that when nothing references the old image, and **stopped sandboxes still count**. `sbx` stops containers rather than removing them so sessions stay resumable, so old sandboxes accumulate and pin the image they were created from. When a rebuild reports:

```
Previous image kept — still used by: sbx-foo sbx-bar ...
```

that is the reason. Reclaim the space by removing sandboxes you're done with, after which the next build drops the image:

```bash
agent-sandbox list                  # see what exists
agent-sandbox remove sbx-old-thing  # container only; config volumes are kept
```

The prune is deliberately scoped to this image — it never runs `docker image prune`, which would also delete unrelated dangling images from your other projects.

## Project Structure

```
.
├── sbx                     # One-command launcher (the daily driver)
├── agent-sandbox.sh        # CLI for managing sandboxes
├── Dockerfile              # Main sandbox image (Ubuntu 24.04)
├── docker-compose.yml      # Compose with named volumes
├── entrypoint.sh           # Startup: installs agents, sets up git auth
├── .env.example            # API key template
├── extensions/             # Optional language Dockerfiles
├── claude-managed/         # Claude Code managed settings and the no-push hook (root-owned in the image)
├── tests/                  # Tests for sbx helpers and the no-push hook
└── sandbox-runtime/        # PARKED: lighter sandbox-runtime alternative
    ├── KNOWN-ISSUES.md     #   reason it's not active (upstream TUI bug)
    └── ...
```

## Security

- Containers run as non-root `agent` user with no general sudo unless opted in
- Agent config in named Docker volumes, isolated from host filesystem — but **shared between sandboxes** (see below)
- Host skills copied via `sync-skills`, not mounted
- SSH disabled (no `openssh-client`, `SSH_AUTH_SOCK` cleared)
- All git via HTTPS using `GITHUB_TOKEN`
- Resource limits prevent runaway agent processes
- API keys injected at runtime, never baked into images
- **Egress firewall on by default**: outbound traffic restricted to an explicit allowlist (Anthropic, GitHub, npm, pypi, dhis2.org, dev CDNs). Adapted from [Anthropic's reference dev container](https://github.com/anthropics/claude-code/blob/main/.devcontainer/init-firewall.sh) with extensions for our domain list and Docker-network handling. Verified at every container start, **fails closed** if init fails, DNS is pinned to the container's own resolver, and the launchers refuse to attach until egress is actually filtered. Bypass with `--host-network` if needed.
- **Self-healing firewall**: the background refresh loop re-checks the rules, not just the allowlist, and re-applies the full policy if they have been flushed or weakened — so a sandbox that lost its firewall is re-fenced within one interval (default 300 s) instead of staying open until it is next recreated. The repair reuses the allowlist it already resolved, because re-resolving needs exactly the working egress that is broken at that moment.
- **Strict sudo by default**: the agent has no general root, so the firewall cannot be removed from inside. Costs runtime `apt-get`; `--allow-sudo` (or `SANDBOX_ALLOW_SUDO=1`) opts a sandbox in, and `agent-sandbox sudo <container> on` grants it to a running one until restart. See "Sudo modes" above. With sudo allowed the firewall stops accidental and injected egress, not an agent that deliberately sets out to defeat it — the self-healing loop makes that tamper-evident rather than tamper-proof.
- **Git metadata is read-only**: the project is mounted read-write, and git on the host executes `.git/hooks/*` and acts on `.git/config` (`core.hooksPath`, `core.fsmonitor`, filter and diff drivers, aliases). An agent able to write either could run code on your machine the next time you use git in that project — for example during the signing rebase. `agent-sandbox start` therefore mounts both read-only over the project mount (creating `.git/hooks` on the host if it is missing). Commits, branches, fetch, pull and checkout still work; commands that write repo config (`git remote add`, `git branch -u`, local `git config`, creating a branch that tracks a remote one) fail in the sandbox and belong on the host. Opt out per sandbox with `--writable-git-meta`. Only applies to sandboxes created after this change, and only to the top-level repo (not submodules under `.git/modules`). Because a bind-mounted file pins its inode, a `git config` you run on the host reaches a running sandbox only after it restarts.
- **Agents cannot push**: the read-only `SANDBOX_GITHUB_TOKEN` makes GitHub reject pushes. On top of that, the image installs Claude Code managed settings (`/etc/claude-code/managed-settings.json`) with a hook that refuses `git push` in any form and `gh pr create`, `gh pr merge`, `gh repo sync` and `gh release create`. Both files are root-owned, so unlike `settings.json` in the shared `~/.claude` volume, an agent cannot edit or remove them (unless the sandbox has sudo). The hook also covers the case where a token with write access is injected by mistake. Source: `claude-managed/`. Test: `tests/test-no-git-push.sh`.
- **7-day package delay**: `npm`, `npx` and `uv` only install versions published more than 7 days ago (`npm_config_min_release_age=7`, `UV_EXCLUDE_NEWER="7 days"`). Most malicious releases are found and pulled within days, and a newly registered look-alike package name is too new to install. Override one command with `--min-release-age 0` (npm) or `--exclude-newer <date>` (uv), for example for an urgent security fix. Plain `pip` is not covered; use `uv pip`.

### Known limits

These are properties of the design rather than bugs; know them when deciding what to run in a sandbox.

- **The project tree itself is still host-executable.** The git guard above covers what git runs implicitly. It cannot cover files you run on purpose: `package.json` scripts, `Makefile`, `.envrc` (direnv), `.vscode/tasks.json`, test suites, build scripts. Review agent changes to those before running them on the host.
- **The allowlist is by IP address, not hostname.** `init-firewall.sh` resolves each allowed domain once (and every 300 s) and allows the resulting IPs. Several allowed hosts sit on shared infrastructure — CloudFront (`releases.dhis2.org`, `docs.dhis2.org`), Google (`dl.google.com`, `maven.google.com`, `proxy.golang.org`, `sum.golang.org`, and `storage.googleapis.com`, which the Go proxy redirects to and which serves every Google Cloud Storage bucket, so a signed upload URL is an open exfiltration path), `sentry.io`, and GitHub's web, API and git ranges (which serve every repo, gist and account on `github.com`, so an agent holding any token can push data to a repo of its choosing). Anything else served from the same IPs is reachable too, so a determined agent can still reach attacker-controlled content or exfiltrate data through those providers. The firewall stops accidental and casual egress and makes injected-prompt exfiltration much harder; it is not an airtight data boundary. Closing that gap would need an HTTPS proxy that filters on SNI/hostname.
- **No Docker access, on purpose.** Mounting the Docker socket would hand the agent root on the Docker VM and the ability to start containers outside the egress firewall (including `docker build` steps, whose `RUN`s get unfiltered network). Build and test images on the host; for a DHIS2 instance, use the broker.
- **DNS lookups are forwarded upstream.** DNS is pinned to the container's own resolver, but that resolver is recursive, so data can still leave encoded in lookups of an attacker's domain (see "Networking and host-visible ports").
- **Session export gives the agent a writable host directory.** With session export on, every sandbox can write to `~/.agent-sessions/sandbox` and `~/.agent-sessions/sandbox-vibe`, and host tools such as agentsview parse those files. A hostile agent could plant files crafted to attack such a tool, or fill the disk. Nothing in that directory is executed by the sandbox setup itself. Delete the directory to turn export off.
- **Config volumes are shared across sandboxes.** Every sandbox mounts the same `agentic-sandbox-claude` volume at `~/.claude` — that is what makes "log in once" work. It also means an agent in one project can change what agents in every other project run: `settings.json` (including hooks, which execute commands), `CLAUDE.md`, installed skills and plugins, and the stored OAuth credentials. A prompt injection picked up in one repo can therefore persist into the others. The entrypoint rewrites only its own marked block of `CLAUDE.md` on each boot; nothing resets the rest. If a sandbox may have been exposed to hostile content, inspect `settings.json` and `skills/` in the volume, or run `agent-sandbox reset-config` and log in again. The same applies to the `gh`, `copilot` and `vibe` volumes; for vibe, check `config.toml`, `AGENTS.md`, `agents/` and `skills/`.

### Read-only base image

To pin `ubuntu:24.04` to a specific digest for reproducible builds:

```bash
docker pull ubuntu:24.04
docker inspect --format='{{index .RepoDigests 0}}' ubuntu:24.04
# Then edit Dockerfile: FROM ubuntu:24.04@sha256:<digest>
```

## Comparison with Anthropic's reference dev container

Anthropic publishes a reference dev container at [anthropics/claude-code/.devcontainer](https://github.com/anthropics/claude-code/tree/main/.devcontainer). The main differences:

| | This setup | Anthropic reference |
|---|---|---|
| Base image | `ubuntu:24.04` | `node:20` |
| Agents | Claude + Copilot + Vibe | Claude only |
| Toolchain | Python, Node, uv, Playwright + chromium, language extensions available | Node + general dev tools |
| Network | bridge + iptables egress firewall | bridge + iptables egress firewall |
| Egress allowlist | Anthropic + GitHub + npm + pypi + dhis2 + dev CDNs | Anthropic + GitHub + npm + sentry + vscode marketplace |
| Volume isolation | Shared across all sandboxes (log in once) | Per-`${devcontainerId}` (re-login per project) |
| Project mount | Full host path (unique per project) | `/workspace` |
| Skills sync | Bidirectional `sync-skills` command | n/a (Claude-only image) |
| Host-visible port | Random `SANDBOX_HOST_PORT` from 49200-49300, auto-published | Manual port forwarding via VS Code |
| Joinable to user networks | `--network dev-net` flag | n/a |
| INPUT chain | ACCEPT (port forwarding from host works) | DROP (no port forwarding needed) |

**Differences worth noting:**
- We keep INPUT ACCEPT because the user often wants to reach a sandbox-started server from their host browser; Anthropic's setup uses VS Code's remote-container protocol and doesn't need it.
- Our allowlist includes pypi (for Python agents) and dhis2 (the user's primary domain).
- Shared auth volume + multi-agent + Ubuntu base are deliberate differences from Anthropic's minimal-Claude-only design.

## License

BSD 3-Clause. See `LICENSE`.
