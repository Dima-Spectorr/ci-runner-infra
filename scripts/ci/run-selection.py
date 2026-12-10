#!/usr/bin/env python3
# =============================================================================
# run-selection.py — run a select-tests.py selection with each package's own
# test runner (T1 of docs/ci-tiered-model.md).
#
# USAGE
#   python3 run-selection.py <ci-selection.json> [--root DIR] [--dry-run]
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
# =============================================================================
import json
import os
import shlex
import subprocess
import sys


def commands(rec):
    out = []
    for t in rec.get("targets", []):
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
        out.append((pkg, cmd))
    return out


def main(argv):
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("selection")
    ap.add_argument("--root", default=".")
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args(argv)
    with open(a.selection, encoding="utf-8") as fh:
        rec = json.load(fh)
    if rec.get("verdict") != "targets":
        print("run-selection: verdict %s — nothing to run here" % rec.get("verdict"))
        return 0
    failed = []
    for pkg, cmd in commands(rec):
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
