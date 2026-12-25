# shellcheck shell=bash
# merge-lane — what to do with one candidate pull request, as PURE functions.
#
# WHY THIS FILE EXISTS
#
# This repository ran Mergify, and the thing Mergify could not be made to do is
# merge a green pull request promptly. Measured here on 2026-08-23, from the
# last required check reporting success to Mergify acting:
#
#   #328  11m06s      #332   8m55s
#   #326  17m24s      #333  20m01s
#
# and on a consumer repository over 2026-08-22..23 two pull requests that were
# green, unconflicted and unreviewed took 17h11m and 18h00m. The cause was never
# Mergify being slow to think: it reacts to its OWN merges in 13-14 seconds,
# measured three times out of three. It is slow to be TOLD. Mergify is a third
# party that learns about a check-run over a webhook, and a webhook that is
# missed or late leaves a fully green pull request sitting on "under evaluation"
# until a periodic re-evaluation minutes — sometimes tens of minutes — later.
#
# `mergify-nudge` was the attempt to fix that from outside, and it worked as far
# as it could: it capped the stall at roughly three and a half minutes by
# sleeping on a runner and then posting `@mergifyio refresh`. It could not do
# better, because a nudge cannot be sent before you have waited long enough to
# know a nudge is needed. Paying a runner to sleep in order to tell a vendor
# something GitHub already knows is the shape of the problem, not a fix for it.
#
# The second cost was worse than the latency. Mergify validates a queued pull
# request on a THROWAWAY DRAFT pushed to `mergify/merge-queue/<sha>` unless the
# queue is serial, unbatched and single-step — and every one of those drafts is
# a second full CI run. On the consumer repository above, 87 of 122 queue-draft
# runs FAILED, almost all of them at `Set up runner`, `Initialize containers` or
# `Complete runner`. That is the fleet, not the diff. A dequeue is terminal, so
# each of those failures parked a good pull request until a human typed
# `@mergifyio queue`. The speculative-draft model took the fleet's flakiness and
# multiplied it by the queue depth.
#
# So the queue moves into the repository. GitHub already knows CI finished — it
# is the thing that finished it — and a `workflow_run` trigger in the same
# repository is dispatched by GitHub itself, with no webhook to a third party in
# the path. The decision below is what that workflow asks about each candidate.
#
# WHY THE LOGIC IS HERE AND NOT IN THE WORKFLOW
#
# The same argument every other `*-decision.sh` in this fleet makes. A
# `workflow_run` workflow runs only from the DEFAULT BRANCH, so the pull request
# that changes it proves nothing about it and cannot: the first run is the first
# CI completion after the merge. Logic that lives in YAML is therefore logic
# that ships untested. Everything that DECIDES anything lives in these
# functions, `merge-lane-decision.selftest.sh` asserts them on a pull request
# that can actually run, and the workflow is left holding only the API calls.
#
# THE INVARIANTS
#
#  A. NEVER merge on anything but a required check that is GREEN ON THE HEAD SHA
#     that is about to be merged. Not "green recently", not "green on an earlier
#     push". `required_green` is counted by the caller against the head sha and
#     nothing else.
#
#  B. A MISSING required check is not a passing one. The most dangerous shape
#     here is a repository that renames a required check: every check present is
#     green, none is failing, and the gate silently stops gating. `missing` is
#     therefore a first-class input and it blocks.
#
#  C. NEVER merge a pull request whose base has moved without re-running its CI
#     against the moved base. That re-run is the ENTIRE reason a queue exists
#     rather than plain auto-merge, and it is what catches two sessions whose
#     changes pass alone and break together.
#
#  D. Validation happens IN PLACE, on the pull request's own branch. There is no
#     speculative draft, no `merge-queue/<sha>` ref, and therefore no second CI
#     run for a pull request whose base never moved — which is the common case.
#     A branch that is already current merges on the run that saw it go green.
#
# Tenancy-agnostic — no customer literals, no repository knowledge, no branch
# name beyond the base the caller passes in. Every threshold is an argument.

# ---------------------------------------------------------------------------
# lane_verdict — the whole rule, as one function over one pull request.
#
#   lane_verdict <draft> <base> <lane_base> <conflict> <required_total> \
#                <required_green> <missing> <failed> <pending> <behind> \
#                <inflight_age> <inflight_budget> [strict]
#
# draft            1 if the pull request is a draft, else 0
# base             the pull request's base branch
# lane_base        the branch this lane merges into
# conflict         1 if GitHub reports the branch unmergeable, 0 if mergeable,
#                  and "" if GitHub has not computed it yet (it is async)
# required_total   how many checks the lane requires, from configuration
# required_green   how many of them are green ON THE HEAD SHA
# missing          how many of them reported nothing at all on the head sha
# failed           how many of them failed, timed out or were cancelled
# pending          how many are still running
# behind           commits the base has that this branch does not
# inflight_age     seconds since this head's checks last moved (newest
#                  check-run start or finish, status, or check_suite), or ""
#                  when nothing has reported on it at all
# inflight_budget  seconds an entry's checks may stay silent before it is dropped
# strict           1 if this base requires a branch to be UP TO DATE before it
#                  may merge, 0 if it does not. Defaults to 1, which is the
#                  behaviour this rule had before the argument existed.
#
#                  This is not a preference. It is GitHub's own
#                  `strict_required_status_checks_policy` on the base, and the
#                  lane must not be stricter than the branch it merges into:
#                  updating a branch that is allowed to merge behind throws away
#                  a green suite, spends a full CI run to rebuild the same
#                  answer, and moves the head sha — so on a busy repository the
#                  base has moved again before the run finishes and the pull
#                  request never converges. Measured on IntegrateIT 2026-08-25:
#                  ~20 of ~70 open pull requests sat in `update:behind` on every
#                  pass of a non-strict base, and the lane spent its whole
#                  action budget re-updating them instead of merging any.
#
# Prints exactly one `verdict:reason key=value...` line and returns 0. The
# caller never has to interpret an exit code, and an unparseable input is a
# verdict rather than a crash — a lane that dies on bad input stops merging
# everything, which is a worse failure than declining one pull request.
#
# Verdicts:
#   skip:*     not a candidate; the lane moves to the next pull request
#   wait:*     a candidate, but the answer is not known yet; leave it alone
#   update:*   a candidate whose base moved; update it and let CI re-run
#   drop:*     in flight for too long; release it and say so
#   merge:*    merge it now
# ---------------------------------------------------------------------------
lane_verdict() {
  local draft="${1:-}"
  local base="${2:-}"
  local lane_base="${3:-}"
  local conflict="${4:-}"
  local required_total="${5:-}"
  local required_green="${6:-}"
  local missing="${7:-}"
  local failed="${8:-}"
  local pending="${9:-}"
  local behind="${10:-}"
  local inflight_age="${11:-}"
  local inflight_budget="${12:-}"
  # Anything that is not an explicit 0 is strict, including an empty argument
  # from a caller that predates this parameter. Fail CLOSED: being needlessly
  # strict costs a CI run, while being wrongly permissive asks GitHub for a
  # merge it will refuse.
  local strict="${13:-1}"
  [ "$strict" = "0" ] || strict=1

  local n
  for n in "$required_total" "$required_green" "$missing" "$failed" "$pending" "$behind"; do
    if ! [[ "$n" =~ ^[0-9]+$ ]]; then
      echo "skip:unparseable-counts total=$required_total green=$required_green missing=$missing failed=$failed pending=$pending behind=$behind"
      return 0
    fi
  done

  # A lane with nothing to require would merge on no evidence whatsoever. This
  # is configuration being empty or unreadable, not a pull request being ready,
  # and it fails CLOSED for every pull request until somebody fixes it.
  if [ "$required_total" -eq 0 ]; then
    echo "skip:no-required-checks-configured"
    return 0
  fi

  if [ -z "$base" ] || [ -z "$lane_base" ]; then
    echo "skip:no-base base=$base lane_base=$lane_base"
    return 0
  fi

  if [ "$base" != "$lane_base" ]; then
    echo "skip:base base=$base lane_base=$lane_base"
    return 0
  fi

  # A draft is the author saying "not yet" and it is checked BEFORE the
  # in-flight budget: a pull request converted to draft while the lane held it
  # should be released quietly, not reported as having timed out.
  if [ "$draft" = "1" ]; then
    echo "skip:draft"
    return 0
  fi

  # An entry that has been in flight past its budget is released before any
  # further judgement. Without this a pull request whose re-run never produces a
  # conclusion — a lost runner, a workflow that no longer exists on the moved
  # base — holds a serial lane forever, and everything behind it waits out a
  # decision nobody is going to make. This is `checks_timeout`, kept.
  #
  # `pending + missing > 0` is the load-bearing half of the condition, not a
  # refinement of it. The caller measures `inflight_age` as the time since the
  # head's checks last MOVED — the newest check-run start or finish, status
  # update or check_suite creation — so a pull request whose CI is still
  # starting and finishing shards is never "in flight too long", however old
  # its commit. By that clock a pull request that went green last week is
  # still old, so without this term the lane would drop exactly the entries it
  # should merge. The budget bounds SILENT WAITING, so it may only fire while
  # something is still being waited on.
  if [ -n "$inflight_age" ] && [ -n "$inflight_budget" ] && [ $((pending + missing)) -gt 0 ]; then
    if [[ "$inflight_age" =~ ^[0-9]+$ ]] && [[ "$inflight_budget" =~ ^[0-9]+$ ]]; then
      if [ "$inflight_age" -gt "$inflight_budget" ]; then
        echo "drop:budget-exceeded age=$inflight_age budget=$inflight_budget"
        return 0
      fi
    fi
  fi

  # GitHub computes mergeability asynchronously and reports null until it has.
  # Treating "not computed yet" as "no conflict" is how a lane merges into a
  # conflict; treating it as a conflict is how a lane skips a good pull request
  # forever. It is neither — it is a wait, and the next CI completion or sweep
  # asks again.
  if [ -z "$conflict" ]; then
    echo "wait:mergeability-unknown"
    return 0
  fi

  if [ "$conflict" = "1" ]; then
    echo "skip:conflict"
    return 0
  fi

  # Red before pending: a pull request with one failure and one still running is
  # not going to merge, and reporting it as `wait` would hold a serial lane for
  # the remaining runtime of a job whose verdict cannot change the outcome.
  if [ "$failed" -gt 0 ]; then
    echo "skip:red failed=$failed"
    return 0
  fi

  if [ "$pending" -gt 0 ]; then
    echo "wait:pending pending=$pending"
    return 0
  fi

  # Invariant B. Distinguished from `wait:pending` deliberately: pending is a
  # check that exists and is running, missing is a check that never reported.
  # The second is usually a renamed job or a path filter that skipped it, and
  # calling it `wait` would hide a permanent condition behind a word that means
  # "ask again later".
  if [ "$missing" -gt 0 ]; then
    echo "skip:missing-required missing=$missing total=$required_total"
    return 0
  fi

  if [ "$required_green" -lt "$required_total" ]; then
    echo "skip:not-all-green green=$required_green total=$required_total"
    return 0
  fi

  # Invariant C. Everything above was true of the head sha as it stands; this
  # asks whether the base it was true AGAINST is still the base it would merge
  # into. If not, the pull request is a candidate but not yet a merge: update it
  # and let its own CI answer the question again.
  #
  # ONLY when the base actually demands it. On a base whose required checks are
  # not strict, GitHub will merge a branch that is behind, so an update here
  # would be the lane inventing a rule the repository does not have — see the
  # `strict` argument for what that costs.
  if [ "$strict" = "1" ] && [ "$behind" -gt 0 ]; then
    echo "update:behind behind=$behind"
    return 0
  fi

  echo "merge:ready green=$required_green total=$required_total"
  return 0
}

