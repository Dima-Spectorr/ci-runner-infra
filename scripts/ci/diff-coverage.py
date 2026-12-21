#!/usr/bin/env python3
# =============================================================================
# diff-coverage.py — did the selected tests execute every changed line? (#1886)
#
# USAGE
#   python3 diff-coverage.py --selection ci-selection.json --base REF
#                            --coverage-dir DIR [--root .] [--config FILE]
#                            [--today YYYY-MM-DD] [--output FILE]
#
#   Reads the coverage the T1 run wrote under --coverage-dir (run-selection.py
#   --coverage: one numbered directory per target, holding lcov or a Go
#   coverprofile and a `package` file naming the target's package), and the
#   lines the pull request added (`git diff --find-renames -U0 <merge
#   base>..HEAD`: a moved file counts only its edited lines). Adds a
#   `diff_coverage` object to the selection record and exits 1 when a changed
#   executable line of real code ran in no selected test, unless a waiver
#   that has not expired covers its file.
#
# WHY
#   Selection decides what runs; nothing proved what ran touched the change.
#   An unexecuted changed line is either a selection miss (the test exists
#   and was not selected: widen) or a missing test (the PR is not ready).
#   This is what proves the new button is exercised, not a convention.
#
# WHAT COUNTS (claude-config reference/ci-incremental.md § Impact selection)
#   Real code only: source files (TS/JS, Vue, Svelte, Python, Go) minus test
#   files, generated code, configs, declaration files and TYPE-ONLY modules.
#   A line is executable when the coverage report instruments it: v8 and
#   istanbul list only lines that emit JavaScript, so an interface member or
#   a type annotation in a loaded file is absent and never counted. A file no
#   selected test loaded at all counts every changed non-blank, non-comment
#   line - unless it is type-only, which no runtime can execute (and which no
#   runtime loads: `import type` is erased, so such a file is never in a
#   report).
#
# THE INVARIANT
#   Unknown is never a pass. A report that cannot be read, a missing
#   coverage directory or an unreadable diff is `error`, exit 1. A repository
#   that has not declared `diffCoverage` gets `off`, exit 0, and nothing else
#   changes.
#
# DEFERRED
#   A custom t1-command that hands the selection to T2 without running it
#   (a selection over its own ceiling) writes <coverage-dir>/deferred holding
#   why. That is `not-run` with the reason, exit 0, like a `full` verdict:
#   nothing ran, so there is nothing to measure. An EMPTY `deferred` is
#   `error` - a skip must say why.
#
# GENERIC: no repository, customer or cloud literal.
# =============================================================================
import datetime
import importlib.util
import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SOURCE_EXTS = (".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs",
               ".vue", ".svelte", ".py", ".go")
DEFAULT_EXCLUDE = [
    "**/*.d.ts", "**/*.d.mts", "**/*.d.cts",
    "**/generated/**", "**/__generated__/**", "**/*.generated.*", "**/*.gen.*", "**/*_pb2.py", "**/*.pb.go",
    "**/*.config.*", "**/*.conf.*", "**/vite.*", "**/vitest.*", "**/jest.*", "**/playwright.*",
    "**/conftest.py", "**/setup.py", "**/__init__.py",
    "**/node_modules/**", "**/dist/**", "**/build/**", "**/coverage/**", "**/vendor/**",
    "**/test-support/**", "**/testdata/**", "**/fixtures/**", "**/__mocks__/**", "**/mocks/**",
]


