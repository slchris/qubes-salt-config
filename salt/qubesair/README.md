<!--
SPDX-FileCopyrightText: 2026 Chris Su
SPDX-License-Identifier: MIT
-->

# qubesair — the Qubes Air console template and AppVM

Builds a **dedicated template** and the **console AppVM** on it:

```mermaid
flowchart LR
    Base[Debian minimal template] --> Template[tpl-qubesair]
    Template --> Console[qubesair-console]
    Console --> Firewall[sys-firewall]
    Firewall --> Net[sys-net]
    Console --> State[Encrypted credentials and SQLite state]
```

The console is a self-contained Go binary: it drives provider APIs with Go's own
HTTP/TLS stack and scoped provider SSH operations (no Terraform or provider
registry dependency).

## Why not just reuse `mgmt-jump`

`mgmt-jump` accepts **inbound SSH** (`cfg.remote_debug`, port-forwarded from the
LAN). A qube that anyone on the LAN can knock on must not also hold the PVE API
credentials, the agent CA private key, and the provider credentials that together
can rebuild the entire remote fleet. Those two roles get two qubes.

That is a design constraint, not a preference, and it is enforced in three
places: no `openssh-server` in the template, no `custom-input` accept rule
anywhere in this module (unlike `mgmt.tailscale` and `mgmt.remote-debug`), and
the console binding loopback by default. Adding any one of them back re-creates
exactly the problem this module exists to avoid.

## Layout

| File | Runs in | Does |
|---|---|---|
| `clone.sls` | dom0 | clones `cfg.qubesair.template_source` → `cfg.qubesair.template` |
| `install.sls` | `tpl-qubesair` | the console's runtime packages |
| `create.sls` | dom0 | template prefs, the AppVM, private-volume size |
| `configure.sls` | `qubesair-console` | split-horizon DNS (qube networking) |
| `console.sls` | `qubesair-console` | the console **service** — binary, unit, env, data layout (owned separately) |
| `backup.sls` | `qubesair-console` | the database backup — binary, service, timer, one run per boot |
| `backup-mount.sls` | template + Console | persistent SSHFS package and optional confined off-host archive mount |
| `artifact-fetch.sls` | Console + Relay | root-owned helper and directories for bounded, digest-verified HTTPS staging |
| `artifact-prefetch.sls` | Console + Relay | prepare only each target's enabled artifacts before a Salt preview |

HTTPS artifacts use [bounded downloads](../../docs/qubesair-bounded-downloads.md).
Prepare their verified cache before `test=True`; normal applies also stage an
empty cache before replacing active files.

`configure.sls` and `console.sls` are deliberately disjoint: different state-ID
prefixes, different files, different `rc.local` marker blocks, and **no shared
directory**. Two `file.directory` states on one path with different modes flip it
back and forth on every apply, so this state keeps its only directory at
`/rw/config/qubesair-net/` and leaves the console's data layout entirely to
`console.sls`.

All settings come from `cfg.qubesair` in `salt/config.jinja`. Every key is read
through `.get()` with a default, so optional ones — `dns_domains`,
`service_user`, `net_dir` — can be added later without touching these states.

## Deploy

Order matters across qubes. `install` must land on the template **before**
`create` builds the AppVM from it, and `configure` needs a running qube.

```bash
# 0. prerequisites: cfg.qubesair.enabled = True, and — because
#    cfg.qubesair.netvm defaults to sys-tailscale — mgmt.tailscale already
#    deployed. Set netvm to sys-firewall to skip that.
sudo qubesctl top.enable qubesair.clone  && sudo qubesctl state.apply qubesair.clone
sudo qubesctl top.disable qubesair.clone

sudo qubesctl --skip-dom0 --targets=tpl-qubesair state.apply qubesair.install

sudo qubesctl top.enable qubesair.create && sudo qubesctl state.apply qubesair.create
sudo qubesctl top.disable qubesair.create

qvm-start qubesair-console
sudo qubesctl --skip-dom0 --targets=qubesair-console state.apply qubesair.configure

# 5. Install the console binary and its service. Without this step the qube
#    exists, resolves internal names and has the provider packages — and runs no
#    console. Every step above reports success either way, so the omission is
#    invisible.
sudo qubesctl --skip-dom0 --targets=qubesair-console state.apply qubesair.console
```

