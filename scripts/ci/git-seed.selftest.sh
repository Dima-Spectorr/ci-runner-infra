#!/usr/bin/env bash
# Self-test for the git object seed (#1859).
#
# A snapshot's `git-seed/` (a commit id and a pack) becomes a read-only bare
# repository at /opt/ci-git-seed that every slot borrows objects from through
# GIT_ALTERNATE_OBJECT_DIRECTORIES. Git does NOT re-hash an object it reads from
# an alternate, so the host's verification is the whole trust argument — and a
# seed may only ever fail to save bytes, never fail a job.
#
# Two layers:
#   1. BEHAVIOUR. The real install_git_seed / git_seed_build / git_seed_env are
#      lifted out of host-startup.sh (and stage_git_seed out of the publisher)
#      and run against real repositories: a valid seed is accepted and a fetch
#      through it receives only the delta; every malformed seed is refused and
#      leaves no repository behind and no environment line.
#   2. WIRING, on the text: the order inside the hydrate wrapper, the slot-cache
#      skip, the unit line, and the two CACHE_DIRS lists.

# The predicates below match the TEXT of the scripts, where `$d` and `$GIT_SEED_NAME`
# are literal characters — so the single quotes are the point.
# shellcheck disable=SC2016,SC2015

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../modules/ci-runner-host-pool/scripts/host-startup.sh"
PUBSH="$HERE/publish-cache-snapshot.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; }
eq()  { if [ "$1" = "$2" ]; then ok; else bad "$3 (want '$1', got '$2')"; fi; }

[ -f "$SCRIPT" ] || { echo "FAIL: missing $SCRIPT"; exit 1; }
[ -f "$PUBSH" ] || { echo "FAIL: missing $PUBSH"; exit 1; }

# The same helper host-startup.selftest.sh uses: one function, by name, up to
# the first line that is exactly `}`.
extract_fn() { # <file> <name>
  awk -v n="$2" '
    $0 ~ "^" n "\\(\\) \\{" { on = 1 }
    on { print }
    on && $0 == "}" { exit }
  ' "$1"
}

TMP=$(mktemp -d) || { echo "FAIL: mktemp"; exit 1; }
[ -d "$TMP" ] || { echo "FAIL: mktemp gave no directory"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

export HOME="$TMP/home"
mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=
export GIT_CONFIG_SYSTEM="$TMP/gitconfig-system"
: >"$GIT_CONFIG_SYSTEM"
git config --global init.defaultBranch main
git config --global user.name selftest
git config --global user.email selftest@invalid
git config --global core.autocrlf false
git config --global advice.detachedHead false

# --- the functions under test ---------------------------------------------------
for fn in install_git_seed git_seed_build git_seed_env; do
  body=$(extract_fn "$SCRIPT" "$fn")
  case "$body" in
    *'}') eval "$body" ;;
    *) echo "FAIL: $fn was not found in host-startup.sh — every case below would be vacuous"; exit 1 ;;
  esac
done
body=$(extract_fn "$PUBSH" stage_git_seed)
case "$body" in
  *'}') eval "$body" ;;
  *) echo "FAIL: stage_git_seed was not found in the publisher"; exit 1 ;;
esac

# The host's constants, pointed at the sandbox. Root ownership cannot be taken
# here, so chown is a stub that only records it was asked.
CACHE_MASTER="$TMP/master"
GIT_SEED_NAME="git-seed"
GIT_SEED_DIR="$TMP/opt/ci-git-seed"
GIT_SEED_OK=""
mkdir -p "$TMP/opt"
LOG="$TMP/log"
log() { printf '%s\n' "$*" >>"$LOG"; }
chown() { printf 'chown %s\n' "$*" >>"$TMP/chown"; }
# The publisher's own helpers stage_git_seed calls.
ARCHIVE_DIR="$TMP/archive"
mkdir -p "$ARCHIVE_DIR"
die() { printf 'die: %s\n' "$*" >&2; exit 1; }
safe_path() { printf '%s' "$1"; }

# --- fixtures ---------------------------------------------------------------------
SRC="$TMP/src"
git init -q "$SRC"
for i in 1 2 3; do
  mkdir -p "$SRC/d"
  printf 'v%s\n' "$i" >"$SRC/f$i"
  printf 'x%s\n' "$i" >"$SRC/d/g$i"
  git -C "$SRC" add -A && git -C "$SRC" commit -qm "c$i"
