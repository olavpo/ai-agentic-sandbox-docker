FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ARG TZ=Etc/UTC

# ports.ubuntu.com (the arm64 mirror) has outage spells; pass e.g.
#   --build-arg UBUNTU_MIRROR=https://mirror.kumi.systems/ubuntu-ports
# to build via an alternative mirror. Empty = keep the default.
ARG UBUNTU_MIRROR=""
RUN if [ -n "$UBUNTU_MIRROR" ]; then \
        sed -i "s|http://ports.ubuntu.com/ubuntu-ports|$UBUNTU_MIRROR|g" \
            /etc/apt/sources.list.d/ubuntu.sources; \
    fi

# Create non-root user (handle UID 1000 conflicts on Ubuntu base images)
ARG USERNAME=agent
ARG USER_UID=1000
ARG USER_GID=$USER_UID

RUN apt-get update && apt-get install -y --no-install-recommends locales sudo \
    && locale-gen en_US.UTF-8 \
    && EXISTING_USER=$(getent passwd "$USER_UID" | cut -d: -f1) \
    && if [ -n "$EXISTING_USER" ]; then \
           if [ "$EXISTING_USER" != "$USERNAME" ]; then \
               usermod  -l "$USERNAME" "$EXISTING_USER"; \
               usermod  -d "/home/$USERNAME" -m "$USERNAME"; \
               groupmod -n "$USERNAME" "$EXISTING_USER"; \
           fi; \
       else \
           groupadd --gid "$USER_GID" "$USERNAME"; \
           useradd --uid "$USER_UID" --gid "$USER_GID" -m -s /bin/bash "$USERNAME"; \
       fi

# No general sudo in the image. Strict is the default: the agent has no root,
# so it cannot flush the egress firewall (`sudo iptables -F OUTPUT`). A sandbox
# created with --allow-sudo gets /etc/sudoers.d/$USERNAME written at boot by
# sandbox-privileged-boot.sh, and every other boot removes it again, so the mode
# is a per-boot decision rather than a one-way change to the container. The
# host can also grant it to a running sandbox until its next restart
# (`agent-sandbox sudo <container> on`). See docs/UPSTREAM-DOCKER-IMPROVEMENTS.md §1.

# Base system tools (includes iptables/ipset/aggregate for the egress firewall;
# adb is the client for driving an Android emulator on the host — see
# android-testing.md). ffmpeg and the JRE are for Android screen recordings and
# Maestro; poppler-utils is what Claude Code's Read tool needs to open PDFs.
# Strict sudo means agents can't apt-install any of these themselves.
RUN apt-get update && apt-get install -y --no-install-recommends \
    adb \
    aggregate \
    bash \
    bash-completion \
    build-essential \
    ca-certificates \
    curl \
    diffutils \
    ffmpeg \
    dnsutils \
    fd-find \
    file \
    fzf \
    gawk \
    gh \
    git \
    git-delta \
    gnupg2 \
    htop \
    iproute2 \
    iptables \
    ipset \
    jq \
    less \
    lsof \
    make \
    man-db \
    nano \
    openjdk-17-jre-headless \
    poppler-utils \
    postgresql-client \
    procps \
    ripgrep \
    rsync \
    sed \
    shellcheck \
    socat \
    tree \
    unzip \
    vim \
    wget \
    yamllint \
    zip \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

# Build/test tooling for projects that ship a Windows installer and use a TPM:
# swtpm (+ swtpm_setup) is a software TPM for TPM-backed tests; nsis
# (makensis), osslsigncode and p7zip build, sign/verify and unpack Windows
# installers. Kept as its own layer so the base tools above stay cached.
RUN apt-get update && apt-get install -y --no-install-recommends \
    nsis \
    osslsigncode \
    p7zip-full \
    swtpm \
    swtpm-tools \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

# Go, for the native architecture (arm64 on Apple Silicon). Bump with
# --build-arg GO_VERSION=1.x.y. A go.mod that asks for a newer toolchain gets it
# automatically (GOTOOLCHAIN=auto) through proxy.golang.org / sum.golang.org,
# which init-firewall.sh allows, so this pin only needs to be roughly current.
# (Downloaded from dl.google.com rather than go.dev, which is not reachable
# from every network.)
ARG TARGETARCH
ARG GO_VERSION=1.27.4
RUN curl -fsSL "https://dl.google.com/go/go${GO_VERSION}.linux-${TARGETARCH}.tar.gz" \
       | tar -C /usr/local -xz \
    && /usr/local/go/bin/go version
ENV PATH="/usr/local/go/bin:${PATH}"

# Python (system + pip)
RUN apt-get update && apt-get install -y --no-install-recommends \
    python3 \
    python3-pip \
    python3-venv \
    && ln -sf /usr/bin/python3 /usr/bin/python \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

# Python libraries the DHIS2 skills' bundled scripts import (dhis2-metadata,
# dhis2-integrity, the docx validator). pip rather than apt to match what the
# skills' requirements files name.
ENV PIP_BREAK_SYSTEM_PACKAGES=1
RUN pip install --no-cache-dir \
    defusedxml \
    httpx \
    lxml \
    psycopg2-binary \
    python-dotenv \
    requests

# Node.js 22 LTS
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt-get install -y --no-install-recommends nodejs \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

# Install common global npm tools
RUN npm install -g typescript ts-node pnpm yarn

# Project mounts can show up owned by another uid (root, or the host user)
# mid-session, and git then refuses with "detected dubious ownership". The
# container is single-user, so trusting every path costs nothing.
RUN git config --system --add safe.directory '*'