### Check the Proxmox host allowlist before upgrading the console

After qubes-air's host-allowlist change (#3), the console only sends Proxmox
credentials to hosts listed in `QUBES_AIR_PROXMOX_ALLOWED_HOSTS` (comma
separated, hostnames/IPs/CIDRs with no scheme, port or path). An empty list
refuses every Proxmox host.

`qubesair.console` writes this variable from the hostname in
`cfg.qubesair.pve_endpoint` plus any entries in
`cfg.qubesair.proxmox_allowed_hosts`, deduplicated in order. If a zone targets
a host that is not the `pve_endpoint` hostname — a node address, another
cluster, or a subnet — add it to `proxmox_allowed_hosts` **before** upgrading
the console. Review the resulting allowlist first:

```sh
# in qubesair-console, after applying qubesair.console
grep QUBES_AIR_PROXMOX_ALLOWED_HOSTS /rw/config/qubesair/console.env
```

Invalid entries (whitespace, newlines, commas, schemes, ports or paths) fail
the state without changes. If both `pve_endpoint` and `proxmox_allowed_hosts`
provide no host and `orchestrator_enabled` is True, the state emits a
notification warning that existing Proxmox zones will not connect after the
console upgrade, because the allowlist is empty.

### Backups (optional, but a console whose database exists once is a console you can lose)

`qubesair.backup` deploys the snapshot/encrypt/prune job for the console
database. It is **off until you finish three steps**, and it says so rather than
rendering a timer that backs nothing up:

1. **Mount the off-host medium** somewhere and put it in `cfg.qubesair.backup.offhost_dir`.
   The unit declares `RequiresMountsFor` and checks the exact mountpoint before
   creating an archive, so an unmounted medium fails the backup instead of leaving the only copy on the disk the backup exists to
   survive. Whether that is LUKS, `qvm-block`, or a network mount is your call —
   this state does not guess.
2. **Build and pin the binary.** `qubes-air-backup` is built from the qubes-air
   Go source and is included in Qubes Air release artifacts. Verify its release
   digest, or build on a matching native Linux toolchain:

   ```bash
   cd console/backend
   CGO_ENABLED=1 GOOS=linux GOARCH=amd64 \
     go build -trimpath -ldflags="-s -w" -o qubes-air-backup ./cmd/qubes-air-backup
   cp qubes-air-backup <this repo>/salt/qubesair/files/
   shasum -a 256 <this repo>/salt/qubesair/files/qubes-air-backup
   ```

   Put the digest in `cfg.qubesair.backup.binary_sha256`; the state hard-fails
   without it, for the same reason the console binary is pinned.
3. **Create the passphrase once, inside the console qube** — and keep a separate protected recovery copy. Store the archive passphrase and
   original keyring separately from the archives; neither is recoverable from them:

   ```bash
   # in qubesair-console
   printf 'QUBES_AIR_BACKUP_PASSPHRASE=%s\n' "$(head -c 32 /dev/urandom | base64)" \
     > /rw/config/qubesair/backup.env && chmod 0600 /rw/config/qubesair/backup.env
   ```

   The state enforces that file's mode and owner and refuses to run while it is
   missing or empty, but it never writes it: a state that owned the passphrase
   would replace the key on some future apply and orphan every archive written
   before it.

Then set `cfg.qubesair.backup.enabled: True` and apply:

```bash
sudo qubesctl --skip-dom0 --targets=qubesair-console state.apply qubesair.backup

# verify, in the qube — run it now rather than the night you need it
systemctl list-timers qubes-air-backup.timer
systemctl start qubes-air-backup.service
journalctl -u qubes-air-backup -n 50
ls -lt /secure/offhost/*.qab | head
```

Two things worth knowing before trusting it:

- **The timer alone would not be enough.** It cannot fire while this AppVM is
  down, and `Persistent=true` does not rescue that here: its missed-run stamp
  lives under `/var/lib/systemd/timers/`, on the root volume this AppVM discards
  on every shutdown. So the state also runs one backup per boot
  (`cfg.qubesair.backup.run_at_boot`). Set that False only if this qube really
  does run at the scheduled time.
