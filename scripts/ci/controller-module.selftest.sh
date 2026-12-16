#!/usr/bin/env bash
# Self-test for the seam between a pool and the controller that serves it.
#
# The controller is now a module of its own, and everything it needs about a
# pool travels as data: a `pool_descriptor` output on one side, a `ci-pools`
# JSON table on the other, parsed by pool-table.sh on the VM. Terraform checks
# none of that. `jsonencode` will happily encode a key the parser has never
# heard of, and the parser will happily default the column that key was supposed
# to fill — so a typo does not fail an apply, it produces a pool that drains on
# somebody else's grace period.
#
# The four things that break silently, and are checked here:
#
#   1. The controller module reads the decision scripts from its SIBLING module.
#      That resolves for a `git::…//modules/x` source (the clone carries the
#      whole repository) and not for an archive or registry source. A path that
#      stops resolving is `file()` failing at plan — but a path that resolves to
#      the WRONG place is a controller booting with a startup script that is
#      missing a rule, which runs, and quietly never drains.
#   2. The two modules each build the startup script from their own `join`.
#      Two lists drift. A controller missing recycle-decision.sh boots fine.
#   3. Every key of `pool_descriptor` is a column pool-table.sh actually reads.
#   4. Every column with NO safe default is in the descriptor. `mig` is the
#      worst of them: absent, the row is rejected, the pool is never ticked, and
#      its ONLY_UP autoscaler holds its last size while the dashboard is green.
#
# Tenancy-agnostic — no customer literals.

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
POOL_TF="$ROOT/modules/ci-runner-host-pool"
CTRL_TF="$ROOT/modules/ci-runner-controller"
TABLE="$POOL_TF/scripts/pool-table.sh"

pass=0
fail=0
check() { # <name> <expected> <actual>
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
    pass=$((pass + 1))
  else
    echo "FAIL $1: expected [$2] got [$3]"
    fail=$((fail + 1))
  fi
}

# --- 1 + 2. the same scripts, in the same order, and all of them on disk -------

# The pool module names them `${path.module}/scripts/x.sh`; the controller module
# names them `${local.pool_scripts}/x.sh`. Reduced to bare filenames, the two
# lists must be identical — including ORDER, because pool-table.sh has to be
# concatenated before the controller that calls pool_table_parse at file scope.
# `controller_startup_source`, not `controller_startup`: the value that reaches
# metadata is now a wrapper that gunzips this one, so the join is what the two
# lists have to be read out of. Matching the shorter name would also match the
# wrapper.
pool_list=$(sed -n '/controller_startup_source = join(/,/^  ])$/p' "$POOL_TF/main.tf" |
  grep -o 'scripts/[a-z-]*\.sh' | sed 's|scripts/||')
ctrl_list=$(sed -n '/controller_startup_source = join(/,/^  ])$/p' "$CTRL_TF/main.tf" |
  grep -o 'pool_scripts}/[a-z-]*\.sh' | sed 's|pool_scripts}/||')

check "the controller module builds its startup from the same scripts, in order" \
  "$pool_list" "$ctrl_list"

# A non-empty list, so a `sed` range that silently matches nothing cannot make
# the assertion above pass by comparing two empty strings.
check "the extraction found a script list at all" \
  yes "$([ "$(printf '%s\n' "$pool_list" | grep -c .)" -ge 8 ] && echo yes || echo no)"

missing=""
while read -r f; do
  [ -n "$f" ] || continue
  [ -f "$POOL_TF/scripts/$f" ] || missing="$missing $f"
done <<EOF
$ctrl_list
EOF
check "every script the controller module names is on disk beside it" "" "$missing"

# The relative hop itself, spelled as Terraform spells it. A rename of either
# module directory turns `file()` into a plan-time error nobody sees until the
# next apply of a repository that is not this one.
check "the sibling path the controller module uses resolves" yes \
  "$([ -d "$CTRL_TF/../ci-runner-host-pool/scripts" ] && echo yes || echo no)"