done
SEED_SHA=$(git -C "$SRC" rev-parse HEAD)
OLD_SHA=$(git -C "$SRC" rev-parse HEAD~1)

# A remote one commit ahead of the seed, served over file:// so the fetch
# negotiates exactly as it would against a forge.
REMOTE="$TMP/remote.git"
git init -q --bare "$REMOTE"
git -C "$SRC" push -q "$REMOTE" HEAD:refs/heads/main

# The publisher builds the seed from a depth-1 checkout, as a consumer's
# actions/checkout leaves it.
CO="$TMP/checkout"
git clone -q --depth=1 "file://$REMOTE" "$CO"
printf 'v4\n' >"$SRC/f1"
git -C "$SRC" commit -qam c4
NEW_SHA=$(git -C "$SRC" rev-parse HEAD)
git -C "$SRC" push -q "$REMOTE" HEAD:refs/heads/main

GOOD="$TMP/good-seed"
( stage_git_seed "$CO" "$GOOD" ) >/dev/null 2>"$TMP/stage.err" && ok \
  || bad "the publisher stages a seed from a depth-1 checkout ($(cat "$TMP/stage.err"))"
eq "$SEED_SHA" "$(head -n 1 "$GOOD/seed.ref" 2>/dev/null)" "seed.ref is the checkout's HEAD"
eq 2 "$(find "$GOOD" -mindepth 1 | wc -l | tr -d ' ')" "the publisher ships exactly two files and nothing else"

# A blobless checkout has no blobs to pack; the publisher refuses rather than
# shipping a seed every host would refuse.
# Built directly rather than cloned: a file:// server ignores --filter unless
# configured to honour it, so a "blobless" clone here would quietly be complete.
BL="$TMP/blobless"
git init -q "$BL"
bl_tree=$(printf '100644 blob %s\tf\n' 0123456789abcdef0123456789abcdef01234567 | git -C "$BL" mktree --missing)
bl_commit=$(git -C "$BL" commit-tree -m blobless "$bl_tree")
git -C "$BL" update-ref HEAD "$bl_commit"
if ( stage_git_seed "$BL" "$TMP/bl-seed" ) >/dev/null 2>&1; then
  bad "a seed missing its blobs must not be staged"
else
  ok
fi
if ( stage_git_seed "$TMP/not-a-repo" "$TMP/nr-seed" ) >/dev/null 2>&1; then
  bad "a directory that is no checkout must not be staged"
else
  ok
fi

# seed_install <seed-dir-to-copy|-> — hydrate's result, then the host's install.
seed_install() {
  rm -rf "$CACHE_MASTER" "$GIT_SEED_DIR"
  mkdir -p "$CACHE_MASTER"
  [ "$1" = - ] || cp -a "$1" "$CACHE_MASTER/$GIT_SEED_NAME"
  : >"$LOG"
  GIT_SEED_VERDICT=""
  install_git_seed
}

# Every refusal leaves the host exactly as a host with no seed.
refused() { # <want-verdict> <description>
  eq "$1" "$GIT_SEED_VERDICT" "$2: verdict"
  [ ! -e "$GIT_SEED_DIR" ] && ok || bad "$2: no seed repository may remain"
  [ ! -e "$CACHE_MASTER/$GIT_SEED_NAME" ] && ok || bad "$2: the master copy is deleted"
  eq "" "$GIT_SEED_OK" "$2: not marked usable"
  eq "" "$(git_seed_env)" "$2: no environment line for the slots"
  eq 1 "$(grep -c 'git seed refused' "$LOG")" "$2: exactly one log line"
}

# --- 1. a valid seed --------------------------------------------------------------
seed_install "$GOOD"
eq installed "$GIT_SEED_VERDICT" "a valid seed is installed"
eq 1 "$GIT_SEED_OK" "a valid seed is marked usable"
[ ! -e "$CACHE_MASTER/$GIT_SEED_NAME" ] && ok || bad "the master copy is deleted once installed"
eq "$SEED_SHA" "$(git -C "$GIT_SEED_DIR" rev-parse refs/heads/main 2>/dev/null)" "the seed's ref is the shipped commit"
eq "$SEED_SHA" "$(cat "$GIT_SEED_DIR/shallow" 2>/dev/null)" "the seed is shallow at that commit"
eq "Environment=GIT_ALTERNATE_OBJECT_DIRECTORIES=$GIT_SEED_DIR/objects" "$(git_seed_env)" "the slot env line names the seed's objects"
[ ! -e "$GIT_SEED_DIR/config.shipped" ] && [ ! -d "$GIT_SEED_DIR/hooks" ] && ok \
  || bad "the repository is built with an empty template: no hooks directory"
