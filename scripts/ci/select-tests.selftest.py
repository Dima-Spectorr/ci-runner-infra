#!/usr/bin/env python3
# Self-test for select-tests.py.
#
# The selector's failure modes are asymmetric, like the lane rule's. Selecting
# too MUCH costs runner minutes in the first tier. Selecting too LITTLE makes
# the first tier green on a change that breaks a test it never ran — the
# full-affected tier still catches it, but only after the five minutes this
# whole design exists to save. So every case asserts BOTH directions: the
# tests that must be selected, and the ones that must not.
#
# Fixtures are built in a temp directory per run (a TS/JS workspace, a Python
# package, a Go module with a canned `go list`), committed into a throwaway git
# repository so the selector reads the tree the way it does in CI.

import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SELECTOR = os.path.join(HERE, "select-tests.py")
LANE = os.path.join(HERE, "lane-decision.sh")

PASS = 0
FAIL = 0


def write(root, files):
    for rel, body in files.items():
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(body)


def git_init(root):
    for cmd in (["git", "init", "-q"], ["git", "add", "-A"],
                ["git", "-c", "user.email=t@example.invalid", "-c", "user.name=t",
                 "commit", "-qm", "fixture"]):
        subprocess.run(cmd, cwd=root, check=True, capture_output=True)


def select(root, changed, depth=None, config=None, lane=LANE, env=None, closure=False):
    args = [sys.executable, SELECTOR, "--root", root, "--changed-files", "-",
            "--lane-decision", lane]
    if depth is not None:
        args += ["--depth", str(depth)]
    if closure:
        args += ["--closure"]
    if config is not None:
        args += ["--config", config]
    p = subprocess.run(args, input="\n".join(changed) + "\n", capture_output=True,
                       text=True, env=dict(os.environ, **(env or {})), check=False)
    if p.returncode != 0:
        raise AssertionError("selector exited %d: %s" % (p.returncode, p.stderr))
    return json.loads(p.stdout)


def selected(rec):
    out = set(rec["always_run"]) | set(rec["tests"])
    return out


def check(desc, cond, rec=None):
    global PASS, FAIL
    if cond:
        PASS += 1
    else:
        FAIL += 1
        print("FAIL: %s" % desc)
        if rec is not None:
            print("  " + json.dumps({k: rec[k] for k in
                                     ("verdict", "reason", "tests", "always_run", "targets")})[:1500])


def expect(desc, rec, verdict, must=(), must_not=()):
    sel = selected(rec)
    ok = rec["verdict"] == verdict
    ok = ok and all(m in sel for m in must) and not any(m in sel for m in must_not)
    check(desc, ok, rec)


# ---------------------------------------------------------------------------
TS = {
    "package.json": '{"name": "fx-root", "private": true, "devDependencies": {"turbo": "1"}}\n',
    "pnpm-workspace.yaml": "packages: ['apps/*', 'packages/*']\n",
    "README.md": "# fixture\n",
    "packages/lib/package.json": '{"name": "@fx/lib", "main": "dist/index.js", "devDependencies": {"vitest": "1"}}\n',
    "packages/lib/src/index.ts": "export * from './a';\nexport { b } from './b';\n",
    "packages/lib/src/a.ts": "export type X = number;\nexport const a = 1;\n",
    "packages/lib/src/b.ts": "import type { X } from './a';\nexport const b: X = 2;\n",
    "packages/lib/src/a.test.ts": "import { a } from './a';\ntest('a', () => expect(a).toBe(1));\n",
    "packages/lib/src/b.test.ts": "import { b } from './b';\ntest('b', () => expect(b).toBe(2));\n",
    "apps/api/package.json": '{"name": "@fx/api", "devDependencies": {"vitest": "1"}}\n',
    "apps/api/tsconfig.json": '{\n  // JSONC, as tsc allows\n  "compilerOptions": {"baseUrl": ".", "paths": {"@/*": ["src/*"]},},\n}\n',
    "apps/api/vitest.config.ts": "import { defineConfig } from 'vitest/config';\nexport default defineConfig({ test: { setupFiles: ['./test/setup.ts'] } });\n",
    "apps/api/test/setup.ts": "process.env.TZ = 'UTC';\n",
    "apps/api/src/server.ts": "import { routes } from '@/routes/index';\nexport const server = routes;\n",
    "apps/api/src/routes/index.ts": "import { users } from './users';\nimport { orders } from './orders';\nexport const routes = [users, orders];\n",
    "apps/api/src/routes/users.ts": "import { a } from '@fx/lib';\nexport const users = a;\n",
    "apps/api/src/routes/orders.ts": "import { gone } from './gone';\nexport const orders = gone;\n",
    "apps/api/src/test-support/shared-server.ts": "export { server } from '../server';\n",
    "apps/api/src/routes/users.test.ts": "import { users } from './users';\nimport data from '../fixtures/users-data.csv?raw';\ntest('u', () => users);\n",
    "apps/api/src/routes/orders.test.ts": "import { vi } from 'vitest';\nvi.mock('./users');\nimport { orders } from './orders';\ntest('o', () => orders);\n",
    "apps/api/src/routes/esm.test.ts": "import { users } from './users.js';\ntest('e', () => users);\n",
    "apps/api/src/lazy.test.ts": "test('l', async () => {\n  const m = await import('./routes/orders');\n  const n = await import(`./routes/${'x'}`);\n});\n",
    "apps/api/src/app.test.ts": "import {\n  server,\n} from './test-support/shared-server';\ntest('s', () => server);\n",
    "apps/api/src/lib-consumer.test.ts": "import { a } from '@fx/lib';\ntest('c', () => a);\n",
    "apps/api/src/repo.guard.test.ts": "import { readdirSync } from 'node:fs';\ntest('g', () => readdirSync('.'));\n",
    "apps/api/src/fixtures/users-data.csv": "id,name\n1,x\n",
    "apps/api/src/fixtures/orphan.yaml": "k: v\n",
    "apps/api/src/__snapshots__/app.test.ts.snap": "// snapshot\n",
    # A package whose GLOBAL SETUP imports production code (a schema warm-up):
    # the --closure cases below.
    "apps/web/package.json": '{"name": "@fx/web", "devDependencies": {"vitest": "1"}}\n',
    "apps/web/vitest.config.ts": "import { defineConfig } from 'vitest/config';\nexport default defineConfig({ test: { globalSetup: ['./test/warm.ts'] } });\n",
    "apps/web/test/warm.ts": "import { schema } from '../src/feature/schema';\nexport default () => schema;\n",
    "apps/web/src/feature/schema.ts": "import { model } from './model';\nexport const schema = model;\n",
    "apps/web/src/feature/model.ts": "export const model = 1;\n",
    "apps/web/src/feature/model.test.ts": "import { model } from './model';\ntest('m', () => model);\n",
    "apps/web/src/other.ts": "export const other = 2;\n",
    "apps/web/src/other.test.ts": "import { other } from './other';\ntest('o', () => other);\n",
    # type-only edges: erased by every emitter, dropped under --closure only.
    "apps/web/src/shape.ts": "export interface Shape { n: number }\nexport const SHAPE = 1;\n",
    "apps/web/src/typed.ts": "import type { Shape } from './shape';\nexport const typed = (s: Shape) => s;\n",
    "apps/web/src/typed.test.ts": "import { typed } from './typed';\ntest('t', () => typed);\n",
    "apps/web/src/reexp.ts": "export type { Shape } from './shape';\nexport const r = 1;\n",
    "apps/web/src/reexp.test.ts": "import { r } from './reexp';\ntest('r', () => r);\n",
    "apps/web/src/inline.ts": "import { type Shape } from './shape';\nexport const i = (s: Shape) => s;\n",
    "apps/web/src/inline.test.ts": "import { i } from './inline';\ntest('i', () => i);\n",
    "apps/web/src/mixed.ts": "import type { Shape } from './shape';\nimport { SHAPE } from './shape';\nexport const m = (s: Shape) => SHAPE;\n",
    "apps/web/src/mixed.test.ts": "import { m } from './mixed';\ntest('m', () => m);\n",
    "apps/gw/package.json": '{"name": "@fx/gw", "scripts": {"test": "npm run generate && node --test \\"src/**/*.test.ts\\""}}\n',
    "apps/gw/src/h.ts": "export const h = 1;\n",
    "apps/gw/src/h.test.ts": "import { test } from 'node:test';\nimport { h } from './h.ts';\ntest('h', () => h);\n",
    ".github/ci-select.yml": "version: 1\ndepth: 2\nalwaysRun:\n  - '**/*.guard.test.ts'   # scanners read the tree, not imports\nhubs: [apps/api/src/test-support/**]\n",
}


def ts_cases(root):
    A = "apps/api/src/"
    always = A + "repo.guard.test.ts"
    rec = select(root, [A + "routes/users.ts"])
    expect("TS: a changed file selects its direct importers, vi.mock and .js-ESM ones too",
           rec, "targets",
           must=[A + "routes/users.test.ts", A + "routes/orders.test.ts",
                 A + "routes/esm.test.ts", always],
           must_not=[A + "app.test.ts", A + "lazy.test.ts", A + "lib-consumer.test.ts"])
    check("TS: targets are grouped per package with the package's runner",
          {"tool": "vitest", "package": "apps/api",
           "files": sorted(["src/routes/esm.test.ts", "src/routes/orders.test.ts",
                            "src/routes/users.test.ts", "src/repo.guard.test.ts"])} in rec["targets"], rec)
    check("TS: lint lists only the changed file, package-relative",
          rec["lint"] == [{"package": "apps/api", "files": ["src/routes/users.ts"]}], rec)

    rec = select(root, ["apps/gw/src/h.ts"])
    check("TS: a package whose test script is `node --test` gets the built-in runner",
          {"tool": "node-test", "package": "apps/gw", "files": ["src/h.test.ts"]} in rec["targets"], rec)

    rec = select(root, ["packages/lib/src/a.ts"])
    expect("TS: `import type` and a barrel re-export are edges; depth 2 stops there",
           rec, "targets",
           must=["packages/lib/src/a.test.ts", "packages/lib/src/b.test.ts",
                 A + "lib-consumer.test.ts"],
           must_not=[A + "routes/users.test.ts", A + "app.test.ts"])
    rec = select(root, ["packages/lib/src/a.ts"], depth=3)
    expect("TS: depth is a knob — depth 3 reaches importers of importers of importers",
           rec, "targets", must=[A + "routes/users.test.ts"], must_not=[A + "app.test.ts"])

    rec = select(root, [A + "routes/orders.ts"])
    expect("TS: a literal dynamic import() is an edge; a template one with ${} is not needed",
           rec, "targets", must=[A + "lazy.test.ts", A + "routes/orders.test.ts"],
           must_not=[A + "routes/users.test.ts"])

    rec = select(root, ["apps/api/test/setup.ts"])
    expect("TS: a setup file named by the runner config reaches every test in its package",
           rec, "targets", must=[A + "app.test.ts", A + "lazy.test.ts", A + "routes/users.test.ts"],
           must_not=["packages/lib/src/a.test.ts"])

    # --closure: unbounded, and a runner config fans out only on a DIRECT change.
    W = "apps/web/src/"
    rec = select(root, ["packages/lib/src/a.ts"], closure=True)
    expect("closure: unbounded - a library change reaches a test many hops away",
           rec, "targets", must=[A + "routes/users.test.ts", A + "app.test.ts"],
           # b.ts reaches a.ts only through `import type`: erased, not followed.
           must_not=[A + "lazy.test.ts", W + "other.test.ts", "packages/lib/src/b.test.ts"])
    check("closure: the record says closure and carries no depth",
          rec["closure"] is True and rec["depth"] is None and "closure" in rec["reason"], rec)
    rec = select(root, [W + "feature/model.ts"], closure=True)
    expect("closure: code a global setup imports does NOT fan out to every test of the package",
           rec, "targets", must=[W + "feature/model.test.ts"], must_not=[W + "other.test.ts"])
    rec = select(root, ["apps/web/test/warm.ts"], closure=True)
    expect("closure: a changed setup file still reaches every test of its package",
           rec, "targets", must=[W + "feature/model.test.ts", W + "other.test.ts"])
    rec = select(root, [W + "feature/schema.ts"], closure=True)
    check("closure: code only a setup imports still runs one test of its package (the setup)",
          rec["verdict"] == "targets" and any(t["package"] == "apps/web" and t["files"] for t in rec["targets"]), rec)
    rec = select(root, [W + "shape.ts"], closure=True)
    expect("closure: a module reached only through `import type` / `export type ... from` is not followed",
           rec, "targets", must=[W + "inline.test.ts", W + "mixed.test.ts"],
           must_not=[W + "typed.test.ts", W + "reexp.test.ts"])
    rec = select(root, [W + "shape.ts"], depth=2)
    expect("bounded: type-only imports are still followed without --closure",
           rec, "targets", must=[W + "typed.test.ts", W + "reexp.test.ts", W + "inline.test.ts"])
    p = subprocess.run([sys.executable, SELECTOR, "--no-such-flag"], capture_output=True, text=True, check=False)
    check("fail-safe: an unknown argument is a `full` record, not a crash",
          p.returncode == 0 and json.loads(p.stdout)["verdict"] == "full", None)
    # A config that does not load: the change that edits it goes red, any other change stays fail-safe.
    bad = tempfile.mkdtemp(prefix="sel-badcfg-")
    try:
        os.makedirs(os.path.join(bad, ".github"))
        with open(os.path.join(bad, ".github", "ci-select.yml"), "w", encoding="utf-8") as fh:
            fh.write("version: 1\ndiffCoverage:\n  waivers: ['src/**|45780|2099-01-01']\n")
        for changed_file, want_rc in ((".github/ci-select.yml", 3), ("src/x.ts", 0)):
            p = subprocess.run([sys.executable, SELECTOR, "--root", bad, "--changed-files", "-", "--lane-decision", LANE],
                               input=changed_file + "\n", capture_output=True, text=True, check=False)
            rec = json.loads(p.stdout)
            check("fail-safe: a config that does not load, changed file %s: full record, exit %d" % (changed_file, want_rc),
                  p.returncode == want_rc and rec["verdict"] == "full" and "selector error" in rec["reason"]
                  and (("config_error" in rec and "::error" in p.stderr) if want_rc else "config_error" not in rec), rec)
    finally:
        shutil.rmtree(bad, ignore_errors=True)
    rec = select(root, [W + "feature/model.ts"], depth=4)
    expect("bounded: the config fan-out is unchanged without --closure",
           rec, "targets", must=[W + "other.test.ts"])
    check("bounded: the record says closure false", rec["closure"] is False and rec["depth"] == 4, rec)
    p = subprocess.run([sys.executable, SELECTOR, "--root", root, "--changed-files", "-",
                        "--lane-decision", LANE, "--closure", "--depth", "2"],
                       input=W + "feature/model.ts\n", capture_output=True, text=True, check=False)
    rec = json.loads(p.stdout)
    check("fail-safe: --closure with --depth is `full`",
          rec["verdict"] == "full" and "exclusive" in rec["reason"], rec)

    rec = select(root, [A + "routes/gone.ts"])
    expect("TS: a DELETED file still reaches whoever imported it",
           rec, "targets", must=[A + "routes/orders.test.ts", A + "lazy.test.ts"])

    rec = select(root, [A + "fixtures/users-data.csv"])
    expect("TS: a fixture is reached through the test that names it",
           rec, "targets", must=[A + "routes/users.test.ts"], must_not=[A + "app.test.ts"])

    rec = select(root, [A + "fixtures/orphan.yaml"])
    check("TS: a file nothing names widens to its whole package, never to nothing - handed to T2 (#1904)",
          rec["verdict"] == "targets" and
          {"tool": "vitest", "package": "apps/api", "reason": A + "fixtures/orphan.yaml: no reader found"}
          in rec["t2_whole_packages"] and not any(not t["files"] for t in rec["targets"]), rec)
    rec = select(root, [A + "fixtures/orphan.yaml"], closure=True)
    check("TS: ... and the closure walk (T2's selection) runs that package whole",
          {"tool": "vitest", "package": "apps/api", "files": []} in rec["targets"]
          and rec["t2_whole_packages"] == [], rec)

    rec = select(root, [A + "__snapshots__/app.test.ts.snap"])
    expect("TS: a snapshot selects the test that owns it", rec, "targets", must=[A + "app.test.ts"])

    rec = select(root, [A + "test-support/shared-server.ts"])
    check("TS: a declared hub is the full run", rec["verdict"] == "full" and "hub" in rec["reason"], rec)

    rec = select(root, ["README.md", "docs/x.md"])
    check("lane: a documentation-only diff is `none`", rec["verdict"] == "none", rec)
    rec = select(root, [A + "routes/users.ts", "pnpm-lock.yaml"])
    check("lane: a lockfile beside code is `full`", rec["verdict"] == "full", rec)
    rec = select(root, [A + "routes/users.ts", ".github/workflows/ci.yml"])
    check("lane: a CI definition beside code is `full`", rec["verdict"] == "full", rec)
    rec = select(root, [])
    check("lane: an empty diff is `full`, never `none`", rec["verdict"] == "full", rec)

    # Fail-safe: every way the selection could be untrustworthy is `full`.
    bad = os.path.join(root, "bad-config.yml")
    write(root, {"bad-config.yml": "version: 1\nalwaysrun: ['**/*.guard.test.ts']\n"})
    rec = select(root, [A + "routes/users.ts"], config=bad)
    check("fail-safe: an unknown config key (a typo of a widening key) is `full`",
          rec["verdict"] == "full" and "unknown key" in rec["reason"], rec)
    write(root, {"bad-config.yml": "version: 1\ndepth: deep\n"})
    rec = select(root, [A + "routes/users.ts"], config=bad)
    check("fail-safe: an invalid depth is `full`", rec["verdict"] == "full", rec)
    # textReaders: a test that reads a file as text runs when that file changes, only then.
    tr = os.path.join(root, "tr-config.yml")
    write(root, {"tr-config.yml": "version: 1\ndepth: 2\ntextReaders:\n  - test: " + A + "lazy.test.ts\n"
                 "    reads:\n      - " + A + "server.ts\n"})
    rec = select(root, [A + "server.ts"], config=tr)
    check("textReaders: a test reading a changed file as text runs",
          A + "lazy.test.ts" in rec["always_run"], rec)
    rec = select(root, [A + "routes/users.ts"], config=tr)
    check("textReaders: it does not run when nothing it reads changed",
          A + "lazy.test.ts" not in selected(rec), rec)
    # A text reader the import graph also reaches is listed under `tests`, not
    # `always_run`: it loads the changed module, so its run is measured for
    # changed-line coverage (IntegrateIT #46269 - a caller runs `always_run`
    # without coverage, and every changed line of the module it imports read as
    # loaded by no test).
    write(root, {"tr-config.yml": "version: 1\ndepth: 2\ntextReaders:\n  - test: " + A + "routes/users.test.ts\n"
                 "    reads:\n      - " + A + "routes/users.ts\n"})
    rec = select(root, [A + "routes/users.ts"], config=tr)
    check("textReaders: one the import graph also reaches is under `tests`, not `always_run`",
          A + "routes/users.test.ts" in rec["tests"] and A + "routes/users.test.ts" not in rec["always_run"], rec)
    write(root, {"tr-config.yml": "version: 1\ntextReaders:\n  - test: " + A + "lazy.test.ts\n"})
    rec = select(root, [A + "server.ts"], config=tr)
    check("textReaders: an entry without `reads` is `full`", rec["verdict"] == "full", rec)
    rec = select(root, [A + "routes/users.ts"], lane=os.path.join(root, "nope.sh"))
    check("fail-safe: a missing lane rule is `full`",
          rec["verdict"] == "full" and "fail-safe" in rec["reason"], rec)
    dash_cases(root)
    rec = select(root, [A + "routes/users.ts"], env={"SELECT_TESTS_GO_CMD": "not json"})
    check("fail-safe: no Go in the diff never consults the Go toolchain",
          rec["verdict"] == "targets", rec)


