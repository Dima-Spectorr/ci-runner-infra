#!/usr/bin/env bash
# Self-test for the merge lane's merged-result check (#1820).
#
# Three layers:
#   1. the pure decisions (`lane_merged_result_plan`, `_verdict`, `_timeout`,
#      `_mode`), every arm;
#   2. the mechanics against a REAL local repository: two pull requests that
#      are each green alone and red together, a head that is not behind, a
#      conflict, a head that moved, and a check that runs out of time. Only
#      the container is swapped out: a stand-in `docker` on PATH runs the
#      command with exactly the environment it was handed, so the real
#      `mrc_exec` runs and no docker is needed here;
#   3. the wiring, on the text: the container gets nothing but the
#      MERGED_RESULT_* facts, the driver does nothing unless the command is
#      declared, and the callee hands the inputs through.
#
# SC2034/SC2329: section 4 sets variables and stub functions that only the
# functions lifted from the driver with `eval` read and call. SC2030/SC2031:
# each section-4 property runs in its own subshell ON PURPOSE, so the exports
# and assignments it makes never reach the next property.
# shellcheck disable=SC2016,SC2015,SC2317,SC2034,SC2329,SC2030,SC2031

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
eq check "$(lane_merged_result_plan 'tsc' 0 300 200 285 300)" "285+300+120+15 fits the 720s ceiling exactly"
eq hold:no-time "$(lane_merged_result_plan 'tsc' 0 300 200 286 300)" "one second over the ceiling is not started"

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

# The container, played by a stand-in `docker` on PATH, so the REAL mrc_exec
# runs: its exit-code mapping, its `--user` choice and the environment it
# forwards. The stand-in runs the command with `env -i` plus exactly the `-e`
# pairs it was handed, in the `-w` directory, so anything not forwarded is
# absent — just as in a container. Every call is logged for the assertions.
mkdir -p "$TMP/bin"
FAKE_DOCKER_LOG="$TMP/docker.log"
export FAKE_DOCKER_LOG
cat >"$TMP/bin/docker" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_DOCKER_LOG"
case "$1" in
  info)
    if [ "${FAKE_DOCKER_ROOTLESS:-1}" = 1 ]; then echo '[name=seccomp name=rootless]'; else echo '[name=seccomp]'; fi
    exit 0
    ;;
  rm) exit 0 ;;
  run)
    shift
    wd='' envs=() ep=''
    while [ $# -gt 0 ]; do
      case "$1" in
        -w) wd="$2"; shift 2 ;;
        # `-e NAME=value`, or `-e NAME`: docker takes the value from its own
        # environment, and leaves the name out when it is unset there.
        -e)
          if [[ "$2" == *=* ]]; then envs+=("$2"); elif [ -n "${!2+x}" ]; then envs+=("$2=${!2}"); fi
          shift 2
          ;;
        -v | --name | --user | --security-opt | --cap-drop | --pids-limit) shift 2 ;;
        --entrypoint) ep="$2"; shift 3; break ;;
        *) shift ;;
      esac
    done
    if [ "${FAKE_DOCKER_FAIL:-}" = 1 ]; then echo "Unable to find image" >&2; exit 125; fi
    cd "$wd" || exit 125
    exec env -i PATH="$PATH" "${envs[@]}" "$ep" "$@"
    ;;
esac
exit 1
FAKE
chmod +x "$TMP/bin/docker"
PATH="$TMP/bin:$PATH"
# Present in the lane's environment; must be absent in the container's.
export GH_TOKEN=app-token-must-not-leak MERGED_RESULT_READ_TOKEN=read-token-must-not-leak

run() { # <pr> <head> [command] [timeout] -> "<rc>"
  local res
  res="$(mrc_check "$TMP/work" "$REMOTE" main "$1" "$2" "${4:-30}" img "${3:-$CHECK}" 2>"$TMP/err")"
  [ -z "${MRC_DEBUG:-}" ] || cat "$TMP/err" "$TMP/work/co.err" "$TMP/work/wt.err" >&2 2>/dev/null
  printf '%s' "${res%% *}"
}
# The fetch is from a local path; the read token must not turn into a header
# git would choke on, so it is only exported for the container assertions.
leftover_runs() { find "$TMP/work" -maxdepth 1 -name 'run.*' | wc -l | tr -d ' '; }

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

# The facts the command is handed, and nothing else.
FACTS='printf "%s %s %s %s\n" "$MERGED_RESULT_BASE" "$MERGED_RESULT_TIP" "$MERGED_RESULT_HEAD" "$MERGED_RESULT_PR"'
run 2 "$PR_B" "$FACTS" >/dev/null
eq "$BASE0 $TIP_AB $PR_B 2" "$(cat "$TMP/work/out")" "the command gets fork point, tip, head and number"
run 2 "$PR_B" 'ls "$MERGED_RESULT_TOOLS" | tr "\n" " "' >/dev/null
eq "lane-decision.sh merged-result-scoped.sh run-selection.py select-tests.py " "$(cat "$TMP/work/out")" \
  "the lane's scoped-set tools reach the container (#1886)"
run 2 "$PR_B" 'env | grep -c TOKEN || true' >/dev/null
eq 0 "$(cat "$TMP/work/out")" "no token of any kind reaches the container's environment"
# MERGED_RESULT_BASE is what a filter like turbo's `...[base]` diffs against:
# everything the candidate AND the commits it is behind touched.
CHANGED='git diff --name-only "$MERGED_RESULT_BASE" HEAD | sort | tr "\n" " "'
run 2 "$PR_B" "$CHANGED" >/dev/null
eq "iface.txt other.txt stub1.txt stub2.txt " "$(cat "$TMP/work/out")" "diffing the fork point covers both sides"

# The command cannot speak in the lane's own codes: 3 would read as "not
# behind" and MERGE. Every one of them is red.
for code_rc in 3 200 201; do
  rc="$(run 2 "$PR_B" "exit $code_rc")"
  eq 1 "$rc" "a command exiting $code_rc is red, never one of the lane's own codes"
done
# Docker's own failure is unread, never blamed on the pull request.
rc="$(FAKE_DOCKER_FAIL=1 run 2 "$PR_B")"
eq 201 "$rc" "docker failing (125) is unread"

# The container's tree is its OWN repository, history borrowed through
# alternates: a hook or config it writes there never reaches the lane's repo,
# and its directory is never reused.
KEEP='test -d .git && test ! -f .git && cat .git/objects/info/alternates && printf "[filter \"x\"]\n\tsmudge = touch /tmp/pwned\n" >> .git/config && printf "[hook] exit 0\n" > .git/hooks/post-checkout && mkdir -p locked/deep && chmod 000 locked'
run 2 "$PR_B" "$KEEP" >/dev/null
eq "$(git -C "$TMP/work/repo" rev-parse --path-format=absolute --git-path objects)" "$(cat "$TMP/work/out")" "the tree is a separate repository borrowing the lane's objects"
[ ! -e "$TMP/work/repo/.git/hooks/post-checkout" ] && ok || bad "nothing the command writes lands in the lane's repository"
grep -q 'filter' "$TMP/work/repo/.git/config" && bad "a filter the command planted reached the lane's repository" || ok
eq 0 "$(leftover_runs)" "the container's directory is discarded after the check, even one it chmod-ed shut"

# A pool host's git seed (#1859): objects the lane borrowed through
# GIT_ALTERNATE_OBJECT_DIRECTORIES must be reachable inside the container too,
# which gets none of that environment. Each absolute directory becomes an
# alternates line and a read-only mount at the same path; anything else is dropped.
git init -q --bare "$TMP/seed.git"
SEEDOBJ="$TMP/seed.git/objects"
: >"$FAKE_DOCKER_LOG"
GIT_ALTERNATE_OBJECT_DIRECTORIES="$SEEDOBJ:relative/objects:$TMP/missing/objects" \
  run 2 "$PR_B" 'cat .git/objects/info/alternates' >/dev/null
eq "$(git -C "$TMP/work/repo" rev-parse --path-format=absolute --git-path objects)
$SEEDOBJ" "$(cat "$TMP/work/out")" "the seed's object store is an alternate inside the container; relative and missing paths are not"
grep '^run ' "$FAKE_DOCKER_LOG" | grep -cF -- "-v $SEEDOBJ:$SEEDOBJ:ro" >/dev/null && ok \
  || bad "the seed's object store is mounted read-only at its own path"
