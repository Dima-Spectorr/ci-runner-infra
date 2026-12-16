#!/usr/bin/env bash

# shellcheck disable=SC2016
#   The single quotes in the wiring half are load-bearing. Every pattern there
#   is an extended regular expression matched against the controller's TEXT, so
#   `$host`, `$rc` and `$BEACON_NS` are literal dollar signs the file has to
#   contain -- not variables this suite holds. Expanded, each pattern would
#   collapse toward the empty string and match anything, which is precisely the
#   failure the wiring assertions exist to catch: they would all pass against a
#   controller with the veto ripped out.
#   File scope rather than per call site because a directive on a comment binds
#   to the next command only, and there are ten of them.
# Self-test for the controller's PIN HOLD rule, and for the wiring that applies
# it.
#
# The rule decides whether a host the controller has already resolved to remove
# is removed. Every case below is a way that decision can be wrong, and the two
# directions are not symmetric:
#
#   * a wrong `free:` deletes a host a pull request has named by label, taking
#     its shared database with it and wedging every remaining job of that run;
#   * a wrong `hold:` keeps one machine warm until the hold lapses.
#
# So the degraded states — a failed read, a malformed value, a corrupt cache —
# all belong on the `hold:` side, and each has a case here. The MONOTONIC cases
# are the security ones: a guest attribute is writable by any process on the VM,
# so a co-tenant job on another slot can publish a valid-but-expired hold over a
# live one, and the rule must refuse to move a deadline backwards.
#
# The second half asserts the wiring, because a proven rule nothing calls is
# worth nothing, and the specific failure this guards is subtle: the tick
# `continue`s on a recycle verdict, so a veto wired only into the drain path is
# bypassed entirely by a stale-template cordon.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MOD="$HERE/../../modules/ci-runner-host-pool/scripts"
# shellcheck source=/dev/null
source "$MOD/pin-hold-decision.sh"

PASS=0
FAIL=0

# expect <expected-prefix> <description> <args...>
expect() {
  local want="$1" desc="$2"
  shift 2
  local got
  got=$(pin_hold_decision "$@")
  if [[ "$got" == "$want"* ]]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  args: %s\n  want: %s*\n  got:  %s\n' "$desc" "$*" "$want" "$got"
  fi
}

# args: read_status present raw cached_run cached_expiry now max_hold
#
# A fixed clock, so every expiry below reads as an offset rather than as
# whatever the suite happened to run at.
NOW=1000000
MAX=7200
LIVE=$((NOW + 600))
GONE=$((NOW - 600))

# --- the two affirmative cases ------------------------------------------------
# These are the only shapes that let a removal proceed. Everything else keeps.
expect free "no hold published and none remembered is the free case" \
  0 0 "" "" 0 "$NOW" "$MAX"
expect free "a hold that has lapsed frees the host" \
  0 1 "77 $GONE" 77 "$GONE" "$NOW" "$MAX"

# --- a live hold vetoes -------------------------------------------------------
expect hold "a live published hold vetoes the removal" \
  0 1 "77 $LIVE" "" 0 "$NOW" "$MAX"
expect "hold:run=77 expiry=$LIVE" "the verdict carries the pair the caller must remember" \
  0 1 "77 $LIVE" "" 0 "$NOW" "$MAX"
# The boundary. One second past the deadline is not a hold; the deadline itself
# is still in the future by the only clock the controller has.
expect hold "the last second before the expiry still holds" \
  0 1 "77 $((NOW + 1))" "" 0 "$NOW" "$MAX"
expect free "the expiry second itself is free" \
  0 1 "77 $NOW" "" 0 "$NOW" "$MAX"

# --- MONOTONIC: a co-tenant can extend, never shorten -------------------------
# The attack this rule exists to refuse. Another pull request's job, on another
# slot of the same host, publishes a syntactically perfect hold that has already
# expired — over the top of a live one. Answered from the cache, the host stays.
expect "hold:run=88 expiry=$LIVE" "an expired publish cannot shorten a remembered live hold" \
  0 1 "77 $GONE" 88 "$LIVE" "$NOW" "$MAX"
expect "hold:run=88 expiry=$LIVE" "a shorter live publish cannot shorten a remembered hold" \
  0 1 "77 $((NOW + 60))" 88 "$LIVE" "$NOW" "$MAX"
# Erasing the attribute outright is the same attack by another route, and the
# helper's own release writes exactly this. The remembered hold still governs;
# it simply stops being renewed, and lapses on its own.
expect "hold:run=88 expiry=$LIVE" "an empty publish cannot shorten a remembered hold" \
  0 1 "" 88 "$LIVE" "$NOW" "$MAX"
expect "hold:run=88 expiry=$LIVE" "a key that vanished cannot shorten a remembered hold" \
  0 0 "" 88 "$LIVE" "$NOW" "$MAX"
# Extending is allowed, and is the bounded cost the design accepts.
expect "hold:run=77 expiry=$((NOW + 900))" "a longer publish does move the deadline forward" \
  0 1 "77 $((NOW + 900))" 88 "$LIVE" "$NOW" "$MAX"