# --- 3 + 4. the descriptor speaks the parser's vocabulary ----------------------

# The columns, read out of the parser rather than restated here: every default
# in its jq block plus the columns that are COMPARED instead of defaulted. The
# compared ones are the booleans — in jq the string "false" is truthy, so they
# are written `(if (.x == true or .x == "true") ...)` and carry no `//`. They
# used to be one column and were matched by name; a second one arrived with
# #948, so they are matched by shape now and a third costs nothing.
columns=$(
  {
    sed -n '/^  rows=/,/@tsv/p' "$TABLE" | grep -o '(\.[a-z_]* //' |
      tr -d '(. /'
    sed -n '/^  rows=/,/@tsv/p' "$TABLE" | grep -o '(\.[a-z_]* ==' |
      tr -d '(. ='
  } | sort -u
)
check "the parser still declares twenty columns" 20 \
  "$(printf '%s\n' "$columns" | grep -c .)"

# `value = {` inside the pool_descriptor output, keys only.
descriptor=$(sed -n '/^output "pool_descriptor"/,/^}/p' "$POOL_TF/outputs.tf" |
  grep -oE '^    [a-z_]+ +=' | tr -d ' =' | sort -u)
check "the descriptor was found" yes \
  "$([ "$(printf '%s\n' "$descriptor" | grep -c .)" -ge 10 ] && echo yes || echo no)"

# A key the parser never reads is not an error anywhere: jsonencode writes it,
# jq ignores it, and the column it was meant to fill quietly takes its default.
unknown=""
while read -r k; do
  [ -n "$k" ] || continue
  printf '%s\n' "$columns" | grep -cx "$k" >/dev/null || unknown="$unknown $k"
done <<EOF
$descriptor
EOF
check "no descriptor key is a column the parser does not read" "" "$unknown"

# The four with no safe default. `slots` defaults to 1 and `host_os` to linux —
# wrong, but survivable and visible. These four are not: an absent `mig` or
# `region` rejects the row outright, and an absent `runner_labels` matches no
# job under GitHub's superset rule, so the pool reports zero demand forever
# while looking perfectly healthy.
for required in name mig region runner_labels; do
  printf '%s\n' "$descriptor" | grep -cx "$required" >/dev/null && r=yes || r=no
  check "the descriptor carries '$required', which has no safe default" yes "$r"
done

# The controller module's own `pools` type must accept every column, or a
# consumer setting one gets "an argument named X is not expected here" — at
# plan, which is the good failure, but only if the type is actually complete.
accepted=$(sed -n '/^  type = list(object({/,/^  }))$/p' "$CTRL_TF/variables.tf" |
  grep -oE '^    [a-z_]+ +=' | tr -d ' =' | sort -u)
check "the controller module's pools type accepts every column" \
  "$(printf '%s\n' "$columns")" "$(printf '%s\n' "$accepted")"

# --- 5. a pool can genuinely be built without a controller ---------------------

grep -qF 'count = var.manage_controller ? 1 : 0' "$POOL_TF/main.tf" && r=yes || r=no
check "manage_controller really removes the pool's own controller" yes "$r"

# And the table is rendered by the controller module ONLY. Rendering it in the
# pool module too would rewrite every existing controller's metadata to say what
# it already says, on whatever apply happened to be next.
grep -q '"ci-pools"' "$POOL_TF/main.tf" && r=yes || r=no
check "the pool module still renders one key per field, not a table" no "$r"

