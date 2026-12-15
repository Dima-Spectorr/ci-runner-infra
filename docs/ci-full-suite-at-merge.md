# Full suite at merge time — spec + plan (DRAFT, awaiting approval)

Status: Step 1 implemented in the pull request that closes #1839 (approved 2026-12-14); step 3 (batching) in the one that closes #1840. First consumer: IntegrateIT. Extends
[`ci-tiered-model.md`](ci-tiered-model.md) and [`merge-lane.md`](merge-lane.md).

## Problem (measured, IntegrateIT, 2026-12-13 → 14, ~130 PRs/day)

- Every push runs the whole affected-package suite. 83% of PRs touch admin-api,
  so even a 1-line change runs 9 shards × 10–13 min ≈ 90 runner-minutes.
- PR check: p50 21 min, p90 36 min. Open → merged: p50 35 min, p90 111 min.
  CI green → merged: 1.4 min (the merge lane is not the bottleneck).
- T1 (impact tests, ~6 min) already exists, but runs **beside** the full suite,
  not instead of it. In 60 of 79 red runs T1 caught the failure; no sampled
  failure was caught by the full suite alone.
- `main` went red ~3×/day from PRs that passed alone and broke together
  (merge-lane.md, "The merged-result check"). Nothing tests the combination.

## Decision taken (owner, 2026-12-14)

Pushes to a PR run the quick tier only. The full suite runs **once, at merge
time**, and nothing reaches `main` without it.

## Design

### Two checks, two moments

| Check | When | Runs | Required |
|---|---|---|---|
| `ci` (quick) | every push to a PR | lane classifier, T0 gates, data-model, generic-binary, T1 impact tests + lint of changed files, typecheck of affected packages, path-scoped suites (python, assistant-chain) | yes |
| `ci-full` (new) | once per merge, dispatched by the merge lane | build, package lint, test shards — exactly what `test 1..N` runs today | yes |

`ci-full` is a new workflow in the consumer (`pr-full.yml`, `workflow_dispatch`
with a ref input). It is the current full-suite jobs moved out of `pr-check.yml`
with no change to what they test. A docs-only change (lane verdict `none`)
reports `ci-full` green without claiming a runner.

### The lane drives `ci-full`

New merge-lane inputs: `full-check` (check name) and `full-workflow` (file).
Unset → today's behaviour, byte for byte.

New verdicts, in the existing decision table:

| verdict | meaning |
|---|---|
| `dispatch:full` | all quick required checks green on the head, no `ci-full` on it, not draft, no hold — dispatch the full workflow on the head |
| `wait:full` | `ci-full` is running for this head |
| `skip:full-red` | `ci-full` failed on this head — one comment with the failing job; the author's next push starts over |

Invariant A still holds: `ci-full` must be green on the exact sha merged.

### Phase 2 — batch the full run

With ~130 PRs/day, one full run per PR is still ~130 × 90 runner-min. The lane
instead builds `lane/batch-<run>` = base tip + up to `full-batch-max` ready
heads merged in order, and dispatches **one** `ci-full` on it.

- Green → the lane posts `ci-full` = success on each member's head sha
  ("vouched by batch <sha>"), then merges them in that order with `sha=` pinned
  (the same pattern as the merged-result vouch).
- Red → split the batch in half and retry each half; a single-PR batch that is
  red is `skip:full-red` for that PR only.
- The batch is tested on the **combined** result. That closes the
  "green alone, broken together" gap that turns `main` red today.

### A tested merge does not wait for base health