# --- the clamp ----------------------------------------------------------------
# Job code can write an expiry ten years out as easily as a correct one. Without
# the clamp that host is undeletable forever — a billing, invisible resident of
# a pool that reports the right number of hosts.
expect "hold:run=77 expiry=$((NOW + MAX))" "an absurd expiry is clamped to the ceiling" \
  0 1 "77 99999999999" "" 0 "$NOW" "$MAX"
expect "hold:run=77 expiry=$((NOW + MAX))" "the clamp binds the cache too, by binding what reaches it" \
  0 1 "77 $((NOW + MAX + 1))" "" 0 "$NOW" "$MAX"
expect "hold:run=77 expiry=$((NOW + MAX))" "a hold exactly at the ceiling is not clamped away" \
  0 1 "77 $((NOW + MAX))" "" 0 "$NOW" "$MAX"

# --- degraded: every one of these keeps ---------------------------------------
# 1. The mechanism failed. Guest attributes are rate limited per instance, so
#    this is what a BUSY fleet produces — reading it as "no hold" would delete
#    pinned hosts precisely when the most runs are in flight.
expect hold "a failed read is not evidence that there is no hold" \
  1 0 "" "" 0 "$NOW" "$MAX"
expect "hold:run=88 expiry=$LIVE" "a failed read reports the remembered pair" \
  1 0 "" 88 "$LIVE" "$NOW" "$MAX"
expect hold "a failed read keeps even when the cache says the hold has lapsed" \
  1 1 "77 $LIVE" 88 "$GONE" "$NOW" "$MAX"

# 2. A broken publisher. Each of these is a value that parses as something, and
#    none of them is a hold — but a publisher that writes garbage tells us
#    nothing about the host, and nothing never authorises a deletion.
for bad in "77" "77 abc" "abc 123" "77 $LIVE extra" "  " "-1 $LIVE" "77 -$LIVE" "77 1e9"; do
  expect hold "a malformed hold keeps the host: '$bad'" \
    0 1 "$bad" "" 0 "$NOW" "$MAX"
done
# A herestring reads ONE line, so a value whose tail is hidden behind a newline
# must not be able to present its head as a well-formed hold.
expect hold "a hold carrying a newline is malformed, not its first line" \
  0 1 "$(printf '77 %s\nanything' "$LIVE")" "" 0 "$NOW" "$MAX"
# And a broken publish must not become the remembered answer.
expect "hold:run= expiry=0" "a malformed hold with nothing cached leaves no pair to remember" \
  0 1 "77 abc" "" 0 "$NOW" "$MAX"
expect "hold:run=88 expiry=$LIVE" "a malformed hold does not disturb what is remembered" \
  0 1 "77 abc" 88 "$LIVE" "$NOW" "$MAX"

# 3. A corrupt cache. The file can be truncated by a reboot mid-write. It must
#    neither veto forever nor abort the tick on a numeric comparison — under
#    `set -e`, a controller that dies mid-tick publishes none of its series and
#    the pool goes dark.
expect free "a corrupt cached expiry is no cache at all" \
  0 0 "" 88 "not-a-number" "$NOW" "$MAX"
expect free "a corrupt cached run is no cache at all" \
  0 0 "" "../etc" "$LIVE" "$NOW" "$MAX"
expect free "a half-written cache line is no cache at all" \
  0 0 "" "" "" "$NOW" "$MAX"
expect "hold:run=77 expiry=$LIVE" "a corrupt cache still yields to a good publish" \
  0 1 "77 $LIVE" 88 "junk" "$NOW" "$MAX"

# 4. Defaults. A future caller that forgets an argument gets the safe verdict.
expect hold "no arguments at all is a hold" # (no args)
# Including the new one: a caller that does not pass `reads_disabled` gets the
# behaviour it had before the argument existed.
expect hold "an omitted reads_disabled is the old, conservative behaviour" \
  1 0 "" "" 0 "$NOW" "$MAX"

# --- the mechanism is administratively OFF ------------------------------------
#
# The one failed read that is not a failure. `disableGuestAttributesAccess`
# disables the WRITE as well, so nothing can have published a hold and the veto
# has nothing to protect. Held anyway, it is a permanent silent stop on every
# drain and every recycle in the fleet -- which is exactly what it was, live, on
# 2026-08-24, with every series reading healthy.
#
# Note what each of these does NOT do: none of them consults the cache. A hold
# remembered from before the policy landed must not outlive the mechanism that
# could renew it, or the "temporary" veto becomes permanent by another route.
expect free "an administratively disabled mechanism cannot be hiding a hold" \
  1 0 "" "" 0 "$NOW" "$MAX" 1
expect "free:guest-attributes-unavailable" "the reason is in the verdict, not just the outcome" \
  1 0 "" "" 0 "$NOW" "$MAX" 1
expect free "a cached live hold does not survive the mechanism being switched off" \
  1 0 "" 88 "$LIVE" "$NOW" "$MAX" 1
# And the flag is checked BEFORE the read-failed rule, not instead of it: an
# ordinary failure with the flag clear must still keep, or this change would
# have quietly deleted the rule it was narrowing.
expect hold "an ordinary failed read still keeps when the mechanism is available" \
  1 0 "" 88 "$LIVE" "$NOW" "$MAX" 0
