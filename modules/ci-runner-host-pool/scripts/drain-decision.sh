#!/usr/bin/env bash
# ci-runner-host-pool — the controller's drain decision, as a PURE function.
#
# WHY THIS FILE EXISTS
#
# A warm container host carries K concurrent jobs, not one. That single fact
# invalidates the scale-in model every pool in this fleet grew up with:
#
#   * one-VM-per-job could tolerate a MIG scale-in picking an arbitrary victim,
#     because the blast radius was one job and GitHub re-queues it. With K jobs
#     on a host the blast radius is K, and it is no longer tolerable.
#   * one-VM-per-job could delegate scale-down to the VM self-deleting after
#     its single job. A host that serves many jobs has no such moment.
#
# So the autoscaler is pinned to ONLY_UP (it may add hosts, never choose a
# victim) and the CONTROLLER owns every deletion. This file is the judgement
# half of that: given already-observed facts about one host, decide whether it
# may be drained. The caller owns all I/O — GitHub, gcloud, the metadata server
# — so this rule can be exercised by scripts/ci/drain-decision.selftest.sh
# instead of only in production.
#
# The one-VM-per-job predecessor of this rule (IntegrateIT reap-decision.sh)
# shipped INVERTED once: an online-but-idle runner was read as "still working"
# and therefore never reaped, which pinned a MIG at max_runners. A rule that
# cannot be tested is a rule that ships wrong.
#
# Tenancy-agnostic — no customer literals, no project/repo knowledge.

# mig_action_in_flight <current_action>
#
#   current_action : the MIG's `currentAction` for the host (NONE, CREATING,
#                    DELETING, ABANDONING, RECREATING, ...).
#
# Succeeds when the MIG is already REMOVING the host. drain_host() deletes
# through the MIG and returns as soon as the MIG accepts the request, so for the
# next tick or two the host still lists -- STOPPING, not gone -- and rule 1 of
# drain_decision reads STOPPING as a crashed host to reap. The second
# delete-instances then fails and the controller reports a drain error it caused
# itself. `currentAction` is what separates the two: a host stopped out of band
# reports NONE, a host being deleted reports DELETING. Observed 2026-09-18 on
# three consecutive scale-ins, 48s after each successful drain.
#
# Only DELETING and ABANDONING: every other action, empty included, leaves the
# host to the verdicts, so a missing column degrades to the old behaviour rather
# than to a host that is never reaped.
mig_action_in_flight() {
  case "${1:-}" in
    DELETING | ABANDONING) return 0 ;;
    *) return 1 ;;
  esac
}

