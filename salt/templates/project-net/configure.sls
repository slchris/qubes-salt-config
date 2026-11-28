{#
SPDX-FileCopyrightText: 2026 Chris Su
SPDX-License-Identifier: MIT

Configure the sys-project-net WireGuard gateway (runs IN the qube, not dom0).

Fail-closed by design. The firewall block is installed and active BEFORE the
tunnel ever comes up (qubes-firewall runs the user script early at boot;
rc.local runs later), and it stays up if the tunnel dies:

  1. downstream (vif*) traffic may ONLY be forwarded into wg0 — never eth0;
  2. the gateway's own clearnet egress is limited to the WireGuard handshake
     (the Endpoint ip:port parsed from wg0.conf) — tunnel down => nothing
     leaks, things just stop working until it is back;
  3. ALL downstream DNS on port 53 (TCP/UDP, any destination — the Qubes
     virtual NS 10.139.1.1/.2 as well as hardcoded resolvers) is DNAT'd to
     the tunnel resolver from wg0.conf's DNS= line (fallback: 9.9.9.9, still
     routed THROUGH the tunnel) so lookups never exit via the upstream
     resolvers — the classic VPN-gateway DNS leak;
  4. NAT: masquerade downstream traffic out wg0.

The WireGuard credential (wg0.conf) is a secret and is NOT salt-managed.
Mullvad or any standard provider/peer works — they all emit plain wg-quick
confs. Supply it once:

    qvm-copy-to-vm sys-project-net wg0.conf
    # inside sys-project-net:
    sudo mv /home/user/QubesIncoming/*/wg0.conf /rw/config/wireguard/wg0.conf
    sudo chmod 600 /rw/config/wireguard/wg0.conf

then restart the qube (or re-apply this state). Use an IP-literal Endpoint
(Mullvad's default): under the kill-switch a hostname endpoint can never
resolve before the tunnel exists, so it is treated as "no endpoint" and gets
no clearnet exception.

Deploy (from dom0):
  sudo qubesctl --skip-dom0 --targets=sys-project-net state.apply templates.project-net.configure
#}

{% if grains['nodename'] != 'dom0' %}

"project-net-wireguard-dir":
  file.directory:
    - name: /rw/config/wireguard
    - user: root
    - group: root
    - mode: '0700'

# Kill-switch + downstream DNS + NAT, marker-merged into the shared
# qubes-firewall-user-script (same convention as mgmt.tailscale/remote-debug:
# we own only our >>> project-net >>> section, other modules keep theirs).
#
# Two-stage load, so bad user input can NEVER produce fail-open:
#
#   1. (re)load the 100% static base table from /etc/project-net/base.nft
#      (shipped by templates.project-net.install; also loaded even earlier at
#      boot by project-net-fail-closed.service). No interpolated values — it
#      cannot fail to parse. It drops vif*-forward except into wg0, drops the
#      gateway's own eth0 egress, and leaves two extension points: the empty
#      `output-dynamic` chain (jumped BEFORE the eth0 drop) and the empty
#      `dnat-dns` nat chain (prerouting -110, i.e. before Qubes' own dnat-dns
#      at dstnat -100).
#   2. append the conf-derived dynamic rules with individual `nft add rule`
#      commands. If parsing/validation rejects a value, or an add fails, the
#      base drops stay intact: the gateway degrades to fully-closed (tunnel
#      cannot handshake, downstream DNS is dropped) — never to clearnet.
#
# Validation is structural, not just charset (a value like 1.2.3:99999 that
# slips into an nft command would make that command fail — harmless for the
# kill-switch, but it must also never silently half-work): IPv4 = exactly
# four octets 0-255, port = 1-65535. Key matching is case-insensitive (GNU
# sed //I) because wireguard-tools itself accepts `endpoint =` / `dns =`.
#
# The `inet` family covers IPv6 with the same chains: v6 downstream traffic
# that cannot go through the (v4) tunnel hits the same fail-closed drop.
"project-net-fw-script":
  file.blockreplace:
    - name: /rw/config/qubes-firewall-user-script
    - marker_start: "# >>> project-net >>>"
    - marker_end: "# <<< project-net <<<"
    - append_if_not_found: True
    - show_changes: True
    - content: |
        # Managed by templates.project-net.configure — do not edit between markers.
        # Fail-closed WireGuard gateway policy; active even with no wg0.conf.
        valid_ip4() {
          case "$1" in *[!0-9.]*|""|.*|*.|*..*) return 1 ;; esac
          _ifs=$IFS; IFS=.; set -- $1; IFS=$_ifs
          [ $# -eq 4 ] || return 1
          for _o in "$1" "$2" "$3" "$4"; do
            [ "$_o" -le 255 ] || return 1
          done
        }
        WG_CONF=/rw/config/wireguard/wg0.conf
        EP_IP=""; EP_PORT=""; DNS_IP=""
        if [ -f "$WG_CONF" ]; then
          ep=$(sed -n 's/^[[:space:]]*Endpoint[[:space:]]*=[[:space:]]*//Ip' "$WG_CONF" | head -n1 | tr -d '[:space:]')
          EP_IP=${ep%:*}
          EP_PORT=${ep##*:}
          DNS_IP=$(sed -n 's/^[[:space:]]*DNS[[:space:]]*=[[:space:]]*//Ip' "$WG_CONF" | head -n1 | cut -d, -f1 | tr -d '[:space:]')
        fi
        # Only a valid IPv4-literal ip:port endpoint gets the pre-tunnel eth0
        # exception; hostname / IPv6 / malformed => no exception (stays closed).
        valid_ip4 "$EP_IP" || EP_IP=""
        case "$EP_PORT" in *[!0-9]*|"") EP_IP="" ;; esac
        [ -n "$EP_IP" ] && { [ "$EP_PORT" -ge 1 ] && [ "$EP_PORT" -le 65535 ] || EP_IP=""; }
        # Downstream DNS target must be a valid IPv4 literal; if the conf sets
        # none (or a v6/hostname value), fall back to a public resolver routed
        # THROUGH wg0 — never the upstream Qubes resolvers (that leaks every
        # lookup to the clearnet).
        valid_ip4 "$DNS_IP" || DNS_IP=9.9.9.9
        # Stage 1: static fail-closed base (atomic replace; cannot fail on input).
        nft -f /etc/project-net/base.nft || logger -t project-net "FAILED to load base ruleset"
        # Stage 2: conf-derived dynamic rules; failures degrade to fully-closed.
        if [ -n "$EP_IP" ]; then
          nft add rule inet project-net output-dynamic oifname "eth0" ip daddr $EP_IP udp dport $EP_PORT counter accept \
            || logger -t project-net "FAILED to add endpoint exception $EP_IP:$EP_PORT"
        else
          logger -t project-net "no valid IPv4 Endpoint in wg0.conf - gateway fully closed"
        fi
        nft add rule inet project-net dnat-dns iifname "vif*" meta nfproto ipv4 udp dport 53 counter dnat ip to $DNS_IP \
          || logger -t project-net "FAILED to add udp DNS dnat to $DNS_IP"
        nft add rule inet project-net dnat-dns iifname "vif*" meta nfproto ipv4 tcp dport 53 counter dnat ip to $DNS_IP \
          || logger -t project-net "FAILED to add tcp DNS dnat to $DNS_IP"

