#!/usr/bin/env bash
# Guards the properties that make `ci-runner-apply-trigger` acceptable as an
# UNATTENDED apply — none of which terraform can check for us.
#
# The module runs `terraform apply` on a schedule, with nobody reading the
# output, using an account that can rebuild the compute the fleet's own CI runs
# on. Two things keep that safe, and both are one edit away from gone:
#
#   1. IT MINTS NOTHING. The account is an input. A module that creates the
#      identity its own builds run as decides its own privileges, and the
#      decision lands in whatever apply happens to run it — reviewed once, by
#      whoever was looking at a terraform diff that day.
#
#   2. IT APPLIES THE PLAN IT PRINTED. `apply -auto-approve` re-plans, and
#      between the plan in the log and the apply a floating module tag can move.
#      Applying something nobody printed is the failure this arrangement exists
#      to remove, and `-auto-approve` is the first thing anybody reaches for
#      when a saved plan goes stale ("Saved plan is stale").
#
# Both edits make a red build go green, which is the most persuasive kind of
# wrong, and nothing else in this repository would notice: terraform validate
# accepts them, the plan succeeds, the apply succeeds.
#
# Since #1567 the module DOES run `tf-apply-guard.sh`, in its unattended form
# (checks 17-18). The attended form's checkout check and confirmation tokens
# have no meaning inside a build fired by a push to main — the checkout IS the
# merged commit and nobody can type a token — so the unattended rule is
# absolute instead: no destroy except a create-before-destroy replacement of an
# allowed type. The ACCOUNT still bounds which kinds can be destroyed at all:
# the protected kinds the guard names — service accounts and secrets — are
# exactly what a compute-scoped CD account cannot delete. That is why check 1
# below is not merely tidiness about where identities are created.
#
# Each mutation breaks one property the way a real edit plausibly would — every
# one phrased as "make the apply work" — and asserts this test notices. A gate
# that only passes on correct input is not evidence.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MOD="$ROOT/modules/ci-runner-apply-trigger"
MAIN="$MOD/main.tf"
VARS="$MOD/variables.tf"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; }

# A grep against a missing file is false, which would land some checks in the
# `ok` branch and quietly disable this gate. Assert the inputs first.
for f in "$MAIN" "$VARS"; do
  [ -r "$f" ] || { printf 'FAIL: input MISSING: %s — every check below would be vacuous\n' "$f"; exit 1; }
done

# Code only: full-line comments stripped, so the module's own rationale — which
# NAMES the things it must not do in order to explain why — can never be read as
# doing them. Without this, "creates no service account" fails on the paragraph
# that documents the rule.
code_of() { grep -vE '^[[:space:]]*#' "$1"; }

# Never `... | grep -q` under `set -o pipefail`: grep exits on first match, the
# writer takes SIGPIPE, and a successful match is reported as a failure. Worse
# than usual here — for a prohibition the MATCH is the failure, so the artefact
# would turn a real regression into a silent pass.
matches() { # <text> <ere>
  local n
  n=$(printf '%s\n' "$1" | grep -cE -- "$2")
  [ "${n:-0}" -gt 0 ]
}

# variable "<name>" { ... } as one block, so a `default` can be attributed to the
# variable it belongs to. The range restarts, so every block is included.
var_block() { # <variable-name> <file>
  awk "/^variable \"$1\"/,/^}/" "$2" | grep -vE '^[[:space:]]*#'
}

# 1. THE prohibition. Not "no google_service_account" specifically — no
#    authority-granting resource at all. A module that can grant is a module
#    whose blast radius is decided by its own diff.
mints_and_grants_nothing() {
  local code; code=$(code_of "$1")
  ! matches "$code" 'resource "google_service_account"'            || return 1
  ! matches "$code" 'resource "google_project_iam_'                || return 1
  ! matches "$code" 'resource "google_service_account_iam_'        || return 1
  ! matches "$code" 'resource "google_storage_bucket_iam_'         || return 1
  ! matches "$code" 'resource "google_organization_iam_'           || return 1
  ! matches "$code" 'resource "google_folder_iam_'                 || return 1
}

# 2. And the account cannot arrive by default either. A default here is the
#    same failure wearing a different hat: the reviewer of a consumer root sees
#    no account named, so there is nothing to review.
takes_the_account_as_a_required_input() {
  local block; block=$(var_block 'service_account' "$1")
  matches "$block" 'type *= *string' || return 1
  ! matches "$block" '^[[:space:]]*default' || return 1
}

# 3. The saved plan. `-auto-approve` re-plans at apply time, and the log's plan
#    then describes a different apply than the one that ran.
applies_the_plan_it_printed() {
  local code; code=$(code_of "$1")
  matches "$code" 'terraform apply .*tf\.plan'   || return 1
  matches "$code" 'terraform plan .*-out=tf\.plan' || return 1
  ! matches "$code" 'auto-approve'               || return 1
}

# 4. One literal branch in, both spellings derived. Given as two inputs there is
#    a state where each field is individually valid and the schedule fires on a
#    branch the trigger does not watch — the run API matches literally and
#    rejects a regex, so `^main$` there is a not-found on a branch nobody typed.
derives_both_branch_spellings_from_one_input() {
  local code; code=$(code_of "$1")
  matches "$code" 'branch_regex *= *"\^\$\{var\.branch\}\$"' || return 1
  matches "$code" 'branchName *= *var\.branch'               || return 1
  ! matches "$code" 'branchName *= *local\.branch_regex'     || return 1
}

# 5. A build that names its own service account has no default log destination
#    and Cloud Build refuses it at SUBMIT time. Legible, but it arrives on the
#    first push — the worst moment to learn it, and the moment somebody decides
#    the trigger itself is broken.
declares_where_logs_go() {
  local code; code=$(code_of "$1")
  matches "$code" 'logging *= *"CLOUD_LOGGING_ONLY"' || return 1
}

