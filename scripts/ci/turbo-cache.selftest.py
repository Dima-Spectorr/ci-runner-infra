#!/usr/bin/env python3
"""Self-test for the host's Turborepo remote cache server.

Two properties, and only one of them is about speed.

THE SECURITY ONE: nothing a job sends may become something a later build reads.
A host runs pull-request code, and a build artifact is a tarball the next build
unpacks into its output tree and reports as its own result — so a PUT that
reached the store, or the local disk copy, or even the process's own memory
between requests, would let one pull request hand every later build in that
repository its output. The tests below drive real PUTs and then assert the store
was never called and the disk holds nothing.

THE CORRECTNESS ONE: the shapes turbo actually sends have to work, because every
way this server can be subtly wrong presents as "the cache is enabled and the
build is slow", which is exactly the failure that hid on IntegrateIT for weeks.
`status` must answer without a token or turbo disables the cache for the whole
run; a bad hash must not reach the object name; a miss must be a 404 and not a
500.

No network and no GCP identity: the store fetch is stubbed, so this runs on a
GitHub-hosted runner.
"""

import importlib.util
import io
import os
import pathlib
import shutil
import sys
import tempfile
import urllib.parse

DISK = tempfile.mkdtemp(prefix="turbo-selftest-")

os.environ["CI_TURBO_BUCKET"] = "example-ci-cache"
os.environ["CI_TURBO_PREFIX"] = "turbo/acme/widgets/"
os.environ["CI_TURBO_TOKEN"] = "host-token"
os.environ["CI_TURBO_DISK_DIR"] = DISK
os.environ["CI_TURBO_MAX_ARTIFACT_BYTES"] = "1024"
# The run overlay is configured exactly as the host pool configures it.
os.environ["CI_TURBO_RUN_PREFIX"] = "turbo-run/acme/widgets/"
os.environ["CI_TURBO_RUN_AUDIENCE"] = "ci-turbo-cache"
os.environ["CI_TURBO_RUN_REPOSITORY"] = "Acme/Widgets"

SERVER = (
    pathlib.Path(__file__).resolve().parents[2]
    / "modules"
    / "ci-runner-host-pool"
    / "scripts"
    / "turbo-cache-server.py"
)

spec = importlib.util.spec_from_file_location("turbo", SERVER)
turbo = importlib.util.module_from_spec(spec)
spec.loader.exec_module(turbo)

# The store, stubbed at the connection. Every request it is asked for is
# recorded, so a test can assert not only what came back but that nothing was
# asked for at all — and every connection opened is counted, so a test can
# assert one keep-alive connection served many artifacts.
STORE = {"turbo/acme/widgets/deadbeef": b"ARTIFACT-BYTES"}
ASKED = []
UPLOADS = []  # (object name, ifGenerationMatch) of every upload the server made
OPENED = []  # every FakeConn ever created
# Per-object faults, keyed by object name:
#   "cut"       the body stops short of its Content-Length (http.client raises)
#   "short"     the body ends cleanly but short of its Content-Length
#   "chunked"   no Content-Length at all
#   "status:N"  the store answers HTTP N
FAULTS = {}
# The next request on a REUSED connection fails as a store-closed keep-alive does.
STALE_NEXT = []


class FakeResp:
    def __init__(self, status, body, length, cut=False):
        self.status = status
        self._body = io.BytesIO(body)
        self._length = length
        self._cut = cut
        self.will_close = False

    def getheader(self, name, default=None):
        if name.lower() == "content-length" and self._length is not None:
            return str(self._length)
        return default

    def read(self, n=None):
        chunk = self._body.read(n) if n else self._body.read()
        if not chunk and self._cut:
            raise turbo.http.client.IncompleteRead(b"", 10)
        return chunk


