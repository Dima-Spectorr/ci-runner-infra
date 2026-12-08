# ci-runner-cache-warmer — inputs.
#
# The point of this module is that a repository configures NOTHING, so almost
# everything here has a default and the ones that do not are facts the caller
# already holds because it built the pool: the project, the region, the bucket,
# the pool name and the repository.

variable "project_id" {
  description = "GCP project that owns the trigger, the schedule and the warmer account."
  type        = string
}

variable "region" {
  description = "Region for the Cloud Build trigger and the Cloud Scheduler job. Both are regional and both must name the same one; the scheduler's URI is built from it."
  type        = string
}

variable "pool_name" {
  description = <<-EOT
    Name of the pool whose caches this warms — the same `name` passed to
    `ci-runner-host-pool`. It selects the snapshot prefix, `cache/<pool>/`, which
    is the prefix that pool's hosts read.
  EOT
  type        = string

  validation {
    # This value is interpolated into a CEL string literal on four IAM
    # conditions. A name carrying a double quote would close the literal and
    # could leave a condition that matches every object in the bucket — the
    # isolation between one pool's snapshots and another's rests on it. Same
    # charset ci-runner-host-pool validates for the same reason.
    condition     = can(regex("^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$", var.pool_name))
    error_message = "pool_name must be 1-63 characters, lowercase letters, digits and hyphens, starting with a letter and not ending in a hyphen."
  }
}

variable "github_owner" {
  description = "GitHub organisation or user that owns the repository being warmed."
  type        = string

  validation {
    # Reaches the build cache's object prefix AND the CEL literal on two of the
    # grants. A quote rewrites the condition; a slash moves the prefix, so the
    # warmer would write where no host reads. The charset is GitHub's own.
    condition     = can(regex("^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$", var.github_owner))
    error_message = "github_owner must be a GitHub login: 1-39 characters, letters, digits and hyphens, and neither starting nor ending with a hyphen."
  }
}

variable "github_repo" {
  description = "Repository being warmed, without the owner. One repository per warmer, because one repository per pool."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]{1,100}$", var.github_repo))
    error_message = "github_repo must be a repository NAME without the owner: 1-100 characters, letters, digits, dots, hyphens and underscores."
  }
}

variable "cache_bucket" {
  description = <<-EOT
    Bucket holding both caches: `cache/<pool>/` for the dependency snapshot and
    `turbo/<owner>/<repo>/` for the build artifacts. The same bucket
    `ci-runner-host-pool` reads from — pass it the output of
    `ci-runner-cache-bucket`.
  EOT
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$", var.cache_bucket))
    error_message = "cache_bucket must be a bucket NAME, 3-63 characters of lowercase letters, digits, dots, hyphens and underscores — it is interpolated into an IAM condition's CEL literal, so the charset is enforced rather than trusted."
  }
}

variable "account_id" {
  description = <<-EOT
    Base of this module's service-account ids: `-warm` for the account the build
    runs as, `-fire` for the one the schedule presents.

    Validated to 25 characters rather than truncated to them: the cap is 30, and
    two pools whose ids differ only after the 25th would silently resolve to one
    account holding both pools' grants.
  EOT
  type        = string

  validation {
    condition     = can(regex("^[a-z]([-a-z0-9]{4,23}[a-z0-9])$", var.account_id))
    error_message = "account_id must be 6-25 characters, lowercase letters, digits and hyphens, starting with a letter and not ending in a hyphen — `-warm` and `-fire` are appended and the GCP cap is 30."
  }
}

variable "branch" {
  description = <<-EOT
    Branch the warmer builds. The DEFAULT branch, and the security argument
    depends on it: cache content published from a branch a pull request can push
    to is cache content a pull request chose.

    A literal name, never a regex — `triggers.run` refuses one, and taking both
    a filter and a name as inputs would allow a state where the schedule fires
    on a branch the trigger does not watch.
  EOT
  type        = string
  default     = "main"

  validation {
    condition     = can(regex("^[A-Za-z0-9._/-]{1,255}$", var.branch)) && !can(regex("[*?\\[\\]^$]", var.branch))
    error_message = "branch must be a literal branch name, not a pattern: the trigger is fired through triggers.run, which refuses a regular expression."
  }
}

