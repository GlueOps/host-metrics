#!/usr/bin/env bash
# Runs inside one systemd test container (hack/test.sh starts it, copies the repo to /src and runs this).
# Exercises install.sh for real: downloads the pinned binaries, starts the units under systemd and pushes to a local
# TLS stand-in for otel-http (tests/otlp-sink.py).
set -euo pipefail
cd /src

SINK=/srv/sink
SINK_URL=https://127.0.0.1:14318/v1/metrics
NE_UNIT=host-metrics-node-exporter.service
OC_UNIT=host-metrics-otelcol.service
INSTANCE=$(hostname -s)
FLAGS=(--url "$SINK_URL" --tenant test-tenant --job test-job --site site-label-check --env env-label-check
    --role role-label-check --label region=region-check --label image_tag=img-1.2)
ENV_FILE=/etc/glueops/host-metrics.env
OC_YAML=/usr/local/lib/host-metrics/otelcol.yaml

fail() { echo "  FAIL: $*" >&2; exit 1; }
ok() { echo "  ok   $*"; }

# Runs a command, keeping its exit code and combined output in RC and OUT.
run() {
    set +e
    OUT=$("$@" 2>&1)
    RC=$?
    set -e
}
expect_rc() {
    [ "$RC" = "$1" ] || fail "$2: exit $RC, want $1. Output:"$'\n'"$OUT"
    ok "$2 (exit $RC)"
}
expect_out() {
    grep -qF -- "$1" <<< "$OUT" || fail "$2: output lacks '$1'. Output:"$'\n'"$OUT"
}
started() { systemctl show -p ExecMainStartTimestampMonotonic --value "$1"; }
sink_status() { echo "$1" > "$SINK/status"; }

echo "== systemd up"
# The tests need systemd answering, not every boot job done: a slow one (seen on GitHub's runners) can hold "starting".
state=""
for _ in $(seq 1 90); do
    state=$(systemctl is-system-running 2> /dev/null || true)
    case "$state" in running | degraded | starting) break ;; esac
    sleep 1
done
case "$state" in
    running | degraded | starting) ok "systemd $state" ;;
    *) fail "systemd is '$state' after 90s. Pending jobs:"$'\n'"$(systemctl list-jobs --no-pager 2>&1 | head -n 20)" ;;
esac

echo "== stand-in endpoint (TLS, trusted by the system store)"
mkdir -p "$SINK"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 \
    -keyout "$SINK/key.pem" -out "$SINK/cert.pem" 2> /dev/null
cp "$SINK/cert.pem" /usr/local/share/ca-certificates/host-metrics-test.crt
update-ca-certificates > /dev/null
sink_status 200
systemd-run --quiet --unit hm-sink -p StandardOutput=append:$SINK/log \
    python3 /src/tests/otlp-sink.py 14318 "$SINK/cert.pem" "$SINK/key.pem" "$SINK/status" "$INSTANCE" region,image_tag
for _ in $(seq 1 20); do curl -fs -o /dev/null -X POST --data-binary '' "$SINK_URL" && break; sleep 0.5; done
: > "$SINK/log"
ok "listening on $SINK_URL"

echo "== refuses bad input before touching anything"
run bash install.sh; expect_rc 2 "no command"
run bash install.sh install; expect_rc 2 "no flags and no settings file"
expect_out "no settings" "no flags and no settings file"
run bash install.sh install --url; expect_rc 2 "flag without a value"
run bash install.sh install --url http://127.0.0.1:14318/v1/metrics --tenant t; expect_rc 2 "http:// url"
run bash install.sh install --url "$SINK_URL" --tenant 'a b'; expect_rc 2 "tenant with a space"
run bash install.sh install --url "$SINK_URL" --tenant t --site "it's"; expect_rc 2 "label with a quote"
run bash install.sh install --url "$SINK_URL" --tenant t --job 'a b'; expect_rc 2 "job with a space"
run bash install.sh install --url "$SINK_URL" --tenant t --label Region=x; expect_rc 2 "--label key in uppercase"
run bash install.sh install --url "$SINK_URL" --tenant t --label job=x; expect_rc 2 "--label with a reserved key"
expect_out "reserved" "--label with a reserved key"
run bash install.sh install --url "$SINK_URL" --tenant t --label tenant_id=x; expect_rc 2 "--label tenant_id"
run bash install.sh install --url "$SINK_URL" --tenant t --label region; expect_rc 2 "--label without '='"
run bash install.sh install --url "$SINK_URL" --tenant t --label region=; expect_rc 2 "--label with an empty value"
run bash install.sh install --url "$SINK_URL" --tenant t --label "region=it's"; expect_rc 2 "--label value with a quote"
run bash install.sh fetch extra; expect_rc 2 "fetch with an argument"
run bash -c "bash -s -- fetch < install.sh"; expect_rc 2 "piped fetch"
run bash install.sh install --bogus; expect_rc 2 "unknown flag"
run bash -c "bash -s -- install ${FLAGS[*]} < install.sh"; expect_rc 2 "piped install"
expect_out "download install.sh" "piped install"
hostname localhost
run bash install.sh install --url "$SINK_URL" --tenant t; expect_rc 2 "generic hostname"
expect_out "--instance" "generic hostname"
hostname "$INSTANCE"
run bash install.sh status; expect_rc 2 "status before install"
[ ! -e /usr/local/lib/host-metrics ] && [ ! -e /etc/glueops/host-metrics.env ] || fail "a refused run left files behind"
ok "nothing installed by the refused runs"