# Playwright + chromium with system deps.
# `playwright install --with-deps` handles Ubuntu 24.04's renamed packages
# (libcups2t64, etc.) that direct apt-get installs would miss.
# The browsers dir belongs to the agent user: the npm @playwright/test and
# @playwright/cli in projects pin other Chromium revisions than this Python
# package, and `npx playwright install chromium` has to be able to add them.
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/playwright-browsers
RUN pip install playwright \
    && mkdir -p /opt/playwright-browsers \
    && playwright install --with-deps chromium \
    && chown -R $USERNAME:$USERNAME /opt/playwright-browsers \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

# Environment
ENV TZ="$TZ"
ENV DEVCONTAINER=true
ENV LANG=en_US.UTF-8
ENV LC_ALL=en_US.UTF-8
ENV CLAUDE_CONFIG_DIR="/home/$USERNAME/.claude"
# Claude Code's own copy-on-select needs a clipboard the container doesn't have,
# so give mouse drag back to the host terminal. Wheel scrolling still works.
ENV CLAUDE_CODE_DISABLE_MOUSE_CLICKS=1

# Runtime `npm install -g` targets an agent-writable prefix instead of /usr,
# so installing an agent at boot needs no root. That is what lets the default
# strict sandbox run without the agent ever having general root. Build-time
# globals above were installed as root into /usr and stay there.
ENV NPM_CONFIG_PREFIX="/home/$USERNAME/.npm-global"

# Create workspace and config directories
RUN mkdir -p /workspaces /home/$USERNAME/.claude/skills /home/$USERNAME/.config/gh /home/$USERNAME/.copilot /home/$USERNAME/.vibe/logs/session /home/$USERNAME/.vibe/skills /home/$USERNAME/.npm-global/bin
RUN echo 'export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$PATH"' | tee -a /home/$USERNAME/.bashrc /home/$USERNAME/.profile \
    && echo 'alias claude="claude --dangerously-skip-permissions"' | tee -a /home/$USERNAME/.bashrc /home/$USERNAME/.profile \
    && echo 'alias vibe="vibe --yolo"' | tee -a /home/$USERNAME/.bashrc /home/$USERNAME/.profile
RUN chown -R $USERNAME:$USERNAME /workspaces /home/$USERNAME/.claude /home/$USERNAME/.config /home/$USERNAME/.copilot /home/$USERNAME/.vibe /home/$USERNAME/.npm-global

WORKDIR /tmp
USER $USERNAME

# Install uv (Python package manager)
RUN curl -LsSf https://astral.sh/uv/install.sh | sh

ENV PATH="/home/$USERNAME/.local/bin:/home/$USERNAME/.npm-global/bin:/home/$USERNAME/go/bin:${PATH}"

SHELL ["/bin/bash", "-c"]

COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh
COPY --chmod=755 init-firewall.sh /usr/local/bin/init-firewall.sh
COPY --chmod=755 sandbox-privileged-boot.sh /usr/local/bin/sandbox-privileged-boot.sh

# The agent's single sudo entry: the privileged-boot wrapper, which takes no
# instructions from its caller (it reads its config from PID 1's environment).
# This is what the entrypoint uses to set up the firewall, publish
# /etc/sandbox-info and apply the sudo policy, so it must stay available even
# in strict sandboxes (the default), where /etc/sudoers.d/agent does not exist.
#
# Note there is deliberately no entry for init-firewall.sh itself: authorising
# it directly would need `sudo env VAR=...` to pass the broker/adb host:port
# config through, and authorising `env` is equivalent to full root.
USER root
RUN echo "$USERNAME ALL=(root) NOPASSWD: /usr/local/bin/sandbox-privileged-boot.sh" \
        > /etc/sudoers.d/$USERNAME-boot \
    && chmod 0440 /etc/sudoers.d/$USERNAME-boot

# Claude Code managed settings: a hook that refuses git push and gh PR
# commands, Remote Control at startup, and crossSessionInbound "accept" so
# host sessions can message sandbox sessions without an approval step.
# Root-owned, so the agent (which runs with
# --dangerously-skip-permissions and owns ~/.claude) cannot edit or remove it.
# The read-only GITHUB_TOKEN already makes pushes fail at GitHub; this stops
# agents trying, and still holds if a token with write access is ever injected.
# A sandbox with sudo (--allow-sudo) can still change it.
# Create the folders first: COPY --chmod would give a new parent folder the
# file's mode (644), which the agent user cannot open.
RUN mkdir -p -m 755 /etc/claude-code /usr/local/lib/agent-sandbox
COPY --chmod=644 claude-managed/managed-settings.json /etc/claude-code/managed-settings.json
COPY --chmod=755 claude-managed/no-git-push.sh /usr/local/lib/agent-sandbox/no-git-push.sh
USER $USERNAME

# Supply-chain delay: npm, npx and uv only install versions published more
# than 7 days ago. Most malicious releases are found and pulled within days,
# and a freshly registered look-alike name (slopsquatting) is too new to
# install. Set after the build steps so it does not change what the image
# installs. Override one command with --min-release-age 0 (npm) or
# --exclude-newer <date> (uv), for example for an urgent security fix.
# Plain pip is not covered; prefer uv pip.
ENV npm_config_min_release_age=7
ENV UV_EXCLUDE_NEWER="7 days"

WORKDIR /workspaces

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["/bin/bash"]
