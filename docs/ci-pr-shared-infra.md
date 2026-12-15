# One host per workflow run, one infrastructure stack on it — published contract

This is the contract consuming repositories adopt. The decision behind it, with
the measurements and the rejected alternatives, is
[`adr-pr-host-affinity.md`](adr-pr-host-affinity.md). The enforcement is
`RUNNER9`/`RUNNER10`/`RUNNER11` in `scripts/ci/check-runner-policy.sh`
([`ci-workflow-gates.md`](ci-workflow-gates.md)).

**Call the anchor, do not copy it.** Its body — pin admission, band arithmetic,
three degrade branches, the bring-up — is published once, here, as
[`.github/workflows/shared-infra-anchor.yml`](../.github/workflows/shared-infra-anchor.yml),
and a consuming repository reaches it with a `uses:` and four lines of `with:`.
Seven copies of that body is seven copies of every future fix to it, and the
anchor talks to host-side contracts (`ci-pin-hold`, `CI_SHARED_INFRA_ADDR`, the
port band) that move with the pool image. §1 shows the call; the fragments after
it are the *callee's* body, quoted so the mechanism is readable and so a
repository that genuinely cannot make the remote call knows what it is
reproducing.

**Copy the example file, not the snippets.**
[`examples/pr-shared-infra.yml`](examples/pr-shared-infra.yml) is the whole
consumer side as one workflow — the anchor call, a Linux consumer, a Windows
consumer and a declared exemption. The fragments below are quoted to explain one
decision at a time; the file is the one that is *checked*.
`scripts/ci/check-shared-infra-example.sh` runs on every pull request to this
repository and asserts both that the gate reports it clean and that three
mutations of it are each reported — so an example that has drifted away from
the rules fails here rather than in the repository that copied it. A snippet in
prose has no such guard, and this document has already shipped an owner marker
in a spelling the gate does not read.

Adopt it **after** [`ci-lane-model.md`](ci-lane-model.md). The lane rule decides
how much CI a diff deserves; this decides where that CI runs. A repository that
pins jobs to a host before it has an aggregate required check has pinned the
wrong set of jobs.

---

## The three rules

1. **One pull request's self-hosted work runs on one host.** A pull request that
   also needs the Windows pool uses two: one Linux host, one Windows host.
2. **Infrastructure — database, broker, cache — is brought up once per pull
   request**, by one job, and shared by every test and every container in it.
3. **A Windows job reaches that stack over the VPC**, at the Linux host's
   address. There is no container runtime on a Windows host and this contract
   does not add one.

### The unit is a workflow run, and that is a precondition, not a detail

`needs:` and job outputs do not cross workflow runs. Two workflows triggered by
the same `pull_request` event cannot read each other's anchor, so they cannot
agree on a host without a lease store — and a lease store is the thing this
design exists to avoid ([`adr-pr-host-affinity.md`](adr-pr-host-affinity.md)
§2.2).

So the enforceable unit is **one workflow run**. "One host per pull request" is
true exactly when a repository's `pull_request` CI is one workflow, which the
lane model already pushes it toward. **Consolidate first.** A repository that
adopts this with three parallel `pull_request` workflows gets three hosts and
three stacks, and the contract will have made nothing better.

---

## 1. The anchor job

There is no API call and no lease. The first fleet job runs **unpinned**, and
whichever host it lands on becomes this workflow run's host. It reports that
host from its own environment, and every later job pins to it.

### What you write

```yaml
# remote-reusable-allowed(Dima-Spectorr/ci-runner-infra/.github/workflows/shared-infra-anchor.yml, #<issue>): the fleet's own published anchor
# shared-infra-owner(anchor): brings up ci/compose.yaml on this run's Linux host
jobs:
  anchor:
    uses: Dima-Spectorr/ci-runner-infra/.github/workflows/shared-infra-anchor.yml@00d3aec8adc67275fe2189c635bdf25cf66bc696 # v5.46.0
    with:
      repo-label: <Repo>
      pin-ttl: 90m
      migrate: ./scripts/db-migrate.sh "$DATABASE_URL"
```

Outputs are `runs-on`, `addr`, `pg`, `pinned` and `slots`, read exactly as they
would be from a local job. Three things about this call are not decoration:

- **The ref is a SHA with a version comment**, not `@v5` and not `@main`. This
  document said `@v5` until #351, and that call could not be green anywhere:
  `check-action-pins.sh` is published by this repository, copied into every
  consumer, and its `PIN1` rejects a tag outright — the anchor executes on hosts
  holding a GCP identity, and a floating major is the most movable pointer we
  publish. `@main` is worse still: the anchor talks to host-side contracts
  versioned with the pool image, and `main` lets it move ahead of the hosts it
  is talking to. The comment is the half that keeps the pin fresh — PIN1
  requires it so Dependabot can rewrite it, so a SHA arrives as a reviewable
  pull request when the anchor moves rather than ageing in silence.
- **`remote-reusable-allowed`** is `RUNNER7`. The gate cannot read another
  repository's file, so it cannot decide the callee's runner scope or timeouts;
  the marker records that a human did, against an issue, instead of handing the
  property to a document nobody checked.
- **`shared-infra-owner`** is `RUNNER10`. Behind a `uses:` there is no
  `services:` block and no `runs-on` for a YAML reader to see, so the marker is
  the only evidence this run has an owner — and "one stack per run" is only
  countable if each owner says so. Without it a repository could call the anchor
  *and* keep a second job with its own `services:`, and the gate would count one
  owner and report two stacks clean.

`pin-ttl` sizing is §4; the remaining inputs (`compose-file`,
`compose-project`, `hosted-runner`) are documented on the workflow itself and
default to what the example uses.

**Rule 1 without rule 2.** An empty `compose-file` is pin-only: the host is
pinned and the run's jobs land together, and nothing is brought up. Two cases
need it. A repository with no shared infrastructure would otherwise have to
invent a compose file to get host affinity at all. And a repository whose lane
model has a docs-only lane wants the pin for the jobs that still run and no
database for the shards that do not, which it selects with an expression:

```yaml
        compose-file: ${{ needs.lane.outputs.lane == 'none' && '' || 'ci/compose.yaml' }}
```

`pg` is then published empty — the same statement a degrade makes, and
deliberately indistinguishable from it, because a consumer only ever has to act
on "there is no shared stack".

### What it does

The rest of this section is the callee's body. Read it to understand the
mechanism, to size the TTL, or to reproduce it in a repository that cannot make
the remote call — not to paste it into one that can.