echo "== a download that doesn't match its pin installs nothing"
sed 's/^NODE_EXPORTER_SHA256=.*/NODE_EXPORTER_SHA256=0000000000000000000000000000000000000000000000000000000000000000/' install.sh > /tmp/bad-pin.sh
run bash /tmp/bad-pin.sh install "${FLAGS[@]}"; expect_rc 1 "wrong node_exporter sha256"
expect_out "doesn't match its pinned sha256" "wrong node_exporter sha256"
[ ! -e /usr/local/lib/host-metrics/node_exporter ] && [ ! -e /etc/systemd/system/$NE_UNIT ] || fail "a bad pin installed something"
ok "nothing installed"
rm -rf /usr/local/lib/host-metrics

echo "== install"
# Another tool's /etc/glueops, kept private: install must leave its mode and group alone.
install -d -m 0750 -g adm /etc/glueops
run bash install.sh install "${FLAGS[@]}"; expect_rc 0 "install"
[ "$(stat -c %a:%G /etc/glueops)" = 750:adm ] || fail "install changed /etc/glueops to $(stat -c %a:%G /etc/glueops)"
ok "an existing /etc/glueops keeps its mode and group"
[ "$(tail -n1 <<< "$OUT")" = "host-metrics: changed" ] || fail "install's last line isn't 'host-metrics: changed':"$'\n'"$OUT"
ok "last line: host-metrics: changed"
expect_out "endpoint accepts tenant 'test-tenant'" "install"
grep -qx "PROBE tenant=test-tenant content_type=application/x-protobuf" "$SINK/log" || fail "no probe with the tenant: $(cat "$SINK/log")"
ok "probe sent with the tenant header"
for f in /usr/local/bin/host-metrics /usr/local/lib/host-metrics/node_exporter /usr/local/lib/host-metrics/otelcol; do
    [ "$(stat -c %U:%G "$f")" = root:root ] || fail "$f is owned by $(stat -c %U:%G "$f")"
done
ok "binaries owned by root"
for want in "HOST_METRICS_INSTANCE=$INSTANCE" HOST_METRICS_JOB=test-job HOST_METRICS_LABEL_region=region-check \
    HOST_METRICS_LABEL_image_tag=img-1.2; do
    grep -qx "$want" $ENV_FILE || fail "env file lacks $want: $(cat $ENV_FILE)"
done
ok "env file records instance=$INSTANCE, the job and the labels"
for want in "- job_name: 'test-job'" "'region': 'region-check'" "'image_tag': 'img-1.2'"; do
    grep -qF -- "$want" $OC_YAML || fail "otelcol.yaml lacks $want"
done
ok "otelcol.yaml has the job and the labels, quoted"

echo "== node_exporter under the units' hardening"
curl -fsS http://127.0.0.1:9109/metrics > /tmp/node-metrics
# conntrack reports its counts from /proc/sys, then fails if the kernel has no /proc/net/stat/nf_conntrack (newer
# Ubuntu kernels, e.g. GitHub's runners); the installer drops that success series. Without nf_conntrack, no counts.
conntrack=() skip='^$'
if [ -e /proc/sys/net/netfilter/nf_conntrack_count ]; then
    conntrack=(node_nf_conntrack_entries node_nf_conntrack_entries_limit)
else
    ok "no nf_conntrack in this kernel: conntrack counts not expected"
fi
if [ ! -e /proc/net/stat/nf_conntrack ]; then
    skip='collector="conntrack"'
    ok "no /proc/net/stat/nf_conntrack in this kernel: the conntrack collector is expected to report failure"