grep -c "chown -Rh root:root $GIT_SEED_DIR" "$TMP/chown" >/dev/null 2>&1 && ok || bad "the seed is handed to root"
[ -z "$(find "$GIT_SEED_DIR" -perm /022 2>/dev/null)" ] && ok || bad "nothing in the seed is group- or world-writable"
# By suffix: Git for Windows rewrites an MSYS path in argv to a drive path.
case "$(git config --system --get-all safe.directory)" in
  *"/opt/ci-git-seed") ok ;;
  *) bad "safe.directory names the seed" ;;
esac
seed_install "$GOOD"
eq 1 "$(git config --system --get-all safe.directory | grep -c .)" "a second boot does not add safe.directory twice"

# A fetch through the seed receives only what the seed lacks, and checks out.
DST="$TMP/dst"
git init -q "$DST"
GIT_ALTERNATE_OBJECT_DIRECTORIES="$GIT_SEED_DIR/objects" \
  git -C "$DST" fetch -q --no-tags --depth=2 "file://$REMOTE" "+$NEW_SHA:refs/remotes/origin/main" 2>"$TMP/fetch.err" \
  && ok || bad "a fetch through the seed works ($(cat "$TMP/fetch.err"))"
GIT_ALTERNATE_OBJECT_DIRECTORIES="$GIT_SEED_DIR/objects" git -C "$DST" checkout -q "$NEW_SHA" 2>/dev/null \
  && eq v4 "$(cat "$DST/f1")" "the checkout through the seed is the new commit" \
  || bad "a checkout through the seed works"
own=$(git -C "$DST" count-objects -v | awk '/^(count|in-pack):/ { n += $2 } END { print n + 0 }')
[ "$own" -le 4 ] && ok || bad "the fetch borrowed the seed's objects (it stored $own of its own)"

# --- 2. refusals ------------------------------------------------------------------
mkseed() { rm -rf "$TMP/s"; cp -a "$GOOD" "$TMP/s"; }

mkseed; printf 'x\n' >"$TMP/s/config"
seed_install "$TMP/s"; refused wrong-entries "an extra file"

mkseed; rm "$TMP/s/seed.pack"; mkdir "$TMP/s/seed.pack"
seed_install "$TMP/s"; refused wrong-entries "a directory where the pack belongs"

mkseed; rm "$TMP/s/seed.ref"; printf '%s\n' "$SEED_SHA" >"$TMP/ref-target"
if ln -s "$TMP/ref-target" "$TMP/s/seed.ref" 2>/dev/null && [ -L "$TMP/s/seed.ref" ]; then
  seed_install "$TMP/s"; refused wrong-entries "a symlink"
else
  echo "note: this filesystem cannot make a symlink; the symlink case runs on Linux CI only"
fi

mkseed; printf 'not-a-commit-id\n' >"$TMP/s/seed.ref"
seed_install "$TMP/s"; refused bad-ref "a bad ref text"

mkseed; printf '%s\n%s\n' "$SEED_SHA" "$OLD_SHA" >"$TMP/s/seed.ref"
seed_install "$TMP/s"; refused bad-ref "a ref file with a second line"

mkseed; printf '%s\n' "$OLD_SHA" >"$TMP/s/seed.ref"
seed_install "$TMP/s"; refused ref-not-in-pack "a ref the pack does not hold"

# The commit is there and one of its blobs is not.
mkseed
blob=$(git -C "$SRC" rev-parse "$SEED_SHA:f2")
git -C "$SRC" rev-list --objects --no-walk "$SEED_SHA" | grep -v "^$blob" \
  | git -C "$SRC" pack-objects -q --stdout >"$TMP/s/seed.pack"
seed_install "$TMP/s"; refused incomplete-tree "a ref whose closure is absent from the pack"

