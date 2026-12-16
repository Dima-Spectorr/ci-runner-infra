#!/usr/bin/env bash
# Self-test for the controller's recycle rule — the bounded cordon-then-retire
# path for a host that cannot be repaired in place, for either of its two
# reasons: a template the apply has moved past, and registered capacity the host
# has lost and cannot get back.
#
# This rule DELETES MACHINES on nobody's trigger. Every other deletion in this
# pool is answering a question about the host itself — is it dead, is it idle,
# is it terminal. This one answers a question about the FLEET: an apply has
# moved on and this host has not. So it can be wrong in a way the others cannot:
# a single bad read, applied uniformly, takes out every host at once, because
# every host is stale by the same reasoning.
#
# The cases below are therefore weighted toward what a WRONG verdict destroys,
# not toward what a right one achieves. Fail-safe first, budget second, and the
# recycle itself last.
#
# Every case is a real failure mode of this pool, not a synthetic input.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$HERE/../../modules/ci-runner-host-pool/scripts/recycle-decision.sh"

PASS=0
FAIL=0

# expect <expected-prefix> <description> <args...>
expect() {
  local want="$1" desc="$2"
  shift 2
  local got
  got=$(recycle_decision "$@")
  if [[ "$got" == "$want"* ]]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  args: %s\n  want: %s*\n  got:  %s\n' "$desc" "$*" "$want" "$got"
  fi
}

# args: status template busy reg age reg_grace in_flight max_unavail cordoned partial_for reserved_for

# --- the kill switch -----------------------------------------------------------
# A mechanism that deletes hosts on a schedule nobody triggered must be
# stoppable without a rollback, and must be OFF for any caller that has not
# opted in — every existing consumer of this module predates the feature.
expect skip:disabled "max_unavailable=0 disables recycling entirely" \
  RUNNING stale 0 present 9999 600 0 0 0
expect skip:disabled "disabled outranks every reason to recycle" \
  RUNNING stale 0 absent 9999 600 0 0 1
expect skip:disabled "no arguments at all must not authorise a deletion" \
  ""

# --- fail-safe: the read that could take out the pool --------------------------
# `unknown` is what a gcloud hiccup, a quota error or a renamed API field reads
# as. Treated as stale it would cordon EVERY host in one tick, because they
# would all read unknown together. Recycling late costs a release cycle;
# recycling on a bad read costs the pool.
expect skip:template "an unreadable template is never stale" \
  RUNNING unknown 0 present 9999 600 0 1 0
expect skip:template "a current-template host is left alone" \
  RUNNING current 0 present 9999 600 0 1 0
expect skip:template "current outranks an empty, ancient, idle host" \
  RUNNING current 0 absent 99999 600 0 4 0

# GitHub unreachable means busy=0 is evidence of nothing. Cordoning on it would
# deregister slots that are executing jobs.
expect skip:registration-unknown "GitHub unreachable: never cordon on an unproven idle" \
  RUNNING stale 0 unknown 9999 600 0 1 0
expect skip:registration-unknown "registration-unknown outranks a stale template" \
  RUNNING stale 0 unknown 9999 600 0 4 1

# A non-RUNNING host is drain_decision's unconditional delete already; racing it
# for the same instance in the same tick is how one delete fails noisily.
expect skip:not-running "a TERMINATED host is drain's business, not recycle's" \
  TERMINATED stale 0 present 9999 600 0 1 0
expect skip:not-running "a stopping Spot host is not recycled" \
  STOPPING stale 1 present 9999 600 0 1 0

# --- the churn loop this rule must not create ----------------------------------
# A booting host reads absent + busy=0, which is indistinguishable from an empty
# host ready to retire. Retire it there and the MIG recreates, the replacement
# boots, reads absent, and is shot in turn — forever, while every metric reports
# healthy recycling. This is the DataRetrival 2026-08-13 failure, in a new rule.
expect skip:booting "a 44s-old host is never retired as empty" \
  RUNNING stale 0 absent 44 600 0 1 0
expect skip:booting "booting outranks an available budget" \
  RUNNING stale 0 absent 599 600 0 4 0
expect retire "past the register grace, an empty stale host retires" \
  RUNNING stale 0 absent 601 600 0 1 0

# --- the budget: rolling, not all at once --------------------------------------
# A cordoned host's idle slots leave the pool immediately. Cordon every stale
# host at once and the fleet's whole spare capacity is gone in one tick, with
# every queued job waiting on a boot.
expect skip:at-capacity "one recycle already in flight blocks a second host" \
  RUNNING stale 2 present 9999 600 1 1 0
expect skip:at-capacity "the budget bounds retirement too, not only cordoning" \
  RUNNING stale 0 present 9999 600 2 2 0
expect reserve "budget with room left permits the next host" \
  RUNNING stale 2 present 9999 600 1 2 0
# A RESERVED host is in flight too: its replacement is already bought. Dropping
# it at the budget would pay for the surge and never cordon the old host.
expect reserve "an already-reserved host keeps its reservation at capacity" \
  RUNNING stale 2 present 9999 600 4 4 0 0 120
expect cordon "an already-reserved host is cordoned at capacity once due" \
  RUNNING stale 2 present 9999 600 4 4 0 0 600

# A host ALREADY mid-recycle is already counted in in_flight. Re-applying the
# budget to it would strand it: no idle slots, no way back, parked forever.
expect cordon "an already-cordoned host finishes its recycle at capacity" \
  RUNNING stale 1 partial 9999 600 3 1 1
expect retire "an already-cordoned host retires once its last job lands" \
  RUNNING stale 0 absent 9999 600 3 1 1

