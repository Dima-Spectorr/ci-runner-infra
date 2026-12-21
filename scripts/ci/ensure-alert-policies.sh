#!/usr/bin/env bash
# ensure-alert-policies.sh — make one project's CI-runner alerting match the fleet.
#
# WHY THIS EXISTS (2026-08-14):
#   The four runner alert policies were created by hand in ONE project and never
#   replicated. Six of the seven pools — every pool in the other organisation
#   plus the three product projects — published the metrics to Cloud Monitoring
#   with nothing watching them. The pools were instrumented; only one of them was
#   MONITORED, and the difference is invisible from inside the pool: the series
#   exist either way. Hand-created observability does not roll out, so this is a
#   script that any project can be brought up to date with, run repeatedly.
#
#   It is also how `ci_runner_list_blind_ticks` reaches the fleet. That metric is
#   the reason for the exercise: a controller that cannot read the GitHub runner
#   list suspends scale-in while the heartbeat keeps saying 1.
#
# Idempotent: policies are matched by displayName and UPDATED in place, so a
# threshold change is a re-run, not a delete-and-recreate that drops the incident
# history and leaves a window with no policy at all.
#
# Usage:
#   ensure-alert-policies.sh --project <id> [--email <addr>] [--account <sa-email>]
#                            [--poll-interval-seconds <n>] [--cache-stale-hours <n>]
#                            [--register-grace-seconds <n>] [--drain-grace-seconds <n>]
#                            [--muted-pool <pool-name>]... [--dry-run]
#
#   --email is OPTIONAL, and omitting it is what lets an unattended build run
#   this. With no address the script ADOPTS the project's existing email
#   notification channel — the one every policy in that project already pages —
#   and refuses to guess when there is none or more than one. An address is
#   still required to BOOTSTRAP a project that has never had a channel, because
#   inventing one would silently point thirteen policies at nobody.
#
#   --poll-interval-seconds must match the pool's `poll_interval_seconds`: the
#   slow-tick threshold is derived from it, because the watchdog window is.
#
#   --register-grace-seconds and --drain-grace-seconds must match the pool's
#   variables of the same name. THIS IS NOT DECORATION, and getting it wrong is
#   what made this script's own alerting unreadable for a fortnight: both of the
#   thresholds below are statements about how long the pool is ALLOWED to take,
#   so a literal that disagrees with the pool pages on supported behaviour. See
#   the queue and idle policies for the derivation in each case.
#
#   --cache-stale-hours must be BELOW the pool's `cache_snapshot_max_age_hours`.
#   Set at or above it, the alert fires only once hosts have already started
#   refusing the snapshot — which is the outage, not the warning.
#
#   --muted-pool excludes ONE pool from every pool-scoped policy in this
#   project, by appending `AND metric.labels.pool!="<name>"` to each condition
#   filter. Repeat it to mute several. This exists because the alternative is a
#   Cloud Monitoring snooze, and a snooze is scoped to the POLICY: muting a
#   broken pool that way also blinds every healthy pool sharing the project,
#   which on this fleet is the normal case. It is deliberately NOT silent — the
#   exclusion is visible in the condition filter, and every muted policy's
#   documentation says which pool it stopped paging for and why to look. Mute a
#   pool that is KNOWN broken and already tracked; a mute that outlives its
#   issue is how a project ends up looking healthy because nothing can report.
#
#   The log-based `ci_egress_denied` policy is NOT muted by this flag. It keys on
#   gce_instance rather than the controller's generic_node series and carries no
#   pool label, so there is nothing to exclude on; it stays live for every pool.
#
#   --account selects a per-command identity for a project in another
#   organisation. It is never exported: GOOGLE_APPLICATION_CREDENTIALS is shared
#   with every other session on this host and must not be mutated.
set -euo pipefail

PROJECT=""; EMAIL=""; ACCOUNT=""; DRY=0
# The slow-tick threshold is NOT a constant of the fleet. The watchdog fires at
# max(300, poll_interval_seconds * 10), so a pool polling every 60s has a 600s
# window and healthy 200s ticks there are fine — a fixed 150s would page for a
# supported configuration, and the documented remedy (raise poll_interval_seconds)
# would not clear it. Pass half the pool's watchdog threshold; the default is
# half of the default window.
POLL=20
# Well under the module's default cache_snapshot_max_age_hours of 168: a daily
# publish that has missed two days is a broken publish, and the two days of
# warning are the whole point — at 168 the first notification a human gets is
# every host in the pool starting cold.
CACHE_STALE_HOURS=48
# Both mirror the ci-runner-host-pool defaults. A pool that sets its own must
# pass it here too; the two policies that read them say what goes wrong if it
# does not.
REGISTER_GRACE=600
DRAIN_GRACE=900
MUTED_POOLS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --project) PROJECT="$2"; shift 2 ;;
    --email)   EMAIL="$2";   shift 2 ;;
    --account) ACCOUNT="$2"; shift 2 ;;
    --poll-interval-seconds) POLL="$2"; shift 2 ;;
    --cache-stale-hours) CACHE_STALE_HOURS="$2"; shift 2 ;;
    --register-grace-seconds) REGISTER_GRACE="$2"; shift 2 ;;
    --drain-grace-seconds) DRAIN_GRACE="$2"; shift 2 ;;
    --muted-pool) MUTED_POOLS+=("$2"); shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$PROJECT" ] || { echo "--project is required" >&2; exit 2; }
# --email is NOT validated here. An empty address means "adopt whatever channel
# this project already pages", which cannot be decided until the channels have
# been listed — see the notification-channel section below.
case "$POLL" in ''|*[!0-9]*) echo "--poll-interval-seconds must be a whole number of seconds" >&2; exit 2 ;; esac
[ "$POLL" -ge 1 ] || { echo "--poll-interval-seconds must be >= 1" >&2; exit 2; }
case "$CACHE_STALE_HOURS" in ''|*[!0-9]*) echo "--cache-stale-hours must be a whole number of hours" >&2; exit 2 ;; esac
[ "$CACHE_STALE_HOURS" -ge 1 ] || { echo "--cache-stale-hours must be >= 1" >&2; exit 2; }
case "$REGISTER_GRACE" in ''|*[!0-9]*) echo "--register-grace-seconds must be a whole number of seconds" >&2; exit 2 ;; esac
[ "$REGISTER_GRACE" -ge 1 ] || { echo "--register-grace-seconds must be >= 1" >&2; exit 2; }
case "$DRAIN_GRACE" in ''|*[!0-9]*) echo "--drain-grace-seconds must be a whole number of seconds" >&2; exit 2 ;; esac
[ "$DRAIN_GRACE" -ge 1 ] || { echo "--drain-grace-seconds must be >= 1" >&2; exit 2; }

# The mute, resolved once into two strings the policy heredocs interpolate.
#
# MUTE_FILTER is appended to every generic_node condition filter; MUTE_NOTE is
# prefixed to every policy's documentation. They move together on purpose. A
# filter term that pages nobody and says nothing about it is indistinguishable,
# from the console, from a policy that simply never fires — and this script's
# whole reason to exist is that unreported observability is worse than none.
#
# The character class is the guard, not decoration: these values are pasted into
# a JSON string that is pasted into a Monitoring filter expression, so a name
# carrying a quote or a backslash would close both. Pool names are Terraform
# resource names, which never need more than this.
MUTE_FILTER=""
MUTE_NOTE=""
# The same mute for the one PromQL condition (cachelayers): a label matcher per
# muted pool, appended inside each selector. Same character class, same reason.
MUTE_PROMQL=""
#
# MUTED_POOLS is an ARRAY and is iterated quoted, which is not stylistic. Held as
# a space-joined string it would be re-split here, so ONE argument containing a
# space -- `--muted-pool "web pool"`, a name pasted from a console display, two
# names typed without the second flag -- would arrive as two tokens, each of
# which passes the character class on its own. The operator would be told
# nothing and the run would mute a second pool they never named. That is
# precisely the over-broad silent mute this whole feature is built to avoid, so
# it must be an argument error, not a wider mute.
if [ "${#MUTED_POOLS[@]}" -gt 0 ]; then
  muted_list=""
  for muted_pool in "${MUTED_POOLS[@]}"; do
    case "$muted_pool" in
      ''|*[!A-Za-z0-9._-]*)
        echo "--muted-pool must be a pool name of [A-Za-z0-9._-]: '$muted_pool'" >&2; exit 2 ;;
    esac
    MUTE_FILTER="$MUTE_FILTER AND metric.labels.pool!=\\\"$muted_pool\\\""
    MUTE_PROMQL="$MUTE_PROMQL,pool!=\\\"$muted_pool\\\""
    muted_list="${muted_list:+$muted_list, }$muted_pool"
  done
  MUTE_NOTE="MUTED POOLS: $muted_list. This policy no longer pages for them -- their series are excluded in the condition filters below. Nothing else about those pools changed, so they are unwatched until the mute is removed; take it out as soon as whatever it is waiting on is proven. "
fi

# Same expression the module and the watchdog use, as a pure function so the
# self-test can exercise the deployed text rather than a copy of it.
# watchdog_threshold <poll_interval_seconds> -> seconds
watchdog_threshold() {
  local t=$(( $1 * 10 ))
  [ "$t" -lt 300 ] && t=300
  echo "$t"
}
WATCHDOG_THRESHOLD="$(watchdog_threshold "$POLL")"
# Four fifths of the watchdog window, not half of it. Half is not a precursor,
# it is the middle of the healthy range: a pool polling every 20s has a 300s
# window, and 150s ticks are ordinary on a busy repository — measured over one
# week on this fleet, the slow-tick policy opened ten incidents and every one of
# them peaked at 179s, comfortably inside a window nothing was close to
# exhausting. At four fifths the alert keeps a full tick of warning before the
# watchdog restarts anything and stops claiming a healthy tick is an emergency.
SLOW_TICK=$(( WATCHDOG_THRESHOLD * 4 / 5 ))
# ONE ALIGNMENT WINDOW BEYOND THE POOL'S OWN BOOT BUDGET, and nothing shorter is
# defensible. register_grace_seconds is the pool's statement of how long a host
# may take from creation to its last agent registering; a job that arrives at a
# pool scaled to zero cannot be served before that time has passed, by
# definition. The old literal of 600 equalled the Linux boot budget exactly, so
# every cold start raced its own alert — and on Windows, where the module floors
# the grace at 1200, it fired at half the permitted boot time. Two pools in this
# fleet sit at zero almost always, so almost every job there was a cold start:
# they produced 72 of the 184 incidents measured in the week before this change
# while serving barely a host of real work.
QUEUE_WAIT=$(( REGISTER_GRACE + 300 ))
# Same shape against the drain side: drain_grace_seconds is how long a host may
# sit idle before the controller is expected to drain it, so the alert has to
# start one window after that and not at a literal that a pool with a wider warm
# window would breach continuously.
IDLE_THRESHOLD=$(( DRAIN_GRACE + 300 ))