class FakeConn:
    def __init__(self):
        self.closed = False
        self.used = 0
        OPENED.append(self)

    def request(self, method, url, body=None, headers=None):
        if self.closed:
            raise AssertionError("a closed connection was lent again")
        if method == "POST":
            return self._upload(url, body, headers or {})
        if method != "GET":
            raise AssertionError("the server used %s against the store" % method)
        if not url.startswith(turbo.STORE_PATH):
            raise AssertionError("the server reached something other than the store: %s" % url)
        if (headers or {}).get("Authorization") != "Bearer HOST-TOKEN":
            raise AssertionError("a store request without the host token: %r" % headers)
        self.used += 1
        if self.used > 1 and STALE_NEXT:
            STALE_NEXT.pop()
            raise turbo.http.client.RemoteDisconnected("closed by peer")
        self._url = url

    def _upload(self, url, body, headers):
        """The store's media upload: create-only when ifGenerationMatch=0."""
        if not url.startswith("/upload" + turbo.STORE_PATH):
            raise AssertionError("an upload to something other than the store: %s" % url)
        if headers.get("Authorization") != "Bearer HOST-TOKEN":
            raise AssertionError("an upload without the host token: %r" % headers)
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
        name = query["name"][0]
        data = b"".join(body) if body is not None else b""
        UPLOADS.append((name, query.get("ifGenerationMatch", [""])[0]))
        if query.get("ifGenerationMatch") == ["0"] and name in STORE:
            self._resp = FakeResp(412, b"precondition", 12)
        else:
            STORE[name] = data
            self._resp = FakeResp(200, b"{}", 2)
        self._url = None

    def getresponse(self):
        if self._url is None:
            return self._resp
        name = self._url.split("/o/")[1].split("?")[0].replace("%2F", "/")
        ASKED.append(name)
        fault = FAULTS.get(name, "")
        if fault.startswith("status:"):
            return FakeResp(int(fault[7:]), b"error", 5)
        if name not in STORE:
            return FakeResp(404, b"Not Found", 9)
        data = STORE[name]
        if fault == "cut":
            return FakeResp(200, data[: len(data) // 2], len(data), cut=True)
        if fault == "short":
            return FakeResp(200, data[: len(data) // 2], len(data))
        if fault == "chunked":
            return FakeResp(200, data, None)
        return FakeResp(200, data, len(data))

    def close(self):
        self.closed = True


turbo._new_store_connection = FakeConn
turbo._host_token = lambda: "HOST-TOKEN"
# Small enough that every artifact below crosses several chunks, so the
# streaming loops are exercised rather than satisfied by one read.
turbo.CHUNK = 4


class FakeHandler(turbo.Handler):
    """Drives the real handlers, file serving included, without a socket."""

    def __init__(self, path, headers=None, body=b""):
        self.path = path
        base = {"Authorization": "Bearer host-token"}
        if headers is not None:
            base = headers
        if body:
            base = dict(base, **{"Content-Length": str(len(body))})
        self.headers = base
        self.status = None
        self.sent = {}
        self.rfile = io.BytesIO(body)
        self.wfile = io.BytesIO()
        self.close_connection = False

    def send_response(self, code, *a):
        self.status = code

    def send_header(self, name, value):
        self.sent[name] = value

    def end_headers(self):
        pass

    def log_message(self, *a):
        pass

    # The stdlib's parse_request sets `command` before it dispatches; a handler
    # driven without a socket has to say which verb it is serving, or the
    # server cannot tell a HEAD from a GET.
    def do_GET(self):  # noqa: N802
        self.command = "GET"
        super().do_GET()

    def do_HEAD(self):  # noqa: N802
        self.command = "HEAD"
        super().do_HEAD()

    def do_PUT(self):  # noqa: N802
        self.command = "PUT"
        super().do_PUT()

    def do_POST(self):  # noqa: N802
        self.command = "POST"
        super().do_POST()

    @property
    def body(self):
        return self.wfile.getvalue()


def call(method, path, headers=None, body=b""):
    h = FakeHandler(path, headers, body)
    getattr(h, "do_" + method)()
    return h.status, h.body


def leftovers():
    return [n for n in os.listdir(DISK) if n.endswith(".tmp")]


failures = []


def check(name, cond, detail=""):
    if cond:
        print("ok   - %s" % name)
    else:
        print("FAIL - %s %s" % (name, detail))
        failures.append(name)


# 1. status, and it answers WITHOUT a token. A 401 here is not a strict server,
#    it is a server that turns the cache off for the whole run — the client asks
#    this once and believes the answer.
status, body = call("GET", "/v8/artifacts/status", headers={})
check(
    "status is enabled and needs no token",
    status == 200 and b"enabled" in body,
    "status=%s body=%r" % (status, body),
)

# 2. A hit, and then the same hit again without touching the store: the second
#    slot to need an artifact is the case the local copy exists for.
status, body = call("GET", "/v8/artifacts/deadbeef")
check("a stored artifact is served", status == 200 and body == b"ARTIFACT-BYTES", body)
before = len(ASKED)
status, body = call("GET", "/v8/artifacts/deadbeef")
check(
    "the second read comes off local disk, not the store",
    status == 200 and body == b"ARTIFACT-BYTES" and len(ASKED) == before,
    "asked=%r" % ASKED,
)

# 3. A miss is a 404, cheaply. Turbo builds the task; a 500 here would be
#    reported as a cache error and disable the cache for the rest of the run.
status, _ = call("GET", "/v8/artifacts/0123456789abcdef")
check("an artifact the warmer has not published is a 404", status == 404)

# 4. THE ONE THAT MATTERS. A job uploads; nothing reaches the store, nothing
#    reaches the disk, and a later read of that hash is still a miss.
opened_before, asked_before = len(OPENED), len(ASKED)
status, _ = call("PUT", "/v8/artifacts/cafebabe", body=b"POISONED-ARTIFACT")
check("an upload is accepted so turbo does not warn per artifact", status == 202)
check(
    "an upload reaches neither the store nor the disk",
    len(OPENED) == opened_before
    and len(ASKED) == asked_before
    and not os.path.exists(os.path.join(DISK, "cafebabe")),
    "asked=%r" % ASKED[asked_before:],
)
status, _ = call("GET", "/v8/artifacts/cafebabe")
check("what a job uploaded is not readable by the next build", status == 404)

# 5. The body of a discarded upload is drained. Left unread it sits at the head
#    of the next request on a keep-alive connection, and turbo reports a
#    protocol error for an artifact it never sent.
h = FakeHandler("/v8/artifacts/cafebabe", body=b"x" * 4096)
h.do_PUT()
check("the discarded upload's body is consumed", h.rfile.read() == b"")

# 5b. A CHUNKED upload carries no Content-Length, so there is no framed body to
#     drain and the only safe answer is to stop reusing the connection. Reading
#     the raw chunk framing as if it were the body is what would leave the
#     connection one frame out of step — a protocol error reported against
#     whatever request came next.
h = FakeHandler(
    "/v8/artifacts/cafebabe",
    headers={"Authorization": "Bearer host-token", "Transfer-Encoding": "chunked"},
    body=b"1000\r\n" + b"x" * 4096 + b"\r\n0\r\n\r\n",
)
h.close_connection = False
h.do_PUT()
check(
    "a chunked upload is answered and the connection is not reused",
    h.status == 202 and h.close_connection,
    "status=%s close=%r" % (h.status, h.close_connection),
)

# 6. Hash shapes. The hash is the only thing that reaches an object name and a
#    file path, so a traversal must be refused before either.
for name, path in [
    ("dot-segment", "/v8/artifacts/../../etc/passwd"),
    ("percent-encoded slash", "/v8/artifacts/a%2F..%2Fb"),
    ("empty hash", "/v8/artifacts/"),
]:
    asked_before = len(ASKED)
    status, _ = call("GET", path)
    check(
        "refused before it reaches the store: %s" % name,
        status in (400, 404) and len(ASKED) == asked_before,
        "status=%s asked=%r" % (status, ASKED[asked_before:]),
    )

# 7. Every read is confined to this repository's prefix — the same boundary the
#    IAM condition states, asserted here so a bug in this file cannot rely on
#    the grant to catch it.
check(
    "every object asked for is under the configured prefix",
    all(n.startswith("turbo/acme/widgets/") for n in ASKED),
    "asked=%r" % ASKED,
)

# 8. A token from some other cache reads nothing. Not the boundary — the port is
#    REJECTed off-host — but the difference between a clear failure and a
#    workflow silently reading a cache it did not mean to.
status, _ = call("GET", "/v8/artifacts/deadbeef", headers={"Authorization": "Bearer someone-elses"})
check("an unknown token is refused", status == 401)

# 9. The size bound holds even when the store lies about Content-Length: a
#    chunked response has none at all, and the bytes still must not land.
STORE["turbo/acme/widgets/huge"] = b"z" * 5000
status, _ = call("GET", "/v8/artifacts/huge")
check(
    "an artifact over the bound is a miss, and is not kept",
    status == 404 and not os.path.exists(os.path.join(DISK, "huge")),
)

# 10. Telemetry is answered. Turbo treats a non-2xx from this endpoint as a
#     cache error, which is a red herring in a log that is otherwise fine.
status, _ = call("POST", "/v8/artifacts/events", body=b"[]")
check("cache events are answered", status == 200)

# 11. ONE keep-alive connection serves many artifacts. A new TLS connection per
#     artifact is a handshake for each of the hundreds one build replays.
for i in range(5):
    STORE["turbo/acme/widgets/pool%d" % i] = b"P%d" % i * 10
opened_before = len(OPENED)
results = [call("GET", "/v8/artifacts/pool%d" % i) for i in range(5)]
check(
    "sequential store fetches reuse one pooled connection",
    all(s == 200 for s, _ in results) and len(OPENED) - opened_before <= 1,
    "opened=%d" % (len(OPENED) - opened_before),
)

# 12. The served response carries the artifact's true length and its whole body,
#     streamed in chunks (CHUNK is 4 bytes here); HEAD carries the length alone.
STORE["turbo/acme/widgets/multi"] = bytes(range(256)) * 3
h = FakeHandler("/v8/artifacts/multi")
h.do_GET()
check(
    "a multi-chunk artifact is served whole under its exact Content-Length",
    h.status == 200
    and h.body == STORE["turbo/acme/widgets/multi"]
    and h.sent.get("Content-Length") == str(len(STORE["turbo/acme/widgets/multi"])),
    "status=%s len=%d sent=%r" % (h.status, len(h.body), h.sent),
)
h = FakeHandler("/v8/artifacts/multi")
h.do_HEAD()
check(
    "HEAD answers the length with no body",
    h.status == 200 and h.body == b"" and h.sent.get("Content-Length") == "768",
    "sent=%r body=%r" % (h.sent, h.body[:16]),
)

# 13. A body the store cuts off mid-stream is a MISS, never a smaller artifact:
#     nothing is kept, no temporary file is left, and the connection that
#     carried it is closed rather than lent to the next request.
for fault in ("cut", "short"):
    name = "turbo/acme/widgets/" + fault
    STORE[name] = b"y" * 200
    FAULTS[name] = fault
    opened_before = len(OPENED)
    status, body = call("GET", "/v8/artifacts/" + fault)
    conn = OPENED[-1]
    check(
        "a %s body is a miss, is not kept, and its connection is dropped" % fault,
        status == 404
        and not os.path.exists(os.path.join(DISK, fault))
        and not leftovers()
        and conn.closed
        and conn not in turbo._pool._idle,
        "status=%s tmp=%r closed=%r" % (status, leftovers(), conn.closed),
    )

# 14. No Content-Length at all: complete bodies are kept, oversize ones are not.
STORE["turbo/acme/widgets/chunk1"] = b"c" * 100
FAULTS["turbo/acme/widgets/chunk1"] = "chunked"
status, body = call("GET", "/v8/artifacts/chunk1")
check("a complete chunked response is served", status == 200 and body == b"c" * 100)
STORE["turbo/acme/widgets/chunk2"] = b"c" * 5000
FAULTS["turbo/acme/widgets/chunk2"] = "chunked"
status, _ = call("GET", "/v8/artifacts/chunk2")
check(
    "a chunked response over the bound is a miss and leaves nothing",
    status == 404 and not os.path.exists(os.path.join(DISK, "chunk2")) and not leftovers(),
)

# 15. A pooled connection the store already closed is retried once on a fresh
#     one: a stale keep-alive must not turn a stored artifact into a miss.
STORE["turbo/acme/widgets/stale"] = b"S" * 40
STORE["turbo/acme/widgets/warm15"] = b"w"
call("GET", "/v8/artifacts/warm15")  # a store fetch: leaves an idle, used connection
STALE_NEXT.append(True)
status, body = call("GET", "/v8/artifacts/stale")
check(
    "a stale pooled connection is replaced, not reported as a miss",
    status == 200 and body == b"S" * 40 and not STALE_NEXT,
    "status=%s stale-left=%r" % (status, STALE_NEXT),
)

# 16. A store error other than 403/404 is a miss, not a 500 turbo would treat as
#     a broken cache.
STORE["turbo/acme/widgets/err"] = b"e"
FAULTS["turbo/acme/widgets/err"] = "status:503"
status, _ = call("GET", "/v8/artifacts/err")
check("a store 503 is a miss", status == 404)

# 17. Every connection kept idle is one whose last response was read to its end:
#     none is closed, and the pool never holds more than its bound.
check(
    "the pool holds only open connections, within its bound",
    all(not c.closed for c in turbo._pool._idle) and len(turbo._pool._idle) <= 16,
)

# --- THE RUN OVERLAY -------------------------------------------------------------
#
# A job holding a valid GitHub OIDC token for run X stores and re-reads under run
# X's prefix; nothing else writes anything. Keys are generated here and the JWKS
# is stubbed, so this needs no network.

import base64  # noqa: E402
import hashlib  # noqa: E402
import json  # noqa: E402
import random  # noqa: E402
import time  # noqa: E402

_rng = random.Random(30339)


def _probable_prime(bits):
    small = [p for p in range(3, 2000, 2) if all(p % q for q in range(3, int(p**0.5) + 1, 2))]
    while True:
        c = _rng.getrandbits(bits) | (1 << (bits - 1)) | (1 << (bits - 2)) | 1
        if any(c % p == 0 for p in small):
            continue
        d, r = c - 1, 0
        while d % 2 == 0:
            d //= 2
            r += 1
        for _ in range(20):
            a = _rng.randrange(2, c - 2)
            x = pow(a, d, c)
            if x in (1, c - 1):
                continue
            for _ in range(r - 1):
                x = pow(x, 2, c)
                if x == c - 1:
                    break
            else:
                break
        else:
            return c


def _keypair():
    e = 65537
    while True:
        p, q = _probable_prime(1024), _probable_prime(1024)
        phi = (p - 1) * (q - 1)
        if p != q and phi % e and (p * q).bit_length() == 2048:
            return p * q, e, pow(e, -1, phi)


N, E, D = _keypair()
N2, E2, D2 = _keypair()  # a key GitHub never published


def _b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _sign(signing_input, n, d):
    k = (n.bit_length() + 7) // 8
    t = turbo._SHA256_DIGESTINFO + hashlib.sha256(signing_input).digest()
    em = b"\x00\x01" + b"\xff" * (k - len(t) - 3) + b"\x00" + t
    return pow(int.from_bytes(em, "big"), d, n).to_bytes(k, "big")


NOW = int(time.time())


def token(run_id="111", attempt="1", key=(N, D), alg="RS256", kid="k1", **over):
    claims = {
        "iss": "https://token.actions.githubusercontent.com",
        "aud": "ci-turbo-cache",
        "repository": "acme/widgets",
        "run_id": run_id,
        "run_attempt": attempt,
        "event_name": "pull_request",
        "iat": NOW - 10,
        "nbf": NOW - 10,
        "exp": NOW + 300,
    }
    claims.update(over)
    head = _b64(json.dumps({"alg": alg, "kid": kid, "typ": "JWT"}).encode())
    body = _b64(json.dumps(claims).encode())
    signing_input = (head + "." + body).encode()
    return head + "." + body + "." + _b64(_sign(signing_input, *key))


JWKS_CALLS = []


def _fake_jwks():
    JWKS_CALLS.append(1)
    return {"k1": (N, E)}


turbo._fetch_jwks = _fake_jwks
turbo._jwks["fetched_at"] = 0.0


def bearer(tok):
    return {"Authorization": "Bearer " + tok}


def disk_names():
    return sorted(os.listdir(DISK))


RUN_X = token("111", "1")
RUN_Y = token("222", "1")
RUN_X_RETRY = token("111", "2")

# 18. A valid token's upload is STORED, under its own run prefix, create-only.
disk_before = disk_names()
status, _ = call("PUT", "/v8/artifacts/aa11", headers=bearer(RUN_X), body=b"RUN-X-OUTPUT")
check(
    "a verified run upload is stored under turbo-run/<repo>/<run_id>-<attempt>/ create-only",
    status == 202
    and STORE.get("turbo-run/acme/widgets/111-1/aa11") == b"RUN-X-OUTPUT"
    and UPLOADS[-1] == ("turbo-run/acme/widgets/111-1/aa11", "0"),
    "status=%s uploads=%r" % (status, UPLOADS[-1:]),
)
check("the upload left nothing on disk", disk_names() == disk_before, disk_names())

# 19. The same run reads it back; the shared disk cache never holds it.
status, body = call("GET", "/v8/artifacts/aa11", headers=bearer(RUN_X))
check("run X reads its own artifact", status == 200 and body == b"RUN-X-OUTPUT", (status, body))
check(
    "a run artifact never lands in the hash-keyed disk cache, nor leaves a temp file",
    not os.path.exists(os.path.join(DISK, "aa11")) and disk_names() == disk_before,
    disk_names(),
)
h = FakeHandler("/v8/artifacts/aa11", headers=bearer(RUN_X))
h.do_HEAD()
check("HEAD on a run artifact answers its length", h.status == 200 and h.sent.get("Content-Length") == "12")

# 20. Run Y, a retry of X (another attempt), the host token and no token all miss it.
for label, hdrs in [
    ("run Y", bearer(RUN_Y)),
    ("run X attempt 2", bearer(RUN_X_RETRY)),
    ("the shared host token", {"Authorization": "Bearer host-token"}),
]:
    status, _ = call("GET", "/v8/artifacts/aa11", headers=hdrs)
    check("%s cannot read run X's artifact" % label, status == 404, status)

# 21. Tokens that must store NOTHING — and still get a 202, never a 4xx.
uploads_before, store_before = len(UPLOADS), dict(STORE)
tampered = RUN_X.split(".")
tampered[1] = _b64(json.dumps({**json.loads(turbo._b64url(tampered[1])), "run_id": "222"}).encode())
no_event = token()
_parts = no_event.split(".")
_claims = json.loads(turbo._b64url(_parts[1]))
del _claims["event_name"]
_body = _b64(json.dumps(_claims).encode())
no_event = _parts[0] + "." + _body + "." + _b64(_sign((_parts[0] + "." + _body).encode(), N, D))
bad_tokens = {
    "61 s past exp (leeway is 60 s clock skew only)": token(exp=NOW - 61),
    "expired hours ago": token(exp=NOW - 6 * 3600),
    "pull_request_target event": token(event_name="pull_request_target"),
    "workflow_run event": token(event_name="workflow_run"),
    "event not in the allow-list": token(event_name="issue_comment"),
    "no event_name claim": no_event,
    "not yet valid": token(nbf=NOW + 3600),
    "wrong audience": token(aud="sts.amazonaws.com"),
    "wrong repository": token(repository="acme/other"),
    "wrong issuer": token(iss="https://evil.example"),
    "unpublished key": token(key=(N2, D2)),
    "unknown kid": token(kid="k9"),
    "alg none": token(alg="none"),
    "claims tampered after signing": ".".join(tampered),
    "non-numeric run id": token(run_id="../222"),
    "garbage": "eyJ.not.a-token",
}
for label, tok in bad_tokens.items():
    status, _ = call("PUT", "/v8/artifacts/dd44", headers=bearer(tok), body=b"POISON")
    check("%s: 202 and nothing stored" % label, status == 202, status)
check(
    "no rejected token reached the store",
    len(UPLOADS) == uploads_before and STORE == store_before,
    UPLOADS[uploads_before:],
)
reasons = {k for k in turbo.STATS if k.startswith("write-refused:")}
check(
    "every refusal is counted with its reason",
    {"write-refused:expired", "write-refused:bad-audience", "write-refused:wrong-repository",
     "write-refused:bad-signature", "write-refused:bad-issuer", "write-refused:bad-alg",
     "write-refused:unknown-kid", "write-refused:not-yet-valid", "write-refused:bad-run-id",
     "write-refused:event-not-allowed"} <= reasons,
    sorted(reasons),
)
check(
    "the leeway is clock skew only, and the never-events are never allowed",
    turbo.RUN_TOKEN_LEEWAY == 60
    and "pull_request_target" not in turbo.RUN_EVENTS
    and "workflow_run" not in turbo.RUN_EVENTS
    and {"pull_request", "push"} <= turbo.RUN_EVENTS,
    (turbo.RUN_TOKEN_LEEWAY, sorted(turbo.RUN_EVENTS)),
)
# Every accepted event still works: push and schedule tokens store.
for ev, h_ in (("push", "ab01"), ("schedule", "ab02")):
    status, _ = call("PUT", "/v8/artifacts/" + h_, headers=bearer(token("333", "1", event_name=ev)), body=b"OK")
    check("a %s run's upload is stored" % ev, "turbo-run/acme/widgets/333-1/" + h_ in STORE)
# A pull_request_target token cannot READ a run prefix either.
STORE["turbo-run/acme/widgets/111-1/ab03"] = b"PRIVILEGED-RUN"
status, _ = call("GET", "/v8/artifacts/ab03", headers=bearer(token(event_name="pull_request_target")))
check("a pull_request_target token reads no run prefix", status == 404)

# 22. Nothing the client sends can steer the object name: not the path, not the
#     query, not a header. The name comes from the signed claims alone.
uploads_before = len(UPLOADS)
for path in ("/v8/artifacts/../222-1/ee55", "/v8/artifacts/turbo-run%2Facme%2Fwidgets%2F222-1%2Fee55"):
    status, _ = call("PUT", path, headers=bearer(RUN_X), body=b"ESCAPE")
    check("a traversal path is refused: %s" % path, status == 202 and len(UPLOADS) == uploads_before)
status, _ = call(
    "PUT",
    "/v8/artifacts/ee55?run=222-1&name=turbo/acme/widgets/ee55",
    headers=dict(bearer(RUN_X), **{"X-Run-Id": "222", "X-Object-Name": "turbo/acme/widgets/ee55"}),
    body=b"STEER",
)
check(
    "query and headers do not move the object: it lands under run X only",
    status == 202
    and UPLOADS[-1][0] == "turbo-run/acme/widgets/111-1/ee55"
    and "turbo/acme/widgets/ee55" not in STORE
    and "turbo-run/acme/widgets/222-1/ee55" not in STORE,
    UPLOADS[-1:],
)
check(
    "every upload ever made is under the run prefix, create-only",
    all(n.startswith(("turbo-run/acme/widgets/111-1/", "turbo-run/acme/widgets/333-1/")) and g == "0" for n, g in UPLOADS),
    UPLOADS,
)

# 23. An entry is never replaced, and the refusal is counted.
status, _ = call("PUT", "/v8/artifacts/aa11", headers=bearer(RUN_X), body=b"SECOND-WRITE")
check(
    "an overwrite is refused by the store precondition",
    status == 202
    and STORE["turbo-run/acme/widgets/111-1/aa11"] == b"RUN-X-OUTPUT"
    and turbo.STATS.get("write-refused:exists") == 1,
    turbo.STATS,
)

# 24. Trusted is preferred: a run entry can fill a gap, never shadow the warmer.
STORE["turbo/acme/widgets/cc33"] = b"TRUSTED"
STORE["turbo-run/acme/widgets/111-1/cc33"] = b"RUN-SHADOW"
status, body = call("GET", "/v8/artifacts/cc33", headers=bearer(RUN_X))
check("the trusted entry wins over the run's", status == 200 and body == b"TRUSTED", body)

# 25. A token that does not verify still READS the trusted prefix (a 401 would
#     turn turbo's cache off for the run) but reaches no run prefix.
expired_x = token(exp=NOW - turbo.RUN_TOKEN_LEEWAY - 60)
status, body = call("GET", "/v8/artifacts/deadbeef", headers=bearer(expired_x))
check("an unverified token still reads trusted entries", status == 200 and body == b"ARTIFACT-BYTES")
status, _ = call("GET", "/v8/artifacts/aa11", headers=bearer(expired_x))
check("an unverified token reads no run prefix", status == 404)

# 26. Writes without a body length, chunked, oversize, or under the host token
#     are refused and the connection stays framed.
uploads_before = len(UPLOADS)
h = FakeHandler(
    "/v8/artifacts/ff66",
    headers=dict(bearer(RUN_X), **{"Transfer-Encoding": "chunked"}),
    body=b"5\r\nhello\r\n0\r\n\r\n",
)
h.do_PUT()
check("a chunked run upload is refused and the connection closed", h.status == 202 and h.close_connection)
status, _ = call("PUT", "/v8/artifacts/ff67", headers=bearer(RUN_X), body=b"z" * 5000)
check("an oversize run upload is refused", status == 202 and len(UPLOADS) == uploads_before)
h = FakeHandler("/v8/artifacts/ff68", headers=bearer(RUN_X), body=b"z" * 5000)
h.do_PUT()
check("a refused upload's body is still drained", h.rfile.read() == b"")

# 27. The per-run counters a consumer reads to prove sharing, scoped by token.
status, body = call("GET", "/v8/ci/run-stats", headers=bearer(RUN_X))
stats = json.loads(body) if status == 200 else {}
check(
    "run X's counters show its stored writes and run hits",
    stats.get("run") == "111-1"
    and stats["counters"].get("run-write-stored", 0) >= 2
    and stats["counters"].get("run-hit", 0) >= 1,
    body,
)
status, body = call("GET", "/v8/ci/run-stats", headers=bearer(RUN_Y))
check("run Y sees only its own (empty) counters", status == 200 and json.loads(body)["counters"].get("run-hit", 0) == 0, body)
status, _ = call("GET", "/v8/ci/run-stats")
check("the host token gets no run counters", status == 404)

# 28. A forged-kid stream does not become a stream of JWKS fetches.
calls_before = len(JWKS_CALLS)
for _ in range(5):
    call("PUT", "/v8/artifacts/gg77", headers=bearer(token(kid="forged")), body=b"x")
check("unknown kids refresh the key set at most once a minute", len(JWKS_CALLS) - calls_before <= 1)

# 29. KEEP-ALIVE: one handler instance serves every request on a connection.
#     Driven through the REAL stdlib request loop (handle -> handle_one_request
#     -> parse_request), not FakeHandler, because the bug is in how the stdlib
#     reuses the instance: a verdict cached on it would let the first request's
#     token authorise every later request on the same connection — past its
#     `exp`, and over a different (or absent) bearer.


class _FakeSocket:
    """Enough of a socket for StreamRequestHandler: rfile from bytes, wfile to a sink."""

    def __init__(self, data):
        self._data = data
        self.sent = bytearray()

    def makefile(self, mode, *a, **k):
        assert "r" in mode
        return io.BytesIO(self._data)

    def sendall(self, b):
        self.sent += b


def _raw_put(hash_, tok, body):
    head = "PUT /v8/artifacts/%s HTTP/1.1\r\nHost: x\r\nContent-Length: %d\r\n" % (hash_, len(body))
    if tok:
        head += "Authorization: Bearer %s\r\n" % tok
    return head.encode() + b"\r\n" + body


def keepalive(*requests):
    """Run the requests on ONE connection through ONE real handler instance."""
    sock = _FakeSocket(b"".join(requests))
    handlers = []
    real_init = turbo.Handler.__init__

    class Counting(turbo.Handler):
        def __init__(self, *a, **k):
            handlers.append(self)
            real_init(self, *a, **k)

        def log_message(self, *a):
            pass

    Counting(sock, ("127.0.0.1", 0), None)
    return sock, handlers


expired_on_conn = token("444", "1", exp=NOW - 61)
sock, handlers = keepalive(
    _raw_put("ka01", token("444", "1"), b"FIRST"),
    _raw_put("ka02", expired_on_conn, b"SECOND-EXPIRED"),
    _raw_put("ka03", "", b"THIRD-NO-TOKEN"),
    _raw_put("ka04", "host-token", b"FOURTH-HOST-TOKEN"),
)
check("the keep-alive requests ran on ONE handler instance", len(handlers) == 1, len(handlers))
check(
    "keep-alive: all four requests were answered 202",
    bytes(sock.sent).count(b"HTTP/1.1 202") == 4,
    bytes(sock.sent)[:400],
)
check("keep-alive: the first (valid) request is stored", STORE.get("turbo-run/acme/widgets/444-1/ka01") == b"FIRST")
check(
    "keep-alive: a later expired / absent / host bearer on the same connection stores nothing",
    not any(k.endswith(("/ka02", "/ka03", "/ka04")) for k in STORE),
    sorted(k for k in STORE if "/ka0" in k),
)

# A DIFFERENT valid bearer on the same connection is honoured as itself, not as
# the first one: run 555's upload lands under 555, never under 444.
sock, handlers = keepalive(
    _raw_put("kb01", token("444", "1"), b"RUN-444"),
    _raw_put("kb02", token("555", "1"), b"RUN-555"),
)
check(
    "keep-alive: a second, different token is verified on its own and names its own run",
    len(handlers) == 1
    and STORE.get("turbo-run/acme/widgets/444-1/kb01") == b"RUN-444"
    and STORE.get("turbo-run/acme/widgets/555-1/kb02") == b"RUN-555"
    and "turbo-run/acme/widgets/444-1/kb02" not in STORE,
    sorted(k for k in STORE if "/kb0" in k),
)

# 30. A HEAD answer is headers ONLY, whatever it says (#1855). Turbo checks every
#     task with a HEAD and most of them miss; a miss that carried its JSON body
#     left those bytes on the keep-alive connection, where the client read them
#     as the start of the NEXT response and stalled until its timeout — 5-66 s
#     dry runs, in ~30 s steps, for one unchanged graph.
#
#     Driven through a REAL server on a real socket: a stub that only records
#     wfile would pass while the wire is mis-framed. The client is a keep-alive
#     client the way turbo's is — ONE receive buffer for the whole connection —
#     because http.client opens a fresh buffered reader per response and may
#     swallow stray bytes with the HEAD's, which makes the defect pass or fail
#     on packet timing. Here every byte after the HEAD's blank line must be the
#     GET's status line, so a body sent on a HEAD fails every time.
#
#     Each case is a HEAD then a GET on ONE connection, and the GET must parse
#     as the artifact, at once. The four non-file answers (status, miss, bad
#     hash, refused token) are every `_json` path a HEAD reaches; the hit is the
#     `_send_file` path, kept as the control.
import http.client
import socket
import threading
import time

STORE["turbo/acme/widgets/headka01"] = b"HEAD-KEEPALIVE-ARTIFACT"
srv = turbo.ThreadingHTTPServer(("127.0.0.1", 0), turbo.Handler)
srv.daemon_threads = True
_quiet = turbo.Handler.log_message
turbo.Handler.log_message = lambda self, *a: None
threading.Thread(target=srv.serve_forever, daemon=True).start()
PORT = srv.server_address[1]
HOST_AUTH = {"Authorization": "Bearer host-token"}


def _request(method, path, headers):
    lines = ["%s %s HTTP/1.1" % (method, path), "Host: 127.0.0.1"]
    lines += ["%s: %s" % kv for kv in headers.items()]
    return ("\r\n".join(lines) + "\r\n\r\n").encode()


class _Wire:
    """One connection, one receive buffer: the framing a keep-alive client sees."""

    def __init__(self):
        self.sock = socket.create_connection(("127.0.0.1", PORT), timeout=3)
        self.buf = b""

    def _fill(self, need):
        while not need(self.buf):
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("closed with %r unread" % self.buf[:80])
            self.buf += chunk

    def head_block(self):
        """Status line + headers of the next response, consumed; (status, headers)."""
        self._fill(lambda b: b"\r\n\r\n" in b)
        block, self.buf = self.buf.split(b"\r\n\r\n", 1)
        first, *rest = block.decode("latin-1").split("\r\n")
        if not first.startswith("HTTP/1.1 "):
            raise ValueError("response does not start with a status line: %r" % first[:80])
        hdrs = {k.strip().lower(): v.strip() for k, v in (h.split(":", 1) for h in rest)}
        return int(first.split()[1]), hdrs

    def body(self, length):
        self._fill(lambda b: len(b) >= length)
        out, self.buf = self.buf[:length], self.buf[length:]
        return out


for label, head_path, head_headers, head_status in [
    ("status", "/v8/artifacts/status", {}, 200),
    ("miss", "/v8/artifacts/nosuchhash01", HOST_AUTH, 404),
    ("bad hash", "/v8/artifacts/bad.hash", HOST_AUTH, 400),
    ("refused token", "/v8/artifacts/headka01", {"Authorization": "Bearer someone-else"}, 401),
    ("hit", "/v8/artifacts/headka01", HOST_AUTH, 200),
]:
    wire = _Wire()
    try:
        wire.sock.sendall(_request("HEAD", head_path, head_headers))
        s1, _ = wire.head_block()  # a HEAD answer ends here: no body is read
        started = time.monotonic()
        wire.sock.sendall(_request("GET", "/v8/artifacts/headka01", HOST_AUTH))
        s2, h2 = wire.head_block()
        got = wire.body(int(h2.get("content-length", "0")))
        elapsed = time.monotonic() - started
        outcome = (s1, s2, got, wire.buf, round(elapsed, 2))
    except Exception as exc:  # noqa: BLE001 - a desynced wire fails here
        outcome = ("raised", exc.__class__.__name__, str(exc)[:120], None, None)
    finally:
        wire.sock.close()
    check(
        "keep-alive: HEAD %s (%d) sends no body; the next GET on the SAME connection is the artifact, at once"
        % (label, head_status),
        outcome[:4] == (head_status, 200, b"HEAD-KEEPALIVE-ARTIFACT", b"") and outcome[4] < 1.0,
        outcome,
    )

# HEAD still states the length the GET would carry (RFC 9110 8.6), on the wire.
conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=3)
try:
    conn.request("GET", "/v8/artifacts/nosuchhash02", headers=HOST_AUTH)
    g = conn.getresponse()
    get_len, get_body = g.getheader("Content-Length"), g.read()
    conn.request("HEAD", "/v8/artifacts/nosuchhash02", headers=HOST_AUTH)
    hd = conn.getresponse()
    head_len = hd.getheader("Content-Length")
    hd.read()
    lens = (get_len, head_len, len(get_body))
except Exception as exc:  # noqa: BLE001
    lens = ("raised", exc.__class__.__name__)
finally:
    conn.close()
check(
    "HEAD on a miss declares the GET's Content-Length",
    lens[0] not in (None, "raised") and lens[0] == lens[1] and str(lens[2]) == lens[0],
    lens,
)

srv.shutdown()
srv.server_close()
turbo.Handler.log_message = _quiet

shutil.rmtree(DISK, ignore_errors=True)
sys.exit(1 if failures else 0)
