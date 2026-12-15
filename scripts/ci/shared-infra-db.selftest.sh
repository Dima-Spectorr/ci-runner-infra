#!/usr/bin/env bash

# Self-test for `.github/actions/shared-infra-db/resolve.sh`, the fallback a
# consuming job takes whenever the anchor published no shared stack.
#
# The whole reason this script exists as a FILE is that its interesting
# behaviour is a retry loop around `docker run`, and the only other way to reach
# that loop is to run a real workflow on a real fleet host with another slot
# holding the port — which is not a thing anyone can arrange on purpose. So the
# suite stubs `docker` and `ss` and drives the loop directly.
#
# What is actually being defended (#366):
#
#   * the host port is DRAWN by this script, never left to Docker. Docker's
#     allocator starts at 32768 every time; a fleet host runs several slots
#     under separate uids whose rootless published ports are all bound by
#     RootlessKit in the HOST namespace, so two slots publishing seconds apart
#     both take 32768 and the second dies with
#     `RootlessKit PortManager.AddPort(): bind: address already in use`
#     (measured in DataRetrival run 31790204079);
#   * a port already listening is not drawn;
#   * a port that FAILED to bind is not drawn again — a retry against the same
#     port is not an independent attempt;
#   * the port handed to the suite is the one Docker reports, not the one drawn;
#   * the shared branch still short-circuits before any of it, because that is
#     the branch a Windows job takes across the band under rule 3.
#
# `PG_PORT_CANDIDATES` makes the draw deterministic. Without it the assertions
# would be vacuous: with the busy-port filter deleted, a random candidate still
# lands in the free half about half the time, so a broken script would pass
# whenever the RNG was kind.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESOLVE="$HERE/../../.github/actions/shared-infra-db/resolve.sh"
[ -f "$RESOLVE" ] || { echo "FAIL: cannot find resolve.sh at $RESOLVE"; exit 1; }

PASS=0
FAIL=0

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/bin"
mkdir -p "$BIN"

# `ss` stub: prints the listener table the script scans. The lines are shaped
# like real `ss -Htan` output because the script parses the fourth column and
# strips everything up to the last colon.
cat > "$BIN/ss" <<'STUB'
#!/usr/bin/env bash
for p in ${SS_BUSY:-}; do printf 'LISTEN 0 128 0.0.0.0:%s 0.0.0.0:*\n' "$p"; done
STUB

# `docker` stub. `DOCKER_REFUSE` is a space-separated list of host ports whose
# `run` must fail, standing in for RootlessKit's bind error. Every invocation is
# appended to $TMP/calls so the assertions can read what was actually attempted.
# `pg_isready` stub: stands in for the SHARED-branch probe added for #1377.
# `PG_ISREADY_RC` is the exit code it reports (default 0 = the stack answers).
# Kept a separate binary from the `docker` stub's `exec` case (which is the
# FALLBACK container's own `docker exec … pg_isready`, controlled by
# `DOCKER_ISREADY_RC`) because the two probes are genuinely different things:
# the shared branch dials the network directly, the fallback shells into a
# container it just started.
cat > "$BIN/pg_isready" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${PG_ISREADY_CALLS:-/dev/null}"
# `PG_ISREADY_ONLY_HOST`: answer only a dial to that `-h`, refuse every other —
# a stack that exists at one address and nowhere else.
if [ -n "${PG_ISREADY_ONLY_HOST:-}" ]; then
  case " $* " in *" -h ${PG_ISREADY_ONLY_HOST} "*) exit 0 ;; *) exit 2 ;; esac
fi
exit "${PG_ISREADY_RC:-0}"
STUB

