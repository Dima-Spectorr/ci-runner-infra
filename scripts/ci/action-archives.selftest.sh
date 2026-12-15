#!/usr/bin/env bash
# Self-test for the action archive cache (#1859).
#
# A snapshot's `action-archives/` holds pinned action tarballs in the runner's own
# layout, <owner>_<repo>/<sha>.tar.gz. The host moves them to a root-owned,
# read-only directory and points ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE at it; the
# runner copies a hit instead of downloading and verifies nothing. So the host's
# name/type/magic checks and the "never in the writable cache" rule are the whole
# safety argument, and any defect must boot the host without the cache.
#
# Three layers:
#   1. HOST. The real install_action_archives / action_archives_check /
#      action_archives_env are lifted out of host-startup.sh: a valid tree is
#      accepted and sealed; every malformed one is refused, removed, and gets no
#      environment line.
#   2. PUBLISHER. The real action_refs / stage_action_archives run against a
#      fixture checkout and a local stand-in for the archive service: SHA pins
#      only, composite actions and reusable workflows followed to the depth bound,
#      reusable workflows read and not shipped, the count bound honoured.
#   3. WIRING, on the text: the order inside the hydrate wrapper, the slot-cache
#      skip, the unit line, the metric registrations and both CACHE_DIRS lists.

# The predicates below match the TEXT of the scripts, where `$d` and the variable
# names are literal characters — so the single quotes are the point. The
# ACTION_ARCHIVES_* constants are read by the functions lifted out with eval.
# shellcheck disable=SC2016,SC2015,SC2034

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../modules/ci-runner-host-pool/scripts/host-startup.sh"
PUBSH="$HERE/publish-cache-snapshot.sh"
OUTPUTS="$HERE/../../modules/ci-runner-host-pool/outputs.tf"
WINPS="$HERE/../../modules/ci-runner-host-pool/scripts/windows-host-startup.ps1"
ALERTS="$HERE/ensure-alert-policies.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; }
eq()  { if [ "$1" = "$2" ]; then ok; else bad "$3 (want '$1', got '$2')"; fi; }

for f in "$SCRIPT" "$PUBSH" "$OUTPUTS" "$WINPS" "$ALERTS"; do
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
load_fn() { # <file> <name>
  local body
  body=$(extract_fn "$1" "$2")
  case "$body" in
    *'}') eval "$body" ;;
    *) echo "FAIL: $2 was not found in $(basename "$1") — every case below would be vacuous"; exit 1 ;;
  esac
}

TMP=$(mktemp -d) || { echo "FAIL: mktemp"; exit 1; }
[ -d "$TMP" ] || { echo "FAIL: mktemp gave no directory"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

for fn in install_action_archives action_archives_check action_archives_env; do load_fn "$SCRIPT" "$fn"; done
for fn in action_refs stage_action_archives; do load_fn "$PUBSH" "$fn"; done

SHA1=1111111111111111111111111111111111111111
SHA2=2222222222222222222222222222222222222222
SHA3=3333333333333333333333333333333333333333
SHA4=4444444444444444444444444444444444444444
SHA5=5555555555555555555555555555555555555555
SHA6=6666666666666666666666666666666666666666
SHA7=7777777777777777777777777777777777777777
SHA8=8888888888888888888888888888888888888888
SHA9=9999999999999999999999999999999999999999

# --- 1. host ----------------------------------------------------------------------
CACHE_MASTER="$TMP/master"
ACTION_ARCHIVES_NAME="action-archives"
ACTION_ARCHIVES_DIR="$TMP/opt/ci-action-archives"
ACTION_ARCHIVES_OK=""
mkdir -p "$TMP/opt"
LOG="$TMP/log"
log() { printf '%s\n' "$*" >>"$LOG"; }
# Root ownership cannot be taken here; the stub only records it was asked.
chown() { printf 'chown %s\n' "$*" >>"$TMP/chown"; }

SRC="$CACHE_MASTER/$ACTION_ARCHIVES_NAME"
mkgz() { mkdir -p "$(dirname "$1")"; printf 'x' | gzip -c >"$1"; }
fresh() { rm -rf "$CACHE_MASTER"; mkdir -p "$SRC"; : >"$LOG"; }

fresh
mkgz "$SRC/actions_checkout/$SHA1.tar.gz"
mkgz "$SRC/acme_tool.x/$SHA2.tar.gz"
install_action_archives
eq installed "${ACTION_ARCHIVES_VERDICT:-}" "a valid tree is installed"
eq 1 "$ACTION_ARCHIVES_OK" "a valid tree sets the OK flag"
eq "Environment=ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE=$ACTION_ARCHIVES_DIR" "$(action_archives_env)" "the env line names the read-only directory"
[ -f "$ACTION_ARCHIVES_DIR/actions_checkout/$SHA1.tar.gz" ] && ok || bad "the archive is in the runner's layout under the read-only directory"
[ ! -e "$SRC" ] && ok || bad "the master copy is gone, so lock_shared_cache never seals it into a slot's cache"
grep -cF "chown -Rh root:root $ACTION_ARCHIVES_DIR" "$TMP/chown" >/dev/null && ok || bad "the directory is handed to root"
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) : ;;  # NTFS has no mode bits to read back
  *)
    eq 444 "$(stat -c %a "$ACTION_ARCHIVES_DIR/actions_checkout/$SHA1.tar.gz")" "an archive is sealed 0444"
    eq 755 "$(stat -c %a "$ACTION_ARCHIVES_DIR/actions_checkout")" "a repository directory is 0755"
    ;;
