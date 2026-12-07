# `ci-runner-controller`

One control plane for **all** of a repository's runner pools.

## Why not one controller per pool

A repository that wants CI and merge-queue capacity on both platforms needs four
pools. Mergify validates a queued pull request by re-running the same
`pull_request` workflows on a `mergify/merge-queue/<sha>` branch, against the
same `runs-on` labels — at exactly the moment the CI pools are busy with the
next pull requests. That is the stall this exists to remove.

Four pools with a controller each is four controllers sweeping the **same**
repository's run list every tick. That does not divide: at the default 20s poll
it is 720 list calls an hour for one answer, against an installation budget all
four share, and the copy that meets the secondary rate limit blinds the rest.

This controller sweeps GitHub **once** per tick and then ticks each pool against
that one answer.

## Wiring

Each pool stays a `ci-runner-host-pool`, with its own controller turned off, and
hands this module its descriptor. Never write the table by hand — `mig` is a
*generated* name, and a wrong one produces a controller that lists an empty
instance group forever and reports a perfectly healthy, permanently empty pool.

```hcl
module "linux_ci" {
  source            = "git::https://github.com/Dima-Spectorr/ci-runner-infra.git//modules/ci-runner-host-pool?ref=v5.168.0"
  manage_controller = false
  # …
}

module "controller" {
  source = "git::https://github.com/Dima-Spectorr/ci-runner-infra.git//modules/ci-runner-controller?ref=v5.168.0"

  name  = "<repo>-controller"
  pools = [module.linux_ci.pool_descriptor, module.windows_ci.pool_descriptor]
  # …github app, network, service account
}
```

The module source must be a **git** source. It reads the decision scripts from
its sibling `ci-runner-host-pool` directory, which is on disk because a
`git::…//modules/x` source clones the whole repository; a registry or archive
source packs one subdirectory and would not carry it.

## Several repositories on one controller

Instead of `github_owner` / `github_repo` / `pools`, a controller can be given
`repos`: a list of `{ github_owner, github_repo, pools }` rows, each optionally
naming its own `queue_base_branch` and GitHub App. The VM then runs one process
per row — `ci-controller@<owner>-<repo>.service`, state under
`/var/lib/ci-controller/repos/<owner>-<repo>/` — and each is the loop a
single-repository controller runs. Exactly one of the two shapes; the plan
refuses both and refuses neither.

The rules that span inputs (which shape, unique pool names across the table,
unique slugs, label isolation inside each repository) live in the provider-less
`repos-table` submodule so `scripts/ci/multi-repo.selftest.sh --plan` can apply
it offline. The single-repository shape renders the metadata it always did, so
an existing consumer plans no change. A worked example is in
[docs/onboarding-a-repository.md](../../docs/onboarding-a-repository.md).

## Idle rows read GitHub less often

Every row of one controller spends the same GitHub App installation's hourly
budget, and a row reads the runner roster and three run lists on every tick
whether or not anything is happening. On 2026-12-07 twelve rows whose pools all
sat at zero hosts spent ~2400 of the controller's 3902 requests in half an hour,
and the installation ran dry before every hourly reset.

So a row is **idle** when, on its last tick, every pool listed zero hosts (a
listing that failed does not count), and its last full read found no demand,
skipped no run and saw no pinned job. An idle row skips the roster and the
demand sweep until `idle_poll_seconds` (default 90, 0 = off, at most 300) has
passed since its last full read. It still ticks every `poll_interval_seconds`:
hosts are listed, every series is published, and a pool that lists a host, or a
read that finds demand, puts the row back on reading every poll.

**The bound:** a job queued on an idle row is seen within
`idle_poll_seconds` + one poll cycle — under two minutes at the defaults. A busy
row (any host, any demand) reads every poll exactly as before.

To verify after rollout, compare `ci_github_requests` per pool before and after:
idle rows should fall to roughly a fifth. `ci_github_idle_skip` is 1 on every
tick a row skipped; a 1 on a row with `ci_demand` above zero is a bug.
`ci_github_requests` is a per-row number published under every pool of the row,
so read it with `max()` across a row's pools, never `sum()` — two pools of one
repository report the same requests once each.

## Watch this

`ci_pool_table_rejected`. A pool whose row the controller refused is simply
never ticked — it has no series of its own to go absent, and its autoscaler is
`ONLY_UP`, so it holds its last size indefinitely while every other pool on the
dashboard reads healthy. Compare the metric against the `pools_served` output.
