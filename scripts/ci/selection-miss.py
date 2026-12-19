#!/usr/bin/env python3
"""Nightly selection-miss check: did the fast tier (T1) skip a test that broke?

USAGE
  python3 selection-miss.py [--repo OWNER/NAME] [--branch BRANCH]
                            [--junit GLOB]... [--failed-list FILE]
                            [--since ISO | --t3-workflow FILE]
                            [--tiered-workflow FILE] [--artifact NAME]
                            [--window-days N] [--dry-run] [--summary FILE]

WHAT IT DOES (#1799, epic #1796)
  A consumer's nightly full run (T3) on the default branch calls this after its
  tests. For every FAILING test file it:

    1. finds the pull requests merged into the default branch since the last
       green T3 (`--since`, or the last successful run of `--t3-workflow`);
    2. reads each pull request's selection record — the `ci-selection` artifact
       that the tiered workflow uploaded on the last `pull_request` run of the
       pull request's head commit (`docs/ci-selection-record.md`);
    3. classifies the test against each record (see `classify`) and decides
       whether it is a MISS (see `attribute`);
    4. opens, or comments on, one `ci-selection-miss` issue per missed test,
       with a proposed `.github/ci-select.yml` line.

  `--dry-run` prints every issue it would file and files nothing.

  Everything repository-specific arrives as an argument or from the API. The
  decision logic (`parse_junit`, `resolve`, `classify`, `attribute`,
  `proposal`, `render_issue`) is pure and is what `selection-miss.selftest.py`
  drives; `Github` is the only I/O, and every call is sequential and bounded.

EXIT STATUS
  0 when the check ran (whatever it found), 2 on a usage error, 1 when the
  inputs could not be read. A miss is an issue, never a red nightly: the
  nightly is already red because the test failed.
"""

import argparse
import glob
import hashlib
import io
import json
import os
import posixpath
import re
import subprocess
import sys
import zipfile
from datetime import datetime, timedelta, timezone
# The JUnit files are written by the consumer's own nightly on its default
# branch, not by a pull request. The stdlib parser expands no external entity,
# and expat >= 2.4.1 (every supported Python) refuses entity-expansion bombs;
# `MAX_JUNIT_BYTES` bounds the rest. No third-party parser is needed on a runner.
from xml.etree import ElementTree

MAX_JUNIT_BYTES = 64 * 1024 * 1024

LABEL = "ci-selection-miss"
LABEL_COLOR = "d93f0b"
MARKER = "ci-selection-miss"
CALL_TIMEOUT = 120  # seconds per gh call; one stalled socket must not hang the nightly
# A selection record is uploaded by a PULL REQUEST run, so everything in it is
# the pull request author's text. Caps keep a forged artifact from exhausting
# the nightly; `safe_path` keeps it from breaking out of a code fence in the
# issue this check files.
MAX_ARTIFACT_BYTES = 5 * 1024 * 1024
MAX_RECORD_BYTES = 1024 * 1024
MAX_JUNIT_TOTAL_BYTES = 512 * 1024 * 1024
_UNSAFE = re.compile(r"[\x00-\x1f\x7f`'\"<>]")

# Extensions an import graph can see. A changed file outside these reaches a
# test by being READ, which is what `alwaysRun` is for.
CODE_EXT = (".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs", ".py", ".go")
# Test names that suggest the test walks the tree rather than importing it.
READER_HINTS = ("guard", "scan", "contract", "policy", "lint", "drift", "snapshot", "golden")


# --------------------------------------------------------------------------
# Pure logic
# --------------------------------------------------------------------------

def safe_path(p):
    """p, or None when it carries anything that could escape Markdown or YAML."""
    return p if p and not _UNSAFE.search(p) else None


def safe_title(t):
    """A PR title for a table cell: no pipes, no backticks, no live @mention."""
    t = _UNSAFE.sub(" ", t or "").replace("|", "/")
    return t.replace("@", "@\u200b")