esac
grep -c 'installed' "$LOG" >/dev/null && ok || bad "an install logs one line"

refused() { # <reason> <what>
  eq "$1" "${ACTION_ARCHIVES_VERDICT:-}" "$2: refused as $1"
  eq "" "$ACTION_ARCHIVES_OK" "$2: no OK flag"
  eq "" "$(action_archives_env)" "$2: no env line"
  [ ! -e "$ACTION_ARCHIVES_DIR" ] && ok || bad "$2: nothing is left installed"
  [ ! -e "$SRC" ] && ok || bad "$2: the master copy is deleted too"
  eq 1 "$(grep -c 'refused' "$LOG")" "$2: one log line"
}

fresh; mkgz "$SRC/actions_checkout/$SHA1.tar.gz"; mkgz "$SRC/stray.tar.gz"
install_action_archives; refused bad-name "a file at the top level"
fresh; mkgz "$SRC/actions_checkout/v4.tar.gz"
install_action_archives; refused bad-name "an archive named for a tag"
fresh; mkgz "$SRC/actions_checkout/${SHA1^^}A.tar.gz"
install_action_archives; refused bad-name "an archive name that is not 40 lowercase hex"
fresh; mkgz "$SRC/checkout/$SHA1.tar.gz"
install_action_archives; refused bad-name "a directory with no owner_repo shape"
fresh; mkgz "$SRC/actions_checkout/sub/$SHA1.tar.gz"
install_action_archives; refused bad-name "an archive one level too deep"
fresh; mkgz "$SRC/actions_checkout/$SHA1.zip"
install_action_archives; refused bad-name "a .zip (the Windows format)"
fresh; mkdir -p "$SRC/actions_checkout/$SHA1.tar.gz"
install_action_archives; refused not-a-file "a directory under an archive's name"
fresh; mkdir -p "$SRC/actions_checkout"; printf 'PK\003\004' >"$SRC/actions_checkout/$SHA1.tar.gz"
install_action_archives; refused not-gzip "an archive without the gzip magic"
fresh; mkdir -p "$SRC/actions_checkout"; : >"$SRC/actions_checkout/$SHA1.tar.gz"
install_action_archives; refused not-gzip "an empty archive"
fresh; mkdir -p "$SRC/actions_checkout"
install_action_archives; refused empty "directories with no archive in them"

fresh; mkgz "$TMP/elsewhere.tar.gz"; mkdir -p "$SRC/actions_checkout"
ln -s "$TMP/elsewhere.tar.gz" "$SRC/actions_checkout/$SHA1.tar.gz" 2>/dev/null
if [ -L "$SRC/actions_checkout/$SHA1.tar.gz" ]; then
  install_action_archives; refused symlink "a symlinked archive"
  fresh; mkgz "$TMP/real/$SHA1.tar.gz"; ln -s "$TMP/real" "$SRC/actions_checkout"
  install_action_archives; refused symlink "a symlinked repository directory"
  rm -rf "$CACHE_MASTER"; mkdir -p "$CACHE_MASTER" "$TMP/realtree/actions_checkout"; : >"$LOG"
  mkgz "$TMP/realtree/actions_checkout/$SHA1.tar.gz"; ln -s "$TMP/realtree" "$SRC"
  install_action_archives
  eq not-a-directory "$ACTION_ARCHIVES_VERDICT" "a symlinked action-archives is refused"
  [ ! -e "$ACTION_ARCHIVES_DIR" ] && [ ! -L "$SRC" ] && ok || bad "a symlinked action-archives leaves nothing behind"
