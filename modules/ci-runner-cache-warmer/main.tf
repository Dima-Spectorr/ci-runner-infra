# ci-runner-cache-warmer — the fleet-side identity that FILLS the caches a pool
# reads, so no repository has to.
#
# WHAT PROBLEM THIS CLOSES
#
# Two caches make this fleet fast, and until now both were the repository's job
# to fill:
#
#   the dependency snapshot   published by a workflow in the repository, running
#                             as `ci-runner-cache-publisher` through Workload
#                             Identity Federation. Four moving parts per repo: a
#                             workflow file, a WIF binding naming that exact
#                             file, a publisher account, and a schedule.
#   the remote BUILD cache    filled by nothing at all. The host serves reads
#                             (ci-runner-host-pool, turbo-cache-server.py) and
#                             refuses writes on purpose, so without a writer the
#                             store stays empty and every read is a polite miss.
#
# Per-repository wiring is the failure mode this fleet has already paid for: the
# one repository that hand-wired a build cache ran it stone cold for weeks while
# every run stayed green, because a cache that answers nothing looks exactly like
# a build that is merely slow. A capability every consumer opts into by hand is a
# capability most of them have wrong.
#
# So the fleet fills both. This module is a Cloud Build trigger on a schedule
# that checks out the repository's DEFAULT BRANCH, installs its dependencies,
# runs its build, and publishes what that produced: the dependency snapshot to
# `cache/<pool>/`, and the turbo artifacts to `turbo/<owner>/<repo>/`. A
# repository adds nothing, and a repository that already publishes snapshots by
# workflow can delete that workflow (see the README's migration note).
#
# WHY THE WRITER IS HERE AND NOT ON A HOST
#
# A host executes pull-request code. An identity that both runs job code and
# publishes cache content would let one pull request hand build input to every
# later build in the repository — the cross-slot boundary re-opened across hosts
# and across time. That argument is written out in ci-runner-cache-publisher and
# it has not changed; what changes here is only WHERE the trusted writer runs.
# Cloud Build, on the default branch, on a schedule, is an identity no pull
# request can reach.
#
# WHAT IT MAY DO — four grants, and each one is narrower than the obvious one
#
#   1. create objects under `turbo/<owner>/<repo>/`   (objectCreator)
#   2. read objects under the same prefix             (objectViewer)
#   3. create objects under `cache/<pool>/`           (objectCreator)
#   4. replace exactly `cache/<pool>/current`         (objectAdmin, one object)
#
# objectCreator carries create and NOT delete, and in Cloud Storage overwriting
# a live object requires delete — so "written once, never overwritten" stops
# being a convention and becomes something IAM refuses. That matters because the
# bucket's age bound is measured per generation: an object refreshed in place is
# a generation aged zero that never expires, and a poisoned entry inside it
# would be re-served forever. Grant 4 is the single exception, conditioned on
# one object name rather than a prefix, because the pointer must be replaceable
# to point anywhere.
#
# WHAT THIS DOES NOT PROTECT AGAINST, STATED PLAINLY
#
# The install and build steps run the repository's own dependencies, and every
# step in a Cloud Build can reach the metadata server and mint this account's
# token. A malicious dependency in the DEFAULT BRANCH's lockfile could therefore
# publish cache content of its choosing. That is a smaller step than it sounds —
# code in the default branch's dependency tree already runs on every host in the
# pool — and it is bounded by the grants above: create-only, in two prefixes of
# one bucket, for one repository. What it is NOT bounded by is a scrubbed
# environment, so do not add grants here on the assumption that the build steps
# are trusted. They are the repository's code.
#
# That is also why the account that FIRES the schedule is a second, separate
# identity that runs nothing: firing a Cloud Build trigger cannot be scoped to
# one trigger, so the account allowed to fire this one is allowed to fire the
# project's apply trigger too. Give that to the warmer and the bound above stops
# being true.
#
# The workflow-based publisher splits this into two jobs precisely because a
# GitHub OIDC token is exportable by anything in the job; that split does not
# translate to Cloud Build, where the credential is the build's own identity.
#
# Resources:
#   google_service_account            — the warmer, and the account that fires it
#   google_cloudbuildv2_repository    — the repo link, when the project is gen2
#   google_cloudbuild_trigger         — the build, manual-only, fired by the job
#   google_cloud_scheduler_job        — the schedule
#   google_storage_bucket_iam_member  — the four grants above
#   google_logging_metric             — each build's final outcome (alert.tf)
#   google_monitoring_alert_policy    — failing or stale warm, in this project (alert.tf)

