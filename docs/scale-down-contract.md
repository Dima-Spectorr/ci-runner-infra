# The scale-down contract

What is allowed to delete a runner host, what must be proven first, and what an
operator should see when a deletion is refused.

This document exists because the contract was implicit, and an implicit
contract cannot be audited. Read it with
[`docs/adr-four-pool-controller.md`](adr-four-pool-controller.md), which says
why a controller owns scale-in at all.

---

## The shape

A warm host carries K concurrent jobs. That single fact is why nothing outside
the controller may choose a victim:

* the regional autoscaler is pinned `mode = "ONLY_UP"`. It may add hosts. It
  may never remove one, and there is no `scale_in_control` because there is no
  scale-in for it to control.
* the MIG's `update_policy` is `OPPORTUNISTIC` with `max_unavailable_fixed = 0`,
  so publishing a new instance template does **not** roll the fleet. Hosts
  adopt a new template by being recycled through the same controller path as
  any other deletion.
* the host MIG carries no health check, so autohealing cannot recreate a host
  under a running job.
* **there is exactly one call in this repository that deletes a runner host**
  — `gcloud compute instance-groups managed delete-instances`, in
  `drain_host()`. Adding a second is a change to this contract, not an
  implementation detail.

## What must be true before a host is deleted

Five gates, in order. Every one of them fails **closed**: an unanswered
question keeps the host. A wrong keep bills for one host until the next tick.
A wrong delete costs up to `slots_per_host` merge-blocking jobs and reports
itself as a test failure, so nobody finds out from here.

| # | Gate | Where | Refuses when |
|---|---|---|---|
| 1 | **The roster was read in full** | `fetch_runner_roster()` → `drain_decision` rule 2b | the runner listing was truncated, capped, or unreadable, and the host is not fully `present` |
| 2 | **The verdict authorises it** | `drain_decision()` | busy slots, inside the idle grace, at the floor, still booting, registration unknown |
| 3 | **No pin hold** | `pin_hold_gate()` | a job is pinned to this host |
| 4 | **The host is proven idle** | `drain_host()` idle proof | a fresh, complete runner roster does not show an explicit `busy: false` on **every** agent of the host (a missing flag counts as busy), the roster cannot be read in full, or — on Windows — the host's beacon does not say clear |
| 5 | **GitHub let the agents go** | `drain_host()` DELETE loop | any agent returns HTTP 422 — GitHub refuses to deregister an agent that is executing a job. **This is the guard for a job assigned after gate 4's read.** |

Order matters and is part of the contract: **prove idle first, deregister
second, delete third.** A drain that stops at gate 4 — for *any* reason — stops
with every agent still registered, so a refusal never costs the pool a runner.