def normalise_record(rec):
    """A parsed record, or None when it is not the documented shape."""
    if not isinstance(rec, dict):
        return None
    out = dict(rec)
    for k in ("changed_files", "tests", "always_run", "unmapped"):
        v = rec.get(k)
        out[k] = [x for x in v if isinstance(x, str)] if isinstance(v, list) else []
    t = rec.get("targets")
    out["targets"] = [dict(x) for x in t if isinstance(x, dict)] if isinstance(t, list) else []
    for x in out["targets"]:
        f = x.get("files")
        x["files"] = [y for y in f if isinstance(y, str)] if isinstance(f, list) else []
    if not isinstance(rec.get("verdict"), str):
        out["verdict"] = None
    return out


def clean_path(raw):
    """A reported path, normalised to forward slashes with no `./` or URL scheme."""
    p = (raw or "").strip().replace("\\", "/")
    if p.startswith("file://"):
        p = p[len("file://"):]
    while p.startswith("./"):
        p = p[2:]
    return p.rstrip("/")


class Index:
    """The repository's file list, for turning a reported name into a path.

    JUnit writers disagree: vitest reports a path relative to the package,
    jest an absolute path, pytest a dotted module, go an import path. Each is a
    SUFFIX of a repository path, so the index maps every suffix (file and
    directory) to the paths it ends.
    """

    def __init__(self, files):
        self.files = set(files)
        self.dirs = set()
        for f in self.files:
            d = posixpath.dirname(f)
            while d:
                self.dirs.add(d)
                d = posixpath.dirname(d)
        self.suffix = {}
        for p in self.files | self.dirs:
            parts = p.split("/")
            for i in range(len(parts)):
                self.suffix.setdefault("/".join(parts[i:]), set()).add(p)

    def lookup(self, p):
        """Paths p names: the longest of its suffixes that the index knows."""
        parts = [x for x in p.split("/") if x]
        for i in range(len(parts)):
            hit = self.suffix.get("/".join(parts[i:]))
            if hit:
                return sorted(hit)
        return []


def resolve(raw, index=None):
    """Repo-relative candidate paths for one reported test name (never empty)."""
    p = clean_path(raw)
    if not p:
        return []
    if index is None:
        return [p.lstrip("/")]
    hit = index.lookup(p)
    if hit:
        return hit
    # A dotted Python module (`tests.unit.test_core` or `...test_core.TestX`).
    if "/" not in p and "." in p and not p.endswith(CODE_EXT):
        parts = p.split(".")
        for k in range(len(parts), 0, -1):
            hit = index.lookup("/".join(parts[:k]) + ".py")
            if hit:
                return hit
    return [p.lstrip("/")]


def _looks_like_path(s):
    return bool(s) and ("/" in s or "\\" in s or s.endswith(CODE_EXT))


def parse_junit(text, index=None):
    """Failing test identities in one JUnit document, as sorted repo paths.

    Names are tried in order — testcase `file`, testsuite `file`/`filepath`,
    testcase `classname`, testsuite `name` — and the first that resolves wins.
    A suite with errors and no test cases (a file that failed to load) counts
    as a failure of the suite.
    """
    root = ElementTree.fromstring(text)
    suites = [root] if root.tag == "testsuite" else list(root.iter("testsuite"))
    out = set()
    for suite in suites:
        cases = suite.findall("testcase")
        failing = [c for c in cases if c.find("failure") is not None or c.find("error") is not None]
        names = []
        for c in failing:
            names.append([c.get("file"), suite.get("file"), suite.get("filepath"),
                          c.get("classname"), suite.get("name")])
        if not cases and int(suite.get("errors") or 0) + int(suite.get("failures") or 0) > 0:
            names.append([suite.get("file"), suite.get("filepath"), suite.get("name")])
        for cands in names:
            cands = [x for x in cands if x]
            chosen = None
            for x in cands:
                if index is None:
                    if _looks_like_path(x) or "." in x:
                        chosen = resolve(x)
                        break
                    continue
                r = resolve(x, index)
                if r and r[0] in index.files | index.dirs:
                    chosen = r
                    break
            if chosen is None and cands:
                chosen = resolve(cands[0], index)
            for p in chosen or []:
                out.add(p)
    return sorted(out)


def _under(path, pkg):
    return pkg in ("", ".") or path == pkg or path.startswith(pkg + "/")


