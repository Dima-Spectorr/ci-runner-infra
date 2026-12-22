# ci-runner-cache-warmer

The half of the caching layer that **writes**. One scheduled Cloud Build that
builds your default branch and publishes what it produced, into the two prefixes
every host in the pool already reads:

| prefix | what lands there | who reads it |
|---|---|---|
| `cache/<pool>/` | the dependency snapshot (`~/.npm`, `~/go/pkg/mod`, `~/.m2`, …) | a host, once, at boot |
| `turbo/<owner>/<repo>/` | turbo's finished task artifacts, one object per hash | the host's cache server, per task |

A repository configures nothing for either. That is the whole point of the
module, and it is not a convenience argument — see *Why this is fleet-side*.

## Using it

Next to the pool, once per repository:

```hcl
module "ci_cache_warmer" {
  source = "git::https://github.com/<owner>/ci-runner-infra.git//modules/ci-runner-cache-warmer?ref=v5.202.0"

  project_id   = var.project_id
  region       = var.region
  pool_name    = "ci-runner-host-myrepo"      # the SAME name the pool has
  account_id   = "ci-runner-myrepo"           # `-warm` and `-fire` are appended
  cache_bucket = module.ci_cache.bucket_name
  github_owner = "my-org"
  github_repo  = "myrepo"

  # No alert_notification_channels: CI alert email is off fleet-wide (#1594).
  # Omitted (or `[]`) means no alert policy at all; set it only with the
  # owner's explicit consent.

  # 2nd-generation projects only; omit on a project using gen1 triggers.
  github_connection = var.cloudbuild_github_connection
}
```

Those six values, a bucket and an optional alert recipient are the whole configuration, and every one of
them is a fact the root already knows. **Nothing here describes the repository's
build**, and that is deliberate: the warm reads the repository.

| what | how it is decided |
|---|---|
| package manager | the lockfile — `pnpm-lock.yaml`, `yarn.lock`, `package-lock.json`, else a bare `package.json`. `corepack` is enabled for the first two, so the version the repository pins is the version that installs. |
| the install | that manager's frozen-lockfile install, **without lifecycle scripts** for the snapshot, **with** them for the build step (see below) |
| which tasks | the repository's root `turbo.json`, by default (`turbo_tasks` unset). Every declared task (turbo 2 `tasks`, or turbo 1 `pipeline`; a `pkg#task` key counts as `task`) except: `cache: false` (never published), `persistent: true` (a watcher that never exits), and names matching `turbo_tasks_exclude`, `["test*", "e2e*", "deploy*", "release*", "publish*", "*migrate*", "clean*"]` by default (a deploy, release, publish, migrate or clean task must never run with the warmer's credentials; a test task needing a database or browser fails every warm and is never cached). The build log prints both lists with a reason per exclusion. A `turbo.json` that is missing, does not parse, or leaves nothing fails the build loudly; it never falls back to `build`. Set `turbo_tasks` to override all of this, e.g. `["build", "typecheck", "lint"]`. |
| where turbo writes | the module passes `--cache-dir` itself, from `turbo_cache_dir`, so it cannot drift from where the publishing step looks — a repository whose own CI builds with `--cache-dir=.turbo` still overrides nothing |

What the derivation cannot see, so needs an explicit `turbo_tasks`: a task
declared only in a package-level `turbo.json` (`extends: ["//"]`), and anything a
pull-request job runs outside turbo. An explicit `turbo_tasks` also ignores
`turbo_tasks_exclude`. A task the warm does not run is never published, so the job
that runs it is cold on every pull request.

