variable "project_id" {
  description = "Project the controller VM lives in."
  type        = string
}

variable "region" {
  description = "Region the controller VM lives in. The POOLS it serves may be elsewhere — each pool's descriptor names its own region."
  type        = string
}

variable "zones" {
  description = "Optional zone pin for the controller. Empty means the first UP zone of var.region."
  type        = list(string)
  default     = []
}

variable "name" {
  description = "Name of the controller VM. One per repository in the single-repository shape, so a repository slug reads better here than a pool name; with `repos` it serves the whole table."
  type        = string
}

# --- the pools ------------------------------------------------------------------

variable "pools" {
  description = "The pools this controller serves, as ci-runner-host-pool `pool_descriptor` outputs."

  # `optional()` mirrors pool-table.sh column by column, and the defaults are
  # deliberately NOT restated here: an omitted key reaches the parser as an
  # absent field and the parser supplies the one default there is. Two copies of
  # a default is two answers to "how long before a host may be drained", and the
  # one that loses is always the one somebody read.
  type = list(object({
    name                     = string
    mig                      = string
    region                   = string
    runner_labels            = string
    slots                    = optional(number)
    min_hosts                = optional(number)
    max_hosts                = optional(number)
    drain_grace_seconds      = optional(number)
    register_grace_seconds   = optional(number)
    orphan_confirm_ticks     = optional(number)
    recycle_max_unavailable  = optional(number)
    host_os                  = optional(string)
    mints_registration_token = optional(bool)
    role                     = optional(string)
    beacon_interval          = optional(number)
    pin_orphan_grace_seconds = optional(number)
    # Per pool, not per controller (#948): this arms a mechanism that stops
    # runner agents, and it is rolled out one pool at a time.
    recycle_cordon_stops_agents = optional(bool)
    # The autoscaler's single_instance_assignment, so a recycling host can be
    # published as exactly one host's worth of demand. pool_descriptor carries it.
    jobs_per_host = optional(number)
    # Spot hosts: a failed job whose host was reclaimed is re-run (preempt-decision.sh).
    spot = optional(bool)
    # No configured ceiling: the controller derives it from the region's quota
    # each tick (pool_quota_ceiling). pool_descriptor sets it when max_hosts is null.
    max_hosts_dynamic = optional(bool)
  }))

  # EMPTY MEANS "THE `repos` TABLE IS IN USE", and only that. "At least one pool"
  # is still enforced — by ./repos-table, which is where both shapes are finally
  # in one place: a controller given neither is refused there, at plan, with the
  # message this variable used to carry.
  default = []

  validation {
    condition     = length(distinct([for p in var.pools : p.name])) == length(var.pools)
    error_message = "each pool name must be unique on a controller — the name keys the per-pool state arrays and the metric label, so a duplicate silently makes two pools into one and the second one's hosts are never drained."
  }

  # The parser refuses these too, per row and on the running VM. Refusing them
  # at plan time is the difference between a typo you fix now and a typo that
  # reaches a boot log nobody reads, on a pool that then looks idle forever.
  validation {
    condition     = alltrue([for p in var.pools : can(regex("^[A-Za-z0-9._-]+$", p.name))])
    error_message = "a pool name may use only letters, digits, dot, dash and underscore — it is interpolated raw into the JSON of every metric point and used as a glob when per-pool outcomes are separated."
  }

  validation {
    condition     = alltrue([for p in var.pools : contains(["linux", "windows"], coalesce(p.host_os, "linux"))])
    error_message = "each pool's host_os must be linux or windows."
  }

  validation {
    condition     = alltrue([for p in var.pools : contains(["ci", "merge-queue"], coalesce(p.role, "ci"))])
    error_message = "each pool's role must be `ci` or `merge-queue`. The table parser rejects any other value and a rejected row is a pool that is never ticked."
  }

  # LABEL ISOLATION, ASSERTED WHERE BOTH POOLS ARE FINALLY IN ONE PLACE.
  #
  # GitHub schedules a self-hosted runner by SUPERSET: a job asking for
  # [self-hosted, linux, gcp, Repo] runs on ANY runner carrying at least those
  # labels. So a merge-queue pool that also carried the CI pool's selector
  # labels would be dedicated in name only — every ordinary pull-request job
  # would be eligible for it, and the split that exists to stop the two
  # workloads starving each other would buy nothing.
  #
  # The property is mutual, and both directions fail silently in opposite ways:
  #
  #   queue labels ⊇ ci labels   the pools merge. Queue hosts serve ordinary
  #                              jobs, and the queue is starved by the very
  #                              pull requests feeding it.
  #   queue labels ⊆ ci labels   the queue cannot be addressed at all. Its jobs
  #                              ask for a label no runner carries and queue
  #                              against it forever rather than failing.
  #
  # It is a relation BETWEEN pools, which is why it could not live in the pool
  # module: one instance there cannot see the other. Here the whole table is one
  # variable, so the relation is checkable at plan time — before an instance
  # moves — instead of being a paragraph in a comment that an override edits out.
  #
  # `self-hosted` and the pool's own name are excluded on both sides. Every pool
  # registers its own name and every name is unique, so leaving them in would
  # make the difference set non-empty for ANY pair and the check vacuous — it
  # would pass on the addressing label while the selector labels were identical,
  # which is the exact failure it is here to catch.
  #
  # Compared lower-cased and trimmed, because that is how GitHub compares them:
  # `Repo` and `repo` are ONE label. This check once had a counterpart in
  # `check-runner-policy.sh` (RUNNER13) that asserted the same property over the
  # workflow ADDRESSING the pools; that rule retired with Mergify (#434), so
  # this plan-time validation is now the only place the property is enforced —
  # do not relax it on the assumption that the gate still catches it. Left
  # case-sensitive, two spellings of one pool
  # would read here as two pools, this check would pass, and the pools would
  # still merge at scheduling time — a green plan over the exact overlap the
  # rule exists to refuse.
  validation {
    condition = alltrue(flatten([
      for q in var.pools : [
        for c in var.pools : (
          length(setsubtract(
            setsubtract(toset([for l in split(",", c.runner_labels) : lower(trimspace(l))]), toset(["self-hosted", lower(c.name)])),
            setsubtract(toset([for l in split(",", q.runner_labels) : lower(trimspace(l))]), toset(["self-hosted", lower(q.name)])),
            )) > 0 && length(setsubtract(
            setsubtract(toset([for l in split(",", q.runner_labels) : lower(trimspace(l))]), toset(["self-hosted", lower(q.name)])),
            setsubtract(toset([for l in split(",", c.runner_labels) : lower(trimspace(l))]), toset(["self-hosted", lower(c.name)])),
          )) > 0
        )
        if coalesce(c.role, "ci") == "ci" && coalesce(c.host_os, "linux") == coalesce(q.host_os, "linux")
      ]
      if coalesce(q.role, "ci") == "merge-queue"
    ]))
    error_message = "a merge-queue pool and the CI pool on the same OS must each carry a selector label the other does not. GitHub matches a runner by superset: if the queue pool's labels cover the CI pool's, every ordinary job becomes eligible for the queue's hosts; if they are covered BY the CI pool's, queue jobs ask for a label nothing carries and wait against it forever. The queue pool carries its own label INSTEAD OF the CI pool's, never in addition to it."
  }
}