```yaml
  anchor:
    name: Host anchor
    needs: lane
    if: needs.lane.outputs.lane != 'none'
    runs-on: [self-hosted, linux, gcp, '<Repo>']   # deliberately unpinned
    timeout-minutes: 10
    outputs:
      # A JSON ARRAY, consumed with fromJSON — see "Why an array" below.
      runs-on: ${{ steps.anchor.outputs.runs-on }}
      host: ${{ steps.anchor.outputs.host }}
    steps:
      - id: anchor
        run: |
          set -euo pipefail
          # Set by the host at boot, alongside CI_SHARED_INFRA_*. Absent means
          # the host predates this contract — degrade, do not fail.
          if [ -z "${CI_HOST_LABEL:-}" ]; then
            echo 'runs-on=["self-hosted","linux","gcp","<Repo>"]' >> "$GITHUB_OUTPUT"
            echo "host=" >> "$GITHUB_OUTPUT"
            echo "::notice::host predates the affinity contract — running unpinned"
            exit 0
          fi
          # Hold the host against drain and recycle. `ci-pin-hold` is on PATH
          # in every slot. The TTL is a deadline measured from NOW, not from the
          # end of the run, so it must cover the whole run -- see "Sizing the
          # TTL" below. A lapsed hold degrades to today's behaviour.
          #
          # READ THE ANSWER. The helper is an admission decision, not a request:
          # it exits 0 either way and says `pinned=0` when another run already
          # holds this host. Publishing the label anyway pins every consumer to
          # a host somebody else owns, which is the contention this whole
          # mechanism exists to prevent.
          if [ "$(ci-pin-hold --run "$GITHUB_RUN_ID" --ttl "$CI_PIN_TTL" \
                    | sed -n 's/^pinned=//p')" != 1 ]; then
            echo 'runs-on=["self-hosted","linux","gcp","<Repo>"]' >> "$GITHUB_OUTPUT"
            echo "host=" >> "$GITHUB_OUTPUT"
            echo "::notice::another run holds this host — running unpinned"
            exit 0
          fi

          printf 'runs-on=["self-hosted","linux","gcp","<Repo>","%s"]\n' \
            "$CI_HOST_LABEL" >> "$GITHUB_OUTPUT"
          printf 'host=%s\n' "$CI_HOST_LABEL" >> "$GITHUB_OUTPUT"
```

**Why an anchor and not a runner-list lookup.** Reading the runner list is
repository administration, and `administration` is not a job-level `permissions:`
key — `GITHUB_TOKEN` cannot be granted it at all. A design that depended on it
was not adoptable, only plausible. The anchor needs no token and no permission.
It also answers a question the API cannot: the host it names is demonstrably
**alive and busy right now**, because a job of yours is running on it.

**Why this closes the drain window.** The pin hold (§6) is written by the anchor
job itself, on the host, before any pinned job exists. A design that discovers
the host out-of-band leaves a gap between picking a host and running anything on
it, and a host can drain inside that gap.

**Why an array.** Appending an empty label to a literal list yields
`[self-hosted, linux, gcp, <Repo>, ""]`, and an empty label matches no runner —
turning a degraded run into a queue-until-cancelled hang. The anchor emits the
whole array so "unpinned" is a shorter array, not a blank element.

**Make the anchor do real work.** The anchor occupies a slot, so a repository
with shared infrastructure should make its **infra owner job the anchor** (§3)
rather than paying for a job that only echoes a variable.

**If the host disappears, your run is cancelled — deliberately.** A pin names
one machine, and a machine that is replaced comes back under a new name, so a
job pinned to a host that no longer exists is not slow, it is unservable:
nothing will ever carry that label again. Left alone it holds its concurrency
group until GitHub times it out a day later. The controller instead fails the
run within minutes of the host going away, with the reason in its log. **Re-run
it** — the next anchor picks a live host, and there is nothing to clean up.

This should be rare, because hosts are drained rather than yanked and the pin
hold blocks the drain for the length of your run. A run of these means hosts are
disappearing under live work — a recycle policy that is too aggressive, or
preemption — and the series `ci_pinned_runs_cancelled` is where that shows up.