mkseed
printf 'Z' | dd of="$TMP/s/seed.pack" bs=1 seek=40 conv=notrunc 2>/dev/null
seed_install "$TMP/s"; refused bad-pack "a tampered pack"

mkseed; : >"$TMP/s/seed.pack"
seed_install "$TMP/s"; refused bad-pack "an empty pack"

# --- 3. no seed at all ------------------------------------------------------------
seed_install -
eq absent "$GIT_SEED_VERDICT" "no git-seed directory: absent"
eq "" "$(git_seed_env)" "no git-seed directory: no env line"
mkdir -p "$TMP/empty"
seed_install "$TMP/empty"
eq absent "$GIT_SEED_VERDICT" "an empty git-seed (publisher not asked for one): absent"
[ ! -e "$CACHE_MASTER/$GIT_SEED_NAME" ] && ok || bad "an empty git-seed is deleted from the master too"
eq 0 "$(grep -c . "$LOG")" "an absent seed logs nothing"
# A previous boot's seed does not survive a boot that brought none.
seed_install "$GOOD"; seed_install -
[ ! -e "$GIT_SEED_DIR" ] && ok || bad "a previous boot's seed is removed when this boot has none"

# --- 4. wiring --------------------------------------------------------------------
code_of() { grep -vE '^[[:space:]]*#' "$1"; }
HOST_CODE=$(code_of "$SCRIPT")
PUB_CODE=$(code_of "$PUBSH")

wrapper=$(extract_fn "$SCRIPT" hydrate_shared_cache)
order=$(printf '%s\n' "$wrapper" | grep -nE '^  (hydrate_shared_cache_bounded|install_git_seed|publish_cache_telemetry)' | cut -d: -f1 | tr '\n' ' ')
read -r o1 o2 o3 <<<"$order"
if [ -n "${o3:-}" ] && [ "$o1" -lt "$o2" ] && [ "$o2" -lt "$o3" ]; then ok; else
  bad "inside hydrate_shared_cache: hydrate, then install_git_seed, then telemetry (got lines '$order')"; fi

seed_fn=$(extract_fn "$SCRIPT" seed_slot_cache)
grep -cF '[ "$d" = "$GIT_SEED_NAME" ] && continue' <<<"$seed_fn" >/dev/null && ok \
  || bad "seed_slot_cache never copies the git seed into a slot's writable cache"
grep -cxF '  local SEED_ENV; SEED_ENV=$(git_seed_env)' <<<"$HOST_CODE" >/dev/null && ok || bad "install_slot reads the seed env line"
grep -cxF '$SEED_ENV' <<<"$HOST_CODE" >/dev/null && ok || bad "the seed env line reaches the slot unit"
grep -cF 'queue_series "ci_cache_git_seed"' <<<"$HOST_CODE" >/dev/null && ok || bad "the verdict is published as ci_cache_git_seed"
grep -cF -- "--template= " <<<"$HOST_CODE" >/dev/null && ok || bad "the host builds the seed from an empty template"
grep -cF 'index-pack --stdin' <<<"$HOST_CODE" >/dev/null && ok || bad "the host regenerates the index from the pack's content"
grep -cF 'git config --system --replace-all safe.directory' <<<"$HOST_CODE" >/dev/null && ok || bad "safe.directory is replaced, not appended"

for f in "$SCRIPT" "$PUBSH"; do
  dirs=$(grep -m1 -E '^CACHE_DIRS=\(' "$f")
  case "$dirs" in
    'CACHE_DIRS=(npm '*' git-seed terraform-plugins)') ok ;;
    *) bad "$(basename "$f"): git-seed is in CACHE_DIRS, after npm and before terraform-plugins (got '$dirs')" ;;
  esac
done

stage_line=$(grep -nF 'stage_git_seed "$CACHE_GIT_SEED_REPO" "$STAGE/git-seed"' <<<"$PUB_CODE" | cut -d: -f1)
prep_line=$(grep -nF 'timeout -k 30 "$CACHE_PREPARE_TIMEOUT"' <<<"$PUB_CODE" | cut -d: -f1)
if [ -n "$stage_line" ] && [ -n "$prep_line" ] && [ "$stage_line" -lt "$prep_line" ]; then ok; else
  bad "the publisher stages the seed BEFORE the prepare command runs (seed line '$stage_line', prepare line '$prep_line')"; fi

echo "git-seed: $PASS cases pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