def classify(test, record):
    """What one selection record says about one test.

    hit       T1 ran it (in tests/always_run, or inside a selected target)
    t1-miss   T1 ran a bounded selection without it (T2 ran it later)
    t2        the selector said `full`, or handed the test's package whole to
              T2 (`t2_whole_packages`): only T2 ran it, so T1 had no say
    none-miss the selector said `none`: nothing ran at all
    unknown   no record
    """
    if record is None:
        return "unknown"
    verdict = record.get("verdict")
    if verdict == "none":
        return "none-miss"
    if verdict != "targets":
        return "t2"
    paths = {clean_path(t) for t in (record.get("tests") or []) + (record.get("always_run") or [])}
    if test in paths:
        return "hit"
    for tgt in record.get("targets") or []:
        pkg = clean_path(tgt.get("package") or ".")
        files = tgt.get("files") or []
        if not files:
            if _under(test, pkg):
                return "hit"
            continue
        for f in files:
            f = clean_path(f)
            full = clean_path(posixpath.join(pkg, f)) if pkg not in ("", ".") else f
            # `go test ./x/...` — every package under x.
            if full == "..." or full.endswith("/..."):
                if _under(test, full[:-4] if full != "..." else "."):
                    return "hit"
                continue
            if test == full:
                return "hit"
            # A Go target names a package directory; the test may be its file.
            if tgt.get("tool") == "go" and posixpath.dirname(test) == full:
                return "hit"
    # A package the selector widened whole and handed to T2 (#1904): T1 ran
    # only its named files by design, so the rest of it was T2's to run.
    for d in record.get("t2_whole_packages") or []:
        if _under(test, clean_path(d.get("package") or ".")):
            return "t2"
    return "t1-miss"


def test_root(test, records):
    """The package a test belongs to: a record's target package, else a guess.

    The guess is the first two segments of a deep path (`apps/api/...`), the
    first of a shallower one, else the repository root. It only widens the
    attribution below, so a wrong guess costs an extra issue, never a lost one.
    """
    best = None
    for rec in records:
        for tgt in (rec or {}).get("targets") or []:
            pkg = clean_path(tgt.get("package") or ".")
            if pkg not in ("", ".") and _under(test, pkg) and (best is None or len(pkg) > len(best)):
                best = pkg
    if best:
        return best
    parts = test.split("/")
    if len(parts) >= 3:
        return "/".join(parts[:2])
    if len(parts) == 2:
        return parts[0]
    return "."


def plausible(test, root, changed):
    """Could this change have broken this test? Deliberately generous.

    Yes when the PR changed the test itself, anything under the test's
    package root, or any file at the repository root (a lockfile, a config,
    a shared setup reaches everything).
    """
    for f in changed:
        f = clean_path(f)
        if f == test or _under(f, root) or "/" not in f:
            return True
    return False


def attribute(test, prs):
    """Decide one failing test against the window's pull requests.

    `prs` is a list of {number, title, url, record}; `record` is None when
    no selection record could be read. Returns a dict with `outcome`:

      explained   some PR's T1 selected the test — selection worked; the
                  failure is an interaction or a flake, not a miss
      miss        no PR selected it, and at least one PR that plausibly
                  caused it has a record that left it out (t1-miss or
                  none-miss) — FILED
      t2-covered  every plausible PR with a record was `full`
      unknown     plausible PRs exist but none has a record
      unattributed nothing in the window plausibly reaches the test

    The rule prefers reporting: plausibility is generous (`plausible`), and a
    single plausible miss among unknowns is still a miss.
    """
    rows = []
    for pr in prs:
        rows.append(dict(pr, kind=classify(test, pr.get("record"))))
    if any(r["kind"] == "hit" for r in rows):
        return {"test": test, "outcome": "explained", "prs": [r for r in rows if r["kind"] == "hit"]}
    root = test_root(test, [r.get("record") for r in rows])
    cand = [r for r in rows if plausible(test, root, (r.get("record") or {}).get("changed_files") or r.get("files") or [])]
    misses = [r for r in cand if r["kind"] in ("t1-miss", "none-miss")]
    if misses:
        sev = "none-miss" if any(r["kind"] == "none-miss" for r in misses) else "t1-miss"
        return {"test": test, "outcome": "miss", "severity": sev, "root": root, "prs": misses,
                "others": [r for r in cand if r not in misses]}
    if any(r["kind"] == "t2" for r in cand):
        return {"test": test, "outcome": "t2-covered", "prs": cand}
    if cand:
        return {"test": test, "outcome": "unknown", "prs": cand}
    return {"test": test, "outcome": "unattributed", "prs": []}


