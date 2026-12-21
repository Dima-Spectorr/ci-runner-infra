#!/usr/bin/env bash
# ci-runner-host-pool — host boot.
#
# This script is deliberately SHORT, and that is the point of the whole design.
# It installs nothing. Every expensive thing a job needs — the runner agent,
# the container runtime, language toolchains, and warm dependency caches — is
# already in the golden image (see packer/ci-host-image.pkr.hcl). All this
# script does is bring up `ci-slots` slots and get out of the way.
#
# The pool it replaces did the opposite: it downloaded and configured a runner,
# then a job installed a toolchain, then the job downloaded its dependencies,
# and then the VM was destroyed so the next job could repeat all of it. That
# repetition is the CI wall time this pool exists to delete.
#
# Each slot is registered for ONE job at a time (#1481): a root loop per slot
# resets it, mints a just-in-time runner for it, lets that runner take one job,
# and goes round again. The HOST stays hot and keeps serving; only the runner
# registration is single-use, so a slot that must not take work -- held for a
# run, draining, cordoned -- is simply not registered again, and nothing ever
# stops an agent that might just have accepted a job.

set -uo pipefail

RUNNER_HOME="/opt/actions-runner"
SLOT_ROOT="/opt/ci/slots"
LOG_TAG="ci-host"

# A slot's HOME is disposable. It is emptied and rebuilt from $SLOT_TEMPLATE
# before every job, after every job and at every agent start, so nothing a job
# leaves there is ever seen by the next one (#110). These two directories are
# what makes that possible.
#
# The template is the ONLY description of what a slot starts with: root-owned,
# never writable by a slot, and used both when a slot is first provisioned and
# on every reset, so "fresh" and "reset" cannot drift apart.
SLOT_TEMPLATE="/opt/ci/slot-template"
# Per-slot state that must SURVIVE the home being replaced: the rootless
# daemon's data root, which is moved out of the home for exactly that reason
# (see install_dockerd_unit), and the marker recording that the slot was left
# clean. Root-owned all the way down except the daemon's own subdirectory, so a
# slot cannot forge its own clean bill of health.
SLOT_STATE="/var/lib/ci-slot"
# Which repository each slot of a utility host was last built for (bind_slot).
SLOT_BINDING_DIR="/var/lib/ci-slot-binding"
SLOT_HOME_BASE="/home"

# Each slot runs as its OWN Linux user, `ci-s<idx>`, with its OWN rootless
# Docker daemon. Slots used to share the `runner` account and the one system
# daemon, which meant a job could reach /var/run/docker.sock and from there
# enumerate the sibling slots' containers, exec into them, and read their
# GITHUB_TOKEN and workspace — and, because the host is warm, the next jobs'
# too. It also made $HOME shared, which raced pnpm's store install between
# concurrent slots (DataRetrival #2339). One user per slot fixes both (#10).
SLOT_USER_PREFIX="ci-s"
slot_user() { printf '%s%s' "$SLOT_USER_PREFIX" "$1"; }

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*" | tee -a /var/log/ci-host.log; logger -t "$LOG_TAG" -- "$*" 2>/dev/null || true; }
die() { log "FATAL: $*"; exit 1; }

# For any text that came OUT of a scanned tree rather than out of this script.
#
# The cache scan refuses a tree and names the entry that tripped it, which is the
# right thing to do — a refusal that names the tree root and not the cause once
# cost a pool hours of running cold. But that entry's name is chosen by whoever
# wrote the cache, and a filename may contain a newline. Interpolated raw, one
# refusal becomes two log lines and the second can be shaped to look like any
# other line this script emits, including a success verdict.
#
# It cannot change a verdict — the refusal has already happened by the time the
# path is interpolated, and this text never reaches a shell. What it corrupts is
# the log an operator reads when deciding whether a pool went cold for a benign
# reason, which is the one moment that log has to be trustworthy. Length is
# bounded for the same reason: `-quit` yields one entry, but one entry's path can
# be as long as the tree is deep.
safe_for_log() {
  printf '%.300s' "$(printf '%s' "$1" | tr '\n\t' '  ' | tr -d '\000-\037')"
}

# Bounded, like every call this host makes. A host boot that HANGS is worse than
# one that fails: it never registers an agent, never powers off, and bills at
# warm-host size until the controller's register-grace expires — and while it
# waits it counts as a host the pool already has, so the pool does not add the
# one that would have taken the queued job.
CURL_TIMEOUTS=(--connect-timeout 10 --max-time 30)

# --- GitHub rate-limit pause (#1672) -------------------------------------------
#
# Every slot of every host registers through ONE App installation, and that
# installation has one hourly API budget. On 2026-11-05 a pool that doubled at
# once spent it in ten minutes; then ~176 slot loops each retried every 30s,
# every attempt refused with a 403 -- and the hammering earned the token mint a
# secondary (abuse) limit on top. No runner was online for an hour.
#
# So a 403/429 that IS a rate limit writes, host-wide, the epoch until which no
# slot on this host calls GitHub to register: x-ratelimit-reset when the budget
# is spent, retry-after when GitHub names a wait, 60s when it says "rate limit"
# with neither header. The file holds a number and nothing else; only root
# writes it (/run), and it only ever moves later. Bounded to [30s, 65min] so a
# garbled header can neither spin the loop nor park a host for longer than one
# window.
GH_RATE_FILE=/run/ci-gh-rate-limit-until

# rate_limit_note <http_code> <header_dump> [message] -- true when the answer was
# GitHub's rate limit AND the pause is recorded (or a later one already was),
# false for any other refusal -- and false when the pause file cannot be
# written (#1674): a caller that reads true says "pauses registering for Ns",
# and with nothing recorded that N is 0 and the sentence is false.
rate_limit_note() {
  local code="$1" hdr="$2" msg="${3:-}" now rem="" reset="" after="" until cur
  case "$code" in 403 | 429) ;; *) return 1 ;; esac
  [ -n "${GH_RATE_FILE:-}" ] || return 1
  if [ -f "$hdr" ]; then
    rem=$(sed -n 's/^x-ratelimit-remaining:[[:space:]]*\([0-9][0-9]*\).*/\1/Ip' "$hdr" | tail -n 1)
    reset=$(sed -n 's/^x-ratelimit-reset:[[:space:]]*\([0-9][0-9]*\).*/\1/Ip' "$hdr" | tail -n 1)
    after=$(sed -n 's/^retry-after:[[:space:]]*\([0-9][0-9]*\).*/\1/Ip' "$hdr" | tail -n 1)
  fi
  now=$(date +%s)
  if [ -n "$after" ]; then
    until=$((now + after))
  elif [ "$rem" = 0 ] && [ -n "$reset" ]; then
    until=$reset
  else
    case "$msg" in *[Rr]"ate limit"*) until=$((now + 60)) ;; *) return 1 ;; esac
  fi
  [ "$until" -ge $((now + 30)) ] || until=$((now + 30))
  [ "$until" -le $((now + 3900)) ] || until=$((now + 3900))
  cur=$(rate_limit_left)
  [ "$until" -gt $((now + cur)) ] || return 0
  if ! { printf '%s\n' "$until" >"$GH_RATE_FILE.$$" && mv -f "$GH_RATE_FILE.$$" "$GH_RATE_FILE"; }; then
    rm -f "$GH_RATE_FILE.$$"
    log "could not record the GitHub rate-limit pause"
    return 1
  fi
  return 0
}

# rate_limit_left -- seconds until this host may call GitHub to register again;
# 0 when it may now. A file that does not parse is no pause.
rate_limit_left() {
  local u="" now
  [ -n "${GH_RATE_FILE:-}" ] && [ -f "$GH_RATE_FILE" ] && read -r u <"$GH_RATE_FILE" 2>/dev/null
  case "$u" in '' | *[!0-9]*) printf 0; return 0 ;; esac
  now=$(date +%s)
  if [ "$u" -gt "$now" ]; then printf '%s' $((u - now)); else printf 0; fi
}

md() {
  curl "${CURL_TIMEOUTS[@]}" -fsS -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/$1" 2>/dev/null
}

OWNER=$(md "instance/attributes/ci-github-owner")
REPO=$(md "instance/attributes/ci-github-repo")
APP_ID=$(md "instance/attributes/ci-app-id")
INSTALL_ID=$(md "instance/attributes/ci-app-installation-id")
KEY_SECRET=$(md "instance/attributes/ci-app-key-secret")
LABELS=$(md "instance/attributes/ci-runner-labels")
RUNNER_GROUP=$(md "instance/attributes/ci-runner-group")
SLOTS=$(md "instance/attributes/ci-slots")
# How many of the TOP slots take pull-request work only (#1533). Computed by the
# module from the autoscaler headroom; validated below, once SLOTS is known.
INTERACTIVE_SLOTS=$(md "instance/attributes/ci-interactive-slots")
POOL=$(md "instance/attributes/ci-pool")
JOB_SA=$(md "instance/attributes/ci-job-service-account")
BROKER_PORT=$(md "instance/attributes/ci-job-broker-port")
# The Turborepo remote cache this host SERVES to its slots. Empty bucket = the
# layer is off and every slot runs exactly as it did before these keys existed,
# which is what lets a host booted from an older template stay correct.
TURBO_BUCKET=$(md "instance/attributes/ci-turbo-bucket")
TURBO_PREFIX=$(md "instance/attributes/ci-turbo-prefix")
TURBO_PORT=$(md "instance/attributes/ci-turbo-port")
TURBO_DISK_BUDGET=$(md "instance/attributes/ci-turbo-disk-budget-bytes")
TURBO_MAX_ARTIFACT=$(md "instance/attributes/ci-turbo-max-artifact-bytes")
# The run overlay (turbo-cache-server.py header): where OIDC-verified writes of
# ONE run go, the token audience, and the repository a token must name. All
# three empty on an older template = the server stays read-only.
TURBO_RUN_PREFIX=$(md "instance/attributes/ci-turbo-run-prefix")
TURBO_RUN_AUDIENCE=$(md "instance/attributes/ci-turbo-run-audience")
TURBO_RUN_REPOSITORY=$(md "instance/attributes/ci-turbo-run-repository")
# Workflow events allowed to use the overlay; empty = the server's safe default.
TURBO_RUN_EVENTS=$(md "instance/attributes/ci-turbo-run-events")
HOSTNAME_SHORT=$(md "instance/name")
# A UTILITY host (#1635, docs/adr-utility-host.md): one always-on host whose
# slots serve DIFFERENT repositories, one repository per slot. All four keys are
# absent on a pool host, and every path below then reads exactly as it did
# before they existed: every slot serves $REPO with the pool's labels.
#   ci-utility       `true` on a utility host; absent (or `false`) on a pool host
#   ci-slot-repos    comma list, one bare repository name per slot index
#   ci-slot-labels   semicolon list, one per slot index, each a comma list of
#                    labels that slot adds to the host's own
#   ci-cache-seed    `off` skips the image's dependency and tool caches, which
#                    belong to a pool's repository and to nobody on this host
UTILITY=$(md "instance/attributes/ci-utility")
SLOT_REPOS=$(md "instance/attributes/ci-slot-repos")
SLOT_LABEL_SETS=$(md "instance/attributes/ci-slot-labels")
CACHE_SEED=$(md "instance/attributes/ci-cache-seed")
# Registry hosts the job identity authenticates to. Comma-separated, set by the
# module; see write_docker_cred_helpers for why the list is explicit.
REGISTRY_HOSTS=$(md "instance/attributes/ci-registry-hosts")
# The regional Artifact Registry of the host's OWN region is always included:
# the overwhelmingly common case is a repository pulling a builder image it
# publishes alongside its runners, and requiring every estate to spell that out
# would make the failure it prevents the default.
INSTANCE_ZONE=$(md "instance/zone")        # projects/<n>/zones/<region>-<x>
INSTANCE_ZONE=${INSTANCE_ZONE##*/}
HOST_REGION=${INSTANCE_ZONE%-*}

# What the telemetry publisher concatenated above this file expects, under the
# names it expects. Spelled out here rather than passed in metadata where the
# host already knows the value: a second copy of the project id is a second
# thing that can disagree with the machine it is running on.
PROJECT=$(md "project/project-id")
# shellcheck disable=SC2034  # read by telemetry.sh, concatenated ABOVE this file
REGION=$HOST_REGION
# Empty when either half is, rather than the "/" that concatenating two empty
# reads would produce: the emitter below skips on an empty REPO_FULL, and "/" is
# not empty — it is a resource label that publishes and cannot be grouped by.
REPO_FULL=""
if [ -n "${OWNER:-}" ] && [ -n "${REPO:-}" ]; then REPO_FULL="$OWNER/$REPO"; fi
METRIC_PREFIX=$(md "instance/attributes/ci-metric-prefix")
# Tighter than the publisher's default 30. The controller's flush happens inside
# a tick nobody waits on; this one happens on the boot path, in front of the
# agent registering, and AFTER the hydrate's own budget has been accounted for —
# so its worst case is added to that budget rather than covered by it. Two calls
# at 10s is a bound worth stating out loud, not a boot silently doubled.
# shellcheck disable=SC2034  # read by telemetry.sh, concatenated ABOVE this file
TS_MAX_TIME=10

BROKER_PORT=${BROKER_PORT:-8081}

TURBO_PORT=${TURBO_PORT:-8082}
# Set by start_turbo_cache when the layer comes up, and read by install_slot to
# decide whether a slot is told about the cache at all. Declared here so the two
# are not ordered by accident: a slot must never be handed TURBO_API for a
# server that failed to start, because turbo would then spend a request per task
# on a connection refused instead of building.
TURBO_TOKEN=""
TURBO_DISK_BUDGET=${TURBO_DISK_BUDGET:-8589934592}
TURBO_MAX_ARTIFACT=${TURBO_MAX_ARTIFACT:-536870912}

SLOTS=${SLOTS:-1}

# --- background slots (#1533) --------------------------------------------------
#
# Slots 1..BACKGROUND_SLOTS also answer to `background`; the slots above them do
# not. Push and schedule runs ask for `background` (the shared-infra anchor adds
# it), so they can only ever fill the lower slots, and the top INTERACTIVE_SLOTS
# of every host stay free for pull-request jobs -- which ask for no such label
# and so fit every slot. Measured on IntegrateIT 2026-10-10: unpinned PR shards
# waited up to 164s while a 17-job push run held the pool.
#
# Fails closed. The value is rendered by the same template that ships this
# script, so a missing or malformed one is a mis-wired pool, and guessing would
# guess one of two silent failures: `background` on every slot (no PR priority)
# or on none (push work queued forever against a label nothing carries).
case "${INTERACTIVE_SLOTS:-}" in
  '' | *[!0-9]*) die "ci-interactive-slots metadata is '${INTERACTIVE_SLOTS:-}', not a whole number -- refusing to guess which slots push runs may use" ;;
esac
case "$SLOTS" in
  '' | *[!0-9]*) die "ci-slots metadata is '$SLOTS', not a whole number" ;;
esac
[ "$INTERACTIVE_SLOTS" -lt "$SLOTS" ]   || die "ci-interactive-slots ($INTERACTIVE_SLOTS) leaves none of this host's $SLOTS slot(s) for background work -- push runs would queue forever"
# Base 10 explicitly: a hand-edited `010` passes the digit check above and
# bash arithmetic would otherwise read it as octal.
BACKGROUND_SLOTS=$((10#$SLOTS - 10#$INTERACTIVE_SLOTS))

if [ -z "$OWNER" ] || [ -z "$REPO" ]; then
  die "missing ci-github-owner/ci-github-repo metadata"
fi

# --- one repository per slot (#1635) -------------------------------------------
#
# slot_field <list> <separator> <idx> -- the idx-th (1-based) field of <list>,
# empty past its end. Pure, so the self-test runs it rather than reads it.
slot_field() { # <list> <separator> <idx>
  local rest="$1$2" n=1 f
  while [ -n "$rest" ]; do
    f=${rest%%"$2"*}
    rest=${rest#*"$2"}
    [ "$n" = "$3" ] && { printf '%s' "$f"; return 0; }
    n=$((n + 1))
  done
  return 0
}

# slot_field_count <list> <separator> -- how many fields, 0 for an empty list.
slot_field_count() { # <list> <separator>
  local rest="$1$2" n=0
  [ -n "$1" ] || { printf '0'; return 0; }
  while [ -n "$rest" ]; do rest=${rest#*"$2"}; n=$((n + 1)); done
  printf '%s' "$n"
}

# slot_repo <idx> -- the repository slot <idx> registers with and mints for.
# $REPO on a pool host, where ci-slot-repos is absent.
slot_repo() { # <idx>
  if [ -n "${SLOT_REPOS:-}" ]; then
    slot_field "$SLOT_REPOS" , "$1"
  else
    printf '%s' "$REPO"
  fi
}

# Fails CLOSED, both ways round. A pool host carrying per-slot repositories
# would register runners for repositories its controller does not size and its
# job identity was never granted to; a utility host without them would register
# every slot for ci-github-repo and leave the others' jobs queued for a day.
case "${UTILITY:-}" in
  '' | false) UTILITY=false ;;
  true) ;;
  *) die "ci-utility metadata is '$(safe_for_log "$UTILITY")', not true or false" ;;
esac
case "${CACHE_SEED:-}" in
  '' | on) CACHE_SEED=on ;;
  off) ;;
  *) die "ci-cache-seed metadata is '$(safe_for_log "$CACHE_SEED")', not on or off" ;;
esac
if [ "$UTILITY" = true ]; then
  [ -n "$SLOT_REPOS" ] || die "ci-utility=true but ci-slot-repos is empty -- refusing to guess which repository each slot serves"
  [ "$(slot_field_count "$SLOT_REPOS" ,)" = "$((10#$SLOTS))" ] ||
    die "ci-slot-repos names $(slot_field_count "$SLOT_REPOS" ,) repositories for $SLOTS slot(s) -- one per slot"
  for _i in $(seq 1 "$SLOTS"); do
    _r=$(slot_field "$SLOT_REPOS" , "$_i")
    case "$_r" in
      "" | *[!A-Za-z0-9_.-]*) die "ci-slot-repos field $_i is '$(safe_for_log "$_r")', not a bare repository name" ;;
    esac
  done
  if [ -n "$SLOT_LABEL_SETS" ]; then
    [ "$(slot_field_count "$SLOT_LABEL_SETS" ';')" = "$((10#$SLOTS))" ] ||
      die "ci-slot-labels has $(slot_field_count "$SLOT_LABEL_SETS" ';') entries for $SLOTS slot(s) -- one per slot, separated by ';'"
    case "$SLOT_LABEL_SETS" in
      *[!A-Za-z0-9_.:,\;-]*) die "ci-slot-labels carries a character this host will not put in a JSON body" ;;
    esac
  fi
  unset _i _r
elif [ -n "$SLOT_REPOS$SLOT_LABEL_SETS" ]; then
  die "ci-slot-repos/ci-slot-labels are set but ci-utility is not true -- a pool host serves ci-github-repo on every slot"
fi

# --- host affinity label ------------------------------------------------------
#
# Every agent on this host also answers to `host-<instance-name>`, which is what
# lets a workflow run keep all of its jobs on the host its first job landed on
# (docs/adr-pr-host-affinity.md). GitHub sends a job to any runner whose label
# set is a SUPERSET of `runs-on`, so an extra label costs nothing to a workflow
# that does not name it, and is the only thing that will serve one that does.
#
# Appended here rather than set in metadata, because the module cannot know an
# instance name a MIG assigns at creation time.
#
# Fails closed. A host that could not read its own name would register agents
# indistinguishable from every other host's, and a pinned job would then queue
# against a label nothing answers until GitHub cancels it a day later. Every
# other value on this path comes from the same metadata server, so this is not a
# new dependency — only a new reason to insist it answered.
[ -n "${HOSTNAME_SHORT:-}" ] || die "could not read instance/name from metadata — without it this host cannot publish its affinity label, and a pinned job would queue against a label nothing answers"
HOST_LABEL="host-$HOSTNAME_SHORT"
LABELS="${LABELS:+$LABELS,}$HOST_LABEL"

# The label list ONE slot registers with: the pool's, plus `background` on the
# lower BACKGROUND_SLOTS slots only, plus `ci-unheld` when the slot loop found
# the host admissible to a new run at mint time (#1600, host_admissible). A pure
# function of its arguments so the self-test can run it for every slot of a host
# rather than trust its text.
#
# On a utility host (#1635) a slot also carries its own entry of ci-slot-labels
# -- `<Repo>-util` (or `<Repo>-lane` on the lane host), which is what that
# repository's jobs ask for. The host reads no suffix itself. Absent on a
# pool host, where nothing is added.
slot_labels() { # <idx> [unheld:0|1]
  local out="$LABELS" extra=""
  [ -z "${SLOT_LABEL_SETS:-}" ] || extra=$(slot_field "$SLOT_LABEL_SETS" ';' "$1")
  if [ -n "$extra" ]; then
    out="$out,$extra"
  fi
  if [ "$1" -le "$BACKGROUND_SLOTS" ]; then
    out="$out,background"
  fi
  if [ "${2:-0}" = 1 ]; then
    out="$out,ci-unheld"
  fi
  printf '%s' "$out"
}

# --- reservation-aware placement (#1600) --------------------------------------
#
# The shared-infra anchor lands on whichever slot GitHub hands it and only THEN
# asks ci-pin-hold for the host. On a pool where several runs hold hosts, an
# anchor that needs a host of its own kept landing on one somebody else holds,
# was refused (`foreign_live`), and its run went unpinned -- or, for a consumer
# whose isolated work must not run unpinned, did not run at all.
#
# So a host says, in a label, whether it would admit a new run: `ci-unheld` is
# on a slot's registration only while host_admissible is true, and an anchor
# that opts in (`require-unheld-host`) asks for it. The slot loop keeps the
# label honest in both directions -- an idle runner minted under the other
# answer is withdrawn and minted again (install_slot_loop).
#
# The label is ROUTING, never admission. ci-pin-hold still decides, under its
# lock, and two anchors that reach one free host inside the relabel window get
# one `pinned=1` and one `pinned=0` exactly as before. Nothing here releases,
# renews, adopts or shortens a hold.
#
# host_admissible <record> <now> <boot-id> -- true iff `ci-pin-hold --run <a
# new id>` would answer pinned=1 now. The exact mirror of its admission: no
# record, one that does not parse, or one from an earlier boot is admissible
# (ci-pin-hold reads all three as absent); a live hold is not; an EXPIRED
# reservation is not either until the sweeper has released it, because
# ci-pin-hold refuses that one too. A mirror that disagreed would advertise a
# host the anchor is then refused on -- the collision this label removes -- or
# hide one it would have been given.
host_admissible() { # <record> <now> <boot-id>
  local run="" slot="" ttl="" expiry="" reserve=0 boot="" k v
  [ -f "$1" ] || return 0
  while IFS='=' read -r k v; do
    case "$k" in
      run) run="$v" ;; slot) slot="$v" ;; ttl) ttl="$v" ;;
      expiry) expiry="$v" ;; reserve) reserve="$v" ;; boot) boot="$v" ;;
    esac
  done <"$1" 2>/dev/null || return 0
  case "$run:$slot:$ttl:$expiry:$reserve" in
    ?*:[0-9]*:[0-9]*:[0-9]*:[01]) ;;
    *) return 0 ;;
  esac
  [ "$boot" = "$3" ] || return 0
  [ "$expiry" -gt "$2" ] && return 1
  [ "$reserve" = 1 ] && return 1
  return 0
}
[ -d "$RUNNER_HOME" ] || die "golden image is missing $RUNNER_HOME — this host was booted from the wrong image, and booting a bare image here would reintroduce the per-job install cost this pool removes"

# --- GitHub App installation token -------------------------------------------
#
# Registration needs a short-lived token, so it is minted on the host from the
# App private key rather than baked anywhere. The key itself is read from Secret
# Manager at boot and never written to disk unencrypted for longer than the
# signing call.
#
# gh_token [register|run-status] [repo] -- the scope is NAMED, from the fixed
# table below, never passed as JSON: a caller cannot widen what this host may
# mint. The repository is the one the token is scoped to, ONE bare name; it
# defaults to ci-github-repo, and a utility host's slot loop names its slot's
# own (#1635), so a slot never holds a token for a sibling slot's repository.
# A third argument, `with-expiry`, adds a second line: the epoch GitHub's
# `expires_at` names, or 0 when it does not parse (gh_token_cached, #1674).
gh_token() {
  local key jwt header payload now perms repo="${2:-$REPO}" want_exp="${3:-}"
  case "${1:-register}" in
    register) perms='{"administration":"write"}' ;;
    # The pin sweep asking whether the run that holds this host has finished
    # (install_pin_run_status). Read-only, and a separate token: the
    # registration token gains nothing.
    run-status) perms='{"actions":"read"}' ;;
    *) log "refusing to mint: '$(safe_for_log "$1")' is not a named scope"; return 1 ;;
  esac
  key=$(gcloud secrets versions access latest --secret="$KEY_SECRET" 2>/dev/null)
  [ -n "$key" ] || { log "could not read App key from secret $KEY_SECRET"; return 1; }

  b64() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

  now=$(date +%s)
  header=$(printf '{"alg":"RS256","typ":"JWT"}' | b64)
  # 9 minutes: GitHub rejects a JWT with more than 10 minutes of life, and a
  # little clock skew must fit inside the difference.
  payload=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$((now - 60))" "$((now + 540))" "$APP_ID" | b64)

  local sig
  sig=$(printf '%s.%s' "$header" "$payload" \
    | openssl dgst -sha256 -sign <(printf '%s' "$key") | b64)
  jwt="$header.$payload.$sig"

  # THE JWT IS NOT AN ARGUMENT, and that is the same security property cache_fetch
  # spells out below: /proc/<pid>/cmdline is world-readable, the slot units are not
  # ordered against google-startup-scripts.service, and on a reboot of a WARM host
  # this runs while already-registered agents are executing job code. This token is
  # worth more than the instance token that motivated the pattern — it mints
  # installation tokens for the whole installation.
  #
  # `printf` is a shell builtin, so nothing execs with the JWT in ITS argv either,
  # and the config file is a process substitution: the fd belongs to root, it has
  # no name a slot user could open, and it is gone when curl exits.
  #
  # DOWN-SCOPED (#1419): ONE repository, ONE permission. An unscoped mint carries
  # every permission the App holds on every repository of the installation, and
  # this host runs untrusted job code. The `register` token serves
  # generate-jitconfig and the runner DELETE below, which need Administration:
  # write and nothing else; the `run-status` token serves one GET of one run,
  # which needs Actions: read and nothing else
  # (metadata: read is implicit on every token). A refused scoped mint is FATAL
  # to this boot and never retried unscoped: widening the token to get past a
  # 422 is exactly the exposure the scope removes.
  #
  # The repository is interpolated into the body, so it must be a bare repository
  # name — the same shape variables.tf validates. Built with printf: the host has
  # no jq.
  case "$repo" in
    "" | *[!A-Za-z0-9_.-]*) log "refusing to mint: '$(safe_for_log "$repo")' is not a bare repository name"; return 1 ;;
  esac
  local body resp code hdr msg
  body=$(printf '{"repositories":["%s"],"permissions":%s}' "$repo" "$perms")
  # The response HEADERS go to a file (rate_limit_note reads them on a refusal);
  # they carry no credential. Body and status stay in one capture, never a file:
  # the body IS the token.
  hdr=$(mktemp 2>/dev/null) || hdr=/dev/null
  resp=$(curl "${CURL_TIMEOUTS[@]}" -sS -X POST -D "$hdr" -w '\n%{http_code}' \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "$jwt") \
    -H "Accept: application/vnd.github+json" \
    -d "$body" \
    "https://api.github.com/app/installations/$INSTALL_ID/access_tokens") || resp=$'\n000'
  code=${resp##*$'\n'}
  if [ "$code" != 201 ]; then
    local hint=""
    [ "$code" = 422 ] && hint=" -- the installation lacks that permission or does not select this repository; NOT retried unscoped"
    # The message only, never the body: a 2xx body is a token.
    msg=$(printf '%s' "${resp%$'\n'*}" | sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    case "$code" in 403 | 429) rate_limit_note "$code" "$hdr" "$msg" && hint=" -- GitHub's rate limit; this host pauses registering for $(rate_limit_left)s" ;; esac
    [ "$hdr" = /dev/null ] || rm -f -- "$hdr"
    log "installation token mint (repo $repo, scope $perms) refused: HTTP $code $msg$hint"
    return 1
  fi
  [ "$hdr" = /dev/null ] || rm -f -- "$hdr"
  # The token goes out with NO newline after it. sed ends the line it prints
  # whenever GitHub's body ends in a newline, and with-expiry then wrote
  # "token\n\nexpiry": gh_token_cached read the expiry as "\n<epoch>", stored 0,
  # and never reused a token -- two mints a job on every host, the busy hours'
  # quota exhaustion on 2026-12-10. Measured on a live host, not inferred.
  local tok
  tok=$(printf '%s' "${resp%$'\n'*}" | sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
  printf '%s' "$tok"
  if [ "$want_exp" = with-expiry ]; then
    local at exp
    at=$(printf '%s' "${resp%$'\n'*}" | sed -n 's/.*"expires_at"[[:space:]]*:[[:space:]]*"\([0-9TZ:.+-]*\)".*/\1/p')
    exp=$( [ -n "$at" ] && date -u -d "$at" +%s 2>/dev/null)
    case "$exp" in '' | *[!0-9]*) exp=0 ;; esac
    printf '\n%s' "$exp"
  fi
}

# --- the installation token, reused (#1674) ----------------------------------
#
# A token lives about an hour. Minting one per generate-jitconfig and per runner
# DELETE spent one extra call of the installation's hourly budget on each, and
# the mint is where GitHub's secondary limit bit first. On 2026-12-07 the one
# installation every pool shares (5650/h) ran out every hour around :15.
#
# gh_token_cached <register|run-status> <repo> -- sets GH_TOK, in THIS shell, to
# a token for that scope and repository: the one already held while more than
# five minutes of its life remain, a fresh mint otherwise. GH_TOK_FRESH is 1 when
# it was just minted, 0 when it came from the cache -- a caller handed a 401 on a
# cached token forgets it and asks again (gh_token_forget); a 401 on a fresh one
# is a real refusal.
#
# MEMORY ONLY. The token is held in shell variables of the root process that
# asked (the slot loop), never written to a file and never put in an argument
# (printf -v is a builtin). It is gone when that process exits. A caller must
# therefore NOT run it in a subshell: the cache would die with the subshell, and
# every call would be a mint again.
#
# ONE ENTRY PER SCOPE, never shared: a `register` token is never handed out for
# `run-status` or the other way round, and an entry for another repository is a
# miss. Minting is still gh_token's, so a refused scoped mint stays fatal and is
# never retried unscoped.
gh_token_cached() {
  local scope="${1:-register}" repo="${2:-$REPO}" k now out exp
  GH_TOK="" GH_TOK_FRESH=0
  case "$scope" in
    register) k=REG ;;
    run-status) k=RUN ;;
    *) log "refusing to mint: '$(safe_for_log "$scope")' is not a named scope"; return 1 ;;
  esac
  local t="GH_TOK_$k" e="GH_TOK_${k}_EXP" r="GH_TOK_${k}_REPO"
  now=$(date +%s)
  if [ -n "${!t:-}" ] && [ "${!r:-}" = "$repo" ] && [ "$now" -lt $((${!e:-0} - 300)) ]; then
    GH_TOK=${!t}
    return 0
  fi
  gh_token_forget "$scope"
  out=$(gh_token "$scope" "$repo" with-expiry) || return 1
  GH_TOK=${out%%$'\n'*}
  [ -n "$GH_TOK" ] || return 1
  exp=${out#*$'\n'}
  case "$out" in *$'\n'*) ;; *) exp=0 ;; esac
  case "$exp" in '' | *[!0-9]*) exp=0 ;; esac
  printf -v "$t" '%s' "$GH_TOK"
  printf -v "$e" '%s' "$exp"
  printf -v "$r" '%s' "$repo"
  GH_TOK_FRESH=1
  return 0
}

# gh_token_forget <register|run-status> -- drop that scope's cached token.
gh_token_forget() {
  # shellcheck disable=SC2034  # read indirectly by gh_token_cached (${!t}, ${!e})
  case "${1:-register}" in
    register) GH_TOK_REG="" GH_TOK_REG_EXP=0 GH_TOK_REG_REPO="" ;;
    run-status) GH_TOK_RUN="" GH_TOK_RUN_EXP=0 GH_TOK_RUN_REPO="" ;;
  esac
  return 0
}

# --- just-in-time registration (#1481) ----------------------------------------
#
# A slot is registered for ONE job at a time, by its root slot loop
# (install_slot_loop), and by nothing a job can reach. Each pass mints a fresh
# just-in-time runner through generate-jitconfig with the down-scoped
# installation token above -- the same single permission, Administration: write,
# the registration token it replaces needed, so no grant changes. There is no
# repository-wide registration token on this host any more: a JIT config starts
# exactly one runner, under exactly one name, for exactly one job.
#
# WHO CAN READ WHAT. Every credential here is held by root:
#   * the App JWT and the installation token never leave gh_token/curl (-K from
#     a process substitution, never argv; see gh_token);
#   * the API response is piped -- printf is a builtin, so nothing execs with it
#     in argv -- into python3 reading STDIN, and the config it emits is written
#     to $JIT_DIR/<idx>.env: directory root 0700, file root 0600, never logged;
#   * systemd (PID 1, root) reads that file as the agent unit's EnvironmentFile
#     when it spawns the agent, and the unit's ExecStartPost removes it as soon
#     as the agent has exec'd (Type=exec, so PID 1 waits for the exec first).
# The agent receives it as ACTIONS_RUNNER_INPUT_JITCONFIG, which actions/runner
# reads as `--jitconfig`, masks as a secret and deletes from its own block. It
# is never in any argv.
#
# WHAT A JOB CAN STILL SEE, stated rather than implied: the agent and the job
# run as the same slot uid, so the job can read its OWN agent's environment and
# the .runner/.credentials the agent writes from it. No design can hide that one
# credential from the job it serves, and it is worth nothing beyond that job:
# the runner is ephemeral, GitHub assigns it one job, and the loop deletes it
# again after the agent exits. The next config is minted only AFTER the slot
# reset has killed every process of the slot uid, so nothing job N left behind
# is alive when job N+1's config exists. No job ever reads a credential for
# another slot or for a future job.
#
# --disableupdate UNDER JIT. generate-jitconfig takes no such parameter, and the
# agent reads DisableUpdate (and Ephemeral) from the .runner file the config
# carries. So that entry is rewritten here with disableUpdate=true and
# ephemeral=true before the config is handed over, and the image's pinned agent
# version keeps holding exactly as `config.sh --disableupdate` made it hold: a
# forced self-update would leave run.sh alive with the agent OFFLINE
# (DataRetrival #2281), and upgrades ship by rebuilding the image.
JIT_DIR=/run/ci-jit

# runner_group_id -- the integer generate-jitconfig requires. A repository-level
# runner is in the default group, id 1. A group NAME cannot be resolved with a
# repository-scoped token (that is an organization API), so it is refused rather
# than silently registered somewhere else.
runner_group_id() {
  case "${RUNNER_GROUP:-}" in
    "" | Default | default) printf '1' ;;
    *[!0-9]*) log "runner group '$(safe_for_log "$RUNNER_GROUP")' is a name; a repository-scoped token cannot resolve it to the id generate-jitconfig needs -- set the numeric id"; return 1 ;;
    *) printf '%s' "$RUNNER_GROUP" ;;
  esac
}

# jit_labels_json <idx> -- the slot's labels as a JSON array. config.sh added
# self-hosted/Linux/X64 by itself; generate-jitconfig documents only the labels
# it is given, so they are named. Each label is checked against a conservative
# alphabet because it is interpolated into a JSON body (the host has no jq).
jit_labels_json() { # <idx> [unheld:0|1]
  local out="" seen="," l all
  all="self-hosted,Linux,X64,$(slot_labels "$1" "${2:-0}")"
  local IFS=,
  for l in $all; do
    [ -n "$l" ] || continue
    case "$l" in *[!A-Za-z0-9_.:-]*) log "label '$(safe_for_log "$l")' has a character this host will not put in a JSON body"; return 1 ;; esac
    case "$seen" in *",$l,"*) continue ;; esac
    seen="$seen$l,"
    out="$out${out:+,}\"$l\""
  done
  printf '[%s]' "$out"
}

# mint_jit <idx> <envfile> -- register one just-in-time runner for slot <idx>,
# write its config to <envfile> (root 0600) and set JIT_ID to the runner's id.
# Called in the loop's OWN shell, not in $(...): its token comes from
# gh_token_cached, whose cache must outlive the call (#1674).
#
# The name is UNIQUE per registration: an ephemeral runner's deletion propagates
# asynchronously, and reusing a name inside that window is a 409. One retry under
# a fresh name on a 409; anything else fails the pass and the loop retries.
#
# <repo> is REQUIRED (#1635): the runner is registered in it and the token that
# registers it is scoped to it alone. A caller that forgot it gets nothing, not
# a runner in ci-github-repo that the slot's own repository's jobs never reach.
mint_jit() { # <idx> <envfile> <unheld:0|1> <repo>
  local idx="$1" envfile="$2" repo="${4:-}" tok group labels name body resp code out id renamed hdr msg hint
  [ -n "$repo" ] || { log "slot $idx: mint_jit was not told which repository -- not registering"; return 1; }
  group=$(runner_group_id) || return 1
  labels=$(jit_labels_json "$idx" "${3:-0}") || return 1
  # shellcheck disable=SC2034  # read by the generated slot-loop.sh (id=$JIT_ID)
  JIT_ID=""
  gh_token_cached register "$repo" || return 1
  tok=$GH_TOK
  hdr=$(mktemp 2>/dev/null) || hdr=/dev/null
  renamed=0
  while :; do
    name="$HOSTNAME_SHORT-s$idx-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    body=$(printf '{"name":"%s","runner_group_id":%s,"labels":%s,"work_folder":"_work"}' "$name" "$group" "$labels")
    # Body and status in one capture, never a file: the body IS the credential.
    # Only the response headers go to a file, for rate_limit_note.
    resp=$(curl "${CURL_TIMEOUTS[@]}" -sS -X POST -D "$hdr" -w '\n%{http_code}' \
      -K <(printf 'header = "Authorization: Bearer %s"\n' "$tok") \
      -H "Accept: application/vnd.github+json" \
      -d "$body" \
      "https://api.github.com/repos/$OWNER/$repo/actions/runners/generate-jitconfig") || resp=$'\n000'
    code=${resp##*$'\n'}
    # A 401 on the CACHED token (#1674): revoked or expired early. Forgotten,
    # minted afresh, and asked once more; a 401 on a fresh one is a refusal.
    if [ "$code" = 401 ]; then
      gh_token_forget register
      if [ "$GH_TOK_FRESH" = 0 ]; then
        log "slot $idx: the cached installation token was refused (HTTP 401) -- minting a fresh one"
        gh_token_cached register "$repo" || { [ "$hdr" = /dev/null ] || rm -f -- "$hdr"; return 1; }
        tok=$GH_TOK
        continue
      fi
    fi
    if [ "$code" = 409 ] && [ "$renamed" = 0 ]; then
      renamed=1
      log "slot $idx: runner name $name is still being released (HTTP 409) -- retrying once under a fresh name"
      continue
    fi
    break
  done
  if [ "$code" != 201 ]; then
    # The message only, never the body: a 2xx body is a credential.
    msg=$(printf '%s' "${resp%$'\n'*}" | sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -c 200)
    hint=""
    case "$code" in 403 | 429) rate_limit_note "$code" "$hdr" "$msg" && hint=" -- GitHub's rate limit; this host pauses registering for $(rate_limit_left)s" ;; esac
    [ "$hdr" = /dev/null ] || rm -f -- "$hdr"
    log "slot $idx: generate-jitconfig refused: HTTP $code $msg$hint"
    return 1
  fi
  [ "$hdr" = /dev/null ] || rm -f -- "$hdr"
  # STDIN, not argv; stderr dropped so a parse error can never echo a fragment.
  out=$(printf '%s' "${resp%$'\n'*}" | python3 -I -c '
import base64, json, sys
r = json.load(sys.stdin)
rid = int(r["runner"]["id"])
cfg = json.loads(base64.b64decode(r["encoded_jit_config"]))
key = next(k for k in cfg if k.lower() == ".runner")
s = json.loads(base64.b64decode(cfg[key]).decode("utf-8-sig"))
for want in ("disableUpdate", "ephemeral"):
    s[next((k for k in s if k.lower() == want.lower()), want)] = True
cfg[key] = base64.b64encode(json.dumps(s).encode()).decode()
sys.stdout.write("%d\n%s" % (rid, base64.b64encode(json.dumps(cfg).encode()).decode()))
' 2>/dev/null) || { log "slot $idx: the just-in-time config did not parse -- not starting an agent on it"; return 1; }
  id=${out%%$'\n'*}
  case "$id" in '' | *[!0-9]*) log "slot $idx: the just-in-time config carried no runner id"; return 1 ;; esac
  if ! ( umask 077
         mkdir -p "$JIT_DIR" && chown root:root "$JIT_DIR" && chmod 0700 "$JIT_DIR" &&
         printf 'ACTIONS_RUNNER_INPUT_JITCONFIG=%s\n' "${out#*$'\n'}" >"$envfile.tmp" &&
         mv -f "$envfile.tmp" "$envfile" ); then
    rm -f "$envfile.tmp" "$envfile"
    log "slot $idx: could not write the just-in-time config -- withdrawing runner $id"
    delete_runner "$id" "$repo" || true
    return 1
  fi
  # shellcheck disable=SC2034  # read by the generated slot-loop.sh (id=$JIT_ID)
  JIT_ID=$id
}

# delete_runner <id> -- remove a runner this host registered. 204 and 404 both
# mean gone. 422 means GitHub has a job on it, and that refusal is the whole
# safety of calling this on an agent that might just have been assigned one: the
# job is never taken away from here.
#
# <repo> is REQUIRED (#1635), for mint_jit's reason: the runner lives in the
# repository it was minted in, and a delete sent to another one answers 404 --
# which reads as "gone" and leaves the runner registered for ever.
delete_runner() { # <id> <repo>
  local code repo="${2:-}" again
  [ -n "$repo" ] || { log "runner $1: delete_runner was not told which repository -- not deleting"; return 1; }
  gh_token_cached register "$repo" || return 1
  for again in 0 1; do
    code=$(curl "${CURL_TIMEOUTS[@]}" -s -o /dev/null -w '%{http_code}' -X DELETE \
      -K <(printf 'header = "Authorization: Bearer %s"\n' "$GH_TOK") \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com/repos/$OWNER/$repo/actions/runners/$1")
    # A 401 on the cached token (#1674): forgotten, and asked once more on a
    # fresh one. A 401 on a token minted for this very call is a refusal.
    [ "$code" = 401 ] || break
    gh_token_forget register
    [ "$again" = 0 ] && [ "$GH_TOK_FRESH" = 0 ] || break
    gh_token_cached register "$repo" || return 1
  done
  case "$code" in 204 | 404) return 0 ;; esac
  log "runner $1: delete answered HTTP ${code:-none}"
  return 1
}


# --- metadata fence -----------------------------------------------------------
#
# Job code must not be able to reach the instance metadata server. It would
# otherwise mint an access token for THIS host's service account, which can read
# the GitHub App private key out of Secret Manager and delete instances — i.e.
# any workflow on a fork-able branch owns the fleet (the #1958 finding on the
# pool this replaces).
#
# Fenced per JOB UID, and there is now one per slot: `runner` (the legacy job
# account, still fenced so nothing that runs as it can reach metadata either)
# plus `ci-s1..ci-sN`. A rootless container's traffic leaves through
# slirp4netns as the slot user, so the OUTPUT owner rule covers a job's
# containers as well as the job itself; the DOCKER-USER rule stays as the guard
# for any rootful bridge traffic that still exists. Root is deliberately NOT
# fenced — this script and the controller's probes need metadata.
#
# Fails CLOSED: a host that cannot install the fence must not serve jobs.
fence_uid() { # <user>
  local md_ip="169.254.169.254" u="$1" proto

  iptables -w -C OUTPUT -d "$md_ip" -m owner --uid-owner "$u" -j REJECT 2>/dev/null \
    || iptables -w -I OUTPUT 1 -d "$md_ip" -m owner --uid-owner "$u" -j REJECT \
    || return 1

  # ...except DNS, which lives on the SAME address. 169.254.169.254 is both the
  # metadata server (HTTP, port 80) and the VPC resolver (port 53), and a
  # container gets it as its only nameserver: the daemon copies the host's
  # UPSTREAM resolver into the container, and on GCE that upstream is the
  # metadata address.
  #
  # A blanket REJECT therefore took name resolution away from every container a
  # job starts, while leaving it intact for the job itself — the job talks to
  # systemd-resolved on 127.0.0.53, a container cannot. The symptom is
  # `Temporary failure in name resolution` inside the container, which reads as
  # a broken upstream registry rather than as host policy.
  #
  # Port 53 is not a credential path: the metadata server serves tokens over
  # HTTP on port 80 only, and the REJECT above still covers it. Verified on a
  # live host — names resolve inside the container, the token endpoint times out.
  for proto in udp tcp; do
    iptables -w -C OUTPUT -d "$md_ip" -p "$proto" --dport 53 -m owner --uid-owner "$u" -j ACCEPT 2>/dev/null \
      || iptables -w -I OUTPUT 1 -d "$md_ip" -p "$proto" --dport 53 -m owner --uid-owner "$u" -j ACCEPT \
      || return 1
  done
}

fence_metadata() {
  local md_ip="169.254.169.254" i

  fence_uid runner || return 1
  for i in $(seq 1 "$SLOTS"); do
    fence_uid "$(slot_user "$i")" || return 1
  done

  # DOCKER-USER is created by dockerd and consulted before docker's own rules.
  # Create it only as a fallback so the rule still exists if dockerd is late.
  iptables -w -N DOCKER-USER 2>/dev/null || true
  iptables -w -C FORWARD -j DOCKER-USER 2>/dev/null \
    || iptables -w -I FORWARD 1 -j DOCKER-USER || return 1
  iptables -w -C DOCKER-USER -d "$md_ip" -j REJECT 2>/dev/null \
    || iptables -w -I DOCKER-USER 1 -d "$md_ip" -j REJECT \
    || return 1
}

# --- job credential broker ----------------------------------------------------
#
# The fence above removes the host identity from job code. Deploy workflows in
# this fleet legitimately need ADC (`gcloud builds submit`,
# `gcloud run services describe`), so the credential comes back from a WEAKER
# identity instead: the broker vends tokens for the job service account only.
# See scripts/job-metadata-broker.py.
#
# No job service account configured = no ADC for jobs, and that is a valid pool
# for a repository whose CI never touches GCP. It is never a silent downgrade to
# the host identity.
start_job_broker() {
  local src
  src=$(md "instance/attributes/ci-job-broker-py")
  [ -n "$src" ] || { log "job broker source missing from metadata"; return 1; }

  printf '%s' "$src" >/opt/ci/job-metadata-broker.py
  chmod 0755 /opt/ci/job-metadata-broker.py

  cat >/etc/systemd/system/ci-job-broker.service <<EOF
[Unit]
Description=CI job credential broker ($POOL)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
# Root, deliberately: the broker is the ONLY thing on this host that may talk to
# the real metadata server on job code's behalf, and it hands back a token for a
# different, weaker account.
User=root
Environment=CI_JOB_SERVICE_ACCOUNT=$JOB_SA
# Every slot has its OWN loopback now (it has its own network namespace), so a
# broker bound to 127.0.0.1 in the host namespace is unreachable from any of
# them. It binds all addresses instead — including each slot's gateway address —
# and setup_slot_networking REJECTs this port on the primary interface so
# nothing off this host can reach it.
Environment=CI_BROKER_HOST=0.0.0.0
Environment=CI_BROKER_PORT=$BROKER_PORT
ExecStart=/usr/bin/python3 /opt/ci/job-metadata-broker.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now ci-job-broker.service >>/var/log/ci-host.log 2>&1 || return 1

  # Prove it before any agent registers: a broker that looks up but vends
  # nothing turns every deploy job into a confusing auth failure at step time.
  local i
  for i in $(seq 1 30); do
    # Bounded so a broker that ACCEPTS but never answers cannot turn a 30x2s
    # readiness probe into an unbounded wait.
    if curl "${CURL_TIMEOUTS[@]}" -fsS -H "Metadata-Flavor: Google" \
      "http://127.0.0.1:$BROKER_PORT/computeMetadata/v1/instance/service-accounts/default/token" \
      >/dev/null 2>&1; then
      log "job credential broker serving $JOB_SA on 127.0.0.1:$BROKER_PORT"
      return 0
    fi
    sleep 2
  done
  return 1
}

# --- the Turborepo remote cache this host serves ------------------------------
#
# The repository configures nothing. A monorepo's build cache is the largest
# remaining win on this fleet (docs/ci-optimization-catalog.md, 4.4), and the one
# repository that built one by hand ran it COLD for weeks without noticing,
# because a hand-wired cache fails as a warning per artifact in a green run. So
# the host serves it and points every slot at it, the same way it serves job
# credentials: one thing to get right, in one place, reviewed with the module.
#
# READ-ONLY, and that is not a stage on the way to something else — see the
# header of turbo-cache-server.py. A host runs pull-request code; a cache that
# job code could write is one pull request handing the next build a tarball that
# is unpacked into its output tree and treated as its own result. The one write
# it takes is the run overlay's: a verified run's OWN entries, in `turbo-run/`,
# which no other run and never the trusted prefix sees.
#
# Fails OPEN. Every failure here costs cache hits and nothing else, and a host
# that refused to register over a cache would turn a speed layer into an
# outage — the exact trade the snapshot layer already declines.
start_turbo_cache() {
  local src
  src=$(md "instance/attributes/ci-turbo-cache-py")
  [ -n "$src" ] || { log "turbo cache: server source missing from metadata"; return 1; }

  printf '%s' "$src" >/opt/ci/turbo-cache-server.py
  chmod 0755 /opt/ci/turbo-cache-server.py

  # A per-BOOT token, generated here and never persisted. It is not the security
  # boundary — the port is REJECTed on the primary interface and every slot on
  # this host may read the same artifacts anyway (see _authorized in the
  # server) — so its whole job is to make a workflow that points TURBO_API
  # somewhere else, or brings a token of its own, fail loudly instead of reading
  # this cache under a team name that means nothing here.
  # Held in a local until the server has ANSWERED, and only then published as
  # TURBO_TOKEN: install_slot reads that variable as "the cache is up", so
  # setting it here would point every slot at a server this function is about to
  # give up on.
  local tok
  tok=$(openssl rand -hex 16 2>/dev/null) || tok=""
  [ -n "$tok" ] || { log "turbo cache: could not generate a token"; return 1; }

  cat >/etc/systemd/system/ci-turbo-cache.service <<EOF
[Unit]
Description=Turborepo remote cache, read-only ($POOL)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
# Root, for the same reason the job broker is: this is the only thing on the
# host that may hold the host identity's token, which is what reads the store.
# Job code cannot reach that token — the slot namespaces REJECT the metadata
# server and /proc of a root process is invisible under hidepid=2.
User=root
Environment=CI_TURBO_BUCKET=$TURBO_BUCKET
Environment=CI_TURBO_PREFIX=$TURBO_PREFIX
Environment=CI_TURBO_TOKEN=$tok
Environment=CI_TURBO_DISK_BUDGET_BYTES=$TURBO_DISK_BUDGET
Environment=CI_TURBO_MAX_ARTIFACT_BYTES=$TURBO_MAX_ARTIFACT
# The run overlay: a PUT is stored only for a verified GitHub OIDC token of this
# audience and repository, under this prefix + the token's own run. Empty = off.
Environment=CI_TURBO_RUN_PREFIX=$TURBO_RUN_PREFIX
Environment=CI_TURBO_RUN_AUDIENCE=$TURBO_RUN_AUDIENCE
Environment=CI_TURBO_RUN_REPOSITORY=$TURBO_RUN_REPOSITORY
Environment=CI_TURBO_RUN_EVENTS=$TURBO_RUN_EVENTS
# Every slot has its own network namespace and therefore its own loopback, so a
# server bound to 127.0.0.1 in the host namespace is reachable from none of
# them. It binds every address — including each slot's gateway — and
# setup_slot_networking REJECTs this port on the primary interface, exactly as
# it does for the broker.
Environment=CI_TURBO_HOST=0.0.0.0
Environment=CI_TURBO_PORT=$TURBO_PORT
ExecStart=/usr/bin/python3 /opt/ci/turbo-cache-server.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now ci-turbo-cache.service >>/var/log/ci-host.log 2>&1 || return 1

  # Prove it answers before a slot is told to trust it. `status` is the call
  # turbo makes first and the one that decides whether the client uses the cache
  # at all, so a server that listens but cannot answer it is a server that turns
  # itself off in every build while looking up here.
  local i
  for i in $(seq 1 15); do
    if curl "${CURL_TIMEOUTS[@]}" -fsS \
      "http://127.0.0.1:$TURBO_PORT/v8/artifacts/status" >/dev/null 2>&1; then
      TURBO_TOKEN="$tok"
      log "turbo remote cache serving gs://$TURBO_BUCKET/$TURBO_PREFIX on 127.0.0.1:$TURBO_PORT"
      return 0
    fi
    sleep 2
  done
  return 1
}

# --- per-job credential reset -------------------------------------------------
#
# THE FAULT (IntegrateIT, every pr-check run for weeks): the Turbo remote cache
# was dead on every sampled run. `gcloud storage cp` failed with
#
#   Unable to retrieve Identity Pool subject token
#   {"source":"actions-run-service","statusCode":401,
#    "errorMessage":"token has invalid claims: token is expired"}
#
# `source: actions-run-service` is GitHub's OIDC endpoint, so gcloud was using an
# EXTERNAL_ACCOUNT credential — and the workflow that failed never authenticated
# at all. It was reading a credential a DIFFERENT job had left behind: deploy.yml,
# deploy-mcp-server.yml, cve-triage.yml and windows-agent.yml run on the same
# pool and pair google-github-actions/auth with setup-gcloud, whose
# `gcloud auth login --cred-file=...` writes the external account into the gcloud
# config as the ACTIVE account. A slot user is an ordinary Linux account created
# once per host boot, so its $HOME outlives every job the slot serves — and this
# pool sets no CLOUDSDK_CONFIG and, until now, no job hooks. The credential
# simply stayed. Later jobs then preferred it over the broker, because an
# explicitly configured active account beats ADC-via-metadata, and it failed only
# because its subject token had long since expired.
#
# So the cold cache is the symptom. The defect is that job-scoped credentials
# outlive the job, and the SECURITY half of it does not depend on the expiry: a
# deploy identity left in a shared home is reachable by whatever pull request
# lands on that slot next. Nothing about it is specific to IntegrateIT or to
# gcloud's failure mode, which is why it is fixed on the host rather than in a
# workflow.
#
# Both hooks, deliberately. JOB_COMPLETED alone leaves a live credential sitting
# on disk for however long the slot stays idle, and it does not run at all if the
# agent is killed mid-job — exactly the case that leaves the most behind.
# JOB_STARTED alone leaves the idle window open. Together, a job neither inherits
# nor bequeaths one.
#
# --- and why it is now the whole slot, not two credential stores (#110) -------
#
# The first version of this removed ~/.config/gcloud and ~/.gsutil. That is a
# DENYLIST: it removes what it was told about and leaves everything else, and
# what it left is EXECUTED by the next job on the same slot — ~/.gitconfig's
# `core.hooksPath` fires on the next actions/checkout, ~/.bashrc and ~/.profile
# fire on the next `run:` step, ~/.local/bin shadows a real binary, and
# `.git/hooks/*` in a leftover workspace survives a `git clean -ffdx`. Naming those
# four would only make the denylist longer; the fifth is whatever nobody has
# thought of yet.
#
# So the home is REPLACED, not cleaned: every entry is deleted and $SLOT_TEMPLATE
# is copied back. What a job starts with becomes a property of a tree this
# script writes and no slot can reach, instead of a property of the list of
# paths someone remembered. The same argument retires _work's leftovers — the
# previous workspace and `_tool`, which is on PATH.
#
# That is only affordable because nothing a slot must KEEP lives in the home any
# more. The dependency caches are under $CACHE_SLOTS, the daemon's socket is in
# $XDG_RUNTIME_DIR, and the daemon's data root was moved to $SLOT_STATE/<idx>
# for precisely this reason (see install_dockerd_unit) — so a reset costs a copy
# of a few dotfiles, not a re-pull of every image the host has warmed.
install_job_hooks() {
  mkdir -p /opt/ci/job-hooks || return 1
  chown root:root /opt/ci/job-hooks || return 1
  # Root-owned and not slot-writable: these files are executed by every slot on
  # the host, so a slot that could rewrite one would be running code in every
  # OTHER slot's uid — and one of them now runs as root.
  chmod 0755 /opt/ci/job-hooks || return 1

  # ONE hook, at job start (#1570). It is fatal: a slot that is not clean must
  # not run the job that is arriving. There is no job-completed hook. Every
  # agent is run-once (#1481), so the slot loop already resets the slot after
  # the agent exits and before it mints the next runner -- as root, with no
  # agent on the slot, which is a stronger reset than one run from inside the
  # agent could be. A completed hook doing the same reset first was a second
  # full reset per job, measured live at ~13-17s of every job's turnaround
  # (2.1 resets per registration fleet-wide, 2026-10-13), and it bought nothing:
  # a job that never reaches its completed hook is reset by the loop anyway.
  # A reset that fails there keeps the slot unregistered and counts the burn,
  # and the job that just finished is never turned red by it (#1544, #1484).
  local renew
  # shellcheck disable=SC2016  # ${GITHUB_RUN_ID} must survive into the hook
  # file verbatim. Expansion is not recursive, so $renew going into the
  # unquoted heredoc below inserts this text without re-expanding it, and
  # the hook then reads the runner's own environment at job time. Expanding
  # it here would bake in the empty value this boot has.
  renew='sudo -n /opt/ci/job-hooks/pin-hold.sh renew --run "${GITHUB_RUN_ID:-}" >/dev/null 2>&1 || true'
  # A UTILITY host (#1639) has no pin hold at all (install_pin_hold), so there
  # is nothing to renew and no sudoers rule that would let the hook try.
  [ "$UTILITY" != true ] || renew=': # no pin hold on a utility host (#1639)'
  cat >/opt/ci/job-hooks/job-started.sh <<EOF
#!/usr/bin/env bash
# Installed by host-startup.sh. Runs as the slot user. See install_job_hooks().
set -uo pipefail
# -n: never prompt. There is no tty and nobody to answer it, so a sudoers file
# that stopped granting this must fail the job at once rather than hang it until
# the job's own timeout.
# The hold is renewed by the HOST, not by the workflow, and this is the only
# place that can do it: a consumer running inside a \`container:\` cannot reach
# /usr/local/bin/ci-pin-hold at all, and those are precisely the jobs whose runs
# last long enough for a TTL to matter. Never fatal — a hold that fails to
# extend expires, and the sweeper puts the slot back; failing a job over the
# fleet's own bookkeeping would be the worse outcome by far.
#
# At job START, and named. A renewal at job end would extend the hold past the
# end of the last job of the run, for a full TTL, over a host nothing is using.
# \`--run\` is what keeps a job of some OTHER run from renewing this one's hold;
# the helper refuses when the ids differ.
$renew
exec sudo -n /opt/ci/job-hooks/slot-reset.sh started
EOF
  chown root:root /opt/ci/job-hooks/job-started.sh || return 1
  chmod 0755 /opt/ci/job-hooks/job-started.sh || return 1
  # The completed hook this replaced (#1570). Nothing names it any more, but a
  # warm host reboots over its own boot disk, and a stale root-owned reset hook
  # beside the live one reads as a second reset that is not happening.
  rm -f /opt/ci/job-hooks/job-completed.sh

  # The reset itself, and it runs as ROOT. Not a preference: a job's containers
  # write into the slot's tree through a user namespace, so the files they leave
  # behind are owned by SUBORDINATE uids and the directories among them are not
  # writable by the slot user. `rm -rf` run as the slot user returns EACCES on
  # exactly the leftovers that matter most — and, under `set -uo pipefail` with
  # no `-e`, would have reported a partial wipe as a completed one.
  cat >/opt/ci/job-hooks/slot-reset.sh <<EOF
#!/usr/bin/env bash
# Installed by host-startup.sh. Runs as root. See install_job_hooks() for why.
set -uo pipefail

SLOT_ROOT="$SLOT_ROOT"
SLOT_STATE="$SLOT_STATE"
SLOT_TEMPLATE="$SLOT_TEMPLATE"
SLOT_USER_PREFIX="$SLOT_USER_PREFIX"
PIN_DIR="$PIN_DIR"

say() { logger -t ci-slot-reset -- "\$*" 2>/dev/null || true; echo "slot reset: \$*" >&2; }

# Newlines, tabs and control characters out, length bounded. Every value that goes
# through this was chosen by a SLOT — a directory name under its own tool cache —
# and a raw one interpolated into a root-emitted log line can be shaped to forge a
# second line. This log is what an operator reads when deciding whether a host
# went cold for a benign reason, so a slot must not be able to write it.
safe() {
  printf '%.120s' "\$(printf '%s' "\$1" | tr '\n\t' '  ' | tr -d '\000-\037')"
}

stage="\${1:-}"
idx=""

# WHICH slot is being reset is decided here, and never by the caller when the
# caller is a slot. sudo sets SUDO_UID itself from the real invoking user and
# env_reset drops the caller's own copy, so a slot cannot name a DIFFERENT
# slot's index — it does not get to name one at all. The sudoers rule matches
# the two permitted argument forms literally, for the same reason.
if [ -n "\${SUDO_UID:-}" ]; then
  u=\$(getent passwd "\$SUDO_UID" | cut -d: -f1)
  case "\$u" in
    "\$SLOT_USER_PREFIX"[0-9]*) idx=\${u#"\$SLOT_USER_PREFIX"} ;;
    *) say "refusing: uid \$SUDO_UID (\$u) is not a slot user"; exit 1 ;;
  esac
  # A slot asks for the job-started reset and nothing else (#1570). The
  # end-of-job reset is the slot loop's, run as root after the agent exits, and
  # the sudoers rule grants \`started\` alone; this says the same thing twice so
  # that a widened rule still cannot make a slot reset itself from inside a job.
  [ "\$stage" = started ] ||
    { say "refusing: slot \$idx may ask only for the job-started reset, not '\$(safe "\$stage")'"; exit 1; }
else
  # No sudo in the picture: a root caller -- systemd's ExecStartPre, the slot
  # loop, the pin sweeper -- which has to supply the index because there is no
  # invoking user to read it from.
  idx="\${2:-}"
fi

case "\$stage:\$idx" in
  started:[0-9]*|completed:[0-9]*|boot:[0-9]*) ;;
  *) say "refusing: bad stage or index '\$stage'/'\$idx'"; exit 1 ;;
esac

u="\$SLOT_USER_PREFIX\$idx"
# The passwd entry, and then a shape check on what it returned. This deletes a
# directory tree as root, so the single input that decides WHICH tree comes from
# the account database rather than from a variable, and still has to look like a
# slot home when it gets here.
home=\$(getent passwd "\$u" | cut -d: -f6)
case "\$home" in
  /home/"\$SLOT_USER_PREFIX"[0-9]*) ;;
  *) say "refusing: home of \$u is '\$home', not a slot home"; exit 1 ;;
esac
[ -d "\$SLOT_TEMPLATE" ] || { say "refusing: \$SLOT_TEMPLATE is missing"; exit 1; }

marker="\$SLOT_STATE/\$idx/clean"

# THE BURN COUNT. Beside the marker, in the same root-owned directory and for
# the same reason: it is a claim about a slot that the slot must not be able to
# make about itself.
#
# What it counts is consecutive failures to reach a clean state — a job failed
# on arrival because the slot was not left clean, or a reset that could not earn
# the marker. Any reset that DOES earn the marker clears it, so the number is
# always "how many in a row, right now", never a lifetime total. That is the
# only shape the take-out-of-service rule can read: a slot that fails one job in
# fifty is a repository's problem, and a slot that has failed the last four is
# the fleet's.
burns="\$SLOT_STATE/\$idx/burns"

burn_count() {
  local n=""
  [ -f "\$burns" ] && read -r n <"\$burns" 2>/dev/null
  case "\$n" in
    '' | *[!0-9]*) printf '0' ;;
    *) printf '%s' "\$n" ;;
  esac
}

burn_add() {
  local n
  n=\$(burn_count)
  printf '%s\n' "\$((n + 1))" >"\$burns" 2>/dev/null ||
    say "slot \$idx: could not record that it burned a job"
}

# ONE reset at a time per slot, and this became a requirement rather than a
# nicety when root callers arrived. Until then every caller was the slot's own
# agent, which is single-threaded across the job boundary: started, then the job,
# then completed. The slot loop and the pin sweeper reset a slot NO agent is
# currently driving, so two roots can now be inside one tree — one renaming
# _work into the holding directory while the other is emptying it, both running
# rm -rf against paths the other is moving. The window is small and the outcome
# is not: a half-moved _work is a slot that fails every job until the host goes.
#
# The lock file is in the slot's own state directory, which is root-owned 0755
# and holds the clean marker for the same reason — a slot that could write here
# could forge the very claim this script exists to make.
#
# WAIT rather than skip, because both callers are legitimate and neither is
# repeatable at no cost: the slot loop has to retry, and a started hook that
# skipped the reset would be the one outcome this script must never produce. The
# deadline is generous because the reset it is waiting on tears down containers
# under three \`timeout\`s of its own; a wait that expires means something is
# genuinely wedged, and then refusing is right — the marker is withheld either
# way, so the slot loop tries again in thirty seconds.
exec 9>>"\$SLOT_STATE/\$idx/.reset.lock" ||
  { say "slot \$idx: could not open the reset lock"; exit 1; }
flock -w 300 9 ||
  { say "slot \$idx: another reset of this slot is still running — refusing to start a second one"; exit 1; }

# How much of _work goes. _actions and _temp are filled by the runner BEFORE the
# job-started hook is called — actions are downloaded in JobExtension and _temp
# carries the hook's own invocation — so removing them at that point breaks the
# job that is starting. Everything else under _work belongs to the last job: the
# checked-out workspace with its .git/hooks, and _tool, which is on PATH.
#
# At 'completed' and 'boot' nothing under _work belongs to a live job, so both
# exceptions are dropped and _actions and _temp go with the rest. Leaving _temp
# behind is not a tidiness question: google-github-actions/auth writes its
# credential file under RUNNER_TEMP, which IS _temp, so a _temp that outlives the
# job boundary is the exact leak #110 was opened for, one directory over from the
# home this hook already rebuilds.
keep_actions=0
keep_temp=0
[ "\$stage" = started ] && keep_actions=1
[ "\$stage" = started ] && keep_temp=1

# A job-started that cannot find the marker is a job about to run on a slot
# that no finished reset has vouched for since its previous job — an audit
# withdrew the marker, or the reset that should have earned it never completed.
# That is the state that leaves the most
# behind, and it is also the one state in which _actions cannot be trusted. So
# the exception is dropped and the job is FAILED rather than run: one lost job
# that says why beats a job that silently executed a previous job's action code.
fail_after=0
if [ "\$stage" = started ] && [ ! -f "\$marker" ]; then
  say "slot \$idx was not left clean — its previous job never completed; wiping everything and failing this job"
  keep_actions=0
  # keep_temp is deliberately NOT cleared here. The runner writes this hook's own
  # invocation under _temp, so emptying it now would break the very job we are
  # about to fail deliberately. Its content goes at the completed reset that
  # follows, which is the reset that has to be trusted anyway.
  fail_after=1
  # A job is about to be failed on this slot. That is the event #278 exists to
  # count: it is invisible in every fleet series — the host goes on reporting
  # the slot as serving — and it is also the event that makes a broken slot
  # WIN work, because failing in six seconds returns it to the queue faster
  # than a healthy slot can claim one.
  burn_add
fi
# Cleared FIRST. Everything below can fail, and a marker left in place by a
# reset that did not finish is a lie the next job would believe.
rm -f -- "\$marker"

rc=0

# --- QUIESCE, AND IT COMES BEFORE ANYTHING IS REMOVED -------------------------
#
# The order used to be the other way round: empty the home, restore the
# template, rebuild _work, THEN tear the containers down, then write the marker.
# Every one of those steps was right and the composition was not (#237). A
# detached container bind-mounting the home outlives the job by design -- that
# is the whole finding #258 acted on -- so between the template restore and its
# removal it had a window in which to write \`.bashrc\`, \`.gitconfig\` or a
# credential back into a home that had just been made clean, and the marker went
# on afterwards over exactly that.
#
# Removing files cannot certify isolation while a writer survives. So the
# writers go FIRST -- the containers here, the processes that are not in one
# right after -- the removal is what comes last, and the marker is written over
# a slot nothing has been able to touch since.
slot_stragglers() { # <uid> <pids to spare> <agent pid, or empty> <agent unit, or empty> <slot idx>
  local d owner pid line rest state ppid p hops spared cg dk=""
  # THE DAEMON'S OWN PROCESSES, read once per scan: a container's processes are
  # spared below by DESCENT from one of these (#1395). Re-read on every scan
  # because a container the daemon restarts gets a new shim.
  cg=\$(systemctl show -p ControlGroup --value "ci-dockerd@\${5:-%}.service" 2>/dev/null) || cg=""
  if [ -n "\$cg" ] && [ -d "/sys/fs/cgroup\$cg" ]; then
    dk=\$(find "/sys/fs/cgroup\$cg" -name cgroup.procs -exec cat {} + 2>/dev/null | tr '\n' ' ')
    [ -n "\$dk" ] && dk=" \$dk"
  fi
  # ONE stat for the whole of /proc rather than one per pid, and the difference
  # is not cosmetic: this runs between every pair of jobs on a host with several
  # hundred processes, and a fork each was a fifth of a second of the job
  # boundary spent asking who owns pid 4 -- again on every tick of the wait
  # below. The directory's owner IS the process's uid, so no other file has to
  # be opened to decide that a pid is somebody else's.
  while read -r d owner; do
    [ "\$owner" = "\$1" ] || continue
    pid=\${d#/proc/}
    case "\$2" in *" \$pid "*) continue ;; esac
    # A ZOMBIE IS NOT A WRITER. It holds no memory, no file and no port; it is
    # an exit status its parent has not collected yet, and it cannot be killed
    # because it is already dead. Runner.Worker leaves them for moments at a
    # time at the end of a job -- which is precisely when this runs -- and
    # counting one as a survivor would refuse the marker on a slot that is
    # clean, fail the next job on it, and do so intermittently.
    #
    # The comm field is the reason for the \`*) \` split rather than a field
    # number: it is the executable name, in parentheses, and a job is free to
    # run a program whose name contains a space or a bracket. The split is
    # GREEDY for that same reason -- a program named \`x) Z\` puts a second
    # \`) \` inside the field, and a shortest match would hand the state test a
    # string the job chose. Everything after the real comm is numeric, so the
    # LAST \`) \` on the line is always the one that closes it.
    read -r line <"\$d/stat" 2>/dev/null || continue
    rest=\${line##*') '}
    read -r state _ <<< "\$rest"
    [ "\$state" = Z ] && continue
    # NOTHING UNDER \`user@<uid>.service\` IS SPARED BY CGROUP (#1395). The slot's
    # service manager, its (sd-pam) and the user bus arrive in \$2 BY PID --
    # see user_manager_pids -- because every cgroup in that subtree is the
    # slot's to write: a job can move itself into init.scope, and the bus forks
    # a job's D-Bus-activated helper straight into dbus.service's cgroup.
    # Everything else there is a job's: \`systemd-run --user\` units in app.slice
    # or any slice they name, and sparing the whole tree let them run on into
    # the next job. Their units are stopped by stop_user_units before this
    # runs; what they leave is killed here.
    #
    # \`ci-dockerd@<idx>.service\` IS spared by cgroup, anchored under system.slice so a
    # job's own user unit of the same name is not spared: the rootless daemon
    # is a SYSTEM unit with \`User=ci-s%i\` (see the unit written further down),
    # so its processes are owned by the slot uid -- which is what selects them
    # here -- while its cgroup is \`ci-dockerd@<idx>.service\`. Without this,
    # dockerd, its containerd, rootlesskit and the network helper were reaped
    # as "processes that outlived the last job".
    #
    # That is how a whole fleet lost its runners on 2026-08-24. The agent unit
    # declares \`BindsTo=ci-dockerd@<idx>.service\`, so killing the daemon stopped
    # \`ci-runner@<idx>.service\` -- and this function runs as that very unit's
    # \`ExecStartPre=+\`, so the reset killed the service it was the first step of:
    #
    #   slot 1: 5 process(es) outlived the last job -- terminating them
    #   ci-runner@1.service: Control process exited, code=killed, status=15/TERM
    #   slot 1: ci-runner@1.service did not start; slot will not serve
    #   no slot registered - host is useless and will be drained by the controller
    #
    # every slot, every host, every boot. The pool then drained the host as a
    # failed registration and rebuilt it from the same template, forever.
    grep -qE "^0::/system\.slice/(.*/)?ci-dockerd@\${5:-%}\.service(/|\$)" "\$d/cgroup" 2>/dev/null && continue
    # AND THE AGENT'S OWN TREE, when the agent is not already on the chain above,
    # AND EVERY CONTAINER, by descent from the daemon's processes: a container's
    # cgroup is \`user@<uid>.service/user.slice/docker-<id>.scope\` (the cgroup
    # driver is systemd), and a job can create a scope of that name itself, so
    # the name proves nothing. Descent does -- a container's init is a child of
    # a containerd shim in the daemon's cgroup, and a job cannot reparent a
    # process there. Containers are spared, not killed, because the prune right
    # after removes them through docker, and a container killed under a restart
    # policy would be restarted by the daemon and fought here until the sweep
    # gave up and failed a clean slot closed.
    #
    # See quiesce_slot for which caller is which; here it is one parent walk per
    # candidate, stopped at pid 1 and bounded so that a /proc read racing with an
    # exiting process cannot spin.
    #
    # NOT the agent's cgroup, and that distinction is the whole of it: a process
    # a job backgrounded stays in the agent unit's cgroup after the worker exits
    # and it is reparented -- cgroup membership does not follow reparenting -- so
    # a cgroup test spares precisely the leftovers this exists to remove. Descent
    # from the agent's main pid does not: a straggler's chain reaches pid 1.
    if [ -n "\$3" ] || [ -n "\$dk" ]; then
      p=\$pid; hops=0; spared=0
      while [ -n "\$p" ] && [ "\$p" != 0 ] && [ "\$p" != 1 ] && [ "\$hops" -lt 64 ]; do
        if [ -n "\$3" ] && [ "\$p" = "\$3" ]; then spared=1; break; fi
        case "\$dk" in *" \$p "*) spared=1; break ;; esac
        line=\$(cat "/proc/\$p/stat" 2>/dev/null) || break
        rest=\${line##*') '}
        read -r state ppid _ <<< "\$rest"
        p=\$ppid
        hops=\$((hops + 1))
      done
      [ "\$spared" = 1 ] && continue
    fi
    if [ -n "\$4" ]; then
      grep -qF -- "\$4" "\$d/cgroup" 2>/dev/null && continue
    fi
    printf '%s\n' "\$pid"
  done <<< "\$(stat -c '%n %u' /proc/[0-9]* 2>/dev/null)"
}

# A JOB'S OWN UNITS IN THE SLOT'S SERVICE MANAGER (#1395).
#
# The slot user lingers -- runc needs its user manager to create each
# container's cgroup scope -- so that manager outlives every job. From inside a
# job, \`systemd-run --user --unit=x sleep 1d\` hands a process to it: the unit
# lands in \`user@<uid>.service/app.slice\`, outside the agent's cgroup, and
# \`--on-calendar\`, \`--path-property\` or \`--socket-property\` leave a timer, a
# path or a socket that runs the job's code again, in the NEXT job's slot.
# Measured on a live host 2026-09-29 (systemd 255): the unit survived the reset.
#
# So every live service, socket, timer and path the manager has is stopped,
# except the user bus -- dbus.service and the dbus.socket that activates it,
# which runc talks to for every container. Scopes are not listed: a container
# IS a scope, removed through docker right after, and a scope a job made is a
# set of processes the kill loop below reaches. Stock units (gpg-agent's
# sockets and the like) go too; they are socket-activated and a job that needs
# one starts its own, and a gpg-agent carried over from the last job is its
# cache of the last job's keys.
#
# FAILS CLOSED on what is still running afterwards, not on what stop said: a
# job can set RefuseManualStop=, and a unit that will not stop is a unit the
# next job inherits. No manager at all is not a failure -- nothing of a job's
# can run under a manager that is not there.
user_units() { # <listing> -- the unit names in it a job could have made
  printf '%s\n' "\$1" | awk '\$1 != "" && \$1 != "dbus.service" && \$1 != "dbus.socket" && \$3 != "inactive" && \$3 != "failed" { print \$1 }'
}
#
# THE USER BUS ITSELF, when its unit is not the stock one: a job can add a
# drop-in under ~/.config/systemd/user/dbus.service.d, daemon-reload and
# restart the bus, and the running daemon then carries the job's ExecStart= or
# ExecStartPost= into every later job -- the home wipe removes the file, not
# the process. \`revert\` drops every user drop-in and override for the unit and
# reloads; the stop then lets dbus.socket start the stock one on first use.
dbus_is_stock() { # <FragmentPath> <DropInPaths> of dbus.service
  local p
  case "\$1" in /usr/lib/systemd/user/* | /etc/systemd/user/*) ;; *) return 1 ;; esac
  # word-splitting is the point: DropInPaths is space-separated, and a path a
  # job wrote with a space in it fails the case below all the same.
  # shellcheck disable=SC2086
  for p in \$2; do
    case "\$p" in /usr/lib/systemd/user/* | /etc/systemd/user/*) ;; *) return 1 ;; esac
  done
  return 0
}
# A MANAGER THAT IS UP BUT NOT YET ANSWERING. At boot, user@<uid> reports
# active before its private bus accepts \`systemctl --user -M\`, and a refusal
# there took every slot of every freshly booted host out of service. Wait for
# it briefly; if it still does not answer AT BOOT, nothing a job could have
# left can exist yet, so there is nothing to stop. After a job it stays a
# refusal -- that is the case the check exists for.
user_manager_answers() { # -- 0 once \`systemctl --user -M\` answers, within ~30s
  local n=0
  until timeout -k 5 10 systemctl --user -M "\$u@" show -p Version --value >/dev/null 2>&1; do
    n=\$((n + 1)); [ "\$n" -ge 10 ] && return 1
    sleep 3
  done
}
stop_user_units() { # <uid>
  local all names frag drop
  timeout -k 5 10 systemctl is-active --quiet "user@\$1.service" 2>/dev/null || return 0
  if ! user_manager_answers; then
    if [ "\$stage" = boot ]; then
      say "slot \$idx: \$u's service manager does not answer yet at boot -- no job has run, nothing to stop"
      return 0
    fi
    say "slot \$idx: \$u's service manager does not answer -- refusing to call this slot clean"
    return 1
  fi
  frag=\$(timeout -k 5 30 systemctl --user -M "\$u@" show -p FragmentPath --value dbus.service 2>/dev/null) &&
    drop=\$(timeout -k 5 30 systemctl --user -M "\$u@" show -p DropInPaths --value dbus.service 2>/dev/null) ||
    { say "slot \$idx: could not read the user bus unit of \$u -- refusing to call this slot clean"; return 1; }
  if ! dbus_is_stock "\$frag" "\$drop"; then
    say "slot \$idx: the user bus of \$u is not the stock unit (\$(safe "\$frag \$drop")) -- reverting and stopping it"
    timeout -k 5 30 systemctl --user -M "\$u@" revert dbus.service >/dev/null 2>&1
    timeout -k 5 60 systemctl --user -M "\$u@" stop dbus.service >/dev/null 2>&1
  fi
  all=\$(timeout -k 5 30 systemctl --user -M "\$u@" list-units --no-legend --plain \
    --type=service,socket,timer,path 2>/dev/null) ||
    { say "slot \$idx: could not list the units of \$u's service manager -- refusing to call this slot clean"; return 1; }
  names=\$(user_units "\$all")
  [ -n "\$names" ] || return 0
  say "slot \$idx: stopping \$(printf '%s\n' "\$names" | grep -c .) unit(s) the last job left in its service manager: \$(safe "\$(printf '%s' "\$names" | tr '\n' ' ')")"
  # word-splitting is the point -- one unit per argument, and a unit name holds
  # no whitespace.
  # shellcheck disable=SC2086
  timeout -k 5 60 systemctl --user -M "\$u@" stop -- \$names >/dev/null 2>&1
  # shellcheck disable=SC2086
  timeout -k 5 30 systemctl --user -M "\$u@" kill --signal=SIGKILL -- \$names >/dev/null 2>&1
  timeout -k 5 30 systemctl --user -M "\$u@" reset-failed >/dev/null 2>&1
  all=\$(timeout -k 5 30 systemctl --user -M "\$u@" list-units --no-legend --plain \
    --type=service,socket,timer,path 2>/dev/null) ||
    { say "slot \$idx: could not list the units of \$u's service manager -- refusing to call this slot clean"; return 1; }
  names=\$(user_units "\$all")
  [ -z "\$names" ] && return 0
  say "slot \$idx: unit(s) of the last job would not stop: \$(safe "\$(printf '%s' "\$names" | tr '\n' ' ')") -- refusing to call this slot clean"
  return 1
}

# WHAT OF THE SLOT'S SERVICE MANAGER SURVIVES, BY PID (#1395): the manager
# (user@<uid>'s MainPID), its (sd-pam) -- the manager's EARLIEST child, forked
# when the manager started and so before any job could fork one -- and the user
# bus daemon (dbus.service's MainPID, read after stop_user_units has replaced a
# non-stock one). runc creates every container's scope through the manager
# and the bus, so the next job's first container needs all three. Nothing else
# in their cgroups is spared: a D-Bus-activated helper is forked into
# dbus.service's cgroup by the bus itself.
user_manager_pids() { # <uid> -- one pid per line
  local m kids d
  m=\$(timeout -k 5 10 systemctl show -p MainPID --value "user@\$1.service" 2>/dev/null) || return 0
  case "\$m" in '' | 0 | *[!0-9]*) return 0 ;; esac
  printf '%s\n' "\$m"
  kids=\$(ps --ppid "\$m" -o pid= --sort=start_time 2>/dev/null)
  # shellcheck disable=SC2086
  set -- \$kids
  [ -n "\${1:-}" ] && printf '%s\n' "\$1"
  d=\$(timeout -k 5 10 systemctl --user -M "\$u@" show -p MainPID --value dbus.service 2>/dev/null) || d=""
  case "\$d" in '' | 0 | *[!0-9]*) ;; *) printf '%s\n' "\$d" ;; esac
}

# THE SLOT'S USER MANAGER, RE-ESTABLISHED AND THEN ASSERTED (#1622).
#
# stop_user_units reads "no manager" as "nothing to stop", which is true, and
# then the marker went on a slot no job can use: runc creates every container's
# scope in \`user-<uid>.slice/user@<uid>.service\`, and with that slice gone each
# \`docker run\` dies with
#
#   open /sys/fs/cgroup/user.slice/user-<uid>.slice/cgroup.controllers: no such file or directory
#
# while \`docker info\` stays healthy. Seen 2026-10-24 on slot 4 of three
# IntegrateIT hosts, every job failing at its first container and the slot
# taking the next one. Linger starts the manager when the account is set up and
# at boot; nothing starts it again if it stops, so the reset does.
#
# Only for a slot provisioning set up to linger -- the root-owned marker it
# writes beside \`loginctl enable-linger\`, which outlives a lost linger flag.
# Linger is re-asserted, the manager started, and the slice and the bus waited
# for. A manager that will not come back FAILS CLOSED: no marker, a burn, and
# the slot is condemned rather than handed jobs that cannot start a container.
user_manager_usable() { # <uid>
  timeout -k 5 10 systemctl -q is-active "user@\$1.service" 2>/dev/null || return 1
  [ -S "/run/user/\$1/bus" ] || return 1
  # cgroup v2 only: that is the hierarchy the fault is in, and v1 has no slice dir.
  [ ! -f /sys/fs/cgroup/cgroup.controllers ] || [ -d "/sys/fs/cgroup/user.slice/user-\$1.slice/user@\$1.service" ]
}
ensure_user_manager() {
  local uid n=0 seen
  [ -f "\$SLOT_STATE/\$idx/lingers" ] || return 0
  uid=\$(id -u "\$u" 2>/dev/null) ||
    { say "slot \$idx: could not resolve the uid of \$u -- refusing to call this slot clean"; return 1; }
  user_manager_usable "\$uid" && return 0
  # What it looked like, so the next occurrence names who stopped it.
  seen=\$(timeout -k 5 10 systemctl show -p ActiveState,Result,ExecMainStatus,InactiveEnterTimestamp "user@\$uid.service" 2>/dev/null | tr '\n' ' ')
  [ -e "/var/lib/systemd/linger/\$u" ] && seen="\$seen linger=yes" || seen="\$seen linger=NO"
  [ -S "/run/user/\$uid/bus" ] && seen="\$seen bus=yes" || seen="\$seen bus=NO"
  [ -d "/sys/fs/cgroup/user.slice/user-\$uid.slice" ] && seen="\$seen slice=yes" || seen="\$seen slice=NO"
  say "slot \$idx: \$u's user manager is not usable (\$(safe "\$seen")) -- no container could start; restarting it"
  loginctl enable-linger "\$u" >/dev/null 2>&1 ||
    say "slot \$idx: could not re-enable linger for \$u"
  # NOT INTO THE RUNTIME DIRECTORY THE LAST JOB LEFT. /run/user/<uid> outlives a
  # stopped manager and is the slot's to write, and \$XDG_RUNTIME_DIR/systemd/user
  # is on the user unit path: a job that plants an enabled unit there and then
  # kills its own manager would have this restart run it into the next job.
  # Stopping user-runtime-dir@ removes the directory; the start recreates it empty.
  timeout -k 5 60 systemctl stop "user-runtime-dir@\$uid.service" >/dev/null 2>&1
  if [ -e "/run/user/\$uid" ]; then
    say "slot \$idx: /run/user/\$uid survived stopping its unit -- refusing to start the manager over it"
    return 1
  fi
  timeout -k 5 60 systemctl start "user@\$uid.service" >/dev/null 2>&1
  until user_manager_usable "\$uid"; do
    n=\$((n + 1))
    if [ "\$n" -ge 20 ]; then
      say "slot \$idx: \$u's user manager did not come back -- no container could start, refusing to call this slot clean"
      return 1
    fi
    sleep 1.5
  done
  say "slot \$idx: restarted \$u's user manager"
  # And whatever started WITH it is stopped, or the slot fails closed -- the
  # same rule the quiesce applies, for a manager that came up after it ran.
  stop_user_units "\$uid" || return 1
}

# WHAT A JOB LEFT RUNNING OUTSIDE A CONTAINER.
#
# \`docker rm --force\` covers what a job left inside one. It does not cover
# \`nohup ./server &\`, a language server some tool started, or a \`setsid\` wrapper
# deliberately detached from the worker. Those are reparented to pid 1 when the
# job's worker exits and go on running as the slot user, with a writable home,
# for as long as the host does.
#
# OUR OWN ANCESTRY IS SPARED, and that is the second exclusion: whatever started
# this reset is not one of the slot's leftovers. The chain is walked once from
# \$\$ -- it cannot change while we are inside it.
#
# THE AGENT IS THE THIRD EXCLUSION, and getting this wrong is how a cleanup
# becomes an outage. Every caller that reaches this code is root --
# provisioning at boot, the slot loop, the pin sweeper's teardown -- because the
# only reset a slot may ask for is \`started\`, which never quiesces (#1570).
# The agent is NOT on the chain above and no job of this slot is running: the
# loop and the sweeper reset only while the agent is down, and sparing its tree
# keeps a root reset from killing a listener all the same if one is up.
#
# So the agent's main pid is looked up and spared WITH ITS DESCENDANTS. An
# indeterminate answer -- systemctl itself failing -- refuses rather than
# guesses: a stopped unit answers 0, which is an answer, and anything else means
# we cannot tell an agent from a straggler.
#
# TERM, then KILL. A survivor gets five seconds to exit on its own before the
# signal it cannot handle, and the scan is repeated on every tick so a process
# that forks a replacement is caught by the next pass instead of outliving the
# sweep.
#
# FAILS CLOSED. Something still alive after SIGKILL is unkillable -- stuck in
# uninterruptible I/O -- the slot is not in the state the template describes,
# and the marker is exactly the claim it must not get.
quiesce_slot() {
  local uid keep p line rest state ppid agent unit targets tick left units_rc=0
  uid=\$(id -u "\$u" 2>/dev/null) ||
    { say "slot \$idx: could not resolve the uid of \$u -- refusing to call this slot clean"; return 1; }

  keep=" "
  p=\$\$
  while [ -n "\$p" ] && [ "\$p" != 0 ] && [ "\$p" != 1 ]; do
    keep="\$keep\$p "
    line=\$(cat "/proc/\$p/stat" 2>/dev/null) || break
    rest=\${line##*') '}
    read -r state ppid _ <<< "\$rest"
    p=\$ppid
  done

  agent=""
  unit=""
  if agent=\$(systemctl show -p MainPID --value "ci-runner@\$idx.service" 2>/dev/null); then
    case "\$agent" in '' | 0 | *[!0-9]*) agent="" ;; esac
  else
    # No answer is not permission to sweep. Falling back to the unit's cgroup
    # spares more than it should -- a straggler stays in that cgroup after it
    # is reparented -- and that is the right way to be wrong here: the cost is
    # a process this reset did not remove, against an idle sweep that killed
    # the listener of every slot it touched.
    agent=""
    unit="ci-runner@\$idx.service"
    say "slot \$idx: systemd would not name the agent's pid -- sparing everything in its unit rather than guessing"
  fi

  # The units FIRST: a unit with Restart= would otherwise be respawned by its
  # manager as fast as the loop below kills it, and a timer has no process for
  # the loop to find at all.
  stop_user_units "\$uid" || units_rc=1
  keep="\$keep\$(user_manager_pids "\$uid" | tr '\n' ' ')"

  targets=\$(slot_stragglers "\$uid" "\$keep" "\$agent" "\$unit" "\$idx")
  [ -n "\$targets" ] || return "\$units_rc"
  say "slot \$idx: \$(printf '%s\n' "\$targets" | grep -c .) process(es) outlived the last job -- terminating them"

  tick=0
  while [ "\$tick" -lt 10 ]; do
    # word-splitting is the point -- one pid per argument.
    # shellcheck disable=SC2086
    kill -TERM \$targets 2>/dev/null
    sleep 0.5
    targets=\$(slot_stragglers "\$uid" "\$keep" "\$agent" "\$unit" "\$idx")
    [ -n "\$targets" ] || return "\$units_rc"
    tick=\$((tick + 1))
  done

  tick=0
  while [ "\$tick" -lt 10 ]; do
    # shellcheck disable=SC2086
    kill -KILL \$targets 2>/dev/null
    sleep 0.5
    targets=\$(slot_stragglers "\$uid" "\$keep" "\$agent" "\$unit" "\$idx")
    [ -n "\$targets" ] || return "\$units_rc"
    tick=\$((tick + 1))
  done

  left=\$(printf '%s\n' "\$targets" | grep -c .)
  say "slot \$idx: \$left process(es) of the last job would not die -- refusing to call this slot clean"
  return 1
}

sock="/run/\$u/docker.sock"
baked="\$SLOT_STATE/\$idx/baked-images"

# A HELD slot is spared, and that is rule 2 of the shared-infra contract meeting
# rule 1. Under one host per pull request the run's later jobs land on THIS
# slot and reuse what the anchor built — and a stack built by \`docker compose
# build\` carries no RepoDigest and was not baked at boot, which is exactly the
# shape below removes. Pruning between two jobs of one run would delete the
# run's own images out from under it.
#
# Deferred, never waived: the sweeper's teardown at expiry runs this same reset
# with the hold already past its expiry, so the tags go then. Nothing a run
# built outlives the run.
prune=1
# The BOOT ID is part of the question, and leaving it out made the warm-reboot
# case silently wrong. The runner unit is already enabled, so on a reboot it
# runs this reset before the sweeper has had a chance to declare the old record
# orphaned. Judged on slot and wall clock alone, an unexpired record from the
# PREVIOUS boot spared the tags -- for containers that did not survive the
# guest. The next job then resolved locally tagged images the last run built,
# which is exactly the cross-job leak this reset exists to close.
#
# ONLY A HOLD THAT RESERVES THE SLOT spares it (reserve=1), the same rule the
# slot loop's held() applies. Any job can write a hold on its own slot with
# reserve=0 (\`ci-pin-hold --run <any-id>\`); sparing on that would skip
# quiesce_slot below, so the job's leftover processes, user units and
# containers would survive into the next job -- which held() does not hold
# back, because a hold that reserved nothing owns no stack and no slot -- and
# read its JIT config and step secrets through /proc.
if [ -f "\$PIN_DIR/host" ]; then
  h_slot=""; h_expiry=""; h_boot=""; h_reserve=""
  while IFS='=' read -r hk hv; do
    case "\$hk" in slot) h_slot="\$hv" ;; expiry) h_expiry="\$hv" ;; boot) h_boot="\$hv" ;; reserve) h_reserve="\$hv" ;; esac
  done <"\$PIN_DIR/host"
  case "\$h_slot:\$h_expiry" in
    [0-9]*:[0-9]*)
      if [ "\$h_slot" = "\$idx" ] && [ "\$h_reserve" = 1 ] && [ "\$h_expiry" -gt "\$(date +%s)" ] &&
        [ "\$h_boot" = "\$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" ]; then
        prune=0
        say "slot \$idx is held by a live run -- keeping its containers, its processes and its local image tags until the hold expires"
      fi
      ;;
  esac
fi

# THE SOCKET MUST BE THE DAEMON'S, or nothing is pruned through it and the slot
# is not called clean (#1392).
#
# The slot owns /run/<slot> (0700), so a job can \`mv docker.sock x.sock\`. The
# daemon goes on listening on the renamed inode, and this reset used to read
# "no socket" as "no daemon": it skipped the container and volume prune and
# still wrote the marker, so the next job -- another pull request's, possibly --
# connected to x.sock and found the last job's database. A job can equally put
# a listener of its OWN at the name, and the prune then asks that listener, not
# the daemon, what is left to remove.
#
# So two facts are read from the kernel, never from a name the slot controls:
#
#   bound     a process in ci-dockerd@<idx>'s cgroup holds a unix socket that
#             its own network namespace lists under \$sock. The kernel keeps the
#             name a socket was BOUND under through any rename, so this is true
#             for a renamed socket and false for a daemon still starting.
#   answers   a connection to the NAME \$sock reaches a listener (SO_PEERCRED)
#             that is a process in that same cgroup. The slot cannot put a
#             process into a root-owned unit's cgroup.
#
# A daemon that has bound its socket and does not answer at \$sock -- the file
# gone, renamed, replaced or a symlink -- is a slot whose containers this reset
# cannot reach, and that is fail-closed: rc=1, no marker, and the ordinary
# unclean path from there (the next job is refused, the burn is counted, the
# slot loop keeps retrying and condemns a slot that stays this way). MainPID 0, no
# daemon at all, is today's case and keeps today's handling: nothing is running
# that could hold a container.
daemon_procs() { # every pid in the daemon unit's cgroup tree, one per line
  local cg
  cg=\$(systemctl show -p ControlGroup --value "ci-dockerd@\$idx.service" 2>/dev/null) || return 0
  [ -n "\$cg" ] && [ -d "/sys/fs/cgroup\$cg" ] || return 0
  find "/sys/fs/cgroup\$cg" -name cgroup.procs -exec cat {} + 2>/dev/null
}
sock_bound_by() { # <pid> -- it holds a socket its netns lists under \$sock
  local l inos=""
  for l in /proc/"\$1"/fd/*; do
    l=\$(readlink "\$l" 2>/dev/null) || continue
    case "\$l" in socket:*) inos="\$inos \$(printf '%s' "\$l" | tr -dc 0-9)" ;; esac
  done
  [ -n "\$inos" ] || return 1
  awk -v s="\$sock" -v inos="\$inos" '
    BEGIN { n = split(inos, a, " "); for (i = 1; i <= n; i++) held[a[i]] = 1 }
    NR > 1 && \$8 == s && (\$7 in held) { found = 1 }
    END { exit !found }' "/proc/\$1/net/unix" 2>/dev/null
}
sock_peer() { # the pid listening behind the NAME \$sock, as the kernel reports it
  timeout 10 python3 -c 'import socket, struct, sys
s = socket.socket(socket.AF_UNIX)
s.settimeout(5)
s.connect(sys.argv[1])
print(struct.unpack("3i", s.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[0])' "\$sock" 2>/dev/null
}
daemon_sock() { # prints: absent | starting | ours | foreign
  local dpid procs p peer bound=0 tick=0
  dpid=\$(systemctl show -p MainPID --value "ci-dockerd@\$idx.service" 2>/dev/null) || dpid=""
  case "\$dpid" in '' | 0 | *[!0-9]*) echo absent; return 0 ;; esac
  while :; do
    procs=\$(daemon_procs)
    for p in \$procs; do sock_bound_by "\$p" && { bound=1; break; }; done
    # Boot only: the agent's ExecStartPre fires as soon as the daemon has
    # forked, before it has bound anything. Bounded, like the /tmp wait below.
    if [ "\$bound" = 1 ] || [ "\$stage" != boot ] || [ "\$tick" -ge 120 ]; then
      break
    fi
    sleep 0.5
    tick=\$((tick + 1))
  done
  if [ "\$bound" = 0 ]; then
    # Not bound yet, so nothing at the name can be the daemon's.
    if [ -e "\$sock" ] || [ -L "\$sock" ]; then echo foreign; else echo starting; fi
    return 0
  fi
  if [ ! -S "\$sock" ] || [ -L "\$sock" ]; then echo foreign; return 0; fi
  peer=\$(sock_peer) || peer=""
  case "\$peer" in '' | 0 | *[!0-9]*) echo foreign; return 0 ;; esac
  for p in \$procs; do [ "\$p" = "\$peer" ] && { echo ours; return 0; }; done
  echo foreign
}

# WHAT DOCKER SAID when a call below fails, so the log names the cause and not
# only the step. Kept in the slot's root-owned state directory, which the slot
# cannot write, and passed through safe(): the daemon is the slot's, so its
# words are the slot's too. One line, bounded.
derr="\$SLOT_STATE/\$idx/.docker-stderr"
# 0600 once: a later \`2>"\$derr"\` truncates it but keeps the mode, so another
# slot's user never reads this slot's container names out of an error.
install -m 0600 /dev/null "\$derr" 2>/dev/null || :
# Bounded read: a job's own listener can answer with an error of any length.
docker_said() { [ -s "\$derr" ] && printf ' (docker: %s)' "\$(safe "\$(head -c 4096 "\$derr" | head -n 1)")"; }

dsock=""
if [ "\$stage" != started ] && [ "\$prune" = 1 ]; then
  # THE PROCESSES THAT WERE NEVER IN A CONTAINER go FIRST, and outside the
  # socket test: a slot whose daemon is gone can still have been handed a job
  # that backgrounded something. First because of #1392: a straggler still
  # running while the socket is classified could move or replace the name
  # between that check and the prune below. quiesce_slot spares the daemon's own
  # unit (ci-dockerd@<idx>), the containers descended from it, and the slot's
  # user manager and user bus -- nothing else it runs (#1395) -- so the daemon
  # and the containers are untouched here and are removed through docker right
  # after.
  quiesce_slot || rc=1
  dsock=\$(daemon_sock)
  say "slot \$idx: \$sock reads as \$dsock"
  if [ "\$dsock" = foreign ]; then
    say "slot \$idx: its daemon is running but \$sock is not the socket it listens on -- a job moved or replaced it, so no container was reclaimed and the slot is not clean"
    rc=1
  elif [ -S "\$sock" ]; then
    # THE CONTAINERS, and they go BEFORE the tags -- a running container holds a
    # reference to its image and the untag below would fail on it.
    #
    # A stack brought up the documented way, \`docker compose up -d\` in the
    # anchor job, does not stop when the job that started it ends: nothing in
    # the runner's lifecycle reaches into a detached rootless container. Before
    # #258 that was untidy. With a PERSISTENT port band it is a correctness bug
    # with two faces, and both are silent:
    #
    #   the ports stay bound   the next run assigned this slot brings up its own
    #                          stack on the same band ports and gets
    #                          address-in-use, in a job that changed nothing.
    #   the stack stays up     or -- worse -- the next run's jobs CONNECT, to a
    #                          database belonging to a pull request that ended,
    #                          and read or corrupt its data. A passwordless
    #                          Postgres is the example this contract documents.
    #
    # So the reclamation is host-side and boundary-driven, not a TTL: it happens
    # at 'completed' and at 'boot', which is every point at which no job of this
    # slot is running. A HELD slot is spared by the same \`prune\` gate that
    # spares its image tags -- the run's later jobs land here and reuse the
    # stack, which is rule 2 of the contract -- and the sweeper's teardown runs
    # this same reset once the hold has expired, so nothing a run brought up
    # outlives the run.
    #
    # \`docker rm -f -v\`, not \`compose down\`: root has no compose project name
    # here, and a job is free to have started containers without compose at all.
    # \`-v\` takes the anonymous volumes with them, which is where a database that
    # was never meant to persist put its data.
    #
    # A FAILED listing is not an empty one. Piped straight into sort, the status
    # was sort's: a \`docker ps\` that timed out or errored -- a slow daemon, or
    # one a leftover had stopped -- read as "no containers", and the marker went
    # on over a live stack. So the listing is taken first, without a pipe.
    if ! cids=\$(timeout 30 sudo -u "\$u" DOCKER_HOST="unix://\$sock" \
                 docker ps --all --quiet --no-trunc 2>"\$derr"); then
      say "slot \$idx: could not list the containers the last job left -- the slot is not clean\$(docker_said)"
      rc=1
      cids=""
    fi
    cids=\$(printf '%s\n' "\$cids" | sort -u)
    if [ -n "\$cids" ]; then
      # word-splitting is the point -- one id per argument.
      # shellcheck disable=SC2086
      if timeout 180 sudo -u "\$u" DOCKER_HOST="unix://\$sock" \
           docker rm --force --volumes -- \$cids >/dev/null 2>"\$derr"; then
        say "slot \$idx: removed \$(printf '%s\n' "\$cids" | grep -c .) container(s) left behind by the last job"
      else
        # Fail closed. A container this reset could not remove is still holding
        # its band ports, and the marker is exactly the claim it must not get:
        # the next job on this slot is failed rather than run into a port
        # collision, or into somebody else's database.
        say "slot \$idx: could not remove the containers left behind by the last job\$(docker_said)"
        rc=1
      fi
    fi
    # The networks and named volumes compose created alongside them. Unreferenced
    # by now, because the containers are gone; a named volume that survived would
    # carry the previous pull request's database into the next run's stack under
    # the same compose project name.
    timeout 60 sudo -u "\$u" DOCKER_HOST="unix://\$sock" \
      docker network prune --force >/dev/null 2>"\$derr" ||
      { say "slot \$idx: could not prune the last job's networks\$(docker_said)"; rc=1; }
    # \`--all\` covers NAMED volumes and not merely anonymous ones, which is the
    # half that matters: \`docker compose\` names its volumes after the project,
    # so the next run under the same project name would inherit the last pull
    # request's database. The flag arrived in Docker 23 and this fleet's hosts
    # are newer -- but a host that is not would fail the flag, fail this reset,
    # and refuse the marker for every job it ever runs. So the older spelling
    # is tried before that is called a failure.
    timeout 60 sudo -u "\$u" DOCKER_HOST="unix://\$sock" \
      docker volume prune --force --all >/dev/null 2>"\$derr" ||
      timeout 60 sudo -u "\$u" DOCKER_HOST="unix://\$sock" \
        docker volume prune --force >/dev/null 2>"\$derr" ||
      { say "slot \$idx: could not prune the last job's volumes\$(docker_said)"; rc=1; }
    # And the name is still the same daemon's AFTER the prune. Nothing of the
    # slot's should be left running to swap it, but a prune that reached
    # something else is exactly what this reset must not certify.
    [ "\$(daemon_sock)" = "\$dsock" ] ||
      { say "slot \$idx: \$sock changed under the prune -- the slot is not clean"; rc=1; }
  else
    say "slot \$idx: no docker socket at \$sock -- no container was reclaimed and no image tag was checked"
  fi
fi

# EMPTY THE CURRENT DIRECTORY, minus what <spare-fn> claims. Used from inside a
# subshell that has already cd'd to the target, so every removal is relative to
# a directory handle taken ONCE -- nothing is re-resolved through a path a job
# or a recycled pid could change between two rm calls.
#
# ONE FILESYSTEM. A depth-1 entry on another device is a mount point: rm would
# empty the filesystem mounted there and then fail on EBUSY, every reset, so it
# is left in place and named. --one-file-system keeps rm from crossing into a
# mount deeper down for the same reason. A symlink is never a mount point here
# and rm removes the link, never its target.
spare_nothing() { return 1; }
empty_here() { # <label> <spare-fn>
  local here e dev bad=0
  here=\$(stat -c '%d' .) || return 1
  for e in .[!.]* ..?* *; do
    [ -e "\$e" ] || [ -L "\$e" ] || continue
    "\$2" "\$e" && continue
    if [ ! -L "\$e" ]; then
      dev=\$(stat -c '%d' -- "\$e" 2>/dev/null) || dev=""
      if [ "\$dev" != "\$here" ]; then
        say "slot \$idx: \$1/\$(safe "\$e") is on another filesystem -- left in place"
        continue
      fi
    fi
    rm -rf --one-file-system -- "./\$e" || bad=1
  done
  return "\$bad"
}

# THE HOME, wholesale. Its entries, not the directory, so the home itself keeps
# its inode, its ownership and its mode: the shell dotfiles, the caches a tool
# decided to put there and anything a job planted are all just entries inside it.
( cd -- "\$home" && empty_here "\$home" spare_nothing ) || { say "slot \$idx: could not empty \$home"; rc=1; }
cp -a "\$SLOT_TEMPLATE/." "\$home/" || { say "slot \$idx: could not restore \$home from \$SLOT_TEMPLATE"; rc=1; }
chown -R "\$u:\$u" "\$home" || { say "slot \$idx: could not chown \$home"; rc=1; }
chmod 0750 "\$home" || { say "slot \$idx: could not chmod \$home"; rc=1; }

# THE SLOT'S PRIVATE /tmp, emptied the way the home is (#1383).
#
# PrivateTmp on the daemon and the agent (#25) keeps one slot's /tmp away from
# its SIBLINGS. It does nothing about the slot's own next job: the namespace
# lives as long as the daemon does, which is many jobs, so whatever a job left
# at a fixed path is still there for the one after it. gitleaks-action downloads
# to /tmp/gitleaks.tmp, and a second gitleaks job on the same slot died with
# "Destination file path ... already exists" -- a security gate failing over a
# file the diff never touched. A GitHub-hosted runner starts every job on an
# empty /tmp; this is what gives a slot the same.
#
# THE PATH IS NEVER THE LITERAL /tmp. Three callers run this script and only
# one of them is inside the slot's namespace: the job hooks, which sudo from the
# agent. The boot reset is ExecStartPre=+, which systemd runs WITHOUT the unit's
# sandboxing, and the idle and pin sweeps are root timers -- for all three, /tmp
# is the HOST's, and emptying it would take every other slot's daemon state and
# every root service's scratch with it. So the directory is reached through the
# namespace's owner, the slot's daemon: /proc/<its pid>/root/tmp resolves in its
# mount namespace whatever namespace this script is standing in.
#
# And it is still checked against the host's before anything goes. A daemon
# that somehow lost PrivateTmp would resolve to the host /tmp by that route too;
# that is a real fault, but it is the isolation #25 owns, and this script
# answering it by emptying the host /tmp would be the worse of the two. Refused
# with a line in the log, and NOT a refused marker: a mistaken refusal here must
# cost a leftover file, never every slot on the host.
#
# WHAT SURVIVES is what the two processes that outlive jobs keep there, and
# only in a shape a job cannot use to carry data across the boundary:
#
#   rootlesskit-*          dockerd-rootless.sh passes --copy-up=/etc AND
#                          --copy-up=/run, and each makes a bind directory
#                          here (os.MkdirTemp("/tmp", "rootlesskit-b")), binds
#                          the original onto it, MOVES that bind to <dir>/.ro<N> and
#                          removes the directory -- all before dockerd makes its
#                          socket. Removing it mid copy-up fails the daemon, and
#                          BindsTo then takes the agent down for good (Restart=no).
#                          So it is spared only in the shape the copy-up leaves
#                          it in, and only while that can still be running: an
#                          EMPTY real directory owned by the slot, with no daemon
#                          socket yet (#1387). A live host (rootlesskit 3.1.0,
#                          four slots an hour up) had no rootlesskit-* in any
#                          slot's /tmp, and each daemon's /etc was a tmpfs whose
#                          links name .ro<N>/, never /tmp -- so once the socket
#                          exists, or once one holds anything, it is a job's, and
#                          it goes like the rest.
#   dotnet-diagnostic-<pid>-*, clr-debug-pipe-<pid>-*
#                          the .NET runtime's socket and debug fifos -- spared
#                          only while <pid> is a live process of this slot, and
#                          only as a socket / a fifo, which hold no data.
#   .dotnet/shm, .dotnet/lockfiles
#                          its named-mutex state. Anything else in .dotnet goes.
#
# At BOOT the agent's ExecStartPre fires as soon as the Type=simple daemon has
# forked, which is while the copy-up is still running. So boot waits for the
# daemon's socket first -- a bounded wait -- and leaves /tmp alone if it never
# appears: the slot's first job boundary empties it instead.
#
# 'all' at completed and boot, when the quiesce above has stopped every writer
# the last job had. At 'started', and on a slot a live run holds -- where the
# run's own processes are deliberately spared and may still be using /tmp --
# only the fixed download paths in \$tmp_fixed go, and never a directory.
tmp_fixed="gitleaks.tmp"
tmp_pid_alive() { # <pid> -- a live process of this slot's uid
  case "\$1" in '' | *[!0-9]*) return 1 ;; esac
  [ -d "/proc/\$1" ] && [ "\$(stat -c '%u' "/proc/\$1" 2>/dev/null)" = "\$uid" ]
}
tmp_copyup_dir() { # <name> -- rootlesskit's copy-up directory, as it is while in use
  # find, not a glob: it counts dot-entries too, and a find that cannot read the
  # directory prints nothing, which reads as NOT empty -- a doubt removes it.
  [ -d "\$1" ] && [ ! -L "\$1" ] &&
    [ "\$(stat -c '%u' -- "\$1" 2>/dev/null)" = "\$uid" ] &&
    [ -n "\$(find "./\$1" -maxdepth 0 -type d -empty -print 2>/dev/null)" ]
}
tmp_spare() { # <name>
  local p
  case "\$1" in
    rootlesskit-*) [ ! -S "\$sock" ] && tmp_copyup_dir "\$1" ;;
    .dotnet) [ -d "\$1" ] && [ ! -L "\$1" ] ;;
    dotnet-diagnostic-*)
      p=\${1#dotnet-diagnostic-}
      [ -S "\$1" ] && tmp_pid_alive "\${p%%-*}" ;;
    clr-debug-pipe-*)
      p=\${1#clr-debug-pipe-}
      [ -p "\$1" ] && tmp_pid_alive "\${p%%-*}" ;;
    *) return 1 ;;
  esac
}
dotnet_spare() { # <name> -- inside .dotnet
  case "\$1" in shm | lockfiles) [ -d "\$1" ] && [ ! -L "\$1" ] ;; *) return 1 ;; esac
}
reset_slot_tmp() { # <all|fixed>
  # uid is local here and still visible to tmp_pid_alive: bash scopes locals
  # dynamically, so every function this one calls reads it.
  local dpid uid owner d name tick bad=0
  dpid=\$(systemctl show -p MainPID --value "ci-dockerd@\$idx.service" 2>/dev/null) || dpid=""
  case "\$dpid" in
    '' | 0 | *[!0-9]*)
      # No daemon, no namespace: the next one systemd starts comes with an empty
      # /tmp of its own, so there is nothing of the last job's to find.
      say "slot \$idx: its daemon is not running -- no private /tmp to empty"
      return 0
      ;;
  esac
  uid=\$(id -u "\$u" 2>/dev/null) ||
    { say "slot \$idx: could not resolve the uid of \$u -- its private /tmp was not emptied"; return 1; }
  # The pid systemd named, still the slot's own process when it is read. A daemon
  # that exited in between has taken its namespace with it.
  owner=\$(stat -c '%u' "/proc/\$dpid" 2>/dev/null) || owner=""
  if [ "\$owner" != "\$uid" ]; then
    say "slot \$idx: pid \$dpid is no longer \$u's daemon -- leaving its /tmp alone"
    return 0
  fi
  # Boot only: not while the daemon is still copying /etc up (see above).
  if [ "\$1" = all ] && [ "\$stage" = boot ]; then
    tick=0
    while [ ! -S "\$sock" ] && [ "\$tick" -lt 120 ]; do
      sleep 0.5
      tick=\$((tick + 1))
    done
    if [ ! -S "\$sock" ]; then
      say "slot \$idx: its daemon has no socket yet -- leaving /tmp to the first job boundary"
      return 0
    fi
  fi
  for d in tmp var/tmp; do
    # INTO the directory once, and everything after is relative to that handle.
    # A pid that exits and is reused mid-wipe cannot redirect a later rm to
    # another process's root, because no later rm goes through /proc at all.
    # The checks are then made on '.' itself, AFTER the cd, so what is verified
    # is exactly what gets emptied.
    (
      cd "/proc/\$dpid/root/\$d" 2>/dev/null || exit 0
      mine=\$(stat -c '%d:%i' . 2>/dev/null) || mine=""
      now=\$(stat -L -c '%d:%i' "/proc/\$dpid/root/\$d" 2>/dev/null) || now=""
      host=\$(stat -L -c '%d:%i' "/proc/1/root/\$d" 2>/dev/null) || host=""
      owner=\$(stat -c '%u' "/proc/\$dpid" 2>/dev/null) || owner=""
      if [ "\$owner" != "\$uid" ] || [ -z "\$mine" ] || [ "\$mine" != "\$now" ]; then
        say "slot \$idx: its daemon changed under the reset -- leaving its /\$d alone"
        exit 0
      fi
      if [ -z "\$host" ] || [ "\$mine" = "\$host" ]; then
        say "slot \$idx: its daemon's /\$d is not a private one -- refusing to empty what may be the host's"
        exit 0
      fi
      if [ "\$1" = all ]; then
        rc_d=0
        empty_here "/\$d" tmp_spare || rc_d=1
        if [ -d .dotnet ] && [ ! -L .dotnet ]; then
          ( cd .dotnet && empty_here "/\$d/.dotnet" dotnet_spare ) || rc_d=1
        fi
        [ "\$rc_d" = 0 ] || { say "slot \$idx: could not empty its private /\$d"; exit 1; }
      else
        for name in \$tmp_fixed; do
          # A file or a link at the name, never a directory: rm -f on a symlink
          # removes the link and never what it points at, and a directory there
          # is not a download leftover.
          if [ -f "./\$name" ] || [ -L "./\$name" ]; then
            rm -f -- "./\$name" || { say "slot \$idx: could not remove /\$d/\$name"; exit 1; }
          fi
        done
      fi
    ) || bad=1
  done
  return "\$bad"
}
if [ "\$stage" != started ] && [ "\$prune" = 1 ]; then
  reset_slot_tmp all || rc=1
else
  reset_slot_tmp fixed || rc=1
fi

# THE TOOL CACHE IS NOT SWEPT, AND THAT IS THE POINT — but it is REPORTED.
#
# $CACHE_SLOTS/<idx>/$TOOL_CACHE_NAME is outside _work and outside the home, so
# nothing above or below touches it: the runtime the image baked survives every
# job, which is the entire saving. What that leaves is one question nothing else
# on this host can answer — did the job actually HIT it?
#
# It can be answered from what is in the directory, without knowing anything about
# the workflow. The only things in a slot's tool cache are what boot extracted
# from the image's MANIFEST and what a JOB wrote, and the setup-* actions write
# exactly when they miss. So a <tool>/<version>/<arch>.complete marker that the
# manifest does not name IS a cache miss, and naming it names both sides of the
# disagreement: the version the workflow asked for and the version this image
# baked.
#
# Why this matters enough to be a log line: a baked version that disagrees with
# the pinned one does not fail. setup-node silently downloads, exactly as it does
# today, so the image would be bigger, the fleet no faster, and every measurement
# would look unchanged. This is the line that says otherwise.
#
# A REPORT AND NOT A CONTROL. The directory belongs to the slot, so a job can
# plant names in it and make this say whatever it likes about its own cache; it
# reaches nothing else, and root only reads names here — no traversal into
# content, no removal. A slot lying about its own cache miss is a slot that chose
# to be slow.
tools="$CACHE_SLOTS/\$idx/$TOOL_CACHE_NAME"
manifest="$TOOL_CACHE_MASTER/MANIFEST"
if [ -d "\$tools" ] && [ -s "\$manifest" ]; then
  # Read ONCE, before the loop. The names the loop walks are the SLOT's, so
  # anything done per name is work a job gets to choose the amount of.
  #
  # NAMES OF THEIR OWN (#1499). This script is one global scope, top to bottom,
  # and two names this block used to borrow are read far below it: "marker" is
  # the slot's clean marker, written by the last statement of a reset, and
  # "baked" is the path of the baked-image list the prune greps. Looping over
  # the tool cache in "marker" left it pointing at a runtime's .complete file,
  # so the reset truncated THAT, exited 0, and never wrote the clean marker:
  # every job on a host whose image carries a baked tool cache failed at its
  # started hook. Hence tc_baked and tc_done, which nothing else reads.
  tc_baked="\$(awk -F'\t' 'NF >= 3 { printf "%s%s %s", sep, \$1, \$2; sep = ", " }' "\$manifest")"
  seen=0
  for tc_done in "\$tools"/*/*/*.complete; do
    # The glob itself when nothing matched, which is the normal state on a slot
    # whose jobs all hit.
    [ -e "\$tc_done" ] || continue
    # BOUNDED, because the count is the slot's to choose. A job that planted ten
    # thousand markers would otherwise decide how long root spends in the reset
    # that stands between it and the next job, and the reset is what the sweeper
    # runs under a timeout.
    seen=\$((seen + 1))
    if [ "\$seen" -gt 32 ]; then
      say "slot \$idx: TOOL CACHE MISS — more than 32 runtimes in its tool cache, so reporting stopped there. This image baked \$tc_baked."
      break
    fi
    t_arch=\${tc_done##*/}; t_arch=\${t_arch%.complete}
    t_ver=\${tc_done%/*}; t_ver=\${t_ver##*/}
    t_tool=\${tc_done%/*/*}; t_tool=\${t_tool##*/}
    if awk -F'\t' -v t="\$t_tool" -v v="\$t_ver" -v a="\$t_arch" \
         'NF >= 3 && \$1 == t && \$2 == v && \$3 == a { hit = 1 } END { exit !hit }' \
         "\$manifest"; then
      continue
    fi
    say "slot \$idx: TOOL CACHE MISS — a job put \$(safe "\$t_tool") \$(safe "\$t_ver") (\$(safe "\$t_arch")) in its tool cache; this image baked \$tc_baked. The workflow pin and the image pin disagree, so that job downloaded its runtime from github.com and so will every job that asks for it."
  done
fi

# AND THEN THE TOOL CACHE IS REPLACED, which is what bounds the write above.
#
# Not swept, and re-seeded: the tree is outside _work on purpose, so nothing in
# this script empties it, and that is exactly why it is the first slot-writable
# tree of directly-EXECUTED binaries that outlives a job. The runner's own
# \`<work>/_tool\` was inside the tree emptied above, so a job that rewrote
# \`bin/node\` lost it at the boundary; moving the cache out of _work removes that
# bound unless it is restored here. A job may write in here freely — the setup-*
# actions must be able to — and everything it wrote is replaced from the image's
# verified master before the next job arrives.
#
# On \`completed\` and \`boot\` only. The slot loop's \`completed\` reset (after
# every agent exit) covers every job that has finished or died, so by the time a
# \`started\` reset runs the tree has already been replaced; re-extracting there
# would double the cost per job to bound nothing.
#
# Never fatal, and the seeder itself leaves an empty slot-owned directory behind
# when it gives up, so a slot whose cache could not be rebuilt downloads its
# runtime exactly as every host did before this layer existed.
case "\$stage" in
  completed|boot)
    if [ -x /opt/ci/job-hooks/seed-tool-cache.sh ]; then
      /opt/ci/job-hooks/seed-tool-cache.sh "\$idx" \
        || say "slot \$idx: could not re-seed its tool cache — its next job downloads its runtime"
    fi
    ;;
esac

# THE WORK FOLDER. Absent until the slot's first job, which is not a failure.
#
# The slot OWNS \$SLOT_ROOT/\$idx -- install_slot chowns the whole runner copy to
# it, because config.sh writes .runner and .credentials there -- so the slot can
# create, rename and replace names inside it, including _work itself. That makes
# every path below a name an untrusted account controls, and root is the one
# walking them. Two things follow, and this is the same namespace-ownership rule
# provision_slot_user states on \$SLOT_STATE/\$idx: root operates on a leaf inside
# a directory root owns, never inside one the slot owns.
#
# So _work is RENAMED into a root-owned holding directory for the duration and
# renamed back at the end. rename(2) is atomic and carries every open handle
# with it, so the runner keeps the workspace it already prepared; what it does
# not carry is the slot's ability to swap a name mid-loop. Without this the
# remove-then-recreate below is a root-owned TOCTOU: a second process of the
# same slot can plant a symlink at \$work between the rm and the install.
work="\$SLOT_ROOT/\$idx/_work"
held="\$SLOT_ROOT/.reset/\$idx/_work"
took=0
if [ -L "\$work" ]; then
  # Checked BEFORE anything follows it. -d is true through a symlink, so a slot
  # that replaced _work with a link to / would have had root walk and empty
  # whatever it pointed at. There is no reset to perform here, only a slot to
  # refuse: the marker is not written and the next job on it is failed.
  say "slot \$idx: \$work is a symlink -- refusing to reset through it"
  rc=1
elif [ -d "\$work" ]; then
  # A holding directory left behind by a reset that died mid-flight. It is under
  # a root-owned 0700 parent, so nothing in it came from a slot.
  rm -rf -- "\$held"
  if mv -T -- "\$work" "\$held"; then
    took=1
  else
    say "slot \$idx: could not take \$work for the reset"
    rc=1
  fi
fi
if [ "\$took" = 1 ]; then
  for e in "\$held"/* "\$held"/.[!.]* "\$held"/..?*; do
    # -e is FALSE for a dangling symlink, so -L is asked too: a link left pointing
    # at a path that no longer exists would otherwise survive every reset, still be
    # recorded clean, and break the next job when the runner prepares or enters that
    # name. The three globs together cover every entry -- plain, .name and ..name --
    # and an unmatched glob stays literal and is dropped by the same test.
    [ -e "\$e" ] || [ -L "\$e" ] || continue
    case "\${e##*/}" in
      _temp) [ "\$keep_temp" = 1 ] && continue ;;
      _actions) [ "\$keep_actions" = 1 ] && continue ;;
    esac
    # A directory is recreated EMPTY rather than left absent. At 'started' the
    # runner has ALREADY prepared the pipeline workspace — JobExtension creates
    # it while initializing the job, well before it appends this hook to the
    # pre-job steps — so a job whose first step is a plain 'run:' would chdir
    # into a path that had stopped existing. The CONTENT is what belongs to the
    # previous job; the directory itself belongs to this one, and _tool is on
    # PATH the same way.
    #
    # TWO levels deep, not one, and the missing level is what drained the fleet.
    # The directory the runner hands a step is \$RUNNER_WORKSPACE/<repo> --
    # \`_work/<repo>/<repo>\` -- so recreating only the depth-1 entry leaves that
    # chdir target absent. An ordinary job never notices: \`actions/checkout\`
    # recreates it in the first step, long before anything else needs it. The
    # FAILED job is the one that pays, and it pays with the slot rather than with
    # itself:
    #
    #   fail_after ends the job before any step runs  nothing recreates the
    #                                                 workspace
    #   the job-completed hook is launched IN it      it cannot start at all
    #   only that hook writes the clean marker        the marker is never written
    #   the next job finds no marker                  and fails itself, the same
    #                                                 way, forever
    #
    # So a hook written to cost one job costs the slot permanently, and the fleet
    # drains a slot at a time. Measured 2026-08-23: nine slots across three hosts,
    # every open pull request blocked, and reruns landing on a different poisoned
    # slot each time -- which reads as flake and is the opposite of it.
    #
    # Depth 2 is the contract rather than a guess: \`_temp\`, \`_actions\` and
    # \`_tool\` sit at depth 1 and the workspace at depth 2, and nothing the runner
    # enters is deeper. Bounded there deliberately -- recreating the skeleton of a
    # \`node_modules\` would be thousands of mkdirs for a tree no runner chdirs into.
    #
    # Note what is NOT done here: writing the marker on the fail_after path. The
    # wipe has just made the slot clean, so it is tempting, and it is wrong --
    # keep_temp deliberately spares \`_temp\` at 'started', and \`_temp\` is where
    # google-github-actions/auth leaves its credential file. Claiming clean over
    # that trades this liveness bug for the credential leak #110 exists to close.
    # The completed reset empties \`_temp\` and earns the marker honestly; the fix
    # is to let that reset RUN.
    d=0
    subdirs=""
    if [ -d "\$e" ]; then
      d=1
      # Listed from the root-owned holding directory, which the slot cannot reach
      # or rename into -- the same namespace-ownership rule the mv above exists
      # for. These names are ones root itself just read.
      [ "\$stage" = started ] &&
        subdirs=\$(find "\$e" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null)
    fi
    rm -rf -- "\$e" || { say "slot \$idx: could not remove \$e"; rc=1; }
    if [ "\$d" = 1 ] && [ "\$stage" = started ]; then
      install -d -o "\$u" -g "\$u" -m 0755 "\$e" || { say "slot \$idx: could not recreate \$e"; rc=1; }
      while IFS= read -r sub; do
        [ -n "\$sub" ] || continue
        install -d -o "\$u" -g "\$u" -m 0755 "\$e/\$sub" ||
          { say "slot \$idx: could not recreate \$e/\$sub"; rc=1; }
      done <<< "\$subdirs"
    fi
  done
  # Handed back. The slot still owns the parent, so it could have created a NEW
  # _work at the vacated name while root worked in the holding directory; that
  # name is not ours to remove, so the reset is refused instead and the slot is
  # left without a marker. Fail closed: the next started reset wipes everything
  # and fails that job, which is the outcome this hook exists to produce.
  if [ -e "\$work" ] || [ -L "\$work" ]; then
    say "slot \$idx: something recreated \$work while it was being reset -- refusing to hand it back"
    rc=1
  elif mv -T -- "\$held" "\$work"; then
    chown "\$u:\$u" "\$work" || { say "slot \$idx: could not chown \$work"; rc=1; }
    # AND THE MODE, not only the owner. The mode is whatever the last job left,
    # and a job owns this directory: one that ran \`chmod 000\` on its own
    # workspace -- or a tool that did it on the way out -- hands back a directory
    # its own user cannot enter, and every job after it fails before its first
    # step while the agent stays ONLINE. Restored HERE, from inside the holding
    # directory root owns, because this is the one place the name cannot be
    # swapped between the check and the write; install_slot deliberately refuses
    # rather than repairing, for exactly that reason.
    chmod 0755 "\$work" || { say "slot \$idx: could not restore the mode of \$work"; rc=1; }
  else
    say "slot \$idx: could not return \$work to slot \$idx"
    rc=1
  fi
fi

# THE IMAGE STORE, tags only.
#
# #231 moved the store to $SLOT_STATE/<idx>/docker precisely so every image the
# host warmed SURVIVES a reset -- that is what keeps the reset cheap -- and #233
# is the surface that leaves open. A job can 'docker tag' or 'docker build -t' a
# name the next job on this slot then resolves LOCALLY: 'docker run <name>' never
# contacts a registry when a local image by that name exists, and neither does a
# 'FROM' in a later build. The next job runs the previous job's content under a
# name it believes it fetched.
#
# Removing the store would be a cold start per job and would defeat the warm
# layer, so what goes is narrower. A tag is KEPT when either is true:
#
#   the image carries a RepoDigest   it came from a registry, by digest. A job
#                                    cannot forge one: 'docker tag' and
#                                    'docker build' produce none, and only a
#                                    pull or a push writes one.
#   its id is in the boot manifest   $SLOT_STATE/<idx>/baked-images, written by
#                                    record_baked_images() from what 'docker
#                                    load' reported at boot. Root-owned, in the
#                                    same root-owned directory as the clean
#                                    marker, so a slot cannot add to it.
#
# Everything else is a name this host has no record of anyone fetching. A MISSING
# manifest reads as an empty one -- a pool that bakes no images has no
# /opt/ci-images and gets no file -- which is correct: with nothing baked, a
# registry digest is the only thing that vouches for a tag.
#
# The NAME goes, not the content: 'docker rmi --no-prune' on one reference of a
# multiply-referenced image untags it, and the layers stay in the store. A
# rebuild is still warm, and the digest-bearing images are untouched.
#
# A daemon that is not there is not a failure here. It already fails the next job
# at its first 'docker' line, and refusing the clean marker on top of that would
# turn a slot with no dockerd into a slot that also fails every job for a reason
# it does not name. A tag that will not go IS a failure: that slot is poisoned,
# and the marker is exactly the claim it must not get.
if [ "\$stage" != started ] && [ "\$prune" = 1 ]; then
  # Never through a socket the daemon does not answer on (#1392): rc is already
  # 1 for that above, and asking a job's listener what to untag proves nothing.
  if [ "\$dsock" != foreign ] && [ -S "\$sock" ]; then

    # A failed listing or inspect is not an empty one (#1392 review): the tags it
    # would have found are exactly what the next job must not inherit. Taken
    # without a pipe, so the status is docker's and not sort's.
    if ! ids=\$(timeout 30 sudo -u "\$u" DOCKER_HOST="unix://\$sock" \
                docker image ls --all --quiet --no-trunc 2>"\$derr"); then
      say "slot \$idx: could not list the local images -- no tag was checked and the slot is not clean\$(docker_said)"
      rc=1
      ids=""
    fi
    ids=\$(printf '%s\n' "\$ids" | sort -u)
    if [ -n "\$ids" ]; then
      # One inspect for the whole store rather than one per image: a slot that
      # has run a few builds holds dozens, and this runs between every pair of
      # jobs.
      #
      # word-splitting \$ids is the point -- one id per argument.
      # shellcheck disable=SC2086
      if ! info=\$(timeout 60 sudo -u "\$u" DOCKER_HOST="unix://\$sock" \
                   docker image inspect \
                   --format '{{.Id}} {{len .RepoDigests}} {{range .RepoTags}}{{.}} {{end}}' \
                   \$ids 2>"\$derr"); then
        say "slot \$idx: could not inspect the local images -- the slot is not clean\$(docker_said)"
        rc=1
      fi
      while read -r id ndig tags; do
        [ -n "\$id" ] || continue
        [ "\$ndig" = 0 ] || continue
        grep -qxF -- "\$id" "\$baked" 2>/dev/null && continue
        for t in \$tags; do
          case "\$t" in '' | '<none>:<none>') continue ;; esac
          if timeout 30 sudo -u "\$u" DOCKER_HOST="unix://\$sock" \
               docker rmi --no-prune -- "\$t" >/dev/null 2>&1; then
            say "slot \$idx: dropped local image tag \$t -- no registry digest and not baked at boot"
          else
            say "slot \$idx: could not drop local image tag \$t"
            rc=1
          fi
        done
      done <<< "\$info"
    fi
  fi
fi

# Written LAST and only on success, into a directory no slot can write. It is
# the assertion "this slot is in the state the template describes", and a reset
# that half-failed has not earned it. Not written at 'started', because the slot
# is about to be dirtied by the job that is starting.
#
# WHAT THE CLAIM COVERS, exactly. Until #237 it was read as "nothing of the last
# job survives here", and file removal alone could not support that: a container
# or a background process that outlived the job could put a dotfile or a
# credential back after the removal and before this line. Both are now stopped
# BEFORE anything is removed, so the marker means what it is read to mean -- with
# one stated exception, which is the slot HELD by a live run. There the run's
# own later jobs land back on this slot and are meant to find the stack the
# anchor brought up, so containers, tags and processes are all spared and the
# marker asserts only the template state of the home and the workspace. The
# sweeper's teardown at expiry runs this same reset with the hold gone, and
# nothing a run left behind outlives the run.
#
# AND THAT A CONTAINER CAN START HERE AT ALL (#1622): after the quiesce, so
# nothing above can take the manager it brings back. Held slots too -- a run's
# later jobs need it as much as a fresh one does.
if [ "\$stage" != started ]; then
  ensure_user_manager || rc=1
fi
if [ "\$rc" = 0 ] && [ "\$stage" != started ]; then
  : >"\$marker" || rc=1
  # AND THEN LOOKED FOR, BY ITS OWN PATH (#1499). The write above goes through a
  # name, and a name can be reassigned anywhere in the thousand lines between
  # where it is set and here. When that happened the write succeeded -- on some
  # other file -- and the reset exited 0 without a marker and without a word,
  # so the only symptom was the NEXT job failing with "was not left clean". A
  # reset may not claim success without its marker: the path is spelled out
  # again rather than read back from the name, and its absence is a logged
  # failure of THIS reset.
  if [ ! -f "\$SLOT_STATE/\$idx/clean" ]; then
    say "slot \$idx: the reset finished but its clean marker \$SLOT_STATE/\$idx/clean does not exist (the write went to \$(safe "\$marker")) -- the slot is NOT clean and this reset fails"
    rc=1
  fi
fi

# THE COUNT, decided by the same rc the marker was. A reset that reached the
# template state is the only evidence that this slot can still be returned to
# it, so it is the only thing that clears the count — and a reset that could
# not is exactly the condemned-by-design case #277 leaves behind: a container
# that will not die, a tag that will not drop, a _work the slot recreated under
# us. 'started' is skipped in both directions: it never earns the marker, so
# clearing on it would erase the history at the start of every job, and the
# burn it may have just recorded above is already counted.
if [ "\$stage" != started ]; then
  if [ "\$rc" = 0 ]; then
    rm -f -- "\$burns"
  else
    burn_add
  fi
fi

# AN END-OF-JOB RESET THAT COULD NOT CLEAN (#1544, #1484, #1570). It never
# reaches a job: the only end-of-job reset is the slot loop's, run after the
# agent has exited, so the job's own steps stay the verdict on the job and a
# slot that could not be cleaned is the fleet's problem, not the pull
# request's. Measured 2026-10-11: \`docker ps\` failing against a rootless
# daemon that was mid-restart turned a passed \`data-model\` check red when this
# reset still ran inside the job, and a red check at a PR head blocks the lane.
# The loop does not register a slot this reset could not clean, and the burn
# counted above is what condemns it.

[ "\$fail_after" = 1 ] && exit 1
exit "\$rc"
EOF
  # A here-document is expanded BEFORE cat ever runs, and this script runs under
  # `set -u`. One unescaped name in the body above -- in a comment line as
  # readily as in code -- aborts that expansion, and because the `>` redirect
  # has already truncated the target the failure leaves a ZERO-BYTE file with
  # the right owner and the right mode. Every slot unit then dies on
  # `ExecStartPre` with `Exec format error` (203/EXEC), on a host that went on
  # to announce itself ready. Measured 2026-08-23: eight of eleven hosts served
  # nothing for hours this way. So the write is not trusted, it is checked.
  [ -s /opt/ci/job-hooks/slot-reset.sh ] ||
    { log "slot-reset.sh came out empty -- a name in its here-document did not expand"; return 1; }
  bash -n /opt/ci/job-hooks/slot-reset.sh ||
    { log "slot-reset.sh is not parseable -- refusing to install it"; return 1; }
  chown root:root /opt/ci/job-hooks/slot-reset.sh || return 1
  chmod 0755 /opt/ci/job-hooks/slot-reset.sh || return 1

  # The credential-only hook this supersedes. Removed rather than left behind: a
  # warm host reboots into a newer copy of this script with the old file still
  # on its boot disk, and a stale reset that removes two directories is worse
  # than none at all — it looks like the reset is happening.
  rm -f /opt/ci/job-hooks/reset-credentials.sh

  install_slot_reset_sudoers || return 1
}

# What a slot may run as root, spelled out to the argument. sudoers matches a
# command line literally, so listing the two stages IS the allowlist: there is
# no permitted form that names another slot's index, and none that reaches the
# `boot` path systemd uses.
install_slot_reset_sudoers() {
  local f=/etc/sudoers.d/ci-slot-reset tmp i u
  tmp=$(mktemp) || return 1
  {
    echo "# Written by host-startup.sh. Lets each slot ask root to reset ITSELF"
    echo "# at job start. The index comes from SUDO_UID, never from an argument."
    # `started` only (#1570): the end-of-job reset is the slot loop's, as root,
    # so no slot needs to be able to ask for one.
    for i in $(seq 1 "$SLOTS"); do
      u=$(slot_user "$i")
      printf '%s ALL=(root) NOPASSWD: /opt/ci/job-hooks/slot-reset.sh started\n' "$u"
    done
  } >"$tmp" || { rm -f "$tmp"; return 1; }
  chmod 0440 "$tmp" || { rm -f "$tmp"; return 1; }

  # Validated BEFORE it is installed. A file in /etc/sudoers.d that does not
  # parse does not fail open on the one rule it was meant to add: sudo refuses
  # the whole ruleset, and every sudo on the host stops working — including the
  # one install_slot needs to register an agent at all.
  if ! visudo -cqf "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"
    log "refusing to install $f: it does not pass visudo"
    return 1
  fi
  install -o root -g root -m 0440 "$tmp" "$f" || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
}

# --- the pin hold -------------------------------------------------------------
#
# One workflow run keeps one host for as long as it needs it
# (adr-pr-host-affinity.md §3.1, ci-pr-shared-infra.md §6). The mechanism is a
# single root-owned record on the host naming the run that holds it and the
# moment the hold expires, republished into a guest attribute so the controller
# can see it without an SSH probe it has no place to make.
#
# The consumer-facing spelling is the one the contract publishes, and it is a
# flag form rather than a verb because a workflow author writes it by hand:
#
#   ci-pin-hold --run "$GITHUB_RUN_ID" --ttl "$CI_PIN_TTL" [--reserve-slot]
#
# `renew` and `status` are bare verbs because nothing outside this host calls
# them. Four properties are load-bearing, and each is a decision the ADR argues
# rather than an implementation detail:
#
#   ADMISSION, NOT REQUEST.  A reserve refuses when the host already carries a
#   hold for a DIFFERENT live run, and the refusal is exit 0 with `pinned=0` —
#   the loser continues unpinned, which this design already supports. If every
#   anchor that asked were granted, several runs starting together would take
#   every slot on one host and each would then wait out the others' TTLs on the
#   stack it was blocking: a deadlock built entirely out of successful steps.
#
#   MONOTONIC.  There is no verb that shortens or removes a hold. `renew`
#   extends by the TTL RECORDED IN THE HOLD, never by one the caller supplies,
#   and any slot on the host may call it — a co-tenant must be able to keep a
#   host alive and must not be able to release someone else's. The sweeper is
#   the only thing that ends a hold: at its expiry, or once GITHUB says the run
#   that holds it has completed (install_pin_run_status) — a fact no job on the
#   host can forge.
#
#   THE INDEX IS NEVER AN ARGUMENT.  Same rule slot-reset.sh states: which slot
#   is speaking comes from SUDO_UID, which sudo sets itself and env_reset
#   strips from the caller's environment.
#
#   A HOLD DOES NOT SURVIVE A REBOOT.  It records the boot it was written under.
#   Rootless containers do not outlive the guest, so a hold carried across a
#   warm reboot would pin a host to a stack that no longer exists and fail the
#   run slowly instead of quickly. A stale hold is released as orphaned.
PIN_DIR="$SLOT_STATE/.pin"
# 30 minutes by default and 2 hours at most. The default is long enough for the
# tail of an ordinary run and short enough that a run which died without ever
# reaching a completed hook does not hold a host through a lunch break; the
# clamp is what stops a job asking for a day, and it is also how long an
# abandoned hold can pin a host. A hold is renewed at the start of every job on
# a held host, so the TTL bounds the GAP between jobs, not the run.
PIN_DEFAULT_TTL=1800
PIN_MAX_TTL=7200

install_pin_hold() {
  mkdir -p "$PIN_DIR" || return 1
  chown root:root "$PIN_DIR" || return 1
  # 0755, not 0700: a job may READ the record — that is how a consumer learns
  # which run holds the host it is on — and no job may write it.
  chmod 0755 "$PIN_DIR" || return 1

  # A UTILITY host (#1639) gets no pin hold. Its slots serve different
  # repositories, with no controller and no shared stack to keep a run on, and
  # the hold's run-status check mints its token for the host's nominal $REPO --
  # the wrong repository for every other slot. The directory stays, empty and
  # root-owned, so the slot loop reads it as "no hold" exactly as on a fresh
  # pool host.
  if [ "$UTILITY" = true ]; then
    disable_pin_hold || return 1
    return 0
  fi

  cat >/opt/ci/job-hooks/pin-hold.sh <<EOF
#!/usr/bin/env bash
# Installed by host-startup.sh. Runs as root. See install_pin_hold().
set -uo pipefail

SLOT_STATE="$SLOT_STATE"
SLOT_USER_PREFIX="$SLOT_USER_PREFIX"
PIN_DIR="$PIN_DIR"
PIN_DEFAULT_TTL=$PIN_DEFAULT_TTL
PIN_MAX_TTL=$PIN_MAX_TTL
SLOTS=$SLOTS
HOST_LABEL="$HOST_LABEL"

RECORD="\$PIN_DIR/host"
LOCK="\$PIN_DIR/.lock"

# Admission is a CHECK followed by a WRITE, and between the two it was not
# exclusive. Two anchors on two idle slots could each read "no live hold", each
# write, and each be told pinned=1 -- the atomic rename kept the file whole and
# lost one reservation entirely, leaving that run pinned to a host where its
# slot and its stack are protected by nothing. The rename was never the race.
#
# The sweeper takes the same lock, because "no live hold" and "the sweeper is
# halfway through releasing one" are different states that looked identical.
take_lock() { # <what>
  exec 9>>"\$LOCK" || { say "refusing \$1: cannot open \$LOCK"; return 1; }
  flock -w 15 9 || { say "refusing \$1: another caller holds the admission lock"; return 1; }
  return 0
}

say() { logger -t ci-pin-hold -- "\$*" 2>/dev/null || true; echo "pin hold: \$*" >&2; }

# The reset's safe(), for the same reason: a job reaches this through sudo, and
# the sudoers rule's trailing \`*\` lets it append any argument it likes. Echoed
# raw into a root log line, that argument is text a job writes into the log
# the slot alerts read (#1403).
safe() {
  printf '%.120s' "\$(printf '%s' "\$1" | tr '\n\t' '  ' | tr -d '\000-\037')"
}

boot_id() { cat /proc/sys/kernel/random/boot_id 2>/dev/null; }

# The guest attribute the controller reads. Best effort by design: the hold on
# disk is the truth this host acts on, and a metadata server that did not answer
# must not turn into a host that forgets it is holding a run. The controller's
# own reader is monotonic (§2.4), so a PUT that is late is merely late.
publish() {
  curl --silent --show-error --fail --connect-timeout 3 --max-time 10 \
    -X PUT --data "\$1" -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/instance/guest-attributes/ci/pin-hold" \
    >/dev/null 2>&1 || say "could not publish the hold to guest attributes (the record on disk still stands)"
}

# The contract publishes a DURATION -- 'CI_PIN_TTL: 90m' -- because that is what
# a workflow author writes next to a timeout-minutes they already own. Seconds
# are accepted bare so the host's own callers need no suffix.
parse_ttl() { # <text> -> seconds on stdout; non-zero on refusal
  local t="\$1" n unit
  case "\$t" in
    *[0-9]s) n="\${t%s}"; unit=1 ;;
    *[0-9]m) n="\${t%m}"; unit=60 ;;
    *[0-9]h) n="\${t%h}"; unit=3600 ;;
    *[0-9])  n="\$t";     unit=1 ;;
    *) return 1 ;;
  esac
  case "\$n" in '' | *[!0-9]*) return 1 ;; esac
  [ "\${#n}" -le 9 ] || return 1
  printf '%s' "\$((n * unit))"
}

# Sets R_RUN R_SLOT R_TTL R_EXPIRY R_RESERVE R_BOOT. Returns 1 when there is no
# usable record, and 2 when there is one but it belongs to an earlier boot.
#
# A record that does not parse is treated as ABSENT here and as PRESENT by the
# sweeper, and the asymmetry is deliberate: refusing to grant a new hold over
# something unreadable would wedge the host forever, while sweeping something
# unreadable away would be the one path by which a corrupted byte releases a
# live run's host.
read_record() {
  R_RUN=""; R_SLOT=""; R_TTL=""; R_EXPIRY=""; R_RESERVE=0; R_BOOT=""
  [ -f "\$RECORD" ] || return 1
  local k v
  while IFS='=' read -r k v; do
    case "\$k" in
      run) R_RUN="\$v" ;;
      slot) R_SLOT="\$v" ;;
      ttl) R_TTL="\$v" ;;
      expiry) R_EXPIRY="\$v" ;;
      reserve) R_RESERVE="\$v" ;;
      boot) R_BOOT="\$v" ;;
    esac
  done <"\$RECORD"
  case "\$R_RUN:\$R_SLOT:\$R_TTL:\$R_EXPIRY:\$R_RESERVE" in
    ?*:[0-9]*:[0-9]*:[0-9]*:[01]) ;;
    *) return 1 ;;
  esac
  [ "\$R_BOOT" = "\$(boot_id)" ] || return 2
  return 0
}

# The record is replaced by RENAME, never by writing over the live file. A
# reader that opened it between a truncate and a write would see a hold with no
# expiry, and read_record would call that absent — which is the one reading that
# releases a host somebody is using.
write_record() { # <run> <slot> <ttl> <expiry> <reserve>
  local tmp
  tmp=\$(mktemp "\$PIN_DIR/.host.XXXXXX") || return 1
  {
    printf 'run=%s\n' "\$1"
    printf 'slot=%s\n' "\$2"
    printf 'ttl=%s\n' "\$3"
    printf 'expiry=%s\n' "\$4"
    printf 'reserve=%s\n' "\$5"
    printf 'boot=%s\n' "\$(boot_id)"
  } >"\$tmp" || { rm -f "\$tmp"; return 1; }
  chmod 0644 "\$tmp" || { rm -f "\$tmp"; return 1; }
  mv -f -- "\$tmp" "\$RECORD" || { rm -f "\$tmp"; return 1; }
}

idx=""
if [ -n "\${SUDO_UID:-}" ]; then
  u=\$(getent passwd "\$SUDO_UID" | cut -d: -f1)
  case "\$u" in
    "\$SLOT_USER_PREFIX"[0-9]*) idx=\${u#"\$SLOT_USER_PREFIX"} ;;
    *) say "refusing: uid \$SUDO_UID (\$u) is not a slot user"; exit 1 ;;
  esac
fi

now=\$(date +%s)

case "\${1:-}" in
  --run)
    [ -n "\$idx" ] || { say "refusing: reserve must come from a slot"; exit 1; }
    run=""; ttl_text=""; reserve=0; slot_to_write=""; expiry_to_write=""
    while [ "\$#" -gt 0 ]; do
      case "\$1" in
        # \`shift 2 || break\` accepted a flag with no value and fell through
        # to the default TTL, or to an empty run id caught much later by the
        # shape check. A workflow that wrote \`--ttl\` and forgot the duration got
        # a hold it did not ask for, and no diagnostic saying so.
        --run) [ "\$#" -ge 2 ] || { say "refusing: --run needs a value"; exit 1; }; run="\$2"; shift 2 ;;
        --ttl) [ "\$#" -ge 2 ] || { say "refusing: --ttl needs a value"; exit 1; }; ttl_text="\$2"; shift 2 ;;
        --reserve-slot) reserve=1; shift ;;
        *) say "refusing: unknown argument '\$(safe "\$1")'"; exit 1 ;;
      esac
    done

    # The run id lands in a file, a log line and a guest attribute. Shape-checked
    # rather than quoted-and-hoped: GITHUB_RUN_ID is a number today, and the
    # workflows that pass it are not this repository's to police.
    case "\$run" in
      '' | *[!A-Za-z0-9._-]*) say "refusing: '\$run' is not a usable run id"; exit 1 ;;
    esac
    [ "\${#run}" -le 64 ] || { say "refusing: run id is longer than 64 characters"; exit 1; }

    ttl=""
    if [ -n "\$ttl_text" ]; then
      ttl=\$(parse_ttl "\$ttl_text") || { say "refusing: '\$ttl_text' is not a duration"; exit 1; }
    fi
    [ -n "\$ttl" ] || ttl=\$PIN_DEFAULT_TTL
    [ "\$ttl" -ge 60 ] || ttl=60
    [ "\$ttl" -le "\$PIN_MAX_TTL" ] || ttl=\$PIN_MAX_TTL

    # A one-slot host cannot reserve: the reservation takes the slot out of
    # service, and taking the only slot out of service is a host that serves
    # nobody, including the run that asked. Refused rather than downgraded, so
    # the workflow learns it needs a pool with room instead of losing its stack
    # to the next job that lands.
    if [ "\$reserve" = 1 ] && [ "\$SLOTS" -lt 2 ]; then
      say "refusing --reserve-slot: this host has one slot, and reserving it would leave the run nowhere to run"
      exit 1
    fi

    take_lock "the hold" || exit 1
    read_record; rr=\$?
    if [ "\$rr" = 0 ] && [ "\$R_RUN" != "\$run" ] && [ "\$R_EXPIRY" -gt "\$now" ]; then
      # The admission decision, and the whole reason this is not a request.
      say "slot \$idx: run \$run may not reserve this host — run \$R_RUN holds it for another \$((R_EXPIRY - now))s"
      echo "pinned=0"
      exit 0
    fi

    # An EXPIRED RESERVATION is not a free host, and reading it as one leaked a
    # slot every time. The sweeper releases a reservation by tearing the stack
    # down and resetting the slot, after which its slot loop registers it
    # again; between the expiry and the next 30-second tick the record still
    # describes an unregistered slot over a live stack. Overwriting it there
    # discards the only thing that says any of that has to happen, so the old
    # stack survives, the slot stays unregistered, and the new run reserves a
    # different slot. Repeat and the host runs out.
    if [ "\$rr" = 0 ] && [ "\$R_RUN" != "\$run" ] && [ "\$R_RESERVE" = 1 ]; then
      say "slot \$idx: run \$run may not take this host yet — run \$R_RUN's reservation expired \$((now - R_EXPIRY))s ago and the sweeper has not released it"
      echo "pinned=0"
      exit 0
    fi

    slot_to_write=\$idx
    expiry_to_write=\$((now + ttl))
    if [ "\$rr" = 0 ] && [ "\$R_RUN" = "\$run" ]; then
      # A repeated claim by the SAME run may ADD a reservation -- the documented
      # flow is an anchor that pins, then an owner job that reserves -- and may
      # not do anything else. The record is world-readable by design, so a
      # co-tenant can read R_RUN and call with it; matching the run id is an
      # identity CLAIM and not proof of one. Keeping the reserved slot and the
      # later of the two expiries costs the real owner nothing, and leaves that
      # caller nothing to move: it cannot walk the reservation onto its own slot
      # and it cannot shorten a hold by asking for a smaller TTL.
      [ "\$R_RESERVE" = 1 ] && { reserve=1; slot_to_write=\$R_SLOT; }
      [ "\$R_EXPIRY" -gt "\$expiry_to_write" ] && expiry_to_write=\$R_EXPIRY
    fi

    write_record "\$run" "\$slot_to_write" "\$ttl" "\$expiry_to_write" "\$reserve" \
      || { say "could not write the hold"; exit 1; }
    publish "\$run \$expiry_to_write"
    say "slot \$slot_to_write: run \$run holds this host for another \$((expiry_to_write - now))s (reserve=\$reserve)"
    echo "pinned=1"
    echo "host_label=\$HOST_LABEL"
    echo "reserved=\$reserve"
    ;;

  renew)
    # The TTL comes from the record because the renewing job is not always the
    # job that reserved: a consumer inside a 'container:' cannot reach this
    # binary at all, so the renewal is made by the host's job-started hook,
    # which has no view of a workflow-level env:.
    #
    # \`--run\` is how that hook says WHICH run it is renewing for. Without it,
    # every job on the host renewed whatever hold it found: once the owning run
    # finished or was cancelled, an unrelated job landing on any slot pushed the
    # expiry forward again, and the stopped slot, the surviving stack and the
    # veto on this host's removal all outlived the run indefinitely. A TTL only
    # ends a hold if nothing keeps feeding it.
    shift
    renew_run=""
    while [ "\$#" -gt 0 ]; do
      case "\$1" in
        --run) [ "\$#" -ge 2 ] || { say "refusing: --run needs a value"; exit 1; }; renew_run="\$2"; shift 2 ;;
        *) say "refusing: unknown argument '\$(safe "\$1")'"; exit 1 ;;
      esac
    done
    # An absent or empty --run is not an identity claim, and renewing on one
    # renews whatever hold happens to be there — the very thing --run exists to
    # stop. Sudoers no longer permits the bare verb; this refuses it too, so
    # neither door depends on the other staying shut.
    [ -n "\$renew_run" ] || { say "refusing: renew needs --run <id>"; exit 1; }
    take_lock "the renewal" || exit 1
    read_record || { echo "pinned=0"; exit 0; }
    [ "\$R_EXPIRY" -gt "\$now" ] || { echo "pinned=0"; exit 0; }
    if [ "\$renew_run" != "\$R_RUN" ]; then
      say "not renewing: this job belongs to run \$renew_run and the hold is run \$R_RUN's"
      echo "pinned=0"
      echo "run=\$R_RUN"
      exit 0
    fi
    # Monotonic: only ever forward, and never past the clamp.
    new=\$((now + R_TTL))
    [ "\$new" -gt "\$R_EXPIRY" ] || new=\$R_EXPIRY
    write_record "\$R_RUN" "\$R_SLOT" "\$R_TTL" "\$new" "\$R_RESERVE" || exit 1
    publish "\$R_RUN \$new"
    echo "pinned=1"
    echo "run=\$R_RUN"
    ;;

  status)
    read_record || { echo "pinned=0"; exit 0; }
    echo "pinned=1"
    echo "run=\$R_RUN"
    echo "slot=\$R_SLOT"
    echo "reserved=\$R_RESERVE"
    echo "expires_in=\$((R_EXPIRY - now))"
    ;;

  *)
    say "refusing: expected --run <id> [--ttl <duration>] [--reserve-slot], or renew, or status"
    exit 1
    ;;
esac
exit 0
EOF
  chown root:root /opt/ci/job-hooks/pin-hold.sh || return 1
  chmod 0755 /opt/ci/job-hooks/pin-hold.sh || return 1

  # On PATH, because a workflow step should not have to know where this host
  # keeps its hooks. The shim is what the sudoers rules name.
  cat >/usr/local/bin/ci-pin-hold <<'EOF'
#!/usr/bin/env bash
# Installed by host-startup.sh. Runs as the slot user. See install_pin_hold().
set -uo pipefail
exec sudo -n /opt/ci/job-hooks/pin-hold.sh "$@"
EOF
  chown root:root /usr/local/bin/ci-pin-hold || return 1
  chmod 0755 /usr/local/bin/ci-pin-hold || return 1

  install_pin_hold_sudoers || return 1
  install_pin_run_status || return 1
  install_pin_sweep || return 1
}

# disable_pin_hold -- a UTILITY host's side of install_pin_hold (#1639): no
# helper, no shim, no sudoers drop-in, no run-status check, no sweep. Removed
# rather than merely not written, so nothing an earlier boot or the image left
# behind still grants a slot root on pin-hold.sh. Fails CLOSED: a sudoers rule
# that is still there after this is a utility host that must not register.
disable_pin_hold() {
  systemctl disable --now ci-pin-sweep.timer >>/var/log/ci-host.log 2>&1 || true
  rm -f -- /etc/sudoers.d/ci-pin-hold /usr/local/bin/ci-pin-hold \
    /opt/ci/job-hooks/pin-hold.sh /opt/ci/job-hooks/pin-run-status.sh \
    /opt/ci/job-hooks/pin-sweep.sh || return 1
  [ ! -e /etc/sudoers.d/ci-pin-hold ] || return 1
  log "no pin hold on a utility host -- its slots serve different repositories (#1639)"
}

install_pin_hold_sudoers() {
  local f=/etc/sudoers.d/ci-pin-hold tmp i u
  tmp=$(mktemp) || return 1
  {
    echo "# Written by host-startup.sh. Lets a slot take, extend and read the"
    echo "# host's pin hold. There is no verb here that shortens or removes one:"
    echo "# a co-tenant must be able to keep a host alive and must not be able to"
    echo "# release somebody else's run. The sweeper is the only thing that ends"
    echo "# one: at its expiry, or once GitHub says its run has completed."
    echo "#"
    echo "# The reserve form takes a wildcard because its arguments are a run id"
    echo "# and a duration nobody can enumerate here. What bounds it is the first"
    echo "# argument being pinned to --run, and pin-hold.sh validating every"
    echo "# field it then reads: sudo matches argv, so there is no shell for the"
    echo "# wildcard to reach, and no argument that names another slot."
    for i in $(seq 1 "$SLOTS"); do
      u=$(slot_user "$i")
      printf '%s ALL=(root) NOPASSWD: /opt/ci/job-hooks/pin-hold.sh --run *, /opt/ci/job-hooks/pin-hold.sh renew --run *, /opt/ci/job-hooks/pin-hold.sh status\n' "$u"
    done
  } >"$tmp" || { rm -f "$tmp"; return 1; }
  chmod 0440 "$tmp" || { rm -f "$tmp"; return 1; }
  if ! visudo -cqf "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"
    log "refusing to install $f: it does not pass visudo"
    return 1
  fi
  install -o root -g root -m 0440 "$tmp" "$f" || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
}

# --- has the holding run finished? --------------------------------------------
#
# A hold used to end only at its expiry, and an anchor asks for a TTL that
# covers its slowest run: IntegrateIT asks for the 2-hour clamp, its runs take
# about 15 minutes, and a reserving hold keeps one slot unregistered the whole
# time. Measured 2026-10-22: run 39802304582 completed at 15:24Z and its slot
# came back at 17:11Z, and every sweep in six hours was an expiry -- one slot in
# four missing on every held host, on a pool already at max_hosts.
#
# So the sweep asks GitHub. `pin-run-status.sh <run id>` prints `completed` or
# `active`, and exits non-zero when it could not tell -- which the sweep reads as
# "keep the hold": the TTL stays the backstop for every failure here. The answer
# comes from the API and not from the host because nothing a job can write on
# this host may shorten a hold (MONOTONIC, above).
#
# Its token is minted with the `run-status` scope: Actions read on this one
# repository, nothing else. Assembled from this file's own functions (declare
# -f), as the slot loop is, so the mint it runs is the one reviewed here.
install_pin_run_status() {
  local f=/opt/ci/job-hooks/pin-run-status.sh tmp
  tmp=$(mktemp) || return 1
  {
    printf '#!/usr/bin/env bash\n'
    printf '# Installed by host-startup.sh. Runs as root, called by pin-sweep.sh. See install_pin_run_status().\n'
    printf 'set -uo pipefail\n'
    printf 'PATH=%q\n' "$PATH"
    printf 'LOG_TAG=ci-pin-sweep\n'
    declare -p OWNER REPO APP_ID INSTALL_ID KEY_SECRET CURL_TIMEOUTS GH_RATE_FILE
    declare -f log safe_for_log gh_token rate_limit_note rate_limit_left
    cat <<'EOF'

# GITHUB_RUN_ID is a number. The hold accepts a wider shape, and anything that
# is not a number here is a run this host cannot ask about: unknown, so kept.
run="${1:-}"
case "$run" in
  '' | *[!0-9]*) log "pin-run-status: '$(safe_for_log "$run")' is not a run id -- cannot tell"; exit 2 ;;
esac
[ "${#run}" -le 20 ] || exit 2

tok=$(gh_token run-status) || exit 1
[ -n "$tok" ] || { log "pin-run-status: the token mint returned nothing"; exit 1; }

# The token is not an argument, for the reason gh_token's JWT is not one. The
# response headers go to a file so a 403/429 that is GitHub's rate limit records
# the host-wide pause, exactly as a refused mint does (#1674).
hdr=$(mktemp 2>/dev/null) || hdr=/dev/null
resp=$(curl "${CURL_TIMEOUTS[@]}" -sS -D "$hdr" -w '\n%{http_code}' \
  -K <(printf 'header = "Authorization: Bearer %s"\n' "$tok") \
  -H "Accept: application/vnd.github+json" \
  "https://api.github.com/repos/$OWNER/$REPO/actions/runs/$run") || resp=$'\n000'
code=${resp##*$'\n'}
if [ "$code" != 200 ]; then
  hint=""
  msg=$(printf '%s' "${resp%$'\n'*}" | sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -c 200)
  case "$code" in 403 | 429) rate_limit_note "$code" "$hdr" "$msg" && hint=" -- GitHub's rate limit; this host pauses registering for $(rate_limit_left)s" ;; esac
  [ "$hdr" = /dev/null ] || rm -f -- "$hdr"
  log "pin-run-status: run $run: HTTP $code$hint -- cannot tell, the hold is kept"
  exit 1
fi
[ "$hdr" = /dev/null ] || rm -f -- "$hdr"
body=${resp%$'\n'*}

# No jq on the host. The run object's own `id` and `status` come before every
# nested object in GitHub's rendering, so the FIRST of each is the run's -- and
# the id is checked against the one asked for, so an answer about anything else
# reads as unknown rather than as a verdict.
id=$(printf '%s' "$body" | grep -o '"id"[[:space:]]*:[[:space:]]*[0-9]*' | head -n 1 | grep -o '[0-9]*$')
status=$(printf '%s' "$body" | grep -o '"status"[[:space:]]*:[[:space:]]*"[a-z_]*"' | head -n 1 | sed 's/.*"\([a-z_]*\)"$/\1/')
if [ "$id" != "$run" ] || [ -z "$status" ]; then
  log "pin-run-status: run $run: the answer did not parse -- cannot tell, the hold is kept"
  exit 1
fi
if [ "$status" = completed ]; then echo completed; else echo active; fi
EOF
  } >"$tmp" || { rm -f "$tmp"; return 1; }
  install -o root -g root -m 0700 "$tmp" "$f" || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
}

# --- the sweeper --------------------------------------------------------------
#
# The one actor that can end a hold. The contract's first draft gave this to the
# controller, and it cannot have it: the controller's only per-host shell lives
# inside drain_host() and runs AFTER a removal verdict, so a host that is
# healthy, current-template and busy is never probed at all — which is every
# host a live hold is on. A job hook cannot have it either, because
# it executes inside ci-runner@<idx>.service and stopping that unit would have
# systemd SIGTERM the agent while it is still reporting the job's result.
#
# So it is a timer on the host, and that also gets the other half for free: a
# hold ends by EXPIRING, and expiry is not an event anybody delivers.
install_pin_sweep() {
  cat >/opt/ci/job-hooks/pin-sweep.sh <<EOF
#!/usr/bin/env bash
# Installed by host-startup.sh. Runs as root on a timer. See install_pin_sweep().
set -uo pipefail

SLOT_STATE="$SLOT_STATE"
SLOT_USER_PREFIX="$SLOT_USER_PREFIX"
PIN_DIR="$PIN_DIR"

RECORD="\$PIN_DIR/host"
LOCK="\$PIN_DIR/.lock"

# Releasing a live hold whose run has completed (install_pin_run_status). Asked
# at most every PIN_DONE_EVERY seconds -- one token mint and one GET -- and
# acted on only once the run has been seen completed for PIN_DONE_GRACE: a full
# re-run started within that window takes the host again rather than finding
# its stack gone. "Seen" is this host's own clock, written by the sweep alone.
PIN_RUN_STATUS="/opt/ci/job-hooks/pin-run-status.sh"
PIN_DONE_EVERY=120
PIN_DONE_GRACE=600
CHECKED="\$PIN_DIR/.done-checked"
SEEN="\$PIN_DIR/.done-seen"

say() { logger -t ci-pin-sweep -- "\$*" 2>/dev/null || true; echo "pin sweep: \$*" >&2; }

# The same PUT as ci-pin-hold's publish, and the same failure handling: a write
# the metadata server refused is SAID, never swallowed, and never fatal. The
# record on disk is the truth this host acts on. This copy used to end in
# \`|| true\`, so a sweep that could not publish a live hold left no trace at all.
publish() { # <payload>
  curl --silent --show-error --fail --connect-timeout 3 --max-time 10 \
    -X PUT --data "\$1" -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/instance/guest-attributes/ci/pin-hold" \
    >/dev/null 2>&1 || { say "could not publish '\$1' to guest attributes"; return 1; }
}

# What the controller would read right now. Empty when it cannot be read: the
# metadata server did not answer, or the attribute -- or the whole ci/ namespace
# -- was never written. Every one of those means "not confirmed".
published() {
  curl --silent --fail --connect-timeout 3 --max-time 10 \
    -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/instance/guest-attributes/ci/pin-hold" \
    2>/dev/null
}

[ -f "\$RECORD" ] || exit 0

# Has the holding run completed? Asked BEFORE the lock, because the question is
# two calls to GitHub of up to 30s each, and ci-pin-hold gives up on the lock
# after 15 -- an anchor refused because the sweep was on the network. The answer
# is only a hint until the locked read below finds the SAME run in the record.
done_run=""; done_answer=""
pre_run=\$(sed -n 's/^run=//p' "\$RECORD" 2>/dev/null | head -n 1)
pre_expiry=\$(sed -n 's/^expiry=//p' "\$RECORD" 2>/dev/null | head -n 1)
case "\$pre_run:\$pre_expiry" in
  *[!0-9:]* | :* | *:) ;;
  *)
    now=\$(date +%s)
    last=\$(cat "\$CHECKED" 2>/dev/null) || last=0
    case "\$last" in '' | *[!0-9]*) last=0 ;; esac
    if [ "\$pre_expiry" -gt "\$now" ] && [ \$((now - last)) -ge "\$PIN_DONE_EVERY" ] && [ -x "\$PIN_RUN_STATUS" ]; then
      printf '%s' "\$now" >"\$CHECKED" 2>/dev/null || true
      done_run=\$pre_run
      done_answer=\$("\$PIN_RUN_STATUS" "\$pre_run" 2>/dev/null) || done_answer=""
    fi
    ;;
esac

# The SAME lock ci-pin-hold takes to admit a run. Without it a sweep releasing
# an expired reservation and an anchor deciding the host is free ran against
# each other, and the anchor's write landed on a record the sweep then deleted.
# A tick that cannot get the lock does nothing and returns in 30 seconds.
exec 9>>"\$LOCK" || exit 0
flock -w 10 9 || { say "another caller holds the admission lock — this tick does nothing"; exit 0; }

run=""; slot=""; expiry=""; reserve=0; boot=""
while IFS='=' read -r k v; do
  case "\$k" in
    run) run="\$v" ;; slot) slot="\$v" ;; expiry) expiry="\$v" ;;
    reserve) reserve="\$v" ;; boot) boot="\$v" ;;
  esac
done <"\$RECORD"

# Unreadable is KEPT, and the host is left alone. The opposite reading — sweep
# what you cannot parse — makes a corrupted byte into a released host, under a
# run that is still using it.
case "\$run:\$slot:\$expiry:\$reserve" in
  ?*:[0-9]*:[0-9]*:[01]) ;;
  *) say "the hold record does not parse — leaving it, and this host, alone"; exit 0 ;;
esac

now=\$(date +%s)
u="\$SLOT_USER_PREFIX\$slot"
marker="\$SLOT_STATE/\$slot/clean"

# A hold from an earlier boot is ORPHANED, not honoured. Rootless containers do
# not survive the guest, so the stack it protects is already gone: keeping it
# would pin a live host to nothing and fail the run slowly instead of at once.
# There is nothing to tear down, so this is a release and not a teardown.
if [ "\$boot" != "\$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" ]; then
  say "run \$run's hold was written before this boot — releasing it as orphaned; its containers did not survive the reboot"
  # PUBLISHED, not just logged. The instance keeps answering the same host-*
  # label across a reboot, so the controller's missing-host detector cannot see
  # that the promised stack is gone; left alone, the guest attribute goes on
  # vetoing this host's removal until the old expiry, while every job pinned to
  # it waits on a stack that no longer exists. Clearing the attribute is what
  # ends the veto, and it goes BEFORE the local record -- once that is deleted
  # nothing on this host knows which run to clear.
  publish ""
  rm -f -- "\$RECORD" "\$SEEN"
  exit 0
fi

if [ "\$expiry" -gt "\$now" ]; then
  # Live -- unless GitHub has said, this tick, that the run holding it has
  # completed, and said so for at least PIN_DONE_GRACE. The answer was taken
  # before the lock, so it counts only for the run the record still names.
  finished=0
  if [ -n "\$done_run" ] && [ "\$done_run" = "\$run" ]; then
    case "\$done_answer" in
      completed)
        seen=\$(sed -n "s/^\$run //p" "\$SEEN" 2>/dev/null | head -n 1)
        case "\$seen" in '' | *[!0-9]*) seen=\$now; printf '%s %s\n' "\$run" "\$now" >"\$SEEN" ;; esac
        # Released only on a tick that has JUST been told completed, so the
        # newest answer decides -- never a stale one a re-run has since made
        # wrong.
        [ \$((now - seen)) -ge "\$PIN_DONE_GRACE" ] && finished=1
        ;;
      active) rm -f -- "\$SEEN" ;;
      # Anything else is unknown -- the mint, the call or the parse failed.
      # Nothing changes: the hold stands, and its expiry still ends it.
    esac
  fi

  if [ "\$finished" = 0 ]; then
    # REPUBLISHED UNTIL CONFIRMED (#1393). The controller reads the
    # attribute, not this file, and the PUT that took the hold is best effort.
    # On a host that never wrote ci/ before, one lost PUT is a host the
    # controller reads as FREE (#1384), and the next job's renew -- the only
    # other writer -- may never come. So every tick reads the attribute back and
    # writes it whenever it is not the record on disk: absent, different and
    # unreadable all mean write. A confirmed value costs one local GET and no
    # write. An expired or finished hold never reaches this line; the release
    # paths below clear it instead.
    want="\$run \$expiry"
    have=\$(published) || have=""
    [ "\$have" = "\$want" ] || publish "\$want"

    # Nothing is stopped here (#1481). A RESERVED slot is kept out of service by
    # NOT being registered again: its slot loop reads this record before every
    # registration and waits while it reserves the slot. The agent that ran the
    # reserving job took that one job and exited, so between jobs there is no
    # runner to hand the run's stack to.
    exit 0
  fi
  say "run \$run completed \$((now - seen))s ago -- ending its hold on slot \$slot now, not at its expiry in \$((expiry - now))s"
  # ENDED BY EXPIRING IT, so everything below runs exactly as it does at
  # expiry. The reset this sweep calls spares a reserved slot whose hold is
  # still live -- it would keep the run's containers and image tags -- and a
  # teardown that fails leaves an EXPIRED record, which the next tick retries
  # and ci-pin-hold already refuses to hand out. Replaced by rename, as
  # ci-pin-hold writes it.
  tmp=\$(mktemp "\$PIN_DIR/.host.XXXXXX") || { say "could not rewrite the hold -- it stands until its expiry"; exit 0; }
  if sed "s/^expiry=.*/expiry=\$((now - 1))/" "\$RECORD" >"\$tmp" && chmod 0644 "\$tmp" && mv -f -- "\$tmp" "\$RECORD"; then
    expiry=\$((now - 1))
  else
    rm -f -- "\$tmp"
    say "could not rewrite the hold -- it stands until its expiry"
    exit 0
  fi
else
  # --- expired ----------------------------------------------------------------
  say "run \$run's hold on slot \$slot expired \$((now - expiry))s ago"
fi

# A hold that reserved nothing owns no stack and no slot: the slot loop's
# end-of-job reset already cleaned it, and it never left service. Releasing
# is the whole of the work.
if [ "\$reserve" != 1 ]; then
  rm -f -- "\$RECORD" "\$SEEN"
  publish ""
  say "released — the host is available to the next run"
  exit 0
fi

# Teardown, reset, release. FAIL CLOSED on each: a slot whose stack would not
# die, or whose reset did not finish, is a slot that must not take another job,
# so the record stays and the slot loop keeps the slot unregistered rather than
# offering it over an unknown state.
say "tearing run \$run's stack down on slot \$slot"

rc=0

# A JOB ON THE SLOT IS NEVER TORN DOWN UNDER. The slot loop does not register
# a slot this record reserves, but a runner registered in the instant before
# the hold was written can still have taken a job. Its agent being up means
# exactly that, and nothing here stops it (#1481): the hold stays in place and
# a later tick tears down once that one job has ended and its agent exited.
if systemctl is-active --quiet "ci-runner@\$slot.service"; then
  say "slot \$slot: its agent is running a job -- NOT tearing down; the hold stays for the next sweep"
  exit 0
fi

# The containers next. Nothing else here stops them: slot-reset.sh empties the
# home and _work, which is where the compose file was, not where the stack is.
sock="/run/\$u/docker.sock"
if [ -S "\$sock" ]; then
  # A FAILED enumeration is not an empty one. \`docker ps\` timing out or erroring
  # left ids empty with the failure dropped, so the removal was skipped, the
  # teardown was called a success, the hold was deleted and the agent came back
  # over a still-live stack -- handing the next job the previous run's daemon.
  if ! ids=\$(timeout 30 sudo -u "\$u" DOCKER_HOST="unix://\$sock" docker ps --all --quiet 2>/dev/null); then
    say "slot \$slot: could not list the run's containers — treating the teardown as failed"
    rc=1
    ids=""
  fi
  if [ -n "\$ids" ]; then
    # word-splitting \$ids is the point -- one id per argument.
    # shellcheck disable=SC2086
    timeout 120 sudo -u "\$u" DOCKER_HOST="unix://\$sock" docker rm --force --volumes \$ids >/dev/null 2>&1 \
      || { say "slot \$slot: could not remove the run's containers"; rc=1; }
  fi
else
  say "slot \$slot: no docker socket at \$sock — no container was stopped"
fi

# The record is still in place here, and deliberately: the reset reads it, sees
# an EXPIRED hold, and prunes the image tags it spared while the hold was live.
/opt/ci/job-hooks/slot-reset.sh completed "\$slot" >/dev/null 2>&1 \
  || { say "slot \$slot: the reset after the hold did not finish"; rc=1; }

# The record goes only when the slot is genuinely back. A hold left in place is
# swept again on the next tick, which is a retry; a hold removed over a slot
# that is still dirty is a slot handed back to the fleet on a clean bill of
# health nobody earned.
#
# Keeping the record makes the next tick redo a teardown that is idempotent --
# the containers are already gone -- and the slot loop keeps the slot out of
# service for exactly as long as the record stays.
if [ "\$rc" != 0 ]; then
  say "slot \$slot: teardown incomplete -- the hold stays in place for the next sweep, and the slot is not registered until it goes"
  exit 0
fi

# Removing the record is what returns the slot: its loop sees the reservation
# gone, resets the slot once more and registers it for its next job. A cordoned
# or draining host is the loop's to refuse, not this sweep's.
rm -f -- "\$RECORD" "\$SEEN"
publish ""
say "slot \$slot: torn down and reset -- the slot loop re-registers it"
exit 0
EOF
  chown root:root /opt/ci/job-hooks/pin-sweep.sh || return 1
  chmod 0755 /opt/ci/job-hooks/pin-sweep.sh || return 1

  cat >/etc/systemd/system/ci-pin-sweep.service <<'EOF'
[Unit]
Description=Expire this host's pin hold and tear the held slot's stack down

[Service]
Type=oneshot
# A oneshot with no deadline blocks its own timer forever: systemd will not
# start the next activation while this one is still running, so a single sweep
# wedged in `docker compose down` stops every later sweep on this host -- and
# the held slot it was about to release never comes back. Generous rather than
# tight, because the sweep tears a stack down and resets the slot, and killing
# that halfway is only safe BECAUSE it is: the hold record
# outlives a failed teardown, so the next sweep retries from where this one
# stopped.
TimeoutStartSec=300
ExecStart=/opt/ci/job-hooks/pin-sweep.sh
EOF

  # Every 30 seconds, which is the window between a hold expiring and the slot
  # coming back. AccuracySec pins it: systemd coalesces timers by up to a minute
  # by default, and a sweep that drifts is a slot idle and unavailable for
  # longer than anything says it should be.
  cat >/etc/systemd/system/ci-pin-sweep.timer <<'EOF'
[Unit]
Description=Sweep this host's pin hold every 30 seconds

[Timer]
OnBootSec=30
OnUnitActiveSec=30
AccuracySec=5

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload >>/var/log/ci-host.log 2>&1 || return 1
  systemctl enable --now ci-pin-sweep.timer >>/var/log/ci-host.log 2>&1 || return 1
}

# --- the slot loop (#1481) ----------------------------------------------------
#
# ONE root loop per slot, and it is the only thing that ever starts a slot's
# agent:
#
#   1. reset the slot (slot-reset.sh completed) -- every process of the slot uid
#      is killed, the home and workspace go back to the template. This is the
#      ONE end-of-job reset (#1570): there is no job-completed hook, so a job
#      costs exactly one full reset between its end and the next registration;
#   2. ask whether the slot may take work: not while the host is DRAINING
#      (ci-drain, set by the controller before it deregisters), not while it is
#      CORDONED (ci-cordon), and not while a live run's hold RESERVES this slot;
#   3. mint a just-in-time runner for it (mint_jit) and start the agent, which
#      takes ONE job and exits;
#   4. delete that runner, and go round again.
#
# What this replaces is every place that STOPPED an agent to keep it from taking
# work: the pin sweep stopping a reserved slot "once idle", the idle slot sweep
# stopping a dirty slot, the cordon stopping idle slots. Each one decided "idle"
# from outside the agent, and the agent offers no such signal, so each one could
# stop a slot in the instant after it had accepted a job (#1480 measured it).
# Here nothing is stopped: a slot that must not take work is simply NOT
# REGISTERED again, and between jobs there is no runner to stop.
#
# Two stops remain and both are safe by construction:
#   * a runner whose slot lost its clean marker while it WAITED for a job (an
#     audit withdraws the marker on purpose) is DELETED through the API, which
#     GitHub refuses with a 422 while a job is assigned -- the same refusal the
#     controller's drain relies on. Only after GitHub agreed it has no job does
#     the agent get stopped if it has not exited by itself;
#   * a slot whose reset cannot finish is never registered, and past CONDEMN_MAX
#     consecutive failures it is reported condemned (the alert keys on that
#     line). The loop keeps retrying, so a slot whose obstruction clears comes
#     back on its own.
#
# The script is assembled from THIS file's own functions (declare -f), so the
# minting code the loop runs is the code reviewed and tested here, not a copy.
install_slot_loop() {
  local f=/opt/ci/job-hooks/slot-loop.sh
  {
    printf '#!/usr/bin/env bash\n'
    printf '# Installed by host-startup.sh. Runs as root, one instance per slot. See install_slot_loop().\n'
    printf 'set -uo pipefail\n'
    printf 'PATH=%q\n' "$PATH"
    printf 'LOG_TAG=ci-slot-loop\n'
    declare -p OWNER REPO APP_ID INSTALL_ID KEY_SECRET RUNNER_GROUP HOSTNAME_SHORT \
      LABELS BACKGROUND_SLOTS JIT_DIR SLOT_STATE SLOT_USER_PREFIX PIN_DIR CURL_TIMEOUTS \
      SLOT_REPOS SLOT_LABEL_SETS UTILITY SLOT_BINDING_DIR SLOT_ROOT
    declare -f log safe_for_log md gh_token gh_token_cached gh_token_forget slot_field slot_repo slot_labels runner_group_id \
      jit_labels_json mint_jit delete_runner host_admissible
    declare -p GH_RATE_FILE
    declare -f rate_limit_note rate_limit_left
    cat <<'EOF'

idx="${1:-}"
case "$idx" in '' | *[!0-9]*) log "slot-loop: '$(safe_for_log "$idx")' is not a slot index"; exit 2 ;; esac
# The ONE repository this slot registers in, mints for and deletes from (#1635):
# ci-github-repo on a pool host, its own ci-slot-repos entry on a utility host.
SLOT_REPO=$(slot_repo "$idx")
[ -n "$SLOT_REPO" ] || { log "slot-loop: slot $idx has no repository"; exit 2; }
UNIT="ci-runner@$idx.service"
ENVFILE="$JIT_DIR/$idx.env"
u="$SLOT_USER_PREFIX$idx"
dir="$SLOT_STATE/$idx"
CONDEMN_MAX=3
# A runner that stops this soon after it started, without having taken a job,
# was refused by GitHub, not finished (#1676). See fast_exit below.
FAST_EXIT_SECS=60
fast_exits=0
# The condemn and recovery lines go out under this tag: the condemned-slot alert
# keys on ci-slot-loop, and the log shipper sends it (IDENTIFIERS).
say() { logger -t ci-slot-loop -- "$*" 2>/dev/null || true; echo "slot loop: $*" >&2; }

# The agent unit is still up: started, running a job, or on its way down.
agent_up() {
  case "$(systemctl is-active "$UNIT" 2>/dev/null)" in
    active | activating | deactivating | reloading) return 0 ;;
  esac
  return 1
}

# One instance attribute as "1", "" (absent) or "?" (could not be read). A read
# that failed is NOT "not draining": the controller sets ci-drain and THEN reads
# the runner list to deregister it, so registering on a failed read could slip a
# runner past that list on a host about to be deleted.
attr() { # <key>
  local out code
  out=$(curl "${CURL_TIMEOUTS[@]}" -sS -w '\n%{http_code}' -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/instance/attributes/$1" 2>/dev/null) || out=$'\n000'
  code=${out##*$'\n'}
  case "$code" in
    200) printf '%s' "${out%$'\n'*}" ;;
    404) printf '' ;;
    *) printf '?' ;;
  esac
}

# Does a live run's hold reserve THIS slot? A reserved hold is ended only by the
# pin sweep, which tears the run's stack down before it removes the record, so a
# record past its expiry still counts here until the sweep has done that. A hold
# from an earlier boot protects nothing (rootless containers do not survive the
# guest) and is the sweep's to clear. A record that does not parse is HELD: the
# opposite reading would hand a run's stack to the next job.
held() {
  local rec="$PIN_DIR/host" run="" slot="" expiry="" reserve=0 boot="" k v
  [ -f "$rec" ] || return 1
  while IFS='=' read -r k v; do
    case "$k" in
      run) run="$v" ;; slot) slot="$v" ;; expiry) expiry="$v" ;;
      reserve) reserve="$v" ;; boot) boot="$v" ;;
    esac
  done <"$rec" 2>/dev/null || return 0
  case "$run:$slot:$expiry:$reserve" in
    ?*:[0-9]*:[0-9]*:[01]) ;;
    *) return 0 ;;
  esac
  [ "$slot" = "$idx" ] && [ "$reserve" = 1 ] || return 1
  [ "$boot" = "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" ]
}

# Is the agent running a job? Asked of the agent UNIT's own cgroup, not of the
# process table by name: a job can leave a stray process called Runner.Worker
# behind (or start one), and a name match would read that as a job and keep a
# runner whose clean marker was withdrawn registered. Only a Runner.Worker
# inside ci-runner@<idx>'s cgroup is the agent's.
job_running() {
  local cg p c
  cg=$(systemctl show -p ControlGroup --value "$UNIT" 2>/dev/null) || return 1
  [ -n "$cg" ] && [ -d "/sys/fs/cgroup$cg" ] || return 1
  for p in $(find "/sys/fs/cgroup$cg" -name cgroup.procs -exec cat {} + 2>/dev/null); do
    c=$(cat "/proc/$p/comm" 2>/dev/null) || continue
    [ "$c" = Runner.Worker ] && return 0
  done
  return 1
}

# 1 when this host would admit a new run's hold right now, 0 when it would not
# -- the `ci-unheld` label a runner is minted with (#1600, host_admissible).
unheld_now() {
  if host_admissible "$PIN_DIR/host" "$(date +%s)" "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"; then
    printf '1'
  else
    printf '0'
  fi
}

# withdraw_idle <id> -- delete_runner for a runner that is waiting for a job,
# tried at most once a minute after a failure (#1605). Each attempt is a call
# (and, on a 401 or an expiring token, a mint -- #1674), and the two withdraw
# paths below poll every 5s: with
# GitHub degraded or answering 403, every idle slot of every host would do that
# twelve times a minute. A 422 (a job was just assigned) backs off too, harmlessly
# -- that runner is busy until the agent exits.
withdraw_idle() { # <id>
  [ "$(date +%s)" -ge "$retry_at" ] || return 1
  [ "$(rate_limit_left)" = 0 ] || return 1
  delete_runner "$1" "$SLOT_REPO" && return 0
  retry_at=$(($(date +%s) + 60))
  return 1
}

# FAST EXITS (#1676). On 2026-11-05 GitHub deprecated the runner version baked
# into the image. Every agent registered, printed "Listening for Jobs", and
# exited about 3s later; this loop minted the next runner at once, and the fleet
# spent the App installation's hourly API budget in minutes, so the outage first
# read as a rate limit. The only record of why was the agent's own
# _diag/Runner_*.log, which nothing ships.
#
# fast_exit <started epoch> -- called when the agent stopped without a job and
# was not withdrawn. Under FAST_EXIT_SECS, it says one fixed sentence (the
# runner-fast-exit alert counts it) and backs off exponentially, so a refused
# fleet stops spending the API budget. The _diag directory is the slot user's
# and a job can write it, so its text is never logged: only whether GitHub's
# deprecation phrase is in it, as a second fixed sentence.
fast_exit() { # <started epoch>
  local lived wait diag
  lived=$(($(date +%s) - $1))
  if [ "$lived" -ge "$FAST_EXIT_SECS" ]; then
    fast_exits=0
    return 0
  fi
  # The controller deregisters an idle runner when it drains or cordons the
  # host; that agent stops early too, and is not a refusal.
  gate >/dev/null && return 0
  fast_exits=$((fast_exits + 1))
  wait=$((30 << (fast_exits > 5 ? 5 : fast_exits - 1)))
  [ "$wait" -le 900 ] || wait=900
  wait=$((wait + RANDOM % 30))
  say "slot $idx: runner $id stopped ${lived}s after it started without taking a job -- registering again in ${wait}s"
  # _diag is job-writable: a regular file only (no FIFO or symlink to hang
  # on), the first MiB, five seconds at most, and never its text in the log.
  diag=$(find "$SLOT_ROOT/$idx/_diag" -maxdepth 1 -type f -name 'Runner_*.log' -newermt "@$1" -print -quit 2>/dev/null)
  if [ -n "$diag" ] && timeout 5 head -c 1048576 -- "$diag" 2>/dev/null | grep -qiE 'is deprecated|cannot receive messages'; then
    say "slot $idx: GitHub refused runner $id as a deprecated version -- the image must be rebuilt with a current runner"
  fi
  sleep "$wait"
}

# Prints why this slot must not register right now; false when it may.
gate() {
  local d c
  d=$(attr ci-drain)
  case "$d" in 1) echo "the host is draining"; return 0 ;; '?') echo "ci-drain could not be read"; return 0 ;; esac
  c=$(attr ci-cordon)
  [ "$c" = 1 ] && { echo "the host is cordoned"; return 0; }
  held && { echo "a live run's hold reserves this slot"; return 0; }
  return 1
}

# A previous instance of this loop may have died with its agent still running a
# job; never reset underneath one.
while agent_up; do sleep 5; done
rm -f -- "$ENVFILE"

need_reset=1
paused=0
while :; do
  if [ "$need_reset" = 1 ]; then
    # Bounded, so one wedged docker call cannot hold the slot out of service for
    # ever: 900s plus the 30s retry is the window recycle_decision allows a
    # missing slot before it calls the capacity lost.
    if ! timeout 900 /opt/ci/job-hooks/slot-reset.sh completed "$idx" >/dev/null 2>&1; then
      burns=""
      [ -f "$dir/burns" ] && read -r burns <"$dir/burns" 2>/dev/null
      case "$burns" in '' | *[!0-9]*) burns=0 ;; esac
      if [ "$burns" -ge "$CONDEMN_MAX" ]; then
        if [ ! -f "$dir/condemned" ]; then
          : >"$dir/condemned" 2>/dev/null || log "slot $idx: could not record that it is condemned"
          say "slot $idx: $burns consecutive failures to reach a clean state — taking it out of service rather than letting it keep winning jobs it will burn"
        fi
      else
        log "slot $idx: the reset did not finish -- not registering it; retrying in 30s"
      fi
      sleep 30
      continue
    fi
    if [ -f "$dir/condemned" ]; then
      rm -f -- "$dir/condemned"
      say "slot $idx: clean again after being condemned — putting it back into service"
    fi
    need_reset=0
  fi

  if why=$(gate); then
    log "slot $idx: not registering -- $why"
    while gate >/dev/null; do sleep 15; done
    log "slot $idx: may take work again -- resetting and registering"
    # Back through the reset: a hold that just ended had its stack torn down by
    # the pin sweep, and a fresh reset is what earns the next job a clean slot.
    need_reset=1
    continue
  fi

  # GitHub's rate limit (#1672): no call until it resets. Slept in steps of at
  # most 15s so drain and cordon are still read, and the last step carries up to
  # a minute of jitter so a fleet's slots do not all ask in the same second the
  # window reopens. Logged once per pause, not once per step.
  rl=$(rate_limit_left)
  if [ "$rl" -gt 0 ]; then
    [ "$paused" = 1 ] || log "slot $idx: not registering -- GitHub's API rate limit for this App installation; resuming in ${rl}s"
    paused=1
    if [ "$rl" -gt 15 ]; then sleep 15; else sleep $((rl + RANDOM % 60)); fi
    continue
  fi
  [ "$paused" = 1 ] && log "slot $idx: the rate-limit pause is over -- registering"
  paused=0

  rm -f -- "$ENVFILE"
  unheld=$(unheld_now)
  # In THIS shell, never $(...): the registration token mint_jit and every
  # delete_runner below share is cached in this process's memory (#1674).
  if ! mint_jit "$idx" "$ENVFILE" "$unheld" "$SLOT_REPO"; then
    sleep 30
    continue
  fi
  id=$JIT_ID
  # A utility host records which runner this slot holds, so a rebind to another
  # repository can withdraw it from the OLD one (bind_slot, #1635).
  if [ "$UTILITY" = true ]; then
    printf '%s\n' "$id" >"$SLOT_BINDING_DIR/$idx.runner.tmp" &&
      mv -f "$SLOT_BINDING_DIR/$idx.runner.tmp" "$SLOT_BINDING_DIR/$idx.runner" ||
      log "slot $idx: could not record runner $id -- a later rebind cannot withdraw it"
  fi

  # ci-drain may have been set while the runner was being minted; the
  # controller's roster read may already have missed it. Withdrawn, never run.
  if why=$(gate); then
    rm -f -- "$ENVFILE"
    delete_runner "$id" "$SLOT_REPO" || log "slot $idx: could not withdraw runner $id"
    log "slot $idx: runner $id withdrawn before it started -- $why"
    continue
  fi

  started=$(date +%s)
  if ! systemctl start "$UNIT" >/dev/null 2>&1; then
    rm -f -- "$ENVFILE"
    systemctl reset-failed "$UNIT" >/dev/null 2>&1 || true
    delete_runner "$id" "$SLOT_REPO" || true
    log "slot $idx: $UNIT did not start -- runner $id withdrawn; retrying in 30s"
    need_reset=1
    sleep 30
    continue
  fi
  log "slot $idx: registered for one job as runner $id (ci-unheld=$unheld)"

  dirty=0
  withdrawn=0
  relabel=0
  had_job=0
  retry_at=0
  while agent_up; do
    sleep 5
    [ "$had_job" = 1 ] || ! job_running || had_job=1
    if [ "$withdrawn" -gt 0 ]; then
      # GitHub agreed the runner has no job. An agent that has not noticed its
      # own deletion within about a minute is stopped -- nothing can be assigned
      # to a runner that no longer exists.
      withdrawn=$((withdrawn + 1))
      [ "$withdrawn" -lt 14 ] || systemctl stop "$UNIT" >/dev/null 2>&1 || true
      continue
    fi
    if [ ! -f "$dir/clean" ] && ! job_running; then
      dirty=$((dirty + 1))
    else
      dirty=0
    fi
    # A minute without a marker and without a job: the marker was withdrawn
    # while the agent waited. GitHub refuses the delete if a job was assigned in
    # the meantime, and then the job runs and its own hooks decide.
    if [ "$dirty" -ge 12 ] && withdraw_idle "$id"; then
      log "slot $idx: its clean marker was withdrawn while runner $id waited for a job -- runner withdrawn so the slot is reset before it takes one"
      withdrawn=1
      continue
    fi
    # THE HOST'S ANSWER CHANGED while this runner waited (#1600): a run took a
    # hold, or the last one was released. A runner still advertising
    # `ci-unheld` on a held host is where a reservation-aware anchor collides
    # with someone else's hold; one NOT advertising it on a free host is
    # capacity those anchors cannot see. Withdrawn through the same 422-guarded
    # delete as above -- a job already assigned keeps its runner, and ITS end
    # re-mints under the new answer.
    if [ "$(unheld_now)" != "$unheld" ] && ! job_running && withdraw_idle "$id"; then
      log "slot $idx: the host's pin hold changed while runner $id waited -- withdrawn to register again with ci-unheld=$((1 - unheld))"
      withdrawn=1
      relabel=1
    fi
  done
  systemctl reset-failed "$UNIT" >/dev/null 2>&1 || true
  rm -f -- "$ENVFILE"
  delete_runner "$id" "$SLOT_REPO" || true
  if [ "$had_job" = 0 ] && [ "$withdrawn" = 0 ]; then
    fast_exit "$started"
  else
    fast_exits=0
  fi
  # A runner withdrawn ONLY to change its label never had a job (GitHub refused
  # no delete), so its slot is exactly as clean as its last reset left it;
  # another full reset would add the reset's time to every hold change. A
  # withdrawn clean marker still forces one.
  if [ "$relabel" = 1 ] && [ -f "$dir/clean" ]; then
    need_reset=0
  else
    need_reset=1
  fi
done
EOF
  } >"$f.tmp" || { rm -f "$f.tmp"; return 1; }
  bash -n "$f.tmp" || { log "slot-loop.sh is not parseable -- refusing to install it"; rm -f "$f.tmp"; return 1; }
  chown root:root "$f.tmp" && chmod 0700 "$f.tmp" && mv -f "$f.tmp" "$f" || return 1

  # NOT enabled: main() starts each loop after the fence, the broker and the
  # slots are in place, so a reboot never starts a loop before this script has
  # rebuilt everything a job relies on.
  cat >/etc/systemd/system/ci-slot-loop@.service <<'EOF'
[Unit]
Description=Register CI slot %i for one job at a time
After=network-online.target ci-dockerd@%i.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/opt/ci/job-hooks/slot-loop.sh %i
Restart=always
RestartSec=15
EOF
  systemctl daemon-reload >>/var/log/ci-host.log 2>&1 || return 1
}


# --- the baked-image manifest, re-checked ------------------------------------
#
# #233 asked for two things and #250 shipped the per-reset half: at every reset
# that ends a job, a local image tag survives only if it carries a registry
# RepoDigest or its id is in $SLOT_STATE/<idx>/baked-images. What that leaves is
# the other half. The manifest is written ONCE, by load_baked_images() at boot,
# and nothing afterwards asks whether the facts it records are still facts. A
# host that runs for days between reboots is trusting a claim made at boot and
# never revisited.
#
# This is a DETECTOR, not a second enforcement path. The per-reset prune is what
# protects a job; this only asks, on a timer, whether the inputs that prune
# depends on still hold:
#
#   an id that no longer resolves   the image was deleted out from under the
#                                   store, so the manifest vouches for nothing
#                                   and the NAME it used to carry is free for a
#                                   job to take.
#   the manifest's own ownership    root:root 0644 in a root-owned directory is
#                                   the only thing stopping a slot from writing
#                                   its own ids into it, which would bless
#                                   exactly the substitution #233 is about.
#   the per-slot state directory    $SLOT_STATE and $SLOT_STATE/<idx> are the
#                                   namespace a slot must not own: owning it is
#                                   owning the `clean` marker and the manifest
#                                   both, whatever their own modes say.
#   the daemon's data root          $SLOT_STATE/<idx>/docker belongs to THIS
#                                   slot's user at 0700. Another slot's user, or
#                                   a wider mode, is one slot reading or writing
#                                   another's image store.
#
# The failure policy is the per-reset one, for the same reasons. A finding that
# means the slot can be poisoned withdraws that slot's `clean` marker, which is
# the claim it must not hold; the next job on it is refused until a reset earns
# the marker back. A daemon that is simply absent is LOGGED and nothing more —
# it already fails the next job at its first `docker` line, and taking the
# marker on top of that turns a slot with no dockerd into a slot that also fails
# every job for a reason nothing names.
#
# A slot that is mid-job has no marker to withdraw, so this needs no interlock
# with the runner: the removal is a no-op exactly when a job is running, and the
# reset that ends that job re-runs the prune and re-earns the marker.
install_baked_image_audit() {
  cat >/opt/ci/job-hooks/baked-image-audit.sh <<EOF
#!/usr/bin/env bash
# Installed by host-startup.sh. Runs as root on a timer. See install_baked_image_audit().
set -uo pipefail

SLOT_STATE="$SLOT_STATE"
SLOT_USER_PREFIX="$SLOT_USER_PREFIX"
SLOTS=$SLOTS

say() { logger -t ci-baked-audit -- "\$*" 2>/dev/null || true; echo "baked-image audit: \$*" >&2; }

# Checked once, not once per slot: it is one directory, and a finding on it is
# a finding about every slot on the host.
state_own=\$(stat -c '%U:%G:%a' -- "\$SLOT_STATE" 2>/dev/null || echo missing)
if [ "\$state_own" != "root:root:755" ]; then
  say "\$SLOT_STATE is \$state_own, not root:root:755 -- every slot's clean marker and baked-image manifest is forgeable"
fi

for idx in \$(seq 1 "\$SLOTS"); do
  u="\$SLOT_USER_PREFIX\$idx"
  dir="\$SLOT_STATE/\$idx"
  manifest="\$dir/baked-images"
  marker="\$dir/clean"
  droot="\$dir/docker"
  sock="/run/\$u/docker.sock"
  poisoned=0

  [ -d "\$dir" ] || continue

  # The state directory ITSELF, before anything inside it. A slot that owns this
  # can create, rename and replace every name below it, so a manifest reporting
  # root:root 0644 inside a slot-owned parent is telling the truth about a file
  # the slot can swap out from under the check.
  if [ "\$state_own" != "root:root:755" ]; then
    poisoned=1
  fi
  dir_own=\$(stat -c '%U:%G:%a' -- "\$dir" 2>/dev/null || echo missing)
  if [ "\$dir_own" != "root:root:755" ]; then
    say "slot \$idx: \$dir is \$dir_own, not root:root:755 -- the slot owns the namespace holding its own clean marker"
    poisoned=1
  fi

  # The daemon's data root is the one leaf in here the slot may write, and it
  # may write only its OWN. \`stat\` follows a symlink, so the link test comes
  # first or a slot-planted link to a root-owned directory reads as compliant.
  if [ -L "\$droot" ]; then
    say "slot \$idx: \$droot is a symlink -- the image store is not where this host thinks it is"
    poisoned=1
  elif [ -e "\$droot" ]; then
    # OWNER and MODE are two findings, not one, because only one of them is ours
    # to choose. install_slot creates this directory 0700 — and then dockerd
    # chmods its own data root to 0710 every time it starts (Docker 29). So an
    # assertion of the mode we installed fails on every slot of every host the
    # moment the daemon comes up, and the cost is not cosmetic: a finding
    # withdraws the clean marker, so the next job to arrive on the slot is
    # refused. Measured 2026-08-23 in IntegrateIT — all four slots on every
    # pull-request host flagged continuously, jobs failing on arrival with
    # "was not left clean" long after the reset defect they blamed was fixed.
    # A check that fires on a healthy fleet does not protect it; it drains it.
    #
    # What has to hold is the property the message actually claims: nobody but
    # the owner may read or write. The slot's group is its own and has no other
    # member, so the daemon's group-execute bit grants nobody anything. Assert
    # that, and let the daemon own the bits it insists on owning.
    droot_own=\$(stat -c '%U:%G' -- "\$droot" 2>/dev/null || echo missing)
    droot_mode=\$(stat -c '%a' -- "\$droot" 2>/dev/null || echo missing)
    if [ "\$droot_own" != "\$u:\$u" ]; then
      say "slot \$idx: \$droot is owned by \$droot_own, not \$u:\$u -- another account owns this slot's image store"
      poisoned=1
    elif [ "\$droot_mode" = missing ] || [ \$((0\$droot_mode & 066)) -ne 0 ]; then
      say "slot \$idx: \$droot is mode \$droot_mode -- another account can read or write this slot's image store"
      poisoned=1
    fi
  fi

  # A MISSING manifest is not a finding. Most pools bake no images at all, and
  # the prune reads an absent file as an empty one: with nothing baked, a
  # registry digest is the only thing that vouches for a tag, which is correct.
  if [ -L "\$manifest" ]; then
    say "slot \$idx: \$manifest is a symlink -- the prune is reading a file this host did not write"
    poisoned=1
  elif [ -f "\$manifest" ]; then
    man_own=\$(stat -c '%U:%G:%a' -- "\$manifest" 2>/dev/null || echo missing)
    if [ "\$man_own" != "root:root:644" ]; then
      say "slot \$idx: \$manifest is \$man_own, not root:root:644 -- a slot can add its own ids and bless its own images"
      poisoned=1
    fi

    if [ -S "\$sock" ]; then
      ids=\$(grep -v '^[[:space:]]*\$' -- "\$manifest" 2>/dev/null)
      if [ -n "\$ids" ]; then
        # One inspect for the whole list rather than one per id: a list with a
        # dead id still prints every live one, so the SET it returns is the
        # answer and the non-zero exit is not.
        #
        # word-splitting \$ids is the point -- one id per argument.
        # shellcheck disable=SC2086
        live=\$(timeout 60 sudo -u "\$u" DOCKER_HOST="unix://\$sock" \
                 docker image inspect --format '{{.Id}}' -- \$ids 2>/dev/null)
        while IFS= read -r id; do
          [ -n "\$id" ] || continue
          # \`grep -c ... >/dev/null\`, never \`grep -q\`: -q exits on the first
          # match, the in-process \`printf\` dies of EPIPE, and pipefail then
          # reports a pipeline that FOUND its id as one that did not.
          printf '%s\n' "\$live" | grep -cxF -- "\$id" >/dev/null && continue
          say "slot \$idx: the manifest names \$id, which the store no longer has -- it vouches for nothing, and the name it carried is free for a job to take"
          poisoned=1
        done <<< "\$ids"
      fi
    else
      say "slot \$idx: no docker socket at \$sock -- the manifest's ids were not checked"
    fi
  fi

  # The marker, and only the marker. This detects; the reset enforces. Removing
  # it is a no-op on a slot that is mid-job -- a running job already cleared it
  # -- and on an idle one it is exactly the refusal the next job needs.
  if [ "\$poisoned" = 1 ] && [ -f "\$marker" ]; then
    if rm -f -- "\$marker"; then
      say "slot \$idx: clean marker withdrawn -- the next job on this slot is refused until a reset earns it back"
    else
      say "slot \$idx: could not withdraw the clean marker -- the slot is poisoned and still claims to be clean"
    fi
  fi
done
exit 0
EOF
  chown root:root /opt/ci/job-hooks/baked-image-audit.sh || return 1
  chmod 0755 /opt/ci/job-hooks/baked-image-audit.sh || return 1

  cat >/etc/systemd/system/ci-baked-image-audit.service <<'EOF'
[Unit]
Description=Re-check each slot's baked-image manifest and the state directory holding it

[Service]
Type=oneshot
# A oneshot with no deadline blocks its own timer forever. Every call in here is
# already bounded -- the only unbounded one would be `docker image inspect`, and
# it carries its own `timeout` -- so this ceiling is the backstop rather than the
# control.
TimeoutStartSec=180
ExecStart=/opt/ci/job-hooks/baked-image-audit.sh
EOF

  # Every 15 minutes, not every 30 seconds. The per-reset prune already runs at
  # every job boundary, which is where a poisoning would actually be exploited;
  # this covers the span BETWEEN boundaries on a host that has been up for days,
  # and wants to be cheap enough that nobody turns it off. The first run waits
  # five minutes so it does not race the boot-time `docker load`, whose manifest
  # is only moved into place when the load finishes.
  cat >/etc/systemd/system/ci-baked-image-audit.timer <<'EOF'
[Unit]
Description=Re-check the baked-image manifests every 15 minutes

[Timer]
OnBootSec=300
OnUnitActiveSec=900
AccuracySec=60

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload >>/var/log/ci-host.log 2>&1 || return 1
  systemctl enable --now ci-baked-image-audit.timer >>/var/log/ci-host.log 2>&1 || return 1
}

# --- the slot-lifecycle log shipper -------------------------------------------
#
# THE GAP (#1403, measured 2026-09-29): the reset, the sweeps and the pin tools
# write their verdicts through `logger`, and NOTHING ships a host's journal to
# Cloud Logging -- no ops agent on the image, no fluent config, and the guest
# agent forwards only its own lines. The one copy that did reach it was a reset
# the startup script ran itself, because its stderr lands in
# google_metadata_script_runner. Every reset run by a job hook, by an agent
# unit's ExecStartPre or by the slot loop went to the local journal and nowhere
# else. So a slot condemned for burning jobs, or a reset that failed closed on
# every host (#1394 made that more likely, by design), could be read only with
# a shell on the VM: no metric could count it and no alert could fire on it.
#
# THE SHAPE. A oneshot on a timer, not a follower: every 30 seconds it reads the
# journal from a saved cursor, sends up to CI_LOG_SHIPPER_MAX entries in ONE
# entries:write with the instance's own token, and moves the cursor only when
# the write was accepted. That buys every property the reset needs from it:
#
#   the reset never waits on it -- `logger` returns once journald has the line,
#   and the shipper reads the journal later, in its own unit;
#
#   an outage costs latency, not lines -- a refused or timed-out write leaves
#   the cursor where it was, the next run resends the same batch, and the
#   journal is the buffer (at-least-once; insertId is the entry's boot id and
#   monotonic stamp, so Cloud Logging collapses a resend of the same entry);
#
#   order is the journal's -- one batch, in journal order, cursor after it;
#
#   it is bounded -- one batch per run, a message cut at 2000 characters, one
#   curl with a deadline, and a unit deadline behind that;
#
#   it cannot wedge on a poison entry -- a 400 is a batch Cloud Logging will
#   never accept, so it is dropped (and said locally) rather than resent forever.
#
# ONLY THESE IDENTIFIERS, AND ONLY FROM ROOT. The match set is the slot tools'
# own tags ANDed with _UID=0. `_UID` is a field journald stamps from the
# sender's socket credentials, which a client cannot forge, and every one of
# these tools runs as root (the hooks reach the reset through sudo). A job on a
# slot can run `logger -t ci-slot-reset condemned` all day; it is a different
# uid, so its lines are never read. The rest of the journal is never read
# either: this is four tags, not a syslog pipe. What a job CAN do is get text
# quoted inside a root line (a tool-cache directory name, its daemon's error, an
# argument to pin-hold), which is why the alert's metric matches whole anchored
# sentences per tag, never a phrase (ensure-alert-policies.sh).
#
# THE TEXT. The reset already passes every slot-chosen value through safe()
# before it reaches `logger`. The shipper does not trust that: jq builds the
# body, so no message can break the JSON or add a field to it; control
# characters become spaces; a message journald stored as bytes (not valid
# UTF-8) keeps only its printable ASCII.
#
# The host account already holds roles/logging.logWriter (ci-runner-identity),
# for the same reason the controller's does. Nothing here needs a new grant.
install_log_shipper() {
  mkdir -p /opt/ci || return 1
  cat >/opt/ci/log-shipper.sh <<'EOF'
#!/usr/bin/env bash
# Installed by host-startup.sh. Runs as root on a timer. See install_log_shipper().
set -uo pipefail

# The overrides exist for scripts/ci/log-shipper.behaviour.sh. The unit sets
# none of them, and only root can start this with an environment of its own.
STATE_DIR="${CI_LOG_SHIPPER_STATE:-/var/lib/ci-log-shipper}"
ENDPOINT="${CI_LOG_SHIPPER_ENDPOINT:-https://logging.googleapis.com/v2/entries:write}"
MD_BASE="${CI_LOG_SHIPPER_METADATA:-http://metadata.google.internal/computeMetadata/v1}"
JOURNALCTL="${CI_LOG_SHIPPER_JOURNALCTL:-journalctl}"
MAX="${CI_LOG_SHIPPER_MAX:-200}"
JTIMEOUT="${CI_LOG_SHIPPER_JOURNAL_TIMEOUT:-20}"
MSG_MAX=2000
LOG_ID=ci-slot-lifecycle
IDENTIFIERS=(ci-slot-reset ci-slot-loop ci-pin-hold ci-pin-sweep)
# The second class (#1480): systemd's own account of the units whose mass restart
# ~5 min after boot has no other witness. A separate log, so the lifecycle log
# the condemned-slot alert reads gains no line it did not have.
UNIT_LOG_ID=ci-host-units
# Which PID-1 lines are kept. UNITS_RE is matched against the line's UNIT field
# and its message, so "Stopping ci-runner@3.service" and "user@1001.service:
# Succeeded" both qualify; MANAGER_RE is the manager-level lines that name no
# unit but say what happened to all of them ("Reloading requested from client
# PID 812 ('systemctl')", "Received SIGTERM from PID 1 ...", a transaction that
# stops a unit because another job was queued).
UNITS_RE='google-guest-agent|user@[0-9]|user-runtime-dir@[0-9]|ci-dockerd@|ci-runner@|ci-slot-loop@|systemd-logind|dbus'
MANAGER_RE='^(Reload|Reexecut|Received SIG|Shutting down|Caught |Requested transaction|A stop job|Job [^ ]+/(start|stop|restart|reload))'

# Its own tag is not in the list above, so what it says about itself is never
# shipped back through it.
note() { logger -t ci-log-shipper -- "$*" 2>/dev/null || true; echo "log shipper: $*" >&2; }

md() {
  curl --connect-timeout 5 --max-time 10 -fsS -H 'Metadata-Flavor: Google' "$MD_BASE/$1" 2>/dev/null
}

mkdir -p "$STATE_DIR" 2>/dev/null && chmod 0700 "$STATE_DIR" 2>/dev/null ||
  { note "cannot create $STATE_DIR -- nothing shipped"; exit 0; }
cursor_file="$STATE_DIR/cursor"
batch="$STATE_DIR/batch.jsonl"

cursor=$(cat "$cursor_file" 2>/dev/null) || cursor=""
opts=(--no-pager --output=json)
if [ -n "$cursor" ]; then opts+=("--after-cursor=$cursor"); else opts+=(--boot); fi
matches=()
for id in "${IDENTIFIERS[@]}"; do matches+=("SYSLOG_IDENTIFIER=$id"); done
matches+=(_UID=0)
# `+` is journalctl's OR between match groups. Each group names a field the
# SENDER CANNOT SET (_PID, _SYSTEMD_UNIT: journald stamps them from the socket's
# credentials and the cgroup), so a job cannot forge a line into this class
# either. Deliberately NOT here: any other line of a unit (the ci-runner@ and
# ci-dockerd@ units carry job output; user@ carries the slot's user manager and
# its rootless dockerd) -- only what PID 1 says ABOUT them, filtered below.
matches+=(+ _PID=1 + _SYSTEMD_UNIT=systemd-logind.service _SYSTEMD_UNIT=dbus.service)

# --lines=+N: the OLDEST N after the cursor (systemd >= 255, which is what the
# image's Ubuntu 24.04 ships), so journalctl stops by itself and a backlog is
# shipped from its start. NOT `| head`: a systemd service starts with SIGPIPE
# ignored, so a journalctl whose reader has gone does not die of 141 -- it
# fails its write, or walks the whole backlog into the deadline, and either way
# the batch is lost every run (#1410 review). The output goes to a FILE.
errf="$STATE_DIR/journal.err"
timeout "$JTIMEOUT" "$JOURNALCTL" "${opts[@]}" "--lines=+$MAX" "${matches[@]}" >"$batch" 2>"$errf"
jrc=$?
case "$jrc" in
  0) ;;
  124)
    # Out of time with some of it read: ship what is complete. A line cut
    # mid-entry is not JSON, and the parse below skips it; the cursor then
    # stops at the last whole entry, so the cut one is read again next run.
    note "journalctl timed out after ${JTIMEOUT}s -- shipping the complete entries it wrote" ;;
  *)
    # The cursor goes ONLY when journalctl says the cursor is what it refused.
    # Any other failure keeps it: deleting it on every non-zero exit turns one
    # bad run into a restart from --boot, and a failure that repeats into a
    # shipper that silently never moves again.
    if [ -n "$cursor" ] && grep -q 'Failed to seek to cursor' "$errf" 2>/dev/null; then
      note "journalctl refused the saved cursor -- restarting from this boot"
      rm -f "$cursor_file"
    else
      note "journalctl exited $jrc -- cursor kept, retrying next run: $(head -c 300 "$errf" 2>/dev/null | tr -d '\000-\037')"
    fi
    exit 0 ;;
esac
[ -s "$batch" ] || exit 0

advance() {
  printf '%s' "$last" >"$cursor_file.tmp" && mv -f "$cursor_file.tmp" "$cursor_file"
}

# What is shipped, decided here and not trusted to the journalctl matches alone
# (the stub journal in log-shipper.behaviour.sh replays everything, and a match
# set edited later should not be the only thing between a job and the log).
# `kind` is "slot" for the slot tools' own tags, "systemd" for a PID-1 line that
# is about one of the watched units or about the manager itself, "unit" for a
# line written BY systemd-logind or dbus, and nothing for the rest.
KIND_DEFS='
  def text: if type == "string" then .
            elif type == "array" then map(select(type == "number" and . >= 32 and . < 127)) | implode
            else "" end;
  def kind:
    (.SYSLOG_IDENTIFIER // "" | text) as $id
    | (._PID // "" | tostring) as $pid
    | (._SYSTEMD_UNIT // "" | text) as $su
    | (.UNIT // "" | text) as $u
    | (.MESSAGE // "" | text) as $m
    | if ($ids | index($id)) != null then "slot"
      elif $pid == "1" then (if ((($u + " " + $m) | test($re)) or ($m | test($mgr))) then "systemd" else empty end)
      elif ($su == "systemd-logind.service" or $su == "dbus.service") then "unit"
      else empty end;'

# Line by line and tolerant: a line that is not JSON is skipped rather than
# failing the whole batch, which would otherwise be retried forever.
n=$(jq -Rn --argjson ids "$(printf '%s\n' "${IDENTIFIERS[@]}" | jq -Rc '[., inputs]')" \
  --arg re "$UNITS_RE" --arg mgr "$MANAGER_RE" "$KIND_DEFS"'
  [inputs | fromjson? | select(type == "object") | select(kind)] | length' "$batch" 2>/dev/null)
last=$(jq -Rr 'fromjson? | select(type == "object") | .__CURSOR // empty' "$batch" 2>/dev/null | tail -n 1)
[ -n "$last" ] || { note "no entry in the batch carries a cursor -- ${n:-0} entries not shipped"; exit 0; }
# A batch of lines that are all outside the allow-list (most PID-1 chatter is):
# nothing to send, and the cursor still moves past it, or the shipper would read
# the same unshipped lines forever.
if [ "${n:-0}" = 0 ]; then advance; rm -f "$batch"; exit 0; fi

project=$(md project/project-id)
iid=$(md instance/id)
zone=$(md instance/zone)
zone=${zone##*/}
host=$(md instance/name)
pool=$(md instance/attributes/ci-pool)
[ -n "$project" ] && [ -n "$iid" ] && [ -n "$zone" ] ||
  { note "metadata server unreachable -- $n entries kept for the next run"; exit 0; }

body=$(jq -cRn --arg lg "projects/$project/logs/$LOG_ID" --arg ulg "projects/$project/logs/$UNIT_LOG_ID" --arg project "$project" \
  --arg iid "$iid" --arg zone "$zone" --arg host "$host" --arg pool "$pool" \
  --argjson msgmax "$MSG_MAX" --argjson ids "$(printf '%s\n' "${IDENTIFIERS[@]}" | jq -Rc '[., inputs]')" \
  --arg re "$UNITS_RE" --arg mgr "$MANAGER_RE" "$KIND_DEFS"'
  def clean($n): text | explode | map(if . < 32 or . == 127 then 32 else . end) | implode | .[0:$n];
  def stamp: tostring | if test("^[0-9]{7,}$") then (.[0:-6] | tonumber | todate | rtrimstr("Z")) + "." + .[-6:] + "Z" else null end;
  def sev: {"0":"EMERGENCY","1":"ALERT","2":"CRITICAL","3":"ERROR","4":"WARNING","5":"NOTICE","6":"INFO","7":"DEBUG"}[(.PRIORITY // "5") | tostring] // "DEFAULT";
  def field($k; $n): if (.[$k] // "" | clean($n)) != "" then {($k): (.[$k] | clean($n))} else {} end;
  # The slot tools keep the two-field payload the alert reads. A systemd line
  # also carries the unit and the job as systemd stamped them, so a stop can be
  # tied to the job that caused it without parsing the sentence.
  def payload: if kind == "slot"
    then {identifier: (.SYSLOG_IDENTIFIER // "" | clean(40)), message: (.MESSAGE // "" | clean($msgmax))}
    else {identifier: (.SYSLOG_IDENTIFIER // "" | clean(40)), message: (.MESSAGE // "" | clean($msgmax)), source: kind}
         + field("UNIT"; 120) + field("JOB_TYPE"; 20) + field("JOB_RESULT"; 40) + field("_SYSTEMD_UNIT"; 120)
    end;
  { logName: $lg,
    resource: {type: "gce_instance", labels: {project_id: $project, instance_id: $iid, zone: $zone}},
    labels: {pool: $pool, host: $host},
    partialSuccess: true,
    entries: ([inputs | fromjson? | select(type == "object") | select(kind)] | map({
      severity: sev,
      insertId: ((._BOOT_ID // "" | clean(40)) + "-" + (.__MONOTONIC_TIMESTAMP // "" | clean(24))),
      jsonPayload: payload
    } + (if kind == "slot" then {} else {logName: $ulg} end)
      + (if (.__REALTIME_TIMESTAMP // "" | stamp) then {timestamp: (.__REALTIME_TIMESTAMP | stamp)} else {} end))) }'   "$batch" 2>/dev/null)
[ -n "$body" ] || { note "could not assemble the batch -- $n entries kept for the next run"; exit 0; }

token=$(md instance/service-accounts/default/token | jq -r '.access_token // empty' 2>/dev/null)
[ -n "$token" ] || { note "no access token -- $n entries kept for the next run"; exit 0; }

# The token travels over a pipe, never argv, where any process on the host
# could read it; the body over stdin because 200 entries can pass the kernel's
# per-argument cap.
out=$(mktemp) || out=/dev/null
http=$(printf '%s' "$body" | curl --connect-timeout 10 --max-time 30 -s -o "$out" -w '%{http_code}' -X POST \
  -K <(printf 'header = "Authorization: Bearer %s"\n' "$token") \
  -H 'Content-Type: application/json' --data-binary @- "$ENDPOINT" 2>/dev/null)
case "$http" in
  200) advance ;;
  400)
    note "entries:write -> HTTP 400, a batch it will never accept -- $n entries dropped: $(head -c 300 "$out" | tr -d '\000-\037')"
    advance ;;
  *) note "entries:write -> HTTP ${http:-none} -- $n entries kept for the next run" ;;
esac
[ "$out" = /dev/null ] || rm -f "$out"
rm -f "$batch"
exit 0
EOF
  chown root:root /opt/ci/log-shipper.sh || return 1
  chmod 0755 /opt/ci/log-shipper.sh || return 1

  cat >/etc/systemd/system/ci-log-shipper.service <<'EOF'
[Unit]
Description=Ship the slot tools' journal lines to Cloud Logging
After=network-online.target

[Service]
Type=oneshot
# A oneshot with no deadline blocks its own timer forever. Every call inside is
# already bounded (journalctl 20s, metadata 10s each, the write 30s), so this is
# the backstop rather than the control.
TimeoutStartSec=120
# Idle priority: this must never be what a job waits behind.
Nice=19
IOSchedulingClass=idle
# systemd starts a service with SIGPIPE ignored. Nothing in the shipper pipes
# into a reader that stops early any more, but a pipeline added later would
# otherwise hang or fail instead of ending the way it does in a shell.
IgnoreSIGPIPE=no
ExecStart=/opt/ci/log-shipper.sh
EOF

  cat >/etc/systemd/system/ci-log-shipper.timer <<'EOF'
[Unit]
Description=Ship the slot tools' journal lines every 30 seconds

[Timer]
OnBootSec=30
OnUnitActiveSec=30
AccuracySec=5

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload >>/var/log/ci-host.log 2>&1 || return 1
  systemctl enable --now ci-log-shipper.timer >>/var/log/ci-host.log 2>&1 || return 1
}

# --- registry credentials for job containers ----------------------------------
#
# THE FAULT (Borsh-Tablet-App, first pool run): every job declaring
# `container: <region>-docker.pkg.dev/...` failed before its first step with
#
#   Error response from daemon: error from registry: Unauthenticated request.
#   Unauthenticated requests do not have permission
#   "artifactregistry.repositories.downloadArtifacts"
#
# The runner pulls the job container with the slot's own rootless docker, and
# that daemon has no credentials at all. On the retired one-VM-per-job runners
# the pull inherited the VM's identity, so this cost nothing to nobody and was
# invisible until the identities were split.
#
# Handing docker a static token would be the wrong shape: it expires in an hour
# while a host lives for days. A credential helper is asked on every pull, so
# what it returns is as fresh as the broker.
#
# It returns the JOB identity, not the host's — the same account the rest of the
# job gets. A registry the job account cannot read is a grant to add in the
# consuming repository's Terraform, where it is reviewable, and NOT a reason to
# reach for the host account, which can read the GitHub App private key.
install_registry_credential_helper() {
  cat >/usr/local/bin/docker-credential-cijob <<'HELPER'
#!/bin/sh
# Docker credential helper — vends a JOB-identity bearer token for Google
# container registries. `get` is the only verb docker uses for pulls; `store`
# and `erase` must exit cleanly or docker treats a plain `docker login` as a
# failure.
[ "$1" = "get" ] || exit 0
host=$(cat)
: "${GCE_METADATA_HOST:=127.0.0.1:${CI_BROKER_PORT:-8081}}"
token=$(curl --fail --silent --connect-timeout 3 --max-time 10 -H 'Metadata-Flavor: Google' \
  "http://${GCE_METADATA_HOST}/computeMetadata/v1/instance/service-accounts/default/token" \
  | sed -n 's/.*"access_token"[^"]*"\([^"]*\)".*/\1/p')
# No token — say so in docker's own vocabulary and let the pull go anonymous.
#
# The exact string matters: the docker CLI treats it as "this registry has no
# stored credentials" and falls back; anything else is a hard client error. A
# hard error here would mean a pool configured with NO job service account (the
# broker is not started at all in that case) could no longer pull even a PUBLIC
# image — trading one repository's private-registry failure for every
# repository's.
#
# The private-registry case still fails, but at the registry, with the message
# that names the missing permission — which is readable, and is what led here.
[ -n "$token" ] || {
  echo "docker-credential-cijob: no token from the job credential broker at ${GCE_METADATA_HOST}" >&2
  echo "credentials not found in native keychain"
  exit 1
}
printf '{"ServerURL":"%s","Username":"oauth2accesstoken","Secret":"%s"}\n' "$host" "$token"
HELPER
  chmod 0755 /usr/local/bin/docker-credential-cijob
}

# The registry credential-helper map, written to stdout so the one caller can
# put it wherever it needs it. It goes into $SLOT_TEMPLATE/.docker/config.json
# and from there into every slot's home, because docker reads ~/.docker from the
# HOME of whoever runs the client and every slot is its own user — but the
# CONTENT is identical for every slot on the host, so there is one copy to be
# right rather than K.
#
# EVERY KEY IS AN EXACT HOST. The first version of this wrote `"*.pkg.dev"`, on
# the assumption that docker matches credHelpers by pattern. It does not: the
# lookup is an exact map lookup on the registry hostname, so the wildcard entry
# is not an error, it is simply never consulted — and the pull goes out
# anonymous and fails exactly as it did with no config at all. That cost a
# second round trip through a tag, an apply and a host replacement to find, and
# the reason it was not obvious is that the helper itself tested fine by hand.
#
# The list is therefore built rather than written: the host's own region (the
# common case — a repository pulling a builder image it publishes next to its
# runners), the four Container Registry hosts, and whatever else the module was
# given. Only Google registries appear, so docker.io and ghcr.io keep pulling
# anonymously — which a `credsStore` (which DOES apply to every registry) would
# have broken by offering them a Google access token.
write_docker_cred_helpers() {
  local hosts h first

  hosts="gcr.io us.gcr.io eu.gcr.io asia.gcr.io"
  [ -n "$HOST_REGION" ] && hosts="$hosts ${HOST_REGION}-docker.pkg.dev"
  [ -n "$REGISTRY_HOSTS" ] && hosts="$hosts $(printf '%s' "$REGISTRY_HOSTS" | tr ',' ' ')"

  printf '{\n  "credHelpers": {\n'
  first=1
  for h in $hosts; do
    [ -n "$h" ] || continue
    [ "$first" = 1 ] || printf ',\n'
    printf '    "%s": "cijob"' "$h"
    first=0
  done
  printf '\n  }\n}\n'
}

# --- container MTU ------------------------------------------------------------
#
# THE FAULT (Borsh-Tablet-App, the run after the registry fix): a Gradle build
# failed with
#
#   Plugin [id: 'org.cyclonedx.bom', version: '3.3.0'] was not found
#
# and, one step earlier, `Client network socket disconnected before secure TLS
# connection was established`. Both are the same fault, and neither of them says
# what it is. The same URL fetched fine from the host and fine from the job's own
# container on a second attempt — which is the tell, because a blocked
# destination fails every time and this one failed by size.
#
# The VM's interfaces are MTU 1460 (the GCE default) and setup_slot_netns already
# matches the veth pair to it. The BRIDGE the daemon then creates inside that
# namespace does not inherit it: dockerd defaults to 1500, so a container emits
# 1500-byte frames onto a path whose next hop takes 1460. They are dropped, and
# because the drop happens mid-handshake what the client reports is a truncated
# TLS stream — never a size error. Small responses complete, large ones do not,
# so the same build fails in a different place each run.
#
# TWO KEYS, because `mtu` is not the one that matters here. Measured on a live
# host with docker 29.7.2: with `mtu` alone the default `docker0` bridge comes up
# at 1460 and a `docker network create` bridge still comes up at 1500 — and the
# network the runner creates for a `container:` job (`github_network_*`) is
# exactly the second kind, so the setting that looks like the fix changes nothing
# a job can observe. `default-network-opts` supplies the per-driver default that
# those networks inherit. `mtu` is kept for the default bridge, which a job that
# runs `docker run` without a network still lands on.
#
# Read from the primary interface, not written as 1460: an image or estate with
# jumbo frames or a tunnel would be given the wrong number by a literal, and the
# wrong number here fails exactly as invisibly as the default did.
# ...and both of those files now live in the TEMPLATE rather than being written
# into each home directly, because the home is emptied between jobs (#110). The
# template is what a slot is built from at boot and rebuilt from on every reset,
# so anything a slot must have is here or it does not survive the first job.
seed_slot_template() {
  local mtu
  mtu=$(primary_mtu)
  [ -n "$mtu" ] || return 1

  # Rebuilt from scratch on every boot rather than updated in place. This tree
  # is on the boot disk of a host that reboots warm, so an entry left behind by
  # an OLDER version of this script would otherwise be copied into every slot's
  # home, on every reset, for the life of the host.
  rm -rf "$SLOT_TEMPLATE" || return 1
  install -d -o root -g root -m 0755 "$SLOT_TEMPLATE" || return 1

  # What `useradd -m` would have copied, so a slot's shell behaves the way the
  # image says it should. Taken from the image rather than written here — the
  # distro owns these files and a second inline copy is a second thing to keep
  # in step. ~/.bashrc and ~/.profile are two of the four plant sites #110
  # names, which is exactly why their content now comes from a root-owned tree
  # instead of from whatever the last job left.
  [ ! -d /etc/skel ] || cp -a /etc/skel/. "$SLOT_TEMPLATE/" || return 1

  install -d -o root -g root -m 0700 "$SLOT_TEMPLATE/.docker" || return 1
  write_docker_cred_helpers >"$SLOT_TEMPLATE/.docker/config.json" || return 1
  chmod 0600 "$SLOT_TEMPLATE/.docker/config.json" || return 1

  install -d -o root -g root -m 0700 "$SLOT_TEMPLATE/.config" || return 1
  install -d -o root -g root -m 0700 "$SLOT_TEMPLATE/.config/docker" || return 1
  printf '{\n  "mtu": %s,\n  "default-network-opts": {\n    "bridge": { "com.docker.network.driver.mtu": "%s" }\n  }\n}\n' \
    "$mtu" "$mtu" >"$SLOT_TEMPLATE/.config/docker/daemon.json" || return 1
  chmod 0600 "$SLOT_TEMPLATE/.config/docker/daemon.json" || return 1
}

# --- the dependency cache -----------------------------------------------------
#
# The golden image creates /opt/ci-cache, but until this layer existed nothing on
# the host ever told a package manager the directory was there. The image's own
# description promised "pre-warmed caches" while `packer/warm-cache/none.sh`
# warmed nothing and no job could have used the result anyway: npm still wrote
# ~/.npm, Go still wrote ~/go/pkg/mod, and both live in a slot HOME that is
# private per slot and destroyed with the host. So every job on every host
# re-downloaded the same dependency set, which is precisely the per-job cost this
# pool exists to delete (docs/ci-optimization-catalog.md §4.2, priority 10).
#
# THE SHAPE OF THIS, AND WHY IT IS NOT ONE SHARED DIRECTORY.
#
# The obvious design — one tree, group `ci`, group-writable, every slot pointed at
# it — is the one the image was already built for, and it is not defensible. Every
# directory below is a place its own tool treats as ALREADY-VERIFIED input:
# `npx` executes straight out of the npm cache, Maven skips checksum verification
# for an artifact already in the local repository, pip does not re-hash a cached
# wheel, NuGet verifies signatures on restore from the feed and not on a package
# already extracted. So a writable shared tree is not a cache — it is a channel by
# which one slot hands another slot code to run, as that slot's user, with that
# slot's token. pnpm and uv make it worse rather than better: they HARDLINK from
# the store into the workspace, so the two slots hold the same inode and a check
# one slot performs can be invalidated by the other after it passed.
#
# That channel would cross the boundary the rest of this script exists to build —
# separate uid, separate netns, separate container daemon per slot — and would
# route around all of it. "One pool serves one repository" does not rescue it: a
# fork's pull-request job and a main-branch deploy job holding the release
# credential are the same repository and run CONCURRENTLY on one host.
#
# So the tree is split in two:
#
#   * $CACHE_MASTER (/opt/ci-cache) is the shared, root-owned, READ-ONLY master.
#     It is what the image warms and what a future snapshot layer hydrates. No
#     slot can write anywhere in it.
#   * $CACHE_SLOTS/<idx> is one writable cache per slot, COPIED from the master
#     and owned outright by that slot.
#
# A real copy, and not the hardlink copy (`cp -al`) that this obviously wants to
# be. Hardlink seeding gets the security property for free — a shared root-owned
# 0444 inode cannot be written by a slot that owns only the directory entry — and
# it costs directory entries instead of bytes, so it was the first design here.
# It does not work, for a reason worth writing down so nobody re-derives it:
#
#   `fs.protected_hardlinks=1` is the Ubuntu default, and it forbids an
#   unprivileged process from creating a hardlink to a file it does not own
#   unless it has BOTH read and write access to it. pnpm and uv exist to hardlink
#   content out of their store into the workspace. A root-owned 0444 seeded file
#   is readable and not writable, so every one of those links fails with EPERM —
#   the tools are locked out of precisely the content the seeding exists to give
#   them. Turning the sysctl off to make it work would remove a protection this
#   multi-tenant host wants more than it wants the disk saving.
#
# So each slot gets its own bytes. Every tool then sees exactly what it sees on an
# ordinary single-user machine — its own cache, owned by the user running it, with
# no permission special case anywhere — which is also why this needs no per-tool
# verification of what tolerates a foreign-owned entry. The price is disk: K slots
# hold K copies, and the master is now warmed from a snapshot rather than only by
# what the image baked, so `boot_disk_size_gb` has to carry K+1 of them.
CACHE_MASTER="/opt/ci-cache"
CACHE_SLOTS="/var/lib/ci-cache"

# THE ACTIONS TOOL CACHE, which is a different tree from the dependency cache
# above and shares none of its plumbing.
#
# `actions/setup-node` (and every other setup-* action) resolves its runtime out
# of the directory the runner reports as its tool cache, and the runner's default
# for that is `<work>/_tool` — inside the slot's own `_work`. Two things are wrong
# with that location, and they compound:
#
#   * it is per-slot, so K slots on one host hold K copies of the same runtime;
#   * it is inside the tree slot-reset.sh empties between jobs, so the copy does
#     not survive to the next job on the same slot.
#
# So the download is repaid PER SLOT PER JOB and amortised nowhere. Measured on
# a consumer repository's 11-job run, 2026-09-19: 215s of 637s of job wall time —
# 34% — was `Set up Node.js`, ~21s of it `Acquiring 24.21.0 - x64 from
# https://github.com/...`. A `main-health` job wrapping a 10s type-check spent 36s
# on setup, and that job's latency is the merge lane's throughput ceiling.
#
# $TOOL_CACHE_MASTER holds ONE root-owned, read-only ARCHIVE per baked runtime
# plus a SHA256SUMS and a MANIFEST, all written by the image build. It is NOT
# under $CACHE_MASTER, and the separation is the same one /opt/ci-images rests on:
# what is here is extracted and then EXECUTED by every slot on the host, so a job
# able to write it would be running its own `node` in every other slot — whereas
# $CACHE_MASTER is content a consumer's warm script wrote, which is why that tree
# is scanned for hostility and this one only has to be root-owned and verified.
#
# Each slot's copy lands at $CACHE_SLOTS/<idx>/$TOOL_CACHE_NAME, which is outside
# every slot's `_work` and therefore outside everything the sweep empties. That is
# the whole defect being fixed: the bytes now survive the job that fetched them.
TOOL_CACHE_MASTER="/opt/ci-tool-cache"
TOOL_CACHE_NAME="tools"

# Where a downloaded snapshot is unpacked and inspected before any of it is
# allowed into the master. Under /opt and NOT under $CACHE_MASTER: the master is
# scanned as a whole, and a staging tree inside it would be scanned along with
# it — so a snapshot that failed inspection would still have made the master
# hostile, and the boot would refuse to seed from a cache that was fine until the
# rejected content was unpacked into it.
CACHE_STAGE="/opt/.ci-cache-incoming"

# One subdirectory per tool, named for the tool rather than for the language, so
# a tree lifted off a host is self-describing.
#
# `git-seed` is input to install_git_seed, never a slot's cache: it carries the
# default branch's FULL history as one pack (#1859, redesigned after #1876).
CACHE_DIRS=(npm yarn pnpm-store go-mod pip uv m2 nuget composer action-archives git-seed terraform-plugins)

# How far a snapshot is allowed to expand, and why it has a floor.
#
# Eight times the compressed size is the ratio, and the ratio is not arbitrary:
# the archive, the tree it unpacks to and the tree already in the master all sit
# on this disk at once, and a dependency cache compresses about threefold.
#
# But tar's default blocking factor is 20 512-byte records, so no archive is
# shorter than 10240 bytes however little it holds, and the twelve directories
# above already cost 6144 bytes of headers before one file goes in. Scaled all
# the way down, the bound lands BELOW what a valid, nearly-empty archive weighs:
# a tree that gzips to 400 bytes gets a 3200-byte bound and `head` cuts the stream
# mid-archive. What happens next is worse than a wrong refusal. Measured on GNU
# tar 1.35: cut the stream at a member boundary and the rest of tar's 10240-byte
# record reads as zeros, two zero blocks are how an archive says it ended, and tar
# extracts the PREFIX and exits 0 — no warning, no non-zero status. A nine-
# directory tree cut at 2256 bytes yields four of the nine and a clean exit. So a
# too-small bound does not reliably refuse the snapshot; it silently hydrates part
# of one and reports success. The floor keeps the ratio governing everything that
# matters — a real snapshot is tens of megabytes — while no archive is ever cut
# for being short. 64 KiB is six times tar's minimum and far below any tree with a
# dependency in it.
#
# The floor is not the whole answer, only the part that keeps small archives out
# of the truncating case at all. Because tar's status cannot be trusted to report
# a cut, the unpack below is preceded by a COUNT: see hydrate_shared_cache_bounded.
#
# The publisher applies the identical bound (`scripts/ci/publish-cache-snapshot.sh`)
# so that what it accepts and what a host accepts are the same set. The two
# copies must not drift, and the self-test asserts both.
CACHE_EXPAND_FLOOR_BYTES=65536
cache_expand_bound() { # <compressed bytes>
  local bound=$(($1 * 8))
  [ "$bound" -ge "$CACHE_EXPAND_FLOOR_BYTES" ] || bound=$CACHE_EXPAND_FLOOR_BYTES
  printf '%s' "$bound"
}

# THE RULE THIS WHOLE SECTION IS BUILT ON: root never operates on a path inside a
# directory an untrusted uid controls.
#
# That is the accurate form of a rule which is usually stated wrongly, including
# in an earlier revision of this file. The folklore version — "`chown -R` follows
# symlinks, so add -h" — is backwards on both halves. GNU chown walks with
# FTS_PHYSICAL as soon as -R is given (coreutils src/chown.c), so the RECURSIVE
# form has never dereferenced and -h adds nothing to it. The form that DOES
# dereference is the plain, non-recursive one: `chown u:g some/path` where
# `some/path` is a symlink re-owns the referent. So the dangerous call is the
# innocuous-looking single chown, not the scary-looking recursive one — and no
# flag makes it safe if the attacker can swap the name out from under it between
# the check and the call.
#
# The structural fix is therefore ownership of the NAMESPACE, not flags on the
# call. Every directory in which this script creates, renames or chowns an entry
# is root-owned; a slot user owns only the leaves it needs to write:
#
#   $CACHE_MASTER (/opt/ci-cache)   root, read-only, shared, never slot-writable
#   $CACHE_SLOTS  (/var/lib/ci-cache)        root 0755 — traversal only
#   $CACHE_SLOTS/<idx>                       root 0755 — root's work area
#   $CACHE_SLOTS/<idx>/<tool>                slot 0700 — the writable cache
#
# A slot can do anything it likes inside its own <tool> directories and cannot
# create, delete or replace a name in the directory above them. Every root
# operation below therefore happens in a namespace no slot can race.

# Refuse the master outright if it holds anything a root-run recursive walk, or a
# later `cp -a`, must not propagate. This is not defensive decoration: the script
# is the instance's startup-script, it runs on EVERY boot over a /opt/ci-cache
# that lives on the boot disk and survives a reset, and images before v5.12.0 ship
# that tree group-writable — so its contents are, historically, attacker-writable
# input.
#
# Deliberately NOT -xdev. Skipping other filesystems would let a bind mount under
# the cache hide entries from the scan while `chown -R`/`chmod -R` below still
# descend into it and re-own it. chmod has no --one-file-system at all, so the
# scan and the walk cannot be given matching scopes; scanning everything the walk
# will touch is the half that can actually be made true.
#
# Takes the tree to scan, defaulting to the master. It is called on TWO trees and
# that is the point of the argument: once on a freshly unpacked snapshot, before
# a byte of it reaches the master, and once on the master itself at lock time. The
# second is not redundant — the master also carries whatever the image baked and
# whatever survived the last boot, and the tree a snapshot lands in is exactly the
# tree this refuses to distribute.
#
# In `strict` mode each walk is also bounded by whatever is left of the hydrate's
# deadline, and running out is a refusal. A scan is three full tree walks, and a
# snapshot of many millions of tiny files passes both the compressed-size and the
# unpacked-size bounds while costing minutes of `getcap -r` — the delay the whole
# budget exists to prevent, reached by going around it rather than through it. The
# master's own scan is not bounded: it is the tree this host already has, and
# refusing it for being slow would cost every slot its cache for no gain.
cache_scan() { # <seconds-or-0> <cmd...>
  local limit="$1"; shift
  if [ "$limit" -gt 0 ]; then timeout "$limit" "$@"; else "$@"; fi
}

cache_master_is_hostile() { # [<tree>] [strict]
  local bad ino root="${1:-$CACHE_MASTER}" limit=0
  if [ "${2:-}" = "strict" ]; then
    limit=$(( ${CACHE_DEADLINE:-0} - $(date +%s) ))
    [ "$limit" -gt 0 ] || limit=1
  fi
  # Symlinks and setuid/setgid bits are the obvious two. The rest are here
  # because `chmod -R go+rX` WIDENS permissions and `cp -a` preserves: an
  # unreadable /etc/shadow does not stay unreadable if something links it in
  # here, and device, fifo and socket nodes have no business in a dependency
  # cache. The hardlink case is NOT in this predicate — see the pass below.
  # `-printf '%y %M %p'` and not `-print`, because the refusal has to say WHICH
  # of those predicates matched. Six predicates share one message, and the one
  # that actually fired here was `-perm /6000` on the tree ROOT — an image that
  # shipped /opt/ci-cache as `drwxrwsr-x runner:ci` rather than root-owned 0755.
  # `refusing /opt/ci-cache: it holds a link, node or setuid entry
  # (/opt/ci-cache)` names the path twice and the cause not at all, so the whole
  # pool ran cold while the log said something that read like a content problem.
  # The type letter and the mode string cost nothing and answer it outright:
  # `d drwxrwsr-x /opt/ci-cache`.
  #
  # GNU find, which is what the image ships and what packer's copy of this scan
  # already assumes; this script runs on the Linux pool only.
  bad=$(cache_scan "$limit" find "$root" \
    \( -type l -o -type b -o -type c -o -type p -o -type s -o -perm /6000 \) \
    -printf '%y %M %p\n' -quit 2>/dev/null) || {
    log "refusing $root: it could not be scanned inside the remaining budget"
    return 0
  }
  if [ -n "$bad" ]; then
    log "refusing $root: it holds a link, node or setuid entry ($(safe_for_log "$bad"))"
    return 0
  fi
  # HARDLINKS, COUNTED RATHER THAN FORBIDDEN.
  #
  # The danger is a hardlink whose OTHER name is outside the tree: `chmod -R
  # go+rX` widens the inode in place, so linking in something unreadable
  # publishes it. A link count above one is not that danger, though, and the
  # old `-links +1` predicate could not tell the two apart. A content-addressed
  # store that hardlinks internally — pnpm's does exactly this — and any warm
  # script that populated the master with `cp -al` both tripped it, and the
  # refusal is silent in job output: the pool just runs cold, which nobody
  # watches per job. Over-blocking a security check into permanent uselessness
  # is a worse outcome than the check not existing.
  #
  # The exact question is answerable and cheap. Count how many of an inode's
  # names live inside the tree and compare with its link count: equal means
  # every name is in here and `chmod` reaches all of them, fewer means at least
  # one name is somewhere this tree does not own. Measured on a live host, a
  # full walk of 61k files costs 0.2s, so this is not worth an early exit.
  #
  # The counting pass prints NO paths — only two integers per name — because a
  # path may contain a newline and would split one record into two, corrupting
  # the counts. The offending path is looked up afterwards, by inode, and only
  # on the refusal path.
  ino=$(cache_scan "$limit" find "$root" -type f -links +1 -printf '%n %i\n' 2>/dev/null \
    | awk '{ n[$2] = $1; c[$2]++ } END { for (i in c) if (c[i] < n[i]) { print i; exit } }') || {
    log "refusing $root: it could not be scanned for hardlinks inside the remaining budget"
    return 0
  }
  if [ -n "$ino" ]; then
    bad=$(cache_scan "$limit" find "$root" -inum "$ino" -printf '%y %M %p\n' -quit 2>/dev/null) \
      || bad="inode $ino"
    log "refusing $root: it holds a hardlink to a file outside the tree ($(safe_for_log "$bad"))"
    return 0
  fi
  # File capabilities are invisible to -perm, and `cp -a` copies xattrs, so a
  # cap_setuid binary in the master would land in every slot's cache with its
  # capability intact. getcap is in libcap2-bin and present on the image; if it
  # ever is not, that is a gap to see in the log rather than to skip silently.
  if command -v getcap >/dev/null 2>&1; then
    # No pipe into head: this script runs under `set -o pipefail`, and head
    # closing the pipe early can SIGPIPE getcap.
    bad=$(cache_scan "$limit" getcap -r "$root" 2>/dev/null) || {
      log "refusing $root: it could not be scanned for file capabilities inside the remaining budget"
      return 0
    }
    if [ -n "$bad" ]; then
      log "refusing $root: it holds a file capability ($(safe_for_log "$bad"))"
      return 0
    fi
  elif [ "${2:-}" = "strict" ]; then
    # For the baked master a missing getcap is a gap worth seeing in the log: that
    # tree was produced by a reviewed image build, so the scan is a second opinion.
    # For a snapshot it is the ONLY opinion — nothing reviewed stands in front of
    # it — and a check that can be skipped rather than failed is not a bound. So
    # the caller that hands this untrusted content says `strict`, and an
    # unscannable tree is a refused tree.
    log "refusing $root: getcap is not installed, so it cannot be scanned for file capabilities"
    return 0
  else
    log "getcap not installed — $root not scanned for file capabilities"
  fi
  # A dependency cache holds content addressed by hash, never credentials. If a
  # consumer's warm script left one behind, `chmod -R go+rX` would publish it to
  # every uid on the host and `cp -a` would then hand a copy to every slot. Refuse
  # rather than distribute it.
  #
  # BOUNDED TO THE TOP OF THE TREE, and the bound is what lets the name list be
  # honest. Unbounded, this pass reads inside extracted package payloads, where
  # a `.npmrc` or a `.pem` is a dependency's own test fixture rather than a leak
  # — Yarn Classic extracts tarballs into its cache, so one package shipping one
  # such file takes every host on every pool cold, and the symptom is a slow
  # pool that nobody watches per job. A check that fires on correct content gets
  # deleted, and then the real leak has nothing standing in front of it.
  #
  # Depth matches the threat. What this defends against is a warm script that
  # dropped a credential where it works from: the cache root or a tool's own
  # directory. That is depth 1 to 3. Nothing at that depth is package payload —
  # measured on a live host, the whole tree above depth 3 is twelve entries and
  # every one of them is a tool directory — so at this depth a match is a leak
  # and refusing the whole master is the proportionate answer. Deeper than that,
  # a match is somebody else's fixture and refusing the master is not.
  bad=$(cache_scan "$limit" find "$root" -maxdepth 3 -type f \( \
      -name '.npmrc' -o -name '.yarnrc' -o -name '.yarnrc.yml' -o -name '.netrc' \
      -o -name '.pypirc' -o -name '.git-credentials' -o -name 'auth.json' \
      -o -name 'settings.xml' -o -iname 'nuget.config' -o -name 'credentials' \
      -o -name '.dockercfg' -o -name '.pgpass' -o -name 'pip.conf' -o -name '.env' \
      -o -name 'gradle.properties' -o -name 'application_default_credentials.json' \
      -o -name 'id_rsa' -o -name 'id_dsa' -o -name 'id_ecdsa' -o -name 'id_ed25519' \
      -o -name '*.pem' \
    \) -print -quit 2>/dev/null) || {
    log "refusing $root: it could not be scanned for credential files inside the remaining budget"
    return 0
  }
  if [ -n "$bad" ]; then
    log "refusing $root: it holds what looks like a credential file ($(safe_for_log "$bad"))"
    return 0
  fi
  return 1
}

# --- the snapshot the image did not bake ----------------------------------------
#
# The baked master is as old as the image. A pool that scales out under load —
# which is the only time it scales out — hands every new host a cache from
# whenever the image was cut, and the queue that caused the scale-out is served
# by the coldest hosts in the fleet. The snapshot closes that gap: a small,
# regularly published tarball of the same tree, unpacked over the baked one at
# boot.
#
# FOUR PROPERTIES, AND EACH IS LOAD-BEARING.
#
# 1. READ ONLY, ALWAYS. This host never writes to the bucket, and its service
#    account is granted `roles/storage.objectViewer` conditioned on this pool's
#    prefix — no create, no delete, no other pool. A host executes job code, so a
#    host that could publish would let whatever one job left in a cache become
#    the starting cache of every later host in the pool: the cross-slot channel
#    the per-slot copy closes, re-opened across hosts and across time. The
#    publisher is a separate identity that never runs pull-request code.
#
# 2. BOUNDED, THEN ABANDONED. Everything here runs against one deadline. A slow
#    or missing snapshot costs the FIRST job on this host a cold cache; a host
#    that waits on it costs the pool a host, and the pool answers a missing host
#    by queueing jobs. So the budget is small and every failure returns.
#
# 3. AGED OUT HERE TOO. The bucket deletes snapshots at its own age bound, and
#    this refuses one older than its own limit. Two bounds because they fail
#    differently: the bucket's holds if this script is broken, this one holds if
#    the lifecycle rule is edited away in the console — and lifecycle deletion is
#    asynchronous, so the bucket's bound alone is soft by up to a day.
#
# 4. INSPECTED BEFORE IT IS TRUSTED. What arrives is untrusted build input that
#    did not pass through the image build's gate, so it passes through the same
#    scan at boot, in a staging tree, before anything reaches the master. The
#    scan is cache_master_is_hostile() and this is the reason it takes an
#    argument.

# Fetch one object from this pool's prefix. Storage JSON API rather than
# `gcloud storage`: it is one curl against a documented URL with the instance's
# own token, with no dependency on which gcloud is on the image and no config
# directory to leave behind.
cache_fetch() { # <object-suffix> <dest> <seconds> [<query>] [<max-bytes>]
  # Only `/` needs encoding. Every name reaching here is either this script's own
  # literal or has been matched against a whitelist that permits nothing else
  # outside [A-Za-z0-9._-], which is why a general percent-encoder is not needed
  # and its absence is not a gap.
  local enc
  enc=$(printf '%s%s' "$CACHE_PREFIX" "$1" | sed 's|/|%2F|g')
  [ "$3" -gt 0 ] || return 1
  # THE TOKEN IS NOT AN ARGUMENT, AND THAT IS A SECURITY PROPERTY, NOT A STYLE.
  # `-H "Authorization: Bearer $CACHE_TOKEN"` would put the instance's own
  # cloud-platform token in this process's argv, and /proc/<pid>/cmdline is
  # world-readable: a job step running as a slot user reads it with `cat`. That
  # token is the HOST identity — it impersonates the job account and reads the
  # GitHub App key out of Secret Manager — and the per-uid REJECT to the metadata
  # server exists precisely so job code cannot obtain it. Handing it over in argv
  # would route around that rule. Startup and the slot agents are not ordered
  # against each other, so on a reboot of a warm host this runs while jobs run.
  #
  # So it goes over a pipe: curl reads its config from a file descriptor, and
  # /proc/<pid>/fd of a root process is root-only. `printf` is a shell builtin, so
  # the subshell never execs anything that could carry the token in ITS argv
  # either. No temp file, so nothing to leave behind or to race.
  #
  # --max-filesize bounds the response before it lands on disk. Without it the
  # only bound on a response is the deadline, and /opt is what fills.
  #
  # `Accept-Encoding: gzip` is not an optimisation. An object stored with
  # `Content-Encoding: gzip` is decompressively transcoded by the service unless
  # the client says it accepts gzip, and a transcoded response arrives chunked
  # with no Content-Length — which is the one case --max-filesize cannot bound in
  # advance. Asking for gzip means the bytes arrive exactly as stored, so the
  # size the metadata reported is the size that lands.
  curl --connect-timeout 5 --max-time "$3" -fsS \
    --max-filesize "${5:-65536}" \
    -K <(printf 'header = "Authorization: Bearer %s"\nheader = "Accept-Encoding: gzip"\n' "$CACHE_TOKEN") \
    -o "$2" \
    "https://storage.googleapis.com/storage/v1/b/$CACHE_BUCKET/o/$enc${4:-?alt=media}" \
    2>/dev/null
}

# The token outlives no more of this script than it has to. hydrate_shared_cache
# has a dozen early returns and each one would need its own `unset`, so the
# clearing happens here, once, on every path out — including the ones a later
# edit adds.
# WHY THE VERDICT IS PUBLISHED HERE AND NOT AT THE RETURN THAT DECIDED IT.
#
# The body has a dozen early returns, and the layer fails open, so all but one
# of them log a line and return 0. That is the whole diagnostic problem: from
# outside, a pool whose snapshot expired, a pool whose bucket was never
# configured and a pool whose every host times out on the download are the same
# observable — jobs that are slower than they were, and nothing red anywhere.
#
# So each return states its verdict in a variable and this wrapper publishes it,
# once, on every path out — including the ones a later edit adds. The same
# argument as the `unset` below, for the same reason: a rule that has to be
# repeated at every return is a rule that will be missed at the next one.
hydrate_shared_cache() {
  local rc=0
  CACHE_VERDICT=""
  CACHE_STARTED=$(date +%s)
  hydrate_shared_cache_bounded || rc=$?
  install_git_seed
  install_action_archives
  publish_cache_telemetry
  unset CACHE_TOKEN CACHE_DEADLINE CACHE_VERDICT CACHE_STARTED \
        CACHE_SNAP_AGE_HOURS CACHE_SNAP_BYTES CACHE_DIRS_MOVED GIT_SEED_VERDICT \
        ACTION_ARCHIVES_VERDICT
  return "$rc"
}

# THE GIT OBJECT SEED (#1859, redesigned after #1876): a snapshot's `git-seed/`
# becomes a read-only bare repository every slot borrows objects from through
# GIT_ALTERNATE_OBJECT_DIRECTORIES, so actions/checkout fetches only the commits
# made since the seed instead of the whole tree from github.com. The snapshot
# arrives over Private Google Access, so the seed never crosses the internet
# egress path.
#
# NEVER A SHALLOW STORE. A borrowing repository never reads an alternate's
# `shallow` file: the first seed was one commit deep, and every depth-1 fetch of
# a commit two or more past it died in the connectivity check walking the seed
# commit's missing parents ("Failed to traverse parents of commit <seed>",
# #1876). So the seed carries the default branch's WHOLE history, and the host
# proves it: the walk from the seed ref must reach every object with no
# `shallow` file present, and git_seed_env refuses to lend a store that has one.
#
# NOTHING SHIPPED IS TRUSTED: git does NOT re-hash an object it reads from an
# alternate, so only the pack's BYTES cross over. The repository is built here
# from an empty template and `index-pack` regenerates the index by hashing every
# object itself.
#
# FAILS CLOSED TOWARD CORRECTNESS: a seed may only fail to save bytes, never fail
# a checkout. Missing, stale, shallow, corrupt or too slow to verify — the
# repository is removed, one line is logged, `ci_cache_git_seed` carries the
# reason, and slots fetch exactly as they did without it. The master copy is
# deleted whatever happened, before lock_shared_cache seals the master;
# seed_slot_cache never copies it.
GIT_SEED_NAME="git-seed"
GIT_SEED_DIR="/opt/ci-git-seed"
GIT_SEED_OK=""
# Older than this the seed saves little, and the snapshot's own age bound should
# have refused it already; refused rather than lent.
GIT_SEED_MAX_AGE_SECONDS=$((14 * 86400))
# index-pack and the history walk each get this long. A host that cannot finish
# them boots without the seed rather than holding registration open.
GIT_SEED_STEP_TIMEOUT=180
install_git_seed() {
  local src="$CACHE_MASTER/$GIT_SEED_NAME" sha
  GIT_SEED_OK=""
  # A previous boot's seed is not carried over: what vouched for it is gone.
  rm -rf "$GIT_SEED_DIR"
  if [ ! -e "$src" ] && [ ! -L "$src" ]; then
    GIT_SEED_VERDICT="absent"
    return 0
  fi
  if [ -d "$src" ] && [ ! -L "$src" ] && [ -z "$(ls -A "$src" 2>/dev/null)" ]; then
    # The publisher ships the directory empty when it was not asked for a seed.
    GIT_SEED_VERDICT="absent"
  elif sha=$(git_seed_build "$src"); then
    GIT_SEED_OK=1
    GIT_SEED_VERDICT="installed"
    log "git seed installed at $GIT_SEED_DIR (main at $sha, full history) — slots borrow its objects"
  else
    GIT_SEED_VERDICT="${sha:-refused}"
    rm -rf "$GIT_SEED_DIR"
    log "git seed refused ($GIT_SEED_VERDICT) — slots fetch without it"
  fi
  rm -rf "$src"
  return 0
}

# On success prints the seed commit; on refusal prints the reason. Either way
# the caller has one word for its log line and the verdict series.
git_seed_build() { # <src>
  local src="$1" sha n f ct now
  # Exactly two entries, both regular files, by name. find counts a symlink, a
  # dotfile and a directory alike, so anything extra makes the count wrong.
  if [ ! -d "$src" ] || [ -L "$src" ]; then printf 'not-a-directory'; return 1; fi
  n=$(find "$src" -mindepth 1 -maxdepth 1 | wc -l)
  if [ "$n" -ne 2 ]; then printf 'wrong-entries'; return 1; fi
  for f in seed.ref seed.pack; do
    if [ ! -f "$src/$f" ] || [ -L "$src/$f" ]; then printf 'wrong-entries'; return 1; fi
  done
  sha=$(head -c 41 "$src/seed.ref" | tr -d '\n')
  if [ "$(wc -c <"$src/seed.ref")" -gt 41 ] || [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    printf 'bad-ref'; return 1
  fi
  if ! git init -q --bare --template= "$GIT_SEED_DIR" >/dev/null 2>&1; then
    printf 'init-failed'; return 1
  fi
  # The index is REGENERATED: index-pack hashes every object from its content.
  if ! timeout -k 10 "$GIT_SEED_STEP_TIMEOUT" git -C "$GIT_SEED_DIR" index-pack --stdin \
       <"$src/seed.pack" >/dev/null 2>&1; then
    printf 'bad-pack'; return 1
  fi
  if ! git -C "$GIT_SEED_DIR" update-ref refs/heads/main "$sha" >/dev/null 2>&1; then
    printf 'ref-not-in-pack'; return 1
  fi
  # No `shallow` file can exist in a repository built from an empty template;
  # checked anyway, because the walk below proves nothing in a shallow one.
  if [ -e "$GIT_SEED_DIR/shallow" ]; then printf 'shallow'; return 1; fi
  # The WHOLE history, every tree and blob, through the recomputed ids. A
  # one-commit (shallow) pack fails here on its first missing parent — the same
  # walk a borrower's connectivity check would have died on.
  if ! timeout -k 10 "$GIT_SEED_STEP_TIMEOUT" git -C "$GIT_SEED_DIR" rev-list --objects "$sha" \
       >/dev/null 2>&1; then
    printf 'incomplete-history'; return 1
  fi
  ct=$(git -C "$GIT_SEED_DIR" log -1 --format=%ct "$sha" 2>/dev/null)
  now=$(date +%s)
  if [[ ! "$ct" =~ ^[0-9]+$ ]] || [ $((now - ct)) -gt "$GIT_SEED_MAX_AGE_SECONDS" ]; then
    printf 'stale'; return 1
  fi
  if ! chown -Rh root:root "$GIT_SEED_DIR" || ! chmod -R go-w,go+rX "$GIT_SEED_DIR"; then
    printf 'seal-failed'; return 1
  fi
  # Slots run as ci-sN and the seed is root's. System-wide and not GIT_CONFIG_*:
  # the merge lane passes its auth header through those variables.
  if ! git config --system --replace-all safe.directory "$GIT_SEED_DIR" "^$GIT_SEED_DIR\$"; then
    printf 'config-failed'; return 1
  fi
  printf '%s' "$sha"
}

# The slot unit's line, only for a seed this boot built and verified, and never
# for a store that has a `shallow` file, whoever put it there.
git_seed_env() {
  [ -n "${GIT_SEED_OK:-}" ] || return 0
  [ -d "$GIT_SEED_DIR/objects/pack" ] && [ ! -e "$GIT_SEED_DIR/shallow" ] || return 0
  printf 'Environment=GIT_ALTERNATE_OBJECT_DIRECTORIES=%s/objects\n' "$GIT_SEED_DIR"
}

# THE ACTION ARCHIVE CACHE (#1859): a snapshot's `action-archives/` holds pinned
# action tarballs in the runner's own layout, <owner>_<repo>/<sha>.tar.gz (runner
# ActionManager.cs, ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE). The runner File.Copy's a
# hit instead of downloading it and verifies nothing, so the trust is the same as
# the pnpm store this snapshot already ships, which jobs also execute.
#
# Executed content is never in the writable cache: the tree moves to a root-owned
# directory, files 0444, deleted from the master before lock_shared_cache and
# skipped by seed_slot_cache. Names, file types and the gzip magic are checked
# strictly; any doubt removes it all, logs one line and publishes the reason as
# `ci_cache_action_archives`. FAILS OPEN: the runner then downloads, as before.
ACTION_ARCHIVES_NAME="action-archives"
ACTION_ARCHIVES_DIR="/opt/ci-action-archives"
ACTION_ARCHIVES_OK=""
install_action_archives() {
  local src="$CACHE_MASTER/$ACTION_ARCHIVES_NAME" out
  ACTION_ARCHIVES_OK=""
  rm -rf "$ACTION_ARCHIVES_DIR"
  if [ ! -e "$src" ] && [ ! -L "$src" ]; then
    ACTION_ARCHIVES_VERDICT="absent"
    return 0
  fi
  if [ -d "$src" ] && [ ! -L "$src" ] && [ -z "$(ls -A "$src" 2>/dev/null)" ]; then
    ACTION_ARCHIVES_VERDICT="absent"
  elif [ -d "$src" ] && [ ! -L "$src" ] && mv -T "$src" "$ACTION_ARCHIVES_DIR" 2>/dev/null \
       && out=$(action_archives_check "$ACTION_ARCHIVES_DIR"); then
    ACTION_ARCHIVES_OK=1
    ACTION_ARCHIVES_VERDICT="installed"
    log "action archives installed at $ACTION_ARCHIVES_DIR ($out) — runners copy pinned actions from it"
  else
    ACTION_ARCHIVES_VERDICT="${out:-not-a-directory}"
    rm -rf "$ACTION_ARCHIVES_DIR"
    log "action archives refused ($ACTION_ARCHIVES_VERDICT) — runners download actions"
  fi
  rm -rf "$src"
  return 0
}

# Checked AFTER the move, where nothing else writes, then sealed. Prints the
# archive count on success, the refusal reason otherwise.
action_archives_check() { # <dir>
  local dir="$1" p rel n=0 magic
  while IFS= read -r -d '' p; do
    rel=${p#"$dir"/}
    if [ -L "$p" ]; then printf 'symlink'; return 1; fi
    if [ -d "$p" ] && [[ "$rel" =~ ^[A-Za-z0-9_.-]+_[A-Za-z0-9_.-]+$ ]]; then continue; fi
    if [[ ! "$rel" =~ ^[A-Za-z0-9_.-]+_[A-Za-z0-9_.-]+/[0-9a-f]{40}\.tar\.gz$ ]]; then printf 'bad-name'; return 1; fi
    if [ ! -f "$p" ]; then printf 'not-a-file'; return 1; fi
    magic=$(head -c 2 "$p" | od -An -tx1 | tr -d ' \n')
    if [ "$magic" != "1f8b" ]; then printf 'not-gzip'; return 1; fi
    n=$((n + 1))
  done < <(find "$dir" -mindepth 1 -print0)
  if [ "$n" -eq 0 ]; then printf 'empty'; return 1; fi
  if ! chown -Rh root:root "$dir" || ! chmod 0755 "$dir" \
     || ! find "$dir" -mindepth 1 -type d -exec chmod 0755 {} + \
     || ! find "$dir" -type f -exec chmod 0444 {} +; then
    printf 'seal-failed'; return 1
  fi
  printf '%s' "$n"
}

# The slot unit's line, only for archives this boot checked and sealed.
action_archives_env() {
  [ -n "${ACTION_ARCHIVES_OK:-}" ] || return 0
  printf 'Environment=ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE=%s\n' "$ACTION_ARCHIVES_DIR"
}

# One point per series, one flush, and never a reason to fail the boot. A host
# that cannot publish still registers: the metric exists to explain a slow pool,
# and refusing to serve jobs because the explanation did not send would be the
# monitoring deciding the availability.
publish_cache_telemetry() {
  # All four, not just the two the URL needs: POOL and REPO_FULL are the resource
  # labels, and an empty one produces a request the API rejects whole — one
  # missing metadata read would drop every series in this flush and log a 400
  # nobody reads, rather than skipping cleanly.
  [ -n "${METRIC_PREFIX:-}" ] && [ -n "${PROJECT:-}" ] \
    && [ -n "${POOL:-}" ] && [ -n "${REPO_FULL:-}" ] || return 0

  # An empty verdict means the function returned through a path that states
  # none, which is a bug in this file rather than a state of the cache. Named
  # rather than dropped, because a verdict that silently stops being published
  # looks exactly like a pool that stopped hydrating.
  queue_series "ci_cache_hydrate_verdict" 1 \
    "\"verdict\":\"$(ts_label_value "${CACHE_VERDICT:-unset}")\""
  queue_series "ci_cache_hydrate_seconds" "$(( $(date +%s) - CACHE_STARTED ))"
  # Age, size and count are only published when a snapshot was actually read.
  # A zero on a pool with no bucket configured would sit in the same series as a
  # zero on a pool whose snapshot is fresh, and an alert cannot tell those apart.
  [ -n "${CACHE_SNAP_AGE_HOURS:-}" ] \
    && queue_series "ci_cache_snapshot_age_hours" "$CACHE_SNAP_AGE_HOURS"
  [ -n "${CACHE_SNAP_BYTES:-}" ] \
    && queue_series "ci_cache_snapshot_bytes" "$CACHE_SNAP_BYTES"
  [ -n "${CACHE_DIRS_MOVED:-}" ] \
    && queue_series "ci_cache_dirs_hydrated" "$CACHE_DIRS_MOVED"
  [ -n "${GIT_SEED_VERDICT:-}" ] \
    && queue_series "ci_cache_git_seed" 1 "\"verdict\":\"$(ts_label_value "$GIT_SEED_VERDICT")\""
  [ -n "${ACTION_ARCHIVES_VERDICT:-}" ] \
    && queue_series "ci_cache_action_archives" 1 "\"verdict\":\"$(ts_label_value "$ACTION_ARCHIVES_VERDICT")\""

  flush_series || log "cache telemetry did not publish — the hydrate itself was unaffected"
  return 0
}

hydrate_shared_cache_bounded() {
  local bucket_rc=0
  CACHE_BUCKET=$(md "instance/attributes/ci-cache-bucket") || bucket_rc=$?
  if [ -z "${CACHE_BUCKET:-}" ]; then
    # `md` returns an empty string for BOTH "the attribute is not set" and "the
    # metadata server did not answer", and those are opposite facts: the first is
    # the correct steady state of a pool that never wanted this layer, and the
    # alert on hydrate failures excludes it for exactly that reason. Reported the
    # same way, a metadata read that failed at boot would file itself into the
    # silenced bucket — a pool with a bucket configured, hydrating nothing,
    # reporting the verdict that means "nothing to do".
    #
    # The exit code already carries the distinction, with no second call. `md`
    # returns curl's status, and `-f` gives 22 for an HTTP 404 — the attribute
    # is genuinely not set — where a DNS failure, a refused connection or a
    # timeout give 6, 7 and 28. A second probe cannot do better and is wrong in
    # the common case: one transient failure followed by a probe that succeeds a
    # moment later — which is what "transient" means — still reported
    # not-configured. It also cost up to 30 seconds of boot before `deadline` was
    # computed, so the hydrate's own budget did not cover it.
    #
    # The sustained case this was written for is mostly unreachable anyway: a
    # metadata server already dead at boot makes this script `die` a thousand
    # lines above, and `flush_series` mints its token from the same server, so a
    # correct no-metadata-server verdict cannot be delivered regardless.
    # 0 as well as 22: an attribute that exists and is empty is a pool that did
    # not configure this layer, exactly like one with no attribute at all. Only a
    # code that says the REQUEST failed may claim the server is unreachable.
    if [ "$bucket_rc" = 22 ] || [ "$bucket_rc" = 0 ]; then
      CACHE_VERDICT="not-configured"
      log "no snapshot bucket configured — this host runs on the cache its image baked"
    else
      CACHE_VERDICT="no-metadata-server"
      log "metadata server unreachable — cannot tell whether a snapshot bucket is configured"
    fi
    return 0
  fi
  CACHE_PREFIX=$(md "instance/attributes/ci-cache-prefix")
  # The prefix is what the read grant is conditioned on, so an empty one is not a
  # harmless default: it would send every request outside the condition, and the
  # 403s would read as "the snapshot is missing" in the log rather than as a
  # misconfigured pool.
  case "$CACHE_PREFIX" in
    */) : ;;
    *) CACHE_VERDICT="bad-prefix"; log "cache prefix '${CACHE_PREFIX:-}' is not a directory prefix — skipping hydrate"; return 0 ;;
  esac

  local budget max_age_hours max_bytes
  budget=$(md "instance/attributes/ci-cache-budget-seconds")
  max_age_hours=$(md "instance/attributes/ci-cache-max-age-hours")
  max_bytes=$(md "instance/attributes/ci-cache-max-bytes")
  # Defaults live in Terraform, which validates them. These exist for the host
  # that boots from an older template, where the key is simply absent.
  case "$budget" in ''|*[!0-9]*) budget=60 ;; esac
  case "$max_age_hours" in ''|*[!0-9]*) max_age_hours=168 ;; esac
  case "$max_bytes" in ''|*[!0-9]*) max_bytes=4294967296 ;; esac
  # The same ranges Terraform validates, applied again here, because metadata is
  # not only written by Terraform: anyone who can set an instance's metadata can
  # set `ci-cache-budget-seconds` to a number that holds registration open for as
  # long as they like. A shape check alone accepts that number.
  [ "$budget" -ge 10 ] || budget=10
  [ "$budget" -le 300 ] || budget=300
  [ "$max_age_hours" -ge 1 ] || max_age_hours=1
  [ "$max_age_hours" -le 720 ] || max_age_hours=720
  [ "$max_bytes" -ge 1048576 ] || max_bytes=1048576
  [ "$max_bytes" -le 34359738368 ] || max_bytes=34359738368

  local started deadline
  started=$(date +%s)
  deadline=$((started + budget))
  # A global, because the inspection is bounded by the same deadline and it runs
  # inside a function shared with the master's own lock. Cleared by the wrapper.
  CACHE_DEADLINE=$deadline

  CACHE_TOKEN=$(md "instance/service-accounts/default/token" \
    | sed -n 's/.*"access_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  if [ -z "${CACHE_TOKEN:-}" ]; then
    CACHE_VERDICT="no-token"
    log "no instance token — skipping cache hydrate"
    return 0
  fi

  local tmp
  tmp=$(mktemp -d /opt/.ci-cache-dl.XXXXXX) || { CACHE_VERDICT="no-scratch"; return 0; }
  # Root-owned 0700 from creation. Nothing else on this host may read, still less
  # substitute, a name inside the directory root is about to unpack an archive
  # into — the rule the whole cache section is built on.
  chmod 0700 "$tmp" || { CACHE_VERDICT="no-scratch"; rm -rf "$tmp"; return 0; }

  # The pointer names the current snapshot. It is a separate, tiny object because
  # the snapshots themselves must never be overwritten: the bucket measures age
  # per generation and an overwrite starts a new one at zero, so a snapshot key
  # rewritten in place would never reach the age bound and never expire.
  if ! cache_fetch "current" "$tmp/current" "$((deadline - $(date +%s)))"; then
    CACHE_VERDICT="no-snapshot"
    log "no cache snapshot published for this pool yet — running on the baked cache"
    rm -rf "$tmp"
    return 0
  fi

  local snap
  snap=$(head -n 1 "$tmp/current" | tr -d '\r\n')
  # A whitelist, not a sanitiser. The pointer is written by the trusted publisher,
  # but it is still the one input here that names a path, and this is what keeps
  # it from naming anything but a snapshot in this pool's own prefix: no `/`, so
  # no traversal and no other pool; no `..`; nothing outside a character set that
  # needs no encoding.
  case "$snap" in
    *[!A-Za-z0-9._-]* | '' | .* )
      # The rejected name is NOT echoed. It is the one fully attacker-controlled
      # string here, it has not been validated at the point this line runs, and
      # this log goes to a file an operator reads in a terminal.
      CACHE_VERDICT="bad-pointer"
    log "the cache pointer does not name a snapshot in this pool's prefix (${#snap} bytes) — ignoring it"
      rm -rf "$tmp"
      return 0
      ;;
  esac

  # Size and creation time from the service, not from the name. A timestamp
  # encoded in the object name is written by whoever wrote the object;
  # `timeCreated` is the service's own record of the generation, and the age
  # bound is worth having only if it reads the one that cannot be backdated.
  if ! cache_fetch "$snap" "$tmp/meta" "$((deadline - $(date +%s)))" "?fields=timeCreated,size,generation"; then
    CACHE_VERDICT="unreadable"
    log "cache snapshot $snap is named by the pointer but could not be read — running on the baked cache"
    rm -rf "$tmp"
    return 0
  fi

  local created size age gen
  created=$(sed -n 's/.*"timeCreated"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$tmp/meta")
  size=$(sed -n 's/.*"size"[[:space:]]*:[[:space:]]*"\([0-9]*\)".*/\1/p' "$tmp/meta")
  # The generation, so that what is measured is what is downloaded. Age, size and
  # free space are asserted here and the bytes arrive later; without pinning, the
  # object could be replaced in between and every one of those bounds would have
  # been checked against a generation that no longer exists. "Snapshots are
  # written once" is the publisher's convention — it is not a control this host
  # can enforce, so this host does not rely on it.
  gen=$(sed -n 's/.*"generation"[[:space:]]*:[[:space:]]*"\([0-9]*\)".*/\1/p' "$tmp/meta")
  created=$(date -u -d "$created" +%s 2>/dev/null) || created=""
  if [ -z "$created" ] || [ -z "$size" ] || [ -z "$gen" ]; then
    CACHE_VERDICT="no-metadata"
    log "cache snapshot $snap has no readable size, generation or creation time — refusing it"
    rm -rf "$tmp"
    return 0
  fi
  age=$(( (started - created) / 3600 ))
  # Recorded before the bounds below rather than after them: the age and size of
  # a snapshot a host REFUSED are the two numbers that say why, and an alert on
  # "the snapshot is too old" cannot be written from points only fresh snapshots
  # publish.
  CACHE_SNAP_AGE_HOURS=$age
  CACHE_SNAP_BYTES=$size
  if [ "$age" -ge "$max_age_hours" ]; then
    CACHE_VERDICT="too-old"
    log "cache snapshot $snap is ${age}h old, past the ${max_age_hours}h bound — starting cold instead"
    rm -rf "$tmp"
    return 0
  fi
  if [ "$size" -gt "$max_bytes" ]; then
    CACHE_VERDICT="too-big"
    log "cache snapshot $snap is $size bytes, past the $max_bytes bound — refusing it"
    rm -rf "$tmp"
    return 0
  fi
  # Reserve exactly what the unpack below is allowed to write — see
  # cache_expand_bound. Filling the boot disk to warm a cache would cost this
  # host every job it was about to run, which is a far worse trade than starting
  # cold; reserving LESS than the unpack bound would let that happen anyway.
  local free_kb bound
  bound=$(cache_expand_bound "$size")
  free_kb=$(df -Pk /opt | awk 'NR==2 {print $4}')
  if [ -z "${free_kb:-}" ] || [ "$((free_kb * 1024))" -lt "$bound" ]; then
    CACHE_VERDICT="no-space"
    log "not enough free space on /opt for a $size byte snapshot — starting cold instead"
    rm -rf "$tmp"
    return 0
  fi

  if ! cache_fetch "$snap" "$tmp/snap.tar.gz" "$((deadline - $(date +%s)))" \
      "?alt=media&generation=$gen" "$size"; then
    CACHE_VERDICT="download-timeout"
    log "cache snapshot $snap did not download inside the ${budget}s budget — starting cold instead"
    rm -rf "$tmp"
    return 0
  fi

  rm -rf "$CACHE_STAGE"
  if ! mkdir -p "$CACHE_STAGE" || ! chmod 0700 "$CACHE_STAGE"; then
    CACHE_VERDICT="no-scratch"
    rm -rf "$tmp"
    return 0
  fi
  # --no-same-owner and --no-same-permissions: what is in the archive decides
  # nothing about ownership or mode. Everything lands root-owned under root's
  # umask, and the master's own lock re-applies the modes afterwards regardless.
  # --no-xattrs --no-acls --no-selinux for the same reason one layer down, and
  # this one is load-bearing rather than tidy: a `security.capability` xattr is
  # invisible to the mode bits, survives the `chown -Rh root:root` the master lock
  # applies, is published by `chmod -R go+rX` and is copied into every slot by
  # `cp -a`. GNU tar does not restore xattrs unless asked, so the flags change
  # nothing today — they are here so that a tar that decides otherwise, or an
  # image that ships a different tar, does not silently change what a snapshot can
  # carry. The scan below refuses capabilities as well; two layers, because the
  # scan needs a tool on the image and this does not. (`--no-selinux` is not
  # here: it is GNU-only, these images carry no SELinux, and an unknown option
  # would make tar fail on every boot — a hydrate that never works, logged as a
  # budget overrun.)
  #
  # WHAT MUST NEVER BE ADDED TO THIS LINE: `-P`/`--absolute-names`, and
  # `--keep-directory-symlink`. The staging tree is what confines an adversarial
  # archive, and it is tar's DEFAULTS that confine it — a leading `/` and a
  # leading `../` are stripped, and a directory member landing on a symlink
  # replaces it instead of following it. Each of those flags turns one of those
  # defaults off, and the scan afterwards only sees what stayed inside the tree.
  #
  # `timeout` because tar is where a large or adversarial archive spends its time,
  # and the budget has to bind the slowest step or it binds nothing. The clamp is
  # not cosmetic: a budget already spent gives a negative number, and `timeout -3`
  # is a parse error, which fails open by accident instead of on purpose.
  #
  # The decompression runs through `head -c` because `max_bytes` bounds the
  # COMPRESSED archive and gzip expands by more than a thousandfold on the right
  # input: a 4 MiB tarball can fill the boot disk, and the free-space check ahead
  # of it reserved cache_expand_bound "$size", not eight times whatever it holds.
  # Same $bound as that check, deliberately: unpacking past what was reserved is
  # the failure the reservation exists to prevent.
  #
  # But `head` closing the pipe is not, by itself, a refusal. tar exits 0 on a
  # stream cut at a member boundary — the record's zero padding reads as an
  # end-of-archive marker (see cache_expand_bound) — so a bound enforced only by
  # `head` can leave this host with a PARTIAL cache it believes is whole, and the
  # scan below would then pass on a subset of what the snapshot carries. The bound
  # is therefore decided by COUNTING the decompressed bytes first, and tar's
  # status is only the second opinion. One extra decompression pass, bounded by
  # the same number and inside the same budget.
  #
  # The counting pass's own status is kept, in a file, because it is upstream in
  # a pipe inside a command substitution and `|| true` used to eat it. `timeout`
  # exits 124 when the hydrate deadline expires mid-decompression, and a 124
  # read as success turns an UNMEASURED archive into a count that is
  # comfortably within bounds — after which the extraction below gets a fresh
  # one-second floor and tar accepts a prefix ending at a member boundary. That
  # is the partial hydrate this count exists to prevent, reached through the
  # count. A 141 is the normal over-bound case and never gets here: the byte
  # count decides that one first, above.
  local left=$((deadline - $(date +%s)))
  [ "$left" -gt 0 ] || left=1
  local expanded count_rc
  expanded=$( { timeout "$left" gzip -dc "$tmp/snap.tar.gz" 2>/dev/null; echo "$?" >"$tmp/count.rc"; } \
    | head -c "$((bound + 1))" | wc -c ) || expanded=$((bound + 1))
  count_rc=$(tr -dc 0-9 <"$tmp/count.rc" 2>/dev/null) || count_rc=''
  if [ "$expanded" -gt "$bound" ]; then
    CACHE_VERDICT="too-big-expanded"
    log "cache snapshot $snap expands past the $bound byte bound — refusing it rather than unpacking part of it"
    rm -rf "$tmp" "$CACHE_STAGE"
    return 0
  fi
  if [ "${count_rc:-}" != 0 ]; then
    case "${count_rc:-}" in
      124 | 137 )
        CACHE_VERDICT="unpack-timeout"
        log "cache snapshot $snap could not be measured inside the ${budget}s budget — starting cold rather than unpacking an archive nothing bounded"
        ;;
      * )
        CACHE_VERDICT="unreadable"
        log "cache snapshot $snap could not be decompressed to measure it (exit ${count_rc:-unknown}) — starting cold instead"
        ;;
    esac
    rm -rf "$tmp" "$CACHE_STAGE"
    return 0
  fi
  left=$((deadline - $(date +%s)))
  [ "$left" -gt 0 ] || left=1
  if ! timeout "$left" gzip -dc "$tmp/snap.tar.gz" 2>/dev/null \
      | head -c "$bound" \
      | tar -x -C "$CACHE_STAGE" \
          --no-same-owner --no-same-permissions --no-xattrs --no-acls \
          2>/dev/null; then
    CACHE_VERDICT="unpack-timeout"
    log "cache snapshot $snap did not unpack inside the ${budget}s budget — starting cold instead"
    rm -rf "$tmp" "$CACHE_STAGE"
    return 0
  fi
  rm -rf "$tmp"

  # The same scan the image build runs and the master lock runs, on content that
  # passed through neither. A snapshot is the one way into this tree that no
  # reviewed build step stands in front of.
  if cache_master_is_hostile "$CACHE_STAGE" strict; then
    CACHE_VERDICT="scan-refused"
    log "cache snapshot $snap rejected by the same scan the image build runs — starting cold instead"
    rm -rf "$CACHE_STAGE"
    return 0
  fi

  # Only the tool directories this host knows about, by name. A snapshot cannot
  # introduce a new top-level entry into the master: anything the archive holds
  # that is not one of these is dropped with the staging tree, so a name added to
  # the publisher has to be added here — and reviewed — before it can arrive.
  #
  # A directory is REPLACED rather than merged. The snapshot is produced from this
  # same image, so it is a superset of what was baked; a merge would be slower,
  # would not be atomic, and would leave entries from an expired snapshot alive in
  # the master indefinitely, which is the age bound quietly failing.
  # Unconditionally, and before the loop rather than inside it: a boot that died
  # between the aside-move and the replacement leaves one of these behind, and a
  # sweep that only runs for directories the NEXT snapshot happens to ship would
  # leave it there indefinitely — a full duplicate cache tree that lock_shared_cache
  # then publishes read-only to every uid on the host.
  local stale
  for stale in "$CACHE_MASTER"/.*.previous; do
    [ -e "$stale" ] && rm -rf "$stale"
  done

  local d took=0 n=0
  for d in "${CACHE_DIRS[@]}"; do
    [ -d "$CACHE_STAGE/$d" ] || continue
    # The baked directory is moved ASIDE, not deleted, and only dropped once its
    # replacement is in place. Deleting first is one failed rename away from a
    # host with neither copy — the snapshot path is allowed to leave the cache as
    # cold as it found it, never colder.
    if [ -d "$CACHE_MASTER/$d" ] \
       && ! mv -T "$CACHE_MASTER/$d" "$CACHE_MASTER/.$d.previous" 2>/dev/null; then
      continue
    fi
    # A rename, not a copy: same filesystem, so it costs nothing and cannot half
    # finish. Nothing reads the master until seed_slot_cache runs later in this
    # same script, so there is no reader to tear.
    if mv -T "$CACHE_STAGE/$d" "$CACHE_MASTER/$d" 2>/dev/null; then
      n=$((n + 1))
    else
      mv -T "$CACHE_MASTER/.$d.previous" "$CACHE_MASTER/$d" 2>/dev/null || true
    fi
    rm -rf "$CACHE_MASTER/.$d.previous"
  done
  rm -rf "$CACHE_STAGE"

  took=$(( $(date +%s) - started ))
  CACHE_VERDICT="hydrated"
  CACHE_DIRS_MOVED=$n
  log "cache hydrated from $snap: $n tool cache(s), $size bytes, ${age}h old, ${took}s of a ${budget}s budget"
}

# Repair the master's own root directory, and nothing inside it.
#
# Images before v3-13-0 shipped /opt/ci-cache as `drwxrwsr-x runner:ci` — mode
# 2775 — and `-perm /6000` in the scan above matches a setgid DIRECTORY, so every
# host in the pool refused its own master and every job ran cold. The tree was
# EMPTY; the refusal was about the container, not the contents. `chmod -R go-w`
# below cannot undo it twice over: `go-w` does not clear the setgid bit, and it
# runs only after the scan has already returned a refusal.
#
# So the one entry the IMAGE created is normalised here, before the scan, and it
# is the only thing normalised. Everything under it is content; the scan is what
# judges content; a hostile entry INSIDE the tree is still a refusal. Sanitising
# those would turn the gate into a laundering step — the scan exists precisely so
# that a setuid binary or a hardlink to /etc/shadow is refused rather than
# quietly de-fanged and then copied into every slot.
#
# The staged snapshot tree never gets this. That one is untrusted by
# construction and is scanned `strict`; a repair there would be repairing
# something a job could have written.
heal_cache_master_root() {
  local before after
  # A symlink is not a directory to repair, and both chown -h's target and
  # chmod's would be resolved through it — chmod has no --no-dereference at all.
  # Leave it untouched and let the scan refuse it by -type l, which is the whole
  # reason that predicate is there.
  if [ -L "$CACHE_MASTER" ]; then
    return 0
  fi
  if [ ! -d "$CACHE_MASTER" ]; then
    return 0
  fi
  before=$(stat -c '%a %U:%G' "$CACHE_MASTER" 2>/dev/null) || return 0
  # 0755 root:root is what packer bakes (`chown -Rh root:root` + `chmod -R
  # go-w,go+rX` on a 0775 tree). Matching it exactly means a healthy host does
  # nothing and says nothing.
  if [ "$before" = "755 root:root" ]; then
    return 0
  fi
  chown -h root:root "$CACHE_MASTER" 2>/dev/null || true
  # An explicit mode, not `go-w`: clearing setgid is the entire point, and
  # `chmod -R go-w` is exactly the call that was already running and not doing it.
  chmod 0755 "$CACHE_MASTER" 2>/dev/null || true
  after=$(stat -c '%a %U:%G' "$CACHE_MASTER" 2>/dev/null) || after="unreadable"
  if [ "$after" = "755 root:root" ]; then
    log "normalised $CACHE_MASTER: $before -> $after"
  else
    # Not a refusal on its own — the scan runs next and decides. But an operator
    # reading a later refusal needs to know this was tried and did not take.
    log "could not normalise $CACHE_MASTER: still $after (was $before)"
  fi
}

# Make the master read-only to everything but root.
lock_shared_cache() {
  # Before the scan, not after: the scan is what refuses a setgid root, so a
  # repair that runs afterwards never runs at all.
  heal_cache_master_root
  if cache_master_is_hostile; then
    log "jobs will run without a seeded cache"
    return 1
  fi
  # -R is what makes this walk physical; -h is belt-and-braces for the
  # non-recursive case and costs nothing. See the rule at the top of the section.
  # Status checked, not discarded. `go-w` leaves the OWNER write bit in place, so
  # "root owns every entry" is now the whole of what makes the master unwritable
  # by a slot — and images before module v5.12.0 ship this tree group-writable, so
  # a slot-owned file in it is a reachable starting state rather than a
  # hypothetical. A half-failed chown would leave exactly that file writable by
  # the uid that owns it. Fail open, per this section's contract: no seeded cache
  # is slow, a distributed one is a cross-slot channel.
  if ! chown -Rh root:root "$CACHE_MASTER" 2>/dev/null; then
    log "could not take ownership of $CACHE_MASTER — refusing to seed from it"
    return 1
  fi
  # go-w,go+rX and NOT a-w,a+rX. The master is root-owned, so the owner write bit
  # protects nothing here — root ignores it — but `cp -a` PRESERVES mode, so
  # stripping it would hand every slot a copy of its own cache with no write bit
  # on any directory: owner-`ci-sN`, mode 0555, EACCES on the first write. The
  # bits that matter are group's and other's, and those are what this removes.
  # +rX restores traversal and read for the slots, X being
  # directory-or-already-executable so a data file does not become executable.
  if ! chmod -R go-w,go+rX "$CACHE_MASTER" 2>/dev/null; then
    log "could not seal $CACHE_MASTER read-only — refusing to seed from it"
    return 1
  fi
}

# Give slot $1 its own writable cache, seeded from the master.
seed_slot_cache() {
  local idx="$1" u d src dst
  u=$(slot_user "$idx")
  dst="$CACHE_SLOTS/$idx"

  # ROOT-owned and slot-GROUP, mode 0710. Two separate properties, both
  # load-bearing, and it is worth being explicit about which does what.
  #
  # Root OWNS it because everything below creates, renames and chowns names in
  # $dst, and a slot that owned $dst could swap any of those names for a symlink
  # between root's test and root's call.
  #
  # 0710 with the slot's group is what actually isolates one slot's cache from
  # the others, and this is NOT belt-and-braces for the 0700 further down. That
  # 0700 is on a directory the slot OWNS, and an owner may always chmod its own
  # directory: one job on slot 1 running `chmod 0777` on its own cache directory
  # would, with $dst world-traversable, hand every later job on every other slot
  # write access to it — and a poisoned npm cache is executed by the next `npx`
  # on slot 1 with slot 1's token. The bound has to sit on a directory the slot
  # cannot chmod, so it sits here. The group is the slot's own single-member
  # primary group, whose singleness provision_slot_user asserts before this runs;
  # no r bit, because a tool opens its cache by absolute path and never needs to
  # list the directory above it.
  mkdir -p "$dst" || return 1
  chown root:"$u" "$dst" || return 1
  chmod 0710 "$dst" || return 1

  # Cleared first and written last, so it means "every directory below is present
  # and owned by this slot" rather than "seeding was attempted". It lives in the
  # root-owned $dst, so a slot cannot forge it to be handed variables pointing at
  # directories it cannot write.
  rm -f "$dst/.ready"

  for d in "${CACHE_DIRS[@]}"; do
    # Input to install_git_seed, never a slot's cache: it has its own read-only home.
    [ "$d" = "$GIT_SEED_NAME" ] && continue
    # The action archives: executed content, never in a writable cache.
    [ "$d" = "$ACTION_ARCHIVES_NAME" ] && continue
    src="$CACHE_MASTER/$d"
    # Already seeded on an earlier boot: leave it exactly as the slot left it.
    # Re-seeding would delete a warm cache to replace it with a colder one. The
    # entry cannot have been substituted — $dst is root-owned — so this is the
    # slot's own cache, poisoned only by its own earlier jobs, which is the
    # bound the README states and the host's lifetime ends.
    [ -d "$dst/$d" ] && continue
    if [ -d "$src" ] && [ -n "$(ls -A "$src" 2>/dev/null)" ]; then
      # Into a temporary name and then renamed, because the env var below names
      # the final path: a tool that started while a half-copied tree sat there
      # would read a truncated entry as a real one. rename is atomic, so the
      # directory either is not there (cache miss, correct) or is complete. The
      # staging name is in the root-owned $dst for the same reason as everything
      # else here — in a slot-owned directory it could be pre-created as a
      # symlink and `cp` would follow it, writing as root wherever it pointed.
      #
      # --no-preserve=ownership: the master is root-owned and this copy is the
      # slot's own. Combined with the chown below it leaves no root-owned file in
      # a tree the slot writes to, which is what keeps the tools' normal
      # single-user assumptions true.
      rm -rf "$dst/.seed-$d"
      if cp -a --no-preserve=ownership "$src" "$dst/.seed-$d" 2>/dev/null; then
        # A copy of a sealed tree arrives with the seal's modes, so the owner
        # write bit is restored on DIRECTORIES here — a cache the tool cannot add
        # an entry to is not a cache, it is an EACCES.
        #
        # BEFORE the chown, not after, and that ordering is the whole safety
        # argument. `chmod` without -R dereferences, and `-exec … {} +` batches,
        # so there is a real window between find's lstat and the chmod call. While
        # the tree is still root-owned no other uid can create a name in it, so
        # there is nothing to substitute during that window; one chown later it
        # would be a root-privileged operation inside a uid-controlled namespace,
        # which is the thing the rule at the top of this section forbids.
        #
        # Files are deliberately left alone. Go writes its module cache 0444 on
        # purpose and owning it does not change that; every cache here is
        # content-addressed and replaced by rename, which needs write on the
        # parent directory and now has it.
        find "$dst/.seed-$d" -type d -exec chmod u+rwx {} + 2>/dev/null || true
        # Published at its final mode rather than widened-then-narrowed: a
        # directory permission is checked at open(), so a slot that won the window
        # between `mv -T` and a later chmod would keep a dirfd onto another slot's
        # cache for the life of the host.
        chmod 0700 "$dst/.seed-$d" 2>/dev/null || true
        chown -R "$u:$u" "$dst/.seed-$d" 2>/dev/null || true
        mv -T "$dst/.seed-$d" "$dst/$d" 2>/dev/null || rm -rf "$dst/.seed-$d"
      else
        rm -rf "$dst/.seed-$d"
      fi
    fi
    # Either the master had nothing to give or the copy failed. Both are a cold
    # cache, which is slow and correct; the directory still has to exist and be
    # writable or the tool pointed at it fails instead of missing.
    #
    # `install -d` rather than mkdir+chown: one call that creates the directory
    # with the right owner and mode, so there is no window in which it exists
    # owned by root, and no separate chown to be aimed at a substituted name.
    [ -d "$dst/$d" ] || install -d -o "$u" -g "$u" -m 0700 "$dst/$d" || return 1
    # Unconditional, because `install -d -m 0700` above sets the mode only on the
    # branch where it runs and a successful seed skips it, leaving the copy
    # carrying the master's world-traversable directory mode.
    #
    # This is defence in depth and NOT the isolation control — the slot owns this
    # directory and can chmod it back to 0777 whenever it likes. The bound that
    # holds against a slot that wants to be reached is the 0710 on $dst, which
    # only root can change. This line closes the accidental case, not the
    # deliberate one.
    chmod 0700 "$dst/$d" || return 1
  done

  : >"$dst/.ready" || return 1
}

# `<tool> <version>` for every runtime the image says it baked, for a log line.
tool_cache_baked() {
  awk -F'\t' 'NF >= 3 { printf "%s%s %s", sep, $1, $2; sep = ", " }' \
    "$TOOL_CACHE_MASTER/MANIFEST" 2>/dev/null
}

# Write the seeder, which is the ONLY implementation of "give slot <idx> its own
# tool cache" and is run from two places: this boot, and every slot reset.
#
# IT RUNS AT EVERY RESET, AND THAT IS A SECURITY REQUIREMENT RATHER THAN TIDINESS.
# The tree this seeds is the first slot-writable tree of directly-EXECUTED
# binaries that outlives a job: the runner's own `<work>/_tool` was inside the
# tree the reset empties, so a job that rewrote `bin/node` lost it at the job
# boundary. Moving the cache out of `_work` — the entire point of this layer —
# removes that bound, so the bound has to be restored deliberately: a job may
# write here freely, and everything it wrote is replaced from the verified master
# before the next job arrives.
#
# The alternative bounds were considered and do not work. A root-owned read-only
# tree turns every cache MISS into EACCES instead of the download it should be,
# and breaks `npm i -g`, which writes inside the runtime's own directory. Making
# only the baked version read-only does not help either: its PARENT has to stay
# slot-writable for a different version to be installed beside it, and a writable
# parent means the slot can rename the read-only tree aside and put its own there.
# Re-seeding is the only form of this that holds, and it costs one local
# extraction — against the ~21s github.com download it replaces.
#
# It does NOT run on `started`. A reset runs at started, at completed, at boot and
# from the slot loop; `completed` and the loop between them cover every job that
# has finished or died, so by the time a `started` reset runs the tree has already
# been replaced. Re-extracting again would double the cost of every job to bound
# nothing.
install_tool_cache_seeder() {
  mkdir -p /opt/ci/job-hooks || return 1
  chown root:root /opt/ci/job-hooks || return 1
  chmod 0755 /opt/ci/job-hooks || return 1

  # 0700 and root-owned: root is the only caller, at boot and from slot-reset.sh,
  # and this script extracts archives into every slot on the host. A slot that
  # could read it learns nothing it does not already have; a slot that could write
  # it would own every other slot's runtime.
  cat >/opt/ci/job-hooks/seed-tool-cache.sh <<EOF
#!/usr/bin/env bash
# Installed by host-startup.sh. Runs as ROOT. See install_tool_cache_seeder().
set -uo pipefail

MASTER="$TOOL_CACHE_MASTER"
NAME="$TOOL_CACHE_NAME"
SLOTS_DIR="$CACHE_SLOTS"
SLOT_USER_PREFIX="$SLOT_USER_PREFIX"

say() { logger -t ci-tool-cache -- "\$*" 2>/dev/null || true; echo "tool cache: \$*" >&2; }

# Newlines, tabs and control characters out, length bounded. Same reason as the
# host's own safe_for_log: a path interpolated raw into a root-emitted log line
# can be shaped to forge a second line, and the log is what an operator reads when
# deciding whether a slot went cold for a benign reason.
safe() {
  printf '%.300s' "\$(printf '%s' "\$1" | tr '\n\t' '  ' | tr -d '\000-\037')"
}

# The index is the only input, and it is not trusted just because the caller is
# root: slot-reset.sh derives it from SUDO_UID, and this asserts the shape itself
# rather than inheriting that guarantee.
idx="\${1:-}"
case "\$idx" in
  '' | *[!0-9]*) say "refusing: '\$(safe "\$idx")' is not a slot index"; exit 1 ;;
esac

u="\$SLOT_USER_PREFIX\$idx"
id -u "\$u" >/dev/null 2>&1 || { say "refusing: there is no slot user \$u"; exit 1; }

dst="\$SLOTS_DIR/\$idx"
tools="\$dst/\$NAME"
stage="\$dst/.seed-\$NAME"
prev="\$dst/.old-\$NAME"

# The same root-owned 0710 \$dst the dependency caches use, asserted here rather
# than inherited: either seeding can be the one that runs first, and the mode on
# the directory above a slot's caches is the bound only root can set.
mkdir -p "\$dst" || exit 1
chown root:"\$u" "\$dst" || exit 1
chmod 0710 "\$dst" || exit 1

# FAILING OPEN HAS TO BE ARRANGED HERE, because the fail-open state is not the
# absent one. The agent unit already carries RUNNER_TOOL_CACHE, so if this script
# gives up with no directory at that path the runner cannot create it — \$dst is
# root's — and \`setup-node\` turns a cache miss into EACCES and FAILS the job
# instead of downloading. An empty slot-owned directory is what "download it, like
# every host did before this layer existed" actually looks like.
ensure_empty() {
  rm -rf "\$stage" "\$prev"
  [ -d "\$tools" ] && return 0
  mkdir -p "\$tools" 2>/dev/null || return 0
  chmod 0700 "\$tools" 2>/dev/null || true
  chown "\$u:\$u" "\$tools" 2>/dev/null || true
}
trap 'rc=\$?; [ "\$rc" = 0 ] || ensure_empty; exit \$rc' EXIT

# CLEARED BEFORE ANYTHING ELSE, and written last. It means "this slot's tool cache
# holds every runtime the manifest names", not "extraction was attempted", and it
# lives in root-owned \$dst so a slot cannot forge it and be handed variables
# pointing at a tree that is not there.
rm -f "\$dst/.tools-ready"

# AND THE OLD TREE GOES FIRST, before the master is even read. This script runs at
# every job boundary precisely because the slot may have written in here, so
# "could not verify the master" must not leave the slot's own copy in place: that
# is the one state where a job's leftovers would be executed by the next job.
# Whatever was there is moved to a name only root can reach and then removed.
rm -rf "\$stage" "\$prev"
if [ -d "\$tools" ]; then
  mv -T "\$tools" "\$prev" || { say "slot \$idx: could not move its previous tool cache aside"; exit 1; }
  rm -rf "\$prev"
fi

# IS THE MASTER PRESENT, INTACT AND UNWRITABLE BY A SLOT?
#
# Verified on every seed and not once per boot, because a seed now happens after
# every job: "root read it and it was good at boot" is not a statement about the
# bytes this extraction is about to run.
if [ ! -d "\$MASTER" ]; then
  say "no \$MASTER on this image — slot \$idx downloads its own runtime (needs the image that added the baked tool cache)"
  exit 1
fi
if [ ! -f "\$MASTER/MANIFEST" ]; then
  say "\$MASTER has no MANIFEST — refusing to seed a tool cache from a tree that does not say what it holds"
  exit 1
fi
# Present and EMPTY is a deliberate state, not a fault: an image built with
# tool_cache_node_version="" bakes nothing. Said differently from a missing file,
# because "this pool chose not to" and "the bake broke" want different reactions.
if [ ! -s "\$MASTER/MANIFEST" ]; then
  say "this image baked no runtime into the tool cache — slot \$idx downloads its own"
  exit 1
fi
if [ ! -f "\$MASTER/SHA256SUMS" ]; then
  say "\$MASTER has a MANIFEST and no SHA256SUMS — refusing to extract an unverifiable archive"
  exit 1
fi
# -printf over a bare path for the same reason the packer seal uses it: two
# predicates share one message, and \`-rw-rw-r-- root:root <path>\` says which one
# fired where a path alone leaves the reader guessing.
bad="\$(find "\$MASTER" \( ! -user root -o -perm /022 \) -printf '%M %u:%g %p\n' -quit 2>/dev/null)"
if [ -n "\$bad" ]; then
  say "refusing \$MASTER: an entry is not root-owned-and-unwritable (\$(safe "\$bad"))"
  exit 1
fi
# --quiet prints only failures and its STATUS is what is read, so a truncated or
# half-written archive becomes a slot that downloads rather than one that fails to
# extract. This is the line that makes the digest the image recorded mean
# something on the hundredth job as much as on the first.
if ! ( cd "\$MASTER" && sha256sum -c --quiet SHA256SUMS ) >/dev/null 2>&1; then
  say "refusing \$MASTER: SHA256SUMS does not verify"
  exit 1
fi

# ROOT-OWNED FOR THE WHOLE OF ITS LIFE and published by rename. Every name below
# is created inside it, which is what keeps this inside the rule the
# dependency-cache section states: root never creates, renames or chowns a path
# inside a directory an untrusted uid controls. \$stage and \$prev are names in
# \$dst, which is root's, so the slot cannot put a symlink at either.
mkdir -p "\$stage" || exit 1

# One read of the manifest, held in a variable, for the same reason the sweep's
# report reads it once: the loop below is over a root-owned file, but re-reading
# a file per entry is the shape that becomes a denial of service the moment the
# entries are named by somebody else.
manifest="\$(cat "\$MASTER/MANIFEST")" || exit 1

# A redirect and not a pipe: the loop has to run in THIS shell for a failure
# inside it to leave the script rather than a subshell whose status nobody reads.
while IFS="\$(printf '\t')" read -r tool version arch archive; do
  # Blank and commented lines skipped; a line short of its four fields is a
  # fault, not something to guess at.
  case "\$tool" in '' | '#'*) continue ;; esac
  if [ -z "\$version" ] || [ -z "\$arch" ] || [ -z "\$archive" ]; then
    say "slot \$idx: \$MASTER/MANIFEST has a line short of tool/version/arch/archive"
    exit 1
  fi
  # The manifest is root-owned, but these are still names being appended to
  # paths, and one holding a path separator or \`..\` would reach out of the master
  # or out of the staging tree. Refused rather than sanitised: there is exactly
  # one writer of this file, and a value like that means the image build is wrong.
  case "\$tool\$version\$arch\$archive" in
    *..* | */*) say "slot \$idx: a MANIFEST field holds a path separator or .. — refusing"; exit 1 ;;
  esac
  if [ ! -f "\$MASTER/\$archive" ]; then
    say "slot \$idx: MANIFEST names \$(safe "\$archive") and this image does not carry it"
    exit 1
  fi
  # THE TWO LISTS ARE CROSS-CHECKED. sha256sum -c above verifies the files
  # SHA256SUMS names; this loop extracts the files MANIFEST names. Nothing else
  # ties the two together, so a manifest row naming an archive no digest covers
  # would be extracted and executed on every slot with a clean boot log.
  if ! grep -qF "  \$archive" "\$MASTER/SHA256SUMS"; then
    say "slot \$idx: MANIFEST names \$(safe "\$archive") and SHA256SUMS does not cover it — refusing to extract it"
    exit 1
  fi
  mkdir -p "\$stage/\$tool/\$version/\$arch" || exit 1
  # --no-same-owner because this runs as root, and as root tar honours the
  # uid/gid recorded in the archive. --no-same-permissions for the sharper form
  # of the same thing: as root tar restores recorded MODES, setuid and setgid bits
  # included, into a tree an unprivileged slot owns and executes. The pinned
  # digest cannot catch that — it authenticates whatever was pinned.
  #
  # --strip-components=1 because the archive's single top-level directory is
  # \`node-v<version>-linux-x64\`, and the layout find() looks for has the
  # runtime's own \`bin/\` directly under \`<version>/<arch>\`.
  if ! tar -xzf "\$MASTER/\$archive" -C "\$stage/\$tool/\$version/\$arch" \
            --no-same-owner --no-same-permissions --strip-components=1 2>/dev/null; then
    say "slot \$idx: could not extract \$(safe "\$archive") into its tool cache"
    exit 1
  fi
  # THE MARKER, and it is the whole difference between a cache that is found and
  # a tree that is ignored. @actions/tool-cache's find() tests for
  # \`<tool>/<version>/<arch>\` AND a sibling \`<arch>.complete\`, and treats a
  # missing marker as a miss — a directory setup-node walks straight past on its
  # way to github.com, which is the silent fallback this change exists to remove.
  : >"\$stage/\$tool/\$version/\$arch.complete" || exit 1
done <<MANIFEST
\$manifest
MANIFEST

# AND THEN THE SAME REFUSAL THE DEPENDENCY-CACHE MASTER APPLIES, because a digest
# says the bytes are the bytes that were pinned and says nothing about what they
# contain. A setuid or setgid file in a tree an unprivileged slot owns and
# executes is local root; an absolute symlink is a path out of the tree that root
# has just created inside it.
bad="\$(find "\$stage" \( -perm /6000 -o \( -type l -lname '/*' \) \) -printf '%M %p\n' -quit 2>/dev/null)"
if [ -n "\$bad" ]; then
  say "refusing to publish slot \$idx's tool cache: a baked archive holds a setuid/setgid file or an absolute symlink (\$(safe "\$bad"))"
  exit 1
fi

# Published at its final mode BEFORE the chown: a directory permission is checked
# at open(), so a slot that won a window between the rename and a later chmod
# would hold a dirfd onto another slot's tool cache for the life of the host.
chmod 0700 "\$stage" || exit 1
# The slot OWNS its tool cache outright, files included, and that is deliberate
# rather than lax: the setup-* actions WRITE into this tree — a runtime this image
# did not bake, an \`npm i -g\` — and a root-owned file in it would turn a cache
# miss into an EACCES the job cannot explain. What bounds that write is the
# re-seed above, not the mode.
chown -R "\$u:\$u" "\$stage" || exit 1

mv -T "\$stage" "\$tools" || { say "slot \$idx: could not publish its tool cache"; exit 1; }

: >"\$dst/.tools-ready" || exit 1
EOF
  chown root:root /opt/ci/job-hooks/seed-tool-cache.sh || return 1
  chmod 0700 /opt/ci/job-hooks/seed-tool-cache.sh || return 1
}

provision_tool_cache() {
  # A `tools` dependency cache and the tool cache would be the same directory, and
  # they are not the same kind of thing: one is a tree the seal calls hostile input
  # from a consumer's warm script, the other is a tree every slot EXECUTES. Refused
  # here rather than reconciled, because there is no reconciliation — whichever
  # seeding ran second would publish its content under the other's name.
  local d
  for d in "${CACHE_DIRS[@]}"; do
    if [ "$d" = "$TOOL_CACHE_NAME" ]; then
      log "refusing to seed a tool cache: its name is '$TOOL_CACHE_NAME' and a dependency cache of that name exists"
      return 1
    fi
  done

  # Fails OPEN, like provision_shared_cache: a host that refuses to register over
  # a tool cache is a missing host, and the pool answers missing hosts by queueing
  # jobs. A host with no tool cache is merely as slow as every host was before.
  install_tool_cache_seeder || return 1
  local i
  for i in $(seq 1 "$SLOTS"); do
    /opt/ci/job-hooks/seed-tool-cache.sh "$i" \
      || log "slot $i: could not seed its tool cache — its jobs will download their runtime"
  done
  log "tool cache seeded for $SLOTS slot(s) from $TOOL_CACHE_MASTER ($(tool_cache_baked))"
}

# The systemd `Environment=` lines that point slot $1's runner at its own tool
# cache, and the reason there are two spellings of one path.
#
# RUNNER_TOOL_CACHE is the one that decides. actions/runner resolves
# WellKnownDirectory.Tools as
#
#   RUNNER_TOOL_CACHE ?? RUNNER_TOOLSDIRECTORY ?? AGENT_TOOLSDIRECTORY
#     ?? agent.ToolsDirectory ?? <work>/_tool
#
# (src/Runner.Common/HostContext.cs), so the first name wins and the last one is
# the default this whole layer exists to move. AGENT_TOOLSDIRECTORY is set as
# well because it is the spelling the setup-* actions' own documentation names: a
# job that reads it directly rather than asking the runner would otherwise be told
# a different directory than the one the runner is using, which is a disagreement
# rather than a fallback and the kind that is discovered late.
#
# COREPACK_HOME points corepack at `corepack/` inside the same tree, where the
# image's `corepack v1 pnpm` MANIFEST row seeds the pinned pnpm (packer step 5c).
# Without it corepack uses $HOME/.cache/node/corepack, which the reset replaces
# from the template at every job, so every job fetched pnpm from the registry and
# a congested egress failed jobs in setup (IntegrateIT pr-check, 2026-12-20 and
# 2026-12-21: `corepack could not fetch pnpm@9.15.0`, five hosts in one minute). A
# job that sets its own COREPACK_HOME still wins: a step's env overrides the unit's.
tool_cache_env() { # <idx>
  local c="$CACHE_SLOTS/$1"
  # The marker, not the directory, and for the reason cache_env gives: $c/tools is
  # created by the first steps of the seeder and the marker by its last,
  # so testing the directory would point the runner at a half-extracted runtime —
  # a hard failure on every job, not the cache miss this layer degrades to.
  [ -f "$c/.tools-ready" ] || return 0
  cat <<EOF
Environment=RUNNER_TOOL_CACHE=$c/$TOOL_CACHE_NAME
Environment=AGENT_TOOLSDIRECTORY=$c/$TOOL_CACHE_NAME
Environment=COREPACK_HOME=$c/$TOOL_CACHE_NAME/corepack
EOF
}

provision_shared_cache() {
  # Fails OPEN, unlike almost everything else in this script. A host with no
  # usable cache is a SLOW host; a host that refuses to register over a cache
  # problem is a missing host, and the pool responds to missing hosts by queueing
  # jobs. Speed is worth less than capacity, so every failure here is logged and
  # survived.
  if [ ! -d "$CACHE_MASTER" ]; then
    log "no $CACHE_MASTER on this image — jobs will run without a seeded cache (needs image v3-12-0 or later)"
    return 1
  fi
  lock_shared_cache || return 1

  mkdir -p "$CACHE_SLOTS" || { log "could not create $CACHE_SLOTS — jobs will run without a seeded cache"; return 1; }
  # Root-owned traversal only. Each slot's directory one level down is root-owned
  # 0710 with that slot's group, so a slot reaching this far still cannot enter
  # any directory but its own — and cannot widen the one that stops it.
  chown root:root "$CACHE_SLOTS" 2>/dev/null || true
  chmod 0755 "$CACHE_SLOTS" 2>/dev/null || true

  # Retired indices go before the live ones are seeded. `slots_per_host` can be
  # reduced, and `/var/lib/ci-cache/<idx>` for an index above the new count keeps
  # its tree and — worse — its `.ready` marker, which says "every tool directory
  # below is present and owned by this slot". Nothing reads it while the index is
  # retired, so this is hygiene rather than a live bug; but the marker stops being
  # true the moment the count goes back up and the seeding loop finds a directory
  # that already claims to be ready. It is also a full duplicate cache tree per
  # retired slot, on the disk the hydrate reserves space on.
  #
  # Bounded by what is THERE, not by a guess at the old count: the previous value
  # of `ci-slots` is not recorded anywhere on this host, so the sweep reads the
  # directory. Only names that are entirely digits are considered, and only ones
  # above $SLOTS are removed — anything else in $CACHE_SLOTS was not put there by
  # this function and is not this function's to delete.
  local d idx
  for d in "$CACHE_SLOTS"/*; do
    [ -d "$d" ] || continue
    idx=${d##*/}
    case "$idx" in ''|*[!0-9]*) continue ;; esac
    [ "$idx" -gt "$SLOTS" ] || continue
    # if/else and not `&& … || …`: the second form runs the failure branch when
    # the LOG fails, which would report a removal that succeeded as one that did
    # not — and the log is the only record this sweep leaves.
    if rm -rf "$d"; then
      log "slot $idx: retired (this host now has $SLOTS), its cache copy removed"
    else
      log "slot $idx: retired, but its cache copy could not be removed"
    fi
  done

  local i
  for i in $(seq 1 "$SLOTS"); do
    seed_slot_cache "$i" || log "slot $i: could not seed its cache — it will run cold"
  done
  log "dependency cache seeded for $SLOTS slot(s) from $CACHE_MASTER (${#CACHE_DIRS[@]} tool caches, read-only master)"
}

# The systemd `Environment=` lines that point slot $1's build tools at its own
# cache.
#
# Every entry below is the variable the tool's own documentation names, and the
# list is deliberately shorter than "every cache a CI host has". Two are EXCLUDED
# on purpose, and each exclusion is a bug avoided rather than an oversight:
#
#   * GOCACHE (Go's BUILD cache) — golang/go#43645: concurrent builds sharing one
#     GOCACHE is not safe. GOMODCACHE, the downloaded-module cache, is a
#     different directory and is the one worth sharing, so only that is set.
#   * RUNNER_TOOL_CACHE / AGENT_TOOLSDIRECTORY — set, but NOT from here. They are
#     emitted by tool_cache_env() instead, off a separate `.tools-ready` marker,
#     and the split is not tidiness: the tool cache is seeded from a different
#     master by different code, and a dependency-cache seeding that failed must
#     not take the tool cache's variables down with it, or the reverse.
#
#     The reason they were absent ENTIRELY until then is still true, and it is
#     still the reason this cache is per-slot rather than one shared directory:
#     the tool-cache library has no locking (actions/toolkit#804 — two jobs
#     extracting a JDK into one directory fail with "cannot remove ...: Directory
#     not empty"), and the setup-* actions treat the tool cache as a place they
#     OWN, write and prune. A read-only shared directory would also turn every
#     cache MISS into an EACCES — a repository pinning a runtime this image did
#     not bake would stop building rather than fall back to a download — and would
#     break `npm i -g`, which writes inside the runtime's own tree. So each slot
#     gets its own writable copy, exactly as it does for every dependency cache
#     above, and the only thing shared is the immutable archive it came from.
#
# GOFLAGS=-modcacherw is deliberately NOT set. Go writes its module cache
# read-only by design so that a build cannot edit a dependency after go.sum
# verified the zip it came from — the extracted tree is never re-hashed, which is
# why `go mod verify` exists as a separate command. In a tree shared by several
# uids that read-only mode was the only thing standing between a hostile
# co-tenant and an in-place edit of a module another slot compiles. Per-slot
# caches make Go's own default both safe and sufficient, so the default stays.
share_env() {
  # What this slot's FAIR SHARE of the host is, published so a job can size
  # itself to the machine it is actually on.
  #
  # `nproc` inside a slot reports the whole host — 16 on an n2-standard-16 —
  # because slots are separated by user, network namespace and dockerd, and not
  # by CPU. That is deliberate: a hard CPUQuota would stop a lone job from using
  # an otherwise idle host, and this pool exists to make jobs fast. The cost is
  # that every tool which sizes a worker pool from `nproc` believes it owns the
  # machine, and K of them believe it at the same time.
  #
  # Measured on the IntegrateIT pool, 2026-08-22: 4 slots on 16 vCPU, each test
  # job budgeting 2 packages x 6 workers because its workflow reasoned from
  # `nproc` and a comment that still said "one CI job per VM". Up to 48 test
  # workers on 16 vCPU, plus four Postgres service containers — 3x
  # oversubscribed, which is the shape that produces timeouts a re-run "fixes".
  #
  # So the host states the share and the job obeys it. Contention between slots
  # stays on the kernel's fair scheduler, where a slot that is alone still gets
  # everything; what changes is that a slot which is NOT alone no longer plans
  # as though it were.
  local cpus mem_kb
  cpus=$(nproc)
  mem_kb=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
  cat <<EOF
Environment=CI_SLOT_VCPUS=$(( cpus / SLOTS > 0 ? cpus / SLOTS : 1 ))
Environment=CI_SLOT_MEM_MB=$(( mem_kb / 1024 / SLOTS ))
Environment=CI_HOST_VCPUS=$cpus
Environment=CI_HOST_SLOTS=$SLOTS
Environment=CI_HOST_BACKGROUND_SLOTS=$BACKGROUND_SLOTS
EOF
}

cache_env() {
  local idx="$1" c="$CACHE_SLOTS/$1"
  # The marker, not the directory. $c is created by the FIRST line of
  # seed_slot_cache and the marker by its last, so testing the directory would
  # emit all eleven variables for a seeding run that failed half way — pointing a
  # tool at a directory that is absent, or present with the wrong owner, which is
  # a hard per-job failure rather than the cache miss this layer promises.
  #
  # TF_PLUGIN_CACHE_DIR, the last line of the block below. Explained HERE, in
  # shell comments, and not beside it: the block is an UNQUOTED heredoc, so a
  # backtick or $( in a comment inside it is a command substitution run as
  # root at boot.
  #
  # Terraform's provider plugin cache. Without it every `terraform init` fetches
  # each provider from releases.hashicorp.com, and on the egress side that was
  # about a quarter of all non-Google ingress through the runners' Cloud NAT
  # (VPC flow logs, 2026-12-08/09). Hosts serve many jobs each, so a cache that
  # lives as long as the host makes repeat inits hit it. Per-slot like everything
  # else here: Terraform says outright that the cache "is not guaranteed to be
  # concurrency safe", and a slot runs one job at a time. A job that runs several
  # `terraform init`s in PARALLEL inside itself is the one case this does not
  # cover; such a job should unset the variable for those inits.
  #
  # A cache entry is used only if it matches an h1: hash in the configuration's
  # .terraform.lock.hcl. A lock holding only zh: hashes does NOT fail: measured on
  # Terraform 1.15.2, 2026-12-09, init skips the cache entry, downloads the
  # provider as it would without a cache, and exits 0, in normal and
  # -lockfile=readonly modes alike. Such a repository gets no hit, and no harm.
  # The fix for the missing hit is on the consumer's side: lock the platform this
  # fleet runs, `terraform providers lock -platform=linux_amd64`, which adds the h1:
  # hash the cache is checked against.
  #
  # TF_PLUGIN_CACHE_MAY_BREAK_DEPENDENCY_LOCK_FILE is deliberately NOT set. It does
  # not rescue the zh:-only case, it BREAKS it: the same test with it set fails
  # init with "doesn't match any of the checksums recorded in the dependency lock
  # file". And for a lock with no entry at all it would record only the cached
  # package's hash, which is a lock file other platforms then cannot use. The
  # h1: check is also what makes this cache safe to keep: a provider binary in it
  # runs only if it matches the hash the repository committed.
  [ -f "$c/.ready" ] || return 0
  cat <<EOF
# npm reads any config key from a matching npm_config_* variable.
Environment=npm_config_cache=$c/npm
Environment=YARN_CACHE_FOLDER=$c/yarn
# BOTH spellings, because the supported one changed: pnpm 11 reads
# pnpm_config_store_dir and silently IGNORES the npm_config_ form it honoured
# before — silently, meaning a single-spelling guess looks like it worked and
# quietly stores nothing where we asked. Repositories pin their own pnpm, so
# this host cannot assume which side of that change it is serving. The store also
# has to sit on the same filesystem as the workspace or pnpm degrades from
# hardlinking to copying without saying so; /var/lib and the slot work trees are
# both on the boot disk, which is also why this is not an overlay mount.
Environment=pnpm_config_store_dir=$c/pnpm-store
Environment=npm_config_store_dir=$c/pnpm-store
Environment=GOMODCACHE=$c/go-mod
Environment=PIP_CACHE_DIR=$c/pip
Environment=UV_CACHE_DIR=$c/uv
# Maven has no environment variable for the local repository; the system property
# is the supported route, and MAVEN_ARGS is how you deliver one from the
# environment (Maven 3.9.0 and later). A repository that sets its own MAVEN_ARGS
# overrides this, which is the correct precedence.
Environment=MAVEN_ARGS=-Dmaven.repo.local=$c/m2
Environment=NUGET_PACKAGES=$c/nuget
Environment=COMPOSER_CACHE_DIR=$c/composer
Environment=TF_PLUGIN_CACHE_DIR=$c/terraform-plugins
EOF
}

# --- slots --------------------------------------------------------------------
#
# One agent per slot, each as its own USER, in its own directory, with its own
# work folder and its own container daemon, so K jobs on this host collide in
# nothing they can observe. They DO share the image's read-only caches by design
# — that sharing is the speed-up — which is exactly why a pool serves one
# repository only (see README.md, isolation rules).

# bind_slot <idx> <repo> -- a UTILITY host's slot belongs to one repository
# (#1635), and the next one must find NOTHING the last one left. The binding
# file records which repository the slot's home, _work, daemon data root and
# cache were built for; when the metadata names another one -- or the file is
# absent, because nothing proves what the slot last served -- everything that
# repository could have written is destroyed before the slot provisions again:
# the home, _work and its reset hold, the per-slot state (the daemon data root
# among it, with every image and volume), the slot's cache copy, and the runner
# it registered, withdrawn from the OLD repository so it cannot be handed a job
# there by a slot now serving another. Only then is the new binding written, so
# a wipe that dies half way is redone on the next boot rather than trusted.
#
# Root-only state (0700), out of every slot's reach: a slot that could rewrite
# its own binding could keep its predecessor's tree. Pool hosts never call this.
bind_slot() { # <idx> <repo>
  local idx="$1" repo="$2" f old="" oldid="" u uid d
  [ -n "$repo" ] || { log "slot $idx: bind_slot was not told which repository"; return 1; }
  f="$SLOT_BINDING_DIR/$idx"
  install -d -o root -g root -m 0700 "$SLOT_BINDING_DIR" || return 1
  [ -f "$f" ] && old=$(head -n1 "$f")
  [ "$old" = "$repo" ] && return 0
  u=$(slot_user "$idx")
  log "slot $idx: bound to '$(safe_for_log "${old:-nothing recorded}")', now '$repo' -- wiping the slot before it registers"
  # Nothing of the slot may run while its tree is removed.
  systemctl stop "ci-slot-loop@$idx.service" "ci-runner@$idx.service" "ci-dockerd@$idx.service" \
    >>/var/log/ci-host.log 2>&1 || true
  if uid=$(id -u "$u" 2>/dev/null); then
    systemctl stop "user@$uid.service" >>/var/log/ci-host.log 2>&1 || true
    pkill -KILL -u "$u" 2>/dev/null || true
  fi
  # The runner the slot held, withdrawn from the repository that registered it.
  # A 404 is success (delete_runner): an ephemeral runner may already be gone.
  if [ -n "$old" ] && [ -f "$f.runner" ]; then
    oldid=$(head -n1 "$f.runner")
    case "$old" in *[!A-Za-z0-9_.-]*) log "slot $idx: recorded repository is malformed -- not trusting it"; return 1 ;; esac
    case "$oldid" in
      '' | *[!0-9]*) log "slot $idx: recorded runner id is malformed -- not trusting it"; return 1 ;;
    esac
    delete_runner "$oldid" "$old" || {
      log "slot $idx: could not withdraw runner $oldid from $old -- not rebinding"
      return 1
    }
  fi
  for d in "$SLOT_ROOT/$idx" "$SLOT_ROOT/.reset/$idx" "$SLOT_STATE/$idx" "$CACHE_SLOTS/$idx" "$SLOT_HOME_BASE/$u"; do
    rm -rf --one-file-system -- "$d" || { log "slot $idx: could not remove $d -- not rebinding"; return 1; }
  done
  # provision_slot_user chowns the home rather than creating it (useradd -m
  # only runs for a new account), so an existing account gets an empty one back.
  if id "$u" >/dev/null 2>&1; then
    install -d -o "$u" -g "$u" -m 0750 "$SLOT_HOME_BASE/$u" || return 1
  fi
  rm -f -- "$f.runner"
  printf '%s\n' "$repo" >"$f.tmp" && mv -f "$f.tmp" "$f" || return 1
  log "slot $idx: wiped and bound to $repo"
}

# The Linux account and the subordinate uid/gid range its rootless daemon needs.
# Without a subuid/subgid range `dockerd-rootless.sh` cannot create a user
# namespace and refuses to start, which is the whole isolation.
provision_slot_user() {
  local idx="$1" u base
  u=$(slot_user "$idx")

  if ! id "$u" >/dev/null 2>&1; then
    # --user-group, not the distro default: ci-dockerd@.service runs as
    # User=ci-s%i Group=ci-s%i, and on an image whose /etc/login.defs sets
    # USERGROUPS_ENAB no the slot would land in the shared `users` group and the
    # unit would fail on an unknown group.
    useradd -m --user-group -s /bin/bash "$u" || return 1
  fi
  # No shared supplementary group. A slot user belongs to nothing but its own
  # single-member group: the dependency cache is delivered as a per-slot COPY
  # (see "the dependency cache" above) rather than as one tree several uids can
  # write, so there is nothing left for a group like `ci` to grant — and a group
  # that grants nothing is just a boundary waiting to be widened by accident.
  # Enforce the mode rather than inherit it. HOME_MODE / UMASK in login.defs
  # decides what `useradd -m` creates, and a 0755 home is exactly the sibling
  # readability this split exists to remove — an unenforced comment is not an
  # isolation boundary.
  getent group "$u" >/dev/null || return 1
  # The primary group must be this slot's OWN single-member group, asserted and
  # not assumed. Everything above only creates the account when it is absent, so
  # an image that ships a pre-made ci-sN — or a future path that creates one
  # differently — could hand this slot a primary group it SHARES with the other
  # slots, and then every "group" permission in this script means "all slots"
  # instead of "nobody but me". That reading applies to the slot's own home and
  # to its agent credentials, so it is a silent collapse of the whole per-slot
  # boundary. Fail the slot rather than run it with the boundary gone.
  [ "$(id -gn "$u")" = "$u" ] || {
    log "slot $idx: primary group of $u is not $u — refusing to provision it"
    return 1
  }
  chown "$u:$u" "/home/$u" || return 1
  chmod 0750 "/home/$u" || return 1

  # useradd normally allocates these; allocate explicitly when it did not, well
  # clear of its default 100000 base so the two schemes cannot overlap.
  base=$((500000 + idx * 65536))
  grep -q "^$u:" /etc/subuid || printf '%s:%d:65536\n' "$u" "$base" >>/etc/subuid
  grep -q "^$u:" /etc/subgid || printf '%s:%d:65536\n' "$u" "$base" >>/etc/subgid

  # The slot never logs in, so without lingering it has no user systemd manager
  # and no user D-Bus. runc — the thing that actually creates a container — asks
  # systemd for a scope with `Slice=user.slice`; with no user manager to ask it
  # falls through to the SYSTEM manager, which refuses an unprivileged caller
  # with "Interactive authentication required". Image builds keep working
  # (buildkit needs no scope) and starting a container does not, which is how
  # this survived a boot probe that only asked the daemon whether it was up.
  loginctl enable-linger "$u" || return 1

  # Root-owned per-slot state, and the single leaf inside it the slot may write:
  # its daemon's data root. Root owns the directory ABOVE that leaf, so a slot
  # cannot create, rename or replace a name there — the same namespace-ownership
  # rule the cache tree follows, and here it is what stops a slot from forging
  # the `clean` marker that decides whether its next job is allowed to run.
  install -d -o root -g root -m 0755 "$SLOT_STATE" || return 1
  install -d -o root -g root -m 0755 "$SLOT_STATE/$idx" || return 1
  # The slot lingers, recorded where the slot cannot reach it: every reset from
  # here on brings the user manager back if it has stopped (#1622). Not the
  # linger flag itself -- losing that is one of the ways the manager goes.
  : >"$SLOT_STATE/$idx/lingers" || return 1
  # Where slot-reset.sh holds _work while it empties it. Root-owned and 0700 on
  # both levels, because the whole point is a directory the slot cannot create a
  # name in while root is walking one.
  install -d -o root -g root -m 0700 "$SLOT_ROOT/.reset" || return 1
  install -d -o root -g root -m 0700 "$SLOT_ROOT/.reset/$idx" || return 1
  install -d -o "$u" -g "$u" -m 0700 "$SLOT_STATE/$idx/docker" || return 1

  # The home's CONTENT — the registry credential helpers and the daemon's mtu
  # config among it — comes from $SLOT_TEMPLATE, laid down by the same code that
  # will lay it down again between every pair of jobs. Writing it here a second
  # way is exactly how "a fresh slot" and "a reset slot" drift apart, and a drift
  # in this direction is silent: the first job on a host would see a file no
  # later job on that host ever sees again.
  #
  # Fails the slot: a home that is not in the state the template describes is a
  # home nobody can describe, and the next thing to happen to it is an agent
  # being registered against it.
  #
  # Never under a live agent, and there cannot be one here: agent units are not
  # enabled and only the slot loop starts one (#1481), and the loops start at
  # the end of main(), after every slot has been provisioned.
  /opt/ci/job-hooks/slot-reset.sh boot "$idx" || return 1
}

# --- per-slot network namespace ----------------------------------------------
#
# THE FAULT (IntegrateIT #7749, four shards failing together on consecutive runs):
#   Error response from daemon: failed to set up container networking: driver
#   failed programming external connectivity ... error while calling RootlessKit
#   PortManager.AddPort(): listen tcp4 0.0.0.0:32768: bind: address already in use
#
# A service container with an unspecified host port (`ports: - 5432`, which is
# what actions/runner emits for every `services:` block) makes the daemon pick a
# host port from /proc/sys/net/ipv4/ip_local_port_range, and RootlessKit then
# binds THAT NUMBER so the job can reach it on localhost. Every slot's daemon
# reads the same range and picks the same first free port — 32768 — so the
# collision is near-deterministic rather than a race that is rarely lost.
#
# It cannot be fixed by giving each slot a slice of the range, which is what
# v4.5.x tried twice and what a host proved wrong both times:
#   * docker's rootlesskit is started with `--detach-netns`, so the DAEMON stays
#     in the HOST network namespace and only containers get the detached one.
#     There is no per-slot netns whose ip_local_port_range could differ.
#   * /proc inside the slot is the host's procfs, propagated (`master:`), so the
#     sysctl a shim reads and writes is the HOST's — the write is refused
#     (EACCES) and a successful one would have repartitioned the whole host.
#   * Bind-mounting a doctored file over /proc/sys/net/ipv4/ip_local_port_range
#     DOES change what the daemon reads, and breaks every container on the host:
#     a partially-covered procfs is no longer "fully visible", so runc's own
#     `mount proc` fails with EPERM ("error mounting \"proc\" to rootfs").
#   * The value is not read once at daemon start either, so staging the host
#     sysctl around each start does nothing. Measured on a live host.
#
# So the slots get a real network namespace each, and the collision stops being
# possible rather than being made unlikely: port 32768 in slot 1's netns and
# port 32768 in slot 2's netns are different sockets. It also fixes the case a
# range partition never could — two slots publishing the same FIXED host port,
# which any workflow with `ports: - 5432:5432` does.
#
# Each namespace is a /30 veth to the host, NAT'd out of the primary interface.
# The job reaches its service containers on localhost, exactly as before, because
# the agent runs in the same namespace as its daemon.
slot_netns()  { printf 'ci-s%s' "$1"; }          # namespace name
slot_veth()   { printf 'cis%s' "$1"; }           # host-side interface (<=15 chars)
slot_gw_ip()  { printf '10.99.%s.1' "$1"; }      # host end of the /30
slot_ns_ip()  { printf '10.99.%s.2' "$1"; }      # slot end of the /30

# The interface the default route leaves by, and its MTU. Both are read rather
# than assumed: interface naming differs between images (ens4/eth0) and a veth
# with the wrong MTU black-holes large TLS records instead of failing cleanly.
primary_if()  { ip -o route get 8.8.8.8 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1; }
primary_mtu() { cat "/sys/class/net/$(primary_if)/mtu" 2>/dev/null || echo 1460; }
primary_addr() { ip -o -4 addr show dev "$(primary_if)" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1; }

# The name every DNS probe on this host asks for, and it is deliberately NOT
# metadata.google.internal.
#
# The GCE image ships `169.254.169.254 metadata.google.internal metadata` in
# /etc/hosts, so `getent` answers that name out of the files database without
# ever sending a packet. Both probes in slot_runtime_usable() used it, which
# made them pass on a host where DNS was comprehensively broken — proved live
# on ci-runner-host-specaria-f58b (#497): the unit-view probe returned success
# while the same probe for any other name failed. A gate that cannot fail is
# not a gate, and this one had been green for the four days the host had been
# handing back "lookup … on 127.0.0.53:53: connection refused" to jobs.
#
# A public name is the point: it can only be answered by the VPC resolver, so
# it exercises the resolv.conf, the FORWARD policy and the resolver together.
DNS_PROBE_NAME="oauth2.googleapis.com"

# Every process on this host must resolve through the VPC resolver, including
# the ones that do NOT inherit a unit's mount namespace.
#
# The units that join a slot namespace bind /etc/netns/<ns>/resolv.conf over
# /etc/resolv.conf (see start_slot_dockerd), and for the agent that is enough.
# It is not enough for the daemon. `ci-dockerd@` execs dockerd-rootless.sh,
# which runs under `rootlesskit --copy-up=/etc --copy-up=/run` (both, in
# upstream's script; the /run one is there so the daemon can create
# /run/docker). The /etc one is what matters here: it replaces /etc with a
# tmpfs copy inside its own mount namespace, and on Ubuntu /etc/resolv.conf is
# a SYMLINK to ../run/systemd/resolve/stub-resolv.conf. The copy-up reproduces
# the symlink, the symlink re-resolves to the stub, and the daemon is back on
# 127.0.0.53 — an address where systemd-resolved listens in the HOST network
# namespace and nowhere else. In the slot's namespace nothing listens there at
# all, so the daemon's own registry client fails every lookup it makes.
#
# That fault is invisible until a build has to pull: an image already in the
# slot's local cache needs no resolution, so what it looks like from GitHub is
# one job out of a matrix failing on "failed to resolve source metadata for
# docker.io/docker/dockerfile:1.7", on a different slot each time, retried away
# as a flaky registry (#497 — six attempts on Specaria-Platform#3543, each
# failing a different service).
#
# So the fix is not to defend the bind mount — RootlessKit is entitled to its
# own /etc — but to remove the symlink it reproduces. With a regular file here
# there is no indirection to survive, and no path by which any process on this
# host arrives at 127.0.0.53. Nothing is lost: every slot already bypasses
# systemd-resolved by design, so the stub was serving this host and nothing
# else.
#
# `--dns` in the slot's daemon.json is NOT an alternative. It sets what
# CONTAINERS are handed; the failing lookup is the daemon's own.
normalize_host_resolver() {
  local search

  # Idempotent, and quiet on a host that is already correct: a re-run of this
  # script must not rewrite a file every service is reading.
  if [ ! -L /etc/resolv.conf ] \
    && grep -q '^nameserver 169\.254\.169\.254$' /etc/resolv.conf 2>/dev/null; then
    return 0
  fi

  # Carried over rather than reconstructed. The search list is what makes
  # `curl http://<short-name>` work between hosts, and it is also what
  # setup_slot_netns copies into each namespace's resolv.conf.
  search=$(sed -n 's/^search /search /p' /etc/resolv.conf 2>/dev/null | head -1)

  # Written beside and moved into place: a truncate-then-write leaves a window
  # in which /etc/resolv.conf is empty, and anything resolving in that window
  # fails for a reason that will never be reproducible.
  {
    printf 'nameserver 169.254.169.254\n'
    [ -z "$search" ] || printf '%s\n' "$search"
    printf 'options timeout:2 attempts:3\n'
  } >/etc/resolv.conf.ci-new || return 1
  chmod 0644 /etc/resolv.conf.ci-new || return 1
  mv -f /etc/resolv.conf.ci-new /etc/resolv.conf || return 1

  log "host resolver pinned to the VPC resolver (/etc/resolv.conf is now a regular file)"
}

# The shared-infrastructure port band. Slot <idx> owns 100 host ports and no
# other slot owns any of them, so two slots publishing the "same" service never
# collide -- the collision setup_slot_netns exists for, restated at the level a
# sibling slot and a Windows host can both address.
#
# Derived from $SLOTS, never from a hardcoded four. Slot indices here start at
# ONE (seq 1 "$SLOTS"), so the lowest band is 35100 and the whole span is
# `slot_band_min 1` .. `slot_band_max $SLOTS`. The span is computed from these
# two functions rather than restated as a formula: a firewall range and a DNAT
# range that disagree fail as "the connection hangs", which is unreadable.
CI_BAND_BASE=35000
CI_BAND_WIDTH=100
slot_band_min() { printf '%s' "$(( CI_BAND_BASE + $1 * CI_BAND_WIDTH ))"; }
slot_band_max() { printf '%s' "$(( CI_BAND_BASE + $1 * CI_BAND_WIDTH + CI_BAND_WIDTH - 1 ))"; }

# Host-side plumbing shared by every slot namespace: forwarding, NAT, and the
# metadata policy for namespaced traffic.
#
# The per-uid OUTPUT fence in fence_metadata() no longer sees a slot's packets —
# they arrive on a veth and are FORWARDED, not originated locally — so the same
# policy is restated here for the 10.99.0.0/16 supernet: DNS to 169.254.169.254
# is allowed (it is also the VPC resolver, and a container's only nameserver),
# everything else to that address is rejected. Fails CLOSED with the fence.
setup_slot_networking() {
  local ifc md_ip="169.254.169.254"
  ifc=$(primary_if)
  [ -n "$ifc" ] || { log "no default route — cannot NAT slot namespaces"; return 1; }

  sysctl -qw net.ipv4.ip_forward=1 || return 1

  # THE BAND IS RESERVED FROM THE EPHEMERAL RANGE, and this is not tidiness.
  # `ip_local_port_range` starts at 32768 on every stock kernel, so the whole
  # band sits inside it: any outbound socket the host opens -- the runner
  # agent's long poll to GitHub, a registry pull, the ops agent -- can be handed
  # 35142 by the kernel and hold it. The next slot to publish a service on that
  # port then fails to bind, in a job that did nothing wrong, on a host that
  # looks healthy, and the failure moves to a different port on every boot.
  #
  # `ip_local_reserved_ports` is the kernel's answer: a port listed there is
  # never handed out as ephemeral, while an explicit bind() to it still works --
  # exactly the split this needs, since a band port is only ever bound
  # deliberately. Set for the whole band at once, from the same two constants
  # the DNAT and the firewall rule use.
  #
  # Merged with whatever is already reserved rather than overwritten: the value
  # is one host-wide list, and stamping our band over someone else's reservation
  # would hand THEM the intermittent bind failure.
  #
  # A failure here is logged and not fatal. The band still works; it is the rare
  # collision that comes back, and refusing to bring the host up over it would
  # trade an occasional flake for a pool that does not start.
  #
  # A UTILITY host (#1635) publishes no band at all: its slots belong to
  # different repositories, and the band exists so that sibling slots of ONE
  # repository can share a service. No reservation, no forward accept here, and
  # no DNAT or hairpin in setup_slot_netns -- one repository's slot has nothing
  # to reach on another's.
  local band_lo band_hi reserved want
  band_lo=$(slot_band_min 1); band_hi=$(slot_band_max "$SLOTS")
  want="$band_lo-$band_hi"
  reserved=$(tr -d ' ' < /proc/sys/net/ipv4/ip_local_reserved_ports 2>/dev/null)
  [ "$UTILITY" = true ] || case ",$reserved," in
    *",$want,"*) : ;;
    *)
      sysctl -qw "net.ipv4.ip_local_reserved_ports=${reserved:+$reserved,}$want" ||
        log "could not reserve $want from the ephemeral port range -- a host socket may take a band port and a slot's service will then fail to bind"
      ;;
  esac

  # The band's forward allow, scoped to what the DNAT actually produced.
  #
  # A sibling slot's packet to the host address is DNATed in PREROUTING and then
  # traverses FORWARD from its own cis<N> to the owner's veth. Today the broad
  # per-veth accepts in setup_slot_netns already permit that, but those accepts
  # are what #249 removes, and this path must survive their removal -- so the
  # band states its own case rather than living on someone else's rule.
  #
  # Original-destination matching is the point: --ctorigdst/--ctorigdstport
  # admit precisely the traffic that entered through a band DNAT, and nothing a
  # slot addressed to a sibling's 10.99.<n>.2 directly.
  #
  # `-p tcp` because the DNAT that produces this traffic is `-p tcp`, and
  # `--ctorigdstport` alone does not imply a protocol -- it matches the port
  # field of whatever the conntrack entry holds. Without it the accept was wider
  # than the rule it mirrors, admitting forwarded UDP to a band port that no
  # DNAT on this host could have created. When #249 lands, its
  # reject goes BELOW these two and its acceptance criterion becomes "a sibling
  # reaches the band, and reaches nothing else".
  #
  # APPENDED, never inserted, for the same reason the per-veth accepts are: an
  # insert would land above the metadata REJECT below and hand a slot the host's
  # identity back.
  local baddr bspan_min bspan_max
  baddr=$(primary_addr)
  bspan_min=$(slot_band_min 1); bspan_max=$(slot_band_max "$SLOTS")
  if [ "$UTILITY" = true ]; then
    log "utility host -- no shared-infrastructure band"
  elif [ -n "$baddr" ]; then
    iptables -w -C FORWARD -p tcp -m conntrack --ctstate DNAT --ctorigdst "$baddr" \
      --ctorigdstport "$bspan_min:$bspan_max" -j ACCEPT 2>/dev/null \
      || iptables -w -A FORWARD -p tcp -m conntrack --ctstate DNAT --ctorigdst "$baddr" \
        --ctorigdstport "$bspan_min:$bspan_max" -j ACCEPT || return 1
    iptables -w -C FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null \
      || iptables -w -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT || return 1
  else
    log "no primary address -- shared-infrastructure band not forwarded"
  fi

  # #249: no slot reaches a sibling slot's address directly. On EVERY host, pool
  # included: the band accept and ESTABLISHED,RELATED above are matched first,
  # so a band DNAT (hairpin included) and every reply still pass; a slot's own
  # gateway (10.99.<n>.1) is INPUT, not FORWARD, so the broker, the cache and
  # DNS are untouched. What this drops is exactly one slot opening a connection
  # to another's 10.99.<m>.2 -- on a utility host, one repository's job reaching
  # another's. It must sit ABOVE the per-veth accepts (setup_slot_netns), which
  # would otherwise admit it: inserted before the first one when they already
  # exist (a re-run), appended when they do not yet (they are appended after).
  local below
  if ! iptables -w -C FORWARD -s 10.99.0.0/16 -d 10.99.0.0/16 -j DROP 2>/dev/null; then
    below=$(iptables -w -S FORWARD 2>/dev/null |
      awk '/^-A FORWARD / {n++} /^-A FORWARD -[io] cis[0-9]+ -j ACCEPT$/ {print n; exit}')
    if [ -n "$below" ]; then
      iptables -w -I FORWARD "$below" -s 10.99.0.0/16 -d 10.99.0.0/16 -j DROP || return 1
    else
      iptables -w -A FORWARD -s 10.99.0.0/16 -d 10.99.0.0/16 -j DROP || return 1
    fi
  fi

  iptables -w -t nat -C POSTROUTING -s 10.99.0.0/16 -o "$ifc" -j MASQUERADE 2>/dev/null \
    || iptables -w -t nat -A POSTROUTING -s 10.99.0.0/16 -o "$ifc" -j MASQUERADE \
    || return 1

  # ORDER IS THE POLICY. Every insert goes to position 1, so the LAST insert is
  # the FIRST rule matched: the blanket REJECT is installed first and the two DNS
  # exceptions are pushed in above it. Installing them the other way round leaves
  # the REJECT on top, which takes name resolution away from every slot — the
  # same fault fence_uid() documents, one chain over.
  iptables -w -C FORWARD -s 10.99.0.0/16 -d "$md_ip" -j REJECT 2>/dev/null \
    || iptables -w -I FORWARD 1 -s 10.99.0.0/16 -d "$md_ip" -j REJECT \
    || return 1
  local proto
  for proto in udp tcp; do
    iptables -w -C FORWARD -s 10.99.0.0/16 -d "$md_ip" -p "$proto" --dport 53 -j ACCEPT 2>/dev/null \
      || iptables -w -I FORWARD 1 -s 10.99.0.0/16 -d "$md_ip" -p "$proto" --dport 53 -j ACCEPT \
      || return 1
  done

  # The broker listens on every slot's gateway address (see start_job_broker),
  # which means it also listens on the VM's own address. Nothing outside this
  # host may reach it — it vends tokens.
  iptables -w -C INPUT -i "$ifc" -p tcp --dport "$BROKER_PORT" -j REJECT 2>/dev/null \
    || iptables -w -I INPUT 1 -i "$ifc" -p tcp --dport "$BROKER_PORT" -j REJECT \
    || return 1

  # The turbo cache listens on every slot gateway for the same reason, and so
  # also on the VM's own address. It vends no credential, but it does serve one
  # repository's build artifacts out of a bucket nothing off this host is
  # entitled to read — and it is added here, next to the broker's rule, so the
  # question "what does this host expose?" has one answer in one place.
  #
  # Unconditional on the port even when the layer is off: nothing listens then,
  # and a REJECT for a closed port costs nothing, whereas making the rule
  # conditional makes a host that later enables the layer depend on a reboot
  # ordering to be safe.
  iptables -w -C INPUT -i "$ifc" -p tcp --dport "$TURBO_PORT" -j REJECT 2>/dev/null \
    || iptables -w -I INPUT 1 -i "$ifc" -p tcp --dport "$TURBO_PORT" -j REJECT \
    || return 1
}

# Idempotent: a re-run of this script (or a slot restart) must find the
# namespace it already made rather than tear a running slot's networking down.
setup_slot_netns() { # <idx>
  local idx="$1" ns veth gw nsip mtu addr bmin bmax
  ns=$(slot_netns "$idx"); veth=$(slot_veth "$idx")
  gw=$(slot_gw_ip "$idx"); nsip=$(slot_ns_ip "$idx"); mtu=$(primary_mtu)
  addr=$(primary_addr); bmin=$(slot_band_min "$idx"); bmax=$(slot_band_max "$idx")

  ip netns list 2>/dev/null | awk '{print $1}' | grep -qx "$ns" || ip netns add "$ns" || return 1
  ip link show "$veth" >/dev/null 2>&1 \
    || ip link add "$veth" type veth peer name eth0 netns "$ns" || return 1

  ip addr replace "$gw/30" dev "$veth" || return 1
  ip link set "$veth" up mtu "$mtu" || return 1

  ip netns exec "$ns" ip link set lo up || return 1
  ip netns exec "$ns" ip link set eth0 up mtu "$mtu" || return 1
  ip netns exec "$ns" ip addr replace "$nsip/30" dev eth0 || return 1
  ip netns exec "$ns" ip route replace default via "$gw" || return 1

  # The namespace has no systemd-resolved, so the host's 127.0.0.53 stub is
  # meaningless in it: point it straight at the VPC resolver, which is the
  # address the metadata policy above allows port 53 to. Without this, name
  # resolution fails inside the slot and every checkout does too.
  mkdir -p "/etc/netns/$ns"
  {
    printf 'nameserver 169.254.169.254\n'
    sed -n 's/^search /search /p' /etc/resolv.conf
    printf 'options timeout:2 attempts:3\n'
  } >"/etc/netns/$ns/resolv.conf"

  # APPENDED, never inserted: an insert would land above the metadata REJECT that
  # setup_slot_networking put at the top of this chain and hand every slot the
  # host's identity back.
  iptables -w -C FORWARD -i "$veth" -j ACCEPT 2>/dev/null \
    || iptables -w -A FORWARD -i "$veth" -j ACCEPT || return 1
  iptables -w -C FORWARD -o "$veth" -j ACCEPT 2>/dev/null \
    || iptables -w -A FORWARD -o "$veth" -j ACCEPT || return 1

  # The band's DNAT: anything addressed to THIS HOST on slot <idx>'s 100 ports
  # is rewritten to the slot's namespace address.
  #
  # Matched on destination ADDRESS, not on `-i <primary_if>`. The main consumer
  # of this path is a sibling slot on the same host, whose packets arrive on
  # cis<N> and never on the primary interface; an input-interface match would
  # silently exclude the traffic the rule exists for, handing the Windows case a
  # working path and the same-host case a connection refused. Matching the
  # host's own address admits both and still declines anything not addressed
  # here.
  #
  # A host with no primary address is not a host that can serve a band, but it
  # is also not a reason to fail the slot: everything else about the slot works,
  # and a job that needs the band asserts CI_SHARED_INFRA_ADDR itself.
  #
  # A utility host (#1635) publishes no band -- see setup_slot_networking.
  if [ "$UTILITY" = true ]; then
    :
  elif [ -n "$addr" ]; then
    iptables -w -t nat -C PREROUTING -d "$addr" -p tcp --dport "$bmin:$bmax" \
      -j DNAT --to-destination "$nsip" 2>/dev/null \
      || iptables -w -t nat -A PREROUTING -d "$addr" -p tcp --dport "$bmin:$bmax" \
        -j DNAT --to-destination "$nsip" || return 1

    # ...AND THE HAIRPIN SNAT, which is what makes that DNAT usable from the
    # slot that owns the band -- the one slot for which it is otherwise broken.
    #
    # A consumer job in slot <idx> dialling the host address is not a special
    # case on the way IN: the packet leaves over cis<idx>, enters this namespace
    # as forwarded traffic, and the DNAT above rewrites it. It is a special case
    # on the way BACK. The destination it is rewritten to is 10.99.<idx>.2 --
    # the address the packet came FROM -- so it is routed straight back out
    # cis<idx> with source and destination equal. The slot drops it as a martian
    # (its own address arriving on an external interface), and had it not, the
    # reply would be namespace-local, never return through this host's
    # conntrack, and never be un-DNATed into something the client's socket
    # recognises. Either way the connection never completes: the consumer sits
    # until ITS OWN timeout, which is why this surfaces as a slow, intermittent
    # client-side timeout rather than a connection refused.
    #
    # The general egress MASQUERADE below does not cover it -- that one is
    # `-o $ifc`, and a hairpin leaves via the veth. This rule replaces the
    # source with the host end of the /30, so the service replies to the host,
    # the reply is un-SNATed and un-DNATed on the way back, and the socket sees
    # the address it dialled.
    #
    # Scoped to one slot's own /30 and its own band, so it can never touch a
    # sibling's traffic: a sibling reaching this band is `-s 10.99.<other>.2`
    # and keeps its real address.
    iptables -w -t nat -C POSTROUTING -s "$nsip" -d "$nsip" -p tcp \
      --dport "$bmin:$bmax" -j MASQUERADE 2>/dev/null \
      || iptables -w -t nat -A POSTROUTING -s "$nsip" -d "$nsip" -p tcp \
        --dport "$bmin:$bmax" -j MASQUERADE || return 1
  else
    log "slot $idx: no primary address -- shared-infrastructure band not published"
  fi
}

# One rootless dockerd per slot, as a system template unit rather than a user
# unit: a user unit needs a logind session (or lingering) to exist at boot, and
# `RuntimeDirectory=` gives the daemon the XDG_RUNTIME_DIR it wants without one.
install_dockerd_unit() {
  cat >/etc/systemd/system/ci-dockerd@.service <<'EOF'
[Unit]
Description=Rootless Docker daemon for CI slot %i
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ci-s%i
Group=ci-s%i
# /run/ci-s%i, owned by the slot user and mode 0700: this is where the daemon's
# socket lives, and the mode is what stops a sibling slot from connecting to it.
RuntimeDirectory=ci-s%i
RuntimeDirectoryMode=0700
Environment=HOME=/home/ci-s%i
Environment=XDG_RUNTIME_DIR=/run/ci-s%i
Environment=PATH=/usr/bin:/usr/sbin:/bin:/sbin
# A private /tmp, shared with this slot's runner agent and with nobody else.
# Slots are separate users on one host, and `/tmp` is the one directory they
# all still wrote to: a workflow step that names a fixed path there — and CI
# scripts name fixed paths there constantly — creates it under whichever slot
# ran first, and every later slot gets EACCES on a file it believes it owns.
# The failure reads as a repository bug ("Permission denied" on the repo's own
# scratch file) and moves between repositories with whichever slot got there
# first, so it is worth fixing on the host rather than in every workflow.
PrivateTmp=yes
# Hide every other uid's processes from this slot. Set here as well as on the
# agent because each unit gets its OWN mount namespace -- JoinsNamespaceOf
# shares the private /tmp and the network namespace, not the mount namespace;
# measured 2026-09-29, the runner, rootlesskit and dockerd each have a
# different one (#1395) -- so a setting on one side only reaches that side.
#
# Ignored with a warning by systemd older than 247, which is why it is not the
# argument for anything — it is the belt over the tokens already being out of
# argv, not a substitute for it.
#
# And the belt is OFF, because it cost more than it held. Hiding /proc/1 hides
# it from the runner too, and actions/runner reads /proc/1/cgroup to decide
# whether it is itself inside a container before it starts a job's service
# containers. It cannot, so it does not: every job with `services:` or
# `container:` died in 'Initialize containers' with
#
#   Could not find a part of the path '/proc/1/cgroup'.
#   Value cannot be null. (Parameter 'network')
#
# which on this repository is every test shard, because they all bring up
# Postgres that way. Measured 2026-08-23: hosts on the image carrying this
# setting failed those jobs outright while the previous generation passed them,
# so which host a job landed on decided whether CI could run at all.
#
# There is no narrower setting. hidepid=1 and ProtectProc=noaccess leave the pid
# listed and refuse the read ('Operation not permitted'), which fails the same
# way; gid= would hand the whole view back to the very accounts it is hiding
# things from. The security property this was doubling — the App JWT and the
# just-in-time runner config are not in argv at ALL — is unaffected and is what the
# self-test asserts. Do not re-add this without first showing a container job
# still initializes.
ProtectProc=default
# The data root is OUTSIDE the slot's home, which is what lets the home be
# emptied between jobs (#110) — and also what keeps a reset cheap: every image
# this host has warmed lives here and survives one.
#
# Passed explicitly rather than left to $XDG_DATA_HOME. dockerd-rootless.sh
# forwards its arguments to the daemon and sets no data root of its own, so
# without this dockerd falls back to $HOME/.local/share/docker — inside the tree
# the reset deletes, while the daemon still holds it open.
ExecStart=/usr/bin/dockerd-rootless.sh --data-root=/var/lib/ci-slot/%i/docker
# Rootless dockerd needs its own cgroup subtree to set any resource limit;
# without delegation it still runs, but every limit a job asks for is ignored.
Delegate=yes
Restart=always
RestartSec=5
# A job container must not outlive the daemon's stop by holding systemd open.
KillMode=mixed
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
EOF
}

# `docker info` answering means the DAEMON is up. It does not mean a job can
# start a container: both faults this function checks left `docker info`
# perfectly healthy and surfaced one layer up, as a failing build step.
#
# Deliberately does not start a container. That needs an image, so it would make
# every host boot depend on a registry — turning a registry hiccup into a fleet
# that refuses to register. These are the two host-side preconditions instead,
# and both are free.
slot_runtime_usable() { # <idx> <user>
  local idx="$1" u="$2" uid
  uid=$(id -u "$u") || return 1

  # The user manager, so runc can create its scope.
  if [ ! -S "/run/user/$uid/bus" ]; then
    log "slot $idx: no user D-Bus at /run/user/$uid/bus — no container could create its cgroup scope"
    return 1
  fi
  # …and the slice that scope goes in. A bus socket can outlive the manager
  # that served it; runc then fails on the missing directory (#1622).
  if [ -f /sys/fs/cgroup/cgroup.controllers ] &&
    [ ! -d "/sys/fs/cgroup/user.slice/user-$uid.slice/user@$uid.service" ]; then
    log "slot $idx: no user-$uid.slice/user@$uid.service cgroup — no container could create its cgroup scope"
    return 1
  fi

  # DNS as it will be seen by the job: from INSIDE the slot's namespace, where
  # the host's systemd-resolved stub does not exist and the only nameserver is
  # the VPC resolver the FORWARD policy allows port 53 to. Resolving as root in
  # the host namespace proves nothing about either.
  local ns; ns=$(slot_netns "$idx")
  if ! ip netns exec "$ns" getent ahostsv4 "$DNS_PROBE_NAME" >/dev/null 2>&1; then
    log "slot $idx: cannot resolve inside $ns — the metadata policy is blocking port 53, or /etc/netns/$ns/resolv.conf is wrong"
    return 1
  fi

  # …and again the way the UNITS see it. `ip netns exec` bind-mounts
  # /etc/netns/$ns/resolv.conf over /etc/resolv.conf; systemd does not, so the
  # probe above passes on a host where every service is resolving against a
  # 127.0.0.53 stub that is unreachable in this namespace. nsenter joins the
  # namespace WITHOUT that convenience, which is exactly the units' view.
  if ! nsenter --net="/run/netns/$ns" getent ahostsv4 "$DNS_PROBE_NAME" >/dev/null 2>&1; then
    log "slot $idx: services in $ns cannot resolve — the resolv.conf bind is missing from the unit drop-ins"
    return 1
  fi

  # The fence itself, proved from where job code runs rather than asserted: the
  # token endpoint must NOT answer in the slot's namespace. A slot that can read
  # it owns the fleet (#1958), so this is fatal, not a warning.
  if ip netns exec "$ns" curl -fsS --connect-timeout 5 -m 5 -H "Metadata-Flavor: Google" \
    "http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token" >/dev/null 2>&1; then
    log "slot $idx: the REAL metadata server answers inside $ns — refusing to serve jobs"
    return 1
  fi

  # …and the broker, which is the credential job code is supposed to get, must
  # answer on this slot's gateway address. Loopback is the namespace's OWN
  # loopback now, so 127.0.0.1 would reach nothing.
  if [ -n "$JOB_SA" ] && ! ip netns exec "$ns" curl -fsS --connect-timeout 5 -m 5 -H "Metadata-Flavor: Google" \
    "http://$(slot_gw_ip "$idx"):$BROKER_PORT/computeMetadata/v1/instance/service-accounts/default/token" >/dev/null 2>&1; then
    log "slot $idx: the job credential broker is unreachable from $ns at $(slot_gw_ip "$idx"):$BROKER_PORT"
    return 1
  fi
}

start_slot_dockerd() {
  local idx="$1" u i uid
  u=$(slot_user "$idx")
  uid=$(id -u "$u") || return 1

  # Written per slot with the RESOLVED uid rather than with the %U specifier:
  # the value is a path that has to exist, and a wrong-but-plausible one here
  # fails the way the fault above failed — at a job's first container, not at
  # boot. `dockerd-rootless.sh` passes this through to runc.
  mkdir -p "/etc/systemd/system/ci-dockerd@$idx.service.d"
  cat >"/etc/systemd/system/ci-dockerd@$idx.service.d/10-user-bus.conf" <<EOF
[Service]
Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus
EOF

  # The slot's own network namespace, created before the daemon that joins it.
  # This is what makes two slots' published ports independent; see
  # setup_slot_netns for why a shared netns could not be partitioned instead.
  setup_slot_netns "$idx" || { log "slot $idx: could not create network namespace"; return 1; }
  # BindReadOnlyPaths is NOT optional decoration. `/etc/netns/<ns>/resolv.conf`
  # is an `ip netns exec` convention — that tool bind-mounts it over
  # /etc/resolv.conf itself. systemd's NetworkNamespacePath= only joins the
  # namespace, so without this line the unit keeps reading the HOST's
  # /etc/resolv.conf, which names the systemd-resolved stub at 127.0.0.53 —
  # a loopback address that means nothing inside another namespace. Shipped
  # that way in v5.0.0: every slot registered and then sat in
  # "Runner connect error: Resource temporarily unavailable" (a DNS TRY_AGAIN
  # dressed as a socket error), while an `ip netns exec … curl` from the same
  # host resolved fine and made the fault look like anything but DNS.
  cat >"/etc/systemd/system/ci-dockerd@$idx.service.d/20-netns.conf" <<EOF
[Service]
NetworkNamespacePath=/run/netns/$(slot_netns "$idx")
BindReadOnlyPaths=/etc/netns/$(slot_netns "$idx")/resolv.conf:/etc/resolv.conf
EOF
  utility_unit_dropin "/etc/systemd/system/ci-dockerd@$idx.service.d" dockerd || return 1
  systemctl daemon-reload

  systemctl enable --now "ci-dockerd@$idx.service" >>/var/log/ci-host.log 2>&1 || return 1

  # Prove the daemon answers before the agent registers. A slot whose daemon is
  # down still takes jobs and fails each one at the first `docker` line, which
  # reads as a flaky repository rather than a broken host.
  for i in $(seq 1 30); do
    if sudo -u "$u" DOCKER_HOST="unix:///run/$u/docker.sock" docker info >/dev/null 2>&1; then
      slot_runtime_usable "$idx" "$u" || return 1
      # Read back where the daemon ACTUALLY landed rather than trusting the
      # drop-in. A daemon that silently stayed in the host namespace looks
      # perfectly healthy here and fails later, at some job's service container,
      # as "address already in use" — the exact fault this namespace removes.
      local dpid dns hostns
      dpid=$(pgrep -u "$u" -x dockerd | head -1)
      dns=$(readlink "/proc/$dpid/ns/net" 2>/dev/null)
      hostns=$(readlink /proc/1/ns/net 2>/dev/null)
      if [ -n "$dns" ] && [ "$dns" != "$hostns" ]; then
        log "slot $idx: daemon in network namespace $(slot_netns "$idx") ($dns)"
      else
        log "slot $idx: daemon is in the HOST network namespace — published ports will collide with a sibling slot"
        return 1
      fi
      # …and that the daemon can RESOLVE, asked from inside its own mount
      # namespace rather than from the unit's. Those are different namespaces:
      # dockerd-rootless.sh runs under `rootlesskit --copy-up=/etc
      # --copy-up=/run`, and the /etc one gives the daemon a private /etc that the drop-in's BindReadOnlyPaths
      # never reaches. Every probe above this line passes on a daemon pinned to
      # 127.0.0.53 — the two in slot_runtime_usable ask the unit's view, and
      # the namespace read just above asks about networking, not naming. This
      # is the only check that looks where #497 lives.
      if ! nsenter -t "$dpid" -m -n -- getent ahostsv4 "$DNS_PROBE_NAME" >/dev/null 2>&1; then
        log "slot $idx: the daemon cannot resolve $DNS_PROBE_NAME from its own mount namespace — every image pull it has to make will fail; see normalize_host_resolver"
        return 1
      fi
      log "slot $idx: rootless docker ready for $u"
      return 0
    fi
    sleep 2
  done
  log "slot $idx: rootless docker did not come up"
  return 1
}

# Load any container image archives the IMAGE baked into /opt/ci-images into
# this slot's rootless daemon.
#
# NOT the dependency cache. /opt/ci-cache is copied into a writable per-slot tree
# by design and documented as untrusted build input; what is read here is
# `docker load`ed into every slot
# on the host, so a job able to write it would be choosing the image every other
# slot runs. The two trees are siblings for that reason, and this one is
# root-owned.
#
# This exists because a pre-pulled image is per-DAEMON, and every slot runs its
# own rootless daemon with its own data root under the slot user's home. An
# image pulled at bake time lands in the build VM's root-owned /var/lib/docker
# and is invisible to all K of them — so the only way to bake a container image
# is to bake a FILE (docker save) and load it per slot, which is what this does.
#
# Deliberately generic: the host has no idea what is in the archives, and no
# tool is named here. A pool that wants an image warm supplies a warm-cache
# script that writes /opt/ci-images/*.tar[.gz]; a pool that does not gets no
# directory at all and pays nothing.
#
# /opt/ci-images is NOT under /opt/ci-cache, and that is the security boundary
# rather than a filing choice. The dependency cache is copied per slot so each
# can update its own, and everything in it is untrusted build input by design.
# These
# archives are not input: they are loaded into every slot's daemon at boot, so
# whoever can write one is running their image in every slot on the host for
# the rest of its life. Root-owned tree, root-owned parent, no group write.
#
# Backgrounded and never fatal, for two reasons. A multi-gigabyte load takes
# minutes, and blocking on it would keep the whole pool from registering while
# a job queue builds. And a corrupt or half-written archive must degrade to "the
# job pulls the image itself", which is merely slow — the alternative is a host
# that refuses to register over a CACHE, which is the same class of fault as
# making boot depend on a registry (see slot_runtime_usable).
#
# One load per SLOT, not one per host: the slot daemons have separate data
# roots, so there is nothing for them to share and each pays the cost in full.
# Measured single-threaded on a 4-vCPU host: ~53s to checksum and load a 942MB
# archive. K slots run that concurrently against one disk, so the last one
# finishes appreciably later than the first — that is accepted, not overlooked.
# It is affordable only because nothing waits on it: slots register and take
# jobs while these run in the background, and the first UI job to land before
# its slot finished loading just pulls the image itself.
# The identity of what boot put in this slot's image store, for #233.
#
# `docker load` is the only moment the host knows an image arrived from a source
# the host chose. Everything after it -- every tag in that store -- is a name a
# JOB may have created, and `docker run <name>` never contacts a registry when a
# local image by that name exists. So the ids loaded here are recorded, and the
# reset prunes any tag that is neither in this list nor carrying a registry
# digest of its own.
#
# The ids and not the names. A job can `docker tag` a baked NAME onto its own
# image, and a manifest of names would then bless exactly the substitution this
# is here to catch. An id is the content.
#
# Never fatal. A manifest that cannot be written leaves the prune trusting
# registry digests alone, which costs a re-pull of the baked images on the next
# job and breaks nothing.
record_baked_images() { # <idx> <slot user> <manifest path> <docker load output>
  local idx="$1" u="$2" f="$3" out="$4" ref id
  # Both forms docker prints: a tagged image gives `Loaded image: repo:tag`, an
  # untagged one gives `Loaded image ID: sha256:...`.
  printf '%s\n' "$out" |
    sed -n -e 's/^Loaded image ID: //p' -e 's/^Loaded image: //p' |
    while IFS= read -r ref; do
      [ -n "$ref" ] || continue
      id=$(sudo -u "$u" DOCKER_HOST="unix:///run/$u/docker.sock" \
             docker image inspect --format '{{.Id}}' -- "$ref" 2>/dev/null) || continue
      [ -n "$id" ] || continue
      printf '%s\n' "$id" >>"$f" ||
        log "slot $idx: could not record $ref in the baked-image manifest"
    done
}


load_baked_images() {
  local idx="$1" u; u=$(slot_user "$idx")
  local dir="/opt/ci-images"

  [ -d "$dir" ] || return 0
  # Nothing to do is the common case — most pools bake no images at all.
  local archives; archives=$(find "$dir" -maxdepth 1 -type f \( -name '*.tar' -o -name '*.tar.gz' \) 2>/dev/null)
  [ -n "$archives" ] || return 0

  (
    local a base manifest manifest_tmp
    # Built beside its destination and moved into place ONCE, at the end. A warm
    # reboot re-runs this while agents may already be executing jobs, and a
    # manifest that is empty for the minutes a multi-gigabyte load takes is a
    # manifest the reset would read as "nothing here was baked". Truncating in
    # place would open exactly that window; a rename does not.
    manifest="$SLOT_STATE/$idx/baked-images"
    manifest_tmp="$manifest.$$"
    : >"$manifest_tmp"
    chown root:root "$manifest_tmp"
    chmod 0644 "$manifest_tmp"
    printf '%s\n' "$archives" | while IFS= read -r a; do
      [ -n "$a" ] || continue
      base=$(basename "$a")

      # Verify against the digest recorded at bake time, when the archive was
      # last known-good. Defence in depth, not the primary control — the tree
      # is root-owned and unwritable by slots — but it is the half that still
      # holds if that ownership is ever widened, and it turns a truncated
      # archive into a clean skip.
      #
      # The line is selected by an EXACT filename field, not by searching for
      # the name anywhere in the file. `grep -F " $base"` would match the line
      # belonging to a DIFFERENT archive whose name merely contains this one —
      # `x.tar` matching the entry for `x.tar.gz` — and then `sha256sum -c`
      # would happily verify that other, legitimate file and report success,
      # loading the unchecked one. Character 67 is where sha256sum's name
      # field starts (64 hex digits + two separators).
      #
      # Fail closed: an archive with no line of its own, or with more than one,
      # is not loaded. Every archive this fleet bakes gets exactly one line, so
      # anything else is a tree nobody should be executing.
      local sums="$dir/SHA256SUMS" nmatch=0
      if [ -f "$sums" ]; then
        nmatch=$(awk -v f="$base" 'substr($0,1,64) ~ /^[0-9a-f]+$/ && substr($0,67)==f' "$sums" | wc -l)
      fi
      if [ "$nmatch" -ne 1 ]; then
        log "slot $idx: $base has no single checksum entry — NOT loading it; jobs will pull that image themselves"
        continue
      fi
      if ! ( cd "$dir" && awk -v f="$base" 'substr($0,1,64) ~ /^[0-9a-f]+$/ && substr($0,67)==f' SHA256SUMS \
               | sha256sum -c --status - ); then
        log "slot $idx: $base failed its checksum — NOT loading it; jobs will pull that image themselves"
        continue
      fi

      # `docker load` reads gzip transparently, so a warm script may save either
      # form; gzip trades boot CPU for image size and is the better default.
      #
      # `timeout` so a wedged load cannot hold this script open indefinitely —
      # main() waits for these before exiting, and an unbounded wait would keep
      # google-startup-scripts.service active forever.
      #
      # Generous on purpose. Nothing is waiting on this: the slots have already
      # registered and the host is taking jobs while these run, so the only
      # thing the ceiling bounds is how long a oneshot unit stays active. A
      # browser archive is multiple gigabytes and every slot loads its own copy
      # concurrently, so a tight ceiling would kill legitimate slow loads and
      # cost every job on the host the download this exists to avoid — trading
      # the whole feature for a tidier boot.
      #
      # shellcheck disable=SC2024  # the redirect is the shell's, and this shell
      # is root: a GCE startup script runs as root, which is also why every
      # other write to this log in this file is spelled the same way. `sudo`
      # here drops privilege for the daemon socket, it does not raise it.
      #
      # The output is CAPTURED rather than redirected, because it is the only
      # place the identity of what was just loaded appears. `docker load` names
      # each image it wrote (`Loaded image:` / `Loaded image ID:`), and that list
      # is what the per-slot boot manifest is built from -- see #233 and the tag
      # prune in slot-reset.sh. It still reaches the log, one line later.
      if out=$(timeout 1800 sudo -u "$u" DOCKER_HOST="unix:///run/$u/docker.sock" \
                 docker load -i "$a" 2>&1); then
        printf '%s\n' "$out" >>/var/log/ci-host.log
        log "slot $idx: loaded baked image archive $base"
        record_baked_images "$idx" "$u" "$manifest_tmp" "$out"
        # Whether loading it SAVED anything is a separate question from whether
        # it loaded. The runner pulls the job's `container:` image
        # unconditionally, and that pull only recognises these layers under the
        # containerd image store, which preserves registry blob digests across a
        # save/load round trip. Under the legacy graphdriver store every step
        # here still succeeds and the job re-downloads the image anyway.
        # The bake asserts the store on the BUILD VM; this records the one that
        # actually did the load, so a divergence is a line in this log rather
        # than an unexplained slowdown discovered months later.
        store=$(sudo -u "$u" DOCKER_HOST="unix:///run/$u/docker.sock" \
                  docker info --format '{{.DriverStatus}}' 2>/dev/null || true)
        case "$store" in
          *io.containerd.snapshotter.v1*)
            log "slot $idx: containerd image store — the job's own pull will be a no-op" ;;
          *)
            log "slot $idx: WARNING: image store is not containerd (${store:-unknown}) — the baked archive will NOT save the job's download" ;;
        esac
      else
        log "slot $idx: could not load $base — jobs will pull that image themselves"
      fi
    done
    # Even when every archive failed. An EMPTY manifest is the honest statement
    # "this host baked nothing into this slot", and the prune treats it that way;
    # leaving the PREVIOUS boot's manifest in place would keep blessing image ids
    # this boot never loaded.
    mv -T -- "$manifest_tmp" "$manifest" ||
      log "slot $idx: could not install the baked-image manifest — the tag prune will trust registry digests only"
  ) &
  # Remembered so main() can wait for it. A GCE startup script runs under
  # google-startup-scripts.service, a Type=oneshot unit, and systemd's default
  # KillMode=control-group SIGKILLs whatever is still in the cgroup once the
  # main process exits. Without this wait a multi-gigabyte load is killed
  # mid-stream, silently — no success line, no error, and a warm-cache feature
  # that does nothing while looking correct in review.
  IMAGE_LOAD_PIDS="${IMAGE_LOAD_PIDS:-} $!"
}

# Waited at the very END of the run, never at the call site: by then every slot
# has already registered, so the cost is that this script stays alive a few more
# minutes, not that the pool is late to take jobs.
wait_for_image_loads() {
  [ -n "${IMAGE_LOAD_PIDS:-}" ] || return 0
  log "waiting for baked image loads to finish before exiting"
  # shellcheck disable=SC2086  # deliberate word splitting: a PID list.
  wait ${IMAGE_LOAD_PIDS} 2>/dev/null || true
  log "baked image loads finished"
}

# Can this slot actually START A PROCESS? Registration is what tells GitHub the
# slot is capacity, and until now the only thing standing behind that claim was
# that `config.sh` exited 0 -- which it does over a copy that is missing the
# very interpreter every step is launched with.
#
# That is not hypothetical. On 2026-08-23 the Apigee pool came back from a
# recovery apply with eight agents ONLINE and every self-hosted job failing at
# `actions/checkout`, before a single workflow step:
#
#   An error occurred trying to start process
#   '/opt/ci/slots/1/externals/node24/bin/node'
#   with working directory '/opt/ci/slots/1/_work/Apigee-Portal/Apigee-Portal'.
#   No such file or directory
#
# on three hosts and every slot on them. That is strictly worse than the outage
# it replaced: a pool with no capacity leaves runs QUEUED, which is invisible but
# honest, while a pool advertising capacity it does not have turns every required
# check RED for reasons that have nothing to do with the code under test. Jobs
# were also BURNED -- each one claimed, failed and counted against the run.
#
# So the two things a slot cannot run without are asserted by name, on the copy
# this slot will actually use, and the failure is returned to the caller, which
# already counts it and already reports it: the readiness line prints
# "N/K slots serving", and `ci_slots_missing` alerts on the gap. A slot that
# fails here does not register, so it is never handed a job to burn.
#
# `externals/` is checked by GLOB rather than by pinning node24: the bundled
# runtime's major version moves with the agent version the image pins, and a
# check naming today's directory would go quiet -- passing on the absence it
# exists to catch -- the first time that bumps.
#
# EVERY runtime the tree ships must be usable, not merely one of them, and the
# difference is not pedantry. An action names the runtime it wants -- `using:
# node24` in its own action.yml -- and the agent launches THAT path; it cannot
# substitute a different major it happens to have. So a half-unpacked tree that
# kept node20 and lost node24 satisfies "any one node" and still burns every job
# that uses `actions/checkout`, which is the 2026-08-23 failure with one
# directory restored.
#
# THE EXPECTED SET COMES FROM THE TEMPLATE, not from the copy. Deriving it from
# the destination answers a weaker question than it looks: a tree where node24
# was never written AT ALL ships one runtime, node20, and "every runtime this
# copy ships works" is true of it. The pristine tree this copy was made from is
# right here -- it is what `cp -a` read -- so the set is read off THAT and each
# member is required in the copy. Still nothing pinned in this file, so a major
# bump needs no edit; what changes is that a missing directory is now a missing
# member rather than an absence nobody expected.
#
# The copy's own runtimes are checked too, for the directory the template does
# not have: an image that grew one is a tree this slot would launch from.
slot_can_execute() { # <dir> <template>
  local dir="$1" tpl="${2:-}" ext found=0

  # `-f` as well as `-x`: a directory carries the execute bit as a matter of
  # course, so `-x` alone passes a corrupted unpack that left `run.sh` as a
  # directory -- which then fails at exec time, in the unreadable way this whole
  # gate exists to move earlier.
  { [ -f "$dir/run.sh" ] && [ -x "$dir/run.sh" ]; } ||
    { log "slot workspace $dir has no executable run.sh"; return 1; }

  # Iterated over the DIRECTORIES, not over `node*/bin/node`: a runtime whose
  # `bin/node` was never written matches nothing under the deeper glob, so a
  # loop over the deeper one cannot see the very case it is here for -- it would
  # simply count one runtime fewer and pass on the rest.
  for ext in "$dir"/externals/node*; do
    [ -d "$ext" ] || continue
    found=$((found + 1))
    { [ -f "$ext/bin/node" ] && [ -x "$ext/bin/node" ]; } ||
      { log "slot workspace $dir ships ${ext##*/} with no usable bin/node -- an action that names that runtime would fail at its first step"; return 1; }
  done
  [ "$found" -gt 0 ] ||
    { log "slot workspace $dir has no externals/node* runtime at all -- the agent would fail every job at its first step"; return 1; }

  # And every runtime the ORIGINAL has. Skipped when no template is given, so the
  # function stays a pure predicate over one directory for anything that has only
  # that to offer.
  [ -n "$tpl" ] || return 0
  for ext in "$tpl"/externals/node*; do
    [ -d "$ext" ] || continue
    { [ -f "$dir/externals/${ext##*/}/bin/node" ] && [ -x "$dir/externals/${ext##*/}/bin/node" ]; } ||
      { log "slot workspace $dir is missing ${ext##*/}, which $tpl ships -- an action that names that runtime would fail at its first step"; return 1; }
  done
}

# refuse_slot <idx> <message> — log why this slot will not serve and return 1.
# No agent is running at this point on any boot: agent units are never enabled,
# and only the slot loop, started at the end of main(), ever starts one.
refuse_slot() { # <idx> <message>
  log "slot $1: $2"
  return 1
}

# slot_can_enter <user> <path> — true when <user> can actually use <path> as a
# working directory: read it, write into it, and enter it.
#
# Asked as the SLOT USER because that is who runs the job. Root's own `-d` is
# true through a mode 000 directory, and `mkdir -p` returns 0 for a directory
# that is already there whatever its mode, so between them they cannot tell
# "created" from "present and unusable".
slot_can_enter() { # <user> <path>
  sudo -u "$1" sh -c 'test -r "$1" && test -w "$1" && test -x "$1"' sh "$2" 2>/dev/null
}

# install_slot <idx> — build the slot's workspace and write its agent unit.
# Registers NOTHING: the slot loop mints a just-in-time runner for one job at a
# time (see install_slot_loop), so a slot refused here is simply never offered.
install_slot() {
  local idx="$1"
  local dir="$SLOT_ROOT/$idx"
  local u; u=$(slot_user "$idx")

  start_slot_dockerd "$idx" || return 1

  # After the daemon is proven up, before the agent registers. Backgrounded, so
  # the slot takes jobs while the cache warms behind it.
  load_baked_images "$idx"

  # google-auth, gcloud and the Go/Java clients all resolve the metadata server
  # through these. Per SLOT, not per host: the address that reaches the broker
  # from inside a namespace is that namespace's gateway, and 127.0.0.1 is now
  # the slot's own loopback, where nothing listens.
  local BROKER_ENV=""
  if [ -n "$JOB_SA" ]; then
    BROKER_ENV=$(printf 'Environment=GCE_METADATA_HOST=%s:%s\nEnvironment=GCE_METADATA_IP=%s:%s\nEnvironment=GCE_METADATA_ROOT=%s:%s' \
      "$(slot_gw_ip "$idx")" "$BROKER_PORT" "$(slot_gw_ip "$idx")" "$BROKER_PORT" "$(slot_gw_ip "$idx")" "$BROKER_PORT")
  fi

  # Empty when this slot has no seeded cache, which leaves every tool on its own
  # default under the slot's home — slower, and correct.
  local CACHE_ENV; CACHE_ENV=$(cache_env "$idx")
  # Separate from CACHE_ENV and off a separate marker: the dependency cache and
  # the tool cache are seeded from different masters by different code, and a slot
  # that got one and not the other has to be told about the one it got.
  local TOOL_ENV; TOOL_ENV=$(tool_cache_env "$idx")
  # Empty unless this boot checked and sealed the action archives.
  local ARCHIVE_ENV; ARCHIVE_ENV=$(action_archives_env)
  # Empty unless this boot built and verified a full-history git seed.
  local SEED_ENV; SEED_ENV=$(git_seed_env)

  # What makes the remote build cache seamless: the repository sets nothing, and
  # a workflow that never heard of this fleet gets cache hits because `turbo`
  # reads these three variables out of its environment.
  #
  # TURBO_API is this slot's GATEWAY address, not 127.0.0.1 — the slot has its
  # own loopback and nothing listens on it, the same wrinkle the broker has.
  #
  # TURBO_TEAM is required by the client even when the server ignores it: turbo
  # refuses to use a remote cache without a team, and it must be a `team_`-
  # prefixed slug or the CLI rejects it. The value names the pool, so a cache
  # line in a build log says which pool served it.
  #
  # Empty when the server did not come up, deliberately: a slot pointed at a
  # dead cache spends a connection refused per task, which is slower than having
  # no cache and much harder to read in a log.
  local TURBO_ENV=""
  if [ -n "$TURBO_TOKEN" ]; then
    TURBO_ENV=$(printf 'Environment=TURBO_API=http://%s:%s\nEnvironment=TURBO_TOKEN=%s\nEnvironment=TURBO_TEAM=team_%s' \
      "$(slot_gw_ip "$idx")" "$TURBO_PORT" "$TURBO_TOKEN" "$POOL")
  fi

  # Unconditional, unlike CACHE_ENV: every slot has a share whether or not it
  # has a seeded cache, and a job that cannot read one falls back to `nproc` —
  # which is the over-subscription this exists to end.
  local SHARE_ENV; SHARE_ENV=$(share_env)

  mkdir -p "$dir"
  # Copy, not symlink: the agent writes .runner/.credentials from its JIT config
  # into the directory it runs in, and K agents must not share one identity.
  # Checked: a copy that runs out of disk half way leaves a workspace that looks
  # present and cannot run anything.
  cp -a "$RUNNER_HOME/." "$dir/" ||
    refuse_slot "$idx" "could not copy the runner tree from $RUNNER_HOME" ||
    return 1
  chown -R "$u:$u" "$dir"
  chmod 0750 "$dir"

  # Before GitHub is ever told this slot is capacity.
  slot_can_execute "$dir" "$RUNNER_HOME" ||
    refuse_slot "$idx" "workspace cannot execute; not offering it" ||
    return 1

  # The other half of the 2026-08-23 failure, and the one the error message
  # blamed on the wrong thing: `/usr/bin/bash ... No such file or directory`
  # names a binary that certainly exists, so what was missing was the WORKING
  # DIRECTORY. CREATED rather than only asserted, so the postcondition holds
  # whatever the pinned agent version does with its work folder.
  #
  # Safe to create on every boot: no agent and no reset is running yet (agent
  # units are never enabled, and the slot loops start at the end of main()), so
  # nothing can be holding `_work` in slot-reset.sh's root-owned holding
  # directory at this moment.
  #
  # A symlink is the one case that is NOT healed: `_work` replaced by a link is
  # a slot pointing its next job's workspace somewhere else, which is the shape
  # the reset path already refuses, and `mkdir -p` over it would follow the link
  # and report success. `-d` alone would follow it too, so the link test comes
  # first and is its own refusal.
  if [ -L "$dir/_work" ]; then
    refuse_slot "$idx" "$dir/_work is a symlink, not a workspace -- not offering it"
    return 1
  fi
  sudo -u "$u" mkdir -p "$dir/_work" 2>>/var/log/ci-host.log || true
  if [ ! -d "$dir/_work" ]; then
    refuse_slot "$idx" "$dir/_work is not a directory and could not be created -- every job would fail before its first step"
    return 1
  fi
  # Existing is not the same as usable. REFUSED, NOT HEALED: `$dir` is owned by
  # the slot user, so every name under it is one an untrusted account controls,
  # and a root chown/chmod on such a name follows whatever it points at by the
  # time the syscall runs. slot-reset.sh restores the mode from inside its own
  # root-owned holding directory; a read-only `test` is all this needs to be.
  if ! slot_can_enter "$u" "$dir/_work"; then
    refuse_slot "$idx" "$dir/_work exists but $u cannot read, write and enter it -- every job would fail before its first step"
    return 1
  fi

  cat >"/etc/systemd/system/ci-runner@$idx.service" <<EOF
[Unit]
Description=GitHub Actions runner slot $idx ($POOL), one job
After=network-online.target ci-dockerd@$idx.service
Wants=network-online.target
# The agent is useless without its daemon, and must go down with it rather than
# accept jobs that will fail at their first container step. BindsTo, not just
# Requires: Requires only propagates an explicit stop, so a daemon that CRASHES
# and exhausts its restarts would leave the agent online and still taking jobs.
BindsTo=ci-dockerd@$idx.service
Requires=ci-dockerd@$idx.service
# Share the daemon's private /tmp rather than getting a second, separate one.
JoinsNamespaceOf=ci-dockerd@$idx.service

[Service]
# exec, not simple: ExecStartPost below must not run until the agent has been
# exec'd with its environment, or it could delete the config before PID 1 read
# it into the agent's environment block.
Type=exec
User=$u
WorkingDirectory=$dir
# This slot's OWN daemon. It is the only one it can reach: the sockets of the
# other slots sit in 0700 directories owned by their own users, and the rootful
# daemon is masked on this host.
Environment=DOCKER_HOST=unix:///run/$u/docker.sock
# The slot's private /tmp, and specifically the SAME one the daemon sees. A
# PrivateTmp=yes of its own would isolate the agent from its siblings but
# also from its own daemon, so "docker run -v /tmp/x:/x" would mount an empty
# directory instead of the file the step just wrote — a silent wrong answer,
# which is worse than the collision being fixed here. JoinsNamespaceOf makes
# the two share one namespace (declared in [Unit] above); the BindsTo there is
# what keeps them in step, since a daemon that restarts gets a new namespace
# and takes the agent down with it rather than leaving it on a stale one.
PrivateTmp=yes
# The SAME network namespace as its daemon, which is what keeps "service on
# localhost:PORT" true for the job: actions/runner publishes service containers
# on the daemon's host ports, and those are this namespace's ports now.
NetworkNamespacePath=/run/netns/$(slot_netns "$idx")
# Joining the namespace does not carry its resolver — see the daemon drop-in.
BindReadOnlyPaths=/etc/netns/$(slot_netns "$idx")/resolv.conf:/etc/resolv.conf
$BROKER_ENV
$CACHE_ENV
$TOOL_ENV
$SEED_ENV
$ARCHIVE_ENV
$TURBO_ENV
$SHARE_ENV
# The label a job pins the rest of its workflow run to. Read by the anchor job,
# which publishes it as the runs-on list for every later job in the run. A slot
# that does not know it degrades to unpinned scheduling rather than failing,
# which is why the anchor tests for it -- but on this host it is always set,
# because the boot dies above without it.
Environment=CI_HOST_LABEL=$HOST_LABEL
# The shared-infrastructure band this slot may publish on, and the address a
# sibling slot or a Windows host reaches it at. A service published inside the
# band is reachable from both; one published outside it resolves on this slot's
# own localhost and nowhere else, which fails as "the Windows job cannot
# connect" rather than as anything readable -- so the owner job asserts the
# range before it publishes.
Environment=CI_SHARED_INFRA_ADDR=$(primary_addr)
Environment=CI_SHARED_INFRA_PORT_MIN=$(slot_band_min "$idx")
Environment=CI_SHARED_INFRA_PORT_MAX=$(slot_band_max "$idx")
# Check this slot before every job: the started hook refuses a slot whose clean
# marker is missing and empties the previous job's workspace. There is NO
# completed hook (#1570): the agent is run-once, and the slot loop resets the
# slot after the agent exits and before it mints the next runner -- the one
# end-of-job reset, run as root with no job and no agent on the slot. A second
# reset inside the agent bought nothing the loop's does not and cost a full
# reset of wall clock per job. Set unconditionally, and NOT alongside BROKER_ENV: a pool with no job
# service account is where an inherited credential is most dangerous, since
# nothing there is supposed to have Google credentials at all. A failing hook
# fails the job, which is the intended trade — a job that could not be given a
# clean slot must not run in a previous job's leftovers.
Environment=ACTIONS_RUNNER_HOOK_JOB_STARTED=/opt/ci/job-hooks/job-started.sh
# This is the unit job code runs under, and everything a job spawns inherits
# this mount namespace — which is exactly why it cannot hide /proc/1: the runner
# is in here, and it reads /proc/1/cgroup before starting any job container. See
# the daemon unit for the measurement and for why there is no narrower setting.
ProtectProc=default
# THE ONE-JOB CREDENTIAL (#1481). Written root 0600 by the slot loop, read by
# PID 1 into the agent's environment as ACTIONS_RUNNER_INPUT_JITCONFIG, and
# deleted ('+' = as root) the moment the agent has exec'd. Missing file = the
# unit does not start, which is the intended failure: no agent without a config
# minted for it. The slot loop resets the slot before minting, so no reset runs
# here any more.
EnvironmentFile=$JIT_DIR/$idx.env
ExecStartPost=+/bin/rm -f $JIT_DIR/$idx.env
ExecStart=$dir/run.sh
# One job, then the agent exits and the slot loop resets, re-mints and starts it
# again. Restart=no: only the loop starts this unit.
Restart=no
KillSignal=SIGTERM
# A BOUND ON HOW LONG systemd WAITS, NOT A DRAIN CONTRACT. SIGTERM to run.sh is
# not "finish the current job and exit": actions/runner#3308 reports the signal
# KILLING the running job rather than draining it. Nothing on this host stops a
# busy agent: the controller deregisters through the API (422 while a job runs),
# and the slot loop only stops an agent GitHub has already agreed has no job.
TimeoutStopSec=3600
EOF
  utility_unit_dropin "/etc/systemd/system/ci-runner@$idx.service.d" runner || return 1
  # No [Install] section and no enable: an agent must never start at boot on its
  # own, before this script has fenced the metadata server and reset the slot.

  log "slot $idx provisioned"
}

# The host /proc, and the OTHER half of a setting that had to come off. hidepid is
# what makes the unit-level hiding hold below a `--pid=host` container, so
# leaving it while the units say ProtectProc=default would hide /proc/1 from the
# runner anyway and keep every container job broken — the two only make sense
# together, in either direction.
#
# What remains is the property that always did the work: the JWT and the
# just-in-time runner config are never in any argv, enforced at the call sites and
# asserted there. This function said so itself — "the security property is that
# the tokens are not in argv at all" — and said it fails open rather than take a
# pool offline over a defence in depth. It was taking the pool offline.
harden_proc() {
  if [ "$UTILITY" = true ]; then
    harden_proc_utility
    return
  fi
  # Explicit, not merely absent: an image can be relaunched onto a host whose
  # /proc a previous boot of THIS script hardened, and a remount is the only
  # thing that puts it back. hidepid=0 is the kernel default.
  if mount -o remount,nosuid,nodev,noexec,hidepid=0 /proc 2>/dev/null; then
    log "/proc left readable — the runner needs /proc/1/cgroup to start job containers"
  else
    log "WARNING: could not remount /proc; if a previous boot set hidepid, jobs using service containers will fail in 'Initialize containers'"
  fi
}

# A UTILITY host (#1635) is the other trade, and only there. Its slots serve
# DIFFERENT repositories, so a slot reading a sibling's command lines and
# environment is one repository reading another's -- the co-tenancy a pool host
# never had. What the pool gave /proc back for is container and service jobs;
# a utility host is not for those, and one that runs there fails in 'Initialize
# containers' -- the trade is taken knowingly. (A container hook cannot refuse
# them reliably: the runner calls ACTIONS_RUNNER_CONTAINER_HOOKS only when the
# server sends DistributedTask.AllowRunnerContainerHooks, which we do not
# control, and ACTIONS_RUNNER_HOOK_JOB_STARTED never sees the job's container.)
# Fails CLOSED: a utility host with an open /proc must not register a slot.
harden_proc_utility() {
  mount -o remount,nosuid,nodev,noexec,hidepid=2 /proc ||
    die "could not remount /proc with hidepid=2 -- a utility host must not let one repository's slot read another's processes"
  log "/proc hidden from the slot users (hidepid=2) -- utility host; container and service jobs are not supported here"
}

# utility_unit_dropin <dropin-dir> <runner|dockerd> -- on a utility host (#1635),
# give the unit a private /dev/shm (#1637) and hide /proc in the unit as well (each unit has its own mount namespace, so the
# setting must be on both sides; see install_dockerd_unit). The agent also loses
# the shared-infrastructure band, which a utility host does not publish
# (setup_slot_networking). On a pool host the drop-in is REMOVED, so a pool unit
# reads exactly as its own text says.
utility_unit_dropin() { # <dropin-dir> <runner|dockerd>
  local f="$1/30-utility.conf"
  if [ "$UTILITY" != true ]; then
    rm -f -- "$f"
    return 0
  fi
  mkdir -p "$1" || return 1
  {
    printf '[Service]\n'
    printf 'ProtectProc=invisible\n'
    # A /dev/shm of the unit's own (#1637). PrivateTmp covers /tmp and
    # /var/tmp only; the host's /dev/shm is one world-writable tmpfs every
    # slot shares, so a file one repository's job leaves there is readable by
    # the next repository's job on a sibling slot. Mode 1777 as the host's is,
    # so the slot user can still write it, and nosuid,nodev as the host's is.
    printf 'TemporaryFileSystem=/dev/shm:mode=1777,nosuid,nodev\n'
    if [ "$2" = runner ]; then
      printf 'UnsetEnvironment=CI_SHARED_INFRA_ADDR CI_SHARED_INFRA_PORT_MIN CI_SHARED_INFRA_PORT_MAX\n'
    fi
  } >"$f.tmp" && mv -f "$f.tmp" "$f"
}

# Ubuntu's own unattended patching, off for the life of the host (#1480). Left
# on, apt-daily-upgrade.service fires ~28 minutes after boot, and the package
# postinst scripts it runs restart whatever they touch: systemd re-executes,
# every ci-runner@N goes down with logind and ssh in one wave, and a second wave
# restarts ci-dockerd@N, which takes its agent down through BindsTo=. The agent
# cannot come back either, because its one-shot just-in-time env file was
# consumed when it started — so every job running on the host dies mid-step.
#
# Nothing is lost by turning it off: a host is ephemeral and is replaced from a
# freshly built image, so security patches arrive by image refresh (the image
# build scans itself and refuses a fixable critical), never by a host rewriting
# its own packages under running jobs.
APT_AUTO_TIMERS="apt-daily.timer apt-daily-upgrade.timer"
APT_AUTO_SERVICES="apt-daily.service apt-daily-upgrade.service unattended-upgrades.service packagekit.service"
APT_NO_AUTO_CONF=/etc/apt/apt.conf.d/99ci-no-auto-upgrades
DPKG_LOCK_WAIT_SECONDS=600

# A run already in flight: one of the two apt services, or anything holding a
# dpkg lock (an unattended-upgrade, or apt started some other way).
dpkg_busy() {
  systemctl is-active --quiet apt-daily.service apt-daily-upgrade.service 2>/dev/null && return 0
  command -v fuser >/dev/null 2>&1 || return 1
  fuser -s /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock >/dev/null 2>&1
}

disable_apt_auto_upgrades() {
  local u state off="" absent="" failed="" waited=0
  # Timers first, so nothing new is scheduled while a run already in flight is
  # allowed to finish.
  for u in $APT_AUTO_TIMERS $APT_AUTO_SERVICES; do
    if [ "$u" = "${APT_AUTO_SERVICES%% *}" ]; then
      # An upgrade killed mid-dpkg leaves half-configured packages behind, so a
      # run in flight is waited out — bounded, because a host that never boots
      # is worse than one whose patch run was interrupted. No slot unit has
      # started yet, so whatever it restarts on the way out costs nothing.
      while dpkg_busy && [ "$waited" -lt "$DPKG_LOCK_WAIT_SECONDS" ]; do
        sleep 5
        waited=$((waited + 5))
      done
      if dpkg_busy; then
        log "WARNING: an apt/dpkg run was still in flight after ${DPKG_LOCK_WAIT_SECONDS}s — stopping it anyway"
      elif [ "$waited" -gt 0 ]; then
        log "waited ${waited}s for an in-flight apt/dpkg run to finish"
      fi
    fi
    # A minimal image may not carry the unit at all; that is the goal state.
    state=$(systemctl show -p LoadState --value "$u" 2>/dev/null)
    case "$state" in
      ''|not-found) absent="$absent $u"; continue ;;
    esac
    systemctl stop "$u" >>/var/log/ci-host.log 2>&1 || true
    systemctl disable "$u" >>/var/log/ci-host.log 2>&1 || true
    # Masked, not merely disabled: a package or a dependency must not be able to
    # start it again.
    if systemctl mask "$u" >>/var/log/ci-host.log 2>&1; then
      off="$off $u"
    else
      failed="$failed $u"
    fi
  done
  # And at apt's own level, so an unmasked copy or a reinstalled package still
  # finds nothing to do.
  if ! { mkdir -p "${APT_NO_AUTO_CONF%/*}" &&
    printf '%s\n' 'APT::Periodic::Update-Package-Lists "0";' 'APT::Periodic::Unattended-Upgrade "0";' >"$APT_NO_AUTO_CONF"; }; then
    failed="$failed $APT_NO_AUTO_CONF"
  fi
  log "apt auto-upgrades off (host is patched by image refresh): masked${off:- nothing}; absent${absent:- none}${failed:+; WARNING: could not disable$failed}"
}

main() {
  mkdir -p "$SLOT_ROOT"
  id runner >/dev/null 2>&1 || die "golden image is missing the 'runner' user"
  [ -x /usr/bin/dockerd-rootless.sh ] || die "golden image has no rootless docker (dockerd-rootless.sh) — a host without it can only give every slot the same daemon, which is the exposure #10 removed"

  # First, and before any slot exists: the window this closes is the one where
  # THIS script holds a GitHub App JWT while agents from a previous boot are
  # already serving jobs.
  harden_proc

  # Before any slot, runner or daemon unit is started, because what this turns
  # off restarts all of them under running jobs (#1480). Fails OPEN: it never
  # refuses to boot, and says in one line what it could not turn off.
  disable_apt_auto_upgrades

  # Before ANY slot daemon starts, because a rootless daemon copies /etc at the
  # moment it starts and keeps that copy for its lifetime — fixing the resolver
  # afterwards fixes nothing until the daemon restarts. Fails closed: a host
  # whose daemons cannot resolve takes jobs and fails every one that has to
  # pull an image, which reads as a flaky registry rather than a broken host
  # (#497).
  normalize_host_resolver \
    || die "could not pin /etc/resolv.conf to the VPC resolver — refusing to register agents"

  # The shared rootful daemon is the thing being removed: while its socket
  # exists, any slot that can reach it is back to full control of every other
  # slot's containers. Masked, not stopped — a package or a job must not be able
  # to start it again by touching the socket unit.
  # Fails CLOSED. A host that could not mask the rootful daemon must not
  # register: with /var/run/docker.sock reachable, every slot is back to full
  # control of every other slot's containers (#10), which is the whole exposure
  # this model removes. A masked-but-already-dead unit still exits 0, so this is
  # not a race with the image's own state.
  systemctl mask --now docker.service docker.socket >>/var/log/ci-host.log 2>&1 \
    || die "could not mask the rootful Docker daemon — refusing to register agents"
  # Belt and braces — but on REACHABILITY, not on the file. A masked unit can
  # leave the socket inode behind, and a host that refuses to boot over a dead
  # file would be a self-inflicted fleet outage. What must be true is that
  # nothing answers on it.
  if [ -S /var/run/docker.sock ] && docker -H unix:///var/run/docker.sock info >/dev/null 2>&1; then
    die "the rootful Docker daemon still answers on /var/run/docker.sock after masking — refusing to register agents"
  fi

  # Before the slot users, because provisioning one writes the config.json that
  # names this helper.
  install_registry_credential_helper \
    || die 'could not install the registry credential helper — every job running in a container from a private registry would fail its pull'

  # Before the slot users, because provisioning one now BUILDS its home from the
  # template — the very same way a reset rebuilds it between jobs.
  seed_slot_template || die "could not build the pristine slot home template — refusing to register agents"
  # Before the slot users for that same reason, and before the units that name
  # it. Fails CLOSED twice over: provision_slot_user calls slot-reset.sh, and an
  # agent whose ACTIONS_RUNNER_HOOK_JOB_STARTED points at a file that is not
  # there refuses to run any job at all — so a host that registered without this
  # would take work and fail every bit of it.
  install_job_hooks || die "could not install the per-job slot reset — refusing to register agents"

  # After the hooks, because job-started.sh renews a hold through it, and before
  # any agent exists, because a host that took a job without this is a host that
  # cannot be pinned — and an unpinnable host silently gives a pull request two
  # of them, which is the whole failure this fleet is being changed to prevent.
  install_pin_hold || die "could not install the pin hold — refusing to register agents"

  local i
  # A utility host (#1635): each slot is wiped before anything is provisioned in
  # it whenever the repository it serves has changed. Fails CLOSED: a slot that
  # could not be wiped must not be handed to another repository.
  if [ "$UTILITY" = true ]; then
    for i in $(seq 1 "$SLOTS"); do
      bind_slot "$i" "$(slot_repo "$i")" || die "could not bind slot $i to its repository"
    done
  fi
  for i in $(seq 1 "$SLOTS"); do
    provision_slot_user "$i" || die "could not provision the user for slot $i"
  done
  if [ "$CACHE_SEED" = off ]; then
    # ci-cache-seed=off (#1635): no shared dependency or tool cache. The master
    # is built from ONE repository's lockfiles, and a utility host's slots serve
    # several -- seeding them would hand one repository's tree to the others.
    log "ci-cache-seed=off -- no shared dependency or tool cache on this host"
  else
  # Before provision_shared_cache, and the order is the security argument rather
  # than a preference: everything a snapshot brings has to be in the master while
  # the master is still being scanned and locked. Hydrating afterwards would land
  # unscanned content in a tree already declared read-only and safe, and the seed
  # would hand a copy of it to every slot. Fails OPEN, like everything else here.
  hydrate_shared_cache || true
  # After the slot users, because each slot's cache is chowned to its user, and
  # before install_slot, because that reads whether a slot has a cache to decide
  # whether to point the agent at it. Fails OPEN: the return value is deliberately
  # ignored.
  provision_shared_cache || true
  # After provision_shared_cache because both want $CACHE_SLOTS/<idx> to exist
  # root-owned 0710 and either may be the one that creates it, and before
  # install_slot because that reads whether a slot has a tool cache to decide
  # whether to point the agent at it. Fails OPEN: the status is deliberately
  # ignored, and a host without a baked runtime is the host every pool had until
  # this existed.
  provision_tool_cache || true
  fi

  install_dockerd_unit
  # The template must be on disk AND known to systemd before the first
  # `systemctl enable --now ci-dockerd@1`, or that call fails on a unit systemd
  # has not read yet.
  systemctl daemon-reload

  # Before any agent exists, so no job can ever race the fence.
  fence_metadata || die "could not fence job code off the metadata server — refusing to register agents"
  # The same fence for namespaced traffic, plus the NAT that gives a slot egress
  # at all. Also fails CLOSED: without it a slot either has no network or has an
  # unfenced route to the metadata server.
  setup_slot_networking || die "could not set up slot networking — refusing to register agents"

  # Also before any agent exists: an agent registered without the broker would
  # pick up a deploy job that then fails on missing credentials.
  if [ -n "$JOB_SA" ]; then
    start_job_broker || die "job service account $JOB_SA is configured but its credential broker did not come up"
  else
    log "no ci-job-service-account set — jobs on this host get no Google credentials"
  fi

  # After the fence and the namespaces, because the server binds the slot
  # gateways those created and the REJECT that hides it from the network is
  # installed there; before install_slot, because that reads TURBO_TOKEN to
  # decide whether a slot is told the cache exists.
  #
  # Fails OPEN, unlike the broker: a missing credential fails a deploy job
  # outright, whereas a missing build cache only costs the time the fleet was
  # already spending before this layer existed.
  if [ -n "$TURBO_BUCKET" ] && [ -n "$TURBO_PREFIX" ]; then
    start_turbo_cache || log "turbo remote cache did not come up — slots will build without it"
  else
    log "no ci-turbo-bucket set — this pool serves no remote build cache"
  fi

  local failures=0 ready=""
  for i in $(seq 1 "$SLOTS"); do
    if install_slot "$i"; then ready="$ready $i"; else failures=$((failures + 1)); fi
  done

  systemctl daemon-reload

  # Fails CLOSED, unlike the shipper below: without the loop no slot is ever
  # registered, so a host that could not install it serves nothing.
  install_slot_loop || die "could not install the slot loop — no slot could be registered"

  # Fails OPEN: without it the host resets, registers and pins exactly as before
  # and only Cloud Logging loses the account of it. Its first run reads the
  # journal from the start of this boot, so the resets the installs above ran
  # are not lost by coming after them.
  install_log_shipper ||
    log "the slot-lifecycle log shipper did not install — reset and loop verdicts on this host stay in its journal, and the condemned-slot alert cannot see them"

  # LAST, after everything a job relies on is in place: the fence, the broker,
  # the hooks, the pin hold, every slot's unit. Each loop resets its slot, mints
  # a just-in-time runner and starts the agent for one job (#1481).
  for i in $ready; do
    if ! systemctl start "ci-slot-loop@$i.service" >>/var/log/ci-host.log 2>&1; then
      log "slot $i: its slot loop did not start; slot will not serve"
      failures=$((failures + 1))
    fi
  done

  if [ "$failures" -ge "$SLOTS" ]; then
    # Zero registered agents = a host GitHub will never send work to. It cannot
    # fix itself, so it announces the fact and lets the controller drain it
    # (drain rule 5, reg=absent) instead of idling at full price forever.
    log "no slot serving — host is useless and will be drained by the controller"
    exit 1
  fi

  log "host ready: $((SLOTS - failures))/$SLOTS slots serving $OWNER/$REPO (pool=$POOL)"

  # AFTER the host is announced ready, so a slow image load delays nothing that
  # matters: the slot loops are already registering slots by this point.
  wait_for_image_loads

  # After the loads, because the manifests it re-checks are what those loads
  # write. Fails OPEN, and deliberately: this is a detector over a control that
  # already runs at every job boundary, so a host that could not install it is a
  # host with the protection it always had and none of the reporting. Refusing
  # to serve over that would cost more than it buys.
  install_baked_image_audit ||
    log "could not install the periodic baked-image audit — the per-reset prune still runs, but nothing re-checks the manifests between jobs"
}

main "$@"
