#!/usr/bin/env bash
# host-metrics: push this server's host metrics (node_exporter) over OTLP/HTTP to a GlueOps metrics endpoint.
#
#   sudo bash install.sh install --url https://<host>/v1/metrics --tenant <tenant> \
#       [--instance NAME] [--job NAME] [--site S] [--env E] [--role R] [--label KEY=VALUE ...]
#   sudo bash install.sh fetch      download the binaries and install this script, nothing else (image builds)
#   host-metrics status
#   host-metrics uninstall
#
# README.md has the details. Everything runs inside main, called on the last line.
set -euo pipefail

VERSION="0.0.2" # x-release-please-version

# Not 1.13.x: it stopped exporting TcpExt counters the dashboard reads (prometheus/node_exporter#3916).
NODE_EXPORTER_VERSION=1.12.1
NODE_EXPORTER_SHA256=b51d8a76aa2a9156a55d501aca6276fae09e262259a5e4e831d2c2222f084e63
OTELCOL_VERSION=0.166.0
OTELCOL_SHA256=b2feb1185c156dc9def40d800afe58977bc2c85b2560274147a4f631f3e0deda

ENV_FILE=/etc/glueops/host-metrics.env
LIB_DIR=/usr/local/lib/host-metrics
BIN=/usr/local/bin/host-metrics
NE_UNIT=host-metrics-node-exporter.service
OC_UNIT=host-metrics-otelcol.service
NE_ADDR=127.0.0.1:9109
# hostname -s values that more than one server is likely to have: their series would merge.
GENERIC_HOSTNAMES=" localhost ubuntu debian raspberrypi server host vm node "

URL_RE='^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._/-]*)?$'
VALUE_RE='^[A-Za-z0-9._-]{1,128}$'
LABEL_KEY_RE='^[a-z][a-z0-9_]{0,63}$'
# Set by the collector or the endpoint, or the flags of the same name.
RESERVED_KEYS=" job instance site env role tenant_id receive_replica le quantile "

say() { echo "host-metrics: $*"; }
warn() { echo "host-metrics: $*" >&2; }
die() { warn "$2"; exit "$1"; }

usage() {
    cat >&2 <<'EOF'
usage:
  install.sh install --url https://<host>/v1/metrics --tenant <tenant> [--instance NAME] [--job NAME]
                     [--site S] [--env E] [--role R] [--label KEY=VALUE ...]
  install.sh install                 re-run with the settings already in /etc/glueops/host-metrics.env
  install.sh fetch                   download the binaries and install host-metrics; no settings, no services
  host-metrics status
  host-metrics uninstall
EOF
    exit 2
}

# One setting from the env file, read rather than sourced: the file is data.
setting() {
    [ -r "$ENV_FILE" ] || return 0
    sed -n "s/^$1=//p" "$ENV_FILE" | head -n1
}

check_value() {
    [[ "$2" =~ $VALUE_RE ]] || die 2 "$1 must be 1-128 letters, digits, '.', '_' or '-' (got '$2')"
}

check_label() {
    [[ "$1" =~ $LABEL_KEY_RE ]] || die 2 "--label key must be a lowercase letter, then up to 63 lowercase letters, digits or '_' (got '$1')"
    case "$RESERVED_KEYS" in
        *" $1 "*) die 2 "--label $1 is reserved (use --$1 where there is one)" ;;
    esac
    check_value "--label $1" "$2"
}

# Validated as added, from flags or the env file. A repeated key keeps its first position and takes the last value.
add_label() {
    check_label "$1" "$2"
    [ -n "${EXTRA[$1]+set}" ] || EXTRA_KEYS+=("$1")
    EXTRA[$1]=$2
}

# Piped (curl | bash) there's no file to install as host-metrics, and a failed download would exit 0.
not_piped() {
    if [ ! -f "${BASH_SOURCE[0]}" ] || [ "${BASH_SOURCE[0]}" != "$0" ]; then
        die 2 "download install.sh and run it as a file (sudo bash install.sh install ...); see the README"
    fi
}