grep '^run ' "$FAKE_DOCKER_LOG" | grep -cF -- 'relative/objects' >/dev/null \
  && bad "a relative alternate path must not be mounted" || ok
: >"$FAKE_DOCKER_LOG"
run 2 "$PR_B" 'cat .git/objects/info/alternates' >/dev/null
eq 1 "$(grep -c . "$TMP/work/out")" "without a seed the container borrows only the lane's object store"

# As whom: a rootless daemon runs as its root (the slot's own uid); a rootful
# one gets the lane's uid, so nothing is left behind the lane cannot remove.
: >"$FAKE_DOCKER_LOG"
FAKE_DOCKER_ROOTLESS=1 run 2 "$PR_B" 'true' >/dev/null
grep '^run ' "$FAKE_DOCKER_LOG" | grep -c -- '--user 0:0' >/dev/null && ok || bad "rootless: runs as the container's root (the slot's uid), whatever the image's USER"
: >"$FAKE_DOCKER_LOG"
FAKE_DOCKER_ROOTLESS=0 run 2 "$PR_B" 'true' >/dev/null
grep '^run ' "$FAKE_DOCKER_LOG" | grep -c -- "--user $(id -u):$(id -g)" >/dev/null && ok || bad "rootful: runs as the lane's uid:gid"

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
mkdir -p "$TMP/w3"
rc=0
mrc_exec "$TMP/w3" 5 '' 'true' 9 "$PR_B" || rc=$?
eq 201 "$rc" "no image: refused, not run on the host"
rc=0
PATH="$TMP/empty-path" mrc_exec "$TMP/w3" 5 img 'true' 9 "$PR_B" || rc=$?
eq 201 "$rc" "no docker: refused, not run on the host"

# --- 2b. batches (`merged-result-batch-max`) ----------------------------------
# The pure bisection, every arm.
eq 1 "$(lane_merged_result_batch_max '')" "batch max: empty is the default 1 (opt-in)"
eq 1 "$(lane_merged_result_batch_max 'four')" "batch max: malformed is the default 1"
eq 1 "$(lane_merged_result_batch_max 0)" "batch max: 0 reads as 1 (one check per candidate)"
eq 8 "$(lane_merged_result_batch_max 08)" "batch max: a leading zero is decimal"
eq 16 "$(lane_merged_result_batch_max 99)" "batch max: capped at 16"
eq check:4 "$(lane_merged_result_batch_step 4 0 0)" "batch: the whole stack is checked first"
eq merge:4 "$(lane_merged_result_batch_step 4 4 0)" "batch: a green stack merges whole"
eq check:2 "$(lane_merged_result_batch_step 4 0 4)" "batch: a red stack of 4 checks prefix 2"
eq check:3 "$(lane_merged_result_batch_step 4 2 4)" "batch: prefix 2 green, 4 red: prefix 3"
eq culprit:3 "$(lane_merged_result_batch_step 4 2 3)" "batch: prefix 2 green, 3 red: member 3 breaks it"
eq culprit:1 "$(lane_merged_result_batch_step 4 0 1)" "batch: prefix 1 red: member 1 breaks it on the tip alone"
eq '2 4' "$(lane_merged_result_batch_apply 0 4 2 merge)" "batch: green moves lo"
eq '0 2' "$(lane_merged_result_batch_apply 0 4 2 'update:behind(merged-result-red)')" "batch: red moves hi"
eq '0 2' "$(lane_merged_result_batch_apply 0 4 2 'update:behind(merged-result-timeout)')" "batch: out of time narrows like red"
eq stop "$(lane_merged_result_batch_apply 0 4 2 'hold:merged-result-unread')" "batch: unread implicates nobody"
lane_merged_result_fits 285 300 && ok || bad "fits: 285+300+120+15 fits 720 exactly"
lane_merged_result_fits 286 300 && bad "fits: one second over does not fit" || ok
T40="$(printf 'a%.0s' $(seq 40))"
eq "$T40 0 3 x 1:a,2:b" "$(lane_merged_result_batch_resume "v1 $T40 0 3 x 1:a,2:b" '1:a,5:e,2:b')" "resume: members still candidates, same order"
eq none:order-changed "$(lane_merged_result_batch_resume "v1 $T40 0 3 x 1:a,2:b" '2:b,1:a')" "resume: refused when the order changed"
eq none:member-gone-or-moved "$(lane_merged_result_batch_resume "v1 $T40 0 3 x 1:a,2:b" '1:a,2:c')" "resume: refused when a head moved"
eq none:unreadable "$(lane_merged_result_batch_resume "v2 $T40 0 3 x 1:a" '1:a')" "resume: an unknown version is unreadable"
eq none:unreadable "$(lane_merged_result_batch_resume "v1 $T40 3 3 x 1:a" '1:a')" "resume: hi must be above lo"
eq none:unreadable "$(lane_merged_result_batch_resume '' '1:a')" "resume: empty is unreadable"
eq 99 "$(lane_merged_result_share_room '' unanswered '' 3)" "share room: an unarmed base sets no limit"
eq 3 "$(lane_merged_result_share_room 1 healthy '' 3)" "share room: a green tip carries merges-per-verdict"
eq 2 "$(lane_merged_result_share_room 1 unanswered "2/3 on $T40" 3)" "share room: a shared answer carries what is left of it"
eq 1 "$(lane_merged_result_share_room 1 unanswered '' 3)" "share room: a tip vouched any other way promises one"
eq 1 "$(lane_merged_result_share_room 1 unanswered 'x/3 on y' 3)" "share room: an unreadable share is one"
eq go:2 "$(lane_merged_result_batch_segment 2 '2' 0 0)" "segment: the member that ends a checked prefix always goes"
eq go:4 "$(lane_merged_result_batch_segment 1 '4' 4 600)" "segment: a stretch the pass can finish goes"
eq stop:room-3-for-4 "$(lane_merged_result_batch_segment 1 '4' 3 600)" "segment: not enough merges left for the stretch"
eq stop:time-90s-for-3-more "$(lane_merged_result_batch_segment 1 '4' 4 90)" "segment: not enough time left for the stretch"
eq go:2 "$(lane_merged_result_batch_segment 2 '1 2 4' 1 0)" "segment: the nearest checked end counts"
eq stop:no-checked-end "$(lane_merged_result_batch_segment 3 '2' 9 600)" "segment: past every checked end nothing goes"