else
  echo "note: this filesystem cannot make a symlink; the symlink cases run in CI"
fi

# Absent: no directory, or the empty one the publisher ships when not asked.
rm -rf "$CACHE_MASTER"; mkdir -p "$CACHE_MASTER"; : >"$LOG"
install_action_archives
eq absent "$ACTION_ARCHIVES_VERDICT" "no action-archives: absent"
eq "" "$(action_archives_env)" "no action-archives: no env line"
fresh; install_action_archives
eq absent "$ACTION_ARCHIVES_VERDICT" "an empty action-archives: absent"
[ ! -e "$SRC" ] && ok || bad "an empty action-archives is deleted from the master"
eq 0 "$(grep -c . "$LOG")" "an absent cache logs nothing"
# A previous boot's directory does not survive a boot that brought none.
fresh; mkgz "$SRC/actions_checkout/$SHA1.tar.gz"; install_action_archives
rm -rf "$CACHE_MASTER"; mkdir -p "$CACHE_MASTER"; install_action_archives
[ ! -e "$ACTION_ARCHIVES_DIR" ] && ok || bad "a previous boot's archives are removed when this boot has none"

# --- 2. publisher -----------------------------------------------------------------
die() { printf 'die: %s\n' "$*" >&2; exit 1; }
safe_path() { printf '%s' "$1"; }
# The publisher's lines go through the same log stub, into their own file.
LOG="$TMP/stage.log"
ARCHIVE_DIR="$TMP/archive"
mkdir -p "$ARCHIVE_DIR"
ACTION_ARCHIVES_MAX_COUNT=200
ACTION_ARCHIVES_MAX_BYTES=536870912
ACTION_ARCHIVES_MAX_DEPTH=3

# A local stand-in for the archive service: $FORGE/<owner>/<repo>/<sha>/<repo>-<sha>/…
# packed the way the service packs it, one top-level directory.
FORGE="$TMP/forge"
FETCHED="$TMP/fetched"
action_archive_fetch() { # <owner> <repo> <sha> <out> <max bytes>
  printf '%s/%s@%s\n' "$1" "$2" "$3" >>"$FETCHED"
  [ -d "$FORGE/$1/$2/$3" ] || return 1
  tar -czf "$4" -C "$FORGE/$1/$2/$3" "$2-$3"
}
forge() { # <owner> <repo> <sha> <path in repo> <content>
  mkdir -p "$(dirname "$FORGE/$1/$2/$3/$2-$3/$4")"
  printf '%s\n' "$5" >"$FORGE/$1/$2/$3/$2-$3/$4"
}
forge actions checkout "$SHA1" action.yml "runs: { using: node20, main: dist/index.js }"
forge acme composite "$SHA2" sub/action.yml "runs:
  using: composite
  steps:
    - uses: acme/deep1@$SHA5"
forge acme flows "$SHA3" .github/workflows/reuse.yml "jobs:
  x:
    steps:
      - uses: 'acme/inwf@$SHA6'"
forge acme tool "$SHA4" action.yaml "runs: { using: node20, main: x.js }"
forge acme deep1 "$SHA5" action.yml "runs:
  using: composite
  steps:
    - uses: acme/deep2@$SHA7"
forge acme inwf "$SHA6" action.yml "runs: { using: node20, main: x.js }"
forge acme deep2 "$SHA7" action.yml "runs:
  using: composite
  steps:
    - uses: acme/deep3@$SHA8"
forge acme deep3 "$SHA8" action.yml "runs: { using: node20, main: x.js }"

CO="$TMP/checkout"
mkdir -p "$CO/.github/workflows" "$CO/.github/actions/local"
cat >"$CO/.github/workflows/ci.yml" <<EOF
jobs:
  a:
    steps:
      - uses: actions/checkout@$SHA1
      - uses: actions/setup-node@v4
      - uses: actions/cache@${SHA1:0:12}
      - uses: ./.github/actions/local
      - uses: docker://alpine@sha256:$SHA1$SHA1
      - uses: "acme/composite/sub@$SHA2"
      - uses: acme/gone@$SHA9
      - uses: actions/checkout@$SHA1 # v4.2.2, a repeat
  b:
    uses: acme/flows/.github/workflows/reuse.yml@$SHA3
EOF
cat >"$CO/.github/actions/local/action.yml" <<EOF
runs:
  using: composite
  steps:
    - uses: acme/tool@$SHA4 # pinned
EOF

