#!/usr/bin/env bash
# Runs every check, all in Docker: shellcheck, VERSION vs the release-please manifest, then tests/run-inside.sh in a
# real systemd container per supported distro, in parallel. Needs docker and the network (the installer downloads
# its pinned binaries from GitHub). Logs per distro go to a temp dir, printed for any that fail.
set -euo pipefail
cd "$(dirname "$0")/.."

DISTROS=(
    debian-12=debian:12@sha256:1d04200c2ece1d4d75a2a6f8e11ebce7d86a2ae28b34bb2c9cbb3ee9f4953e75
    debian-13=debian:13@sha256:3cda3ca472ce45507a5109c6a3907093e24d9ae67d55954c9a07a45665dafba2
    ubuntu-22-04=ubuntu:22.04@sha256:b000e69a50ff940390233025e7a337fb8469b509e2334fa4d018ac30f3e18cdb
    ubuntu-24-04=ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b
    ubuntu-26-04=ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db
)
SHELLCHECK=koalaman/shellcheck:v0.10.0@sha256:2097951f02e735b613f4a34de20c40f937a6c8f18ecb170612c88c34517221fb

echo "== VERSION matches .release-please-manifest.json"
version=$(sed -n 's/^VERSION="\(.*\)" # x-release-please-version$/\1/p' install.sh)
manifest=$(sed -n 's/^ *"\." *: *"\(.*\)".*/\1/p' .release-please-manifest.json)
[ -n "$version" ] && [ "$version" = "$manifest" ] || { echo "  FAIL: install.sh VERSION '$version', manifest '$manifest'" >&2; exit 1; }
echo "  ok   $version"

echo "== shellcheck"
# Piped in, not bind-mounted: the Docker daemon may not see this path (devcontainers).
for f in install.sh hack/test.sh tests/run-inside.sh; do
    docker run --rm -i "$SHELLCHECK" -S warning -s bash - < "$f" || { echo "  FAIL: shellcheck $f" >&2; exit 1; }
done
echo "  ok   install.sh hack/test.sh tests/run-inside.sh"

run_id="hm-test-$$-$RANDOM"
logs=$(mktemp -d)
containers=()
cleanup() {
    [ "${#containers[@]}" = 0 ] || docker rm -f "${containers[@]}" > /dev/null 2>&1 || true
    for d in "${DISTROS[@]}"; do docker rmi -f "$run_id-${d%%=*}" > /dev/null 2>&1 || true; done
    rm -rf "$logs"
}
trap cleanup EXIT

echo "== build the systemd images (parallel)"
pids=()
for d in "${DISTROS[@]}"; do
    name=${d%%=*} base=${d#*=}
    docker build --progress=plain --build-arg "BASE=$base" -t "$run_id-$name" tests > "$logs/$name.build" 2>&1 &
    pids+=($!)
done
# Wait for every build before failing, or builds still running would tag images after cleanup.
build_failed=0
for i in "${!pids[@]}"; do
    name=${DISTROS[$i]%%=*}
    wait "${pids[$i]}" || { echo "  FAIL: build $name:" >&2; cat "$logs/$name.build" >&2; build_failed=1; }
done
[ "$build_failed" = 0 ] || exit 1
echo "  ok   ${#DISTROS[@]} images"

echo "== run tests/run-inside.sh per distro (parallel; a few minutes)"
pids=()
for d in "${DISTROS[@]}"; do
    name=${d%%=*}
    # Private cgroup namespace: systemd gets its own cgroup root, and nothing touches the host's tree.
    docker run -d --name "$run_id-$name" --hostname "hm-test-${name//-/}" --privileged --cgroupns=private \
        --tmpfs /run --tmpfs /run/lock "$run_id-$name" > /dev/null
    containers+=("$run_id-$name")
    docker cp . "$run_id-$name:/src" > /dev/null
    docker exec "$run_id-$name" bash /src/tests/run-inside.sh > "$logs/$name.log" 2>&1 &
    pids+=($!)
done
failed=()
for i in "${!pids[@]}"; do
    name=${DISTROS[$i]%%=*}
    if wait "${pids[$i]}"; then echo "  ok   $name"; else failed+=("$name"); echo "  FAIL $name"; fi
done
[ "${#failed[@]}" = 0 ] || {
    for name in "${failed[@]}"; do
        echo "---- $name" >&2
        cat "$logs/$name.log" >&2
    done
    exit 1
}
echo "ALL PASS"
