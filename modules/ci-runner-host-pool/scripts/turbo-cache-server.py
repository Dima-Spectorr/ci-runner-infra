#!/usr/bin/env python3
"""Turborepo remote cache — served by the host, so a repository configures nothing.

WHY THIS EXISTS

A remote build cache is the single largest win left for the monorepos on this
fleet (docs/ci-optimization-catalog.md, 4.4): it dedupes work ACROSS pull
requests, where a path filter only ever helps within one. IntegrateIT built one
by hand — `gcloud storage cp` inside its own workflow, against its own bucket,
with its own credentials — and that arrangement is exactly what failed silently
for weeks: the workflow authenticated nowhere, picked up a credential another
job had left in the shared home, and ran with a permanently cold cache while
every run looked green (README.md, and 4b in the catalog).

The lesson is not "fix that workflow". It is that a cache which every repository
wires up by hand is a cache every repository can wire up wrong, invisibly. So
the fleet serves it: the host runs this, points every slot at it through
TURBO_API/TURBO_TOKEN, and a repository adds NOTHING to its workflows. There is
no per-repo bucket, no per-repo credential, and nothing for a repository to
forget to renew.

WHAT IT IS NOT: A WRITE PATH FOR JOB CODE

This server is READ-ONLY against the shared store, and that is the whole
security argument rather than a limitation to be lifted later.

A host executes pull-request code. If a job could write into a cache that later
jobs read, then one pull request would hand build output to every later build in
that repository — the same channel the per-slot cache copy closes within a host
(host-pool README) and the snapshot bucket's read-only host grant closes across
hosts (cache-bucket README), re-opened one layer up and with a much better
delivery mechanism: a Turborepo artifact is a tarball that is unpacked straight
into the next build's output directories and then EXECUTED as that build's
result. A fork's first run would own every subsequent build.

So the write side belongs, as it does for the dependency snapshot, to an
identity that never runs pull-request code: the cache warmer builds the default
branch on a schedule and publishes the artifacts. This host reads what the
warmer wrote and nothing else.

A PUT from a job is therefore accepted and discarded — 202, body drained, stored
nowhere in the trusted store (the run overlay below keeps a verified run's own
uploads in a separate, run-scoped namespace no other run reads). Not refused: `turbo` reports an upload failure as a warning per
artifact, and a build that produces two hundred of them turns a working cache
into a log that reads like a broken one. That was the observable which hid the
IntegrateIT fault for weeks, and reproducing it here would be a poor trade for
strictness nothing acts on. What a job may believe about its own uploads costs
nothing; what a job may hand the next build is everything.

THE DISK CACHE IS A COPY OF THE STORE, NEVER OF A JOB

A host that has served one build already has the bytes. Reading them from GCS
again, for every slot, on every run, is the cross-region-hydrate cost this fleet
already refuses elsewhere. So a fetched artifact is kept on local disk, root
owned, and served from there next time.

It holds only what came OUT of the trusted store, keyed by the hash the store
served it under. Nothing a job PUT reaches it, so the local copy can never be
the difference between what one pull request built and what the next one runs.

THE RUN OVERLAY: ONE RUN'S SHARDS SHARE, AND NOBODY ELSE SEES IT

The test shards of one workflow run all build the same packages, and the
trusted store only holds what the warmer built from the default branch — so a
pull request's own changed packages were rebuilt by every shard. The overlay
lets shard 1's output reach shard 2 of the SAME run without touching the trusted
store (IntegrateIT #30339):

  * A PUT is STORED only when its bearer is a GitHub Actions OIDC token that
    verifies — RS256 against GitHub's published keys, the issuer, the audience
    this host was configured with, the time window (60 s clock skew, no more),
    `repository` equal to the repository this host serves, and `event_name` in
    the configured allow-list (never pull_request_target or workflow_run). The object name is
    `<run prefix><run_id>-<run_attempt>/<hash>`, built from the token's signed
    claims and nothing the client chose, and it is created with
    ifGenerationMatch=0 so an existing entry is never replaced.
  * Every other PUT is exactly what it was: drained, 202, stored nowhere.
    Never a 4xx — the reasons in the read-only section above still hold.
  * A read tries the trusted prefix FIRST, and only on a miss — and only for a
    caller whose token verifies — that caller's OWN run prefix. A token names
    exactly one run, so no request can reach another run's entries.
  * A run artifact is never kept on the shared disk copy: it is spooled to an
    anonymous temporary file that is unlinked as soon as it is open, so the
    hash-keyed disk cache above still holds only trusted bytes.

The storage service enforces the same split: the host's write grant is
create-only and conditioned on the run prefix, the trusted prefix stays
read-only, and the bucket deletes run objects after two days.

The overlay is on only where all three of CI_TURBO_RUN_PREFIX,
CI_TURBO_RUN_AUDIENCE and CI_TURBO_RUN_REPOSITORY are set — the host pool sets
them, the cache warmer does not, so the warmer's server stays write-free.
"""