# The corporate proxy blackholes the token endpoint; without this every call
# below fails as an auth error rather than a network one, which sends the reader
# looking at IAM.
export no_proxy="googleapis.com,*.googleapis.com,localhost,127.0.0.1,::1,.local"
export NO_PROXY="$no_proxy"

g() {
  if [ -n "$ACCOUNT" ]; then gcloud "$@" --project="$PROJECT" --account="$ACCOUNT"
  else gcloud "$@" --project="$PROJECT"; fi
}

# ── the Monitoring API, over REST rather than `gcloud alpha` ─────────────────
# Channels and policies used to go through `gcloud alpha monitoring`. That group
# is not part of a default Cloud SDK install, and on a machine where the SDK
# lives somewhere the operator cannot write — Program Files on Windows, a
# root-owned /usr/lib on a locked-down host — `gcloud components install alpha`
# fails outright. There is no fallback in that state: the script cannot run at
# all, which is how this project ended up with six of its nine policies
# provisioned and the three cache alerts missing for a week without anyone
# noticing the script had stopped being runnable.
#
# The descriptor code below already spoke REST for its own reason (there is no
# `gcloud monitoring metrics-descriptors` group in ANY track). Using the same
# transport for channels and policies removes the surprise install dependency
# and makes every call in this script fail the same way when auth is wrong.
# Minted once, not per call. There are now upwards of twenty API calls in a full
# run (fifteen policies, twenty-two descriptors, two listings), and `gcloud auth
# print-access-token` is a Python process launch each time — on a machine behind
# the corporate proxy that was the dominant cost of the run and, worse, twenty
# more chances to fail on a network blip in the middle of provisioning. An
# access token is good for an hour; a run that takes an hour has a bigger
# problem than a stale token.
_TOKEN=""
api_token() {
  if [ -z "$_TOKEN" ]; then
    if [ -n "$ACCOUNT" ]; then _TOKEN="$(gcloud auth print-access-token --account="$ACCOUNT")"
    else _TOKEN="$(gcloud auth print-access-token)"; fi
  fi
  printf '%s' "$_TOKEN"
}

MON_API="https://monitoring.googleapis.com/v3/projects"

# mon <METHOD> <path-under-project> [body-file] — body to $tmp/api.out, prints
# the HTTP status. The caller decides what a status means; nothing here treats a
# non-2xx as success, because a policy that silently failed to create is exactly
# the failure this whole script exists to prevent.
mon() {
  local method="$1" path="$2" body="${3:-}" token retry=()
  token="$(api_token)"
  [ -n "$token" ] || { echo "no access token — is the proxy bypass set?" >&2; return 1; }
  # Retries on GET and PATCH only. Both are idempotent, and the observed failure
  # here is a CONNECT timeout through the corporate proxy — a request that never
  # reached the server, which is precisely what is safe to repeat. POST gets
  # none: `curl --retry` also retries a 5xx, and a 5xx on `alertPolicies.create`
  # may well have created the policy, so retrying it would leave two copies and
  # page twice. A POST that fails is instead recovered by re-running the script,
  # which lists first and finds whatever did get created.
  case "$method" in
    GET|PATCH) retry=(--retry 3 --retry-delay 3 --retry-connrefused) ;;
  esac
  if [ -n "$body" ]; then
    curl -sS --connect-timeout 20 --max-time 60 "${retry[@]}" \
      -o "$tmp/api.out" -w '%{http_code}' \
      -X "$method" "$MON_API/$PROJECT/$path" \
      -H "Authorization: Bearer $token" -H "Content-Type: application/json" \
      --data-binary "@$body"
  else
    curl -sS --connect-timeout 20 --max-time 60 "${retry[@]}" \
      -o "$tmp/api.out" -w '%{http_code}' \
      -X "$method" "$MON_API/$PROJECT/$path" \
      -H "Authorization: Bearer $token"
  fi
}

# The two listings below need `displayName<TAB>name` pairs out of a JSON page.
# Named rather than inlined twice, and fail-closed: a missing python3 must stop
# the script, not read as "no channels and no policies exist" — which would
# create a duplicate channel and a second copy of all thirteen policies.
json_pairs() {  # <collection key> <name field> — reads $tmp/api.out
  command -v python3 >/dev/null 2>&1 || {
    echo "python3 is required to read the Monitoring API response" >&2; return 1; }
  python3 - "$1" "$2" "$tmp/api.out" <<'PY'
import json, sys
key, field, path = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, encoding="utf-8") as fh:
    doc = json.load(fh)
for item in doc.get(key) or []:
    print("%s\t%s\t%s" % (item.get(field, ""), item.get("name", ""),
                          (item.get("labels") or {}).get("email_address", "")))
PY
}

# policy_unchanged <policy id> <intended body file> <saved listing> — 0 when the
# live policy already says exactly what the intended body says.
#
# WHY THIS EXISTS, AND IT IS NOT AN OPTIMISATION.
#
# Updating an alert policy CLOSES its open incidents; re-evaluation then opens
# new ones and notifies again. So an unconditional PATCH re-sends a mail for
# every condition that is currently true, on every run — and this script runs
# from the apply trigger, which is scheduled HOURLY. Measured on one pool
# project on 2026-09-02: all fourteen carried a mutationRecord from 15:39:33-57,
# the apply that had just run, while only three conditions were true anywhere in
# the fleet. Every hour, around the clock, those same three shipped a fresh mail
# each. That is the whole of the "huge amount of alerts with no CI problem" this
# fleet has been reporting: the notifications were not describing new faults,
# they were describing this script touching a policy that had not changed.
#
# The comparison is exact and the normalisation is closed, both measured against
# the live API rather than assumed:
#
#   the server ADDS   name, creationRecord, mutationRecord, enabled (default
#                     true), and a name on every condition;
#   the server OMITS  thresholdValue when it is zero -- ten of the fourteen
#                     policies here are `> 0` conditions, so failing to fold
#                     absent into 0.0 would make MOST of them look permanently
#                     changed and fix nothing.
#
# It FAILS OPEN: anything unexpected -- a parse error, a policy the listing does
# not contain, a shape this does not model -- returns non-zero and the PATCH goes
# ahead. The cost of a wrong "changed" is one redundant notification, which is
# the behaviour being replaced; the cost of a wrong "unchanged" is a threshold
# edit that silently never lands. Those are not symmetric, so this only ever errs
# toward writing.
policy_unchanged() {
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "$1" "$2" "$3" <<'PY'
import json, sys

pid, intended_path, listing_path = sys.argv[1], sys.argv[2], sys.argv[3]

def norm(p):
    p = dict(p)
    for k in ("name", "creationRecord", "mutationRecord"):
        p.pop(k, None)
    # Absent means enabled on the read side; the intended bodies never set it.
    p["enabled"] = bool(p.get("enabled", True))
    p["notificationChannels"] = sorted(p.get("notificationChannels") or [])
    conds = []
    for c in p.get("conditions") or []:
        c = dict(c)
        c.pop("name", None)
        for key in ("conditionThreshold", "conditionAbsent"):
            if key not in c:
                continue
            b = dict(c[key])
            if key == "conditionThreshold":
                b["thresholdValue"] = float(b.get("thresholdValue", 0.0))
            b["duration"] = b.get("duration", "0s")
            c[key] = b
        conds.append(c)
    # Order is meaningful to the operator reading the policy, so it is compared
    # as written rather than sorted: a reordering IS a change worth landing.
    p["conditions"] = conds
    return p

try:
    with open(intended_path, encoding="utf-8") as fh:
        intended = json.load(fh)
    with open(listing_path, encoding="utf-8") as fh:
        live = [x for x in (json.load(fh).get("alertPolicies") or [])
                if x.get("name") == pid]
    if len(live) != 1:
        sys.exit(1)
    sys.exit(0 if norm(live[0]) == norm(intended) else 1)
except Exception:
    sys.exit(1)
PY
}

tmp="$(mktemp -d)"; chmod 700 "$tmp"; trap 'rm -rf "$tmp"' EXIT

# ── notification channel ──────────────────────────────────────────────────────
# Matched on the address, not the display name: a second channel to the same
# inbox produces duplicate pages, and a policy pointing at a channel that was
# renamed still works.
#
# `|| true` on the lookup, not on the create: a project with no channels yet is
# the normal first run, and gcloud exits non-zero on some empty filters. A failed
# CREATE must still stop the script — a policy pointing at nothing is a policy
# that cannot page.
#
# Matched client-side. The server-side filter rejects an unquoted address --
# `labels.email_address=a@b` reads `email` as a field reference -- and the API
# reports that as INVALID_ARGUMENT, which when swallowed is indistinguishable
# from "no such channel". The script would then create a duplicate channel on
# every run and every alert would page twice.
#
# A LIST that fails must stop the script for the same reason: "the call errored"
# and "there are no channels" are the same empty string, and guessing the second
# is what produces the duplicate.
ch_status="$(mon GET 'notificationChannels?pageSize=1000')"
[ "$ch_status" = "200" ] || {
  echo "$PROJECT: cannot list notification channels (HTTP $ch_status)" >&2
  sed -n '1,20p' "$tmp/api.out" >&2; exit 1; }
# No address given: adopt the one this project already pages. This is the mode
# an unattended apply runs in, and the reason the whole script can now be a
# build step rather than something an operator has to remember — a project is
# brought up to date without anyone naming an inbox in ten terraform roots.
#
# It refuses to guess in both directions, and neither refusal is pedantry.
# ZERO channels is a project that has never been bootstrapped: creating one
# would need an address, and the only address available to a build is one it
# invented. MORE THAN ONE is worse than ambiguous — picking either silently
# gives thirteen policies a destination that half the people who set this
# project up do not read, and the incident that proves it is the one nobody
# was paged for.
if [ -z "$EMAIL" ]; then
  adopted="$(json_pairs notificationChannels type \
    | awk -F'\t' '$1=="email" && $3!="" {print $3}' | sort -u)"
  n="$(printf '%s\n' "$adopted" | grep -c . || true)"
  case "$n" in
    1) EMAIL="$adopted"; echo "adopting this project's existing email channel: $EMAIL" ;;
    0) echo "$PROJECT: no email notification channel exists, so there is nothing to adopt — re-run with --email <addr> once to bootstrap it" >&2; exit 2 ;;
    *) echo "$PROJECT: $n email notification channels exist and this script will not choose between them — re-run with --email <addr>:" >&2
       printf '%s\n' "$adopted" | sed 's/^/  /' >&2; exit 2 ;;
  esac