# --- the two phases ------------------------------------------------------------
# Nothing is ever killed. A busy host is cordoned, not retired: GitHub refuses
# to deregister an agent executing a job, so the working slot survives while
# every idle slot leaves the pool — after which no new job can reach this host.
expect reserve "a working stale host is reserved first, never retired" \
  RUNNING stale 1 present 9999 600 0 1 0
expect reserve "a fully busy stale host is reserved, not interrupted" \
  RUNNING stale 4 present 9999 600 0 1 0

# --- make before break ---------------------------------------------------------
# Measured 2026-10-11 on a 20-host pool at max_hosts with max_unavailable=4:
# four hosts cordoned with 2-3 jobs each, runs queued, and the autoscaler could
# buy nothing — the idle slots the cordons removed were simply lost, for a
# two-hour rollout. So a working host is RESERVED first: it keeps serving while
# its replacement is bought, and is cordoned only once register_grace — the
# module's own bound on a new host booting and registering — has passed.
expect reserve:stale-template "the first tick of a recycle reserves, it does not cordon" \
  RUNNING stale 2 present 9999 600 0 4 0 0 -1
expect reserve "a reservation younger than register_grace keeps serving" \
  RUNNING stale 2 present 9999 600 1 4 0 0 599
expect cordon:stale-template "at register_grace the replacement has had its boot: cordon" \
  RUNNING stale 2 present 9999 600 1 4 0 0 600
expect cordon "a replacement that never arrived does not hold the cordon forever" \
  RUNNING stale 2 present 9999 600 1 4 0 0 86400
expect reserve "the Windows grace is the Windows window" \
  RUNNING stale 1 present 9999 1200 1 4 0 0 900
expect retire "a reserved host whose last job lands retires without a cordon" \
  RUNNING stale 0 present 9999 600 1 4 0 0 120
# A cordon is never walked back into a reservation: its deregistered slots do
# not come back, so the host must keep moving towards retirement.
expect cordon "a cordoned host stays cordoned whatever its reservation reads" \
  RUNNING stale 2 partial 9999 600 1 4 1 0 0
expect cordon "a cordoned host with no reservation (pre-upgrade marker) stays cordoned" \
  RUNNING stale 2 partial 9999 600 1 4 1 0 -1
# The fail-safes still outrank the reservation.
expect skip:registration-unknown "a reserved host is never cordoned on an unreadable registration" \
  RUNNING stale 2 unknown 9999 600 1 4 0 0 9999
expect skip:disabled "the kill switch stops a reserved host too" \
  RUNNING stale 2 present 9999 600 1 0 0 0 9999
expect reserve "garbage in the reservation clock reads as no reservation" \
  RUNNING stale 2 present 9999 600 0 4 0 0 abc
expect cordon "cordoning is re-issued while any slot still works" \
  RUNNING stale 1 partial 9999 600 1 1 1
expect retire "the tick after the last job lands, the host retires" \
  RUNNING stale 0 partial 9999 600 1 1 1

# --- what recycle deliberately ignores ------------------------------------------
# The idle grace window keeps a host WARM for the next job. Keeping a stale host
# warm keeps the wrong startup script warm with it, so recycle does not wait on
# it — that is the whole difference from drain_decision.
expect retire "a stale host does not get the warm-idle grace window" \
  RUNNING stale 0 present 9999 600 0 1 0

# The min_hosts floor exists so the next job finds a hot host. The autoscaler is
# ONLY_UP with min_replicas = min_hosts, so retiring at the floor is not churn —
# it is the replacement, rebuilt from the CURRENT template. A rule that honoured
# the floor would leave a min_hosts=1 pool permanently un-upgradable.
expect retire "the floor does not protect a stale host from replacement" \
  RUNNING stale 0 present 9999 600 0 1 0

# --- the second reason: capacity the host lost and cannot get back --------------
#
# Measured on the Telnet pool, 2026-09-04. A drain was authorised at 13:11:46Z
# on a host idle past the grace window; the loop deregistered the first agent,
# a job arrived in the same tick, GitHub answered the second DELETE with 422,
# and the drain aborted. The guard did its job — the running job finished. What
# it does not do is put back the agent already removed, and agents here are not
# --ephemeral with Restart=no units, so that slot stayed gone: ci_slots_missing
# = 1 for fifty-five minutes, on a host with a perfectly current template.
#
# Nothing was going to repair it. This rule refused it for not being stale, and
# drain_decision's idle-past-grace path was the only one left — which fires only
# if the pool happens to go idle above its min_hosts floor. It did, at 14:05, by
# coincidence. On a pool at its floor the phantom slot lives as long as the host.
expect retire "a host that lost capacity is retired though its template is current" \
  RUNNING current 0 partial 9999 600 0 1 0 961
expect reserve:capacity-lost "a working capacity-lost host is reserved, never interrupted" \
  RUNNING current 2 partial 9999 600 0 1 0 3600
expect cordon:capacity-lost "and cordoned once its replacement has had its boot" \
  RUNNING current 2 partial 9999 600 1 1 0 3600 600
expect retire:capacity-lost "the reason is reported, so the delete can be explained afterwards" \
  RUNNING current 0 partial 9999 600 0 1 0 3600

# HYSTERESIS. Every slot registers for ONE job and its slot loop resets it before
# registering it again, inside about ninety seconds — during which the host reads
# `partial` while doing exactly what it is built to do. A rule that acted on one
# tick's read would delete hosts for running jobs.
# THE WINDOW IS NOT reg_grace. The loop bounds that reset at `timeout 900` and
# retries a failed one after 30 seconds — generous on purpose, so one wedged
# docker call is survived. A slot that IS coming back can therefore be
# missing for ~930s, and the host reads `partial` throughout. A rule that fired
# inside that window would race the host's own repair and win: the slot would
# have returned, and instead the pool cordons the rest and deletes the host.
expect skip:partial-grace "the default grace alone would race the host's own reset" \
  RUNNING current 0 partial 9999 600 0 1 0 700