# Only the exact flag. Anything else a future caller might pass -- an error
# string, a status code, an empty variable -- must not read as "switched off",
# because the wrong answer here deletes a pinned host.
for notflag in "" 0 2 "true" "yes" "412" "-1"; do
  expect hold "reads_disabled='$notflag' is not the off switch" \
    1 0 "" 88 "$LIVE" "$NOW" "$MAX" "$notflag"
done

# --- the wiring ---------------------------------------------------------------
#
# A proven rule nothing calls is worth nothing. These are predicates over the
# controller's source, in the same spirit as host-startup.selftest.sh: they do
# not run the controller, they assert that the text which will run on the box
# still says what the rule assumes.
CTL="$MOD/controller-startup.sh"
ctl=$(cat "$CTL")

# Counting rather than `grep -q`: under `set -o pipefail` a quiet grep exits on
# its first match, the writer upstream takes EPIPE, and the pipeline reports 141
# -- so every assertion that MATCHED would read as a failure. The bug is silent
# in the other direction too, which is what makes it worth spelling out here.
wired() { # <description> <ere>
  local n
  n=$(printf '%s' "$ctl" | grep -cE -- "$2")
  if [ "${n:-0}" -ge 1 ]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  no line in controller-startup.sh matches: %s\n' "$1" "$2"
  fi
}

counted() { # <description> <ere> <n>
  local n
  n=$(printf '%s' "$ctl" | grep -cE -- "$2")
  if [ "${n:-0}" -eq "$3" ]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  expected %s line(s) matching %s, found %s\n' "$1" "$3" "$2" "${n:-0}"
  fi
}

# BOTH removal paths. The tick asks recycle_decision() first and `continue`s on
# its verdict, so drain_decision() is never consulted for a host being recycled:
# a veto on the drain path alone is bypassed entirely by a stale-template
# cordon, and a cordoned host stops answering its own affinity label while the
# run pinned to it still has jobs to place. Three call sites, no fewer: the
# recycle path (ONE gate for every recycle verdict -- cordon, retire, a
# capacity-lost reserve (#1596) and a new stale-template reserve -- routed by
# the pure rule recycle_pin_veto()), the ordinary drain, and the drain of a
# surplus-consolidated host, which skips both rules above (the consolidation
# pass itself asks with its own variables).
counted "the veto is applied on the recycle path, the drain and the consolidated drain" 'pin_hold_gate "\$host" "\$host_uri"' 3
wired "the drain path is vetoed before it acts" 'VETOED by pin hold'

# The recycle path's gate sits BETWEEN the verdict and every arm that acts on
# it -- reserve, cordon, retire -- and a veto ends the host's tick. Asserted by
# line order, because "the gate exists somewhere" is not the property.
_ln() { printf '%s\n' "$ctl" | grep -nE -- "$1" | head -1 | cut -d: -f1; }
_v=$(_ln 'verdict=\$\(recycle_decision "\$status"')
_a=$(_ln '^ +hold_act=\$\(recycle_pin_veto "\$verdict" "\$cordoned" "\$reserved_for"\)$')
_g=$(_ln '^ +hold=\$\(pin_hold_gate "\$host" "\$host_uri"\)$')
_b=$(_ln '^ +hold_act=\$\(recycle_pin_veto "\$verdict" "\$cordoned" "\$reserved_for" "\$hold"\)$')
_x=$(_ln '^ +veto\*\)$')
_r=$(_ln '^      reserve:\*\)$')
if [ -n "$_v" ] && [ -n "$_a" ] && [ -n "$_g" ] && [ -n "$_b" ] && [ -n "$_x" ] && [ -n "$_r" ] &&
  [ "$_v" -lt "$_a" ] && [ "$_a" -lt "$_g" ] && [ "$_g" -lt "$_b" ] && [ "$_b" -lt "$_x" ] &&
  [ "$_x" -lt "$_r" ]; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1))
  printf 'FAIL: the recycle path is vetoed before it acts\n  lines: verdict=%s ask=%s gate=%s rule=%s veto=%s reserve-arm=%s\n' \
    "$_v" "$_a" "$_g" "$_b" "$_x" "$_r"
fi
_veto_arm=$(printf '%s\n' "$ctl" | sed -n "${_x:-1},${_r:-1}p")
wired_in() { # <description> <ere> <text>
  if printf '%s\n' "$3" | grep -qE -- "$2"; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); printf 'FAIL: %s\n  no line matches: %s\n' "$1" "$2"
  fi
}
wired_in "a recycle veto ends the host's tick" '^ +continue$' "$_veto_arm"
wired_in "a recycle veto is an event" '^ +pin_veto_event "\$host" "\$verdict" "\$hold"$' "$_veto_arm"

# And the rule routes every acting verdict to the gate, and a hold to a veto.
# shellcheck source=/dev/null
source "$MOD/recycle-decision.sh"
_HOLD="hold:run=1 expiry=9999999999 live"
for _vd in "cordon:stale-template busy=2" "retire:stale-template reg=present cordoned=0" \
  "reserve:capacity-lost busy=1" "cordon:capacity-lost busy=1" "retire:capacity-lost reg=partial cordoned=0"; do
  for _rf in -1 900; do
    if [ "$(recycle_pin_veto "$_vd" 0 "$_rf")" = ask ] &&
      [ "$(recycle_pin_veto "$_vd" 0 "$_rf" "$_HOLD")" != go ] &&
      [ "$(recycle_pin_veto "$_vd" 1 "$_rf" "$_HOLD")" != go ]; then
      PASS=$((PASS + 1))
    else
      FAIL=$((FAIL + 1))
      printf 'FAIL: %s (reserved_for=%s) must ask the hold and be vetoed by one\n' "$_vd" "$_rf"
    fi
  done
