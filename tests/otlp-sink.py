"""A stand-in for otel-http: prints one line per OTLP/HTTP POST it receives. Adapted from GlueOps/codespaces.

  python3 otlp-sink.py PORT CERT KEY STATUS_FILE INSTANCE [LABEL_KEY,...]

Answers with the HTTP status in STATUS_FILE (read per request, so a test can switch it). An empty body (the
installer's probe) prints a PROBE line; anything else a POST line of checks that tests/run-inside.sh asserts on: the job
(service.name) and each LABEL_KEY's values, comma-separated ("none" when absent), and yes/no for the rest.
"""
import gzip
import http.server
import ssl
import sys

PORT, CERT, KEY, STATUS_FILE, INSTANCE = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
LABEL_KEYS = sys.argv[6].split(",") if len(sys.argv) > 6 and sys.argv[6] else []


def yn(flag):
    return "yes" if flag else "no"


def values(attrs, key):
    return ",".join(sorted(v for k, v in attrs if k == key)) or "none"


def fields(buf):
    """Protobuf wire fields of one message as (number, bytes) for length-delimited ones; None if it doesn't parse."""
    out, i = [], 0
    try:
        while i < len(buf):
            tag, i = varint(buf, i)
            kind = tag & 7
            if kind == 0:
                _, i = varint(buf, i)
            elif kind == 1:
                i += 8
            elif kind == 5:
                i += 4
            elif kind == 2:
                n, i = varint(buf, i)
                if i + n > len(buf):
                    return None
                out.append((tag >> 3, buf[i:i + n]))
                i += n
            else:
                return None
        return out if i == len(buf) else None
    except IndexError:
        return None


def varint(buf, i):
    shift = value = 0
    while True:
        b = buf[i]
        i += 1
        value |= (b & 0x7F) << shift
        if b < 0x80:
            return value, i
        shift += 7


def string_attrs(buf, found):
    """Every KeyValue{key, value: AnyValue{string_value}} anywhere in the message, in whatever field order."""
    fs = fields(buf)
    if not fs:
        return found
    d = dict(fs)
    if set(d) == {1, 2}:
        inner = fields(d[2])
        if inner and len(inner) == 1 and inner[0][0] == 1:
            try:
                found.add((d[1].decode(), inner[0][1].decode()))
            except UnicodeDecodeError:
                pass
    for _, sub in fs:
        string_attrs(sub, found)
    return found


class Sink(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        tenant = self.headers.get("X-Scope-OrgID")
        if not body:
            print("PROBE tenant=%s content_type=%s" % (tenant, self.headers.get("Content-Type")), flush=True)
        else:
            encoding = self.headers.get("Content-Encoding", "none")
            raw = gzip.decompress(body) if encoding == "gzip" else body
            attrs = string_attrs(raw, set())
            print(
                "POST %s tenant=%s encoding=%s job=%s instance=%s site=%s env=%s role=%s up=%s cpu=%s target_attrs=%s disk_ids=%s%s"
                % (
                    self.path,
                    tenant,
                    encoding,
                    values(attrs, "service.name"),
                    yn(("service.instance.id", INSTANCE) in attrs),
                    yn(("site", "site-label-check") in attrs),
                    yn(("env", "env-label-check") in attrs),
                    yn(("role", "role-label-check") in attrs),
                    # Metric.name is field 1: tag 0x0a, length 2.
                    yn(b"\x0a\x02up" in raw),
                    yn(b"node_cpu_seconds_total" in raw),
                    yn(any(a in raw for a in (b"server.port", b"server.address", b"url.scheme"))),
                    yn(b"node_disk_info" in raw or b"node_disk_filesystem_info" in raw),
                    "".join(" label.%s=%s" % (k, values(attrs, k)) for k in LABEL_KEYS),
                ),
                flush=True,
            )
        with open(STATUS_FILE) as f:
            status = int(f.read().strip() or 200)
        self.send_response(status)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", int(PORT)), Sink)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(CERT, KEY)
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