expect skip:partial-grace "the reset's worst case is inside the window, not past it" \
  RUNNING current 0 partial 9999 600 0 1 0 930
expect retire "past the reset's worst case, the slot is not coming back" \
  RUNNING current 0 partial 9999 600 0 1 0 961
# ...and the floor is a floor, not a replacement: a pool that RAISED reg_grace
# for slow-booting hosts gets its own longer window, not the constant.
expect skip:partial-grace "a longer register grace widens the window with it" \
  RUNNING current 0 partial 9999 1800 0 1 0 1500
expect retire "and the longer window still ends" \
  RUNNING current 0 partial 9999 1800 0 1 0 1801

expect skip:partial-grace "a slot mid-reset is not capacity loss" \
  RUNNING current 0 partial 9999 600 0 1 0 90
expect skip:partial-grace "one tick of partial is never enough" \
  RUNNING current 0 partial 9999 600 0 1 0 0
expect skip:partial-grace "the boundary belongs to the window, not past it" \
  RUNNING current 0 partial 9999 600 0 1 0 959

# THE CALLER THAT DOES NOT TRACK IT. The parameter is tenth and defaults to 0,
# so an older caller — or one that cannot keep the clock — gets exactly the
# behaviour it had before this reason existed. Absence means "never", the same
# way max_unavailable=0 does.
expect skip:partial-grace "a caller that omits the clock never recycles for capacity" \
  RUNNING current 0 partial 9999 600 0 1 0

# The safety rules still outrank it — the reason is new, the fail-safes are not.
expect skip:disabled "the kill switch stops a capacity-lost recycle too" \
  RUNNING current 0 partial 9999 600 0 0 0 9999
expect skip:booting "the booting guard outranks the capacity reason too" \
  RUNNING current 0 partial 300 600 0 1 0 9999
expect skip:at-capacity "capacity-lost recycles are rolled, not done at once" \
  RUNNING current 0 partial 9999 600 1 1 0 9999
expect skip:not-running "a TERMINATED host is not recycled for missing slots" \
  TERMINATED current 0 partial 9999 600 0 1 0 9999

# `absent` is NOT this rule's business. A host with no agents at all is either
# still booting or already drain_decision's — and treating it here would put the
# churn loop back: retire, MIG recreates, replacement reads absent, shot in turn.
expect skip:template "a host with no agents at all is left to drain_decision" \
  RUNNING current 0 absent 9999 600 0 1 0 9999
# ...and `unknown` cannot manufacture the reason either. partial_seconds() clears
# the clock on any non-partial read, but the rule must not depend on it doing so.
expect skip:template "an unreadable registration is not capacity loss" \
  RUNNING current 0 unknown 9999 600 0 1 0 9999

# A stale template still wins the naming when both are true: it is the reason
# that also requires the host to be rebuilt, not merely replaced.
expect retire:stale-template "stale template outranks capacity-lost in the reason" \
  RUNNING stale 0 partial 9999 600 0 1 0 9999

# --- and the number is not a magic number --------------------------------------
#
# The 960s floor is DERIVED: the slot loop's reset timeout plus its retry
# interval, both declared in host-startup.sh. Those two live in a different file
# from the rule that depends on them, so nothing but this check stops somebody
# raising the reset's timeout to 1800 and, in the same release, teaching the
# controller to delete every host whose reset takes longer than sixteen minutes.
# Read out of the shipping text rather than restated, so the drift is the failure.
HOST_STARTUP="$HERE/../../modules/ci-runner-host-pool/scripts/host-startup.sh"
_sweep_timeout=$(sed -n 's|^ *if ! timeout \([0-9]*\) /opt/ci/job-hooks/slot-reset.sh completed .*|\1|p' "$HOST_STARTUP" | head -1)
_sweep_interval=$(awk '/if ! timeout [0-9]+ \/opt\/ci\/job-hooks\/slot-reset.sh completed/ { f = 1 }
  f && /^ *sleep [0-9]+$/ { print $2; exit }' "$HOST_STARTUP")
# shellcheck disable=SC2016  # the $window is the shipping source text being matched, not a variable to expand.
_floor=$(sed -n 's/.*\$window" -lt \([0-9]*\).*/\1/p' \
  "$HERE/../../modules/ci-runner-host-pool/scripts/recycle-decision.sh" | head -1)

if [ -z "$_sweep_timeout" ] || [ -z "$_sweep_interval" ] || [ -z "$_floor" ]; then
  FAIL=$((FAIL + 1))
  printf 'FAIL: could not read the reset bound or the rule floor — timeout=[%s] interval=[%s] floor=[%s]\n' \
    "$_sweep_timeout" "$_sweep_interval" "$_floor"
elif [ "$_floor" -ge $((_sweep_timeout + _sweep_interval)) ]; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1))
  printf 'FAIL: the hysteresis floor (%ss) no longer outlasts the slot loop reset (%ss + %ss)\n' \
    "$_floor" "$_sweep_timeout" "$_sweep_interval"
fi

# --- a pin hold vetoes the recycle, and gives its budget slot back --------------
# recycle_pin_veto() is what a live run's pin hold does to a verdict. The hold
# is a guest-attribute read against a per-instance rate limit, so the first
# question is whether to read it at all.
pv() { # <want> <desc> <args...>
  local want="$1" desc="$2" got
  shift 2
  got=$(recycle_pin_veto "$@")
  if [ "$got" = "$want" ]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  args: %s\n  want: %s\n  got:  %s\n' "$desc" "$*" "$want" "$got"
  fi
}
HELD="hold:run=42 expiry=1999999999 live label remaining=6000s"
FREE="free:no-hold"
# args: verdict cordoned reserved_for [hold]
pv go "a skip never reads the hold" "skip:at-capacity in-flight=4>=max=4" 0 -1
pv go "a reservation already running is not re-read every tick" \
  "reserve:stale-template busy=2 reserved_for=100s<600s" 0 100
