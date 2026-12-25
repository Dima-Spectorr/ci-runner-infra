#!/usr/bin/env bash
# merge-lane — the API half of the lane. The decisions live next door in
# `merge-lane-decision.sh`; this file only gathers facts and acts on a verdict.
#
# The split is not tidiness. This script cannot be unit-tested — every line of
# it talks to GitHub — and the workflow that invokes it runs only from the
# default branch, so the pull request that changes it exercises nothing. So
# everything that DECIDES lives in pure functions with 55 cases against them,
# and what is left here is deliberately dull: read a field, pass it in, do what
# it says.
#
# Read `docs/merge-lane.md` for the design and the migration off Mergify.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$HERE/merge-lane-decision.sh"
# shellcheck source=/dev/null
source "$HERE/merge-lane-fetch.sh"
# shellcheck source=/dev/null
source "$HERE/merge-lane-merged-result.sh"

: "${GH_TOKEN:?the merge App token is required}"
: "${GITHUB_REPOSITORY:?}"
LANE_BASE="${LANE_BASE:-main}"
REQUIRED_CHECKS="${REQUIRED_CHECKS:-}"
BUDGET="${BUDGET:-1800}"
# How long the lane may spend WALKING, which is a different clock from `BUDGET`
# above — that one is how long a pull request may sit in flight before it is
# released. This one exists so the run ends on its own terms instead of being
# killed by the job's `timeout-minutes`, because a killed job reports as
# `cancelled` and is therefore indistinguishable from an operator cancelling it.
# See `lane_pass_expired`. Must stay comfortably under the workflow's ceiling;
# the selftest asserts the two numbers against each other.
PASS_BUDGET="${PASS_BUDGET:-600}"
MAX_ACTIONS="${MAX_ACTIONS:-4}"
REQUIRE_LABEL="${REQUIRE_LABEL:-}"
# The author whose pin-only updates may merge without the label, and the
# repository whose pins those are. Empty disables the waiver entirely, which is
# the default: a repository that has not asked for it keeps a pure label gate.
# See `lane_is_pin_bump`.
PIN_BUMP_ACTOR="${PIN_BUMP_ACTOR:-}"
PIN_BUMP_REPO="${PIN_BUMP_REPO:-ci-runner-infra}"
PRIORITY_PREFIX="${PRIORITY_PREFIX:-merge-lane/priority-}"
DRY_RUN="${DRY_RUN:-false}"
STATUS_ISSUE="${STATUS_ISSUE:-}"
# auto | true | false. `auto` asks the base branch, which is the only answer
# that cannot drift: a per-repository input is a second copy of a fact GitHub
# already publishes, and the lane has been bitten once already by two lists that
# had to be kept equal by hand.
REQUIRE_UP_TO_DATE="${REQUIRE_UP_TO_DATE:-auto}"
# The directories whose files are numbered (`numbered-paths`), normalised one a
# line. Empty — the default — turns the collision hold off entirely: no extra
# read is made and nothing behaves differently. See `lane_numbered_guard`.
NUMBERED_PATHS="$(lane_numbered_prefixes "${NUMBERED_PATHS_INPUT:-}")"
# The merged-result check (`merged-result-check`, #1820). Empty, the default,
# turns it off entirely: no read, no fetch, nothing behaves differently. See
# `merge-lane-merged-result.sh` for what it runs and why inside a container.
MERGED_RESULT_CHECK="${MERGED_RESULT_CHECK:-}"
MERGED_RESULT_IMAGE="${MERGED_RESULT_IMAGE:-}"
MERGED_RESULT_TIMEOUT="$(lane_merged_result_timeout "${MERGED_RESULT_TIMEOUT:-}")"
MERGED_RESULT_MODE="$(lane_merged_result_mode "${MERGED_RESULT_MODE:-}")"
# The vouch (`merged-result-vouch-max`): 0, the default, is off and changes
# nothing. See `lane_merged_result_vouch`.
MERGED_RESULT_VOUCH_MAX="$(lane_merged_result_vouch_max "${MERGED_RESULT_VOUCH_MAX:-}")"
# Batched checking (`merged-result-batch-max`): one check covers up to N
# candidates, bisected on red. 1, the default (opt-in), is one check per
# candidate, as before. See
# `lane_merged_result_batch`. The state file carries a bisection the run had no
# time to finish to the next run (the callee restores and saves it).
MERGED_RESULT_BATCH_MAX="$(lane_merged_result_batch_max "${MERGED_RESULT_BATCH_MAX:-}")"
MERGED_RESULT_STATE_FILE="${MERGED_RESULT_STATE_FILE:-}"
if [ -n "$MERGED_RESULT_STATE_FILE" ]; then
  mkdir -p "$(dirname "$MERGED_RESULT_STATE_FILE")" 2>/dev/null || MERGED_RESULT_STATE_FILE=''
  # An empty restored state is the one a finished bisection left: nothing to
  # resume, and removing it means an idle lane saves nothing back.
  if [ -n "$MERGED_RESULT_STATE_FILE" ] && [ -f "$MERGED_RESULT_STATE_FILE" ] && [ ! -s "$MERGED_RESULT_STATE_FILE" ]; then
    rm -f "$MERGED_RESULT_STATE_FILE"
  fi
fi
# Consumed at the start, whatever this run does: the file is rewritten only by
# a bisection this run leaves unfinished. So a state is resumed at most once.
MERGED_RESULT_STATE_SAVED=''
if [ -n "$MERGED_RESULT_STATE_FILE" ] && [ -s "$MERGED_RESULT_STATE_FILE" ]; then
  MERGED_RESULT_STATE_SAVED="$(head -n1 "$MERGED_RESULT_STATE_FILE")"
  : >"$MERGED_RESULT_STATE_FILE"
fi
# The full tier at merge time (`full-check` / `full-workflow`, #1839). Empty,
# the default, turns it off entirely: no read, no dispatch, nothing behaves
# differently. See `lane_full_gate`.
FULL_CHECK="${FULL_CHECK:-}"
FULL_WORKFLOW="${FULL_WORKFLOW:-}"
if [ -n "$FULL_CHECK" ] && ! [[ "$FULL_WORKFLOW" =~ ^[A-Za-z0-9._-]+\.ya?ml$ ]]; then
  echo "::error::full-check is '$FULL_CHECK' but full-workflow '$FULL_WORKFLOW' is not a workflow file name in .github/workflows — the lane cannot run the full tier, and will not merge without it"
  exit 1
fi
# The full tier, batched (`full-batch-max`, #1840). 0, the default, is the
# per-PR full run of #1839 byte for byte: no branch, no extra read. See
# `lane_full_batch_step`. Set without `full-check` it is a warning, never a
# stopped lane: batching is simply off.
FULL_BATCH_MAX="$(lane_full_batch_max "${FULL_BATCH_MAX:-}")"
if [ "$FULL_BATCH_MAX" -gt 0 ] && [ -z "$FULL_CHECK" ]; then
  echo "::warning::lane: full-batch-max is $FULL_BATCH_MAX but full-check is empty — there is no full tier to batch, so nothing is batched"
  FULL_BATCH_MAX=0
fi
# The full tier's minimum base (`full-min-base`, #1838). Empty, the default,
# makes no read and changes nothing. Not a sha is a configuration error that is
# logged and ignored, never a stopped lane. See `lane_full_min_base_gate`.
FULL_MIN_BASE="$(lane_full_min_base_sha "${FULL_MIN_BASE:-}")"
if [ "$FULL_MIN_BASE" = invalid ]; then
  echo "::error::lane: full-min-base is not a commit sha (7 to 40 hex digits) — it is ignored, and the full tier is dispatched as if it were unset"
  FULL_MIN_BASE=''
fi
# Who a batch must come from (#1840, F1). Measured 2026-12-14: a dispatch made
# with a lane job's own token shows `triggering_actor` github-actions[bot]
# (IntegrateIT run 48585050150), and a merges-API commit made by the merge App
# is authored by the-merge-app[bot] (probe on ci-runner-infra). The App's login
# is read from the lane's own token, never assumed (`lane_full_batch_load`).
FULL_BATCH_DISPATCH_ACTOR="${FULL_BATCH_DISPATCH_ACTOR:-github-actions[bot]}"
FULL_BATCH_APP_LOGIN="${MERGE_APP_SLUG:+${MERGE_APP_SLUG}[bot]}"
if [ "$FULL_BATCH_MAX" -gt 0 ] && [ -z "$FULL_BATCH_APP_LOGIN" ]; then
  echo "::warning::lane: full-batch-max is $FULL_BATCH_MAX but the merge App's slug is unknown, so no batch could be proven the lane's — nothing is batched"
  FULL_BATCH_MAX=0
fi
# Named environment variables the check's container is handed
# (`merged-result-env-passthrough`), vetted once, here. Refusals are logged.
mapfile -t MERGED_RESULT_ENV_PASS < <(lane_merged_result_passthrough "${MERGED_RESULT_ENV_PASSTHROUGH:-}")

R="$GITHUB_REPOSITORY"

# Somewhere to keep once-per-run markers that survive a SUBSHELL, because the
# things that want to say something once are all called from inside one. A
# directory rather than `mktemp` per marker: the marker's meaning is its
# ABSENCE, and a file that has to be created and then deleted to mean "not yet"
# is a name another process can win in between.
LANE_TMP="$(mktemp -d)"
# A run that ends while a fetch phase is in flight takes its jobs with it, and
# only then removes what they were writing to. See `merge-lane-fetch.sh`.
# `|| true` on the removal: the merged-result check can leave files a failed
# removal would otherwise turn into the run's exit status under `set -e`.
trap 'lane_fetch_kill; chmod -R u+rwX "$LANE_TMP" 2>/dev/null || true; rm -rf "$LANE_TMP" 2>/dev/null || true' EXIT
STATUS_WARN_ONCE="$LANE_TMP/status-surface-warned"
SUITE_WARN_ONCE="$LANE_TMP/suite-lineage-warned"
WORKFLOW_WARN_ONCE="$LANE_TMP/workflow-lineage-warned"
# What the last base-health read RETRIEVED, one line per required name, written
# by `check_counts` from inside its subshell and printed by `lane_base_is_broken`
# only when the verdict is not `healthy` (#967). A file for the same reason the
# warn-once markers are files.
LANE_BASE_DIAG="$LANE_TMP/base-health-read"
# The same read, as `<bucket> <name>` per base-health name, so a red base can
# say WHICH checks failed (#1443). Read once, straight after the tip's verdict.
LANE_BASE_STATES="$LANE_TMP/base-health-states"
# Set for the pass when the base is red: the names failing on it, and the flag
# that turns the halt into "only a demonstrated fix merges".
LANE_BASE_RED=''
LANE_BASE_FAILING=()
# The REQUIRED checks failing on that red tip, read only when a failing name is
# outside the required list — they stand in for a push-only one (#1482).
LANE_BASE_REQ_FAILING=()
LANE_BASE_FIX_MERGED=''

# ---------------------------------------------------------------------------
# THE APP QUOTA IS SHARED, SO THE LANE COUNTS WHAT IT SPENDS AND STOPS SHORT.
#
# Every repository's lane, and its branch reaper, authenticate as ONE merge App
# installation, and an installation has ONE hourly REST quota however many
# repositories it spans. On 2026-09-17 it ran out at 12:57 UTC and every lane in
# the fleet went blind on `API rate limit exceeded for installation` — green,
# mergeable pull requests sat unmerged for the rest of the hour. Nothing in the
# log said how much a pass cost, so nobody could say which repository spent it.
#
# The counter is a FILE, appended to, for the reason `STATUS_WARN_ONCE` is one:
# almost every call happens inside a `$(...)` subshell, where a shell variable
# increment dies. A paginated read counts once however many pages it walks, so
# the number is a floor.
#
# THE SAME WRAPPER IS WHERE A READ IS RECORDED AND WHERE IT IS REPLAYED. A fetch
# job (`LANE_RECORD` set) makes the read for real and writes it down, without
# counting it here — its count travels in the head's result file, because this
# process is the only one whose total anyone prints. The deciding walk
# (`LANE_REPLAY` set) counts the read exactly as it always did and is answered
# from the recording, so the `api-calls` on every line is the figure a serial
# walk would have printed. A read the recording cannot answer goes to the
# network, as before. See `merge-lane-fetch.sh`.
LANE_RECORD=''
LANE_REPLAY=''
LANE_CALLS="$LANE_TMP/api-calls"
: >"$LANE_CALLS"
# The core window the newest real answer carried — see "THE QUOTA IS READ FROM
# THE LANE'S OWN ANSWERS" in merge-lane-fetch.sh. Named once, here: a fetch job
# moves LANE_TMP into its own directory, and its answers count too.
LANE_QUOTA="$LANE_TMP/quota"
gh() {
  if [ "${1:-}" = api ]; then
    # Answered from this pass's GraphQL snapshot when it holds the body: no
    # call is made, so none is counted or recorded (#1541).
    if lane_snap_serve "$@"; then return 0; fi
    if [ -n "$LANE_RECORD" ]; then
      lane_gh_record "$@"
      return
    fi
    printf . >>"$LANE_CALLS"
    if [ -n "$LANE_REPLAY" ] && lane_gh_can_replay "$@"; then
      lane_gh_serve
      return
    fi
  fi
  lane_gh_retry "$@"
}
lane_calls() { wc -c <"$LANE_CALLS" | tr -d '[:space:]'; }

# The walk sleeps between two reads of a pull request whose mergeability GitHub
# has not computed yet. The fetch job already waited those seconds; the deciding
# walk, about to be handed the recorded second answer, does not wait again. Any
# other sleep — and this one, when the next read will be live — is a real one.
sleep() {
  if [ -n "$LANE_REPLAY" ] && lane_gh_has_next; then return 0; fi
  command sleep "$@"
}

# How many pull requests are read at once. The reads are the same reads, so the
# quota a pass spends does not change with this number; what changes is how many
# requests are in flight together, and GitHub's secondary limits are about
# exactly that — so the default is modest. `0` or `1` turns the fetch phase off
# and the walk reads each head in its turn, as it did before there was one.
FETCH_CONCURRENCY="${FETCH_CONCURRENCY:-8}"
if ! [[ "$FETCH_CONCURRENCY" =~ ^[0-9]+$ ]]; then
  echo "lane: fetch-concurrency is '$FETCH_CONCURRENCY', which is not a whole number" >&2
  exit 1
fi
# Where this pass's recordings are, empty when there are none; and which of the
# two walks this process is running.
LANE_FETCH_DIR=''
LANE_WALK_ROLE=decide

# The remaining quota below which a pass does not start. A pass that begins on
# an almost-empty quota does not merge anything — it fails part-way through its
# reads, blind — and it spends the last calls another repository's lane needed
# to merge its own ready pull request. Zero disables the guard.
QUOTA_FLOOR="${QUOTA_FLOOR:-500}"
if ! [[ "$QUOTA_FLOOR" =~ ^[0-9]+$ ]]; then
  echo "lane: quota-floor is '$QUOTA_FLOOR', which is not a whole number" >&2
  exit 1
fi

# Prints `limit remaining used reset` of the core window the lane's newest real
# API answer carried (`x-ratelimit-*`, noted by `lane_gh_call`), or nothing when
# no answer has carried one yet. Never `GET /rate_limit`: that endpoint said
# `used=0` while the same token's real calls were being refused (#1543).
# [graphql] — the graphql bucket's window instead, as the newest GraphQL
# answer carried it.
lane_quota() {
  local q f="$LANE_QUOTA"
  [ "${1:-}" != graphql ] || f="$LANE_QUOTA.graphql"
  [ -s "$f" ] || return 0
  q="$(cat "$f" 2>/dev/null)" || return 0
  [[ "$q" =~ ^[0-9?]+\ [0-9]+\ [0-9?]+\ [0-9]+$ ]] && printf '%s' "$q"
  return 0
}

LANE_SKIP_REASON=''
# The guard's probe is made once a run: a second one, at run end after a held
# pass, would spend a call to learn what the first already showed.
LANE_QUOTA_PROBED=''
# Returns 1, with the reason in `LANE_SKIP_REASON`, when the pass must not
# spend: the newest answer's window is under the floor, or no answer has said
# what the window is. <label> names the moment in the log.
#
# NOTHING SEEN YET IS NOT "PLENTY". The first pass of a run has made no call, so
# there is no answer to read: the guard makes ONE real read (`repos/<repo>`,
# counted like any other) and decides from that answer's headers. A refusal
# carries them too, at `remaining=0`. When even that answer carries none, the
# API is not answering the lane at all, a pass would be blind from its first
# read, and it is held, not started on a guess (`lane_quota_verdict`).
lane_quota_allows() {
  local label="$1" q limit='' remaining='' used='' reset='' verdict when
  q="$(lane_quota)"
  if [ -z "$q" ] && [ "$QUOTA_FLOOR" -gt 0 ] && [ -z "$LANE_QUOTA_PROBED" ]; then
    LANE_QUOTA_PROBED=1
    gh api "repos/$R" --jq '.id' >/dev/null 2>&1 || true
    q="$(lane_quota)"
  fi
  [ -z "$q" ] || read -r limit remaining used reset <<<"$q"
  verdict="$(lane_quota_verdict "$remaining" "$reset" "$QUOTA_FLOOR" "$(date -u +%s)")"
  if [ -z "$q" ]; then
    echo "lane: quota at $label: unknown — no API answer this run has carried the quota headers ($verdict; spent by this run so far: $(lane_calls))"
  else
    when="$(date -u -d "@$reset" +%H:%M:%SZ)"
    echo "lane: quota at $label: remaining=$remaining of limit=$limit used=$used resets=$when, from the lane's newest API answer ($verdict; spent by this run so far: $(lane_calls))"
  fi
  case "$verdict" in
    hold:below-floor)
      LANE_SKIP_REASON="the merge App's shared API quota is at $remaining of $limit, under the floor of $QUOTA_FLOOR, until $when"
      return 1
      ;;
    hold:*)
      LANE_SKIP_REASON="no answer from the GitHub API carried the merge App's quota headers, not even to a probe, so how much of the shared quota is left is unknown"
      return 1
      ;;
  esac
  # THE GRAPHQL BUCKET HOLDS TOO, BUT ONLY ON WHAT IT SAID (#1541). The open
  # list is read from it, so a pass started under its floor is blind from its
  # first read. It is never probed: a run's first pass has not read it yet, and
  # the list read that would tell is the pass itself, which costs a handful of
  # points of the 5000. Unknown therefore lets the pass start; known and under
  # the floor holds it, like the core window.
  q="$(lane_quota graphql)"
  [ -n "$q" ] || return 0
  read -r limit remaining used reset <<<"$q"
  verdict="$(lane_quota_verdict "$remaining" "$reset" "$QUOTA_FLOOR" "$(date -u +%s)")"
  when="$(date -u -d "@$reset" +%H:%M:%SZ)"
  echo "lane: graphql quota at $label: remaining=$remaining of limit=$limit used=$used resets=$when, from the lane's newest GraphQL answer ($verdict)"
  if [ "$verdict" = hold:below-floor ]; then
    LANE_SKIP_REASON="the merge App's shared GraphQL quota, which the open list is read from, is at $remaining of $limit, under the floor of $QUOTA_FLOOR, until $when"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# THE QUEUE, AS SOMETHING YOU CAN LOOK AT.
#
# Mergify had a dashboard. This lane keeps no queue — it recomputes the
# candidate set from the API on every pass, which is what makes a cancelled
# pending run lose nothing — so there is no stored list to render. What there
# is, is the verdict the lane reached for every open pull request on this pass,
# and that is strictly more informative than a position in a list: it says what
# each one is waiting for.
#
# Every candidate gets a row, INCLUDING the ones the pass gives up on early.
# A view that silently omits the pull requests the lane could not read is a view
# that says "the queue is empty" when the truth is "the lane is broken", which
# is the same class of defect as a gate that reads a file it never matches.
#
# The first field is a sort key and is never rendered. Actionable rows carry the
# lane's own rank key, so the top row is the pull request the next action would
# touch. Everything else is parked behind them under a leading `8` or `9`, and
# the ordering inside that tail is deliberate: `8` for the ones the lane could
# not READ, `9` for the ones it deliberately skipped. A candidate it failed to
# read is the row someone needs to see first, above every ordinary wait.
# ---------------------------------------------------------------------------
QUEUE_ROWS=()
# Pull requests the numbered-file hold kept back in this run, number → verdict.
# The walk ranked them `merge`; this is what the queue view shows instead.
declare -A LANE_NUMBERED_HELD=()
# The numbered paths the candidate being merged claims, recorded into this
# pass's in-pass set once its merge lands. See `lane_numbered_guard`.
LANE_NUMBERED_PENDING=''
# The base tip this pass read, which is what the numbered hold lists.
LANE_PASS_BASE=''
# Pull requests the merged-result check held or updated in this run, number to
# verdict. Shown in the queue view the same way as the numbered hold.
declare -A LANE_MRC_HELD=()
# What the merged-result check concluded for a head in THIS run, `<num>:<sha>`
# -> verdict. A head held after a red result (its update refused, a fork) is
# not checked again on the next pass of the same run: the answer for the same
# head on a tip that moved only by the lane's own merges is not worth another
# timeout's worth of the lock.
declare -A LANE_MRC_DONE=()
# THE BATCH (`merged-result-batch-max`), for this pass. The members a green batch
# check cleared, `<num>:<sha>` in the order they must merge; the tip the next of
# them must find ('' while a cleared merge is in flight, so a member whose merge
# did not land breaks the chain); the tip that merge was cleared on; the member
# in flight; and per member the facts a vouch reads, `<rc> <ran-tip> <tree>`.
LANE_MRC_BATCH_QUEUE=()
LANE_MRC_BATCH_TIP=''
LANE_MRC_BATCH_PREV=''
LANE_MRC_BATCH_PENDING=''
declare -A LANE_MRC_BATCH_FACTS=()
# Which prefixes of the cleared queue a check in THIS run answered green on
# their own stacked tree (`<k> <k>...`), the position of the next member, and
# the end of the segment already promised (#1820 review, finding 2): a member
# between two such ends merges only if the pass can still reach the next end.
# The merges the pass may make in a row, from the action allowance and the
# base-health share (`lane_merged_result_share_room`, read at the top of the pass).
LANE_MRC_BATCH_ENDS=''
LANE_MRC_BATCH_POS=0
LANE_MRC_BATCH_SEG_END=0
LANE_MRC_BATCH_ROOM=0
LANE_MRC_SHARE_ROOM=1

# `-` for an unknown field, never the empty string: every row is split on tabs
# further down, tab is IFS whitespace, and an empty field would collapse and
# shift every column after it left. Same defect as the detail read below.
qf() { [ -n "${1:-}" ] && printf '%s' "$1" || printf -- '-'; }

queue_row() { # <sortkey> <num> <title> <verdict> <priority> <behind> <checks>
  QUEUE_ROWS+=("$(qf "$1")"$'\t'"$(qf "$2")"$'\t'"$(qf "$3")"$'\t'"$(qf "$4")"$'\t'"$(qf "$5")"$'\t'"$(qf "$6")"$'\t'"$(qf "$7")")
}

# The required-check names, one per line, blanks dropped. An empty list is not a
# permissive lane — `lane_verdict` refuses to merge anything when it is empty,
# and this is the message that explains why.
mapfile -t REQUIRED < <(printf '%s\n' "$REQUIRED_CHECKS" | sed 's/[[:space:]]*$//' | grep -v '^$' || true)
if [ "${#REQUIRED[@]}" -eq 0 ]; then
  echo "::error::no required checks were configured — the lane will not merge anything until 'required-checks' names at least one check"
  exit 1
fi
# `full-check` is judged by `lane_full_gate`, never counted with the rest: as a
# plain required check it would be MISSING on every head the lane has not yet
# dispatched for, and `skip:missing-required` would never dispatch it. Named in
# both lists by a caller who lists everything the ruleset requires, it is taken
# out of this one, and said.
if [ -n "$FULL_CHECK" ]; then
  _req_rest=()
  for _n in "${REQUIRED[@]}"; do
    if [ "$_n" = "$FULL_CHECK" ]; then
      echo "lane: '$FULL_CHECK' is both a required check and the full-check — judged as the full-check only"
    else
      _req_rest+=("$_n")
    fi
  done
  REQUIRED=("${_req_rest[@]}")
  unset _req_rest _n
  # Not spelled like the guard above: its selftest predicate must not be
  # satisfied by this sibling when the guard itself is removed.
  if [ -z "${REQUIRED[*]}" ]; then
    echo "::error::required-checks names nothing but the full-check '$FULL_CHECK' — the lane needs the quick checks it dispatches the full tier after"
    exit 1
  fi
fi

# The names the BASE-HEALTH gate reads on the base tip, which is a different
# question from what gates a merge and may therefore be a different, cheaper
# list. Empty falls back to `REQUIRED` — the strict reading, so a repository that
# never set this gets the widest gate rather than a silently narrower one. There
# is deliberately no emptiness check: unlike `REQUIRED`, an empty list here is
# not a misconfiguration, it is the default.
mapfile -t BASE_HEALTH < <(printf '%s\n' "${BASE_HEALTH_CHECKS:-}" | sed 's/[[:space:]]*$//' | grep -v '^$' || true)
if [ "${#BASE_HEALTH[@]}" -eq 0 ]; then
  BASE_HEALTH=("${REQUIRED[@]}")
fi