cat > "$BIN/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$DOCKER_CALLS"
case "$1" in
  run)
    port=""
    for a in "$@"; do
      case "$a" in 127.0.0.1:*:5432) port="${a#127.0.0.1:}"; port="${port%:5432}" ;; esac
    done
    for r in ${DOCKER_REFUSE:-}; do
      if [ "$r" = "$port" ]; then
        echo "docker: Error response from daemon: error while calling RootlessKit PortManager.AddPort(): listen tcp4 0.0.0.0:${port}: bind: address already in use" >&2
        exit 125
      fi
    done
    printf '%s' "$port" > "$DOCKER_LAST_PORT_FILE"
    echo "deadbeefcafe"
    ;;
  port)   printf '127.0.0.1:%s\n' "$(cat "$DOCKER_LAST_PORT_FILE")" ;;
  exec)   exit "${DOCKER_ISREADY_RC:-0}" ;;
  pull)
    for a in "$@"; do
      case "$a" in
        ${DOCKER_PULL_FAIL:-__none__})
          echo "failed to copy: could not fetch content descriptor sha256:x from remote: not found" >&2
          exit 1 ;;
      esac
    done
    exit 0 ;;
  rm)     exit 0 ;;
  logs)  echo "(stub logs)" ;;
  *)      exit 0 ;;
esac
STUB
chmod +x "$BIN/ss" "$BIN/docker" "$BIN/pg_isready"

# run_resolve <name> — drives resolve.sh in a clean output/calls sandbox.
# Reads the caller's PG/ADDR/SS_BUSY/DOCKER_REFUSE/PG_PORT_CANDIDATES from the
# environment; sets OUT, CALLS and RC for the assertions.
#
# PG_ISREADY_RC defaults to 0 (the shared stack answers) so every PRE-EXISTING
# "shared" case below keeps asserting the healthy path without having to name
# the knob; only the new not-actually-there cases set it non-zero.
# PG_SHARED_PROBE_TIMEOUT defaults to 0 — one probe attempt, no retry — so
# these tests do not spend real wall-clock time waiting out a stack that the
# stub has already decided will never answer.
run_resolve() {
  OUT="$TMP/out.$1"
  CALLS="$TMP/calls.$1"
  : > "$OUT"
  : > "$CALLS"
  : > "$TMP/lastport.$1"
  PATH="$BIN:$PATH" \
  GITHUB_OUTPUT="$OUT" \
  DOCKER_CALLS="$CALLS" \
  DOCKER_LAST_PORT_FILE="$TMP/lastport.$1" \
  PG_ISREADY_CALLS="$TMP/isready.$1" \
  RUNNER_OS=Linux \
  GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1 GITHUB_JOB=selftest \
  PG="${PG:-}" ADDR="${ADDR:-}" \
  IMAGE="${IMAGE_OVERRIDE:-postgres@sha256:stub}" DOCKER_PULL_FAIL="${DOCKER_PULL_FAIL:-}" \
  DB_USER="${DB_USER:-ci}" DB_PASSWORD="${DB_PASSWORD:-}" DB_NAME="${DB_NAME:-app}" \
  HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-30}" \
  PG_RETRY_SLEEP=0 PG_POLL_SLEEP=0 \
  PG_SHARED_PROBE_TIMEOUT="${PG_SHARED_PROBE_TIMEOUT:-0}" \
  PG_PORT_CANDIDATES="${PG_PORT_CANDIDATES:-}" \
  CI_SHARED_INFRA_ADDR="${CI_SHARED_INFRA_ADDR:-}" \
  SERVER_ARGS="${SERVER_ARGS:-}" MODE="${MODE:-}" \
  CI_SHARED_INFRA_PORT_MIN="${CI_SHARED_INFRA_PORT_MIN:-}" \
  CI_SHARED_INFRA_PORT_MAX="${CI_SHARED_INFRA_PORT_MAX:-}" \
  SS_BUSY="${SS_BUSY:-}" DOCKER_REFUSE="${DOCKER_REFUSE:-}" \
  DOCKER_ISREADY_RC="${DOCKER_ISREADY_RC:-0}" \
  PG_ISREADY_RC="${PG_ISREADY_RC:-0}" PG_ISREADY_ONLY_HOST="${PG_ISREADY_ONLY_HOST:-}" \
  bash "$RESOLVE" >"$TMP/stdout.$1" 2>&1
  RC=$?
}

ok() { # <condition-description> <0|1>
  if [ "$2" -eq 1 ]; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"
  fi
}

got() { sed -n "s/^$2=//p" "$1"; }