locals {
  # Both prefixes are written the same way in three modules — here, the host
  # pool's read grants, and the publisher's write grants. Spelled differently
  # anywhere and the failure is silent: the warmer writes where no host looks,
  # and every host logs a cache that has not been published yet.
  cache_prefix = "cache/${var.pool_name}/"
  turbo_prefix = "turbo/${var.github_owner}/${var.github_repo}/"

  bucket_resource  = "projects/_/buckets/${var.cache_bucket}/objects/"
  pointer_resource = "${local.bucket_resource}${local.cache_prefix}current"

  trigger_name = coalesce(var.name, "ci-cache-warmer-${lower(replace(var.github_repo, "_", "-"))}")

  # 2nd gen if the project has a connection, 1st gen otherwise — a read of what
  # the project already has, not a preference. The two are separate APIs and a
  # trigger built against the generation the project does NOT use is created
  # without complaint and never fires. Same determination as
  # ci-runner-apply-trigger, deliberately spelled the same way.
  gen2 = var.github_connection != null

  connection_id = local.gen2 ? (
    startswith(coalesce(var.github_connection, ""), "projects/")
    ? var.github_connection
    : "projects/${var.project_id}/locations/${var.region}/connections/${var.github_connection}"
  ) : null

  repository_id = local.gen2 ? coalesce(var.github_repository, try(google_cloudbuildv2_repository.repo[0].id, "")) : null

  # The publishing script the snapshot half runs. It is READ FROM THE REPOSITORY
  # ROOT rather than copied into this module, and that is on purpose: it is the
  # same file the workflow-based publisher runs, it encodes the archive layout
  # and the scan rules a host applies on arrival, and a second copy would drift
  # from the host's expectations without anything failing until a hydrate
  # silently stops working. scripts/ci/cache-warmer.selftest.sh asserts the path
  # still resolves, because a module vendored without its repository root would
  # otherwise fail at plan time with a message about a missing file and nothing
  # about why this module wants one two directories up.
  #
  # NOTHING IS ESCAPED ON ITS WAY INTO A STEP, AND THAT IS MEASURED. Every `$`
  # used to go in DOUBLED, which was right for the field this module no longer
  # uses. Cloud Build reads `$X` and `${X}` in a build config as a SUBSTITUTION
  # before the container sees them, and a shell script pasted whole into `args`
  # is dense with both: the trigger accepted it happily and the API refused at
  # FIRE time, in a nightly build nobody watches, with
  #
  #   invalid value for 'build.substitutions': key in the template
  #   "CACHE_EXPAND_FLOOR_BYTES" is not a valid built-in substitution
  #
  # `$$` was the escape for that, and it stopped being needed one release later
  # when every script moved into `script` (see below) — but it stayed, and it
  # cost this module its whole turbo half: `--cache-dir="$$WARM_TURBO_DIR"`
  # reached bash as the PID followed by a literal, for months, silently.
  #
  # THE SUBSTITUTION PASS DOES NOT TOUCH A `script` FIELD AT ALL. Measured with a
  # one-step build against this fleet's own trigger, 2026-08-26, both halves:
  #
  #   `8f91196b`   loose    `$PROBE_VAR` reached the shell as `$PROBE_VAR` and
  #                         expanded to the step's env value; `$$PROBE_VAR`
  #                         reached it as `$$PROBE_VAR`, i.e. the PID.
  #   `f314e153`   STRICT   identical — and `$_NO_SUCH_SUBSTITUTION_KEY` was
  #                         accepted too, where the same text in `args` is the
  #                         fire-time refusal quoted above. The pass never reads
  #                         the field, so there is no key for it to reject.
  #
  # So a script is handed over exactly as written, an escape is a corruption
  # rather than a protection, and a caller's `$HOME` or `$(git rev-parse HEAD)`
  # now means what it says. Anything moved back into `args` — do not — would
  # need the doubling again, and would hit the 10,000-character cap first.
  #
  # NOT `substitution_option = "ALLOW_LOOSE"` either, which is what this error's
  # first search result suggests and what the loose probe above deliberately
  # used: it makes unmatched keys resolve to the EMPTY STRING instead of
  # failing, so a build starts and runs a script whose every variable reference
  # has been erased. This is one of the few places where the loud failure is the
  # good outcome.
  # AND EVERY STEP CARRIES ITS SCRIPT IN `script`, NEVER IN `args`. A build step
  # argument is capped at 10,000 characters and the API refuses the whole build
  # at FIRE time — again, not at apply time — with
  #
  #   invalid build: invalid .steps field: build step 0 arg 1 too long
  #   (max: 10000)
  #
  # The publishing script alone is an order of magnitude past that, so
  # `entrypoint = "bash"` + `args = ["-c", script]` cannot carry it and no amount
  # of escaping changes that. `script` has no such cap, and it honours the file's
  # own `#!/usr/bin/env bash`, so both scripts run under the interpreter they were
  # written for. Setting `entrypoint` beside `script` is an error — that is why
  # these steps have none.

  # AND THE WHOLE BUILD STAYS UNDER ~128 KiB, WHICH IS THE THIRD REFUSAL AND THE
  # ONLY ONE THAT NEVER SAYS ANYTHING AT ALL.
  #
  # A build message past roughly 128 KiB is accepted by the API, given a build id,
  # and then simply never scheduled. It fetches its source, finishes SETUPBUILD,
  # and stops: no BUILD phase, every step `QUEUED`, no log line, no error, until
  # the queue TTL expires an hour later. Measured live, by bisection, in one
  # region of this fleet: a 125 KB config reached BUILD in two seconds, a 140 KB
  # config never reached it at all, and neither the machine type, the custom
  # service account, the step images nor regional capacity made any difference.
  # The first version of this module inlined the 91 KB publishing script into TWO
  # steps and shipped a 199 KB config, so every warm it fired sat in that hole.
  #
  # So the scripts are handed over ONCE, gzipped, and unpacked into /workspace —
  # the one directory Cloud Build carries between steps. That takes the config from
  # 199 KB to about 55 KB and it removes the escaping problem above for the three
  # scripts as a side effect: base64 has no `$` in its alphabet, so there is
  # nothing left in them for Cloud Build to read as a substitution. The four steps
  # that follow are three lines each.
  #
  # `length()` counts bytes, and the precondition on the trigger below fails the
  # APPLY if the total ever climbs back toward the cliff. That is the point of it:
  # this limit's natural failure mode is a nightly build nobody watches, and the
  # publishing script grows.
  staged_dir = "/workspace/.ci-warmer"

  publish_gz = base64gzip(file("${path.module}/../../scripts/ci/publish-cache-snapshot.sh"))
  scan_gz    = base64gzip(file("${path.module}/../../scripts/ci/scan-cache-credentials.sh"))
  # Without its comment lines, which are most of it: the config had 2.8 KB left
  # under the precondition's budget (#1954). The digest is of this same text.
  turbo_text = replace(file("${path.module}/scripts/warm-turbo.sh"), "/(?m)^[ \\t]*#( .*)?\\n/", "")
  turbo_gz   = base64gzip(local.turbo_text)
  derive_gz  = base64gzip(file("${path.module}/scripts/derive-turbo-tasks.cjs"))
  # THE HOST POOL'S OWN READ-ONLY CACHE SERVER, NOT A COPY OF IT. The build step
  # reads the store through the exact code a pull request reads it through, so
  # an artifact the warm replays is no less trustworthy than one a PR replays —
  # and no more: one file, one set of checks (hash charset, size bound, atomic
  # disk write), and the same read-only API that discards every PUT.
  server_gz = base64gzip(file("${path.module}/../ci-runner-host-pool/scripts/turbo-cache-server.py"))

  # THE CREDENTIAL-SCAN LIBRARY IS STAGED AS A SIBLING, NOT CONCATENATED.
  #
  # `publish-cache-snapshot.sh` sources `$HERE/scan-cache-credentials.sh` unless
  # `scan_credentials_or_die` is already defined, and refuses to publish at all if
  # the function is missing by the time anything scans. When the publisher was
  # pasted into a step as text there was no disk to source from and the library's
  # text had to be prepended, with `SCAN_INLINE_LIBRARY=1` to suppress its
  # standalone `usage:` check. Staged as a real file it needs neither: `$HERE`
  # resolves to the directory below and the warm loads the library by exactly the
  # route the workflow does, which is one fewer way for the two to diverge.
  #
  # Quoted heredoc delimiters, so the shell expands nothing in a blob it is only
  # decoding, and `chmod +x` so each script is executed through its OWN shebang
  # rather than whatever interpreter the step image happens to call it with.
  stage_script_raw = <<-EOT
    #!/bin/sh
    set -eu
    mkdir -p ${local.staged_dir}
    base64 -d <<'PUBLISH_GZ_EOF' | gzip -d > ${local.staged_dir}/publish-cache-snapshot.sh
    ${local.publish_gz}
    PUBLISH_GZ_EOF
    base64 -d <<'SCAN_GZ_EOF' | gzip -d > ${local.staged_dir}/scan-cache-credentials.sh
    ${local.scan_gz}
    SCAN_GZ_EOF
    base64 -d <<'TURBO_GZ_EOF' | gzip -d > ${local.staged_dir}/warm-turbo.sh
    ${local.turbo_gz}
    TURBO_GZ_EOF
    base64 -d <<'DERIVE_GZ_EOF' | gzip -d > ${local.staged_dir}/derive-turbo-tasks.cjs
    ${local.derive_gz}
    DERIVE_GZ_EOF
    base64 -d <<'SERVER_GZ_EOF' | gzip -d > ${local.staged_dir}/turbo-cache-server.py
    ${local.server_gz}
    SERVER_GZ_EOF
    rm -f ${local.snapshot_archive}
    rm -rf ${local.served_dir}
    rm -f ${local.build_done}
    chmod +x ${local.staged_dir}/publish-cache-snapshot.sh ${local.staged_dir}/scan-cache-credentials.sh ${local.staged_dir}/warm-turbo.sh
    ${local.stage_scan_allow}
  EOT

  stage_script = local.stage_script_raw

  # AND EVERY STEP CHECKS THE DIGEST BEFORE IT RUNS WHAT IT FOUND THERE.
  #
  # /workspace is the only directory that survives between steps, and it is also
  # the directory the repository's own install and build run in. Staging the
  # scripts there and executing them by path would mean the publishing step runs
  # a file the untrusted step in the middle was free to rewrite — which is
  # precisely the ordering property the two-phase split above is for. It costs
  # one line to keep: the digest comes from the module, out of the same `file()`
  # read that produced the blob, so a tampered staged script fails the step
  # loudly instead of being published from.
  #
  # This does not widen or narrow what a compromised dependency can ultimately
  # do — it can mint this account's token from its own step either way, as the
  # header says. It keeps the step boundary meaning what it says it means.
  # The scan library is checked with the publisher and not on its own, because
  # the publisher is the only thing that loads it: a step that verified it and
  # then ran nothing would prove nothing, and one that ran the publisher without
  # verifying it would publish a tree scanned by whatever the build step left in
  # that file.
  publish_sha = filesha256("${path.module}/../../scripts/ci/publish-cache-snapshot.sh")
  scan_sha    = filesha256("${path.module}/../../scripts/ci/scan-cache-credentials.sh")
  turbo_sha   = sha256(local.turbo_text)
  derive_sha  = filesha256("${path.module}/scripts/derive-turbo-tasks.cjs")
  server_sha  = filesha256("${path.module}/../ci-runner-host-pool/scripts/turbo-cache-server.py")

  # The archive the dependencies step hands to publish-snapshot. One local, so
  # the path written, the path read and the path cleared in stage-scripts cannot
  # drift — the "a failed dependencies step still ends red" argument below rests
  # on all three being the same file.
  snapshot_archive = "/workspace/ci-cache-snapshot.tar.gz"

  # AND getcap HAS TO BE IN THE IMAGE, WHICH IN A NODE IMAGE IT IS NOT.
  #
  # The publisher refuses to build a snapshot it cannot scan for file
  # capabilities, because a host refuses to unpack one: `getcap` missing is a
  # refusal on both sides, deliberately, and not a skip. `node:22` — the default
  # build image, and the image the snapshot phase runs in — ships without
  # libcap2-bin, so the warm died on that check having installed the whole
  # dependency tree first. The workflow this module replaces installed it in a
  # `run:` line (docs/publishing-a-cache-snapshot.md); nothing was carrying that
  # over here.
  #
  # Best-effort, and the failure mode is what makes it safe to be: if the install
  # does not work the publisher's own check fires one line later with the message
  # that named the package. Both package managers are tried because the images
  # are inputs — a repository may set `build_image` to an Alpine variant, where
  # the manager is `apk`. There the binary is in `libcap-getcap`, NOT in
  # `libcap`: current Alpine ships /usr/sbin/getcap from that subpackage alone
  # (pkgs.alpinelinux.org, checked 2026-08-24), and `libcap` on its own installs
  # the shared library and no scanner. Older Alpine did carry it in `libcap`, so
  # that is the fallback rather than the first try. No `$` anywhere in here, so
  # it needs no substitution escaping; adding one means escaping it.
  ensure_getcap = "if ! command -v getcap >/dev/null 2>&1; then\n  if command -v apt-get >/dev/null 2>&1; then\n    apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq --no-install-recommends libcap2-bin >/dev/null 2>&1 || true\n  elif command -v apk >/dev/null 2>&1; then\n    apk add --no-cache libcap-getcap >/dev/null 2>&1 || apk add --no-cache libcap >/dev/null 2>&1 || true\n  fi\nfi\n"

  # AND THE CREDENTIAL SCAN NEEDS THE REPOSITORY'S ALLOWLIST, FOR THE SAME REASON
  # THE getcap INSTALL DOES: the workflow this module replaces passed
  # CACHE_SCAN_ALLOW_FILE in BOTH of its jobs, and nothing was carrying it over.
  #
  # The scan refuses a staged tree holding what looks like an embedded
  # credential, and dependency trees legitimately contain such files — a test
  # fixture that is a PEM, a package README quoting `https://user:pass@host`.
  # Refusing them is right; the way past is a named, commented digest, never a
  # widened rule. `url-embedded-basic-auth` in particular is excusable ONLY from
  # the allowlist FILE, where a comment says which package ships it, and never
  # from the bare-hex CACHE_SCAN_ALLOW_DIGESTS. So the file is the only route,
  # and a warmer that cannot pass one cannot warm such a repository at all.
  #
  # Resolved at warm time against the checkout rather than asserted in a plan.
  # The path is a convention with a default, so the ordinary repository
  # configures nothing; a repository with no such file excuses nothing, which is
  # the correct starting state. But an operator who NAMED a path and mistyped it
  # must not get that same silence — an allowlist that is not there reads exactly
  # like one that worked — so a non-default path that is missing fails, and it
  # fails in the STAGING step, before the install rather than after it.
  #
  # `null` means the convention and is the default; a named path is a claim the
  # operator made and is therefore required to exist; `""` turns the lookup off.
  #
  # CAPTURED BEFORE ANY REPOSITORY CODE RUNS, AND READ FROM THE CAPTURE AFTERWARDS.
  # The publish phase re-scans the archive it is handed rather than trusting the
  # phase that produced it — an artifact that crossed a step boundary is input —
  # and an allowlist re-read from the live checkout would walk straight through
  # that: the build step runs the repository's lifecycle scripts and can write to
  # /workspace, so it could rewrite BOTH the archive and the file saying which
  # digests are excusable, and have the credentialed phase accept the result.
  # Copying it in `stage-scripts`, which runs before the install, closes that
  # ordering: the file both phases read is the reviewed one.
  #
  # It is a shape, not a boundary, and the module is honest about which: the
  # copy still lives in /workspace, and Cloud Build cannot scope a step's
  # identity, so a build step that wanted to publish forged content can already
  # mint the token and do it directly (see the README). What this removes is the
  # ordering gap and the whole accidental class — a build that rewrites
  # `.github/` for its own reasons and silently widens the scan.
  scan_allow_default  = ".github/cache-scan-allow.txt"
  scan_allow_rel      = var.cache_scan_allow_file == null ? local.scan_allow_default : var.cache_scan_allow_file
  scan_allow_path     = local.scan_allow_rel == "" ? "" : "/workspace/${local.scan_allow_rel}"
  scan_allow_staged   = "${local.staged_dir}/cache-scan-allow.txt"
  scan_allow_required = var.cache_scan_allow_file != null && var.cache_scan_allow_file != ""

  # Goes into the staging script, which reaches the shell verbatim, so a `$` here
  # would mean what it says; there is none, and `sha256sum` is printed as its own
  # command rather than substituted because a value read at warm time is the
  # honest thing to print.
  stage_scan_allow = local.scan_allow_path == "" ? "" : join("", [
    "if [ -f '${local.scan_allow_path}' ]; then\n",
    "  cp '${local.scan_allow_path}' '${local.scan_allow_staged}'\n",
    "  echo '[warm] credential-scan allowlist captured before any repository code ran: ${local.scan_allow_rel}'\n",
    "  sha256sum '${local.scan_allow_staged}'\n",
    "else\n",
    local.scan_allow_required
    ? "  echo '[warm] cache_scan_allow_file names ${local.scan_allow_rel}, which is not in the checkout - refusing, because an allowlist that is not there excuses nothing and reads exactly like one that worked' >&2\n  exit 1\n"
    : "  echo '[warm] no credential-scan allowlist at ${local.scan_allow_rel}; the scan will excuse nothing'\n",
    "fi",
  ])

  # And the publisher reads the CAPTURE, never the checkout. The path is
  # validated, along with the quote that would end the string it is pasted
  # into — a `$` in it is now harmless, but a `'` still is not.
  #
  # CACHE_SCAN_ALLOW_SOURCE is set whether or not the file exists yet: it is the
  # REPOSITORY path a refusal tells the consumer to edit (or create). The staged
  # copy is a build-local path nobody can commit to.
  ensure_scan_allow = local.scan_allow_path == "" ? "" : join("", [
    "CACHE_SCAN_ALLOW_SOURCE='${local.scan_allow_rel}'\n",
    "export CACHE_SCAN_ALLOW_SOURCE\n",
    "if [ -f '${local.scan_allow_staged}' ]; then\n",
    "  CACHE_SCAN_ALLOW_FILE='${local.scan_allow_staged}'\n",
    "  export CACHE_SCAN_ALLOW_FILE\n",
    "fi\n",
  ])

  # ONE WARM PER COMMIT PER HALF-DAY, CLAIMED BEFORE ANYTHING IS INSTALLED.
  #
  # The schedule fires whether or not the branch moved. Measured on the first
  # fleet repository to warm every 15 minutes (7 days to 2026-11-08): 677 warms,
  # 479 of them on the same commit as the warm before, and those no-op warms still
  # took a median 628 s on a 32-core worker — 91 of 142 build-hours, and a
  # concurrency slot the deploy builds in the same project queue behind (deploy
  # queue p90 266 s with a warm running, 59 s without). 108 warms also started
  # while the previous one was still building the same commit.
  #
  # So a warm skips its commit when, in the current 12-hour slot, another warm
  # already FINISHED it (a `-done` object the last step writes after every step
  # before it succeeded and the build itself did not fail). The slot, not the
  # commit alone, is in the name so an idle branch is still rewarmed twice a day
  # — the snapshot store has an age bound, and a branch that sits still for a
  # week must not age out of it.
  #
  # AND AT MOST ONE WARM RUNS AT A TIME, WHATEVER COMMIT EACH IS FOR. The claim
  # used to be per `<sha>-<slot>`, so two warms of DIFFERENT commits both ran.
  # Measured on IntegrateIT (issue #33507, 2026-11-14): the trigger fired every
  # 15 minutes, warms took 15-43 minutes, up to 3 ran at once on 32-core
  # workers, and deploy builds in the same project sat QUEUED behind them until
  # their queue TTL expired. Moving the schedule to hourly is not enough on its
  # own: a warm delayed in the queue still overlaps the next fire.
  #
  # So a running warm holds a LEASE that names no commit:
  # `warm-claims/inflight-<window>-<n>`, where the window is the time divided
  # by the build timeout and n counts up from 0 inside it. A lease is LIVE while
  # it has no `-done` twin and is younger than the build timeout — Cloud Build
  # has killed any build older than that, so a live lease is a running warm. A
  # warm reads the previous and current window (walking n until a 404), skips
  # if any lease is live, and otherwise creates the first free n with
  # ifGenerationMatch=0; a 412 means another warm took that n first, and it
  # reads again. Two warms that both read before either created can still land
  # in adjacent windows, so after creating, a warm reads the window either side
  # too and yields to any live lease created before its own (ties by name):
  # exactly one of them builds.
  #
  # Why this shape: the warmer may only CREATE (ifGenerationMatch=0) and GET
  # under the turbo prefix — no delete, no overwrite, no list (see the grants
  # below for why a list is refused). A lease is therefore released by writing
  # its `-done` twin, never by deleting it, and found by GETting names it can
  # compute, never by listing. The bucket's own age bound deletes old ones.
  #
  # Released by the last step, which Cloud Build reaches whenever every step
  # before it passed — including a warm whose build failed, because the build
  # step swallows its own failure. Only a warm that died (timed out, crashed, a
  # later step failed) leaves a lease, and that lease stops counting once it is
  # older than the build timeout: a dead warm never blocks the next one for
  # longer than one warm could have run.
  #
  # FAIL-OPEN TO WARMING. No SHA, no token, an unreadable lease, or any answer
  # the step does not expect is logged and the warm runs exactly as it did
  # before these steps existed.
  skip_marker        = "${local.staged_dir}/skip"
  skip_guard         = "if [ -f ${local.skip_marker} ]; then echo '[warm] skipped: this commit is already warmed in this slot, or another warm is running (see the claim step)'; exit 0; fi\n"
  build_failed       = "${local.staged_dir}/build-failed"
  lease_file         = "${local.staged_dir}/lease"
  claim_slot_seconds = 43200
  claim_inflight_s   = tonumber(trimsuffix(var.build_timeout, "s"))
  claim_prefix_enc   = replace("${local.turbo_prefix}warm-claims/", "/", "%2F")

  # Shared by the claim and mark steps: validate the SHA, name the slot, fetch a
  # token, and two curl helpers that print only the HTTP status (`put`) or the
  # body (`get`, status on fd 3). The token reaches curl through -K, never argv.
  claim_common = <<-EOT
    #!/bin/bash
    set -u
    if ! printf '%s' "$WARM_SHA" | grep -Eq '^[0-9a-f]{40}$'; then
      echo "[warm] this build carries no commit SHA ('$WARM_SHA'); no claim" >&2
      exit 0
    fi
    slot=$(( $(date -u +%s) / ${local.claim_slot_seconds} ))
    name="${local.claim_prefix_enc}$WARM_SHA-$slot"
    token=$(gcloud auth print-access-token 2>/dev/null) || token=""
    if [ -z "$token" ]; then
      echo '[warm] no access token; no claim' >&2
      exit 0
    fi
    api=https://storage.googleapis.com
    auth() { printf 'header = "Authorization: Bearer %s"\n' "$token"; }
    put() {
      c=$(curl -sS --proto '=https' --connect-timeout 10 --max-time 60 -K <(auth) \
        -X POST -H 'Content-Type: text/plain' --data-binary "$WARM_BUILD_ID" \
        -o /dev/null -w '%%{http_code}' \
        "$api/upload/storage/v1/b/${var.cache_bucket}/o?uploadType=media&ifGenerationMatch=0&name=$1" \
        2>/dev/null) || true
      [ -n "$c" ] || c=000
      printf '%s' "$c"
    }
    get() {
      curl -sS --proto '=https' --connect-timeout 10 --max-time 60 -K <(auth) \
        "$api/storage/v1/b/${var.cache_bucket}/o/$1" 2>/dev/null || true
    }
  EOT

  # `born NAME` prints the object's timeCreated in epoch seconds and returns 0,
  # returns 1 on a 404, and 2 on any other answer (which the caller fails open
  # on). `scan FIRST LAST` walks the leases of windows FIRST..LAST and leaves
  # every LIVE one in `live` as `<born>:<window>-<n>`, and the first free n of
  # the current window in `free`; it returns 1 on any answer it cannot read.
  claim_script = <<-EOT
    ${local.claim_common}
    rm -f ${local.skip_marker} ${local.build_failed} ${local.lease_file}
    skip() {
      touch ${local.skip_marker}
      echo "[warm] $1; install, build and publish are skipped"
      exit 0
    }
    if get "$name-done" | grep -q '"timeCreated"'; then
      skip "$WARM_SHA was already warmed in slot $slot"
    fi
    hold=${local.claim_inflight_s}
    lp="${local.claim_prefix_enc}inflight-"
    win=$(( $(date -u +%s) / hold ))
    born() {
      out=$(curl -sS --proto '=https' --connect-timeout 10 --max-time 60 -K <(auth) \
        -w '\n%%{http_code}' "$api/storage/v1/b/${var.cache_bucket}/o/$1" 2>/dev/null) || true
      case "$(printf '%s' "$out" | tail -n 1)" in
        200)
          t=$(printf '%s' "$out" | grep -o '"timeCreated": *"[^"]*"' | cut -d'"' -f4)
          date -u -d "$t" +%s 2>/dev/null || return 2
          ;;
        404) return 1 ;;
        *) return 2 ;;
      esac
    }
    scan() {
      live=""
      free=0
      for w in $(seq "$1" "$2"); do
        n=0
        while [ "$n" -lt 64 ]; do
          b=$(born "$lp$w-$n")
          r=$?
          [ "$r" -eq 1 ] && break
          [ "$r" -eq 0 ] || return 1
          born "$lp$w-$n-done" >/dev/null
          r=$?
          [ "$r" -eq 2 ] && return 1
          if [ "$r" -eq 1 ] && [ $(( $(date -u +%s) - b )) -lt "$hold" ]; then
            live="$live $b:$w-$n"
          fi
          n=$((n + 1))
        done
        [ "$n" -lt 64 ] || return 1
        [ "$w" -eq "$win" ] && free=$n
      done
      return 0
    }
    mine=""
    for try in 1 2 3 4 5; do
      if ! scan $((win - 1)) "$win"; then
        echo "[warm] a warm-lease read answered something unexpected; warming without a lease" >&2
        exit 0
      fi
      if [ -n "$live" ]; then
        skip "another warm is running (live lease:$live; born:lease, held up to $hold s)"
      fi
      code=$(put "$lp$win-$free")
      case "$code" in
        200 | 201)
          mine="$win-$free"
          break
          ;;
        412) echo "[warm] lease $win-$free was taken a moment ago; reading again" ;;
        *)
          echo "[warm] taking a warm lease answered HTTP $code; warming without one" >&2
          exit 0
          ;;
      esac
    done
    if [ -z "$mine" ]; then
      echo "[warm] no free warm lease after 5 tries; warming without one" >&2
      exit 0
    fi
    echo "$mine" > ${local.lease_file}
    me=$(born "$lp$mine") || me=""
    if [ -n "$me" ] && scan $((win - 1)) $((win + 1)); then
      for e in $live; do
        b=$(printf '%s' "$e" | cut -d: -f1)
        l=$(printf '%s' "$e" | cut -d: -f2)
        [ "$l" = "$mine" ] && continue
        if [ "$b" -lt "$me" ] || { [ "$b" -eq "$me" ] && [[ "$l" < "$mine" ]]; }; then
          put "$lp$mine-done" >/dev/null
          rm -f ${local.lease_file}
          skip "lease $l was taken before this warm's $mine; yielding to it"
        fi
      done
    else
      echo "[warm] could not re-read the warm leases after taking $mine; warming" >&2
    fi
    echo "[warm] took warm lease $mine for $WARM_SHA; no other warm runs until it is released or $hold s old"
    exit 0
  EOT

  # Runs last, so Cloud Build reaches it only when every step before it passed.
  # It RELEASES the lease first, whatever the build did: a failed build is still
  # a finished warm, and the next one may run. The build step swallows its own
  # failure (it still publishes what it made), so it leaves a marker instead,
  # and a failed build is never marked warmed.
  mark_script = <<-EOT
    ${local.claim_common}
    if [ -f ${local.skip_marker} ]; then exit 0; fi
    lease=$(cat ${local.lease_file} 2>/dev/null) || lease=""
    if printf '%s' "$lease" | grep -Eq '^[0-9]+-[0-9]+$'; then
      code=$(put "${local.claim_prefix_enc}inflight-$lease-done")
      case "$code" in
        200 | 201 | 412) echo "[warm] released warm lease $lease" ;;
        *) echo "[warm] releasing warm lease $lease answered HTTP $code; it lapses after ${local.claim_inflight_s} s" >&2 ;;
      esac
    fi
    if [ -f ${local.build_failed} ]; then
      echo "[warm] the build failed; $WARM_SHA is not marked warmed, so the next warm retries it" >&2
      exit 0
    fi
    code=$(put "$name-done")
    case "$code" in
      200 | 201 | 412) echo "[warm] marked $WARM_SHA warmed for slot $slot" ;;
      *) echo "[warm] marking $WARM_SHA warmed answered HTTP $code; the next warm will rebuild it" >&2 ;;
    esac
    exit 0
  EOT

  run_publish = "#!/bin/sh\nset -eu\n${local.skip_guard}echo '${local.publish_sha}  ${local.staged_dir}/publish-cache-snapshot.sh\n${local.scan_sha}  ${local.staged_dir}/scan-cache-credentials.sh' | sha256sum -c -\n${local.ensure_getcap}${local.ensure_scan_allow}exec ${local.staged_dir}/publish-cache-snapshot.sh\n"
  run_turbo   = "#!/bin/sh\nset -eu\n${local.skip_guard}echo '${local.turbo_sha}  ${local.staged_dir}/warm-turbo.sh' | sha256sum -c -\n${local.ensure_zstd}exec ${local.staged_dir}/warm-turbo.sh\n"

  # THE BUILD PHASE PUBLISHES WHAT THE WORKFLOW PUBLISHER PUBLISHES (#1930).
  #
  # The git seed and the action archives keep a pool's checkouts and action
  # downloads off the network path every job otherwise crosses (#1859). The
  # warmer used to set neither variable, so every warm replaced the pool's
  # pointer with a snapshot that had neither — measured 2026-12-21 on one pool:
  # every host boot for five days reported both `absent`, because this build
  # overwrote the full publish 24 minutes after it, every day.
  #
  # Action archives need only the checkout's `.github` and an anonymous download
  # (from Cloud Build, never through a customer's egress path). The seed needs
  # FULL history, and Cloud Build fetches the source at depth 1, so the checkout
  # is unshallowed first. Whether that can succeed depends on the repository: a
  # private one needs a credential this build may not hold. When it cannot, the
  # snapshot carries the seed of the pool's CURRENT snapshot (`carry-seed`,
  # #1954). With none to carry it ships without one, and
  # publish-cache-snapshot.sh's layer ratchet still refuses to let that replace a
  # snapshot that has one. A seed is never staged from a shallow store: the
  # publisher and the host both refuse one (#1876).
  #
  # The fetch has no credential prompt to hang on and a time bound of its own.
  warm_layers = join("", [
    "if [ -d .github ]; then CACHE_ACTION_ARCHIVES_REPO=\"$PWD\"; export CACHE_ACTION_ARCHIVES_REPO; fi\n",
    "if command -v git >/dev/null 2>&1 && git rev-parse --git-dir >/dev/null 2>&1; then\n",
    "  if [ \"$(git rev-parse --is-shallow-repository)\" = true ]; then\n",
    "    echo '[warm] git seed: unshallowing the checkout (Cloud Build fetched it at depth 1)'\n",
    "    GIT_TERMINAL_PROMPT=0 timeout 900 git fetch --quiet --no-tags --unshallow 'https://github.com/${var.github_owner}/${var.github_repo}.git' 'refs/heads/${var.branch}' \\\n",
    "      || echo '[warm] git seed: the checkout could not be unshallowed (a private repository needs a credential this build does not hold?)' >&2\n",
    "  fi\n",
    "  if [ \"$(git rev-parse --is-shallow-repository)\" = false ]; then CACHE_GIT_SEED_REPO=\"$PWD\"; export CACHE_GIT_SEED_REPO\n",
    "  elif [ -f '${local.carried_dir}/git-seed/seed.pack' ]; then CACHE_GIT_SEED_REPO='${local.carried_dir}/git-seed'; export CACHE_GIT_SEED_REPO; echo '[warm] git seed: carrying the one the current snapshot ships'\n",
    "  else echo '[warm] git seed: none to carry either - this snapshot ships no git-seed/' >&2; fi\n",
    "else\n",
    "  echo '[warm] git seed: no git, or the source is not a git checkout - this snapshot ships no git-seed/' >&2\n",
    "fi\n",
  ])
  # THE SEED OF THE CURRENT SNAPSHOT, FETCHED FOR A REPOSITORY THIS BUILD CANNOT
  # UNSHALLOW (#1954). Without it, every warm of a private repository after its
  # workflow published a seed ended red at publish-snapshot (IntegrateIT builds
  # 1837310d and 92364db5, 2026-12-22): the ratchet refused the seedless
  # snapshot, and the commit was never marked warmed. An older seed is still a
  # whole one; a checkout fetches only what came after it. This never refreshes
  # the seed: a publisher with a full checkout does.
  #
  # Its own step, in the gcloud image and before any repository code, because it
  # needs the token and `dependencies` runs the install. It reads this pool's
  # prefix, which the account already may, and every failure exits 0: the
  # ratchet is what decides. Download and unpacked stream are each cut at
  # `snapshot_max_bytes` (4 GiB; measured: 0.64 and 1.51 GB, 0.36 GB of it seed).
  carried_dir  = "${local.staged_dir}/carried"
  carry_script = <<-EOT
    #!/bin/bash
    set -uo pipefail
    rm -rf '${local.carried_dir}'
    ${local.skip_guard}
    if GIT_TERMINAL_PROMPT=0 timeout 60 git ls-remote --exit-code 'https://github.com/${var.github_owner}/${var.github_repo}.git' 'refs/heads/${var.branch}' >/dev/null 2>&1; then
      echo '[warm] git seed: the repository reads without a credential; the next step builds a fresh seed'
      exit 0
    fi
    token=$(gcloud auth print-access-token 2>/dev/null) || token=""
    api='https://storage.googleapis.com/storage/v1/b/${var.cache_bucket}/o/${replace(local.cache_prefix, "/", "%2F")}'
    fetch() {
      curl -sS --fail --proto '=https' --connect-timeout 10 --max-time 300 --max-filesize ${var.snapshot_max_bytes} \
        -K <(printf 'header = "Authorization: Bearer %s"\n' "$token") "$api$1?alt=media"
    }
    snap=$(fetch current | head -c 200 | tr -d '\r\n') || snap=""
    case "$snap" in
      '' | *[!A-Za-z0-9._-]*) echo '[warm] git seed: no current snapshot could be read; nothing to carry' >&2; exit 0 ;;
    esac
    mkdir -p '${local.carried_dir}'
    if fetch "$snap" | gzip -dc | head -c ${var.snapshot_max_bytes} | tar -xf - --no-same-owner -C '${local.carried_dir}' --wildcards '*git-seed/seed.ref' '*git-seed/seed.pack'; then
      printf '%s\n' "$snap" >'${local.carried_dir}/from'
      echo "[warm] git seed: took the one $snap ships"
    else
      rm -rf '${local.carried_dir}'
      echo "[warm] git seed: $snap ships none, or could not be read; nothing to carry" >&2
    fi
    exit 0
  EOT

  # The publish wrapper itself, with the layers inserted before its exec — one
  # wrapper, so its digest checks, getcap and allowlist cannot drift between the
  # two steps that run the publisher.
  run_dependencies = replace(local.run_publish, "exec ${local.staged_dir}/publish-cache-snapshot.sh\n", "${local.warm_layers}exec ${local.staged_dir}/publish-cache-snapshot.sh\n")

  # zstd, so warm-turbo.sh can decode every artifact before it uploads it and
  # refuse a truncated one. Best effort, like getcap above, and safe to be: with
  # no zstd the uploader still refuses anything without a zstd frame header, and
  # says once that it is checking by magic only.
  ensure_zstd = "command -v zstd >/dev/null 2>&1 || { apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq --no-install-recommends zstd >/dev/null 2>&1; } || apk add --no-cache zstd >/dev/null 2>&1 || echo '[warm] zstd unavailable; artifacts are checked by frame header only' >&2\n"

  # INCREMENTAL: THE BUILD READS THE STORE BEFORE IT BUILDS.
  #
  # Measured on build 6e721cc4 (2026-10-10): `0 cached, 956 total`, twelve
  # minutes of rebuilding hashes the previous hour's warm had already published,
  # because the build step had no remote cache at all. So the host pool's own
  # read-only server is started on loopback inside the step, pointed at this
  # repository's prefix, and turbo is given TURBO_API for it — the same three
  # variables a pool slot gets. A task whose hash is published is replayed; only
  # changed hashes are rebuilt, and only those reach the publishing step.
  #
  # Trust: identical to a pull request's read. Same server file (digest-checked
  # like every staged script), same prefix, same write-once store that only this
  # identity can create objects in. The server discards every PUT, so it adds no
  # write path: its run overlay is on only where CI_TURBO_RUN_PREFIX/_AUDIENCE/
  # _REPOSITORY are set, and this step sets none of them — keep it that way, a
  # warm is not a pull-request run and has no run namespace to share. So no
  # write path — the build step's only one is the metadata-server token the
  # header above already accepts. Bound to 127.0.0.1, so nothing else on the
  # Cloud Build network can reach it. Replaying means one bad stored artifact can
  # feed later hashes; a periodic cold warm is what rebuilds every chain.
  #
  # Cold, never broken: no python3 that can be installed, or a server that does
  # not answer its status probe, is a logged cold build — every task rebuilt and
  # published, exactly as before — never a failed one. The served artifacts stay
  # in `served_dir`, which the publishing step reads to skip them unasked.
  served_dir = "${local.staged_dir}/turbo-served"
  # Created by the build step on exit, whatever its outcome: publish-turbo runs
  # beside the build, publishing each artifact as turbo finishes it, and stops
  # after one last pass once this exists. stage-scripts removes it first, so a
  # file the checkout carried cannot end the publisher before the build starts.
  build_done = "${local.staged_dir}/build.done"
  serve_port = 8082
  serve_log  = "${local.staged_dir}/turbo-cache-server.log"
  serve_step = join("", [
    "echo '${local.server_sha}  ${local.staged_dir}/turbo-cache-server.py' | sha256sum -c - >/dev/null || exit 1\n",
    "WARM_SERVER_PID=\n",
    "command -v python3 >/dev/null 2>&1 || { apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq --no-install-recommends python3 >/dev/null 2>&1; } || apk add --no-cache python3 >/dev/null 2>&1 || true\n",
    "if command -v python3 >/dev/null 2>&1; then\n",
    "  WARM_CACHE_TOKEN=$(node -e 'process.stdout.write(require(\"crypto\").randomBytes(24).toString(\"hex\"))')\n",
    "  CI_TURBO_BUCKET='${var.cache_bucket}' CI_TURBO_PREFIX='${local.turbo_prefix}' CI_TURBO_HOST=127.0.0.1 CI_TURBO_PORT=${local.serve_port} CI_TURBO_TOKEN=\"$WARM_CACHE_TOKEN\" CI_TURBO_DISK_DIR='${local.served_dir}' CI_TURBO_MAX_ARTIFACT_BYTES=${var.max_artifact_bytes} python3 ${local.staged_dir}/turbo-cache-server.py 2>'${local.serve_log}' &\n",
    "  WARM_SERVER_PID=$!\n",
    "  WARM_CACHE_UP=0\n",
    "  for _ in $(seq 1 40); do if node -e \"fetch('http://127.0.0.1:${local.serve_port}/v8/artifacts/status').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))\"; then WARM_CACHE_UP=1; break; fi; sleep 0.5; done\n",
    "  if [ \"$WARM_CACHE_UP\" = 1 ]; then\n",
    "    export TURBO_API=http://127.0.0.1:${local.serve_port} TURBO_TOKEN=\"$WARM_CACHE_TOKEN\" TURBO_TEAM='team_${var.pool_name}'\n",
    "    echo '[warm] reading gs://${var.cache_bucket}/${local.turbo_prefix} through the read-only cache server before building; only changed hashes are rebuilt'\n",
    "  else\n",
    "    echo '[warm] the read-only cache server did not answer; building cold, every task is rebuilt' >&2\n",
    "    cat '${local.serve_log}' >&2\n",
    "  fi\n",
    "else\n",
    "  echo '[warm] no python3 in the build image and none could be installed; building cold, every task is rebuilt' >&2\n",
    "fi\n",
  ])
  serve_summary = join("", [
    "if [ -n \"$WARM_SERVER_PID\" ]; then\n",
    "  echo \"[warm] read-only cache: $(find '${local.served_dir}' -maxdepth 1 -type f ! -name '*.tmp' 2>/dev/null | wc -l) artifacts replayed from the store, $(grep -c 'fetch ' '${local.serve_log}' 2>/dev/null || true) fetch errors\"\n",
    "  grep 'fetch ' '${local.serve_log}' 2>/dev/null | head -5 >&2\n",
    "  kill \"$WARM_SERVER_PID\" 2>/dev/null || true\n",
    "fi\n",
  ])

  # HOW THE REPOSITORY IS INSTALLED AND BUILT — WORKED OUT AT WARM TIME, FROM THE
  # REPOSITORY, RATHER THAN STATED BY WHOEVER WIRES THE WARMER UP.
  #
  # These defaults are the difference between a capability every consumer opts
  # into by hand and one that is simply on. An input like `prepare_command` looks
  # harmless — it is one line of tfvars — but it is one line that must be RIGHT,
  # in a root nobody revisits, about a repository whose package manager changes
  # without telling Terraform. Wrong, it does not fail the apply: the install
  # fails inside a nightly build, or worse succeeds and builds nothing, and both
  # read from the outside as a cache that is merely cold.
  #
  # So the ladder below asks the repository. A lockfile is the one statement
  # about package managers every repository already makes, keeps current, and
  # commits — the same fact the repository's own CI reads.
  #
  # ONE LINE, deliberately: the prepare half crosses into the build as a Cloud
  # Build environment entry (`CACHE_PREPARE=…`), and an entry carrying newlines is
  # a thing to find out about in a nightly log. `join(" ", …)` is what keeps the
  # ladder readable here and a single line there.
  # THE RUNGS THEMSELVES, one per package manager, kept apart from the `if` chain
  # so each can be wrapped once below rather than written twice by hand.
  install_attempts = {
    pnpm   = "pnpm install --frozen-lockfile @FLAGS@"
    yarn   = "yarn install --immutable @YARN@ || yarn install --frozen-lockfile @FLAGS@"
    npm_ci = "npm ci @FLAGS@"
    npm_i  = "npm install --no-audit --no-fund @FLAGS@"
  }

  # A NETWORK FLAKE IS NOT A REASON TO LOSE THE NIGHT. Every rung gets ONE retry,
  # fifteen seconds apart, because what this answers is not a wrong command:
  # build `2ee657b0-4cc2-4722-bdf3-4ce766e5a55e` (2026-09-01 04:00) died in
  # `dependencies` when corepack's download of `pnpm-9.15.0.tgz` was reset
  # mid-transfer. The fleet's hosts share one egress IP, the warm fires
  # unattended at 04:00, and the next fire is twenty-four hours away — so the
  # first anyone sees of a reset is a host cache a full day stale, with nothing
  # red to point at. Fifteen seconds is the cheaper side of that.
  #
  # ONE retry, not a loop: a reset mid-download clears immediately or does not
  # clear at all, and a build that keeps trying a dead network holds a host slot
  # while it does it. A second failure is a real one and should read as one.
  #
  # THE COMMAND IS REPEATED RATHER THAN PUT IN A SHELL FUNCTION, and that is
  # deliberate. A function needs `"$@"`, and every `$` this module emits is
  # doubled on its way into a Cloud Build step — `"$$@"` is the build's PID
  # followed by a literal `@`, which is the exact class of defect that published
  # an empty turbo prefix for months (see `--cache-dir` below). Nothing rendered
  # here contains a `$` at all, so the escaping cannot reach it.
  #
  # `{ …; }` groups the yarn rung's own Berry-then-classic fallback, so the
  # retry covers the pair and not just the classic half.
  install_retried = {
    for manager, cmd in local.install_attempts :
    manager => "{ ${cmd}; } || { echo '[warm] ${manager} install failed; one retry in 15s' >&2; sleep 15; ${cmd}; }"
  }

  install_ladder = join(" ", [
    "if [ -f pnpm-lock.yaml ]; then corepack enable >/dev/null 2>&1 || true; ${local.install_retried["pnpm"]};",
    # Berry and classic disagree on both flags, and which one a repository is on
    # is not knowable from the lockfile name. Berry first, classic as the fallback.
    "elif [ -f yarn.lock ]; then corepack enable >/dev/null 2>&1 || true; ${local.install_retried["yarn"]};",
    "elif [ -f package-lock.json ]; then ${local.install_retried["npm_ci"]};",
    "elif [ -f package.json ]; then ${local.install_retried["npm_i"]};",
    "else echo '[warm] no lockfile and no package.json at the repository root; nothing to install'; fi",
  ])

  # THE SNAPSHOT'S INSTALL RUNS NO LIFECYCLE SCRIPTS. It is unpacked as root on
  # every host in the pool, and install-time scripts are the cheapest place to
  # put code in someone else's build.
  install_scriptfree = replace(replace(local.install_ladder, "@FLAGS@", "--ignore-scripts"), "@YARN@", "--mode=skip-build")

  # THE BUILD'S INSTALL DOES run them, and that is not an inconsistency. This step
  # exists to run the repository's build — arbitrary code from the default branch,
  # by definition — so refusing its lifecycle scripts buys nothing and stops most
  # workspaces from building at all, which was the single most common reason a
  # consumer had to override anything here.
  #
  # It re-installs rather than inheriting the step above because the publishing
  # script stages the package stores under `mktemp -d`, and only `/workspace`
  # survives between Cloud Build steps. With npm that is invisible; pnpm's
  # `node_modules` is a tree of links INTO that store, so the build would open a
  # workspace whose every dependency dangles, fail, and leave the turbo prefix
  # empty — silently. One extra install a night is the cheaper side of that.
  install_full = replace(replace(local.install_ladder, "@FLAGS@", ""), "@YARN@", "")

  # Handed over as written. This used to be escaped along with everything else,
  # which meant a `prepare_command` holding `$HOME` or `$(git rev-parse HEAD)` —
  # neither an unreasonable thing to write — silently became the PID and a
  # literal. See the measurement above.
  prepare_command = coalesce(var.prepare_command, local.install_scriptfree)

  # `--cache-dir` is passed from the same variable the publishing step reads, so
  # the two cannot drift. The old default relied on turbo's own default matching
  # whatever `--cache-dir` the repository's CI happened to pass; when it did not,
  # the warm published an empty directory and reported success.
  #
  # RENDERED BY TERRAFORM, NOT EXPANDED BY THE SHELL, and that is the whole point
  # of this line. It used to read `--cache-dir="$WARM_TURBO_DIR"`, taking the
  # value from the env below — and every `$` in a step command was doubled on its
  # way out, so what Cloud Build actually ran was:
  #
  #   npx --no-install turbo run build --cache-dir="$$WARM_TURBO_DIR"
  #
  # Read off the EXECUTED build resource, not the trigger template
  # (`5ea57da5`, 2026-08-26), so substitution resolution had
  # already happened and the `$$` survived it: the `$$` escape is unescaped in
  # `args`, and the `script` field is handed to the shell verbatim. In bash
  # `"$$WARM_TURBO_DIR"` is the PID followed by a literal, so turbo wrote its
  # cache to `/workspace/<pid>WARM_TURBO_DIR`, the publishing step looked at
  # `node_modules/.cache/turbo`, found no directory, and exited 0 — which it is
  # right to do, because a repository with no turbo pipeline lands there too.
  #
  # So every warm since the turbo half shipped published ZERO artifacts and
  # reported success. The symptom is an empty `turbo/<owner>/<repo>/` prefix and
  # a host-side cache that never hits; nothing anywhere goes red.
  #
  # Interpolating the value here emits a command with no `$` in it at all, so
  # the escaping cannot reach it and the fix does not depend on what Cloud Build
  # does with `$$` in a `script`. The single-source property is unchanged — this
  # is the same `var.turbo_cache_dir` the publishing step's env carries — and
  # the self-test now asserts the RENDERED command, which is the thing that was
  # never checked.
  #
  # The interpolation stays even though an override may now spell a shell
  # variable: the DEFAULT should not depend on the env block below being wired,
  # and a command with no `$` in it cannot be got wrong by a later change to how
  # this module writes a step.
  #
  # The `;` is load-bearing and is asserted by the self-test: the ladder ends in
  # `fi`, and `fi npx …` is a syntax error the whole build step dies on before
  # anything runs — a green apply, a red nightly build, an empty cache.
  #
  # The task list is `var.turbo_tasks`, joined with spaces. Each name is
  # validated to a character set with no shell metacharacter in it, so the
  # join cannot become a second command. A pull-request job that runs
  # `typecheck` or `lint` reads its cache from the same pool as `build`, so a
  # warm that only ran `build` left those jobs cold on every run.
  #
  # `--continue=dependencies-successful` keeps one failed task from cancelling
  # every task not yet started. Measured on warm `f69cde75` (2026-10-02): one package's build hit
  # the heap limit, and with more tasks queued behind it that would have
  # cancelled every typecheck and lint task left. A failed task is never
  # cached, so continuing publishes only tasks that succeeded. Not a bare
  # `--continue` (= `always`): that still runs a `typecheck` or `lint` whose
  # `^build` failed, and a pass against a missing upstream dist would be cached
  # under the correct hash and replayed to every pull request. The build step
  # already tolerates a non-zero exit (see the step below).
  #
  # BY DEFAULT THE TASK LIST IS THE REPOSITORY'S OWN. With `turbo_tasks` unset
  # (and no `build_command`), the build step first runs the staged
  # derive-turbo-tasks.cjs against the checkout's turbo.json: every declared task
  # except `cache: false`, `persistent: true` and names matching
  # `turbo_tasks_exclude`, logged as included and excluded. A hand-kept list was
  # the failure: `["build"]` warmed one task of the three a pull request read
  # (IntegrateIT #25161), and any list a root keeps goes stale the day the
  # repository adds a task. Nothing derived is a FAILED build, not a quiet
  # `build` guess, so the warmer's own alert fires. `$WARM_TASKS` is unquoted on
  # purpose: one word per task, each already checked against the same character
  # set `turbo_tasks` is validated to.
  derive_tasks    = var.build_command == null && var.turbo_tasks == null
  turbo_task_args = local.derive_tasks ? "$WARM_TASKS" : join(" ", var.turbo_tasks == null ? [] : var.turbo_tasks)
  derive_step = local.derive_tasks ? join("", [
    "echo '${local.derive_sha}  ${local.staged_dir}/derive-turbo-tasks.cjs' | sha256sum -c - >/dev/null || exit 1\n",
    "WARM_TASKS=$(node ${local.staged_dir}/derive-turbo-tasks.cjs turbo.json ${join(" ", [for g in var.turbo_tasks_exclude : "'${g}'"])}) || { echo '[warm] no turbo task could be derived (reason above); failing the build so the warmer alert fires' >&2; exit 1; }\n",
  ]) : ""

  # `build` RUNS FIRST, ON ITS OWN, THEN THE WHOLE LIST (#1954). In one run at
  # `turbo_concurrency` turbo mixes the kinds, so the last `build` started 38-49
  # minutes in (IntegrateIT, 7 warms of 2026-12-21/22) while every pull-request
  # job waits on builds first. A repository sizes that number for its heaviest
  # lint or typecheck; the first pass runs neither.
  #
  # MEMORY: twice `turbo_concurrency`, up to 4, and never below it. Measured on
  # E2_HIGHCPU_32 (32 GB) from the MemAvailable that repository's lint passes
  # log with ONE task beside them: the OS and that task held 2-7 GB in 47 of 55
  # passes and 14-19 GB in the other 8. One such peak plus three builds of 3 GB
  # is about 28 GB; at 6 tasks it is about 34 GB. Several builds side by side
  # were not measured, so a build the kernel kills here is not lost: a failed
  # task is not cached, and the second pass runs it again at
  # `turbo_concurrency`. That pass alone decides whether the build failed;
  # everything the first one finished it replays from the local cache directory.
  build_first_concurrency = max(local.turbo_concurrency, min(4, 2 * local.turbo_concurrency))
  build_first             = "case \" ${local.turbo_task_args} \" in *' build '*) CI_SLOT_VCPUS=$(n=$(( $(nproc) / ${local.build_first_concurrency} )); [ \"$n\" -ge 1 ] || n=1; echo \"$n\") npx --no-install turbo run build --continue=dependencies-successful --cache-dir=${local.turbo_cache_dir_arg} --concurrency=${local.build_first_concurrency} || echo '[warm] a build failed in the build-first pass; the next pass runs it again at concurrency ${local.turbo_concurrency}' >&2 ;; esac;"

  build_command = coalesce(var.build_command, join(" ", [
    "${local.install_full};",
    local.build_first,
    "npx --no-install turbo run ${local.turbo_task_args} --continue=dependencies-successful --cache-dir=${local.turbo_cache_dir_arg} --concurrency=${local.turbo_concurrency}",
  ]))

  # Single-quoted so a directory with a space or a glob character in it is one
  # argument and not three. `'` itself is closed, escaped and reopened rather
  # than rejected: the value reaches a shell command line, and the failure of
  # getting that wrong is a build step that dies on a syntax error at fire time.
  turbo_cache_dir_arg = "'${replace(var.turbo_cache_dir, "'", "'\\''")}'"

  # THE SLOT SHARE THE RUNNER HOSTS PUBLISH, published here too. A task that
  # sizes its own parallelism from `CI_SLOT_VCPUS` (README § slot model) and
  # falls back when it is unset ran its fallback on every warm. Measured on
  # IntegrateIT (warm 7d937534, 2026-11-08, and every warm sampled back to
  # 2026-11-01): admin-api's type-aware lint spreads ~3000 files over
  # `CI_SLOT_VCPUS` ESLint workers, each with its own heap, and passes in under
  # 99 s on a 4-vCPU slot. Unset here, it ran as ONE thread, filled one 6 GB heap
  # for 330 s and aborted (exit 134). That failed build is what keeps mark-warmed
  # from ever recording the commit, so an unchanged main was rebuilt once per
  # claim window instead of not at all. The share is the hosts' formula with
  # turbo's concurrent tasks as the slots: `var.turbo_concurrency`, else turbo's
  # default of 10, floored at 1. The default `build_command` passes the same
  # number as `--concurrency`, so the share and the tasks run cannot disagree.
  slot_share                = "CI_SLOT_VCPUS=$(( $(nproc) / ${local.turbo_concurrency} )); [ \"$CI_SLOT_VCPUS\" -ge 1 ] || CI_SLOT_VCPUS=1; export CI_SLOT_VCPUS\n"
  turbo_default_concurrency = 10
  turbo_concurrency         = coalesce(var.turbo_concurrency, local.turbo_default_concurrency)

  build_step_script = "#!/usr/bin/env bash\ntrap 'touch ${local.build_done}' EXIT\n${local.slot_share}${local.skip_guard}${local.derive_step}${local.serve_step}${local.build_command} || { touch ${local.build_failed}; echo '[warm] build failed; publishing what it produced'; }\n${local.serve_summary}"

  # Every byte this module hands Cloud Build, which is what the cliff above is
  # measured against. The env entries and the trigger's own fields add a little on
  # top, hence a budget well under the observed 128 KiB rather than at it.
  build_config_bytes = sum([
    length(local.stage_script),
    length(local.claim_script),
    length(local.mark_script),
    length(local.carry_script),
    length(local.run_dependencies),
    length(local.build_step_script),
    length(local.run_turbo),
    length(local.run_publish),
  ])

  # WHO FIRES THE TRIGGER IS A DIFFERENT IDENTITY FROM WHO RUNS THE BUILD, and
  # this is not symmetry for its own sake. `cloudbuild.builds.create` — the
  # permission a scheduler needs to fire anything — has no resource-level
  # binding for a single trigger: the narrowest grant that fires THIS build also
  # fires every other trigger in the project, and in these projects that
  # includes ci-runner-apply-trigger, which runs terraform as an account with
  # real authority. Held by the warmer, that permission would be reachable by
  # the repository's own dependency tree (see WHAT THIS DOES NOT PROTECT
  # AGAINST), and the honest bound above — create-only, two prefixes, one bucket
  # — would simply not be true.
  scheduler_email = coalesce(var.scheduler_service_account, try(google_service_account.firer[0].email, ""))
}

