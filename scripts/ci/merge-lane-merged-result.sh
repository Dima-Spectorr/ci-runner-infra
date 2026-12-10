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
# publish the snapshot, and the fetch is allowed one more on top of the check.
MERGED_RESULT_CEILING="${MERGED_RESULT_CEILING:-780}"
MERGED_RESULT_FETCH_ALLOWANCE=60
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
  [[ "$spent" =~ ^[0-9]+$ ]] || spent=0
  [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=300
  if [ $((spent + timeout + MERGED_RESULT_FETCH_ALLOWANCE)) -gt "$MERGED_RESULT_CEILING" ]; then
    echo hold:no-time
    return 0
  fi
  echo check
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
#   <work>/run-<pr>  the container's: a throwaway repository whose objects come
#                    from the store above through `alternates`, checked out at
#                    the merged commit. Mounted read-write; nothing on the host
#                    reads from it again, it is only removed.
#   <work>/out       the command's output, written by the HOST from the
#                    container's stdout. Outside every mount, so the container
#                    cannot turn it into a link to the lane's environment.
# ---------------------------------------------------------------------------

# mrc_git — every host-side git call: no hooks, no fsmonitor, and without the
# merge App's token in its environment.
mrc_git() {
  env -u GH_TOKEN GIT_TERMINAL_PROMPT=0 git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"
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

# mrc_prepare <work> <remote> <base-branch> <pr> <head-sha>
#
# Builds the merged result in <work>/run-<pr>/tree: the base branch's tip as
# fetched now, with <head-sha> merged in. Sets MRC_TIP and MRC_FORK (the merge
# base of head and tip — what the command diffs against to find everything the
# candidate AND the commits it is behind touched). One repository per run in
# <work>/repo, so the second candidate of a batch fetches only what changed.
#
# 0 built · 200 conflict · 201 unread (fetch failed, or the pull request's head
# is no longer <head-sha>) · 3 not behind (the head already contains the tip, so
# the merged result IS the head its CI tested).
mrc_prepare() {
  local work="$1" remote="$2" base="$3" pr="$4" head="$5" repo got wt run merged objects
  repo="$work/repo" wt="$work/wt-$pr" run="$work/run-$pr"
  MRC_TIP='' MRC_FORK=''
  if [ ! -d "$repo/.git" ]; then
    mkdir -p "$repo" && mrc_git -C "$repo" init -q && mrc_git -C "$repo" remote add origin "$remote" || return 201
  fi
  # Full history, deliberately: no `--filter=blob:none`. The command runs in a
  # container with no credentials, so a partial clone's lazy fetch would fail
  # there, and a partial-clone default already broke one consumer's CI once.
  if ! mrc_git_auth -C "$repo" fetch -q --no-tags origin \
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
  rm -rf "$wt" "$run"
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
  mrc_git -C "$repo" worktree remove --force "$wt" 2>/dev/null || true

  # The container's own repository: history borrowed, read-only, from the store.
  mkdir -p "$run/tree" && mrc_git -C "$run/tree" init -q || return 201
  # The path as git itself spells it, so the line resolves for git.
  objects="$(mrc_git -C "$repo" rev-parse --path-format=absolute --git-path objects)" || return 201
  printf '%s\n' "$objects" >"$run/tree/.git/objects/info/alternates"
  mrc_git -C "$run/tree" update-ref refs/heads/merged "$merged" || return 201
  mrc_git -C "$run/tree" checkout -q merged 2>"$work/co.err" || return 201
  return 0
}

# mrc_exec <work> <timeout> <image> <command> <pr> <head>
#
# Runs the command on <work>/run-<pr>/tree inside a container; its output lands
# in <work>/out, written by this shell. Mounted: <work>/run-<pr> read-write, and
# the lane repository's object store read-only, both at the same path so the
# `alternates` line resolves. The container gets the MERGED_RESULT_* facts and
# nothing else: no token, no socket, no other host path. Its network is the
# runner's default — a package install needs one — which is the egress the pull
# request's own CI already has on the same host (the per-slot metadata fence
# applies to both). Returns the command's exit code; 124/137 when out of time.
mrc_exec() {
  local work="$1" timeout="$2" image="$3" cmd="$4" pr="$5" head="$6" name rc
  if [ -z "$image" ]; then
    echo "merged-result-image is not set; the check runs only inside a container" >"$work/out"
    return 201
  fi
  if ! command -v docker >/dev/null 2>&1; then
    echo "docker is not available on this runner; the check runs only inside a container" >"$work/out"
    return 201
  fi
  name="merge-lane-mrc-${GITHUB_RUN_ID:-local}-$pr-$$"
  rc=0
  env -u GH_TOKEN timeout --kill-after=15 "$timeout" docker run --rm --name "$name" \
    --security-opt no-new-privileges \
    -v "$work/run-$pr:$work/run-$pr" \
    -v "$work/repo/.git/objects:$work/repo/.git/objects:ro" \
    -w "$work/run-$pr/tree" \
    -e CI=true \
    -e MERGED_RESULT_BASE="$MRC_FORK" \
    -e MERGED_RESULT_TIP="$MRC_TIP" \
    -e MERGED_RESULT_HEAD="$head" \
    -e MERGED_RESULT_PR="$pr" \
    --entrypoint sh "$image" -c "$cmd" >"$work/out" 2>&1 || rc=$?
  # The CLI dying does not stop the container; this does.
  docker rm -f "$name" >/dev/null 2>&1 || true
  return "$rc"
}

# mrc_check <work> <remote> <base> <pr> <head> <timeout> <image> <command>
#
# Prepare, then run. Prints `<rc> <seconds> <tip> <fork>` — the exit code
# mrc_exec (or mrc_prepare) produced, and how long the whole of it took. rc 3 is
# "not behind", which the caller reads as `covered`. The container's directory
# is removed afterwards (best effort: a rootful daemon leaves root-owned files
# on an ephemeral runner, which nothing reads again).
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
  rm -rf "$work/run-$pr" 2>/dev/null || true
  echo "$rc $(($(date +%s) - t0)) ${MRC_TIP:--} ${MRC_FORK:--}"
}