**Image pulls behind `mirror.gcr.io` (#1551).** The anchor pulls every
`mirror.gcr.io/...` image in the compose file before `up`: a failed pull is
retried once, then the same `@sha256:` digest is pulled from `docker.io` and the
compose file is run with that reference (a `::warning::` names it). The
`shared-infra-db` fallback does the same for its `image` input. Images not
behind the mirror are untouched; if every pull fails, compose / `docker run`
fails with its own message as before. Consumer-side: a `docker run` of your own
on a mirror reference needs the same retry-then-docker.io step.

## 2. Consuming the anchor

```yaml
  test:
    needs: [lane, anchor]
    if: needs.lane.outputs.lane != 'none'
    runs-on: ${{ fromJSON(needs.anchor.outputs.runs-on) }}
    timeout-minutes: 30
```

Every fleet-reachable Linux job in a `pull_request` workflow does this, except
the anchor itself and jobs in **called** workflows, which cannot see `needs.`
across the `uses:` boundary and take the array as a required input instead (see
below). `RUNNER9` checks it.

This is dynamic runner selection, which `RUNNER5` reports as UNDECIDED, so the
gate is run with `--allow-dynamic-runner` **in the same pull request that makes
the first job dynamic** — step 4 of §7, not later. `RUNNER5` has no grace
period: it fires on the expression itself, so the commit that introduces the
idiom is the commit that turns the gate red.

`RUNNER9` supplies the specificity that flag gives up: not merely an expression,
but one naming the anchor job's output — or, in a called workflow, a required
input the caller can only fill from it.

### Do not put the fork guard in the anchor's `if:`

`if: github.event.pull_request.head.repo.fork == false` on the anchor looks
equivalent to routing and is not. A job that `needs:` a **skipped** job is
itself skipped, so guarding the anchor skips every consumer with it, and a fork
pull request gets no CI at all — the routing expression on `test` is never even
evaluated, because `test` never starts. Nothing goes red: a skipped required
check is not a failed one.

So the anchor **routes** rather than skipping, exactly as its consumers do, and
publishes a hosted array on a fork so the whole run degrades together:

```yaml
    runs-on: ${{ github.event.pull_request.head.repo.fork && 'ubuntu-latest' || fromJSON('["self-hosted","linux","gcp","<Repo>"]') }}
```

That still keeps fork code off a credentialed warm host, which is all `RUNNER4`
asks. A fork run then has no pin and no shared stack, so the anchor publishes
`addr` and `pg` **empty** — a blank value a consumer can test, rather than the
literal `null` a missing output produces — and a suite that needs the stack
either brings up its own throwaway service on that leg or does not run on
forks.

An `if:` guard is still right for a job **nothing needs**, such as the Windows
leg: there is no hosted substitute for what it tests, so skipping it is the
answer. A repository whose lane model makes that check required has to let a
skip satisfy it.

### An empty `pg` is a normal Tuesday, not a fork corner case

The fork branch is the *rarest* of the three the anchor degrades on. The other
two are a host older than the contract, and — the common one — **a host another
run already holds**. The anchor is deliberately unpinned, so it lands on any
free slot, including a free slot on a host somebody else's run has pinned;
`ci-pin-hold` then answers `pinned=0` and the run continues unpinned, with no
shared stack and `pg` empty. On a private repository, where the fork branch
never fires at all, that third branch is the only one that ever does, and it
fires whenever two pull requests are in flight.

So a job that reads `needs.anchor.outputs.pg` straight into a URL does not have
a fork-only bug. It has `postgres://ci@127.0.0.1:/app` on an ordinary busy
afternoon, and a red required check on a run where nothing was wrong.

**Every consumer of `pg` needs a fallback, and it is published rather than
copied:**

```yaml
      - id: db
        uses: Dima-Spectorr/ci-runner-infra/.github/actions/shared-infra-db@00d3aec8adc67275fe2189c635bdf25cf66bc696 # v5.46.0
        with:
          pg: ${{ needs.anchor.outputs.pg }}
          addr: ${{ needs.anchor.outputs.addr }}
          image: public.ecr.aws/docker/library/postgres@sha256:<digest>
      - run: ./scripts/test.sh
        env:
          DATABASE_URL: ${{ steps.db.outputs.url }}
```

It hands back the shared stack's band port when there is one and starts a
throwaway Postgres on this job's own runtime when there is not, so the suite
cannot tell the difference. It also publishes `shared`, which is worth logging:
a run where *every* job reports `0` is a run whose anchor never pinned
anything — a fleet problem currently wearing a green tick.

**The throwaway runs the same server as the shared stack.** Its `server-args`
input defaults to `-c max_connections=300 -c fsync=off -c synchronous_commit=off
-c full_page_writes=off` — the reference compose file's flags — so a shard that
fell back is not measuring a stock, fsync-on, 100-connection server beside
siblings on a tuned one. Pass `server-args: ''` for the image's stock server; a
compose file with different flags should pass its own list here.

**`mode: per-shard` gives every job its own database** even when the anchor
published a stack, for an A/B of the two topologies from one input (a workflow
cannot blank `pg` conditionally — `''` is falsy in `&&`/`||`). Measured on
IntegrateIT (2026-12-15): realpg files took 2.9-3.5 s on the shared stack and
6-11 s while another run's build shared its host; fallen-back per-slot shards
held 3.9-4.5 s in every run, even with fsync on. Any value other than `auto`
(default) or `per-shard` fails the step.

### Size a fan-out from `slots`, never from a constant

The same "normal Tuesday" degrade decides how wide a matrix should be, and this
is the part consumers get wrong.

Rule 1 puts every job of a **pinned** run on one host. That host has
`slots_per_host` runner agents, and `--reserve-slot` holds one of them for the
shared stack, so a pinned run can execute `slots_per_host - 1` jobs at a time —
the anchor publishes exactly that as **`slots`**. Fanning out wider than
`slots` on a pinned run is strictly worse than fanning out narrower: the
surplus legs queue behind their own siblings on one machine, so each leg pays a
fresh fixed cost (checkout, toolchain, cache pull, ~1 minute here) for work that
would otherwise have shared one. The run gets longer.

An **unpinned** run has no such ceiling — it is scheduled across the whole pool
— and the anchor publishes `pinned=0`, `slots=0`, where `0` means *not
host-limited* rather than *no capacity*.

The trap is that the pinned case is the one people design for and the unpinned
case is the one that mostly happens. Measured on this fleet across 15
consecutive runs of one repository's PR check, **14 ran unpinned** — they spread
across 3 to 6 hosts — while their shard count was a compile-time constant
justified in a comment by the pinned host's slot budget. Every one of those runs
serialised its test suite against a limit that was not there, and nothing looked
wrong: the run was green, the hosts were busy, the shards were balanced.

So derive the width instead of writing it down:

```yaml
  build:
    needs: [anchor]
    outputs:
      # Pinned: the free slots on the held host. Unpinned: a pool-wide width,
      # bounded by what the suite can usefully be split into.
      shards: ${{ steps.plan.outputs.shards }}
    steps:
      - id: plan
        env:
          PINNED: ${{ needs.anchor.outputs.pinned }}
          SLOTS: ${{ needs.anchor.outputs.slots }}
        run: |
          n=6
          [ "$PINNED" = 1 ] && n="$SLOTS"
          printf 'shards=%s\n' "$(jq -cn --argjson n "$n" '[range(1; $n + 1)]')" >> "$GITHUB_OUTPUT"

  test:
    needs: [anchor, build]
    strategy:
      matrix:
        shard: ${{ fromJSON(needs.build.outputs.shards) }}
    runs-on: ${{ fromJSON(needs.anchor.outputs.runs-on) }}
```

Read `pinned` rather than the length of `runs-on`: the array already carries the
fact, but only as its length, and a consumer that re-derives it from there
breaks the day a pool gains a label.

**The URL carries `?sslmode=disable`, and the consumer must not add it again.**
The server runs `trust` with no TLS on both branches, and the address alone
cannot say so: `postgres://ci@10.0.0.7:35100/app` looks exactly like a managed
instance that would require TLS. The action is the only party that knows, so it
says it, in libpq's own spelling — understood by `pg-connection-string` and
therefore by node-postgres, so it is not a private convention.

The cost of *not* saying it is what earned this its own issue (#386). DataRetrival
hit the same handshake twice on one pull request chain and only recognised it
once: `migration-harness-run` failed on "The server does not support SSL
connections", and `integration-tests` then failed on `KnexTimeoutError: Timeout
acquiring a connection` after 30 seconds — the same refusal, wearing a
pool-exhaustion error, investigated as one.

An adopter that already appends the parameter itself has to stop when it
re-pins. Two of them concatenate into
`…/app?sslmode=disable?sslmode=disable`, which is not a parseable query, so the
removal and the pin bump belong in the same window.

**The throwaway's host port is drawn, not left to Docker**, and that is not a
detail. Docker's allocator starts scanning at 32768 every time; a fleet host
carries several slots under separate uids whose rootless published ports are all
bound by RootlessKit in the *host* namespace, so two slots publishing seconds
apart both take 32768 and the second one dies on `bind: address already in use`
(measured in DataRetrival run 31790204079, #366). The fallback therefore draws a
random port from 20000-29999, skips anything already listening, and retries on a
fresh draw if the bind fails anyway — a retry against Docker's own allocator
would pick 32768 again. This matters most on exactly the runs that reach the
fallback: the anchor degrades when another run already holds the host, which is
when sibling slots are starting containers seconds apart.

Nothing tears the throwaway down, on purpose. `slot-reset.sh completed` removes
every container on the slot's daemon at the end of every job and fails closed if
it cannot, sparing only a held slot; a teardown step would duplicate a host-side
guarantee that has to be right anyway, since a job that dies does not run its
own cleanup either.

**The Windows leg has no fallback available** — there is no container runtime on
a Windows host. A Windows job that needs the stack and finds `addr` empty has to
skip. That is rule 3's asymmetry, and it is why the Windows leg is the one job
in the example carrying an `if:` guard. Forget the guard and the action says so:
the fallback checks `RUNNER_OS` and `docker` on PATH before it starts anything,
so the leg fails on a sentence naming the missing `if:` rather than on
`docker: command not found` from inside a command substitution.

Two smaller inputs behave the way their names suggest, which is worth stating
because one of them did not always. `password` is enforced on the fallback and
not merely embedded in the URL — empty runs the throwaway container under
`POSTGRES_HOST_AUTH_METHOD=trust`, which is the normal case for a fixture
database and what the anchor's compose does, and a non-empty one drops `trust`
so the image's scram-sha-256 default applies and the credential in the URL is
the credential the server checks. `health-timeout` is a whole number of
seconds, validated: `90m` is rejected with a message instead of reaching the
arithmetic and dying as a bash syntax error.

### Push and schedule runs are background work (#1533)

Measured on IntegrateIT, 2026-10-10: in 2 of 8 pull-request runs, jobs waited
100-192s for a runner while a push-to-`main` run held the pool with a build and
nine test shards. On `main` those runs only check and warm the cache — nobody
waits on them to merge — so they should never take a slot a PR job is waiting
for.

**What the hosts do.** Each host keeps its top `ci-interactive-slots` for
pull-request work only. The module sets it to `min(autoscaler_headroom_slots,
slots_per_host - 1)`, so it is the headroom the autoscaler already pays for, not
a new knob. Slots `1 .. slots - interactive` also register the `background`
label; the top slots do not. Every host keeps at least one background slot, and a
1-slot host behaves exactly as before. The host exports
`CI_HOST_BACKGROUND_SLOTS` beside `CI_HOST_SLOTS`, and the controller counts a
queued `background` job as demand on the Linux pool, so push work still scales
the pool up.

**What the anchor does.** On a `push` or `schedule` event it adds `background` to
its own `runs-on` and to every array it publishes (`runs-on` and `pool`). Every
other event, `pull_request` above all, asks for no such label and so fits every
slot. A background run that pins a host gets `slots = CI_HOST_BACKGROUND_SLOTS -
1` (its jobs cannot use the top slots, and `--reserve-slot` holds one). The
anchor works that width out *before* `ci-pin-hold`. If it is below 1 or the value
is missing, the run publishes **unpinned**, so no pin is taken that its own jobs
could never be scheduled on.

**The `pool` output.** The unpinned pool as a JSON array: the array `runs-on`
would hold if this run had not pinned a host, with `background` included on a
push or schedule run. It is the hosted array on a fork. Use it for a leg that
must *not* share the pinned host, rather than restating the label set by hand: a
hand-written `[self-hosted, linux, gcp, <Repo>]` on a push run lands on the slots
PR jobs are waiting for.

**What a consumer changes.** Nothing beyond bumping the anchor pin. Jobs that take
`fromJSON(needs.anchor.outputs.runs-on)` inherit `background` automatically.
Self-hosted jobs that name the pool directly and run on `push` should switch to
`fromJSON(needs.anchor.outputs.pool)`.

**Rollout order — hosts first, then consumers.** Roll the hosts (release
`v5.119.0` of the host-pool and controller modules) **before** any consumer bumps
its anchor pin. An anchor that asks for `background` against hosts that do not
yet register it queues every push and schedule run against a label that no
runner carries. The reverse order is harmless: new hosts serve an old anchor
exactly as before, because an old anchor asks for no `background` and fits every
slot. Check that the hosts carry the label before you bump any consumer:

```sh
gh api repos/<owner>/<repo>/actions/runners --paginate \
  -q '.runners[] | select(any(.labels[]; .name == "background")) | .name'
```

#### Decision: reserved top slots, and the options we rejected

We chose to reserve the top slots of every host for PR work, using the label
GitHub already matches on. These were rejected:

- **Scale-up-only priority** (the controller adds hosts sooner when PR jobs
  queue). GitHub still gives a new host to the *oldest* queued job, which is
  often a push job, and at `max_hosts` nothing can be added, so the priority
  disappears exactly at the peak where it matters.
- **A separate pool for background work.** It splits capacity: idle background
  hosts cannot serve PR jobs and the reverse. It also needs a second set of
  per-repository tfvars and a second autoscaler to tune.
- **Relabelling runners at runtime** (moving `background` on and off as the queue
  changes). It needs `administration: write` on every repository, and the
  relabel races GitHub's job assignment: a job can be assigned in between, which
  is the case it was meant to prevent.
- **Cancelling push runs when PR work queues.** Push runs warm the cache that PR
  runs read. Cancelling them saves a slot now and costs cache misses on every
  later PR run.
- **Runner groups.** A group restricts *which repositories or workflows* may use
  a runner, not *which event* triggered the run, so it cannot separate push from
  pull_request inside one workflow.

### Reservation-aware anchors: `require-unheld-host` (#1600)

**The problem.** The anchor is unpinned, so it can land on a host another run
already holds. `ci-pin-hold` then answers `pinned=0` and the run continues
unpinned (§2). For most runs that is a slower run. For a run whose work **must**
share one host — an isolated job that cannot run unpinned — it is a failure that
a re-run appears to fix.

**What the opt-in does.** Pass `require-unheld-host: true` to the anchor. The
anchor job then also asks for the `ci-unheld` label, and lands only on a host
that would admit this run's hold. Add it to the `with:` of the §1 call, pinned
to the SHA of v5.151.0 or later (earlier anchors reject the unknown input):

```yaml
    with:
      repo-label: <Repo>
      require-unheld-host: true
```

**What a host does.** Each Linux slot registers `ci-unheld` while its host would
admit a **new** run's hold, and drops it while it would not. The test is the same
one `ci-pin-hold` applies (`host_admissible` in `host-startup.sh`):

| The host's pin record | `ci-unheld` |
|---|---|
| none, unreadable, or written in an earlier boot | yes |
| a live hold (pin or reservation) | no |
| an expired pin | yes |
| an expired reservation that is not yet released | no — admission refuses it until the sweep finishes |

The slot loop checks every 5 seconds while a runner waits for a job. When the
answer changes, the idle runner is withdrawn and registered again with the new
label set. The withdraw uses the same delete that GitHub refuses (422) once a
job is assigned, so a runner that already has a job keeps it. A slot withdrawn
only to relabel skips the slot reset, unless its clean marker was withdrawn too.
Each hold change costs one runner delete and one JIT mint per idle slot.

**The controller** counts a queued job that asks for `ci-unheld` as Linux demand
(`P_MATCH_JSON`). So when every host is held, the waiting anchor scales the pool
out instead of waiting for a hold to expire. Windows hosts never register the
label.

**What it does not change.**

- **Admission stays in `ci-pin-hold`.** Two anchors can reach the same free host
  in the seconds before its slots relabel. The second one still gets
  `pinned=0`. A run that opted in must treat `pinned != 1` as a failure:
  ```yaml
      - if: needs.anchor.outputs.pinned != '1'
        run: |
          echo "::error::no host could be pinned"
          exit 1
  ```
- **Only the anchor asks for the label.** Once the run holds the host, that
  host's slots drop `ci-unheld`. The run's other jobs reach the host through the
  `runs-on` the anchor publishes, which never contains `ci-unheld`.
- **The wait is bounded.** If the pool can scale out, the anchor waits for a new
  host. At `max_hosts`, it waits for a hold to end. A hold ends about 10-12
  minutes after its run completes (the host's pin sweep asks GitHub), and in any
  case at its TTL; the longest TTL a host grants is 2h (`PIN_MAX_TTL`). The
  anchor job's own `timeout-minutes` does not count queue time.
- **"Re-run all jobs" moves the anchor to another host** (#1605). The re-run
  keeps its run id, and `ci-pin-hold` would admit it back on the host its first
  attempt still holds. But that host is held, so its slots do not carry
  `ci-unheld`, and the anchor lands on another free host, or waits for one.
  `runs-on` requires every label it lists, so an anchor cannot ask for "a free
  host or my own". The re-run is still pinned, on the new host. The old host's
  hold is renewed only when a job of this run starts there, and the run's jobs
  now follow the new host's label, so it lapses within its TTL (at most 2h); a
  reservation is cleared by the next pin sweep after that. Until then, that host
  serves only this run.
  "Re-run failed jobs" does not re-run a successful anchor: the re-queued jobs
  keep the old `host-*` label. Within 10 minutes of the run completing the hold
  still stands and they find the stack. After that the hold has been released
  and the stack torn down, so re-run all jobs instead.
- **Forks** run on the hosted runner, as before; the input is ignored.

**Rollout.** The label is registered by host bytes, not by the workflow. Until a
pool's hosts run a release that carries it, no runner has `ci-unheld`. An anchor
that opts in then queues with no runner to match it. Check before you opt in:

```sh
gh api repos/<owner>/<repo>/actions/runners --paginate \
  -q '.runners[] | select(any(.labels[]; .name == "ci-unheld")) | .name'
```

An empty answer on a pool with a free host means its hosts predate the label.

**Why relabelling is acceptable here, when it was rejected for `background`.**
The objection to relabelling `background` was that a job can be assigned in
between, which is the very case the label was meant to prevent. Here, a job
assigned in between is caught by admission (`pinned=0`, above), so the label
only has to be right almost always, not always. No new permission is needed
either: a slot already deletes and mints its own JIT runner on every pass.

## 3. The infrastructure owner job

Exactly one job in the workflow brings the stack up, and it is the anchor.
`RUNNER10` fails a second owner.

**The owner job exits as soon as the stack is up, and it must.** A job's
outputs do not reach `needs.<job>.outputs.*` until the job *completes*, so an
owner that lingers is an owner whose consumers can never start. The slot it
leaves behind is reserved host-side instead — see "Why the slot is held
host-side" below.

```yaml
  anchor:
    name: Shared infra (anchor)
    needs: lane
    if: needs.lane.outputs.lane != 'none'
    # shared-infra-owner(anchor): brings up the compose stack in a run step
    #   ^ the marker RUNNER10 counts. The spelling is load-bearing and it names
    #     the job: a marker that named nothing would excuse whatever the file
    #     happened to contain, including a job added later.
    runs-on: [self-hosted, linux, gcp, '<Repo>']
    # The bring-up, and nothing else. This job has to END for its outputs to
    # reach the jobs that need them.
    timeout-minutes: 15
    outputs:
      runs-on: ${{ steps.up.outputs.runs-on }}
      addr: ${{ steps.up.outputs.addr }}
      pg: ${{ steps.up.outputs.pg }}
    steps:
      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0
      - id: up
        run: |
          set -euo pipefail
          # The band is the slot's, set by the host at boot. A port outside it
          # resolves on this slot's own loopback and NOWHERE else — which fails
          # later, in the Windows job, as "connection refused" with nothing
          # nearby to read. So assert it here, where the message can be useful.
          : "${CI_SHARED_INFRA_ADDR:?host is too old for this contract — needs the port-band boot}"
          pg=$(( CI_SHARED_INFRA_PORT_MIN + 0 ))
          [ "$pg" -le "$CI_SHARED_INFRA_PORT_MAX" ] || { echo "band exhausted"; exit 1; }

          # Project name per pull request: two stacks for one pull request (two
          # workflows, or a re-run) are then two complete stacks rather than one
          # half-initialised shared one.
          export COMPOSE_PROJECT_NAME="pr-${{ github.event.pull_request.number }}"
          PG_PORT="$pg" docker compose -f ci/compose.yaml up -d --wait

          # Migrate and seed ONCE. This is the line the whole contract exists
          # for: it used to run in every job that needed a database.
          ./scripts/db-migrate.sh "postgres://ci@127.0.0.1:${pg}/app"

          # Pin the host AND reserve this slot for the rest of the run. The
          # slot part is what keeps the stack alive after this job ends; see
          # below for why the job cannot do that by staying alive itself.
          #
          # A refusal here is fatal for THIS job and not for the run: the stack
          # is already up on a slot nothing is protecting, so the honest thing
          # is to fail rather than publish an address that the next job to land
          # on this slot will wipe out from under its consumers.
          if [ "$(ci-pin-hold --run "$GITHUB_RUN_ID" --ttl "$CI_PIN_TTL" \
                    --reserve-slot | sed -n 's/^pinned=//p')" != 1 ]; then
            echo "::error::could not reserve this slot — another run holds this host"
            exit 1
          fi

          printf 'runs-on=["self-hosted","linux","gcp","<Repo>","%s"]\n' \
            "$CI_HOST_LABEL" >> "$GITHUB_OUTPUT"
          echo "addr=${CI_SHARED_INFRA_ADDR}" >> "$GITHUB_OUTPUT"
          echo "pg=${pg}"                     >> "$GITHUB_OUTPUT"
```

### Why the slot is held host-side

There is a real problem here, and one tempting fix for it that does not work.

**The problem.** A slot is released the instant its job ends, and the next job
to land on it runs as the **same uid against the same rootless daemon** — free
to list, `exec` into, mutate or stop a stack that other jobs are still using.
The slot's between-jobs reset would destroy it outright, on purpose. Host
affinity does not help: it pins a *host*, and this is a *slot* problem.

**The fix that does not work.** The owner cannot reserve the slot by simply not
finishing. A job's outputs are published to `needs.<job>.outputs.*` only when
the job **completes**, and a dependent job does not start until everything in
its `needs:` list has completed. An owner that stays running to guard the stack
is an owner whose consumers are still queued, waiting for the endpoints it is
holding — while it waits for them. Every adopting workflow would deadlock on its
first run.

**What actually happens.** The reservation is not a job at all, and it is not
one mechanism either — it is a fast half and an exclusive half, because neither
alone is buildable.

`ci-pin-hold --reserve-slot` records that this slot belongs to this run. The
record is written by a root helper into a root-owned directory that jobs can
read and none can write, reached through a sudoers allowlist of exactly three
command lines (`--run *`, `renew --run *`, `status`) — and the helper takes no slot
argument at all: it derives the index from `SUDO_UID`, the way `slot-reset.sh`
already does, so a slot cannot name a neighbour's. What PR-authored code can ask
for is bounded rather than trusted: the run id is shape-checked, the TTL is
clamped to a ceiling the host owns, and no verb shortens or removes a hold —
expiry is the only end.

Two things then read that record. **`slot-reset.sh`**, which already runs as
root before and after every job, keeps wiping the workspace, home and
credentials exactly as it does today but leaves this slot's containers standing.
**The sweeper**, a 30-second host timer, stops the slot's agent so nothing
further is scheduled onto that uid or that daemon.

The stop is neither the hook's nor the controller's, for two different reasons.
The hook executes inside `ci-runner@<idx>.service`, so a hook that stopped its
own unit would have systemd SIGTERM the agent that is still reporting the job's
result — the reservation would work and the job would be lost. The controller's
only per-host shell runs after it has already decided to remove a host: a
healthy, current-template, busy host is never probed, and that is every host a
live hold is on. So the timer does it. Between the owner's exit and the next
sweep a job can still land on the slot; it gets a clean workspace and the stack
survives, which is why the reset half has to exist rather than being an
optimisation.

The release is host-side too, by the sweeper described below. The cost is
unchanged: one of `slots_per_host` is unavailable for the length of the run.

**A reboot ends your run rather than resuming it.** Rootless containers do not
survive the guest, and the slot's boot-time reset restores the agent before
anything could stop it. The hold records the boot it was written under, so a
stale one is released rather than honoured, and the run is failed promptly
instead of waiting for a stack that no longer exists. Re-run it; the next anchor
picks a live host.

**Teardown belongs to the host, not to a workflow.** A consuming job is a
different uid and cannot open a mode-0700 `/run/ci-s<i>`; an `if: always()`
teardown step there fails silently, which is worse than none. When the hold is
released — the controller sees the run finished, or the TTL lapses — the host
tears the stack down as the slot's own user, runs the reset the hook skipped,
and starts the agent again.

### What replaces `services:`

`services:` is per-job by construction: the agent creates the containers at
"Initialize containers" and destroys them when the job ends. There is no variant
of it that is shared. A repository adopting this contract declares its
infrastructure in `ci/compose.yaml` and brings it up in the owner job.

`services:` on a **Windows** pool label was already refused by `RUNNER8`, and for
a harder reason: the pool has no container runtime at all.

## 4. Consuming the stack

**From another Linux slot on the same host** — the sibling slot has its own
network namespace, so `127.0.0.1` is the wrong address there.

> **This hand-rolled form is wrong in one case, and the `shared-infra-db` action
> is not.** On a host that has not yet rolled onto the hairpin SNAT
> ([ADR §3.2](adr-pr-host-affinity.md)), a consumer job that lands on the
> anchor's *own* slot cannot reach `addr:pg`: the band DNAT rewrites the
> destination to the address the packet came from, the reply never returns
> through the host's conntrack, and the dial hangs until the client gives up —
> which knex and friends report thirty seconds later as a pool timeout. Roughly
> one consumer job in four lands there, so the symptom is intermittent. Use the
> action: it resolves to loopback when `pg` falls inside the consuming slot's
> own band **and** `addr` is this host's own `CI_SHARED_INFRA_ADDR`. The address
> half matters because bands are per slot *number* and identical on every
> host: without it, a shard on slot 1 of another host took the anchor's port
> for its own, dialed loopback, waited out the 10 s probe and fell back
> (IntegrateIT run 49489444837). The block below is kept because it shows what
> the action produces, not as a pattern to copy.
>
> The action cannot do this for a `container:` job — its steps run in the
> container and do not inherit the runner service's environment, so the band is
> not visible there. A containerized consumer needs a host carrying the hairpin
> SNAT; on an un-rolled host, keep it off the anchor's slot or run it
> uncontainerized.

```yaml
  integration:
    needs: [anchor]
    runs-on: ${{ fromJSON(needs.anchor.outputs.runs-on) }}
    timeout-minutes: 30
    env:
      DATABASE_URL: postgres://ci@${{ needs.anchor.outputs.addr }}:${{ needs.anchor.outputs.pg }}/app
    steps:
      # Nothing to renew here: the host renews the hold before this job's first
      # step runs. See "Sizing the TTL".
      - run: ./gradlew integrationTest
```

### Sizing the TTL

**Nothing you can write shortens a hold, including your own release.** The
controller remembers the greatest expiry it has ever seen for a host and judges
against that, so the value in front of it can only ever push the deadline
further out. That is not tidiness: guest attributes are writable by every
process on the VM, so without it the cheapest attack on this design would be to
publish a valid-but-expired hold over a neighbour's live one and have the
controller delete the host, and the shared stack on it, for you. The practical
consequence for a normal run is small and worth knowing: after your teardown the
host may stay up until the hold would have lapsed anyway. Size the TTL for the
gap between your jobs, not for the length of the run.

Two bounds sit on top of that. The controller **clamps** any hold to the same
ceiling the host helper clamps `--ttl` to, so a hold written ten years out buys
nothing; and a **malformed** hold keeps the host rather than freeing it, because
a broken publisher must not read as consent to delete.

**The hold expires on wall-clock time from when it was written, and the release
path tears the stack down when it lapses.** A run that outlives its hold loses
its database mid-test -- the failure this contract exists to prevent, arriving
through the door the contract opened. Two rules keep that from happening, and
both are needed:

**The host renews the hold when a pinned job starts.** Re-writing a hold for
the same run id moves the expiry forward, so the TTL only ever has to cover *one
job plus the gap before the next*, not the whole run.

Renewal is **not** a step the workflow writes. It was, in an earlier draft, and
that draft was wrong twice over. A job with a `container:` — the normal shape
for a consumer of a containerised stack, and the shape this contract's own
examples encourage — runs its steps *inside* the container, where the
host-installed `ci-pin-hold` does not exist: the renewal step would fail
`command not found`, or, written defensively, would silently succeed while
renewing nothing, and the stack would then be torn down under a run that had
done everything asked of it. And there is no gate that could catch either: a
step's *presence* is checkable, but the phase-5 gates read workflow YAML, and
whether `ci-pin-hold` resolves inside an arbitrary image is not a property of
the YAML.

So renewal belongs where the binary is: `ACTIONS_RUNNER_HOOK_JOB_STARTED`, on
the host, outside any container, before the job's first step. The hook already
runs on every job on these hosts. It renews when the job carries a `host-*`
label naming this host and a hold for that run exists; otherwise it does
nothing. It renews with **the TTL the anchor recorded in the hold**, not with
`CI_PIN_TTL`: a hook runs outside the job's step environment and cannot rely on
seeing a workflow-level `env:`, and a hold that renewed itself with a defaulted
duration would silently stop honouring the number the workflow chose. That
makes renewal automatic for every pinned consumer, including the containerised
ones, unforgettable rather than merely documented, and removes the gate that
could not have worked.

Renewal never fails a job. A hold that cannot extend expires, and the sweeper
puts the slot back — the better of the two outcomes, and the reason the hook
swallows the helper's exit status.

**The TTL must still exceed the longest single hop.** Renewal does not help
across a hop nothing renews: a Windows consumer runs on a *different* host and
cannot renew the Linux host's hold at all. So set the TTL from one number the
workflow already owns -- the largest `timeout-minutes` among the jobs that may
run between two renewals -- plus queueing headroom, and declare it once:

```yaml
env:
  CI_PIN_TTL: 90m    # >= the longest job between renewals, plus queue time
```

A run whose long tail is entirely Windows renews nothing on the Linux host, and
its TTL must cover that whole tail. If that number is uncomfortably large, the
fix is a renewal hop -- a trivial pinned job between the Windows stages -- not a
bigger ceiling: the ceiling is also how long an abandoned hold pins a host.

**From the Windows host** — identical, which is the point:

```yaml
  package:
    needs: [anchor]
    runs-on: [self-hosted, windows, gcp, '<Repo>']
    timeout-minutes: 45
    env:
      DATABASE_URL: postgres://ci@${{ needs.anchor.outputs.addr }}:${{ needs.anchor.outputs.pg }}/app
```

`localhost` and `127.0.0.1` in a Windows fleet job are refused by `RUNNER11`.
Not style: the Linux snippet is correct on Linux and there is nothing listening
on the Windows host's loopback, so the copy-paste fails as a connection timeout
inside a 45-minute packaging job.

**The Windows job is the only reason a pull request holds two hosts.** A
repository with no Windows pool has one host per workflow run, full stop.

**More than one Windows job costs more than one Windows host.** `slots_per_host`
is 1 on that pool, so two unpinned Windows jobs land on two machines. Pinning
them to one host — by having a Windows anchor of their own — serializes them
instead. The pool exists for a single packaging build, so neither answer is
wrong and the contract does not choose for you: `RUNNER9` covers Linux jobs and
does not require a Windows anchor. Decide explicitly and say so in the workflow.

### Sharing a stack safely

One Postgres serving six suites can race in ways six private ones cannot, and
the failure reads as flake. The contract is a schema or a database per suite
inside the one server — created by the suite, dropped by it. No gate can check
this; it is the obligation that comes with the saving.

## 5. What the host provides

Set by the boot script in every Linux slot's environment:

| variable | meaning |
|---|---|
| `CI_HOST_LABEL` | this host's affinity label, `host-<instance-name>` — what the anchor publishes |
| `CI_SHARED_INFRA_ADDR` | the host's primary VPC address — what siblings and the Windows host connect to |
| `CI_SHARED_INFRA_PORT_MIN` | first host port DNAT'd into this slot |
| `CI_SHARED_INFRA_PORT_MAX` | last one; the band is 100 ports and disjoint per slot |

And one command, on `PATH` in every slot:

| command | meaning |
|---|---|
| `ci-pin-hold --run <id> --ttl <duration>` | write (or renew) this host's pin hold as a guest attribute; the controller reads it before acting on a drain, cordon or retire verdict, and vetoes the removal while the hold is live. The TTL runs from now — see "Sizing the TTL". Called by the anchor, and thereafter by the host's job-started hook (`renew --run <id>`, on **started** only, and refused when the id is not the one the record names): a workflow never needs to call it to renew, and a job inside a `container:` could not. **Prints `pinned=1` or `pinned=0` and exits 0 either way** — it is an admission decision, so read the answer and continue unpinned on a refusal |
| `ci-pin-hold … --reserve-slot` | additionally reserve **this slot** for the run. Runs as root through a three-line sudoers allowlist, because the record it writes decides whether a slot is wiped and PR-authored code is what calls it. `slot-reset.sh` then spares this slot's containers while still wiping its workspace, and the host-side sweeper stops the slot's agent so nothing else lands on its uid or its daemon. **Refuses** when the host already holds a reservation for a different run — first anchor wins, and the loser continues unpinned — and on a single-slot host, where reserving the only slot would serve nobody. Released, torn down and restored host-side when the run ends or the TTL lapses. A second run is refused until that release has actually happened, not merely become due |

A host that does not set them is older than this contract. The anchor degrades
to unpinned on a missing `CI_HOST_LABEL`; the owner job fails on a missing
`CI_SHARED_INFRA_ADDR` (`:?` above) rather than defaulting to `127.0.0.1`, which
works in the owner job and fails everywhere else.

Ports outside the band are **not** DNAT'd and are not a bug — the band is what
the pool's firewall rule permits between hosts, and a wider one would be a wider
rule.

### What the firewall rule does not separate

The rule is scoped to the **repository**, not to the run, and the difference is
worth stating because the band otherwise reads as private to your pull request.

A network tag is static metadata on a VM. Every host in your repository's pool
carries the same source tag and every stack host the same target tag, for as
long as the pool exists — there is no run id in a tag. So two pull requests of
the *same repository* running at the same time on different hosts each match the
other's rule, and either could open a socket on the other's band. In the example
this document uses, that is a passwordless PostgreSQL.

What this is not: an opening for fork-authored code. Forks do not run on this
fleet — the pools refuse fork workflows and `check-runner-policy.sh` fails a
`pull_request` job that reaches a warm host without a fork guard. Both sides of
this boundary are code that already has write access to the repository.

What it still is: a job with a hardcoded port, a stale connection string, or a
test that scans the band can reach a *concurrent run's* database and corrupt a
result, and nothing in the failure will point at this rule. Two habits avoid it
entirely, and they are the same two the rest of this document asks for anyway —
take your addresses from `CI_SHARED_INFRA_ADDR` and the band variables rather
than hardcoding a port, and name your compose project after the run so a stray
connection fails loudly instead of landing somewhere plausible.

Closing it properly needs authorization the network layer cannot express, and is
tracked in issue #265 as host-side filtering keyed on the run the pin hold
already records.

## 6. What the pool does for you

You do not configure any of this; it is stated so the behaviour is not a
surprise.

- **The anchor job writes a pin hold on its host**, naming the workflow run and
  an expiry. The controller will not drain *or cordon-for-recycle* a host under
  an unexpired hold, so the host that answered the anchor is still there when the
  pinned jobs arrive.
- **A pinned job does not ask the autoscaler for a new host.** It cannot use
  one — only the named host can serve it. The controller recognises the affinity
  label, keeps the pinned job out of scale-out demand, and still counts its host
  as busy. Genuine scale-out demand still comes from anchors, which are
  unpinned.
- **If the host disappears anyway, your run fails instead of hanging.** The pin
  hold covers drain and recycle; it does not cover a crash or a manual delete,
  and a MIG replacement comes back under a different name and therefore a
  different label. A pinned job whose host no longer exists can never be
  served — and because it is excluded from scale-out demand, nothing will even
  try. The controller detects that case and fails the run within a bounded
  window rather than leaving it to GitHub's 24-hour queue timeout. Re-run the
  workflow: the next anchor picks a live host.

## 7. Adoption order

1. The aggregate required check and the lane model — [`ci-lane-model.md`](ci-lane-model.md).
2. **Consolidate `pull_request` CI into one workflow.** Without this, everything
   below is per-workflow and the pull request still holds several hosts.
3. **Refresh your copy of `check-runner-policy.sh` from this repository**, on its
   own, and confirm it is still green with no flags added. The gate is published
   here and *copied* into each consumer, so a copy predating this contract has
   neither the rules nor — the blocking part — the **markers that excuse step 4**.
   The new rules are opt-in, so a refresh by itself changes no verdict.
4. **Call the published anchor** (§1) with `compose-file: ''`, point every other
   fleet Linux job at its output, and in the same pull request add
   `--allow-dynamic-runner` to the `check-runner-policy.sh` invocation and the
   `remote-reusable-allowed` marker beside the call. Merge this alone and
   confirm the pull request still runs when the pool is cold. A private
   repository must first allow this one as a reusable-workflow source —
   *Settings → Actions → Access* — or the call fails to resolve before any job
   starts.
5. Move `services:` into `ci/compose.yaml` and pass it to the anchor as
   `compose-file`, with the `shared-infra-owner` marker beside the call.
6. Point the Windows job at the outputs.
7. Turn the rest of the gate on: add `--shared-infra` to the same invocation.

### Everything gate-related used to be the last step. Two thirds of it cannot be

Until 2026-08-24 the refresh, `--allow-dynamic-runner` and `--shared-infra` were
one final step, on the reasoning that the rules are opt-in so that a repository
mid-adoption is not a repository with a red gate teaching its readers to disable
it. That is right about the flag it was written for and wrong about the other
two, because it treats "gate change" as one kind of thing when there are three:

- **`--shared-infra` enables new rules.** `RUNNER9`/`RUNNER10`/`RUNNER11` are
  off by default, so a half-adopted repository is silent. Deferring is free, and
  it stays last.
- **`--allow-dynamic-runner` suppresses an existing rule.** `RUNNER5` is on by
  default and fires on any expression in `runs-on`. Step 4's whole content is
  putting an expression in `runs-on` — in every fleet Linux job at once. Deferred,
  it makes step 4 land red once per job.
- **The refresh unlocks an escape hatch that does not exist yet, and this is the
  one that blocks outright.** `RUNNER7` reports a *remote* reusable-workflow call
  as UNDECIDED, and calling the published anchor is exactly that. In this
  repository's current gate a `remote-reusable-allowed` marker declares it. In a
  copy predating the contract there is no marker, no flag and no way to pass —
  so step 4 could not be made green at all until the copy moved.

So the adopter following the old order met a gate they could not satisfy on the
pull request the order told them to *merge alone*, with two thirds of the fix
three steps away. That is the exact "red gate teaching its readers to disable
it" the deferral existed to prevent, produced by the deferral.

The refresh is its own step rather than a line inside step 4 because a copy can
be years of gate development behind — the first repository measured was 1,480
lines against this repository's 3,166 — and rules unrelated to this contract may
have tightened in between. Those findings are worth seeing on a pull request
that changes nothing else.

### Step 4 needs no `ci/compose.yaml`

`compose-file: ''` is the anchor's pin-only mode (§1): the host is pinned and
`runs-on` is published, `pg` comes back empty, and nothing is brought up. It
exists so that rule 1 can be adopted without rule 2 — which is exactly what
step 4 is. Passing no `compose-file` at all takes the input's `ci/compose.yaml`
default instead and the bring-up runs, so step 4 must spell the empty string
out. Step 5 is where the real value replaces it.

### A job in a CALLED workflow takes the pool as a required input

"Point every other fleet Linux job at its output" is written for jobs that sit
beside the anchor. A `needs.` reference does not cross a `uses:` boundary, so a
job in a called workflow — a `codeql.yml`, a `gitleaks.yml`, a `genericity.yml`
— cannot read the anchor at all. The array has to arrive as a `workflow_call`
input:

```yaml
# callee: codeql.yml
on:
  workflow_call:
    inputs:
      runner:
        description: The JSON pool array published by the caller's anchor.
        required: true          # ← load-bearing; see below
        type: string
  push:
    branches: [main]
jobs:
  analyze:
    runs-on: ${{ inputs.runner != '' && fromJSON(inputs.runner) || fromJSON('["self-hosted","linux","gcp","ExampleRepo"]') }}
```

```yaml
# caller: ci.yml
  codeql:
    needs: [anchor]
    uses: ./.github/workflows/codeql.yml
    with:
      runner: ${{ needs.anchor.outputs.runs-on }}
```

Two parts of that are easy to get wrong.

**The fallback has to live in the job expression, not in a `default:`.** The
`inputs` context is not populated for `push` or `schedule` at all, so an input
default never applies on those legs — `inputs.runner` is empty there whatever
the callee declares, and a `runs-on` of `${{ fromJSON(inputs.runner) }}` alone
fails to parse rather than falling back. The pool literal in the expression is
the *non-pull-request* legs' pool, and it is correct.

**`required: true` is what makes this a pin.** RUNNER9 accepts a job whose
`runs-on` resolves from a required `workflow_call` input in a file that declares
no pull-request trigger of its own, and it accepts nothing weaker:

- Declared `required: false`, a caller that omits the `with:` line starts
  perfectly well and the callee takes the pool literal — a second host, in the
  one arrangement where neither file shows it happening. Required, GitHub
  refuses to start the call, which is a stronger guarantee than a gate reading
  the caller's `with:` block could give.
- Give the callee its own `pull_request:` trigger and the exemption is gone,
  correctly: the file then opens a *second run* for the same pull request, and
  in that run `inputs` is empty and the literal is the pool the job lands on.
  A callee that participates in pull-request CI does so through its caller.

The gate reported this shape as a bare pool literal until 2026-08-24 (#363) —
eleven correct jobs across two repositories — for the same reason as the `@v5`
contradiction in #351: the published idiom had no fixture.

## 8. What a consuming repository must not do

- **Do not vendor the anchor job's logic.** Call
  [`shared-infra-anchor.yml`](../.github/workflows/shared-infra-anchor.yml).
  Nine divergent copies of the pool module is the mistake this repository exists
  to undo, and a pasted anchor is the same mistake in YAML: it ages against the
  host-side contracts it talks to, silently, until a job on your pool fails for
  a reason that reads like your mistake. If you must reproduce it, open an issue
  saying why — the reason is a gap in the reusable workflow's inputs, and that
  is fixable here, once, for everyone.
- **Do not pin the anchor.** It is the job that discovers the host; pinning it
  to a host that may not exist is the deadlock this design removes.
- **Do not use a PAT to read the runner list.** The anchor makes the API
  unnecessary; a fleet-wide token in a repository that runs pull-request code is
  a worse trade than any scheduling gain.
- **Do not tear the stack down from a consuming job.** See §3 — it cannot reach
  the daemon it targets. The host does it.
- **Do not keep the owner job running to guard the stack.** Its outputs are
  unreadable until it finishes and its consumers cannot start, so it would wait
  for them while they wait for it. The reservation is host-side precisely
  because the workflow layer cannot express it.
- **Do not expect the reservation to be instant.** For a tick after the owner
  exits, another job may land on the reserved slot. It cannot corrupt your
  workspace — the reset still runs — but it shares your daemon while it lasts.
  A stack must not hold anything a concurrent pull request should not see; the
  port band already says the same thing for the network side.
- **Do not adopt this on a one-slot pool.** The owner would reserve the only
  agent and its consumers, all pinned to that host, would never start. The
  reservation refuses and fails the run rather than deadlocking, but the fix is
  `slots_per_host >= 2` on the pool. Your consumers then get `slots_per_host - 1`
  concurrent slots, not `slots_per_host`.
- **Do not publish outside your slot's band.** It works in the job that does it
  and in no other job, which is the worst place for a failure to appear.
- **Do not write `localhost` in a Windows fleet job.** See `RUNNER11`.
- **Do not add a second `services:` job or a second owner marker "just for this
  one suite".** That is the per-job database this contract removed, re-entering
  under a smaller name.