# $1 = systemd: also needs systemd (fetch doesn't: it runs at image build time and in plain containers).
preflight() {
    [ "$(id -u)" = 0 ] || die 2 "run as root (sudo)"
    [ "${1:-}" != systemd ] || [ -d /run/systemd/system ] || die 2 "needs systemd"
    [ "$(uname -m)" = x86_64 ] || die 2 "needs amd64 (x86_64), this is $(uname -m)"
    local c
    for c in curl tar sha256sum; do
        command -v "$c" > /dev/null || die 2 "needs $c"
    done
    [ "${1:-}" != systemd ] || command -v systemctl > /dev/null || die 2 "needs systemctl"
}

# Install a rendered file only when it differs; CHANGED says whether it did. Result in a variable, not the exit
# status: called in an `if` or `&&`, a function runs with set -e off and a failed install would go unnoticed.
put() {
    local src=$1 dest=$2 mode=$3
    CHANGED=0
    if [ -f "$dest" ] && cmp -s "$src" "$dest"; then
        rm -f "$src"
        return 0
    fi
    install -o root -g root -m "$mode" "$src" "$dest.new"
    mv -f "$dest.new" "$dest"
    rm -f "$src"
    CHANGED=1
}

have_binary() {
    [ -x "$LIB_DIR/$1" ] && [ "$(cat "$LIB_DIR/$1.tar.sha256" 2> /dev/null)" = "$2" ]
}

# Download and verify one pinned tarball, extracting the binary to $TMP/$name.
download() {
    local name=$1 url=$2 sha=$3 member=$4
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 10 "$url" -o "$TMP/$name.tar.gz" \
        || die 1 "couldn't download $url; nothing changed"
    echo "$sha  $TMP/$name.tar.gz" | sha256sum -c --quiet - \
        || die 1 "$name download doesn't match its pinned sha256; nothing changed"
    # The tarballs carry their build user's uid; never let it own a binary root runs.
    mkdir "$TMP/$name.d"
    tar -xzf "$TMP/$name.tar.gz" -C "$TMP/$name.d" --no-same-owner "$member"
    mv "$TMP/$name.d/$member" "$TMP/$name"
}

install_binary() {
    install -d -o root -g root -m 0755 "$LIB_DIR"
    install -o root -g root -m 0755 "$TMP/$1" "$LIB_DIR/$1.new"
    mv -f "$LIB_DIR/$1.new" "$LIB_DIR/$1"
    echo "$2" > "$LIB_DIR/$1.tar.sha256"
}

