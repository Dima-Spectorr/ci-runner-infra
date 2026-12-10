#!/usr/bin/env bash
# ci-runner-infra — does a tiered CI run add up to "green", as a PURE function.
#
# WHY THIS FILE EXISTS
#
# The tiered workflow (.github/workflows/tiered-ci.yml, docs/ci-tiered-model.md)
# SKIPS jobs on purpose: T1 when the selection is `full` or `none`, T2 when T1
# is red or the pull request is a draft. A required check that reads
# "skipped" as "success" merges a pull request whose T2 never ran; one that
# reads it as "failure" blocks every documentation change. So a skip is
# accepted only where the verdict EXPECTS it, and nowhere else — the same
# skipped-only-when-expected rule a hand-written roll-up job encodes per repo,
# written once here and asserted by tiered-rollup.selftest.sh.
#
# tiered_rollup <select> <verdict> <t1> <t2> <draft> <force_full>
#   select, t1, t2 : job results — success | failure | cancelled | skipped
#   verdict        : none | targets | full (the selector's output)
#   draft          : true | false
#   force_full     : true | false
# Echoes "ok:<reason>" or "fail:<reason>" and returns 0 — the verdict is the
# output, so a `set -e` caller is never tripped by a verdict it did not expect.
tiered_rollup() {
  local select="$1" verdict="$2" t1="$3" t2="$4" draft="$5" force="$6"

  if [ "$select" != success ]; then
    echo "fail:the selection job did not succeed ($select), so nothing can be proved"
    return 0
  fi
  local r
  for r in "$t1" "$t2"; do
    case "$r" in
      success | skipped) ;;
      failure) ;;
      *)
        echo "fail:a tier ended '$r'; only success, failure or an expected skip count"
        return 0
        ;;
    esac
  done

  case "$verdict" in
    none)
      # Nothing is code. A tier that ran anyway must not have failed.
      if [ "$t1" = failure ] || [ "$t2" = failure ]; then
        echo "fail:verdict none, but a tier ran and failed"
      else
        echo "ok:no path in the diff is code"
      fi
      ;;
    targets)
      if [ "$t1" != success ]; then
        echo "fail:T1 impact is $t1"
      elif [ "$t2" = success ]; then
        echo "ok:T1 impact and T2 full-affected are green"
      elif [ "$t2" = skipped ] && [ "$draft" = true ] && [ "$force" != true ]; then
        # A draft runs T0+T1 only. It must not report green: the required
        # check would let a draft that skipped T2 be merged the moment it is
        # marked ready, if nothing re-ran.
        echo "fail:draft pull request — T1 is green, T2 runs when it is marked ready"
      else
        echo "fail:T2 full-affected is $t2"
      fi
      ;;
    full)
      if [ "$t1" = failure ]; then
        echo "fail:T1 ran on a full verdict and failed"
      elif [ "$t2" = success ]; then
        echo "ok:full verdict, T2 full-affected is green"
      elif [ "$t2" = skipped ] && [ "$draft" = true ] && [ "$force" != true ]; then
        echo "fail:draft pull request — T2 runs when it is marked ready"
      else
        echo "fail:full verdict, T2 full-affected is $t2"
      fi
      ;;
    *)
      echo "fail:unknown verdict '$verdict'"
      ;;
  esac
  return 0
}
