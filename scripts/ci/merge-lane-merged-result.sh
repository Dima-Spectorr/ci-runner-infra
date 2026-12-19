#!/usr/bin/env bash
# merge-lane-merged-result — the optional merged-result check (#1820).
#
# THE GAP IT CLOSES. On a base that does not require branches to be up to date,
# the lane merges a pull request whose green was proven against an OLDER base.
# Two pull requests that each pass alone can then break the base together: one
# adds an interface member, the other adds a stub of that interface; one renames
# a symbol, the other imports the old name. IntegrateIT, 2026-12-10: three red
# `main`s in one day, each halting every merge until a fix landed.
#
# WHAT IT DOES. Immediately before the merge call, for a candidate whose base
# moved since its CI ran, the lane builds the merged result locally (the live
# tip, with the head merged in) and runs ONE caller-declared command on it, in a
# container. Green: merge as today. Red, or out of time: `update:behind` — the
# branch is updated and its own CI re-runs, exactly what a strict base does.
#
# WHY A CONTAINER, AND NEVER THE LANE'S OWN PROCESS. The lane job holds the
# merge App's token, which can write the default branch. The command runs code
# from the pull request (its package scripts, its compiler plugins), and a
# process of the same uid can read the lane's environment through /proc. Inside
# a container it sees one directory — the merged tree — and nothing else: no
# token, no docker socket, no host process, and the lane's own repository only
# read-only. That is no more than the pull request's own CI already gets,
# which is the bar. `merge-lane-merged-result.selftest.sh` asserts the
# `docker run` line forwards nothing but the MERGED_RESULT_* facts.
#
# Everything that DECIDES is a pure function below, exercised by
# `merge-lane-merged-result.selftest.sh`; what touches git and docker is kept
# small and is exercised by the same file against a real local repository.

# The run's hard ceiling, in seconds from LANE_STARTED. The lane job's
# `timeout-minutes` is 15; a check must never be what kills it, because a killed
# job reports `cancelled` and publishes nothing. 780 leaves two minutes to
# publish the snapshot. LANE_STARTED is set after the job's setup steps
# (checkout, gh, token: up to a minute), so the ceiling is 720, not 780. On top
# of the check's own timeout the fetch gets a bounded allowance (enforced by
# `timeout`, not assumed) and `timeout --kill-after` its grace.
MERGED_RESULT_CEILING="${MERGED_RESULT_CEILING:-720}"
MERGED_RESULT_FETCH_ALLOWANCE=120
MERGED_RESULT_KILL_GRACE=15
MERGED_RESULT_TIMEOUT_MAX=600

# ---------------------------------------------------------------------------
# lane_merged_result_timeout <input> — the timeout the run uses, in seconds.
# Empty or malformed is the default (300); anything above the cap is the cap,
# because a larger one could never start inside the job's ceiling anyway.
# ---------------------------------------------------------------------------
lane_merged_result_timeout() {
  local t="${1:-}"
  [[ "$t" =~ ^[0-9]+$ ]] && [ "$t" -gt 0 ] || t=300
  [ "$t" -le "$MERGED_RESULT_TIMEOUT_MAX" ] || t="$MERGED_RESULT_TIMEOUT_MAX"
  echo "$t"
}

# ---------------------------------------------------------------------------
# lane_merged_result_plan — should this candidate be checked before its merge?
#
#   lane_merged_result_plan <command> <strict> <tip_epoch> <green_epoch> \
#                           <spent> <timeout>
#
# Prints one of:
#   off              no command declared — the lane behaves exactly as before
#   skip:strict      the base requires up-to-date branches, so a behind
#                    candidate was already `update:behind`; nothing to add
#   covered          the tip is older than the candidate's CI, so that CI's
#                    merge ref already contained it
#   check            run it
#   hold:no-time     not enough of the run is left to finish the check inside
#                    the job's ceiling; skipped this pass, never merged unchecked
#
# `green_epoch` is when the candidate's CI took its merge ref (the earliest
# pull_request run on its head). Unknown — empty or not a number — is `check`:
# an unknown anchor must never read as "covered".
# ---------------------------------------------------------------------------
lane_merged_result_plan() {
  local cmd="${1:-}" strict="${2:-}" tip="${3:-}" green="${4:-}" spent="${5:-0}" timeout="${6:-300}"
  if [ -z "${cmd//[[:space:]]/}" ]; then
    echo off
    return 0
  fi
  if [ "$strict" != "0" ]; then
    echo skip:strict
    return 0
  fi
  if [[ "$tip" =~ ^[0-9]+$ ]] && [[ "$green" =~ ^[0-9]+$ ]] && [ "$tip" -lt "$green" ]; then
    echo covered
    return 0
  fi
  if ! lane_merged_result_fits "$spent" "$timeout"; then
    echo hold:no-time
    return 0
  fi
  echo check
}