done
if [ "$(recycle_pin_veto "reserve:stale-template busy=2" 0 -1)" = ask ] &&
  [ "$(recycle_pin_veto "reserve:stale-template busy=2" 0 -1 "$_HOLD")" != go ]; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1))
  printf 'FAIL: a new stale-template reservation must ask the hold and be vetoed by one\n'
fi

# The veto is a veto: the rules stay pure functions of their arguments, and
# neither gains a hold argument. If a hold were passed IN, it would have to be
# read for every host on every tick — straight into the per-instance rate limit,
# on the busy pool, where hitting it presents as read-failed and read-failed
# keeps every host.
wired "recycle_decision keeps its signature" 'recycle_decision "\$status" "\$tpl" "\$busy" "\$HOST_REG"'
wired "drain_decision keeps its signature" 'drain_decision "\$status" "\$busy" "\$idle" "\$GRACE"'

# The namespace read, not the single key: `--query-path` naming a key that is
# not there exits NON-ZERO, which this rule reads as a failed read and answers
# by keeping. Every unheld host in the fleet would be undeletable.
wired "the gate reads the whole namespace" '\-\-query-path="\$BEACON_NS/"'
counted "nothing reads the hold key by path" '\-\-query-path="\$BEACON_NS/\$PIN_HOLD_KEY"' 0

# The cache is the monotonic store, and only a read that SUCCEEDED may write it.
wired "the cache lives beside the beacon's own markers" 'pinhold-\$host'
wired "only a successful read -- or a proven-off mechanism -- touches the cache" \
  'if \[ "\$rc" = "0" \] \|\| \[ "\$disabled" = "1" \]; then'
wired "the cache goes when the host does" 'STATE_DIR/pinhold-\$host"$'

# The ceiling is a contract with the host helper's own clamp, not an input. A
# controller ceiling BELOW the host's PIN_MAX_TTL would silently cut every hold
# short; above it, a value the helper refuses to write would still be honoured.
wired "the controller clamps holds" 'PIN_HOLD_MAX=7200'
host_max=$(grep -E '^PIN_MAX_TTL=[0-9]+$' "$MOD/host-startup.sh" | head -1 | cut -d= -f2)
if [ "${host_max:-}" = "7200" ]; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1))
  printf 'FAIL: the host helper clamps --ttl at %s and the controller honours 7200 — one of them is cutting holds short\n' \
    "${host_max:-unset}"
fi

# The veto has to be visible. Every other symptom of losing it is a success:
# hosts drain, the pool shrinks, the graphs look healthy, right up until a
# pull request's second job finds the host it named is gone.
wired "held removals are counted" 'PIN_HELD=\$\(\(PIN_HELD \+ 1\)\)'
wired "the counter resets per pool" '^ +PIN_HELD=0$'
wired "the count is published" 'queue_series "ci_pin_holds_honoured"'

# --- the classifier, run rather than matched ----------------------------------
#
# `guest_attributes_denied` is the only thing standing between "the org switched
# guest attributes off" and "the API had a bad minute", and the two answers are
# opposite: one deletes the host, the other keeps it. Extracted and EXECUTED
# here -- a predicate that is only grepped for is a predicate nobody has run.
#
# Extraction refuses an empty or renamed body, so a rename that silently stops
# testing anything fails instead of passing vacuously.
gad_body=$(awk '
  /^guest_attributes_denied\(\) \{/ { on = 1 }
  on { print }
  on && $0 == "}" { exit }
' "$CTL")
case "$gad_body" in
  *disableGuestAttributesAccess*)
    eval "$gad_body"
    denied() { # <description> <expected 0|1> <text>
      local want="$2"
      local got=0
      guest_attributes_denied "$3" || got=1
      if [ "$got" = "$want" ]; then
        PASS=$((PASS + 1))
      else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n  text: %s\n  want: %s got: %s\n' "$1" "$3" "$want" "$got"
      fi
    }

    # The real message, verbatim from `gcloud compute instances
    # get-guest-attributes` against a project where the constraint is enforced.
    denied "the live org-policy refusal is recognised" 0 \
      "ERROR: (gcloud.compute.instances.get-guest-attributes) HTTPError 412: Constraint constraints/compute.disableGuestAttributesAccess violated for project 000000000000."
    # gcloud wraps long messages, and a match that needs the whole sentence on
    # one line is a match that stops working on a narrower terminal.
    denied "a line-wrapped refusal is still recognised" 0 \
      "$(printf 'ERROR: HTTPError 412: Constraint\nconstraints/compute.disableGuestAttributesAccess violated for project 1.')"
    denied "a CRLF refusal is still recognised" 0 \
      "$(printf 'Constraint constraints/compute.disableGuestAttributesAccess violated\r\n')"

    # And every neighbouring failure is NOT this one. Each of these leaves a
    # hold perfectly possible, so answering "switched off" would delete a pinned
    # host over a transient error -- the exact bug this change is narrowing, in
    # the opposite direction.
    denied "an empty error is not the policy" 1 ""
    denied "a timeout is not the policy" 1 "ERROR: gcloud timed out"
    denied "a rate limit is not the policy" 1 \
      "ERROR: HTTPError 429: Quota exceeded for quota metric 'Guest attribute queries'"
    denied "a missing IAM grant is not the policy" 1 \
      "ERROR: HTTPError 403: Required 'compute.instances.getGuestAttributes' permission for 'projects/p/zones/z/instances/i'"
    denied "an instance that is gone is not the policy" 1 \
      "ERROR: HTTPError 404: The resource 'projects/p/zones/z/instances/i' was not found"
    # A DIFFERENT constraint is not this constraint. The org enforces dozens,
    # and a substring match on "Constraint ... violated" would read a serial-port
    # or shielded-VM policy as permission to delete pinned hosts.
    denied "another org constraint is not this one" 1 \
      "ERROR: HTTPError 412: Constraint constraints/compute.disableSerialPortAccess violated for project 1."
    ;;
  *)
    FAIL=$((FAIL + 1))
    printf 'FAIL: guest_attributes_denied() could not be extracted from controller-startup.sh -- renamed, or it no longer names the constraint\n'
    ;;