- **Copy archives back in with `cp -p`.** `prune` orders by mtime, so copies that
  lose their timestamp look like the newest archives and push the real newest one
  out of the keep window.

## Opening the console

The console serves its UI and its API on **loopback inside its own qube**, and
there is **no browser in that qube** — the package list in `install.sls` is short
on purpose, because this is the qube holding the PVE token and the fleet CA.
Installing a browser here to "just look at the page" would undo the reason the
qube exists.

A browser in another qube reaches it over **qrexec**, not over the network:

```sh
# In slchris_homelab (or any qube listed in cfg.qubesair.ui_clients):
qvm-connect-tcp 8080:qubesair-console:8080
```

Leave that running and open <http://127.0.0.1:8080/> in that qube's browser.
Nothing is exposed on the network, no port is opened on the console qube, and
dom0 authorises the channel per source qube via
`/etc/qubes/policy.d/30-qubesair-console.policy` (written by `qubesair.create`
from `cfg.qubesair.ui_clients`).

To allow another qube, add it to `ui_clients` and re-apply `qubesair.create` —
not `@anyvm`. Every qube that can reach this port can drive the whole fleet once
a token is pasted in on the other end.

### First load: sign in

The page shows the sign-in form, and protected `/api/v1` calls return **401**
until the session is established. That is not a fault: `qubesair.console` generates a token on first
apply and it is never transmitted anywhere.

```sh
# In dom0 — the file is mode 0600 inside the qube:
qvm-run --pass-io -u root qubesair-console \
    'grep QUBES_AIR_API_TOKEN /rw/config/qubesair/secrets.env'
```

Use the value in the sign-in form. The server issues an HttpOnly session cookie;
the frontend does not persist the token in localStorage. CLI clients may continue
to authenticate with a Bearer token.

The token is deliberately not injected into the page at build or deploy time:
anything that put it where the frontend could read it automatically would also
hand it to anyone who can open the page.

### If the page does not load

| Symptom | Cause |
|---|---|
| `qvm-connect-tcp` exits with "Request refused" | the calling qube is not in `ui_clients`, or `qubesair.create` has not been re-applied since it was added |
| Connection refused on 127.0.0.1:8080 | the console is not running in its qube — check `systemctl status qubes-air-console` there |
| Page loads, everything shows an error | no API token set yet, or the wrong one — see above |
| Blank page, 404 on `/` | the frontend was not delivered: `console_web_source` / `console_web_sha256` are unset, so the console is serving its API only |

## Provisioning needs SSH to the PVE nodes

Not optional, and not obvious: uploading a qube's cloud-init snippet writes
`/var/lib/vz/snippets/` **on the node over SSH**. The PVE API has no endpoint
for it. That snippet carries the per-qube agent identity, so a cluster reachable
only on 443 cannot be provisioned at all — a provision gets as far as cloning
the VM and then fails, leaving a half-built qube behind. (The alternative is
shared-storage identity delivery, where the console writes the snippet to a
datastore the nodes already read.)

The key is generated **in the console qube** and never leaves it. `qubesair.console`
creates the directory but deliberately does not create the key: a re-apply that
replaced a key whose public half is installed on the cluster would break
provisioning at the next job, with an authentication error naming the node
rather than salt.

```sh
# Once, in the console qube (as the service user):
ssh-keygen -t ed25519 -N '' -C qubesair-console-to-pve \
    -f /rw/config/qubesair/ssh/pve_ed25519
cat /rw/config/qubesair/ssh/pve_ed25519.pub
```

Install that public key as `root` on the PVE nodes. On a **clustered** PVE,
`/root/.ssh/authorized_keys` is shared through `/etc/pve`, so adding it on one
node covers all of them — verify rather than assume, since that is a property of
the cluster and not of this formula:

```sh
# On one node:
echo 'ssh-ed25519 AAAA... qubesair-console-to-pve' >> /root/.ssh/authorized_keys

# From the console qube, against a node the scheduler might actually pick:
ssh -i /rw/config/qubesair/ssh/pve_ed25519 root@<node-ip> hostname
```