refs=$(action_refs "$CO/.github/workflows" "$CO/.github/actions")
eq "acme/composite/sub@$SHA2
acme/flows/.github/workflows/reuse.yml@$SHA3
acme/gone@$SHA9
acme/tool@$SHA4
actions/checkout@$SHA1" "$refs" "action_refs keeps only 40-hex pins, once each, across workflows and local actions"

DEST="$TMP/stage/action-archives"
( stage_action_archives "$CO" "$DEST" ) >"$TMP/stage.out" 2>&1 && ok \
  || bad "the publisher stages action archives ($(cat "$TMP/stage.out"))"
shipped=$(cd "$DEST" 2>/dev/null && find . -type f | sed 's|^\./||' | sort | tr '\n' ' ')
eq "acme_composite/$SHA2.tar.gz acme_deep1/$SHA5.tar.gz acme_deep2/$SHA7.tar.gz acme_inwf/$SHA6.tar.gz acme_tool/$SHA4.tar.gz actions_checkout/$SHA1.tar.gz " \
  "$shipped" "shipped: pinned actions, a composite's steps and a reusable workflow's steps, to depth 3"
[ ! -e "$DEST/acme_flows" ] && ok || bad "a reusable workflow is read, not shipped (the runner never downloads it)"
[ ! -e "$DEST/acme_deep3" ] && ok || bad "a reference past the depth bound is not followed"
grep -cF "acme/deep3@" "$FETCHED" >/dev/null && bad "nothing past the depth bound is fetched" || ok
grep -cF 'setup-node' "$FETCHED" >/dev/null && bad "a tag pin is never fetched" || ok
grep -cF 'left out' "$LOG" >/dev/null && ok || bad "an archive that does not download is logged and left out, not fatal"
eq 1 "$(grep -c "actions/checkout@" "$FETCHED")" "a repeated pin is fetched once"
eq 1 "$(cd "$DEST/actions_checkout" && tar -tzf "$SHA1.tar.gz" | cut -d/ -f1 | sort -u | wc -l | tr -d ' ')" "a shipped archive holds one top-level directory"

# Every name the publisher writes is one the host accepts.
rm -rf "$CACHE_MASTER"; mkdir -p "$CACHE_MASTER"; cp -R "$DEST" "$SRC"
( install_action_archives; printf '%s' "$ACTION_ARCHIVES_VERDICT" >"$TMP/verdict" ) >/dev/null
eq installed "$(cat "$TMP/verdict")" "the host accepts what the publisher staged"

# A real-sized archive under the publisher's own `set -euo pipefail`. Its listing
# outgrows a pipe buffer, so a reader that stops early would make tar die of a
# write error and end the publish silently (exit 2) — what the first real run did.
CO_BIG="$TMP/checkout-big"
mkdir -p "$CO_BIG/.github/workflows" "$CO_BIG/.github/actions" "$FORGE/acme/big/$SHA1/big-$SHA1/files"
printf 'runs: { using: node20, main: x.js }\n' >"$FORGE/acme/big/$SHA1/big-$SHA1/action.yml"
for i in $(seq 1 2000); do : >"$FORGE/acme/big/$SHA1/big-$SHA1/files/file-with-a-long-enough-name-$i.js"; done
printf 'jobs:\n  a:\n    steps:\n      - uses: acme/big@%s\n' "$SHA1" >"$CO_BIG/.github/workflows/ci.yml"
# Backgrounded and waited on, not `( … ) && ok`: bash ignores errexit inside any
# command of an && / || list, which would hide exactly this failure.
( set -euo pipefail; stage_action_archives "$CO_BIG" "$TMP/stage-big" ) >"$TMP/stage-big.out" 2>&1 &
wait $!
eq 0 "$?" "a real-sized archive stages under set -euo pipefail ($(cat "$TMP/stage-big.out"))"
[ -f "$TMP/stage-big/acme_big/$SHA1.tar.gz" ] && ok || bad "a real-sized archive is shipped"
# A repository with no .github/actions at all: `find` on the missing path must
# not end the publish under pipefail. (CO_BIG has the directory, so each case
# proves one thing.)
CO_NOACT="$TMP/checkout-noact"
mkdir -p "$CO_NOACT/.github/workflows"
printf 'jobs:\n  a:\n    steps:\n      - uses: actions/checkout@%s\n' "$SHA1" >"$CO_NOACT/.github/workflows/ci.yml"
( set -euo pipefail; stage_action_archives "$CO_NOACT" "$TMP/stage-noact" ) >"$TMP/stage-noact.out" 2>&1 &
wait $!
eq 0 "$?" "a repository with no .github/actions stages under set -euo pipefail ($(cat "$TMP/stage-noact.out"))"
[ -f "$TMP/stage-noact/actions_checkout/$SHA1.tar.gz" ] && ok || bad "a repository with no .github/actions still ships its pins"