variable "schedule" {
  description = <<-EOT
    Cron schedule for the warm, in `schedule_time_zone`. Nightly by default,
    early enough that the first working-hours build reads a cache warmed against
    the branch as it stands.

    Recommended: "*/15 * * * *" (or hourly). The warm reads the pool before it
    builds, so a run with nothing changed is a replay plus a few metadata reads,
    and overlapping runs are safe: uploads are write-once and a 412 counts as
    already present.

    There is no "off" value. A warmer that never runs is the cold cache this
    module exists to end, and it would look exactly like a healthy one — which
    is the observable that hid the fault this whole layer answers. Use
    `disabled` if you genuinely need to stop it; that at least shows up in a
    plan as a trigger that is off.
  EOT
  type        = string
  default     = "0 4 * * *"
}

variable "schedule_time_zone" {
  description = "IANA time zone the schedule is read in. UTC by default so a fleet spanning regions warms at one moment rather than at each region's idea of 4am."
  type        = string
  default     = "Etc/UTC"
}

variable "scheduler_service_account" {
  description = <<-EOT
    Account the scheduler presents when it fires the trigger. Leave it null and
    this module makes one, `<account_id>-fire`, whose entire authority is "may
    fire a trigger" and "may act as the warmer".

    It is deliberately NOT the warmer. `cloudbuild.builds.create` cannot be
    scoped to a single trigger, so the account allowed to fire this build is
    allowed to fire every trigger in the project — and the warmer's build runs
    the repository's own dependency code.

    It must live in `project_id`: Cloud Scheduler mints its token through a
    per-project service agent, so a cross-project account fails at fire time
    with an error naming the agent rather than the account.
  EOT
  type        = string
  default     = null
}

variable "prepare_command" {
  description = <<-EOT
    How this repository installs its dependencies. LEAVE THIS UNSET.

    Unset, the warm works it out from the repository's own lockfile —
    pnpm-lock.yaml, yarn.lock, package-lock.json, or a bare package.json — which
    is the one statement about package managers a repository already makes,
    keeps current, and commits. Set, it is a claim in a Terraform root that has
    to stay true about a repository that can switch package managers without
    telling it, and a stale claim here does not fail an apply: it fails inside a
    nightly build, or succeeds and installs nothing, and both look from the
    outside like a cache that is merely cold.

    The detected install runs NO lifecycle scripts. That is not decoration:
    install-time scripts are the cheapest place to run code inside someone
    else's build, and this snapshot is unpacked as ROOT on every host in the
    pool. An override is where a repository accepts that trade in writing.
  EOT
  type        = string
  default     = null
}