# THE AUTOMATED REVIEWERS THIS LANE WAITS FOR, BY LOGIN.
#
# Empty — the default — means the gate is not armed and the lane behaves exactly
# as it did before it existed. A repository arms it by naming the bots whose
# review it wants to land BEFORE the merge, in practice
# `copilot-pull-request-reviewer[bot]`.
#
# NAME ONLY A REVIEWER THAT CAN ANSWER. This is what the gate EXPECTS, so a
# login that never answers is a permanent shortfall and every merge carries the
# UNREVIEWED annotation — which then means nothing, on the merges where it
# would have meant something.
#
# The reason there is anything to wait for: this fleet stopped paying for a
# Codex review of a red pull request, so the review is now requested at the
# moment CI goes green — which is the same `workflow_run` that dispatches this
# lane. Without the gate the lane merges while the reviewer is still reading.
#
# Trimmed at BOTH ends. A block scalar in a caller is indented, and a login with
# a leading space matches no review and no comment — so the gate would hold
# every green pull request for the full grace and then merge it with the warning
# that means "the reviewer is down". An indentation typo must not be able to
# produce that.
mapfile -t REVIEW_BOTS < <(printf '%s\n' "${REVIEW_BOTS_INPUT:-}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' || true)

# HOW LONG A GREEN PULL REQUEST WAITS FOR THEM.
#
# Ten minutes, which is longer than either reviewer takes on this fleet (Codex
# 2-4 minutes from the request, Copilot under one) and short enough that a
# vendor outage costs one wait rather than a morning. Past it the lane merges
# and SAYS it merged unreviewed — see `lane_review_gate` for why this is the one
# gate here that fails open.
REVIEW_GRACE="${REVIEW_GRACE:-600}"

# HOW LONG THE LANE WAITS FOR A TIP TO ANSWER FOR ITSELF BEFORE GIVING UP ON IT.
#
# On an armed base the lane merges only onto a tip whose base-health checks have
# reported green. That wait needs a ceiling: the job answering the question is
# keyed to supersede its own runs — the only shape that answers for the CURRENT
# tip — so on a busy base it is routinely cancelled before it reports, and an
# unbounded wait would stall the lane hardest exactly where it merges most.
# Past this, the lane proceeds with a warning under the original fail-open rule.
#
# Fifteen minutes is comfortably longer than the post-merge jobs on the fleet
# (two to six minutes) and comfortably shorter than a working morning. Whether
# it is right for a repository is answerable from its own logs: a lane that
# warns about proceeding unvouched on every pass has a health job that never
# finishes, which is a fault to fix rather than a number to raise.
BASE_HEALTH_GRACE="${BASE_HEALTH_GRACE:-900}"

# HOW OLD AN ANSWER MAY BE AND STILL VOUCH FOR A TIP THAT HAS NOT ANSWERED YET.
# Zero — the default, and every repository on the fleet until one opts in —
# means only the tip's OWN answer counts, which is the rule the gate shipped
# with and the strictest reading of it.
#
# WHY THE STRICT READING IS NOT ALWAYS REACHABLE, WHICH IS THE WHOLE POINT.
#
# The grace above bounds the wait for ONE tip. It does not bound the wait, and
# on a base that moves faster than its health job answers, nothing does: the
# clock is keyed to the tip's commit date, so every merge that lands restarts
# it from zero. Each individual wait expires correctly; the sequence never
# does. That is a livelock rather than a slow gate, and it is silent — the pass
# halts before it classifies anything, so the run reports `0 action(s)` with no
# `merge:ready` line above it and looks exactly like an idle, healthy lane.
#
# Measured on IntegrateIT, 2026-08-26: `main-health` took 6-14 minutes against a
# `main` advancing every 2-16, so the tip was replaced before its answer landed
# on essentially every commit for a whole working day. The lane merged nothing;
# the backlog was merged by hand; the hand-merging is what kept `main` moving.
# That repository's own health workflow says in its header that the answer it
# lands is "a sha or two behind while the drain is in flight" — the two designs
# contradict each other, and this is the number that reconciles them.
#
# WHAT A NON-ZERO VALUE ACTUALLY RELAXES, said narrowly. The gate asks "is the
# base broken right now". An answer on an ancestor from four minutes ago
# answers that about as well as an answer on the tip, and it is strictly more
# information than the fallback it replaces — which is to merge unvouched, on
# no answer at all, once the grace runs out. The window is consulted ONLY when
# the tip reads `unanswered`; a tip that has answered red still halts the pass,
# and an ancestor inside the window that answered red halts it too rather than
# being walked past in search of an older green one.
#
# WHAT IT DOES NOT RELAX. It is unusable for the rest of a run in which the
# lane has merged anything (`LANE_MERGED_THIS_RUN`). The gate's other job is to
# stop a batch piling onto a tip THE LANE ITSELF just created and nothing has
# vouched for — two branches green alone and broken together, which is the
# Apigee-Portal incident the batch gate was added for. An ancestor's answer
# predates that merge by definition, so it is not allowed to speak for it.
#
# STILL OPT-IN, DECIDED AGAIN 2026-11-05 (#1705). A fleet default of 1800 was
# considered and refused: on a quiet base the tip's own answer arrives inside
# the grace, and that wait is what catches two pull requests green alone and
# broken together. The window would merge on an ancestor's answer instead. It
# earns its keep only where the tip never answers in time, and those bases set
# it. The hop cap below is different: a cost cap only, so its default could
# change for everyone.
BASE_HEALTH_MAX_STALENESS="${BASE_HEALTH_MAX_STALENESS:-0}"

# How far back the window will walk, whatever the clock allows. Each ancestor
# costs two paginated check reads, so an unbounded walk on a base nothing has
# answered for in an hour would spend a pass reading commits to conclude what
# the age test concludes for free. Five is comfortably past the "a sha or two
# behind" the window exists to bridge.
#
# FIVE IS TOO FEW FOR A BASE THAT MERGES FASTER THAN ITS HEALTH JOB ANSWERS
# (#1668). When the push CI of the base runs one tip at a time (a concurrency
# group that keeps one pending run) and takes ~15 minutes while the lane merges
# ~40 an hour, the newest green answer is routinely 8-12 commits back, the walk
# stops at five, and the lane halts on a base that answered green minutes ago.
# Capped at 50 because the history read is one unpaginated page (`per_page` =
# hops + 1, at most 100) and each hop may cost two check reads.
#
# FIFTY BY DEFAULT SINCE 2026-11-05, SO THE CLOCK IS THE BOUND THAT BINDS
# (#1705). The age test is the honest bound; the hop cap is only a cost cap,
# and at 5 (then 15 on entity-platform) it ended the walk first: that base's
# push CI took ~23 minutes while the lane merged ~45 an hour, so the newest
# green answer was ~20 commits back and the lane halted for ~15 minutes every
# cycle with green pull requests waiting. Every repository that merges faster
# than its health job answers would have had to rediscover its own number. The
# cost is bounded by the clock anyway: a walk reads only the commits of the
# last `BASE_HEALTH_MAX_STALENESS` seconds, stops at the first answer, runs
# only while the tip is unanswered, and never after the run has merged. Measured 2026-11-05 on the fleet's one merge App
# installation: ~900 of 5550 calls used per hour, and the deeper walk adds ~600.
BASE_HEALTH_MAX_HOPS="${BASE_HEALTH_MAX_HOPS:-50}"
if ! [[ "$BASE_HEALTH_MAX_HOPS" =~ ^[0-9]+$ ]] || [ "$BASE_HEALTH_MAX_HOPS" -lt 1 ] || [ "$BASE_HEALTH_MAX_HOPS" -gt 50 ]; then
  echo "lane: base-health-max-hops is '$BASE_HEALTH_MAX_HOPS', which is not a whole number from 1 to 50" >&2
  exit 1
fi

# HOW MANY MERGES ONE GREEN BASE-HEALTH ANSWER MAY CARRY (`merges-per-verdict`).
#
# 1, the default, is the gate as it always was: every merge waits for the tip
# it lands on to answer green. Above 1, a tip that has NOT answered is still
# merged onto while the newest green answer below it is fewer than N commits
# back — so one green answer carries at most N merges, and the next waits for a
# real answer again. The count is read from the base's history every time
# (`lane_verdict_share`), never kept in the run, so two lane runs share one
# allowance instead of each spending their own. A RED answer on the tip or on
# any commit between it and that green answer halts exactly as before.
#
# IntegrateIT, 2026-12-15: one merge per `main-health` answer capped the lane at
# ~15 merges an hour while ~12 an hour turned green, and the median green PR
# waited 5.5 minutes for its turn. The cost is the bound: N pull requests green
# alone can land before an answer that says they are red together, so a red
# answer has up to N suspects instead of one. Capped at 10.
MERGES_PER_VERDICT="${MERGES_PER_VERDICT:-1}"
if ! [[ "$MERGES_PER_VERDICT" =~ ^[0-9]+$ ]] || [ "$((10#$MERGES_PER_VERDICT))" -lt 1 ] || [ "$((10#$MERGES_PER_VERDICT))" -gt 10 ]; then
  echo "lane: merges-per-verdict is '$MERGES_PER_VERDICT', which is not a whole number from 1 to 10" >&2
  exit 1
fi
MERGES_PER_VERDICT="$((10#$MERGES_PER_VERDICT))"

# A SHORT CLOCK IS WAITED OUT IN THE RUN, BECAUSE NO EVENT FIRES WHEN IT CLEARS
# (#1402). The review grace and the base-health grace both end on a clock. A
# reviewer or a health job that answers wakes the lane, and one that stays
# silent does not, so a run that ended on that hold left a green pull request
# for the daily backstop. See `lane_clock_wait`.
#
# Three minutes covers the 60-second review grace the fleet runs with, and the
# tail of a base-health grace, with room to spare. It stays well inside the
# default ten-minute pass budget, whose read after the wait also has to fit.
# Three waits a run bounds the reads they cost in the merge App's shared quota.
# Constants, not inputs: waiting fits inside the pass budget by construction,
# which is the knob a repository already has.
CLOCK_WAIT_CAP=180
CLOCK_WAIT_MAX=3
# The epoch at which the earliest clock-held pull request of the CURRENT pass
# clears, from `lane_clock_earliest`. Reset at the top of every pass.
LANE_CLOCK_CLEARS_AT=''
# How long the last pass that WALKED the open list took, and the least any read
# after a wait is budgeted to cost. A pass the base-health gate halts walks
# nothing, so its own duration says nothing about the read after the wait. See
# `lane_walk_estimate`.
LANE_LAST_WALK_SECONDS=''
CLOCK_WALK_FLOOR=30
# Heads this RUN has already found settled red — every required check finished,
# one failed — keyed by pull request number, holding `sha|pass|green|verdict`.
# A later pass of the same run does not read such a head again while the list
# still shows that sha. Never written anywhere, so it ends with the run. See
# `lane_settled_red` and the walk in `one_pass`.
declare -A LANE_SETTLED=()
# The head sha a pin-bump waiver was granted for, keyed by pull request number,
# so the fresh read before the merge call (`lane_premerge_verdict`, #1514) waives
# the label for that head only. Ends with the run, like the map above.
declare -A LANE_LABEL_WAIVED=()
LANE_PASS_NO=0

# HOW LONG A LATER, UNFINISHED SUITE OF THE SAME APP MAY HOLD A REQUIRED CHECK
# THAT IS OTHERWISE GREEN.
#
# `check_counts` downgrades a surviving `success` to `pending` while the app
# that posted it has a check_suite created AFTER the authoritative one for that
# name and not yet `completed` — the hold that keeps #955 fixed
# (Telnet-Emulation PR #1354: the ruleset called the required context
# `expected`, the lane called it green, GitHub refused the merge with a 405).
# Read the hold's own block inside `check_counts` before touching this number.
#
# THE HOLD HAD NO CEILING, AND THAT IS #963. A suite that sticks non-`completed`
# forever — GitHub's behaviour for a workflow whose trigger never schedules a
# job — holds EVERY required name of that app `pending` for as long as the sha
# lives, while the ruleset itself is satisfied the whole time. It has not been
# observed here: the permanently-`queued` suites on this fleet
# (`google-cloud-build`, `google-cloud-developer-connect`, `claude`) all belong
# to OTHER apps, which the hold never consults. But nothing in the read makes
# it impossible, and an unbounded hold is a wedged repository rather than a
# slow one.
#
# ONE HOUR, AND DELIBERATELY NOT TIGHT. The hold is the only thing standing
# between the lane and a 405, so the bound is sized against the slowest HONEST
# queue-to-post latency MEASURED on this fleet rather than the typical one.
# Three figures set the floor: scale-from-zero warm-up is two to four minutes
# and `DEMAND_GRACE` allows fifteen (`docs/fleet-audit.md`); no job here is
# given a `timeout-minutes` above thirty; and the worst real wait on record is
# a required job that sat queued for THIRTY-ONE MINUTES because a workflow
# hardcoded the CI pool's labels, for sixty-five seconds of work
# (`docs/ci-merge-queue-baseline.md`, `docs/merge-queue-stall-recovery.md`).
# An hour is roughly twice that worst documented wait and above every other
# figure, which is the margin wanted here. What the non-zero
# default costs, said plainly: a suite that genuinely needs more than an hour
# to post its first occurrence of a required name gets its predecessor's green
# trusted, and the lane may take one 405 — loud, logged, and retried on the
# next pass — where today it would have waited. That is the trade #963 asks
# for, and unlike `BASE_HEALTH_MAX_STALENESS` it arrives at every consumer when
# `v5` moves, which is why it is bounded high rather than opted into.
#
# `0` IS THE OPT-OUT, NOT THE DEFAULT. It restores the unbounded hold, for a
# repository that would rather wedge than risk the 405.
NEWER_INCOMPLETE_MAX_STALENESS="${NEWER_INCOMPLETE_MAX_STALENESS:-3600}"

# Whether anything answers for the base tip at all, decided once per pass and
# read by `lane_base_is_vouched`. Empty means inert, which is the whole fleet
# minus the repositories that have been armed.
LANE_BASE_ARMED=''

# Set the first time this RUN merges anything, and never cleared. It closes the
# staleness window for the remainder of the run — see `BASE_HEALTH_MAX_STALENESS`
# for why an answer older than the lane's own merge must not vouch for it. The
# run loop starts the next pass immediately, so a guard held only inside the
# batch would be undone by the iteration around it.
LANE_MERGED_THIS_RUN=''

# The tested-tip exception (`lane_tested_tip`). LANE_TIP_UNVOUCHED is the
# verdict of the tip a pass started on when it is armed, silent and the pass
# still reads the queue; empty otherwise. LANE_VOUCH_RED is set by
# `lane_base_is_vouched` when its refusal was a RED answer, never passable.
LANE_TIP_UNVOUCHED=''
LANE_VOUCH_RED=''

# THE VOUCH CHAIN, for this run only — never persisted; the next run re-reads
# everything. Tip sha -> depth: 0 a tip whose base-health checks answered GREEN
# in this run, k>0 a tip created by the k-th consecutive vouched merge on top of
# one. Empty for every tip while `merged-result-vouch-max` is 0.
declare -A LANE_TIP_DEPTH=()
# `<k>/<N> on <green sha>` when the last `lane_base_is_vouched` let the tip
# through on a shared green answer (`merges-per-verdict`), empty otherwise.
# Printed by the merge it enables, then cleared.
LANE_VERDICT_SHARE=''
# The merged-result check's facts for the candidate about to merge,
# `<num> <sha> <rc> <tip> <tree>`, set by `lane_merged_result_guard` only when
# the check actually ran, and cleared at its start.
LANE_MRC_LAST=''

echo "lane: base=$LANE_BASE required=${#REQUIRED[@]} budget=${BUDGET}s pass-budget=${PASS_BUDGET}s max-actions=$MAX_ACTIONS dry-run=$DRY_RUN"
if [ -n "$NUMBERED_PATHS" ]; then
  echo "lane: numbered-file hold ON for: $(printf '%s' "$NUMBERED_PATHS" | tr '\n' ' ')"
fi
if [ -n "${MERGED_RESULT_CHECK//[[:space:]]/}" ]; then
  echo "lane: merged-result check ON (mode=$MERGED_RESULT_MODE, timeout=${MERGED_RESULT_TIMEOUT}s, image=${MERGED_RESULT_IMAGE:-UNSET}) — runs only for a candidate whose base moved since its CI, and only on a base that does not require up-to-date branches"
  if [ "$MERGED_RESULT_BATCH_MAX" -gt 1 ]; then
    echo "lane: merged-result batch ON — one check covers up to $MERGED_RESULT_BATCH_MAX candidates stacked on the tip, bisected on red; ${MERGED_RESULT_STATE_FILE:+a bisection that does not fit is resumed next run}${MERGED_RESULT_STATE_FILE:-no state file, so a bisection that does not fit starts over next run}"
  fi
  if [ "${#MERGED_RESULT_ENV_PASS[@]}" -gt 0 ]; then
    echo "lane: merged-result container is also handed (by name): ${MERGED_RESULT_ENV_PASS[*]}"
  fi
fi
if [ "$MERGED_RESULT_VOUCH_MAX" -gt 0 ]; then
  if [ -z "${MERGED_RESULT_CHECK//[[:space:]]/}" ] || [ "$MERGED_RESULT_MODE" != enforce ]; then
    echo "::warning::lane: merged-result-vouch-max is $MERGED_RESULT_VOUCH_MAX, but only a merged-result check in enforce mode can vouch — nothing will be vouched in this run"
  else
    echo "lane: merged-result vouch ON — up to $MERGED_RESULT_VOUCH_MAX consecutive merges whose check was green on their exact merged tree need no base-health answer before the next; base health still runs behind, and a red answer still halts"
  fi
fi
if [ "$MERGES_PER_VERDICT" -gt 1 ]; then
  echo "lane: merges-per-verdict is $MERGES_PER_VERDICT — one green base-health answer carries up to $MERGES_PER_VERDICT merges, counted from the base's history; a red answer still halts"
fi
for c in "${REQUIRED[@]}"; do echo "lane: requires '$c'"; done

# ---------------------------------------------------------------------------
# HOW LONG THIS RUN WAITED BEFORE IT COULD START (#1510).
#
# Everything the lane prints is about what it did once it was running. The time
# between a green check and the merge also holds two waits that happen BEFORE
# the first line: for the `merge-lane-<base>` lock another run of the lane was
# holding, and for a runner. Reading those used to take the Actions page of the
# run beside this log; now it is one line in it.
#
# WHERE THE FIGURES COME FROM. The run attempt's `run_started_at` is when the
# triggering event produced this run (for a `workflow_run` trigger, the moment
# the CI run finished). This job's `started_at` is when a runner took it, which
# is after BOTH waits. The Actions API publishes no instant for the lock being
# acquired — a job behind it has a `created_at` and nothing else until a runner
# has it — so the two are reported as ONE figure and the line says so, rather
# than splitting it by a guess. The seconds from `started_at` to this line are
# the job's own setup: checkout, the CLI, the token.
#
# THE JOB IS FOUND BY ITS RUNNER. In a `workflow_call` the job's display name
# is the caller's to choose, and the caller's other jobs may be running beside
# this one, so "the job in progress on the runner this process is on" is the
# only description that is true in every repository.
#
# NOTHING DEPENDS ON THIS, AND IT CANNOT COST THE RUN. Outside Actions there is
# no run to ask about and nothing is read. Each of the two reads is bounded
# where `timeout` exists, a read that fails or returns something that is not a
# time prints one line saying it could not be read, and the lane goes on. Both
# are counted against this run like every other read. They need the merge App's
# 'Actions: read', which the check_suite lineage read already asks for.
# ---------------------------------------------------------------------------
lane_report_wait() {
  [ -n "${GITHUB_RUN_ID:-}" ] || return 0
  local base triggered='' jobs='' started='' name at t0='' t1='' t2 bounded=(env)
  base="repos/$R/actions/runs/$GITHUB_RUN_ID/attempts/${GITHUB_RUN_ATTEMPT:-1}"
  # `env`, not the `gh` function above: `timeout` runs a program, not a function.
  if command -v timeout >/dev/null 2>&1; then bounded=(timeout 10); fi
  printf . >>"$LANE_CALLS"
  triggered="$("${bounded[@]}" gh api "$base" --jq '.run_started_at // empty' 2>/dev/null)" || triggered=''
  printf . >>"$LANE_CALLS"
  jobs="$("${bounded[@]}" gh api "$base/jobs?per_page=100" \
    --jq '.jobs[] | select(.status == "in_progress") | [.runner_name // "", .started_at // ""] | @tsv' 2>/dev/null)" || jobs=''
  while IFS=$'\t' read -r name at; do
    if [ -n "$at" ] && [ "$name" = "${RUNNER_NAME:-}" ]; then
      started="$at"
      break
    fi
  done <<<"$jobs"
  if [[ "$triggered" =~ ^[0-9T:Z.+-]+$ ]] && [[ "$started" =~ ^[0-9T:Z.+-]+$ ]]; then
    t0="$(date -u -d "$triggered" +%s 2>/dev/null)" || t0=''
    t1="$(date -u -d "$started" +%s 2>/dev/null)" || t1=''
  fi
  t2="$(date -u +%s)"
  if [[ "$t0" =~ ^[0-9]+$ ]] && [[ "$t1" =~ ^[0-9]+$ ]] && [ "$t1" -ge "$t0" ] && [ "$t2" -ge "$t1" ]; then
    echo "lane: this run waited $((t1 - t0))s for the 'merge-lane-$LANE_BASE' lock and a runner — triggered $triggered (${GITHUB_EVENT_NAME:-unknown event}), on a runner $started — and then spent $((t2 - t1))s on job setup before this line. GitHub reports the lock and the runner as one wait."
  else
    echo "lane: could not read how long this run waited for its runner and the 'merge-lane-$LANE_BASE' lock (run attempt started '${triggered:-unread}', this job started '${started:-unread}') — nothing depends on it, the lane goes on"
  fi
  return 0
}

now="$(date -u +%s)"
# The walking clock, set ONCE for the whole run and never refreshed. `now` above
# is re-read after every action because the verdicts have to describe the world
# as it is; this one is what the run is measured against, and a deadline that
# reset itself after each merge would be no deadline at all.
LANE_STARTED="$now"
# After the clock is set, so the seconds these two reads take are inside the
# pass budget rather than added to it.
lane_report_wait || true

# ---------------------------------------------------------------------------
# check_counts <sha> — how the required checks stand on exactly this commit.
#
# Prints "green missing failed pending activity". `activity` is the epoch of the
# newest thing that happened to this commit's checks — a check-run started or
# finished, a status updated, a check_suite created — or `-` when nothing ever
# did. It is the in-flight clock: see "THE IN-FLIGHT CLOCK" where the walk reads
# it. Read from the same three answers as the counts, so it costs no call.
#
# Both surfaces are read. GitHub Actions reports check-runs, but a required
# context can equally be a legacy commit STATUS, and a lane that only knew about
# check-runs would count a green status as missing and never merge. Mergify's
# `check-success` matched either, so matching either is what keeps the migrated
# conditions meaning the same thing.
#
# A name that appears more than once — a re-run, or a matrix leg sharing a name
# — is resolved to its NEWEST occurrence, because that is the one the pull
# request displays and the one a human means by "it is green now".
#
# THAT RESOLUTION IS NOT ENOUGH ON ITS OWN, AND A `success` GETS ONE MORE
# CHECK. "Newest occurrence across every check_suite for the sha" is not the
# same question GitHub's ruleset asks — it asks the CURRENT lineage for THAT
# CHECK — and a re-dispatch (`workflow_dispatch`, or a `pull_request` rerun)
# leaves a superseded suite's occurrence sitting in the stream with its own
# timestamp. Measured twice on Telnet-Emulation: PR #1354 attempted a merge
# while the newest suite for the app had not yet posted the required check at
# all (a 405, "is expected"); PR #1582 attempted one while the newest suite
# HAD posted it, as a FAILURE, over an older suite's stale success.
#
# THE AUTHORITY KEY IS (APP, CHECK NAME), NOT APP. One app contributes MANY
# CONCURRENT suites to one sha — one per workflow file, on the first push, not
# only on a rerun — so "the newest suite for the app" is not a lineage at all.
# See the block below `check_counts` fetches the suites for, which carries the
# measurement that killed the per-app version. Nothing that was already
# non-green is touched by this: only `success` can be downgraded, never the
# reverse, which is what keeps this change strictly stricter than what it
# replaces.
# ---------------------------------------------------------------------------
# `--paginate` on both, and it is not defensive padding. A commit in this
# repository already carries more than twenty check-runs and the shard count
# only grows; past a hundred, an unpaginated read silently returns the first
# page, a required check that fell off the end is counted ABSENT, and the lane
# stops merging a pull request that is in fact green. The retiring
# `mergify-nudge` documents the same truncation for the same endpoint.
check_counts() {
  local sha="$1"
  local runs statuses suites suites_json all name_auth auth_filtered activity

  # `|| true` DOES NOT MEAN "NO DATA". `gh api` writes the error BODY to
  # STDOUT on a non-2xx, so a swallowed failure does not leave the stream
  # empty — it leaves one more JSON object in it, with no `.name`. `group_by`
  # then produces a null key, `map({(.name): .state})` dies on "Object keys
  # must be strings", `all` comes back EMPTY, and every required check
  # resolves to the empty string: not `success`, not `pending`, not `absent`,
  # so the `*)` arm below counts all of them FAILED.
  #
  # Measured live on 2026-08-25 against an App token that did not hold
  # `Commit statuses: read`: two check-runs, both `success`, reported as
  # `skip:red failed=2` with `0/2` green, in six repositories at once. The
  # lane was not merging anything and every surface said the pull request was
  # red. So the exit status is kept, and a failed read never joins the stream.
  #
  # EVERY DIAGNOSTIC BELOW GOES TO STDERR. This function's stdout IS its return
  # value — `counts="$(check_counts "$sha")"` — so a log line written to stdout
  # would be read as the counts, which is the same class of mistake the rest of
  # this comment is about.
  # A read that fails names its cause first when it is a quota refusal or a
  # server error (#1425), and says "blind" only when it is neither.
  local surface_err surface_cause
  surface_err="$(mktemp)"
  if ! runs="$(gh api --paginate "repos/$R/commits/$sha/check-runs?per_page=100" \
    --jq '.check_runs[] | {name: .name, state: (if .status != "completed" then "pending" else (.conclusion // "pending") end), at: (.completed_at // .started_at // ""), origin: "run", app: ((.app.slug // .app.id // "unknown") | tostring), suite: (.check_suite.id // -1)}' 2>"$surface_err")"; then
    if surface_cause="$(lane_read_cause "$surface_err" "$LANE_QUOTA")"; then
      echo "lane: cannot read the check-runs of $sha — $surface_cause" >&2
    else
      echo "lane: cannot read the check-runs of $sha — the lane is blind, not idle" >&2
    fi
    rm -f "$surface_err"
    LANE_FATAL=1
    echo "0 ${#REQUIRED[@]} 0 0"
    return
  fi

  # WHICH check_suite IS THE ONE GITHUB'S RULESET ACTUALLY EVALUATES.
  #
  # A re-dispatch (`workflow_dispatch`, or a `pull_request` rerun) creates a
  # BRAND NEW check_suite on the same sha rather than updating the old one, and
  # the ruleset asks the CURRENT suite — not every suite that ever existed —
  # whether a required context passed. `check-runs` on its own cannot tell a
  # suite apart from its predecessor: two occurrences of "CI summary (rollup)"
  # look identical except for which `check_suite.id` posted them. So the suite
  # list is read separately, for the `created_at` and `status` that `check-runs`
  # does not carry, and the correlation is made below.
  #
  # WHAT THIS LIST IS *NOT* USED FOR IS "the newest suite of each app". A single
  # push creates several concurrent suites for the SAME app, one per workflow
  # file, so that rule makes one workflow's suite speak for another workflow's
  # checks and deletes them. The measurement is in the block that builds
  # `name_auth`; it is why the key is (app, name).
  #
  # It is also not "prefer the suite for this trigger event": two suites from
  # the SAME app (`github-actions`, one `pull_request`, one `workflow_dispatch`)
  # on the same sha is the exact shape measured on Telnet-Emulation PR #1582 —
  # the `workflow_dispatch` suite was created after and reported after, and
  # posted a FAILURE the `pull_request` suite's stale success would otherwise
  # have buried.
  #
  # `--paginate`, same reason as check-runs: this repository's commits carry
  # more than a handful of suites (CI plus every bot integration), and a
  # first-page-only read is the exact defect `check-runs` was already fixed
  # for.
  if ! suites="$(gh api --paginate "repos/$R/commits/$sha/check-suites?per_page=100" \
    --jq '.check_suites[] | {id: .id, app: ((.app.slug // .app.id // "unknown") | tostring), status: .status, created_at: (.created_at // "")}' 2>"$surface_err")"; then
    if surface_cause="$(lane_read_cause "$surface_err" "$LANE_QUOTA")"; then
      echo "lane: cannot read the check-suites of $sha — $surface_cause" >&2
    else
      echo "lane: cannot read the check-suites of $sha — the lane is blind, not idle" >&2
    fi
    rm -f "$surface_err"
    LANE_FATAL=1
    echo "0 ${#REQUIRED[@]} 0 0"
    return
  fi
  rm -f "$surface_err"

  # PER (APP, CHECK NAME). NOT PER APP — THAT WAS MEASURED WRONG.
  #
  # GitHub creates CONCURRENT SIBLING check_suites for the same app on a single
  # push, one per workflow file, and not only on a rerun. Measured on this
  # change's own first head sha, `afc45a0`: app `github-actions` had THREE
  # suites created five seconds apart, ALL THREE of this repository's required
  # checks sitting in the OLDEST of them, and one unrelated run in each of the
  # two newer ones. "Newest suite per app" therefore made the Copilot-trigger
  # suite authoritative for everything, every required check resolved to
  # ABSENT, and the lane skipped `missing-required` for as long as that sha
  # lived with nothing anywhere red. That is strictly worse than the 405 this
  # function exists to stop, so the authority key is narrower:
  #
  # For a check NAME, the authoritative answer comes from the newest-by-
  # `created_at` suite OF THAT APP THAT ACTUALLY POSTED A RUN OF THAT NAME. A
  # newer suite's `failure` still overrides an older suite's stale `success`
  # for the SAME name (PR #1582), while a sibling suite that never posts the
  # name can no longer delete it.
  #
  # `newer_incomplete` IS THE OTHER HALF, AND IT IS WHAT KEEPS #955 FIXED. In
  # that shape the app's newest suite had not posted the required name AT ALL
  # yet, so per-name authority on its own would hand the verdict straight back
  # to the older suite's stale `success` — the exact 405. So each entry also
  # records whether the app has a suite CREATED AFTER the authoritative one
  # that is not `completed`: one that may still post this name. That holds the
  # name as `pending` — wait, retry — instead of trusting the green. It does not
  # wedge the way the per-app version did: the hold lifts by itself once the
  # app's own suites are all `completed`, and a suite of ANOTHER app (this sha's
  # `google-cloud-build`, `claude`, ... observed permanently `queued`) is never
  # consulted for a name it never posted.
  #
  # THE RESIDUAL RISK IS NOW BOUNDED RATHER THAN MERELY NAMED (#963). A suite
  # of the SAME app that sticks non-`completed` forever would otherwise hold
  # that app's names `pending` for as long as the sha lives, with the ruleset
  # satisfied the whole time. `NEWER_INCOMPLETE_MAX_STALENESS` is the ceiling on
  # that, and the entry carries the two fields the escape needs to apply it:
  # `newer_id` and `newer_at`, the identity and creation time of the holding
  # suite the bound is measured against.
  #
  # THE BOUND IS ON THE AGE OF THE HOLDING SUITE, NOT ON THE LANE'S OWN WAIT,
  # SO THE FIELDS DESCRIBE THE NEWEST HOLDER AND NOT THE OLDEST. The intuitive
  # reading — expire once the hold has lasted long enough — is the wrong one
  # here. The hold exists because some later suite MIGHT STILL POST the name,
  # and a suite created thirty seconds ago genuinely deserves the wait however
  # long an older sibling has been stuck. So the question is "has EVERY suite
  # that could still post this name had its chance", which is answered by the
  # NEWEST of them: bound the oldest instead and a brand-new suite is walked
  # past the moment one ancient sibling crosses the line, which is #955 again
  # with a timer on it.
  #
  # A HOLDER WITH NO `created_at` MAKES THE AGE UNKNOWN, AND UNKNOWN IS NOT
  # OLD. The read can return an empty timestamp — the arm above exists for it —
  # and treating that as infinitely old would expire the hold on the suite the
  # lane knows LEAST about, which is the unsafe direction: a failed or partial
  # read would start trusting stale greens. So an undated holder wins the
  # `newer_at` slot outright with `""`, the escape declines to compute an age,
  # and the hold stands until that suite either completes or comes back dated.
  #
  # THE HOLD ORDERS SUITES THE SAME WAY THE AUTHORITY DOES, on
  # `[created_at, id]` and not on `created_at` alone. Same-second sibling suites
  # are the NORM on this fleet, not an edge case — this change's own head has
  # two `github-actions` suites at the same second, and a Telnet-Emulation head
  # was measured with five inside one second. Comparing the timestamp string by
  # itself means a later suite created in the SAME second never holds anything,
  # and the #955 stale green is trusted again; it also means a suite whose
  # `created_at` came back empty never holds, because `"" > "2026-..."` is
  # false. Comparing the PAIR fixes the same-second case, because the suite id
  # increases monotonically and so breaks the tie in creation order.
  #
  # IT DOES NOT FIX THE EMPTY-TIMESTAMP CASE, because a pair comparison decides
  # on its first element and `"" < "2026-..."` whatever follows it. That case
  # needs its own arm, and it gets the id ordering on its own: a suite the read
  # could not place in time is placed by its id, which for one app is the same
  # order. It is not widened to "any suite with no timestamp holds" — an OLDER
  # incomplete suite is still not a reason to distrust a green.
  #
  # EVERY `sort_by` CARRIES THE FULL GROUPING KEY. jq's `group_by` sorts
  # internally, so a partial sort happens to work; depending on that is an
  # implicit contract, and the suite id is there as the tie-break so two suites
  # created in the same second resolve the same way on every run. It is sorted
  # AS A NUMBER: GitHub's suite ids increase monotonically, so a lexicographic
  # tie-break would put `1000000000` before `999999999` and hand the tie to the
  # EARLIER suite — backwards from the intent.
  suites_json="$(printf '%s\n' "$suites" \
    | jq -s '[.[] | select(type == "object" and (.app | type) == "string")]')"

  # A HOLDER MUST BE ABLE TO POST THE NAME, WHICH MEANS THE SAME WORKFLOW (#967).
  #
  # "A later unfinished suite of the same app" was the whole test, and for
  # `github-actions` that is nearly every commit: GitHub creates one suite PER
  # WORKFLOW FILE on a push, all in the same second, and a suite for workflow A
  # can never post a check-run that workflow B's job emits. Measured on
  # IntegrateIT 2026-09-27, tip `db03f376`: `main-health` completed `success` in
  # suite 98370149347, and the lane read it `pending` for as long as the SAME
  # push's `pr-check` suite (98370150479, created the same second, one id later)
  # was still running and four Dependabot update suites sat `queued` — so the
  # base-health gate reported `unanswered` on a tip that had answered green,
  # and every merge waited out the grace clock instead of the health job.
  #
  # #955, the case the hold exists for, is a RE-DISPATCH of the same workflow:
  # a new suite of the SAME workflow that has not posted the name yet. That is
  # still held. `$wf` maps a suite id to the id of the Actions workflow behind
  # it, read from `actions/runs` only when some name is actually held (below);
  # a suite it does not know — another app's, or one the read did not return —
  # is not excluded, so an unknown lineage keeps the hold exactly as before.
  local auth_prog wf_json='{}' ev_json='{}' wf_runs
  # shellcheck disable=SC2016  # A jq program: `$suites`, `$wf` and `$w` are jq variables, not shell ones.
  auth_prog='($suites | map({key: (.id | tostring), value: .}) | from_entries) as $smap
       | [ .[]
           | select(type == "object" and (.name | type) == "string")
           | select($smap[(.suite | tostring)] != null)
           | {name: .name, app: .app, suite: .suite,
              created_at: ($smap[(.suite | tostring)].created_at // ""),
              status: ($smap[(.suite | tostring)].status // "")} ]
       | sort_by([.app, .name, .created_at, .suite])
       | group_by([.app, .name])
       | map(.[-1])
       | map(. as $w
             | ($wf[($w.suite | tostring)]) as $w_wf
             | ($ev[($w.suite | tostring)]) as $w_ev
             | ($suites
                | map(select(.app == $w.app
                             and .status != "completed"
                             and .id != $w.suite
                             and ($w_wf == null
                                  or $wf[(.id | tostring)] == null
                                  or $wf[(.id | tostring)] == $w_wf)
                             and (([.created_at, .id]
                                   > [$w.created_at, $w.suite])
                                  or (.created_at == ""
                                      and .id > $w.suite)
                                  or ($w_ev != null and $w_ev != "pull_request"
                                      and $ev[(.id | tostring)] == "pull_request"
                                      and $w_wf != null
                                      and $wf[(.id | tostring)] == $w_wf))))) as $holders
             | ($suites
                | any(.app == $w.app and .status != "completed"
                      and .id != $w.suite)) as $any_incomplete
             | ($holders | map(select(.created_at == "")) | sort_by(.id)) as $undated
             | {($w.app): {($w.name):
                 {id: $w.suite, status: $w.status,
                  newer_incomplete: (($holders | length) > 0),
                  any_incomplete: $any_incomplete,
                  newer_id: (if ($undated | length) > 0 then $undated[-1].id
                             elif ($holders | length) > 0
                             then ($holders | sort_by([.created_at, .id]) | .[-1].id)
                             else 0 end),
                  newer_at: (if ($undated | length) > 0 then ""
                             elif ($holders | length) > 0
                             then ($holders | sort_by([.created_at, .id]) | .[-1].created_at)
                             else "" end)}}})
       | reduce .[] as $e ({}; . * $e)'
  name_auth="$(printf '%s\n' "$runs" \
    | jq -s --argjson suites "$suites_json" --argjson wf "$wf_json" --argjson ev "$ev_json" "$auth_prog")"

  # ONLY WHEN SOMETHING IS HELD. The workflow lineage is one more paginated read,
  # and on the common sha — nothing of the app still running after the suite
  # that answered — it could not change a single verdict, so it is not paid for.
  # A failed read keeps `{}`, which is the hold exactly as it stood before this
  # existed: the unsafe direction here is trusting a green, never holding one.
  #
  # IT IS PAID FOR WHEN ANY OTHER SUITE OF THE APP IS UNFINISHED, NOT ONLY A
  # LATER ONE (#1542). The ruleset answers a required name from the
  # `pull_request` run of the workflow, never from a `workflow_dispatch` run of
  # it (the `is failing` arm of `lane_report_refusal` measured the same rule
  # from the other side). So a `pull_request` suite that is still queued holds a
  # dispatch run's green even when it was created FIRST — measured on
  # IntegrateIT #25376: run 38113696576 (pull_request, created 05:06:02) sat
  # queued until 06:33 while dispatch run 38114742027 (created 05:25:36) posted
  # `ci` success at 05:50, and six merges were refused 405 "is expected" in
  # between. Only the lineage read can tell those two suites apart, so the
  # trigger is any unfinished sibling, and the event comes back with it.
  if [ "$(printf '%s' "$name_auth" | jq '[.[][] | .any_incomplete] | any')" = "true" ]; then
    if wf_runs="$(gh api --paginate "repos/$R/actions/runs?head_sha=$sha&per_page=100" \
      --jq '.workflow_runs[] | {suite: .check_suite_id, workflow: .workflow_id, event: .event}' 2>/dev/null)"; then
      wf_json="$(printf '%s\n' "$wf_runs" \
        | jq -s '[.[] | select(type == "object" and .suite != null and .workflow != null)
                 | {key: (.suite | tostring), value: .workflow}] | from_entries')"
      ev_json="$(printf '%s\n' "$wf_runs" \
        | jq -s '[.[] | select(type == "object" and .suite != null and (.event | type) == "string")
                 | {key: (.suite | tostring), value: .event}] | from_entries')"
      name_auth="$(printf '%s\n' "$runs" \
        | jq -s --argjson suites "$suites_json" --argjson wf "$wf_json" --argjson ev "$ev_json" "$auth_prog")"
    elif [ ! -e "$WORKFLOW_WARN_ONCE" ]; then
      : >"$WORKFLOW_WARN_ONCE"
      echo "lane: WARNING $sha — could not read which workflow each check_suite belongs to (actions/runs), so a green check is held while ANY later suite of its app is unfinished, not only a re-run of its own workflow. Grant the merge App 'Actions: read'." >&2
    fi
  fi

  # The status surface is treated differently on purpose. A repository may
  # legitimately publish no commit statuses at all, and the merge App may not
  # hold `Commit statuses: read` — neither is a reason to stop merging on the
  # check-runs that ARE readable. What it is a reason for is saying so once: a
  # required context that happens to be a legacy status then reads as ABSENT,
  # the lane skips on `missing-required`, and an operator who was not told
  # about the 403 has no way to tell that apart from a renamed job.
  #
  # ONCE means a FILE, not a variable. This function is called as
  # `counts="$(check_counts "$sha")"`, which is a SUBSHELL — an assignment made
  # here dies with it, so a variable guard is re-armed on every pull request and
  # says "once" thirty times. Measured on 2026-08-25: the warning printed once
  # per open pull request on IntegrateIT and on Apigee-Portal, which is the
  # volume at which an operator learns to scroll past the one line that names
  # the permission they are missing.
  #
  # AND IT SAYS WHICH 403. An exhausted App quota is also a 403, and on
  # 2026-09-17 every blind lane in the fleet told its operator to grant a
  # permission the App already had. The error text is kept so the two cannot be
  # confused: a rate limit is named as one, and only a genuine refusal asks for
  # the grant.
  local status_err
  status_err="$(mktemp)"
  if ! statuses="$(gh api --paginate "repos/$R/commits/$sha/status?per_page=100" \
    --jq '.statuses[] | {name: .context, state: (if .state == "pending" then "pending" else .state end), at: (.updated_at // ""), origin: "status", app: "", suite: -1}' 2>"$status_err")"; then
    statuses=""
    if [ ! -e "$STATUS_WARN_ONCE" ]; then
      : >"$STATUS_WARN_ONCE"
      if grep -qi 'rate limit' "$status_err"; then
        echo "lane: WARNING the commit-status surface is unreadable because the merge App's API quota is exhausted ($(tr '\n' ' ' <"$status_err" | cut -c1-200)) — this is not a missing permission. See docs/merge-lane.md, \"The App quota is shared\"." >&2
      else
        echo "lane: WARNING the commit-status surface is unreadable — grant the merge App 'Commit statuses: read'. Check-runs are still read; a required check that is a legacy commit status will count as MISSING and hold the lane." >&2
      fi
    fi
  fi
  rm -f "$status_err"

  # Newest wins per name. `--paginate` emits one document per page, so these are
  # streams of objects rather than one array; `-s` collects the stream. The
  # `select` is the second belt on the failure above: anything without a string
  # name is not a check, and one of them must never be able to void the whole
  # aggregation.
  # The winner keeps its origin/app/suite alongside its state now — the
  # classifier below needs them to know whether a `success` came from a
  # check-run (suite-scoped, and so correlatable) or a legacy status (not
  # suite-scoped, always trusted as before).
  all="$(printf '%s\n%s\n' "$runs" "$statuses" \
    | jq -s '[.[] | select(type == "object" and (.name | type) == "string")]
             | sort_by([.name, .at]) | group_by(.name) | map(.[-1])
             | map({(.name): {state: .state, origin: .origin, app: .app, suite: .suite}}) | add // {}')"

  # An empty `all` is what the poisoned stream produced, and it is not the same
  # thing as a commit with no checks — that is `{}`. Never let it fall through
  # to the classifier, which would read it as every check failing.
  if [ -z "$all" ]; then
    echo "lane: the check surfaces of $sha did not aggregate — the lane is blind, not idle" >&2
    LANE_FATAL=1
    echo "0 ${#REQUIRED[@]} 0 0"
    return
  fi

  # Same newest-wins-per-name resolution, but restricted up front to the
  # check-runs that belong to the authoritative suite FOR THAT (app, name) —
  # the one `name_auth` just picked. This is what a name reads as if only its
  # own current lineage is asked, which is what the classifier falls back to
  # whenever the flattened `all` above disagrees with it. Keyed by app AND name
  # for the same reason `name_auth` is: two apps may publish the same context.
  auth_filtered="$(printf '%s\n' "$runs" \
    | jq -s --argjson auth "$name_auth" \
      '[.[] | select(type == "object" and (.name | type) == "string")]
       | map(select((($auth[.app][.name].id) // -999) == .suite))
       | sort_by([.app, .name, .at]) | group_by([.app, .name]) | map(.[-1])
       | map({(.app): {(.name): .state}})
       | reduce .[] as $e ({}; . * $e)')"

  local green=0 missing=0 failed=0 pending=0 name state
  local -a were_skipped=()
  # The full-check (#1839) is resolved by exactly the rules every required name
  # is — authority, superseded suites, the later-unfinished hold — and then
  # written to `LANE_FULL_SINK` instead of counted. Only the walk sets the sink.
  for name in "${REQUIRED[@]}" ${LANE_FULL_SINK:+"$FULL_CHECK"}; do
    local winner_origin winner_app winner_suite auth_id auth_newer auth_state
    local auth_newer_id auth_newer_at why=''
    state="$(printf '%s' "$all" | jq -r --arg n "$name" '.[$n].state // "absent"')"
    winner_origin="$(printf '%s' "$all" | jq -r --arg n "$name" '.[$n].origin // ""')"

    # A CANCELLED RUN FROM A SUPERSEDED SUITE IS NOT THE PULL REQUEST'S ANSWER
    # (#1731). Two `pull_request` events a second apart start two runs of one
    # workflow; its concurrency group cancels the first, and the second posts
    # the real answer for the same name. Cancellation is asynchronous, so the
    # cancelled row can finish in the same second as, or after, the newer run's
    # row, and newest-wins above then hands the name to the CANCELLED run.
    # Measured on entity-platform #15045, 2026-11-08: `docs-sync` cancelled at
    # 09:58:52 in suite 115046029046 and skipped at 09:58:52 in the newer suite
    # 115046031621. GitHub reported the pull request CLEAN, and the lane
    # skipped it as `red failed=1` on every pass.
    #
    # The ruleset asks the authoritative suite for the name, so this asks the
    # same one: when the winning row is a cancelled check-run from any OTHER
    # suite and the authoritative suite posted its own occurrence, that
    # occurrence is the state, whatever it is. A cancelled row from the
    # authoritative suite itself is untouched and still fails the merge path,
    # and a substituted `success`/`skipped` still goes through the authority
    # check and the later-unfinished hold below.
    if [ "$state" = "cancelled" ] && [ "$winner_origin" = "run" ]; then
      local c_app c_suite c_auth c_state
      c_app="$(printf '%s' "$all" | jq -r --arg n "$name" '.[$n].app // ""')"
      c_suite="$(printf '%s' "$all" | jq -r --arg n "$name" '.[$n].suite // -1')"
      c_auth="$(printf '%s' "$name_auth" | jq -r --arg a "$c_app" --arg n "$name" '.[$a][$n].id // ""')"
      if [ -n "$c_auth" ] && [ "$c_auth" != "$c_suite" ]; then
        c_state="$(printf '%s' "$auth_filtered" | jq -r --arg a "$c_app" --arg n "$name" '.[$a][$n] // ""')"
        if [ -n "$c_state" ]; then
          why="cancelled in superseded suite $c_suite; authoritative suite $c_auth says $c_state"
          state="$c_state"
        fi
      fi
    fi

    # THE FIX, AND THE ONLY THING IT TOUCHES: a `success` is never trusted as
    # the answer for a name unless it came from the suite the ruleset itself
    # would ask FOR THAT NAME — everything else `all` already produced
    # (pending, failed, absent, skipped, cancelled/stale, a legacy status)
    # passes through unchanged below, exactly as before this block existed.
    #
    # THIS IS WHY THE CHANGE CAN ONLY MAKE THE LANE STRICTER. It can turn a
    # `success` into `pending` or into whatever the authoritative suite posted
    # for the same name (never the reverse — nothing here can produce a
    # `success` that `all` did not already hold), and it never touches a name
    # whose winning answer was not already `success` from a check-run. A run
    # whose OWN suite already IS the authoritative one for its name keeps its
    # `success` unless the app has a later suite still running.
    #
    # A `skipped` IS JUDGED THE SAME WAY, because it passes exactly like a
    # `success` does (#1542). Measured on IntegrateIT, 2026-10-11: #25382,
    # #25498, #25595 and #25600 each carried a `ci` SKIPPED by the
    # `pull_request` run that fired while the pull request was a draft, and
    # marking it ready started a NEW `pull_request` run of the same workflow
    # that had not created its `ci` job yet. The lane logged "required and
    # SKIPPED, counted as passing: ci", ranked it `merge:ready`, and the merge
    # API refused it 405 "is expected" — 28 refusals over 5 pull requests in
    # 48 hours, each one ending only when that new run posted `ci`.
    if { [ "$state" = "success" ] || [ "$state" = "skipped" ]; } && [ "$winner_origin" = "run" ]; then
      winner_app="$(printf '%s' "$all" | jq -r --arg n "$name" '.[$n].app // ""')"
      winner_suite="$(printf '%s' "$all" | jq -r --arg n "$name" '.[$n].suite // -1')"
      auth_id="$(printf '%s' "$name_auth" | jq -r --arg a "$winner_app" --arg n "$name" '.[$a][$n].id // ""')"
      auth_newer="$(printf '%s' "$name_auth" | jq -r --arg a "$winner_app" --arg n "$name" '.[$a][$n].newer_incomplete // false')"
      # The identity and creation time of the NEWEST suite doing the holding —
      # read whether or not the hold fires, so the staleness escape below and
      # its warning describe the same suite the hold is about.
      auth_newer_id="$(printf '%s' "$name_auth" | jq -r --arg a "$winner_app" --arg n "$name" '.[$a][$n].newer_id // 0')"
      auth_newer_at="$(printf '%s' "$name_auth" | jq -r --arg a "$winner_app" --arg n "$name" '.[$a][$n].newer_at // ""')"

      if [ -z "$auth_id" ]; then
        # NO SILENT FALLBACK: an app that posted a check-run of this name but
        # has no check_suite behind it in the check-suites read is a
        # correlation the lane cannot verify, and an unverifiable green is
        # held, not trusted. This should not happen — every check-run belongs
        # to a check_suite — so it is warned once rather than swallowed.
        if [ ! -e "$SUITE_WARN_ONCE" ]; then
          : >"$SUITE_WARN_ONCE"
          echo "lane: WARNING $sha — check '$name' was posted by app '$winner_app' but no check_suite behind that run came back from the check-suites read; cannot verify it is the current suite, holding rather than trusting the green." >&2
        fi
        state="pending"
        why="green held: its suite $winner_suite is not in the check-suites read"
      else
        if [ "$auth_id" != "$winner_suite" ]; then
          # The run that said `success` belongs to a SUPERSEDED suite for this
          # name. Ask what the authoritative suite for the name itself said.
          auth_state="$(printf '%s' "$auth_filtered" | jq -r --arg a "$winner_app" --arg n "$name" '.[$a][$n] // ""')"
          if [ -n "$auth_state" ]; then
            # The authoritative suite posted its OWN occurrence of this name —
            # trust that one instead, whatever it says (success, failure,
            # pending...). This is the Telnet-Emulation PR #1582 case: a newer
            # suite of the same app posted a FAILURE over an older suite's
            # stale success, and it is also the sibling-suite case where the
            # newest suite that posted the name disagrees with an older one.
            state="$auth_state"
          else
            # UNREACHABLE BY CONSTRUCTION, AND STILL NOT A SILENT PASS. The
            # authoritative suite for a name is chosen from the suites that
            # posted a run of that name, so `auth_filtered` always holds one.
            # If that ever stops being true the answer is unverifiable, and an
            # unverifiable green is held — never trusted.
            if [ ! -e "$SUITE_WARN_ONCE" ]; then
              : >"$SUITE_WARN_ONCE"
              echo "lane: WARNING $sha — check '$name' resolved to authoritative suite $auth_id for app '$winner_app', which then reported no occurrence of it; holding rather than trusting the green." >&2
            fi
            state="pending"
            why="green held: authoritative suite $auth_id posted no occurrence of it"
          fi
        fi

        # THE LATER-UNFINISHED-SUITE HOLD APPLIES TO WHATEVER GREEN SURVIVED
        # THE AUTHORITY CHECK, from EITHER arm above. The app has a suite
        # created after the authoritative one for this name that has not
        # `completed`, so it may still post its own occurrence and it may not
        # be green. This is the original #955 / PR #1354 case: the newest suite
        # for the app had been created and had not yet posted the required
        # check, and the ruleset called it `expected` while the lane called it
        # green. Wait, do not attempt.
        #
        # IT MUST NOT BE AN `elif` ON THE SUPERSEDED-SUITE BRANCH. Review of
        # the first version of this rework caught exactly that: with three
        # sibling suites S1 < S2 < S3 where S1 and S2 both posted the name
        # green and S3 is still running, the flattened winner can be S1 (its
        # run finished LAST) while the authority is S2 — the superseded arm
        # then substituted S2's own `success` and never consulted the hold,
        # resurrecting the #955 405 through the one path that skipped it.
        # Applying it AFTER both arms, and only to a surviving `success`, keeps
        # a `failure` from the authoritative suite as `failure` (#1582) rather
        # than softening it into a wait.
        #
        # AND IT IS BOUNDED (#963). The hold is unbounded on its own: a same-app
        # suite that never reaches `completed` holds this name for as long as
        # the sha lives. Past `NEWER_INCOMPLETE_MAX_STALENESS` the newest suite
        # that could still post the name has had its chance and the hold is
        # declined — see the knob's own block for the number and what it costs.
        #
        # THE ESCAPE CAN ONLY DECLINE ONE DOWNGRADE, WHICH IS WHY IT LIVES
        # INSIDE THIS `if` AND NOT BESIDE IT. Everything reachable from here has
        # already survived the authority check as a `success`; the escape's only
        # possible effect is to leave `$state` as the `success` it already was.
        # A `failure` (PR #1582), an `absent`, a genuine `pending` — none of
        # them can reach this branch at all, so "the bound never upgrades
        # anything" is a property of where the code sits rather than of reading
        # it carefully.
        #
        # THE CLOCK IS THE ONE THE REST OF THE FILE USES — `date -u +%s` against
        # a `date -u -d` parse of the API timestamp, as the base-health grace
        # and the window walk both do. It is read here rather than taken from
        # `LANE_STARTED` because this is a verdict about the world as it is now,
        # and `check_counts` runs in a COMMAND SUBSTITUTION: the assignment
        # below dies with the subshell, which is fine because nothing outside
        # wants it, and is exactly why the warn-once guards nearby are files.
        #
        # AN UNPARSEABLE OR EMPTY `newer_at` RESOLVES TO AGE ZERO, not to an
        # enormous age. Same direction as the undated arm in `name_auth` above
        # and the OPPOSITE of the grace clock's fallback: there an unbounded
        # wait was the worse failure, here the permissive reading would trust a
        # stale green on a timestamp the lane could not read.
        if { [ "$state" = "success" ] || [ "$state" = "skipped" ]; } && [ "$auth_newer" = "true" ]; then
          local hold_age=0 hold_now
          if [ -n "$auth_newer_at" ]; then
            hold_now="$(date -u +%s)"
            hold_age=$(( hold_now - $(date -u -d "$auth_newer_at" +%s 2>/dev/null || echo "$hold_now") ))
          fi
          if [ "$NEWER_INCOMPLETE_MAX_STALENESS" -gt 0 ] \
            && [ "$hold_age" -ge "$NEWER_INCOMPLETE_MAX_STALENESS" ]; then
            # NOT A SILENT FALLBACK, AND NOT WARN-ONCE EITHER. A silent escape
            # would rebuild the class of defect the per-app authority produced —
            # a required check quietly stopping being consulted — which review
            # of PR #961 called strictly worse than the 405 it replaces, because
            # a 405 is at least loud. It is not deduplicated to a file the way
            # the unverifiable-correlation warnings are: this one is the reason
            # a merge is being ATTEMPTED, so the operator needs it on the pass
            # that merged, naming the suite to go and look at.
            #
            # STDERR, like every other diagnostic in this function, because this
            # function's stdout IS its return value. The runner parses workflow
            # commands off both streams, so the `::warning::` annotation still
            # appears.
            echo "::warning::lane: $sha — check '$name' is $state and app '$winner_app' has suite $auth_newer_id still unfinished (created $auth_newer_at, ${hold_age}s ago, past the ${NEWER_INCOMPLETE_MAX_STALENESS}s bound), so the hold on it is expired and the $state is taken. If GitHub now refuses the merge with a 405 saying the context is expected, that suite is posting late rather than stuck and this repository's newer-incomplete-max-staleness-seconds is too low." >&2
          else
            # THE CAUSE IS NAMED IN THE DECISION LOG (#1542), so a hold reads as
            # the ruleset waiting on a suite that has not posted the name rather
            # than as an unexplained wait — and a 405 after an EXPIRED hold is
            # told apart from one the lane should have seen coming.
            why="${state/success/green} held: suite $auth_newer_id of app '$winner_app' (created ${auth_newer_at:-at an unknown time}) is unfinished, of the same workflow or one the read could not place, and has not posted it (cause: ruleset-suite-unposted)"
            state="pending"
          fi
        fi
      fi
      # else: this run's suite is the authoritative one for its name and the
      # app has nothing later still running — success stands, unchanged. This
      # is the common case, including the sibling-suite shape where the
      # required checks live in an older suite than its completed siblings.
    fi

    # WHAT WAS RETRIEVED, NOT ONLY WHAT IT COUNTED AS (#967). On the base tip
    # every required name leaves one line saying which rows the read returned
    # for it — origin, state, time, app, suite — what it resolved to, and why.
    # `lane_base_is_broken` prints them only on a verdict that is not `healthy`,
    # which is exactly when "matched nothing", "matched a different row" and
    # "matched and held" have to be told apart from the log alone.
    if [ "${BASE_TIP_READ:-0}" = "1" ] && [ -n "${LANE_BASE_DIAG:-}" ]; then
      local retrieved
      retrieved="$(printf '%s\n%s\n' "$runs" "$statuses" | jq -rs --arg n "$name" \
        '[.[] | select(type == "object" and .name == $n)
          | "\(.origin) \(.state) at=\(.at) app=\(if .app == "" then "-" else .app end) suite=\(.suite)"]
         | if length == 0 then "no row of that name" else "\(length) row(s) [" + join("; ") + "]" end')"
      echo "lane: base-health read of ${sha:0:8} — '$name': retrieved ${retrieved:-nothing parseable}; resolved '$state'${why:+ — $why}" >>"$LANE_BASE_DIAG"
    fi

    # NOT COUNTED: its bucket goes to the sink for `lane_full_gate`. A head's
    # `cancelled` or `stale` full run is a failed one, as for any required check.
    if [ -n "${LANE_FULL_SINK:-}" ] && [ "$name" = "$FULL_CHECK" ]; then
      local full_bucket=failed
      case "$state" in
        # `skipped` passes, as it does for every required check (below);
        # written skipped-first so the non-verdict gate reads this as intended.
        skipped | success) full_bucket=success ;;
        pending | queued | in_progress) full_bucket=pending ;;
        absent) full_bucket=absent ;;
      esac
      printf '%s %s\n' "$full_bucket" "$name" >>"$LANE_FULL_SINK"
      continue
    fi

    case "$state" in
      success) green=$((green + 1)) ;;
      pending | queued | in_progress) pending=$((pending + 1)) ;;
      absent) missing=$((missing + 1)) ;;
      # `skipped` PASSES, because that is what the platform means by it and what
      # every gate around this one already does. GitHub's own branch protection
      # counts a skipped required check as satisfied, and so did Mergify — a job
      # behind a path filter did not run because the diff did not reach it.
      #
      # Treating it as a failure was this lane's first position, and it was
      # wrong in a way only the fleet could show: measured 2026-08-25, a pull
      # request touching one Markdown file skipped `Web production build` on
      # Apigee-Portal and BOTH required jobs on CarListPrice, so the lane held
      # two repositories on a change nothing could have broken while GitHub
      # itself said mergeable. Nothing red, nothing merging — the Mergify
      # failure this lane exists to end, rebuilt from the other side.
      #
      # It is never silent. The names are printed with the verdict, so a job
      # that skipped because someone broke its `if:` is visible rather than
      # absorbed — that is the risk this arm carries, and the log is its price.
      skipped)
        green=$((green + 1))
        were_skipped+=("$name")
        ;;
      # A RUN THAT WAS SUPERSEDED REACHED NO VERDICT, and on the BASE TIP that
      # is the normal case rather than the exception. A repository that answers
      # the base-health question with a job keyed on a constant concurrency
      # group and `cancel-in-progress: true` — which is the right shape, since a
      # verdict on a superseded sha is worthless — cancels the previous run
      # every time the lane merges again. Measured on IntegrateIT 2026-08-26:
      # five consecutive pushes to `main`, four `cancelled` and one pending.
      #
      # Counting that as a failure would have the base-health gate halt the
      # whole lane on a repository whose base is perfectly healthy, and the
      # halt would look exactly like a real one. It is the difference between
      # "the base is broken" and "nobody has answered yet", and only the second
      # is true. Pending is what "nobody has answered yet" already means here.
      #
      # ONLY ON THE BASE TIP. Gating a MERGE on a cancelled required check is a
      # different question with a different right answer: the pull request's own
      # run was cancelled, so it has not passed, and letting it through on the
      # grounds that the cancellation was not a verdict is how an unchecked diff
      # merges. `BASE_TIP_READ` is set by `lane_base_is_broken` and by nothing
      # else, the same dynamic-scope handle the base-health list uses.
      cancelled | stale)
        if [ "${BASE_TIP_READ:-0}" = "1" ]; then
          pending=$((pending + 1))
        else
          failed=$((failed + 1))
        fi
        ;;
      # `neutral` is NOT a pass. A check that ran and declined to judge has said
      # something different from one that never needed to run.
      *) failed=$((failed + 1)) ;;
    esac
    # PER NAME, FOR THE ONE CALLER THAT NEEDS NAMES (#1443). The counts cannot
    # say WHICH check failed on a red base, nor whether a candidate's copy of
    # it PASSED — as opposed to skipped. A file, because this function runs in
    # a subshell. Unset for every other read, and dynamically scoped like
    # `REQUIRED`. `failed` is the same condition the counts use, so the
    # base's failing set is exactly what made it red.
    if [ -n "${LANE_STATE_SINK:-}" ]; then
      local bucket="$state"
      case "$state" in
        success | skipped | pending | queued | in_progress | absent) ;;
        # Written `stale | cancelled`, not the counts' order: the selftest's
        # pattern for the counts' arm must not be satisfied by this sibling.
        stale | cancelled)
          bucket=failed
          if [ "${BASE_TIP_READ:-0}" = "1" ]; then bucket=pending; fi
          ;;
        *) bucket=failed ;;
      esac
      printf '%s %s\n' "$bucket" "$name" >>"$LANE_STATE_SINK"
    fi
  done
  if [ "${#were_skipped[@]}" -gt 0 ]; then
    echo "lane: $sha — required and SKIPPED, counted as passing: $(
      IFS=', '; echo "${were_skipped[*]}")" >&2
  fi
  # ISO-8601 in GitHub's one shape (`...Z`, no fraction) sorts as text, so the
  # newest is the lexicographic max. `try` because a malformed date must cost the
  # clock, never the counts.
  activity="$(printf '%s