esac

# --- the wiring of the off switch ---------------------------------------------
#
# Both gates classify, because both read the same namespace through the same
# API and the policy refuses both. They then diverge on PURPOSE: a pin hold that
# cannot exist is no reason to keep a host, and a beacon that cannot exist is no
# reason to keep one either -- but the beacon gate reaches that answer through
# the never-booted arm, which still demands the grace, an empty GitHub agent
# list and N confirmations, where the pin-hold gate simply frees. BOTH count, so
# the fleet can see it.
#
# The beacon half arrived a release later, on 2026-09-05, and the gap is the
# lesson: a veto that KEEPS a host reads as safe from every angle except the one
# where the host is already dead, so it was left in place while the pin-hold
# half was fixed. It cost a pool of one broken host, undeletable, alerting twice
# an hour.
counted "both gates classify the refusal" 'guest_attributes_denied "\$\(cat "\$errf"\)"' 2
counted "neither gate throws the error away any more" '\-\-format="csv\[no-heading\]\(key,value\)" 2>/dev/null' 0
wired "the classification reaches the rule" \
  'pin_hold_decision "\$rc" "\$present" "\$hold_raw" "\$c_run" "\$c_exp" \\$'
wired "the rule is given the flag" '"\$now" "\$PIN_HOLD_MAX" "\$disabled"'
counted "the beacon gate calls its rule once, and only once" \
  'beacon_decision "\$rc" "\$present" "\$workers" "\$ts" "\$now" \\$' 1
wired "the beacon rule is given the flag too" \
  '"\$ORPHAN_CONFIRM_TICKS" "\$denied"'
# THE HALF THAT WOULD SHIP INERT. The flag lets the verdict reach rule 2c, and
# 2c counts ticks -- but the miss counter only ever advanced on a read that
# SUCCEEDED, so under a standing refusal it sits at 0 for the life of the fleet
# and 2c answers `keep:unconfirmed` forever. Green everywhere, dead on every
# machine. The counter has to recognise the refusal as well as the rule does.
wired "the miss counter advances under a refusal as well as a success" \
  'if \{ \[ "\$rc" = "0" \] \|\| \[ "\$denied" = "1" \]; \} && \[ "\$present" != "1" \]; then'
# And the flag is set from the classifier, not from the status: a quota error is
# also a non-zero rc, and reading THAT as "no beacon here, ever" is how a busy
# fleet starts deleting the hosts that made it busy.
wired "the beacon flag is set only by the classifier" '^ +denied=1$'
counted "nothing sets it from a bare non-zero status" 'denied=\$rc' 0

# A FILE, not a variable, and the assertion says so. Both gates are called as
# `x=$(gate ...)` -- a subshell -- so a counter variable incremented inside
# either of them is discarded when the substitution closes, and the series
# publishes a confident zero on exactly the fleet it exists to report.
counted "both gates record a refusal" '^ +note_guest_attributes_denied$' 2
wired "the record outlives the subshell" 'printf .x.n. >>"\$GA_DENIED_FILE"'
wired "nothing counts refusals in a variable the subshell owns" \
  'GA_DENIED_FILE="\$STATE_DIR/ga-denied-\$POOL"'
counted "no subshell-local counter survives" 'GA_DENIED=\$\(\(GA_DENIED \+ 1\)\)' 0
wired "the file is truncated per pool per tick" '^ +: >"\$GA_DENIED_FILE"'
wired "the count is published" 'queue_series "ci_guest_attributes_denied" "\$ga_denied"'

