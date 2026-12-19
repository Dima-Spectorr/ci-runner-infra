#!/usr/bin/env python3
"""Self-test for scripts/ci/selection-miss.py (#1799).

The dangerous direction is SILENCE: a miss classified as "explained" or
"unattributed" files nothing, so the selector keeps skipping a test that
breaks, and the fast tier stays green over it. Every outcome is pinned here,
and so is the JUnit parsing that decides which test a failure belongs to —
a test resolved to the wrong path is a test no record can be matched against.

No network: the GitHub client is replaced by an in-memory fake.
"""

import importlib.util
import io
import json
import os
import pathlib
import sys
import tempfile
import zipfile
from contextlib import redirect_stdout

HERE = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("selection_miss", HERE / "selection-miss.py")
sm = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sm)

PASS = 0
FAIL = 0


def check(name, got, want):
    global PASS, FAIL
    if got == want:
        PASS += 1
    else:
        FAIL += 1
        print("FAIL: %s\n  got:  %r\n  want: %r" % (name, got, want))


FILES = [
    "apps/api/src/users.ts",
    "apps/api/src/users.test.ts",
    "apps/api/src/repo.guard.test.ts",
    "apps/api/src/deep/helper.ts",
    "apps/web/src/a.test.ts",
    "tests/unit/test_core.py",
    "src/widgets/core.py",
    "pkg/a/a.go",
    "pkg/a/a_test.go",
    "pkg/a/b/b_test.go",
    "docs/api.md",
    "go.mod",
]
IDX = sm.Index(FILES)

# --- JUnit shapes ------------------------------------------------------------

VITEST = """<?xml version="1.0" encoding="UTF-8" ?>
<testsuites name="vitest tests" tests="2" failures="1" errors="0">
  <testsuite name="src/users.test.ts" tests="2" failures="1">
    <testcase classname="src/users.test.ts" name="lists users"><failure message="x">boom</failure></testcase>
    <testcase classname="src/users.test.ts" name="passes"/>
  </testsuite>
  <testsuite name="src/ok.test.ts" tests="1"><testcase classname="src/ok.test.ts" name="fine"/></testsuite>
</testsuites>"""
check("vitest: package-relative suite path resolves to the repository path",
      sm.parse_junit(VITEST, IDX), ["apps/api/src/users.test.ts"])

JEST = """<testsuites><testsuite name="A suite" errors="0" failures="1">
  <testcase classname="A suite renders" name="renders" file="/home/runner/work/widgets/widgets/apps/web/src/a.test.ts">
    <failure>expected</failure></testcase></testsuite></testsuites>"""
check("jest: an absolute file attribute resolves by suffix", sm.parse_junit(JEST, IDX), ["apps/web/src/a.test.ts"])

PYTEST = """<testsuites><testsuite name="pytest" errors="0" failures="1">
  <testcase classname="tests.unit.test_core.TestCore" name="test_x"><failure message="assert"/></testcase>
  <testcase classname="tests.unit.test_core.TestCore" name="test_ok"/>
</testsuite></testsuites>"""
check("pytest xunit2: a dotted class name resolves to its module file",
      sm.parse_junit(PYTEST, IDX), ["tests/unit/test_core.py"])

GO = """<testsuites><testsuite name="github.com/example/widgets/pkg/a" tests="1" failures="1">
  <testcase classname="github.com/example/widgets/pkg/a" name="TestA"><failure>bad</failure></testcase>
</testsuite></testsuites>"""
check("go-junit-report: an import path resolves to its package directory", sm.parse_junit(GO, IDX), ["pkg/a"])

LOADERR = """<testsuite name="src/users.test.ts" tests="0" errors="1"></testsuite>"""
check("a suite that failed to load (errors, no cases) is a failing test",
      sm.parse_junit(LOADERR, IDX), ["apps/api/src/users.test.ts"])

GREEN = """<testsuites><testsuite name="x"><testcase classname="src/users.test.ts" name="ok"/></testsuite></testsuites>"""
check("a passing document yields nothing", sm.parse_junit(GREEN, IDX), [])

check("without an index a path is only cleaned", sm.resolve(".\\apps\\x.test.ts"), ["apps/x.test.ts"])
check("an unknown name survives as itself (never dropped)", sm.resolve("nowhere/q.test.ts", IDX), ["nowhere/q.test.ts"])