# drain_decision <instance_status> <busy_slots> <idle_seconds> <grace_seconds> \
#                <pool_size> <min_hosts> <registration_state> \
#                [age_seconds] [register_grace_seconds] [roster_state] #                [absent_seconds] [consolidating]
#
#   instance_status     : GCE instanceStatus (RUNNING, TERMINATED, ...).
#   busy_slots          : how many of this host's K runner agents are executing
#                         a job right now, per the GitHub API.
#   idle_seconds        : how long busy_slots has been 0. Meaningless when
#                         busy_slots > 0; pass 0 there.
#   grace_seconds       : how long a host may sit at 0 busy slots before it is
#                         drain-eligible. THIS is the pool's drain latency --
#                         not a job TTL. Keeping it comfortably above a typical
#                         gap between pushes is what makes the host still warm
#                         for the next run.
#   pool_size           : RUNNING hosts in the MIG right now.
#   min_hosts           : the configured floor (warm floor, or 0).
#   registration_state  : the host's agents as GitHub sees them --
#                           present  = K agents registered and reachable
#                           partial  = some agents registered, some missing
#                           absent   = no agents registered at all
#                           unknown  = could not be determined (API/token failure)
#   age_seconds         : how long the controller has known this host. A host
#                         boots, installs nothing (golden image) but still has
#                         to fetch a registration token and config K agents, so
#                         it reads absent for MINUTES while being perfectly
#                         healthy. Default 0 keeps old callers honest: with no
#                         age they get the pre-boot-grace behaviour.
#   register_grace_seconds : how long absent is allowed to mean "still booting".
#   roster_state        : whether the GitHub runner listing the busy/registration
#                         columns were read from was READ IN FULL --
#                           complete = every registered agent in the repository
#                                      was seen
#                           partial  = the listing was truncated, capped, or
#                                      otherwise short of the whole roster
#                         Default "complete" keeps old callers on the previous
#                         behaviour, the same convention age_seconds uses.
#                         It exists because `absent` is not an observation, it
#                         is the ABSENCE of one, and a truncated listing
#                         manufactures it for a host that is running jobs. See
#                         rule 2b.
#   absent_seconds      : how long this host has read `absent` WITHOUT
#                         INTERRUPTION. Every slot registers for exactly one job
#                         and is re-registered only after its reset, so a healthy
#                         host whose slots all finished together -- or are all
#                         held by a live run's pin -- reads absent for the length
#                         of one reset. That is not death; persistence is. Default
#                         is age_seconds, the same convention as above: a caller
#                         with no clock gets the age-only rule.
#   consolidating       : 1 when the controller has taken this host out of
#                         rotation as surplus (ci-consolidate=1). Default 0.
#
# Echoes "drain:<reason>" or "keep:<reason>". Always exits 0 -- the verdict is
# the output, not the status, so a `set -e` caller cannot be tripped by a keep.
drain_decision() {
  local status="${1:-}"
  local busy="${2:-0}"
  local idle="${3:-0}"
  local grace="${4:-600}"
  local pool="${5:-0}"
  local floor="${6:-0}"
  local reg="${7:-unknown}"
  local age="${8:-0}"
  local reg_grace="${9:-0}"
  local roster="${10:-complete}"
  local absent_for="${11:-$age}"
  local consolidating="${12:-0}"

  # 1. A host in a terminal power state can hold no job. Delete unconditionally.
  #    This is the path that reclaims a host that crashed or was stopped out of
  #    band; it has no compute permission to remove itself from the MIG.
  case "$status" in
    STOPPING | TERMINATED | SUSPENDED | STOPPED)
      echo "drain:terminal-state=$status"
      return 0
      ;;
  esac

  # 2. Indeterminate registration fails SAFE. If GitHub could not be asked we
  #    cannot prove the host is idle, and draining a working host costs K jobs
  #    while sparing an idle one costs one host for one more cycle.
  if [ "$reg" = "unknown" ]; then
    echo "keep:registration-unknown"
    return 0
  fi

  # 2b. A MISSING AGENT IS ONLY EVIDENCE IF THE WHOLE ROSTER WAS READ.
  #
  #    `absent` and `partial` are not readings, they are the failure to find a
  #    reading. Both are computed by counting how many of this host's agents
  #    appear in one GitHub runner listing — so a listing that stopped short
  #    reports them for a host whose agents are up and executing jobs, and it
  #    reports busy=0 for the same reason. Rules 3 and 5 then read a working
  #    host as a dead one.
  #
  #    Worse than a wrong verdict, it is a wrong verdict the caller's mid-job
  #    guard cannot catch: that guard is GitHub REFUSING to deregister a busy
  #    agent, and a host with no visible agent ids has nothing to be refused.
  #    Both halves of the protection fail on the same input, in the same
  #    direction.
  #
  #    And it fails FLEET-WIDE. A truncated listing is not a property of one
  #    host, so every host past the cut answers identically in the same tick.
  #    Observed 2026-09-06: 176 slots read through a single unpaginated
  #    100-record page, four waves in 25 minutes, nine pull requests, and one
  #    wave that killed shard 1 of one PR, shard 5 of another and two unrelated
  #    jobs in the SAME SECOND on different hosts. Simultaneity across
  #    independent hosts is the signature of a fleet-uniform input, and this is
  #    the fleet-uniform input.
  #
  #    `present` is exempt: all K of that host's agents were seen, so its busy
  #    count is whole regardless of who else was cut off.
  if [ "$roster" != "complete" ] && [ "$reg" != "present" ]; then
    echo "keep:roster-incomplete reg=$reg roster=$roster"
    return 0
  fi

  # 3. Any busy slot protects the whole host, without an upper bound. A
  #    genuinely long job is never interrupted, however long it runs.
  #
  #    Unbounded protection is reserved for OBSERVED busy slots precisely
  #    because anything unbounded that a DEAD host can enter recreates the
  #    immortal-VM bug. A host whose agents have vanished from GitHub
  #    (reg=absent) reports busy=0 and is therefore drainable below.
  if [ "$busy" -gt 0 ]; then
    echo "keep:busy-slots=$busy"
    return 0
  fi

  # 4. Never drain below the floor. The autoscaler would immediately recreate
  #    whatever we delete at the floor, so draining there is pure churn -- and
  #    a warm floor exists precisely so the next job finds a hot host.
  if [ "$pool" -le "$floor" ]; then
    echo "keep:at-floor pool=$pool<=min=$floor"
    return 0
  fi

  # 4b. A CONSOLIDATED host is surplus the controller already took out of
  #     rotation (consolidate_decision below): ci-cordon stops its slots
  #     re-registering, so once its last job ends it can never take another one.
  #     Waiting the warm grace keeps nothing warm -- it only bills. Below rules
  #     2, 2b, 3 and 4 on purpose: an unreadable roster, a busy slot or the
  #     floor still keep it.
  if [ "$consolidating" = "1" ]; then
    echo "drain:consolidated reg=$reg pool=$pool>min=$floor"
    return 0
  fi

  # 5. A host with NO agents registered never joined the pool (failed boot,
  #    bad token, image regression). It cannot receive work and it cannot
  #    self-heal, so it is drained rather than kept for the idle grace window --
  #    waiting only bills for a host that will never be useful.
  #
  #    But "absent" is ALSO what a perfectly healthy host reads while it is
  #    still booting: it fetches a registration token and runs config.sh K
  #    times before the first agent appears. Draining on that read is not a
  #    slow scale-in, it is a churn loop that never lets the pool reach usable
  #    capacity -- and it is fatal, not merely wasteful, at the moment the
  #    agents come up between the verdict and the delete: the host takes jobs
  #    and is then deleted under them. Observed on the DataRetrival pool
  #    2026-08-13T19:00-19:06Z: six hosts created and shot as never-registered
  #    in six minutes, one of them (wz1f) one second after it picked up a job,
  #    which died with "The runner has received a shutdown signal".
  #
  #    So absent only means dead once the host has had time to register.
  #
  #    And once it has STAYED absent that long. A slot registers for ONE job and
  #    is re-registered by its loop only after the next reset, so a working host
  #    whose slots all finished in the same minute reads absent for one reset --
  #    and draining it then shoots a host that is about to take the next job.
  #    The absence has to outlast the same grace a boot is given.
  if [ "$reg" = "absent" ]; then
    if [ "$age" -lt "$reg_grace" ]; then
      echo "keep:booting age=${age}s<${reg_grace}s reg=absent"
      return 0
    fi
    if [ "$absent_for" -lt "$reg_grace" ]; then
      echo "keep:between-jobs absent=${absent_for}s<${reg_grace}s"
      return 0
    fi
    echo "drain:never-registered age=${age}s>=${reg_grace}s absent=${absent_for}s"
    return 0
  fi

  # 6. Idle, but not yet past the grace window: keep it WARM. This is the
  #    branch that delivers "no boot time between CI runs" -- the host stays up
  #    across a push, its review round, and a merge-queue retry.
  if [ "$idle" -lt "$grace" ]; then
    echo "keep:warm idle=${idle}s<${grace}s"
    return 0
  fi

  # 7. Idle past the grace window and above the floor. Drain it.
  #    `partial` registration lands here too: some agents are missing, the rest
  #    hold no job, so the host is degraded capacity we are paying for.
  #
  #    The CALLER must now make the host ineligible before deleting it:
  #    deregister each agent via the GitHub API (which REFUSES to remove an
  #    agent that is executing a job -- the mid-job guard), verify no
  #    Runner.Worker remains, and only then delete the instance. This verdict
  #    authorises that sequence; it does not authorise a bare delete.
  echo "drain:idle-past-grace idle=${idle}s>=${grace}s reg=$reg pool=$pool>min=$floor"
  return 0
}