resource "google_service_account" "warmer" {
  project = var.project_id
  # 30 characters is the cap; `-warm` costs five, so the base is VALIDATED to 25
  # rather than truncated to it. Truncation is the silent failure: two pools
  # whose ids differ only after the 25th character would resolve to one account
  # holding both prefixes' grants.
  account_id   = "${var.account_id}-warm"
  display_name = "CI cache warmer (${var.pool_name})"
  description  = "Builds ${var.github_owner}/${var.github_repo}@${var.branch} on a schedule and publishes the dependency snapshot and the Turborepo artifacts the ${var.pool_name} pool reads. Must NEVER be attached to a host, which executes pull-request code."
}

# It holds nothing but the right to fire the trigger and to act as the warmer,
# and it runs no code at all — nothing in this build ever presents it.
resource "google_service_account" "firer" {
  count = var.scheduler_service_account == null ? 1 : 0

  project      = var.project_id
  account_id   = "${var.account_id}-fire"
  display_name = "CI cache warmer scheduler (${var.pool_name})"
  description  = "Fires ${local.trigger_name} on a schedule and nothing else. Separate from the warmer because firing a trigger cannot be scoped to one trigger, and the warmer runs the repository's own dependency code."
}

# --- what it may write --------------------------------------------------------

resource "google_storage_bucket_iam_member" "warmer_creates_turbo_artifacts" {
  bucket = var.cache_bucket
  role   = "roles/storage.objectCreator"
  member = "serviceAccount:${google_service_account.warmer.email}"

  condition {
    title       = "only-this-repositorys-build-cache"
    description = "Create objects under ${local.turbo_prefix} only. Create and not delete: a turbo hash names the digest of its inputs, so a name is only ever written once and an attempt to replace one is a 403 rather than a generation aged zero that outlives the bucket's age bound."
    expression  = "resource.name.startsWith(\"${local.bucket_resource}${local.turbo_prefix}\")"
  }
}