# lane_merged_result_fits <spent> <timeout> — 0 when one more check (its
# timeout, the bounded fetch and the kill grace) still ends inside the run's
# ceiling. The same rule for a single candidate and for every check of a batch.
lane_merged_result_fits() {
  local spent="${1:-0}" timeout="${2:-300}"
  [[ "$spent" =~ ^[0-9]+$ ]] || spent=0
  [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=300
  [ $((spent + timeout + MERGED_RESULT_FETCH_ALLOWANCE + MERGED_RESULT_KILL_GRACE)) -le "$MERGED_RESULT_CEILING" ]
}

# ---------------------------------------------------------------------------
# lane_merged_result_verdict <rc> <mode> — what the check's exit code means.
#
#   rc 0          green                       -> merge
#   rc 124 / 137  out of time (timeout, KILL)  -> update:behind(merged-result-timeout)
#   rc 200        the merged result could not be built: the head no longer
#                 applies to the tip            -> hold:merged-result-conflict
#   rc 201        the facts could not be read (fetch, docker missing, head
#                 moved)                       -> hold:merged-result-unread
#   anything else red                         -> update:behind(merged-result-red)
#
# `mode` `report` never changes the outcome: every result reads `merge`, and the
# caller logs what enforce WOULD have done. That is how a repository measures
# the cost and the catch rate before trusting it.
#
# A conflict is a hold, not an update: GitHub's own update would refuse the
# same conflict, and its mergeability flag will say so on the next pass.
# An unread fact is a hold, never a merge — the caller asked for the check, and
# merging blind would be the one outcome it opted out of.
# ---------------------------------------------------------------------------
lane_merged_result_verdict() {
  local rc="${1:-1}" mode="${2:-enforce}" v
  case "$rc" in
    0) v=merge ;;
    124 | 137) v='update:behind(merged-result-timeout)' ;;
    200) v='hold:merged-result-conflict' ;;
    201) v='hold:merged-result-unread' ;;
    *) v='update:behind(merged-result-red)' ;;
  esac
  if [ "$mode" = "report" ]; then
    echo merge
    return 0
  fi
  echo "$v"
}

# lane_merged_result_mode <input> — `enforce` unless exactly `report`.
lane_merged_result_mode() {
  if [ "${1:-}" = "report" ]; then echo report; else echo enforce; fi
}

# ---------------------------------------------------------------------------
# THE VOUCH (`merged-result-vouch-max`). A candidate merged after a GREEN check
# in `enforce` mode has been checked on the exact tree its merge creates. When
# GitHub's merge produced that same tree, the new tip needs no post-merge
# base-health answer before the NEXT candidate merges onto it: that candidate is
# checked the same way, on its own exact merged tree, before it lands. Base
# health keeps running behind as the backstop, and a tip that answers red still
# halts the lane. Nothing is persisted: the vouch lives for the run.
#
# Not option 4 of docs/merge-lane.md ("merge a batch, then health-check once"):
# every merge in a vouched chain is individually checked before it lands, so a
# break implicates the one candidate whose check missed it, never a batch.
# ---------------------------------------------------------------------------

# lane_merged_result_vouch_max <input> — how many vouched merges may chain
# before the lane must again wait for a real base-health answer. Empty or
# malformed is 0 (off: the lane behaves exactly as before); capped at 50.
lane_merged_result_vouch_max() {
  local n="${1:-}"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  n=$((10#$n))
  [ "$n" -le 50 ] || n=50
  echo "$n"
}

# lane_merged_result_vouch — does this merge vouch for the tip it created?
#
#   lane_merged_result_vouch <max> <mode> <rc> <ran-tip> <ran-tip-depth> \
#                            <ran-tree> <new-tip> <new-tree>
#
# <rc> is the check's code for THIS candidate ('' when it did not run; `b`
# for a batch member merged ahead of the batch's last, whose own intermediate
# tip no check ran on — only the batch's end tree was checked, so only the
# last member's merge can vouch);
# <ran-tip-depth> is how the tip it ran on was vouched for in this run: 0 a
# green base-health answer, k>0 the k-th vouched merge of a chain, '' neither.
# Prints `vouch:<k>` (the new tip's depth) or `no:<reason>`. Every arm is
# conservative: anything unknown is `no`, and `no` is today's wait.
lane_merged_result_vouch() {
  local max="${1:-0}" mode="${2:-}" rc="${3:-}" tip="${4:-}" depth="${5:-}" tree="${6:-}" new="${7:-}" new_tree="${8:-}"
  [[ "$max" =~ ^[0-9]+$ ]] && [ "$max" -gt 0 ] || { echo off; return 0; }
  [ "$mode" = enforce ] || { echo no:report-mode; return 0; }
  case "$rc" in
    '' | 3) echo no:not-checked; return 0 ;;
    b) echo no:batch-member-not-last; return 0 ;;
    0) ;;
    *) echo no:check-not-green; return 0 ;;
  esac
  [[ "$depth" =~ ^[0-9]+$ ]] || { echo no:ran-on-an-unvouched-tip; return 0; }
  [ "$((depth + 1))" -le "$max" ] || { echo no:chain-full; return 0; }
  if [ -z "$tip" ] || [ "$tip" = - ] || [ -z "$tree" ] || [ "$tree" = - ] || [ -z "$new" ] || [ -z "$new_tree" ]; then
    echo no:tip-unread
    return 0
  fi
  [ "$new" != "$tip" ] || { echo no:tip-unmoved; return 0; }
  [ "$new_tree" = "$tree" ] || { echo no:tree-mismatch; return 0; }
  echo "vouch:$((depth + 1))"
}