: >"$FETCHED"; : >"$LOG"
( ACTION_ARCHIVES_MAX_COUNT=2; stage_action_archives "$CO" "$TMP/stage2" ) >"$TMP/stage2.out" 2>&1 && ok \
  || bad "a run that hits the count bound still succeeds ($(cat "$TMP/stage2.out"))"
eq 2 "$(grep -c . "$FETCHED")" "the count bound caps the fetches"
grep -cF 'hit their bound' "$LOG" >/dev/null && ok || bad "hitting the bound is logged"

( stage_action_archives "$TMP/no-such-checkout" "$TMP/stage3" ) >/dev/null 2>&1 \
  && bad "a checkout with no .github directory is refused" || ok

# --- 3. wiring --------------------------------------------------------------------
code_of() { grep -vE '^[[:space:]]*#' "$1"; }
HOST_CODE=$(code_of "$SCRIPT")
PUB_CODE=$(code_of "$PUBSH")

wrapper=$(extract_fn "$SCRIPT" hydrate_shared_cache)
order=$(printf '%s\n' "$wrapper" | grep -nE '^  (hydrate_shared_cache_bounded|install_action_archives|publish_cache_telemetry)' | cut -d: -f1 | tr '\n' ' ')
read -r o1 o2 o3 <<<"$order"
if [ -n "${o3:-}" ] && [ "$o1" -lt "$o2" ] && [ "$o2" -lt "$o3" ]; then ok; else
  bad "inside hydrate_shared_cache: hydrate, then install_action_archives, then telemetry (got lines '$order')"; fi

seed_fn=$(extract_fn "$SCRIPT" seed_slot_cache)
grep -cF '[ "$d" = "$ACTION_ARCHIVES_NAME" ] && continue' <<<"$seed_fn" >/dev/null && ok \
  || bad "seed_slot_cache never copies the action archives into a slot's writable cache"
grep -cxF '  local ARCHIVE_ENV; ARCHIVE_ENV=$(action_archives_env)' <<<"$HOST_CODE" >/dev/null && ok || bad "install_slot reads the archive env line"
grep -cxF '$ARCHIVE_ENV' <<<"$HOST_CODE" >/dev/null && ok || bad "the archive env line reaches the slot unit"
grep -cF 'queue_series "ci_cache_action_archives"' <<<"$HOST_CODE" >/dev/null && ok || bad "the verdict is published as ci_cache_action_archives"
grep -cF '"ci_cache_action_archives",' "$OUTPUTS" >/dev/null && ok || bad "outputs.tf registers ci_cache_action_archives"
grep -cE '^ensure_descriptor ci_cache_action_archives .* verdict$' "$ALERTS" >/dev/null && ok || bad "ensure-alert-policies.sh creates the descriptor with its verdict label"
grep -cF "'ci_cache_action_archives' -Value 1 -ExtraLabels @{ verdict = 'unsupported' }" "$WINPS" >/dev/null && ok || bad "Windows reports the series as unsupported"

for f in "$SCRIPT" "$PUBSH"; do
  dirs=$(grep -m1 -E '^CACHE_DIRS=\(' "$f")
  case "$dirs" in
    'CACHE_DIRS=(npm '*' action-archives '*'terraform-plugins)') ok ;;
    *) bad "$(basename "$f"): action-archives is in CACHE_DIRS, after npm and before terraform-plugins (got '$dirs')" ;;
  esac
done

stage_line=$(grep -nF 'stage_action_archives "$CACHE_ACTION_ARCHIVES_REPO" "$STAGE/action-archives"' <<<"$PUB_CODE" | cut -d: -f1)
prep_line=$(grep -nF 'timeout -k 30 "$CACHE_PREPARE_TIMEOUT"' <<<"$PUB_CODE" | cut -d: -f1)
if [ -n "$stage_line" ] && [ -n "$prep_line" ] && [ "$stage_line" -lt "$prep_line" ]; then ok; else
  bad "the publisher stages the archives BEFORE the prepare command runs (stage line '$stage_line', prepare line '$prep_line')"; fi
grep -cF 'CACHE_ACTION_ARCHIVES_REPO belongs in the build job' <<<"$PUB_CODE" >/dev/null && ok \
  || bad "the publish phase refuses CACHE_ACTION_ARCHIVES_REPO rather than ignoring it"

echo "action-archives: $PASS cases pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
