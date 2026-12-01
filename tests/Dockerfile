# A systemd test box: the base image plus systemd as PID 1, and what tests/run-inside.sh needs (curl for the
# installer; python3 and openssl for the stand-in endpoint). hack/test.sh passes BASE as a digest-pinned image.
# Ubuntu images use Canonical's mirror in AWS: archive.ubuntu.com/security.ubuntu.com have had outages that broke CI.
# The masks: privileged, these units would write the Docker host's kernel settings (sysctl, binfmt) and put a
# getty on its tty1.
ARG BASE
FROM ${BASE}
RUN for f in /etc/apt/sources.list /etc/apt/sources.list.d/ubuntu.sources; do \
        if [ -f "$f" ]; then \
            sed -i -E 's#http://(archive|security)\.ubuntu\.com/ubuntu#http://us-east-1.ec2.archive.ubuntu.com/ubuntu#g' "$f"; \
        fi; \
    done \
    && apt-get -o Acquire::Retries=5 update -qq \
    && DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install -y -qq --no-install-recommends \
        systemd systemd-sysv dbus curl ca-certificates python3 openssl \
    && rm -rf /var/lib/apt/lists/* \
    && systemctl mask getty.target systemd-sysctl.service systemd-binfmt.service proc-sys-fs-binfmt_misc.automount
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
