# Putting a repository on the shared CI fleet

Everything a new consumer needs, in the order it has to happen. Written because
the answer previously lived only in six already-onboarded roots — readable, but
only if you already knew which one was current.

Budget roughly an hour, most of it waiting on a first `terraform apply`.

## What you get

A per-repository pool of **warm hosts**: persistent VMs booted from the shared
golden image, each running `slots_per_host` runner agents, each agent with its
own Linux user and its own rootless Docker daemon. Jobs run on a host that is
already booted, already has the toolchain, and already has a warm cache. The
pool scales to **zero** when the repository is idle — the only always-on cost is
one `e2-micro` controller.

Concurrency is `max_hosts × slots_per_host`, **not** `max_hosts`. Two hosts of
four slots serve eight concurrent jobs.

Or set `max_hosts = null` and pick no number at all: the controller derives the
ceiling every tick from the region's quota (the binding one of the machine
family's CPU quota, `INSTANCES` and the disk quota, divided by what one host
uses) and the pool grows with demand up to it, still draining to `min_hosts`
when idle. `ci_pool_ceiling_hosts{source=quota:<METRIC>}` says which quota
stopped it. See the README's recycle section for the mechanics.

The same module also serves **Windows** hosts (`host_os = "windows"`), warm and
scaling to zero like these — but with a different isolation model and a security
posture you opt into knowingly. Read [Windows](#windows) before you declare one.

## Before you start

1. **The GitHub App is installed on the repository.** The fleet authenticates as
   one App, not as a PAT. You need its **app id** and the **installation id**
   for the account that owns the repo — both non-secret. The private key is not
   in any repository or state file; see step 3.

   **Its permissions, who can grant each one, and how to tell whether a grant
   actually landed are all in
   [`github-app-permissions.md`](github-app-permissions.md)** — read it before
   the first apply, not after the first silent failure. Every permission on
   that list fails quietly, and a permission added to the App but not yet
   accepted by the installation behaves exactly like one that was never
   granted. Two entries are called out here because they are the ones an
   onboarding reader is most likely to be missing:

   Its installation needs **`checks: read`** in addition to the permissions the
   runners themselves use. Nothing about job execution depends on it — without
   it the pool scales, registers and runs jobs exactly as it does with it. The
   one thing it buys is the merge-queue parking detector below: the controller
   reads each open pull request's check runs to decide whether a pull request
   the queue will never admit is nevertheless finished and green. Missing the
   permission does not fail an apply or a job, and `ci_prs_green_and_unqueued`
   then publishes an unbroken zero — which is exactly what a repository with
   nothing parked publishes. So the controller says so in its own right:
   `ci_parked_sweep_denied` goes non-zero, the log line reads `parked sweep:
   DENIED`, and the `parkeddenied` alert fires after 30 minutes. If you see
   either, grant the permission on the App **and accept it on the installation**
   — a permission added to an App stays pending until the installation approves
   it, and a pending permission behaves exactly like one that was never
   granted.

   It once needed **`Contents: read`** as well, for a merge-queue pool sized
   from the repository's own `.mergify.yml`. **Do not grant it.** Mergify is
   gone fleet-wide (#434), the derivation was deleted with it, and that call was
   the only thing in the control plane that read a repository's files. If an
   existing App still holds it, revoke it.
2. **A GCP project, a VPC and a subnet** in the region the pool will run in.
   Hosts get no external IP: egress must already work from that subnet (in the
   MOT projects it is the peering to `mot-lz-vpc` through the central firewall —
   **do not add a Cloud NAT**, it would bypass that firewall).
3. **Terraform ≥ 1.5**, and credentials for the project. Never mutate the
   ambient `GOOGLE_APPLICATION_CREDENTIALS`: it is shared. Point Terraform at a
   different identity process-locally, for the one command.

## 1. Create the Terraform root

One root per repository, with its own state. Convention is
`infra/terraform/ci-runners/` (some repos use
`customer/<customer>/terraform/ci-runner-hosts/` — either is fine, keep it
separate from the application's root so the pool can be replaced independently).

Copy `main.tf` from any current consumer — the shape is identical everywhere —
or start from this minimum:

```hcl
module "ci_runner_network" {
  source = "git::https://github.com/Dima-Spectorr/ci-runner-infra.git//modules/ci-runner-network?ref=v5.185.2"

  project_id         = var.project_id
  network            = var.network
  name_prefix        = var.pool_name
  runner_network_tag = "${var.pool_name}-host"
}

module "ci_runner_identity" {
  source = "git::https://github.com/Dima-Spectorr/ci-runner-infra.git//modules/ci-runner-identity?ref=v5.185.2"

  project_id        = var.project_id
  name              = var.pool_name
  account_id        = var.runner_account_id   # <= 26 chars; the module suffixes it
  app_key_secret_id = var.app_key_secret_id
}

module "ci_runner_pool" {
  source = "git::https://github.com/Dima-Spectorr/ci-runner-infra.git//modules/ci-runner-host-pool?ref=v5.185.2"

  project_id = var.project_id
  region     = var.region
  name       = var.pool_name

  github_owner = var.github_owner
  github_repo  = var.github_repo

  github_app_id                 = var.github_app_id
  github_app_installation_id    = var.github_installation_id
  github_app_private_key_secret = module.ci_runner_identity.app_key_secret_name

  # Three identities, deliberately. The HOST account can read the App key; the
  # CONTROLLER account can delete instances (that is what scale-in is); the JOB
  # account is what pull-request code gets, and starts with nothing. The module
  # rejects any two of them being the same account — see "Isolation rules" in
  # the README for why that is a hard failure and not a warning.
  service_account_email            = module.ci_runner_identity.service_account_email
  controller_service_account_email = module.ci_runner_identity.controller_service_account_email
  job_service_account_email        = module.ci_runner_identity.job_service_account_email

  network      = var.network
  subnetwork   = var.subnet_self_link
  network_tags = [module.ci_runner_network.runner_network_tag]

  image          = var.host_image        # e.g. ci-runner-host-v3-12-0
  machine_type   = var.host_machine_type
  slots_per_host = var.slots_per_host

  runner_labels = var.runner_labels
  min_hosts     = 0
  max_hosts     = var.max_hosts

  # How many hosts may be mid-recycle at once when an apply changes the
  # instance template. 0 — the default — means a busy pool NEVER adopts a new
  # template, because the only other thing that replaces a host is the idle
  # timeout and a pool with work does not go idle. Set it to 1 unless you have a
  # reason not to; see "Getting a new template onto a busy host" in the README
  # for the two-phase cordon/retire and why no running job is ever interrupted.
  recycle_max_unavailable = 1
}
```

`module.ci_runner_network` (IAP ingress to the image builder only, health-check ingress, narrowed egress, an
explicit deny-all, and database egress to private addresses only) is per
*project*, not per pool. Instantiate it once; if the project already runs a pool,
reuse the existing tag instead of declaring a second copy.

Its `database_egress_ports` default is the common set — SQL Server, Oracle,
MySQL, PostgreSQL, Redis, Cassandra, MongoDB — and not any one repository's
port, because the failure it prevents is invisible: the egress allow is narrowed
to 443 and DNS, so an integration test whose port is missing does not get a
refusal, it gets a client that hangs until the job times out. The destination is
what keeps it safe (`database_egress_ranges`, RFC1918 only), so adding a port is
routine and widening the ranges is not. A project whose runners must reach no
database at all sets `database_egress_ports = []` and no rule is created.

### If the project has a cache-snapshot bucket

A host boots with the cache its image baked, which ages with the image. If the
project runs `ci-runner-cache-bucket` (once per project, like the network), point
the pool at it and a booting host hydrates from this pool's current snapshot
instead:

```hcl
  cache_snapshot_bucket = module.ci_cache.bucket_name
```

That is the whole change. The module then grants this pool's HOST account
`roles/storage.objectViewer` **conditioned on `cache/<pool>/`** — read only, this
pool only. Nothing on a host ever writes there.

Publishing is a **different identity**, and it is not yours: add
`ci-runner-cache-warmer` next to the pool and it produces the snapshot for you,
nightly, from your default branch.

```hcl
module "ci_cache_warmer" {
  source = "git::https://github.com/Dima-Spectorr/ci-runner-infra.git//modules/ci-runner-cache-warmer?ref=v5.185.2"

  project_id   = var.project_id
  region       = var.region
  pool_name    = "ci-runner-host-myrepo"   # the SAME pool name
  account_id   = "ci-runner-myrepo"
  cache_bucket = module.ci_cache.bucket_name
  github_owner = "<org>"
  github_repo  = "<repo>"

  # No alert_notification_channels: CI alert email is off fleet-wide (#1594).
  # Set it only with the owner's explicit consent.

  github_connection = var.cloudbuild_github_connection # gen2 projects only
}
```

**Nothing there describes your build, and nothing should.** The warm reads your
lockfile — pnpm, yarn, npm, in that order — installs the way that manager
installs, and runs `turbo run build` with a `--cache-dir` it passes itself. A
repository that builds with pnpm and `--cache-dir=.turbo` sets none of it. The
`prepare_command` / `build_command` inputs exist for a build that genuinely is
not that, and a command written into a Terraform root is a claim about a
repository that can change package managers without telling the root — stale, it
does not fail the apply, it fails at 04:00 into a log nobody reads.

That is a Cloud Build in *this project*, so there is no federation, no OIDC
provider to map, no credential in your repository and no workflow file to keep.
The account it runs as is attached to no VM, may create objects under this pool's
prefix and may not overwrite them — `storage.objects.delete` is absent, which is
what keeps the bucket's age bound real — and may replace exactly one object, the
`current` pointer.

Run one by hand rather than waiting for 04:00:
`gcloud builds triggers run <name> --branch=main --region=<region>`. Until a warm
completes, a pool configured this way finds no snapshot and runs on the baked
cache — a supported state, not a misconfiguration.

`modules/ci-runner-cache-warmer/README.md` has the rest, including what to do if
you already publish snapshots from a workflow of your own: that path
(`ci-runner-cache-publisher` plus `docs/publishing-a-cache-snapshot.md`) still
works and is now the fallback, for a repository whose build genuinely cannot run
in Cloud Build.

Three bounds have defaults worth leaving alone unless you have a measurement:
`cache_snapshot_max_age_hours` (168) is a security control and must stay at or
below the bucket's own `snapshot_max_age_days × 24`;
`cache_hydrate_budget_seconds` (60) is the entire time a host will spend on this
before giving up and registering anyway; `cache_snapshot_max_bytes` (4 GiB)
refuses a snapshot too large to unpack safely. Every failure inside that budget
is a log line and a cold first job, never a host that does not come up.

### The remote build cache, which you configure by not configuring it

A dependency cache saves downloading; a **build** cache saves building, and it
does it *across* pull requests — where a path filter only ever helps inside one.
On a monorepo that is the largest remaining term in a run (see
`ci-optimization-catalog.md` 4.4).

If your pool has `cache_snapshot_bucket`, you already have it. The host runs a
Turborepo remote cache server and sets `TURBO_API`, `TURBO_TOKEN` and
`TURBO_TEAM` for every slot, so `turbo` finds it with **no workflow change, no
bucket of your own, no token to rotate and no `gcloud` call in your build**.
Artifacts live under `turbo/<owner>/<repo>/` in the same bucket, so two pools
serving one repository share hits and two repositories share nothing.

That default is deliberate and it is the point of the layer. The one repository
in this fleet that wired a build cache into its own workflows ran it **stone cold
for weeks** while every run stayed green: a hand-wired cache fails as one warning
per artifact, and nobody reads two hundred of those. A capability every
repository has to assemble by hand is a capability most of them will have
subtly, invisibly wrong.

Three things worth knowing before you look for a knob:

* **Your jobs cannot write to it, and the misses you see on a new branch are
  correct.** A host runs pull-request code, and a turbo artifact is a tarball
  the next build unpacks into its output tree and reports as its own result — so
  a job that could publish one would hand every later build in the repository
  its output. Uploads are accepted and discarded, which is why your build log
  says it uploaded and a later run still misses. The store is filled from your
  **default branch**, by an identity that never runs pull-request code — the
  same `ci-runner-cache-warmer` that publishes your dependency snapshot. One
  module fills both caches; if you added it above, this one is already warm.
* **The shards of ONE run can share with each other — opt in per job with an
  OIDC token.** The trusted store only holds what the default branch built, so a
  pull request's own changed packages are rebuilt by every test shard. A job
  that presents a GitHub Actions OIDC token for the audience `ci-turbo-cache` as
  its `TURBO_TOKEN` has its uploads **stored** under
  `turbo-run/<owner>/<repo>/<run_id>-<run_attempt>/` and reads them back on a
  trusted miss — only its own run's, never another run's, never the trusted
  prefix. Everything else about the cache is unchanged.

  ```yaml
  permissions:
    id-token: write   # plus whatever the job already had
  steps:
    # Mint the token INSIDE the step that runs turbo, immediately before it —
    # never once per job and exported for later steps.
    - run: |
        TURBO_TOKEN=$(curl -fsS -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
          "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=ci-turbo-cache" | jq -r .value)
        echo "::add-mask::$TURBO_TOKEN"
        export TURBO_TOKEN
        npx turbo run test --filter=...
  ```

  **Mint a fresh token immediately before EACH step that uses it.** The host
  honours `exp` with 60 s of clock skew and nothing more, so a leaked token is
  not replayable for hours. GitHub's OIDC tokens are short-lived and turbo
  reads `TURBO_TOKEN` once, so a single step that outlives its token simply
  stops getting **stored writes** for the tail of that step — its reads of the
  trusted prefix keep working, and nothing fails. The expiry is never extended
  to cover a long step; split the step or accept the tail.

  The token is checked on the host — RS256 against GitHub's published keys,
  issuer, audience, time window, `repository` equal to the repository the pool
  serves, and `event_name` in the pool's `turbo_run_allowed_events` (default
  `pull_request`, `push`, `merge_group`, `workflow_dispatch`, `schedule`;
  `pull_request_target` and `workflow_run` can never be allowed — they run
  privileged while often executing untrusted code) — and the object name is
  built from its signed `run_id` and `run_attempt`, nothing your job sends. An
  invalid, expired, missing or not-allowed-event token is the old behaviour:
  uploads are drained and discarded with a `202`, never an error. A re-run is a new attempt and starts its own namespace. Entries are
  create-only and the bucket deletes them after two days. To prove sharing,
  `curl -H "Authorization: Bearer $TURBO_TOKEN" "$TURBO_API/v8/ci/run-stats"`
  returns your run's own `run-write-stored` / `run-hit` / `write-refused:<reason>`
  counters; the host's journal carries one `event=` line per request, tagged
  with the run.
* **Nothing about it can fail your job.** A server that does not start, a bucket
  that cannot be read, an artifact over the size bound: every one of them is a
  cache miss and a task that builds normally. The host logs the verdict.
* **`turbo_cache_bucket` exists, and you should not need it.** Unset follows
  `cache_snapshot_bucket`; `""` turns the layer off for a pool that must hydrate
  dependencies but serve no build artifacts; a name points it somewhere else.

### If your jobs run in a container from a private registry

`jobs.<id>.container` and `services:` images are pulled by the slot's own
rootless daemon, which authenticates as the **JOB** account — the same identity
the job itself gets, not the host's. The hosts install a credential helper for
their own region's Artifact Registry and the Container Registry hosts
automatically, so nothing is needed in the workflow, but the JOB account still
needs read access to the registry:

```hcl
resource "google_artifact_registry_repository_iam_member" "job_pull" {
  project    = var.project_id
  location   = var.region
  repository = var.container_repository
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${module.ci_runner_identity.job_service_account_email}"
}
```

Without it the job fails at **Initialize containers**, before any step runs, with
`Unauthenticated request ... "artifactregistry.repositories.downloadArtifacts"`.
Grant it to the JOB account and never to the host account — that one can read the
GitHub App private key.

If the image lives in **another region or project**, add its hostname to the pool
module's `extra_registry_hosts`. Docker matches credential helpers by exact
hostname, so a pattern (`*.pkg.dev`) is never consulted — the pull goes out
anonymous and fails with the same message as a missing grant, which is the more
expensive of the two to diagnose.

**Do not vendor the modules.** A drift gate
(`scripts/ci/check-no-vendored-ci-module.sh`) fails CI if a local
`infra/terraform/modules/ci-runner-*` reappears. Vendoring is what put nine
divergent copies of the scale-in rule in the fleet.

## 2. Pick the labels — this is the step that silently fails

`runner_labels` must be exactly what the repository's workflows already ask for:

```yaml
runs-on: [self-hosted, linux, gcp, <Repo>]
```

GitHub dispatches on a **superset** rule, and a job whose `runs-on` matches no
registered runner **does not fail — it queues until it times out**. So a typo
here does not produce an error you can read; it produces a pull request that
appears to hang. Register the labels the workflows already use and no workflow
edit is needed at all.

**Three of those labels are not yours to register.** The agent adds
`self-hosted`, the OS (`Linux` or `Windows`) and the architecture (`X64`) by
itself; GitHub marks them `read-only` and no `--labels` argument creates or
removes them. So `runner_labels` in the example above is `gcp, <Repo>` — the
module prepends `self-hosted` and the pool name, and the OS comes from
`host_os`. Listing `linux` yourself is not an error, only a duplicate.

Case is not yours either: GitHub routes case-insensitively, so a workflow saying
`linux` reaches an agent registering `Linux`. The controller folds both sides
before it counts, which it did not always do: every pool in the fleet reported
0 demand and never scaled out until #284, because the configured list had no OS
label in it and every workflow asked for one.

The controller counts demand against that same set. Labels that no workflow asks
for produce a pool that never scales out; labels asked for but never registered
produce jobs that never start.

### Two pools with the same labels at once — moving a pool

A pool being moved to another project exists twice for a while: the same pool
name, the same labels, a controller on each side. That is supported, but only
if the two sides' **hosts are named differently**, and by default they are not.

A controller recognises its hosts and agents by the host MIG's base instance
name, which defaults to the pool name. GitHub's runner list and run list are
per repository, so each controller sees both pools' agents and both pools'
pinned jobs — and with one base name between them, every agent of the other
pool is "offline with no instance behind it" and every run pinned to the other
pool's host is "pinned to a host that is gone". Each controller deregisters the
other's slots and cancels the other's runs. Nothing errors; the pull requests
just fail.

Give the NEW pool a base name of its own, when you create it:

```hcl
module "ci_runner_pool" {
  # ...
  name               = "ci-myrepo"     # unchanged — it is one of the labels
  instance_base_name = "ci-b-myrepo"   # hosts are ci-b-myrepo-xxxx
}
```

Only the host and agent names change. The runner labels, the `pool` metric
label, the cache prefix and every resource name stay on `name`, so workflows,
dashboards and warm caches behave as before.

Any distinct base works, `ci-myrepo-b` included: a controller owns exactly
`<base>-<4 characters>` and the agents named after those hosts, never a longer
name that merely starts with its base (#1487).

- **Set it at creation, not afterwards.** The base name is immutable on a
  managed instance group: changing it on a live pool replaces the group and
  deletes every host at once, mid-job. The old pool keeps its name until it is
  destroyed.

## 3. Put the App private key in Secret Manager

The identity module creates the secret **container**; the value is added out of
band so it appears in no state file and no repository:

```bash
gcloud secrets versions add <app_key_secret_id> --project=<project> --data-file=<key.pem>
```

Do this before the first apply, or the first host will boot, fail to mint a
token, and register nothing.

## 4. Apply, and read the plan

The guard is **not** part of your repository — it ships with the modules, in
`ci-runner-infra`. Clone that once and run it against your root; every git and
terraform call it makes is `-C`/`-chdir`-scoped to the directory you pass, so it
does not matter where you stand:

```bash
ROOT=~/src/<your-repo>/infra/terraform/ci-runners
terraform -chdir="$ROOT" init -input=false     # add -backend-config below if partial
~/src/ci-runner-infra/scripts/ci/tf-apply-guard.sh "$ROOT"
```

It plans, shows you the plan, refuses the ways this has actually gone wrong, and
only then applies **that** plan file:

| refusal | meaning | override |
|---|---|---|
| `dirty` | uncommitted changes in the root (including `.terraform.lock.hcl`) | commit them |
| `stale` | HEAD is not `origin/HEAD` | fix the checkout; `TF_GUARD_ALLOW_UNMERGED=1` only to test a branch |
| `refuse-protected` | the plan destroys a service account or the App-key secret | `TF_GUARD_CONFIRM_PROTECTED=<digest>` — decommissioning a pool is legitimate, but it takes its own token |
| `refuse-destroy` | the plan destroys other resources | `TF_GUARD_CONFIRM_DESTROY=<digest>` after reading every address it printed |

Both tokens are a **hash of the destroyed addresses**, printed by the refusal
that asks for them, not a count or a yes. A confirmation left exported by an
earlier run therefore cannot wave through a different plan, and a plan that grows
a resource between reading and confirming stops matching.

**Never `apply -auto-approve` on a plan nobody read.** On 2026-08-14 a `git pull`
failed inside a loop, the loop continued, and `terraform apply -auto-approve` ran
against a months-old commit: 35 resources destroyed, including the Secret Manager
secret holding the GitHub App key. The tree was *clean* — clean is not current.
`prevent_destroy` was live on that secret and did nothing, because a configuration
that has no module block has no lifecycle guard either. That is why the check sits
in a wrapper above Terraform rather than inside the module.

Some roots use a **partial backend** (`backend.tf` omits `bucket`); those need
`-backend-config=bucket=<state-bucket>` on `init`. Without it, `init` fails with
the misleading "querying Cloud Storage failed: storage: bucket doesn't exist".

## 5. Verify — three checks, in this order

```bash
# 1. hosts exist and carry the template you just applied
gcloud compute instance-groups managed list-instances <name>-hosts \
  --project=<project> --region=<region> \
  --format="csv[no-heading](name,instanceStatus,version.instanceTemplate.basename())"

# 2. every slot registered
gh api repos/<owner>/<repo>/actions/runners \
  --jq '.runners[]|"\(.name) \(.status) busy=\(.busy)"'

# 3. the pool goes back to zero when the queue drains
gcloud compute instance-groups managed describe <name>-hosts \
  --project=<project> --region=<region> --format="value(targetSize)"
```

A host that boots but registers **zero** slots is the expected shape of a
*safety* failure, not a mystery: the startup script refuses to register agents if
it cannot mask the rootful Docker daemon or cannot install the metadata fence.
Read `/var/log/ci-host.log` on the host. Runner hosts have no SSH ingress by
default (#932); for the debugging session set `iap_ssh_to_runner_hosts = true`
on `ci-runner-network`, apply, `gcloud compute ssh <host> --tunnel-through-iap`,
and set it back afterwards.

`0` in check 3 on an idle repository is scale-to-zero working, not a broken
pool. Compare against the queue before treating it as an outage.

## Hand the root to an unattended apply — do not skip this

The apply above is the **only** one a human is supposed to run. If it is also the
last one, the pool is frozen at whatever `ci-runner-infra` looked like today: a
release that fixes a host defect lands in a tag and never reaches a machine, and
nobody notices until the defect does something. A root pinned to `?ref=v5` is the
sharper case — it has **no commit to make** when v5.7.1 ships, so there is not
even a push to react to.

Add the trigger to the same root, and let the project's own Cloud Build own every
later apply:

```hcl
module "ci_runner_apply_trigger" {
  source = "git::https://github.com/<owner>/ci-runner-infra.git//modules/ci-runner-apply-trigger?ref=v5.185.2"

  project_id     = var.project_id
  region         = var.region
  github_owner   = var.github_owner
  github_repo    = var.github_repo
  terraform_root = "infra/terraform/ci-runners"   # this root, repo-relative

  # The project's EXISTING CD account. This module creates no identity.
  service_account = "<cd-sa>@<project>.iam.gserviceaccount.com"

  # Pick a minute no other repository in the fleet uses. Every scheduled apply
  # firing on the hour is how a provider rate limit becomes a fleet-wide outage.
  apply_schedule = "23 4 * * *"
}
```

**If this root uses the partial backend described in step 4, pass the bucket
here too** — the build's `init` hits the same wall the manual one did, with the
same misleading message, on a schedule nobody is watching:

```hcl
  backend_config = { bucket = "<state-bucket>" }
```

Bucket and prefix only. Credential keys are rejected at plan time: the value
would be stored in the trigger and printed in every build log, and the build
already authenticates as the service account above.

**If the project links GitHub the 2nd-gen way, add its connection**, and the
module registers the repository under it rather than expecting a GitHub App
install:

```hcl
  github_connection = "dataretrieval-github"
```

Which one the project has is a fact to read, not a choice — a trigger built for
the wrong generation is created successfully and never fires. One command
answers it, and `--region` is not optional:

```bash
gcloud builds connections list --project=<project> --region=<region> --quiet
```

Then grant that account what a *refresh* needs — this is the step that gets
skipped, and it fails at `plan` rather than at `apply`, so it looks like the
module is broken when it is the grants that are missing. The full list, the
reasoning, and why none of it widens the security boundary are in
[`applying-runner-infra.md`](applying-runner-infra.md#the-cloud-build-caller).

**Then run it once, by hand, and read the result.** A trigger that exists is not
a trigger that works, and the difference is only visible if you look:

```bash
gcloud builds triggers run ci-runner-apply-<repo> --project=<project> --region=<region> --branch=main
```

Run it a **second** time and confirm it reports no changes. A run that keeps
replacing the same resource is a perpetual diff, and on a nightly schedule that
is not a cosmetic wart — it recreates that resource every night, forever.

## 6. Adopt the lane model

Not required for the pool to work, but it is the other half of the cost saving:
a documentation-only pull request should not claim a slot in order to discover
it has nothing to do. Four adoption requirements, in order, in
[`ci-lane-model.md`](ci-lane-model.md).

The lane decides *whether* code CI runs. The next step decides *how much of
it runs first*: [`ci-tiered-model.md`](ci-tiered-model.md) runs the tests the
change can reach (T1) before today's full run (T2), which only starts once T1
is green. It is adopted after the lane, through one reusable workflow and a
`.github/ci-select.yml`. [`ci-measure.md`](ci-measure.md) measures what a
repository's CI costs before and after.

### Check out the commit graph, not every blob

A pool job that needs history — `--affected`, `pnpm --filter
"...[origin/main]"`, a merge base — can take it as a **partial clone**. This is the
default checkout for such a job on the fleet:

> **Opt-in per job, not the default (#1800).** A blob outside the checked-out
> tree is fetched lazily from the promisor remote, and on a self-hosted pool
> that fetch can fail. When IntegrateIT turned it on for seven jobs
> (IntegrateIT #40444), its gates, typecheck and data-model jobs failed with
> `could not fetch from promisor remote`, and one shell gate segfaulted
> (exit 139). The scripts those jobs call read file contents through git
> (`git show <rev>:<path>`, `git cat-file`, a content `git diff`), and no
> workflow-level check can see inside a called script. It was reverted in
> IntegrateIT #40496. entity-platform runs it on every pool job without trouble:
> the risk is in how a repository's own scripts use git, not in partial clones
> as such. So: turn it on **one job at a time**, and keep it only once that
> job's CI has run green on it. A job whose scripts read old blobs keeps a full
> clone and declares `# full-history-checkout(<job>, #<issue>): <why>`.

```yaml
      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0
        with:
          fetch-depth: 0
          filter: blob:none
```

Every one of those commands walks the commit graph, and `filter: blob:none`
keeps the graph whole; what it skips is the contents of every file at every
commit that is not checked out — which nothing reads, and which a plain
`fetch-depth: 0` downloads on every job. Measured on IntegrateIT: ~0.8 min of
checkout per pool job, ~14k jobs over 500 pull requests, **~190 runner-hours —
7% of the pool** (#1800). entity-platform already runs this shape. A job that
only diffs against its base needs less still: `fetch-depth: 2`
([catalog §4.5](ci-optimization-catalog.md#45-checkout-cost)).

Copy `scripts/ci/check-checkout-history.sh` in with the other workflow gates.
By default it only **warns**; pass `--require-partial-clone` once every job it
flags has run green on a partial clone (or declares why it cannot)
([`ci-workflow-gates.md`](ci-workflow-gates.md)); it fails a pool job's
`fetch-depth: 0` that has no `filter:`, and says how to declare the rare job
that really does read old file contents.

## 7. If the repository has browser tests

Copy `scripts/ci/check-e2e-policy.sh` in alongside the other two workflow gates
and wire it fixtures-first, per [`ci-workflow-gates.md`](ci-workflow-gates.md).

Do this before the first suite lands, not after. Every failure it catches is one
that keeps the check green — a committed `test.only`, a suite with no ceiling of
its own being silently dequeued from the merge queue, browsers re-downloaded
every job because the container tag drifted from the dependency pin. A suite
that has been running for a month has already normalised whichever of those it
has, and by then the evidence that it was ever faster is gone.

Run the suite in the baked Playwright container rather than installing browsers
on the pool — [`ui-testing-on-the-fleet.md`](ui-testing-on-the-fleet.md) is the
consumer guide for that half — and tier it: `@smoke` on every pull request, the
full suite on the merge queue.

## 8. The four pools — the fleet standard

Everything above stands up **one** pool, and one pool is the shape a repository
starts in, not the shape it stays in. The fleet standard is **four pools behind
one controller**: Linux CI, Windows CI, Linux merge-queue, Windows merge-queue.
The decision is [`adr-four-pool-controller.md`](adr-four-pool-controller.md);
the operational detail — the routing contract and the capacity formula — is in
[`ci-lane-model.md`](ci-lane-model.md).

**Why the merge queue got its own pool, and why a new repository should declare
it at zero.** Mergify validated a queued pull request by re-running the same
`pull_request` workflows, against the same labels, at exactly the moment the CI
pool was busiest with the *next* pull requests. Sharing one pool between the two
meant a pull request that had already gone green sat waiting for a runner — and
it did not fail, it sat *pending*, which no red check anywhere reports. That
second run is what the pool was sized for.

**There is no second run any more.** Mergify is gone from all thirteen
repositories, nothing creates `mergify/merge-queue/<sha>` branches, and the
merge lane validates **in place** on the pull request's own branch: a branch
already current with the base merges with no extra run at all, and one whose
base moved gets exactly one re-run, on its own branch. So the merge-queue pair
has no workload.

Declare both merge-queue pools with `max_hosts = 0`, for the same reason the
Windows pair is declared at zero — the shape stays identical across the fleet
and the row costs nothing. Do **not** size them against a queue that no longer
exists. Retiring the `merge-queue` role from the module itself is tracked at
[#274](https://github.com/Dima-Spectorr/ci-runner-infra/issues/274); it needs
Terraform applies in the consumer repositories, so until it lands the role still
exists and the sections below still describe it accurately.

**Why the Windows pair is declared even at zero.** `max_hosts = 0` costs a table
row and nothing else. What it buys is that the shape is identical in every
repository, so turning Windows on later is a number change rather than a
retrofit into a routing contract that has already shipped.

### The Terraform delta

Each pool keeps its own `ci-runner-host-pool` block with **its controller turned
off**, and hands its descriptor to one `ci-runner-controller`:

```hcl
module "ci_runner_pool" {           # the Linux CI pool from step 1, unchanged
  # …
  manage_controller = false
  role              = "ci"          # the default; written out for symmetry
  runner_labels     = var.runner_labels
}

module "ci_runner_pool_mq" {        # the Linux merge-queue pool
  source = "git::https://github.com/Dima-Spectorr/ci-runner-infra.git//modules/ci-runner-host-pool?ref=v5.185.2"
  # …every argument of the CI pool, with three differences:
  name              = "${var.pool_name}-mq"
  manage_controller = false
  role              = "merge-queue"

  # DISJOINT, never a superset. GitHub schedules a self-hosted runner by label
  # superset, so a queue pool that also carries the CI label is dedicated in
  # name only. The controller asserts this across its whole table at plan time.
  runner_labels = ["self-hosted", "linux", "gcp", "${var.github_repo}-merge-queue"]

  max_hosts = var.mq_max_hosts   # the hard stop, not the size — see below
}

module "ci_runner_controller" {
  source = "git::https://github.com/Dima-Spectorr/ci-runner-infra.git//modules/ci-runner-controller?ref=v5.185.2"

  name  = "${var.pool_name}-controller"
  pools = [
    module.ci_runner_pool.pool_descriptor,
    module.ci_runner_pool_mq.pool_descriptor,
    module.ci_runner_pool_win.pool_descriptor,      # max_hosts = 0
    module.ci_runner_pool_win_mq.pool_descriptor,   # max_hosts = 0
  ]
  # …the same github app, network and controller service account the pool used
}
```

Never write the controller's table by hand: `mig` is a *generated* name, and a
wrong one gives you a controller that lists an empty instance group forever and
reports a perfectly healthy, permanently empty pool. Pass `pool_descriptor`.

### One controller for several repositories

The block above is one controller VM per repository. A controller can instead
be given a `repos` table and serve several repositories from one VM — one
process per repository, each the same loop, each with its own state:

```hcl
module "ci_runner_controller" {
  # …source, name, github app, network and service account as above

  repos = [
    {
      github_owner = "example-org"
      github_repo  = "first"
      pools        = [module.first_pool.pool_descriptor, module.first_pool_mq.pool_descriptor]
    },
    {
      github_owner      = "example-org"
      github_repo       = "second"
      queue_base_branch = "master"      # optional, defaults to the controller's
      pools             = [module.second_pool.pool_descriptor]
    },
  ]
}
```

Give it **either** `repos` **or** `github_owner` / `github_repo` / `pools`,
never both; the plan refuses both and refuses neither. An existing
single-repository block is unchanged and plans no change.

- A row may name its own `github_app_id`, `github_app_installation_id` and
  `github_app_private_key_secret`; a row that names none uses the controller's.
  The controller's service account must be able to read every key secret a row
  names — this module grants nothing.
- Pool names are unique across the **whole** table. Label isolation between a
  CI pool and a merge-queue pool is checked inside each repository: two
  repositories using the same selector labels is normal, because a runner is
  registered to one repository.
- On the VM each repository is `ci-controller@<owner>-<repo>.service` (lower
  case), with its state under `/var/lib/ci-controller/repos/<owner>-<repo>/` and its
  log at `/var/log/ci-controller/repos/<owner>-<repo>.log`. The `repos_served` output
  lists the names.
- A wedged repository is restarted alone by its own watchdog, and the liveness
  answer names it (`wedged=<owner>-<repo>`) while still answering 200, so the
  other repositories keep scaling. With autohealing on, the group rebuilds the
  VM only when **every** repository's heartbeat is older than three watchdog
  thresholds (a broken guest), or **one** is older than twelve (an hour at the
  default poll: its restarts have failed long enough that a rebuild is the
  only remedy left). The `ci_poller_heartbeat` series carries a `repo` label,
  so the "controller dead" alert names the repository that stopped.
- Every repository on one controller that shares an App installation shares
  that installation's API rate budget. Nothing divides it between them yet.

### `mq_max_hosts` is the size

> **Applies only to a repository that still carries a sized merge-queue pool.**
> On a current repository this should be `0`: the merge lane needs no
> speculative validation, so the pool has nothing to serve. Collapsing the pool
> away entirely is
> [#274](https://github.com/Dima-Spectorr/ci-runner-infra/issues/274).

The merge-queue pool used to size itself, from `max_parallel_checks` in the
served repository's own `.mergify.yml`. Mergify is gone fleet-wide and the merge
lane that replaced it publishes no concurrency for anything to read, so the
derivation was deleted — since then the ceiling is `mq_max_hosts` and nothing
else, which is exactly what the derivation had been failing open to.

Sizing it by hand needs one number, and the controller still publishes it,
because it is observed from real runs rather than read from a file:
`ci_queue_jobs_per_check` is the high-water count of this pool's jobs in one
check run.

```
mq_max_hosts = ceil( ci_queue_jobs_per_check × parallel merges ÷ slots per host )
```

Too low is the direction that hides — a throttled queue shows checks that are
**pending**, never failed, on a pull request whose own CI is green — so revisit
the number when the repository's workflows grow.

### The order, which is not optional

1. **Apply the Terraform** that creates the merge-queue pool.
2. **Then** merge the workflow change that routes to it.

The commit that introduces the route cannot be merged by anything that re-runs
CI on a draft of itself: that run happens under the new routing and asks for a
label no runner carries yet. The merge lane does not re-run CI, so it is not
affected — but a repository still on a speculative queue is, and so is a
required check re-triggered on the merge commit.

### Every required workflow must route through the lane — including the small ones

The pool only helps if the queue's draft actually lands on it, and the way this
goes wrong is a workflow nobody thinks of as a CI workflow. A required
`pull_request` job that hardcodes `runs-on: [self-hosted, linux, gcp, <repo>]`
runs on the queue draft too, on the **CI** pool, where it competes with every
ordinary pull request in the repository.

Measured on one consumer's `generic-binary-check`: created 17:04:46, started
17:35:52 — **31 minutes queued for a 65-second job**, with the merge-queue pool
sitting idle the whole time. Every required workflow takes
`runs-on: ${{ fromJSON(needs.lane.outputs.runner) }}`, and every one of them
takes a `timeout-minutes` tight enough that starvation fails loudly rather than
waiting. Audit the whole `required` list, not just the big one.

### Two App permissions this step used to add — and no longer does

Both existed to serve Mergify, and both retired with it
([#434](https://github.com/Dima-Spectorr/ci-runner-infra/issues/434)). They are
recorded here because an App onboarded before 2026-08-26 still holds them, and
the shortest path to a smaller blast radius is revoking what nothing calls.

**`Contents: read`** let the controller fetch the served repository's
`.mergify.yml` and derive the merge-queue pool's ceiling from
`max_parallel_checks`. The merge lane publishes no concurrency anywhere, so
there is no file to read and the derivation is gone. That fetch was the only
call in the entire control plane that read a repository's files — **revoke the
permission.**

**`Pull requests: write`** let the controller comment its way out of a queue that
Mergify had dequeued or stopped evaluating. There is no such state to recover:
the lane merges what is ready and records why it did not. `Pull requests: read`
is still required. **Revoke the write half.**

What that leaves is one write on the whole App — `Administration`, for the runner
registration token. Which permissions are current, how an installation owner
accepts a change, and how to verify from the controller rather than from a
settings page: [`github-app-permissions.md`](github-app-permissions.md).

## 9. Wire the merge lane

Everything above makes CI fast. This is about the gap **after** CI, which no
amount of pool tuning touches.

Until 2026-08-24 this step wired a *nudge* at Mergify: a `workflow_run` workflow
that slept and then posted `@mergifyio refresh`, because Mergify learns that CI
finished over a webhook it sometimes never receives, and a fully green pull
request would sit on *"your merge queue conditions are under evaluation"* with an
empty queue ahead of it. Measured here on 2026-08-23: **8m55s, 11m06s, 17m24s and
20m01s**. Invisible from every pool metric, because no runner is involved.

**Do not wire that.** Mergify is gone from all thirteen repositories and the
nudge went with it — it was a workaround whose own price was a billed runner
asleep on every CI completion, and the latency underneath it was never fixed.
The replacement is the **merge lane**: a workflow in the repository itself,
dispatched by GitHub on `workflow_run` when CI finishes. GitHub does not need to
be told that CI finished — it finished it — so the merge decision happens in the
run that observes the green, with no third party in the path. The first pull
request the lane merged by itself went in **14 seconds** after its last required
check.

The whole procedure, the copyable caller, the App it needs and the variables
that arm it: [`merge-lane.md`](merge-lane.md). Three things from it that the
fleet rollout got wrong on the first pass, and that cost the most:

- **Keep `required-checks:` equal to the branch ruleset, and keep every name in
  it producible by a workflow here.** The lane does not read the ruleset — that
  literal list is what it waits for, so adding a required check is two edits. A
  name in the list that no workflow reports is not a stricter gate, it is a
  **permanent, invisible block**: GitHub reports `blocked`, the lane logs
  `skip:missing-required`, and nothing is red, because the check is *absent*
  rather than failing. Manar merged nothing until somebody diffed the two lists
  by hand.
- **If you gate on a label, add `pull_request_target: [labeled,
  ready_for_review]`.** The label is what arms a pull request and a reviewer
  applies it once the checks are already green — by then `workflow_run` has
  fired and nothing else hears the label. See *"A label applied after the
  green"* in [`merge-lane.md`](merge-lane.md#a-label-applied-after-the-green).
- **If this repository runs `check-runner-policy.sh`, add the RUNNER7
  declaration.** The gate cannot read a callee in another repository, so it
  refuses the call until a `remote-reusable-allowed(…, #issue)` comment records
  that a human read it.

One property to accept before you wire it: **`workflow_run` is dispatched from
the default branch only**, so the pull request that adds the lane cannot run it.
The first evidence is the first CI completion after the merge — watch that one.

## 10. Wire the AI code review — on green CI only

The vendor's own "review every pull request" switch pays for a review of every
version of every branch. A branch that goes red twice before it goes green buys
three reviews, two of them of code nobody kept. This asks **once, for the
version that is a candidate to merge**, and the merge lane you just wired holds
that version until the answer arrives.

The copyable caller, the rules and the whole argument:
[`ai-code-review.md`](ai-code-review.md). Four things to get right here, each of
which has already cost this fleet something:

- **Turn OFF automatic reviews at
  [chatgpt.com/codex/settings/code-review](https://chatgpt.com/codex/settings/code-review).**
  It is an account-level setting on the vendor's side, reachable from no
  workflow, API or Terraform. Until it is off nothing is saved — the repository
  pays for every red version *and* for the green one this asks about. **This is
  the step that produces the entire saving; everything else is machinery around
  it.**
- **Set `CODEX_REVIEW_TOKEN` — a personal access token, not the built-in one and
  not an App.** Codex charges the Codex account of the GitHub *user* who asked,
  and refuses a bot outright. Armed without it the run is **green**, the refusal
  comment arrives, and the dedupe marker is written anyway, so the commit is
  never asked about again: the repository is silently unreviewed while the
  dashboards say the reviewer is merely slow.
- **`workflows: [CI]` matches your CI workflow by its `name:` key, exactly.**
  A repository whose workflow is called `ci`, or has no `name:` at all (it then
  displays as its path), needs the trigger written to match — otherwise the
  caller never fires and nothing anywhere is red.
- **Add `ready_for_review` to your CI workflow's `pull_request` types.** The
  rule declines to spend on a draft, and the caller is dispatched by CI
  completions only. The default types contain no event for *marked ready*, so a
  draft that went green while it was a draft produces no completion when it
  becomes ready and is never reviewed — and the lane merges it unreviewed after
  the grace.

Arm it in two steps, in this order, because a `workflow_run` workflow cannot run
on the pull request that adds it and the first live execution is the first CI
completion after the merge: `CODEX_REVIEW_ENABLED=true` first, which logs a pass
of real verdicts and buys nothing, then `CODEX_REVIEW_ARMED=true`.

Then watch the merge lane for `::warning::lane: #<n> merging UNREVIEWED`. Once,
on a slow day, is the gate working as designed. **On every pull request it means
the reviewer is down** — an account out of credits is the usual cause — and the
lane is merging everything unreviewed while looking entirely green.

## 11. Add the repository to the fleet manifest

One row in [`fleet/repos.tsv`](../fleet/repos.tsv): the name, the tier (`pool`
for what you just built), and the reason. This is the last step and it is not
bookkeeping — the daily [fleet audit](fleet-audit.md) reads that file as the
source of truth, and a repository with no row is reported as
`fail:not-in-manifest` rather than quietly assumed to be somebody's deliberate
exemption. Skip it and everything above stays unwatched: the audit cannot tell
a pool nobody onboarded from a pool that is meant to be there.

## Windows

Windows is a **first-class pool of the same module**. There is no separate
Windows module and no vendored root: `ci-runner-host-pool` with
`host_os = "windows"` gives you warm Windows hosts off a Windows golden image,
with the same controller, the same autoscaler and the same scale-in path.
The design, and every trade behind it, is [`adr-windows-pool.md`](adr-windows-pool.md).

A Windows pool is **not** a Linux pool with a different image, and the four
differences below are decisions rather than gaps. Read them before you decide to
opt in, not after the first job.

**Job isolation is one local Windows account per slot — there is no container
anywhere.** On Linux each slot is a Linux user with its own rootless Docker
daemon, and a job runs inside a container it cannot escape. On Windows each slot
is a separate local Windows account with its own profile, workspace and TEMP,
and that is the whole boundary. Everything below the account — installed SDKs,
the registry, `C:\ProgramData`, the certificate stores, anything a job writes
with the privileges it has — persists across jobs and is shared between slots.
This is weaker than the Linux pool, and weaker than the ephemeral
one-VM-per-job Windows pool it replaces, which destroyed the machine. It is the
price of warmth and it was paid deliberately. Consequence for a job author:
`container:` and `services:` in a workflow job **cannot** run on this pool.
`scripts/ci/check-runner-policy.sh` refuses them (`RUNNER8`) in your own CI, so
the answer arrives in a pull request rather than as an "Initialize containers"
error about docker on a host that has none.

That refusal is correct and it leaves a hole: a Windows job that needs a
database has no supported way to get one. The answer is *reachability, not a
runtime* — the pull request's shared stack lives on its Linux host and the
Windows job connects to it over the VPC. Designed in
[`adr-pr-host-affinity.md`](adr-pr-host-affinity.md), specified in
[`ci-pr-shared-infra.md`](ci-pr-shared-infra.md), **proposed and not yet
implemented**. Until it is, a Windows job's dependencies have to be native.

**`slots_per_host = 1`.** Windows has no per-slot network namespace, so two
concurrent slots share one loopback and one port space, and two jobs binding the
same fixed port collide with no host-side fix — reported forever as a flaky
build, never as host policy. One slot keeps every part of the warm-host saving
and none of that risk. Two is expressible and is not where a first pool starts.

**`min_hosts = 0`, always, with no warm schedule.** Windows Server is licensed
per vCPU-hour on top of the machine, so a warm window pays that licence for
every hour of the working day whether or not anyone pushes. The cost of the
choice is real and you should expect it: the first Windows job after a quiet
spell pays a full Windows boot, and `ci_queue_wait_seconds_max` on the pool will
show it. What survives scale-to-zero is the saving that mattered anyway — the
toolchain install and the warm cache, which a reused host keeps and a per-job VM
never had. `warm_schedules` stays available and unset.

**Windows Server with Desktop Experience, not Server Core.** CI job code is
written against GitHub-hosted `windows-latest`, which is a Desktop Experience
image, and the installers and test runners that assume a GUI subsystem is
present fail on Core in ways that read as repository faults. The image is built
by `packer/ci-host-image-win.pkr.hcl` into its own family, `ci-runner-host-win`,
which is deliberately never the Linux family — a family points at its newest
member, so sharing one would let build order hand a pool the wrong OS. The
module refuses the mispairing at plan time, because the guest agent's answer to
a Windows instance carrying a Linux boot key is to run **no boot script at all**
and look healthy while it does it.

### Two rules that stop being advice

The README's [isolation rules](../README.md#isolation-rules-not-optional) apply
to every pool. On a Windows pool, two of them are **requirements**, because they
are the only isolation boundary left:

* **One repository per pool.** Not one repository per pool *by convention* — a
  second repository on a Windows pool has no boundary between it and the first.
* **Fork pull requests never run on a warm host.** Route them to GitHub-hosted
  runners. On Linux this is defence in depth behind the container and the
  metadata fence; on Windows there is nothing behind it.

Both are enforceable from your own repository, and should be: `RUNNER1` scopes
each job to one pool label and `RUNNER4` demands a fork guard, both in
[`ci-workflow-gates.md`](ci-workflow-gates.md).

### What a Windows job can read, in plain terms

This is the paragraph an estate has to weigh before opting in, and it is stated
here rather than in the design because the operator is the person it concerns.

**A build job on a Windows host can reach the machine's cloud identity, and no
design in this repository stops it.** Windows has no working per-process egress
filter — an explicit block outranks every conflicting allow, and the one
documented override needs a protocol the metadata server does not speak — so job
code can call the metadata server directly. Concretely, a Windows CI job can:

* mint an access token for the **host** service account (which is why that
  account is stripped down to almost nothing — see below);
* read every instance attribute **and every project-level metadata attribute**.
  That last one is not this module's to control: project-wide SSH keys and any
  custom project metadata your estate has set are readable by any Windows CI
  job. **An estate that keeps anything sensitive in project metadata must not
  put a Windows pool in that project.**
* read the host's Google-signed identity token, so any service that trusts the
  host service account's OIDC identity effectively trusts a pull request;
* write and forge its own liveness beacon.

What it can **not** do is read the GitHub App private key, write the demand
metric the autoscaler reads, or touch any repository other than the one its own
pool serves.

**The Windows host service account must never be granted Secret Manager
access — not "should not", must not.** `ci-runner-identity` with
`host_os = "windows"` strips that grant, leaving only
`roles/iam.serviceAccountTokenCreator` on the job account, which is exactly what
the credential broker was going to hand the job anyway. Do not restore the grant
"for convenience" on a Windows pool, and do not attach a Windows host to a
service account that holds it for some other reason. The reason is specific:
**every host template carries the App key secret's address in metadata**
(`ci-app-key-secret`), on Windows as on Linux, and a Windows job can read
metadata. Today that is harmless — the value is a resource path, not key
material, and the account holding it can access nothing. Grant the account
Secret Manager and the address is already sitting where every job on the host
can find it. The two halves of that safety property live in different modules,
so nothing links them at review time; this paragraph is the link.

The host's own boot probe is the enforcement. It runs as a slot user and asserts
a **403** on the secret named by `ci-app-key-secret`, a **403** on writing a
time series, and — the one assertion that runs the other way — a **200** on
minting a token for the job service account, which is the single capability a
Windows host account is supposed to keep. A Windows pool whose host identity was
not reduced fails that probe and refuses to register — deliberately, because
Terraform cannot see what IAM a passed-in service account holds elsewhere.

The positive assertion is not a nicety. Two `403`s prove a reduced identity only
if the token could have done something in the first place: an account whose
bindings were all stripped, or a host that cannot reach Google at all, answers
`403` to both. So if you deliberately run a Windows pool with **no** job service
account, that pool's probe has no positive control left, and its two refusals
are correspondingly weaker evidence.

### The Terraform

Alongside the Linux blocks in §1, not instead of them — the two pools are two
instantiations with their own names, MIGs, controllers and labels.

```hcl
module "ci_runner_identity_win" {
  source = "git::https://github.com/Dima-Spectorr/ci-runner-infra.git//modules/ci-runner-identity?ref=v5.185.2"

  project_id        = var.project_id
  name              = var.win_pool_name
  account_id        = var.win_runner_account_id
  app_key_secret_id = var.app_key_secret_id

  # THE security input. It removes the Secret Manager grant from the host
  # account, because a Windows host cannot defend it.
  host_os = "windows"
}

module "ci_runner_pool_win" {
  source = "git::https://github.com/Dima-Spectorr/ci-runner-infra.git//modules/ci-runner-host-pool?ref=v5.185.2"

  # ... project_id, region, github_*, network, subnetwork and the three
  # identities exactly as the Linux pool above, from the _win modules ...

  host_os = "windows"
  image   = var.win_host_image     # the ci-runner-host-win family, never ci-runner-host

  # The host account cannot mint its own registration token — it has no Secret
  # Manager grant. The CONTROLLER mints it and writes it to a per-instance
  # metadata key, then deletes the key once the agents appear. Required on
  # windows: the safe configuration and the working configuration are the same
  # configuration, and the module refuses the pool without it.
  controller_mints_registration_token = true

  slots_per_host = 1
  min_hosts      = 0
  max_hosts      = var.win_max_hosts

  # A Windows first boot plus account creation plus per-slot service
  # registration does not fit the Linux 600s grace, and not fitting IS a churn
  # loop that never reaches usable capacity. Floor of 1200, refused below it.
  register_grace_seconds = 1200

  # Windows, plus toolchains, plus the warm cache, plus workspaces, plus a
  # pagefile. Floor of 200, refused below it.
  boot_disk_size_gb = 200

  # Its OWN labels. The two pools must never answer the same set — both would
  # register, and GitHub would hand a Linux job to a Windows host.
  runner_labels = ["windows", "gcp", var.repo_label]
}
```

Four more inputs are **refused at plan time** on a Windows pool rather than
accepted and ignored, so a copy-pasted Linux block fails in the plan and not in
a job: `spot` (a preemption takes every slot with it, and the licence is per
vCPU-hour whichever way the machine was bought), `extra_registry_hosts` (nothing
on the host reads it — there is no container runtime and no credential helper),
and the two floors above. `machine_type` has no Windows default of its own: the
Linux default is sized for four concurrent slots, so a one-slot Windows pool
should name something smaller in its own root rather than inherit a number
chosen for a different shape.

### A rebooted Windows host comes back dead, and that is the design

Windows hosts reboot for updates. This is ordinary behaviour on the platform,
not an edge case, so it is written down here rather than discovered.

The controller mints a host's registration token **once** and deletes the
metadata key as soon as GitHub reports the host registered. A host that reboots
after that point finds no key, blocks at the wait for it, and never
re-registers. Nothing is exposed — the credential is gone, which is the point —
and it is self-healing: the host shows zero agents, passes
`register_grace_seconds`, and the controller retires it; the MIG replaces it
with a host that gets a fresh token. What you will see is a host that "came back
wrong" and a short capacity dip, and the boot log says so by name. Do not treat
it as a broken image.

### Adoption sequence

1. Build the Windows image (`packer/ci-host-image-win.pkr.hcl`) and note both
   its `image_version` (the artifact) and its `image_contract_version` (the
   contract the boot script asserts against `windows_image_min_version`).
   `cloudbuild.yaml` builds it on `_HOST_OS=windows` (#543); the Linux
   template is still what it builds when that substitution is absent, so an
   existing `ci-host-image-trigger` is unaffected and a Windows image needs
   either its own trigger or a one-off `gcloud builds submit` — the header of
   `cloudbuild.yaml` carries a copyable one. The image **must** be published
   under its own family, `ci-runner-host-win`: a family points at its newest
   member, so one family holding both kernels hands whichever pool applies
   next the wrong one, and the build refuses the pairing before packer starts.
   As of 2026-08-29 no `ci-runner-host-win` image has been produced in any
   project in the fleet yet, so you are the first — expect this step, not the
   ones after it, to be where the surprises are.

   **Apply `ci-runner-network` before you start the build.** The Windows
   template reaches its builder over WinRM/5986 through the IAP tunnel, and the
   module's `<prefix>-allow-iap-winrm` rule is the only thing that opens that
   port. Pass the module's `image_builder_network_tag` output to the build as
   `_IMAGE_BUILDER_NETWORK_TAG`. Get this wrong and the build does not fail —
   it sits at "Waiting for WinRM to become available" for the plugin's whole
   timeout, which is why `cloudbuild.yaml`'s guard refuses an empty tag, and
   refuses the runner tag, before packer starts (#553).
2. Stand the pool up **alongside** whatever runs your Windows jobs today, on its
   own labels, with `min_hosts = 0` and `slots_per_host = 1`.
3. Apply, and watch the first host register. A Windows host that boots silently
   is the failure this module spends most of its refusals on; if it never
   registers, the boot log names the phase.
4. Move **one** workflow onto the new labels. Confirm it carries a fork guard
   and a repository-scoped label first.
5. Cut over the rest, then delete the old pool — in your repository, as the last
   step rather than the first.

## When something is wrong

| symptom | first thing to check |
|---|---|
| jobs queue forever, no error | `runner_labels` vs `runs-on` (§2) |
| hosts run, zero slots registered | `/var/log/ci-host.log` — the fail-closed guards (§5) |
| pool never scales in | the controller's drain events in Cloud Logging (`logs/ci-controller`): since #930 it proves a host idle from GitHub's `busy` flag (plus the beacon on Windows), so a refusal names the gate that stopped it — no firewall rule is involved |
| pool never scales out | `ci_demand` on the pool. A flat 0 with jobs queued is a label-set mismatch, not a quiet fleet — the controller matches the configured labels PLUS the agent's read-only three (§2), folded. `ci_demand` non-zero and hosts flat is `max_hosts`, or an expired queue: check `ci_demand_expired` |
| first host never registers | the App key secret version (§3) |
| a Windows job fails at "Initialize containers" | `container:`/`services:` on a Windows pool — there is no container runtime. `check-runner-policy.sh` (`RUNNER8`) catches this in your own CI |
| a Windows host registers, reboots, and never comes back | expected after the registration token expires — the MIG replaces it at `register_grace_seconds` (see "A rebooted Windows host comes back dead") |
| a Windows host boots, looks healthy, registers nothing | the image family. A Windows instance carrying the Linux boot key runs no boot script at all; the module refuses the mispairing at plan time, so check the `image` a running pool was applied with |
| a build fails on a different download each run | container MTU. The hosts set the slot daemon's `mtu` from the primary interface, so this should not recur; a fork that dropped it black-holes large TLS responses and reports them as a truncated handshake or a "not found" dependency, never as a size error |
| `go clean -modcache` or `uv cache clean` fails with `EACCES` | the warm cache, working as designed — see "Cleaning a warm cache" below |
| a pull request is green, mergeable, and has not merged for hours | the lane, not CI — and it is almost never stuck, it has not been **told**. Read the lane's status issue and the last lane run's log, which names its verdict per pull request. Three shapes account for nearly all of it: `skip:no-label` because the label was applied after CI went green and nothing dispatched the lane (see *"A label applied after the green"* in [`merge-lane.md`](merge-lane.md#a-label-applied-after-the-green)); `skip:missing-required` because a name in `required-checks:` is one no workflow produces, which is a permanent block with nothing red anywhere; or the lane never ran, because `MERGE_LANE_ENABLED` is unset or its `workflow_run` names a CI workflow that has since been renamed. `workflow_dispatch` the lane to settle which |
| the queue crawls while the merge-queue pool sits idle | a required workflow hardcoding the CI pool's labels, so the queue draft starves behind ordinary pull requests. Audit every required `pull_request` workflow for `runs-on`, not just the main one |
| `ci_queue_nudges` flat at zero on a repository whose queue visibly stalls | `Pull requests: write` missing or pending acceptance — check `ci_queue_stall_sweep_denied`, then the installation page |

### Cleaning a warm cache

A slot's dependency cache is seeded by copying the host's sealed master, and it
arrives with the seal's modes: every **file** read-only, every **directory**
writable, all of it owned by the slot. So the cache works normally — tools add,
replace and remove entries, which needs write on the parent directory — but a
command that rewrites cached content *in place* gets a permission error on files
it can see it owns. `go clean -modcache` and `uv cache clean` are the cases
repositories have hit.

Nothing is broken, and the read-only mode is not incidental: `go.sum`
authenticates the module zip at download and the build compiles from the
extracted tree without re-hashing it, so those file modes are the only thing
between one job's write and the next job's compile.

If a job genuinely needs to clean, make the tree writable first. The slot owns
every file, so this always succeeds:

```yaml
- name: Clean the Go module cache
  run: |
    chmod -R u+w "$GOMODCACHE"
    go clean -modcache
```

Keep it in the job that needs it. The modes are per-slot, the next boot re-seeds
from the master regardless, and a repository that cleans on every run is paying
for the warm cache and then throwing it away.