# ---------------------------------------------------------------------------
# The shared branch short-circuits, and does not touch Docker.
# ---------------------------------------------------------------------------
( PG=35100 ADDR=10.0.0.7 run_resolve shared
  ok "shared: exits 0" "$([ "$RC" -eq 0 ] && echo 1 || echo 0)"
  ok "shared: url names addr and the band port" \
     "$([ "$(got "$OUT" url)" = 'postgres://ci@10.0.0.7:35100/app?sslmode=disable' ] && echo 1 || echo 0)"
  ok "shared: reports shared=1" "$([ "$(got "$OUT" shared)" = 1 ] && echo 1 || echo 0)"
  ok "shared: starts no container" "$([ ! -s "$CALLS" ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.shared" ) || true

# An empty `addr` beside a port is an anchor bug; the URL falls back to loopback
# rather than emitting `postgres://ci@:35100/app`.
( PG=35100 ADDR='' run_resolve sharednoaddr
  ok "shared without addr: falls back to loopback" \
     "$([ "$(got "$OUT" url)" = 'postgres://ci@127.0.0.1:35100/app?sslmode=disable' ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.sharednoaddr" ) || true

# #1551: a mirror.gcr.io blob miss falls back to docker.io for the SAME digest;
# a healthy mirror, or a non-mirror image, is untouched.
( IMAGE_OVERRIDE='mirror.gcr.io/library/postgres@sha256:abc' DOCKER_PULL_FAIL='mirror.gcr.io/*' \
    run_resolve mirrormiss
  ok "mirror miss: starts the docker.io reference, same digest" \
     "$(grep -q -- '^run .* -- docker.io/library/postgres@sha256:abc$' "$CALLS" && echo 1 || echo 0)"
  ok "mirror miss: retried the mirror once before falling back" \
     "$([ "$(grep -c '^pull --quiet -- mirror.gcr.io/library/postgres@sha256:abc$' "$CALLS")" = 2 ] && echo 1 || echo 0)"
  ok "mirror miss: still exits 0" "$([ "$RC" -eq 0 ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.mirrormiss" ) || true

( IMAGE_OVERRIDE='mirror.gcr.io/library/postgres@sha256:abc' run_resolve mirrorok
  ok "healthy mirror: runs the mirror reference" \
     "$(grep -q -- '^run .* -- mirror.gcr.io/library/postgres@sha256:abc$' "$CALLS" && echo 1 || echo 0)"
  ok "healthy mirror: pulls once, no fallback" \
     "$([ "$(grep -c '^pull ' "$CALLS")" = 1 ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.mirrorok" ) || true

( IMAGE_OVERRIDE='public.ecr.aws/docker/library/postgres@sha256:abc' DOCKER_PULL_FAIL='public.ecr.aws/*' \
    run_resolve nonmirror
  ok "non-mirror failure: never rewritten to docker.io" \
     "$(grep -q 'docker.io' "$CALLS" && echo 0 || echo 1)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.nonmirror" ) || true

# The slot that OWNS the stack must use loopback on a host that has not yet been
# rolled onto the hairpin SNAT: `addr` DNATs back into this same namespace, so
# source and destination are equal and the reply never returns through the
# host's conntrack. The slot's own band identifies it — the anchor draws the
# stack's port from the band of the slot it ran on, and bands are disjoint.
( PG=35100 ADDR=10.0.0.7 CI_SHARED_INFRA_ADDR=10.0.0.7 \
    CI_SHARED_INFRA_PORT_MIN=35100 CI_SHARED_INFRA_PORT_MAX=35199 \
    run_resolve sharedown
  ok "shared on the anchor's own slot: uses loopback, not addr" \
     "$([ "$(got "$OUT" url)" = 'postgres://ci@127.0.0.1:35100/app?sslmode=disable' ] && echo 1 || echo 0)"
  ok "shared on the anchor's own slot: still reports shared=1" \
     "$([ "$(got "$OUT" shared)" = 1 ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.sharedown" ) || true

# A sibling slot keeps `addr`: the port is outside ITS band, whatever it happens
# to have listening. Sending a sibling to loopback would reach its own unrelated
# service, or nothing — turning an intermittent failure into a total one.
( PG=35100 ADDR=10.0.0.7 CI_SHARED_INFRA_PORT_MIN=35200 CI_SHARED_INFRA_PORT_MAX=35299 \
    SS_BUSY="35100 22" run_resolve sharedsibling
  ok "shared from a sibling slot: keeps addr even with the same port listening" \
     "$([ "$(got "$OUT" url)" = 'postgres://ci@10.0.0.7:35100/app?sslmode=disable' ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.sharedsibling" ) || true