def load_selector():
    spec = importlib.util.spec_from_file_location("select_tests", os.path.join(HERE, "select-tests.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class CovError(Exception):
    pass


def git(root, *args):
    p = subprocess.run(["git"] + list(args), cwd=root, capture_output=True, check=False)
    if p.returncode != 0:
        raise CovError("git %s exited %d: %s" % (args[0], p.returncode, p.stderr.decode(errors="replace")[:300]))
    return p.stdout.decode("utf-8", errors="replace")


def added_lines(root, base):
    # Rename detection (#1920): a moved file contributes only the lines that
    # changed at its new path - a pure rename has no hunk and counts 0, so a
    # service split does not fail on test gaps older than the move. Default
    # similarity (50%); no copy detection, so a copy is still new code.
    mb = git(root, "merge-base", base, "HEAD").strip()
    out = git(root, "-c", "core.quotepath=off", "diff", "--find-renames", "--no-ext-diff",
              "--src-prefix=a/", "--dst-prefix=b/", "-U0", mb, "HEAD")
    files, cur, header = {}, None, False
    for line in out.splitlines():
        # A `+++ ` line is a header only between `diff --git` and the first
        # hunk: an added line whose text starts with `++ ` reads the same.
        # A pure rename has no `+++` line at all, so every file starts unset.
        if line.startswith("diff --git "):
            header, cur = True, None
            continue
        if header and line.startswith("+++ "):
            path = line[4:].rstrip("\t")
            if path.startswith('"') and path.endswith('"'):
                path = path[1:-1].encode("latin-1", "backslashreplace").decode("unicode_escape").encode("latin-1").decode("utf-8", "replace")
            if path == "/dev/null":
                cur = None
            elif path.startswith("b/"):
                cur = path[2:]
            else:
                raise CovError("cannot read the diff header %r" % line)
            continue
        m = re.match(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@", line) if line.startswith("@@") else None
        if m:
            header = False
        if m and cur:
            n, c = int(m.group(1)), int(m.group(2) if m.group(2) is not None else 1)
            if c:
                files.setdefault(cur, set()).update(range(n, n + c))
    return files


# --- coverage readers -----------------------------------------------------------
def read_lcov(text, pkg, root, tracked):
    cov, cur = {}, None
    for line in text.splitlines():
        if line.startswith("SF:"):
            cur = resolve(line[3:].strip(), pkg, root, tracked)
            if cur:
                cov.setdefault(cur, {})
        elif line.startswith("DA:") and cur:
            parts = line[3:].split(",")
            if len(parts) < 2:
                raise CovError("lcov: malformed %r" % line)
            ln, hits = int(parts[0]), int(float(parts[1]))
            cov[cur][ln] = max(cov[cur].get(ln, 0), hits)
        elif line.startswith("end_of_record"):
            cur = None
    return cov


GO_LINE_RE = re.compile(r"^(.+?):(\d+)\.\d+,(\d+)\.\d+ \d+ (\d+)$")


def read_goprofile(text, pkg, root, tracked):
    cov = {}
    for line in text.splitlines()[1:]:
        if not line.strip():
            continue
        m = GO_LINE_RE.match(line)
        if not m:
            raise CovError("coverprofile: malformed %r" % line)
        f = resolve(m.group(1), pkg, root, tracked)
        if not f:
            continue
        d = cov.setdefault(f, {})
        for ln in range(int(m.group(2)), int(m.group(3)) + 1):
            d[ln] = max(d.get(ln, 0), int(m.group(4)))
    return cov


_RESOLVED = {}
_GO_MODULES = {}


def go_modules(root, tracked):
    if root not in _GO_MODULES:
        mods = {}
        for t in tracked:
            if t == "go.mod" or t.endswith("/go.mod"):
                try:
                    with open(os.path.join(root, t), encoding="utf-8") as fh:
                        m = re.search(r"^module\s+(\S+)", fh.read(), re.M)
                except OSError:
                    m = None
                if m:
                    mods[m.group(1)] = os.path.dirname(t)
        _GO_MODULES[root] = mods
    return _GO_MODULES[root]


def resolve(path, pkg, root, tracked):
    key = (path, pkg, root)
    if key not in _RESOLVED:
        _RESOLVED[key] = _resolve(path, pkg, root, tracked)
    return _RESOLVED[key]


def _resolve(path, pkg, root, tracked):
    """A report's path -> a tracked repository-relative file, or None."""
    p = path.replace("\\", "/")
    if os.path.isabs(path):
        try:
            p = os.path.relpath(path, root).replace(os.sep, "/")
        except ValueError:
            p = path.replace("\\", "/")
    # The package's own file first: a relative path in a package's report
    # names that package's file, never a root file with the same tail.
    cands = ([pkg + "/" + p] if pkg not in ("", ".") and not os.path.isabs(path) else []) + [p]
    for mod, d in go_modules(root, tracked).items():
        if p.startswith(mod + "/"):
            cands.insert(0, (d + "/" if d else "") + p[len(mod) + 1:])
    for cand in cands:
        cand = os.path.normpath(cand).replace(os.sep, "/")
        if cand in tracked:
            return cand
    # A Go import path (module/dir/file.go) or a path from another checkout:
    # the longest tracked suffix wins, and an ambiguous one is no match.
    hits = [t for t in tracked if p.endswith("/" + t)]
    return max(hits, key=len) if hits and len([h for h in hits if len(h) == max(map(len, hits))]) == 1 else None


def read_reports(cov_dir, root, tracked, extra_globs, mod):
    if not os.path.isdir(cov_dir):
        raise CovError("coverage directory %s does not exist: the selected tests wrote no coverage" % cov_dir)
    cov, n = {}, 0
    pkgs = {}
    for d, _, names in sorted(os.walk(cov_dir)):
        # The package is named by the nearest `package` file at or above the
        # report: run-selection.py writes it beside the runner's report dir.
        if "package" in names:
            with open(os.path.join(d, "package"), encoding="utf-8") as fh:
                pkgs[d] = fh.read().strip() or "."
        up, pkg = d, "."
        while True:
            if up in pkgs:
                pkg = pkgs[up]
                break
            if os.path.normpath(up) == os.path.normpath(cov_dir):
                break
            up = os.path.dirname(up)
        for nm in names:
            full = os.path.join(d, nm)
            rel = os.path.relpath(full, cov_dir).replace(os.sep, "/")
            text = None
            if nm.endswith(".info") or nm == "lcov.info" or mod.matches_any(rel, extra_globs or []):
                with open(full, encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
                empty = not [x for x in text.splitlines() if x.strip() and not x.startswith("TN:")]
                part = read_lcov(text, pkg, root, tracked) if "SF:" in text or empty else None
            elif nm.endswith((".out", ".cov", ".coverprofile")):
                with open(full, encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
                part = read_goprofile(text, pkg, root, tracked) if text.startswith("mode:") else None
            else:
                continue
            if part is None:
                raise CovError("%s is neither lcov nor a Go coverprofile" % rel)
            n += 1
            for f, lines in part.items():
                dst = cov.setdefault(f, {})
                for ln, h in lines.items():
                    dst[ln] = max(dst.get(ln, 0), h)
    if n == 0:
        raise CovError("no coverage report under %s" % cov_dir)
    return cov, n


# --- what counts as real code -----------------------------------------------------
_TS_COMMENTS = re.compile(r"/\*.*?\*/|//[^\n]*", re.S)


def type_only(text):
    """A TS module that declares only types: nothing in it can execute."""
    t = _TS_COMMENTS.sub("", text)
    t = re.sub(r"(['\"`])(?:\\.|(?!\1).)*\1", "''", t)
    prev = None
    while prev != t:   # collapse every balanced group, innermost first
        prev = t
        # A group already collapsed (`{}`, `()`, `[]`) is opaque content: an
        # interface whose member returns `Promise<{ rows: R[] }>` must still
        # collapse to `{}` on the next pass (#46256), not stall at the outer
        # brace and read as code.
        t = re.sub(r"\{(?:[^{}]|\{\})*\}", "{}", t)
        t = re.sub(r"\((?:[^()]|\(\))*\)", "()", t)
        t = re.sub(r"\[(?:[^\[\]]|\[\])*\]", "[]", t)
    t = re.sub(r"\b(export\s+)?(declare\s+)?interface\s+\w+[^{;]*\{\}\s*;?", "", t)
    t = re.sub(r"\b(export\s+)?(declare\s+)?type\s+\w+[^=;{]*=[^;\n]*(\n\s*[|&][^;\n]*)*;?", "", t)
    t = re.sub(r"\b(import|export)\s+type\b[^;\n]*;?", "", t)
    t = re.sub(r"\bexport\s*\{\}\s*;?", "", t)
    return not t.strip()


def comment_or_blank(line, ext):
    s = line.strip()
    if not s or s in ("{", "}", "};", ")", ");", "],", "]", "});", "})", "*/"):
        return True
    if ext == ".py":
        return s.startswith("#")
    return s.startswith(("//", "/*", "*", "<!--"))


def compress(lines):
    out, start, prev = [], None, None
    for n in sorted(lines):
        if start is None:
            start = prev = n
        elif n == prev + 1:
            prev = n
        else:
            out.append("%d" % start if start == prev else "%d-%d" % (start, prev))
            start = prev = n
    if start is not None:
        out.append("%d" % start if start == prev else "%d-%d" % (start, prev))
    return out


def evaluate(root, rec, config, added, cov, today, mod):
    dc = config.get("diffCoverage") or {}
    test_globs = config.get("testGlobs") or mod.DEFAULT_TEST_GLOBS
    e2e = [g for r in config.get("routes") or [] for g in r.get("e2e") or []]
    include = dc.get("include") or ["**/*" + e for e in SOURCE_EXTS]
    exclude = DEFAULT_EXCLUDE + (dc.get("exclude") or []) + (config.get("exclude") or []) + test_globs + e2e
    db = config.get("db") or {}
    exclude += db.get("migrations") or []
    waivers = [mod.parse_waiver(w) for w in dc.get("waivers") or []]
    active = [w for w in waivers if w[2] >= today]
    expired = [w for w in waivers if w[2] < today]
    result = {"status": "pass", "checked_lines": 0, "covered_lines": 0, "uncovered": [],
              "waived": [], "expired_waivers": ["%s|%s|%s" % w for w in expired], "skipped": []}
    for f in sorted(added):
        if not f.endswith(SOURCE_EXTS) or not os.path.isfile(os.path.join(root, f)):
            continue
        if not mod.matches_any(f, include) or mod.matches_any(f, exclude):
            result["skipped"].append({"file": f, "why": "not real code (config, generated, test, migration)"})
            continue
        with open(os.path.join(root, f), encoding="utf-8", errors="replace") as fh:
            text = fh.read()
        src = text.splitlines()
        ext = os.path.splitext(f)[1]
        data = cov.get(f)
        if data is None and ext in (".ts", ".mts", ".cts", ".tsx") and type_only(text):
            result["skipped"].append({"file": f, "why": "type-only module"})
            continue
        miss, checked = set(), 0
        for ln in sorted(added[f]):
            if ln > len(src):
                continue
            if data is None:
                if comment_or_blank(src[ln - 1], ext):
                    continue
                checked += 1
                miss.add(ln)
            elif ln in data:
                checked += 1
                if data[ln] == 0:
                    miss.add(ln)
        result["checked_lines"] += checked
        result["covered_lines"] += checked - len(miss)
        if not miss:
            continue
        entry = {"file": f, "lines": compress(miss),
                 "why": "no selected test loaded this file" if data is None else "instrumented, never executed"}
        w = next((w for w in active if mod.glob_re(w[0]).match(f)), None)
        if w:
            entry["waiver"] = {"issue": w[1], "until": w[2]}
            result["waived"].append(entry)
        else:
            result["uncovered"].append(entry)
    if result["uncovered"]:
        result["status"] = "fail"
    return result


def main(argv):
    import argparse
    ap = argparse.ArgumentParser(description="changed-line coverage of a T1 selection")
    ap.add_argument("--selection", required=True)
    ap.add_argument("--base", required=True)
    ap.add_argument("--coverage-dir", required=True)
    ap.add_argument("--root", default=".")
    ap.add_argument("--config", default=None)
    ap.add_argument("--today", default=None)
    ap.add_argument("--output", default=None)
    a = ap.parse_args(argv)
    root = os.path.abspath(a.root)
    with open(a.selection, encoding="utf-8") as fh:
        rec = json.load(fh)
    mod = load_selector()
    try:
        config, _ = mod.load_config(a.config or os.path.join(root, ".github", "ci-select.yml"))
        dc = config.get("diffCoverage")
        if dc is None or dc.get("enabled") is False:
            res = {"status": "off"}
        elif rec.get("verdict") != "targets":
            res = {"status": "not-run", "reason": "verdict %s: T1 ran no selection" % rec.get("verdict")}
        elif os.path.isfile(os.path.join(a.coverage_dir, "deferred")):
            with open(os.path.join(a.coverage_dir, "deferred"), encoding="utf-8", errors="replace") as fh:
                why = " ".join(fh.read().split())[:500]
            if not why:
                raise CovError("%s/deferred is empty: a T1 command that ran nothing must say why" % a.coverage_dir)
            res = {"status": "not-run", "reason": "the T1 command deferred the selection: " + why}
        else:
            today = a.today or datetime.date.today().isoformat()
            tracked = set(git(root, "ls-files").splitlines())
            if rec.get("targets"):
                cov, n = read_reports(a.coverage_dir, root, tracked, dc.get("reports"), mod)
            else:
                # Nothing ran, so nothing wrote a report: changed code still
                # fails below as "no selected test loaded this file".
                cov, n = {}, 0
            res = evaluate(root, rec, config, added_lines(root, a.base), cov, today, mod)
            res["reports"] = n
    except Exception as exc:  # unknown is never a pass
        res = {"status": "error", "reason": "%s: %s" % (type(exc).__name__, exc)}
    rec["diff_coverage"] = res
    text = json.dumps(rec, indent=2, sort_keys=True)
    if a.output:
        with open(a.output, "w", encoding="utf-8") as fh:
            fh.write(text + "\n")
    st = res["status"]
    if st in ("off", "not-run"):
        print("diff-coverage: %s%s" % (st, " - " + res.get("reason", "") if res.get("reason") else ""))
        return 0
    if st == "error":
        print("::error title=changed-line coverage::%s" % res["reason"])
        return 1
    print("diff-coverage: %d of %d changed executable line(s) ran" % (res["covered_lines"], res["checked_lines"]))
    for w in res["expired_waivers"]:
        print("::warning title=changed-line coverage::waiver expired, no longer applied: %s" % w)
    for e in res["waived"]:
        print("::warning title=changed-line coverage::%s lines %s waived until %s (%s)"
              % (e["file"], ",".join(e["lines"]), e["waiver"]["until"], e["waiver"]["issue"]))
    for e in res["uncovered"]:
        print("::error file=%s,line=%s,title=changed-line coverage::lines %s ran in no selected test (%s)"
              % (e["file"], e["lines"][0].split("-")[0], ",".join(e["lines"]), e["why"]))
    if st == "fail":
        print("A changed line no selected test executed is a selection miss (add the test to the selection: "
              "alwaysRun or an import) or a missing test. A waiver in ci-select.yml diffCoverage.waivers "
              "names the tracking issue and an expiry date: '<glob>|#<issue>|<YYYY-MM-DD>'.")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