%s
' "$runs" "$statuses" | jq -rs --argjson suites "${suites_json:-[]}"     '[(.[] | select(type == "object") | .at // ""), ($suites[] | .created_at // "")]
     | map(select(type == "string" and . != "")) | max // empty
     | try fromdateiso8601 catch empty' 2>/dev/null)" || activity=''
  [[ "$activity" =~ ^[0-9]+$ ]] || activity='-'
  echo "$green $missing $failed $pending $activity"
}

# ---------------------------------------------------------------------------
# already_released <pr> <sha> — has the lane already said this out loud?
#
# The lane keeps no state of its own, deliberately, so the record of a release
# is the release notice: a hidden marker naming the exact head sha. Only read
# when a verdict is `drop`, which is rare.
# ---------------------------------------------------------------------------
released_marker() { printf '<!-- merge-lane:released:%s -->' "$1"; }

already_released() {
  local num="$1" sha="$2" bodies
  bodies="$(gh api --paginate "repos/$R/issues/$num/comments?per_page=100" --jq '.[].body' 2>/dev/null || true)"
  # `grep -c ... >/dev/null` rather than `-q`: under `pipefail` a `-q` that
  # exits on its first match closes the pipe and the writer dies on SIGPIPE,
  # which this repository has been bitten by often enough to have a gate for.
  printf '%s\n' "$bodies" | grep -cF -- "$(released_marker "$sha")" >/dev/null
}

# Same idea, for the required-status-check refusal below: one comment per
# refused sha, not one per pass. The lane keeps no state of its own, so the
# marker IS the record.
refused_marker() { printf '<!-- merge-lane:refused:%s -->' "$1"; }

already_commented_refusal() {
  local num="$1" sha="$2" bodies
  bodies="$(gh api --paginate "repos/$R/issues/$num/comments?per_page=100" --jq '.[].body' 2>/dev/null || true)"
  printf '%s\n' "$bodies" | grep -cF -- "$(refused_marker "$sha")" >/dev/null
}

# ---------------------------------------------------------------------------
# review_answered <pr> <sha> — how many of `REVIEW_BOTS` have published
# something about EXACTLY this commit.
#
# TWO SURFACES, BECAUSE A CLEAN REVIEW LEAVES NO REVIEW.
#
# The obvious surface is `/pulls/<n>/reviews`, where each entry carries the
# `commit_id` it was written against — that is the answer for a reviewer with
# something to say. But Codex publishes a review object only when it HAS
# findings; when it finds nothing it reacts with a thumbs-up and updates one
# summary comment naming the commit it reviewed. Reading only the first surface
# would therefore hold every clean pull request for the full grace and then
# merge it with a warning, which is the worst of both behaviours: the lane
# waits, and the warning that means "nobody reviewed this" starts appearing on
# pull requests that were reviewed.
#
# So an issue comment by the same login that NAMES the head sha counts too. The
# abbreviated form is what both vendors print, and it is matched as a literal.
#
# Costs two API reads, and only ever for a pull request the lane has already
# decided to merge — a handful per pass, not one per open pull request.
#
# AND A THIRD SURFACE: A REVIEWER THAT SAID IT COULD NOT REVIEW.
#
# A reviewer is a third party and it can be UNAVAILABLE — rate-limited, out of
# credits, or refusing the requester outright. When that happens it publishes no
# review and no comment, so the two surfaces above are silent in exactly the way
# "still reading" is silent, and the lane holds the pull request for the whole
# grace before merging with a warning that says nobody answered.
#
# It is not silent everywhere, though. Copilot posts its own check run against
# the head sha and CONCLUDES IT — measured 2026-08-30, `copilot-pull-request-
# reviewer` came back `failure` with an HTTP 429 and a reset seven hours out,
# on every pull request in the fleet at once. That conclusion is an answer: the
# reviewer looked at this commit and reported that it cannot review it. Waiting
# out a grace for a reviewer that has already said so buys nothing, and doing it
# on every pull request in seventeen repositories for seven hours buys nothing
# seventeen times over.
#
# The check run is matched by NAME against the login without its `[bot]` suffix,
# which is the mapping GitHub uses for a reviewer App. Only a NON-green
# conclusion counts. A green one means the reviewer ran and had something to
# say, and what it said will arrive on one of the two surfaces above — counting
# it here would merge ahead of the review the gate exists to wait for.
#
# Unreadable reads as -1, never as 0. "The lane could not look" and "nobody has
# answered" are different facts, and `lane_review_gate` merges on the first
# rather than holding a green pull request over a rate limit.
#
# AND A FOURTH FACT, WHICH IS NOT AN ANSWER: A REVIEWER THAT READ AN EARLIER
# COMMIT ON THIS PULL REQUEST.
#
# Copilot reviews the first push and then stops — fourteen of fifteen merged
# multi-commit pull requests in the fleet had no Copilot review on the head that
# landed (measured 2026-08-30). A review of an older tree says nothing about the
# new one, so it must not count as an answer, and it does not. But it is also
# not an outage, and until now the two rendered identically: `answered=0` on
# every pull request whose head moved, and an `UNREVIEWED` annotation that means
# "a reviewer is down, go look" firing on a reviewer in perfect health. That is
# the same failure this gate exists to prevent, one level up.
#
# `pr-guard` now asks the reviewer again on every push, which is why this is a
# COUNTER rather than a decision — it changes nothing, and it is what tells an
# operator which of the two failures they are reading when that did not work.
#
# Prints THREE numbers: `<answered> <unavailable> <stale>`. `unavailable` is the
# subset of `answered` that answered by being unable to answer — the caller
# needs both because they merge for the same reason and mean opposite things to
# an operator. `stale` is disjoint from `answered`.
# ---------------------------------------------------------------------------
review_answered() {
  # `short` is deliberately a SECOND `local`. Assignments within one `local`
  # statement are not visible to later assignments in that same statement, so
  # `short="${sha:0:7}"` beside `sha="$2"` would read whatever `sha` held in the
  # enclosing scope — empty, here, which makes the comment surface match every
  # comment ever written and every pull request look reviewed. shellcheck calls
  # it SC2318 and it is the reason this is two lines.
  local num="$1" sha="$2" bot n=0 u=0 s=0
  local short="${sha:0:7}"
  local reviews comments declined

  if ! reviews="$(gh api --paginate "repos/$R/pulls/$num/reviews?per_page=100" \
    --jq '.[] | [.user.login, .commit_id] | @tsv' 2>/dev/null)"; then
    echo "-1 0 0"
    return 0
  fi
  if ! comments="$(gh api --paginate "repos/$R/issues/$num/comments?per_page=100" \
    --jq '.[] | [.user.login, (.body | gsub("[\n\r]"; " "))] | @tsv' 2>/dev/null)"; then
    echo "-1 0 0"
    return 0
  fi

  # The third surface is ADDITIVE, so an unreadable one is not fatal the way the
  # two above are: it leaves this empty and the gate falls back to the grace,
  # which is the behaviour that existed before it. `|| true` rather than a
  # branch, for that reason.
  declined="$(gh api --paginate "repos/$R/commits/$sha/check-runs?per_page=100" \
    --jq '.check_runs[]
          | select(.status == "completed")
          | select(.conclusion != "success" and .conclusion != "neutral" and .conclusion != "skipped")
          | .name' 2>/dev/null || true)"

  for bot in "${REVIEW_BOTS[@]}"; do
    if printf '%s\n' "$reviews" | grep -cF -- "$bot	$sha" >/dev/null; then
      n=$((n + 1))
      continue
    fi
    if printf '%s\n' "$comments" | awk -F'\t' -v b="$bot" '$1 == b' \
      | grep -cF -- "$short" >/dev/null; then
      n=$((n + 1))
      continue
    fi
    # Anchored whole-line (`-x`): a reviewer App's check run is named for the
    # App, and a substring match would let an unrelated red check named after it
    # discharge the gate.
    if printf '%s\n' "$declined" | grep -cxF -- "${bot%\[bot\]}" >/dev/null; then
      n=$((n + 1))
      u=$((u + 1))
      continue
    fi
    # NOT AN ANSWER, BUT NOT AN OUTAGE EITHER. A review of an EARLIER commit on
    # this same pull request says nothing about the code that is about to land —
    # that is why it does not count above — but it does say the reviewer is
    # alive and was simply never asked about this head. Copilot behaves exactly
    # this way: it reviews the first push and then stops. `pr-guard` asks it
    # again on every push, and this counter is what tells an operator which of
    # the two failures they are looking at when that did not work.
    #
    # BOTH surfaces, because `answered` above reads both. A reviewer that
    # publishes an issue comment rather than a review — the fallback this
    # function has carried for exactly that case — would otherwise be counted
    # `stale=0` no matter how many earlier commits it had spoken about, and the
    # annotation would send an operator looking for an outage again. Presence on
    # either surface with nothing for THIS head is the whole signal.
    if printf '%s\n' "$reviews" | awk -F'\t' -v b="$bot" '$1 == b' | grep -c . >/dev/null \
      || printf '%s\n' "$comments" | awk -F'\t' -v b="$bot" '$1 == b' | grep -c . >/dev/null; then
      s=$((s + 1))
    fi
  done

  echo "$n $u $s"
}

# ---------------------------------------------------------------------------
# review_clock <sha> — seconds since the reviewers could have STARTED.
#
# Not the age of the head commit. The review is requested when CI goes green,
# so the clock that bounds the wait has to start there too; the commit date
# would charge a pull request for the whole of its own CI run and, on one that
# has been open for a day, would expire the grace before the first pass.
#
# The last REQUIRED check to finish is that moment, and it is read from BOTH
# surfaces, for the same two reasons `check_counts` reads both.
#
# A REQUIRED CONTEXT MAY BE A LEGACY COMMIT STATUS, which is a different API
# surface and carries no check-run and so no `completed_at` at all. A repository
# whose required contexts are statuses therefore had NO CLOCK: this read came
# back empty, `lane_review_gate` treats an unreadable clock as expired, and the
# hold ended the moment it began — armed, reporting nothing wrong, and waiting
# for nobody.
#
# AND THE READ IS FILTERED TO THE CONFIGURED REQUIRED CONTEXTS. Unfiltered, any
# check run at all moved the clock forward — a slow optional job, a coverage
# bot, a fork's leftover — and held a green pull request past the grace the
# operator configured. Neither defect can merge something unreviewed that would
# not otherwise have merged; this gate fails open by design, so the cost is a
# hold that is too short or too long. Both were reported by the review on #517
# and deferred to #527.
#
# The unfiltered maximum survives as a FALLBACK, and only as one: a repository
# that names a required context nothing publishes would otherwise be handed an
# empty clock, which is precisely the "expired" reading this function exists to
# stop producing by accident.
#
# Prints "" when neither surface answers, which `lane_review_gate` treats as a
# reason to merge rather than a reason to wait forever.
# ---------------------------------------------------------------------------
review_clock() {
  local sha="$1" runs statuses req latest ts

  # The exit status is kept for the reason `check_counts` spells out: `gh api`
  # writes the error BODY to stdout on a non-2xx, so a swallowed failure does
  # not leave the stream empty, it leaves one more object in it.
  runs="$(gh api --paginate "repos/$R/commits/$sha/check-runs?per_page=100" \
    --jq '.check_runs[] | select(.completed_at) | {name: .name, at: .completed_at}' 2>/dev/null)" || runs=''

  # A repository may legitimately publish no commit statuses, and the merge App
  # may not hold `Commit statuses: read`. `check_counts` is where that is
  # announced — once, from a file — and saying it a second time per pull request
  # is the volume at which an operator learns to scroll past it.
  statuses="$(gh api --paginate "repos/$R/commits/$sha/status?per_page=100" \
    --jq '.statuses[] | select(.updated_at) | {name: .context, at: .updated_at}' 2>/dev/null)" || statuses=''

  # The required list as JSON, one name per line: a required context may contain
  # spaces, so it is never word-split.
  req="$(printf '%s\n' "${REQUIRED[@]}" | jq -R . | jq -s .)"

  # `--paginate` emits one document per page, so these are streams of objects
  # rather than one array and `-s` collects them. The timestamps are ISO-8601 in
  # UTC, where lexical order IS chronological order.
  latest="$(printf '%s\n%s\n' "$runs" "$statuses" \
    | jq -r -s --argjson req "$req" '
        [ .[]
          | select(type == "object"
                   and (.name | type) == "string"
                   and (.at | type) == "string"
                   and .at != "") ] as $all
        | ( [ $all[] | select([.name] | inside($req)) | .at ] | max )
          // ( [ $all[] | .at ] | max )
          // empty' 2>/dev/null)" || latest=''

  [ -n "$latest" ] || {
    echo ''
    return 0
  }
  ts="$(date -u -d "$latest" +%s 2>/dev/null || true)"
  [[ "$ts" =~ ^[0-9]+$ ]] || {
    echo ''
    return 0
  }
  local age=$((now - ts))
  [ "$age" -ge 0 ] || age=0
  echo "$age"
}

# ---------------------------------------------------------------------------
# Does this base require a branch to be UP TO DATE before it may merge?
#
# Answered once per run from the base's own effective rules, because the lane
# must not be stricter than the branch it merges into. `update:behind` on a
# non-strict base discards a green suite and spends a full CI run to rebuild
# the same answer, and on a busy repository the base moves again before that
# run lands — so the pull request never converges and the lane burns its whole
# action budget re-updating branches it was always allowed to merge.
#
# FAILS CLOSED. An unreadable answer means strict, which costs a CI run; the
# other way round asks GitHub for a merge it will refuse.
# ---------------------------------------------------------------------------
LANE_STRICT=''
lane_resolve_strict() {
  [ -z "$LANE_STRICT" ] || return 0

  case "$REQUIRE_UP_TO_DATE" in
    true)
      LANE_STRICT=1
      echo "lane: up-to-date required (pinned by configuration)"
      return 0
      ;;
    false)
      LANE_STRICT=0
      echo "lane: up-to-date NOT required (pinned by configuration)"
      return 0
      ;;
  esac

  # `rules/branches/<branch>` is the EFFECTIVE rule set for the branch — every
  # ruleset that matches it, already merged — so one call answers the question
  # no matter how many rulesets the repository has. Classic branch protection
  # surfaces here too.
  local strict
  if ! strict="$(gh api "repos/$R/rules/branches/$LANE_BASE" \
    --jq '[.[] | select(.type=="required_status_checks")
             | .parameters.strict_required_status_checks_policy] | any' 2>/dev/null)" \
    || [ -z "$strict" ]; then
    LANE_STRICT=1
    echo "lane: cannot read the rules on $LANE_BASE — assuming up-to-date IS required"
    return 0
  fi

  if [ "$strict" = "true" ]; then
    LANE_STRICT=1
    echo "lane: $LANE_BASE requires a branch to be up to date — behind means update"
  else
    LANE_STRICT=0
    echo "lane: $LANE_BASE does not require a branch to be up to date — behind still merges"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# IS THE BASE ITSELF BROKEN?
#
# The one risk a non-strict base carries that the merge API cannot refuse for
# us. Two pull requests that touch different files can each be green alone and
# broken together; GitHub does not require either to be rebuilt against the
# other, so both merge and the base goes red. Nothing upstream of here detects
# that — the checks the lane reads were reported against each pull request's own
# head, which the other merge did not touch.
#
# So the lane reads the required checks on the BASE TIP, the same way it reads
# them on a head, and refuses to pile more onto a base that is already failing.
# It does not repair anything and it is not meant to: it bounds the damage to
# the batch that caused it instead of letting the next twenty land on top.
#
# FAILS OPEN, WHICH IS THE OPPOSITE OF `lane_resolve_strict`, ON PURPOSE.
# Only a definite `failure` halts. `missing` and `pending` do not, because a
# repository whose required checks run on `pull_request` only — which is most of
# them — has every one of them permanently ABSENT on the base tip, and a gate
# that halted on that would deadlock the lane in every repository in the fleet
# on the day it shipped. An unreadable check surface lands in the same arm and
# is likewise not a halt: `check_counts` reports it as missing, and refusing to
# merge because we could not look is the failure mode that costs more here.
#
# The consequence is worth saying plainly: this gate is only as good as the
# repository's post-merge CI. With no workflow running the required checks on a
# push to the base, there is nothing on the tip to read and the gate is inert.
# `docs/merge-lane.md` says so where an operator will meet it.
# ---------------------------------------------------------------------------
#
# AND THE GATE DOES NOT HAVE TO READ THE SAME LIST THE MERGE DOES. Arming it
# means running SOMETHING on a push to the base, and on IntegrateIT the required
# `ci` takes about thirty minutes — at the drain rate the lane now reaches, that
# is twenty half-hour runs an hour to power a gate that only ever asks one
# yes/no question. `BASE_HEALTH_CHECKS` lets a repository point the gate at a
# cheap post-merge signal (a typecheck-and-unit job, say) while `REQUIRED_CHECKS`
# keeps gating the merges themselves. Unset means "the same list", which is the
# right default: a repository that has not thought about it gets the strict
# reading rather than a silently narrower one.
LANE_HALT_REASON=''
# WHAT THE LAST READ OF THE BASE TIP SAW, IN FOUR WORDS RATHER THAN A BOOLEAN.
#
# `broken` is the only one that halts, and it is the only one the gate above
# describes. The other three are the same "not a halt" to the gate and are three
# very different facts to the BATCH, which is the one caller that needs to tell
# them apart:
#
#   healthy     every base-health check has answered, and answered green
#   unanswered  a run is in flight, or was superseded before it answered
#   inert       nothing publishes these names on the tip at all
#
# `inert` is the fleet's ordinary state for a repository nobody has armed, and
# it must keep meaning "carry on". `unanswered` looks identical to the gate and
# is the opposite instruction: somebody IS watching this base and has not
# reported yet.
LANE_BASE_VERDICT=''
LANE_BASE_JUST_READ=''
lane_base_is_broken() {
  local base_sha="$1" counts green missing failed pending
  # DYNAMIC SCOPE, DELIBERATELY, AND THIS IS THE WHOLE MECHANISM. `check_counts`
  # iterates the global `REQUIRED`; shadowing it with a `local` here means the
  # call below — and the subshell it runs in, which inherits this frame — sees
  # the base-health list instead, and every caller after this function returns
  # sees the original. Rewriting `check_counts` to take the list as an argument
  # would be more obvious and would touch the one function on the merge path
  # whose failure modes are the most expensively learned in this file.
  local -a REQUIRED=("${BASE_HEALTH[@]}")
  # The same handle, for the other half of the question. A `cancelled` required
  # check means "this pull request has not passed" on the merge path and "nobody
  # has answered yet" on the base tip, because the run that would have answered
  # is routinely superseded by the next merge. See the classifier for the five
  # consecutive cancellations that made this necessary.
  local BASE_TIP_READ=1
  : >"$LANE_BASE_DIAG"
  # Which names failed, for the base-fix admission (#1443).
  local LANE_STATE_SINK="$LANE_BASE_STATES"
  : >"$LANE_BASE_STATES"
  counts="$(check_counts "$base_sha")"
  read -r green missing failed pending _ <<<"$counts"
  # Classified from the same counts, and ordered by which fact outranks which.
  # A failure outranks everything. A check still running outranks a green one,
  # because the question is about the tip as a whole and one unanswered name
  # leaves it unanswered. A name that is merely ABSENT alongside answered ones
  # is the shape of a partially-armed list and is read as unanswered too — the
  # cheap arm of that mistake is one more pass.
  if [ "${failed:-0}" -gt 0 ]; then
    LANE_BASE_VERDICT='broken'
  elif [ "${pending:-0}" -gt 0 ]; then
    LANE_BASE_VERDICT='unanswered'
  elif [ "${green:-0}" -gt 0 ]; then
    if [ "${missing:-0}" -gt 0 ]; then
      LANE_BASE_VERDICT='unanswered'
    else
      LANE_BASE_VERDICT='healthy'
    fi
  else
    LANE_BASE_VERDICT='inert'
  fi
  # The derived counts alone made #967 unfalsifiable from outside for a week:
  # they cannot say whether a required name matched no row, a different row, or
  # a green row that was then held. Printed on every verdict but `healthy`,
  # with the counts, so one pass's log answers that on its own. `inert` on a
  # base nothing has armed is the fleet's quiet normal and stays quiet; on an
  # ARMED base it is the post-merge tip, and is worth the same lines.
  if [ "$LANE_BASE_VERDICT" != 'healthy' ] \
    && { [ "$LANE_BASE_VERDICT" != 'inert' ] || [ -n "$LANE_BASE_ARMED" ]; }; then
    echo "lane: base-health on ${base_sha:0:8} is '$LANE_BASE_VERDICT' (green=${green:-0} missing=${missing:-0} failed=${failed:-0} pending=${pending:-0})"
    cat "$LANE_BASE_DIAG" 2>/dev/null || true
  fi
  [ "${failed:-0}" -gt 0 ]
}

# ---------------------------------------------------------------------------
# lane_base_rerun_failed — retry a red base before the halt waits on a person:
# once, and once more if the retry failed before the commit's code ran.
#
#   lane_base_rerun_failed <base-sha>        reads LANE_BASE_FAILING
#
# WHY (#1529). IntegrateIT, 2026-10-10: `main-health` on 37deab5d failed at
# 13:26 because its runner was shut down mid-job ("The runner has received a
# shutdown signal") — infrastructure, not the commit. The lane halted, as it
# must on a red base, and then nothing moved: no merge means no new tip, so
# nothing re-ran the check until a person did at 13:58. The halt ended at
# 14:04, 38 minutes for a blip, and it set the repository's p90 green-to-merged
# at 975s on its own.
#
# ONE retry, and GitHub keeps the count, not this file: only a run whose
# `run_attempt` is 1 is re-run. The retry's own failure is attempt 2 and halts
# exactly as before, so a real break costs one extra run of its workflow and
# can never become a loop — across passes, lane runs or repositories, because
# the attempt number lives on the run. `rerun-failed-jobs`, so the green jobs
# of that run are not repeated. Only runs on THIS tip whose failed job carries
# a failing base-health name, so nothing else on the base is touched.
#
# A SECOND retry, only for a failure before the code ran. IntegrateIT,
# 2026-11-16: `main-health` on dc799b04 failed at 03:38 AND on its retry at
# 03:40, both in `actions/checkout` ("repository 'https://github.com/…' not
# found"), on two different hosts; attempt 3, run by hand at 04:04, passed on
# one of them. The lane halted for 26 minutes on a GitHub blip that its one
# retry happened to land inside. So attempt 2 is re-run once more when the step
# that failed it is job setup or a checkout, or when no step failed at all (a
# runner lost or shut down mid-job). A commit cannot break those: they run
# before any of its code does. Attempt 3 never re-runs, so the bound is still
# two extra runs, kept by GitHub's attempt count as before.
#
# The halt itself is unchanged: while the retry runs the tip reads `unanswered`
# and the lane waits, and it resumes on its own when the retry answers green.
# The re-run uses the run's own GITHUB_TOKEN (LANE_RERUN_TOKEN; the lane job
# holds `actions: write`), never the App, so no App permission is added. Best
# effort — a refused re-run is a warning naming the grant, and the halt stands
# as it did before this existed.
lane_base_rerun_failed() { # <base-sha>
  local base_sha="$1" runs id attempt jobs names name hit step err why
  [ "${#LANE_BASE_FAILING[@]}" -gt 0 ] || return 0
  if ! runs="$(gh api "repos/$R/actions/runs?head_sha=$base_sha&status=completed&per_page=100" \
    --jq '.workflow_runs[] | select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "cancelled") | "\(.id) \(.run_attempt)"' 2>/dev/null)"; then
    echo "lane: could not list the workflow runs on ${base_sha:0:8} (actions/runs), so the red base is not retried — re-run it by hand if the failure was infrastructure"
    return 0
  fi
  while read -r id attempt; do
    [ -n "$id" ] || continue
    # One line per failed job: its name, a tab, and the first step that failed
    # it (empty when none did — a runner lost mid-job).
    jobs="$(gh api --paginate "repos/$R/actions/runs/$id/jobs?per_page=100" \
      --jq '.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "cancelled") | "\(.name)\t\([.steps[]? | select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "cancelled") | .name][0] // "")"' 2>/dev/null)" || continue
    names="$(cut -f1 <<<"$jobs")"
    hit=''
    for name in "${LANE_BASE_FAILING[@]}"; do
      if grep -qxF -- "$name" <<<"$names"; then
        hit="$name"
        break
      fi
    done
    [ -n "$hit" ] || continue
    step="$(awk -F'\t' -v n="$hit" '$1 == n { print $2; exit }' <<<"$jobs")"
    why="its first attempt; one retry before the halt waits on a person (#1529)"
    if [ "$attempt" = 2 ] && { [ -z "$step" ] || grep -qiE '^(set up job|run actions/checkout@.*|checkout.*)$' <<<"$step"; }; then
      why="attempt 2, in '${step:-no step — the runner was lost}', before any of the commit's code ran; one last retry"
    elif [ "$attempt" != 1 ]; then
      echo "lane: '$hit' failed on ${base_sha:0:8} on attempt $attempt of run $id (step '${step:-none}') — already retried, so the halt waits for a fix"
      continue
    fi
    if [ "$DRY_RUN" = "true" ]; then
      echo "lane: dry-run — would re-run the failed jobs of run $id ('$hit' failed on ${base_sha:0:8}, attempt $attempt)"
      continue
    fi
    if [ -z "${LANE_RERUN_TOKEN:-}" ]; then
      echo "::warning::lane: no workflow token to re-run run $id ('$hit' on ${base_sha:0:8}) — re-run it by hand"
      continue
    fi
    # The run's own GITHUB_TOKEN, not the App: re-running is an Actions write,
    # which the lane job is granted (`actions: write`) and the App need not be.
    if err="$(GH_TOKEN="$LANE_RERUN_TOKEN" gh api -X POST "repos/$R/actions/runs/$id/rerun-failed-jobs" 2>&1)"; then
      echo "::notice::lane: re-running the failed jobs of run $id — '$hit' failed on ${base_sha:0:8} on $why"
    else
      echo "::warning::lane: could not re-run the failed jobs of run $id ('$hit' on ${base_sha:0:8}): ${err//$'\n'/ } — the calling job must grant 'actions: write'; until then re-run it by hand"
    fi
  done <<<"$runs"
}

# ---------------------------------------------------------------------------
# lane_base_fix_passed — how many of the base's failing checks PASSED on a head.
#
#   lane_base_fix_passed <sha> <states-file>
#
# Prints a count, compared against `${#LANE_BASE_FAILING[@]}` by
# `lane_base_fix_verdict`. The states file is what the candidate's own
# `check_counts` read recorded, so a name in both lists costs nothing more. The
# base-health list may name checks the merge list does not; those are read once
# more, on this head, with `REQUIRED` shadowed to exactly them — the same
# dynamic-scope handle `lane_base_is_broken` uses.
#
# Only `success` counts. A check that SKIPPED on the fix has not shown the break
# is gone: it may have skipped precisely because the fix did not touch what it
# covers, and admitting that would merge onto a red base on no evidence (#1443).
# A push-only base-health check is the one exception, and stands in for nothing
# on its own: see `lane_base_fix_count` (#1482).
lane_record_states_of() { # <sha> <states-file> <name>...
  local sha="$1" states="$2"
  shift 2
  local -a REQUIRED=("$@")
  local LANE_STATE_SINK="$states"
  check_counts "$sha" >/dev/null || true
}