# --- a skip is telemetry, not silence -----------------------------------------
#
# Only `cordoned` and `retired` were ever published, so a recycle that skipped
# every host on every tick was indistinguishable from one with nothing to do --
# which is how nine hosts sat on a stale template for a day underneath a
# `ci_hosts_stale_template` of 9 that was already saying so.
wired "skip verdicts are counted" 'RECYCLE_SKIPS\["\$skip_reason"\]='
# ...and only for a host the mechanism could have acted on: a current template
# OR registered capacity the host has lost. The second half is not optional --
# the capacity-lost reason never consults the template, so gated on `$tpl` alone
# the ticks leading up to that delete would publish nothing at all.
wired "skips are counted while the template is not current" '\[ "\$tpl" != "current" \]'
wired "a partial host is counted whatever its template" '\|\| \[ "\$HOST_REG" = "partial" \]'
wired "the reasons are a closed set" \
  'disabled \| not-running \| template \| registration-unknown \| booting \| at-capacity \| partial-grace\)'
wired "the zeroes are published too" 'for reason in disabled not-running template'
wired "skips share the recycle series" 'outcome\\":\\"skip-\$reason'

# --- a namespace that was never written is not a failed read (#1384) ----------
#
# Hosts built from a template that predates the publisher have no `ci/`
# namespace, and asking for one that does not exist is a 404 -- not an empty
# list. Read as "we did not get an answer", that held every such host forever:
# `ci_pin_holds_honoured` equal to the pool's host count, `ci_demand=0`, idle
# for an hour past a 900s grace, `min_hosts=0`, and no drain and no recycle,
# because both go through this gate. So the gate is RUN here, end to end, from
# the drain verdict through pin_hold_gate's real body, with gcloud answering in
# the three shapes that matter.
NS404="ERROR: (gcloud.compute.instances.get-guest-attributes) HTTPError 404: The resource 'ci/' of type 'Guest Attribute' was not found. This command is authenticated as sa@example.iam.gserviceaccount.com which is the active account specified by the [core/account] property."
INST404="ERROR: (gcloud.compute.instances.get-guest-attributes) HTTPError 404: The resource 'projects/p/zones/test-zone-a/instances/h1' was not found. This command is authenticated as sa@example.iam.gserviceaccount.com which is the active account specified by the [core/account] property"

# shellcheck source=/dev/null
source "$MOD/drain-decision.sh"
# shellcheck source=/dev/null
source "$MOD/beacon-decision.sh"

ctl_fn() { sed -n "/^$1() {/,/^}/p" "$CTL"; }
GATE_CODE=$(printf '%s\n' "$(ctl_fn zone_of_uri)" "$(ctl_fn guest_attributes_denied)" \
  "$(ctl_fn note_guest_attributes_denied)" "$(ctl_fn pin_hold_gate)")
case "$GATE_CODE" in
  *'pin_hold_gate() {'*'guest_attributes_namespace_absent'*) ;;
  *)
    FAIL=$((FAIL + 1))
    printf 'FAIL: pin_hold_gate() could not be extracted, or it no longer classifies the namespace 404\n'
    ;;
esac

# gate_run <gcloud-rc> <gcloud-stderr> [csv-rows] [cached "run expiry"] [sed-mutation]
# -> pin_hold_gate's verdict for host h1, cache file state appended as " cache=<...>"
gate_run() {
  local garc="$1" gerr="$2" rows="${3:-}" cache="${4:-}" mut="${5:-}"
  local dir code
  dir=$(mktemp -d)
  [ -z "$cache" ] || printf '%s' "$cache" >"$dir/pinhold-h1"
  # A veto episode and an error left from an earlier tick, so each run shows
  # whether the gate ended or kept them.
  printf 'read-failed 1' >"$dir/pinveto-h1"
  printf 'stale error' >"$dir/pinerr-h1"
  code="$GATE_CODE"
  [ -z "$mut" ] || code=$(printf '%s\n' "$code" | sed "$mut")
  (
    # Read by the lifted pin_hold_gate through `eval`, and the stubs below replace
    # what it calls -- none of which shellcheck can see.
    # shellcheck disable=SC2034
    STATE_DIR="$dir"
    # shellcheck disable=SC2034
    PROJECT=test-project
    # shellcheck disable=SC2034
    BEACON_NS=ci
    # shellcheck disable=SC2034
    PIN_HOLD_KEY=pin-hold
    # shellcheck disable=SC2034
    PIN_HOLD_MAX=7200
    # shellcheck disable=SC2034
    GA_DENIED_FILE=""
    # shellcheck disable=SC2317,SC2329
    log() { :; }
    # shellcheck disable=SC2317,SC2329
    event() { :; }
    # shellcheck disable=SC2317,SC2329
    timeout() { shift; "$@"; }
    # shellcheck disable=SC2317,SC2329
    gcloud() {
      [ "$garc" -eq 0 ] || { printf '%s\n' "$gerr" >&2; return "$garc"; }
      printf '%s' "$rows"
    }
    eval "$code"
    v=$(pin_hold_gate h1 "https://www.googleapis.com/compute/v1/projects/test-project/zones/test-zone-a/instances/h1")
    printf '%s cache=%s' "$v" "$(cat "$dir/pinhold-h1" 2>/dev/null)"
    printf '|veto=%s|err=%s' "$([ -e "$dir/pinveto-h1" ] && echo kept || echo ended)" \
      "$(cat "$dir/pinerr-h1" 2>/dev/null)"
  )
  rm -rf "$dir"
}

gate_expect() { # <description> <expected-prefix> <got>
  if [[ "$3" == "$2"* ]]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  want: %s*\n  got:  %s\n' "$1" "$2" "$3"
  fi
}