# No band in the environment is the GitHub-hosted runner and the `container:`
# job: not a fleet slot, or a slot whose steps do not inherit the runner
# service's environment. Keep `addr` — it is right everywhere except the
# un-rolled owning slot, and guessing loopback there would address the
# container itself.
( PG=35100 ADDR=10.0.0.7 run_resolve sharednoband
  ok "shared with no band in the environment: keeps addr" \
     "$([ "$(got "$OUT" url)" = 'postgres://ci@10.0.0.7:35100/app?sslmode=disable' ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.sharednoband" ) || true

# The SAME slot number on ANOTHER host. Bands are per slot number and identical
# on every host, so `pg` is inside this slot's band here too — but the stack is
# on 10.0.0.7 and this host is 10.0.0.9. Loopback would dial nothing, wait out
# the probe and fall back (IntegrateIT run 49489444837: 10 s lost per shard).
# The probe is made to answer ONLY at the anchor's address, so a regression
# shows as both the wrong url and a fallback rather than a silent pass.
( PG_ISREADY_ONLY_HOST=10.0.0.7 PG=35100 ADDR=10.0.0.7 CI_SHARED_INFRA_ADDR=10.0.0.9 \
    CI_SHARED_INFRA_PORT_MIN=35100 CI_SHARED_INFRA_PORT_MAX=35199 \
    PG_PORT_CANDIDATES="24003" run_resolve sharedotherhost
  ok "same slot number on another host: dials the anchor's addr, not loopback" \
     "$([ "$(got "$OUT" url)" = 'postgres://ci@10.0.0.7:35100/app?sslmode=disable' ] && echo 1 || echo 0)"
  ok "same slot number on another host: uses the shared stack (shared=1)" \
     "$([ "$(got "$OUT" shared)" = 1 ] && echo 1 || echo 0)"
  ok "same slot number on another host: never probes loopback" \
     "$(grep -q -- '-h 127.0.0.1 ' "$TMP/isready.sharedotherhost" && echo 0 || echo 1)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.sharedotherhost" ) || true

# A band in the environment but no host address (a host image older than the
# address export, or a stripped environment) cannot prove the anchor is local:
# keep `addr`, which works from everywhere but the un-rolled owning slot.
( PG=35100 ADDR=10.0.0.7 CI_SHARED_INFRA_PORT_MIN=35100 CI_SHARED_INFRA_PORT_MAX=35199 \
    run_resolve sharednohostaddr
  ok "own band but no host address: keeps addr" \
     "$([ "$(got "$OUT" url)" = 'postgres://ci@10.0.0.7:35100/app?sslmode=disable' ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.sharednohostaddr" ) || true

# A malformed band must not crash the action or silently mean "ours".
( PG=35100 ADDR=10.0.0.7 CI_SHARED_INFRA_PORT_MIN=abc CI_SHARED_INFRA_PORT_MAX=35199 \
    run_resolve sharedbadband
  ok "shared with a non-numeric band: exits 0" "$([ "$RC" -eq 0 ] && echo 1 || echo 0)"
  ok "shared with a non-numeric band: keeps addr" \
     "$([ "$(got "$OUT" url)" = 'postgres://ci@10.0.0.7:35100/app?sslmode=disable' ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.sharedbadband" ) || true

# ---------------------------------------------------------------------------
# #1377 — the shared branch is DIALED, not trusted from bookkeeping alone.
# ---------------------------------------------------------------------------

