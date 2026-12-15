#!/usr/bin/env python3
# =============================================================================
# select-tests.py — which tests a pull request's change can actually reach
#
# USAGE
#   python3 select-tests.py [--root DIR] [--config FILE] [--base REF]
#                           [--changed-files FILE|-] [--depth N | --closure]
#                           [--lane-decision FILE] [--output FILE]
#
#   Prints ONE JSON document (and writes it to --output when given):
#
#     { "schema": 1, "selector": {"version": ..., "sha256": ...},
#       "verdict": "none" | "targets" | "full",
#       "reason": "...",
#       "changed_files": [...],
#       "targets": [{"tool": "vitest|jest|node-test|go|pytest|unknown",
#                    "package": "<dir, repo-relative, '.' for the root>",
#                    "files": ["<relative to package>", ...]}],
#       "tests": ["<repo-relative test file>", ...],
#       "always_run": ["<repo-relative test file>", ...],
#       "lint": [{"package": "...", "files": [...]}],
#       "unmapped": ["<changed file no adapter could place>", ...],
#       "skipped_reason": "..." | null,
#       "depth": N,            (null with --closure)
#       "closure": true|false }
#
#   An empty `files` list in a target means "every test in that package" —
#   the adapter could not narrow below the package, and says so in `reason`.
#
# WHY THIS FILE EXISTS
#
#   Fleet repositories select tests per PACKAGE (turbo `--affected`, a
#   hand-written `scope` job, `go list` over a whole module). Measured on
#   IntegrateIT on 2026-12-10 (500 merged PRs, 2,644 runner-hours): 83% of
#   pull requests touch one package holding 3,084 test files, so a one-file
#   change runs all of them. In 45 sampled red runs the failing test was a
#   test the PR changed (36), a direct importer of a changed file (6), a
#   repository-wide guard test (2) or a time-ceiling breach on a changed file
#   (1) — never a deep transitive importer. "Changed tests + importers to
#   depth 2 + declared always-run tests" caught 44-45 of the 45.
#
#   This is the FIRST tier only. The package-level run every repository has
#   today still runs afterwards (docs/ci-tiered-model.md) — this file decides
#   what runs FIRST, never what is allowed to be skipped.
#
# --closure (the full reverse import closure, for a consumer's own
# package-level tier on a pull request — docs/ci-tiered-model.md "Closure")
#
#   Walks importers with no depth bound. One edge kind changes meaning: a test
#   runner config (vitest/jest/... config) reaches EVERY test of its package,
#   because changing the config or a setup file it names changes how all of
#   them run. With a bound that fan-out is a few hops from anything; without
#   one it is reached from whatever production code a global setup happens to
#   import (measured on IntegrateIT 2026-12-15: a database-template warm-up
#   that imports one feature's schema code made every file of that feature
#   reach all 3,476 tests of its package). Global setup and setup files run in
#   EVERY run of the package, so any selected test of that package already
#   executes them. So under --closure the fan-out applies only when the config
#   itself, or a file it names directly, is in the change (distance <= 1);
#   deeper, the config is an ordinary node and its tests are reached only
#   through their own imports.
#
#   A second edge kind is dropped under --closure: a TYPE-ONLY import
#   (`import type ... from`, `export type ... from`). Every TypeScript emitter
#   erases those statements whatever the compiler options, so a test cannot
#   behave differently because a module it reaches only through them changed;
#   the type-check of the package is what judges them, and it runs whole.
#   Only the statement forms count: `import { type A } from` survives as a
#   side-effect import under verbatimModuleSyntax, so it stays an edge.
#   Measured on IntegrateIT 2026-12-15: type-only edges alone carried a
#   code-estate change from 1,250 to 1,464 of 3,545 admin-api tests.
#   Everything else - lane rule, hubs, alwaysRun, fail-safe `full` - is
#   identical to the bounded walk; the bounded walk keeps both edge kinds.
#
# THE INVARIANT THAT MATTERS
#
#   * Any adapter error, unreadable config or unexpected state is `full`,
#     never a smaller selection. A selector that crashes into "nothing to run"
#     is the silent-narrow failure this file's self-test exists to prevent.
#   * The lane rule (`lane-decision.sh`, beside this file) is evaluated first
#     and verbatim: a `full`-lane path (lockfile, CI definition, toolchain,
#     schema) is `full` here, a `none`-lane diff is `none` here.
#   * Repository facts live only in the consumer's `.github/ci-select.yml`.
#     Nothing in this file names a repository; adapters are per LANGUAGE.
#
# GENERIC: no customer, repository or cloud literal. Pinned by consumers to a
# commit SHA and checked by sha256, exactly like lane-decision.sh.
# =============================================================================

import hashlib
import json
import os
import re
import subprocess
import sys
from collections import deque

SELECTOR_VERSION = "1.2.0"
SCHEMA = 1
DEFAULT_DEPTH = 2
CONFIG_KEYS = {"version", "depth", "alwaysRun", "hubs", "testGlobs", "exclude", "goTags"}
GO_TAG_RE = re.compile(r"^[A-Za-z0-9_.]+$")

TS_EXTS = (".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs")
JS_TO_TS = {".js": (".ts", ".tsx"), ".jsx": (".tsx",), ".mjs": (".mts",), ".cjs": (".cts",)}
PY_EXTS = (".py",)
GO_EXTS = (".go",)
LINT_EXTS = TS_EXTS + PY_EXTS + GO_EXTS