fi

channel="$(json_pairs notificationChannels type \
  | awk -F'\t' -v e="$EMAIL" '$1=="email" && $3==e {print $2; exit}')"

if [ -z "$channel" ]; then
  if [ "$DRY" = "1" ]; then
    echo "would create email channel for $EMAIL in $PROJECT"; channel="DRY-RUN-CHANNEL"
  else
    cat >"$tmp/channel.json" <<EOF
{ "type": "email",
  "displayName": "CI runners oncall",
  "description": "Destination for every CI warm-host runner alert in this project.",
  "labels": { "email_address": "$EMAIL" } }
EOF
    cr_status="$(mon POST notificationChannels "$tmp/channel.json")"
    [ "$cr_status" = "200" ] || {
      echo "$PROJECT: cannot create the notification channel (HTTP $cr_status)" >&2
      sed -n '1,20p' "$tmp/api.out" >&2; exit 1; }
    channel="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1],encoding="utf-8"))["name"])' "$tmp/api.out")"
    echo "created channel $channel"
  fi
else
  echo "channel exists: $channel"
fi

# ── the thirteen policies ────────────────────────────────────────────────────────
# `duration` is what stops each of these paging on a blip, and every controller
# threshold below is deliberately longer than one controller tick.
#
# The two CACHE policies are the exception, and deliberately: their series are
# published once per host BOOT, not once per tick. A `duration` of 600s asks a
# sporadic series to hold a condition across windows it publishes nothing in, so
# it would silence exactly the pool that is failing quietly — few boots, every
# one of them broken. They use duration 0s over a wide alignment window instead,
# which is the same anti-blip guarantee expressed in the units the series has:
# one bad boot in the window is enough, because one bad boot is already the
# whole population.
policy_json() {  # <key> -> a full alertPolicy body on stdout
  # layer_promql <metric> -> the PromQL for one seed-layer series, JSON-escaped
  # (cachelayers). Per pool: in 6h, more than 3 boots did not install the layer
  # AND the pool installed it at least once in 7 days -- or more than 3 boots
  # REFUSED it outright. `unsupported` is what every Windows host reports.
  layer_promql() {
    local sel="{\\\"__name__\\\"=\\\"custom.googleapis.com/ci/$1\\\",\\\"monitored_resource\\\"=\\\"generic_node\\\"$MUTE_PROMQL"
    printf '(sum by (pool) (count_over_time(%s,verdict!~\\"installed|unsupported\\"}[6h])) > 3 and on (pool) sum by (pool) (count_over_time(%s,verdict=\\"installed\\"}[7d])) > 0) or (sum by (pool) (count_over_time(%s,verdict!~\\"installed|absent|unsupported\\"}[6h])) > 3)' \
      "$sel" "$sel" "$sel"
  }
  case "$1" in
    heartbeat) cat <<EOF
{ "displayName": "CI runners / controller dead (no heartbeat 10m)",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}The CI warm-host controller stopped reporting. Jobs will queue and the pool will not scale. Since #308 the controller is a managed group of size 1, so a DELETED one is rebuilt on its own and this alert should clear within a few minutes -- one that does not clear is a controller that boots and cannot tick, not a missing machine. Find the VM with 'gcloud compute instance-groups managed list-instances <name>-controller' (the instance name carries a suffix and changes on every rebuild) and read its ci-controller.service." },
  "conditions": [ { "displayName": "ci_poller_heartbeat absent for 10m",
    "conditionAbsent": { "duration": "600s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_poller_heartbeat\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MEAN" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    blind) cat <<EOF
{ "displayName": "CI runners / scale-in suspended (controller blind to the runner list)",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}The controller cannot read the GitHub runner list, so every host reads reg=unknown and NOTHING is drained. That is the correct fail-safe — a host that cannot be proven idle must not be deleted mid-job — but the pool now holds its hosts indefinitely and the heartbeat still reports 1, so nothing else will tell you. Check the GitHub App installation, the token, and egress from the controller. Fires only on a sustained run: a single blind tick is ordinary API noise." },
  "conditions": [ { "displayName": "ci_runner_list_blind_ticks > 3 for 10m",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 3.0, "duration": "600s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_runner_list_blind_ticks\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    idle) cat <<EOF
{ "displayName": "CI runners / pool not scaling to zero (unpinned idle host)",
  "combiner": "AND_WITH_MATCHING_RESOURCE",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}A warm host with no pin on it has been idle past this pool's drain threshold of ${DRAIN_GRACE}s and was not removed — scale-to-zero is broken and the pool is burning money. Check controller drain logs and the MIG autoscaler. If ci_runner_list_blind_ticks is also non-zero, THAT is the cause and this alert is a symptom.\n\nTHE SECOND CONDITION IS WHAT MAKES THIS READABLE. Idle time alone does not mean a host should have gone: pull-request host affinity holds a host for its pull request deliberately, and such a host reports exactly the idle seconds of one the drain loop forgot. Measured over a week on the busiest repository in this fleet, ci_pin_holds_honoured was non-zero for 565 of 1609 samples on one pool and 508 of 800 on the other — which accounted for very nearly every sample where idle time passed the threshold. On idle time alone this policy opened twenty incidents in that week and every one of them was affinity working as designed, so requiring BOTH conditions on the same resource is the difference between an alert about scale-to-zero and an alert about the pool being used.\n\nAND_WITH_MATCHING_RESOURCE, not AND: the controller publishes both series per pool under a generic_node whose namespace IS the pool name, so matching on the resource is what keeps a pin on one pool from silencing an idle host on another." },
  "conditions": [ { "displayName": "ci_host_idle_seconds_max > ${IDLE_THRESHOLD} for 10m",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": ${IDLE_THRESHOLD}.0, "duration": "600s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_host_idle_seconds_max\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } },
    { "displayName": "ci_pin_holds_honoured < 1 for 10m",
    "conditionThreshold": { "comparison": "COMPARISON_LT", "thresholdValue": 1.0, "duration": "600s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_pin_holds_honoured\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    # THE HOLE IN THE POLICY ABOVE, closed (#1388). `idle` is muted by
    # ci_pin_holds_honoured on purpose, so a pin-hold veto that never lifts
    # silences the one alert that would otherwise catch a pool stuck warm. That is
    # not hypothetical: on 2026-09-29 three pools sat 3/3, 3/3 and 4/4 held with
    # ci_demand = 0 for weeks (#1384), and nothing paged.
    #
    # "Every running host is held" is a RATIO, and the policy says it as one:
    # conditionThreshold's denominatorFilter divides the held count by the
    # running count per series, which needs neither MQL (deprecated) nor PromQL
    # (a second condition schema policy_unchanged() would have to learn). The two
    # series carry the same metric and resource labels, so they pair per pool.
    # GE rather than EQ: drain_decision also vetoes a TERMINATED host, which
    # counts as held but not as running, so a stuck pool can read above 1. A pool
    # at zero divides by zero and produces no point, which is the right answer:
    # there is nothing to hold.
    #
    # 7200s is the controller's PIN_HOLD_MAX. No single hold outlives it, and a
    # run that renews one is demand, so every host held past it with nothing
    # queued is a veto that is not a hold. Both conditions carry that duration and
    # match on the resource, for the same reason `idle` does.
    heldpool) cat <<EOF
{ "displayName": "CI runners / pool cannot reach zero (every host held by a pin, no demand)",
  "combiner": "AND_WITH_MATCHING_RESOURCE",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}Every RUNNING host in this pool has been kept by the pin-hold veto for two hours while nothing is queued, so the pool cannot drain and never will on its own. It is also the state that silences 'pool not scaling to zero': that policy stands down while ci_pin_holds_honoured is non-zero, deliberately, so a veto that never lifts hides behind it.\n\nTwo hours is PIN_HOLD_MAX. No legitimate hold outlives it without a run renewing it, and a renewing run is demand -- so this is not affinity working. It is a hold the controller could not verify and keeps anyway. Read the controller's events: in Cloud Logging, log ci-controller, jsonPayload.event=\"pin-hold-veto\". The hold field says why. read-failed carries the first 300 bytes of gcloud's error; a 404 on the ci/ guest-attribute namespace was #1384 and is fixed in v5.108.0, so a pool still showing it runs a controller template cut before that. no-zone and malformed-hold are the other two WARNING classes. Compare with 'hosts kept on an unverifiable guest-attribute read', which fires on the same events for a PART of a pool.\n\nNothing is lost by waiting to read it: the held hosts are idle. They cost money until the veto lifts or they are deleted by hand." },
  "conditions": [ { "displayName": "ci_pin_holds_honoured / ci_hosts_running >= 1 for 2h",
    "conditionThreshold": { "comparison": "COMPARISON_GE", "thresholdValue": 1.0, "duration": "7200s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_pin_holds_honoured\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MEAN" } ],
      "denominatorFilter": "metric.type=\"custom.googleapis.com/ci/ci_hosts_running\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "denominatorAggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MEAN" } ] } },
    { "displayName": "ci_demand < 1 for 2h",
    "conditionThreshold": { "comparison": "COMPARISON_LT", "thresholdValue": 1.0, "duration": "7200s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_demand\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    queue) cat <<EOF
{ "displayName": "CI runners / queue starved (job waiting past the boot budget)",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}A queued job has waited ${QUEUE_WAIT}s without a slot — this pool's register_grace_seconds of ${REGISTER_GRACE}s plus one alignment window, which is the longest a COLD start is allowed to take. Either the pool hit max_hosts, hosts failed to boot, or the runner agent is offline. Compare ci_hosts_running with ci_mig_target_size, then read the host serial logs.\n\nThe threshold is derived rather than fixed because the fixed one was wrong in the only way that matters: at 600s it equalled the Linux boot budget exactly, so a single job arriving at a pool scaled to zero raced its own alert, and on a Windows pool — where the module floors register_grace_seconds at 1200 — it fired at half the boot time the pool was configured to permit. Pass --register-grace-seconds whenever the pool overrides it.\n\nBEFORE BELIEVING THIS ONE, LOOK AT HOW LONG THE WAIT IS, AND AT THE CLOCK. A wait that equals the time since UTC midnight is the controller reporting the age of midnight, not the age of a job: the demand sweep writes a sentinel into the stamp column for a run with no queued job, and GNU date resolves that sentinel — and 0, and Z, and the empty string — to today at 00:00:00 with exit status 0. Fixed in #518 by testing the token's shape before parsing it; a pool still reporting the sawtooth is running a controller from an instance template cut before that, so check the template's date before investigating the pool. Otherwise a wait of hours on a pool with spare max_hosts is genuine: list the repository's queued runs by age and find what no host will take." },
  "conditions": [ { "displayName": "ci_queue_wait_seconds_max > ${QUEUE_WAIT} for 15m",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": ${QUEUE_WAIT}.0, "duration": "900s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_queue_wait_seconds_max\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    drain) cat <<EOF
{ "displayName": "CI runners / drain failing",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}The controller's drain loop is erroring. Hosts either leak (cost) or are deleted mid-job (flaky CI). Read the drain verdicts in the controller log." },
  "conditions": [ { "displayName": "ci_drain_verdicts{outcome=error} > 0 for 15m",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 0.0, "duration": "900s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_drain_verdicts\" AND resource.type=\"generic_node\"${MUTE_FILTER} AND metric.labels.outcome=\"error\"",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    slowtick) cat <<EOF
{ "displayName": "CI runners / tick approaching the watchdog threshold",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}A controller tick is taking longer than ${SLOW_TICK}s — four fifths of this pool's watchdog threshold of ${WATCHDOG_THRESHOLD}s (max(300, poll_interval_seconds * 10), with poll_interval_seconds=${POLL}). This is the precursor to a total blackout, not a slowdown: once a tick outlasts the threshold the watchdog restarts the controller mid-tick, the restart prevents the heartbeat that would have stopped it, and every series — heartbeat included — goes absent while systemd still reports active (running). Two pools in this fleet ran that way for hours on 2026-08-14. Demand costs one API call per active workflow run, so the usual cause is a busier repository; lower demand_budget_seconds, or raise poll_interval_seconds AND re-run this script so the threshold follows the wider watchdog window. Check ci_demand_runs_skipped.\n\nFour fifths and not half, which is what this was until it was measured: half the window is the middle of the healthy range, not a precursor to anything. A pool polling every 20s has a 300s window, and a 150s tick is ordinary on a busy repository — over one week this policy opened ten incidents at half and every one of them peaked at 179s, nowhere near exhausting a window nothing was close to exhausting. At four fifths there is still a full tick of warning before the watchdog restarts anything." },
  "conditions": [ { "displayName": "ci_tick_seconds > ${SLOW_TICK} for 10m",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": ${SLOW_TICK}.0, "duration": "600s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_tick_seconds\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    cachestale) cat <<EOF
{ "displayName": "CI runners / cache snapshot going stale",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}Hosts are booting on a shared-cache snapshot older than ${CACHE_STALE_HOURS}h, so the publishing run has stopped producing one. Nothing is broken yet — a stale snapshot is still hydrated, and hosts keep serving jobs — which is why this needs an alert: the failure is a scheduled workflow that quietly stopped, and it stays invisible until the age passes the pool's cache_snapshot_max_age_hours and every host starts cold. Check the publish-cache-snapshot workflow's last run and the pointer object (gcloud storage cat gs://<bucket>/cache/<pool>/current). Read next to ci_cache_snapshot_bytes: a snapshot that stopped growing is a publish that started failing before this did." },
  "conditions": [ { "displayName": "ci_cache_snapshot_age_hours > ${CACHE_STALE_HOURS}",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": ${CACHE_STALE_HOURS}.0, "duration": "0s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_cache_snapshot_age_hours\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "3600s", "perSeriesAligner": "ALIGN_MAX" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    cachefail) cat <<EOF
{ "displayName": "CI runners / cache hydrate failing on a configured pool",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}Hosts in a pool that HAS a snapshot bucket are registering without the shared cache. The layer fails open by design, so nothing is red: jobs run, they just run cold, and the only other symptom is CI getting slower over weeks. The verdict label says which of the dozen exits was taken — no-snapshot and bad-pointer mean the publish side, too-old, too-big and too-big-expanded mean a bound (the last one means the archive decompressed to more than eight times its own size, so the host refused it rather than unpack part of it), download-timeout and unpack-timeout mean cache_hydrate_budget_seconds is too small for the snapshot's size, scan-refused means the archive failed the host's own safety scan and SHOULD be investigated as a publish that produced something a host would not unpack. not-configured is excluded here: it is the correct steady state for a pool with no bucket, and paging on it would page every pool that never wanted this feature — a host that could not READ its configuration reports no-metadata-server instead, which is included. Read /var/log/ci-runner-startup.log on a recent host." },
  "conditions": [ { "displayName": "ci_cache_hydrate_verdict{verdict!=hydrated,not-configured} > 0",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 0.0, "duration": "0s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_cache_hydrate_verdict\" AND resource.type=\"generic_node\"${MUTE_FILTER} AND metric.labels.verdict!=\"hydrated\" AND metric.labels.verdict!=\"not-configured\"",
      "aggregations": [ { "alignmentPeriod": "3600s", "perSeriesAligner": "ALIGN_SUM" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    # The git seed and the action archives (#1859) fail OPEN on a host: a
    # snapshot without them boots fine, every job fetches again, and nothing is
    # red. On 2026-12-21 one pool had reported both `absent` on every boot for
    # five days (#1930). `absent` alone cannot be the trigger -- it is the
    # correct steady state for every pool that never ships these layers -- so
    # the condition is "absent here, after this pool HAD the layer": more than 3
    # non-installed boots in 6h on a pool that installed it within 7 days. A
    # REFUSED layer (anything but installed, absent or Windows' unsupported) pages
    # on any pool. PromQL, because a threshold condition cannot join one series
    # against another series' history; a PromQL condition must stand alone in
    # its policy, which is why this is not a third condition on cachefail.
    cachelayers) cat <<EOF
{ "displayName": "CI runners / git seed or action archives gone from a pool that had them",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}Hosts of this pool are booting without the git object seed or the action-archive cache that the same pool installed within the last week, or a host refused one. Both layers fail open, so jobs stay green and simply fetch the whole repository and every action from GitHub again -- through the egress path the layers exist to keep them off, and in a pool that size that is the cause of checkout stalls, not a symptom of them (#1930). Causes, in order: a publisher of this pool that does not ship the layer replaced the pointer (more than one writer to cache/<pool>/current; publish-cache-snapshot.sh now refuses that and logs 'layers: refusing to replace'); the publisher's checkout was shallow (a seed needs full history); the action downloads all failed at publish time. Read the 'layers:' lines of the last publish run and /var/log/ci-runner-startup.log on a recent host ('git seed' / 'action archives'). The verdict label on ci_cache_git_seed / ci_cache_action_archives names a refusal reason when it is not absent." },
  "conditions": [ { "displayName": "ci_cache_git_seed / ci_cache_action_archives not installed > 3 in 6h on a pool that installed them within 7d",
    "conditionPrometheusQueryLanguage": { "duration": "0s", "evaluationInterval": "300s",
      "query": "$(layer_promql ci_cache_git_seed) or $(layer_promql ci_cache_action_archives)" } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    slotsmissing) cat <<EOF
{ "displayName": "CI runners / capacity on paper only (slots registered short of slots built)",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}Hosts are RUNNING and past their registration grace, and fewer runner agents answer than the pool was built with. This is the one alert that separates 'the pool is fine and jobs are queuing' from 'the pool is not there': ci_slots_total is arithmetic — hosts x slots — so it reads identically whether every agent registered or none did, and every other series stays green through every one of the failures below.\n\nRead ci_slots_registered next to ci_slots_total to size the gap, then the host serial log. Four causes, in rough order of likelihood -- three that a host arrives at on its own, then a fourth the pool inflicted on itself, in its own paragraph below. First the three: a host that registered NOTHING (its config.sh never completed — check the registration token and egress to github.com); a host whose slot units died before the agent started (a truncated generated hook is 203/EXEC, and the host still reports healthy); or a slot the host's own sweep CONDEMNED after CONDEMN_MAX consecutive failures to reach a clean state, which is the sweep working — the slot was failing every job it claimed — and grep 'taking it out of service' in the host's syslog will say so.\n\nA fourth cause, and the one that used to persist longest: a drain that was ABORTED after deregistering some of the host's agents. The abort is correct — GitHub answers 422 for an agent executing a job, and the worker gates stop for a live Runner.Worker — but it does not put the removed agents back, and agents here are not --ephemeral with Restart=no units, so those slots stay gone. Since v5.93.0 the pool recovers this itself: a host whose registration reads 'partial' continuously past the hysteresis window — max(register_grace, 960s), the floor being the slot sweep's own worst case, so the rule cannot race a slot that is coming back — is retired for capacity-lost on the ordinary cordon-then-retire path, and the autoscaler rebuilds it. So a host in that state raising THIS alert means the recovery did not act either — read ci_recycle_verdicts and expect skip-partial-grace climbing during the hysteresis window, then either retired, or a skip reason naming what blocked it (at-capacity is a budget of one already spent elsewhere; disabled is recycle_max_unavailable = 0).\n\nA controller that cannot read the runner list contributes to neither side of this, by construction, so an unreadable API cannot raise it. Sustained non-zero only, for thirty minutes: a host replaced mid-window is excluded by the grace, but a rolling recycle still ticks it, and at fifteen minutes a recycle that paused between hosts — which is what a cordon does, one host at a time — outlasted the window and paged for a pool being upgraded exactly as intended." },
  "conditions": [ { "displayName": "ci_slots_missing > 0 for 30m",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 0.0, "duration": "1800s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_slots_missing\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MIN" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    parked) cat <<EOF
{ "displayName": "CI runners / a green pull request cannot enter the merge queue",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}An open pull request has every check green and can NEVER be merged, because it fails one of the queue's entry conditions. Read the metric's \`reason\` label for which one: \`draft\` (nobody promoted it out of draft), \`base\` (it targets a branch the queue does not admit — usually a sibling feature branch an agent session stacked it on), or both.\n\nThis is the only alert here that fires on a state every other surface reports as healthy. Mergify does not fail an unmet entry condition, it reports NEUTRAL, which renders as a grey dot beside forty green ticks: no red check, no comment, no timer. Two repositories in this fleet reported 'CI is making no progress' in one week and neither had a failing job: two green DRAFTS nobody promoted in one, and a pull request BASED on a sibling feature branch in the other. Both were found days later by a human wondering why something had not landed.\n\nThe controller's log names the pull request number: grep 'cannot enter the merge queue' in the controller's syslog. Fix it in the repository — promote the draft, or retarget the base — not here. Read with max() across pools: the count is a REPOSITORY fact and every pool on the controller publishes the same one.\n\nA long window on purpose. A draft opened and promoted within the hour is somebody working, not an incident; only a pull request that stays finished-and-parked is worth a page. If ci_parked_prs_skipped is non-zero the count is a lower bound — the sweep hit its budget or its candidate ceiling." },
  "conditions": [ { "displayName": "ci_prs_green_and_unqueued > 0 for 60m",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 0.0, "duration": "3600s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_prs_green_and_unqueued\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    parkeddenied) cat <<EOF
{ "displayName": "CI runners / the parking sweep is being refused",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}GitHub is refusing the parking sweep, so the alert above it can never fire. This is the watcher's watcher, and it exists because the feature it guards fails by looking healthy: a sweep that is refused publishes an unbroken ci_prs_green_and_unqueued of ZERO, which is precisely what a repository with nothing parked publishes.\n\nThe sweep makes two calls and either can be the refused one, so read the log line before granting anything: listing open pull requests needs \`pull_requests: read\`, and \`commits/<sha>/check-runs\` needs \`checks: read\`. Almost always the GitHub App installation for this repository holds the older permission set. Nothing else about the controller degrades - demand, draining and recycling all keep working, which is why nobody notices. Grant the permission on the App, then ACCEPT it on the installation: a permission added to an App stays pending until the installation approves it, and a pending permission behaves exactly like one that was never granted.\n\nDistinct from ci_parked_prs_skipped on purpose. Skipped means the sweep ran out of budget and will retry; this means it was refused and will be refused again in five minutes, forever. Grep 'parked sweep: DENIED' in the controller's syslog for the status GitHub actually returned - 401 is a bad App key or installation id rather than a missing permission, and 404 on a sha the same token just listed is a permission answer wearing another number.\n\nRead with max() across pools, like everything else the controller publishes per repository. Fires after 30m: a single refused sweep during a GitHub incident is not worth a page, five in a row is." },
  "conditions": [ { "displayName": "ci_parked_sweep_denied > 0 for 30m",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 0.0, "duration": "1800s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_parked_sweep_denied\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    applystale) cat <<EOF
{ "displayName": "CI runners / this project has stopped receiving runner infrastructure",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}The Cloud Build trigger that applies this project's runner infrastructure is not landing changes any more. Nothing else in this project can report that, and this alert is the only reason it is not invisible.\n\nWhy it hides. A trigger's build config is validated when a build FIRES, not when Terraform creates it. A config that outgrows one of Cloud Build's two size cliffs — 10,000 characters per build-step argument, and roughly 128 KiB for the whole config — is REFUSED at submit: a FAILURE lasting a fraction of a second, with no build log, no steps, and the entire explanation in the build's own \`statusDetail\`. The audit entry Cloud Logging does keep is severity NOTICE with \`granted: true\` and an empty status, indistinguishable from a healthy build being created, so no log-based metric can tell them apart. Meanwhile the pool keeps serving jobs on whatever configuration it had when the refusal started, every other policy here stays green, and the trigger looks correct in the console. \`ci-runner-apply-entity-platform\` sat like that from 2026-08-30 and was found by hand the next day, by somebody doing something else.\n\nThree conditions, and WHICH one fired decides what you do:\n\n- **ci_apply_build_failed** — the newest apply build did not succeed. Read its explanation first, because a refusal says nothing in the log. Ask for a page and pick the apply build out of it rather than taking the newest build in the project, which in a project that builds anything else is somebody else's: \`gcloud builds list --project <id> --region <region> --limit 50 --format='value(substitutions.TRIGGER_NAME,status,statusDetail,createTime)' | grep '^ci-runner-apply-' | head -1\`. If statusDetail names a size limit, the trigger CANNOT REPAIR ITSELF — the build that would apply the fix is the build being refused — and recovery is one out-of-band \`gcloud builds submit\` per project, described in docs/applying-runner-infra.md.\n- **ci_apply_build_missing** — no apply build at all in this project's recent history. The trigger is not firing, which produces no failure to find; check that the scheduler job and the trigger still exist and that \`apply_schedule\` is set.\n- **ci_apply_check_denied** — the CHECK is refused, so the two conditions above are stale rather than green. The controller needs \`roles/cloudbuild.builds.viewer\`; grep 'apply check: DENIED' in the controller's syslog.\n\nThe age condition is the half that catches a trigger which quietly stopped firing, and it is set at two days because the apply runs daily. Read every series with max() across pools: they are PROJECT facts published under each pool's label, exactly like the heartbeat." },
  "conditions": [
    { "displayName": "ci_apply_build_failed > 0 for 30m",
      "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 0.0, "duration": "1800s",
        "filter": "metric.type=\"custom.googleapis.com/ci/ci_apply_build_failed\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
        "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } },
    { "displayName": "ci_apply_build_missing > 0 for 30m",
      "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 0.0, "duration": "1800s",
        "filter": "metric.type=\"custom.googleapis.com/ci/ci_apply_build_missing\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
        "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } },
    { "displayName": "ci_apply_check_denied > 0 for 30m",
      "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 0.0, "duration": "1800s",
        "filter": "metric.type=\"custom.googleapis.com/ci/ci_apply_check_denied\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
        "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } },
    { "displayName": "ci_apply_build_age_seconds > 2 days for 1h",
      "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 172800.0, "duration": "3600s",
        "filter": "metric.type=\"custom.googleapis.com/ci/ci_apply_build_age_seconds\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
        "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    hostvanished) cat <<EOF
{ "displayName": "CI runners / a host went away under a running job",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "${MUTE_NOTE}A job was found RUNNING on a host that no longer exists. The controller cancels the run so it reports something, and this counts the jobs it found.\n\nWhy it is worth a page rather than a line in a log: a slot that dies holding a job produces NO SIGNAL. GitHub leaves the check run \`in_progress\` with nothing behind it — not success, not failure, not cancelled — until its own 24-hour timeout. Nothing is red, nothing is queued, the pool reports healthy, and the job simply never finishes. Everything waiting on that status then waits out ITS timeout instead: a merge queue does not read a missing status as a failure, it reads it as 'still checking' and holds the entry for its full window before dequeuing on a timeout that names no cause. Measured on one repository, that is 150 minutes spent on a pull request whose own CI had been green for hours.\n\nSo the cancellation is the REMEDY, not the incident. The incident is upstream, and it is one of: a slot poisoned mid-run, an agent that stopped answering, host maintenance or an operator delete-instances against a busy host, or a MIG recreate. Grep 'went away under a running job' in the controller's syslog for the instance name, then look at that slot's history — a host that appears here repeatedly is a host to recycle, not a job to re-run.\n\nTwo clocks have to run out before anything is cancelled, and the absence clock is required: the controller refuses this verdict entirely unless it can say how long the host has been continuously missing from the MIG list, and a tick with no host list at all resets every clock rather than advancing it. A false positive here is live work thrown away, so the rule is deliberately slower than the queued-job equivalent.\n\nRead with max() across pools. Fires on any occurrence within the window — this is not a rate to tolerate." },
  "conditions": [ { "displayName": "ci_pinned_jobs_host_vanished > 0 for 15m",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 0.0, "duration": "900s",
      "filter": "metric.type=\"custom.googleapis.com/ci/ci_pinned_jobs_host_vanished\" AND resource.type=\"generic_node\"${MUTE_FILTER}",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_MAX" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    egressdenied) cat <<EOF
{ "displayName": "CI runners / egress refused",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "A warm host tried to open an outbound connection the runner firewall refused. Read the entries — logName compute.googleapis.com/firewall, jsonPayload.disposition=DENIED — for the destination address and port. Two very different causes, and the log tells them apart: an ordinary port the pool legitimately needs and nobody added (add it to egress_tcp_ports, or to database_egress_ports if it is a database on a private address), or a job reaching somewhere it has no business reaching, which is a warm host running third-party code from a lockfile. Before this metric existed the first case looked like a test client hanging until the job timed out, and the second looked like nothing at all. Fires on a sustained run, not a single refusal: one blocked probe is ordinary." },
  "conditions": [ { "displayName": "ci_egress_denied > 0 for 15m",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 0.0, "duration": "900s",
      "filter": "metric.type=\"logging.googleapis.com/user/ci_egress_denied\" AND resource.type=\"gce_instance\"",
      "aggregations": [ { "alignmentPeriod": "300s", "perSeriesAligner": "ALIGN_SUM" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    # The per-host half of heldpool. A host the controller keeps because it could
    # not READ the host's guest attributes is invisible in every series: the
    # beacon keep is not a pin hold, so ci_pin_holds_honoured never moves, and a
    # pin veto on some hosts of a pool never reaches the ratio above. The events
    # are the only record. Both are throttled to one per host per 10 minutes
    # while the state lasts, so a 1200s sum window always holds one for a failure
    # that is still going on, and the 2h duration is PIN_HOLD_MAX again.
    #
    # Log-based, so it keys on the CONTROLLER's gce_instance and carries no pool
    # label -- like egressdenied, --muted-pool cannot exclude it, and it does not
    # claim to.
    unverifiedkeep) cat <<EOF
{ "displayName": "CI runners / hosts kept on an unverifiable guest-attribute read",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "The controller has spent two hours keeping hosts it could not ask about. Every drain and every recycle reads the host's ci/ guest attributes first, and a read that fails KEEPS the host: that is the right fail-safe for one tick, because a host that cannot be proven idle must not be deleted mid-job, and the wrong one for two hours, because it means those hosts will never drain.\n\nTwo events feed this, both WARNING, both in Cloud Logging under log ci-controller: jsonPayload.event=\"beacon-read-failed\" (the idle beacon could not be read; the status and error fields carry gcloud's exit and first 300 bytes) and jsonPayload.event=\"pin-hold-veto\" at WARNING (a pin hold the controller could not verify -- read-failed, no-zone or malformed-hold in the hold field). Group them by jsonPayload.host and jsonPayload.pool. A 403 naming guest attributes is an org policy and reads differently; a 429 is the 10-reads-per-minute-per-instance quota; a 404 on the ci/ namespace is #1384, fixed in v5.108.0, on a controller cut before it.\n\nThis keys on the controller's VM, not a pool, so --muted-pool does not reach it. When EVERY host of a pool is held this way, 'pool cannot reach zero' fires as well, and that one names the pool." },
  "conditions": [ { "displayName": "ci_unverified_host_keeps > 0 for 2h",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 0.0, "duration": "7200s",
      "filter": "metric.type=\"logging.googleapis.com/user/ci_unverified_host_keeps\" AND resource.type=\"gce_instance\"",
      "aggregations": [ { "alignmentPeriod": "1200s", "perSeriesAligner": "ALIGN_SUM" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    # The HOSTS' own account of a slot that could not be made clean (#1403).
    # Until the log shipper these lines reached the host's journal and nothing
    # else, so a slot condemned for burning jobs -- or a reset failing closed on
    # every host at once, which #1394 made likelier by design -- could be read
    # only from a shell on the VM. ci_slots_missing sees a condemned slot as a
    # gap in capacity, thirty minutes later and without the reason; this sees
    # the reset say it, on the host that said it.
    #
    # Keyed on the host's gce_instance, like the other log metrics, so
    # --muted-pool cannot reach it; the entry's own labels carry pool and host.
    # Any occurrence in ten minutes: none of these lines is ordinary.
    slotreset) cat <<EOF
{ "displayName": "CI runners / a slot failed its reset (condemned, or refused clean)",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "A host's slot reset refused to call a slot clean, or the slot sweep took a slot out of service. Both are the reset working -- it fails CLOSED, so the slot stops taking jobs rather than run one on a previous job's leftovers -- and both mean a slot, or a whole host, is not serving.\n\nRead the lines: in Cloud Logging, log ci-slot-lifecycle, grouped by labels.host and labels.pool (jsonPayload.identifier is the tool, jsonPayload.message the verdict). Four phrases feed this metric:\n\n- **is not the socket it listens on** / **reads as foreign** -- the slot's docker socket name no longer points at its own daemon: a job moved or replaced it, so no container was reclaimed (#1392). One slot is a job doing something odd; every slot on every host is a reset regression, and the pool is failing closed.\n- **refusing to call this slot clean** -- a process of the last job would not die, or the slot user's uid could not be resolved.\n- **taking it out of service** -- CONDEMN_MAX consecutive failures to reach a clean state; the sweep condemned the slot. ci_slots_missing will follow.\n\nA slot comes back on its own once a reset earns the marker ('clean again after being condemned' in the same log). A host whose slots keep landing here is a host to recycle.\n\nThe log itself is NOT job-proof: the shipper sends only root's lines under the slot tools' tags, but some of those lines quote text a job chose (a tool-cache directory name, the slot daemon's own error, an argument passed to pin-hold). The METRIC is what a job cannot trip: each condition is one full sentence, anchored at both ends, under the one tool that writes it. So read the entries that match it, not a free-text search of the log." },
  "conditions": [ { "displayName": "ci_slot_reset_failures > 0 in 10m",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 0.0, "duration": "0s",
      "filter": "metric.type=\"logging.googleapis.com/user/ci_slot_reset_failures\" AND resource.type=\"gce_instance\"",
      "aggregations": [ { "alignmentPeriod": "600s", "perSeriesAligner": "ALIGN_SUM" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
    # Runners that GitHub refuses (#1676). On 2026-11-05 every agent of every
    # pool registered and stopped about 3s later, because the baked runner
    # version was deprecated; the only record was each slot's own
    # _diag/Runner_*.log. The slot loop now says it, under ci-slot-loop, and
    # backs off. One early stop is noise (a deregistration race); four from one
    # host in ten minutes is every slot of it being turned away.
    runnerfastexit) cat <<EOF
{ "displayName": "CI runners / runners stop seconds after registering (GitHub refusing them?)",
  "combiner": "OR",
  "documentation": { "mimeType": "text/markdown", "content":
    "A host's slots keep registering a runner that stops within a minute without taking a job. The slot loop backs off (30s doubling to 15 min) so a refused fleet does not spend the App installation's hourly API budget, but no job runs on that host.\n\nRead the lines: in Cloud Logging, log ci-slot-lifecycle, jsonPayload.identifier=ci-slot-loop, grouped by labels.host and labels.pool. Two sentences feed this metric:\n\n- **stopped Ns after it started without taking a job** -- the agent exited early.\n- **GitHub refused runner N as a deprecated version** -- the slot's _diag/Runner_*.log carries GitHub's deprecation message. The image bakes a runner GitHub no longer serves: rebuild it with a current runner and roll the hosts (docs/applying-runner-infra.md, 'Rolling a new runner version out'). The daily runner-version workflow should have warned first; check its standing issue.\n\nWithout the second line, read /opt/ci/slots/<n>/_diag/Runner_*.log on the host: a revoked App key, a removed runner group, or a label GitHub rejects all look the same from here." },
  "conditions": [ { "displayName": "ci_runner_fast_exits > 3 in 10m",
    "conditionThreshold": { "comparison": "COMPARISON_GT", "thresholdValue": 3.0, "duration": "0s",
      "filter": "metric.type=\"logging.googleapis.com/user/ci_runner_fast_exits\" AND resource.type=\"gce_instance\"",
      "aggregations": [ { "alignmentPeriod": "600s", "perSeriesAligner": "ALIGN_SUM" } ] } } ],
  "notificationChannels": [ "$channel" ] }
EOF
    ;;
  esac
}

# ── log-based metrics ─────────────────────────────────────────────────────────
# The egress record is a LOG, not a series, so the one alertable fact in it has
# to be counted into a metric first. Only the refusals: counting the allows
# would be a metric that rises with build volume and says nothing, and the
# allowed destinations are answered by egress-destinations.sh against a reviewed
# baseline — a question about novelty, which no threshold can express.
#
# Created before the policy, because a policy naming a metric type Cloud
# Monitoring has never seen is rejected outright.
# A log metric this account may not write must NOT take the rest of the sync
# with it, and for most of this script's life it did. Under `set -euo pipefail`
# an unchecked failure here ends the script BEFORE the policy loop below, so a
# single denied permission skipped all fourteen policies rather than the one
# that needed the metric.
#
# Measured 2026-09-20: five of the ten pool projects — including ones whose
# apply had been green for months — held no `logging.logMetrics.create`, so
# `ci_egress_denied` 403'd on every run, the loop never ran in any of them, and
# the thirteen policies that existed were residue from an older bootstrap. The
# fourteenth, `applystale`, was added after that bootstrap and was therefore
# MISSING FROM ALL FIVE — the alert whose whole job is to report a
# project that has stopped applying. Two projects then stopped applying for
# three weeks and were found by hand. The step is non-blocking by design, so
# nothing turned red the entire time.
#
# Failing soft costs exactly the egress alert: the policy naming this metric is
# answered "Cannot find metric", lands in `deferred` below, is reported by name,
# and still exits non-zero. Blast radius now matches the cause.
log_metric_denied=""

ensure_log_metric() {  # <name> <description> <filter>
  local name="$1" desc="$2" filter="$3" verb=create
  # `describe` is also the permission probe: an account that cannot read the
  # metric cannot write it either, and both land on the create path, which
  # reports the real error rather than a misleading "already exists".
  g logging metrics describe "$name" >/dev/null 2>&1 && verb=update
  if [ "$DRY" = "1" ]; then echo "$PROJECT: would $verb log metric $name"; return 0; fi
  if g logging metrics "$verb" "$name" --description="$desc" --log-filter="$filter" >/dev/null 2>"$tmp/logmetric.err"; then
    echo "$PROJECT: ${verb}d  log metric $name"
    return 0
  fi
  # This branch catches EVERY failure of the write, not only a 403 — a bad
  # filter, a transient API error and a missing grant all land here. So lead
  # with gcloud's own words and make the IAM advice conditional on them;
  # asserting "you lack a permission" would send an operator hunting a grant
  # they already hold while the real error scrolls past.
  echo "$PROJECT: cannot $verb log metric $name — the policy that names it is deferred below, the rest still sync" >&2
  sed -n '1,5p' "$tmp/logmetric.err" >&2
  # This branch runs for EVERY failure of the write, so the remediation is
  # matched against what gcloud actually said rather than listed as a menu. A
  # menu is not free: an operator reading IAM advice under a bad-filter error
  # audits a grant they already hold, which is the failure this whole script
  # exists to stop producing.
  case "$(cat "$tmp/logmetric.err")" in
    *PERMISSION_DENIED*|*"Permission denied"*)
      # Name the verb that was actually refused: telling an operator to grant
      # `create` when `update` was denied sends them to a grant they have.
      echo "  This is an IAM denial: the account needs logging.logMetrics.$verb." >&2
      echo "  Grant the whole custom role ciRunnerApplyLogMetrics — all of" >&2
      echo "    logging.logMetrics.create/get/list/update, not $verb alone." >&2
      echo "  Re-running will not clear this." >&2
      ;;
    *ALREADY_EXISTS*|*"already exists"*)
      # IAM too, despite never saying so, and only reachable on the create
      # path: `describe` above is silent on failure, so an account holding
      # `create` but not `get` fails the probe, takes the create path against
      # a metric that is already there, and is refused forever.
      echo "  This is also IAM, though it does not say so: the metric exists" >&2
      echo "    but the account could not READ it (logging.logMetrics.get), so" >&2
      echo "    the probe above fell through to create." >&2
      echo "  Grant the whole custom role ciRunnerApplyLogMetrics — all of" >&2
      echo "    logging.logMetrics.create/get/list/update, not create alone." >&2
      echo "  Re-running will not clear this." >&2
      ;;
    *)
      echo "  This is NOT an IAM denial — do not go grant anything yet. Check" >&2
      echo "    the log filter this script passes, then re-run: a transient API" >&2
      echo "    fault clears on its own." >&2
      ;;
  esac
  log_metric_denied="${log_metric_denied}${name}"$'\n'
  return 0
}

ensure_log_metric ci_egress_denied \
  "Outbound connections the CI runner firewall refused. Non-zero is either a port the pool needs and nobody added, or a job reaching somewhere it should not." \
  'logName:"compute.googleapis.com%2Ffirewall" AND jsonPayload.rule_details.direction="EGRESS" AND jsonPayload.disposition="DENIED"'

# The controller's own events (flush_events in controller-startup.sh), not a
# platform log: `ci-controller` is the log it writes, `event` the field it keys
# on. Only WARNING, because pin-hold-veto is also sent at INFO for a live hold,
# which is affinity working and must not count. Matched on the log's short name
# so the filter names no project.
ensure_log_metric ci_unverified_host_keeps \
  "Controller events for a host kept because its guest attributes could not be read or verified: beacon-read-failed, and pin-hold-veto at WARNING. Sustained non-zero is hosts that will never drain." \
  'logName:"logs/ci-controller" AND severity=WARNING AND (jsonPayload.event="beacon-read-failed" OR jsonPayload.event="pin-hold-veto")'

# The HOSTS' slot-tool lines, as the log shipper in host-startup.sh sends them
# (log `ci-slot-lifecycle`, one entry per journal line, the verdict in
# jsonPayload.message).
#
# EACH CONDITION IS A WHOLE `say` TEMPLATE, ANCHORED, UNDER ITS OWN TOOL'S TAG
# (#1410 review). Root writes these lines, but some root lines under the same
# tags carry text a job chose: a directory name in the slot's tool cache (the
# TOOL CACHE MISS line), the slot's own daemon's error (docker_said), and an
# argument appended to pin-hold through sudo. A bare phrase anywhere in the
# message let any of those forge a page. So every condition names the tag AND
# matches the full sentence from `^slot <n>: ` to `$`, with only the fields the
# reset itself computes left open -- and those as [^ ]+ or [0-9]+, never .*.
# No backslashes, so the Logging string escaping cannot change the regex.
# alert-slot-reset.selftest.sh pins each one against the `say` that writes it
# and runs the forgeries against it. The condemn template, not "condemned": the
# recovery line says "clean again after being condemned", and must not page.
ensure_log_metric ci_slot_reset_failures \
  "Slot resets that failed closed or condemned a slot, from the hosts' ci-slot-lifecycle log: a socket that is not the slot daemon's, a slot refused as clean, a slot taken out of service." \
  'logName:"logs/ci-slot-lifecycle" AND ((jsonPayload.identifier="ci-slot-reset" AND jsonPayload.message=~"^slot [0-9]+: its daemon is running but [^ ]+ is not the socket it listens on -- a job moved or replaced it, so no container was reclaimed and the slot is not clean$") OR (jsonPayload.identifier="ci-slot-reset" AND jsonPayload.message=~"^slot [0-9]+: [^ ]+ reads as foreign$") OR (jsonPayload.identifier="ci-slot-reset" AND jsonPayload.message=~"^slot [0-9]+: could not resolve the uid of [^ ]+ -- refusing to call this slot clean$") OR (jsonPayload.identifier="ci-slot-reset" AND jsonPayload.message=~"^slot [0-9]+: [0-9]+ process[(]es[)] of the last job would not die -- refusing to call this slot clean$") OR (jsonPayload.identifier="ci-slot-loop" AND jsonPayload.message=~"^slot [0-9]+: [0-9]+ consecutive failures to reach a clean state — taking it out of service rather than letting it keep winning jobs it will burn$"))'

# The slot loop's fast-exit lines (#1676, fast_exit in host-startup.sh), held
# to the same rule: whole sentences, anchored, under ci-slot-loop, numbers only
# in the open fields. alert-runner-fast-exit.selftest.sh pins both against the
# `say` that writes them.
ensure_log_metric ci_runner_fast_exits \
  "Runners that stopped within a minute of registering without taking a job, and runners GitHub refused as a deprecated version, from the hosts' ci-slot-lifecycle log." \
  'logName:"logs/ci-slot-lifecycle" AND ((jsonPayload.identifier="ci-slot-loop" AND jsonPayload.message=~"^slot [0-9]+: runner [0-9]+ stopped [0-9]+s after it started without taking a job -- registering again in [0-9]+s$") OR (jsonPayload.identifier="ci-slot-loop" AND jsonPayload.message=~"^slot [0-9]+: GitHub refused runner [0-9]+ as a deprecated version -- the image must be rebuilt with a current runner$"))'

# ── metric descriptors ────────────────────────────────────────────────────────
# An alert policy cannot be created against a metric type Cloud Monitoring has
# never seen: the API answers "Cannot find metric(s) that match type = ...".
# Left implicit, that makes the alert depend on the pool having already run,
# which is backwards — the window a new pool most needs watching is its first
# hour. Declaring the descriptor here lets alerting be provisioned BEFORE the
# controller ever publishes.
#
# GAUGE/DOUBLE matches what telemetry.sh writes. A descriptor that disagrees is
# not a cosmetic difference: the write is rejected and the series stays empty
# while every dashboard shows a metric that simply has no data.
#
# THE LABELS MATTER TOO, and only for some filters, which is why this took a
# while to see. A policy that selects a label by EQUALITY is accepted against a
# descriptor that declares no labels at all — `ci_drain_verdicts` with
# `metric.labels.outcome="error"` syncs happily. A policy that NEGATES one is
# not: `metric.labels.verdict!="hydrated"` is answered
# `Cannot find metric(s) that match type = ... label = "verdict"`, a 404 naming
# the label. So a descriptor declared here without its labels blocks its own
# alert permanently, and does it wearing the costume of the deferred-404 case
# below — "come back once a host has published" — which will never come true,
# because the descriptor already exists and it is the label that is missing.
# Declare the labels for every metric that carries one.
#
# POSTing a type that already exists UPDATES it rather than conflicting (200,
# not 409), so adding a label to this list is enough: there is no delete step and
# the existing points survive.
#
# Observed and deliberately relied on: a label declared with no data behind it
# does NOT come back on a later GET — the descriptor reads as label-less again.
# The declaration still counts where it matters, because policy validation
# happens at write time and the policy, once created, persists. The consequence
# for the code below is that the "already complete" check never matches for a
# label with no points yet, so a labelled descriptor is simply re-POSTed on every
# run. That is the safe direction to fail in, and it is why the check is written
# as "skip only if every label is already visible" rather than "skip if present".
#
# Done over REST, not gcloud: there is no `gcloud monitoring metrics-descriptors`
# group at all. An existence check written as `gcloud ... describe >/dev/null
# 2>&1` therefore fails for EVERY metric, including the ones already there, and
# the script silently re-POSTs on every run — the check reports "absent" whether
# the descriptor is absent or the command does not exist.
ensure_descriptor() {  # <short name> <description> [label ...]
  local short="$1" desc="$2" type="custom.googleapis.com/ci/$1" token status
  shift 2
  local labels=("$@")
  token="$(api_token)"
  [ -n "$token" ] || { echo "no access token — is the proxy bypass set?" >&2; return 1; }
  local base="https://monitoring.googleapis.com/v3/projects/$PROJECT/metricDescriptors"

  status="$(curl -sS --max-time 30 -o "$tmp/desc.get" -w '%{http_code}' \
    -H "Authorization: Bearer $token" "$base/$type")"
  case "$status" in
    200) # Present is not necessarily complete: a descriptor declared before this
         # function knew about labels has none, and re-POSTing is what adds them.
         local missing=0 l
         for l in ${labels[@]+"${labels[@]}"}; do
           grep -q "\"key\": \"$l\"" "$tmp/desc.get" || missing=1
         done
         [ "$missing" = "0" ] && return 0 ;;
    404) ;;
    *) echo "$PROJECT: cannot read descriptor $type (HTTP $status)" >&2; return 1 ;;
  esac

  if [ "$DRY" = "1" ]; then echo "$PROJECT: would declare metric descriptor $type"; return 0; fi
  local labels_json="" l
  for l in ${labels[@]+"${labels[@]}"}; do
    labels_json="$labels_json,{\"key\":\"$l\",\"valueType\":\"STRING\"}"
  done
  [ -n "$labels_json" ] && labels_json=",\"labels\":[${labels_json#,}]"
  status="$(curl -sS --max-time 30 -o "$tmp/desc.out" -w '%{http_code}' \
    -X POST "$base" -H "Authorization: Bearer $token" -H "Content-Type: application/json" \
    -d "{\"type\":\"$type\",\"metricKind\":\"GAUGE\",\"valueType\":\"DOUBLE\",
         \"description\":\"$desc\",\"displayName\":\"$short\"$labels_json}")"
  case "$status" in
    2*) echo "$PROJECT: declared metric descriptor $type" ;;
    409) echo "$PROJECT: descriptor $type already present" ;;
    *) sed -n '1,10p' "$tmp/desc.out" >&2
       echo "$PROJECT: failed to declare $type (HTTP $status)" >&2; return 1 ;;
  esac
}

ensure_descriptor ci_poller_heartbeat        "1 on every controller tick. Absence means the controller is dead."
ensure_descriptor ci_runner_list_blind_ticks "Consecutive ticks the controller could not read the GitHub runner list. Non-zero means scale-in is suspended."
ensure_descriptor ci_host_idle_seconds_max   "Longest idle time across warm hosts."
ensure_descriptor ci_pin_holds_honoured      "Warm hosts kept alive this tick because a pull request is pinned to them. Read WITH ci_host_idle_seconds_max and never alone: idle time on a pinned host is affinity working, not a drain that failed, and the two together are what distinguish the pool being used from scale-to-zero being broken."
# The two heldpool reads besides the holds. Every controller already writes
# both, so in a pool project these are no-ops; declared so a project whose
# controller has not ticked yet gets the policy instead of a deferral.
ensure_descriptor ci_hosts_running           "RUNNING hosts in the pool this tick. The denominator of 'every host held': ci_pin_holds_honoured equal to it with ci_demand at 0 is a pool that cannot drain."
ensure_descriptor ci_demand                  "Jobs this pool should be running for, excluding pinned ones. The autoscaler's only input."
ensure_descriptor ci_queue_wait_seconds_max  "Longest time a queued job has waited for a slot."
ensure_descriptor ci_drain_verdicts          "Drain-loop outcomes, labelled by outcome." outcome
ensure_descriptor ci_tick_seconds            "Controller tick duration. Approaching the watchdog threshold means an imminent restart loop in which nothing is published at all."
# Declared even though the policy reads only ci_slots_missing: the gap is not
# actionable without the numerator, and a descriptor a dashboard cannot find
# is how "how many slots ARE answering" becomes a question nobody can ask
# during the incident.
ensure_descriptor ci_slots_registered        "Slots whose runner agent answers, over RUNNING hosts past their registration grace. Compare with ci_slots_total, which is arithmetic and cannot fall."
ensure_descriptor ci_slots_missing           "Slots the pool was built with that no agent answers for. Non-zero is capacity that exists on paper only: a host that registered nothing, a host whose slot units died before the agent started, or a slot the host condemned for failing every job it claimed."
ensure_descriptor ci_prs_green_and_unqueued "Open pull requests that are green and can never enter the merge queue, labelled by the entry condition they fail. A repository fact published under every pool label -- read with max(), never sum()." reason
ensure_descriptor ci_parked_prs_skipped     "Pull requests the parking sweep did not examine. Non-zero makes ci_prs_green_and_unqueued a lower bound."
ensure_descriptor ci_pinned_jobs_host_vanished "Jobs found RUNNING on a host that no longer exists, counted per job and before any per-run de-duplication. Such a job reports no conclusion at all until GitHub's 24-hour timeout, so everything waiting on its status - a merge queue above all - waits out its own timeout instead. Non-zero is live work that lost its machine; grep 'went away under a running job' for the instance."
ensure_descriptor ci_apply_build_age_seconds "Age of the newest ci-runner-apply-* Cloud Build in this project. The half of the apply check that catches a trigger which stopped FIRING - that state produces no failed build to find. A project fact published under every pool label; read with max(), never sum()."
ensure_descriptor ci_apply_build_failed     "1 when the newest apply build did not succeed. Includes the refusal this was built for: a build config that outgrows a Cloud Build size cliff fails in under a second with no log and no steps, and its only explanation is the build's own statusDetail."
ensure_descriptor ci_apply_build_missing    "1 when a successful listing found no apply build at all. Distinct from failed on purpose - a trigger that never fires leaves nothing behind to be red - and distinct from denied, because this one is a trigger to go and look at rather than a grant to go and make."
ensure_descriptor ci_apply_check_denied     "1 when the apply check itself was refused, which makes ci_apply_build_age_seconds and ci_apply_build_failed STALE rather than zero. The controller needs roles/cloudbuild.builds.viewer; grep 'apply check: DENIED' for the error."
ensure_descriptor ci_parked_sweep_denied    "Parking sweeps GitHub refused (401/403/404). Non-zero means ci_prs_green_and_unqueued is inert rather than zero. Either call can be the refused one and they need different permissions - listing pull requests needs 'pull_requests: read', reading check runs needs 'checks: read' - and a bad App key or installation id reads the same, so grep 'parked sweep: DENIED' for which."
# Published by the HOST once per boot, not by the controller per tick. Declared
# here for the same reason as the rest — a pool that has never booted a host
# still needs its alerting provisioned — and it matters more here: these series
# are absent for long stretches by nature, so waiting for one to appear before
# the policy can be created means the policy is created after the incident.
ensure_descriptor ci_cache_hydrate_verdict   "1 per host boot, labelled by verdict. Every value but hydrated means the host registered without the shared cache." verdict
ensure_descriptor ci_cache_hydrate_seconds   "Seconds the shared-cache hydrate spent, whatever it decided. Approaching cache_hydrate_budget_seconds means hosts pay the full budget and start cold anyway."
ensure_descriptor ci_cache_snapshot_age_hours "Age of the snapshot the host read about, recorded before the bounds that may reject it."
ensure_descriptor ci_cache_snapshot_bytes    "Compressed size of that snapshot. A size that stops changing is a publish that stopped."
ensure_descriptor ci_cache_dirs_hydrated     "Tool caches moved in. Zero alongside a hydrated verdict is a snapshot packed from an empty tree."
ensure_descriptor ci_cache_git_seed          "1 per hydrated host boot, labelled by verdict. Anything but installed or absent is a seed the host refused (shallow, stale, corrupt); slots then fetch without it." verdict
ensure_descriptor ci_cache_action_archives   "1 per hydrated host boot, labelled by verdict. Anything but installed or absent is an action archive cache the host refused; runners then download actions." verdict

# Same fail-closed rule as the channel listing: a LIST that errored reads as an
# empty inventory, and an empty inventory makes every policy below look absent —
# so the script would create a SECOND copy of every policy and double every page.
pl_status="$(mon GET 'alertPolicies?pageSize=1000')"
[ "$pl_status" = "200" ] || {
  echo "$PROJECT: cannot list alert policies (HTTP $pl_status)" >&2
  sed -n '1,20p' "$tmp/api.out" >&2; exit 1; }
existing="$(json_pairs alertPolicies displayName)"
# Keep the whole listing, not just the name/id pairs: every `mon` call below
# overwrites $tmp/api.out, and policy_unchanged needs the live BODIES. Comparing
# against this snapshot rather than re-GETting each policy also means the
# comparison is one page for fourteen policies instead of fourteen round trips.
cp "$tmp/api.out" "$tmp/existing.json"

# A policy that names a metric descriptor which does not exist YET is rejected
# 404. That is not a broken policy — Monitoring creates a custom descriptor on
# the first point written, so any series no host has published in this project
# is legitimately absent: a fresh pool, a pool that has not hydrated a cache, a
# prefix that just moved. Aborting the loop there leaves every policy AFTER it
# unsynced, which is how a run that ends in one loud 404 quietly skips seven
# alerts. Collect them, keep going, and fail at the end naming all of them.
# A 404 alone is not enough: the API returns it for a bad policy id too, and
# treating that as "come back later" would turn a real mistake into a warning.
# Match the body as well.
no_such_metric() {
  [ "$1" = "404" ] || return 1
  grep -q 'Cannot find metric' "$tmp/api.out"
}

deferred=""
for key in heartbeat blind idle heldpool queue drain slowtick cachestale cachefail cachelayers slotsmissing parked parkeddenied applystale hostvanished egressdenied unverifiedkeep slotreset runnerfastexit; do
  policy_json "$key" >"$tmp/p.json"
  # Neither of these ends in `| head -1`, and that is deliberate. This script
  # runs `set -euo pipefail`; under both options a reader that stops early sends
  # SIGPIPE to its writer, the writer exits 141, `pipefail` promotes 141 to the
  # pipeline's status, and a BARE assignment's status is its substitution's — so
  # `set -e` kills the script on a line that got the right answer. Whether it
  # fires is a race with how much the writer had already buffered, which is what
  # makes it a rare, unreproducible failure rather than a broken script. The
  # writers here are `sed` and `awk`, so take the first line in the shell.
  # Enforced by scripts/ci/check-pipefail-readers.sh (PFR1).
  name_all="$(sed -n 's/.*"displayName": "\(CI runners \/ [^"]*\)".*/\1/p' "$tmp/p.json")"
  name="${name_all%%$'\n'*}"
  id_all="$(printf '%s\n' "$existing" | awk -F'\t' -v n="$name" '$1==n {print $2}')"
  id="${id_all%%$'\n'*}"

  # A policy this script has RENAMED is not a policy this script has never seen.
  # The inventory above is keyed on displayName and nothing else, so the moment a
  # name in policy_json() changes, the old policy stops matching, looks absent,
  # and the run creates a second one beside it — leaving the old thresholds live,
  # still notifying, and no longer reachable from this file. That is the same
  # double-page the duplicate check below reports, except this script would have
  # caused it. Fall back to the name the policy used to carry: PATCH sends the
  # whole policy, displayName included, so updating the old id renames it in
  # place. Add a row here whenever a displayName changes, and only ever remove
  # one once every project has been synced past it.
  if [ -z "$id" ]; then
    former=""
    case "$key" in
      idle)  former="CI runners / pool not scaling to zero (idle host 20m)" ;;
      queue) former="CI runners / queue starved (job waiting 10m)" ;;
    esac
    if [ -n "$former" ]; then
      id_all="$(printf '%s\n' "$existing" | awk -F'\t' -v n="$former" '$1==n {print $2}')"
      id="${id_all%%$'\n'*}"
      [ -z "$id" ] || echo "$PROJECT: renaming ${id##*/} — '$former' becomes '$name'" >&2
    fi
  fi

  # Taking the first match keeps the script running, but two policies with one
  # displayName is a state it must not pass over in silence: this run manages one
  # of them and the other keeps whatever thresholds it was created with, so the
  # project pages twice and only one of the pages reflects the file. Found live
  # as a byte-identical pair — the shape the POST-is-never-retried rule in mon()
  # predicts, a create that timed out after the server had already accepted it.
  # Report it and name the survivor; deleting the extra is an
  # operator decision, not something a sync script should do unprompted.
  dupes="$(printf '%s\n' "$id_all" | grep -c . || true)"
  [ "${dupes:-0}" -le 1 ] || {
    echo "$PROJECT: $dupes policies share the name '$name' — this run manages ${id##*/} only (writing it or leaving it alone) and the rest stay stale. Delete the extras." >&2; }

  # Nothing to say to the API when the live policy already says this. Checked
  # before the dry-run branch so a dry run reports the same three-way verdict a
  # real run takes, rather than promising an update that would not happen.
  if [ -n "$id" ] && policy_unchanged "$id" "$tmp/p.json" "$tmp/existing.json"; then
    printf '%s: unchanged %s\n' "$PROJECT" "$name"
    continue
  fi

  if [ "$DRY" = "1" ]; then
    printf '%s: would %s — %s\n' "$PROJECT" "$([ -n "$id" ] && echo update || echo create)" "$name"
    continue
  fi

  if [ -n "$id" ]; then
    # PATCH with NO updateMask is a whole-policy replace, which is what is
    # wanted: the file above is the intended state, so a threshold this script
    # stopped setting must disappear rather than linger. Supplying a mask here
    # would silently preserve exactly the stale conditions this run is meant to
    # remove. The policy name comes from the URL, so the body needs none.
    up_status="$(mon PATCH "${id#projects/"$PROJECT"/}" "$tmp/p.json")"
    [ "$up_status" = "200" ] || {
      echo "$PROJECT: cannot update $name (HTTP $up_status)" >&2
      sed -n '1,20p' "$tmp/api.out" >&2
      no_such_metric "$up_status" || exit 1
      deferred="$deferred$name"$'\n'; continue; }
    printf '%s: updated  %s\n' "$PROJECT" "$name"
  else
    cp_status="$(mon POST alertPolicies "$tmp/p.json")"
    [ "$cp_status" = "200" ] || {
      echo "$PROJECT: cannot create $name (HTTP $cp_status)" >&2
      sed -n '1,20p' "$tmp/api.out" >&2
      no_such_metric "$cp_status" || exit 1
      deferred="$deferred$name"$'\n'; continue; }
    printf '%s: created  %s\n' "$PROJECT" "$name"
  fi
done

if [ -n "$deferred" ]; then
  echo >&2
  echo "$PROJECT: these policies name a metric this project has never received:" >&2
  printf '%s' "$deferred" | sed 's/^/  /' >&2
  echo "Every other policy WAS synced. Re-run once a host has published the" >&2
  echo "series — a descriptor appears on its first point, then within 10 minutes." >&2
  if [ -n "$log_metric_denied" ]; then
    echo >&2
    echo "$PROJECT: and this run could not write these LOG-BASED metrics:" >&2
    printf '%s' "$log_metric_denied" | sed 's/^/  /' >&2
    echo "A policy above that names one of them will keep deferring until the" >&2
    echo "write succeeds. This is NOT the 'come back once a host has published'" >&2
    echo "case above, and whether a re-run clears it depends on which failure" >&2
    echo "it was — the metric step printed the error and the remediation for it" >&2
    echo "at the top of this run's output. Read that rather than retrying." >&2
  fi
  exit 1
fi

# A denied log metric with nothing deferred still has to be non-zero. Otherwise
# the run reports success while an alert the fleet is supposed to have is
# missing — which is the exact shape that hid this for months.
if [ -n "$log_metric_denied" ]; then
  echo >&2
  echo "$PROJECT: could not write these log-based metrics:" >&2
  printf '%s' "$log_metric_denied" | sed 's/^/  /' >&2
  echo "Every alert policy WAS synced. The metric step printed the error and" >&2
  echo "the remediation for it at the top of this run's output — the fix" >&2
  echo "differs by error, so read it there rather than assuming a grant." >&2
  exit 1
fi