# consolidate_decision <demand> <jobs_per_host> <min_hosts> <headroom_hosts> \
#                      <active_hosts> <consolidating_hosts> <may_cordon>
#
# WHY. GitHub hands a job to ANY idle registered runner, so work spreads over
# every host in a pool, and a host that takes one job every few minutes never
# reaches the idle grace that drain_decision rule 6 waits for. An ONLY_UP pool
# therefore settles at its PEAK size, not at its demand. Measured on the
# busiest pool, 2026-11-24..12-01: 15.6 hosts paid for against 5.7 hosts of
# jobs. The drain rule is right about each host on its own. The waste comes
# from the spreading, so the fix packs the work onto fewer hosts: take whole
# hosts out of rotation (ci-cordon) until the rest can carry the demand, and
# drain each one as soon as its own jobs end (drain_decision rule 4b).
#
#   demand              : the pool's jobs, queued plus running (D_TOTAL).
#   jobs_per_host       : slots per host; the autoscaler's
#                         single_instance_assignment.
#   min_hosts           : the configured floor.
#   headroom_hosts      : spare hosts kept above demand, so a new run starts
#                         on a warm host instead of waiting for a boot.
#   active_hosts        : RUNNING hosts that take work: not consolidating, not
#                         in the recycle set. Booting hosts count, because they
#                         are capacity already paid for.
#   consolidating_hosts : RUNNING hosts already out of rotation.
#   may_cordon          : 1 when this tick's facts are good enough to remove
#                         capacity (whole roster read, demand not truncated, no
#                         recycle in flight). 0 still allows a release, which
#                         ADDS capacity, so it may follow a weaker reading.
#
# Target = max(min_hosts, ceil(demand / jobs_per_host) + headroom_hosts). That
# is never below the autoscaler's own size, ceil(demand / jobs_per_host), so a
# drain this asks for is never bought back on the next tick.
#
# Echoes one of:
#   cordon 1  - one active host above target; take ONE out this tick. One per
#               tick, so a demand reading that is briefly low costs one host's
#               jobs moving, not the pool.
#   release N - demand grew past the active hosts; put N consolidating hosts
#               back into rotation (they still have warm caches).
#   hold      - nothing to do.
# Always exits 0.
consolidate_decision() {
  local demand="${1:-0}" per="${2:-1}" minh="${3:-0}" head="${4:-1}"
  local active="${5:-0}" cons="${6:-0}" may="${7:-0}"
  local v
  for v in demand minh head active cons; do
    case "${!v}" in '' | *[!0-9]*) printf -v "$v" 0 ;; esac
  done
  case "$per" in '' | *[!0-9]*) per=1 ;; esac
  [ "$per" -ge 1 ] || per=1

  local target=$(((demand + per - 1) / per + head))
  [ "$target" -lt "$minh" ] && target=$minh

  if [ "$active" -lt "$target" ] && [ "$cons" -gt 0 ]; then
    local n=$((target - active))
    [ "$n" -gt "$cons" ] && n=$cons
    echo "release $n target=$target active=$active"
    return 0
  fi
  if [ "$may" = "1" ] && [ "$active" -gt "$target" ]; then
    echo "cordon 1 target=$target active=$active"
    return 0
  fi
  echo "hold target=$target active=$active"
  return 0
}