# --- classify ------------------------------------------------------------------

T = "apps/api/src/users.test.ts"


def rec(verdict, targets=(), tests=(), always=(), changed=()):
    return {"schema": 1, "verdict": verdict, "targets": list(targets), "tests": list(tests),
            "always_run": list(always), "changed_files": list(changed), "reason": "r"}


check("hit: listed in tests", sm.classify(T, rec("targets", tests=[T])), "hit")
check("hit: listed in always_run", sm.classify(T, rec("targets", always=[T])), "hit")
check("hit: target with package-relative file",
      sm.classify(T, rec("targets", [{"tool": "vitest", "package": "apps/api", "files": ["src/users.test.ts"]}])), "hit")
check("hit: target with EMPTY files is the whole package",
      sm.classify(T, rec("targets", [{"tool": "vitest", "package": "apps/api", "files": []}])), "hit")
check("t1-miss: a whole-package target of ANOTHER package",
      sm.classify(T, rec("targets", [{"tool": "vitest", "package": "apps/web", "files": []}])), "t1-miss")
check("t1-miss: package selected, this file not",
      sm.classify(T, rec("targets", [{"tool": "vitest", "package": "apps/api", "files": ["src/other.test.ts"]}])), "t1-miss")
_deferred = rec("targets", [{"tool": "vitest", "package": "apps/api", "files": ["src/other.test.ts"]}])
_deferred["t2_whole_packages"] = [{"tool": "vitest", "package": "apps/api", "reason": "db: unresolved"}]
check("t2: a package the selector handed whole to T2 (#1904) is T2's, not a T1 miss",
      sm.classify(T, _deferred), "t2")
_deferred["t2_whole_packages"] = [{"tool": "vitest", "package": "apps/web", "reason": "db: unresolved"}]
check("t1-miss: ANOTHER package handed to T2 does not cover this one", sm.classify(T, _deferred), "t1-miss")
check("hit: go package directory, test reported as the directory",
      sm.classify("pkg/a", rec("targets", [{"tool": "go", "package": ".", "files": ["./pkg/a"]}])), "hit")
check("hit: go package directory, test reported as its file",
      sm.classify("pkg/a/a_test.go", rec("targets", [{"tool": "go", "package": ".", "files": ["./pkg/a"]}])), "hit")
check("t1-miss: go ./pkg/a does not run the nested package pkg/a/b",
      sm.classify("pkg/a/b/b_test.go", rec("targets", [{"tool": "go", "package": ".", "files": ["./pkg/a"]}])), "t1-miss")
check("hit: go ./pkg/... runs every package under it",
      sm.classify("pkg/a/b/b_test.go", rec("targets", [{"tool": "go", "package": ".", "files": ["./pkg/..."]}])), "hit")
check("t2: verdict full", sm.classify(T, rec("full")), "t2")
check("none-miss: verdict none", sm.classify(T, rec("none")), "none-miss")
check("unknown: no record", sm.classify(T, None), "unknown")

# --- attribute -----------------------------------------------------------------


def pr(n, record, files=()):
    return {"number": n, "title": "pr %d" % n, "url": "u", "record": record, "files": list(files)}


API_TARGET = [{"tool": "vitest", "package": "apps/api", "files": ["src/other.test.ts"]}]

d = sm.attribute(T, [pr(1, rec("targets", API_TARGET, changed=["apps/api/src/deep/helper.ts"])),
                     pr(2, rec("targets", tests=[T], changed=["apps/api/src/users.ts"]))])
check("explained: one PR in the window selected it", d["outcome"], "explained")

d = sm.attribute(T, [pr(1, rec("targets", API_TARGET, changed=["apps/api/src/deep/helper.ts"]))])
check("T1 miss: a plausible PR left it out", (d["outcome"], d["severity"], [r["number"] for r in d["prs"]]),
      ("miss", "t1-miss", [1]))
check("T1 miss proposes a hub on the nearest changed code file", sm.proposal(T, d["prs"])[:2],
      ("hubs", "apps/api/src/deep/helper.ts"))
