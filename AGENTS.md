# AGENTS.md

`install.sh` installs a pinned node_exporter and a pinned OpenTelemetry Collector (core) on a standalone
Debian/Ubuntu amd64 server as two systemd units, and the collector pushes host metrics over OTLP/HTTP to otel-http
(glueops-prod/deployment-configurations `apps/otel-http`) → Thanos. Operator docs are in README.md.

## Repo map

- `install.sh`: the whole tool (`install`, `fetch`, `status`, `uninstall`). Installed on servers as
  `/usr/local/bin/host-metrics`. GlueOps/codespaces runs `fetch` in its image build; slackbot runs `install` on each VM.
- `hack/test.sh`: every check, in Docker: shellcheck, VERSION vs `.release-please-manifest.json`, then
  `tests/run-inside.sh` in a systemd container per distro (`tests/Dockerfile`), in parallel.
- `tests/otlp-sink.py`: TLS stand-in for otel-http that the tests point the installer at.
- `.github/workflows/test.yaml`: `hack/test.sh` on every PR. `release-please.yaml`: releases (below).

## Build and test

`./hack/test.sh`. Needs only docker and the network (the installer downloads its pins from GitHub); about 3-5 minutes.
Each distro's log is printed if it fails.

## Rules

- This repo is public. Never write the real endpoint URL or tenant name in code, tests, docs, examples, commit
  messages or PR text; use `https://<endpoint>` and `<tenant>`. With no auth on the endpoint, the two together are
  what lets anyone push.
- `install.sh` stays one self-contained file; everything inside `main`, called on the last line.
- Every value that reaches `otelcol.yaml` is validated (`URL_RE`, `VALUE_RE`) and single-quoted. Don't add a value
  that skips that, and don't switch to `${env:...}` (otelcol re-parses what it expands as YAML).
- Don't call a function that does work (`put`, `download`, `install_binary`) as an `if`/`&&`/`||` condition: bash
  runs it with `set -e` off, so a failed step goes unnoticed. `put` reports through `CHANGED` for that reason.
- A change that restarts a unit must come from that unit's binary, unit file or config changing (see `cmd_install`);
  the last line (`changed`/`unchanged`) is what Ansible reads. Both downloads are verified before either binary is
  replaced, so a failed upgrade changes nothing.
- `/etc/glueops` is shared with other tools: create it if missing, never change it.
- Tests run against fakes and local containers only: no real endpoint, no credentials.
- Conventional Commits, release-please friendly.

## Pins

`NODE_EXPORTER_*` and `OTELCOL_*` at the top of `install.sh`, bumped by hand (no Renovate). Take the sha256 of the
linux-amd64 tarball from upstream's own checksum file: node_exporter's `sha256sums.txt`, otelcol's
`otelcol_<version>_linux_amd64.tar.gz.sha256`. Then run `./hack/test.sh`: a wrong sha fails it (the installer checks
every download), and a newer otelcol that rejects or warns about the config fails it too.

## Releases

release-please opens a release PR; merging it creates a **draft** release and its tag (`draft` +
`force-tag-creation`). `release-please-config.json` is the GlueOps standard template
(GlueOps/skills `skills/release-please/templates/`) plus this repo's package keys: `initial-version` (the first
release is v0.0.1; without it release-please starts at 1.0.0), `draft`, `force-tag-creation` and `extra-files`.
Then `release-please.yaml`:

1. `test` (read-only): VERSION equals the tag, `hack/test.sh` on the release commit.
2. `publish` (the only job with `contents: write`, no Docker): checks the tag still points at the tested commit,
   uploads `install.sh` + `SHA256SUMS`, publishes the draft.

Immutable releases are on for this repo: a published release's assets and tag can never change, and the tag name can
never be reused, even if the release is deleted.

- A job fails on something transient: re-run the failed jobs (`--clobber` makes the upload re-runnable).
- A job fails on a real defect: land a `fix:` (it becomes the next version). Only once that version is published,
  delete the orphan draft and its tag (deletable because never published): until then release-please finds the
  previous release through the draft, and without it would fold older commits into the next version. main's
  README already names the failed version, so its links 404 until the next release. (v0.0.1 went this way.)
- A published release is wrong: it can't be edited. Ship the next version.
- `VERSION` (`# x-release-please-version`) and README's install block (`x-release-please-start-version`) are bumped by
  release-please's `extra-files`; `hack/test.sh` fails if VERSION and the manifest disagree.

## Decisions

Settled; reviewers shouldn't re-raise these.

- **No authentication** on otel-http: anyone who knows the URL and tenant can push. Accepted, as for codespaces and
  cloudprober; keep the URL out of this repo.
- **This repo owns the node_exporter flags and collector config.** They started as a copy of GlueOps/codespaces'; codespace
  VMs now run host-metrics itself (`fetch` at image build, `install --job cde-vm --label ...` at boot), so there's
  nothing to mirror.
- **`--job` and `--label`** exist so codespace VMs keep their series (`job="cde-vm"`, `region`, `image_tag`). Keys are
  `^[a-z][a-z0-9_]{0,63}$`, values `VALUE_RE`, both single-quoted in `otelcol.yaml`; reserved keys are the ones the
  collector, the endpoint or another flag sets. A repeated key takes its last value (like other flags), order is kept
  as given (no sorting), and labels read back from the env file are re-validated. `HOST_METRICS_JOB` is written only
  when not `host`.
- **`fetch` refuses once a unit file exists**: it never restarts anything, so it must not swap binaries under running
  units. It skips the systemd checks (image builds, plain containers).
- **Upstream node_exporter, not the distro package**: same flags and version on every distro.
- **node_exporter stays on 1.12.x until prometheus/node_exporter#3916 is fixed**: 1.13.0 stopped exporting TcpExt
  counters (`TCPMemoryPressures`, `TCPAbortOnTimeout`, ...) that the dashboard reads. `tests/run-inside.sh` checks them,
  so a bump that loses them fails.
- **Port 9109** on 127.0.0.1, and an existing `prometheus-node-exporter` is never touched.
- **One tenant for all these servers** (its name lives only in the platform's otel-http config); servers differ by
  `instance`, the optional site/env/role labels and `--label`. Codespace VMs push under their own tenant. Each tenant name takes one of the collector's 100 slots.
- **No disk-backed queue**: Thanos accepts samples only ~10 minutes out of order, so a long outage's data would be
  rejected anyway.
- **amd64 Debian/Ubuntu with systemd only.**
- **No piped install** (`curl | bash`): a failed download exits 0, and there's no file to install as `host-metrics`.
- **`SHA256SUMS` is integrity only**; authenticity is the immutable release and its attestation (README).
- **An uninstall or an `--instance` change stops the old name reporting**; the installer says so. There's no alert on it.