import base64
import errno
import hashlib
import hmac
import http.client
import json
import os
import re
import ssl
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MD_ROOT = "http://169.254.169.254/computeMetadata/v1/"
MD_HEADERS = {"Metadata-Flavor": "Google"}
STORE_HOST = "storage.googleapis.com"
STORE_PATH = "/storage/v1/b/"
# Artifacts move through this process in pieces of this size, in both
# directions, so memory per request is one chunk whatever the artifact weighs.
CHUNK = 1024 * 1024

BUCKET = os.environ.get("CI_TURBO_BUCKET", "").strip()
# Trailing slash included by the caller. The prefix is what confines this host
# to its own repository's artifacts, and it is also what the IAM condition on
# the host's read grant names — two statements of the same boundary, one of
# which is enforced by the storage service even if this file is wrong.
PREFIX = os.environ.get("CI_TURBO_PREFIX", "").strip()
BIND_HOST = os.environ.get("CI_TURBO_HOST", "127.0.0.1")
BIND_PORT = int(os.environ.get("CI_TURBO_PORT", "8082"))
TOKEN = os.environ.get("CI_TURBO_TOKEN", "").strip()
DISK_DIR = os.environ.get("CI_TURBO_DISK_DIR", "/var/lib/ci-turbo-cache")
DISK_BUDGET = int(os.environ.get("CI_TURBO_DISK_BUDGET_BYTES", str(8 * 1024**3)))
MAX_ARTIFACT = int(os.environ.get("CI_TURBO_MAX_ARTIFACT_BYTES", str(512 * 1024**2)))

# A Turborepo artifact is named by the hash of its inputs, and that name is the
# only thing this server ever puts into a URL or a file path. Anything outside
# this alphabet is refused before it is used, so neither `..` nor a slash nor a
# percent-encoded one can reach the object name or the disk path.
HASH_RE = re.compile(r"^[A-Za-z0-9_-]{1,128}$")

# --- the run overlay's configuration (see the header) ---------------------------
OIDC_ISSUER = "https://token.actions.githubusercontent.com"
OIDC_JWKS_URL = OIDC_ISSUER + "/.well-known/jwks"
# `turbo-run/<owner>/<repo>/`, trailing slash included — the same string the IAM
# condition on the host's create grant names.
RUN_PREFIX = os.environ.get("CI_TURBO_RUN_PREFIX", "").strip()
RUN_AUDIENCE = os.environ.get("CI_TURBO_RUN_AUDIENCE", "").strip()
RUN_REPOSITORY = os.environ.get("CI_TURBO_RUN_REPOSITORY", "").strip().lower()
# `exp` is honoured with clock-skew leeway only, and that is not configurable:
# a longer window is a leaked token replayable for that long. A consumer mints a
# FRESH token immediately before each step that uses it. A step that outlives
# the token simply stops getting stored writes for its tail — its reads of the
# trusted prefix still work (an unverified token reads like any slot) — and the
# expiry is never extended to cover it.
CLOCK_SKEW = 60
RUN_TOKEN_LEEWAY = CLOCK_SKEW
# The workflow events whose runs may use the overlay. A token's `event_name`
# must be in this list or the request is read-only ("event-not-allowed").
# `pull_request_target` and `workflow_run` are excluded by design: both run with
# the BASE repository's privileges while commonly executing untrusted code, so a
# write there could poison that privileged run's own later jobs through its run
# prefix. The host pool passes this list from a module variable that refuses
# those two; an empty or absent setting means this safe default, never "any".
DEFAULT_RUN_EVENTS = "pull_request,push,merge_group,workflow_dispatch,schedule"
_NEVER_EVENTS = {"pull_request_target", "workflow_run"}
RUN_EVENTS = frozenset(
    e.strip()
    for e in (os.environ.get("CI_TURBO_RUN_EVENTS", "").strip() or DEFAULT_RUN_EVENTS).split(",")
    if e.strip() and e.strip() not in _NEVER_EVENTS
)
RUN_PREFIX_RE = re.compile(r"^turbo-run/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/$")
RUN_ENABLED = bool(
    RUN_PREFIX_RE.match(RUN_PREFIX) and RUN_AUDIENCE and "/" in RUN_REPOSITORY
)
# run_id and run_attempt are decimal numbers in GitHub's claims; anything else is
# refused before it can become part of an object name.
RUN_NUM_RE = re.compile(r"^[0-9]{1,20}$")
MAX_JWT_BYTES = 16 * 1024

_token_lock = threading.Lock()
_token = {"value": None, "expires_at": 0.0}
_disk_lock = threading.Lock()