DEFAULT_TEST_GLOBS = [
    "**/*.test.{ts,tsx,mts,cts,js,jsx,mjs,cjs}",
    "**/*.spec.{ts,tsx,mts,cts,js,jsx,mjs,cjs}",
    "**/__tests__/**/*.{ts,tsx,mts,cts,js,jsx,mjs,cjs}",
    "**/test_*.py",
    "**/*_test.py",
    "**/*_test.go",
]
DEFAULT_EXCLUDE = ["**/node_modules/**", "**/dist/**", "**/build/**",
                   "**/coverage/**", "**/.turbo/**", "**/vendor/**",
                   "**/.venv/**", "**/__pycache__/**"]

# Test-runner configs whose string literals name setup files, and whose own
# change re-runs every test in the package that owns them.
RUNNER_CONFIG_RE = re.compile(
    r"(^|/)(vitest|vite|jest)\.(config|workspace|setup)[^/]*\.(ts|js|mts|cts|mjs|cjs)$")


class SelectError(Exception):
    """Anything that makes the selection untrustworthy. Always maps to full."""


# ---------------------------------------------------------------------------
# Globs: `*` stays inside one path segment, `**` crosses segments (and may
# match zero of them), `?` is one character, `{a,b}` alternates. Matched
# against the repository-relative path with `/` separators.
# ---------------------------------------------------------------------------
_glob_cache = {}


def glob_re(pattern):
    if pattern in _glob_cache:
        return _glob_cache[pattern]
    i, out, n = 0, [], len(pattern)
    while i < n:
        c = pattern[i]
        if pattern.startswith("**/", i):
            out.append("(?:.*/)?")
            i += 3
        elif pattern.startswith("**", i):
            out.append(".*")
            i += 2
        elif c == "*":
            out.append("[^/]*")
            i += 1
        elif c == "?":
            out.append("[^/]")
            i += 1
        elif c == "{":
            j = pattern.find("}", i)
            if j < 0:
                raise SelectError("unbalanced '{' in glob %r" % pattern)
            alts = pattern[i + 1:j].split(",")
            out.append("(?:" + "|".join(re.escape(a) for a in alts) + ")")
            i = j + 1
        else:
            out.append(re.escape(c))
            i += 1
    rx = re.compile("^" + "".join(out) + "$")
    _glob_cache[pattern] = rx
    return rx


def matches_any(path, patterns):
    return any(glob_re(p).match(path) for p in patterns)


# ---------------------------------------------------------------------------
# Config: `.github/ci-select.yml`. PyYAML when importable; otherwise a strict
# subset parser (mappings of scalars and lists of scalars, block or flow) —
# the schema needs nothing more, and a construct the subset cannot read is an
# error, which is `full`, never a silently empty list.
# ---------------------------------------------------------------------------
def _scalar(v):
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
        return v[1:-1]
    if re.fullmatch(r"-?\d+", v):
        return int(v)
    if v in ("true", "false"):
        return v == "true"
    if v in ("null", "~", ""):
        return None
    return v


def _strip_comment(line):
    out, q = [], None
    for idx, ch in enumerate(line):
        if q:
            if ch == q:
                q = None
        elif ch in "'\"":
            q = ch
        elif ch == "#" and (idx == 0 or line[idx - 1] in " \t"):
            break
        out.append(ch)
    return "".join(out).rstrip()


def parse_yaml_subset(text):
    data, key = {}, None
    for raw in text.splitlines():
        line = _strip_comment(raw)
        if not line.strip() or line.strip() == "---":
            continue
        if not line.startswith((" ", "\t", "-")):
            m = re.fullmatch(r"([A-Za-z_][\w-]*)\s*:\s*(.*)", line)
            if not m:
                raise SelectError("ci-select.yml: cannot read line %r" % raw)
            key, val = m.group(1), m.group(2).strip()
            if val.startswith("["):
                if not val.endswith("]"):
                    raise SelectError("ci-select.yml: multi-line flow list for %r" % key)
                inner = val[1:-1].strip()
                data[key] = [_scalar(x) for x in inner.split(",")] if inner else []
            elif val in ("", "|", ">"):
                if val:
                    raise SelectError("ci-select.yml: block scalar for %r" % key)
                data[key] = None
            else:
                data[key] = _scalar(val)
        else:
            m = re.fullmatch(r"\s*-\s+(.*)", line)
            if not m or key is None:
                raise SelectError("ci-select.yml: cannot read line %r" % raw)
            if data.get(key) is None:
                data[key] = []
            if not isinstance(data[key], list):
                raise SelectError("ci-select.yml: %r mixes a scalar and a list" % key)
            data[key].append(_scalar(m.group(1)))
    return data


def load_config(path):
    if not path or not os.path.exists(path):
        return {}, "no ci-select.yml; defaults"
    with open(path, encoding="utf-8") as fh:
        text = fh.read()
    try:
        import yaml  # noqa: PLC0415
        data = yaml.safe_load(text) or {}
    except ImportError:
        data = parse_yaml_subset(text)
    except Exception as exc:  # a YAML error is a config error
        raise SelectError("ci-select.yml does not parse: %s" % exc) from exc
    return validate_config(data), "ci-select.yml"


