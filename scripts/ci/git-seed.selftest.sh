#!/usr/bin/env bash
# Self-test for the git object seed (#1859, redesigned after #1876), in the
# PRODUCTION SHAPE.
#
# The first seed was a ONE-commit pack lent through GIT_ALTERNATE_OBJECT_DIRECTORIES.
# A borrowing repository never reads an alternate's `shallow` file, so every
# depth-1 checkout of a commit two or more past the seed died in its
# connectivity check. Its self-test passed only because it fetched the seed's
# DIRECT CHILD at --depth=2. This one does what a pool job does: the seed is
# built several commits BEHIND the target, and a fresh repository fetches the
# target at --depth=1 and --depth=2 the way actions/checkout does.
#
# Layers:
#   1. BEHAVIOUR. The real stage_git_seed (publisher) and install_git_seed /
#      git_seed_build / git_seed_env (host) are lifted out of their scripts and
#      run against real repositories served over file://, so the fetch
#      negotiates as it would against a forge:
#        - a full-history seed N commits behind is installed; checkouts through
#          it at depth 1 and 2 succeed, match the target tree, and receive far
#          fewer bytes than the same fetch without the seed (measured);
#        - a shallow seed is REFUSED by the host and by the publisher, nothing is
#          lent, and the checkout still succeeds without it;
#        - a store that gains a `shallow` file is never lent;
#        - stale, corrupt and malformed seeds are refused, leaving no repository
#          and no environment line;
#        - `GIT_ALTERNATE_OBJECT_DIRECTORIES: ''` (a workflow opting out) works.
#   2. WIRING, on the code: order inside the hydrate wrapper, the slot-cache
#      skip, the unit line, the metric registrations, both CACHE_DIRS lists, and
#      the publisher staging the seed before the prepare command.

# The predicates below match the TEXT of the scripts, where `$d` and
# `$GIT_SEED_NAME` are literal characters — so the single quotes are the point.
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
eq()  { if [ "$1" = "$2" ]; then ok; else bad "$3 (want '$1', got '$2')"; fi; }

for f in "$SCRIPT" "$WINPS" "$OUTPUTS" "$ALERTS" "$PUBSH"; do
  [ -f "$f" ] || { echo "FAIL: missing $f"; exit 1; }
done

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
unset GIT_ALTERNATE_OBJECT_DIRECTORIES
git config --global init.defaultBranch main
git config --global user.name selftest
git config --global user.email selftest@invalid
git config --global core.autocrlf false
git config --global advice.detachedHead false
git config --global protocol.file.allow always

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
# The host's own bounds, then its directory pointed at the sandbox.
consts=$(grep -E '^GIT_SEED_(NAME|MAX_AGE_SECONDS|STEP_TIMEOUT)=' "$SCRIPT")
[ "$(printf '%s\n' "$consts" | grep -c .)" = 3 ] || { echo "FAIL: the host's GIT_SEED_* constants were not found"; exit 1; }
eval "$consts"
CACHE_MASTER="$TMP/master"
GIT_SEED_DIR="$TMP/opt/ci-git-seed"
# shellcheck disable=SC2034  # read by the host functions eval'd above
GIT_SEED_OK=""
mkdir -p "$TMP/opt"
LOG="$TMP/log"
log() { printf '%s\n' "$*" >>"$LOG"; }
# Root ownership cannot be taken here: chown only records it was asked.
chown() { printf 'chown %s\n' "$*" >>"$TMP/chown"; }
# The publisher's own helpers stage_git_seed calls.
ARCHIVE_DIR="$TMP/archive"
mkdir -p "$ARCHIVE_DIR"
die() { printf 'die: %s\n' "$*" >&2; exit 1; }
safe_path() { printf '%s' "$1"; }

# --- fixtures: a default branch the seed falls N commits behind -------------------
# Large, poorly compressible files that never change, plus one small file that
# every commit changes — the shape of a monorepo whose main moves all day.
N=6
UP="$TMP/upstream"
git init -q "$UP"
for i in 1 2 3 4; do
  head -c 120000 /dev/urandom | od -An -tx1 >"$UP/big$i"