The console reads the key at job time, so it never lands in any generated config
or record. Rotating it needs no restart.

## DNS

The console must resolve `pve.infra.plz.ac`. Qubes' default forwarders
(`10.139.1.1/.2`) do not; the internal resolver `10.31.0.252` does. Pointing
`pve_endpoint` at `10.31.0.253` instead would throw away hostname validation of
a valid Let's Encrypt certificate on the one connection carrying the PVE API
token — so the *name* has to keep working.

**Implemented as a local `dnsmasq` doing split-horizon forwarding**, not as a
rewritten `resolv.conf` and not as an `/etc/hosts` entry:

```
pve.infra.plz.ac, infra.plz.ac  ->  10.31.0.252
everything else                 ->  whatever Qubes gave this qube
```

`resolv.conf` can only say "ask these servers, in order" — it cannot say "ask
THIS server for THAT zone". Handing *every* query to `10.31.0.252` would make
public DNS depend on the internal resolver recursing for the whole internet; if
it does not, it answers NXDOMAIN, **glibc treats that as a real answer and never
tries the next nameserver**, and public name resolution breaks in a way that
looks like a network fault. The zone list is derived from `pve_endpoint` (exact
host + parent zone) and overridable with `cfg.qubesair.dns_domains`.

### How it survives a reboot

An AppVM's root volume is reset on every boot, and Qubes regenerates
`/etc/resolv.conf` from the netvm's QubesDB entries — so nothing under `/etc`
can simply be edited once.

`configure.sls` writes `/rw/config/qubesair-net/setup-dns.sh` (persistent) and
marker-merges a call to it into `/rw/config/rc.local`, the same convention
`mgmt.tailscale.configure` uses. On every boot the script:

1. reads the upstreams Qubes just configured (**not** hardcoded `10.139.1.1/.2`
   — those are the netvm's business and a frozen copy breaks the day they
   change), caching them to `/rw` so a salt re-apply still works when
   `resolv.conf` already points at loopback;
2. generates `/etc/dnsmasq.d/10-qubesair.conf` with `no-resolv` (without it
   dnsmasq would read the `resolv.conf` we are about to point at *dnsmasq* — a
   query loop) plus the split-horizon and upstream `server=` lines;
3. restarts dnsmasq and **proves it answers** with `dig` before touching
   `resolv.conf`. If it never answers, `resolv.conf` is left as Qubes made it —
   degrading to "internal names do not resolve" rather than "no DNS at all";
4. writes `nameserver 127.0.0.1` **only**. Keeping the originals as a "fallback"
   would not be one: glibc stops at the first *answer*, and an upstream that
   does not know `infra.plz.ac` answers NXDOMAIN. A dnsmasq hiccup would not
   fail over, it would silently start returning "no such host" for PVE.

`dnsmasq` is bound to loopback from the first second of boot
(`00-qubesair-base.conf`, shipped in the template) so this qube is never briefly
an open resolver on its network-facing interface.

### Why not bind-dirs here

`mgmt.tailscale` uses bind-dirs because `/var/lib/tailscale` is *state* that
must be preserved byte-for-byte. Here the affected files (`resolv.conf`,
`dnsmasq.d/*`) are **derived** from live QubesDB values, so regenerating them at
boot is more correct than restoring a snapshot — a bind-dir'd `resolv.conf`
would pin yesterday's netvm. Everything that is genuinely *state* (database,
provider resource records, agent identities) already lives under `/rw` via
`cfg.qubesair.data_dir` and needs no bind mount at all.

## Verification history

