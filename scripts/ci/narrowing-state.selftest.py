#!/usr/bin/env python3
# Self-test for narrowing-state.py (#1886): staged T2 narrowing.
#
# The dangerous direction is narrowing too early or staying narrow after a
# miss. Every transition is asserted, and every "not yet" beside it.
import importlib.util
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("narrowing_state", os.path.join(HERE, "narrowing-state.py"))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
PASS = FAIL = 0


def check(desc, cond, got=None):
    global PASS, FAIL
    if cond:
        PASS += 1
    else:
        FAIL += 1
        print("FAIL: %s  got=%r" % (desc, got))


d = mod.decide
st, ch, _ = d(None, None, 0, "2027-01-01")
check("no state file: package, measuring starts today", ch and st["t2"] == "package" and st["since"] == "2027-01-01", st)
st, ch, _ = d({"t2": "invalid"}, None, 99, "2027-01-01")
check("an unreadable state is rewritten as package, never closure", ch and st["t2"] == "package", st)

pkg = {"t2": "package", "since": "2027-01-01"}
st, ch, ev = d(pkg, None, 25, "2027-01-31")
check("30 clean days and enough nightly runs: closure", ch and st["t2"] == "closure", (st, ev))
st, ch, _ = d(pkg, None, 25, "2027-01-30")
check("29 clean days: still package", not ch and st["t2"] == "package", st)
st, ch, _ = d(pkg, None, 19, "2027-03-01")
check("too few nightly runs: still package however long", not ch and st["t2"] == "package", st)
st, ch, ev = d(pkg, "2027-01-20", 25, "2027-02-10")
check("a miss restarts the 30 days (package stays package)", not ch and ev["clean_days"] == 21, ev)
st, ch, _ = d(pkg, "2027-01-20", 25, "2027-02-19")
check("30 days after the last miss: closure", ch and st["t2"] == "closure" and st["since"] == "2027-01-20", st)
st, ch, _ = d(pkg, None, 30, "2027-01-31", clean_days=45)
check("clean-days is honoured", not ch, st)

clo = {"t2": "closure", "since": "2027-02-01"}
st, ch, _ = d(clo, "2027-02-05", 25, "2027-02-06")
check("a miss after narrowing reverts to package, since = the miss", ch and st["t2"] == "package"
      and st["since"] == "2027-02-05", st)
st, ch, _ = d(clo, "2027-01-15", 25, "2027-02-06")
check("a miss from before narrowing does not revert it", not ch and st["t2"] == "closure", st)
st, ch, _ = d(clo, None, 0, "2027-06-01")
check("closure with no miss stays closure (no flapping on a quiet month)", not ch and st["t2"] == "closure", st)

st, ch, ev = d(pkg, None, 25, "2027-01-31", open_misses=1)
check("an open miss issue holds package however clean the window", not ch and st["t2"] == "package"
      and ev["open_misses"] == 1, (st, ev))

# newest_miss: a REPEAT miss is a bot comment on the existing issue, and dates
# the miss; a human comment or closing the issue (updated_at) does not.
calls = []
def fake_api(path, token):
    calls.append(path)
    if "state=open" in path:
        return [{"number": 7, "state": "open"}, {"number": 9, "pull_request": {}}]
    if path.endswith("/issues/7/comments?per_page=100"):
        return [{"created_at": "2027-03-04T01:00:00Z", "user": {"login": "x[bot]"}},
                {"created_at": "2027-03-09T01:00:00Z", "user": {"login": "someone", "type": "User"}}]
    return [{"number": 7, "state": "open", "created_at": "2027-01-02T00:00:00Z", "comments": 2,
             "updated_at": "2027-03-20T00:00:00Z"},
            {"number": 8, "state": "closed", "created_at": "2027-02-01T00:00:00Z", "comments": 0,
             "updated_at": "2027-03-21T00:00:00Z"}]
real_api, mod.api = mod.api, fake_api
try:
    last, opened = mod.newest_miss("o/r", "t")
finally:
    mod.api = real_api
check("a repeat miss is dated by its bot comment, not by creation or updated_at",
      last == "2027-03-04", (last, calls))
check("open miss issues are counted (pull requests excluded)", opened == 1, opened)
calls.clear()
mod.api = fake_api
try:
    mod.newest_miss("o/r", "t", "2027-03-01")
finally:
    mod.api = real_api
check("comments are bounded by the state's since, so a newest repeat miss is never on an unread page",
      any(c.endswith("/issues/7/comments?per_page=100&since=2027-03-01T00:00:00Z") for c in calls), calls)

# merged-result-scoped.sh: the lane's scoped re-run. `none` is green, a change
# that cannot be scoped is red (the lane updates the branch), never green.
import json, shutil, subprocess, tempfile  # noqa: E401,E402
tmp = tempfile.mkdtemp(prefix="mrs-")
try:
    repo, tools = os.path.join(tmp, "repo"), os.path.join(tmp, "tools")
    os.makedirs(repo)
    os.makedirs(tools)
    for f in ("select-tests.py", "lane-decision.sh", "run-selection.py", "merged-result-scoped.sh"):
        shutil.copy(os.path.join(HERE, f), tools)

    def g(*a):
        return subprocess.run(["git", "-c", "user.email=t@example.invalid", "-c", "user.name=t"] + list(a),
                              cwd=repo, check=True, capture_output=True, text=True).stdout.strip()

    def put(rel, body):
        os.makedirs(os.path.dirname(os.path.join(repo, rel)) or repo, exist_ok=True)
        with open(os.path.join(repo, rel), "w", encoding="utf-8", newline="\n") as fh:
            fh.write(body)

    g("init", "-q")
    put("README.md", "x\n")
    put(".github/ci-narrowing.json", json.dumps({"t2": "closure", "since": "2027-01-01"}))
    g("add", "-A")
    g("commit", "-qm", "base")
    fork = g("rev-parse", "HEAD")

    def scoped(files):
        g("checkout", "-q", "-B", "m", fork)
        for rel, body in files.items():
            put(rel, body)
        g("add", "-A")
        g("commit", "-qm", "m")
        env = dict(os.environ, MERGED_RESULT_TOOLS=tools, MERGED_RESULT_BASE=fork, MERGED_RESULT_TIP=fork,
                   HOME=tmp)
        return subprocess.run(["sh", os.path.join(tools, "merged-result-scoped.sh")], cwd=repo, env=env,
                              capture_output=True, text=True, check=False)

    p = scoped({"docs/a.md": "y\n"})
    check("merged result: a documentation-only change is green", p.returncode == 0 and "selection none" in p.stdout,
          p.stdout + p.stderr)
    p = scoped({"package-lock.json": "{}\n"})
    check("merged result: a change that cannot be scoped is red, never merged on a scoped check",
          p.returncode == 1 and "selection full" in p.stdout, p.stdout + p.stderr)
    check("merged result: the base tip's closure state is honoured", "(closure)" in p.stdout, p.stdout)
    env = dict(os.environ, MERGED_RESULT_BASE=fork)
    env.pop("MERGED_RESULT_TOOLS", None)
    p = subprocess.run(["sh", os.path.join(tools, "merged-result-scoped.sh")], cwd=repo, env=env,
                       capture_output=True, text=True, check=False)
    check("merged result: outside the lane (no tools) it fails, never passes", p.returncode != 0, p.stderr)
finally:
    shutil.rmtree(tmp, ignore_errors=True)

print("narrowing-state self-test: %d passed, %d failed" % (PASS, FAIL))
sys.exit(1 if FAIL or not PASS else 0)