# ---------------------------------------------------------------------------
# lane_admits — is this verdict one the lane acts on?
#
# The lane processes ONE pull request per acquisition of the lock, and this is
# how it picks. `merge` and `update` are actions; `drop` is an action too, since
# releasing a stuck entry is what lets the lane make progress next time.
# ---------------------------------------------------------------------------
lane_admits() {
  case "${1%%:*}" in
    merge | update | drop) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# lane_settled_red — do a head's check counts ALONE prove it cannot be acted on?
#
#   lane_settled_red <required_green> <missing> <failed> <pending>
#
# Returns 0 when every required check has FINISHED on the head and at least one
# of them failed: `failed > 0`, `pending = 0`, `missing = 0`. Returns 1 for
# anything else, including a count that is not a number.
#
# WHY THIS ONE SHAPE, AND NO OTHER, MAY SKIP THE REST OF THE READS.
#
# `lane_verdict` asks its questions in a fixed order: draft, the in-flight
# budget, mergeability, red, pending, missing, green, behind. For a head with
# these counts the budget cannot fire — it needs `pending + missing > 0` — and
# everything after it ends at `skip:red` or earlier: `wait:mergeability-unknown`
# or `skip:conflict`. All three are verdicts the lane does not act on. So
# whatever the mergeability read, the head-commit age and the base comparison
# would have said, this pull request is not a candidate, and the caller may
# decline to pay for them. It cannot change which pull request wins, because
# this one was never in the ranking.
#
# A head that failed with something still PENDING or MISSING is deliberately not
# settled: once it outlives the in-flight budget it becomes `drop`, which is an
# action and ranks first. That needs its age, so it is read in full as before.
# ---------------------------------------------------------------------------
lane_settled_red() {
  local green="${1:-}" missing="${2:-}" failed="${3:-}" pending="${4:-}" n
  for n in "$green" "$missing" "$failed" "$pending"; do
    [[ "$n" =~ ^[0-9]+$ ]] || return 1
  done
  [ "$failed" -gt 0 ] && [ "$pending" -eq 0 ] && [ "$missing" -eq 0 ]
}

# ---------------------------------------------------------------------------
# lane_priority_of — the lane priority a label set carries.
#
#   lane_priority_of <labels-csv> <prefix>
#
# Prints the number after <prefix> on the LAST label that carries one, or 50
# when none does. A suffix that is not a whole number is not a priority.
# ---------------------------------------------------------------------------
lane_priority_of() {
  local labels="${1:-}" prefix="${2:-}" priority=50 l p _labels=()
  IFS=',' read -ra _labels <<<"$labels"
  for l in "${_labels[@]}"; do
    if [[ "$l" == "$prefix"* ]]; then
      p="${l#"$prefix"}"
      [[ "$p" =~ ^[0-9]+$ ]] && priority="$p"
    fi
  done
  echo "$priority"
}

# ---------------------------------------------------------------------------
# lane_rank — the order candidates are considered in.
#
#   lane_rank <verdict> <priority> <age_seconds>
#
# Prints a sortable key, lowest first. Three fields, fixed width, so a plain
# `sort` orders them:
#
#   1. action class — an entry already in flight (`drop`) is resolved before a
#      fresh `merge`, and a `merge` before an `update`. Merging what is ready
#      before starting a re-run is what keeps a serial lane's throughput up: the
#      merge takes seconds, the update takes a CI run, and doing the update
#      first would make the ready pull request wait for it.
#   2. priority — the lane's own, which is a thing Mergify's serial queue could
#      not express and GitHub's cannot either. A docs-only fix does not queue
#      behind an infrastructure change.
#   3. age — oldest first, so nothing starves.
# ---------------------------------------------------------------------------
lane_rank() {
  local verdict="${1:-}"
  local priority="${2:-50}"
  local age="${3:-0}"
  local class

  case "${verdict%%:*}" in
    drop) class=0 ;;
    merge) class=1 ;;
    update) class=2 ;;
    *) class=9 ;;
  esac

  [[ "$priority" =~ ^[0-9]+$ ]] || priority=50
  [[ "$age" =~ ^[0-9]+$ ]] || age=0

  # Age descends so that oldest sorts first, and it is clamped rather than
  # allowed to underflow: a clock skew that made `age` larger than the ceiling
  # would otherwise wrap and send the newest pull request to the front.
  local inverted=$((99999999 - age))
  [ "$inverted" -ge 0 ] || inverted=0

  printf '%d:%03d:%08d\n' "$class" "$priority" "$inverted"
}

# ---------------------------------------------------------------------------
# lane_base_fix_verdict — on a RED base, may this candidate merge anyway? (#1443)
#
#   lane_base_fix_verdict <verdict> <behind> <fixed> <failing>
#
# A base whose base-health checks are FAILING halts the lane, because the next
# merge would bury the commit that broke it. Halting EVERYTHING also blocks the
# one pull request that would clear it: on DataRetrival, 2026-09-30, the hotfix
# was green on every required check and the lane refused it on every pass for
# two hours, until a human merged it by hand.
#
# So exactly one kind of pull request passes a red base, and only when all of
# these hold:
#
#   a. <verdict> is `merge` — every required check is green on the head. The
#      verdict comes from `lane_verdict`, so this is the same test as any merge.
#   b. <behind> is 0 — the head CONTAINS the red tip. Its green was earned
#      against the break, not against an older base that never had it.
#   c. <fixed> of <failing> — every check failing on the base PASSED on this
#      head (`success`; a skip is not a demonstration). A pull request that
#      merely does not touch the break is still green there, and landing it
#      would be the burial the halt exists to prevent.
#
# `update` and `drop` are held exactly as the halt held them before: they are
# actions too, and nothing but a demonstrated fix acts on a red base. Every
# other verdict (`skip`, `wait`) acts on nothing already, and passes through
# unchanged so the queue keeps its more specific reason.
#
# Unparseable numbers fail CLOSED: an unread comparison is not "up to date",
# and an unread check is not "passed".
# ---------------------------------------------------------------------------
lane_base_fix_verdict() {
  local verdict="${1:-}" behind="${2:-}" fixed="${3:-}" failing="${4:-}"

  case "${verdict%%:*}" in
    merge) ;;
    update | drop)
      echo "wait:base-red holds ${verdict%% *}"
      return 0
      ;;
    *)
      echo "$verdict"
      return 0
      ;;
  esac

  if ! [[ "$behind" =~ ^[0-9]+$ ]] || [ "$behind" -gt 0 ]; then
    echo "wait:base-red behind=${behind:-unknown} — does not contain the red tip"
    return 0
  fi

  if ! [[ "$fixed" =~ ^[0-9]+$ ]] || ! [[ "$failing" =~ ^[0-9]+$ ]] \
    || [ "$failing" -eq 0 ] || [ "$fixed" -lt "$failing" ]; then
    echo "wait:base-red fixes=${fixed:-?}/${failing:-?} — does not pass what is failing on the base"
    return 0
  fi

  echo "merge:base-fix fixes=$fixed/$failing"
}