fi
if grep '^node_scrape_collector_success' /tmp/node-metrics | grep -v "$skip" | grep -qv ' 1$'; then
    fail "a collector fails under the hardening: $(grep '^node_scrape_collector_success' /tmp/node-metrics | grep -v ' 1$')"$'\n'"$(journalctl -u $NE_UNIT --no-pager | tail -n 15)"
fi
ok "every collector succeeds ($(grep -c '^node_scrape_collector_success' /tmp/node-metrics) collectors)"
# What the Hosts dashboard and the alerts read.
for m in node_boot_time_seconds node_cpu_seconds_total node_load1 node_memory_MemAvailable_bytes node_memory_MemTotal_bytes \
    node_disk_read_bytes_total node_disk_io_time_seconds_total node_network_receive_bytes_total node_vmstat_oom_kill \
    node_pressure_memory_waiting_seconds_total node_pressure_cpu_waiting_seconds_total node_netstat_Tcp_RetransSegs \
    node_netstat_Tcp_OutSegs node_netstat_Tcp_EstabResets node_netstat_Tcp_AttemptFails node_netstat_TcpExt_ListenDrops \
    node_netstat_TcpExt_ListenOverflows node_netstat_TcpExt_TCPAbortOnTimeout node_netstat_TcpExt_TCPMemoryPressures \
    node_sockstat_TCP_inuse node_filefd_allocated "${conntrack[@]}" node_timex_maxerror_seconds node_timex_sync_status \
    node_uname_info node_os_info; do
    grep -q "^$m" /tmp/node-metrics || fail "no $m"
done
ok "the dashboard's metrics are there"
if grep -qE '^node_(network_(address|info)|dmi|netclass)' /tmp/node-metrics; then fail "MAC addresses or DMI serials exposed"; fi
if grep -qE '^node_network_.*device="lo"' /tmp/node-metrics; then fail "the loopback interface is exposed"; fi
if grep -E '^node_filesystem_.*fstype=' /tmp/node-metrics | grep -qvE 'fstype="(ext[234]|xfs|btrfs|vfat)"'; then
    fail "a filesystem that isn't a local disk is exposed"
fi
ok "no MACs, DMI serials, loopback or non-disk filesystems"

echo "== a push reaches the endpoint (scrape every 60s; waits up to 150s)"
push=""
for _ in $(seq 1 150); do
    push=$(grep -m1 'cpu=yes' "$SINK/log" || true)
    [ -z "$push" ] || break
    sleep 1
done
[ -n "$push" ] || fail "no push in 150s. Sink: $(cat "$SINK/log"). otelcol: $(journalctl -u $OC_UNIT --no-pager | tail -n 20)"
for want in "POST /v1/metrics" "tenant=test-tenant" "encoding=gzip" "job=test-job " "instance=yes" "site=yes" "env=yes" \
    "role=yes" "up=yes" "target_attrs=no" "disk_ids=no" "label.region=region-check " "label.image_tag=img-1.2 "; do
    # The trailing space anchors a value, so a second value for the same key (",x") fails.
    grep -qF -- "$want" <<< "$push " || fail "push isn't $want: $push"
done
ok "$push"
warn=$(journalctl -u $OC_UNIT -p warning --no-pager -q || true)
[ -z "$warn" ] || fail "otelcol logged at warn or above:"$'\n'"$warn"
ok "otelcol logged nothing at warn or above"

echo "== re-runs"
ne_start=$(started $NE_UNIT) oc_start=$(started $OC_UNIT)
run bash install.sh install "${FLAGS[@]}"; expect_rc 0 "same flags"
[ "$(tail -n1 <<< "$OUT")" = "host-metrics: unchanged" ] || fail "same flags didn't print unchanged:"$'\n'"$OUT"
[ "$(started $NE_UNIT)" = "$ne_start" ] && [ "$(started $OC_UNIT)" = "$oc_start" ] || fail "same flags restarted a unit"
ok "unchanged, nothing restarted"
run host-metrics install; expect_rc 0 "no flags (reuses the env file), from the installed copy"
[ "$(tail -n1 <<< "$OUT")" = "host-metrics: unchanged" ] || fail "no-flag re-run didn't print unchanged:"$'\n'"$OUT"
grep -qx HOST_METRICS_JOB=test-job $ENV_FILE && grep -qx HOST_METRICS_LABEL_region=region-check $ENV_FILE \
    || fail "no-flag re-run lost the job or labels: $(cat $ENV_FILE)"
