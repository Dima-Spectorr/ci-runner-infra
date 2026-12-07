# The GitHub App the fleet runs as

Every pool in the fleet authenticates to GitHub as **one GitHub App**, not as a
PAT and not as a per-repository token. This page is the whole answer to "which
permissions does it need, who can grant them, and how do I know it worked" —
written because the answer previously existed only as a sentence in an
onboarding checklist, and because **every permission on this list fails
silently**. Not one of them fails an apply, fails a job, or turns a check red.

Two facts shape everything below:

* **A permission grant covers an installation, not a repository.** One App
  serves every repository selected in a given installation, so the grant is
  done once and lands on all of them — and a permission nobody noticed was
  missing was missing on all of them too. **The fleet is not one App.** There
  is more than one, so "we granted it" is only ever true of the installation it
  was granted on: check each root's own `github_app_id` /
  `github_installation_id` in its `terraform.tfvars` before assuming a repo is
  covered by a grant made elsewhere.
* **A permission added to an App is not granted until the installation accepts
  it.** GitHub treats the edit as a *request*. Until an owner approves it, the
  App behaves in every respect as though the permission had never been added.
  This is the single most common way this goes wrong: somebody edits the App,
  sees the new dropdown saved, and reasonably concludes they are done.

## What it needs, and what each one buys

| Permission | Level | The call that needs it | Without it |
|---|---|---|---|
| **Metadata** | Read | mandatory for every App | nothing works |
| **Administration** | Read & write | `POST /repos/{owner}/{repo}/actions/runners/registration-token`, `GET /repos/{owner}/{repo}/actions/runners` | **hosts cannot register.** The one permission here that fails loudly — a host boots, cannot get a token, and the pool serves nothing |
| **Actions** | Read & write | read: `GET /repos/{owner}/{repo}/actions/runs`, `GET /repos/{owner}/{repo}/actions/runs/{run_id}/jobs`; write: `POST /repos/{owner}/{repo}/actions/runs/{run_id}/cancel`, `POST /repos/{owner}/{repo}/actions/runs/{run_id}/rerun`, `POST /repos/{owner}/{repo}/actions/runs/{run_id}/rerun-failed-jobs` | without read: the controller sees no demand, publishes none, and the pool never scales out (reads on every chart as a quiet repository). Without write: a run pinned to a deleted host is never cancelled or re-run, and a job lost to a reclaimed Spot host is not re-run. Signalled: WARNING `pinned-run-unservable` events with `outcome` `refused-403` or `rerun-refused-403`; WARNING `preempted-job-not-rerun` with `outcome` `rerun-refused-403` |
| **Checks** | Read | `GET /repos/{owner}/{repo}/commits/{ref}/check-runs` | the merge-queue **parking detector** can never report. Signalled: `ci_parked_sweep_denied` non-zero, log `parked sweep: DENIED`, `parkeddenied` alert after 30 min |
| **Pull requests** | Read | `GET /repos/{owner}/{repo}/pulls?state=open` | same detector, one step earlier — log `parked sweep: cannot list open pull requests` |

### `Actions: write` — required since #490 (owner decision 2026-09-29)

**Why.** A job pinned to a host that no longer exists can never run. The
controller clears it the only way that works: it cancels the run, and once
GitHub reports it completed, it re-runs it in full (`POST .../runs/{id}/rerun`,
never `rerun-failed-jobs`), so the anchor job re-pins the run to a live host
(ADR [§2.6](adr-pr-host-affinity.md)). Both calls need `Actions: write`.

**What it enables in the controller.** At most one controller-initiated re-run
per run id, recorded in the controller's state directory. A run that is
unservable again after that is only cancelled, with a WARNING for a person. A
successful re-run is an INFO `pinned-run-rerun` event. The re-run is narrower
than "any cancelled run":

* **Only the attempt the controller cancelled**, and only if it concluded
  `cancelled`. If a person re-ran it in the meantime, or it finished on its own,
  the controller closes its record silently.
* **Only CI events: `push`, `pull_request`, `merge_group`.** Never
  `workflow_dispatch`, `schedule`, or any deploy-style trigger (`deployment`,
  `release`, `workflow_run`, `repository_dispatch`, ...). The goal is to unstick
  CI, never to replay old code. Those runs are cancelled with a WARNING.
* **Never when a newer run of the same workflow exists on the same branch.**
  That run is cancelled with a WARNING `pinned-run-superseded`.

