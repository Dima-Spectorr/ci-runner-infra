# The merge lane — the queue, inside the repository

This is the fleet's merge automation, and it replaces Mergify. It is the
copy-in configuration for every consuming repository, and it is applied here
first: `ci-runner-infra` runs the lane it publishes.

## Why we left Mergify

Not on preference. On one number that never came down.

**A green pull request took between 9 and 25 minutes to merge, and sometimes
hours.** Measured on this repository on 2026-08-23, from the last required check
reporting success to Mergify acting:

| PR | idle |
|---|---|
| #332 | 8m55s |
| #328 | 11m06s |
| #326 | 17m24s |
| #333 | 20m01s |

The cause was never Mergify being slow to think. It reacts to its **own** merges
in 13–14 seconds, measured three times out of three — the next queue entry's CI
run was created 13 seconds after the previous pull request merged. It knows
about that internally. Everything else it learns over a **webhook**, and a
`check_run.completed` that is missed or late leaves a fully green pull request
sitting on *"Your merge queue conditions are under evaluation"* until a periodic
re-evaluation minutes later. Nothing goes red. Nothing says so.

We tried to fix it from outside. `mergify-nudge` waited out a grace period,
asked GitHub whether any Mergify check-run had been touched since CI finished,
and posted `@mergifyio refresh` when the answer was no. It worked — it capped
the stall at about three and a half minutes — and it could not do better,
because **a nudge cannot be sent before you have waited long enough to know a
nudge is needed**. Its own cost was a runner **sleeping on the clock** for up to
2m30s on every CI completion, which is free on a public repository and billed on
every private one.

### The second cost, which was worse

Mergify validates a queued pull request on a **throwaway draft** pushed to
`mergify/merge-queue/<sha>`, unless the queue is serial, unbatched, retry-free
and single-step. Every one of those drafts is a second full CI run.

On one consumer repository over 2026-08-22..23, **87 of 122 queue-draft runs
failed** — almost all at `Set up runner`, `Initialize containers` or `Complete
runner`. That is the fleet, not the diff. A Mergify dequeue is terminal, so each
of those failures parked a good pull request until a human typed
`@mergifyio queue`. Two pull requests that were green, unconflicted and
unreviewed took **17h11m** and **18h00m** to merge.

The speculative-draft model took the fleet's flakiness and multiplied it by the
queue depth. That is the part no amount of tuning was going to fix.

### Why not GitHub's own merge queue

It is not available to us. Merge queue requires an **organization-owned**
repository; personal accounts are excluded, public ones included. Even moving to
a free organization would only cover `ci-runner-infra` — the other 23
repositories are private, and private repositories need Enterprise Cloud. It
would also reintroduce the second full CI run, since GitHub always builds the
`merge_group` ref.

So: Mergify, GitHub, or ours. Only one of the three was available and fast.

## What the lane is

A `workflow_run` workflow in the repository itself. **GitHub does not need to be
told that CI finished — it finished it.** The dispatch is internal, there is no
third party in the path, and the merge happens in the run that observes the
green.