title, body = sm.render_issue(d, "https://run")
check("issue title names the test", title, "ci-selection-miss: " + T)
check("issue body carries the dedupe marker first", body.split("\n")[0], sm.marker_for(T))
check("issue body carries the proposed line", 'hubs:\n  - "apps/api/src/deep/helper.ts"' in body, True)
check("issue body names the PR", "| #1 pr 1 | `targets` | t1-miss |" in body, True)
check("issue body says an agent may draft the PR", "An agent may draft" in body, True)

d = sm.attribute(T, [pr(3, rec("none", changed=["apps/api/fixtures/users.json"])),
                     pr(4, rec("targets", API_TARGET, changed=["apps/api/src/users.ts"]))])
check("none miss outranks a T1 miss", (d["outcome"], d["severity"]), ("miss", "none-miss"))
check("none miss proposes alwaysRun on the test", sm.proposal(T, d["prs"])[:2], ("alwaysRun", T))

G = "apps/api/src/repo.guard.test.ts"
d = sm.attribute(G, [pr(5, rec("targets", API_TARGET, changed=["apps/api/src/users.ts"]))])
check("a scanner-named test proposes alwaysRun even after a code change", sm.proposal(G, d["prs"])[:2], ("alwaysRun", G))

d = sm.attribute(T, [pr(6, rec("full", changed=["apps/api/src/users.ts"]))])
check("full verdict: covered by T2, not a miss", d["outcome"], "t2-covered")

d = sm.attribute(T, [pr(7, None, files=["apps/api/src/users.ts"])])
check("no record: unknown, not filed", d["outcome"], "unknown")

d = sm.attribute(T, [pr(8, rec("targets", [{"tool": "vitest", "package": "apps/web", "files": []}],
                                changed=["apps/web/src/b.ts"]))])
check("a change elsewhere is unattributed", d["outcome"], "unattributed")

d = sm.attribute(T, [pr(9, rec("targets", [{"tool": "vitest", "package": "apps/web", "files": []}],
                                changed=["package.json"]))])
check("a root-level change is plausible everywhere (prefer reporting)", d["outcome"], "miss")

d = sm.attribute(T, [pr(10, None, files=["apps/api/src/users.ts"]),
                     pr(11, rec("targets", API_TARGET, changed=["apps/api/src/users.ts"]))])
check("one plausible miss among unknowns is still a miss", (d["outcome"], [r["number"] for r in d["prs"]]),
      ("miss", [11]))

# --- filing and dedupe ------------------------------------------------------------


class FakeGh:
    def __init__(self, records=None):
        self.issues, self.comments_by, self.calls, self.records = [], {}, [], records or {}
        self.repo = "example/widgets"

    def default_branch(self):
        return "main"

    def tree(self, ref):
        return FILES

    def last_green(self, wf, branch):
        self.calls.append(("last_green", wf))
        return "2026-12-01T00:00:00Z"

    def merged_since(self, branch, since):
        self.calls.append(("merged_since", since))
        return [{"number": 1, "title": "pr 1", "url": "u", "head_sha": "a" * 40, "merged_at": since}]

    def selection_record(self, sha, wf, art):
        return self.records.get(sha)

    def pr_files(self, n):
        return []

    def ensure_label(self):
        self.calls.append(("label",))

    def open_issues(self):
        return list(self.issues)

    def comments(self, n):
        return self.comments_by.get(n, [])

    def create_issue(self, title, body):
        i = {"number": 100 + len(self.issues), "title": title, "body": body, "user": {"login": "github-actions[bot]", "type": "Bot"}}
        self.issues.append(i)
        return i

    def comment(self, n, body):
        self.comments_by.setdefault(n, []).append({"body": body, "user": {"login": "github-actions[bot]", "type": "Bot"}})


gh = FakeGh()
miss = sm.attribute(T, [pr(1, rec("targets", API_TARGET, changed=["apps/api/src/users.ts"]))])
with redirect_stdout(io.StringIO()):
    check("first sighting opens an issue", sm.file_decision(gh, miss, gh.open_issues(), "", False), "opened")
    check("same test, same PRs: nothing new", sm.file_decision(gh, miss, gh.open_issues(), "", False), "seen")
    miss2 = sm.attribute(T, [pr(2, rec("targets", API_TARGET, changed=["apps/api/src/users.ts"]))])
    check("same test, new PRs: a comment, not a second issue",
          sm.file_decision(gh, miss2, gh.open_issues(), "", False), "commented")
    check("and that comment is then deduped too", sm.file_decision(gh, miss2, gh.open_issues(), "", False), "seen")