# 6. An exact image tag. A floating one means an unattended apply can start
#    failing on a morning when nothing was merged, which is the single hardest
#    class of CI failure to attribute.
pins_the_terraform_image() {
  local code; code=$(code_of "$1")
  matches "$code" 'hashicorp/terraform:\$\{var\.terraform_version\}' || return 1
  ! matches "$code" 'hashicorp/terraform:latest'                     || return 1
  # Every step takes the one local, and the version this module ships has a
  # digest: bumping the default without its digest would drop back to the tag.
  matches "$code" '"hashicorp/terraform@\$\{local\.terraform_digests\[var\.terraform_version\]\}"' || return 1
  ! matches "$code" 'name *= *"hashicorp/' || return 1
  [ "$(printf '%s\n' "$code" | grep -cE '^[[:space:]]*name *= *local\.terraform_image$')" -eq 4 ] || return 1
  local shipped
  shipped=$(var_block 'terraform_version' "$VARS" | sed -n 's/^ *default *= *"\([0-9.]*\)".*/\1/p')
  [ -n "$shipped" ] || return 1
  matches "$code" "^[[:space:]]*\"${shipped//./\\.}\" *= *\"sha256:[0-9a-f]{64}\"\$" || return 1
  matches "$(var_block 'terraform_version' "$VARS")" 'regex\("\^\[0-9\]' || return 1
}

# 7. Scoped to the root's own tree. Unscoped, every commit in the repository
#    queues an apply behind a terraform state lock to discover that nothing
#    changed — and the queue is what makes the ONE apply that mattered late.
fires_only_for_the_root_it_applies() {
  local code; code=$(code_of "$1")
  matches "$code" 'included_files *= *concat\(\["\$\{trim\(var\.terraform_root' || return 1
  matches "$code" 'included_files *= *local\.included_files'                    || return 1
}

# 8. Every step names its own image, and no image here has both tools: the
#    terraform image has no gcloud, the cloud-sdk image has no terraform. The
#    report step needs a terraform OUTPUT and a gcloud CALL, and the honest way
#    across is the workspace. Written the obvious way it is `terraform: not
#    found` in a step whose whole job is to print one sentence — a failure that
#    looks like the report is broken, and gets fixed by deleting the report.
runs_each_tool_in_an_image_that_has_it() {
  local sdk_step
  sdk_step=$(awk '/name .*local\.cloud_sdk_image/,/^    }/' "$1")
  # The step must exist, or this check is vacuous — and a vacuous check here
  # reads as "the tools are correctly separated".
  matches "$sdk_step" 'gcloud compute instance-groups' || return 1
  ! matches "$sdk_step" 'terraform '                   || return 1
}

# 9. The two GitHub generations are separate APIs, and the wrong one is the
#    quietest failure in this module: the trigger is CREATED, `describe` reports
#    it healthy, and it never fires, because the push it watches for arrives on
#    a link it cannot see. There is no red build to attribute — the symptom is
#    an apply that simply never happened, which is indistinguishable from the
#    problem this whole module exists to fix.
#
#    Three things hold it together. Both blocks must be conditional on the SAME
#    predicate, inverted — either emitted unconditionally is a trigger with two
#    source blocks, which the API rejects, and the plausible "fix" is to delete
#    the other one and hard-code a generation for the whole fleet. And both must
#    filter on the derived regex: a literal branch in the gen2 block passes
#    check 4, which only reads the gen1 one.
selects_one_github_generation() {
  local code; code=$(code_of "$1")
  matches "$code" 'dynamic "github" *\{'                  || return 1
  matches "$code" 'dynamic "repository_event_config" *\{' || return 1
  matches "$code" 'for_each *= *local\.gen2 \? \[\] : \[1\]' || return 1
  matches "$code" 'for_each *= *local\.gen2 \? \[1\] : \[\]' || return 1
  # Two push filters, both derived — one per generation, neither literal.
  [ "$(printf '%s\n' "$code" | grep -cE 'branch *= *local\.branch_regex')" -eq 2 ] || return 1
}

# 10. And gen1 stays the default. `github_connection` unset must keep producing
#     exactly the trigger every already-onboarded root has today: a default here
#     would silently move a connected 1st-gen project onto an API it has no
#     connection for, at the next `-upgrade`, with no diff in the consumer root.
defaults_to_the_generation_already_deployed() {
  local block; block=$(var_block 'github_connection' "$1")
  matches "$block" 'default *= *null' || return 1
}

# 11. The init step carries `backend_config` through, and carries it SORTED.
#
#     A root that supplies its state bucket at init time rather than in
#     `backend.tf` — which the Specaria-owned CI roots do deliberately, the
#     bucket being a vendor resource rather than a customer literal — gets no
#     usable diagnosis when this is dropped. `terraform init` asks for the
#     missing attribute, `-input=false` turns the question into an error, and
#     the message names the backend, so the reader goes and looks at a
#     `backend.tf` that is exactly as intended. Nothing points at this module.
#
#     Sorted because `for k, v in` over a map is unordered in terraform's
#     evaluation only by convention: the args list is part of the trigger's
#     stored build config, so an unstable order is a permanent diff — the
#     trigger is rewritten on every apply, forever, and the plan that should be
#     empty never is. That is the whole signal the nightly apply exists to give.
passes_the_backend_config_through() {
  local code; code=$(code_of "$1")
  matches "$code" '\-backend-config=\$\{k\}=\$\{var\.backend_config\[k\]\}' || return 1
  matches "$code" 'for k in sort\(keys\(var\.backend_config\)\)'            || return 1
  # Still an -upgrade init, and still non-interactive: appending the pairs is
  # the only change, and a rewrite that loses either is not caught above.
  matches "$code" '"init", "-input=false", "-upgrade"'                      || return 1
}