def validate_config(data):
    if not isinstance(data, dict):
        raise SelectError("ci-select.yml: top level must be a mapping")
    unknown = sorted(set(data) - CONFIG_KEYS)
    if unknown:
        # An unknown key is most likely a typo of a key that WIDENS the
        # selection (`alwaysrun:`); ignoring it would narrow silently.
        raise SelectError("ci-select.yml: unknown key(s) %s" % ", ".join(unknown))
    if data.get("version", 1) != 1:
        raise SelectError("ci-select.yml: unsupported version %r" % data.get("version"))
    depth = data.get("depth", DEFAULT_DEPTH)
    if not isinstance(depth, int) or isinstance(depth, bool) or not 0 <= depth <= 10:
        raise SelectError("ci-select.yml: depth must be an integer 0..10")
    for k in ("alwaysRun", "hubs", "testGlobs", "exclude"):
        v = data.get(k)
        if v is None:
            continue
        if not isinstance(v, list) or not all(isinstance(x, str) and x for x in v):
            raise SelectError("ci-select.yml: %s must be a list of glob strings" % k)
        for g in v:
            glob_re(g)
    tags = data.get("goTags")
    if tags is not None:
        # Build tags reach `go list -tags` and `go test -tags`: a name, never
        # an argument (#1805).
        if not isinstance(tags, list) or not all(isinstance(t, str) and GO_TAG_RE.match(t) for t in tags):
            raise SelectError("ci-select.yml: goTags must be a list of Go build-tag names")
    return data


# ---------------------------------------------------------------------------
# Repository facts read from git and the tree. Nothing here is configuration.
# ---------------------------------------------------------------------------
def run(cmd, cwd, stdin=None, env=None):
    # Bytes in, bytes out: text mode would translate "\n" to "\r\n" on a
    # Windows host, and "README.md\r" is not a documentation path.
    p = subprocess.run(cmd, cwd=cwd, input=stdin.encode() if stdin is not None else None,
                       capture_output=True, env=env, check=False)
    if p.returncode != 0:
        raise SelectError("%s exited %d: %s" % (" ".join(cmd[:3]), p.returncode,
                                                 p.stderr.decode(errors="replace").strip()[:400]))
    return p.stdout.decode("utf-8", errors="replace")


def list_files(root):
    try:
        out = run(["git", "ls-files", "-z", "--cached", "--others",
                   "--exclude-standard"], root)
        files = [f for f in out.split("\0") if f]
    except (SelectError, FileNotFoundError):
        files = []
        for d, dirs, names in os.walk(root):
            dirs[:] = [x for x in dirs if x not in (".git", "node_modules")]
            for nm in names:
                files.append(os.path.relpath(os.path.join(d, nm), root).replace(os.sep, "/"))
    return sorted(f for f in set(files) if os.path.isfile(os.path.join(root, f)))


def changed_from_git(root, base):
    mb = run(["git", "merge-base", base, "HEAD"], root).strip()
    out = run(["git", "diff", "--no-renames", "--name-only", mb, "HEAD"], root)
    return [x for x in out.splitlines() if x.strip()]


def lane_verdict(lane_script, changed, root):
    if not lane_script or not os.path.isfile(lane_script):
        raise SelectError("lane-decision.sh not found at %r" % lane_script)
    out = run(["bash", "-c", 'source "$1" && lane_decision', "_", lane_script],
              root, stdin="\n".join(changed) + "\n", env=dict(os.environ))
    line = out.strip().splitlines()[-1] if out.strip() else ""
    lane, _, why = line.partition(":")
    if lane not in ("none", "partial", "full"):
        raise SelectError("lane-decision.sh returned %r" % line)
    return lane, why


_text_cache = {}


def read_text(root, rel):
    key = (root, rel)
    if key in _text_cache:
        return _text_cache[key]
    _text_cache[key] = _read_text(root, rel)
    return _text_cache[key]


def _read_text(root, rel):
    try:
        with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""


def owning_dir(rel, dirs):
    """Deepest directory in `dirs` that contains rel ('' = root)."""
    d = os.path.dirname(rel)
    while True:
        if d in dirs:
            return d
        if not d:
            return None
        d = os.path.dirname(d)


def strip_jsonc(text):
    text = re.sub(r'("(?:\\.|[^"\\])*")|//[^\n]*|/\*.*?\*/',
                  lambda m: m.group(1) or "", text, flags=re.S)
    return re.sub(r",(\s*[}\]])", r"\1", text)


def load_jsonc(root, rel):
    try:
        return json.loads(strip_jsonc(read_text(root, rel)))
    except ValueError:
        return None


# ---------------------------------------------------------------------------
# The graph. Nodes are repository-relative files (plus virtual nodes such as
# "pkg:<name>"). `importers[x]` is every node whose change-reach includes x's.
# The BFS walks importers from the changed set; a test file reached within
# `depth` hops is selected. Edge weight 0 is used only for virtual nodes, so
# they never consume depth.
# ---------------------------------------------------------------------------
class Graph:
    def __init__(self):
        self.importers = {}   # node -> set((importer, weight))
        self.fanout = {}      # runner config -> every test of its package
        self.type_only = set()  # (dep, importer) reached only by `import type`

    def closure_walk(self):
        # A copy without the config -> test fan-out and without type-only
        # edges (see --closure above).
        g = Graph()
        for dep, imps in self.importers.items():
            drop = self.fanout.get(dep, ())
            g.importers[dep] = {(i, w) for i, w in imps
                                if i not in drop and (dep, i) not in self.type_only}
        g.fanout = self.fanout
        return g

    def edge(self, dep, importer, weight=1):
        if dep != importer:
            self.importers.setdefault(dep, set()).add((importer, weight))

    def reach(self, starts, depth):
        best = {s: 0 for s in starts}
        dq = deque(starts)
        while dq:
            cur = dq.popleft()
            d = best[cur]
            for nxt, w in self.importers.get(cur, ()):
                nd = d + w
                if nd > depth or best.get(nxt, depth + 1) <= nd:
                    continue
                best[nxt] = nd
                if w == 0:
                    dq.appendleft(nxt)
                else:
                    dq.append(nxt)
        return best