When the lane acquires its lock it recomputes the world and acts on the best
candidate it finds — on a base that requires branches to be up to date, exactly
one, because the merge invalidates everything else it just read; on one that
does not, up to `max-actions` of them, for the reasons under
[Behind the base is only a problem if the base says so](#behind-the-base-is-only-a-problem-if-the-base-says-so):

1. List open, non-draft pull requests on the base.
2. For each, read the facts: mergeability, labels, how far behind the base it
   is, and the state of every **required check on the head sha**.
3. Ask [`merge-lane-decision.sh`](../scripts/ci/merge-lane-decision.sh) for a
   verdict.
4. Rank the actionable ones and take the best.

| verdict | meaning |
|---|---|
| `merge:ready` | green, current with the base — squash it |
| `update:behind` | green, but the base moved — update it in place, let its own CI re-run |
| `drop:budget-exceeded` | a required check is still outstanding and nothing on the head has moved for the budget — release it and say so |
| `dispatch:full` | with `full-check` set: the quick checks are green and the full tier has not run on this head — dispatch it (not an action; see [The full tier at merge time](#the-full-tier-at-merge-time)) |
| `wait:full` | with `full-check` set: the full tier is running on this head |
| `skip:full-red` | with `full-check` set: the full tier failed on this head — one comment, and the next push starts over |
| `wait:*` | the answer is not known yet — leave it alone |
| `skip:*` | not a candidate |

### The four invariants

**A. Green means green on the sha being merged.** Not green recently, not green
on an earlier push. The merge call itself passes `sha=`, so a push that lands
mid-pass makes the call *fail* rather than merge code nothing verified.

**B. A missing required check is not a passing one.** Rename a job and the lane
counts its check as missing and **stops**, rather than silently ungating.
`merge-lane.selftest.sh` also asserts every name in the caller against the job
names in `ci.yml`, so the rename fails on the pull request that does it.

**C. A base that moved must be re-validated.** This is the entire reason a queue
exists rather than plain auto-merge: it is what catches two sessions whose
changes pass alone and break together.
The tip is re-read live just before acting; a read that fails (retried three
times, stderr captured) is logged as a read failure, never as a move (#1449).
On a base that does not require up-to-date branches this invariant is only as
strong as the [merged-result check](#the-merged-result-check), when the
repository declares one. Without one, the gate under "What a non-strict base
costs" bounds the damage after the fact.

**D. Validation happens in place.** No speculative draft, no
`merge-queue/<sha>`, no second CI run for a pull request whose base never moved
— which is the common case. One whose base did move gets exactly one re-run, on
its own branch, where a failure is legible and is the author's to read.

### Serialisation

GitHub's `concurrency` holds one running run and one pending run; a third
arrival cancels the pending one. That is **mutual exclusion, not a FIFO**, and
using it as a queue would silently drop entries.

It does not need to be a queue. The lane keeps no list — it recomputes the
candidate set every time it acquires the lock — so a pending run that gets
cancelled loses nothing. `cancel-in-progress: false` is load-bearing: cancelling
a lane mid-merge is how a branch gets updated and then abandoned.

## What you must provide: a second GitHub App

The lane authenticates as a **GitHub App**, and this is not a convenience.

> A merge or a branch update performed with the built-in `GITHUB_TOKEN`
> **triggers no further workflow.** The re-run the lane depends on would never
> start, and every release and deploy workflow that fires on a push to the
> default branch would silently stop firing. It does not fail. It quietly does
> half the job.

It is **deliberately not the fleet's runner App**.
[`github-app-permissions.md`](github-app-permissions.md) argues that that App
must never hold `Contents: write`, and that argument is still correct — merge
authority gets its own identity and its own blast radius. The fleet is already
more than one App, so this is the established pattern.

| Permission | Level | Why |
|---|---|---|
| Metadata | Read | mandatory for every App |
| Contents | Read & write | the squash merge, and the branch update |
| Pull requests | Read & write | list, read mergeability, comment on a release |
| Checks | Read | the required-check state on the head sha |
| Commit statuses | Read | the OTHER surface a required context can live on |
| Actions | Read (**Read & write** to arm the lost-pass retry) | the `workflow_run` that dispatched this pass; write is what lets `merge-lane-retry.yml` dispatch a consumer's lane — see "A lost pass is retried" |
| Workflows | Read & write | merging a pull request that touches `.github/workflows/` |

**Workflows is not optional either, on a fleet where most pull requests are
workflow pull requests.** GitHub refuses an App token that writes under
`.github/workflows/` regardless of `Contents: write`, and a squash merge counts
as writing those files. Measured 2026-08-26 on two consumer repositories:
the lane logged `merge:ready` for every candidate and then `done, 0 action(s)`,
with every pull request reading `mergeable: true` and `mergeable_state: clean`.
The real cause was one line above the annotation, on `gh`'s stderr — *refusing
to allow a GitHub App to create or update workflow ... without `workflows`
permission (HTTP 403)*. The refusal is deterministic, so the same pull request
is refused on every pass. **The permission is per-installation and has to be
accepted on each one**, so a repository onboarded later starts out with this
hole even though the fleet's other installations are fine.

**Commit statuses is not optional padding, and leaving it out has a measured
cost.** A required context may be a legacy commit status rather than a
check-run, so the lane reads both surfaces. Without this grant the status read
returns `403` — and until 2026-08-25 the driver swallowed that failure into the
same stream it parsed the check-runs from, so the aggregation collapsed and
**every required check on a green pull request counted as FAILED**. Six
repositories reported `skip:red failed=2` over two check-runs that were both
`success`. The driver now fails loudly instead, but a lane without this
permission still cannot satisfy a required check that is a commit status, and
will hold every such pull request forever.

Everything in `github-app-permissions.md` about **how grants work** applies
unchanged, and is the usual way this goes wrong: a permission added to an App is
a *request* until the installation owner accepts it, and until then the App
behaves exactly as though it had never been added.

Store the credentials as repository (or account-level) secrets:
`MERGE_APP_ID` and `MERGE_APP_PRIVATE_KEY`.

## Wiring a repository

Two files. The reusable half lives here; `workflow_call` is the only trigger a
callee may declare, so the trigger half is necessarily yours — and it is split
in two by **the rule this fleet runs on: a self-hosted host starts only for real
pull-request CI, never for the lane on its own** (#1380).

| File | Triggers | `runs-on` | Why that runner |
|---|---|---|---|
| `merge-lane.yml` | `workflow_run` (CI / base-health completed) **only** | your pool label | the host that just ran CI is still inside the controller's idle grace, so the pass costs nothing |
| `merge-lane-events.yml` | `pull_request_target` labeled / ready_for_review, `workflow_run` of the review relay, a daily `schedule`, `workflow_dispatch` | `ubuntu-latest` | nothing warmed a host for these, and starting one to answer "nothing to merge" is exactly what kept five idle pools up all day |
| `merge-lane-review-relay.yml` | `pull_request_review` submitted | `ubuntu-latest` | holds nothing: no secrets, no checkout, `permissions: {}`, one `run: 'true'` step. Its completion is the wake-up |

Both lane files carry the **same** job-level `concurrency: group: merge-lane`.
A concurrency group is repository-wide, not per workflow, so there is still
exactly one pass at a time across both files. It sits on the `lane:` job rather
than the workflow because a workflow-level group is joined by every run —
including one whose `if:` is about to skip the job — and a third arrival evicts
the pending member, so a run that would have done nothing could push out a real
pass. Each lane file — this repository's own `merge-lane-self.yml` included —
still declares a top-level group keyed per run, which joins nothing and evicts
nothing; it is there because the fleet's `check-workflow-concurrency.sh`
requires every workflow to declare one. The events file keys it on
`github.event.pull_request.number || github.run_id`: the stricter vendored
copies of that gate (one consumer's) require a per-pull-request key on any
workflow `pull_request_target` reaches, and a second label event on the same
pull request losing its pending slot costs nothing — the lane re-reads live
state.

A pass woken by a completed run from a **fork** is skipped at the job's `if:`
unless that run's event was `pull_request` — both lane files carry the same
line. In a public repository anyone can review a fork's pull request, and each
review would otherwise buy a pass that spends the merge App's API quota. The
test is on `workflow_run.event`, which GitHub sets, and never on
`workflow_run.name`, which the fork sets: a fork workflow named `CI` on
`pull_request_review` would pass a name test and, in `merge-lane.yml`, start a
pool host on every review. A fork's genuine CI completion ran on
`pull_request` and still wakes the lane.

Why two files rather than one with `runs-on` chosen by event: a pool label must
never sit in a workflow a `pull_request_target` event can reach. Split, that is
visible in the file's `on:` block and the self-test pins it; in one file it
would rest on an expression no gate can read.

**Why a review reaches the lane through a relay, and never directly.**
`pull_request_review` runs the workflow as defined at the *pull request's*
merge ref. A lane caller listening to it would run the pull request's own copy
of the caller — whose `uses:` line the pull request can re-point — with the
merge App key, every time Copilot reviews a branch. A same-repository guard does
not close that: a Dependabot branch, or any branch pushed by someone with write
but not merge authority, passes it. The relay has nothing to take, and the lane
hears it through `workflow_run`, which always runs the **default branch's**
definition. The relay's job always runs rather than skipping, so there is
always a completed run to relay.

```yaml
name: Merge lane

# CI completions ONLY. This is the one trigger that arrives while a pool host
# is already warm — it just ran the CI that completed — so the lane pass rides
# on it for free. Every other trigger lives in merge-lane-events.yml on a
# GitHub-hosted runner: never add a schedule, a pull_request_target, a review
# or a review relay here, because each would start a pool host by itself.
on:
  workflow_run:
    # Must match each workflow's `name:` exactly.
    #
    # LIST THE BASE-HEALTH WORKFLOW HERE TOO if you have armed the gate. On an
    # armed base the lane merges only onto a tip that has answered green, so the
    # completion of that job is precisely the event that unblocks the next
    # merge. Leave it out and the lane still gets there — the next CI completion
    # or the daily backstop wakes it — but a backlog drains at whichever of those
    # happens to fire rather than as fast as the base can vouch for itself.
    #
    # A merge moves the base. If your CI workflow also runs on `push` to the
    # base, its completion re-dispatches the lane here, on a still-warm host.
    # If it does not, add `push: branches: [<base>]` to merge-lane-events.yml.
    #
    # LIST THE FULL-TIER WORKFLOW HERE TOO if you set `full-check`: its
    # completion is what lets the lane merge a head whose full run just went
    # green. See "The full tier at merge time".
    workflows: [CI, main-health]
    types: [completed]

permissions:
  contents: read

# Keyed per run — joins nothing, evicts nothing. `check-workflow-concurrency.sh`
# wants a top-level block on every workflow; the serialization is on the job
# below.
concurrency:
  group: merge-lane-ci-${{ github.run_id }}
  cancel-in-progress: false

jobs:
  lane:
    # Off until an operator confirms the App secrets exist — a dry run still
    # mints the token, so without this the job is red on every CI completion.
    #
    # The second half is the fork skip. A fork controls its own workflows'
    # `name:`, so one declaring `name: CI` on `pull_request_review` would wake
    # this file — and start a pool host — on every review. `workflow_run.event`
    # is set by GitHub and cannot be spoofed: a completed run from another
    # repository passes only when it ran on `pull_request`, which is what a
    # fork's genuine CI is. Keep the line exactly as it is.
    if: vars.MERGE_LANE_ENABLED == 'true' && (github.event_name != 'workflow_run' || github.event.workflow_run.head_repository.full_name == github.repository || github.event.workflow_run.event == 'pull_request')
    # Serialization is the point, not a concession: two lane runs read the same
    # list of open pull requests and could both act on it. On the JOB, so a run
    # whose `if:` skips it never joins the group and never evicts a real pending
    # pass. The SAME group as merge-lane-events.yml: groups are repository-wide,
    # so the two files still run one pass at a time between them. A third
    # arrival evicts the pending one, which costs nothing because the lane
    # re-reads live state on the next trigger.
    # concurrency-serialization: intentional — one merge decision at a time
    concurrency:
      group: merge-lane
      cancel-in-progress: false
    # `check-runner-policy.sh` RUNNER7 refuses to decide the runner scope and
    # timeouts of a workflow it cannot read, and this one is in another
    # repository. The marker records that a human read it — the lane job
    # (`timeout-minutes: 15`, `contents: read`), the `recover` job
    # (`timeout-minutes: 20`, `actions: write`), and a `runs-on` YOUR file
    # supplies — and points at the issue where that reading lives. Open one;
    # the gate rejects a marker without an issue number, on purpose.
    # remote-reusable-allowed(Dima-Spectorr/ci-runner-infra/.github/workflows/merge-lane.yml, #<issue>): read and recorded there
    uses: Dima-Spectorr/ci-runner-infra/.github/workflows/merge-lane.yml@d8d1e6d8be794657066a8d32a0327b62172ea299 # v5.77.0
    permissions:
      contents: read
      # The `recover` job dispatches one more pass after a FAILED one, with
      # this run's GITHUB_TOKEN. A reusable workflow gets no more than its
      # caller grants, so without this line that dispatch is a 403.
      actions: write
    with:
      base: main
      required-checks: |
        Your required check
        Your other required check
      # A LINUX label. `self-hosted` alone matches the fleet's Windows pool too,
      # and the lane is bash: `mapfile`, `date -u -d`, `jq`. Use the same
      # Linux-scoped label your CI jobs use — the pool that just ran the CI
      # this run completed, so the host is warm. See "Minutes", below.
      #
      # NOT A YAML SEQUENCE. This is a `type: string` input, so
      # `runs-on: [self-hosted, linux]` here is a parse error and the workflow
      # never starts — "A sequence was not expected". One label as a bare
      # string, or several as a JSON array inside a string:
      # `runs-on: '["self-hosted", "linux"]'`.
      runs-on: your-linux-pool-label
      inflight-budget-seconds: 1800
      # How long the lane may spend WALKING, as opposed to how long a pull
      # request may sit in flight. It must expire before the job's
      # `timeout-minutes` does — see "What a pass costs".
      pass-budget-seconds: 600
      # EMPTY IS THE FLEET DEFAULT, since 2026-08-30. Every open, non-draft,
      # unconflicted pull request on the base is a candidate — the behaviour
      # Mergify's `auto_merge_conditions` had, and the standard this fleet
      # migrated onto: auto-merge on green, no required human approval.
      #
      # It used to be a label gate, and that was a MIGRATION guard rather than
      # the end state: a repository arming the lane while still holding a
      # Mergify-era backlog would have merged months of stale work in one pass.
      # Once the backlog is walked, the guard is the only thing left stopping
      # merges.
      #
      # It was removed because a label nobody applies does not make merging
      # careful, it makes it manual — and it fails in the direction that looks
      # healthy. Measured across the fleet on 2026-08-30: pull requests sat
      # green and `clean` for hours while every pass logged `skip:no-label` and
      # ended SUCCESS. A pass that skipped your pull request is indistinguishable
      # from one that took it unless you read the log.
      #
      # IF YOU RE-NARROW IT, THE FALLBACK IS THE LABEL, NOT EMPTY — copy this
      # line exactly, and never the bare variable:
      #
      #   require-label: ${{ vars.MERGE_LANE_REQUIRE_LABEL || 'ready-to-merge' }}
      #
      # `${{ vars.X }}` on its own renders as an empty string when the variable
      # is unset, mistyped, or cleared later by someone tidying settings, and
      # empty means "no label required" — so the bare form fails OPEN and a
      # forgotten setting releases the backlog. With the `|| 'literal'` fallback,
      # widening stays a pull request. That is why THIS file widened by editing
      # the line rather than by clearing the variable.
      #
      # Narrowing does not make the lane a review gate either way: required
      # checks, base health and `review-bots` are what decide.
      require-label: ''
      # Optional, and a no-op unless you re-narrow with a label. Dependabot's
      # weekly bump of the pins above is the update nobody is ever going to
      # label by hand in fourteen repositories — see "Tracking this repository
      # automatically".
      # Waives the LABEL only, and only for a diff in which every changed line
      # names a ci-runner-infra reusable workflow.
      pin-bump-actor: ${{ vars.MERGE_LANE_PIN_BUMP_ACTOR }}
      # Optional. An issue whose body the lane rewrites with the queue after
      # every run — see "Seeing the queue". Unset means the job summary only.
      status-issue: ${{ vars.MERGE_LANE_STATUS_ISSUE }}
      # Hold a green pull request until the robot has read it — see
      # "Waiting for the automated reviewers". Name ONLY a reviewer that can
      # actually answer here: this is what the gate EXPECTS, so a login that
      # never answers annotates every merge UNREVIEWED forever. Codex is
      # deliberately absent — docs/ai-code-review.md, "The fleet gates on
      # Copilot alone", has the measurement and the three settings that put it
      # back.
      review-bots: |
        copilot-pull-request-reviewer[bot]
      review-grace-seconds: 60
      dry-run: ${{ vars.MERGE_LANE_ARMED != 'true' }}
    secrets:
      app-id: ${{ secrets.MERGE_APP_ID }}
      app-private-key: ${{ secrets.MERGE_APP_PRIVATE_KEY }}
```

The second file answers every event that is NOT a CI completion. Nothing warmed
a host for these, so they run GitHub-hosted: about one billed minute each, and
only when a person or a bot actually did something. Keep its `with:` block
identical to `merge-lane.yml`'s except for `runs-on` — the same lane, reached a
different way.

```yaml
name: Merge lane (events)

# Everything that is not a CI completion, on a GitHub-hosted runner. A pool
# label must NEVER appear in this file: `pull_request_target` reaches it, and
# so do a review and a timer — each would start a self-hosted host just to
# answer "nothing to merge". CI completions are merge-lane.yml's, on the pool
# host that is still warm from the CI itself.
on:
  # Leaving draft, and — under a `require-label` gate only — labelling, are
  # state changes no CI completion follows. See "A label applied after the
  # green", below.
  pull_request_target:
    types: [labeled, ready_for_review]
  # An approval, or an automated reviewer answering, can make a green pull
  # request mergeable with no CI completion after it, and it is what ends the
  # lane's `review-bots` grace without waiting for the backstop. Heard through
  # the secretless relay, NEVER as `pull_request_review` here: that event runs
  # the pull request's own copy of this file, with the merge App key.
  workflow_run:
    workflows: [Merge lane review relay]
    types: [completed]
  # The backstop, not the mechanism: it recovers a dispatch GitHub dropped.
  # Once a day, never on a short timer — see "The schedule is a backstop".
  schedule:
    - cron: '17 5 * * *'
  workflow_dispatch:
    # The `recover` job dispatches this file with `recovered: "true"` after a
    # FAILED pass. GitHub refuses (422) a dispatch carrying an input the
    # workflow does not declare, so it must be declared here. Nothing reads it
    # in this file: the lane job's `if:` reads `github.event.inputs.recovered`.
    inputs:
      recovered:
        description: Set by the lane's recover job on the one pass it dispatches
        required: false
        default: ''
        type: string

permissions:
  contents: read

# Keyed per pull request, or per run for an event that has none — joins
# nothing a real pass needs, evicts nothing. `check-workflow-concurrency.sh`
# wants a top-level block on every workflow, and its stricter vendored copies
# want a per-pull-request key wherever `pull_request_target` is a trigger. The
# serialization is on the job below.
concurrency:
  group: merge-lane-events-${{ github.event.pull_request.number || github.run_id }}
  cancel-in-progress: false

jobs:
  lane:
    # Off until an operator confirms the App secrets exist. The second half
    # is the fork skip — the same line as merge-lane.yml's, see there.
    if: vars.MERGE_LANE_ENABLED == 'true' && (github.event_name != 'workflow_run' || github.event.workflow_run.head_repository.full_name == github.repository || github.event.workflow_run.event == 'pull_request')
    # The SAME group as merge-lane.yml, on the job, on purpose: a concurrency
    # group is repository-wide, so one pass at a time still holds across both
    # files, and a run whose `if:` skips the job never evicts a real pass.
    # concurrency-serialization: intentional — one merge decision at a time
    concurrency:
      group: merge-lane
      cancel-in-progress: false
    # remote-reusable-allowed(Dima-Spectorr/ci-runner-infra/.github/workflows/merge-lane.yml, #<issue>): read and recorded there
    uses: Dima-Spectorr/ci-runner-infra/.github/workflows/merge-lane.yml@d8d1e6d8be794657066a8d32a0327b62172ea299 # v5.77.0
    permissions:
      contents: read
      # The `recover` job dispatches one more pass after a FAILED one, with
      # this run's GITHUB_TOKEN. A reusable workflow gets no more than its
      # caller grants, so without this line that dispatch is a 403.
      actions: write
    with:
      base: main
      required-checks: |
        Your required check
        Your other required check
      # GitHub-hosted, and nothing else. See the header.
      runs-on: ubuntu-latest
      inflight-budget-seconds: 1800
      pass-budget-seconds: 600
      require-label: ''
      pin-bump-actor: ${{ vars.MERGE_LANE_PIN_BUMP_ACTOR }}
      status-issue: ${{ vars.MERGE_LANE_STATUS_ISSUE }}
      review-bots: |
        copilot-pull-request-reviewer[bot]
      review-grace-seconds: 60
      dry-run: ${{ vars.MERGE_LANE_ARMED != 'true' }}
    secrets:
      app-id: ${{ secrets.MERGE_APP_ID }}
      app-private-key: ${{ secrets.MERGE_APP_PRIVATE_KEY }}
```

The third file is the review relay. Its `name:` must match the events file's
`workflow_run: workflows:` entry exactly. Copy it verbatim: it names no pool,
no customer and no secret, and anything added to it runs with whatever the pull
request under review put there.

```yaml
name: Merge lane review relay

# A submitted review wakes the merge lane through this file, never directly.
# `pull_request_review` runs the workflow as defined at the PULL REQUEST's merge
# ref, so this file holds nothing worth taking: no secrets, no checkout, no
# token permissions, one step that does nothing. Its only output is its
# COMPLETION, which merge-lane-events.yml hears through `workflow_run` — and
# that always runs the DEFAULT BRANCH's definition. The job always runs (no
# `if:`), so there is always a completed run to relay.
on:
  pull_request_review:
    types: [submitted]

permissions: {}

# One run per review, each in its own group: a relay that evicted another would
# drop the wake-up it exists to carry.
concurrency:
  group: merge-lane-review-relay-${{ github.run_id }}
  cancel-in-progress: false

jobs:
  relay:
    runs-on: ubuntu-latest
    timeout-minutes: 1
    steps:
      - name: Relay the review to the merge lane
        run: 'true'
```

> **Migrating an existing single-file caller.** Before #1380 the template was
> one `merge-lane.yml` carrying every trigger on the pool label, with
> `cron: '*/15 * * * *'` — which, against a fifteen-minute controller idle
> grace, kept a pool host up around the clock on repositories with no open
> work. To migrate: (1) in `merge-lane.yml`, delete the `schedule`,
> `pull_request_target` and `workflow_dispatch` triggers so only
> `workflow_run` remains, and move `concurrency: group: merge-lane` from the
> workflow onto the `lane:` job, leaving a per-run group at the top; (2) add
> `merge-lane-events.yml` and `merge-lane-review-relay.yml` above, copying your
> `with:` values across and changing only `runs-on` to `ubuntu-latest`; (3) if
> your CI workflow does not run on `push` to the base, add `push: branches:
> [<base>]` to the events file so a merge still wakes the lane. Never add
> `pull_request_review` to either lane file. Land it as one pull request — a
> window with only part of it on the base loses nothing, the lane just runs
> less often.
>
> **A repository that gates runners to "self-hosted only" needs two
> exemptions.** Some consumers vendor a runner-policy gate that rejects any
> GitHub-hosted `runs-on`. The events file and the relay are hosted on purpose,
> so each needs that gate's exemption marker, naming an issue that records why:
> one directly above the events file's `lane:` job `uses:` line (the callee
> receives `runs-on: ubuntu-latest` as an input there), and one directly above
> the relay job's `runs-on:`. In the form that consumer's gate reads:
>
> ```text
> # github-hosted-allowed(#<issue>): non-CI lane passes run hosted so the pool never starts for them
> # github-hosted-allowed(#<issue>): the relay holds no secret and no token scope
> ```
>
> A consumer repository landed exactly this, with an issue of its own recording
> why. Without them the migration pull request is red on the consumer's own
> gate.

> **The two markers in that example are not decoration, and admin merge will
> not tell you so.** A caller without them is rejected by gates several repos in
> this fleet already vendor: `check-workflow-concurrency.sh` wants the top-level
> `concurrency:` block, and `check-runner-policy.sh` RUNNER7 wants a
> `remote-reusable-allowed` marker naming an issue, because it cannot read a
> callee that lives here. The original cutover landed by admin merge — the one
> path that skips those gates — so thirteen repositories reported a healthy
> setup and then failed their next ordinary pull request. Open the issue, paste
> its number into the marker, and the first PR after onboarding is green.
>
> **`v5.53.0` is the first release you may pin.** `v5.52.0` also contains
> `merge-lane.yml` and you must not use it: the driver in it loses the head sha
> of any pull request that carries no label, which is nearly all of them, so the
> lane merges nothing and reports it as an unreadable API comparison — the same
> line, every fifteen minutes, forever. Fixed in #409, released in `v5.53.0`.
>
> **There is one sha, and you do not repeat it.** A reusable workflow's
> `actions/checkout` clones the CALLER, so the lane does have to be told where
> its driver lives — but only the *repository*, not the ref. The ref is read
> from your own workflow file, at the commit that ran: the one `uses:` line
> naming `merge-lane.yml`, resolved to a commit. If the lane cannot name exactly
> one commit — no such line, two that disagree, an unreadable file, a tag that
> does not resolve — the run **fails**; it never falls back to `main`.
>
> It used to read `github.job_workflow_sha`, which was empty in every run
> measured, so `actions/checkout` cloned this repository's default branch and
> every pin pinned the workflow file but none of the scripts (#1555): #1552
> reached lanes pinned at v5.124.0 and v5.111.2 the moment it merged. **The
> protection starts at the release that carries the fix** — a caller pinned
> below it still runs an older `merge-lane.yml`, which still checks out `main`.
>
> Callers used to repeat that sha as `implementation-ref`, and that is now
> wrong rather than merely redundant. Two shas that must agree is a rule a
> person has to keep, and the bot we delegated updates to cannot keep it:
> Dependabot rewrites a `uses:` line and cannot see an input value, so an
> automatic bump moved the workflow and left the driver a release behind. If you
> are migrating an older caller, **delete the `implementation-ref` line**.
>
> ### Tracking this repository automatically
>
> **Only applies under a label gate.** The fleet default is `require-label: ''`,
> where the pin bump is a candidate like any other pull request and none of the
> below is needed.
>
> A label gate and "every repository picks up the shared workflows on its own"
> are in direct conflict, and the conflict is silent. Dependabot opens the pin
> bump, Dependabot does not label, so under `require-label` that pull request
> sits open forever — and the repository quietly stops tracking this one while
> reporting a perfectly healthy lane. The alternative, a human labelling the
> same bump in fourteen repositories every Monday, is the manual step the lane
> exists to remove.
>
> `pin-bump-actor` resolves it, as narrowly as it can be resolved. Set it to
> `dependabot[bot]` and an unlabelled pull request **by that author** whose
> every changed line names a `ci-runner-infra` reusable workflow no longer needs
> the label. Everything else still does: a bot pull request that also edits a
> job, a bump of some other action, a human pull request that only moves a pin.
> And it waives the label ONLY — required checks and base health are unchanged,
> so a pin bump that turns the repository red still does not merge.
>
> Empty is the default, so a repository that has not asked for the waiver keeps
> a pure label gate.
>
> **Pin the COMMIT, not the tag object.** This repository's release tags are
> *annotated*, so `git/ref/tags/v5.54.0` gives you the sha of the tag object and
> the commit is one dereference further in. The contents API dereferences that
> for you, so a file read back at the tag-object sha looks perfectly correct —
> but the Actions resolver does not, and `uses: …@<tag-object-sha>` resolves to
> nothing. The run fails as `startup_failure` with no jobs and no annotation,
> which points at your caller rather than at the pin. Read it as:
>
> ```bash
> gh api repos/Dima-Spectorr/ci-runner-infra/git/ref/tags/v5.54.0 --jq '.object | if .type == "tag" then .url else .sha end'
> ```
>
> A `"tag"` type means one more hop through `git/tags/<sha>`; `gh api
> repos/OWNER/ci-runner-infra/commits/<sha>` returning 422 is the cheap check
> that whatever you are about to paste is a commit at all.

**The schedule is a backstop, not the mechanism — and it runs once a day, on
a hosted runner.** What wakes the lane is events: a CI completion, a review, a
label, leaving draft. A merge moves the base, which makes every other open pull
request one commit behind; that is covered by your CI's own `push` run on the
base, whose completion dispatches `merge-lane.yml` on a still-warm host (add
`push: branches: [<base>]` to the events file if your CI does not run on push).
What is left for the schedule is recovering a dispatch GitHub dropped, and a day
is an acceptable ceiling for that. Do not drop it, and **never put a timer on a
pool label**: it was `*/15` on the pool until #1380, and against a
fifteen-minute idle grace that kept a host up around the clock — 56 to 78 lane
passes a day on five repositories that opened no pull request at all.

**A hold that ends on a clock has no event, so the run waits out a short one
itself (#1402).** The `*/15` timer did a second job nobody had written down: it
was the only thing that woke the lane when a clock-based hold ran out. Once it
was gone, a green, clean pull request held by the 60-second review grace, whose
reviewer never answered, waited for the daily backstop (a consumer repository,
2026-09-29: `wait:review ... age=21 grace=60`, then 27 minutes until a manual
dispatch). Now, when a pass acts on nothing and its earliest clock hold clears
within **180 seconds**, the run sleeps until it clears and reads the world
again. It does this only when the pass budget holds the wait **plus** one more
full walk of the open list. That walk is budgeted as the longest of: the pass
that just ended, the last pass in the run that walked the list, and a
30-second floor. A pass the base-health gate halts walks nothing, so its own
few seconds would under-budget the read. It waits at most three times a run,
never in a dry run, and never after a blind pass (one that could not read the
base or the open list, `LANE_FATAL`), which has nothing to re-read and fails
the run. The run keeps the `merge-lane` group throughout, so passes stay one at a
time. The read after the wait is a full, live read: a review that landed during
the wait counts, and so does a base that moved. The decision is
`lane_clock_wait` in `merge-lane-decision.sh`.

Every clock-based hold, and what wakes the lane when it clears:

| hold | default | what wakes the lane |
|---|---|---|
| `wait:review` (`review-grace-seconds`) | 60s | a review arriving (relay). Silence: the in-run wait while ≤180s is left, otherwise only the daily backstop, so keep the grace short |
| base-health halt (`base-health-grace-seconds`) | 900s | the health workflow's completion, whatever its conclusion, **if you list it in `merge-lane.yml`'s `workflow_run`**. A job that never reports: the in-run wait covers only the last 180s of the grace, otherwise only the backstop (#1373) |
| `drop:budget-exceeded` (`inflight-budget-seconds`) | 1800s of SILENCE — no check-run started or finished, no status, no check_suite on the head — while a required check is outstanding | nothing, and nothing needs to: a drop releases a pull request that cannot merge yet, and its next CI completion wakes the lane. CI that is still moving is never dropped, however old the commit |
| newer-incomplete hold (`newer-incomplete-max-staleness-seconds`) | 3600s | the later suite's completion, if its workflow is in your `workflow_run` list. The expiry itself: only the backstop |
| `wait:mergeability-unknown` | not a clock | the next event, or the backstop |

A long clock is not waited out on purpose: a runner sleeping for minutes to
learn what the backstop learns anyway is the cost #1380 removed. A hold that
outlives the run on a pull request GitHub calls ready is picked up by the
fleet-wide retry instead — see "A lost pass is retried" — once that is armed.

**`required-checks` must name checks that exist.** A name matching nothing is
counted as missing and blocks every merge. That is the safe direction, but it is
a total stop, so keep it in step with your CI.

**A required check that SKIPPED counts as satisfied**, which is what GitHub's own
branch protection does with one and what Mergify did. A job behind a path filter
did not run because the diff never reached it. The lane's first position was the
opposite, and the fleet showed why that is wrong: on 2026-08-25 a pull request
touching one Markdown file skipped a required build job on one consumer repository and
*both* required jobs on another, and the lane held both repositories on a
change nothing could have broken while GitHub reported them mergeable — nothing
red, nothing merging, which is the Mergify failure this lane exists to end.

`neutral` is still not a pass: a check that ran and declined to judge has said
something different from one that never had to run. And a skipped requirement is
never silent — the names are printed with the verdict, so a job that skipped
because someone broke its `if:` stays visible instead of being absorbed.

### Seeing the queue

Mergify had a dashboard, and losing it without replacing it would be a real
regression — "what is the queue doing" is the question you ask exactly when
something is wrong.

The lane answers it differently, and the difference is worth understanding
before you go looking for a list. **There is no stored queue.** The lane
recomputes the candidate set from the API on every pass; that is what makes a
cancelled pending run cost nothing, and it means there is no position-in-a-line
to display. What it publishes instead is the **verdict it reached for every open
pull request on the pass that just ran** — which is strictly more useful than a
position, because it says what each one is waiting for.

Two surfaces, and the first is not optional:

- **The job summary on every lane run.** Free, native, no API call and no
  permission. Open the newest `Merge lane` run in the Actions tab and the table
  is on the run page. This is always written.
- **A pinned issue, if you want a bookmark.** Set `MERGE_LANE_STATUS_ISSUE` to
  the number of an issue and the lane **rewrites its body** after every run. The
  body, never a comment: an edit notifies nobody, where a comment every fifteen
  minutes would make the issue unreadable within a day. Create the issue, pin
  it, set the variable — no code change. It must be a plain **issue**: issues
  and pull requests share one number space, so the lane confirms what the
  number points at before writing and refuses rather than overwrite a pull
  request's description.

The table is ordered by the lane's own ranking, so the **top row is the pull
request the next action would touch**. Below the actionable rows come the ones
the lane could not read, then the ones it deliberately skipped. Everything the
pass saw gets a row, including the failures: a view that quietly omitted the
pull requests the lane choked on would render "the queue is empty" over "the
lane is broken", and that exact confusion cost an hour during the cutover.

> **The pinned issue needs `Issues: write` on the merge App**, which GitHub
> treats as a **separate** permission from `Pull requests: write` even though a
> pull request is an issue — the lane's release comment goes through the
> pull-request grant and will keep working without this one. A permission added
> to an already-installed App stays **pending until the installation owner
> accepts it** in the repository's app settings. Until then the lane logs a
> warning once per run and keeps merging: a queue view that cannot be published
> is not a reason to stop merging.

### Minutes

`ci-runner-infra` is **public**, so GitHub-hosted minutes are free and unmetered
— and it deliberately runs its lane on `ubuntu-latest` for the same reason
`ci.yml` does: *the repository that defines the self-hosted fleet must not need
the fleet to be healthy in order to merge a fix to the fleet.*

Every other repository in the fleet is **private**, where GitHub-hosted minutes
are billed — and where a self-hosted minute is not free either, because a pool
host that has to START for the lane costs a boot plus the controller's idle
grace, not the few seconds the pass takes. So the rule is (#1380):

- **A self-hosted host starts only for real pull-request CI.** The lane never
  starts one on its own.
- **A lane pass after a CI completion runs on the pool label** (`merge-lane.yml`,
  `workflow_run` only). The host that ran that CI is still inside its idle
  grace, so the pass rides on it for nothing.
- **Every other trigger runs on `ubuntu-latest`** (`merge-lane-events.yml`):
  labelled, ready for review, a review submitted, the daily backstop, a manual
  dispatch. About one billed minute each, and only when a person or a bot
  acted.
- **Never a timer on a pool label.** Measured 2026-09-29, before this rule:
  five private repositories ran 56–78 scheduled lane passes a day with zero
  pull requests opened, because `*/15` against a fifteen-minute idle grace
  meant their pools never reached zero.

Either way the lane holds a slot for as long as the walk takes — seconds on a
quiet base, minutes on a busy one, and never more than `pass-budget-seconds`,
which is the next section.

### What a pass costs, and why it has a deadline

A pass reads the open list once, then spends per candidate: the paginated check
reads first, then a detail read, a base comparison and a head-commit read — five
or six calls, plus up to four seconds of sleep when GitHub has not computed
mergeability yet. A head whose checks already settle the question stops after
the check reads ("A settled-red head is read once", below). **The label gate is applied to the list read**, before any of
that, so a pull request that is not a candidate costs nothing at all. That
ordering is the whole of issue #444 and it is asserted by the self-test; if it
regresses, the cost of a pass goes back to tracking the number of open pull
requests in the repository rather than the number the lane could act on.

**The open list, and every head's checks with it, is ONE GraphQL query a page**
(#1541). `lane_snapshot` asks for the open pull requests on the base, 10 a page,
each with its head, its mergeability, its labels and author, and every check
suite on the head with its check runs (latest only, as REST's default
`filter=latest`), its app, its workflow and its event, and the head's commit
statuses. It writes what it learned as the REST bodies the walk already reads —
`check-runs`, `check-suites`, `actions/runs?head_sha=`, `status`, and the pull
request detail — and the `gh` wrapper answers those reads from them through the
read's own `--jq` program, before a fetch job records and before the call is
counted. The walk, its projections and its verdicts are the same lines of code;
what changes is that the per-head check reads are no longer calls. Measured on a
consumer repository on 2026-10-12: 61 open pull requests were 3 pages at 13
graphql points each, where the REST walk spent five reads a head.

What the snapshot does NOT answer is read live, as before: a head with more than
50 suites or a suite with more than 100 runs (a body cut at a page edge would
count a required check that fell off it ABSENT), a head whose newest commit is
not the listed head, mergeability GraphQL reports `UNKNOWN` (the detail read's
wait-and-re-read exists for that, and a REST read is what starts GitHub
computing it), and the two reads that exist to be fresh — the mergeability
re-read and the pre-merge read — which run with `LANE_SNAP` emptied. The
snapshot is replaced at the start of every pass and is gone with the run.

**A page too heavy for one query is asked again in halves** (#1770). GitHub caps
the work a single GraphQL query may cost, separately from the rate limit, and
answers past it with `RESOURCE_LIMITS_EXCEEDED` errors beside partial data. On
Apigee-Portal (34 open pull requests, ~56 checks each) a page of 25 was past
that cap on every pass from 2026-11 on, and the lane was blind until this fix
(run 46945237710). The same list came back whole at 12 a page. So the page is
10, passed to the query as `$first`, and a page that still comes back with that
error is asked again from the same cursor for half as many, down to one. The
parts are read on by cursor and joined back into the one page that was asked
for, so it still ends where the cursor walk said it would. The pass summary
says how many times a page was halved. A single pull request still past the
cap fails the pass closed, as any other refused page does.

**The read pages by cursor and judges every answer's `errors` array, never
`gh`'s exit status.** `gh api graphql` exits non-zero whenever an answer carries
`errors`, and `--paginate` stops at that page; #1552 trusted the exit status and
blinded every consumer lane (reverted in #1554). Measured under the merge App's
installation token (diag run 38227488117): every page is HTTP 200 with every
node, and the one error is `type: INTERNAL` at `…checkSuites.nodes[N].app` —
GraphQL cannot resolve the app of a suite owned by another installation's
private App, and answers that field `null`. So `lane_snapshot` asks one page of
25 at a time with `endCursor`, and takes a page only when the whole connection
is there and EVERY error names a path ending in a check suite's `app`. Any
other error, a page with no data, an error with no path, or a next page with no
new cursor is the lane blind, and the pass fails closed. A head with any suite
whose app is `null` gets no `check-runs` and no `check-suites` body — the walk
keys every check by its app — so those two reads go to REST, which names every
app; its statuses, workflow runs and detail are still served. The pass logs
`lane: open list read in N GraphQL page(s), M pull request(s); K check-suite app
field(s) GraphQL could not resolve, their heads' checks read from REST`. A Bot
author's login has no `[bot]` suffix in GraphQL; the REST form is written,
because `pin-bump-actor` is configured in it.

**The pages are asked for at once, after a cheap walk of the cursors.** Read one
after another, the pages cost ~6.5s each: 5 pages, 123 pull requests and ~33s
of a ~40s pass on IntegrateIT (2026-11-15, lane runs 43670915759 and
43671947062). With `fetch-concurrency` above 1, the lane first walks the list
by cursor alone (`laneOpenListCursors`, 100 a page, about one point of the
graphql bucket per 100 open), and then asks every 25-page at once, at most
`fetch-concurrency` at a time. Each page is judged exactly as above. A page is
taken only while the page before it ended on the pull request the walk said
the next one begins after; at the first seam that does not meet (a pull
request opened, reopened or retargeted between the walk and the pages) the
pages after it are dropped and the read goes on serially from where the last
taken page ended. The last page's next page is followed the same way, a pull
request on two pages is kept once, a blind page fails the pass closed, and a
walk that cannot be read is the serial read from the start. The verdicts do
not change; the pass logs one more line, `lane: open list read in parallel: P
page(s) asked at once, at most C at a time, after a W-page cursor walk; T
taken, S read serially after them; D duplicate(s) dropped; Xs in all` (or
`lane: open list read serially: the cursor walk could not be read`).

**Those reads are made for every candidate at once, and the verdicts are then
given in list order.** The ranking cannot be cut short — the oldest head wins at
equal priority, and a stuck head can become a `drop` that outranks every merge —
so the winner is known only when the last head has been read. Read one after
another, that cost roughly three to six seconds per open pull request before the
first merge, on every pass. So a pass runs the walk twice over the same list:

1. **Fetch.** Up to `fetch-concurrency` background jobs (default 8) run the
   walk's own code, each taking the heads it manages to claim. They print
   nothing and act on nothing; every read they make is recorded — arguments,
   output, error text and exit status — per pull request. A job never makes a
   write: a call that would mutate is refused and marks that recording as
   unusable.
2. **Decide.** The walk runs again in the foreground, in list order, exactly as
   it always did, and each read is answered from the recording instead of the
   network. Every verdict line, queue row and candidate comes from this second
   run, so for a pass that finishes inside its budget they are byte-for-byte
   what the serial walk prints, `api-calls=N` included. Everything after the
   walk — the base's tip before acting, and every read and write of the action
   itself — is live and serial, as before.

The phase says what it cost in one line, ahead of the verdicts. This one is
measured — the first live reading, 2026-10-08, on a consumer repository with
forty open pull requests; the whole lane run took about 55 seconds:

```text
lane: fetch phase read 40 of 40 open pull request(s) in 9s at concurrency 8, 99 API call(s) — every line below is decided from those reads, in list order
```

The number of reads does not change, so this moves no API quota — only how many
requests are in flight together, which is what GitHub's secondary rate limits
are about. Keep the input modest. `fetch-concurrency: 1` (or `0`) turns the
phase off and each head is read in its turn; so does a pass with a single
candidate.

**A recording is never trusted past what it holds.** One that is missing, empty,
cut short, or that stops matching what the deciding walk asks for is not taken
as an answer: that head is read live, in its turn, which is the serial walk. The
log names the head and the reason
(`lane: #N was not read by the fetch phase — its recording is missing|empty|incomplete — so it is read now, in its turn`),
and the pass ends with one warning:

```text
::warning::lane: the fetch phase and the walk disagreed — A head(s) had no usable recording and were read in their turn, B head(s) asked for a read their recording did not hold and were read live from there on, and C fetched read(s) were used by no verdict (counted against this run all the same). …
```

Once is a killed job. On every pass it is a defect: set
`fetch-concurrency: 1` and report it. The lane is correct without the phase and
merely slow. Reads that no verdict used were still spent, so they are added to
the run's `API call(s) spent` figure. A pass that runs out of time does **not**
print this warning on that account — see "Under a deadline" below.

It matters because the job has a `timeout-minutes` ceiling, and:

> **A `timeout-minutes` kill is reported by GitHub as `cancelled`, not as
> `failure`.**

which is also what an operator pressing *Cancel* produces, and what the
`concurrency` group produces when a third arrival evicts the pending run. There
is no annotation, no job summary, and no queue update. A lane dying of its own
weight is therefore indistinguishable from a lane behaving correctly under load.

Measured on a consumer repository on 2026-08-25, with roughly thirty-five open pull
requests: **thirty consecutive runs, none of them reaching a merge, every one
reported `cancelled`.** #11682 was green, labelled and clean throughout and had
to be merged by hand.

So the lane carries a deadline of its own that expires first. When
`pass-budget-seconds` runs out mid-walk the lane stops between candidates, still
acts on the best one it read, and writes a warning naming *how many of how many*
it got through — and every pull request it did not reach gets a
`wait:not-read-this-pass` row in the queue snapshot, because a candidate simply
missing from the table reads as "not in the queue", which nobody can catch. The
run then ends **green**: a repository with more open pull requests than one pass
can walk is busy, not broken, and the next CI completion or cron tick starts a
fresh walk.

**Under a deadline, a concurrent pass may read more heads than a serial one
would have before the cut.** Each fetch job asks the deadline question before
it starts a head, as the serial walk does, but several jobs are reading at the
same moment — so more heads are in hand when the budget runs out. A head whose
reads are already recorded is given its verdict whatever the clock says: its
cost was paid, and throwing it away would only make the next pass pay again.
The pass still stops at the first head nobody read, and that head and the rest
get their `wait:not-read-this-pass` rows. So the byte-for-byte equivalence with
the serial walk is a statement about passes that finish in budget; a truncated
pass differs only by having decided more.

**A deadline is not a disagreement, and the pass does not report one.** Jobs
claim heads in list order, so the heads that were read are always the first
*N* of the list, with no gap. After the budget is spent each job claims one
more head, asks the deadline question, and stops without reading it; that
head's recording is left open and holds no reads, so there is nothing in it to
go unused. The deciding walk gives the first *N* their verdicts from whole
recordings, stops at head *N + 1*, and the fetch line and the truncation
warning name the same *N*:

```text
lane: fetch phase read 6 of 14 open pull request(s) in …s at concurrency 2, 22 API call(s) — every line below is decided from those reads, in list order
…
::warning::lane: pass truncated after 600s — read 6 of 14 open pull request(s) on main. The rest are UNREAD this pass, not idle. …
```

This is run, not traced: `merge-lane-fetch.selftest.sh` cuts a concurrent pass
at a known read and asserts the verdicts of the heads in hand against a serial
walk, one `wait:not-read-this-pass` row for each of the others, an action on
the best head that was read, and no disagreement warning. An earlier version of
this section said a truncated pass also printed that warning; it does only when
something else went wrong in the same pass — a job was killed, so a head in the
middle of the list has no usable recording and the heads recorded after it are
never reached.

If you see that warning regularly, the answers in order are: narrow the
candidate set with `require-label` (which reintroduces "A label applied after
the green", below), close what is stale, or raise
`pass-budget-seconds` **together with** the job's `timeout-minutes`. The
self-test refuses a budget that does not leave the lane two minutes to publish
its summary inside the ceiling — a run that merges and then reports nothing
about it is worse than one that merges nothing.

### How long the run waited before it started

The time from a green check to the merge holds two waits that are over before
the lane prints anything: for the `merge-lane-<base>` lock another run was
holding, and for a runner. The lane reports them in one line, straight after
its header, so green-to-merge time can be read from one log:

```text
lane: this run waited 41s for the 'merge-lane-main' lock and a runner — triggered 2026-10-08T10:02:03Z (workflow_run), on a runner 2026-10-08T10:02:44Z — and then spent 4s on job setup before this line. GitHub reports the lock and the runner as one wait.
```

(The figures above show the shape; they are not a measurement.)

- **Triggered** is the run attempt's `run_started_at`: when the event produced
  this run. For a `workflow_run` trigger that is the moment CI finished, so it
  is the "green" end of green-to-merge. A re-run counts from the re-run.
- **On a runner** is this job's `started_at` — the job in progress on the
  runner the lane is on, since a called workflow's job name is the caller's to
  choose.
- **One figure for both waits.** The Actions API gives a job behind a
  `concurrency` group a `created_at` and nothing more until a runner has it, so
  there is no instant at which the lock was acquired to subtract. Long waits on
  `ubuntu-latest` are the lock; long waits on a pool label are usually the pool
  waking.
- **Add the last line of the log** for the rest: the lane's own duration is the
  distance from this line to `lane: done`.

It costs two reads per run, counted in `API call(s) spent`, made with the merge
App's token and needing its `Actions: read` — the permission the check_suite
lineage read already asks for. Each read is bounded to ten seconds where the
runner has `timeout`, both happen inside the pass budget, and a failure is one
line and nothing else:

```text
lane: could not read how long this run waited for its runner and the 'merge-lane-main' lock (run attempt started 'unread', this job started 'unread') — nothing depends on it, the lane goes on
```

Outside a workflow run — the self-tests, a shell — nothing is asked and nothing
is printed.

### A settled-red head is read once

**Measured 2026-10-08**, on a repository with 53 open pull requests of which 43
had a failed required check and nothing still running. A pass logged
`merge:ready` for the one green pull request sixteen seconds in and merged it
two and a half minutes later, because every other pull request was read in full
first: five calls and about three seconds each to be told `skip:red`. The pass
after the merge — the one that re-reads the world — then walked the same list
again at six seconds apiece (the merge had reset every mergeability
computation, so each read slept and asked again) and ended, five minutes later,
on `nothing actionable`. The job held the lane's `concurrency` group throughout,
so the next pull request to go green waited for all of it.

A head is **settled red** when every required check has finished on it and at
least one failed: `failed > 0`, `pending = 0`, `missing = 0`. For such a head
the rule can only answer `skip:red`, `skip:conflict` or
`wait:mergeability-unknown` — none of which the lane acts on — whatever its
mergeability, its age and its distance from the base turn out to be.
`lane_settled_red` is that test, and the decision self-test enumerates the
claim. So:

- **The check reads come first, and a settled-red head stops there.** It pays no
  detail read, no mergeability sleeps, no head-commit read and no base
  comparison. Its line reads `skip:red … — every required check has finished and
  one failed, so mergeability, age and the base comparison were not read`. A
  pull request that used to read `skip:conflict` because that came first now
  reads `skip:red`; the queue shows `unread` (or `n/a`) under *behind*.
- **A later pass of the same run does not read it again.** While the list still
  shows the same head sha, the line reads `… api-calls=0 — not re-read: settled
  on this head in pass N of this run`. A push changes the sha; a draft flip or
  a label change is decided from the list before this is consulted. The only
  other thing that can change the answer is a new check run on that head, and
  its completion starts a lane run of its own. Nothing is remembered between
  runs.

**Which pull request wins is unchanged**: a settled-red head was never in the
ranking. A failed head with a check still pending or missing is *not* settled —
past the in-flight budget it becomes a `drop`, which ranks first — and is read
in full as before.

What this does not do is merge the green pull request before the walk ends. The
ranking puts the **oldest** head first at equal priority, so the newest green
pull request wins only once every older one has been shown not to be ready, and
that takes its check reads. The walk is cheaper per pull request; it is still a
walk.

### The App quota is shared

Every repository's lane and branch reaper authenticate as **one** merge App
installation, and an installation has **one** hourly REST quota however many
repositories it spans (GitHub starts an installation at 5,000 an hour and scales
it with repository count to a ceiling of 12,500; every lane run now logs the
installation's actual `limit`). `pr-guard` runs on the job's own
`GITHUB_TOKEN` and does not draw on it.

**Measured 2026-09-17.** From 12:57 UTC every lane in the fleet failed with
`API rate limit exceeded for installation` at "cannot list the open pull
requests", and green, clean pull requests on a consumer repository sat unmerged.
The App-token runs in the hour before, per repository: 33, 25, 22, then 4 each
for three more, 3, and 2. The top consumer was one repository and one pattern:
it had 35 open pull requests of which **33 were stale Dependabot
drafts** (28 of them conflicting). A draft's verdict is `skip:draft` whatever its
checks say, but it was decided *after* the per-candidate reads — a detail read,
a head-commit read and both check surfaces, four calls apiece. The last good run
before the outage logged 27 draft skips: about **115 calls for a pass that could
not merge anything**, times ~33 `workflow_run` triggers an hour, is ~3,800 calls
— most of the shared quota spent by one repository before any other lane asked.
The base-health read was also made twice per pass on the same tip.

What changed:

- **A draft is decided from the list read**, before the label gate and before
  any per-candidate call, so it costs nothing — the same rule #444 applied to the
  label. The pass measured above drops to roughly the base reads plus the
  ready pull requests: ~25 calls instead of ~115.
- **The base-health read is made once per pass**, not once to halt and again to
  vouch for the same tip.
- **Every pass logs what it cost.** Each candidate line carries `api-calls=N`,
  and the run logs `quota at pass start` / `quota at run end` (remaining, limit,
  used, reset) and `N API call(s) spent by this run`. A paginated read counts
  once, so the figure is a floor. When the quota runs short again, compare these
  lines across repositories instead of guessing.
- **A pass does not start below `quota-floor`** (default 500). The run logs
  `::warning::lane: SKIPPED, not idle — …` with the reset time, the job summary
  says *Skipped, not idle*, the queue issue keeps its last real snapshot, and the
  run stays green; the next trigger resumes it, and when no trigger comes the
  fleet-wide retry does ("A lost pass is retried", below). That is a skip, not
  blindness: a read that fails for any other reason still fails the run.
- **The floor is judged from the lane's own answers, not from `GET /rate_limit`**
  (#1543). Every `gh api` the lane makes is run with `-i`; the
  `x-ratelimit-remaining` / `-reset` headers of the newest `core` answer —
  a refusal included, which reports 0 — are what the guard compares to the
  floor. `rate_limit` lags the counter that refuses calls (the same reason the
  retry probes rather than trusting it, below), so a pass could start on a
  quota already spent. When no answer has carried the headers yet, the guard
  makes ONE ordinary counted read of the repository to get some; if even that
  answer carries none, the pass is held as *Skipped, not idle* rather than
  started blind. A window whose reset time has already passed is not held.
- **The graphql bucket holds a pass too, but only on what it said** (#1541).
  The open list is read from the `graphql` bucket, a separate 5000-point
  window, so its answers' headers are noted apart (`$LANE_QUOTA.graphql`). The
  guard holds on the core window as above OR on a KNOWN graphql window under
  the same floor. An unknown graphql window does not hold: the guard never
  probes it, because the read that would tell is the pass's own list read,
  which costs a handful of points. The cross-repository retry tick keeps
  reading the core window only; the lane's walk spends core, and a pass held
  on graphql is resumed by the next trigger after the reset.
- **A rate-limited status read no longer asks for a permission.** The
  commit-status warning used to say "grant the merge App `Commit statuses:
  read`" on any failure; on 2026-09-17 that was a 403 from the exhausted quota,
  on an App that already had the grant (the runs before 12:57 read the surface
  without the warning). It now names the rate limit when that is the cause.

If `SKIPPED, not idle` appears every hour, a repository is overspending. The
usual causes, in order: a pile of stale drafts or conflicting pull requests that
nobody closes (non-draft conflicts still pay their reads), a CI workflow whose
completions fire the lane many times an hour, and a `require-label` pin waiver
reading files for every unlabelled candidate.

### A lost pass is retried

A pass skipped under the quota floor ends green, and a pass that fails part-way
on the quota ends red — and until #1463 neither was ever run again. The next
trigger is a CI completion, which never comes when every pull request is
already green, and a consumer's backstop is daily. A consumer repository, 2026-09-30 to
10-01: twelve green pull requests sat until a person dispatched the lane.

`merge-lane-retry.yml` closes that, once, for the whole fleet. It runs **in
this repository only**, every fifteen minutes, on a hosted runner — free,
because this repository is public, which is why the timer is here and not a
short cron in each private consumer. For every `pool` and `lane` row of
`fleet/repos.tsv` it dispatches that repository's lane on its default branch
(read from the API) when **all** of these hold:

- the repository has an open, non-draft pull request on its default branch
  that GitHub reports as `CLEAN`, `UNSTABLE` or `HAS_HOOKS` — ready by the
  ruleset's own required checks;
- no lane run, in either lane file, has **succeeded** in the last 15 minutes
  (`retry-after`), and none is queued or running;
- it has dispatched that repository fewer than 4 times in the last six hours.

So a lost pass is retried within 30 minutes: at most one tick that still sees
it as recent, and the one after. The rule is `lane_retry_verdict` in
`scripts/ci/merge-lane-retry-decision.sh`, pure, with every refusing arm
mutation-tested in its self-test.

**It never starts a pool host.** The dispatch goes to `merge-lane-events.yml`,
which is hosted by construction. A `lane`-tier repository that still has only
`merge-lane.yml` is dispatched through it (that tier is hosted); a `pool`-tier
repository in that shape is **held and reported**, because its one file runs on
the pool label. Migrate it (the note under "Wiring a repository") to be covered.

**It does not drain the quota it is recovering from.** Before every REST call
the tick reads the core window from the `x-ratelimit-*` headers of its own
newest REST answer, never `GET /rate_limit` (#1548); under the lane's floor the
tick stops there. Before its first REST answer the window is unknown, which
does not hold, so that first read is the probe. The pull-request
read is one GraphQL query per repository, charged to the `graphql` bucket and
not the REST one the lanes share. REST is spent only on a repository with a
ready pull request: three reads and the dispatch.

**Reading a run.** One line per repository, in the log and on the run summary:

| line | meaning |
|---|---|
| `skip:nothing-ready` | no pull request GitHub calls ready |
| `hold:recent-pass` / `hold:pass-in-flight` | the lane is doing its job; nothing to retry |
| `dispatch:<file>` (`would-dispatch:` in a dry run) | a lane pass was started |
| `hold:retries-exhausted` | four retries did not merge it: the lane is holding that pull request **on purpose** — read the lane's own summary, not this one |
| `hold:pool-single-file` | an unmigrated pool repository; dispatching it would start a host |
| `hold:events-workflow-disabled` / `hold:no-lane-workflow` | GitHub disabled the file, or it is not there |
| `hold:unreadable` | a read failed; nothing is dispatched on a guess |
| `HELD, not idle` | the App quota is under the floor; the next tick asks again |

Everything from `hold:retries-exhausted` down is also a `::warning::`, because
the run stays green.

**Arming it.** Unarmed, every tick is a dry run. Two operator steps, in order:

1. Grant the merge App **Actions: Read & write** and accept it on the
   installation — dispatching a workflow in another repository is that
   permission and nothing less. Until it is accepted an armed tick fails with
   `the merge App may not dispatch a workflow`, naming this section.
2. Set the repository variable `MERGE_LANE_RETRY_ARMED` to `true` here.

`MERGE_LANE_ENABLED` gates the job as it does the fleet audit's: without the
App secrets there is nothing to read with.

### A failed pass is followed by one more

The watchdog above is fleet-wide and slow by design: fifteen-minute ticks, and
only after `retry-after`. A pass that FAILS is also followed up inside its own
run, at once. `merge-lane.yml` has a second job, `recover`, which runs only
when the `lane` job's result is `failure` and the run was not itself started by
`workflow_dispatch`:

1. `recover` mints its own merge-App token and, after 30s, PROBES the App's
   quota with one real read (`GET repos/<repo>`).
2. An answer that is not a rate-limit refusal ends the wait at once. While the
   probe is refused, `recover` waits until the `x-ratelimit-reset` header of
   that refusal, but asks again at least every 60s, and stops waiting after
   900s in total.
3. It dispatches `recover-workflow` (default `merge-lane-events.yml`) on the
   repository's default branch, ONCE.

Measured on IntegrateIT 2026-10-10: two passes failed on `API rate limit exceeded
for installation ID ...` within a minute, and a green pull request sat for 824s
until an unrelated CI completion started another pass.

**It probes rather than trusting `GET /rate_limit`.** The job used to sleep until
the `core.reset` that `rate_limit` reported, capped at 900s. That number is not
the throttle's: on IntegrateIT 2026-10-11 pass 38115253421 was refused `API rate
limit exceeded for installation ID ...` at 05:35:37 while `rate_limit` on the same
token had just said `remaining=3390`, and one second later said `used=0`,
resetting an hour out. The old job slept its 900s cap twice on that number,
holding the lane's lock, and five green pull requests waited 26-47 minutes. A
probe answers the only question that matters — would a pass be refused now — and
the 60s re-probe bounds how wrong a refusal's own header can be. Script and
measurement: `scripts/ci/merge-lane-recover.sh`.

**The dispatch uses the run's `GITHUB_TOKEN`, not the App.** The App's
installation budget is what just ran out; `GITHUB_TOKEN` draws on the
repository's own. A `workflow_dispatch` made with `GITHUB_TOKEN` does start a
run — it is one of the two documented exceptions to "events from GITHUB_TOKEN
trigger nothing". It reaches the script as `DISPATCH_TOKEN`, never `GH_TOKEN`,
so the lane's own steps still cannot act as anything but the App.

**The calling job must grant `actions: write`.** A reusable workflow's jobs get
at most what the caller's job grants, so both caller examples above carry
`actions: write` beside `contents: read`. Without it the `recover` job fails
with a 403 and says so; the lane itself is unaffected.

**One dispatch, never a loop.** The recovery's pass arrives as
`workflow_dispatch` carrying `inputs.recovered: "true"`, and a failed dispatched
pass is not recovered again. `github` in a reusable workflow is the CALLER's
context, so `recover` can read three things, and skips on any of them: the event
name (`workflow_dispatch`), the marker (`github.event.inputs.recovered`), and
`github.event.workflow_run.event == 'workflow_dispatch'`. The last is the loop
a `recover-workflow` that is a CI workflow would otherwise make: its completion
re-triggers the lane by `workflow_run`, which is neither a dispatch nor carries
the input, but whose payload names the event of the run that completed. A pass
that keeps failing (a revoked key, a removed App) is red on that run and the
watchdog, after its own cap, reports it. A `cancelled` lane run is not
recovered either: it is a pending pass evicted by a newer arrival, which reads
live state.

**Consumer change: declare the `recovered` input.** The dispatch sets
`inputs.recovered`, and the REST API answers 422 to an input the target workflow
does not declare, so the `recover-workflow` file (default
`merge-lane-events.yml`) needs `workflow_dispatch: inputs: recovered:` as in the
example above — a string, optional, never read by anything but the lane's `if:`.
Without it the dispatch is refused with a 422 the log names and the lane is
unaffected. A `recover-workflow` is expected to be the events file: pointing it
at a CI workflow works only because of the `workflow_run` arm above.

**The lane never merges a fork's pull request.** The open-list read asks GitHub
whether each head lives in another repository, and one that does is `skip:fork`
before the label gate, the checks and the batch, so no label admits it and its
code is never pushed to a `lane/batch-*` branch. The fresh read before the merge
call asks again. An answer that is missing counts as a fork. Review it and merge
it by hand.

**A fork cannot hold the lock.** `recover` does not run for a `pull_request_target`
event whose head repository is not this one (`github.event.pull_request.head.repo.full_name
!= github.repository`; a deleted fork reads as a fork). Without it an outside
contributor could toggle their own pull request between draft and ready to start
lane runs, and each failing one would hold the repository-wide `merge-lane`
concurrency group through a wait of up to 900s. The pass itself still runs
and its failure is still red; only the recovery is skipped, and the watchdog
and the next CI completion cover it. The same holds for a `workflow_run` event
whose completed run came from another repository
(`github.event.workflow_run.head_repository.full_name != github.repository`,
#1524): the lane job lets a fork's genuine CI completion through to merge, but
its failure is not recovered. An absent head repository compares unequal, so
it skips too.

**The wait holds the caller's lock.** The caller job's `concurrency` group
covers the whole called workflow, `recover` included, so other passes queue
behind the wait. That is the point rather than a cost: a pass started while the
App's quota is refusing would fail the same way, and the probing keeps the hold
to the refusal itself plus at most one 60s interval.

**Inside a pass, a rate-limited call is made once more** when the window
reopens soon: a secondary limit (asks for a minute), or a primary one whose
reset is under 90s away and inside the pass budget. The reset is the
`x-ratelimit-reset` the REFUSAL ITSELF carried, never `GET /rate_limit` (#1548):
only a refusal whose own headers say `remaining=0` with a reset ahead is waited
out to that reset. One that still shows quota left, or carries no headers, came
from a limit the window does not describe, and the call is made once more after
a minute instead of being refused for an hour. Every `gh` call goes
through `lane_gh_retry` in `merge-lane-fetch.sh`, but only a READ is made again.
A write (`gh api -X ...`, `-f`, `--input`: `PUT pulls/N/merge` above all) is
attempted once, because the wait can be up to 90s and what the lane decided on
(reviews, labels, the base) can change in it; repeating the merge afterwards
would merge on a verdict nobody re-checked. A refused write ends the pass, and
`recover` dispatches another that decides again from live state. Anything
longer than the wait fails as before and is left to `recover`.

### A label applied after the green

**Only applies under a label gate**, which the fleet default no longer is — see
`require-label` in the caller above. Kept because re-narrowing a single
repository is legitimate, and this is the failure it brings back.

The two triggers above answer *CI finished* and *time passed*. Neither answers
**a human labelled it**, and under `MERGE_LANE_REQUIRE_LABEL` that is the event
that arms a pull request — routinely the LAST thing to happen, because the
reviewer labels once the checks are already green.

So the ordinary sequence is: CI completes, the lane runs, logs
`skip:no-label`, and stops. The label arrives a minute later and dispatches
nothing. The pull request is then green, labelled, `mergeable_state: clean`,
and waiting on the schedule — which reads as a broken lane, because every
visible signal says it should have merged. On the daily backstop every caller
now runs, that is **up to 24 hours**, which is worse than the Mergify latency
this lane was built to remove.

`pull_request_target: [labeled, ready_for_review]` in `merge-lane-events.yml`
closes it, and it is the cheap fix rather than the thorough one on purpose: it
dispatches once per label event, on a hosted runner, instead of on a timer, so
the repository gets seconds of latency for about a billed minute. Tightening the
cron instead buys the same latency at 96 runs a day. The review relay closes
the same gap for an approval or a bot review arriving after the green — also a
state change no CI completion follows.

Two things make `pull_request_target` safe here, and both must stay true:

- **The lane never checks out the pull request.** Its one `actions/checkout`
  clones `implementation-repository` at the commit the caller's `uses:` pinned — this
  repository, at the pinned release. No code from the pull request is read,
  let alone run, so the usual `pull_request_target` hazard (a privileged token
  handed to a fork's tree) has nothing to act on.
- **Labelling requires write access.** A fork author cannot dispatch this;
  only someone who could already merge can.

`check-runner-policy.sh` RUNNER4 sees `pull_request_target` and marks the
workflow fork-reachable, which means any **fleet-reachable** job in it needs a
fork guard. The trigger lives only in `merge-lane-events.yml`, which runs on
`ubuntu-latest`, so nothing in that file is fleet-reachable and the rule is
satisfied by construction. If you move the trigger into the pool-label file,
RUNNER4 will stop you, and it is right to.

`pull_request_review` is NOT safe the same way, which is why no lane file
carries it. Unlike `pull_request_target`, it runs the workflow as defined at the
pull request's merge ref, and anyone — a fork's author, a review bot on every
pull request, Dependabot's branches included — can fire it. RUNNER4 counts it,
and `pull_request_review_comment`, as fork-reachable for that reason. The lane
hears reviews only through the secretless relay's completion; see "Why a
review reaches the lane through a relay", above.

### Holding a pull request back, and the read right before the merge

**Draft is the hold, everywhere.** A draft is skipped from the list read and
refused again on the fresh read below.

**Removing the label is a hold ONLY under a label gate.** With the fleet
default `require-label: ''` — this repository, Apigee-Portal and
Specaria-Platform as of 2026-10-10 — the lane never asked for a label, so taking
one off changes nothing. That is what happened on #1514: PR #1513 lost
`ready-to-merge` at 13:42:20Z, the pass that merged it (run 38056919548) only
*started* at 13:45:03Z, logged `REQUIRE_LABEL:` empty, and merged it at
13:45:20Z. No stale snapshot was involved; there was no gate to honour. To hold
an ungated repository's pull request, mark it draft.

**And the hold is re-read immediately before every merge call.** The walk reads
every candidate first and the batch acts afterwards, up to `max-actions` merges,
so the read a merge rests on can be the whole walk old — minutes on a large
repository. So `lane_take_action` reads the pull request once more, right
before the `PUT …/merge`, and `lane_premerge_verdict` (in
`merge-lane-decision.sh`) answers `ok` or a skip:

| fresh read shows | verdict | outcome |
|---|---|---|
| not `open` | `skip:not-open(<state>)` | not merged this pass |
| a draft | `skip:draft` | not merged this pass |
| a head in another repository | `skip:fork` | never merged by the lane; a person merges it by hand |
| a head other than the one whose checks were read | `skip:head-moved(a->b)` | not merged; the next pass reads the new head |
| no `require-label` label, under a gate, and no pin-bump waiver for this head | `skip:label-removed(<label>)` | not merged this pass |
| anything unreadable | `skip:fresh-read-unreadable` | fails closed |

A skip is a `::warning::lane: #<n> NOT merged — …` line, and it skips that one
pull request only: the batch goes on. The merge call still passes `sha=`, so a
push between the fresh read and the call is refused by GitHub itself. Cost: one
read per merge, never per candidate. Pinned by `lane_premerge_verdict`'s cases in
`merge-lane-decision.selftest.sh` and by `behavioural_premerge_cases` in
`merge-lane.selftest.sh`, which runs the real `lane_take_action` against a
stubbed `gh` and fails if a held pull request reaches the merge call.

**A merge the base already holds is not tried again.** Measured on
entity-platform on 2026-11-04: the merge call for one pull request got a 502,
but the squash commit landed, and GitHub kept the pull request open for ten
more minutes. Every pass ranked it first again. Each retry got a 405 "Merge
already in progress" or another 502, which ended the batch, so seven runs in a
row ended `0 action(s)` while fifteen green pull requests waited. Two retries
that went through added empty commits to `main`. Two changes stop this:

- After the fresh read, `lane_take_action` reads the last 30 commits on the
  base. If one is GitHub's merge of this pull request (`lane_landed_commit`: a
  subject ending `(#<n>)`, or `Merge pull request #<n> …`), it logs
  `NOT merged — it is already on <base>` and skips the pull request for this
  pass. If the list can't be read, the merge goes ahead as before, still
  guarded by `sha=`.
- `lane_report_refusal` treats a 5xx or "Merge already in progress" as having
  no answer, not as a refusal. It skips that one pull request (return 2) and
  doesn't end the batch.

Cost: one more read per merge.

### Waiting for the automated reviewers

Codex reviews cost credits, and the fleet was spending them on pull requests
that were about to change. A red pull request gets pushed again; the review of
the version that failed is a review nobody keeps, and the fix then buys a
second one. So the fleet stopped asking at *pull request opened* and started
asking at **CI green** — see `docs/ai-code-review.md` for that half.

That creates the problem this gate solves. The review request and the merge
decision are now dispatched by the *same* `workflow_run` completion, so the
lane, left alone, merges while the reviewer is still reading. The credits then
buy a comment on a closed pull request, which is worse than not asking.

`review-bots` names the logins to wait for. A pull request that is otherwise
`merge:ready` becomes `wait:review` until each of them has published something
about **the head sha** — the queue table says so and nothing is commented. A
review that arrives wakes the lane through the review relay. A grace that runs
out wakes nothing, because a clock is not an event: while no more than 180
seconds are left, the run that saw the hold sleeps until it clears and reads
again. Past that, the lane waits for the next event or the daily backstop. See
"The schedule is a backstop" (#1402).

**Two surfaces are read, and the second one is not optional.** Codex publishes
a review object only when it has findings; when it finds nothing it reacts with
a thumbs-up and edits one summary comment naming the commit it read. A gate
that only knew about `/pulls/<n>/reviews` would hold every clean pull request
for the whole grace and then merge it warning that nobody had reviewed it — so
an issue comment by the same login naming the head sha counts as an answer.

**This is the only gate in the lane that fails open, and that was a decision
rather than an oversight.** The reviewers are third parties. The case that
settles the direction is the ordinary one: a Codex account runs out of credits
and then publishes nothing, for any pull request, until somebody tops it up. A
gate that failed closed there would stop the whole fleet merging and hand a
vendor's billing page authority over this repository. So the wait is bounded by
`review-grace-seconds`, and past it the lane merges and writes a warning
annotation naming the pull request and the sha.

**Two annotations, because they send you to different places.** A verdict
carrying `stale=<n>` means a listed reviewer read an **earlier commit on this
same pull request** and was never asked about the head that landed — a healthy
reviewer, an unasked commit, not an outage. `pr-guard` re-requests the review on
every push precisely so this does not happen, so seeing `stale=` means that did
not work and the place to look is the guard's run on the last push, not a
vendor's status page. Without `stale=`, the annotation means what it always
meant: nobody answered at all, and on every pull request that is a reviewer that
is down.

**Sixty seconds, not ten minutes.** The grace closes a *race*, not a think.
The review request and the lane are dispatched by the same `workflow_run`
completion and land within about a second of each other; without a hold the
review is bought and then arrives on a commit already on the default branch.
A minute covers that. It was 600 on the reasoning that it should outlast
a reviewer, which had the clock wrong — Copilot starts at pull-request *open*
and has had the whole CI run to finish before the lane ever looks, so the extra
ten minutes bought nothing and were paid on every pull request in the fleet.

The cost is real and worth stating: Codex *is* only asked at CI-green, so it
starts when this clock does and takes 2-4 minutes. At sixty seconds it will
not be waited for, and its findings will land on a merged pull request. The gate
fails open, so nothing is lost but the ordering. A repository that wants Codex
to land before the merge passes a larger number and pays that latency on every
pull request to get it.

**The grace is measured from the moment the reviewers could have started —
the last *required* check to finish, on either surface.** Not the head commit's
date, which would charge a pull request for the whole of its own CI run and
expire the grace before the first pass on anything opened yesterday. Two things
follow, and both were live defects until #527:

- **A required context can be a legacy commit status**, which `check_counts`
  already accepts. Statuses are a different API and carry no check-run, so a
  repository whose required contexts are statuses had no clock at all: the read
  came back empty, an unreadable clock reads as expired, and the hold ended the
  moment it began — armed, green, and waiting for nobody. Both surfaces are
  read now.
- **Only the configured required contexts count.** Unfiltered, any check run at
  all moved the clock forward — a slow optional job, a coverage bot, a fork's
  leftover — and held a green pull request past the grace you configured.

When neither surface names a required context, the newest timestamp of anything
on the commit is used instead. That fallback is deliberate: a repository whose
required list names something nothing publishes would otherwise be handed an
empty clock, which is the "expired" reading this whole paragraph exists to stop
producing by accident.

The annotation is written **beside the merge**, not during the walk. A pass
classifies every open pull request and merges at most a handful of them, so a
warning written where the verdict is computed would name candidates that were
never merged — including in a dry run, which merges nothing at all. Since this
annotation is what an operator reads to decide the reviewer is down, a warning
for a merge that did not happen is worse than no warning.

That warning is the thing to watch. On one pull request it is a slow reviewer.
On **every** pull request it is a reviewer that is down — credits, most likely
— and the number is not what is wrong.

The gate can only ever delay a merge the required checks have already approved.
It never approves one, and it is asked only of a pull request already ranked
`merge:ready`, so it costs two API reads per merge rather than two per open
pull request per pass. That distinction is #444, and it is what keeps a pass
inside the job's timeout.

### Behind the base is only a problem if the base says so

The lane used to refuse to merge anything that was behind its base, full stop,
and update the branch instead. That is correct on a base that sets GitHub's
**strict** required-status-checks policy — "require branches to be up to date
before merging" — and it is a self-inflicted wound on a base that does not.

On a non-strict base GitHub will merge a branch that is behind. Updating it
anyway:

* throws away a green suite and spends a **full CI run** rebuilding the same
  answer,
* moves the head sha, so the pull request needs a fresh label event or CI
  completion to be looked at again, and
* loses the race on a busy repository — the base moves again before the
  re-run lands, so the pull request goes straight back to being behind and
  **never converges**.

Measured on a consumer repository, 2026-08-25: about twenty of roughly seventy open pull
requests sat in `update:behind` on every pass of a base whose ruleset reported
`strict_required_status_checks_policy: false`. The lane spent its entire
`max-actions` budget updating branches that had been mergeable the whole time,
merged nothing, and — because each pass re-reads the world once per action —
ran for fourteen and a half minutes against a `timeout-minutes: 15`. The
symptom an operator sees is "lots of green pull requests, nothing merging", and
every individual verdict in the log looks reasonable.

So the lane now **asks the base** rather than assuming. Once per run it reads
`repos/{owner}/{repo}/rules/branches/{base}` — the *effective* rules for that
branch, so one call covers every ruleset that matches it, plus classic branch
protection — and only emits `update:behind` when that base is strict. The log
says which answer it got:

```
lane: main does not require a branch to be up to date — behind still merges
```

It **fails closed**: an unreadable answer is treated as strict, because being
needlessly strict costs one CI run while being wrongly permissive asks GitHub
for a merge it will refuse. The `require-up-to-date` input pins it to `true` or
`false` for a base whose rules the lane's token cannot read; leave it at `auto`
otherwise. Auto-detection is deliberate rather than a per-repository input: a
copied setting is a second statement of a fact GitHub already publishes, and
this lane has already been bitten once by two lists that had to be kept equal by
hand (see the phantom required check, above).

If you *want* linear history, set the policy on the branch. The lane will see
it and go back to updating.

#### What a non-strict base also buys: a pass that finishes

The same answer changes how much work a pass has to do, and on a large backlog
that is the difference between draining and stalling.

The lane normally acts on **one** candidate and then reads the entire world
again, because a merge moves the base and every `behind_by` it computed a moment
ago is now stale. With `max-actions: 4` that is five full walks of the open pull
request list per run. On a repository with ~86 open candidates each walk is
minutes, the run hits `timeout-minutes: 15` part-way through, and the
`concurrency` group cancels whatever queued behind it — a lane that looks dead
while every individual verdict in its log is correct.

On a base that does **not** require a branch to be up to date, the re-walk buys
nothing:

- a merge cannot make another pull request's required checks less green — they
  were reported against *its* head, which the merge did not touch;
- being behind is not a condition the repository imposes, so a moved base
  changes no verdict;
- the one thing a merge *can* change is whether another branch still applies
  cleanly, and the merge API refuses that itself with a `405`.

So on a non-strict base the lane spends its whole `max-actions` budget from a
single reading of the ranking, stopping the moment GitHub refuses anything —
that refusal is the signal the world moved, and the next pass reads the world it
moved to. On a strict base the behaviour is unchanged: one action, then re-read.

**Except a refusal that is about that one pull request only.** Those are
skipped — the candidate is not merged, not counted, not demoted, and the batch
goes on to the next one; `lane_report_refusal()` returns `2` for them instead of
`1`. Every skip is named in the run log in GitHub's own words, and the ones a
contributor can act on are also commented on the pull request once per head sha
(`<!-- merge-lane:refused:<sha> -->`).

**Every `merge` the pass ranked and did not act on gets a line saying why**
(`lane: not acted on this pass: #N (<verdict>) — <reason>`; it does not start with `lane: #N`, which is a verdict line): the batch was used
up, the pass deadline came, the base-health check stopped the batch, a refusal
ended the pass, or the base moved or could not be re-read. Without it a run
that logs a page of `merge:ready` and then `done, 0 action(s)` has nowhere left
to look. The skip arms, in order:

| GitHub says | Why it is this pull request only | Commented |
|---|---|---|
| ``… without `workflows` permission`` (403) | the App may not write `.github/workflows/**` on this installation — see above | no (an installation fix, not the author's) |
| `Required status check "X" is expected.` or `N of M required status checks are expected.` (405) | a check_suite disagreement about this head — see "Superseded check_suite vs a required context". GitHub uses both wordings; matching only the first ended every pass on a consumer for over an hour (2026-11-13), behind one pull request whose ruleset still read a cancelled duplicate CI run | yes |
| `Waiting on code owner review from …` / `… approving review is required …` / `A conversation must be resolved …` (405) | the ruleset or branch protection also requires a review, which the lane's check-based read cannot see, so the pull request reads `merge:ready` | yes |

The review arm is measured: a consumer repository's run 36408270569 (lane v5.107.1,
2026-09-28), #21400 refused with `Repository rule violations found  Waiting on
code owner review from <owner>.` Before the arm existed that fell to the
"head moved" default, which ENDS the pass; #21400 ranked first on every pass
and nothing merged in the repository for 2.5 hours while about 17 pull requests
were `merge:ready`. Such a pull request is **not** classified up front as a
`wait:` verdict: `reviewDecision` is GraphQL-only — one more call per candidate
per pass against the App's shared quota — and it cannot see a ruleset bypass
actor, so it would hold pull requests GitHub would in fact merge. The merge
call is the one read that is never wrong about it; it is retried every pass and
lands on the first pass after the review does.

For the same reason the lane **skips the `behind_by` comparison entirely** when
the base is non-strict — one API call per pull request per pass that no verdict
consults. The queue table then shows `n/a` in the *behind* column rather than
`0`, because "not asked" and "up to date" are different facts and the table is
what an operator reads to decide whether the lane is working.

#### What a non-strict base costs, and the gate that bounds it

Everything above says what a merge *cannot* break. There is one thing it can,
and it is worth stating without hedging: **two pull requests that touch
different files can each be green alone and broken together.** Neither one's
checks were rebuilt against the other, so nothing in the lane, and nothing in
GitHub, notices before both are in.

This is a property of the base being non-strict, not of batching. Merging those
same two an hour apart, without re-running either one's checks, lands exactly
the same commit. Batching changes how *soon* it surfaces, not whether it can.
The only thing that removes it is turning
`strict_required_status_checks_policy` on for the base — the lane reads that and
reverts to one-action-then-re-read by itself — and the price is a full CI run
per open pull request per merge. On a repository with 90 open pull requests that
is thousands of Actions minutes to drain a backlog once.

A repository that wants to *prevent* it without paying for strict can declare
a compile-level [merged-result check](#the-merged-result-check) (#1820). Without
one, the lane does not try to prevent it. It **bounds** it, with two things:

1. **`max-actions` is the blast radius.** A pass merges at most that many before
   the world is read again, so it is also the most that can land on top of a
   break before anything can notice. Raise it to drain a backlog; bring it back
   down for steady state.
2. **The lane refuses to merge onto a base that is already red.** Before it
   reads a single pull request, every pass reads the *required checks on the
   base tip* — the same read it does on a head — and if one of them has
   **failed**, the pass stops there. The reason is logged as a workflow
   annotation and written across the top of the queue snapshot, and the lane
   resumes on its own as soon as those checks pass. On an armed base the tip is
   re-read between merges too, so a semantic conflict costs the one merge that
   caused it rather than the batch it arrived in — see *once the gate is armed*
   below.

   **The one exception is the fix itself (#1443).** Halting outright also
   refused the pull request that would clear the break, so a red base still
   reads the queue — and admits exactly one candidate per run, only if all of
   these hold:

   - every required check is green on its head, as for any merge;
   - its head **contains the red tip** (`behind_by` 0 against that sha — asked
     once even on a base that does not otherwise require up-to-date branches);
   - every check **failing on the base passed** on its head — a *skipped* one
     does not count, because it has not shown the break is gone.

   **A push-only base-health check is shown fixed by the required checks
   (#1482).** `base-health-checks` may name a summary that runs on a push to the
   base and never on a pull request (one consumer's `main-health`), so no head
   can ever report it. When such a check — not in `required-checks`, and with
   no check-run of that name on the head — is failing on the base, the lane
   reads the **required** checks on the same red tip, and the head counts as
   fixing it only if every required check failing there is `success` on the
   head. If no required check is failing on the base (the summary is red for
   some other reason) or none can be read, nothing stands in and the candidate
   waits. The log says `lane: '<name>' is not a required check — … passing the
   required checks failing on the base: <names>`.

   **When no required check is red, the lane runs the base-health check on the
   fix itself (#1830, #1761).** A consumer whose required checks never run on a
   push to the base has nothing to stand in: the stand-in list is empty
   whenever the push-only summary alone is red, and every fix used to read
   `wait:base-red fixes=0/1` until a person merged it (three times in
   December 2026). So for the **first** candidate in a pass that is otherwise
   everything a base fix needs — every required check green, `behind_by` 0
   against the red tip, and a head branch in **this** repository — and whose
   head has no check-run of the failing name, the lane dispatches the workflow
   that produced the failing check-run on the base (found from that check-run's
   suite, never from a file name) on the candidate's head branch:
   `POST /repos/{o}/{r}/actions/workflows/{id}/dispatches` with `ref=<branch>`.
   Its check-run lands on the head sha, and a later pass counts it by the
   ordinary rule: `success` merges the candidate as `base-fix`; a red result
   keeps it out like any other failing check. Nothing new is counted.

   - **One dispatch a pass**, and never twice for one head: a run of that
     workflow on the head sha in any status means no new dispatch. While it
     runs the row reads `wait` / `base-red fixes=0/1 — base-health '<name>'
     running on head`; other candidates read `… being run on another
     candidate this pass`.
   - **Never on a fork's head** — that would run a stranger's code with this
     repository's secrets. The row and log say so.
   - The workflow **must have a `workflow_dispatch` trigger**, and its job must
     tolerate running on a non-base ref (a consumer's `main-health` guards its
     base-only steps with `github.ref`). Without the trigger the dispatch is
     refused with 422; the log names the workflow and the lane waits as before.
   - Same token and grant as the re-run below: the calling job's own
     `GITHUB_TOKEN` with **`actions: write`**. A `workflow_dispatch` is one of
     the two events a `GITHUB_TOKEN` may start a run with.
   - Logged as `lane: dispatched '<workflow>' on #N (<branch> @ <sha>) to show
     the base fix`. Every case the lane cannot dispatch (fork, no trigger,
     a refused or unread call, a run that reported nothing) names why and the
     manual repair: run that workflow on the fix's branch from the Actions tab
     — the lane then counts its result on the next pass — or merge the green
     fix by hand.

   The log says `lane: base is red; #N is green on <checks> against the current
   tip <sha> — merging it as the base fix`, the queue row reads `merge` /
   `base-fix`, and every other candidate reads `wait` / `base-red …` with the
   condition it missed. After the fix merges the run ends: the new tip has not
   answered yet, and the base's own post-merge run decides what merges next. If
   the base-health read cannot name which check failed, the pass halts exactly
   as before.

   **A red base run is re-run once (#1529).** A single flaky failure of the
   base's health run used to halt every merge until the next push to the base
   (measured 2026-10-10: 38 minutes). A halted pass now re-runs the FAILED jobs
   of the base runs whose failed job names one of the failing checks — once,
   because a run on `run_attempt` 1 is the only one it touches. The POST uses
   the calling job's own `GITHUB_TOKEN`, so the merge App needs no Actions
   write: **the caller's lane job must grant `actions: write`** (the same grant
   the `recover` job already needs). Without it the log carries a warning and
   the pass halts as before. A dry run only logs `would re-run`.

   **One more re-run when the retry failed before the code ran.** On
   `run_attempt` 2 the lane re-runs once more only if the failing job's first
   failed step is `Set up job` or a checkout, or no step failed at all (a lost
   runner). A commit cannot break those steps. IntegrateIT, 2026-11-16: two
   `actions/checkout` "repository not found" failures in a row on two hosts
   halted merges for 26 minutes. A failure in any other step on attempt 2, and
   anything on attempt 3, still waits for a fix.

**The gate fails open, deliberately, and it is only as good as your post-merge
CI.** Only a definite failure halts it. A check that is *missing* or *pending*
on the base tip does not, because most repositories run their required checks on
`pull_request` only — every required check is then permanently absent on the
base tip, and a gate that halted on that would deadlock the lane everywhere the
day it shipped. An unreadable check surface lands in the same arm for the same
reason.

Which means: **if nothing runs the required checks on a push to the base, there
is nothing on the tip to read and the gate is inert.** To arm it, give the base
a post-merge run of the same checks:

```yaml
on:
  pull_request:
  push:
    branches: [main]
```

on whichever workflow emits the contexts named in `required-checks`. That is one
CI run per merge, against a strict base's one run per *open pull request* per
merge — the cheap end of the trade, and the whole reason the gate is shaped this
way.

**When one run per merge is still too much, narrow what the gate reads.** On
one consumer repository the required `ci` takes about thirty minutes, and at the rate the
lane now drains a backlog that is roughly twenty half-hour runs an hour to power
a gate that asks a single yes/no question. `base-health-checks` points the gate
at a different, cheaper list:

```yaml
    with:
      required-checks: |
        ci
        generic-binary
      # What gates a MERGE is above. What the base-health gate reads is this: a
      # fast post-merge job, not the full suite.
      base-health-checks: |
        main-health
```

`required-checks` goes on gating the merges themselves; only the base-tip read
changes. Leave it unset and the gate reads `required-checks`, which is the strict
reading and the right default for a repository that has not thought about it.

One warning, because it points the other way from everything else in the lane: a
name here that matches nothing counts as **missing**, and missing does not halt —
this gate fails open. A typo will not deadlock the lane; it will quietly disarm
the gate. Read the queue snapshot after changing it.

**Once the gate is armed, the lane merges only onto a tip that has answered.**
This is the half that makes the gate worth arming, and it is easy to miss why it
is needed: the halt above asks its question *once*, at the top of a pass, and a
pass on a non-strict base then merges several pull requests. The first of them
is exactly the merge that can turn the base red — two branches green alone and
broken together is the case this whole gate exists for — and without a second
look the rest of the batch lands on the break before any post-merge job has
reported. So on an armed base the tip is re-read between merges *and* at the top
of every pass, and nothing is merged onto it until its base-health checks report
green. An unarmed base is untouched by this: nothing answers for it, so there is
nothing to wait for and it drains as before.

**Except a merge the full tier already tested — it does not wait.** With
`full-check` set, a tip whose health check has not answered yet is not a stop for
the whole pass: the queue is still read (so `full-workflow` keeps being
dispatched during the wait), and exactly two kinds of merge land before the tip
answers:

- **The tested tip.** A candidate whose head *contains* the current tip
  (`compare/<tip>...<head>` behind by 0) and whose latest `full-check` check-run
  is `success` and was posted by `github-actions` — a run of the full workflow.
  A per-PR full run checks out the head itself (`workflow_dispatch` on the head
  branch, `actions/checkout` with no `ref:`), so the squash onto that tip is
  byte-for-byte the tree the full tier ran on. A `full-check` the merge App
  posted is a batch's vouch for a *combined* tree, so it does not count. Asked
  of the first action of a pass on a silent tip, and between merges.
- **A green batch, member by member.** `lane_full_batch_step` already merges
  only while the tip is the batch's base or its own last merge (`lane_batch_chain`),
  with no health wait between members — each merge reproduces the sequence the
  batch run tested. A batch partly merged in one pass now continues in the next
  without waiting for the tip its own merge made.

Everything else still waits: an `update`, a head behind the tip, a lane with no
full tier. **A red answer always stops** — the tip, or an ancestor inside the
staleness window — and a green batch is not merged onto a base that has since
answered red. Each tested merge says so in one line: `merges onto <tip> before
its base-health check answers`.

Two consequences worth stating plainly:

- **An armed repository merges at the pace its health job answers.** That is the
  cost of the guarantee, and it is why `base-health-checks` exists — point the
  gate at a two-minute job, not a thirty-minute suite, and the pace is fine.
- **The wait has a ceiling, `base-health-grace-seconds` (default 900).** The job
  answering for the tip is keyed to supersede its own runs, which is the only
  shape that can answer for the *current* commit, so on a busy base it is
  routinely cancelled before it reports. Past the grace window the lane proceeds
  with a warning rather than stalling. **Raising it is almost never the fix:** a
  lane warning that it proceeded unvouched on every pass has a health job that
  never finishes, and the number is not what is wrong.
- **That ceiling bounds one wait, not the waiting — and on a fast base the
  difference is a livelock.** The grace is measured from the *tip's* commit
  date, so every merge that lands restarts it from zero. Each wait expires
  correctly and the sequence never does. Measured on a consumer repository on 2026-08-26:
  a 6–14 minute `main-health` against a `main` advancing every 2–16 minutes, and
  the lane merged nothing for a working day while the backlog went in by hand —
  which is itself what kept `main` moving. **It is silent.** The pass halts
  before it classifies anything, so the run says `success` and `0 action(s)`
  with no `merge:ready` line above it, which is also exactly what an idle,
  healthy lane says. If a repository's lane has never merged anything, read the
  `lane:` notices, not the run conclusion.
- **The fix for that is `base-health-max-staleness-seconds` (default `0`, off).**
  Non-zero lets a green answer on a recent *ancestor* vouch for a tip that has
  not answered yet, which is the question the gate actually asks — is the base
  broken right now. Set it to a small multiple of how long the health job takes.
  It is deliberately opt-in. A fleet default was weighed and refused on
  2026-11-05 (#1705): on a quiet base the tip's own answer arrives inside the
  grace, and that wait is what catches two pull requests green alone and broken
  together. Only a base whose tip never answers in time gains from the window.

  What it relaxes is narrow, and each bound is enforced by the self-test rather
  than by this paragraph. The window is consulted **only** when the tip reads
  `unanswered` — a tip that answered red still halts the pass. The walk stops at
  the first ancestor that answered *either way*, so a red ancestor halts the lane
  instead of being searched past for an older green one. It is bounded by age and
  by `base-health-max-hops` (default and maximum 50). The hop cap is a cost
  cap, and the default keeps it from binding before the clock does. At five
  (#1668), and then at fifteen on entity-platform (#1705), it ended the walk
  first: a base whose push CI tests one tip at a time while the lane merges many
  pull requests in between has its newest green answer ~20 commits back, and the
  lane halted on a base that had answered green minutes ago. Lower it only to
  save API calls. Note the age is the ancestor's *commit* date, so the window must also
  exceed the health job's duration plus the time between its answers. And it is **closed for the rest of any run in which the lane has
  merged**, because an ancestor's answer predates that merge by definition and
  must not speak for a tip the lane itself created — which is the whole point of
  the between-merges check above.

  And note what it replaces. Past the grace, the unfixed behaviour is to merge
  *unvouched*, on no answer at all. A green answer from four minutes ago is
  strictly more information than that, not less.
- **`newer-incomplete-max-staleness-seconds` (default `3600`) bounds a
  different wait — the hold on a green check whose app still has an unfinished
  check_suite.** The lane will not merge a required check that is green in one
  check_suite while the same app has a *later* suite that has not `completed`,
  because that suite may still post its own occurrence of the name; without the
  hold GitHub calls the context `expected` and refuses the merge with a 405.
  That hold had no ceiling. A check_suite that never completes — which is what
  GitHub leaves behind for a workflow whose trigger never schedules a job, and
  exactly what the permanently-`queued` suites described below are — would hold
  every required name of that app for as long as the head sha lives, while the
  ruleset itself was satisfied the whole time. Those suites all belong to *other*
  apps today, which the hold never consults; nothing in the read guarantees that
  stays true.

  **An hour, because that is above every wait measured here.** Scale-from-zero
  warm-up is two to four minutes against a fifteen-minute `DEMAND_GRACE`
  ([fleet-audit.md](fleet-audit.md)), no job is given a `timeout-minutes` above
  thirty, and the worst real wait on record is a required job queued for
  thirty-one minutes behind hardcoded pool labels
  ([merge-queue-stall-recovery.md](merge-queue-stall-recovery.md)). Raise it in
  a repository whose checks legitimately post later than that.

  **The clock runs on the newest suite still holding, not on how long the lane
  has waited.** One suite stuck for three hours does not expire the hold while a
  sibling created thirty seconds ago is still running — that one has not had its
  chance yet, and it is the one that might post the name. The escape only ever
  *declines* the downgrade: a check that is red, absent or genuinely pending
  cannot reach it. A holding suite whose `created_at` the read did not return has
  no computable age and keeps holding, because unknown is not old.

  **It is loud.** When it fires the run carries a `::warning::` naming the app,
  the check, the suite id, its age and the bound, and telling you what to
  conclude if the merge then 405s anyway: the suite is posting late rather than
  stuck, and this number is too low for the repository. **Setting `0` gives up
  the bound** and restores the unbounded hold — the safest reading against a
  405, and the one that can leave a head sha unmergeable forever.
- **Wake the lane on the health job, not only on CI.** Add the health workflow's
  `name:` to your caller's `workflow_run: workflows:` list. Its completion is
  the event that unblocks the next merge, and a caller that only listens to CI
  learns the tip went green only at the next CI completion or the daily
  backstop — a pause between merges measured in hours on a base that answered
  in two minutes.
- **Join the names to the jobs, or the gate disarms itself in silence.** The
  names in `base-health-checks` are matched literally against the check-runs on
  the tip, and a name that matches nothing counts as MISSING — which does not
  halt. So a typo, or renaming the job that answers, breaks nothing, fails
  nothing, and leaves a repository merging onto an unverified base while the
  configuration still says otherwise. [`check-base-health-contract.sh`](../scripts/ci/check-base-health-contract.sh)
  is what joins the two files; run it in your own CI beside the other workflow
  gates. It reads the fallback too — **`base-health-checks` unset means
  `required-checks`**, so a caller that never opted in is still armed, against a
  list written for pull requests. A required check that runs only on
  `pull_request` publishes nothing on the tip, which is the same silent disarm
  arrived at without anyone choosing it.

#### The throughput ceiling this gate buys, and which way out was taken (#959)

The gate has a measured price, and it is a **ceiling** rather than a slowdown:
roughly `3600 / (base_health_duration + poll_interval)` merges per hour, per
repository. Below that rate it is free; above it, no amount of per-PR CI speed
is visible, because the queue is not waiting on CI.

**Measured** — a consumer repository, 2026-09-19 10:50Z–11:42Z: 14 merges in 52
minutes, inter-merge gaps 3, 3, 7, 3, 3, 3, 2, 3, 3, 5, 6, 6, 3, 5 minutes
(median 3). `main-health` over the same window, 8 runs: 83, 84, 95, 99, 140,
221, 86 seconds — median ~93s. The gap *is* the health job plus the poll
interval; nothing else in the window accounts for it, and 7 of the 11 open
non-draft pull requests sat `CLEAN` throughout. So a 20-PR backlog takes 75+
minutes to drain however fast the per-PR checks get.

Four ways out were considered. **Option 2 was taken; 3 and 4 were not**, and for
the same reason: they spend a safety property that was added on purpose, and a
throughput argument is not enough to buy it back. A fifth, added 2026-12-13, is
taken as an opt-in because it keeps the property option 4 would spend: every
merge is still checked on its own, before it lands.

| | Option | Taken | Why |
|---|---|---|---|
| 1 | Do nothing | no | The ceiling sits above the normal arrival rate, but it bites exactly when it hurts — once a backlog has already formed. |
| 2 | **Make the health job itself faster** | **yes** | Gives up no safety at all: every merge still waits for a fresh green answer on the tip it is landing on. Only the answer arrives sooner. |
| 3 | Bounded staleness (`base-health-max-staleness-seconds > 0`) | no, but available | Lets an *ancestor's* answer vouch for a tip nothing has answered for. Deliberately **opt-in per repository**: on a quiet base the wait for the tip's own answer is what catches two pull requests green alone and broken together (re-weighed and kept in #1705). |
| 4 | Merge a batch, then health-check once | no | Largest gain, largest blast radius: a batch that breaks the base implicates several pull requests at once and makes bisection harder. That guarantee is the reason the gate exists, so spending it for cadence is the one trade this design refuses. |
| 5 | A green merged-result check vouches for the tip it creates (`merged-result-vouch-max > 0`) | **yes, opt-in** | Not option 4: each merge in the chain is checked *individually, before it lands*, on the exact tree its merge creates (the tree GitHub produced is compared to the one the check ran on), so a break still implicates exactly one pull request. Base health keeps running behind as the backstop, a red answer still halts, and the chain is capped. Costs what the check does not cover (a pair that compiles but fails a test), which base health then catches one merge later. See [A green check vouches for the tip it creates](#a-green-check-vouches-for-the-tip-it-creates). |

**What option 2 actually was, and the prediction it has to answer for.** The
first move on it is the baked tool cache (#962): a pool host now carries the
pinned runtime outside every slot's `_work`, so `setup-node` stops
re-downloading it per job. Measured on the same repository and day, run
`35440557902`: 11 jobs, 637s of job wall time, **215s of it — 34% — in `Set up
Node.js`**. A `main-health` job wrapping a 10s type-check spent 93s, nearly all
of it setup. See the baked-runtime-toolchain bullet under *Isolation rules* in
[`README.md`](../README.md) for what is baked, how an operator changes it, and
why the slot's copy is rebuilt at every job boundary.

The prediction is falsifiable and should be checked rather than assumed: once
the image rolls out, `main-health` should fall from ~93s to roughly 30s and the
ceiling should rise from ~16 to ~40 merges/hour, with the gate unchanged. If it
does not, option 2 is exhausted and the trade in rows 3 and 4 has to be decided
rather than avoided.

**A repository can be paying the ceiling without ever getting an answer.** With
`base-health-checks` unset the gate falls back to `required-checks`, which are
pull-request checks that never run on the base tip (see the bullet above). The
answer is then `unanswered` by construction, every merge waits out the full
`base-health-grace-seconds` and proceeds anyway — all cost, no safety. Observed
on this repository on 2026-09-19: one all-green pull request with no competing
candidate took 23.5 minutes to merge across five lane passes. Run
[`check-base-health-contract.sh`](../scripts/ci/check-base-health-contract.sh)
before concluding a repository is merely slow. The related case where a
*completed* success on the tip still read as unanswered was #967, fixed in
v5.107.1 (see "The hold on a later, unfinished same-app suite" below).

#### And the half that runs before the lane: `pr-guard`

The base-health gate is a backstop — it acts after something has already
landed. The two things a non-strict base stops GitHub from telling an author
*while they can still do something about it* are handled by a separate reusable
workflow, [`pr-guard.yml`](../.github/workflows/pr-guard.yml):

1. **Is this branch looking at the current base?** `compare/<base>...<head>`
   gives `behind_by`; past `max-behind` the guard says so. A branch that is
   twenty commits behind has green checks that were reported against a world
   that no longer exists, and on a non-strict base nothing else will mention it.
2. **Is anyone else rewriting these files?** The changed-file list of this pull
   request, intersected with the changed-file list of every other open one
   against the same base. Overlaps are reported as a table naming the other pull
   request and the shared paths.
3. **Has the automated reviewer seen *this* head?** Copilot reviews the first
   push and then stops — fourteen of fifteen merged multi-commit pull requests
   in the fleet had no Copilot review on the head that landed. The lane then
   asks about a commit nobody was asked about and annotates the merge
   `UNREVIEWED`, which is documented below to mean the reviewer is *down*. The
   guard re-requests the review instead, and does it **here, on the push**, so
   the review runs beside CI and costs the merge nothing. `review-bots` defaults
   to `copilot-pull-request-reviewer[bot]`; set it to an empty string to opt
   out. The full argument, including what is *not* re-requested and why, is in
   [`docs/ai-code-review.md`](ai-code-review.md).

It runs on `pull_request` — `opened`, `synchronize`, `reopened`,
`ready_for_review` — so the answer is re-computed on every push, and it leaves
**one** comment that it edits rather than a new one each time. Drafts are
skipped. It needs no App: it writes nothing to a branch, so the caller's own
`GITHUB_TOKEN` with `pull-requests: write` is enough.

**Advisory by default, and both switches are separate.** A repository turning
this on has a backlog of pull requests that were all opened before the rule
existed, and a gate whose first act is to fail every one of them is a gate
everyone learns to ignore. So `enforce-freshness` and `enforce-overlap` each
default to `false`: advise while you drain, enforce once you are current.
`enforce-overlap` is the harsher of the two and should stay off in most
repositories — a shared lockfile, a changelog or a barrel file makes overlap
routine, and the useful output there is the comment naming who else is in the
file, not a red check.

**`max-behind: 0` is usually the wrong number.** It is the strict reading, and
on a base that merges every few minutes it marks nearly every open pull request
the moment anything lands: true, and useless as a signal. A small non-zero
tolerance asks the question people actually mean.

**What it cannot see** is the semantic conflict: two pull requests that break
each other through entirely separate files share no path, and the guard reports
them as distinct. That is deliberate — claiming otherwise would make a green
"no overlap" read as "safe to land". That case is what the base-health gate
above bounds, after the fact.

A minimal caller. The `uses:` line is deliberately not written out here: take the
one from the merge-lane caller above — same tag, same sha, both workflows ship
from the same release — and change the filename to `pr-guard.yml`. One pin to
keep current instead of two that drift apart, which is the same reasoning as
`implementation-ref`.

```yaml
name: PR guard
on:
  pull_request:
    types: [opened, synchronize, reopened, ready_for_review]
permissions:
  contents: read
# NOT `pr-guard-<number>`. See below — that is the callee's own group name.
concurrency:
  group: pr-guard-caller-${{ github.event.pull_request.number }}
  cancel-in-progress: true
jobs:
  guard:
    # uses: …/.github/workflows/pr-guard.yml@<the sha from the lane example>
    permissions:
      contents: read
      pull-requests: write
    with:
      runs-on: my-pool-label   # a private repository: self-hosted minutes are not billed
      max-behind: 10
      enforce-freshness: false
      enforce-overlap: false
```

**Do not give the caller the callee's concurrency group.** `pr-guard.yml`
declares `pr-guard-job-<number>` on its own job, and that expression is evaluated
in *your* repository's context. Several repositories require every workflow to
declare a top-level `concurrency:` — and the obvious name to reach for there is
`pr-guard-<number>`, which is one rename away from what the callee used to use.
When the two groups match and one of them cancels in progress, the called job
cancels the run that called it. What you see is a job with **zero steps, no log,
no annotation, and `completed_at` one second before `started_at`** — which is
byte-for-byte what a lost runner looks like, and sends you to the pool to
investigate a workflow bug. The `job-` infix exists to make the collision
impossible rather than merely documented; keep the caller's name distinct anyway.

### Two pull requests claiming the same number (`numbered-paths`)

Measured on 2026-11-04 in one consumer: two pull requests each added "the next
free" ADR number, both went green on their own CI, and the lane merged both in
one pass. The base's numbering gate went red, the lane halted every merge
(base red), and nothing merged for about 45 minutes until a renumber pull
request landed — the fifteenth such renumber in that repository in a week.
Another repository had the same with SQL migrations. On a base that does not
require up-to-date branches nothing else can see this: each pull request's
checks ran against a base that did not yet hold the other's file.

Name the numbered directories and the lane checks before it merges:

```yaml
    with:
      numbered-paths: |
        docs/adr/
        db/migrations/
```

Immediately before the merge call, a candidate that **adds** (or renames or
copies to) a file directly in one of those directories is compared with the
files the base tip already holds there, and with the files this pass already
merged. When its number is already taken under a **different** file name:

- it is not merged — verdict `hold`, reason `number-taken` in the queue table
  and the status issue;
- it gets **one** comment per head sha (marker
  `<!-- merge-lane:number-taken:<sha> -->`) naming the file that holds the
  number and the next number free on the base (one past the highest there,
  written as wide as the claim);
- it does not use one of the pass's `max-actions`, and every other candidate
  keeps merging. Of two candidates in one pass claiming the same number, the
  first merges and the second is held.

What counts as the number: the leading run of digits of the file name, after
an optional single `V` — `0249-foo.md` and `V0249__foo.sql` both claim 249, and
leading zeros do not count. A name without leading digits (`README.md`, a
Flyway `R__` repeatable) claims nothing. Deliberately nothing more configurable
than that. A file counts only when it sits directly in the listed directory;
list nested directories separately.

Not a clash: the same file name already on the base (the pull request's own
file, already landed or re-run), and a number whose old file this pull request
removes or renames away.

**Fail-safe: hold the one pull request, never merge blind, never halt.** If the
pull request's file list or a directory listing cannot be read, the candidate
is held for that pass (`hold:number-unread`, a warning in the log, no comment —
it is not the author's to fix) and the next pass reads again. A directory the
base does not have yet (404) is not a failure: it holds no number.

Cost: one paginated file-list read per merge candidate, and one tree read per
configured directory per pass, made only when a candidate actually claims a
number. Empty (the default) turns all of it off. A dry run never reaches the
merge call, so it does not exercise the hold.

### The merged-result check

**The gap.** On a base that does not require branches to be up to date, the lane
merges a pull request whose green was proven against an *older* base (see
[What a non-strict base costs](#what-a-non-strict-base-costs-and-the-gate-that-bounds-it)).
Measured on IntegrateIT on 2026-12-10: `main` went red three times in one day
from pairs that each passed alone, such as a stub missing an interface member
another pull request had just added, an import of a symbol another one had just
renamed, and two ADRs claiming the same number. While `main` is red the lane
merges nothing and every open pull request fails the same jobs. Tiered CI makes
this more likely, because each pull request runs fewer tests.

**What it does.** Declare a command and an image:

```yaml
    with:
      merged-result-check: |
        pnpm install --frozen-lockfile --prefer-offline &&
        pnpm turbo run typecheck --filter="...[$MERGED_RESULT_BASE]"
      merged-result-image: node:22-bookworm@sha256:<digest>
      merged-result-timeout-seconds: '300'
      merged-result-mode: report   # measure first; `enforce` (the default) acts
```

Just before the merge call a candidate is checked when **all** of these hold. The
check runs before the fresh pre-merge read of labels, draft state and head, so a
hold placed while it ran is still honoured:

- the command is declared (unset: nothing is read and nothing changes);
- the base does **not** require branches to be up to date (on a strict base a
  behind candidate is already `update:behind`, so the check adds nothing);
- the base tip is newer than the candidate's CI, meaning the earliest
  `pull_request` run on its head (an unreadable time counts as newer), and the
  head does not already contain the tip.

The lane fetches the tip and the head, merges them locally (the *merged
result*), and runs the command on that tree with `MERGED_RESULT_BASE` (the fork
point), `MERGED_RESULT_TIP`, `MERGED_RESULT_HEAD`, `MERGED_RESULT_PR` and
`MERGED_RESULT_TOOLS` (a read-only copy of this release's selector, see below) set.
Diffing against `MERGED_RESULT_BASE` covers everything the candidate **and** the
commits it is behind touched, which is the union a pairwise break lives in.

**Re-running the scoped set (#1886).** A repository on tiered CI can point the
command at the selection itself, so the merged result re-runs exactly the
tests T1 would pick for that union:

```yaml
      merged-result-check: |
        pnpm install --frozen-lockfile --prefer-offline &&
        sh "$MERGED_RESULT_TOOLS/merged-result-scoped.sh"
```

`MERGED_RESULT_TOOLS` is a read-only copy of this release's `select-tests.py`,
`lane-decision.sh`, `run-selection.py` and `merged-result-scoped.sh`. The
script selects against `MERGED_RESULT_BASE`, adds `--closure` when
`.github/ci-narrowing.json` on the tip says `closure`, exits 0 on `none`, runs
the targets, and exits 1 on `full`, which in enforce mode updates the branch so
its own full CI runs. A repository that moved either file (tiered-ci.yml's
`config` / `narrowing-state` inputs) sets `MERGED_RESULT_SELECT_CONFIG` /
`MERGED_RESULT_NARROWING_STATE` in the command; a named config the merged tree
lacks is red, never the defaults.

| result | enforce | report |
|---|---|---|
| green | merge | merge |
| red | `update:behind(merged-result-red)`: the branch is updated, its own CI re-runs, one comment per head with the last lines of output | merge, with a notice saying what enforce would have done |
| out of time | `update:behind(merged-result-timeout)`, never a merge | merge |
| conflict with the tip | `hold:merged-result-conflict` for this pass | merge (GitHub refuses it anyway) |
| unreadable (fetch failed or over its two minutes, head moved, no image, no docker, docker itself failed with 125) | `hold:merged-result-unread` for the rest of the run, never merged unchecked | merge |
| not enough of the run left | `hold:merged-result-no-time`: checked first on the next pass | merge |

A held or updated candidate does not use up one of the pass's `max-actions`, and
the rest of the batch goes on. A head that the check found red is not checked
again in the same run, even when its update was refused (a fork). The command
cannot answer in the lane's own codes: an exit of 3, 200 or 201 counts as red,
so a command can never claim "not behind". Each check logs one line in a fixed shape, so the
cost and the catch rate can be read off the lane's logs:

```
lane: merged-result #N <head> on <tip> (fork <sha>): rc=<n> in <s>s → <verdict> (mode=<mode>)
```

**Why in a container, and never in the lane's own process.** The lane job holds
the merge App's token, which can write the default branch, and the command runs
code from the pull request (its package scripts, its compiler plugins). A
process with the same uid can read the lane's environment through `/proc`. In a
container it sees its own throwaway repository checked out at the merged commit. That
repository is a fresh directory for every check and is never reused,
plus the lane's object store mounted read-only (borrowed through `alternates`,
so nothing is copied), and the copy of the selector tools mounted read-only
over it, so the pull request's code cannot rewrite what judges it. It sees no token, no docker socket, and no host process.
The lane's own repository is never mounted writable, because a hook or config
line planted there would run in the lane's next git call. Every host-side git
call also runs with hooks off and without the token in its environment. The
output is written by the lane from the container's stdout to a file outside
every mount, so the container cannot replace it with a link to something the
lane can read. On a rootless daemon (the pool) the container runs as its own root, which is
the slot's uid. On a rootful one (a GitHub-hosted runner) it runs as the lane's
uid, so it leaves nothing behind that the lane cannot delete. The output reaches
the log between `::stop-commands::` markers, so it cannot issue workflow
commands. The network is the runner's default, because a package install
needs one. That is the egress the pull request's own CI already has on the same
host, under the same per-slot metadata fence. In total the check gets no more
access than the pull request's own CI. The token that fetches the two commits is the job's own
`github.token`, which has `contents: read` and also `actions: write`. It reaches
only the fetch, through `GIT_CONFIG_*` environment variables, never through argv
or `.git/config`. It is removed from every other git call's environment. The fetch is full history, not `--filter=blob:none`, because the
container has no credentials for a partial clone's lazy fetches. The self-test
asserts that the `docker run` line forwards only the `MERGED_RESULT_*` facts,
plus the names a caller lists in `merged-result-env-passthrough` (below).

**What it costs, and the trade against strict up-to-date.** The check runs
*inside the lane's lock*, so every second of it is a second nothing else merges.
On a busy base almost every candidate is behind, so it runs on almost every
merge. A check of `T` seconds caps the lane at about `3600 / T` merges an hour.
On top of that, the first check in a run pays one full fetch. Keep the command
at compile level, or the scoped test set (`merged-result-scoped.sh`), filtered
to what changed, and give it a timeout you can afford. A check that times out becomes an update, which costs the full CI run
that strict up-to-date would have charged anyway. Turning strict on instead
costs a full CI run for *every* behind pull request on *every* merge. The check
costs one compile-level run per merge, and a full CI run only for the
candidates it finds broken. A check starts only if its timeout, a two-minute fetch allowance
(enforced) and the 15-second kill grace still fit in 720 seconds of the run. That
is the job's 15-minute ceiling minus the setup steps and the time to publish. The
timeout is capped at 600 seconds.

What it does **not** catch: anything the command does not run. The check is
skipped as "covered" when the tip's committer date is older than the
candidate's first CI run. A tip pushed directly, with an older local committer
date, can be misread that way (follow-up). A pair that
breaks a test but still compiles goes through, and so does a tip that moves
between the check and the merge call (a direct push to the base, since the lane
holds the lock). `main-health` and the base-health gate remain the backstop.

**Roll it out in `report` mode first.** Report mode runs the check and merges
exactly as before, so a repository can read the cost (`in <s>s`) and the catch
rate (`→ update:behind`) from real candidates before it lets the check change
anything. The revert is one line: remove `merged-result-check`, or set the mode
back to `report`.

### Checking a batch

**The ceiling it lifts.** One check per candidate caps the lane at one merge
per run once the check is slow. Measured on IntegrateIT in the first ~2h
enforced (2026-12-19 19:32–21:20Z): checks took 395–419s for the slowest
package and 126–239s for the rest. One check used up the run (the 720s fit
rule), and after that merge every other candidate's base had moved, so each was
`hold:merged-result-no-time`. `main` took 15 merges in 1h48m, against 49 in the
1h52m before enforcement, with 9 green pull requests waiting in a single pass.

**Opt-in.** The default is `merged-result-batch-max: 1`, which is one check
per candidate, exactly as before. A caller that passes nothing new keeps
today's behaviour when it re-pins. Raise it only after your check script reads
`MERGED_RESULT_HEADS` and `MERGED_RESULT_PRS` and treats each member as its own
side (see "The caller contract" below). Otherwise a check that compares "head
side against tip side" misses a break between two members.

**What it does.** With `merged-result-batch-max: N` (N > 1), the pass's
top N merges are merged, in rank order, onto the live tip in one throwaway tree
(the *stack*), and the check runs **once** on it:

- **Green:** all N merge, in that order, through the usual merge path. Each
  merge still does the fresh pre-merge read, `sha=`, the numbered-paths hold,
  and the base-health and `merges-per-verdict` rules between merges. The next
  member merges only onto the tip the previous member's merge made, directly on
  the one it was cleared on. Any other tip (a push in between, a member that
  did not land) ends the batch, and the rest are checked one by one, as before.
- **The base never stops on a tree no check in this run passed.** Only the
  member that ends a prefix whose own stacked tree a check *in this run*
  answered green (a *checked end*) leaves the base on a checked tree. The
  members before it merge on the promise that the pass reaches that end. So
  the first member of each stretch up to a checked end starts only if the pass
  can still merge the whole stretch: its action allowance (`max-actions` less
  what it already did), its base-health share (on an armed base:
  `merges-per-verdict` on a tip that answered green, what is left of a shared
  answer, otherwise 1), and its deadline (`pass-budget-seconds`, 30s per merge
  still to come). If it cannot, the cleared prefix shrinks to the last checked
  end, which is where the base already is, and the rest are checked one by one
  (log: `batch shrunk to its last checked prefix`). The batch is also never
  wider than the allowance and the share, so on an armed base with
  `merges-per-verdict: 1` no batch runs at all.
- **Red:** the shortest red **prefix** is found by bisection (prefix *k* is
  members 1..*k* stacked on the tip). The member that turns a green prefix red
  gets `update:behind(merged-result-red)` and the usual comment, which names the
  members stacked ahead of it. The members before it merge. The members after
  it go back to the queue. Every set that merges is one whose exact stacked tree
  was checked green.
- **A member that does not apply on the stack** (or whose head moved since the
  walk) is skipped from the batch for this pass and checked on its own. It does
  not fail.
- **Out of time** narrows like red. A smaller prefix may fit, and a single
  member that still times out gets `update:behind(merged-result-timeout)`, the
  same as it would alone. An unreadable answer implicates nobody: nothing is
  cleared, and each candidate is checked on its own.

**Time.** Every check of a batch obeys the single check's fit rule (timeout +
two-minute fetch + 15s grace within 720s of the run). A bisection that does not
fit is **deferred**: the green prefix found so far merges, nothing else merges,
and the state (`v1 <tip> <lo> <hi> <verdict> <members>`) is kept in the Actions
cache (`.merge-lane-state`, restored and saved around the lane step only when a
check is declared). The cache key is `merge-lane-mrc:<base>:<run>-<attempt>`,
restored by the prefix `merge-lane-mrc:<base>:`. A branch name cannot contain
`:`, so one base's prefix never matches another base's state. The next run
resumes it only for the same tip and the same heads in the same order.
Otherwise it starts a fresh batch.

**A resume is a fresh check.** Anyone who can write the repository's Actions
cache can shape the state, so it is a hint, never a proof. Its green prefix is
dropped: nothing merges on a green answer an earlier run got. Its red prefix
only picks the next prefix to check, and that prefix is checked again in this
run before any member is named the culprit or updated. With a ~400s check that
is one check per run, so a red batch of 4 finds its culprit in about three
runs, while a green one merges four.

**What no budget can predict.** GitHub can still refuse a merge inside a
promised stretch (a conflict that appeared, a ruleset, a 5xx), and the fresh
pre-merge read can still hold a member (a label removed, a draft flipped, the
head already on the base). Then the base stays on an intermediate tree that no
merged-result check passed. The lane bounds it, it does not prevent it: the
held member's merge did not land, so the batch's expected tip never advances
and **nothing further merges on that batch's verdict**. The rest of the stretch
is checked one by one, and every later merged-result check, single or batched,
builds on the live tip, so the next merge onto it is a checked tree that
contains it. The intermediate tip itself is answered only by base health, as
any merge is.

**The facts.** A prefix of one gets exactly a single check's facts. A larger
prefix gets `MERGED_RESULT_BASE` = the merge base of the tip and every head in
it, `MERGED_RESULT_HEAD` = the prefix's stacked merge commit,
`MERGED_RESULT_PR` = the numbers comma-joined (one token, so a
`merged-result-summary: pr=…` field stays one field), and
`MERGED_RESULT_PRS` / `MERGED_RESULT_HEADS` = every member's number and head,
space-separated in merge order.

**The caller contract, before you raise `merged-result-batch-max` above 1.**
In a batch your check gets `MERGED_RESULT_HEADS` (all member heads, in merge
order), `MERGED_RESULT_PRS` (their numbers), `MERGED_RESULT_HEAD` (the stacked
merge commit), `MERGED_RESULT_TIP`, and `MERGED_RESULT_BASE` (the merge base of
the tip and every head). A check that compares "head side against tip side"
(what the head changed against what the tip changed since the fork) must treat
**each member as its own side**, from `MERGED_RESULT_HEADS`. With `HEAD` set to
the stacked commit, the head side contains every member, so a break between two
members that the tip never touched is never compared. A check that diffs
`MERGED_RESULT_BASE` against the tree (such as `merged-result-scoped.sh`) needs
no change. Until your check meets this, leave `merged-result-batch-max` at its
default, 1.

Each check logs one line in the single check's shape:

```
lane: merged-result batch [#a #b #c] on <tip> (fork <sha>): rc=<n> in <s>s → <verdict> (mode=<mode>)
```

followed by one outcome line: `all N cleared`, `#x breaks it (prefix k-1 green, prefix k …)`,
or `bisection deferred`. In `report` mode the batch is checked once, logged, and
everything merges as before.

**Rules it keeps.** `merged-result-batch-max: 1` is the per-candidate check,
unchanged. A batch runs only off a strict base, when the pass may act more than
once (`max-actions`) and base health lets it merge more than once in a row, and
never on a silent tip. It is never wider than that room. Only the last
cleared member's merge produces the exact tree that was checked, so only it can
vouch (`merged-result-vouch-max`). The others log `no:batch-member-not-last`.

**What it costs.** A batch check builds and checks a larger tree, so it may run
longer than one member's check. Size N so that one check still fits the
timeout. A red batch costs log2(N) more checks than a red single check, and
gains N−1 merges per green check.

### A green check vouches for the tip it creates

**The ceiling it lifts.** On an armed base the lane merges one pull request and
then waits for the base-health check (`main-health`, say) to answer on the new
tip before the next merge. Measured on IntegrateIT in December 2026, that answer
took 4 to 9 minutes, which capped the lane at about 7 merges an hour while 4 to
7 green pull requests waited.

**What it does.** With `merged-result-vouch-max: N` (N > 0), a merge **vouches**
for the tip it creates when **all** of these hold:

- the merged-result check is in `enforce` mode, and it **ran** on this candidate
  and exited 0 (a candidate that was skipped as covered or not behind does not
  vouch);
- the tip the check ran on was itself vouched for: it answered **green** on its
  base-health checks in this run, or it was made by the previous vouched merge
  of this run. A tip that only rode the grace clock or the staleness window
  does not count;
- after the merge call, the new tip's **tree** equals the tree the check ran on.
  If something else landed in between, or GitHub's squash produced a different
  tree, there is no vouch;
- the chain is shorter than N: after N vouched merges in a row the lane waits
  for a real base-health answer again, and a green one restarts the chain.

A vouched tip counts as green for the base-health gate **for this run only**.
Nothing is written anywhere, and the next run reads everything again. A vouched tip
whose base-health checks answer **red** halts the lane exactly as before, because
the red answer is read first. Base health keeps running behind every merge as
the backstop. `0`, the default, is off and changes nothing. With no check
declared, or in `report` mode, the lane logs a warning and vouches nothing.

One line per merge, in a fixed shape, so the effect can be counted from the
lane's logs:

```
lane: vouched <newtip> by merged-result #N (chain k/max)
lane: no vouch by merged-result #N for <newtip> — <reason> (chain k/max)
```

The reasons are `report-mode`, `not-checked`, `check-not-green`,
`ran-on-an-unvouched-tip`, `chain-full`, `tip-unread`, `tip-unmoved` and
`tree-mismatch`.

**What it trades.** The wait for base health used to catch a pair of pull
requests that compile together but fail a test together *before* a third
merged on top. With the vouch, the third can merge first, and the red answer
then halts the lane one or more merges later. The blame still lands on one pull
request, because each one was checked on its own exact tree. Keep N small (2 to
4) and the check as strong as its time budget allows.

**Giving the check the build cache (`merged-result-env-passthrough`).** The
container gets only the `MERGED_RESULT_*` facts, `CI` and `HOME`. A pool slot
hands every job a read-only Turborepo cache as `TURBO_API`, `TURBO_TOKEN` and
`TURBO_TEAM` (see the remote build cache in [`README.md`](../README.md)), and
pull-request CI already uses it on the same host. List those names and the
container gets them too:

```yaml
      merged-result-env-passthrough: TURBO_API TURBO_TOKEN TURBO_TEAM
```

The values come only from the lane job's own environment, so they exist only
when the lane runs on a pool slot (`runs-on` a pool label). On a GitHub-hosted
runner the names are unset and nothing is forwarded. They go to `docker run` as
`-e NAME`, so no value ever appears in a process listing. The lane refuses, and
logs, any `GITHUB_`, `ACTIONS_`, `RUNNER_`, `GH_`, `LANE_`, `INPUT_` or
`MERGED_RESULT_` name, `CI`, `HOME`, `PATH`, and any name whose **value** equals
a token the lane holds. The merge App's token and `github.token` can never
reach the check. One thing is **not verified yet**: whether a rootless container
on a slot can reach `TURBO_API`. That address is the slot's gateway, and the
container's network is the runner's default. If the cache cannot be reached,
turbo builds without it, which is slower but still correct.

### One green answer carries up to N merges

**The ceiling it lifts.** On an armed base every merge waits for the tip it
lands on to answer green. Measured on IntegrateIT on 2026-12-15, `main-health`
took about 2.3 minutes of job time and 2 to 7 minutes wall clock, so the lane
merged at most about 15 pull requests an hour while about 12 an hour turned
green, and the median green pull request waited 5.5 minutes for its merge. The
staleness window does not help there, because it closes for the rest of a run
the moment the lane merges. The merged-result vouch does not help either,
because the check it needs is too slow on that repository.

**What it does.** With `merges-per-verdict: N` (N above 1, at most 10), a tip
that has not answered is still merged onto while the newest green answer below
it is fewer than N commits back. The lane walks the base's first-parent history
down from the tip and stops at the first commit that answered:

- **green**, h commits below the tip: h merges already sit on that answer, the
  tip included. One more is allowed while h < N. With N = 3: the green tip G
  takes merge 1, the unanswered tip G+1 takes merge 2, G+2 takes merge 3, and
  G+3 waits for a real answer.
- **red**: the lane halts, exactly as a red tip does. A red answer is never
  walked past.
- nothing within N-1 commits: the allowance is used up. The lane waits for a
  real answer, and the staleness window is not consulted, so a new run cannot
  use an older green answer to stack more than N merges on it.

The count comes from the base's history on every read, never from memory in
the run. Two lane runs therefore share one allowance; they cannot each merge N.
A commit pushed to the base by anything other than the lane counts as a merge
too. If the history cannot be read, the gate decides as it did before this
input existed. Each read costs one history call and up to two check reads for
each commit walked, at most N-1 commits.

`1`, the default, is today's gate, and nothing is read.

Every merge made under the allowance prints one line in a fixed shape:

```
lane: merge:verdict-share k/N on <green sha> — #<pull request>
```

**What it trades.** Pull requests that are each green alone can be red
together. One merge per answer means a red answer names exactly one suspect.
With N, up to N pull requests can land before the answer that says they broke
the base together, so a red answer has up to N suspects. The lane still halts
on that answer, and base health still runs on every tip. Keep N small: IntegrateIT
runs 3.

### The full tier at merge time

Opt-in, with two inputs: `full-check` (the check-run name, e.g. `ci-full`) and
`full-workflow` (the workflow file in the caller that posts it, e.g.
`pr-full.yml`). Both unset is the default and changes nothing. Design and
measurements: [`ci-full-suite-at-merge.md`](ci-full-suite-at-merge.md) (#1838).

**Why.** A repository that runs its whole suite on every push pays for it on
red pushes and on pushes that are replaced minutes later. On IntegrateIT
(2026-12) that was ~90 runner-minutes a push and a p50 of 21 minutes before an
author heard anything. With `full-check` set, a pull request's pushes run the
quick tier only, and the lane runs the full tier **once**, when the quick tier
is already green on the head.

**What the lane does.** `full-check` is one more required check on the head sha
(invariants A and B hold: only green on that exact sha passes, and missing is
not passing). It is judged by its own gate rather than counted with the others,
so a head the lane has not dispatched for yet is not `skip:missing-required`:

| verdict | when | what the lane does |
|---|---|---|
| `dispatch:full` | every other required check is green on the head (the verdict would be `merge`), the pull request is not a draft, and no `full-check` run exists on the head sha | `POST repos/{repo}/actions/workflows/{full-workflow}/dispatches` with `ref` = the head branch and `inputs` = `{"pr": "<number>", "head-sha": "<sha>"}` (both strings), using the run's own token |
| `wait:full` | the `full-check` run on the head is queued or in progress, or a run of `full-workflow` on the head sha is, or this lane run already dispatched for that sha | nothing; its completion wakes the lane |
| `skip:full-red` | `full-check` failed, was cancelled or timed out on the head | one comment per head sha naming the failed run's URL; the author's next push starts over |
| `skip:full-fork` | the head branch is in a fork | nothing — a fork's code never runs with this repository's secrets |
| `skip:full-no-check` | a run of `full-workflow` completed on the head sha and posted no `full-check` | nothing — usually a renamed job; it is not dispatched again |
| `update:behind(full-workflow-missing)` | the dispatch was refused with a 422 or 404: `workflow_dispatch` reads the workflow file **at the dispatched ref**, so a branch cut before the caller added `full-workflow` (422 "does not have 'workflow_dispatch' trigger", or 404 when the file is absent) cannot run it — measured on IntegrateIT 2026-12-14, after `pr-full.yml` landed on main | the ordinary update: the branch is updated from the base, its quick CI re-runs on a head that has the workflow, and the next pass dispatches there. Not counted as a dispatched run, and the pass goes on. A fork stays `skip:full-fork` |
| `update:behind(full-min-base)` | `full-min-base` is set and the head does not contain that commit (`compare/{full-min-base}...{head}` is `behind` or `diverged`) | the same ordinary update, before the dispatch or the batch; see "A fix to the full tier reaches no older branch" below |
| `wait:full-unread` | a read the gate needed failed, or the dispatch was refused for another reason (a 403 from a caller without `actions: write`, a 5xx) | asked again on the next pass; the refusal is a warning naming the cause |

A green `full-check` with everything else green is the ordinary `merge:ready`.

- **A dispatch is not an action.** It happens in the walk, `dispatch:full` is
  never ranked, and it spends none of `max-actions`: a pass that dispatches
  three full runs still merges what is ready.
- **Once per head sha.** The lane remembers each sha it dispatched for, for the
  rest of its run; across runs it reads the newest run of `full-workflow` on
  the head sha first, and a queued or running one is a wait.
- **A head that must update first is not dispatched** (`update:behind` on a
  strict base): the update moves the sha and the full run would be thrown away.
- **The in-flight budget counts the full run as activity.** The clock is the
  newest movement of any check on the head, so a full run whose shards are
  still starting and finishing is never dropped. With every other required
  check green, `lane_verdict`'s budget cannot fire at all; only a full run that
  nothing has moved on for `inflight-budget-seconds` is released, as
  `drop:budget-exceeded … full=pending`, like any stuck required check.
- **A halted lane dispatches nothing.** The base-health halt stops the walk, so
  full runs start when the base answers again.

**A fix to the full tier reaches no older branch (`full-min-base`).**
`workflow_dispatch` runs `full-workflow` **as defined at the dispatched ref** —
the pull request's head branch, not the base. So when the caller fixes its full
tier on the base, every open pull request cut before the fix still runs the old
definition, and fails the same way, until its branch takes the base in.
Measured on IntegrateIT, 2026-12-14: in the full tier's first armed hour every
older branch failed `full-check` on a clone bug already fixed on main
(IntegrateIT #41959). The input `full-min-base` closes that: a commit sha on the
base branch that every head must contain before the lane dispatches its full
run or puts it in a batch. A head that does not (`compare/{full-min-base}...{head}`
is `behind` or `diverged`) is `update:behind(full-min-base)` — the ordinary
update, so its quick tier re-runs on a head that has the fix and the next pass
dispatches there. It costs one compare per candidate per pass, only while the
input is set, plus one per run proving the commit is on the base branch. A sha
that is not (unknown, or on another branch) is logged once as an `::error::` and
ignored for the run: a typo never holds the queue. **When you fix your full
tier, bump `full-min-base` in the `merge-lane.yml` caller to the base commit
that carries the fix** — in a follow-up pull request once the fix has merged,
since only then does its (squash) commit exist on the base; until it is on the
base the lane ignores the value. Leave it pointing at the newest fix;
an older value is harmless, merely weaker. Empty, the default, changes nothing.

**What the caller provides.**

1. A workflow (`full-workflow`) that runs the full tier and posts a check-run
   named exactly `full-check`, with a `workflow_dispatch` trigger declaring
   string inputs `pr` and `head-sha`. GitHub refuses (422) a dispatch with an
   input the workflow does not declare.
2. `actions: write` on the job that calls `merge-lane.yml` (already required for
   the base-health dispatch and the recovery).
3. **Its `name:` in the `workflow_run.workflows` list of the `merge-lane.yml`
   caller**, so the completion of the full run wakes the lane. A
   `workflow_dispatch` started by the run's own token does start a run, and that
   run's completion is heard by `workflow_run` like any other — the recovery job
   relies on the same rule. Leave it out and the lane still merges, on the next
   CI completion or the daily backstop, but not when the full run finishes:

   ```yaml
   on:
     workflow_run:
       workflows: [CI, main-health, CI full]   # CI full = the full workflow's name:
       types: [completed]
   jobs:
     lane:
       # the release that ships full-check (pin by sha, as above)
       uses: Dima-Spectorr/ci-runner-infra/.github/workflows/merge-lane.yml@d8d1e6d8be794657066a8d32a0327b62172ea299 # v5.77.0
       with:
         required-checks: |
           ci
         full-check: ci-full
         full-workflow: pr-full.yml
   ```
4. `full-check` added to the branch ruleset **last** — after the lane has
   dispatched and merged on it — and removed from the ruleset **first** on a
   rollback. Listing it in `required-checks` as well is harmless: the lane takes
   it out of that list and judges it with the gate.

### Batching the full tier

Opt-in, on top of the full tier: `full-batch-max` (a number, at most 16; `0`,
the default, is the per-PR full run above, byte for byte). Phase 2 of
[`ci-full-suite-at-merge.md`](ci-full-suite-at-merge.md) (#1840).

**Why.** One full run per merged pull request is still ~130 × 90 runner-minutes
a day on IntegrateIT, and it tests each head alone — so two pull requests that
pass alone and break together still turn `main` red. A batch runs the full tier
**once** for several ready pull requests, on their **combined** result.

**What the lane does, each pass** (`lane_full_batch_step`, after the walk; the
decisions are pure functions in `merge-lane-decision.sh`):

1. **Candidates** are the heads the per-PR gate would `dispatch:full` (quick
   checks green, no `full-check` on the head, in-repository, not a draft, the
   label gate satisfied). Instead of dispatching, the gate answers
   `wait:full(batch-next)` and the head joins the next batch.
2. **Building.** Up to `full-batch-max` of them, oldest (lowest number) first,
   form `lane/batch-<run_id>-<attempt>-<seq>`: the base tip this pass read, with
   each head merged in order by `POST repos/{repo}/merges` — a `--no-ff` merge
   commit made by GitHub, so there is no checkout, no hook and no token in a git
   process. A head that conflicts with the batch so far is left out and runs the
   per-PR full run alone. A single ready head is not a batch: it runs alone too.
   Every merge commit carries one line, the **manifest**:
   `merge-lane-batch: base=<sha> attempt=<n> root=<id> members=<pr>:<head>,...`.
3. **Dispatch.** `full-workflow` on the batch branch with string inputs
   `pr` = `batch`, `head-sha` = the batch tip, `members` = `<pr>:<head>,...` (merge
   order) and `base-sha` = the tip it was built on; the run's own token, as for
   the per-PR dispatch. Members wait as `wait:full(batch) <branch>`.
4. **Rediscovery — the lane stays stateless.** Every pass lists the live
   `lane/batch-*` branches (`git/matching-refs`) and the runs of `full-workflow`
   (`event=workflow_dispatch`). The run object carries no inputs (verified on
   IntegrateIT's `pr-full` run: no `inputs` field, `display_title` is the
   workflow name), so the manifest is read from the branch tip's commit message,
   which the lane wrote. A branch's run is the newest run whose `head_branch` is
   the branch **and** whose `head_sha` is its tip. A branch with no manifest is
   deleted; one with no run after 10 minutes (`FULL_BATCH_DISPATCH_GRACE`) is
   deleted.
5. **Green.** Each member is read fresh. The batch is vouched for only when the
   base has moved by **nothing but its own members' merges, in order** — each
   landed member's merge commit has the previous one (first: `base-sha`) as its
   parent, and the tip is the last of them (`lane_batch_chain`) — and every
   member not yet merged is open on the head the batch merged. Then, per member
   in order: a `full-check` check-run, `conclusion: success`, on the **member's**
   head sha, summary `vouched by batch <tip>, run <url>`; then the ordinary merge
   (`lane_take_action`: the fresh read, the landed check, `sha=` pinned); then
   the merge commit and the tip are read again, and anything but this merge on
   the base stops the batch. Merges count against `max-actions`; a batch cut
   short there is finished by the next run, because its own merges are the only
   thing that moved the base. A pass that merged a batch acts on nothing else.
   Base or head moved → nothing vouched, the branch is deleted, the members are
   candidates again on the next pass.
6. **Red** (`failure`). More than one member → split: the first half and the
   second half (members whose head moved dropped) are rebuilt on the current
   tip at `attempt + 1` and dispatched. One member → a `full-check` check-run
   with `conclusion: failure` on that head, linking the batch run, and the
   one-comment-per-head `skip:full-red`; the gate then reads it as red until the
   author pushes. Cancelled or timed out → rebuilt.
7. **The split cap.** `LANE_FULL_BATCH_SPLIT_DEPTH = 3`: a red batch at attempt 3
   is not split again; each member runs the per-PR full run on its own head. A
   one-culprit batch reaches single members in ceil(log2 N) splits, so the cap
   only bites when **both** halves keep failing — a red base, a flaky shard, two
   bad pull requests — where bisection cannot answer and would spend 2N-1 runs.
   One original batch of N costs at most 1 + 2 + 4 + N full runs.
8. **Housekeeping.** Finished, superseded and orphaned batch branches are
   deleted, at most 10 a pass (`FULL_BATCH_DELETE_MAX`); the rest the next pass.

**Tokens.** The batch branch and its merges: the merge App (it already updates
branches; `Contents: write`). The dispatch: the run's own token (`actions:
write`). The `full-check` vouch: **the merge App, which needs `Checks: Read &
write`** — measured 2026-12-14 with a token minted for `the-merge-app` on
ci-runner-infra: the installation already holds `checks: write`, and a
check-run POST succeeded (`app.slug` = `the-merge-app`). A refusal on any other
installation is a warning and nothing merges. Not the run's own token: that needs `checks: write` on the lane job, and
a reusable workflow that asks for a permission its caller did not grant fails at
startup — IntegrateIT's caller grants `contents: read` and `actions: write`
only, so the request would break every consumer until each one edits its caller.
The ruleset must therefore not pin `full-check` to one integration: per-PR runs
post it as GitHub Actions, batches as the merge App (IntegrateIT's ruleset pins
none today, read 2026-12-14).

**The threat is a forged green `full-check`**, which merges untested code. Only
one code path posts a green one: a **completed, successful** run of
`full-workflow` (`event=workflow_dispatch`), whose `head_branch` is a
`lane/batch-*` branch and whose `head_sha` is that branch's tip, which carries
the lane's manifest — and a member is vouched only if that tip **contains** its
head (`compare/<head>...<tip>` `behind_by == 0`), so a manifest naming a head the
tested tree does not hold vouches for nothing.

**Provenance — a batch is the lane's before anything is believed about it**
(`lane_batch_provenance`, security review of #1844). Each pass, before it
vouches for a green batch **or charges a red one** (a forged one-member red
must not post a failing `full-check` on someone's head):

- the branch name is exactly `lane/batch-<n>-<n>-<n>`; any other name under the
  prefix is never read and never deleted;
- the tip commit is **authored by the merge App** — measured: a merges-API
  commit made with the App's token is authored by `the-merge-app[bot]`
  (committer `web-flow`, signature verified). The login is
  `<app-slug>[bot]`, from `create-github-app-token`'s `app-slug` output; with
  no slug, batching is off;
- the run's `triggering_actor` is **`github-actions[bot]`**, the identity a
  dispatch made with a lane job's own token shows (measured: IntegrateIT run
  48585050150, dispatched by the lane's recover job). A human re-run of a batch
  is a different actor, so that batch is deleted and rebuilt rather than
  believed;
- the blob of `.github/workflows/<full-workflow>` at the tip equals the one at
  `base-sha`. A candidate whose merge changes that file is taken back out of
  the batch (the branch is reset to the tip before it) and runs the per-PR full
  run alone: a batch must not run, and vouch with, a full tier its own member
  wrote.

A batch that fails any of these is deleted with a warning. The remaining gap:
anyone with push access can create a `lane/batch-*` branch, though not one
authored by the App. A ruleset restricting the prefix to the merge App is
tracked as #1845.

**A member that is vouched and then refused keeps its green `full-check`.** If
the merge call after the vouch is refused (a label removed, a draft flipped, a
transient error), the check-run stays on that head, and a later pass may merge
it on that check alone. That is Phase 1's rule: a head with a green
`full-check` merges. Here the check was earned on the combined result with
the base the batch was built on.

**The consumer contract — what `full-workflow` must do in batch mode.**

1. Declare four `workflow_dispatch` string inputs: `pr`, `head-sha`, `members`
   and `base-sha` (the last two `required: false`, default `''`, so per-PR
   dispatches keep working). A workflow without them answers 422 and the
   lane runs the members alone with a warning.
2. When `inputs.pr == 'batch'`:
   - refuse unless `github.ref` is `refs/heads/lane/batch-*`;
   - refuse unless `github.sha` equals `inputs.head-sha` (the dispatched ref's
     tip is the tree the lane will vouch for);
   - **skip** the pull-request-head verification (there is no single pull
     request; `members` names them) — optionally check each `<pr>:<sha>` in
     `members` is an ancestor of `github.sha`;
   - run the full tier on `github.sha`, with the affected set computed against
     `inputs.base-sha` (the base the batch was built on), not against a pull
     request's base.
3. Report the check-run named `full-check` (e.g. `ci-full`) as usual — it lands
   on the batch tip, which is fine: the lane reads the run's conclusion, then
   posts `full-check` on each member's head itself.
4. Keep `pr-full`'s run-level `concurrency` per run (never cancel a batch run
   from outside). Push-triggered workflows should ignore `lane/batch-*`
   (`branches-ignore`): the merge App's merges onto the branch are pushes.
5. **Never interpolate `${{ inputs.members }}` or `${{ inputs.base-sha }}`
   (or `pr`/`head-sha`) into a `run:` script.** Pass them through `env:` and
   validate them in the script (`members` matches
   `^[0-9]+:[0-9a-f]{40}(,[0-9]+:[0-9a-f]{40})*$`, `base-sha` is 40 hex). Anyone
   who can dispatch the workflow chooses these strings.
6. **OIDC.** A batch run's OIDC subject is `repo:<owner>/<repo>:ref:refs/heads/lane/batch-…`,
   not a pull request branch. Check every cloud federation condition the full
   tier relies on (workload identity provider attribute conditions, role trust
   policies): one that admits only `refs/pull/*` or named branches refuses the
   batch run, and one that admits `refs/heads/*` admits it — decide which you
   intend.

**Caller wiring.** `full-batch-max: 4` (the spec's 4–6) beside `full-check` and
`full-workflow`. The merge App needs `Checks: Read & write` on the installation;
`the-merge-app`'s installation already has it (measured 2026-12-14). Set it back
to `0` to roll back.

### Older pool images do not ship `gh`

GitHub-hosted images carry the CLI. The fleet's self-hosted images did not until
#441, and a host on an image built before that still does not. That
matters more than a missing tool usually does, because the lane reads **every**
fact through `gh api ... || true` — so a missing binary reads as *no facts
available*, the lane concludes there is nothing to merge, and the job goes
**green**. Seven repositories reported a healthy lane for a morning while
merging nothing.

Two things fix it, and both are in the workflow already:

- [`scripts/ci/ensure-gh.sh`](../scripts/ci/ensure-gh.sh) runs before the token
  step and installs the CLI when it is absent — by **digest**, not by tag, into
  `$RUNNER_TEMP/bin` rather than `/usr/local/bin`, because the pool runs several
  slots per host as an unprivileged user. On a host that already has `gh` it
  exits immediately.
- Failing to read the tip of the base is now **fatal**. Every other early return
  in the driver means *looked, found nothing*; that one means *could not look at
  all*, and the two must never render identically.

The host image now bakes `gh` into `/usr/local/bin` by running that same script
at build time (#441). On a current host the step is therefore a no-op. Keep it
anyway: pools pin an image, a host on an older pin still needs the download, and
a lane that cannot read is the one failure mode this design cannot tolerate
quietly.

## Landing it: three steps, not one

A `workflow_run` workflow **cannot run on the pull request that adds it** —
GitHub dispatches it from the default branch only, so the first live execution
is the first CI completion after it merges. That is a property of the trigger,
not a gap in the testing, and it dictates the order.

There are **two** repository variables, and they are separate on purpose.
`MERGE_LANE_ENABLED` says the App exists; `MERGE_LANE_ARMED` says it may act.
A dry run still mints the App token and reads the API, so a caller left on
before the secrets are in place fails on every CI completion — a red that means
"setup unfinished" and is indistinguishable from a red that means "the lane is
broken". Conflating the two into one switch would mean the only way to see a
verdict is to grant merge authority first.

1. **Merge the lane, switched off, alongside Mergify.** The caller is gated on
   `MERGE_LANE_ENABLED`, so nothing runs and nothing goes red.
2. **Provision the App and its secrets**, then set `MERGE_LANE_ENABLED=true`.
   `dry-run` is still on: every verdict is computed and logged, nothing is
   acted on.
3. **Read real verdicts, then arm it.** Set `MERGE_LANE_ARMED=true`. Confirm a
   real merge and a real `update:behind`. Neither step needs a code change, so
   no pull request has to go through the very queue being replaced.
4. **Only then remove Mergify.** Not before: until the lane has merged
   something, removing Mergify leaves the repository with no automation at all.
5. **Wire the branch reaper and arm it too.** Mergify's `delete_head_branch`
   goes away with `.mergify.yml`, so a repository cut over and left there stops
   cleaning up merged branches entirely — the one capability regression this
   migration can cause. The reaper needs no new App permission and no new
   secret; it reuses `MERGE_LANE_ENABLED` plus its own `BRANCH_REAPER_ARMED`.
   Procedure in [the branch reaper](branch-reaper.md#enabling-it-on-a-repository).
   **A cutover is not finished until the reaper is armed**, not merely landed:
   a repository sitting in dry run accumulates branches exactly like one with
   no reaper at all, and looks configured while doing it.

### Removing Mergify from a repository

Once the lane has merged in anger:

- delete `.mergify.yml`
- delete `.github/workflows/mergify-nudge.yml` (the caller) and any repository-
  specific relatives — `queue-stall-check.yml`, `mergify-stale-context.yml`
- remove the Mergify GitHub App installation
- drop any Mergify-specific CI gates that no longer describe anything

Track the fleet rollout in GitHub Issues, one per repository, not in a file
here.

## What the lane does not carry over

Stated plainly, because a migration that quietly drops a capability is how you
find out about it later.

- **Batching and bisection.** Not implemented. `batch_size` was 1 in every
  repository in the fleet, so nothing in production depended on it.
- **`@mergifyio` commands.** Obsolete rather than missing: `refresh` and
  `requeue` existed to resynchronise a third party that had fallen behind, and
  there is no longer a third party. The manual equivalent is
  `workflow_dispatch`.
- **A hosted UI.** Replaced rather than dropped: the job summary on every lane
  run, plus an optional pinned issue kept current. See
  [Seeing the queue](#seeing-the-queue). What is genuinely gone is the
  cross-repository view — each repository's lane shows its own queue only.
- **Deleting the head branch after a merge.** Mergify's `delete_head_branch`
  ran at merge time; the lane leaves the branch. That is deliberate — a branch
  deleted seconds after a squash merge is a branch nobody can cherry-pick from
  — and it is picked up instead by [the branch reaper](branch-reaper.md), which
  sweeps daily and only touches branches merged at least fourteen days ago.

And one thing it adds that neither Mergify's serial queue nor GitHub's native
queue can express: **priority**. A label like `merge-lane/priority-10` orders
the lane ahead of the default 50, so a docs-only fix does not queue behind an
infrastructure change.

### Superseded check_suite vs a required context

A merge can come back refused with a 405, `Required status check "X" is
expected.`, on a candidate the lane's own read just called green. Measured on
a consumer repository's run 35428114193 (its PR #1354, sha `5d824839`): the head sha had
picked up four separate check_suites for `CI summary (rollup)` over about an
hour (two `workflow_dispatch` re-dispatches plus a `pull_request`-triggered
rerun, no new commit). `check_counts()` flattens check-runs across every
check_suite for a sha and keeps, per name, whichever occurrence has the latest
`completed_at`/`started_at` — at merge time that was a completed, successful
run from a now-superseded suite. GitHub's ruleset evaluates a required context
against the *current* check_suite for the ref, and that suite had not yet
posted its own copy of the check, so it read as absent.

The lane treats this refusal as being about ONE candidate's own head — see
`lane_report_refusal()` — and skips it for the pass rather than ending the
batch, which is the head-of-line-blocking fix. That PR (#957) deliberately did
**not** change how `check_counts()` computes greenness, because correlating a
check-run read to check_suite lineage is a greenness-semantics decision that
applies fleet-wide the moment `v5` moves.

**That correlation now exists**, landed as the follow-up tracked in
[ci-runner-infra#955](https://github.com/Dima-Spectorr/ci-runner-infra/issues/955).
`check_counts()` reads `commits/{sha}/check-suites` alongside check-runs and
resolves, **per (app, check name)**, which suite is authoritative for that name:
the newest-by-`created_at` suite of that app that actually posted a run of it. A
`success` for a required name is trusted only when it came from that suite;
otherwise it is re-derived from what that suite itself posted for the same name.
A `success` that IS from the authoritative suite is still held as `pending` while
the same app has a suite created LATER that has not `completed` — one that may
yet post its own occurrence. "Later" is ordered on `[created_at, suite id]`, not
on the timestamp alone: same-second sibling suites are the NORM here (two on
ci-runner-infra `04e788fa`, five within one second on a consumer repository's
`1da9a01`), and a suite id increases monotonically, so it is what actually
resolves both a same-second tie and a suite the read returned without a
timestamp. Nothing that was already non-green is touched: the
correlation can only turn a `success` into `pending` or into whatever the
authoritative suite said, never the reverse, which is why it could ship
unconditionally rather than behind a flag.

**The authority key is (app, name) and not app, and that distinction is the
whole difficulty.** One app contributes SEVERAL CONCURRENT suites to one sha —
one per workflow file, on the first push, not only on a rerun. A rule of "the
newest suite per app" therefore lets one workflow's suite answer for another
workflow's checks, which means DELETING them: they resolve to `absent`, the lane
skips on `missing-required` for as long as the sha lives, and nothing anywhere is
red. That was the first attempt at this fix, and it was caught on its own pull
request's head commit (three `github-actions` suites five seconds apart, all
three required checks in the oldest of them). It is a worse failure than the 405
it replaces, because a 405 is at least loud.

Three measured shapes drove the design:

- **PR #1354** (a consumer repository), sha `5d824839`: the newest suite for the app
  had been created but had not yet posted `CI summary (rollup)` at all — an
  older, superseded suite's completed success was what the flattened read
  returned. Reads as `pending` now: the lane waits rather than attempting the
  405. This is the shape `newer_incomplete` exists for; per-name authority alone
  would hand the verdict straight back to the stale success.
- **PR #1582** (the same consumer repository), sha `50a857fd`: the newest suite for the app
  (a `workflow_dispatch` re-dispatch) HAD posted the check, as a `failure`, over
  an older `pull_request` suite's stale `success`. Reads as `failed` now — the
  lane never attempts a merge on it.
- **ci-runner-infra PR #961**, sha `afc45a0`: three sibling suites of
  `github-actions` created five seconds apart on one push, all three required
  contexts inside the OLDEST, an unrelated single run in each of the other two.
  Reads all three green now. Under per-app authority it read `3 missing`.

The hold on a later, unfinished same-app suite is the one part of this with a
residual risk, and it is bounded rather than merely named: a same-app suite that
sticks non-`completed` forever would otherwise hold that app's required names
`pending` for as long as the sha lives, with the ruleset itself satisfied the
whole time. None has been observed here — the permanently-`queued` suites on
this fleet all belong to other apps, which are never consulted — and the failure
mode is a loud, retrying wait rather than the silent `missing-required` skip a
per-app rule produces. Since
[ci-runner-infra#963](https://github.com/Dima-Spectorr/ci-runner-infra/issues/963)
the hold expires anyway, one hour after the newest suite still holding was
created — `newer-incomplete-max-staleness-seconds`, documented with the other
base-health knobs above, and loud when it fires.

**Since [ci-runner-infra#967](https://github.com/Dima-Spectorr/ci-runner-infra/issues/967)
the hold is scoped to the same WORKFLOW, not merely the same app.** GitHub
creates one `github-actions` suite per workflow file on every push, all in the
same second, and a suite of workflow A can never post a check-run that workflow
B emits. Measured on a consumer repository's tip `db03f376` (2026-09-27): `main-health`
completed `success` in its own suite, and the base-health gate still read the
tip `unanswered` because the same push's `pr-check` suite (one id later) was
running and four Dependabot update suites sat `queued`. When some name is held,
the lane reads `actions/runs?head_sha=` to map each suite to its workflow and
drops holders of a different workflow. A holder the read cannot place — another
app's suite, or one the read did not return — still holds, and if the read
fails (the merge App lacks **Actions: read**) the pre-#967 hold stands and the
lane warns once naming the permission. The #955 re-dispatch shape is the same
workflow, so it is still held.

**Since [ci-runner-infra#1542](https://github.com/Dima-Spectorr/ci-runner-infra/issues/1542)
the hold also covers a `skipped` answer, and the ruleset's own `pull_request`
suite holds whatever answered first.** The branch ruleset reads the
`pull_request`-event run of the workflow, never a `workflow_dispatch` one, and
until that run posts the name GitHub refuses the merge with 405 "required status
check `ci` is expected". Measured on a consumer repository (28 refusals over 5
pull requests, every one merging minutes after its own `pull_request` run
posted `ci`), two shapes slipped past the pre-#1542 hold:

- **Shape A** — the `ci` the draft-time run SKIPPED was the authority, and the
  hold downgraded only `success`; the lane logged "required and SKIPPED,
  counted as passing" and attempted the merge while the ready-time run was
  still in progress.
- **Shape B** — the queued `pull_request` suite was created BEFORE the dispatch
  suite that went green, so no suite was "newer" than the authority.

The lineage read now records each run's `event` as well as its workflow, and is
made whenever an unfinished suite of the authority's app exists, not only a
newer one. A `skipped` or `success` answer is held `pending` while an
unfinished suite of the same workflow has not posted the name and is newer than
the authority — or, whatever its age, is the `pull_request`-event suite while
the authority came from another event. The why line carries the named cause
`(cause: ruleset-suite-unposted)`. The hold is bounded by the same
`newer-incomplete-max-staleness-seconds` as above.

**The base-health read now says what it retrieved.** On any base-health verdict
other than `healthy` (and on `inert` only when the grace clock is armed) the
lane log carries, per required name, the raw rows the read returned — origin,
state, time, app, suite — the state it resolved to, and why a green was held.
"Matched nothing", "matched a different row" and "matched and held" are
distinguishable from the log alone.

A required name answered by a LEGACY COMMIT STATUS
is likewise not suite-scoped — statuses have no check_suite to correlate against
— so it is trusted exactly as it was before this change; that is pre-existing
and intentional, not an oversight.

A suite from an app that never posts a required name (this sha's
`google-cloud-build`, `google-cloud-developer-connect`, `claude`,
`<consumer-project>`, `the-merge-app` — all `queued` and never completing) is read
and then never looked up, so a permanently-unfinished, unrelated suite cannot
hang a verdict on the ones that matter.

## Where the logic lives, and why it is testable

Neither the workflow nor the API driver can be exercised by the pull request
that changes them. So nothing that decides anything lives in either:

| file | what it is |
|---|---|
| [`merge-lane-decision.sh`](../scripts/ci/merge-lane-decision.sh) | every decision, as pure functions |
| [`merge-lane-decision.selftest.sh`](../scripts/ci/merge-lane-decision.selftest.sh) | 55 cases, weighted towards the arms that merge |
| [`merge-lane.sh`](../scripts/ci/merge-lane.sh) | the API calls, deliberately dull |
| [`merge-lane.selftest.sh`](../scripts/ci/merge-lane.selftest.sh) | Structural assertions on the workflows and the driver, each with a paired mutation |
| [`merge-lane-fetch.sh`](../scripts/ci/merge-lane-fetch.sh) | the fetch phase: record, replay, claim, tally — it knows nothing about a verdict |
| [`merge-lane-fetch.selftest.sh`](../scripts/ci/merge-lane-fetch.selftest.sh) | Runs the driver serially and concurrently against a stand-in API and compares the output line for line, each case with a paired mutation |
| [`merge-lane.yml`](../.github/workflows/merge-lane.yml) | the reusable callee |
| [`merge-lane-self.yml`](../.github/workflows/merge-lane-self.yml) | this repository's caller |

The structural test asserts on the *text*, with mutations, because a property
silently removed has to fail a check that can actually run on a pull request.
The alternative is finding out when the lane merges something it should not
have.