ok "no-flag re-run reuses the settings, job and labels included"
run bash install.sh install "${FLAGS[@]}" --site other-site
expect_rc 0 "a new --site"
[ "$(tail -n1 <<< "$OUT")" = "host-metrics: changed" ] || fail "a new --site didn't print changed:"$'\n'"$OUT"
[ "$(started $NE_UNIT)" = "$ne_start" ] || fail "a label change restarted node_exporter"
[ "$(started $OC_UNIT)" != "$oc_start" ] || fail "a label change didn't restart otelcol"
grep -q "site: 'other-site'" $OC_YAML || fail "otelcol.yaml lacks the new site"
ok "only otelcol restarted"
oc_start=$(started $OC_UNIT)
run bash install.sh install "${FLAGS[@]}" --site other-site --label region=first --label region=other-region
expect_rc 0 "a new --label value"
[ "$(tail -n1 <<< "$OUT")" = "host-metrics: changed" ] || fail "a new --label didn't print changed:"$'\n'"$OUT"
[ "$(started $NE_UNIT)" = "$ne_start" ] || fail "a --label change restarted node_exporter"
[ "$(started $OC_UNIT)" != "$oc_start" ] || fail "a --label change didn't restart otelcol"
[ "$(grep -c "'region':" $OC_YAML)" = 1 ] && grep -qF "'region': 'other-region'" $OC_YAML \
    || fail "a repeated --label isn't its last value, once: $(grep "'region':" $OC_YAML)"
ok "only otelcol restarted; a repeated --label key takes the last value"
run bash install.sh install --url "$SINK_URL" --tenant test-tenant --instance renamed-check
expect_rc 0 "a new --instance"
expect_out "'$INSTANCE' stops reporting" "a new --instance"
! grep -qE "site:|'region':" $OC_YAML || fail "a dropped --site or --label is still in otelcol.yaml"
grep -qF -- "- job_name: 'host'" $OC_YAML || fail "without --job, the job isn't host"
! grep -qE '^HOST_METRICS_(JOB|LABEL_)' $ENV_FILE || fail "env file keeps a dropped job or label: $(cat $ENV_FILE)"
ok "warns about the old instance; dropped labels are gone; the job is back to host"
run bash install.sh install "${FLAGS[@]}"; expect_rc 0 "back to the original flags"

echo "== upgrades"
# A stale marker stands in for an older installed version.
ne_start=$(started $NE_UNIT) oc_start=$(started $OC_UNIT)
echo stale > /usr/local/lib/host-metrics/node_exporter.tar.sha256
run bash install.sh install "${FLAGS[@]}"; expect_rc 0 "node_exporter upgrade"
[ "$(tail -n1 <<< "$OUT")" = "host-metrics: changed" ] || fail "an upgrade didn't print changed:"$'\n'"$OUT"
[ "$(started $NE_UNIT)" != "$ne_start" ] || fail "a new node_exporter binary didn't restart it"
[ "$(started $OC_UNIT)" = "$oc_start" ] || fail "a node_exporter upgrade restarted otelcol"
ok "only node_exporter restarted"
# Both need upgrading and otelcol's download is bad: node_exporter must not be replaced either.
echo stale > /usr/local/lib/host-metrics/node_exporter.tar.sha256
echo stale > /usr/local/lib/host-metrics/otelcol.tar.sha256
sed 's/^OTELCOL_SHA256=.*/OTELCOL_SHA256=0000000000000000000000000000000000000000000000000000000000000000/' install.sh > /srv/bad-otelcol.sh
run bash /srv/bad-otelcol.sh install "${FLAGS[@]}"; expect_rc 1 "upgrade with a bad otelcol download"
[ "$(cat /usr/local/lib/host-metrics/node_exporter.tar.sha256)" = stale ] || fail "node_exporter was replaced although otelcol's download failed"
ok "nothing replaced"
ne_start=$(started $NE_UNIT) oc_start=$(started $OC_UNIT)
run bash install.sh install "${FLAGS[@]}"; expect_rc 0 "the re-run after a failed upgrade"
[ "$(started $NE_UNIT)" != "$ne_start" ] && [ "$(started $OC_UNIT)" != "$oc_start" ] || fail "the re-run didn't restart both"
ok "the re-run upgrades and restarts both"

echo "== status"
run host-metrics status; expect_rc 0 "status, healthy"
expect_out "node_exporter answers on 127.0.0.1:9109" "status, healthy"
expect_out "job=test-job instance=$INSTANCE" "status, healthy"
expect_out "labels: site=site-label-check env=env-label-check role=role-label-check region=region-check image_tag=img-1.2" "status, healthy"