check("exactly one issue exists", len(gh.issues), 1)

# A marker typed by a person is not a record: it must not suppress a report.
gh3 = FakeGh()
with redirect_stdout(io.StringIO()):
    sm.file_decision(gh3, miss, gh3.open_issues(), "", False)
    gh3.comments_by[100] = [{"body": sm.occurrence_marker(T, miss2["prs"]), "user": {"login": "someone", "type": "User"}}]
    check("a hand-written marker does not dedupe", sm.file_decision(gh3, miss2, gh3.open_issues(), "", False), "commented")
    forged = [dict(i, user={"login": "someone", "type": "User"}) for i in gh3.issues]
    check("an issue a person opened with the marker is not ours", sm.file_decision(gh3, miss, forged, "", True), "would-open")

# A record is the pull request author's text: it may not escape the fences.
evil = rec("targets", API_TARGET, changed=["apps/api/src/deep/x\n```\n@everyone.ts", "apps/api/src/users.ts"])
dec = sm.attribute(T, [pr(3, evil)])
_, body = sm.render_issue(dec, "")
check("a changed path carrying a fence or newline never reaches the proposal",
      "@everyone" not in body.split("<details>")[0], True)
t = sm.safe_title("fix @team `x` | y")
check("a PR title cannot mention, fence or split a table cell",
      ("@team" not in t, "`" not in t, "|" not in t), (True, True, True))
check("a record that is not an object is no record", sm.normalise_record(["x"]), None)
check("a record's list fields are coerced to lists of strings",
      sm.normalise_record({"verdict": "targets", "tests": "a", "targets": [{"files": [1, "b"]}, 5]}),
      {"verdict": "targets", "tests": [], "changed_files": [], "always_run": [], "unmapped": [],
       "targets": [{"files": ["b"]}]})
gh2 = FakeGh()
with redirect_stdout(io.StringIO()):
    check("dry run files nothing", sm.file_decision(gh2, miss, [], "", True), "would-open")
check("dry run created no issue", gh2.issues, [])

# --- main, end to end over the fake ------------------------------------------------

tmp = tempfile.mkdtemp(prefix="selection-miss-")
junit = os.path.join(tmp, "results", "vitest.xml")
os.makedirs(os.path.dirname(junit))
with open(junit, "w", encoding="utf-8") as fh:
    fh.write(VITEST)
summary = os.path.join(tmp, "summary.md")
fake = FakeGh({"a" * 40: rec("targets", API_TARGET, changed=["apps/api/src/users.ts"])})
sm.Github = lambda repo: fake
out = io.StringIO()
with redirect_stdout(out):
    rc = sm.main(["--repo", "example/widgets", "--junit", os.path.join(tmp, "**", "*.xml"),
                  "--t3-workflow", "nightly.yml", "--summary", summary])
check("main exits 0 on a miss (the nightly is already red)", rc, 0)
check("main read the window from the last green T3", ("last_green", "nightly.yml") in fake.calls, True)
check("main created the label before filing", ("label",) in fake.calls, True)
check("main filed one issue for the missed test", [i["title"] for i in fake.issues], ["ci-selection-miss: " + T])
check("main wrote the job summary", "| `%s` | miss/t1-miss | #1 |" % T in open(summary, encoding="utf-8").read(), True)

fake = FakeGh({})
with redirect_stdout(io.StringIO()):
    rc = sm.main(["--repo", "example/widgets", "--junit", os.path.join(tmp, "**", "*.xml"), "--dry-run"])
check("no record: exit 0, nothing filed", (rc, fake.issues), (0, []))
check("no T3 workflow and no --since: a bounded default window",
      any(c[0] == "merged_since" for c in fake.calls), True)

if FAIL:
    print("selection-miss: %d failed, %d passed" % (FAIL, PASS))
    sys.exit(1)
print("selection-miss: %d checks pass" % PASS)