# lane_merged_result_passthrough <names> — which of the named environment
# variables the check's container may be handed (`merged-result-env-passthrough`).
#
# The bar is the doc's: the check gets no more access than the pull request's
# own CI. A pool slot hands every job a read-only build-cache endpoint
# (TURBO_API, TURBO_TOKEN, TURBO_TEAM) that PR CI already uses, and that is the
# kind of name this is for. NEVER a credential the lane holds: refused by name
# (the lane's tokens, and every GITHUB_/ACTIONS_/RUNNER_ name, which carry the
# job's token, its cache and OIDC credentials and its runner's paths), by
# prefix the lane owns (MERGED_RESULT_ — the facts are not overridable, LANE_,
# GH_, INPUT_), by being one of CI/HOME/PATH, and by VALUE: a name whose value
# equals any token the lane holds is that token under another name.
#
# Prints accepted names, one a line; one stderr line per refusal. Separators:
# whitespace or commas. Exported values only reach `docker run` as `-e NAME`,
# never as `-e NAME=value`, so no value is ever in argv.
lane_merged_result_passthrough() {
  local list="${1:-}" name held val seen=' ' names=()
  # Split by `read -a`, never an unquoted expansion: a `*` in the input must
  # not glob into the lane's file names.
  read -ra names <<<"$(printf '%s' "$list" | tr ',\n\t\r' '    ')"
  for name in ${names[@]+"${names[@]}"}; do
    if ! [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      echo "lane: merged-result-env-passthrough: refusing '$name' — not an environment variable name" >&2
      continue
    fi
    case "$name" in
      GH_TOKEN | GITHUB_TOKEN | MERGED_RESULT_READ_TOKEN | LANE_RERUN_TOKEN | GH_DOWNLOAD_TOKEN | CI | HOME | PATH | \
        GITHUB_* | ACTIONS_* | RUNNER_* | MERGED_RESULT_* | LANE_* | GH_* | INPUT_*)
        echo "lane: merged-result-env-passthrough: refusing '$name' — the lane's own, never the check's" >&2
        continue
        ;;
    esac
    val="${!name:-}"
    if [ -n "$val" ]; then
      for held in GH_TOKEN GITHUB_TOKEN MERGED_RESULT_READ_TOKEN LANE_RERUN_TOKEN GH_DOWNLOAD_TOKEN; do
        if [ -n "${!held:-}" ] && [ "$val" = "${!held}" ]; then
          echo "lane: merged-result-env-passthrough: refusing '$name' — its value is $held, a token the lane holds" >&2
          continue 2
        fi
      done
    fi
    case "$seen" in *" $name "*) continue ;; esac
    seen="$seen$name "
    echo "$name"
  done
}

# ---------------------------------------------------------------------------
# BATCHED CHECKING (`merged-result-batch-max`, #1820).
#
# THE CEILING IT LIFTS. One check per candidate: when the check costs ~400s, one
# check uses the whole run (720s ceiling), and after the merge every other
# candidate's base has moved, so each is `hold:merged-result-no-time`.
# IntegrateIT, 2026-12-19, the first ~2h enforced: 15 merges in 1h48m against 49
# in the 1h52m before.
#
# WHAT IT DOES. The pass's top N ready candidates are merged, in rank order,
# onto the live tip in one throwaway tree, and the check runs ONCE on it. Green:
# all N merge, in that order, through the same merge path as ever. Red: the
# shortest red PREFIX is found by bisection — prefix k is members 1..k stacked
# on the tip, so every set that merges is one whose exact stacked tree was
# checked green, and the member that turns a green prefix red is the one that
# breaks it: it gets `update:behind(merged-result-red)`, the members before it
# merge, the members after it go back to the queue. A member that does not
# apply on top of the stack is skipped from the batch, never failed.
#
# Every check of a batch obeys the same fit rule as a single check; a
# bisection that does not fit is saved (`lane_merged_result_batch_resume`) and
# the next run resumes it, if the tip and every member's head are unchanged.
# Nothing is merged on a check that did not run on its exact tree.
# ---------------------------------------------------------------------------
MERGED_RESULT_BATCH_DEFAULT=1
MERGED_RESULT_BATCH_CAP=16

# lane_merged_result_batch_max <input> — how many candidates one check covers.
# Empty or malformed is the default (1: opt-in, #1820 review); 0 reads as 1 (one check per candidate,
# exactly the behaviour before batching); capped at 16.
lane_merged_result_batch_max() {
  local n="${1:-}"
  [[ "$n" =~ ^[0-9]+$ ]] || n="$MERGED_RESULT_BATCH_DEFAULT"
  n=$((10#$n))
  [ "$n" -ge 1 ] || n=1
  [ "$n" -le "$MERGED_RESULT_BATCH_CAP" ] || n="$MERGED_RESULT_BATCH_CAP"
  echo "$n"
}

# lane_merged_result_batch_step <n> <lo> <hi> — the bisection's next move.
#
# <n> members are stacked; <lo> is the longest prefix known green (0: the tip
# alone, which base health already answers for); <hi> the shortest prefix known
# red (0: none known yet). Prints one of:
#   check:<k>    check prefix k (the whole stack first, then the midpoint)
#   merge:<n>    the whole stack is green: every member merges
#   culprit:<k>  prefix k-1 is green and prefix k red: member k breaks it
lane_merged_result_batch_step() {
  local n="${1:-0}" lo="${2:-0}" hi="${3:-0}"
  if [ "$hi" -eq 0 ]; then
    if [ "$lo" -ge "$n" ]; then echo "merge:$n"; else echo "check:$n"; fi
    return 0
  fi
  if [ $((hi - lo)) -le 1 ]; then
    echo "culprit:$hi"
    return 0
  fi
  echo "check:$(((lo + hi) / 2))"
}

# lane_merged_result_batch_apply <lo> <hi> <k> <verdict> — the bisection after
# prefix k answered <verdict> (`lane_merged_result_verdict` under enforce).
# Prints `<lo> <hi>`, or `stop` for an answer that implicates nobody (unread,
# conflict): then nothing in the batch is cleared by it.
#
# Out of time narrows like red does. A whole batch that times out says nothing
# about which member is slow, but a smaller prefix may fit; and a single member
# that still times out gets `update:behind(merged-result-timeout)`, the same as
# it would have alone. Treating it as `stop` would re-run the same batch, and
# time out the same way, on every run.
lane_merged_result_batch_apply() {
  local lo="$1" hi="$2" k="$3" v="$4"
  case "$v" in
    # Green at or past the known red prefix: that red was a stale hint.
    merge) if [ "$hi" -gt 0 ] && [ "$k" -ge "$hi" ]; then echo "$k 0"; else echo "$k $hi"; fi ;;
    update:behind*) echo "$lo $k" ;;
    *) echo stop ;;
  esac
}

