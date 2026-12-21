# ci-runner-infra

Shared Terraform module and golden-image definition for self-hosted GitHub
Actions CI across the fleet. **One module, one image, every repository.**

## Why this repo exists

The module this replaces (`ci-runner-pool`) was *vendored* — copied into each
repository's `infra/terraform/modules/`. Nine copies, nine independent edits,
and they disagreed on the safety-critical scale-in contract. A fix for the
autoscaler deleting a VM mid-job landed in one copy; a fix for a pool pinned at
maximum landed in another; several copies had neither. Nothing was wrong with
any single fix. Vendoring was wrong.

Consumers now reference this module by tag:

```hcl
module "ci" {
  source = "git::https://github.com/<org>/ci-runner-infra.git//modules/ci-runner-host-pool?ref=v5.199.0"
  # ...
}
```

A drift gate in each consuming repository fails CI if a local
`infra/terraform/modules/ci-runner-*` directory reappears.

**Putting a new repository on the fleet:**
[`docs/onboarding-a-repository.md`](docs/onboarding-a-repository.md) — the whole
sequence, including the label rule whose failure mode is a pull request that
hangs rather than an error.

## What changed, and what it buys

| | old: one VM per job | new: warm container hosts |
|---|---|---|
| VM lifetime | one job | many jobs, hours |
| per-job boot | 60–120 s | 0 |
| per-job toolchain install | 1–5 min | 0 (baked) |
| per-job dependency download | 1–4 min | ~0 after the slot's first job (warm cache) |
| isolation | destroy the VM | run the job in a container |
| scale-out | autoscaler on job demand | same |
| scale-in | VM self-deletes after its job | controller drains idle hosts |
| scale to zero | yes | yes |
| autoscaler mode | `ON` + `scale_in_control`, or `ONLY_UP` | `ONLY_UP` only |

The two changes that matter are on the same line of the table: a host is reused
(so the boot and install cost is paid once instead of per job), and because a
host is reused it now carries up to `slots_per_host` jobs at a time — which is
why no autoscaler is allowed to pick one to delete.

## Architecture

```
GitHub  <--poll(outbound)--  controller (e2-micro, always on)
                                 |  publishes ci_demand + telemetry
                                 v
                            autoscaler (ONLY_UP)
                                 |  adds hosts only
                                 v
                            regional MIG of warm hosts
                            each: K persistent runner agents
                                  jobs execute in containers
                                 ^
                                 |  deregister -> verify -> delete
                            controller owns every deletion
```

No inbound webhook is permitted into these projects, so demand is polled. The
controller is the only always-on cost per pool.

### Scale-in, precisely

1. The controller polls GitHub for each host's agents and their busy state.
2. `drain_decision()` (`modules/ci-runner-host-pool/scripts/drain-decision.sh`)
   returns `drain:` or `keep:` from already-observed facts. It is a pure
   function with a self-test — the predecessor of this rule shipped inverted
   once, and an untestable rule is a rule that ships wrong.
3. On `drain:`, the controller **deregisters** the host's agents. GitHub
   *refuses* to remove an agent that is executing a job; that refusal is the
   mid-job guard, and it aborts the whole drain for that host.
4. It then verifies no `Runner.Worker` process remains, and only then deletes
   the instance from the MIG.

5. Registrations left behind by a host that died *outside* this path — an
   operator `delete-instances`, a MIG recreate, host maintenance, a controller
   restart mid-drain — are reclaimed by `orphan_decision()`
   (`scripts/orphan-decision.sh`, also pure and self-tested). It deletes a
   registration only when the agent is offline, not busy, named for an instance
   this MIG could have created, and has had no instance behind it for
   `orphan_confirm_ticks` consecutive ticks. That last condition is the guard
   against a failed `list-instances` — which returns an empty host list,
   indistinguishable from a pool at zero — deregistering a live fleet.

A `keep:` verdict is never an error. A host is kept when it is busy, when the
pool is at its floor, when GitHub could not be asked, or when it is idle but
still inside its warm window.

### Packing a pool that never goes idle

GitHub hands a queued job to any idle runner, so a pool's jobs spread over every
host it has and no host ever stays idle for the grace: the pool holds its peak
size all day (measured on two pools: 15.6 hosts paid for 5.7 needed, 12.5 for
2.1). The idle rule alone cannot fix that, so each tick also runs
`consolidate_decision()` (same file, pure, self-tested):

- **target** = `max(min_hosts, ceil(demand / jobs_per_host) + 1)` — never below
  what the autoscaler itself would ask for, so a removal is never bought back.