# --- 6. the controller is a managed group, and never two of them (#308) -------
#
# Both modules build the controller from a template held by a group of size 1,
# so a DELETED controller is rebuilt instead of staying deleted. Two properties
# of that arrangement are load-bearing and would fail silently if edited away,
# because both produce a plan that applies cleanly.
for m in "$POOL_TF" "$CTRL_TF"; do
  n=$(basename "$m")

  grep -q 'resource "google_compute_instance_group_manager" "controller"' "$m/main.tf" &&
    r=yes || r=no
  check "$n: the controller is a managed group, not a pet" yes "$r"

  # The pet is GONE, not merely joined by a group. Leaving the old resource in
  # place next to the new one is a plan that creates a second control plane and
  # reports success: two controllers, one repository, both counting demand and
  # both draining hosts.
  grep -q 'resource "google_compute_instance" "controller"' "$m/main.tf" &&
    r=yes || r=no
  check "$n: the standalone controller instance is gone, not duplicated" no "$r"

  # THE INVARIANT. A surge to two during a rolling replace is two controllers
  # serving one repository, each acting on a GitHub view the other is already
  # changing — briefly, on every apply that touches the startup script, which
  # is most of them.
  grep -A8 'resource "google_compute_instance_group_manager" "controller"' "$m/main.tf" |
    grep -q 'max_surge_fixed *= *0' && r=yes || r=no
  if [ "$r" = no ]; then
    # The block is longer than 8 lines in one module; widen rather than assume.
    sed -n '/resource "google_compute_instance_group_manager" "controller"/,/^}/p' "$m/main.tf" |
      grep -q 'max_surge_fixed *= *0' && r=yes || r=no
  fi
  check "$n: the group never surges to two controllers" yes "$r"

  # Autohealing grants a health probe the authority to DELETE the control
  # plane. A probe that cannot land — ranges not open to the tag, a central
  # firewall, the wrong port — then loops delete/rebuild/delete, which is worse
  # than the pet this replaced. Opt-in, and this asserts the default rather
  # than trusting a reviewer to notice a flipped bool.
  d=$(sed -n '/^variable "controller_autohealing"/,/^}/p' "$m/variables.tf" |
    grep -oE 'default *= *(true|false)' | grep -oE '(true|false)')
  check "$n: autohealing is off by default" false "$d"
done

# The port reaches the VM as an EMPTY STRING when autohealing is off, and the
# startup script has no default for it. A default there would open a listening
# socket on every controller in the fleet — the one machine holding the App
# installation token — to answer a probe nobody configured.
grep -q 'ci-health-port" = var.controller_autohealing ? tostring(var.controller_health_port) : ""' \
  "$POOL_TF/main.tf" && r=yes || r=no
check "the health port is empty unless autohealing asked for it" yes "$r"

sed -n '/^HEALTH_PORT=/,/^esac$/p' "$POOL_TF/scripts/controller-startup.sh" |
  grep -q 'HEALTH_PORT:=' && r=yes || r=no
check "the startup script never defaults the health port" no "$r"

# --- 7. the three couplings the probe path holds by literal, not by variable ---
#
# Enabling autohealing joins four files that never reference each other, and
# every one of these mismatches produces the SAME symptom: the probe does not
# answer, the group calls a healthy controller dead, and deletes it on a loop.
# None of them fails an apply and none of them is visible in a plan.

STARTUP="$POOL_TF/scripts/controller-startup.sh"
NET_TF="$ROOT/modules/ci-runner-network/main.tf"

# (a) The firewall opens a tag; the templates must carry that tag. The network
# module cannot reference either controller module — it is applied once per
# project, they are applied per pool — so the tag is a literal on both sides.
net_tag=$(sed -n '/resource "google_compute_firewall" "health_check"/,/^}/p' "$NET_TF" |
  grep -o '"ci-runner-[a-z-]*"' | tr -d '"' | grep -v '^ci-runner-host$' | head -1)
check "the health-check firewall opens the controller tag" "ci-runner-controller" "$net_tag"

for m in "$POOL_TF" "$CTRL_TF"; do
  n=$(basename "$m")
  sed -n '/resource "google_compute_instance_template" "controller"/,/^}/p' "$m/main.tf" |
    grep -q "\"$net_tag\"" && r=yes || r=no
  check "$n: the controller template carries the tag that firewall opens" yes "$r"
done