# --- what the whole repository shares ---------------------------------------------

# These are the reason one controller is worth building. Four controllers would
# each sweep the SAME repository's run list every tick — 720 list calls an hour
# at the default poll against an installation budget all four share, for one
# answer — and the copy that trips the secondary rate limit blinds the others.
variable "github_owner" {
  description = "Single-repository shape: owner of the repository whose runs this controller sweeps. Leave unset when `repos` is given."
  type        = string
  default     = null
}

variable "github_repo" {
  description = "Single-repository shape: the repository whose runs this controller sweeps. ONE — every pool in `pools` belongs to it. Leave unset when `repos` is given."
  type        = string
  default     = null
}

variable "github_app_id" {
  description = "GitHub App id the controller authenticates as. With `repos`, the default for every row that names none."
  type        = string
}

variable "github_app_installation_id" {
  description = "Installation id of that App on the repository. With `repos`, the default for every row that names none."
  type        = string
}

variable "github_app_private_key_secret" {
  description = "Secret Manager resource holding the App private key. With `repos`, the default for every row that names none."
  type        = string
}

# --- many repositories on one controller (#1486) ---------------------------------

variable "repos" {
  description = <<-EOT
    The repositories this controller serves, one row each. Give EITHER this OR
    the single-repository `github_owner` / `github_repo` / `pools` — never
    both; `./repos-table` refuses the plan otherwise.

    The VM runs ONE PROCESS PER ROW: its own systemd unit
    (`ci-controller@<slug>.service`), its own watchdog and its own state
    directory (`/var/lib/ci-controller/repos/<slug>`), where `<slug>` is
    `<owner>-<repo>` lower-cased. A repository whose sweep is slow or wedged
    therefore delays nobody else, and the watchdog and the health endpoint name
    the one that stopped. Hosts are still never shared between repositories.

    Per row:
      github_owner / github_repo   the repository.
      pools                        its pools, as `pool_descriptor` outputs —
                                   the same columns as `pools`. Pool names must
                                   be unique across the WHOLE table.
      queue_base_branch            optional; defaults to `queue_base_branch`.
      github_app_id, github_app_installation_id, github_app_private_key_secret
                                   optional; default to the controller-wide
                                   values, so a table whose repositories share
                                   one App installation names them once.

    Every row of one installation spends the SAME hourly GitHub budget, and
    nothing here divides it yet: size the table against
    `ci_github_rate_remaining` before adding the next repository.

    Empty (the default) is the single-repository shape. That shape renders the
    metadata it always has — no `ci-repos` key — so an existing consumer plans
    no change.
  EOT

  # Written `list(` and `object({` on separate lines on purpose:
  # scripts/ci/controller-module.selftest.sh reads the columns of the
  # single-repository `pools` type out of this file by the shape of its opening
  # line, and a second block opening the same way would be read as more of it.
  type = list(
    object({
      github_owner                  = string
      github_repo                   = string
      queue_base_branch             = optional(string)
      github_app_id                 = optional(string)
      github_app_installation_id    = optional(string)
      github_app_private_key_secret = optional(string)
      # THE SAME COLUMNS AS `pools` ABOVE, and scripts/ci/multi-repo.selftest.sh
      # fails when the two lists stop agreeing. A column added to one and not
      # the other is a setting that works for a single repository and is
      # refused — "an argument named X is not expected here" — in the table.
      pools = list(object({
        name                        = string
        mig                         = string
        region                      = string
        runner_labels               = string
        slots                       = optional(number)
        min_hosts                   = optional(number)
        max_hosts                   = optional(number)
        drain_grace_seconds         = optional(number)
        register_grace_seconds      = optional(number)
        orphan_confirm_ticks        = optional(number)
        recycle_max_unavailable     = optional(number)
        host_os                     = optional(string)
        mints_registration_token    = optional(bool)
        role                        = optional(string)
        beacon_interval             = optional(number)
        pin_orphan_grace_seconds    = optional(number)
        recycle_cordon_stops_agents = optional(bool)
        jobs_per_host               = optional(number)
        spot                        = optional(bool)
        max_hosts_dynamic           = optional(bool)
      }))
    })
  )
  default = []
}