pv ask "a NEW stale-template reservation reads the hold first" \
  "reserve:stale-template busy=2 reserved_for=-1s<600s" 0 -1
pv ask "a cordon reads the hold" "cordon:stale-template busy=2" 0 900
pv ask "a retire reads the hold" "retire:stale-template reg=present cordoned=0" 0 -1
pv ask "a running capacity-lost reservation still reads it every tick (#1596)" \
  "reserve:capacity-lost busy=1 reserved_for=100s<600s" 0 100
pv go "a free host proceeds" "cordon:stale-template busy=2" 0 900 "$FREE"
pv go "an empty hold verdict is not a hold" "cordon:stale-template busy=2" 0 900 ""
# THE BUG (2026-12-16): the cordon of a reserved stale host was vetoed and the
# reservation kept, so four pinned hosts held the whole budget for a day.
pv "veto release" "a vetoed stale-template cordon releases its reservation" \
  "cordon:stale-template busy=2" 0 9999 "$HELD"
pv "veto release" "a vetoed retire of a reserved host releases it too" \
  "retire:stale-template reg=present cordoned=0" 0 9999 "$HELD"
pv "veto" "a held host is not newly reserved, and has nothing to release" \
  "reserve:stale-template busy=2 reserved_for=-1s<600s" 0 -1 "$HELD"
pv "veto" "an unreadable hold is a hold, and still takes no new reservation" \
  "reserve:stale-template busy=2 reserved_for=-1s<600s" 0 -1 "hold:run= expiry=0 no-zone"
pv "veto" "a CORDONED held host keeps its marker: its slots do not come back" \
  "cordon:stale-template busy=2" 1 -1 "$HELD"
pv "veto release reset-partial" "a held capacity-lost reservation: release + clock restart (#1596)" \
  "reserve:capacity-lost busy=1 reserved_for=100s<600s" 0 100 "$HELD"
pv "veto reset-partial" "a held capacity-lost host with no reservation restarts its clock" \
  "reserve:capacity-lost busy=1 reserved_for=-1s<600s" 0 -1 "$HELD"
pv "veto" "a cordoned capacity-lost host keeps its partial clock" \
  "cordon:capacity-lost busy=1" 1 -1 "$HELD"
pv "veto release" "a reservation exactly register_grace old is still a reservation" \
  "cordon:stale-template busy=2" 0 600 "$HELD"
pv "veto" "a garbage reserved_for is no reservation" \
  "cordon:stale-template busy=2" 0 abc "$HELD"

# THE TICK, end to end. The two pure rules walked the way the controller walks
# them: the budget counted from the markers at the start of the tick, a new
# reservation / cordon / retire adding one, a released reservation giving one
# back. Every host is RUNNING, stale, registered and old enough; what varies is
# busy, the hold, and the marker each host starts the tick with.
#
#   host spec: <name>:<busy>:<held 0|1>:<reserved_for|-1>:<cordoned 0|1>
SIM_MAX=4
SIM_GRACE=600
declare -A SIM_BUSY=() SIM_HELD=() SIM_RES=() SIM_CORD=() SIM_GONE=()
SIM_ORDER=()
sim_load() {
  SIM_BUSY=() SIM_HELD=() SIM_RES=() SIM_CORD=() SIM_GONE=() SIM_ORDER=()
  local spec n b h r c
  for spec in "$@"; do
    IFS=: read -r n b h r c <<<"$spec"
    SIM_ORDER+=("$n")
    SIM_BUSY[$n]=$b SIM_HELD[$n]=$h SIM_RES[$n]=$r SIM_CORD[$n]=$c
  done
}
# sim_tick: one walk over SIM_ORDER; every surviving reservation then ages one
# register_grace, so a reservation taken this tick is mature on the next.
sim_tick() {
  local n v act hold in_flight=0
  for n in "${SIM_ORDER[@]}"; do
    [ -z "${SIM_GONE[$n]:-}" ] || continue
    if [ "${SIM_CORD[$n]}" = 1 ] || [ "${SIM_RES[$n]}" -ge 0 ]; then
      in_flight=$((in_flight + 1))
    fi
  done
  for n in "${SIM_ORDER[@]}"; do
    [ -z "${SIM_GONE[$n]:-}" ] || continue
    v=$(recycle_decision RUNNING stale "${SIM_BUSY[$n]}" present 99999 "$SIM_GRACE" \
      "$in_flight" "$SIM_MAX" "${SIM_CORD[$n]}" 0 "${SIM_RES[$n]}")
    act=$(recycle_pin_veto "$v" "${SIM_CORD[$n]}" "${SIM_RES[$n]}")
    if [ "$act" = ask ]; then
      hold="$FREE"
      [ "${SIM_HELD[$n]}" = 1 ] && hold="$HELD"
      act=$(recycle_pin_veto "$v" "${SIM_CORD[$n]}" "${SIM_RES[$n]}" "$hold")
    fi
    case "$act" in
      veto*)
        case " $act " in
          *" release "*) SIM_RES[$n]=-1; in_flight=$((in_flight - 1)) ;;
        esac
        continue
        ;;
    esac
    case "$v" in
      reserve:*)
        if [ "${SIM_RES[$n]}" -lt 0 ]; then SIM_RES[$n]=0; in_flight=$((in_flight + 1)); fi ;;
      cordon:*)
        if [ "${SIM_CORD[$n]}" != 1 ] && [ "${SIM_RES[$n]}" -lt 0 ]; then in_flight=$((in_flight + 1)); fi
        SIM_CORD[$n]=1 SIM_RES[$n]=-1 ;;
      retire:*)
        if [ "${SIM_CORD[$n]}" != 1 ] && [ "${SIM_RES[$n]}" -lt 0 ]; then in_flight=$((in_flight + 1)); fi
        SIM_GONE[$n]=1 ;;
    esac
  done
  for n in "${SIM_ORDER[@]}"; do
    [ "${SIM_RES[$n]}" -ge 0 ] && SIM_RES[$n]=$((SIM_RES[$n] + SIM_GRACE))
  done
  return 0
}
sim_retired() {
  local n c=0
  for n in "${SIM_ORDER[@]}"; do [ -n "${SIM_GONE[$n]:-}" ] && c=$((c + 1)); done
  echo "$c"
}
sim_markers() { # hosts still holding a budget slot (reserved or cordoned)
  local n c=0
  for n in "${SIM_ORDER[@]}"; do
    [ -z "${SIM_GONE[$n]:-}" ] || continue
    if [ "${SIM_CORD[$n]}" = 1 ] || [ "${SIM_RES[$n]}" -ge 0 ]; then c=$((c + 1)); fi
  done
  echo "$c"
}
sim_eq() { # <desc> <want> <got>
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"
  fi
}
PINNED=(p1:2:1:9999:0 p2:3:1:9999:0 p3:1:1:9999:0 p4:2:1:9999:0)
IDLE=(i1:0:0:-1:0 i2:0:0:-1:0 i3:0:0:-1:0 i4:0:0:-1:0 i5:0:0:-1:0 i6:0:0:-1:0)