# (b) The responder's unit bind-mounts the heartbeat by ABSOLUTE path, inside a
# single-quoted heredoc that expands nothing. A change to STATE_DIR would move
# the file and leave the mount pointing at a path that no longer exists — and
# an absent bind source makes systemd refuse to start the unit, so this one at
# least fails loudly rather than answering 503.
state_dir=$(grep -m1 '^STATE_DIR=' "$STARTUP" | cut -d'"' -f2)
grep -q "^BindReadOnlyPaths=$state_dir/heartbeat\$" "$STARTUP" && r=yes || r=no
check "the responder binds the heartbeat from STATE_DIR, not from a stale path" yes "$r"

# And the tmpfs it is bound back into must be an ANCESTOR of that path, or the
# mount does nothing and the responder still sees the whole state directory —
# including api.body, which is the reason the tmpfs is there.
tmpfs=$(grep -m1 '^TemporaryFileSystem=' "$STARTUP" | cut -d= -f2 | cut -d: -f1)
case "$state_dir/" in
  "$tmpfs"/*) r=yes ;;
  *) r=no ;;
esac
check "the tmpfs covers the state directory it is meant to hide" yes "$r"

# (c) The bind source must EXIST when the unit starts. Absent, systemd refuses
# the unit; present-but-created-later never appears inside the namespace,
# because the responder does not exit and so is never restarted into a new one.
r=$(awk '/touch "\$STATE_DIR\/heartbeat"/ { t = NR }
         /^BindReadOnlyPaths=/ { b = NR }
         END { print (t > 0 && b > 0 && t < b) ? "yes" : "no" }' "$STARTUP")
check "the heartbeat is created before the unit that bind-mounts it" yes "$r"

# --- 8. the cordon reaches the HOST, not just GitHub (#948) -------------------
#
# A cordon deregisters the idle slots and gets HTTP 422 on the one that is
# executing — by design, that 422 is what protects the running job. But the
# held slot stays REGISTERED, so on a saturated pool GitHub keeps scheduling
# onto it, `busy` never reads 0, and RETIRE never fires: the host sits cordoned
# forever on a stale template, and because a cordoned host is exempt from
# `recycle_max_unavailable`, it blocks the recycle of every other host in its
# pool. Measured at 63 minutes with 18 runs queued.
#
# The second half of the cordon is therefore local: the controller writes
# `ci-cordon=1` onto the instance and the host's own root slot sweep stops each
# agent as that agent goes idle. A stopped agent is not long-polling, so it is
# not a scheduling target. Every check below is of a link that fails SILENTLY —
# the cordon still logs, still deregisters, still looks like it worked, and the
# pool livelocks exactly as it did before the fix.

_cordon=$(sed -n '/^cordon_host()/,/^}/p' "$STARTUP")

check "cordon_host writes the cordon flag onto the instance" yes \
  "$(printf '%s' "$_cordon" | grep -q 'add-metadata' && echo yes || echo no)"

check "and the flag it writes is the one the host reads" yes \
  "$(printf '%s' "$_cordon" | grep -q 'ci-cordon=1' && echo yes || echo no)"

# Explicit --project and --zone. A gcloud call in the controller that inherits
# either from the environment works on every host in the controller's own zone
# and silently addresses nothing for a pool whose MIG spans others.
for _flag in --project= --zone=; do
  check "the add-metadata call passes $_flag explicitly" yes \
    "$(printf '%s' "$_cordon" | grep -q -- "$_flag" && echo yes || echo no)"
done

# Gated per pool. The default is null, resolved by host_os: on for Linux, whose
# slot sweep obeys ci-cordon, off for Windows, whose hosts cannot.
check "stopping the host's agents is gated on the pool's flag" yes \
  "$(printf '%s' "$_cordon" | grep -q 'RECYCLE_CORDON_STOPS_AGENTS' && echo yes || echo no)"

d=$(sed -n '/^variable "recycle_cordon_stops_agents"/,/^}/p' "$POOL_TF/variables.tf" |
  grep -oE 'default *= *(true|false|null)' | grep -oE '(true|false|null)')
check "the pool module's cordon flag defaults to null (resolved by host_os)" null "$d"
r=$(grep -c 'coalesce(var.recycle_cordon_stops_agents, var.host_os == "linux")' "$POOL_TF/main.tf")
check "null resolves to on for Linux and off for Windows" 1 "$r"
r=$(grep -c 'tostring(var.recycle_cordon_stops_agents)' "$POOL_TF/main.tf")
check "the metadata renders the resolved value, never the raw null" 0 "$r"

# The zone is derived from the instance self-link the tick already holds — the
# one the MIG's managed-instance list hands it. Called with
# one argument the function still deregisters, so the loss is invisible: the
# cordon simply never converges.
# shellcheck disable=SC2016  # the `$host`/`$host_uri` here are source text being
# matched literally, not expansions this test wants resolved.
grep -q 'cordon_host "$host" "$host_uri"' "$STARTUP" && r=yes || r=no
check "the tick passes cordon_host the host's self-link so it can find the zone" yes "$r"

# The single-pool metadata path. A controller rendered by the pool module reads
# one key per field rather than the table, and a field with no key there reads
# empty — arming nothing, on precisely the pools that have no controller module.
grep -q '"ci-recycle-cordon-stops-agents"' "$POOL_TF/main.tf" && r=yes || r=no
check "the pool module renders the flag as its own metadata key too" yes "$r"
grep -q 'ci-recycle-cordon-stops-agents' "$STARTUP" && r=yes || r=no
check "and the controller reads that key when it has no table" yes "$r"
# Same for spot: a single-pool Spot controller with no key would never re-run a
# job lost to a reclaimed host.
grep -q '"ci-spot"' "$POOL_TF/main.tf" && r=yes || r=no
check "the pool module renders spot as its own metadata key" yes "$r"
grep -q 'instance/attributes/ci-spot' "$STARTUP" && r=yes || r=no
check "and the controller reads the spot key when it has no table" yes "$r"

# A cordoned host is short of registered slots BY DESIGN, for as long as the
# cordon lasts. Counted, it drives ci_slots_missing non-zero on every recycle
# and pages somebody for the fix working correctly.
grep -q 'cordoned" -eq 0 \] &&' "$STARTUP" && r=yes || r=no
check "cordoned hosts are excluded from the slots-missing accounting" yes "$r"

# --- the controller boot script still fits in a metadata value ----------------
#
# 2026-08-24: the HOST script outgrew the 256 KiB cap on a GCE metadata value.
# `terraform plan` reads clean — the length is only checked by the API — so the
# first sign was an Error 413 at create time inside an unattended nightly apply,
# and three pools sat for a day on a template whose boot script was already
# known broken and already fixed. Gzipping the host's script moved the identical
# error one resource down onto the CONTROLLER's template, which is this one:
# fourteen files concatenated, about 305 KiB.
#
# Both are wrapped now, and both are asserted at plan time. This gate is the
# cheaper half — it fails on the pull request that adds the fourteenth script,
# not on a machine at 04:00. Budget 240 KiB against the 256 KiB cap, because
# Terraform's base64gzip is Go's gzip at its default level while this measures
# the runner's gzip: a compression-level difference must not be what decides
# whether a fleet's control plane can be created.
_cap=262144
_margin=245760
_files=""
while read -r f; do
  [ -n "$f" ] || continue
  _files="$_files $POOL_TF/scripts/$f"
done <<EOF
$pool_list
EOF
# shellcheck disable=SC2086
_gz=$(cat $_files | gzip | base64 -w0 | wc -c)
check "the gzipped controller boot script fits in a metadata value (${_gz} < ${_margin}, cap ${_cap})" \
  yes "$([ "$_gz" -lt "$_margin" ] && echo yes || echo no)"

# --- and it travels as many lines, not one ------------------------------------
#
# Fitting is not sufficient, and this is the failure that cost more than the 413
# did. A metadata value carrying ONE line of six figures is accepted when the
# instance template is created — plan green, apply green — and then every
# `instances.insert` from that template fails after hanging about two minutes,
# with `Internal error` or `The service is currently unavailable` and no mention
# of metadata, a script, or a line.
#
# Measured 2026-08-26 against a live controller template in the fleet's region:
# five creates, five failures; the same template cloned with the base64 body
# folded to 76 columns booted first try and reached the controller's own code. A
# 174 KiB PLAIN-TEXT startup-script in a template creates fine, so neither the
# size nor the template is what GCE chokes on. Three controller MIGs sat at
# `creating: 1` for days over this, which is three pools stuck at zero hosts and
# two repositories with no runners at all. See #434.
# The Terraform expression VERBATIM, so the single quotes are the point: the
# `${...}` here is HCL interpolation that has to reach main.tf unexpanded.
# shellcheck disable=SC2016
_fold='join("\n", regexall(".{1,${local.b64_fold_columns}}", base64gzip(local.controller_startup_source)))'
# BOTH modules render a controller boot script, and for a while only one of them
# was asked: `ci-runner-controller` shipped with the size gate copied over and
# the fold and the line gate left behind, while these two checks read `$POOL_TF`
# twice and reported green. A check that names one module cannot notice the
# other, and the module it was not naming was rendering 127,328 characters on
# one line — under three thousand short of the width that failed every create.
for m in "$POOL_TF" "$CTRL_TF"; do
  check "the controller blob is folded, not one enormous line ($(basename "$m"))" \
    yes "$(grep -qF "$_fold" "$m/main.tf" && echo yes || echo no)"
  check "the plan refuses a controller boot script with a long line ($(basename "$m"))" \
    yes "$(grep -qF 'for line in split("\n", local.controller_startup) : line if length(line) > 4096' "$m/main.tf" && echo yes || echo no)"
done

# --- 9. a host's name, and who recognises it (#1486) --------------------------
#
# `instance_base_name` lets two pools with the SAME runner labels coexist under
# two controllers — a pool mid-move between projects — by giving one side's
# hosts and agents a different name. It is one line of Terraform, and it is one
# line only because of a chain nothing type-checks: the MIG names the instance,
# the host names its agents after the instance, and the controller reads the
# base name back off the live MIG rather than from the pool name or the pool
# table. Break any link and the plan still applies and every decision self-test
# still passes; what changes is that one controller starts reaping the other
# pool's agents and cancelling its pinned runs. So each link is asserted.
HOST_SH="$POOL_TF/scripts/host-startup.sh"
WIN_PS1="$POOL_TF/scripts/windows-host-startup.ps1"

# Blocks are extracted once and proved non-empty: a `sed` range that matches
# nothing would make every `no`-expecting check below pass on an empty string.
_base_var=$(sed -n '/^variable "instance_base_name"/,/^}/p' "$POOL_TF/variables.tf")
_hosts_mig=$(sed -n '/^resource "google_compute_region_instance_group_manager" "hosts"/,/^}/p' "$POOL_TF/main.tf")
_not_hosts_mig=$(sed '/^resource "google_compute_region_instance_group_manager" "hosts"/,/^}/d' "$POOL_TF/main.tf")
_collect_mig=$(sed -n '/^collect_mig()/,/^}/p' "$STARTUP")
for _blk in "$_base_var" "$_hosts_mig" "$_not_hosts_mig" "$_collect_mig"; do
  check "a block section 9 reads was actually found" yes \
    "$([ "$(printf '%s\n' "$_blk" | grep -c .)" -ge 5 ] && echo yes || echo no)"
done

# (a) An existing consumer plans no change: unset means the pool name.
check "instance_base_name defaults to null" 1 \
  "$(printf '%s\n' "$_base_var" | grep -cE '^  default +=  *null$')"
check "and null resolves to the pool name" 1 \
  "$(grep -cF 'instance_base_name = coalesce(var.instance_base_name, var.name)' "$POOL_TF/main.tf")"

# (b) The host MIG is named from it — and is the only thing that is.
check "the host MIG names its instances from the base name" \
  "local.instance_base_name" \
  "$(printf '%s\n' "$_hosts_mig" | grep -E '^  base_instance_name +=' | sed 's/.*= *//')"