# Read, so the warmer can tell an artifact it has already published from one it
# has not and skip the upload. Viewer carries no create and no delete, so this
# widens nothing the grant above did not already decide.
resource "google_storage_bucket_iam_member" "warmer_reads_turbo_artifacts" {
  bucket = var.cache_bucket
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.warmer.email}"

  condition {
    title       = "only-this-repositorys-build-cache"
    description = "Read objects under ${local.turbo_prefix} only."
    expression  = "resource.name.startsWith(\"${local.bucket_resource}${local.turbo_prefix}\")"
  }
}

# The snapshot half. Identical in shape and in reasoning to
# ci-runner-cache-publisher's grants, because it is the same write against the
# same prefix by a different identity — see that module's header for why the
# authority to create and the authority to replace the pointer are two
# resources rather than one objectAdmin.
resource "google_storage_bucket_iam_member" "warmer_creates_snapshots" {
  bucket = var.cache_bucket
  role   = "roles/storage.objectCreator"
  member = "serviceAccount:${google_service_account.warmer.email}"

  condition {
    title       = "only-this-pools-cache-prefix"
    description = "Create objects under ${local.cache_prefix} only. No other pool's snapshots, and nothing outside the cache tree."
    expression  = "resource.name.startsWith(\"${local.bucket_resource}${local.cache_prefix}\")"
  }
}

