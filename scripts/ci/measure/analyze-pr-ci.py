#!/usr/bin/env python3
"""Summarise what `collect-pr-ci.py` collected: where the runner-hours went.

USAGE
  python3 analyze-pr-ci.py OUTDIR [--json FILE]
                           [--t1-job REGEX] [--t2-job REGEX]

REPORTS
  - runner-hours: total, self-hosted vs GitHub-hosted, and per merged PR
    (median / p90 / mean)
  - run outcomes: green, red (by first failing job), superseded by a newer
    push, red-then-green on the same commit (flaky), other — with each one's
    share of runner time. "Red + superseded" is time spent on runs that could
    never have merged.
  - time-to-first-red: from a red run's creation to its first failing job's
    completion (median / p90)
  - when selection records exist (`selection.json`, #1799): the verdict mix,
    the selection MISS RATE (`ci-selection-miss` issues opened per PR with a
    `targets` verdict), and the runner-hours T1 SAVED against running T2 on
    every push

Nothing is assumed about the repository. The only names it reads are the
optional `--t1-job` / `--t2-job` patterns, which default to the job names the
tiered workflow uses ("T1" / "T2" in the job name); see `docs/ci-measure.md`.
"""

import argparse
import collections
import json
import os
import re
import sys
from datetime import datetime

HOSTED_LABEL = re.compile(r"^(ubuntu|windows|macos)-(latest|\d)")