# ---------------------------------------------------------------------------
# lane_base_fix_count — how many of the base's failing checks a head has fixed.
#
#   lane_base_fix_count <head-states> <failing> <base-required-failing> <required>
#
# <head-states> is the `<bucket> <name>` file `check_counts` writes for the
# head. The other three are newline-separated name lists: the base-health
# checks failing on the red tip, the REQUIRED checks failing on that same tip,
# and the required list itself. Prints the count `lane_base_fix_verdict` takes
# as <fixed>.
#
# A failing check counts when it is `success` on the head. A skip never counts:
# it may have skipped precisely because the head did not touch what it covers,
# and admitting that merges onto a red base on no evidence (#1443).
#
# A PUSH-ONLY BASE-HEALTH CHECK IS SHOWN FIXED BY THE REQUIRED CHECKS (#1482).
# `base-health-checks` may name a check that runs on a push to the base and
# never on a pull request — IntegrateIT's `main-health`. No head can ever report
# it, so counting only its own `success` refused every repair forever: lane run
# 37278255198, `#23682 wait:base-red fixes=0/1` with `ci`, `build`,
# `typecheck + lint` and `generic-binary` all green at behind=0, and the whole
# repository frozen behind it. Such a check — not a required one, and with NO
# check-run of that name on the head (`absent`) — counts as fixed when every
# required check failing on the base tip is `success` on the head. Those do run
# on pull requests, and they are what turned the summary red.
#
# Fail closed: with no required check failing on the base (the summary is red
# for some other reason), or none readable, there is nothing to stand in for it
# and it does not count. A head that merely has not reported it yet is
# `pending`, not `absent`, and does not count either.
# ---------------------------------------------------------------------------
lane_base_fix_count() {
  local states="${1:-}" failing="${2:-}" req_failing="${3:-}" required="${4:-}"
  local bucket name proxy='' passed=0
  local -A seen=() req=()
  if [ -n "$states" ] && [ -r "$states" ]; then
    while read -r bucket name; do
      [ -n "$name" ] && seen["$name"]="$bucket"
    done <"$states"
  fi
  while IFS= read -r name; do
    [ -n "$name" ] && req["$name"]=1
  done <<<"$required"
  # `yes` only when at least one required check failed on the base AND every
  # one of them passed on this head; a single miss, or an empty list, is no.
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ "${seen[$name]:-}" = "success" ]; then
      [ -n "$proxy" ] || proxy=yes
    else
      proxy=no
    fi
  done <<<"$req_failing"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ "${seen[$name]:-}" = "success" ] && passed=$((passed + 1)) && continue
    if [ "${seen[$name]:-}" = "absent" ] && [ -z "${req[$name]+x}" ] && [ "$proxy" = "yes" ]; then
      passed=$((passed + 1))
    fi
  done <<<"$failing"
  echo "$passed"
}

# ---------------------------------------------------------------------------
# lane_base_dispatch_verdict — should the lane RUN a push-only base-health
# check on this candidate, so the candidate can show the fix? (#1830, #1761)
#
#   lane_base_dispatch_verdict <verdict> <behind> <bucket> <spent> \
#                              <same-repo> <workflow-id> <run>
#
# THE DEADLOCK THIS ENDS. The stand-in above needs a REQUIRED check failing on
# the red tip. On IntegrateIT the required checks never run on a push to main,
# so that list is empty whenever `main-health` alone is red, and every fix read
# `wait:base-red fixes=0/1` until a person merged it by hand: 2026-12-01 (seven
# hours), 2026-12-11 and 2026-12-13. Nothing the head reports can ever count,
# because the check that is red never runs on a pull request.
#
# So the lane runs it there. The driver dispatches the workflow that produced
# the failing check-run on the BASE, on the candidate's head branch; its
# check-run lands on the head sha, and a later pass counts it with the ordinary
# rule — `success` on the head, nothing else. No new counting rule: a red
# result keeps the candidate out exactly as a red required check would.
#
# <verdict> is the candidate's verdict BEFORE `lane_base_fix_verdict`, <behind>
# its distance from the red tip, <bucket> the head's state for the push-only
# check (`absent` = no check-run of that name), <spent> non-empty when this
# pass already dispatched (or found one in flight) for another candidate,
# <same-repo> `yes` / `no` / empty-for-unread, <workflow-id> the workflow that
# produced the base's failing check-run (empty when not found), and <run> the
# status of that workflow's newest run on the head sha (`none` when there is
# none, empty when unread).
#
# Prints one of:
#   none                not a fix candidate in any other respect; say nothing
#   dispatch            run the workflow on the head
#   wait:running        a run of it is already in flight on this head
#   wait:ran            it ran on this head and still reported no such check
#   wait:spent          another candidate took this pass's one dispatch
#   refuse:fork         a fork's head: never dispatched, repair by hand
#   refuse:no-workflow  the base's check-run names no workflow the lane can run
#   refuse:unread       a read it needed failed
#
# Ordered cheapest-first, and every gate fails CLOSED: anything unread is a
# refusal, never a dispatch. ONE dispatch a pass — the pool is shared, and the
# lane merges one fix a pass on a red base anyway. A fork head is never run:
# that would execute a stranger's code with this repository's secrets.
# ---------------------------------------------------------------------------
lane_base_dispatch_verdict() {
  local verdict="${1:-}" behind="${2:-}" bucket="${3:-}" spent="${4:-}"
  local same="${5:-}" wf="${6:-}" run="${7:-}"

  [ "${verdict%%:*}" = "merge" ] || { echo none; return 0; }
  [ "$behind" = "0" ] || { echo none; return 0; }
  case "$bucket" in
    pending) echo wait:running; return 0 ;;
    absent) ;;
    *) echo none; return 0 ;;
  esac
  [ -z "$spent" ] || { echo wait:spent; return 0; }
  case "$same" in
    yes) ;;
    no) echo refuse:fork; return 0 ;;
    *) echo refuse:unread; return 0 ;;
  esac
  [[ "$wf" =~ ^[0-9]+$ ]] || { echo refuse:no-workflow; return 0; }
  case "$run" in
    none) echo dispatch ;;
    completed) echo wait:ran ;;
    '') echo refuse:unread ;;
    *) echo wait:running ;;
  esac
}

# ---------------------------------------------------------------------------
# lane_full_verdict — the full tier at merge time (`full-check`, #1839).
#
#   lane_full_verdict <verdict> <bucket> <same-repo> <run> <dispatched> \
#                     <age> <budget>
#
# WHY. A repository that runs its whole suite on every push pays for it on red
# pushes and on pushes that are replaced minutes later (IntegrateIT, 2026-12:
# ~90 runner-minutes a push, p50 21 min feedback). With `full-check` set, a
# pull request's own pushes run only the quick tier, and the lane runs the full
# tier ONCE, when every other required check is already green on the head —
# see docs/ci-full-suite-at-merge.md and docs/merge-lane.md, "The full tier at
# merge time".
#
# <verdict>     what `lane_verdict` said with the OTHER required checks. Only a
#               `merge` is ever turned into anything: a red, pending, behind or
#               draft head is not ready for its full run, and dispatching one
#               on a head that must update first is a run thrown away.
# <bucket>      the `full-check` state on the head: success | skipped |
#               pending | failed | absent, or empty when unread.
# <same-repo>   yes | no | empty-for-unread — is the head branch this
#               repository's own? A fork is never dispatched: that would run a
#               stranger's code with this repository's secrets.
# <run>         the status of the newest run of `full-workflow` on the head sha
#               (`none` when there is none, empty when unread). A run that is
#               queued before its job has posted a check-run is NOT absent.
# <dispatched>  non-empty when this run of the lane already dispatched for this
#               exact head sha. Never twice for one sha.
# <age> <budget> the in-flight clock and budget, as `lane_verdict` takes them.
#               The clock is the newest movement of ANY check on the head, so a
#               full run whose shards are starting and finishing is never
#               silent; only a full run nothing has moved on for the budget is
#               released, exactly as a stuck required check would be.
#
# Invariants A and B hold for `full-check` as for every required check: only
# `success` (or the `skipped` every required check is allowed) passes, and a
# missing one is never a pass — it is a dispatch, or a wait.
#
# Prints one of:
#   <verdict>                  unchanged: not a merge, or the full check is green
#   dispatch:full              dispatch `full-workflow` on the head
#   wait:full                  its run is queued or in progress on this head
#   wait:full-unread           a read it needed failed; asked again next pass
#   skip:full-red              it failed on this head; the next push starts over
#   skip:full-fork             a fork's head: never dispatched
#   skip:full-no-check         a run completed on this head and posted no
#                              `full-check`: a renamed job, not dispatched again
#   drop:budget-exceeded ...   its run has been silent past the budget
#
# Cheapest-first, and every gate fails CLOSED: anything unread is a wait, never
# a dispatch and never a merge.
# ---------------------------------------------------------------------------
lane_full_verdict() {
  local verdict="${1:-}" bucket="${2:-}" same="${3:-}" run="${4:-}"
  local dispatched="${5:-}" age="${6:-}" budget="${7:-}"

  [ "${verdict%%:*}" = "merge" ] || { echo "$verdict"; return 0; }

  case "$bucket" in
    success | skipped)
      echo "$verdict"
      return 0
      ;;
    failed)
      echo "skip:full-red"
      return 0
      ;;
    pending)
      if [[ "$age" =~ ^[0-9]+$ ]] && [[ "$budget" =~ ^[0-9]+$ ]] && [ "$age" -gt "$budget" ]; then
        echo "drop:budget-exceeded age=$age budget=$budget full=pending"
      else
        echo "wait:full"
      fi
      return 0
      ;;
    absent) ;;
    *)
      echo "wait:full-unread"
      return 0
      ;;
  esac

  if [ -n "$dispatched" ]; then
    echo "wait:full dispatched=this-run"
    return 0
  fi
  case "$same" in
    yes) ;;
    no)
      echo "skip:full-fork"
      return 0
      ;;
    *)
      echo "wait:full-unread"
      return 0
      ;;
  esac
  case "$run" in
    none) echo "dispatch:full" ;;
    completed) echo "skip:full-no-check" ;;
    '') echo "wait:full-unread" ;;
    *) echo "wait:full" ;;
  esac
}

