#!/usr/bin/env bash
# Self-test for the merge lane's merged-result check (#1820).
#
# Three layers:
#   1. the pure decisions (`lane_merged_result_plan`, `_verdict`, `_timeout`,
#      `_mode`), every arm;
#   2. the mechanics against a REAL local repository: two pull requests that
#      are each green alone and red together, a head that is not behind, a
#      conflict, a head that moved, and a check that runs out of time. Only
#      the container is swapped out (`mrc_exec` is redefined to run the same
#      command locally under the same `timeout`), so no docker is needed here;
#   3. the wiring, on the text: the container gets nothing but the
#      MERGED_RESULT_* facts, the driver does nothing unless the command is
#      declared, and the callee hands the inputs through.
# shellcheck disable=SC2016,SC2015,SC2317

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
MOD="$HERE/merge-lane-merged-result.sh"
DRIVER="$HERE/merge-lane.sh"
CALLEE="$ROOT/.github/workflows/merge-lane.yml"
CALLER="$ROOT/.github/workflows/merge-lane-self.yml"
DOC="$ROOT/docs/merge-lane.md"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); }
bad() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$1"
}
eq() { # <want> <got> <description>
  if [ "$1" = "$2" ]; then ok; else bad "$3 — want '$1', got '$2'"; fi
}

# shellcheck source=/dev/null
source "$MOD"

# --- 1. decisions -------------------------------------------------------------
eq off "$(lane_merged_result_plan '' 0 100 200 0 300)" "not declared: off"
eq off "$(lane_merged_result_plan '   ' 0 100 200 0 300)" "whitespace only is not declared"
eq skip:strict "$(lane_merged_result_plan 'tsc' 1 300 200 0 300)" "a strict base already updates behind candidates"
eq skip:strict "$(lane_merged_result_plan 'tsc' '' 300 200 0 300)" "strictness unknown reads as strict (the lane fails closed to strict)"
eq covered "$(lane_merged_result_plan 'tsc' 0 100 200 0 300)" "tip older than the candidate's CI: covered"
eq check "$(lane_merged_result_plan 'tsc' 0 300 200 0 300)" "tip newer than the candidate's CI: check"
eq check "$(lane_merged_result_plan 'tsc' 0 200 200 0 300)" "same second is not provably covered: check"
eq check "$(lane_merged_result_plan 'tsc' 0 300 '' 0 300)" "unknown CI time is check, never covered"
eq check "$(lane_merged_result_plan 'tsc' 0 '' 200 0 300)" "unknown tip time is check, never covered"
eq check "$(lane_merged_result_plan 'tsc' 0 300 200 420 300)" "420+300+60 fits the 780s ceiling exactly"
eq hold:no-time "$(lane_merged_result_plan 'tsc' 0 300 200 421 300)" "one second over the ceiling is not started"

eq merge "$(lane_merged_result_verdict 0 enforce)" "green merges"
eq 'update:behind(merged-result-red)' "$(lane_merged_result_verdict 1 enforce)" "red updates"
eq 'update:behind(merged-result-red)' "$(lane_merged_result_verdict 2 enforce)" "any other non-zero is red"
eq 'update:behind(merged-result-timeout)' "$(lane_merged_result_verdict 124 enforce)" "timeout updates, never merges"
eq 'update:behind(merged-result-timeout)' "$(lane_merged_result_verdict 137 enforce)" "killed after the grace is a timeout"
eq hold:merged-result-conflict "$(lane_merged_result_verdict 200 enforce)" "conflict holds"
eq hold:merged-result-unread "$(lane_merged_result_verdict 201 enforce)" "unread holds, never merges blind"
for rc in 0 1 124 200 201; do
  eq merge "$(lane_merged_result_verdict "$rc" report)" "report mode never changes the outcome (rc=$rc)"
done

eq 300 "$(lane_merged_result_timeout '')" "default timeout"
eq 300 "$(lane_merged_result_timeout 'abc')" "malformed timeout is the default"
eq 300 "$(lane_merged_result_timeout '0')" "zero timeout is the default"
eq 120 "$(lane_merged_result_timeout '120')" "explicit timeout"
eq 600 "$(lane_merged_result_timeout '9999')" "timeout capped at 600"
eq enforce "$(lane_merged_result_mode '')" "default mode enforces"
eq enforce "$(lane_merged_result_mode 'Report ')" "anything but exactly report enforces"
eq report "$(lane_merged_result_mode report)" "report mode"