# The saved bisection (MERGED_RESULT_STATE_FILE), one line:
#   v1 <tip> <lo> <hi> <hi-verdict> <num:sha>,<num:sha>,...
#
# lane_merged_result_batch_resume <line> <eligible> — may this run resume it?
# <eligible> is the pass's merge candidates, `num:sha` comma-separated in rank
# order. Resumable only when every saved member is still a candidate at the
# same head, in the same relative order (the lane merges in rank order, and a
# batch merges in stack order). The tip is compared after the fetch, by the
# caller. Prints `<tip> <lo> <hi> <hi-verdict> <members>` or `none:<reason>`.
# A resumed state only chooses WHAT to check next. It is restored from the
# Actions cache, which anyone who can write that cache can shape, so it is a
# hint and never a proof: its green prefix is dropped by the caller, and its red
# prefix is checked again in THIS run before any member is named the culprit.
# Nothing merges, and nobody is updated, on an answer an earlier run got.
lane_merged_result_batch_resume() {
  local line="${1:-}" eligible="${2:-}" v='' tip='' lo='' hi='' hv='' members='' m rest
  read -r v tip lo hi hv members <<<"$line"
  if [ "$v" != v1 ] || ! [[ "$tip" =~ ^[0-9a-f]{40}$ ]] || ! [[ "$lo" =~ ^[0-9]+$ ]] || ! [[ "$hi" =~ ^[0-9]+$ ]] \
    || [ -z "$members" ] || [ "$hi" -le "$lo" ]; then
    echo none:unreadable
    return 0
  fi
  rest=",$eligible,"
  for m in ${members//,/ }; do
    case "$rest" in
      *",$m,"*) rest=",${rest#*",$m,"}" ;;
      *)
        if [[ ",$eligible," == *",$m,"* ]]; then echo none:order-changed; else echo none:member-gone-or-moved; fi
        return 0
        ;;
    esac
  done
  echo "$tip $lo $hi $hv $members"
}

# lane_merged_result_share_room <armed> <tip-verdict> <verdict-share> <N> — how
# many merges in a row base health lets this pass make, read at the top of the
# pass, before the first merge clears `LANE_VERDICT_SHARE`. Unarmed: no limit
# (prints 99). A tip that answered green: N (`merges-per-verdict`). A tip riding
# a green answer below it (`<h>/<N> on <sha>`): the N-h+1 merges that answer
# still carries. Anything else (vouched by a window, a chain, the grace clock,
# or unreadable): 1, because nothing promises the tip after one merge.
lane_merged_result_share_room() {
  local armed="${1:-}" verdict="${2:-}" share="${3:-}" n="${4:-1}" used
  [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] || n=1
  if [ -z "$armed" ]; then echo 99; return 0; fi
  if [ "$verdict" = healthy ] && [ -z "$share" ]; then echo "$n"; return 0; fi
  used="${share%%/*}"
  if [ -n "$share" ] && [[ "$used" =~ ^[0-9]+$ ]] && [ "$used" -ge 1 ] && [ "$used" -le "$n" ]; then
    echo $((n - used + 1))
    return 0
  fi
  echo 1
}

# How long one more merge of a batch takes, for the pass-deadline promise
# below: the guard's tip read, the fresh pull-request read, the landed read, the
# merge call, the post-merge reads and the next member's base-health read.
# Measured at well under this; it is a bound, not an average.
MERGED_RESULT_BATCH_MERGE_SECS=30

