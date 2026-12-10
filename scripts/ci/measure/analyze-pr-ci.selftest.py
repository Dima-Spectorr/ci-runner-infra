#!/usr/bin/env python3
"""Self-test for scripts/ci/measure/analyze-pr-ci.py (#1799).

The analyzer's numbers are what a tiered-CI rollout is judged by, so the
arithmetic is pinned on a hand-computed fixture: runner-hours per PR, the
red / superseded / flaky classification, time-to-first-red, hosted vs
self-hosted, and the selection miss rate and T1 saving.
"""

import importlib.util
import pathlib
import sys

spec = importlib.util.spec_from_file_location(
    "analyze_pr_ci", pathlib.Path(__file__).resolve().parent / "analyze-pr-ci.py")
an = importlib.util.module_from_spec(spec)
spec.loader.exec_module(an)

PASS = FAIL = 0


def check(name, got, want):
    global PASS, FAIL
    if got == want:
        PASS += 1
    else:
        FAIL += 1
        print("FAIL: %s\n  got:  %r\n  want: %r" % (name, got, want))


def job(name, start_min, dur_min, concl="success", labels=("self-hosted",), group="pool"):
    s = "2026-12-01T10:%02d:00Z" % start_min
    e = "2026-12-01T10:%02d:00Z" % (start_min + dur_min)
    return {"name": name, "conclusion": concl, "started_at": s, "completed_at": e,
            "labels": list(labels), "runner_group_name": group}


def run(rid, sha, concl, created_min, prs=(1,)):
    return {"id": rid, "name": "pr-check", "head_branch": "b1", "head_sha": sha, "conclusion": concl,
            "created_at": "2026-12-01T10:%02d:00Z" % created_min, "prs": list(prs)}


PRS = [{"number": 1, "headRefName": "b1", "createdAt": "2026-12-01T09:00:00Z", "mergedAt": "2026-12-01T12:00:00Z"},
       {"number": 2, "headRefName": "b2", "createdAt": "2026-12-01T09:00:00Z", "mergedAt": "2026-12-01T12:00:00Z"}]
RUNS = [
    run(10, "a", "cancelled", 0),          # superseded by sha b
    run(11, "b", "failure", 5),            # red, then green on the same sha: flaky
    run(12, "b", "success", 20),
    run(13, "c", "failure", 30, prs=(2,)),  # plain red
    run(14, "d", "success", 40, prs=(2,)),
]
JOBS = {
    "10": [job("T1 impact", 0, 3, "cancelled")],
    "11": [job("T1 impact", 6, 4, "failure"), job("lint", 6, 2, labels=("ubuntu-latest",), group="GitHub Actions")],
    "12": [job("T1 impact", 21, 4), job("T2 test (1/2)", 25, 10), job("T2 test (2/2)", 25, 10)],
    "13": [job("T1 impact", 31, 2, "failure"), job("T2 test (1/2)", 31, 0, "skipped")],
    "14": [job("T1 impact", 41, 3), job("T2 test (1/2)", 44, 12)],
}
SEL = {"11": {"verdict": "targets"}, "12": {"verdict": "targets"}, "13": {"verdict": "targets"},
       "14": {"verdict": "full"}, "10": None}
ISSUES = [{"number": 900, "created_at": "2026-12-02T00:00:00Z"}]

rep = an.analyze(PRS, RUNS, JOBS, SEL, ISSUES)
# minutes: run10 3, run11 6, run12 24, run13 2, run14 15 = 50; PR1 33, PR2 17
check("total runner-hours", rep["runner_hours"], round(50 / 60, 1))
check("self-hosted excludes the GitHub-hosted lint job", rep["self_hosted_hours"], round(48 / 60, 1))
check("per-PR median of [33, 17] (lower middle)", rep["per_pr_minutes"]["median"], 17.0)
check("per-PR mean", rep["per_pr_minutes"]["mean"], 25.0)
check("superseded run classified", rep["outcomes"]["superseded-by-new-push"]["runs"], 1)
check("red-then-green on one sha is flagged flaky", rep["outcomes"]["red-then-green-same-sha (flaky?)"]["runs"], 1)
check("a plain red names its first failing job", rep["outcomes"]["red:T1 impact"]["runs"], 1)
check("share in red runs (6 + 2 of 50)", rep["share_red"], round(8 / 50, 3))
check("share in superseded runs (3 of 50)", rep["share_superseded"], round(3 / 50, 3))
# time-to-first-red: run11 created :05, failure done :10 -> 5; run13 :30 -> :33 -> 3
check("time-to-first-red median of [3, 5]", rep["time_to_first_red_minutes"]["median"], 3.0)
s = rep["selection"]
check("records with a verdict", s["records"], 4)
check("PRs with a targets verdict", s["prs_with_targets"], 2)
check("miss rate = issues / PRs with targets", s["miss_rate"], 0.5)
# T2 ran on 12 (20 min) and 14 (12 min): median of [20, 12] -> 12. Skipped T2: 11 and 13.
check("median T2 minutes", s["t2_median_minutes"], 12.0)
check("runs that skipped T2", s["runs_that_skipped_t2"], 2)
# saved = 2 * 12 - T1 on run12 (4) = 20 min
check("T1 saving net of T1 overhead", s["t1_saved_hours"], round(20 / 60, 1))
check("no records: no selection section", "selection" in an.analyze(PRS, RUNS, JOBS), False)
check("render mentions the miss rate", "miss rate 0.5" in an.render(rep), True)

# A red run followed by a green run of ANOTHER workflow on the same sha is a
# plain red, not flaky: only the same workflow going green proves a flake.
guard = dict(run(16, "e", "success", 50), name="PR guard")
rep2 = an.analyze(PRS, [run(15, "e", "failure", 45), guard],
                  {"15": [job("T1 impact", 46, 2, "failure")], "16": [job("guard", 50, 1)]})
check("another workflow's green does not make a red flaky",
      "red-then-green-same-sha (flaky?)" in rep2["outcomes"], False)
check("...it stays a plain red", rep2["outcomes"]["red:T1 impact"]["runs"], 1)

if FAIL:
    print("analyze-pr-ci: %d failed, %d passed" % (FAIL, PASS))
    sys.exit(1)
print("analyze-pr-ci: %d checks pass" % PASS)