# 12. `backend_config` refuses a credential, as a validation rather than as a
#     sentence in its own description.
#
#     Every backend documents a credential attribute directly beside the bucket,
#     so passing one here is the obvious next step and not a careless one. It is
#     also unrecoverable in the quiet way: the value is stored in the trigger's
#     build config and printed in every build log, and nothing goes red, so the
#     leak is found by whoever next reads a log for an unrelated reason. A
#     description that says "not a place for a secret" is read once, by the
#     person who already knows.
rejects_a_credential_in_backend_config() {
  local block; block=$(var_block backend_config "$1")
  matches "$block" 'setintersection'  || return 1
  matches "$block" '"credentials"'    || return 1
  matches "$block" '"access_token"'   || return 1
  matches "$block" '"encryption_key"' || return 1
  # Case-folded, or `Credentials` walks straight past the list.
  matches "$block" 'lower\(k\)'       || return 1
}

# 13. The alert-policy step reconciles this project's policies on every apply,
#     and CANNOT fail the build. Both halves are the finding from issue #531,
#     from opposite directions: without the step, four of ten pool projects ran
#     with no alerting at all; with a step that propagates its exit status, a
#     project whose build account cannot write monitoring policies gets a RED
#     APPLY over a warning — and a fleet whose applies are routinely red is a
#     fleet that stops reading them, which is how the first failure came back.
reconciles_alerts_without_gating_the_apply() {
  local block step
  # The body lives in `local.alert_step_script` so the precondition below can
  # measure it, so the assertions read the local — and the step separately, to
  # keep "the step exists" from being satisfied by a local nothing references.
  block=$(awk '/^  alert_step_script = <<-EOT/,/^  EOT$/' "$1")
  step=$(awk '/id     = "alert-policies"/,/^      }/' "$1")
  # The step must exist and must be the local's only consumer, or every
  # assertion below is vacuous.
  matches "$step"  'script = local.alert_step_script' || return 1
  matches "$block" 'ensure-alert-policies.sh' || return 1
  # The script is CARRIED, not fetched: a curl at build time runs whatever the
  # URL serves now, not what this module was pinned to.
  matches "$block" 'alert_script_gz'          || return 1
  ! matches "$block" 'curl'                   || return 1
  # Swallowed exit status, and a warning that names the remedy.
  matches "$block" 'rc=\$\?'                  || return 1
  # BOTH roles, and never the broad one. The step creates the notification
  # channel on a project's first run as well as the policies, so a warning
  # naming only the policy role sends the reader to a grant that still fails
  # there — and `monitoring.editor` would also open dashboards, uptime checks
  # and log-based metrics that this step never touches (#548).
  matches "$block" 'monitoring.alertPolicyEditor'         || return 1
  matches "$block" 'monitoring.notificationChannelEditor' || return 1
  ! matches "$block" 'roles/monitoring.editor'            || return 1
  # CARRIED IN `script`, NEVER IN `args`. A build step ARGUMENT is capped at
  # 10,000 characters and this body is ~25 KB, so as an argument every build the
  # trigger fires is refused at FIRE time: terraform is green, the trigger
  # exists, each build dies in under a second with "build step N arg 1 too long
  # (max: 10000)", and from GitHub the commit merges with the check-run stuck
  # `queued`. It shipped that way, and for as long as it was live nothing in the
  # fleet applied. `entrypoint` beside `script` is itself an error.
  ! matches "$step" 'args'       || return 1
  ! matches "$step" 'entrypoint' || return 1
}

# 13b. And the plan fails on the limit `script` does NOT escape. Past roughly
#      128 KiB Cloud Build accepts a build, hands back an id, and never
#      schedules it — no BUILD phase, no log, no error, every step QUEUED until
#      the queue TTL expires. `ci-runner-cache-warmer` measured that cliff and
#      carries the same guard; this step was written afterwards and reintroduced
#      the argument cap the warmer's header already warned about, which is the
#      reason the guard is asserted here rather than left to be remembered.
fails_the_plan_before_the_build_is_unschedulable() {
  local block; block=$(awk '/lifecycle \{/,/^  \}/' "$1")
  matches "$block" 'precondition'                    || return 1
  matches "$block" 'length\(local.alert_step_script\)' || return 1
  # And it binds only when the step ships. The local is computed either way — a
  # local has no `count` — so an unconditional guard fails the plan of a root
  # that opted OUT, over the size of a body its build does not contain.
  matches "$block" 'var.manage_alert_policies'         || return 1
}

# 14. No inbox literal anywhere in the module. The address is the one thing here
#     that is a customer fact, and a default would put it in ten roots at once —
#     silently, because a wrong-but-present address alerts successfully to
#     somebody who is not on call.
names_no_inbox() {
  # The file's CONTENT, not its path — `matches` takes text, and handing it a
  # filename is a check that always passes.
  #
  # Scoped to `default =` rather than the whole file, because two descriptions
  # legitimately SHOW an address shape (`name@project.iam.gserviceaccount.com`)
  # to say what the input must look like. Prose that describes a format is not
  # a value anything is sent to; a default is.
  ! matches "$(cat "$1")" 'default *= *"[^"]*[a-zA-Z0-9._%+-]+@[a-zA-Z0-9-]+\.[a-zA-Z]{2,}' || return 1
}

# 15. The one input that reaches a shell command is constrained to what it is
#     supposed to be. It is interpolated inside single quotes in the build step,
#     so a quote in the value closes them and the remainder runs as the
#     project's BUILD ACCOUNT — the identity that writes infrastructure. This is
#     the check that would have been "nobody would put a quote in an email
#     address", which is true right up until a copy-paste puts a newline in one.
constrains_the_value_it_shells_out() {
  local block; block=$(var_block alert_notification_email "$1")
  matches "$block" 'validation'  || return 1
  matches "$block" 'regex\('     || return 1
}