resource "google_storage_bucket_iam_member" "warmer_reads_snapshots" {
  bucket = var.cache_bucket
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.warmer.email}"

  condition {
    title       = "only-this-pools-cache-prefix"
    description = "Read objects under ${local.cache_prefix} only — the pointer's current generation, before swapping it."
    expression  = "resource.name.startsWith(\"${local.bucket_resource}${local.cache_prefix}\")"
  }
}

# `==` and not `startsWith`, and the difference is the whole point: a prefix
# condition here would hand back the delete authority the split above spent two
# resources removing.
resource "google_storage_bucket_iam_member" "warmer_replaces_pointer" {
  bucket = var.cache_bucket
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.warmer.email}"

  condition {
    title       = "only-this-pools-current-pointer"
    description = "Replace ${local.cache_prefix}current only. The pointer holds no cache content; the snapshots it names are write-once."
    expression  = "resource.name == \"${local.pointer_resource}\""
  }
}

# A build that names its own service account writes its logs nowhere by default
# and Cloud Build refuses it at submit time. The bucket-free spelling is
# CLOUD_LOGGING_ONLY on the build (below); this grant is what lets the account
# actually write them.
resource "google_project_iam_member" "warmer_writes_logs" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.warmer.email}"
}

# --- where the source comes from ----------------------------------------------