# The anchor published a stack, but nothing answers at host:port — the exact
# shape of the bug: `docker ps` empty, ECONNREFUSED downstream. The action
# must NOT publish that URL as shared=1; it must fall through to the same
# throwaway fallback a degraded anchor already gets.
( PG=35100 ADDR=10.0.0.7 PG_ISREADY_RC=2 PG_PORT_CANDIDATES="24001" run_resolve sharedunreachable
  ok "unreachable shared stack: probes before publishing" \
     "$([ -s "$TMP/isready.sharedunreachable" ] && echo 1 || echo 0)"
  ok "unreachable shared stack: does not publish the dead URL" \
     "$([ "$(got "$OUT" url)" != 'postgres://ci@10.0.0.7:35100/app?sslmode=disable' ] && echo 1 || echo 0)"
  ok "unreachable shared stack: falls back to a throwaway instead" \
     "$([ "$(got "$OUT" shared)" = 0 ] && echo 1 || echo 0)"
  ok "unreachable shared stack: the fallback url carries the drawn port" \
     "$([ "$(got "$OUT" url)" = 'postgres://ci@127.0.0.1:24001/app?sslmode=disable' ] && echo 1 || echo 0)"
  ok "unreachable shared stack: exits 0 (the job still gets a database)" \
     "$([ "$RC" -eq 0 ] && echo 1 || echo 0)"
  ok "unreachable shared stack: says why" \
     "$(grep -q 'did not accept a connection' "$TMP/stdout.sharedunreachable" && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.sharedunreachable" ) || true

# The same failure on the owning slot's OWN band (loopback rewrite already
# applied) must probe the post-rewrite host, not the pre-rewrite one.
( PG=35100 ADDR=10.0.0.7 CI_SHARED_INFRA_ADDR=10.0.0.7 \
    CI_SHARED_INFRA_PORT_MIN=35100 CI_SHARED_INFRA_PORT_MAX=35199 \
    PG_ISREADY_RC=2 PG_PORT_CANDIDATES="24002" run_resolve sharedownunreachable
  ok "unreachable shared stack on own band: probes loopback, not addr" \
     "$(grep -q -- '-h 127.0.0.1 -p 35100' "$TMP/isready.sharedownunreachable" && echo 1 || echo 0)"
  ok "unreachable shared stack on own band: still falls back" \
     "$([ "$(got "$OUT" shared)" = 0 ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.sharedownunreachable" ) || true

# ---------------------------------------------------------------------------
# The fallback draws its own port.
# ---------------------------------------------------------------------------
( PG='' PG_PORT_CANDIDATES="24001" run_resolve draw
  ok "fallback: exits 0" "$([ "$RC" -eq 0 ] && echo 1 || echo 0)"
  ok "fallback: publishes the drawn port explicitly, never '127.0.0.1::5432'" \
     "$(grep -q -- '127\.0\.0\.1:24001:5432' "$CALLS" && ! grep -q -- '127\.0\.0\.1::5432' "$CALLS" && echo 1 || echo 0)"
  ok "fallback: url carries the drawn port" \
     "$([ "$(got "$OUT" url)" = 'postgres://ci@127.0.0.1:24001/app?sslmode=disable' ] && echo 1 || echo 0)"
  ok "fallback: reports shared=0" "$([ "$(got "$OUT" shared)" = 0 ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.draw" ) || true

# A port already listening on the host is skipped. 32768 is the case that
# matters: it is where Docker's own allocator would have started.
( PG='' SS_BUSY="32768 24001" PG_PORT_CANDIDATES="24001 24002" run_resolve busy
  ok "busy port: skips the listener and takes the next candidate" \
     "$(grep -q -- '127\.0\.0\.1:24002:5432' "$CALLS" && ! grep -q -- '127\.0\.0\.1:24001:5432' "$CALLS" && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.busy" ) || true

# A bind that fails anyway — the window the listener scan cannot close — is
# retried on a DIFFERENT port, and the refused one is never drawn again.
( PG='' DOCKER_REFUSE="24001" PG_PORT_CANDIDATES="24001 24001 24002" run_resolve refuse
  ok "refused bind: still succeeds" "$([ "$RC" -eq 0 ] && echo 1 || echo 0)"
  ok "refused bind: the refused port is blacklisted, not redrawn" \
     "$([ "$(grep -c -- '127\.0\.0\.1:24001:5432' "$CALLS")" -eq 1 ] && echo 1 || echo 0)"
  ok "refused bind: the url names the port that bound" \
     "$([ "$(got "$OUT" url)" = 'postgres://ci@127.0.0.1:24002/app?sslmode=disable' ] && echo 1 || echo 0)"
  ok "refused bind: the leftover container is removed before the next attempt" \
     "$(grep -q '^rm --force ' "$CALLS" && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.refuse" ) || true

