#!/usr/bin/env bash
# Self-test for the RETIREMENT of the git object seed (#1859, retired by #1876).
#
# The seed shipped a ONE-commit pack that every slot borrowed through
# GIT_ALTERNATE_OBJECT_DIRECTORIES. A borrowing repository never reads an
# alternate's `shallow` file, so a depth-limited fetch's connectivity check
# walked the seed commit's missing parents and failed every checkout once main
# was two commits past the seed. The old self-test passed only because it
# fetched the seed's DIRECT CHILD at --depth=2.
#
# Three layers:
#   1. WHY. A real shallow seed, many commits behind, lent as an alternate to a
#      fresh repository that fetches at --depth=1 — what actions/checkout does.
#      It must fail the way production failed. If git ever stops failing here,
#      this case says so; the retirement's reason is then worth re-reading, not
#      the seed worth restoring as it was.
#   2. BEHAVIOUR. The host's real snapshot move loop and CACHE_DIRS are lifted
#      out of host-startup.sh and run against a staging tree that still carries
#      `git-seed/`: it never reaches the cache master and is deleted with the
#      staging tree, while a real tool cache beside it is moved in.
#   3. WIRING, on the code (comments stripped): nothing on the host can build a
#      seed or emit GIT_ALTERNATE_OBJECT_DIRECTORIES, the publisher cannot stage
#      one, and the `ci_cache_git_seed` series is gone everywhere.

# shellcheck disable=SC2016,SC2015

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$HERE/../.."
SCRIPT="$ROOT/modules/ci-runner-host-pool/scripts/host-startup.sh"
WINPS="$ROOT/modules/ci-runner-host-pool/scripts/windows-host-startup.ps1"
OUTPUTS="$ROOT/modules/ci-runner-host-pool/outputs.tf"
ALERTS="$HERE/ensure-alert-policies.sh"
PUBSH="$HERE/publish-cache-snapshot.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; }

for f in "$SCRIPT" "$WINPS" "$OUTPUTS" "$ALERTS" "$PUBSH"; do
  [ -f "$f" ] || { echo "FAIL: missing $f"; exit 1; }
done

TMP=$(mktemp -d) || { echo "FAIL: mktemp"; exit 1; }
[ -d "$TMP" ] || { echo "FAIL: mktemp gave no directory"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

export HOME="$TMP/home"
mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1
git config --global init.defaultBranch main
git config --global user.name selftest
git config --global user.email selftest@invalid
git config --global core.autocrlf false

# --- 1. why: a shallow alternate breaks a depth-1 fetch -------------------------
UP="$TMP/upstream"
git init -q "$UP"
for i in 1 2 3 4 5; do
  printf '%s\n' "$i" >"$UP/f$i"; git -C "$UP" add "f$i"; git -C "$UP" commit -qm "c$i"
done
SEED_SHA=$(git -C "$UP" rev-parse HEAD~3)   # main is three commits past the seed
NEW_SHA=$(git -C "$UP" rev-parse HEAD)

# Exactly as the retired git_seed_build made it: one commit's objects, `shallow`.
SEED="$TMP/seed"
git init -q --bare --template= "$SEED"
git -C "$UP" rev-list --objects --no-walk "$SEED_SHA" | git -C "$UP" pack-objects -q --stdout \
  | git -C "$SEED" index-pack --stdin >/dev/null
printf '%s\n' "$SEED_SHA" >"$SEED/shallow"
git -C "$SEED" update-ref refs/heads/main "$SEED_SHA"

DST="$TMP/borrower"
git init -q "$DST"
if GIT_ALTERNATE_OBJECT_DIRECTORIES="$SEED/objects" \
   git -C "$DST" fetch -q --depth=1 "file://$UP" "$NEW_SHA" >"$TMP/fetch.out" 2>&1; then
  bad "a depth-1 fetch through a shallow seed three commits behind succeeded — git changed; re-read #1876 before reviving anything"
else
  grep -qE 'Failed to traverse parents|did not send all necessary objects|Could not read' "$TMP/fetch.out" && ok \
    || bad "a depth-1 fetch through a shallow seed failed, but not the way #1876 recorded: $(tr '\n' ' ' <"$TMP/fetch.out")"
fi
# The control: the same fetch with no alternate is fine, so the seed is the cause.
DST2="$TMP/plain"
git init -q "$DST2"
git -C "$DST2" fetch -q --depth=1 "file://$UP" "$NEW_SHA" >/dev/null 2>&1 && ok \
  || bad "control: a plain depth-1 fetch failed, so case 1 proves nothing"

# --- 2. behaviour: the real move loop drops a shipped git-seed/ -----------------
# The host's own CACHE_DIRS line and its own loop, from `local d took=0 n=0` up to
# and including the line that removes the staging tree.
dirs_line=$(grep -m1 -E '^CACHE_DIRS=\(' "$SCRIPT")
loop=$(awk '/^  local d took=0 n=0$/ { on = 1 }
            on { print }
            on && /^  rm -rf "\$CACHE_STAGE"$/ { exit }' "$SCRIPT")
case "$loop" in
  *'for d in "${CACHE_DIRS[@]}"; do'*'rm -rf "$CACHE_STAGE"') ok ;;
  *) bad "the snapshot move loop was not found in host-startup.sh"; loop="" ;;
