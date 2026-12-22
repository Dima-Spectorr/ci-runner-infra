# The tiered CI model — published contract

This document is the contract a consuming repository adopts to run the checks
a pull request **needs first** and everything else **once, afterwards**. It
sits on top of [`ci-lane-model.md`](ci-lane-model.md), which decides *how much*
CI a diff deserves; this one decides *in what order*, and how narrow the first
step may be. Epic: [#1796](https://github.com/Dima-Spectorr/ci-runner-infra/issues/1796).

| Tier | When | Runs | Published as |
|---|---|---|---|
| **T0 lane** | every push | `none` / `partial` / `full` | `scripts/ci/lane-decision.sh` |
| **T1 impact** | every push of a pull request | changed tests + importers to depth 2 + declared always-run tests + lint of changed files; with `db` / `contracts` / `routes` declared, the column, contract and route reach, contract snapshot regeneration, changed-line coverage and the browser specs the change reaches | `scripts/ci/select-tests.py` (this page) |
| **T2 full-affected** | after T1 is green | exactly what the repository runs today: package-level build, type-check, lint, test | the consumer's own commands |
| **T3 nightly full** | default branch, daily | everything | the consumer's own schedule |

**T2 at merge time instead of on every push.** As written, T2 runs on every
push whose T1 is green. A repository that sets the merge lane's `full-check`
and `full-workflow` inputs moves T2 out of the push and into its own workflow,
which the lane dispatches **once per head sha, at merge time** — after every
quick check is green — and merges only when it is green on that sha. A red or
replaced push then costs T0 + T1 only. See
[merge-lane.md, "The full tier at merge time"](merge-lane.md#the-full-tier-at-merge-time)
and [`ci-full-suite-at-merge.md`](ci-full-suite-at-merge.md).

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
                        [--changed-files FILE|-] [--depth N | --closure]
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
- `tool` is read from the package's `package.json`: `node-test` when its `test`
  script runs `node --test` (Node's built-in runner), else `vitest` / `jest`
  from its dependencies. Otherwise it is `go` / `pytest`. `unknown` means the
  caller decides: `run-selection.py` refuses it, so pass `t1-command`.
- The exit status is 0 when a document is printed. The verdict is the
  output, so a `set -e` caller cannot be tripped by a verdict it did not expect.
  The one exit 3 is a change that leaves its own config unreadable (invariant 1).

### The invariant

1. **Any error is `full`.** An unreadable config, an unknown config key, a
   missing lane rule, a missing `go` toolchain, a `.go` file that belongs to no
   package: each prints `verdict: full` with `reason: selector error (fail-safe)
   …`. A selector that crashes into "nothing to run" is the failure this tier
   must never have. One exception to exit 0: when the config does not load
   **and the change edits the config**, the selector still writes that `full`
   record but exits 3 with an `::error`, so the pull request that broke the
   config goes red instead of every later pull request silently running in
   full (a malformed `diffCoverage` waiver did that for hours in IntegrateIT,
   #45913). A change that does not touch the config keeps exit 0.
2. **The lane rule is evaluated first, verbatim.** `full`-lane paths (lockfiles,
   CI definitions, toolchain, Dockerfiles, migrations, `tsconfig*.json`,
   `turbo.json`) are `full`; a `none` diff is `none`; an empty diff is `full`.
   The one exception is a path `db` declares: the db adapter answers for it
   (below), and anything it cannot resolve is the owning package or `full`.
   `lane-decision.sh` must sit beside the selector (or be passed with
   `--lane-decision`).
3. **A file no adapter can place widens, never vanishes.** A fixture or
   template is attached to every source file that names its basename; one that
   nothing names selects its whole package; one outside any package is listed
   in `unmapped` and left to T2. A document (`.md`) is attached only to code
   that can read it (selector 1.10.0): a mention in a comment, a link or a
   message, or of another document with the same file name, is dropped. A bare
   name such as `README.md` counts when a file joined to it by imports reads
   files and supplies the folder. Code that lists the document's folder for
   `.md` files is attached without a mention. A mention that cannot be shown
   to be one of these stays a reader, and so does any file that cannot be read
   as code. Other file types keep the plain rule.
4. **T1 never runs a package whole (#1904).** Whatever widens a package to
   "whole" (an unresolved migration statement, a file nothing reads), T1 runs
   only the files selected in it by name — the migration and security tests,
   the import reach — and the package goes in `t2_whole_packages` with its
   reason, for the full-affected tier, which shards it. The closure walk
   (`--closure`, the narrowed T2's own selection) keeps it a whole target. One
   T1 command holding a package of ~2,900 tests ran into the 30-minute job
   timeout and turned `ci` red with no test failing (IntegrateIT#45745).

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
exclude:                       # added to the default excludes; never selected, but
                               # `routes.e2e` still reads their @route: tags
  - "generated/**"
goTags:                        # Go build tags for `go list` and `go test`
  - integration
textReaders:                   # tests that read named files as text (1.3.4)
  - test: "apps/api/src/routes-doc.test.ts"
    reads: ["apps/api/src/routes/**", "docs/api.md"]
entryHubs:                     # list-shaped files: selected by changed entry (1.5.0)
  - glob: "apps/api/src/actions-registry.ts"
    kind: ts-entries           # or json-keys, or harness (1.6.0)
    invariantTests: ["apps/api/src/actions-registry.*.test.ts"]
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
- **`textReaders`** is for a test that reads particular files as TEXT
  (another module's source, a document) instead of importing them. It runs,
  beside the `alwaysRun` tests, only when a changed (or deleted) file matches
  its `reads` globs. One the import graph also reaches is recorded under
  `tests`, not `always_run`: it loads the changed module, so a caller that
  runs `always_run` without coverage still measures it. A test that walks the tree stays in `alwaysRun`: it can
  be affected by a file nobody named. Measured on IntegrateIT (2026-12-19):
  181 `alwaysRun` tests, about 860 s of work on every pull request and a
  large share of why a small change still planned 16 test shards.
- **`hubs`** is for files whose change genuinely reaches everything — a shared
  test server that boots every route, a global setup. Listing one is cheaper
  than raising `depth` for the whole repository.
- **`entryHubs`** is for a list-shaped file nearly every test imports (an
  action registry, a message bundle) whose edits change a few ENTRIES. For a
  changed one the selection is: the tests whose text names a changed entry,
  its `invariantTests` and its own tests (its directory or `__tests__`, file
  name starting with its stem) — in place of the import walk from that file.
  `json-keys`: the leaf keys added, removed or changed between the parsed base
  and head, by dotted path and by last segment. `ts-entries`: each hunk must be
  whole elements of a top-level list or object map, each naming itself (an
  `id`/`name`/`key`/`action`/`actionId`/`route`/`path` string property, a bare
  identifier, a string, a map key, a call's string first argument); import
  edits may only drop bindings or import a module the file did not load before
  (that module's edge into the hub is then not walked). **Anything else is
  today's walk for that file, with the reason in `reason` and
  `impact.entryHubs`**: no `--base`, a file that does not parse, a body-only
  edit, a `...spread`, a changed export, an import now pointing elsewhere, a
  dropped module, an empty name set, or more than 100 names. Measured on
  IntegrateIT #46340: two moved registry entries and three message strings
  had kept 2293 of 2539 and 1335 of 1541 tests. Contracts and `e2e` still see
  the hub as changed. A hub listed in `hubs` too is `full`.
  **A declared hub also stops the walk from a changed file it imports**
  (selector 1.6.0, #1933): reached by the import walk (depth or `--closure`),
  it is not walked past, and its `invariantTests` and own tests run in place
  of the tests behind it (`impact.entryHubs[].status` `stopped`). A hub with
  no such test to run is walked through (`wide`); a changed hub the reader
  could not narrow is walked as before. Contracts and `e2e` still walk past
  every hub.
  **A `ts-entries` hub stops the walk only when the entries the change feeds
  can be named** (selector 1.7.0). Each import the walk reached is followed
  from its bindings, through the hub's own helpers, to the entries that use
  them; their ids are in `names`. Of the tests behind the hub, the ones that
  hold a fed id - as written, inside a URL, or as a tool name with its dots as
  underscores - run too, and so do the ones that load, without passing the
  hub, a file holding it (a constant, a shared harness, a caller). The hub is
  walked through, with the reason in the record, when an import is a
  namespace, side-effect, dynamic, type-only or re-exported one, is used in an
  exported declaration or a top-level statement, or feeds no entry; when a fed
  entry shows no literal `id`/`action`/`actionId`/`route`; when more than 100
  are fed; and when the file does not parse.
  **Another file's entry list counts as entries of the hub** (selector 1.8.0)
  when the hub takes it in as `const X = LIST.map(f)`, every element of LIST
  shows its id, and `f` - and a function LIST is wrapped in - is proven to hand
  each id on. A change behind LIST feeds all its ids, and also selects what
  reads the whole list: the tests behind a hub export computed from it (a scope
  table, the list of ids) and the tests naming a hub function that loops over
  it. A change to LIST's own file is walked through, because it can add, drop or
  re-scope an entry. In a file that is no test, an id counts only in code: a
  comment or a sentence about an action calls nothing.
  **A test that fetches the whole list always runs** (selector 1.9.0) when a
  change feeds any entry. The address is read, not configured: the list is
  followed from the hub into the function it is handed to, and that function's
  `x.get('/path', ...)` or `x.route({ method: 'GET', url })` names it. A test
  behind the hub that holds the address whole - not `<address>/<one id>` - is
  selected, and so is one that loads code behind the hub, or a test helper, that
  asks for it. When the address
  cannot be read (built at run time, a function that is not found, no GET in
  any function taking the list) the hub is walked through, and every
  walked-through hub is a `::warning` on the selector's stderr as well as in
  `reason`. A test naming a hub export computed from the list runs too.
  **Not seen:** a test that builds the id at run time (`'doc.' + verb`), or that
  reaches the list only through an exported hub function that does not loop with
  `for ... of`; those belong in `invariantTests`.
  `kind: harness` declares a file with no entries to read - a test route
  server, a server bootstrap - only to stop the walk there; its own change is
  always the import walk. **It has no entries to follow, so tests behind it
  that call the changed code are not selected**: declare one only where a
  later full run covers them.
- **`goTags`** is for Go packages whose every file sits behind a build tag
  (`//go:build integration`). Without the tag `go list` does not see the
  package, so a change there is `full`. With it, the package is selected and
  T1 runs `go test -tags <tags>`. Names only: letters, digits, `_` and `.`.
- **UI suites (Playwright and similar) are selected by route, not by import**
  — only when the repository declares `routes` (below). Without it they stay
  in T2, as before.
- **Unknown keys are an error (`full`)**, because the likeliest unknown key is a
  typo of a widening one (`alwaysrun:`), and ignoring it would narrow silently.
- The file is parsed with PyYAML when it is importable, otherwise with a strict
  subset parser (mappings of scalars and lists); a construct the subset cannot
  read is an error, never an empty list.
- **The file is read from the pull request's head**, so a pull request can
  reshape its own T1. It cannot turn T1 into a pass: it can never produce
  `none` (only the lane rule can), and it never skips T2. Put
  `.github/ci-select.yml` under CODEOWNERS beside `.github/workflows/`, so a
  narrowing edit gets the same review as a workflow edit.
- **The caller triggers on `pull_request`, never `pull_request_target`.** The
  selector and T1 run the pull request's own code; under
  `pull_request_target` that code would run with the base repository's token
  and secrets.

### Impact selection — `db`, `contracts`, `routes`, `diffCoverage` (#1886)

The import graph sees one edge kind. These four keys add the edges it cannot
see, so a pull request runs every check its change reaches across DB, API and
UI, and nothing else (claude-config `reference/ci-incremental.md` § Impact
selection). Each is per framework, never per repository, and each **widens**
on anything it cannot prove.

```yaml
db:
  migrations: ["packages/db/migrations/**/*.sql"]   # raw SQL, parsed per statement
  models: ["packages/db/src/schema/**"]             # Drizzle *Table(), Prisma model, SQLAlchemy
  migrationTests: ["packages/db/**/migrate*.test.ts"]
  securityTests: ["**/*-rls*.test.ts", "**/*tenant*.test.ts"]
  shared: [audit_log]          # read by another repo, report or ETL
  owner: packages/db           # the package run whole on anything unresolved
contracts:
  - name: api
    snapshot: apps/api/openapi.json   # committed; OpenAPI is compared per operation
    command: pnpm --filter @x/api openapi:emit   # T1 regenerates and diffs it
    backend: ["apps/api/src/**", "packages/domain/**"]
    consumers: ["apps/web/**"]
    tests: ["apps/api/src/contract.test.ts"]
routes:
  - app: apps/web
    framework: next-app        # next-app | next-pages | sveltekit | nuxt | remix | tanstack | map
    e2e: ["e2e/**/*.spec.ts"]
    shell: ["apps/web/src/auth/**", "apps/web/src/styles/global.css"]
    # map: ["src/pages/Users.tsx=/admin/users"]   # framework: map only; globs relative to `app`
    #   a mapped page also reaches the routes nested under its path (it may render their <Outlet>)
    #   the edge from a page into the router is not walked - only when the one non-test file importing
    #   the most pages is a `shell` file, no page, and imports most pages; else nothing is cut;
    #   a page two map entries name (one entry per route) reaches all of its routes;
    #   a splat parent ("/admin/*") reaches its descendant routes
diffCoverage:                  # read by diff-coverage.py after T1's tests
  waivers: ["apps/web/src/legacy/**|#123|2027-01-31"]   # <glob>|<issue>|<expiry>
  # include / exclude / reports: optional globs (defaults: source files, minus
  # tests, generated code, configs, declaration files, migrations)
```

| Key | The change | Selected | Widens to |
|---|---|---|---|
| `db` | a migration or model file | the files naming each touched **table and column**, case-insensitively (SQL text; the ORM identifier and field of every declared model, camelCase included; `SELECT *`, `.select()` and a column-less `INSERT` count as naming every column; `ADD COLUMN … NOT NULL` without a default, `SET NOT NULL` and `DROP DEFAULT` reach every writer; a foreign key reaches the referenced table; a `CREATE FUNCTION`/`PROCEDURE` reaches the code calling it by name and every table its dollar-quoted body reads or writes, and a trigger function also the table a migration attaches its trigger to; `CREATE`/`DROP TRIGGER`, `ALTER`/`DROP FUNCTION` and `GRANT`/`REVOKE … ON FUNCTION` likewise; a `DO` block's statements, read through its PL/pgSQL control words — `DECLARE`, `BEGIN`/`END`, `IF … THEN`/`ELSIF`/`ELSE`/`END IF`, `EXCEPTION WHEN … THEN`, `NULL`, `RAISE`, `RETURN`, `PERFORM` as `SELECT` — and `EXECUTE '<one literal>'` as that literal, as if written plainly; role DDL, `CREATE SCHEMA`, `ALTER SCHEMA … OWNER`, `CREATE`/`ALTER SEQUENCE`, privileges on a schema, sequence, database, type or `ALL FUNCTIONS`/`SEQUENCES IN SCHEMA`, and role membership (`GRANT r TO u`) touch no table (#1904)), walked like any changed file; every `migrationTests`; the `securityTests` naming a touched table, and every one of them when a role or a non-table privilege changed | `owner` (else the migration's package) whole — in T2, see invariant 4 — for a dynamic statement (a `DO` block or function body that runs `EXECUTE` on anything but one literal, a `DO` block in another language, a loop or an assignment in one, a function body that is not dollar-quoted, a trigger function no migration attaches, a view, a type, `GRANT … ON ALL TABLES`, `DROP SCHEMA`, `ALTER SCHEMA … RENAME`, `DROP OWNED`, `DROP SEQUENCE`), a deleted migration, a model line outside any table, or a `shared` table — plus every `securityTests` when anything is unresolved — and `full` when no package owns it |
| `contracts` | anything whose runtime import closure reaches `backend` (a Go file by its path), or the snapshot | the `tests`; when the snapshot differs from the merge base, the consumer files naming a changed operation (its operationId, its whole path, or the literal prefix before its first `{param}`) | every consumer, and `@smoke`, when the snapshot is new, missing, not OpenAPI JSON/YAML (SDL, proto), changed outside the operations (security schemes, servers, base path), or holds a changed operation with no operationId and a path that starts with a parameter |
| `routes` | a UI file (`.vue`, `.svelte`, `.mdx` and stylesheets included, even where the lane rule reads them as documents), or a consumer of a changed operation | the routes whose page or layout module reaches it (file-based routing; `map` only where routing is not - there a page also reaches the routes nested under its path, and its edge into the router - the one `shell` file importing most of the pages - is not walked; anything ambiguous is not cut), and the specs tagged `@route:<path>` with that exact path | `@smoke` (every app's `smokeTag`) on every route: the shell (root layout, `_app`, `root.tsx`, `__root.tsx`, `+layout` at the root, `app.vue`, `layouts/`, plus `shell`), a UI file no route reaches, a route without a spec, a changed code file whose closure has an entry point in no app and no contract `backend` (an undeclared service or script), or a Go change outside every `backend` |

- **A migration leaves the `full` lane only when `db` declares it.** The
  declared paths skip the lane rule and the db adapter answers for them;
  undeclared, a schema path is `full` exactly as before. `lane-decision.sh`
  itself is unchanged.
- **The contract stop compares the COMMITTED snapshot** at the merge base and
  on the head. A pull request that changes an operation's output without
  committing the new snapshot is caught by the contract `tests` (always
  selected when the backend is reached) and, when `command` is declared, by
  T1 regenerating the snapshot and failing on any difference. The stop sees
  shape, not values: behaviour tests must assert values.
- **The record** gains `impact.db` (`objects`, `references`, `unresolved`,
  `shared`, `whole_packages`, `privileges`), `t2_whole_packages` (selector
  1.4.0, #1904), `impact.contracts[]` (`status`
  `equal|ops|all`, `operations`, `consumers`) and `e2e` (`mode`
  `none|routes|smoke|full`, `routes`, `specs`, `grep`) — `null` when `routes`
  is not declared — and `impact.entryHubs[]` (selector 1.5.0: `file`, `kind`,
  `status` `entries|wide|stopped` (1.6.0), `names`, `tests`, `reason`). E2E specs are never unit-test targets.
- **`--closure` keeps the same stops**, so a narrowed T2 never crosses an
  unchanged contract either.
- **`e2e` is `full` on every `full` verdict, selector errors included**; it is
  `null` only when the configuration was read and declares no `routes`.
- **Changed-line coverage — `diff-coverage.py`.** With `diffCoverage`
  declared, T1 runs the selection with `run-selection.py --coverage DIR` (each
  runner writes lcov, Go a coverprofile, with the package's own thresholds
  zeroed: a selection covers a slice by design), then `diff-coverage.py
  --selection … --base … --coverage-dir DIR` writes a copy of the record with
  `diff_coverage` to the artifact `ci-selection-coverage` (never over
  `ci-selection`, which a job running pull-request code must not replace):
  `status` (`pass`, `fail`, `error`, `off`, `not-run`), `uncovered`
  (`{file, lines, why}` per file), `waived`, `expired_waivers`,
  `checked_lines`, `covered_lines`. A changed line of real code that no
  selected test executed fails T1 — a selection miss (widen) or a missing
  test (the PR is not ready) — unless a waiver whose date has not passed
  covers its file. A file no selected test loaded counts every changed code
  line; a type-only TypeScript module counts none. A renamed or moved file
  (git rename detection, default similarity, no copy detection) counts only
  the lines edited at its new path: a pure move counts none. An unreadable or missing
  report is `error`, never a pass. A `full` verdict runs no T1, so it is
  `not-run`; so is a custom `t1-command` that hands its selection to T2
  unrun and writes `$CI_COVERAGE_DIR/deferred` saying why (an empty one is
  `error`).
- **What `tiered-ci.yml` does with them** — runs the `e2e` scope through
  `t1-e2e-command`, regenerates each in-play contract with its `command`, and
  enforces `diffCoverage` — is in [The reusable workflow](#the-reusable-workflow--tiered-ciyml).

---

## Closure — `select-tests.py --closure` (a consumer's package tier, narrowed)

`--closure` walks importers with **no depth bound** and returns the same record
(`"closure": true`, `"depth": null`). It is not a T1 mode. A consumer whose
package-level tier runs every test of every affected package on each pull
request push may use it to run, of each such package, only the tests some
import path from the change reaches (plus `alwaysRun`) — **on the pull request
only, with the whole suite still run on every push to the default branch**, so
anything the import graph misses is caught there, attributed to one merge.

One edge changes meaning under `--closure`: a runner config's fan-out to every
test of its package applies only when the config itself, or a file it names
(setup, global setup), is in the change. Without a bound, the fan-out is
otherwise reached from whatever production code a global setup imports —
measured on IntegrateIT (2026-12-15): a database-template warm-up importing one
feature's schema code made every file of that feature reach all 3,476 tests of
its package, against 486–1,588 through the tests' own imports. A global setup
runs in every run of its package, so any test selected there executes it.

A second edge is dropped under `--closure`: a **type-only import**
(`import type … from`, `export type … from`). Every TypeScript emitter erases
those statements, so a test cannot behave differently because a module it
reaches only through them changed; the package type-check judges them and runs
whole. `import { type A } from` is kept, since under `verbatimModuleSyntax` it
survives as a side-effect import. Measured on IntegrateIT (2026-12-15): a
code-estate change drops from 1,444 to 1,231 tests (−15%), an ask-pipeline
change from 684 to 500 (−27%). A package reached only through code its global
setup imports still runs one of its tests, so the setup itself runs.

Everything else is the bounded walk's: the lane rule, `hubs` and every
fail-safe still answer `full` (= run the package whole), and a file nothing
names still widens to its whole package. A consumer that narrows with it must
fail open to the whole package on any verdict but `targets`.

---

## The reusable workflow — `tiered-ci.yml`

`.github/workflows/tiered-ci.yml` runs the tiers in order. Four jobs:

| Job | Runs on | Does | Skipped when |
|---|---|---|---|
| `select` | `select-runs-on` (GitHub-hosted by default — no pool slot) | lane rule + `select-tests.py`; uploads `ci-selection.json` (artifact `ci-selection`, 30 days) | never |
| `t1` | `runs-on` (pool) | `setup-command`, then lint of changed files (`t1-lint-command`), then each reached contract's snapshot `command` (red when it leaves a diff), then the selected tests (`t1-command`, default `run-selection.py`, with coverage when `diffCoverage` is on), the changed-line coverage gate, and the browser specs the change reaches (`t1-e2e-command`) | verdict is `none` or `full` |
| `t2` | `runs-on` (pool), one leg per `t2-matrix` entry | `setup-command`, then the repository's own command — **exactly what it runs today**; under a `closure` narrowing state, `t2-closure-command` over the closure record instead | verdict `none`; T1 not green; a draft without `force-full` |
| `rollup` | `select-runs-on` | `scripts/ci/tiered-rollup.sh` — a skip is green only where the verdict expects it | never (`!cancelled()`) |

- **T2 never starts on a red T1**, and a superseding push cancels a cheap T1
  instead of the shard matrix.
- **Drafts run T0 + T1 only** and their roll-up is red by design ("T2 runs
  when it is marked ready"), so a draft can never be merged on a T1-only green.
  `force-full` lets a draft run T2.
- **Events other than `pull_request`** (push, schedule, dispatch) get verdict
  `full`: there is no base to narrow against, so the run is T2.
- **`force-full`** skips the selection and runs T2 — wire it to the
  repository's existing `workflow_dispatch` `force_full_ci` input.
- Every job keeps a full clone (`fetch-depth: 0`, no `filter: blob:none`). A
  partial clone's lazy blob fetch failed on a pool for scripts that read blobs
  through git (#1800), and `select` does that too: the impact adapters read the
  base side of changed migrations, models and contract snapshots (#1886).
- The scripts come from the commit the caller's `uses:` line pinned, resolved
  by the same step every reusable workflow here uses (#1555); an unresolvable
  pin fails the run, it never falls back to the default branch.
- **No `concurrency:` in the callee** — a callee group cancels its caller. Keep
  the caller's `cancel-in-progress: true` keyed on the head ref.
- **Impact inputs (#1886).** `t1-e2e-command` runs when the record's `e2e.mode`
  is `routes` or `smoke`, with `CI_E2E_MODE`, `CI_E2E_GREP` (the `@route:` /
  smoke tags to pass to `--grep`) and `CI_E2E_SPECS` set; unset, no browser
  spec runs in T1. The outputs `e2e-mode` and `t2-mode` let a caller's own UI
  job skip on `none` and run everything on `full`.
- **Staged narrowing.** T2 starts package-level. `narrowing-state` (default
  `.github/ci-narrowing.json`) is read from the **base** branch, never the pull
  request, so a pull request cannot narrow its own T2. When it says
  `{"t2": "closure"}` and the verdict is `targets`, `select` also writes
  `ci-selection-t2.json` with `--closure` (the same db, contract and route
  stops) and T2 runs `t2-closure-command` over it (`CI_SELECTION` points at
  it; default `run-selection.py`). The state is written only by the nightly
  ([`selection-miss.yml` with `narrowing: true`](ci-selection-record.md#4-the-caller-your-nightly)):
  package → closure after `clean-days` (30) with no miss (a new
  `ci-selection-miss` issue or a repeat-miss comment on one), none still open,
  and at least `min-t3-runs` (20) finished T3 runs; any miss after the switch
  reverts it to package. The change arrives as a pull request opened by the
  merge App, so it goes through the repository's own CI and review.

### The caller

```yaml
name: pr-check
on:
  pull_request:
  workflow_dispatch:
    inputs:
      force_full_ci: {type: boolean, default: false}

concurrency:
  group: pr-check-${{ github.head_ref || github.run_id }}
  cancel-in-progress: true

permissions:
  contents: read

jobs:
  tiered:
    uses: Dima-Spectorr/ci-runner-infra/.github/workflows/tiered-ci.yml@210c2f27d563c8ad49f5f8c086e35024053669d8 # v5.173.0
    with:
      runs-on: <Repo>                               # the pool label
      setup-command: pnpm install --frozen-lockfile
      t1-lint-command: xargs -a "$CI_LINT_FILES" pnpm exec eslint --
      t2-matrix: >-
        [{"name": "build", "command": "pnpm turbo run build typecheck --affected"},
         {"name": "test 1/2", "command": "pnpm turbo run test --affected -- --shard=1/2"},
         {"name": "test 2/2", "command": "pnpm turbo run test --affected -- --shard=2/2"}]
      force-full: ${{ inputs.force_full_ci == true }}

  # The EXISTING required check, under its existing name. A callee's checks are
  # "<caller job> / <callee job>", so none of them can be it; this job reads the
  # call's result, which is red whenever the callee's roll-up is red.
  ci:
    name: CI
    needs: tiered
    if: ${{ !cancelled() }}
    runs-on: ubuntu-latest
    timeout-minutes: 5
    permissions: {}
    steps:
      - env:
          RESULT: ${{ needs.tiered.result }}
          ROLLUP: ${{ needs.tiered.outputs.rollup }}
        run: |
          echo "tiered: $RESULT — $ROLLUP"
          [ "$RESULT" = success ]
```

The branch ruleset and the merge lane's `required-checks` keep naming `CI`;
nothing about the merge path changes.

| Input | Default | |
|---|---|---|
| `runs-on` | — (required) | pool label for T1/T2; one label or a JSON array in a string |
| `select-runs-on` | `ubuntu-latest` | selection and roll-up |
| `setup-command` | `''` | before T1 and every T2 leg |
| `t1-command` | `''` → `run-selection.py` | reads `$CI_SELECTION` |
| `t1-lint-command` | `''` (no T1 lint) | reads `$CI_LINT_FILES` (one repository-relative path per line) |
| `t2-command` / `t2-matrix` | one is required (none with `t2-external`) | today's run; the matrix is `[{name, command}]` |
| `t2-external` | `false` | the caller runs T2 itself — see below |
| `force-full` | `false` | skip selection; lets a draft run T2 |
| `go-version-file` | `''` | a `go.mod` path: select, T1 and T2 install that Go (`actions/setup-go`, no Actions cache) first. **Required for Go**: the pool image has no Go, and selection runs with `GOTOOLCHAIN=local`, so without it every Go change is `full` |
| `config` | `.github/ci-select.yml` | |
| `lane-code-inputs` | `''` | `LANE_CODE_INPUTS` for the lane rule |

Outputs: `verdict` (`none` / `targets` / `full`), `rollup`
(`ok:<reason>` / `fail:<reason>`), `t1` (T1's job result) and `run-t2`
(`true` when T2 should run: selection succeeded, the verdict is `full` or T1
is green, and the pull request is not a draft unless `force-full`). T1 is bounded at 30 minutes and each T2 leg
at 120 (literal, because the runner-policy gate refuses a computed bound); a
repository whose legs run longer splits them in `t2-matrix`.

### When T2 is not one command — `t2-external`

A repository whose T2 is many different jobs — a different runner per job, a
service container, a database per job, shards that feed a coverage job — cannot
put it in one `runs-on` and a command list. It sets `t2-external: true`. This
workflow then runs T0 + T1 only, and its `rollup` proves those (its own T2 must
be skipped). The caller keeps its T2 jobs, gates each on `run-t2`, and folds
them into its own required check:

```yaml
jobs:
  tiers:
    uses: Dima-Spectorr/ci-runner-infra/.github/workflows/tiered-ci.yml@210c2f27d563c8ad49f5f8c086e35024053669d8 # v5.173.0
    with:
      runs-on: <your pool label>
      t2-external: true
  integration:                       # one of the caller's own T2 jobs
    needs: tiers
    if: needs.tiers.outputs.run-t2 == 'true'
    runs-on: <whatever this job needs>
    steps: [ ... ]                   # unchanged
  CI:                                # the required check, same name as today
    needs: [tiers, integration]
    if: ${{ !cancelled() }}
    runs-on: ubuntu-latest
    steps:
      - env:
          ROLLUP: ${{ needs.tiers.outputs.rollup }}
          RUN_T2: ${{ needs.tiers.outputs.run-t2 }}
          T2: ${{ needs.integration.result }}
          DRAFT: ${{ github.event.pull_request.draft == true }}
        run: |
          case "$ROLLUP" in ok:*) ;; *) echo "$ROLLUP"; exit 1 ;; esac
          # A draft skips T2 and must not report green, or marking it ready
          # would merge it on T1 alone (the built-in roll-up refuses it too).
          if [ "$DRAFT" = true ] && [ "$T2" != success ]; then echo "draft: T2 runs when ready"; exit 1; fi
          # T2 is required whenever it should have run; a skip is green only when it should not.
          if [ "$RUN_T2" = true ]; then [ "$T2" = success ]; else [ "$T2" = skipped ]; fi
```

Every T2 job goes in that `needs:` and gets the same `run-t2` line. `rollup`
alone is not a merge gate in this mode: it says T1 is green, not that T2 is.

### Adopting it standalone

The reusable workflow (#1798) checks out this repository at the pinned commit,
so both files come with it. A repository calling the selector from its own
workflow pins both files to a COMMIT and checks both digests, exactly like the
lane rule:

```yaml
      - id: select
        run: |
          set -euo pipefail
          sha=210c2f27d563c8ad49f5f8c086e35024053669d8   # v5.173.0
          base="https://raw.githubusercontent.com/Dima-Spectorr/ci-runner-infra/$sha/scripts/ci"
          curl -fsSL -o /tmp/lane-decision.sh "$base/lane-decision.sh"
          curl -fsSL -o /tmp/select-tests.py "$base/select-tests.py"
          sha256sum -c - <<'SUMS'
          41353ace4703a96b200d74920c03e401bfed65203fd697fe04e797756eaee5cc  /tmp/lane-decision.sh
          479e62f79d100436fe0040f05950e361c5635bd094dbc0978021288491be7689  /tmp/select-tests.py
          SUMS
          python3 /tmp/select-tests.py --base "origin/$GITHUB_BASE_REF" \
            --lane-decision /tmp/lane-decision.sh --output ci-selection.json >/dev/null
          echo "verdict=$(jq -r .verdict ci-selection.json)" >> "$GITHUB_OUTPUT"
```

The checkout needs the commit graph for the merge base:
`fetch-depth: 0`. Keep a full clone when `ci-select.yml` declares `db` or
`contracts`: those adapters read base-side blobs through git (#1886). Otherwise
add `filter: blob:none` only if every step in that job has run green on it
([#1800](https://github.com/Dima-Spectorr/ci-runner-infra/issues/1800)).