# The mechanics, on the same repository: main is D, E is unrelated to all.
g checkout -qb e "$BASE0"
printf 'e\n' >"$SRC/e.txt"
g add -A && g commit -qm 'E: unrelated'
PR_E="$(g rev-parse HEAD)"
g push -q -f "$REMOTE" "$PR_D:refs/heads/main" "$PR_E:refs/pull/5/head"
BW="$TMP/bwork"
mrc_stack "$BW" "$REMOTE" main "1:$PR_A" "3:$PR_C" "2:$PR_B" "5:$PR_E" 2>/dev/null
eq "1:$PR_A 2:$PR_B 5:$PR_E" "${MRC_B_IN[*]}" "stack: a member that conflicts on the stack is skipped, the rest stack in order"
eq "3:conflict" "${MRC_B_SKIP[*]}" "stack: the skipped member and why"
eq "$PR_D" "$MRC_TIP" "stack: on the live tip"
eq 3 "${#MRC_B_TREE[@]}" "stack: one tree per prefix"
bcheck() { local r; r="$(mrc_check_prefix "$BW" "$1" 30 img "${2:-$CHECK}" 2>/dev/null)"; printf '%s' "${r%% *}"; }
eq 1 "$(bcheck 3)" "batch: A+B+E together is red"
eq 0 "$(bcheck 1)" "batch: prefix A is green"
eq 1 "$(bcheck 2)" "batch: prefix A+B is red — B breaks it"
BFACTS='printf "%s|%s|%s|%s|%s|%s\n" "$MERGED_RESULT_BASE" "$MERGED_RESULT_TIP" "$MERGED_RESULT_HEAD" "$MERGED_RESULT_PR" "$MERGED_RESULT_PRS" "$MERGED_RESULT_HEADS"'
bcheck 2 "$BFACTS" >/dev/null
eq "$BASE0|$PR_D|${MRC_B_COMMIT[1]}|1,2|1 2|$PR_A $PR_B" "$(cat "$BW/out")" "batch facts: octopus fork, tip, stacked commit, every member"
bcheck 1 "$BFACTS" >/dev/null
eq "$BASE0|$PR_D|$PR_A|1|1|$PR_A" "$(cat "$BW/out")" "batch facts: a prefix of one is a single check's facts"
grep -q -- '-e MERGED_RESULT_PRS=1 2' "$FAKE_DOCKER_LOG" && ok || bad "a batch check hands MERGED_RESULT_PRS to the container"
grep -qE -- '--name merge-lane-mrc-[^ ]+-1-2-[0-9]+' "$FAKE_DOCKER_LOG" && ok || bad "a batch's container name has no comma"
eq 0 "$(find "$BW" -maxdepth 1 -name 'run.*' | wc -l | tr -d ' ')" "batch: every container directory is discarded"
mrc_stack "$BW" "$REMOTE" main "1:$PR_A" "5:$PR_B" 2>/dev/null
eq "1:$PR_A" "${MRC_B_IN[*]}" "stack: a head that is not the walk's is skipped"
eq "5:head-moved" "${MRC_B_SKIP[*]}" "stack: ...as head-moved"
rc=0
mrc_stack "$TMP/bwork2" "$TMP/nope.git" main "1:$PR_A" 2>/dev/null || rc=$?
eq 201 "$rc" "stack: an unreadable remote is unread"

# The driver's side, lifted from the real file and run on the same repository:
# the batch, its bisection, the time-fit deferral and its resumption, and the
# guard that lets the cleared members through in order. `gh` is a recorder.
bsim() {
  eval "$(sed -n '/^lane_merged_result_batch() {$/,/^}$/p' "$DRIVER")"
  eval "$(sed -n '/^lane_merged_result_update() {$/,/^}$/p' "$DRIVER")"
  eval "$(sed -n '/^lane_merged_result_out() {$/,/^}$/p' "$DRIVER")"
  eval "$(sed -n '/^lane_merged_result_guard() {$/,/^}$/p' "$DRIVER")"
  eval "$(sed -n '/^lane_merged_result_batch_advance() {$/,/^}$/p' "$DRIVER")"
  lane_comment_merged_result_once() { echo "comment #$1 $3 ahead=[${6:-}]" >>"$GH_LOG"; }
  gh() { echo "gh $*" >>"$GH_LOG"; [ -z "${GH_OUT:-}" ] || printf '%s\n' "$GH_OUT"; }
  LANE_STRICT=0 R=remote LANE_BASE=main GITHUB_SERVER_URL="$TMP" LANE_TMP="$(mktemp -d "$TMP/lt.XXXXXX")"
  LANE_STARTED="$(date -u +%s)" MERGED_RESULT_CHECK="$CHECK" MERGED_RESULT_IMAGE=img MERGED_RESULT_TIMEOUT=30
  MERGED_RESULT_MODE=enforce MERGED_RESULT_BATCH_MAX=4 MERGED_RESULT_STATE_FILE='' MERGED_RESULT_STATE_SAVED=''
  LANE_MRC_BATCH_ROOM=4 LANE_MRC_BATCH_ENDS='' LANE_MRC_BATCH_POS=0 LANE_MRC_BATCH_SEG_END=0 PASS_ACTED=0 PASS_BUDGET=600
  declare -gA LANE_MRC_DONE=() LANE_MRC_HELD=() LANE_MRC_BATCH_FACTS=()
  GH_LOG="$(mktemp "$TMP/gh.XXXXXX")" BLOG="$(mktemp "$TMP/blog.XXXXXX")"
}
bfail() { echo "  $*" >&2; exit 1; }

