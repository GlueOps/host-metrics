# host-metrics

Pushes a standalone Linux server's host metrics to the GlueOps observability stack. One script installs a pinned
[node_exporter](https://github.com/prometheus/node_exporter) and a pinned
[OpenTelemetry Collector](https://github.com/open-telemetry/opentelemetry-collector-releases) (core) as two systemd
services; the collector scrapes node_exporter every 60s and pushes OTLP/HTTP to the metrics endpoint, as job `host`
(or `--job`). GlueOps/codespaces uses it for codespace VMs.

Supported: Debian 12/13 and Ubuntu 22.04/24.04/26.04 on amd64, with systemd. The server needs direct HTTPS access
to github.com (install only) and to the endpoint; HTTP proxies aren't supported.

## Before the first server

The tenant you push under must be on the endpoint's allowlist (otel-http in the platform's deployment
configuration), or every push is refused with a 403 and install fails. Neither the endpoint URL nor the tenant name
is written in this repository; get both from the platform team.

## Install

Edit the settings at the top (uncomment any optional ones you want), then paste the whole block into a shell on
the server (bash or zsh; the first line lets zsh accept the `#` lines). It downloads the release into a temporary
directory, checks `SHA256SUMS`, runs the installer with sudo and deletes the download. A failed download or checksum
stops it before anything is installed, without closing your shell.

To upgrade, paste it again with the new `HM_VERSION` and the same settings as before: the flags replace every saved
setting, so a label you leave commented out is dropped, and a different instance makes HostSilent fire for the old
name.

<!-- x-release-please-start-version -->
```bash
[ -z "${ZSH_VERSION:-}" ] || setopt interactivecomments
HM_VERSION=v0.0.2
HM_URL=https://<endpoint>/v1/metrics
HM_TENANT=<tenant>
# Optional: uncomment to set. Without HM_INSTANCE the instance is the hostname (hostname -s).
unset HM_INSTANCE HM_SITE HM_ENV HM_ROLE
# HM_INSTANCE=web-01
# HM_SITE=dc1
# HM_ENV=prod
# HM_ROLE=db

(
  set -euo pipefail
  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' EXIT
  cd "$dir"
  base="https://github.com/GlueOps/host-metrics/releases/download/$HM_VERSION"
  curl -fsSLO "$base/install.sh"
  curl -fsSLO "$base/SHA256SUMS"
  sha256sum -c SHA256SUMS
  args=(--url "$HM_URL" --tenant "$HM_TENANT")
  [ -z "${HM_INSTANCE:-}" ] || args+=(--instance "$HM_INSTANCE")
  [ -z "${HM_SITE:-}" ] || args+=(--site "$HM_SITE")
  [ -z "${HM_ENV:-}" ] || args+=(--env "$HM_ENV")
  [ -z "${HM_ROLE:-}" ] || args+=(--role "$HM_ROLE")
  sudo bash install.sh install "${args[@]}"
)
```
<!-- x-release-please-end -->

`curl ... | bash` isn't supported: a failed download would exit 0, and the installer needs its own file to install
as `host-metrics`.

| Flag | Becomes | Default |
|---|---|---|
| `--url` | where pushes go; must be `https://.../v1/metrics` | required |
| `--tenant` | the `X-Scope-OrgID` header (`tenant_id` in Thanos) | required |
| `--instance` | the `instance` label | `hostname -s`; generic names like `localhost` or `ubuntu` are refused |
| `--job` | the `job` label | `host` |
| `--site`, `--env`, `--role` | labels of the same name on every series | left out |
| `--label KEY=VALUE` | a label `KEY` on every series; repeatable, kept in the order given | none |

Values are 1-128 letters, digits, `.`, `_` and `-`. A `--label` key is a lowercase letter then up to 63 lowercase
letters, digits or `_`, and can't be `job`, `instance`, `site`, `env`, `role`, `tenant_id`, `receive_replica`, `le` or
`quantile`; a repeated key takes its last value. Settings are saved in `/etc/glueops/host-metrics.env`
(`HOST_METRICS_JOB` only when it isn't `host`, each label as `HOST_METRICS_LABEL_<key>`). Re-running `install` with
flags replaces them all (pass every flag you want kept); `host-metrics install` with no flags reuses them.

Install exits 0 once both services run and the endpoint accepts the tenant. It exits 1 if a service doesn't start
or the endpoint refuses the push (a 4xx: wrong tenant or URL), and 2 for bad flags or an unsupported system. An
endpoint that's down or answering 5xx is a warning, not a failure: the collector retries. Its last line is
`host-metrics: changed` or `host-metrics: unchanged`.

### Verifying a release

`SHA256SUMS` comes from the same release as `install.sh`, so it only catches a corrupted or truncated download.
What proves a file is the one this repository published is the release itself: releases here are
[immutable](https://docs.github.com/en/code-security/supply-chain-security/understanding-your-software-supply-chain/immutable-releases)
(their files and tag can't change once published) and carry a GitHub attestation. Check that once per version, on any
machine with the GitHub CLI logged in:

```bash
gh release verify-asset -R GlueOps/host-metrics vX.Y.Z install.sh
```

then pin that file's sha256 in automation (below), not the `SHA256SUMS` URL.

### Ansible

```yaml
- name: Download host-metrics
  ansible.builtin.get_url:
    url: "https://github.com/GlueOps/host-metrics/releases/download/{{ host_metrics_version }}/install.sh"
    dest: /usr/local/sbin/host-metrics-install.sh
    checksum: "sha256:{{ host_metrics_sha256 }}"
    mode: "0755"

- name: Install or upgrade host-metrics
  ansible.builtin.command:
    argv:
      - bash
      - /usr/local/sbin/host-metrics-install.sh
      - install
      - --url
      - "{{ host_metrics_url }}"
      - --tenant
      - "{{ host_metrics_tenant }}"
      - --instance
      - "{{ inventory_hostname_short }}"
  register: host_metrics
  changed_when: "'host-metrics: changed' in host_metrics.stdout_lines"
  become: true
```

`host_metrics_version` is the tag, with its `v` (`v0.0.1`). Upgrading is the same: a newer version and its sha256.
Rolling back is the older ones.

### Fetch now, install later (machine images)

```bash
sudo bash install.sh fetch
```

downloads and verifies both pinned binaries and installs the script as `/usr/local/bin/host-metrics`, without
settings, units or a running service, so an image build can bake them in. It doesn't need systemd, and refuses (exit
2) once the units exist: use `install` then. A later `sudo host-metrics install --url ... --tenant ...` finds the
binaries and downloads nothing, so the server needs no access to github.com. Its last line is `changed` or `unchanged`.

## Day to day

```bash
host-metrics status          # 0 healthy; 1 a service is down, or the endpoint refuses or can't be reached; 2 not installed
sudo host-metrics uninstall  # removes everything it installed
journalctl -u host-metrics-otelcol -u host-metrics-node-exporter
```

`status` shows the settings (job, instance, labels), checks both services, that node_exporter answers, and that the
endpoint accepts the tenant. Refused or failed pushes are in the collector's journal. In Grafana, look for
`up{job="host", instance="<instance>"}` (or your `--job`).

Uninstalling, or changing `--instance`, makes the server's old name stop reporting: the HostSilent alert fires for it
for up to 24 hours unless you silence it.

## What it puts on the server

| Path | What |
|---|---|
| `/usr/local/bin/host-metrics` | this script |
| `/usr/local/lib/host-metrics/` | `node_exporter`, `otelcol`, `otelcol.yaml` |
| `/etc/glueops/host-metrics.env` | the settings (no secrets) |
| `/etc/systemd/system/host-metrics-node-exporter.service` | node_exporter on `127.0.0.1:9109` |
| `/etc/systemd/system/host-metrics-otelcol.service` | the collector |

Both services run as a throwaway system user (`DynamicUser`) with a 10% CPU cap, idle IO priority and a memory cap
(64M and 200M). node_exporter listens on 127.0.0.1 only, on 9109 so it doesn't collide with a node_exporter already
on 9100; an existing `prometheus-node-exporter` is left alone. It collects CPU, memory, pressure, local-disk
filesystems and IO, network, TCP and socket counters, connection tracking, OOM kills and clock sync, and leaves out
MAC addresses, hardware serials, Docker's interfaces and network filesystems.

## Development

`./hack/test.sh` runs everything in Docker; see [AGENTS.md](AGENTS.md).
