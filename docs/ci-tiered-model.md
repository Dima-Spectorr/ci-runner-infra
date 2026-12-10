# The tiered CI model — published contract

This document is the contract a consuming repository adopts to run the checks
a pull request **needs first** and everything else **once, afterwards**. It
sits on top of [`ci-lane-model.md`](ci-lane-model.md), which decides *how much*
CI a diff deserves; this one decides *in what order*, and how narrow the first
step may be. Epic: [#1796](https://github.com/Dima-Spectorr/ci-runner-infra/issues/1796).

| Tier | When | Runs | Published as |
|---|---|---|---|
| **T0 lane** | every push | `none` / `partial` / `full` | `scripts/ci/lane-decision.sh` |
| **T1 impact** | every push of a pull request | changed tests + importers to depth 2 + declared always-run tests + lint of changed files | `scripts/ci/select-tests.py` (this page) |
| **T2 full-affected** | after T1 is green | exactly what the repository runs today: package-level build, type-check, lint, test | the consumer's own commands |
| **T3 nightly full** | default branch, daily | everything | the consumer's own schedule |

**Nothing is weakened.** T2 and T3 run what consumers run today. T1 only
decides what runs *first*, so a red result arrives in minutes and the expensive
stage never starts on a push that is already red. A selection may be widened —
by a declaration, by a hub, by an AI reviewer adding checks — and is never
narrowed by anything but the deterministic rule below.

## Why

Measured on IntegrateIT on 2026-12-10 (last 500 merged pull requests, 1,314
`pr-check` runs, 2,644 self-hosted runner-hours in ~3.5 days):

- 83% of pull requests touch `apps/admin-api` (3,084 test files). Selection is
  per package, so a one-file change runs all of them on 9–18 shards: median 103
  runner-minutes of tests.
- 47% of runner time went to runs that never merged: red runs whose test shards
  kept burning after a changed-file test had already failed (679 h), and runs
  superseded by a newer push (281 h).
- Of 45 sampled red test runs, the failing test was a test the pull request
  changed (36), a direct importer of a changed file (6), a repository-wide guard
  test (2) or a time-ceiling breach on a changed file (1). **None needed the deep
  transitive set.** "Changed tests + importers to depth 2 + always-run" caught
  44–45 of 45 with ~28 tests (median).

The full transitive closure is not a usable first tier there: a test helper
boots the whole server, so the closure is ~65% of the suite. That is why the
selector walks a bounded **depth**, and why `vitest related` /
`jest --findRelatedTests` (both unbounded closures) are not used.

---

## T1 — `select-tests.py`

```
python3 select-tests.py [--root DIR] [--config FILE] [--base REF]
                        [--changed-files FILE|-] [--depth N]
                        [--lane-decision FILE] [--output FILE]
```

Reads the changed files (`git diff --no-renames --name-only` from the merge base
of `--base` and `HEAD`, or a list), prints one JSON document:

```json
{
  "schema": 1,
  "selector": {"version": "1.0.0", "sha256": "…"},
  "verdict": "targets",
  "reason": "depth-2 import graph from 3 changed file(s)",
  "changed_files": ["apps/api/src/routes/users.ts", "…"],
  "targets": [
    {"tool": "vitest", "package": "apps/api", "files": ["src/routes/users.test.ts", "…"]},
    {"tool": "go", "package": ".", "files": ["./pkg/a", "./cmd/c"]},
    {"tool": "pytest", "package": ".", "files": ["tests/test_core.py"]}
  ],
  "tests": ["apps/api/src/routes/users.test.ts"],
  "always_run": ["apps/api/src/repo.guard.test.ts"],
  "lint": [{"package": "apps/api", "files": ["src/routes/users.ts"]}],
  "unmapped": [],
  "skipped_reason": "tests further than 2 import hop(s) from the change … run in the full-affected tier",
  "depth": 2
}
```

| `verdict` | Meaning | T1 does |
|---|---|---|
| `none` | the lane rule says no path is code | nothing; T2 is skipped too |
| `targets` | a bounded selection | runs `targets[]`, lints `lint[]` |
| `full` | the selection cannot be trusted or narrowed | skips straight to T2 (T1 would be T2) |

- `files` is relative to `package`. **An empty `files` list means every test in
  that package** — the adapter could not narrow below it and `reason` says why.
- `tool` is read from the package's `package.json` (`vitest`, `jest`), or is
  `go` / `pytest`; `unknown` means the caller decides.
- The exit status is always 0 when a document is printed. The verdict is the
  output, so a `set -e` caller cannot be tripped by a verdict it did not expect.

### The invariant

1. **Any error is `full`.** An unreadable config, an unknown config key, a
   missing lane rule, a missing `go` toolchain, a `.go` file that belongs to no
   package: each prints `verdict: full` with `reason: selector error (fail-safe)
   …`. A selector that crashes into "nothing to run" is the failure this tier
   must never have.
2. **The lane rule is evaluated first, verbatim.** `full`-lane paths (lockfiles,
   CI definitions, toolchain, Dockerfiles, migrations, `tsconfig*.json`,
   `turbo.json`) are `full`; a `none` diff is `none`; an empty diff is `full`.
   `lane-decision.sh` must sit beside the selector (or be passed with
   `--lane-decision`).
3. **A file no adapter can place widens, never vanishes.** A fixture or
   template is attached to every source file that names its basename; one that
   nothing names selects its whole package; one outside any package is listed
   in `unmapped` and left to T2.

### Adapters — one per language, never per repository

| Language | Graph | Edges |
|---|---|---|
| TS / JS | static, file level | `import … from`, `import type`, `export … from` (barrels), side-effect `import 'x'`, literal `import('x')`, `require`, `vi.mock` / `jest.mock` / `importActual` / `requireActual`; relative paths, `.js`→`.ts` ESM specifiers, `tsconfig` `paths` (JSONC, `extends` followed), `package.json` `imports` (`#x`), workspace packages by name (entry resolved, `dist/`→`src/`); a `vitest`/`vite`/`jest` config reaches every test in its package and the setup files it names |
| Python | static, file level | `import a.b`, `from a.b import c`, relative `from ..x import (…)` (multi-line), parent `__init__.py`; `conftest.py` reaches every test under its directory |
| Go | package level, **full reverse closure** | `go list -e -json ./...` per module, `Imports` + `TestImports` + `XTestImports` — ported from Specaria-Platform `tools/ci-affected`; testdata/embeds attributed to the enclosing package |

`depth` bounds the file-level graphs (TS/JS, Python). Go keeps the closure: a
Go package compiles and tests as a unit, the closure is what `go test` would
have to rebuild anyway, and it is the rule Specaria-Platform already runs.

### `.github/ci-select.yml` — repository facts, and only those

```yaml
version: 1
depth: 2                       # import hops from a changed file; 0..10
alwaysRun:                     # tests that read the tree rather than import it
  - "**/*.guard.test.ts"
hubs:                          # a change here is the full run
  - "apps/api/src/test-support/**"
testGlobs:                     # replaces the defaults below when given
  - "**/*.test.ts"
exclude:                       # added to the default excludes
  - "generated/**"
```

Globs are repository-relative with `/` separators: `*` stays inside one path
segment, `**` crosses segments (and matches none), `?` is one character,
`{a,b}` alternates. Default `testGlobs`: `*.test.*` / `*.spec.*` / `__tests__/`
for TS/JS, `test_*.py` / `*_test.py`, `*_test.go`. Default excludes:
`node_modules`, `dist`, `build`, `coverage`, `.turbo`, `vendor`, `.venv`,
`__pycache__`.

- **`alwaysRun`** is for tests whose dependency is not an import: scanners and
  guards that walk the filesystem, contract tests reading a document. In the
  IntegrateIT sample these were 2 of 45 failures and no import graph can find
  them.
- **`hubs`** is for files whose change genuinely reaches everything — a shared
  test server that boots every route, a global setup. Listing one is cheaper
  than raising `depth` for the whole repository.
- **Unknown keys are an error (`full`)**, because the likeliest unknown key is a
  typo of a widening one (`alwaysrun:`), and ignoring it would narrow silently.
- The file is parsed with PyYAML when it is importable, otherwise with a strict
  subset parser (mappings of scalars and lists); a construct the subset cannot
  read is an error, never an empty list.

### Adopting it standalone

The reusable workflow (#1798) checks out this repository at the pinned commit,
so both files come with it. A repository calling the selector from its own
workflow pins both files to a COMMIT and checks both digests, exactly like the
lane rule:

```yaml
      - id: select
        run: |
          set -euo pipefail
          sha=<40-char-commit-sha>
          base="https://raw.githubusercontent.com/<org>/ci-runner-infra/$sha/scripts/ci"
          curl -fsSL -o /tmp/lane-decision.sh "$base/lane-decision.sh"
          curl -fsSL -o /tmp/select-tests.py "$base/select-tests.py"
          sha256sum -c - <<'SUMS'
          <sha256>  /tmp/lane-decision.sh
          <sha256>  /tmp/select-tests.py
          SUMS
          python3 /tmp/select-tests.py --base "origin/$GITHUB_BASE_REF" \
            --lane-decision /tmp/lane-decision.sh --output ci-selection.json >/dev/null
          echo "verdict=$(jq -r .verdict ci-selection.json)" >> "$GITHUB_OUTPUT"
```

The checkout needs the commit graph for the merge base:
`fetch-depth: 0` with `filter: blob:none`
([#1800](https://github.com/Dima-Spectorr/ci-runner-infra/issues/1800)).