def proposal(test, misses):
    """The `.github/ci-select.yml` line most likely to have caught this.

    `alwaysRun` when the change reached the test by being READ — no changed
    file is code an import graph can follow, the selector said `none`, or the
    test's name says it scans; otherwise `hubs` on the changed file nearest
    the test, which widens every change to that file to the full run.
    """
    changed = []
    for r in misses:
        changed += [clean_path(f) for f in ((r.get("record") or {}).get("changed_files") or [])]
    code = [f for f in changed if safe_path(f) and f.endswith(CODE_EXT) and f != test]
    base = posixpath.basename(test).lower()
    if not code or any(r["kind"] == "none-miss" for r in misses) or any(h in base for h in READER_HINTS):
        return ("alwaysRun", test, 'alwaysRun:\n  - "%s"' % test)

    def common(f):
        a, b = f.split("/"), test.split("/")
        n = 0
        while n < min(len(a), len(b)) and a[n] == b[n]:
            n += 1
        return n

    nearest = sorted(code, key=lambda f: (-common(f), f))[0]
    return ("hubs", nearest, 'hubs:\n  - "%s"' % nearest)


def marker_for(test):
    return "<!-- %s:%s -->" % (MARKER, hashlib.sha256(test.encode()).hexdigest()[:16])


def occurrence_marker(test, prs):
    nums = ",".join(str(n) for n in sorted({r["number"] for r in prs}))
    return "<!-- %s-prs:%s:%s -->" % (MARKER, hashlib.sha256(test.encode()).hexdigest()[:16], nums)


def _excerpt(rec):
    if rec is None:
        return "(no record)"
    keep = {k: rec.get(k) for k in ("verdict", "reason", "skipped_reason", "depth", "selector")}
    keep["changed_files"] = (rec.get("changed_files") or [])[:20]
    keep["targets"] = [{"tool": t.get("tool"), "package": t.get("package"),
                        "files": (t.get("files") or [])[:10]} for t in (rec.get("targets") or [])[:10]]
    keep["tests"] = (rec.get("tests") or [])[:20]
    keep["always_run"] = (rec.get("always_run") or [])[:20]
    return json.dumps(keep, indent=2)


def render_issue(decision, run_url=""):
    """(title, body) for a miss. Pure, so the format is what the self-test pins."""
    test = decision["test"]
    key, value, line = proposal(test, decision["prs"])
    worst = "nothing ran" if decision["severity"] == "none-miss" else "T1 left it to T2"
    title = "ci-selection-miss: %s" % test
    lines = [
        marker_for(test),
        occurrence_marker(test, decision["prs"]),
        "",
        "The nightly full run failed `%s`, and the fast tier did not select it for "
        "the pull request(s) that plausibly caused it (%s)." % (test, worst),
        "",
    ]
    if run_url:
        lines += ["Nightly run: %s" % run_url, ""]
    lines += ["| PR | verdict | outcome |", "|---|---|---|"]
    for r in decision["prs"]:
        rec = r.get("record") or {}
        lines.append("| #%s %s | `%s` | %s |" % (r["number"], safe_title(r.get("title")),
                                                safe_path(str(rec.get("verdict"))), r["kind"]))
    for r in decision.get("others") or []:
        lines.append("| #%s %s | `%s` | %s (not the miss) |" % (
            r["number"], safe_title(r.get("title")),
            safe_path(str((r.get("record") or {}).get("verdict"))), r["kind"]))
    lines += ["", "### Proposed `.github/ci-select.yml` entry", "", "```yaml", line, "```", ""]
    if key == "alwaysRun":
        lines.append("The change reached this test without an import the selector can follow "
                     "(a file it reads, or a `none` verdict), so declare the test always-run.")
    else:
        lines.append("`%s` reaches this test beyond the selector's import depth; listing it as a "
                     "hub makes any change to it run the full tier. If the test instead reads "
                     "files, prefer `alwaysRun: - \"%s\"`." % (value, test))
    lines += ["", "An agent may draft the pull request adding this line; the normal merge lane accepts it.",
              "", "<details><summary>Selection record excerpt</summary>", ""]
    for r in decision["prs"]:
        lines += ["#%s" % r["number"], "", "```json", _excerpt(r.get("record")), "```", ""]
    lines += ["</details>", "", "Rule: `docs/ci-selection-record.md` (ci-runner-infra)."]
    return title, "\n".join(lines)