# 16. The schedule states that it is running. `paused` is optional, and leaving
#     it out does not mean "enabled" — it means terraform holds no opinion, so a
#     job paused by hand stays paused through every later apply with no diff in
#     any plan. Nothing else in the fleet can report it either: the job exists,
#     the trigger exists, the console shows both green, and the only symptom is
#     a release that stops arriving at one project.
#
#     Measured: `ci-runner-apply-integrateit-scheduled` was paused by hand on
#     2026-09-02 after twelve consecutive green applies, and that project
#     then received no runner infrastructure for two days — including the fix
#     for the false "controller dead" alert that project itself had raised.
#     Stating it makes the next apply from any source the way back.
declares_the_schedule_is_running() {
  local block; block=$(awk '/^resource "google_cloud_scheduler_job"/,/^}/' "$1" | grep -vE '^[[:space:]]*#')
  # The block must exist, or this reads as a pass on a module with no schedule.
  matches "$block" 'name *= *"\$\{local\.trigger_name\}-scheduled"' || return 1
  matches "$block" '^[[:space:]]*paused *= *false'                  || return 1
}

# 17. THE DESTROY GUARD (#1567) runs between plan and apply, unconditionally, and
#     the apply runs only the plan it passed. An unattended apply has nobody to
#     confirm a destroy, so tf-apply-guard.sh --unattended-plan refuses every one
#     that is not a create-before-destroy replacement of an allowed type. Each
#     link below is one edit from gone, and every one of those edits turns a red
#     build green: the step dropped, the step made conditional, the JSON it reads
#     never written, the apply no longer checking the guard's hash, the guard
#     placed after the apply it is meant to stop.
guards_destroys_before_apply() {
  local code plan_n guard_n apply_n
  code=$(code_of "$1")
  # The carried script, the one CI tests — never a fetched copy.
  matches "$code" 'base64gzip\(file\("\$\{path\.module\}/\.\./\.\./scripts/ci/tf-apply-guard\.sh"\)\)' || return 1
  matches "$code" 'tf-apply-guard\.sh --unattended-plan /workspace/\.tf-plan\.json'                  || return 1
  matches "$code" 'terraform show -json tf\.plan > /workspace/\.tf-plan\.json'                       || return 1
  # A plain step, not a dynamic one: no input can switch it off.
  [ "$(printf '%s\n' "$code" | grep -B1 -E 'id +=? *"destroy-guard"' | head -1 | tr -d ' ')" = 'step{' ] || return 1
  matches "$code" 'script += local\.guard_step_script' || return 1
  # Between plan and apply, in that order.
  plan_n=$(printf '%s\n' "$code" | grep -nE 'id +=? *"plan"' | head -1 | cut -d: -f1)
  guard_n=$(printf '%s\n' "$code" | grep -nE 'id +=? *"destroy-guard"' | head -1 | cut -d: -f1)
  apply_n=$(printf '%s\n' "$code" | grep -nE 'id +=? *"apply"' | head -1 | cut -d: -f1)
  [ -n "$plan_n" ] && [ -n "$guard_n" ] && [ -n "$apply_n" ] || return 1
  [ "$plan_n" -lt "$guard_n" ] && [ "$guard_n" -lt "$apply_n" ] || return 1
  # A refusal must END the step. Without errexit, or with the call's status
  # swallowed, a refused plan falls through to the hash line below and the
  # apply runs it. Read from THIS heredoc only: another body's errexit would
  # satisfy a file-wide match and make the check vacuous.
  local body set_n call_n
  body=$(awk '/^  guard_step_script *= <<-EOT/,/^  EOT$/' "$1")
  set_n=$(printf '%s\n' "$body" | grep -nE '^[[:space:]]*set -euo pipefail[[:space:]]*$' | head -1 | cut -d: -f1)
  call_n=$(printf '%s\n' "$body" | grep -nE '^[[:space:]]*bash /workspace/tf-apply-guard\.sh --unattended-plan /workspace/\.tf-plan\.json \$\{local\.guard_allowed_args\}$' | head -1 | cut -d: -f1)
  [ -n "$set_n" ] && [ -n "$call_n" ] && [ "$set_n" -lt "$call_n" ] || return 1
  # The image has no plan reader on PATH; gcloud's bundled python3 must be put
  # there BEFORE the call, or every apply with changes is refused.
  local path_n
  path_n=$(printf '%s\n' "$body" | grep -nF 'ln -s /usr/lib/google-cloud-sdk/platform/bundledpythonunix/bin/python3 /usr/local/bin/python3' | head -1 | cut -d: -f1)
  [ -n "$path_n" ] && [ "$path_n" -lt "$call_n" ] || return 1
  # The JSON the guard judges is the one rendered from THIS tf.plan (#1588): the
  # plan step hashes both, and the guard checks that pair — and stops — before
  # the call that reads the JSON. A check after the call, or one that does not
  # exit, binds nothing.
  # The same absolute path the apply's hash names, so both bind one file. HCL
  # interpolation, matched literally.
  # shellcheck disable=SC2016
  matches "$code" "sha256sum '\\\$\{local\.guard_plan_file\}' /workspace/\.tf-plan\.json > /workspace/\.tf-plan\.sha256" || return 1
  local verify_n
  verify_n=$(printf '%s\n' "$body" | grep -nE '! sha256sum -c /workspace/\.tf-plan\.sha256; then$' | head -1 | cut -d: -f1)
  [ -n "$verify_n" ] && [ "$set_n" -lt "$verify_n" ] && [ "$verify_n" -lt "$call_n" ] || return 1
  [ "$(printf '%s\n' "$body" | sed -n "$((verify_n + 2))p" | tr -d ' ')" = 'exit1' ] || return 1
  # The apply runs only the plan the guard hashed.
  matches "$code" 'sha256sum .*> /workspace/\.apply-guarded'  || return 1
  matches "$code" '! sha256sum -c /workspace/\.apply-guarded' || return 1
}

