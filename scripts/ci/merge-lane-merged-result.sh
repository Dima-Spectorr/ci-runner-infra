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
  [[ "$spent" =~ ^[0-9]+$ ]] || spent=0
  [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=300
  if [ $((spent + timeout + MERGED_RESULT_FETCH_ALLOWANCE + MERGED_RESULT_KILL_GRACE)) -gt "$MERGED_RESULT_CEILING" ]; then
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
# <rc> is the check's code for THIS candidate ('' when it did not run);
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
  local work="$1" remote="$2" base="$3" pr="$4" head="$5" repo got wt run merged objects
  repo="$work/repo" wt="$work/wt-$pr"
  MRC_TIP='' MRC_FORK='' MRC_RUN='' MRC_TREE=''
  if [ ! -d "$repo/.git" ]; then
    mkdir -p "$repo" && mrc_git -C "$repo" init -q && mrc_git -C "$repo" remote add origin "$remote" || return 201
  fi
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
  name="merge-lane-mrc-${GITHUB_RUN_ID:-local}-$pr-$$"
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