def dash_cases(root):
    # A test file named like an option would reach the runner as one (#1806).
    write(root, {"apps/gw/-x.test.ts": "import { h } from './src/h.ts';\n"})
    try:
        rec = select(root, ["apps/gw/src/h.ts"])
        check("fail-safe: a selected file whose name starts with '-' is `full`",
              rec["verdict"] == "full" and "starts with '-'" in rec["reason"], rec)
    finally:
        os.remove(os.path.join(root, "apps/gw/-x.test.ts"))
    rs = os.path.join(os.path.dirname(SELECTOR), "run-selection.py")
    sel = os.path.join(root, "..", "dash-selection.json")
    with open(sel, "w", encoding="utf-8") as fh:
        json.dump({"verdict": "targets", "targets": [
            {"tool": "vitest", "package": "apps/gw", "files": ["--reporter=x"]}]}, fh)
    p = subprocess.run([sys.executable, rs, sel, "--root", root, "--dry-run"],
                       capture_output=True, text=True, check=False)
    check("run-selection: refuses a file argument that starts with '-'",
          p.returncode != 0 and "starts with '-'" in (p.stderr + p.stdout), None)


def config_parser_cases():
    sys.path.insert(0, HERE)
    import importlib.util
    spec = importlib.util.spec_from_file_location("select_tests", SELECTOR)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    text = TS[".github/ci-select.yml"]
    sub = mod.parse_yaml_subset(text)
    check("config: the subset parser reads the documented schema",
          sub == {"version": 1, "depth": 2, "alwaysRun": ["**/*.guard.test.ts"],
                  "hubs": ["apps/api/src/test-support/**"]}, None)
    try:
        import yaml
        check("config: the subset parser agrees with PyYAML on the schema",
              yaml.safe_load(text) == sub, None)
    except ImportError:
        print("SKIP: PyYAML not importable; subset parser checked alone")
    for bad in ("hubs:\n  - a\n  nested: x\n", "alwaysRun: |\n  x\n", "x: [a,\n  b]\n"):
        try:
            mod.parse_yaml_subset(bad)
            check("config: the subset parser refuses %r" % bad, False)
        except mod.SelectError:
            check("config: the subset parser refuses %r" % bad, True)
    g = mod.glob_re
    check("glob: ** crosses directories and may match none",
          bool(g("**/*.guard.test.ts").match("a.guard.test.ts")) and
          bool(g("**/*.guard.test.ts").match("x/y/a.guard.test.ts")), None)
    check("glob: * stays inside one segment",
          not g("apps/*.ts").match("apps/x/y.ts") and bool(g("apps/*.ts").match("apps/y.ts")), None)
    check("glob: braces alternate", bool(g("**/*.{ts,py}").match("a/b.py")), None)


# ---------------------------------------------------------------------------
PY = {
    "pyproject.toml": "[project]\nname = 'fx'\n",
    "mypkg/__init__.py": "",
    "mypkg/core.py": "VALUE = 1\n",
    "mypkg/util.py": "from .core import VALUE\n\ndef twice():\n    return VALUE * 2\n",
    "mypkg/helpers.py": "def helper():\n    return 3\n",
    "mypkg/sub/__init__.py": "",
    "mypkg/sub/deep.py": "from ..util import (\n    twice,\n)\n",
    "tests/conftest.py": "from mypkg import helpers\n",
    "tests/test_core.py": "import mypkg.core\n\ndef test_core():\n    assert mypkg.core.VALUE == 1\n",
    "tests/test_util.py": "from mypkg.util import twice\n\ndef test_twice():\n    assert twice() == 2\n",
    "tests/test_deep.py": "from mypkg.sub import deep\n",
}


def py_cases(root):
    rec = select(root, ["mypkg/core.py"])
    expect("Python: absolute and relative imports are edges, to depth 2",
           rec, "targets", must=["tests/test_core.py", "tests/test_util.py"],
           must_not=["tests/test_deep.py"])
    check("Python: targets run under pytest from the project root",
          any(t["tool"] == "pytest" and t["package"] == "." for t in rec["targets"]), rec)
    rec = select(root, ["mypkg/util.py"])
    expect("Python: a parenthesised multi-line `from ..x import (` is an edge",
           rec, "targets", must=["tests/test_util.py", "tests/test_deep.py"],
           must_not=["tests/test_core.py"])
    rec = select(root, ["mypkg/helpers.py"])
    expect("Python: conftest.py reaches every test under its directory",
           rec, "targets", must=["tests/test_core.py", "tests/test_util.py", "tests/test_deep.py"])


# ---------------------------------------------------------------------------
GO = {
    "go.mod": "module example.invalid/fx\n\ngo 1.22\n",
    "pkg/a/a.go": "package a\n",
    "pkg/a/testdata/in.json": "{}\n",
    "pkg/b/b.go": "package b\n",
    "cmd/c/main.go": "package main\n",
    "pkg/lone/lone.go": "package lone\n",
    "web/fixture.test.ts": "import { readFileSync } from 'node:fs';\ntest('f', () => readFileSync('../pkg/a/testdata/in.json'));\n",
    "pkg/guard/guard_test.go": "package guard\n",
    "pkg/integ/integ_test.go": "//go:build integration\n\npackage integ\n",
}

GO_STUB = r'''
import json, os, sys
root = os.getcwd()
m = "example.invalid/fx"
pk = [("pkg/a", []), ("pkg/b", [m + "/pkg/a", "fmt"]), ("cmd/c", [m + "/pkg/b"]),
      ("pkg/lone", [])]
# Like `go list`: a package whose every file is tagged exists only with the tag.
if "-tags" in sys.argv and "integration" in sys.argv[sys.argv.index("-tags") + 1].split(","):
    pk.append(("pkg/integ", [m + "/pkg/a"]))
for d, imps in pk:
    print(json.dumps({"ImportPath": m + "/" + d, "Dir": os.path.join(root, d),
                      "Imports": imps, "XTestImports": []}))
'''


def go_cases(root):
    stub = os.path.join(root, "..", "go-stub.py")
    with open(stub, "w", encoding="utf-8") as fh:
        fh.write(GO_STUB)
    env = {"SELECT_TESTS_GO_CMD": json.dumps([sys.executable, os.path.abspath(stub)])}

    def go_target(rec):
        return [t for t in rec["targets"] if t["tool"] == "go"]

    rec = select(root, ["pkg/a/a.go"], env=env)
    check("Go: reverse closure over intra-module imports (ported ci-affected)",
          rec["verdict"] == "targets" and go_target(rec) ==
          [{"tool": "go", "package": ".", "files": ["./cmd/c", "./pkg/a", "./pkg/b"]}], rec)
    rec = select(root, ["pkg/a/testdata/in.json"], env=env)
    check("Go: testdata is attributed to the package that owns it",
          go_target(rec) and "./pkg/a" in go_target(rec)[0]["files"], rec)
    rec = select(root, ["pkg/a/testdata/in.json"], env=env)
    check("Go: testdata a TS test also reads selects the TS reader AND the Go package with its importers",
          "web/fixture.test.ts" in selected(rec) and go_target(rec) ==
          [{"tool": "go", "package": ".", "files": ["./cmd/c", "./pkg/a", "./pkg/b"]}], rec)
    cfg = os.path.join(root, "..", "go-select.yml")
    with open(cfg, "w", encoding="utf-8") as fh:
        fh.write("version: 1\nalwaysRun: ['pkg/guard/*_test.go']\n")
    rec = select(root, ["pkg/lone/lone.go"], config=os.path.abspath(cfg), env=env)
    check("Go: an alwaysRun test runs as its package, beside the selected ones",
          go_target(rec) == [{"tool": "go", "package": ".", "files": ["./pkg/guard", "./pkg/lone"]}], rec)
    rec = select(root, ["pkg/integ/integ_test.go"], env=env)
    check("Go: a package behind a build tag is `full` without goTags",
          rec["verdict"] == "full", rec)
    tcfg = os.path.join(root, "..", "go-tags.yml")
    with open(tcfg, "w", encoding="utf-8") as fh:
        fh.write("version: 1\ngoTags: [integration]\n")
    rec = select(root, ["pkg/integ/integ_test.go"], config=os.path.abspath(tcfg), env=env)
    check("Go: goTags selects the tagged package and carries the tags",
          go_target(rec) == [{"tool": "go", "package": ".", "files": ["./pkg/integ"],
                              "tags": "integration"}], rec)
    rec = select(root, ["pkg/a/a.go"], config=os.path.abspath(tcfg), env=env)
    check("Go: with goTags a tagged importer is reached too",
          "./pkg/integ" in go_target(rec)[0]["files"], rec)
    sel = os.path.join(root, "..", "go-tags-selection.json")
    with open(sel, "w", encoding="utf-8") as fh:
        json.dump(rec, fh)
    rs = os.path.join(os.path.dirname(SELECTOR), "run-selection.py")
    p = subprocess.run([sys.executable, rs, sel, "--root", root, "--dry-run"],
                       capture_output=True, text=True, check=False)
    check("run-selection: go test gets -tags from the target",
          p.returncode == 0 and "go test -tags integration" in p.stdout, None)
    with open(tcfg, "w", encoding="utf-8") as fh:
        fh.write("version: 1\ngoTags: ['-toolexec=x']\n")
    rec = select(root, ["pkg/a/a.go"], config=os.path.abspath(tcfg), env=env)
    check("fail-safe: a goTags entry that is not a tag name is `full`",
          rec["verdict"] == "full" and "goTags" in rec["reason"], rec)
    rec = select(root, ["pkg/gone/gone.go"], env=env)
    check("Go: a .go file in no package (a removed package) is `full`",
          rec["verdict"] == "full", rec)
    rec = select(root, ["pkg/a/a.go"], env={"SELECT_TESTS_GO_CMD": json.dumps(["no-such-go-binary"])})
    check("Go: no toolchain is `full`, never an empty selection",
          rec["verdict"] == "full" and "fail-safe" in rec["reason"], rec)
    if shutil.which("go"):
        rec = select(root, ["pkg/a/a.go"])
        check("Go: the real toolchain agrees the change is selectable",
              rec["verdict"] == "targets" and bool(go_target(rec)), rec)
    else:
        print("SKIP: no `go` on PATH; the canned graph above is the Go assertion")


