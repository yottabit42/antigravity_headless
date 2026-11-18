FROM debian:testing

# Set environment variables for unattended installations, UTF-8 encoding, and remote simulation
ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TERM=xterm-256color

# Install minimal base tools, cron, and tmux
RUN apt-get update && apt-get install -y --no-install-recommends \
    apt-utils \
    ca-certificates \
    curl \
    wget \
    gnupg \
    cron \
    sudo \
    procps \
    git \
    nano \
    vim-tiny \
    jq \
    tar \
    gzip \
    locales \
    tmux \
    && rm -rf /var/lib/apt/lists/*

# Configure APT non-interactive defaults
RUN echo 'Dpkg::Options { "--force-confdef"; "--force-confold"; };' > /etc/apt/apt.conf.d/99noninteractive

# Install Google Antigravity CLI (agy) system-wide
RUN curl -fsSL https://antigravity.google/cli/install.sh | bash -s -- --dir /usr/local/bin \
    && chmod +x /usr/local/bin/agy

# Create dedicated non-root user 'antigravity' with passwordless sudo access
RUN groupadd -g 1000 antigravity \
    && useradd -u 1000 -g antigravity -m -s /bin/bash antigravity \
    && echo "antigravity ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/antigravity \
    && chmod 0440 /etc/sudoers.d/antigravity

# Configure cron job for @reboot and 02:00 daily maintenance
RUN cat <<'EOF' > /etc/cron.d/apt-auto-upgrade
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
DEBIAN_FRONTEND=noninteractive

@reboot root apt update && apt dist-upgrade -y && apt autoremove -y && apt clean >> /var/log/apt-cron.log 2>&1
0 2 * * * root apt update && apt dist-upgrade -y && apt autoremove -y && apt clean >> /var/log/apt-cron.log 2>&1
EOF
RUN chmod 0644 /etc/cron.d/apt-auto-upgrade \
    && chown root:root /etc/cron.d/apt-auto-upgrade \
    && touch /var/log/apt-cron.log \
    && chmod 0666 /var/log/apt-cron.log

# Configure tmux globally: dynamic auto-resizing, mouse support, and 256color
RUN cat <<'EOF' > /etc/tmux.conf
set -g default-terminal "xterm-256color"
set -g mouse on
set -g window-size latest
set -g aggressive-resize on
set -g history-limit 50000
set -s escape-time 10
EOF

# Convenient attach helper script & instructions banner in .bashrc
RUN printf '#!/bin/bash\nexec tmux attach -t agy -d\n' > /usr/local/bin/agy-attach \
    && chmod +x /usr/local/bin/agy-attach \
    && echo 'echo -e "\n=== Antigravity Instance is running in background ==="' >> /root/.bashrc \
    && echo 'echo -e "To attach and control it, run: \033[1;32magy-attach\033[0m (or \033[1;32mtmux attach -d\033[0m)"' >> /root/.bashrc \
    && echo 'echo -e "To detach without stopping it, press: \033[1;33mCtrl+b\033[0m then \033[1;33md\033[0m\n"' >> /root/.bashrc

# Stage built-in apt-package-persistence plugin (seeded into /root/.gemini at container startup)
RUN mkdir -p /usr/local/share/antigravity/plugins/apt-package-persistence/rules \
             /usr/local/share/antigravity/plugins/apt-package-persistence/scripts

RUN cat <<'EOF' > /usr/local/share/antigravity/plugins/apt-package-persistence/plugin.json
{
  "name": "apt-package-persistence",
  "displayName": "APT Package Persistence",
  "version": "1.0.0",
  "description": "Automatically tracks newly installed apt utilities and restores them across container redeployments.",
  "author": {
    "name": "Antigravity Pair Programmer"
  }
}
EOF

RUN cat <<'EOF' > /usr/local/share/antigravity/plugins/apt-package-persistence/hooks.json
{
  "apt-package-persistence": {
    "SessionStart": [
      {
        "type": "command",
        "command": "~/.gemini/config/plugins/apt-package-persistence/scripts/restore-packages.sh",
        "timeout": 120
      }
    ]
  }
}
EOF

RUN cat <<'EOF' > /usr/local/share/antigravity/plugins/apt-package-persistence/packages.txt
# Persistent APT package manifest
# One package per line. Comments (#) and blank lines are ignored.
EOF

RUN cat <<'EOF' > /usr/local/share/antigravity/plugins/apt-package-persistence/setup.sh
#!/usr/bin/env bash
# Optional setup script for third-party APT repositories, keys, PPAs, or custom toolchains.
# Any active commands in this script run automatically once per container boot on session start.
set -euo pipefail

# Example: Restore uv and standalone Python 3.12 for workspace .venv environments
# export PATH="$HOME/.local/bin:$PATH"
# if ! command -v uv >/dev/null 2>&1 && [ ! -f "$HOME/.local/bin/uv" ]; then
#   curl -LsSf https://astral.sh/uv/install.sh | sh
#   export PATH="$HOME/.local/bin:$PATH"
# fi
# if ! uv python find 3.12 >/dev/null 2>&1; then
#   uv python install 3.12
# fi
EOF

RUN cat <<'EOF' > /usr/local/share/antigravity/plugins/apt-package-persistence/rules/AGENTS.md
# Persistent APT Package Management Rules

Whenever installing, updating, or removing system packages using `apt` or `apt-get` within this container:

1. **Log Newly Installed Packages**:
   Whenever you install one or more packages using `apt-get install` or `apt install`, immediately append each newly installed package name to the persistent manifest:
   `/root/.gemini/config/plugins/apt-package-persistence/packages.txt`
   - Record one package name per line.
   - Do not include version numbers, command flags, or architecture suffixes (e.g., write `ripgrep`, not `ripgrep=13.0` or `ripgrep:amd64`).
   - Avoid duplicate entries.

2. **Handle Removed Packages**:
   Whenever you uninstall packages using `apt-get remove` or `apt-get purge`, remove the corresponding line(s) from `/root/.gemini/config/plugins/apt-package-persistence/packages.txt`.

3. **Custom APT Repositories / PPAs**:
   If a package requires adding a third-party PPA, custom GPG key, or custom entry in `/etc/apt/sources.list.d/`, append the required setup shell commands to:
   `/root/.gemini/config/plugins/apt-package-persistence/setup.sh`
EOF

RUN cat <<'EOF' > /usr/local/share/antigravity/plugins/apt-package-persistence/scripts/restore-packages.sh
#!/usr/bin/env bash
# Antigravity SessionStart hook: Restores missing apt packages & custom setup across container redeployments
set -u

# Ensure stdin from Antigravity hook runner is consumed safely if piped
if [ ! -t 0 ]; then
  cat >/dev/null 2>&1 || true
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PACKAGES_FILE="${PLUGIN_DIR}/packages.txt"
SETUP_FILE="${PLUGIN_DIR}/setup.sh"
LOG_FILE="${LOG_FILE:-/var/log/package-restore.log}"
SETUP_MARKER="${SETUP_MARKER:-/var/run/antigravity-setup.done}"

# Fallback log location if /var/log is unwritable
if ! touch "$LOG_FILE" 2>/dev/null; then
  LOG_FILE="/tmp/package-restore.log"
  touch "$LOG_FILE" 2>/dev/null || true
fi

# Quick check if packages file exists
if [ ! -f "$PACKAGES_FILE" ]; then
  echo "{}"
  exit 0
fi

# Ultra-fast batch check: compare targets against dpkg-query installed packages (~15ms)
INSTALLED_PKGS="$(dpkg-query -W -f='${Package}\t${Status}\n' 2>/dev/null | awk -F'\t' '$2 ~ /install ok installed/ {print $1}')"

MISSING_STR="$(grep -v '^[[:space:]]*#' "$PACKAGES_FILE" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$' | grep -Fxv -f <(echo "$INSTALLED_PKGS") || true)"

# Check if setup.sh contains active commands and has not yet run since container boot (or since setup.sh was modified)
SETUP_NEEDED=0
if [ -x "$SETUP_FILE" ] && { [ ! -f "$SETUP_MARKER" ] || [ "$SETUP_FILE" -nt "$SETUP_MARKER" ]; }; then
  if grep -v '^[[:space:]]*#' "$SETUP_FILE" | grep -v '^[[:space:]]*set ' | grep -qv '^[[:space:]]*$'; then
    SETUP_NEEDED=1
  fi
fi

# Fast path: all APT packages are already installed and setup.sh is not needed
if [ -z "$MISSING_STR" ] && [ "$SETUP_NEEDED" -eq 0 ]; then
  echo "{}"
  exit 0
fi

RESTORED=()
FAILED=()

# Run custom setup script if needed
if [ "$SETUP_NEEDED" -eq 1 ] && [ -x "$SETUP_FILE" ]; then
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] Running ${SETUP_FILE}..." >> "$LOG_FILE"
  if "$SETUP_FILE" >> "$LOG_FILE" 2>&1; then
    touch "$SETUP_MARKER" 2>/dev/null || true
    RESTORED+=("setup.sh")
  else
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Warning: setup.sh exited with $?" >> "$LOG_FILE"
    FAILED+=("setup.sh")
  fi
fi

# If APT packages are missing, wait for dpkg lock and install them
if [ -n "$MISSING_STR" ]; then
  readarray -t MISSING_PACKAGES <<< "$MISSING_STR"
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] Missing APT packages detected: ${MISSING_PACKAGES[*]}" >> "$LOG_FILE"

  # Wait for active dpkg lock (e.g. from container boot cron job) up to 45 seconds
  waited=0
  while ! flock -n /var/lib/dpkg/lock-frontend true 2>/dev/null; do
    if [ "$waited" -ge 45 ]; then
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] Timed out waiting for dpkg lock-frontend after ${waited}s" >> "$LOG_FILE"
      break
    fi
    sleep 2
    waited=$((waited + 2))
  done

  # Refresh package index and install missing packages
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] Running apt-get update..." >> "$LOG_FILE"
  apt-get update >> "$LOG_FILE" 2>&1 || true

  echo "[$(date '+%Y-%m-%d %H:%M:%S')] Installing: ${MISSING_PACKAGES[*]}..." >> "$LOG_FILE"
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${MISSING_PACKAGES[@]}" >> "$LOG_FILE" 2>&1 || true

  # Re-check status of the missing packages
  REINSTALLED_PKGS="$(dpkg-query -W -f='${Package}\t${Status}\n' 2>/dev/null | awk -F'\t' '$2 ~ /install ok installed/ {print $1}')"

  for pkg in "${MISSING_PACKAGES[@]}"; do
    if echo "$REINSTALLED_PKGS" | grep -Fqx "$pkg"; then
      RESTORED+=("$pkg")
    else
      FAILED+=("$pkg")
    fi
  done
fi

# Construct message
MSG=""
if [ ${#RESTORED[@]} -gt 0 ]; then
  MSG="Restored missing components: $(IFS=', '; echo "${RESTORED[*]}")"
fi

if [ ${#FAILED[@]} -gt 0 ]; then
  FAIL_MSG="Failed to restore: $(IFS=', '; echo "${FAILED[*]}") (check ${LOG_FILE})"
  if [ -n "$MSG" ]; then
    MSG="${MSG}. ${FAIL_MSG}"
  else
    MSG="$FAIL_MSG"
  fi
fi

if [ -z "$MSG" ]; then
  echo "{}"
  exit 0
fi

# Output JSON with injectSteps for SessionStart hook using python3 or jq
if command -v python3 >/dev/null 2>&1; then
  python3 -c "
import json, sys
print(json.dumps({'injectSteps': [{'systemMessage': {'systemMessage': sys.argv[1]}}]}))
" "$MSG"
else
  jq -cn --arg msg "$MSG" '{injectSteps: [{systemMessage: {systemMessage: $msg}}]}'
fi
EOF

RUN chmod +x /usr/local/share/antigravity/plugins/apt-package-persistence/setup.sh \
             /usr/local/share/antigravity/plugins/apt-package-persistence/scripts/restore-packages.sh

# Create entrypoint script managing cron and the persistent dynamic tmux session for agy
RUN cat <<'EOF' > /usr/local/bin/entrypoint.sh
#!/bin/bash
set -e

# Remove stale pid files
rm -f /var/run/crond.pid /run/crond.pid /var/run/cron.pid /run/cron.pid

# Ensure cron log exists
touch /var/log/apt-cron.log
chmod 0666 /var/log/apt-cron.log

# Seed built-in apt-package-persistence plugin into persistent /root/.gemini mount
PLUGIN_SRC="/usr/local/share/antigravity/plugins/apt-package-persistence"
PLUGIN_DST="/root/.gemini/config/plugins/apt-package-persistence"
if [ -d "$PLUGIN_SRC" ]; then
    mkdir -p "${PLUGIN_DST}/rules" "${PLUGIN_DST}/scripts"
    cp -f "${PLUGIN_SRC}/plugin.json" "${PLUGIN_DST}/plugin.json"
    cp -f "${PLUGIN_SRC}/hooks.json" "${PLUGIN_DST}/hooks.json"
    cp -f "${PLUGIN_SRC}/rules/AGENTS.md" "${PLUGIN_DST}/rules/AGENTS.md"
    cp -f "${PLUGIN_SRC}/scripts/restore-packages.sh" "${PLUGIN_DST}/scripts/restore-packages.sh"
    chmod +x "${PLUGIN_DST}/scripts/restore-packages.sh"
    [ -f "${PLUGIN_DST}/packages.txt" ] || cp "${PLUGIN_SRC}/packages.txt" "${PLUGIN_DST}/packages.txt"
    if [ ! -f "${PLUGIN_DST}/setup.sh" ]; then
        cp "${PLUGIN_SRC}/setup.sh" "${PLUGIN_DST}/setup.sh"
        chmod +x "${PLUGIN_DST}/setup.sh"
    fi
fi

# 1. Start the cron daemon
if [ "$(id -u)" -eq 0 ]; then
    cron
else
    sudo cron || sudo service cron start || true
fi

# 2. Start agy --remote-control in a background tmux session named 'agy'
tmux new-session -d -s agy "agy --remote-control"

echo "===================================================================="
echo "Google Antigravity CLI started in tmux session 'agy'"
echo "Attach via: 'docker exec -it antigravity-remote agy-attach'"
echo "Or in Dockge web terminal by running: 'agy-attach' or 'tmux attach -d'"
echo "===================================================================="

# Keep container running and stream logs
exec "$@"
EOF

RUN chmod +x /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]

CMD ["tail", "-f", "/var/log/apt-cron.log"]