# The live case, pinned hosts first in the walk: each releases as it is vetoed,
# so the idle hosts behind them are recycled in the SAME tick, up to the budget.
sim_load "${PINNED[@]}" "${IDLE[@]}"
sim_tick
sim_eq "4 pin-vetoed + 6 idle stale, pinned first: idle retired up to the budget in one tick" \
  4 "$(sim_retired)"
sim_eq "  and no vetoed host is left holding a slot" 0 "$(sim_markers)"
sim_eq "  the pinned hosts are still there, un-cordoned" "0 0 0 0" \
  "${SIM_CORD[p1]} ${SIM_CORD[p2]} ${SIM_CORD[p3]} ${SIM_CORD[p4]}"
sim_tick
sim_eq "  the next tick retires the remaining idle hosts" 6 "$(sim_retired)"
sim_eq "  and still reserves nothing for a held host" 0 "$(sim_markers)"

# Pinned hosts LAST: the idle ones read at-capacity on the tick the pinned
# reservations are released -- and are recycled on the next, from a budget the
# vetoed hosts no longer occupy.
sim_load "${IDLE[@]}" "${PINNED[@]}"
sim_tick
sim_eq "pinned last: the release tick frees every slot a vetoed reservation held" \
  0 "$(sim_markers)"
sim_tick
sim_eq "  and the next tick retires idle hosts up to the budget" 4 "$(sim_retired)"

# A vetoed reservation does not hold a budget slot: one pinned host and one busy
# unpinned host, budget 1. Before the fix the pinned host's reservation kept the
# only slot for as long as its hold was renewed, and the other host never moved.
SIM_MAX=1
sim_load p1:2:1:9999:0 b1:2:0:-1:0
sim_tick
sim_eq "budget 1: the vetoed reservation gives its slot to the next busy stale host" \
  "-1 600" "${SIM_RES[p1]} ${SIM_RES[b1]}"
sim_tick
sim_eq "  which cordons on schedule (make before break unchanged)" 1 "${SIM_CORD[b1]}"
sim_eq "  while the held host stays un-cordoned and un-reserved" "0 -1" \
  "${SIM_CORD[p1]} ${SIM_RES[p1]}"
# The hold lifts and the other host is gone: the held host is asked again and
# recycles like any other -- reserve first, cordon a register_grace later.
SIM_HELD[p1]=0
SIM_GONE[b1]=1
sim_tick
sim_eq "a host whose hold lifted reserves first, never cordons on the spot" \
  "0 600" "${SIM_CORD[p1]} ${SIM_RES[p1]}"
sim_tick
sim_eq "  and cordons once the reservation is register_grace old" 1 "${SIM_CORD[p1]}"

# What did NOT change: an unheld reserved host cordons and keeps its slot, and a
# CORDONED held host keeps its slot -- its deregistered slots do not come back.
SIM_MAX=4
sim_load f1:2:0:9999:0 c1:2:1:-1:1 "${IDLE[@]}"
sim_tick
sim_eq "an unheld mature reservation cordons and keeps its budget slot" 1 "${SIM_CORD[f1]}"
sim_eq "  a cordoned held host keeps its marker" 1 "${SIM_CORD[c1]}"
sim_eq "  so 2 slots stay in flight and only 2 idle hosts retire" 2 "$(sim_retired)"

# --- the surge: what the autoscaler is told while hosts are replaced ------------
# args: demand recycling_hosts recycling_busy max_hosts jobs_per_host
# The autoscaler buys ceil(published / jobs_per_host) hosts, ceiling
# max_hosts + recycle_max_unavailable. These pin the arithmetic that makes the
# replacement get bought, and the cap that makes the surge end.
surge() {
  local want="$1" desc="$2"
  shift 2
  local got
  got=$(recycle_surge_demand "$@")
  if [ "$got" = "$want" ]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  args: %s\n  want: %s\n  got:  %s\n' "$desc" "$*" "$want" "$got"
  fi
}
# The measured incident: 20 hosts x 4 slots, headroom 1 (3 jobs per host), at
# max_hosts with a queue, four hosts recycling with 10 jobs between them.
# Before: the autoscaler was told 90 jobs = 30 hosts, capped at 20 — nothing
# bought. Now: 60 shared (capped at 20 hosts) + 4 hosts' worth = 72 = 24 hosts.
surge 72 "a saturated pool at max_hosts buys one replacement per recycling host" \
  90 4 10 20 3
