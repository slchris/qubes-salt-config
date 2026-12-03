#!/bin/bash
# SPDX-FileCopyrightText: 2026 Chris Su
# SPDX-License-Identifier: MIT
#
# Install an agent bundle inside tpl-agents (or any Debian template).
#
# The bundle is already extracted at /opt/agents-bundle by agents.deliver.
# Argument 1 is the bundle sha256; when present and /tmp/agents-bundle.tar.gz
# still exists, the archive is verified before anything is installed.
#
# Version policy:
#   - npm agents are versioned directories under /opt/agents-bundle/agents/;
#     old versions are left in place, and /usr/bin/<bin> points at the
#     version selected by the bundle.
#   - .deb agents and GUI applications are installed system-wide with dpkg;
#     the pinned .debs stay in the bundle for rollback. `apt-get -f install`
#     resolves their library dependencies in the template.
#   - self-update is disabled in the template. Updates come from a new bundle
#     applied by agents.deliver, then an AppVM restart.

set -eu

BUNDLE=/opt/agents-bundle
EXPECTED_SHA="${1:-}"

[ -d "$BUNDLE" ] || { echo "missing $BUNDLE" >&2; exit 1; }
[ -f "$BUNDLE/install.sh" ] || { echo "missing $BUNDLE/install.sh" >&2; exit 1; }

if [ -n "$EXPECTED_SHA" ] && [ -f /var/tmp/agents-bundle.tar.gz ]; then
    printf '%s  %s\n' "$EXPECTED_SHA" /var/tmp/agents-bundle.tar.gz | sha256sum -c -
    rm -f /var/tmp/agents-bundle.tar.gz
fi

echo "==> installing pinned .deb packages"
if compgen -G "${BUNDLE}/debs/*.deb" >/dev/null; then
    for deb in "${BUNDLE}"/debs/*.deb; do
        echo "    dpkg -i $(basename "$deb")"
        # Missing library dependencies leave the package unpacked but not
        # configured; apt-get -f below installs them and finishes the job.
        dpkg -i "$deb" || true
    done
    echo "==> resolving .deb dependencies"
    DEBIAN_FRONTEND=noninteractive apt-get -f install -y
else
    echo "    (no .debs in this bundle)"
fi

# Launchers live in /usr/bin, NOT /usr/local/bin: a Qubes AppVM mounts its
# private volume over /usr/local, so anything a template puts in /usr/local/bin
# is invisible once the AppVM boots (same reason tools.sls installs sops to
# /usr/bin). /usr/bin is part of the template root, is inherited by every
# AppVM, and is always on PATH.
echo "==> installing npm agent launchers"
if compgen -G "${BUNDLE}/wrappers/*" >/dev/null; then
    for wrapper in "${BUNDLE}"/wrappers/*; do
        install -m 0755 "$wrapper" "/usr/bin/$(basename "$wrapper")"
    done
else
    echo "    (no npm agents in this bundle)"
fi

# Claude Code reads managed settings from this path. DISABLE_UPDATES blocks
# both the background updater and `claude update` / `claude install`: the
# binary is owned by the template, and an AppVM must not grow a shadow copy
# under ~/.local that survives template updates.
#
# The stream timeouts match Mac-side defaults for a remote magpie. Claude Code
# gives a non-first-party provider only 300s of byte silence before it aborts
# the reply ("stream idle: no bytes"), and a long effort:max turn through a
# WireGuard exit can go quiet for longer than that. 900s idle / 30min API
# keeps a slow reply alive without letting a dead one hang forever.
echo "==> writing Claude Code managed settings"
install -d -m 0755 /etc/claude-code
cat > /etc/claude-code/managed-settings.json <<'JSON'
{
  "env": {
    "DISABLE_UPDATES": "1",
    "CLAUDE_STREAM_IDLE_TIMEOUT_MS": "900000",
    "CLAUDE_BYTE_STREAM_IDLE_TIMEOUT_MS": "900000",
    "API_TIMEOUT_MS": "1800000"
  }
}
JSON
chmod 0644 /etc/claude-code/managed-settings.json

# PATH for the bundled Node, and the one agent that has an auto-update default
# we must neutralize at the environment level.
echo "==> writing agent environment"
install -d -m 0755 /etc/profile.d /etc/environment.d
cat > /etc/profile.d/agents.sh <<'SH'
# Managed by qubes-salt-config agents.template
export PATH="/opt/agents-bundle/node/current/bin:$PATH"
export OPENCODE_DISABLE_AUTOUPDATE=true
SH
chmod 0644 /etc/profile.d/agents.sh
cat > /etc/environment.d/90-agents.conf <<'CONF'
OPENCODE_DISABLE_AUTOUPDATE=true
CONF
chmod 0644 /etc/environment.d/90-agents.conf

if [ -n "$EXPECTED_SHA" ]; then
    printf '%s\n' "$EXPECTED_SHA" > "${BUNDLE}/.bundle-sha256"
fi

echo "==> installed:"
printf '    '
command -v claude >/dev/null 2>&1 && printf 'claude '
command -v opencode >/dev/null 2>&1 && printf 'opencode '
command -v pi >/dev/null 2>&1 && printf 'pi '
command -v google-chrome >/dev/null 2>&1 && printf 'google-chrome '
command -v claude-desktop >/dev/null 2>&1 && printf 'claude-desktop '
echo
echo "done"