def render_comment(decision, run_url=""):
    """A later window's occurrence: the issue body minus its identity marker."""
    _, body = render_issue(decision, run_url)
    rest = body.split("\n")[3:]
    return occurrence_marker(decision["test"], decision["prs"]) + "\n\nSeen again in a later window.\n\n" + "\n".join(rest)


# --------------------------------------------------------------------------
# I/O — every call sequential and time-bounded
# --------------------------------------------------------------------------

class GhError(Exception):
    pass


class Github:
    def __init__(self, repo):
        self.repo = repo

    def _run(self, args, data=None, binary=False):
        try:
            r = subprocess.run(["gh"] + args, input=data, capture_output=True,
                               timeout=CALL_TIMEOUT, text=not binary)
        except subprocess.TimeoutExpired:
            raise GhError("gh %s: timed out after %ss" % (" ".join(args[:2]), CALL_TIMEOUT))
        if r.returncode != 0:
            err = r.stderr if not binary else r.stderr.decode("utf-8", "replace")
            raise GhError("gh %s: %s" % (" ".join(args[:2]), err.strip()[:300]))
        return r.stdout

    def api(self, path, method="GET", body=None):
        args = ["api", "-X", method, path]
        if body is not None:
            args += ["--input", "-"]
        out = self._run(args, data=json.dumps(body) if body is not None else None)
        return json.loads(out) if out.strip() else None

    def raw(self, path):
        return self._run(["api", path], binary=True)

    def default_branch(self):
        return self.api("repos/%s" % self.repo)["default_branch"]

    def tree(self, ref):
        d = self.api("repos/%s/git/trees/%s?recursive=1" % (self.repo, ref))
        if d.get("truncated"):
            print("note: repository tree truncated by the API; path resolution may miss files", file=sys.stderr)
        return [e["path"] for e in d.get("tree") or [] if e.get("type") == "blob"]

    def last_green(self, workflow, branch):
        d = self.api("repos/%s/actions/workflows/%s/runs?branch=%s&status=success&per_page=1"
                     % (self.repo, workflow, branch))
        runs = d.get("workflow_runs") or []
        return runs[0]["created_at"] if runs else None

    def merged_since(self, branch, since):
        out, page = [], 1
        while True:
            d = self.api("repos/%s/pulls?state=closed&base=%s&sort=updated&direction=desc&per_page=100&page=%d"
                         % (self.repo, branch, page))
            if not d:
                break
            for p in d:
                if p.get("merged_at") and p["merged_at"] >= since:
                    out.append({"number": p["number"], "title": p["title"], "url": p["html_url"],
                                "head_sha": p["head"]["sha"], "merged_at": p["merged_at"]})
            # Sorted by update time: once a page's last entry predates the
            # window, no later page can hold a merge inside it.
            if d[-1]["updated_at"] < since or len(d) < 100:
                break
            page += 1
        return sorted(out, key=lambda p: p["merged_at"])

    def pr_files(self, number):
        out, page = [], 1
        while True:
            d = self.api("repos/%s/pulls/%d/files?per_page=100&page=%d" % (self.repo, number, page))
            out += [f["filename"] for f in d or []]
            if not d or len(d) < 100 or page >= 30:
                return out
            page += 1

    def selection_record(self, head_sha, workflow, artifact):
        q = "head_sha=%s&event=pull_request&per_page=20" % head_sha
        path = ("repos/%s/actions/workflows/%s/runs?%s" % (self.repo, workflow, q) if workflow
                else "repos/%s/actions/runs?%s" % (self.repo, q))
        runs = sorted((self.api(path) or {}).get("workflow_runs") or [],
                      key=lambda r: r["created_at"], reverse=True)
        for run in runs:
            arts = self.api("repos/%s/actions/runs/%d/artifacts?name=%s" % (self.repo, run["id"], artifact))
            for a in (arts or {}).get("artifacts") or []:
                if a.get("expired"):
                    continue
                if int(a.get("size_in_bytes") or 0) > MAX_ARTIFACT_BYTES:
                    raise ValueError("artifact %s is %s bytes" % (a["id"], a.get("size_in_bytes")))
                blob = self.raw("repos/%s/actions/artifacts/%d/zip" % (self.repo, a["id"]))
                if len(blob) > MAX_ARTIFACT_BYTES:
                    raise ValueError("artifact %s download is %d bytes" % (a["id"], len(blob)))
                with zipfile.ZipFile(io.BytesIO(blob)) as z:
                    info = z.getinfo("ci-selection.json")  # the exact entry, no fallback
                    if info.file_size > MAX_RECORD_BYTES:
                        raise ValueError("ci-selection.json is %d bytes" % info.file_size)
                    return normalise_record(json.loads(z.read(info).decode("utf-8")))
        return None

    def ensure_label(self):
        try:
            self.api("repos/%s/labels/%s" % (self.repo, LABEL))
        except GhError:
            self.api("repos/%s/labels" % self.repo, "POST",
                     {"name": LABEL, "color": LABEL_COLOR,
                      "description": "A test the fast CI tier did not select broke on the default branch"})

    def open_issues(self):
        out, page = [], 1
        while True:
            d = self.api("repos/%s/issues?state=open&labels=%s&per_page=100&page=%d" % (self.repo, LABEL, page))
            out += d or []
            if not d or len(d) < 100:
                return out
            page += 1

    def comments(self, number):
        return self.api("repos/%s/issues/%d/comments?per_page=100" % (self.repo, number)) or []

    def create_issue(self, title, body):
        return self.api("repos/%s/issues" % self.repo, "POST", {"title": title, "body": body, "labels": [LABEL]})

    def comment(self, number, body):
        return self.api("repos/%s/issues/%d/comments" % (self.repo, number), "POST", {"body": body})