Measured on IntegrateIT, 2026-12-14 22:00Z → 12-15 04:20Z, `FULL_AT_MERGE` on,
43 merges: the delay from the last green (`ci-full`) to the merge was p50 68 s,
p90 321 s, max 484 s; only 21 of 43 under 60 s. The cause is the base-health
gate (`base-health-checks`, `main-health` there, 2–11 min): after one merge the
lane stops the batch — "nothing merges onto an unvouched tip" — and every later
pass halts before reading the queue until `main-health` answers, so PRs that
went green together drain one per health run (lane run 49461098850: #42079
merged, #42040 and #42081 held on `c0c43dc9` 'inert').

The gate exists for pull requests that never saw each other. Two merges did see
each other, because the full tier tested their exact result, and they no longer
wait (docs/merge-lane.md, "Except a merge the full tier already tested"):

1. **Tested tip** — the head contains the current tip and its own `ci-full` run
   (posted by `github-actions`, not a batch vouch) passed. What a per-PR run
   tests is the head itself: `pr-full.yml` is dispatched on the head branch and
   its full tier checks out `github.sha` (no `ref:`), so the base it saw is the
   head's own history, recorded in the head; containing the tip is what makes
   the squash equal to the tested tree. No new record is needed.
2. **Batch members** — between members the lane already merged without a health
   wait, guarded by the chain (tip == batch base, then each own merge). What
   held a batch was the next pass's halt; that pass now reads on.

A red answer still stops everything, and with no `full-check` the lane is
unchanged. A head *behind* the tip is a combination nothing tested, so it still
waits — on a non-strict base that is most concurrent heads, and batching
(`full-batch-max`) is what lets several green pull requests land together.

### Rollback

One repository variable, `FULL_AT_MERGE` (default off). Off: `pr-check.yml`
runs the full jobs inline as today, and `ci-full` is not required. The ruleset
change is the last rollout step and the first rollback step.

### Security (P2, needs security-reviewer before merge)

- Dispatch is by the merge App on in-repo branches only; fork PRs are never
  dispatched. The full workflow keeps the permissions the PR's own run has
  today (`contents: read`, `id-token: write` on the test shards); no new secret.
- Posting `ci-full` on a head sha (Phase 2, #1840) uses the merge App's token,
  which needs `Checks: Read & write`. `the-merge-app`'s installation already
  holds it (measured 2026-12-14 with a minted token). The run's own token was rejected: it would need `checks: write`
  on the reusable lane job, and a callee asking for more than its caller grants
  fails at startup for every consumer that has not edited its caller. So the
  required `ci-full` must not be pinned to one integration (per-PR runs post it
  as GitHub Actions, batches as the merge App).
- A forged green is the threat. Exactly one code path posts a green `ci-full`:
  after reading a completed, successful `workflow_dispatch` run of the full
  workflow whose `head_branch` is a `lane/batch-*` branch and whose `head_sha`
  is that branch's tip carrying the lane's manifest, and only for a member whose
  head that tip contains (`compare` `behind_by == 0`). Base or head moved → no
  vouch. Before any vouch or red charge, the batch must prove it is the
  lane's: tip authored by the merge App, run triggered by
  `github-actions[bot]`, and the full workflow's blob unchanged from the base.
  A member that changes the full workflow runs alone. Branch-prefix ruleset:
  #1845. Details: merge-lane.md, "Batching the full tier".

## What this changes for a developer — honest numbers

| | Today | Phase 1 (per PR) | Phase 2 (batched) | Phase 3 (+ shards) |
|---|---|---|---|---|
| Feedback on every push (red or green) | ~21 min | **~8–10 min** | ~8–10 min | ~8–10 min |
| 1-line fix after a red run | ~21 min again | **~8–10 min** | ~8–10 min | ~8–10 min |
| Open → merged (single push) | ~22 min | ~22–25 min (same) | ~25 min, but the developer is not waiting | **~15–18 min** |
| Full-suite runs per day | ~1 per push | ~1 per merged PR | ~1 per batch of 4–6 | same |
| `main` broken by "green alone" pairs | ~3×/day | same | **caught before merge** | same |

Phase 1 alone does **not** make merges faster. It makes feedback fast and
stops burning the full suite on red or replaced pushes. The time to merge only
drops when batching (Phase 2) frees enough pool capacity to run more, shorter
shards (Phase 3).

## Plan — one focused PR each

1. **ci-runner-infra — lane dispatches and waits for `ci-full`** (Phase 1):
   inputs, verdicts, the self-test cases for each verdict, docs. Release.
2. **IntegrateIT — split `pr-check.yml`** into quick + `pr-full.yml`, behind
   `FULL_AT_MERGE`. Wire the lane inputs. Report mode for one day (the lane logs
   what it would dispatch), then arm, then add `ci-full` to the ruleset.
3. **ci-runner-infra — batching** (Phase 2): batch branch, vouch post, split on
   red, merge App `checks: write`. security-reviewer. Release; IntegrateIT bumps
   the pin and sets `full-batch-max`.
4. **IntegrateIT — spend the freed capacity**: raise the shard count until the
   full run is ~6–7 min (Phase 3).

Measured after each step against today's baseline (same scripts): feedback
time, open → merged p50/p90, runner-hours per merged PR, `main` red count.

### Follow-ups (P3, one rolling issue)

- Test shards stop waiting for `gates`/`anchor` (~3–4 min on the full run).
- admin-api lint is the slowest quick-tier job in ~15% of runs → split or cache.
- `ui-tests` is not required: put it in the quick tier for UI paths, or the full tier.
- Codex review fires on every run while disabled → drop the trigger.
- Three `check_run` listeners fire on every check in the repo → trigger from the deploy.
- `main-health` and the warm push run overlap → fold into one.
