#!/usr/bin/env python3
"""Collect a repository's pull-request CI history for `analyze-pr-ci.py`.

USAGE
  python3 collect-pr-ci.py OWNER/REPO OUTDIR [N] [--days D] [--no-selection]

  N        the last N merged pull requests (default 500)
  --days   instead: every pull request merged in the last D days (the weekly metric)

WRITES (into OUTDIR, each file only once — re-running RESUMES)
  prs.json         merged pull requests: number, title, times, size, files
  runs.json        every `pull_request` workflow run in the window
  jobs.json        run id -> its jobs, with steps, labels and runner group
  selection.json   run id -> the `ci-selection` record, or null (#1799)
  issues.json      `ci-selection-miss` issues opened in the window

Every `gh` call is STRICTLY SEQUENTIAL and time-bounded. That is deliberate:
parallel `gh` processes exhausted the paging file of the workstation this was
first run on, and the API's secondary rate limit punishes bursts anyway. A
500-PR collection takes tens of minutes; it checkpoints, so an interrupted run
continues where it stopped.

The Actions runs API returns at most 1,000 results per query, so runs are
listed in time windows, and a window that reports more than that is halved
until it does not.

Nothing here is specific to a repository: no workflow, job or path name is
assumed. `docs/ci-measure.md` describes the method.
"""

import argparse
import io
import json
import os
import subprocess
import sys
import zipfile
from datetime import datetime, timedelta, timezone

CALL_TIMEOUT = 120
RUNS_CAP = 1000
RUN_FIELDS = ("id", "name", "path", "event", "head_branch", "head_sha", "status", "conclusion",
              "created_at", "run_started_at", "updated_at", "run_attempt")
JOB_FIELDS = ("name", "status", "conclusion", "started_at", "completed_at", "run_attempt",
              "labels", "runner_group_name", "runner_name")


def gh(args, binary=False):
    """One gh call; None on failure (logged). Never run two at once."""
    try:
        r = subprocess.run(["gh"] + args, capture_output=True, timeout=CALL_TIMEOUT, text=not binary,
                           encoding=None if binary else "utf-8")
    except subprocess.TimeoutExpired:
        print("timeout: gh %s" % " ".join(args[:2]), file=sys.stderr)
        return None
    if r.returncode:
        err = r.stderr.decode("utf-8", "replace") if binary else r.stderr
        print("gh %s: %s" % (" ".join(args[:2]), err.strip()[:200]), file=sys.stderr)
        return None
    return r.stdout if binary else json.loads(r.stdout)


