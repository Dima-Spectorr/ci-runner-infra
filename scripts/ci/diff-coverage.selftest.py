#!/usr/bin/env python3
# Self-test for diff-coverage.py (#1886) and run-selection.py --coverage.
#
# The dangerous direction is a PASS on a changed line nothing executed. So
# every case that must pass is paired with the near-identical case that must
# fail, and every unreadable input must come out `error` (exit 1), never `pass`.
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "diff-coverage.py")
RUNSEL = os.path.join(HERE, "run-selection.py")
PASS = FAIL = 0

CFG = """version: 1
diffCoverage:
  waivers: ['apps/web/src/legacy/**|#77|2099-01-01', 'apps/web/src/old/**|#78|2000-01-01']
routes:
  - app: apps/web
    framework: next-app
    e2e: ['e2e/**']
"""
BASE = {
    ".github/ci-select.yml": CFG,
    ".github/off.yml": "version: 1\n",
    ".github/empty-dc.yml": "version: 1\ndiffCoverage: {}\n",
    "package.json": '{"name": "fx"}\n',
    "apps/web/package.json": '{"name": "@fx/web", "devDependencies": {"vitest": "1"}}\n',
    "apps/web/src/button.tsx": "export function Button() {\n  return 1;\n}\n",
    "apps/web/src/types.ts": "export interface A { n: number }\n",
    "apps/web/src/legacy/old.ts": "export const x = 1;\n",
    "apps/web/src/old/older.ts": "export const y = 1;\n",
    "apps/web/vite.config.ts": "export default {};\n",
    "apps/web/src/button.test.tsx": "test('b', () => 1);\n",
    "svc/go.mod": "module example.invalid/svc\n",
    "svc/h.go": "package svc\n\nfunc H() int {\n\treturn 1\n}\n",
}
HEAD = {
    "apps/web/src/button.tsx": "export function Button() {\n  const label = 'go';\n  // a comment\n  return label;\n}\n",
    "apps/web/src/types.ts": "export interface A { n: number }\nexport type B = {\n  s: string;\n} | null;\nimport type { X } from './x';\n",
    "apps/web/src/legacy/old.ts": "export const x = 2;\n",
    "apps/web/src/old/older.ts": "export const y = 2;\n",
    "apps/web/vite.config.ts": "export default { a: 1 };\n",
    "apps/web/src/button.test.tsx": "test('b', () => 2);\n",
    "svc/h.go": "package svc\n\nfunc H() int {\n\treturn 2\n}\n",
}


def write(root, files):
    for rel, body in files.items():
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(body)


def git(root, *args):
    subprocess.run(["git", "-c", "user.email=t@example.invalid", "-c", "user.name=t"] + list(args),
                   cwd=root, check=True, capture_output=True)


def check(desc, cond, detail=None):
    global PASS, FAIL
    if cond:
        PASS += 1
    else:
        FAIL += 1
        print("FAIL: %s" % desc)
        if detail is not None:
            print("  " + json.dumps(detail)[:1500])


def lcov(path, entries):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        for sf, das in entries.items():
            fh.write("TN:\nSF:%s\n" % sf)
            for ln, h in das.items():
                fh.write("DA:%d,%d\n" % (ln, h))
            fh.write("end_of_record\n")


def run(root, cov, verdict="targets", config=None, today="2026-12-19", targets=None):
    sel = os.path.join(root, "..", "sel.json")
    if targets is None:
        targets = [{"package": "apps/web", "tool": "vitest", "files": ["src/button.test.tsx"]}]
    with open(sel, "w", encoding="utf-8") as fh:
        json.dump({"schema": 1, "verdict": verdict, "targets": targets}, fh)
    args = [sys.executable, TOOL, "--selection", sel, "--base", "base", "--coverage-dir", cov,
            "--root", root, "--today", today, "--output", sel]
    if config:
        args += ["--config", os.path.join(root, config)]
    p = subprocess.run(args, capture_output=True, text=True, check=False)
    with open(sel, encoding="utf-8") as fh:
        return p.returncode, json.load(fh)["diff_coverage"], p.stdout + p.stderr


def files_of(res, key):
    return [e["file"] for e in res.get(key, [])]