# lane_merged_result_batch_segment <p> <ends> <room-left> <secs-left> — may
# member <p> (1-based, in merge order) of the cleared prefix start merging?
#
# <ends> are the prefix lengths whose OWN stacked tree a check in this run
# answered green, space-separated. Only after the member that ends one of them
# is the base on a tree that was checked. A member that is not such an end may
# start only if this pass can still merge every member up to the next end:
# <room-left> merges (the pass's action allowance and the base-health share,
# whichever is smaller, less what the pass already did) and <secs-left> before
# the pass deadline, one MERGED_RESULT_BATCH_MERGE_SECS per merge after it.
#
# Asked once per segment, at its first member; the members after it are
# already promised. Prints `go:<end>` or `stop:<reason>`.
lane_merged_result_batch_segment() {
  local p="${1:-0}" ends="${2:-}" room="${3:-0}" secs="${4:-0}" e end='' rest
  for e in $ends; do
    if [ "$e" -ge "$p" ] && { [ -z "$end" ] || [ "$e" -lt "$end" ]; }; then end="$e"; fi
  done
  if [ -z "$end" ]; then echo stop:no-checked-end; return 0; fi
  if [ "$end" -eq "$p" ]; then echo "go:$end"; return 0; fi
  rest=$((end - p))
  if [ "$room" -lt $((rest + 1)) ]; then echo "stop:room-$room-for-$((rest + 1))"; return 0; fi
  if [ "$secs" -le $((rest * MERGED_RESULT_BATCH_MERGE_SECS)) ]; then echo "stop:time-${secs}s-for-$rest-more"; return 0; fi
  echo "go:$end"
}

# ---------------------------------------------------------------------------
# THE MECHANICS — git and docker. Exercised against a real local repository by
# the selftest, with `mrc_exec` replaced so no container is needed there.
#
# THE BOUNDARY, ON DISK. <work> holds three things, and only one is the
# container's:
#   <work>/repo      the lane's own repository: fetches, the merge. NEVER
#                    mounted writable — a hook or a config line planted there
#                    would run in the lane's next git call. The container sees
#                    only its object store, read-only, so the tree below can
#                    borrow history without a copy.
#   <work>/run.XXXX  the container's (fresh for every check): a throwaway repository whose objects come
#                    from the store above through `alternates`, checked out at
#                    the merged commit. Mounted read-write; nothing on the host
#                    reads from it again, it is only removed.
#   <work>/out       the command's output, written by the HOST from the
#                    container's stdout. Outside every mount, so the container
#                    cannot turn it into a link to the lane's environment.
# ---------------------------------------------------------------------------

# mrc_git — every host-side git call: no hooks, no fsmonitor, and without the
# merge App's token (or the job's own) in its environment.
mrc_git() {
  env -u GH_TOKEN -u MERGED_RESULT_READ_TOKEN -u LANE_RERUN_TOKEN GIT_TERMINAL_PROMPT=0 GIT_LFS_SKIP_SMUDGE=1 \
    git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"
}

# mrc_git_auth — mrc_git with the read token as an extra header, through the
# environment (GIT_CONFIG_*), never in argv or in .git/config: argv is readable
# by other uids on a shared host.
mrc_git_auth() {
  if [ -n "${MERGED_RESULT_READ_TOKEN:-}" ]; then
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraheader \
      GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$MERGED_RESULT_READ_TOKEN" | base64 | tr -d '\n')" \
      mrc_git "$@"
  else
    mrc_git "$@"
  fi
}
# Exported so the fetch can run under `timeout` (a child bash).
export -f mrc_git mrc_git_auth

# mrc_prepare <work> <remote> <base-branch> <pr> <head-sha>
#
# Builds the merged result in $MRC_RUN/tree (a fresh <work>/run.XXXXXX): the base branch's tip as
# fetched now, with <head-sha> merged in. Sets MRC_TIP and MRC_FORK (the merge
# base of head and tip — what the command diffs against to find everything the
# candidate AND the commits it is behind touched). One repository per run in
# <work>/repo, so the second candidate of a batch fetches only what changed.
#
# 0 built · 200 conflict · 201 unread (fetch failed, or the pull request's head
# is no longer <head-sha>) · 3 not behind (the head already contains the tip, so
# the merged result IS the head its CI tested).
mrc_prepare() {
  local work="$1" remote="$2" base="$3" pr="$4" head="$5" repo got wt merged
  repo="$work/repo" wt="$work/wt-$pr"
  MRC_TIP='' MRC_FORK='' MRC_RUN='' MRC_TREE=''
  mrc_repo_init "$repo" "$remote" || return 201
  # Full history, deliberately: no `--filter=blob:none`. The command runs in a
  # container with no credentials, so a partial clone's lazy fetch would fail
  # there, and a partial-clone default already broke one consumer's CI once.
  if ! timeout "$MERGED_RESULT_FETCH_ALLOWANCE" bash -c 'mrc_git_auth "$@"' _ -C "$repo" fetch -q --no-tags origin \
    "+refs/heads/$base:refs/lane/tip" "+refs/pull/$pr/head:refs/lane/head-$pr" 2>"$work/fetch.err"; then
    echo "lane: merged-result #$pr: fetch failed: $(tr '\n' ' ' <"$work/fetch.err" | cut -c1-300)" >&2
    return 201
  fi
  got="$(mrc_git -C "$repo" rev-parse "refs/lane/head-$pr" 2>/dev/null)" || return 201
  if [ "$got" != "$head" ]; then
    echo "lane: merged-result #$pr: head moved (${head:0:8} -> ${got:0:8}) since the walk" >&2
    return 201
  fi
  MRC_TIP="$(mrc_git -C "$repo" rev-parse refs/lane/tip 2>/dev/null)" || return 201
  MRC_FORK="$(mrc_git -C "$repo" merge-base "$MRC_TIP" "$head" 2>/dev/null)" || return 201
  if [ "$MRC_FORK" = "$MRC_TIP" ]; then return 3; fi

  # The merge, on the host, in a worktree nothing else ever sees.
  rm -rf "$wt"
  mrc_git -C "$repo" worktree prune 2>/dev/null || true
  mrc_git -C "$repo" worktree add -q --detach "$wt" "$MRC_TIP" 2>"$work/wt.err" || return 201
  if ! GIT_AUTHOR_NAME=merge-lane GIT_AUTHOR_EMAIL=merge-lane@invalid \
    GIT_COMMITTER_NAME=merge-lane GIT_COMMITTER_EMAIL=merge-lane@invalid \
    mrc_git -C "$wt" merge -q --no-ff --no-edit "$head" >"$work/merge.out" 2>&1; then
    mrc_git -C "$wt" merge --abort 2>/dev/null || true
    mrc_git -C "$repo" worktree remove --force "$wt" 2>/dev/null || true
    return 200
  fi
  merged="$(mrc_git -C "$wt" rev-parse HEAD)" || return 201
  # The tree the check runs on: what a vouch compares GitHub's merge against.
  MRC_TREE="$(mrc_git -C "$wt" rev-parse 'HEAD^{tree}')" || return 201
  mrc_git -C "$repo" worktree remove --force "$wt" 2>/dev/null || true
  mrc_rundir "$work" "$merged"
}