**The write token is down-scoped.** Cancel and re-run are posted with a second
installation token, minted per controller with `repositories: [<its repo>]`
and `permissions: {actions: write}`. So a cancel or re-run can only ever reach
that one repository's runs. Every read keeps the ordinary installation token.
A missing grant surfaces at that mint as HTTP 422. A 403 on the POST counts as a
refusal only when its body says `Resource not accessible by integration` and
there is no rate-limit signal (`x-ratelimit-remaining: 0` or a `retry-after`).
Any other 403 is a rate limit, and a secondary limit can arrive with neither
header, so it is retried on a later tick. A
refusal falls back to a WARNING `pinned-run-unservable` event that names the run
and says to re-run it in full, which is exactly the behaviour before the grant.

**Spot pools also use it for `rerun-failed-jobs`.** On a pool with
`spot = true`, a job that failed with no failed step on a host the MIG no
longer has (or recreated after the job began) is re-run with
`POST .../runs/{id}/rerun-failed-jobs`, so the passed jobs are kept; a
host-pinned run gets the full `rerun` above instead. GitHub's
[permissions table for GitHub Apps](https://docs.github.com/en/rest/authentication/permissions-required-for-github-apps)
lists this endpoint under **Actions: write**, the same as `rerun` and `cancel`
(checked 2026-11-12), so it needs no new grant. It is posted with the same
down-scoped token. A refusal is a WARNING `preempted-job-not-rerun`. See
[scale-down-contract.md](scale-down-contract.md#jobs-lost-to-a-reclaimed-spot-host).

**Blast radius.** `Actions: write` lets this App, in every repository its
installation covers, cancel, re-run and delete workflow runs, dispatch
`workflow_dispatch` workflows, and edit Actions variables and settings — so it
can START workflows, and a started workflow runs the repository's code with the
workflow's own token. It still cannot change a repository's contents: no push,
no merge, no comment, no review. The App private key stays in Secret Manager,
readable only by the host service account and never by the account job code
runs as (the identity split below), so job code cannot use this permission.
That split is what makes the grant acceptable. **What it does not narrow:** the
controller's ordinary installation token is unscoped, so once the grant lands,
that token also carries `Actions: write` on every repository in the
installation. The controller only ever uses it for reads, but the capability is
there.

**Owner steps.** Exactly the procedure under [How to grant it](#how-to-grant-it):
the App owner sets **Repository permissions → Actions** to **Read and write**
and saves, then every installation owner **accepts** the request. Until the
acceptance, nothing changes, and the controller keeps emitting the 403 WARNING.

**`Contents` is no longer on this list**, and if your App still has it, revoke it.
It bought exactly one call — `GET /repos/{owner}/{repo}/contents/.mergify.yml`,
so a merge-queue pool could derive its own ceiling from the repository's Mergify
configuration. Mergify is gone from every repository in the fleet, the merge lane
publishes no concurrency for anything to read, and the derivation was deleted
along with it. That was the only path in the entire control plane that read a
repository's FILES.

Paths are written as GitHub documents them, so each one is directly usable —
`gh api repos/<owner>/<repo>/actions/runners` drops the leading `/` and `gh`
supplies the host, which is the shape the verification commands below use.

`Administration: read & write` is the level that makes some reviewers stop. It
is what GitHub requires to mint a self-hosted-runner registration token; there
is no narrower scope for it. It is also the reason the App private key never
leaves Secret Manager and is readable only by the host service account, never
by the account job code runs as — the identity split in
[`modules/ci-runner-identity`](../modules/ci-runner-identity/main.tf), enforced
in every consumer's CI by `scripts/ci/check-ci-runner-identity-split.sh`.

`Pull requests: READ`, and read only, is the second one worth stopping on —
because it used to be `read & write`, and the removal is the point.

The write existed for merge-queue stall recovery: the controller posted
`@mergifyio refresh` or `@mergifyio queue` on a pull request that was open,
green and going nowhere. Mergify has been removed from every repository in the
fleet and [the merge lane](merge-lane.md) replaced it, so the sweep, its
`gh_api_post` call site and the two alerts that watched it are all deleted.

**The App holds two writes: `Administration`, which buys exactly one thing, a
runner registration token, and `Actions`, which buys cancelling and re-running
a run pinned to a dead host (above).** Nothing on this list can change the
CONTENT of a consumer repository — it cannot comment, merge, push, edit a
branch, alter a review, or approve. That is worth more than the recovery it
replaced, and it is the state to keep the App in: every future request for a
content write on this identity should be answered with a separate App, the way
merge authority was.

Merge authority deliberately lives elsewhere. The merge lane's App is a
different identity with its own installation and its own blast radius,
precisely so that `Contents: write` never lands on the identity that self-hosted
job code runs beside. That argument is unchanged and is the reason this list
must stay free of any CONTENT write.

## Every token is down-scoped

What the App holds is the CEILING; no token the fleet mints carries all of it.
Every `POST /app/installations/{id}/access_tokens` sends a body naming the ONE
repository the pool serves (`ci-github-repo`, the same value the pool's
Terraform `github_repo` sets) and exactly the permissions its call path uses
(#1419). `Metadata: read` is implicit on every token.

| Token | Minted by | `repositories` | `permissions` | Calls made with it |
|---|---|---|---|---|
| host registration | `host-startup.sh` `gh_token register <slot repo>`, through `gh_token_cached` in each slot loop: reused for its ~1h life, re-minted under 5 min before `expires_at` or on a 401 (#1674) | `[<slot repo>]` | `administration: write` | `POST .../actions/runners/generate-jitconfig` and the runner `DELETE` — nothing else |
| host run status | `host-startup.sh` `gh_token run-status`, from `pin-run-status.sh` (root, called by the pin sweep while a hold is live, at most every 2 min) | `[<pool repo>]` | `actions: read` | `GET .../actions/runs/{run_id}` — whether the run holding a slot has completed; refused or failed keeps the hold to its TTL |
| controller general | `controller-startup.sh` `gh_token` | `[<pool repo>]` | `actions: read`, `administration: write`, `checks: read`, `pull_requests: read` | runs, run jobs, runner list + `DELETE`, registration-token, `pulls`, `check-runs` |
| controller general, narrowed | same, after a 422 on the set above | `[<pool repo>]` | `actions: read`, `administration: write` | the same, minus the parked sweep (which reports `DENIED`) |
| controller general, admin only | same, after a 422 on the pair above | `[<pool repo>]` | `administration: write` | runner list + `DELETE` (drain, cordon, orphan reap), registration-token; demand is blind |
| controller actions write | #1413's `gh_actions_token` | `[<pool repo>]` | `actions: write` | `POST .../runs/{id}/cancel`, `.../rerun`, `.../rerun-failed-jobs` |

The Windows pool mints nothing on the host: the controller writes the
registration token into the host's metadata (`ci-registration-token`).

**Why the host token matters most.** A pool host runs untrusted job code. The
installation token lives only in shell variables of root's slot loop (one cache
entry per scope, never a file), is
passed to curl through a process-substitution config (never argv, never a file
a slot user could open), and dies with that process. No slot user ever sees it; the just-in-time config it
buys reaches the agent through a root-only `EnvironmentFile`, never argv. Scoping it caps the damage of a leak anyway: without
a scope it would carry everything the App holds on every repository of the
installation — including `Actions: write` once that is granted.

**A refused scoped mint never widens.** GitHub refuses (HTTP 422) a mint that
asks for a permission the installation does not grant, or for a repository the
installation does not select, and returns no token.

* The **host** logs `installation token mint (...) refused: HTTP 422` and the
  boot fails: without `Administration: write` it could not register anyway.
* The **controller** treats `checks: read` and `pull_requests: read` as the
  optional grants they are (the table above): on a 422 it re-mints with the
  core pair only, sends a WARNING `gh-token-scope-narrowed` event naming the two
  permissions, and remembers that for an hour so a degraded installation costs
  one mint per call. The parked sweep then reports `DENIED`, as it did before
  scoping. A 422 on the core pair narrows once more, to `administration: write`
  alone (a second WARNING, `tier=admin`): demand goes blind, but draining,
  cordoning, orphan reaping and Windows registration keep working as they did
  with the unscoped token. A 422 even there is an ERROR `gh-token-scope-refused`
  and a blind tick. **No path sends an unscoped request.**

Adding a call to either script means adding its permission to that mint's
body and to this table; `scripts/ci/app-token-scope.selftest.sh` fails any mint
that sends no `repositories` + `permissions` body or asks for `actions: write`
outside `gh_actions_token`.

## One hourly budget, shared by every pool — size `max_hosts` against it

Every pool host and every controller of every repository calls GitHub through
the SAME App installation, and an installation has ONE hourly REST budget. CPU
quota is not the only ceiling on `max_hosts`: the pools' combined call rate
must fit that budget too, or every host pauses registering until the window
resets (#1672) and queued jobs wait for runners that cannot register.

The sizing rule, summed over every row (pool) on the installation:

    sum over pools of (jobs per hour × calls per job) + controller calls per hour  <  installation budget per hour

A job costs about four calls today: one `generate-jitconfig`, one runner
`DELETE`, and the withdraw / re-register traffic around it; before #1674 each
of the first two also paid a token mint. The controller's polling is the
other term, and it grows with the number of repositories, not with jobs.

**Measured on 2026-12-07** (installation 134564044):

| Quantity | Value |
|---|---|
| Installation budget | 5,650 requests / hour |
| When it ran out | every hour, around :15 — all hosts then paused registering ~20 min per hour |
| Controller calls, before #1776 | ~3,465 per 30 min (idle repositories polled every 20 s) |
| Host registrations | ~430–620 per 30 min, each paying a mint before #1674 |

The controller term dominated. #1776
(idle repositories poll every 90 s) cut the controller term; #1674 (one cached
token per scope per slot loop) removed the host-side mints. Neither raises the
budget, so a `max_hosts` increase is still a budget decision: estimate the
pool's peak jobs per hour × ~4, add it to the other pools' share, and keep the
total well under 5,650. The structural fix for a heavy pool is its own App
installation (its own budget), which only the App owner can create.

## Who grants it

Two different people may be involved, and the split is what makes this take
days instead of minutes:

1. **The App owner** — whoever owns the App itself. For an App owned by a
   personal account, that is only that account: there is no second maintainer
   and no team. For an org-owned App, an org owner. **This is the only party
   who can change what the App asks for.**
2. **The installation owner** — whoever owns the account the App is installed
   on (the account holding the repositories). **This is the only party who can
   accept a change**, and it is a distinct step from the first even when it is
   the same human.

In this fleet both are the account that owns the repositories, which is a
personal account — so the two roles collapse to one person, and the practical
consequence is a bus factor of one on every permission the fleet depends on.
Say so out loud when planning: nobody else can perform either step.

**To find out which App you are looking at**, take the numeric `github_app_id`
out of the consumer's `terraform.tfvars` and the `github_installation_id` next
to it. The installation's configuration page is
`https://github.com/settings/installations/<installation_id>` for a personal
account (Settings → Applications → Installed GitHub Apps → Configure), and it
names and links the App.

## How to grant it

**Step 1 — the App owner edits the App.**

Profile picture → **Settings** (or, for an org-owned App, the org's Settings) →
**Developer settings** → **GitHub Apps** → the App → **Edit** → **Permissions &
events** → Repository permissions → set the dropdown → **Save changes**.

Use the "Add a note to users" box. The note is what the approver reads in the
notification email, and "the pool cannot register a runner without this" is a far
better prompt to act on than a bare permission name.

**Step 2 — every installation owner accepts it.** GitHub emails each org owner
or user with the request; the request also appears on the installation's own
configuration page (the URL above). Approve it there.

Nothing takes effect until step 2 completes, on every installation. If the App
is installed on more than one account, each one accepts separately.

**Step 3 — nothing.** No apply, no restart, no redeploy. The controller mints a
fresh installation token routinely and the next one carries the new permission;
the demand sweep picks it up on its next tick, the parked sweep within one sweep.

## How to verify it actually landed

Three ways, cheapest first. Prefer the first — it verifies the thing you
actually care about, which is what the *controller* can do, not what a settings
page claims.

**1. Read the controller's log.** The controller logs every denial with the
status it got back. The controller VM's name is its MIG's name plus a generated
suffix, so resolve it first —
`gcloud compute instance-groups managed list-instances <mig> --region=<region>
--project=<project>` — and then:

```bash
gcloud compute ssh <controller-instance> --zone=<zone> --project=<project> \
  --tunnel-through-iap --command 'journalctl -u ci-controller -n 300 --no-pager'
```

The controller has no SSH ingress by default (#932): set
`iap_ssh_to_runner_hosts = true` on `ci-runner-network` and apply before this,
and set it back afterwards.

Look for `parked sweep: DENIED`, which names the status it got back — so a 403 is
distinguishable from a transient 5xx by reading the line. Silence is the pass.

**2. Read the metrics.** Every one of these is a fleet dashboard series:

* `ci_parked_sweep_denied` — non-zero is `checks: read` missing.
* `ci_demand` flat at zero on a repository that is plainly busy — `Actions:
  read`.

**3. Ask GitHub, if you hold the private key.** The permissions an installation
actually has come back on `GET /app/installations/{installation_id}`, which
needs a JWT signed with the App private key — a PAT gets `401 A JSON web token
could not be decoded`, and no `gh` login of any kind will answer it. The key is
in Secret Manager and reading it out to a laptop to answer a question is a
worse trade than reading the log above. Do this only when you are already
holding the key for another reason, and never write it to disk.

## When it breaks, this is what it looks like

| Symptom | Cause |
|---|---|
| Hosts boot and no runner appears in the repository's runner list | `Administration` missing or read-only |
| Pool never scales out; `ci_demand` is flat zero while jobs queue | `Actions: read` |
| `ci_parked_sweep_denied` non-zero, `parkeddenied` alert | `Checks: read` |
| Any of the above, immediately after somebody "granted the permission" | the installation never accepted it — step 2 |

The last row is worth its own sentence, because it is the one that costs an
afternoon: **a pending permission and an ungranted permission are the same
permission.** There is no partial state, no warning, and no difference in
behaviour. Check the installation page before you check anything else.