variable "build_command" {
  description = <<-EOT
    The build whose artifacts are published. LEAVE THIS UNSET.

    Its output is not kept and its exit code does not fail the warm — only the
    files it leaves in `turbo_cache_dir` matter. Unset, the warm re-installs
    (detected the same way, and with lifecycle scripts, because this step exists
    to run the repository's own build) and then runs the `turbo_tasks` tasks
    through turbo with `--cache-dir` pointed at `turbo_cache_dir`, so where artifacts are
    written and where they are collected cannot drift apart.

    A repository with no turbo pipeline can set this to `true` and still get the
    dependency snapshot. An override is handed `WARM_TURBO_DIR` and
    `TURBO_CACHE_DIR` and must honour one of them.

    `$WARM_TURBO_DIR` in an override means what it says. It did not until
    v5.67.0: every `$` was doubled on its way into the step, which is Cloud
    Build's escape for the `args` field and is corruption in the `script` field
    this module uses — the shell saw its own PID followed by a literal. Measured
    (`8f91196b`, `f314e153`, 2026-08-26): the substitution pass does not read a
    `script` field at all, under strict substitution or loose, so nothing is
    escaped now. It is the same defect that made the default command publish
    nothing for months.
  EOT
  type        = string
  default     = null
}

variable "turbo_tasks" {
  description = <<-EOT
    The turbo tasks the default `build_command` runs, in one `turbo run`
    invocation. Unset (null) by default, which means: every task the
    repository's root turbo.json declares, except `cache: false`,
    `persistent: true` and names matching `turbo_tasks_exclude`. The build log
    says which tasks were included and which were excluded, and why.

    Set it only to override the derivation, for example for a task declared in
    a package-level turbo.json only, which the derivation does not read. An
    explicit list overrides `turbo_tasks_exclude` too. A task the warm does not
    run is never in the pool, so the pull-request job runs it cold every time.

    Ignored when `build_command` is set. Each entry is a turbo task name
    (`task` or `package#task`). The character set is limited to letters,
    digits and `: # @ . _ / -`, because the names are joined into a shell
    command line.
  EOT
  type        = list(string)
  default     = null

  validation {
    condition     = var.turbo_tasks == null ? true : (length(var.turbo_tasks) > 0 && alltrue([for t in var.turbo_tasks : can(regex("^[A-Za-z0-9][A-Za-z0-9:#@._/-]{0,127}$", t))]))
    error_message = "turbo_tasks must name at least one task, and each must be a turbo task name made of letters, digits and : # @ . _ / - only. The names are joined into the build step's shell command, so anything else could become a second command."
  }
}

variable "turbo_tasks_exclude" {
  description = <<-EOT
    Glob patterns (`*` and `?`) of task NAMES left out of the task list derived
    from turbo.json. Applied to the derived list only; an explicit
    `turbo_tasks` overrides it. Matched against the name after any `pkg#`.

    `["test*", "e2e*", "deploy*", "release*", "publish*", "*migrate*", "clean*"]`
    by default. Side-effecting tasks (deploy, release, publish, migrate, clean)
    must never run with the warmer's credentials. A test task that needs a database, a
    browser or another service fails on every warm (a failed task is never
    cached), and a slow one can push a shared warm past `build_timeout`. Set
    `[]` to warm every cacheable task — which ALSO re-enables deploy, release,
    publish, migrate and clean tasks; when overriding, keep those patterns.
    Matching is case-sensitive and by name only, so a side-effecting task with
    another name (e.g. `db:seed`, `upload`) must be added here.
  EOT
  type        = list(string)
  default     = ["test*", "e2e*", "deploy*", "release*", "publish*", "*migrate*", "clean*"]

  validation {
    condition     = alltrue([for g in var.turbo_tasks_exclude : can(regex("^[A-Za-z0-9*?][A-Za-z0-9*?:#@._/-]{0,127}$", g))])
    error_message = "turbo_tasks_exclude entries are task-name globs: letters, digits, * ? and : # @ . _ / - only. They are passed to the build step's shell command line."
  }
}

variable "build_node_max_old_space_mb" {
  description = <<-EOT
    V8 heap ceiling for the build step, in MiB, passed as
    `NODE_OPTIONS=--max-old-space-size=<n>`. Null by default, which leaves
    node's own default (sized from system RAM).

    Set it to the value the repository's own CI uses for the same tasks. A task
    that passes there and runs out of heap here is a task the warm never
    publishes, and turbo cancels the tasks queued behind it. Size
    `machine_type` to fit: concurrent tasks can each grow to this ceiling.
  EOT
  type        = number
  default     = null

  validation {
    condition     = var.build_node_max_old_space_mb == null || try(var.build_node_max_old_space_mb >= 512 && var.build_node_max_old_space_mb <= 65536 && floor(var.build_node_max_old_space_mb) == var.build_node_max_old_space_mb, false)
    error_message = "build_node_max_old_space_mb must be null or a whole number of MiB between 512 and 65536."
  }
}

variable "turbo_concurrency" {
  description = <<-EOT
    How many turbo tasks the default `build_command` runs at once, passed as
    `--concurrency`. It is also the divisor of the slot share the build step
    publishes (`CI_SLOT_VCPUS = nproc / turbo_concurrency`, floored at 1). Null
    by default, which is turbo's own default of 10.

    Set it so each concurrent task gets the memory a runner slot gives it: the
    machine's RAM divided by this number should match a slot's RAM divided by
    the tasks the repository's CI runs on it. Measured (IntegrateIT, every warm
    from 2026-11-26 to 2026-11-28): admin-api's type-aware lint ran 4 ESLint
    workers on `E2_HIGHCPU_32` (32 GB) beside nine other tasks and died with
    ERR_WORKER_OUT_OF_MEMORY, while the same 4 workers pass on a 16 GB runner
    slot running 4 tasks. A custom `build_command` must pass this value to its
    own turbo, or the published share describes a concurrency it does not use.
  EOT
  type        = number
  default     = null

  validation {
    condition     = var.turbo_concurrency == null || try(var.turbo_concurrency >= 1 && var.turbo_concurrency <= 64 && floor(var.turbo_concurrency) == var.turbo_concurrency, false)
    error_message = "turbo_concurrency must be null or a whole number between 1 and 64."
  }
}