batch_bisects_to_the_breaking_member() { (
  bsim
  lane_merged_result_batch "1:$PR_A" "3:$PR_C" "2:$PR_B" "5:$PR_E" >"$BLOG" 2>&1
  grep -q "^lane: merged-result batch \[#1 #2 #5\] on ${PR_D:0:8} (fork ${BASE0:0:8}): rc=1 in [0-9]*s → update:behind(merged-result-red) (mode=enforce)$" "$BLOG" \
    || bfail "the whole stack is checked once, in the fixed shape: $(cat "$BLOG")"
  grep -q '^lane: merged-result batch: #3 skipped from the batch for this pass — conflict' "$BLOG" || bfail "the conflict is skipped, logged"
  grep -q '^lane: merged-result batch \[#1\] .*rc=0 ' "$BLOG" || bfail "prefix 1 is checked"
  grep -q '^lane: merged-result batch \[#1 #2\] .*rc=1 ' "$BLOG" || bfail "prefix 2 is checked"
  [ "$(grep -c '^lane: merged-result batch \[.* rc=' "$BLOG")" = 3 ] || bfail "three checks for a stack of three"
  [ "${LANE_MRC_BATCH_QUEUE[*]}" = "1:$PR_A" ] || bfail "only the green prefix is cleared: ${LANE_MRC_BATCH_QUEUE[*]}"
  [ "$LANE_MRC_BATCH_TIP" = "$PR_D" ] || bfail "the first member merges onto the stacked tip"
  grep -q "^gh api -X PUT repos/remote/pulls/2/update-branch -f expected_head_sha=$PR_B" "$GH_LOG" || bfail "the breaking member is updated"
  grep -q '^comment #2 update:behind(merged-result-red) ahead=\[#1\]' "$GH_LOG" || bfail "its comment names what was stacked ahead"
  grep -q 'pulls/5/\|pulls/1/' "$GH_LOG" && bfail "nobody else is touched"
  [ "${LANE_MRC_DONE[2:$PR_B]}" = 'update:behind(merged-result-red)' ] || bfail "the breaking head is not checked again this run"
  [ "${LANE_MRC_BATCH_FACTS[1:$PR_A]%% *}" = 0 ] || bfail "the last cleared member carries the green facts"
  exit 0
) }
batch_green_clears_all_in_order() { (
  bsim
  lane_merged_result_batch "1:$PR_A" "5:$PR_E" >"$BLOG" 2>&1
  [ "$(grep -c '^lane: merged-result batch \[.* rc=' "$BLOG")" = 1 ] || bfail "one check for a green batch: $(cat "$BLOG")"
  [ "${LANE_MRC_BATCH_QUEUE[*]}" = "1:$PR_A 5:$PR_E" ] || bfail "both cleared, in order"
  [ "${LANE_MRC_BATCH_FACTS[1:$PR_A]}" = 'b - -' ] || bfail "an intermediate member cannot vouch"
  read -r frc ftip _ <<<"${LANE_MRC_BATCH_FACTS[5:$PR_E]}"
  [ "$frc $ftip" = "0 $PR_D" ] || bfail "the last member vouches from the stacked tip"
  [ -s "$GH_LOG" ] && bfail "a green batch writes nothing: $(cat "$GH_LOG")"
  # The guard: in order, each onto the tip the member before it made.
  GH_OUT="$PR_D"
  lane_merged_result_guard 1 "$PR_A" >>"$BLOG" || bfail "the first member is let through"
  [ "$LANE_MRC_LAST" = "1 $PR_A b - -" ] || bfail "its vouch facts: $LANE_MRC_LAST"
  [ -z "$LANE_MRC_BATCH_TIP" ] || bfail "no tip is expected while its merge is in flight"
  GH_OUT="newtip1 $PR_D"
  lane_merged_result_batch_advance >>"$BLOG"
  [ "$LANE_MRC_BATCH_TIP" = newtip1 ] || bfail "a merge directly onto the cleared tip advances the batch"
  GH_OUT=newtip1
  lane_merged_result_guard 5 "$PR_E" >>"$BLOG" || bfail "the second member is let through onto the first's merge"
  [ "${#LANE_MRC_BATCH_QUEUE[@]}" = 0 ] || bfail "the queue is drained"
  exit 0
) }
batch_ends_on_a_foreign_tip_or_order() { (
  bsim
  MERGED_RESULT_CHECK=''   # past the batch, the guard's own path is `off` here
  LANE_MRC_BATCH_QUEUE=("1:a1" "2:b2") LANE_MRC_BATCH_TIP=t0
  GH_OUT=t0
  lane_merged_result_guard 3 c3 >>"$BLOG"
  [ "${#LANE_MRC_BATCH_QUEUE[@]}" = 2 ] || bfail "a candidate that is not a member leaves the batch alone"
  lane_merged_result_guard 2 b2 >>"$BLOG"
  [ "${#LANE_MRC_BATCH_QUEUE[@]}" = 0 ] || bfail "a member out of order ends the batch"
  grep -q '^lane: merged-result batch ended at #2' "$BLOG" || bfail "and says so"
  LANE_MRC_BATCH_QUEUE=("1:a1" "2:b2") LANE_MRC_BATCH_TIP=t0 GH_OUT=tX
  lane_merged_result_guard 1 a1 >>"$BLOG"
  [ "${#LANE_MRC_BATCH_QUEUE[@]}" = 0 ] || bfail "a tip the batch was not checked on ends it"
  LANE_MRC_BATCH_QUEUE=("2:b2") LANE_MRC_BATCH_PENDING="1:a1" LANE_MRC_BATCH_PREV=t0 GH_OUT="t9 t8"
  lane_merged_result_batch_advance >>"$BLOG"
  [ "${#LANE_MRC_BATCH_QUEUE[@]}" = 0 ] || bfail "a merge that did not land directly on the cleared tip ends it"
  exit 0
) }
batch_defers_then_resumes() { (
  bsim
  MERGED_RESULT_STATE_FILE="$TMP/state-$RANDOM"
  # The first check fits; after it (6s) the second does not.
  MERGED_RESULT_CHECK="sleep 6; $CHECK"
  MERGED_RESULT_CEILING=$((30 + MERGED_RESULT_FETCH_ALLOWANCE + MERGED_RESULT_KILL_GRACE + 5))
  lane_merged_result_batch "1:$PR_A" "2:$PR_B" "5:$PR_E" >"$BLOG" 2>&1
  [ "$(grep -c '^lane: merged-result batch \[.* rc=' "$BLOG")" = 1 ] || bfail "only one check fits: $(cat "$BLOG")"
  grep -q 'bisection deferred' "$BLOG" || bfail "the deferral is announced"
  [ "${#LANE_MRC_BATCH_QUEUE[@]}" = 0 ] || bfail "nothing is cleared on a red batch with no time to bisect"
  [ -s "$GH_LOG" ] && bfail "nobody is updated before the culprit is known"
  [ "$(cat "$MERGED_RESULT_STATE_FILE")" = "v1 $PR_D 0 3 update:behind(merged-result-red) 1:$PR_A,2:$PR_B,5:$PR_E" ] \
    || bfail "the state is saved: $(cat "$MERGED_RESULT_STATE_FILE")"
  # The next run: the same tip and heads, time enough.
  MERGED_RESULT_STATE_SAVED="$(cat "$MERGED_RESULT_STATE_FILE")"
  : >"$MERGED_RESULT_STATE_FILE"
  MERGED_RESULT_CEILING=720 MERGED_RESULT_CHECK="$CHECK" LANE_STARTED="$(date -u +%s)"
  lane_merged_result_batch "1:$PR_A" "2:$PR_B" "5:$PR_E" >"$BLOG" 2>&1
  grep -q 'resuming the bisection — prefix 0 green, prefix 3 red' "$BLOG" || bfail "resumed: $(cat "$BLOG")"
  grep -q '^lane: merged-result batch \[#1 #2 #5\] on .* (fork ' "$BLOG" && bfail "the whole stack is not checked again"
  [ "${LANE_MRC_BATCH_QUEUE[*]}" = "1:$PR_A" ] || bfail "the resumed bisection clears the green prefix"
  grep -q 'pulls/2/update-branch' "$GH_LOG" || bfail "and updates the breaking member"
  [ -s "$MERGED_RESULT_STATE_FILE" ] && bfail "a finished bisection leaves no state"
  exit 0
) }
# FINDING 2 (#1820 review): a member that does not end a checked prefix starts
# merging only when the pass can still reach the next checked end; otherwise
# the cleared prefix shrinks to the last checked end, where the base already is.
batch_budget_stops_mid_prefix() { (
  bsim
  lane_merged_result_batch "1:$PR_A" "5:$PR_E" >"$BLOG" 2>&1
  [ "$LANE_MRC_BATCH_ENDS" = 2 ] || bfail "a green whole stack is one checked end: '$LANE_MRC_BATCH_ENDS'"
  MERGED_RESULT_CHECK=''   # past the batch, the guard's own path is `off` here
  # The action allowance / base-health share cannot carry both: nothing merges.
  LANE_MRC_BATCH_ROOM=1 PASS_ACTED=0 PASS_BUDGET=600 GH_OUT="$PR_D"
  lane_merged_result_guard 1 "$PR_A" >"$BLOG" 2>&1
  grep -q 'shrunk to its last checked prefix (0 merged) — #1 .*(room-1-for-2)' "$BLOG" || bfail "room: $(cat "$BLOG")"
  grep -q 'cleared by this pass' "$BLOG" && bfail "the first member of an unfinishable stretch is not cleared"
  [ "${#LANE_MRC_BATCH_QUEUE[@]}" = 0 ] || bfail "the queue is emptied"
  # The deadline cannot carry the second merge: nothing merges either.
  LANE_MRC_BATCH_QUEUE=("1:$PR_A" "5:$PR_E") LANE_MRC_BATCH_TIP="$PR_D" LANE_MRC_BATCH_POS=0 LANE_MRC_BATCH_SEG_END=0
  LANE_MRC_BATCH_ROOM=4 PASS_BUDGET=$(($(date -u +%s) - LANE_STARTED + 20))
  lane_merged_result_guard 1 "$PR_A" >"$BLOG" 2>&1
  grep -q 'shrunk .*(time-' "$BLOG" || bfail "time: $(cat "$BLOG")"
  # Room and time for the stretch: the first goes, and the second is already
  # promised, so a spent allowance or deadline does not strand it.
  LANE_MRC_BATCH_QUEUE=("1:$PR_A" "5:$PR_E") LANE_MRC_BATCH_TIP="$PR_D" LANE_MRC_BATCH_POS=0 LANE_MRC_BATCH_SEG_END=0
  LANE_MRC_BATCH_ROOM=2 PASS_BUDGET=600
  lane_merged_result_guard 1 "$PR_A" >"$BLOG" 2>&1 || bfail "a stretch the pass can finish starts: $(cat "$BLOG")"
  GH_OUT="newtip1 $PR_D"
  lane_merged_result_batch_advance >>"$BLOG"
  PASS_ACTED=2 PASS_BUDGET=1 GH_OUT=newtip1
  lane_merged_result_guard 5 "$PR_E" >>"$BLOG" 2>&1
  grep -q '^lane: merged-result #5 .*cleared by this pass' "$BLOG" || bfail "the promised end goes: $(cat "$BLOG")"
  # Two checked ends, 1 and 3, and room for two: the first end merges, the
  # stretch to 3 needs two more and gets one, so the base stays on prefix 1.
  LANE_MRC_BATCH_QUEUE=("1:a1" "2:b2" "3:c3") LANE_MRC_BATCH_TIP=t0 LANE_MRC_BATCH_ENDS='1 3'
  LANE_MRC_BATCH_POS=0 LANE_MRC_BATCH_SEG_END=0 LANE_MRC_BATCH_ROOM=2 PASS_ACTED=0 PASS_BUDGET=600 GH_OUT=t0
  lane_merged_result_guard 1 a1 >"$BLOG" 2>&1
  GH_OUT="t1 t0"
  lane_merged_result_batch_advance >>"$BLOG"
  PASS_ACTED=1 GH_OUT=t1
  lane_merged_result_guard 2 b2 >>"$BLOG" 2>&1
  grep -q '^lane: merged-result #1 .*cleared by this pass' "$BLOG" || bfail "a checked end of one merges: $(cat "$BLOG")"
  grep -q 'shrunk to its last checked prefix (1 merged) — #2 .*(room-1-for-2)' "$BLOG" || bfail "the stretch to 3 is cut: $(cat "$BLOG")"
  grep -q 'batch ended at' "$BLOG" && bfail "a shrink is not reported as a foreign tip"
  exit 0
) }
batch_of_one_is_todays_check() { (
  bsim
  : >"$FAKE_DOCKER_LOG"
  lane_merged_result_batch "1:$PR_A" >"$BLOG" 2>&1
  MERGED_RESULT_BATCH_MAX=1
  lane_merged_result_batch "1:$PR_A" "5:$PR_E" >>"$BLOG" 2>&1
  [ -s "$BLOG" ] && bfail "a batch of one, or a max of 1, does nothing: $(cat "$BLOG")"
  [ -s "$FAKE_DOCKER_LOG" ] && bfail "and runs no container"
  [ "${#LANE_MRC_BATCH_QUEUE[@]}" = 0 ] || bfail "and clears nobody"
  exit 0
) }
for prop in batch_bisects_to_the_breaking_member batch_green_clears_all_in_order batch_ends_on_a_foreign_tip_or_order \
  batch_defers_then_resumes batch_budget_stops_mid_prefix batch_of_one_is_todays_check; do
  if out="$($prop 2>&1)"; then ok; else bad "$prop: $out"; fi
