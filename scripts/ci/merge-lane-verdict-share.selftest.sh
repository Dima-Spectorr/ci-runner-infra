#!/usr/bin/env bash
# Self-test for `merges-per-verdict`: one green base-health answer may carry up
# to N merges, counted from the base's first-parent history.
#
# The driver's side is lifted from the real file by name — `lane_verdict_share`,
# `lane_base_is_vouched` and `lane_base_window_answers` — with the base-health
# read, the clock and `gh` stubbed. A commit "answers" by setting
# VERDICT[<sha>]; the base's history is the PARENT map, newest tip in TIP.
#
# Each property is a function of <driver> that exits 0 when it holds, so the
# same function runs on the real file and on deliberately broken copies below:
# an assertion a mutant still passes is one a sibling arm satisfies, not this one.
#
# SC2034/SC2329: the stubs and variables are read only by the lifted functions.
# SC2030/SC2031: every property runs in its own subshell on purpose.
# shellcheck disable=SC2016,SC2015,SC2317,SC2034,SC2329,SC2030,SC2031

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
DRIVER="$HERE/merge-lane.sh"
CALLEE="$ROOT/.github/workflows/merge-lane.yml"
DOC="$ROOT/docs/merge-lane.md"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); }
bad() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$1"
}
sfail() { echo "  $*" >&2; exit 1; }

# ssim <driver> <N> — lift the gate, stub its reads, start an empty history.
ssim() {
  local f
  for f in lane_verdict_share lane_base_is_vouched lane_base_window_answers; do
    eval "$(sed -n "/^$f() {/,/^}\$/p" "$1")"
    declare -F "$f" >/dev/null || exit 9
  done
  R=owner/repo LANE_BASE=main LANE_BASE_ARMED=1 LANE_BASE_JUST_READ='' LANE_CLOCK_CLEARS_AT=''
  BASE_HEALTH_MAX_STALENESS=0 BASE_HEALTH_MAX_HOPS=50 BASE_HEALTH_GRACE=900
  LANE_MERGED_THIS_RUN=1 MERGED_RESULT_VOUCH_MAX=0 MERGES_PER_VERDICT="$2"
  LANE_VOUCH_RED='' LANE_VERDICT_SHARE='' LANE_BASE_VERDICT='' TIP=''
  declare -gA LANE_TIP_DEPTH=() VERDICT=() PARENT=()
  lane_base_is_broken() { LANE_BASE_VERDICT="${VERDICT[$1]:-unanswered}"; [ "$LANE_BASE_VERDICT" = broken ]; }
  lane_clock_earliest() { echo "$2"; }
  NOW_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  GH_LOG="$TMP/gh.$$.$RANDOM"
  : >"$GH_LOG"
  SLOG="$TMP/slog.$$.$RANDOM"
  : >"$SLOG"
  # gh api "repos/<r>/commits?sha=<s>&per_page=<n>" --jq <expr>: the first-parent
  # history from <s>, as `sha parent` or `sha date` rows. `main` is the tip.
  gh() {
    printf '%s\n' "$*" >>"$GH_LOG"
    [ -z "${GH_FAIL:-}" ] || return 1
    local url="$2" s n rows=0
    s="${url#*sha=}"
    s="${s%%&*}"
    n="${url##*per_page=}"
    [ "$s" != main ] || s="$TIP"
    while [ -n "$s" ] && [ "$rows" -lt "$n" ]; do
      case "$*" in
        *parents*) printf '%s %s\n' "$s" "${PARENT[$s]:--}" ;;
        *) printf '%s %s\n' "$s" "$NOW_AT" ;;
      esac
      rows=$((rows + 1))
      s="${PARENT[$s]:-}"
    done
  }
}
# land <new-tip> — a merge on the current tip.
land() { PARENT[$1]="$TIP"; TIP="$1"; }
# vouched <tip> — 0 when the gate lets a merge onto <tip>.
vouched() { lane_base_is_vouched "$1" "$NOW_AT" >>"$SLOG"; }