# Five refusals is a real failure, not a silent success on a port nothing bound.
( PG='' DOCKER_REFUSE="24001 24002 24003 24004 24005" \
  PG_PORT_CANDIDATES="24001 24002 24003 24004 24005" run_resolve exhausted
  ok "five refusals: fails" "$([ "$RC" -ne 0 ] && echo 1 || echo 0)"
  ok "five refusals: says so" \
     "$(grep -q 'after 5 port attempts' "$TMP/stdout.exhausted" && echo 1 || echo 0)"
  ok "five refusals: publishes no url" \
     "$([ -z "$(got "$OUT" url)" ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.exhausted" ) || true

# ---------------------------------------------------------------------------
# The guards that were already there, kept honest.
# ---------------------------------------------------------------------------
( PG='' HEALTH_TIMEOUT=90m PG_PORT_CANDIDATES="24001" run_resolve badtimeout
  ok "health-timeout '90m': rejected with a message, not a bash syntax error" \
     "$([ "$RC" -ne 0 ] && grep -q 'whole number of seconds' "$TMP/stdout.badtimeout" && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.badtimeout" ) || true

# A non-empty password drops `trust` and reaches the URL; an empty one keeps
# `trust` and leaves the URL bare. This used to be wrong in both directions at
# once — `trust` unconditionally, password embedded anyway.
( PG='' DB_PASSWORD=s3cret PG_PORT_CANDIDATES="24001" run_resolve pw
  ok "password: not run under trust" \
     "$(! grep -q 'POSTGRES_HOST_AUTH_METHOD=trust' "$CALLS" && echo 1 || echo 0)"
  ok "password: reaches the url" \
     "$(grep -q '^url=postgres://ci:s3cret@' "$OUT" && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.pw" ) || true

( PG='' PG_PORT_CANDIDATES="24001" run_resolve trust
  ok "no password: trust, and no credential in the url" \
     "$(grep -q 'POSTGRES_HOST_AUTH_METHOD=trust' "$CALLS" && grep -q '^url=postgres://ci@' "$OUT" && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.trust" ) || true

# ---------------------------------------------------------------------------
# The fallback runs the shared stack's server, not the image's stock one.
#
# The flags are read from action.yml's OWN `server-args` default rather than
# restated here, so this proves the default a consumer actually gets — a test
# with its own copy of the list would pass while the action shipped none.
# ---------------------------------------------------------------------------
ACTION_YML="$(dirname "$RESOLVE")/action.yml"
DEFAULT_SERVER_ARGS="$(awk '
  /^  server-args:/ { inb = 1; next }
  inb && /^  [a-z]/ { inb = 0 }
  inb && /^    default:/ { sub(/^    default: */, ""); gsub(/^'\''|'\''$/, ""); print; exit }
' "$ACTION_YML")"
for flag in max_connections=300 fsync=off synchronous_commit=off full_page_writes=off; do
  ok "action.yml server-args default carries -c $flag" \
     "$(case " $DEFAULT_SERVER_ARGS " in *" -c $flag "*) echo 1 ;; *) echo 0 ;; esac)"
done
printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.serverargsdefault"
PASS=0; FAIL=0

( SERVER_ARGS="$DEFAULT_SERVER_ARGS" PG='' PG_PORT_CANDIDATES="24001" run_resolve serverargs
  ok "server-args: the fallback starts postgres with the flags after the image" \
     "$(grep -q -- '^run .* -- postgres@sha256:stub -c max_connections=300 -c fsync=off -c synchronous_commit=off -c full_page_writes=off$' "$CALLS" && echo 1 || echo 0)"
  ok "server-args: still exits 0" "$([ "$RC" -eq 0 ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.serverargs" ) || true

# Empty is the documented escape hatch to the image's stock server: nothing
# after the image, not an empty-string argument the entrypoint would exec.
( SERVER_ARGS='' PG='' PG_PORT_CANDIDATES="24001" run_resolve serverargsempty
  ok "server-args empty: nothing follows the image" \
     "$(grep -q -- '^run .* -- postgres@sha256:stub$' "$CALLS" && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.serverargsempty" ) || true