render_node_exporter_unit() {
    # A literal $ is $$ (systemd expands $VAR).
    cat <<'EOF'
# Written by host-metrics (https://github.com/GlueOps/host-metrics); re-running install overwrites it.
[Unit]
Description=host-metrics: node_exporter on 127.0.0.1:9109, read by host-metrics-otelcol
Documentation=https://github.com/GlueOps/host-metrics
After=network.target

[Service]
DynamicUser=yes
# Collectors are opt-in: the defaults add ~1,000 series, mostly per Docker veth, and expose MAC addresses and DMI
# serials. Only local disk filesystems: a network share's device is its remote address, and statfs can hang on it.
ExecStart=/usr/local/lib/host-metrics/node_exporter \
    --web.listen-address=127.0.0.1:9109 --web.disable-exporter-metrics \
    --collector.disable-defaults \
    --collector.cpu --no-collector.cpu.guest --collector.loadavg --collector.meminfo --collector.pressure \
    --collector.filesystem --collector.diskstats --collector.netdev --collector.stat --collector.filefd \
    --collector.uname --collector.os --collector.time --collector.timex \
    --collector.netstat --collector.sockstat --collector.conntrack \
    "--collector.netstat.fields=^(.*_(InErrors|InErrs)|Ip_Forwarding|Ip(6|Ext)_(InOctets|OutOctets)|Icmp6?_(InMsgs|OutMsgs)|TcpExt_(Listen.*|Syncookies.*|TCPSynRetrans|TCPTimeouts|TCPOFOQueue|TCPRcvQDrop)|Tcp_(ActiveOpens|InSegs|OutSegs|OutRsts|PassiveOpens|RetransSegs|CurrEstab)|Udp6?_(InDatagrams|OutDatagrams|NoPorts|RcvbufErrors|SndbufErrors)|Tcp_(EstabResets|AttemptFails)|TcpExt_(TCPAbortOn(Timeout|Data|Memory)|TCPMemoryPressures|PruneCalled|TCPBacklogDrop|TCPReqQFullDrop)|Ip_(InDiscards|OutNoRoutes))$$" \
    --collector.vmstat "--collector.vmstat.fields=^(oom_kill|pgmajfault|pswp(in|out))$$" \
    "--collector.filesystem.fs-types-include=^(ext[234]|xfs|btrfs|vfat)$$" \
    "--collector.netdev.device-exclude=^(lo|veth.*|br-.*|docker.*|cni.*|flannel.*)$$"
Restart=always
RestartSec=30s
# It must never be what tips a busy server over.
MemoryMax=64M
CPUQuota=10%
Nice=10
IOSchedulingClass=idle
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
PrivateDevices=yes
RestrictNamespaces=yes
RestrictRealtime=yes
LockPersonality=yes
SystemCallArchitectures=native
# timex reads the clock with adjtimex, which @system-service leaves out. netdev reads interfaces over netlink.
# No ProtectClock (it blocks adjtimex) and no ProtectProc=invisible (filesystem reads /proc/1/mountinfo).
SystemCallFilter=@system-service adjtimex
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK

[Install]
WantedBy=multi-user.target
EOF
}

render_otelcol_unit() {
    cat <<'EOF'
# Written by host-metrics (https://github.com/GlueOps/host-metrics); re-running install overwrites it.
[Unit]
Description=host-metrics: push node_exporter's metrics to the endpoint in /etc/glueops/host-metrics.env
Documentation=https://github.com/GlueOps/host-metrics
After=network-online.target host-metrics-node-exporter.service
Wants=network-online.target host-metrics-node-exporter.service

[Service]
DynamicUser=yes
ExecStart=/usr/local/lib/host-metrics/otelcol --config /usr/local/lib/host-metrics/otelcol.yaml
Restart=always
RestartSec=30s
Environment=GOMEMLIMIT=150MiB
MemoryMax=200M
CPUQuota=10%
Nice=10
IOSchedulingClass=idle
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
PrivateDevices=yes
RestrictNamespaces=yes
RestrictRealtime=yes
LockPersonality=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK

[Install]
WantedBy=multi-user.target
EOF
}