# ---------------------------------------------------------------------------
# lane_full_dispatch_refused — what a REFUSED `full-workflow` dispatch means.
#
#   lane_full_dispatch_refused <error-text>
#
# `workflow_dispatch` reads the workflow file AT THE DISPATCHED REF. Measured
# on IntegrateIT, 2026-12-14: `pr-full.yml` landed on main (951f6d44), and a
# dispatch on any pull request branch cut before that answered `HTTP 422:
# Workflow does not have 'workflow_dispatch' trigger` — a 404 when the file is
# absent from the branch altogether. Every pull request older than the
# consumer's adoption hits it, and no amount of waiting changes it.
#
# So a 422 or a 404 is `update:behind(full-workflow-missing)`: the lane updates
# the branch from the base (the ordinary update path), its quick CI re-runs on
# a head that has the workflow, and the next pass dispatches there. It is not a
# dispatched run and it does not fail the pass. Anything else — a 403 from a
# caller without `actions: write`, a 5xx — is `wait:full-unread`, asked again.
# ---------------------------------------------------------------------------
lane_full_dispatch_refused() {
  local err="${1:-}"
  case "$err" in
    *'HTTP 422'* | *'HTTP 404'* | *"does not have 'workflow_dispatch' trigger"* | *'Not Found'*)
      echo "update:behind(full-workflow-missing)"
      ;;
    *) echo "wait:full-unread dispatch refused" ;;
  esac
}

# ---------------------------------------------------------------------------
# THE FULL TIER'S MINIMUM BASE (`full-min-base`, #1838).
#
# `workflow_dispatch` runs `full-workflow` AS DEFINED AT THE DISPATCHED REF:
# the pull request's branch, never the base. So a fix to the caller's full tier
# on the base reaches no open pull request until that branch takes the base in.
# Measured on IntegrateIT, 2026-12-14: in the full tier's first armed hour,
# `full-check` failed on every branch cut before a clone fix that was already
# on main (IntegrateIT #41959).
#
# `full-min-base` names the base-branch commit such a fix landed in. A head
# that does not contain it is updated from the base before its full run is
# dispatched or it joins a batch — the ordinary update, as for a branch that
# predates the workflow file (`update:behind(full-workflow-missing)`). Empty,
# the default, makes no read and changes nothing.
#
# lane_full_min_base_sha <input> — the input lower-cased when it is a commit
#   sha (7 to 40 hex digits), empty when unset, `invalid` otherwise. An invalid
#   one is a configuration error the caller logs and then IGNORES: a typo must
#   never hold the queue.
# ---------------------------------------------------------------------------
lane_full_min_base_sha() {
  local v="${1:-}"
  v="${v//[[:space:]]/}"
  v="${v,,}"
  if [ -z "$v" ]; then
    echo ''
  elif [[ "$v" =~ ^[0-9a-f]{7,40}$ ]]; then
    echo "$v"
  else
    echo invalid
  fi
}

# lane_full_min_base_on_base <status> — is the minimum base ON the base branch?
#   <status> is `.status` of `compare/{base}...{min-base}`, `missing` when that
#   compare answered 404 or 422 (no such commit), empty when it was unread.
#   identical | behind          -> yes  (the base tip, or an ancestor of it)
#   ahead | diverged | missing  -> no   (a configuration error: ignored)
#   anything else               -> ''   (unread: asked again)
lane_full_min_base_on_base() {
  case "${1:-}" in
    identical | behind) echo yes ;;
    ahead | diverged | missing) echo no ;;
    *) echo '' ;;
  esac
}

# lane_full_min_base_verdict <status> — does the head contain the minimum base?
#   <status> is `.status` of `compare/{min-base}...{head}`, empty when unread.
#   ahead | identical -> ''  (it does: the dispatch goes ahead)
#   behind | diverged -> update:behind(full-min-base)
#   anything else     -> wait:full-unread full-min-base unread
lane_full_min_base_verdict() {
  case "${1:-}" in
    ahead | identical) echo '' ;;
    behind | diverged) echo "update:behind(full-min-base)" ;;
    *) echo "wait:full-unread full-min-base unread" ;;
  esac
}

# ---------------------------------------------------------------------------
# THE FULL TIER, BATCHED (`full-batch-max`, #1840). Phase 2 of
# docs/ci-full-suite-at-merge.md: instead of one full run per ready pull
# request, the lane merges up to `full-batch-max` of them onto the base tip as
# a `lane/batch-*` branch and runs the full tier ONCE on that combined result.
# Green: each member gets `full-check` and merges in order. Red: the batch is
# split in half until the pull request that breaks it is alone.
#
# The lane keeps no state. A batch is its branch, and the branch's tip commit
# carries the manifest these functions read back (`lane_batch_manifest`).
# ---------------------------------------------------------------------------

# How deep a batch may split before its members are run alone (#1840).
#
# A batch of N halves to single pull requests in ceil(log2 N) splits, and that
# is the only way a ONE-culprit batch is ever split. Two red halves of the same
# batch mean the cause is not one member — a red base, a flaky shard, two bad
# pull requests — and splitting further would spend up to 2N-1 full runs
# answering a question bisection cannot answer. So after the second split
# (attempt 3) a red batch is not split again: each member falls back to the
# per-PR full run of Phase 1, judged on its own head, where a red base or a
# flake is charged to nobody's combination. Total full runs for one original
# batch of N are therefore at most 1 + 2 + 4 + N.
LANE_FULL_BATCH_SPLIT_DEPTH=3