def T(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")) if s else None


def minutes(a, b):
    a, b = T(a), T(b)
    return max((b - a).total_seconds() / 60, 0) if a and b else 0.0


def pct(xs, q):
    xs = sorted(x for x in xs if x is not None)
    return xs[int(q * (len(xs) - 1))] if xs else 0


def hosted(job):
    if job.get("runner_group_name") == "GitHub Actions":
        return True
    return any(HOSTED_LABEL.match(l or "") for l in job.get("labels") or [])


def first_group(name):
    """A job name without its matrix suffix: `test (3/9)` and `test 3` are `test`."""
    return re.sub(r"\s*\(.*\)$|\s+\d+$|\s*/.*$", "", name)


def load(d, name, default):
    p = os.path.join(d, name)
    if not os.path.exists(p):
        return default
    with open(p, encoding="utf-8") as fh:
        return json.load(fh)


def analyze(prs, runs, jobs, selection=None, issues=None, t1_re=r"\bT1\b", t2_re=r"\bT2\b"):
    """Pure: the collected files in, one report dict out."""
    selection = selection or {}
    issues = issues or []
    t1, t2 = re.compile(t1_re), re.compile(t2_re)
    by_num = {p["number"]: p for p in prs}
    by_branch = {p["headRefName"]: p["number"] for p in prs}
    per_pr = collections.defaultdict(list)
    for r in runs:
        n = next((x for x in r.get("prs") or [] if x in by_num), None) or by_branch.get(r.get("head_branch"))
        if n:
            per_pr[n].append(r)

    def ran(r):
        return [j for j in jobs.get(str(r["id"]), []) if j.get("conclusion") not in ("skipped", None)]

    total = self_hosted = 0.0
    pr_minutes = []
    outcome_min, outcome_runs = collections.Counter(), collections.Counter()
    by_workflow, by_job = collections.Counter(), collections.Counter()
    ttfr = []
    for n, rs in per_pr.items():
        rs.sort(key=lambda r: r["created_at"])
        mine = 0.0
        for i, r in enumerate(rs):
            js = ran(r)
            m = sum(minutes(j["started_at"], j["completed_at"]) for j in js)
            total += m
            mine += m
            self_hosted += sum(minutes(j["started_at"], j["completed_at"]) for j in js if not hosted(j))
            by_workflow[r.get("name") or "?"] += m
            for j in js:
                by_job[(r.get("name") or "?") + " :: " + first_group(j["name"])] += minutes(j["started_at"], j["completed_at"])
            failed = [j for j in js if j.get("conclusion") == "failure"]
            later = rs[i + 1:]
            if r.get("conclusion") == "success":
                k = "green"
            elif failed:
                k = "red:" + first_group(failed[0]["name"])
                # Flaky = the SAME workflow went green on the same sha later. A green
                # run of another workflow (a PR guard, a drift check) on that sha
                # says nothing about this one: counting it filed real reds as flaky.
                if any(x["head_sha"] == r["head_sha"] and x.get("name") == r.get("name")
                       and x.get("conclusion") == "success" for x in later):
                    k = "red-then-green-same-sha (flaky?)"
                first = min((j["completed_at"] for j in failed if j.get("completed_at")), default=None)
                if first:
                    ttfr.append(minutes(r["created_at"], first))
            elif r.get("conclusion") == "cancelled" and any(x["head_sha"] != r["head_sha"] for x in later):
                k = "superseded-by-new-push"
            else:
                k = str(r.get("conclusion"))
            outcome_min[k] += m
            outcome_runs[k] += 1
        pr_minutes.append(mine)

    merged_with_runs = len(per_pr)
    red = sum(v for k, v in outcome_min.items() if k.startswith("red"))
    superseded = outcome_min["superseded-by-new-push"]
    report = {
        "prs": len(prs),
        "prs_with_runs": merged_with_runs,
        "runs": sum(len(v) for v in per_pr.values()),
        "runner_hours": round(total / 60, 1),
        "self_hosted_hours": round(self_hosted / 60, 1),
        "per_pr_minutes": {"median": round(pct(pr_minutes, .5), 1), "p90": round(pct(pr_minutes, .9), 1),
                           "mean": round(total / merged_with_runs, 1) if merged_with_runs else 0},
        "share_red": round(red / total, 3) if total else 0,
        "share_superseded": round(superseded / total, 3) if total else 0,
        "time_to_first_red_minutes": {"median": round(pct(ttfr, .5), 1), "p90": round(pct(ttfr, .9), 1),
                                      "n": len(ttfr)},
        "outcomes": {k: {"runs": outcome_runs[k], "hours": round(v / 60, 1)} for k, v in outcome_min.most_common()},
        "by_workflow_hours": {k: round(v / 60, 1) for k, v in by_workflow.most_common(10)},
        "top_jobs_hours": {k: round(v / 60, 1) for k, v in by_job.most_common(15)},
    }

    # --- selection (#1799) ---------------------------------------------------
    recs = {rid: rec for rid, rec in selection.items() if rec}
    if recs:
        verdicts = collections.Counter(rec.get("verdict") for rec in recs.values())
        target_prs = set()
        t2_runs, t1_red_only, none_runs, t1_overhead = [], 0, 0, 0.0
        for n, rs in per_pr.items():
            for r in rs:
                rec = recs.get(str(r["id"]))
                if not rec:
                    continue
                js = ran(r)
                t1m = sum(minutes(j["started_at"], j["completed_at"]) for j in js if t1.search(j["name"]))
                t2m = sum(minutes(j["started_at"], j["completed_at"]) for j in js if t2.search(j["name"]))
                if rec.get("verdict") == "targets":
                    target_prs.add(n)
                    if t2m:
                        t2_runs.append(t2m)
                        t1_overhead += t1m
                    else:
                        t1_red_only += 1
                elif rec.get("verdict") == "full" and t2m:
                    t2_runs.append(t2m)
                elif rec.get("verdict") == "none":
                    none_runs += 1
        t2_median = pct(t2_runs, .5)
        saved = (t1_red_only + none_runs) * t2_median - t1_overhead
        misses = len(issues)
        report["selection"] = {
            "records": len(recs),
            "verdicts": dict(verdicts),
            "prs_with_targets": len(target_prs),
            "miss_issues": misses,
            "miss_rate": round(misses / len(target_prs), 3) if target_prs else None,
            "t2_median_minutes": round(t2_median, 1),
            "runs_that_skipped_t2": t1_red_only + none_runs,
            "t1_overhead_hours": round(t1_overhead / 60, 1),
            "t1_saved_hours": round(saved / 60, 1),
        }
    return report


def render(rep):
    out = [
        "PRs %d (with runs %d), runs %d" % (rep["prs"], rep["prs_with_runs"], rep["runs"]),
        "runner-hours %.1f (self-hosted %.1f); per merged PR median %.0f min, p90 %.0f, mean %.0f"
        % (rep["runner_hours"], rep["self_hosted_hours"], rep["per_pr_minutes"]["median"],
           rep["per_pr_minutes"]["p90"], rep["per_pr_minutes"]["mean"]),
        "time in red runs %.0f%%, in superseded runs %.0f%%"
        % (100 * rep["share_red"], 100 * rep["share_superseded"]),
        "time-to-first-red median %.1f min, p90 %.1f (n=%d)"
        % (rep["time_to_first_red_minutes"]["median"], rep["time_to_first_red_minutes"]["p90"],
           rep["time_to_first_red_minutes"]["n"]),
        "outcomes:",
    ]
    out += ["  %-42s runs %5d  hours %7.1f" % (k, v["runs"], v["hours"]) for k, v in rep["outcomes"].items()]
    out.append("by workflow (hours): %s" % rep["by_workflow_hours"])
    out.append("top jobs (hours):")
    out += ["  %7.1f  %s" % (v, k) for k, v in rep["top_jobs_hours"].items()]
    s = rep.get("selection")
    if s:
        out += [
            "selection records %d, verdicts %s" % (s["records"], s["verdicts"]),
            "miss rate %s (%d ci-selection-miss issues / %d PRs with a targets verdict)"
            % (s["miss_rate"], s["miss_issues"], s["prs_with_targets"]),
            "T1 saved %.1f runner-hours vs T2 on every run (%d runs skipped T2 x median T2 %.1f min, "
            "minus %.1f h of T1 on runs that also ran T2)"
            % (s["t1_saved_hours"], s["runs_that_skipped_t2"], s["t2_median_minutes"], s["t1_overhead_hours"]),
        ]
    else:
        out.append("selection: no ci-selection records in this window")
    return "\n".join(out)


def main(argv=None):
    ap = argparse.ArgumentParser(description="Summarise collected PR CI history.")
    ap.add_argument("outdir")
    ap.add_argument("--json", default="", help="also write the report as JSON")
    ap.add_argument("--t1-job", default=r"\bT1\b", help="regex naming the fast-tier jobs")
    ap.add_argument("--t2-job", default=r"\bT2\b", help="regex naming the full-affected jobs")
    a = ap.parse_args(argv)
    prs = load(a.outdir, "prs.json", None)
    runs = load(a.outdir, "runs.json", None)
    jobs = load(a.outdir, "jobs.json", None)
    if prs is None or runs is None or jobs is None:
        print("missing prs.json / runs.json / jobs.json in %s; run collect-pr-ci.py first" % a.outdir,
              file=sys.stderr)
        return 1
    rep = analyze(prs, runs, jobs, load(a.outdir, "selection.json", {}), load(a.outdir, "issues.json", []),
                  a.t1_job, a.t2_job)
    print(render(rep))
    if a.json:
        with open(a.json, "w", encoding="utf-8") as fh:
            json.dump(rep, fh, indent=2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