variable "turbo_cache_dir" {
  description = <<-EOT
    Where turbo leaves its finished task artifacts. The default is turbo's own
    default inside a workspace, and the default `build_command` PASSES this
    value to turbo as `--cache-dir` — so this does not have to match anything
    the repository's own CI does, and a repository that builds with
    `--cache-dir=.turbo` still needs no override here. It only matters when
    `build_command` is overridden with something that ignores both
    `WARM_TURBO_DIR` and `TURBO_CACHE_DIR`.

    Each file there is `<hash>.tar.zst`, and the artifact a remote cache serves
    for `<hash>` is that same file byte for byte — which is why publishing is a
    copy and this module needs no write path in the host-side server.
  EOT
  type        = string
  default     = "node_modules/.cache/turbo"
}

variable "snapshot_max_bytes" {
  description = <<-EOT
    Refuse a dependency snapshot larger than this, as the publishing script's
    `CACHE_MAX_BYTES`. Its own default, restated here so the warm and the pools
    can be raised together: a snapshot over a pool's bound is not a slow
    hydrate, it is one every host in that pool silently refuses.
  EOT
  type        = number
  default     = 4294967296
}

variable "max_artifact_bytes" {
  description = <<-EOT
    Refuse to publish a single build artifact larger than this.

    It matches the host-side server's own bound by default. An artifact over
    that bound is served as a miss, so publishing one costs storage and answers
    no read; refusing it here is the cheaper half of the same decision.
  EOT
  type        = number
  default     = 536870912
}

variable "build_image" {
  description = "Image the dependency and build steps run in. Pin it: a floating tag turns an unattended nightly job into an unannounced toolchain upgrade, and the first thing it changes is what goes into the snapshot every host unpacks."
  type        = string
  default     = "node:22"
}

variable "cache_scan_allow_file" {
  description = "Repository-relative path to the credential-scan allowlist, whose commented digests name the dependency files the scan may excuse (a package's PEM test fixture, a README quoting a URL with basic auth). `null`, the default, uses `.github/cache-scan-allow.txt` if the checkout has one and no allowlist otherwise — so an ordinary repository sets nothing. A path named here must exist, because an allowlist that is not there excuses nothing and reads exactly like one that worked. `\"\"` disables the lookup."
  type        = string
  default     = null

  # The value is pasted into a single-quoted shell string inside a step that can
  # reach the metadata server and mint the warmer's write token, so it is checked
  # here rather than trusted: a quote ends that string, a `$` is read by Cloud
  # Build as a substitution key and refuses the whole build, and an absolute or
  # `..` path resolves outside the checkout the allowlist is supposed to come
  # from.
  validation {
    condition = var.cache_scan_allow_file == null || (
      length(regexall("['\"$`\\\\]|\\.\\.", coalesce(var.cache_scan_allow_file, "x"))) == 0
      && !startswith(coalesce(var.cache_scan_allow_file, "x"), "/")
    )
    error_message = "cache_scan_allow_file must be a repository-relative path with no quote, dollar, backtick, backslash or `..` — it is pasted into a shell string in a step that holds the warmer's write credential."
  }
}