# --- TypeScript / JavaScript ------------------------------------------------
# One pass, one alternation, no back-reference lookahead: a module specifier
# never contains a quote, so "any quote closes it" is exact, and the tempered
# form this replaced cost 22 of 30 seconds on a 16k-file workspace.
#   from 'y'      import x from / import type x from / export * from — `from`
#                 closes every static form, however many lines it spans
#   import 'y'    side-effect import; import('y') literal dynamic import
#   require('y') / vi.mock('y') / jest.mock / importActual / requireActual …
#                 each names a module whose change changes what the test sees
TS_IMPORT_RE = re.compile(
    r"\b(?:from|import|require|requireActual|importActual|importMock|requireMock|"
    r"mock|doMock|unmock|createMockFromModule|resolve)\s*\(?\s*"
    r"""(['"`])([^'"`\n\\$]{1,400})\1""")
# `import type X from 'y'`, `import type { X } from 'y'`, `import type * as N
# from 'y'`, `export type { X } from 'y'`, `export type * from 'y'` - the
# statement forms every emitter erases (see --closure above).
TS_TYPE_ONLY_RE = re.compile(
    r"\b(?:import|export)\s+type\s+(?:\{[^}]*\}|\*(?:\s+as\s+[\w$]+)?|[\w$]+)\s*"
    r"""from\s*(['"`])[^'"`\n]{1,400}\1""")
_TS_REL_LITERAL = re.compile(r"""(['"`])(\.{1,2}/[^'"`\n$]+)\1""")


def ts_specifiers(text):
    return {m.group(2).split("?")[0] for m in TS_IMPORT_RE.finditer(text)}


class TsResolver:
    def __init__(self, root, files):
        self.root = root
        self.files = set(files)   # a list here made every resolve O(files)
        self.pkg_dirs = {}      # dir -> package.json dict
        self.ws_names = {}      # name -> dir
        for f in files:
            if f == "package.json" or f.endswith("/package.json"):
                d = os.path.dirname(f)
                data = load_jsonc(root, f) or {}
                self.pkg_dirs[d] = data
                if isinstance(data.get("name"), str):
                    self.ws_names[data["name"]] = d
        self.tsconfig = {}      # package dir -> (base_dir, paths)

        self._owner = {}

    def package_of(self, rel):
        if rel not in self._owner:
            self._owner[rel] = owning_dir(rel, self.pkg_dirs)
        return self._owner[rel]

    def _tsconfig_paths(self, pkg):
        if pkg in self.tsconfig:
            return self.tsconfig[pkg]
        result = (None, {})
        rel = (pkg + "/" if pkg else "") + "tsconfig.json"
        seen = 0
        base_dir, paths = None, None
        while rel and rel in self.files and seen < 8:
            seen += 1
            cfg = load_jsonc(self.root, rel) or {}
            co = cfg.get("compilerOptions") or {}
            here = os.path.dirname(rel)
            if paths is None and isinstance(co.get("paths"), dict):
                paths = co["paths"]
                base_dir = os.path.normpath(os.path.join(here, co.get("baseUrl", "."))).replace(os.sep, "/")
            ext = cfg.get("extends")
            if isinstance(ext, list):
                ext = ext[0] if ext else None
            if not isinstance(ext, str) or not ext.startswith("."):
                break
            nxt = os.path.normpath(os.path.join(here, ext)).replace(os.sep, "/")
            rel = nxt if nxt.endswith(".json") else nxt + ".json"
        if paths is not None:
            result = ("" if base_dir == "." else base_dir, paths)
        self.tsconfig[pkg] = result
        return result

    def try_file(self, base):
        """Resolve a path stem to a tracked file, or return ('missing', stem)."""
        base = os.path.normpath(base).replace(os.sep, "/")
        if base.startswith("../") or base == "..":
            return None
        cands = [base]
        stem, ext = os.path.splitext(base)
        if ext in JS_TO_TS:
            cands += [stem + e for e in JS_TO_TS[ext]]
        cands += [base + e for e in TS_EXTS + (".json",)]
        cands += [base + "/index" + e for e in TS_EXTS]
        for c in cands:
            if c in self.files:
                return c
        return ("missing", stem if ext in TS_EXTS else base)

    def _pkg_entry(self, d, data):
        for key in ("source", "types", "typings", "module", "main"):
            v = data.get(key)
            if isinstance(v, str):
                r = self.try_file(os.path.join(d, v))
                if isinstance(r, str):
                    return r
                # dist/x.js -> src/x.ts is the usual monorepo layout
                alt = re.sub(r"^(\./)?(dist|build|lib|out)/", "src/", v)
                r = self.try_file(os.path.join(d, alt))
                if isinstance(r, str):
                    return r
        exp = data.get("exports")
        dot = exp.get(".") if isinstance(exp, dict) else exp
        for v in _strings_in(dot):
            r = self.try_file(os.path.join(d, re.sub(r"^(\./)?(dist|build|lib|out)/", "src/", v)))
            if isinstance(r, str):
                return r
        r = self.try_file(os.path.join(d, "src/index"))
        if isinstance(r, str):
            return r
        return None

    def resolve(self, spec, from_file):
        """-> tracked file | ('missing', stem) | 'pkg:<name>' | None (external)."""
        if spec.startswith("."):
            return self.try_file(os.path.join(os.path.dirname(from_file), spec))
        pkg = self.package_of(from_file)
        base_dir, paths = self._tsconfig_paths(pkg if pkg is not None else "")
        if not paths and pkg:
            base_dir, paths = self._tsconfig_paths("")
        for pat, targets in (paths or {}).items():
            if not isinstance(targets, list):
                continue
            if pat.endswith("*") and spec.startswith(pat[:-1]):
                rest = spec[len(pat) - 1:]
            elif pat == spec:
                rest = ""
            else:
                continue
            for t in targets:
                if not isinstance(t, str):
                    continue
                r = self.try_file(os.path.join(base_dir or "", t.replace("*", rest)))
                if isinstance(r, str):
                    return r
        if spec.startswith("#") and pkg is not None:
            imp = self.pkg_dirs.get(pkg, {}).get("imports") or {}
            for pat, t in imp.items():
                for tv in _strings_in(t):
                    if pat.endswith("*") and spec.startswith(pat[:-1]):
                        r = self.try_file(os.path.join(pkg, tv.replace("*", spec[len(pat) - 1:])))
                    elif pat == spec:
                        r = self.try_file(os.path.join(pkg, tv))
                    else:
                        continue
                    if isinstance(r, str):
                        return r
        parts = spec.split("/")
        name = "/".join(parts[:2]) if spec.startswith("@") else parts[0]
        sub = "/".join(parts[2:] if spec.startswith("@") else parts[1:])
        if name in self.ws_names:
            d = self.ws_names[name]
            if sub:
                for cand in (os.path.join(d, sub), os.path.join(d, "src", sub)):
                    r = self.try_file(cand)
                    if isinstance(r, str):
                        return r
                return "pkg:" + name
            return self._pkg_entry(d, self.pkg_dirs[d]) or "pkg:" + name
        return None