variable "poll_interval_seconds" {
  description = "Seconds between ticks. One tick now sweeps GitHub once and then ticks every pool, so this is a per-repository rate, not a per-pool one."
  type        = number
  default     = 20
}

variable "idle_poll_seconds" {
  description = <<-EOT
    Seconds between ticks while the repository has no host and no queued or
    running job; doubled while the GitHub App's hourly quota is below a tenth,
    and capped at half the watchdog threshold (150s at the default poll). Every
    repository controller shares one App installation's quota with the hosts'
    per-job calls; on 2026-12-07 one fleet's idle repositories polling every 20s spent
    most of it, the quota hit 0 for 17-25 minutes of every busy hour, and no
    pool drained a host meanwhile. Set it equal to poll_interval_seconds to turn
    the back-off off. Costs up to this many seconds before an idle repository's
    first host is bought.
  EOT
  type        = number
  default     = 90
  validation {
    condition     = var.idle_poll_seconds >= 1 && floor(var.idle_poll_seconds) == var.idle_poll_seconds
    error_message = "idle_poll_seconds must be a whole number of seconds, at least 1."
  }
}

variable "demand_budget_seconds" {
  description = "Wall-clock ceiling on the demand sweep."
  type        = number
  default     = 45
}

variable "demand_fetch_concurrency" {
  description = <<-EOT
    How many per-run job lists the demand sweep fetches at once. The sweep costs
    one API call per unfinished run and spent them one at a time, so the runs a
    tick could examine was the budget divided by one round trip to GitHub —
    fewer runs than a busy repository has, and one controller here sweeps for
    every pool in the repository.

    An exhausted sweep is not visible as a failure: measured on
    ci-runner-host-iit on 2026-08-30, `ci_demand_runs_skipped` sat between 6 and
    24 on every tick while `ci_demand` reported 5-13 and all 21 runners were
    busy, so the autoscaler sized the pool against half its demand and jobs
    queued for hosts the metric never asked for.

    Clamped by the controller to 1..32; the ceiling is GitHub's secondary rate
    limit, which every controller on the installation shares.
  EOT
  type        = number
  default     = 8

  validation {
    condition     = var.demand_fetch_concurrency >= 1 && var.demand_fetch_concurrency <= 32 && floor(var.demand_fetch_concurrency) == var.demand_fetch_concurrency
    error_message = "demand_fetch_concurrency must be a whole number between 1 and 32: 0 would fetch nothing and report demand 0 for ever, and a value above 32 risks GitHub's secondary rate limit, which is shared across every pool controller on the installation."
  }
}