The DNS/network layer was run on real hardware (2026-07). The provisioning path
was verified end to end at that time with the terraform-based console; the
terraform-free provider adapter has separately passed a real provider lifecycle
smoke (provision → suspend → resume → purge), and its end-to-end agent-health
path is tracked in
[qubes-air/docs/provider-design.md](https://github.com/slchris/qubes-air/blob/main/docs/provider-design.md).

## Verify

```bash
# in qubesair-console
dig +short pve.infra.plz.ac            # -> 10.31.0.253, via 10.31.0.252
cat /etc/resolv.conf                   # -> nameserver 127.0.0.1
sudo journalctl -t qubesair-dns -b     # what the boot-time run decided
ls -ld /rw/config/qubesair             # -> drwx------
curl -sS https://pve.infra.plz.ac/     # certificate validates against the NAME
```

A useful negative check — this qube must have nothing listening inbound:

```bash
ss -lntp                               # no sshd, console on 127.0.0.1 only
```

## What these states do NOT do

The console **service** — binary, systemd unit, env files, secrets, database and
resource records — is `console.sls`, not these. What is provided here is the
platform it runs on: the template with its runtime packages, the qube, and DNS.

### Reconciled with `console.sls`

Written separately, so the two disagreed at first. The mismatch is fixed;
recorded here because it failed in a way that reads as success.

1. **Config schema.** `console.sls` reads flat `cfg.qubesair.*`, matching
   `config.jinja`. The earlier nested `cfg.qubesair.console.*` reads all fell
   through to built-in defaults — including `enabled`, defaulting to `False`, so
   the state rendered nothing but a disabled notice while reporting success.

## Enabling orchestration

Set `cfg.qubesair.orchestrator_enabled` to True (it ships that way in the fleet
config) and the console provisions through the zone's provider adapter. There is
no terraform root to copy and no `init` to run. What provisioning does require:

1. a Proxmox **zone** in the console with a credential configured;
2. the console's PVE SSH public key installed on the nodes, or shared-storage
   identity delivery configured (see "Provisioning needs SSH to the PVE nodes").

A zone with no registered adapter is refused at operation time rather than
silently doing nothing.

## Running commands on remote hosts (`qubesair.Exec` / `qubesair.FileCopy`)

Provisioning needs nothing from you here. Running arbitrary commands or copying
files on a provisioned host is a **separate** capability, and it is off until you
name the paths:

```jinja
"agent_exec_allow": ["/usr/bin/qm", "/usr/sbin/pvesm"],   # absolute PROGRAMS
"agent_filecopy_roots": ["/var/lib/vz/dump"],             # absolute DIRECTORIES
```

Both are empty by default and **empty means the service is disabled inside the
guest**: the agent rejects every Exec/FileCopy call rather than allowing all of
them. `console.sls` writes them into the console's environment (`QUBES_AIR_EXEC_ALLOW`
/ `QUBES_AIR_FILECOPY_ROOTS`, colon-separated), the console delivers them to each
new agent with its cloud-init identity, and the agent validates them again on its
own side. `/` is refused as a FileCopy root. An entry containing `:` is refused —
that separator is the wire format, and a path that contains one could not be
delivered unambiguously.

The console validates both lists at startup, so a typo fails the service rather
than silently delivering an allowlist nobody can use.

## Scoped production updates

Production updates should use a scoped bundle, identified by an untracked
`qubesair-deployment.json` at the bundle root. `scripts/setup.sh` then selects
`scripts/update-qubesair.py`, which validates every file digest and configuration
key, backs up existing files, and updates only the allowed Qubes Air paths. It
preserves unrelated Salt files and settings. A failed write rolls back completed
replacements; a digest, path or configuration error writes nothing. The ordinary
full-tree setup remains for initial installation; do not use it to replace a
customized production Salt tree.

The bundle includes `scripts/setup.sh`, `scripts/update-qubesair.py`, the selected
files under `salt/`, and this manifest shape (digests abbreviated here):

```json
{
  "files": {"qubesair/console.sls": "<64 hex digits>"},
  "qubesair": {
    "console_binary_source": "salt://qubesair/files/qubes-air-console-eb753f4",
    "console_binary_sha256": "<64 hex digits>",
    "agent_package_url": "https://artifacts.example/qubes-air-agent_0.0.0+qaeb753f4_amd64.deb",
    "agent_package_sha256": "<64 hex digits>",
    "agent_package_version": "0.0.0+qaeb753f4",
    "provision_wait_seconds": 600
  }
}
```