# N=1 is today's gate: an unanswered tip waits, and nothing extra is read.
n1_unchanged() { (
  ssim "$1" 1
  VERDICT[g0]=healthy
  TIP=g0
  vouched g0 || sfail "a green tip is vouched"
  land t1
  vouched t1 && sfail "N=1: an unanswered tip must wait"
  [ ! -s "$GH_LOG" ] || sfail "N=1 must read nothing: $(cat "$GH_LOG")"
  [ -z "$LANE_VERDICT_SHARE" ] || sfail "N=1 shares nothing"
  exit 0
) }

# N=3: the green tip and two unanswered tips above it merge; the third waits.
n3_merges_three_then_waits() { (
  ssim "$1" 3
  VERDICT[g0]=healthy
  TIP=g0
  vouched g0 || sfail "a green tip is vouched"
  [ -z "$LANE_VERDICT_SHARE" ] || sfail "a green tip is an ordinary merge, not a share"
  land t1
  vouched t1 || sfail "merge 2 of 3 rides g0: $(cat "$SLOG")"
  [ "$LANE_VERDICT_SHARE" = "2/3 on g0" ] || sfail "share line for t1: '$LANE_VERDICT_SHARE'"
  land t2
  vouched t2 || sfail "merge 3 of 3 rides g0"
  [ "$LANE_VERDICT_SHARE" = "3/3 on g0" ] || sfail "share line for t2: '$LANE_VERDICT_SHARE'"
  land t3
  vouched t3 && sfail "a 4th merge on one green answer must wait"
  [ -z "$LANE_VOUCH_RED" ] || sfail "used up is a wait, not a red answer"
  [ -z "$LANE_VERDICT_SHARE" ] || sfail "a refused tip carries no share"
  grep -q 'merges-per-verdict 3 is used up' "$SLOG" || sfail "used up is said: $(cat "$SLOG")"
  # A real green answer on the newest tip restarts the count.
  VERDICT[t3]=healthy
  vouched t3 || sfail "the answered tip is green"
  land t4
  vouched t4 || sfail "a fresh answer carries the next merges"
  [ "$LANE_VERDICT_SHARE" = "2/3 on t3" ] || sfail "restarted share: '$LANE_VERDICT_SHARE'"
  exit 0
) }

# A NEW RUN counts the merges an earlier run already stacked — and the
# staleness window, open in a run that has not merged, may not reopen it.
second_run_counts_stacked_merges() { (
  ssim "$1" 3
  BASE_HEALTH_MAX_STALENESS=3600
  LANE_MERGED_THIS_RUN=''
  VERDICT[g0]=healthy
  TIP=g0
  land t1
  land t2
  vouched t2 || sfail "a new run may still take merge 3 of 3"
  [ "$LANE_VERDICT_SHARE" = "3/3 on g0" ] || sfail "new run sees two stacked: '$LANE_VERDICT_SHARE'"
  land t3
  vouched t3 && sfail "a new run must not merge a 4th onto g0 (window or share): $(cat "$SLOG")"
  exit 0
) }

# A red answer between the tip and the green one halts; it is never walked past.
red_halts() { (
  ssim "$1" 3
  VERDICT[g0]=healthy
  TIP=g0
  land t1
  VERDICT[t1]=broken
  land t2
  vouched t2 && sfail "a red commit below the tip must halt"
  [ "$LANE_VOUCH_RED" = 1 ] || sfail "the refusal is a RED one"
  [ -z "$LANE_VERDICT_SHARE" ] || sfail "no share past a red answer"
  exit 0
) }

# A red TIP halts too, before any history is read.
red_tip_halts() { (
  ssim "$1" 3
  VERDICT[g0]=healthy
  TIP=g0
  land t1
  VERDICT[t1]=broken
  vouched t1 && sfail "a red tip halts"
  [ "$LANE_VOUCH_RED" = 1 ] || sfail "a red tip is a RED refusal"
  [ ! -s "$GH_LOG" ] || sfail "a red tip reads no history"
  exit 0
) }

# An unreadable history shares nothing; the gate waits as it did before.
unreadable_history_waits() { (
  ssim "$1" 3
  VERDICT[g0]=healthy
  TIP=g0
  land t1
  GH_FAIL=1
  vouched t1 && sfail "an unreadable history must not share"
  [ -z "$LANE_VOUCH_RED" ] || sfail "unreadable is not red"
  exit 0
) }