# The whole path, from the verdict the tick reaches for an idle host past its
# grace, through the veto, to "the removal proceeds".
e2e_drain=$(drain_decision RUNNING 0 3000 900 3 0 present 5000 600 complete)
gate_expect "an idle host past grace reaches a drain verdict" "drain:idle-past-grace" "$e2e_drain"
gate_expect "a host with no ci/ namespace is free, so its drain proceeds" \
  "free:no-hold cache=" "$(gate_run 1 "$NS404")"
# The fact is "no rows", not "no veto": a hold this controller already saw
# still governs, exactly as it would for a successful read that found nothing.
gate_expect "a remembered live hold survives a namespace 404" \
  "hold:run=88 expiry=9999999999 live cached" \
  "$(gate_run 1 "$NS404" "" "88 9999999999")"
# The neighbours stay failures. Each can hide a hold that is really there.
gate_expect "a missing INSTANCE is still a failed read" \
  "hold:run= expiry=0 read-failed status=1" "$(gate_run 1 "$INST404")"
gate_expect "a failed read leaves the cache untouched" \
  "hold:run=88 expiry=9999999999 read-failed status=1 cache=88 9999999999" \
  "$(gate_run 1 "$INST404" "" "88 9999999999")"
gate_expect "a 404 on some other namespace is still a failed read" \
  "hold:run= expiry=0 read-failed" \
  "$(gate_run 1 "ERROR: HTTPError 404: The resource 'other/' of type 'Guest Attribute' was not found.")"
gate_expect "a rate limit is still a failed read" \
  "hold:run= expiry=0 read-failed status=1" \
  "$(gate_run 1 "ERROR: HTTPError 429: Quota exceeded for quota metric 'Guest attribute queries'")"
gate_expect "a silent failure is still a failed read" \
  "hold:run= expiry=0 read-failed status=124" "$(gate_run 124 "")"
# And a real read still behaves as before: the classification added no path
# around a live published hold.
SOON=$(($(date -u +%s) + 600))
gate_expect "a live published hold still vetoes" \
  "hold:run=77 expiry=$SOON live published" \
  "$(gate_run 0 "" "pin-hold,77 $SOON")"
# THE MUTATION, run rather than imagined: with the new arm deleted, the
# namespace 404 is read-failed again and the host is held -- the #1384 bug.
# If this ever reads `free`, the assertions above are passing on something
# other than the classification.
# shellcheck disable=SC2016  # the sed script carries the literal $ names.
gate_expect "without the classification, the namespace 404 holds the host again" \
  "hold:run= expiry=0 read-failed status=1" \
  "$(gate_run 1 "$NS404" "" "" 's/guest_attributes_namespace_absent "\$(cat "\$errf")" "\$BEACON_NS"/false/')"

# And the wiring: BOTH readers classify it, from the caller's error text.
counted "both gates classify the namespace 404" \
  'guest_attributes_namespace_absent "\$\(cat "\$errf"\)" "\$BEACON_NS"; then$' 2

# The veto reaches Cloud Logging. log() stops at this VM's own file, which is
# why a veto that never lifted was invisible on three pools (#1384).
# One event per gate on the host walk: the recycle veto, the drain veto and the
# consolidated-drain veto (which names its hold c_hold).
counted "every veto is an event" '^ +pin_veto_event "\$host" "\$verdict" "\$(c_)?hold"$' 3
counted "  as many as the host walk has gates" 'pin_hold_gate "\$host" "\$host_uri"' 3
counted "no veto is left on log() alone" '^ +log "\$host: \$verdict -- VETOED' 0
wired "the veto event is throttled per host" 'throttled_event "\$STATE_DIR/pinveto-\$host" "\$cls" "\$sev" pin-hold-veto'
wired "an unexplained beacon read failure is a throttled event too" \
  'throttled_event "\$STATE_DIR/beaconerr-\$host" "status-\$rc" WARNING beacon-read-failed'
# A marker per host that nothing reaps is a file per host the pool ever had.
host_gone=$(awk '/rm -f "\$STATE_DIR\/idle-\$host" "\$STATE_DIR\/beaconmiss-\$host"/ { on = 1 } on { print } on && !/\\$/ { exit }' "$CTL")
for sf in pinveto pinerr beaconerr; do
  case "$host_gone" in
    *"\"\$STATE_DIR/$sf-\$host\""*) PASS=$((PASS + 1)) ;;
    *) FAIL=$((FAIL + 1)); printf 'FAIL: the %s marker goes when the host does\n' "$sf" ;;
  esac
  wired "the $sf marker is in the stale-marker sweep" "\"\\\$STATE_DIR\"/$sf-\\*"
  wired "the sweep strips the $sf prefix" "mname=\\\$\\{mname#$sf-\\}"
done

# --- what the gate leaves for the veto event (F2) ------------------------------
# gcloud's own words are the only account of an unexplained failure, so the
# gate keeps them; any read that answered clears them, and a free host ends the
# veto episode so its next hold is sent at once.
gate_expect "an unexplained failure keeps gcloud's error for the event" \
  "hold:run= expiry=0 read-failed status=1 cache=|veto=kept|err=ERROR: HTTPError 429" \
  "$(gate_run 1 "ERROR: HTTPError 429: Quota exceeded for quota metric 'Guest attribute queries'")"