# Values are validated to [A-Za-z0-9._-] (and the URL to its regex), so single quotes need no escaping. Quoted, a
# value like 1.10, NULL or True reaches the endpoint as written instead of as a YAML number, null or boolean.
render_otelcol_config() {
    local labels="                instance: '$INSTANCE'"
    local k v
    for k in site env role; do
        v="${LABELS[$k]}"
        [ -z "$v" ] || labels+=$'\n'"                $k: '$v'"
    done
    # Keys quoted too: unquoted, a key like true or null isn't a string.
    for k in "${EXTRA_KEYS[@]}"; do
        labels+=$'\n'"                '$k': '${EXTRA[$k]}'"
    done
    cat <<EOF
# Written by host-metrics (https://github.com/GlueOps/host-metrics); re-running install overwrites it.
# Adapted from GlueOps/codespaces (developer-setup.sh, metrics.yaml).
receivers:
  prometheus:
    config:
      scrape_configs:
        - job_name: '$JOB'
          scrape_interval: 60s
          static_configs:
            - targets: ['$NE_ADDR']
              labels:
$labels
          metric_relabel_configs:
            # udev's disk serial, WWN and model, filesystem and LVM UUIDs; and timings nobody reads.
            - source_labels: [__name__]
              regex: node_disk_info|node_disk_filesystem_info|node_disk_device_mapper_info|node_scrape_collector_duration_seconds
              action: drop
            # Always 0 where there's nothing to read: kernels without IRQ pressure; conntrack without nf_conntrack or
            # /proc/net/stat/nf_conntrack (newer Ubuntu kernels), though its counts still arrive.
            - source_labels: [__name__, collector]
              regex: node_scrape_collector_success;(pressure|conntrack)
              action: drop
processors:
  # An instance without a port leaves server.port empty, which becomes target_info{server_port=""}: the
  # endpoint's storage rejects a series with an empty label. With all three deleted, no target_info is sent.
  transform:
    metric_statements:
      - delete_key(resource.attributes, "server.port")
      - delete_key(resource.attributes, "server.address")
      - delete_key(resource.attributes, "url.scheme")
exporters:
  otlp_http:
    metrics_endpoint: '$URL'
    headers:
      X-Scope-OrgID: '$TENANT'
    timeout: 10s
    # A refusal (400, 403, 413) is dropped at once and logged. A gateway error or no answer is retried, slowly so a
    # fleet doesn't hammer an endpoint that is coming back, for five minutes, then dropped.
    retry_on_failure:
      initial_interval: 30s
      max_interval: 2m
    # One at a time, so pushes held through an outage arrive oldest first: the endpoint's storage rejects a sample
    # older than one it already has.
    sending_queue:
      num_consumers: 1
      queue_size: 10
service:
  telemetry:
    logs:
      level: warn
      disable_stacktrace: true
    metrics:
      level: none
  pipelines:
    metrics:
      receivers: [prometheus]
      processors: [transform]
      exporters: [otlp_http]
EOF
}

render_env() {
    echo "# host-metrics settings, written by install.sh v$VERSION. Change them by re-running install with flags."
    echo "HOST_METRICS_URL=$URL"
    echo "HOST_METRICS_TENANT=$TENANT"
    echo "HOST_METRICS_INSTANCE=$INSTANCE"
    # Only when not the default, so a file without it still means host.
    [ "$JOB" = host ] || echo "HOST_METRICS_JOB=$JOB"
    local k
    for k in site env role; do
        [ -z "${LABELS[$k]}" ] || echo "HOST_METRICS_${k^^}=${LABELS[$k]}"
    done
    for k in "${EXTRA_KEYS[@]}"; do
        echo "HOST_METRICS_LABEL_$k=${EXTRA[$k]}"
    done
}

# POST an empty OTLP body with the tenant header. Prints the HTTP status, 000 when there's no answer.
probe() {
    curl -sS -o /dev/null -w '%{http_code}' --max-time 15 -X POST \
        -H 'Content-Type: application/x-protobuf' -H "X-Scope-OrgID: $2" --data-binary '' "$1" 2> /dev/null || true
}

# Explains a probe result. Returns 0 accepted, 1 refused (config is wrong), 2 unreachable or server error.
explain_probe() {
    local code=$1
    case "$code" in
        2??) say "endpoint accepts tenant '$TENANT'"; return 0 ;;
        403) warn "endpoint refused tenant '$TENANT' (403): it isn't on otel-http's allowlist"; return 1 ;;
        400) warn "endpoint answered 400: missing or empty tenant header"; return 1 ;;
        404 | 405) warn "endpoint answered $code: the URL must be the full https://<host>/v1/metrics"; return 1 ;;
        429) warn "endpoint is rate limiting (429); the collector keeps retrying"; return 2 ;;
        4??) warn "endpoint refused the push ($code)"; return 1 ;;
        000) warn "endpoint unreachable ($URL); the collector keeps retrying"; return 2 ;;
        *) warn "endpoint answered $code; the collector keeps retrying"; return 2 ;;
    esac
}