# ---------------------------------------------------------------------------
# mode=per-shard: a database per job even when the run has a shared stack.
# ---------------------------------------------------------------------------
( MODE=per-shard PG=35100 ADDR=10.0.0.7 PG_PORT_CANDIDATES="24001" run_resolve pershard
  ok "per-shard: ignores the shared stack (shared=0)" \
     "$([ "$(got "$OUT" shared)" = 0 ] && echo 1 || echo 0)"
  ok "per-shard: the url is its own throwaway" \
     "$([ "$(got "$OUT" url)" = 'postgres://ci@127.0.0.1:24001/app?sslmode=disable' ] && echo 1 || echo 0)"
  ok "per-shard: never dials the shared stack" \
     "$([ ! -s "$TMP/isready.pershard" ] && echo 1 || echo 0)"
  ok "per-shard: starts a container" "$(grep -q '^run ' "$CALLS" && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.pershard" ) || true

# `auto` is the default and an explicit `auto` is the same thing.
( MODE=auto PG=35100 ADDR=10.0.0.7 run_resolve modeauto
  ok "mode=auto: uses the shared stack" \
     "$([ "$(got "$OUT" shared)" = 1 ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.modeauto" ) || true

# A typo must not silently mean `auto`: the A/B would then measure nothing.
( MODE=pershard PG=35100 ADDR=10.0.0.7 run_resolve modetypo
  ok "mode typo: fails naming the allowed values" \
     "$([ "$RC" -ne 0 ] && grep -q "mode must be 'auto' or 'per-shard'" "$TMP/stdout.modetypo" && echo 1 || echo 0)"
  ok "mode typo: publishes nothing" "$([ ! -s "$OUT" ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.modetypo" ) || true

# ---------------------------------------------------------------------------
# The URL says the server has no TLS, because nothing else can.
#
# Asserted on BOTH branches and asserted ONCE: an adopter that also appends the
# parameter would get `…/app?sslmode=disable?sslmode=disable`, which is not a
# parseable query, so "appears at all" is not the property that matters. The
# count check is what would catch a later edit that adds it at a call site as
# well as in `publish` (#386).
# ---------------------------------------------------------------------------
( PG=35100 ADDR=10.0.0.7 run_resolve sslshared
  ok "shared: the url declares sslmode=disable" \
     "$(case "$(got "$OUT" url)" in *'?sslmode=disable') echo 1 ;; *) echo 0 ;; esac)"
  ok "shared: it appears exactly once" \
     "$([ "$(got "$OUT" url | grep -o 'sslmode=disable' | wc -l)" -eq 1 ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.sslshared" ) || true

( PG='' PG_PORT_CANDIDATES="24001" run_resolve sslfallback
  ok "fallback: the url declares sslmode=disable too" \
     "$(case "$(got "$OUT" url)" in *'?sslmode=disable') echo 1 ;; *) echo 0 ;; esac)"
  ok "fallback: it appears exactly once" \
     "$([ "$(got "$OUT" url | grep -o 'sslmode=disable' | wc -l)" -eq 1 ] && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.sslfallback" ) || true

# A Windows leg has no container runtime, so the fallback is not available to
# it — it must fail on that sentence rather than on `docker: command not found`.
( PATH="$BIN:$PATH" GITHUB_OUTPUT="$TMP/out.win" RUNNER_OS=Windows PG='' ADDR='' \
    IMAGE=x DB_USER=ci DB_PASSWORD='' DB_NAME=app HEALTH_TIMEOUT=30 \
    DOCKER_CALLS="$TMP/calls.win" DOCKER_LAST_PORT_FILE="$TMP/lp.win" \
    bash "$RESOLVE" >"$TMP/stdout.win" 2>&1
  rc=$?
  ok "windows fallback: fails naming the missing \`if:\` guard" \
     "$([ "$rc" -ne 0 ] && grep -q 'Linux-only' "$TMP/stdout.win" && echo 1 || echo 0)"
  printf '%s %s\n' "$PASS" "$FAIL" > "$TMP/r.win" ) || true

# Subshells were used so one case's environment cannot leak into the next; add
# their tallies back up here.
PASS=0; FAIL=0
for f in "$TMP"/r.*; do
  read -r p f2 < "$f"
  PASS=$((PASS + p)); FAIL=$((FAIL + f2))
done

printf '\nshared-infra-db selftest: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