# Nothing recycling: the controller enforces max_hosts itself, because the
# autoscaler's max_replicas now carries the surge headroom.
surge 60 "with nothing recycling the demand is capped at max_hosts" \
  90 0 0 20 3
surge 7 "a pool under its ceiling is told its plain demand" \
  7 0 0 20 3
# A quiet pool: the recycling host carries its own 2 jobs and still asks for
# exactly one host's worth beside the shared 1 job: 1 + 3 = 4 = 2 hosts.
surge 4 "a recycling host counts as one host, its jobs carried by itself" \
  3 1 2 20 3
# The last warm host recycling: min_hosts 1, its 2 jobs are all the demand.
# The warm floor joins the shared part, so the replacement is bought first:
# 3 + 3 = 6 = 2 hosts, not 1 host and a pool that touches zero on retire.
surge 6 "recycling the last warm host buys its replacement before it goes" \
  2 1 2 20 3 1
surge 2 "the warm floor is not added while nothing recycles" \
  2 0 0 20 3 1
surge 63 "a warm floor above max_hosts is clamped to max_hosts" \
  0 1 0 20 3 99
# Busy reported above demand (a run listed late) must not go negative.
surge 3 "recycling busy above demand never subtracts below zero" \
  2 1 5 20 3
surge 0 "an empty pool with nothing recycling asks for nothing" \
  0 0 0 20 3
surge 60 "garbage in the recycle set degrades to the capped plain demand" \
  90 x 10 20 3
surge 90 "jobs_per_host 0 is floored at 1, never a division by zero downstream" \
  90 0 0 90 0
# The cap holds the WHOLE pool at max_hosts + recycling: here 20 + 4 = 24 hosts.
_p=$(recycle_surge_demand 500 4 12 20 3)
if [ $(((_p + 2) / 3)) -le 24 ]; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1))
  printf 'FAIL: surge exceeded max_hosts + recycling: %s jobs = %s hosts\n' "$_p" $(((_p + 2) / 3))
fi

# --- the idle-drain floor while a recycle is live -------------------------------
# args: published jobs_per_host min_hosts. The pool size the autoscaler is being
# told to hold; an idle drain below it is bought straight back next tick.
floor() {
  local want="$1" desc="$2"
  shift 2
  local got
  got=$(recycle_surge_floor "$@")
  if [ "$got" = "$want" ]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  args: %s\n  want: %s\n  got:  %s\n' "$desc" "$*" "$want" "$got"
  fi
}
floor 2 "an old host plus its replacement are both kept" 6 3 1
floor 24 "a saturated pool keeps max_hosts + recycling" 72 3 0
floor 2 "a part-filled host still rounds up" 4 3 0
floor 5 "never below the warm floor" 3 3 5
floor 0 "garbage published keeps nothing extra" x 3 0
floor 7 "jobs_per_host 0 is floored at 1" 7 0 0

# The autoscaler's ceiling is the other half of the surge. Read from the shipping
# Terraform, so a revert of max_replicas to max_hosts — which would silently cap
# the surge at zero on any pool already at its ceiling — fails here.
if grep -qE 'max_replicas[[:space:]]*=[[:space:]]*var\.max_hosts[[:space:]]*\+[[:space:]]*var\.recycle_max_unavailable' \
  "$HERE/../../modules/ci-runner-host-pool/main.tf"; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1))
  printf 'FAIL: the autoscaler max_replicas is not max_hosts + recycle_max_unavailable\n'
fi

# --- the derived ceiling of a pool with no max_hosts ---------------------------
# pool_quota_ceiling turns a region's quota into the hosts the pool may run.
# Each case pins ONE metric as the binding one and leaves the others generous,
# so a case can only pass by reading the metric it names.

# region <metric:limit:usage>... -> a compute.regions.get body with those quotas
region() {
  local q="" m l u
  for m in "$@"; do
    IFS=: read -r m l u <<<"$m"
    q="$q${q:+,}{\"metric\":\"$m\",\"limit\":$l,\"usage\":$u}"
  done
  printf '{"name":"r","quotas":[%s]}' "$q"
}

# ceil <want> <want rc> <desc> <pool_quota_ceiling args...>
ceil() {
  local want="$1" want_rc="$2" desc="$3" got rc
  shift 3
  got=$(pool_quota_ceiling "$@")
  rc=$?
  if [ "$got" = "$want" ] && [ "$rc" -eq "$want_rc" ]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  want: %s (rc %s)\n  got:  %s (rc %s)\n' "$desc" "$want" "$want_rc" "$got" "$rc"
  fi
}

# The live region this was designed against, 2026-12-14: twenty
# n2-standard-16 hosts with a 200 GB pd-balanced disk, no external IP.
LIVE=$(region CPUS:2400:6 N2_CPUS:750:320 E2_CPUS:500:0 INSTANCES:240:22 \
  SSD_TOTAL_GB:81920:4200 IN_USE_ADDRESSES:575:0)
ceil "46 46 N2_CPUS" 0 "the live region: N2_CPUS binds at 750 / 16 = 46 hosts" \
  "$LIVE" n2-standard-16 16 pd-balanced:200 false 20

# Free quota is SHARED. Another pool holding 320 more N2 vCPUs leaves this one
# 110 / 16 = 6 more hosts than it has - not the 46 the limit alone allows.
ceil "26 46 N2_CPUS" 0 "usage by another pool lowers the ceiling, not the limit" \
  "$(region CPUS:2400:6 N2_CPUS:750:640 INSTANCES:240:42 SSD_TOTAL_GB:81920:8200)" \
  n2-standard-16 16 pd-balanced:200 false 20