lane_base_fix_passed() {
  local sha="$1" states="$2" name bucket
  local -A seen=()
  local -a unread=()
  while read -r bucket name; do
    [ -n "$name" ] && seen["$name"]="$bucket"
  done <"$states"
  # The required checks failing on the base are read too: they stand in for a
  # push-only base-health check the head can never report (#1482).
  for name in "${LANE_BASE_FAILING[@]}" "${LANE_BASE_REQ_FAILING[@]}"; do
    if [ -z "${seen[$name]+x}" ]; then
      unread+=("$name")
      seen["$name"]=unread
    fi
  done
  if [ "${#unread[@]}" -gt 0 ]; then
    lane_record_states_of "$sha" "$states" "${unread[@]}"
  fi
  # The counting rule is `lane_base_fix_count`, tested case by case in the
  # decision selftest.
  lane_base_fix_count "$states" "$(printf '%s\n' "${LANE_BASE_FAILING[@]}")" \
    "$(printf '%s\n' "${LANE_BASE_REQ_FAILING[@]}")" "$(printf '%s\n' "${REQUIRED[@]}")"
}

# ---------------------------------------------------------------------------
# lane_base_dispatch_fix — run a push-only base-health check on a fix candidate.
#
#   lane_base_dispatch_fix <num> <sha> <states-file> <pre-verdict> <behind> <red-sha>
#
# Sets LANE_BASE_DISPATCH_NOTE: the row's reason, empty when there is nothing
# to say. The decision is `lane_base_dispatch_verdict`, tested case by case in
# the decision selftest; this function only gathers its facts and acts on it.
#
# WHY (#1830, #1761). IntegrateIT's `main-health` runs on a push to main and
# never on a pull request, and its required checks never run on a push. When
# `main-health` alone is red, nothing a head reports can show the fix — so the
# lane dispatched nothing, counted 0/1 forever, and a person merged by hand
# (2026-12-01, -11, -13). The lane now dispatches the workflow that produced
# the failing check-run on the base, on the candidate's head branch. The
# check-run lands on the head sha and is counted on a later pass by the
# ordinary rule: `success` merges, anything else keeps it out.
#
# The workflow is found from the base's own failing check-run (check-run →
# its suite → the workflow run of that suite), never from a file name. Before
# dispatching, any run of that workflow on this head sha, in any status, means
# no second dispatch: GitHub keeps the state across passes, not this file.
#
# The POST uses the run's own GITHUB_TOKEN (LANE_RERUN_TOKEN), the same token
# and the same `actions: write` grant as `lane_base_rerun_failed`. A
# `workflow_dispatch` is one of the two events a GITHUB_TOKEN may start a run
# with. Never in a fetch job: those only record reads, and a dispatch there
# would go out once per job.
# ---------------------------------------------------------------------------
LANE_BASE_DISPATCH_NOTE=''
LANE_BASE_DISPATCH_SPENT=''
# `<base-sha>\t<check name>\t<workflow id>\t<workflow name>` of the last lookup,
# so a pass asks the base once however many candidates it walks.
LANE_BASE_DISPATCH_WF=''
LANE_BASE_REPAIR_BY_HAND="repair by hand: run that workflow on the fix's branch (Actions → Run workflow), or merge the green fix yourself — docs/merge-lane.md, 'A push-only base-health check'"
lane_base_dispatch_fix() {
  local num="$1" sha="$2" states="$3" verdict="$4" behind="$5" red="$6"
  local name='' n b rest bucket='' plan same='' ref='' wf='' wfname='' run='' line='' enc suite err
  local -a head=()
  LANE_BASE_DISPATCH_NOTE=''
  [ "$LANE_WALK_ROLE" = decide ] || return 0
  # The failing base-health check a head cannot report: not required, and not
  # already green on this head (that one is counted, nothing to run).
  for n in "${LANE_BASE_FAILING[@]}"; do
    lane_name_in "$n" "${REQUIRED[@]}" && continue
    bucket=''
    if [ -r "$states" ]; then
      while read -r b rest; do
        if [ "$rest" = "$n" ]; then bucket="$b"; fi
      done <"$states"
    fi
    [ "$bucket" = success ] && continue
    name="$n"
    break
  done
  [ -n "$name" ] || return 0

  # Asked first with the facts that cost a read assumed favourable, so those
  # reads are spent only on a candidate the free facts already admit.
  plan="$(lane_base_dispatch_verdict "$verdict" "$behind" "$bucket" "$LANE_BASE_DISPATCH_SPENT" yes 1 none)"
  if [ "$plan" = dispatch ]; then
    # Live, never the snapshot or a recording: the head repository is not in
    # either, and a dispatch decided on a stale answer is the one to avoid.
    # By URL variable: the walk's own detail read is asserted (#444) to be the
    # first per-pull-request read in this file, and this one is not on that path.
    local pr_url="repos/$R/pulls/$num"
    if mapfile -t head < <(LANE_SNAP='' LANE_REPLAY='' gh api "$pr_url" \
      --jq '.head.ref, (.head.repo.full_name // ""), .base.repo.full_name' 2>/dev/null) \
      && [ "${#head[@]}" -eq 3 ] && [ -n "${head[0]}" ] && [ -n "${head[2]}" ]; then
      ref="${head[0]}"
      # A deleted fork has no head repository, which compares unequal: a fork.
      if [ "${head[1]}" = "${head[2]}" ]; then same=yes; else same=no; fi
    fi
    if [ "$same" = yes ]; then
      if [ "${LANE_BASE_DISPATCH_WF%%$'\t'*}" = "$red" ] \
        && [ "$(cut -f2 <<<"$LANE_BASE_DISPATCH_WF")" = "$name" ]; then
        wf="$(cut -f3 <<<"$LANE_BASE_DISPATCH_WF")"
        wfname="$(cut -f4 <<<"$LANE_BASE_DISPATCH_WF")"
      else
        # check-run → its suite → the workflow run of that suite. A check-run
        # no Actions workflow produced (another App's) finds no run: no workflow.
        enc="$(jq -rn --arg s "$name" '$s|@uri')"
        suite=''
        if suite="$(LANE_SNAP='' LANE_REPLAY='' gh api "repos/$R/commits/$red/check-runs?check_name=$enc&filter=latest&per_page=1" \
          --jq '.check_runs[0].check_suite.id // ""' 2>/dev/null)" \
          && { ! [[ "$suite" =~ ^[0-9]+$ ]] || line="$(LANE_SNAP='' LANE_REPLAY='' gh api \
            "repos/$R/actions/runs?check_suite_id=$suite&per_page=1" \
            --jq '.workflow_runs[0] // empty | "\(.workflow_id)\t\(.name)"' 2>/dev/null)"; }; then
          wf="${line%%$'\t'*}"
          wfname="${line#*$'\t'}"
          [[ "$wf" =~ ^[0-9]+$ ]] || wf=''
          LANE_BASE_DISPATCH_WF="$red"$'\t'"$name"$'\t'"$wf"$'\t'"$wfname"
        else
          same=''
          echo "lane: could not read which workflow produced '$name' on ${red:0:8}"
        fi
      fi
      if [ -n "$wf" ] && [ "$same" = yes ]; then
        run="$(LANE_SNAP='' LANE_REPLAY='' gh api "repos/$R/actions/workflows/$wf/runs?head_sha=$sha&per_page=1" \
          --jq '.workflow_runs[0].status // "none"' 2>/dev/null)" || run=''
      fi
    fi
    plan="$(lane_base_dispatch_verdict "$verdict" "$behind" "$bucket" "$LANE_BASE_DISPATCH_SPENT" "$same" "$wf" "$run")"
  fi

  local wfl="'${wfname:-the workflow behind $name}'"
  case "$plan" in
    none) return 0 ;;
    dispatch)
      LANE_BASE_DISPATCH_SPENT=1
      if [ "$DRY_RUN" = "true" ]; then
        echo "lane: dry-run — would dispatch $wfl on #$num ($ref @ ${sha:0:8}) to show the base fix"
        LANE_BASE_DISPATCH_NOTE="dry-run: would run '$name' on the head"
      elif [ -z "${LANE_RERUN_TOKEN:-}" ]; then
        echo "::warning::lane: no workflow token to dispatch $wfl on #$num — $LANE_BASE_REPAIR_BY_HAND"
        LANE_BASE_DISPATCH_NOTE="'$name' never runs on a pull request and the lane has no token to run it — repair by hand"
      elif err="$(GH_TOKEN="$LANE_RERUN_TOKEN" LANE_SNAP='' LANE_REPLAY='' gh api -X POST "repos/$R/actions/workflows/$wf/dispatches" -f ref="$ref" 2>&1)"; then
        echo "::notice::lane: dispatched $wfl on #$num ($ref @ ${sha:0:8}) to show the base fix"
        LANE_BASE_DISPATCH_NOTE="'$name' dispatched on the head — merges as the base fix if it passes"
      else
        err="${err//$'\n'/ }"
        case "$err" in
          *422* | *workflow_dispatch*)
            echo "::warning::lane: cannot dispatch $wfl on #$num: it has no 'workflow_dispatch' trigger ($err) — add one so the lane can show a fix, or $LANE_BASE_REPAIR_BY_HAND"
            LANE_BASE_DISPATCH_NOTE="'$name' never runs on a pull request and its workflow cannot be dispatched — repair by hand"
            ;;
          *)
            echo "::warning::lane: could not dispatch $wfl on #$num: $err — the calling job must grant 'actions: write'; until then $LANE_BASE_REPAIR_BY_HAND"
            LANE_BASE_DISPATCH_NOTE="'$name' could not be dispatched on the head — repair by hand"
            ;;
        esac
      fi
      ;;
    wait:running)
      LANE_BASE_DISPATCH_SPENT=1
      LANE_BASE_DISPATCH_NOTE="base-health '$name' running on head"
      ;;
    wait:ran)
      echo "lane: #$num — $wfl already ran on ${sha:0:8} and reported no '$name' check-run, so it is not dispatched again; $LANE_BASE_REPAIR_BY_HAND"
      LANE_BASE_DISPATCH_NOTE="'$name' ran on the head and reported nothing — repair by hand"
      ;;
    wait:spent)
      LANE_BASE_DISPATCH_NOTE="'$name' is being run on another candidate this pass"
      ;;
    refuse:fork)
      echo "lane: #$num is from a fork — the lane never runs '$name' on a fork's head; $LANE_BASE_REPAIR_BY_HAND"
      LANE_BASE_DISPATCH_NOTE="'$name' never runs on a pull request and is not run on a fork — repair by hand"
      ;;
    refuse:no-workflow)
      echo "lane: '$name' on ${red:0:8} came from no Actions workflow the lane can dispatch, so #$num cannot show the fix; $LANE_BASE_REPAIR_BY_HAND"
      LANE_BASE_DISPATCH_NOTE="'$name' never runs on a pull request and has no workflow to dispatch — repair by hand"
      ;;
    *)
      echo "lane: #$num — a read needed to run '$name' on its head failed; the next pass tries again, and if it keeps failing $LANE_BASE_REPAIR_BY_HAND"
      LANE_BASE_DISPATCH_NOTE="could not read what running '$name' on the head needs"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# lane_full_gate — the full tier at merge time (`full-check`, #1839).
#
#   lane_full_gate <num> <sha> <verdict> <full-states-file> <age>
#
# Sets LANE_FULL_VERDICT to what the walk should say about this candidate. The
# decision is `lane_full_verdict`, tested case by case in the decision selftest;
# this function only gathers its facts and acts on it: it dispatches
# `full-workflow` on the head branch, and comments once on a red full run.
#
# A DISPATCH IS NOT AN ACTION. It happens here, in the walk, and the verdict it
# leaves (`dispatch:full`) is never admitted to the ranking — so it spends none
# of `max-actions`, and a pass that dispatches three full runs still merges
# whatever else is ready.
#
# ONCE PER HEAD SHA. `LANE_FULL_DISPATCHED` remembers every sha this run of the
# lane dispatched for, across passes; across runs the newest run of
# `full-workflow` on the head sha is read before dispatching, and one that is
# queued or in progress — or one that completed without posting the check —
# means no second dispatch. GitHub keeps the state, not this file.
#
# The POST uses the run's own GITHUB_TOKEN (LANE_RERUN_TOKEN), as
# `lane_base_dispatch_fix` does: a `workflow_dispatch` is one of the two events
# that token may start a run with, and the run it starts reports its completion
# by `workflow_run` like any other. Never in a fetch job, which only records.
# ---------------------------------------------------------------------------
LANE_FULL_VERDICT=''
declare -A LANE_FULL_DISPATCHED=()
full_red_marker() { printf '<!-- merge-lane:full-red:%s -->' "$1"; }
lane_full_bucket() { # <full-states-file> — the bucket `check_counts` wrote, or empty
  local f="${1:-}" b='' rest
  if [ -n "$f" ] && [ -r "$f" ]; then
    while read -r b rest; do
      [ "$rest" = "$FULL_CHECK" ] && break
      b=''
    done <"$f"
  fi
  printf '%s' "$b"
}
lane_full_gate() {
  local num="$1" sha="$2" verdict="$3" states="$4" age="$5"
  local bucket plan same='' ref='' run='' err pr_url
  local -a head=()
  bucket="$(lane_full_bucket "$states")"
  # A fetch job decides nothing: its verdicts are thrown away, and a dispatch or
  # a comment from one would go out once per job.
  if [ "$LANE_WALK_ROLE" != decide ]; then
    LANE_FULL_VERDICT="$(lane_full_verdict "$verdict" "$bucket" yes running "" "$age" "$BUDGET")"
    return 0
  fi

  # Asked first with the facts that cost a read assumed favourable, so those
  # reads are spent only on a candidate the free facts already send to dispatch.
  plan="$(lane_full_verdict "$verdict" "$bucket" yes none "${LANE_FULL_DISPATCHED[$sha]:-}" "$age" "$BUDGET")"
  if [ "$plan" = dispatch:full ]; then
    # Live, never the snapshot or a recording: the head repository is in
    # neither, and a dispatch decided on a stale answer is the one to avoid.
    pr_url="repos/$R/pulls/$num"
    if mapfile -t head < <(LANE_SNAP='' LANE_REPLAY='' gh api "$pr_url" \
      --jq '.head.ref, (.head.repo.full_name // ""), .base.repo.full_name' 2>/dev/null) \
      && [ "${#head[@]}" -eq 3 ] && [ -n "${head[0]}" ] && [ -n "${head[2]}" ]; then
      ref="${head[0]}"
      # A deleted fork has no head repository, which compares unequal: a fork.
      if [ "${head[1]}" = "${head[2]}" ]; then same=yes; else same=no; fi
    fi
    if [ "$same" = yes ]; then
      run="$(LANE_SNAP='' LANE_REPLAY='' gh api "repos/$R/actions/workflows/$FULL_WORKFLOW/runs?head_sha=$sha&per_page=1" \
        --jq '.workflow_runs[0].status // "none"' 2>/dev/null)" || run=''
    fi
    plan="$(lane_full_verdict "$verdict" "$bucket" "$same" "$run" "" "$age" "$BUDGET")"
  fi
  # THE MINIMUM BASE (`full-min-base`, #1838): a head that predates the
  # caller's current full tier is updated before it is dispatched or batched,
  # because the dispatch runs the workflow as defined on the head branch.
  if [ "$plan" = dispatch:full ] && [ -n "${FULL_MIN_BASE:-}" ]; then
    lane_full_min_base_gate "$num" "$sha"
    [ -z "$LANE_FULL_MIN_BASE_VERDICT" ] || plan="$LANE_FULL_MIN_BASE_VERDICT"
  fi

  LANE_FULL_VERDICT="$plan"
  # BATCHED (#1840): a head ready for its full run joins the next batch instead
  # of being dispatched alone — unless a batch already holds it on this head.
  if [ "$plan" = dispatch:full ] && [ "${FULL_BATCH_MAX:-0}" -gt 0 ]; then
    lane_full_batch_load
    if [ -n "$LANE_BATCH_UNREAD" ]; then
      LANE_FULL_VERDICT="wait:full-unread batches unread"
    elif [ "${LANE_BATCH_MEMBER[$num]:-}" != "" ] && [ "${LANE_BATCH_MEMBER[$num]%% *}" = "$sha" ]; then
      LANE_FULL_VERDICT="wait:full(batch) ${LANE_BATCH_MEMBER[$num]#* }"
    else
      LANE_BATCH_NEXT+=("$num:$sha:$ref")
      LANE_FULL_VERDICT="wait:full(batch-next)"
    fi
    return 0
  fi
  case "$plan" in
    dispatch:full)
      LANE_FULL_DISPATCHED[$sha]=1
      if [ "$DRY_RUN" = "true" ]; then
        echo "lane: dry-run — would dispatch $FULL_WORKFLOW on #$num ($ref @ ${sha:0:8}) for '$FULL_CHECK'"
        LANE_FULL_VERDICT="dispatch:full dry-run"
      elif [ -z "${LANE_RERUN_TOKEN:-}" ]; then
        echo "::warning::lane: no workflow token to dispatch $FULL_WORKFLOW on #$num — the calling job must pass 'actions: write'; '$FULL_CHECK' cannot run until it does"
        LANE_FULL_VERDICT="wait:full-unread no workflow token"
      elif err="$(GH_TOKEN="$LANE_RERUN_TOKEN" LANE_SNAP='' LANE_REPLAY='' gh api -X POST "repos/$R/actions/workflows/$FULL_WORKFLOW/dispatches" -f ref="$ref" -f "inputs[pr]=$num" -f "inputs[head-sha]=$sha" 2>&1)"; then
        echo "::notice::lane: dispatched $FULL_WORKFLOW on #$num ($ref @ ${sha:0:8}) for '$FULL_CHECK'"
      else
        # Not a dispatched run: forget it, so nothing waits on a run that
        # never started. A 422/404 is the branch predating the workflow — it is
        # updated from the base and dispatched on the next pass.
        unset "LANE_FULL_DISPATCHED[$sha]"
        err="${err//$'\n'/ }"
        LANE_FULL_VERDICT="$(lane_full_dispatch_refused "$err")"
        if [ "$LANE_FULL_VERDICT" = "update:behind(full-workflow-missing)" ]; then
          echo "lane: #$num — $FULL_WORKFLOW cannot be dispatched on $ref ($err): the branch predates the workflow, so it is updated from $LANE_BASE and dispatched on a later pass"
        else
          echo "::warning::lane: could not dispatch $FULL_WORKFLOW on #$num: $err — it needs a 'workflow_dispatch' trigger declaring string inputs 'pr' and 'head-sha', and the calling job must grant 'actions: write'"
        fi
      fi
      ;;
    skip:full-red)
      lane_comment_full_red_once "$num" "$sha"
      ;;
    skip:full-fork)
      echo "lane: #$num is from a fork — the lane never runs $FULL_WORKFLOW on a fork's head; run '$FULL_CHECK' by hand or merge it yourself"
      ;;
    skip:full-no-check)
      echo "lane: #$num — $FULL_WORKFLOW already ran on ${sha:0:8} and posted no '$FULL_CHECK' check-run, so it is not dispatched again; is the job still named '$FULL_CHECK'?"
      ;;
  esac
  return 0
}

# ---------------------------------------------------------------------------
# lane_full_min_base_gate <num> <sha> — `full-min-base` (#1838), asked only of
# a head already bound for `dispatch:full` and only when the input is set.
#
# Sets LANE_FULL_MIN_BASE_VERDICT: empty when the head contains the minimum
# base (the dispatch goes ahead), `update:behind(full-min-base)` when it does
# not, `wait:full-unread ...` when a read failed. The decisions are the pure
# `lane_full_min_base_on_base` / `lane_full_min_base_verdict`.
#
# COST: one compare per candidate per pass (`{min}...{head}`), plus ONE per run
# (`{base}...{min}`) proving the minimum base is on the base branch. A minimum
# base that is not — an unknown sha (404/422), a commit on another branch — is
# a configuration error: logged once as an error and then ignored for the rest
# of the run, so a typo never holds the queue. An unread proof is asked again.
# ---------------------------------------------------------------------------
LANE_FULL_MIN_BASE_ON_BASE=''
LANE_FULL_MIN_BASE_VERDICT=''
lane_full_min_base_gate() {
  local num="$1" sha="$2" out
  LANE_FULL_MIN_BASE_VERDICT=''
  if [ -z "$LANE_FULL_MIN_BASE_ON_BASE" ]; then
    if ! out="$(LANE_SNAP='' LANE_REPLAY='' gh api "repos/$R/compare/$LANE_BASE...$FULL_MIN_BASE?per_page=1" --jq '.status' 2>&1 </dev/null)"; then
      case "$out" in
        *'HTTP 404'* | *'HTTP 422'*) out=missing ;;
        *) out='' ;;
      esac
    fi
    LANE_FULL_MIN_BASE_ON_BASE="$(lane_full_min_base_on_base "$out")"
    if [ "$LANE_FULL_MIN_BASE_ON_BASE" = no ]; then
      echo "::error::lane: full-min-base ${FULL_MIN_BASE:0:12} is not a commit on $LANE_BASE (compare: ${out:-unread}) — it is ignored for the rest of this run, and the full tier is dispatched as if it were unset. Set it to the $LANE_BASE commit that carries the full tier's fix."
    fi
  fi
  case "$LANE_FULL_MIN_BASE_ON_BASE" in
    no) return 0 ;;
    yes) ;;
    *)
      LANE_FULL_MIN_BASE_VERDICT="wait:full-unread full-min-base unread"
      return 0
      ;;
  esac
  out="$(LANE_SNAP='' LANE_REPLAY='' gh api "repos/$R/compare/$FULL_MIN_BASE...$sha?per_page=1" --jq '.status' 2>/dev/null </dev/null)" || out=''
  LANE_FULL_MIN_BASE_VERDICT="$(lane_full_min_base_verdict "$out")"
  if [ "$LANE_FULL_MIN_BASE_VERDICT" = "update:behind(full-min-base)" ]; then
    echo "lane: #$num — ${sha:0:8} does not contain full-min-base ${FULL_MIN_BASE:0:12} ($out), so $FULL_WORKFLOW would run as defined before it: the branch is updated from $LANE_BASE and dispatched on a later pass"
  fi
  return 0
}

