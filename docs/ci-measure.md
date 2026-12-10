# Measuring pull-request CI: runner-hours, waste, time-to-first-red, miss rate

Two scripts measure CI cost before and after a change to a repository's CI,
such as adopting the tiered model
([#1796](https://github.com/Dima-Spectorr/ci-runner-infra/issues/1796)). The
same method runs on every repository, and nothing in them names a workflow, a
job or a path.

```
python3 scripts/ci/measure/collect-pr-ci.py  OWNER/REPO OUTDIR [N] [--days D] [--no-selection]
python3 scripts/ci/measure/analyze-pr-ci.py  OUTDIR [--json report.json] [--t1-job RE] [--t2-job RE]
```

## Collect

`collect-pr-ci.py` reads, through `gh`:

| file | what |
|---|---|
| `prs.json` | the last `N` merged PRs (default 500), or every PR merged in the last `--days`, with files and sizes (GraphQL) |
| `runs.json` | every `pull_request` workflow run between the opening of the oldest PRs and the last merge |
| `jobs.json` | each relevant run's jobs: timings, conclusion, labels, runner group, steps |
| `selection.json` | each relevant run's `ci-selection` record, or `null` ([`ci-selection-record.md`](ci-selection-record.md)) |
| `issues.json` | `ci-selection-miss` issues created in the window |

- **Strictly sequential.** The script makes one `gh` call at a time and never
  starts a pool or a background process. Parallel `gh` processes exhausted
  the paging file of the workstation this was first run on, and a burst also
  trips the API's secondary rate limit. Do not parallelise it.
- **Resumable.** Each file is written once. `runs.partial.json` checkpoints
  the runs listing per window, and `jobs.json` and `selection.json` checkpoint
  every 50 runs. Re-run the same command to continue after an interruption or
  a rate limit. To refresh a file, delete it.
- **The 1,000-result cap.** The Actions runs API returns at most 1,000 runs
  per query, whatever the paging. Runs are therefore listed in 6-hour windows,
  and a window that reports more than 1,000 is halved until it does not.
- Each call is bounded at 120 s. A failed call is logged and is not cached,
  so the next run retries it.
- **Cost.** One call per run for jobs, plus one per run (and one per record)
  for selection. 500 PRs on a busy monorepo is about 1,300 runs and takes tens
  of minutes. A REST rate limit of 5,000 calls per hour is the real ceiling,
  so `--no-selection` halves the calls where no record exists yet.

## Analyze

`analyze-pr-ci.py` prints, and with `--json` writes:

| measure | definition |
|---|---|
| runner-hours | sum of job durations, skipped jobs excluded; the self-hosted share excludes jobs on GitHub-hosted runners (runner group `GitHub Actions`, or a `ubuntu-/windows-/macos-` label) |
| per merged PR | median / p90 / mean of runner-minutes per PR with runs |
| red share | runner time in runs that ended `failure` with a failed job |
| superseded share | runner time in runs cancelled while a later run of the same PR had a different head commit |
| flaky | a red run followed by a green run on the **same** commit |
| time-to-first-red | per red run, from the run's creation to the completion of its first failed job |
| selection verdicts | count of `none` / `targets` / `full` records |
| miss rate | `ci-selection-miss` issues created in the window ÷ PRs with at least one `targets` record |
| T1 saved | (runs that skipped T2: `targets` that went red in T1, plus `none`) × median T2 minutes, minus the T1 minutes spent on runs that ran T2 anyway |

T1 and T2 jobs are recognised by name. The defaults are `\bT1\b` and `\bT2\b`.
Pass `--t1-job` / `--t2-job` regexes when the workflow names them differently.
The saving is an **estimate**: it prices a skipped T2 at the median T2 run in
the same window.

## The weekly metric

Run this once a week per repository with the same window:

```
python3 scripts/ci/measure/collect-pr-ci.py OWNER/REPO out/REPO-2026-W50 --days 7
python3 scripts/ci/measure/analyze-pr-ci.py out/REPO-2026-W50 --json out/REPO-2026-W50/report.json
```

`.github/workflows/ci-measure.yml` does this every Monday for each repository
in the `CI_MEASURE_REPOS` variable (space-separated `OWNER/REPO`), with the
merge App's token. Each report lands in the run summary and in the
`ci-measure` artifact (90 days). Run it by hand with `workflow_dispatch` and
a `repos` input.

Compare the `report.json` files week over week. The epic's before/after
numbers are runner-hours per merged PR, the red + superseded share and
time-to-first-red, and they must come from these scripts on both sides.
