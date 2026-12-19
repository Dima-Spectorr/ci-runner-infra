#!/usr/bin/env python3
# =============================================================================
# run-selection.py — run a select-tests.py selection with each package's own
# test runner (T1 of docs/ci-tiered-model.md).
#
# USAGE
#   python3 run-selection.py <ci-selection.json> [--root DIR] [--dry-run]
#                            [--coverage DIR]
#
# One invocation per target, from the target's package directory:
#
#   vitest  npx --no-install vitest run --passWithNoTests <files...>
#   jest    npx --no-install jest --passWithNoTests --runTestsByPath <files...>
#   node-test  node --test <files...>   (no files: npm test, the package's own run)
#   go      go test [-tags <goTags>] <package dirs...>
#   pytest  python3 -m pytest <files...>
#
# An empty `files` list runs the whole package (the selector could not narrow
# below it). A `tool: unknown` target is an ERROR, not a skip: a test the
# selector chose that nothing runs is the silent-narrow failure, so a repository
# whose runner is not recognised passes its own `t1-command` instead.
#
# Every target runs even after one fails, so the first red run reports every
# red target at once; the exit status is 1 if any failed. A verdict other than
# `targets` runs nothing and exits 0 — the workflow does not call T1 then.
#
# --coverage DIR (changed-line coverage, #1886): each target also writes its
# coverage to DIR/<n>/ (lcov; a coverprofile for go) beside a `package` file
# naming its package, for diff-coverage.py. Thresholds a package declares are
# zeroed for this run: a selection covers a slice of the package by design,
# and the changed-line gate is the threshold that matters here.
# =============================================================================
import json
import os
import shlex
import shutil
import subprocess
import sys


def coverage_args(tool, out_dir):
    d = os.path.abspath(out_dir)
    if tool == "vitest":
        return ["--coverage.enabled=true", "--coverage.reporter=lcov", "--coverage.reportsDirectory=" + d,
                "--coverage.allowExternal=true",
                "--coverage.thresholds.lines=0", "--coverage.thresholds.functions=0",
                "--coverage.thresholds.branches=0", "--coverage.thresholds.statements=0"]
    if tool == "jest":
        return ["--coverage", "--coverageReporters=lcov", "--coverageDirectory=" + d, "--coverageThreshold={}"]
    if tool == "node-test":
        return ["--experimental-test-coverage", "--test-reporter=spec", "--test-reporter-destination=stdout",
                "--test-reporter=lcov", "--test-reporter-destination=" + os.path.join(d, "lcov.info")]
    if tool == "pytest":
        return ["--cov", "--cov-report=lcov:" + os.path.join(d, "lcov.info"), "--cov-fail-under=0"]
    if tool == "go":
        return ["-coverpkg=./...", "-coverprofile=" + os.path.join(d, "cover.out")]
    return []


def commands(rec, coverage=None):
    out = []
    for n, t in enumerate(rec.get("targets", [])):
        tool, pkg, files = t.get("tool"), t.get("package") or ".", t.get("files") or []
        # The selector refuses these; a hand-edited record must not get past
        # here with an option dressed as a path (#1806).
        bad = [f for f in files if f.startswith("-")]
        if bad:
            raise SystemExit("run-selection: %r in package %r starts with '-'" % (bad[0], pkg))
        if tool == "vitest":
            cmd = ["npx", "--no-install", "vitest", "run", "--passWithNoTests"] + files
        elif tool == "jest":
            cmd = ["npx", "--no-install", "jest", "--passWithNoTests"]
            cmd += (["--runTestsByPath"] + files) if files else []
        elif tool == "node-test":
            cmd = (["node", "--test"] + files) if files else ["npm", "test"]
        elif tool == "go":
            cmd = ["go", "test"] + (["-tags", t["tags"]] if t.get("tags") else []) + (files or ["./..."])
        elif tool == "pytest":
            cmd = ["python3", "-m", "pytest"] + files
        else:
            raise SystemExit(
                "run-selection: target %r in package %r has no known runner; "
                "pass t1-command to run it" % (tool, pkg))
        if coverage:
            # <n>/package names the package; the runner writes into
            # <n>/report, which vitest and jest clean before they start.
            d = os.path.join(coverage, str(n))
            extra = coverage_args(tool, os.path.join(d, "report"))
            if tool == "node-test" and not files:
                raise SystemExit("run-selection: --coverage needs files for node-test target %r "
                                 "(npm test runs the package's own command)" % pkg)
            # Options before the paths: `go test` and `node --test` read flags
            # only ahead of their positional arguments.
            cmd = cmd[:2] + extra + cmd[2:] if tool in ("go", "node-test") else cmd + extra
            out.append((pkg, cmd, d))
        else:
            out.append((pkg, cmd, None))
    return out


def main(argv):
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("selection")
    ap.add_argument("--root", default=".")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--coverage", default=None,
                    help="write each target's coverage under this directory (diff-coverage.py)")
    a = ap.parse_args(argv)
    with open(a.selection, encoding="utf-8") as fh:
        rec = json.load(fh)
    if rec.get("verdict") != "targets":
        print("run-selection: verdict %s — nothing to run here" % rec.get("verdict"))
        return 0
    failed = []
    if a.coverage and not a.dry_run:
        # A report left by an earlier run must never count for this one.
        shutil.rmtree(a.coverage, ignore_errors=True)
    for pkg, cmd, cov_dir in commands(rec, a.coverage):
        if cov_dir and not a.dry_run:
            # go -coverprofile and node --test-reporter-destination create no
            # parent directory; vitest/jest/coverage.py recreate it after a clean.
            os.makedirs(os.path.join(cov_dir, "report"), exist_ok=True)
            with open(os.path.join(cov_dir, "package"), "w", encoding="utf-8") as fh:
                fh.write(pkg + "\n")
        line = "(cd %s && %s)" % (shlex.quote(pkg), " ".join(shlex.quote(c) for c in cmd))
        print(line, flush=True)
        if a.dry_run:
            continue
        print("::group::%s" % line, flush=True)
        rc = subprocess.run(cmd, cwd=os.path.join(a.root, pkg), check=False).returncode
        print("::endgroup::", flush=True)
        if rc != 0:
            failed.append(line)
            print("::error title=T1 impact::%s exited %d" % (line, rc), flush=True)
    if failed:
        print("run-selection: %d target(s) failed" % len(failed))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