def _host_token():
    """The HOST identity's access token, held only inside this root process.

    Job code cannot obtain it: the slot namespaces REJECT the metadata server
    (host-startup.sh, setup_slot_networking), and this token never leaves this
    process — it is not in argv, and /proc of a root process is unreadable to a
    slot under hidepid=2.
    """
    now = time.time()
    with _token_lock:
        if _token["value"] and now < _token["expires_at"]:
            return _token["value"]

    req = urllib.request.Request(
        MD_ROOT + "instance/service-accounts/default/token", headers=MD_HEADERS
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        out = json.loads(resp.read())

    # Re-mint five minutes early, for the same reason the job broker does: a
    # token that expires between the check and the call fails a fetch that had
    # no other reason to fail, and a cache miss is indistinguishable from one.
    ttl = max(int(out.get("expires_in", 3600)) - 300, 60)
    with _token_lock:
        _token["value"] = out["access_token"]
        _token["expires_at"] = time.time() + ttl
    return out["access_token"]


# --- GitHub Actions OIDC verification (stdlib only) ------------------------------
#
# No `cryptography` / `jwt` package: this file runs on every host image and in
# the warmer's build image, and neither ships one. RS256 verification is a
# modular exponentiation and a byte comparison, which the stdlib does.

# DER prefix of a SHA-256 DigestInfo (RFC 8017, 9.2 note 1).
_SHA256_DIGESTINFO = bytes.fromhex("3031300d060960864801650304020105000420")
_jwks_lock = threading.Lock()
_jwks = {"keys": {}, "fetched_at": 0.0}
# A token naming an unknown kid triggers a refresh, but at most this often: a
# stream of forged kids must not turn into a stream of requests to GitHub.
JWKS_MIN_REFRESH = 60
JWKS_MAX_AGE = 3600


def _b64url(data):
    if isinstance(data, str):
        data = data.encode("ascii")
    return base64.urlsafe_b64decode(data + b"=" * (-len(data) % 4))


def _fetch_jwks():
    """{kid: (n, e)} from GitHub's published keys. Replaced in the self-test."""
    req = urllib.request.Request(OIDC_JWKS_URL, headers={"Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=10, context=ssl.create_default_context()) as resp:
        doc = json.loads(resp.read(1024 * 1024))
    keys = {}
    for k in doc.get("keys", []):
        if k.get("kty") != "RSA" or not isinstance(k.get("kid"), str):
            continue
        try:
            keys[k["kid"]] = (
                int.from_bytes(_b64url(k["n"]), "big"),
                int.from_bytes(_b64url(k["e"]), "big"),
            )
        except (KeyError, ValueError, TypeError):
            continue
    return keys


def _jwk(kid):
    """The (n, e) for kid, refreshing the cached set when it is stale or lacks kid."""
    now = time.time()
    with _jwks_lock:
        keys, fetched_at = _jwks["keys"], _jwks["fetched_at"]
    fresh = now - fetched_at < JWKS_MAX_AGE
    if kid in keys and fresh:
        return keys[kid]
    if now - fetched_at < JWKS_MIN_REFRESH:
        return keys.get(kid)
    try:
        new = _fetch_jwks()
    except Exception as exc:  # noqa: BLE001 - an unverifiable token, never a crash
        sys.stderr.write("[ci-turbo-cache] jwks fetch failed: %s\n" % exc.__class__.__name__)
        with _jwks_lock:
            _jwks["fetched_at"] = now  # rate-limit the retry too
        return keys.get(kid)
    with _jwks_lock:
        _jwks["keys"], _jwks["fetched_at"] = new, now
    return new.get(kid)


def _rs256_ok(signing_input, signature, n, e):
    """RSASSA-PKCS1-v1_5 / SHA-256 verification (RFC 8017, 8.2.2)."""
    k = (n.bit_length() + 7) // 8
    if len(signature) != k or k < 256:  # under 2048 bits is not a key we accept
        return False
    s = int.from_bytes(signature, "big")
    if s >= n:
        return False
    em = pow(s, e, n).to_bytes(k, "big")
    t = _SHA256_DIGESTINFO + hashlib.sha256(signing_input).digest()
    if k < len(t) + 11:
        return False
    expected = b"\x00\x01" + b"\xff" * (k - len(t) - 3) + b"\x00" + t
    return hmac.compare_digest(em, expected)


def looks_like_jwt(token):
    return token.count(".") == 2 and token.startswith("eyJ")


def verify_run_token(token, now=None):
    """(run_key, None) for a token that may use the run overlay, else (None, reason).

    The reason is a short fixed word for the log; nothing from the token itself
    is ever logged.
    """
    if not RUN_ENABLED:
        return None, "run-overlay-off"
    if not token:
        return None, "no-token"
    if len(token) > MAX_JWT_BYTES or not looks_like_jwt(token):
        return None, "not-a-jwt"
    now = time.time() if now is None else now
    head_b64, body_b64, sig_b64 = token.split(".")
    try:
        header = json.loads(_b64url(head_b64))
        claims = json.loads(_b64url(body_b64))
        signature = _b64url(sig_b64)
    except (ValueError, TypeError):
        return None, "malformed"
    if not isinstance(header, dict) or not isinstance(claims, dict):
        return None, "malformed"
    if header.get("alg") != "RS256":
        return None, "bad-alg"
    kid = header.get("kid")
    if not isinstance(kid, str):
        return None, "no-kid"
    key = _jwk(kid)
    if key is None:
        return None, "unknown-kid"
    if not _rs256_ok((head_b64 + "." + body_b64).encode("ascii"), signature, *key):
        return None, "bad-signature"
    if claims.get("iss") != OIDC_ISSUER:
        return None, "bad-issuer"
    aud = claims.get("aud")
    if not (aud == RUN_AUDIENCE or (isinstance(aud, list) and RUN_AUDIENCE in aud)):
        return None, "bad-audience"
    exp, nbf = claims.get("exp"), claims.get("nbf", claims.get("iat"))
    if not isinstance(exp, (int, float)) or isinstance(exp, bool):
        return None, "no-exp"
    if now > exp + RUN_TOKEN_LEEWAY:
        return None, "expired"
    if isinstance(nbf, (int, float)) and not isinstance(nbf, bool) and now + CLOCK_SKEW < nbf:
        return None, "not-yet-valid"
    repo = claims.get("repository")
    if not isinstance(repo, str) or repo.lower() != RUN_REPOSITORY:
        return None, "wrong-repository"
    event = claims.get("event_name")
    if not isinstance(event, str) or event not in RUN_EVENTS:
        return None, "event-not-allowed"
    run_id, attempt = claims.get("run_id"), claims.get("run_attempt")
    if not isinstance(run_id, str) or not RUN_NUM_RE.match(run_id):
        return None, "bad-run-id"
    if not isinstance(attempt, str) or not RUN_NUM_RE.match(attempt):
        return None, "bad-run-attempt"
    return "%s-%s" % (run_id, attempt), None


# --- counters ------------------------------------------------------------------
#
# Global totals plus a per-run breakdown, so a consumer can prove sharing works:
# every event is also one log line tagged with the run key, and a caller holding
# a valid token can read ITS OWN run's counters at /v8/ci/run-stats.
_stats_lock = threading.Lock()
STATS = {}
RUN_STATS = {}
MAX_RUNS_TRACKED = 512


def _count(event, run_key=None, hash_=None, reason=None):
    name = event if reason is None else "%s:%s" % (event, reason)
    with _stats_lock:
        STATS[name] = STATS.get(name, 0) + 1
        if run_key is not None:
            per = RUN_STATS.get(run_key)
            if per is None:
                if len(RUN_STATS) >= MAX_RUNS_TRACKED:
                    RUN_STATS.pop(next(iter(RUN_STATS)))
                per = RUN_STATS[run_key] = {}
            per[name] = per.get(name, 0) + 1
    sys.stderr.write(
        "[ci-turbo-cache] event=%s run=%s hash=%s%s\n"
        % (event, run_key or "-", hash_ or "-", "" if reason is None else " reason=" + reason)
    )


def _object_name(hash_):
    return PREFIX + hash_


def _run_object_name(run_key, hash_):
    # Both halves are validated (RUN_NUM_RE, HASH_RE) before they get here, and
    # the prefix is configuration: nothing a client sent shapes this name.
    return RUN_PREFIX + run_key + "/" + hash_


def _disk_path(hash_):
    return os.path.join(DISK_DIR, hash_)


def _open_disk(hash_):
    """An open handle on this host's copy of the artifact, or None.

    A handle rather than the bytes: an artifact can be hundreds of MiB, and a
    server that reads each one whole into memory holds that much PER concurrent
    request, on a host whose memory belongs to the slots' builds. The handle
    also survives eviction: an unlinked file stays readable through an fd that
    is already open, so a concurrent eviction cannot truncate a response.
    """
    try:
        fh = open(_disk_path(hash_), "rb")
    except OSError:
        return None
    # Touch on read: eviction below is by last use, and a hot artifact that was
    # written once at the start of the day must not be the first thing dropped.
    try:
        os.utime(_disk_path(hash_), None)
    except OSError:
        pass
    return fh


def _evict_if_over_budget():
    """Keep the local copy under its budget, oldest use first.

    The budget exists because this directory shares the boot disk with every
    slot's workspace and every image layer. A cache that fills that disk does
    not slow a build down, it fails every job on the host at once — which is a
    worse outcome than the cold reads this directory exists to avoid.

    A download still in progress (a `.tmp` name) counts toward the total but is
    never evicted: it is not an artifact yet, and unlinking it under its writer
    turns a fetch that was going to succeed into a miss.
    """
    with _disk_lock:
        try:
            entries = []
            total = 0
            with os.scandir(DISK_DIR) as it:
                for entry in it:
                    try:
                        st = entry.stat()
                    except OSError:
                        continue
                    total += st.st_size
                    if not entry.name.endswith(".tmp"):
                        entries.append((st.st_atime, st.st_size, entry.path))
            if total <= DISK_BUDGET:
                return
            # Down to 80% rather than to exactly the budget: evicting one file
            # per write would run this scan on every miss for the rest of the
            # host's life.
            target = int(DISK_BUDGET * 0.8)
            for _, size, path in sorted(entries):
                if total <= target:
                    break
                try:
                    os.unlink(path)
                    total -= size
                except OSError:
                    pass
        except OSError:
            pass


def _new_store_connection():
    # Certificate and hostname verification are the default context's, stated
    # explicitly: every request carries the host identity's bearer token, so the
    # peer must be the storage service and not anything that answers on 443.
    return http.client.HTTPSConnection(
        STORE_HOST, timeout=30, context=ssl.create_default_context()
    )


class _StorePool:
    """Keep-alive TLS connections to the store, shared by every request thread.

    A fresh connection per artifact is a TCP and TLS handshake for each of the
    hundreds of artifacts one build asks for. A connection is lent for exactly
    one request/response and taken back only once that response has been read
    to its end: a half-read response left on a pooled connection is the next
    request reading the previous artifact's tail as its own.

    At most `size` idle connections are kept. ThreadingHTTPServer has no worker
    cap, so a burst can open more than that; the surplus is closed on return
    instead of being held for the life of the process.
    """

    def __init__(self, size):
        self._size = size
        self._idle = []
        self._lock = threading.Lock()

    def take(self):
        """(connection, reused) — an idle one if there is one, else a new one."""
        with self._lock:
            if self._idle:
                return self._idle.pop(), True
        return _new_store_connection(), False

    def give_back(self, conn):
        with self._lock:
            if len(self._idle) < self._size:
                self._idle.append(conn)
                return
        conn.close()


_pool = _StorePool(16)

# What a keep-alive connection the store has already closed produces on the next
# request, before any response byte. Retried only on a REUSED connection, and
# only then: on a fresh one the same error is a real fault.
_STALE = (http.client.RemoteDisconnected, BrokenPipeError, ConnectionResetError)


def _store_get(name):
    """GET the object; returns (connection, response), the status not yet acted on."""
    url = (
        STORE_PATH
        + urllib.parse.quote(BUCKET, safe="")
        + "/o/"
        + urllib.parse.quote(name, safe="")
        + "?alt=media"
    )
    headers = {
        "Authorization": "Bearer " + _host_token(),
        # Not an optimisation: an object stored with Content-Encoding gzip
        # is transcoded on the way out unless the client says it takes gzip,
        # and a transcoded response arrives with no Content-Length. The
        # bytes turbo hashed are the bytes as stored.
        "Accept-Encoding": "gzip",
    }
    while True:
        conn, reused = _pool.take()
        try:
            conn.request("GET", url, headers=headers)
            return conn, conn.getresponse()
        except _STALE:
            conn.close()
            if not reused:
                raise
        except BaseException:
            conn.close()
            raise


def _spool(hash_, resp, keep=True):
    """Copy the body to the disk cache in chunks; True only if it is complete.

    keep=False is the run overlay's path: the complete body is returned as an
    open handle on an already-unlinked file instead of being renamed into the
    hash-keyed cache, so a run's artifact is never served to anybody else.

    The body lands under a temporary name and is renamed into place only once
    every declared byte has arrived, so the disk never holds — and this server
    never serves — a truncated artifact. A mid-stream failure raises, leaves
    nothing behind, and the request becomes a miss: turbo builds the task.
    Returns False, without reading the body, for an object over the size bound.
    """
    try:
        declared = int(resp.getheader("Content-Length"))
    except (TypeError, ValueError):
        # No length means a chunked response: http.client raises on a cut chunk
        # stream, and the byte bound below still caps it.
        declared = None
    if declared is not None and declared > MAX_ARTIFACT:
        return False

    # A unique name per download, not per process: request threads share one
    # pid, and two slots missing on the same hash at once is the normal case.
    fd, tmp = tempfile.mkstemp(
        dir=DISK_DIR, prefix=(hash_ if keep else "run") + ".", suffix=".tmp"
    )
    try:
        written = 0
        with os.fdopen(fd, "wb") as fh:
            while True:
                chunk = resp.read(CHUNK)
                if not chunk:
                    break
                written += len(chunk)
                # Bounded whatever the header claimed, so a chunked response
                # cannot put an unbounded object onto the disk.
                if written > MAX_ARTIFACT:
                    raise ValueError("object larger than %d bytes" % MAX_ARTIFACT)
                fh.write(chunk)
        if declared is not None and written != declared:
            raise ValueError("body ended at %d of %d bytes" % (written, declared))
        if not keep:
            fh = open(tmp, "rb")
            os.unlink(tmp)
            return fh
        os.replace(tmp, _disk_path(hash_))
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return True


def _fetch(hash_):
    """An open handle on the artifact: this host's copy, else fetched from the store.

    Returns None for a miss. A miss is the normal case for a build the warmer
    has not run yet and must be cheap and quiet; an ERROR is also returned as a
    miss, because a cache that fails a build when its backing store is
    unreachable is worse than no cache at all. That includes a disk that cannot
    take the download: an artifact is only ever served from a complete copy on
    disk, never held whole in memory.
    """
    fh = _open_disk(hash_)
    if fh is not None:
        return fh
    ok = _fetch_from_store(_object_name(hash_), hash_, keep=True)
    if not ok:
        return None
    _evict_if_over_budget()
    return _open_disk(hash_)


def _fetch_run(run_key, hash_):
    """An open handle on run_key's own artifact, or None. Never touches the disk cache."""
    fh = _fetch_from_store(_run_object_name(run_key, hash_), hash_, keep=False)
    return fh or None


def _fetch_from_store(name, hash_, keep):
    """Fetch one object. keep=True: into the disk cache, returns True/False.
    keep=False: returns an open anonymous handle, or False."""
    conn = None
    try:
        conn, resp = _store_get(name)
        if resp.status == 200:
            ok = _spool(hash_, resp, keep=keep)
            # An oversize object was refused unread; only a body read to its
            # end leaves the connection fit to lend again.
            reusable = bool(ok)
        else:
            resp.read()
            if resp.status not in (403, 404):
                sys.stderr.write("[ci-turbo-cache] fetch %s: HTTP %d\n" % (hash_, resp.status))
            ok, reusable = False, True
    except Exception as exc:  # noqa: BLE001 - a miss, never a failed build
        sys.stderr.write("[ci-turbo-cache] fetch %s: %s\n" % (hash_, exc))
        if conn is not None:
            conn.close()
        return False

    if reusable and not resp.will_close:
        _pool.give_back(conn)
    else:
        conn.close()
    return ok


def _store_put(run_key, hash_, rfile, length):
    """Create the run object from the request body; returns (stored, reason).

    Always consumes exactly `length` bytes of rfile, whatever happens to the
    upload, so the client's keep-alive connection stays framed.
    ifGenerationMatch=0 makes the create conditional on the object not existing:
    an entry, once written, is never replaced — not by a retry, and not by a
    second job of the same run racing with different bytes.
    """
    name = _run_object_name(run_key, hash_)
    url = (
        "/upload" + STORE_PATH
        + urllib.parse.quote(BUCKET, safe="")
        + "/o?uploadType=media&ifGenerationMatch=0&name="
        + urllib.parse.quote(name, safe="")
    )
    left = [length]

    def body():
        while left[0] > 0:
            chunk = rfile.read(min(left[0], CHUNK))
            if not chunk:
                left[0] = 0
                raise ValueError("request body ended early")
            left[0] -= len(chunk)
            yield chunk

    conn = None
    try:
        headers = {
            "Authorization": "Bearer " + _host_token(),
            "Content-Type": "application/octet-stream",
            "Content-Length": str(length),
        }
        conn = _new_store_connection()
        conn.request("POST", url, body=body(), headers=headers)
        resp = conn.getresponse()
        resp.read()
        status = resp.status
    except Exception as exc:  # noqa: BLE001 - a lost upload, never a failed build
        status, reason = None, "store-error:" + exc.__class__.__name__
    finally:
        if conn is not None:
            conn.close()
        # Whatever was not sent is still the client's framed body: drain it.
        while left[0] > 0:
            chunk = rfile.read(min(left[0], CHUNK))
            if not chunk:
                break
            left[0] -= len(chunk)
    if status is None:
        return False, reason
    if status == 200:
        return True, None
    if status == 412:
        return False, "exists"
    return False, "store-http-%d" % status


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # noqa: A003 - stdlib signature
        sys.stderr.write("[ci-turbo-cache] " + (fmt % args) + "\n")

    # --- plumbing -------------------------------------------------------------

    def _json(self, code, payload):
        """One JSON answer; for a HEAD, its headers and NOTHING else.

        A HEAD response carries no content (RFC 9110, 9.3.2): the client reads
        the headers and stops. Bytes written after them stay on the keep-alive
        connection and become the start of the NEXT response. Turbo checks
        every task with a HEAD and most of them miss, so a miss body desynced
        the connection until the client timed out, in ~30 s steps, on the
        critical path of every dry run (#1855). Content-Length still states
        what the GET would carry, as RFC 9110 8.6 allows for a HEAD.
        """
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command == "HEAD":
            return
        self.wfile.write(body)

    def _send_file(self, fh, head_only=False):
        """Serve a complete on-disk artifact in chunks, under its true length.

        The length is the open file's, and only a complete download is ever
        renamed into place (_spool). If the client goes away mid-body the write
        raises and the connection drops: a short body under a full
        Content-Length, which turbo reads as an error, never as an artifact.
        """
        with fh:
            size = os.fstat(fh.fileno()).st_size
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(size))
            self.end_headers()
            if head_only:
                return
            remaining = size
            while remaining > 0:
                chunk = fh.read(min(remaining, CHUNK))
                if not chunk:
                    # Nothing in this server shrinks a published file, but a
                    # short body must end the connection rather than leave it
                    # mis-framed for the next request on it.
                    self.close_connection = True
                    return
                self.wfile.write(chunk)
                remaining -= len(chunk)

    def _authorized(self):
        """The token is a misconfiguration check, not the boundary.

        The boundary is the network: this port is bound on the slot gateways and
        REJECTed on the host's primary interface, so the only clients are slots
        on this host and every one of them gets the same read-only view of the
        same repository's artifacts. There is nothing here for one slot to keep
        from another.

        What the check does buy is a clear answer when a workflow points TURBO_API
        at this host with a token of its own from some other cache — which would
        otherwise silently read this repository's artifacts under a team name
        that means nothing here.
        """
        return self._caller()[0] != "refused"

    def _bearer(self):
        got = self.headers.get("Authorization", "")
        return got[7:].strip() if got.startswith("Bearer ") else ""

    def _caller(self):
        """("host", None) | ("run", run_key) | ("unverified-run", reason) | ("refused", reason).

        Computed once per REQUEST, never per connection. With HTTP/1.1
        keep-alive the stdlib serves every request on a connection with the SAME
        handler instance, so a memo on the instance alone would verify the first
        token and then honour it for the life of the connection — past its `exp`
        and over any different bearer a later request carries. The memo is
        therefore cleared at the start of every request (parse_request) AND only
        reused for the very same parsed headers and bearer, so neither half
        alone can carry a verdict from one request to the next. Within one
        request the verdict is microseconds old, so `exp` needs no re-check.

        "unverified-run" is an OIDC-shaped token that did not verify (expired,
        JWKS unreachable, wrong repo, event not allowed): it reads the trusted
        prefix like any slot — a 401 would make turbo turn the cache off for the
        whole run — and it reaches no run prefix.
        """
        bearer = self._bearer()
        cached = getattr(self, "_caller_memo", None)
        if cached is not None and cached[0] is self.headers and cached[1] == bearer:
            return cached[2]
        out = self._verify_caller(bearer)
        # The headers object is held by the memo, so its identity cannot be
        # recycled for a later request's headers while the memo exists.
        self._caller_memo = (self.headers, bearer, out)
        return out

    def parse_request(self):
        # A new request on a (possibly reused) handler: forget the last verdict.
        self._caller_memo = None
        return super().parse_request()

    def _verify_caller(self, bearer):
        if TOKEN and bearer == TOKEN:
            out = ("host", None)
        elif RUN_ENABLED and looks_like_jwt(bearer):
            run_key, reason = verify_run_token(bearer)
            out = ("run", run_key) if run_key else ("unverified-run", reason)
        elif not TOKEN:
            out = ("host", None)
        else:
            out = ("refused", "unknown-token")
        return out

    def _hash_from(self, path):
        # /v8/artifacts/<hash>
        tail = path[len("/v8/artifacts/"):]
        tail = tail.split("?")[0]
        return tail if HASH_RE.match(tail) else None

    # --- the Turborepo remote cache API --------------------------------------

    def do_GET(self):  # noqa: N802 - stdlib signature
        self._get(head_only=False)

    def do_HEAD(self):  # noqa: N802 - stdlib signature
        self._get(head_only=True)

    def _get(self, head_only):
        path = urllib.parse.urlsplit(self.path).path

        # Asked before anything else by every turbo version, and the answer is
        # what turns the feature on in the client. An unauthenticated 200 here
        # is deliberate: it discloses nothing and a 401 makes turbo disable the
        # cache for the whole run, which is the failure this server exists to
        # end.
        if path in ("/v8/artifacts/status", "/v2/artifacts/status"):
            self._json(200, {"status": "enabled"})
            return

        if not self._authorized():
            self._json(401, {"error": "unknown cache token"})
            return

        kind, detail = self._caller()
        run_key = detail if kind == "run" else None

        # A run's own counters, for the run itself: the one way a consumer can
        # prove from inside its job that shards shared. Scoped by the token, so
        # no run learns anything about another.
        if path == "/v8/ci/run-stats":
            if run_key is None:
                self._json(404, {"error": "a verified run token is required"})
                return
            with _stats_lock:
                per = dict(RUN_STATS.get(run_key, {}))
            self._json(200, {"run": run_key, "counters": per})
            return

        if path.startswith("/v8/artifacts/"):
            hash_ = self._hash_from(path)
            if hash_ is None:
                self._json(400, {"error": "bad artifact hash"})
                return
            # Trusted first, always: a run entry can only ever fill a gap the
            # warmer left, never shadow what it published.
            fh = _fetch(hash_)
            if fh is not None:
                _count("trusted-hit", run_key, hash_)
                self._send_file(fh, head_only=head_only)
                return
            if run_key is not None:
                fh = _fetch_run(run_key, hash_)
                if fh is not None:
                    _count("run-hit", run_key, hash_)
                    self._send_file(fh, head_only=head_only)
                    return
            if kind == "unverified-run":
                _count("run-read-refused", None, hash_, reason=detail)
            self._json(404, {"error": "artifact not found"})
            return

        self._json(404, {"error": "not a turbo cache path"})

    def do_PUT(self):  # noqa: N802 - stdlib signature
        """Stored under the caller's run prefix if its OIDC token verifies; else
        accepted, drained, discarded. See the header for why it is never a 4xx.

        The body is read to the end even when nothing keeps it: with
        HTTP/1.1 keep-alive, replying without consuming the request leaves the
        unread bytes at the head of the next request on that connection, and
        turbo then reports a protocol error for an artifact it never uploaded.
        """
        path = urllib.parse.urlsplit(self.path).path
        hash_ = self._hash_from(path) if path.startswith("/v8/artifacts/") else None
        reason = self._refuse_write_reason(hash_)
        if reason is not None:
            self._drain()
            run_key = self._caller()[1] if self._caller()[0] == "run" else None
            if reason != "run-overlay-off":
                _count("write-refused", run_key, hash_, reason=reason)
            self._json(202, {"urls": []})
            return

        run_key = self._caller()[1]
        length = int(self.headers.get("Content-Length"))
        stored, why = _store_put(run_key, hash_, self.rfile, length)
        if stored:
            _count("run-write-stored", run_key, hash_)
        else:
            _count("write-refused", run_key, hash_, reason=why)
        self._json(202, {"urls": []})

    def _refuse_write_reason(self, hash_):
        """None when this PUT may be stored, else the fixed word explaining why not."""
        if not RUN_ENABLED:
            return "run-overlay-off"
        if hash_ is None:
            return "bad-hash"
        kind, detail = self._caller()
        if kind == "host":
            return "host-token"  # the shared slot token: never a write credential
        if kind != "run":
            return detail or "no-token"
        if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
            return "chunked"
        try:
            length = int(self.headers.get("Content-Length") or "")
        except ValueError:
            return "no-length"
        if length <= 0:
            return "empty"
        if length > MAX_ARTIFACT:
            return "too-large"
        return None

    def _drain(self):
        """Consume the request body, or give up on the connection instead.

        A framed body is read and dropped. A CHUNKED one is not decoded here —
        this server never wants a byte of it, and half-implementing chunked
        decoding to throw the result away is how a keep-alive connection ends up
        one frame out of step, which surfaces as a protocol error on the NEXT
        request and gets blamed on whatever artifact that was. Closing the
        connection costs one handshake and leaves nothing mis-framed.
        """
        if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
            self.close_connection = True
            return
        try:
            remaining = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            self.close_connection = True
            return
        while remaining > 0:
            chunk = self.rfile.read(min(remaining, CHUNK))
            if not chunk:
                break
            remaining -= len(chunk)

    def do_POST(self):  # noqa: N802 - stdlib signature
        path = urllib.parse.urlsplit(self.path).path
        self._drain()
        # Turbo posts cache hit/miss telemetry here and treats a non-2xx as a
        # cache error. There is no telemetry sink in this fleet — the host's own
        # metrics carry what an operator needs — so it is answered and dropped.
        if path in ("/v8/artifacts/events", "/v2/artifacts/events"):
            self._json(200, {})
            return
        self._json(404, {"error": "not a turbo cache path"})


def main():
    if not BUCKET or not PREFIX:
        sys.stderr.write(
            "[ci-turbo-cache] CI_TURBO_BUCKET/CI_TURBO_PREFIX are empty — refusing to "
            "start. A cache server with no store answers every read with a miss "
            "while looking healthy, which is the failure this replaces.\n"
        )
        return 2

    try:
        os.makedirs(DISK_DIR, exist_ok=True)
        # Root only. The bytes here are unpacked into a build's output tree, so a
        # directory a slot could write is a slot writing the next build's result.
        os.chmod(DISK_DIR, 0o700)
    except OSError as exc:
        if exc.errno != errno.EEXIST:
            sys.stderr.write("[ci-turbo-cache] cannot use %s: %s\n" % (DISK_DIR, exc))
            return 2
    # A download cut short by a restart leaves its temporary file behind. It is
    # never served (only a rename publishes an artifact), but it holds disk.
    for name in os.listdir(DISK_DIR):
        if name.endswith(".tmp"):
            try:
                os.unlink(os.path.join(DISK_DIR, name))
            except OSError:
                pass

    server = ThreadingHTTPServer((BIND_HOST, BIND_PORT), Handler)
    sys.stderr.write(
        "[ci-turbo-cache] serving gs://%s/%s read-only on %s:%d\n"
        % (BUCKET, PREFIX, BIND_HOST, BIND_PORT)
    )
    if RUN_ENABLED:
        sys.stderr.write(
            "[ci-turbo-cache] run overlay ON: OIDC-verified writes for %s (events %s) go to gs://%s/%s<run>/\n"
            % (RUN_REPOSITORY, ",".join(sorted(RUN_EVENTS)), BUCKET, RUN_PREFIX)
        )
    elif RUN_PREFIX or RUN_AUDIENCE or RUN_REPOSITORY:
        # Half-configured is a mistake, not a choice: say so rather than
        # silently serving read-only.
        sys.stderr.write(
            "[ci-turbo-cache] run overlay OFF: CI_TURBO_RUN_PREFIX/AUDIENCE/REPOSITORY "
            "are partly set or malformed\n"
        )
    server.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