# Both services active and node_exporter answering, for 15s at most; then still active 3s later (a crash loop,
# e.g. a port someone else holds, shows up as not active).
wait_running() {
    for _ in $(seq 1 15); do
        if systemctl is-active --quiet "$NE_UNIT" && systemctl is-active --quiet "$OC_UNIT" \
            && curl -fsS -o /dev/null --max-time 2 "http://$NE_ADDR/metrics" 2> /dev/null; then
            sleep 3
            systemctl is-active --quiet "$NE_UNIT" && systemctl is-active --quiet "$OC_UNIT" && return 0
        fi
        sleep 1
    done
    return 1
}

parse_flags() {
    URL="" TENANT="" INSTANCE="" JOB=""
    declare -gA LABELS=([site]="" [env]="" [role]="")
    declare -gA EXTRA=()
    EXTRA_KEYS=()
    FLAGS_GIVEN=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --url | --tenant | --instance | --job | --site | --env | --role | --label)
                [ $# -ge 2 ] && [ -n "$2" ] || die 2 "$1 needs a value"
                case "$1" in
                    --url) URL=$2 ;;
                    --tenant) TENANT=$2 ;;
                    --instance) INSTANCE=$2 ;;
                    --job) JOB=$2 ;;
                    --label)
                        [[ "$2" == *=* ]] || die 2 "--label needs KEY=VALUE (got '$2')"
                        add_label "${2%%=*}" "${2#*=}"
                        ;;
                    *) LABELS[${1#--}]=$2 ;;
                esac
                FLAGS_GIVEN=1
                shift 2
                ;;
            -h | --help) usage ;;
            *) die 2 "unknown argument: $1 (see --help)" ;;
        esac
    done
}

# Fills URL, TENANT, INSTANCE and LABELS from the flags or, without flags, from the env file; validates them.
load_settings() {
    if [ "$FLAGS_GIVEN" = 0 ]; then
        [ -f "$ENV_FILE" ] || die 2 "no settings: pass --url and --tenant (no $ENV_FILE to reuse)"
        URL=$(setting HOST_METRICS_URL)
        TENANT=$(setting HOST_METRICS_TENANT)
        INSTANCE=$(setting HOST_METRICS_INSTANCE)
        local k
        for k in site env role; do LABELS[$k]=$(setting "HOST_METRICS_${k^^}"); done
        JOB=$(setting HOST_METRICS_JOB)
        local line
        while IFS= read -r line; do
            [[ "$line" == *=* ]] || die 2 "$ENV_FILE has a bad line: HOST_METRICS_LABEL_$line"
            add_label "${line%%=*}" "${line#*=}"
        done < <(sed -n 's/^HOST_METRICS_LABEL_//p' "$ENV_FILE")
    fi
    JOB=${JOB:-host}
    [ -n "$URL" ] || die 2 "--url is required"
    [ -n "$TENANT" ] || die 2 "--tenant is required"
    [[ "$URL" =~ $URL_RE ]] || die 2 "--url must be https://<host>[:port]/v1/metrics (got '$URL')"
    check_value --tenant "$TENANT"
    if [ -z "$INSTANCE" ]; then
        INSTANCE=$(hostname -s)
        case "$GENERIC_HOSTNAMES" in
            *" ${INSTANCE,,} "*) die 2 "hostname '$INSTANCE' is too generic to tell servers apart: pass --instance NAME" ;;
        esac
    fi
    check_value --instance "$INSTANCE"
    check_value --job "$JOB"
    local k
    for k in site env role; do
        [ -z "${LABELS[$k]}" ] || check_value "--$k" "${LABELS[$k]}"
    done
}