esac

if [ -n "$loop" ] && [ -n "$dirs_line" ]; then
  CACHE_MASTER="$TMP/opt/ci-cache"
  CACHE_STAGE="$TMP/opt/.ci-cache-incoming"
  mkdir -p "$CACHE_MASTER/npm" "$CACHE_STAGE/npm" "$CACHE_STAGE/git-seed"
  printf 'old\n' >"$CACHE_MASTER/npm/baked"
  printf 'new\n' >"$CACHE_STAGE/npm/shipped"
  printf '%s\n' "$SEED_SHA" >"$CACHE_STAGE/git-seed/seed.ref"
  : >"$CACHE_STAGE/git-seed/seed.pack"
  eval "$dirs_line"
  eval "move_snapshot() { $loop
  }"
  move_snapshot >/dev/null 2>&1
  [ ! -e "$CACHE_MASTER/git-seed" ] && ok || bad "a shipped git-seed/ reached the cache master"
  [ ! -e "$CACHE_STAGE" ] && ok || bad "the staging tree (and the git-seed/ in it) is deleted"
  [ -f "$CACHE_MASTER/npm/shipped" ] && [ ! -e "$CACHE_MASTER/npm/baked" ] && ok \
    || bad "control: the snapshot's npm cache replaced the baked one"
fi

# --- 3. wiring ------------------------------------------------------------------
code_of() { grep -vE '^[[:space:]]*#' "$1"; }
HOST_CODE=$(code_of "$SCRIPT")
PUB_CODE=$(code_of "$PUBSH")

grep -qF 'GIT_ALTERNATE_OBJECT_DIRECTORIES' <<<"$HOST_CODE" \
  && bad "host-startup.sh code names GIT_ALTERNATE_OBJECT_DIRECTORIES — no slot may borrow a seed" || ok
grep -qE 'ci-git-seed|git_seed|GIT_SEED|SEED_ENV' <<<"$HOST_CODE" \
  && bad "host-startup.sh still builds, installs or exports a git seed" || ok
for f in "$SCRIPT" "$PUBSH"; do
  dirs=$(grep -m1 -E '^CACHE_DIRS=\(' "$f")
  case " $dirs " in
    *git-seed*) bad "$(basename "$f"): git-seed is back in CACHE_DIRS ('$dirs')" ;;
    *'CACHE_DIRS=('*) ok ;;
    *) bad "$(basename "$f"): no CACHE_DIRS line found" ;;
  esac
done
[ "$(grep -m1 -E '^CACHE_DIRS=\(' "$SCRIPT")" = "$(grep -m1 -E '^CACHE_DIRS=\(' "$PUBSH")" ] && ok \
  || bad "the host's and the publisher's CACHE_DIRS differ"
grep -qE 'CACHE_GIT_SEED_REPO|stage_git_seed|git-seed' <<<"$PUB_CODE" \
  && bad "the publisher can still stage a git seed" || ok
for f in "$SCRIPT" "$WINPS" "$OUTPUTS" "$ALERTS"; do
  grep -qF 'ci_cache_git_seed' "$f" && bad "$(basename "$f") still names ci_cache_git_seed" || ok
done

echo "git-seed-retired: $PASS cases pass, $FAIL fail"
[ "$FAIL" = 0 ]