# 18. The allow-list is a list of exact type names, instance templates by
#     default, and a consumer can only narrow it (#1588): every entry must be
#     one of a fixed set of immutable types, which is exactly the two template
#     types. A pattern, a broad default, or a deny-list in place of the fixed
#     set is the allow-list reading as one while allowing a database, a bucket
#     or an IAM policy to be replaced with nobody watching.
allows_only_template_replacements_by_default() {
  local block; block=$(var_block unattended_destroy_allowed_types "$1")
  matches "$block" 'default *= *\["google_compute_instance_template", "google_compute_region_instance_template"\]' || return 1
  matches "$block" 'regex\("\^\[a-z\]\[a-z0-9_\]\*\$"' || return 1
  # Default-deny: membership in the fixed set, for EVERY entry, and the set is
  # the two templates and nothing else.
  matches "$block" '^[[:space:]]*for t in var\.unattended_destroy_allowed_types :[[:space:]]*$' || return 1
  matches "$block" '^[[:space:]]*contains\(\["google_compute_instance_template", "google_compute_region_instance_template"\], t\)[[:space:]]*$' || return 1
}

# 20. Every cloud-sdk step runs a digest-pinned image (#1588). The destroy
#     guard reads the plan with that image's jq or python3, so a tag that moves
#     changes the reader deciding what an unattended apply may destroy, with
#     nothing merged here — the same reason the terraform image is pinned.
pins_the_cloud_sdk_image() {
  local code; code=$(code_of "$1")
  matches "$code" '^[[:space:]]*cloud_sdk_image *= *"gcr\.io/google\.com/cloudsdktool/cloud-sdk@sha256:[0-9a-f]{64}"$' || return 1
  # No step names the image any other way, and none uses a tag.
  ! matches "$code" 'name *= *"[^"]*cloudsdktool' || return 1
  ! matches "$code" 'cloud-sdk:'                  || return 1
  # The three steps that need gcloud/jq/python — guard, report, alert policies.
  [ "$(printf '%s\n' "$code" | grep -cE '^[[:space:]]*name *= *local\.cloud_sdk_image$')" -eq 3 ] || return 1
}

# 19. The alert-policy step is OPT-IN (#1594). The owner does not want CI alert
#     email, ever, and deleted every policy by hand on 2026-10-14; with the old
#     `true` default the next scheduled apply in every pool project recreated
#     them, because roots pin `?ref=v5` and never set the flag. A root turns it
#     on only with the owner's explicit consent.
alert_policies_are_opt_in() {
  local block; block=$(var_block manage_alert_policies "$1")
  matches "$block" '^[[:space:]]*default[[:space:]]*=[[:space:]]*false[[:space:]]*$' || return 1
  ! matches "$block" 'default[[:space:]]*=[[:space:]]*true' || return 1
}

# 21. No shell variable Cloud Build reads as a substitution. Cloud Build
#     templates the build config before any step runs: `$PWD` or `${HOME}` in a
#     step is a substitution key, and a key that is not a built-in refuses the
#     WHOLE build at submit — no step, no log, an empty TRIGGER_NAME in
#     `builds list`. The trigger is written by the apply it runs, so the first
#     apply that ships one is the last apply that runs (2026-10-24: 'key in the
#     template "PWD" is not a valid built-in substitution'). Lower-case shell
#     variables are not substitution syntax, `$$` is Cloud Build's escape, and a
#     built-in or a `_USER` key is meant.
names_no_substitution_cloud_build_rejects() {
  local refs
  refs=$(code_of "$1" \
    | grep -oE '(^|[^$])\$\{?[A-Z_][A-Z0-9_]*' \
    | sed -E 's/^[^$]?\$\{?//' \
    | grep -vxE '_[A-Z0-9_]+|PROJECT_ID|PROJECT_NUMBER|BUILD_ID|LOCATION|TRIGGER_NAME|TRIGGER_BUILD_CONFIG_PATH|COMMIT_SHA|SHORT_SHA|REVISION_ID|BRANCH_NAME|TAG_NAME|REF_NAME|REPO_NAME|REPO_FULL_NAME|SERVICE_ACCOUNT_EMAIL|SERVICE_ACCOUNT')
  [ -z "$refs" ]
}

echo "apply-trigger self-test:"

# The helpers carry the traps they were written to avoid, so they are checked
# before anything relies on them. A match on the FIRST line of a large input is
# the pipefail/SIGPIPE worst case; and `var_block` must isolate ONE variable, or
# check 2 reads a `default` belonging to a different variable and passes on a
# module that has one.
if matches "$(seq 1 20000)" '^1$' && ! matches "$(seq 1 20000)" '^abc$'; then
  ok
else
  bad "matches() is unreliable on a large input — every check below is untrustworthy"
fi
if matches "$(var_block 'branch' "$VARS")" 'default *= *"main"' \
   && ! matches "$(var_block 'service_account' "$VARS")" 'default *= *"main"'; then
  ok
else
  bad "var_block() does not isolate one variable — the required-input check would read another variable's default"
fi

check() { if "$1" "$2"; then ok; else bad "$3"; fi; }