variable "gcloud_image" {
  description = "Image the publishing and staging steps run in, pinned by @sha256 digest (#1614). Kept in step with ci-runner-apply-trigger's local.cloud_sdk_image by cloud-sdk-digest.yml."
  type        = string
  default     = "gcr.io/google.com/cloudsdktool/cloud-sdk@sha256:9e745f19cd0f43744d7e57e4158b1017d557d85ea585cf204cfd5153d06afbb8"

  validation {
    condition     = can(regex("^[^[:space:]\"'$`\\\\]+@sha256:[0-9a-f]{64}$", var.gcloud_image))
    error_message = "gcloud_image must be pinned by @sha256:<64-hex> digest (#1614); a floating tag lets the publishing environment change with nothing merged."
  }
}

variable "machine_type" {
  description = "Cloud Build machine type. A monorepo build on the default worker is the difference between a warm that finishes before the working day and one that is still running when the next fires."
  type        = string
  default     = "E2_HIGHCPU_8"
}

variable "build_timeout" {
  description = "How long one warm may take. Past it the build is killed and nothing is published, which is the right outcome: a warm that runs into the next one publishes write-once objects nobody asked for."
  type        = string
  default     = "3600s"
}

variable "github_connection" {
  description = <<-EOT
    2nd-generation Cloud Build connection to GitHub — a bare name or a full
    resource id. Null means the project uses 1st-generation triggers.

    This is a read of what the project already has, not a preference. The two
    are separate APIs, and a trigger built against the generation the project
    does NOT use is created without complaint and never fires.
  EOT
  type        = string
  default     = null
}

variable "github_repository" {
  description = "Existing `google_cloudbuildv2_repository` id to reuse. Leave null and this module registers one; pass it when another module (ci-runner-apply-trigger, typically) already registered this repository under the same connection, because registering the same remote twice is an ALREADY_EXISTS error rather than a no-op."
  type        = string
  default     = null
}

variable "name" {
  description = "Trigger name. Defaults to `ci-cache-warmer-<repo>`."
  type        = string
  default     = null
}

variable "disabled" {
  description = "Create the trigger but do not let it fire. The honest way to stop warming — unlike removing the schedule, it is visible in a plan."
  type        = bool
  default     = false
}

variable "alert_notification_channels" {
  description = <<-EOT
    Notification channels the warmer's own alert policy notifies, as full
    resource names (`projects/<project>/notificationChannels/<id>`), in this
    module's project. Optional: `[]` (the default) creates no alert policy and
    no log-based outcome metric — a failing warm then raises nothing, only a
    cold pool. Name at least one channel to have the alarm.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.alert_notification_channels : can(regex("^projects/[^/]+/notificationChannels/[^/]+$", c))])
    error_message = "Each alert_notification_channels entry must be projects/<project>/notificationChannels/<id>. Leave the list empty for no alert."
  }
}

variable "alert_stale_after_hours" {
  description = <<-EOT
    The alert fires when no warm has succeeded for this many hours (only
    when `alert_notification_channels` is non-empty). 36 by
    default: one missed nightly run plus margin. This condition — absence of
    success — is the guarantee; it catches a build refused at fire time, a
    schedule that stopped firing and a timeout alike, none of which needs to
    log anything. Raise it with a less frequent `schedule`.
  EOT
  type        = number
  default     = 36

  validation {
    condition     = var.alert_stale_after_hours >= 2 && var.alert_stale_after_hours <= 720 && floor(var.alert_stale_after_hours) == var.alert_stale_after_hours
    error_message = "alert_stale_after_hours must be a whole number of hours between 2 and 720."
  }
}