# ---------------------------------------------------------------------------
# Impact selection (#1886): db column reach, the contract stop, route scope.
# Every scenario is a commit on top of a tagged base, read with --base, so
# the line-level and snapshot comparisons run exactly as in CI.
# ---------------------------------------------------------------------------
OPENAPI_BASE = json.dumps({
    "openapi": "3.0.0",
    "paths": {
        "/api/orders/{id}": {"get": {"operationId": "getOrder", "responses": {"200": {
            "description": "ok", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/Order"}}}}}}},
        "/api/users": {"get": {"operationId": "listUsers", "responses": {"200": {"description": "ok"}}}},
    },
    "components": {"schemas": {"Order": {"type": "object", "properties": {"total": {"type": "integer"}}}}},
}, indent=1, sort_keys=True) + "\n"
IMPACT_CFG = """version: 1
depth: 2
db:
  migrations: ['packages/db/migrations/**', 'sql/**']
  models: [packages/db/src/schema.ts]
  migrationTests: ['packages/db/src/migrate.test.ts']
  securityTests: ['**/*.rls.test.ts']
  shared: [users]
contracts:
  - name: api
    snapshot: apps/api/openapi.json
    backend: ['apps/api/src/**']
    consumers: ['apps/web/**']
    tests: [apps/api/src/contract.test.ts]
routes:
  - app: apps/web
    framework: next-app
    e2e: ['e2e/**/*.spec.ts']
"""
IMPACT = {
    "package.json": '{"name": "fx", "private": true, "devDependencies": {"vitest": "1"}}\n',
    "packages/db/package.json": '{"name": "@fx/db", "devDependencies": {"vitest": "1"}}\n',
    "packages/db/migrations/0001_init.sql": "CREATE TABLE orders (id serial primary key, total int, note text);\n"
                                            "CREATE TRIGGER orders_stamp BEFORE UPDATE ON orders FOR EACH ROW "
                                            "EXECUTE FUNCTION stamp_orders();\n"
                                            "CREATE TABLE users (id serial primary key, email text);\n",
    "packages/db/src/schema.ts": "import { pgTable, serial, integer, text } from 'drizzle-orm/pg-core';\n"
                                 "export const orders = pgTable('orders', {\n  id: serial('id'),\n"
                                 "  total: integer('total'),\n  note: text('note'),\n});\n"
                                 "export const users = pgTable('users', {\n  id: serial('id'),\n  email: text('email'),\n});\n"
                                 "export const orderItems = pgTable('order_items', {\n  id: serial('id'),\n});\n",
    "packages/db/src/migrate.test.ts": "test('migrations apply', () => 1);\n",
    "packages/shared/package.json": '{"name": "@fx/shared", "devDependencies": {"vitest": "1"}}\n',
    "packages/shared/src/fmt.ts": "export const fmt = (n: number) => String(n);\n",
    "apps/api/package.json": '{"name": "@fx/api", "devDependencies": {"vitest": "1"}}\n',
    "apps/api/openapi.json": OPENAPI_BASE,
    "apps/api/src/orders-note.ts": "export const qNote = 'select note from orders where id = $1';\n",
    "apps/api/src/orders-note.test.ts": "import { qNote } from './orders-note';\ntest('n', () => qNote);\n",
    "apps/api/src/orders-total.ts": "import { orders } from '@fx/db/src/schema';\nexport const qTotal = () => orders.total;\n",
    "apps/api/src/orders-total.test.ts": "import { qTotal } from './orders-total';\ntest('t', () => qTotal);\n",
    "apps/api/src/users.ts": "export const qUsers = 'select email from users';\n",
    "apps/api/src/users.test.ts": "import { qUsers } from './users';\ntest('u', () => qUsers);\n",
    "apps/api/src/orders.rls.test.ts": "test('tenant isolation on orders', () => 1);\n",
    "apps/api/src/users.rls.test.ts": "test('tenant isolation on users', () => 1);\n",
    "apps/api/src/handler.ts": "import { qTotal } from './orders-total';\nimport { fmt } from '@fx/shared';\n"
                               "export const handler = () => fmt(qTotal().length);\n",
    "apps/api/src/handler.test.ts": "import { handler } from './handler';\ntest('h', () => handler);\n",
    "apps/api/src/contract.test.ts": "import { readFileSync } from 'node:fs';\n"
                                     "test('contract', () => readFileSync('openapi.json'));\n",
    "apps/web/package.json": '{"name": "@fx/web", "devDependencies": {"vitest": "1"}}\n',
    "apps/web/app/layout.tsx": "import { Header } from './components/Header';\nexport default Header;\n",
    "apps/web/app/components/Header.tsx": "export const Header = 1;\n",
    "apps/web/app/components/Table.tsx": "export const Table = 1;\n",
    "apps/web/app/components/Unused.tsx": "export const Unused = 1;\n",
    "apps/web/app/orders/page.tsx": "import { Table } from '../components/Table';\nimport { getOrder } from '../../lib/api-orders';\n"
                                    "import { fmt } from '@fx/shared';\nexport default () => [Table, getOrder, fmt];\n",
    "apps/web/app/orders/page.test.tsx": "import Page from './page';\ntest('p', () => Page);\n",
    "apps/web/app/users/page.tsx": "import { Table } from '../components/Table';\nimport { listUsers } from '../../lib/api-users';\n"
                                   "export default () => [Table, listUsers];\n",
    "apps/web/app/users/page.test.tsx": "import Page from './page';\ntest('p', () => Page);\n",
    "apps/web/app/settings/page.tsx": "export default () => 1;\n",
    "apps/web/lib/api-orders.ts": "export const getOrder = (id: string) => fetch('/api/orders/' + id);\n",
    "apps/web/lib/api-users.ts": "export const listUsers = () => fetch(`/api/users`);\n",
    "e2e/orders.spec.ts": "test('orders list @route:/orders', () => 1);\n",
    "e2e/users.spec.ts": "test('users list @route:/users', () => 1);\n",
    "e2e/smoke.spec.ts": "test('boots @smoke', () => 1);\n",
    "tools/report.ts": "import { fmt } from '@fx/shared';\nconsole.log(fmt(1));\n",
    "apps/web/app/docs/page.mdx": "# Docs\n",
    "apps/web/app/stray.css": ".x { color: red; }\n",
    "e2e/docs.spec.ts": "test('docs @route:/docs', () => 1);\n",
    "packages/db/src/items.ts": "export const qItems = (db) => db.query.orderItems.findMany();\n",
    "packages/db/src/items.test.ts": "import { qItems } from './items';\ntest('i', () => qItems);\n",
    "apps/api/src/items.rls.test.ts": "test('tenant isolation on orderItems', () => 1);\n",
    "svc/go.mod": "module example.invalid/svc\n\ngo 1.22\n",
    "svc/h/h.go": "package h\n",
    "go-stub.py": "import json, os\nprint(json.dumps({'ImportPath': 'example.invalid/svc/h', 'Dir': os.path.join(os.getcwd(), 'h'), 'Imports': []}))\n",
    ".github/ci-select.yml": IMPACT_CFG,
    ".github/no-db.yml": "version: 1\n",
    ".github/no-contract.yml": IMPACT_CFG.split("contracts:")[0] + "routes:" + IMPACT_CFG.split("routes:")[1],
    ".github/bad-db.yml": "version: 1\ndb:\n  migrations: ['sql/**']\n  colums: [x]\n",
    # A declared-map app whose router imports every page (React Router JSX).
    ".github/map.yml": "version: 1\nexclude: ['e2e-admin/**']\nroutes:\n  - app: apps/admin\n    framework: map\n"
                       "    map: ['src/pages/Orders.tsx=/admin/orders', 'src/pages/Home.tsx=/admin', 'src/pages/Login.tsx=/login', 'src/pages/Forbidden.tsx=/403', 'src/pages/Shop.tsx=/shop/*', 'src/pages/Cart.tsx=/shop/cart', 'src/pages/Profile.tsx=/me', 'src/pages/Profile.tsx=/people/:id', 'src/pages/People.tsx=/people']\n"
                       "    shell: ['apps/admin/src/App.tsx', 'apps/admin/src/main.tsx', 'apps/admin/src/auth/**']\n"
                       "    e2e: ['e2e-admin/**/*.spec.ts']\n",
    "apps/admin/package.json": '{"name": "@fx/admin", "devDependencies": {"vitest": "1"}}\n',
    "apps/admin/src/main.tsx": "import { App } from './App';\nexport const root = App;\n",
    "apps/admin/src/App.tsx": "import { lazy } from 'react';\n"
                              "const Orders = lazy(() => import('./pages/Orders'));\n"
                              "const Home = lazy(() => import('./pages/Home'));\n"
                              "const Shop = lazy(() => import('./pages/Shop'));\n"
                              "const Cart = lazy(() => import('./pages/Cart'));\n"
                              "const Profile = lazy(() => import('./pages/Profile'));\n"
                              "const Login = lazy(() => import('./pages/Login'));\n"
                              "const Forbidden = lazy(() => import('./pages/Forbidden'));\n"
                              "const People = lazy(() => import('./pages/People'));\n"
                              "export const App = [Orders, Home, Shop, Cart, Profile, Login, Forbidden, People];\n",
    "apps/admin/src/pages/Orders.tsx": "import { Badge } from '../components/Badge';\nexport default () => Badge;\n",
    "apps/admin/src/pages/Orders.test.tsx": "import O from './Orders';\ntest('o', () => O);\n",
    "apps/admin/src/pages/Home.tsx": "import { OrdersModal } from '../components/OrdersModal';\nexport default () => OrdersModal;\n",
    "apps/admin/src/components/OrdersModal.tsx": "import Orders from '../pages/Orders';\nexport const OrdersModal = Orders;\n",
    "apps/admin/src/pages/Home.test.tsx": "import H from './Home';\ntest('h', () => H);\n",
    "apps/admin/src/components/Badge.tsx": "export const Badge = 1;\n",
    "e2e-admin/orders.spec.ts": "test('orders list @route:/admin/orders', () => 1);\n",
    "e2e-admin/home.spec.ts": "test('home @route:/admin @smoke', () => 1);\n",
    # The same app with the router left out of `shell`: a guard importing two
    # pages is not the router, so its pages still reach it.
    ".github/map-noshell.yml": "version: 1\nroutes:\n  - app: apps/admin\n    framework: map\n"
                               "    map: ['src/pages/Orders.tsx=/admin/orders', 'src/pages/Login.tsx=/login', 'src/pages/Forbidden.tsx=/403', 'src/pages/Profile.tsx=/me', 'src/pages/Profile.tsx=/people/:id']\n"
                               "    shell: ['apps/admin/src/auth/**']\n"
                               "    e2e: ['e2e-admin/**/*.spec.ts']\n",
    # An auth guard (shell) rendering the login page on every route: not the
    # router, so a Login change still reaches the shell.
    "apps/admin/src/pages/Login.tsx": "export default () => 'login';\n",
    "apps/admin/src/auth/RequireAuth.tsx": "import Login from '../pages/Login';\nimport F from '../pages/Forbidden';\n"
                                           "export const RequireAuth = [Login, F];\n",
    "apps/admin/src/pages/Forbidden.tsx": "export default () => 403;\n",
    # A splat parent hosting descendant routes.
    "apps/admin/src/pages/Shop.tsx": "export default () => 'shop';\n",
    "apps/admin/src/pages/Cart.tsx": "export default () => 'cart';\n",
    # One page the router mounts on two routes.
    "apps/admin/src/pages/Profile.tsx": "export default () => 'me';\n",
    # A smoke unit test rendering every page is not the router.
    "apps/admin/src/routes.test.tsx": "".join("import P%d from './pages/%s';\n" % (i, n) for i, n in enumerate(
        ["Orders", "Home", "Shop", "Cart", "Profile", "Login", "Forbidden"])) + "test('all', () => 1);\n",
    "e2e-admin/me.spec.ts": "test('me @route:/me', () => 1);\n",
    "e2e-admin/people.spec.ts": "test('person @route:/people/:id', () => 1);\n",
    # A parent page over a route another page's second map entry names.
    "apps/admin/src/pages/People.tsx": "export default () => 'people';\n",
    "e2e-admin/people-list.spec.ts": "test('people @route:/people', () => 1);\n",
    "e2e-admin/cart.spec.ts": "test('cart @route:/shop/cart', () => 1);\n",
    "e2e-admin/shop.spec.ts": "test('shop @route:/shop/*', () => 1);\n",
    "e2e-admin/login.spec.ts": "test('login @route:/login', () => 1);\n",
    # A vendored spec matching the e2e glob is never a route spec.
    "e2e-admin/vendor/ghost.spec.ts": "test('ghost @route:/admin/orders', () => 1);\n",
}


def git(root, *args):
    return subprocess.run(["git", "-c", "user.email=t@example.invalid", "-c", "user.name=t"] + list(args),
                          cwd=root, check=True, capture_output=True, text=True).stdout


def scenario(root, mods, config=None, closure=False, deletes=(), env=None):
    git(root, "checkout", "-q", "-B", "scenario", "base")
    write(root, mods)
    for d in deletes:
        os.remove(os.path.join(root, d))
    git(root, "add", "-A")
    git(root, "commit", "-qm", "scenario", "--allow-empty")
    args = [sys.executable, SELECTOR, "--root", root, "--base", "base", "--lane-decision", LANE]
    if config:
        args += ["--config", os.path.join(root, config)]
    if closure:
        args += ["--closure"]
    p = subprocess.run(args, capture_output=True, text=True, check=False,
                       env=dict(os.environ, **(env or {})))
    if p.returncode != 0:
        raise AssertionError("selector exited %d: %s" % (p.returncode, p.stderr))
    return json.loads(p.stdout)


def e2e_is(desc, rec, mode, routes=None, specs=None):
    e = rec.get("e2e") or {}
    ok = e.get("mode") == mode
    if routes is not None:
        ok = ok and e.get("routes") == routes
    if specs is not None:
        ok = ok and e.get("specs") == specs
    check(desc, ok, dict(rec, tests=rec.get("tests"), reason="%s | e2e=%s" % (rec.get("reason"), json.dumps(e))))


def whole(rec, pkg):
    """Widened to the whole package: handed to T2 (#1904), never a whole T1
    target - T1 keeps only the files it selected in that package by name."""
    return (any(d["package"] == pkg for d in rec["t2_whole_packages"])
            and not any(t["package"] == pkg and not t["files"] for t in rec["targets"]))


def impact_cases(root):
    A, W = "apps/api/src/", "apps/web/app/"
    git(root, "tag", "base")

    # --- db column reach ---------------------------------------------------
    rec = scenario(root, {"packages/db/migrations/0002_note.sql": "-- note grows\nALTER TABLE orders ALTER COLUMN note TYPE varchar(400);\n"})
    expect("db: a one-column migration selects that column's code, the migration test and the table's RLS test",
           rec, "targets",
           must=[A + "orders-note.test.ts", "packages/db/src/migrate.test.ts", A + "orders.rls.test.ts"],
           must_not=[A + "orders-total.test.ts", A + "users.test.ts", A + "users.rls.test.ts",
                     W + "orders/page.test.tsx"])
    check("db: the migration path left the full lane", "lane full" not in rec["reason"], rec)
    check("db: the touched object is recorded", rec["impact"]["db"]["objects"] == [{"table": "orders", "column": "note"}], rec)
    e2e_is("db: a column change with an unchanged contract runs no E2E", rec, "none")

    rec = scenario(root, {"packages/db/src/schema.ts": IMPACT["packages/db/src/schema.ts"].replace(
        "total: integer('total')", "total: bigint('total')")})
    expect("db: an ORM model column change selects that column's code only", rec, "targets",
           must=[A + "orders-total.test.ts", "packages/db/src/migrate.test.ts"],
           must_not=[A + "orders-note.test.ts", A + "users.test.ts"])

    rec = scenario(root, {"packages/db/migrations/0002_add.sql": "ALTER TABLE orders ADD COLUMN region text NOT NULL;\n"})
    expect("db: NOT NULL without a default reaches every writer of the table", rec, "targets",
           must=[A + "orders-note.test.ts", A + "orders-total.test.ts"], must_not=[A + "users.test.ts"])

    rec = scenario(root, {"packages/db/migrations/0002_fn.sql":
                          "CREATE FUNCTION bump() RETURNS trigger AS $$ BEGIN RETURN NEW; END $$ LANGUAGE plpgsql;\n"})
    check("db: an unresolvable statement widens to the owning package, never narrower",
          rec["verdict"] == "targets" and whole(rec, "packages/db"), rec)

    rec = scenario(root, {"packages/db/migrations/0002_fn.sql":
                          "CREATE OR REPLACE FUNCTION stamp_orders() RETURNS trigger AS $$\n"
                          "BEGIN NEW.note := 'x'; RETURN NEW; END $$ LANGUAGE plpgsql;\n"})
    expect("db: a trigger function a migration attaches resolves to its table's code, not the whole package",
           rec, "targets", must=[A + "orders-note.test.ts", A + "orders-total.test.ts", "packages/db/src/migrate.test.ts"],
           must_not=[A + "users.test.ts"])
    check("db: ... and runs no package whole", not rec["impact"]["db"]["whole_packages"], rec)

    rec = scenario(root, {"packages/db/migrations/0002_fn.sql":
                          "CREATE OR REPLACE FUNCTION order_total(i int) RETURNS int AS $f$\n"
                          "  SELECT total FROM public.orders WHERE id = i\n$f$ LANGUAGE sql;\n"})
    expect("db: a function reaches the readers of the tables its body reads", rec, "targets",
           must=[A + "orders-note.test.ts"], must_not=[A + "users.test.ts"])

    rec = scenario(root, {"packages/db/migrations/0002_fn.sql":
                          "CREATE FUNCTION dyn(t text) RETURNS void AS $$ BEGIN EXECUTE 'delete from ' || t; END $$ "
                          "LANGUAGE plpgsql;\n"})
    check("db: a function running dynamic SQL names no table: the owning package whole",
          rec["verdict"] == "targets" and whole(rec, "packages/db"), rec)

    # --- #1904: DO blocks, roles, schema/function privileges, the T2 hand-off
    rls = [A + "orders.rls.test.ts", A + "users.rls.test.ts", A + "items.rls.test.ts"]
    rec = scenario(root, {"packages/db/migrations/0002_role.sql":
                          "DO $$ BEGIN CREATE ROLE r NOLOGIN; "
                          "EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL; END $$;\n"})
    expect("db: a role made in a DO block resolves: the migration test and every security test, nothing else",
           rec, "targets", must=["packages/db/src/migrate.test.ts"] + rls,
           must_not=[A + "users.test.ts", A + "orders-note.test.ts", "packages/db/src/items.test.ts"])
    check("db: ... with nothing unresolved and no package whole",
          rec["impact"]["db"]["unresolved"] == [] and rec["impact"]["db"]["whole_packages"] == []
          and rec["t2_whole_packages"] == [] and rec["impact"]["db"]["privileges"] is True, rec)

    rec = scenario(root, {"packages/db/migrations/0002_fn.sql":
                          "CREATE OR REPLACE FUNCTION order_sum(i int) RETURNS int LANGUAGE sql STABLE AS $fn$\n"
                          "  SELECT total FROM orders WHERE id = i\n$fn$;\n",
                          A + "sum.ts": "export const qSum = 'select order_sum($1)';\n",
                          A + "sum.test.ts": "import { qSum } from './sum';\ntest('s', () => qSum);\n"})
    expect("db: a non-dynamic LANGUAGE sql function resolves to the code naming it and its tables' readers",
           rec, "targets", must=[A + "sum.test.ts", A + "orders-note.test.ts"], must_not=[A + "users.test.ts"])
    check("db: ... recorded as the function's name, no package whole",
          {"table": "order_sum", "column": "*"} in rec["impact"]["db"]["objects"]
          and rec["t2_whole_packages"] == [], rec)

    dyn = {"packages/db/migrations/0002_dyn.sql":
           "DO $$ BEGIN EXECUTE format('GRANT SELECT ON %I TO r', 'orders'); END $$;\n"}
    rec = scenario(root, dyn)
    check("db: a DO block running EXECUTE format(...) stays unresolved",
          any("dynamic SQL" in u for u in rec["impact"]["db"]["unresolved"]), rec)
    check("db: ... its package is handed WHOLE to T2, not run whole in T1",
          rec["verdict"] == "targets" and whole(rec, "packages/db")
          and rec["t2_whole_packages"][0]["reason"].startswith("db: unresolved: "), rec)
    check("db: ... T1 keeps the migration test in that package, never the rest of it",
          {"tool": "vitest", "package": "packages/db", "files": ["src/migrate.test.ts"]} in rec["targets"]
          and "packages/db/src/items.test.ts" not in selected(rec), rec)
    expect("db: ... and every security test stays in T1", rec, "targets", must=rls)
    check("db: ... the reason says where the package runs", "whole in T2, not T1: packages/db" in rec["reason"], rec)
    rec = scenario(root, dyn, closure=True)
    check("db: the closure walk (T2's selection) runs the deferred package whole",
          {"tool": "vitest", "package": "packages/db", "files": []} in rec["targets"]
          and rec["t2_whole_packages"] == [], rec)

    rec = scenario(root, {"packages/db/migrations/0002_age.sql": "ALTER TABLE users ADD COLUMN age int;\n"})
    check("db: a table declared shared runs its owning package whole and every reader of the table",
          rec["verdict"] == "targets" and whole(rec, "packages/db") and A + "users.test.ts" in selected(rec), rec)

    rec = scenario(root, {"apps/api/src/orders-all.ts": "export const all = (p) => p.orders.findMany();\n",
                          "apps/api/src/orders-all.test.ts": "import { all } from './orders-all';\ntest('a', () => all);\n",
                          "packages/db/migrations/0002_note.sql": "ALTER TABLE orders ALTER COLUMN note TYPE text;\n"})
    expect("db: an ORM whole-row read (findMany without select) counts as reading the column", rec, "targets",
           must=[A + "orders-all.test.ts"], must_not=[A + "orders-total.test.ts"])

    rec = scenario(root, {"sql/0009.sql": "DO $$ BEGIN PERFORM 1; END $$;\n"})
    check("db: unresolvable with no owning package is full, never none",
          rec["verdict"] == "full" and "db:" in rec["reason"], rec)

    rec = scenario(root, {"packages/db/migrations/0002_note.sql": "ALTER TABLE orders ADD COLUMN x int;\n"},
                   config=".github/no-db.yml")
    check("db: without a db declaration a migration stays in the full lane", rec["verdict"] == "full"
          and "lane full" in rec["reason"], rec)

    rec = scenario(root, {"packages/db/migrations/0002_note.sql": "ALTER TABLE orders ADD COLUMN x int;\n"},
                   config=".github/bad-db.yml")
    check("db: an unknown db key is full", rec["verdict"] == "full" and "colums" in rec["reason"], rec)

    # --- the contract stop -------------------------------------------------
    rec = scenario(root, {A + "handler.ts": IMPACT[A + "handler.ts"] + "// refactor\n"})
    expect("contract: a backend change with an unchanged snapshot runs its tests and the contract test",
           rec, "targets", must=[A + "handler.test.ts", A + "contract.test.ts"],
           must_not=[W + "orders/page.test.tsx", W + "users/page.test.tsx"])
    e2e_is("contract: ... and no E2E", rec, "none")
    check("contract: the stop is recorded", rec["impact"]["contracts"][0]["status"] == "equal", rec)

    changed_api = json.loads(OPENAPI_BASE)
    changed_api["components"]["schemas"]["Order"]["properties"]["note"] = {"type": "string"}
    rec = scenario(root, {A + "handler.ts": IMPACT[A + "handler.ts"] + "// note\n",
                          "apps/api/openapi.json": json.dumps(changed_api, indent=1, sort_keys=True) + "\n"})
    expect("contract: a changed operation reaches the consumers that call it, and only them", rec, "targets",
           must=[A + "contract.test.ts", W + "orders/page.test.tsx"], must_not=[W + "users/page.test.tsx"])
    e2e_is("contract: ... and that page's route specs", rec, "routes", routes=["/orders"], specs=["e2e/orders.spec.ts"])
    check("contract: the changed operation is named",
          [o["operationId"] for o in rec["impact"]["contracts"][0]["operations"]] == ["getOrder"], rec)

    rec = scenario(root, {"apps/api/openapi.json": "{ not json\n"})
    check("contract: a snapshot that cannot be compared widens to every consumer (never none)",
          rec["verdict"] == "targets" and W + "users/page.test.tsx" in selected(rec)
          and rec["e2e"]["mode"] == "smoke", rec)

    rec = scenario(root, {"packages/db/migrations/0002_p.sql": "CREATE POLICY p ON order_items USING (true);\n"})
    expect("db: a migration-only change reaches code naming the table by its unchanged ORM identifier",
           rec, "targets", must=["packages/db/src/items.test.ts", A + "items.rls.test.ts"],
           must_not=[A + "orders.rls.test.ts", A + "orders-note.test.ts"])

    rec = scenario(root, {"packages/db/migrations/0002_g.sql": "GRANT SELECT ON ALL TABLES IN SCHEMA public TO anon;\n"})
    expect("db: an unresolved schema-wide statement runs every security test", rec, "targets",
           must=[A + "orders.rls.test.ts", A + "users.rls.test.ts", A + "items.rls.test.ts"])

    rec = scenario(root, {"packages/db/migrations/0002_d.sql": "ALTER TABLE orders ALTER COLUMN note DROP DEFAULT;\n"})
    expect("db: DROP DEFAULT reaches every writer of the table", rec, "targets",
           must=[A + "orders-total.test.ts", A + "orders-note.test.ts"])

    sec_api = json.loads(OPENAPI_BASE)
    sec_api["components"]["securitySchemes"] = {"bearer": {"type": "http", "scheme": "bearer"}}
    rec = scenario(root, {"apps/api/openapi.json": json.dumps(sec_api, indent=1, sort_keys=True) + "\n"})
    check("contract: a change outside every operation (security scheme) is every consumer, never equal",
          rec["impact"]["contracts"][0]["status"] == "all" and rec["e2e"]["mode"] == "smoke", rec)

    blind_api = json.loads(OPENAPI_BASE)
    blind_api["paths"]["/{tenant}/stats"] = {"get": {"responses": {"200": {"description": "ok"}}}}
    rec = scenario(root, {"apps/api/openapi.json": json.dumps(blind_api, indent=1, sort_keys=True) + "\n"})
    check("contract: an operation with no operationId and a leading parameter cannot be looked for: every consumer",
          rec["impact"]["contracts"][0]["status"] == "all" and W + "users/page.test.tsx" in selected(rec), rec)

    rec = scenario(root, {A + "handler.ts": IMPACT[A + "handler.ts"] + "// x\n"}, config=".github/no-contract.yml")
    e2e_is("contract: a backend with no declared contract has unknown HTTP reach: @smoke", rec, "smoke")

    # --- route scope -------------------------------------------------------
    rec = scenario(root, {W + "orders/page.tsx": IMPACT[W + "orders/page.tsx"] + "// tweak\n"})
    expect("routes: a one-page change runs that page's tests only", rec, "targets",
           must=[W + "orders/page.test.tsx"], must_not=[W + "users/page.test.tsx", A + "handler.test.ts",
                                                       A + "contract.test.ts", "e2e/orders.spec.ts"])
    e2e_is("routes: ... and that route's specs only", rec, "routes", routes=["/orders"], specs=["e2e/orders.spec.ts"])

    # A declared map: the router imports every page, and reaching it through a
    # page is that page's route - not the shell.
    rec = scenario(root, {"apps/admin/src/pages/Orders.tsx": "export default () => 2;\n"}, config=".github/map.yml")
    expect("routes (map): a one-page change runs that page's tests only", rec, "targets",
           must=["apps/admin/src/pages/Orders.test.tsx"], must_not=["apps/admin/src/pages/Home.test.tsx"])
    e2e_is("routes (map): ... and its routes' specs, though the router imports the page", rec, "routes",
           routes=["/admin", "/admin/orders"], specs=["e2e-admin/home.spec.ts", "e2e-admin/orders.spec.ts"])
    rec = scenario(root, {"apps/admin/src/components/Badge.tsx": "export const Badge = 2;\n"}, config=".github/map.yml")
    e2e_is("routes (map): a component reaches every page rendering it, through a wrapper into another page",
           rec, "routes", routes=["/admin", "/admin/orders"])
    # A map names no layouts, so a parent page may render an <Outlet> for the
    # routes under it: its change runs its child routes' specs too.
    rec = scenario(root, {"apps/admin/src/pages/Home.tsx": IMPACT["apps/admin/src/pages/Home.tsx"] + "// tweak\n"},
                   config=".github/map.yml")
    e2e_is("routes (map): a parent page reaches the routes nested under it", rec, "routes",
           routes=["/admin", "/admin/orders"], specs=["e2e-admin/home.spec.ts", "e2e-admin/orders.spec.ts"])
    rec = scenario(root, {"apps/admin/src/pages/Login.tsx": "export default () => 'login2';\n"},
                   config=".github/map.yml")
    e2e_is("routes (map): a page a guard rendering two pages imports still reaches the shell: @smoke", rec, "smoke")
    rec = scenario(root, {"apps/admin/src/pages/Login.tsx": "export default () => 'login3';\n"},
                   config=".github/map-noshell.yml")
    e2e_is("routes (map): ... and so when the router is not in `shell`", rec, "smoke")
    rec = scenario(root, {"apps/admin/src/pages/Profile.tsx": "export default () => 'me3';\n"},
                   config=".github/map-noshell.yml")
    e2e_is("routes (map): a page on two routes reaches both", rec, "routes",
           routes=["/me", "/people/:id"], specs=["e2e-admin/me.spec.ts", "e2e-admin/people.spec.ts"])
    rec = scenario(root, {"apps/admin/src/pages/Profile.tsx": "export default () => 'me2';\n"}, config=".github/map.yml")
    e2e_is("routes (map): a page the router mounts on two routes reaches both, not the shell", rec, "routes",
           routes=["/me", "/people/:id"], specs=["e2e-admin/me.spec.ts", "e2e-admin/people.spec.ts"])
    rec = scenario(root, {"apps/admin/src/pages/People.tsx": "export default () => 'people2';\n"}, config=".github/map.yml")
    e2e_is("routes (map): a parent page reaches a child route named by another page's second entry", rec, "routes",
           routes=["/people", "/people/:id"], specs=["e2e-admin/people-list.spec.ts", "e2e-admin/people.spec.ts"])
    rec = scenario(root, {"apps/admin/src/pages/Shop.tsx": "export default () => 'shop2';\n"}, config=".github/map.yml")
    e2e_is("routes (map): a splat parent reaches its descendant routes", rec, "routes",
           routes=["/shop/*", "/shop/cart"], specs=["e2e-admin/cart.spec.ts", "e2e-admin/shop.spec.ts"])
    rec = scenario(root, {"apps/admin/src/App.tsx": IMPACT["apps/admin/src/App.tsx"] + "// tweak\n"},
                   config=".github/map.yml")
    e2e_is("routes (map): the router itself is the shell: @smoke", rec, "smoke")

    rec = scenario(root, {W + "components/Table.tsx": "export const Table = 2;\n"})
    e2e_is("routes: a shared component reaches the pages importing it", rec, "routes",
           routes=["/orders", "/users"], specs=["e2e/orders.spec.ts", "e2e/users.spec.ts"])

    rec = scenario(root, {W + "components/Header.tsx": "export const Header = 2;\n"})
    e2e_is("routes: a file the root layout imports is the shell: @smoke on every route", rec, "smoke")

    rec = scenario(root, {W + "components/Unused.tsx": "export const Unused = 2;\n"})
    e2e_is("routes: a UI file no route reaches widens to @smoke, never none", rec, "smoke")

    rec = scenario(root, {W + "settings/page.tsx": "export default () => 2;\n"})
    e2e_is("routes: a route with no @route spec widens to @smoke", rec, "smoke")

    rec = scenario(root, {"e2e/users.spec.ts": "test('users list @route:/users', () => 2);\n"})
    check("routes: a changed spec runs itself, and is never a unit-test target",
          rec["e2e"]["specs"] == ["e2e/users.spec.ts"] and "e2e/users.spec.ts" not in selected(rec), rec)

    rec = scenario(root, {"tools/report.ts": "import { fmt } from '@fx/shared';\nconsole.log(fmt(2));\n"})
    e2e_is("routes: code outside every app and contract backend has unknown HTTP reach: @smoke", rec, "smoke")

    rec = scenario(root, {"packages/shared/src/fmt.ts": "export const fmt = (n: number) => String(n) + '';\n"})
    e2e_is("routes: a library an undeclared entry point also imports is @smoke", rec, "smoke")
    rec = scenario(root, {"packages/shared/src/fmt.ts": "export const fmt = (n: number) => String(n) + '';\n"},
                   deletes=["tools/report.ts"])
    e2e_is("routes: without the undeclared entry point the library reaches /orders only", rec, "routes",
           routes=["/orders"])
    rec = scenario(root, {W + "docs/page.mdx": "# Docs v2\n"})
    e2e_is("routes: a page no import graph reads (.mdx) is still its route's root", rec, "routes",
           routes=["/docs"], specs=["e2e/docs.spec.ts"])
    rec = scenario(root, {W + "stray.css": ".x { color: blue; }\n"})
    e2e_is("routes: a stylesheet nothing imports widens to @smoke, never none", rec, "smoke")

    go_env = {"SELECT_TESTS_GO_CMD": json.dumps([sys.executable, os.path.join(root, "go-stub.py")])}
    rec = scenario(root, {"svc/h/h.go": "package h\n\nfunc H() {}\n"}, env=go_env)
    e2e_is("routes: a Go change in no contract backend has unknown HTTP reach: @smoke", rec, "smoke")

    rec = scenario(root, {"pnpm-lock.yaml": "lockfileVersion: 9\n"})
    e2e_is("routes: a full verdict is the full E2E run", rec, "full")
    rec = scenario(root, {W + "orders/page.tsx": IMPACT[W + "orders/page.tsx"] + "// x\n"}, config=".github/no-db.yml")
    check("routes: without a routes declaration the record has no e2e scope", rec["e2e"] is None, rec)
    rec = scenario(root, {"packages/db/migrations/0002_note.sql": "ALTER TABLE orders ADD COLUMN x int;\n"},
                   config=".github/bad-db.yml")
    e2e_is("routes: a selector error is the full E2E run, never 'no routes declared'", rec, "full")

    rec = scenario(root, {W + "orders/page.tsx": IMPACT[W + "orders/page.tsx"] + "// tweak\n"}, closure=True)
    e2e_is("routes: --closure keeps the same stops", rec, "routes", routes=["/orders"])
    git(root, "checkout", "-q", "base")


# The statements of the first consumer's migration that ran a whole package in
# T1 (#1904; its header comment trimmed): three DO blocks (one an EXECUTE of a
# literal), a SECURITY DEFINER LANGUAGE sql function, a role and its grants.
MIGRATION_3152 = (
    'BEGIN;\n'
    "SET LOCAL lock_timeout = '5s';\n"
    '\n'
    'ALTER TABLE replication_onboarding.enrolled_files\n'
    '  ADD COLUMN IF NOT EXISTS running_holder_revision text;\n'
    '\n'
    'DO $$\n'
    'BEGIN\n'
    "  IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname OPERATOR(pg_catalog.=) 'service') THEN\n"
    "    EXECUTE 'GRANT UPDATE (running_holder_revision) ON replication_onboarding.enrolled_files TO service';\n"
    '  END IF;\n'
    'END;\n'
    '$$;\n'
    '\n'
    'COMMENT ON COLUMN replication_onboarding.enrolled_files.running_holder_revision IS\n'
    "  'The serving revision of the process whose running hold covers this file, set with running_holder_pid; NULL = unknown or off Cloud Run. Read by revision_holds_long_steps().';\n"
    '\n'
    'CREATE OR REPLACE FUNCTION replication_onboarding.revision_holds_long_steps(rev text)\n'
    'RETURNS boolean\n'
    'LANGUAGE sql\n'
    'STABLE\n'
    'SECURITY DEFINER\n'
    'SET search_path = pg_catalog, pg_temp\n'
    'AS $fn$\n'
    '  SELECT EXISTS (\n'
    '    SELECT 1\n'
    '      FROM replication_onboarding.enrolled_files f\n'
    '     WHERE f.running_holder_revision OPERATOR(pg_catalog.=) rev\n'
    '       AND f.running_holder_pid IS NOT NULL\n'
    '       AND f.running_started_at IS NOT NULL\n'
    '       AND f.current_stage::text OPERATOR(pg_catalog.=) ANY (\n'
    "             ARRAY['column-trial', 'bulk', 'apply-index', 'verdict', 'erd-resync', 'erd-validate']::text[])\n"
    "       AND NOT (f.current_stage::text OPERATOR(pg_catalog.=) 'bulk' AND f.bulk_started_at IS NOT NULL)\n"
    '       AND EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity a\n'
    '                    WHERE a.pid OPERATOR(pg_catalog.=) f.running_holder_pid)\n'
    '  )\n'
    '$fn$;\n'
    '\n'
    'REVOKE ALL ON FUNCTION replication_onboarding.revision_holds_long_steps(text) FROM PUBLIC;\n'
    '\n'
    'COMMENT ON FUNCTION replication_onboarding.revision_holds_long_steps(text) IS\n'
    "  'True while a live session of the given serving revision holds a file at a long stage kind, in any organisation. '\n"
    "  'Asked by the deploy before it lets a draining revision go (#45462). Reads as its owner so per-organisation row '\n"
    "  'security cannot hide holds and end the drain early. One boolean, no row data. EXECUTE: replication_onboarding_drain_reader only.';\n"
    '\n'
    '-- Roles are cluster-wide: two databases migrating at once can both pass an\n'
    "-- existence check, so the loser's CREATE is caught, never checked first.\n"
    'DO $$\n'
    'BEGIN\n'
    '  CREATE ROLE replication_onboarding_drain_reader NOLOGIN;\n'
    'EXCEPTION WHEN duplicate_object OR unique_violation THEN NULL;\n'
    'END;\n'
    '$$;\n'
    '\n'
    'GRANT USAGE ON SCHEMA replication_onboarding TO replication_onboarding_drain_reader;\n'
    'GRANT EXECUTE ON FUNCTION replication_onboarding.revision_holds_long_steps(text) TO replication_onboarding_drain_reader;\n'
    'GRANT replication_onboarding_drain_reader TO CURRENT_USER;\n'
    '\n'
    '-- The door must read past row security, or the drain sees no hold in any other\n'
    '-- organisation and lets a revision go mid-step.\n'
    'DO $$\n'
    'BEGIN\n'
    '  IF NOT EXISTS (\n'
    '    SELECT 1 FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_roles r ON r.oid OPERATOR(pg_catalog.=) p.proowner\n'
    "     WHERE p.oid OPERATOR(pg_catalog.=) 'replication_onboarding.revision_holds_long_steps(text)'::regprocedure\n"
    '       AND (r.rolbypassrls OR r.rolsuper)\n'
    '  ) THEN\n'
    "    RAISE EXCEPTION '3152: replication_onboarding.revision_holds_long_steps(text) is owned by a role under row security. Fix: own it by the migrating login, which holds BYPASSRLS (0157)';\n"
    '  END IF;\n'
    'END;\n'
    '$$;\n'
    '\n'
    'COMMIT;\n'
)


def impact_unit_cases():
    import importlib.util
    spec = importlib.util.spec_from_file_location("select_tests", SELECTOR)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    # _Word: the substring pre-check before the case-insensitive word regex
    # never changes a result - it agrees with the bare regex on every case,
    # including the two non-ASCII letters `re.I` folds to ASCII (IntegrateIT#45929).
    import re as _re
    texts = ["SELECT * FROM Order_Items", "orderItemsTotal", "my_order_items_x", "$order_items",
             "ORDER_\u0131TEMS", "ORDER_\u0130TEMS", "order_\u017fhip", "order_ship", "", "x order_items y"]
    for w in ["order_items", "orderItems", "order_ship", "\u00e9tat"]:
        bare = _re.compile(r"(?<![\w$])%s(?![\w$])" % _re.escape(w), _re.I)
        ww = mod._Word(w)
        for t in texts + ["\u00c9TAT ok"]:
            low = mod._fold(t)
            check("_Word(%r) on %r: pre-checked search agrees with the bare regex" % (w, t),
                  bool(ww.search(t, low)) == bool(bare.search(t)) == bool(ww.search(t)))
    # _fold over EVERY code point: wherever `re.I` matches a character to an
    # ASCII letter, the fold holds that letter - so the substring pre-check can
    # never miss what the regex finds (dotted capital I did, IntegrateIT #45974).
    any_letter = _re.compile(r"[a-z]", _re.I)
    misses = []
    for cp in range(0x80, 0x110000):
        if 0xD800 <= cp <= 0xDFFF:
            continue
        c = chr(cp)
        if any_letter.fullmatch(c):
            folded = mod._fold(c)
            misses += [hex(cp) for a in "abcdefghijklmnopqrstuvwxyz"
                       if _re.fullmatch(a, c, _re.I) and folded != a]
    check("_fold: every character re.I folds to an ASCII letter folds to it here (%s)" % misses, not misses)
    check("_fold: an ASCII text is lowercased as is", mod._fold("Order_Items") == "order_items")
    # ts_specifiers: the keyword leads its regex and the word boundary is checked
    # in code - the same matches a leading \\b gave, found 4x faster.
    every, rt = mod.ts_specifiers(
        "reimport('a'); xfrom 'b'; $from('c'); import('d');\n"
        "import type { T } from 'e'; import { v } from 'f';\n"
        "import type { U } from 'g'; import { w } from 'g';\n"
        "export type * from 'h'; const k = myimport('i');\n")
    check("ts_specifiers: a keyword inside a longer word is not an import",
          not ({"a", "b", "i"} & every), None)
    check("ts_specifiers: `$` before a keyword is still a boundary, as with \\b",
          "c" in every and "d" in every, None)
    check("ts_specifiers: a specifier only in type statements is type-only",
          {"e", "h"} <= every and not ({"e", "h"} & rt), None)
    check("ts_specifiers: a specifier imported both ways is runtime",
          {"f", "g"} <= rt, None)
    # A backtick-quoted specifier is legal only as a call argument. Prose in a
    # comment - "the `from`..`to` window" - read as an import of `..`, the
    # directory's index, and linked an app's boot file into 569 tests
    # (IntegrateIT #46920).
    every, _ = mod.ts_specifiers(
        "/** The longest `from`..`to` span; see `import`x`. */\n"
        "const m = await import(`./dyn.js`); vi.mock(`./mocked.js`);\n"
        "import { a } from './real.js';\n")
    check("ts_specifiers: a backtick 'specifier' after a static from/import is prose, not an import",
          not ({"..", "x"} & every), every)
    check("ts_specifiers: a backtick specifier inside a call (import(), vi.mock()) is still an import",
          {"./dyn.js", "./mocked.js", "./real.js"} <= every, every)
    # git_show: absent at base is None; present but unreadable (a blob a
    # partial clone lacks) raises, so the adapter widens instead of reading "".
    gs = tempfile.mkdtemp(prefix="gitshow-")
    try:
        gcmd = ["git", "-c", "user.email=t@example.invalid", "-c", "user.name=t"]
        subprocess.run(["git", "init", "-q"], cwd=gs, check=True)
        os.makedirs(os.path.join(gs, "d"))
        with open(os.path.join(gs, "d", "m.ts"), "w", encoding="utf-8") as fh:
            fh.write("export const t = 1;\n")
        subprocess.run(gcmd + ["add", "-A"], cwd=gs, check=True)
        subprocess.run(gcmd + ["commit", "-qm", "b"], cwd=gs, check=True)
        check("git_show: a file present at the revision is read", mod.git_show(gs, "HEAD", "d/m.ts") == "export const t = 1;\n", None)
        check("git_show: a file absent at the revision is None", mod.git_show(gs, "HEAD", "d/n.ts") is None, None)
        blob = subprocess.run(["git", "rev-parse", "HEAD:d/m.ts"], cwd=gs, check=True,
                              capture_output=True, text=True).stdout.strip()
        obj = os.path.join(gs, ".git", "objects", blob[:2], blob[2:])
        os.chmod(obj, 0o644)  # git writes objects read-only
        os.remove(obj)
        try:
            mod.git_show(gs, "HEAD", "d/m.ts")
            check("git_show: an unreadable blob raises, never reads as empty", False)
        except mod.SelectError:
            check("git_show: an unreadable blob raises, never reads as empty", True)
    finally:
        shutil.rmtree(gs, ignore_errors=True)
    objs, unres, _ = mod.sql_objects(
        "BEGIN;\n-- c; with a semicolon\nALTER TABLE public.\"Orders\" ADD COLUMN IF NOT EXISTS note text DEFAULT 'a;b';\n"
        "CREATE UNIQUE INDEX CONCURRENTLY o_idx ON orders USING btree (tenant_id, lower(email));\n"
        "CREATE INDEX i2 ON orders (created_at DESC);\nALTER TABLE orders RENAME COLUMN a TO b;\n"
        "ALTER TABLE orders ENABLE ROW LEVEL SECURITY;\nCREATE POLICY p ON items USING (true);\n"
        "COMMENT ON COLUMN orders.note IS 'x';\nCOMMIT;\n")
    check("sql: column-level statements resolve to their columns", unres == [] and objs == {
        ("Orders", "note"), ("orders", "*"), ("orders", "created_at"), ("orders", "a"), ("orders", "b"),
        ("items", "*")}, {"verdict": "", "reason": repr((objs, unres)), "tests": [], "always_run": [], "targets": []})
    objs, unres, _ = mod.sql_objects(
        "CREATE OR REPLACE FUNCTION s.f() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN\n"
        "  UPDATE s.audit SET n = n + 1; PERFORM 1 FROM a JOIN b ON true FOR UPDATE SKIP LOCKED;\n"
        "  SELECT x FROM unnest(NEW.tags) x; RETURN NEW; END $$;\n"
        "CREATE TRIGGER t BEFORE INSERT ON s.items FOR EACH ROW EXECUTE PROCEDURE s.f();\n"
        "DROP TRIGGER IF EXISTS t0 ON other_t;\nDROP FUNCTION IF EXISTS s.g(int), h;\n")
    check("sql: functions, triggers and their drops resolve to names and tables", unres == [] and objs == {
        ("f", "*"), ("audit", "*"), ("a", "*"), ("b", "*"), (mod.TRIGGER_FN, "f"), ("items", "*"),
        ("other_t", "*"), ("g", "*"), ("h", "*")},
        {"verdict": "", "reason": repr((objs, unres)), "tests": [], "always_run": [], "targets": []})
    objs, unres, _ = mod.sql_objects("CREATE FUNCTION q() RETURNS int AS 'select 1' LANGUAGE sql;\n"
                                  "CREATE FUNCTION d() RETURNS void AS $$ BEGIN EXECUTE 'x'; END $$ LANGUAGE plpgsql;\n")
    check("sql: a quoted body or dynamic SQL stays unresolved", len(unres) == 2 and not objs, None)
    objs, unres, _ = mod.sql_objects("CREATE VIEW v AS SELECT 1;\nALTER TYPE e ADD VALUE 'x';\nSELECT do_things();\n")
    check("sql: views, types and bare SELECTs are unresolved, never ignored", len(unres) == 3 and not objs, None)
    # #1904: privileges and roles touch no table; a routine privilege names it.
    objs, unres, facts = mod.sql_objects(
        "GRANT USAGE ON SCHEMA app TO r;\nGRANT EXECUTE ON FUNCTION app.f(text), g() TO r;\n"
        "GRANT r TO CURRENT_USER;\nREVOKE ALL ON FUNCTION app.f(text) FROM PUBLIC;\nCREATE ROLE r2 NOLOGIN;\n"
        "CREATE SCHEMA IF NOT EXISTS app;\nCREATE SEQUENCE app.s;\nALTER FUNCTION app.f(text) OWNER TO r;\n"
        "GRANT UPDATE (note) ON TABLE app.orders TO r;\n")
    check("sql: schema, routine and role privileges and role DDL resolve without a table",
          unres == [] and objs == {("f", "*"), ("g", "*"), ("orders", "*")} and facts == {"read": 9, "privileges": True},
          {"verdict": "", "reason": repr((objs, unres, facts)), "tests": [], "always_run": [], "targets": []})
    objs, unres, _ = mod.sql_objects("GRANT SELECT ON ALL TABLES IN SCHEMA app TO r;\nDROP SCHEMA app CASCADE;\n"
                                     "ALTER SCHEMA app RENAME TO b;\nDROP OWNED BY r;\nDROP SEQUENCE s;\n"
                                     "DO LANGUAGE plpython3u $$ plpy.execute('x') $$;\n"
                                     "DO $$ DECLARE n int; BEGIN FOR n IN 1..3 LOOP UPDATE orders SET total = n; END LOOP; END $$;\n")
    check("sql: what can reach every table, and an unparsed DO statement, stays unresolved",
          len(unres) == 7, {"verdict": "", "reason": repr((objs, unres)), "tests": [], "always_run": [], "targets": []})
    objs, unres, facts = mod.sql_objects(
        "DO $$\nDECLARE\n  v int := 0;\nBEGIN\n  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'r') THEN\n"
        "    CREATE ROLE r NOLOGIN;\n  END IF;\n  PERFORM pg_advisory_xact_lock(1);\n"
        "  ALTER TABLE orders ADD COLUMN IF NOT EXISTS region text;\n  RAISE NOTICE 'done %', v;\n"
        "EXCEPTION WHEN duplicate_object THEN NULL;\nEND $$;\n")
    check("sql: a DO body's statements resolve as plain ones (DECLARE, IF, PERFORM, RAISE, EXCEPTION stripped)",
          unres == [] and objs == {("orders", "region")} and facts["privileges"],
          {"verdict": "", "reason": repr((objs, unres)), "tests": [], "always_run": [], "targets": []})
    objs, unres, _ = mod.sql_objects(MIGRATION_3152)
    check("sql: the first consumer's migration 3152 (three DO blocks, a SECURITY DEFINER function, a role) resolves",
          unres == [] and objs >= {("enrolled_files", "running_holder_revision"), ("enrolled_files", "*"),
                                   ("revision_holds_long_steps", "*")},
          {"verdict": "", "reason": repr((objs, unres)), "tests": [], "always_run": [], "targets": []})
    cases = {
        "next-pages": (["pages/index.tsx", "pages/users/[id].tsx", "pages/_app.tsx", "pages/api/x.ts"],
                       {"pages/index.tsx": "/", "pages/users/[id].tsx": "/users/:id"}, {"pages/_app.tsx"}),
        "sveltekit": (["src/routes/+page.svelte", "src/routes/(app)/items/[slug]/+page.svelte", "src/routes/+layout.svelte"],
                      {"src/routes/+page.svelte": "/", "src/routes/(app)/items/[slug]/+page.svelte": "/items/:slug"},
                      {"src/routes/+layout.svelte"}),
        "nuxt": (["pages/index.vue", "pages/posts/[id].vue", "layouts/default.vue", "app.vue"],
                 {"pages/index.vue": "/", "pages/posts/[id].vue": "/posts/:id"}, {"layouts/default.vue", "app.vue"}),
        "remix": (["app/root.tsx", "app/routes/_index.tsx", "app/routes/users.$id.tsx", "app/routes/_auth.login.tsx"],
                  {"app/routes/_index.tsx": "/", "app/routes/users.$id.tsx": "/users/:id",
                   "app/routes/_auth.login.tsx": "/login"}, {"app/root.tsx"}),
        "tanstack": (["src/routes/__root.tsx", "src/routes/index.tsx", "src/routes/posts/$postId.tsx"],
                     {"src/routes/index.tsx": "/", "src/routes/posts/$postId.tsx": "/posts/:postId"},
                     {"src/routes/__root.tsx"}),
        "next-app": (["app/layout.tsx", "app/(shop)/cart/page.tsx", "app/blog/[...slug]/page.tsx", "app/blog/layout.tsx"],
                     {"app/(shop)/cart/page.tsx": "/cart", "app/blog/[...slug]/page.tsx": "/blog/*"}, {"app/layout.tsx"}),
    }
    for fw, (fs, want_pages, want_shell) in cases.items():
        pages, layouts, shell = mod.derive_routes("", fw, fs, [])
        check("routes: %s file-based routing derives its routes and shell" % fw,
              pages == want_pages and shell == want_shell,
              {"verdict": "", "reason": repr((pages, shell)), "tests": [], "always_run": [], "targets": []})
    pages, _, _ = mod.derive_routes("ui", "map", ["ui/src/Users.tsx", "ui/src/Other.tsx"], ["src/Users.tsx=/admin/users"])
    check("routes: a declared map is used where routing is not file-based", pages == {"ui/src/Users.tsx": "/admin/users"}, None)
    sub = mod.parse_yaml_subset(IMPACT_CFG)
    check("config: the subset parser reads nested db / contracts / routes",
          sub["db"]["shared"] == ["users"] and sub["contracts"][0]["tests"] == ["apps/api/src/contract.test.ts"]
          and sub["routes"][0] == {"app": "apps/web", "framework": "next-app", "e2e": ["e2e/**/*.spec.ts"]}, None)
    try:
        import yaml
        check("config: the subset parser agrees with PyYAML on the nested schema", yaml.safe_load(IMPACT_CFG) == sub, None)
    except ImportError:
        pass
    for bad, why in (({"routes": [{"app": "x", "framework": "next-app", "map": ["a=/b"]}]}, "map off framework map"),
                     ({"routes": [{"app": "x", "framework": "gatsby"}]}, "unknown framework"),
                     ({"contracts": [{"snapshot": "a.json", "backend": ["x/**"]}]}, "contract without consumers"),
                     ({"diffCoverage": {"waivers": ["src/**|soon|2027-01-01"]}}, "waiver without an issue"),
                     ({"db": {"migrations": ["m/**"], "shared": ["drop table x"]}}, "shared that is not a name"),
                     ({"contracts": [{"snapshot": "a.json", "backend": ["x/**"], "consumers": ["y/**"],
                                      "command": "gen\ngit add a.json\n"}]}, "a multi-line contract command")):
        try:
            mod.validate_config(bad)
            check("config: refuses %s" % why, False)
        except mod.SelectError:
            check("config: refuses %s" % why, True)
    check("config: a well-formed waiver parses",
          mod.parse_waiver("apps/web/**|#123|2027-01-31") == ("apps/web/**", "#123", "2027-01-31"), None)


# ---------------------------------------------------------------------------
# entryHubs (IntegrateIT #46340): a registry and a message bundle every test
# reaches. A replay shaped like that PR - two entries moved out of the registry
# into a new module, its now-unused imports dropped, one message changed - must
# select the tests naming those entries plus the declared invariant and
# colocated tests; any edit the reader cannot name stays on the import walk.
HUB_REGISTRY = """import type { Pool } from 'pg';
import {
  keep,
  listDdm,
  readObject,
} from './helpers';
import { other } from './other-helper';

export const PLATFORM_ACTIONS = [
  {
    id: 'estate.read_object',
    effect: 'read-only',
    description:
      'One object of the run, with the fields of that SAME run. ' +
      'Refuses when the object is not in the run.',
    handler: async (pool: Pool) => readObject(pool),
  },
  {
    id: 'estate.list_ddm_classifications',
    effect: 'read-only',
    handler: async () => listDdm(),
  },
  {
    id: 'estate.other',
    effect: 'read-only',
    handler: async () => other(keep),
  },
];

function describe(s: string) {
  return s.trim();
}
"""
HUB_BUNDLE = """{
  "approvals": {
    "estateTitle": "Let this app read the estate",
    "estateDetail": "The app could list business processes."
  },
  "list": {
    "empty": "No apps yet"
  }
}
"""
A, U = "apps/api/src/", "apps/ui/src/"
HUB = {
    "package.json": '{"name": "hx-root", "private": true}\n',
    "pnpm-workspace.yaml": "packages: ['apps/*', 'packages/*']\n",
    "apps/api/package.json": '{"name": "@hx/api", "devDependencies": {"vitest": "1"}}\n',
    A + "helpers.ts": "export const keep = 1;\nexport const readObject = (p: unknown) => p;\nexport const listDdm = () => [];\nexport const spare = 2;\n",
    A + "other-helper.ts": "export const other = (k: number) => k;\n",
    A + "registry.ts": HUB_REGISTRY,
    A + "server.ts": "import { PLATFORM_ACTIONS } from './registry';\nexport const server = PLATFORM_ACTIONS;\n",
    A + "registry.test.ts": "import { PLATFORM_ACTIONS } from './registry';\ntest('own', () => PLATFORM_ACTIONS);\n",
    A + "actions.invariants.test.ts": "import { PLATFORM_ACTIONS } from './registry';\ntest('ids unique', () => PLATFORM_ACTIONS);\n",
    A + "read-object.test.ts": "import { server } from './server';\ntest('r', () => call(server, 'estate.read_object'));\n",
    A + "ddm.test.ts": "import { server } from './server';\ntest('d', () => call(server, 'estate.list_ddm_classifications'));\n",
    A + "other.test.ts": "import { server } from './server';\ntest('o', () => call(server, 'estate.other'));\n",
    A + "users.test.ts": "import { server } from './server';\ntest('u', () => server);\n",
    A + "orders.test.ts": "import { server } from './server';\ntest('o', () => server);\n",
    A + "billing.test.ts": "import { server } from './server';\ntest('b', () => server);\n",
    "packages/est/package.json": '{"name": "@hx/est", "devDependencies": {"vitest": "1"}}\n',
    "packages/est/src/index.ts": "export const est = 1;\n",
    "apps/ui/package.json": '{"name": "@hx/ui", "devDependencies": {"vitest": "1"}}\n',
    U + "i18n/en/hosted-apps.json": HUB_BUNDLE,
    U + "i18n/index.ts": "import hosted from './en/hosted-apps.json';\nexport const t = (k: string) => hosted;\n",
    U + "i18n/keys.test.ts": "import { t } from './index';\ntest('every key has a value', () => t);\n",
    U + "Approvals.test.tsx": "import { t } from './i18n';\ntest('a', () => t('approvals.estateDetail'));\n",
    U + "AppList.test.tsx": "import { t } from './i18n';\ntest('l', () => t('list.empty'));\n",
    U + "Widget.test.tsx": "import { t } from './i18n';\ntest('w', () => t);\n",
    "hub-config.yml": ("version: 1\ndepth: 2\nentryHubs:\n"
                       "  - glob: apps/api/src/registry.ts\n    kind: ts-entries\n"
                       "    invariantTests: ['apps/api/src/*.invariants.test.ts']\n"
                       "  - glob: 'apps/ui/src/i18n/en/*.json'\n    kind: json-keys\n"
                       "    invariantTests: [apps/ui/src/i18n/keys.test.ts]\n"),
    "plain-config.yml": "version: 1\ndepth: 2\n",
    # #1933: a test route server every route test boots through.
    A + "test-support/route-server.ts": "import { server } from '../server';\nexport const boot = () => server;\n",
    A + "test-support/route-server.test.ts": "import { boot } from './route-server';\ntest('boots', () => boot);\n",
    A + "routes-a.test.ts": "import { boot } from './test-support/route-server';\ntest('a', () => boot);\n",
    A + "routes-b.test.ts": "import { boot } from './test-support/route-server';\ntest('b', () => boot);\n",
    "harness-config.yml": ("version: 1\ndepth: 2\nentryHubs:\n"
                           "  - glob: apps/api/src/test-support/route-server.ts\n    kind: harness\n"),
    "bare-hub-config.yml": ("version: 1\ndepth: 2\nentryHubs:\n"
                            "  - glob: apps/api/src/server.ts\n    kind: harness\n"),
}
HUB_MOVED = """import type { Pool } from 'pg';
import {
  keep,
} from './helpers';
import { other } from './other-helper';
import { estateListDdmClassificationsAction, estateReadObjectAction } from '@hx/est/read-actions.js';

export const PLATFORM_ACTIONS = [
  // Reading one object: the est package owns the action.
  estateReadObjectAction,
  // The file-definition classes: the est package owns the action.
  estateListDdmClassificationsAction,
  {
    id: 'estate.other',
    effect: 'read-only',
    handler: async () => other(keep),
  },
];

function describe(s: string) {
  return s.trim();
}
"""
HUB_READ_ACTIONS = {
    "packages/est/src/read-actions.ts": "export const estateReadObjectAction = { id: 'estate.read_object' };\nexport const estateListDdmClassificationsAction = { id: 'estate.list_ddm_classifications' };\n",
    "packages/est/src/read-actions.test.ts": "import { estateReadObjectAction } from './read-actions';\ntest('ra', () => estateReadObjectAction);\n",
}


# The entry feed (selector 1.7.0): a registry that uses a handler in every
# shape seen in a real one, and tests that call an entry by every spelling.
FEED_REGISTRY = """import { runRead } from './read-handler';
import { runWrite } from './write-handler';
import { listAction } from './list-action';
import type { Ctx } from './ctx';
import { audit } from './audit';

const LIMITS = { max: 5 };

// Handler annotates an exported declaration too: a type is not a use.
type Handler = (ctx: Ctx) => unknown;
const guarded: Handler = async (ctx) => runWrite(ctx, LIMITS);
export const idle: Handler = () => null;

const LIST: readonly unknown[] = [
  { id: 'doc.read', handler: async (ctx: Ctx) => runRead(ctx) },
  { id: 'doc.write', handler: (ctx: Ctx) => guarded(ctx) },
  { id: 'doc.ping', handler: async () => 'runRead' },
  listAction,
];

export const ALL = LIST.map((a) => a);

export function dispatch(id: string) {
  audit(id);
  return ALL.find((a) => a === id);
}
"""
FEED = {
    A + "registry.ts": FEED_REGISTRY,
    A + "deep.ts": "export const deep = () => 1;\n",
    A + "read-handler.ts": "import { deep } from './deep';\nexport const runRead = (c: unknown) => deep();\n",
    A + "write-handler.ts": "export const runWrite = (c: unknown, l: unknown) => l;\n",
    A + "list-core.ts": "export const listCore = () => [];\n",
    A + "list-action.ts": "import { listCore } from './list-core';\nexport const listAction = {\n  id: 'doc.list',\n  handler: async () => listCore(),\n};\n",
    A + "ctx.ts": "export interface Ctx { org: string }\n",
    A + "audit.ts": "export const audit = (s: string) => s;\n",
    A + "server.ts": "import { ALL, dispatch } from './registry';\nexport const server = { ALL, dispatch };\n",
    A + "ids.ts": "export const DOC_READ = 'doc.read';\n",
    A + "test-support/call-read.ts": "import { server } from '../server';\nexport const callIt = () => call(server, 'doc.read');\n",
    A + "f-read.test.ts": "import { server } from './server';\ntest('r', () => call(server, 'doc.read'));\n",
    A + "f-url.test.ts": "import { server } from './server';\ntest('u', () => post(server, '/orgs/1/platform-actions/doc.read'));\n",
    A + "f-tool.test.ts": "import { server } from './server';\ntest('t', () => tool(server, 'mcp__x__platform__doc_read'));\n",
    A + "f-const.test.ts": "import { server } from './server';\nimport { DOC_READ } from './ids';\ntest('c', () => call(server, DOC_READ));\n",
    A + "f-harness.test.ts": "import { callIt } from './test-support/call-read';\ntest('h', () => callIt());\n",
    A + "f-write.test.ts": "import { server } from './server';\ntest('w', () => call(server, 'doc.write'));\n",
    A + "f-list.test.ts": "import { server } from './server';\ntest('l', () => call(server, 'doc.list'));\n",
    A + "f-ping.test.ts": "import { server } from './server';\ntest('p', () => call(server, 'doc.ping'));\n",
    A + "f-longer.test.ts": "import { server } from './server';\ntest('x', () => call(server, 'doc.read_all'));\n",
}


def feed_cases(root):
    T = lambda *names: [A + "f-%s.test.ts" % n for n in names]
    every = T("read", "url", "tool", "const", "harness", "write", "list", "ping", "longer")
    own = [A + "registry.test.ts", A + "actions.invariants.test.ts"]

    def feed(changed, registry=None):
        # The fixture is committed first, so only `changed` is in the diff.
        git(root, "checkout", "-q", "-B", "feed-base", "base")
        write(root, dict(FEED, **({A + "registry.ts": registry} if registry else {})))
        git(root, "add", "-A")
        git(root, "commit", "-qm", "feed fixture")
        return select(root, [A + changed], config=os.path.join(root, "hub-config.yml"), closure=True)

    def status(rec):
        return next((h for h in rec["impact"].get("entryHubs", []) if h["file"] == A + "registry.ts"), {})

    rec = feed("deep.ts")
    expect("entry feed: a handler two imports below the hub selects every test calling its action, and no other",
           rec, "targets", must=own + T("read", "url", "tool", "const", "harness"),
           must_not=T("write", "list", "ping", "longer"))
    check("entry feed: the record names the fed action", status(rec).get("names") == ["doc.read"], rec)
    rec = feed("write-handler.ts")
    expect("entry feed: a use inside a local helper reaches the entry that calls the helper", rec, "targets",
           must=own + T("write"), must_not=T("read", "list", "ping"))
    rec = feed("list-core.ts")
    expect("entry feed: an entry listed by a bare identifier is named by its definition's id", rec, "targets",
           must=own + T("list"), must_not=T("read", "write", "ping"))

    R = FEED_REGISTRY
    imp = "import { runRead } from './read-handler';"
    for why, changed, reg in (
            ("used outside every entry", "audit.ts", None),
            ("namespace import", "deep.ts", R.replace(imp, "import * as r from './read-handler';").replace("runRead(ctx)", "r.runRead(ctx)")),
            ("side effect", "deep.ts", R.replace(imp, imp + "\nimport './read-handler';")),
            ("no static import", "deep.ts", R.replace(imp, "").replace("runRead(ctx)", "(await import('./read-handler')).runRead(ctx)")),
            ("no static import", "deep.ts", R.replace(imp, "export { runRead } from './read-handler';").replace("runRead(ctx)", "ctx")),
            ("feeds no entry", "deep.ts", R.replace("runRead(ctx)", "ctx")),
            ("shows no id", "deep.ts", R.replace("{ id: 'doc.read',", "{ id: makeId('read'),")),
            ("shows no id", "deep.ts", R.replace("{ id: 'doc.read',", "{ id: 'doc.' + verb,")),
            ("shows no id", "deep.ts", R.replace("  listAction,\n", "  ...makeAll(runRead),\n")),
            ("used outside every entry", "deep.ts", R + "\nfor (const x of [runRead]) {\n  start(x);\n}\n"),
            ("used outside every entry", "deep.ts", R + "\nexport { runRead };\n"),
            ("line break inside a string", "deep.ts", R + "\nconst broken = 'x;\n")):
        rec = feed(changed, reg)
        expect("entry feed: %s walks through the hub (%s)" % (why, changed), rec, "targets", must=every)
        check("entry feed: the record says why (%s)" % why,
              status(rec).get("status") == "wide" and why in status(rec).get("reason", ""), dict(rec, reason=str(status(rec))))


# Another file's entry list taken in by the hub (selector 1.8.0): `STAGES` is
# written `gate([...])`, reshaped by `toAction`, and registered by a loop.
LISTED_REGISTRY = """import { STAGES, StageError } from './stages';
import { audit } from './audit';

interface Action { id: string }

const LIST: readonly Action[] = [
  { id: 'doc.ping', handler: async () => 'pong' },
];

function toAction(decl: Stage): Action {
  const { handler, ...rest } = decl;
  return {
    ...rest,
    ...(decl.reach !== undefined ? { reach: decl.reach } : {}),
    handler: async (ctx) => {
      try {
        return await handler({ ...ctx, caller: { id: ctx.org } });
      } catch (err) {
        if (err instanceof StageError) {
          return null;
        }
        throw err;
      }
    },
  };
}

const STAGE_ACTIONS: readonly Action[] = STAGES.map(toAction);

const REGISTRY = makeRegistry();
for (const area of [{ area: 'doc', actions: LIST }, { area: 'stage', actions: STAGE_ACTIONS }]) {
  REGISTRY.register(area);
}
const ALL = REGISTRY.list();

export const SCOPES = new Map(ALL.map((a) => [a.id, a.scope]));

export function offered(caller: string) {
  const out = [];
  for (const a of REGISTRY.list()) {
    out.push(a);
  }
  return out;
}

export function dispatch(id: string) {
  audit(id);
  return REGISTRY.get(id);
}
"""
LISTED_STAGES = """import { load } from './load';

export class StageError extends Error {}

function gate(decls: readonly Stage[]): readonly Stage[] {
  return decls.map((decl) => ({
    ...decl,
    handler: (ctx: Ctx) => decl.handler(ctx),
  }));
}

export const STAGES: readonly Stage[] = gate([
  { id: 'stage.start', scope: 'w', handler: async () => load() },
  {
    id: 'stage.stop',
    handler: async () => null,
  },
]);
"""
LISTED_HELP = "'Load a file with stage.start; then stop it.'"
LISTED = {
    A + "registry.ts": LISTED_REGISTRY,
    A + "stages.ts": LISTED_STAGES,
    A + "load.ts": "export const load = () => 1;\n",
    A + "audit.ts": "export const audit = (s: string) => s;\n",
    A + "server.ts": "import { dispatch } from './registry';\n// `stage.start` is one of them.\nexport const server = { dispatch };\nexport const HELP = " + LISTED_HELP + ";\n",
    A + "wiring.ts": "import { offered } from './registry';\nexport const wiring = { offered };\n",
    A + "scope-page.ts": "import { SCOPES } from './registry';\nexport const page = () => [...SCOPES];\n",
    A + "caller.ts": "import { server } from './server';\nexport const startIt = () => call(server, `/orgs/1/platform-actions/stage.start`);\n",
    A + "l-start.test.ts": "import { server } from './server';\ntest('s', () => call(server, 'stage.start'));\n",
    A + "l-stop.test.ts": "import { server } from './server';\ntest('t', () => call(server, 'stage.stop'));\n",
    A + "l-caller.test.ts": "import { startIt } from './caller';\ntest('c', () => startIt());\n",
    A + "l-scopes.test.ts": "import { SCOPES } from './registry';\ntest('m', () => SCOPES.size);\n",
    A + "l-page.test.ts": "import { page } from './scope-page';\ntest('p', () => page());\n",
    A + "l-offered.test.ts": "import { offered } from './registry';\ntest('o', () => offered('x').length);\n",
    A + "l-ping.test.ts": "import { server } from './server';\ntest('g', () => call(server, 'doc.ping'));\n",
    A + "l-wiring.test.ts": "import { wiring } from './wiring';\ntest('w', () => wiring);\n",
}


def listed_cases(root):
    T = lambda *names: [A + "l-%s.test.ts" % n for n in names]
    fed, others = T("start", "stop", "caller", "scopes", "page", "offered"), T("ping", "wiring")
    own = [A + "registry.test.ts", A + "actions.invariants.test.ts"]
    reg, stg, srv = A + "registry.ts", A + "stages.ts", A + "server.ts"

    def listed(changed, path=None, old=None, new=None):
        mods = dict(LISTED)
        if path:
            assert old in mods[path], "the fixture has no %r" % old
            mods[path] = mods[path].replace(old, new)
        git(root, "checkout", "-q", "-B", "listed-base", "base")
        write(root, mods)
        git(root, "add", "-A")
        git(root, "commit", "-qm", "listed fixture")
        rec = select(root, [A + changed], config=os.path.join(root, "hub-config.yml"), closure=True)
        return rec, next((h for h in rec["impact"].get("entryHubs", []) if h["file"] == reg), {})

    rec, hub = listed("load.ts")
    expect("imported list: a change behind it selects the tests of its entries and of the whole list, and no other",
           rec, "targets", must=own + fed, must_not=others)
    check("imported list: the record names every entry of the list", hub.get("names") == ["stage.start", "stage.stop"], rec)
    for why, path, old, new in (
            ("a function that takes the id by name", reg, "    ...rest,\n", "    id: decl.id,\n"),
            ("an arrow in place", reg, "STAGES.map(toAction)", "STAGES.map((s) => ({ id: s.id, handler: s.handler }))")):
        rec, _ = listed("load.ts", path, old, new)
        expect("imported list: %s narrows too" % why, rec, "targets", must=own + fed, must_not=others)

    # A sentence about an entry is no call; the id as a value is.
    for text in ("'stage.start'", "'run doc now --id stage.start'", "'{ \"id\" : \"stage.start\" }'",
                 "`the action ${kind}stage.start for me`", "'one two\\n stage.start'"):
        rec, _ = listed("load.ts", srv, LISTED_HELP, text)
        expect("imported list: a file holding %s counts as a caller" % text, rec, "targets", must=own + fed + T("ping"))

    # Whatever is not proven to hand every id on is walked through.
    outside, body = "used outside every entry", "    ...decl,\n"
    ret = "  return {\n    ...rest,\n"
    for why, changed, path, old, new in (
            ("is itself changed", "stages.ts", None, None, None),
            (outside, "audit.ts", None, None, None),
            (outside, "load.ts", stg, "id: 'stage.stop'", "id: makeId('stop')"),
            (outside, "load.ts", stg, "  {\n    id: 'stage.stop'", "  ...more,\n  {\n    id: 'stage.stop'"),
            (outside, "load.ts", stg, "]);\n", "].filter(on));\n"),
            (outside, "load.ts", stg, "]);\n", "], 'x.');\n"),
            (outside, "load.ts", stg, "]);\n", "]).filter(on);\n"),
            (outside, "load.ts", stg, body, body + "    id: 'x.' + decl.id,\n"),
            (outside, "load.ts", stg, body, body + "    ...rename(decl),\n"),
            (outside, "load.ts", stg, body, body + "    [key]: 1,\n"),
            (outside, "load.ts", stg, body, body + "    get id() { return 'x'; },\n"),
            (outside, "load.ts", stg, "return decls.map(", "return decls.filter(on).map("),
            (outside, "load.ts", stg, "function gate(", "import { gate } from './gate';\nfunction other("),
            (outside, "load.ts", reg, ret, ret + "    id: `x.${decl.id}`,\n"),
            (outside, "load.ts", reg, ret, ret + "    ...(decl.old ? { id: decl.old } : {}),\n"),
            (outside, "load.ts", reg, "{ handler, ...rest }", "{ handler, id, ...rest }"),
            (outside, "load.ts", reg, ret, "  if (decl.off) {\n    return OFF;\n  }\n" + ret),
            (outside, "load.ts", reg, ret, "  decl.id = next();\n" + ret),
            (outside, "load.ts", reg, ret, "  decl = other(decl);\n" + ret),
            (outside, "load.ts", reg, "STAGES.map(toAction)", "STAGES.map(toAction).filter(on)"),
            (outside, "load.ts", reg, "STAGES.map(toAction)", "STAGES.map(shared)"),
            (outside, "load.ts", reg, "const STAGE_ACTIONS", "export const STAGE_ACTIONS"),
            (outside, "load.ts", reg, "const REGISTRY =", "if (STAGES.length > 3) {\n  start();\n}\nconst REGISTRY ="),
            (outside, "load.ts", reg, "const REGISTRY =", "export const first = () => STAGES[0];\nconst REGISTRY =")):
        rec, hub = listed(changed, path, old, new)
        what = "%s: %s" % (changed, (new or "").strip().replace("\n", " "))
        expect("imported list: walks through the hub (%s)" % what, rec, "targets", must=own + fed + others)
        check("imported list: the record says why (%s)" % what,
              hub.get("status") == "wide" and why in hub.get("reason", ""), dict(rec, reason=str(hub)))


# Where the whole list is served (selector 1.9.0): the hub hands it to another
# package file's registration, through an index, inside an options object.
SERVED = dict(LISTED, **{
    A + "registry.ts": LISTED_REGISTRY.replace(
        "import { audit } from './audit';\n", "import { audit } from './audit';\nimport { registerRoutes } from './routes';\n")
    + "\nexport function register(app: App) {\n  registerRoutes<Action>(app, {\n    actions: ALL,\n"
      "    allowed: (id) => ALL.some((a) => a.id === id),\n  });\n}\n",
    A + "routes/index.ts": "export { type Hooks, registerCore as registerRoutes } from './core';\n",
    A + "routes/core.ts": "export interface Hooks { actions: readonly unknown[] }\n"
                          "export function registerCore<T>(app: App, hooks: Hooks): void {\n"
                          "  const known = new Map(hooks.actions.map((a) => [a.id, a]));\n"
                          "  app.get<{ Params: P }>('/orgs/:orgId/actions', async () => hooks.actions);\n"
                          "  app.post('/orgs/:orgId/actions/:actionId', async (req) => known.get(req.params.actionId));\n"
                          "}\n",
    A + "test-support/fetch-all.ts": "import { server } from '../server';\n"
                                     "export const fetchAll = (org: string) => server.inject({ method: 'GET', url: `/orgs/${org}/actions` });\n",
    A + "client.ts": "import { server } from './server';\nexport const client = () => server.fetch('/orgs/1/actions');\n",
    A + "l-fetch.test.ts": "import { server } from './server';\ntest('f', () => server.inject({ method: 'GET', url: `/orgs/${ORG}/actions` }));\n",
    A + "l-query.test.ts": "import { server } from './server';\ntest('q', () => fetch(`${base}/orgs/1/actions?limit=5`));\n",
    A + "l-helper.test.ts": "import { fetchAll } from './test-support/fetch-all';\ntest('h', () => fetchAll('1'));\n",
    A + "l-one.test.ts": "import { server } from './server';\ntest('n', () => server.post('/orgs/1/actions/doc.ping'));\n",
    A + "call-one.ts": "import { server } from './server';\nexport const callOne = (id: string) => server.post(`/orgs/1/actions/${id}`);\n",
    A + "l-any.test.ts": "import { callOne } from './call-one';\ntest('y', () => callOne('doc.ping'));\n",
    A + "l-near.test.ts": "import { server } from './server';\ntest('e', () => server.get('/orgs/1/transactions'));\n",
    A + "table.ts": "import { server } from './server';\n// GET /orgs/1/actions lists them.\n"
                    "export const table = { 'actions': 'read', server };\n",
    A + "l-table.test.ts": "import { table } from './table';\ntest('b', () => table);\n",
    A + "l-client.test.ts": "import { client } from './client';\ntest('k', () => client());\n",
})


def served_cases(root):
    T = lambda *names: [A + "l-%s.test.ts" % n for n in names]
    fetch, others = T("fetch", "query", "helper", "client"), T("one", "any", "near", "table", "ping", "wiring")
    own = [A + "registry.test.ts", A + "actions.invariants.test.ts"]
    reg, core = A + "registry.ts", A + "routes/core.ts"

    def served(changed, path=None, old=None, new=None):
        mods = dict(SERVED)
        if path:
            assert old in mods[path], "the fixture has no %r" % old
            mods[path] = mods[path].replace(old, new)
        git(root, "checkout", "-q", "-B", "served-base", "base")
        write(root, mods)
        git(root, "add", "-A")
        git(root, "commit", "-qm", "served fixture")
        args = dict(config=os.path.join(root, "hub-config.yml"), closure=True)
        rec = select(root, [A + changed], **args)
        return rec, next((h for h in rec["impact"].get("entryHubs", []) if h["file"] == reg), {})

    rec, _ = served("load.ts")
    expect("whole list: a change behind an imported list selects the tests that fetch the list, not one calling "
           "an unrelated action", rec, "targets", must=own + fetch + T("start", "stop", "scopes"), must_not=others)

    # An entry of the hub's own list is one action: its tests and the fetches.
    ping = "handler: async () => 'pong'"
    imp = "import { audit } from './audit';\n"
    one = SERVED[reg].replace(ping, "handler: async () => pong()").replace(imp, imp + "import { pong } from './pong';\n")
    SERVED[A + "pong.ts"] = "export const pong = () => 'pong';\n"
    rec, _ = served("pong.ts", reg, SERVED[reg], one)
    expect("whole list: a change behind one entry selects the tests that fetch or name the list", rec, "targets",
           must=own + fetch + T("ping", "one", "any", "scopes", "offered"), must_not=T("start", "stop", "near", "wiring"))

    get = "app.get<{ Params: P }>('/orgs/:orgId/actions', async () => hooks.actions);"
    for why, new in (
            ("a constant of the same file", "app.get(PATH, async () => hooks.actions);\n}\nconst PATH = '/orgs/:orgId/actions';\nfunction rest() {"),
            ("an options object", "app.route({ method: 'GET', url: '/orgs/:orgId/actions', handler: () => hooks.actions });"),
            ("a further local function", "mount(app, hooks);\n}\nfunction mount(app, hooks) {\n  " + get)):
        rec, _ = served("load.ts", core, get, new)
        expect("whole list: an address written as %s is read" % why, rec, "targets",
               must=own + fetch, must_not=T("ping", "wiring", "near"))
    rec, _ = served("load.ts", reg, "  registerRoutes<Action>(app, {\n    actions: ALL,\n",
                    "  app.get('/orgs/:orgId/actions', async () => ALL);\n  registerRoutes<Action>(app, {\n")
    expect("whole list: a registration in the hub itself is read", rec, "targets", must=own + fetch, must_not=T("ping", "wiring"))

    for why, path, old, new in (
            ("shows no path", core, "'/orgs/:orgId/actions', async () =>", "`${PREFIX}/actions`, async () =>"),
            ("shows no path", core, "'/orgs/:orgId/actions', async () =>", "pathOf('actions'), async () =>"),
            ("shows no path", core, get, "app.route({ method, url: PREFIX + '/actions', handler: () => hooks.actions });"),
            ("takes no literal options", core, get, "app.route(optionsOf(hooks));"),
            ("no fixed segment", core, "'/orgs/:orgId/actions', async () =>", "'/:any', async () =>"),
            ("no GET registration is found", core, get, "app.expose(hooks.actions);"),
            ("is not found", reg, "from './routes'", "from 'some-router'"),
            ("line break inside a string", core, get, get + "\n  const broken = 'x;\n")):
        rec, hub = served("load.ts", path, old, new)
        what = "%s: %s" % (why, new[:44].replace("\n", " "))
        expect("whole list: an unreadable address walks through the hub (%s)" % what, rec, "targets",
               must=own + fetch + T("one", "any", "near", "table", "ping", "start"))
        check("whole list: the record and the reason say why (%s)" % what,
              hub.get("status") == "wide" and why in hub.get("reason", "") and why in rec["reason"], rec)
    p = subprocess.run([sys.executable, SELECTOR, "--root", root, "--changed-files", "-", "--lane-decision", LANE,
                        "--closure", "--config", os.path.join(root, "hub-config.yml")],
                       input=A + "load.ts\n", capture_output=True, text=True, check=False)
    check("whole list: a walked-through hub is a warning on stderr, and stdout stays the record",
          p.stderr.startswith("::warning title=test selection::entry hub " + reg) and p.stderr.count("\n") == 1
          and why in p.stderr and json.loads(p.stdout)["verdict"] == "targets", {"stderr": p.stderr})


def hub_cases(root):
    git(root, "tag", "base")
    named = [A + "read-object.test.ts", A + "ddm.test.ts", A + "actions.invariants.test.ts", A + "registry.test.ts"]
    bystanders = [A + "users.test.ts", A + "orders.test.ts", A + "billing.test.ts", A + "other.test.ts"]
    moved = dict(HUB_READ_ACTIONS, **{A + "registry.ts": HUB_MOVED,
                                      U + "i18n/en/hosted-apps.json": HUB_BUNDLE.replace(
                                          "list business processes.", "list business processes and read programs.")})

    # (a) the #46340 replay: two entries move to a new module, their imports go.
    wide = scenario(root, moved, config="plain-config.yml")
    rec = scenario(root, moved, config="hub-config.yml")
    expect("entryHubs (a): a #46298-shaped move selects the named, invariant and own tests only", rec, "targets",
           must=named + ["packages/est/src/read-actions.test.ts", U + "Approvals.test.tsx", U + "i18n/keys.test.ts"],
           must_not=bystanders + [U + "Widget.test.tsx", U + "AppList.test.tsx"])
    hubs = {h["file"]: h for h in rec["impact"].get("entryHubs", [])}
    check("entryHubs (a): the record names the changed entries",
          hubs.get(A + "registry.ts", {}).get("status") == "entries"
          and "estate.read_object" in hubs[A + "registry.ts"]["names"]
          and "estate.other" not in hubs[A + "registry.ts"]["names"], rec)
    check("entryHubs (a): without the key the same diff walks wide (%d -> %d tests)"
          % (len(selected(wide)), len(selected(rec))),
          all(b in selected(wide) for b in bystanders) and len(selected(rec)) < len(selected(wide)), wide)
    print("entryHubs replay: %d tests selected without entryHubs, %d with" % (len(selected(wide)), len(selected(rec))))
    rec = scenario(root, moved, config="hub-config.yml", closure=True)
    expect("entryHubs (a): the closure walk narrows the same way", rec, "targets",
           must=named, must_not=bystanders + [U + "Widget.test.tsx"])

    # (b) an import now points elsewhere: unchanged entries change behaviour.
    rewired = HUB_REGISTRY.replace("import { other } from './other-helper';", "import { keep as other } from './other-helper';")
    rec = scenario(root, {A + "registry.ts": rewired}, config="hub-config.yml")
    expect("entryHubs (b): a rewired import keeps the import walk", rec, "targets",
           must=bystanders + named)
    check("entryHubs (b): the reason is recorded", "import walk (other now comes from ./other-helper)" in rec["reason"], rec)
    rec = scenario(root, {A + "registry.ts": HUB_REGISTRY.replace("import { other } from './other-helper';\n", "")
                          .replace("other(keep)", "keep")}, config="hub-config.yml")
    expect("entryHubs (b): dropping a module the hub loaded keeps the import walk", rec, "targets", must=bystanders)

    # (c) a JSON value change selects the tests naming that key.
    rec = scenario(root, {U + "i18n/en/hosted-apps.json": HUB_BUNDLE.replace("No apps yet", "Nothing here yet")},
                   config="hub-config.yml")
    expect("entryHubs (c): a message change selects its key's tests", rec, "targets",
           must=[U + "AppList.test.tsx", U + "i18n/keys.test.ts"],
           must_not=[U + "Widget.test.tsx", U + "Approvals.test.tsx"])

    # (d) a bundle that does not parse widens.
    rec = scenario(root, {U + "i18n/en/hosted-apps.json": HUB_BUNDLE.replace('"list": {', '"list": {,')},
                   config="hub-config.yml")
    expect("entryHubs (d): invalid JSON keeps the import walk", rec, "targets",
           must=[U + "Widget.test.tsx", U + "Approvals.test.tsx", U + "AppList.test.tsx"])
    check("entryHubs (d): the reason says it is not JSON", "not JSON" in rec["reason"], rec)

    # An edit inside one entry is that entry's; an edit outside every entry widens.
    rec = scenario(root, {A + "registry.ts": HUB_REGISTRY.replace("Refuses when", "Declines when")},
                   config="hub-config.yml")
    expect("entryHubs: an edit inside one entry's body selects that entry's tests", rec, "targets",
           must=[A + "read-object.test.ts", A + "actions.invariants.test.ts"],
           must_not=[A + "users.test.ts", A + "ddm.test.ts", A + "other.test.ts"])
    rec = scenario(root, {A + "registry.ts": HUB_REGISTRY.replace("return s.trim();", "return s;")},
                   config="hub-config.yml")
    expect("entryHubs: a helper body edit (in no entry) keeps the import walk", rec, "targets", must=bystanders)
    rec = scenario(root, {A + "registry.ts": HUB_REGISTRY.replace("id: 'estate.other'", "id: 'estate.other_v2'")},
                   config="hub-config.yml")
    expect("entryHubs: renaming one entry's id selects the tests of both names", rec, "targets",
           must=[A + "other.test.ts", A + "actions.invariants.test.ts"],
           must_not=[A + "users.test.ts", A + "read-object.test.ts"])
    rec = scenario(root, {A + "registry.ts": HUB_REGISTRY.replace(
        "export const PLATFORM_ACTIONS = [", "export const PLATFORM_ACTIONS: unknown[] = [")}, config="hub-config.yml")
    expect("entryHubs: an export line edit keeps the import walk", rec, "targets", must=bystanders)
    rec = scenario(root, {A + "registry.ts": HUB_REGISTRY.replace("];\n", "  ...EXTRA,\n];\n")},
                   config="hub-config.yml")
    expect("entryHubs: an added ...spread keeps the import walk", rec, "targets", must=bystanders)
    rec = scenario(root, {A + "registry.ts": HUB_REGISTRY.replace("{\n  keep,", "{\n  keep,\n  spare,")
                          .replace("other(keep)", "other(spare)")}, config="hub-config.yml")
    expect("entryHubs: a new binding of a loaded module, used only on a changed entry line, narrows",
           rec, "targets", must=[A + "other.test.ts"], must_not=[A + "users.test.ts", A + "read-object.test.ts"])
    rec = scenario(root, {A + "registry.ts": HUB_REGISTRY.replace("{\n  keep,", "{\n  keep,\n  spare,")
                          .replace("return s.trim();", "return spare + s;")}, config="hub-config.yml")
    expect("entryHubs: a new binding used outside every entry keeps the import walk", rec, "targets", must=bystanders)
    rec = select(root, [A + "registry.ts"], config=os.path.join(root, "hub-config.yml"))
    expect("entryHubs: without --base the entries cannot be read, the walk stays", rec, "targets",
           must=[A + "users.test.ts"])

    # (e) #1933: a hub reached from a changed file it imports stops the walk;
    # its invariant and own tests run in place of every test behind it.
    dep = {A + "helpers.ts": "export const keep = 1;\nexport const readObject = (p: unknown) => p;\n"
                             "export const listDdm = () => [1];\nexport const spare = 2;\n"}
    behind = bystanders + [A + "read-object.test.ts", A + "ddm.test.ts", A + "routes-a.test.ts"]
    wide = scenario(root, dep, config="plain-config.yml", closure=True)
    expect("entryHubs (e): without the key a hub's dependency walks to every test behind it", wide, "targets",
           must=behind)
    rec = scenario(root, dep, config="hub-config.yml", closure=True)
    fed = [A + "read-object.test.ts", A + "ddm.test.ts", A + "other.test.ts"]
    unfed = [A + "users.test.ts", A + "orders.test.ts", A + "billing.test.ts", A + "routes-a.test.ts"]
    expect("entryHubs (e): a changed dependency stops at the hub and selects the tests of the entries it feeds",
           rec, "targets", must=fed + [A + "registry.test.ts", A + "actions.invariants.test.ts"], must_not=unfed)
    hubs = {h["file"]: h for h in rec["impact"].get("entryHubs", [])}
    check("entryHubs (e): the record says the walk stopped",
          hubs.get(A + "registry.ts", {}).get("status") == "stopped"
          and hubs[A + "registry.ts"]["names"] == ["estate.list_ddm_classifications", "estate.other", "estate.read_object"]
          and hubs[A + "registry.ts"]["tests"] == 5, rec)
    print("entryHubs stop replay: %d tests selected without the stop, %d with" % (len(selected(wide)), len(selected(rec))))
    rec = scenario(root, dep, config="hub-config.yml")
    expect("entryHubs (e): the depth walk stops at the hub too", rec, "targets",
           must=[A + "actions.invariants.test.ts", A + "registry.test.ts"], must_not=behind)
    # (f) the hub changed with its dependency: its entries still narrow it, and
    # the dependency's walk still stops there.
    rec = scenario(root, dict(dep, **{A + "registry.ts": HUB_REGISTRY.replace("Refuses when", "Declines when")}),
                   config="hub-config.yml", closure=True)
    expect("entryHubs (f): a changed hub and its dependency: entry tests, no walk past the hub", rec, "targets",
           must=fed + [A + "actions.invariants.test.ts"], must_not=unfed)
    # (g) a chain with no hub on it is walked as before.
    rec = scenario(root, {A + "server.ts": "import { PLATFORM_ACTIONS } from './registry';\n"
                                           "export const server = [...PLATFORM_ACTIONS];\n"},
                   config="hub-config.yml", closure=True)
    expect("entryHubs (g): a change on no hub's dependency chain walks unchanged", rec, "targets",
           must=bystanders + [A + "routes-a.test.ts", A + "routes-b.test.ts"])
    # (h) kind harness: a route server stops the walk from what it boots, and
    # its own change is the import walk.
    rec = scenario(root, {A + "server.ts": "import { PLATFORM_ACTIONS } from './registry';\n"
                                           "export const server = [...PLATFORM_ACTIONS];\n"},
                   config="harness-config.yml", closure=True)
    expect("entryHubs (h): a harness stops the walk and runs its own tests", rec, "targets",
           must=bystanders + [A + "test-support/route-server.test.ts"],
           must_not=[A + "routes-a.test.ts", A + "routes-b.test.ts"])
    rec = scenario(root, {A + "test-support/route-server.ts": "import { server } from '../server';\n"
                                                              "export const boot = () => [server];\n"},
                   config="harness-config.yml", closure=True)
    expect("entryHubs (h): a changed harness walks its importers", rec, "targets",
           must=[A + "routes-a.test.ts", A + "routes-b.test.ts", A + "test-support/route-server.test.ts"])
    check("entryHubs (h): the reason says a harness has no entries",
          "a harness has no entries to read" in rec["reason"], rec)
    # (i) fail safe: a hub with no invariant or own test is walked through.
    rec = scenario(root, dep, config="bare-hub-config.yml", closure=True)
    expect("entryHubs (i): a hub with no test to run in its place is walked through", rec, "targets",
           must=behind)
    hubs = {h["file"]: h for h in rec["impact"].get("entryHubs", [])}
    check("entryHubs (i): the record says it was walked through",
          hubs.get(A + "server.ts", {}).get("status") == "wide", rec)

    feed_cases(root)
    listed_cases(root)
    served_cases(root)
    doc_cases(root)

    for bad in ("entryHubs:\n  - glob: x.ts\n    kind: yaml-keys\n",
                "entryHubs:\n  - kind: ts-entries\n",
                "entryHubs:\n  - glob: x.ts\n    kind: ts-entries\n    tests: [a]\n"):
        write(root, {"bad-hub.yml": "version: 1\n" + bad})
        rec = select(root, [A + "registry.ts"], config=os.path.join(root, "bad-hub.yml"))
        check("entryHubs: a malformed entry is `full` (%s)" % bad.strip().splitlines()[-1].strip(),
              rec["verdict"] == "full", rec)


# Documents (selector 1.10.0): L/<name>.ts carries one mention, L/<name>.test.ts imports it.
L = "packages/lib/src/"
READ = "import { readFileSync } from 'node:fs';\nimport { join } from 'node:path';\n"
DOC_READS = {   # each must keep docs/guide/setup.md
    "path": READ + "export const t = readFileSync('docs/guide/setup.md', 'utf8');\n",
    "up": READ + "export const t = readFileSync(join(__dirname, '../../../docs/guide/setup.md'));\n",
    "joined": READ + "export const t = readFileSync(join(root, 'docs', 'guide', 'setup.md'));\n",
    "url": READ + "export const t = readFileSync(new URL('../../../docs/guide/setup.md', import.meta.url));\n",
    "tail": READ + "export const t = (base: string) => readFileSync(`${base}/guide/setup.md`);\n",
    "bare": READ + "export const t = readFileSync(join(root, 'guide', which, 'setup.md'));\n",
    "raw": "import text from '../../../docs/guide/setup.md?raw';\nexport const t = text;\n",
    "command": "import { execSync } from 'node:child_process';\nexport const t = execSync('cat docs/guide/setup.md | head -n 5 of it');\n",
    "data": "export const t = { source: 'docs/guide/setup.md' };\n",
    "lister": "import { readdirSync } from 'node:fs';\nexport const t = readdirSync(join(process.cwd(), 'docs')).filter((f) => f.endsWith('.md'));\n",
    "made": READ + "// setup.md and its siblings\nexport const t = (n: string) => readFileSync(`${root}/${n}.md`);\n",
    "short": "export const t = 'see docs/guide/setup.md';\n",
}
DOC_MENTIONS = {   # none of these can read it
    "comment": "// The steps are in docs/guide/setup.md.\nexport const t = 1;\n",
    "block": "/** See docs/guide/setup.md for the steps. */\nexport const t = 1;\n",
    "link": "export const t = 'https://host.invalid/x/blob/main/docs/guide/setup.md';\n",
    "message": "export const t = () => { throw new Error('the key is missing: follow the steps in docs/guide/setup.md and try again'); };\n",
    "other": READ + "export const t = readFileSync('docs/other/setup.md', 'utf8');\n",
    "alone": "export const t = ['setup.md', 'index.md'];\n",
}


def doc_cases(root):
    doc = "docs/guide/setup.md"
    test = lambda n: L + "d-%s.test.ts" % n

    def docs(mods, changed=(doc,), **kw):
        # A document alone is lane none: it is asked about only beside code.
        files = {"docs/guide/setup.md": "# setup\n", "docs/other/setup.md": "# other\n",
                 L + "d-code.ts": "export const t = 1;\n", test("code"): "import { t } from './d-code';\ntest('t', () => t);\n"}
        for n, body in mods.items():
            files[L + "d-%s.ts" % n] = body
            files[test(n)] = "import { t } from './d-%s';\ntest('t', () => t);\n" % n
        git(root, "checkout", "-q", "-B", "docs-base", "base")
        write(root, files)
        git(root, "add", "-A")
        git(root, "commit", "-qm", "docs fixture")
        return select(root, list(changed) + [L + "d-code.ts"], closure=True, **kw)

    rec = docs(dict(DOC_READS, **DOC_MENTIONS))
    for n in DOC_READS:
        expect("document: a read stays selected (%s)" % n, rec, "targets", must=[test(n)])
    for n in DOC_MENTIONS:
        expect("document: a mention that reads nothing is dropped (%s)" % n, rec, "targets", must_not=[test(n)])

    rec = docs(DOC_MENTIONS)
    check("document: named only in mentions, it selects no test of theirs and widens no package",
          selected(rec) == {test("code")} and "0 can read it" in rec["reason"], rec)

    # A bare name stays when a file joined to it by an import supplies the folder.
    rec = docs({"alone": DOC_MENTIONS["alone"],
                "opener": READ + "import { t as names } from './d-alone';\n"
                          "export const t = names.map((n) => readFileSync(join(root, 'guide', n)));\n"})
    expect("document: a bare name stays when its importer opens it in the folder", rec, "targets",
           must=[test("alone"), test("opener")])
    rec = docs({"alone": DOC_MENTIONS["alone"],
                "opener": READ + "import { t as names } from './d-alone';\n"
                          "export const t = names.map((n) => readFileSync(join(root, 'elsewhere', n)));\n"})
    expect("document: a bare name is dropped when nothing joined to it names the folder", rec, "targets",
           must_not=[test("alone"), test("opener")])

    # A file the reader cannot lex counts as written; other file types are untouched.
    rec = docs({"broken": "// docs/guide/setup.md\nexport const t = `never closed;\n"})
    expect("document: a file that cannot be read as code stays", rec, "targets", must=[test("broken")])
    write(root, {"docs/guide/shape.json": "{}\n"})
    rec = docs({"json": "// docs/guide/shape.json\nexport const t = 1;\n"}, changed=("docs/guide/shape.json",))
    expect("document: the rule is for .md only", rec, "targets", must=[test("json")])


def main():
    tmp = tempfile.mkdtemp(prefix="select-tests-")
    try:
        for name, files, fn in (("ts", TS, ts_cases), ("py", PY, py_cases), ("go", GO, go_cases),
                                ("impact", IMPACT, impact_cases),
                                ("hub", HUB, hub_cases)):
            root = os.path.join(tmp, name)
            os.makedirs(root)
            write(root, files)
            git_init(root)
            fn(root)
        config_parser_cases()
        impact_unit_cases()
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print("select-tests self-test: %d passed, %d failed" % (PASS, FAIL))
    if PASS == 0:
        print("FAIL: no assertion ran — a vacuous pass is not a pass")
        return 1
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