check mints_and_grants_nothing                    "$MAIN" "the trigger module creates an identity or grants a role — its blast radius is now decided by its own diff"
check takes_the_account_as_a_required_input       "$VARS" "service_account has a default — a consumer root can name no account, and there is nothing to review"
check applies_the_plan_it_printed                 "$MAIN" "the apply re-plans instead of applying the saved plan"
check derives_both_branch_spellings_from_one_input "$MAIN" "the scheduled run and the push filter can disagree about which branch applies"
check declares_where_logs_go                      "$MAIN" "no logging option — the build is refused at submit time, on the first push"
check pins_the_terraform_image                    "$MAIN" "the terraform image floats — an unattended apply can break with nothing merged"
check fires_only_for_the_root_it_applies          "$MAIN" "the trigger fires on every commit in the repository"
check runs_each_tool_in_an_image_that_has_it      "$MAIN" "a step calls a tool its image does not carry — the report fails with 'not found' and looks broken"
check selects_one_github_generation               "$MAIN" "the trigger does not pick its GitHub generation from the project — the wrong one is created healthy and never fires"
check defaults_to_the_generation_already_deployed "$VARS" "github_connection has a default — every already-onboarded 1st-gen root would move generation at its next -upgrade"
check passes_the_backend_config_through           "$MAIN" "init drops backend_config, or builds it unsorted — a root that supplies its bucket at init time cannot use this module, or its trigger is rewritten on every apply"
check rejects_a_credential_in_backend_config      "$VARS" "backend_config accepts a credential key — it would be stored in the trigger's build config and printed in every build log, with nothing going red"
check reconciles_alerts_without_gating_the_apply  "$MAIN" "the alert-policy step is missing, fetches its script at build time, or propagates its exit status — a project silently runs unmonitored, or a missing monitoring grant turns every apply in the fleet red"
check fails_the_plan_before_the_build_is_unschedulable "$MAIN" "nothing measures the embedded script — past roughly 128 KiB Cloud Build accepts the build, never schedules it, and reports nothing anywhere"
check names_no_inbox                              "$VARS" "an email address is defaulted in the module — ten roots would page an inbox nobody chose, and it would work, which is why nothing would go red"
check constrains_the_value_it_shells_out          "$VARS" "alert_notification_email reaches a shell command unvalidated — a quote in it runs arbitrary commands as the project's build account"
check declares_the_schedule_is_running            "$MAIN" "the scheduler job does not state paused = false — a job paused by hand stays paused through every later apply, with no diff in any plan and nothing red anywhere"
check guards_destroys_before_apply                "$MAIN" "the destroy guard is missing, conditional, after the apply, or not bound to the applied plan — an unattended apply can destroy anything the account can (#1567)"
check allows_only_template_replacements_by_default "$VARS" "unattended_destroy_allowed_types is broader than instance templates by default, accepts a pattern, or can name a type outside the fixed immutable set (#1567, #1588)"
check pins_the_cloud_sdk_image                    "$MAIN" "a cloud-sdk step runs a floating tag — the reader that judges an unattended destroy can change with nothing merged (#1588)"
check alert_policies_are_opt_in                   "$VARS" "manage_alert_policies is on by default — the next scheduled apply recreates every CI alert policy the owner deleted, and the emails start again (#1594)"
check names_no_substitution_cloud_build_rejects "$MAIN" "a step names a shell variable Cloud Build reads as a substitution — every build of the trigger is refused at submit, and the trigger can never apply its own fix"

mutate() { # <description> <file> <sed-program> <predicate> — predicate must go false
  local desc="$1" f="$2" prog="$3" pred="$4" tmp
  tmp=$(mktemp)
  sed "$prog" "$f" >"$tmp"
  # A sed that matches nothing leaves the file as it was; the predicate then
  # fails on the CORRECT module only if the predicate is broken, and otherwise
  # reports a pass for a mutation that never happened.
  if cmp -s "$f" "$tmp"; then bad "mutation is vacuous (sed changed nothing): $desc"; rm -f "$tmp"; return; fi
  if "$pred" "$tmp"; then bad "mutation not detected: $desc"; else ok; fi
  rm -f "$tmp"
}

# Every mutation is phrased the way the real edit would be: something failed,
# and this makes it pass.
mutate "'the CD account is missing in the new project' — the module creates one" "$MAIN" \
  's|resource "google_cloudbuild_trigger"|resource "google_service_account"|' mints_and_grants_nothing
mutate "'the apply cannot write state' — one small grant added here" "$MAIN" \
  's|resource "google_cloud_scheduler_job"|resource "google_storage_bucket_iam_member"|' mints_and_grants_nothing
mutate "'every project uses the same CD account' — made a default" "$VARS" \
  's|^variable "service_account" {|variable "service_account" {\n  default = "cd@example.iam.gserviceaccount.com"|' takes_the_account_as_a_required_input
# SC2016 off for the three below: the `${...}` is HCL interpolation being matched
# LITERALLY in the module source. Expanding it in the shell is the bug the
# warning describes in reverse — `${var.terraform_version}` would become empty,
# the sed would match nothing, and the mutation would be silently vacuous:
# a mutation that changes nothing always "goes false" and reports a pass.
# shellcheck disable=SC2016
mutate "'Saved plan is stale' — apply re-plans instead" "$MAIN" \
  's|terraform apply -input=false -lock-timeout=${var.lock_timeout} tf.plan|terraform apply -input=false -auto-approve|' applies_the_plan_it_printed
mutate "'the scheduled run cannot find the branch' — the push regex reused for the run" "$MAIN" \
  's|source    = { branchName = var.branch }|source    = { branchName = local.branch_regex }|' derives_both_branch_spellings_from_one_input
mutate "'logs are in Cloud Logging anyway' — the option dropped" "$MAIN" \
  's|logging = "CLOUD_LOGGING_ONLY"|logging = "NONE"|' declares_where_logs_go
# shellcheck disable=SC2016
mutate "'pin a version nobody has to bump' — floating image" "$MAIN" \
  's|hashicorp/terraform:${var.terraform_version}|hashicorp/terraform:latest|' pins_the_terraform_image
mutate "'the tag is exact, that is enough' — the shipped version loses its digest" "$MAIN" \
  '/^    "[0-9.]*" = "sha256:/d' pins_the_terraform_image
# shellcheck disable=SC2016
mutate "'one step on the tag is harmless' — a step names the image itself" "$MAIN" \
  '0,/name       = local.terraform_image/ s|name       = local.terraform_image|name       = "hashicorp/terraform:${var.terraform_version}"|' pins_the_terraform_image
# shellcheck disable=SC2016
mutate "'one step instead of two' — terraform output moved into the gcloud image" "$MAIN" \
  's|mig=$(cat /workspace/.mig-name 2>/dev/null \|\| true)|mig=$(terraform output -raw mig_name)|' runs_each_tool_in_an_image_that_has_it