variable "queue_base_branch" {
  description = "The branch the merge queue admits. The controller compares every open pull request's base against it and reports one that is green and can never be queued (ci_prs_green_and_unqueued). Never a literal in the controller: a repository whose queue targets something else would otherwise read as entirely parked."
  type        = string
  default     = "main"
}

variable "queue_stall_after_seconds" {
  description = "DEPRECATED AND UNWIRED. Tuned the stall sweep that posted Mergify nudges; Mergify is gone fleet-wide and the sweep is deleted. Kept only so a root that still sets it plans instead of erroring — nothing reads it. Remove the assignment from your root, then this variable."
  type        = number
  default     = 600
}

variable "queue_stall_max_attempts" {
  description = "DEPRECATED AND UNWIRED. See `queue_stall_after_seconds`. Kept only so an existing root keeps planning; nothing reads it."
  type        = number
  default     = 3
}

variable "metric_prefix" {
  description = <<-EOT
    Custom-metric prefix. Series are labelled with `pool`, so all four pools
    publish under one prefix.

    This controller is the WRITER. Every reader — the hosts' autoscaler in
    `modules/ci-runner-host-pool`, the alert policies in
    `scripts/ci/ensure-alert-policies.sh`, the fleet dashboard — has to name the
    same prefix, and nothing in Terraform joins them, because the two modules
    can be instantiated independently. `scripts/ci/check-metric-prefix-agreement.sh`
    is that join; do not change this default without it.
  EOT
  type        = string
  default     = "custom.googleapis.com/ci"
}

# --- the VM ------------------------------------------------------------------------

variable "controller_autohealing" {
  description = <<-EOT
    Let the controller's managed group DELETE and rebuild the controller when a
    health probe says it is not answering.

    Off by default, deliberately. The group itself is always on and already
    rebuilds a controller that is deleted or whose VM is gone, which is the
    failure this exists for. This flag adds the probe-driven half, and a probe
    that cannot reach the controller — health-check ranges not open to its tag,
    a central firewall dropping them, the wrong port — reads a healthy machine
    as dead and loops: delete, rebuild, cannot reach, delete. That is worse
    than a pet, because a pet that is up stays up.

    The in-guest watchdog already restarts a wedged tick loop without deleting
    anything, so what this adds is the narrow case of a guest too broken to run
    its own watchdog.

    Turn it on only after confirming the health check reports HEALTHY against
    the running controller. The sequence is in docs/applying-runner-infra.md.
  EOT
  type        = bool
  default     = false
}

variable "controller_health_port" {
  description = <<-EOT
    Port the controller's liveness responder listens on when
    `controller_autohealing` is set. It answers 200 on /livez only while the
    tick heartbeat is fresh, so the probe distinguishes a stalled controller
    from a live one rather than merely confirming something is listening.
    Serving a `repos` table, one stale repository is named in the answer but
    does not fail it: only every repository stale, or one stale for twelve
    watchdog thresholds, does — its own watchdog restarts it first.

    With autohealing off nothing listens on it at all: the port is passed to
    the VM as an empty string and the responder is never started.
  EOT
  type        = number
  default     = 8008
}

variable "controller_machine_type" {
  description = "Machine type for the controller VM."
  type        = string
  default     = "e2-small"
}

variable "controller_image" {
  description = "Boot image for the controller VM."
  type        = string
  default     = "projects/debian-cloud/global/images/family/debian-12"
}

variable "service_account_email" {
  description = "Controller identity. Holds roles/compute.instanceAdmin.v1 over the host pools, so it must never be a pool's host or job identity."
  type        = string
}

variable "network" {
  description = "Network the controller attaches to."
  type        = string
}

variable "subnetwork" {
  description = "Subnetwork the controller attaches to."
  type        = string
}

variable "assign_external_ip" {
  description = "Give the controller a public address. Prefer Cloud NAT."
  type        = bool
  default     = false
}

variable "network_tags" {
  description = "Extra network tags for the controller VM."
  type        = list(string)
  default     = []
}

variable "labels" {
  description = "Resource labels applied to the controller VM."
  type        = map(string)
  default     = {}
}