# Once per head sha, like `lane_comment_number_taken_once`: the marker lives in
# the comment, so it survives a run; a push makes a new sha and a new answer.
# Never fatal — the pull request is already held rather than merged.
lane_comment_full_red_once() {
  local num="$1" sha="$2" bodies url enc
  [ -n "$sha" ] || return 0
  [ "$DRY_RUN" != "true" ] || return 0
  bodies="$(gh api --paginate "repos/$R/issues/$num/comments?per_page=100" --jq '.[].body' 2>/dev/null || true)"
  if printf '%s\n' "$bodies" | grep -cF -- "$(full_red_marker "$sha")" >/dev/null; then return 0; fi
  enc="$(jq -rn --arg s "$FULL_CHECK" '$s|@uri')"
  url="$(gh api "repos/$R/commits/$sha/check-runs?check_name=$enc&filter=latest&per_page=1" \
    --jq '.check_runs[0].html_url // ""' 2>/dev/null)" || url=''
  if ! gh api "repos/$R/issues/$num/comments" -f body="$(printf '%s\n\n%s\n\n%s\n' \
    "The merge lane did not merge this pull request: \`$FULL_CHECK\` failed on ${sha:0:8}${url:+ — $url}." \
    "Push a fix: the quick checks run again on the new head, and once they are green the lane runs \`$FULL_CHECK\` on it once more. A re-run of the failed jobs on this head is picked up too." \
    "$(full_red_marker "$sha")")" --silent 2>&1; then
    echo "::warning::could not comment #$num's red '$FULL_CHECK' — it is still visible in the run log" >&2
  fi
  return 0
}

# ---------------------------------------------------------------------------
# THE FULL TIER, BATCHED (`full-batch-max`, #1840).
#
# The decisions are pure functions in merge-lane-decision.sh
# (`lane_batch_select`, `lane_batch_split`, `lane_batch_chain`,
# `lane_batch_verdict`, `lane_batch_manifest`); these gather facts and act.
#
# A BATCH IS ITS BRANCH. `lane/batch-<run>-<attempt>-<seq>` is the base tip with
# each member's head merged in order through the merges API (a `--no-ff` merge
# commit each, made server-side: no checkout, no hook, no token in a git
# process). Every merge commit carries the manifest line, so the branch's tip
# says what it is. Each pass lists the live `lane/batch-*` branches and the
# full workflow's runs on them, and that is the whole state: nothing is kept
# between runs, and a cancelled lane loses nothing.
#
# WHO WRITES WHAT. The branch and its merges: the merge App (GH_TOKEN), which
# already updates pull request branches. The dispatch: the run's own token
# (LANE_RERUN_TOKEN), as the per-PR dispatch. The vouch — a `full-check`
# check-run on a member's head — the merge App, which needs `Checks: Read &
# write` for it; see docs/merge-lane.md, "Batching the full tier".
# ---------------------------------------------------------------------------
declare -A LANE_BATCH_MEMBER=()
LANE_BATCH_LOADED_PASS=''
LANE_BATCH_UNREAD=''
LANE_BATCHES=()
LANE_BATCH_NEXT=()
LANE_BATCH_SEQ=0
LANE_BATCH_DELETE=()
LANE_BATCH_MERGED=0
# A branch with no run yet is a dispatch moments old — until this many seconds.
FULL_BATCH_DISPATCH_GRACE="${FULL_BATCH_DISPATCH_GRACE:-600}"
# Branch deletions a pass may make: a backlog of finished batches drains over a
# few passes instead of spending one pass's quota on housekeeping.
FULL_BATCH_DELETE_MAX="${FULL_BATCH_DELETE_MAX:-10}"

# lane_full_batch_load — once a pass: every live batch, its run, its members.
# Fills LANE_BATCHES (`branch tip status conclusion url attempt root base
# members`) and LANE_BATCH_MEMBER[pr] = `<head> <branch>`. An unreadable list
# sets LANE_BATCH_UNREAD: no head is batched or dispatched on a blind pass.
lane_full_batch_load() {
  [ "$LANE_BATCH_LOADED_PASS" != "${LANE_PASS_NO:-0}" ] || return 0
  LANE_BATCH_LOADED_PASS="${LANE_PASS_NO:-0}"
  LANE_BATCH_MEMBER=() LANE_BATCHES=() LANE_BATCH_DELETE=() LANE_BATCH_UNREAD=''
  local refs runs branch tip read date msg man status conclusion url line age now m
  if ! refs="$(LANE_SNAP='' LANE_REPLAY='' gh api "repos/$R/git/matching-refs/heads/lane/batch-" \
    --jq '.[] | (.ref | sub("^refs/heads/"; "")) + " " + .object.sha' 2>/dev/null)" \
    || ! runs="$(LANE_SNAP='' LANE_REPLAY='' gh api "repos/$R/actions/workflows/$FULL_WORKFLOW/runs?event=workflow_dispatch&per_page=100" \
      --jq '.workflow_runs[] | select(.head_branch | startswith("lane/batch-")) | [.head_branch, .head_sha, .status, (.conclusion // "-"), .html_url, (.triggering_actor.login // "-")] | join(" ")' 2>/dev/null)"; then
    LANE_BATCH_UNREAD=1
    echo "lane: cannot read the lane/batch-* branches or the runs of $FULL_WORKFLOW on them — nothing is batched this pass"
    return 0
  fi
  now="$(date -u +%s)"
  local author actor wf_tip wf_base prov wfpath=".github/workflows/$FULL_WORKFLOW"
  while read -r branch tip; do
    [ -n "$branch" ] || continue
    # A name the lane never makes is never touched — not read, not deleted.
    if ! lane_batch_branch_name "$branch"; then
      echo "lane: '$branch' is not a batch branch name the lane makes — left alone"
      continue
    fi
    if ! read="$(LANE_SNAP='' LANE_REPLAY='' gh api "repos/$R/commits/$tip" --jq '.commit.committer.date, (.author.login // "-"), .commit.message' 2>/dev/null)"; then
      LANE_BATCH_UNREAD=1
      echo "lane: cannot read the tip of $branch — nothing is batched this pass"
      return 0
    fi
    date="${read%%$'\n'*}" read="${read#*$'\n'}"
    author="${read%%$'\n'*}" msg="${read#*$'\n'}"
    if ! man="$(lane_batch_manifest "$msg")"; then
      echo "lane: $branch carries no batch manifest — deleted as not the lane's"
      LANE_BATCH_DELETE+=("$branch")
      continue
    fi
    # The NEWEST run on this branch AT THIS TIP. The list is newest first.
    line="$(awk -v b="$branch" -v s="$tip" '$1 == b && $2 == s { print $3, $4, $5, $6; exit }' <<<"$runs")"
    actor=-
    if [ -n "$line" ]; then
      read -r status conclusion url actor <<<"$line"
    else
      age=$((now - $(date -u -d "$date" +%s 2>/dev/null || echo "$now")))
      status=none conclusion=- url=-
      [ "$age" -le "$FULL_BATCH_DISPATCH_GRACE" ] || status=none-stale
    fi
    # PROVENANCE (F1), before anything is believed about a finished batch: the
    # tip was written by the merge App, the run was started by the lane's own
    # dispatch identity, and the full workflow at the tip is the one at the
    # base — a batch that changed what `full-check` means vouches for nothing.
    wf_tip=- wf_base=-
    if [ "$status" = completed ]; then
      wf_tip="$(LANE_SNAP='' LANE_REPLAY='' gh api "repos/$R/contents/$wfpath?ref=$tip" --jq '.sha' 2>/dev/null)" || wf_tip=''
      wf_base="$(LANE_SNAP='' LANE_REPLAY='' gh api "repos/$R/contents/$wfpath?ref=${man%% *}" --jq '.sha' 2>/dev/null)" || wf_base=''
    fi
    prov="$(lane_batch_provenance "$author" "$FULL_BATCH_APP_LOGIN" "$status" "$actor" "$FULL_BATCH_DISPATCH_ACTOR" "$wf_tip" "$wf_base")"
    if [ "$prov" != ok ]; then
      echo "::warning::lane: $branch is not trusted as the lane's batch (${prov#refuse:}) — nothing is vouched or charged from it; deleted"
      LANE_BATCH_DELETE+=("$branch")
      continue
    fi
    LANE_BATCHES+=("$branch $tip $status $conclusion $url $man")
    read -r _ _ _ m <<<"$man"
    for m in ${m//,/ }; do LANE_BATCH_MEMBER[${m%%:*}]="${m#*:} $branch"; done
  done <<<"$refs"
}

# One per-PR full run (#1839's dispatch), for a head the batch cannot hold: it
# conflicts with the batch, or its batch split past the depth. Never twice.
lane_full_dispatch_one() { # <num> <sha> <ref>
  local num="$1" sha="$2" ref="$3" err
  [ -z "${LANE_FULL_DISPATCHED[$sha]:-}" ] || return 0
  if [ "$DRY_RUN" = "true" ]; then
    echo "lane: dry-run — would dispatch $FULL_WORKFLOW on #$num ($ref @ ${sha:0:8}) alone"
    return 0
  fi
  if err="$(GH_TOKEN="$LANE_RERUN_TOKEN" LANE_SNAP='' LANE_REPLAY='' gh api -X POST "repos/$R/actions/workflows/$FULL_WORKFLOW/dispatches" -f ref="$ref" -f "inputs[pr]=$num" -f "inputs[head-sha]=$sha" 2>&1)"; then
    LANE_FULL_DISPATCHED[$sha]=1
    echo "::notice::lane: dispatched $FULL_WORKFLOW on #$num ($ref @ ${sha:0:8}) alone"
  else
    echo "::warning::lane: could not dispatch $FULL_WORKFLOW on #$num alone: ${err//$'\n'/ }"
  fi
}

# lane_full_batch_build <attempt> <root> <base-sha> <pr:sha:ref>... — the
# branch, the merges, the dispatch. A member that conflicts with the batch so
# far is left out and runs alone. Returns 0 when a batch was dispatched.
lane_full_batch_build() {
  local attempt="$1" root="$2" base="$3" branch c num sha ref members='' tip='' out err
  shift 3
  local -a alone=() in=()
  LANE_BATCH_SEQ=$((LANE_BATCH_SEQ + 1))
  branch="lane/batch-${GITHUB_RUN_ID:-0}-$attempt-$LANE_BATCH_SEQ"
  [ -n "$root" ] || root="${GITHUB_RUN_ID:-0}-$LANE_BATCH_SEQ"
  if [ "$DRY_RUN" = "true" ]; then
    echo "lane: dry-run — would build $branch on ${base:0:8} from $* and dispatch $FULL_WORKFLOW on it"
    return 1
  fi
  # `</dev/null`: the call needs no input, and `quotes_what_github_actually_said`
  # counts the merge-path captures by their exact `--silent 2>&1)` ending.
  if ! err="$(gh api -X POST "repos/$R/git/refs" -f ref="refs/heads/$branch" -f sha="$base" --silent 2>&1 </dev/null)"; then
    echo "::warning::lane: could not create $branch: ${err//$'\n'/ } — nothing batched this pass"
    return 1
  fi
  tip="$base"
  # The full workflow as the base has it. A head that changes it is batched
  # alone (F3): the batch would otherwise run — and vouch with — a full tier
  # its own member wrote. Unreadable is "changed".
  local wf_base wf_now wfpath=".github/workflows/$FULL_WORKFLOW"
  wf_base="$(gh api "repos/$R/contents/$wfpath?ref=$base" --jq '.sha' 2>/dev/null)" || wf_base=''
  for c in "$@"; do
    IFS=: read -r num sha ref <<<"$c"
    if out="$(gh api -X POST "repos/$R/merges" -f base="$branch" -f head="$sha" \
      -f commit_message="$(printf 'merge-lane batch: #%s %s\n\n%s' "$num" "$sha" "$(lane_batch_manifest_line "$base" "$attempt" "$root" "${members:+$members,}$num:$sha")")" \
      --jq '.sha // ""' 2>&1)" && [[ "$out" =~ ^[0-9a-f]{40}$ ]]; then
      wf_now="$(gh api "repos/$R/contents/$wfpath?ref=$out" --jq '.sha' 2>/dev/null)" || wf_now=''
      if [ -z "$wf_base" ] || [ "$wf_now" != "$wf_base" ]; then
        echo "lane: #$num changes $wfpath (or it could not be read) — taken back out of $branch; it runs $FULL_WORKFLOW alone"
        alone+=("$c")
        if ! gh api -X PATCH "repos/$R/git/refs/heads/$branch" -f sha="$tip" -F force=true --silent 2>/dev/null; then
          echo "::warning::lane: could not reset $branch after taking #$num out — the batch is abandoned; its heads run alone"
          LANE_BATCH_DELETE+=("$branch")
          for cc in "${in[@]}" "${alone[@]}"; do IFS=: read -r num sha ref <<<"$cc"; lane_full_dispatch_one "$num" "$sha" "$ref"; done
          return 1
        fi
        continue
      fi
      tip="$out"
      members="${members:+$members,}$num:$sha"
      in+=("$c")
    else
      # A 409 is a conflict with what the batch already holds. Anything else —
      # an empty 204, a 5xx — is not a merge either; that head runs alone.
      echo "lane: #$num left out of $branch (${out//$'\n'/ }) — it runs $FULL_WORKFLOW alone"
      alone+=("$c")
    fi
  done
  for c in "${alone[@]}"; do IFS=: read -r num sha ref <<<"$c"; lane_full_dispatch_one "$num" "$sha" "$ref"; done
  if [ -z "$members" ]; then
    LANE_BATCH_DELETE+=("$branch")
    return 1
  fi
  if err="$(GH_TOKEN="$LANE_RERUN_TOKEN" LANE_SNAP='' LANE_REPLAY='' gh api -X POST "repos/$R/actions/workflows/$FULL_WORKFLOW/dispatches" -f ref="$branch" -f "inputs[pr]=batch" -f "inputs[head-sha]=$tip" -f "inputs[members]=$members" -f "inputs[base-sha]=$base" 2>&1)"; then
    echo "::notice::lane: dispatched $FULL_WORKFLOW on $branch @ ${tip:0:8} for ${members//,/ } (attempt $attempt, base ${base:0:8})"
    for c in ${members//,/ }; do LANE_FULL_DISPATCHED[${c#*:}]=1; done
    return 0
  fi
  LANE_BATCH_DELETE+=("$branch")
  if [ "$(lane_full_dispatch_refused "${err//$'\n'/ }")" = "update:behind(full-workflow-missing)" ]; then
    echo "::warning::lane: $FULL_WORKFLOW refused the batch dispatch (${err//$'\n'/ }) — it must declare string inputs 'members' and 'base-sha' (docs/merge-lane.md, \"Batching the full tier\"); its members run alone"
    for c in "${in[@]}"; do IFS=: read -r num sha ref <<<"$c"; lane_full_dispatch_one "$num" "$sha" "$ref"; done
  else
    echo "::warning::lane: could not dispatch $FULL_WORKFLOW on $branch: ${err//$'\n'/ } — tried again next pass"
  fi
  return 1
}

# lane_full_batch_check <num> <head> <conclusion> <summary> <details-url> — the
# `full-check` check-run on a MEMBER's head, as the merge App. Returns 1 when
# GitHub refused it: nothing that depends on it happens.
lane_full_batch_check() {
  local err
  if err="$(gh api -X POST "repos/$R/check-runs" -f name="$FULL_CHECK" -f head_sha="$2" -f status=completed \
    -f conclusion="$3" -f details_url="$5" -f "output[title]=$FULL_CHECK: $3 (batched)" -f "output[summary]=$4" --silent 2>&1 </dev/null)"; then
    return 0
  fi
  echo "::warning::lane: could not post '$FULL_CHECK' ($3) on #$1 @ ${2:0:8}: ${err//$'\n'/ } — the merge App needs 'Checks: Read & write', accepted on this installation"
  return 1
}

# lane_full_batch_step <merges-allowed> — after the walk, in the deciding walk
# only: settle every live batch, start the next one, delete what is done.
# Sets LANE_BATCH_MERGED to the merges it made, which count as actions.
lane_full_batch_step() {
  local allowed="$1" entry branch tip status conclusion url base attempt root members verdict
  local m pr head f tipnow chain k i merged_now ok expect msha parent st ref
  local -a mem=() chainargs=() fresh=() keep=() halves=() sel=()
  declare -A HEAD_NOW=() REF_NOW=()
  LANE_BATCH_MERGED=0
  [ "${FULL_BATCH_MAX:-0}" -gt 0 ] && [ "$LANE_WALK_ROLE" = decide ] || return 0
  lane_full_batch_load
  [ -z "$LANE_BATCH_UNREAD" ] || { LANE_BATCH_NEXT=(); return 0; }
  for entry in "${LANE_BATCHES[@]}"; do
    read -r branch tip status conclusion url base attempt root members <<<"$entry"
    verdict="$(lane_batch_verdict "$status" "$conclusion" "$attempt" "$members" "" "")"
    [ "$verdict" != wait ] || { echo "lane: $branch — $FULL_WORKFLOW ${status} for ${members//,/ }"; continue; }
    # Every member read fresh: open, merged, on which head, merged as what.
    IFS=, read -r -a mem <<<"$members"
    chainargs=() ok=ok
    for m in "${mem[@]}"; do
      pr="${m%%:*}" head="${m#*:}"
      if ! mapfile -t fresh < <(LANE_SNAP='' gh api "repos/$R/pulls/$pr" \
        --jq '.state, (.merged | tostring), (.merge_commit_sha // "-"), .head.sha, .head.ref' 2>/dev/null) || [ "${#fresh[@]}" -ne 5 ]; then
        chainargs+=("$pr:$head:unread:-:-")
        continue
      fi
      HEAD_NOW[$pr]="${fresh[3]}" REF_NOW[$pr]="${fresh[4]}"
      parent=-
      if [ "${fresh[1]}" = true ]; then
        parent="$(LANE_SNAP='' gh api "repos/$R/commits/${fresh[2]}" --jq '.parents[0].sha' 2>/dev/null)" || parent=-
      elif [ "${fresh[0]}" != open ] || [ "${fresh[3]}" != "$head" ]; then
        [ "$ok" != ok ] || ok="moved:#$pr"
      fi
      chainargs+=("$pr:$head:${fresh[1]}:${fresh[2]}:${parent:--}")
    done
    chain=''
    if [ "$conclusion" = success ]; then
      if tipnow="$(lane_read_base_tip)"; then chain="$(lane_batch_chain "$base" "$tipnow" "${chainargs[@]}")"; else chain="moved:unread"; fi
    fi
    verdict="$(lane_batch_verdict "$status" "$conclusion" "$attempt" "$members" "$chain" "$ok")"
    echo "lane: $branch ($FULL_WORKFLOW $conclusion, attempt $attempt, ${members//,/ }) — $verdict${url:+ $url}"
    case "$verdict" in
      vouch:*)
        k="${verdict#vouch:}" expect="$tipnow"
        # THE ONLY PATH THAT POSTS A GREEN `full-check`, and only after reading
        # a COMPLETED, SUCCESSFUL run of `full-workflow` whose head is this
        # `lane/batch-*` branch AT the tip that carries the manifest. A member
        # is vouched only if that tip CONTAINS its head: a manifest naming a
        # head the tested tree does not hold vouches for nothing.
        for ((i = k; i < ${#mem[@]}; i++)); do
          head="${mem[i]#*:}"
          if [ "$(LANE_SNAP='' gh api "repos/$R/compare/$head...$tip" --jq '.behind_by' 2>/dev/null)" != 0 ]; then
            echo "::warning::lane: $branch's tip ${tip:0:8} does not contain #${mem[i]%%:*}'s head ${head:0:8} — not vouched; the batch is deleted"
            LANE_BATCH_DELETE+=("$branch")
            continue 2
          fi
        done
        # A RED ANSWER ALWAYS STOPS: a batch tested on a tip that has since
        # answered red is not merged onto it; the base fix comes first.
        # `:-` on both: this function is also lifted into harnesses that set
        # neither, and an unset name under `set -u` would abort the step.
        if [ -n "${LANE_BASE_RED:-}" ]; then
          echo "lane: $branch is green, but $LANE_BASE is red at ${tipnow:0:8} — not merged onto a red base"
          continue
        fi
        # NO BASE-HEALTH WAIT, AT THE FIRST MEMBER OR BETWEEN THEM. The chain
        # above proved the tip is the batch's base or its own last merge, so
        # each merge reproduces the sequence the full run tested; the pass let
        # the queue be read on a silent tip for exactly this.
        if [ -n "${LANE_TIP_UNVOUCHED:-}" ]; then
          echo "::notice::lane: $branch merges onto ${tipnow:0:8} before its base-health check answers ('$LANE_TIP_UNVOUCHED') — that tip is the batch's base or its own last merge, so the merges reproduce the sequence $FULL_WORKFLOW tested"
        fi
        if [ "$DRY_RUN" = "true" ]; then
          echo "lane: dry-run — would vouch and merge ${members//,/ } from $branch"
          continue
        fi
        merged_now=0
        for ((i = k; i < ${#mem[@]}; i++)); do
          pr="${mem[i]%%:*}" head="${mem[i]#*:}"
          if [ "$LANE_BATCH_MERGED" -ge "$allowed" ]; then
            echo "lane: $branch — max-actions reached; #$pr and the rest merge on the next run (its own merges are all that moved the base)"
            break
          fi
          lane_full_batch_check "$pr" "$head" success "vouched by batch ${tip:0:12}, run $url — $FULL_CHECK passed on the combined result of ${members//,/ } on ${base:0:12}" "$url" || break
          lane_take_action "$pr" "$head" "merge:batch $branch" || break
          LANE_BATCH_MERGED=$((LANE_BATCH_MERGED + 1)) merged_now=$((merged_now + 1))
          # Re-read before the next: the base must be this merge and nothing
          # else, or the rest is no longer the tree the full run tested.
          msha="$(LANE_SNAP='' gh api "repos/$R/pulls/$pr" --jq '.merge_commit_sha // ""' 2>/dev/null)" || msha=''
          parent="$(LANE_SNAP='' gh api "repos/$R/commits/$msha" --jq '.parents[0].sha' 2>/dev/null)" || parent=''
          if [ -z "$msha" ] || [ "$parent" != "$expect" ] || [ "$(lane_read_base_tip)" != "$msha" ]; then
            echo "::warning::lane: $LANE_BASE moved by more than #$pr's merge — the rest of $branch is not merged; it is rebuilt"
            break
          fi
          expect="$msha"
        done
        [ "$((k + merged_now))" -lt "${#mem[@]}" ] || LANE_BATCH_DELETE+=("$branch")
        ;;
      rebuild:*)
        LANE_BATCH_DELETE+=("$branch")
        ;;
      split)
        LANE_BATCH_DELETE+=("$branch")
        keep=()
        for m in "${mem[@]}"; do [ "${HEAD_NOW[${m%%:*}]:-}" != "${m#*:}" ] || keep+=("$m"); done
        mapfile -t halves < <(lane_batch_split "$(IFS=,; echo "${keep[*]}")")
        for f in "${halves[@]}"; do
          [ -n "$f" ] || continue
          sel=()
          for m in ${f//,/ }; do sel+=("$m:${REF_NOW[${m%%:*}]}"); done
          if [ "$LANE_BATCH_MERGED" -eq 0 ]; then lane_full_batch_build "$((attempt + 1))" "$root" "$LANE_PASS_BASE" "${sel[@]}" || true; fi
        done
        ;;
      red)
        LANE_BATCH_DELETE+=("$branch")
        pr="${members%%:*}" head="${members#*:}"
        if [ "${HEAD_NOW[$pr]:-}" = "$head" ] && [ "$DRY_RUN" != "true" ]; then
          lane_full_batch_check "$pr" "$head" failure "$FULL_CHECK failed on batch ${tip:0:12} ($url), which held only this pull request on ${base:0:12}" "$url" \
            && lane_comment_full_red_once "$pr" "$head"
        fi
        ;;
      alone)
        LANE_BATCH_DELETE+=("$branch")
        for m in "${mem[@]}"; do
          pr="${m%%:*}" head="${m#*:}"
          [ "${HEAD_NOW[$pr]:-}" != "$head" ] || lane_full_dispatch_one "$pr" "$head" "${REF_NOW[$pr]}"
        done
        ;;
    esac
  done

  # THE NEXT BATCH, from the heads the walk found ready — onto the tip this
  # pass read, so never after this pass merged anything (the next pass reads
  # the new one).
  if [ "$LANE_BATCH_MERGED" -eq 0 ] && [ "${#LANE_BATCH_NEXT[@]}" -gt 0 ]; then
    mapfile -t sel < <(lane_batch_select "$FULL_BATCH_MAX" "${LANE_BATCH_NEXT[@]}")
    if [ "${#sel[@]}" -ge 2 ]; then
      lane_full_batch_build 1 '' "$LANE_PASS_BASE" "${sel[@]}" || true
    elif [ "${#LANE_BATCH_NEXT[@]}" -eq 1 ]; then
      IFS=: read -r pr head ref <<<"${LANE_BATCH_NEXT[0]}"
      lane_full_dispatch_one "$pr" "$head" "$ref"
    fi
  fi

  # Taken: what this pass found ready is either in a batch now or the next
  # pass finds it ready again. Never carried, so a pass cannot batch a head on
  # an answer an earlier pass read.
  LANE_BATCH_NEXT=()

  # Housekeeping, bounded. A 404/422 is a branch already gone.
  st=0
  for branch in "${LANE_BATCH_DELETE[@]}"; do
    [ "$st" -lt "$FULL_BATCH_DELETE_MAX" ] || { echo "lane: $(( ${#LANE_BATCH_DELETE[@]} - st )) finished batch branch(es) left for the next pass"; break; }
    st=$((st + 1))
    if [ "$DRY_RUN" = "true" ]; then echo "lane: dry-run — would delete $branch"; continue; fi
    lane_batch_branch_name "$branch" || { echo "lane: refusing to delete '$branch' — not a batch branch name the lane makes"; continue; }
    gh api -X DELETE "repos/$R/git/refs/heads/$branch" --silent 2>/dev/null || echo "lane: could not delete $branch — tried again next pass"
  done
  return 0
}

# ---------------------------------------------------------------------------
# lane_base_read_required_failing — which REQUIRED checks fail on a red tip.
#
#   lane_base_read_required_failing <base-sha>
#
# Fills `LANE_BASE_REQ_FAILING`. Only asked when a check failing on the base is
# outside the required list (#1482): `base-health-checks` may name a push-only
# summary that no pull request ever reports, and what it summarises — the
# required checks that are red on the same tip — is what a repair must turn
# green instead. Read as a base tip (`BASE_TIP_READ`), so a superseded run is
# not a failure; the diagnostics file is left alone, it was printed already.
# Unreadable reads record nothing, so nothing stands in, and the repair waits.
lane_base_read_required_failing() {
  local states="$LANE_TMP/base-required-states"
  : >"$states"
  local BASE_TIP_READ=1 LANE_BASE_DIAG=''
  lane_record_states_of "$1" "$states" "${REQUIRED[@]}"
  mapfile -t LANE_BASE_REQ_FAILING < <(sed -n 's/^failed //p' "$states")
}

lane_name_in() { # <name> <list>...
  local want="$1" n
  shift
  for n in "$@"; do
    [ "$n" = "$want" ] && return 0
  done
  return 1
}

# ---------------------------------------------------------------------------
# HAS ANYTHING VOUCHED FOR THIS TIP SINCE THE LAST THING THAT LANDED ON IT?
#
# The halt above asks one question — is the base RED — and it is asked once, at
# the top of a pass, about the tip as it stood then. Neither of those is enough
# on its own once a pass can merge several pull requests.
#
# A pass on a non-strict base drains a batch without re-reading the world, and
# the argument for that (see the batch) is that a merge cannot make another pull
# request's checks any less green — they were reported against ITS head, which
# nothing here touched. That argument is sound and it does not reach THIS gate,
# which is the one thing in the lane that reads a commit no pull request owns.
# Two branches each green and broken TOGETHER produce exactly the gap: the first
# merge turns the base red, and the rest of the batch lands on it before any
# post-merge job has said a word. Observed on Apigee-Portal on 2026-08-26 —
# #3568 and #3556, an hour apart, both green alone, opposite decisions about the
# same accept-set — the failure this gate exists for, arriving through the batch
# added to make the gate affordable to run.
#
# So on an ARMED base the tip must have answered GREEN before anything else is
# merged onto it. Asked in both places, which is what closes it: between merges
# in a batch, and at the top of every pass — because the run loop starts another
# pass immediately, and a rule enforced only inside the batch would be undone by
# the next iteration of the loop around it.
#
# ARMED-NESS IS DECIDED AT THE TOP OF THE PASS, NOT HERE, AND THAT IS THE WHOLE
# SUBTLETY. Seconds after a merge the post-merge run usually does not exist yet,
# so its checks read as MISSING on the new tip — byte-for-byte what an unarmed
# repository reads like, forever. Asking "is anything watching this base?" of a
# tip one second old always answers no. Asking it of the tip the pass STARTED on
# answers correctly, and that is the answer carried in here.
#
# AND IT WAITS ON A CLOCK, NOT FOREVER. `unanswered` is not rare and it is not
# always transient: the job answering for the tip is keyed to supersede itself,
# so on a busy base its run is routinely cancelled before it reports, and a rule
# that waited unconditionally for green would wedge the lane hardest exactly
# where it merges most. Past `BASE_HEALTH_GRACE` the tip is taken as unvouchable
# and the lane proceeds under the original fail-open rule, loudly. That bounds
# the wait; it does not pretend the answer arrived.
# ---------------------------------------------------------------------------
# DID ANYTHING RECENT ENOUGH ANSWER FOR THIS BASE, IF NOT FOR THIS COMMIT?
#
# Walks the base's history newest-first from the commit below the tip and stops
# at the FIRST ancestor that has an answer. Three outcomes, and the middle one
# is the reason this is a walk rather than an age test:
#
#   0  an ancestor inside the window answered GREEN — the base is not broken,
#      which is the only question this gate asks
#   1  an ancestor inside the window answered RED — halt, and do NOT keep
#      walking for an older green one. A red answer is not noise to be searched
#      past; it is the answer, and the tip is a descendant of the commit that
#      carries it.
#   2  nothing inside the window answered either way — the caller falls through
#      to the grace clock, exactly as it did before this existed
#
# BOUNDED TWICE, BY AGE AND BY HOPS, because the two bound different failures.
# The age bound is the honest one — an answer from an hour ago does not describe
# `main` now. The hop bound is about cost: each ancestor is two paginated check
# reads, and a base nothing has answered for would otherwise spend a pass
# proving it. Either bound reached ends the walk at 2.
#
# `LANE_BASE_VERDICT` is clobbered by the reads here and RESTORED by the caller,
# which is the one place that knows what it is supposed to describe.
lane_base_window_answers() { # <tip-sha>
  local tip="$1" now sha at age hops=0 commits
  now="$(date -u +%s)"
  # One page, deliberately unpaginated: the walk is capped at
  # `BASE_HEALTH_MAX_HOPS` anyway, and a `--paginate` here would read the whole
  # history of the base to throw all but the first few rows away.
  if ! commits="$(gh api "repos/$R/commits?sha=$LANE_BASE&per_page=$((BASE_HEALTH_MAX_HOPS + 1))" \
    --jq '.[] | .sha + " " + .commit.committer.date' 2>/dev/null)" || [ -z "$commits" ]; then
    echo "lane: could not read the recent history of $LANE_BASE — the staleness window is unusable this pass, falling back to the grace clock"
    return 2
  fi
  while read -r sha at; do
    [ -n "$sha" ] || continue
    # The tip is what the caller already read and found unanswered. It is in
    # this list because the list is the base's history, not because it is a
    # candidate.
    [ "$sha" != "$tip" ] || continue
    [ "$hops" -lt "$BASE_HEALTH_MAX_HOPS" ] || break
    hops=$((hops + 1))
    # An unparseable date resolves to epoch, so the age is enormous and the walk
    # STOPS — the opposite direction from the grace clock's fallback, and for the
    # opposite reason. There, an unbounded wait was the worse failure; here, the
    # permissive reading would let a commit whose date the lane cannot read vouch
    # for the tip, which is the thing this window has to be conservative about.
    age=$(( now - $(date -u -d "$at" +%s 2>/dev/null || echo 0) ))
    [ "$age" -lt "$BASE_HEALTH_MAX_STALENESS" ] || break
    lane_base_is_broken "$sha" || true
    case "$LANE_BASE_VERDICT" in
      healthy)
        echo "::notice::lane: ${tip:0:8} has not answered yet, but ${sha:0:8} — ${age}s old, ${hops} commit(s) back — answered green, so the base is not broken. Merging on that, within the ${BASE_HEALTH_MAX_STALENESS}s staleness window."
        return 0
        ;;
      broken)
        echo "::warning::lane: not merging — ${tip:0:8} has not answered, and its ancestor ${sha:0:8} (${age}s old) is FAILING its base-health checks. The tip inherits that until something says otherwise."
        return 1
        ;;
    esac
  done <<<"$commits"
  return 2
}

# ---------------------------------------------------------------------------
# MAY THIS UNANSWERED TIP RIDE THE NEWEST GREEN ANSWER BELOW IT?
# (`merges-per-verdict`, only when it is above 1)
#
# Walks the FIRST-PARENT history of the tip down at most N-1 commits (and never
# past `BASE_HEALTH_MAX_HOPS`) and stops at the first commit that answered.
# A commit h hops below the tip that answered green has h merges stacked on it,
# the tip included; one more is allowed while h < N. Read from the base every
# time, so a second lane run sees the merges the first one made.
#
#   0  a green answer h < N commits down — merge, and LANE_VERDICT_SHARE says
#      `<h+1>/<N> on <green sha>`
#   1  a RED answer on the way down — halt; it is never walked past
#   2  the history could not be read, or left the page — today's path decides
#   3  N-1 commits down and nothing green — the allowance is used up; wait for a
#      real answer (and the staleness window may not speak for it either)
#
# `LANE_BASE_VERDICT` is clobbered by the reads here and RESTORED by the caller.
lane_verdict_share() { # <tip-sha>
  local tip="$1" rows cur parent h=0 limit sha p
  local -A first_parent=()
  limit=$((MERGES_PER_VERDICT - 1))
  [ "$limit" -le "$BASE_HEALTH_MAX_HOPS" ] || limit="$BASE_HEALTH_MAX_HOPS"
  if ! rows="$(gh api "repos/$R/commits?sha=$tip&per_page=$((limit + 1))" \
    --jq '.[] | .sha + " " + (.parents[0].sha // "-")' 2>/dev/null)" || [ -z "$rows" ]; then
    echo "lane: could not read the history below ${tip:0:8} — merges-per-verdict cannot count this pass"
    return 2
  fi
  while read -r sha p; do
    if [ -n "$sha" ]; then first_parent[$sha]="$p"; fi
  done <<<"$rows"
  cur="$tip"
  while [ "$h" -lt "$limit" ]; do
    parent="${first_parent[$cur]:-}"
    if [ -z "$parent" ] || [ "$parent" = - ]; then
      echo "lane: the first-parent history below ${tip:0:8} left the page after $h commit(s) — merges-per-verdict cannot count this pass"
      return 2
    fi
    h=$((h + 1))
    lane_base_is_broken "$parent" || true
    case "$LANE_BASE_VERDICT" in
      healthy)
        LANE_VERDICT_SHARE="$((h + 1))/$MERGES_PER_VERDICT on ${parent:0:12}"
        echo "lane: ${tip:0:8} has not answered, but ${parent:0:8}, $h commit(s) below it, answered green — merge $((h + 1)) of the $MERGES_PER_VERDICT that answer may carry (merges-per-verdict)"
        return 0
        ;;
      broken)
        echo "::warning::lane: not merging — ${tip:0:8} has not answered, and ${parent:0:8}, $h commit(s) below it, is FAILING its base-health checks. The tip inherits that until something says otherwise."
        return 1
        ;;
    esac
    cur="$parent"
  done
  echo "lane: nothing within $limit commit(s) below ${tip:0:8} answered green — merges-per-verdict $MERGES_PER_VERDICT is used up; waiting for a real answer"
  return 3
}

lane_base_is_vouched() {
  local sha="$1" committed_at="$2" age now
  # Set when the refusal below is a RED answer (the tip, or an ancestor inside
  # the staleness window) rather than a silent one. Only a silent tip may be
  # passed by a merge the full tier already tested (`lane_tested_tip`).
  LANE_VOUCH_RED=''
  LANE_VERDICT_SHARE=''
  # Not armed: nothing answers for this base at all, so there is nothing to wait
  # for and #450's batch is the point. Most of the fleet, and it is unchanged.
  [ -n "$LANE_BASE_ARMED" ] || return 0
  # The top of a pass has read this exact tip a moment ago to decide the halt;
  # reading it again is two calls of the shared App quota for the same answer.
  # Consumed once, so the batch's post-merge call always reads its new tip.
  if [ "$sha" != "$LANE_BASE_JUST_READ" ]; then
    lane_base_is_broken "$sha" || true
  fi
  LANE_BASE_JUST_READ=''
  # Spelled as `if`, not `[ … ] && return`: that form is only survivable under
  # `set -e` because every caller happens to invoke this as an `if` condition,
  # and the next one that does not would turn a wait into a silent exit.
  if [ "$LANE_BASE_VERDICT" = 'healthy' ]; then
    # A real green answer starts (or restarts) a vouch chain at depth 0.
    if [ "${MERGED_RESULT_VOUCH_MAX:-0}" -gt 0 ]; then LANE_TIP_DEPTH[$sha]=0; fi
    return 0
  fi
  # `broken` never rides the grace window out. The pass-level halt above owns
  # that case and says so in its own words; reaching it here means a merge in
  # THIS batch turned the base red, which is the whole point of stopping.
  # Before the vouch below, deliberately: a vouched tip that answers red halts.
  if [ "$LANE_BASE_VERDICT" = 'broken' ]; then
    LANE_VOUCH_RED=1
    return 1
  fi
  # A TIP THIS RUN'S OWN MERGED-RESULT CHECK VOUCHED FOR (`merged-result-vouch-max`).
  # Green for this run only; it has not answered, and base health keeps running
  # behind it. Off, and the array never written, while the input is 0.
  if [ "${MERGED_RESULT_VOUCH_MAX:-0}" -gt 0 ] && [ "${LANE_TIP_DEPTH[$sha]:-0}" -gt 0 ]; then
    echo "lane: ${sha:0:8} has not answered ('$LANE_BASE_VERDICT'), but this run's merged-result check vouched for it (chain ${LANE_TIP_DEPTH[$sha]}/$MERGED_RESULT_VOUCH_MAX) — treated as green for this run"
    return 0
  fi
  # ONE GREEN ANSWER MAY CARRY UP TO N MERGES (`merges-per-verdict`). Off, and
  # nothing read, at 1. Counted from the base's history, so it holds across
  # runs. Used up (3), it also closes the staleness window below: an older green
  # answer must not carry more than N merges just because a new run started.
  local share_rc=2
  if [ "${MERGES_PER_VERDICT:-1}" -gt 1 ]; then
    local share_tip_verdict="$LANE_BASE_VERDICT"
    share_rc=0
    lane_verdict_share "$sha" || share_rc=$?
    LANE_BASE_VERDICT="$share_tip_verdict"
    if [ "$share_rc" -eq 0 ]; then return 0; fi
    if [ "$share_rc" -eq 1 ]; then LANE_VOUCH_RED=1; return 1; fi
  fi
  # A RECENT ANCESTOR MAY ANSWER FOR A TIP THAT HAS NOT. Off unless the caller
  # opted in, and closed for the rest of a run in which the lane has merged —
  # both conditions are argued where the knob is declared. `lane_base_verdict`
  # is left describing the TIP either way, because that is what every message
  # below and around this function names.
  if [ "$BASE_HEALTH_MAX_STALENESS" -gt 0 ] && [ -z "$LANE_MERGED_THIS_RUN" ] && [ "$share_rc" -ne 3 ]; then
    local tip_verdict="$LANE_BASE_VERDICT" window_rc=0
    lane_base_window_answers "$sha" || window_rc=$?
    LANE_BASE_VERDICT="$tip_verdict"
    # 0 vouched, 1 an ancestor inside the window is RED, 2 nothing inside it
    # answered — only the last falls through to the grace clock below.
    case "$window_rc" in
      0) return 0 ;;
      1) LANE_VOUCH_RED=1; return 1 ;;
    esac
  fi
  now="$(date -u +%s)"
  # An unparseable date resolves to epoch, so the age is enormous and the lane
  # PROCEEDS. Deliberate: a wait this cannot bound is a wait that never ends,
  # and stalling every merge in a repository over a date format is a worse
  # failure than falling back to the fail-open rule that governed before this.
  age="$(( now - $(date -u -d "$committed_at" +%s 2>/dev/null || echo 0) ))"
  if [ "$age" -ge "$BASE_HEALTH_GRACE" ]; then
    echo "::warning::lane: nothing has answered for ${sha:0:8} in ${age}s (grace ${BASE_HEALTH_GRACE}s) — proceeding unvouched. A base-health job that never reports leaves this gate inert; check that it is not being cancelled before it finishes."
    return 0
  fi
  # A clock hold. The health job's completion wakes the lane when it reports.
  # When it never reports, this grace clears with no event, so the run loop
  # is told when (#1402).
  LANE_CLOCK_CLEARS_AT="$(lane_clock_earliest "$LANE_CLOCK_CLEARS_AT" "$((now + BASE_HEALTH_GRACE - age))")"
  return 1
}

# lane_tested_tip <tip> <num> <head> <tip-verdict> — 0 when merging <head> onto
# <tip>, whose base-health check has not answered, makes exactly the tree the
# full tier already tested; 1 otherwise, with one line saying why. The decision
# is the pure `lane_tested_tip_verdict`; this gathers its two facts, live:
# whether the head contains the tip, and who posted `full-check` on the head.
# No call is made without a full tier, or on a tip that answered red.
lane_tested_tip() {
  local tip="$1" num="$2" head="$3" tipv="$4" behind='' fc='' enc v
  if [ -n "$FULL_CHECK" ] && [ "$tipv" != broken ]; then
    behind="$(LANE_SNAP='' LANE_REPLAY='' gh api "repos/$R/compare/$tip...$head?per_page=1" --jq '.behind_by' 2>/dev/null </dev/null)" || behind=''
    if [ "$behind" = 0 ]; then
      enc="$(jq -rn --arg s "$FULL_CHECK" '$s|@uri')"
      fc="$(LANE_SNAP='' LANE_REPLAY='' gh api "repos/$R/commits/$head/check-runs?check_name=$enc&filter=latest&per_page=1" \
        --jq '(.check_runs[0].conclusion // "-") + " " + (.check_runs[0].app.slug // "-")' 2>/dev/null </dev/null)" || fc=''
    fi
  fi
  v="$(lane_tested_tip_verdict "$FULL_CHECK" "$tipv" "$behind" "${fc%% *}" "${fc#* }")"
  if [ "$v" = tested ]; then
    echo "::notice::lane: #$num merges onto ${tip:0:8} before its base-health check answers ('$tipv') — its head ${head:0:8} contains that tip and '$FULL_CHECK' passed on it, so the merge is exactly the tree the full tier tested"
    return 0
  fi
  echo "lane: #$num waits for ${tip:0:8} to answer ('$tipv') — ${v#untested:}"
  return 1
}


# ---------------------------------------------------------------------------
# One pass: read every candidate, rank them, act on the best one.
# Returns 0 if it acted, 1 if there was nothing to do.
# ---------------------------------------------------------------------------
one_pass() {
  local base_sha

  # THE BASE AS IT STOOD WHEN THIS PASS READ THE WORLD.
  #
  # Everything below — `behind_by` above all — is a statement about this
  # commit. The `concurrency` group serialises merge-lane runs against each
  # other, but it says nothing about a human pushing to the base, or an admin
  # merge, or a release workflow committing. Any of those between the
  # comparison and the merge call would land a head that was verified against
  # a base that no longer exists, and `sha=` would not notice: it pins the
  # head. So the tip is captured here and re-read immediately before acting.
  # FATAL, NOT "NOTHING TO DO". Every other `return 1` here means the lane
  # looked and found nothing actionable, and the run is rightly green. This one
  # means the lane could not look at all — a token without access, a base that
  # does not exist, a missing `gh` — and a green run saying "0 actions" is
  # indistinguishable from a healthy quiet day. That is exactly how seven
  # repositories reported a working lane for a morning while merging nothing.
  # The commit DATE comes back on the same call, and is what bounds the wait in
  # `lane_base_is_vouched`. Read here rather than there so the wait is measured
  # from when the tip was created, not from when the lane happened to look.
  local base_read base_at base_err base_cause
  base_err="$(mktemp)"
  if ! base_read="$(gh api "repos/$R/commits/$LANE_BASE" --jq '.sha + " " + .commit.committer.date' 2>"$base_err")" \
    || [ -z "$base_read" ]; then
    if base_cause="$(lane_read_cause "$base_err" "$LANE_QUOTA")"; then
      echo "lane: cannot read the tip of $LANE_BASE — $base_cause"
    else
      echo "lane: cannot read the tip of $LANE_BASE — the lane is blind, not idle"
    fi
    rm -f "$base_err"
    LANE_FATAL=1
    return 1
  fi
  rm -f "$base_err"
  read -r base_sha base_at <<<"$base_read"
  LANE_PASS_BASE="$base_sha"

  # Counted for the log only: a head carried forward says which pass settled it.
  LANE_PASS_NO=$((LANE_PASS_NO + 1))

  # Every pass starts with no clock hold. Only a hold THIS pass saw may keep the
  # run waiting.
  LANE_CLOCK_CLEARS_AT=''

  lane_resolve_strict

  # Reset here, at the top of the pass, and never once per run. Every pass
  # re-reads the world, so the LAST pass is the only one describing the world as
  # it is now; the earlier ones describe a world that a merge has already
  # changed. Above the early return as well as above the loop, or a pass that
  # finds nothing open would publish the previous pass's rows as if they were
  # still there.
  QUEUE_ROWS=()

  # Above the walk, not inside it. A halted lane merges nothing, so reading a
  # hundred pull requests to decide that would be a hundred calls spent on an
  # answer already known — and the snapshot still renders, carrying the reason.
  LANE_HALT_REASON=''
  LANE_BASE_RED=''
  LANE_BASE_FAILING=()
  LANE_BASE_REQ_FAILING=()
  # One base-health dispatch a pass (#1830): cleared with the rest of the pass.
  LANE_BASE_DISPATCH_SPENT=''
  # Read once, and BOTH answers taken from it: whether to halt, and whether
  # anything answers for this base at all. The second is what the batch consults
  # after each merge, and it has to be decided here — on a tip old enough for a
  # post-merge run to exist — rather than against the seconds-old tip a merge
  # just created. `broken` counts as armed: something is plainly reporting.
  #
  # A RED BASE HALTS EVERYTHING BUT ITS OWN FIX (#1443). Halting outright also
  # refused the one pull request that would clear the break — DataRetrival,
  # 2026-09-30, two hours with a green hotfix waiting until a human merged it.
  # So the walk still runs, and admits only a candidate `lane_base_fix_verdict`
  # accepts: green, built on this red tip, and passing what fails on it. Only
  # when the read cannot NAME a failing check does the pass stop here as before
  # — "passes what is failing" means nothing against an empty list.
  if lane_base_is_broken "$base_sha"; then
    LANE_HALT_REASON="a required check is FAILING on the tip of $LANE_BASE ($base_sha)"
    echo "::warning::lane: not merging — $LANE_HALT_REASON. Merging onto a base that is already red buries the commit that broke it. Fix the base, or re-run its checks if the failure was infrastructure; the lane resumes on its own once they pass."
    mapfile -t LANE_BASE_FAILING < <(sed -n 's/^failed //p' "$LANE_BASE_STATES")
    lane_base_rerun_failed "$base_sha"
    if [ "${#LANE_BASE_FAILING[@]}" -eq 0 ]; then
      return 1
    fi
    LANE_BASE_RED=1
    local failing_list name
    failing_list="$(IFS=,; echo "${LANE_BASE_FAILING[*]}")"
    echo "lane: base is red on ${failing_list//,/, } — reading the queue for a pull request that fixes it; nothing else merges"
    # A failing name outside the required list may be a push-only summary no
    # pull request ever reports (#1482); read what it summarises.
    for name in "${LANE_BASE_FAILING[@]}"; do
      if ! lane_name_in "$name" "${REQUIRED[@]}"; then
        lane_base_read_required_failing "$base_sha"
        echo "lane: '$name' is not a required check — a candidate it never ran on shows the fix by passing the required checks failing on the base: ${LANE_BASE_REQ_FAILING[*]:-(none — so the lane runs $name on the first green, up-to-date candidate itself, #1830)}"
        break
      fi
    done
  fi

  # Taken from the read that just happened, and taken HERE rather than against
  # any tip a merge below creates. Seconds after a merge the post-merge run does
  # not exist yet, so its checks read as MISSING on the new tip — byte-for-byte
  # what an unarmed repository reads like, forever. Asked of a one-second-old
  # tip the question always answers "nothing is watching", which turns the gate
  # off precisely when it matters; asked of the tip this pass started on it
  # answers correctly.
  if [ "$LANE_BASE_VERDICT" = 'inert' ]; then LANE_BASE_ARMED=''; else LANE_BASE_ARMED=1; fi

  # NOT RED IS NOT THE SAME AS VOUCHED FOR. On an armed base, wait for the tip
  # to answer green before adding to it — here as well as inside the batch,
  # because the run loop starts the next pass immediately and a lane run
  # triggered seconds after another one's merge would otherwise walk straight
  # past a tip whose health nobody has reported yet.
  LANE_BASE_JUST_READ="$base_sha"
  LANE_TIP_UNVOUCHED=''
  LANE_VERDICT_SHARE=''
  # A red tip has answered — red — and is handled by the admission above, so
  # it is not waited on as if it were silent.
  if [ -z "$LANE_BASE_RED" ] && ! lane_base_is_vouched "$base_sha" "$base_at"; then
    LANE_HALT_REASON="the base-health check on the tip of $LANE_BASE ($base_sha) is '$LANE_BASE_VERDICT' — waiting for it to answer"
    # A MERGE THE FULL TIER ALREADY TESTED NEED NOT WAIT (`lane_tested_tip`).
    # With a full tier, the queue is still read on a silent tip: a candidate
    # whose head contains this tip and whose `full-check` run passed on it,
    # or a green batch built on it (`lane_full_batch_step`), merges as exactly
    # the tree that was tested. Nothing else is acted on until the tip
    # answers. A RED answer — this tip or an ancestor inside the window —
    # still stops the pass here, and so does a lane with no full tier.
    if [ -z "$FULL_CHECK" ] || [ -n "$LANE_VOUCH_RED" ]; then
      echo "::notice::lane: $LANE_HALT_REASON. Something answers for this base and has not yet answered for this commit; merging now would stack onto a tip nothing has vouched for. The lane resumes on its own, and proceeds regardless after ${BASE_HEALTH_GRACE}s."
      return 1
    fi
    LANE_TIP_UNVOUCHED="$LANE_BASE_VERDICT"
    echo "::notice::lane: $LANE_HALT_REASON. The queue is read anyway: only a merge '$FULL_CHECK' already tested on ${base_sha:0:8} — a head that contains it, or a green batch built on it — lands before it answers."
  fi
  # How many merges in a row base health lets this pass make, read NOW: the
  # first merge clears `LANE_VERDICT_SHARE`. A merged-result batch is never
  # wider than this, so it never clears more than the pass may merge.
  LANE_MRC_SHARE_ROOM="$(lane_merged_result_share_room "${LANE_BASE_ARMED:-}" "$LANE_BASE_VERDICT" "${LANE_VERDICT_SHARE:-}" "${MERGES_PER_VERDICT:-1}")"

  # Paginated: past a hundred open pull requests on one base, an unpaginated
  # read would make every candidate after the first page permanently invisible
  # — and drafts and red ones, which the lane can never clear, are exactly what
  # would sit on that page holding a green one out of sight forever.
  #
  # FIVE FIELDS, ONE PER LINE, NOT `@tsv` INTO `read`.
  #
  # `labels` is empty for an unlabelled pull request — the ORDINARY case — and
  # tab is IFS *whitespace*, so a tab split would collapse the run of two
  # delimiters and shift every field after it left. `mapfile` splits on newlines
  # only and keeps empty lines, so the field count is CHECKED rather than
  # inferred. Titles have their newlines flattened for the same reason: a
  # multi-line title would otherwise be read as several records.
  #
  # WHY THE LABEL AND THE TITLE ARE READ HERE RATHER THAN PER PULL REQUEST.
  #
  # They used to be read from `/pulls/<n>`, below, which meant the lane paid the
  # full per-candidate cost — a detail read, up to two more reads two seconds
  # apart, a base comparison, a head-commit read and two paginated check reads —
  # for every open pull request INCLUDING the ones it was about to skip for want
  # of a label. On `IntegrateIT`, where the label gate is on and the great
  # majority of the ~35 open pull requests do not carry it, that was almost the
  # entire cost of the pass, spent on candidates the lane had already decided
  # against. The list call returns both fields for free. Reading them here is
  # what lets the gate below run before anything else is spent.
  #
  # FAIL CLOSED. `gh api` writes the error BODY to stdout on a non-2xx, so the
  # exit status is kept: a failed list read that fell through as "no open pull
  # requests" would report a healthy, idle lane on a morning when it could not
  # see the queue at all.
  #
  # And it says WHY, for the reason the base comparison says why: on a schedule,
  # a missing App permission and a transient 5xx print the same line every
  # fifteen minutes forever, and nothing distinguishes them.
  #
  # ONE GRAPHQL READ A PAGE (#1541). The list comes from `lane_snapshot`, which
  # also writes every head's checks, suites, runs and statuses, and the
  # mergeability GitHub has computed, as the REST bodies the walk reads; the
  # `gh` wrapper answers those reads from it. A pass costs its pages plus the
  # reads the snapshot cannot answer, not five reads an open pull request. The
  # snapshot is this pass's only: it is replaced at the start of every pass.
  local prs_raw='' list_err walk_began
  walk_began="$(date -u +%s)"
  list_err="$(mktemp)"
  LANE_SNAP="$LANE_TMP/snap"
  rm -rf "$LANE_SNAP"
  if ! mkdir -p "$LANE_SNAP" 2>"$list_err" || ! prs_raw="$(lane_snapshot "$LANE_SNAP" 2>"$list_err")"; then
    LANE_SNAP=''
    # The first line names the cause when it is a quota refusal or a server
    # error (#1425): "blind" alone sent operators after a missing permission.
    local cause
    if cause="$(lane_read_cause "$list_err" "${LANE_QUOTA:+$LANE_QUOTA.graphql}")"; then
      echo "lane: cannot list the open pull requests on $LANE_BASE — $cause"
    else
      echo "lane: cannot list the open pull requests on $LANE_BASE — the lane is blind, not idle"
    fi
    echo "lane: the list read said: $(tr '\n' ' ' <"$list_err" | cut -c1-400)"
    rm -f "$list_err"
    LANE_FATAL=1
    return 1
  fi
  rm -f "$list_err"
  echo "lane: $(cat "$LANE_SNAP/summary" 2>/dev/null)"
  [ ! -s "$LANE_SNAP/parallel" ] || echo "lane: $(cat "$LANE_SNAP/parallel")"
  if [ -z "$prs_raw" ]; then
    echo "lane: no open pull requests on $LANE_BASE"
    return 1
  fi

  local pr_fields=()
  mapfile -t pr_fields <<<"$prs_raw"
  if [ $((${#pr_fields[@]} % 6)) -ne 0 ]; then
    echo "lane: the open-pull-request list returned ${#pr_fields[@]} field(s), which is not a whole number of 6-field records — the lane is blind, not idle"
    LANE_FATAL=1
    return 1
  fi

  local total=$((${#pr_fields[@]} / 6))
  local candidates=()
  # `-1`, not `0`, and the test below is `-ge 0`. A deadline that expired on the
  # very FIRST candidate truncates at index 0, and a `-gt 0` test would report
  # that pass — the worst one, the one that read nothing at all — as complete.
  local num sha draft i idx read_count=0 truncated_at=-1

  # EVERY HEAD IS READ AT ONCE, AND THEN JUDGED IN LIST ORDER.
  #
  # The walk below costs several reads per open pull request, and the winner is
  # known only when the last head has been read — so read one after another, a
  # green pull request waited for all of them. `lane_prefetch` runs that same
  # walk in a bounded number of background jobs that only record what they
  # read; `lane_walk` then runs it here, in order, answered from the
  # recordings. Whatever the walk decides, it decides in this second run.
  lane_prefetch "$total"
  lane_walk
}

# The base's tip, read live. Prints the sha and returns 0, or prints the error
# text and returns 1 when it could not be read. A transient failure is retried
# with a short backoff before it is called one, and stderr is captured so the
# reason reaches the log instead of vanishing (#1449).
LANE_BASE_READ_ATTEMPTS=3
lane_read_base_tip() {
  local attempt out err_file rc
  err_file="$(mktemp)"
  for ((attempt = 1; attempt <= LANE_BASE_READ_ATTEMPTS; attempt++)); do
    rc=0
    out="$(gh api "repos/$R/commits/$LANE_BASE" --jq '.sha' 2>"$err_file")" || rc=1
    if [ "$rc" -eq 0 ] && [[ "$out" =~ ^[0-9a-f]{40}$ ]]; then
      rm -f "$err_file"
      printf '%s\n' "$out"
      return 0
    fi
    # An exit-0 answer that is not a sha is a failed read too.
    if [ "$rc" -eq 0 ]; then printf 'unexpected answer: %s' "${out:0:80}" >"$err_file"; fi
    if [ "$attempt" -lt "$LANE_BASE_READ_ATTEMPTS" ]; then sleep "$((attempt * 2))"; fi
  done
  tr '\n' ' ' <"$err_file" | cut -c1-200
  rm -f "$err_file"
  return 1
}

# ---------------------------------------------------------------------------
# The walk: every open pull request, in list order, then the ranking and the
# action. Called by `one_pass`, and it finishes that function's work — the
# locals it reads without declaring (`pr_fields`, `total`, `candidates`,
# `base_sha`, `walk_began` and the loop's own) are `one_pass`'s, and its return
# status is the pass's.
#
# It is its own function because it runs twice. A fetch job runs it with
# `LANE_WALK_ROLE=fetch`: it takes only the heads it claims, records their
# reads, and returns at the end of the loop having ranked nothing and acted on
# nothing. Every line a job would print is discarded where the job is started.
# ---------------------------------------------------------------------------
lane_walk() {
  for ((i = 0; i < total; i++)); do
    idx=$((i * 6))
    num="${pr_fields[idx]}"
    sha="${pr_fields[idx + 1]}"
    draft="${pr_fields[idx + 2]}"
    local list_labels="${pr_fields[idx + 3]}"
    local list_title="${pr_fields[idx + 4]}"
    local list_author="${pr_fields[idx + 5]}"
    # Reset explicitly: a `local` inside a loop body is scoped to the FUNCTION,
    # so last candidate's waiver would still be set on this one.
    local pin_waiver=0
    [ -n "$num" ] || continue

    # THE DEADLINE, CHECKED BEFORE THE WORK RATHER THAN AFTER IT.
    #
    # Asking here means the lane never STARTS a candidate it cannot afford to
    # finish, so the pass always ends between candidates with a consistent view
    # rather than halfway through reading one. What is left unread is recorded
    # as unread — see the queue rows below — because a candidate missing from
    # the snapshot reads as "not in the queue", which is a lie the operator has
    # no way to catch.
    #
    # A HEAD WHOSE READS ARE ALREADY IN HAND IS NOT "STARTED" BY JUDGING IT.
    # `lane_walk_takes` sets `LANE_REPLAY` for one, and the deadline is then
    # not asked: its cost was paid in the fetch phase, where each job asked
    # this same question before reading it. So a fetch that used up the budget
    # still leaves every head it read with a verdict, and the pass still stops
    # at the first head nobody read.
    lane_walk_takes "$i" || continue
    if [ -z "$LANE_REPLAY" ] && lane_pass_expired "$LANE_STARTED" "$PASS_BUDGET" "$(date -u +%s)"; then
      truncated_at=$i
      break
    fi
    read_count=$((read_count + 1))

    # A DRAFT IS DECIDED BY THE LIST, SO IT COSTS NOTHING.
    #
    # `lane_verdict` answers `skip:draft` for a draft whatever its checks,
    # mergeability or age say, so every per-pull-request read below was spent on
    # an answer the list already carried. It was the lane's largest cost on the
    # fleet's shared App quota: on Telnet-Emulation, 2026-09-17, 27 of 29 open
    # pull requests were stale Dependabot drafts, each paying a detail read, a
    # head-commit read and both check surfaces — about four calls apiece, on
    # every one of ~33 runs an hour — and from 12:57 UTC every lane in the fleet
    # was blind on `API rate limit exceeded for installation`. Above the label
    # gate too, whose pin waiver pays a files read. See docs/merge-lane.md,
    # "The App quota is shared".
    if [ "$draft" = "true" ]; then
      echo "lane: #$num skip:draft"
      queue_row 9 "$num" "$list_title" skip:draft '' '' ''
      continue
    fi
    # A FORK IS NEVER THE LANE'S TO MERGE: a person merges it by hand. Asked here,
    # above the label gate and the batch, so its code is never put on a
    # `lane/batch-*` branch either; `lane_premerge_verdict` asks once more.
    # No list of forks is not "no forks": every head is then held.
    if [ -n "${LANE_SNAP:-}" ] && { [ ! -f "$LANE_SNAP/forks" ] || grep -qxF -- "$num" "$LANE_SNAP/forks"; }; then
      echo "lane: #$num skip:fork — from another repository, so a person merges it by hand"
      queue_row 9 "$num" "$list_title" skip:fork '' '' ''
      continue
    fi
    local pr_calls_before
    pr_calls_before="$(lane_calls)"

    # THE CHEAP GATE GOES FIRST, AND COSTS NOTHING.
    #
    # Everything below this line is an API call. The label came out of the list
    # read above, so a pull request that is not a candidate is dismissed for
    # zero calls and zero sleeps. It is still given a queue row: "the lane
    # looked at this and it is not labelled" is a different statement from "the
    # lane has not looked", and the snapshot has to be able to say which.
    if [ -n "$REQUIRE_LABEL" ] && [[ ",$list_labels," != *",$REQUIRE_LABEL,"* ]]; then
      if lane_is_pin_bump "$num" "$list_author"; then
        pin_waiver=1
        LANE_LABEL_WAIVED[$num]="$sha"
        echo "lane: #$num label waived — $list_author, and the diff moves nothing but $PIN_BUMP_REPO pins"
      else
        echo "lane: #$num skip:no-label ($REQUIRE_LABEL)"
        queue_row 9 "$num" "$list_title" "skip:no-label($REQUIRE_LABEL)" '' '' ''
        continue
      fi
    fi

    # THE CHECKS ARE READ FIRST, BECAUSE THEY ALONE CAN END THE QUESTION.
    #
    # A head whose every required check has finished, with one failed, is not a
    # candidate whatever its mergeability, its age or its distance from the base
    # say — `lane_settled_red` holds the argument. So those three reads, and the
    # sleeps the mergeability one takes after a merge, are spent only on a pull
    # request that can still be acted on. Measured on a repository with 53 open
    # pull requests, 43 of them settled red: each paid five calls and about
    # three seconds a pass, and six seconds on the pass after a merge, to be
    # told `skip:red` — and the one green pull request waited behind all of it.
    #
    # WHAT THE LOG LINE NO LONGER SAYS, IT SAYS IT DOES NOT. Such a pull request
    # used to read `skip:conflict` or `wait:mergeability-unknown` when that came
    # first; it now reads `skip:red` and names what was not read. None of the
    # three is acted on, so the ranking is unchanged — it was never in it.
    #
    # The priority and the head sha here are the LIST's copies. That is the
    # cheap filter the label gate above already relies on: a push since the
    # list read starts a CI run, and its completion wakes the lane.
    local settled_priority settled_behind='unread' settled_verdict=''
    settled_priority="$(lane_priority_of "$list_labels" "$PRIORITY_PREFIX")"
    if [ "$LANE_STRICT" = "0" ]; then settled_behind='n/a'; fi

    # AND WITHIN ONE RUN IT IS NOT READ TWICE. Every action is followed by a
    # pass that re-reads the world, and for a settled head that re-read can only
    # repeat itself: the checks it failed have finished, and the only thing that
    # changes them — a new run on this head — reports to the lane when it
    # completes and starts a run of its own. So a later pass of the SAME run
    # carries the answer forward for as long as the list shows the same head
    # sha, for zero calls. A push, a label change or a draft flip all arrive in
    # the list read, which every pass still makes. Nothing outlives the run.
    local carried_sha='' carried_pass='' carried_green='' carried_verdict=''
    if [ -n "${LANE_SETTLED[$num]:-}" ]; then
      IFS='|' read -r carried_sha carried_pass carried_green carried_verdict <<<"${LANE_SETTLED[$num]}"
    fi
    if [ -n "$carried_sha" ] && [ "$carried_sha" = "$sha" ]; then
      echo "lane: #$num $carried_verdict (sha=${sha:0:8} priority=$settled_priority behind=$settled_behind api-calls=0) — not re-read: settled on this head in pass $carried_pass of this run, and only a new check run on it, which wakes the lane itself, can change that"
      queue_row "8:$(printf '%03d' "$settled_priority"):$(printf '%08d' "$num")" \
        "$num" "$list_title" "$carried_verdict" "$settled_priority" "$settled_behind" "$carried_green/${#REQUIRED[@]}"
      continue
    fi

    local counts green missing failed pending activity head_states="$LANE_TMP/head-states" counted_sha="$sha"
    : >"$head_states"
    # The full-check's state rides the same read into its own file (#1839).
    # `local`, so the sink is gone when the walk is and no other read sees it.
    local LANE_FULL_SINK='' full_states="$LANE_TMP/full-states"
    if [ -n "$FULL_CHECK" ]; then
      LANE_FULL_SINK="$full_states"
      : >"$full_states"
    fi
    # On a red base the same read also records each name's state, so the
    # base-fix test reuses it instead of reading the head again (#1443).
    counts="$(LANE_STATE_SINK="${LANE_BASE_RED:+$head_states}" check_counts "$sha")"
    read -r green missing failed pending activity <<<"$counts"

    if lane_settled_red "$green" "$missing" "$failed" "$pending"; then
      # Asked of the rule itself rather than spelled here, with the unread
      # facts given their most favourable values: mergeable, current with the
      # base, not in flight. If even that is not an action, nothing is.
      settled_verdict="$(lane_verdict 0 "$LANE_BASE" "$LANE_BASE" 0 \
        "${#REQUIRED[@]}" "$green" "$missing" "$failed" "$pending" 0 '' "$BUDGET" "$LANE_STRICT")"
      if ! lane_admits "$settled_verdict"; then
        LANE_SETTLED[$num]="$sha|$LANE_PASS_NO|$green|$settled_verdict"
        echo "lane: #$num $settled_verdict (sha=${sha:0:8} priority=$settled_priority behind=$settled_behind api-calls=$(($(lane_calls) - pr_calls_before))) — every required check has finished and one failed, so mergeability, age and the base comparison were not read: none of them can make it actionable"
        queue_row "8:$(printf '%03d' "$settled_priority"):$(printf '%08d' "$num")" \
          "$num" "$list_title" "$settled_verdict" "$settled_priority" "$settled_behind" "$green/${#REQUIRED[@]}"
        continue
      fi
    fi

    # `mergeable` is computed asynchronously and is null until GitHub has done
    # it, which is why the list call above is not enough — the list does not
    # carry it at all. Read per pull request, and let null stay null: the
    # decision treats it as a wait, not as a guess in either direction.
    #
    # ONE FIELD PER LINE, NOT `@tsv` INTO `read`.
    #
    # `labels` is empty for an unlabelled pull request, which is the ORDINARY
    # case, and tab is IFS *whitespace* — so `IFS=$'\t' read -r a b c` collapses
    # the run of two tabs into one delimiter, slides the head sha into `labels`
    # and leaves `sha` EMPTY. Every call below then addresses
    # `repos/<repo>/compare/main...` and `.../commits/`, and the lane can never
    # act on any pull request that has no label.
    #
    # This is exactly what the first live dry run did, and it presented as
    # `wait:base-comparison-unreadable` — a verdict that reads as a transient
    # API problem. `mapfile` splits on newlines only and keeps empty lines, so
    # the field count is checked rather than inferred.
    #
    # Labels, the head sha and the title all arrived from the list read already.
    # They are re-read here anyway, at no extra cost, because this call is the
    # fresher of the two and it is the one the merge is decided on: a label
    # removed, or a commit pushed, in the seconds between the list and this
    # point should be seen. The list copies are the CHEAP filter above; these
    # are the authoritative ones.
    local detail_lines=() mergeable labels title behind age
    mapfile -t detail_lines < <(gh api "repos/$R/pulls/$num" \
      --jq '(.mergeable|tostring), (.labels|map(.name)|join(",")), .head.sha, .title')
    if [ "${#detail_lines[@]}" -ne 4 ]; then
      echo "lane: #$num wait:detail-unreadable — the pull request read returned ${#detail_lines[@]} field(s), not 4"
      queue_row 8 "$num" "$list_title" wait:detail-unreadable '' '' ''
      continue
    fi
    mergeable="${detail_lines[0]}"
    labels="${detail_lines[1]}"
    sha="${detail_lines[2]}"
    title="${detail_lines[3]}"

    # The gate again, on the authoritative copy, and ABOVE the retry loop below.
    # It can only fire when the label was removed in the last second or two, but
    # where it sits matters more than how often it fires: the loop under it
    # sleeps, and sleeping for a pull request the lane has already decided to
    # skip is precisely the cost that made a pass outlive its job.
    if [ "$pin_waiver" -eq 0 ] && [ -n "$REQUIRE_LABEL" ] && [[ ",$labels," != *",$REQUIRE_LABEL,"* ]]; then
      echo "lane: #$num skip:no-label ($REQUIRE_LABEL)"
      queue_row 9 "$num" "$title" "skip:no-label($REQUIRE_LABEL)" '' '' ''
      continue
    fi

    # THE FIRST READ IS THE REQUEST, NOT THE ANSWER. GitHub computes
    # mergeability lazily: reading `/pulls/<n>` on a pull request nobody has
    # asked about recently ENQUEUES the computation and returns `null` in the
    # same breath. A lane that reads once therefore learns nothing about a stale
    # pull request — and stale is the normal state of one waiting in a queue.
    #
    # Measured on 2026-08-25: a dispatched pass on IntegrateIT and on
    # Apigee-Portal returned `null` for EVERY open pull request, so the pass did
    # nothing at all. Left alone that is not merely slow, it is the Mergify
    # failure this lane exists to end: nothing red, nothing merging, and the
    # next answer arriving whenever the next trigger happens to fire.
    #
    # So ask again, briefly. Bounded on purpose — three reads, two seconds
    # apart, is the difference between "not computed yet" and "GitHub is having
    # a bad day", and the second one is still a wait rather than a guess.
    local mergeable_try=0
    while [ "$mergeable" = "null" ] && [ "$mergeable_try" -lt 2 ]; do
      mergeable_try=$((mergeable_try + 1))
      sleep 2
      # The re-read is normalised rather than trusted. `gh api` writes the error
      # BODY to stdout on a non-2xx, so a failed read hands back a JSON document
      # here, not an empty string — and `true`/`false` are the only two values
      # downstream is allowed to see as an answer.
      local reread=''
      reread="$(LANE_SNAP='' gh api "repos/$R/pulls/$num" --jq '.mergeable|tostring' 2>/dev/null)" || reread=''
      case "$reread" in
        true | false) mergeable="$reread" ;;
        *) mergeable=null ;;
      esac
    done

    local conflict=''
    case "$mergeable" in
      true) conflict=0 ;;
      false) conflict=1 ;;
      *) conflict='' ;;
    esac

    local priority
    priority="$(lane_priority_of "$labels" "$PRIORITY_PREFIX")"

    # How far the base has moved since this branch last saw it. `behind_by` is
    # the whole of invariant C: it is what makes this a queue rather than plain
    # auto-merge, and what catches two sessions that pass alone and break
    # together.
    #
    # And it FAILS CLOSED. A transient 5xx, a rate limit or an expired token
    # all make this call fail, and a fallback of 0 would read as "current with
    # the base" — the one answer that lets a merge through. `sha=` on the merge
    # call does not save us here: it pins the head, and being behind is a fact
    # about the BASE. An unreadable comparison means the lane does not know, so
    # it does nothing this pass and looks again on the next one.
    # FAILING CLOSED SILENTLY IS ITS OWN BUG.
    #
    # `wait:base-comparison-unreadable` is the right verdict for a transient
    # 5xx, for a missing App permission, and for a bug in this script that
    # builds a nonsense URL. On a schedule those are indistinguishable: the lane
    # prints the same line every fifteen minutes forever and nothing ever says
    # which one it is. That is not hypothetical — the field-collapse defect
    # described above hid behind this exact line on the first live dry run, and
    # an hour went into suspecting App permissions that were correct all along.
    # So the error goes to the log. It is a `gh` diagnostic (status, URL,
    # message), never a body the lane authenticates with.
    #
    # AND IT IS ONLY ASKED WHEN THE BASE MAKES IT MATTER. This is one API call
    # per pull request per pass, and on a base that does not require a branch to
    # be up to date the answer changes no verdict — it would survive only as a
    # column in the queue table. On the repository this lane was built for that
    # is ~86 calls a pass and five passes a run, which is most of the difference
    # between a pass that finishes inside `timeout-minutes` and one that is
    # killed at 15 minutes having merged nothing. The column says `n/a` rather
    # than `0`, because "not asked" and "up to date" are different facts and the
    # table is what an operator reads to decide the lane is working.
    local behind_cell
    if [ "$LANE_STRICT" = "0" ]; then
      behind=0
      behind_cell='n/a'
    else
      local cmp_err
      cmp_err="$(mktemp)"
      if ! behind="$(gh api "repos/$R/compare/$LANE_BASE...$sha" --jq '.behind_by' 2>"$cmp_err")" \
        || [[ ! "$behind" =~ ^[0-9]+$ ]]; then
        echo "lane: #$num wait:base-comparison-unreadable — not assuming it is current"
        echo "lane: #$num compare said: $(tr '\n' ' ' <"$cmp_err" | cut -c1-400)"
        rm -f "$cmp_err"
        queue_row 8 "$num" "$title" wait:base-comparison-unreadable "$priority" '' ''
        continue
      fi
      rm -f "$cmp_err"
      behind_cell="$behind"
    fi

    # THE MERGE IS DECIDED ON THE HEAD THE DETAIL READ RETURNED. The checks were
    # counted above on the list's copy of the head sha; if a commit was pushed
    # in the seconds between the two reads, those counts describe a head that
    # is no longer the pull request's, so they are counted again on this one.
    if [ "$sha" != "$counted_sha" ]; then
      echo "lane: #$num head moved since the list read (${counted_sha:0:8} → ${sha:0:8}) — counting its checks again on the new head"
      : >"$head_states"
      [ -z "$LANE_FULL_SINK" ] || : >"$full_states"
      counts="$(LANE_STATE_SINK="${LANE_BASE_RED:+$head_states}" check_counts "$sha")"
      read -r green missing failed pending activity <<<"$counts"
    fi

    # THE IN-FLIGHT CLOCK: SECONDS SINCE THIS HEAD'S CHECKS LAST MOVED.
    #
    # It was the head commit's committer date, which measures how old the
    # COMMIT is, not how long its checks have been stuck — and it cost a call
    # per pull request per pass. Measured on IntegrateIT 2026-10-09..11: 33
    # `drop:budget-exceeded` notices in 48h, 27 of them at 2402-2837s against a
    # 2400s budget, on pull requests whose CI was still running. #25450 was
    # pushed 06:37, waited 27 minutes for a runner, went green at 07:20 and was
    # dropped at 07:18. A pull request whose shards are still starting and
    # finishing is not stuck, however old its commit is. What the budget exists
    # for — a re-run that never reports, a lost runner — is SILENCE, so the
    # clock is the time since the newest check-run start or finish, status
    # update or check_suite creation on this head (`activity`, read by
    # `check_counts` from the answers it already had). A commit with nothing
    # at all on it has no clock and is never dropped; it shows `missing` in
    # the queue instead.
    if [[ "$activity" =~ ^[0-9]+$ ]]; then
      age=$((now - activity))
      [ "$age" -ge 0 ] || age=0
    else
      age=''
    fi

    local isdraft=0
    [ "$draft" = "true" ] && isdraft=1

    local verdict
    verdict="$(lane_verdict "$isdraft" "$LANE_BASE" "$LANE_BASE" "$conflict" \
      "${#REQUIRED[@]}" "$green" "$missing" "$failed" "$pending" "$behind" "$age" "$BUDGET" \
      "$LANE_STRICT")"

    # THE FULL TIER AT MERGE TIME (#1839), asked of a candidate every other
    # required check already admits, and before the review reads: a head whose
    # full run has not passed is not about to merge. A dispatch happens inside
    # the gate and is not an action — `dispatch:full` is never ranked — so it
    # costs none of `max-actions`. A red full run is settled for the rest of
    # this run, like a settled-red head: only a new run on it can change that,
    # and that run's completion wakes the lane itself.
    if [ -n "$FULL_CHECK" ]; then
      lane_full_gate "$num" "$sha" "$verdict" "$full_states" "$age"
      verdict="$LANE_FULL_VERDICT"
      if [ "$verdict" = skip:full-red ] && [ "$LANE_WALK_ROLE" = decide ]; then
        LANE_SETTLED[$num]="$sha|$LANE_PASS_NO|$green|$verdict"
      fi
    fi

    # THE AUTOMATED-REVIEW GATE, AND IT IS ASKED LAST ON PURPOSE.
    #
    # Only a pull request that is already `merge:ready` gets these two API
    # reads, so the cost is a handful per pass rather than one per open pull
    # request — the same argument the `behind_by` read makes above, and the
    # difference between a pass that finishes and one the job timeout kills.
    #
    # A hold becomes `wait:review`, which is not actionable, so the pull request
    # keeps its place and the queue table says what it is waiting for. A review
    # that arrives wakes the lane through the relay. A grace that runs out wakes
    # nothing, so the run loop waits out a short one itself (#1402). Nothing is
    # announced and nothing is commented: a reviewer taking two minutes is not
    # an event.
    local unreviewed=''
    if [ "${#REVIEW_BOTS[@]}" -gt 0 ] && [ "${verdict%%:*}" = "merge" ]; then
      local answered unavailable stale review_age review_verdict
      # `|| true`: under `set -e` a `read` that finds nothing would abort the
      # whole pass. It cannot here — `review_answered` always prints three
      # fields — and a lane that stops merging over a defensive read is a worse
      # failure than the one being defended against.
      read -r answered unavailable stale <<<"$(review_answered "$num" "$sha")" || true
      review_age="$(review_clock "$sha")"
      review_verdict="$(lane_review_gate "${#REVIEW_BOTS[@]}" "$answered" "$review_age" "$REVIEW_GRACE" "$unavailable" "$stale")"
      # A NOTICE, NOT A WARNING, AND SAID HERE RATHER THAN AT THE MERGE.
      #
      # An unavailable reviewer is not an unreviewed merge — the pull request may
      # still be reviewed by everyone else on the list, and it merges on the
      # normal path with the normal verdict. But it IS the fact that explains a
      # red check nobody can turn green, so it belongs in the log next to the
      # pull request it applies to. `::warning::` is reserved for the merge that
      # actually went out unreviewed; spending it here would blunt that one.
      if [ "${unavailable:-0}" -gt 0 ]; then
        echo "lane: #$num — ${unavailable} of ${#REVIEW_BOTS[@]} reviewer(s) answered for ${sha:0:8} by reporting they could not review it (a failed check run of their own; rate limit or credits are the usual cause). Not waiting out the grace for a reviewer that has already said no."
      fi
      case "$review_verdict" in
        review:hold*)
          verdict="wait:review ${review_verdict#review:hold }"
          # The grace clears at the review clock's origin plus the grace, and
          # no event fires when it does (#1402). `review_age` is measured
          # against the pass's `now`. When it is positive, `now - review_age`
          # IS that origin. When it is 0, the age may have been CLAMPED: a
          # required check that finished after `now` was taken makes a
          # negative age, and `now + grace` would then wake the run before
          # the grace cleared. So a zero age reads a fresh clock instead,
          # which can only be late, never early. A hold is only ever returned
          # for a numeric age and grace.
          local review_origin="$((now - review_age))"
          if [ "$review_age" -eq 0 ]; then review_origin="$(date -u +%s)"; fi
          LANE_CLOCK_CLEARS_AT="$(lane_clock_earliest "$LANE_CLOCK_CLEARS_AT" "$((review_origin + REVIEW_GRACE))")"
          ;;
        review:unreviewed*)
          # RECORDED HERE, ANNOUNCED WHERE THE MERGE HAPPENS.
          #
          # This is the walk. Every ready pull request whose grace has expired
          # passes through it, and most of them are not going to be merged this
          # pass: the ranking has not been computed yet, a dry run acts on
          # nothing at all, and the base may have moved since. Warning here
          # produced one annotation per candidate for merges that never
          # happened — and this annotation is documented as the operator's
          # detection surface for a reviewer that has stopped answering, so a
          # false one costs an outage investigation and hides the real ones.
          #
          # The flag rides the candidate tuple and is spoken at the point of no
          # return, beside the merge it describes.
          unreviewed="$review_verdict"
          ;;
      esac
    fi

    # A RED BASE ADMITS ONLY ITS OWN FIX (#1443), decided last, on the verdict
    # every other gate already agreed on. Contained-the-tip comes from the
    # strict compare above; a base that does not require up-to-date branches
    # never asked, so it asks here — once, and only for a candidate that would
    # otherwise merge — against the red sha itself, not the branch name, which
    # may have moved since. An unreadable answer is not "0 behind".
    if [ -n "$LANE_BASE_RED" ]; then
      local red_behind="$behind" fixed=0 pre_verdict="$verdict"
      if [ "${verdict%%:*}" = "merge" ]; then
        if [ "$LANE_STRICT" = "0" ]; then
          red_behind="$(gh api "repos/$R/compare/$base_sha...$sha" --jq '.behind_by' 2>/dev/null || echo '')"
          behind_cell="${red_behind:-unread}"
        fi
        fixed="$(lane_base_fix_passed "$sha" "$head_states")"
      fi
      verdict="$(lane_base_fix_verdict "$verdict" "$red_behind" "$fixed" "${#LANE_BASE_FAILING[@]}")"
      # A fix that cannot show it because the red check never runs on a pull
      # request: run that check on it (#1830). Only a `fixes=` wait — a
      # candidate every other gate already admitted — is ever considered.
      if [ "${verdict#wait:base-red fixes=}" != "$verdict" ]; then
        lane_base_dispatch_fix "$num" "$sha" "$head_states" "$pre_verdict" "$red_behind" "$base_sha"
        if [ -n "$LANE_BASE_DISPATCH_NOTE" ]; then verdict="${verdict%% — *} — $LANE_BASE_DISPATCH_NOTE"; fi
      fi
    fi

    echo "lane: #$num $verdict (sha=${sha:0:8} priority=$priority behind=$behind_cell api-calls=$(($(lane_calls) - pr_calls_before)))"

    # Ranked exactly as the lane ranks it when it is actionable, and parked
    # behind everything actionable when it is not — so the top row is always the
    # pull request the next action would touch, and the rows under it are an
    # order rather than a list.
    if lane_admits "$verdict"; then
      queue_row "$(lane_rank "$verdict" "$priority" "${age:-0}")" \
        "$num" "$title" "$verdict" "$priority" "$behind_cell" "$green/${#REQUIRED[@]}"
    else
      queue_row "8:$(printf '%03d' "$priority"):$(printf '%08d' "$num")" \
        "$num" "$title" "$verdict" "$priority" "$behind_cell" "$green/${#REQUIRED[@]}"
    fi

    # A release is a one-shot, not a state the lane keeps re-announcing. The
    # dropped pull request stays open, stays a candidate, and its verdict stays
    # `drop` until something changes — so without this it would be ranked first
    # again on the very next iteration, comment again, and go on doing that
    # every fifteen minutes for as long as the check never reports. Once per
    # head sha is once: the marker lives in the comment itself, which survives
    # a run, a restart and a re-installation, and a push produces a new sha and
    # therefore a new, warranted release notice.
    if [ "${verdict%%:*}" = "drop" ] && already_released "$num" "$sha"; then
      echo "lane: #$num drop already announced for ${sha:0:8} — leaving it alone"
      continue
    fi

    if lane_admits "$verdict"; then
      local key
      key="$(lane_rank "$verdict" "$priority" "${age:-0}")"
      # Five fields now. The fifth is the review gate's verdict when it decided
      # to merge unreviewed, and empty otherwise — carried rather than announced
      # so the annotation is spoken beside the merge it describes.
      candidates+=("$key	$num	$sha	$verdict	$unreviewed")
    fi
  done

  # Everything from here on is read LIVE, in this process: the base's tip
  # before acting, and every read the action itself makes.
  LANE_REPLAY=''
  # A fetch job has read what it claimed. It ranks nothing and acts on nothing.
  if [ "$LANE_WALK_ROLE" = fetch ]; then return 0; fi
  lane_fetch_settle "$total"

  # THE PASS RAN OUT OF TIME, AND SAYS SO.
  #
  # A warning annotation rather than a failure: a repository with more open pull
  # requests than the lane can walk in one pass is busy, not broken, and the
  # lane still acts on the best candidate it did read. What must not happen is
  # the truncation being silent — every unread candidate gets a row of its own,
  # under the `8` band that means "the lane could not read this", so the queue
  # snapshot can never show a short list as if it were the whole one.
  if [ "$truncated_at" -ge 0 ]; then
    echo "::warning::lane: pass truncated after ${PASS_BUDGET}s — read $read_count of $total open pull request(s) on $LANE_BASE. The rest are UNREAD this pass, not idle. The next pass starts from the top of the list again, so raise 'pass-budget-seconds' (keeping it under the job's timeout-minutes), narrow the candidate set with a label, or close what is stale."
    local j jdx
    for ((j = truncated_at; j < total; j++)); do
      jdx=$((j * 6))
      queue_row 8 "${pr_fields[jdx]}" "${pr_fields[jdx + 4]}" wait:not-read-this-pass '' '' ''
    done
  fi

  # What a full walk costs here, for budgeting a read after a clock wait.
  LANE_LAST_WALK_SECONDS=$(($(date -u +%s) - walk_began))

  # THE FULL TIER, BATCHED (#1840): settle the live batches and start the next.
  # Merges a green batch's members, in order, as actions of this pass; a pass
  # that merged any acts on nothing else, and the next pass re-reads the world.
  if [ "${FULL_BATCH_MAX:-0}" -gt 0 ]; then
    lane_full_batch_step "$((MAX_ACTIONS - acted))"
    if [ "$LANE_BATCH_MERGED" -gt 0 ]; then
      PASS_ACTED="$LANE_BATCH_MERGED"
      return 0
    fi
  fi

  if [ "${#candidates[@]}" -eq 0 ]; then
    echo "lane: nothing actionable this pass"
    if [ -n "$LANE_BASE_RED" ]; then
      echo "lane: $LANE_BASE stays halted — no open pull request is green, contains the red tip ${base_sha:0:8}, and passes what is failing on it"
    fi
    return 1
  fi

  # Ranked once, and the whole ranking is kept rather than only its head — see
  # the batch below for why the lane sometimes wants more than the first row.
  local ranked
  ranked="$(printf '%s\n' "${candidates[@]}" | LC_ALL=C sort)"

  local action_num action_sha action_verdict action_unreviewed
  IFS=$'\t' read -r _ action_num action_sha action_verdict action_unreviewed <<<"$(head -n1 <<<"$ranked")"

  if [ "$DRY_RUN" = "true" ]; then
    echo "::notice::dry-run — would take '$action_verdict' on #$action_num"
    lane_log_unacted "$ranked" "$action_num" "dry run: nothing is acted on"
    return 1
  fi

  # THE OTHER HALF OF THE RACE. `sha=` below rejects a moved HEAD; nothing in
  # the merge API rejects a moved BASE, so it is checked here. If the tip is no
  # longer what `behind_by` was computed against, every verdict in this pass
  # describes a world that has gone — so none of them is acted on, and the next
  # pass reads the new one.
  #
  # A READ THAT FAILED IS NOT A MOVE (#1449). The answer is a tip only if it is
  # a 40-hex sha; anything else is an error body or nothing, and is reported as
  # that — Apigee-Portal run 36740035974 printed `{"mess` as the "new" tip.
  local base_now
  if ! base_now="$(lane_read_base_tip)"; then
    echo "::warning::$LANE_BASE tip re-read FAILED after $LANE_BASE_READ_ATTEMPTS attempts (${base_now:-no error text}) — a read failure, not a move; nothing acted on this pass."
    lane_log_unacted "$ranked" '' "the $LANE_BASE tip re-read failed, so nothing is acted on this pass"
    return 1
  fi
  if [ "$base_now" != "$base_sha" ]; then
    echo "::warning::$LANE_BASE moved while this pass was reading (${base_sha:0:8} → ${base_now:0:8}) — nothing acted on, re-reading."
    lane_log_unacted "$ranked" '' "$LANE_BASE moved while this pass was reading, so nothing is acted on until it is re-read"
    return 1
  fi

  # HOW MANY OF THE RANKING THIS PASS MAY ACT ON.
  #
  # One, normally, and then the whole world is read again — because a merge
  # moves the base, and on a base that requires a branch to be up to date that
  # invalidates every `behind_by` this pass computed. Re-reading is the only
  # honest thing to do there.
  #
  # On a base that does NOT require it, that reasoning does not apply and the
  # cost is severe. A merge cannot make another pull request's required checks
  # any less green — they were reported against ITS head, which nothing here
  # touched — and being behind is not a condition GitHub imposes. The only thing
  # a merge can change is whether a branch still applies cleanly, and the merge
  # API refuses that itself with a 405, which lands in the refusal path below
  # and stops the batch. So the re-walk buys nothing and costs a full walk of
  # the open list: on IntegrateIT that is ~5 walks of ~86 pull requests per run,
  # 14m34s against `timeout-minutes: 15`, which is why passes were being killed
  # mid-drain and the queue never emptied.
  #
  # Only merges batch. A `drop` is a comment the lane owes anyway, but an
  # `update` starts a CI run whose result the next candidate might depend on,
  # and a strict base is the only place updates occur — so anything that is not
  # a merge ends the batch and the world is re-read.
  #
  # Decided by `lane_batch_size`, a pure function, so the decision selftest can
  # exercise it. On a RED base it is one, whatever the base's strictness: the one merge is
  # the base fix, and the next pass re-reads the base's health (#1443).
  local batch
  batch="$(lane_batch_size "$LANE_STRICT" "$MAX_ACTIONS" "$acted" "$LANE_BASE_RED")"

  # THE MERGED-RESULT BATCH (`merged-result-batch-max`). The merges this pass
  # may act on, from the top of the ranking down to the first action that is not
  # a merge (where the loop below ends the batch anyway), are checked together
  # before the first of them is taken. Only on a base that does not require
  # up-to-date branches, only when the pass may act more than once, and never
  # on a silent tip (there only one tested merge lands). Nothing merges here.
  # Never wider than the merges the pass may make in a row: the action
  # allowance, and on an armed base the base-health share (#1820 review).
  LANE_MRC_BATCH_QUEUE=() LANE_MRC_BATCH_TIP='' LANE_MRC_BATCH_PENDING=''
  LANE_MRC_BATCH_ROOM="$batch"
  [ "${LANE_MRC_SHARE_ROOM:-1}" -ge "$LANE_MRC_BATCH_ROOM" ] || LANE_MRC_BATCH_ROOM="${LANE_MRC_SHARE_ROOM:-1}"
  if [ -n "${MERGED_RESULT_CHECK//[[:space:]]/}" ] && [ "$MERGED_RESULT_BATCH_MAX" -gt 1 ] && [ "$LANE_STRICT" = 0 ] \
    && [ "$LANE_MRC_BATCH_ROOM" -gt 1 ] && [ -z "${LANE_TIP_UNVOUCHED:-}" ]; then
    local mrc_members=() b_num b_sha b_verdict
    while IFS=$'\t' read -r _ b_num b_sha b_verdict _; do
      [ -n "$b_num" ] || continue
      [ "${b_verdict%%:*}" = merge ] || break
      [ "${#mrc_members[@]}" -lt "$LANE_MRC_BATCH_ROOM" ] || break
      mrc_members+=("$b_num:$b_sha")
    done <<<"$ranked"
    lane_merged_result_batch ${mrc_members[@]+"${mrc_members[@]}"}
  fi

  PASS_ACTED=0
  # What the pass reached, and why it stopped: every `merge` in the ranking that
  # is in neither gets one line after the loop (`lane_log_unacted`).
  local handled='' stop_reason=''
  while IFS=$'\t' read -r _ action_num action_sha action_verdict action_unreviewed; do
    [ -n "$action_num" ] || continue
    stop_reason="this pass's batch of $batch action(s) is used up (a strict or red base acts once per pass, otherwise max-actions bounds the run); the next pass takes it"
    [ "$PASS_ACTED" -lt "$batch" ] || break
    if [ "$PASS_ACTED" -gt 0 ]; then
      # Only merges batch. A `drop` is a comment the lane owes anyway, but an
      # `update` starts a CI run the next candidate might depend on.
      stop_reason="the batch ends at the first action that is not a merge (#$action_num, $action_verdict); the next pass re-reads"
      [ "${action_verdict%%:*}" = "merge" ] || break
      # And only within the pass deadline. The FIRST action is deliberately
      # exempt: a pass that ran out of time still acts on the best candidate it
      # managed to read, which is the behaviour the deadline was designed
      # around. Every action after it is optional, and spending the job's
      # remaining two minutes of publishing headroom on one more merge costs
      # the queue snapshot and the annotation that explain the truncation.
      if lane_pass_expired "$LANE_STARTED" "$PASS_BUDGET" "$(date -u +%s)"; then
        echo "lane: pass deadline reached after $PASS_ACTED action(s) — the rest wait for the next pass"
        stop_reason="the pass deadline was reached after $PASS_ACTED action(s)"
        break
      fi
      # AND ONLY ONTO A BASE THAT HAS ANSWERED FOR ITSELF SINCE THE LAST MERGE.
      # A no-op on an unarmed base. On an armed one this is the difference
      # between bounding a semantic conflict to the merge that caused it and
      # pouring the rest of the batch on top of it.
      # The armed-ness test is here rather than only inside the callee so that
      # the unarmed majority of the fleet does not pay two API calls per merge
      # to be told what was already known at the top of the pass.
      if [ -n "$LANE_BASE_ARMED" ]; then
        local tip_read tip_now tip_at
        if ! tip_read="$(gh api "repos/$R/commits/$LANE_BASE" --jq '.sha + " " + .commit.committer.date' 2>/dev/null)" \
          || [ -z "$tip_read" ]; then
          echo "lane: could not re-read $LANE_BASE after merging — stopping the batch here, the next pass re-reads the world"
          stop_reason="$LANE_BASE could not be re-read after the last merge"
          break
        fi
        read -r tip_now tip_at <<<"$tip_read"
        if ! lane_base_is_vouched "$tip_now" "$tip_at"; then
          # UNLESS THE FULL TIER ALREADY TESTED THIS EXACT MERGE: the next
          # head contains the tip the last merge made, and its own
          # `full-check` run passed (`lane_tested_tip`). Never past a red answer.
          if [ -n "$LANE_VOUCH_RED" ] || ! lane_tested_tip "$tip_now" "$action_num" "$action_sha" "$LANE_BASE_VERDICT"; then
            echo "::notice::lane: merged $PASS_ACTED, stopping the batch — the base-health check on ${tip_now:0:8} is '$LANE_BASE_VERDICT'. Merging the rest now would pile them onto a tip nothing has vouched for since the last merge. The lane resumes as soon as it answers."
            stop_reason="the base-health check on ${tip_now:0:8} is '$LANE_BASE_VERDICT', and nothing merges onto an unvouched tip"
            break
          fi
        fi
      fi
    fi
    # THE FIRST ACTION ON A SILENT TIP. The top of the pass let the queue be
    # read on an unanswered tip only for this: a merge whose head contains the
    # tip and whose own `full-check` passed. Anything else — an update, a drop,
    # a head behind the tip — is not acted on, and the next candidate is asked.
    if [ "$PASS_ACTED" -eq 0 ] && [ -n "$LANE_TIP_UNVOUCHED" ]; then
      if [ "${action_verdict%%:*}" != merge ] || ! lane_tested_tip "$base_sha" "$action_num" "$action_sha" "$LANE_TIP_UNVOUCHED"; then
        stop_reason="the base-health check on ${base_sha:0:8} is '$LANE_TIP_UNVOUCHED', and only a merge the full tier already tested on it lands before it answers"
        continue
      fi
    fi
    # A refusal ends the batch, with ONE exception. Exit 2 means the refusal was
    # about this pull request and nothing else — a permission the App does not
    # hold on the files it touches — and the world did not move, so the rest of
    # the ranking is still describable. Ending the batch there would let one
    # permanently unmergeable pull request at the head of the ranking starve
    # every other candidate in the repository, on every pass, forever: measured
    # on two repositories where a single workflow-touching pull request held the
    # whole backlog. It is skipped, not merged and not counted.
    # LOUD, BECAUSE IT IS THE ONLY THING THE REVIEW GATE CAN GET WRONG, and
    # said here because here is where the merge actually happens. The merge goes
    # ahead — see `lane_review_gate` for why it must — and this annotation is
    # what an operator can find afterwards. One of these on a slow day is the
    # gate working. One on every pull request is a reviewer that has stopped
    # answering, most likely a Codex account out of credits, and that is a fact
    # worth reading in the run rather than inferring from silence.
    if [ -n "$action_unreviewed" ]; then
      # TWO DIFFERENT FACTS, AND THE ANNOTATION HAS TO NAME WHICH. `stale=` in
      # the verdict means a listed reviewer read an EARLIER commit here and was
      # never asked about this one — a healthy reviewer, an unasked head — and
      # it used to render identically to a reviewer that is down. Sending an
      # operator to check a vendor's status page over a Copilot that simply does
      # not re-review a moved head is how this warning stopped being read.
      # `pr-guard` asks on every push; seeing `stale=` here means that did not
      # work, which is a defect in this repository rather than an outage.
      case "$action_unreviewed" in
        *' stale='*)
          echo "::warning::lane: #$action_num merging UNREVIEWED — $action_unreviewed. The required checks are green; a reviewer reviewed an EARLIER commit on this pull request and was never asked about ${action_sha:0:8}. That is not an outage — check that \`pr-guard\` ran on the last push and could re-request the review."
          ;;
        *)
          echo "::warning::lane: #$action_num merging UNREVIEWED — $action_unreviewed. The required checks are green; the automated reviewers did not answer for ${action_sha:0:8} in time. If this appears on every pull request, the reviewer is down (rate limit or credits are the usual cause), not slow."
          ;;
      esac
    fi

    if [ -n "$LANE_BASE_RED" ]; then
      local red_names
      red_names="$(IFS=,; echo "${LANE_BASE_FAILING[*]}")"
      echo "::notice::lane: base is red; #$action_num is green on ${red_names//,/, } against the current tip ${base_sha:0:8} — merging it as the base fix"
    fi

    local take_rc=0
    handled="$handled $action_num"
    lane_take_action "$action_num" "$action_sha" "$action_verdict" || take_rc=$?
    if [ "$take_rc" -ne 0 ]; then
      stop_reason="GitHub's refusal of #$action_num (quoted above) ended the pass; the next pass re-reads"
      [ "$take_rc" -eq 2 ] || break
      continue
    fi
    PASS_ACTED=$((PASS_ACTED + 1))
    if [ -n "$LANE_BASE_RED" ]; then LANE_BASE_FIX_MERGED=1; fi
  done <<<"$ranked"
  lane_log_unacted "$ranked" "$handled" "$stop_reason"

  [ "$PASS_ACTED" -gt 0 ]
}

# ---------------------------------------------------------------------------
# THE FETCH PHASE, AND HOW THE WALK MEETS IT.
#
# `merge-lane-fetch.sh` holds the mechanism and the argument for it. These four
# are the lane's side: start the jobs, give each head to exactly one of them,
# hand the deciding walk each head's recording, and account for what was read.
# ---------------------------------------------------------------------------

# Heads the deciding walk had to read itself, this pass.
LANE_FETCH_LIVE=0

# Reads every open pull request in the background, at most `FETCH_CONCURRENCY`
# at a time, and returns when all of them have finished. Prints the one line
# that says what that cost, so the next measurement of the lane needs no log
# archaeology. With one job or one pull request there is nothing to overlap, and
# no recording directory means the walk reads live.
lane_prefetch() { # <total>
  LANE_FETCH_DIR=''
  LANE_FETCH_LIVE=0
  local total="$1" jobs="$FETCH_CONCURRENCY" began heads calls
  [ "$jobs" -le "$total" ] || jobs="$total"
  [ "$jobs" -gt 1 ] || return 0
  began="$(date -u +%s)"
  if ! LANE_FETCH_DIR="$(mktemp -d "$LANE_TMP/fetch.XXXXXX")"; then
    LANE_FETCH_DIR=''
    return 0
  fi
  lane_fetch_spawn "$jobs" lane_fetch_job
  read -r heads calls <<<"$(lane_fetch_tally "$LANE_FETCH_DIR" "$total")"
  echo "lane: fetch phase read $heads of $total open pull request(s) in $(($(date -u +%s) - began))s at concurrency $jobs, $calls API call(s) — every line below is decided from those reads, in list order"
}

# One background job. It owns a scratch directory, so the per-head state file
# and the once-per-run warning markers the walk writes are its own: a marker a
# job set would silence, in the deciding walk, a warning whose text the job had
# just thrown away.
lane_fetch_job() { # <job-number>
  LANE_WALK_ROLE=fetch
  LANE_TMP="$LANE_FETCH_DIR/job-$1"
  mkdir "$LANE_TMP" || return 0
  STATUS_WARN_ONCE="$LANE_TMP/status-surface-warned"
  SUITE_WARN_ONCE="$LANE_TMP/suite-lineage-warned"
  WORKFLOW_WARN_ONCE="$LANE_TMP/workflow-lineage-warned"
  lane_walk >/dev/null 2>&1
  # The head a job stopped on at the pass deadline was claimed and never read.
  # Its recording stays open, so nothing mistakes it for a head with no reads.
  if [ "$truncated_at" -lt 0 ]; then lane_fetch_seal; fi
}

# Asked once per head by both walks. A fetch job takes the head if no other job
# has. The deciding walk takes every head, and is handed the recording when
# there is a whole one — otherwise it says which kind of unusable it is and
# reads the head itself, unless the pass deadline is about to record it as
# unread anyway.
lane_walk_takes() { # <index>
  local rec='' state
  if [ -n "$LANE_FETCH_DIR" ]; then rec="$LANE_FETCH_DIR/$1"; fi
  if [ "$LANE_WALK_ROLE" = fetch ]; then
    lane_fetch_claim "$rec"
    return
  fi
  LANE_REPLAY=''
  [ -n "$rec" ] || return 0
  state="$(lane_fetch_state "$rec")"
  if [ "$state" = ready ]; then
    LANE_REPLAY="$rec"
    return 0
  fi
  if ! lane_pass_expired "$LANE_STARTED" "$PASS_BUDGET" "$(date -u +%s)"; then
    LANE_FETCH_LIVE=$((LANE_FETCH_LIVE + 1))
    echo "lane: #$num was not read by the fetch phase — its recording is $state — so it is read now, in its turn"
  fi
  return 0
}

# After the deciding walk. Reads a job made that no verdict used were still
# spent against the shared quota, so they are added to this run's count; and
# any disagreement between the two walks is said once, loudly, because the
# lane is correct without the fetch phase and merely slow.
lane_fetch_settle() { # <total>
  [ -n "$LANE_FETCH_DIR" ] || return 0
  local unused diverged n
  read -r unused diverged <<<"$(lane_fetch_unused "$LANE_FETCH_DIR" "$1")"
  for ((n = 0; n < unused; n++)); do printf . >>"$LANE_CALLS"; done
  if [ "$unused" -gt 0 ] || [ "$diverged" -gt 0 ] || [ "$LANE_FETCH_LIVE" -gt 0 ]; then
    echo "::warning::lane: the fetch phase and the walk disagreed — $LANE_FETCH_LIVE head(s) had no usable recording and were read in their turn, $diverged head(s) asked for a read their recording did not hold and were read live from there on, and $unused fetched read(s) were used by no verdict (counted against this run all the same). No verdict was taken from a partial recording. Once is a killed job (a pass that merely ran out of time does not print this); on every pass it is a defect — set 'fetch-concurrency' to 1, which reads serially, and report it."
  fi
  rm -rf "$LANE_FETCH_DIR"
  LANE_FETCH_DIR=''
}

# ---------------------------------------------------------------------------
# THE ONE PULL REQUEST NOBODY IS EVER GOING TO LABEL.
#
# Consumers pin this repository's reusable workflows by exact sha and let
# Dependabot move the pin. Under a label gate that update can never merge: the
# bot does not label, and a human labelling fourteen repositories every week is
# the manual step the lane exists to remove. So the fleet either runs an
# unattended label gate OR it tracks this repository automatically — not both.
#
# This is the narrowest waiver that resolves that: ONE configured author, whose
# diff touches nothing but `.github/workflows/**`, and whose every changed line
# names this repository's reusable workflows. Anything else — a bot PR that also
# edits a job, a human PR that only moves a pin — falls back to the label. The
# waiver decides whether the label is required; it decides NOTHING about
# green-ness, so a pin bump still merges only when the required checks pass.
#
# Costs one API call, and only for an unlabelled pull request by the configured
# author, so the cheap gate above stays cheap for every ordinary one.
# ---------------------------------------------------------------------------
lane_is_pin_bump() {
  local num="$1" author="$2"
  [ -n "$PIN_BUMP_ACTOR" ] || return 1
  [ "$author" = "$PIN_BUMP_ACTOR" ] || return 1

  local files
  files="$(gh api --paginate "repos/$R/pulls/$num/files?per_page=100" \
    --jq '.[] | .filename, "@@patch@@", (.patch // ""), "@@end@@"' 2>/dev/null)" || return 1
  [ -n "$files" ] || return 1

  # A file outside the workflow directory, or a changed line that is not a pin
  # line, and the waiver is off. Judged on the PATCH rather than on the file
  # list, because "only workflow files changed" is not the claim being made —
  # "only the pin moved" is.
  local line in_patch=0 saw_pin=0
  while IFS= read -r line; do
    case "$line" in
      '@@patch@@') in_patch=1; continue ;;
      '@@end@@') in_patch=0; continue ;;
    esac
    if [ "$in_patch" -eq 0 ]; then
      case "$line" in
        .github/workflows/*) continue ;;
        *) return 1 ;;
      esac
    fi
    case "$line" in
      '+++'*|'---'*) continue ;;
      '+'*|'-'*)
        # `uses:` as well as the repository name: a substring match alone would
        # accept a line that merely MENTIONS the path — a comment, a doc string
        # — alongside whatever else that line does.
        case "$line" in
          *uses:*"$PIN_BUMP_REPO/.github/workflows/"*) saw_pin=1 ;;
          *) return 1 ;;
        esac
        ;;
    esac
  done <<<"$files"

  [ "$saw_pin" -eq 1 ]
}

# ---------------------------------------------------------------------------
# Say it ON THE PULL REQUEST, once per refused sha, for a refusal that skips
# the candidate rather than ending the pass. The Action log rotates out of easy
# reach; an operator (or the author) looking at the pull request is the one who
# most needs to know it was skipped and why. `already_commented_refusal` is the
# marker, same pattern as `already_released`, so a refusal that lasts several
# passes is not commented on every single one.
# Never fatal, deliberately unlike `already_released`'s comment: the candidate
# is already being skipped rather than merged, so a comment that fails to post
# must not, under `set -e`, take the WHOLE PASS down with it — that would turn a
# one-candidate refusal back into the exact head-of-line block the skip exists
# to end. Logged, not swallowed.
# ---------------------------------------------------------------------------
lane_comment_refusal_once() {
  local num="$1" sha="$2" err="$3" why="$4"
  [ -n "$sha" ] || return 0
  if already_commented_refusal "$num" "$sha"; then return 0; fi
  if ! gh api "repos/$R/issues/$num/comments" -f body="$(printf '%s\n\n%s\n\n%s\n' \
    "The merge lane tried to merge this pull request and GitHub refused: \`$err\`." \
    "$why" \
    "$(refused_marker "$sha")")" --silent 2>&1; then
    echo "::warning::could not comment #$num's skip — it is still visible above, in the run log" >&2
  fi
  return 0
}

# ---------------------------------------------------------------------------
# lane_log_unacted <ranked> <handled> <reason>
#
# One line for every `merge` in the ranking the pass did not reach, with why.
# A run that logs ten `merge:ready` lines and then `done, 0 action(s)` and
# nothing else sends an operator to the pull requests, which are clean, and
# leaves nowhere to look. `handled` is the space-separated numbers the batch
# already reported on itself (merged, or skipped with its own warning).
# ---------------------------------------------------------------------------
lane_log_unacted() {
  local ranked="$1" handled=" $2 " reason="${3:-not reached this pass}" _key num _sha row_verdict _rest
  while IFS=$'\t' read -r _key num _sha row_verdict _rest; do
    [ -n "$num" ] || continue
    [ "${row_verdict%%:*}" = "merge" ] || continue
    case "$handled" in *" $num "*) continue ;; esac
    echo "lane: not acted on this pass: #$num ($row_verdict) — $reason"
  done <<<"$ranked"
  return 0
}

# ---------------------------------------------------------------------------
# Say why GitHub refused, in GitHub's own words, and RETURN the code the caller
# passes on: 2 when the refusal is about this pull request alone, so the batch
# can go on, 1 when the world moved and the pass has to re-read it.
#
# THE MESSAGE USED TO GUESS, AND THE GUESS WAS WRONG. "Head moved, or the branch
# became unmergeable" is the common case and it reads like a diagnosis, so an
# operator looking at a lane that logs `merge:ready` and then `done, 0
# action(s)` checks the pull request, finds it `mergeable: true` and
# `mergeable_state: clean`, and has nowhere left to look. The actual refusal on
# two repositories was an HTTP 403 the lane threw away: a GitHub App may not
# create or update a file under `.github/workflows/` unless the installation
# grants it the `workflows` permission, and the fleet's own pull requests are
# overwhelmingly workflow pull requests. Whatever GitHub said is now quoted.
# ---------------------------------------------------------------------------
lane_report_refusal() {
  local what="$1" num="$2" err="$3" sha="${4:-}"
  # One line: an annotation is one line, and a multi-line body would be
  # truncated at the first newline with the reason usually below it.
  err="$(printf '%s' "$err" | tr '\n' ' ')"

  case "$err" in
    *'workflows'*permission*)
      echo "::error::$what of #$num was refused: the merge App may not write \`.github/workflows/**\` on this installation. Grant the App the \"Workflows\" repository permission (read and write) and accept the request on each installation — until then EVERY pull request that touches a workflow file is unmergeable by the lane, and only those. GitHub said: $err"
      return 2
      ;;
    *'Required status check'*'is expected'*|*'required status checks are expected'*)
      # THE HEAD-OF-LINE BLOCKER. GitHub words it two ways: one name
      # ("Required status check \"ci\" is expected.") or a count ("3 of 4
      # required status checks are expected."). Matching only the first let the
      # count form fall to the default arm and end every pass on entity-platform
      # from 10:14Z on 2026-11-13: one pull request whose ruleset still read a
      # cancelled duplicate CI run held ten CLEAN ones behind it. Measured on Telnet-Emulation run 35428114193:
      # `check_counts` had read a completed, successful `CI summary (rollup)`
      # for this exact head sha and ranked the pull request `merge:ready`, then
      # the merge API refused it with this 405 because the RULESET disagreed —
      # it was waiting on a check_suite the lane's flat, suite-blind read could
      # not see was newer. THAT DISAGREEMENT IS NOW CORRELATED IN
      # `check_counts` — it resolves a required name against the suite that
      # actually posted it, per (app, name), and holds a green whose app has a
      # later unfinished suite (see docs/merge-lane.md, "Superseded check_suite
      # vs a required context"). This arm is the residual belt: the correlation
      # reads the API's answer at one instant, a suite can appear between that
      # read and the merge call, and a legacy commit status is deliberately not
      # suite-scoped at all. So the 405 must still be survivable, and what
      # belongs HERE is that this refusal is about
      # THIS pull request's OWN required checks and nothing else in the
      # repository — no other candidate's checks, and no shared state like the
      # base tip, changed because GitHub said this. Ending the batch over it
      # starves every ready pull request behind this one, on every pass, for as
      # long as the disagreement lasts — measured at 47 minutes on #1422 while
      # this exact candidate sat refused at the head of the queue. So it is
      # skipped, not merged and not counted, and the batch moves on.
      echo "::warning::$what of #$num was refused: GitHub's ruleset says a required check is not yet posted for ${num}'s head, though the lane's own read called it green — a check_suite disagreement, not a change to anything else in the repository. Skipping #$num for this pass; it is re-read, not demoted. GitHub said: $err"
      # NOT SILENT ON THE PULL REQUEST ITSELF — see `lane_comment_refusal_once`.
      lane_comment_refusal_once "$num" "$sha" "$err" \
        "The lane's own read of ${sha:0:8} called the required checks green; GitHub's ruleset disagreed at merge time, most likely because a newer check run for the same commit was still in flight. This pull request was skipped for this pass — not demoted — and the lane will try it again on the next pass once the disagreement resolves itself."
      return 2
      ;;
    *'Required status check'*'is failing'*)
      # THE SAME DISAGREEMENT, OTHER DIRECTION. Measured on IntegrateIT runs
      # 36732975055..36733945176 (2026-09-30): #22329's `ci` FAILED on its
      # `pull_request` run and then PASSED on a later `workflow_dispatch` run of
      # the same workflow for the same head. `check_counts` reads check runs by
      # commit and takes the newer green; the ruleset only counts the suite
      # attached to the pull request, so it still read the failure and the merge
      # API refused with a 405. That refusal says nothing about any other
      # candidate or the base, yet it fell to the default arm and ENDED THE PASS
      # — #22329 ranked first on every pass and nothing merged for ~45 minutes
      # while ten pull requests were `merge:ready`. Skipped, not merged and not
      # counted, exactly like the `is expected` arm above.
      echo "::warning::$what of #$num was refused: GitHub's ruleset says a required check is FAILING on ${num}'s head, though the lane's own read called it green — usually a green re-run that GitHub does not attach to the pull request (a manual or dispatched run) over a failed pull-request run. Skipping #$num for this pass; it is re-read, not demoted. GitHub said: $err"
      lane_comment_refusal_once "$num" "$sha" "$err" \
        "The lane's own read of ${sha:0:8} called the required checks green, but GitHub's ruleset reports a required check as failing — most often a green re-run started by hand or by dispatch, which GitHub does not count for the pull request, over a failed run that it does. Re-run the failed pull-request check (or push) so the ruleset sees a green one. This pull request was skipped for this pass, not demoted, and other pull requests keep merging past it."
      return 2
      ;;
    *'code owner review'*|*'approving review'*|*'conversation must be resolved'*)
      # A REVIEW THE LANE CANNOT GIVE. Measured on IntegrateIT run 36408270569
      # (lane v5.107.1, 2026-09-28): the merge API refused #21400 with a 405,
      # "Repository rule violations found  Waiting on code owner review from
      # <owner>." The lane ranks on checks, not on reviews, so a ruleset (or
      # branch protection) that also requires a code-owner or approving review,
      # or resolved conversations, is invisible to `check_counts` and the pull
      # request reads `merge:ready`. That refusal is about THIS pull request's
      # own reviews and nothing else in the repository, so — exactly like the
      # required-status-check arm above — it is skipped and the batch moves on.
      # Falling through to the default arm ENDED THE PASS instead: #21400 sat
      # first in the ranking on every pass, and nothing merged in IntegrateIT
      # for 2.5 hours while about 17 pull requests were `merge:ready`.
      # Not classified up front as a `wait:` verdict on purpose: `reviewDecision`
      # is GraphQL-only (one more call per candidate per pass against the
      # fleet's shared App quota, #928), and it cannot see a bypass actor, so it
      # would hold pull requests GitHub would in fact merge. The merge call is
      # the one read that is never wrong about it.
      echo "::warning::$what of #$num was refused: GitHub requires a review on #$num that it does not have yet (a code-owner or approving review, or a resolved conversation) — about this pull request only. Skipping #$num for this pass; it is tried again every pass and merges once the review lands. GitHub said: $err"
      lane_comment_refusal_once "$num" "$sha" "$err" \
        "The lane's read of ${sha:0:8} called the required checks green, but this repository also requires a review the lane cannot give — a code-owner or approving review, or a resolved conversation. This pull request was skipped for this pass, not demoted, and other pull requests keep merging past it. The lane tries it again on every pass and merges it on the first pass after the review lands."
      return 2
      ;;
    *'HTTP 5'[0-9][0-9]*|*'Merge already in progress'*)
      # NOT A REFUSAL — GitHub gave no answer about this pull request. Measured
      # on entity-platform on 2026-11-04: a 502 whose merge landed anyway, then
      # 405 "Merge already in progress" on every retry while the pull request
      # stayed open. Ending the batch on it (return 1) let one pull request
      # stall the whole lane for seven runs. Skip it for this pass instead; the
      # next pass re-reads it, and `lane_landed_commit` holds it if it landed.
      echo "::warning::$what of #$num got no clear answer from GitHub — the call may have been carried out anyway. Skipping #$num for this pass; the next pass re-reads it and does not merge it twice. GitHub said: $err"
      return 2
      ;;
  esac

  echo "::warning::$what of #$num was refused — head moved, or the branch became unmergeable. Re-reading next pass. GitHub said: $err"
  return 1
}

# ---------------------------------------------------------------------------
# THE NUMBERED-FILE COLLISION HOLD (`numbered-paths`) — the reads.
#
# Two pull requests that each add "the next free number" (an ADR, a migration)
# both pass their own CI and, on a base that does not require up-to-date
# branches, both merge — and the base's numbering gate goes red, which halts
# the whole lane until someone renumbers. So, immediately before a merge call,
# a candidate that ADDS a numbered file under a configured directory is checked
# against the numbers the base tip already holds there, and against the ones
# this pass already merged. A number held under a DIFFERENT name is a hold:
# `hold:number-taken`, one comment on the pull request naming the holder and
# the next free number, and the batch goes on — it is not counted as an action.
#
# Cost: one paginated file-list read per merge candidate, and one tree read per
# configured directory per pass, made only when some candidate claims a number.
#
# FAIL-SAFE: HOLD THE ONE PULL REQUEST, NEVER MERGE BLIND, NEVER HALT. When the
# file list or the base listing cannot be read, whether the merge would break
# the base is unknown. Merging anyway is the exact failure this hold exists to
# prevent; halting the lane would turn one unreadable directory into a stopped
# queue. So the candidate is held for this pass (`hold:number-unread`, logged,
# no comment — it is not the author's to fix) and the next pass reads again.
# A directory the base does not have yet (404) is not a failure: it holds no
# number.
# ---------------------------------------------------------------------------
number_taken_marker() { printf '<!-- merge-lane:number-taken:%s -->' "$1"; }

already_commented_number_taken() {
  local num="$1" sha="$2" bodies
  bodies="$(gh api --paginate "repos/$R/issues/$num/comments?per_page=100" --jq '.[].body' 2>/dev/null || true)"
  printf '%s\n' "$bodies" | grep -cF -- "$(number_taken_marker "$sha")" >/dev/null
}

# Once per head sha, like `lane_comment_refusal_once`, and never fatal for the
# same reason: the pull request is already being held rather than merged.
lane_comment_number_taken_once() {
  local num="$1" sha="$2" mine="$3" holder="$4" where="$5" n="$6" next="$7" advice
  [ -n "$sha" ] || return 0
  if already_commented_number_taken "$num" "$sha"; then return 0; fi
  advice="Renumber it to \`$next\`, the next number free on \`$LANE_BASE\` (rename the file and anything that refers to it), and push; the lane merges it on a later pass once its checks are green again."
  [ "$next" != '-' ] || advice="Renumber it to a number \`$LANE_BASE\` does not hold yet and push; the lane merges it on a later pass once its checks are green again."
  if ! gh api "repos/$R/issues/$num/comments" -f body="$(printf '%s\n\n%s\n\n%s\n' \
    "The merge lane did not merge this pull request: \`$mine\` takes number $n, but \`$holder\` $where." \
    "$advice Nothing else is wrong as far as the lane knows, and other pull requests keep merging past this one." \
    "$(number_taken_marker "$sha")")" --silent 2>&1; then
    echo "::warning::could not comment #$num's number-taken hold — it is still visible above, in the run log" >&2
  fi
  return 0
}

# lane_numbered_base_listing <base-sha> — every file directly under each
# configured directory at <base-sha>, one repo path a line. Read ONCE per pass:
# the answer (or the failure) is kept, keyed by the tip, and a merge moves the
# tip, so the next pass reads the directory as it now stands. Returns 1, with
# the reason on stderr, when a directory could not be read.
lane_numbered_base_listing() {
  local base="$1" cache="$LANE_TMP/numbered-base-$1" prefix dir out err rc f
  if [ -f "$cache.failed" ]; then
    cat "$cache.failed" >&2
    return 1
  fi
  if [ -f "$cache" ]; then
    cat "$cache"
    return 0
  fi
  err="$LANE_TMP/numbered-base-err"
  : >"$cache.part"
  while IFS= read -r prefix; do
    [ -n "$prefix" ] || continue
    dir="${prefix%/}"
    rc=0
    out="$(LANE_SNAP='' gh api "repos/$R/git/trees/$base:$dir" \
      --jq '.tree[] | select(.type == "blob") | .path' 2>"$err")" || rc=$?
    if [ "$rc" -ne 0 ]; then
      # Not on the base yet: the first file of its kind holds no number.
      if grep -cF 'HTTP 404' "$err" >/dev/null; then continue; fi
      printf 'reading %s at %s failed: %s\n' "$prefix" "${base:0:12}" "$(tr '\n' ' ' <"$err")" >"$cache.failed"
      cat "$cache.failed" >&2
      rm -f "$cache.part"
      return 1
    fi
    while IFS= read -r f; do
      [ -z "$f" ] || printf '%s%s\n' "$prefix" "$f" >>"$cache.part"
    done <<<"$out"
  done <<<"$NUMBERED_PATHS"
  mv -f "$cache.part" "$cache"
  cat "$cache"
}

# lane_numbered_guard <num> <sha> — 0 when the merge may go ahead, 2 when the
# pull request is held for this pass (logged, and commented on for a clash).
# Sets LANE_NUMBERED_PENDING to what it claims, for the caller to record into
# the in-pass set once the merge lands.
lane_numbered_guard() {
  local num="$1" sha="$2" base="${LANE_PASS_BASE:-$LANE_BASE}" files claims listing claimed='' claimed_file clash
  LANE_NUMBERED_PENDING=''
  if ! files="$(LANE_SNAP='' gh api --paginate "repos/$R/pulls/$num/files?per_page=100" \
    --jq '.[] | [.status, .filename, (.previous_filename // "")] | @tsv' 2>/dev/null)"; then
    echo "::warning::lane: #$num NOT merged — its file list could not be read, so whether it takes a number already held under numbered-paths is unknown. Held for this pass, never merged blind; the next pass reads it again."
    LANE_NUMBERED_HELD[$num]='hold:number-unread'
    return 2
  fi
  claims="$(lane_numbered_claims "$NUMBERED_PATHS" "$files")"
  [ -n "$claims" ] || return 0
  if ! listing="$(lane_numbered_base_listing "$base" 2>"$LANE_TMP/numbered-why")"; then
    echo "::warning::lane: #$num NOT merged — it adds a numbered file, and the numbered directories on $LANE_BASE could not be listed ($(tr '\n' ' ' <"$LANE_TMP/numbered-why")). Held for this pass, never merged blind; the rest of the batch goes on."
    LANE_NUMBERED_HELD[$num]='hold:number-unread'
    return 2
  fi
  claimed_file="$LANE_TMP/numbered-claimed-$base"
  [ ! -f "$claimed_file" ] || claimed="$(cat "$claimed_file")"
  if clash="$(lane_numbered_clash "$NUMBERED_PATHS" "$files" "$listing"$'\n'"$claimed")"; then
    local mine holder n next where
    IFS=$'\t' read -r mine holder n next <<<"$clash"
    where="is already on \`$LANE_BASE\`"
    if [[ $'\n'"$claimed"$'\n' == *$'\n'"$holder"$'\n'* ]]; then
      where="was merged into \`$LANE_BASE\` by the lane earlier in the same pass"
    fi
    echo "::warning::lane: #$num NOT merged — number-taken: $mine takes number $n, but $holder ${where//\`/}. Held, not counted; the rest of the batch goes on. Next free: $next."
    LANE_NUMBERED_HELD[$num]='hold:number-taken'
    lane_comment_number_taken_once "$num" "$sha" "$mine" "$holder" "$where" "$n" "$next"
    return 2
  fi
  LANE_NUMBERED_PENDING="$claims"
  return 0
}

# ---------------------------------------------------------------------------
# THE MERGED-RESULT CHECK (`merged-result-check`, #1820), the lane's side. The
# decisions and the git/docker mechanics are in `merge-lane-merged-result.sh`.
# ---------------------------------------------------------------------------
mrc_marker() { printf '<!-- merge-lane:merged-result:%s -->' "$1"; }

lane_comment_merged_result_once() { # <num> <sha> <verdict> <tip> <out-file> [<ahead>]
  local num="$1" sha="$2" verdict="$3" tip="$4" out="$5" ahead="${6:-}" bodies tail where
  where="the current tip \`${tip:0:12}\`"
  # A batch member: the tree that went red also held the members stacked
  # before it, which were green without it and merge ahead of it.
  [ -z "$ahead" ] || where="$where together with $ahead (stacked ahead of it in one batch check, green without it, and merging first)"
  bodies="$(gh api "repos/$R/issues/$num/comments?per_page=100" --paginate --jq '.[].body' 2>/dev/null)" || bodies=''
  if printf '%s\n' "$bodies" | grep -cF -- "$(mrc_marker "$sha")" >/dev/null; then return 0; fi
  # The output is the pull request's own code talking. Inside a `~~~~` fence a
  # mention notifies nobody; a line that would close the fence is dropped.
  tail="$(tail -n 30 "$out" 2>/dev/null | grep -v '^[[:space:]]*~~~' | cut -c1-300)"
  if ! gh api "repos/$R/issues/$num/comments" -f body="$(printf '%s\n\n%s\n\n%s\n%s\n%s\n\n%s\n' \
    "The merge lane did not merge this pull request: \`$verdict\`." \
    "Its own CI was green, but against an older \`$LANE_BASE\`. Built on top of $where, the repository's merged-result check did not pass, so the branch was updated instead and its CI now re-runs on the new base. If that run is red, the failure is between this change and something merged after it went green. The last lines of the check:" \
    '~~~~text' "$tail" '~~~~' \
    "$(mrc_marker "$sha")")" --silent 2>&1; then
    echo "::warning::could not comment #$num's merged-result verdict — it is in the run log above" >&2
  fi
  return 0
}

# lane_merged_result_guard <num> <sha> — 0 when the merge may go ahead, 2 when
# the candidate was held or updated instead.
lane_merged_result_guard() {
  local num="$1" sha="$2" tip_date='' tip_epoch='' green='' green_epoch='' spent plan res rc secs verdict would work
  # Only a check that RUNS for this candidate leaves facts a vouch may read.
  LANE_MRC_LAST=''
  if [ -n "${LANE_MRC_DONE[$num:$sha]:-}" ]; then
    echo "lane: #$num NOT merged — the merged-result check already answered '${LANE_MRC_DONE[$num:$sha]}' for ${sha:0:8} in this run; not checked again until the head moves or the next run"
    LANE_MRC_HELD[$num]="${LANE_MRC_DONE[$num:$sha]}"
    return 2
  fi
  # CLEARED BY THIS PASS'S BATCH CHECK — only as the queue's next member, and
  # only on the exact tip the batch was stacked on or the lane's own merge of
  # the member before it. Anything else ends the batch, and this candidate and
  # every member after it is checked on its own below, as before.
  # A candidate that is not a member (skipped from the stack) does not touch the
  # queue: if it does not merge, the tip is unchanged and the batch goes on; if
  # it does, the next member finds a tip it was not checked on.
  if [ "${#LANE_MRC_BATCH_QUEUE[@]}" -gt 0 ] && [[ " ${LANE_MRC_BATCH_QUEUE[*]} " == *" $num:$sha "* ]]; then
    local live=''
    live="$(LANE_SNAP='' gh api "repos/$R/commits/$LANE_BASE" --jq '.sha' 2>/dev/null)" || live=''
    # NEVER STOP THE BASE ON AN UNCHECKED TREE (#1820 review, finding 2). Only
    # the member that ends a prefix a check in this run answered green leaves
    # the base on a checked tree. So the first member of each stretch up to
    # such an end goes only if this pass can still merge the whole stretch —
    # its action allowance, its base-health share, its deadline; otherwise the
    # cleared prefix shrinks to the last checked end, which is where the base
    # already is. The members inside a promised stretch are not asked again.
    local seg='' pos=$((${LANE_MRC_BATCH_POS:-0} + 1))
    if [ "${LANE_MRC_BATCH_QUEUE[0]}" = "$num:$sha" ] && [ -n "$LANE_MRC_BATCH_TIP" ] && [ "$live" = "$LANE_MRC_BATCH_TIP" ]; then
      if [ "$pos" -le "${LANE_MRC_BATCH_SEG_END:-0}" ]; then
        seg="go:$LANE_MRC_BATCH_SEG_END"
      else
        seg="$(lane_merged_result_batch_segment "$pos" "${LANE_MRC_BATCH_ENDS:-}" \
          $((${LANE_MRC_BATCH_ROOM:-0} - ${PASS_ACTED:-0})) $((${PASS_BUDGET:-600} - ($(date -u +%s) - LANE_STARTED))))"
      fi
      if [ "${seg%%:*}" != go ]; then
        echo "lane: merged-result batch shrunk to its last checked prefix ($((pos - 1)) merged) — #$num starts a stretch this pass cannot finish (${seg#stop:}); #$num and the rest are checked on their own"
        LANE_MRC_BATCH_QUEUE=() LANE_MRC_BATCH_TIP=''
      fi
    fi
    if [ "${seg%%:*}" = go ]; then
      LANE_MRC_BATCH_SEG_END="${seg#go:}" LANE_MRC_BATCH_POS="$pos"
      LANE_MRC_BATCH_QUEUE=("${LANE_MRC_BATCH_QUEUE[@]:1}")
      LANE_MRC_LAST="$num $sha ${LANE_MRC_BATCH_FACTS[$num:$sha]:-b - -}"
      LANE_MRC_BATCH_PENDING="$num:$sha" LANE_MRC_BATCH_PREV="$live" LANE_MRC_BATCH_TIP=''
      echo "lane: merged-result #$num ${sha:0:8}: cleared by this pass's batch check, merging onto ${live:0:8}"
      return 0
    fi
    # A refused merge inside a promised stretch lands here too: its tip never
    # advanced, so nothing after it merges on the batch's verdict.
    [ -n "$seg" ] || echo "lane: merged-result batch ended at #$num — $LANE_BASE is ${live:0:8}, the batch expected ${LANE_MRC_BATCH_TIP:-the merge of the member before it} with #${LANE_MRC_BATCH_QUEUE[0]%%:*} next; #$num and the rest are checked on their own"
    LANE_MRC_BATCH_QUEUE=() LANE_MRC_BATCH_TIP=''
  fi
  if tip_date="$(gh api "repos/$R/commits/$LANE_BASE" --jq '.commit.committer.date' 2>/dev/null)" && [ -n "$tip_date" ]; then
    tip_epoch="$(date -u -d "$tip_date" +%s 2>/dev/null)" || tip_epoch=''
  fi
  # When the candidate's CI fixed its merge ref: the EARLIEST pull_request run
  # on this head. A re-run keeps its run's original merge ref, so the earliest
  # is the conservative answer. Unread is unknown, and unknown is `check`.
  if green="$(gh api "repos/$R/actions/runs?head_sha=$sha&event=pull_request&per_page=100" \
    --jq '[.workflow_runs[].created_at] | min // empty' 2>/dev/null)" && [ -n "$green" ]; then
    green_epoch="$(date -u -d "$green" +%s 2>/dev/null)" || green_epoch=''
  fi
  spent=$(($(date -u +%s) - LANE_STARTED))
  plan="$(lane_merged_result_plan "$MERGED_RESULT_CHECK" "$LANE_STRICT" "$tip_epoch" "$green_epoch" "$spent" "$MERGED_RESULT_TIMEOUT")"
  case "$plan" in
    off | skip:strict) return 0 ;;
    covered)
      echo "lane: merged-result #$num: covered — $LANE_BASE's tip ($tip_date) predates its CI ($green), so that CI already built on it"
      return 0
      ;;
    hold:no-time)
      if [ "$MERGED_RESULT_MODE" = "report" ]; then
        echo "lane: merged-result #$num: not checked, ${spent}s of the run spent and the check may take ${MERGED_RESULT_TIMEOUT}s (report mode — merging as before)"
        return 0
      fi
      echo "::warning::lane: #$num NOT merged — its base moved since its CI and the merged-result check needs up to ${MERGED_RESULT_TIMEOUT}s, but ${spent}s of this run are spent. Held for this pass, never merged unchecked; the next pass checks it first."
      LANE_MRC_HELD[$num]='hold:merged-result-no-time'
      return 2
      ;;
  esac

  work="$LANE_TMP/mrc"
  res="$(mrc_check "$work" "${GITHUB_SERVER_URL:-https://github.com}/$R.git" "$LANE_BASE" "$num" "$sha" \
    "$MERGED_RESULT_TIMEOUT" "$MERGED_RESULT_IMAGE" "$MERGED_RESULT_CHECK")"
  local MRC_TIP MRC_FORK MRC_TREE
  read -r rc secs MRC_TIP MRC_FORK MRC_TREE <<<"$res"
  LANE_MRC_LAST="$num $sha $rc ${MRC_TIP:--} ${MRC_TREE:--}"
  if [ "$rc" = "3" ]; then
    echo "lane: merged-result #$num: covered — its head already contains $LANE_BASE's tip (${secs}s to find out)"
    return 0
  fi
  verdict="$(lane_merged_result_verdict "$rc" "$MERGED_RESULT_MODE")"
  would="$(lane_merged_result_verdict "$rc" enforce)"
  # One line per check, always in the same shape, so the cost and the catch
  # rate can be read straight off the lane's logs.
  echo "lane: merged-result #$num ${sha:0:8} on ${MRC_TIP:0:8} (fork ${MRC_FORK:0:8}): rc=$rc in ${secs}s → $would (mode=$MERGED_RESULT_MODE)"
  lane_merged_result_out "#$num" "$work/out"
  if [ "$MERGED_RESULT_MODE" = "report" ]; then
    [ "$would" = merge ] || echo "::notice::lane: merged-result #$num would be '$would' under enforce; report mode merges as before"
    return 0
  fi
  case "$verdict" in
    merge) return 0 ;;
    hold:*)
      echo "::warning::lane: #$num NOT merged — $verdict. The merged result could not be built or read, so it is held for the rest of this run; never merged unchecked."
      LANE_MRC_HELD[$num]="$verdict"
      # Not re-tried in this run: a command that burns its timeout and then
      # answers `unread` must not take the run's ceiling from everyone else.
      LANE_MRC_DONE[$num:$sha]="$verdict"
      return 2
      ;;
  esac
  # update:behind(...), the strict base's answer, for this one candidate.
  lane_merged_result_update "$num" "$sha" "$verdict" "$MRC_TIP" "$work/out"
  return 2
}

# lane_merged_result_update <num> <sha> <verdict> <tip> <out> [<ahead>] — the
# answer to a red (or out-of-time) merged result: the strict base's update,
# for this one candidate, and one comment per head. <ahead> names the batch
# members that were stacked before it and merge ahead of it.
lane_merged_result_update() {
  local num="$1" sha="$2" verdict="$3" tip="$4" out="$5" ahead="${6:-}" update_err
  LANE_MRC_HELD[$num]="$verdict"
  LANE_MRC_DONE[$num:$sha]="$verdict"
  if update_err="$(gh api -X PUT "repos/$R/pulls/$num/update-branch" \
    -f expected_head_sha="$sha" --silent 2>&1)"; then
    echo "::notice::lane: #$num NOT merged — $verdict on ${tip:0:8}${ahead:+ with $ahead stacked ahead of it}; updated onto $LANE_BASE, its own CI now re-runs on the new base"
    lane_comment_merged_result_once "$num" "$sha" "$verdict" "$tip" "$out" "$ahead"
  else
    echo "::warning::lane: #$num NOT merged — $verdict, and updating the branch was refused: $(printf '%s' "$update_err" | tr '\n' ' ' | cut -c1-300). Held for this pass."
  fi
}

# lane_merged_result_out <label> <out> — the check's output in the log, as a
# group. The output is the pull request's code talking: between stop-commands
# it cannot issue a workflow command (a mask, a fake notice, an endgroup).
lane_merged_result_out() {
  local stop
  stop="mrc-$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')${RANDOM}"
  echo "::group::merged-result $1 output (last 60 lines)"
  echo "::stop-commands::$stop"
  tail -n 60 "$2" 2>/dev/null || true
  echo "::$stop::"
  echo "::endgroup::"
}

# ---------------------------------------------------------------------------
# lane_merged_result_batch <num:sha>... — the pass's merge candidates, in rank
# order. Checks up to MERGED_RESULT_BATCH_MAX of them with ONE check on their
# stacked tree, bisects a red one, and leaves the members it cleared in
# LANE_MRC_BATCH_QUEUE for `lane_merged_result_guard` to let through, in order.
# It merges nothing itself: every merge still goes through `lane_take_action`,
# with its fresh read, its `sha=` and the base-health rules between merges.
#
# Fewer than two members is a no-op, so batch size 1 is today's per-candidate
# check exactly. See `merge-lane-merged-result.sh`, "BATCHED CHECKING".
# ---------------------------------------------------------------------------
lane_merged_result_batch() {
  local m members=() eligible state='' resume='' saved_tip='' lo=0 hi=0 hv='-' n step k res rc secs fork would
  local spent work label i next deferred='' line hi_seen=1 greens=''
  LANE_MRC_BATCH_QUEUE=() LANE_MRC_BATCH_TIP='' LANE_MRC_BATCH_PENDING=''
  LANE_MRC_BATCH_FACTS=() LANE_MRC_BATCH_ENDS='' LANE_MRC_BATCH_POS=0 LANE_MRC_BATCH_SEG_END=0
  for m in "$@"; do
    [ -z "${LANE_MRC_DONE[$m]:-}" ] || continue
    members+=("$m")
  done
  eligible="$(IFS=,; printf '%s' "${members[*]}")"
  if [ -n "${MERGED_RESULT_STATE_SAVED:-}" ]; then
    state="$MERGED_RESULT_STATE_SAVED"
    # One pass resumes it at most once; rewritten below only while unfinished.
    MERGED_RESULT_STATE_SAVED=''
    resume="$(lane_merged_result_batch_resume "$state" "$eligible")"
    case "$resume" in
      none:*)
        echo "lane: merged-result batch: the saved bisection is not resumed — ${resume#none:}"
        resume=''
        ;;
      *)
        # The saved state is a HINT, never a proof (#1820 review): anyone who
        # can write the Actions cache can shape it. Its green prefix is
        # dropped (lo=0) and its red prefix only picks the next probe; the
        # culprit is named only after THIS run's own check went red on it.
        read -r saved_tip _ hi hv line <<<"$resume"
        lo=0 hi_seen=''
        read -ra members <<<"${line//,/ }"
        ;;
    esac
  fi
  [ -n "$resume" ] || members=("${members[@]:0:$MERGED_RESULT_BATCH_MAX}")
  [ "${#members[@]}" -ge 2 ] || return 0
  label="[$(printf '#%s ' "${members[@]%%:*}" | sed 's/ $//')]"
  spent=$(($(date -u +%s) - LANE_STARTED))
  if ! lane_merged_result_fits "$spent" "$MERGED_RESULT_TIMEOUT"; then
    echo "lane: merged-result batch $label not started — ${spent}s of the run spent and a check may take ${MERGED_RESULT_TIMEOUT}s; each is held for the next pass, never merged unchecked"
    [ -z "$resume" ] || printf '%s\n' "$state" >"$MERGED_RESULT_STATE_FILE"
    return 0
  fi
  work="$LANE_TMP/mrc"
  if ! mrc_stack "$work" "${GITHUB_SERVER_URL:-https://github.com}/$R.git" "$LANE_BASE" "${members[@]}"; then
    echo "::warning::lane: merged-result batch $label could not be stacked (the fetch or the tip was unreadable) — each candidate is checked on its own"
    return 0
  fi
  for m in ${MRC_B_SKIP[@]+"${MRC_B_SKIP[@]}"}; do
    echo "lane: merged-result batch: #${m%%:*} skipped from the batch for this pass — ${m#*:} on top of the stack; checked on its own"
  done
  n="${#MRC_B_IN[@]}"
  # A resumed bisection holds only for the identical stack on the identical tip.
  if [ -n "$resume" ] && { [ "$MRC_TIP" != "$saved_tip" ] || [ "${MRC_B_IN[*]}" != "${members[*]}" ]; }; then
    echo "lane: merged-result batch: the saved bisection is not resumed — $LANE_BASE or the stack changed since it was saved"
    resume='' lo=0 hi=0 hv='-'
  elif [ -n "$resume" ]; then
    echo "lane: merged-result batch $label on ${MRC_TIP:0:8}: resuming the bisection — prefix $lo green, prefix $hi red"
  fi
  [ "$n" -ge 1 ] || return 0
  label="[$(printf '#%s ' "${MRC_B_IN[@]%%:*}" | sed 's/ $//')]"
  while :; do
    step="$(lane_merged_result_batch_step "$n" "$lo" "$hi")"
    # A red prefix taken from the saved hint is re-checked before it blames.
    if [ "${step%%:*}" = culprit ] && [ -z "$hi_seen" ]; then step="check:${step#culprit:}"; fi
    case "$step" in merge:* | culprit:*) break ;; esac
    k="${step#check:}"
    spent=$(($(date -u +%s) - LANE_STARTED))
    if ! lane_merged_result_fits "$spent" "$MERGED_RESULT_TIMEOUT"; then
      deferred=1
      break
    fi
    res="$(mrc_check_prefix "$work" "$k" "$MERGED_RESULT_TIMEOUT" "$MERGED_RESULT_IMAGE" "$MERGED_RESULT_CHECK")"
    read -r rc secs fork <<<"$res"
    would="$(lane_merged_result_verdict "$rc" enforce)"
    # One line per check, in a fixed shape, as the single check's.
    echo "lane: merged-result batch [$(printf '#%s ' "${MRC_B_IN[@]:0:$k}" | sed 's/:[0-9a-f]*//g; s/ $//')] on ${MRC_TIP:0:8} (fork ${fork:0:8}): rc=$rc in ${secs}s → $would (mode=$MERGED_RESULT_MODE)"
    lane_merged_result_out "batch of $k" "$work/out"
    if [ "$MERGED_RESULT_MODE" = report ]; then
      [ "$would" = merge ] || echo "::notice::lane: merged-result batch $label would be '$would' under enforce and bisected; report mode merges as before"
      lo="$n" hi=0 greens="$n"
      break
    fi
    next="$(lane_merged_result_batch_apply "$lo" "$hi" "$k" "$would")"
    if [ "$next" = stop ]; then
      echo "::warning::lane: merged-result batch $label answered '$would', which implicates no member — nothing is cleared by it, and each candidate is checked on its own"
      return 0
    fi
    # A prefix this run's own check answered green on its own stacked tree:
    # the base may stop on it (`lane_merged_result_batch_segment`).
    [ "$would" != merge ] || greens="$greens $k"
    if [ "$would" != merge ]; then
      hv="$would" hi_seen=1
      cp "$work/out" "$work/out.red" 2>/dev/null || true
    fi
    read -r lo hi <<<"$next"
  done
  step="$(lane_merged_result_batch_step "$n" "$lo" "$hi")"
  # The cleared prefix: members 1..lo, whose stacked tree was checked green on
  # MRC_TIP. Only the last of them merges onto that exact tree, so only it may
  # vouch (`b` for the others, see `lane_merged_result_vouch`).
  for ((i = 0; i < lo; i++)); do
    LANE_MRC_BATCH_QUEUE+=("${MRC_B_IN[i]}")
    LANE_MRC_BATCH_FACTS[${MRC_B_IN[i]}]='b - -'
  done
  # The checked ends inside the cleared prefix (lo is always one of them).
  for k in $greens; do
    [ "$k" -gt "$lo" ] || LANE_MRC_BATCH_ENDS="$LANE_MRC_BATCH_ENDS $k"
  done
  LANE_MRC_BATCH_ENDS="${LANE_MRC_BATCH_ENDS# }"
  # shellcheck disable=SC2153 # MRC_B_TREE is set by mrc_stack, in the module
  if [ "$lo" -gt 0 ]; then
    LANE_MRC_BATCH_FACTS[${MRC_B_IN[lo - 1]}]="0 $MRC_TIP ${MRC_B_TREE[lo - 1]}"
    LANE_MRC_BATCH_TIP="$MRC_TIP"
  fi
  case "$step" in
    culprit:*)
      k="${step#culprit:}"
      m="${MRC_B_IN[k - 1]}"
      local ahead=''
      [ "$lo" -eq 0 ] || ahead="$(printf '#%s ' "${MRC_B_IN[@]:0:$lo}" | sed 's/:[0-9a-f]*//g; s/ $//')"
      echo "lane: merged-result batch $label: #${m%%:*} breaks it (prefix $((k - 1)) green, prefix $k ${hv}) — ${lo} member(s) cleared, $((n - k)) back to the queue"
      lane_merged_result_update "${m%%:*}" "${m#*:}" "$hv" "$MRC_TIP" "$work/out.red" "$ahead"
      ;;
    merge:*)
      echo "lane: merged-result batch $label: all $n cleared on ${MRC_TIP:0:8}"
      ;;
  esac
  if [ -n "$deferred" ]; then
    echo "::notice::lane: merged-result batch $label: bisection deferred — ${spent}s of the run spent and a check may take ${MERGED_RESULT_TIMEOUT}s (prefix $lo green, prefix $hi red of $n). ${lo} member(s) cleared; the rest are never merged unchecked${MERGED_RESULT_STATE_FILE:+, and the next run resumes the bisection}"
    if [ -n "$MERGED_RESULT_STATE_FILE" ] && [ "$hi" -gt 0 ]; then
      printf 'v1 %s %s %s %s %s\n' "$MRC_TIP" "$lo" "$hi" "$hv" "$(IFS=,; printf '%s' "${MRC_B_IN[*]}")" >"$MERGED_RESULT_STATE_FILE"
    fi
  fi
  return 0
}