mutate "'the tfvars live outside the root and the apply never fires' — scope removed" "$MAIN" \
  's|included_files = local.included_files|included_files = []|' fires_only_for_the_root_it_applies
# The gen2 push filter written the way somebody would type it while testing one
# project — literal, correct there, and wrong on every root that watches another
# branch. Check 4 reads the gen1 block only, so nothing else would catch it.
mutate "'just watch main' — the 2nd-gen filter hard-coded" "$MAIN" \
  '/dynamic "repository_event_config"/,/^  }/ s|branch = local.branch_regex|branch = "^main$"|' selects_one_github_generation
# "One of them is dead code" — the reading that makes a fleet 1st-gen forever.
mutate "'this project is 1st gen, drop the other block' — gen2 made unreachable" "$MAIN" \
  's|for_each = local.gen2 ? \[1\] : \[\]|for_each = []|' selects_one_github_generation
mutate "'new projects are all 2nd gen now' — made the default" "$VARS" \
  '/^variable "github_connection"/,/^}/ s|default     = null|default     = "github"|' defaults_to_the_generation_already_deployed
# "Nobody passes it, and concat() is noise" — the simplification that silently
# locks out every root whose backend is supplied at init time.
# shellcheck disable=SC2016
mutate "'no consumer sets backend_config' — init flattened back to a literal list" "$MAIN" \
  's|\[for k in sort(keys(var.backend_config)) : "-backend-config=${k}=${var.backend_config\[k\]}"\],|[],|' passes_the_backend_config_through
# The obvious way to write it, and the one that makes the trigger a permanent
# diff: correct output, unstable order.
mutate "'sort() is pointless on a map' — ordering dropped" "$MAIN" \
  's|for k in sort(keys(var.backend_config))|for k in keys(var.backend_config)|' passes_the_backend_config_through
# "The description already says not to" — the credential denylist deleted in
# favour of the sentence it exists because nobody reads.
mutate "'the docs cover it' — credential denylist removed" "$VARS" \
  '/setintersection/,/^  }$/d' rejects_a_credential_in_backend_config
# The version written from one backend's docs, which lets `Credentials` past.
mutate "'keys are lowercase anyway' — case folding dropped" "$VARS" \
  's|for k in keys(var.backend_config) : lower(k)|for k in keys(var.backend_config) : k|' rejects_a_credential_in_backend_config

# "A step that can fail should fail the build" — the reasonable-sounding edit
# that turns a missing monitoring grant into a red apply in every project.
mutate "'a failure should be a failure' — the exit status propagated" "$MAIN" \
  's/|| rc=\$?/|| exit $?/' reconciles_alerts_without_gating_the_apply
# "Embedding a 30KB script in the build config is silly" — and the fetch makes
# every apply depend on github.com, running whatever the tag serves today.
mutate "'just fetch the script' — carried copy replaced with a download" "$MAIN" \
  's#printf .*base64 -d.*#curl -fsSL https://example/x.sh -o /workspace/ensure-alert-policies.sh#' reconciles_alerts_without_gating_the_apply
# THE EDIT THAT SHIPPED. `script` is the newer field and `args` is what every
# other step in this file uses, so writing it the way its neighbours are written
# is the natural mistake — and it is invisible until a build fires.
mutate "'write it like the other steps' — the body moved back into args" "$MAIN" \
  's|        script = local.alert_step_script|        entrypoint = "bash"\n        args       = ["-c", local.alert_step_script]|' reconciles_alerts_without_gating_the_apply
# "The precondition is noise, terraform validate passes either way" — and it
# does, right up to the size where the build is accepted and never runs.
mutate "'a magic number in a precondition' — the size guard removed" "$MAIN" \
  '/lifecycle {/,/^  }/d' fails_the_plan_before_the_build_is_unschedulable
# "The guard should just measure the script" — and a root that set
# manage_alert_policies = false gets a plan failure about a step it does not have.
mutate "'the flag is irrelevant to a length' — opt-out dropped from the guard" "$MAIN" \
  's|condition     = !var.manage_alert_policies \|\| length|condition     = length|' fails_the_plan_before_the_build_is_unschedulable
# "Everyone gets the same alerts anyway" — the default that quietly pages an
# inbox no project chose.
mutate "'give it a sensible default' — an address defaulted in the module" "$VARS" \
  '/^variable "alert_notification_email"/,/^}/ s|default     = null|default     = "ci-oncall@example.com"|' names_no_inbox

# "It is an email address, what could it contain" — the validation deleted.
mutate "'the type already says string' — address validation removed" "$VARS" \
  '/^variable "alert_notification_email"/,/^}/ { /validation {/,/^  }$/d }' constrains_the_value_it_shells_out

# "It is enabled, why say so" — and that omission is what let a hand-paused job
# survive two days of applies on one consumer project, unseen by every plan.
#
# The address is the same normalized shape the check reads, not the line as it
# is written today: an exact `^  paused = false$` would stop matching the moment
# terraform fmt re-indented it or somebody appended a comment, and a mutation
# that deletes nothing is a mutation this file reports as "not detected" — a red
# test over an edit nobody made.
mutate "'terraform does not need to state the obvious' — paused dropped" "$MAIN" \
  '/^resource "google_cloud_scheduler_job"/,/^}/ { /^[[:space:]]*paused[[:space:]]*=[[:space:]]*false/d }' declares_the_schedule_is_running

# The destroy guard (#1567), each edit phrased as the fix for a red build.
mutate "'the guard refuses our release' — the step deleted" "$MAIN" \
  '/id     = "destroy-guard"/,/script = local.guard_step_script/d' guards_destroys_before_apply
mutate "'make the guard optional' — every step made dynamic" "$MAIN" \
  's|^    step {$|    dynamic "step" {|' guards_destroys_before_apply
mutate "'show -json is slow' — the plan JSON never rendered" "$MAIN" \
  's|terraform show -json tf.plan > /workspace/.tf-plan.json|true|' guards_destroys_before_apply