- More hosts in rotation than target → **one** host per tick, the emptiest
  (oldest on a tie, never one a live run's pin holds), gets `ci-cordon=1` and
  `ci-consolidate=1` in its instance metadata and its idle slots deregistered.
  It takes no new job; from the next tick the drain rule removes it the moment
  its own jobs end, skipping the idle grace and the recycle rule.
- Fewer hosts in rotation than target while some are consolidated → those are
  **released** (both keys back to 0, busiest first) before the autoscaler buys
  new ones.

Removal acts only on trusted facts: the whole runner roster read, demand not
truncated, no recycle in flight, and a pool whose hosts obey `ci-cordon`
(`recycle_cordon_stops_agents`). The state lives in GCE metadata, not on the
controller's disk, so a replaced controller resumes it. Watch
`ci_consolidated_hosts` and `ci_consolidate_verdicts{consolidated,released,drained}`;
`consolidated` climbing with `drained` flat is surplus hosts whose jobs never end.

### Getting a new template onto a busy host

`terraform apply` moves the *definition* of a host. It does not move a host. The
MIG's `update_policy` is `OPPORTUNISTIC` on purpose — `PROACTIVE` would delete
hosts to apply a new template, and an arbitrary victim here carries up to
`slots_per_host` running jobs. So a new template sits there, and hosts adopt it
only when something else happens to delete them.

That "something else" was `drain_decision()`, which knows nothing about
templates: it retires a host for being **idle** past the warm window. A pool with
work never goes idle for fifteen minutes, so it can keep running the previous
startup script indefinitely. Measured on 2026-08-15: v5.7.0 was applied to the
IntegrateIT pool and five hosts created the day before kept serving jobs from the
old template afterwards. The apply reported success. That was true, and it was
not the question anyone was asking.

`recycle_decision()`
(`modules/ci-runner-host-pool/scripts/recycle-decision.sh`, pure and
self-tested like the other two) closes that gap, and it never interrupts a job.
It is three-phase, and the phases are ticks apart:

* **reserve** (busy hosts only) — **make before break**. The host keeps every
  slot and keeps taking work; the controller now publishes it as one extra host
  of demand, so the autoscaler buys its replacement while it still stands. It
  moves to cordon once it has been reserved for `register_grace_seconds` (600s on
  Linux, at least 1200s on Windows), by which time the replacement has
  registered. An idle host skips straight to retire. While the reservation
  lives, the idle-drain floor is the pool size the surge asks for, so the
  replacement is not drained as idle and bought back on the next tick.
* **cordon** — deregister the stale host's **idle** agents. GitHub refuses to
  deregister an agent that is executing a job, and that refusal is the guard: the
  working slot survives and its job runs to completion, while every idle slot
  leaves the pool, so no *new* job can ever reach this host again. Agents here
  are not `--ephemeral` and their unit is `Restart=no`, so a deregistered slot
  stays deregistered.
* **retire** — once the last job lands and the host is empty, it goes through the
  ordinary drain sequence: deregister the remainder, verify no `Runner.Worker`
  survives, delete. The autoscaler is `ONLY_UP` with `min_replicas = min_hosts`,
  so it rebuilds the host from the **current** template. Retiring at the floor is
  not churn — it is the replacement.

Bounded by `recycle_max_unavailable`, which is how many hosts may be mid-recycle
at once. A cordoned host's idle slots leave the pool immediately, so cordoning
every stale host at once would remove the fleet's whole spare capacity in one
tick and leave every queued job waiting on a boot. **The default is `1`: a pool
upgrades itself, one host at a time, and never interrupts a job.**

The same number is the **surge**. While N hosts are reserved or cordoned the
pool may run up to `max_hosts + N` hosts, so capacity never dips during a
rollout. The autoscaler's `max_replicas` is set statically to
`max_hosts + recycle_max_unavailable`, and the controller enforces `max_hosts`
itself: it publishes `ci_demand` as
`min(demand − recycling_busy, max_hosts × jobs_per_host) + recycling_hosts × jobs_per_host`,
where `jobs_per_host = max(1, slots_per_host − autoscaler_headroom_slots)` and
cordoned slots are never counted as available. When the old hosts retire the
surge term goes to zero and the pool is back to `≤ max_hosts`. A static ceiling
and not one the controller patches at runtime: a runtime patch fights the next
`terraform apply`, and is left raised for good if the controller dies mid-rollout.
`ci_recycle_surge_hosts` shows how many hosts are in the set. Windows pools take
the same path, through the same Linux controller.

**A pool with no configured ceiling (`max_hosts = null`).** The pool follows
demand up to what the region can actually create for it, and no number is
hand-picked anywhere. Each tick the controller reads `compute.regions.get` and
derives, for every quota one host consumes — the CPU quota of the host's
machine family (`N2_CPUS`, `C3_CPUS`…; `CPUS` for N1/E2), `INSTANCES`, the
disk-type quota (`SSD_TOTAL_GB` for pd-ssd/pd-balanced, `DISKS_TOTAL_GB` for
pd-standard) and, with an external IP, `IN_USE_ADDRESSES` —
`hosts it has + floor((limit − usage) / per-host)`; the smallest is the
ceiling, and replaces `max_hosts` in the `ci_demand` cap above. The autoscaler's
`max_replicas` is the quota *limit* divided the same way: Terraform creates a
separate `hosts_dynamic` autoscaler and leaves that one field to the controller
(`ignore_changes`), because the provider has no data source that reads compute
quota usage. A value the controller leaves behind is one the quota enforces
anyway, so the stranding argument above does not apply to it. Scale-in is
unchanged — idle hosts still drain to `min_hosts`. `ci_pool_ceiling_hosts`
carries the ceiling with `source=quota:<METRIC>` (or `held:<reason>` on a tick
that could not read the quota and kept the last value), and a `pool-ceiling`
event reaches Cloud Logging when it changes. Switching an existing pool to
`null` replaces its autoscaler once (a destroy the apply guard asks an operator
to confirm). The controller's existing `roles/compute.instanceAdmin.v1` already
carries `compute.regions.get`, `compute.machineTypes.get` and
`compute.autoscalers.update`; nothing is granted for it.

It defaulted to `0` — off — until 2026-08-27, so that a rule which deletes
machines on nobody's trigger had a switch that stopped it without a rollback.
The switch is still there (set it to `0`), but it is no longer what you get by
saying nothing, because saying nothing is what everybody did: eleven of thirteen
pool declarations in this fleet never set the variable, so eleven pools could
not upgrade themselves at all. Every host in them had to be recreated by hand to
pick up a host-level fix — including #497, where the stale hosts were failing
live builds while `terraform apply` reported success. The bad-read risk that
argued for `0` is handled where it belongs: `recycle_decision()` skips on
`template=unknown` and on `registration=unknown`, so only a template positively
determined to be stale is ever acted on.

### The other way a host stops being repairable: capacity it cannot get back

The same cordon-then-retire path answers a second condition, and this one has
nothing to do with templates. `drain_host()` deregisters a host's agents one at
a time and stops the moment GitHub refuses one for executing a job — the 422
that is the mid-job guard. That refusal protects the running job. It does not
put back the agents already removed, and since agents here are not `--ephemeral`
and their unit is `Restart=no`, a deregistered slot **stays** deregistered: the
host goes on being counted for `slots_per_host` while fewer than that many can
take work. Re-registering needs `config.sh` and a fresh registration token, so
nothing on the host repairs it. The worker-gate arms of the same function are
worse, because they stop *after* the whole loop — every slot gone, host still in
service.

Measured on the Telnet pool 2026-09-04: one slot of four lost at 13:11:46Z to a
drain aborted by a job that arrived in the same tick, still missing 55 minutes
later, and recovered only because the host happened to go idle again and be
drained for an unrelated reason. Nothing was going to repair it — on a pool
sitting at its `min_hosts` floor, or one that never goes idle for the warm
window, that path never fires and the phantom slot lives as long as the host.

So a host whose registration reads `partial` and stays that way is recycled for
`capacity-lost`, on exactly the same bounded, never-interrupting sequence, with
the same `recycle_max_unavailable` budget and the same fail-safes — `unknown` is
still not a reason to delete anything.

**With hysteresis**, because `partial` is also a normal transient: `ci-slot-sweep`
stops a dirty slot's agent while it resets the workspace and starts it again,
ordinarily inside about ninety seconds. Ordinarily is not the bound — its unit
carries `TimeoutStartSec=900` on a 30-second timer, deliberately generous so one
wedged `docker` call cannot stop every later sweep on the host. A slot that *is*
coming back can therefore be missing for roughly 930 seconds. A recycle firing
inside that window would race the host's own repair and win, so the window is
`max(register_grace, 960s)`: the grace, because it is the same question `absent`
answers, and the floor, so a pool that lowered `register_grace` for faster
scale-in does not quietly buy host churn with it. The two numbers live in
different files, and `recycle-decision.selftest.sh` fails if the sweep's bound
ever grows past the floor.

Any reading other than `partial` — including `unknown` — clears the clock. A run
of blind ticks must never accumulate into a delete.

Two series make it observable. `ci_hosts_stale_template` climbs when a template
lands and falls back to zero as hosts are replaced; **stuck** above zero is the
state that was invisible on 2026-08-15 — alert on sustained non-zero, not on the
spike, because the spike is a release working. `ci_recycle_verdicts` counts
`cordoned` and `retired` per tick: `cordoned` climbing while `retired` stays flat
means the recycle is working and the hosts are not leaving — jobs that never end.
The same series also carries the three outcomes that say whether a cordon is
working: `cordon-held` (a slot refused with 422 — a job is finishing, normal),
`cordon-error` (the deregistration yielded no usable answer about the slot — a
401 or a 403 secondary rate limit answers about the controller's credential, a
5xx or a curl timeout answers nothing; either way the cordon is **blind**, not
busy, and these used to be reported as `held` and were therefore
indistinguishable from a healthy busy pool) and `cordon-no-progress` (a cordon older than an hour that removed
nothing this tick — the held slot keeps being handed work; see issue #948, which
this reports and does not yet fix).
The same series carries the refusals as `skip-<reason>`, published as a fixed set
including the zeroes, so every host the mechanism could have acted on is either
moved or named with the reason it was not. `skip-partial-grace` is the run-up to
a `capacity-lost` retirement: a host ticking there for a minute or two is a slot
sweep finishing, and one that stays there until it retires is capacity that never
came back.

### What is in the golden image, and whether it may ship

Every warm host in this fleet boots one artifact, and until now the only account
of its contents was `packer/ci-host-image.pkr.hcl` — which lists what was *asked
for*, not what apt resolved, and says nothing at all about whether any of it is
known-vulnerable. That gap has a measured cost already at one level up:
`node_major` sat ten months past its support window because nothing was in a
position to check it.

So the build now scans itself, in this order and for a reason:

1. **An SBOM of the finished filesystem** (`syft`, pinned and checksum-verified),
   after the cleanup step, so it describes what ships rather than what the build
   was holding. It is published to `_SBOM_BUCKET` **and** left on the image at
   `/opt/ci-image-sbom/sbom.spdx.json` — when something is disclosed next month,
   the question "is it in the image that pool is pinned to" has to be answerable
   from the running host, long after the build workspace is gone.
2. **A scan of that SBOM** (`grype`, likewise pinned).
3. **A verdict** — `scripts/ci/image-vuln-verdict.sh`, which is where the policy
   lives and is unit-tested against fixtures in this repo's own CI, because a
   rule only observable inside a forty-minute image build that nobody's CI runs
   is a rule nobody can change with confidence.

The verdict blocks only on findings **with an available fix**, at or above
`_VULN_FAIL_ON` (default `critical`), **in an installed distro package** (`deb`,
`rpm`, `apk` — or an artifact whose type the report does not state, which fails
closed and blocks). Failing on something nobody can act on is how a gate earns
an `|| true` within a month, and for anything `syft` found by reading a binary —
the kernel image, a Go module compiled into `dockerd` — `grype` has no distro
security data to consult, so it compares upstream version numbers and reports
every backported fix as missing. The first real run of this gate produced 273
blocking findings, and every one of the 273 was a match of exactly that kind.
They are still counted and named, as `off-distro`, and their **population is
enforced by identity**: the `(id, package)` pairs the image is known to carry
live in `docs/image-vuln-offdistro.txt`, seeded from a real scan, and a pair in
a later scan that is not in that file is a red build. A line may carry
`expires=YYYY-MM-DD` right after the package: past that date it no longer
covers its pair, and a scan still carrying it fails VULN3 naming the expired
line (#1682). So the gap this narrowing
leaves — a genuinely vulnerable module vendored into an image binary — is
bounded by *growth* rather than left open, without restoring a gate that goes
red on every backport. Pruning a line that stopped appearing never fails a
build; emptying the file turns enforcement off, which the gate's self-test
refuses. Exceptions go in
`docs/image-vuln-ignores.txt` and **carry an expiry date**: the day after it, the
gate goes red and names the entry, which forces the decision again rather than
letting the list grow quietly. A report that cannot be read, or that matched
nothing at all, is a **failure** — never a clean image.

It runs **before** the image is created, so a blocking finding means no image
exists, rather than an image that exists and is documented as unusable. The
report is downloaded to the build workspace *before* the failing check, because
an aborted build is exactly the one whose report somebody needs.

**This is the only way a Linux host is patched.** Hosts are ephemeral and are
replaced from the latest image, so `host-startup.sh` turns Ubuntu's own
unattended patching off at boot, before any slot unit starts: it stops, disables
and masks `apt-daily.timer`, `apt-daily-upgrade.timer`, their services,
`unattended-upgrades.service` and `packagekit.service` (whichever the image
carries), and zeroes `APT::Periodic` in `/etc/apt/apt.conf.d/`. An upgrade
already in flight at boot is waited out (bounded) rather than killed mid-dpkg.
Left on, `apt-daily-upgrade` fired about 28 minutes after boot and its package
restarts took every `ci-runner@N` and `ci-dockerd@N` down mid-job, with no way
back for agents whose one-shot env file was already consumed (#1480). A security
fix therefore reaches the fleet by rebuilding the image, never by a host
upgrading itself under running jobs.

**Windows is not covered.** `packer/ci-host-image-win.pkr.hcl` builds a very
different filesystem, and syft's catalogers would find almost nothing to
enumerate on it — an SBOM listing four packages would read as "the Windows image
is clean" while describing nothing. Saying so here is the honest state; giving
that image a real answer is separate work, not a line in this one.

## Isolation rules (not optional)

* **One repository per pool.** Warm hosts share caches between jobs; that
  sharing is the speed-up. Two repositories on one pool would let one
  repository's build read the other's caches, credentials and workspace
  remnants.
* **Fork pull requests never run on a warm host.** Untrusted code plus a warm,
  credentialed, reused machine is the whole attack. Route them to
  GitHub-hosted runners.
* **Never mount the Docker socket into a job container.** It is a
  host-root escape and it defeats the container boundary that replaced
  "destroy the VM".
* **The host service account is a job's service account.** Anything it can
  reach, a build can reach. Grant only: read the App key secret, write metrics,
  write logs.
* **The controller has its own identity, and it is not the hosts'.** Scale-in
  is the controller deleting hosts, which needs
  `roles/compute.instanceAdmin.v1`; on a shared account that role rides every
  host VM, so job code out of the container fence could delete the pool it runs
  on — other repositories' in-flight jobs included — or create instances with
  the host identity attached. `ci-runner-identity` creates `<account_id>-ctl`
  and puts the grant there; `ci-runner-host-pool` REQUIRES
  `controller_service_account_email` and rejects a value equal to
  `service_account_email`. It used to default to "reuse the host account", and
  every consumer took that default, so it is no longer a default at all.
* **Each slot is its own Linux user with its own rootless Docker daemon.** Slots
  used to share the `runner` account and the one system daemon, so a job that
  reached `/var/run/docker.sock` — which every job could, because that socket is
  how an agent creates service containers at all — could enumerate the sibling
  slots' containers, `exec` into them, and read their `GITHUB_TOKEN`, their
  workspace and whatever the credential broker minted for them; and because the
  host is warm, later jobs' too. The metadata fence never contained this: it
  blocks the metadata server, not the daemon. Now slot `i` runs as `ci-s<i>`,
  its daemon runs as that user with its socket in a 0700 `/run/ci-s<i>`, and the
  rootful daemon is masked on the host, so there is no shared socket left to
  reach (#10). The same split ends the shared `$HOME` that raced pnpm's store
  install between concurrent slots. **This requires image `v3-11-0` or later** —
  an older image has no `dockerd-rootless.sh`, and a host that boots one refuses
  to register rather than quietly putting every slot back on one daemon.
* **On a Windows pool, the isolation model is one local Windows account per
  slot — and there is no container under it.** Everything above about slot
  users, rootless daemons and the per-uid metadata fence is Linux. Windows has
  no container runtime on these hosts at all (the pool exists for a
  WiX/`signtool` packaging build, which needs the host's Win32 surface and is
  precisely what a Windows container breaks), and no working per-process egress
  filter either — an explicit block outranks every conflicting allow, and the
  one documented override needs IPsec the metadata server does not speak. So a
  Windows slot gets a private account, profile, workspace and TEMP, and the
  machine's system state below that — installed SDKs, the registry,
  `C:\ProgramData`, the certificate stores — is shared and persists across jobs.
  The boundary moves into IAM instead: the Windows host account is stripped to
  `roles/iam.serviceAccountTokenCreator` on the job account and **nothing** else
  — no Secret Manager, no metrics, no logs — because job code on a Windows host
  can mint a token for whatever that account is, and the host's boot probe
  proves it by asserting a 403 on both. Two consequences: `container:` and
  `services:` cannot run on a Windows pool and are refused by
  `scripts/ci/check-runner-policy.sh` (`RUNNER8`); and the first two rules in
  this list are not defence in depth there, they are the entire defence. Full
  residual: `docs/adr-windows-pool.md` §3A.
* **The Windows dependency cache is a real per-slot copy, and the three cheaper
  layouts are all unsafe here.** The split is the same shape as the Linux one —
  `C:\ci-cache` is the master, baked by the image, sealed to SYSTEM and
  Administrators with read-and-execute for the slot accounts and writable by
  none of them; `C:\ci\cache\<idx>\<tool>` is one private cache per slot and
  tool, copied from the master at boot by phase 7 of `windows-host-startup.ps1`,
  and it is what the slot's package managers are pointed at. What differs is the
  copy, and it is not a matter of taste:

  * A **junction** is one tree wearing K names. A read-only master means every
    package manager fails its first write; a writable one is the cross-slot
    channel with extra steps.
  * **NTFS hardlinks** — the Linux fallback of last resort — cannot work at all.
    A file's security descriptor lives on its MFT record, not on the directory
    entry, so *every hardlink to a file shares one ACL*. A slot's "own" copy
    would carry the master's ACL, could not be granted write for one slot alone,
    and granting it would grant it to all. On Linux this trade-off is a sysctl
    (`fs.protected_hardlinks`); on Windows there is nothing to trade.
  * **Block cloning** is a ReFS feature. The module provisions one 200 GB NTFS
    boot disk and no second volume.

  So each slot gets a real copy, and because K copies of a warmed tree is a real
  cost on a 200 GB disk, affordability is checked **per slot inside the loop**:
  the slots that fit are seeded and the rest run cold. Running out of disk
  halfway through the last copy is strictly worse than a cold cache — it leaves
  a partial tree that reads as a complete one, and it fails the *other* slots'
  jobs, which a cold cache never does.

  **Phase 7 is the one phase that fails open.** Every other phase ends in
  `Deny-Boot`. A host with no cache is slow; a host that refuses to register is
  missing, and the pool answers a missing host by queueing jobs. An image with
  no `C:\ci-cache` is therefore a supported image and needs no contract bump.

  **A Windows host hydrates from the snapshot, on the same terms as a Linux
  one.** Before the master is scanned and sealed, phase 7 fetches this pool's
  current snapshot and unpacks it over `C:\ci-cache` — same bucket, same
  `cache/<pool>/` prefix, same read-only grant, same age/size/free-space bounds,
  same one-budget-and-abandon rule, and the same verdict strings. Publishing is
  the same separate identity; a Windows pool publishes with a `windows-latest`
  job running `scripts/ci/build-cache-snapshot.ps1`
  (`docs/publishing-a-cache-snapshot.md`). Ordering is the design: the hydrate
  runs *before* `Protect-CacheMaster`, because what it writes is untrusted build
  input and the scan-and-seal is the gate that has to judge it, not something it
  arrives behind.

  Two Windows-specific pieces have no Linux counterpart. The staging and
  download trees are dropped through a reparse-point scan rather than
  `Remove-Item -Recurse`, because Windows PowerShell 5.1 — which is what runs
  the boot script — *follows a directory junction* on a recursive delete and
  removes what it points at (PowerShell/PowerShell#621, fixed in 6.0, never
  backported). And the master's own root is checked for hostility before
  anything is moved onto it, since the recursive scan that covers the rest of
  the tree runs afterwards, inside the seal.

  **And the Windows side reports it.** The boot script publishes the same five
  series a Linux host does, under the same names, on the same `generic_node`
  resource labelled `repo` and `pool`, so one alert policy and one dashboard
  cover both kinds of pool. Age and size are recorded *before* the bounds that
  may reject the snapshot, so a `too-old` verdict arrives with the number that
  produced it. The publish never denies a boot: it reads the instance token
  through the failing-open metadata helper, is bounded by the same HTTP timeout
  as everything else in phase 7, and skips cleanly rather than sending a request
  the API would reject whole.

  **The parent directories are SYSTEM's, not the slot's**, for the reason the
  Linux side states about `/var/lib/ci-cache/<idx>`: root never creates,
  renames or re-ACLs a name inside a directory an untrusted account controls.
  The layering is `C:\ci-cache` and `C:\ci\cache` and `C:\ci\cache\<idx>` all
  SYSTEM-and-Administrators, with the slot's `Modify` grant only on the
  `<tool>` leaves. The `.ready` marker sits one level *above* where a naive
  port would put it, in `<idx>`, precisely so a slot cannot forge it — phase 5
  reads that marker to decide whether to point ten environment variables at the
  tree. A slot has no ACE on `C:\ci\cache` or on its own `<idx>` and still opens
  `<idx>\npm` fine, because traversal is governed by `SeChangeNotifyPrivilege`
  ("bypass traverse checking"), which is granted to Everyone by default: a path
  is reachable when its **last** component grants access. That is already what
  makes `C:\ci\slots\<idx>` work, so it is the established pattern here rather
  than a new bet.

  **A warm cache is untrusted build input on Windows too.** `warm_cache_script`
  is arbitrary repo-supplied code running elevated in the build VM, and the tree
  it leaves behind is both ACL-walked and copied K times. The Linux scan refuses
  five things; three of them have no Windows spelling. Both of the two that do —
  the **reparse point** and the out-of-tree **NTFS hardlink** — are refused at
  build time and again at boot. They are one hazard in two shapes: a name in
  this tree standing for a file that is not. A hardlink needs no attribute to
  do it, so the second scan reads a link count through
  `GetFileInformationByHandle` and **counts** the names it can see against it,
  rather than forbidding a link count above one — a pnpm store and a `cp -al`
  both hardlink legitimately, entirely inside the tree, and the Linux side
  shipped the strict version once and had to withdraw it. At boot the probe is
  compiled lazily and only on the hydrate path, so a host with nothing to
  hydrate pays nothing; a host that cannot compile it starts cold rather than
  sealing a tree it could not check. `icacls`
  with `(OI)(CI)` follows a junction, so a junction aimed at `C:\Windows` is a
  read-and-execute grant applied *there* — and an ACL applied to the wrong tree
  is not undone by the next boot. `robocopy` follows one too, turning a cache
  seed into a per-slot copy of whatever it names. The root itself is scanned
  first, because a master that *is* a junction is the case where everything
  below it already belongs to another tree.
* **A job never inherits anything the previous job left in the slot.** The slot
  user is a normal Linux account, so its `$HOME` outlives every job the slot
  serves — and `setup-gcloud` persists whatever `google-github-actions/auth`
  produced as gcloud's *active* account. Nothing cleared it, so a deploy workflow
  left a deploy-capable identity in a home that the next pull-request job on that
  slot read as its own. Found because it also broke the thing nobody was
  watching: IntegrateIT's `pr-check` authenticates nowhere and expects the
  broker's ADC, picked up the stale external account instead, and ran with a
  permanently cold Turbo remote cache — a `token is expired` warning per cache
  call on every single run.

  A credential store is only the most visible thing a home carries, though: a
  `~/.gitconfig` naming a `core.hooksPath`, a line appended to `~/.bashrc`, a
  shadowing binary dropped in `~/.local/bin` and a previous workspace's
  `.git/hooks` are all *executed* by the next, unrelated job, and naming them one
  by one is a denylist that is wrong the moment a tool picks a new path. So the
  home is **replaced**, not cleaned: every pool runs a root-owned reset
  (`ACTIONS_RUNNER_HOOK_JOB_STARTED`, `..._COMPLETED`, and an `ExecStartPre` that
  covers an agent killed mid-job or a warm reboot) that empties the home and
  rebuilds it from a root-owned template, and takes the previous job's workspace
  and tool cache with it. Installed on every pool, including pools with no job
  service account, where an inherited credential is worst. A slot that cannot be
  shown to have been left clean fails its next job rather than running it.

  Removing files cannot certify isolation while a writer survives, so the reset
  **stops the last job's writers before it removes anything**: the containers it
  left detached, and then every process of the slot that is not the agent, the
  slot's own dockerd or this hook's own ancestry — `SIGTERM`, then `SIGKILL`.
  Only then is the home replaced, and only then is the slot marked clean. In the
  other order each step is correct and the sequence is not: a container
  bind-mounting the home, or a server a step backgrounded, can put a dotfile or
  a credential back *after* the wipe and *before* the marker. A writer that will
  not die withholds the marker, exactly as an unremovable container does. The
  one documented exception is a slot **held** by a live run: the run's own later
  jobs land back on it and are meant to find the stack the anchor brought up, so
  containers, tags and processes are spared until the hold expires — and the
  sweeper's teardown then runs the same reset with the hold gone.

  The one thing the reset deliberately keeps is the daemon's image store — that
  is where the warm layer lives, and deleting it would be a cold start per job.
  So what a job leaves there is pruned by *name* instead: at the end of every
  job, a local tag that carries no registry digest and whose image id is not in
  the boot-time baked manifest is untagged, with the layers left in place, so a
  rebuild is still warm. Without that, a job can tag or build any name it likes
  and the next job on that slot runs it while believing it fetched it — a local
  image by that name is resolved without ever contacting a registry, both by
  `docker run` and by a `FROM` in a later build (#233).
* **The remote BUILD cache is served by the host, so no repository wires one
  up.** A dependency cache saves downloading; a build cache saves building, and
  it dedupes across pull requests where a path filter only helps within one. The
  host runs a Turborepo remote cache against the project's cache bucket, under
  `turbo/<owner>/<repo>/`, and hands every slot `TURBO_API`, `TURBO_TOKEN` and
  `TURBO_TEAM` — a repository adds nothing to its workflows and holds no
  credential. That is the correction to the fault above rather than a separate
  feature: IntegrateIT's hand-built cache is what ran cold for weeks behind five
  warnings a run, and the fix that matters is that there is no longer anything
  per-repository to get wrong.

  **It is read-only to job code, permanently.** A turbo artifact is a tarball
  the next build unpacks into its output tree and reports as its own result, so
  a job that could publish one would hand every later build in that repository
  its output — the cross-slot channel the per-slot cache copy closes, and the
  cross-host one the snapshot bucket's read-only grant closes, re-opened with a
  better delivery mechanism. A host's grant is `roles/storage.objectViewer`
  conditioned on the repository's prefix; an upload from a job is accepted and
  discarded, because `turbo` reports a refused upload as a warning per artifact
  and a log full of those is the exact noise that hid the original fault. What
  fills the store is the default branch, published by an identity that never
  runs pull-request code.

  **One run's shards may share, in a namespace only that run reads.** A job
  whose `TURBO_TOKEN` is a GitHub Actions OIDC token for the audience
  `ci-turbo-cache` has its uploads stored under
  `turbo-run/<owner>/<repo>/<run_id>-<run_attempt>/`, named from the token's
  signed claims after the host verifies it (RS256 against GitHub's keys, issuer,
  audience, `exp` with 60 s clock skew only, `repository`, and `event_name` in
  `turbo_run_allowed_events` — never `pull_request_target`/`workflow_run`),
  create-only, and reads them back on a trusted miss. A consumer mints a fresh
  token immediately before each step that uses it; a step that outlives its
  token loses stored writes for its tail, never its trusted reads. The trusted prefix is always read first and stays viewer-only; the
  host's write grant is `roles/storage.objectCreator` conditioned on
  `turbo-run/<owner>/<repo>/`; the bucket deletes `turbo-run/` after two days;
  a run artifact never enters the host's hash-keyed disk copy. Any other upload
  is discarded exactly as before. How to opt in:
  [onboarding](docs/onboarding-a-repository.md).

  The whole layer fails open — a server that will not start, an unreadable
  bucket or an oversized artifact is a cache miss and a task that builds
  normally — and its port is `REJECT`ed on the primary interface, like the
  credential broker's, because it serves one repository's build output out of a
  bucket nothing off the host may read.
* **The metadata fence stops at port 80, and that is deliberate.**
  `169.254.169.254` is two services on one address: the metadata server over
  HTTP on port 80, and the VPC resolver on port 53. A container is handed that
  address as its only nameserver, so a blanket per-uid `REJECT` fences the token
  endpoint *and* takes name resolution away from every container a job starts —
  reported inside the container as `Temporary failure in name resolution`, which
  reads as a broken upstream registry rather than as host policy. Port 53 is let
  through per slot uid; port 80 is not, and the token endpoint still times out
  from inside a job's containers.
* **Each slot lingers.** A slot user never logs in, so it has no user systemd
  manager and no user D-Bus. `runc` asks systemd for a cgroup scope in
  `user.slice`; with no user manager to ask, it falls through to the system
  manager, which refuses an unprivileged caller with *Interactive authentication
  required*. Image builds keep working — buildkit needs no scope — and starting
  a container does not. `loginctl enable-linger` plus a per-slot
  `DBUS_SESSION_BUS_ADDRESS` is what makes the two agree. Linger starts the
  manager only at setup and at boot, so if it stops later, every `docker run`
  fails on `user-<uid>.slice/cgroup.controllers` while `docker info` stays
  healthy. The slot reset therefore re-asserts linger and restarts the manager
  before it marks a slot clean, and fails the slot closed if the manager will
  not come back.
* **The boot probe asserts the capability, not the daemon.** Both faults above
  left `docker info` answering, so a probe that only asked the daemon whether it
  was up passed on hosts where no job could run a container. It now also
  requires the slot's user bus and its `user@<uid>.service` cgroup to exist, and
  the slot user to resolve a name. It
  deliberately does not start a container: that would need an image, and would
  turn a registry outage into a fleet that refuses to register.
* **`/tmp` is per slot, and the slot's daemon shares it.** Slots are separate
  users on one host, so a workflow step naming a fixed path under `/tmp` —
  and CI scripts name fixed paths there constantly — creates it under whichever
  slot ran first, and every later slot gets `Permission denied` on a file it
  believes is its own. It reads as a bug in the repository rather than as host
  policy, and it moves between repositories with whichever slot got there
  first. Each slot's dockerd runs with `PrivateTmp=yes` and its runner agent
  joins that same namespace, so `docker run -v /tmp/x:/x` still mounts the file
  the step just wrote instead of an empty directory.
* **A slot is told its share of the host, because it cannot measure it.** Slots
  are separated by user, network namespace and container daemon — and
  deliberately **not** by CPU. There is no `CPUQuota`, no `cpuset`, no
  `MemoryMax` on the agent unit, so `nproc` inside a slot reports the whole
  machine: 16 on an `n2-standard-16`, whether that slot is alone on the host or
  one of four. That is the right default. A hard quota would stop a lone job from
  using an otherwise idle host, and the pool exists to make jobs fast; the
  kernel's fair scheduler already divides a *contended* host sensibly.

  What it breaks is the very common workflow line `--max-workers=$(nproc)`. Every
  slot sizes its worker pool for the whole machine, and K of them do it at once.
  Measured on the IntegrateIT pool, 2026-08-22: 4 slots on 16 vCPU, each test job
  budgeting 2 packages x 6 workers from a comment that still said "one CI job per
  VM" — up to 48 workers on 16 vCPU plus four database service containers, about
  3x oversubscribed. Nothing errors. The jobs are slow and their per-test
  timeouts start expiring, which reads as a flaky suite and gets "fixed" by a
  re-run that oversubscribes the host again.

  So the unit carries four variables, computed at boot from the host it is
  actually on:

  | variable | value |
  |---|---|
  | `CI_SLOT_VCPUS` | host vCPU / `slots_per_host`, floored at 1 |
  | `CI_SLOT_MEM_MB` | host memory / `slots_per_host` |
  | `CI_HOST_VCPUS` | the host's own vCPU count |
  | `CI_HOST_SLOTS` | `slots_per_host` |

  A workflow sizes from `CI_SLOT_VCPUS` and falls back to `nproc` when it is
  unset — which is exactly the over-subscription above, so the fallback is a
  compatibility path and not a resting place. Both host totals are published too,
  so a job that genuinely wants to reason about the machine does not have to
  guess which of the two numbers `nproc` gave it.

  This is advice, not enforcement: a job that ignores the variable still gets the
  whole host if the host is idle, and still competes fairly if it is not. Pinning
  it as a quota is a separate decision, and would cost the idle-host case.

* **The dependency cache is shared read-only and written per slot.** The tree
  splits in two. `/opt/ci-cache` — **from image `v3-12-0` on** — is the master:
  root-owned, stripped of group and other write, shared by all slots and writable
  by none of them. `v3-12-0` itself shipped that directory `drwxrwsr-x runner:ci`,
  which the host's own hostility scan refuses (a setgid bit, on the tree root),
  so every host on it ran cold. The host now normalises the master's root
  directory — that one entry, non-recursively — before it scans, so a fleet on an
  old image repairs itself at boot. Nothing *inside* the tree is ever repaired:
  a hostile entry there is still a refusal, because a scan that sanitises what it
  finds is not a gate. `/var/lib/ci-cache/<idx>/<tool>` is one private cache per slot
  and tool, owned by that slot user, copied from the master at boot, and it is
  what the slot's package managers are actually pointed at.

  **What separates one slot's cache from another's is `/var/lib/ci-cache/<idx>`,
  not the cache directory itself.** That parent is `root:ci-s<idx>` mode `0710`:
  root owns it, the slot's own single-member group is the only other principal
  that may traverse it, and nothing can list it. The tool directory inside it is
  `0700` too, but that mode is defence in depth and cannot be the bound — the
  slot *owns* it, and an owner may always `chmod 0777` its own directory. A job
  that did so on a world-traversable parent would leave its cache writable by
  every later job on every other slot, and a poisoned npm cache is executed by
  the next `npx` that reads it, as that slot's user, with that slot's token. The
  control has to sit on a directory the job cannot change, so it does.

  The master's seal takes `go-w` and deliberately **not** `a-w`. On a root-owned
  tree the owner write bit protects nothing — root ignores it — but `cp -a`
  preserves mode, so stripping it hands every slot a copy of its own cache with
  no write bit on any directory: `EACCES` on the first install, from the copy
  whose entire purpose is to make that install unnecessary.

  **The directory *above* those is root's, not the slot's**, and that is a
  security boundary rather than tidiness. Root creates, renames and chowns names
  in `/var/lib/ci-cache/<idx>` on every boot; if the slot owned it, the slot
  could swap any of those names for a symlink between root's test and root's
  call and have root re-own the target. The usual statement of this hazard —
  "`chown -R` follows symlinks, add `-h`" — is backwards on both halves: GNU
  chown walks physically as soon as `-R` is given, and the form that *does*
  dereference is the plain `chown u:g path`. No flag fixes that if the path can
  be substituted, so the invariant here is about who owns the namespace, not
  about which flags the call carries.

  **One shared writable tree was the obvious design and it is not defensible.**
  Every directory in a dependency cache is a place its own tool treats as
  already-verified input: `npx` executes straight out of the npm cache, Maven
  skips checksum verification for an artifact already in the local repository,
  pip does not re-hash a cached wheel, NuGet verifies signatures on restore from
  the feed and not on a package it has already extracted. So a tree several slot
  users can write is not a cache — it is a channel by which one job hands another
  job code to run, as that slot's user and with that slot's token, routing around
  the separate uid, netns and container daemon the rest of this page describes.
  "A pool serves one repository" does not rescue it: a fork's pull-request job
  and a `main` deploy job holding the release credential are the same repository
  and run *concurrently* on one host.

  **The copy is a real copy, not a hardlink**, which costs disk in exchange for
  ordinary single-user semantics — K slots hold K copies, so `slots_per_host`
  multiplies the cache's footprint and `boot_disk_size_gb` has to carry it.
  Hardlink seeding (`cp -al`) looks strictly better and is not: `fs.protected_hardlinks=1`
  lets an unprivileged process link a file only if it owns it or can *write* it,
  so the root-owned read-only inodes that make sharing safe are exactly the ones
  a slot may not link — and pnpm and uv hardlink out of their stores into the
  workspace as their normal mode of operation. pnpm degrades to a silent full
  copy, uv can fail outright. Each slot owning its own copy removes the question.

  **Which caches are wired is a shorter list than it looks.** Ten are:
  npm, Yarn, pnpm's store, Go's *module* cache, pip, uv, Maven, NuGet, Composer,
  and Terraform's provider plugin cache (`TF_PLUGIN_CACHE_DIR`, Linux hosts only).
  Two are deliberately left alone. `GOCACHE`, Go's build cache, is not safe for
  concurrent builds (golang/go#43645) and is a different directory from
  `GOMODCACHE`. Gradle's `GRADLE_RO_DEP_CACHE` requires that nothing writes to it
  while builds read it, which a slot's own live cache is not.

  The Actions tool cache (`RUNNER_TOOL_CACHE`) used to be on that list for the
  same reason — no locking at all (actions/toolkit#804), and the `setup-*` actions
  prune it as though they own it — and it is now wired, because the reason applies
  to *sharing one directory between slots* and not to seeding a per-slot one. See
  the next bullet.

  **The Terraform plugin cache only hits for a repository whose lock file has
  this fleet's `h1:` hash.** Terraform uses a cached provider only if it matches
  an `h1:` checksum in `.terraform.lock.hcl`. A lock file holding only `zh:`
  hashes (the registry's zip checksums) does not *fail*. On Terraform 1.15.2,
  tested 2026-12-09, `terraform init` skips the cache entry, downloads the
  provider as before and exits 0, with or without `-lockfile=readonly`. It just
  gets no benefit. To get the hit, lock the platform the fleet runs and commit
  the result:

  ```bash
  terraform providers lock -platform=linux_amd64   # add -platform=... for any other platform you use
  ```

  `TF_PLUGIN_CACHE_MAY_BREAK_DEPENDENCY_LOCK_FILE` is deliberately not set. In
  the same test it turned the `zh:`-only case from a cache miss into a failed
  init ("doesn't match any of the checksums recorded in the dependency lock
  file"). For a provider with no lock entry it would record only the cached
  package's hash, which other platforms can't use. The `h1:` check is also
  what makes a slot-writable cache of executables safe: a provider in it runs
  only if it matches the hash the repository committed. The cache is per-slot
  because Terraform says it "is not guaranteed to be concurrency safe". A job
  that runs several `terraform init`s *in parallel* should unset
  `TF_PLUGIN_CACHE_DIR` for them.

  Go gets no `GOFLAGS=-modcacherw`. Go writes its module cache read-only by
  design, because `go.sum` authenticates the module *zip* at download and the
  build then compiles from the extracted tree without re-hashing it — that
  read-only mode is the extracted tree's only protection, and per-slot caches
  make Go's own default both safe and sufficient.

  **A seeded cache does not behave like one the job downloaded itself, and the
  difference shows up as `EACCES`.** A slot's copy arrives with the seal's modes:
  every FILE read-only, every DIRECTORY writable, all of it owned by the slot.
  Adding, replacing and removing entries all work — those need write on the
  parent directory, and it has it — but *rewriting a cached file in place* does
  not, and a job that does it gets a permission error on content it can plainly
  see it owns. `go clean -modcache` and `uv cache clean` are the reported cases.
  This is the correct trade rather than an oversight: `go.sum` authenticates the
  module *zip* at download and the build never re-hashes the extracted tree, so
  read-only files are the only thing standing between one job's write and the
  next job's compile. The workaround is one line before the command, and it
  always succeeds because the slot owns every file in the tree:

  ```bash
  chmod -R u+w "$GOMODCACHE" && go clean -modcache
  ```

  Do it in the job that needs it, not fleet-wide: the mode is per-slot and the
  host rebuilds it on the next boot either way.

  **A `container:` job gets no cache reuse.** These are systemd `Environment=`
  lines on the agent unit, and the runner passes only the workflow's own
  `container.env` (plus `HOME` and proxy vars) to `docker create` — nothing
  sweeps the worker's process environment into a job container. So a container
  job downloads its dependencies as before. It is not broken by this, just not
  helped: no variable reaches it pointing at a path it cannot write.

  **None of this can stop a host registering.** The cache layer fails open, alone
  among the boot steps here: a pool answers a *missing* host by queueing jobs and
  a *slow* host by being slow, so a cache fault is allowed to cost wall time and
  never capacity. On an image with no `/opt/ci-cache` the host emits no cache
  variables at all rather than variables pointing at a directory that is not
  there — the latter is a hard per-job failure, i.e. a missing speed-up turned
  into a broken pool.
* **The runtime toolchain is baked into the image and seeded per slot.** A
  `setup-node` / `setup-python` step resolves its version out of the runner's tool
  cache, and the runner's default tool cache is `<work>/_tool` — inside the tree
  the slot sweep empties between jobs. So every job re-downloaded the same pinned
  runtime from `github.com`: measured at **215s of 637s of job wall time** across
  an 11-job run, and a 93s `main-health` job wrapping a 10s type-check, which is
  the merge lane's throughput ceiling (#962).

  The image bakes the pinned runtime once, as an **archive** at
  `/opt/ci-tool-cache` — root-owned, mode `0444`, with its `SHA256SUMS` and a
  `MANIFEST` of `<tool>	<version>	<arch>	<archive>` rows taken at bake time.
  `/opt/ci/job-hooks/seed-tool-cache.sh` verifies that archive and extracts one
  private copy per slot into `/var/lib/ci-cache/<idx>/tools/<tool>/<version>/<arch>`
  plus the sibling `<arch>.complete` marker `@actions/tool-cache`'s `find()` tests
  for, and the agent unit is pointed at it with `RUNNER_TOOL_CACHE` **and**
  `AGENT_TOOLSDIRECTORY` (`HostContext.cs` reads the first, older agents the second;
  neither is inherited from anything, so both are set explicitly). That path is
  outside every `_work` and outside every `$HOME`, so **the sweep does not empty
  it** — the archive in `/opt` is what survives for the life of the host.

  **The slot's copy is rebuilt from that archive at every job boundary**, which is
  a security requirement and not tidiness. Moving the cache out of `_work` makes it
  the first slot-writable tree of directly-executed binaries to outlive a job: the
  runner's own `<work>/_tool` was inside the tree the reset renames away, so a job
  that rewrote `bin/node` lost it at the boundary. The seeder therefore runs from
  the reset on `completed` and `boot` (`started` would re-extract a tree that has
  already been replaced), moving the slot's copy aside *before* it reads the master
  so that "could not verify the master" cannot leave a job's leftovers in place. A
  job may write in the tree freely — the `setup-*` actions must be able to — and
  one local extraction, against the ~21s download it replaces, is the price of
  bounding that write.

  A read-only shared directory was the alternative and does not work: it turns
  every cache *miss* into `EACCES` rather than the download it should be, and
  breaks `npm i -g`, which writes inside the runtime's own tree. Making only the
  baked version read-only fails for a subtler reason — its parent has to stay
  slot-writable for a second version to be installed beside it, and a writable
  parent lets the slot rename the read-only tree aside. When the seeder gives up it
  leaves an **empty slot-owned** directory behind, because the agent unit already
  carries `RUNNER_TOOL_CACHE` and a missing directory there would fail the job
  instead of downloading.

  An **archive** rather than an extracted tree under `/opt/ci-cache` for two
  reasons: a Node install is full of relative symlinks (`bin/npx` →
  `../lib/node_modules/npm/bin/npx-cli.js`) which the master's hostility scan
  refuses outright, and a single file with a recorded digest spares root a
  recursive `chown`/`chmod` walk over a symlinked tree on every boot. It is the
  same shape `/opt/ci-images` already uses for content that gets executed.

  The master is **read-mostly and never written at job time**: root verifies and
  reads it — on every seed, not once per boot, because "it was good at boot" is not
  a statement about the bytes an extraction two hundred jobs later is about to run
  — and each slot writes only its own copy, so concurrent cross-slot reads are all
  that ever happens to it and there is no race to lose. The copy is writable
  and slot-owned on purpose — a job that asks for a runtime this image did not
  bake, or runs `npm i -g`, must get a download and not an `EACCES`.

  **A version mismatch must be loud, and there are three places it can be.** A
  baked version that disagrees with the one a workflow pins does not fail:
  `setup-node` silently downloads, exactly as it did before, so the image would be
  larger and the fleet no faster while every measurement looked unchanged. That is
  the repository's no-silent-fallback rule with a stopwatch attached, so each layer
  reports at the point it can actually tell:

  * **Bake time** — the provisioner checks the archive's digest against the pin
    *and* runs `bin/node --version` against the extracted tree. A version moved
    without its digest, or a digest that does not describe the version it claims,
    fails the image build.
  * **Boot** — a master that is missing, unverifiable, or not root-owned and
    slot-unwritable is refused by name, and the host logs which runtimes it did
    seed. It fails **open**, like every other cache step: a host without a tool
    cache is as slow as every host was before this existed, and a host that
    refuses to register is absent.
  * **Per job** — the slot sweep reports it. The only things in a slot's tool
    cache are what boot extracted and what a job wrote, and the `setup-*` actions
    write exactly when they *miss*, so a `<tool>/<version>/<arch>.complete` the
    MANIFEST does not name **is** a miss, and the log line names both sides:
    `TOOL CACHE MISS — a job put node 24.22.0 (x64) in its tool cache; this image
    baked node 24.21.0`. It is a report and not a control — the slot owns that
    directory and root only reads names in it — which is the right shape: a slot
    that lies about its own miss has chosen to be slow, and reaches nothing else.
    The report is bounded at 32 markers and the names are sanitised before they
    reach the log, because both the count and the text are the job's to choose.

  The pin itself lives in `packer/ci-host-image.pkr.hcl` as
  `tool_cache_node_version` + `tool_cache_node_sha256`, and it is the *build*
  toolchain — distinct from `node_major`, the system Node on `PATH` for
  `#!/usr/bin/env node` shims. It must be an exact `X.Y.Z`, because the tool cache
  resolves a version as a directory *name*: `"24"` bakes a tree nothing ever
  finds.

  **pnpm rides the same tree.** `tool_cache_pnpm_version` + `tool_cache_pnpm_sha512`
  bake one corepack install of the pinned pnpm as a `corepack v1 pnpm` MANIFEST
  row, so the seeder lands it at `<tools>/corepack/v1/pnpm/<version>` and the
  agent unit sets `COREPACK_HOME=<tools>/corepack`. A `packageManager:
  pnpm@<pin>` then activates from disk with no registry fetch. Before this every
  job re-downloaded pnpm, because corepack's default home is under `$HOME`, which
  the reset replaces per job; on 2026-12-20/21 a congested egress (#1911) made six
  IntegrateIT jobs on six hosts log `corepack could not fetch pnpm@9.15.0`, and
  five of them failed in setup. The bake checks corepack's recorded hash against the pin and runs
  `pnpm --version` with `COREPACK_ENABLE_NETWORK=0`, so a tree that still needs
  the network fails the image build, not CI.

  **This reaches a pool only when that pool recycles.** It is an image change, so
  it takes effect on hosts built from a template created after the apply; it
  cannot speed up a host that is already running.

* **A warm cache is untrusted build input.** A poisoned cache entry survives to
  the next job, which the old destroy-per-job model made impossible. Three
  bounds keep that survival finite. A pool serves one repository, so an entry can
  only reach jobs from the repository that produced it. The writable cache is per
  slot, so it reaches *later jobs on that slot* and never a job running beside it
  — that is the bound the rejected shared tree did not have. (The tool cache is
  narrower still: it is rebuilt from the verified archive at every job boundary, so
  nothing a job wrote there reaches even the next job on the same slot.) And it lives on the
  host's own disk: `/var/lib/ci-cache` is built at boot, survives a reboot, and
  dies when the instance is deleted, so a poisoned entry cannot outlive a
  recycle.

  Read the second bound precisely: agents are **not** `--ephemeral`, so "later
  jobs on that slot" includes a `main` deploy job holding the release credential
  running after a fork's pull-request job. That is not new — a slot's `~/.npm`,
  `~/go/pkg/mod` and `~/.m2` already persisted across jobs in its `$HOME` — and
  it is not what this layer changed. What this layer refused to do is widen it
  from *later* to *concurrent*, which is what one shared writable tree would have
  meant. Narrowing it further is an ephemeral-agent decision, not a cache one.

  The snapshot layer is that future layer, and it replaces the third bound with
  the explicit one: `cache_snapshot_max_age_hours`.
* **A host hydrates its cache from a snapshot, and never publishes one.** Set
  `cache_snapshot_bucket` and a booting host fetches this pool's current snapshot
  out of a shared `ci-runner-cache-bucket` and unpacks it over the baked master,
  so a scale-out under load does not hand every new host a cache as old as the
  image. The pool's host account gets `roles/storage.objectViewer` conditioned on
  `cache/<pool>/` — read only, this pool only.

  **Read only is the design, not a starting point.** A host executes job code, so
  a host that could publish a snapshot would let whatever one job left in a cache
  become the starting cache of every later host in the pool: the cross-slot
  channel the per-slot copy closes, re-opened across hosts and across time. A
  fork pull request would need to run once. Publishing belongs to a separate
  identity, and to a separate module: `ci-runner-cache-warmer`, a Cloud Build in
  the project that owns the bucket, fired nightly by Cloud Scheduler against the
  default branch. It has no key and is attached to no VM. It may create objects
  under its pool's prefix and may not overwrite them — no `storage.objects.delete`
  means "snapshots are written once" is enforced by IAM rather than trusted — and
  may replace exactly one object, the pointer. What it runs is
  `scripts/ci/publish-cache-snapshot.sh`, the same script by the same rules:
  dependencies installed from the default branch into an empty tree, scanned with
  the host's own rules, packed and uploaded under a name never reused. **The
  consuming repository adds nothing** — no workflow, no federation, no schedule —
  which is the difference from `ci-runner-cache-publisher`, the workload-identity
  path this supersedes and which remains for a build that cannot run in Cloud
  Build. A pool whose project has not added the warmer finds nothing and runs on
  the baked cache.

  The same run publishes the **build** cache, under `turbo/<owner>/<repo>/`, so
  the two halves of `4.4` are filled by one job. Turbo's local `<hash>.tar.zst`
  is the remote artifact byte for byte, so that publish is an object copy — the
  host-side cache server still has no write path in it at all.

  What arrives is inspected before any of it is trusted: it is unpacked into a
  staging tree outside the master, scanned by the same check the image build runs
  (links, device nodes, setuid, file capabilities, credential files), bounded by
  age, size and free disk, and then only the tool directories this host already
  knows about are moved in — a snapshot cannot introduce a new top-level name.
  The whole sequence runs against one budget (`cache_hydrate_budget_seconds`,
  60s) and every failure inside it returns, because the layer fails open like the
  rest of the cache path: a slow snapshot costs the first job a cold cache, a
  host waiting on one costs the pool a host.

## Telemetry

Every pool publishes the same series under `custom.googleapis.com/ci/`, on
a `generic_node` resource labelled `repo` and `pool`, through one publisher
(`scripts/telemetry.sh`). One fleet dashboard covers every repository with no
per-repo dashboard code.

**That prefix is load-bearing, and it is not just a dashboard.** The hosts'
autoscaler scales on `<prefix>/ci_demand`, and the alert policies select on
`<prefix>/...`. The controller writes it (`modules/ci-runner-controller`), the
pool reads it (`modules/ci-runner-host-pool`), and the two modules can be
instantiated independently — so Terraform does not make them agree. When they
disagree nothing errors: the MIG reports `targetSize 0` and `isStable: true`,
the autoscaler files a `MISSING_CUSTOM_METRIC_DATA_POINTS` status detail nobody
reads, and in `ONLY_UP` mode the pool stays at zero while every job queues.
`scripts/ci/check-metric-prefix-agreement.sh` is the join, and it covers the
alert policies too — the same split that stops the scaling also silences
`ci_poller_heartbeat`, the alert for a controller that went quiet.

**The pool.** `ci_demand` (queued **and** in-progress — counting queued alone
collapses to zero the moment work starts), `ci_demand_queued`,
`ci_hosts_running`, `ci_hosts_max`, `ci_hosts_draining`, `ci_slots_total`,
`ci_slots_busy`, `ci_host_idle_seconds_max`, `ci_queue_wait_seconds_max`,
`ci_job_running_seconds_max`, `ci_mig_target_size`, `ci_drain_verdicts{outcome}`,
`ci_orphan_registrations_reaped`, `ci_hosts_stale_template`,
`ci_recycle_verdicts{outcome}`, `ci_consolidated_hosts`,
`ci_consolidate_verdicts{outcome}`, `ci_poller_heartbeat`.

**The controller's own health.** `ci_tick_seconds`,
`ci_runner_list_blind_ticks`, `ci_demand_runs_skipped`,
`ci_outcome_runs_skipped`.

**What the controller spends on GitHub.** `ci_github_rate_limit` and
`ci_github_rate_remaining` are read off the rate-limit headers of the
controller's own responses; `ci_github_requests` counts every GitHub request a
tick made, `ci_github_not_modified` how many of them were answered
`304 Not Modified`, and `ci_cycle_seconds` is one full cycle, tick start to tick
start (`ci_tick_seconds` is the work alone, without the sleep). The limit and
the remainder belong to the App **installation** — every repository it covers
draws on one hourly budget. All five describe the controller's **row** (one
repository, however many pools it has), so they are published **once per row**,
under the row's first pool only; the row's other pools carry none of them, by
design. Sum `ci_github_requests` and `ci_github_not_modified` across pools (or
group by the `repo` label) for the fleet's spend — before this, a two-pool row
was counted twice. Read `ci_github_rate_limit` and `ci_github_rate_remaining`
with `max()`, never `sum()`: every row of one installation reports the same
shared budget. The two rate
gauges are **absent, not zero**, on a tick whose responses carried no rate
headers. The three run-list calls of the demand sweep (the queued and
in-progress lists and the unfiltered re-run page, each under its own cache
name) send `If-None-Match` and reuse the stored body on a 304, and so does each
run's jobs list (one
validator-and-body pair per run under `etag-jobs/`, pruned every tick to the
runs still listed); each tick that received one writes a
`github-rate` event (log `ci-controller`) saying across how many of them
`x-ratelimit-used` advanced, which is how to tell whether GitHub bills a 304.
One sample proves nothing, because other repositories spend the same budget —
read the distribution.

**The work, not the pool.** `ci_jobs_completed{workflow,outcome}` and
`ci_job_seconds{workflow}` — per-tick deltas on a gauge, so sum them over a
window rather than averaging, and read them next to `ci_poller_heartbeat`
because both are absent (not zero) when nothing finished.

**The cache hydrate.** `ci_cache_hydrate_verdict{verdict}`,
`ci_cache_hydrate_seconds`, `ci_cache_snapshot_age_hours`,
`ci_cache_snapshot_bytes`, `ci_cache_dirs_hydrated`. These are the one group the
**host** publishes rather than the controller, and once per boot rather than
once per tick — from a **Linux and a Windows** host alike, under the same names
and on the same resource, so one policy covers both. The two publishers are
different code (the Windows boot script cannot dot-source `telemetry.sh`) and
`scripts/ci/metric-contract.selftest.sh` fails if either stops sending a series
the other still does.
The reason they are host-published: the hydrate finishes before the runner agent registers, so the
controller never sees the machine it would be reporting on. Both accounts
already hold `roles/monitoring.metricWriter`, so this costs no new grant on a
machine that runs pull-request code.

They exist because the cache layer fails open on purpose. An expired snapshot, a
bucket that was never configured, and a pool whose every host times out on the
download are the same observable — jobs slower than they were, and nothing red
anywhere. Group `ci_cache_hydrate_verdict` **by its label**; the value is always
1 and means nothing alone. `hydrated` is the only good verdict, `not-configured`
is the correct steady state for a pool with no bucket (a host that could not
*read* its configuration says `no-metadata-server`, which is a different fact
and is alerted on), and everything else
(`no-snapshot`, `bad-pointer`, `too-old`, `too-big`, `too-big-expanded`,
`no-space`, `download-timeout`, `unpack-timeout`, `scan-refused`, …) names which exit was
taken. Age and size are recorded **before** the bounds that may reject the
snapshot, so a `too-old` verdict arrives with the number that produced it.

**The git object seed** (#1859, redesigned after #1876). A snapshot built with
`CACHE_GIT_SEED_REPO` (a `fetch-depth: 0` checkout) also carries the default
branch's FULL history as one pack. A Linux host turns it into a read-only bare
repository at `/opt/ci-git-seed` and points every slot at it with
`GIT_ALTERNATE_OBJECT_DIRECTORIES`, so a checkout fetches only the commits made
since the seed — over Private Google Access instead of the internet egress path.
Measured on a 28k-file monorepo with a seed one day (287 commits) behind: a
depth-1 fetch fell from 145.7 MB to 51.6 MB. It is never a shallow store: the
first seed was one commit deep and broke every depth-1 checkout (#1876), so the
publisher refuses a shallow or partial checkout, and the host walks the whole
history through ids it recomputed itself before lending anything. It fails
closed toward correctness — a missing, stale, shallow or corrupt seed boots the
host without it, never fails a job — and reports `ci_cache_git_seed{verdict}`
(Windows says `unsupported`). A workflow that sets
`GIT_ALTERNATE_OBJECT_DIRECTORIES: ''` opts out. Details:
[docs/publishing-a-cache-snapshot.md](docs/publishing-a-cache-snapshot.md#the-git-object-seed-optional-linux-pools).

**The action archive cache** (#1859). A snapshot built with
`CACHE_ACTION_ARCHIVES_REPO` also carries the tarball of every action the
repository pins to a full SHA (following pinned composite actions and reusable
workflows a bounded depth), in the runner's own layout. A Linux host moves them to
a root-owned, read-only `/opt/ci-action-archives` — never into a slot's writable
cache — and sets `ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE`, so the runner copies a
pinned action instead of downloading it. It fails open and reports
`ci_cache_action_archives{verdict}` (Windows: `unsupported`). Details:
[docs/publishing-a-cache-snapshot.md](docs/publishing-a-cache-snapshot.md#the-action-archive-cache-optional-linux-pools).

The full list is `metric_names` on the pool module; `scripts/ci/metric-contract.selftest.sh`
fails if the code and that output ever disagree, in either direction — reading
both startup scripts, because the pool publishes from two.

`ci_orphan_registrations_reaped` should sit at zero at steady state: a pool that
keeps reaping is losing hosts without going through the drain path.

`ci_queue_wait_seconds_max` and `ci_job_running_seconds_max` are the two halves
of a job's wall clock — how long it waited for a runner, and how long it has
held one. The second is what makes a wedged slot visible: when a runner agent
stops taking steps mid-job, GitHub still reports the job in flight and the
orphan reaper deliberately backs off from a busy runner, so nothing else in the
system can see it until the job's own `timeout-minutes` cancels it and fails a
required check. Threshold it per repository — there is no fleet-wide number that
is right for both a lint job and an integration suite — and alert on it together
with `ci_demand_runs_skipped`, because it rides the same sweep and is a lower
bound whenever that sweep ran out of budget.

`ci_demand_runs_skipped` covers budget truncation only, and there is a second
kind it cannot see. A workflow run can wedge in `queued` permanently — no API
call clears one; `cancel` and `force-cancel` both 409, `DELETE` and `rerun`
403 — and the queued-run page the sweep reads holds 50. Corpses accumulate and
never leave, so a repository that collects 50 of them pushes every real queued
run off that page: the sweep sees nothing to skip, publishes a clean demand of
0, and the pool sits at zero with every signal green. The sweep therefore asks
GitHub for runs created within `DEMAND_MAX_AGE` (6h) rather than filtering them
out after the fetch, which also stops each corpse costing a job-list call out
of the budget. Measured 2026-08-27, before the filter: Apigee-Portal 24 queued
of which 0 were real, IntegrateIT 31 of which 5 were real. The in-progress list
is deliberately not filtered this way — a long build can be older than the
window and still hold live work.

The window alone would also drop real work a pool outage held past it (#1466:
a Windows job queued while the pool's only host was dead was 6h21m old when the
pool came back, and the recovered pool sat at zero until a human re-ran it). So
a first attempt from the unfiltered queued page that is older than the window is
**offered** a host: for `DEMAND_STRANDED_GRACE` (1h) its queued jobs count as
demand, and the pool scales out for them. A real job is taken inside that hour;
one still queued after it was given a host and not dispatched, so it is spent —
logged as a corpse and never fetched again. A run with no jobs at all (the
measured corpse shape) is spent on its first fetch. Stranded runs are fetched
last, after in-progress work, so they never push live work past the budget. The
ledger (`stranded-runs` in the repository's state directory) is not durable: a
replaced controller offers each corpse one more hour.

`ci_poller_heartbeat` is published on every tick including a failed one:
"no data" there means the controller is down, which no other series can
distinguish from "the pool is idle".

`scripts/ci/ensure-alert-policies.sh --project <id> [--email <addr>]` brings one
project's policies up to the fleet's, idempotently. `ci-runner-apply-trigger`
can carry it as a build step that reconciles the policies on every apply, but
**that step is OFF by default since v5.150.1** (`manage_alert_policies = false`,
#1594): the owner does not want CI alert email, and a root turns it on only with
his explicit consent. Turning it off deletes nothing; it only stops recreating
policies that were deleted by hand. `--email` is optional and
omitting it adopts the channel the project already pages; an address is needed
only to bootstrap a project that has never had one, or to disambiguate a project
that has several. The step never fails the apply: a build account
missing `roles/monitoring.alertPolicyEditor` or
`roles/monitoring.notificationChannelEditor` gets a warning naming the roles.
Those two rather than `roles/monitoring.editor` (#548) — the step writes alert
policies and, on a project's first run, the one channel they point at, and
nothing else `editor` would also open up. It also writes one *log-based* metric,
which is a Logging object and not a Monitoring one, so it needs
`logging.logMetrics.create/get/list/update` as well — the whole custom role
`ciRunnerApplyLogMetrics`, not just `create`, because the script reads the
metric before writing it. **That is the grant #548 dropped by accident** (#978):
the script writes its log metrics before the policy loop and runs under
`set -e`, so five of the ten pool projects were syncing zero of fourteen
policies until 2026-09-20, including ones whose apply had been green
throughout.

**"Idempotently" is load-bearing, and it was aspirational until #625.** Updating
an alert policy closes its open incidents; the next evaluation opens new ones and
notifies. The apply runs hourly, so an unconditional rewrite mailed every
currently-true condition once an hour, describing nothing that had changed — the
alert flood IntegrateIT reported on 2026-09-02. A run against an up-to-date
project now writes nothing and says `unchanged` per policy. If you change a
threshold and the run still says `unchanged`, that is a bug in the comparison
(`policy_unchanged`), not a project that was already correct.

**Muting one pool without blinding the others** — `alert_muted_pools` on
`ci-runner-apply-trigger` (`--muted-pool` on the script) drops a named pool out of
every pool-scoped condition filter in that project. Reach for it when a pool is
known broken, already tracked, and pages continuously while the fix is being
proven. The obvious alternative, a Cloud Monitoring snooze, is scoped to the
*policy* rather than the pool: on this fleet several pools share a project, so
snoozing the one that is failing also blinds the ones that are fine.

A muted pool is **unwatched**, not fixed — it keeps publishing and keeps failing,
and simply stops being reportable. That is the failure mode this whole section
exists to prevent, so the mute is deliberately not silent: the exclusion is
visible in each condition filter and every muted policy's documentation opens by
naming the pool it stopped paging for. Take it out as soon as the fix lands. The
log-based egress policy is unaffected — it keys on `gce_instance` and carries no
pool label, so there is nothing to exclude on.

Two of the eighteen watch the
cache: *snapshot going stale* (`--cache-stale-hours`, 48 by default — set it
below the pool's `cache_snapshot_max_age_hours`, or the first notice anyone gets
is every host starting cold) and *hydrate failing on a configured pool*, which
excludes `not-configured` so it cannot page a pool that never wanted the layer.
Both are evaluated over a wide alignment window with no `duration`, unlike the
controller policies: their series appear once per boot, and asking a sporadic
series to hold a condition for ten minutes silences exactly the pool with few
boots and every one of them broken.

**Three of the thresholds are derived from the pool's own configuration, and a
pool that overrides either grace has to pass it here too** —
`--register-grace-seconds` and `--drain-grace-seconds`, defaulting to the
module's 600 and 900. *Queue starved* fires at `register_grace_seconds` plus one
alignment window, because a job arriving at a pool scaled to zero cannot be
served before a host has booted and registered: at the flat 600s it used to
carry, every cold start raced its own alert, and on Windows — where the module
floors the grace at 1200 — it fired at half the boot time the pool was
configured to permit. *Not scaling to zero* fires one window past
`drain_grace_seconds`, and only where `ci_pin_holds_honoured` is zero on the same
resource: pull-request host affinity holds a host warm deliberately, and such a
host reports exactly the idle seconds of one the drain loop forgot. *Tick
approaching the watchdog* sits at four fifths of the watchdog window rather than
half of it — half is the middle of the healthy range, not a precursor to
anything.

That mute on *not scaling to zero* is also its blind spot: a pin-hold veto that
never lifts keeps `ci_pin_holds_honoured` non-zero, so the policy stands down
for exactly the pool it should catch. Three pools sat full and idle that way for
weeks (#1384). Two policies close it (#1388):

* *Pool cannot reach zero* — `ci_pin_holds_honoured / ci_hosts_running >= 1`
  AND `ci_demand < 1`, matched on the pool's resource, both for 7200 s. The
  ratio is a `denominatorFilter` on an ordinary threshold condition, not MQL
  or PromQL, so `policy_unchanged` compares it like every other policy. It is
  `>=` because a TERMINATED host can be held without counting as running. 7200 s
  is the controller's `PIN_HOLD_MAX`: no hold outlives it unless a run renews
  it, and a renewing run is demand.
* *Hosts kept on an unverifiable guest-attribute read* — the part of a pool
  that the ratio cannot see, and beacon keeps, which never count as holds at all.
  The log-based metric `ci_unverified_host_keeps` counts the controller's
  WARNING `beacon-read-failed` and `pin-hold-veto` events. Each is sent once per
  host every 10 minutes while the failure lasts, so the policy sums over 1200 s
  and pages after 7200 s. Like *egress refused* it keys on the controller's
  `gce_instance` and `--muted-pool` cannot reach it.

One more watches the slots themselves rather than the pool:

* *A slot failed its reset (condemned, or refused clean)* — the host's own
  account of a slot it could not make clean (#1403). The reset, the slot sweep
  and the pin tools write through `logger`, and until #1403 nothing shipped a
  host's journal to Cloud Logging. Each Linux host now runs
  `ci-log-shipper.timer`: every 30 s it reads the journal from a saved cursor,
  matching only the tags `ci-slot-reset`, `ci-slot-sweep`, `ci-pin-hold` and
  `ci-pin-sweep` AND `_UID=0`, so a job cannot write a line of its own (it can
  still get text quoted inside a root line — see the metric below). It sends up to 200
  entries in one `entries:write` to the log `ci-slot-lifecycle` (labels `pool`,
  `host`), and moves the cursor only on an accepted write. An outage delays
  lines but does not lose them. The log-based metric `ci_slot_reset_failures`
  counts *is not the socket it listens on*, *reads as foreign*, *refusing to
  call this slot clean* and *taking it out of service* (the condemn line; not
  "condemned", which the recovery line also says). Each is one full `say`
  sentence, anchored at both ends and paired with the tag that writes it, not a
  phrase search: some root lines under these tags quote text a job chose (a
  tool-cache directory name, the slot daemon's error, an argument passed to
  pin-hold), and a bare phrase let those forge a page. The self-test plants each
  phrase in all three places and proves none matches. The policy fires on any
  one in 10 minutes. It keys on the host's `gce_instance`, so `--muted-pool` cannot
  reach it. `ci_slots_missing` still catches a condemned slot as lost
  capacity, 30 minutes later and without the reason.

  The same shipper also sends a second, small class to the log `ci-host-units`
  (#1480: google-guest-agent, `user@*`, `ci-dockerd@*` and `ci-runner@*` restart
  together ~5 minutes after boot, and the cause was only in the host's journal).
  It is exactly: PID 1's lines (`_PID=1`, which a job cannot forge) whose `UNIT` or
  message names google-guest-agent, `user@N`, `user-runtime-dir@N`, `ci-dockerd@`,
  `ci-runner@`, systemd-logind or dbus, or that are manager-level (`Reloading
  requested from client PID …`, `Received SIG… from PID …`, `Requested transaction
  …`, `A stop job …`, `Job …/stop|start|restart|reload …`); plus every line
  systemd-logind and dbus write themselves. The entry carries `UNIT`, `JOB_TYPE`,
  `JOB_RESULT` and `_SYSTEMD_UNIT` next to the message. A unit's own output is
  never read (the runner units carry job output). Lines outside that set advance
  the cursor and are not sent.

Together those three were most of the mail this fleet produced. Measured over the
week to 2026-08-29 across the three projects that have these policies, they
opened 184 incidents — 368 notifications — of which the great majority were the
pool behaving exactly as configured; replayed against the same seven days, the
thresholds above open 97.

The residual *queue starved* incidents on `ci-runner-host-iit` were not
starvation and were not, as this section first claimed, wedged queued runs
either — the sweep filters queued runs to the last six hours, so it never sees
those. `ci_queue_wait_seconds_max` and `ci_job_running_seconds_max` were
reporting **seconds since UTC midnight**. `collect_demand()` writes a `-` into a
stamp column when a run has no job in that state, since a tab-separated field
cannot be empty, and `date -d -` exits 0 and returns today at 00:00:00 — as do
`date -d 0`, `date -d Z` and `date -d ''`. Both stamp loops now test the token's
shape before parsing it; `date` is a natural-language parser, not a validator,
and its exit status was never the guard it looked like. Because the accumulator
is a high-water mark the sentinel buried every real sample rather than joining
them, so after roughly 00:10 UTC neither gauge could report anything true until
midnight (#518).

One more watches the egress record. `modules/ci-runner-network` logs the runner
firewall rules, so a refused outbound connection is now an entry rather than a
test client hanging until the job times out; a log-based metric counts those and
*egress refused* pages on a sustained run. The refusals are the alertable half.
The **allowed** destinations are the interesting half and no threshold can
express them — "somewhere new" is not "more" — so they are a diff instead:

```
scripts/ci/egress-destinations.sh --project <id> --fail-on-new
```

reads the window, keys each destination by the owning network rather than the
address (`as:36459|US|443` — a CDN rotation is one destination, a rented VPS is
a different ASN on the first packet) and reports anything absent from the
project's committed baseline under `docs/egress-baselines/`. A new destination
is then a pull request adding a line, reviewed by somebody who knows whether the
pool should be talking to it. `--update-baseline` seeds a pool's first one, and
seeding it is an act of review rather than a formality.

## Layout

```
modules/ci-runner-network/       the per-project firewall posture (no NAT),
                                 and the log of where the pool connects out to
modules/ci-runner-cache-bucket/  where a pool's cache lives between hosts
modules/ci-runner-cache-warmer/  the only identity that WRITES either cache:
                                 a nightly build of the default branch
modules/ci-runner-apply-trigger/ the unattended apply, as the project's OWN Cloud Build
modules/ci-host-image-trigger/   the golden image, rebuilt by a merge instead of by hand
modules/ci-runner-utility-host/  one always-on host, one repository per slot,
                                 for short gatekeeper jobs (docs/adr-utility-host.md)
modules/ci-runner-host-pool/     the module consumers reference
  scripts/drain-decision.sh      pure scale-in rule (unit-tested)
  scripts/orphan-decision.sh     pure registration-reap rule (unit-tested)
  scripts/recycle-decision.sh    pure host-retirement rule (unit-tested)
  scripts/host-startup.sh        registers K agents; installs nothing
  scripts/controller-startup.sh  poll, publish, drain
  scripts/telemetry.sh           the single metric publisher
packer/ci-host-image.pkr.hcl     the golden image; repo-agnostic
scripts/ci/image-vuln-verdict.sh what the image may ship with (unit-tested)
docs/image-vuln-ignores.txt      the dated exceptions to that
scripts/ci/lane-decision.sh      pure CI-lane rule (unit-tested)
scripts/ci/select-tests.py       changed files -> the tests to run first (T1);
                                 one adapter per language (unit-tested)
scripts/ci/run-selection.py      runs a selection's targets with their runner
scripts/ci/diff-coverage.py      changed lines no selected test executed (T1 gate)
scripts/ci/narrowing-state.py    nightly decision: T2 package-level or closure
scripts/ci/merged-result-scoped.sh  the scoped set, re-run by the merge lane
scripts/ci/tiered-rollup.sh      when a tiered run adds up to green (unit-tested)
.github/workflows/tiered-ci.yml  the reusable T0 -> T1 -> T2 workflow
.github/workflows/ci-measure.yml  weekly CI metric per fleet repository (CI_MEASURE_REPOS)
.github/workflows/selection-miss.yml
                                 nightly: did a full run fail a test T1 skipped?
scripts/ci/measure/              repo-agnostic PR CI cost collector + analyzer
scripts/ci/                      self-tests
docs/onboarding-a-repository.md  how to put a NEW repo on the fleet
docs/github-app-permissions.md   the App's permissions: who grants each, how,
                                 and how each one fails without saying so
.github/workflows/merge-lane.yml the merge queue consumers call, in place of
                                 Mergify (docs/merge-lane.md)
scripts/ci/merge-lane-decision.sh
                                 what the lane may merge, and why (unit-tested)
scripts/ci/check-runner-policy.sh
                                 which pool a job may claim, and for how long
scripts/ci/check-action-pins.sh  every third-party action pinned to a commit
scripts/ci/check-workflow-permissions.sh
                                 what a job may do to the repo, stated not inherited
scripts/ci/check-checkout-history.sh
                                 a full-history checkout's partial clone, opt-in per job
scripts/ci/check-e2e-policy.sh   does a consumer's browser suite report honestly, and fast
scripts/ci/egress-destinations.sh
                                 where the pool connected out to, diffed against
                                 a reviewed baseline
docs/egress-baselines/           that baseline, one file per project
docs/ci-workflow-gates.md        those gates: rules, flags, how to adopt
docs/ci-lane-model.md            the lane contract consumers adopt
docs/ci-tiered-model.md          the tiered-CI contract: T1 impact before T2
docs/ci-selection-record.md      the per-run selection record and the miss check
docs/ci-measure.md               measuring a repository's PR CI cost
docs/ci-pr-shared-infra.md       one host per workflow run, one infra stack
.github/workflows/shared-infra-anchor.yml
                                 the anchor itself, published once — consumers
                                 call it rather than copying its body
.github/actions/shared-infra-db/ the shared stack's URL, or a throwaway when the
                                 anchor degraded and published none
docs/examples/pr-shared-infra.yml  the consumer side as one workflow — the file
                                 a consumer copies, gate-checked on every run here
docs/adr-pr-host-affinity.md     the decision behind that contract
docs/ci-merge-queue-baseline.md  one CI run per PR: the queue config + gate
docs/ci-optimization-catalog.md  the fleet audit behind that contract
packer/warm-cache/                optional baked caches, chosen per pool
.github/actions/playwright-ui/   the steps a repo's browser suite runs
docs/ui-testing-on-the-fleet.md  running Playwright UI tests on the fleet
.github/actions/release-image-signing/
                                 sign and verify a product's release images
                                 from its own release job
docs/release-image-signing.md    its inputs, why composite, pinning
```

## The CI lane model

This repository also publishes *how much CI a pull request deserves*, for the
same reason it publishes the pool: the rule had been re-derived in four
repositories with four different path lists, and two of them evaluate it inside
a `runs-on: [self-hosted, ...]` job — so a documentation-only pull request
claims a pool slot in order to decide it has nothing to do.

`scripts/ci/lane-decision.sh` is that rule as a pure function, asserted by
`scripts/ci/lane-decision.selftest.sh` on every change here. Three lanes:
`none` (no self-hosted job at all), `partial` (affected areas), `full` (diffs
whose blast radius is not visible in the diff — lockfiles, Dockerfiles,
workflows, infrastructure, migrations).

Consumers adopt it by tag, never by copying — see
[`docs/ci-lane-model.md`](docs/ci-lane-model.md) for the four adoption
requirements and the order they must be done in. The audit that produced it,
with per-repository measurements, is in
[`docs/ci-optimization-catalog.md`](docs/ci-optimization-catalog.md).

## One host per workflow run, and one infrastructure stack on it

Status: **accepted, landing phase by phase**. The decision is
[`docs/adr-pr-host-affinity.md`](docs/adr-pr-host-affinity.md); the contract
consumers adopt is
[`docs/ci-pr-shared-infra.md`](docs/ci-pr-shared-infra.md), whose delivery table
is the record of what is live. No consuming repository changes until phase 7,
and a repository adopting the shared stack needs `slots_per_host >= 2`.

The lane model bounds how much CI a pull request deserves. Nothing bounds
*where* it lands, and issue #205 measured what that costs: 12 concurrent slots
against ~25 jobs for one Apigee-Portal pull request, with three to four pull
requests in flight — queue waits of 291 s and, worse, unrelated required checks
displaced from 139 s to 406 s because nothing associates a job with the pull
request that asked for it.

Three rules follow from fixing that, and they are one decision:

* **A workflow run's self-hosted work runs on one host.** An affinity label
  (`host-<instance-name>`, registered at boot by both pools) plus an **anchor
  job**: the run's first fleet job goes out unpinned, and publishes the host it
  landed on for everything downstream to pin to. No API call, no token, no lease
  store — and the host is demonstrably alive, because a job of yours is on it.
  A host older than the contract is a **supported answer** that degrades to
  today's unpinned behaviour, because a label naming a host that is not there is
  a pull request that queues for 24 hours. The unit is a workflow *run* because
  job outputs do not cross runs; "one host per pull request" is what a
  repository gets once its `pull_request` CI is one workflow, which is the first
  step of adoption.
* **Infrastructure is brought up once per pull request**, by one job, and
  shared. `services:` is per-job by construction and is what this replaces.
* **A Windows job reaches that stack over the VPC.** Slots have separate network
  namespaces, so a sibling slot's `127.0.0.1` is not the owner's; the stack is
  published into a per-slot host port band, DNAT'd to the host address, and
  reached at that address by siblings and by the Windows host alike. The Windows
  pool still gets **no container runtime** — that decision
  ([`docs/adr-windows-pool.md`](docs/adr-windows-pool.md) §4) was reconsidered
  here and re-affirmed. Reachability, not a runtime.

`RUNNER9`/`RUNNER10`/`RUNNER11` in `check-runner-policy.sh` will assert the
three, opt-in by flag until adoption completes — a gate that fails every
repository the day it merges is a gate disabled in every repository the day
after.

## One CI run per pull request

Mergify is gone from this repository. It validated a queued pull request on a
throwaway `mergify/merge-queue/<sha>` branch, which fired every `pull_request`
workflow a **second** time on the fleet, and the whole of the section that used
to live here was the rule that kept that second run down to one — `Tier 0`,
`Tier 1`, `MPC_MAX`, `BATCH_MAX`, and a gate that fourteen repositories copied
in to enforce it.

None of that has a job any more. The merge lane validates **in place**, on the
pull request's own branch: a branch already current with the base merges with no
second run at all, and one whose base moved gets exactly one re-run, on its own
branch, where a failure is the author's to read. There is no speculative draft
to bound, so there is no ceiling to configure and no gate to copy.

The two numbers that made the case are worth keeping. Green-to-merge latency was
**9 to 25 minutes** and never came down, because Mergify learns that CI finished
over a webhook it sometimes never receives; the first pull request the lane
merged by itself went in **14 seconds** after its last required check. And on
one consumer repository **87 of 122 queue-draft runs failed** at fleet setup
steps rather than on the diff — each one a terminal dequeue of a good pull
request, and each one a run this model does not perform.

[`docs/merge-lane.md`](docs/merge-lane.md) has the design, the two-variable
cutover, and the per-repository migration.

The lane is also where the fleet's **AI code review** now lands, rather than
after the merge. The vendor's own "review every new pull request" switch pays
for a review of every version of every branch — a branch that goes red twice
before it goes green costs three reviews, two of them of code nobody kept. So
that switch goes off and the request moves into the fleet: one comment, on a
successful CI completion, once per green head sha. The lane then holds the
merge until the reviewer answers — bounded, and the **only** gate in it that
fails open, because a Codex account out of credits never answers at all and a
fail-closed hold would stop every repository merging anything, indefinitely,
with nothing red to explain why. [`docs/ai-code-review.md`](docs/ai-code-review.md)
has the two arming variables, the caller, and the one thing an operator has to
turn off by hand in the reviewer's own account.

The lane leaves the head branch behind on purpose — a branch deleted seconds
after a squash merge is a branch nobody can cherry-pick from — so the tidying
is a separate daily job with its own arming variable and its own dry-run
default. This repository accumulated **256 remote branches in ten days**.
[`docs/branch-reaper.md`](docs/branch-reaper.md) has the rule, which deletes a
branch only when it was merged, has not moved since the merge, and the merge was
at least fourteen days ago.


## Is the fleet in the state the fleet intends?

Every gate above checks **this repository**. The four outages that cost the most
were all on the other side of that boundary — pools pinned to an old release, a
lane configured but never armed, a required check no workflow emits, wedged
queued runs hiding real demand — and they share a shape: **a repository in the
broken state looks exactly like a repository that is simply idle.**

[`fleet/repos.tsv`](fleet/repos.tsv) declares every repository in the account
and what it is supposed to be; `fleet-audit.yml` checks each one daily and
reports in both directions, so a repository nobody onboarded is a finding rather
than an absence. Every unknown is a finding too — the inverse of the reaper's
rule, because this one only reports, and "did not check" must never render like
"found nothing". [`docs/fleet-audit.md`](docs/fleet-audit.md) has the tiers, the
`fail:`/`warn:` split, and what an operator sets.


## Releasing a version

`VERSION` holds the tag this repository currently publishes. **The number may
move in the change itself, or in a later `chore(release): vX.Y.Z — <title>`
pull request that sweeps up everything waiting behind it. Both happen here, and
both are correct.** Of the last eight merges to main touching a released
surface — `modules/`, `scripts/` — four moved `VERSION` themselves and four
left it untouched to be swept up later. Either way the guarantee is the same:
the number moves within a bounded time, and the watchdog below is what bounds
it.

**Why there is no gate demanding the bump in the same pull request.** `VERSION`
is a single line holding a single number, and the next number is decided when
the branch is written rather than when it merges. Two pull requests in flight at
once both pick the same one; whichever merges second either conflicts or lands a
version that has already been published, and main goes red for every open pull
request until somebody sorts it out. A gate requiring every released-surface
pull request to bump would make that collision the *normal* path rather than an
occasional one. Deferring the bump is the escape from it — and its only cost is
that a merged fix is not yet a released fix, which is a question about elapsed
time and is therefore answered by a clock rather than by a pull-request check.

CI asserts that every module pin printed in the documentation names the version
in `VERSION` (`scripts/ci/docs-pins.selftest.sh`), so moving the number and
re-pinning the documentation happen in the same release pull request — the
README quickstart had otherwise sat three minor versions behind the fleet, in
the one line a new consumer is most likely to paste verbatim.

**What stops a deferred bump from becoming an omission.** Until the number moves
and `publish-tag.yml` advances the floating tag behind it, nothing a consumer
pins has changed, so a merged change has reached nobody. That delay is normal
and short: of the 120 released-surface merges
measured on this repository, 119 were published inside 53 hours. One was not —
it sat for nine and a half days, reaching no consumer, with every gate green,
and would have gone unnoticed if a later release had not happened to sweep it
up. The delay was never the defect; nobody noticing was.

So the daily [fleet audit](.github/workflows/fleet-audit.yml) asks it. It reads
the floating `v5` tag **from the API, never from a checkout** — `git fetch
--tags` does not move a tag that already exists locally, which gives a wrong
answer in both directions — lists the commits on main newer than that tag which
touch a released surface, and reports a failure when the **oldest** of them has
been waiting longer than 72 hours. That number is a ceiling on the wait, not a
target: a non-empty backlog under it is reported as compliant, with its size and
age attached, so a batch can be watched growing rather than met on the day it
crosses. An unreadable tag is a failure too, never an empty backlog. Override
the ceiling with the `UNRELEASED_BACKLOG_MAX_HOURS` repository variable; `0`
turns the watchdog off, and says so in the report rather than going quiet.

It is deliberately **not** a pull-request check. The condition becomes true
through the passage of time rather than through a push, so no push-triggered
check could fire on it — and a red default branch blocks and confuses every open
pull request, while a check that is red on states that are legitimate teaches
everyone to ignore it (see the note in `release-tag.yml`). The audit runs on a
schedule, posts to the audit issue, and reddens its own run only.

**The tag is created for you.** On every push to main, `publish-tag.yml` reads
`VERSION` and creates that annotated tag at the merge commit if it does not
already exist, then advances the floating major tag (`v5`) to it. Tagging was a
human step until v5.7.0 and it lapsed: tags stopped at v5.3.2 while `VERSION`
said v5.7.0, so v5.4.0, v5.5.0 and v5.6.0 merged, passed every gate, updated
every documented pin — and could not be pinned by anyone. Nothing went red,
because every gate that could have seen it compares the docs to `VERSION`, and
`VERSION` was right the whole time.

A published exact tag is never moved: it is what a consumer pinned. Only the
major tag floats, and it floats **forward only**. `publish-tag.yml` reads the
`VERSION` at the commit `v5` currently resolves to and refuses to move the tag to
anything older — a revert, a bad cherry-pick or a merge restoring an older
`VERSION` would otherwise walk the floating tag backwards, and that is a
fleet-wide downgrade that arrives at every consumer on its next apply with no
pull request anywhere and nothing red. An unreadable current version fails the
release rather than moving the tag blind; the next push to main retries it.

**The move is attempted only when it would change something.** A push that does
not bump `VERSION` finds the floating tag already at the object the exact tag
names, says so, and writes nothing — that call is the only one in the workflow
needing write access to a tag ref, and on 2026-08-15 six consecutive runs went
red on a `403` from it, five of them for a write that could not have changed
anything, over releases that had already been published correctly. A move that
*is* needed is attempted three times with the API's own response in the log, and
the tag is read back afterwards: a write that reports success and does not land
looks exactly like a published release until a consumer applies it. The workflow
is idempotent by construction and can be re-run by hand from the Actions tab
(`workflow_dispatch`), so recovering a release never means pushing a commit to
main for a non-release reason — and it refuses to run on any other ref, because
it tags the commit it runs on and a tag published at an unmerged commit can
never be taken back.

Consumers choose how they adopt:

| pin | adopts | costs |
|---|---|---|
| `?ref=vX.Y.Z` | when the repository opens and merges a bump | one pull request per release, per repository |
| `?ref=v5` | at its next `terraform apply` | nothing, and no review of what changed |

Either way a release does not repin anybody, and **nothing applies Terraform** —
a merged bump changes what the next apply will build, not what is running.

## Genericity

No customer, repository, project or region literal appears anywhere in this
repo. One image and one module serve every consumer; everything a host needs to
know about who it serves arrives as instance metadata at boot. A build flag
that made the image "the X image" would recreate, in the artifact, the drift
that vendoring created in the module.