# lane_merged_result_batch_advance — a cleared batch member's merge landed.
# The next member's tip is the new one only when its first parent is the tip
# this member was cleared on, i.e. nothing else landed in between.
lane_merged_result_batch_advance() {
  local read_out='' new='' parent=''
  LANE_MRC_BATCH_PENDING=''
  if read_out="$(LANE_SNAP='' gh api "repos/$R/commits/$LANE_BASE" --jq '.sha + " " + (.parents[0].sha // "")' 2>/dev/null)"; then
    read -r new parent <<<"$read_out"
  fi
  if [ -n "$new" ] && [ -n "$LANE_MRC_BATCH_PREV" ] && [ "$parent" = "$LANE_MRC_BATCH_PREV" ]; then
    LANE_MRC_BATCH_TIP="$new"
  elif [ "${#LANE_MRC_BATCH_QUEUE[@]}" -gt 0 ]; then
    echo "lane: merged-result batch ended — $LANE_BASE is ${new:-unread} (parent ${parent:-unread}), not a merge directly onto ${LANE_MRC_BATCH_PREV:0:8}; the rest of the batch is checked on its own"
    LANE_MRC_BATCH_QUEUE=() LANE_MRC_BATCH_TIP=''
  fi
}

# lane_merged_result_vouch_after_merge <num> <sha> — called once a merge landed,
# only while `merged-result-vouch-max` is above 0. Decides, with the pure
# `lane_merged_result_vouch`, whether the merge vouches for the tip it created,
# and records it in `LANE_TIP_DEPTH` for `lane_base_is_vouched`. One fixed-shape
# line either way, so the effect can be counted from the lane's logs:
#   lane: vouched <newtip> by merged-result #N (chain k/max)
#   lane: no vouch by merged-result #N for <newtip> — <reason> (chain k/max)
lane_merged_result_vouch_after_merge() {
  local num="$1" sha="$2" f_num='' f_sha='' rc='' tip='' tree='' depth='' read_out='' new='' new_tree='' decision
  read -r f_num f_sha rc tip tree <<<"$LANE_MRC_LAST"
  if [ "$f_num" != "$num" ] || [ "$f_sha" != "$sha" ]; then rc='' tip='' tree=''; fi
  LANE_MRC_LAST=''
  if [ -n "$rc" ] && [ -n "$tip" ] && [ "$tip" != - ]; then depth="${LANE_TIP_DEPTH[$tip]:-}"; fi
  # The new tip and its tree, read AFTER the merge. A tip someone else moved in
  # between has a different tree, and so does a stale read of the old tip: both
  # are `no`, which is today's wait.
  # `LANE_SNAP=''`: live, never this pass's snapshot, which predates the merge.
  if [ -n "$rc" ] && read_out="$(LANE_SNAP='' gh api "repos/$R/commits/$LANE_BASE" --jq '.sha + " " + .commit.tree.sha' 2>/dev/null)"; then
    read -r new new_tree <<<"$read_out"
  fi
  decision="$(lane_merged_result_vouch "$MERGED_RESULT_VOUCH_MAX" "$MERGED_RESULT_MODE" "$rc" "$tip" "$depth" "$tree" "$new" "$new_tree")"
  case "$decision" in
    vouch:*)
      LANE_TIP_DEPTH[$new]="${decision#vouch:}"
      echo "lane: vouched ${new:0:12} by merged-result #$num (chain ${decision#vouch:}/$MERGED_RESULT_VOUCH_MAX)"
      ;;
    *)
      echo "lane: no vouch by merged-result #$num for ${new:-unread} — ${decision#no:} (chain ${depth:-none}/$MERGED_RESULT_VOUCH_MAX)"
      ;;
  esac
  return 0
}