"project-net-fw-shebang":
  cmd.run:
    - name: |
        f=/rw/config/qubes-firewall-user-script
        head -n1 "$f" | grep -q '^#!' || sed -i '1i #!/bin/sh' "$f"
        chmod 0755 "$f"
    - runas: root
    - require:
      - file: "project-net-fw-script"

# Install the kill-switch NOW (this run), before any tunnel/downstream
# exists — then VERIFY it actually loaded. The script itself swallows nft
# failures (`|| logger`) so an unattended boot never aborts other modules'
# blocks; the salt apply is where a failure must surface loudly.
"project-net-fw-apply-now":
  cmd.run:
    - name: |
        /rw/config/qubes-firewall-user-script
        nft list table inet project-net > /dev/null
        nft list chain inet project-net forward | grep -q 'iifname "vif\*" counter'
    - runas: root
    - require:
      - cmd: "project-net-fw-shebang"
      - file: "project-net-wireguard-dir"

# --- Self-heal tunnel: resolve DDNS, render, (re)connect, keepalive --------
# The home peer is on a dynamic residential IP, so wg0.conf carries a DDNS
# Endpoint hostname. The watchdog re-resolves it every minute, renders a copy
# with a literal IP, and (re)connects whenever wg0 is down, the handshake is
# stale, or the home IP moved. The fail-closed base ruleset means the only
# outcomes are "tunnel up" or "fully closed" — never clearnet leak.
#
# Everything here lives on /rw (persistent), not the volatile root volume:
# this is an AppVM, so /usr/local and /etc/systemd/system reset on every boot.
# rc.local installs the unit from /rw into /etc/systemd/system and enables the
# timer at boot, the same pattern the old single-shot tunnel used.
"project-net-rw-dir":
  file.directory:
    - name: /rw/config/project-net/units
    - makedirs: True
    - user: root
    - group: root
    - mode: '0755'
    - dir_mode: '0755'

"project-net-watchdog-script":
  file.managed:
    - name: /rw/config/project-net/tunnel-watchdog
    - source: salt://templates/project-net/files/project-net-tunnel-watchdog
    - user: root
    - group: root
    - mode: '0755'
    - require:
      - file: "project-net-rw-dir"