echo "== endpoint refusals and outages"
sink_status 403
run bash install.sh install "${FLAGS[@]}"; expect_rc 1 "install, endpoint answers 403"
expect_out "isn't on otel-http's allowlist" "install, endpoint answers 403"
run host-metrics status; expect_rc 1 "status, endpoint answers 403"
sink_status 503
run bash install.sh install "${FLAGS[@]}"; expect_rc 0 "install, endpoint answers 503 (warning only)"
expect_out "the collector keeps retrying" "install, endpoint answers 503 (warning only)"
run host-metrics status; expect_rc 1 "status, endpoint answers 503"
sink_status 200

echo "== node_exporter can't start (port taken)"
systemctl stop $NE_UNIT
run host-metrics status; expect_rc 1 "status, node_exporter stopped"
expect_out "$NE_UNIT: inactive" "status, node_exporter stopped"
systemd-run --quiet --unit hm-squatter python3 -m http.server 9109 --bind 127.0.0.1
sleep 1
run bash install.sh install "${FLAGS[@]}"; expect_rc 1 "install, port 9109 taken"
expect_out "the services aren't running" "install, port 9109 taken"
systemctl stop hm-squatter
run bash install.sh install "${FLAGS[@]}"; expect_rc 0 "install after the port is free"

echo "== uninstall"
run host-metrics uninstall; expect_rc 0 "uninstall"
expect_out "this server stops reporting" "uninstall"
for p in /usr/local/bin/host-metrics /usr/local/lib/host-metrics /etc/glueops/host-metrics.env \
    /etc/systemd/system/$NE_UNIT /etc/systemd/system/$OC_UNIT; do
    [ ! -e "$p" ] || fail "uninstall left $p"
done
[ -d /etc/glueops ] || fail "uninstall removed /etc/glueops, which other tools share"
! systemctl list-units --all --no-legend | grep -q host-metrics || fail "units still loaded after uninstall"
ok "nothing left; /etc/glueops kept"
run bash install.sh status; expect_rc 2 "status after uninstall"
run bash install.sh uninstall; expect_rc 0 "uninstall again"
expect_out "not installed" "uninstall again"

echo "== fetch, then an install that downloads nothing"
run bash install.sh fetch; expect_rc 0 "fetch"
[ "$(tail -n1 <<< "$OUT")" = "host-metrics: changed" ] || fail "fetch didn't print changed:"$'\n'"$OUT"
for p in /usr/local/bin/host-metrics /usr/local/lib/host-metrics/node_exporter /usr/local/lib/host-metrics/otelcol; do
    [ -x "$p" ] || fail "fetch didn't install $p"
done
for p in $ENV_FILE $OC_YAML /etc/systemd/system/$NE_UNIT /etc/systemd/system/$OC_UNIT; do
    [ ! -e "$p" ] || fail "fetch wrote $p"
done
ok "binaries and the CLI; no settings, config or units"
run bash install.sh fetch; expect_rc 0 "fetch again"
[ "$(tail -n1 <<< "$OUT")" = "host-metrics: unchanged" ] || fail "a second fetch didn't print unchanged:"$'\n'"$OUT"
# Only https_proxy: an http_proxy would also catch the http://127.0.0.1:9109 check.
offline=(env https_proxy=http://127.0.0.1:9 NO_PROXY=127.0.0.1)
run "${offline[@]}" curl -fsS -o /dev/null --max-time 10 https://github.com
[ "$RC" != 0 ] || fail "GitHub is reachable through the dead proxy: the offline check below would prove nothing"
ok "GitHub unreachable through the dead proxy"
: > "$SINK/log"
run "${offline[@]}" /usr/local/bin/host-metrics install "${FLAGS[@]}"; expect_rc 0 "install after fetch, GitHub unreachable"
[ "$(tail -n1 <<< "$OUT")" = "host-metrics: changed" ] || fail "install after fetch didn't print changed:"$'\n'"$OUT"
expect_out "endpoint accepts tenant 'test-tenant'" "install after fetch, GitHub unreachable"
grep -qx "PROBE tenant=test-tenant content_type=application/x-protobuf" "$SINK/log" || fail "no probe after fetch: $(cat "$SINK/log")"
ok "the endpoint got the probe"
run bash install.sh fetch; expect_rc 2 "fetch when installed"
expect_out "already installed; use install" "fetch when installed"
run host-metrics uninstall; expect_rc 0 "uninstall after fetch"

echo "ALL PASS"