# ---------------------------------------------------------------------------
# Take one action. 0 if it landed, 1 if GitHub refused it — a refusal is never
# retried in place, because the reason for it is always that the world moved,
# and the next pass is where the lane looks at the world it moved to. 2 is the
# exception described above: refused, but about this pull request only.
# ---------------------------------------------------------------------------
lane_take_action() {
  local action_num="$1" action_sha="$2" action_verdict="$3"

  case "${action_verdict%%:*}" in
    merge)
      # `sha=` is not decoration. It makes the merge conditional on the head
      # still being the commit every check above was read against; a push that
      # landed while this pass was running fails the call instead of merging
      # code nothing verified. This is the race Mergify closed by owning the
      # queue, and it has to be closed explicitly now that we do.
      # stderr is captured rather than left to the log: it is the only place
      # GitHub says WHY, and a refusal the lane cannot explain costs hours.
      #
      # AND THE PULL REQUEST IS READ AGAIN FIRST, NOW (#1514). The walk read
      # every candidate before the batch acts, so the read this merge rests on
      # can be the whole walk old. A label removed or a draft flipped inside
      # that window is a hold the lane must honour, and `sha=` cannot see either.
      # One call per merge, never per candidate. Anything but `ok` skips this
      # pull request for the pass (return 2) and the batch goes on.
      # AND NOT IF THE MERGED RESULT IS RED (`merged-result-check`, #1820). Off,
      # and nothing read, unless the caller declared the command. A hold or an
      # update is return 2: not merged, not counted, the batch goes on.
      # FIRST, before the fresh read below: the check can take minutes, and a
      # label removed or a draft flipped while it ran must still be seen.
      # `:-` first: this arm is also lifted into harnesses that never set it.
      local mrc_cmd="${MERGED_RESULT_CHECK:-}"
      if [ -n "${mrc_cmd//[[:space:]]/}" ]; then
        local mrc_rc=0
        lane_merged_result_guard "$action_num" "$action_sha" || mrc_rc=$?
        [ "$mrc_rc" -eq 0 ] || return 2
      fi
      local fresh=() premerge
      mapfile -t fresh < <(LANE_SNAP='' gh api "repos/$R/pulls/$action_num" \
        --jq '.state, (.draft|tostring), .head.sha, ((.labels // []) | map(.name) | join(",")), ((.head.repo.full_name // "") == .base.repo.full_name | tostring)' 2>/dev/null)
      if [ "${#fresh[@]}" -ne 5 ]; then
        premerge="skip:fresh-read-unreadable"
      else
        premerge="$(lane_premerge_verdict "$REQUIRE_LABEL" "${LANE_LABEL_WAIVED[$action_num]:-}" \
          "$action_sha" "${fresh[0]}" "${fresh[1]}" "${fresh[2]}" "${fresh[3]}" "${fresh[4]}")"
      fi
      if [ "$premerge" != "ok" ]; then
        echo "::warning::lane: #$action_num NOT merged — $premerge on a fresh read immediately before the merge call (the walk had ranked it $action_verdict). Skipped for this pass; nothing else in the batch changes."
        return 2
      fi
      # AND NOT IF THE BASE ALREADY HOLDS IT. A merge call that got a 5xx can
      # still have landed while GitHub keeps the pull request open for minutes;
      # merging it again adds an empty commit, or is refused and stalls the
      # batch (see `lane_landed_commit`). One read per merge. An unreadable
      # list is not a reason to hold — the merge call below is still guarded
      # by `sha=`, as it was before this read existed.
      local landed
      if landed="$(LANE_SNAP='' gh api "repos/$R/commits?sha=$LANE_BASE&per_page=30" \
        --jq '.[] | .sha + " " + (.commit.message | split("\n")[0])' 2>/dev/null \
        | lane_landed_commit "$action_num")"; then
        echo "::warning::lane: #$action_num NOT merged — it is already on $LANE_BASE as ${landed:0:12}, and GitHub still shows the pull request open (an earlier merge call that reported an error landed anyway). Skipped for this pass; GitHub closes it on its own."
        return 2
      fi
      # AND NOT IF IT TAKES A NUMBER ALREADY TAKEN (`numbered-paths`). Off, and
      # no read made, unless the caller configured it. A hold is return 2:
      # skipped for this pass, not counted, the batch goes on.
      LANE_NUMBERED_PENDING=''
      if [ -n "${NUMBERED_PATHS:-}" ]; then
        local numbered_rc=0
        lane_numbered_guard "$action_num" "$action_sha" || numbered_rc=$?
        [ "$numbered_rc" -eq 0 ] || return 2
      fi
      local merge_err
      if merge_err="$(gh api -X PUT "repos/$R/pulls/$action_num/merge" \
        -f merge_method=squash -f sha="$action_sha" --silent 2>&1)"; then
        echo "::notice::merged #$action_num ($action_verdict)"
        # Landed on a shared green answer (`merges-per-verdict`): one fixed
        # phrase, so the merges made under the allowance can be counted.
        if [ -n "${LANE_VERDICT_SHARE:-}" ]; then
          echo "lane: merge:verdict-share $LANE_VERDICT_SHARE — #$action_num"
          LANE_VERDICT_SHARE=''
        fi
        # What it claimed is on the base now, and the listing this pass read
        # predates it: the next candidate in the batch must see it taken.
        if [ -n "$LANE_NUMBERED_PENDING" ]; then
          printf '%s\n' "$LANE_NUMBERED_PENDING" >>"$LANE_TMP/numbered-claimed-${LANE_PASS_BASE:-$LANE_BASE}"
        fi
        # Closes the base-health staleness window for the rest of the run. From
        # here the tip is partly the lane's own work, and an answer that predates
        # it cannot speak for it — see `BASE_HEALTH_MAX_STALENESS`. Set on the
        # merge itself rather than on the action count, because an `update` or a
        # `drop` comment moves no base and must not cost the window.
        LANE_MERGED_THIS_RUN=1
        # A batch member landed: the next member may merge only onto the tip
        # THIS merge made, directly on the one it was cleared on. Anything
        # else (a push in between, an unreadable tip) ends the batch.
        # `:-` first: this arm is also lifted into harnesses that never set it.
        if [ -n "${LANE_MRC_BATCH_PENDING:-}" ] && [ "$LANE_MRC_BATCH_PENDING" = "$action_num:$action_sha" ]; then
          lane_merged_result_batch_advance
        fi
        # Did a green merged-result check vouch for the tip this merge made?
        # `:-0` first: this arm is also lifted into harnesses that never set it.
        if [ "${MERGED_RESULT_VOUCH_MAX:-0}" -gt 0 ]; then
          lane_merged_result_vouch_after_merge "$action_num" "$action_sha"
        fi
      else
        # Captured rather than `return $?`: errexit is only suppressed here
        # because every caller happens to be a condition, and a future one
        # that is not would exit the run instead of reporting the refusal.
        local rc=0
        lane_report_refusal merge "$action_num" "$merge_err" "$action_sha" || rc=$?
        return "$rc"
      fi
      ;;
    update)
      # Same guard, same reason. This push is what starts the re-run whose
      # completion brings the lane back — and it starts one only because the
      # token is the App's.
      local update_err
      if update_err="$(gh api -X PUT "repos/$R/pulls/$action_num/update-branch" \
        -f expected_head_sha="$action_sha" --silent 2>&1)"; then
        echo "::notice::updated #$action_num onto $LANE_BASE ($action_verdict) — its own CI now re-runs in place"
      else
        # Captured rather than `return $?`: errexit is only suppressed here
        # because every caller happens to be a condition, and a future one
        # that is not would exit the run instead of reporting the refusal.
        local rc=0
        lane_report_refusal update "$action_num" "$update_err" "$action_sha" || rc=$?
        return "$rc"
      fi
      ;;
    drop)
      gh api "repos/$R/issues/$action_num/comments" -f body="$(printf '%s\n\n%s\n\n%s\n' \
        "The merge lane released this pull request: \`$action_verdict\`." \
        "Its required checks did not all reach a conclusion within the lane's budget, so it was let go rather than left holding the lane. Nothing is wrong with the diff as far as the lane knows — push, or re-run the checks, and it will be picked up again automatically." \
        "$(released_marker "$action_sha")")" --silent
      echo "::notice::released #$action_num ($action_verdict)"
      ;;
  esac
  return 0
}

# ---------------------------------------------------------------------------
# render_queue — the snapshot, as markdown, on stdout.
#
# Rows are ranked exactly as the lane ranks them, so the pull request at the top
# is the one the next action would touch. Everything below it is ordered by the
# same key, which means the table reads as an ORDER rather than as a list of
# facts in whatever order the API returned them.
# ---------------------------------------------------------------------------
# SC2016: the single-quoted strings below are printf FORMATS and the backticks
# in them are markdown code spans, not command substitution. Double-quoting them
# to satisfy the linter is the change that would actually break this — the shell
# would then try to run `%s` as a command.
# shellcheck disable=SC2016
render_queue() {
  printf '## Merge lane — `%s`\n\n' "$LANE_BASE"
  if [ "$DRY_RUN" = "true" ]; then
    printf '> **Dry run.** Every verdict below was computed for real; none was acted on.\n\n'
  fi

  # Before the table, because it explains why the table is not moving. A halted
  # pass renders no rows at all — it returns before the walk — so without this
  # the snapshot would read exactly like a quiet base with nothing open.
  if [ -n "$LANE_SKIP_REASON" ]; then
    printf '> **Skipped, not idle.** %s. Nothing was read, so the table below says nothing about any pull request. The lane resumes by itself once the quota resets.\n\n' "$LANE_SKIP_REASON"
  fi

  if [ -n "$LANE_HALT_REASON" ]; then
    printf '> **Halted.** %s\n>\n' "$LANE_HALT_REASON"
    printf '> Nothing merges while the base is red: the next merge would bury the commit that broke it. The one exception is the fix itself — one pull request per pass that is green on every required check, contains the red tip, and passes the checks failing there (verdict `merge`, reason `base-fix`). The lane resumes by itself once those checks pass.\n\n'
  fi

  if [ "${#QUEUE_ROWS[@]}" -eq 0 ]; then
    # "Nothing open" and "the lane stopped before it looked" are different
    # facts, and rendering them identically is the same defect the sort key's
    # `8` tier exists to prevent. A red base that names its failing checks DID
    # read the list, looking for its fix (#1443).
    if [ -n "$LANE_SKIP_REASON" ] || { [ -n "$LANE_HALT_REASON" ] && [ -z "$LANE_BASE_RED" ]; }; then
      printf '_The open list was not read on this pass._\n\n'
    else
      printf '_No open pull requests on `%s`._\n\n' "$LANE_BASE"
    fi
  else
    printf '| pull request | verdict | waiting on | priority | behind | required |\n'
    printf '|---|---|---|---|---|---|\n'
    local k n t v p b c reason
    # Sorted on the hidden first column, which is the lane's own rank key.
    while IFS=$'\t' read -r k n t v p b c; do
      : "$k"
      # A title is free text and a `|` in it would end the cell early, taking
      # every column after it with it.
      t="${t//|/\\|}"
      # The walk ranked it `merge`; the numbered-file hold kept it back.
      v="${LANE_NUMBERED_HELD[$n]:-$v}"
      # Or the merged-result check did (#1820).
      v="${LANE_MRC_HELD[$n]:-$v}"
      reason="${v#*:}"
      [ "$reason" = "$v" ] && reason='—'
      printf '| [#%s](https://github.com/%s/pull/%s) %s | `%s` | %s | %s | %s | %s |\n' \
        "$n" "$R" "$n" "$t" "${v%%:*}" "$reason" "$p" "$b" "$c"
    done < <(printf '%s\n' "${QUEUE_ROWS[@]}" | sort)
    printf '\n'
  fi

  printf 'Requires all of:'
  local c2
  for c2 in "${REQUIRED[@]}"; do printf ' `%s`' "$c2"; done
  printf '\n\n'

  printf 'Read %s' "$(date -u +'%Y-%m-%d %H:%M:%SZ')"
  if [ -n "${GITHUB_RUN_ID:-}" ]; then
    printf ' by [this run](https://github.com/%s/actions/runs/%s)' "$R" "$GITHUB_RUN_ID"
  fi
  printf '. The lane re-reads everything on every pass; nothing here is stored.\n'
}

# The Actions run page. Free, native, no API call, and it is where someone
# already is when they go looking at why the lane did what it did.
publish_step_summary() {
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
  render_queue >>"$GITHUB_STEP_SUMMARY"
}

# ...and one bookmarkable place that is always current, for someone who is not
# in the Actions tab. The body is REWRITTEN rather than commented on: an edit
# notifies nobody, where a comment every fifteen minutes would make the issue
# unusable within a day.
#
# NEEDS `Issues: write` ON THE MERGE APP, WHICH IS NOT `Pull requests: write`.
# GitHub treats them as separate permissions even though a pull request is an
# issue, and the lane's existing release comment goes through the pull-request
# permission. Without the grant this call 404s, which is why it warns and
# returns rather than failing the run: a queue view that cannot be published is
# not a reason to stop merging.
publish_status_issue() {
  # Unset is the ordinary case and means "summary only". Anything that is not a
  # positive number is an operator typo, and it gets said out loud rather than
  # turning into a PATCH against a nonsense path.
  [ -n "$STATUS_ISSUE" ] || return 0
  # A skipped run leaves the issue alone: rewriting it would replace the last
  # real snapshot with an empty one, for two calls of a quota already short.
  [ -z "$LANE_SKIP_REASON" ] || return 0
  if [[ ! "$STATUS_ISSUE" =~ ^[1-9][0-9]*$ ]]; then
    echo "::warning::status-issue is '$STATUS_ISSUE', which is not an issue number — the queue was written to the job summary only"
    return 0
  fi
  # ISSUES AND PULL REQUESTS SHARE THE NUMBER SPACE, AND THIS ENDPOINT.
  #
  # `repos/<r>/issues/<n>` happily addresses a pull request, so a mistyped
  # variable does not 404 — it OVERWRITES SOMEONE'S PULL REQUEST DESCRIPTION,
  # every fifteen minutes, with a table. The lane holds `Contents: write` and
  # merges code; the one thing it must not do is destroy the text explaining
  # what is being merged. One GET, once per run, to make that impossible.
  local kind
  # `gh api` writes the error BODY to stdout on a non-2xx, so a fallback after
  # `||` is appended to that body instead of replacing it — which is how a
  # rate-limited run reported the issue as reading as '{'.
  if ! kind="$(gh api "repos/$R/issues/$STATUS_ISSUE" --jq 'if .pull_request then "pull-request" else "issue" end' 2>/dev/null)"; then
    kind='unreadable'
  fi
  if [ "$kind" != "issue" ]; then
    echo "::warning::not publishing the queue to #$STATUS_ISSUE — it reads as '$kind', and this lane only ever rewrites the body of a plain issue. The queue is in the job summary."
    return 0
  fi

  local body
  body="$(render_queue)"
  if gh api -X PATCH "repos/$R/issues/$STATUS_ISSUE" -f body="$body" --silent 2>/dev/null; then
    echo "lane: queue published to issue #$STATUS_ISSUE"
  else
    echo "::warning::could not update the queue issue #$STATUS_ISSUE — the merge App needs 'Issues: write', and a permission added to an installed App stays pending until the installation owner accepts it. Merging is unaffected."
  fi
}

acted=0
# How many actions the pass that just ran took. Normally one; more when the base
# lets a pass drain several without having to re-read the world between them.
PASS_ACTED=0
# Set by `one_pass` when the lane could not read the world it is meant to judge.
LANE_FATAL=0
# How many short clocks this run has waited out. See `lane_clock_wait`.
clock_waits=0
while [ "$acted" -lt "$MAX_ACTIONS" ]; do
  # `MAX_ACTIONS` bounds how much the lane DOES; this bounds how long it takes
  # to do it. Each pass re-walks the whole list, so four actions can cost four
  # full walks — and a run killed between its last merge and
  # `publish_step_summary` merges code and then reports nothing about it.
  if lane_pass_expired "$LANE_STARTED" "$PASS_BUDGET" "$(date -u +%s)"; then
    echo "::warning::lane: stopping after $acted action(s) — the ${PASS_BUDGET}s pass budget is spent. Whatever is still actionable is picked up by the next trigger or by the cron backstop; nothing is lost."
    break
  fi
  # Asked before EVERY pass, not once: a run that merges re-reads the world, and
  # a quota that was fine for the first pass can be gone by the third.
  if ! lane_quota_allows "pass start"; then
    echo "::warning::lane: SKIPPED, not idle — $LANE_SKIP_REASON. Nothing was read this pass, so there is no verdict for any pull request; the lane resumes on the next trigger or the cron backstop once the quota resets. If this repeats every hour, a repository is overspending — compare the 'api-calls' figures in each lane's log (docs/merge-lane.md, \"The App quota is shared\")."
    break
  fi
  pass_began="$(date -u +%s)"
  if one_pass; then
    acted=$((acted + PASS_ACTED))
    # A BASE FIX ENDS THE RUN (#1443). The tip it created is seconds old, and a
    # pass on it would read the base-health check as not-yet-reported — which
    # on a base whose health list is only just arming reads `inert`, and the lane
    # would carry on merging onto a tip nothing has vouched for. The post-merge
    # run on the base answers that, and its completion triggers the next run.
    if [ -n "$LANE_BASE_FIX_MERGED" ]; then
      echo "lane: merged the base fix — ending this run; the base's own health run decides what merges next"
      break
    fi
    # The world changed: a merge just moved the base, so everything else is now
    # one commit behind and has to be re-read rather than judged on the facts
    # gathered before it.
    now="$(date -u +%s)"
  else
    # NOTHING TO ACT ON, BUT PERHAPS ONLY FOR A FEW MORE SECONDS (#1402).
    #
    # A pass held by a short clock (the review grace, or the tail of the
    # base-health grace) ends here with nothing actionable. No event fires when
    # that clock clears, so ending the run leaves the pull request for the daily
    # backstop. When the clock is short and the pass budget holds the wait AND
    # one more full walk, sleep it out and read the world again. The walk is
    # budgeted by `lane_walk_estimate`, never by this pass alone: a pass the
    # base-health gate halted walked nothing. The next pass reads everything
    # live, so a review that landed during the sleep counts.
    #
    # Never on a blind pass (`LANE_FATAL`), which has nothing to re-read, and
    # never in a dry run, which acts on nothing and would sleep to report a
    # verdict it would not take.
    pass_ended="$(date -u +%s)"
    clock_verdict="nowait:not-applicable"
    if [ "$LANE_FATAL" -eq 0 ] && [ "$DRY_RUN" != "true" ]; then
      clock_verdict="$(lane_clock_wait "$LANE_CLOCK_CLEARS_AT" "$pass_ended" "$LANE_STARTED" "$PASS_BUDGET" \
        "$(lane_walk_estimate "$((pass_ended - pass_began))" "$LANE_LAST_WALK_SECONDS" "$CLOCK_WALK_FLOOR")" \
        "$CLOCK_WAIT_CAP" "$clock_waits" "$CLOCK_WAIT_MAX")"
    fi
    case "$clock_verdict" in
      wait:clock*)
        clock_sleep="${clock_verdict##*seconds=}"
        clock_waits=$((clock_waits + 1))
        echo "lane: nothing actionable yet, and a hold clears in ${clock_sleep}s with no event behind it — waiting it out and reading again (wait $clock_waits of $CLOCK_WAIT_MAX)"
        sleep "$clock_sleep"
        # The clocks are measured against `now`. Without this the read after the
        # wait would compute the same ages and find the same hold.
        now="$(date -u +%s)"
        continue
        ;;
      nowait:no-clock | nowait:not-applicable) ;;
      *)
        echo "lane: a clock hold is not waited out in this run — ${clock_verdict}. A review, a base-health completion or the daily backstop wakes the lane next."
        ;;
    esac
    break
  fi
done

# After the loop, so the snapshot describes the world the lane is LEAVING
# rather than the one it found — a pull request it just merged is gone from it,
# and the one that was behind that merge no longer is.
skip_reason_of_run="$LANE_SKIP_REASON"
lane_quota_allows "run end" || true
LANE_SKIP_REASON="$skip_reason_of_run"
publish_step_summary
publish_status_issue

echo "lane: done, $acted action(s), $(lane_calls) API call(s) spent by this run (a paginated read counts once)"

# After the summary and the queue issue, so an operator looking at a red lane
# still gets whatever the run managed to see.
if [ "$LANE_FATAL" -ne 0 ]; then
  echo "lane: failing the run — it could not read $LANE_BASE, so '0 actions' means nothing" >&2
  exit 1
fi
