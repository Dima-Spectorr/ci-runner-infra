# The selection record and the nightly miss check

Part of the tiered CI model ([#1796](https://github.com/Dima-Spectorr/ci-runner-infra/issues/1796));
this page is [#1799](https://github.com/Dima-Spectorr/ci-runner-infra/issues/1799).
The fast tier (T1) runs a bounded slice of the suite. Its one dangerous failure
is a test it skipped that breaks. T2 and T3 still run everything, so a miss
costs time and never correctness. This page covers how a miss is detected,
filed and fed back into `.github/ci-select.yml`.

## 1. The record: `ci-selection.json`

Every tiered pull-request run uploads one artifact named **`ci-selection`**. It
holds `ci-selection.json`, which is the selector's output unchanged:

| field | type | meaning |
|---|---|---|
| `schema` | `1` | record version |
| `selector` | `{version, sha256}` | the selector that decided |
| `verdict` | `none` \| `targets` \| `full` | what T1 did |
| `reason` | string | why |
| `changed_files` | string[] | repository-relative, the diff the decision read |
| `targets` | `{tool, package, files[]}`[] | what T1 ran; `files` is relative to `package`, and an **empty `files` is the whole package** — only in the closure record (`ci-selection-t2.json`) from selector 1.4.0 |
| `tests` | string[] | repository-relative test files T1 selected |
| `always_run` | string[] | repository-relative, from `alwaysRun` |
| `lint` | `{package, files[]}`[] | lint of changed files |
| `unmapped` | string[] | changed files no adapter could place (left to T2) |
| `t2_whole_packages` | `{tool, package, reason}`[] | packages the selection widened whole (an unresolved migration statement, a file nothing reads) that T1 did **not** run whole (#1904, selector 1.4.0). T1 ran only the files selected in them by name; the full-affected tier runs them whole, sharded. The closure record lists none: it runs them as whole targets |
| `skipped_reason` | string | what T1 left to T2, in words |
| `depth` | int | import hops used |
| `closure` | bool | the unbounded walk (`--closure`) |
| `impact` | object | what the db and contract adapters resolved (#1886), as listed in [ci-tiered-model.md § Impact selection](ci-tiered-model.md#impact-selection--db-contracts-routes-diffcoverage-1886): `db.objects` (`{table, column}`, `*` = the whole table), `db.references`, `db.unresolved`, `db.shared`, `db.whole_packages`, `contracts[].status` (`equal`, `ops`, `all`), `operations`, `consumers`; `entryHubs[]` (selector 1.5.0): `file`, `kind`, `status` (`entries` = selected by the changed entry `names`, `tests` of them; `wide` = walked as any file, `reason` says why) |
| `e2e` | object \| null | route scope: `mode` (`none`, `routes`, `smoke`, `full`), `routes`, `specs`, `grep`; `null` when the repository declares no `routes` |
| `diff_coverage` | object | when `diffCoverage` is declared, T1 writes a copy of the record with this field to its own artifact, `ci-selection-coverage`: `status`, `uncovered`, `waived`, `expired_waivers` (same section). `ci-selection` itself stays as `select` wrote it, because T1 runs the pull request's code |

What each verdict means for the run:

| `verdict` | ran |
|---|---|
| `targets` | T1 ran `targets`; T2 (the repository's full package-level run) ran after T1 was green |
| `full` | T2 only |
| `none` | nothing |

## 2. The miss check: `scripts/ci/selection-miss.py`

The nightly full run (T3) on the default branch calls it after its tests. For
every **failing test**:

1. **Name the test.** JUnit XML from vitest, jest (jest-junit), pytest
   (`--junitxml`) and go-junit-report are read: testcase `file`, testsuite
   `file`/`filepath`, testcase `classname`, testsuite `name`, in that order. The
   first that resolves against the repository tree wins. vitest's
   package-relative path, jest's absolute path, pytest's dotted module and Go's
   import path each resolve as a **suffix** of a repository path. A Go test is
   named by its package directory. A suite that failed to load (errors, no
   cases) is a failing test. `--failed-list` takes plain paths instead.
2. **Find the window.** It covers pull requests merged into the default branch
   since the last **green** run of the nightly workflow (`--t3-workflow`,
   which defaults to the caller). `--since` overrides that. With no green run
   at all, the window is the last `--window-days` (7).
3. **Read each record.** The check reads the `ci-selection` artifact of the
   newest `pull_request` run of the PR's head commit, filtered to
   `--tiered-workflow` when given. A PR with no readable record (an expired
   artifact, or a repository not yet on tiered CI) is `unknown`, and its
   changed files are read from the PR instead.
4. **Classify** the test against each record:

   | class | when |
   |---|---|
   | `hit` | the test is in `tests` or `always_run`, or inside a target: equal to `package/file`, under a `package` whose `files` is empty, the file of a selected Go package directory, or under a Go `./x/...` |
   | `t1-miss` | `verdict: targets` and none of the above |
   | `t2` | `verdict: full`, or the test's package is in `t2_whole_packages`, so T1 had no say |
   | `none-miss` | `verdict: none`: nothing ran. This is the worst kind |
   | `unknown` | no record |

5. **Attribute** the failing test. These are the rules, applied in order:

   - **explained.** If ANY PR in the window would have run the test in T1, it
     is not a miss: selection worked, and the failure is an interaction or a
     flake. Nothing is filed.
   - **plausible.** A PR plausibly caused the failure when it changed the
     test itself, any file under the test's package root, or any file at the
     repository root (a lockfile or a config reaches everything). The package
     root is the deepest `targets[].package` in any record that contains the
     test. Otherwise it is the first two segments of a deep path
     (`apps/api/…`), or the first segment of a shallower one. This rule is
     deliberately generous: a wrong guess costs an extra issue, never a lost
     one.
   - **miss.** At least one plausible PR has a record classed `t1-miss` or
     `none-miss`. It is FILED, as `none-miss` when any such PR said `none`,
     even if other plausible PRs have no record.
   - **t2-covered.** Every plausible PR with a record said `full`. Nothing is
     filed.
   - **unknown.** Plausible PRs exist but none has a record. Nothing is filed.
   - **unattributed.** Nothing in the window plausibly reaches the test. It
     goes in the job summary and is not filed.

   Every failing test and its outcome are written to the job summary, filed or
   not.

## 3. The issue

The check files in the **consumer** repository, labelled `ci-selection-miss`.
It creates the label when it is missing. There is one issue per test:

- **Title:** `ci-selection-miss: <test path>`
- **Body, line 1:** `<!-- ci-selection-miss:<sha256(test)[:16]> -->`. This is
  the identity marker that dedupe matches against open issues.
- **Body, line 2:** `<!-- ci-selection-miss-prs:<hash>:<PR numbers> -->`. This
  is the occurrence marker.
- a table of the PRs with their verdict and class, plus the nightly run URL
- the **proposed `.github/ci-select.yml` entry**:
  - `alwaysRun: - "<test>"` when the change reached the test by being read.
    That is the case when no changed file is code an import graph follows,
    when the verdict was `none`, or when the test's name says it scans
    (`guard`, `scan`, `contract`, `policy`, `lint`, `drift`, `snapshot`,
    `golden`).
  - otherwise `hubs: - "<changed file>"`, naming the changed code file that
    shares the longest path prefix with the test.
- the record excerpt of each missing PR, collapsed
- the line *"An agent may draft the pull request adding this line; the
  normal merge lane accepts it."*

When an open issue already carries the identity marker, the check comments on
it instead of opening a new one. It skips the comment when that issue already
carries the same occurrence marker, so a red nightly that stays red files once.
A closed issue is not matched, so a recurrence after the fix opens a new one.

`--dry-run` prints every issue and comment it would write and files nothing.
The exit status is 0 whatever the check finds: a miss is an issue, not a second
red, because the nightly is already red. It is 1 only when the inputs or the
API could not be read.

## 4. The caller: your nightly

```yaml
name: nightly
on:
  schedule: [{cron: "17 2 * * *"}]
  workflow_dispatch:

permissions:
  contents: read

jobs:
  test:
    runs-on: <your pool label>
    timeout-minutes: 60
    permissions:
      contents: read
    steps:
      # … run the FULL suite with JUnit output, e.g.
      #   vitest run --reporter=default --reporter=junit --outputFile.junit=junit/vitest.xml
      #   pytest --junitxml=junit/pytest.xml
      #   go test -json ./... | go-junit-report -parser gojson > junit/go.xml
      - uses: actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1
        if: ${{ !cancelled() }}
        with:
          name: junit-nightly
          path: junit/

  selection-miss:
    needs: test
    if: ${{ !cancelled() && needs.test.result == 'failure' }}
    uses: Dima-Spectorr/ci-runner-infra/.github/workflows/selection-miss.yml@210c2f27d563c8ad49f5f8c086e35024053669d8 # v5.173.0
    permissions:
      contents: read
      actions: read
      pull-requests: read
      issues: write
    with:
      junit-artifact: junit-*
      tiered-workflow: pr-check.yml   # YOUR pull-request workflow that uploads ci-selection
      dry-run: false                  # true for the first week
```

- Pin the `uses:` line to a COMMIT. The workflow reads that same commit from
  your `uses:` line to check out its script (#1556). Leave
  `implementation-ref` unset.
- `t3-workflow` defaults to the calling workflow, so the window starts at this
  nightly's own last green run.
- The job makes API calls only. It does not check out your repository and
  builds nothing, so a small Linux label is enough (`runs-on`, which defaults
  to `ubuntu-latest`).
- Do not declare a workflow-level `concurrency` group named
  `selection-miss` in the caller. A caller holding the group its callee asks
  for fails the job in one second, with no log.
- **Staged narrowing (#1886).** Set `narrowing: true` to let this job decide
  the repository's T2 narrowing state (`narrowing-state-file`, default
  `.github/ci-narrowing.json`; `clean-days` 30, `min-t3-runs` 20). It must then
  run on every nightly, green or red: use `if: ${{ !cancelled() }}`, or a clean
  month is never seen. Pass the merge App's `app-id` and `app-private-key`
  secrets; the job's permissions stay as above. The state changes through a
  pull request the App opens with its own token, because a `GITHUB_TOKEN`
  push starts no CI. `tiered-ci.yml`
  reads the file from the base branch ([staged narrowing](ci-tiered-model.md#the-reusable-workflow--tiered-ciyml)).

## 5. Closing the loop

An agent or a person adds the proposed line to `.github/ci-select.yml` in a
normal pull request. When the hub or always-run entry merges, the next PR
touching that file selects the test in T1. Close the issue with that PR
(`Closes #N`). The weekly miss rate (`docs/ci-measure.md`) is the number of
these issues per PR that had a `targets` verdict.