done
unset GH_TOKEN MERGED_RESULT_READ_TOKEN

# --- 3. wiring, on the text ------------------------------------------------------
# `|| true`: a `grep -q` downstream exits at its first match, and under
# pipefail the SIGPIPE this gets would read as the assertion failing.
code() { grep -v '^[[:space:]]*#' "$1" || true; }
# Read once; asserted with here-strings, so no `grep -q` ever ends a pipeline.
MOD_CODE="$(code "$MOD")"
DRIVER_CODE="$(code "$DRIVER")"
run_block="$(code "$MOD" | sed -n '/^  env -u GH_TOKEN -u MERGED_RESULT_READ_TOKEN -u LANE_RERUN_TOKEN \\$/,/--entrypoint/p')"
[ -n "$run_block" ] && ok || bad "the docker run block was not found — every check below would be vacuous"
run_args="$(printf '%s\n' "$run_block" | tail -n +2)"
envs="$(printf '%s\n' "$run_args" | grep -o -- '-e [A-Z_]*' | sort -u | tr '\n' ' ')"
eq "-e CI -e HOME -e MERGED_RESULT_BASE -e MERGED_RESULT_HEAD -e MERGED_RESULT_PR -e MERGED_RESULT_TIP -e MERGED_RESULT_TOOLS " "$envs" \
  "the container is handed the MERGED_RESULT_* facts, CI and HOME, and nothing else"
grep -qF -- 'local tools="$run/tools"' <<<"$MOD_CODE" && ok || bad "the scoped-set tools are copied inside the container's own directory, never a mount of the lane checkout"
for bad_flag in 'TOKEN' '--env-file' 'docker.sock' '--privileged' '--network host' '--pid=' '--pid ' '-v /' '--ipc' '--userns'; do
  if grep -qF -- "$bad_flag" <<<"$run_args"; then bad "the container must not get '$bad_flag'"; else ok; fi