def cases(root, tmp):
    git(root, "init", "-q")
    write(root, BASE)
    git(root, "add", "-A")
    git(root, "commit", "-qm", "base")
    git(root, "tag", "base")
    write(root, HEAD)
    git(root, "add", "-A")
    git(root, "commit", "-qm", "head")

    good = {"apps/web/src/legacy/old.ts": {1: 0}, "apps/web/src/old/older.ts": {1: 1}}

    def cov_dir(name, button, extra=None, go=None):
        d = os.path.join(tmp, name)
        shutil.rmtree(d, ignore_errors=True)
        entries = dict(good)
        if button is not None:
            # package-relative, as vitest writes it, with the `package` file beside it
            entries["src/button.tsx"] = button
            del entries["apps/web/src/legacy/old.ts"]
            del entries["apps/web/src/old/older.ts"]
        lcov(os.path.join(d, "0", "report", "lcov.info"), {k: v for k, v in entries.items() if k.startswith("src/")})
        with open(os.path.join(d, "0", "package"), "w", encoding="utf-8") as fh:
            fh.write("apps/web\n")
        lcov(os.path.join(d, "1", "lcov.info"), dict({os.path.join(root, k): v for k, v in good.items()}, **(extra or {})))
        if go is not None:
            os.makedirs(os.path.join(d, "2"))
            with open(os.path.join(d, "2", "cover.out"), "w", encoding="utf-8") as fh:
                fh.write("mode: set\nexample.invalid/svc/h.go:3.14,5.2 1 %d\n" % go)
        return d

    rc, res, out = run(root, cov_dir("ok", {1: 1, 2: 1, 4: 1}, go=1))
    check("pass: every changed executable line ran (lcov package-relative + absolute, Go profile)",
          rc == 0 and res["status"] == "pass" and res["uncovered"] == [], res)
    check("pass: the type-only module and the config file are not real code",
          "apps/web/src/types.ts" in [s["file"] for s in res["skipped"]]
          and "apps/web/vite.config.ts" in [s["file"] for s in res["skipped"]]
          and "apps/web/src/button.test.tsx" in [s["file"] for s in res["skipped"]], res)
    check("pass: an active waiver holds a never-executed line, and says which issue",
          files_of(res, "waived") == ["apps/web/src/legacy/old.ts"]
          and res["waived"][0]["waiver"]["issue"] == "#77", res)

    rc, res, out = run(root, cov_dir("zero", {1: 1, 2: 0, 4: 1}, go=1))
    check("fail: an instrumented changed line with zero hits fails and is listed by line",
          rc == 1 and res["status"] == "fail" and res["uncovered"][0]["file"] == "apps/web/src/button.tsx"
          and res["uncovered"][0]["lines"] == ["2"], res)

    rc, res, out = run(root, cov_dir("go0", {1: 1, 2: 1, 4: 1}, go=0))
    check("fail: a Go statement block no test executed fails", rc == 1 and "svc/h.go" in files_of(res, "uncovered"), res)

    rc, res, out = run(root, cov_dir("unloaded", None, go=1))
    unc = {e["file"]: e for e in res.get("uncovered", [])}
    check("fail: a changed file no selected test loaded fails on its code lines, not its comment",
          rc == 1 and unc.get("apps/web/src/button.tsx", {}).get("lines") == ["2", "4"], res)

    rc, res, out = run(root, cov_dir("ok2", {1: 1, 2: 1, 4: 1}, go=1), today="2099-06-01")
    check("fail: an expired waiver is reported and no longer applied",
          rc == 1 and "apps/web/src/legacy/old.ts" in files_of(res, "uncovered")
          and any("#77" in w for w in res["expired_waivers"]), res)

    rc, res, out = run(root, os.path.join(tmp, "absent"))
    check("error: no coverage directory is an error, never a pass", rc == 1 and res["status"] == "error", res)

    # #1922: `diffCoverage: {}` is ON with every default - it measures, and with
    # no waivers the line ci-select.yml's waiver held now fails. Not `off`, and
    # not an `error` from a reader that cannot read `{}`.
    rc, res, out = run(root, cov_dir("empty-dc", {1: 1, 2: 1, 4: 1}, go=1), config=".github/empty-dc.yml")
    check("`diffCoverage: {}` is on with defaults: it measures, and no waiver applies",
          rc == 1 and res["status"] == "fail"
          and files_of(res, "uncovered") == ["apps/web/src/legacy/old.ts"]
          and res["waived"] == [] and "apps/web/vite.config.ts" in files_of(res, "skipped"), res)
    import importlib.util as _ilu
    _spec = _ilu.spec_from_file_location("select_tests_1922", os.path.join(HERE, "select-tests.py"))
    _sel = _ilu.module_from_spec(_spec)
    _spec.loader.exec_module(_sel)
    got = _sel.parse_yaml_subset("version: 1\ndiffCoverage: {}\nexclude: { }\n")
    check("subset reader: an empty flow mapping is an empty mapping, never None",
          got == {"version": 1, "diffCoverage": {}, "exclude": {}}, got)
    try:
        _sel.parse_yaml_subset("diffCoverage: {enabled: true}\n")
        bad = None
    except _sel.SelectError as e:
        bad = str(e)
    check("subset reader: a non-empty flow mapping is still an error", bad and "unsupported" in bad, bad)

    # #1888: the record T1 writes after running pull-request code never
    # replaces the select job's `ci-selection` artifact.
    with open(os.path.join(HERE, "..", "..", ".github", "workflows", "tiered-ci.yml"), encoding="utf-8") as fh:
        wf = fh.read()
    check("tiered-ci: coverage goes to its own artifact and nothing overwrites ci-selection",
          "name: ci-selection-coverage" in wf and "overwrite: true" not in wf
          and 'sel="$RUNNER_TEMP/coverage-record/ci-selection.json"' in wf, None)

    rc, res, out = run(root, os.path.join(tmp, "absent"), targets=[])
    check("no targets: no report is expected, and changed code still fails as unloaded (never error, never pass)",
          rc == 1 and res["status"] == "fail" and "apps/web/src/button.tsx" in files_of(res, "uncovered"), res)

    # added_lines: an added line whose text starts `++ ` shows as `+++ ...` in
    # the diff and must never be read as the next file's header.
    import importlib.util
    spec = importlib.util.spec_from_file_location("diff_coverage", TOOL)
    dc = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(dc)
    side = os.path.join(tmp, "side")
    os.makedirs(side)
    git(side, "init", "-q")
    write(side, {"notes.txt": "a\nb\nc\nd\n"})
    git(side, "add", "-A")
    git(side, "commit", "-qm", "base")
    git(side, "tag", "base")
    write(side, {"notes.txt": "a\n++ b/src/ghost.ts\nb\nc\nd\nz\n"})
    git(side, "commit", "-qam", "head")
    got = dc.added_lines(side, "base")
    check("added_lines: a `++ ` content line is not a file header", got == {"notes.txt": {2, 6}}, got)

    # #1920: a moved file counts only the lines edited at its new path. A
    # service split moves files across directories unchanged; old test gaps
    # in them must not fail T1.
    moves = os.path.join(tmp, "moves")
    os.makedirs(moves)
    git(moves, "init", "-q")
    body = "".join("export const v%d = %d;\n" % (i, i) for i in range(1, 13))
    write(moves, {
        ".github/ci-select.yml": "version: 1\ndiffCoverage:\n  enabled: true\n",
        "apps/admin-api/src/x.ts": body,
        "apps/admin-api/src/lineage-reads.ts": body.replace("v", "r"),
        "apps/admin-api/src/edited.ts": body.replace("v", "e"),
    })
    git(moves, "add", "-A")
    git(moves, "commit", "-qm", "base")
    git(moves, "tag", "base")
    os.makedirs(os.path.join(moves, "packages", "foo", "src"))
    os.makedirs(os.path.join(moves, "apps", "admin-api", "src", "lineage"))
    git(moves, "mv", "apps/admin-api/src/x.ts", "packages/foo/src/x.ts")
    git(moves, "mv", "apps/admin-api/src/lineage-reads.ts", "apps/admin-api/src/lineage/lineage-reads.ts")
    git(moves, "mv", "apps/admin-api/src/edited.ts", "packages/foo/src/edited.ts")
    edited = body.replace("v", "e").splitlines(True)
    for i in (2, 6, 10):   # lines 3, 7, 11
        edited[i] = "export const e%d = %d * 2;\n" % (i + 1, i + 1)
    write(moves, {"packages/foo/src/edited.ts": "".join(edited),
                  "packages/foo/src/fresh.ts": "export const a = 1;\nexport const b = 2;\n"})
    git(moves, "add", "-A")
    git(moves, "commit", "-qm", "head")
    got = dc.added_lines(moves, "base")
    shown = {k: sorted(v) for k, v in got.items()}
    check("added_lines: a pure rename across directories counts 0 changed lines",
          "packages/foo/src/x.ts" not in got and "apps/admin-api/src/x.ts" not in got, shown)
    check("added_lines: a pure rename within a package counts 0 changed lines",
          not any("lineage-reads" in f for f in got), shown)
    check("added_lines: a rename plus a 3-line edit counts exactly those 3 lines",
          got.get("packages/foo/src/edited.ts") == {3, 7, 11}, shown)
    check("added_lines: a new file counts fully", got.get("packages/foo/src/fresh.ts") == {1, 2}, shown)
    rc, res, out = run(moves, os.path.join(tmp, "absent"), targets=[])
    unc = {e["file"]: e["lines"] for e in res.get("uncovered", [])}
    check("T1: a pure move fails nothing; only the edited and the new lines are uncovered",
          rc == 1 and unc == {"packages/foo/src/edited.ts": ["3", "7", "11"], "packages/foo/src/fresh.ts": ["1-2"]}, res)

    # #46256: TypeScript erases interfaces, type aliases and annotations. The
    # coverage report lists only lines that emit JavaScript, and a type-only
    # module is never loaded (`import type` is erased), so it is absent from
    # the report. Its changed lines must not count; a runtime file's must.
    erased = os.path.join(tmp, "erased")
    os.makedirs(erased)
    git(erased, "init", "-q")
    mixed_base = ("export interface K {\n  a: string;\n}\n\n"
                  "export function f(k: K): string {\n  return k.a;\n}\n")
    write(erased, {
        ".github/ci-select.yml": "version: 1\ndiffCoverage:\n  enabled: true\n",
        "packages/tok/package.json": '{"name": "@fx/tok"}\n',
        "packages/tok/src/mixed.ts": mixed_base,
    })
    git(erased, "add", "-A")
    git(erased, "commit", "-qm", "base")
    git(erased, "tag", "base")
    write(erased, {
        # Nested braces inside interface members and a type alias body: the
        # shape that read as code before (the outer `{` held a collapsed `{}`).
        "packages/tok/src/ports.ts": (
            "/** Ports. */\n"
            "import type { J } from './j.js';\n"
            "export interface Source {\n"
            "  /** Optional. */\n"
            "  freshen?(): Promise<void>;\n"
            "  resolve(kid: string): Promise<J | undefined>;\n"
            "}\n"
            "export interface QueryPort {\n"
            "  query<R>(sql: string, params?: readonly unknown[]): Promise<{ readonly rows: readonly R[] }>;\n"
            "}\n"
            "export type FetchPort = (url: string, init: { headers: Record<string, string> }) => Promise<{\n"
            "  readonly status: number;\n"
            "  readonly headers: { get(name: string): string | null };\n"
            "}>;\n"),
        # The same nested shapes beside one runtime statement: real code.
        "packages/tok/src/runtime.ts": (
            "export interface QueryPort {\n"
            "  query<R>(sql: string): Promise<{ readonly rows: readonly R[] }>;\n"
            "}\n"
            "export const LIMIT = { rows: [1, 2] };\n"),
        # Line 3 is an interface member (erased); lines 6-7 are runtime.
        "packages/tok/src/mixed.ts": ("export interface K {\n  a: string;\n  b?: number;\n}\n\n"
                                      "export function f(k: K): string {\n  const v = k.a;\n  return v;\n}\n"),
    })
    git(erased, "add", "-A")
    git(erased, "commit", "-qm", "head")
    edir = os.path.join(tmp, "erased-cov")
    # v8 lists the runtime lines of the loaded file only: 6, 7 (0 hits), 8.
    lcov(os.path.join(edir, "0", "report", "lcov.info"), {"src/mixed.ts": {6: 1, 7: 0, 8: 1}})
    with open(os.path.join(edir, "0", "package"), "w", encoding="utf-8") as fh:
        fh.write("packages/tok\n")
    rc, res, out = run(erased, edir, targets=[{"package": "packages/tok", "tool": "vitest", "files": ["src/a.test.ts"]}])
    unc = {e["file"]: e["lines"] for e in res.get("uncovered", [])}
    skipped = {s["file"]: s["why"] for s in res.get("skipped", [])}
    check("type-erased: a type-only module with nested braces in its members is skipped, not counted",
          skipped.get("packages/tok/src/ports.ts") == "type-only module" and "packages/tok/src/ports.ts" not in unc, res)
    check("type-erased: a runtime file no test loaded still counts its uncovered changed lines",
          unc.get("packages/tok/src/runtime.ts") == ["1-2", "4"], res)
    check("type-erased: a mixed file counts only its runtime lines (the interface member is not counted)",
          rc == 1 and unc.get("packages/tok/src/mixed.ts") == ["7"]
          and res["checked_lines"] == 3 + 2 and res["covered_lines"] == 1, res)

    os.makedirs(os.path.join(tmp, "empty", "0"))
    rc, res, out = run(root, os.path.join(tmp, "empty"))
    check("error: a coverage directory holding no report is an error", rc == 1 and res["status"] == "error", res)

    bad = os.path.join(tmp, "bad")
    os.makedirs(os.path.join(bad, "0"), exist_ok=True)
    with open(os.path.join(bad, "0", "lcov.info"), "w", encoding="utf-8") as fh:
        fh.write("garbage\n")
    rc, res, out = run(root, bad)
    check("error: a report that is not lcov is an error", rc == 1 and res["status"] == "error", res)

    rc, res, out = run(root, os.path.join(tmp, "absent"), config=".github/off.yml")
    check("off: a repository without diffCoverage is unchanged", rc == 0 and res["status"] == "off", res)

    rc, res, out = run(root, os.path.join(tmp, "absent"), verdict="full")
    check("not-run: a full verdict ran no T1 selection to measure", rc == 0 and res["status"] == "not-run", res)

    deferred = os.path.join(tmp, "deferred")
    os.makedirs(deferred)
    with open(os.path.join(deferred, "deferred"), "w", encoding="utf-8") as fh:
        fh.write("520 test files selected, over T1's ceiling of 400\n")
    rc, res, out = run(root, deferred)
    check("not-run: a T1 command that deferred the selection says why, and is no error",
          rc == 0 and res["status"] == "not-run" and "ceiling of 400" in res.get("reason", ""), res)
    with open(os.path.join(deferred, "deferred"), "w", encoding="utf-8") as fh:
        fh.write("  \n")
    rc, res, out = run(root, deferred)
    check("error: a `deferred` file with no reason is an error, never a skip",
          rc == 1 and res["status"] == "error", res)

    # run-selection.py --coverage: the flags each runner needs, before the paths.
    sel = os.path.join(tmp, "rs.json")
    with open(sel, "w", encoding="utf-8") as fh:
        json.dump({"verdict": "targets", "targets": [
            {"tool": "vitest", "package": "apps/web", "files": ["src/a.test.ts"]},
            {"tool": "go", "package": "svc", "files": ["./pkg"]},
            {"tool": "pytest", "package": ".", "files": ["tests/test_a.py"]},
            {"tool": "jest", "package": "apps/j", "files": ["a.test.js"]},
            {"tool": "node-test", "package": "apps/n", "files": ["a.test.js"]}]}, fh)
    p = subprocess.run([sys.executable, RUNSEL, sel, "--dry-run", "--coverage", os.path.join(tmp, "c")],
                       capture_output=True, text=True, check=False)
    lines = p.stdout.splitlines()
    check("run-selection: vitest writes lcov and zeroes the package thresholds",
          p.returncode == 0 and "--coverage.reporter=lcov" in lines[0] and "--coverage.thresholds.lines=0" in lines[0], lines)
    check("run-selection: go gets -coverprofile ahead of its package paths",
          "-coverprofile=" in lines[1] and lines[1].index("-coverprofile=") < lines[1].index("./pkg"), lines)
    check("run-selection: pytest writes lcov", "--cov-report=lcov:" in lines[2], lines)
    check("run-selection: jest writes lcov with the package threshold off",
          "--coverageReporters=lcov" in lines[3] and "--coverageThreshold={}" in lines[3], lines)
    check("run-selection: node --test gets its lcov reporter ahead of the files",
          "--test-reporter=lcov" in lines[4] and lines[4].index("--test-reporter=lcov") < lines[4].index("a.test.js"), lines)
    check("run-selection: reports go to <n>/report, which a runner may clean, beside <n>/package",
          os.path.join("c", "0", "report") in lines[0], lines)
    with open(sel, "w", encoding="utf-8") as fh:
        json.dump({"verdict": "targets", "targets": [{"tool": "node-test", "package": "apps/n", "files": []}]}, fh)
    p2 = subprocess.run([sys.executable, RUNSEL, sel, "--dry-run", "--coverage", os.path.join(tmp, "c")],
                        capture_output=True, text=True, check=False)
    check("run-selection: a whole node-test package cannot be measured, so --coverage refuses it",
          p2.returncode != 0 and "needs files" in (p2.stdout + p2.stderr), p2.stdout + p2.stderr)
    p = subprocess.run([sys.executable, RUNSEL, sel, "--dry-run"], capture_output=True, text=True, check=False)
    check("run-selection: without --coverage nothing changes", "coverage" not in p.stdout, p.stdout)


def main():
    tmp = tempfile.mkdtemp(prefix="diff-coverage-")
    try:
        root = os.path.join(tmp, "repo")
        os.makedirs(root)
        cases(root, tmp)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print("diff-coverage self-test: %d passed, %d failed" % (PASS, FAIL))
    if PASS == 0:
        print("FAIL: no assertion ran")
        return 1
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
