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
#       "always_run": ["<repo-relative test file>", ...],   (alwaysRun/textReaders
#                    tests the import graph did NOT reach; disjoint from "tests")
#       "lint": [{"package": "...", "files": [...]}],
#       "unmapped": ["<changed file no adapter could place>", ...],
#       "t2_whole_packages": [{"tool": ..., "package": ..., "reason": ...}],
#       "skipped_reason": "..." | null,
#       "depth": N,            (null with --closure)
#       "closure": true|false,
#       "impact": {"db": {...}, "contracts": [...]},   (#1886, see below)
#       "e2e": null | {"mode": "none|routes|smoke|full", "routes": [...],
#                      "specs": [...], "grep": "<regex for the runner>"} }
#
#   --base REF is the merge base for reading changed files AND, with
#   --changed-files, for the line-level reads (ORM models) and the contract
#   snapshot comparison; without it those widen (owning package / every
#   consumer).
#
#   An empty `files` list in a target means "every test in that package" —
#   the adapter could not narrow below the package, and says so in `reason`.
#   Only the closure walk (--closure, the full-affected tier's selection)
#   emits one. Without --closure a package widened whole is listed in
#   `t2_whole_packages` instead, and its target keeps only the files selected
#   by name (#1904): T1 never runs a package whole, the tier that shards it does.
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

import bisect
import hashlib
import json
import os
import re
import subprocess
import sys
from collections import Counter, deque

SELECTOR_VERSION = "1.10.0"
SCHEMA = 1
DEFAULT_DEPTH = 2
CONFIG_KEYS = {"version", "depth", "alwaysRun", "hubs", "testGlobs", "exclude", "goTags",
               "db", "contracts", "routes", "diffCoverage", "textReaders", "entryHubs"}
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
# subset parser (mappings of scalars and lists of scalars, block or flow, and
# the empty flow mapping `{}`) —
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


_KEY_RE = re.compile(r"""([A-Za-z_][\w./-]*|'[^']*'|"[^"]*")\s*:(?:\s+(.*))?$""")


def _inline(val, raw):
    if val.startswith("["):
        if not val.endswith("]"):
            raise SelectError("ci-select.yml: multi-line flow list in %r" % raw)
        inner = val[1:-1].strip()
        if "[" in inner or "{" in inner:
            raise SelectError("ci-select.yml: nested flow collection in %r" % raw)
        return [_scalar(x) for x in inner.split(",")] if inner else []
    if re.fullmatch(r"\{\s*\}", val):
        # An empty flow mapping (`diffCoverage: {}`) is a mapping with every
        # key at its default (#1922) - never None, which would read as absent.
        return {}
    if val.startswith(("{", "|", ">", "&", "*", "!")):
        raise SelectError("ci-select.yml: unsupported construct in %r" % raw)
    return _scalar(val)


def _is_item(content):
    return content == "-" or content.startswith("- ")


def _yaml_block(lines, i, ind):
    if _is_item(lines[i][1]):
        return _yaml_seq(lines, i, ind)
    return _yaml_map(lines, i, ind)


def _yaml_map(lines, i, ind):
    out = {}
    while i < len(lines) and lines[i][0] == ind and not _is_item(lines[i][1]):
        _, content, raw = lines[i]
        m = _KEY_RE.match(content)
        if not m:
            raise SelectError("ci-select.yml: cannot read line %r" % raw)
        key, val = _scalar(m.group(1)), (m.group(2) or "").strip()
        if key in out:
            raise SelectError("ci-select.yml: duplicate key %r" % key)
        i += 1
        if val:
            out[key] = _inline(val, raw)
        elif i < len(lines) and (lines[i][0] > ind or (lines[i][0] == ind and _is_item(lines[i][1]))):
            out[key], i = _yaml_block(lines, i, lines[i][0])
        else:
            out[key] = None
    if i < len(lines) and lines[i][0] > ind:
        raise SelectError("ci-select.yml: cannot read line %r" % lines[i][2])
    return out, i


def _yaml_seq(lines, i, ind):
    out = []
    while i < len(lines) and lines[i][0] == ind and _is_item(lines[i][1]):
        _, content, raw = lines[i]
        rest = content[1:].strip()
        if not rest:
            i += 1
            if i < len(lines) and lines[i][0] > ind:
                v, i = _yaml_block(lines, i, lines[i][0])
            else:
                v = None
            out.append(v)
            continue
        if not rest.startswith(("'", '"')) and _KEY_RE.match(rest):
            # `- key: value` opens a mapping whose further keys sit at the
            # column of `key`.
            col = ind + len(content) - len(rest)
            lines[i] = (col, rest, raw)
            v, i = _yaml_map(lines, i, col)
            out.append(v)
            continue
        out.append(_inline(rest, raw))
        i += 1
    if i < len(lines) and lines[i][0] > ind:
        raise SelectError("ci-select.yml: cannot read line %r" % lines[i][2])
    return out, i


def parse_yaml_subset(text):
    """Block mappings and sequences of scalars, nested by indentation, plus
    one-line flow lists and the empty flow mapping `{}`. Anything else is an
    error, never an empty value."""
    lines = []
    for raw in text.splitlines():
        line = _strip_comment(raw)
        if not line.strip() or line.strip() == "---":
            continue
        lead = line[:len(line) - len(line.lstrip())]
        if "\t" in lead:
            raise SelectError("ci-select.yml: tab indentation in %r" % raw)
        lines.append((len(lead), line.strip(), raw))
    if not lines:
        return {}
    data, i = _yaml_block(lines, 0, lines[0][0])
    if i != len(lines):
        raise SelectError("ci-select.yml: cannot read line %r" % lines[i][2])
    if not isinstance(data, dict):
        raise SelectError("ci-select.yml: top level must be a mapping")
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
    if data.get("db") is not None:
        _validate_section("db", data["db"], DB_KEYS, required=("migrations",))
        for t in data["db"].get("shared") or []:
            if not SQL_NAME_RE.match(t):
                raise SelectError("ci-select.yml: db.shared entry %r is not a table name" % t)
        owner = data["db"].get("owner")
        if owner is not None and (not isinstance(owner, str) or owner.startswith(("/", "-")) or ".." in owner):
            raise SelectError("ci-select.yml: db.owner must be a repository-relative directory")
    for name, keys, req in (("contracts", CONTRACT_KEYS, ("snapshot", "backend", "consumers")),
                            ("routes", ROUTE_KEYS, ("app", "framework")),
                            ("textReaders", TEXT_READER_KEYS, ("test", "reads")),
                            ("entryHubs", ENTRY_HUB_KEYS, ("glob", "kind"))):
        v = data.get(name)
        if v is None:
            continue
        if not isinstance(v, list) or not v:
            raise SelectError("ci-select.yml: %s must be a non-empty list of mappings" % name)
        for n, entry in enumerate(v):
            _validate_section("%s[%d]" % (name, n), entry, keys, required=req)
    for n, c in enumerate(data.get("contracts") or []):
        # tiered-ci.yml hands each command over one line: a block scalar
        # (`command: |`) would be split into separate commands there.
        if "\n" in (c.get("command") or "").strip():
            raise SelectError("ci-select.yml: contracts[%d].command must be one line (join steps with &&)" % n)
    for n, h in enumerate(data.get("entryHubs") or []):
        glob_re(h["glob"])
        if h["kind"] not in ENTRY_HUB_KINDS:
            raise SelectError("ci-select.yml: entryHubs[%d].kind %r is not one of %s"
                              % (n, h["kind"], ", ".join(ENTRY_HUB_KINDS)))
    for n, r in enumerate(data.get("routes") or []):
        if r["framework"] not in ROUTE_FRAMEWORKS:
            raise SelectError("ci-select.yml: routes[%d].framework %r is not one of %s"
                              % (n, r["framework"], ", ".join(sorted(ROUTE_FRAMEWORKS))))
        if (r["framework"] == "map") != bool(r.get("map")):
            raise SelectError("ci-select.yml: routes[%d]: `map` is required with framework map, "
                              "and only there (routes come from the framework's files)" % n)
        for m in r.get("map") or []:
            if "=" not in m or not m.split("=", 1)[1].startswith("/"):
                raise SelectError("ci-select.yml: routes[%d].map entry %r is not '<glob>=/<route>'" % (n, m))
            glob_re(m.split("=", 1)[0])
    if data.get("diffCoverage") is not None:
        _validate_section("diffCoverage", data["diffCoverage"], DIFF_COVERAGE_KEYS, required=())
        for w in data["diffCoverage"].get("waivers") or []:
            parse_waiver(w)
    return data


DB_KEYS = {"migrations": "globs", "models": "globs", "migrationTests": "globs",
           "securityTests": "globs", "shared": "strings", "owner": "string"}
CONTRACT_KEYS = {"name": "string", "snapshot": "string", "command": "string",
                 "backend": "globs", "consumers": "globs", "tests": "globs"}
# textReaders: a test that reads named files as TEXT (another module's source,
# a document) instead of importing them. It runs when a changed file matches
# `reads` - the files it reads - rather than on every pull request as an
# `alwaysRun` entry would. A test that walks the tree belongs in alwaysRun.
TEXT_READER_KEYS = {"test": "string", "reads": "globs"}
ROUTE_KEYS = {"app": "string", "framework": "string", "map": "strings",
              "shell": "globs", "e2e": "globs", "smokeTag": "string"}
DIFF_COVERAGE_KEYS = {"enabled": "bool", "include": "globs", "exclude": "globs",
                      "reports": "globs", "waivers": "strings"}
ROUTE_FRAMEWORKS = {"next-app", "next-pages", "sveltekit", "nuxt", "remix", "tanstack", "map"}
SQL_NAME_RE = re.compile(r"^[A-Za-z_][\w$]*(\.[A-Za-z_][\w$]*)?$")
WAIVER_RE = re.compile(r"^([^|]+)\|([^|]+)\|(\d{4}-\d{2}-\d{2})$")


def parse_waiver(w):
    """`<glob>|<issue>|<YYYY-MM-DD>`: a changed-line coverage waiver that names
    the issue tracking the missing test and the day it stops applying."""
    m = WAIVER_RE.match(w) if isinstance(w, str) else None
    if not m or not re.search(r"(#\d+|/issues/\d+)$", m.group(2).strip()):
        raise SelectError("ci-select.yml: diffCoverage waiver %r is not '<glob>|<issue #N or URL>|<YYYY-MM-DD>'" % (w,))
    glob_re(m.group(1).strip())
    return m.group(1).strip(), m.group(2).strip(), m.group(3)


def _validate_section(name, v, keys, required):
    if not isinstance(v, dict):
        raise SelectError("ci-select.yml: %s must be a mapping" % name)
    unknown = sorted(set(v) - set(keys))
    if unknown:
        raise SelectError("ci-select.yml: unknown key(s) in %s: %s" % (name, ", ".join(unknown)))
    for k in required:
        if not v.get(k):
            raise SelectError("ci-select.yml: %s.%s is required" % (name, k))
    for k, kind in keys.items():
        x = v.get(k)
        if x is None:
            continue
        if kind in ("globs", "strings"):
            if not isinstance(x, list) or not all(isinstance(s, str) and s for s in x):
                raise SelectError("ci-select.yml: %s.%s must be a list of strings" % (name, k))
            if kind == "globs":
                for g in x:
                    glob_re(g)
        elif kind == "string" and (not isinstance(x, str) or not x):
            raise SelectError("ci-select.yml: %s.%s must be a string" % (name, k))
        elif kind == "bool" and not isinstance(x, bool):
            raise SelectError("ci-select.yml: %s.%s must be true or false" % (name, k))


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


_lower_cache = {}
# The three non-ASCII characters `re.I` matches to an ASCII letter that
# str.lower() does not turn into it: dotless i and long s, which lower() leaves
# alone, and dotted capital I, which lower() turns into "i" plus a combining dot
# (so "order_items" spelled with it used to miss the substring test while the
# regex matched - a narrower selection). Found by comparing re.I against this
# fold over every code point; the self-test keeps that comparison.
_LOWER_FOLD = str.maketrans({"\u0130": "i", "\u0131": "i", "\u017f": "s"})


def _fold(text):
    """text lowercased the way `re.I` folds ASCII. str.translate walks the text
    character by character - 16 ms on a 730 KB file, 7 of the 46 s a migration
    selection took (IntegrateIT #45974) - so it runs only on the rare text that
    holds one of the three characters; an ASCII text is checked in one pass."""
    if not text.isascii() and ("\u0130" in text or "\u0131" in text or "\u017f" in text):
        text = text.translate(_LOWER_FOLD)
    return text.lower()


def read_lower(root, rel):
    """read_text, lowercased the way `re.I` folds ASCII: the cheap substring
    test that runs before a case-insensitive word regex."""
    key = (root, rel)
    if key not in _lower_cache:
        _lower_cache[key] = _fold(read_text(root, rel))
    return _lower_cache[key]


class _Word:
    """A case-insensitive whole-word regex that first checks the word occurs
    at all. The leading lookbehind stops `re` from scanning for the literal,
    so on ~18k files the regex alone took two minutes (IntegrateIT#45929);
    a substring miss proves the regex misses, so the result never changes."""
    __slots__ = ("lit", "rx")

    def __init__(self, w):
        self.lit = w.lower() if w.isascii() else None
        self.rx = re.compile(r"(?<![\w$])%s(?![\w$])" % re.escape(w), re.I)

    def search(self, text, low=None):
        if self.lit is not None:
            if low is None:
                low = _fold(text)
            if self.lit not in low:
                return None
        return self.rx.search(text)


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

    def reach(self, starts, depth, cut=None, stops=None):
        """Importers reachable from `starts` within `depth`. `cut` is a pair
        (sources, targets): an edge from a source into a target is not walked.
        A node in `stops` that is not itself a start is reached but not walked
        past (a declared entry hub, #1933)."""
        best = {s: 0 for s in starts}
        dq = deque(starts)
        while dq:
            cur = dq.popleft()
            d = best[cur]
            if stops and cur in stops and cur not in starts:
                continue
            for nxt, w in self.importers.get(cur, ()):
                if cut and cur in cut[0] and nxt in cut[1]:
                    continue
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
#
# The keyword alternation LEADS each pattern and the word boundary in front of it
# is checked in code (_bounded): a leading `\b` stops the regex engine from
# skipping ahead to a keyword's first letter, and on a 18k-file workspace the two
# scans below cost 28 s that way against 7 s this way, with identical results on
# every file (measured 2026-12-20, IntegrateIT #45929).
TS_IMPORT_RE = re.compile(
    r"(?:from|import|require|requireActual|importActual|importMock|requireMock|"
    r"mock|doMock|unmock|createMockFromModule|resolve)\s*\(?\s*"
    r"""(['"`])([^'"`\n\\$]{1,400})\1""")
# `import type X from 'y'`, `import type { X } from 'y'`, `import type * as N
# from 'y'`, `export type { X } from 'y'`, `export type * from 'y'` - the
# statement forms every emitter erases (see --closure above).
TS_TYPE_ONLY_RE = re.compile(
    r"(?:import|export)\s+type\s+(?:\{[^}]*\}|\*(?:\s+as\s+[\w$]+)?|[\w$]+)\s*"
    r"""from\s*(['"`])[^'"`\n]{1,400}\1""")
_TS_REL_LITERAL = re.compile(r"""(['"`])(\.{1,2}/[^'"`\n$]+)\1""")


def _bounded(rx, text):
    """rx's matches that start at a word boundary - what a leading `\\b` gave."""
    for m in rx.finditer(text):
        s = m.start()
        if s and (text[s - 1].isalnum() or text[s - 1] == "_"):
            continue
        yield m


def ts_specifiers(text):
    """(every specifier, the runtime ones): a specifier is type-only when each of
    its imports sits inside an `import type` / `export type` statement."""
    spans = [m.span() for m in _bounded(TS_TYPE_ONLY_RE, text)] if "type" in text else []
    every, runtime = set(), set()
    for m in _bounded(TS_IMPORT_RE, text):
        # A backtick-quoted specifier is legal only as a call argument
        # (import(`x`), require(`x`), vi.mock(`x`)); a static `from` or a
        # side-effect `import` takes ' or " only. Prose in a comment - "the
        # `from`..`to` window" - otherwise read as an import of `..` (the
        # directory's index) and linked a boot file into 569 tests (IntegrateIT
        # #46920; 39 such false edges in its 18.6k TS files).
        if m.group(1) == "`" and "(" not in m.group(0):
            continue
        spec = m.group(2).split("?")[0]
        every.add(spec)
        s = m.start()
        if not spans or not any(a <= s < b for a, b in spans):
            runtime.add(spec)
    return every, runtime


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
        specs, runtime = ts_specifiers(text)
        for spec in specs:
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
# Impact selection (#1886): the aspects an import graph cannot see.
#
#   db         a migration / ORM model change -> the tables and columns it
#              touches -> the code that names them (SQL text, ORM fields).
#   contracts  a committed API contract snapshot (OpenAPI, SDL, proto) is the
#              HTTP edge: equal on base and head -> nothing crosses it; changed
#              -> the consumers of the changed operations.
#   routes     UI files -> the routes whose page modules reach them, read from
#              the framework's file-based routing -> `@route:<path>` E2E specs.
#
# Every adapter widens on anything it cannot prove: an unresolved migration
# statement is the owning package, a changed snapshot it cannot parse is every
# consumer, a UI file no route reaches is `@smoke` on every route.
# ---------------------------------------------------------------------------
def git_show(root, rev, rel):
    """The file at `rev`, or None when it did not exist there. A file that
    existed but cannot be read (a blob a partial clone lacks) raises, so the
    caller widens instead of reading it as empty."""
    if not rev:
        return None
    ls = subprocess.run(["git", "ls-tree", "--name-only", rev, "--", rel], cwd=root,
                        capture_output=True, check=False)
    if ls.returncode != 0:
        raise SelectError("cannot list %s at %s" % (rel, rev))
    if not ls.stdout.strip():
        return None
    p = subprocess.run(["git", "show", "%s:%s" % (rev, rel)], cwd=root,
                       capture_output=True, check=False)
    if p.returncode != 0:
        raise SelectError("cannot read %s at %s: %s" % (rel, rev, p.stderr.decode(errors="replace")[:200]))
    return p.stdout.decode("utf-8", errors="replace")