gate_expect "the kept error is bounded to 300 bytes" \
  "hold:run= expiry=0 read-failed status=1 cache=|veto=kept|err=$(printf 'x%.0s' $(seq 300))" \
  "$(gate_run 1 "$(printf 'x%.0s' $(seq 400))")"
[[ "$(gate_run 1 "$(printf 'x%.0s' $(seq 400))")" == *"err=$(printf 'x%.0s' $(seq 301))"* ]] &&
  { FAIL=$((FAIL + 1)); printf 'FAIL: the kept error is longer than 300 bytes\n'; } || PASS=$((PASS + 1))
gate_expect "a namespace 404 ends the episode and leaves no error behind" \
  "free:no-hold cache=|veto=ended|err=" "$(gate_run 1 "$NS404")"
got=$(gate_run 0 "" "pin-hold,77 $SOON")
if [[ "$got" == "hold:run=77 expiry=$SOON live published "*" cache=77 $SOON|veto=kept|err=" ]]; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1))
  printf 'FAIL: a live hold keeps the episode but clears a stale error\n  got: %s\n' "$got"
fi

# --- the veto event: sent on a change of class, and on a heartbeat (F1) --------
#
# The same veto is re-decided every tick for every held host; sent every time
# it is hundreds of entries per hold and competes for flush_events' 500-entry
# batch. The sequence below is one host over several ticks, on a fake clock,
# through the real throttled_event and pin_veto_event.
VETO_CODE=$(printf '%s\n' "$(ctl_fn throttled_event)" "$(ctl_fn pin_veto_event)")
# veto_seq [sed-mutation] -> one "<sev>:<class>:<error>" per SENT event, ';'-joined
veto_seq() {
  local mut="${1:-}" dir code
  dir=$(mktemp -d)
  code="$VETO_CODE"
  [ -z "$mut" ] || code=$(printf '%s\n' "$code" | sed "$mut")
  (
    # shellcheck disable=SC2034
    STATE_DIR="$dir"
    # shellcheck disable=SC2034
    EVENT_HEARTBEAT=600
    NOW=1000000
    # shellcheck disable=SC2317,SC2329
    date() { echo "$NOW"; }
    # shellcheck disable=SC2317,SC2329
    log() { :; }
    # shellcheck disable=SC2317,SC2329
    event() {
      local sev="$1" kv cls="" er=""
      shift 4
      for kv in "$@"; do
        case "$kv" in class=*) cls=${kv#class=} ;; error=*) er=${kv#error=} ;; esac
      done
      printf '%s:%s:%s;' "$sev" "$cls" "$er" >>"$dir/sent"
    }
    eval "$code"
    live="hold:run=77 expiry=1000600 live published remaining=600s"
    pin_veto_event h1 drain:idle-past-grace "$live"            # t0: first -> sent
    NOW=1000060; pin_veto_event h1 drain:idle-past-grace "hold:run=77 expiry=1000600 live published remaining=540s"  # same class -> quiet
    NOW=1000599; pin_veto_event h1 drain:idle-past-grace "$live" # one second short of the heartbeat -> quiet
    NOW=1000600; pin_veto_event h1 drain:idle-past-grace "$live" # heartbeat -> sent
    printf 'HTTPError 503: backend\n' >"$dir/pinerr-h1"
    NOW=1000660; pin_veto_event h1 drain:idle-past-grace "hold:run= expiry=0 read-failed status=1" # class change -> sent
    NOW=1000720; pin_veto_event h1 drain:idle-past-grace "hold:run= expiry=0 read-failed status=1" # same -> quiet
    cat "$dir/sent"
  )
  rm -rf "$dir"
}
gate_expect "the veto is sent on change and on heartbeat, not every tick" \
  "INFO:live-published:;INFO:live-published:;WARNING:read-failed:HTTPError 503: backend ;" \
  "$(veto_seq)"
# Mutations, run: each must change the sequence, or the case above is passing
# on something other than the rule it names.
# shellcheck disable=SC2016
vm=$(veto_seq 's/"$(event_throttle_decision "$prev" "$class" "$now" "$EVENT_HEARTBEAT")" = "emit"/true/')
if [ "$vm" != "$(veto_seq)" ]; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1)); printf 'FAIL: removing the throttle did not change the veto sequence\n'
fi
# shellcheck disable=SC2016
vm=$(veto_seq 's/printf .%s %s. "$class" "$now" >"$sf"/:/')
if [ "$vm" != "$(veto_seq)" ]; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1)); printf 'FAIL: not recording the sent class did not change the veto sequence\n'
fi
# shellcheck disable=SC2016
vm=$(veto_seq 's/err=$(head -c 300 "$STATE_DIR\/pinerr-$host"/err=$(: "$STATE_DIR\/pinerr-$host"/')
if [ "$vm" != "$(veto_seq)" ]; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1)); printf 'FAIL: dropping the error did not change the veto sequence\n'
fi

if [ "$FAIL" -gt 0 ]; then
  echo "pin-hold-decision: $FAIL failed, $PASS passed"
  exit 1
fi
echo "pin-hold-decision: $PASS cases pass"