The rest of the defaults: nightly at 04:00 UTC (a faster cadence is recommended —
see [Cadence](#cadence)), `node:22`, `E2_HIGHCPU_8`, a
one-hour timeout. `build_command = "true"` gives you the dependency snapshot and
no build artifacts, which is the right setting for a repository with no turbo
pipeline.

The default build runs `turbo run <tasks> --continue=dependencies-successful`,
so one failed task does not cancel the tasks queued behind it, while a task whose
dependency failed is skipped rather than cached as a pass. If the repository's own CI raises
node's heap for these tasks, set `build_node_max_old_space_mb` to the same value
and size `machine_type` to fit. Node sizes its default heap from system RAM, and
warm `f69cde75` (2026-10-02) lost a bundle to exit 134 on `E2_HIGHCPU_8`.
Turbo runs 10 tasks at once unless `turbo_concurrency` says otherwise, and the
slot share the step publishes (`CI_SLOT_VCPUS`) is divided by the same number.
Set it so each task gets the memory it gets on a runner slot: IntegrateIT's
admin-api lint ran out of worker heap on `E2_HIGHCPU_32` beside nine other
tasks, on every warm from 2026-11-26, and passes on a 16 GB slot running 4.

When the list has a `build` task, it runs **first and alone**, at twice
`turbo_concurrency` (up to 4, never below `turbo_concurrency`), and then the
whole list runs at `turbo_concurrency` and replays those builds. A build that
fails in the first pass, for example killed for memory, is run again by the
second, and only the second decides whether the build failed (#1954).

`prepare_command` and `build_command` are still there, and the honest advice is
not to use them. A command written here is a claim in a Terraform root about a
repository that can change package managers without telling it, and a stale
claim does not fail the apply — it fails inside a nightly build, or succeeds
having installed nothing. Both read from the outside as a cache that is merely
cold. Override only for a repository whose build genuinely is not
`turbo run <tasks>`, and expect to revisit it.

**Every install gets one retry, fifteen seconds apart.** The warm fires
unattended at 04:00, the fleet's hosts share one egress IP, and the next fire is
twenty-four hours away — so a transfer reset in the middle of a download is not a
build that failed, it is a day of cold host caches with nothing red to point at.
Build `2ee657b0` (2026-09-01) died exactly that way, on corepack fetching
`pnpm-9.15.0.tgz`. One retry, not a loop: a reset clears at once or does not
clear at all, and a build that keeps trying a dead network holds a host slot
while it does it. A second failure is a real one and reads as one.

**The build step installs twice, on purpose.** The publishing script stages the
package stores under `mktemp -d`, and only `/workspace` survives between Cloud
Build steps. With npm that is invisible; pnpm's `node_modules` is a tree of links
into that store, so the build step would otherwise open a workspace whose every
dependency dangles, fail, and leave the turbo prefix empty without saying so. The
second install is also the one allowed to run lifecycle scripts — it exists to
run the repository's build, which is that repository's code by definition,
whereas the snapshot it does not touch is unpacked as root on every host.

**The publishing wrapper installs `libcap2-bin` (or, on Alpine, `libcap-getcap`)
if the image has no `getcap`.** The publisher refuses to build a snapshot it cannot scan for file
capabilities, and a host refuses to unpack one — on both sides a missing `getcap`
is a refusal, not a skip. `node:22` ships without it, so before this was carried
over from the workflow the module replaced, the warm installed the repository's
entire dependency tree and then died on that check. The install is best effort:
if it fails, the publisher's own check fires one line later and names the
package.

**It also passes the repository's credential-scan allowlist**, the other thing
the replaced workflow did in both of its jobs. The publisher refuses a staged
tree holding what looks like an embedded credential, and dependency trees
legitimately hold such files — a package's PEM test fixture, a README quoting
`https://user:pass@host`. The way past is a named, commented digest in an
allowlist file, never a widened rule, and for a `url-embedded-basic-auth` hit
the *file* is the only route: the bare-hex `CACHE_SCAN_ALLOW_DIGESTS` will not
excuse that class. `cache_scan_allow_file` defaults to `null`, which uses
`.github/cache-scan-allow.txt` if the checkout has one — so a repository that
keeps its allowlist where everyone else does configures nothing. Name a path
and it must exist: an allowlist that is not there excuses nothing and reads
exactly like one that worked. Set `""` to turn the lookup off — which is a
different statement from the default, and the one to use for a repository that
must never excuse anything, so that a file appearing at the conventional path
later does not quietly start being honoured.

Run the first warm by hand rather than waiting for 04:00 — until one completes,
both caches are empty, which is a supported state and looks exactly like a warm
that is failing:

```bash
gcloud builds triggers run <trigger-name> --branch=main --region=<region> --project=<project>
```

## Why this is fleet-side, and not a workflow in your repository

Because the identity that writes cache content must never be one that runs
pull-request code, and it must never be one a repository can hold.

A turbo artifact is a tarball the next build unpacks into its output tree and
reports as its own result. A dependency snapshot is unpacked **as root** on every
host in the pool. Both are inputs to other people's builds, so whoever may write
them decides what those builds run. Publishing therefore happens in one place,
from one branch, under one account attached to no VM.

The previous answer to this was `ci-runner-cache-publisher`: workload-identity
federation, an OIDC provider mapping `attribute.job_workflow_ref`, a workflow
file in the consuming repository, and a schedule there too. It was correct and it
was four things a repository had to get right, one of which (the provider's
attribute mapping) the module could not check. This module needs none of them —
Cloud Build runs in the project that owns the bucket, so the account is local and
there is no federation to misconfigure.

### What it can do, stated plainly

Cloud Build cannot scope a *step's* identity: every step in the build can reach
the metadata server, so the step that runs `npm ci` can mint the warmer's token.
That is why the grants are what they are, and why they are worth reading:

* `objectCreator` on `turbo/<owner>/<repo>/` and on `cache/<pool>/` — create,
  **not** delete. Overwriting a live GCS object requires a delete, so published
  cache content is write-once by IAM rather than by convention. That is also
  what keeps the bucket's age bound meaningful: the bound is per generation, and
  an object replaced in place is a generation aged zero.
* `objectAdmin` on exactly one object, `cache/<pool>/current`, the pointer — with
  `resource.name ==`, never a prefix. A prefix condition there hands back the
  delete authority the split just removed.
* `roles/logging.logWriter` on the project, because a build naming its own
  service account must write its own logs.

Nothing else — and in particular **not** the right to start a build. Firing a
Cloud Build trigger cannot be scoped to one trigger, so the account allowed to
fire the warm is allowed to fire every trigger in the project, `ci-runner-apply-
trigger` included. That grant goes to a second account, `<account_id>-fire`,
which runs no code and is never presented by anything inside the build. Override
it with `scheduler_service_account` if the project already has an account for
this; it must live in the same project, which the module checks.

Nothing in any other pool's prefix or any other repository's.
The residual is that a compromised dependency in your default branch could
publish cache content — which is a dependency that is already installed on every
host in the pool, and would already be running there.

The detected install for the **snapshot** runs no lifecycle scripts, for the same
reason. The build step's install does — it is there to run the repository's build
and cannot avoid running its code — but nothing that step installs goes into the
archive a host unpacks as root. A repository that needs lifecycle scripts inside
the snapshot itself overrides `prepare_command`, where the decision is visible in
a plan.

### Two phases

The step that installs and builds does **not** upload. It writes the archive to
`/workspace`, and two other steps in a different image publish it. This does not
change what a compromised install *could* do — see above — but it keeps the
publishing steps small enough to read, and it is the same shape the workflow it
replaces used, for the same reason.

Step 3 also refuses to publish what the host-side server would refuse to serve:
a name that is not a hash, an artifact over `max_artifact_bytes`, or a prefix
missing its trailing slash. Publishing those costs storage and answers no read.
It also refuses an artifact that is not a complete zstd frame (magic bytes always,
`zstd -t` when the image has or can install zstd): a truncated `.tar.zst` is
write-once and every pull request would unpack it.

### Incremental: the build reads the pool before it builds

The build step starts the host pool's own read-only cache server
(`modules/ci-runner-host-pool/scripts/turbo-cache-server.py` — the same file,
staged and digest-checked, never a copy) on `127.0.0.1` and points turbo at it
with `TURBO_API`/`TURBO_TOKEN`/`TURBO_TEAM`. Turbo replays every task whose hash
is already in `turbo/<owner>/<repo>/` and rebuilds only what changed. Measured
before this (build 6e721cc4): 0 of 956 tasks cached, ~12 minutes of build and
~16 minutes of publish, every run.

Trust: what the warm reads back is exactly what a pull request on a pool host
reads — same server, same prefix, same read-only token — so a replayed artifact
is no less trustworthy than a PR's hit, and it is not re-published.

No python3 (and none installable), or a server that does not answer its status
probe, is a logged **cold** build — every task rebuilt and published, as before —
never a failed one. The log line `[warm] read-only cache: N artifacts replayed
from the store, M fetch errors` reports what was read.

Step 3 skips every hash the server served without asking the bucket, checks the
rest with one metadata GET each and uploads with `ifGenerationMatch=0`, **16 at a
time** (bounded with `wait -n`), instead of one `gcloud storage objects describe`
per artifact in sequence.

### Published while the build runs, not after it

`publish-turbo` has `wait_for = ["dependencies"]`, the same step the build waits
for, so it runs **beside** the build: every 5 seconds it offers each artifact turbo
has finished (its `<hash>-meta.json` sidecar exists — turbo writes it after the
archive is complete) and defers, rather than refuses, one that does not yet pass
the zstd check. The build step creates `build.done` on exit, whatever its outcome
(stage-scripts removes any copy the checkout brought); the publisher then makes one
final pass over everything left and ends. Measured before this (2026-10-11): a
commit to a foundational package re-hashed ~800 tasks, the warm ran 20 minutes and
published every artifact at its end, after typecheck and lint, so pull requests in
that window rebuilt ~200 of ~240 `build` tasks whose hashes the warm already had.
Now a `build` artifact is in the pool seconds after its task ends. The summary line
reports `first-published-at=` and `finished-at=` in seconds from the step's start.

### A refused snapshot keeps the turbo warm, and still turns red

`dependencies` is `allow_failure = true`, so a snapshot the credential scan
refuses no longer stops the build and the turbo publish. The warm still ends
**ERROR** and the alert still fires: the install phase writes the archive only
after its scan passes, stage-scripts deletes any archive the checkout brought,
and `publish-snapshot` (not allowed to fail) dies on a missing archive. The
self-test holds those together.

### The git seed and the action archives (#1930)

From the release carrying #1930, the `dependencies` step ships the same two layers the workflow
publisher does: `action-archives/` whenever the checkout has a `.github`
directory, and `git-seed/` once it has **unshallowed** the checkout (Cloud
Build fetches the source at depth 1; a seed needs full history, #1876). The
unshallow fetches `https://github.com/<owner>/<repo>.git` with no credential
prompt and a 900 s bound. A private repository needs a credential the build does
not hold, so for one the `carry-seed` step first takes the seed out of the pool's
current snapshot and the new snapshot ships that one (#1954), unless another
publisher replaced it meanwhile: then the pointer stays and the warm ends green. A carried seed is
never refreshed, and a host refuses one older than 14 days: keep a publisher with
a full checkout running for a private repository. With no seed to carry, the
snapshot ships without `git-seed/` and the log says so.

Before it the warmer shipped neither, and every warm replaced a pool's
seeded snapshot with an unseeded one. Measured 2026-12-21 on one pool: every
host boot for five days reported both `absent`, and every job fetched the whole
repository and every action through the estate egress path.

`publish-cache-snapshot.sh` now records the layers a snapshot carries
(`ci-cache-layers` object metadata) and **refuses to move the pointer from a
snapshot that carries a layer to one that does not** (`layers: refusing to
replace …`). So a warmer that can neither build nor carry a seed never takes one
away; its build goes red instead, while a pool that never had one publishes as
before.
There is no setting that waives it: to stop shipping a layer on purpose, delete
`cache/<pool>/current` once. The fleet alert `CI runners / git seed or action
archives gone from a pool that had them` covers the host side.

### Cadence

Because a warm with nothing changed is now a replay plus a few metadata reads,
it can run far more often than nightly. Recommended: `schedule = "*/15 * * * *"`
(or hourly, `"0 * * * *"`) so `main`'s newest hashes are in the pool within
minutes of a merge. The scheduler does not retry a missed fire.

### One warm at a time

At most one warm runs per pool and repository, whatever commit each one is for.
Measured on IntegrateIT (issue #33507, 2026-11-14): with a 15-minute schedule
and warms taking 15–43 minutes, up to 3 ran at once and held Cloud Build
capacity while deploy builds in the same project sat QUEUED until their queue
TTL expired. An hourly schedule alone does not prevent it — a warm delayed in
the queue still overlaps the next fire.

The `claim` step takes a lease that names no commit,
`turbo/<owner>/<repo>/warm-claims/inflight-<window>-<n>` (window = time ÷
`build_timeout`), with `ifGenerationMatch=0`. Before taking one it reads the
previous and current window's leases; any lease without a `-done` twin and
younger than `build_timeout` is a running warm, and this warm skips install,
build and publish and exits 0. After taking one it reads again across the
window boundary and yields to any live lease created first, so two warms that
raced still leave exactly one building. `mark-warmed` releases the lease by
writing its `-done` twin — also when the build failed, since the build step
swallows its own failure. A warm that crashed or timed out leaves its lease,
which stops counting after `build_timeout`.

The lease is built from what the warmer identity already holds — create
(`ifGenerationMatch=0`) and read under its turbo prefix, no delete, overwrite or
list — so it widens no grant. Every unexpected answer (no token, an unreadable
lease, an HTTP status it does not expect) is logged and the warm runs: it fails
open to warming. The per-commit `-done` check is unchanged — a commit already
warmed in the current 12-hour slot is skipped too.

## Migrating off `ci-runner-cache-publisher`

For a repository already publishing snapshots by workflow:

1. Add this module. Run one warm by hand and confirm `cache/<pool>/current`
   moved and `turbo/<owner>/<repo>/` filled. If the workflow shipped a git seed
   or action archives, also confirm the warm's log says `layers carried:
   git-seed action-archives` — otherwise the layer ratchet refuses its publish,
   and deleting the workflow leaves the pool with a seed that only ages. For a
   private repository the warmer only carries the seed: keep the workflow.
2. Delete the scheduled workflow from your repository.
3. Remove the `ci-runner-cache-publisher` module. Its account, its grants and its
   federation binding go with it — that is the point of removing it, and leaving
   it applied leaves an identity a workflow file can still assume.

The snapshot format is identical because both run the same script: this module
reads `scripts/ci/publish-cache-snapshot.sh` out of the repository root rather
than carrying a copy, so a host cannot start refusing hydrates because two
copies of the archive rules drifted. `scripts/ci/cache-warmer.selftest.sh` pins
that reference.

## Gen1 and gen2

`github_connection` is a read of what the project already has, not a preference.
The two are separate APIs and a trigger built against the generation a project
does *not* use is created without complaint and never fires. If another module
(`ci-runner-apply-trigger`, typically) already registered this repository under
the same connection, pass its id as `github_repository` — registering the same
remote twice is `ALREADY_EXISTS`, not a no-op.

Known gate: only some projects in this fleet have a Cloud Build GitHub
connection at all. Where there is none, this module is applied and inert until an
operator links one.

## Failure is silent, by construction

There is no run for a repository to watch and no check that turns red. A warmer
that publishes to the wrong prefix, publishes nothing, or is never fired all
present as "the cache is cold" — the same observable as a fleet that never had
one. That is why `scripts/ci/cache-warmer.selftest.sh` asserts the structure
(the prefixes, the write-once grants, the pointer condition, the schedule and
the account allowed to fire it) with a mutation proof behind each one, and why
`schedule` has no "off" value: use `disabled`, which at least shows up in a plan.

### The warmer's own alert

The structure can be right and the build can still fail every night: measured
2026-10-10, one consumer's warm ended in `ERROR` on at least eight consecutive
nights and nobody was told. The fleet's stale-cache policy lives in the POOL's
project and is installed by that project's apply trigger, which had never run
there. So the module can create its own alarm, in its own project, in the same
apply as the trigger (`alert.tf`), when `alert_notification_channels` names at
least one channel:

- a log-based metric `<trigger name>-outcome`, counting each build's final MAIN
  log line (`DONE` on success, `ERROR` on failure) by `outcome`;
- one alert policy, `CI cache warmer / <trigger name> failing or stale`, with two
  conditions:
  - **failed**: any outcome other than `DONE` in the last hour;
  - **stale**: no `DONE` within `alert_stale_after_hours` (36 by default).

**The stale condition is the guarantee, not the failed one.** A build refused at
fire time writes no log line at all, a schedule that stopped firing writes
nothing, and what a timed-out build logs is deliberately not assumed. Absence of
success catches every one of them; the failed condition only gets there sooner
when the build did log. Directly after the first apply the stale condition fires
until the first warm succeeds, so fire the trigger once by hand (`trigger_id`
output). With `disabled = true` the policy is created disabled.

`alert_notification_channels` is **optional since v5.149.0** and defaults to
`[]`. An empty list creates neither the policy nor the metric (the metric feeds
the policy and nothing else); a failing warm then shows only as a cold pool. Each
channel named must be `projects/<project>/notificationChannels/<id>` in this
module's project. Why opt-in: on 2026-10-14 the policy's e-mails flooded the
owner, who deleted it by hand, and a required input meant the next apply would
recreate it. A root that drops its channels plans a delete of both resources (a
policy already deleted by hand is dropped by the refresh); a root that keeps them
sees no change, because `alert.tf` carries `moved` blocks to the `[0]` index.

**With channels named, the applying identity needs two more permissions** than before, in this
module's project: `logging.logMetrics.create/get/update/delete` (a custom role
holding only these — not `roles/logging.configWriter`, which also lets its
holder create sinks and exclusions, i.e. export or drop the build logs) and `monitoring.alertPolicies.create/update/delete`
(`roles/monitoring.alertPolicyEditor`), plus read on the notification channels
it names (`roles/monitoring.notificationChannelViewer`). The plan also refuses
a channel that is not in this module's project. Without them the apply
fails at this module; it does not silently skip the alarm.

### Three refusals that all happen at FIRE time, and the last one says nothing

Every one of these applies green and breaks a build nobody is watching. All
three are fixed in the module and asserted by the self-test; they are written
down because each one, seen live, looks like a cold cache rather than a bug.

| symptom | cause | fixed in |
|---|---|---|
| `invalid value for 'build.substitutions': key in the template "…" is not a valid built-in substitution` | Cloud Build reads `$X` in any config string as a substitution, and the module pastes shell in whole. `$$` escapes it — **not** `substitution_option = "ALLOW_LOOSE"`, which resolves the unmatched keys to empty strings and runs the script with every variable erased. | v5.40.0 |
| `invalid build: invalid .steps field: build step 0 arg 1 too long (max: 10000)` | A step *argument* caps at 10,000 characters. The `script` field has no such cap and honours the file's own shebang; `entrypoint` beside `script` is an error. | v5.41.0 |
| **nothing at all** — a build id, `FETCHSOURCE` and `SETUPBUILD` done, every step `QUEUED`, no `BUILD` phase, no log, no error, until the queue TTL expires an hour later | A build message past roughly **128 KiB** is accepted and then never scheduled. Measured by bisection in one region of this fleet: 125 KB reached `BUILD` in two seconds, 140 KB never reached it; machine type, service account, step images and regional capacity make no difference. The module used to inline the 91 KB publishing script into two steps — a 199 KB config, so **no warm ever ran**. | v5.45.0 |

The last one is why the scripts are handed to the build **once**, gzipped, by a
`stage-scripts` step that unpacks them into `/workspace` — about 55 KB instead of
199 KB — and why the trigger carries a precondition that fails the *apply* if
that total climbs back toward the cliff. Add a script to this module by putting
it through the staging step, never by inlining it into the step that runs it.