def changed_lines(root, base_rev, rel):
    """(added line numbers in head, removed line numbers in base) of one file."""
    out = run(["git", "diff", "--no-renames", "-U0", base_rev, "HEAD", "--", rel], root)
    added, removed = set(), set()
    for m in re.finditer(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", out, re.M):
        o, oc, n, nc = int(m.group(1)), int(m.group(2) or 1), int(m.group(3)), int(m.group(4) or 1)
        removed.update(range(o, o + oc))
        added.update(range(n, n + nc))
    return added, removed


# --- DB: SQL migrations -----------------------------------------------------
_SQL_IDENT = r'(?:"[^"]+"|[A-Za-z_][\w$]*)'
_SQL_QNAME = r'(%s(?:\s*\.\s*%s)?)' % (_SQL_IDENT, _SQL_IDENT)
SQL_IGNORED = re.compile(
    r"^(begin|commit|end|rollback|start\s+transaction|set\s|reset\s|savepoint\s|release\s|"
    r"analyze\b|vacuum\b|comment\s+on\s)", re.I)


def sql_name(q):
    """`public."Users"` -> `Users`; `public.users` -> `users` (schema dropped)."""
    last = re.split(r"\s*\.\s*", q.strip())[-1]
    return last[1:-1] if last.startswith('"') else last.lower()


def sql_statements(text):
    """Split on `;` outside quotes and comments. A dollar-quoted body is kept
    whole and marked, since what runs inside it is opaque here."""
    return [(s, d) for s, d, _ in sql_statements_with_bodies(text)]


def sql_statements_with_bodies(text):
    """sql_statements, plus each statement's dollar-quoted bodies as written
    (a function's source, read by sql_function_objects)."""
    stmts, cur, i, n = [], [], 0, len(text)
    dollar, bodies = False, []
    while i < n:
        c = text[i]
        if text.startswith("--", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
            continue
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = n if j < 0 else j + 2
            cur.append(" ")
            continue
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'" and text.startswith("''", j):
                    j += 2
                    continue
                if text[j] == "'":
                    break
                j += 1
            cur.append("''")
            i = j + 1
            continue
        if c == '"':
            j = text.find('"', i + 1)
            j = n - 1 if j < 0 else j
            cur.append(text[i:j + 1])
            i = j + 1
            continue
        m = re.match(r"\$([A-Za-z_]\w*)?\$", text[i:i + 64]) if c == "$" else None
        if m:
            tag = m.group(0)
            j = text.find(tag, i + len(tag))
            bodies.append(text[i + len(tag):] if j < 0 else text[i + len(tag):j])
            i = n if j < 0 else j + len(tag)
            cur.append(" $body$ ")
            dollar = True
            continue
        if c == ";":
            s = " ".join("".join(cur).split())
            if s:
                stmts.append((s, dollar, bodies))
            cur, dollar, bodies = [], False, []
            i += 1
            continue
        cur.append(c)
        i += 1
    s = " ".join("".join(cur).split())
    if s:
        stmts.append((s, dollar, bodies))
    return stmts


def _split_top(s):
    out, depth, cur = [], 0, []
    for ch in s:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            out.append("".join(cur).strip())
            cur = []
        else:
            cur.append(ch)
    if "".join(cur).strip():
        out.append("".join(cur).strip())
    return out


def _paren_idents(s):
    """Plain column names inside an index / constraint column list."""
    names = []
    for part in _split_top(s):
        m = re.match(r"\s*(%s)\s*(?:asc|desc|nulls\s+\w+|\w+_ops|collate\s+\S+|\s)*$" % _SQL_IDENT, part, re.I)
        if not m:
            return None
        names.append(sql_name(m.group(1)))
    return names


# A function or procedure body (#45747 in the first consumer: three migrations
# that replaced one trigger function each ran a whole package, ~3,500 s of test
# time where ~450 s reached the change). What can observe a changed body: code
# that calls it by name, readers of the tables the body reads or writes, and -
# for a trigger function - every writer and reader of the table its trigger is
# on. A body that builds SQL at run time (EXECUTE) names no table: unresolved.
_FN_DEF = re.compile(r"create\s+(?:or\s+replace\s+)?(?:function|procedure)\s+%s\s*\(" % _SQL_QNAME, re.I)
_FN_TABLE = re.compile(r"\b(?:from|join|into|update|table)\s+(?:only\s+)?(?:if\s+(?:not\s+)?exists\s+)?%s(\s*\()?" % _SQL_QNAME, re.I)
# Words a body puts where a table goes that are not one (a lock clause, a
# set-returning call is filtered by its `(`); a bogus name only widens anyway.
_FN_NOT_TABLES = {"skip", "nowait", "of", "set", "only", "lateral", "new", "old", "strict", "select", "values"}
_FN_DYNAMIC = re.compile(r"\bexecute\b(?!\s+(?:function|procedure)\b)", re.I)
TRIGGER_FN = "\0trigger-function"


def sql_function_objects(stmt, bodies):
    """-> (objects, unresolved-reason) for CREATE FUNCTION / PROCEDURE, or None
    when stmt defines neither. A trigger function adds (TRIGGER_FN, name): the
    table its trigger is on is found in the migrations (db_reach)."""
    m = _FN_DEF.match(stmt)
    if not m:
        return None
    name = sql_name(m.group(1))
    body = "\n".join(bodies)
    if not body.strip():
        return set(), "a function body that is not dollar-quoted"
    if _FN_DYNAMIC.search(body):
        return set(), "a function that runs dynamic SQL (EXECUTE)"
    objs = {(name, "*")}
    for t in _FN_TABLE.finditer(body):
        if t.group(2) or sql_name(t.group(1)) in _FN_NOT_TABLES:
            continue
        objs.add((sql_name(t.group(1)), "*"))
    if re.search(r"\breturns\s+(?:event_)?trigger\b", stmt, re.I):
        objs.add((TRIGGER_FN, name))
    return objs, None


_TRIGGER_DEF = re.compile(
    r"create\s+(?:or\s+replace\s+)?(?:constraint\s+)?trigger\s+%s\s+.*?\bon\s+%s\b.*?"
    r"\bexecute\s+(?:function|procedure)\s+%s" % (_SQL_IDENT, _SQL_QNAME, _SQL_QNAME), re.I)


def trigger_tables(text, fn_name):
    """Tables a migration attaches a trigger running fn_name to."""
    return {sql_name(m.group(1)) for s, _ in sql_statements(text)
            for m in [_TRIGGER_DEF.match(s)] if m and sql_name(m.group(2)) == fn_name}


# Role, schema and sequence DDL, and privileges on anything but a table, touch
# no table (#1904: a migration that made a role in a `DO` block and granted
# EXECUTE on its function ran its owner package whole, ~2,900 tests). They name
# no table to narrow the security tests by, so they select every one of them.
# What can drop or rename a table (DROP SCHEMA, ALTER SCHEMA … RENAME, DROP
# OWNED, DROP SEQUENCE) is not here: it stays unresolved.
_NO_TABLE_DDL = re.compile(
    r"(?:create|alter|drop)\s+(?:role|user|group)\b|reassign\s+owned\b|"
    r"create\s+schema\s+(?:if\s+not\s+exists\s+)?{i}(?:\s+authorization\s+{i})?$|"
    r"create\s+schema\s+authorization\s+{i}$|alter\s+schema\s+{i}\s+owner\s+to\s+{i}$|"
    r"(?:create|alter)\s+sequence\b".replace("{i}", _SQL_IDENT), re.I)
_GRANT = re.compile(r"(?:grant|revoke)\s+(?:grant\s+option\s+for\s+)?(.+?)\s+on\s+(.+?)\s+(?:to|from)\s+", re.I)
_GRANT_NO_TABLE = re.compile(
    r"(?:schema|sequence|database|language|type|domain|tablespace|large\s+object|foreign\s+data\s+wrapper|"
    r"foreign\s+server|all\s+(?:functions|procedures|routines|sequences)\s+in\s+schema)\b", re.I)
_GRANT_ROUTINES = re.compile(r"(?:function|procedure|routine)\s+(.+)$", re.I)
# `GRANT r1, r2 TO u` / `REVOKE r FROM u`: role membership, no ON clause.
_GRANT_ROLE = re.compile(r"(?:grant|revoke)\s+(?:admin\s+option\s+for\s+)?(?:%s\s*,\s*)*%s\s+(?:to|from)\s+"
                         % (_SQL_IDENT, _SQL_IDENT), re.I)
_DO = re.compile(r"do\s+(?:language\s+(%s)\s+)?\$body\$(?:\s+language\s+(%s))?$" % (_SQL_IDENT, _SQL_IDENT), re.I)

# A `DO` block's body (PL/pgSQL) is read statement by statement (#1904). The
# control words around a statement are stripped, so `IF … THEN CREATE ROLE …`
# and `BEGIN ALTER TABLE …` resolve as the bare statement does. An
# `EXECUTE '<one literal>'` is that literal's statement; any other EXECUTE
# builds SQL at run time and stays unresolved. What is left unparsed (a loop,
# an assignment, a bare call) is unresolved by the statement rules.
_PL_STRIP = re.compile(
    r"^(?:<<\w+>>|begin\b|exception\b(?=\s+when\b)|(?:if|elsif|elseif|when)\b.*?\bthen\b|else\b|"
    r"end\s+(?:if|loop|case)\b|end\b(?:\s+\w+)?\s*$|null\s*$|return\b.*$|raise\b.*$)\s*", re.I | re.S)
_PL_EXECUTE_LITERAL = re.compile(r"\bexecute\s+'((?:[^']|'')*)'\s*(?=;)", re.I)


def sql_objects(text):
    """-> (objects, unresolved, facts). An object is (table, column-or-'*'). A
    '*' column means the statement reaches every reader and writer of the
    table. facts: `read`, the statements resolved (one that touches no table
    included), and `privileges`, true when a role, a routine or a non-table
    privilege changed - nothing to narrow the security tests by."""
    st = {"objs": set(), "unresolved": [], "read": 0, "privileges": False}
    for stmt, dollar, bodies in sql_statements_with_bodies(text):
        _sql_statement(stmt, dollar, bodies, st)
    return st["objs"], st["unresolved"], {"read": st["read"], "privileges": st["privileges"]}


def _sql_statement(stmt, dollar, bodies, st):
    if SQL_IGNORED.match(stmt):
        return
    before = len(st["unresolved"])
    _sql_one(stmt, dollar, bodies, st)
    if len(st["unresolved"]) == before:
        st["read"] += 1


def _do_body(body, st):
    """A DO block's statements, read into st like a migration's."""
    body = _PL_EXECUTE_LITERAL.sub(lambda m: m.group(1).replace("''", "'"), body)
    in_decl = False
    for s, dollar, bodies in sql_statements_with_bodies(body):
        if re.match(r"declare\b", s, re.I):
            in_decl, s = True, s[len("declare"):]
        if in_decl:
            m = re.search(r"\bbegin\b", s, re.I)
            if not m:
                continue   # a variable declaration
            in_decl, s = False, s[m.end():]
        s = s.strip()
        while True:
            s2 = _PL_STRIP.sub("", s, count=1).strip()
            if s2 == s:
                break
            s = s2
        if not s:
            continue
        if _FN_DYNAMIC.search(s):
            st["unresolved"].append("a DO block that runs dynamic SQL (EXECUTE): %s" % s[:100])
            continue
        _sql_statement(re.sub(r"^perform\b", "select", s, flags=re.I), dollar, bodies, st)


def _routine_names(s):
    names = [re.match(r"\s*" + _SQL_QNAME, q) for q in _split_top(s)]
    return [sql_name(q.group(1)) for q in names] if all(names) else None


def _sql_one(stmt, dollar, bodies, st):
    objs, unresolved = st["objs"], st["unresolved"]
    fn = sql_function_objects(stmt, bodies)
    if fn is not None:
        got, why = fn
        if why:
            unresolved.append("%s: %s" % (why, stmt[:100]))
        else:
            objs |= got
        return
    m = _DO.match(stmt)
    if m:
        lang = sql_name(m.group(1) or m.group(2) or "plpgsql")
        if lang != "plpgsql" or len(bodies) != 1:
            unresolved.append("a DO block in %s: %s" % (lang, stmt[:100]))
        else:
            _do_body(bodies[0], st)
        return
    m = _TRIGGER_DEF.match(stmt)
    if m and not dollar:
        objs.update({(sql_name(m.group(1)), "*"), (sql_name(m.group(2)), "*")})
        return
    m = re.match(r"drop\s+trigger\s+(?:if\s+exists\s+)?%s\s+on\s+%s" % (_SQL_IDENT, _SQL_QNAME), stmt, re.I)
    if m:
        objs.add((sql_name(m.group(1)), "*"))
        return
    m = re.match(r"drop\s+(?:function|procedure|routine)\s+(?:if\s+exists\s+)?(.+?)(?:\s+(?:cascade|restrict))?$",
                 stmt, re.I)
    names = _routine_names(m.group(1)) if m else None
    if names:
        objs.update((n, "*") for n in names)
        return
    m = re.match(r"alter\s+(?:function|procedure|routine)\s+%s\s*\(" % _SQL_QNAME, stmt, re.I)
    if m:
        # Owner, SECURITY DEFINER, search_path, a rename: whoever calls it.
        objs.add((sql_name(m.group(1)), "*"))
        st["privileges"] = True
        return
    if dollar:
        unresolved.append(stmt[:120])
        return
    if _NO_TABLE_DDL.match(stmt):
        st["privileges"] = True
        return
    g = _GRANT.match(stmt)
    if g and _GRANT_NO_TABLE.match(g.group(2)):
        st["privileges"] = True
        return
    r = _GRANT_ROUTINES.match(g.group(2)) if g else None
    names = _routine_names(r.group(1)) if r else None
    if names:
        objs.update((n, "*") for n in names)
        st["privileges"] = True
        return
    if not g and _GRANT_ROLE.match(stmt):
        st["privileges"] = True
        return
    low = stmt.lower()
    m = re.match(r"create\s+(?:(?:global\s+|local\s+)?(?:temp|temporary|unlogged)\s+)?table\s+"
                 r"(?:if\s+not\s+exists\s+)?" + _SQL_QNAME + r"(.*)$", stmt, re.I)
    if m:
        objs.add((sql_name(m.group(1)), "*"))
        parent = re.search(r"\bpartition\s+of\s+" + _SQL_QNAME, m.group(2), re.I)
        if parent:
            objs.add((sql_name(parent.group(1)), "*"))
        return
    m = re.match(r"drop\s+table\s+(?:if\s+exists\s+)?(.+?)(?:\s+(?:cascade|restrict))?$", stmt, re.I)
    if m:
        for q in m.group(1).split(","):
            objs.add((sql_name(q), "*"))
        return
    m = re.match(r"(?:truncate\s+(?:table\s+)?(?:only\s+)?|delete\s+from\s+(?:only\s+)?|"
                 r"update\s+(?:only\s+)?|insert\s+into\s+)" + _SQL_QNAME, stmt, re.I)
    if m:
        objs.add((sql_name(m.group(1)), "*"))
        return
    m = re.match(r"create\s+(?:unique\s+)?index\s+(?:concurrently\s+)?(?:if\s+not\s+exists\s+)?"
                 r"(?:%s\s+)?on\s+(?:only\s+)?%s\s*(?:using\s+\w+\s*)?\((.*)\)(.*)$" % (_SQL_QNAME, _SQL_QNAME),
                 stmt, re.I)
    if m:
        table = sql_name(m.group(2))
        cols = _paren_idents(m.group(3))
        if cols is None:
            objs.add((table, "*"))   # an expression index: every column it might read
        else:
            objs.update((table, c) for c in cols)
        return
    m = re.match(r"(?:create|alter|drop)\s+policy\s+(?:if\s+exists\s+)?%s\s+on\s+%s" % (_SQL_IDENT, _SQL_QNAME),
                 stmt, re.I)
    if m:
        objs.add((sql_name(m.group(1)), "*"))
        return
    if g and not re.match(r"all\s+", g.group(2), re.I):
        # A table privilege (`ON [TABLE] a, b`, columns in the privilege list).
        for q in re.sub(r"^table\s+", "", g.group(2), flags=re.I).split(","):
            objs.add((sql_name(q), "*"))
        return
    m = re.match(r"alter\s+table\s+(?:if\s+exists\s+)?(?:only\s+)?" + _SQL_QNAME + r"\s+(.*)$", stmt, re.I)
    if m:
        table = sql_name(m.group(1))
        got = alter_actions(table, m.group(2))
        if got is None:
            unresolved.append(stmt[:120])
        else:
            objs.update(got)
        return
    if re.match(r"select\s+set_config\b|select\s+pg_advisory", low):
        return
    unresolved.append(stmt[:120])


def alter_actions(table, actions):
    out = set()
    for act in _split_top(actions):
        a = act.strip()
        m = re.match(r"add\s+(?:column\s+)?(?:if\s+not\s+exists\s+)?(%s)\s+(.*)$" % _SQL_IDENT, a, re.I)
        if m and m.group(1).lower() not in ("constraint", "primary", "unique", "check", "foreign", "exclude"):
            rest = m.group(2).lower()
            # NOT NULL without a default breaks every INSERT that omits it:
            # every writer of the table is reached, not only the column's.
            if re.search(r"\bnot\s+null\b", rest) and not re.search(r"\bdefault\b|\bgenerated\b", rest):
                out.add((table, "*"))
            out.add((table, sql_name(m.group(1))))
            continue
        m = re.match(r"(?:drop|alter)\s+(?:column\s+)?(?:if\s+exists\s+)?(%s)" % _SQL_IDENT, a, re.I)
        if m and m.group(1).lower() not in ("constraint",):
            out.add((table, sql_name(m.group(1))))
            # SET NOT NULL / DROP DEFAULT break every INSERT that omits it.
            if re.search(r"\bset\s+not\s+null\b|\bdrop\s+default\b", a, re.I):
                out.add((table, "*"))
            continue
        m = re.match(r"rename\s+(?:column\s+)?(%s)\s+to\s+(%s)$" % (_SQL_IDENT, _SQL_IDENT), a, re.I)
        if m and m.group(1).lower() not in ("constraint",):
            out.update({(table, sql_name(m.group(1))), (table, sql_name(m.group(2)))})
            continue
        m = re.match(r"rename\s+to\s+(%s)$" % _SQL_IDENT, a, re.I)
        if m:
            out.update({(table, "*"), (sql_name(m.group(1)), "*")})
            continue
        m = re.match(r"add\s+(?:constraint\s+%s\s+)?(?:unique|primary\s+key)\s*(?:nulls\s+(?:not\s+)?distinct\s*)?\((.*?)\)" % _SQL_IDENT,
                     a, re.I)
        if m:
            cols = _paren_idents(m.group(1))
            out.update({(table, c) for c in cols} if cols else {(table, "*")})
            continue
        m = re.match(r"add\s+(?:constraint\s+%s\s+)?foreign\s+key\s*\((.*?)\)\s*references\s+%s" % (_SQL_IDENT, _SQL_QNAME),
                     a, re.I)
        if m:
            cols = _paren_idents(m.group(1))
            out.update({(table, c) for c in cols} if cols else {(table, "*")})
            out.add((sql_name(m.group(2)), "*"))   # deletes on the referenced table now fail
            continue
        if re.match(r"(add\s+(constraint\s|check\b|exclude\b)|drop\s+constraint\b|validate\s+constraint\b|"
                    r"rename\s+constraint\b|(enable|disable|force|no\s+force)\s+row\s+level\s+security\b|"
                    r"(enable|disable)\s+trigger\b|replica\s+identity\b)", a, re.I):
            out.add((table, "*"))
            continue
        if re.match(r"owner\s+to\b|set\s*\(|reset\s*\(|set\s+tablespace\b", a, re.I):
            continue
        return None
    return out


# --- DB: ORM models (Drizzle-style `*Table('name', {...})`, Prisma, SQLAlchemy)
DRIZZLE_TABLE_RE = re.compile(r"""(?:const|let|var)\s+(\w+)\s*(?::[^=]+)?=\s*(?:[\w.]+\.)?\w*[Tt]able\s*\(\s*['"`]([\w.]+)['"`]""")
DRIZZLE_COL_RE = re.compile(r"""^\s*(\w+)\s*:\s*[\w.]+\s*\(\s*(?:['"`](\w+)['"`])?""")
PRISMA_MODEL_RE = re.compile(r"^\s*model\s+(\w+)\s*\{")
PRISMA_FIELD_RE = re.compile(r"""^\s*(\w+)\s+[\w\[\]?]+(?:.*?@map\(\s*"(\w+)"\s*\))?""")
SQLA_CLASS_RE = re.compile(r"^class\s+(\w+)\s*\(")
SQLA_TABLE_RE = re.compile(r"""^\s+__tablename__\s*=\s*['"](\w+)['"]""")
SQLA_COL_RE = re.compile(r"""^\s+(\w+)\s*(?::\s*[^=]+)?=\s*(?:\w+\.)?(?:mapped_column|Column)\(\s*(?:['"](\w+)['"])?""")
_BORING_LINE = re.compile(r"""^\s*(|//.*|#.*|/\*.*|\*.*|import\s.*|from\s.*import.*|export\s+\{.*\}\s*(from\s.*)?;?|[)\]}]*[,;]?)\s*$""")


def snake(s):
    return re.sub(r"(?<=[a-z0-9])([A-Z])", r"_\1", s).lower()


def model_spans(text):
    """-> [(start, end, table, orm_name, {line: column-or-None})], 1-based."""
    lines = text.splitlines()
    spans = []
    i = 0
    while i < len(lines):
        line = lines[i]
        m = DRIZZLE_TABLE_RE.search(line)
        if m:
            depth, j, started = 0, i, False
            while j < len(lines):
                for ch in lines[j][m.start() if j == i else 0:]:
                    if ch in "([{":
                        depth += 1
                        started = True
                    elif ch in ")]}":
                        depth -= 1
                if started and depth <= 0:
                    break
                j += 1
            cols = {}
            for k in range(i + 1, min(j, len(lines) - 1) + 1):
                c = DRIZZLE_COL_RE.match(lines[k])
                cols[k + 1] = (c.group(2) or snake(c.group(1)), c.group(1)) if c else None
            spans.append((i + 1, j + 1, m.group(2), m.group(1), cols))
            i = j + 1
            continue
        m = PRISMA_MODEL_RE.match(line)
        if m:
            j = i
            while j < len(lines) and not lines[j].strip().startswith("}"):
                j += 1
            body = lines[i + 1:j]
            mapped = next((re.search(r'@@map\(\s*"(\w+)"', b).group(1) for b in body
                           if re.search(r'@@map\(\s*"(\w+)"', b)), m.group(1))
            cols = {}
            for k in range(i + 1, j):
                c = PRISMA_FIELD_RE.match(lines[k]) if not lines[k].strip().startswith("@@") else None
                cols[k + 1] = (c.group(2) or c.group(1), c.group(1)) if c else None
            spans.append((i + 1, j + 1, mapped, m.group(1)[:1].lower() + m.group(1)[1:], cols))
            i = j + 1
            continue
        m = SQLA_CLASS_RE.match(line)
        if m:
            j = i + 1
            while j < len(lines) and (not lines[j].strip() or lines[j][:1] in " \t"):
                j += 1
            body = range(i + 1, j)
            table = next((SQLA_TABLE_RE.match(lines[k]).group(1) for k in body if SQLA_TABLE_RE.match(lines[k])), None)
            if table:
                cols = {}
                for k in body:
                    c = SQLA_COL_RE.match(lines[k])
                    cols[k + 1] = (c.group(2) or c.group(1), c.group(1)) if c else None
                spans.append((i + 1, j, table, m.group(1), cols))
            i = j
            continue
        i += 1
    return spans


def model_objects(text, line_nos):
    """Changed lines of a model file -> (objects, orm names, unresolved)."""
    objs, names, unresolved = set(), set(), []
    lines = text.splitlines()
    spans = model_spans(text)
    for ln in sorted(line_nos):
        if ln < 1 or ln > len(lines):
            continue
        span = next((s for s in spans if s[0] <= ln <= s[1]), None)
        if span is None:
            if not _BORING_LINE.match(lines[ln - 1]):
                unresolved.append("line %d: %s" % (ln, lines[ln - 1].strip()[:80]))
            continue
        start, _, table, orm, cols = span
        names.add((table, orm))
        col = cols.get(ln)
        if col:
            objs.add((table, col[0]))
            names.add(((table, col[0]), col[1]))
        elif _BORING_LINE.match(lines[ln - 1]) and ln != start:
            continue
        else:
            objs.add((table, "*"))
    return objs, names, unresolved


WILDCARD_READ_RE = re.compile(
    r"select\s+\*|\.\*\s+from|returning\s+\*|\.select\(\s*\)|\.returning\(\s*\)|"
    r"insert\s+into\s+[\w.\"]+\s+(?:values|select)\b|"
    # whole-row ORM reads: Prisma find* without `select`, Drizzle relational
    # queries, SQLAlchemy select(Model) / query(Model) / get(Model, ...)
    r"\.find(?:Many|First|Unique)(?:OrThrow)?\(\s*(?:\)|\{(?![^}]*\bselect\b))|"
    r"\bquery\.\w+\.find|(?-i:\b(?:select|query|get)\(\s*[A-Z]\w*\s*[,)])", re.I)


def db_reach(root, files, changed_db, config, base_rev, res, is_test):
    """-> dict with objects, references (files naming them), tests, unresolved,
    shared, whole_pkgs."""
    db = config["db"]
    out = {"objects": [], "references": [], "migration_tests": [], "security_tests": [],
           "unresolved": [], "shared": [], "whole_packages": [], "privileges": False}
    objs, orm_names = set(), set()
    privileges = False
    for c in changed_db:
        is_model = matches_any(c, db.get("models") or []) and not matches_any(c, db["migrations"])
        text = read_text(root, c) if os.path.isfile(os.path.join(root, c)) else None
        if text is None:
            out["unresolved"].append("%s: deleted" % c)
            continue
        if is_model or not c.endswith(".sql"):
            if not base_rev:
                out["unresolved"].append("%s: an ORM model change needs --base to read its changed lines" % c)
                continue
            added, removed = changed_lines(root, base_rev, c)
            o1, n1, u1 = model_objects(text, added)
            old = git_show(root, base_rev, c) or ""
            o2, n2, u2 = model_objects(old, removed)
            objs |= o1 | o2
            orm_names |= n1 | n2
            out["unresolved"] += ["%s %s" % (c, u) for u in u1 + u2]
            if not (o1 | o2) and not (u1 + u2) and (added or removed):
                pass   # comments, imports, blank lines only
            continue
        o, u, facts = sql_objects(text)
        objs |= o
        privileges = privileges or facts["privileges"]
        out["unresolved"] += ["%s: %s" % (c, s) for s in u]
        if not o and not u and not facts["read"]:
            out["unresolved"].append("%s: no statement read" % c)
    # A trigger function's table: where the migrations attach it. Attached
    # nowhere they show is unresolved, never "no table".
    for key in sorted(o for o in objs if o[0] == TRIGGER_FN):
        objs.discard(key)
        found = set()
        for mf in files:
            if mf.endswith(".sql") and matches_any(mf, db["migrations"]):
                found |= trigger_tables(read_text(root, mf), key[1])
        if found:
            objs.update((t, "*") for t in found)
        else:
            out["unresolved"].append("trigger function %s: no migration attaches it to a table" % key[1])
    shared = {t.split(".")[-1].lower() for t in db.get("shared") or []}
    tables = {t for t, _ in objs}
    out["shared"] = sorted(t for t in tables if t.lower() in shared)
    out["objects"] = [{"table": t, "column": col} for t, col in sorted(objs)]
    if out["unresolved"] or out["shared"]:
        owner = db.get("owner")
        if owner is None:
            owners = {res.package_of(c) if res else None for c in changed_db}
            if None in owners or "" in owners:
                raise SelectError("db: %s, and no package owns %s (declare db.owner)"
                                  % ("unresolved: " + out["unresolved"][0] if out["unresolved"]
                                     else "shared table " + out["shared"][0],
                                     ", ".join(sorted(changed_db))[:200]))
            out["whole_packages"] = sorted(owners)
        else:
            out["whole_packages"] = [owner]

    # Code that names a touched table (SQL text, ORM identifier), narrowed to a
    # touched column unless the statement reached the whole table or the code
    # reads every column (`SELECT *`, `.select()`, an INSERT without a list).
    orm_tables = {}
    orm_cols = {}
    # The ORM identifiers of every declared model, not only the changed lines:
    # a migration-only change on `order_items` reaches code that says
    # `orderItems` through an unchanged model.
    for mf in files:
        if matches_any(mf, db.get("models") or []):
            for _, _, table, orm, cols in model_spans(read_text(root, mf)):
                orm_names.add((table, orm))
                for col in cols.values():
                    if col:
                        orm_names.add(((table, col[0]), col[1]))
    for key, name in orm_names:
        if isinstance(key, tuple):
            orm_cols.setdefault(key, set()).add(name)
        else:
            orm_tables.setdefault(key, set()).add(name)
    db_globs = db["migrations"] + (db.get("models") or [])
    candidates = [f for f in files if f.endswith(LINT_EXTS + (".sql",)) and not matches_any(f, db_globs)]
    refs = set()
    def word(w):
        # SQL identifiers are case-insensitive; a wider match only widens.
        return _Word(w)

    def camel(n):
        return re.sub(r"_(\w)", lambda m: m.group(1).upper(), n)
    by_table = {}
    for t, col in objs:
        by_table.setdefault(t, set()).add(col)
    for t, cols in by_table.items():
        t_res = [word(t), word(camel(t))] + [word(n) for n in orm_tables.get(t, ())]
        col_res = []
        for col in cols - {"*"}:
            col_res.append(word(col))
            col_res += [word(n) for n in orm_cols.get((t, col), ())]
            if "_" in col:
                col_res.append(word(camel(col)))
        whole = "*" in cols or t in out["shared"]
        for f in candidates:
            text = read_text(root, f)
            low = read_lower(root, f)
            if not any(r.search(text, low) for r in t_res):
                continue
            if whole or any(r.search(text, low) for r in col_res) or WILDCARD_READ_RE.search(text):
                refs.add(f)
    out["references"] = sorted(refs)
    if objs or out["unresolved"] or privileges:
        out["migration_tests"] = sorted(f for f in files if matches_any(f, db.get("migrationTests") or []))
    sec = [f for f in files if matches_any(f, db.get("securityTests") or [])]
    out["privileges"] = privileges
    if out["unresolved"] or privileges:
        # A statement nothing resolved may be schema-wide (GRANT ... ON ALL
        # TABLES, a policy function), and a role or a routine privilege names
        # no table to narrow by: every tenant/RLS/authorization test.
        out["security_tests"] = sorted(sec)
    else:
        out["security_tests"] = sorted(f for f in sec if any(
            word(n).search(read_text(root, f), read_lower(root, f)) for t in tables for n in {t, camel(t)} | orm_tables.get(t, set())))
    return out


# --- Contracts ----------------------------------------------------------------
HTTP_METHODS = ("get", "put", "post", "delete", "options", "head", "patch", "trace")


def load_doc(text, rel):
    if rel.endswith(".json"):
        return json.loads(text)
    if rel.endswith((".yaml", ".yml")):
        import yaml  # noqa: PLC0415 - an absent PyYAML is an error, and an error widens
        return yaml.safe_load(text)
    raise ValueError("not a JSON or YAML document")


def _refs(node, acc):
    if isinstance(node, dict):
        for k, v in node.items():
            if k == "$ref" and isinstance(v, str) and v.startswith("#/"):
                acc.add(v)
            else:
                _refs(v, acc)
    elif isinstance(node, list):
        for x in node:
            _refs(x, acc)
    return acc


def _pointer(doc, ref):
    cur = doc
    for part in ref[2:].split("/"):
        part = part.replace("~1", "/").replace("~0", "~")
        if not isinstance(cur, dict) or part not in cur:
            return None
        cur = cur[part]
    return cur


def openapi_ops(doc):
    """{(METHOD, path): (operationId, signature)}; the signature folds in every
    component the operation reaches through $ref, transitively."""
    if not isinstance(doc, dict) or not isinstance(doc.get("paths"), dict):
        raise ValueError("no `paths` mapping")
    ops = {}
    for path, item in doc["paths"].items():
        if not isinstance(item, dict):
            continue
        shared = item.get("parameters")
        for meth in HTTP_METHODS:
            op = item.get(meth)
            if not isinstance(op, dict):
                continue
            seen, todo = set(), _refs([op, shared], set())
            while todo:
                r = todo.pop()
                if r in seen:
                    continue
                seen.add(r)
                todo |= _refs(_pointer(doc, r), set()) - seen
            sig = json.dumps([op, shared, {r: _pointer(doc, r) for r in sorted(seen)},
                              doc.get("security"), doc.get("servers")], sort_keys=True)
            ops[(meth.upper(), path)] = (op.get("operationId"), sig)
    return ops


def outside_ops(doc):
    """Everything an operation's signature does not fold in, minus prose."""
    if not isinstance(doc, dict):
        return doc
    rest = {k: v for k, v in doc.items() if k not in ("paths", "info", "tags", "externalDocs")}
    comps = dict(rest.get("components") or {})
    comps.pop("schemas", None)
    comps.pop("parameters", None)
    comps.pop("responses", None)
    comps.pop("requestBodies", None)
    rest["components"] = comps
    rest.pop("definitions", None)
    return rest


def contract_change(root, contract, base_rev):
    """-> ("equal"|"ops"|"all", [ {method, path, operationId} ], reason)."""
    snap = contract["snapshot"]
    head = read_text(root, snap) if os.path.isfile(os.path.join(root, snap)) else None
    base = git_show(root, base_rev, snap)
    if head is None:
        return "all", [], "snapshot %s is missing on the head" % snap
    if base is None:
        return "all", [], ("no base revision to compare %s with" % snap if not base_rev
                           else "snapshot %s is new" % snap)
    if head == base:
        return "equal", [], "snapshot %s unchanged" % snap
    try:
        da, db_ = load_doc(base, snap), load_doc(head, snap)
        a, b = openapi_ops(da), openapi_ops(db_)
    except Exception as exc:  # SDL, proto, or an unreadable document: every consumer
        return "all", [], "snapshot %s changed and cannot be compared per operation (%s)" % (snap, exc)
    if json.dumps(outside_ops(da), sort_keys=True) != json.dumps(outside_ops(db_), sort_keys=True):
        # security schemes, servers, basePath, consumes...: every operation
        return "all", [], "snapshot %s changed outside the operations (security, servers, base path)" % snap
    changed = []
    for key in sorted(set(a) | set(b)):
        if a.get(key, (None, None))[1] != b.get(key, (None, None))[1]:
            op_id = (b.get(key) or a.get(key))[0]
            changed.append({"method": key[0], "path": key[1], "operationId": op_id})
    if not changed:
        return "equal", [], "snapshot %s changed outside every operation" % snap
    return "ops", changed, "snapshot %s: %d operation(s) changed" % (snap, len(changed))


def op_consumers(root, files, contract, ops):
    """-> (consumer files naming a changed operation, operations nothing could
    look for). An operation is named by its operationId as a word, or by its
    path: the whole path when it has no parameter, else the literal prefix
    before the first one (a client concatenates the rest). An operation with
    neither - no operationId and a path that starts with a parameter - cannot
    be found, and the caller widens to every consumer."""
    per_op, blind = [], []
    for op in ops:
        pats = []
        if op.get("operationId"):
            pats.append(re.compile(r"(?<![\w$])%s(?![\w$])" % re.escape(op["operationId"])))
        pieces = re.split(r"\{[^}]*\}", op["path"])
        if len(pieces) == 1 and len(op["path"].strip("/")) >= 2:
            pats.append(re.compile(re.escape(op["path"]) + r"(?=['\"`?/\s]|$)"))
        elif len(pieces) > 1 and len(pieces[0].strip("/")) >= 2:
            pats.append(re.compile(re.escape(pieces[0])))
        if not pats:
            blind.append("%s %s" % (op["method"], op["path"]))
        per_op.append(pats)
    out = []
    for f in files:
        if matches_any(f, contract["consumers"]) and f.endswith(TS_EXTS + PY_EXTS + GO_EXTS + (".vue", ".svelte")):
            text = read_text(root, f)
            if any(p.search(text) for pats in per_op for p in pats):
                out.append(f)
    return out, blind


# --- Routes ---------------------------------------------------------------------
PAGE_EXTS = TS_EXTS + (".vue", ".svelte", ".mdx")
UI_ASSET_EXTS = (".css", ".scss", ".sass", ".less", ".html")


def _seg(s, fw):
    if (s.startswith("(") and s.endswith(")")) or s.startswith("@"):
        return None                                   # route groups, parallel slots
    if fw in ("remix", "tanstack"):
        if s.startswith("_") and s not in ("_index",):
            return None                               # pathless layout
        s = s.rstrip("_")
        if s == "$":
            return "*"
        if s.startswith("$"):
            return ":" + s[1:]
        return s.replace("[.]", ".")
    m = re.fullmatch(r"\[\[?\.\.\.(\w+)\]?\]", s)
    if m:
        return "*"
    m = re.fullmatch(r"\[\[(\w+)\]\]", s)
    if m:
        return ":" + m.group(1) + "?"
    m = re.fullmatch(r"\[(\w+)\]", s)
    if m:
        return ":" + m.group(1)
    return s


def _route(segs, fw):
    out = [x for x in (_seg(s, fw) for s in segs) if x not in (None, "", "index", "_index")]
    return "/" + "/".join(out)


def derive_routes(app, fw, app_files, route_map):
    """-> (pages {file: route}, layouts {file: route-prefix}, shell set).
    A layout reaches every route under its prefix; a shell file every route."""
    pages, layouts, shell = {}, {}, set()

    def rel(f):
        return f[len(app) + 1:] if app else f

    for f in app_files:
        r = rel(f)
        stem, ext = os.path.splitext(r)
        if ext not in PAGE_EXTS:
            continue
        parts = stem.split("/")
        if fw == "next-app":
            base = 1 if parts[0] == "app" else 2 if parts[:2] == ["src", "app"] else 0
            if not base:
                continue
            dirs, name = parts[base:-1], parts[-1]
            if name == "page":
                pages[f] = _route(dirs, fw)
            elif name in ("layout", "template", "loading", "error", "not-found", "default"):
                (shell.add(f) if not dirs or all(_seg(d, fw) is None for d in dirs)
                 else layouts.__setitem__(f, _route(dirs, fw)))
            elif name in ("global-error",):
                shell.add(f)
        elif fw == "next-pages":
            base = 1 if parts[0] == "pages" else 2 if parts[:2] == ["src", "pages"] else 0
            if not base or (len(parts) > base and parts[base] == "api"):
                continue
            segs = parts[base:]
            if segs[-1] in ("_app", "_document", "_error", "_middleware"):
                shell.add(f)
            else:
                pages[f] = _route(segs, fw)
        elif fw == "sveltekit":
            if parts[:2] != ["src", "routes"]:
                if parts[0] == "src" and len(parts) == 2 and parts[1].startswith(("app", "hooks")):
                    shell.add(f)
                continue
            dirs, name = parts[2:-1], parts[-1]
            if name.startswith("+page"):
                pages[f] = _route(dirs, fw)
            elif name.startswith(("+layout", "+error")):
                (shell.add(f) if all(_seg(d, fw) is None for d in dirs)
                 else layouts.__setitem__(f, _route(dirs, fw)))
        elif fw == "nuxt":
            base = 1 if parts[0] == "pages" else 2 if parts[:2] == ["app", "pages"] else 0
            if parts[-1] in ("app", "error") and len(parts) <= 2 or (
                    parts[0] in ("layouts", "middleware") or parts[:2] in (["app", "layouts"], ["app", "middleware"])):
                shell.add(f)
                continue
            if base:
                pages[f] = _route(parts[base:], fw)
        elif fw in ("remix", "tanstack"):
            if fw == "remix" and stem in ("app/root",) or fw == "tanstack" and parts[-1] == "__root":
                shell.add(f)
                continue
            base = (2 if parts[:2] == ["app", "routes"] else 0) if fw == "remix" else \
                (2 if parts[:2] == ["src", "routes"] else 1 if parts[0] == "routes" else 0)
            if not base:
                continue
            segs = parts[base:]
            if segs[-1] == "route":
                segs = segs[:-1]
            flat = []
            for s in segs:
                flat += re.split(r"(?<!\[)\.(?![^\[]*\])", s)
            route = _route(flat, fw)
            # A route module renders its children through an outlet: it is the
            # page of its own path and the layout of everything under it.
            pages[f] = route
            layouts[f] = route
        elif fw == "map":
            for entry in route_map:
                g, route = entry.split("=", 1)
                if glob_re(g).match(r):
                    pages[f] = route
                    break
    return pages, layouts, shell


def route_scope(root, files, entries, walk, starts, unknown, changed, is_test, spec_pool=None):
    """-> {"mode", "routes", "specs", "grep", "reason"} for E2E.

    `walk` is the runtime import graph (no type-only edges). A start reaches the
    routes whose page or layout module it reaches; the app shell reaches every
    route (`@smoke`); a UI file that reaches no route, a route with no
    `@route:` spec, or a change whose HTTP reach is unknown (`unknown`) is
    `@smoke` on every route too - never nothing."""
    smoke, routes, specs, all_routes, per_app = list(unknown), set(), set(), set(), []
    multi = {}
    for e in entries:
        app = e["app"].strip("/")
        app_files = [f for f in files if f.startswith(app + "/")]
        pages, layouts, shell = derive_routes(app, e["framework"], app_files, e.get("map") or [])
        shell |= {f for f in app_files if matches_any(f, e.get("shell") or [])}
        # Specs come from every tracked file: `exclude` keeps a file out of the
        # test selection (browser specs run in their own job), never hides
        # the `@route:` tags that say which route a spec covers.
        e2e = {f for f in (spec_pool or files)
               if matches_any(f, e.get("e2e") or []) and not matches_any(f, DEFAULT_EXCLUDE)}
        all_routes |= set(pages.values())
        if e["framework"] == "map":
            # A page two map entries name renders on every one of their routes,
            # and reaches them all.
            pairs = [(glob_re(m.split("=", 1)[0]), m.split("=", 1)[1]) for m in e.get("map") or []]
            for f in pages:
                got = [r for g, r in pairs if g.match(f[len(app) + 1:] if app else f)]
                if len(got) > 1:
                    multi.setdefault(app, {})[f] = got
                    all_routes |= set(got)
        # A declared map names no layouts: any mapped page may render an <Outlet>
        # for the routes under it, so a page reaches its child routes too.
        per_app.append((app, pages, layouts, shell, e2e, e.get("smokeTag") or "@smoke",
                        e["framework"] == "map"))
    e2e_all = set().union(*(x[4] for x in per_app)) if per_app else set()
    specs |= {c for c in changed if c in e2e_all}
    bound = len(walk.importers) + len(starts) + 2
    # A declared map's router imports every page: the edge from a page into
    # the router is that page's route, never the shell. The cut is taken only
    # when it is unambiguous: the one non-test file in the app importing the
    # most of its pages (no tie) is a declared `shell` file, is no page itself,
    # and imports most of the pages. Anything else - a guard rendering login
    # and forbidden, a barrel, a page embedding pages, a router whose imports
    # the graph cannot see - cuts nothing, and the walk stays wide. A page two
    # map entries name reaches every one of its routes, so its router edge is
    # cut like any other; other frameworks are not cut at all.
    route_files, shell_files = set(), set()
    for app, pages, _, shell, _, _, nested in per_app:
        if not nested:
            continue
        cuttable = set(pages)
        hits = Counter(i for _, i in {(p, i) for p in pages for i, _ in walk.importers.get(p, ())
                                      if i.startswith(app + "/") and not is_test(i)})
        top = max(hits.values(), default=0)
        routers = [i for i, n in hits.items() if n == top]
        if (len(routers) == 1 and routers[0] in shell and routers[0] not in pages
                and top >= 2 and top * 2 > len(cuttable)):
            route_files |= cuttable
            shell_files |= set(routers)
    for s in sorted(starts):
        if s in e2e_all or is_test(s):
            continue
        one = walk.reach([s], bound, cut=(route_files, shell_files))
        for app, pages, layouts, shell, e2e, _, nested in per_app:
            inside = [n for n in one if n.startswith(app + "/") and not is_test(n) and n not in e2e]
            if not inside:
                continue
            hit_shell = sorted(n for n in inside if n in shell)
            if hit_shell:
                smoke.append("%s reaches the app shell (%s)" % (s, hit_shell[0]))
                continue
            hit = set()
            app_routes = set(pages.values()) | {r for rs in multi.get(app, {}).values() for r in rs}
            for n in inside:
                if n in pages:
                    for own in multi.get(app, {}).get(n) or [pages[n]]:
                        hit.add(own)
                        if nested:
                            # A splat parent ('/admin/*') renders its descendants.
                            pre = re.sub(r"/?\*$", "", own).rstrip("/")
                            hit |= {r for r in app_routes if r != own and r.startswith(pre + "/")}
                if n in layouts:
                    pre = layouts[n].rstrip("/")
                    hit |= {r for r in pages.values() if r == layouts[n] or r.startswith(pre + "/")}
            if not hit:
                smoke.append("%s reaches no route of %s" % (s, app))
            routes |= hit
    tag_specs = {}
    for f in sorted(e2e_all):
        for m in re.finditer(r"@route:(/[^\s'\"`,)\]]*)", read_text(root, f)):
            tag_specs.setdefault(m.group(1).rstrip("/") or "/", set()).add(f)
    if not smoke:
        for r in sorted(routes):
            got = tag_specs.get(r.rstrip("/") or "/")
            if not got:
                smoke.append("route %s has no @route:%s spec" % (r, r))
            else:
                specs |= got
    if smoke:
        tags = sorted({x[5] for x in per_app}) or ["@smoke"]
        return {"mode": "smoke", "routes": sorted(all_routes), "specs": sorted(specs),
                "grep": "|".join(re.escape(t) for t in tags), "reason": "; ".join(smoke[:5])}
    if not routes and not specs:
        return {"mode": "none", "routes": [], "specs": [], "grep": None,
                "reason": "no UI file is reached and no API operation a page calls changed"}
    grep = "|".join(re.escape("@route:" + r) + r"(?=[\s'\"`,)\]]|$)" for r in sorted(routes)) or None
    return {"mode": "routes", "routes": sorted(routes), "specs": sorted(specs), "grep": grep,
            "reason": "%d route(s) reached%s" % (len(routes), "; changed spec(s) run too" if specs - set().union(*tag_specs.values() or [set()]) else "")}


# ---------------------------------------------------------------------------
# Selection
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Entry hubs (`entryHubs`): a list-shaped file - an action registry, a message
# bundle - that almost everything imports, so its import reach is nearly every
# test, while an edit to it changes a few ENTRIES. Measured on IntegrateIT
# (#46340): moving two registry entries and three message strings kept 2293 of
# 2539 tests of one package and 1335 of 1541 of another. For a declared hub the
# change is read as entry names, and its selection is the tests that name one,
# the hub's declared invariant tests and its own colocated tests - instead of
# the import walk from the hub. Every edit the reader cannot name - an import
# that now points elsewhere, a changed export, a helper, a hunk that is not
# whole entries, a file that does not parse - is today's import walk for that
# file. The reader widens; it never narrows on a guess.
#
#   json-keys   the leaf keys added, removed or whose value changed between
#               the parsed base and head; each counts by its dotted path and
#               by its last segment.
#   ts-entries  the edit, hunk by hunk, must be whole elements of a top-level
#               list (`const X = [ ... ]`) or object map (`const X = { ... }`).
#               An element names itself by an `id`/`name`/`key`/... string
#               property, a bare identifier, a string literal, a map key, or
#               the string first argument of a call (`defineX('a.b', ...)`).
#               A `...spread` element is never a name. Import edits may only
#               drop bindings or add imports of modules the hub did not load
#               before; such a new module's edge into the hub is not walked
#               (all it gives the hub is used on changed lines, which the
#               names cover, and its load runs in every invariant test).
#               Anything else widens.
#   harness     a file with no entries to read - a test route server, a
#               server bootstrap every route test boots through. Its own
#               change is always the import walk.
#
# A declared hub also STOPS the import walk from a changed file it imports
# (#1933): reached from a changed dependency, it is not walked past, and in
# place of every test behind it the selection gains its invariant and own
# tests. Measured on IntegrateIT: one handler change selected 659 admin-api
# tests through the action registry, 26 with the walk stopped there; another
# 691, 76 with the test route server and the server bootstrap declared too.
# A hub with no invariant or own test to run in its place is walked through,
# as before. A changed hub is never a stop for its own walk.
#
# A `ts-entries` hub stops the walk only when the entries the change FEEDS can
# be named (selector 1.7.0): each import of the hub the walk reached is
# followed from its local bindings, through the hub's own helpers, to the list
# elements that use them. Of the tests behind the hub, those that name a fed
# entry - or load, without passing the hub, a file that names one (a constant,
# a shared harness, a caller) - are selected too. Anything else is the import
# walk: a namespace, side-effect, dynamic, type-only or re-exported import, a
# use in an exported declaration or a top-level statement, an entry whose id
# cannot be read, an import that feeds no entry, a hub that does not parse.
#
# Another file's entry list counts as entries of the hub (selector 1.8.0) when
# the hub takes it in as `const X = LIST.map(f)`, every element of LIST shows
# its id, and `f` - and a function LIST is wrapped in - hands each id on. A
# change behind LIST feeds all of LIST's ids, so besides the tests naming one,
# every test runs that reads a hub export computed from the whole list (a scope
# table, the list of ids) or names a hub function that loops over it: those
# check entries they never name. A change to LIST's own file is walked through:
# it can add, drop or re-scope an entry, which the listing of all of them shows.
# Measured on IntegrateIT: three changes behind a 33-action list went
# from 657-671 admin-api tests to 165-179.
#
# A file that is no test names an entry only in code. A comment or a sentence
# ("read it with doc.read first") calls nothing; counted, two such mentions put
# 396 and 480 tests behind a change.
# ---------------------------------------------------------------------------
ENTRY_HUB_KEYS = {"glob": "string", "kind": "string", "invariantTests": "globs"}
ENTRY_HUB_KINDS = ("json-keys", "ts-entries", "harness")
ENTRY_NAME_CAP = 100      # more names than this is not "a few entries": widen
ENTRY_ID_KEYS = ("id", "name", "key", "action", "actionId", "route", "path")
_REGEX_PREV_PUNCT = set("(,=:[!&|?{};+-*%<>~^")
_REGEX_PREV_WORDS = {"return", "typeof", "case", "do", "else", "in", "of", "new", "delete",
                     "void", "throw", "yield", "await", "instanceof"}
_TS_IDENT = re.compile(r"(?:[^\W\d]|\$)(?:\w|\$)*")
_TS_NUMBER = re.compile(r"\d[\w.]*")


class _Unlexable(Exception):
    """The hub's text is not something the entry reader can trust."""


def ts_tokens(text, notes=None, strings=None):
    """-> (tokens, spans). A token is (kind, value, line) with kind 'id',
    'str' (value None for a template with a substitution), 'num', 're' or 'p'
    (one punctuation character), line 0-based. Comments are dropped. `spans`
    are the (first, last) lines of every comment or template that covers more
    than one line: an edit that starts or ends inside one is not whole
    entries. `notes`, when given, gets the (start, end) characters of every
    comment and of every string that is a sentence (see ts_is_prose);
    `strings` gets (start, end, joined left, joined right, token index) of
    every string and template piece."""
    toks, spans, tpl_open, braces = [], [], [], []
    i, n, line = 0, len(text), 0

    def regex_allowed():
        if not toks:
            return True
        k, v = toks[-1][0], toks[-1][1]
        return (k == "p" and v in _REGEX_PREV_PUNCT) or (k == "id" and v in _REGEX_PREV_WORDS)

    while i < n:
        c = text[i]
        if c == "\n":
            line += 1
            i += 1
        elif c in " \t\r\f\v\ufeff":
            i += 1
        elif text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            if notes is not None:
                notes.append((i, j))
            i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            if j < 0:
                raise _Unlexable("an unterminated comment")
            k = text.count("\n", i, j)
            if k:
                spans.append((line, line + k))
            line += k
            if notes is not None:
                notes.append((i, j + 2))
            i = j + 2
        elif c in "'\"":
            j = i + 1
            while j < n and text[j] != c:
                if text[j] == "\n":
                    raise _Unlexable("a line break inside a string on line %d" % (line + 1))
                j += 2 if text[j] == "\\" else 1
            if j >= n:
                raise _Unlexable("an unterminated string")
            toks.append(("str", re.sub(r"\\(.)", r"\1", text[i + 1:j]), line))
            if notes is not None and ts_is_prose(text[i + 1:j]):
                notes.append((i + 1, j))
            if strings is not None:
                strings.append((i + 1, j, False, False, len(toks) - 1))
            i = j + 1
        elif c == "`" or (c == "}" and braces and braces[-1]):
            resumed = c == "}"
            if resumed:
                braces.pop()
            else:
                tpl_open.append(line)
            j, buf = i + 1, []
            while j < n and text[j] != "`" and not text.startswith("${", j):
                if text[j] == "\\":
                    buf.append(text[j + 1:j + 2])
                    line += text[j + 1:j + 2].count("\n")
                    j += 2
                    continue
                line += text[j] == "\n"
                buf.append(text[j])
                j += 1
            if j >= n:
                raise _Unlexable("an unterminated template literal")
            if notes is not None and ts_is_prose(text[i + 1:j], resumed, text[j] == "$"):
                notes.append((i + 1, j))
            if strings is not None:
                strings.append((i + 1, j, resumed, text[j] == "$", len(toks)))
            if text[j] == "`":
                first = tpl_open.pop()
                if first != line:
                    spans.append((first, line))
                toks.append(("str", None if resumed else "".join(buf), line))
                i = j + 1
            else:
                toks.append(("str", None, line))
                braces.append(True)
                i = j + 2
        elif c == "/" and regex_allowed():
            j, cls = i + 1, False
            while j < n:
                ch = text[j]
                if ch == "\n":
                    raise _Unlexable("a line break inside a regular expression on line %d" % (line + 1))
                if ch == "\\":
                    j += 2
                    continue
                if cls:
                    cls = ch != "]"
                elif ch == "[":
                    cls = True
                elif ch == "/":
                    break
                j += 1
            if j >= n:
                raise _Unlexable("an unterminated regular expression")
            j += 1
            while j < n and (text[j].isalnum() or text[j] == "_"):
                j += 1
            toks.append(("re", None, line))
            i = j
        else:
            m = _TS_IDENT.match(text, i) or _TS_NUMBER.match(text, i)
            if m:
                toks.append(("num" if c.isdigit() else "id", m.group(0), line))
                i = m.end()
                continue
            if c == "{":
                braces.append(False)
            elif c == "}" and braces:
                braces.pop()
            toks.append(("p", c, line))
            i += 1
    if tpl_open or any(braces):
        raise _Unlexable("an unterminated template literal")
    return toks, spans


_PROSE = re.compile(r"[\w\s.,;:()'\u2019\u2013\u2014?!-]*")


def ts_is_prose(s, joined_left=False, joined_right=False):
    """Whether a string can only be read, never sent: a sentence of three
    words or more in letters and sentence punctuation. A command line, JSON, a
    URL or a multi-line script is not one, nor is a template piece whose first
    or last word runs into a substitution."""
    return len(s.split()) >= 3 and "\n" not in s and "\\" not in s and " -" not in s \
        and _PROSE.fullmatch(s) is not None \
        and not (joined_left and not s[0].isspace() and s[0] not in ",;:.)?!") \
        and not (joined_right and not s[-1].isspace() and s[-1] != "(")


def ts_layout(toks, nlines):
    """depth[L] and opener[L] at the start of each line L (0..nlines): the
    bracket depth, and the open brackets, outermost first, each as (char,
    token before it, its token index)."""
    depth, opener, stack, ti = [], [], [], 0
    for L in range(nlines + 1):
        while ti < len(toks) and toks[ti][2] < L:
            k, v, ln = toks[ti]
            if k == "p" and v in "([{":
                stack.append((v, toks[ti - 1] if ti else None, ti))
            elif k == "p" and v in ")]}":
                if not stack:
                    raise _Unlexable("a closing bracket with nothing open on line %d" % (ln + 1))
                stack.pop()
            ti += 1
        depth.append(len(stack))
        opener.append(tuple(stack))
    if stack or ti < len(toks):
        raise _Unlexable("brackets that do not balance")
    return depth, opener


def ts_import_spans(toks):
    """Top-level import and export statements -> (imports, export_lines). An
    import is {"lines": (first, last), "module", "bindings": {local:
    (imported, type_only)}, "side_effect"}; export_lines are the lines of
    every top-level export statement (a declaration's first line, a list's
    every line)."""
    imports, export_lines, depth, i, n = [], set(), 0, 0, len(toks)
    while i < n:
        k, v, ln = toks[i]
        if k == "p":
            depth += v in "([{"
            depth -= v in ")]}"
        if depth or k != "id" or v not in ("import", "export") or (i and toks[i - 1][:2] == ("p", ".")):
            i += 1
            continue
        if v == "export":
            j, last = i + 1, ln
            if j < n and toks[j][:2] == ("id", "type"):
                j += 1
            if j < n and toks[j][0] == "p" and toks[j][1] in "{*":
                d = 0
                while j < n:
                    kk, vv, last = toks[j]
                    if kk == "p":
                        d += vv in "([{"
                        d -= vv in ")]}"
                    if d == 0 and (kk == "str" or (kk == "p" and vv == ";")):
                        break
                    if d == 0 and kk == "p" and vv == "}":
                        if j + 2 < n and toks[j + 1][:2] == ("id", "from"):
                            last = toks[j + 2][2]
                        break
                    j += 1
            export_lines.update(range(ln, last + 1))
            i += 1
            continue
        nxt = toks[i + 1] if i + 1 < n else ("p", ";", ln)
        if nxt[0] == "p" and nxt[1] in "(.":
            i += 1
            continue          # import(...) / import.meta: an expression
        j, d, end = i + 1, 0, None
        while j < n:
            kk, vv, _ = toks[j]
            if kk == "p":
                d += vv in "([{"
                d -= vv in ")]}"
            if d == 0 and kk == "str" and (j == i + 1 or toks[j - 1][:2] == ("id", "from")):
                end = j
                break
            if d < 0 or (d == 0 and kk == "p" and vv == ";"):
                break
            j += 1
        if end is None:
            raise _Unlexable("an import statement on line %d the reader cannot follow" % (ln + 1))
        body = toks[i + 1:end - 1] if end > i + 1 else []
        imp = {"lines": (ln, toks[end][2]), "module": toks[end][1], "bindings": {},
               "side_effect": end == i + 1}
        stmt_type, b = False, 0
        if body and body[0][:2] == ("id", "type") and len(body) > 1 and body[1][:2] != ("p", ","):
            stmt_type, b = True, 1
        while b < len(body):
            kk, vv, _ = body[b]
            if kk == "p" and vv == "*" and b + 2 < len(body):
                imp["bindings"][body[b + 2][1]] = ("*", stmt_type)
                b += 3
            elif kk == "p" and vv == "{":
                b += 1
                while b < len(body) and body[b][:2] != ("p", "}"):
                    spec = []
                    while b < len(body) and body[b][:2] not in (("p", ","), ("p", "}")):
                        spec.append(body[b])
                        b += 1
                    if b < len(body) and body[b][:2] == ("p", ","):
                        b += 1
                    t_only = stmt_type
                    if len(spec) > 1 and spec[0][:2] == ("id", "type"):
                        t_only, spec = True, spec[1:]
                    if spec:
                        local = spec[-1][1] if len(spec) >= 3 and spec[-2][:2] == ("id", "as") else spec[0][1]
                        imp["bindings"][local] = (spec[0][1], t_only)
                b += 1
            elif kk == "id":
                imp["bindings"][vv] = ("default", stmt_type)
                b += 1
            else:
                b += 1
        imports.append(imp)
        i = end + 1
    return imports, export_lines


def _ts_element_names(el, kind):
    """The names one list/map element gives itself (empty: none it shows)."""
    if not el or el[0][:2] == ("p", "."):
        return set()                                # `...spread`: unknown entries
    k0, v0 = el[0][0], el[0][1]
    if kind == "{":
        if k0 in ("str", "id", "num") and v0 and len(el) > 1 and el[1][:2] == ("p", ":"):
            return {str(v0)}
        if k0 == "id" and (len(el) == 1 or el[1][:2] == ("p", "(")):
            return {v0}                             # shorthand / method
        return set()
    if len(el) == 1 and k0 in ("id", "str") and v0:
        return {v0}
    if k0 == "p" and v0 == "{":
        got, d = set(), 0
        for x in range(len(el) - 2):
            kk, vv, _ = el[x]
            if kk == "p":
                d += vv in "([{"
                d -= vv in ")]}"
            elif d == 1 and kk == "id" and vv in ENTRY_ID_KEYS and el[x + 1][:2] == ("p", ":") \
                    and el[x + 2][0] == "str" and el[x + 2][1]:
                got.add(el[x + 2][1])
        return got
    if k0 == "id" and len(el) > 2 and el[1][:2] == ("p", "(") and el[2][0] == "str" and el[2][1]:
        return {el[2][1]}
    return set()


def _ts_entry_owner(toks, kind, ent):
    """The names of the entry whose opening bracket is `ent` (an element of a
    top-level list, or the value of a top-level map key)."""
    ch, _, idx = ent
    if kind == "{":
        j = idx - 1
        if j >= 1 and toks[j][0] == "id" and toks[j - 1][:2] == ("p", ":"):
            j -= 1                                  # key: defineX({ ... })
        if j >= 1 and toks[j][:2] == ("p", ":") and toks[j - 1][0] in ("str", "id", "num") and toks[j - 1][1]:
            return {str(toks[j - 1][1])}
        return set()
    if ch == "(" and idx >= 1 and toks[idx - 1][0] == "id" and idx + 1 < len(toks) \
            and toks[idx + 1][0] == "str" and toks[idx + 1][1]:
        return {toks[idx + 1][1]}
    if ch != "{" or (idx >= 1 and toks[idx - 1][:2] not in (("p", "["), ("p", ","))):
        return set()
    got, d, j = set(), 0, idx
    while j < len(toks) - 2:
        kk, vv, _ = toks[j]
        if kk == "p":
            d += vv in "([{"
            d -= vv in ")]}"
            if d == 0:
                break
        elif d == 1 and kk == "id" and vv in ENTRY_ID_KEYS and toks[j + 1][:2] == ("p", ":") \
                and toks[j + 2][0] == "str" and toks[j + 2][1]:
            got.add(toks[j + 2][1])
        j += 1
    return got


def _ts_segment_names(toks, depth, opener, spans, a, b):
    """Names of the whole entries lines [a, b) of one side hold -> (names, why)."""
    for s, e in spans:
        if s < a <= e or s < b <= e:
            return None, "the edit at line %d starts or ends inside a multi-line comment or template" % (a + 1)
    seg = [t for t in toks if a <= t[2] < b]
    if not seg:
        return set(), None                          # blank or comment lines
    d0, st = depth[a], opener[a]
    if d0 != depth[b] or min(depth[a:b + 1]) < d0:
        return None, "the edit at line %d is not whole entries" % (a + 1)
    kind, prev = (st[0][0], st[0][1]) if st else (None, None)
    if not d0 or kind not in ("[", "{") or (kind == "{" and (prev is None or prev[:2] != ("p", "="))):
        return None, "line %d is not an entry of a top-level list" % (a + 1)
    if d0 > 1:
        # Inside one entry: the edit is that entry's, named by the entry.
        got = _ts_entry_owner(toks, kind, st[1])
        if not got:
            return None, "the entry around line %d shows no name" % (a + 1)
        return got, None
    names, el, d = set(), [], 0
    for t in seg + [("p", ",", b)]:
        if t[0] == "p" and t[1] in "([{":
            d += 1
        elif t[0] == "p" and t[1] in ")]}":
            d -= 1
            if d < 0:
                return None, "the edit at line %d is not whole entries" % (a + 1)
        if d == 0 and t[:2] == ("p", ","):
            if el:
                got = _ts_element_names(el, kind)
                if not got:
                    return None, "an entry changed at line %d shows no name" % (el[0][2] + 1)
                names |= got
            el = []
            continue
        el.append(t)
    if d:
        return None, "the edit at line %d is not whole entries" % (a + 1)
    return names, None


def _runs(lines):
    out, cur = [], []
    for L in sorted(lines):
        if cur and L != cur[-1] + 1:
            out.append((cur[0], cur[-1] + 1))
            cur = []
        cur.append(L)
    if cur:
        out.append((cur[0], cur[-1] + 1))
    return out


def ts_entry_change(base_text, head_text, removed, added):
    """-> (names, new_modules, why). `removed` / `added` are the 1-based
    changed line numbers of base / head; names None = a whole-file change."""
    sides = {}
    for side, text, lines in (("base", base_text, removed), ("head", head_text, added)):
        toks, spans = ts_tokens(text)
        depth, opener = ts_layout(toks, text.count("\n") + 1)
        imports, export_lines = ts_import_spans(toks)
        ch = {L - 1 for L in lines}
        if ch & export_lines:
            return None, [], "an export statement changed (%s line %d)" % (side, min(ch & export_lines) + 1)
        in_imp = {L for imp in imports for L in range(imp["lines"][0], imp["lines"][1] + 1)}
        sides[side] = {"toks": toks, "spans": spans, "depth": depth, "opener": opener,
                       "imports": imports, "ch": ch, "in_imp": in_imp}
    names = set()
    for side, s in sides.items():
        for a, b in _runs(s["ch"] - s["in_imp"]):
            got, why = _ts_segment_names(s["toks"], s["depth"], s["opener"], s["spans"], a, b)
            if got is None:
                return None, [], "%s (%s)" % (why, side)
            names |= got
    if not any(s["ch"] & s["in_imp"] for s in sides.values()):
        return names, [], None

    def table(imports):
        binds, mods, side_fx = {}, set(), set()
        for imp in imports:
            if imp["side_effect"]:
                side_fx.add(imp["module"])
            for local, (imported, t_only) in imp["bindings"].items():
                binds[local] = (imp["module"], imported, t_only)
                if not t_only:
                    mods.add(imp["module"])
        return binds, mods, side_fx

    bb, bm, bs = table(sides["base"]["imports"])
    hb, hm, hs = table(sides["head"]["imports"])
    if bs != hs:
        return None, [], "a side-effect import changed"
    gone = sorted(bm - hm)
    if gone:
        return None, [], "the hub stops importing %s" % gone[0]
    for local in sorted(set(bb) & set(hb)):
        if bb[local][:2] != hb[local][:2]:
            return None, [], "%s now comes from %s" % (local, hb[local][0])
    h = sides["head"]
    for local in sorted(set(hb) - set(bb)):
        if hb[local][2]:
            continue
        used = [t[2] for t in h["toks"] if t[:2] == ("id", local) and t[2] not in h["ch"] and t[2] not in h["in_imp"]]
        if used:
            return None, [], "imported %s is used by unchanged line %d" % (local, used[0] + 1)
    return names, sorted(hm - bm), None


def _json_leaves(v, path, out):
    if isinstance(v, dict) and v:
        for k, x in v.items():
            _json_leaves(x, path + (str(k),), out)
    else:
        out[path] = json.dumps(v, sort_keys=True)


def json_entry_change(base_text, head_text):
    """-> (names, why): the leaf keys whose presence or value differs."""
    try:
        base = json.loads(base_text.lstrip("\ufeff"))
        head = json.loads(head_text.lstrip("\ufeff"))
    except ValueError as exc:
        return None, "not JSON (%s)" % str(exc)[:80]
    if not isinstance(base, dict) or not isinstance(head, dict):
        return None, "the top level is not an object"
    fb, fh = {}, {}
    _json_leaves(base, (), fb)
    _json_leaves(head, (), fh)
    names = set()
    for p in set(fb) | set(fh):
        if p and fb.get(p) != fh.get(p):
            names.add(".".join(p))
            names.add(p[-1])
    names.discard("")
    return names, None


def entry_hub_change(root, rel, hub, base_rev, exists, res):
    """Read one changed entry hub -> {"file", "kind", "names", "cut",
    "reason"}; names None means: walk its importers as today."""
    out = {"file": rel, "kind": hub["kind"], "names": None, "cut": [], "reason": None}
    try:
        if hub["kind"] == "harness":
            raise _Unlexable("a harness has no entries to read")
        if not base_rev:
            raise _Unlexable("no --base, so the changed entries cannot be read")
        if not exists:
            raise _Unlexable("the file was deleted")
        base_text = git_show(root, base_rev, rel)
        if base_text is None:
            raise _Unlexable("the file is new")
        head_text = read_text(root, rel)
        mods = []
        if hub["kind"] == "json-keys":
            names, why = json_entry_change(base_text, head_text)
        else:
            if not rel.endswith(TS_EXTS):
                raise _Unlexable("ts-entries on a file that is not TypeScript or JavaScript")
            added, removed = changed_lines(root, base_rev, rel)
            names, mods, why = ts_entry_change(base_text, head_text, removed, added)
        if names is not None and not names:
            names, why = None, "no entry name in the change"
        if names is not None and len(names) > ENTRY_NAME_CAP:
            names, why = None, "%d entry names changed (more than %d)" % (len(names), ENTRY_NAME_CAP)
        cut = []
        for spec in mods if names is not None else ():
            r = res.resolve(spec, rel) if res else None
            if isinstance(r, str) and r.startswith("pkg:"):
                names, why = None, "new import %s resolves only to its whole package" % spec
                break
            if isinstance(r, str):
                cut.append(r)
        out.update(names=names, cut=cut, reason=why)
    except (_Unlexable, SelectError) as exc:
        out["reason"] = str(exc)
    return out


def entry_hub_tests(root, files, is_test, rel, hub, names):
    """The tests that name a changed entry, the hub's invariant tests and its
    own colocated tests (its directory or the __tests__ beside it, file name
    starting with the hub's stem)."""
    words = [_Word(n) for n in sorted(names)]
    d, stem = os.path.dirname(rel), os.path.basename(rel).split(".")[0]
    own_dirs = {d, (d + "/" if d else "") + "__tests__"}
    inv = hub.get("invariantTests") or []
    out = set()
    for f in files:
        if not is_test(f):
            continue
        if (os.path.dirname(f) in own_dirs and os.path.basename(f).startswith(stem + ".")) \
                or (inv and matches_any(f, inv)):
            out.add(f)
        elif any(w.search(read_text(root, f), read_lower(root, f)) for w in words):
            out.add(f)
    return out


_TS_CONTINUES = {"as", "satisfies", "from", "of", "in", "extends", "implements", "is", "instanceof",
                 "else", "catch", "finally", "while"}
_TS_MODIFIERS = {"export", "default", "declare", "async", "abstract"}
_TS_OPENS_DECL = _TS_MODIFIERS | {"const", "let", "var", "type", "function", "class", "new", "await",
                                  "return", "typeof", "import", "interface", "enum"}
# The keys that make a list element an entry a caller names. The looser
# ENTRY_ID_KEYS (`name`, `key`, `path`) also describe a helper's table.
ENTRY_FEED_KEYS = ("id", "action", "actionId", "route")


def ts_statements(toks):
    """The top-level statements as token ranges [a, b): a `;`, or a line that
    opens with a word after something that ended an expression."""
    out, d, a = [], 0, 0
    for i, (k, v, ln) in enumerate(toks):
        if i > a and d == 0 and k == "id" and ln > toks[i - 1][2] and v not in _TS_CONTINUES:
            pk, pv = toks[i - 1][:2]
            if (pk == "id" and pv not in _TS_OPENS_DECL) or pk in ("str", "num", "re") \
                    or (pk == "p" and pv in ")]}"):
                out.append((a, i))
                a = i
        if k == "p":
            d += v in "([{"
            d -= v in ")]}"
            if d == 0 and v == ";":
                out.append((a, i + 1))
                a = i + 1
    if a < len(toks):
        out.append((a, len(toks)))
    return out


def ts_close(toks, i, b):
    """The index of the bracket closing the one at token i (b when none does)."""
    d = 0
    for j in range(i, b):
        if toks[j][0] == "p":
            d += toks[j][1] in "([{"
            d -= toks[j][1] in ")]}"
            if d == 0:
                return j
    return b


def ts_statement(toks, a, b):
    """-> {"kind", "exported", "names", "value"}: kind is erased (types and
    static imports), decl, or other; value is the token after a const's `=`."""
    i, out = a, {"kind": "other", "exported": False, "names": set(), "value": None}
    while i < b and toks[i][0] == "id" and toks[i][1] in _TS_MODIFIERS:
        out["exported"] |= toks[i][1] == "export"
        i += 1
    if i >= b or toks[i][0] != "id":
        return out
    word, nxt = toks[i][1], toks[i + 1][:2] if i + 1 < b else (None, None)
    if (word in ("type", "interface") and nxt[0] == "id") \
            or (word == "import" and nxt not in (("p", "("), ("p", "."))):
        out["kind"] = "erased"
    elif word in ("function", "class", "enum") or (word == "const" and nxt == ("id", "enum")):
        ids = [t[1] for t in toks[i + 1:b] if t[0] == "id" and t[1] != "enum"][:1]
        out.update(kind="decl", names=set(ids))
    elif word in ("const", "let", "var"):
        # The bound names: the word after the keyword or after a comma between
        # declarators, or every word of a `{ ... }` / `[ ... ]` pattern. A type
        # annotation is skipped: its words are used all over the file.
        d, angle, j, names, start = 0, 0, i + 1, set(), True
        while j < b:
            k, v, _ = toks[j]
            if start and k == "id":
                names.add(v)
            elif start and k == "p" and v in "{[":
                close = ts_close(toks, j, b)
                names |= {t[1] for t in toks[j:close] if t[0] == "id"}
                j, start = close + 1, False
                continue
            start = False
            if k == "p":
                d += v in "([{"
                d -= v in ")]}"
                if out["value"] is None:
                    angle += v == "<"
                    angle -= v == ">" and toks[j - 1][:2] != ("p", "=")
                    if v == "=" and d == 0 and angle <= 0 and j + 1 < b and toks[j + 1][:2] != ("p", ">"):
                        out["value"] = j + 1
                if v == "," and d == 0 and angle <= 0 and j + 2 < b:
                    n1, n2 = toks[j + 1], toks[j + 2]
                    start = n1[0] == "id" and n2[:2] in (("p", "="), ("p", ":"), ("p", ","), ("p", ";")) \
                        or n1[:2] in (("p", "{"), ("p", "["))
            j += 1
        out.update(kind="decl", names=names)
    return out


def ts_elements(toks, i):
    """The elements of the list or object literal opening at token i -> [(a, b)]."""
    out, d, a = [], 0, i + 1
    for j in range(i, len(toks)):
        k, v, _ = toks[j]
        if k != "p":
            continue
        d += v in "([{"
        d -= v in ")]}"
        if (v == "," and d == 1) or d == 0:
            if j > a:
                out.append((a, j))
            a = j + 1
            if d == 0:
                break
    return out


def _ts_feed_ids(toks, a, b):
    """The ids an entry literal at [a, b) shows: an object's own `id`-like
    string, or the string first argument of `defineX('a.b', ...)`; the object
    may be the first argument of one call (`defineX({ id: ... })`)."""
    if b - a > 2 and toks[a][0] == "id" and toks[a + 1][:2] == ("p", "("):
        if toks[a + 2][0] == "str":
            return {toks[a + 2][1]} - {None, ""}
        a += 2
    if a >= b or toks[a][:2] != ("p", "{"):
        return set()
    got, d = set(), 0
    for x in range(a, min(b, len(toks) - 3)):
        k, v, _ = toks[x]
        if k == "p":
            d += v in "([{"
            d -= v in ")]}"
            if d == 0:
                break
        elif d == 1 and k == "id" and v in ENTRY_FEED_KEYS and toks[x + 1][:2] == ("p", ":") \
                and toks[x + 2][0] == "str" and toks[x + 2][1] \
                and toks[x + 3][:2] in (("p", ","), ("p", "}")):
            got.add(toks[x + 2][1])
    return got


def _ts_vals(toks, a, b):
    return [t[1] for t in toks[a:b]]


def _ts_params(toks, i, b):
    """The parameter names of the function whose `(` is token i (or whose one
    bare parameter it is), and the index after them; None when a parameter is
    a pattern, which the readers below do not follow."""
    if toks[i][0] == "id":
        return [toks[i][1]], i + 1
    close, names, d, start = ts_close(toks, i, b), [], 0, True
    for x in range(i + 1, close):
        k, v, _ = toks[x]
        if start:
            if k != "id":
                return None, close + 1
            names.append(v)
        start = d == 0 and (k, v) == ("p", ",")
        if k == "p":
            d += v in "([{<"
            d -= v in ")]}" or (v == ">" and toks[x - 1][:2] != ("p", "="))
    return names, close + 1


def _ts_object_keeps_id(toks, i, kept):
    """Whether the object literal at token i takes its `id` from one of the
    names in `kept`: `id: x.id` or `...x`, and nothing else can set an id."""
    ok = False
    for x, y in ts_elements(toks, i):
        k, v, _ = toks[x]
        if _ts_vals(toks, x, x + 3) == [".", ".", "."]:
            if y - x == 4 and toks[x + 3][0] == "id" and toks[x + 3][1] in kept:
                ok = True
            elif toks[x + 3][:2] != ("p", "(") or any(
                    toks[n][:2] in (("id", "id"), ("str", "id"), ("p", "["))
                    or _ts_vals(toks, n, n + 3) == [".", ".", "."] for n in range(x + 3, y)):
                return False                        # a spread that may carry an id
        elif (k, v) == ("p", "[") or (v in ("get", "set") and toks[x + 1][1] == "id"):
            return False                            # a computed key, an accessor
        elif v == "id":
            if y - x != 5 or toks[x + 1][1] != ":" or toks[x + 2][1] not in kept \
                    or _ts_vals(toks, x + 3, y) != [".", "id"]:
                return False
            ok = True
    return ok


def _ts_in_arrow(toks, a, x):
    """Whether token x sits in an arrow function's block nested in the block
    opening at token a."""
    opened = []
    for j in range(a + 1, x):
        if toks[j][0] == "p" and toks[j][1] in "([{":
            opened.append(toks[j][1] == "{" and _ts_vals(toks, j - 2, j) == ["=", ">"])
        elif toks[j][0] == "p" and toks[j][1] in ")]}" and opened:
            opened.pop()
    return any(opened)


def _ts_keeps_ids(toks, i, b, of_list):
    """Whether the function in tokens [i, b) - an arrow, or a declaration from
    its `function` word - hands on what it is given with every id unchanged:
    each result is an object that takes its id from the first parameter or,
    for `of_list`, the first parameter mapped by such an arrow. Anything else
    is no: the caller then walks through the hub."""
    if toks[i][:2] == ("id", "async"):
        return False
    if toks[i][:2] == ("id", "function"):
        i += 2                                      # `function name (`
        if i >= b or toks[i][:2] != ("p", "("):
            return False                            # generic, or a generator
    names, i = _ts_params(toks, i, b)
    if not names:
        return False
    first = names[0]
    if any(toks[x][:2] == ("id", "id") and toks[x - 1][:2] == ("p", ".") and toks[x + 1][:2] == ("p", "=")
           and toks[x + 2][:2] != ("p", "=") for x in range(i, b - 2)):
        return False                                # an id is assigned
    d = 0
    while i < b:                                    # past a result type, to the body
        k, v, _ = toks[i]
        if d == 0 and _ts_vals(toks, i, i + 2) == ["=", ">"]:
            i += 2
            break
        if (k, v) == ("p", "{") and d == 0 and toks[i - 1][:2] != ("p", ":"):
            break
        if k == "p":
            d += v in "([{"
            d -= v in ")]}"
        i += 1
    if i >= b:
        return False
    kept, results = {first}, []
    if toks[i][:2] == ("p", "{"):
        end, d = ts_close(toks, i, b), 0
        for x in range(i, end):
            k, v, _ = toks[x]
            if k == "p":
                d += v in "([{"
                d -= v in ")]}"
                continue
            if k != "id":
                continue
            if v == "return":
                if d == 1:
                    results.append((x + 1, (";", "}", "as", "satisfies")))
                elif not _ts_in_arrow(toks, i, x):
                    return False                    # a result inside a branch
            elif v == first and toks[x + 1][:2] == ("p", "=") and toks[x + 2][1] not in ("=", ">"):
                return False                        # the parameter is replaced
            elif d == 1 and v == "const" and toks[x + 1][:2] == ("p", "{"):
                # `const { handler, ...rest } = decl`: rest still holds the id.
                c = ts_close(toks, x + 1, end)
                if _ts_vals(toks, c + 1, c + 4) == ["=", first, ";"] and _ts_vals(toks, c - 4, c - 1) == [".", ".", "."] \
                        and not any(t[1] in ("id", "[") for t in toks[x + 2:c]):
                    kept.add(toks[c - 1][1])
    elif _ts_vals(toks, i, i + 2) == ["(", "{"]:
        if ts_close(toks, i, b) + 1 < b and toks[ts_close(toks, i, b) + 1][1] != ",":
            return False
        results.append((i + 1, (")",)))
    else:
        results.append((i, (",",)))
    for r, after in results:
        if of_list:
            if _ts_vals(toks, r, r + 4) != [first, ".", "map", "("]:
                return False
            c = ts_close(toks, r + 3, b)
            if not _ts_keeps_ids(toks, r + 4, c, False):
                return False
        else:
            if toks[r][:2] != ("p", "{") or not _ts_object_keeps_id(toks, r, kept):
                return False
            c = ts_close(toks, r, b)
        if c + 1 < b and toks[c + 1][1] not in after:
            return False
    return bool(results)


def _ts_function_keeps_ids(toks, name, of_list):
    """The same for the top-level function `name` of a file."""
    for a, b in ts_statements(toks):
        if name in ts_statement(toks, a, b)["names"]:
            while a < b and toks[a][1] in _TS_MODIFIERS - {"async"}:
                a += 1
            return toks[a][:2] == ("id", "function") and _ts_keeps_ids(toks, a, b, of_list)
    return False


def _ts_list_ids(toks, name):
    """The ids of the top-level entry list `name` of one file, written
    `[ ... ]` or `wrap([ ... ])` where `wrap` is a function of the same file
    that hands each id on. Empty unless every element shows its id."""
    for a, b in ts_statements(toks):
        st = ts_statement(toks, a, b)
        v = st["value"]
        if st["names"] != {name} or v is None:
            continue
        last = None                                 # the wrapping call's `)`
        if toks[v][0] == "id" and v + 2 < b and toks[v + 1][:2] == ("p", "("):
            if not _ts_function_keeps_ids(toks, toks[v][1], True):
                return set()
            last = ts_close(toks, v + 1, b)
            v += 2
        if toks[v][:2] != ("p", "["):
            return set()
        after = ts_close(toks, v, b) + 1
        if last is not None:
            after += toks[after][:2] == ("p", ",")
            if after != last:
                return set()
            after += 1
        if after < b and toks[after][1] not in (";", "as", "satisfies"):
            return set()                            # `[ ... ].map(...)`
        got = [_ts_feed_ids(toks, x, y) for x, y in ts_elements(toks, v)]
        return set().union(*got) if got and all(got) else set()
    return set()


def _ts_const_ids(toks, name):
    """The entry ids of the top-level const `name` of one file."""
    for a, b in ts_statements(toks):
        st = ts_statement(toks, a, b)
        if name in st["names"] and st["value"] is not None:
            return _ts_feed_ids(toks, st["value"], b)
    return set()


# Where the whole list is served (selector 1.9.0): the hub hands its list to a
# route registration, and a test that GETs that address reads every entry.
_TS_REGISTRARS = ("get", "all", "route")
_NO_ADDRESS = "the address of the whole list is not readable: "


def _ts_callee(toks, p):
    """(index of the called word, whether it is a method) for the `(` at p, with
    `f<T>(` read as `f(`; (None, False) for a bracket that calls nothing."""
    i = p - 1
    if i > 0 and toks[i][:2] == ("p", ">"):
        d = 0
        while i > 0:
            if toks[i][:2] == ("p", ">") and toks[i - 1][:2] != ("p", "="):
                d += 1
            elif toks[i][:2] == ("p", "<"):
                d -= 1
                if d == 0:
                    break
            i -= 1
        i -= 1
    if i < 0 or toks[i][0] != "id" or (i and toks[i - 1][:2] == ("id", "function")):
        return None, False
    return i, bool(i) and toks[i - 1][:2] == ("p", ".")


def _ts_get_address(toks, c, p, b):
    """The address a GET registration `x.get('/path', ...)` or
    `x.route({ method: 'GET', url: '/path' })` opening at p answers, as a set;
    empty for a call that registers no GET. Raises _Unlexable when it
    registers one at an address the text does not show."""
    where = "a GET registration on line %d" % (toks[c][2] + 1)

    def literal(x, y):
        if y - x == 1 and toks[x][0] == "id":       # a constant of the same file
            for m, n in ts_statements(toks):
                st = ts_statement(toks, m, n)
                v = st["value"]
                if toks[x][1] in st["names"] and v is not None and (v + 1 >= n or toks[v + 1][1] in (";", "as")):
                    x, y = v, v + 1
                    break
        if y - x != 1 or toks[x][0] != "str" or not (toks[x][1] or "").startswith("/"):
            raise _Unlexable(_NO_ADDRESS + where + " shows no path")
        return {toks[x][1]}

    args = ts_elements(toks, p)
    if toks[c][1] != "route":
        # `map.get(key)` takes one argument; a registration has a handler too.
        return literal(*args[0]) if len(args) > 1 else set()
    if not args or toks[args[0][0]][:2] != ("p", "{"):
        raise _Unlexable(_NO_ADDRESS + where + " takes no literal options")
    opts = {toks[x][1]: (x + 2, y) for x, y in ts_elements(toks, args[0][0])
            if y - x > 2 and toks[x + 1][:2] == ("p", ":")}
    x, y = opts.get("method", (0, 0))
    verbs = {t[1] for t in toks[x:y] if t[1] not in ("[", "]", ",")}
    if verbs and verbs <= {"POST", "PUT", "PATCH", "DELETE", "OPTIONS"}:
        return set()
    return literal(*(opts.get("url") or opts.get("path") or (0, 0)))


def _ts_definition(root, res, rel, name, seen):
    """(file, tokens, first, last) of the top-level declaration `name` of rel,
    followed through imports and re-exports; None when it is not found."""
    if (rel, name) in seen:
        return None
    seen.add((rel, name))
    toks, _ = ts_tokens(read_text(root, rel))
    ranges, onward = ts_statements(toks), []
    for a, b in ranges:
        st = ts_statement(toks, a, b)
        if st["kind"] == "decl" and name in st["names"]:
            return rel, toks, a, b
    for imp in ts_import_spans(toks)[0]:
        if name in imp["bindings"]:
            onward.append((imp["module"], imp["bindings"][name][0]))
    for a, b in ranges:
        if toks[a][:2] != ("id", "export") or a + 1 >= b or toks[a + 1][:2] not in (("p", "{"), ("p", "*")):
            continue
        mod = next((toks[j + 1][1] for j in range(a, b - 1)
                    if toks[j][:2] == ("id", "from") and toks[j + 1][0] == "str"), None)
        if toks[a + 1][1] == "*":
            onward += [(mod, name)] if mod else []
            continue
        for x, y in ts_elements(toks, a + 1):
            if toks[y - 1][1] != name:
                continue
            inner = toks[x][1] if toks[x][1] != "type" or y - x == 1 else toks[x + 1][1]
            if mod:
                onward.append((mod, inner))
            elif inner != name:
                return _ts_definition(root, res, rel, inner, seen)
    for mod, inner in onward:
        f = res.resolve(mod, rel)
        if isinstance(f, str) and not f.startswith("pkg:"):
            got = _ts_definition(root, res, f, inner, seen)
            if got:
                return got
    return None


def list_addresses(root, res, rel, toks, sites, seen=None):
    """The GET addresses that answer with the list, for its uses `sites`
    [(token, statement first, last)]: the registration a use sits in, or those
    of the function a use is handed to, followed through its own calls. Raises
    _Unlexable when a registration, or that function, cannot be read, and when
    another file's function takes the list and none of them shows a GET."""
    top = seen is None
    seen = set() if top else seen
    out, handed, imports, local = set(), set(), None, None
    for u, a, b in sites:
        opened = []
        for i in range(a, u):
            if toks[i][0] == "p" and toks[i][1] in "([{":
                opened.append(i)
            elif toks[i][0] == "p" and toks[i][1] in ")]}" and opened:
                opened.pop()
        for p in opened:
            c, method = _ts_callee(toks, p) if toks[p][1] == "(" else (None, False)
            if c is None:
                continue
            called = [toks[c][1]]
            if method:
                if toks[c][1] in _TS_REGISTRARS:
                    out |= _ts_get_address(toks, c, p, b)
                # `app.register(plugin, { actions: LIST })`
                called = [toks[x][1] for x, y in ts_elements(toks, p) if y - x == 1 and toks[x][0] == "id" and x != u]
            if imports is None:
                imports = {n for imp in ts_import_spans(toks)[0] for n, (_, t) in imp["bindings"].items() if not t}
                local = {n for x, y in ts_statements(toks) for n in ts_statement(toks, x, y)["names"]}
            for name in called:
                if (rel, name) in seen or (name not in imports and name not in local):
                    continue                        # a built-in, or a name of the function itself
                seen.add((rel, name))
                try:
                    found = _ts_definition(root, res, rel, name, set())
                except _Unlexable as exc:
                    raise _Unlexable(_NO_ADDRESS + "%s: %s" % (name, exc))
                if found is None:
                    if method:
                        continue                    # a value handed along, not what is called
                    raise _Unlexable(_NO_ADDRESS + "%s, which is handed the list on line %d, is not found"
                                     % (name, toks[c][2] + 1))
                f, ftoks, x, y = found
                if f != rel:
                    handed.add(name)
                body = next((i for i in range(x, y) if ftoks[i][:2] == ("p", "(")), None)
                if body is None:
                    continue
                for i in range(body, y):
                    fc, fm = _ts_callee(ftoks, i) if ftoks[i][:2] == ("p", "(") else (None, False)
                    if fm and ftoks[fc][1] in _TS_REGISTRARS:
                        out |= _ts_get_address(ftoks, fc, i, y)
                close = ts_close(ftoks, body, y)
                params = {t[1] for t in ftoks[body:close] if t[0] == "id"}
                out |= list_addresses(root, res, f, ftoks, [
                    (i, x, y) for i in range(close, y) if ftoks[i][0] == "id" and ftoks[i][1] in params
                    and ftoks[i - 1][:2] != ("p", ".")], seen)
    if top and handed and not out:
        raise _Unlexable(_NO_ADDRESS + "no GET registration is found in %s, which take(s) the list"
                         % ", ".join(sorted(handed)))
    return out


def address_matcher(root, addresses):
    """(file, is it a test) -> whether it holds one of the addresses whole:
    from its last fixed segment to a quote, a query or a substitution, never
    `<address>/<entry>`. In a file that is no test only code counts, and only
    behind a slash: a bare word there is a table key, not a request."""
    rx = []
    for path in sorted(addresses):
        segs = [x for x in path.split("/") if x]
        fixed = [n for n, x in enumerate(segs) if x[0] not in ":{*"]
        if not fixed:
            raise _Unlexable(_NO_ADDRESS + "%s has no fixed segment" % path)
        tail = "/".join(re.escape(x) if x[0] not in ":{*" else r"[^/\s'\"`]+" for x in segs[fixed[-1]:])
        rx.append(r"%s(?:/?(?=[?#'\"`]|\s|$)|(?=\$\{))" % tail)
    in_test, in_code = (re.compile("(?<=[%s])(?:%s)" % (before, "|".join(rx)), re.M) for before in ("/'\"`", "/"))
    return lambda f, test: bool(in_test.search(read_text(root, f)) if test else
                                in_code.search(read_text(root, f)) and in_code.search(code_text(root, f)))


def entry_hub_feed(root, rel, res, reached, changed=()):
    """-> (ids, readers, loops, addresses): the ids of the hub's entries that use
    something imported from `reached` (the hub's direct imports the walk
    arrived through), and the hub's exports computed from a whole imported
    list among those: `loops` are functions, asked about only by the tests that
    name them, `readers` anything whoever imports it may show; `addresses` are
    the GET routes that serve the whole list. Raises _Unlexable with the reason when any use is not
    wholly accounted for by entries."""
    toks, _ = ts_tokens(read_text(root, rel))
    ts_layout(toks, toks[-1][2] + 1 if toks else 0)
    imports, _ = ts_import_spans(toks)
    import_lines = {L for imp in imports for L in range(imp["lines"][0], imp["lines"][1] + 1)}
    came_from, by_file = {}, {}
    for imp in imports:
        f = res.resolve(imp["module"], rel)
        by_file.setdefault(f, []).append(imp)
        for local, (imported, _t) in imp["bindings"].items():
            came_from[local] = (f, imported)
    ranges = ts_statements(toks)
    stmts = [ts_statement(toks, a, b) for a, b in ranges]
    firsts = [a for a, _ in ranges]

    uses = {}
    for i, (k, v, ln) in enumerate(toks):
        if k != "id" or ln in import_lines:
            continue
        prev = toks[i - 1][:2] if i else None
        spread = i > 2 and toks[i - 2][:2] == ("p", ".") and toks[i - 3][:2] == ("p", ".")
        if prev == ("p", ".") and not spread:
            continue                                # a property read
        if prev in (("p", "{"), ("p", ",")) and i + 1 < len(toks) and toks[i + 1][:2] == ("p", ":"):
            continue                                # an object key or a parameter
        uses.setdefault(v, []).append(i)

    lists = {}                                      # statement -> an imported list's ids, or why not
    for n, st in enumerate(stmts):
        # `const X = LIST.map(f)`: another file's entry list, given the hub's
        # own shape by a function that hands each id on.
        v, b = st["value"], ranges[n][1]
        if v is None or st["exported"] or len(st["names"]) != 1 or toks[v][1] not in came_from \
                or _ts_vals(toks, v + 1, v + 4) != [".", "map", "("]:
            continue
        close = ts_close(toks, v + 3, b)
        if close + 1 < b and toks[close + 1][:2] != ("p", ";"):
            continue
        keeps = _ts_function_keeps_ids(toks, toks[v + 4][1], False) if close == v + 5 \
            else _ts_keeps_ids(toks, v + 4, close, False)
        f, imported = came_from[toks[v][1]]
        if keeps and isinstance(f, str) and not f.startswith("pkg:"):
            ids = _ts_list_ids(ts_tokens(read_text(root, f))[0], imported)
            if ids:
                lists[n] = "%s holds the entries of %s and is itself changed" % (f, imported) if f in changed else ids

    entries = {}                                    # statement -> its elements
    for n, st in enumerate(stmts):
        v = st["value"]
        if v is None or toks[v][0] != "p" or toks[v][1] not in "[{":
            continue
        els = ts_elements(toks, v)
        if toks[v][1] == "[":
            if any(_ts_feed_ids(toks, a, b) for a, b in els):
                entries[n] = els
        elif st["exported"] and all(bisect.bisect_right(firsts, u) - 1 == n
                                    for x in st["names"] for u in uses.get(x, ())):
            entries[n] = els                        # a map only its readers index

    def ids_of(n, a, b):
        if toks[stmts[n]["value"]][1] == "{":
            return _ts_element_names(toks[a:b], "{")
        got = _ts_feed_ids(toks, a, b)
        if got or b - a != 1 or toks[a][0] != "id":
            return got
        local = toks[a][1]                          # a bare identifier: read its definition
        if local not in came_from:
            return _ts_const_ids(toks, local)
        f, imported = came_from[local]
        if not isinstance(f, str) or f.startswith("pkg:"):
            return set()
        return _ts_const_ids(ts_tokens(read_text(root, f))[0], imported)

    declared = {x for st in stmts if st["kind"] == "decl" for x in st["names"]}

    # A name bound to a value holds the list; a function only uses it.
    holds = {x: st["value"] is not None for st in stmts if st["kind"] == "decl" for x in st["names"]}

    def list_readers(n):
        """-> (values, loops, addresses): the hub's exports computed from the whole list
        of statement n, and its exported functions that loop over it: a test of
        one of those checks every entry and may name none. A function that
        looks one entry up is called with its id. A top-level statement hands the list to the objects it calls (`REGISTRY.add(x)`)."""
        values, loops, seen, todo, sites = set(), set(), set(), list(stmts[n]["names"]), []
        while todo:
            x = todo.pop()
            if x in seen:
                continue
            seen.add(x)
            for u in uses.get(x, ()):
                k = bisect.bisect_right(firsts, u) - 1
                st, (a, b) = stmts[k], ranges[k]
                if st["kind"] == "erased" or any(p <= u < q for p, q in entries.get(k, ())):
                    continue
                if holds.get(x):
                    sites.append((u, a, b))
                if st["kind"] == "other":
                    todo += [toks[i][1] for i in range(a, b - 3) if toks[i][0] == "id" and toks[i][1] in declared
                             and toks[i + 1][:2] == ("p", ".") and toks[i + 2][0] == "id"
                             and toks[i + 3][:2] == ("p", "(")]
                    continue
                if st["exported"] and st["value"] is not None:
                    values |= st["names"]
                elif st["exported"] and toks[u - 1][:2] == ("id", "of"):
                    loops |= st["names"]
                todo += st["names"]
        return values, loops, list_addresses(root, res, rel, toks, sites)

    def follow(names):
        """The entry elements a binding reaches. An entry list used as a table
        by other entries is followed on (strict False); where that ends at an
        export or a statement it is the list being registered."""
        found, seen, todo = set(), set(), [(x, True) for x in names]
        while todo:
            x, strict = todo.pop()
            if (x, strict) in seen:
                continue
            seen.add((x, strict))
            for u in uses.get(x, ()):
                n = bisect.bisect_right(firsts, u) - 1
                st = stmts[n]
                if st["kind"] == "erased":
                    continue
                if n in lists:
                    if isinstance(lists[n], str):
                        raise _Unlexable(lists[n])
                    found.add((n, None, None))
                    todo += [(y, False) for y in st["names"]]
                    continue
                el = next(((a, b) for a, b in entries.get(n, ()) if a <= u < b), None)
                if el is not None:
                    found.add((n,) + el)
                    todo += [(y, False) for y in st["names"]]
                    continue
                if strict and (st["exported"] or st["kind"] != "decl"):
                    raise _Unlexable("%s is used outside every entry, line %d" % (x, toks[u][2] + 1))
                todo += [(y, strict) for y in st["names"]]
        return found

    names, readers, loops, addresses, listed = set(), set(), set(), set(), {}
    for f in sorted(reached):
        imps = by_file.get(f)
        if not imps:
            raise _Unlexable("%s reaches it by no static import" % f)
        locals_ = set()
        for imp in imps:
            if imp["side_effect"]:
                raise _Unlexable("%s is imported for its side effect" % f)
            for local, (imported, t_only) in imp["bindings"].items():
                if t_only:
                    continue
                if imported == "*":
                    raise _Unlexable("%s is a namespace import" % f)
                locals_.add(local)
        found = follow(locals_)
        if not found:
            raise _Unlexable("%s feeds no entry" % f)
        for n, a, b in found:
            if n not in listed:
                listed[n] = list_readers(n)
            values, looped, served = listed[n]
            addresses |= served
            loops |= looped
            if a is None:
                names |= lists[n]
                readers |= values
                continue
            loops |= values                         # an entry of the hub's own: only a test that names the list
            got = ids_of(n, a, b)
            if not got:
                raise _Unlexable("the entry at line %d shows no id" % (toks[a][2] + 1))
            names |= got
    if len(names) > ENTRY_NAME_CAP:
        raise _Unlexable("%d entries are fed (more than %d)" % (len(names), ENTRY_NAME_CAP))
    return names, readers, loops, addresses


_code_cache = {}


def code_text(root, f):
    """The text of f without its comments and sentences; as written when the
    reader cannot lex it or it holds JSX text."""
    if (root, f) in _code_cache:
        return _code_cache[root, f]
    text, notes = read_text(root, f), []
    try:
        if not f.endswith((".tsx", ".jsx", ".js")):
            ts_tokens(text, notes)
    except _Unlexable:
        notes = []
    out, at = [], 0
    for a, b in sorted(notes):
        out += [text[at:a], " "]
        at = b
    _code_cache[root, f] = "".join(out + [text[at:]])
    return _code_cache[root, f]


def feed_matcher(root, names):
    """file -> whether its text holds an id: whole (`a.b_c`, also inside a
    URL), or with its dots as underscores behind any prefix (`x__a_b_c`)."""
    words = [_Word(n) for n in sorted(names)]
    flat = sorted({n.replace(".", "_").lower() for n in names if "." in n})
    rx = re.compile(r"(?<![A-Za-z0-9$])(?:%s)(?![\w$])" % "|".join(map(re.escape, flat)), re.I) if flat else None

    def names_one(text, low):
        return any(w.search(text, low) for w in words) or bool(
            rx and any(n in low for n in flat) and rx.search(text))

    def hit(f, test=True):
        """For a file that is no test, only code counts: an id in a comment or
        in a sentence ("read it with doc.read first") calls nothing. A file
        the reader cannot lex, or one that holds JSX text, counts as written."""
        text = read_text(root, f)
        if not names_one(text, read_lower(root, f)):
            return False
        if test:
            return True
        code = code_text(root, f)
        return names_one(code, _fold(code))
    return hit


# Documents (selector 1.10.0). A document changes a test only through code that
# reads it, and most files that name one do so in a comment, a link or a
# message. A mention is dropped only when it is shown to be one of these; all
# others stay readers. Only `.md`: a fixture, a schema or a script is named to
# be read.
_DOC_CHARS = r"\w./@~*+-"
_COMMANDS = frozenset("bash cat cp curl diff echo find git grep head less ls mv node npm npx open pnpm python python3 "
                      "rm run sed sh tail tsx uv yarn".split())
_READS_FILES = re.compile(r"""['"](?:node:)?(?:fs|fs/promises|child_process)['"]|\?(?:raw|url)['"]|import\.meta\.glob"""
                          r"""|['"](?:fs-extra|graceful-fs|fast-glob|tinyglobby|globby|glob|execa|zx)['"]""")
_READS_WORDS = ("fs", "child_process", "?raw", "?url", "glob", "execa", "zx")
_BUILDS_DOC_NAME = re.compile(r"""\}\.md\b|['"`]\.md\b""")
_LISTS_DIRS = re.compile(r"\b(?:readdir|opendir|glob|scandir)\w*\s*\(|\bfg\b|ls-files|import\.meta\.glob")
_REPO_ANCHOR = re.compile(r"import\.meta\.(?:url|dirname|filename|glob)|__dirname|__filename|process\.cwd\("
                          r"|(?i:repo_?root)|\bROOT\b|\b(?:readdir|opendir|glob)\w*\s*\(\s*['\"`][^/]")


def _is_message(s, left, right):
    """Whether a string that names a document is a sentence about it: with the
    paths, `<placeholders>`, quotes and dashes of a message taken out, five
    words that are no command line."""
    said = re.sub(r"[`\"]?[%s]+\.md\b[`\"]?" % _DOC_CHARS, "it", s)
    said = re.sub(r"<[\w-]+>|(?<=\w)/(?=\w)", "it", said).replace('"', "").replace(" + ", ", ").replace(" - ", ", ")
    words = [w for w in said.split() if re.search(r"[^\W\d_]", w) and w.strip(".,;:()") != "it"]
    return len(words) >= 5 and words[0].lower() not in _COMMANDS and ts_is_prose(said, left, right)


def _doc_in_string(text, piece, at, name, toks, doc):
    """How the string piece holding `name` at character `at` can reach doc:
    None (it cannot), "path" (its text fits the doc's path) or "name" (only the
    bare file name: the directory must come from elsewhere)."""
    a, b, left, right, i = piece
    whole = text[a:b]
    x = at
    while x > a and re.match("[%s]" % _DOC_CHARS, text[x - 1]):
        x -= 1
    y = at + len(name)
    if re.search(r"https?:/$", text[max(a, x - 7):x + 1]) or re.search(r"https?://\S*$", text[a:at]):
        return None                                 # a link
    if text[y:b] == "." and not right:
        return None                                 # the full stop of a message: no such file
    if _is_message(whole, left, right):
        return None
    token = text[x:y]
    if "*" in token:
        return "path" if matches_any(doc, [token.lstrip("./")]) or matches_any(doc, ["**/" + token.lstrip("./")]) else None
    parts = token.split("/")
    cut = left and x == a and len(parts) > 1 and bool(parts[0])      # `${x}y/doc.md`: y ends a longer word
    partial = parts.pop(0) if cut else None
    whole_path = x == a and not left
    if whole_path:                                  # join('docs', 'adr', 'x.md')
        j, before = i, []
        while j > 1 and toks[j - 1][:2] == ("p", ",") and toks[j - 2][0] == "str" and toks[j - 2][1] is not None \
                and (toks[j - 3][:2] in (("p", ","), ("p", "("))):
            before.insert(0, toks[j - 2][1])
            j -= 2
        while j > 0 and toks[j][:2] != ("p", "("):
            j -= 1                                  # an argument that is no literal ends the known part
            if toks[j][0] == "p" and toks[j][1] in ")]};{[":
                before = []
                break
        if before and toks[j][:2] == ("p", "(") and j and toks[j - 1][1] in ("join", "resolve"):
            parts = "/".join(before).split("/") + parts
    known = []
    for part in parts:
        if part == ".." and known:
            known.pop()
        elif part not in ("", ".", ".."):
            known.append(part)
    have = doc.split("/")
    n = min(len(known), len(have))
    if known[-n:] != have[-n:]:
        return None                                 # another document of that name
    if partial and len(known) < len(have) and not have[-len(known) - 1].endswith(partial):
        return None
    return "path" if len(known) > 1 or len(have) == 1 else "name"


def doc_mention(root, f, doc):
    """How source file f can reach the document: None, "path" or "name" (see
    _doc_in_string). A file the reader cannot lex, and JSX past its whole-line
    comments, counts as written."""
    name, text = os.path.basename(doc), read_text(root, f)
    find = re.compile(r"(?<![\w-])%s(?![\w-])" % re.escape(name))
    if f.endswith((".tsx", ".jsx", ".js")):
        # A line of JSX text opening with `//` or `/*` is text: it reads nothing.
        text = re.sub(r"(?m)^[ \t]*//.*$|^[ \t]*\{?/\*(?s:.*?)\*/", " ", text)
        return "path" if name in text else None
    if not f.endswith(TS_EXTS):
        return "path"
    notes, strings = [], []
    try:
        toks, _ = ts_tokens(text, notes, strings)
    except _Unlexable:
        return "path"
    best = None
    for hit in find.finditer(text):
        at = hit.start()
        if any(a <= at < b for a, b in notes):
            continue
        piece = next((p for p in strings if p[0] <= at < p[1]), None)
        how = _doc_in_string(text, piece, at, name, toks, doc) if piece else "path"
        if how == "path":
            return "path"
        best = best or how
    if best is None and _READS_FILES.search(text) and _BUILDS_DOC_NAME.search(code_text(root, f)):
        return "path"                               # it opens documents by a name made at run time
    return best


_LISTS_DOCS = re.compile(r"""\.md(?:x?['"`)$|/]|\?)""")


class DocReach(object):
    """What the import graph says about documents a file does not name in full.

    `reaching`: a file that knows only the bare name reaches the document when
    some file joined to it by imports, either way and at any distance, can read
    files and supply the folder, by name or by listing. `listers`: the files
    that list a folder of the document looking for documents; no mention shows
    them."""

    def __init__(self, root, files, graph, is_test):
        self.root, self.graph, self.is_test = root, graph, is_test
        self.sources = [f for f in files if f.endswith(TS_EXTS)]
        self.imports, self.reads = None, {}

    def _says(self, n, rx):
        return rx.search(read_text(self.root, n)) is not None and rx.search(code_text(self.root, n)) is not None

    def _reads(self, n):
        if n not in self.reads:
            text = read_text(self.root, n)
            self.reads[n] = any(w in text for w in _READS_WORDS) and _READS_FILES.search(text) is not None
        return self.reads[n]

    def _lists(self, n):
        return self._reads(n) and self._says(n, _LISTS_DIRS) and self._says(n, _REPO_ANCHOR)

    def _lists_docs(self, n):
        return ".md" in read_text(self.root, n) and self._lists(n) and self._says(n, _LISTS_DOCS)

    def _joined(self, nodes):
        """Every file that imports one of nodes, or is imported by one."""
        if self.imports is None:
            self.imports = {}
            for a, by in self.graph.importers.items():
                for b, _ in by:
                    self.imports.setdefault(b, []).append(a)
        down, todo = set(nodes), list(nodes)
        while todo:
            for a in self.imports.get(todo.pop(), ()):
                if a not in down:
                    down.add(a)
                    todo.append(a)
        return down | set(self.graph.reach(set(nodes), 10 ** 6))

    def reaching(self, named, doc):
        """The files of `named` (they know only the bare name) that reach doc."""
        folder = os.path.dirname(doc)
        # Beside the document, or it is read from the working directory.
        out = {f for f in named if not folder or f.startswith(folder + "/")}
        rest = set(named) - out
        if not rest:
            return out
        sources = set(self.sources)
        near = self._joined(rest) & sources         # only these can matter, so only these are read
        readers = {n for n in near if self._reads(n)}
        up = folder.split("/")
        last = re.compile(r"(?<![\w-])%s(?![\w-])" % re.escape(up[-1]))
        full = re.compile(r"(?<![\w-])%s(?![\w-])" % r"[/\\'\"`,\s]+".join(map(re.escape, up[-2:])))
        # A test that lists a folder and looks for no document hands its listing
        # to nobody.
        both = {n for n in readers if self._says(n, last)
                or (self._lists(n) and (not self.is_test(n) or self._lists_docs(n)))}
        out |= rest & self._joined(both)
        rest = (rest - out) & self._joined(readers)
        if rest:                                    # one file names the folder, another reads
            out |= rest & self._joined({n for n in self._joined(rest) & sources if up[-1] in read_text(self.root, n)
                                        and self._says(n, full)})
        return out

    def listers(self, doc):
        folders = [re.escape(x) for x in os.path.dirname(doc).split("/") if x]
        names = re.compile(r"['\"`/](?:%s)(?![\w-])" % "|".join(folders)) if folders else None
        return {n for n in self.sources if self._lists_docs(n) and (names is None or self._says(n, names))}


def self_digest():
    try:
        with open(os.path.abspath(__file__), "rb") as fh:
            return hashlib.sha256(fh.read()).hexdigest()
    except OSError:
        return None


def whole_package_tool(root, files, res, pkg):
    """The runner of a package run whole: its package.json's, else pytest for
    a Python project directory, else go for a module. Anything else is an
    error (`full`), never a target nothing can run."""
    if res is not None and pkg in res.pkg_dirs:
        tool = ts_tool(res, pkg)
        if tool != "unknown":
            return tool
    prefix = (pkg + "/") if pkg else ""
    if any(f.startswith(prefix) and f.endswith(".py") for f in files):
        return "pytest"
    if (prefix + "go.mod") in files:
        return "go"
    raise SelectError("whole package %r has no runner this selector knows" % (pkg or "."))


def base_record(changed, depth, closure=False):
    return {
        "schema": SCHEMA,
        "selector": {"version": SELECTOR_VERSION, "sha256": self_digest()},
        "verdict": "full", "reason": "", "changed_files": sorted(changed),
        "targets": [], "tests": [], "always_run": [], "lint": [],
        "unmapped": [], "skipped_reason": None,
        "depth": None if closure else depth, "closure": bool(closure),
        "e2e": None, "impact": {}, "t2_whole_packages": [],
    }


def select(root, changed, config, lane_script, depth_override=None, closure=False, base_rev=None):
    depth = depth_override if depth_override is not None else config.get("depth", DEFAULT_DEPTH)
    rec = base_record(changed, depth, closure)
    if config.get("routes"):
        rec["e2e"] = {"mode": "full", "routes": [], "specs": [], "grep": None,
                      "reason": "the selection is the full run"}

    # A declared migration / model path is judged by the db adapter, not by
    # the lane rule's "a schema change is full" (#1886): it leaves the lane
    # input, and the adapter answers for it - widening to the owning package,
    # or to `full`, on anything it cannot resolve.
    db = config.get("db")
    db_globs = (db["migrations"] + (db.get("models") or [])) if db else []
    db_changed = [c for c in changed if db_globs and matches_any(c, db_globs)]
    rest = [c for c in changed if c not in db_changed]
    if rest:
        lane, why = lane_verdict(lane_script, rest, root)
        if lane == "none" and db_changed:
            lane, why = "partial", "migration/model files and non-code"
    elif changed:
        lane, why = "partial", "migration/model files only"
    else:
        lane, why = lane_verdict(lane_script, changed, root)
    if lane == "none" and config.get("routes"):
        # The lane rule reads `.mdx` / `.html` as documentation; under a
        # declared app whose routing makes it a page, layout or shell it is UI.
        for r in config["routes"]:
            app = r["app"].strip("/")
            ui = [c for c in rest if c.startswith(app + "/")]
            if ui:
                pages, layouts, shell = derive_routes(app, r["framework"], ui, r.get("map") or [])
                hit = sorted(set(pages) | set(layouts) | shell | {c for c in ui if matches_any(c, r.get("shell") or [])})
                if hit:
                    lane, why = "partial", "%s is a route file of %s" % (hit[0], app)
                    break
    if lane == "none":
        rec.update(verdict="none", reason="lane none: " + why,
                   skipped_reason="no path in the diff is code")
        if rec["e2e"]:
            rec["e2e"] = {"mode": "none", "routes": [], "specs": [], "grep": None, "reason": "lane none"}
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
    all_files = list_files(root)
    files = [f for f in all_files if not matches_any(f, exclude)]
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

    # whole_pkgs: package -> why it widened to the whole package.
    starts, unmapped, whole_pkgs, reasons = set(), [], {}, []

    # Entry hubs: a changed one whose entries the reader can name is selected
    # by those names, not by its importers (see "Entry hubs" above). One it
    # cannot name stays in `rest` and is walked as today.
    narrowed, hub_forced, hub_cut, hub_records = set(), set(), set(), []
    for c in rest:
        hub = next((h for h in config.get("entryHubs") or [] if matches_any(c, [h["glob"]])), None)
        if hub is None:
            continue
        r = entry_hub_change(root, c, hub, base_rev, c in fileset, res)
        if r["names"] is None:
            hub_records.append({"file": c, "kind": hub["kind"], "status": "wide", "names": [],
                                "tests": None, "reason": r["reason"]})
            reasons.append("entry hub %s: import walk (%s)" % (c, r["reason"]))
            continue
        got = entry_hub_tests(root, files, is_test, c, hub, r["names"])
        narrowed.add(c)
        hub_forced |= got
        hub_cut |= set(r["cut"])
        hub_records.append({"file": c, "kind": hub["kind"], "status": "entries",
                            "names": sorted(r["names"]), "tests": len(got), "reason": None})
        reasons.append("entry hub %s: %d entry name(s), %d test(s)" % (c, len(r["names"]), len(got)))
    walk_cut = (hub_cut, narrowed) if hub_cut else None
    go_changed = []
    doc_reach = DocReach(root, files, graph, is_test)
    go_mod_dirs = {os.path.dirname(f) for f in files if os.path.basename(f) == "go.mod"}
    for c in rest:
        if c in narrowed:
            continue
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
            named = readers
            if c.endswith(".md"):
                how = {f: doc_mention(root, f, c) for f in named}
                readers = sorted({f for f in named if how[f] == "path"} | doc_reach.listers(c)
                                 | doc_reach.reaching([f for f in named if how[f] == "name"], c))
                if named:
                    reasons.append("%s: %d file(s) name it, %d can read it" % (c, len(named), len(readers)))
                    if not readers:
                        continue                    # named only in comments, links and messages
            if readers:
                starts.add(c)
                for r in readers:
                    graph.edge(c, r)
                if named:
                    continue                        # a document nothing names still widens below
            if in_go:
                continue
            pkg = res.package_of(c) if res else None
            if pkg is not None and pkg != "":
                whole_pkgs.setdefault(pkg, "%s: no reader found" % c)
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

    impact, forced, e2e_unknown = {}, set(), []
    forced |= hub_forced
    if hub_records:
        impact["entryHubs"] = hub_records
    if db_changed:
        d = db_reach(root, files, db_changed, config, base_rev, res, is_test)
        impact["db"] = d
        starts |= set(d["references"])
        forced |= set(d["migration_tests"]) | set(d["security_tests"])
        for pkg in d["whole_packages"]:
            why = ("unresolved: " + d["unresolved"][0]) if d["unresolved"] else "shared table " + d["shared"][0]
            whole_pkgs.setdefault(pkg, "db: " + why)
            reasons.append("db: whole package %s (%s)" % (pkg or ".", why))
        reasons.append("db: %d object(s), %d referencing file(s)" % (len(d["objects"]), len(d["references"])))

    # The contract stop. The HTTP edge from a backend to its consumers is in no
    # import graph; a committed snapshot equal on base and head proves nothing
    # crossed it. Changed: the consumers of the changed operations join the
    # starts. The contract tests run whenever the backend side is reached.
    runtime = graph.closure_walk()
    far_bound = len(runtime.importers) + len(starts) + 2
    # A narrowed hub is still a changed file to the contract and route stops.
    far = runtime.reach(starts | narrowed, far_bound) if starts or narrowed else {}
    contracts = config.get("contracts") or []
    backend_globs = [g for k in contracts for g in k["backend"]]
    impact["contracts"] = []
    go_code = [g for g in go_changed if g.endswith(".go") and not g.endswith("_test.go")]
    for k in contracts:
        in_play = [n for n in list(far) + go_code if matches_any(n, k["backend"]) and not is_test(n)]
        snap_changed = k["snapshot"] in changed
        if not in_play and not snap_changed:
            continue
        status, ops, why = contract_change(root, k, base_rev)
        entry = {"name": k.get("name") or k["snapshot"], "snapshot": k["snapshot"], "status": status,
                 "operations": ops, "reason": why, "consumers": []}
        forced |= {f for f in files if matches_any(f, k.get("tests") or [])}
        if status == "ops":
            entry["consumers"], blind = op_consumers(root, files, k, ops)
            if blind:
                status = entry["status"] = "all"
                why = entry["reason"] = "%s; no operationId or path literal to find a consumer of %s" % (
                    why, ", ".join(blind[:3]))
        if status == "all":
            entry["consumers"] = [f for f in files if matches_any(f, k["consumers"])
                                  and f.endswith(TS_EXTS + PY_EXTS + GO_EXTS + (".vue", ".svelte"))]
            e2e_unknown.append("contract %s: %s" % (entry["name"], why))
        starts |= set(entry["consumers"])
        impact["contracts"].append(entry)
        reasons.append("contract %s: %s" % (entry["name"], why))

    # Entry hubs stop the walk (#1933, "Entry hubs" above): a declared hub the
    # walk reaches from a changed file it imports is not walked past, and its
    # invariant and own tests run in place of the tests behind it. A hub with
    # none of those is walked through, as before; a changed hub that could not
    # be narrowed is a start, and a start is always walked.
    hub_specs = config.get("entryHubs") or []
    hub_stops = {}
    for f in graph.importers if hub_specs else ():
        if f in fileset and f not in starts and not is_test(f):
            h = next((h for h in hub_specs if matches_any(f, [h["glob"]])), None)
            if h is not None:
                hub_stops[f] = h

    def fed_tests(g, bound, got, f, live):
        """(ids, tests): the entries of ts-entries hub f the walk feeds, and
        the tests behind f that name one, load a file that does, or fetch
        the whole list from its address."""
        reached = {n for n in got if (n in starts or n not in live)
                   and not (walk_cut and n in walk_cut[0] and f in walk_cut[1])
                   and any(i == f for i, _ in g.importers.get(n, ()))}
        names, readers, loops, addresses = entry_hub_feed(root, f, res, reached, starts)
        hit = feed_matcher(root, names)
        behind = {n for n in g.reach({f}, bound - got[f], walk_cut, set(live)) if n in fileset and is_test(n)}
        naming = {n for n in files if n != f and n.endswith(TS_EXTS) and (n in behind or not is_test(n)) and hit(n, is_test(n))}
        shown, asked = ([_Word(x) for x in sorted(xs)] for xs in (readers, loops))
        for n, _ in g.importers.get(f, ()) if shown or asked else ():
            text = read_text(root, n) if n in fileset else ""
            if any(w.search(text) for w in (shown + asked if is_test(n) else shown)) \
                    or re.search(r"\bexport\s*\*", text):
                naming.add(n)
        if addresses:
            # The code behind the hub that asks for the list, and a helper that
            # does so over HTTP: one only tests load. Never the registration.
            fetches = address_matcher(root, addresses)
            after = g.reach({f}, bound - got[f], walk_cut, set(live))

            def for_tests(n, seen):
                if is_test(n) or n in seen:
                    return True
                seen.add(n)
                by = [i for i, _ in g.importers.get(n, ())]
                return bool(by) and all(for_tests(i, seen) for i in by)
            naming |= {n for n in files if n != f and n.endswith(TS_EXTS) and (n in behind or not is_test(n))
                       and fetches(n, is_test(n)) and (n in after or for_tests(n, set()))}
        return names, behind & set(g.reach(naming, bound, walk_cut, set(live)))

    def stopped_reach(g, bound):
        live, through = dict(hub_stops), {}
        while True:
            got = g.reach(starts, bound, walk_cut, set(live))
            hit, wide = {}, {}
            for f in sorted(live):
                if f not in got:
                    continue
                names, t = set(), entry_hub_tests(root, files, is_test, f, live[f], ())
                if not t:
                    wide[f] = "no invariant or own test"
                elif live[f]["kind"] == "ts-entries" and got[f] < bound:
                    try:
                        names, fed = fed_tests(g, bound, got, f, live)
                        t |= fed
                    except _Unlexable as exc:
                        wide[f] = str(exc)
                hit[f] = (names, t)
            if not wide:
                break
            for f, why in wide.items():
                through[f] = (live.pop(f), why)
        for f, (h, why) in sorted(through.items()):
            hub_records.append({"file": f, "kind": h["kind"], "status": "wide", "names": [], "tests": None,
                                "reason": "reached from a changed import; walked through: " + why})
            reasons.append("entry hub %s: walked through (%s)" % (f, why))
        for f, (names, t) in hit.items():
            forced.update(t)
            hub_records.append({"file": f, "kind": live[f]["kind"], "status": "stopped", "names": sorted(names),
                                "tests": len(t), "reason": "reached from a changed import; the walk stops here"})
            reasons.append("entry hub %s: walk stops, %d fed entry name(s), %d test(s)" % (f, len(names), len(t)))
        if hub_records:
            impact["entryHubs"] = hub_records
        return got

    if closure:
        # Unbounded, with a runner config's fan-out only on a direct change
        # (header, "--closure"). A config at distance 0 or 1 is the config
        # itself or a file it names; any test of its package is then reached.
        walk = graph.closure_walk()
        reached = stopped_reach(walk, len(walk.importers) + len(starts) + 1)
        for cfg_file, cfg_tests in graph.fanout.items():
            if reached.get(cfg_file, 2) <= 1:
                for t in cfg_tests:
                    reached.setdefault(t, 2)
            elif cfg_file in reached and cfg_tests and not any(t in reached for t in cfg_tests):
                # The change reaches only what this config's setup runs, and no
                # test of the package: one test of it still runs the setup.
                reached.setdefault(sorted(cfg_tests)[0], 2)
    else:
        reached = stopped_reach(graph, depth)
    e2e_specs = {f for r in config.get("routes") or [] for f in files if matches_any(f, r.get("e2e") or [])}
    tests = {n for n in reached if n in fileset and is_test(n)} | forced
    tests -= e2e_specs   # browser specs are selected by route, below, never by import
    always = {f for f in files if matches_any(f, config.get("alwaysRun") or [])} - e2e_specs
    # A text reader runs beside the always-run tests, but only when a changed
    # file (deleted ones included) is one it reads.
    for e in config.get("textReaders") or []:
        if any(matches_any(c, e["reads"]) for c in changed):
            always |= {f for f in files if matches_any(f, [e["test"]])} - e2e_specs

    if config.get("routes"):
        # A changed code file outside every app and every declared contract
        # backend reaches the UI over an edge nothing here can see when its
        # import closure holds an entry point (a file nothing imports) that is
        # in neither: an undeclared service, a script. That is @smoke.
        apps = tuple(r["app"].strip("/") + "/" for r in config["routes"])
        imps = runtime.importers

        def has_importer(n):
            # A test importing a module does not make it a library: a file
            # only tests import is still an entry point of something.
            return any(not is_test(i) and (not i.startswith("pkg:")
                                           or any(not is_test(j) for j, _ in imps.get(i, ())))
                       for i, _ in imps.get(n, ()))

        for g in go_code:
            # Go is graphed per package, not per file: a Go change outside
            # every app and contract backend has unknown HTTP reach.
            if not g.startswith(apps) and not matches_any(g, backend_globs):
                e2e_unknown.append("%s: a Go change in no contract backend; its HTTP reach is unknown" % g)
        # A UI file no import graph reads (.vue, .svelte, .mdx, a stylesheet,
        # an HTML shell) is still a route root: its page, its layout, the shell,
        # or - reaching none of them - @smoke.
        ui_roots = starts | narrowed | {c for c in rest if c.startswith(apps) and c in fileset
                                  and c.endswith(PAGE_EXTS + UI_ASSET_EXTS) and not is_test(c)
                                  and c not in e2e_specs}
        for s in sorted(starts | narrowed):
            if is_test(s) or s in e2e_specs or not s.endswith(LINT_EXTS + (".vue", ".svelte")):
                continue
            if s.startswith(apps) or matches_any(s, backend_globs):
                continue
            tops = [n for n in runtime.reach([s], far_bound)
                    if not n.startswith("pkg:") and not is_test(n) and not n.startswith(apps)
                    and not matches_any(n, backend_globs) and not has_importer(n)]
            if tops:
                e2e_unknown.append("%s: HTTP reach unknown (entry point %s is in no app and no contract backend)"
                                   % (s, sorted(tops)[0]))
        rec["e2e"] = route_scope(root, files, config["routes"], runtime, ui_roots, e2e_unknown, changed, is_test,
                                  spec_pool=all_files)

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
    # A package widened whole never runs whole HERE (#1904): one T1 command
    # holding a package of thousands of tests ran to the job timeout and
    # turned `ci` red with no test failing. T1 keeps the files selected in it
    # by name - migration and security tests, the import reach - and the
    # package is recorded in `t2_whole_packages` for the full-affected tier,
    # which shards it. The closure walk (`--closure`) IS that tier's
    # selection, so there the package stays a whole target.
    deferred = []
    for pkg in sorted(whole_pkgs):
        key = (whole_package_tool(root, files, res, pkg), pkg)
        if closure:
            targets[key] = set()   # empty = whole package; overrides a file list
        else:
            deferred.append({"tool": key[0], "package": pkg or ".", "reason": whole_pkgs[pkg]})
    if deferred:
        reasons.append("whole in T2, not T1: %s" % ", ".join(d["package"] for d in deferred))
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
        # A test the import graph reached is under `tests` even when alwaysRun or
        # a text reader also names it: it loads the changed module, and a caller
        # that runs `always_run` without coverage would otherwise report every
        # changed line of that module as loaded by no test (IntegrateIT #46269).
        tests=sorted(tests),
        always_run=sorted(always - tests),
        lint=[{"package": k or ".", "files": sorted(v)} for k, v in sorted(lint.items())],
        unmapped=sorted(unmapped),
        t2_whole_packages=deferred,
        impact=impact,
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
        rec.update(verdict="full", reason="selector error (fail-safe): bad arguments %r" % (argv,),
                   e2e={"mode": "full", "routes": [], "specs": [], "grep": None, "reason": "selector error"})
        print(json.dumps(rec, indent=2, sort_keys=True))
        return 0

    root = os.path.abspath(args.root)
    cfg_path = args.config or os.path.join(root, ".github", "ci-select.yml")
    changed = []
    base_rev = None
    config = None
    loading_config = False
    config_broken_here = False
    try:
        if args.base:
            # The merge base: line-level reads (ORM models) and the contract
            # snapshot compare against it. With --changed-files the list still
            # comes from the file, and an unreadable merge base only makes
            # those two adapters widen.
            try:
                base_rev = run(["git", "merge-base", args.base, "HEAD"], root).strip()
            except SelectError:
                if not args.changed_files:
                    raise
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
        loading_config = True
        config, _ = load_config(cfg_path)
        loading_config = False
        rec = select(root, changed, config, args.lane_decision, args.depth, args.closure, base_rev)
    except Exception as exc:  # fail-safe: any error is the full run
        rec = base_record(changed, args.depth if args.depth is not None else DEFAULT_DEPTH,
                          args.closure)
        rec.update(verdict="full", reason="selector error (fail-safe): %s: %s"
                   % (type(exc).__name__, exc))
        # The config itself does not load AND this change edits it: the change
        # broke it. Still write the full record, but exit non-zero so the pull
        # request that broke the config is the one that goes red. Every other
        # pull request keeps the fail-safe full run: the break is not theirs.
        cfg_rel = os.path.relpath(os.path.abspath(cfg_path), root).replace(os.sep, "/")
        if loading_config and cfg_rel in changed:
            config_broken_here = True
            rec["config_error"] = "%s: %s" % (type(exc).__name__, exc)
        if config is None or config.get("routes"):
            # Unknown config is never "no routes declared" (null).
            rec["e2e"] = {"mode": "full", "routes": [], "specs": [], "grep": None,
                          "reason": "selector error: the full run"}
    text = json.dumps(rec, indent=2, sort_keys=True)
    if args.output:
        with open(args.output, "w", encoding="utf-8") as fh:
            fh.write(text + "\n")
    print(text)
    for h in (rec.get("impact") or {}).get("entryHubs") or []:
        # A caller drops stdout and shows the reason of one record at most: a
        # hub that stopped narrowing says so on stderr, in every run's log.
        if h["status"] == "wide" and "walked through" in h["reason"]:
            print(re.sub(r"[\x00-\x1f\x7f%]", " ", "::warning title=test selection::entry hub %s: %s; every test "
                         "behind it is selected" % (h["file"], h["reason"])), file=sys.stderr)
    if config_broken_here:
        print("::error file=%s,title=test selection::this change leaves %s unreadable, so every later pull "
              "request would run its tests in full: %s" % (cfg_rel, cfg_rel, rec["config_error"]), file=sys.stderr)
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
