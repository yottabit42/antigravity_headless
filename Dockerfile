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

# Configure cron job for @reboot and 02:00 daily maintenance (upgrades + persistent package restoration)
RUN cat <<'EOF' > /etc/cron.d/apt-auto-upgrade
SHELL=/bin/bash
HOME=/root
PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
DEBIAN_FRONTEND=noninteractive

@reboot root /usr/local/bin/apt-maintenance.sh >> /var/log/apt-cron.log 2>&1
0 2 * * * root /usr/local/bin/apt-maintenance.sh >> /var/log/apt-cron.log 2>&1
EOF
RUN chmod 0644 /etc/cron.d/apt-auto-upgrade \
    && chown root:root /etc/cron.d/apt-auto-upgrade \
    && touch /var/log/apt-cron.log \
    && chmod 0666 /var/log/apt-cron.log

# Create unified APT maintenance and persistent package restoration script
RUN cat <<'EOF' > /usr/local/bin/apt-maintenance.sh
#!/usr/bin/env bash
# Unified APT maintenance and persistent package/toolchain restoration script.
# Invoked automatically by /etc/cron.d/apt-auto-upgrade on @reboot and daily at 02:00.
set -u

export DEBIAN_FRONTEND=noninteractive
export HOME="${HOME:-/root}"
export PATH="${PATH:+${PATH}:}/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin:${HOME}/.local/bin"

PLUGIN_DIR="${PLUGIN_DIR:-/root/.gemini/config/plugins/apt-package-persistence}"
PACKAGES_FILE="${PLUGIN_DIR}/packages.txt"
SETUP_FILE="${PLUGIN_DIR}/setup.sh"
MAINT_LOCK="${MAINT_LOCK:-/var/run/apt-maintenance.lock}"
DPKG_LOCK="${DPKG_LOCK:-/var/lib/dpkg/lock-frontend}"
SETUP_MARKER="${SETUP_MARKER:-/var/run/antigravity-setup.done}"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [apt-maintenance] $*"
}

# Prevent overlapping maintenance runs (e.g. @reboot near 02:00)
exec 9>"$MAINT_LOCK"
if ! flock -n 9; then
  log "Another maintenance run is already in progress; skipping."
  exit 0
fi

# Wait for any active manual dpkg/apt operation to finish (up to 60s)
if [ -e "$DPKG_LOCK" ]; then
  waited=0
  while ! flock -n "$DPKG_LOCK" true 2>/dev/null; do
    if [ "$waited" -ge 60 ]; then
      log "Warning: timed out waiting for ${DPKG_LOCK} after ${waited}s; proceeding anyway."
      break
    fi
    sleep 2
    waited=$((waited + 2))
  done
fi

log "Starting APT maintenance & package persistence check..."

# 1. Run custom setup.sh once per container boot (or whenever modified) BEFORE apt-get update
#    so any third-party APT repositories/keys are picked up in the same update pass.
if [ -x "$SETUP_FILE" ] && { [ ! -f "$SETUP_MARKER" ] || [ "$SETUP_FILE" -nt "$SETUP_MARKER" ]; }; then
  if grep -v '^[[:space:]]*#' "$SETUP_FILE" | grep -v '^[[:space:]]*set ' | grep -qv '^[[:space:]]*$'; then
    log "Running ${SETUP_FILE}..."
    if "$SETUP_FILE"; then
      touch "$SETUP_MARKER" 2>/dev/null || true
      log "Completed ${SETUP_FILE}."
    else
      log "Warning: ${SETUP_FILE} exited with status $?"
    fi
  fi
fi

# 2. Refresh package lists and apply system upgrades
log "Running apt-get update && apt-get dist-upgrade -y..."
apt-get update || log "Warning: apt-get update exited with status $?"
apt-get dist-upgrade -y || log "Warning: apt-get dist-upgrade exited with status $?"

# 3. Reconcile persistent packages from packages.txt
if [ -f "$PACKAGES_FILE" ]; then
  INSTALLED_PKGS="$(dpkg-query -W -f='${Package}\t${Status}\n' 2>/dev/null | awk -F'\t' '$2 ~ /install ok installed/ {print $1}')"
  MISSING_STR="$(grep -v '^[[:space:]]*#' "$PACKAGES_FILE" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$' | grep -Fxv -f <(echo "$INSTALLED_PKGS") || true)"

  if [ -n "$MISSING_STR" ]; then
    readarray -t MISSING_PACKAGES <<< "$MISSING_STR"
    log "Restoring missing persistent packages: ${MISSING_PACKAGES[*]}"
    if ! apt-get install -y --no-install-recommends "${MISSING_PACKAGES[@]}"; then
      log "Batch install encountered an error; falling back to individual package installs..."
      for pkg in "${MISSING_PACKAGES[@]}"; do
        if ! apt-get install -y --no-install-recommends "$pkg"; then
          log "Warning: failed to install package '${pkg}'"
        fi
      done
    fi
  else
    log "All persistent packages are already installed."
  fi
fi

# 4. Clean up unused packages and apt cache after restoration
log "Running apt-get autoremove -y && apt-get clean..."
apt-get autoremove -y || true
apt-get clean || true

log "APT maintenance complete."
EOF
RUN chmod +x /usr/local/bin/apt-maintenance.sh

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
RUN mkdir -p /usr/local/share/antigravity/plugins/apt-package-persistence/rules

RUN cat <<'EOF' > /usr/local/share/antigravity/plugins/apt-package-persistence/plugin.json
{
  "name": "apt-package-persistence",
  "displayName": "APT Package Persistence",
  "version": "2.0.0",
  "description": "Tracks newly installed apt utilities in packages.txt and custom setup in setup.sh for automatic restoration on container boot via cron.",
  "author": {
    "name": "Antigravity Pair Programmer"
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
# Any active commands in this script run automatically once per container boot via /usr/local/bin/apt-maintenance.sh.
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

RUN chmod +x /usr/local/share/antigravity/plugins/apt-package-persistence/setup.sh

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
    mkdir -p "${PLUGIN_DST}/rules"
    cp -f "${PLUGIN_SRC}/plugin.json" "${PLUGIN_DST}/plugin.json"
    cp -f "${PLUGIN_SRC}/rules/AGENTS.md" "${PLUGIN_DST}/rules/AGENTS.md"
    # Clean up legacy agy hook files from v1.x deployments (restoration now runs via cron)
    rm -f "${PLUGIN_DST}/hooks.json" "${PLUGIN_DST}/scripts/restore-packages.sh"
    rmdir "${PLUGIN_DST}/scripts" 2>/dev/null || true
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