def _strings_in(v):
    if isinstance(v, str):
        yield v
    elif isinstance(v, dict):
        for x in v.values():
            yield from _strings_in(x)
    elif isinstance(v, list):
        for x in v:
            yield from _strings_in(x)


NODE_TEST_RE = re.compile(r"(^|[\s;&|(])node(\s+--?[\w-]+(=\S+)?)*\s+--test\b")


def ts_tool(resolver, pkg):
    for d in (pkg, ""):
        data = resolver.pkg_dirs.get(d) if d is not None else None
        if not data:
            continue
        # The package's own `test` script names its runner most reliably;
        # `node --test` (the built-in runner) has no dependency to find.
        script = str((data.get("scripts") or {}).get("test") or "")
        if NODE_TEST_RE.search(script):
            return "node-test"
        blob = json.dumps({k: data.get(k) for k in
                           ("dependencies", "devDependencies", "scripts")})
        if "vitest" in blob:
            return "vitest"
        if "jest" in blob:
            return "jest"
    return "unknown"


def build_ts(root, files, graph, is_test, missing_index):
    res = TsResolver(root, files)
    src = [f for f in files if f.endswith(TS_EXTS)]
    tests_by_pkg = {}
    for f in src:
        if is_test(f):
            tests_by_pkg.setdefault(res.package_of(f), []).append(f)
    for f in src:
        text = read_text(root, f)
        runtime = ts_specifiers(TS_TYPE_ONLY_RE.sub("", text))
        for spec in ts_specifiers(text):
            r = res.resolve(spec, f)
            if r is None:
                continue
            if isinstance(r, tuple):
                missing_index.setdefault(r[1], set()).add(f)
            else:
                graph.edge(r, f)
                if spec not in runtime:
                    graph.type_only.add((r, f))
        if RUNNER_CONFIG_RE.search(f):
            # A runner config names its setup files as strings, not imports,
            # and its own change reaches every test in its package.
            for m in _TS_REL_LITERAL.finditer(text):
                r = res.try_file(os.path.join(os.path.dirname(f), m.group(2)))
                if isinstance(r, str):
                    graph.edge(r, f)
            for t in tests_by_pkg.get(res.package_of(f), []):
                graph.edge(f, t)
                graph.fanout.setdefault(f, set()).add(t)
    # Every file of a workspace package feeds its virtual node at weight 0, so
    # an import the resolver could only place at package granularity still
    # reaches the right importers.
    dir_to_name = {d: n for n, d in res.ws_names.items()}
    for f in src:
        name = dir_to_name.get(res.package_of(f))
        if name:
            graph.edge(f, "pkg:" + name, 0)
    return res


# --- Python -----------------------------------------------------------------
PY_IMPORT = re.compile(r"^[ \t]*import[ \t]+([\w., \t]+)", re.M)
PY_FROM = re.compile(r"^[ \t]*from[ \t]+(\.*[\w.]*)[ \t]+import[ \t]+(\([^)]*\)|[^\n#]+)", re.M)