# lane_full_batch_max <raw> — the input as a count: a non-negative integer, at
# most 16 (a batch that large reds on almost anything and bisects at length);
# anything else is 0, which is Phase 1 byte for byte.
lane_full_batch_max() {
  local raw="${1:-}"
  raw="${raw//[[:space:]]/}"
  if [[ "$raw" =~ ^[0-9]+$ ]]; then
    raw=$((10#$raw))
    [ "$raw" -le 16 ] || raw=16
    echo "$raw"
  else
    echo 0
  fi
}

# lane_batch_manifest_line <base-sha> <attempt> <root> <members>
# The one line the lane writes into every merge commit it makes on a batch
# branch. `members` is `<pr>:<head-sha>,...` in merge order.
lane_batch_manifest_line() {
  printf 'merge-lane-batch: base=%s attempt=%s root=%s members=%s\n' "$1" "$2" "$3" "$4"
}

# lane_batch_manifest <commit-message> — prints `base attempt root members`
# from the LAST manifest line in the message, or nothing (and 1) when there is
# none or it does not parse. Every field is validated: a sha is 40 hex, a
# member is `<digits>:<40 hex>`, and a manifest with no member is no manifest.
lane_batch_manifest() {
  local msg="${1:-}" line='' l base attempt root members m
  while IFS= read -r l; do
    l="${l%$'\r'}"
    [[ "$l" == 'merge-lane-batch: '* ]] && line="$l"
  done <<<"$msg"
  [ -n "$line" ] || return 1
  [[ "$line" =~ ^merge-lane-batch:\ base=([0-9a-f]{40})\ attempt=([0-9]+)\ root=([A-Za-z0-9_-]+)\ members=([0-9a-f:,]+)$ ]] || return 1
  base="${BASH_REMATCH[1]}" attempt="${BASH_REMATCH[2]}" root="${BASH_REMATCH[3]}" members="${BASH_REMATCH[4]}"
  [[ "$members" =~ ^[0-9]+:[0-9a-f]{40}(,[0-9]+:[0-9a-f]{40})*$ ]] || return 1
  for m in ${members//,/ }; do [ "${m%%:*}" -gt 0 ] 2>/dev/null || return 1; done
  echo "$base $attempt $root $members"
}

# lane_batch_branch_name <name> — 0 only for a name the lane makes:
# `lane/batch-<run>-<attempt>-<seq>`, all three numbers. Anything else listed
# under the prefix is never read as a batch and never deleted (F6).
lane_batch_branch_name() {
  [[ "${1:-}" =~ ^lane/batch-[0-9]+-[0-9]+-[0-9]+$ ]]
}

# lane_batch_provenance <tip-author> <app-login> <status> <run-actor>
#                       <dispatch-actor> <workflow-blob-at-tip> <at-base>
#
# Is this batch the lane's own? (#1840, security review F1/F5.) Measured
# 2026-12-14: a merges-API commit the merge App makes is authored by
# `<app-slug>[bot]` (committer web-flow, verified); a dispatch made with a lane
# job's own token has `triggering_actor` github-actions[bot]. So:
#   - the tip's author is the merge App (an empty <app-login> trusts nothing);
#   - a run that exists was triggered by <dispatch-actor> (a human re-run is a
#     different actor, and is rebuilt rather than believed);
#   - a COMPLETED run's full workflow at the tip is byte-identical (same blob)
#     to the one at the base, read: a batch whose members changed what
#     `full-check` runs can neither vouch nor charge a red.
# Prints `ok` or `refuse:<why>`. Fails closed: anything unread refuses.
lane_batch_provenance() {
  local author="${1:-}" app="${2:-}" status="${3:-}" actor="${4:-}" want="${5:-}" wf_tip="${6:-}" wf_base="${7:-}"
  if [ -z "$app" ] || [ "$author" != "$app" ]; then
    echo "refuse:its tip is authored by '${author:-unread}', not the merge App '${app:-unknown}'"
    return 0
  fi
  case "$status" in
    none | none-stale) ;;
    *)
      if [ -z "$want" ] || [ "$actor" != "$want" ]; then
        echo "refuse:its run was triggered by '${actor:-unread}', not the lane's '$want'"
        return 0
      fi
      ;;
  esac
  if [ "$status" = completed ]; then
    if [ -z "$wf_tip" ] || [ -z "$wf_base" ] || [ "$wf_tip" = - ] || [ "$wf_tip" != "$wf_base" ]; then
      echo "refuse:the full workflow at its tip (${wf_tip:-unread}) is not the one at its base (${wf_base:-unread})"
      return 0
    fi
  fi
  echo ok
}

# lane_batch_select <max> <candidate>... — which ready pull requests form the
# next batch: up to <max>, OLDEST FIRST (lowest number), each `<pr>:<sha>:<ref>`.
# Prints one per line. Fewer than two is not a batch — a lone pull request runs
# the per-PR full run, which needs no branch — and prints nothing.
lane_batch_select() {
  local max="${1:-0}"
  shift || true
  [[ "$max" =~ ^[0-9]+$ ]] && [ "$max" -ge 2 ] && [ "$#" -ge 2 ] || return 0
  printf '%s\n' "$@" | LC_ALL=C sort -t: -k1,1n | head -n "$max"
}

# lane_batch_split <members> — the two halves of a member list, one per line,
# the first half the larger when the count is odd. One member prints itself.
lane_batch_split() {
  local -a m=()
  IFS=, read -r -a m <<<"${1:-}"
  local n="${#m[@]}" half
  [ "$n" -gt 0 ] || return 0
  if [ "$n" -eq 1 ]; then echo "${m[0]}"; return 0; fi
  half=$(((n + 1) / 2))
  (IFS=,; echo "${m[*]:0:half}")
  (IFS=,; echo "${m[*]:half}")
}

# lane_batch_chain <base-sha> <tip-sha> <member>... — how far a GREEN batch has
# already landed, and whether anything else did.
#
# Each <member> is `<pr>:<head>:<merged>:<merge-sha>:<parent-sha>`, in batch
# order, from a fresh read of the pull request (`merged` true|false, the merge
# commit and its first parent; `-` when not merged). The base may have moved
# since the batch was built ONLY by the batch's own merges, in order: the first
# landed member's merge commit sits on <base-sha>, the next on that, and the tip
# is the last of them. Anything else on the base means the combined result the
# full run tested is no longer what merging the rest would produce.
#
# Prints `ok:<k>` — the first k members have landed, the tip is the last of
# them (k=0: the tip is still <base-sha>) — or `moved:<why>`.
lane_batch_chain() {
  local base="${1:-}" tip="${2:-}" expect member pr head merged msha parent k=0 gap=''
  shift 2 || true
  [[ "$base" =~ ^[0-9a-f]{40}$ ]] && [[ "$tip" =~ ^[0-9a-f]{40}$ ]] || { echo "moved:unread"; return 0; }
  expect="$base"
  for member in "$@"; do
    IFS=: read -r pr head merged msha parent <<<"$member"
    if [ "$merged" = true ]; then
      [ -z "$gap" ] || { echo "moved:#$pr merged after an unmerged member"; return 0; }
      [ "$parent" = "$expect" ] || { echo "moved:#$pr landed on ${parent:0:8}, not ${expect:0:8}"; return 0; }
      expect="$msha"
      k=$((k + 1))
    elif [ "$merged" = false ]; then
      gap=1
    else
      echo "moved:unread #$pr"
      return 0
    fi
  done
  if [ "$tip" = "$expect" ]; then echo "ok:$k"; else echo "moved:the base is at ${tip:0:8}, not ${expect:0:8}"; fi
}

# lane_batch_verdict <status> <conclusion> <attempt> <members> <chain> <heads>
#
# What to do with one batch this pass. <status>/<conclusion> are its run's
# (`none` status: no run found yet; `none-stale`: none, and the branch is older
# than the dispatch grace). <chain> is `lane_batch_chain`'s answer (asked only
# of a green batch, so anything for the rest). <heads> is `ok` when every
# member NOT YET MERGED is still open on the head the batch merged, else
# `moved:<pr>`.
#
# Prints one of:
#   wait               queued, in progress, or dispatched moments ago
#   vouch:<k>          green, base moved by nothing but its own first k members,
#                      every remaining head unchanged: vouch and merge the rest
#   rebuild:<why>      green but stale, or cancelled/timed out, or orphaned:
#                      delete the branch; its members are candidates again
#   split              red with more than one member: test each half
#   red                red with one member: that pull request is `skip:full-red`
#   alone              red past LANE_FULL_BATCH_SPLIT_DEPTH: each member runs
#                      the per-PR full run on its own head
lane_batch_verdict() {
  local status="${1:-}" conclusion="${2:-}" attempt="${3:-}" members="${4:-}" chain="${5:-}" heads="${6:-}"
  case "$status" in
    none-stale)
      echo "rebuild:no run was started for it"
      return 0
      ;;
    completed) ;;
    *)
      echo wait
      return 0
      ;;
  esac
  case "$conclusion" in
    success)
      case "$chain" in
        ok:*) ;;
        *)
          echo "rebuild:${chain#moved:}"
          return 0
          ;;
      esac
      if [ "$heads" != ok ]; then
        echo "rebuild:head ${heads#moved:} moved"
        return 0
      fi
      echo "vouch:${chain#ok:}"
      ;;
    failure)
      if [[ "$members" != *,* ]]; then
        echo red
      elif [[ "$attempt" =~ ^[0-9]+$ ]] && [ "$attempt" -lt "$LANE_FULL_BATCH_SPLIT_DEPTH" ]; then
        echo split
      else
        echo alone
      fi
      ;;
    *) echo "rebuild:its run ended ${conclusion:-without a conclusion}" ;;
  esac
}

# ---------------------------------------------------------------------------
# lane_batch_size — how many of one pass's ranking the lane may act on.
#
#   lane_batch_size <strict> <max_actions> <acted> <base_red>
#
# One, normally: a merge moves the base, and on a strict base that invalidates
# every `behind_by` the pass computed. On a NON-strict base a merge cannot make
# another pull request's checks less green, so the pass may drain up to the
# run's remaining `max_actions` — see the batch in `merge-lane.sh`.
#
# A RED base is one, always (#1443). The pass merges the base fix and stops, and
# the next pass re-reads the base's health before anything else lands. Two
# "fixes" in one batch is two merges onto a base nothing has re-read.
# ---------------------------------------------------------------------------
lane_batch_size() {
  local strict="${1:-1}" max="${2:-1}" acted="${3:-0}" red="${4:-}"
  if [ -n "$red" ]; then
    echo 1
    return 0
  fi
  if [ "$strict" = "0" ] && [[ "$max" =~ ^[0-9]+$ ]] && [[ "$acted" =~ ^[0-9]+$ ]] \
    && [ "$max" -gt "$acted" ]; then
    echo $((max - acted))
    return 0
  fi
  echo 1
}

# ---------------------------------------------------------------------------
# lane_tested_tip_verdict — may this merge land on a tip whose base-health
# check has not answered yet, because the full tier already tested its result?
#
#   lane_tested_tip_verdict <full-check> <tip-verdict> <behind-by> \
#                           <full-conclusion> <full-app>
#
# Prints `tested`, or `untested:<why>`.
#
# WHY THE HEALTH ANSWER ADDS NOTHING HERE. The base-health wait exists so that
# pull requests that never saw each other are not piled onto a tip nothing has
# vouched for. A per-PR `full-check` run (`full-workflow`, dispatched on the
# head branch) checks out the HEAD itself — read on IntegrateIT's pr-full:
# `workflow_dispatch` on the branch, `actions/checkout` with no `ref:`, so the
# tested tree is the head's own. When that head already CONTAINS the current
# tip (`compare/<tip>...<head>` behind_by 0), the squash merge onto the tip is
# exactly the head's tree: the full tier ran on the very tree the merge makes.
#
# <full-check> is the caller's `full-check` (empty: no full tier, never tested).
# <tip-verdict> is the tip's base-health verdict: `broken` — a RED answer —
# always stops, whatever was tested. <behind-by> is the compare's answer (empty
# or non-numeric: unread). <full-conclusion>/<full-app> are the latest
# `full-check` check-run on the head: it must be `success` and posted by
# `github-actions` — a run of the workflow. A check the merge App posted is a
# BATCH's vouch (`lane_full_batch_check`): it tested the combined result of
# several heads on another base, not this head's tree, so it proves nothing
# here. Fails closed on every empty field.
# ---------------------------------------------------------------------------
lane_tested_tip_verdict() {
  local full="${1:-}" tipv="${2:-}" behind="${3:-}" concl="${4:-}" app="${5:-}"
  if [ -z "$full" ]; then
    echo "untested:no full tier is configured"
    return 0
  fi
  if [ "$tipv" = broken ]; then
    echo "untested:the tip answered red"
    return 0
  fi
  if ! [[ "$behind" =~ ^[0-9]+$ ]]; then
    echo "untested:whether the head contains the tip could not be read"
    return 0
  fi
  if [ "$behind" != 0 ]; then
    echo "untested:the head is $behind commit(s) behind the tip, so the merge makes a tree the full tier never ran on"
    return 0
  fi
  if [ "$concl" != success ]; then
    echo "untested:'$full' on the head is '${concl:-unread}', not success"
    return 0
  fi
  if [ "$app" != github-actions ]; then
    echo "untested:'$full' on the head was posted by '${app:-unread}', not by a run of the full workflow (a batch's vouch tested another tree)"
    return 0
  fi
  echo tested
}

