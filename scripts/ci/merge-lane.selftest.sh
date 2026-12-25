#!/usr/bin/env bash
# Structural self-test for the merge lane's workflows and API driver.
#
# `merge-lane-decision.selftest.sh` next door holds every DECISION the lane
# makes, on pure functions, with 55 cases. This file covers what that one
# cannot: the wiring. A `workflow_run` workflow is dispatched only from the
# default branch, and the API driver only ever talks to GitHub — so neither can
# be executed by the pull request that changes them, and the first live run of a
# change here is the first CI completion after it merges.
#
# That is a property of the trigger, not a gap in the testing, and it is why
# these assertions are made on the TEXT, with mutations. A property that is
# silently removed has to fail a check that can actually run on a pull request,
# because the alternative is finding out when the lane merges something it
# should not have.
#
# The weighting is by blast radius. This is the only machinery in the repository
# that lands code on the default branch, so the properties asserted hardest are
# the ones whose loss would let it merge something unverified, merge as the
# wrong identity, or merge two things at once.
#
# Every pattern below matches the TEXT of a workflow or a script, in which
# `${{ ... }}` and `$sha` are the literal characters that have to be there.
# Single quotes are the point, not an oversight.
# shellcheck disable=SC2016

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

CALLEE="$ROOT/.github/workflows/merge-lane.yml"
CALLER="$ROOT/.github/workflows/merge-lane-self.yml"
DRIVER="$ROOT/scripts/ci/merge-lane.sh"
DECISION="$ROOT/scripts/ci/merge-lane-decision.sh"
FETCH="$ROOT/scripts/ci/merge-lane-fetch.sh"
CI="$ROOT/.github/workflows/ci.yml"
DOC="$ROOT/docs/merge-lane.md"
RECOVER="$ROOT/scripts/ci/merge-lane-recover.sh"
RELAY="$ROOT/.github/workflows/merge-lane-review-relay.yml"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); }
bad() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$1"
}

for f in "$CALLEE" "$CALLER" "$DRIVER" "$DECISION" "$FETCH" "$CI" "$DOC" "$RELAY"; do
  [ -f "$f" ] || {
    printf 'FAIL: missing %s — every check below would be vacuous\n' "$f"
    exit 1
  }
done

# Code only: full-line comments stripped, so the long rationale above each
# property can never be what satisfies the check for that property. Both
# workflows argue for these properties at length in prose, which is exactly the
# material that would make a naive grep pass over a file that lost them.
code_of() { grep -vE '^[[:space:]]*#' "$1"; }

# Never `… | grep -q` under `set -o pipefail`: grep exits on the first match,
# the writer takes SIGPIPE, and a successful match is reported as a failure.
matches() { # <text> <ere>
  local n
  n=$(printf '%s\n' "$1" | grep -cE -- "$2")
  [ "${n:-0}" -gt 0 ]
}

# ---------------------------------------------------------------------------
# The callee: how the lane is wired
# ---------------------------------------------------------------------------

# A callee with a second trigger would run on its own account, holding merge
# authority, with none of the caller's inputs set.
is_reusable_only() {
  local code
  code=$(code_of "$1")
  matches "$code" '^  workflow_call:' || return 1
  ! matches "$code" '^  (pull_request|push|schedule|workflow_run|workflow_dispatch):'
}

# THE IDENTITY PROPERTY. A merge or a branch update performed with the built-in
# `GITHUB_TOKEN` triggers no further workflow — the re-run the lane depends on
# would never start, and every release and deploy workflow that fires on a push
# to the default branch would silently stop firing. It does not fail; it quietly
# does half the job, which is why it needs a test rather than a comment.
# THE LANE'S ONLY TOOL HAS TO BE THERE BEFORE THE LANE RUNS.
#
# `merge-lane.sh` is `gh api` from top to bottom, and it reads every fact with
# `|| true` because a failed read must never be mistaken for a passing check.
# That is right for a rate limit and catastrophic for a missing binary: on the
# fleet's self-hosted images, which do not ship the CLI, every read returned
# nothing, the lane concluded there was nothing to merge, and the job went
# green. Ordering matters as much as presence — installing the CLI after the
# driver has already run is not a fix.
guarantees_the_cli_it_runs_on() {
  local code install driver
  code=$(code_of "$1")
  matches "$code" 'run: bash scripts/ci/ensure-gh\.sh' || return 1
  install=$(printf '%s\n' "$code" | grep -n 'ensure-gh\.sh' | head -1 | cut -d: -f1)
  driver=$(printf '%s\n' "$code" | grep -n 'run: bash scripts/ci/merge-lane\.sh' | head -1 | cut -d: -f1)
  [ -n "$install" ] && [ -n "$driver" ] && [ "$install" -lt "$driver" ]
}

acts_as_the_app() {
  local code
  code=$(code_of "$1")
  matches "$code" 'uses: actions/create-github-app-token@[0-9a-f]{40}' || return 1
  matches "$code" 'GH_TOKEN: \$\{\{ steps\.token\.outputs\.token \}\}' || return 1
  ! matches "$code" 'GH_TOKEN: \$\{\{ (secrets\.GITHUB_TOKEN|github\.token) \}\}'
}

# The checkout must not leave a credential on disk that later steps could push
# with, and the built-in token must never hold write to contents here: the App
# token is the only write path, and having two is how the wrong one gets used.
never_writes_as_itself() {
  local code
  code=$(code_of "$1")
  matches "$code" '^          persist-credentials: false$' || return 1
  ! matches "$code" '^      contents: write$'
}

# Two lanes running at once against one base is two merges racing, each computed
# against a world the other is changing. `cancel-in-progress: false` is the
# other half: cancelling a lane mid-merge is how a branch gets updated and then
# abandoned.
serialises() {
  local code
  code=$(code_of "$1")
  matches "$code" '^    concurrency:' || return 1
  matches "$code" '^      group: merge-lane-' || return 1
  matches "$code" '^      cancel-in-progress: false$'
}

# An unbounded loop against a repository that keeps producing candidates is a
# job that never ends while holding the lane's lock.
is_bounded() {
  local code
  code=$(code_of "$1")
  matches "$code" '^    timeout-minutes: [0-9]+$' || return 1
  matches "$code" '^        default: [0-9]+$'
}

# `${{ }}` is spliced in before the shell parses the line, and this job holds a
# token that can merge. Everything reaches the shell as an environment variable.
#
# Collects every `run:` body rather than everything from the first one to the
# end of the file. The cheaper version held only while the driver step was last
# in the job: the moment a step was added above it the range swallowed the
# following steps' `env:` blocks, where an expression is exactly how a value is
# supposed to arrive, and the assertion fired on correct code.
keeps_expressions_out_of_the_shell() {
  local body
  body=$(awk '
    /^        run:/       { inrun = 1; print; next }
    inrun && /^ {10,}/    { print; next }
    inrun && /^[[:space:]]*$/ { print; next }
                          { inrun = 0 }
  ' "$1")
  ! matches "$body" '\$\{\{'
}

# A lane told to require nothing would merge on no evidence. The input is
# mandatory at the schema level so a consumer cannot omit it by accident.
demands_its_gate() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      required-checks:' || return 1
  matches "$code" '^        required: true$'
}

# Logic in YAML is logic that ships untested, for the reason at the top of this
# file. The callee must delegate rather than grow a decision of its own.
delegates_the_decision() {
  local code
  code=$(code_of "$1")
  matches "$code" '^        run: bash scripts/ci/merge-lane\.sh$'
}

# ---------------------------------------------------------------------------
# The caller: what fires the lane
# ---------------------------------------------------------------------------

triggers_on_ci_completion() {
  local code
  code=$(code_of "$1")
  matches "$code" '^  workflow_run:' || return 1
  matches "$code" '^    workflows: \[CI(, [^]]+)?\]$' || return 1
  matches "$code" '^    types: \[completed\]'
}

# A merge moves the base, which makes every other open pull request one commit
# behind — and that is not a CI completion, so nothing would dispatch the lane
# to notice. The sweep is the only thing that recovers a missed dispatch.
has_a_backstop_sweep() {
  local code
  code=$(code_of "$1")
  matches "$code" '^  schedule:' || return 1
  matches "$code" '^    - cron:'
}

# Fail-safe in the direction that does not merge: anything other than the exact
# arming value leaves the lane in dry run.
arms_deliberately() {
  local code
  code=$(code_of "$1")
  matches "$code" "dry-run: \\\$\{\{ vars\.MERGE_LANE_ARMED != 'true' \}\}"
}

passes_the_app_credentials() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      app-id: \$\{\{ secrets\.' || return 1
  matches "$code" '^      app-private-key: \$\{\{ secrets\.'
}

# ---------------------------------------------------------------------------
# The documented callers: what every private consumer copies (#1380)
# ---------------------------------------------------------------------------
#
# A self-hosted host starts only for real pull-request CI. The template is two
# files: `merge-lane.yml` answers CI completions on the pool label (the host is
# still warm), `merge-lane-events.yml` answers everything else on a hosted
# runner. Each property below is read from ONE fenced block of the doc, picked
# by its `name:` line, so a sibling block can never be what satisfies it.

# Prints the ```yaml block whose first line is exactly `name: <name>`.
doc_block() { # <doc> <workflow name>
  awk -v want="name: $2" '
    /^```yaml$/            { inblk = 1; first = 1; keep = 0; buf = ""; next }
    inblk && /^```$/       { if (keep) printf "%s", buf; inblk = 0; next }
    inblk                  { if (first) { keep = ($0 == want); first = 0 }
                             buf = buf $0 "\n" }
  ' "$1"
}

# The `on:` keys of a workflow text, comments stripped.
triggers_of() { # <workflow text>
  printf '%s\n' "$1" | grep -vE '^[[:space:]]*#' |
    awk '/^on:/ { on = 1; next } on && /^[^ ]/ { exit } on && /^  [a-z_]+:/ { print }'
}

POOL_CALLER_NAME='Merge lane'
EVENTS_CALLER_NAME='Merge lane (events)'

# The pool label is reachable from a CI completion and from nothing else: a
# timer, a label, a review or a dispatch on this file would each start a host.
documented_pool_caller_listens_to_ci_only() {
  local blk
  blk=$(doc_block "$1" "$POOL_CALLER_NAME")
  [ -n "$blk" ] || return 1
  [ "$(triggers_of "$blk")" = "  workflow_run:" ]
}

# Every `runs-on` in the events file is the hosted image — a pool label there
# is a host started by a label, a review or a timer.
documented_events_caller_runs_hosted() {
  local blk all hosted
  blk=$(doc_block "$1" "$EVENTS_CALLER_NAME")
  [ -n "$blk" ] || return 1
  all=$(printf '%s\n' "$blk" | grep -vE '^[[:space:]]*#' | grep -cE '^ *runs-on:')
  hosted=$(printf '%s\n' "$blk" | grep -vE '^[[:space:]]*#' | grep -cE '^ *runs-on: ubuntu-latest$')
  [ "${all:-0}" -gt 0 ] && [ "$all" = "$hosted" ]
}

# The backstop is once a day on the hosted file, and no documented caller
# carries a short timer — `*/15` against a fifteen-minute idle grace is what
# kept five idle pools up around the clock.
documented_backstop_is_daily() {
  local events pool
  events=$(doc_block "$1" "$EVENTS_CALLER_NAME" | grep -vE '^[[:space:]]*#')
  pool=$(doc_block "$1" "$POOL_CALLER_NAME" | grep -vE '^[[:space:]]*#')
  [ -n "$events" ] && [ -n "$pool" ] || return 1
  matches "$events" "^    - cron: '[0-9]+ [0-9]+ \* \* \*'\$" || return 1
  ! matches "$events"$'\n'"$pool" 'cron:.*\*/'
}

RELAY_NAME='Merge lane review relay'

# ---- Shared by this repository's own files and the documented template ----
#
# Each takes workflow TEXT, so one predicate answers for a file here and for a
# fenced block of the doc. Comments are stripped inside, so the prose arguing
# for a property can never be what satisfies it.

# THE SERIALISATION LIVES ON THE JOB. A workflow-level group is joined by every
# run, including one whose `if:` skips the job, and a third arrival evicts the
# pending member — so a run that would do nothing could push out a real pass. A
# top-level group may remain (a consumer gate demands one) only if it is per
# run, where it joins nothing.
serialised_at_the_job() { # <text>
  local code top
  code=$(printf '%s\n' "$1" | grep -vE '^[[:space:]]*#')
  printf '%s\n' "$code" | grep -A2 -E '^    concurrency:$' | grep -cE '^      group: merge-lane$' >/dev/null || return 1
  printf '%s\n' "$code" | grep -A2 -E '^    concurrency:$' | grep -cE '^      cancel-in-progress: false$' >/dev/null || return 1
  top=$(top_group_of "$1")
  if [ -n "$top" ]; then
    # Per run, or per pull request falling back to per run: the events file
    # keys on the pull request number because stricter vendored copies of
    # `check-workflow-concurrency.sh` demand that wherever
    # `pull_request_target` is a trigger (#1382). A bare pull-request number
    # would NOT be per run — every schedule, relay and dispatch run would share
    # the empty key and evict one another.
    matches "$top" '^  group: .*\$\{\{ (github\.event\.pull_request\.number \|\| )?github\.run_id \}\}$' || return 1
  fi
  ! matches "$code" '^  group: merge-lane$'
}

# The top-level `concurrency:` block of a workflow text, comments stripped.
top_group_of() { # <text>
  printf '%s\n' "$1" | grep -vE '^[[:space:]]*#' |
    awk '/^concurrency:/ { g = 1; next } g && /^[^ ]/ { exit } g'
}

# EVERY LANE FILE KEEPS THE PER-RUN TOP-LEVEL GROUP (#1382). The doc says each
# one does, because the fleet's `check-workflow-concurrency.sh` rejects a
# workflow without one — and `serialised_at_the_job` alone tolerates its
# absence, so this is the predicate that holds the doc and the files to it.
keeps_a_per_run_top_level_group() { # <text>
  local top
  top=$(top_group_of "$1")
  [ -n "$top" ] || return 1
  matches "$top" '^  group: .*\$\{\{ (github\.event\.pull_request\.number \|\| )?github\.run_id \}\}$' || return 1
  matches "$top" '^  cancel-in-progress: false$'
}

# THE LANE JOB'S `if:` IS ONE EXACT LINE (T1, extended by #1382).
#
# Exact, because the failure it guards is a widening nobody sees: `|| true`, or
# a second clause that happens to be true, and the lane runs before the App
# exists. Every lane file carries the operator's switch AND the fork skip: a
# completed run from another repository wakes the lane only if it ran on
# `pull_request`. Keyed on `workflow_run.event`, which GitHub sets, and never
# on `workflow_run.name`, which a fork sets — a fork workflow named `CI` on
# `pull_request_review` passes any name test, and on the pool file starts a
# host per review. `github.event_name != 'workflow_run'` lets the sweep and a
# dispatch through, where `workflow_run` is null. Nothing else passes.
LANE_SWITCH="if: vars.MERGE_LANE_ENABLED == 'true'"
FORK_SKIP="(github.event_name != 'workflow_run' || github.event.workflow_run.head_repository.full_name == github.repository || github.event.workflow_run.event == 'pull_request')"
guards_the_lane_job() { # <text>
  local ifs
  ifs=$(printf '%s\n' "$1" | grep -vE '^[[:space:]]*#' | grep -E '^    if:')
  [ "$ifs" = "    $LANE_SWITCH && $FORK_SKIP" ]
}

# One consumer's `workflow-expression-injection.test.ts` flags a workflow whose
# text matches `/(?:^|[\s{])(?:run|script)[ \t]*:/m` but yields no run body —
# so a COMMENT reading "Per run: ..." fails a consumer's pull request that
# copies the template (#1382). The same regex, in ERE, over every comment of a
# text: full-line comments and the tail of a line after a ` #`.
comments_read_as_no_key() { # <text>
  local hits
  hits=$(printf '%s\n' "$1" | grep -E '(^|[[:space:]])#' | sed -E 's/^[^#]*#/#/' |
    grep -cE '(^|[[:space:]{])(run|script)[[:space:]]*:')
  [ "${hits:-0}" -eq 0 ]
}

# NO LANE FILE HEARS A REVIEW DIRECTLY. `pull_request_review` runs the workflow
# as defined at the PULL REQUEST's merge ref — the pull request's own lane, or a
# re-pointed `uses:`, holding the merge App key. A same-repository guard does
# not close it: a Dependabot branch passes one.
hears_no_review_directly() { # <text>
  ! matches "$(triggers_of "$1")" '^  pull_request_review(_comment)?:$'
}

# …and hears it through the relay's completion instead, which `workflow_run`
# always runs from the DEFAULT BRANCH's definition.
hears_reviews_through_the_relay() { # <text>
  local code
  code=$(printf '%s\n' "$1" | grep -vE '^[[:space:]]*#')
  matches "$(triggers_of "$1")" '^  workflow_run:$' || return 1
  matches "$code" "^    workflows: \\[([^]]*, )?$RELAY_NAME(, [^]]*)?\\]\$"
}

# THE RELAY HOLDS NOTHING WORTH TAKING. It runs whatever the pull request under
# review put in it, so: its one trigger, no token permissions, no secret, no
# action (a checkout included), hosted, and a job that ALWAYS runs — a skipped
# job would leave nothing certain to relay.
relay_holds_nothing() { # <text>
  local code all hosted
  code=$(printf '%s\n' "$1" | grep -vE '^[[:space:]]*#')
  matches "$code" "^name: $RELAY_NAME\$" || return 1
  [ "$(triggers_of "$1")" = "  pull_request_review:" ] || return 1
  matches "$code" '^permissions: \{\}$' || return 1
  ! matches "$code" 'secrets\.' || return 1
  ! matches "$code" '^ +(- )?uses:' || return 1
  ! matches "$code" '^    if:' || return 1
  all=$(printf '%s\n' "$code" | grep -cE '^ *runs-on:')
  hosted=$(printf '%s\n' "$code" | grep -cE '^ *runs-on: ubuntu-latest$')
  [ "${all:-0}" -gt 0 ] && [ "$all" = "$hosted" ] || return 1
  matches "$code" "^        run: 'true'\$"
}

self_caller_serialises_at_the_job() { serialised_at_the_job "$(cat "$1")"; }
self_caller_hears_no_review_directly() { hears_no_review_directly "$(cat "$1")"; }
self_caller_hears_reviews_through_the_relay() { hears_reviews_through_the_relay "$(cat "$1")"; }
self_relay_holds_nothing() { relay_holds_nothing "$(cat "$1")"; }
# The callee's `recover` job asks for `actions: write`; a caller that grants
# less makes every run a startup_failure, so the lane merges nothing at all.
self_caller_grants_what_recover_needs() {
  local code
  code=$(grep -vE '^[[:space:]]*#' "$1")
  matches "$code" '^      actions: write$' || return 1
  matches "$code" '^      recover-workflow: merge-lane-self\.yml$' || return 1
  matches "$code" '^      recovered:$' || return 1
}

# Both documented lane files are one lane: the job-level group, no review
# heard directly, the exact operator switch, and the markers the consumer
# gates demand.
documented_callers_are_one_lane() {
  local name blk code
  for name in "$POOL_CALLER_NAME" "$EVENTS_CALLER_NAME"; do
    blk=$(doc_block "$1" "$name")
    [ -n "$blk" ] || return 1
    code=$(printf '%s\n' "$blk" | grep -vE '^[[:space:]]*#')
    serialised_at_the_job "$blk" || return 1
    hears_no_review_directly "$blk" || return 1
    guards_the_lane_job "$blk" || return 1
    matches "$blk" '^ *# concurrency-serialization: intentional[[:space:]]*[—-]' || return 1
    matches "$blk" '^ *# remote-reusable-allowed\(Dima-Spectorr/ci-runner-infra/\.github/workflows/merge-lane\.yml, #' || return 1
    matches "$code" 'merge-lane\.yml@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$' || return 1
  done
}

documented_events_caller_hears_reviews_through_the_relay() {
  local blk
  blk=$(doc_block "$1" "$EVENTS_CALLER_NAME")
  [ -n "$blk" ] && hears_reviews_through_the_relay "$blk"
}

documented_relay_holds_nothing() {
  local blk
  blk=$(doc_block "$1" "$RELAY_NAME")
  [ -n "$blk" ] && relay_holds_nothing "$blk"
}

# N1 (#1382): THE POOL FILE NEVER HEARS THE RELAY. Its trigger check above sees
# only `workflow_run:`, so adding the relay's name to its `workflows:` list
# passes it — and then every review starts a pool host. Any code line naming the
# relay counts, so the YAML-sequence spelling of the list is caught as well.
documented_pool_caller_never_hears_the_relay() {
  local blk code hits
  blk=$(doc_block "$1" "$POOL_CALLER_NAME")
  [ -n "$blk" ] || return 1
  code=$(printf '%s\n' "$blk" | grep -vE '^[[:space:]]*#')
  matches "$code" '^    workflows:' || return 1
  hits=$(printf '%s\n' "$code" | grep -ciF -- "$RELAY_NAME")
  [ "${hits:-0}" -eq 0 ]
}

# Both documented lane files keep the per-run top-level group the doc promises.
documented_callers_keep_a_per_run_top_level_group() {
  local name blk
  for name in "$POOL_CALLER_NAME" "$EVENTS_CALLER_NAME"; do
    blk=$(doc_block "$1" "$name")
    [ -n "$blk" ] && keeps_a_per_run_top_level_group "$blk" || return 1
  done
}

# The events file's top-level key is the per-pull-request one, exactly: the
# stricter vendored `check-workflow-concurrency.sh` (one consumer's) rejects a
# `run_id`-only group on a workflow `pull_request_target` reaches, so the next
# repository that vendors it passes the template as-is.
documented_events_caller_keys_per_pull_request() {
  local blk
  blk=$(doc_block "$1" "$EVENTS_CALLER_NAME")
  [ -n "$blk" ] || return 1
  matches "$(top_group_of "$blk")" \
    '^  group: merge-lane-events-\$\{\{ github\.event\.pull_request\.number \|\| github\.run_id \}\}$'
}

# No comment in any of the three documented blocks reads as a `run:` or
# `script:` key to a consumer's crude text check.
documented_template_comments_read_as_no_key() {
  local name blk
  for name in "$POOL_CALLER_NAME" "$EVENTS_CALLER_NAME" "$RELAY_NAME"; do
    blk=$(doc_block "$1" "$name")
    [ -n "$blk" ] && comments_read_as_no_key "$blk" || return 1
  done
}

self_caller_keeps_a_per_run_top_level_group() { keeps_a_per_run_top_level_group "$(cat "$1")"; }
self_caller_comments_read_as_no_key() { comments_read_as_no_key "$(cat "$1")"; }
# ---------------------------------------------------------------------------
# The driver: what it does with a verdict
# ---------------------------------------------------------------------------

# THE RACE. Every check was read against one head sha; a push that lands while
# the pass is running must make the call FAIL rather than merge code that
# nothing verified. Mergify closed this by owning the queue. We own it now, so
# we close it explicitly.
merges_only_the_sha_it_verified() {
  local code
  code=$(code_of "$1")
  matches "$code" 'pulls/\$action_num/merge' || return 1
  matches "$code" '\-f sha="\$action_sha"' || return 1
  matches "$code" '\-f expected_head_sha="\$action_sha"'
}

# A required check that skipped itself produced no verdict on this diff.
# Counting `neutral` or `skipped` as success is how a lane merges something
# nothing actually checked — and it is the single easiest mistake to make here,
# because GitHub's own UI renders both as not-a-failure.
treats_a_non_verdict_as_a_failure() {
  local code
  code=$(code_of "$1")
  ! matches "$code" '^ *success \| (neutral|skipped)\)'
}

# Both surfaces, because a required context may be a legacy commit status rather
# than a check-run, and a lane that only read check-runs would count a green
# status as missing and never merge anything.
reads_both_check_surfaces() {
  local code
  code=$(code_of "$1")
  matches "$code" 'commits/\$sha/check-runs' || return 1
  matches "$code" 'commits/\$sha/status'
}

# A dry run still mints the App token, so a caller wired before the App exists
# fails on every CI completion on the default branch. That red is
# indistinguishable from a broken lane, which is the one signal that has to stay
# meaningful — so the caller stays switched off until an operator says the App
# is there.
waits_for_the_app_to_exist() { guards_the_lane_job "$(cat "$1")"; }

# A reusable workflow's `actions/checkout` clones the CALLER. Without an
# explicit repository the lane would look for its own driver in the consumer's
# tree, where it does not exist — a failure every consumer hits and this
# repository never does, because here caller and callee are the same repo.
checks_out_its_own_implementation() {
  local code
  code=$(code_of "$1")
  matches "$code" 'repository: \$\{\{ inputs.implementation-repository \}\}' || return 1
  pins_its_checkout_to_the_resolved_commit "$1"
}

# THE CHECKOUT REF IS NEVER EMPTY, SO NEVER THE DEFAULT BRANCH (#1555).
#
# `actions/checkout` handed an empty `ref:` clones the default branch, and
# `github.job_workflow_sha` was empty in every run measured — so every consumer
# pin pinned the workflow file and none of the scripts. Both checkouts take the
# commit the resolver step names, and nothing else; the resolver's own
# behaviour is `callee-pin.selftest.sh`.
pins_its_checkout_to_the_resolved_commit() {
  local code
  code=$(code_of "$1")
  ! matches "$code" 'job_workflow_sha' || return 1
  matches "$code" '^          ref: \$\{\{ steps\.callee\.outputs\.sha \}\}$' || return 1
  matches "$code" '^          ref: \$\{\{ needs\.lane\.outputs\.callee-sha \}\}$' || return 1
  matches "$code" '^      callee-sha: \$\{\{ steps\.callee\.outputs\.sha \}\}$' || return 1
  matches "$code" "needs\.lane\.outputs\.callee-sha != ''" || return 1
  [ "$(printf '%s\n' "$code" | grep -cE '^          ref: ')" = 2 ]
}

# Every list endpoint the lane reads is paginated. Unpaginated, a required check
# past the first page reads as ABSENT and the lane declines a green pull
# request; an open pull request past the first page is invisible forever.
reads_every_page() {
  local code
  code=$(code_of "$1")
  matches "$code" 'gh api --paginate "repos/\$R/commits/\$sha/check-runs' || return 1
  matches "$code" 'gh api --paginate "repos/\$R/commits/\$sha/status'
}

# The open list is ONE GraphQL query a page (#1541), and every page of it is
# read: an open pull request past the first 25 is invisible forever otherwise.
# It pages by cursor, never `--paginate`, which stops at the first page whose
# answer carries `errors` (#1552).
reads_every_page_of_the_open_list() {
  local code
  code=$(code_of "$1")
  ! matches "$code" 'gh api graphql --paginate' || return 1
  matches "$code" '-f endCursor="\$at"' || return 1
  matches "$code" '^    \[ "\$more" != - \] \|\| break$'
}

# `gh api` PRINTS THE ERROR BODY TO STDOUT, so `|| true` on a check read does
# not yield "no checks" — it yields one nameless JSON object mixed into the
# stream. `map({(.name): .state})` then dies on a null key, the aggregation
# comes back EMPTY, and every required check resolves to the empty string,
# which the classifier's `*)` arm counts as FAILED. Measured live 2026-08-25:
# two `success` check-runs reported as `skip:red failed=2` across six
# repositories, because the App lacked `Commit statuses: read`.
#
# Three properties, and the check needs all of them: the check-run read keeps
# its exit status, the aggregation drops anything without a string name, and an
# empty aggregation is fatal rather than fed to the classifier.
fails_closed_on_an_unreadable_check_surface() {
  local code
  code=$(code_of "$1")
  matches "$code" 'if ! runs="\$\(gh api --paginate "repos/\$R/commits/\$sha/check-runs' || return 1
  matches "$code" 'select\(type == "object" and \(\.name \| type\) == "string"\)' || return 1
  matches "$code" 'did not aggregate — the lane is blind, not idle" >&2' || return 1
  # And the diagnostics stay off stdout: this function's stdout is its return
  # value, so a log line written there is read as the counts.
  matches "$code" 'cannot read the check-runs of \$sha — the lane is blind, not idle" >&2'
}

# A check-suites read that fails is the SAME class of blindness as a check-runs
# read that fails: the lane can no longer tell which suite is current, and
# trusting a `success` without that answer is exactly the defect this file
# exists to close (ci-runner-infra#955's follow-up). Fails the whole run rather
# than one candidate, mirroring `fails_closed_on_an_unreadable_check_surface`.
fails_closed_on_an_unreadable_check_suite_surface() {
  local code
  code=$(code_of "$1")
  matches "$code" 'if ! suites="\$\(gh api --paginate "repos/\$R/commits/\$sha/check-suites' || return 1
  matches "$code" 'cannot read the check-suites of \$sha — the lane is blind, not idle" >&2'
}

# `check-suites` past the first page is the same truncation `check-runs` was
# already fixed for, on the same endpoint family: a commit with more than a
# handful of suites — this repository's own CI plus every bot integration —
# would silently lose the newest one past a hundred, and the newest one is
# the entire point of reading this endpoint at all.
reads_every_page_of_check_suites() {
  local code
  code=$(code_of "$1")
  matches "$code" 'gh api --paginate "repos/\$R/commits/\$sha/check-suites\?per_page=100"'
}

# THE ROOT-CAUSE FIX ITSELF (ci-runner-infra#955's follow-up to #957), AND THE
# GRANULARITY THE FIRST ATTEMPT GOT WRONG.
#
# A `success` is only ever trusted when the run that reported it belongs to the
# newest-by-`created_at` suite that posted THAT CHECK NAME for that app. The
# first attempt keyed the authority on the APP alone, and a single push creates
# SIBLING suites for one app — one per workflow file — so the newest of them
# spoke for names it had never posted and deleted them. Measured on this
# change's own first head sha: three `github-actions` suites five seconds
# apart, every required check in the oldest, all three resolving to `absent`.
#
# THE ASSERTION IS ON THE GROUPING KEY, not on the literal text of a pipeline:
# the property is "the authority is resolved per (app, name)", and the sort that
# feeds a `group_by` must carry the FULL grouping key rather than relying on
# `group_by` sorting internally. The behavioural cases at the bottom of this
# file test the resulting VERDICTS; this one guards the shape of the relation.
picks_the_authoritative_suite_per_check_name() {
  local code
  code=$(code_of "$1")
  matches "$code" 'sort_by\(\[\.app, \.name, \.created_at' || return 1
  matches "$code" 'group_by\(\[\.app, \.name\]\)' || return 1
  # And no `group_by` anywhere in the driver is fed by a partial sort key.
  ! matches "$code" 'sort_by\(\.created_at\) \| group_by\(\.app\)'
}

# The other half of the same relation, and the half that keeps #955 fixed. Once
# the authority is per name, the app's newest suite not having posted the name
# YET no longer downgrades anything by itself — so each entry carries whether
# the app has a suite created LATER than the authoritative one that has not
# `completed`, and that holds the name as `pending` rather than trusting the
# green. Without it, PR #1354's shape resolves straight back to the stale
# success that produced the 405.
#
# AND IT IS APPLIED TO WHATEVER GREEN SURVIVED THE AUTHORITY CHECK, from EITHER
# arm — not as an `elif` on the "my own suite is the authoritative one" arm.
# With sibling suites S1 < S2 < S3 where S1 and S2 both posted the name green
# and S3 is still running, the flattened winner can be S1 (its run finished
# LAST) while the authority is S2; an `elif` then substitutes S2's own success
# and skips the hold, resurrecting the 405 through the one path that never
# consulted it. Guarding it on `$state` = `success` is what keeps a `failure`
# from the authoritative suite red (#1582) instead of softening it to a wait.
# #1542: the hold also covers a SKIP, and the ruleset's own `pull_request` suite
# holds a dispatch run's green even when it was created first. The behavioural
# shapes A and B below are the measured responses; these are the lines they
# depend on, so a mutant that drops one is caught here as well.
holds_a_skip_and_the_rulesets_own_suite() {
  local code
  code=$(code_of "$1")
  matches "$code" 'if \{ \[ "\$state" = "success" \] \|\| \[ "\$state" = "skipped" \]; \} && \[ "\$auth_newer" = "true" \]; then' || return 1
  matches "$code" 'and \$ev\[\(\.id \| tostring\)\] == "pull_request"' || return 1
  matches "$code" "jq '\[\.\[\]\[\] \| \.any_incomplete\] \| any'" || return 1
  matches "$code" 'event: \.event\}' || return 1
  matches "$code" '\(cause: ruleset-suite-unposted\)'
}

holds_a_success_while_a_later_suite_of_the_app_is_unfinished() {
  local code
  code=$(code_of "$1")
  # The holding suites are selected out of `$suites` once, as `$holders`, and
  # the flag is derived from that set — the staleness escape (#963) needs the
  # identity of the newest of them, not only whether any exist.
  matches "$code" '\) as \$holders$' || return 1
  matches "$code" 'newer_incomplete: \(\(\$holders \| length\) > 0\)' || return 1
  matches "$code" '\.status != "completed"' || return 1
  matches "$code" '\[\.created_at, \.id\]' || return 1
  matches "$code" '\[\$w\.created_at, \$w\.suite\]' || return 1
  ! matches "$code" '\.created_at > \$w\.created_at' || return 1
  matches "$code" 'if \{ \[ "\$state" = "success" \] \|\| \[ "\$state" = "skipped" \]; \} && \[ "\$auth_newer" = "true" \]; then' || return 1
  ! matches "$code" 'elif \[ "\$auth_newer" = "true" \]; then'
}

# The correlation is asked ONLY of a `success` from a check-run (never a
# legacy commit status, which has no suite concept, and never a state that was
# already non-green). This is the property that makes the whole change
# strictly stricter: everything that was not already a trusted `success` is
# untouched.
only_downgrades_a_success_from_a_run() {
  local code
  code=$(code_of "$1")
  matches "$code" 'if \{ \[ "\$state" = "success" \] \|\| \[ "\$state" = "skipped" \]; \} && \[ "\$winner_origin" = "run" \]' || return 1
  # And the two outcomes that fix a consumer's PR #1354 (not yet posted,
  # wait) and PR #1582 (posted as a failure, over a stale success, do not
  # attempt) both exist.
  matches "$code" 'state="pending"' || return 1
  matches "$code" 'state="\$auth_state"'
}

# A `success` whose own suite is NOT the authoritative one asks what the
# authoritative suite itself posted for the SAME name — not "was anything from
# it green", the per-name lookup that is the whole point of `auth_filtered`.
# Without it, PR #1582's shape (a newer suite's genuine FAILURE sitting right
# next to an older suite's stale success) resolves to "absent" instead of
# "failed", which is a hold rather than the correct red.
asks_the_authoritative_suite_for_the_same_name() {
  local code
  code=$(code_of "$1")
  matches "$code" 'auth_filtered="\$\(printf' || return 1
  matches "$code" 'map\(select\(\(\(\$auth\[\.app\]\[\.name\]\.id\) // -999\) == \.suite\)\)' || return 1
  matches "$code" 'auth_state="\$\(printf .%s. "\$auth_filtered"'
}

# NO SILENT FALLBACK: an app whose check-suites entry cannot be found at all —
# which should never happen, since every check-run belongs to a check_suite —
# is held rather than trusted, and said once rather than swallowed. Trusting an
# unverifiable green here is exactly the class of mistake this file's own
# "no silent fallbacks" rule exists to catch.
holds_rather_than_trusts_an_unverifiable_success() {
  local code
  code=$(code_of "$1")
  matches "$code" 'if \[ -z "\$auth_id" \]; then' || return 1
  matches "$code" 'SUITE_WARN_ONCE="\$LANE_TMP/' || return 1
  matches "$code" 'cannot verify it is the current suite, holding rather than trusting the green'
}

# An app that never posts a required name at all (this sha carries suites from
# `google-cloud-build`, `claude`, and others that stay `queued` forever) must
# never be asked to complete before a verdict is reached — the correlation is
# looked up only for the app that actually posted the winning entry, so an
# unrelated permanently-queued suite cannot hang every pull request in the
# repository.
does_not_wait_on_an_unrelated_apps_suite() {
  local code
  code=$(code_of "$1")
  # The authority map is built from every suite the read returns, but it is only
  # ever INDEXED by (`$winner_app`, `$name`) — never iterated, and no suite is
  # required to be `completed` as a whole. `newer_incomplete` is likewise scoped
  # to suites of the SAME app, so another app's permanently-`queued` suite is
  # not part of any hold.
  matches "$code" 'auth_id="\$\(printf .%s. "\$name_auth" \| jq -r --arg a "\$winner_app" --arg n "\$name"' || return 1
  matches "$code" 'select\(\.app == \$w\.app$' || return 1
  ! matches "$code" 'for app in.*name_auth'
}

# The other half of the same 403: the status surface being unreadable is NOT a
# reason to stop merging on the check-runs that are readable, but it is a reason
# to say so. Without the warning, a required context that is a legacy commit
# status reads as ABSENT and is indistinguishable from a renamed job.
says_so_when_the_status_surface_is_unreadable() {
  local code
  code=$(code_of "$1")
  matches "$code" 'if ! statuses="\$\(gh api --paginate' || return 1
  matches "$code" "Commit statuses: read" || return 1
  matches "$code" 'hold the lane\." >&2'
}

# "Once" has to survive a subshell. `check_counts` is called as
# `counts="$(check_counts …)"`, so a shell variable set inside it is gone by the
# next call and the warning is re-armed per pull request — measured at one copy
# per open pull request on two repositories. The marker is therefore a file, in
# a per-run directory that is removed on exit so it cannot silence the next run.
says_it_once_across_subshells() {
  local code
  code=$(code_of "$1")
  matches "$code" 'LANE_TMP="\$\(mktemp -d\)"' || return 1
  # The removal is guarded (#1820): the merged-result check can leave files a
  # failed chmod or rm would otherwise turn into the run's exit status.
  matches "$code" "trap 'lane_fetch_kill; chmod -R u\\+rwX \"\\\$LANE_TMP\" 2>/dev/null \\|\\| true; rm -rf \"\\\$LANE_TMP\" 2>/dev/null \\|\\| true' EXIT" || return 1
  matches "$code" 'STATUS_WARN_ONCE="\$LANE_TMP/' || return 1
  matches "$code" 'if \[ ! -e "\$STATUS_WARN_ONCE" \]' || return 1
  # And nothing may go back to a variable that a subshell throws away.
  ! matches "$code" 'STATUS_SURFACE_WARNED'
}

# Reading `/pulls/<n>` on a pull request nobody has asked about recently
# ENQUEUES the mergeability computation and returns null in the same breath. One
# read therefore learns nothing about a stale pull request, which is the normal
# state of one sitting in a queue — measured as `wait:mergeability-unknown` for
# every open pull request on two repositories at once, a pass that did nothing.
asks_again_when_mergeability_is_not_computed_yet() {
  local code
  code=$(code_of "$1")
  matches "$code" 'while \[ "\$mergeable" = "null" \] && \[ "\$mergeable_try" -lt 2 \]' || return 1
  matches "$code" 'sleep 2' || return 1
  # Bounded, or a lane pass hangs on a pull request GitHub will never answer.
  matches "$code" 'mergeable_try=\$\(\(mergeable_try \+ 1\)\)' || return 1
  # And the re-read is normalised: `gh api` puts the error body on stdout, so
  # anything that is not literally true/false has to collapse back to unknown.
  matches "$code" 'true \| false\) mergeable="\$reread" ;;'
}

# `behind_by` is the only fact that makes this a queue. A failed comparison must
# not read as zero: zero means "current with the base", which is precisely the
# answer that lets a merge through on evidence the lane never gathered.
fails_closed_on_an_unreadable_comparison() {
  local code
  code=$(code_of "$1")
  matches "$code" 'if ! behind=' || return 1
  matches "$code" 'wait:base-comparison-unreadable' || return 1
  # And the old shape must be gone: a fallback assignment of 0 anywhere near
  # `behind` re-opens it silently.
  ! matches "$code" '\|\| behind=0'
}

# AN UNLABELLED PULL REQUEST IS THE ORDINARY CASE.
#
# `@tsv` piped into `IFS=$'\t' read -r a b c` looks exact and is not: tab is IFS
# *whitespace*, so bash collapses the two adjacent tabs an empty `labels` field
# produces, the head sha lands in `labels`, and `sha` comes out EMPTY. Every
# later call then addresses `.../compare/main...` and the lane can act on no
# unlabelled pull request, ever. Seen live on the first dry run, where it
# presented as `wait:base-comparison-unreadable` and read as a transient.
reads_the_detail_without_collapsing_an_empty_field() {
  local code
  code=$(code_of "$1")
  matches "$code" 'mapfile -t detail_lines' || return 1
  matches "$code" '\$\{#detail_lines\[@\]\}" -ne 4' || return 1
  ! matches "$code" 'read -r mergeable labels sha'
}

# ...and it must say WHY. A permanent cause — a missing App permission, or the
# field-collapse defect above building a URL with no sha in it — emits exactly
# the same line as a transient 5xx, every fifteen minutes, forever. A
# fail-closed verdict with no diagnostic is a lane that is stuck and cannot tell
# anyone; that is how the field-collapse defect stayed hidden.
# A LANE THAT CANNOT SEE MUST NOT REPORT A QUIET DAY.
#
# Every other early return in the driver means "looked, found nothing to do",
# and green is the honest answer. Failing to read the base tip is the one that
# is not: it means no pull request was judged at all. This was found in
# production — `gh` was absent from the fleet's pool images, every `gh api ...
# || true` returned nothing, and seven repositories reported a healthy lane
# with `0 action(s)` for a morning while merging nothing. The missing binary is
# fixed in the workflow; the indistinguishable green is fixed here, because the
# next cause of a blind lane will not be that one.
fails_when_it_cannot_read_the_base() {
  local code
  code=$(code_of "$1")
  matches "$code" 'LANE_FATAL=1' || return 1
  matches "$code" 'LANE_FATAL.*-ne 0' || return 1
  matches "$code" 'exit 1'
}

reports_why_the_comparison_failed() {
  local code
  code=$(code_of "$1")
  matches "$code" '2>"\$cmp_err"' || return 1
  matches "$code" 'compare said:'
}

# `sha=` pins the head; nothing in the merge API pins the base. A push to the
# base between the comparison and the merge lands a head verified against a
# base that no longer exists, and the concurrency group does not help — it
# serialises merge-lane runs, not humans.
refuses_a_base_that_moved() {
  local code
  code=$(code_of "$1")
  matches "$code" 'base_sha=' || return 1
  matches "$code" 'base_now=' || return 1
  matches "$code" '\[ "\$base_now" != "\$base_sha" \]'
}

# A failed tip read is retried and reported as a read failure (#1449).
retries_the_base_tip_read() {
  local code
  code=$(code_of "$1")
  matches "$code" '^LANE_BASE_READ_ATTEMPTS=([3-9]|[1-9][0-9])' || return 1
  matches "$code" 'lane_read_base_tip\)' || return 1
  matches "$code" 'tip re-read FAILED'
}

# A dropped pull request stays open and keeps its verdict, so without a
# per-sha record the lane re-announces the same release on every pass and every
# scheduled sweep, forever.
announces_a_release_once() {
  local code
  code=$(code_of "$1")
  matches "$code" 'merge-lane:released:' || return 1
  matches "$code" 'already_released "\$num" "\$sha"'
}

# Empty configuration must stop the lane, not open it.
fails_closed_on_empty_configuration() {
  local code
  code=$(code_of "$1")
  matches "$code" 'if \[ "\$\{#REQUIRED\[@\]\}" -eq 0 \]' || return 1
  matches "$code" '^  exit 1$'
}

# ---------------------------------------------------------------------------
# The queue view: what replaces Mergify's dashboard
# ---------------------------------------------------------------------------
#
# Mergify had a page you could open to see what was queued and why. This lane
# keeps no queue at all — that is the design, and it is what makes a cancelled
# pending run cost nothing — so the view has to be rebuilt from the verdicts of
# the pass that just ran. The properties below are the ones that decide whether
# that view can be TRUSTED, which is a stronger requirement than whether it
# renders.

# Free, native, and unconditional. The job summary needs no permission and no
# API call, so it is the surface that must never be optional: the pinned issue
# can 404 on a missing grant, and if that were the only view a repository would
# be flying blind with nothing red to say so.
publishes_the_queue_where_it_costs_nothing() {
  local code
  code=$(code_of "$1")
  matches "$code" 'render_queue >>"\$GITHUB_STEP_SUMMARY"' || return 1
  matches "$code" '^publish_step_summary$'
}

# The pinned issue is best-effort BY DESIGN. `Issues: write` is a separate grant
# from `Pull requests: write`, and a permission added to an installed App stays
# pending until the installation owner accepts it — so the window where this
# call 404s is the ordinary state of a repository mid-rollout. A lane that
# stopped merging because it could not draw a table would be a queue view that
# broke the queue.
survives_an_unpublishable_status_issue() {
  local code
  code=$(code_of "$1")
  matches "$code" '^publish_status_issue$' || return 1
  matches "$code" 'gh api -X PATCH "repos/\$R/issues/\$STATUS_ISSUE"' || return 1
  matches "$code" '::warning::could not update the queue issue'
}

# Issues and pull requests share one number space and one endpoint, so a
# mistyped variable does not 404 — it overwrites a pull request's description
# with a table, on every run. The lane must confirm it is writing to a plain
# issue before it writes anything.
refuses_to_overwrite_a_pull_request_body() {
  local code
  code=$(code_of "$1")
  matches "$code" 'if .pull_request then "pull-request" else "issue" end' || return 1
  matches "$code" '\[ "\$kind" != "issue" \]'
}

# THE ROWS THE PASS GAVE UP ON ARE THE ONES WORTH SEEING.
#
# Every early `continue` in the candidate loop is a pull request the lane could
# not judge. Omitting those from the table renders "the queue is empty" over
# "the lane is broken" — and that is not hypothetical: the field-collapse defect
# this file already gates against presented for an hour as a lane that simply
# had nothing to do.
shows_the_candidates_it_could_not_judge() {
  local code
  code=$(code_of "$1")
  matches "$code" 'queue_row 8 "\$num" "\$list_title" wait:detail-unreadable' || return 1
  matches "$code" 'queue_row 8 "\$num" "\$title" wait:base-comparison-unreadable' || return 1
  matches "$code" 'queue_row 9 "\$num" "\$list_title" "skip:no-label' || return 1
  # A candidate the pass ran out of time to reach is the newest way to be
  # invisible, and the one an operator is least likely to suspect: the lane is
  # green, it merged something, and the snapshot is simply short.
  matches "$code" 'queue_row 8 ".*" ".*" wait:not-read-this-pass'
}

# A snapshot of the wrong pass is worse than no snapshot: it shows a pull
# request the lane merged four seconds ago as still waiting. The reset belongs
# inside `one_pass`, above the early return as well as above the loop.
snapshots_the_pass_that_just_ran() {
  local code n
  code=$(code_of "$1")
  # Once at the top level to declare it, once inside the pass to clear it.
  n=$(printf '%s\n' "$code" | grep -cE '^ *QUEUE_ROWS=\(\)$')
  [ "${n:-0}" -ge 2 ] || return 1
  matches "$code" '^  QUEUE_ROWS=\(\)$'
}

# Same defect as the detail read, one layer up: the rows are tab-joined and then
# tab-split to render, tab is IFS whitespace, and one empty field would shift
# every column after it left — quietly, into a table that still looks like a
# table.
never_writes_an_empty_queue_field() {
  local code n
  code=$(code_of "$1")
  matches "$code" '^qf\(\) ' || return 1
  n=$(printf '%s\n' "$code" | grep -oE 'qf "\$[1-7]"' | wc -l)
  [ "${n:-0}" -eq 7 ]
}

# The input exists on the callee and reaches the driver. Declaring it and not
# wiring the environment variable is a silent no-op: the consumer sets a number,
# the lane accepts it, and nothing is ever published.
# The line number of the first match, in the comment-stripped text. `grep -v`
# renumbers, but it preserves ORDER, and order is the whole of what these
# assertions are about: which of two things the lane does first.
line_of() { # <text> <ere>
  printf '%s\n' "$1" | grep -nE -- "$2" | head -1 | cut -d: -f1
}

before() { # <text> <ere-first> <ere-second>
  local a b
  a=$(line_of "$1" "$2")
  b=$(line_of "$1" "$3")
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}

# ---------------------------------------------------------------------------
# The cost of a pass. #444.
#
# A lane pass reads the whole open list and then spends five or six API calls
# and up to four seconds of sleeps on each candidate. When those were spent on
# every open pull request — including the ones about to be skipped for want of
# the label — the cost tracked the SIZE OF THE REPOSITORY rather than the depth
# of the queue, and on one consumer (~35 open) every pass ran past the job's
# fifteen-minute ceiling and was killed. Thirty consecutive runs merged nothing.
#
# The reason that went unnoticed for a day is the fact worth remembering: a
# `timeout-minutes` kill is reported as `cancelled`, which is also what an
# operator cancelling produces and what `concurrency` eviction produces. There
# is no annotation and no summary. So both halves are asserted here — the label
# must be judged before anything is spent, and the lane must run out of time
# before the job does, so that it ends by SAYING it ran out of time.
# ---------------------------------------------------------------------------
gates_on_the_label_before_it_spends_anything() {
  local code
  code=$(code_of "$1")
  # The list read has to carry the label, or the gate below has nothing cheap
  # to read and the per-pull-request call comes back.
  matches "$code" '\.labels // \[\]\) \| map\(\.name\)' || return 1
  matches "$code" 'list_labels="\$\{pr_fields' || return 1
  before "$code" '",\$list_labels," != ' 'gh api "repos/\$R/pulls/\$num"'
}

# ---------------------------------------------------------------------------
# The pin waiver: the one pull request nobody is going to label
#
# A label gate and "track the shared workflows automatically" are in direct
# conflict, because the bump arrives from a bot that does not label. The waiver
# resolves it, and every assertion here is about keeping it NARROW — the failure
# it must never have is a bot pull request that edits a job merging unlabelled.
# ---------------------------------------------------------------------------
waives_the_label_only_for_a_pin_only_diff() {
  local code
  code=$(code_of "$1")
  # Off unless configured, and only ever for the configured author.
  matches "$code" '^  \[ -n "\$PIN_BUMP_ACTOR" \] \|\| return 1' || return 1
  matches "$code" '^  \[ "\$author" = "\$PIN_BUMP_ACTOR" \] \|\| return 1' || return 1
  # A file outside the workflow directory refuses the waiver …
  matches "$code" '^        \.github/workflows/\*\) continue ;;' || return 1
  # … and so does a changed line that does not name the pinned repository.
  matches "$code" '\*uses:\*"\$PIN_BUMP_REPO/\.github/workflows/"\*\) saw_pin=1 ;;' || return 1
  # An empty diff is not a pin bump: `saw_pin` has to have been set.
  matches "$code" '^  \[ "\$saw_pin" -eq 1 \]'
}

the_pin_waiver_is_asked_only_when_the_label_is_missing() {
  local code
  code=$(code_of "$1")
  # It costs an API call, so it sits INSIDE the label-missing branch, never
  # above it — the ordinary labelled pull request must not pay for it.
  before "$code" '",\$list_labels," != ' 'if lane_is_pin_bump "\$num" "\$list_author"' || return 1
  # And the authoritative gate honours a waiver already granted, or the second
  # gate would skip everything the first one waved through.
  matches "$code" '^    if \[ "\$pin_waiver" -eq 0 \] && \[ -n "\$REQUIRE_LABEL" \]'
}

the_pin_waiver_is_off_by_default() {
  local code
  code=$(code_of "$1")
  matches "$code" '^PIN_BUMP_ACTOR="\$\{PIN_BUMP_ACTOR:-\}"'
}

passes_the_pin_waiver_to_the_driver() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      pin-bump-actor:' || return 1
  matches "$code" 'PIN_BUMP_ACTOR: \$\{\{ inputs.pin-bump-actor \}\}' || return 1
  matches "$code" 'PIN_BUMP_REPO: \$\{\{ inputs.pin-bump-repo \}\}'
}

skips_before_it_sleeps() {
  local code
  code=$(code_of "$1")
  # The authoritative gate, on the detail read's copy, still sits above the
  # mergeability retry loop — the only place in the pass that sleeps.
  before "$code" '",\$labels," != ' '^      sleep '
}

stops_walking_when_the_pass_runs_out_of_time() {
  local code
  code=$(code_of "$1")
  # Anchored to the WALK's own call site. Matching the bare name would let this
  # be satisfied by one of the other two deadline checks — the action loop's and
  # the batch's — and a walk that lost its deadline would still pass.
  # A head whose reads the fetch phase already holds is exempt, and only that.
  matches "$code" '^    if \[ -z "\$LANE_REPLAY" \] && lane_pass_expired "\$LANE_STARTED" "\$PASS_BUDGET" ' || return 1
  # Asked at the top of the candidate loop AND around the action loop: four
  # actions are four full walks, and a run killed after its last merge but
  # before the summary reports nothing about what it merged.
  [ "$(printf '%s\n' "$code" | grep -cE 'lane_pass_expired')" -ge 2 ] || return 1
  matches "$code" 'truncated_at=-1' || return 1
  matches "$code" '"\$truncated_at" -ge 0' || return 1
  matches "$code" '::warning::lane: pass truncated' || return 1
  # The counts, not just the fact. "Read 4 of 35" is what tells an operator
  # whether to raise the budget or close some pull requests.
  matches "$code" 'read \$read_count of \$total'
}

the_lane_runs_out_of_time_before_the_job_does() {
  local budget timeout
  budget=$(awk '/^      pass-budget-seconds:/{f=1} f&&/^ *default:/{print;exit}' "$1" | grep -oE '[0-9]+')
  timeout=$(grep -oE '^    timeout-minutes: [0-9]+' "$1" | grep -oE '[0-9]+' | head -1)
  [ -n "$budget" ] && [ -n "$timeout" ] || return 1
  # A margin, not merely "less than". The budget is checked BETWEEN candidates,
  # so the lane can overshoot it by however long one candidate takes, and it
  # still has to publish the summary and the queue issue afterwards. A budget
  # that only just fits inside the ceiling would be killed doing exactly that,
  # and a run that merges and then reports nothing is worse than one that
  # merges nothing.
  [ "$((budget + 120))" -le "$((timeout * 60))" ] || return 1
  local driver_default
  driver_default=$(grep -oE '^PASS_BUDGET="\$\{PASS_BUDGET:-[0-9]+\}"' "$DRIVER" | grep -oE '[0-9]+')
  [ -n "$driver_default" ] || return 1
  # The driver's own fallback is what applies when someone runs it by hand or
  # from a caller that predates the input, so it is held to the same ceiling.
  [ "$((driver_default + 120))" -le "$((timeout * 60))" ]
}

passes_the_pass_budget_to_the_driver() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      pass-budget-seconds:' || return 1
  matches "$code" 'PASS_BUDGET: \$\{\{ inputs.pass-budget-seconds \}\}'
}

fails_closed_on_an_unreadable_pull_request_list() {
  local code
  code=$(code_of "$1")
  # `gh api` writes the error body to stdout, so a list read that dropped its
  # exit status would hand back a JSON document and then — because that is not
  # five fields per record — either report a healthy quiet day or read garbage.
  matches "$code" '\|\| ! prs_raw="\$\(lane_snapshot "\$LANE_SNAP" 2>"\$list_err"\)"; then$' || return 1
  matches "$code" '\$\{#pr_fields\[@\]\} % 6\)\) -ne 0' || return 1
  [ "$(printf '%s\n' "$code" | grep -cE 'LANE_FATAL=1')" -ge 4 ]
}

passes_the_status_issue_to_the_driver() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      status-issue:' || return 1
  matches "$code" 'STATUS_ISSUE: \$\{\{ inputs.status-issue \}\}'
}

# ---------------------------------------------------------------------------
# The join: the checks the caller names must be checks that exist
# ---------------------------------------------------------------------------
#
# A renamed CI job makes the lane count that check as MISSING, and the lane then
# declines every pull request in the repository — the safe direction, but a
# total stop discovered only after the rename merges. This is the check that
# turns it into a red job on the pull request that does the renaming.
required_checks_all_exist_in_ci() {
  local ci_names name
  ci_names="$(grep -E "^    name: " "$CI" | sed 's/^    name: //')"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    # `grep -c … >/dev/null`, never `grep -Fxq`: the quiet form exits on its
    # first match, the writer takes EPIPE, and pipefail then reports a pipeline
    # that FOUND its text as a failure.
    printf '%s\n' "$ci_names" | grep -cFx -- "$name" >/dev/null || return 1
  done < <(sed -n '/^      required-checks: |/,/^      [a-z-]*:/p' "$CALLER" |
    sed -e '1d' -e '$d' -e 's/^        //' | grep -v '^ *#' | grep -v '^$')
}

# A FAILED PASS IS FOLLOWED BY ONE MORE. The `recover` job runs only on a
# `failure` (never `cancelled`, an evicted pending pass), never after a pass
# that was itself dispatched (that is the loop guard), dispatches with the
# repository's token under a name the lane's steps never read, and probes the
# App's quota with a token it mints itself — never with a number the failed job
# read from `/rate_limit`, which is the number that was wrong.
recovers_a_failed_pass() {
  local code
  code=$(code_of "$1")
  matches "$code" '^  recover:$' || return 1
  matches "$code" '^    needs: \[lane\]$' || return 1
  matches "$code" "^    if: \\$\{\{ always\(\) && needs\.lane\.result == 'failure' && " || return 1
  matches "$code" "^    if: .* && github\\.event_name != 'workflow_dispatch' && " || return 1
  # The marker the recovery dispatch sets, and the event of a completed run that
  # a CI recover-workflow re-triggers the lane with: the loop guard's other arms.
  matches "$code" "^    if: .* && github\\.event\\.inputs\\.recovered != 'true' && " || return 1
  matches "$code" "^    if: .* && github\\.event\\.workflow_run\\.event != 'workflow_dispatch' && " || return 1
  # A pass a fork's CI completion woke (the lane job lets that through, #1524)
  # must not hold the repo-wide group for the recover wait either. Null
  # head_repository compares unequal, so an absent field skips: fail closed.
  matches "$code" "^    if: .* && !\(github\.event_name == 'workflow_run' && github\.event\.workflow_run\.head_repository\.full_name != github\.repository\) && " || return 1
  # An outside contributor's draft/ready toggle must not hold the repo-wide group.
  matches "$code" "^    if: .* && !\\(github\\.event_name == 'pull_request_target' && github\\.event\\.pull_request\\.head\\.repo\\.full_name != github\\.repository\\) \\}\\}\$" || return 1
  matches "$code" '^      actions: write$' || return 1
  matches "$code" '^          DISPATCH_TOKEN: \$\{\{ github\.token \}\}$' || return 1
  matches "$code" '^          RECOVER_WORKFLOW: \$\{\{ inputs\.recover-workflow \}\}$' || return 1
  # The probe's token is minted IN the recover job: a token passed from the lane
  # job would be a job output, and GitHub masks a secret output to nothing.
  matches "$code" '^          APP_TOKEN: \$\{\{ steps\.token\.outputs\.token \}\}$' || return 1
  [ "$(printf '%s\n' "$code" | sed -n '/^  recover:$/,$p' | grep -c '^        uses: actions/create-github-app-token@[0-9a-f]\{40\} # v')" -eq 1 ] || return 1
  # The window the failed job used to read is gone, and nothing reads it.
  ! matches "$code" 'APP_RESET|app-reset|read-reset' || return 1
  matches "$code" '^        run: bash scripts/ci/merge-lane-recover\.sh dispatch$' || return 1
  matches "$code" '^        default: merge-lane-events\.yml$'
}

# The documented callers grant the dispatch, or every consumer who copies them
# gets a `recover` job that 403s on the one thing it is for.
documented_callers_grant_the_dispatch() {
  [ "$(grep -cE '^      actions: write$' "$1")" -ge 2 ] || return 1
  grep -qE 'must grant `actions: write`' "$1"
}

# The recovery script, run for real against a stand-in `curl` and `sleep`.
# The stand-in answers the App-token probes from `$STUB_DIR/probes`, one line
# per probe — `200`, `403 <reset-epoch>` (a rate-limit refusal, with that
# `x-ratelimit-reset` header) or `403plain` (a 403 that is not one) — and `200`
# once the list runs out. Prints `PASS <id>` / `FAIL <id>`.
recover_cases() { # <script>
  local s="$1" d now rc w
  d=$(mktemp -d)
  mkdir "$d/bin"
  printf '#!/bin/sh\necho "$1" >>"$STUB_DIR/slept"\n' >"$d/bin/sleep"
  cat >"$d/bin/curl" <<'STUB'
#!/usr/bin/env bash
out='' hdr='' url='' cfg='' answer=''
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [ "${args[i]}" = -o ] && out="${args[i+1]}"
  [ "${args[i]}" = -D ] && hdr="${args[i+1]}"
  url="${args[i]}"
done
printf '%s\n' "$*" >>"$STUB_DIR/curl"
# What arrives on stdin (`--config -`) is kept apart from argv.
[ -t 0 ] || cfg="$(cat)"
printf '%s\n' "$cfg" >>"$STUB_DIR/stdin"
[ -z "$hdr" ] || : >"$hdr"
case "$url" in
  */dispatches) : >"$out"; printf '%s' "${STUB_DISPATCH_CODE:-204}"; exit 0 ;;
  */repos/*) ;;
  *) printf 404; exit 0 ;;
esac
if [[ "$cfg" == *app-SECRET-77c1* ]] && [ -s "$STUB_DIR/probes" ]; then
  answer="$(head -n 1 "$STUB_DIR/probes")"
  tail -n +2 "$STUB_DIR/probes" >"$STUB_DIR/probes.next"
  mv "$STUB_DIR/probes.next" "$STUB_DIR/probes"
fi
case "$answer" in
  '403 '*)
    printf 'HTTP/2 403\r\nx-ratelimit-remaining: 0\r\nx-ratelimit-reset: %s\r\n\r\n' "${answer#403 }" >"$hdr"
    printf '{"message":"API rate limit exceeded for installation ID 1."}' >"$out"; printf 403 ;;
  403plain) printf '{"message":"Resource not accessible by integration"}' >"$out"; printf 403 ;;
  *) printf '{"name":"r","default_branch":"trunk"}' >"$out"; printf 200 ;;
esac
STUB
  chmod +x "$d/bin/sleep" "$d/bin/curl"
  rrun() { # <VAR=value>... — runs `dispatch` with those settings
    rm -f "$d/slept" "$d/curl" "$d/stdin"
    (
      export STUB_DIR="$d" PATH="$d/bin:$PATH" GITHUB_REPOSITORY=o/r \
        GITHUB_API_URL=https://api.test DISPATCH_TOKEN=tok-SECRET-9f3a \
        APP_TOKEN=app-SECRET-77c1 RECOVER_WORKFLOW=merge-lane-events.yml \
        DEFAULT_BRANCH=main STUB_DISPATCH_CODE=204
      for kv in "$@"; do export "${kv?}"; done
      bash "$s" dispatch
    ) >/dev/null 2>&1
  }
  probes() { printf '%s\n' "$@" >"$d/probes"; } # <answer>... — the next run's probe answers
  slept() { tr '\n' ' ' <"$d/slept" 2>/dev/null; }
  dispatched() { grep -c '/dispatches' "$d/curl" 2>/dev/null; }
  res() { if [ "$2" -eq 0 ]; then echo "PASS $1"; else echo "FAIL $1"; fi; }
  now=$(date -u +%s)

  # The quota answers at once: the floor, one probe, one dispatch.
  : >"$d/probes"; rrun; rc=$?
  [ "$rc" -eq 0 ] && [ "$(slept)" = '30 ' ] && [ "$(dispatched)" = 1 ] \
    && grep -q 'repos/o/r/actions/workflows/merge-lane-events.yml/dispatches' "$d/curl" \
    && grep -qF -- '-d {"ref":"main","inputs":{"recovered":"true"}}' "$d/curl"
  res recover-floor-then-one-dispatch $?

  # A refusal whose reset is an hour off is asked again every 60s — its header
  # can be as wrong as `/rate_limit` was — and the dispatch goes the moment a
  # probe answers.
  probes "403 $((now + 3600))" "403 $((now + 3600))" 200; rrun; rc=$?
  # The verdict is set by an `if`, never read back from `$?` after a test:
  # that `$?` is one stray command away from naming something else (SC2319,
  # which flags `v=$?` after a condition too).
  if [ "$rc" -eq 0 ] && [ "$(slept)" = '30 60 60 ' ] && [ "$(dispatched)" = 1 ]; then v=0; else v=1; fi
  res recover-reprobes-until-answered "$v"

  # A refusal whose own reset is sooner than the interval is waited out to it.
  probes "403 $((now + 10))" 200; rrun; rc=$?
  w=$(sed -n 2p "$d/slept" 2>/dev/null)
  if [ "$rc" -eq 0 ] && [ "${w:-0}" -ge 1 ] && [ "${w:-0}" -le 15 ] && [ "$(dispatched)" = 1 ]; then v=0; else v=1; fi
  res recover-follows-the-refusals-reset "$v"

  # Refused throughout: 900s in all, then the dispatch is made anyway.
  : >"$d/probes"
  for _ in $(seq 1 30); do echo "403 $((now + 3600))" >>"$d/probes"; done
  rrun; rc=$?
  if [ "$rc" -eq 0 ] && [ "$(awk '{t += $1} END {print t}' "$d/slept" 2>/dev/null)" = 900 ] && [ "$(dispatched)" = 1 ]; then v=0; else v=1; fi
  res recover-wait-is-capped "$v"

  # A refusal that is not a rate limit ends the wait: waiting would not change it.
  probes 403plain; rrun; rc=$?
  if [ "$rc" -eq 0 ] && [ "$(slept)" = '30 ' ] && [ "$(dispatched)" = 1 ]; then v=0; else v=1; fi
  res recover-other-refusal-ends-the-wait "$v"

  # An unset default branch is read: from the probe's own answer when it had
  # one, else with the repository's token after a wait that never got one.
  : >"$d/probes"; rrun DEFAULT_BRANCH=
  grep -qF -- '-d {"ref":"trunk","inputs":{"recovered":"true"}}' "$d/curl" \
    && [ "$(grep -c 'api.test/repos/o/r$' "$d/curl")" = 1 ]
  rc=$?
  : >"$d/probes"
  for _ in $(seq 1 30); do echo "403 $((now + 3600))" >>"$d/probes"; done
  rrun DEFAULT_BRANCH=
  [ "$rc" -eq 0 ] && grep -qF -- '-d {"ref":"trunk","inputs":{"recovered":"true"}}' "$d/curl"
  res recover-reads-the-default-branch $?

  : >"$d/probes"; rrun STUB_DISPATCH_CODE=403; rc=$?
  [ "$rc" -ne 0 ]
  res recover-refusal-is-red $?

  rrun 'RECOVER_WORKFLOW=../x.yml'; rc=$?
  [ "$rc" -ne 0 ] && [ ! -e "$d/curl" ]
  res recover-workflow-name-checked $?

  rrun APP_TOKEN=; rc=$?
  [ "$rc" -ne 0 ] && [ ! -e "$d/curl" ]
  res recover-needs-the-app-token $?

  # Both tokens reach curl on stdin, never in argv where `ps` shows them; the
  # probe asks with the App's, the dispatch writes with the repository's.
  : >"$d/probes"; rrun
  ! grep -qF -- SECRET "$d/curl" \
    && [ "$(grep -m1 'Authorization' "$d/stdin")" = 'header = "Authorization: Bearer app-SECRET-77c1"' ] \
    && [ "$(grep 'Authorization' "$d/stdin" | tail -n 1)" = 'header = "Authorization: Bearer tok-SECRET-9f3a"' ]
  res recover-tokens-not-in-argv $?

  rm -rf "$d"
}

# <description> <sed-program> <id> — the mutated recovery script must FAIL <id>.
recover_mutant() {
  local desc="$1" prog="$2" id="$3" tmp out
  tmp=$(mktemp)
  if ! sed "$prog" "$RECOVER" >"$tmp" 2>/dev/null; then
    bad "the mutation program is not valid sed, so it asserts nothing: $desc"
  elif cmp -s "$tmp" "$RECOVER"; then
    bad "mutation changed nothing, so it asserts nothing: $desc"
  else
    out=$(recover_cases "$tmp")
    if [ "$(printf '%s\n' "$out" | grep -cxF -- "FAIL $id")" -eq 1 ]; then ok; else bad "mutation not detected by '$id': $desc"; fi
  fi
  rm -f "$tmp"
}

check() { # <predicate> <file> <description>
  if "$1" "$2"; then ok; else bad "$3"; fi
}

# THE DOCUMENTED EXAMPLE MUST CARRY EXACTLY ONE PIN.
#
# This used to assert that two shas AGREED: a `uses:` pin, and an
# `implementation-ref` input repeating it eight lines below, because a reusable
# workflow's `actions/checkout` clones the CALLER and the lane had to be told
# where its own driver lived. Two shas that must agree is a rule someone has to
# keep, and Dependabot cannot keep it — it rewrites a `uses:` line and cannot
# see an input value, so an automatic update moved the workflow and left the
# driver on the previous release.
#
# The workflow now resolves the ref from the caller's own `uses:` line (#1555),
# the commit it was called at, so the second sha is not merely unnecessary — a
# consumer who copies one out of an old example reintroduces the skew by hand.
# The gate is therefore the opposite of the old one: the example pins the
# `uses:` line and says nothing else.
documented_example_carries_one_pin() {
  local doc="$1"
  grep -qE 'merge-lane\.yml@[0-9a-f]{40}' "$doc" || return 1
  ! grep -qE '^ *implementation-ref: [0-9a-f]{40}' "$doc"
}

# THE EXAMPLE MUST PASS THE GATES THE FLEET ALREADY RUNS.
#
# The cutover shipped a caller that three of this fleet's own vendored gates
# reject, and nobody found out until the first ordinary pull request in a
# consumer — because the cutover itself landed by admin merge, which is exactly
# the path that skips them. Thirteen repositories then needed the same two
# additions by hand.
#
# `check-workflow-concurrency.sh` requires a top-level `concurrency:`, and a
# constant group key on a scheduled workflow requires the serialization marker.
# `check-runner-policy.sh` RUNNER7 requires a `remote-reusable-allowed` marker
# naming this callee, because it cannot read across the repository boundary.
# Neither is optional and neither is discoverable from the callee, so the
# example is where a consumer learns them — and this is the check that keeps
# them there. It runs on a pull request, which the gates it stands in for
# cannot do from this repository.
documented_example_survives_the_consumer_gates() {
  local doc="$1"
  grep -qE '^concurrency:' "$doc" || return 1
  grep -qE '^ *# concurrency-serialization: intentional[[:space:]]*[—-]' "$doc" || return 1
  grep -qE '^ *# remote-reusable-allowed\(Dima-Spectorr/ci-runner-infra/\.github/workflows/merge-lane\.yml, #' "$doc"
}

# A required check that SKIPPED is satisfied, and never silently. GitHub's own
# branch protection counts it that way and so did Mergify, so a lane that reads
# it as red is stricter than every gate around it — and holds a one-file docs
# change nothing could have broken, with GitHub itself reporting mergeable. The
# names are logged, because a job that skipped on a broken `if:` must stay
# visible; absorbing it is the risk this arm carries.
counts_a_skipped_requirement_as_passing() {
  local code
  code=$(code_of "$1")
  matches "$code" 'were_skipped\+=\("\$name"\)' || return 1
  matches "$code" 'required and SKIPPED, counted as passing' || return 1
  # `neutral` still is not a pass: a check that ran and declined to judge said
  # something different from one that never had to run.
  ! matches "$code" 'neutral \| skipped\)'
}

# The label gate is the only line in the example whose FAILURE MODE IS SILENCE.
# `${{ vars.X }}` renders as an empty string when the variable is unset,
# mistyped, or cleared later by someone tidying settings — and empty means "no
# label required", so the bare form arms the lane against the whole backlog it
# was added to hold back, with nothing red anywhere. A consumer copies this
# example; the example must carry the fallback.
documented_label_gate_fails_closed() {
  local doc="$1"
  grep -qE "require-label: \\\$\{\{ vars\.MERGE_LANE_REQUIRE_LABEL \|\| '[^']+' \}\}" "$doc" || return 1
  ! grep -qE "require-label: \\\$\{\{ vars\.MERGE_LANE_REQUIRE_LABEL \}\}" "$doc"
}

# An Actions expression is parsed wherever it appears in the workflow file —
# INCLUDING inside an input's `description:`, where `vars` is not in scope. The
# result is "Unrecognized named-value", a startup failure: no jobs, no log, and
# nothing on the run to read. Measured 2026-08-25: documenting the label gate's
# fallback inline took every lane run in this repository down for an hour, and
# it looked like an outage rather than a syntax error. The header carries prose;
# the copyable line lives in `docs/merge-lane.md`, which is inert.
declares_its_inputs_without_a_live_expression() {
  local header
  header=$(awk '/^jobs:/ { exit } { print }' "$1")
  ! matches "$header" '\$\{\{'
}

# THE BATCH IS A CONSEQUENCE OF THE BASE, NOT A SPEED SETTING.
#
# Acting on several candidates from one reading of the world is only sound
# where a merge cannot invalidate the other verdicts — a base that does not
# require a branch to be up to date. On a strict base every `behind_by` in the
# pass is stale the moment something merges, and a batch there would merge
# against facts that no longer hold. So the widened budget has to stay welded
# to `LANE_STRICT`; an unguarded `batch=` is the whole defect.
#
# The decision itself is `lane_batch_size`, exercised case by case in the
# decision selftest. What is asserted here is that the driver hands it BOTH
# facts — the strictness and whether the base is red (#1443) — since dropping
# either argument turns its guard off without touching the function.
batches_only_when_the_base_allows_it() {
  matches "$(code_of "$1")" '^  batch="\$\(lane_batch_size "\$LANE_STRICT" "\$MAX_ACTIONS" "\$acted" "\$LANE_BASE_RED"\)"$'
}

# The batch is optional work; the pass deadline is not. A pass that ran out of
# time still takes its FIRST action -- that is the deadline's own design, the
# best candidate it managed to read -- but spending the job's remaining
# publishing headroom on a fifth merge costs the queue snapshot and the
# annotation that explain why the pass was short.
stops_batching_at_the_pass_deadline() {
  matches "$(code_of "$1")" '^      if lane_pass_expired "\$LANE_STARTED" "\$PASS_BUDGET" '
}

# A refused merge means the world moved — most often that this pass's own
# earlier merge left the next candidate conflicting. Carrying on down the
# ranking after a refusal is how a batch turns into a sequence of guesses.
#
# Exit 2 is the one refusal that does NOT mean the world moved: the App lacks a
# permission on the files this pull request touches, which says nothing about
# any other candidate. That one is skipped so it cannot starve the backlog —
# but it must still be an EXCEPTION, spelled out, or the general case silently
# becomes "carry on".
ends_the_batch_on_a_refusal() {
  local code
  code=$(code_of "$1")
  matches "$code" '^    lane_take_action .* \|\| take_rc=\$\?$' || return 1
  matches "$code" '^      \[ "\$take_rc" -eq 2 \] \|\| break$'
}

# A REFUSAL THE LANE CANNOT EXPLAIN COSTS HOURS. The old annotation guessed —
# "head moved, or the branch became unmergeable" — while gh's stderr, carrying
# the actual HTTP 403, went to the log unread. An operator who then checks the
# pull request finds it mergeable and clean and has nowhere left to look.
quotes_what_github_actually_said() {
  local code
  code=$(code_of "$1")
  # The error is captured off the call, not discarded. Asserted in two pieces
  # because the call is line-continued and `matches` reads a line at a time.
  matches "$code" '^      if merge_err="\$\(gh api -X PUT ' || return 1
  matches "$code" '^      if update_err="\$\(gh api -X PUT ' || return 1
  # Three: the merge, the update, and the merged-result check's update (#1820).
  [ "$(printf '%s\n' "$code" | grep -c -- '--silent 2>&1)"')" = 3 ] || return 1
  # …and reaches the annotation.
  matches "$code" 'GitHub said: \$err'
}

# The fleet's pull requests are overwhelmingly workflow pull requests, and a
# GitHub App may not touch `.github/workflows/**` without the `workflows`
# permission. Reported as the generic "head moved" this is undiagnosable; and
# because such a pull request is refused identically on every pass, one of them
# at the head of the ranking holds the entire repository. It is named, and it
# does not end the batch.
names_the_workflows_permission_refusal() {
  local code
  code=$(code_of "$1")
  matches "$code" "^    \*'workflows'\*permission\*)\$" || return 1
  matches "$code" '^      return 2$'
}

# A run that logs ten `merge:ready` lines and then `done, 0 action(s)` with no
# other line sends an operator to pull requests that are clean, with nowhere
# left to look (entity-platform, 2026-11-13). Every `merge` the batch did not
# reach gets a line saying why, written once the loop has stopped.
logs_every_unacted_merge() {
  local code
  code=$(code_of "$1")
  matches "$code" '^lane_log_unacted\(\) \{$' || return 1
  matches "$code" '^  lane_log_unacted "\$ranked" "\$handled" "\$stop_reason"$'
}

# Measured on a consumer's run 35428114193: the merge API refused a
# `merge:ready` candidate with a 405, "Required status check \"CI summary
# (rollup)\" is expected." — a disagreement between the lane's own read and
# GitHub's ruleset about that ONE pull request's head, not a fact about the
# base or any other candidate. Reported as the generic "head moved" this ends
# the batch on every pass, so this one refused candidate — sitting oldest and
# therefore first in the ranking — starves every ready pull request behind it.
# Measured: PR #1422 sat green-but-unmerged for 47 minutes because of exactly
# this. It must be named and skipped, not merged and not counted.
names_the_required_status_check_refusal() {
  local code
  code=$(code_of "$1")
  # Both of GitHub's wordings, on the one arm: a single name, or a count
  # ("3 of 4 required status checks are expected." — entity-platform,
  # 2026-11-13, which ended every pass for over an hour).
  matches "$code" "^    \*'Required status check'\*'is expected'\*[|]\*'required status checks are expected'\*)\$" || return 1
  matches "$code" '^      return 2$' || return 1
  # And it must not fail silently on the pull request itself — an Action log
  # rotates out of easy reach; the comment is what the author and an operator
  # both see without going and finding this run.
  matches "$code" 'already_commented_refusal "\$num" "\$sha"' || return 1
  matches "$code" 'refused_marker "\$sha"'
}

# Measured on a consumer 2026-09-30: a green dispatched re-run over a failed
# pull-request run made the lane read `ci` green while the ruleset read it
# failing; the 405 "Required status check \"ci\" is failing." fell to the
# default arm and ended every pass behind one candidate for ~45 minutes.
names_the_failing_status_check_refusal() {
  local code
  code=$(code_of "$1")
  matches "$code" "^    \*'Required status check'\*'is failing'\*)\$" || return 1
  matches "$code" '^      return 2$' || return 1
  matches "$code" 'already_commented_refusal "\$num" "\$sha"'
}

# Measured on a consumer's run 36408270569 (lane v5.107.1): the merge API refused
# #21400 with "Repository rule violations found  Waiting on code owner review
# from <owner>." — a review requirement on that ONE pull request, which the
# lane's check-based read cannot see. Reported as the generic "head moved" it
# ended the batch on every pass, and nothing merged for 2.5 hours behind it.
names_the_review_refusal() {
  local code
  code=$(code_of "$1")
  matches "$code" "^    \*'code owner review'\*\|\*'approving review'\*\|\*'conversation must be resolved'\*\)\$" || return 1
  matches "$code" 'lane_comment_refusal_once "\$num" "\$sha" "\$err"'
}

# "Not asked" and "up to date" are different facts. The verdict does not care —
# it never reads `behind` on a non-strict base — but the queue table is what an
# operator reads to decide whether the lane is working, and a column of zeroes
# it never measured is a table that lies.
says_when_it_did_not_ask_how_far_behind() {
  local code
  code=$(code_of "$1")
  matches "$code" "^      behind_cell='n/a'$" || return 1
  matches "$code" '^    if \[ "\$LANE_STRICT" = "0" \]; then$'
}

# The one risk a non-strict base carries that the merge API will not refuse on
# the lane's behalf: two pull requests, each green alone, broken together. The
# lane cannot prevent it without rebuilding every branch on every merge -- which
# is what a strict base is, and what the repository declined -- so instead it
# refuses to keep merging onto a base whose own required checks are failing.
halts_when_the_base_itself_is_red() {
  local code
  code=$(code_of "$1")
  matches "$code" '^  if lane_base_is_broken "\$base_sha"; then$' || return 1
  matches "$code" '^    LANE_HALT_REASON=' || return 1
  # Above the walk. Below it the gate still works, but a halted pass would first
  # spend a call per open pull request reaching a verdict it will not act on.
  local halt_line walk_line
  halt_line=$(grep -n '^  if lane_base_is_broken ' "$1" | head -n1 | cut -d: -f1)
  # The OPEN-LIST read specifically. `repos/$R/pulls` alone also matches the
  # per-pull-request reads — `/pulls/<n>/reviews`, `/pulls/<n>/files` — and the
  # first of those to appear in the file would be compared instead, which
  # answers a different question and can only answer it by accident.
  walk_line=$(grep -n 'prs_raw="$(lane_snapshot ' "$1" | head -n1 | cut -d: -f1)
  [ -n "$halt_line" ] && [ -n "$walk_line" ] && [ "$halt_line" -lt "$walk_line" ]
}

# FAILS OPEN, and that direction is the load-bearing part. Most repositories run
# their required checks on `pull_request` only, so every one of them is ABSENT on
# the base tip forever; a gate that halted on a missing or pending check would
# stop the lane in every repository in the fleet the day it shipped. Only a
# definite failure counts.
only_a_definite_failure_halts_the_lane() {
  matches "$(code_of "$1")" '^  \[ "\$\{failed:-0\}" -gt 0 \]$'
}

# A halted pass returns before it reads a single pull request, so it renders no
# rows -- which is byte-for-byte what a base with nothing open renders. Without
# the reason on the snapshot, the lane stopping and the lane having nothing to do
# are the same picture.
says_on_the_snapshot_that_it_halted() {
  local code
  code=$(code_of "$1")
  matches "$code" '^    printf .> \*\*Halted\.\*\* ' || return 1
  matches "$code" '^      printf ._The open list was not read on this pass\._'
}

# A RED BASE ADMITS ITS OWN FIX, AND NOTHING ELSE (#1443).
#
# A consumer, 2026-09-30: the base went red, the hotfix was green on all six
# required checks, and the lane refused it for two hours because the base was
# red. The admission itself is `lane_base_fix_verdict` and `lane_batch_size`,
# tested case by case in the decision selftest; these assert the driver wires
# them so that a red base cannot quietly become a green one.
#
# The failing set is the base-health read's own record, and an empty one halts
# exactly as before: "passes what fails on the base" is vacuous against nothing.
retries_a_red_base_once() { # #1529
  local code
  code=$(code_of "$1")
  matches "$code" '^    lane_base_rerun_failed "\$base_sha"$' || return 1
  matches "$code" '^    if \[ "\$attempt" = 2 \] && \{ \[ -z "\$step" \] \|\| grep -qiE ' || return 1
  matches "$code" '^    elif \[ "\$attempt" != 1 \]; then$' || return 1
  matches "$code" 'GH_TOKEN="\$LANE_RERUN_TOKEN" gh api -X POST "repos/\$R/actions/runs/\$id/rerun-failed-jobs"'
}

lane_job_reruns_with_its_own_token() { # #1529
  matches "$(code_of "$1")" '^          LANE_RERUN_TOKEN: \$\{\{ github\.token \}\}$' || return 1
  # The lane job itself, not only recover, holds the one Actions write.
  awk '/^  lane:/{l=1} /^  recover:/{l=0} l && /^      actions: write$/{f=1} END{exit !f}' "$1"
}

names_what_is_failing_on_a_red_base() {
  local code
  code=$(code_of "$1")
  matches "$code" "^    mapfile -t LANE_BASE_FAILING < <\(sed -n 's/\^failed //p' \"\\\$LANE_BASE_STATES\"\)$" || return 1
  matches "$code" '^    if \[ "\$\{#LANE_BASE_FAILING\[@\]\}" -eq 0 \]; then$'
}

# Every candidate's verdict passes through the admission once the base is red.
admits_only_the_base_fix_on_a_red_base() {
  matches "$(code_of "$1")" '^      verdict="\$\(lane_base_fix_verdict "\$verdict" "\$red_behind" "\$fixed" "\$\{#LANE_BASE_FAILING\[@\]\}"\)"$'
}

# The candidate's own check read records its per-name states on a red base, and
# only there — the fix test needs them, nothing else does.
records_the_head_states_on_a_red_base() {
  matches "$(code_of "$1")" '^    counts="\$\(LANE_STATE_SINK="\$\{LANE_BASE_RED:\+\$head_states\}" check_counts "\$sha"\)"$'
}

# "Contains the red tip" on a non-strict base is asked of the red SHA. The
# branch name may have moved since the pass read it, and a candidate built on
# the newer tip was not tested against the one that is red.
compares_the_fix_against_the_red_tip() {
  matches "$(code_of "$1")" "^          red_behind=\"\\\$\(gh api \"repos/\\\$R/compare/\\\$base_sha\.\.\.\\\$sha\" "
}

# A skipped check has not shown the break is gone; only a pass counts.
only_a_pass_counts_as_fixing_the_base() {
  matches "$(code_of "$1")" '^    \[ "\$\{seen\[\$name\]:-\}" = "success" \] && passed='
}

# A PUSH-ONLY BASE-HEALTH CHECK IS STOOD IN FOR BY THE REQUIRED CHECKS (#1482).
# A consumer, lane run 37278255198: `main-health` never runs on a pull request,
# so `#23682 wait:base-red fixes=0/1` with every required check green and the
# repository frozen. The counting rule is `lane_base_fix_count`, tested case by
# case in the decision selftest; these assert the driver reads the base's
# failing REQUIRED checks when a failing name is outside the required list, and
# hands them to the count.
reads_the_required_checks_behind_a_push_only_failure() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      if ! lane_name_in "\$name" "\$\{REQUIRED\[@\]\}"; then$' || return 1
  matches "$code" '^        lane_base_read_required_failing "\$base_sha"$' || return 1
  matches "$code" '^  lane_record_states_of "\$1" "\$states" "\$\{REQUIRED\[@\]\}"$' || return 1
  matches "$code" '^  local BASE_TIP_READ=1 LANE_BASE_DIAG=.*$'
}
hands_the_required_failures_to_the_count() {
  local code
  code=$(code_of "$1")
  matches "$code" '^  lane_base_fix_count "\$states" ' || return 1
  matches "$code" '^    "\$\(printf .%s\\n. "\$\{LANE_BASE_REQ_FAILING\[@\]\}"\)" '
}
# The stand-in only for a name the head has no check-run of, and never for a
# required one.
stands_in_only_for_an_absent_non_required_check() {
  matches "$(code_of "$1")" '^    if \[ "\$\{seen\[\$name\]:-\}" = "absent" \] && \[ -z "\$\{req\[\$name\]\+x\}" \] && \[ "\$proxy" = "yes" \]; then$'
}

# Said at the merge, in the words an operator will search for.
announces_the_base_fix() {
  matches "$(code_of "$1")" '^      echo "::notice::lane: base is red; #\$action_num is green on .* — merging it as the base fix"$'
}

# The tip a base fix creates is seconds old and has not answered; a next pass
# on it could read `inert` and merge on. So the run ends after the fix.
ends_the_run_after_a_base_fix() {
  local code
  code=$(code_of "$1")
  matches "$code" '^    if \[ -n "\$LANE_BASE_RED" \]; then LANE_BASE_FIX_MERGED=1; fi$' || return 1
  matches "$code" '^    if \[ -n "\$LANE_BASE_FIX_MERGED" \]; then$'
}

# A PUSH-ONLY CHECK IS RUN ON THE FIX WHEN NOTHING CAN STAND IN (#1830, #1761).
# The decision is `lane_base_dispatch_verdict`, tested case by case in the
# decision selftest, and the function's behaviour is run against a stub `gh`
# below; these assert the walk wires it in, from the deciding walk only, with
# the run's own token, and once a pass.
runs_the_push_only_check_on_the_fix() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      if \[ "\$\{verdict#wait:base-red fixes=\}" != "\$verdict" \]; then$' || return 1
  matches "$code" '^        lane_base_dispatch_fix "\$num" "\$sha" "\$head_states" "\$pre_verdict" "\$red_behind" "\$base_sha"$' || return 1
  matches "$code" '^      local red_behind="\$behind" fixed=0 pre_verdict="\$verdict"$'
}
# THE FULL TIER AT MERGE TIME (#1839). The decision is `lane_full_verdict` and
# the gate's behaviour is run against a stub `gh` below; these assert the walk
# and the counts are wired to it, and the callee hands both inputs through.
gates_the_merge_on_the_full_check() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      lane_full_gate "\$num" "\$sha" "\$verdict" "\$full_states" "\$age"$' || return 1
  matches "$code" '^      verdict="\$LANE_FULL_VERDICT"$' || return 1
  matches "$code" '^    if \[ -n "\$FULL_CHECK" \]; then$'
}
reads_the_full_check_with_the_required_ones() {
  local code
  code=$(code_of "$1")
  matches "$code" '^  for name in "\$\{REQUIRED\[@\]\}" \$\{LANE_FULL_SINK:\+"\$FULL_CHECK"\}; do$' || return 1
  matches "$code" '^      LANE_FULL_SINK="\$full_states"$'
}
never_counts_the_full_check_as_required() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      printf .%s %s\\n. "\$full_bucket" "\$name" >>"\$LANE_FULL_SINK"$' || return 1
  matches "$code" '^    if \[ "\$_n" = "\$FULL_CHECK" \]; then$' || return 1
  printf '%s\n' "$code" | grep -A1 '>>"\$LANE_FULL_SINK"$' | grep -cx '      continue' >/dev/null
}
hands_the_full_tier_inputs_through() {
  local code
  code=$(code_of "$1")
  matches "$code" '^          FULL_CHECK: \$\{\{ inputs\.full-check \}\}$' || return 1
  matches "$code" '^          FULL_WORKFLOW: \$\{\{ inputs\.full-workflow \}\}$'
}
# F2 (#1840 review): an unusable full-workflow stops the lane, as #1839 did; a
# full-batch-max without a full-check only turns batching off.
full_tier_config_guards() {
  local code
  code=$(code_of "$1")
  printf '%s\n' "$code" | grep -A1 '^  echo "::error::full-check is ' | grep -cx '  exit 1' >/dev/null || return 1
  ! printf '%s\n' "$code" | sed -n '/^if \[ "\$FULL_BATCH_MAX" -gt 0 \] && \[ -z "\$FULL_CHECK" \]; then$/,/^fi$/p' | grep -c 'exit' >/dev/null
}
hands_the_full_batch_max_through() {
  local code
  code=$(code_of "$1")
  matches "$code" '^          FULL_BATCH_MAX: \$\{\{ inputs\.full-batch-max \}\}$' || return 1
  printf '%s\n' "$code" | sed -n '/^      full-batch-max:$/,/^        type: number$/p' | grep -cx '        default: 0' >/dev/null
}
# #1838: `full-min-base` reaches the driver, off by default; a value that is
# not a sha is logged and IGNORED — never a stopped lane, never a held queue.
hands_the_full_min_base_through() {
  local code
  code=$(code_of "$1")
  matches "$code" '^          FULL_MIN_BASE: \$\{\{ inputs\.full-min-base \}\}$' || return 1
  printf '%s\n' "$code" | sed -n '/^      full-min-base:$/,/^        type: string$/p' | grep -cx "        default: ''" >/dev/null
}
full_min_base_config_guard() {
  local code block
  code=$(code_of "$1")
  block="$(printf '%s\n' "$code" | sed -n '/^if \[ "\$FULL_MIN_BASE" = invalid \]; then$/,/^fi$/p')"
  matches "$block" "^  FULL_MIN_BASE=''$" || return 1
  ! matches "$block" 'exit'
}
dispatches_only_from_the_deciding_walk() {
  matches "$(code_of "$1")" '^  \[ "\$LANE_WALK_ROLE" = decide \] \|\| return 0$'
}
dispatches_with_the_run_token() {
  matches "$(code_of "$1")" "GH_TOKEN=\"\\\$LANE_RERUN_TOKEN\" LANE_SNAP='' LANE_REPLAY='' gh api -X POST \"repos/\\\$R/actions/workflows/\\\$wf/dispatches\" -f ref=\"\\\$ref\""
}
dispatches_once_a_pass() {
  matches "$(code_of "$1")" "^  LANE_BASE_DISPATCH_SPENT=''$"
}

# THE BASE-HEALTH GATE READS ITS OWN LIST, AND FALLS BACK TO THE STRICT ONE.
# `BASE_HEALTH_CHECKS` exists so a repository whose required suite takes half an
# hour can arm the gate against a cheap post-merge job instead. Two things have
# to hold for that not to be a quiet ungating: an unset value must fall back to
# `REQUIRED` rather than to nothing -- an empty list would make `check_counts`
# count zero failures and the gate would pass on a base that is on fire -- and
# the shadowing must be LOCAL to `lane_base_is_broken`, or every merge after the
# first pass would be gated on the cheap list too.
reads_its_own_list_on_the_base_tip() {
  local code
  code=$(code_of "$1")
  matches "$code" '^mapfile -t BASE_HEALTH < ' || return 1
  matches "$code" '^  local -a REQUIRED=\("\$\{BASE_HEALTH\[@\]\}"\)$'
}

falls_back_to_the_required_list() {
  local code
  code=$(code_of "$1")
  matches "$code" '^if \[ "\$\{#BASE_HEALTH\[@\]\}" -eq 0 \]; then$' || return 1
  matches "$code" '^  BASE_HEALTH=\("\$\{REQUIRED\[@\]\}"\)$'
}

# The shadow has to sit inside the function. At file scope it would replace the
# merge path's own list, and the lane would merge on whatever cheap subset the
# base-health gate was pointed at -- the exact ungating invariant B exists to
# prevent, arriving through the input added to make the gate affordable.
scopes_the_shadow_to_the_gate() {
  local shadow_line fn_start fn_end
  shadow_line=$(grep -n '^  local -a REQUIRED=("${BASE_HEALTH\[@\]}")' "$1" | head -n1 | cut -d: -f1)
  fn_start=$(grep -n '^lane_base_is_broken() {' "$1" | head -n1 | cut -d: -f1)
  fn_end=$(grep -n '^one_pass() {' "$1" | head -n1 | cut -d: -f1)
  [ -n "$shadow_line" ] && [ -n "$fn_start" ] && [ -n "$fn_end" ] \
    && [ "$shadow_line" -gt "$fn_start" ] && [ "$shadow_line" -lt "$fn_end" ]
}

# The workflow has to hand the driver the value, or the input is decoration and
# every repository that sets it silently keeps the strict list.
passes_the_base_health_list_to_the_driver() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      base-health-checks:$' || return 1
  matches "$code" '^          BASE_HEALTH_CHECKS: \$\{\{ inputs\.base-health-checks \}\}$'
}

# A cancelled required check has to mean two different things in the two places
# it is read, and getting that wrong wedges the lane on a healthy base. The job
# that answers the base-health question is keyed on a constant concurrency group
# with cancel-in-progress -- the only shape that answers for the CURRENT tip --
# so the next merge cancels it, and a cancelled run counted as red would halt
# every pass on a repository with nothing wrong with it.
reads_a_cancelled_base_check_as_unanswered() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      cancelled | stale)$' || return 1
  matches "$code" '^        if \[ "\$\{BASE_TIP_READ:-0\}" = "1" \]; then$' || return 1
  matches "$code" '^          pending=\$\(\(pending \+ 1\)\)$' || return 1
  # And the OTHER arm, which is the half that must not be lost: on the merge
  # path a cancelled required check is still a check that did not pass.
  matches "$code" '^          failed=\$\(\(failed \+ 1\)\)$'
}

# `BASE_TIP_READ` is set in exactly one place. Set anywhere else -- at file
# scope, or on the merge path -- and a cancelled required check stops blocking
# the merge it should block.
sets_the_base_tip_handle_only_in_the_gate() {
  local set_line fn_start fn_end n
  n=$(grep -c '^  local BASE_TIP_READ=1$' "$1")
  [ "$n" = "1" ] || return 1
  grep -q '^BASE_TIP_READ=' "$1" && return 1
  set_line=$(grep -n '^  local BASE_TIP_READ=1$' "$1" | head -n1 | cut -d: -f1)
  fn_start=$(grep -n '^lane_base_is_broken() {' "$1" | head -n1 | cut -d: -f1)
  fn_end=$(grep -n '^one_pass() {' "$1" | head -n1 | cut -d: -f1)
  [ -n "$set_line" ] && [ -n "$fn_start" ] && [ -n "$fn_end" ] \
    && [ "$set_line" -gt "$fn_start" ] && [ "$set_line" -lt "$fn_end" ]
}

# NOT RED IS NOT VOUCHED FOR, AND THE BATCH IS WHERE THAT BITES.
# The halt asks its question once, at the top of a pass, and a pass may then
# merge several pull requests. The first of them can turn the base red -- two
# branches green alone and broken together is precisely the case this gate
# exists for -- and the rest of the batch lands on it before any post-merge job
# has reported. So the tip is re-read between merges, and the batch stops unless
# it has answered green.
waits_for_the_tip_between_merges() {
  matches "$(code_of "$1")" '^        if ! lane_base_is_vouched "\$tip_now" "\$tip_at"; then$'
}

# And at the top of every pass as well, or the rule is undone by the loop around
# it: the run loop calls `one_pass` again immediately, and a lane run triggered
# seconds after another one's merge would walk straight past an unanswered tip.
waits_for_the_tip_at_the_top_of_a_pass() {
  matches "$(code_of "$1")" '^  if \[ -z "\$LANE_BASE_RED" \] \&\& ! lane_base_is_vouched "\$base_sha" "\$base_at"; then$'
}

# THE WAIT IS BOUNDED, AND THAT IS NOT A CONVENIENCE. The job answering for the
# tip is keyed to supersede its own runs, so on a busy base it is routinely
# cancelled before it reports -- `cancelled` is read as unanswered by design.
# A wait with no ceiling would stall the lane hardest exactly where it merges
# most, which is the failure mode the whole lane was built to end.
the_wait_for_an_answer_is_bounded() {
  local code
  code=$(code_of "$1")
  matches "$code" '^BASE_HEALTH_GRACE="\$\{BASE_HEALTH_GRACE:-900\}"$' || return 1
  matches "$code" '^  if \[ "\$age" -ge "\$BASE_HEALTH_GRACE" \]; then$' || return 1
  # And says so out loud when it gives up, because a lane that proceeds
  # unvouched every pass has a broken health job, not a small grace window.
  matches "$code" 'proceeding unvouched'
}

# AND THE CEILING ABOVE IS NOT ITSELF A BOUND ON THE WAIT, WHICH IS WHY THE
# WINDOW EXISTS. `age` is the TIP's age, so every merge that lands restarts the
# clock from zero: each wait expires correctly and the sequence never does.
# Measured on a consumer, where a 6-14 minute health job answers for a `main`
# that advances every 2-16 and the lane merged nothing for a working day.
#
# OFF UNLESS ASKED FOR, AND 0 MEANS OFF. Re-weighed and kept on 2026-11-05
# (#1705): on a quiet base the tip answers inside the grace, and that wait is
# what catches two pull requests green alone and broken together. The `-gt 0`
# guard is what makes 0 mean "only the tip's own answer counts".
the_staleness_window_is_off_by_default() {
  local code
  code=$(code_of "$1")
  matches "$code" '^BASE_HEALTH_MAX_STALENESS="\$\{BASE_HEALTH_MAX_STALENESS:-0\}"$' || return 1
  matches "$code" '\[ "\$BASE_HEALTH_MAX_STALENESS" -gt 0 \]'
}

# AND IT IS CLOSED FOR THE REST OF A RUN THAT HAS MERGED. The other half of this
# gate's job is stopping a batch piling onto a tip THE LANE ITSELF just made and
# nothing has vouched for -- one consumer's case, #3568 and #3556, green
# alone and broken together. An ancestor's answer predates that merge by
# definition, so letting it speak for the new tip would undo the batch gate
# through the window. Held on a RUN variable, not a pass one: the run loop
# starts the next pass immediately and a pass-scoped guard would be cleared by
# the iteration around it.
the_staleness_window_closes_after_the_lane_merges() {
  local code
  code=$(code_of "$1")
  matches "$code" '\[ -z "\$LANE_MERGED_THIS_RUN" \]' || return 1
  matches "$code" '^        LANE_MERGED_THIS_RUN=1$'
}

# A RED ANCESTOR IS AN ANSWER, NOT NOISE TO BE SEARCHED PAST. The walk stops at
# the first ancestor that answered either way. Continuing past a red one to find
# an older green one would turn the window into a licence to merge onto a base
# that is broken and has said so -- the single thing the whole gate exists to
# prevent, reached through the relaxation added to keep it usable.
a_red_ancestor_inside_the_window_halts_the_lane() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      broken\)$' || return 1
  # rc 1 out of the walk, and the caller must refuse on it rather than fall
  # through to the grace clock that would merge unvouched anyway.
  matches "$code" '^      1\) LANE_VOUCH_RED=1; return 1 ;;$'
}

# BOUNDED BY AGE AND BY HOPS, and both are load-bearing. Without the age test
# the "window" is the whole history and any green commit ever vouches for the
# tip. Without the hop cap a base nothing has answered for spends a pass at two
# paginated check reads per commit proving what the age test proves for free.
the_window_walk_is_bounded() {
  local code
  code=$(code_of "$1")
  matches "$code" '^    \[ "\$age" -lt "\$BASE_HEALTH_MAX_STALENESS" \] \|\| break$' || return 1
  matches "$code" '^    \[ "\$hops" -lt "\$BASE_HEALTH_MAX_HOPS" \] \|\| break$'
}

# THE NEWER-INCOMPLETE HOLD HAS A CEILING (#963). Without one, a same-app
# check_suite that never reaches `completed` -- GitHub's behaviour for a
# workflow whose trigger never schedules a job -- holds every required name of
# that app `pending` for as long as the head sha lives, with the ruleset itself
# satisfied the whole time. Unlike the base-health window this one is ON by
# default, because an unbounded hold wedges a repository rather than relaxing a
# gate; `0` is the opt-out.
the_newer_incomplete_hold_is_bounded() {
  local code
  code=$(code_of "$1")
  matches "$code" '^NEWER_INCOMPLETE_MAX_STALENESS="\$\{NEWER_INCOMPLETE_MAX_STALENESS:-3600\}"$' || return 1
  matches "$code" '\[ "\$NEWER_INCOMPLETE_MAX_STALENESS" -gt 0 \]' || return 1
  matches "$code" '\[ "\$hold_age" -ge "\$NEWER_INCOMPLETE_MAX_STALENESS" \]'
}

# AND THE ESCAPE CAN ONLY DECLINE THE DOWNGRADE. It sits INSIDE the branch that
# applies the hold, whose guard is a surviving `success`, so a `failure` from
# the authoritative suite (PR #1582), an `absent` and a genuine `pending` cannot
# reach it at all. The `state="pending"` it guards has to be on the ELSE arm:
# moved out beside the escape, or written as an assignment the escape merely
# skips past, the bound stops being a property of where the code sits.
the_bound_can_only_decline_the_downgrade() {
  local code arm
  code=$(code_of "$1")
  matches "$code" '^        if \{ \[ "\$state" = "success" \] \|\| \[ "\$state" = "skipped" \]; \} && \[ "\$auth_newer" = "true" \]; then$' || return 1
  # SLICED TO THE ESCAPE'S OWN ARM, NOT GREPPED OVER THE WHOLE FUNCTION. A bare
  # `else` and a bare `state="pending"` also occur in the superseded-suite arm
  # above, so assertions written on them alone stayed GREEN when the downgrade
  # at the end of THIS arm was deleted — review of #963 caught it, and it is
  # the wrong-arm failure this repository has recorded before. The slice runs
  # from the bound's own test to that `if`'s `fi`, so only the escape can
  # satisfy it.
  arm=$(printf '%s\n' "$code" \
    | sed -n '/\[ "\$hold_age" -ge "\$NEWER_INCOMPLETE_MAX_STALENESS" \]; then/,/^          fi$/p')
  matches "$arm" '^          else$' || return 1
  matches "$arm" '^            state="pending"$'
}

# AND IT IS MEASURED ON THE NEWEST SUITE STILL HOLDING, NOT THE OLDEST. The
# intuitive bound -- expire once the hold has lasted long enough -- walks past a
# suite created seconds ago the moment one ancient stuck sibling crosses the
# line, which is #955 again with a timer on it. An undated holder takes the slot
# with an empty timestamp so the age cannot be computed and the hold stands:
# unknown is not old, and expiring on an unreadable read is the unsafe
# direction.
the_bound_reads_the_newest_holding_suite() {
  local code
  code=$(code_of "$1")
  matches "$code" 'sort_by\(\[\.created_at, \.id\]\) \| \.\[-1\]\.created_at' || return 1
  matches "$code" 'if \(\$undated \| length\) > 0 then ""' || return 1
  matches "$code" '^          if \[ -n "\$auth_newer_at" \]; then$'
}

# AND IT SAYS SO. A silent escape rebuilds the defect the per-app authority
# produced -- a required check quietly stopping being consulted -- which is
# strictly worse than the 405 it replaces, because a 405 is at least loud. The
# annotation names the app, the check, the suite, its age and the bound, and it
# goes to STDERR because this function's stdout is its return value.
the_expired_hold_warns() {
  local code
  code=$(code_of "$1")
  matches "$code" '^            echo "::warning::lane: \$sha — check .\$name. is \$state and app .\$winner_app. has suite \$auth_newer_id still unfinished' || return 1
  matches "$code" 'past the \$\{NEWER_INCOMPLETE_MAX_STALENESS\}s bound.*" >&2$'
}

# The knob has to reach the driver, the same way the list and the grace do. A
# workflow input nothing reads is a repository that set the value, watched the
# lane go on halting, and has no way to tell which end is wrong.
passes_the_hold_bound_to_the_driver() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      newer-incomplete-max-staleness-seconds:$' || return 1
  matches "$code" '^          NEWER_INCOMPLETE_MAX_STALENESS: \$\{\{ inputs\.newer-incomplete-max-staleness-seconds \}\}$'
}

# The knob has to reach the driver, the same way the list and the grace do. A
# workflow input nothing reads is a repository that set the value, watched the
# lane go on halting, and has no way to tell which end is wrong.
passes_the_staleness_window_to_the_driver() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      base-health-max-staleness-seconds:$' || return 1
  matches "$code" '^          BASE_HEALTH_MAX_STALENESS: \$\{\{ inputs\.base-health-max-staleness-seconds \}\}$'
}

# The hop cap (#1668) must reach the driver, default to fifty so the clock and
# not the cap ends the walk (#1705), and refuse a value that would make the
# one-page history read silently short.
passes_the_hop_cap_to_the_driver() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      base-health-max-hops:$' || return 1
  matches "$code" '^          BASE_HEALTH_MAX_HOPS: \$\{\{ inputs\.base-health-max-hops \}\}$'
}

# THE WORKFLOW'S DEFAULTS ARE THE ONES THAT RUN. Every caller goes through the
# workflow, whose inputs always carry a value, so the driver's own `:-` default
# is never reached in production. A fleet default changed in only one of the
# two places is a change that did not ship -- read each input's `default:`.
input_default_of() { # <file> <input-name>
  awk -v k="      $2:" '$0 == k {f=1; next} f && /^      [a-z]/ {exit} f && /^        default:/ {sub(/^        default: */, ""); print; exit}' "$1"
}
the_callee_defaults_match_the_driver() {
  [ "$(input_default_of "$1" base-health-max-staleness-seconds)" = 0 ] || return 1
  [ "$(input_default_of "$1" base-health-max-hops)" = 50 ]
}

the_hop_cap_defaults_to_fifty_and_is_bounded() {
  local code
  code=$(code_of "$1")
  matches "$code" '^BASE_HEALTH_MAX_HOPS="\$\{BASE_HEALTH_MAX_HOPS:-50\}"$' || return 1
  matches "$code" '\[ "\$BASE_HEALTH_MAX_HOPS" -gt 50 \]' || return 1
  matches "$code" '\[ "\$BASE_HEALTH_MAX_HOPS" -lt 1 \]'
}

# ARMED-NESS IS READ FROM THE PASS TIP, NEVER FROM THE ONE A MERGE JUST MADE.
# Seconds after a merge the post-merge run does not exist yet, so its checks
# read as MISSING on the new tip -- identical to an unarmed repository, forever.
# Deciding it there would answer "nothing is watching" every single time, which
# turns the whole gate off precisely when it is needed.
decides_armed_ness_before_the_batch_moves_the_tip() {
  local set_line fn_start fn_end
  [ "$(grep -c '^  if \[ "\$LANE_BASE_VERDICT" = .inert. \]; then LANE_BASE_ARMED=..; else LANE_BASE_ARMED=1; fi$' "$1")" = "1" ] || return 1
  set_line=$(grep -n '^  if \[ "\$LANE_BASE_VERDICT" = .inert. \]; then LANE_BASE_ARMED=' "$1" | head -n1 | cut -d: -f1)
  fn_start=$(grep -n '^one_pass() {' "$1" | head -n1 | cut -d: -f1)
  fn_end=$(grep -n '^lane_take_action() {' "$1" | head -n1 | cut -d: -f1)
  [ -n "$set_line" ] && [ "$set_line" -gt "$fn_start" ] && [ "$set_line" -lt "$fn_end" ]
}

# An INERT base -- the fleet's ordinary state, and every repository nobody has
# armed -- must keep draining a batch without paying two API calls per merge to
# be told what the top of the pass already established.
costs_an_unarmed_base_nothing() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      if \[ -n "\$LANE_BASE_ARMED" \]; then$' || return 1
  matches "$code" '^  \[ -n "\$LANE_BASE_ARMED" \] \|\| return 0$'
}

# The four verdicts have to stay four. Collapsing `inert` and `unanswered` --
# they look identical to the halt, which is why the halt could afford one
# boolean -- is what makes an armed base look unarmed and reopens the whole gap.
tells_an_unanswered_tip_from_an_unwatched_one() {
  local code
  code=$(code_of "$1")
  matches "$code" "^    LANE_BASE_VERDICT='unanswered'\$" || return 1
  matches "$code" "^    LANE_BASE_VERDICT='inert'\$"
}

# ---------------------------------------------------------------------------
# The shared App quota. 2026-09-17: every lane in the fleet went blind on
# `API rate limit exceeded for installation`, and the largest spender was one
# repository paying four reads apiece for 27 drafts it could never merge.
# ---------------------------------------------------------------------------

# A draft is `skip:draft` whatever else is true, so it is decided from the list
# read, above the label gate (whose pin waiver pays a files read) and above the
# detail read.
skips_a_draft_before_it_spends_anything() {
  local code
  code=$(code_of "$1")
  matches "$code" '^    if \[ "\$draft" = "true" \]; then$' || return 1
  matches "$code" 'queue_row 9 "\$num" "\$list_title" skip:draft' || return 1
  before "$code" '^    if \[ "\$draft" = "true" \]; then$' '",\$list_labels," != ' || return 1
  before "$code" '^    if \[ "\$draft" = "true" \]; then$' 'mapfile -t detail_lines'
}

# A fork is refused from the list read too: above the label gate, so nothing
# admits it, and above everything that could put its head in a batch.
skips_a_fork_before_it_spends_anything() {
  local code
  code=$(code_of "$1")
  matches "$code" 'grep -qxF -- "\$num" "\$LANE_SNAP/forks"' || return 1
  matches "$code" '\[ ! -f "\$LANE_SNAP/forks" \] \|\| grep -qxF' || return 1
  matches "$code" 'queue_row 9 "\$num" "\$list_title" skip:fork' || return 1
  before "$code" 'grep -qxF -- "\$num" "\$LANE_SNAP/forks"' '",\$list_labels," != ' || return 1
  before "$code" 'grep -qxF -- "\$num" "\$LANE_SNAP/forks"' 'mapfile -t detail_lines'
}

# Every `gh api` goes through a counter that survives a subshell, and the run
# says what it spent — without that, an exhausted quota cannot be attributed.
counts_what_it_spends() {
  local code
  code=$(code_of "$1")
  matches "$code" '^LANE_CALLS="\$LANE_TMP/' || return 1
  matches "$code" '^gh\(\) \{$' || return 1
  matches "$code" 'printf \. >>"\$LANE_CALLS"' || return 1
  matches "$code" 'lane_gh_retry "\$@"' || return 1
  matches "$code" 'api-calls=' || return 1
  matches "$code" 'API call\(s\) spent by this run'
}

# Below the floor the pass does not start, and says so as a warning naming the
# quota — never a quiet "nothing actionable". The quota is read from the
# headers of the lane's own newest answer (#1543), never from `rate_limit`, and
# with no answer yet the guard holds rather than guessing.
stops_short_of_an_exhausted_quota() {
  local code
  code=$(code_of "$1")
  matches "$code" '^QUOTA_FLOOR="\$\{QUOTA_FLOOR:-500\}"' || return 1
  matches "$code" '^LANE_QUOTA="\$LANE_TMP/quota"$' || return 1
  matches "$code" '^  if ! lane_quota_allows "pass start"; then$' || return 1
  matches "$code" '::warning::lane: SKIPPED, not idle' || return 1
  matches "$code" 'lane_quota_verdict "\$remaining" "\$reset" "\$QUOTA_FLOOR"' || return 1
  matches "$code" 'hold:below-floor\)' || return 1
  before "$code" '^  if ! lane_quota_allows "pass start"; then$' '^  if one_pass; then$' || return 1
  matches "$code" 'quota at \$label: unknown' || return 1
  ! matches "$code" 'rate_limit'
}

# ONE GRAPHQL READ A PAGE ANSWERS THE WALK (#1541). The `gh` wrapper asks the
# snapshot before anything else — before a fetch job records and before the
# call is counted, so a served read is neither — and the two reads that exist
# to be fresh empty `LANE_SNAP` and go to the network. The snapshot is this
# pass's: replaced at the start of every pass, emptied when the list fails.
serves_the_walk_from_one_snapshot_a_pass() {
  local code
  code=$(code_of "$1")
  matches "$code" '^    if lane_snap_serve "\$@"; then return 0; fi$' || return 1
  before "$code" '^    if lane_snap_serve "\$@"; then return 0; fi$' '^    if \[ -n "\$LANE_RECORD" \]; then$' || return 1
  before "$code" '^    if lane_snap_serve "\$@"; then return 0; fi$' '^    printf \. >>"\$LANE_CALLS"$' || return 1
  matches "$code" '^  LANE_SNAP="\$LANE_TMP/snap"$' || return 1
  matches "$code" '^  rm -rf "\$LANE_SNAP"$' || return 1
  matches "$code" 'reread="\$\(LANE_SNAP='"''"' gh api "repos/\$R/pulls/\$num"' || return 1
  matches "$code" 'mapfile -t fresh < <\(LANE_SNAP='"''"' gh api "repos/\$R/pulls/\$action_num"'
}

# The open list is read from the graphql bucket, so a KNOWN graphql window under
# the floor holds the pass like the core one. An unknown one does not: it is
# never probed, and the list read that would tell is the pass itself.
holds_on_a_graphql_window_under_the_floor() {
  local code
  code=$(code_of "$1")
  matches "$code" '^  q="\$\(lane_quota graphql\)"$' || return 1
  matches "$code" '^  \[ -n "\$q" \] \|\| return 0$' || return 1
  matches "$code" '^  if \[ "\$verdict" = hold:below-floor \]; then$' || return 1
  matches "$code" '^  \[ "\$\{1:-\}" != graphql \] \|\| f="\$LANE_QUOTA.graphql"$'
}

passes_the_quota_floor_to_the_driver() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      quota-floor:' || return 1
  matches "$code" 'QUOTA_FLOOR: \$\{\{ inputs.quota-floor \}\}'
}

# A 403 from the exhausted quota is not a missing permission.
tells_a_rate_limit_from_a_missing_grant() {
  local code
  code=$(code_of "$1")
  matches "$code" "grep -qi 'rate limit' \"\\\$status_err\"" || return 1
  matches "$code" 'this is not a missing permission'
}

echo "merge-lane self-test:"
check waits_for_the_tip_between_merges "$DRIVER" "a batch keeps merging after the first merge without re-reading the base, so two pull requests that are green alone and broken together bury the rest of the backlog on top of the break"
check waits_for_the_tip_at_the_top_of_a_pass "$DRIVER" "only the batch waits for the tip to answer, so the run loop's next pass merges onto it anyway and the rule is undone by the loop around it"
check the_wait_for_an_answer_is_bounded "$DRIVER" "the lane waits for a base-health answer with no ceiling, so a health job cancelled by its own successor stalls the lane hardest on the busiest base"
check the_staleness_window_is_off_by_default "$DRIVER" "the staleness window is on for every repository by default, or 0 no longer turns it off, so armed bases get a relaxed base-health gate none of them asked for"
check the_staleness_window_closes_after_the_lane_merges "$DRIVER" "an ancestor's answer vouches for a tip the lane itself just created, which undoes the between-merges gate through the window and lets a batch pile onto a semantic conflict"
check a_red_ancestor_inside_the_window_halts_the_lane "$DRIVER" "the walk searches past a red ancestor for an older green one, so a base that is broken and has said so reads as vouched"
check the_window_walk_is_bounded "$DRIVER" "the ancestor walk is unbounded in age or in hops, so any green commit in history vouches for the tip, or a pass is spent at two check reads per commit proving nothing answered"
check passes_the_staleness_window_to_the_driver "$CALLEE" "the workflow declares the staleness window but never hands it to the driver, so a repository that sets it watches the lane go on halting with no way to tell which end is wrong"
check passes_the_hop_cap_to_the_driver "$CALLEE" "the workflow declares base-health-max-hops but never hands it to the driver, so a repository that raises it still stops at five and keeps halting"
check the_hop_cap_defaults_to_fifty_and_is_bounded "$DRIVER" "the hop cap fell below fifty so it ends the walk before the clock does, or accepts a value past the one-page history read, so the walk silently reads fewer commits than it was told to"
check the_callee_defaults_match_the_driver "$CALLEE" "the workflow's base-health-max-staleness-seconds or base-health-max-hops default is not 0/50, so the default the driver documents never reaches a caller"
check the_newer_incomplete_hold_is_bounded "$DRIVER" "the hold on a later unfinished suite of the same app has no ceiling, so one suite that never completes holds every required name of that app pending for as long as the head sha lives while the ruleset itself is satisfied"
check the_bound_can_only_decline_the_downgrade "$DRIVER" "the staleness escape sits outside the branch that only a surviving success reaches, so a bound meant to decline one downgrade can turn a red, absent or genuinely pending check into a pass"
check the_bound_reads_the_newest_holding_suite "$DRIVER" "the hold expires on the oldest holding suite or on a suite whose creation time could not be read, so a suite created seconds ago is walked past and the #955 405 comes back with a timer on it"
check the_expired_hold_warns "$DRIVER" "the hold expires silently, which is the per-app defect rebuilt — a required check quietly stopping being consulted, and strictly worse than the 405 it replaces because a 405 is at least loud"
check passes_the_hold_bound_to_the_driver "$CALLEE" "the workflow declares the hold bound but never hands it to the driver, so a repository whose jobs legitimately queue longer than the default has no way to raise it"
check decides_armed_ness_before_the_batch_moves_the_tip "$DRIVER" "armed-ness is decided against a tip a merge just created, where the post-merge run does not exist yet, so every armed base reads as unarmed and the gate is off when it matters"
check costs_an_unarmed_base_nothing "$DRIVER" "an inert base pays two API calls per merge to re-learn that nothing answers for it"
check tells_an_unanswered_tip_from_an_unwatched_one "$DRIVER" "'nobody is watching' and 'nobody has answered yet' collapse into one verdict, so an armed base reads as unarmed and the batch stacks onto an unvouched tip"
check reads_a_cancelled_base_check_as_unanswered "$DRIVER" "a cancelled check on the base tip counts as a failure, so the base-health gate halts every pass on a repository whose base is healthy and whose answering run was merely superseded"
check sets_the_base_tip_handle_only_in_the_gate "$DRIVER" "the base-tip reading mode is set outside the gate, so a cancelled required check stops blocking the merge it exists to block"
check declares_its_inputs_without_a_live_expression "$CALLEE" "an input description carries an Actions expression, and one naming vars fails the whole workflow at startup with no jobs and no log to read"
check documented_label_gate_fails_closed "$DOC" "the documented label gate is wired bare to a variable, so a consumer copying it gets a lane that merges its entire backlog the moment the variable is unset, mistyped or cleared"
check documented_example_carries_one_pin "$DOC" "the documented example still sets implementation-ref to a sha, so a consumer copying it reintroduces a second pin Dependabot cannot keep in step with the first"
check documented_example_survives_the_consumer_gates "$DOC" "the documented example is missing the concurrency block or the RUNNER7 declaration, so a consumer who copies it verbatim gets a caller their own vendored gates reject"
check is_reusable_only "$CALLEE" "the callee has a trigger other than workflow_call, so it can run holding merge authority with no inputs set"
check acts_as_the_app "$CALLEE" "the lane does not act as the merge App, so its merges and updates trigger no downstream workflow"
check never_writes_as_itself "$CALLEE" "the built-in token can write, so there are two write paths and the wrong one can be used"
check serialises "$CALLEE" "the lane does not serialise, so two runs can merge against a world the other is changing"
check is_bounded "$CALLEE" "the lane is unbounded, so one run can hold the lock indefinitely"
check keeps_expressions_out_of_the_shell "$CALLEE" "an expression is interpolated into the shell of a job that can merge"
check demands_its_gate "$CALLEE" "required-checks is optional, so a consumer can wire a lane that merges on no evidence"
check delegates_the_decision "$CALLEE" "the callee decides something itself, in YAML, where no pull request can test it"
check checks_out_its_own_implementation "$CALLEE" "the checkout takes the caller's tree, so every consumer's lane dies looking for a driver that is not there"
check guarantees_the_cli_it_runs_on "$CALLEE" "the lane assumes gh is installed, which is true of GitHub-hosted images and false of the fleet's pool, where every API read then returns nothing and the run goes green"

check triggers_on_ci_completion "$CALLER" "the caller does not fire on a completed CI run, which is the entire fast path"
check has_a_backstop_sweep "$CALLER" "there is no sweep, so a pull request needing only an update waits for an event that never comes"
check arms_deliberately "$CALLER" "the lane is not armed by an explicit variable, so it cannot be landed in dry run"
check passes_the_app_credentials "$CALLER" "the caller does not pass App credentials, so the lane cannot authenticate"
check waits_for_the_app_to_exist "$CALLER" "the caller runs before an operator confirms the App exists, so it goes red on every CI completion and that red stops meaning anything"
check self_caller_hears_no_review_directly "$CALLER" "the caller listens to pull_request_review itself, so a bot review runs the pull request's own copy of the lane holding the merge App key"
check self_caller_hears_reviews_through_the_relay "$CALLER" "the caller does not hear the review relay, so an approval or a bot review after the green waits for the sweep"
check self_caller_grants_what_recover_needs "$CALLER" "the caller grants the lane less than its recover job asks for, or names no recover target it can dispatch, so every lane run fails to start"
check self_caller_serialises_at_the_job "$CALLER" "the caller does not serialise on the lane job, or keeps a constant workflow-level group, so a run whose job skips can evict a real pending pass"
check self_relay_holds_nothing "$RELAY" "the review relay holds a secret, a permission, an action or a pool label, or can skip its only job — and it runs whatever the pull request under review put in it"
check documented_pool_caller_listens_to_ci_only "$DOC" "the documented pool-label caller answers something other than a CI completion, so a timer, a label or a review starts a self-hosted host on its own"
check documented_events_caller_runs_hosted "$DOC" "the documented events caller runs on something other than the hosted image, so a label, a review or the backstop starts a self-hosted host"
check documented_events_caller_hears_reviews_through_the_relay "$DOC" "the documented events caller does not hear the review relay, so a consumer's approvals and bot reviews wait for the daily backstop"
check documented_relay_holds_nothing "$DOC" "the documented review relay holds a secret, a permission, an action or a pool label, or can skip its only job"
check documented_backstop_is_daily "$DOC" "a documented caller carries a short timer again, which against the idle grace keeps a pool host up around the clock"
check documented_callers_are_one_lane "$DOC" "the two documented callers do not share the merge-lane group, the markers or the operator's switch, so they can run two passes at once or fail the consumer gates"
check documented_pool_caller_never_hears_the_relay "$DOC" "the documented pool-label caller lists the review relay among its workflows, so every review starts a self-hosted host"
check documented_callers_keep_a_per_run_top_level_group "$DOC" "a documented lane file has no per-run top-level concurrency group, which the doc promises and the consumers' check-workflow-concurrency.sh demands"
check documented_events_caller_keys_per_pull_request "$DOC" "the documented events caller's top-level group is not keyed per pull request, so a consumer vendoring the stricter check-workflow-concurrency.sh rejects the template"
check documented_template_comments_read_as_no_key "$DOC" "a comment in a documented template block reads as a run: or script: key, so a consumer's crude workflow-injection check rejects the copied file"
check self_caller_keeps_a_per_run_top_level_group "$CALLER" "the caller has no per-run top-level concurrency group, so it contradicts the doc's claim that every lane file keeps one"
check self_caller_comments_read_as_no_key "$CALLER" "a comment in the caller reads as a run: or script: key"

check merges_only_the_sha_it_verified "$DRIVER" "the merge is not conditional on the verified sha, so a push mid-pass merges unverified code"
check treats_a_non_verdict_as_a_failure "$DRIVER" "a skipped or neutral required check counts as success, so the lane merges what nothing checked"
check reads_both_check_surfaces "$DRIVER" "only one check surface is read, so a required commit status can never be satisfied"
check fails_closed_on_empty_configuration "$DRIVER" "empty configuration does not stop the lane"
check reads_every_page "$DRIVER" "a list endpoint is read unpaginated, so a required check or a whole pull request can be invisible"
check reads_every_page_of_the_open_list "$FETCH" "the open-list GraphQL query reads one page, so a pull request past the first page is never seen"
check fails_closed_on_an_unreadable_comparison "$DRIVER" "a failed base comparison reads as up-to-date, which is the one answer that lets a merge through"
check fails_closed_on_an_unreadable_check_surface "$DRIVER" "a failed check read is swallowed into the stream as a nameless object, and every required check on a green pull request then counts as FAILED"
check fails_closed_on_an_unreadable_check_suite_surface "$DRIVER" "a failed check-suites read is not treated as blindness, so the lane keeps trusting a success it can no longer verify against the current suite"
check reads_every_page_of_check_suites "$DRIVER" "the check-suites read is not paginated, so a commit with more than a hundred suites loses the newest one past the first page — the exact suite the correlation exists to find"
check picks_the_authoritative_suite_per_check_name "$DRIVER" "the authoritative suite is picked per app rather than per check name, so a sibling suite of the same app speaks for checks it never posted and deletes them"
check holds_a_success_while_a_later_suite_of_the_app_is_unfinished "$DRIVER" "a later, unfinished suite of the same app no longer holds a name, so PR #1354's shape resolves back to the stale success that produced the 405"
check holds_a_skip_and_the_rulesets_own_suite "$DRIVER" "a skip is counted as passing while the pull request's own later run has not posted the name, or a queued pull_request run no longer holds a later dispatch run's green — the #1542 405s on 5 IntegrateIT pull requests"
check only_downgrades_a_success_from_a_run "$DRIVER" "the correlation touches a state other than a check-run's success, so a state that was already non-green changes meaning and the fix is no longer provably one-directional"
check asks_the_authoritative_suite_for_the_same_name "$DRIVER" "a stale success is discarded without asking what the authoritative suite itself posted for the same name, so PR #1582's genuine failure resolves to a hold instead of red"
check holds_rather_than_trusts_an_unverifiable_success "$DRIVER" "an app with no check_suite in the read is trusted as green by default, which is the silent fallback this file's own rule forbids"
check does_not_wait_on_an_unrelated_apps_suite "$DRIVER" "the correlation is made to wait on every suite completing rather than only the one for the app that matters, so a permanently-queued unrelated suite (google-cloud-build, claude, ...) hangs every verdict on the commit"
check says_so_when_the_status_surface_is_unreadable "$DRIVER" "a 403 on the commit-status surface is silent, so a required legacy status reads as missing with nothing naming the cause"
check asks_again_when_mergeability_is_not_computed_yet "$DRIVER" "the lane reads mergeability once, and the first read is the request rather than the answer, so a stale pull request waits forever"
check says_it_once_across_subshells "$DRIVER" "the once-guard is a shell variable set inside a subshell, so the warning prints once per pull request instead of once per run"
check counts_a_skipped_requirement_as_passing "$DRIVER" "a required check that skipped is read as a failure, so any pull request a path filter steers around its jobs is held for ever while GitHub reports it mergeable"
check fails_when_it_cannot_read_the_base "$DRIVER" "a lane that cannot read the base exits green with '0 actions', which is exactly what a healthy quiet day looks like"
check reads_the_detail_without_collapsing_an_empty_field "$DRIVER" "an unlabelled pull request loses its head sha to field collapsing, so the lane can never act on one"
check reports_why_the_comparison_failed "$DRIVER" "a base comparison fails closed without logging the cause, so a permanent block looks like a transient one forever"
check refuses_a_base_that_moved "$DRIVER" "the base tip is not re-checked before acting, so a push to the base merges a head verified against a base that is gone"
check announces_a_release_once "$DRIVER" "a release is not recorded per sha, so the lane re-comments on every pass and every sweep"
check batches_only_when_the_base_allows_it "$DRIVER" "the pass acts on more than one candidate without checking that the base is non-strict, so on a strict base it merges against behind_by values its own earlier merge invalidated"
check stops_batching_at_the_pass_deadline "$DRIVER" "the batch keeps merging past the pass deadline, so a truncated pass spends the headroom it needs to publish the queue and the annotation explaining the truncation"
check ends_the_batch_on_a_refusal "$DRIVER" "a refused action does not stop the batch, so the lane keeps working down a ranking the refusal just proved stale"
check quotes_what_github_actually_said "$DRIVER" "a refusal is reported as a guess while GitHub's own reason is thrown away, so a lane that logs merge:ready and then acts on nothing cannot be diagnosed at all"
check names_the_workflows_permission_refusal "$DRIVER" "a pull request the App may never merge — it touches a workflow file — reads as a transient refusal and ends the batch on every pass, so one of them starves the whole repository"
check logs_every_unacted_merge "$DRIVER" "a merge:ready pull request the pass did not act on leaves no line in the run saying why, so '0 action(s)' after a page of merge:ready reads as a lane that decided nothing"
check names_the_required_status_check_refusal "$DRIVER" "a required-status-check 405 — the lane's own read disagreeing with GitHub's ruleset about ONE candidate's head — reads as a transient refusal and ends the batch on every pass, so the oldest ready pull request starves every candidate behind it"
check names_the_review_refusal "$DRIVER" "a 405 for a missing code-owner or approving review — a requirement on ONE pull request the lane's check read cannot see — reads as a transient refusal and ends the batch on every pass, so one unreviewed pull request at the head of the ranking stops every merge in the repository"
check names_the_failing_status_check_refusal "$DRIVER" "a 405 saying a required check is FAILING while the lane read it green — a dispatched green re-run the ruleset does not count, over a failed pull-request run — reads as a transient refusal and ends the batch on every pass behind one candidate"
check halts_when_the_base_itself_is_red "$DRIVER" "the lane keeps merging onto a base whose own required checks are failing, burying the commit that broke it under everything that follows"
check only_a_definite_failure_halts_the_lane "$DRIVER" "the base-health gate halts on something other than a definite failure, which deadlocks every repository whose required checks run on pull_request only"
check says_on_the_snapshot_that_it_halted "$DRIVER" "a halted lane renders exactly like a base with nothing open, so the queue view reports a quiet day while nothing can merge"
check retries_a_red_base_once "$DRIVER" "a red base-health run that failed on infrastructure halts the lane until a person re-runs it (#1529), or the retry is not capped at one attempt, or acts as the App"
check lane_job_reruns_with_its_own_token "$CALLEE" "the lane job does not hand the driver its own token or lacks actions: write, so the one re-run of a red base (#1529) is refused or would need a new App permission"
check names_what_is_failing_on_a_red_base "$DRIVER" "a red base does not record which checks fail on it, or admits a fix against an empty list, so any green pull request merges onto the break"
check admits_only_the_base_fix_on_a_red_base "$DRIVER" "a red base no longer filters the walk, so every green pull request merges onto the break"
check records_the_head_states_on_a_red_base "$DRIVER" "the candidate's check states are not recorded on a red base, so the fix test re-reads every head or counts nothing as passing"
check compares_the_fix_against_the_red_tip "$DRIVER" "a non-strict base does not check the fix contains the red tip, so a green branch cut before the break merges as its fix"
check only_a_pass_counts_as_fixing_the_base "$DECISION" "a skipped check counts as fixing the base, so a pull request that never ran the failing job merges onto the break"
check reads_the_required_checks_behind_a_push_only_failure "$DRIVER" "a red base whose failing check never runs on a pull request is not looked behind, so every repair is refused forever (#1482)"
check hands_the_required_failures_to_the_count "$DRIVER" "the required checks failing on the base are read and never counted, so a push-only base-health check still refuses every repair (#1482)"
check stands_in_only_for_an_absent_non_required_check "$DECISION" "the required checks stand in for a check that ran on the head, or for a required one, so a pull request that failed it merges onto the break (#1482)"
check announces_the_base_fix "$DRIVER" "a merge onto a red base is not announced, so an operator cannot tell a base fix from the halt being broken"
check runs_the_push_only_check_on_the_fix "$DRIVER" "a fix for a push-only base-health check is never run on, so it waits fixes=0/1 until a person merges it (#1830)"
check gates_the_merge_on_the_full_check "$DRIVER" "the walk never asks the full-tier gate, so full-check gates nothing (#1839)"
check reads_the_full_check_with_the_required_ones "$DRIVER" "the full-check's state is never read on the head (#1839)"
check never_counts_the_full_check_as_required "$DRIVER" "the full-check is counted as a required check, so it is missing until dispatched and never dispatched (#1839)"
check hands_the_full_tier_inputs_through "$CALLEE" "the callee does not hand full-check / full-workflow to the driver (#1839)"
check hands_the_full_batch_max_through "$CALLEE" "the callee does not hand full-batch-max to the driver, or it is not off by default (#1840)"
check hands_the_full_min_base_through "$CALLEE" "the callee does not hand full-min-base to the driver, or it is not off by default (#1838)"
check full_min_base_config_guard "$DRIVER" "a full-min-base that is not a sha is no longer ignored, or it stops the lane (#1838)"
check full_tier_config_guards "$DRIVER" "an unusable full-workflow no longer stops the lane, or full-batch-max without full-check stops it (#1840 F2)"
check dispatches_only_from_the_deciding_walk "$DRIVER" "a fetch job can dispatch, so one pass starts the workflow once per job"
check dispatches_with_the_run_token "$DRIVER" "the base-health dispatch does not use the run's own token"
check dispatches_once_a_pass "$DRIVER" "the one-dispatch-a-pass marker is never cleared, so a red base dispatches once a run"
check ends_the_run_after_a_base_fix "$DRIVER" "the run carries on after a base fix, onto a tip whose health has not been reported"
check reads_its_own_list_on_the_base_tip "$DRIVER" "the base-health gate reads the merge list instead of its own, so arming it costs a full required suite on every push to the base"
check falls_back_to_the_required_list "$DRIVER" "an unset base-health list resolves to nothing rather than to the required checks, and a gate reading an empty list passes on a base that is on fire"
check scopes_the_shadow_to_the_gate "$DRIVER" "the base-health list leaks out of the gate and becomes what the MERGE is gated on, which is invariant B ungated by the input meant to make the gate affordable"
check passes_the_base_health_list_to_the_driver "$CALLEE" "the input exists but never reaches the driver, so every repository that sets it silently keeps the expensive list"
check says_when_it_did_not_ask_how_far_behind "$DRIVER" "the queue reports 0 commits behind for a pull request it never compared, so the table an operator trusts is showing a number nothing measured"

check publishes_the_queue_where_it_costs_nothing "$DRIVER" "the queue is not written to the job summary, so the only view of it depends on a permission that may not have been granted"
check survives_an_unpublishable_status_issue "$DRIVER" "a status issue that cannot be written is not handled, so a missing Issues grant stops the lane merging"
check refuses_to_overwrite_a_pull_request_body "$DRIVER" "the status-issue number is not confirmed to be an issue, so a typo overwrites a pull request description on every run"
check shows_the_candidates_it_could_not_judge "$DRIVER" "a pull request the pass gave up on is left out of the queue view, so a broken lane renders as an empty queue"
check snapshots_the_pass_that_just_ran "$DRIVER" "the queue is not reset per pass, so the published view mixes passes and can show a merged pull request as waiting"
check never_writes_an_empty_queue_field "$DRIVER" "a queue field can be empty, and tab collapsing then shifts every column after it left"
check passes_the_status_issue_to_the_driver "$CALLEE" "status-issue is declared but never reaches the driver, so setting it does nothing"

check gates_on_the_label_before_it_spends_anything "$DRIVER" "the label is read per pull request, so the lane pays a detail read, two sleeps, a comparison and two check reads for every candidate it is about to skip — and the pass then costs the size of the repository rather than the depth of the queue (#444)"
check skips_before_it_sleeps "$DRIVER" "the mergeability retry loop sleeps above the label gate, so the lane waits four seconds per pull request it has already decided to skip"
check waives_the_label_only_for_a_pin_only_diff "$DRIVER" "the pin waiver is wider than a pin bump, so a bot pull request that edits a job merges without the label"
check the_pin_waiver_is_asked_only_when_the_label_is_missing "$DRIVER" "the waiver's API call is paid for every candidate, or a waiver granted by the cheap gate is thrown away by the authoritative one"
check the_pin_waiver_is_off_by_default "$DRIVER" "a repository that never asked for the waiver gets it anyway, and its label gate is no longer a gate"
check passes_the_pin_waiver_to_the_driver "$CALLEE" "the waiver is configured on the caller and never reaches the driver, so Dependabot's bump still waits for a label nobody applies"
check stops_walking_when_the_pass_runs_out_of_time "$DRIVER" "a pass has no deadline of its own, so it is killed by the job's timeout-minutes instead — and that kill reports as 'cancelled', which is indistinguishable from an operator cancelling it and leaves no annotation, no summary and no queue update (#444)"
check serves_the_walk_from_one_snapshot_a_pass "$DRIVER" "the walk is not answered from the pass's GraphQL snapshot first, or a fresh read is answered from it, so a pass pays five reads a pull request again or acts on a mergeability read at its start"
check holds_on_a_graphql_window_under_the_floor "$DRIVER" "a graphql window under the floor does not hold the pass, so it starts blind on its first read"
check fails_closed_on_an_unreadable_pull_request_list "$DRIVER" "a failed list read falls through as 'no open pull requests', so a lane that cannot see the queue reports a quiet day"
check passes_the_pass_budget_to_the_driver "$CALLEE" "pass-budget-seconds is declared but never reaches the driver, so setting it does nothing"
check the_lane_runs_out_of_time_before_the_job_does "$CALLEE" "the pass budget does not leave the lane two minutes to finish inside the job's timeout-minutes — raise the timeout or lower the budget, but never let the job's ceiling arrive first: that kill reports as 'cancelled' and publishes nothing"

if required_checks_all_exist_in_ci; then ok; else
  bad "a check named in the caller's required-checks does not match any job name in ci.yml — the lane would count it missing and decline every pull request"
fi

# ---------------------------------------------------------------------------
# Mutations — each predicate must be load-bearing, not merely satisfied
# ---------------------------------------------------------------------------
mutate() { # <description> <file> <sed-program> <predicate> — predicate must go false
  local desc="$1" f="$2" prog="$3" pred="$4" tmp
  tmp=$(mktemp)
  # A sed that ERRORS writes nothing, and an empty file fails every predicate —
  # so a broken mutation program reported as a passing assertion. Caught twice
  # while writing the #444 cases; the delimiter and the escaping are easy to get
  # wrong and nothing said so.
  if ! sed "$prog" "$f" >"$tmp" 2>/dev/null; then
    bad "the mutation program is not valid sed, so it asserts nothing: $desc"
    rm -f "$tmp"
    return
  fi
  if cmp -s "$tmp" "$f"; then
    bad "mutation changed nothing, so it asserts nothing: $desc"
  elif "$pred" "$tmp"; then
    bad "mutation not detected: $desc"
  else
    ok
  fi
  rm -f "$tmp"
}

mutate "the callee grows a pull_request trigger" "$CALLEE" \
  's|^  workflow_call:|  pull_request:\n  workflow_call:|' is_reusable_only
mutate "the lane falls back to the built-in token" "$CALLEE" \
  's@GH_TOKEN: .*steps\.token\.outputs\.token.*@GH_TOKEN: ${{ github.token }}@' acts_as_the_app
mutate "the App token step is dropped" "$CALLEE" \
  's|uses: actions/create-github-app-token@|uses: actions/nope@|' acts_as_the_app
mutate "the checkout starts persisting credentials" "$CALLEE" \
  's|^          persist-credentials: false$|          persist-credentials: true|' never_writes_as_itself
mutate "the job grants itself contents: write" "$CALLEE" \
  's|^      contents: read$|      contents: write|' never_writes_as_itself
mutate "the lane stops serialising" "$CALLEE" \
  's|^    concurrency:|    x-concurrency:|' serialises
mutate "in-flight lanes become cancellable" "$CALLEE" \
  's|^      cancel-in-progress: false$|      cancel-in-progress: true|' serialises
mutate "the job timeouts are removed" "$CALLEE" \
  's|^    timeout-minutes: [0-9][0-9]*$|    x: 15|' is_bounded
mutate "required-checks becomes optional" "$CALLEE" \
  's|^        required: true$|        required: false|' demands_its_gate
mutate "the callee inlines a decision instead of delegating" "$CALLEE" \
  's|^        run: bash scripts/ci/merge-lane\.sh$|        run: gh pr merge --squash|' delegates_the_decision
mutate "the checkout reverts to the caller's tree" "$CALLEE" \
  's@^          repository: .*@          fetch-depth: 0@' checks_out_its_own_implementation
mutate "the lane checkout falls back to the default branch" "$CALLEE" \
  's@^          ref: ${{ steps\.callee\.outputs\.sha }}@          ref: ${{ inputs.implementation-ref || github.job_workflow_sha }}@' checks_out_its_own_implementation
mutate "the recover checkout falls back to the default branch" "$CALLEE" \
  's@^          ref: ${{ needs\.lane\.outputs\.callee-sha }}@          ref: ${{ inputs.implementation-ref }}@' checks_out_its_own_implementation
mutate "recover runs without a resolved commit" "$CALLEE" \
  "s@ && needs\.lane\.outputs\.callee-sha != ''@@" checks_out_its_own_implementation
mutate "the lane stops publishing the commit it ran" "$CALLEE" \
  's@^      callee-sha: .*@      callee-sha: ""@' checks_out_its_own_implementation
mutate "the CLI install step is dropped" "$CALLEE" \
  's@^        run: bash scripts/ci/ensure-gh\.sh$@        run: true@' guarantees_the_cli_it_runs_on

mutate "the caller stops listening to CI" "$CALLER" \
  's|^    workflows: \[CI|    workflows: [Something Else|' triggers_on_ci_completion
mutate "the backstop sweep is removed" "$CALLER" \
  's|^  schedule:|  x-schedule:|' has_a_backstop_sweep
mutate "the lane is armed unconditionally" "$CALLER" \
  's@dry-run: .*MERGE_LANE_ARMED.*@dry-run: false@' arms_deliberately
mutate "the caller runs before the App is provisioned" "$CALLER" \
  "s@^    if: vars.MERGE_LANE_ENABLED == 'true'@    if: true@" waits_for_the_app_to_exist
mutate "the operator's switch is widened with an || true" "$CALLER" \
  "s@^\(    if: vars.MERGE_LANE_ENABLED == 'true'.*\)\$@\1 \&\& github.actor != 'x' || true@" waits_for_the_app_to_exist
mutate "the caller drops the fork-review skip" "$CALLER" \
  "s@^\(    if: vars.MERGE_LANE_ENABLED == 'true'\) \&\& .*\$@\1@" waits_for_the_app_to_exist
mutate "the fork-review skip is inverted, so only a fork's review wakes the lane" "$CALLER" \
  's@head_repository\.full_name == github\.repository@head_repository.full_name != github.repository@' waits_for_the_app_to_exist
mutate "the fork skip goes back to trusting the fork-controlled workflow name" "$CALLER" \
  "s@github.event.workflow_run.event == 'pull_request'@github.event.workflow_run.name == 'CI'@" waits_for_the_app_to_exist
mutate "the fork skip drops the event clause, so a fork's genuine CI no longer wakes the lane" "$CALLER" \
  "s@ || github.event.workflow_run.event == 'pull_request')@)@" waits_for_the_app_to_exist
mutate "the fork skip drops the non-workflow_run clause, so the sweep and a dispatch are skipped" "$CALLER" \
  "s@(github.event_name != 'workflow_run' || @(@" waits_for_the_app_to_exist
mutate "the fork skip accepts any event from a fork" "$CALLER" \
  "s@github.event.workflow_run.event == 'pull_request'@github.event.workflow_run.event != ''@" waits_for_the_app_to_exist
mutate "the caller loses its per-run top-level group" "$CALLER" \
  '/^concurrency:$/,/^  cancel-in-progress: false$/d' self_caller_keeps_a_per_run_top_level_group
mutate "the caller's top-level group stops being per run" "$CALLER" \
  's@^  group: merge-lane-self-.*$@  group: merge-lane-self@' self_caller_keeps_a_per_run_top_level_group
mutate "a caller comment reads as a run: key again" "$CALLER" \
  's@^# Keyed per run — joins nothing@# Per run: joins nothing@' self_caller_comments_read_as_no_key
mutate "the caller listens to pull_request_review directly" "$CALLER" \
  's|^  workflow_dispatch:$|  pull_request_review:\n    types: [submitted]\n  workflow_dispatch:|' self_caller_hears_no_review_directly
mutate "the caller listens to pull_request_review_comment directly" "$CALLER" \
  's|^  workflow_dispatch:$|  pull_request_review_comment:\n  workflow_dispatch:|' self_caller_hears_no_review_directly
mutate "the caller stops hearing the relay" "$CALLER" \
  's|^    workflows: \[CI, Merge lane review relay\]$|    workflows: [CI]|' self_caller_hears_reviews_through_the_relay
mutate "the lane job loses its concurrency group" "$CALLER" \
  's|^    concurrency:$|    x-concurrency:|' self_caller_serialises_at_the_job
mutate "the lane job's group stops being the lane's" "$CALLER" \
  's|^      group: merge-lane$|      group: merge-lane-self|' self_caller_serialises_at_the_job
mutate "the lane job becomes cancellable" "$CALLER" \
  's|^      cancel-in-progress: false$|      cancel-in-progress: true|' self_caller_serialises_at_the_job
mutate "a constant workflow-level group comes back beside the job's" "$CALLER" \
  's|^permissions:$|concurrency:\n  group: merge-lane-self\npermissions:|' self_caller_serialises_at_the_job

mutate "the relay is renamed away from what the lane listens for" "$RELAY" \
  's|^name: Merge lane review relay$|name: Review relay|' self_relay_holds_nothing
mutate "the relay gains a second trigger" "$RELAY" \
  's|^  pull_request_review:$|  pull_request_target:\n  pull_request_review:|' self_relay_holds_nothing
mutate "the relay gains token permissions" "$RELAY" \
  's|^permissions: {}$|permissions:\n  contents: read|' self_relay_holds_nothing
mutate "the relay reads a secret" "$RELAY" \
  "s|^        run: 'true'\$|        run: 'true'\n        env: {K: \"\${{ secrets.MERGE_APP_ID }}\"}|" self_relay_holds_nothing
mutate "the relay checks out the pull request" "$RELAY" \
  's|^    steps:$|    steps:\n      - uses: actions/checkout@v4|' self_relay_holds_nothing
mutate "the relay's job can skip" "$RELAY" \
  's|^    runs-on: ubuntu-latest$|    if: github.event.review.state == '"'"'approved'"'"'\n    runs-on: ubuntu-latest|' self_relay_holds_nothing
mutate "the relay moves onto a pool" "$RELAY" \
  's|^    runs-on: ubuntu-latest$|    runs-on: your-linux-pool-label|' self_relay_holds_nothing
mutate "the relay's step stops running" "$RELAY" \
  "s|^        run: 'true'\$|        shell: bash|" self_relay_holds_nothing

mutate "the documented pool caller gains a timer" "$DOC" \
  "s@^    workflows: \[CI, main-health\]\$@    workflows: [CI, main-health]\n  schedule:\n    - cron: '0 * * * *'@" \
  documented_pool_caller_listens_to_ci_only
mutate "the documented pool caller gains the label trigger" "$DOC" \
  '/^name: Merge lane$/,/^```$/ s@^permissions:$@  pull_request_target:\n    types: [labeled]\npermissions:@' \
  documented_pool_caller_listens_to_ci_only
mutate "the documented events caller moves onto the pool label" "$DOC" \
  '/^name: Merge lane (events)$/,/^```$/ s@^      runs-on: ubuntu-latest$@      runs-on: your-linux-pool-label@' \
  documented_events_caller_runs_hosted
mutate "the documented events caller loses every runs-on" "$DOC" \
  '/^name: Merge lane (events)$/,/^```$/ s@^      runs-on: ubuntu-latest$@@' \
  documented_events_caller_runs_hosted
mutate "the documented backstop goes back to every fifteen minutes" "$DOC" \
  "s@^    - cron: '17 5 \* \* \*'\$@    - cron: '*/15 * * * *'@" documented_backstop_is_daily
mutate "the documented backstop is dropped" "$DOC" \
  "s@^    - cron: '17 5 \* \* \*'\$@@" documented_backstop_is_daily
mutate "the documented events caller takes a group of its own" "$DOC" \
  '/^name: Merge lane (events)$/,/^```$/ s@^      group: merge-lane$@      group: merge-lane-events@' documented_callers_are_one_lane
mutate "the documented pool caller takes a group of its own" "$DOC" \
  '/^name: Merge lane$/,/^```$/ s@^      group: merge-lane$@      group: merge-lane-ci@' documented_callers_are_one_lane
mutate "the documented events caller serialises at the workflow again" "$DOC" \
  '/^name: Merge lane (events)$/,/^```$/ s@^  group: merge-lane-events-.*$@  group: merge-lane@' documented_callers_are_one_lane
mutate "the documented pool caller's workflow group stops being per run" "$DOC" \
  '/^name: Merge lane$/,/^```$/ s@^  group: merge-lane-ci-.*$@  group: merge-lane-ci@' documented_callers_are_one_lane
mutate "the documented events caller hears pull_request_review directly" "$DOC" \
  '/^name: Merge lane (events)$/,/^```$/ s@^  workflow_dispatch:$@  pull_request_review:\n    types: [submitted]\n  workflow_dispatch:@' documented_callers_are_one_lane
mutate "the documented pool caller hears pull_request_review directly" "$DOC" \
  '/^name: Merge lane$/,/^```$/ s@^permissions:$@  pull_request_review:\npermissions:@' documented_callers_are_one_lane
mutate "the documented events caller's switch is widened with an || true" "$DOC" \
  "/^name: Merge lane (events)\$/,/^\`\`\`\$/ s@^\(    if: vars.MERGE_LANE_ENABLED == 'true'.*\)\$@\1 || true@" documented_callers_are_one_lane
mutate "the documented pool caller's switch is widened with an || true" "$DOC" \
  "/^name: Merge lane\$/,/^\`\`\`\$/ s@^\(    if: vars.MERGE_LANE_ENABLED == 'true'.*\)\$@\1 || true@" documented_callers_are_one_lane
mutate "the documented pool caller drops the fork skip, so a fork's review starts a pool host" "$DOC" \
  "/^name: Merge lane\$/,/^\`\`\`\$/ s@^\(    if: vars.MERGE_LANE_ENABLED == 'true'\) \&\& .*\$@\1@" documented_callers_are_one_lane
mutate "the documented pool caller's fork skip trusts the workflow name" "$DOC" \
  "/^name: Merge lane\$/,/^\`\`\`\$/ s@github.event.workflow_run.event == 'pull_request'@github.event.workflow_run.name == 'CI'@" \
  documented_callers_are_one_lane
mutate "the documented events caller's fork skip drops the event clause" "$DOC" \
  "/^name: Merge lane (events)\$/,/^\`\`\`\$/ s@ || github.event.workflow_run.event == 'pull_request')@)@" \
  documented_callers_are_one_lane
mutate "the documented events caller drops the fork-review skip" "$DOC" \
  "/^name: Merge lane (events)\$/,/^\`\`\`\$/ s@^\(    if: vars.MERGE_LANE_ENABLED == 'true'\) \&\& .*\$@\1@" documented_callers_are_one_lane
mutate "the documented events caller's fork-review skip is inverted" "$DOC" \
  '/^name: Merge lane (events)$/,/^```$/ s@head_repository\.full_name == github\.repository@head_repository.full_name != github.repository@' \
  documented_callers_are_one_lane
mutate "the documented pool caller hears the relay in its workflows list (N1)" "$DOC" \
  '/^name: Merge lane$/,/^```$/ s@^    workflows: \[CI, main-health\]$@    workflows: [CI, main-health, Merge lane review relay]@' \
  documented_pool_caller_never_hears_the_relay
mutate "the documented pool caller hears the relay through a YAML-sequence list (N1)" "$DOC" \
  '/^name: Merge lane$/,/^```$/ s@^    workflows: \[CI, main-health\]$@    workflows:\n      - CI\n      - Merge lane review relay@' \
  documented_pool_caller_never_hears_the_relay
mutate "the documented pool caller loses its per-run top-level group" "$DOC" \
  '/^name: Merge lane$/,/^```$/ { /^concurrency:$/,/^  cancel-in-progress: false$/d }' \
  documented_callers_keep_a_per_run_top_level_group
mutate "the documented events caller loses its per-run top-level group" "$DOC" \
  '/^name: Merge lane (events)$/,/^```$/ { /^concurrency:$/,/^  cancel-in-progress: false$/d }' \
  documented_callers_keep_a_per_run_top_level_group
mutate "the documented events caller keys on the pull request with no per-run fallback" "$DOC" \
  '/^name: Merge lane (events)$/,/^```$/ s@^  group: merge-lane-events-.*$@  group: merge-lane-events-${{ github.event.pull_request.number }}@' \
  documented_callers_are_one_lane
mutate "the documented events caller goes back to a run_id-only key" "$DOC" \
  '/^name: Merge lane (events)$/,/^```$/ s@^  group: merge-lane-events-.*$@  group: merge-lane-events-${{ github.run_id }}@' \
  documented_events_caller_keys_per_pull_request
mutate "a documented pool caller comment reads as a run: key again" "$DOC" \
  '/^name: Merge lane$/,/^```$/ s@^# Keyed per run — joins nothing@# Per run: joins nothing@' \
  documented_template_comments_read_as_no_key
mutate "a documented events caller comment reads as a run: key again" "$DOC" \
  '/^name: Merge lane (events)$/,/^```$/ s@^# Keyed per pull request, or per run@# Per run: keyed per pull request, or per run@' \
  documented_template_comments_read_as_no_key
mutate "a documented relay comment reads as a run: key" "$DOC" \
  '/^name: Merge lane review relay$/,/^```$/ s@^# One run per review@# One run: per review@' \
  documented_template_comments_read_as_no_key
mutate "a trailing comment in a documented block reads as a script: key" "$DOC" \
  '/^name: Merge lane (events)$/,/^```$/ s@ # v\([0-9.]*\)$@ # script: v\1@' \
  documented_template_comments_read_as_no_key
mutate "the documented pool caller loses its serialization marker" "$DOC" \
  '/^name: Merge lane$/,/^```$/ s@^    # concurrency-serialization: intentional@    # serialised@' documented_callers_are_one_lane
mutate "the documented events caller loses its RUNNER7 marker" "$DOC" \
  '/^name: Merge lane (events)$/,/^```$/ s@^    # remote-reusable-allowed(@    # reusable(@' documented_callers_are_one_lane
mutate "the documented events caller stops hearing the relay" "$DOC" \
  's@^    workflows: \[Merge lane review relay\]$@    workflows: [Review relay]@' documented_events_caller_hears_reviews_through_the_relay
mutate "the documented relay is renamed away from its listener" "$DOC" \
  's@^name: Merge lane review relay$@name: Review relay@' documented_relay_holds_nothing
mutate "the documented relay gains token permissions" "$DOC" \
  '/^name: Merge lane review relay$/,/^```$/ s@^permissions: {}$@permissions: write-all@' documented_relay_holds_nothing
mutate "the documented relay's job can skip" "$DOC" \
  '/^name: Merge lane review relay$/,/^```$/ s@^    runs-on: ubuntu-latest$@    if: false\n    runs-on: ubuntu-latest@' documented_relay_holds_nothing
mutate "the documented relay checks out the pull request" "$DOC" \
  '/^name: Merge lane review relay$/,/^```$/ s|^    steps:$|    steps:\n      - uses: actions/checkout@v4|' documented_relay_holds_nothing
mutate "the private key stops being passed" "$CALLER" \
  's@^      app-private-key: .*@      app-private-key: literal-key@' passes_the_app_credentials

mutate "the merge stops pinning the verified sha" "$DRIVER" \
  's|-f sha="\$action_sha"|-f merge_method=squash|' merges_only_the_sha_it_verified
mutate "the branch update stops pinning the expected head" "$DRIVER" \
  's|-f expected_head_sha="\$action_sha"|--silent|' merges_only_the_sha_it_verified
mutate "skipped is folded into success" "$DRIVER" \
  's@^      success) green=@      success | skipped) green=@' treats_a_non_verdict_as_a_failure
mutate "a blind lane goes back to reporting a quiet day" "$DRIVER" \
  's|^    LANE_FATAL=1$|    :|' fails_when_it_cannot_read_the_base
mutate "the commit-status surface is dropped" "$DRIVER" \
  's|commits/\$sha/status|commits/$sha/nothing|' reads_both_check_surfaces
mutate "the empty-configuration guard is removed" "$DRIVER" \
  's%^if \[ "..#REQUIRED\[@\]." -eq 0 \]; then%if false; then%' fails_closed_on_empty_configuration
mutate "the check-run read stops paginating" "$DRIVER" \
  's@gh api --paginate "repos/\$R/commits/\$sha/check-runs@gh api "repos/$R/commits/$sha/check-runs@' reads_every_page
mutate "the pull request list stops paginating" "$FETCH" \
  's@^    \[ "\$more" != - \] || break$@    break@' reads_every_page_of_the_open_list
mutate "the open list goes back to gh's --paginate" "$FETCH" \
  's@^      gh api graphql -F owner=@      gh api graphql --paginate -F owner=@' reads_every_page_of_the_open_list
mutate "the wrapper calls before it asks the snapshot" "$DRIVER" \
  's#^    if lane_snap_serve "\$@"; then return 0; fi$#    :#' serves_the_walk_from_one_snapshot_a_pass
mutate "the pre-merge read is answered from the snapshot" "$DRIVER" \
  "s@mapfile -t fresh < <(LANE_SNAP='' gh api@mapfile -t fresh < <(gh api@" serves_the_walk_from_one_snapshot_a_pass
mutate "the mergeability re-read is answered from the snapshot" "$DRIVER" \
  "s@reread=\"\$(LANE_SNAP='' gh api@reread=\"\$(gh api@" serves_the_walk_from_one_snapshot_a_pass
mutate "one snapshot serves every pass" "$DRIVER" \
  's@^  rm -rf "\$LANE_SNAP"$@  :@' serves_the_walk_from_one_snapshot_a_pass
mutate "the graphql window is never read" "$DRIVER" \
  's@^  q="\$(lane_quota graphql)"$@  q=""@' holds_on_a_graphql_window_under_the_floor
mutate "an unknown graphql window holds the pass" "$DRIVER" \
  's@^  \[ -n "\$q" \] || return 0$@  :@' holds_on_a_graphql_window_under_the_floor
mutate "an unreadable comparison falls back to up-to-date" "$DRIVER" \
  's@^      if ! behind=@      behind=0; if false; behind=@' fails_closed_on_an_unreadable_comparison

mutate "the check-run read swallows its exit status again" "$DRIVER" \
  's@if ! runs="\$(gh api --paginate "repos/\$R/commits/\$sha/check-runs@if false; runs="$(gh api --paginate "repos/$R/commits/$sha/check-runs@' \
  fails_closed_on_an_unreadable_check_surface
mutate "the aggregation stops filtering nameless objects" "$DRIVER" \
  's@select(type == "object" and (.name | type) == "string")@select(true)@' \
  fails_closed_on_an_unreadable_check_surface
mutate "the status 403 goes quiet again" "$DRIVER" \
  's@if ! statuses="\$(gh api --paginate@if false; statuses="$(gh api --paginate@' \
  says_so_when_the_status_surface_is_unreadable
mutate "a check-surface diagnostic goes to stdout, where it is read as the counts" "$DRIVER" \
  's@the lane is blind, not idle" >&2@the lane is blind, not idle"@' \
  fails_closed_on_an_unreadable_check_surface

mutate "the check-suites read swallows its exit status" "$DRIVER" \
  's@if ! suites="\$(gh api --paginate "repos/\$R/commits/\$sha/check-suites@if false; suites="$(gh api --paginate "repos/$R/commits/$sha/check-suites@' \
  fails_closed_on_an_unreadable_check_suite_surface
mutate "the check-suites read drops its --paginate flag" "$DRIVER" \
  's@gh api --paginate "repos/\$R/commits/\$sha/check-suites?per_page=100"@gh api "repos/$R/commits/$sha/check-suites?per_page=100"@' \
  reads_every_page_of_check_suites
mutate "the authority key collapses from (app, name) back to app" "$DRIVER" \
  's@group_by(\[\.app, \.name\])@group_by([.app])@' \
  picks_the_authoritative_suite_per_check_name
mutate "the sort that feeds the grouping drops part of the grouping key" "$DRIVER" \
  's@sort_by(\[\.app, \.name, \.created_at, \.suite\])@sort_by([.created_at])@' \
  picks_the_authoritative_suite_per_check_name
mutate "a skip is no longer held under an unfinished later suite (#1542 shape A)" "$DRIVER" \
  's@ || \[ "\$state" = "skipped" \]; } && \[ "\$auth_newer" = "true" \]; then@; } \&\& [ "$auth_newer" = "true" ]; then@' \
  holds_a_skip_and_the_rulesets_own_suite
mutate "an older queued pull_request run no longer holds a dispatch run's green (#1542 shape B)" "$DRIVER" \
  's@and \$ev\[(\.id | tostring)\] == "pull_request"@and false@' \
  holds_a_skip_and_the_rulesets_own_suite
mutate "the lineage is read only when a LATER suite holds, so shape B never learns the events (#1542)" "$DRIVER" \
  's@\.any_incomplete\] | any@.newer_incomplete] | any@' \
  holds_a_skip_and_the_rulesets_own_suite
mutate "the lineage read drops the run event (#1542)" "$DRIVER" \
  's@, event: \.event}@}@' \
  holds_a_skip_and_the_rulesets_own_suite
mutate "the hold on a later unfinished suite of the same app is dropped" "$DRIVER" \
  's@&& \[ "\$auth_newer" = "true" \]; then@\&\& false; then@' \
  holds_a_success_while_a_later_suite_of_the_app_is_unfinished
mutate "the hold becomes an elif on the superseded-suite branch, so it is skipped when the authority is a different suite" "$DRIVER" \
  's@if { \[ "\$state" = "success" \] || \[ "\$state" = "skipped" \]; } && \[ "\$auth_newer" = "true" \]; then@elif [ "$auth_newer" = "true" ]; then@' \
  holds_a_success_while_a_later_suite_of_the_app_is_unfinished
mutate "the later-suite test orders suites by the timestamp alone, so a same-second sibling never holds" "$DRIVER" \
  's@\[\.created_at, \.id\]@[.created_at]@' \
  holds_a_success_while_a_later_suite_of_the_app_is_unfinished
mutate "the later-suite test stops scoping itself to the winning app" "$DRIVER" \
  's@select(\.app == \$w\.app$@select(true or .app == $w.app@' \
  does_not_wait_on_an_unrelated_apps_suite
mutate "the downgrade stops checking the winner's origin, so a legacy status could be correlated too" "$DRIVER" \
  's@if { \[ "\$state" = "success" \] || \[ "\$state" = "skipped" \]; } && \[ "\$winner_origin" = "run" \]; then@if { [ "$state" = "success" ] || [ "$state" = "skipped" ]; }; then@' \
  only_downgrades_a_success_from_a_run
mutate "a stale success is discarded to absent instead of asking the authoritative suite for the same name" "$DRIVER" \
  's@printf .%s. "\$auth_filtered"@printf "%s" "\$auth_filtered_UNUSED"@' \
  asks_the_authoritative_suite_for_the_same_name
mutate "an app with no check_suite in the read is trusted as green instead of held" "$DRIVER" \
  's@if \[ -z "\$auth_id" \]; then@if false; then@' \
  holds_rather_than_trusts_an_unverifiable_success
mutate "a skipped requirement goes back to counting as red" "$DRIVER" \
  's@        were_skipped+=("\$name")@        failed=$((failed + 1))@' \
  counts_a_skipped_requirement_as_passing
mutate "the once-guard goes back to a variable a subshell throws away" "$DRIVER" \
  's@if \[ ! -e "\$STATUS_WARN_ONCE" \]; then@if [ -z "${STATUS_SURFACE_WARNED:-}" ]; then@' \
  says_it_once_across_subshells
mutate "the mergeability re-read is dropped, so one null answer is the final one" "$DRIVER" \
  's@while \[ "\$mergeable" = "null" \] \&\& @while false \&\& @' \
  asks_again_when_mergeability_is_not_computed_yet

mutate "the detail read goes back to a tab split" "$DRIVER" \
  's@^    mapfile -t detail_lines@    IFS=$'"'"'\\t'"'"' read -r mergeable labels sha; mapfile -t detail_lines@' \
  reads_the_detail_without_collapsing_an_empty_field

mutate "the batch stops asking whether the base allows it" "$DRIVER" \
  's@lane_batch_size "\$LANE_STRICT"@lane_batch_size "0"@' batches_only_when_the_base_allows_it
mutate "a red base is never retried" "$DRIVER" \
  's@^    lane_base_rerun_failed "\$base_sha"$@    :@' retries_a_red_base_once
mutate "the retry is not capped at the first attempt" "$DRIVER" \
  's@^    elif \[ "\$attempt" != 1 \]; then$@    elif false; then@' retries_a_red_base_once
mutate "the second retry no longer requires attempt 2" "$DRIVER" \
  's@^    if \[ "\$attempt" = 2 \] && @    if true \&\& @' retries_a_red_base_once
mutate "the retry acts as the App" "$DRIVER" \
  's@GH_TOKEN="\$LANE_RERUN_TOKEN" gh api -X POST@gh api -X POST@' retries_a_red_base_once
mutate "the lane job stops holding actions: write" "$CALLEE" \
  '/base-health run once (#1529, `lane_base_rerun_failed`)/,/^      actions: write$/{/^      actions: write$/d}' lane_job_reruns_with_its_own_token
mutate "the driver is not handed the run's token" "$CALLEE" \
  '/^          LANE_RERUN_TOKEN: /d' lane_job_reruns_with_its_own_token
mutate "a red base with no named failure admits a fix anyway" "$DRIVER" \
  's|"\${#LANE_BASE_FAILING\[@\]}" -eq 0 \]; then$|"${#LANE_BASE_FAILING[@]}" -lt 0 ]; then|' names_what_is_failing_on_a_red_base
mutate "the failing set is read from the wrong file" "$DRIVER" \
  "s@sed -n 's/^failed //p' \"\\\$LANE_BASE_STATES\"@sed -n 's/^failed //p' \"\$LANE_BASE_DIAG\"@" names_what_is_failing_on_a_red_base
mutate "a red base stops filtering the walk" "$DRIVER" \
  '/^      verdict="\$(lane_base_fix_verdict /d' admits_only_the_base_fix_on_a_red_base
mutate "the head read stops recording states" "$DRIVER" \
  's@LANE_STATE_SINK="\${LANE_BASE_RED:+\$head_states}" check_counts@check_counts@' records_the_head_states_on_a_red_base
mutate "the fix is compared against the moving branch name" "$DRIVER" \
  's@compare/\$base_sha\.\.\.\$sha" --jq .\.behind_by. 2>/dev/null || echo@compare/$LANE_BASE...$sha" --jq '"'"'.behind_by'"'"' 2>/dev/null || echo@' compares_the_fix_against_the_red_tip
mutate "a skipped check counts as fixing the base" "$DECISION" \
  's@\[ "\${seen\[\$name\]:-}" = "success" \]@[ "${seen[$name]:-}" != "failed" ]@' only_a_pass_counts_as_fixing_the_base
mutate "a push-only failure is never looked behind" "$DRIVER" \
  '/^        lane_base_read_required_failing "\$base_sha"$/d' reads_the_required_checks_behind_a_push_only_failure
mutate "the base's required checks are read as a head, so a superseded run reads as failing" "$DRIVER" \
  's@^  local BASE_TIP_READ=1 LANE_BASE_DIAG=.*$@  local LANE_BASE_DIAG=@' reads_the_required_checks_behind_a_push_only_failure
mutate "the required failures are read and never counted" "$DRIVER" \
  's|"\${LANE_BASE_REQ_FAILING\[@\]}")" "\$(printf|"")" "$(printf|' hands_the_required_failures_to_the_count
mutate "the stand-in covers a check that ran and failed on the head" "$DECISION" \
  's@\[ "\${seen\[\$name\]:-}" = "absent" \] && @[ "${seen[$name]:-}" != "success" ] \&\& @' stands_in_only_for_an_absent_non_required_check
mutate "the stand-in covers a required check" "$DECISION" \
  's@ && \[ -z "\${req\[\$name\]+x}" \]@@' stands_in_only_for_an_absent_non_required_check
mutate "a fix wait is never offered a base-health run" "$DRIVER" \
  '/^        lane_base_dispatch_fix "\$num" /d' runs_the_push_only_check_on_the_fix
mutate "the base-health run is offered to every wait, not just a fixes= one" "$DRIVER" \
  's@^      if \[ "\${verdict#wait:base-red fixes=}" != "\$verdict" \]; then$@      if true; then@' runs_the_push_only_check_on_the_fix
mutate "the dispatch decides on the fix verdict instead of the one before it" "$DRIVER" \
  's@ pre_verdict="\$verdict"$@ pre_verdict=""@' runs_the_push_only_check_on_the_fix
mutate "the walk skips the full-tier gate" "$DRIVER" \
  '/^      lane_full_gate "\$num" /d' gates_the_merge_on_the_full_check
mutate "the full-tier gate's answer is thrown away" "$DRIVER" \
  '/^      verdict="\$LANE_FULL_VERDICT"$/d' gates_the_merge_on_the_full_check
mutate "the counts never read the full-check" "$DRIVER" \
  's@ \${LANE_FULL_SINK:+"\$FULL_CHECK"}; do$@; do@' reads_the_full_check_with_the_required_ones
mutate "the walk never opens the full-check sink" "$DRIVER" \
  '/^      LANE_FULL_SINK="\$full_states"$/d' reads_the_full_check_with_the_required_ones
mutate "the full-check falls through into the counts" "$DRIVER" \
  '/>>"\$LANE_FULL_SINK"$/{n;d;}' never_counts_the_full_check_as_required
mutate "a full-check also listed as required stays required" "$DRIVER" \
  's@^    if \[ "\$_n" = "\$FULL_CHECK" \]; then$@    if false; then@' never_counts_the_full_check_as_required
mutate "the callee drops full-check" "$CALLEE" \
  '/^          FULL_CHECK: /d' hands_the_full_tier_inputs_through
mutate "the callee drops full-workflow" "$CALLEE" \
  '/^          FULL_WORKFLOW: /d' hands_the_full_tier_inputs_through
mutate "the callee drops full-batch-max" "$CALLEE" \
  '/^          FULL_BATCH_MAX: /d' hands_the_full_batch_max_through
mutate "full-batch-max defaults on" "$CALLEE" \
  '/^      full-batch-max:$/,/^        type: number$/s/^        default: 0$/        default: 4/' hands_the_full_batch_max_through
mutate "the callee drops full-min-base" "$CALLEE" \
  '/^          FULL_MIN_BASE: /d' hands_the_full_min_base_through
mutate "full-min-base defaults to a sha" "$CALLEE" \
  "/^      full-min-base:\$/,/^        type: string\$/s/^        default: ''\$/        default: 'abcdef1'/" hands_the_full_min_base_through
mutate "an invalid full-min-base is kept" "$DRIVER" \
  "/^if \\[ \"\\\$FULL_MIN_BASE\" = invalid \\]; then\$/,/^fi\$/{/^  FULL_MIN_BASE=''\$/d;}" full_min_base_config_guard
mutate "an invalid full-min-base stops the lane" "$DRIVER" \
  "s/^  FULL_MIN_BASE=''\$/  FULL_MIN_BASE=''; exit 1/" full_min_base_config_guard
mutate "an unusable full-workflow only logs" "$DRIVER" \
  '/^  echo "::error::full-check is /{n;d;}' full_tier_config_guards
mutate "full-batch-max without full-check kills the lane" "$DRIVER" \
  's/^  FULL_BATCH_MAX=0$/  FULL_BATCH_MAX=0; exit 1/' full_tier_config_guards
mutate "a fetch job may dispatch" "$DRIVER" \
  '/^  \[ "\$LANE_WALK_ROLE" = decide \] || return 0$/d' dispatches_only_from_the_deciding_walk
mutate "the dispatch acts as the App" "$DRIVER" \
  's@GH_TOKEN="\$LANE_RERUN_TOKEN" LANE_SNAP=..@LANE_SNAP=..@' dispatches_with_the_run_token
mutate "the one-dispatch-a-pass marker is not cleared at the top of a pass" "$DRIVER" \
  "/^  LANE_BASE_DISPATCH_SPENT=''$/d" dispatches_once_a_pass
mutate "the base fix merges without a word" "$DRIVER" \
  '/merging it as the base fix"$/d' announces_the_base_fix
mutate "a base fix is not recorded" "$DRIVER" \
  '/^    if \[ -n "\$LANE_BASE_RED" \]; then LANE_BASE_FIX_MERGED=1; fi$/d' ends_the_run_after_a_base_fix
mutate "the run loop ignores a base fix" "$DRIVER" \
  's@^    if \[ -n "\$LANE_BASE_FIX_MERGED" \]; then$@    if false; then@' ends_the_run_after_a_base_fix
mutate "a red base batches like a green one" "$DRIVER" \
  's@"\$acted" "\$LANE_BASE_RED")"$@"$acted" "")"@' batches_only_when_the_base_allows_it
mutate "the batch stops honouring the pass deadline" "$DRIVER"   's@^      if lane_pass_expired @      if false \&\& lane_pass_expired @' stops_batching_at_the_pass_deadline
mutate "the base-health gate is removed, so the lane merges onto a red base" "$DRIVER" \
  's@^  if lane_base_is_broken "\$base_sha"; then$@  if false; then@' halts_when_the_base_itself_is_red
mutate "the base-health gate sinks below the walk it exists to skip" "$DRIVER" \
  's@^  if lane_base_is_broken "\$base_sha"; then$@  :  # moved\n@' halts_when_the_base_itself_is_red
mutate "the base-health gate starts halting on a check that merely has not reported" "$DRIVER" \
  's@^  \[ "\${failed:-0}" -gt 0 \]$@  [ $(( ${failed:-0} + ${missing:-0} )) -gt 0 ]@' only_a_definite_failure_halts_the_lane
mutate "the halt stops being explained on the snapshot" "$DRIVER" \
  's@^    printf .> \*\*Halted\.\*\* @    printf '"'"'> \\n@' says_on_the_snapshot_that_it_halted
mutate "the base-health gate reads the merge list rather than its own" "$DRIVER" \
  's%^  local -a REQUIRED=("\${BASE_HEALTH\[@\]}")$%  :%' reads_its_own_list_on_the_base_tip
mutate "an unset base-health list resolves to nothing instead of to the required checks" "$DRIVER" \
  's%^  BASE_HEALTH=("\${REQUIRED\[@\]}")$%  BASE_HEALTH=()%' falls_back_to_the_required_list
mutate "the workflow stops handing the base-health list to the driver" "$CALLEE" \
  's@^          BASE_HEALTH_CHECKS: .*$@          BASE_HEALTH_CHECKS: x@' passes_the_base_health_list_to_the_driver
mutate "a cancelled check on the base tip goes back to counting as red" "$DRIVER" \
  's%^      cancelled | stale)$%      cancelled-never)%' reads_a_cancelled_base_check_as_unanswered
mutate "the base-tip reading mode is set for the merge path too" "$DRIVER" \
  's%^  local BASE_TIP_READ=1$%BASE_TIP_READ=1%' sets_the_base_tip_handle_only_in_the_gate
mutate "the batch stops re-reading the base between merges" "$DRIVER" \
  's@^        if ! lane_base_is_vouched "\$tip_now" "\$tip_at"; then$@        if false; then@' waits_for_the_tip_between_merges
mutate "only the batch waits, and the next pass merges anyway" "$DRIVER" \
  's@^  if \[ -z "\$LANE_BASE_RED" \] && ! lane_base_is_vouched "\$base_sha" "\$base_at"; then$@  if false; then@' waits_for_the_tip_at_the_top_of_a_pass
mutate "a green base skips the wait as if it were red" "$DRIVER" \
  's@^  if \[ -z "\$LANE_BASE_RED" \] && @  if [ -n "$LANE_BASE_RED" ] \&\& @' waits_for_the_tip_at_the_top_of_a_pass
mutate "the wait for a base-health answer loses its ceiling" "$DRIVER" \
  's@^  if \[ "\$age" -ge "\$BASE_HEALTH_GRACE" \]; then$@  if false; then@' the_wait_for_an_answer_is_bounded
mutate "the staleness window becomes on-by-default for the whole fleet" "$DRIVER" \
  's@^BASE_HEALTH_MAX_STALENESS=.*$@BASE_HEALTH_MAX_STALENESS="${BASE_HEALTH_MAX_STALENESS:-1800}"@' the_staleness_window_is_off_by_default
mutate "an explicit 0 no longer turns the window off" "$DRIVER" \
  's@\[ "\$BASE_HEALTH_MAX_STALENESS" -gt 0 \]@true@g' the_staleness_window_is_off_by_default
mutate "the hop cap goes back to five" "$DRIVER" \
  's@^BASE_HEALTH_MAX_HOPS=.*$@BASE_HEALTH_MAX_HOPS="${BASE_HEALTH_MAX_HOPS:-5}"@' the_hop_cap_defaults_to_fifty_and_is_bounded
mutate "the workflow turns the window on for the whole fleet" "$CALLEE" \
  '/^      base-health-max-staleness-seconds:$/,/^        default:/s@^        default: .*$@        default: 1800@' the_callee_defaults_match_the_driver
mutate "the workflow keeps five hops while the driver walks fifty" "$CALLEE" \
  '/^      base-health-max-hops:$/,/^        default:/s@^        default: .*$@        default: 5@' the_callee_defaults_match_the_driver
mutate "the window stays open after the lane has merged" "$DRIVER" \
  's@^        LANE_MERGED_THIS_RUN=1$@        :@' the_staleness_window_closes_after_the_lane_merges
mutate "a red ancestor stops halting the walk" "$DRIVER" \
  's@^      1) LANE_VOUCH_RED=1; return 1 ;;$@      1) : ;;@' a_red_ancestor_inside_the_window_halts_the_lane
mutate "the ancestor walk loses its age bound" "$DRIVER" \
  's@^    \[ "\$age" -lt "\$BASE_HEALTH_MAX_STALENESS" \] || break$@    :@' the_window_walk_is_bounded
mutate "the workflow stops handing the staleness window to the driver" "$CALLEE" \
  's@^          BASE_HEALTH_MAX_STALENESS: .*$@          BASE_HEALTH_MAX_STALENESS: 0@' passes_the_staleness_window_to_the_driver
mutate "the hold on a later unfinished suite loses its ceiling again" "$DRIVER" \
  's@^NEWER_INCOMPLETE_MAX_STALENESS=.*$@NEWER_INCOMPLETE_MAX_STALENESS="${NEWER_INCOMPLETE_MAX_STALENESS:-0}"@' the_newer_incomplete_hold_is_bounded
mutate "the staleness escape moves out beside the hold instead of guarding it" "$DRIVER" \
  's@^          else$@          fi\n          if false; then@' the_bound_can_only_decline_the_downgrade
mutate "the bound is measured against the oldest holding suite" "$DRIVER" \
  's@sort_by(\[\.created_at, \.id\]) | \.\[-1\]\.created_at@sort_by([.created_at, .id]) | .[0].created_at@' the_bound_reads_the_newest_holding_suite
mutate "an undated holding suite is treated as infinitely old" "$DRIVER" \
  's@newer_at: (if (\$undated | length) > 0 then ""@newer_at: (if false then ""@' the_bound_reads_the_newest_holding_suite
mutate "the expired hold stops annotating the run" "$DRIVER" \
  's@^            echo "::warning::lane: \$sha — check@            : "lane: $sha — check@' the_expired_hold_warns
mutate "the workflow stops handing the hold bound to the driver" "$CALLEE" \
  's@^          NEWER_INCOMPLETE_MAX_STALENESS: .*$@          NEWER_INCOMPLETE_MAX_STALENESS: 0@' passes_the_hold_bound_to_the_driver
mutate "armed-ness starts being decided against the tip the merge just made" "$DRIVER" \
  's@^  if \[ "\$LANE_BASE_VERDICT" = .inert. \]; then LANE_BASE_ARMED=..; else LANE_BASE_ARMED=1; fi$@  :@' decides_armed_ness_before_the_batch_moves_the_tip
mutate "an unwatched base becomes indistinguishable from an unanswered one" "$DRIVER" \
  "s@^    LANE_BASE_VERDICT='inert'\$@    LANE_BASE_VERDICT='unanswered'@" tells_an_unanswered_tip_from_an_unwatched_one
mutate "a refused action no longer ends the batch" "$DRIVER" \
  's@^      \[ "\$take_rc" -eq 2 \] || break$@      :@' ends_the_batch_on_a_refusal
mutate "gh's stderr goes back to the log instead of the annotation" "$DRIVER" \
  's@ --silent 2>&1)"@ --silent)"@' quotes_what_github_actually_said
mutate "the workflows-permission refusal stops being named" "$DRIVER" \
  "s@^    \*'workflows'\*permission\*)\$@    *'workflows-never'*permission*)@" names_the_workflows_permission_refusal
mutate "the required-status-check refusal stops being named" "$DRIVER" \
  "s@^    \*'Required status check'\*'is expected'\*|@    *'Required status check-never'*'is expected'*|@" names_the_required_status_check_refusal
mutate "the count form of the required-status-check refusal stops being named" "$DRIVER" \
  "s@|\*'required status checks are expected'\*)\$@)@" names_the_required_status_check_refusal
mutate "a merge:ready pull request the pass does not reach goes unexplained" "$DRIVER" \
  's@^  lane_log_unacted "\$ranked" "\$handled" "\$stop_reason"$@  :@' logs_every_unacted_merge
mutate "the required-status-check refusal stops commenting on the pull request" "$DRIVER" \
  's@already_commented_refusal "\$num" "\$sha"@false@' names_the_required_status_check_refusal
mutate "the failing-status-check refusal stops being named" "$DRIVER" \
  "s@^    \*'Required status check'\*'is failing'\*)\$@    *'Required status check-never'*'is failing'*)@" names_the_failing_status_check_refusal
mutate "the review-requirement refusal stops being named" "$DRIVER" \
  "s@^    \*'code owner review'\*@    *'code owner review-never'*@" names_the_review_refusal
mutate "the unasked comparison starts reporting itself as up to date" "$DRIVER" \
  "s@^      behind_cell='n/a'\$@      behind_cell=\"\$behind\"@" says_when_it_did_not_ask_how_far_behind

mutate "the comparison error is swallowed again" "$DRIVER" \
  's@2>"\$cmp_err"@2>/dev/null@' reports_why_the_comparison_failed
mutate "the moved-base guard is removed" "$DRIVER" \
  's@\[ "\$base_now" != "\$base_sha" \]@false@' refuses_a_base_that_moved
mutate "the tip re-read stops being retried" "$DRIVER"   's@^LANE_BASE_READ_ATTEMPTS=3@LANE_BASE_READ_ATTEMPTS=1@' retries_the_base_tip_read
mutate "the release stops being recorded per sha" "$DRIVER" \
  's@merge-lane:released:@merge-lane-released@' announces_a_release_once

mutate "the job summary stops being written" "$DRIVER" \
  's@^publish_step_summary$@# publish_step_summary@' publishes_the_queue_where_it_costs_nothing
mutate "an unwritable status issue starts failing the run" "$DRIVER" \
  's@::warning::could not update the queue issue@::error::could not update issue@' survives_an_unpublishable_status_issue
mutate "the status issue is written without checking what it is" "$DRIVER" \
  's@if \[ "\$kind" != "issue" \]; then@if false; then@' refuses_to_overwrite_a_pull_request_body
mutate "the unreadable candidates drop out of the view" "$DRIVER" \
  's@^        queue_row 8 "\$num" "\$title" wait:base-comparison-unreadable.*@        :@' shows_the_candidates_it_could_not_judge
mutate "the queue is accumulated across passes instead of reset" "$DRIVER" \
  's@^  QUEUE_ROWS=()$@  :@' snapshots_the_pass_that_just_ran
mutate "a queue field goes in raw" "$DRIVER" \
  's@"\$(qf "\$3")"@"\$3"@' never_writes_an_empty_queue_field

mutate "an input description gets an expression written into it again" "$CALLEE" \
  's@`vars.MERGE_LANE_REQUIRE_LABEL || .ready-to-merge.`, in an expression.@`${{ vars.MERGE_LANE_REQUIRE_LABEL }}`.@' \
  declares_its_inputs_without_a_live_expression

mutate "status-issue stops reaching the driver" "$CALLEE" \
  's@^          STATUS_ISSUE: .*@          X_UNUSED: 0@' passes_the_status_issue_to_the_driver

mutate "the list read stops carrying the label, so the gate needs a per-pull-request call again" "$DRIVER" \
  's@((\.labels // \[\]) | map(\.name) | join(","))@""@' \
  gates_on_the_label_before_it_spends_anything
mutate "the cheap gate goes back to reading the detail copy, below the calls it exists to avoid" "$DRIVER" \
  's@",\$list_labels," != @",$labels," != @' \
  gates_on_the_label_before_it_spends_anything
mutate "the pin waiver stops asking who wrote the pull request, so any unlabelled one is waived" "$DRIVER" \
  's@^  \[ "\$author" = "\$PIN_BUMP_ACTOR" \] || return 1@  :@' \
  waives_the_label_only_for_a_pin_only_diff
mutate "the pin waiver stops refusing a changed line that is not a pin" "$DRIVER" \
  's@\*uses:\*"\$PIN_BUMP_REPO/\.github/workflows/"\*) saw_pin=1 ;;@*) saw_pin=1 ;;@' \
  waives_the_label_only_for_a_pin_only_diff
mutate "the pin waiver arms itself by default" "$DRIVER" \
  's@^PIN_BUMP_ACTOR="\${PIN_BUMP_ACTOR:-}"@PIN_BUMP_ACTOR="${PIN_BUMP_ACTOR:-dependabot[bot]}"@' \
  the_pin_waiver_is_off_by_default
mutate "the authoritative gate forgets the waiver the cheap one granted" "$DRIVER" \
  's@if \[ "\$pin_waiver" -eq 0 \] && \[ -n "\$REQUIRE_LABEL" \]@if [ -n "$REQUIRE_LABEL" ]@' \
  the_pin_waiver_is_asked_only_when_the_label_is_missing
mutate "the pin waiver stops reaching the driver" "$CALLEE" \
  's@^          PIN_BUMP_ACTOR: .*@          X_UNUSED_PIN: 0@' \
  passes_the_pin_waiver_to_the_driver

mutate "the authoritative gate sinks back below the loop that sleeps" "$DRIVER" \
  's@",\$labels," != @",$detail_labels," != @' \
  skips_before_it_sleeps

# A SETTLED-RED HEAD IS DISMISSED ON ITS CHECKS ALONE, AND ONCE PER RUN.
#
# The decision itself — which counts prove a head cannot be acted on, and that
# dismissing it leaves the ranking alone — is exercised in
# `merge-lane-decision.selftest.sh`. These pin the WIRING, one property each, so
# a mutation of one cannot be absorbed by another.
counts_the_checks_before_the_detail_read() {
  local code
  code="$(code_of "$1")"
  matches "$code" '^    if lane_settled_red "\$green" "\$missing" "\$failed" "\$pending"; then$' || return 1
  before "$code" '^    if lane_settled_red "\$green" "\$missing" "\$failed" "\$pending"; then$' 'mapfile -t detail_lines' || return 1
  before "$code" '^    if lane_settled_red "\$green" "\$missing" "\$failed" "\$pending"; then$' '^      age=\$\(\(now - activity\)\)$' || return 1
  before "$code" 'counted_sha="\$sha"$' '^    if lane_settled_red '
}
dismisses_only_what_the_rule_refuses() {
  local code
  code="$(code_of "$1")"
  matches "$code" '^      if ! lane_admits "\$settled_verdict"; then$' || return 1
  before "$code" '^      if ! lane_admits "\$settled_verdict"; then$' 'LANE_SETTLED\[\$num\]="\$sha\|\$LANE_PASS_NO\|\$green\|\$settled_verdict"'
}
carries_a_settled_head_only_on_the_same_sha() {
  local code
  code="$(code_of "$1")"
  matches "$code" '^    if \[ -n "\$carried_sha" \] && \[ "\$carried_sha" = "\$sha" \]; then$' || return 1
  matches "$code" '^declare -A LANE_SETTLED=\(\)$'
}
carries_after_the_list_gates() {
  local code
  code="$(code_of "$1")"
  before "$code" '^    if \[ "\$draft" = "true" \]; then$' '^    if \[ -n "\$carried_sha" \] && ' || return 1
  before "$code" '",\$list_labels," != ' '^    if \[ -n "\$carried_sha" \] && '
}
recounts_on_a_head_that_moved() {
  local code
  code="$(code_of "$1")"
  matches "$code" '^    if \[ "\$sha" != "\$counted_sha" \]; then$' || return 1
  before "$code" 'sha="\$\{detail_lines\[2\]\}"' '^    if \[ "\$sha" != "\$counted_sha" \]; then$' || return 1
  before "$code" '^    if \[ "\$sha" != "\$counted_sha" \]; then$' 'verdict="\$\(lane_verdict "\$isdraft"'
}
says_what_it_did_not_read() {
  local code
  code="$(code_of "$1")"
  matches "$code" 'echo "lane: #\$num \$settled_verdict .*were not read' || return 1
  matches "$code" 'echo "lane: #\$num \$carried_verdict .*not re-read' || return 1
  [ "$(printf '%s\n' "$code" | grep -cE 'queue_row "8:\$\(printf .%03d. "\$settled_priority"\)')" -eq 2 ]
}
check counts_the_checks_before_the_detail_read "$DRIVER" "a head whose required checks have all finished with one failed still pays the mergeability read, its sleeps, the head-commit read and the base comparison before being told skip:red"
check dismisses_only_what_the_rule_refuses "$DRIVER" "a head is dismissed on its check counts without asking the rule whether that verdict is one the lane acts on"
check carries_a_settled_head_only_on_the_same_sha "$DRIVER" "a later pass of the run re-reads every settled head, or carries one forward across a push"
check carries_after_the_list_gates "$DRIVER" "a settled head is carried forward ahead of the draft or label gate, so a pull request that became a draft or lost its label still reads skip:red"
check recounts_on_a_head_that_moved "$DRIVER" "the merge is decided on check counts taken from a head sha the pull request no longer has"
check says_what_it_did_not_read "$DRIVER" "a pull request the lane did not read in full is logged, or shown in the queue, as if it had been"
mutate "a settled head goes back to paying the detail read first" "$DRIVER" \
  's@^    if lane_settled_red "\$green" "\$missing" "\$failed" "\$pending"; then$@    if false; then@' \
  counts_the_checks_before_the_detail_read
mutate "the head sha the checks were counted on is no longer remembered" "$DRIVER" \
  's@ counted_sha="\$sha"$@ counted_sha=""@' \
  counts_the_checks_before_the_detail_read
mutate "a settled head is dismissed without asking the rule" "$DRIVER" \
  's@^      if ! lane_admits "\$settled_verdict"; then$@      if true; then@' \
  dismisses_only_what_the_rule_refuses
mutate "a settled head is carried forward whatever its head sha now is" "$DRIVER" \
  's@^    if \[ -n "\$carried_sha" \] && \[ "\$carried_sha" = "\$sha" \]; then$@    if [ -n "$carried_sha" ]; then@' \
  carries_a_settled_head_only_on_the_same_sha
mutate "the settled map becomes a plain variable" "$DRIVER" \
  's@^declare -A LANE_SETTLED=()$@LANE_SETTLED=()@' \
  carries_a_settled_head_only_on_the_same_sha
mutate "a moved head is merged on the old head's check counts" "$DRIVER" \
  's@^    if \[ "\$sha" != "\$counted_sha" \]; then$@    if false; then@' \
  recounts_on_a_head_that_moved
mutate "the dismissal stops saying what it did not read" "$DRIVER" \
  's@were not read: none of them can make it actionable@@' \
  says_what_it_did_not_read
mutate "the carried verdict stops saying it was not re-read" "$DRIVER" \
  's@ — not re-read: settled on this head@ — settled on this head@' \
  says_what_it_did_not_read

check skips_a_draft_before_it_spends_anything "$DRIVER" "a draft pays a detail read, a head-commit read and both check surfaces for a verdict the list already carried, and a repository full of stale drafts spends the fleet's shared App quota"
check counts_what_it_spends "$DRIVER" "the lane does not count its API calls, so an exhausted shared quota cannot be attributed to the repository that spent it"
check stops_short_of_an_exhausted_quota "$DRIVER" "a pass starts on an almost-empty shared quota, goes blind part-way, and spends the calls another repository needed to merge"
check passes_the_quota_floor_to_the_driver "$CALLEE" "quota-floor is declared but never reaches the driver"
check tells_a_rate_limit_from_a_missing_grant "$DRIVER" "a rate-limited status read tells the operator to grant a permission the App already has"
mutate "a draft goes back to being judged after the per-candidate reads" "$DRIVER" \
  's@^    if \[ "\$draft" = "true" \]; then$@    if false; then@' \
  skips_a_draft_before_it_spends_anything
check skips_a_fork_before_it_spends_anything "$DRIVER" "a pull request from another repository is the lane's to merge, when a person is meant to merge it by hand"
mutate "a fork is a candidate like any other" "$DRIVER" \
  's@grep -qxF -- "\$num" "\$LANE_SNAP/forks"@false@' \
  skips_a_fork_before_it_spends_anything
mutate "a missing list of forks reads as no forks" "$DRIVER" \
  's@\[ ! -f "\$LANE_SNAP/forks" \] ||@false ||@' \
  skips_a_fork_before_it_spends_anything
mutate "the call counter is bypassed" "$DRIVER" \
  's@printf \. >>"\$LANE_CALLS"@:@' \
  counts_what_it_spends
mutate "the quota guard is dropped from the run loop" "$DRIVER" \
  's@^  if ! lane_quota_allows "pass start"; then$@  if false; then@' \
  stops_short_of_an_exhausted_quota
mutate "the quota floor stops reaching the driver" "$CALLEE" \
  's@^          QUOTA_FLOOR: .*@          X_UNUSED_QUOTA: 0@' \
  passes_the_quota_floor_to_the_driver
mutate "the rate-limit 403 is reported as a missing grant again" "$DRIVER" \
  "s@grep -qi 'rate limit' \"\\\$status_err\"@false@" \
  tells_a_rate_limit_from_a_missing_grant

mutate "the pass loses its deadline and waits for the job's ceiling instead" "$DRIVER" \
  's@^    if \[ -z "\$LANE_REPLAY" \] \&\& lane_pass_expired @    if false \&\& lane_deadline_gone @' \
  stops_walking_when_the_pass_runs_out_of_time
mutate "the truncation flag goes back to 0, so a pass that read NOTHING reports as complete" "$DRIVER" \
  's@truncated_at=-1@truncated_at=0@' \
  stops_walking_when_the_pass_runs_out_of_time
mutate "a truncated pass downgrades to a notice, which writes no annotation" "$DRIVER" \
  's@::warning::lane: pass truncated@::notice::lane: pass truncated@' \
  stops_walking_when_the_pass_runs_out_of_time
mutate "the truncation stops saying how much of the list it read" "$DRIVER" \
  's@read \$read_count of \$total@stopped early@' \
  stops_walking_when_the_pass_runs_out_of_time

mutate "the pull request list swallows its exit status, so a blind lane reports a quiet day" "$DRIVER" \
  's@|| ! prs_raw="\$(lane_snapshot @|| prs_raw="$(lane_snapshot @' \
  fails_closed_on_an_unreadable_pull_request_list
mutate "the record-shape assertion is dropped, so a short read slides every field" "$DRIVER" \
  's|pr_fields\[@\]} % 6)) -ne 0|pr_fields[@]} % 6)) -ne 999|' \
  fails_closed_on_an_unreadable_pull_request_list

mutate "the pass budget stops reaching the driver" "$CALLEE" \
  's@PASS_BUDGET: [$][{][{] inputs.pass-budget-seconds [}][}]@PASS_BUDGET_UNUSED: ${{ inputs.pass-budget-seconds }}@' \
  passes_the_pass_budget_to_the_driver
mutate "the pass budget is raised past the job's own ceiling" "$CALLEE" \
  's@^        default: 600$@        default: 1800@' \
  the_lane_runs_out_of_time_before_the_job_does
mutate "the job timeout is cut below the pass budget" "$CALLEE" \
  's@^    timeout-minutes: 15$@    timeout-minutes: 5@' \
  the_lane_runs_out_of_time_before_the_job_does

mutate "the documented example loses its concurrency block" "$DOC" \
  's@^concurrency:@# concurrency:@' documented_example_survives_the_consumer_gates
mutate "the documented example loses its RUNNER7 declaration" "$DOC" \
  's@# remote-reusable-allowed@# remote-reusable-was-allowed@' documented_example_survives_the_consumer_gates
mutate "the documented label gate goes back to the bare variable, which is empty when unset" "$DOC" \
  "s@require-label: \\\${{ vars.MERGE_LANE_REQUIRE_LABEL || 'ready-to-merge' }}@require-label: \\\${{ vars.MERGE_LANE_REQUIRE_LABEL }}@" \
  documented_label_gate_fails_closed

# ---------------------------------------------------------------------------
# The automated-review gate.
#
# This is the one gate in the lane that FAILS OPEN, and the properties worth
# asserting are all about keeping that honest. Two ways to get it wrong:
#
#   1. It stops being bounded — a reviewer that never answers then holds every
#      green pull request in the fleet forever, which is a vendor's billing
#      page acquiring merge authority. Nothing about a hold announces itself,
#      so this failure is silent by construction.
#   2. It stops being paid for — the reads move out of the `merge:ready` arm
#      and become two API calls on every open pull request on every pass, which
#      is exactly the cost that had the lane killed by its own job timeout on
#      one consumer (#444).
#
# And one that is not a failure mode at all: the gate cannot approve anything.
# It only ever converts a `merge` into a `wait`.
# ---------------------------------------------------------------------------

# The wait is bounded, and the expiry says so out loud. A hold with no grace and
# no annotation is the deadlock above.
the_review_wait_is_bounded() {
  local code
  code=$(code_of "$1")
  matches "$code" 'lane_review_gate .*REVIEW_GRACE' || return 1
  matches "$code" 'REVIEW_GRACE="\$\{REVIEW_GRACE:-[0-9]+\}"' || return 1
  # `#$action_num`, not `#$num`: the annotation is written where the merge is
  # taken, not where the candidate is classified. The walk sees every expired
  # candidate and merges at most one of them, so an annotation written in the
  # walk claims merges that never happen — and this is the surface an operator
  # reads to decide the reviewer is down.
  matches "$code" '::warning::lane: #\$action_num merging UNREVIEWED'
}

# The verdict has to SURVIVE the walk to be sayable at the merge. It rides the
# candidate tuple; a tuple that drops the field turns the annotation into a
# permanently empty string and the detection surface goes quiet rather than
# noisy — the failure direction that is never noticed.
the_unreviewed_verdict_reaches_the_merge() {
  local code
  code=$(code_of "$1")
  matches "$code" 'candidates\+=\("\$key.*\$unreviewed"\)' || return 1
  matches "$code" 'read -r _ action_num action_sha action_verdict action_unreviewed' || return 1
  matches "$code" 'if \[ -n "\$action_unreviewed" \]; then'
}

# Only a pull request the lane has already decided to merge pays for the two
# reads. `#444` is what this costs when it is wrong.
the_review_gate_is_asked_only_of_a_ready_merge() {
  local code
  code=$(code_of "$1")
  matches "$code" '\[ "\$\{verdict%%:\*\}" = "merge" \]' || return 1
  before "$code" 'verdict="\$\(lane_verdict' 'read -r answered unavailable'
}

# An unreadable surface is not an unanswered one. `review_answered` returning 0
# on a rate limit would hold a green pull request for the whole grace on every
# pass and then merge it with a warning that names the wrong cause.
an_unreadable_review_surface_is_not_an_unanswered_one() {
  local code n
  code=$(code_of "$1")
  n=$(printf '%s\n' "$code" | grep -cE '^    echo "-1 0 0"$')
  [ "${n:-0}" -eq 2 ]
}

# A REVIEWER THAT CANNOT REVIEW HAS ANSWERED, and the lane must stop waiting for
# it. Copilot reports a rate limit by CONCLUDING ITS OWN CHECK RUN red against
# the head sha and publishing neither a review nor a comment — measured
# 2026-08-30, on every pull request in the fleet at once, for seven hours.
# Without this surface each of those pull requests burns the full grace and then
# merges with a warning naming a cause that is not the cause.
#
# Three things have to hold together, and the last is the one that matters:
# only a NON-GREEN conclusion counts. A reviewer that ran and had something to
# say also concludes its check run — green — and its findings arrive on the two
# surfaces above a moment later. Counting that would discharge the gate ahead of
# the review it exists to wait for, which is worse than the delay it fixes.
a_reviewer_that_declined_counts_as_answered() {
  local code
  code=$(code_of "$1")
  matches "$code" 'commits/\$sha/check-runs\?per_page=100' || return 1
  matches "$code" 'conclusion != "success"' || return 1
  # The login is `x[bot]`; the check run is named `x`.
  matches "$code" 'grep -cxF -- "\$\{bot%\\\[bot\\\]\}"' || return 1
  # Counted separately as well as into `answered`, or the log cannot tell a
  # reviewed pull request from one nobody could review.
  matches "$code" 'u=\$\(\(u \+ 1\)\)' || return 1
  matches "$code" 'echo "\$n \$u \$s"'
}

# A REVIEWER THAT READ AN EARLIER COMMIT IS NOT A REVIEWER THAT IS DOWN, and
# until this counter existed both printed `answered=0`. Copilot reviews the
# first push and stops — fourteen of fifteen merged multi-commit pull requests
# in the fleet had no Copilot review on the head that landed — so the annotation
# documented as "a reviewer is down, go look" was firing on a healthy reviewer
# that was simply never asked again. `pr-guard` asks; this is what says so when
# that did not work.
#
# `stale` must stay DISJOINT from `answered`: a review of an older tree says
# nothing about the new one, and counting it would merge ahead of the review the
# gate exists to wait for. The `continue` above it is what keeps that true.
a_review_of_an_earlier_commit_is_counted_but_not_answered() {
  local code
  code=$(code_of "$1")
  matches "$code" 's=\$\(\(s \+ 1\)\)' || return 1
  # Reached only after every answer arm has declined it.
  before "$code" 'u=\$\(\(u \+ 1\)\)' 's=\$\(\(s \+ 1\)\)' || return 1
  # Rides to the gate, and the gate is what puts it in the verdict line.
  matches "$code" 'lane_review_gate .*"\$unavailable" "\$stale"' || return 1
  # And the annotation reads it, or the operator is sent to the wrong place.
  matches "$code" "\\*' stale='\\*)" || return 1
  # BOTH surfaces, exactly as the answer arms above read both. A reviewer whose
  # only surface is a summary comment would otherwise never be stale, however
  # many earlier commits it had spoken about, and the annotation would go back
  # to naming an outage that is not happening — for precisely the reviewer this
  # function grew its second surface to accommodate.
  #
  # ANCHORED ON THE `||`, and that is the whole assertion. Written without it,
  # this matched the `answered` arm forty lines up — which reads `$comments`
  # too — so it passed with the stale arm reading one surface, which is the
  # exact defect it claims to exclude. Mutation-checked: swapping `$comments`
  # for `$reviews` on this line must turn it red.
  matches "$code" '\|\| printf .%s.n. "[$]comments"'
}

# A clean Codex review publishes no review object at all — only a summary
# comment naming the commit. Reading one surface holds every clean pull request
# for the full grace and then warns that nobody reviewed it.
both_review_surfaces_are_read() {
  local code
  code=$(code_of "$1")
  matches "$code" 'pulls/\$num/reviews' || return 1
  matches "$code" 'issues/\$num/comments\?per_page=100' || return 1
  matches "$code" 'grep -cF -- "\$short"'
}

# The clock starts when CI went green, not when the branch was pushed. The
# commit date would charge a pull request for its own CI run and expire the
# grace before the first pass on anything opened yesterday.
the_review_clock_starts_at_green() {
  local code
  code=$(code_of "$1")
  matches "$code" 'check-runs\?per_page=100' || return 1
  matches "$code" 'select\(\.completed_at\)'
}

# A REQUIRED CONTEXT MAY BE A LEGACY COMMIT STATUS, and `check_counts` already
# accepts one — so a repository whose required contexts are all statuses is a
# supported configuration with no check-runs at all. Read only the check-run
# surface and that repository has no clock: empty reads as expired, and the hold
# ends the moment it begins. The failure is silent on both sides, which is why it
# is asserted here rather than left to a repository to discover.
the_review_clock_reads_the_commit_status_surface() {
  local code
  code=$(code_of "$1")
  matches "$code" 'commits/\$sha/status\?per_page=100' || return 1
  matches "$code" '\.statuses\[\]' || return 1
  matches "$code" 'select\(\.updated_at\)'
}

# And it counts only the checks the operator called required. Unfiltered, a slow
# optional job or a coverage bot moves the clock forward and holds a green pull
# request past the configured grace — the same list `check_counts` judges, or
# the two disagree about when the pull request went green.
the_review_clock_is_confined_to_the_required_contexts() {
  local code
  code=$(code_of "$1")
  matches "$code" '--argjson req' || return 1
  matches "$code" 'inside\(\$req\)'
}

passes_the_review_gate_to_the_driver() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      review-bots:' || return 1
  matches "$code" '^      review-grace-seconds:' || return 1
  matches "$code" 'REVIEW_BOTS_INPUT: \$\{\{ inputs.review-bots \}\}' || return 1
  matches "$code" 'REVIEW_GRACE: \$\{\{ inputs.review-grace-seconds \}\}'
}

check the_review_wait_is_bounded "$DRIVER" "the wait for an automated review has no ceiling or expires silently, so a reviewer that stops answering — a Codex account out of credits is the ordinary way — holds every green pull request in the fleet with nothing in any log saying why"
check the_review_gate_is_asked_only_of_a_ready_merge "$DRIVER" "the review reads happen before the merge verdict, so every open pull request pays two API calls per pass and the cost tracks the size of the repository — the #444 defect, rebuilt"
check an_unreadable_review_surface_is_not_an_unanswered_one "$DRIVER" "an unreadable review surface counts as nobody having answered, so a rate limit holds a green pull request for the whole grace and then blames the reviewer"
check both_review_surfaces_are_read "$DRIVER" "only the review surface is read, so a Codex review that found nothing — which publishes a summary comment and no review — reads as no review at all"
check a_reviewer_that_declined_counts_as_answered "$DRIVER" "a reviewer that reported it CANNOT review — a rate-limited Copilot, which fails its own check run and publishes nothing else — is still waited for, so every green pull request in the fleet burns the full grace and then merges with a warning blaming the wrong thing"
check a_review_of_an_earlier_commit_is_counted_but_not_answered "$DRIVER" "a reviewer that read an EARLIER commit here reads identically to a reviewer that is down, so every moved head merges with an annotation sending an operator to check a vendor outage that is not happening"
check the_review_clock_starts_at_green "$DRIVER" "the review grace is measured from something other than the last check finishing, so a pull request opened yesterday exhausts it before the reviewer is even asked"
check the_review_clock_reads_the_commit_status_surface "$DRIVER" "the review clock reads only the check-run surface, so a repository whose required contexts are legacy commit statuses has no clock at all — the grace expires the instant it is armed and the gate waits for nobody, with nothing in any log saying so"
check the_review_clock_is_confined_to_the_required_contexts "$DRIVER" "the review clock counts any check at all, so a slow optional job or a coverage bot moves it forward and holds a green pull request well past the grace the operator configured"
check the_unreviewed_verdict_reaches_the_merge "$DRIVER" "the unreviewed verdict does not survive the walk, so the annotation an operator reads to spot a reviewer that has stopped answering is written empty or not at all"
check passes_the_review_gate_to_the_driver "$CALLEE" "the workflow declares the review gate but never hands it to the driver, so a repository that arms it merges unreviewed and nothing says so"

mutate "the review gate loses its grace and becomes an unbounded hold" "$DRIVER" \
  's|"\$review_age" "\$REVIEW_GRACE"|"$review_age" ""|' \
  the_review_wait_is_bounded
mutate "merging unreviewed downgrades to a notice, which writes no annotation" "$DRIVER" \
  's@::warning::lane: #\$action_num merging UNREVIEWED@::notice::lane: #$action_num merging UNREVIEWED@' \
  the_review_wait_is_bounded
mutate "the unreviewed verdict stops riding the candidate tuple" "$DRIVER" \
  's@	\$unreviewed")@")@' \
  the_unreviewed_verdict_reaches_the_merge
mutate "the review reads stop being confined to a ready merge" "$DRIVER" \
  's|= "merge" \]; then|= "" ]; then|' \
  the_review_gate_is_asked_only_of_a_ready_merge
mutate "a review of an earlier commit stops being counted, so it reads as an outage" "$DRIVER" \
  's@s=$((s + 1))@:@' \
  a_review_of_an_earlier_commit_is_counted_but_not_answered
mutate "the stale count stops riding to the gate, so no verdict line carries it" "$DRIVER" \
  's@"$unavailable" "$stale"@"$unavailable"@' \
  a_review_of_an_earlier_commit_is_counted_but_not_answered
mutate "an unreadable review surface starts counting as zero answers" "$DRIVER" \
  's@^    echo "-1 0 0"$@    echo "0 0 0"@' \
  an_unreadable_review_surface_is_not_an_unanswered_one
mutate "the declined-reviewer surface is dropped, so a rate limit reads as silence" "$DRIVER" \
  's@commits/\$sha/check-runs?per_page=100@commits/$sha/check-runs-unused?per_page=100@' \
  a_reviewer_that_declined_counts_as_answered
mutate "a GREEN reviewer check run starts discharging the gate ahead of its own review" "$DRIVER" \
  's@select(.conclusion != "success" and@select(.conclusion != "no-such-conclusion" and@' \
  a_reviewer_that_declined_counts_as_answered
mutate "the comment surface is dropped, so a clean review reads as no review" "$DRIVER" \
  's@issues/\$num/comments?per_page=100@issues/$num/comments-unused?per_page=100@' \
  both_review_surfaces_are_read
mutate "the review clock goes back to when the checks started" "$DRIVER" \
  's@select(.completed_at) | {name: .name, at: .completed_at}@select(.started_at) | {name: .name, at: .started_at}@' \
  the_review_clock_starts_at_green
mutate "the review clock drops the commit-status surface" "$DRIVER" \
  's@commits/\$sha/status?per_page=100@commits/$sha/status-unused?per_page=100@' \
  the_review_clock_reads_the_commit_status_surface
mutate "the review clock stops confining itself to the required contexts" "$DRIVER" \
  's@select(\[.name\] | inside(\$req))@select(true)@' \
  the_review_clock_is_confined_to_the_required_contexts
mutate "the review bots stop reaching the driver" "$CALLEE" \
  's@REVIEW_BOTS_INPUT: [$][{][{] inputs.review-bots [}][}]@REVIEW_BOTS_UNUSED: ${{ inputs.review-bots }}@' \
  passes_the_review_gate_to_the_driver


# ---------------------------------------------------------------------------
# BEHAVIOURAL CASES: `check_counts` RUN, NOT READ.
#
# Everything above this line asserts on the TEXT, for the reason the header
# gives — a `workflow_run` workflow cannot be exercised by the pull request that
# changes it. That reasoning covers the WIRING. It does not cover the
# CLASSIFIER, and the cost of pretending it did is on the record: the first
# attempt at the check_suite correlation passed 221 text assertions while
# resolving every required check on its own head commit to `absent`, which would
# have stopped the lane in every consuming repository with more than one
# workflow file. A property nothing executes is a property nothing tests.
#
# So `check_counts` is lifted out of the driver by name — the idiom
# `controller-scope.selftest.sh` already uses — and run against fixtures that
# are REAL GitHub payload shapes, through the driver's own `--jq` projections:
# the `gh` stub takes the `--jq` program out of the arguments it was called with
# and applies it to the fixture, so the projections are under test too and a
# fixture cannot drift into a shape the API never produces.
#
# THE SUITE SHAPES BELOW ARE MEASURED, NOT INVENTED. Case 1 is this change's own
# first head sha; case 2 is a consumer's PR #1354 (ci-runner-infra#955);
# case 3 is the same consumer's PR #1582.
# ---------------------------------------------------------------------------
_bh_suite() { # <id> <app> <status> <created_at>
  printf '{"id":%s,"app":{"slug":"%s"},"status":"%s","created_at":"%s"}' "$1" "$2" "$3" "$4"
}
_bh_run() { # <name> <status> <conclusion-json> <completed_at-json> <app> <suite-id>
  printf '{"name":"%s","status":"%s","conclusion":%s,"completed_at":%s,"started_at":null,"app":{"slug":"%s"},"check_suite":{"id":%s}}' \
    "$1" "$2" "$3" "$4" "$5" "$6"
}

# Runs in a COMMAND SUBSTITUTION, which is a subshell — so the `gh` stub and the
# evalled `check_counts` die with it and cannot reach any assertion above. One
# line per case on stdout; the caller turns those into ok/bad.
behavioural_check_counts_cases() {
  if ! command -v jq >/dev/null 2>&1; then
    # NOT A SKIP. Without jq these cases assert nothing, and "asserts nothing"
    # reported as "passes" is the failure mode this whole block exists to end.
    echo 'FAIL jq is not on PATH, so the behavioural check_counts cases cannot run at all'
    return
  fi

  local fix
  fix="$(mktemp -d)"

  # shellcheck disable=SC2034  # read by the evalled check_counts, not here.
  local R="owner/repo" LANE_FATAL=0 BASE_TIP_READ=0 LANE_BASE_DIAG=''
  local STATUS_WARN_ONCE="$fix/status-warned" SUITE_WARN_ONCE="$fix/suite-warned"
  local WORKFLOW_WARN_ONCE="$fix/workflow-warned"

  # The driver calls `gh api --paginate <url> --jq <program>`. The stub answers
  # the three surfaces `check_counts` reads and refuses anything else loudly,
  # so a new call added to the function shows up as a failure rather than as
  # silently empty data.
  # shellcheck disable=SC2317,SC2329  # Every line here is reached through the evalled
  # `check_counts`, which shellcheck cannot see calling it.
  gh() {
    local url="" prog=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --jq) prog="$2"; shift 2 ;;
        repos/*) url="$1"; shift ;;
        *) shift ;;
      esac
    done
    case "$url" in
      # Teed to a file, not just returned: case 12 below inspects the
      # PROJECTED run — the driver's own `--jq` program applied to the
      # fixture — rather than re-deriving what it should say. `tee` still
      # passes the bytes through, so every other case is unaffected.
      */check-runs*) jq -c "$prog" "$fix/runs.json" | tee "$fix/runs-proj.json" ;;
      */check-suites*) jq -c "$prog" "$fix/suites.json" ;;
      */status*) jq -c "$prog" "$fix/statuses.json" ;;
      # The workflow lineage (#967). Read only when some name is held; a
      # `wfruns.fail` marker makes the read fail the way a 403 does.
      */actions/runs*)
        [ ! -e "$fix/wfruns.fail" ] || return 1
        jq -c "$prog" "$fix/wfruns.json"
        ;;
      *) echo "behavioural stub: unexpected gh call for '$url'" >&2; return 1 ;;
    esac
  }

  # `sed -n '/^name() {/,/^}/p'` — the extraction idiom used by
  # `controller-scope.selftest.sh`. If it ever comes back empty the eval defines
  # nothing and every case below fails, which is the right direction.
  eval "$(sed -n '/^check_counts() {/,/^}/p' "$DRIVER")"
  if ! declare -F check_counts >/dev/null 2>&1; then
    echo 'FAIL check_counts could not be lifted out of the driver, so no behavioural case ran'
    rm -rf "$fix"
    return
  fi

  # An ISO-8601 timestamp N seconds before NOW. The staleness cases below are
  # the only ones whose answer depends on the real clock, and a fixed date in
  # them would mean a case that passes today and reads differently every day
  # after — the fixtures elsewhere in this block are anchored dates precisely
  # because nothing else here reads a clock.
  _bh_ago() { # <seconds-ago>
    date -u -d "@$(( $(date -u +%s) - $1 ))" +%Y-%m-%dT%H:%M:%SZ
  }

  # case <description> <expected "green missing failed pending"> <names,newline-separated> <suites-json> <runs-json> [hold-bound-seconds] [stderr-ere, '!' prefix to assert absence] [actions-runs-json, or FAIL for an unreadable one]
  #
  # WITHOUT THE EIGHTH ARGUMENT THE WORKFLOW LINEAGE IS EMPTY, and an empty
  # lineage is the pre-#967 hold: no suite can be placed in a workflow, so none
  # is excluded. Every case written before #967 therefore asserts exactly what
  # it did; the cases that exercise the lineage pass it explicitly.
  #
  # THE HOLD BOUND DEFAULTS TO `0` — UNBOUNDED — FOR EVERY CASE THAT DOES NOT
  # ASK FOR IT, and that is not the driver's default. The fixtures below are
  # anchored to fixed dates months in the past, so under the shipped one-hour
  # bound every hold in them would read as expired and the cases would assert
  # the escape instead of the behaviour they were written for. `0` pins them to
  # the pre-#963 semantics they document; the bound itself is exercised by the
  # cases that pass it explicitly, against clock-relative timestamps.
  local desc want got
  case_() {
    desc="$1" want="$2"
    printf '%s' "$4" >"$fix/suites.json"
    printf '%s' "$5" >"$fix/runs.json"
    printf '{"statuses":[]}' >"$fix/statuses.json"
    rm -f "$STATUS_WARN_ONCE" "$SUITE_WARN_ONCE" "$WORKFLOW_WARN_ONCE" "$fix/wfruns.fail"
    case "${8:-}" in
      FAIL) printf '{"workflow_runs":[]}' >"$fix/wfruns.json"; : >"$fix/wfruns.fail" ;;
      '') printf '{"workflow_runs":[]}' >"$fix/wfruns.json" ;;
      *) printf '%s' "$8" >"$fix/wfruns.json" ;;
    esac
    local -a REQUIRED=()
    local line
    while IFS= read -r line; do [ -n "$line" ] && REQUIRED+=("$line"); done <<<"$3"
    # shellcheck disable=SC2034  # Read by the evalled `check_counts`. A directive split over two comment lines makes ShellCheck 0.10 parse the second as its own directive and emit SC1073/SC1072, so this stays on one line.
    local NEWER_INCOMPLETE_MAX_STALENESS="${6:-0}"
    local want_err="${7:-}"
    # shellcheck disable=SC2034  # Read (and set) by the evalled `check_counts`.
    LANE_FATAL=0
    got="$(check_counts 0000000000000000000000000000000000000000 2>"$fix/err.txt")"
    # A four-field want asserts the counts alone; the fifth field, the in-flight
    # clock, is asserted by the cases that spell it out.
    if [ "$(wc -w <<<"$want")" -eq 4 ]; then got="${got% *}"; fi
    if [ "$got" = "$want" ]; then
      printf 'PASS %s\n' "$desc"
    else
      printf 'FAIL %s — want [%s] got [%s]\n' "$desc" "$want" "$got"
    fi
    # The annotation is an assertion of its own, so it is counted as one. An
    # escape that fires without saying so passes the counts and is exactly the
    # silent-skip defect this bound is not allowed to become.
    case "$want_err" in
      '') : ;;
      '!'*)
        if grep -qE -- "${want_err#!}" "$fix/err.txt"; then
          printf 'FAIL %s — stderr matched [%s] and must not\n' "$desc" "${want_err#!}"
        else
          printf 'PASS %s (no annotation)\n' "$desc"
        fi
        ;;
      *)
        if grep -qE -- "$want_err" "$fix/err.txt"; then
          printf 'PASS %s (annotation)\n' "$desc"
        else
          printf 'FAIL %s — stderr did not match [%s]: [%s]\n' "$desc" "$want_err" "$(tr '\n' ' ' <"$fix/err.txt")"
        fi
        ;;
    esac
  }

  # 1. THE DEFECT THIS REWORK EXISTS FOR. Three suites of ONE app created five
  #    seconds apart on a single push, all three required checks in the OLDEST,
  #    one unrelated run in each newer sibling. Per-app authority reads
  #    `0 3 0 0` — three missing, lane skips `missing-required` forever with
  #    nothing red. Per-name authority reads them green.
  case_ "sibling suites: the required checks live in the oldest suite of the app" \
    "3 0 0 0" \
    "$(printf '%s\n' 'Shell (syntax + drain rule)' 'Terraform (fmt + validate)' 'Genericity (no customer or repo literals)')" \
    "{\"check_suites\":[$(_bh_suite 1 github-actions completed 2026-09-19T12:05:22Z),$(_bh_suite 2 github-actions completed 2026-09-19T12:05:23Z),$(_bh_suite 3 github-actions completed 2026-09-19T12:05:27Z)]}" \
    "{\"check_runs\":[$(_bh_run 'Shell (syntax + drain rule)' completed '"success"' '"2026-09-19T12:20:00Z"' github-actions 1),$(_bh_run 'Terraform (fmt + validate)' completed '"success"' '"2026-09-19T12:19:00Z"' github-actions 1),$(_bh_run 'Genericity (no customer or repo literals)' completed '"success"' '"2026-09-19T12:18:00Z"' github-actions 1),$(_bh_run 'guard / PR guard' completed '"success"' '"2026-09-19T12:06:00Z"' github-actions 2),$(_bh_run 'copilot-pull-request-reviewer' completed '"success"' '"2026-09-19T12:07:00Z"' github-actions 3)]}"

  # 2. ci-runner-infra#955 / a consumer's PR #1354 STILL HOLDS. The app's
  #    newest suite was created and has NOT posted the required name; an older
  #    suite holds a completed `success`. GitHub called the context `expected`
  #    and refused the merge with a 405. Pending — wait — not green, and not
  #    `absent` either.
  case_ "#955: the app has a later suite still running that has not posted the name" \
    "0 0 0 1" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 10 github-actions completed 2026-08-25T06:36:51Z),$(_bh_suite 11 github-actions in_progress 2026-08-25T07:00:39Z)]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-08-25T06:59:47Z"' github-actions 10),$(_bh_run 'Web build' in_progress null null github-actions 11)]}"

  # 3. The same consumer's PR #1582 STILL HOLDS. The newest suite posted the SAME
  #    name as a FAILURE; the older suite's stale `success` has the later
  #    `completed_at`, so the flatten-by-time picks it. Red, not green, and not
  #    a hold: a hold would retry an attempt that cannot succeed.
  case_ "#1582: the newest suite that posted the name has it red, over a stale success" \
    "0 0 1 0" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 20 github-actions completed 2026-09-01T06:00:00Z),$(_bh_suite 21 github-actions completed 2026-09-01T07:00:00Z)]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-09-01T09:00:00Z"' github-actions 20),$(_bh_run 'CI summary (rollup)' completed '"failure"' '"2026-09-01T08:00:00Z"' github-actions 21)]}"

  # 3b. entity-platform #15045 (#1731). Two `pull_request` runs a second apart;
  #     the older one's `docs-sync` was cancelled by the workflow's concurrency
  #     group in the SAME second the newer suite skipped it, and the API listed
  #     the cancelled row last. GitHub said CLEAN; the lane said `red failed=1`
  #     on every pass. The newer suite's skip is the answer.
  case_ "#1731: a cancelled row from a superseded suite ties the newer suite's skip" \
    "1 0 0 0" \
    'docs-sync' \
    "{\"check_suites\":[$(_bh_suite 115046029046 github-actions completed 2026-11-08T09:58:50Z),$(_bh_suite 115046031621 github-actions completed 2026-11-08T09:58:51Z)]}" \
    "{\"check_runs\":[$(_bh_run 'docs-sync' completed '"skipped"' '"2026-11-08T09:58:52Z"' github-actions 115046031621),$(_bh_run 'docs-sync' completed '"cancelled"' '"2026-11-08T09:58:52Z"' github-actions 115046029046)]}"

  # 3c. The same, with the cancellation landing a second AFTER the newer run
  #     answered: newest-wins picks the cancelled row outright, so only the
  #     authority substitution, not the tiebreak, gets this one right.
  case_ "#1731: a superseded suite's cancellation finishes after the newer suite's success" \
    "1 0 0 0" \
    'docs-sync' \
    "{\"check_suites\":[$(_bh_suite 40 github-actions completed 2026-11-08T09:58:50Z),$(_bh_suite 41 github-actions completed 2026-11-08T09:58:51Z)]}" \
    "{\"check_runs\":[$(_bh_run 'docs-sync' completed '"success"' '"2026-11-08T09:58:55Z"' github-actions 41),$(_bh_run 'docs-sync' completed '"cancelled"' '"2026-11-08T09:58:57Z"' github-actions 40)]}"

  # 3d. A cancelled row from the AUTHORITATIVE suite is still red on the merge
  #     path: the pull request's current run never passed, whatever an older
  #     suite said.
  case_ "#1731: the authoritative suite's own run was cancelled, over an older success" \
    "0 0 1 0" \
    'docs-sync' \
    "{\"check_suites\":[$(_bh_suite 50 github-actions completed 2026-11-08T09:00:00Z),$(_bh_suite 51 github-actions completed 2026-11-08T09:30:00Z)]}" \
    "{\"check_runs\":[$(_bh_run 'docs-sync' completed '"success"' '"2026-11-08T09:10:00Z"' github-actions 50),$(_bh_run 'docs-sync' completed '"cancelled"' '"2026-11-08T09:31:00Z"' github-actions 51)]}"

  # 4. THE TWO SHAPES TOGETHER, which is where a per-app rule is not merely
  #    wrong but wrong in BOTH directions: three sibling suites, the name posted
  #    red in the middle one and stale-green in the oldest, and the NEWEST
  #    sibling never posts it at all. The answer is the red one — the newest
  #    suite that actually posted the name — not the newest suite.
  case_ "siblings: the newest suite that posted the name is red while an older sibling is green" \
    "0 0 1 0" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 30 github-actions completed 2026-09-01T06:00:00Z),$(_bh_suite 31 github-actions completed 2026-09-01T06:00:05Z),$(_bh_suite 32 github-actions completed 2026-09-01T06:00:09Z)]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-09-01T09:00:00Z"' github-actions 30),$(_bh_run 'CI summary (rollup)' completed '"failure"' '"2026-09-01T08:00:00Z"' github-actions 31),$(_bh_run 'copilot-pull-request-reviewer' completed '"success"' '"2026-09-01T06:02:00Z"' github-actions 32)]}"

  # 5. A DIFFERENT app's suite, created later and `queued` forever, is what
  #    every commit in this fleet actually carries (`google-cloud-build`,
  #    `claude`, ...). It must not hold a name it never posted — the hold is
  #    scoped to suites of the SAME app.
  case_ "another app's permanently-queued suite holds nothing" \
    "1 0 0 0" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 40 github-actions completed 2026-09-01T06:00:00Z),$(_bh_suite 41 google-cloud-build queued 2026-09-01T06:00:10Z)]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-09-01T07:00:00Z"' github-actions 40)]}"

  # 6. NO SILENT FALLBACK, EXECUTED. A run whose check_suite is absent from the
  #    check-suites read cannot be correlated, so its green is held.
  case_ "a run whose check_suite is missing from the read is held, never trusted" \
    "0 0 0 1" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 50 some-other-app completed 2026-09-01T06:00:00Z)]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-09-01T07:00:00Z"' github-actions 51)]}"

  # 7. THE SHAPE A REVIEW OF THIS VERY CHANGE CAUGHT, and the reason the hold is
  #    not an `elif`. THREE sibling suites: S1 and S2 BOTH posted the name
  #    green, S3 is still running and has not posted it. S1's run finished LAST,
  #    so the flatten picks S1 — but the authority for the name is S2, so the
  #    superseded-suite arm is the one taken, and if the `newer_incomplete` hold
  #    lives on the other arm it is never consulted: the answer comes back
  #    `1 0 0 0`, green, which is the #955 405 all over again through the one
  #    path that skipped the check. Must read as a hold.
  case_ "a later suite of the app is still running while the authority for the name is a THIRD, superseded-from sibling" \
    "0 0 0 1" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 70 github-actions completed 2026-09-01T06:00:00Z),$(_bh_suite 71 github-actions completed 2026-09-01T06:00:05Z),$(_bh_suite 72 github-actions in_progress 2026-09-01T06:00:09Z)]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-09-01T09:00:00Z"' github-actions 70),$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-09-01T08:00:00Z"' github-actions 71),$(_bh_run 'Web build' in_progress null null github-actions 72)]}"

  # 8. THE TIE-BREAK IS NUMERIC. Two suites of the app created in the SAME
  #    second, so `created_at` cannot order them and the suite id decides.
  #    GitHub's ids increase monotonically, so the LARGER id is the later
  #    suite — and it posted the name red over the smaller one's stale green.
  #    Sorted as strings, `"1000000000" < "999999999"`, the authority inverts to
  #    the earlier suite and the answer comes back green.
  case_ "two suites of the app created in the same second are tie-broken by suite id as a number, not a string" \
    "0 0 1 0" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 999999999 github-actions completed 2026-09-01T06:00:00Z),$(_bh_suite 1000000000 github-actions completed 2026-09-01T06:00:00Z)]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-09-01T09:00:00Z"' github-actions 999999999),$(_bh_run 'CI summary (rollup)' completed '"failure"' '"2026-09-01T08:00:00Z"' github-actions 1000000000)]}"

  # 9. THE HOLD ORDERS ON THE PAIR TOO, and this is the shape that makes it
  #    matter: the later, still-running suite was created in the SAME SECOND as
  #    the one that posted the name green. Same-second siblings are the NORM on
  #    this fleet — this change's own head carries two, a consumer's head
  #    carried five — so comparing `created_at` as a string on its own means the
  #    hold never fires and #955's stale green is trusted: `1 0 0 0`.
  case_ "a later suite of the app created in the SAME SECOND, still running, holds the name" \
    "0 0 0 1" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 80 github-actions completed 2026-09-19T12:55:50Z),$(_bh_suite 81 github-actions in_progress 2026-09-19T12:55:50Z)]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-09-19T13:10:00Z"' github-actions 80),$(_bh_run 'Web build' in_progress null null github-actions 81)]}"

  # 10. AND A LATER SUITE THE API RETURNED WITHOUT A `created_at` STILL HOLDS.
  #     The projection defaults a missing timestamp to `""`, and `"" > "2026-.."`
  #     is false, so a timestamp-only comparison silently stops holding for
  #     exactly the suite it knows least about. The id ordering decides instead.
  case_ "a later suite with no created_at in the read still holds the name" \
    "0 0 0 1" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 90 github-actions completed 2026-09-19T12:55:50Z),{\"id\":91,\"app\":{\"slug\":\"github-actions\"},\"status\":\"queued\",\"created_at\":null}]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-09-19T13:10:00Z"' github-actions 90)]}"

  # 12. BOTH SIDES OF THE #963 BOUND, AND THIS IS THE SIDE THAT KEEPS #955
  #     FIXED. The later suite of the same app has been running for five
  #     minutes against a one-hour bound. It has not had its chance yet, so the
  #     hold holds and nothing is annotated — an escape that fires here is the
  #     405 handed back with a timer on it.
  case_ "the hold holds while the later suite of the app is younger than the bound" \
    "0 0 0 1" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 100 github-actions completed "$(_bh_ago 1200)"),$(_bh_suite 101 github-actions in_progress "$(_bh_ago 300)")]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' "\"$(_bh_ago 600)\"" github-actions 100)]}" \
    3600 '!::warning::'

  # 13. AND THE OTHER SIDE. The same shape with the holding suite two hours old
  #     against a one-hour bound: it has had its chance, the hold expires, the
  #     green is taken — and it is ANNOUNCED. This is the case a repository
  #     whose suite sticks non-`completed` forever lands in, which before #963
  #     was a lane that never merged that sha and never said why.
  case_ "the hold expires once the later suite of the app is older than the bound, and says so" \
    "1 0 0 0" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 110 github-actions completed "$(_bh_ago 10800)"),$(_bh_suite 111 github-actions queued "$(_bh_ago 7200)")]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' "\"$(_bh_ago 9000)\"" github-actions 110)]}" \
    3600 "::warning::lane: .* suite 111 still unfinished .* past the 3600s bound"

  # 13b. AND THE BOUND IS MEASURED ON THE NEWEST HOLDER, WHICH IS THE WHOLE
  #      ARGUMENT OF #963 AND THE COUNTER-INTUITIVE HALF. TWO suites of the app
  #      are holding: one stuck for three hours, one created five minutes ago.
  #      The old one has had its chance; the new one has not, and it is the one
  #      that may still post the name — so the hold stands. Measured on the
  #      OLDEST holder instead, this reads green and hands back the #955 405
  #      with a delay in front of it.
  case_ "one stuck holder past the bound does not expire the hold while a fresh holder is still running" \
    "0 0 0 1" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 160 github-actions completed "$(_bh_ago 14400)"),$(_bh_suite 161 github-actions queued "$(_bh_ago 10800)"),$(_bh_suite 162 github-actions in_progress "$(_bh_ago 300)")]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' "\"$(_bh_ago 12000)\"" github-actions 160)]}" \
    3600 '!::warning::'

  # 14. THE ESCAPE RESCUES NOTHING THAT WAS NOT ALREADY GREEN, part one: the
  #     PR #1582 shape with the bound wide open. The newest suite that posted
  #     the name posted it RED, so the name never reaches the hold at all and
  #     the bound cannot reach the name. Still `failed`, and no annotation —
  #     an escape that can soften a red into a merge is a lane that merges
  #     broken code.
  case_ "an expired bound does not rescue a name the authoritative suite posted red" \
    "0 0 1 0" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 120 github-actions completed "$(_bh_ago 10800)"),$(_bh_suite 121 github-actions completed "$(_bh_ago 9000)"),$(_bh_suite 122 github-actions queued "$(_bh_ago 7200)")]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' "\"$(_bh_ago 3000)\"" github-actions 120),$(_bh_run 'CI summary (rollup)' completed '"failure"' "\"$(_bh_ago 4000)\"" github-actions 121)]}" \
    3600 '!::warning::'

  # 15. PART TWO: a required name NOBODY posted. `absent` is decided before any
  #     of this — the hold and its escape only ever see a surviving `success` —
  #     so a stale suite of the app cannot conjure a check that does not exist.
  #     This is the `missing-required` skip the per-app authority produced, and
  #     the bound must not be a second route back to it.
  case_ "an expired bound does not rescue a name nothing ever posted" \
    "0 1 0 0" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 130 github-actions completed "$(_bh_ago 10800)"),$(_bh_suite 131 github-actions queued "$(_bh_ago 7200)")]}" \
    "{\"check_runs\":[$(_bh_run 'Web build' completed '"success"' "\"$(_bh_ago 9000)\"" github-actions 130)]}" \
    3600 '!::warning::'

  # 16. `0` IS THE OPT-OUT AND IT IS EXACTLY TODAY'S BEHAVIOUR. The same suite
  #     as case 13, two hours stuck, with the bound off: held, forever, with no
  #     annotation. A repository that would rather wedge than risk the 405 sets
  #     this and gets the pre-#963 lane back.
  case_ "the bound set to 0 restores the unbounded hold" \
    "0 0 0 1" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 140 github-actions completed "$(_bh_ago 10800)"),$(_bh_suite 141 github-actions queued "$(_bh_ago 7200)")]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' "\"$(_bh_ago 9000)\"" github-actions 140)]}" \
    0 '!::warning::'

  # 17. AN AGE THE READ CANNOT SUPPLY IS NOT AN OLD AGE. The holding suite came
  #     back with no `created_at` — the case PR #961 gave the ordering its own
  #     arm for — so the bound has nothing to measure. Expiring on it would mean
  #     a partial or failed read starts trusting stale greens, which is the
  #     unsafe direction, so the hold stands and nothing is annotated. Note the
  #     dated sibling: the undated holder must win the comparison outright
  #     rather than being sorted below a timestamp that IS readable.
  case_ "a holding suite with no created_at keeps holding, because unknown is not old" \
    "0 0 0 1" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 150 github-actions completed "$(_bh_ago 10800)"),$(_bh_suite 151 github-actions queued "$(_bh_ago 7200)"),{\"id\":152,\"app\":{\"slug\":\"github-actions\"},\"status\":\"queued\",\"created_at\":null}]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' "\"$(_bh_ago 9000)\"" github-actions 150)]}" \
    3600 '!::warning::'

  # 18. THE COMMON CASE IS UNTOUCHED: one suite, one run, green stays green.
  case_ "one suite, one run: its own suite is authoritative and the success stands" \
    "1 0 0 0" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 60 github-actions completed 2026-09-01T06:00:00Z)]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-09-01T07:00:00Z"' github-actions 60)]}"

  # THE IN-FLIGHT CLOCK (the fifth field): the newest thing that happened to the
  # head's checks. A run's finish is newer than its suite's creation...
  case_ "the in-flight clock is the newest check-run event on the head"     "1 0 0 0 $(date -u -d 2026-09-01T07:00:00Z +%s)"     'CI summary (rollup)'     "{\"check_suites\":[$(_bh_suite 60 github-actions completed 2026-09-01T06:00:00Z)]}"     "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-09-01T07:00:00Z"' github-actions 60)]}"
  # ...and a suite created later still moves it, even one that holds nothing:
  # a re-run that has just been asked for is activity, not silence.
  case_ "a check_suite created after the last run moves the in-flight clock"     "1 0 0 0 $(date -u -d 2026-09-01T09:00:00Z +%s)"     'CI summary (rollup)'     "{\"check_suites\":[$(_bh_suite 60 github-actions completed 2026-09-01T06:00:00Z),$(_bh_suite 61 google-cloud-build queued 2026-09-01T09:00:00Z)]}"     "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-09-01T07:00:00Z"' github-actions 60)]}"
  # A head nothing ever reported on has no clock at all, and is never dropped.
  case_ "a head with no check activity has no in-flight clock"     "0 1 0 0 -"     'CI summary (rollup)'     '{"check_suites":[]}'     '{"check_runs":[]}'

  # 12. THE DEAD FALLBACK ITSELF (ci-runner-infra#961 follow-up, Copilot
  #     review). `.app.id | tostring` on a null id is the literal string
  #     `"null"`, which is truthy, so `// "unknown"` in
  #     `.app.slug // (.app.id | tostring) // "unknown"` can never fire — the
  #     fallback is dead code. This does not assert on that jq TEXT (the
  #     anti-pattern #961 itself shipped past — 221 passing text assertions
  #     around a P0). It runs the driver's own `--jq` program, unmodified,
  #     against a check-runs payload whose `.app` is absent entirely, via the
  #     `tee` above, and reads the field the projection actually produced.
  #     Against the old expression this fails with `app=null`.
  printf '%s' "{\"check_suites\":[$(_bh_suite 100 github-actions completed 2026-09-19T12:00:00Z)]}" \
    >"$fix/suites.json"
  printf '%s' '{"check_runs":[{"name":"CI summary (rollup)","status":"completed","conclusion":"success","completed_at":"2026-09-19T12:00:05Z","started_at":null,"check_suite":{"id":100}}]}' \
    >"$fix/runs.json"
  printf '{"statuses":[]}' >"$fix/statuses.json"
  rm -f "$STATUS_WARN_ONCE" "$SUITE_WARN_ONCE" "$fix/runs-proj.json"
  # shellcheck disable=SC2034  # Read by the evalled check_counts.
  local -a REQUIRED=('CI summary (rollup)')
  # shellcheck disable=SC2034  # Read (and set) by the evalled `check_counts`.
  LANE_FATAL=0
  check_counts 0000000000000000000000000000000000000000 >/dev/null 2>/dev/null
  local dead_app
  dead_app="$(jq -r '.app' "$fix/runs-proj.json" 2>/dev/null)"
  if [ "$dead_app" = "unknown" ]; then
    printf 'PASS %s\n' "the dead fallback: a run whose app is absent keys as unknown, not the literal string null"
  else
    printf 'FAIL the dead fallback: a run whose app is absent keys as unknown, not null — got app=%s\n' "$dead_app"
  fi

  # 13. ci-runner-infra#967, THE MEASURED SHAPE (a consumer's tip db03f376,
  #     2026-09-27). `main-health` completed `success` in its own workflow's
  #     suite; the same push's `pr-check` suite — created the same second, one
  #     id later — was still running, and four Dependabot update suites sat
  #     queued. None of them can ever post `main-health`. Before #967 this read
  #     `0 0 0 1` and the base-health gate called the tip `unanswered`. Bound 0,
  #     so it is the lineage and not the staleness escape that lets it through.
  local wf967
  wf967='{"workflow_runs":[{"check_suite_id":98370149347,"workflow_id":501},{"check_suite_id":98370150479,"workflow_id":502},{"check_suite_id":98370159084,"workflow_id":503},{"check_suite_id":98370159363,"workflow_id":503},{"check_suite_id":98370159568,"workflow_id":503},{"check_suite_id":98370163784,"workflow_id":503}]}'
  local suites967 runs967
  suites967="{\"check_suites\":[$(_bh_suite 98370149347 github-actions completed 2026-09-27T15:18:08Z),$(_bh_suite 98370150479 github-actions in_progress 2026-09-27T15:18:08Z),$(_bh_suite 98370159084 github-actions queued 2026-09-27T15:18:30Z),$(_bh_suite 98370159363 github-actions queued 2026-09-27T15:18:31Z),$(_bh_suite 98370159568 github-actions queued 2026-09-27T15:18:31Z),$(_bh_suite 98370163784 github-actions queued 2026-09-27T15:18:40Z)]}"
  runs967="{\"check_runs\":[$(_bh_run 'main-health' completed '"success"' '"2026-09-27T15:25:00Z"' github-actions 98370149347),$(_bh_run 'shard 1' in_progress null null github-actions 98370150479)]}"
  case_ "#967: a later unfinished suite of ANOTHER workflow of the app does not hold a green" \
    "1 0 0 0" 'main-health' "$suites967" "$runs967" 0 '' "$wf967"

  # 14. #955 THROUGH THE LINEAGE. The same shape as case 2, but the lineage is
  #     readable and says the later suite is the SAME workflow — a re-dispatch
  #     that has not posted the name yet. Still held.
  case_ "#955 with the lineage read: a later suite of the SAME workflow still holds" \
    "0 0 0 1" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 10 github-actions completed 2026-08-25T06:36:51Z),$(_bh_suite 11 github-actions in_progress 2026-08-25T07:00:39Z)]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-08-25T06:59:47Z"' github-actions 10),$(_bh_run 'Web build' in_progress null null github-actions 11)]}" \
    0 '' '{"workflow_runs":[{"check_suite_id":10,"workflow_id":7},{"check_suite_id":11,"workflow_id":7}]}'

  # 15. A HOLDER THE LINEAGE CANNOT PLACE STILL HOLDS. Suite 11 is absent from
  #     `actions/runs` (not an Actions run the read returned), so nothing proves
  #     it cannot post the name. Unknown is the hold, never the green.
  case_ "#967: a later unfinished suite the lineage cannot place still holds" \
    "0 0 0 1" \
    'CI summary (rollup)' \
    "{\"check_suites\":[$(_bh_suite 10 github-actions completed 2026-08-25T06:36:51Z),$(_bh_suite 11 github-actions in_progress 2026-08-25T07:00:39Z)]}" \
    "{\"check_runs\":[$(_bh_run 'CI summary (rollup)' completed '"success"' '"2026-08-25T06:59:47Z"' github-actions 10)]}" \
    0 '' '{"workflow_runs":[{"check_suite_id":10,"workflow_id":7}]}'

  # 16. AN UNREADABLE LINEAGE (the App lacks `Actions: read`) keeps the pre-#967
  #     hold and SAYS so, once. The #967 shape then reads pending again — the
  #     safe direction — and the warning names the permission to grant.
  case_ "#967: an unreadable actions/runs keeps the hold and warns" \
    "0 0 0 1" 'main-health' "$suites967" "$runs967" 0 "Actions: read" FAIL

  # 17. THE DIAGNOSTIC. On the base tip every required name leaves a line of
  #     what the read retrieved and what it resolved to — the evidence #967
  #     had to reconstruct by hand. A held name says why it was held.
  local diag_file="$fix/diag.txt"
  : >"$diag_file"
  BASE_TIP_READ=1 LANE_BASE_DIAG="$diag_file"
  case_ "#967 diagnostic: a base-tip read of a held name" \
    "0 0 0 1" 'main-health' "$suites967" "$runs967" 0 '' FAIL
  # shellcheck disable=SC2034  # Read by the evalled check_counts.
  BASE_TIP_READ=0 LANE_BASE_DIAG=''
  if grep -qE "^lane: base-health read of 00000000 — 'main-health': retrieved 1 row\(s\) \[run success at=2026-09-27T15:25:00Z app=github-actions suite=98370149347\]; resolved 'pending' — green held: suite 98370163784 " "$diag_file"; then
    printf 'PASS %s\n' "#967 diagnostic: the line names the row retrieved, the state resolved and the holding suite"
  else
    printf 'FAIL #967 diagnostic: unexpected line [%s]\n' "$(tr '\n' ' ' <"$diag_file")"
  fi

  # #1443: THE PER-NAME RECORD A RED BASE AND ITS FIX ARE JUDGED ON. One line
  # per required name, in the counts' own terms: a skip is recorded as a skip
  # (the fix test must not count it as passing), and a cancelled run off the
  # base tip is a failure, as it is in the counts.
  local sink_file="$fix/states"
  : >"$sink_file"
  local suites1443 runs1443
  suites1443="{\"check_suites\":[$(_bh_suite 1443 github-actions completed 2026-09-30T08:00:00Z)]}"
  runs1443="{\"check_runs\":[$(_bh_run 'typecheck' completed '"success"' '"2026-09-30T08:05:00Z"' github-actions 1443),$(_bh_run 'test' completed '"failure"' '"2026-09-30T08:06:00Z"' github-actions 1443),$(_bh_run 'e2e' completed '"skipped"' '"2026-09-30T08:07:00Z"' github-actions 1443),$(_bh_run 'lint' completed '"cancelled"' '"2026-09-30T08:08:00Z"' github-actions 1443)]}"
  # shellcheck disable=SC2034  # Read by the evalled check_counts.
  local LANE_STATE_SINK="$sink_file"
  case_ "#1443 state record: the counts are unchanged by recording" \
    "2 0 2 0" "$(printf '%s\n' typecheck test e2e lint)" "$suites1443" "$runs1443"
  # shellcheck disable=SC2034  # Read by the evalled check_counts.
  LANE_STATE_SINK=''
  if [ "$(tr '\n' '|' <"$sink_file")" = "success typecheck|failed test|skipped e2e|failed lint|" ]; then
    printf 'PASS %s\n' "#1443 state record: one line per name, a skip kept apart from a pass"
  else
    printf 'FAIL #1443 state record: unexpected [%s]\n' "$(tr '\n' '|' <"$sink_file")"
  fi
  : >"$sink_file"
  case_ "#1443 state record: nothing is written when no sink is set" \
    "2 0 2 0" "$(printf '%s\n' typecheck test e2e lint)" "$suites1443" "$runs1443"
  if [ -s "$sink_file" ]; then
    printf 'FAIL %s\n' "#1443 state record: a read with no sink wrote one anyway"
  else
    printf 'PASS %s\n' "#1443 state record: a read with no sink writes nothing"
  fi

  # #1542: 405 "required status check ci is expected" ON A HEAD THE LANE CALLED
  # GREEN. Both shapes are IntegrateIT's own check suites and runs, ids and
  # times as GitHub returned them for the head at the moment of the refusal;
  # workflow 283712350 is its `pr-check`.
  #
  # Shape A, #25498 head d49eb8c0 at 13:36Z on 2026-10-11 (also #25382,
  # #25595, #25600). Suite ...5007 is the `pull_request` run fired while the
  # pull request was a draft: it posted `ci` SKIPPED. Suite ...4948 is a
  # `workflow_dispatch` run: `ci` success. Suite ...5533 is the `pull_request`
  # run that marking it ready started, still running, with no `ci` job yet.
  # The skip was counted as passing and the merge refused 7 times.
  local wfA suitesA runsA
  wfA='{"workflow_runs":[{"check_suite_id":103341004948,"workflow_id":283712350,"event":"workflow_dispatch"},{"check_suite_id":103341005007,"workflow_id":283712350,"event":"pull_request"},{"check_suite_id":103344165533,"workflow_id":283712350,"event":"pull_request"}]}'
  suitesA="{\"check_suites\":[$(_bh_suite 103341004948 github-actions completed 2026-10-11T13:16:33Z),$(_bh_suite 103341005007 github-actions completed 2026-10-11T13:16:33Z),$(_bh_suite 103344165533 github-actions in_progress 2026-10-11T13:34:19Z)]}"
  runsA="{\"check_runs\":[$(_bh_run ci completed '"success"' '"2026-10-11T13:33:11Z"' github-actions 103341004948),$(_bh_run ci completed '"skipped"' '"2026-10-11T13:17:08Z"' github-actions 103341005007)]}"
  case_ "#1542 shape A: a draft-time skip is held while the ready-for-review run has not posted the name" \
    "0 0 0 1" ci "$suitesA" "$runsA" 0 '' "$wfA"
  case_ "#1542 shape A: the held skip is not announced as a counted pass" \
    "0 0 0 1" ci "$suitesA" "$runsA" 0 '!SKIPPED' "$wfA"
  # And once that run posts `ci` (13:48:55, success) the hold lifts.
  local suitesA2 runsA2
  suitesA2="{\"check_suites\":[$(_bh_suite 103341004948 github-actions completed 2026-10-11T13:16:33Z),$(_bh_suite 103341005007 github-actions completed 2026-10-11T13:16:33Z),$(_bh_suite 103344165533 github-actions completed 2026-10-11T13:34:19Z)]}"
  runsA2="{\"check_runs\":[$(_bh_run ci completed '"success"' '"2026-10-11T13:33:11Z"' github-actions 103341004948),$(_bh_run ci completed '"skipped"' '"2026-10-11T13:17:08Z"' github-actions 103341005007),$(_bh_run ci completed '"success"' '"2026-10-11T13:48:55Z"' github-actions 103344165533)]}"
  case_ "#1542 shape A: the hold lifts once the ready-for-review run posts the name" \
    "1 0 0 0" ci "$suitesA2" "$runsA2" 0 '' "$wfA"

  # Shape B, #25376 head 0121c09c at 06:08Z. The `pull_request` run ...6509
  # was created at 05:06:02 and sat queued until 06:33; the dispatch run ...0911
  # was created LATER, at 05:25:36, and posted `ci` success at 05:50. The newest
  # suite that posted the name is the dispatch one, so no later suite held it,
  # yet the ruleset reads the `pull_request` run and refused the merge 6 times.
  local wfB suitesB runsB
  wfB='{"workflow_runs":[{"check_suite_id":103261700333,"workflow_id":283712350,"event":"pull_request"},{"check_suite_id":103261737809,"workflow_id":283712350,"event":"workflow_dispatch"},{"check_suite_id":103264636509,"workflow_id":283712350,"event":"pull_request"},{"check_suite_id":103267380911,"workflow_id":283712350,"event":"workflow_dispatch"}]}'
  suitesB="{\"check_suites\":[$(_bh_suite 103261700333 github-actions completed 2026-10-11T04:45:11Z),$(_bh_suite 103261737809 github-actions completed 2026-10-11T04:45:26Z),$(_bh_suite 103264636509 github-actions queued 2026-10-11T05:06:02Z),$(_bh_suite 103267380911 github-actions completed 2026-10-11T05:25:36Z)]}"
  runsB="{\"check_runs\":[$(_bh_run ci completed '"skipped"' '"2026-10-11T04:45:43Z"' github-actions 103261700333),$(_bh_run ci completed '"success"' '"2026-10-11T05:04:56Z"' github-actions 103261737809),$(_bh_run ci completed '"success"' '"2026-10-11T05:50:02Z"' github-actions 103267380911)]}"
  case_ "#1542 shape B: a queued pull_request run holds a later dispatch run's green" \
    "0 0 0 1" ci "$suitesB" "$runsB" 0 '' "$wfB"
  # The controls. An older unfinished suite that is NOT a `pull_request` run
  # is still no reason to distrust the green, and nor is one whose event the
  # lineage did not return — only the ruleset's own suite holds.
  case_ "#1542 shape B control: an older unfinished dispatch run does not hold" \
    "1 0 0 0" ci "$suitesB" "$runsB" 0 '' "${wfB//103264636509,\"workflow_id\":283712350,\"event\":\"pull_request\"/103264636509,\"workflow_id\":283712350,\"event\":\"workflow_dispatch\"}"
  case_ "#1542 shape B control: an older unfinished suite of unknown event does not hold" \
    "1 0 0 0" ci "$suitesB" "$runsB" 0 '' '{"workflow_runs":[]}'
  case_ "#1542 shape B control: an older pull_request run of ANOTHER workflow does not hold" \
    "1 0 0 0" ci "$suitesB" "$runsB" 0 '' "${wfB//103264636509,\"workflow_id\":283712350/103264636509,\"workflow_id\":1}"

  rm -rf "$fix"
}

_bh_out="$(behavioural_check_counts_cases)"
while IFS= read -r _bh_line; do
  case "$_bh_line" in
    PASS\ *) ok ;;
    FAIL\ *) bad "behavioural check_counts: ${_bh_line#FAIL }" ;;
    '') : ;;
    *) bad "behavioural check_counts: unparseable result line '$_bh_line'" ;;
  esac
done <<<"$_bh_out"

# ---------------------------------------------------------------------------
# BEHAVIOURAL CASES: `lane_report_refusal` RUN, NOT READ.
#
# The return code IS the contract — 2 skips one candidate and the batch goes on,
# 1 ends the pass — and a case arm whose glob misses GitHub's real wording falls
# silently to 1. The texts below are what the merge API actually said (the
# review one is a consumer's run 36408270569, #21400, verbatim, with the owner
# replaced), so a glob that stops matching them fails here. Same lift-by-name
# idiom as above; `gh` is stubbed to record comment posts.
# ---------------------------------------------------------------------------
behavioural_refusal_cases() {
  local fix
  fix="$(mktemp -d)"
  # shellcheck disable=SC2034  # read by the evalled driver functions.
  local R="owner/repo"
  : >"$fix/posted"
  # shellcheck disable=SC2317,SC2329  # reached through the evalled functions.
  gh() {
    case "$*" in
      *'/comments?per_page=100'*) cat "$fix/posted" ;;
      *'/comments'*) printf '%s\n' "$*" >>"$fix/posted" ;;
      *) echo "refusal stub: unexpected gh call '$*'" >&2; return 1 ;;
    esac
  }
  local fn
  for fn in refused_marker already_commented_refusal lane_comment_refusal_once lane_report_refusal lane_log_unacted; do
    eval "$(sed -n "/^${fn}() {/,/^}/p" "$DRIVER")"
    if ! declare -F "$fn" >/dev/null 2>&1; then
      echo "FAIL $fn could not be lifted out of the driver, so no refusal case ran"
      rm -rf "$fix"
      return
    fi
  done

  local unacted
  unacted="$(lane_log_unacted "$(printf '%s\t%s\t%s\t%s\t%s\n' \
    a 11 s1 'merge:ready green=4' '' b 12 s2 'merge:ready green=4' '' c 13 s3 'update:behind' '')" ' 11' 'the reason')"
  if [ "$unacted" = "lane: not acted on this pass: #12 (merge:ready green=4) — the reason" ]; then
    printf 'PASS %s\n' "an unreached merge is named with the reason; a handled one and a non-merge are not"
  else
    printf 'FAIL lane_log_unacted printed %q\n' "$unacted"
  fi

  _rc_case() { # <label> <want-rc> <err> <sha>
    local rc=0
    lane_report_refusal merge 7 "$3" "$4" >/dev/null 2>&1 || rc=$?
    if [ "$rc" = "$2" ]; then printf 'PASS %s\n' "$1"; else printf 'FAIL %s — returned %s, want %s\n' "$1" "$rc" "$2"; fi
  }
  local codeowner
  codeowner='gh: Repository rule violations found

Waiting on code owner review from some-owner. (HTTP 405)'
  _rc_case "a code-owner review 405 skips the candidate, not the pass" 2 "$codeowner" aaaa1111
  _rc_case "an approving-review 405 skips the candidate" 2 'gh: At least 1 approving review is required by reviewers with write access. (HTTP 405)' bbbb2222
  _rc_case "a required-status-check 405 still skips the candidate" 2 'gh: Required status check "ci" is expected. (HTTP 405)' cccc3333
  # entity-platform runs 43407705521..43409199165, verbatim: the count form.
  _rc_case "the count form of the required-status-check 405 skips the candidate, not the pass" 2 'gh: Repository rule violations found  3 of 4 required status checks are expected.   (HTTP 405)' 99990000
  _rc_case "a failing-required-check 405 skips the candidate, not the pass" 2 'gh: Repository rule violations found  Required status check "ci" is failing.   (HTTP 405)' ffff6666
  _rc_case "a workflows-permission refusal still skips the candidate" 2 'gh: refusing to allow a GitHub App to create or update workflow without `workflows` permission (HTTP 403)' ''
  _rc_case "an unrecognised refusal still ends the pass" 1 'gh: Head branch was modified. Review and try the merge again. (HTTP 409)' dddd4444
  # 2026-11-04: one pull request's 502 / 405 "Merge already in progress" ended
  # every batch for seven runs while fifteen green ones waited.
  _rc_case "a 502 skips the candidate, not the pass" 2 'gh: Bad Gateway (HTTP 502)' eeee5555
  _rc_case "a 5xx in gh's other shape skips the candidate" 2 'HTTP 503: Service Unavailable' eeee5555
  _rc_case "a merge already in progress skips the candidate" 2 'gh: Merge already in progress (HTTP 405)' eeee5555

  # One comment per refused sha: the code-owner case above posted for aaaa1111;
  # a second pass on the same sha must not post again.
  _rc_case "a repeat of the code-owner 405 still skips" 2 "$codeowner" aaaa1111
  local n
  n=$(grep -c 'merge-lane:refused:aaaa1111' "$fix/posted" || true)
  if [ "$n" = 1 ]; then printf 'PASS %s\n' "the code-owner skip is commented on the pull request once per sha"
  else printf 'FAIL the code-owner skip was commented %s time(s) for one sha, want 1\n' "$n"; fi

  # A comment that cannot be posted must not take the pass down.
  # shellcheck disable=SC2317,SC2329  # reached through the evalled functions.
  gh() { return 1; }
  _rc_case "an unpostable comment still returns the skip" 2 "$codeowner" eeee5555

  rm -rf "$fix"
}

# ---------------------------------------------------------------------------
# A short clock is waited out in the run, because no event fires when it
# clears (#1402). The decision is `lane_clock_wait`, tested next door. What is
# asserted here is the wiring: both clock holds report when they clear, every
# pass starts with no hold, the run loop asks the decision with the cap and
# the pass budget, and after the sleep it re-reads `now`. Without that last
# step the next pass computes the same ages and finds the same hold, so the
# lane sleeps and reads for nothing.
# ---------------------------------------------------------------------------
review_hold_records_its_clock() {
  local arm
  arm="$(code_of "$1" | sed -n '/^        review:hold\*)$/,/^          ;;$/p')"
  matches "$arm" '^          LANE_CLOCK_CLEARS_AT="\$\(lane_clock_earliest "\$LANE_CLOCK_CLEARS_AT" "\$\(\(review_origin \+ REVIEW_GRACE\)\)"\)"$' || return 1
  matches "$arm" '^          local review_origin="\$\(\(now - review_age\)\)"$' || return 1
  # A zero age may be a clamped negative one, so it reads a fresh clock: a
  # wake that is late costs a second, one that is early costs a whole read.
  matches "$arm" '^          if \[ "\$review_age" -eq 0 \]; then review_origin="\$\(date -u \+%s\)"; fi$'
}
base_health_hold_records_its_clock() {
  matches "$(code_of "$1" | sed -n '/^lane_base_is_vouched() {$/,/^}$/p')" \
    '^  LANE_CLOCK_CLEARS_AT="\$\(lane_clock_earliest "\$LANE_CLOCK_CLEARS_AT" "\$\(\(now \+ BASE_HEALTH_GRACE - age\)\)"\)"$'
}
every_pass_starts_with_no_clock() {
  matches "$(code_of "$1" | sed -n '/^one_pass() {$/,/^}$/p')" "^  LANE_CLOCK_CLEARS_AT=''$"
}
asks_the_clock_decision_within_the_budget() {
  local code
  code="$(code_of "$1")"
  matches "$code" '^      clock_verdict="\$\(lane_clock_wait "\$LANE_CLOCK_CLEARS_AT" "\$pass_ended" "\$LANE_STARTED" "\$PASS_BUDGET" \\$' || return 1
  matches "$code" '^        "\$\(lane_walk_estimate "\$\(\(pass_ended - pass_began\)\)" "\$LANE_LAST_WALK_SECONDS" "\$CLOCK_WALK_FLOOR"\)" \\$' || return 1
  matches "$code" '^        "\$CLOCK_WAIT_CAP" "\$clock_waits" "\$CLOCK_WAIT_MAX"\)"$' || return 1
  matches "$code" '^CLOCK_WAIT_CAP=[0-9]+$' || return 1
  matches "$code" '^CLOCK_WALK_FLOOR=[1-9][0-9]*$'
}
# The walk estimate needs a walk to remember: the duration of the last pass
# that read the open list, taken inside `one_pass` after the walk loop.
remembers_the_last_walk() {
  local body walk
  body="$(code_of "$1" | sed -n '/^one_pass() {$/,/^}$/p')"
  # The walk is a function of its own since it runs twice (#1508); the clock
  # starts in `one_pass`, before the fetch phase, so the figure covers both.
  walk="$(code_of "$1" | sed -n '/^lane_walk() {$/,/^}$/p')"
  matches "$body" '^  walk_began="\$\(date -u \+%s\)"$' || return 1
  matches "$walk" '^  LANE_LAST_WALK_SECONDS=\$\(\(\$\(date -u \+%s\) - walk_began\)\)$'
}

# --- every head is read at once, and judged in list order ----------------------
# The mechanism is exercised for real, against a stand-in for the API, by
# `merge-lane-fetch.selftest.sh`. What is pinned here is the wiring that test
# cannot see being removed: that the fetch phase runs before the walk, that a
# fetch job leaves before the ranking, that everything after the walk is read
# live, and that the caller can turn the phase off.
fetches_before_it_walks() {
  local body
  body="$(code_of "$1" | sed -n '/^one_pass() {$/,/^}$/p')"
  before "$body" '^  lane_prefetch "\$total"$' '^  lane_walk$'
}
a_fetch_job_ranks_and_acts_on_nothing() {
  local walk
  walk="$(code_of "$1" | sed -n '/^lane_walk() {$/,/^}$/p')"
  before "$walk" '^  if \[ "\$LANE_WALK_ROLE" = fetch \]; then return 0; fi$' '^  ranked="\$\(printf' || return 1
  before "$walk" '^  if \[ "\$LANE_WALK_ROLE" = fetch \]; then return 0; fi$' 'lane_take_action ' || return 1
  # And its output never reaches the log: the deciding walk prints every line.
  matches "$(code_of "$1")" '^  lane_walk >/dev/null 2>&1$'
}
reads_live_once_the_walk_is_over() {
  local walk
  walk="$(code_of "$1" | sed -n '/^lane_walk() {$/,/^}$/p')"
  before "$walk" "^  LANE_REPLAY=''$" '^  if ! base_now="\$\(lane_read_base_tip\)"' || return 1
  before "$walk" "^  LANE_REPLAY=''$" 'lane_take_action '
}
a_fetch_job_never_counts_or_writes() {
  local code
  code="$(code_of "$1")"
  # Recorded before it is counted in this process, and replayed only after.
  before "$code" '^    if \[ -n "\$LANE_RECORD" \]; then$' '^    printf \. >>"\$LANE_CALLS"$' || return 1
  before "$code" '^    printf \. >>"\$LANE_CALLS"$' '^    if \[ -n "\$LANE_REPLAY" \] && lane_gh_can_replay "\$@"; then$'
}
# The refusal comes before the call: a write a fetch job is asked for never
# reaches the network, whatever the walk above it does.
a_fetch_job_refuses_a_write() {
  local code
  code="$(code_of "$1")"
  before "$code" '^  if lane_gh_mutates "\$@"; then$' '^  lane_gh_retry "\$@" >"\$LANE_RECORD/\$n\.out"'
}
counts_the_reads_no_verdict_used() {
  matches "$(code_of "$1")" '^  for \(\(n = 0; n < unused; n\+\+\)\); do printf \. >>"\$LANE_CALLS"; done$'
}
the_fetch_can_be_turned_off() {
  local code
  code="$(code_of "$1")"
  matches "$code" '^FETCH_CONCURRENCY="\$\{FETCH_CONCURRENCY:-8\}"$' || return 1
  matches "$code" '^  \[ "\$jobs" -gt 1 \] \|\| return 0$'
}
the_caller_can_set_the_fetch_concurrency() {
  matches "$(code_of "$1")" '^          FETCH_CONCURRENCY: \$\{\{ inputs\.fetch-concurrency \}\}$' || return 1
  [ "$(awk '/^      fetch-concurrency:/{f=1} f&&/^ *default:/{print $2;exit}' "$1")" = 8 ]
}
check fetches_before_it_walks "$DRIVER" "the walk runs before the fetch phase, so every head is read one after another again"
check a_fetch_job_ranks_and_acts_on_nothing "$DRIVER" "a background fetch job runs on into the ranking and the action, so pull requests are merged concurrently"
check reads_live_once_the_walk_is_over "$DRIVER" "the base tip or the action's own reads could be answered from a recording instead of live"
check a_fetch_job_never_counts_or_writes "$DRIVER" "a fetch job counts its reads in the parent's file or is allowed to make a write"
check counts_the_reads_no_verdict_used "$DRIVER" "reads a fetch job made that no verdict used are missing from the run's API count"
check the_fetch_can_be_turned_off "$DRIVER" "the driver ignores fetch-concurrency, or 1 no longer means a serial walk"
check a_fetch_job_refuses_a_write "$FETCH" "a fetch job is allowed to make a write call"
check the_caller_can_set_the_fetch_concurrency "$CALLEE" "the fetch-concurrency input does not reach the driver, or its default is no longer 8"
mutate "a fetch job makes whatever call it is asked for" "$FETCH" \
  's|^  if lane_gh_mutates "\$@"; then$|  if false; then|' a_fetch_job_refuses_a_write
mutate "the input stops reaching the driver" "$CALLEE" \
  's|^          FETCH_CONCURRENCY: .*$|          FETCH_CONCURRENCY: 8|' the_caller_can_set_the_fetch_concurrency
mutate "the input's default becomes serial" "$CALLEE" \
  '/^      fetch-concurrency:/,/^        type:/s|^        default: 8$|        default: 1|' the_caller_can_set_the_fetch_concurrency
mutate "a read is replayed before this process has counted it" "$DRIVER" \
  's|^    printf \. >>"\$LANE_CALLS"$|    if [ -n "$LANE_REPLAY" ] \&\& lane_gh_can_replay "$@"; then\n      lane_gh_serve\n      return\n    fi\n&|' a_fetch_job_never_counts_or_writes
mutate "the walk runs before the fetch" "$DRIVER" \
  's@^  lane_prefetch "\$total"$@  :@' fetches_before_it_walks
mutate "a fetch job falls through into the ranking" "$DRIVER" \
  's@^  if \[ "\$LANE_WALK_ROLE" = fetch \]; then return 0; fi$@  :@' a_fetch_job_ranks_and_acts_on_nothing
mutate "a fetch job's lines reach the log" "$DRIVER" \
  's@^  lane_walk >/dev/null 2>&1$@  lane_walk@' a_fetch_job_ranks_and_acts_on_nothing
mutate "the replay stays armed after the walk" "$DRIVER" \
  "s@^  LANE_REPLAY=''\$@  :@" reads_live_once_the_walk_is_over
mutate "a fetch job counts in the parent's file" "$DRIVER" \
  's@^    if \[ -n "\$LANE_RECORD" \]; then$@    if false; then@' a_fetch_job_never_counts_or_writes
mutate "unused reads go uncounted" "$DRIVER" \
  's@^  for ((n = 0; n < unused; n++)); do printf \. >>"\$LANE_CALLS"; done$@  :@' counts_the_reads_no_verdict_used
mutate "one job still starts a fetch phase" "$DRIVER" \
  's@^  \[ "\$jobs" -gt 1 \] || return 0$@  :@' the_fetch_can_be_turned_off
# The guard, the decision call and the `fi` as ONE adjacent block. The `if`
# line existing proves nothing: a `fi; if true; then` slipped in under it would
# ask the decision on a blind pass or in a dry run with the guard still there.
never_waits_blind_or_dry() {
  local run
  run="$(code_of "$1" | grep -A4 -E '^    if \[ "\$LANE_FATAL" -eq 0 \] && \[ "\$DRY_RUN" != "true" \]; then$' | tr '\n' '|')"
  matches "$run" '^    if \[ "\$LANE_FATAL" -eq 0 \] && \[ "\$DRY_RUN" != "true" \]; then\|      clock_verdict="\$\(lane_clock_wait [^|]*\|        "\$\(lane_walk_estimate [^|]*\|        "\$CLOCK_WAIT_CAP" [^|]*\|    fi\|$'
}
# The count is what bounds the waits. Without the increment `CLOCK_WAIT_MAX` is
# never reached, and only the pass budget stops a run that keeps waking early.
counts_its_waits() {
  local arm
  arm="$(code_of "$1" | sed -n '/^      wait:clock\*)$/,/^        ;;$/p')"
  matches "$arm" '^        clock_waits=\$\(\(clock_waits \+ 1\)\)$'
}
rereads_now_after_the_wait() {
  # The three lines have to be ADJACENT code lines, in this order: sleep,
  # refresh the clock, start the next pass.
  local run
  run="$(code_of "$1" | grep -A2 -E '^        sleep "\$clock_sleep"$' | tr '\n' '|')"
  matches "$run" '^        sleep "\$clock_sleep"\|        now="\$\(date -u \+%s\)"\|        continue\|$'
}
# The cap has to leave the read after the wait room inside the DEFAULT pass
# budget, or the fleet's default configuration can never take a wait at all.
cap_fits_the_default_budget() {
  local cap budget
  cap="$(sed -n 's/^CLOCK_WAIT_CAP=\([0-9]*\)$/\1/p' "$1")"
  budget="$(sed -n '/^      pass-budget-seconds:$/,/^        default:/ s/^        default: \([0-9]*\)$/\1/p' "$CALLEE")"
  [[ "$cap" =~ ^[0-9]+$ ]] && [[ "$budget" =~ ^[0-9]+$ ]] && [ "$cap" -lt "$budget" ]
}

check review_hold_records_its_clock "$DRIVER" "the review-bots hold does not tell the run when it clears (#1402)"
check base_health_hold_records_its_clock "$DRIVER" "the base-health hold does not tell the run when it clears (#1402)"
check every_pass_starts_with_no_clock "$DRIVER" "a pass inherits the previous pass's clock hold"
check asks_the_clock_decision_within_the_budget "$DRIVER" "the run loop does not ask lane_clock_wait with the cap and the pass budget"
check never_waits_blind_or_dry "$DRIVER" "the run may wait out a clock on a blind pass or in a dry run"
check rereads_now_after_the_wait "$DRIVER" "the run does not re-read now after waiting out a clock"
check cap_fits_the_default_budget "$DRIVER" "CLOCK_WAIT_CAP does not fit inside the default pass budget"
check remembers_the_last_walk "$DRIVER" "one_pass does not record how long its walk took"
check counts_its_waits "$DRIVER" "the run does not count its clock waits, so CLOCK_WAIT_MAX never binds"

mutate "the review hold stops recording its clock" "$DRIVER" \
  '/(review_origin + REVIEW_GRACE))")"$/d' review_hold_records_its_clock
mutate "a clamped review age is trusted as the origin" "$DRIVER" \
  '/^          if \[ "\$review_age" -eq 0 \]; then review_origin=/d' review_hold_records_its_clock
mutate "the wait count is never incremented" "$DRIVER" \
  '/^        clock_waits=\$((clock_waits + 1))$/d' counts_its_waits
mutate "a fi; if true bypass under the guard" "$DRIVER" \
  's@^\(    if \[ "\$LANE_FATAL" -eq 0 \] && \[ "\$DRY_RUN" != "true" \]; then\)$@\1\n    fi; if true; then@' never_waits_blind_or_dry
mutate "the walk is budgeted as the halted pass alone" "$DRIVER" \
  's@"\$(lane_walk_estimate "\$((pass_ended - pass_began))" "\$LANE_LAST_WALK_SECONDS" "\$CLOCK_WALK_FLOOR")"@"$((pass_ended - pass_began))"@' asks_the_clock_decision_within_the_budget
mutate "the walk duration is never recorded" "$DRIVER" \
  '/^  LANE_LAST_WALK_SECONDS=\$((/d' remembers_the_last_walk
mutate "the base-health hold stops recording its clock" "$DRIVER" \
  '/BASE_HEALTH_GRACE - age))")"$/d' base_health_hold_records_its_clock
mutate "the per-pass reset is removed" "$DRIVER" \
  "s@^  LANE_CLOCK_CLEARS_AT=''\$@  :@" every_pass_starts_with_no_clock
mutate "the cap is replaced by the pass budget" "$DRIVER" \
  's@"\$CLOCK_WAIT_CAP" "\$clock_waits"@"\$PASS_BUDGET" "\$clock_waits"@' asks_the_clock_decision_within_the_budget
mutate "the wait stops counting the walk after it" "$DRIVER" \
  's@"\$((pass_ended - pass_began))"@0@' asks_the_clock_decision_within_the_budget
mutate "a dry run may sleep" "$DRIVER" \
  's@ && \[ "\$DRY_RUN" != "true" \]; then$@; then@' never_waits_blind_or_dry
mutate "a blind pass may sleep" "$DRIVER" \
  's@^    if \[ "\$LANE_FATAL" -eq 0 \] && @    if @' never_waits_blind_or_dry
mutate "the clock is not re-read after the wait" "$DRIVER" \
  's@^        now="\$(date -u +%s)"$@        :@' rereads_now_after_the_wait
mutate "the wait no longer sleeps" "$DRIVER" \
  's@^        sleep "\$clock_sleep"$@        :@' rereads_now_after_the_wait
mutate "the cap grows past the default budget" "$DRIVER" \
  's@^CLOCK_WAIT_CAP=.*@CLOCK_WAIT_CAP=900@' cap_fits_the_default_budget

check recovers_a_failed_pass "$CALLEE" "a failed lane pass is not followed by exactly one dispatched pass as soon as a probe with its own App token stops being rate limited, so every pull request that went green during it waits for an unrelated CI completion"
check documented_callers_grant_the_dispatch "$DOC" "the documented callers do not grant actions: write, so a consumer who copies them gets a recover job that is refused with a 403"
mutate "a cancelled (evicted) lane run is recovered" "$CALLEE" \
  "s@needs\.lane\.result == 'failure'@needs.lane.result != 'success'@" recovers_a_failed_pass
mutate "a dispatched pass is recovered again, so a failing lane loops" "$CALLEE" \
  "s@ && github\.event_name != 'workflow_dispatch'@@" recovers_a_failed_pass
mutate "a pass marked as recovered is recovered again" "$CALLEE" \
  "s@ && github\.event\.inputs\.recovered != 'true'@@" recovers_a_failed_pass
mutate "a pass started by a dispatched run's completion is recovered again" "$CALLEE" \
  "s@ && github\.event\.workflow_run\.event != 'workflow_dispatch'@@" recovers_a_failed_pass
mutate "a fork's draft/ready toggle can hold the merge-lane group" "$CALLEE" \
  "s@ && !(github\.event_name == 'pull_request_target' && github\.event\.pull_request\.head\.repo\.full_name != github\.repository)@@" recovers_a_failed_pass
mutate "a fork's CI completion can hold the merge-lane group through the recover wait" "$CALLEE" \
  "s@ && !(github\.event_name == 'workflow_run' && github\.event\.workflow_run\.head_repository\.full_name != github\.repository)@@" recovers_a_failed_pass
mutate "the workflow_run fork guard is inverted, so only a fork's pass recovers" "$CALLEE" \
  "s@head_repository\.full_name != github\.repository) && !(github\.event_name == 'pull_request_target'@head_repository.full_name == github.repository) \&\& !(github.event_name == 'pull_request_target'@" recovers_a_failed_pass
mutate "the fork guard compares the wrong repository" "$CALLEE" \
  "s@head\.repo\.full_name != github\.repository@head.repo.full_name != github.event.repository.full_name@" recovers_a_failed_pass
mutate "the dispatch is made with the App's exhausted token" "$CALLEE" \
  's@DISPATCH_TOKEN: \${{ github\.token }}@DISPATCH_TOKEN: ${{ secrets.app-private-key }}@' recovers_a_failed_pass
mutate "the recover job may not dispatch" "$CALLEE" \
  's@^      actions: write$@      actions: read@' recovers_a_failed_pass
mutate "the probe is made with the repository's token, whose quota is not the App's" "$CALLEE" \
  's@^          APP_TOKEN: .*@          APP_TOKEN: ${{ github.token }}@' recovers_a_failed_pass
mutate "the recover job mints no App token" "$CALLEE" \
  '/^  recover:$/,$s|^        uses: actions/create-github-app-token@.*|        uses: actions/github-script@v7|' recovers_a_failed_pass
mutate "the lane job reads the /rate_limit window again" "$CALLEE" \
  's@^        run: bash scripts/ci/merge-lane\.sh$@        run: bash scripts/ci/merge-lane.sh \&\& bash scripts/ci/merge-lane-recover.sh read-reset@' recovers_a_failed_pass
mutate "the recover-workflow input is ignored" "$CALLEE" \
  's@^          RECOVER_WORKFLOW: .*@          RECOVER_WORKFLOW: merge-lane-events.yml@' recovers_a_failed_pass
mutate "a caller example drops the grant" "$DOC" \
  '0,/^      actions: write$/{/^      actions: write$/d}' documented_callers_grant_the_dispatch

_rc_out="$(recover_cases "$RECOVER")"
[ "$(printf '%s\n' "$_rc_out" | grep -c '^PASS ')" -eq 10 ] || bad "recover cases: expected 10 PASS lines, got: $(printf '%s' "$_rc_out" | tr '\n' ' ')"
while IFS= read -r _rc_line; do
  case "$_rc_line" in
    PASS\ *) ok ;;
    FAIL\ *) bad "behavioural merge-lane-recover: ${_rc_line#FAIL }" ;;
  esac
done <<<"$_rc_out"
recover_mutant "the wait has no floor" 's@^RECOVER_MIN_WAIT=30$@RECOVER_MIN_WAIT=0@' recover-floor-then-one-dispatch
recover_mutant "a refusal is not asked again for 15 minutes" 's@^RECOVER_PROBE_EVERY=60$@RECOVER_PROBE_EVERY=900@' recover-reprobes-until-answered
recover_mutant "the refusal's own reset is ignored" 's@^    w=\$((reset - now + 1))$@    :@' recover-follows-the-refusals-reset
recover_mutant "the wait is uncapped" 's@^RECOVER_MAX_WAIT=900$@RECOVER_MAX_WAIT=99999@' recover-wait-is-capped
recover_mutant "every 403 is read as a rate limit" "s@^    403) grep -qi 'rate limit' \"\\\$RECOVER_BODY\" ;;\$@    403) return 0 ;;@" recover-other-refusal-ends-the-wait
recover_mutant "every answer is read as a rate limit" 's@^    \*) return 1 ;;$@    *) return 0 ;;@' recover-floor-then-one-dispatch
recover_mutant "the probe's answer is not used for the default branch" 's@^  if \[ -z "\$ref" \] && \[ "\$code" = 200 \]; then ref=.*@  :@' recover-reads-the-default-branch
recover_mutant "an unset default branch is not looked up after a refused wait" 's@^  if \[ -z "\$ref" \]; then$@  ref="${ref:-main}"; if false; then@' recover-reads-the-default-branch
recover_mutant "the probe asks with the repository's token" 's@^    code="\$(api "\$APP_TOKEN" GET@    code="$(api "$DISPATCH_TOKEN" GET@' recover-tokens-not-in-argv
recover_mutant "the token goes back into curl argv" 's@-X "$method" --config -$@-X "$method" -H "Authorization: Bearer $token" --config -@' recover-tokens-not-in-argv
recover_mutant "the recovery runs without an App token" 's@^  \[ -n "\${APP_TOKEN:-}" \] || die .*@  :@' recover-needs-the-app-token
recover_mutant "the dispatch no longer marks its pass" 's@,\\"inputs\\":{\\"recovered\\":\\"true\\"}@@' recover-floor-then-one-dispatch
recover_mutant "a refused dispatch ends green" 's@^  if \[ "\$code" != 204 \]; then$@  if false; then@' recover-refusal-is-red
recover_mutant "any workflow name is posted" 's@^  \[\[ "\$wf" =~ .*@  :@' recover-workflow-name-checked

_rf_out="$(behavioural_refusal_cases)"
while IFS= read -r _rf_line; do
  case "$_rf_line" in
    PASS\ *) ok ;;
    FAIL\ *) bad "behavioural lane_report_refusal: ${_rf_line#FAIL }" ;;
    '') : ;;
    *) bad "behavioural lane_report_refusal: unparseable result line '$_rf_line'" ;;
  esac
done <<<"$_rf_out"

# ---------------------------------------------------------------------------
# BEHAVIOURAL CASES: THE HOLD IS RE-READ BEFORE THE MERGE CALL (#1514).
#
# `lane_take_action` run with `gh` stubbed: the fresh pull-request read answers
# per case, and the merge PUT is recorded instead of sent. The property is that
# NO merge call goes out when the fresh read shows the label gone, a draft, a
# moved head or a closed pull request — PR #1513 merged three minutes after its
# label came off. Removing the fresh read from the merge arm fails every
# "held" case below, because the stubbed PUT then succeeds.
# ---------------------------------------------------------------------------
behavioural_premerge_cases() {
  local fix
  fix="$(mktemp -d)"
  # shellcheck disable=SC2034  # read by the evalled driver functions.
  local R="owner/repo" LANE_MERGED_THIS_RUN=0 LANE_BASE=main
  # shellcheck disable=SC2034
  declare -A LANE_LABEL_WAIVED=()
  local fn
  eval "$(sed -n "/^lane_premerge_verdict() {/,/^}/p" "$DECISION")"
  eval "$(sed -n "/^lane_landed_commit() {/,/^}/p" "$DECISION")"
  eval "$(sed -n "/^lane_take_action() {/,/^}/p" "$DRIVER")"
  for fn in lane_premerge_verdict lane_landed_commit lane_take_action; do
    if ! declare -F "$fn" >/dev/null 2>&1; then
      echo "FAIL $fn could not be lifted, so no pre-merge case ran"
      rm -rf "$fix"
      return
    fi
  done
  # shellcheck disable=SC2317,SC2329  # reached through the evalled functions.
  gh() {
    case "$*" in
      *'-X PUT'*'/merge'*) printf '%s\n' "$*" >>"$fix/merged" ;;
      *'repos/owner/repo/pulls/7 '*'--jq'*)
        [ -f "$fix/fresh" ] || return 1
        cat "$fix/fresh"
        echo "${SAME_REPO-true}"
        ;;
      # The base's recent commits, already shaped by `--jq` as "sha subject".
      *'repos/owner/repo/commits?sha=main'*)
        [ -f "$fix/commits" ] || return 1
        cat "$fix/commits"
        ;;
      *) echo "premerge stub: unexpected gh call '$*'" >&2; return 1 ;;
    esac
  }
  local V=aaaaaaaa1111
  # `--jq` prints an empty line for an unlabelled pull request, so the fixture
  # does too: four lines, the last one empty.
  local UNLABELLED=$'open\nfalse\n'"$V"$'\n\n'
  _pm_case() { # <label> <want: merged|held> <require_label> <fresh-lines or __none__>
    rm -f "$fix/merged" "$fix/fresh"
    [ "$4" = "__none__" ] || printf '%s' "$4" >"$fix/fresh"
    local rc=0
    REQUIRE_LABEL="$3" lane_take_action 7 "$V" "merge:ready green=3 total=3" >/dev/null 2>&1 || rc=$?
    local got=held
    [ -s "$fix/merged" ] && got=merged
    if [ "$got" = "$2" ] && { [ "$got" = merged ] || [ "$rc" = 2 ]; }; then
      printf 'PASS %s\n' "$1"
    else
      printf 'FAIL %s — %s (rc=%s), want %s\n' "$1" "$got" "$rc" "$2"
    fi
  }
  _pm_case "#1514: label removed after the walk — no merge call" held ready-to-merge "$UNLABELLED"
  _pm_case "flipped to draft after the walk — no merge call" held ready-to-merge $'open\ntrue\n'"$V"$'\nready-to-merge\n'
  _pm_case "head moved after the walk — no merge call" held ready-to-merge $'open\nfalse\nbbbbbbbb2222\nready-to-merge\n'
  _pm_case "closed after the walk — no merge call" held ready-to-merge $'closed\nfalse\n'"$V"$'\nready-to-merge\n'
  _pm_case "an unreadable fresh read — no merge call" held ready-to-merge __none__
  _pm_case "still labelled, open, same head — merges" merged ready-to-merge $'open\nfalse\n'"$V"$'\nready-to-merge\n'
  _pm_case "no label gate — the label is not a hold, so it merges" merged '' "$UNLABELLED"
  SAME_REPO=false _pm_case "a green pull request from a fork — no merge call" held '' "$UNLABELLED"
  SAME_REPO='' _pm_case "an unread head repository — no merge call" held '' "$UNLABELLED"
  # 2026-11-04: a merge call that got a 502 landed anyway and GitHub kept the
  # pull request open; merging it again added an empty commit to main.
  printf '%s\n' "1111111 fix: other (#6)" "f16ff79 feat: this one (#7)" >"$fix/commits"
  _pm_case "already on the base, still shown open — no second merge call" held '' "$UNLABELLED"
  printf '%s\n' "1111111 fix: other (#6)" "2222222 feat: q (#77)" >"$fix/commits"
  _pm_case "only other pull requests on the base — merges" merged '' "$UNLABELLED"
  rm -f "$fix/commits"
  _pm_case "an unreadable commit list does not hold the merge" merged '' "$UNLABELLED"
  if [ -f "$fix/merged" ] && ! grep -q -- "sha=$V" "$fix/merged"; then
    echo "FAIL the merge call does not pin the verified sha"
  else
    echo "PASS the merge call pins the verified sha"
  fi
  # shellcheck disable=SC2034  # read by the evalled lane_take_action.
  LANE_LABEL_WAIVED[7]="$V"
  _pm_case "a pin-bump waiver for this head waives the label" merged ready-to-merge "$UNLABELLED"
  rm -rf "$fix"
}

# #1449: a failed base re-read is a read failure, retried, and never an error
# body reported as a moved tip. Runs the shipped function against a stub `gh`.
behavioural_base_read_cases() {
  local fix
  fix="$(mktemp -d)"
  # shellcheck disable=SC2034  # read by the evalled driver function.
  local R="owner/repo" LANE_BASE=main
  eval "$(sed -n "/^LANE_BASE_READ_ATTEMPTS=/p" "$DRIVER")"
  eval "$(sed -n "/^lane_read_base_tip() {/,/^}/p" "$DRIVER")"
  if ! declare -F lane_read_base_tip >/dev/null 2>&1; then
    echo "FAIL lane_read_base_tip could not be lifted, so no base-read case ran"
    rm -rf "$fix"
    return
  fi
  local GOOD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  # shellcheck disable=SC2317,SC2329  # reached through the evalled function.
  sleep() { :; }
  # shellcheck disable=SC2317,SC2329
  gh() { # fails the first $FAILS calls, then answers $GOOD (or $ANSWER)
    local n
    n=$(($(cat "$fix/n" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$fix/n"
    if [ "$n" -le "${FAILS:-0}" ]; then
      echo "HTTP 502: Bad Gateway" >&2
      return 1
    fi
    printf '%s
' "${ANSWER:-$GOOD}"
  }
  _br_case() { # <label> <fails> <want-rc> <want-out-regex> [answer]
    rm -f "$fix/n"
    local out rc=0
    out="$(FAILS="$2" ANSWER="${5:-}" lane_read_base_tip)" || rc=$?
    if [ "$rc" = "$3" ] && [ "$(printf '%s' "$out" | grep -cE -- "$4")" -gt 0 ]; then
      printf 'PASS %s
' "$1"
    else
      printf 'FAIL %s — rc=%s out=%s
' "$1" "$rc" "$out"
    fi
  }
  _br_case "a healthy read returns the sha" 0 0 "^$GOOD\$"
  _br_case "one transient failure is retried and succeeds" 1 0 "^$GOOD\$"
  _br_case "two transient failures are retried and succeed" 2 0 "^$GOOD\$"
  _br_case "a persistent failure is a failure carrying the reason, not a sha" 9 1 "502"
  _br_case "an exit-0 error body is a failure, never a tip" 0 1 "unexpected answer" '{"message":"Server Error"}'
  rm -rf "$fix"
}

# #1529: a red base is re-run ONCE, by the run's own token, and only where a
# failing base-health job failed on attempt 1. Runs the shipped function
# against a stub `gh`, so what is tested is what the lane does.
behavioural_base_rerun_cases() {
  local fix
  fix="$(mktemp -d)"
  # shellcheck disable=SC2034  # read by the evalled driver function.
  local R="owner/repo" GH_TOKEN=app-token
  eval "$(sed -n "/^lane_base_rerun_failed() {/,/^}/p" "$DRIVER")"
  if ! declare -F lane_base_rerun_failed >/dev/null 2>&1; then
    echo "FAIL lane_base_rerun_failed could not be lifted, so no re-run case ran"
    rm -rf "$fix"
    return
  fi
  # shellcheck disable=SC2317,SC2329  # reached through the evalled function.
  gh() {
    printf '%s %s\n' "$GH_TOKEN" "$*" >>"$fix/calls"
    case "$*" in
      *'-X POST'*'/actions/runs/'*'/rerun-failed-jobs'*) [ ! -f "$fix/refuse" ] || { echo 'HTTP 403: Resource not accessible by integration'; return 1; } ;;
      *'actions/runs?head_sha='*) cat "$fix/runs" ;;
      *'actions/runs/'*'/jobs'*) cat "$fix/jobs" ;;
      *) echo "rerun stub: unexpected gh call '$*'" >&2; return 1 ;;
    esac
  }
  # _rr_case <label> <want: rerun|none> <failing names, |-separated> <run attempt> <failed jobs> [dry|refuse|notoken]
  # <failed jobs>: one `name::failed step` per line (`name` alone = no step failed),
  # turned into the tab-separated lines the driver's --jq prints.
  # DRY_RUN, LANE_RERUN_TOKEN and LANE_BASE_FAILING are locals that
  # lane_base_rerun_failed reads through bash's dynamic scope.
  # shellcheck disable=SC2034
  _rr_case() {
    rm -f "$fix/calls" "$fix/refuse"
    : >"$fix/calls"
    printf '101 %s\n' "$4" >"$fix/runs"
    printf '%s\n' "${5//::/$'\t'}" >"$fix/jobs"
    local DRY_RUN=false LANE_RERUN_TOKEN=run-token
    [ "${6:-}" = dry ] && DRY_RUN=true
    [ "${6:-}" = refuse ] && : >"$fix/refuse"
    [ "${6:-}" = notoken ] && LANE_RERUN_TOKEN=''
    local -a LANE_BASE_FAILING=()
    [ -z "$3" ] || IFS='|' read -r -a LANE_BASE_FAILING <<<"$3"
    local rc=0 out
    out="$(lane_base_rerun_failed aaaaaaaa1111 2>&1)" || rc=$?
    local got=none
    grep -q 'rerun-failed-jobs' "$fix/calls" && got=rerun
    if [ "$got" = "$2" ] && [ "$rc" = 0 ]; then
      printf 'PASS %s\n' "$1"
    else
      printf 'FAIL %s — %s (rc=%s), want %s; output: %s\n' "$1" "$got" "$rc" "$2" "${out//$'\n'/ }"
    fi
  }
  _rr_case "a failing base-health job on attempt 1 is re-run" rerun main-health 1 main-health
  if grep -q '^run-token .*-X POST repos/owner/repo/actions/runs/101/rerun-failed-jobs' "$fix/calls" && ! grep -q '^app-token .*-X POST' "$fix/calls"; then
    echo "PASS the re-run uses the run's own token, never the App's"
  else
    echo "FAIL the re-run must use LANE_RERUN_TOKEN, not the App token; calls: $(tr '\n' ' ' <"$fix/calls")"
  fi
  _rr_case "attempt 2 already was the retry — no second re-run" none main-health 2 'main-health::Typecheck'
  _rr_case "attempt 2 failed in checkout — one last re-run" rerun main-health 2 'main-health::Run actions/checkout@fbc6f39'
  _rr_case "attempt 2 failed setting up the job — one last re-run" rerun main-health 2 'main-health::Set up job'
  _rr_case "attempt 2 with no failed step (runner lost) — one last re-run" rerun main-health 2 main-health
  _rr_case "attempt 2 in a step that only mentions checkout is the code's failure" none main-health 2 'main-health::Run checkout-flow tests'
  _rr_case "attempt 3 failed in checkout — the halt waits for a person" none main-health 3 'main-health::Run actions/checkout@fbc6f39'
  _rr_case "attempt 2: the infra verdict is the failing base-health job's, not another's" none main-health 2 $'lint::Set up job\nmain-health::Typecheck'
  _rr_case "a run whose failed job is not a failing base-health name is left alone" none main-health 1 lint
  _rr_case "no failing base-health name — nothing is read or re-run" none '' 1 main-health
  if [ ! -s "$fix/calls" ]; then echo "PASS an empty failing list makes no API call"; else
    echo "FAIL an empty failing list still called the API: $(tr '\n' ' ' <"$fix/calls")"
  fi
  _rr_case "dry-run only says what it would re-run" none main-health 1 main-health dry
  _rr_case "no workflow token — warns, does not re-run" none main-health 1 main-health notoken
  _rr_case "a refused re-run is a warning and the pass goes on" rerun main-health 1 main-health refuse
  rm -rf "$fix"
}

# #1830 / #1761: a push-only base-health check is RUN on the first eligible fix
# candidate — once, by the run's own token, never on a fork — and the row says
# why whenever it is not. Runs the shipped function and the shipped decision
# against a stub `gh`, so what is tested is what the lane does.
# shellcheck disable=SC2034  # every fixture variable is read by the evalled driver.
behavioural_base_dispatch_cases() {
  local fix
  fix="$(mktemp -d)"
  # shellcheck disable=SC2034  # read by the evalled driver function.
  local R="owner/repo" GH_TOKEN=app-token
  eval "$(sed -n "/^lane_base_dispatch_fix() {/,/^}/p; /^lane_name_in() {/,/^}/p; /^LANE_BASE_REPAIR_BY_HAND=/p" "$DRIVER")"
  eval "$(sed -n "/^lane_base_dispatch_verdict() {/,/^}/p" "$DECISION")"
  if ! declare -F lane_base_dispatch_fix >/dev/null 2>&1 || ! declare -F lane_base_dispatch_verdict >/dev/null 2>&1 \
    || ! declare -F lane_name_in >/dev/null 2>&1; then
    echo "FAIL lane_base_dispatch_fix could not be lifted, so no dispatch case ran"
    rm -rf "$fix"
    return
  fi
  # shellcheck disable=SC2317,SC2329  # reached through the evalled function.
  gh() {
    printf '%s %s\n' "$GH_TOKEN" "$*" >>"$fix/calls"
    case "$*" in
      *'-X POST'*'/actions/workflows/'*'/dispatches'*)
        [ ! -f "$fix/refuse" ] || { echo "HTTP 422: Workflow does not have 'workflow_dispatch' trigger"; return 1; } ;;
      *'/pulls/'*) cat "$fix/head" ;;
      *'/check-runs?check_name='*) echo 555 ;;
      *'actions/runs?check_suite_id=555'*) printf '42\tmain-health\n' ;;
      *'actions/workflows/42/runs?head_sha='*) cat "$fix/run" ;;
      *) echo "dispatch stub: unexpected gh call '$*'" >&2; return 1 ;;
    esac
  }
  # shellcheck disable=SC2034  # read by the evalled function through dynamic scope.
  local LANE_WALK_ROLE DRY_RUN LANE_RERUN_TOKEN LANE_BASE_DISPATCH_SPENT LANE_BASE_DISPATCH_WF LANE_BASE_DISPATCH_NOTE
  local -a REQUIRED=(ci generic-binary) LANE_BASE_FAILING=(main-health)
  # _bd_reset: a fresh pass. _bd_case <label> <want: dispatch|none> <note ERE>
  #   <pre-verdict> <head-states> [fork|refuse|dry|fetch]
  # The run fixture is `$fix/run` (`none` unless a case writes another).
  _bd_reset() {
    LANE_WALK_ROLE=decide DRY_RUN=false LANE_RERUN_TOKEN=run-token
    LANE_BASE_DISPATCH_SPENT='' LANE_BASE_DISPATCH_WF=''
    echo none >"$fix/run"
  }
  _bd_case() {
    rm -f "$fix/refuse"
    : >"$fix/calls"
    printf 'fix-branch\nowner/repo\nowner/repo\n' >"$fix/head"
    [ "${6:-}" = fork ] && printf 'fix-branch\nstranger/repo\nowner/repo\n' >"$fix/head"
    [ "${6:-}" = refuse ] && : >"$fix/refuse"
    [ "${6:-}" = dry ] && DRY_RUN=true
    [ "${6:-}" = fetch ] && LANE_WALK_ROLE=fetch
    printf '%b' "$5" >"$fix/states"
    local got=none
    lane_base_dispatch_fix 7 headsha1111 "$fix/states" "$4" 0 basesha2222 >"$fix/out" 2>&1
    grep -q 'dispatches' "$fix/calls" && got=dispatch
    if [ "$got" = "$2" ] && [[ "$LANE_BASE_DISPATCH_NOTE" =~ $3 ]]; then
      printf 'PASS %s\n' "$1"
    else
      printf 'FAIL %s — %s, note "%s", want %s /%s/; output: %s\n' "$1" "$got" "$LANE_BASE_DISPATCH_NOTE" "$2" "$3" "$(tr '\n' ' ' <"$fix/out")"
    fi
  }
  local GREEN='success ci\nsuccess generic-binary\nabsent main-health\n'
  _bd_reset
  _bd_case "green, up to date, same repository: the base-health workflow is dispatched" dispatch "dispatched on the head" "merge:ready" "$GREEN"
  if grep -q '^run-token .*-X POST repos/owner/repo/actions/workflows/42/dispatches -f ref=fix-branch' "$fix/calls" \
    && ! grep -q '^app-token .*-X POST' "$fix/calls" && grep -q "dispatched 'main-health' on #7 (fix-branch @ headsha1)" "$fix/out"; then
    echo "PASS the dispatch names the head branch, uses the run's own token and says so"
  else
    echo "FAIL the dispatch must POST ref=<head branch> with LANE_RERUN_TOKEN and log it; calls: $(tr '\n' ' ' <"$fix/calls") output: $(tr '\n' ' ' <"$fix/out")"
  fi
  _bd_case "a second eligible candidate in the same pass is not dispatched" none "another candidate" "merge:ready" "$GREEN"
  if [ ! -s "$fix/calls" ]; then echo "PASS a spent pass makes no API call"; else
    echo "FAIL a spent pass still called the API: $(tr '\n' ' ' <"$fix/calls")"
  fi
  _bd_reset
  echo in_progress >"$fix/run"
  _bd_case "a run already in flight on the head sha: no second dispatch" none "running on head" "merge:ready" "$GREEN"
  _bd_reset
  echo completed >"$fix/run"
  _bd_case "a run that completed on the head without the check: not dispatched again" none "repair by hand" "merge:ready" "$GREEN"
  _bd_reset
  _bd_case "the check pending on the head is running, with no read at all" none "running on head" "merge:ready" \
    'success ci\nsuccess generic-binary\npending main-health\n'
  _bd_reset
  _bd_case "a fork's head is never dispatched, and the row says why" none "fork" "merge:ready" "$GREEN" fork
  if ! grep -q 'check-runs\|workflows' "$fix/calls" && grep -q 'repair by hand' "$fix/out"; then
    echo "PASS a fork reads no workflow and names the manual repair"
  else
    echo "FAIL a fork must stop at the head read and name the manual repair; calls: $(tr '\n' ' ' <"$fix/calls") output: $(tr '\n' ' ' <"$fix/out")"
  fi
  _bd_reset
  _bd_case "a workflow with no workflow_dispatch trigger is reported, and the lane waits" dispatch "cannot be dispatched" "merge:ready" "$GREEN" refuse
  if grep -q "no 'workflow_dispatch' trigger" "$fix/out"; then echo "PASS a 422 names the missing trigger"; else
    echo "FAIL a refused dispatch must name the missing trigger; output: $(tr '\n' ' ' <"$fix/out")"
  fi
  _bd_reset
  _bd_case "a dry run only says what it would dispatch" none "dry-run" "merge:ready" "$GREEN" dry
  _bd_reset
  _bd_case "a fetch job never dispatches" none "^$" "merge:ready" "$GREEN" fetch
  _bd_reset
  _bd_case "a head where the check already passed needs nothing" none "^$" "merge:ready" \
    'success ci\nsuccess generic-binary\nsuccess main-health\n'
  _bd_reset
  _bd_case "a candidate whose required checks are not green is not run" none "^$" "wait:pending" "$GREEN"
  _bd_reset
  LANE_BASE_FAILING=(main-health nightly-health)
  _bd_case "two push-only checks red: the one the head has not passed is the one run" dispatch "'nightly-health' dispatched" \
    "merge:ready" 'success ci\nsuccess generic-binary\nsuccess main-health\nabsent nightly-health\n'
  LANE_BASE_FAILING=(main-health)
  rm -rf "$fix"
}

# #1839: the full tier at merge time. `lane_full_gate` is run, with the shipped
# decision, against a stub `gh`: the exact dispatch path and body, once per head
# sha, never on a fork or from a fetch job, and one comment per red head sha.
# Prints `PASS <id>` / `FAIL <id> — why` so `full_mutant` below can require a
# mutated driver to fail a NAMED case, not merely some case.
# shellcheck disable=SC2034,SC2317,SC2329  # fixture variables and stubs are read by the evalled driver.
behavioural_full_gate_cases() {
  local driver="$1" decision="$2" fix
  fix="$(mktemp -d)"
  local R="owner/repo" GH_TOKEN=app-token FULL_CHECK=ci-full FULL_WORKFLOW=pr-full.yml BUDGET=1800 LANE_BASE=main
  local LANE_WALK_ROLE DRY_RUN LANE_RERUN_TOKEN LANE_FULL_VERDICT
  local -A LANE_FULL_DISPATCHED=()
  eval "$(sed -n "/^lane_full_gate() {/,/^}/p; /^lane_full_bucket() {/,/^}/p; /^lane_comment_full_red_once() {/,/^}/p; /^full_red_marker() /p" "$driver")"
  eval "$(sed -n "/^lane_full_verdict() {/,/^}/p; /^lane_full_dispatch_refused() {/,/^}/p" "$decision")"
  if ! declare -F lane_full_gate >/dev/null 2>&1 || ! declare -F lane_full_verdict >/dev/null 2>&1 \
    || ! declare -F lane_full_dispatch_refused >/dev/null 2>&1 \
    || ! declare -F lane_comment_full_red_once >/dev/null 2>&1 || ! declare -F full_red_marker >/dev/null 2>&1; then
    echo "FAIL full-lifted — lane_full_gate could not be lifted, so no full-tier case ran"
    rm -rf "$fix"
    return
  fi
  gh() {
    printf '%s %s\n' "$GH_TOKEN" "$*" >>"$fix/calls"
    case "$*" in
      *'-X POST'*'/dispatches'*) [ ! -f "$fix/refuse" ] || { cat "$fix/refuse"; return 1; } ;;
      *'/issues/7/comments?per_page'*) cat "$fix/comments" ;;
      *'/issues/7/comments'*) printf '%s\n' "$*" | tr '\n' ' ' >>"$fix/posted" ;;
      *'/pulls/7'*) cat "$fix/head" ;;
      *'actions/workflows/pr-full.yml/runs?head_sha=headsha1111'*) cat "$fix/run" ;;
      *'/check-runs?check_name=ci-full'*) echo "https://github.com/owner/repo/runs/99" ;;
      *) echo "full stub: unexpected gh call '$*'" >&2; return 1 ;;
    esac
  }
  # _fg <id> <want-verdict> <pre-verdict> <bucket> [fork|dry|fetch|refuse|again]
  _fg() {
    local id="$1" want="$2" pre="$3" bucket="$4" mode="${5:-}"
    LANE_WALK_ROLE=decide DRY_RUN=false LANE_RERUN_TOKEN=run-token
    [ "$mode" = again ] || LANE_FULL_DISPATCHED=()
    : >"$fix/calls"
    rm -f "$fix/refuse" "$fix/posted"
    printf 'feat-branch\nowner/repo\nowner/repo\n' >"$fix/head"
    [ "$mode" = fork ] && printf 'feat-branch\nstranger/repo\nowner/repo\n' >"$fix/head"
    [ "$mode" = dry ] && DRY_RUN=true
    [ "$mode" = fetch ] && LANE_WALK_ROLE=fetch
    case "$mode" in
      refuse422) echo "gh: Workflow does not have 'workflow_dispatch' trigger (HTTP 422)" >"$fix/refuse" ;;
      refuse404) echo "gh: Not Found (HTTP 404)" >"$fix/refuse" ;;
      refuse403) echo "gh: Resource not accessible by integration (HTTP 403)" >"$fix/refuse" ;;
    esac
    if [ -n "$bucket" ]; then printf '%s ci-full\n' "$bucket" >"$fix/states"; else : >"$fix/states"; fi
    lane_full_gate 7 headsha1111 "$pre" "$fix/states" 10 >"$fix/out" 2>&1
    if [ "$LANE_FULL_VERDICT" = "$want" ]; then echo "PASS $id"; else
      echo "FAIL $id — verdict '$LANE_FULL_VERDICT', want '$want'; calls: $(tr '\n' ' ' <"$fix/calls") output: $(tr '\n' ' ' <"$fix/out")"
    fi
  }
  # _fgc <id> <condition-description> <command...> — an extra assertion on the last case.
  _fgc() {
    local id="$1" desc="$2"
    shift 2
    if "$@"; then echo "PASS $id"; else echo "FAIL $id — $desc; calls: $(tr '\n' ' ' <"$fix/calls")"; fi
  }
  local MR="merge:ready green=2 total=2"
  echo none >"$fix/run"
  : >"$fix/comments"

  _fg full-dispatch dispatch:full "$MR" absent
  _fgc full-dispatch-call "the dispatch must POST exactly the workflow, the head branch and the two string inputs, with the run's token" \
    grep -qxF 'run-token api -X POST repos/owner/repo/actions/workflows/pr-full.yml/dispatches -f ref=feat-branch -f inputs[pr]=7 -f inputs[head-sha]=headsha1111' "$fix/calls"
  _fgc full-dispatch-not-app "the App token must never dispatch" bash -c '! grep -q "^app-token .*-X POST" "$1"' _ "$fix/calls"
  _fg full-once "wait:full dispatched=this-run" "$MR" absent again
  _fgc full-once-no-call "a second look at the same sha in the same run must make no call at all" bash -c '! [ -s "$1" ]' _ "$fix/calls"
  echo queued >"$fix/run"
  _fg full-queued-run wait:full "$MR" absent
  _fgc full-queued-no-post "a queued run on the head must not be dispatched again" bash -c '! grep -q dispatches "$1"' _ "$fix/calls"
  echo completed >"$fix/run"
  _fg full-ran-no-check skip:full-no-check "$MR" absent
  echo none >"$fix/run"
  _fg full-fork skip:full-fork "$MR" absent fork
  _fgc full-fork-no-reads "a fork must stop at the head read: no workflow read, no dispatch" bash -c '! grep -q "workflows" "$1"' _ "$fix/calls"
  _fg full-fetch wait:full "$MR" absent fetch
  _fgc full-fetch-no-call "a fetch job must make no call" bash -c '! [ -s "$1" ]' _ "$fix/calls"
  _fg full-dry "dispatch:full dry-run" "$MR" absent dry
  _fgc full-dry-no-post "a dry run must not dispatch" bash -c '! grep -q "POST" "$1"' _ "$fix/calls"
  _fg full-refused-422 "update:behind(full-workflow-missing)" "$MR" absent refuse422
  _fgc full-refused-422-forgotten "a refused dispatch must not count as a dispatched run" \
    bash -c '[ -z "$1" ]' _ "${LANE_FULL_DISPATCHED[headsha1111]:-}"
  _fg full-refused-404 "update:behind(full-workflow-missing)" "$MR" absent refuse404
  _fg full-refused-403 "wait:full-unread dispatch refused" "$MR" absent refuse403
  _fg full-fork-predates skip:full-fork "$MR" absent fork
  _fg full-quick-pending "wait:pending pending=1" "wait:pending pending=1" absent
  _fgc full-quick-pending-no-call "quick checks not green must make no call" bash -c '! [ -s "$1" ]' _ "$fix/calls"
  _fg full-green "$MR" "$MR" success
  _fgc full-green-no-call "a green full check must make no call" bash -c '! [ -s "$1" ]' _ "$fix/calls"
  _fg full-pending wait:full "$MR" pending
  _fg full-red skip:full-red "$MR" failed
  _fgc full-red-comment "a red full run must be commented once, naming its URL and the head sha's marker" \
    grep -q 'ci-full` failed on headsha1 — https://github.com/owner/repo/runs/99.*<!-- merge-lane:full-red:headsha1111 -->' "$fix/posted"
  printf '%s\n' 'earlier text' '<!-- merge-lane:full-red:headsha1111 -->' >"$fix/comments"
  _fg full-red-again skip:full-red "$MR" failed
  _fgc full-red-comment-once "a red full run already commented on this sha must not be commented again" bash -c '! [ -e "$1" ]' _ "$fix/posted"
  : >"$fix/comments"
  rm -rf "$fix"
}

# <description> <sed-program> <id> — the mutated driver must FAIL case <id>.
full_mutant() {
  local desc="$1" prog="$2" id="$3" tmp out
  tmp=$(mktemp)
  if ! sed "$prog" "$DRIVER" >"$tmp" 2>/dev/null; then
    bad "the mutation program is not valid sed, so it asserts nothing: $desc"
  elif cmp -s "$tmp" "$DRIVER"; then
    bad "mutation changed nothing, so it asserts nothing: $desc"
  else
    out="$(behavioural_full_gate_cases "$tmp" "$DECISION")"
    if printf '%s\n' "$out" | grep -c "^FAIL $id\( \|$\)" >/dev/null; then ok; else bad "mutation not detected by '$id': $desc"; fi
  fi
  rm -f "$tmp"
}

_fg_out="$(behavioural_full_gate_cases "$DRIVER" "$DECISION")"
while IFS= read -r _fg_line; do
  case "$_fg_line" in
    PASS\ *) ok ;;
    FAIL\ *) bad "behavioural full tier: ${_fg_line#FAIL }" ;;
    '') : ;;
    *) bad "behavioural full tier: unparseable result line '$_fg_line'" ;;
  esac
done <<<"$_fg_out"
full_mutant "the full workflow is dispatched without the pr input" \
  's@ -f "inputs\[pr\]=\$num"@@' full-dispatch-call
full_mutant "the full workflow is dispatched on the base, not the head branch" \
  's@dispatches" -f ref="\$ref" -f "inputs@dispatches" -f ref="$LANE_BASE" -f "inputs@' full-dispatch-call
full_mutant "the full workflow is dispatched with the App token" \
  's@elif err="\$(GH_TOKEN="\$LANE_RERUN_TOKEN" @elif err="$(@' full-dispatch-not-app
full_mutant "a dispatched sha is not remembered" \
  '/^      LANE_FULL_DISPATCHED\[\$sha\]=1$/d' full-once
full_mutant "the runs-on-the-head read is skipped" \
  's@^    if \[ "\$same" = yes \]; then$@    run=none; if false; then@' full-queued-run
full_mutant "a fork's head is treated as the repository's own" \
  's@if \[ "\${head\[1\]}" = "\${head\[2\]}" \]; then same=yes; else same=no; fi@same=yes@' full-fork
full_mutant "a fetch job may dispatch" \
  's@^  if \[ "\$LANE_WALK_ROLE" != decide \]; then$@  if false; then@' full-fetch-no-call
full_mutant "a dry run dispatches" \
  's@^      if \[ "\$DRY_RUN" = "true" \]; then$@      if false; then@' full-dry-no-post
full_mutant "a refused dispatch is still remembered as dispatched" \
  '/^        unset "LANE_FULL_DISPATCHED\[\$sha\]"$/d' full-refused-422-forgotten
full_mutant "a refused dispatch is not classified (always a wait)" \
  's@^        LANE_FULL_VERDICT="\$(lane_full_dispatch_refused "\$err")"$@        LANE_FULL_VERDICT="wait:full-unread dispatch refused"@' full-refused-422
full_mutant "a refused dispatch is not classified (always an update)" \
  's@^        LANE_FULL_VERDICT="\$(lane_full_dispatch_refused "\$err")"$@        LANE_FULL_VERDICT="update:behind(full-workflow-missing)"@' full-refused-403
full_mutant "a red full run is never commented" \
  '/^      lane_comment_full_red_once "\$num" "\$sha"$/d' full-red-comment
full_mutant "a red full run is commented on every pass" \
  's@if printf .%s\\n. "\$bodies" | grep -cF -- "\$(full_red_marker "\$sha")" >/dev/null; then return 0; fi@:@' full-red-comment-once

# #1838: `full-min-base`. `lane_full_gate` and its minimum-base arm are run,
# with the shipped decisions, against a stub `gh`: unset makes exactly the calls
# it made before; a head without the commit is updated instead of dispatched or
# batched; one compare per candidate, one proof per run; a minimum base that is
# not on the base branch is an error logged once and then ignored; an unread
# answer is a wait. Prints `PASS <id>` / `FAIL <id> — why`, so `minbase_mutant`
# can require a mutated file to fail a NAMED case.
# shellcheck disable=SC2034,SC2317,SC2329  # fixture variables and stubs are read by the evalled driver.
behavioural_full_min_base_cases() {
  local driver="$1" decision="$2" fix f
  fix="$(mktemp -d)"
  local R="owner/repo" GH_TOKEN=app-token FULL_CHECK=ci-full FULL_WORKFLOW=pr-full.yml BUDGET=1800 LANE_BASE=main
  local LANE_WALK_ROLE=decide DRY_RUN=false LANE_RERUN_TOKEN=run-token LANE_FULL_VERDICT FULL_MIN_BASE FULL_BATCH_MAX=0
  local LANE_FULL_MIN_BASE_ON_BASE='' LANE_FULL_MIN_BASE_VERDICT='' LANE_BATCH_UNREAD=''
  local -A LANE_FULL_DISPATCHED=() LANE_BATCH_MEMBER=()
  local -a LANE_BATCH_NEXT=()
  eval "$(sed -n "/^lane_full_gate() {/,/^}/p; /^lane_full_min_base_gate() {/,/^}/p; /^lane_full_bucket() {/,/^}/p; /^lane_comment_full_red_once() {/,/^}/p; /^full_red_marker() /p" "$driver")"
  eval "$(sed -n "/^lane_full_verdict() {/,/^}/p; /^lane_full_dispatch_refused() {/,/^}/p; /^lane_full_min_base_sha() {/,/^}/p; /^lane_full_min_base_on_base() {/,/^}/p; /^lane_full_min_base_verdict() {/,/^}/p" "$decision")"
  for f in lane_full_gate lane_full_min_base_gate lane_full_bucket lane_full_verdict \
    lane_full_min_base_sha lane_full_min_base_on_base lane_full_min_base_verdict; do
    if ! declare -F "$f" >/dev/null 2>&1; then
      echo "FAIL mb-lifted — $f could not be lifted, so no full-min-base case ran"
      rm -rf "$fix"
      return
    fi
  done
  lane_full_batch_load() { :; } # the batch arm's read: no live batch here
  gh() {
    printf '%s %s\n' "$GH_TOKEN" "$*" >>"$fix/calls"
    case "$*" in
      *'-X POST'*'/dispatches'*) : ;;
      *'/compare/main...'*)
        cat "$fix/onbase"
        return "$(cat "$fix/onbase-rc")"
        ;;
      *'/compare/'*'...headsha'*)
        cat "$fix/head"
        return "$(cat "$fix/head-rc")"
        ;;
      *'/pulls/7 '*) printf 'feat-branch\nowner/repo\nowner/repo\n' ;;
      *'actions/workflows/pr-full.yml/runs?head_sha='*) echo none ;;
      *) echo "min-base stub: unexpected gh call '$*'" >&2; return 1 ;;
    esac
  }
  printf 'absent ci-full\n' >"$fix/states"
  # _mbr <min-base-input> <proof-answer> <proof-rc> <head-answer> <head-rc> — a fresh run.
  _mbr() {
    FULL_MIN_BASE="$(lane_full_min_base_sha "$1")"
    LANE_FULL_MIN_BASE_ON_BASE=''
    LANE_FULL_DISPATCHED=()
    LANE_BATCH_NEXT=()
    FULL_BATCH_MAX=0
    printf '%s\n' "$2" >"$fix/onbase"
    printf '%s' "$3" >"$fix/onbase-rc"
    printf '%s\n' "$4" >"$fix/head"
    printf '%s' "$5" >"$fix/head-rc"
    : >"$fix/calls"
    : >"$fix/out"
  }
  # _mb <id> <want-verdict> [head-sha] — one candidate, in the same run as the last.
  _mb() {
    local id="$1" want="$2" sha="${3:-headsha1111}"
    lane_full_gate 7 "$sha" "merge:ready green=2 total=2" "$fix/states" 10 >>"$fix/out" 2>&1
    if [ "$LANE_FULL_VERDICT" = "$want" ]; then echo "PASS $id"; else
      echo "FAIL $id — verdict '$LANE_FULL_VERDICT', want '$want'; calls: $(tr '\n' ' ' <"$fix/calls") output: $(tr '\n' ' ' <"$fix/out")"
    fi
  }
  _mbc() { # <id> <condition-description> <command...>
    local id="$1" desc="$2"
    shift 2
    if "$@"; then echo "PASS $id"; else echo "FAIL $id — $desc; calls: $(tr '\n' ' ' <"$fix/calls") output: $(tr '\n' ' ' <"$fix/out")"; fi
  }
  _count() { grep -cF -- "$1" "$2" || true; }
  local PROOF='app-token api repos/owner/repo/compare/main...abcdef1?per_page=1 --jq .status'
  local HEADCMP='app-token api repos/owner/repo/compare/abcdef1...headsha1111?per_page=1 --jq .status'

  # Unset: byte for byte the calls #1839 made — the head, the runs, the dispatch.
  _mbr "" behind 0 behind 0
  _mb mb-unset dispatch:full
  printf '%s\n' \
    'app-token api repos/owner/repo/pulls/7 --jq .head.ref, (.head.repo.full_name // ""), .base.repo.full_name' \
    'app-token api repos/owner/repo/actions/workflows/pr-full.yml/runs?head_sha=headsha1111&per_page=1 --jq .workflow_runs[0].status // "none"' \
    'run-token api -X POST repos/owner/repo/actions/workflows/pr-full.yml/dispatches -f ref=feat-branch -f inputs[pr]=7 -f inputs[head-sha]=headsha1111' \
    >"$fix/want-calls"
  _mbc mb-unset-calls "unset must make exactly the calls it made before full-min-base existed" cmp -s "$fix/want-calls" "$fix/calls"

  # The normaliser, as the driver applies it at start-up.
  _mbc mb-sha-upper "a padded upper-case sha must normalise to lower case" [ "$(lane_full_min_base_sha ' ABCDEF1 ')" = abcdef1 ]
  _mbc mb-sha-invalid "a branch name must be invalid, never used as a sha" [ "$(lane_full_min_base_sha main)" = invalid ]
  _mbc mb-sha-short "six hex digits must be invalid" [ "$(lane_full_min_base_sha abcdef)" = invalid ]

  # Contains it: the dispatch goes ahead, after one proof and one compare.
  _mbr ABCDEF1 behind 0 ahead 0
  _mb mb-contains dispatch:full
  _mbc mb-contains-call "the head must be compared as {min-base}...{head}, once" [ "$(_count "$HEADCMP" "$fix/calls")" = 1 ]
  _mbc mb-proof-call "the minimum base must be proven on the base as {base}...{min-base}" [ "$(_count "$PROOF" "$fix/calls")" = 1 ]
  _mbc mb-contains-dispatched "a head that contains it must be dispatched" grep -qF '/dispatches -f ref=feat-branch' "$fix/calls"
  _mbr abcdef1 identical 0 identical 0
  _mb mb-identical dispatch:full

  # Does not contain it: updated, not dispatched, not remembered as dispatched.
  _mbr abcdef1 behind 0 behind 0
  _mb mb-behind "update:behind(full-min-base)"
  _mbc mb-behind-no-dispatch "a head without the minimum base must not be dispatched" bash -c '! grep -q dispatches "$1"' _ "$fix/calls"
  _mbc mb-behind-forgotten "an updated head must not count as dispatched" [ -z "${LANE_FULL_DISPATCHED[headsha1111]:-}" ]
  _mbc mb-behind-said "the update must be explained in the log" grep -qF 'does not contain full-min-base abcdef1' "$fix/out"
  _mb mb-second-candidate "update:behind(full-min-base)" headsha2222
  _mbc mb-validate-once "the proof must be made once a run, not once a candidate" [ "$(_count "$PROOF" "$fix/calls")" = 1 ]
  _mbr abcdef1 behind 0 diverged 0
  _mb mb-diverged "update:behind(full-min-base)"

  # Already dispatched for this sha in this run: no read at all.
  _mbr abcdef1 behind 0 behind 0
  LANE_FULL_DISPATCHED[headsha1111]=1
  _mb mb-dispatched-once "wait:full dispatched=this-run"
  _mbc mb-dispatched-no-compare "a head already dispatched for must cost no compare" bash -c '! grep -q compare "$1"' _ "$fix/calls"

  # Not on the base: an error, once, and then ignored — never a held queue.
  _mbr abcdef1 'gh: Not Found (HTTP 404)' 1 behind 0
  _mb mb-bad-sha dispatch:full
  _mbc mb-bad-sha-error "an unknown sha must be logged as an error naming it" grep -qF '::error::lane: full-min-base abcdef1 is not a commit on main' "$fix/out"
  _mbc mb-bad-sha-no-compare "an ignored minimum base must cost no head compare" bash -c '! grep -qF "compare/abcdef1..." "$1"' _ "$fix/calls"
  _mb mb-bad-sha-second dispatch:full headsha2222
  _mbc mb-bad-sha-once "the error must be logged once a run, with one proof" \
    [ "$(_count '::error::' "$fix/out"):$(_count "$PROOF" "$fix/calls")" = 1:1 ]
  _mbr abcdef1 'gh: No common ancestor (HTTP 422)' 1 behind 0
  _mb mb-422 dispatch:full
  _mbr abcdef1 ahead 0 behind 0
  _mb mb-off-base dispatch:full
  _mbc mb-off-base-error "a commit on another branch must be logged as an error" grep -qF '::error::lane: full-min-base abcdef1' "$fix/out"

  # Unread: a wait, asked again — never a dispatch, never a configuration error.
  _mbr abcdef1 'gh: HTTP 502: Bad Gateway' 1 ahead 0
  _mb mb-unread "wait:full-unread full-min-base unread"
  _mbc mb-unread-no-error "an unread proof must not be called a configuration error" bash -c '! grep -q "::error::" "$1"' _ "$fix/out"
  _mb mb-unread-again "wait:full-unread full-min-base unread" headsha2222
  _mbc mb-unread-asked-again "an unread proof must be asked again on the next candidate" [ "$(_count "$PROOF" "$fix/calls")" = 2 ]
  _mbr abcdef1 behind 0 '' 1
  _mb mb-head-unread "wait:full-unread full-min-base unread"
  _mbc mb-head-unread-no-dispatch "an unread head compare must not dispatch" bash -c '! grep -q dispatches "$1"' _ "$fix/calls"

  # Batched: the same check, before the head joins the next batch.
  _mbr abcdef1 behind 0 behind 0
  FULL_BATCH_MAX=4
  _mb mb-batch-behind "update:behind(full-min-base)"
  _mbc mb-batch-behind-not-queued "a head without the minimum base must not join a batch" [ "${#LANE_BATCH_NEXT[@]}" = 0 ]
  _mbr abcdef1 behind 0 ahead 0
  FULL_BATCH_MAX=4
  _mb mb-batch-contains "wait:full(batch-next)"
  _mbc mb-batch-contains-queued "a head that contains it must join the next batch" [ "${LANE_BATCH_NEXT[*]:-}" = "7:headsha1111:feat-branch" ]
  rm -rf "$fix"
}

# <description> <file> <sed-program> <id> — the mutated file must FAIL case <id>.
minbase_mutant() {
  local desc="$1" file="$2" prog="$3" id="$4" tmp out
  tmp=$(mktemp)
  if ! sed "$prog" "$file" >"$tmp" 2>/dev/null; then
    bad "the mutation program is not valid sed, so it asserts nothing: $desc"
  elif cmp -s "$tmp" "$file"; then
    bad "mutation changed nothing, so it asserts nothing: $desc"
  else
    if [ "$file" = "$DRIVER" ]; then
      out="$(behavioural_full_min_base_cases "$tmp" "$DECISION")"
    else
      out="$(behavioural_full_min_base_cases "$DRIVER" "$tmp")"
    fi
    if printf '%s\n' "$out" | grep -c "^FAIL $id\( \|$\)" >/dev/null; then ok; else bad "mutation not detected by '$id': $desc"; fi
  fi
  rm -f "$tmp"
}

_mb_out="$(behavioural_full_min_base_cases "$DRIVER" "$DECISION")"
while IFS= read -r _mb_line; do
  case "$_mb_line" in
    PASS\ *) ok ;;
    FAIL\ *) bad "behavioural full-min-base: ${_mb_line#FAIL }" ;;
    '') : ;;
    *) bad "behavioural full-min-base: unparseable result line '$_mb_line'" ;;
  esac
done <<<"$_mb_out"
minbase_mutant "the minimum base is never asked" "$DRIVER" \
  's@^  if \[ "\$plan" = dispatch:full \] && \[ -n "\${FULL_MIN_BASE:-}" \]; then$@  if false; then@' mb-behind
minbase_mutant "the minimum base is asked while unset" "$DRIVER" \
  's@^  if \[ "\$plan" = dispatch:full \] && \[ -n "\${FULL_MIN_BASE:-}" \]; then$@  if [ "$plan" = dispatch:full ]; then@' mb-unset-calls
minbase_mutant "the gate's answer is ignored" "$DRIVER" \
  's@^    \[ -z "\$LANE_FULL_MIN_BASE_VERDICT" \] || plan="\$LANE_FULL_MIN_BASE_VERDICT"$@    :@' mb-behind
minbase_mutant "the head is compared the wrong way round" "$DRIVER" \
  's@compare/\$FULL_MIN_BASE\.\.\.\$sha?per_page=1@compare/$sha...$FULL_MIN_BASE?per_page=1@' mb-contains-call
minbase_mutant "the proof compares the wrong way round" "$DRIVER" \
  's@compare/\$LANE_BASE\.\.\.\$FULL_MIN_BASE?per_page=1@compare/$FULL_MIN_BASE...$LANE_BASE?per_page=1@' mb-proof-call
minbase_mutant "the proof is made for every candidate" "$DRIVER" \
  's@^  if \[ -z "\$LANE_FULL_MIN_BASE_ON_BASE" \]; then$@  if true; then@' mb-validate-once
minbase_mutant "an unknown sha is a wait, not a configuration error" "$DRIVER" \
  "s@^        \\*'HTTP 404'\\* | \\*'HTTP 422'\\*) out=missing ;;\$@        *'HTTP 422'*) out=missing ;;@" mb-bad-sha
minbase_mutant "an unread proof is a configuration error" "$DRIVER" \
  "s@^        \\*) out='' ;;\$@        *) out=missing ;;@" mb-unread
minbase_mutant "a configuration error is not logged" "$DRIVER" \
  's@^      echo "::error::lane: full-min-base .*$@      :@' mb-bad-sha-error
minbase_mutant "an update is not explained" "$DRIVER" \
  's@^    echo "lane: #\$num — \${sha:0:8} does not contain full-min-base .*$@    :@' mb-behind-said
minbase_mutant "a head behind the minimum base is treated as unread" "$DECISION" \
  '/^lane_full_min_base_verdict() {$/,/^}$/s@^    behind | diverged) echo@    diverged) echo@' mb-behind
minbase_mutant "a diverged head is treated as unread" "$DECISION" \
  '/^lane_full_min_base_verdict() {$/,/^}$/s@^    behind | diverged) echo@    behind) echo@' mb-diverged
minbase_mutant "a head ahead of the minimum base is not taken as containing it" "$DECISION" \
  "/^lane_full_min_base_verdict() {\$/,/^}\$/s@^    ahead | identical) echo '' ;;\$@    identical) echo '' ;;@" mb-contains
minbase_mutant "an unread head compare is taken as containing it" "$DECISION" \
  "/^lane_full_min_base_verdict() {\$/,/^}\$/s@^    \\*) echo \"wait:full-unread full-min-base unread\" ;;\$@    *) echo '' ;;@" mb-head-unread
minbase_mutant "an ancestor of the base tip is not on the base" "$DECISION" \
  '/^lane_full_min_base_on_base() {$/,/^}$/s@^    identical | behind) echo yes ;;$@    identical) echo yes ;;@' mb-behind
minbase_mutant "an unknown sha is not a configuration error" "$DECISION" \
  '/^lane_full_min_base_on_base() {$/,/^}$/s@^    ahead | diverged | missing) echo no ;;$@    ahead | diverged) echo no ;;@' mb-bad-sha
minbase_mutant "a commit on another branch is taken as on the base" "$DECISION" \
  '/^lane_full_min_base_on_base() {$/,/^}$/s@^    ahead | diverged | missing) echo no ;;$@    ahead | diverged) echo yes ;; missing) echo no ;;@' mb-off-base
minbase_mutant "an unread proof is taken as on the base" "$DECISION" \
  "/^lane_full_min_base_on_base() {\$/,/^}\$/s@^    \\*) echo '' ;;\$@    *) echo yes ;;@" mb-unread
minbase_mutant "the sha is not lower-cased" "$DECISION" \
  '/^lane_full_min_base_sha() {$/,/^}$/{/^  v="\${v,,}"$/d;}' mb-sha-upper
minbase_mutant "a branch name is taken as a sha" "$DECISION" \
  '/^lane_full_min_base_sha() {$/,/^}$/s@^    echo invalid$@    echo "$v"@' mb-sha-invalid
minbase_mutant "a too-short sha is accepted" "$DECISION" \
  '/^lane_full_min_base_sha() {$/,/^}$/s@{7,40}@{1,40}@' mb-sha-short
minbase_mutant "a batched head skips the minimum base" "$DRIVER" \
  's@^  if \[ "\$plan" = dispatch:full \] && \[ -n "\${FULL_MIN_BASE:-}" \]; then$@  if [ "$plan" = dispatch:full ] \&\& [ -n "${FULL_MIN_BASE:-}" ] \&\& [ "${FULL_BATCH_MAX:-0}" -eq 0 ]; then@' mb-batch-behind-not-queued

# #1840: the full tier, batched. `lane_full_batch_step` and the gate's batch
# arm are run, with the shipped decisions, against a stub `gh` and a stub
# `lane_take_action`: the exact branch, merges and dispatch JSON, the vouch
# check-run (name, head_sha, conclusion, token), the refusal to vouch on a moved
# base or head, the split, the depth cap and the per-PR fallback. Prints
# `PASS <id>` / `FAIL <id> — why`, so `batch_mutant` can require a mutated file
# to fail a NAMED case.
# shellcheck disable=SC2034,SC2317,SC2329  # fixture variables and stubs are read by the evalled driver.
behavioural_full_batch_cases() {
  local driver="$1" decision="$2" fix
  fix="$(mktemp -d)"
  local R="owner/repo" GH_TOKEN=app-token FULL_CHECK=ci-full FULL_WORKFLOW=pr-full.yml BUDGET=1800 LANE_BASE=main
  local GITHUB_RUN_ID=55 LANE_PASS_NO=1 LANE_PASS_BASE LANE_WALK_ROLE=decide DRY_RUN=false LANE_RERUN_TOKEN=run-token
  local FULL_BATCH_MAX=4 FULL_BATCH_DISPATCH_GRACE=600 FULL_BATCH_DELETE_MAX=10 LANE_FULL_VERDICT
  local FULL_BATCH_APP_LOGIN='the-merge-app[bot]' FULL_BATCH_DISPATCH_ACTOR='github-actions[bot]' LIVE_ACTOR LIVE_AUTHOR
  local -A LANE_FULL_DISPATCHED=() LANE_BATCH_MEMBER=()
  local LANE_BATCH_LOADED_PASS='' LANE_BATCH_UNREAD='' LANE_BATCH_SEQ=0 LANE_BATCH_MERGED=0
  local -a LANE_BATCHES=() LANE_BATCH_NEXT=() LANE_BATCH_DELETE=()
  eval "$(sed -n "/^lane_full_batch_load() {/,/^}/p; /^lane_full_dispatch_one() {/,/^}/p; /^lane_full_batch_build() {/,/^}/p; /^lane_full_batch_check() {/,/^}/p; /^lane_full_batch_step() {/,/^}/p; /^lane_full_gate() {/,/^}/p; /^lane_full_bucket() {/,/^}/p; /^lane_comment_full_red_once() {/,/^}/p; /^full_red_marker() /p" "$driver")"
  eval "$(sed -n "/^lane_full_verdict() {/,/^}/p; /^lane_full_dispatch_refused() {/,/^}/p; /^lane_batch_manifest_line() {/,/^}/p; /^lane_batch_manifest() {/,/^}/p; /^lane_batch_select() {/,/^}/p; /^lane_batch_split() {/,/^}/p; /^lane_batch_chain() {/,/^}/p; /^lane_batch_verdict() {/,/^}/p; /^lane_batch_branch_name() {/,/^}/p; /^lane_batch_provenance() {/,/^}/p; /^LANE_FULL_BATCH_SPLIT_DEPTH=/p" "$decision")"
  local f
  for f in lane_full_batch_load lane_full_dispatch_one lane_full_batch_build lane_full_batch_check lane_full_batch_step \
    lane_full_gate lane_batch_manifest lane_batch_select lane_batch_split lane_batch_chain lane_batch_verdict lane_batch_branch_name lane_batch_provenance; do
    if ! declare -F "$f" >/dev/null 2>&1; then
      echo "FAIL batch-lifted — $f could not be lifted, so no batch case ran"
      rm -rf "$fix"
      return
    fi
  done
  local B0 SA SB SC E7 E9 FX
  B0=$(printf '0%.0s' {1..40}) SA=$(printf 'a%.0s' {1..40}) SB=$(printf 'b%.0s' {1..40}) SC=$(printf 'c%.0s' {1..40})
  E7=$(printf '7%.0s' {1..40}) E9=$(printf '9%.0s' {1..40}) FX=$(printf 'f%.0s' {1..40})
  gh() {
    printf '%s %s\n' "$GH_TOKEN" "$*" >>"$fix/calls"
    local a="$*" n s
    case "$a" in
      *'git/matching-refs/heads/lane/batch-'*) cat "$fix/refs" ;;
      *'pr-full.yml/runs?event=workflow_dispatch'*) cat "$fix/runs" ;;
      *'pr-full.yml/runs?head_sha='*) echo none ;;
      *'-X POST repos/owner/repo/git/refs'*) : ;;
      *'-X POST repos/owner/repo/merges'*)
        s="${a#* head=}" s="${s%% *}"
        if [ -f "$fix/conflict-$s" ]; then echo "gh: Merge conflict (HTTP 409)"; return 1; fi
        cat "$fix/msha-$s"
        ;;
      *'/dispatches'*) [ ! -f "$fix/refuse" ] || { cat "$fix/refuse"; return 1; } ;;
      *'-X POST repos/owner/repo/check-runs'*) [ ! -f "$fix/checks-refused" ] || { echo "gh: Resource not accessible by integration (HTTP 403)"; return 1; } ;;
      *'-X DELETE'*) : ;;
      *'-X PATCH repos/owner/repo/git/refs'*) : ;;
      *'repos/owner/repo/contents/.github/workflows/pr-full.yml?ref='*)
        s="${a#*?ref=}" s="${s%% *}"
        if [ -f "$fix/wf-$s" ]; then cat "$fix/wf-$s"; else echo wfblob; fi
        ;;
      *'repos/owner/repo/compare/'*) cat "$fix/behind" ;;
      *'/issues/'*'/comments?per_page'*) : ;;
      *'/issues/'*'/comments'*) printf '%s\n' "$a" | tr '\n' ' ' >>"$fix/posted" ;;
      *'/check-runs?check_name='*) echo "https://github.com/owner/repo/runs/99" ;;
      *'repos/owner/repo/pulls/'*)
        n="${a#*pulls/}" n="${n%% *}"
        case "$a" in
          *'merge_commit_sha // ""'*) sed -n 3p "$fix/pull-$n" ;;
          *'.head.ref, (.head.repo'*) printf 'feat-%s\nowner/repo\nowner/repo\n' "$n" ;;
          *) cat "$fix/pull-$n" ;;
        esac
        ;;
      *'repos/owner/repo/commits/'*)
        s="${a#*commits/}" s="${s%% *}"
        case "$a" in
          *'.parents[0].sha'*) cat "$fix/parent-$s" ;;
          *) cat "$fix/commit-$s" ;;
        esac
        ;;
      *) echo "batch stub: unexpected gh call '$a'" >&2; return 1 ;;
    esac
  }
  lane_read_base_tip() { cat "$fix/tip"; }
  # A merge: the pull request closes as merged onto the current tip, and the
  # tip becomes its merge commit — or a stranger's commit after it (`foreign`).
  lane_take_action() {
    echo "merge $1 $2 $3" >>"$fix/calls"
    local m
    m="$(cat "$fix/mcs-$1")"
    cat "$fix/tip" >"$fix/parent-$m"
    printf 'closed\ntrue\n%s\n%s\nfeat-%s\n' "$m" "$2" "$1" >"$fix/pull-$1"
    if [ -f "$fix/foreign-after-$1" ]; then echo "$FX" >"$fix/tip"; else echo "$m" >"$fix/tip"; fi
  }
  # _reset: no live batch, base at B0, #7 on SA and #9 on SB open.
  _reset() {
    rm -rf "${fix:?}"/* && : >"$fix/calls" && : >"$fix/refs" && : >"$fix/runs"
    echo 0 >"$fix/behind"
    echo "$B0" >"$fix/tip"
    printf 'open\nfalse\n-\n%s\nfeat-7\n' "$SA" >"$fix/pull-7"
    printf 'open\nfalse\n-\n%s\nfeat-9\n' "$SB" >"$fix/pull-9"
    echo "$E7" >"$fix/msha-$SA"
    echo "$E9" >"$fix/msha-$SB"
    echo "$E7" >"$fix/mcs-7"
    echo "$E9" >"$fix/mcs-9"
    LANE_PASS_BASE="$B0" LANE_BATCH_LOADED_PASS='' LANE_BATCH_SEQ=0 DRY_RUN=false
    LANE_FULL_DISPATCHED=() LANE_BATCH_NEXT=()
    LIVE_ACTOR='' LIVE_AUTHOR=''
  }
  # _live <branch> <status> <conclusion> <attempt> <members> [date] — a batch
  # branch whose tip carries the manifest, and its run.
  _live() {
    local br="$1" st="$2" co="$3" at="$4" mem="$5" dt="${6:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}" tipsha
    tipsha=$(printf 'e%.0s' {1..40})
    printf '%s %s\n' "$br" "$tipsha" >>"$fix/refs"
    [ "$st" = none ] || printf '%s %s %s %s https://github.com/owner/repo/actions/runs/42 %s\n' "$br" "$tipsha" "$st" "$co" "${LIVE_ACTOR:-github-actions[bot]}" >>"$fix/runs"
    printf '%s\n%s\nmerge-lane batch: #9\n\n%s\n' "$dt" "${LIVE_AUTHOR:-the-merge-app[bot]}" "$(lane_batch_manifest_line "$B0" "$at" 1-1 "$mem")" >"$fix/commit-$tipsha"
  }
  _has() { grep -qxF -- "$1" "$fix/calls"; }
  _lacks() { ! grep -qF -- "$1" "$fix/calls"; }
  _c() { # <id> <description> <command...>
    local id="$1" desc="$2"
    shift 2
    if "$@"; then echo "PASS $id"; else echo "FAIL $id — $desc; calls: $(tr '\n' '|' <"$fix/calls")"; fi
  }
  local TIP
  TIP=$(printf 'e%.0s' {1..40})

  # --- a new batch from two ready heads
  _reset
  LANE_BATCH_NEXT=("9:$SB:feat-9" "7:$SA:feat-7")
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-branch "the batch branch must be created on the pass's base tip, by the App" \
    _has "app-token api -X POST repos/owner/repo/git/refs -f ref=refs/heads/lane/batch-55-1-1 -f sha=$B0 --silent"
  _c batch-merge-order "the oldest head must be merged first" bash -c 'grep -n "repos/owner/repo/merges" "$1" | head -1 | grep -c "head=$2" >/dev/null' _ "$fix/calls" "$SA"
  _c batch-dispatch "the batch dispatch must carry pr=batch, the tip, the members in order and the base, with the run's token" \
    _has "run-token api -X POST repos/owner/repo/actions/workflows/pr-full.yml/dispatches -f ref=lane/batch-55-1-1 -f inputs[pr]=batch -f inputs[head-sha]=$E9 -f inputs[members]=7:$SA,9:$SB -f inputs[base-sha]=$B0"
  _c batch-no-alone "a batched head must not also be dispatched alone" _lacks "inputs[pr]=7"
  _c batch-remembered "a batched head must count as dispatched this run" test -n "${LANE_FULL_DISPATCHED[$SA]:-}"
  _c batch-manifest "every merge commit must carry the manifest" grep -qF "merge-lane-batch: base=$B0 attempt=1 root=55-1 members=7:$SA,9:$SB" "$fix/calls"

  # --- a conflicting head is left out and runs alone
  _reset
  : >"$fix/conflict-$SB"
  LANE_BATCH_NEXT=("7:$SA:feat-7" "9:$SB:feat-9")
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-conflict-out "a conflicting head must be left out of the batch" _has "run-token api -X POST repos/owner/repo/actions/workflows/pr-full.yml/dispatches -f ref=lane/batch-55-1-1 -f inputs[pr]=batch -f inputs[head-sha]=$E7 -f inputs[members]=7:$SA -f inputs[base-sha]=$B0"
  _c batch-conflict-alone "a conflicting head must run its full run alone" _has "run-token api -X POST repos/owner/repo/actions/workflows/pr-full.yml/dispatches -f ref=feat-9 -f inputs[pr]=9 -f inputs[head-sha]=$SB"

  # --- one ready head is not a batch
  _reset
  LANE_BATCH_NEXT=("9:$SB:feat-9")
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-one-alone "one ready head must run alone, with no branch" bash -c '! grep -q git/refs "$1" && grep -q "inputs\[pr\]=9" "$1"' _ "$fix/calls"

  # --- in flight: nothing written
  _reset
  _live lane/batch-1-1-1 in_progress - 1 "7:$SA,9:$SB"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-wait "a running batch must cause no write" bash -c '! grep -qE "POST|DELETE|^merge" "$1"' _ "$fix/calls"
  _c batch-member-map "a member of a live batch must be known on its head" test "${LANE_BATCH_MEMBER[9]:-}" = "$SB lane/batch-1-1-1"

  # --- green: vouch and merge in order
  _reset
  _live lane/batch-1-1-1 completed success 1 "7:$SA,9:$SB"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-vouch-check "the vouch must be a completed, successful full-check on the MEMBER's head, as the App, linking the batch run" \
    grep -qE "^app-token api -X POST repos/owner/repo/check-runs -f name=ci-full -f head_sha=$SA -f status=completed -f conclusion=success -f details_url=https://github.com/owner/repo/actions/runs/42 .*vouched by batch eeeeeeeeeeee, run https://github.com/owner/repo/actions/runs/42" "$fix/calls"
  _c batch-vouch-then-merge "each member must be vouched, then merged, in batch order" \
    bash -c 'grep -nE "check-runs -f name=ci-full -f head_sha=|^merge " "$1" | cut -d: -f2- | tr "\n" "|" | grep -c "^app-token api -X POST repos/owner/repo/check-runs -f name=ci-full -f head_sha=$2.*|merge 7 $2.*|app-token api -X POST repos/owner/repo/check-runs -f name=ci-full -f head_sha=$3.*|merge 9 $3" >/dev/null' _ "$fix/calls" "$SA" "$SB"
  _c batch-vouch-delete "a fully merged batch's branch must be deleted" _has "app-token api -X DELETE repos/owner/repo/git/refs/heads/lane/batch-1-1-1 --silent"
  _c batch-vouch-counted "the members merged must count as actions" test "$LANE_BATCH_MERGED" = 2

  # --- green, but the base moved
  _reset
  _live lane/batch-1-1-1 completed success 1 "7:$SA,9:$SB"
  echo "$SC" >"$fix/tip"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-base-moved "a green batch on a moved base must vouch and merge nothing" bash -c '! grep -qE "check-runs|^merge" "$1" && grep -q "DELETE repos/owner/repo/git/refs/heads/lane/batch-1-1-1" "$1"' _ "$fix/calls"

  # --- green, but a head moved
  _reset
  _live lane/batch-1-1-1 completed success 1 "7:$SA,9:$SB"
  printf 'open\nfalse\n-\n%s\nfeat-9\n' "$SC" >"$fix/pull-9"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-head-moved "a green batch whose member moved must vouch and merge nothing" bash -c '! grep -qE "check-runs|^merge" "$1"' _ "$fix/calls"

  # --- green, but the tested tip does not contain a member's head
  _reset
  _live lane/batch-1-1-1 completed success 1 "7:$SA,9:$SB"
  echo 3 >"$fix/behind"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-not-contained "a member the tested tip does not contain must not be vouched" bash -c '! grep -qE "check-runs|^merge" "$1"' _ "$fix/calls"

  # --- green, and someone pushes between our two merges
  _reset
  _live lane/batch-1-1-1 completed success 1 "7:$SA,9:$SB"
  : >"$fix/foreign-after-7"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-moved-mid "after a foreign push the rest of the batch must not be vouched" bash -c 'grep -q "^merge 7" "$1" && ! grep -q "head_sha=$2" "$1" && ! grep -q "^merge 9" "$1"' _ "$fix/calls" "$SB"

  # --- green, max-actions allows one
  _reset
  _live lane/batch-1-1-1 completed success 1 "7:$SA,9:$SB"
  lane_full_batch_step 1 >"$fix/out" 2>&1
  _c batch-max-actions "max-actions must bound the batch's merges, and keep its branch for the rest" \
    bash -c 'grep -q "^merge 7" "$1" && ! grep -q "^merge 9" "$1" && ! grep -q "DELETE" "$1"' _ "$fix/calls"
  # ... and the next run finishes it: #7 merged onto the base, the tip is its merge.
  LANE_BATCH_LOADED_PASS='' LANE_PASS_NO=2
  : >"$fix/calls"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-resume "a batch whose own first member landed must merge the rest" bash -c '! grep -q "^merge 7" "$1" && grep -q "^merge 9" "$1"' _ "$fix/calls"
  LANE_PASS_NO=1

  # --- the App cannot post checks: nothing merges
  _reset
  _live lane/batch-1-1-1 completed success 1 "7:$SA,9:$SB"
  : >"$fix/checks-refused"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-check-refused "a refused vouch must not be followed by a merge" bash -c '! grep -q "^merge" "$1"' _ "$fix/calls"

  # --- red, two members: split
  _reset
  _live lane/batch-1-1-1 completed failure 1 "7:$SA,9:$SB"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-split-first "a red batch must rebuild its first half at attempt+1 on the current tip" \
    _has "run-token api -X POST repos/owner/repo/actions/workflows/pr-full.yml/dispatches -f ref=lane/batch-55-2-1 -f inputs[pr]=batch -f inputs[head-sha]=$E7 -f inputs[members]=7:$SA -f inputs[base-sha]=$B0"
  _c batch-split-second "a red batch must rebuild its second half" \
    _has "run-token api -X POST repos/owner/repo/actions/workflows/pr-full.yml/dispatches -f ref=lane/batch-55-2-2 -f inputs[pr]=batch -f inputs[head-sha]=$E9 -f inputs[members]=9:$SB -f inputs[base-sha]=$B0"
  _c batch-split-root "a split must keep the original batch's root" grep -qF "attempt=2 root=1-1 members=9:$SB" "$fix/calls"
  _c batch-split-delete "the red batch's branch must be deleted" _has "app-token api -X DELETE repos/owner/repo/git/refs/heads/lane/batch-1-1-1 --silent"

  # --- red, one member: skip:full-red on that head
  _reset
  _live lane/batch-1-2-1 completed failure 2 "9:$SB"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-red-one "a red one-member batch must post a FAILED full-check on that head" \
    grep -qE "^app-token api -X POST repos/owner/repo/check-runs -f name=ci-full -f head_sha=$SB -f status=completed -f conclusion=failure " "$fix/calls"
  _c batch-red-comment "a red one-member batch must comment once with the marker" grep -qF "<!-- merge-lane:full-red:$SB -->" "$fix/posted"

  # --- red at the depth cap: each member alone
  _reset
  _live lane/batch-1-3-1 completed failure 3 "7:$SA,9:$SB"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-cap "a red batch at the split depth must not split again" _lacks "git/refs -f ref=refs/heads/lane/batch-55-4"
  _c batch-cap-alone "a red batch at the split depth must run each member alone" \
    bash -c 'grep -q "ref=feat-7 -f inputs\[pr\]=7 -f inputs\[head-sha\]=$2" "$1" && grep -q "ref=feat-9 -f inputs\[pr\]=9 -f inputs\[head-sha\]=$3" "$1"' _ "$fix/calls" "$SA" "$SB"

  # --- an orphaned branch (no run past the grace) and a dry run
  _reset
  _live lane/batch-1-1-1 none - 1 "7:$SA,9:$SB" 2020-01-01T00:00:00Z
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-orphan "a batch branch with no run past the grace must be deleted" _has "app-token api -X DELETE repos/owner/repo/git/refs/heads/lane/batch-1-1-1 --silent"
  _reset
  _live lane/batch-1-1-1 completed success 1 "7:$SA,9:$SB"
  _live lane/batch-1-1-2 none - 1 "7:$SA,9:$SB" 2020-01-01T00:00:00Z
  LANE_BATCH_NEXT=("11:$SC:feat-11" "12:$SC:feat-12")
  DRY_RUN=true
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-dry "a dry run must write nothing" bash -c '! grep -qE "POST|DELETE|^merge" "$1"' _ "$fix/calls"

  # --- provenance (security review F1/F5/F6): only the lane's own batch counts
  _reset
  LIVE_AUTHOR='someone[bot]'
  _live lane/batch-1-1-1 completed success 1 "7:$SA,9:$SB"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-forged-author "a green batch whose tip the merge App did not write must vouch and merge nothing" \
    bash -c '! grep -qE "check-runs|^merge" "$1"' _ "$fix/calls"
  _reset
  LIVE_ACTOR='some-human'
  _live lane/batch-1-1-1 completed success 1 "7:$SA,9:$SB"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-forged-actor "a green run the lane did not dispatch must vouch and merge nothing" \
    bash -c '! grep -qE "check-runs|^merge" "$1"' _ "$fix/calls"
  _reset
  LIVE_AUTHOR='someone[bot]'
  _live lane/batch-1-2-1 completed failure 2 "9:$SB"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-forged-red "a forged one-member red must not post a failing full-check" bash -c '! grep -q "check-runs" "$1"' _ "$fix/calls"
  _reset
  _live lane/batch-1-1-1 completed success 1 "7:$SA,9:$SB"
  echo otherblob >"$fix/wf-$TIP"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-wf-changed "a batch whose full workflow differs from the base's must vouch and merge nothing" \
    bash -c '! grep -qE "check-runs|^merge" "$1"' _ "$fix/calls"
  _reset
  echo otherblob >"$fix/wf-$E9"
  LANE_BATCH_NEXT=("7:$SA:feat-7" "9:$SB:feat-9")
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-wf-member-reset "a head that changes the full workflow must be taken back out of the batch" \
    _has "app-token api -X PATCH repos/owner/repo/git/refs/heads/lane/batch-55-1-1 -f sha=$E7 -F force=true --silent"
  _c batch-wf-member-alone "a head that changes the full workflow must run alone, and the batch without it" \
    bash -c 'grep -q "ref=feat-9 -f inputs\[pr\]=9 " "$1" && grep -q "inputs\[members\]=7:$2 " "$1"' _ "$fix/calls" "$SA"
  _reset
  printf 'lane/batch-evil %s\n' "$TIP" >"$fix/refs"
  lane_full_batch_step 4 >"$fix/out" 2>&1
  _c batch-bad-name "a branch under the prefix the lane never names must not be read or deleted" \
    bash -c '! grep -qE "DELETE|commits/" "$1"' _ "$fix/calls"

  # --- the gate: a member waits on its batch, a ready head joins the next
  _reset
  _live lane/batch-1-1-1 in_progress - 1 "7:$SA"
  printf 'absent ci-full\n' >"$fix/states"
  lane_full_gate 7 "$SA" "merge:ready green=2 total=2" "$fix/states" 10 >"$fix/out" 2>&1
  _c batch-gate-member "a head its live batch holds must wait on it" test "$LANE_FULL_VERDICT" = "wait:full(batch) lane/batch-1-1-1"
  lane_full_gate 9 "$SB" "merge:ready green=2 total=2" "$fix/states" 10 >"$fix/out" 2>&1
  _c batch-gate-next "a ready head no batch holds must join the next one, not be dispatched" \
    bash -c '[ "$2" = "wait:full(batch-next)" ] && [ "$3" = "9:$4:feat-9" ] && ! grep -q dispatches "$1"' _ "$fix/calls" "$LANE_FULL_VERDICT" "${LANE_BATCH_NEXT[0]:-}" "$SB"
  FULL_BATCH_MAX=0
  LANE_BATCH_NEXT=()
  lane_full_gate 9 "$SB" "merge:ready green=2 total=2" "$fix/states" 10 >"$fix/out" 2>&1
  _c batch-off "full-batch-max 0 must dispatch per PR, as before" \
    bash -c '[ "$2" = dispatch:full ] && grep -q "dispatches -f ref=feat-9 -f inputs\[pr\]=9 " "$1"' _ "$fix/calls" "$LANE_FULL_VERDICT"
  FULL_BATCH_MAX=4
  rm -rf "$fix"
}

# <description> <file> <sed-program> <id> — the mutated file must FAIL case <id>.
batch_mutant() {
  local desc="$1" file="$2" prog="$3" id="$4" tmp out
  tmp=$(mktemp)
  if ! sed "$prog" "$file" >"$tmp" 2>/dev/null; then
    bad "the mutation program is not valid sed, so it asserts nothing: $desc"
  elif cmp -s "$tmp" "$file"; then
    bad "mutation changed nothing, so it asserts nothing: $desc"
  else
    if [ "$file" = "$DRIVER" ]; then
      out="$(behavioural_full_batch_cases "$tmp" "$DECISION")"
    else
      out="$(behavioural_full_batch_cases "$DRIVER" "$tmp")"
    fi
    if printf '%s\n' "$out" | grep -c "^FAIL $id\( \|$\)" >/dev/null; then ok; else bad "mutation not detected by '$id': $desc"; fi
  fi
  rm -f "$tmp"
}

_fb_out="$(behavioural_full_batch_cases "$DRIVER" "$DECISION")"
while IFS= read -r _fb_line; do
  case "$_fb_line" in
    PASS\ *) ok ;;
    FAIL\ *) bad "behavioural full batch: ${_fb_line#FAIL }" ;;
    '') : ;;
    *) bad "behavioural full batch: unparseable result line '$_fb_line'" ;;
  esac
done <<<"$_fb_out"
batch_mutant "the batch is built on the wrong base" "$DRIVER" \
  's@-f ref="refs/heads/\$branch" -f sha="\$base"@-f ref="refs/heads/$branch" -f sha="$LANE_BASE"@' batch-branch
batch_mutant "candidates are taken newest first" "$DECISION" \
  's@sort -t: -k1,1n@sort -t: -k1,1nr@' batch-merge-order
batch_mutant "the batch dispatch drops the members input" "$DRIVER" \
  's@ -f "inputs\[members\]=\$members"@@' batch-dispatch
batch_mutant "the batch dispatch uses the App token" "$DRIVER" \
  's@if err="\$(GH_TOKEN="\$LANE_RERUN_TOKEN" LANE_SNAP=.. LANE_REPLAY=.. gh api -X POST "repos/\$R/actions/workflows/\$FULL_WORKFLOW/dispatches" -f ref="\$branch"@if err="$(gh api -X POST "repos/$R/actions/workflows/$FULL_WORKFLOW/dispatches" -f ref="$branch"@' batch-dispatch
batch_mutant "a conflicting head is dropped instead of run alone" "$DRIVER" \
  's|^  for c in "\${alone\[@\]}"; do .*; done$|  :|' batch-conflict-alone
batch_mutant "a lone ready head waits forever for a partner" "$DRIVER" \
  '/^      lane_full_dispatch_one "\$pr" "\$head" "\$ref"$/d' batch-one-alone
batch_mutant "a running batch is treated as finished" "$DECISION" \
  's@^      echo wait$@      echo "rebuild:x"@' batch-wait
batch_mutant "the vouch is posted with conclusion neutral" "$DRIVER" \
  's@lane_full_batch_check "\$pr" "\$head" success @lane_full_batch_check "$pr" "$head" neutral @' batch-vouch-check
batch_mutant "the vouch is posted with the run's token" "$DRIVER" \
  's@  if err="\$(gh api -X POST "repos/\$R/check-runs"@  if err="$(GH_TOKEN="$LANE_RERUN_TOKEN" gh api -X POST "repos/$R/check-runs"@' batch-vouch-check
batch_mutant "a green batch is vouched on a moved base" "$DECISION" \
  's@^          echo "rebuild:\${chain#moved:}"$@          chain=ok:0@' batch-base-moved
batch_mutant "a green batch is vouched after a head moved" "$DECISION" \
  's@^      if \[ "\$heads" != ok \]; then$@      if false; then@' batch-head-moved
batch_mutant "a member the tested tip does not contain is vouched" "$DRIVER" \
  's@--jq .\.behind_by. 2>/dev/null)" != 0 \]; then$@--jq ".behind_by" 2>/dev/null)" = never ]; then@' batch-not-contained
batch_mutant "the tip is not re-read between batch merges" "$DRIVER" \
  's@|| \[ "\$(lane_read_base_tip)" != "\$msha" \]; then$@; then@' batch-moved-mid
batch_mutant "max-actions does not bound the batch" "$DRIVER" \
  's@^          if \[ "\$LANE_BATCH_MERGED" -ge "\$allowed" \]; then$@          if false; then@' batch-max-actions
batch_mutant "the chain ignores the batch's own landed merges" "$DECISION" \
  's@^      expect="\$msha"$@      :@' batch-resume
batch_mutant "a refused vouch still merges" "$DRIVER" \
  's@ "\$url" || break$@ "$url" || true@' batch-check-refused
batch_mutant "a red batch is not split" "$DECISION" \
  's@^        echo split$@        echo alone@' batch-split-first
batch_mutant "a split builds on the red batch's old base" "$DRIVER" \
  's@lane_full_batch_build "\$((attempt + 1))" "\$root" "\$LANE_PASS_BASE"@lane_full_batch_build "$((attempt + 1))" "$root" "$SC"@' batch-split-first
batch_mutant "a split loses the root" "$DRIVER" \
  's@lane_full_batch_build "\$((attempt + 1))" "\$root"@lane_full_batch_build "$((attempt + 1))" ""@' batch-split-root
batch_mutant "a red one-member batch posts no failure" "$DRIVER" \
  's@lane_full_batch_check "\$pr" "\$head" failure @true "$pr" "$head" failure @' batch-red-one
batch_mutant "the split depth is unbounded" "$DECISION" \
  's@^LANE_FULL_BATCH_SPLIT_DEPTH=3$@LANE_FULL_BATCH_SPLIT_DEPTH=99@' batch-cap
batch_mutant "a capped batch's members are dropped" "$DRIVER" \
  's@\[ "\${HEAD_NOW\[\$pr\]:-}" != "\$head" \] || lane_full_dispatch_one@false \&\& lane_full_dispatch_one@' batch-cap-alone
batch_mutant "an orphaned branch is kept forever" "$DRIVER" \
  's@\[ "\$age" -le "\$FULL_BATCH_DISPATCH_GRACE" \] || status=none-stale@:@' batch-orphan
batch_mutant "a dry run deletes branches" "$DRIVER" \
  's@if \[ "\$DRY_RUN" = "true" \]; then echo "lane: dry-run — would delete \$branch"; continue; fi@:@' batch-dry
batch_mutant "a batch member is dispatched alone again" "$DRIVER" \
  's@elif \[ "\${LANE_BATCH_MEMBER\[\$num\]:-}" != "" \]@elif false@' batch-gate-member
batch_mutant "the tip's author is not checked" "$DECISION" \
  's@  if \[ -z "\$app" \] || \[ "\$author" != "\$app" \]; then$@  if false; then@' batch-forged-author
batch_mutant "the run's actor is not checked" "$DECISION" \
  's@      if \[ -z "\$want" \] || \[ "\$actor" != "\$want" \]; then$@      if false; then@' batch-forged-actor
batch_mutant "an untrusted batch is believed" "$DRIVER" \
  's@^    if \[ "\$prov" != ok \]; then$@    if false; then@' batch-forged-red
batch_mutant "the full workflow blob is not compared" "$DECISION" \
  's@|| \[ "\$wf_tip" != "\$wf_base" \]; then$@; then@' batch-wf-changed
batch_mutant "a member changing the full workflow stays in the batch" "$DRIVER" \
  's@^      if \[ -z "\$wf_base" \] || \[ "\$wf_now" != "\$wf_base" \]; then$@      if false; then@' batch-wf-member-alone
batch_mutant "a member taken out is not reset off the branch" "$DRIVER" \
  's@if ! gh api -X PATCH "repos/\$R/git/refs/heads/\$branch" -f sha="\$tip" -F force=true --silent 2>/dev/null; then@if false; then@' batch-wf-member-reset
batch_mutant "any name under the prefix is read as a batch" "$DECISION" \
  's@^  \[\[ "\${1:-}" =~ \^lane/batch-\[0-9\]+-\[0-9\]+-\[0-9\]+\$ \]\]$@  true@' batch-bad-name
batch_mutant "the gate dispatches per PR with batching on" "$DRIVER" \
  's@^  if \[ "\$plan" = dispatch:full \] && \[ "\${FULL_BATCH_MAX:-0}" -gt 0 \]; then$@  if false; then@' batch-gate-next

_bd_out="$(behavioural_base_dispatch_cases)"
while IFS= read -r _bd_line; do
  case "$_bd_line" in
    PASS\ *) ok ;;
    FAIL\ *) bad "behavioural base dispatch: ${_bd_line#FAIL }" ;;
    '') : ;;
    *) bad "behavioural base dispatch: unparseable result line '$_bd_line'" ;;
  esac
done <<<"$_bd_out"

_rr_out="$(behavioural_base_rerun_cases)"
while IFS= read -r _rr_line; do
  case "$_rr_line" in
    PASS\ *) ok ;;
    FAIL\ *) bad "behavioural base re-run: ${_rr_line#FAIL }" ;;
    '') : ;;
    *) bad "behavioural base re-run: unparseable result line '$_rr_line'" ;;
  esac
done <<<"$_rr_out"

_br_out="$(behavioural_base_read_cases)"
while IFS= read -r _br_line; do
  case "$_br_line" in
    PASS\ *) ok ;;
    FAIL\ *) bad "behavioural base read: ${_br_line#FAIL }" ;;
    '') : ;;
    *) bad "behavioural base read: unparseable result line '$_br_line'" ;;
  esac
done <<<"$_br_out"

# ---------------------------------------------------------------------------
# BEHAVIOURAL CASES: THE NUMBERED-FILE COLLISION HOLD (`numbered-paths`).
#
# `lane_take_action` and the hold's functions, lifted from <driver> and
# <decision> and run against a stub `gh`: the base tree, the pull request's
# file list and its comments are fixtures, and the merge PUT is recorded. Each
# line is `PASS <id>` or `FAIL <id> — why`; the ids are what `numbered_mutant`
# expects to go red, so every assertion here is shown to be able to fail.
# ---------------------------------------------------------------------------
numbered_cases() { # <driver> <decision>
  local drv="$1" dec="$2" fix fn
  fix="$(mktemp -d)"
  # shellcheck disable=SC2034  # read by the evalled driver functions.
  local R="owner/repo" LANE_MERGED_THIS_RUN=0 LANE_BASE=main REQUIRE_LABEL='' LANE_PASS_BASE=b1 LANE_TMP="$fix/tmp" LANE_NUMBERED_PENDING=''
  # shellcheck disable=SC2034
  declare -A LANE_LABEL_WAIVED=() LANE_NUMBERED_HELD=()
  for fn in lane_premerge_verdict lane_landed_commit _lane_numbered_parse lane_numbered_number \
    lane_numbered_prefixes _lane_numbered_dir lane_numbered_claims lane_numbered_clash; do
    eval "$(sed -n "/^$fn() {/,/^}/p" "$dec")"
  done
  for fn in lane_take_action already_commented_number_taken \
    lane_comment_number_taken_once lane_numbered_base_listing lane_numbered_guard; do
    eval "$(sed -n "/^$fn() {/,/^}/p" "$drv")"
  done
  for fn in lane_take_action lane_numbered_guard lane_numbered_clash lane_numbered_base_listing; do
    if ! declare -F "$fn" >/dev/null 2>&1; then
      echo "FAIL numbered-lift $fn could not be lifted, so no numbered-hold case ran"
      rm -rf "$fix"
      return
    fi
  done
  # One-line functions are not lifted by a range that ends at `^}`.
  eval "$(grep '^number_taken_marker() {' "$drv")"
  # shellcheck disable=SC2317,SC2329  # reached through the evalled functions.
  gh() {
    # Joined first: `${*#...}` would strip each argument on its own.
    local a="$*"
    printf '%s\n' "$a" >>"$fix/calls"
    case "$a" in
      *'-X PUT'*'/merge'*)
        local n="${a#*pulls/}"
        printf '%s\n' "${n%%/*}" >>"$fix/merged"
        ;;
      *'/comments -f body='*)
        local n="${a#*issues/}"
        n="${n%%/*}"
        printf '%s\n' "$*" >>"$fix/comments-$n"
        echo x >>"$fix/posted-$n"
        ;;
      *'/comments?per_page=100'*)
        local n="${a#*issues/}"
        n="${n%%/*}"
        [ ! -f "$fix/comments-$n" ] || cat "$fix/comments-$n"
        ;;
      *'/files?per_page=100'*)
        local n="${a#*pulls/}"
        n="${n%%/*}"
        [ -f "$fix/files-$n" ] || return 1
        cat "$fix/files-$n"
        ;;
      *'git/trees/'*)
        [ ! -f "$fix/tree-fail" ] || { echo 'gh: Server Error (HTTP 502)' >&2; return 1; }
        local d="${a#*git/trees/}"
        d="${d%% *}"
        d="${d#*:}"
        if [ -f "$fix/tree-${d//\//_}" ]; then cat "$fix/tree-${d//\//_}"; else
          echo '{"message":"Not Found"}'
          echo 'gh: Not Found (HTTP 404)' >&2
          return 1
        fi
        ;;
      *'repos/owner/repo/pulls/'*'--jq'*)
        local n="${a#*pulls/}"
        n="${n%% *}"
        printf 'open\nfalse\ns%s\n\ntrue\n' "$n"
        ;;
      *'commits?sha=main'*) return 1 ;;
      *) echo "numbered stub: unexpected gh call '$*'" >&2; return 1 ;;
    esac
  }
  # shellcheck disable=SC2034 # LANE_NUMBERED_HELD is read by the lifted driver functions.
  _nc_reset() { rm -rf "${fix:?}"/* && mkdir -p "$LANE_TMP"; LANE_NUMBERED_HELD=(); }
  _nc_take() { # <num> — prints nothing; leaves rc in $fix/rc-<num>
    local rc=0
    lane_take_action "$1" "s$1" "merge:ready green=3 total=3" >/dev/null 2>&1 || rc=$?
    echo "$rc" >"$fix/rc-$1"
  }
  # shellcheck disable=SC2317,SC2329 # both are called through _nc's eval.
  _nc_merged() { [ -f "$fix/merged" ] && grep -qx "$1" "$fix/merged"; }
  # shellcheck disable=SC2317,SC2329
  _nc_held() { ! _nc_merged "$1" && [ "$(cat "$fix/rc-$1")" = 2 ]; }
  _nc() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1 — $(tr '\n' ' ' <"$fix/calls" 2>/dev/null)"; fi; }
  local T=$'\t'
  local NUMBERED_PATHS=$'docs/adr/\ndb/migrations/'

  # A number the base already holds, under another name: held, one comment
  # naming the holder and the next free number; a second pass adds none.
  _nc_reset
  printf '%s\n' "0248-a.md" "0249-theirs.md" "README.md" >"$fix/tree-docs_adr"
  printf 'added%sdocs/adr/0249-mine.md%s\n' "$T" "$T" >"$fix/files-7"
  _nc_take 7
  _nc numbered-clash-on-base-holds '_nc_held 7 && [ "${LANE_NUMBERED_HELD[7]:-}" = hold:number-taken ]'
  _nc numbered-comment-names-holder-and-next 'grep -q "docs/adr/0249-theirs.md" "$fix/comments-7" && grep -q "0250" "$fix/comments-7" && grep -qF "merge-lane:number-taken:s7" "$fix/comments-7"'
  _nc_take 7
  _nc numbered-comment-once '[ "$(wc -l <"$fix/posted-7")" -eq 1 ] && _nc_held 7'

  # Two candidates in one pass claiming the same number: the first merges, the
  # second is held — and the base listing is read once for both.
  _nc_reset
  printf '%s\n' "0248-a.md" "0249-b.md" >"$fix/tree-docs_adr"
  printf 'added%sdocs/adr/0250-first.md%s\n' "$T" "$T" >"$fix/files-8"
  printf 'added%sdocs/adr/0250-second.md%s\n' "$T" "$T" >"$fix/files-9"
  _nc_take 8
  _nc_take 9
  _nc numbered-in-pass-first-merges '_nc_merged 8'
  _nc numbered-in-pass-second-held '_nc_held 9 && grep -q "docs/adr/0250-first.md" "$fix/comments-9" && grep -q "0251" "$fix/comments-9" && grep -q "earlier in the same pass" "$fix/comments-9"'
  # One tree read per configured directory (two here), not one per candidate.
  _nc numbered-listing-read-once '[ "$(grep -c "git/trees/" "$fix/calls")" -eq 2 ]'

  # The same file name on the base is the pull request's own file: merges.
  _nc_reset
  printf '%s\n' "0248-a.md" "0249-theirs.md" >"$fix/tree-docs_adr"
  printf 'added%sdocs/adr/0249-theirs.md%s\n' "$T" "$T" >"$fix/files-10"
  _nc_take 10
  _nc numbered-same-file-merges '_nc_merged 10'

  # A rename within the same number frees the old name: merges.
  _nc_reset
  printf '%s\n' "0249-old.md" >"$fix/tree-docs_adr"
  printf 'renamed%sdocs/adr/0249-new.md%sdocs/adr/0249-old.md\n' "$T" "$T" >"$fix/files-11"
  _nc_take 11
  _nc numbered-rename-own-file-merges '_nc_merged 11'

  # Flyway-style names: V0012 and V12 are the same number.
  _nc_reset
  printf '%s\n' "V12__users.sql" >"$fix/tree-db_migrations"
  printf 'added%sdb/migrations/V0012__orders.sql%s\n' "$T" "$T" >"$fix/files-12"
  _nc_take 12
  _nc numbered-flyway-style-holds '_nc_held 12 && grep -q "V0013" "$fix/comments-12"'

  # The first file of its kind: the directory is not on the base (404).
  _nc_reset
  printf 'added%sdb/migrations/0001-init.sql%s\n' "$T" "$T" >"$fix/files-13"
  _nc_take 13
  _nc numbered-new-dir-merges '_nc_merged 13'

  # A pull request that claims no number costs no tree read.
  _nc_reset
  printf '%s\n' "0249-theirs.md" >"$fix/tree-docs_adr"
  printf 'modified%sdocs/adr/0249-theirs.md%s\nadded%sdocs/adr/README.md%s\n' "$T" "$T" "$T" "$T" >"$fix/files-14"
  _nc_take 14
  _nc numbered-no-claim-no-read '_nc_merged 14 && ! grep -q "git/trees/" "$fix/calls"'

  # FAIL-SAFE: an unreadable listing or file list holds the one pull request,
  # never merges it, and posts nothing.
  _nc_reset
  : >"$fix/tree-fail"
  printf 'added%sdocs/adr/0300-x.md%s\n' "$T" "$T" >"$fix/files-15"
  _nc_take 15
  _nc numbered-listing-failure-holds '_nc_held 15 && [ ! -f "$fix/posted-15" ] && [ "${LANE_NUMBERED_HELD[15]:-}" = hold:number-unread ]'
  _nc_reset
  _nc_take 16
  _nc numbered-files-failure-holds '_nc_held 16 && [ ! -f "$fix/posted-16" ]'

  # Guard off: the same clashing pull request merges, and no extra read is made.
  _nc_reset
  # shellcheck disable=SC2034 # read by the lifted lane_take_action.
  NUMBERED_PATHS=''
  printf '%s\n' "0249-theirs.md" >"$fix/tree-docs_adr"
  printf 'added%sdocs/adr/0249-mine.md%s\n' "$T" "$T" >"$fix/files-17"
  _nc_take 17
  _nc numbered-off-unchanged '_nc_merged 17 && ! grep -qE "/files\?|git/trees/" "$fix/calls"'
  rm -rf "$fix"
}

# numbered_mutant <description> driver|decision <sed-program> <id>
numbered_mutant() {
  local desc="$1" which="$2" prog="$3" id="$4" src tmp out
  if [ "$which" = driver ]; then src="$DRIVER"; else src="$DECISION"; fi
  tmp=$(mktemp)
  if ! sed "$prog" "$src" >"$tmp" 2>/dev/null; then
    bad "the mutation program is not valid sed, so it asserts nothing: $desc"
  elif cmp -s "$tmp" "$src"; then
    bad "mutation changed nothing, so it asserts nothing: $desc"
  else
    if [ "$which" = driver ]; then out=$(numbered_cases "$tmp" "$DECISION"); else out=$(numbered_cases "$DRIVER" "$tmp"); fi
    if [ "$(printf '%s\n' "$out" | grep -c "^FAIL $id\( \|$\)")" -eq 1 ]; then ok; else bad "mutation not detected by '$id': $desc"; fi
  fi
  rm -f "$tmp"
}

_nb_out="$(numbered_cases "$DRIVER" "$DECISION")"
[ "$(printf '%s\n' "$_nb_out" | grep -c '^PASS ')" -eq 14 ] || bad "numbered cases: expected 14 PASS lines, got: $(printf '%s' "$_nb_out" | tr '\n' ' ')"
while IFS= read -r _nb_line; do
  case "$_nb_line" in
    PASS\ *) ok ;;
    FAIL\ *) bad "behavioural numbered-file hold: ${_nb_line#FAIL }" ;;
    '') : ;;
    *) bad "behavioural numbered-file hold: unparseable result line '$_nb_line'" ;;
  esac
done <<<"$_nb_out"
numbered_mutant "the merge arm never asks the hold" driver \
  's@^      if \[ -n "\${NUMBERED_PATHS:-}" \]; then$@      if false; then@' numbered-clash-on-base-holds
numbered_mutant "the hold runs with no directories configured" driver \
  's@^      if \[ -n "\${NUMBERED_PATHS:-}" \]; then$@      if true; then@' numbered-off-unchanged
numbered_mutant "a clash is let through" driver \
  's@^    lane_comment_number_taken_once "\$num" .*@    return 0@' numbered-clash-on-base-holds
numbered_mutant "the comment is posted on every pass" driver \
  's@^  if already_commented_number_taken "\$num" "\$sha"; then return 0; fi$@  :@' numbered-comment-once
numbered_mutant "a merge does not record what it claimed" driver \
  's@^          printf .%s\\n. "\$LANE_NUMBERED_PENDING" >>.*@          :@' numbered-in-pass-second-held
numbered_mutant "the listing is read for every candidate" driver \
  's@^  if \[ -f "\$cache" \]; then$@  if false; then@' numbered-listing-read-once
numbered_mutant "a 404 directory is a failure" driver \
  's@^      if grep -cF .HTTP 404. "\$err" >/dev/null; then continue; fi$@      :@' numbered-new-dir-merges
numbered_mutant "an unreadable listing merges blind" driver \
  's@^  if ! listing="\$(lane_numbered_base_listing@  if false \&\& listing="$(lane_numbered_base_listing@' numbered-listing-failure-holds
numbered_mutant "an unreadable file list merges blind" driver \
  's@^    LANE_NUMBERED_HELD\[\$num\]=.hold:number-unread.$@    return 0@' numbered-files-failure-holds
numbered_mutant "a claimless pull request still reads the tree" driver \
  's@^  \[ -n "\$claims" \] || return 0$@  :@' numbered-no-claim-no-read
numbered_mutant "the pull request's own file counts as a clash" decision \
  's@^      \[ "\$t" != "\$claim" \] || continue$@      :@' numbered-same-file-merges
numbered_mutant "a renamed-away file still holds its number" decision \
  's@^      renamed) \[ -z "\$prev" \] || gone+=.*@      renamed) : ;;@' numbered-rename-own-file-merges
numbered_mutant "the V prefix is not read" decision \
  's@\^(\[Vv\]?)(\[0-9\]+)@^()([0-9]+)@' numbered-flyway-style-holds
numbered_mutant "next-free is not one past the highest" decision \
  's@"\$((max + 1))"@"$max"@' numbered-comment-names-holder-and-next

# The input reaches the driver, and defaults to off.
wires_numbered_paths() {
  local code
  code=$(code_of "$1")
  matches "$code" '^      numbered-paths:$' || return 1
  matches "$code" '^          NUMBERED_PATHS_INPUT: \$\{\{ inputs.numbered-paths \}\}$' || return 1
  [ "$(awk '/^      numbered-paths:$/{f=1} f && /^        default:/{print; exit}' "$1")" = "        default: ''" ]
}
check wires_numbered_paths "$CALLEE" "the numbered-paths input does not reach the lane, or is not off by default"
mutate "the numbered-paths env is dropped" "$CALLEE" \
  's@^          NUMBERED_PATHS_INPUT: .*@          X_UNUSED_NUMBERED: 0@' wires_numbered_paths
mutate "numbered-paths defaults on" "$CALLEE" \
  "/^      numbered-paths:\$/,/^        default:/s@^        default: ''\$@        default: 'docs/'@" wires_numbered_paths

_pm_out="$(behavioural_premerge_cases)"
while IFS= read -r _pm_line; do
  case "$_pm_line" in
    PASS\ *) ok ;;
    FAIL\ *) bad "behavioural pre-merge re-read: ${_pm_line#FAIL }" ;;
    '') : ;;
    *) bad "behavioural pre-merge re-read: unparseable result line '$_pm_line'" ;;
  esac
done <<<"$_pm_out"

# ---------------------------------------------------------------------------
# THE TESTED TIP. A merge the full tier already tested may land on a tip whose
# base-health check has not answered: the head contains the tip, and its own
# `full-check` run passed, so the squash IS the tested tree. Everything else
# still waits, and a red answer always stops.
# ---------------------------------------------------------------------------
behavioural_tested_tip_cases() {
  local driver="$1" decision="$2" fix f
  fix="$(mktemp -d)"
  # shellcheck disable=SC2034  # Read by the evalled lane_tested_tip, not here.
  local R="owner/repo" FULL_CHECK=ci-full
  eval "$(sed -n '/^lane_tested_tip() {/,/^}/p' "$driver")"
  eval "$(sed -n '/^lane_tested_tip_verdict() {/,/^}/p' "$decision")"
  for f in lane_tested_tip lane_tested_tip_verdict; do
    if ! declare -F "$f" >/dev/null 2>&1; then
      echo "FAIL tt-lifted — $f could not be lifted, so no tested-tip case ran"
      rm -rf "$fix"
      return
    fi
  done
  # The check name's URI encoding is not under test here.
  # shellcheck disable=SC2317,SC2329  # reached through the evalled function.
  jq() { printf 'ci-full\n'; }
  # shellcheck disable=SC2317,SC2329  # reached through the evalled function.
  gh() {
    printf '%s\n' "$*" >>"$fix/calls"
    case "$*" in
      *'/compare/tipsha...headsha'*)
        cat "$fix/behind"
        return "$(cat "$fix/behind-rc")"
        ;;
      *'/commits/headsha/check-runs?check_name=ci-full&filter=latest'*) cat "$fix/full" ;;
      *) echo "tested-tip stub: unexpected gh call '$*'" >&2; return 1 ;;
    esac
  }
  # _tt <id> <want-rc> <tip-verdict> <behind_by> <compare-rc> <"conclusion app"> [full-check]
  _tt() {
    local id="$1" want="$2" rc=0
    printf '%s\n' "$4" >"$fix/behind"
    printf '%s' "$5" >"$fix/behind-rc"
    printf '%s\n' "$6" >"$fix/full"
    : >"$fix/calls"
    # shellcheck disable=SC2034  # Read by the evalled lane_tested_tip, not here.
    FULL_CHECK="${7-ci-full}"
    lane_tested_tip tipsha 7 headsha "$3" >"$fix/out" 2>&1 || rc=$?
    if [ "$rc" = "$want" ]; then echo "PASS $id"; else
      echo "FAIL $id — rc $rc, want $want; calls: $(tr '\n' ' ' <"$fix/calls") output: $(tr '\n' ' ' <"$fix/out")"
    fi
  }
  _tt tt-tested 0 unanswered 0 0 "success github-actions"
  if grep -c 'is exactly the tree the full tier tested' "$fix/out" >/dev/null; then echo "PASS tt-says-why"; else echo "FAIL tt-says-why — $(tr '\n' ' ' <"$fix/out")"; fi
  _tt tt-inert 0 inert 0 0 "success github-actions"
  _tt tt-behind 1 unanswered 2 0 "success github-actions"
  # Refused for being BEHIND, not merely because the full check was then
  # never read: the decision must name the reason on its own.
  if grep -c 'commit(s) behind the tip' "$fix/out" >/dev/null; then echo "PASS tt-behind-says-why"; else echo "FAIL tt-behind-says-why — $(tr '\n' ' ' <"$fix/out")"; fi
  _tt tt-unread 1 unanswered "" 1 "success github-actions"
  _tt tt-batch-vouch 1 unanswered 0 0 "success the-merge-app"
  _tt tt-full-red 1 unanswered 0 0 "failure github-actions"
  _tt tt-full-absent 1 unanswered 0 0 "- -"
  _tt tt-no-full-tier 1 unanswered 0 0 "success github-actions" ""
  if [ ! -s "$fix/calls" ]; then echo "PASS tt-no-full-tier-no-read"; else echo "FAIL tt-no-full-tier-no-read — $(tr '\n' ' ' <"$fix/calls")"; fi
  _tt tt-red-tip 1 broken 0 0 "success github-actions"
  if [ ! -s "$fix/calls" ]; then echo "PASS tt-red-tip-no-read"; else echo "FAIL tt-red-tip-no-read — $(tr '\n' ' ' <"$fix/calls")"; fi
  rm -rf "$fix"
}

# <description> <file> <sed-program> <id> — the mutated file must FAIL case <id>.
tested_tip_mutant() {
  local desc="$1" file="$2" prog="$3" id="$4" tmp out
  tmp=$(mktemp)
  if ! sed "$prog" "$file" >"$tmp" 2>/dev/null; then
    bad "the mutation program is not valid sed, so it asserts nothing: $desc"
  elif cmp -s "$tmp" "$file"; then
    bad "mutation changed nothing, so it asserts nothing: $desc"
  else
    if [ "$file" = "$DRIVER" ]; then
      out="$(behavioural_tested_tip_cases "$tmp" "$DECISION")"
    else
      out="$(behavioural_tested_tip_cases "$DRIVER" "$tmp")"
    fi
    if printf '%s\n' "$out" | grep -c "^FAIL $id\( \|$\)" >/dev/null; then ok; else bad "mutation not detected by '$id': $desc"; fi
  fi
  rm -f "$tmp"
}

_tt_out="$(behavioural_tested_tip_cases "$DRIVER" "$DECISION")"
while IFS= read -r _tt_line; do
  case "$_tt_line" in
    PASS\ *) ok ;;
    FAIL\ *) bad "behavioural tested tip: ${_tt_line#FAIL }" ;;
    '') : ;;
    *) bad "behavioural tested tip: unparseable result line '$_tt_line'" ;;
  esac
done <<<"$_tt_out"
tested_tip_mutant "a head behind the tip counts as tested" "$DECISION" \
  's@^  if \[ "\$behind" != 0 \]; then$@  if false; then@' tt-behind-says-why
tested_tip_mutant "a batch's vouch counts as this head's own run" "$DECISION" \
  's@^  if \[ "\$app" != github-actions \]; then$@  if false; then@' tt-batch-vouch
tested_tip_mutant "a red full run counts as tested" "$DECISION" \
  's@^  if \[ "\$concl" != success \]; then$@  if false; then@' tt-full-red
tested_tip_mutant "the compare asks the wrong way round" "$DRIVER" \
  's@compare/\$tip\.\.\.\$head@compare/$head...$tip@' tt-tested
tested_tip_mutant "a red tip is still read and asked" "$DRIVER" \
  's@^  if \[ -n "\$FULL_CHECK" \] && \[ "\$tipv" != broken \]; then$@  if [ -n "$FULL_CHECK" ]; then@' tt-red-tip-no-read
tested_tip_mutant "the tested merge is not explained" "$DRIVER" \
  's@so the merge is exactly the tree the full tier tested@merging@' tt-says-why

# The wiring, where the rule is used. Each is scoped to the function it lives
# in, so a sibling arm elsewhere cannot satisfy it.
_tt_body() { code_of "$1" | sed -n "/^$2() {\$/,/^}\$/p"; }
# The top of the pass reads the queue on a silent tip only with a full tier,
# and never past a red answer (the tip, or an ancestor in the window).
reads_the_queue_on_a_silent_tip_only_for_a_tested_merge() {
  local body
  body="$(_tt_body "$1" one_pass)"
  matches "$body" "^  LANE_TIP_UNVOUCHED=''\$" || return 1
  matches "$body" '^    if \[ -z "\$FULL_CHECK" \] \|\| \[ -n "\$LANE_VOUCH_RED" \]; then$' || return 1
  matches "$body" '^    LANE_TIP_UNVOUCHED="\$LANE_BASE_VERDICT"$'
}
check reads_the_queue_on_a_silent_tip_only_for_a_tested_merge "$DRIVER" "a silent tip either halts every tested merge too, or lets the queue be read past a red answer or without a full tier"
mutate "a red ancestor no longer stops the pass on a silent tip" "$DRIVER" \
  's@^    if \[ -z "\$FULL_CHECK" \] || \[ -n "\$LANE_VOUCH_RED" \]; then$@    if [ -z "$FULL_CHECK" ]; then@' reads_the_queue_on_a_silent_tip_only_for_a_tested_merge
mutate "a lane with no full tier reads the queue on a silent tip" "$DRIVER" \
  's@^    if \[ -z "\$FULL_CHECK" \] || \[ -n "\$LANE_VOUCH_RED" \]; then$@    if [ -n "$LANE_VOUCH_RED" ]; then@' reads_the_queue_on_a_silent_tip_only_for_a_tested_merge
mutate "the silent-tip marker survives into the next pass" "$DRIVER" \
  "/^  LANE_TIP_UNVOUCHED=''\$/d" reads_the_queue_on_a_silent_tip_only_for_a_tested_merge
# On that pass, the first action must be a merge `lane_tested_tip` accepts;
# anything else is skipped, not acted on.
acts_on_a_silent_tip_only_for_a_tested_merge() {
  local gate
  gate="$(code_of "$1" | sed -n '/^    if \[ "\$PASS_ACTED" -eq 0 \] && \[ -n "\$LANE_TIP_UNVOUCHED" \]; then$/,/^    fi$/p')"
  matches "$gate" '^      if \[ "\$\{action_verdict%%:\*\}" != merge \] \|\| ! lane_tested_tip "\$base_sha" "\$action_num" "\$action_sha" "\$LANE_TIP_UNVOUCHED"; then$' || return 1
  matches "$gate" '^        continue$'
}
check acts_on_a_silent_tip_only_for_a_tested_merge "$DRIVER" "the first action on a silent tip is not held to a merge the full tier tested"
mutate "the first action on a silent tip is never asked" "$DRIVER" \
  's@^    if \[ "\$PASS_ACTED" -eq 0 \] && \[ -n "\$LANE_TIP_UNVOUCHED" \]; then$@    if false; then@' acts_on_a_silent_tip_only_for_a_tested_merge
mutate "an update acts on a silent tip" "$DRIVER" \
  's@^      if \[ "\${action_verdict%%:\*}" != merge \] || ! lane_tested_tip @      if ! lane_tested_tip @' acts_on_a_silent_tip_only_for_a_tested_merge
mutate "an untested head on a silent tip is acted on anyway" "$DRIVER" \
  '/^    if \[ "\$PASS_ACTED" -eq 0 \] && \[ -n "\$LANE_TIP_UNVOUCHED" \]; then$/,/^    fi$/s@^        continue$@        :@' acts_on_a_silent_tip_only_for_a_tested_merge
# Between merges, the same exception, and never past a red answer.
passes_a_silent_tip_between_merges_only_for_a_tested_merge() {
  matches "$(code_of "$1")" '^          if \[ -n "\$LANE_VOUCH_RED" \] \|\| ! lane_tested_tip "\$tip_now" "\$action_num" "\$action_sha" "\$LANE_BASE_VERDICT"; then$'
}
check passes_a_silent_tip_between_merges_only_for_a_tested_merge "$DRIVER" "between merges, a tested next head still waits for the tip, or a red answer is passed"
mutate "a red tip between merges is passed by a tested head" "$DRIVER" \
  's@^          if \[ -n "\$LANE_VOUCH_RED" \] || ! lane_tested_tip @          if ! lane_tested_tip @' passes_a_silent_tip_between_merges_only_for_a_tested_merge
# The vouch check says which refusals were RED, and forgets the last answer.
the_vouch_check_marks_a_red_refusal() {
  local body
  body="$(_tt_body "$1" lane_base_is_vouched)"
  matches "$body" "^  LANE_VOUCH_RED=''\$" || return 1
  matches "$body" '^    LANE_VOUCH_RED=1$' || return 1
  matches "$body" '^      1\) LANE_VOUCH_RED=1; return 1 ;;$'
}
check the_vouch_check_marks_a_red_refusal "$DRIVER" "a red base-health answer is not told apart from a silent one, so a tested merge could pass it"
mutate "a red tip is not marked red" "$DRIVER" \
  '/^    LANE_VOUCH_RED=1$/d' the_vouch_check_marks_a_red_refusal
mutate "a red mark outlives the answer it described" "$DRIVER" \
  "/^  LANE_VOUCH_RED=''\$/d" the_vouch_check_marks_a_red_refusal
# A green batch is never merged onto a base that answered red.
a_green_batch_never_merges_onto_a_red_base() {
  local arm
  arm="$(_tt_body "$1" lane_full_batch_step | sed -n '/^        if \[ -n "\${LANE_BASE_RED:-}" \]; then$/,/^        fi$/p')"
  matches "$arm" '^          continue$'
}
check a_green_batch_never_merges_onto_a_red_base "$DRIVER" "a green batch merges onto a base that has since answered red"
mutate "a green batch merges onto a red base" "$DRIVER" \
  's@^        if \[ -n "\${LANE_BASE_RED:-}" \]; then$@        if false; then@' a_green_batch_never_merges_onto_a_red_base

if [ "$FAIL" -gt 0 ]; then
  echo "merge-lane: $FAIL failed, $PASS passed"
  exit 1
fi
echo "merge-lane: $PASS checks pass"
