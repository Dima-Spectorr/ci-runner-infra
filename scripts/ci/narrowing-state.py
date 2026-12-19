#!/usr/bin/env python3
# =============================================================================
# narrowing-state.py — may this repository's T2 narrow to the scoped closure?
# (#1886, claude-config reference/ci-incremental.md § Impact selection)
#
# USAGE
#   python3 narrowing-state.py --repo OWNER/NAME --t3-workflow FILE
#                              [--state-file .github/ci-narrowing.json]
#                              [--clean-days 30] [--min-t3-runs 20]
#                              [--today YYYY-MM-DD] [--output FILE]
#   GH_TOKEN (issues: read, actions: read) in the environment.
#
#   Prints {"changed": bool, "state": {...}, "evidence": {...}} and writes the
#   new state to --output when it changed. Exit 0 whatever it decides; 1 only
#   when the API could not be read (the state then stays as it is).
#
# THE STATE (committed in the consumer, read by tiered-ci.yml from the BASE
# branch, so no pull request can narrow its own T2):
#
#   {"t2": "package" | "closure", "since": "YYYY-MM-DD", "decided": ..., "reason": ...}
#
#   package  T2 / the merge queue run what the repository ran before (its own
#            package-level command). The default, and the state with no file.
#   closure  T2 runs `select-tests --closure` with the same stops (db, contract,
#            route), not the whole package.
#
# THE RULE
#   * package -> closure: `clean-days` (30) whole days since `since` AND since
#     the newest `ci-selection-miss` issue (selection-miss.py files one per T3
#     failure a pull request's recorded selection skipped), and the nightly
#     T3 workflow completed at least `min-t3-runs` times in that window - zero
#     misses from a nightly that did not run proves nothing.
#     An OPEN miss issue holds package-level T2 however old it is.
#   * closure -> package: any miss after `since` - a new `ci-selection-miss`
#     issue, or a bot comment recording a repeat miss on an existing one.
#     `since` becomes that day, so the 30 days start again.
#   * A miss is counted from the T1 records, whose selection is NARROWER than
#     the closure: every closure miss is a T1 miss, so this over-counts, which
#     is the safe direction.
#
# GENERIC: no repository, customer or cloud literal.
# =============================================================================
import datetime
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

STATES = ("package", "closure")


def usable_since(current):
    """The state's `since` when it is a real date, else None."""
    try:
        return datetime.date.fromisoformat(str((current or {}).get("since"))).isoformat()
    except ValueError:
        return None


def decide(current, last_miss, t3_runs, today, clean_days=30, min_runs=20, open_misses=0):
    """Pure. current: the state dict or None. last_miss: 'YYYY-MM-DD' or None.
    open_misses: open miss issues, which hold package-level T2 however old.
    -> (new_state, changed, evidence)."""
    cur = dict(current or {})
    t2 = cur.get("t2") if cur.get("t2") in STATES else "package"
    dated = usable_since(cur) is not None
    since = cur["since"] if dated else today
    anchor = max(since, last_miss) if last_miss else since
    clean = (datetime.date.fromisoformat(today) - datetime.date.fromisoformat(anchor)).days
    ev = {"since": since, "last_miss": last_miss, "clean_days": clean, "t3_runs": t3_runs,
          "need_clean_days": clean_days, "need_t3_runs": min_runs, "open_misses": open_misses}
    # No usable `since` would anchor on today every night: a closure that never
    # reverts, a package that never promotes. Unreadable restarts the measure.
    if current is None or cur.get("t2") not in STATES or not dated:
        return ({"t2": "package", "since": today, "decided": today,
                 "reason": "measuring starts: T2 stays package-level until %d clean days" % clean_days},
                True, ev)
    if t2 == "closure" and last_miss and last_miss > since:
        return ({"t2": "package", "since": last_miss, "decided": today,
                 "reason": "a T3 selection miss was filed on %s: back to package-level T2 until it is "
                           "explained and %d clean days pass" % (last_miss, clean_days)}, True, ev)
    if t2 == "package" and clean >= clean_days and t3_runs >= min_runs and not open_misses:
        return ({"t2": "closure", "since": anchor, "decided": today,
                 "reason": "%d days with no T3 selection miss over %d nightly runs" % (clean, t3_runs)},
                True, ev)
    return cur, False, ev