# ---------------------------------------------------------------------------
# lane_premerge_verdict — may the merge call go out, on a read made just now?
#
#   lane_premerge_verdict <require_label> <waived_sha> <verified_sha> \
#                         <state> <draft> <head_sha> <labels> <same_repo>
#
# Prints `ok`, or `skip:<why>`. The first three are what the lane decided on;
# the last five are a FRESH read of the pull request taken immediately before
# the merge call (#1514).
#
# WHY THE WALK'S READ IS NOT ENOUGH. The walk reads every candidate first and
# the batch acts afterwards, up to `max-actions` merges per pass, so the read a
# merge rests on can be the whole walk old — minutes on a large repository. A
# label removed or a draft flipped inside that window used to be merged anyway,
# because nothing re-asked. `sha=` on the merge call closes the head half of
# that race and GitHub refuses a draft itself; the LABEL is the lane's own
# rule, so only the lane can re-check it. All of them are checked here so the
# skip is logged in the lane's words rather than as an unexplained refusal.
#
# The label rule applies ONLY under a label gate. `require_label` empty — the
# fleet default — means the lane never required a label, so removing one is not
# a hold and never was; draft is. `waived_sha` is the head a pin-bump waiver was
# granted for, and it waives the label for that head only.
#
# `same_repo` is `true` when the head branch lives in this repository. A fork's
# pull request is skipped, labelled or not: a person merges it by hand.
#
# FAILS CLOSED. An empty or unexpected field is a read the lane does not
# understand, and the answer to that is "do not merge this pass", never a guess.
# ---------------------------------------------------------------------------
lane_premerge_verdict() {
  local require="${1:-}" waived="${2:-}" verified="${3:-}"
  local state="${4:-}" draft="${5:-}" head="${6:-}" labels="${7:-}" same_repo="${8:-}"
  if [ -z "$verified" ] || [ -z "$head" ] || [ -z "$state" ]; then
    echo "skip:fresh-read-unreadable"
    return 0
  fi
  if [ "$state" != "open" ]; then
    echo "skip:not-open($state)"
    return 0
  fi
  case "$draft" in
    false) ;;
    true)
      echo "skip:draft"
      return 0
      ;;
    *)
      echo "skip:fresh-read-unreadable"
      return 0
      ;;
  esac
  case "$same_repo" in
    true) ;;
    false)
      echo "skip:fork"
      return 0
      ;;
    *)
      echo "skip:fresh-read-unreadable"
      return 0
      ;;
  esac
  if [ "$head" != "$verified" ]; then
    echo "skip:head-moved(${verified:0:8}->${head:0:8})"
    return 0
  fi
  if [ -n "$require" ] && [[ ",$labels," != *",$require,"* ]] && [ "$waived" != "$verified" ]; then
    echo "skip:label-removed($require)"
    return 0
  fi
  echo ok
}

# ---------------------------------------------------------------------------
# lane_landed_commit — is this pull request already on the base branch?
#
#   (lines "<sha> <subject>" on stdin) | lane_landed_commit <num>
#
# Prints the sha of the first commit whose subject is GitHub's merge of #num —
# a squash title ending in "(#num)", or "Merge pull request #num from ..." —
# and returns 0. Prints nothing and returns 1 when none is.
#
# WHY. Measured on entity-platform on 2026-11-04: the merge call for #10235
# got a 502 but the squash commit landed, and GitHub kept the pull request
# OPEN for ten more minutes. Every pass ranked it first again; the retries got
# 405 "Merge already in progress" or another 502, each refusal ended the batch,
# and seven runs in a row ended "0 action(s)" with fifteen green pull requests
# waiting. Two retries that did go through added EMPTY squash commits to main.
# A merge the base already holds is never retried: the caller skips it.
#
# A false match only HOLDS a pull request (it is skipped, never merged), so
# matching on the subject alone fails safe.
# ---------------------------------------------------------------------------
lane_landed_commit() {
  # Reads to the end even after a match: the caller pipes `gh` into this, and
  # under `pipefail` a reader that leaves early can fail the pipeline (SIGPIPE).
  local num="${1:-}" sha subject found=""
  while IFS=' ' read -r sha subject; do
    [ -z "$found" ] && [ -n "$sha" ] && [[ "$num" =~ ^[0-9]+$ ]] || continue
    subject="${subject%$'\r'}"
    if [[ "$subject" == *"(#$num)" ]] || [[ "$subject" == "Merge pull request #$num "* ]]; then
      found="$sha"
    fi
  done
  [ -n "$found" ] || return 1
  echo "$found"
}

# ---------------------------------------------------------------------------
# lane_pass_expired — has this pass spent its walking budget?
#
#   lane_pass_expired <started_epoch> <budget_seconds> <now_epoch>
#
# Returns 0 (expired) or 1 (keep going).
#
# WHY A PASS NEEDS A BUDGET OF ITS OWN.
#
# The lane reads the WHOLE open list on every pass and spends roughly five API
# calls on each candidate it does not skip early. That cost tracks the size of
# the repository, not the depth of the queue, and the job it runs in has a
# `timeout-minutes` ceiling. Measured on `IntegrateIT` on 2026-08-25 with ~35
# open pull requests: every single pass ran past fifteen minutes and was killed
# — thirty runs in a row, not one of them reaching the merge call.
#
# A killed job is the worst possible way for this to end, and not because of the
# lost work. **A `timeout-minutes` kill is reported by GitHub as `cancelled`, not
# as `failure`** — the same conclusion an operator pressing the button produces,
# and the same one the `concurrency` group produces when it evicts a pending
# run. So a lane dying of its own weight looks exactly like a lane behaving
# correctly under load, no annotation is written, no summary is published, and
# the queue issue keeps whatever it last said. It is invisible by construction.
#
# The fix is for the lane to run out of time BEFORE the job does, so that it
# ends on its own terms: it stops walking, says how much of the list it read,
# still acts on the best candidate it found, publishes the queue and exits
# green. A truncated pass is not an error — it is a busy repository — but it
# must be a truncated pass that SAYS SO.
#
# A budget of 0 disables the deadline, for a repository that would rather the
# job's own ceiling be the only limit. That is the old behaviour, available on
# purpose, and it is not the default.
#
# Everything is validated rather than trusted: a non-numeric budget is a
# misconfigured input, and the safe reading of one is "no deadline", never "the
# deadline already passed" — an accidental 0-second budget that expired on the
# first candidate would make the lane read nothing and merge nothing, silently,
# which is the failure this function exists to end.
# ---------------------------------------------------------------------------
lane_pass_expired() {
  local started="${1:-}" budget="${2:-}" now="${3:-}"

  [[ "$budget" =~ ^[0-9]+$ ]] || return 1
  [ "$budget" -gt 0 ] || return 1
  [[ "$started" =~ ^[0-9]+$ ]] || return 1
  [[ "$now" =~ ^[0-9]+$ ]] || return 1

  local spent=$((now - started))
  # A clock that went backwards reads as "no time has passed", never as an
  # expiry: the runner's clock stepping is not a reason to stop reading.
  [ "$spent" -ge 0 ] || return 1

  [ "$spent" -ge "$budget" ]
}