def build_py(root, files, graph, is_test):
    py = [f for f in files if f.endswith(".py")]
    fileset = set(files)
    mod_to_file = {}

    def module_name(f):
        parts = f[:-3].split("/")
        # the sys.path root is the parent of the topmost directory that is a
        # package (has __init__.py); a plain script directory is its own root.
        i = len(parts) - 1
        while i > 0 and "/".join(parts[:i]) + "/__init__.py" in fileset:
            i -= 1
        mod = parts[i:]
        if mod[-1] == "__init__":
            mod = mod[:-1]
        return ".".join(mod), "/".join(parts[:i])

    info = {}
    for f in py:
        mod, base = module_name(f)
        info[f] = (mod, base)
        if mod:
            mod_to_file.setdefault(mod, set()).add(f)

    def link(modname, f):
        bits = modname.split(".")
        for k in range(1, len(bits) + 1):
            for target in mod_to_file.get(".".join(bits[:k]), ()):
                graph.edge(target, f)

    for f in py:
        text = read_text(root, f)
        mod, _ = info[f]
        pkg_parts = mod.split(".") if mod else []
        if not f.endswith("__init__.py"):
            pkg_parts = pkg_parts[:-1]
        for m in PY_IMPORT.finditer(text):
            for name in m.group(1).split(","):
                name = name.strip().split()[0] if name.strip() else ""
                if name:
                    link(name, f)
        for m in PY_FROM.finditer(text):
            src, names = m.group(1), m.group(2).strip("() \t\n")
            dots = len(src) - len(src.lstrip("."))
            rest = src[dots:]
            if dots:
                anchor = pkg_parts[:len(pkg_parts) - (dots - 1)] if dots - 1 <= len(pkg_parts) else []
                full = ".".join(anchor + ([rest] if rest else []))
            else:
                full = rest
            if full:
                link(full, f)
            for n in names.split(","):
                n = n.strip().split()[0] if n.strip() else ""
                if n and n != "*":
                    link((full + "." if full else "") + n, f)
    # conftest.py is imported by pytest for every test under its directory.
    tests = [f for f in py if is_test(f)]
    for c in py:
        if os.path.basename(c) == "conftest.py":
            d = os.path.dirname(c)
            for t in tests:
                if not d or t.startswith(d + "/"):
                    graph.edge(c, t)


def py_package(rel, files):
    markers = {os.path.dirname(f) for f in files
               if os.path.basename(f) in ("pyproject.toml", "setup.cfg", "pytest.ini", "tox.ini", "setup.py")}
    d = owning_dir(rel, markers)
    return d if d is not None else ""


# --- Go -----------------------------------------------------------------------
# Ported from Specaria-Platform tools/ci-affected: attribute each changed file
# to its enclosing package (testdata and embeds included), then the reverse
# closure over intra-module imports, test imports included. A .go file that
# maps to no package means a package was removed — its importers cannot be
# found from the current graph, so the answer is `full`.
def go_select(root, files, changed, tags=()):
    mods = sorted({os.path.dirname(f) for f in files
                   if f == "go.mod" or f.endswith("/go.mod")}, key=len, reverse=True)
    if not mods:
        return []
    by_mod = {}
    for c in changed:
        m = owning_dir(c, set(mods))
        if m is not None:
            by_mod.setdefault(m, []).append(c)
    targets = []
    for mod, cs in sorted(by_mod.items()):
        mroot = os.path.join(root, mod) if mod else root
        # SELECT_TESTS_GO_CMD (a JSON argv) is the self-test's seam for a
        # canned `go`; unset, the real toolchain answers. A missing `go` is an
        # error, and an error is `full`.
        go = json.loads(os.environ.get("SELECT_TESTS_GO_CMD") or '["go"]')
        # goTags: a package whose every file is behind a build tag is absent
        # from `go list` without it, and a change there would be `full`.
        tag_args = ["-tags", ",".join(tags)] if tags else []
        out = run(go + ["list", "-e", "-json"] + tag_args + ["./..."], mroot)
        pkgs = []
        dec = json.JSONDecoder()
        i = 0
        while i < len(out):
            while i < len(out) and out[i].isspace():
                i += 1
            if i >= len(out):
                break
            obj, i = dec.raw_decode(out, i)
            pkgs.append(obj)
        dir_to_pkg = {}
        for p in pkgs:
            rel = os.path.relpath(p.get("Dir", ""), mroot).replace(os.sep, "/")
            dir_to_pkg["" if rel == "." else rel] = p["ImportPath"]
        known = set(dir_to_pkg.values())
        changed_pkgs = set()
        for c in cs:
            inner = c[len(mod) + 1:] if mod else c
            d = os.path.dirname(inner)
            hit = None
            while True:
                if d in dir_to_pkg:
                    hit = dir_to_pkg[d]
                    break
                if not d:
                    break
                d = os.path.dirname(d)
            if hit:
                changed_pkgs.add(hit)
            elif c.endswith(".go"):
                raise SelectError("go: %s belongs to no package (removed package?)" % c)
        if not changed_pkgs:
            continue
        importers = {}
        for p in pkgs:
            for dep in set((p.get("Imports") or []) + (p.get("TestImports") or [])
                           + (p.get("XTestImports") or [])):
                if dep in known:
                    importers.setdefault(dep, set()).add(p["ImportPath"])
        seen, q = set(changed_pkgs), deque(changed_pkgs)
        while q:
            for imp in importers.get(q.popleft(), ()):
                if imp not in seen:
                    seen.add(imp)
                    q.append(imp)
        rev = {v: k for k, v in dir_to_pkg.items()}
        dirs = sorted("./" + rev[ip] if rev[ip] else "." for ip in seen)
        tgt = {"tool": "go", "package": mod or ".", "files": dirs}
        if tags:
            tgt["tags"] = ",".join(tags)
        targets.append(tgt)
    return targets