PROPS=(n1_unchanged n3_merges_three_then_waits second_run_counts_stacked_merges red_halts red_tip_halts unreadable_history_waits)
for prop in "${PROPS[@]}"; do
  if "$prop" "$DRIVER"; then ok; else bad "$prop holds on the real driver"; fi
done

# Mutations: each breaks ONE rule; the property named must catch it.
smutate() { # <description> <sed-expression> <property>
  local m="$TMP/mut.sh"
  cp "$DRIVER" "$m"
  sed -i "$2" "$m"
  if cmp -s "$m" "$DRIVER"; then
    bad "mutation did not apply, so it proves nothing: $1"
    return
  fi
  if "$3" "$m" 2>/dev/null; then bad "mutation survived — $3 does not catch: $1"; else ok; fi
}
smutate "N=1 reads the history" 's@^  if \[ "\${MERGES_PER_VERDICT:-1}" -gt 1 \]; then$@  if true; then@' n1_unchanged
smutate "the N cap is dropped" 's@^  while \[ "\$h" -lt "\$limit" \]; do$@  while true; do@' n3_merges_three_then_waits
smutate "the cap is off by one" 's@^  limit=\$((MERGES_PER_VERDICT - 1))$@  limit=$MERGES_PER_VERDICT@' n3_merges_three_then_waits
smutate "the gate ignores a share" 's@^    if \[ "\$share_rc" -eq 0 \]; then return 0; fi$@    :@' n3_merges_three_then_waits
smutate "the share is not recorded" 's@^        LANE_VERDICT_SHARE="\$((h + 1))/\$MERGES_PER_VERDICT on \${parent:0:12}"$@        :@' n3_merges_three_then_waits
smutate "a used-up allowance reopens the window" 's@ \&\& \[ "\$share_rc" -ne 3 \]; then$@; then@' second_run_counts_stacked_merges
smutate "a red commit is walked past" '/commit(s) below it, is FAILING/{n;s@^        return 1$@        :@}' red_halts
smutate "a red share is not a RED refusal" 's@^    if \[ "\$share_rc" -eq 1 \]; then LANE_VOUCH_RED=1; return 1; fi$@    :@' red_halts
smutate "the share is not cleared per read" "s@^  LANE_VERDICT_SHARE=''\$@  :@" n3_merges_three_then_waits

# Wiring: the callee declares the input at 1 and hands it to the driver; the
# merge logs the share once it landed; the pass clears it; the doc explains it.
input="$(sed -n '/^      merges-per-verdict:/,/^        type: number/p' "$CALLEE")"
grep -qx '        default: 1' <<<"$input" && ok || bad "merges-per-verdict defaults to 1 (today's gate)"
grep -c '\${{' <<<"$input" >/dev/null && bad "the input description holds \${{ }} (a startup failure)" || ok
grep -qF 'MERGES_PER_VERDICT: ${{ inputs.merges-per-verdict }}' "$CALLEE" && ok || bad "callee passes MERGES_PER_VERDICT"
order="$(grep -n -e '^        echo "::notice::merged #\$action_num (\$action_verdict)"$' \
  -e '^          echo "lane: merge:verdict-share \$LANE_VERDICT_SHARE — #\$action_num"$' "$DRIVER" | cut -d: -f1 | tr '\n' ' ')"
read -r o1 o2 <<<"$order"
if [ -n "${o2:-}" ] && [ "$o1" -lt "$o2" ]; then ok; else bad "the share is logged after the merge landed (got lines '$order')"; fi
grep -q "^  LANE_TIP_UNVOUCHED=''\$" "$DRIVER" && grep -A1 "^  LANE_TIP_UNVOUCHED=''\$" "$DRIVER" | grep -qx "  LANE_VERDICT_SHARE=''" \
  && ok || bad "the pass clears the share before deciding"
grep -q '^### One green answer carries up to N merges' "$DOC" && ok || bad "docs/merge-lane.md documents merges-per-verdict"

if [ "$FAIL" -gt 0 ]; then
  echo "merge-lane-verdict-share: $FAIL failed, $PASS passed"
  exit 1
fi
echo "merge-lane-verdict-share: $PASS cases pass"