# Everything else stays on the pool name: labels, the `pool` metric label, the
# cache prefix, tags, resource names. A second reader of the local is how a
# renamed pool would quietly lose its cache or stop matching its autoscaler
# filter; the variable itself is read exactly once, to build the local.
check "nothing outside the host MIG reads the base name" 0 \
  "$(printf '%s\n' "$_not_hosts_mig" | grep -c 'local\.instance_base_name')"
check "the variable is read once, by the local" 1 \
  "$(grep -c 'var\.instance_base_name' "$POOL_TF/main.tf")"
# shellcheck disable=SC2016  # HCL interpolation, matched literally.
for _keeps in \
  'runner_labels = join(",", concat(["self-hosted", var.name], var.runner_labels))' \
  'cache_prefix = "cache/${var.name}/"' \
  'pool      = var.name' \
  'metric.labels.pool = \"${var.name}\""' \
  'base_instance_name = "${var.name}-controller"'; do
  # Not `grep -q`: it exits at the first match, and under pipefail the printf
  # still writing a file-sized string dies of SIGPIPE — a match reads as "no".
  check "still on the pool name: ${_keeps%% *}" yes \
    "$(printf '%s\n' "$_not_hosts_mig" | grep -F -- "$_keeps" >/dev/null && echo yes || echo no)"