# Over quota (a limit lowered under running hosts, and another pool holding the
# rest): the pool keeps what it has up to the limit - a negative free count
# would read 22 - 5 = 17 and shrink the ceiling below the hosts it runs.
ceil "20 20 N2_CPUS" 0 "usage above the limit holds at limit / per, never below zero" \
  "$(region N2_CPUS:320:400 INSTANCES:240:22 SSD_TOTAL_GB:81920:4400)" \
  n2-standard-16 16 pd-balanced:200 false 22

# E2 counts against CPUS, NOT against the E2_CPUS row the region also lists.
ceil "6 6 CPUS" 0 "an e2 host is counted against CPUS" \
  "$(region CPUS:24:0 E2_CPUS:500:0 INSTANCES:1000:0)" e2-standard-4 4 "" false 0
ceil "6 6 CPUS" 0 "an n1 host is counted against CPUS" \
  "$(region CPUS:24:0 N1_CPUS:500:0 INSTANCES:1000:0)" n1-standard-4 4 "" false 0
# A family with no row of its own falls back to CPUS.
ceil "300 300 CPUS" 0 "a family with no <FAMILY>_CPUS row falls back to CPUS" \
  "$(region CPUS:2400:0 INSTANCES:1000:0)" c4-standard-8 8 "" false 0

# Each non-CPU metric, binding on its own.
ceil "10 10 INSTANCES" 0 "INSTANCES binds at one per host" \
  "$(region N2_CPUS:10000:0 INSTANCES:10:0)" n2-standard-16 16 "" false 0
ceil "5 5 SSD_TOTAL_GB" 0 "pd-balanced counts against SSD_TOTAL_GB" \
  "$(region N2_CPUS:10000:0 INSTANCES:1000:0 SSD_TOTAL_GB:1000:0 DISKS_TOTAL_GB:100000:0)" \
  n2-standard-16 16 pd-balanced:200 false 0
ceil "5 5 DISKS_TOTAL_GB" 0 "pd-standard counts against DISKS_TOTAL_GB" \
  "$(region N2_CPUS:10000:0 INSTANCES:1000:0 SSD_TOTAL_GB:100000:0 DISKS_TOTAL_GB:1000:0)" \
  n2-standard-16 16 pd-standard:200 false 0
ceil "2 2 SSD_TOTAL_GB" 0 "two disks of one host are summed" \
  "$(region N2_CPUS:10000:0 INSTANCES:1000:0 SSD_TOTAL_GB:1000:0)" \
  n2-standard-16 16 pd-balanced:200,pd-ssd:300 false 0
ceil "3 3 IN_USE_ADDRESSES" 0 "an external IP counts against IN_USE_ADDRESSES" \
  "$(region N2_CPUS:10000:0 INSTANCES:1000:0 IN_USE_ADDRESSES:3:1)" \
  n2-standard-16 16 "" true 1
ceil "625 625 N2_CPUS" 0 "and a host without one does not" \
  "$(region N2_CPUS:10000:0 INSTANCES:1000:0 IN_USE_ADDRESSES:3:1)" \
  n2-standard-16 16 "" false 1

# A machine-type change (n2 -> n2d): hosts still on the OLD family hold none
# of the new family's vCPUs. The live case, 2026-12-15: 45 n2 hosts, the
# template now n2d-standard-16, N2D_CPUS 750 with 32 used by another pool.
# 45 old + min(46, 0 + 44) = 89, limit 46 + 45 = 91; read the old way it was 46.
MIX=$(region N2_CPUS:750:720 N2D_CPUS:750:32 INSTANCES:240:49 SSD_TOTAL_GB:81920:10000)
ceil "89 91 N2D_CPUS" 0 "old-family hosts are added on top of the new family's quota" \
  "$MIX" n2d-standard-16 16 pd-balanced:200 false 45 45
ceil "46 46 N2D_CPUS" 0 "without other_family the same hosts are counted against it (the old arithmetic)" \
  "$MIX" n2d-standard-16 16 pd-balanced:200 false 45
# Half migrated: 20 n2 + 25 n2d (N2D usage 32 + 400). 20 + min(46, 25 + 19) = 64.
ceil "64 66 N2D_CPUS" 0 "a half-migrated pool counts only its new-family hosts against the new quota" \
  "$(region N2D_CPUS:750:432 INSTANCES:240:49 SSD_TOTAL_GB:81920:10000)" \
  n2d-standard-16 16 pd-balanced:200 false 45 20
# Family-blind metrics still count every host: INSTANCES binding at 50 with 45
# hosts leaves 45 + 5 = 50, whatever their family.
ceil "50 50 INSTANCES" 0 "INSTANCES counts old-family hosts too" \
  "$(region N2D_CPUS:10000:0 INSTANCES:50:45)" n2d-standard-16 16 "" false 45 45
# other_family can never exceed the hosts the pool has, and junk reads as 0.
ceil "89 91 N2D_CPUS" 0 "other_family above existing_hosts is capped at it" \
  "$MIX" n2d-standard-16 16 pd-balanced:200 false 45 99
ceil "46 46 N2D_CPUS" 0 "a non-numeric other_family reads as 0" \
  "$MIX" n2d-standard-16 16 pd-balanced:200 false 45 x

# quota_cpu_metric: the CPU metric a machine type draws on, by the same rule.
qcm() {
  local got
  got=$(quota_cpu_metric "$1")
  if [ "$got" = "$2" ]; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); printf 'FAIL: quota_cpu_metric %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$got"; fi
}
qcm n2-standard-16 N2_CPUS
qcm n2d-standard-16 N2D_CPUS
qcm e2-standard-4 CPUS
qcm n1-standard-8 CPUS
qcm c3-highcpu-22 C3_CPUS
qcm "" ""

# Unreadable input is `unknown`, rc 1 - the caller holds its last ceiling.
ceil "unknown no-guest-cpus" 1 "no vCPU count is unknown, not zero" \
  "$LIVE" n2-standard-16 "" pd-balanced:200 false 20