# --- 2. mechanics, on a real repository ----------------------------------------
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@invalid
export GIT_CONFIG_NOSYSTEM=1 HOME="$TMP/home"
mkdir -p "$HOME"
git config --global init.defaultBranch main
git config --global advice.detachedHead false
REMOTE="$TMP/remote.git"
git init -q --bare "$REMOTE"
SRC="$TMP/src"
git init -q "$SRC"
g() { git -C "$SRC" "$@"; }

# The "compile-level" check: every stub must implement every interface member.
# PR A adds a member and updates the stub it knows about; PR B adds a second
# stub of the interface as it was. Each is green alone; together they are red,
# exactly the IntegrateIT #40488 + #40521 shape.
CHECK='for s in stub*.txt; do while read -r m; do grep -qx "$m" "$s" || { echo "$s does not implement $m"; exit 1; }; done < iface.txt; done; echo "all stubs implement the interface"'

printf 'a\n' >"$SRC/iface.txt"
printf 'a\n' >"$SRC/stub1.txt"
printf 'x\n' >"$SRC/other.txt"
g add -A && g commit -qm base
BASE0="$(g rev-parse HEAD)"

g checkout -qb a "$BASE0"
printf 'a\nb\n' >"$SRC/iface.txt"
printf 'a\nb\n' >"$SRC/stub1.txt"
g commit -qam 'A: add member b'
PR_A="$(g rev-parse HEAD)"

g checkout -qb b "$BASE0"
printf 'a\n' >"$SRC/stub2.txt"
g add -A && g commit -qm 'B: a second stub'
PR_B="$(g rev-parse HEAD)"

g checkout -qb c "$BASE0"
printf 'a\nc\n' >"$SRC/iface.txt"
printf 'a\nc\n' >"$SRC/stub1.txt"
g commit -qam 'C: conflicts with A'
PR_C="$(g rev-parse HEAD)"

g checkout -qb d "$BASE0"
printf 'y\n' >"$SRC/other.txt"
g commit -qam 'D: unrelated'
PR_D="$(g rev-parse HEAD)"

g push -q "$REMOTE" "$BASE0:refs/heads/main" "$PR_A:refs/pull/1/head" "$PR_B:refs/pull/2/head" \
  "$PR_C:refs/pull/3/head" "$PR_D:refs/pull/4/head"

# The container, swapped for the same command under the same timeout, with the
# same facts in the environment and the same working directory.
mrc_exec() {
  local work="$1" timeout="$2" _image="$3" cmd="$4" pr="$5" head="$6" rc=0
  (cd "$work/run-$pr/tree" && MERGED_RESULT_BASE="$MRC_FORK" MERGED_RESULT_TIP="$MRC_TIP" \
    MERGED_RESULT_HEAD="$head" MERGED_RESULT_PR="$pr" \
    timeout --kill-after=2 "$timeout" sh -c "$cmd") >"$work/out" 2>&1 || rc=$?
  return "$rc"
}

run() { # <pr> <head> [command] [timeout] -> "<rc>"
  local res
  res="$(mrc_check "$TMP/work" "$REMOTE" main "$1" "$2" "${4:-30}" img "${3:-$CHECK}" 2>"$TMP/err")"; [ -z "${MRC_DEBUG:-}" ] || cat "$TMP/err" "$TMP/work/co.err" "$TMP/work/wt.err" >&2 2>/dev/null
  printf '%s' "${res%% *}"
}

# Not behind: main is still the fork point of both. The merged result IS the
# head its own CI tested, so the lane must not spend a check on it.
eq 3 "$(run 1 "$PR_A")" "A on the base it forked from is not behind"
eq 3 "$(run 2 "$PR_B")" "B on the base it forked from is not behind"

# Each green alone, against a moved base that does not interact with it.
g push -q "$REMOTE" "$PR_D:refs/heads/main"
eq 0 "$(run 1 "$PR_A")" "green alone: A on a base moved by an unrelated change"
eq 0 "$(run 2 "$PR_B")" "green alone: B on a base moved by an unrelated change"