def by_bot(item):
    """Markers count only when a bot wrote them: anyone can comment the marker
    text by hand, and a hand-written one would otherwise suppress a report."""
    user = item.get("user") or {}
    return user.get("type") == "Bot" or str(user.get("login", "")).endswith("[bot]")


def file_decision(gh, decision, existing, run_url, dry_run):
    title, body = render_issue(decision, run_url)
    mark = marker_for(decision["test"])
    occ = occurrence_marker(decision["test"], decision["prs"])
    issue = next((i for i in existing if by_bot(i) and mark in (i.get("body") or "")), None)
    if issue is None:
        if dry_run:
            print("--- would OPEN: %s\n%s\n" % (title, body))
            return "would-open"
        made = gh.create_issue(title, body)
        existing.append(made)
        print("opened #%s %s" % (made["number"], title))
        return "opened"
    seen = occ in (issue.get("body") or "") or any(
        by_bot(c) and occ in (c.get("body") or "") for c in gh.comments(issue["number"]))
    if seen:
        print("already recorded on #%s: %s" % (issue["number"], decision["test"]))
        return "seen"
    if dry_run:
        print("--- would COMMENT on #%s\n%s\n" % (issue["number"], render_comment(decision, run_url)))
        return "would-comment"
    gh.comment(issue["number"], render_comment(decision, run_url))
    print("commented on #%s %s" % (issue["number"], title))
    return "commented"


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY"))
    ap.add_argument("--branch", default="", help="default branch (read from the API when empty)")
    ap.add_argument("--junit", action="append", default=[], help="JUnit XML glob (repeatable, ** allowed)")
    ap.add_argument("--failed-list", default="", help="file with one failing test path per line")
    ap.add_argument("--since", default="", help="ISO time; PRs merged at or after it are the window")
    ap.add_argument("--t3-workflow", default="", help="workflow file whose last green run starts the window")
    ap.add_argument("--window-days", type=int, default=7, help="window when no green T3 is found")
    ap.add_argument("--tiered-workflow", default="", help="PR workflow file that uploads the record (empty: any)")
    ap.add_argument("--artifact", default="ci-selection")
    ap.add_argument("--tree-ref", default=os.environ.get("GITHUB_SHA", ""), help="ref whose tree resolves paths")
    ap.add_argument("--run-url", default="")
    ap.add_argument("--summary", default=os.environ.get("GITHUB_STEP_SUMMARY", ""))
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args(argv)
    if not a.repo:
        ap.error("--repo is required outside Actions")
    if not a.junit and not a.failed_list:
        ap.error("give --junit and/or --failed-list")

    gh = Github(a.repo)
    try:
        branch = a.branch or gh.default_branch()
        index = Index(gh.tree(a.tree_ref or branch))
    except GhError as e:
        print("error: %s" % e, file=sys.stderr)
        return 1

    failing = set()
    files = sorted({f for g in a.junit for f in glob.glob(g, recursive=True)})
    total = 0
    for f in files:
        try:
            size = os.path.getsize(f)
            if size > MAX_JUNIT_BYTES or total + size > MAX_JUNIT_TOTAL_BYTES:
                print("warning: %s: over the size budget, skipped" % f, file=sys.stderr)
                continue
            total += size
            with open(f, encoding="utf-8") as fh:
                text = fh.read()
            # JUnit needs no DTD; refusing one closes entity expansion
            # whatever expat version the runner ships.
            if "<!DOCTYPE" in text or "<!ENTITY" in text:
                print("warning: %s: declares a DTD or entity, skipped" % f, file=sys.stderr)
                continue
            failing.update(parse_junit(text, index))
        except (OSError, ElementTree.ParseError, ValueError) as e:
            print("warning: %s: %s" % (f, e), file=sys.stderr)
    if a.failed_list:
        with open(a.failed_list, encoding="utf-8") as fh:
            for line in fh:
                if line.strip() and not line.startswith("#"):
                    failing.update(resolve(line.strip(), index))
    print("junit files %d, failing tests %d" % (len(files), len(failing)))
    if not failing:
        return 0

    since = a.since
    try:
        if not since and a.t3_workflow:
            since = gh.last_green(a.t3_workflow, branch) or ""
        if not since:
            since = (datetime.now(timezone.utc) - timedelta(days=a.window_days)).strftime("%Y-%m-%dT%H:%M:%SZ")
            print("no green T3 found; window is the last %d days" % a.window_days)
        prs = gh.merged_since(branch, since)
        print("window since %s: %d merged PRs" % (since, len(prs)))
        for p in prs:
            try:
                p["record"] = gh.selection_record(p["head_sha"], a.tiered_workflow, a.artifact)
            except Exception as e:  # noqa: BLE001 - one bad record must not stop the check
                print("warning: #%d: no record (%s)" % (p["number"], e), file=sys.stderr)
                p["record"] = None
            if p["record"] is None:
                p["files"] = gh.pr_files(p["number"])
    except GhError as e:
        print("error: %s" % e, file=sys.stderr)
        return 1

    decisions = [attribute(t, prs) for t in sorted(failing)]
    counts = {}
    for d in decisions:
        counts[d["outcome"]] = counts.get(d["outcome"], 0) + 1
    misses = [d for d in decisions if d["outcome"] == "miss"]
    results = []
    if misses:
        try:
            if not a.dry_run:
                gh.ensure_label()
            existing = gh.open_issues()
            for d in misses:
                results.append((d["test"], file_decision(gh, d, existing, a.run_url, a.dry_run)))
        except GhError as e:
            print("error: %s" % e, file=sys.stderr)
            return 1

    lines = ["## Selection-miss check", "", "Window: PRs merged since `%s` (%d)" % (since, len(prs)), "",
             "| outcome | tests |", "|---|---|"]
    lines += ["| %s | %d |" % (k, v) for k, v in sorted(counts.items())]
    lines += ["", "| test | outcome | PRs |", "|---|---|---|"]
    for d in decisions:
        lines.append("| `%s` | %s | %s |" % (d["test"], d["outcome"] + ("/" + d["severity"] if d.get("severity") else ""),
                                            " ".join("#%s" % r["number"] for r in d["prs"])))
    text = "\n".join(lines)
    print(text)
    if a.summary:
        with open(a.summary, "a", encoding="utf-8") as fh:
            fh.write(text + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