# ---------------------------------------------------------------------------
# Selection
# ---------------------------------------------------------------------------
def self_digest():
    try:
        with open(os.path.abspath(__file__), "rb") as fh:
            return hashlib.sha256(fh.read()).hexdigest()
    except OSError:
        return None


def base_record(changed, depth, closure=False):
    return {
        "schema": SCHEMA,
        "selector": {"version": SELECTOR_VERSION, "sha256": self_digest()},
        "verdict": "full", "reason": "", "changed_files": sorted(changed),
        "targets": [], "tests": [], "always_run": [], "lint": [],
        "unmapped": [], "skipped_reason": None,
        "depth": None if closure else depth, "closure": bool(closure),
    }


def select(root, changed, config, lane_script, depth_override=None, closure=False):
    depth = depth_override if depth_override is not None else config.get("depth", DEFAULT_DEPTH)
    rec = base_record(changed, depth, closure)

    lane, why = lane_verdict(lane_script, changed, root)
    if lane == "none":
        rec.update(verdict="none", reason="lane none: " + why,
                   skipped_reason="no path in the diff is code")
        return rec
    if lane == "full":
        rec.update(verdict="full", reason="lane full: " + why)
        return rec
    hubs = config.get("hubs") or []
    for c in changed:
        if matches_any(c, hubs):
            rec.update(verdict="full", reason="hub changed: " + c)
            return rec

    test_globs = config.get("testGlobs") or DEFAULT_TEST_GLOBS
    exclude = DEFAULT_EXCLUDE + (config.get("exclude") or [])
    files = [f for f in list_files(root) if not matches_any(f, exclude)]
    fileset = set(files)

    def is_test(f):
        return matches_any(f, test_globs)

    graph = Graph()
    missing_index = {}
    has_ts = any(f.endswith(TS_EXTS) for f in files)
    has_py = any(f.endswith(".py") for f in files)
    res = build_ts(root, files, graph, is_test, missing_index) if has_ts else None
    if has_py:
        build_py(root, files, graph, is_test)

    starts, unmapped, whole_pkgs, reasons = set(), [], set(), []
    go_changed = []
    go_mod_dirs = {os.path.dirname(f) for f in files if os.path.basename(f) == "go.mod"}
    for c in changed:
        if c.endswith(".go"):
            go_changed.append(c)
            continue
        if c in fileset:
            if c.endswith(TS_EXTS) or c.endswith(".py"):
                starts.add(c)
                continue
            # A non-source file inside a Go module belongs to its Go package
            # (testdata, embeds) even when a TS/Python file also reads it:
            # attribute it to BOTH graphs, never only the first that claims it.
            in_go = go_mod_dirs and owning_dir(c, go_mod_dirs) is not None
            if in_go:
                go_changed.append(c)
            snap = re.match(r"^(.*)/__snapshots__/(.+)\.snap$", c)
            if snap and snap.group(1) + "/" + snap.group(2) in fileset:
                starts.add(snap.group(1) + "/" + snap.group(2))
                continue
            if c.endswith(".json") and c in graph.importers:
                starts.add(c)
                continue
            # A non-source file (fixture, template, schema JSON read with fs):
            # any source naming its basename is treated as importing it.
            name = os.path.basename(c)
            readers = [f for f in files if f.endswith(TS_EXTS + PY_EXTS)
                       and name in read_text(root, f)] if len(name) > 3 else []
            if readers:
                starts.add(c)
                for r in readers:
                    graph.edge(c, r)
                continue
            if in_go:
                continue
            pkg = res.package_of(c) if res else None
            if pkg is not None and pkg != "":
                whole_pkgs.add(pkg)
                reasons.append("%s: no reader found, whole package %s" % (c, pkg))
            else:
                unmapped.append(c)
        else:
            # Deleted. Its importers still name it by a path that no longer
            # resolves; the missing-stem index finds them.
            stem = os.path.splitext(c)[0] if c.endswith(TS_EXTS) else c
            for imp in missing_index.get(stem, ()):
                starts.add(imp)
            if c.endswith(".py"):
                mod = c[:-3].replace("/", ".")
                for f in files:
                    if f.endswith(".py") and mod.split(".")[-1] in read_text(root, f):
                        starts.add(f)

    if closure:
        # Unbounded, with a runner config's fan-out only on a direct change
        # (header, "--closure"). A config at distance 0 or 1 is the config
        # itself or a file it names; any test of its package is then reached.
        walk = graph.closure_walk()
        reached = walk.reach(starts, len(walk.importers) + len(starts) + 1)
        for cfg_file, cfg_tests in graph.fanout.items():
            if reached.get(cfg_file, 2) <= 1:
                for t in cfg_tests:
                    reached.setdefault(t, 2)
            elif cfg_file in reached and cfg_tests and not any(t in reached for t in cfg_tests):
                # The change reaches only what this config's setup runs, and no
                # test of the package: one test of it still runs the setup.
                reached.setdefault(sorted(cfg_tests)[0], 2)
    else:
        reached = graph.reach(starts, depth)
    tests = {n for n in reached if n in fileset and is_test(n)}
    always = {f for f in files if matches_any(f, config.get("alwaysRun") or [])}

    targets = {}
    for t in sorted(tests | always):
        if t.endswith(".go"):
            continue
        if t.endswith(".py"):
            pkg, tool = py_package(t, files), "pytest"
        else:
            pkg = res.package_of(t) if res else ""
            pkg = pkg or ""
            tool = ts_tool(res, pkg) if res else "unknown"
        key = (tool, pkg)
        rel = t[len(pkg) + 1:] if pkg else t
        targets.setdefault(key, set()).add(rel)
    for pkg in sorted(whole_pkgs):
        key = (ts_tool(res, pkg), pkg)
        targets[key] = set()   # empty = whole package; overrides a file list
    out_targets = [{"tool": k[0], "package": k[1] or ".", "files": sorted(v)}
                   for k, v in sorted(targets.items())]
    if go_changed:
        out_targets += go_select(root, files, go_changed, config.get("goTags") or ())
    # A Go test named by alwaysRun runs as its package directory in its
    # module's target; dropping it would list it in always_run and run nothing.
    go_mods = {os.path.dirname(f) for f in files if os.path.basename(f) == "go.mod"}
    for t in sorted(a for a in always if a.endswith(".go")):
        mod = owning_dir(t, go_mods)
        if mod is None:
            raise SelectError("alwaysRun: %s is in no Go module" % t)
        d = os.path.dirname(t[len(mod) + 1:] if mod else t)
        tgt = next((x for x in out_targets if x["tool"] == "go" and x["package"] == (mod or ".")), None)
        if tgt is None:
            tgt = {"tool": "go", "package": mod or ".", "files": []}
            if config.get("goTags"):
                tgt["tags"] = ",".join(config["goTags"])
            out_targets.append(tgt)
        tgt["files"] = sorted(set(tgt["files"]) | {"./" + d if d else "."})

    # A selected file whose name starts with `-` would reach vitest, jest or
    # pytest as an option, not a path (#1806). Run everything instead.
    for t in out_targets:
        for f in t["files"]:
            if f.startswith("-"):
                raise SelectError("selected file %r starts with '-'" % f)

    lint = {}
    for c in changed:
        if c in fileset and c.endswith(LINT_EXTS):
            pkg = (res.package_of(c) if res else None) or ""
            lint.setdefault(pkg, []).append(c[len(pkg) + 1:] if pkg else c)

    rec.update(
        verdict="targets",
        reason="; ".join([("full import closure" if closure else "depth-%d import graph" % depth)
                          + " from %d changed file(s)" % len(changed)] + reasons),
        targets=out_targets,
        tests=sorted(tests - always),
        always_run=sorted(always),
        lint=[{"package": k or ".", "files": sorted(v)} for k, v in sorted(lint.items())],
        unmapped=sorted(unmapped),
        skipped_reason=(("tests no import path from the change reaches"
                         if closure else
                         "tests further than %d import hop(s) from the change, and "
                         "tests of packages the change cannot reach, run in the "
                         "full-affected tier" % depth)),
    )
    return rec