done

# (c) Ownership is the EXACT grammar `<base>-<4 chars>` (host-ownership.sh,
# #1487), so any distinct base separates two pools — `ci-x-b` beside `ci-x`
# included — and the plan no longer refuses one. What replaces the plan-time
# refusal is the helper itself: it must reach the controller from BOTH script
# lists, or every pool_owns_host call is "command not found" — a nonzero that
# reads as "not ours", i.e. a controller that silently owns nothing.
check "the host MIG carries no precondition on the base name" 0 \
  "$(printf '%s\n' "$_hosts_mig" | grep -c 'startswith(')"
for _list in "$POOL_TF/main.tf" "$ROOT/modules/ci-runner-controller/main.tf"; do
  check "host-ownership.sh is embedded in the controller script: ${_list#"$ROOT"/}" 1 \
    "$(grep -cE '^ +file\(.*/host-ownership\.sh"\),$' "$_list")"
done
# A literal $MIG_BASE in the searched text, not an expansion.
# shellcheck disable=SC2016
check "and the controller calls it, rather than a prefix glob" yes \
  "$(grep -qF 'pool_owns_host "$MIG_BASE"' "$STARTUP" && echo yes || echo no)"

# (d) Agents are named after the INSTANCE on both operating systems, never
# after the pool. A host script that built the name from `ci-pool` would
# register the old names under the new instances, and the controller — which
# joins an agent to a host by `<instance>-s` — would see every slot as missing.
# shellcheck disable=SC2016  # shell and PowerShell source, matched literally.
{
  check "linux: the host's own name is the instance name" 1 \
    "$(grep -cF 'HOSTNAME_SHORT=$(md "instance/name")' "$HOST_SH")"
  check "linux: an agent is <instance>-s<N>" 1 \
    "$(grep -cF 'name="$HOSTNAME_SHORT-s$idx-$(od -An -N4 -tx1 /dev/urandom' "$HOST_SH")"
  check "linux: the affinity label is host-<instance>" 1 \
    "$(grep -cF 'HOST_LABEL="host-$HOSTNAME_SHORT"' "$HOST_SH")"
  check "windows: the host's own name is the instance name" 1 \
    "$(grep -cE "InstanceName += Get-MetadataValue 'instance/name'" "$WIN_PS1")"
  check "windows: an agent is <instance>-s<N>" 1 \
    "$(grep -cF 'return "$InstanceName-s$Index"' "$WIN_PS1")"
}

# (e) The controller learns the base name from the live group — a GCE fact —
# and hands THAT to both rules that delete or cancel. This is why the base name
# is not a pool-table column: a shared controller, a per-pool controller and a
# hand-written descriptor all get it from the same place, and a table column
# would be a second copy that can disagree with the machines.
check "collect_mig reads the group's baseInstanceName" yes \
  "$(printf '%s\n' "$_collect_mig" | grep -q 'value(baseInstanceName,' && echo yes || echo no)"
# shellcheck disable=SC2016
check "the orphan reaper is bounded by it" 1 \
  "$(grep -cF 'orphan_decision "$name" "$status" "$busy" "$MIG_BASE"' "$STARTUP")"
# shellcheck disable=SC2016
check "the pinned-run rule is bounded by it" 1 \
  "$(grep -cF 'pinned_job_decision "$status" "$labels" "$RUNNER_MATCH_LABELS" "$MIG_BASE"' "$STARTUP")"

# #1596: a slot a live pin hold keeps unregistered is not lost capacity, and
# (2026-12-16) a vetoed stale-template reservation holds no budget slot. The
# veto has to sit BETWEEN the recycle verdict and the reserve arm -- below it,
# the reserve has already been published as surge -- and it has to release the
# reservation and restart the partial clock, or the hold only delays the churn.
# The region stops at the reserve arm, so the skip arm's own release (further
# down) cannot satisfy these.
# shellcheck disable=SC2016
_pre_reserve=$(sed -n '/verdict=\$(recycle_decision "\$status"/,/^      reserve:\*)$/p' "$STARTUP")
# shellcheck disable=SC2016
check "every recycle verdict asks recycle_pin_veto before the reserve arm" 1 \
  "$(printf '%s\n' "$_pre_reserve" | grep -cF 'hold_act=$(recycle_pin_veto "$verdict" "$cordoned" "$reserved_for")')"
# shellcheck disable=SC2016
check "and reads the hold only when the rule asks for it" 1 \
  "$(printf '%s\n' "$_pre_reserve" | grep -cF 'hold_act=$(recycle_pin_veto "$verdict" "$cordoned" "$reserved_for" "$hold")')"
# shellcheck disable=SC2016
check "a held capacity-lost host releases its reservation" 1 \
  "$(printf '%s\n' "$_pre_reserve" | grep -cF 'rm -f "$STATE_DIR/reserve-$host"')"
# shellcheck disable=SC2016
check "and restarts its partial clock" 1 \
  "$(printf '%s\n' "$_pre_reserve" | grep -cF 'rm -f "$STATE_DIR/partial-$host"')"
# shellcheck disable=SC2016
check "and gives its recycle budget back" 1 \
  "$(printf '%s\n' "$_pre_reserve" | grep -cF 'recycling=$((recycling - 1))')"
# One veto for every reason, above the reserve arm: the stale-template arm
# releasing its reservation like capacity-lost does is what keeps four pinned
# hosts from holding a pool's whole recycle budget (2026-12-16).
check "one veto arm, acting on the rule's verdict" 1 \
  "$(printf '%s\n' "$_pre_reserve" | grep -cxF '      veto*)')"
check "the release is not limited to capacity-lost" 0 \
  "$(printf '%s\n' "$_pre_reserve" | grep -cF '*:capacity-lost*)')"
check "the base name is not a descriptor key" 0 \
  "$(printf '%s\n' "$descriptor" | grep -cx 'instance_base_name')"
check "nor a column of the controller module's pools type" 0 \
  "$(printf '%s\n' "$accepted" | grep -cx 'instance_base_name')"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