def api(path, token, tries=3, sleep=time.sleep):
    """One GitHub API read. A network error, a 5xx or a 429 is retried with
    backoff; anything else (a 404, a bad token) fails at once."""
    base = os.environ.get("GITHUB_API_URL", "https://api.github.com")
    req = urllib.request.Request(base + path, headers={
        "Accept": "application/vnd.github+json", "Authorization": "Bearer " + token,
        "X-GitHub-Api-Version": "2022-11-28"})
    for attempt in range(tries):
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return json.loads(r.read().decode())
        except urllib.error.HTTPError as exc:
            if exc.code < 500 and exc.code != 429 or attempt == tries - 1:
                raise
        except (urllib.error.URLError, TimeoutError):
            if attempt == tries - 1:
                raise
        sleep(5 * 2 ** attempt)


def is_bot(item):
    user = item.get("user") or {}
    return user.get("type") == "Bot" or str(user.get("login", "")).endswith("[bot]")


def newest_miss(repo, token, since=None):
    """-> (newest miss date or None, open miss issues). selection-miss.py files a
    REPEAT miss of an already-filed test as a bot comment on the existing issue,
    so a miss is dated by the issue's creation or its newest bot comment, never by
    `updated_at` (closing a fixed issue bumps that and is no miss)."""
    items = api("/repos/%s/issues?labels=ci-selection-miss&state=all&sort=updated&direction=desc&per_page=20"
                % repo, token)
    dates = []
    for i in items:
        if "pull_request" in i:
            continue
        dates.append(i["created_at"][:10])
        if i.get("comments"):
            # Comments come oldest first, 100 a page: bound them by date so a
            # long-lived issue's newest repeat miss is never on an unread page.
            # Only misses on or after `since` change a decision.
            q = "&since=%sT00:00:00Z" % since if since else ""
            cs = api("/repos/%s/issues/%d/comments?per_page=100%s" % (repo, i["number"], q), token)
            dates += [c["created_at"][:10] for c in cs if is_bot(c)]
    still_open = api("/repos/%s/issues?labels=ci-selection-miss&state=open&per_page=100" % repo, token)
    return (max(dates) if dates else None), sum("pull_request" not in i for i in still_open)


def t3_runs(repo, workflow, token, start):
    q = urllib.parse.quote(">=" + start)
    n, page = 0, 1
    while page <= 10:
        data = api("/repos/%s/actions/workflows/%s/runs?status=completed&created=%s&per_page=100&page=%d"
                   % (repo, urllib.parse.quote(workflow), q, page), token)
        runs = data.get("workflow_runs") or []
        n += sum(1 for r in runs if r.get("conclusion") in ("success", "failure"))
        if len(runs) < 100:
            break
        page += 1
    return n


def main(argv):
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--t3-workflow", required=True)
    ap.add_argument("--state-file", default=".github/ci-narrowing.json")
    ap.add_argument("--clean-days", type=int, default=30)
    ap.add_argument("--min-t3-runs", type=int, default=20)
    ap.add_argument("--today", default=None)
    ap.add_argument("--output", default=None)
    a = ap.parse_args(argv)
    today = a.today or datetime.date.today().isoformat()
    current = None
    if os.path.isfile(a.state_file):
        try:
            with open(a.state_file, encoding="utf-8") as fh:
                current = json.load(fh)
        except ValueError:
            current = {"t2": "invalid"}   # rewritten as package: unreadable is never closure
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    try:
        # An unusable `since` is read as today here, as decide() reads it.
        since = usable_since(current) or today
        last, open_misses = newest_miss(a.repo, token, usable_since(current))
        start = max(since, last) if last else since
        runs = t3_runs(a.repo, a.t3_workflow, token, start)
    except Exception as exc:
        print("::error title=ci-narrowing::cannot read misses or nightly runs: %s: %s" % (type(exc).__name__, exc))
        return 1
    state, changed, ev = decide(current, last, runs, today, a.clean_days, a.min_t3_runs, open_misses)
    out = {"changed": changed, "state": state, "evidence": ev}
    print(json.dumps(out, indent=2, sort_keys=True))
    if changed and a.output:
        with open(a.output, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(state, indent=2, sort_keys=True) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