def main(argv):
    import argparse
    ap = argparse.ArgumentParser(description="changed-file to test selection")
    ap.add_argument("--root", default=".")
    ap.add_argument("--config", default=None)
    ap.add_argument("--base", default=None)
    ap.add_argument("--changed-files", default=None)
    ap.add_argument("--depth", type=int, default=None)
    ap.add_argument("--closure", action="store_true",
                    help="the full reverse import closure (no depth bound)")
    ap.add_argument("--lane-decision", default=os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "lane-decision.sh"))
    ap.add_argument("--output", default=None)
    try:
        args = ap.parse_args(argv)
    except SystemExit as exc:
        if exc.code in (0, None):   # --help
            raise
        # An argument error is a selector error too: the full run, as a record.
        rec = base_record([], DEFAULT_DEPTH)
        rec.update(verdict="full", reason="selector error (fail-safe): bad arguments %r" % (argv,))
        print(json.dumps(rec, indent=2, sort_keys=True))
        return 0

    root = os.path.abspath(args.root)
    cfg_path = args.config or os.path.join(root, ".github", "ci-select.yml")
    changed = []
    try:
        if args.changed_files == "-":
            changed = [x.strip() for x in sys.stdin.read().splitlines() if x.strip()]
        elif args.changed_files:
            with open(args.changed_files, encoding="utf-8") as fh:
                changed = [x.strip() for x in fh.read().splitlines() if x.strip()]
        elif args.base:
            changed = changed_from_git(root, args.base)
        else:
            raise SelectError("one of --changed-files or --base is required")
        if args.closure and args.depth is not None:
            raise SelectError("--closure and --depth are exclusive")
        config, _ = load_config(cfg_path)
        rec = select(root, changed, config, args.lane_decision, args.depth, args.closure)
    except Exception as exc:  # fail-safe: any error is the full run
        rec = base_record(changed, args.depth if args.depth is not None else DEFAULT_DEPTH,
                          args.closure)
        rec.update(verdict="full", reason="selector error (fail-safe): %s: %s"
                   % (type(exc).__name__, exc))
    text = json.dumps(rec, indent=2, sort_keys=True)
    if args.output:
        with open(args.output, "w", encoding="utf-8") as fh:
            fh.write(text + "\n")
    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