# A merges. B, green alone, is red together with it.
g checkout -q d && g merge -q --no-edit a && g push -q "$REMOTE" "HEAD:refs/heads/main"
TIP_AB="$(g rev-parse HEAD)"
rc="$(run 2 "$PR_B")"
eq 1 "$rc" "red together: B on a base that now holds A"
eq 'update:behind(merged-result-red)' "$(lane_merged_result_verdict "$rc" enforce)" "red together becomes update:behind"
grep -q 'stub2.txt does not implement b' "$TMP/work/out" && ok || bad "the check's own output is kept for the log and the comment"

# The facts the command is handed.
FACTS='printf "%s %s %s %s\n" "$MERGED_RESULT_BASE" "$MERGED_RESULT_TIP" "$MERGED_RESULT_HEAD" "$MERGED_RESULT_PR"'
run 2 "$PR_B" "$FACTS" >/dev/null
eq "$BASE0 $TIP_AB $PR_B 2" "$(cat "$TMP/work/out")" "the command gets fork point, tip, head and number"
# MERGED_RESULT_BASE is what a filter like turbo's `...[base]` diffs against:
# everything the candidate AND the commits it is behind touched.
CHANGED='git diff --name-only "$MERGED_RESULT_BASE" HEAD | sort | tr "\n" " "'
run 2 "$PR_B" "$CHANGED" >/dev/null
eq "iface.txt other.txt stub1.txt stub2.txt " "$(cat "$TMP/work/out")" "diffing the fork point covers both sides"

# The container's tree is its OWN repository, history borrowed through
# alternates: a hook or config it writes there never reaches the lane's repo.
KEEP='test -d .git && test ! -f .git && cat .git/objects/info/alternates && printf "[hook] exit 0\n" > .git/hooks/post-checkout'
run 2 "$PR_B" "$KEEP" >/dev/null
eq "$(git -C "$TMP/work/repo" rev-parse --path-format=absolute --git-path objects)" "$(cat "$TMP/work/out")" "the tree is a separate repository borrowing the lane's objects"
[ ! -e "$TMP/work/repo/.git/hooks/post-checkout" ] && ok || bad "nothing the command writes lands in the lane's repository"
[ ! -e "$TMP/work/run-2" ] && ok || bad "the container's directory is removed after the check"

# Out of time.
rc="$(run 2 "$PR_B" 'sleep 5' 1)"
eq 124 "$rc" "a check over its timeout is cut off"
eq 'update:behind(merged-result-timeout)' "$(lane_merged_result_verdict "$rc" enforce)" "timeout becomes update:behind, never merge"

# A conflict with what merged.
eq 200 "$(run 3 "$PR_C")" "a head that no longer applies is a conflict"
# A head that moved since the walk.
eq 201 "$(run 2 "$PR_A")" "a head that is not the one the walk verified is unread"
# A remote that cannot be read.
res="$(mrc_check "$TMP/work2" "$TMP/nope.git" main 2 "$PR_B" 30 img "$CHECK" 2>/dev/null)"
eq 201 "${res%% *}" "an unreadable remote is unread, never green"

# The real mrc_exec refuses to run anything outside a container.
unset -f mrc_exec
# shellcheck source=/dev/null
source "$MOD"
mkdir -p "$TMP/w3"
rc=0
mrc_exec "$TMP/w3" 5 '' 'true' 9 "$PR_B" || rc=$?
eq 201 "$rc" "no image: refused, not run on the host"
rc=0
PATH="$TMP/empty-path" mrc_exec "$TMP/w3" 5 img 'true' 9 "$PR_B" || rc=$?
eq 201 "$rc" "no docker: refused, not run on the host"

# --- 3. wiring, on the text ------------------------------------------------------
code() { grep -v '^[[:space:]]*#' "$1"; }
run_block="$(code "$MOD" | sed -n '/docker run --rm/,/--entrypoint/p')"
[ -n "$run_block" ] && ok || bad "the docker run block was not found — every check below would be vacuous"
envs="$(printf '%s\n' "$run_block" | grep -o -- '-e [A-Z_]*' | sort -u | tr '\n' ' ')"
eq "-e CI -e MERGED_RESULT_BASE -e MERGED_RESULT_HEAD -e MERGED_RESULT_PR -e MERGED_RESULT_TIP " "$envs" \
  "the container is handed the MERGED_RESULT_* facts and nothing else"