> **Why the order changed (2026-09-17, #930).** The drain used to deregister
> first and then ask the host, over an IAP-tunnelled ssh, whether a
> `Runner.Worker` was alive. The controller's service account could not log in
> to the host through OS Login, so that probe never answered; the drain kept
> the host — with its agents already gone. Every idle host in a pool ended up
> `RUNNING`, billed, and serving nothing: GitHub `total_count: 0`, MIG stable,
> no alert, twice in six hours. Nothing logs in to a host any more.

A 422 part-way through the loop leaves the agents already deregistered gone and
the rest registered; the host is running the job that caused it, and the next
idle window completes the drain. A failure of the instance delete *after* every
agent is deregistered leaves a runner-less host, which the next tick reads as
`absent`, re-proves idle with nothing to deregister, and deletes.

## A hold that cannot be read is held — for ever

Gate 3 fails closed like the rest: a guest-attribute read that fails is
`hold:… read-failed`, because a live hold may be sitting behind it. **A host
whose read keeps failing therefore stays held on every tick, on BOTH removal
paths** — the drain and the stale-template recycle go through the same gate, so
the host can neither leave nor be replaced by one that would read cleanly.

**A held host does not hold a recycle budget slot.** `recycle_max_unavailable`
is counted from the reserve and cordon markers, and a host whose cordon or
retire is vetoed cannot progress for as long as the hold lasts — which, for a
host pinned by run after run, or a read that keeps failing, is open-ended. So a
vetoed host that is not yet cordoned releases its reservation (and takes no new
one), and its slot passes to the next stale host in the same tick
(`recycle_pin_veto` in `recycle-decision.sh`). Measured 2026-12-16 before that
rule: four pinned busy hosts kept all four slots of a pool's budget for a day
after an apply, and every other stale host, idle ones included, read
`skip:at-capacity`. A host already cordoned keeps its marker — its deregistered
slots do not come back.

Two failures are not failures, and the controller classifies them from gcloud's
own error text (text no job can write):

| gcloud says | Meaning | Treated as |
|---|---|---|
| `HTTPError 412: Constraint constraints/compute.disableGuestAttributesAccess violated` | guest attributes are off for the project, write included | no hold can exist → `free:guest-attributes-unavailable` |
| `HTTPError 404: The resource 'ci/' of type 'Guest Attribute' was not found` | the host has never written the namespace (a template older than the publisher) | a successful read with no rows → the cache decides, usually `free:no-hold` |

Everything else — including a 404 for a missing **instance**, a missing key, a
403, a 429, a timeout — stays `read-failed`, and stays held.

> **Measured 2026-09-29 (#1384).** Three pools on a 2026-08-26 template sat full
> and idle — 3/3, 3/3 and 4/4 hosts held, `ci_demand = 0`, idle 2221–3573 s
> against a 900 s grace, `min_hosts = 0`. Every held host answered the
> namespace 404. The veto line reached only the controller's local log.

**How it shows.** A veto is now an event — `jsonPayload.event =
"pin-hold-veto"` in the `ci-controller` log, with the verdict, the hold reason
and, for a failed read, the first 300 bytes of gcloud's error — and a beacon
read that keeps a host is `beacon-read-failed`. Both are sent when their class
changes (`live-published`, `live-cached` at INFO; `read-failed`, `no-zone`,
`malformed-hold` at WARNING; the beacon's by status) and otherwise once every
10 minutes per host, so a state that never changes still shows up every
10 minutes without filling every tick's 500-entry event batch. The
metric is `ci_pin_holds_honoured`, and **it is also what mutes *Not scaling to
zero***, so a stuck veto silences the alert that would otherwise catch it. The
alert shape for this failure is therefore:

* `ci_pin_holds_honoured` equal to the pool's running hosts, with `ci_demand = 0`,
  for longer than `PIN_HOLD_MAX` (7200 s) — no legitimate hold outlives that
  ceiling without a renewing run, and a renewing run is demand; or
* any `pin-hold-veto` event whose `hold` contains `read-failed`, repeating for
  the same host across that window.

Both are synced by `scripts/ci/ensure-alert-policies.sh` (#1388). The first is
*pool cannot reach zero* (`heldpool`). The second is *hosts kept on an
unverifiable guest-attribute read* (`unverifiedkeep`), which also counts
WARNING `beacon-read-failed`. Its log-based metric carries no host label, so it
reads "some host kept this way, continuously" rather than "the same host".
The events repeat per host while the failure lasts, which makes those the same
thing in practice.

## Absence is not an observation

Gate 1 is the one that was missing, and it is the subtlest.

`absent` and `partial` registration are not readings. They are the *failure to
find* a reading — computed by counting how many of a host's agents appear in
one GitHub runner listing. So a listing that stops short reports them for a
host whose agents are up and executing jobs, and reports `busy = 0` for the
same reason.

That is worse than a wrong verdict, because it defeats gates 4 and 5 in the
same stroke: the idle proof reads `busy` off agents it can see, the mid-job
guard is GitHub refusing to deregister a busy agent, and a host with no visible
agent ids has nothing to read and nothing to be refused. **Both halves of the
protection fail on the same input, in the same direction.**

And it fails fleet-wide. A truncated listing is not a property of one host, so
every host past the cut answers identically in the same tick.

> **Measured 2026-09-06.** The roster was read as a single unpaginated
> 100-record page against 176 slots on 45 hosts, 108 of the registrations
> offline — and offline registrations occupy page 1 exactly like live ones, so
> the agents cut off were disproportionately the working ones. Four kill waves
> in 25 minutes hit nine pull requests, several twice. One wave killed shard 1
> of one pull request, shard 5 of another and two unrelated jobs **in the same
> second on different hosts**. Simultaneity across independent hosts is the
> signature of a fleet-uniform input.
>
> **Measured 2026-09-08.** The same signature killed a `main-health` job on the
> tip of the default branch after 613 of 614 tasks had passed, and a build-poll
> check alongside it. The consuming repository's merge lane reads the health of
> the base branch — not only its two required checks — so it refused to merge
> **anything at all** until a human re-ran the job. The blast radius of this
> defect is therefore not "one false red on one pull request"; landed on the
> base branch it is a full merge freeze.

So the roster is now walked to its end, and when it cannot be, the controller
says so and no host is drained on an absent or partial registration that tick.
A host that was seen **completely** — all K slots — is still drainable, because
its busy count is whole regardless of who else was cut off. Truncation must not
pin an idle pool at full size for ever; that would trade this defect for the
immortal-VM one.

## No answer is not a "no"

Gate 4 reads GitHub's own `busy` flag. An agent whose flag is missing, or a
roster that cannot be parsed, is not an idle agent: `busy != false` counts as
busy, and an unreadable roster is `undetermined`. On Windows the host's beacon,
read back through the compute API, must also say clear; a stale, missing or
unparseable beacon keeps the host. An answer is an explicit *idle* or it is
not an answer, and no answer keeps the host **with its agents registered**.

## What an operator should see

**Time series** (`ci_worker_gate_verdicts`, `ci_drain_verdicts`):

* `ci_drain_verdicts{outcome="error"}` above zero — drains are failing for a
  reason other than a busy host (roster unreadable, no token, a DELETE or
  instance delete that errored). This feeds the **drain failing** alert. Every
  agent is left registered, so the pool is safe and oversized.
* `outcome="undetermined"` rising — the idle proof is not getting answers:
  the roster cannot be read in full, or a Windows beacon cannot be read.
  The fleet is **safe** while this is high, and **oversized**: nothing is being
  deleted. This is the series that tells a broken probe apart from a genuinely
  busy fleet, which is `outcome="held"`.
* `outcome="aborted"` rising — drains are being started and refused.
* `ci_hosts_running` flat at max while demand is low, with either of the above
  elevated, is a stuck scale-in rather than a healthy warm pool.

**Log lines**, in Cloud Logging under `logName="projects/<project>/logs/ci-controller"`
(structured: `jsonPayload.event`, `.host`, `.reason`/`.result`), and on the
controller's own log file:

```
runner roster hit the <N>-page cap — the listing is TRUNCATED, so no host will be drained ...
drain <host>: could not read the runner roster in full (rc=<n> status=<s>) -- idle is unproven, every agent left registered   [ERROR, drain-error]
drain <host>: idle proof failed -- <n> agent(s) busy on GitHub, every agent left registered                                   [drain-probe]
drain <host>: idle proof failed -- <beacon verdict>, every agent left registered                                             [drain-probe, windows]
drain <host>: idle proof passed -- 0 of <k> agent(s) busy on GitHub                                                          [drain-probe]
drain <host>: runner <id> refused deregistration (HTTP 422) -- a job started, aborting after <d> of <k>                      [WARNING, drain-deregister]
drain <host>: deregistered <k> agent(s) and deleted                                                                          [drain-delete]
GitHub runner list unavailable this tick (status=..., consecutive=<n>) — ... nothing will be drained (fail-safe)
```

Every one of those is a **refusal to delete**. None is an incident on its own;
a *run* of them is a pool that has stopped scaling in.

**The signature this contract exists to eliminate**, in a consuming
repository's job log:

```
##[error]Process completed with exit code 143.
##[error]The runner has received a shutdown signal. ...
```

with no test or assertion named, sibling shards `cancelled`, and — the part
that distinguishes it from an ordinary cancellation — **the same second across
unrelated jobs on different hosts**. Two corroborating reads, both cheap:

* the job's log blob may be missing entirely (`BlobNotFound`) or the job may
  have no step output at all — a job killed before or during upload cannot have
  written one, whereas a job that failed an assertion always has;
* the controller log at that timestamp names the host and the verdict. If it
  names none, the deletion did not come from here.

## A cordon has two halves, and only one of them is GitHub's (#948)

Recycling a host onto a new instance template runs the same five gates — it
ends in `drain_host()` like any other deletion. What comes first is a CORDON:
the controller deregisters the host's agents so that the pool stops growing a
host it is about to delete, and GitHub answers **HTTP 422** for the one agent
that is executing a job. That 422 is gate 5 arriving early, and it is correct.

It is also not a quiesce. The refused agent stays **registered**: the 422
protects the job, it does not take the agent out of the scheduler. The instant
that job finishes the slot is an eligible, long-polling runner again, so on a
saturated pool it simply takes more work. `busy` never reads `0`, the RETIRE
verdict never fires, and the host sits cordoned on a stale template
indefinitely — while `recycle-decision.sh` exempts an already-cordoned host
from `recycle_max_unavailable`, so that one host blocks the recycle of every
other host in its pool. Measured 2026-09-19: new jobs landing 31 and 63 minutes
after the cordon, 18 runs queued.

There is no GitHub call that fixes this. The repository-scope runner API has no
pause, disable or quiesce; runner groups are org/enterprise-only and these
agents register at repo scope; label-stripping rests on actions/runner#4225,
where the scheduler keeps assigning on the old label set while the UI shows the
new one. A deadline that forces the cordon is worse: the DELETE still returns
422, and escalating to a kill drops a running job that GitHub does not requeue.

So the second half is **local**, and this module has shipped the primitive
since #278.

| | |
|---|---|
| **Controller** | on cordon, sets instance metadata `ci-cordon=1` on that host (`cordon_host()`) |
| **Host** | each slot's root loop (`ci-slot-loop@N`) reads `ci-cordon` and `ci-drain` from the metadata server before EVERY registration and after minting; a set flag means the slot is not registered again once its one job ends (#1481) |
| **Why it works** | every registration is just-in-time and good for ONE job; a slot that is not re-registered has no runner to be assigned work, and it leaves the repository's runner list without anything being stopped |
| **Terminating condition** | the controller's next tick reads `busy=0` → `retire:stale-template` → `drain_host`, and all five gates above still apply |

The wait is now one **job** long instead of however long it takes a poll to
catch an idle instant. Three properties are part of the contract:

* **Only when provably idle.** The stop is gated on the same
  `pgrep -f 'Runner\.Worker'` the sweep already makes. A slot with a live worker
  is left completely alone; the next sweep finds it idle thirty seconds later.
* **The flag read fails OPEN.** An unreachable metadata server reads as *not*
  cordoned. The other direction would stop every agent on every host the moment
  the endpoint blips.
* **A cordoned host does not go back into service.** Both restart paths — the
  slot sweep's post-reset restart and the pin sweep's end-of-hold restart —
  are gated on the flag. Either one un-gated hands the slot back to the
  scheduler and the host never empties.

A cordoned host is therefore short of registered slots **by design**, for the
length of the cordon. The controller excludes cordoned hosts from both sides of
`ci_slots_missing` so that a recycle working correctly does not page anybody.

Per pool via `recycle_cordon_stops_agents`, **default on for Linux pools and off
for Windows** (`null` resolves by `host_os`; set `false` to opt out). Two things
follow from where the code lives:

* The sweep is part of the **host boot script**, so a pool only gains this
  after it has built hosts from a template created by the apply that turned the
  flag on. It cannot rescue a host that is already stuck, and it reaches a pool
  one full recycle — under the old rules — after the apply.
* Linux only. Windows hosts have no slot sweep to carry the flag and livelock
  identically; tracked separately.

## Jobs lost to a reclaimed Spot host

A Spot pool (`spot = true`) can lose a host at any moment, and with it the job
that was running there. Nothing in this contract can prevent that, so the
controller re-runs the job instead of leaving a red pull request for a person
to notice (`preempt-decision.sh`, `rerun_preempted_jobs`). It re-runs only when
all of these hold:

* the job concluded `failure` with **no step that concluded `failure`**. A
  failed test has a failed step. A job whose host vanished has zero steps, or
  its running step `cancelled` by the shutdown signal;
* its `runner_name` is a slot of a host this Spot pool's MIG could have created;
* that host is **gone**: not in the MIG's instance list, or listed but
  cold-started after the job began. A MIG recreates a deleted instance under the
  same name. A host still `RUNNING` on the same boot `PREEMPT_SETTLE` (180s)
  after the job ended is a real failure, and is left alone;
* GitHub, read again just before the POST, reports the run `completed`/`failure`
  on the same attempt, and `run_attempt` is below `PREEMPT_RERUN_CAP` (3).

It posts `rerun-failed-jobs`, so the passed jobs are kept. A host-pinned run
gets a full `rerun`, as in the pinned-run rule. The candidates come from the
job lists the outcome sweep already fetches. The only new calls are one run
read before each POST, and one job-list read per attempt the controller itself
re-ran. The state directory records each run (`preempt-<run_id>`). GitHub's
attempt number is the cap, so a restart cannot double-fire.

An operator sees an INFO `preempted-job-rerun` event for each re-run, and a
WARNING `preempted-job-not-rerun` when a lost job is not re-run: cap reached,
re-run refused, or the host's fate unreadable within `PREEMPT_MAX_WAIT`. The
`ci_preempted_reruns` metric counts both (`outcome` = `rerun` / `declined`).

Limits:

* A controller replaced or freshly booted seeds its outcome sweep and does not
  look back, so a run that failed before it booted is not re-run.
* The outcome sweep reads only the 50 newest completed runs, every 300s.
* A genuine failure with no failed step, whose host the pool scales in before
  the run completes, would read as lost. The cap bounds it to two extra
  attempts.

## A blind controller drains nothing: keep the GitHub quota (2026-12-07)

Every repository controller on a box shares one GitHub App installation, and so
one hourly quota, with the runner hosts' own per-job calls. When that quota hits
0, every runner list answers 403, every host reads `reg=unknown`, and no pool
drains or consolidates anything until the hourly reset. The demand read is blind
too, so `ci_demand` and `ci_slots_busy` publish 0: an exhausted hour looks like
an idle fleet that refuses to shrink. On 2026-12-07 one fleet spent 17-25 minutes of
every busy hour like that, holding 36-40 hosts.

The tell is the controller journal (`GitHub runner list unavailable this tick
(status=403 ...)`) or `ci_github_rate_remaining` at 0, never the drain metrics.
The guard is `idle_poll_seconds`: a repository with no host and no job ticks
every 90 seconds rather than every 20, and every 150 while the quota is below a
tenth. A repository with a host or demand keeps `poll_interval_seconds`.

## Changing this contract

* A new call that deletes, resizes, abandons or rolls a host is a change to the
  contract. Say so in the pull request.
* A gate may be added. A gate may not be made to fail open — including "just
  for the degraded case", which is how gate 5 acquired the behaviour above.
* Every gate is exercised by a self-test that can fail:
  `scripts/ci/drain-decision.selftest.sh` for the pure rule,
  `scripts/ci/controller-scope.selftest.sh` for the I/O gates. A rule that
  cannot be tested is a rule that ships wrong.

## Known, and deliberately not fixed here

The drain arm of the controller's host loop has **no per-tick cap**, unlike the
recycle arm's `RECYCLE_MAX_UNAVAILABLE`. That is what turned one bad read into
a four-host wave rather than a one-host mistake. With gate 1 in place a
fleet-uniform false `absent` is no longer reachable, so a cap is defence in
depth rather than a fix, and it needs a variable and its plumbing. Tracked
separately.