# Registered here rather than required as an input, because a connection is
# authorized once for a whole GitHub account and its repositories are then
# registered one at a time. Skipped when the caller names an existing link:
# registering the same remote twice under one connection is an ALREADY_EXISTS
# error rather than a no-op, and this module and ci-runner-apply-trigger will
# routinely be pointed at the same repository.
resource "google_cloudbuildv2_repository" "repo" {
  count = local.gen2 && var.github_repository == null ? 1 : 0

  project           = var.project_id
  location          = var.region
  name              = lower(replace("${var.github_owner}-${var.github_repo}-warm", "/[^a-zA-Z0-9-]/", "-"))
  parent_connection = local.connection_id
  remote_uri        = "https://github.com/${var.github_owner}/${var.github_repo}.git"
}

# --- the build ----------------------------------------------------------------

# MANUAL, and fired only by the scheduler below. Not a push trigger: warming is
# not a per-commit job. A busy repository would run one of these per merge, each
# one a full install and a full build, to publish artifacts the next one
# recomputes — and the snapshot half would write a new write-once object every
# time, which the bucket's age bound cannot clean up any faster than they arrive.
resource "google_cloudbuild_trigger" "warm" {
  project     = var.project_id
  location    = var.region
  name        = local.trigger_name
  description = "Build ${var.github_owner}/${var.github_repo}@${var.branch} on a schedule and publish the dependency snapshot and Turborepo artifacts for the ${var.pool_name} pool."
  disabled    = var.disabled

  dynamic "source_to_build" {
    for_each = local.gen2 ? [1] : []
    content {
      repository = local.repository_id
      ref        = "refs/heads/${var.branch}"
      repo_type  = "GITHUB"
    }
  }

  dynamic "source_to_build" {
    for_each = local.gen2 ? [] : [1]
    content {
      uri       = "https://github.com/${var.github_owner}/${var.github_repo}.git"
      ref       = "refs/heads/${var.branch}"
      repo_type = "GITHUB"
    }
  }

  service_account = google_service_account.warmer.id

  build {
    timeout = var.build_timeout

    options {
      logging      = "CLOUD_LOGGING_ONLY"
      machine_type = var.machine_type
    }

    # 0. THE SCRIPTS, UNPACKED INTO /workspace.
    #
    #    Handed over once and gzipped rather than pasted into each step that runs
    #    them: two inline copies of a 91 KB script is a 199 KB build message, and
    #    a build message past ~128 KiB is accepted and then never scheduled, in
    #    silence. See the note beside `staged_dir` for the measurement.
    #
    #    It runs in the gcloud image because that one is Debian and certainly has
    #    `base64` and `gzip`; it carries no credential and touches nothing but
    #    /workspace.
    step {
      id     = "stage-scripts"
      name   = var.gcloud_image
      script = local.stage_script
    }

    # 0b. THE CLAIM: one warm per commit per 12-hour slot, and at most one warm
    #     running at a time whatever its commit (see `claim_script`).
    #     Runs before any repository code, in the gcloud image, and every later
    #     step exits at once when it leaves the skip marker. `$COMMIT_SHA` and
    #     `$BUILD_ID` are Cloud Build substitutions, expanded in `env` (never in
    #     `script`).
    step {
      id     = "claim"
      name   = var.gcloud_image
      script = local.claim_script
      env = [
        "WARM_SHA=$COMMIT_SHA",
        "WARM_BUILD_ID=$BUILD_ID",
      ]
    }

    # 0c. THE CURRENT SNAPSHOT'S GIT SEED, for a repository this build cannot
    #     unshallow (see `carry_script`).
    step {
      id     = "carry-seed"
      name   = var.gcloud_image
      script = local.carry_script
    }

    # 1. DEPENDENCIES, AND THE SNAPSHOT PACKED BUT NOT PUBLISHED.
    #
    #    This is the publishing script's BUILD phase, and running it here rather
    #    than reimplementing an install is the whole reason the script is shared:
    #    it exports the cache variables the prepare command must honour, stages
    #    exactly the tool directories a host will accept, and applies the same
    #    scan rules the host applies on arrival — so a snapshot a host would
    #    refuse fails here, loudly, once, instead of silently on every boot.
    #
    #    The prepare also leaves the workspace installed, which is what the build
    #    step below needs. Cloud Build carries /workspace between steps; nothing
    #    else survives.
    #
    #    No credential is needed to pack, and the step that runs third-party
    #    install code is deliberately not the step that uploads. That is the same
    #    two-job split the workflow-based publisher documents, mapped onto two
    #    steps — weaker here, because every step in a build can still reach the
    #    metadata server, but the ordering costs nothing and the day Cloud Build
    #    can scope a step's identity this is already the right shape.
    #
    #    ALLOWED TO FAIL, AND THE BUILD STILL ENDS RED. A snapshot refusal here
    #    (a credential-scan hit, a getcap gap) used to stop the whole build, so
    #    one dependency-tree problem also threw away the turbo warm — which needs
    #    nothing from this step; the build step re-installs on its own. Now the
    #    build and publish-turbo still run, and the outcome is still a failure:
    #    this step writes `snapshot_archive` only after its scan passes,
    #    stage-scripts deletes any copy the checkout brought, and publish-snapshot
    #    (NOT allowed to fail) dies on a missing archive. So the MAIN outcome is
    #    ERROR, the outcome metric counts a non-DONE, and the warmer's alert fires
    #    exactly as before. The self-test holds all four of those together.
    step {
      id            = "dependencies"
      name          = var.build_image
      script        = local.run_dependencies
      allow_failure = true
      env = [
        "CACHE_PREPARE=${local.prepare_command}",
        "CACHE_ARCHIVE_OUT=${local.snapshot_archive}",
        "CACHE_MAX_BYTES=${var.snapshot_max_bytes}",
      ]
    }

    # 2. THE BUILD, whose only purpose here is the artifacts it leaves behind.
    #    It is allowed to fail: a default branch that is briefly broken should
    #    not also stop the dependency snapshot from being published, and the
    #    turbo step beside it simply finds fewer artifacts. The exit code is logged
    #    by Cloud Build either way, so a permanently broken default branch is
    #    still visible.
    #
    #    WARM_TURBO_DIR is the same value the publishing step reads, and the
    #    default build command passes it to turbo as `--cache-dir`: where the
    #    artifacts are written and where they are looked for are one input, not
    #    two that have to be kept equal by whoever wires this up. TURBO_CACHE_DIR
    #    carries the same value to a build_command a repository overrode, which
    #    turbo honours without a flag.
    step {
      id   = "build"
      name = var.build_image
      #    The script the size budget measures IS the script that runs; a step
      #    that inlined its own copy dropped the derive step and warmed nothing.
      script = local.build_step_script
      #    NODE_OPTIONS raises V8's heap ceiling only when a root asks for it.
      #    Node sizes its default heap from system RAM, so a type-aware lint or a
      #    large bundle that passes on a 16 GB runner can abort on this machine
      #    with exit 134. Turbo stops on that first failure, and every task not
      #    yet started is never published. NODE_OPTIONS is not part of a task
      #    hash unless a repository declares it, so raising it here does not
      #    change which hashes the warm publishes.
      env = concat([
        "TURBO_TELEMETRY_DISABLED=1",
        "CI=true",
        "WARM_TURBO_DIR=${var.turbo_cache_dir}",
        "TURBO_CACHE_DIR=${var.turbo_cache_dir}",
        ], var.build_node_max_old_space_mb == null ? [] : [
        "NODE_OPTIONS=--max-old-space-size=${var.build_node_max_old_space_mb}",
      ])
    }

    # 3. THE TURBO ARTIFACTS, published WHILE the build runs.
    #
    #    `wait_for` the same step the build waits for, so the two start
    #    together: each artifact is uploaded seconds after turbo finishes it,
    #    rather than every artifact after the last lint task. Measured
    #    2026-10-11: a foundational commit re-hashed ~800 tasks, the warm ran
    #    20 minutes and published them all at its end, and pull requests in that
    #    window rebuilt ~200 of ~240 build tasks with hashes the warm already
    #    had. The step ends after the build step creates `build_done` (on exit,
    #    whatever its outcome) and one final pass. It runs no repository code.
    #    publish-snapshot, with no `wait_for`, still waits for both.
    step {
      id     = "publish-turbo"
      name   = var.gcloud_image
      script = local.run_turbo

      wait_for = ["dependencies"]
      env = [
        "WARM_BUILD_DONE=${local.build_done}",
        "WARM_BUCKET=${var.cache_bucket}",
        "WARM_TURBO_PREFIX=${local.turbo_prefix}",
        "WARM_TURBO_DIR=${var.turbo_cache_dir}",
        "WARM_MAX_BYTES=${var.max_artifact_bytes}",
        "WARM_SERVED_DIR=${local.served_dir}",
      ]
    }

    # 4. THE DEPENDENCY SNAPSHOT, published — the same script again, in its
    #    PUBLISH phase, which re-scans the archive it is handed rather than
    #    trusting the phase that produced it. An artifact that crossed a step
    #    boundary is input.
    step {
      id     = "publish-snapshot"
      name   = var.gcloud_image
      script = local.run_publish
      env = [
        "CACHE_ARCHIVE_IN=${local.snapshot_archive}",
        "CACHE_POOL=${var.pool_name}",
        "CACHE_BUCKET=${var.cache_bucket}",
        "CACHE_MAX_BYTES=${var.snapshot_max_bytes}",
        "CACHE_CARRIED_FROM_FILE=${local.carried_dir}/from",
      ]
    }

    # 5. THE LEASE RELEASED AND THE COMMIT MARKED WARMED — only reached when
    #    every step above passed. The lease is released even when the build left
    #    its failure marker; the commit is not marked then. See claim_script.
    step {
      id     = "mark-warmed"
      name   = var.gcloud_image
      script = local.mark_script
      env = [
        "WARM_SHA=$COMMIT_SHA",
        "WARM_BUILD_ID=$BUILD_ID",
      ]
    }
  }

  lifecycle {
    # THE CLIFF, TURNED INTO A PLAN FAILURE. Past roughly 128 KiB Cloud Build
    # accepts the build, hands back an id, and never schedules it: no BUILD
    # phase, no log, no error, for the whole queue TTL. Nothing downstream of an
    # apply can notice that — a warmer in that state is indistinguishable from a
    # cache that is merely cold, which is the exact failure this module exists to
    # end. So it is caught here, where somebody is reading the output.
    precondition {
      condition     = local.build_config_bytes < 110000
      error_message = "the warmer's build config is ${local.build_config_bytes} bytes of inline script, and Cloud Build silently never schedules a build past roughly 128 KiB — it fetches source, finishes SETUPBUILD, and sits with every step QUEUED until the queue TTL expires, with no error anywhere. Hand the new script over gzipped through the staging step instead of inlining it, the way publish-cache-snapshot.sh and warm-turbo.sh already are."
    }

    precondition {
      # A gen2 project must resolve to a repository link, and an unresolved one
      # is an empty string rather than an error — which applies cleanly and
      # produces a trigger with no source that fails at fire time, hours later,
      # in a log nobody is reading.
      condition     = !local.gen2 || local.repository_id != ""
      error_message = "the warmer for '${var.pool_name}' is configured for a 2nd-generation connection but no repository link resolved: pass github_repository, or let this module register one by leaving it null."
    }
  }
}