done
printf '0\n' >"$UP/counter"
git -C "$UP" add -A && git -C "$UP" commit -qm c0
for i in $(seq 1 $((N + 2))); do
  printf '%s\n' "$i" >"$UP/counter"
  git -C "$UP" commit -qam "c$i"
done
TIP=$(git -C "$UP" rev-parse HEAD)
SEED_SHA=$(git -C "$UP" rev-parse "HEAD~$N")
TIP_TREE=$(git -C "$UP" rev-parse "$TIP^{tree}")
REMOTE="$TMP/remote.git"
git clone -q --bare "$UP" "$REMOTE"

# The publisher's checkout: full history (fetch-depth: 0), at the seed commit.
CO="$TMP/checkout"
git clone -q "file://$REMOTE" "$CO"
git -C "$CO" reset -q --hard "$SEED_SHA"

# checkout_like_actions <dir> <depth> <alternates> — actions/checkout's own
# sequence: init, remote, a depth-limited fetch of one commit, a forced checkout.
# transfer.unpackLimit=1 keeps what arrived as one pack, so its size is the
# bytes received.
checkout_like_actions() {
  local dst="$1" depth="$2" alt="$3"
  rm -rf "$dst"
  git init -q "$dst"
  git -C "$dst" remote add origin "file://$REMOTE"
  GIT_ALTERNATE_OBJECT_DIRECTORIES="$alt" git -C "$dst" -c protocol.version=2 -c transfer.unpackLimit=1 \
    fetch -q --no-tags --prune --no-recurse-submodules --depth="$depth" origin "+$TIP:refs/remotes/origin/main" \
    >"$dst.out" 2>&1 || return 1
  GIT_ALTERNATE_OBJECT_DIRECTORIES="$alt" git -C "$dst" checkout -q --force -B main refs/remotes/origin/main \
    >>"$dst.out" 2>&1 || return 1
  GIT_ALTERNATE_OBJECT_DIRECTORIES="$alt" git -C "$dst" fsck --no-progress --connectivity-only >>"$dst.out" 2>&1
}
received() { cat "$1"/.git/objects/pack/*.pack 2>/dev/null | wc -c | tr -d ' '; }
# The environment line's value, as systemd would hand it to the runner.
env_value() { git_seed_env | sed -n 's/^Environment=GIT_ALTERNATE_OBJECT_DIRECTORIES=//p'; }

seed_install() { # <seed-dir-to-copy|->
  rm -rf "$CACHE_MASTER" "$GIT_SEED_DIR"
  mkdir -p "$CACHE_MASTER"
  [ "$1" = - ] || cp -a "$1" "$CACHE_MASTER/$GIT_SEED_NAME"
  : >"$LOG"
  GIT_SEED_VERDICT=""
  install_git_seed
}
refused() { # <want-verdict> <description>
  eq "$1" "$GIT_SEED_VERDICT" "$2: verdict"
  [ ! -e "$GIT_SEED_DIR" ] && ok || bad "$2: no seed repository may remain"
  [ ! -e "$CACHE_MASTER/$GIT_SEED_NAME" ] && ok || bad "$2: the master copy is deleted"
  eq "" "$(git_seed_env)" "$2: no environment line for the slots"
  eq 1 "$(grep -c 'git seed refused' "$LOG")" "$2: exactly one log line"
}

# --- 0. the baseline: no seed -----------------------------------------------------
checkout_like_actions "$TMP/plain1" 1 "" && ok || bad "control: a plain depth-1 checkout failed ($(tr '\n' ' ' <"$TMP/plain1.out"))"
PLAIN=$(received "$TMP/plain1")
eq "$TIP_TREE" "$(git -C "$TMP/plain1" rev-parse 'HEAD^{tree}' 2>/dev/null)" "control: the plain checkout is the target tree"

# --- 1. publisher: full history staged; shallow and partial refused ---------------
GOOD="$TMP/good-seed"
( stage_git_seed "$CO" "$GOOD" ) >/dev/null 2>"$TMP/stage.err" && ok \
  || bad "the publisher stages a seed from a full-history checkout ($(cat "$TMP/stage.err"))"
eq "$SEED_SHA" "$(head -n 1 "$GOOD/seed.ref" 2>/dev/null)" "seed.ref is the checkout's HEAD"
eq 2 "$(find "$GOOD" -mindepth 1 | wc -l | tr -d ' ')" "the publisher ships exactly two files and nothing else"

SH="$TMP/shallow-checkout"
git clone -q --depth=1 "file://$REMOTE" "$SH"
if ( stage_git_seed "$SH" "$TMP/sh-seed" ) >/dev/null 2>"$TMP/sh.err"; then
  bad "the publisher must refuse a shallow checkout"
else
  grep -q 'shallow' "$TMP/sh.err" && ok || bad "the shallow refusal says why ($(cat "$TMP/sh.err"))"
fi
PC="$TMP/partial-checkout"
cp -a "$CO" "$PC"
git -C "$PC" config extensions.partialclone origin
( stage_git_seed "$PC" "$TMP/pc-seed" ) >/dev/null 2>&1 && bad "the publisher must refuse a partial clone" || ok
( stage_git_seed "$TMP/not-a-repo" "$TMP/nr-seed" ) >/dev/null 2>&1 && bad "a directory that is no checkout must not be staged" || ok

# --- 2. host: the full-history seed is installed and lent -------------------------
seed_install "$GOOD"
eq installed "$GIT_SEED_VERDICT" "a full-history seed is installed"
[ ! -e "$GIT_SEED_DIR/shallow" ] && ok || bad "the installed seed has no shallow file"
[ ! -e "$CACHE_MASTER/$GIT_SEED_NAME" ] && ok || bad "the master copy is deleted once installed"
[ ! -d "$GIT_SEED_DIR/hooks" ] && ok || bad "the repository is built with an empty template: no hooks directory"
grep -q "chown -Rh root:root $GIT_SEED_DIR" "$TMP/chown" 2>/dev/null && ok || bad "the seed is handed to root"
[ -z "$(find "$GIT_SEED_DIR" -perm /022 2>/dev/null)" ] && ok || bad "nothing in the seed is group- or world-writable"
eq "Environment=GIT_ALTERNATE_OBJECT_DIRECTORIES=$GIT_SEED_DIR/objects" "$(git_seed_env)" "the slot env line names the seed's objects"
seed_install "$GOOD"
eq 1 "$(git config --system --get-all safe.directory | grep -c .)" "a second boot does not add safe.directory twice"
ALT=$(env_value)

for depth in 1 2; do
  d="$TMP/seeded$depth"
  if checkout_like_actions "$d" "$depth" "$ALT"; then
    ok
    eq "$TIP_TREE" "$(GIT_ALTERNATE_OBJECT_DIRECTORIES="$ALT" git -C "$d" rev-parse 'HEAD^{tree}')" "depth $depth through the seed: the target tree"
    [ -z "$(GIT_ALTERNATE_OBJECT_DIRECTORIES="$ALT" git -C "$d" status --porcelain)" ] && cmp -s "$UP/big1" "$d/big1" \
      && eq "$((N + 2))" "$(cat "$d/counter")" "depth $depth through the seed: the work tree is the target's" \
      || bad "depth $depth through the seed: the work tree differs from the target"
    got=$(received "$d")
    printf 'git-seed: depth %s, seed %s commits behind: %s bytes received with the seed, %s without\n' \
      "$depth" "$N" "$got" "$PLAIN"
    [ "$((got * 10))" -lt "$PLAIN" ] && ok || bad "depth $depth through the seed received $got bytes, not far below $PLAIN without it"
  else
    bad "depth $depth checkout through a full-history seed $N commits behind FAILED ($(tr '\n' ' ' <"$d.out"))"
  fi
done

# A store that gains a `shallow` file after install is never lent.
: >"$GIT_SEED_DIR/shallow"
eq "" "$(git_seed_env)" "a seed with a shallow file is not lent"
rm -f "$GIT_SEED_DIR/shallow"

# A workflow that opts out with GIT_ALTERNATE_OBJECT_DIRECTORIES: '' still works.
checkout_like_actions "$TMP/optout" 1 "" && ok || bad "an empty GIT_ALTERNATE_OBJECT_DIRECTORIES breaks the checkout"
eq "$PLAIN" "$(received "$TMP/optout")" "an empty GIT_ALTERNATE_OBJECT_DIRECTORIES borrows nothing"

# --- 3. a shallow seed is refused, and the checkout still succeeds ----------------
# Exactly the seed #1876 retired: one commit's objects.
SHS="$TMP/shallow-seed"
mkdir -p "$SHS"
printf '%s\n' "$SEED_SHA" >"$SHS/seed.ref"
git -C "$UP" rev-list --objects --no-walk "$SEED_SHA" | git -C "$UP" pack-objects -q --stdout >"$SHS/seed.pack"
seed_install "$SHS"; refused incomplete-history "a one-commit (shallow) seed"
checkout_like_actions "$TMP/after-shallow" 1 "$(env_value)" && ok \
  || bad "with the shallow seed refused, the depth-1 checkout must still succeed ($(tr '\n' ' ' <"$TMP/after-shallow.out"))"

# Why: the same one-commit store, lent anyway with its `shallow` file, breaks the
# checkout the way production broke. A note, not a failure, if git ever changes.
LENT="$TMP/lent-shallow"
git init -q --bare --template= "$LENT"
git -C "$LENT" index-pack --stdin <"$SHS/seed.pack" >/dev/null
printf '%s\n' "$SEED_SHA" >"$LENT/shallow"
git -C "$LENT" update-ref refs/heads/main "$SEED_SHA"
if checkout_like_actions "$TMP/broken" 1 "$LENT/objects"; then
  echo "note: git no longer fails a depth-1 fetch through a shallow alternate; the refusal stays"
else
  ok
fi

# --- 4. stale, corrupt and malformed seeds ----------------------------------------
OLD="$TMP/old"
git init -q "$OLD"
printf 'old\n' >"$OLD/f"
git -C "$OLD" add f
old_date="@$(( $(date +%s) - GIT_SEED_MAX_AGE_SECONDS - 86400 )) +0000"
GIT_COMMITTER_DATE="$old_date" GIT_AUTHOR_DATE="$old_date" git -C "$OLD" commit -qm old
( stage_git_seed "$OLD" "$TMP/old-seed" ) >/dev/null 2>&1 || bad "fixture: the old seed was not staged"
seed_install "$TMP/old-seed"; refused stale "a seed older than GIT_SEED_MAX_AGE_SECONDS"

mkseed() { rm -rf "$TMP/s"; cp -a "$GOOD" "$TMP/s"; }
mkseed; printf 'x\n' >"$TMP/s/config"
seed_install "$TMP/s"; refused wrong-entries "an extra file"
mkseed; rm "$TMP/s/seed.pack"; mkdir "$TMP/s/seed.pack"
seed_install "$TMP/s"; refused wrong-entries "a directory where the pack belongs"
mkseed; printf 'not-a-commit-id\n' >"$TMP/s/seed.ref"
seed_install "$TMP/s"; refused bad-ref "a bad ref text"
mkseed; printf '%s\n%s\n' "$SEED_SHA" "$TIP" >"$TMP/s/seed.ref"
seed_install "$TMP/s"; refused bad-ref "a ref file with a second line"
mkseed; printf '%s\n' "$TIP" >"$TMP/s/seed.ref"
seed_install "$TMP/s"; refused ref-not-in-pack "a ref the pack does not hold"
mkseed; printf 'Z' | dd of="$TMP/s/seed.pack" bs=1 seek=40 conv=notrunc 2>/dev/null
seed_install "$TMP/s"; refused bad-pack "a tampered pack"
mkseed; : >"$TMP/s/seed.pack"
seed_install "$TMP/s"; refused bad-pack "an empty pack"

# --- 5. no seed at all ------------------------------------------------------------
seed_install -
eq absent "$GIT_SEED_VERDICT" "no git-seed directory: absent"
eq "" "$(git_seed_env)" "no git-seed directory: no env line"
mkdir -p "$TMP/empty"
seed_install "$TMP/empty"
eq absent "$GIT_SEED_VERDICT" "an empty git-seed (publisher not asked for one): absent"
eq 0 "$(grep -c . "$LOG")" "an absent seed logs nothing"
seed_install "$GOOD"; seed_install -
[ ! -e "$GIT_SEED_DIR" ] && ok || bad "a previous boot's seed is removed when this boot has none"

# --- 6. wiring --------------------------------------------------------------------
code_of() { grep -vE '^[[:space:]]*#' "$1"; }
HOST_CODE=$(code_of "$SCRIPT")
PUB_CODE=$(code_of "$PUBSH")

wrapper=$(extract_fn "$SCRIPT" hydrate_shared_cache)
order=$(printf '%s\n' "$wrapper" | grep -nE '^  (hydrate_shared_cache_bounded|install_git_seed|publish_cache_telemetry)' | cut -d: -f1 | tr '\n' ' ')
read -r o1 o2 o3 <<<"$order"
if [ -n "${o3:-}" ] && [ "$o1" -lt "$o2" ] && [ "$o2" -lt "$o3" ]; then ok; else
  bad "inside hydrate_shared_cache: hydrate, then install_git_seed, then telemetry (got lines '$order')"; fi
seed_fn=$(extract_fn "$SCRIPT" seed_slot_cache)
grep -qF '[ "$d" = "$GIT_SEED_NAME" ] && continue' <<<"$seed_fn" && ok \
  || bad "seed_slot_cache never copies the git seed into a slot's writable cache"
grep -qxF '  local SEED_ENV; SEED_ENV=$(git_seed_env)' <<<"$HOST_CODE" && ok || bad "install_slot reads the seed env line"
grep -qxF '$SEED_ENV' <<<"$HOST_CODE" && ok || bad "the seed env line reaches the slot unit"
grep -qF 'queue_series "ci_cache_git_seed"' <<<"$HOST_CODE" && ok || bad "the verdict is published as ci_cache_git_seed"
grep -qF '"ci_cache_git_seed",' "$OUTPUTS" && ok || bad "outputs.tf registers ci_cache_git_seed"
grep -qE '^ensure_descriptor ci_cache_git_seed .* verdict$' "$ALERTS" && ok || bad "ensure-alert-policies.sh creates the descriptor with its verdict label"
grep -qF "'ci_cache_git_seed' -Value 1 -ExtraLabels @{ verdict = 'unsupported' }" "$WINPS" && ok || bad "Windows reports the series as unsupported"
for f in "$SCRIPT" "$PUBSH"; do
  dirs=$(grep -m1 -E '^CACHE_DIRS=\(' "$f")
  case "$dirs" in
    'CACHE_DIRS=(npm '*' git-seed terraform-plugins)') ok ;;
    *) bad "$(basename "$f"): git-seed is in CACHE_DIRS, after npm and just before terraform-plugins (got '$dirs')" ;;
  esac
done
[ "$(grep -m1 -E '^CACHE_DIRS=\(' "$SCRIPT")" = "$(grep -m1 -E '^CACHE_DIRS=\(' "$PUBSH")" ] && ok \
  || bad "the host's and the publisher's CACHE_DIRS differ"
stage_line=$(grep -nF 'stage_git_seed "$CACHE_GIT_SEED_REPO" "$STAGE/git-seed"' <<<"$PUB_CODE" | cut -d: -f1)
prep_line=$(grep -nF 'timeout -k 30 "$CACHE_PREPARE_TIMEOUT"' <<<"$PUB_CODE" | cut -d: -f1)
if [ -n "$stage_line" ] && [ -n "$prep_line" ] && [ "$stage_line" -lt "$prep_line" ]; then ok; else
  bad "the publisher stages the seed BEFORE the prepare command runs (seed line '$stage_line', prepare line '$prep_line')"; fi

echo "git-seed: $PASS cases pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