# ---------------------------------------------------------------------------
# lane_review_gate — may a green pull request merge before the automated
# reviewers have said anything about the code that is about to land?
#
#   lane_review_gate <expected> <answered> <age> <grace> [unavailable]
#
# expected   how many reviewer identities this repository waits for, from
#            configuration. 0 means the gate is not armed.
# answered   how many of them have published something ABOUT THE HEAD SHA.
#            Includes `unavailable`: reporting that you cannot review is an
#            answer, and it is the one answer that will never change on its own.
# age        seconds since the review could have started — the moment the last
#            required check finished, not the moment the branch was pushed.
#            "" when the caller could not read it.
# grace      seconds to wait before merging unreviewed anyway.
# unavailable how many of `answered` answered by declining — optional, defaults
#            to 0, and it changes no decision. It rides through so the verdict
#            line distinguishes "reviewed" from "nobody could review", which are
#            the same merge and completely different operationally.
# stale      how many EXPECTED reviewers reviewed an earlier commit on this pull
#            request and were never asked about this head — optional, defaults
#            to 0, and it too changes no decision. It is disjoint from
#            `answered`: a review of an older tree says nothing about the new
#            one. It rides through because `answered=0` alone cannot tell an
#            operator tell a reviewer that is DOWN apart from one that is
#            healthy and was simply not asked, and the annotation this feeds is
#            documented to mean the first.
#
# WHY THIS EXISTS
#
# Codex reviews cost credits, so this fleet stopped asking for one until CI is
# green: a red pull request is going to be pushed again, and a review of code
# nobody will keep is a review paid for twice. That change moves the review to
# the same instant the lane decides to merge — both are dispatched by the same
# `workflow_run` on CI completion — and a review that arrives after the merge
# is not a review. Hence a gate: green is necessary, no longer sufficient.
#
# AND WHY IT FAILS OPEN, WHICH IS UNLIKE EVERYTHING ELSE IN THIS FILE.
#
# Every other gate here fails CLOSED, because the cost of being wrong is
# merging something unchecked. This one cannot. The reviewers are third parties
# outside the repository, and the operator was explicit about the case that
# decides the direction: Codex runs out of credits and then NOTHING is ever
# published, for any pull request, indefinitely. A gate that failed closed on
# that would stop the fleet merging until somebody noticed and reached for the
# variable — a vendor's billing page silently becoming this repository's merge
# authority.
#
# So the wait is bounded and the expiry is loud. Past `grace` the lane merges
# and says it merged unreviewed, which is a line an operator can find. The
# required checks have not moved: this gate only ever delays a merge that
# invariants A through D have already approved.
#
# An unreadable clock is treated as EXPIRED for the same reason. The failure
# mode of the other reading is a lane that holds every green pull request
# forever over a missing timestamp, and nothing in a hold announces itself the
# way a merge does.
#
# Prints one `review:reason key=value...` line and returns 0. `hold` is the only
# verdict that stops a merge.
#
# Verdicts:
#   review:off              nothing configured; the gate is not armed
#   review:answered         every expected reviewer has answered this sha —
#                           with `unavailable=n` when n of them answered by
#                           reporting they could not review it
#   review:hold             still waiting, inside the grace
#   review:unreviewed       the grace is spent; merge anyway, and say so
# ---------------------------------------------------------------------------
lane_review_gate() {
  local expected="${1:-}" answered="${2:-}" age="${3:-}" grace="${4:-}" unavailable="${5:-0}" stale="${6:-0}"
  local unavail_note='' stale_note=''
  # Same shape and same reason as `unavail_note`: a count, carried into the
  # verdict line, deciding nothing. It is the difference between "no reviewer
  # answered" and "the reviewer answered an earlier commit and was not asked
  # about this one", which are the same merge and completely different things
  # for an operator to go and look at.
  if [[ "$stale" =~ ^[0-9]+$ ]] && [ "$stale" -gt 0 ]; then
    stale_note=" stale=$stale"
  fi
  # Reported only when it is a number and non-zero. A garbled value must not
  # appear in a verdict line that an operator reads as fact. An `if`, not a
  # `&&` chain: this file is sourced into `set -e`, where a chain that ends
  # false is a non-zero command and would abort the pass.
  if [[ "$unavailable" =~ ^[0-9]+$ ]] && [ "$unavailable" -gt 0 ]; then
    unavail_note=" unavailable=$unavailable"
  fi

  # Not armed, or armed with something unreadable. A repository that has not
  # asked for this gate must not have it, and a garbled count is not a request.
  if ! [[ "$expected" =~ ^[0-9]+$ ]] || [ "$expected" -eq 0 ]; then
    echo "review:off"
    return 0
  fi

  # An unreadable answer count is not "nobody answered" — it is the caller
  # having failed to read the API, and holding on that is the deadlock this
  # gate must never produce.
  if ! [[ "$answered" =~ ^[0-9]+$ ]]; then
    echo "review:unreviewed reason=unreadable expected=$expected"
    return 0
  fi

  if [ "$answered" -ge "$expected" ]; then
    echo "review:answered answered=$answered expected=$expected$unavail_note"
    return 0
  fi

  # Fail open, both ways: a clock the caller could not read and a grace that is
  # not a number both mean the lane proceeds rather than stalls.
  if ! [[ "$age" =~ ^[0-9]+$ ]] || ! [[ "$grace" =~ ^[0-9]+$ ]]; then
    echo "review:unreviewed reason=no-clock answered=$answered expected=$expected$unavail_note$stale_note"
    return 0
  fi

  if [ "$age" -ge "$grace" ]; then
    echo "review:unreviewed reason=grace-expired answered=$answered expected=$expected age=$age grace=$grace$unavail_note$stale_note"
    return 0
  fi

  echo "review:hold answered=$answered expected=$expected age=$age grace=$grace$unavail_note$stale_note"
  return 0
}

# ---------------------------------------------------------------------------
# lane_clock_earliest — the sooner of two moments a held pull request clears.
#
#   lane_clock_earliest <current> <candidate>
#
# Prints the smaller of the two epoch values, ignoring either one that is not a
# whole number, and prints nothing when neither is. The pass folds every clock
# it was held by into one value, because the lane only needs to know when the
# FIRST of them clears. The read after that sees all of them again.
# ---------------------------------------------------------------------------
lane_clock_earliest() {
  local current="${1:-}" candidate="${2:-}"
  [[ "$current" =~ ^[0-9]+$ ]] || current=''
  [[ "$candidate" =~ ^[0-9]+$ ]] || candidate=''
  if [ -z "$current" ]; then
    printf '%s\n' "$candidate"
  elif [ -z "$candidate" ] || [ "$current" -le "$candidate" ]; then
    printf '%s\n' "$current"
  else
    printf '%s\n' "$candidate"
  fi
}

# ---------------------------------------------------------------------------
# lane_walk_estimate — what the read after a wait should be budgeted to cost.
#
#   lane_walk_estimate <measured> <last_walk> <floor>
#
# The largest of the three whole numbers, and any one that is not a whole
# number is ignored. `measured` is how long the pass that just ended took. It is
# NOT enough alone: a pass halted by the base-health gate returns before it
# walks anything, so it measures a second or two, and the read after the wait
# will walk the whole open list. `last_walk` is the duration of the last pass in
# this run that did walk the list ("" when none has), and `floor` is the
# smallest estimate ever allowed. Prints the floor when nothing else is
# readable.
# ---------------------------------------------------------------------------
lane_walk_estimate() {
  local best=0 v
  for v in "${1:-}" "${2:-}" "${3:-}"; do
    [[ "$v" =~ ^[0-9]+$ ]] || continue
    [ "$v" -le "$best" ] || best="$v"
  done
  echo "$best"
}

# ---------------------------------------------------------------------------
# lane_clock_wait — should the run wait out a short clock and read again,
# rather than end and leave the pull request for the next event?
#
#   lane_clock_wait <clears_at> <now> <started> <pass_budget> <last_pass> \
#                   <cap> <waits_done> <max_waits>
#
# clears_at    epoch at which the earliest clock-held pull request clears, from
#              `lane_clock_earliest`, or "" when nothing was held by a clock
# now          epoch now
# started      epoch the run started, which is where the pass budget counts from
# pass_budget  `pass-budget-seconds`. 0 means the budget is off.
# last_pass    the seconds the read after the wait is budgeted to cost, from
#              `lane_walk_estimate`. It is never just the pass that ended,
#              because a halted pass walks nothing.
# cap          the longest wait the run will take in-pass
# waits_done   how many waits this run has already taken
# max_waits    how many it may take in all
#
# WHY THIS EXISTS (#1402)
#
# Some holds wait on a CLOCK rather than on an event: the `review-bots` grace
# and the base-health grace. When the reviewer or the health job does answer,
# that answer is an event and it wakes the lane. When it stays silent, which is
# exactly the case both graces were added for, nothing happens at the moment
# the clock runs out. The fifteen-minute pool cron used to hide this. Once it
# was removed (#1380/#1381), a green, clean pull request held by a 60-second
# review grace sat until the daily backstop. Measured on 2026-09-29: a pull
# request logged `wait:review ... age=21 grace=60` and then waited 27 minutes
# for a manual dispatch.
#
# So a SHORT clock is waited out here, inside the run that saw it. The run keeps
# the lane's concurrency group while it waits, so passes stay one at a time, and
# the read after the wait re-reads everything live. A review that landed during
# the wait is seen, and so is a base that moved.
#
# A LONG clock is not waited out. Sleeping on a runner for minutes to learn what
# the daily backstop would learn is the cost #1380 removed. `cap` is where
# short ends.
#
# EVERY LIMIT FAILS TOWARD NOT WAITING. The lane has always ended a run without
# waiting, so declining costs one pull request its wait for the backstop. A wait
# that outlives the job costs the whole run: a job killed by `timeout-minutes`
# reports `cancelled`, with no summary and no queue. That is why the wait, PLUS
# one more full walk as `lane_walk_estimate` sizes it, has to fit inside the
# pass budget. It
# is also why a budget of 0, which bounds nothing, means no waiting.
#
# Prints one line:
#   wait:clock seconds=N              sleep N seconds, then read again
#   nowait:<reason> key=value...      end the run as before
# ---------------------------------------------------------------------------
lane_clock_wait() {
  local clears_at="${1:-}" now="${2:-}" started="${3:-}" budget="${4:-}"
  local last_pass="${5:-}" cap="${6:-}" done_n="${7:-}" max_n="${8:-}"

  if ! [[ "$clears_at" =~ ^[0-9]+$ ]]; then
    echo "nowait:no-clock"
    return 0
  fi
  local n
  for n in "$now" "$started" "$last_pass"; do
    if ! [[ "$n" =~ ^[0-9]+$ ]]; then
      echo "nowait:unreadable now=$now started=$started last-pass=$last_pass"
      return 0
    fi
  done
  if ! [[ "$max_n" =~ ^[0-9]+$ ]] || ! [[ "$done_n" =~ ^[0-9]+$ ]] || [ "$done_n" -ge "$max_n" ]; then
    echo "nowait:waits-spent waits=$done_n max=$max_n"
    return 0
  fi
  if ! [[ "$budget" =~ ^[0-9]+$ ]] || [ "$budget" -eq 0 ]; then
    echo "nowait:no-deadline budget=$budget"
    return 0
  fi
  if ! [[ "$cap" =~ ^[0-9]+$ ]]; then
    echo "nowait:no-cap cap=$cap"
    return 0
  fi

  # One second past the moment it clears. Every clock here counts in whole
  # seconds, and a read that lands in the same second the clock clears must
  # already see it cleared.
  local wait=$((clears_at - now))
  [ "$wait" -ge 0 ] || wait=0
  wait=$((wait + 1))

  if [ "$wait" -gt "$cap" ]; then
    echo "nowait:over-cap seconds=$wait cap=$cap"
    return 0
  fi

  local spent=$((now - started))
  [ "$spent" -ge 0 ] || spent=0
  if [ $((spent + wait + last_pass)) -gt "$budget" ]; then
    echo "nowait:over-budget seconds=$wait spent=$spent walk=$last_pass budget=$budget"
    return 0
  fi

  echo "wait:clock seconds=$wait"
  return 0
}

