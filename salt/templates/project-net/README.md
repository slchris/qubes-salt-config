# project-net

Per-project WireGuard gateway (fail-closed) for Qubes OS.

## Table of Contents

*   [Description](#description)
*   [Installation](#installation)
*   [Supplying the WireGuard config](#supplying-the-wireguard-config)
*   [Usage](#usage)
*   [Verification](#verification)
*   [Multiple project networks](#multiple-project-networks)
*   [Notes and limitations](#notes-and-limitations)

## Description

Creates `sys-project-net`, a dedicated ProxyVM that carries one project's
traffic through a WireGuard tunnel. Any provider or peer that emits a
standard wg-quick conf works — Mullvad, a self-hosted peer, a company VPN.

Unlike [templates/vpn](../vpn/) (generic, fail-open, iptables/Fedora), this
unit is Debian + nftables and **fail-closed**:

*   Downstream qubes' traffic is only ever forwarded into `wg0`. If the
    tunnel is down (or no config is present yet), traffic is dropped — it
    never falls back to the clearnet path through sys-firewall.
*   The gateway's own clearnet egress is restricted to the WireGuard
    handshake (the `Endpoint` ip:port parsed from `wg0.conf`).
*   **All** downstream DNS on port 53 (TCP/UDP, any destination — the Qubes
    virtual nameservers 10.139.1.1/.2 as well as hardcoded resolvers) is
    DNAT'd to the tunnel resolver from the conf's `DNS=` line (fallback
    `9.9.9.9`, still routed through the tunnel) — no DNS leak to the upstream
    resolvers. For Mullvad, `DNS=` is its own `10.64.0.1`.
*   TCP MSS is clamped to 1000 on forwarded SYNs and on the gateway's own
    input. A post-quantum Client Hello does not fit through `wg0` (mtu 1420).
    `rt mtu` used the 1500-byte vif, so handshakes were dropped in the tunnel.
    1100 already fails on this path. The input clamp is what lets tinyproxy
    (UpdatesProxy) complete TLS.

The firewall lives in a marker-merged `# >>> project-net >>>` block of
`/rw/config/qubes-firewall-user-script` and owns the whole
`inet project-net` nft table (replaced atomically on every boot).
`/rw/config/rc.local` brings the tunnel up afterwards.

Topology:

```
Internet <-> sys-net <-> sys-firewall <-> sys-project-net <-> project qubes
                                          (WireGuard, fail-closed)
```

## Installation

Deploy order matters: **finish this unit (including the wg0.conf) before
starting any qube that uses it as netvm** — until `configure` has run inside
sys-project-net, the fail-closed firewall does not exist yet.

```sh
# 1. Create qubes + install packages + configure
sudo qubesctl top.enable templates.project-net
sudo qubesctl state.apply templates.project-net.create
sudo qubesctl --skip-dom0 --targets=tpl-project-net state.apply templates.project-net.install
sudo qubesctl --skip-dom0 --targets=sys-project-net state.apply templates.project-net.configure
sudo qubesctl top.disable templates.project-net

# 2. Supply the WireGuard config (next section), then restart the gateway
qvm-shutdown --wait sys-project-net && qvm-start sys-project-net
```

## Supplying the WireGuard config

The tunnel credential is a secret and is deliberately not salt-managed.
For Mullvad: download a config from
<https://mullvad.net/en/account/wireguard-config> (pick a hostname-free
config — the default; endpoints are IP literals).

```sh
# From the qube that has the conf:
qvm-copy-to-vm sys-project-net wg0.conf

# Inside sys-project-net:
sudo mv /home/user/QubesIncoming/*/wg0.conf /rw/config/wireguard/wg0.conf
sudo chmod 600 /rw/config/wireguard/wg0.conf
```

`/rw` persists across reboots; do **not** use `/etc/wireguard` — that path is
reset with the root volume on every AppVM boot.

Requirements for the conf:

*   `Endpoint` may be an **IPv4 literal** (`1.2.3.4:51820`) **or a
    hostname** (`myhome.example.net:51820`). A hostname is the right choice for a
    peer on a dynamic residential IP: the self-heal watchdog re-resolves it every
    minute and reconnects when the home IP moves, so a changed address heals
    within a minute instead of needing a qube restart. (A hostname needs DNS to
    resolve before the tunnel exists; the watchdog is allowed a single
    bootstrap resolver for exactly this — see below.)
*   `DNS =` should be set (Mullvad configs always set it). Without it,
    downstream DNS is sent to `9.9.9.9` through the tunnel.

### Self-heal, dynamic IP and fail-closed

The tunnel is not brought up once and forgotten. `project-net-tunnel.timer`
runs `/usr/local/sbin/project-net-tunnel-watchdog` every minute. It:

1.  Lets the **gateway itself** (never downstream qubes) reach one bootstrap
    resolver on udp/tcp 53 — override it with
    `/rw/config/wireguard/bootstrap-dns` (default `1.1.1.1`). This is the only
    clearnet the gateway may use besides the WireGuard handshake; downstream
    `vif*` traffic is still dropped by `base.nft` unless it enters `wg0`.
2.  Resolves the `Endpoint` hostname to an IPv4 and renders
    `/run/project-net/wg0.resolved.conf` with the literal IP and
    `PersistentKeepalive = 25`. Your kept `wg0.conf` is never rewritten, so its
    DDNS name stays authoritative.
3.  Reconnects when `wg0` is down, the newest handshake is older than 180s, or
    the live endpoint differs from the freshly resolved IP.

Every failure mode stays **fail-closed**: if the name cannot resolve or the
handshake cannot be re-established, downstream traffic is dropped — it never
falls back to clearnet.

## Usage

Attach the project's qubes:

```sh
qvm-prefs my-project-qube netvm sys-project-net
```

The [templates/ai](../ai/) unit does this declaratively for the `ai` qube.

## Verification

```sh
# Inside sys-project-net:
sudo wg show                                  # handshake present?
sudo nft list table inet project-net          # kill-switch loaded?
sudo nft list chain inet project-net dnat-dns # vif*:53 -> conf DNS=
sudo nft list chain inet project-net forward | grep maxseg  # MSS clamp
sudo nft list chain inet project-net output-dynamic         # bootstrap-DNS + endpoint exceptions
sudo systemctl list-timers project-net-tunnel.timer         # self-heal armed?
sudo journalctl -t project-net                # watchdog + wg-quick output

# Inside a downstream qube (Mullvad):
curl https://am.i.mullvad.net/connected
# Kill-switch test: in sys-project-net `sudo wg-quick down ...`, then the
# downstream curl must HANG/FAIL — never fall back to your real IP.
```

## Multiple project networks

Every gateway is one key in `cfg.project_nets` (`salt/config.jinja`). The key
becomes the qube name `sys-<key>`; `"project-net"` preserves the original
`sys-project-net`. All gateways share `tpl-project-net` and this unit's
fail-closed firewall states, so there is no directory to copy and no top file
to hand-edit.

```jinja
"project_nets": {
  "project-net": {},
  "bwg-mullvad-lax701": {},
  "bwg-mullvad-nyc": {},
},
```

Each gateway still needs its **own** secret
`/rw/config/wireguard/wg0.conf` (Address, PrivateKey, DNS, Peer). Those values
are never stored in Salt or git. Per-key overrides are optional: `template`,
`label`, `netvm`, `memory`, `maxmem`.

For a BWG-backed Mullvad exit, the other half lives in the homelab repo: add
the Qubes gateway's public key to `buyvm.wireguardIngress.peers`, a fresh
ingress subnet to `extraAddresses`, and a matching `buyvm.mullvadExits.<name>`
with its own `routingTable` / `fallbackTable` pair. Then create the gateway
here, drop in its `wg0.conf`, and attach the project qube:

```sh
qvm-prefs my-project-qube netvm sys-bwg-mullvad-lax701
```

`init.top` and `configure.top` loop over `cfg.project_nets`, so adding a key is
enough for the highstate as well.

## Notes and limitations

*   WireGuard only. For OpenVPN use [templates/vpn](../vpn/) (fail-open!).
*   The fail-closed **base** policy is baked into the template
    (`/etc/project-net/base.nft`, loaded at boot by
    `project-net-fail-closed.service`): even a freshly created,
    never-configured sys-project-net drops downstream traffic instead of
    routing it clearnet. Any qube built from tpl-project-net behaves this
    way — that is the point of this template; don't base ordinary AppVMs
    on it.
*   Downstream qubes should keep the default (allow-all) Qubes firewall.
    A restrictive per-qube policy's "Allow DNS" rule matches the Qubes
    virtual nameservers, but this gateway rewrites downstream :53 to the
    tunnel resolver *before* those rules are evaluated — so with a
    default-deny per-qube policy, add an explicit allow for the conf's
    `DNS=` address (or 9.9.9.9) or DNS goes dark for that qube
    (fail-closed, not a leak).
*   IPv6: downstream v6 is fail-closed too (dropped unless it can go through
    the tunnel); the tunnel itself is used v4-only by this unit.
*   TCP MSS is clamped to the route MTU on forwarded SYNs, so downstream vifs
    advertising MTU 1500 do not blackhole full-size segments into the
    1420-MTU tunnel.
*   `openresolv` is installed because `wg-quick` aborts on confs carrying
    `DNS=` when no `resolvconf` binary exists.
*   `tinyproxy` is installed so a gateway can answer `qubes.UpdatesProxy`.
    The service stays off until `agents.updates-proxy` enables it on
    `cfg.agents.build.netvm`. Restart that gateway after the package lands
    in the template; a running AppVM does not see new template files until
    then. The gateway's output firewall allows only `wg0`, so template apt
    through this proxy uses the tunnel and stops when the tunnel is down.
*   While the tunnel is up, the gateway's own `/etc/resolv.conf` points at
    the tunnel DNS; after `wg-quick down` the gateway itself may lose DNS
    until reboot — downstream qubes are unaffected.

## Qubes Created

| Qube | Type | Description |
|------|------|-------------|
| tpl-project-net | Template | Debian minimal + wireguard-tools/nftables |
| sys-project-net | AppVM | Fail-closed WireGuard gateway (ProxyVM) |

## License

SPDX-License-Identifier: MIT

Copyright 2026 Chris Su
