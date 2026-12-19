#!/bin/sh
# merged-result-scoped.sh — the scoped test set, re-run on the MERGED RESULT
# before the merge lane merges (#1886; claude-config reference/ci-incremental.md
# § Impact selection: "the merge lane re-runs the scoped set on the merged
# result, not only on the PR's last head").
#
# A consumer's `merged-result-check` (merge-lane.yml) names it after its own
# dependency install, inside the lane's container:
#
#   merged-result-check: 'pnpm install --frozen-lockfile --prefer-offline && sh "$MERGED_RESULT_TOOLS/merged-result-scoped.sh"'
#
# The lane copies select-tests.py, lane-decision.sh, run-selection.py and this
# file into the container's own directory and names it MERGED_RESULT_TOOLS, so
# the scripts are the lane's release, never the pull request's.
#
# WHAT IT SELECTS. Everything changed between the fork point and the merged
# tree (MERGED_RESULT_BASE: the candidate's changes AND the commits on the
# base it never saw), with the same db / contract / route stops as T1. With
# the repository's T2 narrowed (`closure` in .github/ci-narrowing.json at the
# live base tip) it walks the full closure; otherwise the bounded T1 walk.
#
# VERDICTS. `none`: green. `targets`: the selected tests decide. `full` (or any
# selector error): red, so the lane updates the branch and the pull request's
# own CI runs on the new base - a change that cannot be scoped is never merged
# on a scoped check.
set -eu
tools="${MERGED_RESULT_TOOLS:?run me as the merge lane merged-result-check}"
base="${MERGED_RESULT_BASE:?the merge lane sets MERGED_RESULT_BASE}"
tip="${MERGED_RESULT_TIP:-}"
sel="${HOME:-/tmp}/ci-selection-merged.json"
# The same paths tiered-ci.yml's `config` and `narrowing-state` inputs name;
# set them in the command when the repository moved either file.
config="${MERGED_RESULT_SELECT_CONFIG:-.github/ci-select.yml}"
state="${MERGED_RESULT_NARROWING_STATE:-.github/ci-narrowing.json}"
if [ -n "${MERGED_RESULT_SELECT_CONFIG:-}" ] && [ ! -f "$config" ]; then
  echo "merged result: MERGED_RESULT_SELECT_CONFIG names $config, which the merged tree does not have" >&2
  exit 1
fi

closure=""
if [ -n "$tip" ] && git show "$tip:$state" 2>/dev/null |
  python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("t2") == "closure" else 1)' 2>/dev/null; then
  closure="--closure"
fi

# shellcheck disable=SC2086 # $closure is one flag or nothing
python3 "$tools/select-tests.py" --root . --base "$base" --lane-decision "$tools/lane-decision.sh" \
  --config "$config" $closure --output "$sel" >/dev/null
verdict=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["verdict"])' "$sel")
reason=$(python3 -c 'import json,re,sys; print(re.sub(r"[\x00-\x1f]", " ", json.load(open(sys.argv[1]))["reason"]))' "$sel")
echo "merged result: selection $verdict${closure:+ (closure)} - $reason"
case "$verdict" in
  none) exit 0 ;;
  targets) exec python3 "$tools/run-selection.py" "$sel" ;;
  *)
    echo "merged result: the change cannot be scoped; the branch is updated so its own CI runs on the new base"
    exit 1
    ;;
esac