# --- the schedule -------------------------------------------------------------

# The only thing that ever fires this trigger. A warmer nobody runs is the cold
# cache this module exists to end, so the schedule is not optional and has no
# "null means never" spelling.
resource "google_cloud_scheduler_job" "warm" {
  project     = var.project_id
  region      = var.region
  name        = "${local.trigger_name}-scheduled"
  description = "Run ${local.trigger_name}. The warmer has no push trigger — this is the only thing that fires it."
  schedule    = var.schedule
  time_zone   = var.schedule_time_zone

  http_target {
    http_method = "POST"
    uri         = "https://cloudbuild.googleapis.com/v1/projects/${var.project_id}/locations/${var.region}/triggers/${google_cloudbuild_trigger.warm.trigger_id}:run"

    # The branch the trigger already names. `:run` takes a plain branch name and
    # refuses a regex, which is why this module takes the branch as a literal
    # and derives everything else from it.
    body = base64encode(jsonencode({
      source = {
        branchName = var.branch
      }
    }))

    headers = {
      "Content-Type" = "application/json"
    }

    # Cloud Scheduler mints this token through a per-project service agent, so a
    # cross-project account fails at fire time with an error naming the agent
    # rather than the account.
    oauth_token {
      service_account_email = local.scheduler_email
    }
  }

  # A warm that is still running when the next one fires is a warm that is
  # taking longer than its period, not one that needs a second copy competing
  # for the same write-once object names.
  retry_config {
    retry_count = 0
  }

  lifecycle {
    precondition {
      # Same check, same wording, same reason as ci-runner-apply-trigger's: the
      # token is minted by a per-project service agent, so a cross-project
      # account applies cleanly and fails at fire time naming the agent.
      condition     = endswith(local.scheduler_email, "@${var.project_id}.iam.gserviceaccount.com") || can(regex("^[0-9]+-compute@developer\\.gserviceaccount\\.com$", local.scheduler_email))
      error_message = "the warmer's scheduler account must live in ${var.project_id}: Cloud Scheduler mints its token through a per-project service agent, so a cross-project account fails at fire time with an error naming the service agent, not the account."
    }
  }
}

# Firing a trigger is an API call like any other, and the account making it needs
# to be allowed to make it. Left out, the schedule applies cleanly and every fire
# is a 403 in the scheduler's log — a warmer that has never run, reported
# nowhere the cache's readers can see.
#
# It is granted to the FIRER and never to the warmer: the permission cannot be
# scoped to one trigger, so whoever holds it can run every trigger in the
# project — including the one that applies terraform.
resource "google_project_iam_member" "scheduler_runs_the_trigger" {
  project = var.project_id
  role    = "roles/cloudbuild.builds.editor"
  member  = "serviceAccount:${local.scheduler_email}"
}

# The build runs AS the warmer, so whoever fires it must be allowed to act as
# the warmer. One account, named — not a project-level serviceAccountUser, which
# would be "may act as every account in the project" and is the usual way this
# grant is written.
resource "google_service_account_iam_member" "scheduler_acts_as_warmer" {
  service_account_id = google_service_account.warmer.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${local.scheduler_email}"
}
