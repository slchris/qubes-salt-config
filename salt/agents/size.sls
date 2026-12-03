{#
SPDX-FileCopyrightText: 2026 Chris Su
SPDX-License-Identifier: MIT

Grow the private volume of existing agent AppVMs (runs IN dom0).

A TemplateBased AppVM created from tpl-agents gets the Qubes default 2G
private volume, which is /rw and therefore /home. Code trees, node_modules
and docker layers overflow 2G quickly, and the failure mode is ENOSPC in the
middle of work rather than anything the create states would catch — none of
them grow an AppVM they did not create (agents/create.sls is only the build
qube and the template; project AppVMs are made by hand per the README).

Sizes come from cfg.agents.private_sizes, a mapping of qube name to target
size (e.g. "20G"). A qube with no entry is left at its current size, so a
test qube stays small unless it is named. Apply with:

  sudo qubesctl state.apply agents.size

qvm-volume can only GROW a volume, so the guard compares bytes and skips a
qube already at or above the target instead of attempting a shrink. The byte
comparison mirrors agents/build/create.sls (numfmt --from=si, because
qvm-volume parses a bare "G" as 1000^3). qvm-volume resize refuses to grow a
volume that is in use; stop the qube first if the state reports that error.
On a Linux AppVM Qubes grows the filesystem itself at next start, so a
resize on a stopped qube needs no further step.
#}

{% from 'config.jinja' import cfg with context %}

{% if grains['nodename'] == 'dom0' %}

{% for name, size in cfg.agents.get('private_sizes', {}).items() %}
{% set exists = salt['cmd.run']('qvm-check --quiet ' ~ name ~ ' >/dev/null 2>&1; echo $?', python_shell=True).strip() == '0' %}
{% if exists %}
"agent-private-size-{{ name }}":
  cmd.run:
    - name: qvm-volume resize {{ name }}:private {{ size }}
    - unless: |
        want=$(numfmt --from=si {{ size }})
        have=$(qvm-volume info {{ name }}:private size 2>/dev/null | tr -d '[:space:]')
        case "$have" in ''|*[!0-9]*)
          have=$(qvm-volume info {{ name }}:private 2>/dev/null | awk '$1 == "size" { print $2 }') ;;
        esac
        case "$have" in ''|*[!0-9]*) exit 1 ;; esac
        [ "$have" -ge "$want" ]
{% else %}
"agent-private-size-{{ name }}-missing":
  test.show_notification:
    - text: |
        agents.size: {{ name }} is listed in cfg.agents.private_sizes but does
        not exist; skipping. Remove the entry or create the qube first.
{% endif %}
{% endfor %}

{% endif %}