# Downloads whichever pinned binary isn't installed yet. Both downloads are verified before either binary is
# replaced: a half-done upgrade would leave a new binary on disk that a re-run sees as current, so its unit would
# never restart. NE_NEW/OC_NEW say which were replaced. Needs TMP.
get_binaries() {
    NE_NEW=0 OC_NEW=0
    if ! have_binary node_exporter "$NODE_EXPORTER_SHA256"; then
        download node_exporter \
            "https://github.com/prometheus/node_exporter/releases/download/v$NODE_EXPORTER_VERSION/node_exporter-$NODE_EXPORTER_VERSION.linux-amd64.tar.gz" \
            "$NODE_EXPORTER_SHA256" "node_exporter-$NODE_EXPORTER_VERSION.linux-amd64/node_exporter"
        NE_NEW=1
    fi
    if ! have_binary otelcol "$OTELCOL_SHA256"; then
        download otelcol \
            "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v$OTELCOL_VERSION/otelcol_${OTELCOL_VERSION}_linux_amd64.tar.gz" \
            "$OTELCOL_SHA256" otelcol
        OC_NEW=1
    fi
    if [ "$NE_NEW" = 1 ]; then install_binary node_exporter "$NODE_EXPORTER_SHA256"; fi
    if [ "$OC_NEW" = 1 ]; then install_binary otelcol "$OTELCOL_SHA256"; fi
}

cmd_install() {
    not_piped
    parse_flags "$@"
    preflight systemd
    local old_instance
    old_instance=$(setting HOST_METRICS_INSTANCE)
    load_settings

    TMP=$(mktemp -d)
    trap 'rm -rf "$TMP"' EXIT
    local changed=0 units_changed=0
    get_binaries
    local ne_changed=$NE_NEW oc_changed=$OC_NEW

    # Shared with other tools: create it, never change an existing one's mode or owner.
    [ -d /etc/glueops ] || install -d -o root -g root -m 0755 /etc/glueops
    render_node_exporter_unit > "$TMP/ne.service"
    put "$TMP/ne.service" "/etc/systemd/system/$NE_UNIT" 0644
    [ "$CHANGED" = 0 ] || { ne_changed=1; units_changed=1; }
    render_otelcol_unit > "$TMP/oc.service"
    put "$TMP/oc.service" "/etc/systemd/system/$OC_UNIT" 0644
    [ "$CHANGED" = 0 ] || { oc_changed=1; units_changed=1; }
    render_otelcol_config > "$TMP/otelcol.yaml"
    put "$TMP/otelcol.yaml" "$LIB_DIR/otelcol.yaml" 0644
    [ "$CHANGED" = 0 ] || oc_changed=1
    render_env > "$TMP/env"
    put "$TMP/env" "$ENV_FILE" 0644
    [ "$CHANGED" = 0 ] || changed=1
    cp "${BASH_SOURCE[0]}" "$TMP/self"
    put "$TMP/self" "$BIN" 0755
    [ "$CHANGED" = 0 ] || changed=1

    [ "$units_changed" = 0 ] || systemctl daemon-reload
    local u
    for u in "$NE_UNIT" "$OC_UNIT"; do
        systemctl is-enabled --quiet "$u" 2> /dev/null || { systemctl enable --quiet "$u"; changed=1; }
    done
    if [ "$ne_changed" = 1 ] || ! systemctl is-active --quiet "$NE_UNIT"; then
        systemctl restart "$NE_UNIT"
        changed=1
    fi
    if [ "$oc_changed" = 1 ] || ! systemctl is-active --quiet "$OC_UNIT"; then
        systemctl restart "$OC_UNIT"
        changed=1
    fi

    if [ -n "$old_instance" ] && [ "$old_instance" != "$INSTANCE" ]; then
        warn "instance changed from '$old_instance' to '$INSTANCE': HostSilent will fire for '$old_instance' for up to 24h unless silenced"
    fi

    local rc=0
    if wait_running; then
        say "running: node_exporter $NODE_EXPORTER_VERSION, otelcol $OTELCOL_VERSION, as instance=$INSTANCE tenant=$TENANT"
    else
        warn "the services aren't running; see journalctl -u $NE_UNIT -u $OC_UNIT"
        rc=1
    fi
    local p=0
    explain_probe "$(probe "$URL" "$TENANT")" || p=$?
    [ "$p" != 1 ] || rc=1

    if [ "$changed" = 1 ]; then say changed; else say unchanged; fi
    return "$rc"
}