# mrc_repo_init <repo> <remote> — the lane's own repository, once per run.
mrc_repo_init() {
  [ -d "$1/.git" ] && return 0
  mkdir -p "$1" && mrc_git -C "$1" init -q && mrc_git -C "$1" remote add origin "$2"
}

# mrc_rundir <work> <commit> — the container's own repository, checked out at
# <commit>, in a fresh $MRC_RUN. 0 built, 201 not.
mrc_rundir() {
  local work="$1" merged="$2" repo="$1/repo" run objects

  # The container's own repository: history borrowed, read-only, from the store.
  # A FRESH directory for every check, never reused: a directory a container
  # once wrote is one whose leftovers (a `.git/config` filter, an attributes
  # file) a host-side git call would obey.
  run="$(mktemp -d "$work/run.XXXXXX")" || return 201
  MRC_RUN="$run"
  mkdir -p "$run/tree" "$run/home" && mrc_git -C "$run/tree" init -q || return 201
  # The path as git itself spells it, so the line resolves for git.
  objects="$(mrc_git -C "$repo" rev-parse --path-format=absolute --git-path objects)" || return 201
  printf '%s\n' "$objects" >"$run/tree/.git/objects/info/alternates"
  # A pool host's git seed (#1859): the lane's own fetch borrowed objects from
  # every GIT_ALTERNATE_OBJECT_DIRECTORIES path, and the container gets none of
  # that environment — so each path is written here too, and mounted read-only
  # at the same path by mrc_exec. Absolute directories only.
  MRC_ALTS=()
  local alt
  while IFS= read -r alt; do
    case "$alt" in /*) [ -d "$alt" ] || continue ;; *) continue ;; esac
    printf '%s\n' "$alt" >>"$run/tree/.git/objects/info/alternates"
    MRC_ALTS+=("$alt")
  done < <(printf '%s\n' "${GIT_ALTERNATE_OBJECT_DIRECTORIES:-}" | tr ':' '\n')
  mrc_git -C "$run/tree" update-ref refs/heads/merged "$merged" || return 201
  mrc_git -C "$run/tree" checkout -q merged 2>"$work/co.err" || return 201
  return 0
}

# mrc_exec <work> <timeout> <image> <command> <pr> <head>
#
# Runs the command on $MRC_RUN/tree inside a container; its output lands in
# <work>/out, written by this shell. Mounted: $MRC_RUN read-write, and the lane
# repository's object store read-only, both at the same path so the
# `alternates` line resolves. The container gets the MERGED_RESULT_* facts, CI
# and HOME, and nothing else: no token, no socket, no other host path. Its
# network is the runner's default — a package install needs one — which is the
# egress the pull request's own CI already has on the same host (the per-slot
# metadata fence applies to both).
#
# AS WHOM. On a rootless daemon (the pool) container root IS the slot's uid, so
# what it writes the lane can remove. On a rootful one (a GitHub-hosted runner)
# it would be real root, leaving files the lane cannot delete — so there the
# command runs as the lane's own uid and gid.
#
# Returns the command's exit code; 124/137 when out of time.
mrc_exec() {
  local work="$1" timeout="$2" image="$3" cmd="$4" pr="$5" head="$6" name rc run="${MRC_RUN:-}" as=()
  if [ -z "$image" ]; then
    echo "merged-result-image is not set; the check runs only inside a container" >"$work/out"
    return 201
  fi
  if ! command -v docker >/dev/null 2>&1; then
    echo "docker is not available on this runner; the check runs only inside a container" >"$work/out"
    return 201
  fi
  # Bounded: a hung daemon must not hold the lane to the job's kill. Rootless
  # runs as the container's root (the slot's uid), explicitly — an image whose
  # own USER is non-root would map to a subuid that cannot enter the run dir.
  if timeout 20 docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -c rootless >/dev/null; then
    as=(--user 0:0)
  else
    as=(--user "$(id -u):$(id -g)")
  fi
  # A batch's <pr> is `a,b,c`; a comma is not allowed in a container name.
  name="merge-lane-mrc-${GITHUB_RUN_ID:-local}-${pr//,/-}-$$"
  # A batch check also gets every member, in merge order (MRC_EXEC_PRS /
  # MRC_EXEC_HEADS, set only by mrc_check_prefix); a single check gets neither.
  local batch_facts=()
  if [ -n "${MRC_EXEC_PRS:-}" ]; then
    batch_facts=(-e "MERGED_RESULT_PRS=$MRC_EXEC_PRS" -e "MERGED_RESULT_HEADS=${MRC_EXEC_HEADS:-}")
  fi
  # `merged-result-env-passthrough`: names only, already vetted by
  # `lane_merged_result_passthrough` at the lane's start. `-e NAME` takes the
  # value from docker's own environment, so no value ever reaches argv; a name
  # that is unset in the lane's job is simply absent in the container.
  local p pass=()
  for p in ${MERGED_RESULT_ENV_PASS[@]+"${MERGED_RESULT_ENV_PASS[@]}"}; do
    [ -n "$p" ] && pass+=(-e "$p")
  done
  # The git seed's object stores mrc_prepare listed as alternates, read-only.
  local alt_mounts=()
  for p in ${MRC_ALTS[@]+"${MRC_ALTS[@]}"}; do
    alt_mounts+=(-v "$p:$p:ro")
  done
  # The scoped-set tools (#1886): the lane's own release of the selector and
  # runner, copied into the container's directory so `merged-result-check` can
  # run `sh "$MERGED_RESULT_TOOLS/merged-result-scoped.sh"`. A copy, never a
  # mount of the lane's checkout, and mounted read-only over the writable
  # $run, so the pull request's code cannot rewrite the selector it is judged by.
  local tools="$run/tools" here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  mkdir -p "$tools"
  for p in select-tests.py lane-decision.sh run-selection.py merged-result-scoped.sh; do
    [ -f "$here/$p" ] && cp "$here/$p" "$tools/$p"
  done
  rc=0
  env -u GH_TOKEN -u MERGED_RESULT_READ_TOKEN -u LANE_RERUN_TOKEN \
    timeout --kill-after="$MERGED_RESULT_KILL_GRACE" "$timeout" docker run --rm --name "$name" \
    "${as[@]}" \
    --security-opt no-new-privileges --cap-drop ALL --pids-limit 4096 \
    -v "$run:$run" \
    -v "$tools:$tools:ro" \
    -v "$work/repo/.git/objects:$work/repo/.git/objects:ro" \
    ${alt_mounts[@]+"${alt_mounts[@]}"} \
    -w "$run/tree" \
    ${pass[@]+"${pass[@]}"} \
    -e CI=true \
    -e HOME="$run/home" \
    -e MERGED_RESULT_BASE="$MRC_FORK" \
    -e MERGED_RESULT_TIP="$MRC_TIP" \
    -e MERGED_RESULT_HEAD="$head" \
    -e MERGED_RESULT_PR="$pr" \
    ${batch_facts[@]+"${batch_facts[@]}"} \
    -e MERGED_RESULT_TOOLS="$tools" \
    --entrypoint sh "$image" -c "$cmd" >"$work/out" 2>&1 || rc=$?
  # The CLI dying does not stop the container; this does.
  timeout 20 docker rm -f "$name" >/dev/null 2>&1 || true
  # The command must never be able to speak in the lane's own codes: 3 would
  # read as "not behind" and merge. Those are red. Docker's own failure (125:
  # no image, daemon down) is unread, never blamed on the pull request.
  case "$rc" in
    3 | 200 | 201) rc=1 ;;
    125) rc=201 ;;
  esac
  return "$rc"
}

# mrc_discard <dir> — remove what a container wrote, whatever it did to the
# permissions (a `chmod 000` would otherwise make `rm` fail). Never follows a
# link: GNU chmod -R and rm -rf both act on the link, not its target.
mrc_discard() {
  [ -n "${1:-}" ] && [ -e "$1" ] || return 0
  chmod -R u+rwX "$1" 2>/dev/null || true
  rm -rf "$1" 2>/dev/null || true
}

# mrc_check <work> <remote> <base> <pr> <head> <timeout> <image> <command>
#
# Prepare, then run. Prints `<rc> <seconds> <tip> <fork> <tree>` — the code the
# verdict reads (mrc_prepare's 3/200/201, or mrc_exec's mapped exit code), how
# long the whole of it took, and the merged tree the command ran on (`-` when
# none was built). The container's directory is discarded after.
mrc_check() {
  local work="$1" remote="$2" base="$3" pr="$4" head="$5" timeout="$6" image="$7" cmd="$8" t0 rc=0
  t0="$(date +%s)"
  mkdir -p "$work"
  rm -f "$work/out"
  : >"$work/out"
  mrc_prepare "$work" "$remote" "$base" "$pr" "$head" || rc=$?
  if [ "$rc" -eq 0 ]; then
    mrc_exec "$work" "$timeout" "$image" "$cmd" "$pr" "$head" || rc=$?
  fi
  mrc_discard "${MRC_RUN:-}"
  echo "$rc $(($(date +%s) - t0)) ${MRC_TIP:--} ${MRC_FORK:--} ${MRC_TREE:--}"
}

# mrc_stack <work> <remote> <base> <num:sha>... — a batch's stacked tree.
#
# ONE fetch: the tip and every head. Then, in a worktree nothing else sees, each
# head is merged in order onto the tip. A member whose head moved since the
# walk, or that does not apply on top of the stack so far, is skipped from the
# batch (MRC_B_SKIP, `num:reason`) and the next member stacks where it would
# have. Sets MRC_TIP, MRC_B_IN (the stacked `num:sha`, in order), MRC_B_COMMIT
# and MRC_B_TREE (prefix k's merge commit and tree, at index k-1).
#
# 0 built (MRC_B_IN may be empty) · 201 unread (the fetch or the tip).
mrc_stack() {
  local work="$1" remote="$2" base="$3" repo wt m num sha got refspecs=()
  shift 3
  repo="$work/repo" wt="$work/wt-batch"
  MRC_TIP='' MRC_B_IN=() MRC_B_COMMIT=() MRC_B_TREE=() MRC_B_SKIP=()
  mkdir -p "$work"
  mrc_repo_init "$repo" "$remote" || return 201
  for m in "$@"; do refspecs+=("+refs/pull/${m%%:*}/head:refs/lane/head-${m%%:*}"); done
  if ! timeout "$MERGED_RESULT_FETCH_ALLOWANCE" bash -c 'mrc_git_auth "$@"' _ -C "$repo" fetch -q --no-tags origin \
    "+refs/heads/$base:refs/lane/tip" ${refspecs[@]+"${refspecs[@]}"} 2>"$work/fetch.err"; then
    echo "lane: merged-result batch: fetch failed: $(tr '\n' ' ' <"$work/fetch.err" | cut -c1-300)" >&2
    return 201
  fi
  MRC_TIP="$(mrc_git -C "$repo" rev-parse refs/lane/tip 2>/dev/null)" || return 201
  rm -rf "$wt"
  mrc_git -C "$repo" worktree prune 2>/dev/null || true
  mrc_git -C "$repo" worktree add -q --detach "$wt" "$MRC_TIP" 2>"$work/wt.err" || return 201
  for m in "$@"; do
    num="${m%%:*}" sha="${m#*:}"
    got="$(mrc_git -C "$repo" rev-parse "refs/lane/head-$num" 2>/dev/null)" || got=''
    if [ "$got" != "$sha" ]; then
      MRC_B_SKIP+=("$num:head-moved")
      continue
    fi
    if GIT_AUTHOR_NAME=merge-lane GIT_AUTHOR_EMAIL=merge-lane@invalid \
      GIT_COMMITTER_NAME=merge-lane GIT_COMMITTER_EMAIL=merge-lane@invalid \
      mrc_git -C "$wt" merge -q --no-ff --no-edit "$sha" >"$work/merge.out" 2>&1; then
      MRC_B_IN+=("$m")
      MRC_B_COMMIT+=("$(mrc_git -C "$wt" rev-parse HEAD)")
      MRC_B_TREE+=("$(mrc_git -C "$wt" rev-parse 'HEAD^{tree}')")
    else
      mrc_git -C "$wt" merge --abort 2>/dev/null || mrc_git -C "$wt" reset -q --hard 2>/dev/null || true
      MRC_B_SKIP+=("$num:conflict")
    fi
  done
  mrc_git -C "$repo" worktree remove --force "$wt" 2>/dev/null || true
  return 0
}

# mrc_check_prefix <work> <k> <timeout> <image> <command> — check prefix k of
# the stack mrc_stack built (members 1..k on the tip), in a container.
#
# The facts: MERGED_RESULT_TIP the tip; MERGED_RESULT_BASE the merge base of the
# tip and every head in the prefix (diffing against it covers everything any
# member AND the commits they are behind touched); MERGED_RESULT_HEAD the
# member's head for a prefix of one (exactly a single check's facts), else the
# prefix's stacked merge commit; MERGED_RESULT_PR the numbers, comma-joined (one
# token, so a `pr=` field in a summary line stays one field); MERGED_RESULT_PRS
# and MERGED_RESULT_HEADS every member's number and head, space-separated in
# merge order — what a check that compares "both sides" reads, because in a
# batch every member is a side of its own.
#
# Prints `<rc> <seconds> <fork>`: mrc_exec's codes, 201 when unread.
mrc_check_prefix() {
  local work="$1" k="$2" timeout="$3" image="$4" cmd="$5" t0 rc=0 i nums=() heads=() head
  t0="$(date +%s)"
  : >"$work/out"
  MRC_RUN='' MRC_FORK=''
  for ((i = 0; i < k; i++)); do
    nums+=("${MRC_B_IN[i]%%:*}")
    heads+=("${MRC_B_IN[i]#*:}")
  done
  MRC_FORK="$(mrc_git -C "$work/repo" merge-base --octopus "$MRC_TIP" "${heads[@]}" 2>/dev/null)" || rc=201
  if [ "$k" -eq 1 ]; then head="${heads[0]}"; else head="${MRC_B_COMMIT[k - 1]}"; fi
  if [ "$rc" -eq 0 ]; then mrc_rundir "$work" "${MRC_B_COMMIT[k - 1]}" || rc=201; fi
  if [ "$rc" -eq 0 ]; then
    MRC_EXEC_PRS="${nums[*]}" MRC_EXEC_HEADS="${heads[*]}" \
      mrc_exec "$work" "$timeout" "$image" "$cmd" "$(IFS=,; printf '%s' "${nums[*]}")" "$head" || rc=$?
  fi
  mrc_discard "${MRC_RUN:-}"
  echo "$rc $(($(date +%s) - t0)) ${MRC_FORK:--}"
}