run_args="${run_block#*env -u GH_TOKEN }"
for bad_flag in 'GH_TOKEN' 'TOKEN' '--env-file' 'docker.sock' '--privileged' '--network host' '--pid' '-v /'; do
  if printf '%s\n' "$run_args" | grep -qF -- "$bad_flag"; then bad "the container must not get '$bad_flag'"; else ok; fi
done
mounts="$(printf '%s\n' "$run_block" | grep -o -- '-v "[^"]*"' | tr '\n' ' ')"
eq '-v "$work/run-$pr:$work/run-$pr" -v "$work/repo/.git/objects:$work/repo/.git/objects:ro" ' "$mounts" \
  "mounted: the container's own directory, and the lane's object store READ-ONLY; never the lane's repository"
printf '%s\n' "$run_block" | grep -qF -- '>"$work/out"' && ok || bad "the output is written by the host, outside every mount"
printf '%s\n' "$run_block" | grep -qF -- 'env -u GH_TOKEN timeout' && ok || bad "docker runs without the merge token in its environment"
code "$MOD" | grep -vF 'GIT_TERMINAL_PROMPT=0 git -c core.hooksPath' | grep -E '(^|[^_[:alnum:]])git ' && bad "every host-side git call goes through mrc_git (no hooks, no token)" || ok
code "$MOD" | grep -qF 'git -c core.hooksPath=/dev/null -c core.fsmonitor=false' && ok || bad "mrc_git disables hooks and fsmonitor"
code "$MOD" | grep -q 'filter=blob:none' && bad "the fetch must be full: the container cannot lazy-fetch" || ok
code "$MOD" | grep -q 'GIT_CONFIG_VALUE_0=' && ok || bad "the read token reaches git through the environment"
code "$MOD" | grep -q 'extraheader=' && bad "the read token must not be in git's argv" || ok

code "$DRIVER" | grep -q 'if \[ -n "\${MERGED_RESULT_CHECK//\[\[:space:\]\]/}" \]; then' && ok \
  || bad "the driver gates the guard on the command being declared"
code "$DRIVER" | grep -q 'lane_merged_result_guard "\$action_num" "\$action_sha" || mrc_rc=\$?' && ok \
  || bad "the guard runs in the merge arm"
# It runs AFTER the numbered hold and BEFORE the merge call.
order="$(code "$DRIVER" | grep -n -e 'lane_numbered_guard "\$action_num"' -e 'lane_merged_result_guard "\$action_num"' \
  -e 'repos/\$R/pulls/\$action_num/merge"' | cut -d: -f1 | tr '\n' ' ')"
read -r o1 o2 o3 <<<"$order"
if [ -n "${o3:-}" ] && [ "$o1" -lt "$o2" ] && [ "$o2" -lt "$o3" ]; then ok; else bad "guard order: numbered hold, merged-result, merge call (got lines '$order')"; fi
code "$DRIVER" | grep -q 'update-branch' && ok || bad "red becomes an update"

for input in merged-result-check merged-result-image merged-result-timeout-seconds merged-result-mode; do
  grep -q "^      $input:" "$CALLEE" && ok || bad "callee declares input $input"
done
for pair in 'MERGED_RESULT_CHECK: ${{ inputs.merged-result-check }}' 'MERGED_RESULT_IMAGE: ${{ inputs.merged-result-image }}' \
  'MERGED_RESULT_TIMEOUT: ${{ inputs.merged-result-timeout-seconds }}' 'MERGED_RESULT_MODE: ${{ inputs.merged-result-mode }}' \
  'MERGED_RESULT_READ_TOKEN: ${{ github.token }}'; do
  grep -qF "$pair" "$CALLEE" && ok || bad "callee passes $pair"
done
# Not declared: this repository's own lane does not opt in, so it behaves as before.
grep -q 'merged-result-check' "$CALLER" && bad "the self caller must not declare the check" || ok
# An input description must never hold an expression (a startup failure).
sed -n '/^      merged-result-check:/,/^      priority-label-prefix:/p' "$CALLEE" | grep -q '\${{' \
  && bad "an input description holds \${{ }}" || ok
grep -q '^### The merged-result check' "$DOC" && ok || bad "docs/merge-lane.md documents the check"

if [ "$FAIL" -gt 0 ]; then
  echo "merge-lane-merged-result: $FAIL failed, $PASS passed"
  exit 1
fi
echo "merge-lane-merged-result: $PASS cases pass"