mutate "'the marker check failed on a re-run' — apply stops checking the guard's hash" "$MAIN" \
  's|! sha256sum -c /workspace/.apply-guarded|false|' guards_destroys_before_apply
mutate "'run the guard after, as a report' — guard placed after the apply" "$MAIN" \
  's|id     = "destroy-guard"|id     = "destroy-guard-report"|; s|id         = "mig-name"|id = "destroy-guard"|' guards_destroys_before_apply
mutate "'the guard's exit kills the step' — errexit dropped from the guard body" "$MAIN" \
  '/^  guard_step_script *= <<-EOT/,/^  EOT$/ { /set -euo pipefail/d; }' guards_destroys_before_apply
# shellcheck disable=SC2016  # ${local...} is HCL, matched literally.
mutate "'a refusal should not fail the build' — the guard's status swallowed" "$MAIN" \
  's|--unattended-plan /workspace/.tf-plan.json ${local.guard_allowed_args}$|& \|\| true|' guards_destroys_before_apply
mutate "'the controller template is recreated too' — default broadened to instances" "$VARS" \
  '/^variable "unattended_destroy_allowed_types"/,/^}/ s|"google_compute_region_instance_template"\]|"google_compute_region_instance_template", "google_compute_instance"]|' allows_only_template_replacements_by_default
mutate "'let callers pass a pattern' — name validation removed" "$VARS" \
  '/^variable "unattended_destroy_allowed_types"/,/^}/ s|regex("^\[a-z\]\[a-z0-9_\]\*\$", t)|true|' allows_only_template_replacements_by_default

# #1588 — the hardening of the same guard, each edit again a fix for a red build.
mutate "'our Cloud SQL instance needs a new tier' — a database added to the fixed set" "$VARS" \
  '/^variable "unattended_destroy_allowed_types"/,/^}/ s|"google_compute_region_instance_template"\], t)|"google_compute_region_instance_template", "google_sql_database_instance"], t)|' allows_only_template_replacements_by_default
mutate "'just keep identities out' — the allow-list turned back into a deny-list" "$VARS" \
  '/^variable "unattended_destroy_allowed_types"/,/^}/ s|contains(\["google_compute_instance_template", "google_compute_region_instance_template"\], t)|!contains(["google_service_account", "google_secret_manager_secret"], t)|' allows_only_template_replacements_by_default
mutate "'the allow-list validation is redundant with the default' — fixed-set check deleted" "$VARS" \
  '/^variable "unattended_destroy_allowed_types"/,/^}/ { /^    condition = alltrue(\[$/,/^    \])$/d; }' allows_only_template_replacements_by_default
mutate "'the hash check fails on a re-run' — the plan/JSON pair check deleted" "$MAIN" \
  '/^  guard_step_script *= <<-EOT/,/^  EOT$/ { /if \[ ! -f \/workspace\/\.tf-plan\.sha256 \]/,/^    fi$/d; }' guards_destroys_before_apply
mutate "'a hash mismatch is only a warning' — the pair check no longer exits" "$MAIN" \
  '/^  guard_step_script *= <<-EOT/,/^  EOT$/ { /tf-plan\.sha256; then$/,/^    fi$/ s|exit 1|true|; }' guards_destroys_before_apply
mutate "'judge first, then check' — the pair check moved after the guard call" "$MAIN" \
  '/^  guard_step_script *= <<-EOT/,/^  EOT$/ { /if \[ ! -f \/workspace\/\.tf-plan\.sha256 \]/,/^    fi$/d; s|^\(    sha256sum .*/workspace/\.apply-guarded\)$|    if [ ! -f /workspace/.tf-plan.sha256 ] \|\| ! sha256sum -c /workspace/.tf-plan.sha256; then\n      echo late\n      exit 1\n    fi\n\1|; }' guards_destroys_before_apply
mutate "'the JSON is derived, hash the plan alone' — the JSON dropped from the pair" "$MAIN" \
  's| /workspace/.tf-plan.json > /workspace/.tf-plan.sha256| > /workspace/.tf-plan.sha256|' guards_destroys_before_apply
mutate "'digests are unreadable' — the cloud-sdk image back on its tag" "$MAIN" \
  's|cloud-sdk@sha256:[0-9a-f]*"|cloud-sdk:slim"|' pins_the_cloud_sdk_image
mutate "'the report step is harmless' — one step back on the literal tag" "$MAIN" \
  '0,/name       = local.cloud_sdk_image/ s|name       = local.cloud_sdk_image|name       = "gcr.io/google.com/cloudsdktool/cloud-sdk:slim"|' pins_the_cloud_sdk_image
mutate "'Docker Hub is faster' — a step moved to another, unpinned image" "$MAIN" \
  '0,/name   = local.cloud_sdk_image/ s|name   = local.cloud_sdk_image|name   = "google/cloud-sdk:slim"|' pins_the_cloud_sdk_image

# "Four projects had no alerts, so make them the default" — the edit #1594 undid.
mutate "'a project that forgets needs it most' — alerts back on by default" "$VARS" \
  '/^variable "manage_alert_policies"/,/^}/ s|default     = false|default     = true|' alert_policies_are_opt_in

# The edit that shipped it: the plan's own directory, spelled the shell way.
# shellcheck disable=SC2016
mutate "'hash it where it sits' — the plan path taken from \$PWD" "$MAIN" \
  "s|sha256sum '\${local.guard_plan_file}' /workspace/.tf-plan.json|sha256sum \"\$PWD/tf.plan\" /workspace/.tf-plan.json|" names_no_substitution_cloud_build_rejects
mutate "'braces are safer' — the same variable in its braced form" "$MAIN" \
  "s|sha256sum '\${local.guard_plan_file}' /workspace/.tf-plan.json|sha256sum \"\${HOME}/tf.plan\" /workspace/.tf-plan.json|" names_no_substitution_cloud_build_rejects

printf '  %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