# The service + timer are kept on /rw and copied into /etc/systemd/system at
# boot by rc.local (the volatile /etc must be repopulated each boot).
"project-net-tunnel-service":
  file.managed:
    - name: /rw/config/project-net/units/project-net-tunnel.service
    - user: root
    - group: root
    - mode: '0644'
    - contents: |
        # SPDX-License-Identifier: MIT — managed by templates.project-net.configure
        [Unit]
        Description=project-net WireGuard self-heal (resolve DDNS, connect, keepalive)
        # The fail-closed base ships in the template and is loaded by
        # project-net-fail-closed.service; start only after it so we never
        # open the bootstrap-DNS exception ahead of the base drop.
        After=project-net-fail-closed.service network-pre.target
        Wants=project-net-fail-closed.service
        Wants=network.target
        After=network.target

        [Service]
        Type=oneshot
        ExecStart=/rw/config/project-net/tunnel-watchdog
    - require:
      - file: "project-net-rw-dir"
      - file: "project-net-watchdog-script"

"project-net-tunnel-timer":
  file.managed:
    - name: /rw/config/project-net/units/project-net-tunnel.timer
    - user: root
    - group: root
    - mode: '0644'
    - contents: |
        # SPDX-License-Identifier: MIT — managed by templates.project-net.configure
        [Unit]
        Description=project-net tunnel self-heal every minute

        [Timer]
        OnBootSec=20s
        OnUnitActiveSec=60s
        AccuracySec=5s
        Unit=project-net-tunnel.service

        [Install]
        WantedBy=timers.target
    - require:
      - file: "project-net-tunnel-service"

# rc.local installs the units from /rw on every boot and arms the timer. This
# replaces the old single-shot `wg-quick up`: the watchdog owns bring-up now.
"project-net-rc-local-install":
  file.blockreplace:
    - name: /rw/config/rc.local
    - marker_start: "# >>> project-net >>>"
    - marker_end: "# <<< project-net <<<"
    - append_if_not_found: True
    - show_changes: True
    - content: |
        # Managed by templates.project-net.configure — do not edit between markers.
        # Persist the self-heal unit across the volatile root volume, then arm it.
        if [ -x /rw/config/project-net/tunnel-watchdog ]; then
          install -m 0644 /rw/config/project-net/units/project-net-tunnel.service \
            /etc/systemd/system/project-net-tunnel.service
          install -m 0644 /rw/config/project-net/units/project-net-tunnel.timer \
            /etc/systemd/system/project-net-tunnel.timer
          systemctl daemon-reload
          systemctl enable --now project-net-tunnel.timer
        fi
        # Run once immediately so the tunnel is up as early as possible.
        /rw/config/project-net/tunnel-watchdog 2>&1 | logger -t project-net
    - require:
      - file: "project-net-watchdog-script"
      - file: "project-net-tunnel-service"
      - file: "project-net-tunnel-timer"

"project-net-rc-shebang":
  cmd.run:
    - name: |
        f=/rw/config/rc.local
        head -n1 "$f" | grep -q '^#!' || sed -i '1i #!/bin/sh' "$f"
        chmod 0755 "$f"
    - runas: root
    - require:
      - file: "project-net-rc-local-install"

# Load the unit NOW (this apply), same as rc.local would at boot.
"project-net-tunnel-enable":
  cmd.run:
    - name: |
        install -m 0644 /rw/config/project-net/units/project-net-tunnel.service /etc/systemd/system/project-net-tunnel.service
        install -m 0644 /rw/config/project-net/units/project-net-tunnel.timer /etc/systemd/system/project-net-tunnel.timer
        systemctl daemon-reload
        systemctl enable --now project-net-tunnel.timer
    - runas: root
    - require:
      - file: "project-net-tunnel-service"
      - file: "project-net-tunnel-timer"

# Run it NOW if the conf is already in place (first deploy drops the conf
# after this state — the timer picks it up on the next minute). No `|| true`:
# a broken conf must surface, the kill-switch keeps it safe meanwhile.
"project-net-wg-up-now":
  cmd.run:
    - name: /rw/config/project-net/tunnel-watchdog
    - runas: root
    - onlyif: test -f /rw/config/wireguard/wg0.conf
    - require:
      - cmd: "project-net-fw-apply-now"
      - file: "project-net-watchdog-script"

# base.nft reloads empty output-dynamic (bootstrap-DNS + endpoint exceptions),
# so re-run the watchdog whenever qubes-firewall reloads our kill-switch.
"project-net-fw-reassert":
  file.blockreplace:
    - name: /rw/config/qubes-firewall-user-script
    - marker_start: "# >>> project-net-reassert >>>"
    - marker_end: "# <<< project-net-reassert <<<"
    - append_if_not_found: True
    - content: |
        # Managed by templates.project-net.configure — do not edit between markers.
        # base.nft (loaded just above) empties output-dynamic; the watchdog
        # re-adds the bootstrap-DNS and endpoint exceptions and reconnects.
        if [ -x /rw/config/project-net/tunnel-watchdog ]; then
          /rw/config/project-net/tunnel-watchdog 2>&1 | logger -t project-net
        fi
    - require:
      - file: "project-net-watchdog-script"
      - cmd: "project-net-fw-apply-now"

{% endif %}