Include every selected artifact in `files`, or use an authenticated/verified
artifact source with its SHA256. Current provenance and digests are recorded in
[artifacts.json](artifacts.json); binaries are generated payloads, never committed.
The default agent URL is empty deliberately: supply a guest-reachable URL for the
pinned package. Orchestration deployment refuses an incomplete agent pin before
changing active files. The candidate Console checks the live database read-only
before the active binary, environment or Web content changes. Reapplication only
restarts the service when watched deployment files changed, then checks health.

Validate a staged bundle in dom0 with `sudo scripts/setup.sh --dry-run`, then run
`sudo scripts/setup.sh`. Both operate on the existing `/srv/salt/slchris` tree.
Keep the generated manifest private to the deployment: it contains actual
infrastructure endpoints, but must never contain credentials or keys.

### Console gateway ingress across AppVM restarts

An agent's signed revocation URL must remain reachable after the Console AppVM
restarts. A successful loopback `/health` check does not verify that network
path. Qubes recreates its base firewall at boot, discarding manually added
`custom-input` rules while the Console can still be listening normally.

For a Console intentionally reached through its Qubes upstream gateway, set
`qubesair.allow_gateway_ingress: True` in the private deployment configuration
(or the scoped overlay's `qubesair` object). It defaults to `False`. The Console
must listen on an IPv4 address and a port of at least 1024. `qubesair.console`
includes `qubesair.console-ingress`, which persists a root-owned helper/config
and blocks in `/rw/config/rc.local` and `/rw/config/qubes-firewall-user-script`.
An ordinary Console AppVM does not run `qubes-firewall.service`, so `rc.local`
is required to restore ingress on boot. The other hook covers firewall reloads
on a network-provider Qube. Both restore exactly the configured TCP port from
the current `/qubes-gateway` address and share the same lock.

The helper verifies the exact Qube name, validates its fixed configuration,
serializes reloads with a persistent lock, and atomically reconciles only its
reserved comment in `ip qubes custom-input`. It verifies the resulting rule;
invalid input, command failure, timeout, or failed readback is an error. Reapply
leaves a matching rule unchanged. Setting the flag to `False` removes only this
helper's rules. The Console process is not restarted by ingress changes, and
candidate database preflight gates these changes during a full Console apply.

This is an upstream-gateway trust boundary: after SNAT, the Console cannot
distinguish original clients. Upstream forwarding must enforce the intended
source subnets. This state does not create or persist upstream NAT rules, expose
IPv6 ingress, or weaken API authentication or signed revocation verification.
After deployment, test the revocation URL from an agent and repeat after a
Console restart; do not infer reachability from loopback health or Salt success.

### SSHFS archives and isolated recovery

Set `qubesair.backup.enabled`, binary source/digest, and `backup.sshfs` with
`enabled`, `host`, `port`, `user`, and `path`. The supported mount is
`/secure/offhost`. Apply `qubesair.backup-mount` to the template first, then
shut down the template to commit its updated root volume before restarting the
Console. A still-running template can report SSHFS installed while a newly
started AppVM continues to use its previous root snapshot. Apply
`qubesair.backup` to the Console and verify again after an AppVM restart:

```bash
sudo qubesctl --skip-dom0 --targets=tpl-qubesair state.apply qubesair.backup-mount
qvm-shutdown --wait tpl-qubesair
# After confirming the Console has no active orchestration jobs:
qvm-shutdown --wait qubesair-console
qvm-start qubesair-console
sudo qubesctl --skip-dom0 --targets=qubesair-console state.apply qubesair.backup
```

Inside the Console, check `command -v sshfs`, the active state of
`secure-offhost.mount` and `qubes-air-backup.timer`, the backup service result,
and a new archive on the remote host. A healthy Console alone does not prove backup
availability.

Provision a dedicated SSH identity at `<data_dir>/backup-ssh/id_ed25519` (0600)
and trusted host keys at `<data_dir>/backup-ssh/known_hosts`. The NAS account must
be restricted to a chroot containing only archives, with shell/TTY/forwarding
disabled. Obtain its host key through an already authenticated channel; do not
turn off host verification. `backup.env` contains the independently generated
archive passphrase and is never replaced by Salt. Store its recovery copy and the
original Console keyring separately from the archive host.

The backup unit requires the SSHFS mount and checks `mountpoint -q` before
creating or pruning. Test an absent mount, incorrect passphrase and existing
restore target. Restore into a new isolated directory with orchestration disabled,
compare the CA and revocations, decrypt the original credentials, reconcile
provider identities read-only, and record elapsed time. Never overwrite the
production database as part of a recovery drill.

### Exact Exec/FileCopy grants

`remotevm.grpc.csr.service_grants` accepts records with `source`, `target` and
`services` (`qubesair.Exec` / `qubesair.FileCopy` only). Source must already be in
`allowed_callers`; target must be an exact VM name. These grants accept only the
empty qrexec argument (`+`) and precede the default prompts and denials. Invalid
names, wildcard targets, unlisted callers and other services fail the state before
writing policy. Guest service/program/path allowlists still apply.

A scoped manifest may update grants and the pinned RPC artifacts listed below,
never the broad `exec_action` or `filecopy_action`. Apply `mgmt.remotevm.grpc-policy` in dom0
and test the actual qrexec path. Remove the exact grant when its test target is
retired. Destructive cleanup requires confirmation of that target's resource IDs.

### Pinned qrexec helpers

The same reviewed Air source supplies `issue-relay-cert`, `list-endpoints`,
`relay-call` and `relay-bootstrap`. Their source paths and SHA256 values live in
`remotevm.grpc.csr`; the scoped installer accepts only complete source/digest
pairs for these four tools, alongside exact `service_grants`. It cannot change
`exec_action`, `filecopy_action`, the relay name, or the allowed callers.

Apply `mgmt.remotevm.grpc-policy` in dom0, `mgmt.remotevm.grpc-console` on the
Console, then `mgmt.remotevm.grpc-csr-relay` on the configured relay. Console
helpers live in root-owned `/rw/config/qubesair-rpc`; relay executable code lives
in root-owned `/rw/config/qubesair-relay-runtime`, separate from its user-owned
identity directory. Boot scripts restore their qrexec links after root-volume
reset. Relay application checks its client certificate and endpoint refresh.

Endpoint refresh maps each bare Console Qube name to `remote-<name>`, matching
RemoteVM registration. It rejects a failed request or invalid response before
writing any endpoint. A successful empty response is valid when no Qubes run.
An explicit service grant accepts the empty service argument only; nonempty
arguments for that source/target/service are denied without a prompt.

The deployed GrpcProxy and ConnectTCP handlers remove exactly one `remote-`
addressing prefix before TLS target verification while retaining the local name
for the QubesDB lookup. Original Qube names that themselves start with `remote-`
retain that prefix. Handler provenance is separate from compiled binary pins
in `artifacts.json`; changing this mapping does not widen GUI port permissions.
Include `mgmt/remotevm/files/qubesair.ConnectTCP` and its digest in the scoped
deployment manifest when updating it; a successful apply alone cannot prove
the bundle actually delivered the new handler. Verify its runtime digest.

### Acceptance and remaining limits

The 2026-10-23 acceptance used the pinned artifacts, repeated Console application
without restarting its unchanged process, then restarted the Console AppVM.
After committing the updated template volume by shutting it down, the archive
mount, timer, RPC helpers and Console survived restart. A boot backup and a
controlled transient timer both created archives on the separate archive host;
the latest archive restored with the original keyring and CA. Full qrexec
Exec/FileCopy positive and negative cases passed under one temporary exact grant,
which was removed after the approved test objects were purged.

This is branch acceptance, not a published release. The relay itself was not
rebooted through its sole management connection. Endpoint refresh updates current
entries but does not remove retired QubesDB entries; after confirming the exact
retired object, remove its endpoint cache and any Console-generated identity YAML
left by purge. Provider network eligibility must be checked before choosing a
node; the current scheduler can select one without the zone's bridge. Detailed
results and limits are in the Air repository's
[production closure record](https://github.com/slchris/qubes-air/blob/codex/production-closure/docs/reviews/2026-10-23-production-closure.md).