# For image builds: binaries and the CLI only. A later install downloads nothing and does the rest.
cmd_fetch() {
    [ $# = 0 ] || usage
    not_piped
    preflight
    # Never swap binaries under running units: install restarts what changed, fetch doesn't.
    if [ -f "/etc/systemd/system/$NE_UNIT" ] || [ -f "/etc/systemd/system/$OC_UNIT" ]; then
        die 2 "already installed; use install"
    fi
    TMP=$(mktemp -d)
    trap 'rm -rf "$TMP"' EXIT
    local changed=0
    get_binaries
    [ "$NE_NEW$OC_NEW" = 00 ] || changed=1
    cp "${BASH_SOURCE[0]}" "$TMP/self"
    put "$TMP/self" "$BIN" 0755
    [ "$CHANGED" = 0 ] || changed=1
    say "fetched node_exporter $NODE_EXPORTER_VERSION, otelcol $OTELCOL_VERSION and $BIN; run host-metrics install to start"
    if [ "$changed" = 1 ]; then say changed; else say unchanged; fi
}

cmd_status() {
    [ $# = 0 ] || usage
    if [ ! -f "$ENV_FILE" ] || [ ! -f "/etc/systemd/system/$NE_UNIT" ]; then
        die 2 "not installed"
    fi
    parse_flags
    load_settings
    local rc=0 u
    say "version $VERSION (node_exporter $NODE_EXPORTER_VERSION, otelcol $OTELCOL_VERSION)"
    say "job=$JOB instance=$INSTANCE tenant=$TENANT url=$URL"
    local labels="" k
    for k in site env role; do
        [ -z "${LABELS[$k]}" ] || labels+=" $k=${LABELS[$k]}"
    done
    for k in "${EXTRA_KEYS[@]}"; do labels+=" $k=${EXTRA[$k]}"; done
    [ -z "$labels" ] || say "labels:$labels"
    for u in "$NE_UNIT" "$OC_UNIT"; do
        if systemctl is-active --quiet "$u"; then say "$u: active"; else
            warn "$u: $(systemctl is-active "$u" 2> /dev/null || true) (journalctl -u $u)"
            rc=1
        fi
    done
    if curl -fsS -o /dev/null --max-time 5 "http://$NE_ADDR/metrics" 2> /dev/null; then
        say "node_exporter answers on $NE_ADDR"
    else
        warn "node_exporter doesn't answer on $NE_ADDR"
        rc=1
    fi
    explain_probe "$(probe "$URL" "$TENANT")" || rc=1
    return "$rc"
}

cmd_uninstall() {
    [ $# = 0 ] || usage
    preflight systemd
    local found=0 u
    for u in "$NE_UNIT" "$OC_UNIT"; do
        if [ -f "/etc/systemd/system/$u" ]; then
            found=1
            systemctl disable --now --quiet "$u" 2> /dev/null || true
            rm -f "/etc/systemd/system/$u"
        fi
    done
    [ ! -e "$LIB_DIR" ] && [ ! -e "$ENV_FILE" ] && [ ! -e "$BIN" ] || found=1
    rm -rf "$LIB_DIR"
    rm -f "$ENV_FILE" "$BIN"
    if [ "$found" = 0 ]; then
        say "not installed"
        say unchanged
        return 0
    fi
    systemctl daemon-reload
    systemctl reset-failed "$NE_UNIT" "$OC_UNIT" 2> /dev/null || true
    say "removed. HostSilent will fire for this server for up to 24h unless silenced."
    say changed
}

main() {
    umask 022
    export LC_ALL=C
    local cmd=${1:-}
    [ $# = 0 ] || shift
    case "$cmd" in
        install) cmd_install "$@" ;;
        fetch) cmd_fetch "$@" ;;
        status) cmd_status "$@" ;;
        uninstall) cmd_uninstall "$@" ;;
        *) usage ;;
    esac
}

main "$@"
