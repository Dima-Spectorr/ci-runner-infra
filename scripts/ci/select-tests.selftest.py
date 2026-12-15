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
    check("TS: a file nothing names widens to its whole package, never to nothing",
          rec["verdict"] == "targets" and
          {"tool": "vitest", "package": "apps/api", "files": []} in rec["targets"], rec)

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


def main():
    tmp = tempfile.mkdtemp(prefix="select-tests-")
    try:
        for name, files, fn in (("ts", TS, ts_cases), ("py", PY, py_cases), ("go", GO, go_cases)):
            root = os.path.join(tmp, name)
            os.makedirs(root)
            write(root, files)
            git_init(root)
            fn(root)
        config_parser_cases()
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print("select-tests self-test: %d passed, %d failed" % (PASS, FAIL))
    if PASS == 0:
        print("FAIL: no assertion ran — a vacuous pass is not a pass")
        return 1
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