done
mounts="$(printf '%s\n' "$run_args" | grep -o -- '-v "[^"]*"' | tr '\n' ' ')"
eq '-v "$run:$run" -v "$tools:$tools:ro" -v "$work/repo/.git/objects:$work/repo/.git/objects:ro" ' "$mounts" \
  "mounted: the container's own directory, the lane's tools and object store READ-ONLY; never the lane's repository"
grep -qF -- '>"$work/out"' <<<"$run_args" && ok || bad "the output is written by the host, outside every mount"
grep -qF -- '${alt_mounts[@]+"${alt_mounts[@]}"}' <<<"$run_args" && ok || bad "the git seed's alternates reach the container"
grep -qF -- 'alt_mounts+=(-v "$p:$p:ro")' <<<"$MOD_CODE" && ok || bad "the git seed's alternates are mounted read-only, never read-write"
grep -q 'run="$(mktemp -d "$work/run.XXXXXX")"' <<<"$MOD_CODE" && ok || bad "a fresh directory for every check"
code "$MOD" | grep -vF 'git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"' | grep -E '(^|[^_[:alnum:]])git ' \
  && bad "every host-side git call goes through mrc_git (no hooks, no token)" || ok
grep -qF 'env -u GH_TOKEN -u MERGED_RESULT_READ_TOKEN -u LANE_RERUN_TOKEN GIT_TERMINAL_PROMPT=0' <<<"$MOD_CODE" && ok \
  || bad "mrc_git drops every token from git's environment"
grep -qF 'git -c core.hooksPath=/dev/null -c core.fsmonitor=false' <<<"$MOD_CODE" && ok || bad "mrc_git disables hooks and fsmonitor"
grep -q 'filter=blob:none' <<<"$MOD_CODE" && bad "the fetch must be full: the container cannot lazy-fetch" || ok
grep -q 'timeout "$MERGED_RESULT_FETCH_ALLOWANCE"' <<<"$MOD_CODE" && ok || bad "the fetch is bounded by its allowance"
grep -q 'GIT_CONFIG_VALUE_0=' <<<"$MOD_CODE" && ok || bad "the read token reaches git through the environment"
grep -q 'extraheader=' <<<"$MOD_CODE" && bad "the read token must not be in git's argv" || ok
grep -qF 'echo "::stop-commands::$stop"' <<<"$DRIVER_CODE" && ok || bad "the pull request's output cannot issue workflow commands"
grep -qF 'chmod -R u+rwX "$LANE_TMP" 2>/dev/null || true; rm -rf "$LANE_TMP" 2>/dev/null || true' <<<"$DRIVER_CODE" && ok || bad "the exit trap cannot fail the run on a leftover (chmod and rm both guarded)"
grep -qF 'if [ -n "${LANE_MRC_DONE[$num:$sha]:-}" ]; then' <<<"$DRIVER_CODE" && ok || bad "a red head is not re-checked in the same run"

grep -q 'if \[ -n "\${mrc_cmd//\[\[:space:\]\]/}" \]; then' <<<"$DRIVER_CODE" && ok \
  || bad "the driver gates the guard on the command being declared"
grep -q 'lane_merged_result_guard "\$action_num" "\$action_sha" || mrc_rc=\$?' <<<"$DRIVER_CODE" && ok \
  || bad "the guard runs in the merge arm"
# It runs BEFORE the fresh pre-merge read (a label or draft change made while
# it ran must still be seen), which runs before the numbered hold and the call.
order="$(code "$DRIVER" | grep -n -e 'lane_merged_result_guard "\$action_num"' -e 'local fresh=() premerge' \
  -e 'lane_numbered_guard "\$action_num"' -e 'repos/\$R/pulls/\$action_num/merge"' | cut -d: -f1 | tr '\n' ' ')"
read -r o1 o2 o3 o4 <<<"$order"
if [ -n "${o4:-}" ] && [ "$o1" -lt "$o2" ] && [ "$o2" -lt "$o3" ] && [ "$o3" -lt "$o4" ]; then ok; else bad "order: merged-result, fresh read, numbered hold, merge call (got lines '$order')"; fi
grep -q 'update-branch' <<<"$DRIVER_CODE" && ok || bad "red becomes an update"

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
sed -n '/^      merged-result-check:/,/^      priority-label-prefix:/p' "$CALLEE" | grep -c '\${{' >/dev/null \
  && bad "an input description holds \${{ }}" || ok
grep -q '^### The merged-result check' "$DOC" && ok || bad "docs/merge-lane.md documents the check"

# --- 4. the vouch and the passthrough ------------------------------------------
# `merged-result-vouch-max` and `merged-result-env-passthrough`. Each property is
# a function of <module> <driver> that exits 0 when it holds, so the same
# function is run on the real files and on deliberately broken copies below: an
# assertion a mutant still passes is one a sibling arm satisfies, not this one.
#
# The driver's side is lifted from the real file: `lane_base_is_vouched` and
# `lane_merged_result_vouch_after_merge`, with the base-health read, the clock
# and `gh` stubbed. A tip is "answered" by setting VERDICT[<sha>].

# vsim <module> <driver> — load the pure functions and the lifted driver ones.
vsim() {
  # shellcheck source=/dev/null
  source "$1"
  eval "$(sed -n '/^lane_base_is_vouched() {$/,/^}$/p' "$2")"
  eval "$(sed -n '/^lane_merged_result_vouch_after_merge() {$/,/^}$/p' "$2")"
  declare -F lane_base_is_vouched >/dev/null && declare -F lane_merged_result_vouch_after_merge >/dev/null || exit 9
  R=owner/repo LANE_BASE=main LANE_BASE_ARMED=1 LANE_BASE_JUST_READ='' LANE_CLOCK_CLEARS_AT=''
  BASE_HEALTH_MAX_STALENESS=0 BASE_HEALTH_GRACE=900 LANE_MERGED_THIS_RUN=1 LANE_MRC_LAST=''
  MERGED_RESULT_MODE=enforce MERGED_RESULT_VOUCH_MAX=2
  declare -gA LANE_TIP_DEPTH=() VERDICT=()
  lane_base_is_broken() { LANE_BASE_VERDICT="${VERDICT[$1]:-unanswered}"; }
  lane_clock_earliest() { echo "$2"; }
  gh() { printf '%s\n' "$GH_NEXT"; }
  NOW_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  VLOG="$(mktemp "$TMP/vlog.XXXXXX")"
}
# vmerge <num> <sha> <rc> <ran-tip> <ran-tree> <new-tip> <new-tree> — the guard
# ran (or not, rc ''), the merge landed, GitHub reports <new-tip> <new-tree>.
vmerge() {
  if [ -n "$3" ]; then LANE_MRC_LAST="$1 $2 $3 $4 $5"; else LANE_MRC_LAST=''; fi
  GH_NEXT="$6 $7"
  lane_merged_result_vouch_after_merge "$1" "$2" >>"$VLOG"
}
# vwaits <tip> — 0 when the gate would WAIT on <tip> (today's behaviour).
vwaits() { ! lane_base_is_vouched "$1" "$NOW_AT" >>"$VLOG"; }
vfail() { echo "  $*" >&2; exit 1; }

vouch_decisions() { (
  # shellcheck source=/dev/null
  source "$1"
  d() { local want="$1" why="$2"; shift 2; local got; got="$(lane_merged_result_vouch "$@")"; [ "$got" = "$want" ] || vfail "$why: want '$want', got '$got'"; }
  d off "max 0 is off" 0 enforce 0 t0 0 tr t1 tr
  d off "max empty is off" '' enforce 0 t0 0 tr t1 tr
  d vouch:1 "green on a green tip, same tree" 2 enforce 0 t0 0 tr t1 tr
  d vouch:2 "green on a vouched tip" 2 enforce 0 t1 1 tr t2 tr
  [ "$(lane_merged_result_vouch_max '')" = 0 ] || vfail "empty max is 0"
  [ "$(lane_merged_result_vouch_max 'two')" = 0 ] || vfail "malformed max is 0"
  [ "$(lane_merged_result_vouch_max '08')" = 8 ] || vfail "a leading zero is decimal"
  [ "$(lane_merged_result_vouch_max '999')" = 50 ] || vfail "max capped at 50"
) }
vouch_refuses_a_full_chain() { ( source "$1"
  [ "$(lane_merged_result_vouch 2 enforce 0 t2 2 tr t3 tr)" = no:chain-full ] || vfail "depth 2 of 2 must not vouch a third"
) }
vouch_refuses_a_tree_mismatch() { ( source "$1"
  [ "$(lane_merged_result_vouch 2 enforce 0 t0 0 tr t1 other)" = no:tree-mismatch ] || vfail "a different tree must not vouch"
  [ "$(lane_merged_result_vouch 2 enforce 0 t0 0 tr t0 tr)" = no:tip-unmoved ] || vfail "an unmoved (stale) tip must not vouch"
  [ "$(lane_merged_result_vouch 2 enforce 0 t0 0 tr '' '')" = no:tip-unread ] || vfail "an unread tip must not vouch"
) }
vouch_refuses_a_red_check() { ( source "$1"
  for rc in 1 124 137 200 201; do
    [ "$(lane_merged_result_vouch 2 enforce "$rc" t0 0 tr t1 tr)" = no:check-not-green ] || vfail "rc=$rc must not vouch"
  done
) }
vouch_refuses_report_mode() { ( source "$1"
  [ "$(lane_merged_result_vouch 2 report 0 t0 0 tr t1 tr)" = no:report-mode ] || vfail "report mode must not vouch"
) }
vouch_refuses_an_unchecked_candidate() { ( source "$1"
  [ "$(lane_merged_result_vouch 2 enforce '' t0 0 tr t1 tr)" = no:not-checked ] || vfail "a skipped check must not vouch"
  [ "$(lane_merged_result_vouch 2 enforce 3 t0 0 tr t1 tr)" = no:not-checked ] || vfail "not behind (3) must not vouch"
  [ "$(lane_merged_result_vouch 2 enforce 0 t0 '' tr t1 tr)" = no:ran-on-an-unvouched-tip ] || vfail "a check on an unvouched tip must not vouch"
) }

# THE MAIN FLOW: with max 2, two vouched merges chain with no base-health
# answer, the third is not vouched and the gate waits, exactly as today.
vouch_chain_merges_n_then_waits() { (
  vsim "$1" "$2"
  VERDICT[aaaa0000]=healthy
  lane_base_is_vouched aaaa0000 "$NOW_AT" >>"$VLOG" || vfail "a green tip is vouched"
  vmerge 11 h11 0 aaaa0000 tree1 aaaa1111 tree1
  grep -qx 'lane: vouched aaaa1111 by merged-result #11 (chain 1/2)' "$VLOG" || vfail "first merge logs its vouch: $(cat "$VLOG")"
  vwaits aaaa1111 && vfail "a vouched tip must not wait"
  vmerge 12 h12 0 aaaa1111 tree2 aaaa2222 tree2
  grep -qx 'lane: vouched aaaa2222 by merged-result #12 (chain 2/2)' "$VLOG" || vfail "second merge chains"
  vwaits aaaa2222 && vfail "the second vouched tip must not wait"
  vmerge 13 h13 0 aaaa2222 tree3 aaaa3333 tree3
  grep -qx 'lane: no vouch by merged-result #13 for aaaa3333 — chain-full (chain 2/2)' "$VLOG" || vfail "third is refused, with the reason: $(tail -n1 "$VLOG")"
  vwaits aaaa3333 || vfail "past the cap the gate waits for a real answer"
  # A real green answer restarts the chain.
  VERDICT[aaaa3333]=healthy
  lane_base_is_vouched aaaa3333 "$NOW_AT" >>"$VLOG" || vfail "the answered tip is green"
  vmerge 14 h14 0 aaaa3333 tree4 aaaa4444 tree4
  grep -qx 'lane: vouched aaaa4444 by merged-result #14 (chain 1/2)' "$VLOG" || vfail "a green answer restarts the chain at 1"
  exit 0
) }
# Off: the same merges vouch nothing and every new tip waits.
vouch_off_changes_nothing() { (
  vsim "$1" "$2"
  MERGED_RESULT_VOUCH_MAX="$(lane_merged_result_vouch_max '')"
  VERDICT[bbbb0000]=healthy
  lane_base_is_vouched bbbb0000 "$NOW_AT" >>"$VLOG" || vfail "a green tip is vouched"
  [ "${#LANE_TIP_DEPTH[@]}" = 0 ] || vfail "off writes no chain state"
  vmerge 21 h21 0 bbbb0000 tree1 bbbb1111 tree1
  vwaits bbbb1111 || vfail "off: the new tip waits"
  grep -q 'vouched' "$VLOG" && vfail "off: nothing is vouched"
  exit 0
) }
vouch_tree_mismatch_waits() { (
  vsim "$1" "$2"
  VERDICT[cccc0000]=healthy
  lane_base_is_vouched cccc0000 "$NOW_AT" >>"$VLOG" || true
  vmerge 31 h31 0 cccc0000 tree1 cccc1111 tree-github
  grep -qx 'lane: no vouch by merged-result #31 for cccc1111 — tree-mismatch (chain 0/2)' "$VLOG" || vfail "mismatch logged: $(tail -n1 "$VLOG")"
  vwaits cccc1111 || vfail "a tree mismatch waits"
  exit 0
) }
vouch_red_check_waits() { (
  vsim "$1" "$2"
  VERDICT[dddd0000]=healthy
  lane_base_is_vouched dddd0000 "$NOW_AT" >>"$VLOG" || true
  vmerge 41 h41 1 dddd0000 tree1 dddd1111 tree1
  vwaits dddd1111 || vfail "a red check (merged anyway) waits"
  exit 0
) }
vouch_report_mode_waits() { (
  vsim "$1" "$2"
  MERGED_RESULT_MODE=report
  VERDICT[eeee0000]=healthy
  lane_base_is_vouched eeee0000 "$NOW_AT" >>"$VLOG" || true
  vmerge 51 h51 0 eeee0000 tree1 eeee1111 tree1
  vwaits eeee1111 || vfail "report mode waits"
  exit 0
) }
# The facts are this candidate's or nothing: a check that ran for another pull
# request (or another head of this one) does not vouch for this merge.
vouch_only_for_the_checked_candidate() { (
  vsim "$1" "$2"
  VERDICT[ffff0000]=healthy
  lane_base_is_vouched ffff0000 "$NOW_AT" >>"$VLOG" || true
  LANE_MRC_LAST='61 h61 0 ffff0000 tree1'
  GH_NEXT='ffff1111 tree1'
  lane_merged_result_vouch_after_merge 62 h62 >>"$VLOG"
  vwaits ffff1111 || vfail "another candidate's check does not vouch"
  exit 0
) }
# A check on a tip that rode the grace clock (never answered) does not vouch.
vouch_needs_a_vouched_tip() { (
  vsim "$1" "$2"
  vmerge 71 h71 0 gggg0000 tree1 gggg1111 tree1
  vwaits gggg1111 || vfail "a check on an unvouched tip does not vouch"
  exit 0
) }
# A vouched tip that answers RED halts, exactly as today.
vouched_tip_red_halts() { (
  vsim "$1" "$2"
  VERDICT[hhhh0000]=healthy
  lane_base_is_vouched hhhh0000 "$NOW_AT" >>"$VLOG" || true
  vmerge 81 h81 0 hhhh0000 tree1 hhhh1111 tree1
  [ "${LANE_TIP_DEPTH[hhhh1111]:-}" = 1 ] || vfail "precondition: the tip is vouched"
  VERDICT[hhhh1111]=broken
  vwaits hhhh1111 || vfail "a vouched tip that answers red halts"
  exit 0
) }

passthrough_refuses_the_lanes_tokens() { (
  # shellcheck source=/dev/null
  source "$1"
  export GH_TOKEN=app-tok GITHUB_TOKEN=job-tok ALIAS=app-tok TURBO_TOKEN=cache-tok TURBO_API=http://gw:8082
  out="$(lane_merged_result_passthrough 'GH_TOKEN GITHUB_TOKEN ACTIONS_RUNTIME_TOKEN ACTIONS_ID_TOKEN_REQUEST_TOKEN MERGED_RESULT_READ_TOKEN MERGED_RESULT_TIP LANE_RERUN_TOKEN RUNNER_TEMP GH_DOWNLOAD_TOKEN CI HOME PATH ALIAS bad-name * TURBO_TOKEN,TURBO_TOKEN
TURBO_API' 2>"$TMP/pt.err" | tr '\n' ' ')"
  [ "$out" = "TURBO_TOKEN TURBO_API " ] || vfail "only the listed cache names pass, once each: got '$out'"
  [ "$(grep -c refusing "$TMP/pt.err")" = 15 ] || vfail "one refusal line per refused name: $(cat "$TMP/pt.err")"
  grep -q "refusing 'ALIAS' — its value is GH_TOKEN" "$TMP/pt.err" || vfail "a token under another name is refused by value"
  [ -z "$(lane_merged_result_passthrough '')" ] || vfail "empty hands nothing"
) }
passthrough_forwards_only_listed() { (
  # shellcheck source=/dev/null
  source "$1"
  export TURBO_API=http://gw:8082 OTHER_SECRET=nope GH_TOKEN=app-token-must-not-leak
  MERGED_RESULT_ENV_PASS=(TURBO_API)
  : >"$FAKE_DOCKER_LOG"
  mrc_check "$TMP/work-pt" "$REMOTE" main 2 "$PR_B" 30 img 'printf "%s %s %s" "${TURBO_API:-none}" "${OTHER_SECRET:-none}" "${GH_TOKEN:-none}"' >/dev/null 2>&1
  [ "$(cat "$TMP/work-pt/out")" = "http://gw:8082 none none" ] || vfail "forwarded: the listed name only, got '$(cat "$TMP/work-pt/out")'"
  grep -q -- '^run .*-e TURBO_API ' "$FAKE_DOCKER_LOG" || vfail "handed as -e NAME"
  grep -q 'gw:8082' "$FAKE_DOCKER_LOG" && vfail "the value must never be in docker's argv"
  exit 0
) }
# The tree the check ran on is reported, and it is the merged tree itself.
check_reports_its_tree() { (
  # shellcheck source=/dev/null
  source "$1"
  res="$(mrc_check "$TMP/work-tree" "$REMOTE" main 2 "$PR_B" 30 img 'true' 2>/dev/null)"
  read -r _ _ tip _ tree <<<"$res"
  want="$(git -C "$SRC" merge-tree --write-tree "$tip" "$PR_B" 2>/dev/null)"
  want="${want%%$'\n'*}"
  [ -n "$tree" ] && [ "$tree" != - ] && [ "$tree" = "$want" ] || vfail "reported tree '$tree', the merge of tip and head is '$want'"
) }

VOUCH_PROPS=(vouch_decisions vouch_refuses_a_full_chain vouch_refuses_a_tree_mismatch vouch_refuses_a_red_check
  vouch_refuses_report_mode vouch_refuses_an_unchecked_candidate vouch_chain_merges_n_then_waits vouch_off_changes_nothing
  vouch_tree_mismatch_waits vouch_red_check_waits vouch_report_mode_waits vouch_only_for_the_checked_candidate
  vouch_needs_a_vouched_tip vouched_tip_red_halts passthrough_refuses_the_lanes_tokens passthrough_forwards_only_listed
  check_reports_its_tree)
for prop in "${VOUCH_PROPS[@]}"; do
  if "$prop" "$MOD" "$DRIVER"; then ok; else bad "$prop holds on the real files"; fi
done

# Mutations: each breaks ONE rule; the property named must catch it.
vmutate() { # <description> <mod|driver> <sed-expression> <property>
  local m="$TMP/mut" target
  rm -rf "$m" && mkdir -p "$m" && cp "$MOD" "$m/mod.sh" && cp "$DRIVER" "$m/driver.sh"
  target="$m/$2.sh"
  sed -i "$3" "$target"
  if cmp -s "$target" "$( [ "$2" = mod ] && echo "$MOD" || echo "$DRIVER")"; then
    bad "mutation did not apply, so it proves nothing: $1"
    return
  fi
  if "$4" "$m/mod.sh" "$m/driver.sh" 2>/dev/null; then bad "mutation survived — $4 does not catch: $1"; else ok; fi
}
vmutate "max 0 is no longer off" mod 's@\[ "\$max" -gt 0 \] || { echo off@[ "$max" -ge 0 ] || { echo off@' vouch_decisions
vmutate "the chain cap is dropped" mod 's@\[ "\$((depth + 1))" -le "\$max" \]@true@' vouch_refuses_a_full_chain
vmutate "the chain cap is dropped (driver flow)" mod 's@\[ "\$((depth + 1))" -le "\$max" \]@true@' vouch_chain_merges_n_then_waits
vmutate "the tree comparison is dropped" mod 's@\[ "\$new_tree" = "\$tree" \] || { echo no:tree-mismatch; return 0; }@:@' vouch_refuses_a_tree_mismatch
vmutate "the tree comparison is dropped (driver flow)" mod 's@\[ "\$new_tree" = "\$tree" \] || { echo no:tree-mismatch; return 0; }@:@' vouch_tree_mismatch_waits
vmutate "an unmoved tip vouches" mod 's@\[ "\$new" != "\$tip" \] || { echo no:tip-unmoved; return 0; }@:@' vouch_refuses_a_tree_mismatch
vmutate "a red check vouches" mod 's@\*) echo no:check-not-green; return 0 ;;@*) ;;@' vouch_refuses_a_red_check
vmutate "a red check vouches (driver flow)" mod 's@\*) echo no:check-not-green; return 0 ;;@*) ;;@' vouch_red_check_waits
vmutate "report mode vouches" mod 's@\[ "\$mode" = enforce \] || { echo no:report-mode; return 0; }@:@' vouch_refuses_report_mode
vmutate "report mode vouches (driver flow)" mod 's@\[ "\$mode" = enforce \] || { echo no:report-mode; return 0; }@:@' vouch_report_mode_waits
vmutate "a skipped check vouches" mod "s@'' | 3) echo no:not-checked; return 0 ;;@'' | 3) ;;@" vouch_refuses_an_unchecked_candidate
vmutate "an unvouched tip's check vouches" mod 's@\[\[ "\$depth" =~ ^\[0-9\]+\$ \]\] || { echo no:ran-on-an-unvouched-tip; return 0; }@depth=${depth:-0}@' vouch_needs_a_vouched_tip
vmutate "another candidate's facts vouch" driver 's@if \[ "\$f_num" != "\$num" \] || \[ "\$f_sha" != "\$sha" \]; then rc=.. tip=.. tree=..; fi@:@' vouch_only_for_the_checked_candidate
vmutate "the vouch is not recorded" driver 's@      LANE_TIP_DEPTH\[\$new\]="\${decision#vouch:}"@      :@' vouch_chain_merges_n_then_waits
vmutate "the gate ignores the vouch" driver 's@\[ "\${LANE_TIP_DEPTH\[\$sha\]:-0}" -gt 0 \]@false@' vouch_chain_merges_n_then_waits
vmutate "a green answer does not start a chain" driver 's@then LANE_TIP_DEPTH\[\$sha\]=0; fi@then :; fi@' vouch_chain_merges_n_then_waits
vmutate "chain state is written with the input off" driver 's@if \[ "\${MERGED_RESULT_VOUCH_MAX:-0}" -gt 0 \]; then LANE_TIP_DEPTH@if true; then LANE_TIP_DEPTH@' vouch_off_changes_nothing
vmutate "a vouched tip that answers red does not halt" driver "s@^  if \[ \"\$LANE_BASE_VERDICT\" = 'broken' \]; then\$@  if false; then@" vouched_tip_red_halts
vmutate "a token under another name passes" mod 's@\[ "\$val" = "\${!held}" \]@false@' passthrough_refuses_the_lanes_tokens
vmutate "ACTIONS_ names pass" mod 's@GITHUB_\* | ACTIONS_\* | @GITHUB_* | @' passthrough_refuses_the_lanes_tokens
vmutate "the listed names are not forwarded" mod 's|^    \${pass\[@\]+"\${pass\[@\]}"} \\$|    \\|' passthrough_forwards_only_listed
vmutate "the value goes into argv" mod 's@pass+=(-e "\$p")@pass+=(-e "$p=${!p}")@' passthrough_forwards_only_listed
vmutate "the tree is not reported" mod 's@ \${MRC_TREE:--}"$@"@' check_reports_its_tree

# Wiring: the callee declares and passes both inputs; the merge arm asks for a
# vouch only after the merge landed, and only with the input above 0.
for input in merged-result-vouch-max merged-result-env-passthrough; do
  grep -q "^      $input:" "$CALLEE" && ok || bad "callee declares input $input"
done
for pair in 'MERGED_RESULT_VOUCH_MAX: ${{ inputs.merged-result-vouch-max }}' \
  'MERGED_RESULT_ENV_PASSTHROUGH: ${{ inputs.merged-result-env-passthrough }}'; do
  grep -qF "$pair" "$CALLEE" && ok || bad "callee passes $pair"
done
vouch_input="$(sed -n '/^      merged-result-vouch-max:/,/^        type: string/p' "$CALLEE")"
grep -q "default: '0'" <<<"$vouch_input" && ok || bad "merged-result-vouch-max defaults to 0 (off)"
order="$(code "$DRIVER" | grep -n -e '^        LANE_MERGED_THIS_RUN=1$' -e '^          lane_merged_result_vouch_after_merge "\$action_num" "\$action_sha"$' | cut -d: -f1 | tr '\n' ' ')"
read -r o1 o2 <<<"$order"
if [ -n "${o2:-}" ] && [ "$o1" -lt "$o2" ]; then ok; else bad "the vouch is asked for after the merge landed (got lines '$order')"; fi
grep -qF 'if [ "${MERGED_RESULT_VOUCH_MAX:-0}" -gt 0 ]; then' <<<"$DRIVER_CODE" && ok || bad "the merge arm gates the vouch on the input"
grep -q '^### A green check vouches for the tip it creates' "$DOC" && ok || bad "docs/merge-lane.md documents the vouch"

# Batches: the vouch refuses an intermediate member; the callee declares the
# input (default 1, opt-in), passes it and the state file, and keeps the state in the
# Actions cache only when a check is declared; the driver checks the batch
# before the action loop, and only off a strict base.
eq no:batch-member-not-last "$( (source "$MOD"; lane_merged_result_vouch 2 enforce b t0 0 tr t1 tr) )" "a batch member ahead of the last cannot vouch"
grep -q '^      merged-result-batch-max:' "$CALLEE" && ok || bad "callee declares merged-result-batch-max"
batch_input="$(sed -n '/^      merged-result-batch-max:/,/^        type: string/p' "$CALLEE")"
grep -q "default: '1'" <<<"$batch_input" && ok || bad "merged-result-batch-max defaults to 1 (opt-in)"
grep -qF 'MERGED_RESULT_BATCH_MAX: ${{ inputs.merged-result-batch-max }}' "$CALLEE" && ok || bad "callee passes MERGED_RESULT_BATCH_MAX"
grep -qF "MERGED_RESULT_STATE_FILE: \${{ inputs.merged-result-check != '' &&" "$CALLEE" && ok || bad "callee passes the state file only with a check declared"
[ "$(grep -c "uses: actions/cache/\(restore\|save\)@[0-9a-f]\{40\} # v" "$CALLEE")" = 2 ] && ok || bad "the bisection state is restored and saved by pinned cache actions"
[ "$(grep -c "if: .*inputs.merged-result-check != ''" "$CALLEE")" -ge 2 ] && ok || bad "the cache steps run only with a check declared"
grep -qF "hashFiles('.merge-lane-state/merged-result-bisect') != ''" "$CALLEE" && ok || bad "the state is saved only when a file was left"
grep -qF '    lane_merged_result_batch ${mrc_members[@]+"${mrc_members[@]}"}' <<<"$DRIVER_CODE" && ok || bad "the driver checks the batch"
grep -qF '[ "$MERGED_RESULT_BATCH_MAX" -gt 1 ] && [ "$LANE_STRICT" = 0 ]' <<<"$DRIVER_CODE" && ok || bad "the batch runs only with a max above 1, off a strict base"
order="$(code "$DRIVER" | grep -n -e '^    lane_merged_result_batch \${mrc_members' -e '^  PASS_ACTED=0$' | cut -d: -f1 | tr '\n' ' ')"
read -r o1 o2 <<<"$order"
if [ -n "${o2:-}" ] && [ "$o1" -lt "$o2" ]; then ok; else bad "the batch is checked before the first action (got lines '$order')"; fi
grep -q '^### Checking a batch' "$DOC" && ok || bad "docs/merge-lane.md documents batches"

if [ "$FAIL" -gt 0 ]; then
  echo "merge-lane-merged-result: $FAIL failed, $PASS passed"
  exit 1
fi
echo "merge-lane-merged-result: $PASS cases pass"