def T(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")) if s else None


def iso(t):
    return t.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def save(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh)
    os.replace(tmp, path)


def load(path, default):
    if os.path.exists(path):
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    return default


PR_QUERY = """query($owner:String!,$name:String!,$c:String){repository(owner:$owner,name:$name){
pullRequests(states:MERGED,first:50,after:$c,orderBy:{field:UPDATED_AT,direction:DESC}){
pageInfo{endCursor hasNextPage}
nodes{number title createdAt mergedAt additions deletions changedFiles headRefName baseRefName
commits{totalCount} files(first:100){nodes{path additions deletions}}}}}}"""


def collect_prs(repo, n, days):
    owner, name = repo.split("/", 1)
    cutoff = datetime.now(timezone.utc) - timedelta(days=days) if days else None
    prs, cursor = [], None
    while True:
        args = ["api", "graphql", "-f", "query=" + PR_QUERY, "-f", "owner=" + owner, "-f", "name=" + name]
        if cursor:
            args += ["-f", "c=" + cursor]
        d = gh(args)
        if d is None:
            sys.exit("cannot list pull requests")
        page = d["data"]["repository"]["pullRequests"]
        prs += page["nodes"]
        cursor = page["pageInfo"]["endCursor"]
        if not page["pageInfo"]["hasNextPage"]:
            break
        # Ordered by UPDATED time, so a margin past the target is needed: a PR
        # merged inside the window can be updated (commented) later.
        if cutoff is None and len(prs) >= n + 30:
            break
        if cutoff is not None and all(T(p["mergedAt"]) < cutoff - timedelta(days=2) for p in page["nodes"]):
            break
    prs.sort(key=lambda p: p["mergedAt"], reverse=True)
    if cutoff is not None:
        return [p for p in prs if T(p["mergedAt"]) >= cutoff]
    return prs[:n]


def list_window(repo, t, t2):
    """Every pull_request run created in [t, t2); halves the window past the cap."""
    q = "repos/%s/actions/runs?event=pull_request&created=%s..%s&per_page=100" % (repo, iso(t), iso(t2))
    first = gh(["api", q + "&page=1"])
    if first is None:
        return None
    if first.get("total_count", 0) > RUNS_CAP and t2 - t > timedelta(minutes=10):
        mid = t + (t2 - t) / 2
        a = list_window(repo, t, mid)
        b = list_window(repo, mid, t2)
        return None if a is None or b is None else a + b
    out, page, d = [], 1, first
    while True:
        out += d.get("workflow_runs") or []
        if len(d.get("workflow_runs") or []) < 100 or page >= RUNS_CAP // 100:
            return out
        page += 1
        d = gh(["api", q + "&page=%d" % page])
        if d is None:
            return None


def collect_runs(repo, prs):
    created = sorted(T(p["createdAt"]) for p in prs)
    # Skip the 2% oldest PR openings: one PR open for months would otherwise
    # stretch the window over months of unrelated runs.
    start = created[len(created) // 50] - timedelta(hours=6)
    end = max(T(p["mergedAt"]) for p in prs) + timedelta(hours=1)
    prog = load("runs.partial.json", {"t": None, "runs": {}})
    runs = prog["runs"]
    t = T(prog["t"]) if prog["t"] else start
    while t < end:
        t2 = min(t + timedelta(hours=6), end)
        got = list_window(repo, t, t2)
        if got is None:
            sys.exit("runs listing failed at %s; re-run to resume" % iso(t))
        for r in got:
            runs[str(r["id"])] = {k: r.get(k) for k in RUN_FIELDS} | {
                "prs": [p["number"] for p in r.get("pull_requests") or []]}
        t = t2
        save("runs.partial.json", {"t": iso(t), "runs": runs})
        print("window to %s: %d runs" % (iso(t), len(runs)), flush=True)
    return list(runs.values())


def relevant(prs, runs):
    nums = {p["number"] for p in prs}
    branches = {p["headRefName"] for p in prs}
    return [r for r in runs if set(r["prs"]) & nums or r["head_branch"] in branches]


def collect_jobs(repo, runs):
    cache = load("jobs.json", {})
    todo = [r["id"] for r in runs if str(r["id"]) not in cache]
    print("jobs to fetch: %d" % len(todo), flush=True)
    for i, rid in enumerate(todo):
        d = gh(["api", "repos/%s/actions/runs/%s/jobs?filter=all&per_page=100" % (repo, rid)])
        if d is not None:
            cache[str(rid)] = [{k: j.get(k) for k in JOB_FIELDS} | {
                "steps": [{k: s.get(k) for k in ("name", "conclusion", "started_at", "completed_at")}
                          for s in j.get("steps") or []]} for j in d.get("jobs") or []]
        if i % 50 == 49:
            save("jobs.json", cache)
            print("  %d/%d" % (i + 1, len(todo)), flush=True)
    save("jobs.json", cache)
    return cache


def collect_selection(repo, runs, artifact):
    cache = load("selection.json", {})
    todo = [r["id"] for r in runs if str(r["id"]) not in cache]
    print("selection records to look up: %d" % len(todo), flush=True)
    for i, rid in enumerate(todo):
        rec = None
        d = gh(["api", "repos/%s/actions/runs/%s/artifacts?name=%s" % (repo, rid, artifact)])
        if d is None:
            continue  # not cached: a later run retries it
        for a in d.get("artifacts") or []:
            if a.get("expired"):
                continue
            blob = gh(["api", "repos/%s/actions/artifacts/%s/zip" % (repo, a["id"])], binary=True)
            if blob:
                try:
                    with zipfile.ZipFile(io.BytesIO(blob)) as z:
                        names = [x for x in z.namelist() if x.endswith(".json")]
                        rec = json.loads(z.read(names[0]).decode("utf-8")) if names else None
                except (zipfile.BadZipFile, ValueError, IndexError):
                    rec = None
            break
        cache[str(rid)] = rec
        if i % 50 == 49:
            save("selection.json", cache)
    save("selection.json", cache)
    return cache


def collect_issues(repo, since):
    out, page = [], 1
    while True:
        d = gh(["api", "repos/%s/issues?labels=ci-selection-miss&state=all&since=%s&per_page=100&page=%d"
                % (repo, since, page)])
        if not d:
            break
        out += [{"number": i["number"], "title": i["title"], "created_at": i["created_at"],
                 "state": i["state"]} for i in d if "pull_request" not in i]
        if len(d) < 100:
            break
        page += 1
    return [i for i in out if i["created_at"] >= since]


def main(argv=None):
    ap = argparse.ArgumentParser(description="Collect PR CI history (sequential, resumable).")
    ap.add_argument("repo")
    ap.add_argument("outdir")
    ap.add_argument("n", nargs="?", type=int, default=500)
    ap.add_argument("--days", type=int, default=0)
    ap.add_argument("--artifact", default="ci-selection")
    ap.add_argument("--no-selection", action="store_true")
    a = ap.parse_args(argv)
    if "/" not in a.repo:
        ap.error("repo must be OWNER/NAME")
    os.makedirs(a.outdir, exist_ok=True)
    os.chdir(a.outdir)

    prs = load("prs.json", None)
    if prs is None:
        prs = collect_prs(a.repo, a.n, a.days)
        save("prs.json", prs)
    if not prs:
        print("no merged pull requests in range")
        return 0
    print("prs %d (%s .. %s)" % (len(prs), prs[-1]["mergedAt"], prs[0]["mergedAt"]), flush=True)

    runs = load("runs.json", None)
    if runs is None:
        runs = collect_runs(a.repo, prs)
        save("runs.json", runs)
    mine = relevant(prs, runs)
    print("runs %d, of them for these PRs %d" % (len(runs), len(mine)), flush=True)

    collect_jobs(a.repo, mine)
    if not a.no_selection:
        collect_selection(a.repo, mine, a.artifact)
    if not os.path.exists("issues.json"):
        save("issues.json", collect_issues(a.repo, prs[-1]["createdAt"]))
    print("done")
    return 0


if __name__ == "__main__":
    sys.exit(main())