# ---------------------------------------------------------------------------
# lane_quota_verdict — may a pass spend the merge App's shared quota (#1543)?
#
#   lane_quota_verdict <remaining> <reset> <floor> <now>
#
# `remaining` and `reset` come from the `x-ratelimit-remaining` /
# `x-ratelimit-reset` headers of the lane's newest real API answer, "" when no
# answer has carried them. Never from `GET /rate_limit`, which reported a fresh
# window while the same token's real calls were refused.
#
#   allow:no-floor       the floor is 0 — the guard is off
#   hold:unknown         no answer has said what the window is. Conservative:
#                        a pass is not started on a guess about a shared quota
#   allow:window-reset   the window that answer described has reset since, so
#                        its `remaining` describes a window that is gone
#   hold:below-floor     under the floor
#   allow:above-floor    at or over it
# ---------------------------------------------------------------------------
lane_quota_verdict() {
  local remaining="${1:-}" reset="${2:-}" floor="${3:-}" now="${4:-}"
  if [ "$floor" = 0 ]; then
    echo "allow:no-floor"
    return 0
  fi
  if ! [[ "$remaining" =~ ^[0-9]+$ ]] || ! [[ "$reset" =~ ^[0-9]+$ ]] \
    || ! [[ "$floor" =~ ^[0-9]+$ ]] || ! [[ "$now" =~ ^[0-9]+$ ]]; then
    echo "hold:unknown"
    return 0
  fi
  if [ "$reset" -le "$now" ]; then
    echo "allow:window-reset"
  elif [ "$remaining" -lt "$floor" ]; then
    echo "hold:below-floor"
  else
    echo "allow:above-floor"
  fi
}

# ---------------------------------------------------------------------------
# THE NUMBERED-FILE COLLISION HOLD (`numbered-paths`) — the pure half.
#
# Measured on 2026-11-04: two pull requests each claimed "the next free number"
# for an ADR, both went green on their own, the lane merged both in one pass,
# and the base's own numbering gate went red. The lane then halted every merge
# until a renumber pull request landed — about 45 minutes, and the fifteenth
# such renumber in that repository in a week. A base that does not require
# up-to-date branches cannot see this, because each pull request's checks ran
# against a base that did not yet hold the other one's file.
#
# These functions decide; the driver (`lane_numbered_guard`) reads the facts.
# How a number is read, and deliberately nothing more configurable than this:
# the leading run of digits of the basename, after an optional single `V`/`v`
# (Flyway's `V0123__x.sql`). Leading zeros do not count, so `0012` and `12`
# are the same number. A name with no such digits claims no number.
# ---------------------------------------------------------------------------

# _lane_numbered_parse <path> — sets LANE_NUM (the number, no leading zeros),
# LANE_NUM_RAW (the digits as written) and LANE_NUM_LEAD (the `V`, or empty);
# 1 when the basename claims no number. No subshell: called once per listed
# file, and a migrations directory can list a thousand.
_lane_numbered_parse() {
  local b="${1##*/}"
  [[ "$b" =~ ^([Vv]?)([0-9]+) ]] || return 1
  LANE_NUM_LEAD="${BASH_REMATCH[1]}"
  LANE_NUM_RAW="${BASH_REMATCH[2]}"
  LANE_NUM="${LANE_NUM_RAW#"${LANE_NUM_RAW%%[!0]*}"}"
  LANE_NUM="${LANE_NUM:-0}"
}

# lane_numbered_number <path> — the number a file name claims, or rc 1.
lane_numbered_number() {
  _lane_numbered_parse "$1" || return 1
  printf '%s' "$LANE_NUM"
}

# lane_numbered_prefixes <multi-line input> — one directory a line, trimmed,
# without a leading `./` or `/`, always ending in `/`. Blank lines dropped.
lane_numbered_prefixes() {
  local line
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] || continue
    line="${line#./}"
    line="${line#/}"
    case "$line" in */) ;; *) line="$line/" ;; esac
    printf '%s\n' "$line"
  done <<<"$1"
}

# _lane_numbered_dir <path> — sets LANE_DIR to the path's directory with a
# trailing `/`, or empty for a file at the root. A file counts for a prefix
# only when it sits DIRECTLY in that directory: numbering is per directory.
_lane_numbered_dir() {
  case "$1" in
    */*) LANE_DIR="${1%/*}/" ;;
    *) LANE_DIR='' ;;
  esac
}

# lane_numbered_claims <prefixes> <pr-files> — the numbered files a pull
# request ADDS under a configured directory, one path a line. <pr-files> is
# `status<TAB>path<TAB>previous_path` per file, as the pull-request files API
# reports it; added, renamed-to and copied-to paths are claims, a modification
# or a removal is not.
lane_numbered_claims() {
  local prefixes=$'\n'"$1"$'\n' status path prev
  while IFS=$'\t' read -r status path prev; do
    : "$prev"
    case "$status" in added | renamed | copied) ;; *) continue ;; esac
    _lane_numbered_dir "$path"
    [[ "$prefixes" == *$'\n'"$LANE_DIR"$'\n'* ]] || continue
    _lane_numbered_parse "$path" || continue
    printf '%s\n' "$path"
  done <<<"$2"
}

# lane_numbered_clash <prefixes> <pr-files> <taken>
#
# <taken> is every numbered path the base already holds under the configured
# directories, plus the ones this lane merged earlier in the same pass. Prints
# the FIRST clash as `claim<TAB>holder<TAB>number<TAB>next-free` and returns 0;
# prints nothing and returns 1 when the pull request takes no number already
# taken.
#
#   - The SAME path on the base is not a clash: that is the pull request's own
#     file, already landed, or a re-run of a merge that went through.
#   - A path this pull request removes, or renames away, does not hold its
#     number any more — a pull request that renames `0249-a.md` to `0249-b.md`
#     is not clashing with itself.
#   - next-free is one past the highest number in that directory on the base
#     (and this pass), written as wide as the claim's own digits and with its
#     `V` if it had one; `-` when the number is too long for shell arithmetic
#     (a timestamp-numbered directory, where "next" means nothing anyway).
lane_numbered_clash() {
  local prefixes="$1" files="$2" taken="$3" gone=$'\n' status path prev
  while IFS=$'\t' read -r status path prev; do
    case "$status" in
      removed) gone+="$path"$'\n' ;;
      renamed) [ -z "$prev" ] || gone+="$prev"$'\n' ;;
    esac
  done <<<"$files"

  local claim n raw lead dir t hit max next
  while IFS= read -r claim; do
    [ -n "$claim" ] || continue
    _lane_numbered_parse "$claim" || continue
    n="$LANE_NUM" raw="$LANE_NUM_RAW" lead="$LANE_NUM_LEAD"
    _lane_numbered_dir "$claim"
    dir="$LANE_DIR"
    hit='' max=-1
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      [ "$t" != "$claim" ] || continue
      [[ "$gone" != *$'\n'"$t"$'\n'* ]] || continue
      _lane_numbered_dir "$t"
      [ "$LANE_DIR" = "$dir" ] || continue
      _lane_numbered_parse "$t" || continue
      if [ -z "$hit" ] && [ "$LANE_NUM" = "$n" ]; then hit="$t"; fi
      if [ "${#LANE_NUM}" -le 18 ] && [ "$LANE_NUM" -gt "$max" ]; then max="$LANE_NUM"; fi
    done <<<"$taken"
    [ -n "$hit" ] || continue
    next='-'
    if [ "${#n}" -le 18 ] && [ "$max" -ge "$n" ]; then
      next="$lead$(printf '%0*d' "${#raw}" "$((max + 1))")"
    fi
    printf '%s\t%s\t%s\t%s\n' "$claim" "$hit" "$n" "$next"
    return 0
  done < <(lane_numbered_claims "$prefixes" "$files")
  return 1
}