ceil "unknown no-machine-type" 1 "no machine type is unknown" \
  "$LIVE" "" 16 pd-balanced:200 false 20
ceil "unknown unreadable-region" 1 "a region body that is not JSON is unknown" \
  "not json" n2-standard-16 16 pd-balanced:200 false 20
ceil "unknown no-CPUS-quota" 1 "a region with no CPU row at all is unknown" \
  "$(region INSTANCES:1000:0)" n2-standard-16 16 "" false 0

# --- the dynamic path is wired, and only for a dynamic pool ----------------------
# Read from the shipping files: a static pool must keep its exact behaviour, so
# the static autoscaler keeps max_hosts + recycle_max_unavailable (asserted just
# above) and exists only when max_hosts is a number, and the dynamic one is the
# one whose max_replicas the controller owns.
MAIN_TF="$HERE/../../modules/ci-runner-host-pool/main.tf"
STARTUP_SH="$HERE/../../modules/ci-runner-host-pool/scripts/controller-startup.sh"
tf_has() { # <desc> <fixed string> <file>
  if grep -qF -- "$2" "$3"; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); printf 'FAIL: %s\n  missing: %s\n' "$1" "$2"
  fi
}
_static=$(sed -n '/^resource "google_compute_region_autoscaler" "hosts" {/,/^}/p' "$MAIN_TF")
_dyn=$(sed -n '/^resource "google_compute_region_autoscaler" "hosts_dynamic" {/,/^}/p' "$MAIN_TF")
for _blk in "$_static" "$_dyn"; do
  if [ "$(printf '%s\n' "$_blk" | grep -c .)" -ge 10 ]; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); printf 'FAIL: an autoscaler block this section reads was not found\n'
  fi
done
eqc() { # <desc> <want> <got>
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); printf 'FAIL: %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"
  fi
}
_n() { printf '%s\n' "$1" | grep -cF -- "$2"; }
eqc "the static autoscaler exists only for a numeric max_hosts" 1 \
  "$(_n "$_static" 'count = local.max_hosts_dynamic ? 0 : 1')"
eqc "the static autoscaler does not ignore its max_replicas" 0 \
  "$(_n "$_static" 'ignore_changes')"
eqc "the dynamic autoscaler exists only for a null max_hosts" 1 \
  "$(_n "$_dyn" 'count = local.max_hosts_dynamic ? 1 : 0')"
eqc "the dynamic autoscaler leaves max_replicas to the controller" 1 \
  "$(_n "$_dyn" 'ignore_changes = [autoscaling_policy[0].max_replicas]')"
tf_has "the existing autoscaler keeps its state address" \
  'to   = google_compute_region_autoscaler.hosts[0]' "$MAIN_TF"
tf_has "null max_hosts is what makes a pool dynamic" \
  'max_hosts_dynamic = var.max_hosts == null' "$MAIN_TF"
# The controller: the derived ceiling replaces MAX_HOSTS only inside the
# dynamic branch, and the demand cap still reads MAX_HOSTS at both call sites.
_refresh=$(sed -n '/^refresh_dynamic_ceiling()/,/^}/p' "$STARTUP_SH")
eqc "refresh_dynamic_ceiling was found" yes \
  "$([ "$(printf '%s\n' "$_refresh" | grep -c .)" -ge 10 ] && echo yes || echo no)"
eqc "refresh_dynamic_ceiling derives from pool_quota_ceiling" 1 \
  "$(_n "$_refresh" 'pool_quota_ceiling ')"
# shellcheck disable=SC2016  # source text matched literally
eqc "refresh_dynamic_ceiling passes the other-family host count" 1 \
  "$(_n "$_refresh" '"$have" "$other")')"
eqc "refresh_dynamic_ceiling classifies hosts by quota_cpu_metric" 2 \
  "$(_n "$_refresh" 'quota_cpu_metric ')"
# The old template is deleted by the apply that replaces it while its hosts
# still run (measured 2026-12-15), so a host's family is read from the instance.
eqc "refresh_dynamic_ceiling reads old hosts' machine type from the instances" 1 \
  "$(_n "$_refresh" 'gcloud compute instances list')"
# shellcheck disable=SC2016  # source text matched literally
eqc "refresh_dynamic_ceiling does not read it from the (possibly deleted) template" 0 \
  "$(_n "$_refresh" 'instance-templates describe "$otpl"')"
eqc "refresh_dynamic_ceiling sets the autoscaler max" 1 \
  "$(_n "$_refresh" 'update-autoscaling')"
# shellcheck disable=SC2016  # source text matched literally
eqc "the tick refreshes the ceiling only for a dynamic pool" 1 \
  "$(grep -cF 'if [ "$POOL_DYNAMIC" = true ]; then refresh_dynamic_ceiling; fi' "$STARTUP_SH")"
# Every write of MAX_HOSTS is one of the four known ones: the file-scope
# default, pool_select, and the two arms of the dynamic refresh.
# shellcheck disable=SC2016  # source text matched literally
eqc "MAX_HOSTS is written only by the default, pool_select and the dynamic refresh" \
  "$(grep -c 'MAX_HOSTS=' "$STARTUP_SH")" \
  "$(grep -cxE '(MAX_HOSTS=0|  MAX_HOSTS="\$\{P_MAX\[\$POOL\]\}"|    MAX_HOSTS="\$(ceiling|held)")' "$STARTUP_SH")"
# shellcheck disable=SC2016  # source text matched literally
eqc "both demand-cap call sites still pass MAX_HOSTS" 2 \
  "$(grep -cF 'recycle_surge_demand "$DEMAND_TOTAL" "$recycle_hosts" "$recycle_busy"' "$STARTUP_SH")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
