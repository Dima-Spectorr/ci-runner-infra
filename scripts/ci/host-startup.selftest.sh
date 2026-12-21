#!/usr/bin/env bash
# Self-test for the two host-boot invariants whose breakage is SILENT.
#
# Both were paid for once already on the pool this module replaces:
#
#   --disableupdate  GitHub forced an actions/runner self-update, leaving run.sh
#                    alive while the agent was OFFLINE and undispatchable. CI
#                    stalled 90 minutes with VMs RUNNING and zero usable runners
#                    (DataRetrival #2281). A warm host makes it worse: the
#                    self-update takes K slots down at once.
#
#   metadata fence   Job code could reach 169.254.169.254 and mint a token for
#                    the host service account — which reads the GitHub App
#                    private key from Secret Manager and can delete instances
#                    (#1958). Any workflow would own the fleet.
#
# Neither failure raises an error at boot: the host registers, serves jobs, and
# looks healthy. So they are pinned here instead.
#
# The checks are STRUCTURAL — the flag must be an argument to config.sh, not a
# word in a comment or a log line. Each mutation below breaks the script the way
# a later edit plausibly would and asserts this test notices; a gate that only
# passes on correct input is not evidence.

# Every predicate and mutation below matches the TEXT of host-startup.sh, in
# which `$u`, `$idx` and `$(slot_user …)` are the literal characters that must be
# there. Expanding them here would compare against this test's own environment
# and pass on any script at all — so the single quotes are the point.
# shellcheck disable=SC2016

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../modules/ci-runner-host-pool/scripts/host-startup.sh"

PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; }

[ -f "$SCRIPT" ] || { echo "FAIL: missing $SCRIPT"; exit 1; }

# Code only: full-line comments stripped, so prose about an invariant can never
# satisfy the check for the invariant.
code_of() { grep -vE '^[[:space:]]*#' "$1"; }

# Never `... | grep -q` under `set -o pipefail`. `grep -q` exits the moment it
# matches, the writer upstream takes SIGPIPE and exits 141, and pipefail then
# makes the PIPELINE fail — so a successful match is reported as a failure. It
# is a race with how much the writer had already buffered, which is why this
# passed on a laptop and failed on a runner against a byte-identical script.
# Every predicate below therefore matches against a string, not through a pipe.
# `grep -c` reads its input to the end, so nothing upstream is ever signalled.
matches() { # <text> <ere>
  local n
  n=$(printf '%s\n' "$1" | grep -cE -- "$2")
  [ "${n:-0}" -gt 0 ]
}

counts() { # <text> <ere> <n>
  local n
  n=$(printf '%s' "$1" | grep -cE -- "$2")
  [ "${n:-0}" -eq "$3" ]
}

# --- the invariants, as pure predicates over a script's text -----------------

# --disableupdate must sit in config.sh's own argument list. The list is
# continued across lines with backslashes, so the run is joined first.
joined_code_of() { # <file> — continuation lines folded into one line each
  code_of "$1" | sed ':a;/\\$/{N;s/\\\n//;ba}'
}

has_disableupdate() { # <file>
  local code
  code=$(code_of "$1")
  # generate-jitconfig takes no such parameter, so the .runner entry inside the
  # config is rewritten with disableUpdate (and ephemeral) set to true...
  matches "$code" '^for want in \("disableUpdate", "ephemeral"\):$' || return 1
  matches "$code" '^    s\[next\(\(k for k in s if k\.lower\(\) == want\.lower\(\)\), want\)\] = True$' || return 1
  matches "$code" '^cfg\[key\] = base64\.b64encode\(json\.dumps\(s\)\.encode\(\)\)\.decode\(\)$' || return 1
  # ...and what reaches the agent is the REWRITTEN config, not the API's own.
  matches "$code" 'base64\.b64encode\(json\.dumps\(cfg\)\.encode\(\)\)\.decode\(\)'
}

has_metadata_fence() { # <file>
  local code
  code=$(code_of "$1")
  matches "$code" '169\.254\.169\.254' || return 1
  matches "$code" '--uid-owner "\$u"' || return 1                     # fenced per uid
  matches "$code" '^[[:space:]]*fence_uid runner' || return 1         # the legacy job user
  matches "$code" 'DOCKER-USER' || return 1                           # and its containers
  # Every SLOT user too — a job now runs as ci-s<idx>, not as `runner`, so a
  # fence that only names `runner` fences nobody who executes build code.
  matches "$code" 'fence_uid "\$\(slot_user' || return 1
  # Fails closed: a host that cannot install the fence must not register agents.
  matches "$code" 'fence_metadata[[:space:]]*\|\|[[:space:]]*die'
}

# Per-slot container isolation (#10). Before this, every slot talked to the one
# rootful daemon, so a job could enumerate the sibling slots' containers, exec
# into them and read their GITHUB_TOKEN and workspace — and, the host being
# warm, later jobs' too. Three parts, all silent when broken: the agent must be
# pointed at ITS OWN socket, the shared daemon must be gone, and the slot must
# not run as an account another slot also runs as.
has_slot_isolation() { # <file>
  local code
  code=$(code_of "$1")
  # the agent's DOCKER_HOST is the slot's own socket, not the system one
  matches "$code" 'Environment=DOCKER_HOST=unix:///run/\$u/docker\.sock' || return 1
  # a daemon per slot, started before the agent that will use it
  matches "$code" 'ci-dockerd@' || return 1
  matches "$code" 'start_slot_dockerd "\$idx"[[:space:]]*\|\|[[:space:]]*return 1' || return 1
  # the shared rootful daemon is masked, not merely stopped — and the mask must
  # be fatal. Ignoring its failure leaves /var/run/docker.sock reachable on a
  # host that goes on to register agents, which is the #10 exposure intact.
  matches "$code" 'systemctl mask .*docker\.socket' || return 1
  matches "$code" 'systemctl mask[^|]*(\\\n)?[^|]*\|\|[^|]*die|die "could not mask the rootful Docker daemon' || return 1
  # the agent goes down with its daemon even when the daemon CRASHES (BindsTo);
  # Requires alone only propagates an explicit stop, so a dead daemon would
  # leave the agent taking jobs that fail at their first container step
  matches "$code" '^BindsTo=ci-dockerd@' || return 1
  # slot homes are 0750 and owned by the slot user, whatever login.defs says
  matches "$code" 'chmod 0750 "/home/\$u"' || return 1
  # and the agent runs as the slot's own user
  matches "$code" '^User=\$u$' || return 1
  matches "$code" '^ExecStart=\$dir/run\.sh$'
}

# A slot whose daemon is up but cannot START a container is the failure this
# repository shipped for a day: `docker info` answered, the boot probe passed,
# and every job that touched a container died at its first build step. Both
# halves are asserted, because each one alone reproduces it.
has_container_runtime() { # <file>
  local code
  code=$(code_of "$1")
  # 1. DNS. The metadata address is ALSO the VPC resolver, and a container is
  #    handed it as its only nameserver, so a blanket per-uid REJECT takes name
  #    resolution away from every container a job starts. Port 53 must be let
  #    through; port 80, the token path, must not.
  matches "$code" 'dport 53 -m owner --uid-owner "\$u" -j ACCEPT' || return 1
  # 2. The user manager. runc asks systemd for a cgroup scope in user.slice; a
  #    slot that never logs in has no user manager to ask unless it lingers, and
  #    the daemon has to be pointed at that manager's bus.
  matches "$code" 'loginctl enable-linger "\$u"' || return 1
  matches "$code" 'DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/\$uid/bus' || return 1
  # 3. And the boot probe has to assert the capability rather than the daemon,
  #    or the next regression of either half ships exactly as this one did.
  matches "$code" 'slot_runtime_usable "\$idx" "\$u"[[:space:]]*\|\|[[:space:]]*return 1' || return 1
  matches "$code" '/run/user/\$uid/bus' || return 1
  # Resolution is proved from INSIDE the slot's network namespace, which is
  # where a job runs: the host's systemd-resolved stub does not exist there, so
  # a probe run in the host namespace answers a question nobody asked.
  matches "$code" 'ip netns exec "\$ns" getent ahostsv4' || return 1
  # 4. The manager can STOP after boot, and linger never starts it again (#1622):
  #    the reset brings it back for a slot provisioning marked as lingering, and
  #    fails closed when it cannot; the boot probe asserts its cgroup, not only
  #    its bus socket.
  matches "$code" ': >"\$SLOT_STATE/\$idx/lingers"' || return 1
  matches "$code" '^  ensure_user_manager \|\| rc=1$' || return 1
  matches "$code" 'systemctl start "user@\\\$uid\.service"' || return 1
  matches "$code" 'did not come back' || return 1
  #    Not into the runtime dir the last job could write -- it is on the user
  #    unit path -- and whatever starts with the manager is stopped again.
  matches "$code" 'systemctl stop "user-runtime-dir@\\\$uid\.service"' || return 1
  matches "$code" '^  stop_user_units "\\\$uid" \|\| return 1$' || return 1
  matches "$code" '! -d "/sys/fs/cgroup/user\.slice/user-\$uid\.slice/user@\$uid\.service"'
}

# A slot whose DAEMON cannot resolve, on a host where every other probe passes.
#
# The units bind /etc/netns/<ns>/resolv.conf over /etc/resolv.conf, but
# dockerd-rootless.sh runs under `rootlesskit --copy-up=/etc`, which hands the
# daemon a private /etc that the bind never reaches. On Ubuntu the file it
# copies is a SYMLINK to systemd-resolved's stub, so the daemon ends up on
# 127.0.0.53 — where nothing listens inside a slot namespace. Every image pull
# the daemon has to make fails; anything already in its local cache does not,
# which is why it presents as one job of a matrix failing at a time (#497).
has_host_resolver() { # <file>
  local code
  code=$(code_of "$1")
  # 1. The symlink is replaced by a REAL file before any daemon starts. A
  #    daemon copies /etc once, at start, so doing this later fixes nothing.
  matches "$code" '^normalize_host_resolver\(\) \{' || return 1
  matches "$code" 'mv -f /etc/resolv\.conf\.ci-new /etc/resolv\.conf' || return 1
  matches "$code" "printf 'nameserver 169\\.254\\.169\\.254" || return 1
  # 2. …and fatally. A host that keeps the stub takes jobs and fails the ones
  #    that pull, which reads as a flaky registry rather than a broken host.
  matches "$code" 'normalize_host_resolver[[:space:]]*\\?[[:space:]]*$' || return 1
  matches "$code" 'refusing to register agents' || return 1
  # 3. No probe may ask for a name /etc/hosts already answers. The GCE image
  #    ships metadata.google.internal in there, so a getent for it never sends
  #    a packet — which is how both existing probes passed on a host whose DNS
  #    was entirely broken.
  ! matches "$code" 'getent ahostsv4 metadata\.google\.internal' || return 1
  matches "$code" '^DNS_PROBE_NAME=' || return 1
  ! matches "$code" '^DNS_PROBE_NAME="?metadata\.google\.internal' || return 1
  # 4. And one probe must ask from inside the daemon's own MOUNT namespace,
  #    which is the only place this fault is visible. -m and -n both: the
  #    network namespace alone reaches the resolver, the mount namespace alone
  #    reads the right file, and it takes the pair to prove a lookup.
  matches "$code" 'nsenter -t "\$dpid" -m -n -- getent ahostsv4'
}

# Slots share a host, so they share /tmp unless something separates them. A CI
# step that names a fixed path there — `/tmp/lockfile-fresh.json`, and there are
# many — creates it under whichever slot ran first, and every later slot gets
# EACCES on a file it believes is its own (SOAP-To-REST #2017). The daemon and
# its agent must land in the SAME private /tmp, or a bind mount of a path under
# it silently mounts an empty directory instead of the file the step wrote.
has_slot_tmp_isolation() { # <file>
  local code
  code=$(code_of "$1")
  matches "$code" '^PrivateTmp=yes$' || return 1
  # Two of them: the daemon's and the agent's. One alone is the broken half.
  [ "$(printf '%s\n' "$code" | grep -cE '^PrivateTmp=yes$')" -ge 2 ] || return 1
  matches "$code" '^JoinsNamespaceOf=ci-dockerd@\$idx\.service$'
}

# ...and the private /tmp outlives the job, because it lives as long as the
# daemon (#1383): a download to a fixed path there (gitleaks-action's
# /tmp/gitleaks.tmp) failed the NEXT job on the same slot. The reset empties it,
# and three callers run the reset in the HOST mount namespace, so the directory
# must be reached through the daemon's pid and checked against the host's before
# anything is removed -- the literal /tmp there is every slot's and root's.
has_slot_tmp_reset() { # <file>
  local code
  code=$(code_of "$1")
  matches "$code" 'systemctl show -p MainPID --value "ci-dockerd@\\\$idx\.service"' || return 1
  # entered ONCE and emptied relative to that handle (a reused pid mid-wipe
  # cannot redirect a later rm), and '.' is what the checks are made on
  matches "$code" 'cd "/proc/\\\$dpid/root/\\\$d"' || return 1
  matches "$code" '\[ "\\\$mine" = "\\\$host" \]' || return 1
  matches "$code" '\[ "\\\$owner" != "\\\$uid" \]' || return 1
  # rootlesskit's copy-up directory is spared only while the copy-up can still
  # be running (no daemon socket yet), and only empty and the slot's own (#1387),
  # and boot must not wipe while the copy-up is still running
  matches "$code" 'rootlesskit-\*\) \[ ! -S "\\\$sock" \] && tmp_copyup_dir "\\\$1" ;;' || return 1
  matches "$code" 'stat -c .%u. -- "\\\$1" 2>/dev/null\)" = "\\\$uid" \] &&$' || return 1
  matches "$code" 'find "\./\\\$1" -maxdepth 0 -type d -empty -print' || return 1
  matches "$code" 'while \[ ! -S "\\\$sock" \]' || return 1
  # the .NET names are spared only while their pid is a live slot process
  [ "$(printf '%s\n' "$code" | grep -cE 'tmp_pid_alive "\\\$\{p%%-\*\}"')" -ge 2 ] || return 1
  # one filesystem, for /tmp and for the home alike
  matches "$code" 'rm -rf --one-file-system -- "\./\\\$e"' || return 1
  matches "$code" '^\( cd -- "\\\$home" && empty_here' || return 1
  matches "$code" '^  reset_slot_tmp all \|\| rc=1$' || return 1
  matches "$code" '^  reset_slot_tmp fixed \|\| rc=1$' || return 1
  matches "$code" '^tmp_fixed=".*gitleaks\.tmp.*"$'
}

# Each slot's daemon picks a host port for a service container out of
# /proc/sys/net/ipv4/ip_local_port_range, and RootlessKit binds that number in
# the ONE shared host netns. Every slot reading the same default range picks the
# same first free port, so two slots starting a service container together fail
# with "PortManager.AddPort(): listen tcp4 0.0.0.0:32768: bind: address already
# in use" (IntegrateIT #7749) — not a rare race, a near-certainty. The partition
# is silent when broken: the daemon starts fine and only jobs fail, later.
# Two attempts at slicing the ephemeral range per slot (v4.5.0, v4.5.1) both
# failed on a live host, for a reason no static check could have caught: docker's
# rootlesskit runs with --detach-netns, so the daemon stays in the HOST namespace
# and there is no per-slot ip_local_port_range to write. What is checked here is
# the replacement — a real namespace per slot — and the three ways it silently
# reverts to the shared-netns behaviour it exists to remove.
has_port_isolation() { # <file>
  local code
  code=$(code_of "$1")
  # a namespace per SLOT: an index-free name gives every slot the same one
  matches "$code" "slot_netns\(\) *{ *printf 'ci-s%s'" || return 1
  # the daemon joins it…
  matches "$code" '^NetworkNamespacePath=/run/netns/\$\(slot_netns "\$idx"\)$' || return 1
  # …and so does the agent, or "localhost:PORT" stops reaching its own services
  matches "$code" 'NetworkNamespacePath=/run/netns/\$\(slot_netns "\$idx"\)[[:space:]]*$' || return 1
  # egress for the namespace, or the slot has no network at all
  matches "$code" 'POSTROUTING -s 10\.99\.0\.0/16 -o "\$ifc" -j MASQUERADE' || return 1
  # the metadata fence restated for FORWARDed traffic — the per-uid OUTPUT rules
  # never see a namespaced packet — and the DNS exceptions must be INSERTED
  # ABOVE the blanket reject, i.e. appear AFTER it in the script
  matches "$code" 'FORWARD 1 -s 10\.99\.0\.0/16 -d "\$md_ip" -j REJECT' || return 1
  matches "$code" 'FORWARD 1 -s 10\.99\.0\.0/16 -d "\$md_ip" -p "\$proto" --dport 53 -j ACCEPT' || return 1
  local reject_ln accept_ln
  reject_ln=$(printf '%s\n' "$code" | grep -n 'FORWARD 1 -s 10\.99\.0\.0/16 -d "\$md_ip" -j REJECT' | head -1 | cut -d: -f1)
  accept_ln=$(printf '%s\n' "$code" | grep -n 'FORWARD 1 -s 10\.99\.0\.0/16 -d "\$md_ip" -p "\$proto" --dport 53 -j ACCEPT' | head -1 | cut -d: -f1)
  [ -n "$reject_ln" ] && [ -n "$accept_ln" ] && [ "$accept_ln" -gt "$reject_ln" ] || return 1
  # the per-slot veth rules must be APPENDED, never inserted: an insert lands
  # above that reject and hands job code the host's identity back
  matches "$code" '\-A FORWARD -i "\$veth" -j ACCEPT' || return 1
  ! matches "$code" '\-I FORWARD 1 -i "\$veth"' || return 1
  # the broker follows the slots out of loopback, and is closed on the VM's NIC
  matches "$code" '^Environment=CI_BROKER_HOST=0\.0\.0\.0$' || return 1
  matches "$code" 'INPUT 1 -i "\$ifc" -p tcp --dport "\$BROKER_PORT" -j REJECT' || return 1
  matches "$code" 'GCE_METADATA_HOST=%s:%s' || return 1
  # BOTH units must carry the resolver bind: joining a namespace does not bring
  # /etc/netns/<ns>/resolv.conf with it — that is `ip netns exec`'s doing, not
  # systemd's — and without it every service resolves against a 127.0.0.53 stub
  # that does not exist in the namespace (the v5.0.0 fault: registered agents
  # that never connected). Two occurrences: the daemon drop-in and the agent unit.
  [ "$(printf '%s\n' "$code" | grep -c '^BindReadOnlyPaths=/etc/netns/\$(slot_netns "\$idx")/resolv\.conf:/etc/resolv\.conf$')" -ge 2 ] || return 1
  # and the boot probe must check DNS the way a UNIT sees it, not the way
  # `ip netns exec` does — the latter passes on exactly the broken host
  matches "$code" 'nsenter --net="/run/netns/\$ns" getent ahostsv4' || return 1
  # and the boot probe reads back where the daemon actually landed
  matches "$code" 'readlink "/proc/\$dpid/ns/net"'
}

# Job containers are pulled by the SLOT's own rootless daemon, which has no
# credentials of its own. Without a credential helper every job declaring a
# container image from a private Artifact Registry dies at "Initialize
# containers" with "Unauthenticated request ... downloadArtifacts"
# (Borsh-Tablet-App, first pool run) — before a single step of the job runs.
has_registry_credentials() { # <file>
  local code
  code=$(code_of "$1")
  # a helper binary on PATH…
  matches "$code" '/usr/local/bin/docker-credential-cijob' || return 1
  # …that vends a BEARER token, i.e. asks the broker each time rather than
  # baking in one that expires an hour into a host's multi-day life
  matches "$code" 'oauth2accesstoken' || return 1
  matches "$code" 'service-accounts/default/token' || return 1
  # …mapped at Google registries only. credsStore would apply it to EVERY
  # registry, sending a Google access token to docker.io on the next public pull.
  matches "$code" 'credHelpers' || return 1
  matches "$code" '\$\{HOST_REGION\}-docker\.pkg\.dev' || return 1
  # …by EXACT hostname. docker resolves credHelpers as a map lookup on the
  # registry host, so a `*.pkg.dev` key is not an error — it is simply never
  # consulted, and the pull goes out anonymous exactly as with no config at all.
  ! matches "$code" '"\*\.pkg\.dev"|"\*\.gcr\.io"' || return 1
  ! matches "$code" '"credsStore"' || return 1
  # …and degrading to an ANONYMOUS pull when there is no token, in docker's own
  # vocabulary. A pool with no job service account starts no broker at all, and
  # a hard failure here would stop it pulling even a public image.
  matches "$code" 'credentials not found in native keychain' || return 1
  # installed before the slot users that reference it, and fatal — a host that
  # registers without it takes jobs it cannot start
  matches "$code" 'install_registry_credential_helper[[:space:]]*\\?$|install_registry_credential_helper[^|]*\|\|' || return 1
  matches "$code" 'die .could not install the registry credential helper' || return 1
  # and every slot actually gets the config naming it. It is written ONCE, into
  # the template every slot's home is built and rebuilt from (#110), rather than
  # into each home directly — a home written a second way is a home that drifts
  # from what a reset restores.
  matches "$code" 'write_docker_cred_helpers >"\$SLOT_TEMPLATE/\.docker/config\.json"'
}

# A slot user's $HOME outlives every job the slot serves, so anything a job
# leaves there is inherited by the next, unrelated job — a credential to reuse,
# or a hook, a dotfile or a shadowing binary to EXECUTE.
#
# It started as a credential story: a deploy workflow left ~/.config/gcloud
# behind and later jobs failed with "Unable to retrieve Identity Pool subject
# token ... token is expired", because the OIDC subject token had died hours
# earlier. The visible cost was a permanently cold Turbo cache (229 misses, 0
# hits, ~11 minutes per shard). The real cost was that a deploy identity was
# reachable by whatever pull request landed on that slot next, and only expiry
# stopped it being usable.
#
# Removing those two credential stores fixed one path and left the class (#110).
# What this pins now is the shape that closes the class: the home is REPLACED
# from a root-owned template rather than cleaned of known-bad paths, so
# `.gitconfig` core.hooksPath, `.bashrc`, `.local/bin` and a leftover
# workspace's `.git/hooks` all go without anyone having had to name them.
has_slot_reset() { # <file>
  local code
  code=$(code_of "$1")

  # the job-started check, on the AGENT unit
  matches "$code" '^Environment=ACTIONS_RUNNER_HOOK_JOB_STARTED=/opt/ci/job-hooks/job-started\.sh$' || return 1
  # …and unconditionally, not folded into the JOB_SA branch that gates BROKER_ENV:
  # a pool with no job identity is where an inherited credential is worst.
  ! matches "$code" 'if \[ -n "\$JOB_SA" \].*ACTIONS_RUNNER_HOOK' || return 1
  # The end-of-job reset is the slot loop's (root): it starts with a reset and
  # resets again after every agent exit, before it mints the next runner (#1481).
  # That covers an agent killed mid-job and a warm host rebooting over the
  # previous boot's leftovers.
  matches "$code" '^need_reset=1$' || return 1
  matches "$code" '^    if ! timeout 900 /opt/ci/job-hooks/slot-reset\.sh completed "\$idx" >/dev/null 2>&1; then$' || return 1
  # ONE RESET PER JOB (#1570). Every agent is run-once, so a job-completed hook
  # resetting inside the agent ran the same full reset the loop runs a few
  # seconds later: two per job, measured 381 resets for 181 registrations
  # fleet-wide in one hour on 2026-10-13. No completed hook, and the only reset
  # a slot itself can request is the job-started one.
  ! matches "$code" 'ACTIONS_RUNNER_HOOK_JOB_COMPLETED' || return 1
  ! matches "$code" 'cat >"?/opt/ci/job-hooks/job-(completed|\$stage)' || return 1
  counts "$code" 'sudo -n /opt/ci/job-hooks/slot-reset\.sh' 1 || return 1
  matches "$code" '^exec sudo -n /opt/ci/job-hooks/slot-reset\.sh started$' || return 1
  # …and slot-reset.sh itself refuses a slot asking for anything else, so a
  # widened sudoers rule still cannot bring the second reset back
  matches "$code" 'may ask only for the job-started reset' || return 1
  matches "$code" '^  \[ "\\\$stage" = started \] \|\|$' || return 1

  # the files exist, root-owned and not writable by the slots that execute them —
  # one set shared by every uid on the host, and one of them runs as root
  matches "$code" 'chown root:root /opt/ci/job-hooks/job-started\.sh' || return 1
  matches "$code" 'chmod 0755 /opt/ci/job-hooks/job-started\.sh' || return 1
  matches "$code" 'chown root:root /opt/ci/job-hooks/slot-reset\.sh' || return 1
  matches "$code" 'chmod 0755 /opt/ci/job-hooks/slot-reset\.sh' || return 1
  # installed before any agent registers, and fatal: an agent whose JOB_STARTED
  # hook points at a missing file takes work and fails all of it
  matches "$code" 'install_job_hooks \|\| die' || return 1
  # and the template it restores from is built before the slot users that need it
  matches "$code" 'seed_slot_template \|\| die' || return 1

  # REPLACEMENT, not cleaning. The home is emptied and the template copied back;
  # a predicate that only looked for an `rm` would have passed on the denylist
  # this replaces, so both halves are pinned.
  matches "$code" '^\( cd -- "\\\$home" && empty_here "\\\$home" spare_nothing \)' || return 1
  matches "$code" 'cp -a "\\\$SLOT_TEMPLATE/\." "\\\$home/"' || return 1
  # …and the previous job's workspace and tool cache go with it
  matches "$code" 'work="\\\$SLOT_ROOT/\\\$idx/_work"' || return 1
  # …while _temp and _actions stay at job start ONLY: the runner fills both
  # BEFORE the started hook runs, so wiping them there breaks the starting job.
  # At completed and boot they go with the rest, because _temp is where
  # RUNNER_TEMP lands and a credential written there must not outlive its job.
  matches "$code" '_temp\) \[ "\\\$keep_temp" = 1 \] && continue ;;' || return 1
  matches "$code" '\[ "\\\$stage" = started \] && keep_actions=1' || return 1
  matches "$code" '\[ "\\\$stage" = started \] && keep_temp=1' || return 1
  # a dangling symlink is invisible to -e, so -L is asked too, and the glob set
  # reaches ..name as well as .name — either one left behind is an entry that
  # survives every reset while the slot is still recorded clean
  matches "$code" '\[ -e "\\\$e" \] \|\| \[ -L "\\\$e" \] \|\| continue' || return 1
  matches "$code" '"\\\$held"/\.\[!\.\]\* "\\\$held"/\.\.\?\*' || return 1
  # root never walks a name the slot can swap. _work is renamed into a root-owned
  # 0700 holding directory for the duration and renamed back at the end, and a
  # _work that is already a symlink is refused rather than followed.
  matches "$code" 'held="\\\$SLOT_ROOT/\.reset/\\\$idx/_work"' || return 1
  matches "$code" 'if \[ -L "\\\$work" \]' || return 1
  matches "$code" 'mv -T -- "\\\$work" "\\\$held"' || return 1
  matches "$code" 'mv -T -- "\\\$held" "\\\$work"' || return 1
  matches "$code" 'install -d -o root -g root -m 0700 "\$SLOT_ROOT/\.reset/\$idx"' || return 1
  # and the slot loop never resets under an agent a previous loop left running
  matches "$code" '^while agent_up; do sleep 5; done$' || return 1
  # and the workspace the runner already prepared for the STARTING job is
  # emptied, not unlinked — a plain `run:` step chdirs into it
  matches "$code" 'install -d -o "\\\$u" -g "\\\$u" -m 0755 "\\\$e"' || return 1

  # WHO gets reset is never the caller's choice when the caller is a slot: sudo
  # sets SUDO_UID from the real invoking user, so slot 2 cannot name slot 3.
  matches "$code" 'if \[ -n "\\\$\{SUDO_UID:-\}" \]' || return 1
  # …and the job-started reset is all a slot may ask root for (#1570)
  matches "$code" "NOPASSWD: /opt/ci/job-hooks/slot-reset\\.sh started\\\\n'" || return 1
  ! matches "$code" 'NOPASSWD: /opt/ci/job-hooks/slot-reset\.sh started,' || return 1
  # sudoers is validated before it is installed — a file there that does not
  # parse does not fail open on one rule, it stops every sudo on the host
  matches "$code" 'visudo -cqf "\$tmp"' || return 1

  # the tree being deleted as root comes from the account database, not from a
  # $HOME a job could have rewritten, and still has to look like a slot home
  matches "$code" 'home=\\\$\(getent passwd "\\\$u"' || return 1
  matches "$code" 'not a slot home' || return 1

  # a slot cannot forge its own clean bill of health: the marker lives in a
  # root-owned directory, and only the daemon's data root below it is slot-owned
  matches "$code" 'marker="\\\$SLOT_STATE/\\\$idx/clean"' || return 1
  matches "$code" 'install -d -o root -g root -m 0755 "\$SLOT_STATE/\$idx"' || return 1
  matches "$code" 'install -d -o "\$u" -g "\$u" -m 0700 "\$SLOT_STATE/\$idx/docker"' || return 1
  # …and a slot whose previous job never completed does not get to run the next
  # one: that is the single state in which _actions cannot be trusted either
  matches "$code" 'fail_after=1' || return 1
  # ...but an end-of-job reset never turns a finished job red (#1544, #1484):
  # it runs only in the slot loop, after the agent has exited (#1570), the
  # started shim stays an exec, and a failed reset is counted as a burn and
  # keeps the slot unregistered (#1481)
  matches "$code" '^exec sudo -n /opt/ci/job-hooks/slot-reset\.sh started$' || return 1
  matches "$code" '^    rm -f -- "\\\$burns"$' || return 1

  # ONE RESET AT A TIME PER SLOT. The hooks alone were serial — the runner does
  # not start a job's hook while another job's is running on the same slot — so
  # this was implicit until the idle sweep gave root a second, independent
  # caller. Two resets interleaved on one slot is the marker written by the one
  # that finished first over the tree the other is still emptying.
  matches "$code" 'exec 9>>"\\\$SLOT_STATE/\\\$idx/\.reset\.lock"' || return 1
  # WAIT, do not skip: a started hook that skipped its reset is the one outcome
  # this script must never produce. And fail CLOSED when the wait expires.
  matches "$code" 'flock -w 300 9 \|\|' || return 1
  matches "$code" 'refusing to start a second one' || return 1

  # the daemon's data root is OUT of the home, which is what makes the home
  # disposable at all — leave it in and a reset deletes the store of a daemon
  # that is still holding it open
  matches "$code" 'ExecStart=/usr/bin/dockerd-rootless\.sh --data-root=/var/lib/ci-slot/%i/docker' || return 1

  # and the denylist this replaces is gone, not merely lengthened
  ! matches "$code" 'for d in "\\\$home/\.config/gcloud"' || return 1
}

# The container bridge must be born on the host's MTU.
#
# The veth pair is already matched to it; the bridge dockerd creates inside the
# namespace is not, and defaults to 1500 against a 1460 path. What that produces
# is not a size error but a truncated TLS stream — "socket disconnected before
# secure TLS connection was established", or a dependency that "was not found" —
# on large responses only, so the same build fails somewhere new each run.
has_container_mtu() { # <file>
  local code
  code=$(code_of "$1")
  # set on the DAEMON, so it becomes the default for the per-job
  # `github_network_*` bridge the runner creates and this script never sees
  matches "$code" 'daemon\.json' || return 1
  matches "$code" '"mtu"' || return 1
  # …and the per-driver default, which is the one the per-job network reads.
  # `mtu` alone leaves a `docker network create` bridge at 1500 — measured, on a
  # host, with docker 29.7.2 — and that is precisely the network the runner makes
  # for a `container:` job, so the obvious key alone fixes nothing observable.
  matches "$code" 'default-network-opts' || return 1
  matches "$code" 'com\.docker\.network\.driver\.mtu' || return 1
  # from the primary interface, not a literal: a literal is wrong on any estate
  # with jumbo frames or a tunnel, and wrong here is invisible
  matches "$code" 'mtu=\$\(primary_mtu\)' || return 1
  ! matches "$code" '"mtu": *1460' || return 1
  # written before the daemon starts — `mtu` is read at start, so a later write
  # leaves the running daemon and its existing networks on the old value — and
  # into the template, because the home it lands in is replaced between jobs
  matches "$code" '>"\$SLOT_TEMPLATE/\.config/docker/daemon\.json"'
}

# A baked container image is the one cached thing that is EXECUTED rather than
# read: every archive is `docker load`ed into every slot's daemon at boot, so
# whoever can write one runs their image in every slot on the host, for the rest
# of its life, with no further access needed.
#
# Two properties keep that shut, and neither is visible in a passing build —
# an image whose archives are writable builds exactly like one whose archives
# are not, so nothing but this test stands between the two.
has_baked_image_load() { # <file>
  local code joined
  code=$(code_of "$1")
  joined=$(joined_code_of "$1")

  # 1. The archives come from the root-owned tree, never from the shared cache.
  #    /opt/ci-cache is copied into a writable per-slot tree BY DESIGN (slots
  #    must update their own) and is documented as untrusted build input. Owning
  #    the files inside it would not help: write+execute on a non-sticky parent
  #    is enough to rename the whole directory aside and substitute another,
  #    checksums and all.
  matches "$code" 'dir="/opt/ci-images"' || return 1
  ! matches "$code" 'dir="/opt/ci-cache' || return 1

  # 2. The checksum line is selected by an EXACT filename field, not by looking
  #    for the name anywhere in the file. A substring match lets a planted
  #    `x.tar` borrow the entry belonging to the legitimate `x.tar.gz`:
  #    sha256sum -c then verifies that OTHER file, reports success, and the
  #    planted one is loaded unverified. Character 67 is where sha256sum's name
  #    field begins.
  matches "$code" 'substr\(\$0,67\)==f' || return 1
  ! matches "$code" 'grep -qF " \$base"' || return 1
  #    …and only a line whose first field is a hex digest counts, so GNU's
  #    backslash-escaped forms shift the name and fall out rather than matching.
  matches "$code" 'substr\(\$0,1,64\)' || return 1

  # 3. Fail closed. An archive with no entry of its own, or with more than one,
  #    is not loaded at all — every archive this fleet bakes gets exactly one.
  matches "$code" '\$nmatch" -ne 1' || return 1
  matches "$joined" 'sha256sum -c --status' || return 1

  # 4. Backgrounded, but still waited for. main() collects the PIDs and waits
  #    before returning: google-startup-scripts.service is a oneshot whose
  #    default KillMode=control-group SIGKILLs whatever is left in the cgroup
  #    when the script exits, which would kill these loads partway through and
  #    leave a half-loaded image behind.
  matches "$code" 'IMAGE_LOAD_PIDS' || return 1
  matches "$code" 'wait \$\{IMAGE_LOAD_PIDS\}' || return 1

  # 5. The load is recorded as USEFUL, not merely successful. The runner pulls
  #    the job's `container:` image unconditionally, and that pull recognises
  #    these layers only under the containerd image store, which preserves
  #    registry blob digests across save/load. Under the legacy graphdriver
  #    store every step here still succeeds and the job re-downloads the image
  #    anyway — the archive becomes ~900MB of image that buys nothing, and the
  #    only symptom is that UI jobs are slow. Nothing pins the store (docker-ce
  #    is installed unversioned), so the slot logs the one it actually got.
  matches "$code" 'io.containerd.snapshotter.v1' || return 1
  matches "$joined" 'docker info --format' || return 1
}

# A name the previous job left in the slot's image store is the one warm thing
# the next job EXECUTES while believing it fetched it: `docker run x` contacts no
# registry when a local `x` exists, and neither does a `FROM x` in a later build.
# #231 moved the store out of the home so it survives a reset — that is what
# makes the reset cheap, and it is also what leaves this open (#233).
#
# None of it is visible in a passing build: the poisoned job succeeds.
has_local_tag_prune() { # <file>
  local code
  code=$(code_of "$1")

  # 1. At the resets that END a job, never at the one that starts it — at
  #    `started` the runner has already loaded the image the job is about to use.
  matches "$code" 'if \[ "\\\$stage" != started \] && \[ "\\\$prune" = 1 \]; then' || return 1

  # 2. A REGISTRY DIGEST is what buys a tag its life, and a job cannot write one:
  #    `docker tag` and `docker build -t` produce none; only a pull or a push does.
  matches "$code" 'RepoDigests' || return 1
  matches "$code" '\[ "\\\$ndig" = 0 \] \|\| continue' || return 1

  # 3. …or the boot manifest, matched by image ID and NEVER by name. Match the
  #    name and a job blesses its own image by retagging it onto a baked one.
  matches "$code" 'baked="\\\$SLOT_STATE/\\\$idx/baked-images"' || return 1
  matches "$code" 'grep -qxF -- "\\\$id" "\\\$baked"' || return 1

  # 4. The NAME goes, not the content. `--no-prune` on one reference of a
  #    multiply-referenced image untags it and leaves the layers in the store, so
  #    a rebuild is still warm — deleting the content instead would be the cold
  #    start per job that the whole warm layer exists to end.
  matches "$code" 'docker rmi --no-prune -- "\\\$t"' || return 1
  ! matches "$code" 'docker image prune' || return 1

  # 5. The manifest it reads is written by root at boot from what `docker load`
  #    actually reported, by ID — a name there would be forgeable by the same
  #    retag as above.
  matches "$code" "docker image inspect --format '\{\{\.Id\}\}' -- \"\\\$ref\"" || return 1
  matches "$code" 'chown root:root "\$manifest_tmp"' || return 1
  # …and installed with ONE rename, so a reset that lands mid-boot reads either
  #    the previous complete list or the new complete list. A manifest appended
  #    to in place would have a window in which the entries not yet written look
  #    exactly like an image nobody baked — and get untagged.
  matches "$code" 'mv -T -- "\$manifest_tmp" "\$manifest"' || return 1

  # 6. A daemon that is not there only logs: it already fails the next job at its
  #    first docker line, and refusing the marker on top of that turns a slot with
  #    no dockerd into a slot that also fails every job for a reason it never
  #    names. A tag that will NOT go is the opposite — that slot is poisoned, and
  #    the clean marker is exactly the claim it must not get.
  matches "$code" 'no docker socket at' || return 1
  matches "$code" 'could not drop local image tag' || return 1
}

# A stack the anchor brought up with `docker compose up -d` does not stop when
# the job that started it ends -- nothing in the runner's lifecycle reaches into
# a detached rootless container. Before the port band that was untidy; with a
# PERSISTENT band it is a correctness bug wearing two faces, both silent. The
# ports stay bound, so the next run assigned this slot gets address-in-use in a
# job that changed nothing; or the stack stays up and the next run CONNECTS to a
# finished pull request's database -- passwordless, in the example the contract
# documents.
has_container_reclaim() { # <file>
  local code
  code=$(code_of "$1")

  # 1. Every container, running or not, and by boundary rather than by TTL: the
  #    resets that END a job are exactly the points at which no job of this slot
  #    is running. A HELD slot is spared by the same gate that spares its image
  #    tags, because the run's later jobs land here and reuse the stack.
  matches "$code" 'docker ps --all --quiet --no-trunc' || return 1
  matches "$code" 'docker rm --force --volumes -- \\\$cids' || return 1

  # 2. BEFORE the tags. A running container holds a reference to its image and
  #    the untag would fail on it.
  local before after
  before=$(printf '%s\n' "$code" | grep -n 'docker ps --all --quiet' | head -1 | cut -d: -f1)
  after=$(printf '%s\n' "$code" | grep -n 'docker image ls --all --quiet' | head -1 | cut -d: -f1)
  [ -n "$before" ] && [ -n "$after" ] && [ "$before" -lt "$after" ] || return 1

  # 3. The volumes go with them, named ones included -- `docker compose` names
  #    its volumes after the project, so a survivor is the previous pull
  #    request's database handed to the next run under the same name. The older
  #    spelling is tried before the missing flag is called a failure, or a host
  #    on Docker 22 would refuse the marker for every job it ever runs.
  matches "$code" 'docker volume prune --force --all' || return 1
  matches "$code" 'docker volume prune --force >' || return 1
  matches "$code" 'docker network prune --force' || return 1

  # 4. Fail closed. A container this reset could not remove still holds the
  #    band's ports, and the clean marker is exactly the claim it must not get.
  matches "$code" 'could not remove the containers left behind' || return 1
}

# THE SOCKET THE PRUNE TALKS TO IS THE DAEMON'S (#1392). The slot owns
# /run/<slot>, so a job can rename docker.sock -- the daemon keeps listening on
# the renamed inode -- or put a listener of its own at the name. Both used to
# read as "no daemon" or as the daemon, and either way the containers and
# volumes survived under a marker that said they had not.
has_socket_identity() { # <file>
  local code classify prune
  code=$(code_of "$1")
  # 1. Classified before the prune, and a foreign socket fails closed: rc=1 on
  #    the line right after the branch opens, before any docker call.
  matches "$code" '^  dsock=\\\$\(daemon_sock\)$' || return 1
  [ "$(printf '%s\n' "$code" | grep -A2 -E '^  if \[ "\\\$dsock" = foreign \]; then$' |
    grep -cE '^    rc=1$')" -ge 1 ] || return 1
  classify=$(printf '%s\n' "$code" | grep -n 'dsock=\\\$(daemon_sock)' | head -1 | cut -d: -f1)
  prune=$(printf '%s\n' "$code" | grep -n 'docker ps --all --quiet --no-trunc' | head -1 | cut -d: -f1)
  [ -n "$classify" ] && [ -n "$prune" ] && [ "$classify" -lt "$prune" ] || return 1
  # 2. "Bound" is read from the kernel's listing, which keeps the bind-time name
  #    through a rename, and only for sockets the daemon's cgroup holds.
  matches "$code" 'systemctl show -p ControlGroup --value "ci-dockerd@\\\$idx\.service"' || return 1
  matches "$code" 'NR > 1 && \\\$8 == s && \(\\\$7 in held\)' || return 1
  # 3. The NAME must reach a listener in that cgroup, by SO_PEERCRED.
  matches "$code" 'socket\.SO_PEERCRED' || return 1
  matches "$code" 'for p in \\\$procs; do \[ "\\\$p" = "\\\$peer" \] && \{ echo ours; return 0; \}; done' || return 1
  # 4. Bound but not answering -- missing, not a socket, or a symlink -- is
  #    foreign; and a name present before the daemon bound anything is too.
  matches "$code" 'if \[ ! -S "\\\$sock" \] \|\| \[ -L "\\\$sock" \]; then echo foreign; return 0; fi' || return 1
  matches "$code" 'if \[ -e "\\\$sock" \] \|\| \[ -L "\\\$sock" \]; then echo foreign; else echo starting; fi' || return 1
  # 5. No daemon at all keeps today's handling.
  matches "$code" "'' \| 0 \| \*\[!0-9\]\*\) echo absent; return 0 ;;" || return 1
  # 6. The image-tag prune never goes through a foreign socket either.
  matches "$code" 'if \[ "\\\$dsock" != foreign \] && \[ -S "\\\$sock" \]; then' || return 1
  # 7. The job's stragglers are stopped BEFORE the classification, so none is
  #    left to swap the name between the check and the prune ...
  local quiesce
  quiesce=$(printf '%s\n' "$code" | grep -n 'quiesce_slot || rc=1' | head -1 | cut -d: -f1)
  [ -n "$quiesce" ] && [ "$quiesce" -lt "$classify" ] || return 1
  # 8. ... and the name is classified again after the prune, failing closed.
  [ "$(printf '%s\n' "$code" | grep -A1 -E '^    \[ "\\\$\(daemon_sock\)" = "\\\$dsock" \] \|\|$' |
    grep -cE 'changed under the prune.*rc=1; \}$')" -ge 1 ] || return 1
}

# A FAILED DOCKER LISTING IS NOT AN EMPTY ONE (#1392 review). A docker ps piped
# into sort took sort's status, so a listing that timed out or errored read as
# "no containers" and the marker went on over a live stack. Each listing the
# reset makes is taken without a pipe and fails the reset closed.
has_listing_fails_closed() { # <file>
  local code
  code=$(code_of "$1")
  matches "$code" '^    if ! cids=\\\$\(timeout 30 sudo' || return 1
  matches "$code" '^    if ! ids=\\\$\(timeout 30 sudo' || return 1
  matches "$code" '^      if ! info=\\\$\(timeout 60 sudo' || return 1
  matches "$code" 'could not list the containers the last job left' || return 1
  counts "$code" 'docker (ps|image ls) --all --quiet --no-trunc 2>[^ ]* \|' 0 || return 1
}

# THE MARKER IS A CLAIM ABOUT WRITERS, NOT ABOUT FILES (#237 finding 3).
#
# Every step of the old reset was correct and the ORDER was not: the home was
# emptied and restored, _work was rebuilt, and only then were the containers
# torn down -- so a detached container bind-mounting the home had a window in
# which to put `.bashrc`, `.gitconfig` or a credential back into a home that had
# just been made clean, and the marker was written afterwards over exactly that.
# A process the job backgrounded outside a container was never stopped at all.
#
# Removing files cannot certify isolation while a writer survives. So this
# predicate is mostly about SEQUENCE, which no single-line assertion can see.
has_slot_quiesce() { # <file>
  local code containers quiesce home_wipe marker_write term kill_
  code=$(code_of "$1")

  containers=$(printf '%s\n' "$code" | grep -n 'docker rm --force --volumes' | head -1 | cut -d: -f1)
  quiesce=$(printf '%s\n' "$code" | grep -n 'quiesce_slot || rc=1' | head -1 | cut -d: -f1)
  home_wipe=$(printf '%s\n' "$code" | grep -n 'cd -- "\\\$home" && empty_here' | head -1 | cut -d: -f1)
  marker_write=$(printf '%s\n' "$code" | grep -n ': >"\\\$marker"' | head -1 | cut -d: -f1)
  [ -n "$containers" ] && [ -n "$quiesce" ] && [ -n "$home_wipe" ] && [ -n "$marker_write" ] || return 1

  # 1. Both kinds of writer are stopped before the first thing is removed, and
  #    the marker is the last thing that happens.
  [ "$containers" -lt "$home_wipe" ] || return 1
  [ "$quiesce" -lt "$home_wipe" ] || return 1
  [ "$home_wipe" -lt "$marker_write" ] || return 1

  # 2. TERM, then KILL. A job's server gets the signal it can shut down on
  #    before the one it cannot handle.
  term=$(printf '%s\n' "$code" | grep -n 'kill -TERM' | head -1 | cut -d: -f1)
  kill_=$(printf '%s\n' "$code" | grep -n 'kill -KILL' | head -1 | cut -d: -f1)
  [ -n "$term" ] && [ -n "$kill_" ] && [ "$term" -lt "$kill_" ] || return 1

  # 3. Fail closed, exactly as the container half does: something still alive
  #    after SIGKILL means this slot is not in the state the template describes.
  matches "$code" 'would not die -- refusing to call this slot clean' || return 1
  matches "$code" 'quiesce_slot \|\| rc=1' || return 1

  # 4. WHAT IS SPARED, and each of these is a way to turn a cleanup into an
  #    outage rather than a missed leftover:
  #    our own chain -- the hook is a child of Runner.Worker, which is a child of
  #    the agent, so a sweep without it aborts the job whose completed hook is
  #    running and takes the agent with it;
  matches "$code" 'keep="\\\$keep\\\$p "' || return 1
  #    the slot's service manager -- rootless dockerd, its containerd and the
  #    container processes under them. The daemon has to outlive the reset: the
  #    image-tag audit still talks to it and the next job needs its socket;
  matches "$code" 'user@\\\$1\.service' || return 1
  #    but NOTHING under user@ by cgroup (#1395): every cgroup there is the
  #    slot's to write, and the bus forks a job's activated helper into its
  #    own. The manager, its (sd-pam) and the bus daemon are spared BY PID,
  #    read after the unit stop and before the first scan. The daemon's cgroup
  #    is the one cgroup spared, anchored under system.slice so a job's own
  #    user unit of that name is not.
  local spare
  spare=$(printf '%s\n' "$code" | grep -cF 'grep -qE "^0::/system\.slice/(.*/)?ci-dockerd@\${5:-%}\.service(/|\$)" "\$d/cgroup"')
  [ "${spare:-0}" -eq 1 ] || return 1
  counts "$code" 'grep -qE .*user@\\\$1\\\.service/' 0 || return 1
  local pids
  pids=$(printf '%s\n' "$code" | grep -n 'keep="\\\$keep\\\$(user_manager_pids "\\\$uid"')
  pids=${pids%%:*}
  matches "$code" 'show -p MainPID --value "user@\\\$1\.service"' || return 1
  matches "$code" 'ps --ppid "\\\$m" -o pid= --sort=start_time' || return 1
  matches "$code" 'show -p MainPID --value dbus\.service' || return 1
  #    and a user bus that is not the stock unit is reverted and stopped.
  matches "$code" 'if ! dbus_is_stock "\\\$frag" "\\\$drop"; then' || return 1
  matches "$code" 'systemctl --user -M "\\\$u@" revert dbus\.service' || return 1
  matches "$code" '/usr/lib/systemd/user/\* \| /etc/systemd/user/\*\) ;; \*\) return 1 ;;' || return 1
  #    Every systemctl here is bounded, and killed if TERM does not end it.
  counts "$code" 'timeout [0-9]+ systemctl --user' 0 || return 1
  counts "$code" 'systemctl is-active --quiet "user@' 1 || return 1
  matches "$code" 'timeout -k 5 10 systemctl is-active --quiet "user@' || return 1
  #    Containers by DESCENT from the daemon's processes, not by a scope name a
  #    job can choose.
  matches "$code" 'case "\\\$dk" in \*" \\\$p "\*\) spared=1; break ;; esac' || return 1
  matches "$code" 'ci-dockerd@\\\$\{5:-%\}\.service" 2>/dev/null\) \|\| cg=""' || return 1
  #    And the job's own units are STOPPED before the kill loop -- services,
  #    sockets, timers and paths, sparing only the user bus -- and a unit that
  #    will not stop fails the slot closed.
  local stop scan
  # Captured whole and cut with parameter expansion: never `grep | head` under
  # pipefail (#1409).
  stop=$(printf '%s\n' "$code" | grep -n 'stop_user_units "\\\$uid" || units_rc=1')
  stop=${stop%%$'\n'*}; stop=${stop%%:*}
  scan=$(printf '%s\n' "$code" | grep -n 'targets=\\\$(slot_stragglers')
  scan=${scan%%$'\n'*}; scan=${scan%%:*}
  [ -n "$stop" ] && [ -n "$pids" ] && [ -n "$scan" ] || return 1
  [ "$stop" -lt "$pids" ] && [ "$pids" -lt "$scan" ] || return 1
  matches "$code" '--type=service,socket,timer,path' || return 1
  matches "$code" 'systemctl --user -M "\\\$u@" stop -- \\\$names' || return 1
  matches "$code" '\$1 != "dbus.service" && \\\$1 != "dbus.socket"' || return 1
  matches "$code" 'would not stop: .* -- refusing to call this slot clean' || return 1
  counts "$code" '\|\| return "\\\$units_rc"' 3 || return 1
  #    and the agent's own tree. Every caller is root (#1570) -- boot, the slot
  #    loop, the sweeper's teardown: without this they would kill the listener
  #    of every slot they touched.
  matches "$code" '^  if agent=\\\$\(systemctl show -p MainPID --value "ci-runner@\\\$idx\.service" 2>/dev/null\); then$' || return 1
  matches "$code" 'ci-runner@\\\$idx\.service' || return 1
  matches "$code" 'sparing everything in its unit rather than guessing' || return 1

  # 5. A zombie is not a survivor. Runner.Worker leaves them for moments at a
  #    time at exactly the boundary this runs on, they cannot be killed because
  #    they are already dead, and counting one would refuse the marker on a slot
  #    that is clean -- intermittently, which is the worst way to be wrong.
  matches "$code" '\[ "\\\$state" = Z \] && continue' || return 1

  # 6. And the state that decides 5 is read out of a line the JOB can shape:
  #    /proc/<pid>/stat carries the executable name verbatim, so a program named
  #    `x) Z` puts a second `) ` inside the comm field. Split on the FIRST one
  #    and the state test reads a string the job chose -- which is how a live
  #    writer gets itself skipped as a corpse. Everything after the real comm is
  #    numeric, so the last `) ` on the line is always the closing one.
  local greedy shortest
  greedy=$(printf '%s\n' "$code" | grep -cF "rest=\\\${line##*') '}")
  shortest=$(printf '%s\n' "$code" | grep -cF "rest=\\\${line#*') '}")
  [ "${greedy:-0}" = 3 ] || return 1
  [ "${shortest:-0}" = 0 ] || return 1

  return 0
}

# The helper carries the trap it was written to avoid, so it is tested first.
# A match on the FIRST line of a large input is the worst case: with `grep -q`
# the writer is still pushing bytes when grep exits on the match, takes SIGPIPE,
# and pipefail reports the successful match as a failure.
if matches "$(seq 1 20000)" '^1$' && ! matches "$(seq 1 20000)" '^abc$'; then
  ok
else
  bad "matches() is unreliable on a large input — the pipefail/SIGPIPE trap is back, and every predicate below is now untrustworthy"
fi

# Nothing that mints a token may be an ARGUMENT (#107). /proc/<pid>/cmdline is
# world-readable, the slot units are not ordered against the startup script, and
# on a reboot of a WARM host the script runs while agents from the previous boot
# are executing job code — so a job can poll for the App JWT (which mints
# installation tokens for the whole installation) and the registration token
# (which joins an arbitrary machine to the pool) while they are being used.
#
# Silent when broken in both directions: the argv form works perfectly, and the
# hardening below is invisible until someone goes looking for it.
has_secrets_out_of_argv() { # <file>
  local code joined
  code=$(code_of "$1")
  joined=$(joined_code_of "$1")

  # The blanket rule, stated as the absence it is: no Authorization header on
  # any command line in this script, whatever the token.
  ! matches "$code" '-H "Authorization: Bearer' || return 1

  # curl reads it from a config file on a fd this shell owns instead. `printf`
  # is a builtin, so the value is never in any process's argv on the way there.
  matches "$code" 'header = "Authorization: Bearer %s"' || return 1
  matches "$code" '\-K <\(printf.*"\$jwt"\)' || return 1
  matches "$code" '\-K <\(printf.*"\$tok"\)' || return 1

  # The just-in-time runner config (#1481) is the one-job credential. It is
  # never on a command line: the API response is piped into python3 on STDIN,
  # the result is written by the printf builtin into a root 0600 file in a root
  # 0700 directory, PID 1 reads that file into the agent's environment as
  # ACTIONS_RUNNER_INPUT_JITCONFIG, and the file is removed once the agent has
  # exec'd (Type=exec, so ExecStartPost cannot run before the read).
  ! matches "$joined" 'run\.sh([^|;&]|\\)*--jitconfig' || return 1
  matches "$code" '\| python3 -I -c .$' || return 1
  matches "$code" "printf 'ACTIONS_RUNNER_INPUT_JITCONFIG=%s" || return 1
  matches "$code" '^  if ! \( umask 077$' || return 1
  matches "$code" 'chown root:root "\$JIT_DIR" && chmod 0700 "\$JIT_DIR"' || return 1
  matches "$code" '^EnvironmentFile=\$JIT_DIR/\$idx\.env$' || return 1
  matches "$code" '^ExecStartPost=\+/bin/rm -f \$JIT_DIR/\$idx\.env$' || return 1
  matches "$code" '^Type=exec$' || return 1

  # There WAS a belt on top of this — /proc hidden from the slot users, so that
  # a future call site could not reintroduce the class even if it tried. It is
  # gone, and its absence is asserted rather than merely allowed: hiding /proc/1
  # hides it from the runner, which reads /proc/1/cgroup before it will start a
  # job's service containers, so every test shard on this repository died in
  # 'Initialize containers'. Re-adding it silently would take CI down again, and
  # the two settings must move together — a unit that hides /proc while the host
  # mount does not, or the reverse, is the same outage.
  ! matches "$code" '^ProtectProc=invisible' || return 1
  # The one exception is a UTILITY host (#1635), whose own predicate is
  # has_utility_isolation: hidepid=2 lives in harden_proc_utility and nowhere
  # else, and harden_proc reaches it only behind ci-utility=true.
  ! matches "$(printf '%s\n' "$code" | awk '/^harden_proc_utility\(\) \{/,/^\}/ {next} {print}')" 'hidepid=[1-9]' || return 1
  matches "$code" '^  if \[ "\$UTILITY" = true \]; then$' || return 1
  [ "$(printf '%s\n' "$code" | grep -cE '^ProtectProc=default')" -eq 2 ] || return 1
  # Explicit, not absent: a warm host may already carry hidepid from a previous
  # boot of this script, and only a remount takes it off.
  matches "$code" 'remount,nosuid,nodev,noexec,hidepid=0 /proc' || return 1
  matches "$code" '^  harden_proc$'
}

# A slot must be TOLD what fraction of the host it is. `nproc` inside a slot
# reports the whole machine — slots are separated by user, network namespace and
# dockerd, and deliberately not by CPU — so a workflow that sizes its worker
# pool from `nproc` sizes it for a host it shares with K-1 siblings. Measured on
# the IntegrateIT pool 2026-08-22: 4 slots on 16 vCPU, each test job budgeting
# for 16, roughly 3x oversubscribed. Nothing errors. The job just runs slowly
# and its per-test timeouts start expiring, which reads as a flaky suite and
# gets "fixed" by a re-run — so the variables are pinned here.
has_slot_share() { # <file>
  local code
  code=$(code_of "$1")
  # the share is DERIVED from the host and the slot count, not a literal
  matches "$code" 'Environment=CI_SLOT_VCPUS=\$\(\( cpus / SLOTS' || return 1
  matches "$code" 'Environment=CI_SLOT_MEM_MB=' || return 1
  # and the host's own totals, so a job that wants to reason about the machine
  # can, without guessing which of the two `nproc` means
  matches "$code" 'Environment=CI_HOST_VCPUS=' || return 1
  matches "$code" 'Environment=CI_HOST_SLOTS=' || return 1
  # never zero: integer division on a host with fewer vCPU than slots would
  # otherwise hand a job a worker budget of 0
  matches "$code" 'cpus / SLOTS > 0 \? cpus / SLOTS : 1' || return 1
  # computed unconditionally — unlike CACHE_ENV, which is empty for an unseeded
  # slot. A slot always has a share.
  matches "$code" 'local SHARE_ENV; SHARE_ENV=\$\(share_env\)' || return 1
  # and actually reaching the unit, which is the only part the job can observe
  matches "$code" '^\$SHARE_ENV$'
}


# The shared-infrastructure port band (adr-pr-host-affinity.md §3.2). Four parts,
# and every one of them is silent when broken: a slot that publishes a database
# nobody can reach fails as "the Windows job cannot connect", which reads as a
# firewall problem, a DNS problem, or a flaky test -- anything but the missing
# rule that caused it.
has_shared_infra_band() { # <file>
  local code
  code=$(code_of "$1")
  # the band is derived from $SLOTS, not from a hardcoded slot count
  matches "$code" '^slot_band_min\(\)' || return 1
  matches "$code" '^slot_band_max\(\)' || return 1
  matches "$code" 'slot_band_max "\$SLOTS"' || return 1
  # a 1:1 DNAT per slot, matched on the host ADDRESS. An `-i` match here would
  # exclude a sibling slot, whose packets arrive on cis<N> -- the main consumer.
  matches "$code" 'PREROUTING -d "\$addr" -p tcp --dport "\$bmin:\$bmax"' || return 1
  matches "$code" 'DNAT --to-destination "\$nsip"' || return 1
  # ...and the hairpin SNAT, without which that DNAT is broken for exactly one
  # slot: the one that owns the band. Post-DNAT source and destination are both
  # 10.99.<idx>.2, the reply never comes back through conntrack, and the
  # consumer times out. Scoped to the slot's own /30 so a sibling keeps its
  # real address.
  matches "$code" 'POSTROUTING -s "\$nsip" -d "\$nsip" -p tcp' || return 1
  matches "$code" '--dport "\$bmin:\$bmax" -j MASQUERADE' || return 1
  # the forward allow is scoped to what the DNAT produced, not to an interface
  # pair, so it survives #249 removing the broad per-veth accepts
  matches "$code" 'ctstate DNAT --ctorigdst "\$baddr"' || return 1
  matches "$code" 'ctorigdstport "\$bspan_min:\$bspan_max"' || return 1
  # ...and scoped to TCP, like the DNAT it mirrors. `--ctorigdstport` carries no
  # protocol of its own, so without this the accept was wider than the rule that
  # produces the traffic it exists for.
  matches "$code" 'FORWARD -p tcp -m conntrack --ctstate DNAT' || return 1
  # The band is reserved out of the ephemeral range. It sits above 32768, so
  # without this a host socket can be handed a band port and hold it, and the
  # slot that publishes there fails to bind -- on a different port every boot.
  # Merged with what is already reserved, never stamped over it.
  matches "$code" 'sysctl -qw "net.ipv4.ip_local_reserved_ports=' || return 1
  matches "$code" '\$\{reserved:\+\$reserved,\}\$want' || return 1
  matches "$code" '< /proc/sys/net/ipv4/ip_local_reserved_ports' || return 1
  # and the slot is told its own band, or a job cannot know where to publish
  matches "$code" '^Environment=CI_SHARED_INFRA_ADDR=' || return 1
  matches "$code" '^Environment=CI_SHARED_INFRA_PORT_MIN=' || return 1
  matches "$code" '^Environment=CI_SHARED_INFRA_PORT_MAX=' || return 1
}

# The arithmetic itself, EVALUATED rather than matched. A text predicate cannot
# tell 35000+idx*100 from 35000+idx*10, and the second one overlaps every band
# with the next -- two slots publishing the same port, which is the collision
# the whole design exists to make impossible.
band_arithmetic_disjoint() { # <file>
  local defs i j amin amax bmin bmax
  defs=$(sed -n '/^CI_BAND_BASE=/,/^slot_band_max()/p' "$1")
  ( eval "$defs"
    for i in 1 2 3 4 5 6 7 8; do
      amin=$(slot_band_min "$i"); amax=$(slot_band_max "$i")
      # a band is 100 wide and starts where the formula says
      [ "$amin" -eq $((35000 + i * 100)) ] || exit 1
      [ $((amax - amin)) -eq 99 ]          || exit 1
      for j in 1 2 3 4 5 6 7 8; do
        [ "$i" -lt "$j" ] || continue
        bmin=$(slot_band_min "$j"); bmax=$(slot_band_max "$j")
        # disjoint, in both directions
        { [ "$amax" -lt "$bmin" ] || [ "$bmax" -lt "$amin" ]; } || exit 1
      done
    done )
}

# --- the real script must satisfy both ---------------------------------------
if has_disableupdate "$SCRIPT"; then
  ok
else
  bad "the just-in-time runner config is not rewritten with disableUpdate=true — a forced self-update will take every slot on the host OFFLINE (#2281)"
  # Show the joined invocation the predicate actually saw. The first occurrence
  # of this failure was green locally and red in CI on a byte-identical script,
  # and with only the verdict printed there was nothing to tell a genuine
  # regression apart from an artefact of how the text was assembled. Print the
  # evidence, so the next occurrence is read rather than guessed at.
  printf '  saw: %s\n' "$(joined_code_of "$SCRIPT" \
    | grep -n 'disableUpdate' \
    | sed -e 's/\r/<CR>/g' -e '6,$d')"
fi

if has_metadata_fence "$SCRIPT"; then
  ok
else
  bad "job code is not fenced off 169.254.169.254 for every job uid (runner + each slot) and DOCKER-USER, or the fence does not fail closed (#1958)"
fi

if has_slot_isolation "$SCRIPT"; then
  ok
else
  bad "slots do not get their own user and their own container daemon — a job can reach the sibling slots' containers, tokens and workspaces (#10)"
fi

if has_slot_tmp_isolation "$SCRIPT"; then
  ok
else
  bad "slots share /tmp, or the agent does not share its daemon's — a fixed path there is owned by whichever slot ran first and every other slot gets EACCES on it (SOAP-To-REST #2017)"
fi

if has_slot_tmp_reset "$SCRIPT"; then
  ok
else
  bad "the slot reset does not empty the slot's private /tmp through its daemon's namespace, or does so without checking it is not the host's — a fixed-path download one job leaves there fails the next job on the slot (#1383), and a literal /tmp from a root caller is the host's"
fi

if has_port_isolation "$SCRIPT"; then
  ok
else
  bad "slots share the host network namespace — two slots publishing a service container's port take the same number and one dies with 'address already in use' (IntegrateIT #7749), or the namespace has no egress / no metadata fence / no broker"
fi

if has_container_runtime "$SCRIPT"; then
  ok
else
  bad "a slot can run a daemon but not a container — DNS is fenced off, or the slot has no user manager for runc's scope, or the boot probe still only asks whether the daemon is up"
fi

if has_host_resolver "$SCRIPT"; then
  ok
else
  bad "the host resolver is still a symlink to systemd-resolved's stub, or a DNS probe asks for a name /etc/hosts answers — either way a slot's rootless daemon resolves against 127.0.0.53, nothing listens there inside its namespace, and every image pull it has to make fails while the boot probes stay green (#497)"
fi

if has_registry_credentials "$SCRIPT"; then
  ok
else
  bad "job containers are pulled without credentials — every job whose image comes from a private registry fails at 'Initialize containers' with 'Unauthenticated request ... downloadArtifacts', or the helper is wired at every registry rather than Google's alone"
fi

if has_slot_reset "$SCRIPT"; then
  ok
else
  bad "a job inherits whatever the previous job left in the same slot — the home is not rebuilt from the template between jobs, so a leftover ~/.gitconfig hooksPath, ~/.bashrc, ~/.local/bin entry or workspace .git/hooks is executed by the next, unrelated job, and a deploy credential is left active for whatever pull request lands there next (#110)"
fi

if has_container_mtu "$SCRIPT"; then
  ok
else
  bad "job containers get dockerd's default 1500-byte MTU on a 1460-byte path — large TLS responses are black-holed and surface as a truncated handshake or a dependency that 'was not found', in a different place each run (Borsh-Tablet-App, first green pool run)"
fi

if has_secrets_out_of_argv "$SCRIPT"; then
  ok
else
  bad "a token that mints other tokens is passed as an argument, or the argv of one uid is still readable by another — a job running on a warm host can read the App JWT or the registration token out of /proc while the startup script uses them (#107)"
fi

if has_baked_image_load "$SCRIPT"; then
  ok
else
  bad "a job can choose the container image every OTHER slot on this host runs — the baked archives are loaded into every slot's daemon at boot, so an archive a slot can write (or a checksum line it can borrow from a neighbouring filename) is arbitrary code in every job that lands here afterwards"
fi

if has_local_tag_prune "$SCRIPT"; then
  ok
else
  bad "a job can leave an image name behind for the next, unrelated job on the same slot to run as if it had fetched it — the store survives the reset by design (#231) and nothing drops the tags no registry digest and no boot manifest vouches for (#233)"
fi

if has_container_reclaim "$SCRIPT"; then
  ok
else
  bad "a stack the last run left detached keeps this slot's band ports bound and its database reachable — the next run assigned this slot either cannot start its own services or connects to a finished pull request's, and neither says so"
fi

if has_socket_identity "$SCRIPT"; then
  ok
else
  bad "the reset trusts whatever is at the slot's docker.sock — a job that renames the daemon's socket, or listens at the name itself, escapes the container and volume prune and the slot is still marked clean (#1392)"
fi

if has_listing_fails_closed "$SCRIPT"; then
  ok
else
  bad "a docker listing that failed or timed out reads as an empty one — the reset writes the clean marker over containers or tags it never saw (#1392 review)"
fi

if has_slot_quiesce "$SCRIPT"; then
  ok
else
  bad "the clean marker claims more than the reset can support — a container or a background process the last job left running can put a dotfile, a credential or a checkout back after the wipe and before the marker, so the next job starts on a slot certified clean by a reset a writer outlived (#237)"
fi

if has_shared_infra_band "$SCRIPT"; then
  ok
else
  bad "the shared-infrastructure port band is not published: a slot's stack is unreachable from a sibling slot and from the Windows host, which is the whole of rule 3 (adr-pr-host-affinity.md §3.2)"
fi

if band_arithmetic_disjoint "$SCRIPT"; then
  ok
else
  bad "the per-slot port bands are not 100 wide and disjoint — two slots can be handed the same host port, which is the collision the slot netns exists to prevent"
fi

# --- the pin hold ------------------------------------------------------------
#
# One workflow run keeps one host (adr-pr-host-affinity.md §3.1), and every
# failure of that mechanism is SILENT in the way this file exists to catch: a
# hold that is never taken gives a pull request two hosts and a database the
# second one cannot reach, and a hold that is never released leaves a host
# serving nobody until the controller retires it hours later. Neither reports an
# error at boot; both look like a slow fleet.
#
# The properties below are the ones a later edit is most likely to undo while
# leaving the script reading as correct.
has_pin_hold() { # <file>
  local code
  code=$(code_of "$1")

  # installed, and FATAL. A host that registered agents without this takes work
  # it cannot be pinned to, which is the failure with no error message.
  matches "$code" 'install_pin_hold \|\| die' || return 1

  # MONOTONIC. There is no verb that shortens or removes a hold: a co-tenant
  # slot must be able to keep the host alive and must not be able to hand
  # somebody else's run away mid-run. Expiry is the only end there is.
  matches "$code" 'expected --run <id> \[--ttl <duration>\] \[--reserve-slot\], or renew, or status' || return 1
  ! matches "$code" 'pin-hold\.sh release' || return 1
  # …and renew extends by the TTL RECORDED IN THE HOLD, never one the caller
  # supplies, so "renew" cannot be spelled as "expire in one second".
  matches "$code" 'new=\\\$\(\(now \+ R_TTL\)\)' || return 1
  matches "$code" '\[ "\\\$new" -gt "\\\$R_EXPIRY" \] \|\| new=\\\$R_EXPIRY' || return 1

  # ADMISSION, not request. A second run asking for a host that is already held
  # is REFUSED and continues unpinned. Granting both is how several runs
  # starting together take every slot on one host and then wait out each
  # other TTLs — a deadlock assembled entirely out of successful steps.
  matches "$code" 'may not reserve this host' || return 1
  # and the refusal is exit 0 with pinned=0, because an anchor that cannot pin
  # still has a run to do
  matches "$code" 'echo "pinned=0"' || return 1

  # WHICH slot is speaking is never an argument, exactly as in slot-reset.sh
  matches "$code" 'refusing: reserve must come from a slot' || return 1
  matches "$code" 'is not a slot user' || return 1
  # and the run id reaches a file, a log line and a guest attribute, so it is
  # shape-checked rather than quoted and hoped for
  matches "$code" 'is not a usable run id' || return 1
  # the TTL is clamped: a job does not get to hold a host for a day
  matches "$code" '\[ "\\\$ttl" -le "\\\$PIN_MAX_TTL" \] \|\| ttl=\\\$PIN_MAX_TTL' || return 1

  # the record is root-owned and readable, never slot-writable — a slot that
  # could write it could pin the host to a run of its choosing, or unpin one
  matches "$code" 'chown root:root "\$PIN_DIR"' || return 1
  matches "$code" 'chmod 0755 "\$PIN_DIR"' || return 1
  # …and replaced by rename, never written over in place: a reader that saw a
  # truncated record would read it as NO hold, which is the one reading that
  # releases a host somebody is using
  matches "$code" 'mv -f -- "\\\$tmp" "\\\$RECORD"' || return 1
  # an unreadable record is KEPT and the host left alone, for the same reason
  matches "$code" 'the hold record does not parse' || return 1

  # sudoers grants the three verbs and nothing else, and is validated before it
  # is installed
  matches "$code" 'NOPASSWD: /opt/ci/job-hooks/pin-hold\.sh --run \*, /opt/ci/job-hooks/pin-hold\.sh renew --run \*, /opt/ci/job-hooks/pin-hold\.sh status' || return 1
  # …and the BARE verb is not in it. `renew` with no id renews whatever hold is
  # on the host, so leaving it permitted hands every job on the box the ability
  # to feed a stranger's hold — with the ownership check right there, unreached.
  ! matches "$code" 'pin-hold\.sh renew,' || return 1
  matches "$code" 'refusing: renew needs --run <id>' || return 1
  matches "$code" 'visudo -cqf "\$tmp"' || return 1

  # THE HOST RENEWS, NOT THE WORKFLOW. A consumer job running inside a
  # `container:` cannot reach /usr/local/bin/ci-pin-hold at all, and those are
  # the runs long enough for a TTL to matter — so the renewal is in the job hook
  # every job goes through, and it is never fatal.
  matches "$code" "sudo -n /opt/ci/job-hooks/pin-hold.sh renew --run .\\\$\{GITHUB_RUN_ID:-\}." || return 1
  # …on job-STARTED only. A renewal at job end pushes the expiry a full TTL
  # past the last job of the run, over a host nothing is using. There is one
  # job hook (#1570), so the renewal is written once, into that hook.
  counts "$code" 'sudo -n /opt/ci/job-hooks/pin-hold\.sh renew' 1 || return 1
  # …and CALLED once: the line above counts the assignment, which is text; the
  # call is the line that runs it, and a second call is a job-end renewal
  counts "$code" '^\$renew$' 1 || return 1
  ! matches "$code" 'ACTIONS_RUNNER_HOOK_JOB_COMPLETED' || return 1
  # …and it names the run, so a job of some OTHER run cannot feed this hold. It
  # was every job renewing every hold: after the owner finished or was
  # cancelled, an unrelated job on any slot pushed the expiry forward again and
  # the stopped slot, the surviving stack and the removal veto never ended.
  matches "$code" 'renew_run" != "\\\$R_RUN"' || return 1

  # THE SWEEPER STOPS THE AGENT BEFORE IT TEARS ANYTHING DOWN, and fails closed
  # if it cannot. The live branch's stop can miss -- the hold can expire before
  # the slot ever goes idle -- and reaching teardown with the agent up deletes
  # the containers, home and workspace of a job running right now.
  matches "$code" 'if systemctl is-active --quiet "ci-runner@\\\$slot\.service"; then' || return 1
  matches "$code" 'its agent is running a job -- NOT tearing down' || return 1

  # A FAILED ENUMERATION IS NOT AN EMPTY ONE. `docker ps` timing out left ids
  # empty with the failure dropped, so removal was skipped, teardown was called
  # a success, the hold was deleted and the agent came back over a live stack.
  matches "$code" 'could not list the run.s containers' || return 1

  # THE RECORD OUTLIVES A FAILED START. Removing it and then failing to start
  # left no state to retry from and the slot stayed down for the life of the
  # host, with the controller keeping that host at the floor rather than
  # replacing it.
  matches "$code" 'teardown incomplete -- the hold stays in place' || return 1
  # a plain pin (no --reserve-slot) only releases: its slot never left service
  matches "$code" 'if \[ "\\\$reserve" != 1 \]; then' || return 1

  # A PREVIOUS-BOOT HOLD IS PUBLISHED AS RELEASED, not only logged. The instance
  # answers the same host-* label across a reboot, so nothing else can tell the
  # controller the promised stack is gone.
  counts "$code" '^ *publish ""$' 3 || return 1

  # A HELD slot keeps its local image tags. The run's later jobs land on this
  # slot and reuse what the anchor built, and a compose-built image carries no
  # RepoDigest and was not baked at boot — precisely what the prune removes.
  matches "$code" 'held by a live run' || return 1
  matches "$code" 'if \[ "\\\$stage" != started \] && \[ "\\\$prune" = 1 \]' || return 1

  # ADMISSION IS SERIALISED. Check-then-write was not exclusive: two anchors on
  # two idle slots could both read "free", both write, and both be told
  # pinned=1, with the second rename silently discarding the first reservation.
  # The atomic rename was never the race. The sweeper takes the same lock, so
  # "free" and "being released right now" stop looking identical.
  matches "$code" 'flock -w 15 9' || return 1
  matches "$code" 'take_lock "the hold" \|\| exit 1' || return 1
  matches "$code" 'take_lock "the renewal" \|\| exit 1' || return 1
  matches "$code" 'flock -w 10 9 \|\| \{ say "another caller holds the admission lock' || return 1

  # AN EXPIRED RESERVATION IS NOT A FREE HOST. Between the expiry and the next
  # 30-second tick the record still describes a stopped agent over a live stack,
  # and overwriting it there is how a slot leaks: the old stack survives, the
  # old agent stays down, and the new run reserves a different slot.
  matches "$code" 'the sweeper has not released it' || return 1

  # A REPEATED CLAIM BY THE SAME RUN may add a reservation and may do nothing
  # else. The record is world-readable, so matching R_RUN is an identity claim
  # and not proof of one; keeping the reserved slot and the later expiry leaves
  # a co-tenant nothing to move and no way to shorten a hold.
  matches "$code" 'slot_to_write=\\\$R_SLOT' || return 1
  matches "$code" '\[ "\\\$R_EXPIRY" -gt "\\\$expiry_to_write" \] && expiry_to_write=\\\$R_EXPIRY' || return 1

  # A FLAG THAT NEEDS A VALUE GETS ONE. `shift 2 || break` accepted `--ttl` with
  # nothing after it and fell through to the default.
  matches "$code" 'refusing: --ttl needs a value' || return 1
  matches "$code" 'refusing: --run needs a value' || return 1

  # THE BOOT ID IS PART OF THE PRUNE DECISION. On a warm reboot the runner unit
  # runs this reset before the sweeper can call the old record orphaned, and an
  # unexpired record from the PREVIOUS boot spared image tags for containers
  # that did not survive the guest.
  matches "$code" 'h_boot" = "\\\$\(cat /proc/sys/kernel/random/boot_id' || return 1
  # ONLY A RESERVING HOLD SPARES THE SLOT (#1481, review H-1). Any job can write
  # a reserve=0 hold on its own slot; sparing on that skips quiesce_slot, while
  # the slot loop's held() still lets the next job in, so the job's stragglers
  # meet the next job's JIT config and secrets.
  matches "$code" 'h_reserve" = 1 \]' || return 1

  # A DURATION, because that is what the contract publishes (`CI_PIN_TTL: 90m`)
  # and what a workflow author writes beside a timeout-minutes they already own.
  matches "$code" 'is not a duration' || return 1
  matches "$code" '\*\[0-9\]m\) n="\\\${t%m}"; unit=60 ;;' || return 1

  # A ONE-SLOT HOST CANNOT RESERVE. The reservation takes the slot out of
  # service, and taking the only slot out of service is a host that serves
  # nobody — including the run that asked. Refused, not silently downgraded.
  matches "$code" 'refusing --reserve-slot: this host has one slot' || return 1

  # A HOLD DOES NOT SURVIVE A REBOOT. Rootless containers do not outlive the
  # guest, so a hold carried across one pins a live host to a stack that is
  # already gone, and fails the run slowly instead of at once.
  matches "$code" "printf 'boot=%s" || return 1
  matches "$code" 'releasing it as orphaned' || return 1

  # THE SWEEPER IS THE ONLY THING THAT ENDS A HOLD, and it runs on a timer
  # because expiry is not an event anybody delivers.
  matches "$code" '^OnUnitActiveSec=30$' || return 1
  matches "$code" '^AccuracySec=5$' || return 1
  matches "$code" 'systemctl enable --now ci-pin-sweep\.timer' || return 1

  # A LIVE HOLD IS REPUBLISHED UNTIL THE ATTRIBUTE CONFIRMS IT (#1393). The PUT
  # that took the hold is best effort, and on a host with no ci/ namespace a
  # lost PUT reads to the controller as a free host (#1384). The sweep reads
  # the attribute back and writes whenever it is not the record on disk, and a
  # write it could not make is said rather than swallowed.
  matches "$code" 'have=\\\$\(published\) \|\| have=""' || return 1
  matches "$code" '\[ "\\\$have" = "\\\$want" \] \|\| publish "\\\$want"' || return 1
  matches "$code" '>/dev/null 2>&1 \|\| \{ say "could not publish .\\\$1. to guest attributes"; return 1; \}' || return 1

  # …and at expiry it tears the run's stack down, resets, and only THEN clears
  # the record and starts the agent. FAIL CLOSED: a teardown that did not finish
  # leaves the agent DOWN and the hold in place for the next sweep, because a
  # slot handed back on a clean bill of health nobody earned is worse than a
  # slot that is missing.
  matches "$code" 'docker rm --force' || return 1
  matches "$code" '/opt/ci/job-hooks/slot-reset\.sh completed "\\\$slot"' || return 1
  matches "$code" 'if \[ "\\\$rc" != 0 \]; then' || return 1
  matches "$code" 'rm -f -- "\\\$RECORD"' || return 1
  matches "$code" 'the slot is not registered until it goes' || return 1
  # ...and the sweep never stops or starts an agent itself (#1481): a reserved
  # slot is kept out of service by its loop not registering it.
  ! matches "$code" 'systemctl (start|stop|disable)[^|]*"ci-runner@\\\$slot\.service"' || return 1
  matches "$code" 'the slot loop re-registers it' || return 1

  # A HOLD WHOSE RUN HAS COMPLETED IS RELEASED, not kept to its TTL: one run
  # finished in 15 minutes and held its slot for 107 more. The sweep asks GitHub
  # (never a file a job could write), on a token scoped to Actions: read, acts
  # only after a grace, and ends the hold by expiring it, so the teardown and the
  # reset run exactly as they do at expiry.
  matches "$code" 'install_pin_run_status \|\| return 1' || return 1
  matches "$code" 'tok=\$\(gh_token run-status\) \|\| exit 1' || return 1
  matches "$code" "run-status\) perms='\{\"actions\":\"read\"\}' ;;" || return 1
  matches "$code" '-ge "\\\$PIN_DONE_GRACE" \] && finished=1' || return 1
  matches "$code" 'expiry=\\\$\(\(now - 1\)\)/" "\\\$RECORD"'
}

# --- the idle slot sweep ------------------------------------------------------
#
# A slot with no clean marker refuses every job it is handed, and the started
# hook is the only thing that ever writes one back. That is fine while the two
# hooks always run in pairs, and it is a permanent outage when they do not: a
# job cancelled by fail-fast never reaches its completed hook, so the slot is
# left dirty and the NEXT job is failed at ~6 seconds -- faster than a healthy
# slot can claim work, so the condemned slot preferentially wins the queue and
# takes the rest of the run down with it. Twelve of IntegrateIT's twenty-four
# slots on 2026-08-23, and re-running the workflow made it worse.
#
# The sweep is what breaks that: the recovery stops costing a job.
has_slot_sweep() { # <file>
  local code
  code=$(code_of "$1")

  # installed, and FATAL: without the loop no slot is ever registered.
  matches "$code" 'install_slot_loop \|\| die' || return 1
  # one loop per slot, root, restarted by systemd, and NOT enabled: main()
  # starts each after the fence, the broker and the slot units exist.
  matches "$code" '^ExecStart=/opt/ci/job-hooks/slot-loop\.sh %i$' || return 1
  matches "$code" '^Restart=always$' || return 1
  ! matches "$code" 'systemctl enable[^|]*ci-slot-loop' || return 1
  matches "$code" 'systemctl start "ci-slot-loop@\$i\.service"' || return 1
  # the installed script parses before it replaces the old one
  matches "$code" 'bash -n "\$f\.tmp" \|\|' || return 1

  # A previous loop that died with its agent mid-job is never reset under.
  matches "$code" '^while agent_up; do sleep 5; done$' || return 1
  # The reset is bounded and the SAME reset the hooks call.
  matches "$code" 'timeout 900 /opt/ci/job-hooks/slot-reset\.sh completed "\$idx"' || return 1

  # THE GATE IS ASKED TWICE: before minting, and again after, because ci-drain
  # can go up while the runner is minted and the controller's roster read may
  # already have missed it. A gated runner is withdrawn, never started.
  counts "$code" 'if why=\$\(gate\); then' 2 || return 1
  matches "$code" 'delete_runner "\$id" "\$SLOT_REPO" \|\| log "slot \$idx: could not withdraw runner' || return 1

  # The ONE stop left: a runner whose marker was withdrawn while it waited is
  # deleted through the API first -- GitHub refuses with 422 while a job is
  # assigned -- and only a runner GitHub agreed is gone is ever stopped.
  # "Running a job" is a Runner.Worker in the agent UNIT's cgroup, never a name
  # match over the process table that a stray same-named process satisfies
  # (#1481, review L-2).
  matches "$code" '! job_running; then' || return 1
  matches "$code" 'cg=\$\(systemctl show -p ControlGroup --value "\$UNIT"' || return 1
  matches "$code" '\[ "\$c" = Runner\.Worker \] && return 0' || return 1
  ! matches "$code" "pgrep[^#]*Runner" || return 1
  matches "$code" 'if \[ "\$dirty" -ge 12 \] && withdraw_idle "\$id"; then' || return 1
  matches "$code" '\[ "\$withdrawn" -lt 14 \] \|\| systemctl stop "\$UNIT"' || return 1
  counts "$code" 'systemctl stop "\$UNIT"' 1 || return 1

  # After the agent exits: its runner deleted, and the slot reset before the next
  # -- unless it was withdrawn only to relabel (#1600) and its clean marker stands.
  matches "$code" '^  delete_runner "\$id" "\$SLOT_REPO" \|\| true$' || return 1
  matches "$code" '^  if \[ "\$relabel" = 1 \] && \[ -f "\$dir/clean" \]; then$'
}

# --- the host half of a cordon (#948) -----------------------------------------
#
# Cordoning deregisters a host's IDLE agents and GitHub answers 422 for the one
# executing a job. That 422 is the mid-job guarantee and it stays — but it does
# not take the agent out of the SCHEDULER. The refused slot is still registered,
# so the moment its job lands it is an eligible long-polling runner again, and
# on a saturated pool it just takes more work: `busy` never reads 0, RETIRE
# never fires, and the host stays pinned to a stale template. Because a cordoned
# host is exempt from `recycle_max_unavailable`, that one host then blocks the
# recycle of every other host in its pool. Measured 2026-09-19: new jobs at +31
# and +63 minutes, 18 runs queued.
#
# No GitHub call fixes it — the repository-scope runner API has no pause,
# disable or quiesce, runner groups are org-only, and label-stripping rests on
# actions/runner#4225. The fix is local and this script has shipped the
# primitive since #278: stop the unit. Every assertion below is a link in that
# chain, and every one of them fails SILENTLY — the cordon still logs, still
# deregisters, and the pool livelocks exactly as it did before.
has_host_cordon() { # <file>
  local code
  code=$(code_of "$1")

  # Read from the metadata server before EVERY registration, not from a file
  # written at boot: the controller sets both flags on a RUNNING instance.
  matches "$code" 'instance/attributes/\$1' || return 1
  matches "$code" 'c=\$\(attr ci-cordon\)' || return 1
  matches "$code" 'd=\$\(attr ci-drain\)' || return 1
  # Cordon is FAIL-OPEN: an unreachable metadata server does not take the whole
  # fleet out of service in one blip.
  matches "$code" '\[ "\$c" = 1 \] && \{ echo "the host is cordoned"; return 0; \}' || return 1
  # Drain is FAIL-CLOSED: the controller sets ci-drain and THEN reads the runner
  # list, so registering on a failed read slips a runner past that list.
  matches "$code" "'\\?'\\) echo \"ci-drain could not be read\"; return 0 ;;" || return 1
  matches "$code" '1\) echo "the host is draining"; return 0 ;;' || return 1
  # Nothing stops an agent for a cordon any more (#1481): the slot is simply not
  # registered again when its one job ends.
  ! matches "$code" 'the host is cordoned and this slot is idle' || return 1
  ! matches "$code" 'CORDONED=1'
}

# #278 — A SLOT THAT FAILS EVERY JOB IS STILL CAPACITY.
#
# The sweep above removes the largest source of condemned slots; it cannot
# remove the class. A reset that genuinely cannot finish — a container that will
# not die, a tag that will not drop, a `_work` the slot recreated under us —
# withholds the marker ON PURPOSE, and that slot then refuses every job it is
# handed, in about six seconds each. Six seconds is faster than a healthy slot
# can claim work, so the broken one preferentially WINS the queue.
#
# Three properties, and each is a separate way the fleet stayed blind: it has to
# be counted, it has to be taken out of service, and the gap it leaves has to
# reach a series someone can alert on.
has_slot_condemn() { # <file>
  local code
  code=$(code_of "$1")

  # COUNTED, in the root-owned directory that already holds the marker. A slot
  # that could write this could forge the claim that it is healthy, which is the
  # claim this exists to withdraw.
  matches "$code" 'burns="\\\$SLOT_STATE/\\\$idx/burns"' || return 1
  matches "$code" '^burn_add\(\) \{' || return 1
  # a non-numeric or absent file reads as zero rather than aborting the reset
  matches "$code" "'' \| \\*\\[!0-9\\]\\*\\) printf '0'" || return 1

  # CONSECUTIVE, not lifetime. A reset that earned the marker is the only
  # evidence that this slot can still be returned to the template state, so it
  # is the only thing that clears the count.
  matches "$code" 'rm -f -- "\\\$burns"' || return 1
  # both failure shapes are counted: a job failed on arrival, and a reset that
  # could not earn the marker
  counts "$code" '^ *burn_add$' 2 || return 1
  # …and 'started' clears nothing, or every job would erase the history at its
  # own start
  matches "$code" 'if \[ "\\\$stage" != started \]; then' || return 1

  # TAKEN OUT OF SERVICE. Not disabled and not deleted — the next tick tries the
  # reset again, so a slot whose obstruction clears recovers on its own.
  matches "$code" '^CONDEMN_MAX=3$' || return 1
  matches "$code" 'read -r burns <"\$dir/burns"' || return 1
  matches "$code" '^      if \[ "\$burns" -ge "\$CONDEMN_MAX" \]; then$' || return 1
  matches "$code" 'taking it out of service' || return 1
  matches "$code" 'putting it back into service' || return 1

  # The third property — saying so — is the controller's, because the fact is
  # already there: a stopped agent leaves the repository's runner list, and
  # host_facts() has always counted how many of a host's slots answer. It is
  # published as ci_slots_missing, and it is asserted in
  # controller-scope.selftest.sh, where the controller's own code is the subject
  # and the mutation harness can reach it.
}

# #250 shipped the PER-RESET half of #233: a tag survives a reset only with a
# registry digest or an id in the boot manifest. This is the periodic half. The
# manifest is written once, at boot, and a host that runs for days between
# reboots is otherwise trusting a fact established then and never revisited.
has_baked_image_audit() { # <file>
  local code
  code=$(code_of "$1")

  # Installed, armed, and NOT fatal. It is a detector over a control that already
  # runs at every job boundary, so a host that could not install it still has the
  # protection — refusing to serve over that would cost more than it buys.
  matches "$code" 'install_baked_image_audit \|\|$' || return 1
  ! matches "$code" 'install_baked_image_audit \|\| die' || return 1
  matches "$code" 'systemctl enable --now ci-baked-image-audit\.timer' || return 1
  matches "$code" '^OnUnitActiveSec=900$' || return 1

  # PERIODIC, and that is the whole point: nothing delivers "the store changed
  # under the manifest" as an event. The first run waits, because the boot-time
  # `docker load` only moves a manifest into place when it finishes.
  matches "$code" '^OnBootSec=300$' || return 1
  # A oneshot with no deadline blocks its own timer forever.
  matches "$code" '^TimeoutStartSec=180$' || return 1

  # THE FOUR FINDINGS. An id the store no longer has; the manifest's own
  # ownership; the root-owned namespace above it; and the daemon's data root.
  # `say`, not just the sentence: a finding computed and never emitted reads
  # exactly like a clean host, and it is one deleted word away at all times.
  matches "$code" 'say "slot \\\$idx: the manifest names \\\$id, which the store no longer has' || return 1
  matches "$code" 'not root:root:644' || return 1
  matches "$code" 'not root:root:755' || return 1
  # Owner and mode are checked SEPARATELY, and the mode is checked by bit rather
  # than by literal: dockerd chmods its own data root to 0710 on every start, so
  # an equality test against the mode install_slot wrote flags a healthy slot and
  # withdraws its clean marker. What must hold is that group and other carry
  # neither read nor write.
  matches "$code" 'not \\\$u:\\\$u -- another account owns' || return 1
  matches "$code" '0\\\$droot_mode & 066' || return 1

  # `stat` follows a symlink, so the link test comes FIRST or a slot-planted
  # link to a root-owned path reads as compliant.
  matches "$code" '\[ -L "\\\$manifest" \]' || return 1
  matches "$code" '\[ -L "\\\$droot" \]' || return 1

  # The failure policy is the reset's. A poisoning withdraws the marker; a
  # daemon that is merely absent logs and takes nothing.
  # Spelled with the `if`: the reset hook removes a marker too, so the bare
  # `rm` matches whether or not the audit still withdraws anything.
  matches "$code" 'if rm -f -- "\\\$marker"; then' || return 1
  matches "$code" 'clean marker withdrawn' || return 1
  matches "$code" 'no docker socket at \\\$sock -- the manifest.s ids were not checked' || return 1

  # Never `grep -q` on a pipeline whose status is the answer: -q exits on the
  # first match, the in-process writer dies of EPIPE, and pipefail reports a
  # pipeline that FOUND its id as one that did not.
  matches "$code" 'grep -cxF -- "\\\$id" >/dev/null' || return 1

  # A MISSING manifest is not a finding — most pools bake nothing, and the prune
  # reads an absent file as an empty one.
  matches "$code" 'elif \[ -f "\\\$manifest" \]' || return 1
}

# The slot-lifecycle log shipper (#1403). Without it the reset's verdicts reach
# the host's journal and nothing else, so a condemned slot or a fleet-wide
# fail-closed reset cannot be counted or alerted on. What it DOES is run in
# log-shipper.behaviour.sh; what is pinned here is what that suite cannot see:
# that the host installs and arms it, that its failure cannot take the host
# down, and that its match set is exactly the slot tools' own tags -- read from
# the `logger -t` calls that write them, so a new tool, or a renamed one, cannot
# silently fall out of the alert.
has_log_shipper() { # <file>
  local code ids tags t body tmp
  code=$(code_of "$1")

  matches "$code" 'install_log_shipper \|\|$' || return 1
  ! matches "$code" 'install_log_shipper \|\| die' || return 1
  matches "$code" 'systemctl enable --now ci-log-shipper\.timer' || return 1
  # A oneshot with no deadline blocks its own timer forever.
  matches "$code" '^TimeoutStartSec=120$' || return 1

  # Root only: _UID is stamped by journald from the socket's credentials, so a
  # job cannot forge a line the alert counts.
  matches "$code" '^matches\+=\(_UID=0\)$' || return 1
  # And the host-unit class (#1480): what PID 1 says (_PID=1) and what logind and
  # dbus say about themselves -- trusted fields only, never a unit's own output
  # (ci-runner@ and ci-dockerd@ carry job output), and its own log.
  matches "$code" '^matches\+=\(\+ _PID=1 \+ _SYSTEMD_UNIT=systemd-logind\.service _SYSTEMD_UNIT=dbus\.service\)$' || return 1
  matches "$code" '^UNIT_LOG_ID=ci-host-units$' || return 1
  # The journal is read through the match set and nothing else, oldest first,
  # into a FILE: a service starts with SIGPIPE ignored, so a `| head` reader
  # that stops early leaves journalctl failing or running into the deadline.
  matches "$code" '^timeout "\$JTIMEOUT" "\$JOURNALCTL" "\$\{opts\[@\]\}" "--lines=\+\$MAX" "\$\{matches\[@\]\}" >"\$batch" 2>"\$errf"$' || return 1
  matches "$code" '^IgnoreSIGPIPE=no$' || return 1
  # The host's token never goes in argv.
  matches "$code" "-K <\\(printf 'header = \"Authorization: Bearer %s\"\\\\n' \"\\\$token\"\\)" || return 1

  ids=$(printf '%s\n' "$code" | sed -n 's/^IDENTIFIERS=(\(.*\))$/\1/p')
  [ -n "$ids" ] || return 1
  tags=$(printf '%s\n' "$code" | grep -oE 'logger -t ci-(slot|pin)-[a-z]+' | sed 's/.* //' | sort -u)
  [ -n "$tags" ] || return 1
  for t in $tags; do case " $ids " in *" $t "*) ;; *) return 1 ;; esac; done
  for t in $ids; do case $'\n'"$tags"$'\n' in *$'\n'"$t"$'\n'*) ;; *) return 1 ;; esac; done

  # A quoted here-document, so the body is the file the host gets, byte for
  # byte. An empty extraction is a moved anchor, not a clean parse.
  body=$(awk '
    $0 == "  cat >/opt/ci/log-shipper.sh <<'"'"'EOF'"'"'" { on = 1; next }
    on && $0 == "EOF" { exit }
    on { print }
  ' "$1")
  [ -n "$body" ] || return 1
  tmp=$(mktemp)
  printf '%s\n' "$body" >"$tmp"
  bash -n "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
}

# The scripts this boot script WRITES are never run by anything here, so a
# syntax error in any of them survives every text predicate above and first
# appears on a live host as a slot that will not pin — or, worse, a sweeper that
# exits before it can hand one back. So they are extracted and parsed.
#
# `\$` in the heredoc is a runtime `$`; unescaping it is what turns the emitted
# text back into the file the host actually gets.
generated_scripts_parse() { # <file>
  local name body tmp rc=0
  for name in slot-reset pin-hold pin-sweep baked-image-audit seed-tool-cache; do
    body=$(awk -v n="$name" '
      $0 == "  cat >/opt/ci/job-hooks/" n ".sh <<EOF" { on = 1; next }
      on && $0 == "EOF" { exit }
      on { print }
    ' "$1" | sed 's/\\\$/$/g')
    # An empty extraction means the anchor moved, and an empty file parses
    # clean — which would report a missing check as a passing one.
    [ -n "$body" ] || { rc=1; continue; }
    tmp=$(mktemp)
    printf '%s\n' "$body" >"$tmp"
    bash -n "$tmp" >/dev/null 2>&1 || rc=1
    rm -f "$tmp"
  done
  # The slot loop is assembled from declare -f plus a QUOTED heredoc, so its
  # body is extracted verbatim (no unescaping) and parsed the same way.
  body=$(awk '
    /^install_slot_loop\(\) \{/ { f = 1 }
    f && $0 == "    cat <<'"'"'EOF'"'"'" { on = 1; next }
    on && $0 == "EOF" { exit }
    on { print }
  ' "$1")
  [ -n "$body" ] || rc=1
  tmp=$(mktemp)
  printf '%s\n' "$body" >"$tmp"
  bash -n "$tmp" >/dev/null 2>&1 || rc=1
  rm -f "$tmp"
  # pin-run-status is assembled the same way.
  body=$(awk '
    /^install_pin_run_status\(\) \{/ { f = 1 }
    f && $0 == "    cat <<'"'"'EOF'"'"'" { on = 1; next }
    on && $0 == "EOF" { exit }
    on { print }
  ' "$1")
  [ -n "$body" ] || rc=1
  tmp=$(mktemp)
  printf '%s\n' "$body" >"$tmp"
  bash -n "$tmp" >/dev/null 2>&1 || rc=1
  rm -f "$tmp"
  [ "$rc" = 0 ]
}

if has_pin_hold "$SCRIPT"; then
  ok
else
  bad "a workflow run cannot keep the host it landed on, or cannot give it back — an unpinnable host hands one pull request two of them and a database the second cannot reach, and a hold nobody ends leaves a host serving nobody until the controller retires it (adr-pr-host-affinity.md §3.1)"
fi

if has_slot_sweep "$SCRIPT"; then
  ok
else
  bad "a slot is registered without a reset since its last job, or something other than the slot loop stops an agent that may have accepted a job (#1481) — a slot left dirty by a job that never reached its completed hook is never reset — it refuses every job afterwards, fails each one in seconds, and therefore WINS the queue ahead of healthy slots, so re-running the workflow spreads the outage instead of clearing it (IntegrateIT, 12 of 24 slots, 2026-08-23)"
fi

if has_host_cordon "$SCRIPT"; then
  ok
else
  bad "a cordoned or draining host goes on registering its slots, or an unreadable ci-drain reads as not draining (#1481) — a cordoned host never empties — the slot GitHub refused to deregister (422) stays registered and keeps taking new work, so busy never reads 0, the host is never retired, and because a cordoned host is exempt from the recycle budget it blocks every other host in its pool from recycling too (#948, measured at 63 minutes with 18 runs queued)"
fi

if has_slot_condemn "$SCRIPT"; then
  ok
else
  bad "a slot that can never be returned to a clean state is left in the fleet — it fails every job it is handed in about six seconds, which is faster than a healthy slot can claim one, so it preferentially WINS queued work and nothing in the fleet says so (IntegrateIT#11107, four consecutive jobs on one slot)"
fi

if has_baked_image_audit "$SCRIPT"; then
  ok
else
  bad "nothing re-checks the baked-image manifest after boot — on a host that runs for days the prune in #250 is deciding which image tags may survive a reset from a claim made once, at boot, over a store that has changed since (issue #251)"
fi

if has_log_shipper "$SCRIPT"; then
  ok
else
  bad "the slot tools' journal lines do not reach Cloud Logging, or reach it from any uid — a condemned slot, or a reset failing closed on every host, is visible only from a shell on the VM and the condemned-slot alert never fires (#1403)"
fi

if generated_scripts_parse "$SCRIPT"; then
  ok
else
  bad "one of the scripts this boot script writes does not parse — every text check above still passes, and the failure first appears as a host that silently will not pin, or will not sweep"
fi

# --- a slot may not be advertised as capacity it cannot execute ---------------
#
# Registration is the claim "this slot can run a job", and for a long time the
# only thing behind it was that config.sh exited 0. On 2026-08-23 the Apigee
# pool came back from a recovery apply with eight agents ONLINE and every
# self-hosted job failing at actions/checkout with
# `'/opt/ci/slots/1/externals/node24/bin/node' ... No such file or directory`,
# across three hosts and every slot on them. Each of those jobs was CLAIMED and
# burned, so the pool turned every required check red faster than a healthy pool
# could have turned them green.
#
# The predicate is not a text match, because a text match cannot tell a check
# that works from one that always says yes. `slot_can_execute` is a pure
# function of a directory, so it is extracted and RUN against planted trees.
extract_fn() { # <file> <name>
  awk -v n="$2" '
    $0 ~ "^" n "\\(\\) \\{" { on = 1 }
    on { print }
    on && $0 == "}" { exit }
  ' "$1"
}

slot_can_execute_behaves() { # <file>
  local body root rc=0
  body=$(extract_fn "$1" slot_can_execute)
  # An empty extraction is a renamed or deleted function, and an empty body
  # would define nothing and fail every case — which reads as a passing gate for
  # the wrong reason. Refuse it explicitly.
  case "$body" in
    *'externals/node'*) : ;;
    *) return 1 ;;
  esac

  # Checked, because this script does not run under `set -e`: an unchecked
  # `mktemp -d` that fails leaves `root` EMPTY, and every fixture below then
  # builds itself at an absolute path -- `/good/externals/...`, `/next/...` --
  # on the real filesystem, and `rm -rf "$root"` at the end is `rm -rf ""`.
  # An `if`, not `A && B || C`: shellcheck SC2015 is right that the chain is not
  # if-then-else, and here the distinction would matter — `[ -d "$root" ]` is the
  # last condition, so a false one falls into the same branch as a failed mktemp
  # by accident rather than by design.
  root=$(mktemp -d)
  if [ -z "$root" ] || [ ! -d "$root" ]; then
    echo "FAIL slot_can_execute behaviour: could not create a temporary directory for the fixtures" >&2
    return 1
  fi

  # THE WHOLE RULE IS `-x`, SO A FILESYSTEM WITH NO EXECUTE BIT CANNOT TEST IT.
  # Every case below is built by `chmod +x` on a file, and on a Windows working
  # copy that chmod succeeds and changes nothing: the complete tree then fails
  # alongside the broken ones and the suite reports a defect in a check that is
  # fine. Rather than assert less, prove the fixture is buildable first and say
  # so plainly when it is not. CI runs this on Linux, which is where the
  # assertion has to hold.
  : >"$root/.probe"
  chmod +x "$root/.probe" 2>/dev/null
  if [ ! -x "$root/.probe" ]; then
    echo "SKIP: slot_can_execute behaviour — this filesystem does not carry an execute bit, so the fixtures cannot be built (runs in CI)" >&2
    rm -rf "$root"
    return 0
  fi

  # Under `bash -c` so a `return 1` inside the extracted function cannot end
  # this harness, and with `log` stubbed to nothing: the real one writes to
  # /var/log and is not what is under test.
  probe() { # <dir> [<template>] -> exit status of slot_can_execute
    bash -c 'log() { :; }
'"$body"'
slot_can_execute "$1" "$2"' _ "$1" "${2:-}" >/dev/null 2>&1
  }

  # A complete tree, exactly as the golden image unpacks it.
  mkdir -p "$root/good/externals/node24/bin"
  : >"$root/good/run.sh";    chmod +x "$root/good/run.sh"
  : >"$root/good/config.sh"; chmod +x "$root/good/config.sh"
  : >"$root/good/externals/node24/bin/node"
  chmod +x "$root/good/externals/node24/bin/node"
  probe "$root/good" || rc=1

  # The same tree with the runtime's major version bumped. This must still
  # pass: the bundled node moves with the agent version the image pins, and a
  # check that named node24 would go quiet — passing on the absence it exists to
  # catch — the first time that happens.
  cp -a "$root/good" "$root/next"
  mv "$root/next/externals/node24" "$root/next/externals/node26"
  probe "$root/next" || rc=1

  # The 2026-08-23 tree: externals never unpacked.
  cp -a "$root/good" "$root/nonode"
  rm -rf "$root/nonode/externals"
  probe "$root/nonode" && rc=1

  # Present but not executable — a copy that lost the mode bits looks complete
  # to `-e` and cannot start a process.
  cp -a "$root/good" "$root/noexec"
  chmod -x "$root/noexec/externals/node24/bin/node"
  probe "$root/noexec" && rc=1

  # TWO runtimes, both usable. The agent ships more than one major at a time and
  # a tree carrying all of them is the ordinary case, not an anomaly.
  cp -a "$root/good" "$root/two"
  cp -a "$root/two/externals/node24" "$root/two/externals/node20"
  probe "$root/two" || rc=1

  # Two runtimes, ONE of them half-unpacked — and this is the case an "any one
  # node will do" rule passes. An action names the runtime it wants in its own
  # action.yml and the agent launches that exact path; it cannot fall back to a
  # different major because one happens to be present. So this tree burns every
  # job that uses `actions/checkout` while looking complete to the older check.
  cp -a "$root/two" "$root/partial"
  rm -rf "$root/partial/externals/node24/bin"
  probe "$root/partial" && rc=1

  # The same shape one level down: the directory and its bin/ are there, the
  # binary is not. Separate from the case above because the deeper glob
  # `externals/node*/bin/node` does not match this path either, so a loop written
  # over that glob sees one runtime fewer and passes — which is exactly the
  # reading the rule iterates over the DIRECTORIES to avoid.
  cp -a "$root/two" "$root/partial2"
  rm -f "$root/partial2/externals/node24/bin/node"
  probe "$root/partial2" && rc=1

  # A runtime that was never written AT ALL. This is the case the copy alone
  # cannot answer: `$root/onlynode20` ships one runtime and that runtime works,
  # so "every runtime this tree ships is usable" is TRUE of it — and every action
  # that names node24 still fails. Judged against the pristine tree it was copied
  # from, which is what `cp -a` read, so the missing directory is a missing
  # member rather than an absence nobody expected.
  cp -a "$root/two" "$root/onlynode20"
  rm -rf "$root/onlynode20/externals/node24"
  probe "$root/onlynode20" || rc=1              # no template: nothing says node24 was due
  probe "$root/onlynode20" "$root/two" && rc=1  # against the template: caught
  # And the copy is not required to be a subset — a tree that grew a runtime the
  # template lacks is still fine, as long as the one it grew works.
  probe "$root/two" "$root/onlynode20" || rc=1

  # `-x` is true of a DIRECTORY, so a corrupted unpack that left run.sh as one
  # would pass a check written with `-x` alone and fail at exec time — in the
  # unreadable way this whole gate exists to move earlier.
  cp -a "$root/good" "$root/rundir"
  rm -f "$root/rundir/run.sh"
  mkdir -p "$root/rundir/run.sh"
  probe "$root/rundir" && rc=1

  cp -a "$root/good" "$root/nodedir"
  rm -f "$root/nodedir/externals/node24/bin/node"
  mkdir -p "$root/nodedir/externals/node24/bin/node"
  probe "$root/nodedir" && rc=1

  # A half-finished copy of the agent itself.
  cp -a "$root/good" "$root/norun"
  rm -f "$root/norun/run.sh"
  probe "$root/norun" && rc=1

  # NOT a half-finished copy any more: a just-in-time runner starts from
  # `run.sh --jitconfig` and never calls config.sh (#1481), so a gate that
  # demanded it would refuse a slot that can run every job.
  cp -a "$root/good" "$root/noconf"
  rm -f "$root/noconf/config.sh"
  probe "$root/noconf" || rc=1

  # Nothing there at all.
  probe "$root/absent" && rc=1

  rm -rf "$root"
  [ "$rc" = 0 ]
}

# Running correctly is worth nothing if nobody calls it, or if it is called
# after the token has been spent and GitHub already told this slot is capacity.
# Both halves are structural, and both name the order.
registration_is_gated() { # <file>
  local code
  code=$(joined_code_of "$1")
  # Called with the PRISTINE tree as well as the copy: the copy alone cannot say
  # that a runtime is missing, only that the ones present work.
  matches "$code" 'slot_can_execute "\$dir" "\$RUNNER_HOME"[[:space:]]*\|\|' || return 1
  # The copy that fills that directory is checked too: a `cp -a` that runs out
  # of disk half way leaves a workspace that looks present and cannot run.
  matches "$code" 'cp -a "\$RUNNER_HOME/\." "\$dir/"[[:space:]]*\|\|' || return 1
  # And the workspace the agent launches every job in. A `_work` replaced by a
  # symlink is refused rather than healed; anything else is created, so this
  # gate does not depend on whether the pinned agent version materialises
  # `--work` at configure time.
  matches "$code" '\[ -L "\$dir/_work" \]' || return 1
  matches "$code" 'mkdir -p "\$dir/_work"' || return 1
  # ...and the mode of it, asked as the SLOT USER. `mkdir -p` returns 0 for a
  # directory that is already there whatever its mode and root's `-d` is true
  # through a mode 000 one, so without this the pair reports a workspace the job
  # user cannot enter as created and healthy.
  matches "$code" 'slot_can_enter "\$u" "\$dir/_work"' || return 1
  # Safe on every boot: agent units are never enabled and the slot loops start
  # at the end of main(), so no reset can be holding `_work` at this moment.
  ! matches "$code" 'systemctl enable[^|]*ci-runner@' || return 1
  # The mode is restored where the name cannot be swapped — inside slot-reset.sh,
  # which holds `_work` in a root-owned directory — and NOT by a root chmod on a
  # path the slot owns. Both halves are asserted, because dropping the repair
  # without adding the restore would leave the mode 000 workspace unfixed.
  # (Matched without the `\$work` argument: the reset lives in a heredoc, so the
  # literal text carries a backslash, and `\\` inside a single-quoted pattern
  # trips shellcheck SC1003. The message below is unique to that one call and
  # pins it just as well.)
  matches "$code" 'chmod 0755' || return 1
  matches "$code" 'could not restore the mode of' || return 1
  # A refused slot gets no unit and no loop: only the slots install_slot passed
  # are started, and the loop is the only thing that ever registers a slot.
  matches "$code" 'if install_slot "\$i"; then ready="\$ready \$i"' || return 1
  matches "$code" '^  for i in \$ready; do$' || return 1
  # EVERY gate must sit BEFORE the agent unit is written, or a slot nobody
  # asked about has a unit its loop can start.
  local n_gate n_work n_config
  n_gate=$(grep -n 'slot_can_execute "\$dir"' "$1" | head -1 | cut -d: -f1)
  n_work=$(grep -n '\[ -L "\$dir/_work" \]' "$1" | head -1 | cut -d: -f1)
  n_config=$(grep -n 'cat >"/etc/systemd/system/ci-runner@\$idx\.service"' "$1" | head -1 | cut -d: -f1)
  [ -n "$n_gate" ] && [ -n "$n_work" ] && [ -n "$n_config" ] &&
    [ "$n_gate" -lt "$n_config" ] && [ "$n_work" -lt "$n_config" ]
}

if slot_can_execute_behaves "$SCRIPT"; then
  ok
else
  bad "the slot-executability check does not actually judge a workspace — it passes a tree with no externals, or fails a complete one, so registration goes on advertising slots that fail every job at their first step (issue #282)"
fi

if registration_is_gated "$SCRIPT"; then
  ok
else
  bad "a slot registers with GitHub without anything asserting it can start a process — the Apigee pool showed eight agents online while every job failed at actions/checkout, which is worse than the outage it replaced because queued runs are honest and red required checks are not (issue #282)"
fi

# --- the remote build cache, whose every failure is silent --------------------
#
# This layer has no loud failure mode at all. A slot pointed at a dead server, a
# slot pointed at its own loopback where nothing listens, a server reachable
# from off the host, a token published before the server answered — each of them
# produces builds that run, pass, and are slower than they should be, which is
# how the one hand-wired build cache in this fleet stayed cold for weeks under
# green runs.
#
# Four properties, and one of them is a security property rather than a speed
# one: the port must be REJECTed on the primary interface, because the server
# reads one repository's build artifacts out of a bucket nothing off this host
# is entitled to read.
has_turbo_cache() { # <file>
  local code joined
  code=$(code_of "$1")
  joined=$(joined_code_of "$1")

  # 1. The slot is told about the cache only when the server ANSWERED. The
  #    token is published inside the readiness loop for exactly this reason, and
  #    install_slot's guard is what turns "the server did not come up" into "no
  #    cache" rather than a connection refused per task.
  matches "$code" 'TURBO_TOKEN="\$tok"' || return 1
  matches "$code" 'if \[ -n "\$TURBO_TOKEN" \]; then' || return 1
  matches "$code" '/v8/artifacts/status' || return 1

  # 2. The slot's own loopback is not where the server is. Every slot has its
  #    own network namespace, so TURBO_API must name the slot's GATEWAY — the
  #    same wrinkle that makes the credential broker unreachable on 127.0.0.1.
  matches "$joined" 'Environment=TURBO_API=http://%s:%s' || return 1
  matches "$joined" 'TURBO_API=.*slot_gw_ip' || return 1

  # 3. The variables reach the unit. Computed and never interpolated is a whole
  #    layer that silently does nothing.
  matches "$code" '^\$TURBO_ENV$' || return 1

  # 3b. The run overlay's three settings reach the SERVER's unit, each from its
  #     own metadata key. One lost is an overlay that is silently read-only.
  matches "$code" '^Environment=CI_TURBO_RUN_PREFIX=\$TURBO_RUN_PREFIX$' || return 1
  matches "$code" '^Environment=CI_TURBO_RUN_AUDIENCE=\$TURBO_RUN_AUDIENCE$' || return 1
  matches "$code" '^Environment=CI_TURBO_RUN_REPOSITORY=\$TURBO_RUN_REPOSITORY$' || return 1
  matches "$code" '^Environment=CI_TURBO_RUN_EVENTS=\$TURBO_RUN_EVENTS$' || return 1
  matches "$code" 'TURBO_RUN_PREFIX=\$\(md "instance/attributes/ci-turbo-run-prefix"\)' || return 1

  # 4. Nothing off this host reaches it.
  matches "$joined" 'INPUT 1 -i "\$ifc" -p tcp --dport "\$TURBO_PORT" -j REJECT' || return 1

  # 5. It never takes the host down. A build cache that refuses to register
  #    agents has turned a speed layer into an outage.
  ! matches "$joined" 'start_turbo_cache \|\| die'
}

if has_turbo_cache "$SCRIPT"; then
  ok
else
  bad "the remote build cache is mis-wired — a slot pointed at a dead or unreachable server, a cache the network can reach, or a boot that dies over it; every one of those presents as builds that pass and are slow, which is the failure this layer exists to end"
fi

# PR PRIORITY (#1533). The lower slots of a host answer to `background`, the
# top ones do not, and push/schedule runs ask for `background` -- so push work
# can only ever fill the lower slots and a pull-request job finds a top slot
# free. Both ways of breaking it are SILENT: `background` on every slot hands
# the whole host back to push runs (PR jobs wait again, measured 164s on
# 2026-10-10), and `background` on no slot leaves every push job queued against
# a label nothing carries until GitHub cancels it a day later.
#
# So `slot_labels` is extracted and RUN for every slot of a host, not matched.
slot_labels_behaves() { # <file>
  local body code got
  body=$(extract_fn "$1" slot_labels)
  # An empty extraction defines nothing and fails every case below, which would
  # read as a passing mutation for the wrong reason. Refuse it explicitly.
  case "$body" in
    *BACKGROUND_SLOTS*) : ;;
    *) return 1 ;;
  esac
  # A 4-slot host with one interactive slot: slots 1-3 background, slot 4 not.
  # shellcheck disable=SC2034  # LABELS and BACKGROUND_SLOTS are read by the eval'd body
  got=$(
    LABELS="self-hosted,pool,host-x"
    BACKGROUND_SLOTS=3
    eval "$body"
    for i in 1 2 3 4; do printf '%s|' "$(slot_labels "$i")"; done
  )
  [ "$got" = "self-hosted,pool,host-x,background|self-hosted,pool,host-x,background|self-hosted,pool,host-x,background|self-hosted,pool,host-x|" ] || return 1
  # A one-slot host (interactive 0): its only slot must still take push work.
  # shellcheck disable=SC2034
  got=$(LABELS="self-hosted,pool"; BACKGROUND_SLOTS=1; eval "$body"; slot_labels 1)
  [ "$got" = "self-hosted,pool,background" ] || return 1
  # `ci-unheld` (#1600) only when the loop says the host is admissible, on a
  # background slot and an interactive one alike, and never by default.
  # shellcheck disable=SC2034
  got=$(
    LABELS="self-hosted,pool,host-x"
    BACKGROUND_SLOTS=1
    eval "$body"
    printf '%s|%s|%s|%s' "$(slot_labels 1 1)" "$(slot_labels 2 1)" "$(slot_labels 2 0)" "$(slot_labels 2)"
  )
  [ "$got" = "self-hosted,pool,host-x,background,ci-unheld|self-hosted,pool,host-x,ci-unheld|self-hosted,pool,host-x|self-hosted,pool,host-x" ] || return 1

  code=$(code_of "$1")
  # the split comes from the module, not a literal on the host
  matches "$code" '^INTERACTIVE_SLOTS=\$\(md "instance/attributes/ci-interactive-slots"\)$' || return 1
  matches "$code" '^BACKGROUND_SLOTS=\$\(\(10#\$SLOTS - 10#\$INTERACTIVE_SLOTS\)\)$' || return 1
  # and a value that leaves no background slot is refused, not run
  matches "$code" '\[ "\$INTERACTIVE_SLOTS" -lt "\$SLOTS" \]' || return 1
  matches "$code" '\|\| die "ci-interactive-slots \(' || return 1
  # every slot registers ITS list, never the pool's
  matches "$code" '^  all="self-hosted,Linux,X64,\$\(slot_labels "\$1" "\$\{2:-0\}"\)"$' || return 1
  matches "$code" 'labels=\$\(jit_labels_json "\$idx" "\$\{3:-0\}"\) \|\| return 1' || return 1
  ! matches "$code" '--labels "\$LABELS"' || return 1
  # and the anchor can size a background fan-out from it
  matches "$code" '^Environment=CI_HOST_BACKGROUND_SLOTS=\$BACKGROUND_SLOTS$'
}

if slot_labels_behaves "$SCRIPT"; then
  ok
else
  bad "the background label is not on exactly the lower slots of a host -- on every slot, push runs take the slots pull-request jobs wait for; on none, push jobs queue against a label nothing carries"
fi

# RESERVATION-AWARE PLACEMENT (#1600). A slot carries `ci-unheld` while its host
# would admit a NEW run's hold, and a reservation-aware anchor asks for it. The
# predicate must be the exact mirror of ci-pin-hold's admission: advertising a
# host admission then refuses is the very collision the label exists to remove
# (`foreign_live`), and hiding one admission would grant starves the anchor.
#
# So `host_admissible` is extracted and RUN against every record shape
# ci-pin-hold distinguishes, and the slot loop is pinned to mint with its answer
# and to withdraw an idle runner whose answer went stale.
host_admissible_behaves() { # <file>
  local body code root boot=b1 now=1000
  body=$(extract_fn "$1" host_admissible)
  case "$body" in
    *expiry*) : ;;
    *) return 1 ;;
  esac
  root=$(mktemp -d) || return 1
  [ -d "$root" ] || return 1
  rec() { # <file> <run> <expiry> <reserve> <boot>
    printf 'run=%s\nslot=2\nttl=600\nexpiry=%s\nreserve=%s\nboot=%s\n' "$2" "$3" "$4" "$5" >"$1"
  }
  # want <0|1> <record-file> -- 0 admissible, 1 not
  want() {
    local rc
    ( eval "$body"; host_admissible "$2" "$now" "$boot" ); rc=$?
    [ "$rc" = "$1" ]
  }
  local ok_all=0
  want 0 "$root/absent"                                 || ok_all=1   # no hold at all
  rec "$root/live" r1 2000 0 "$boot";  want 1 "$root/live"     || ok_all=1   # foreign live pin
  rec "$root/liver" r1 2000 1 "$boot"; want 1 "$root/liver"    || ok_all=1   # foreign live reservation
  rec "$root/exp" r1 900 0 "$boot";    want 0 "$root/exp"      || ok_all=1   # expired pin: free
  rec "$root/expr" r1 900 1 "$boot";   want 1 "$root/expr"     || ok_all=1   # expired, unswept reservation: NOT free
  rec "$root/edge" r1 1000 0 "$boot";  want 0 "$root/edge"     || ok_all=1   # expiry == now is expired (admission uses -gt)
  rec "$root/old" r1 2000 1 b0;        want 0 "$root/old"      || ok_all=1   # earlier boot: admission reads it as absent
  printf 'garbage\n' >"$root/bad";      want 0 "$root/bad"      || ok_all=1   # unparseable: admission reads it as absent
  printf 'run=r1\nslot=2\nexpiry=2000\nreserve=1\nboot=%s\n' "$boot" >"$root/nottl"
  want 0 "$root/nottl"                                  || ok_all=1   # no ttl: admission's parse refuses it, so absent (#1605)
  rm -rf -- "$root"
  [ "$ok_all" = 0 ] || return 1

  code=$(code_of "$1")
  # the loop asks the predicate about THE record ci-pin-hold writes, this boot
  matches "$code" 'host_admissible "\$PIN_DIR/host" "\$\(date \+%s\)" "\$\(cat /proc/sys/kernel/random/boot_id' || return 1
  # the predicate is shipped into the loop
  matches "$code" 'jit_labels_json mint_jit delete_runner host_admissible$' || return 1
  # every mint carries the answer
  matches "$code" '^  unheld=\$\(unheld_now\)$' || return 1
  matches "$code" '^  if ! mint_jit "\$idx" "\$ENVFILE" "\$unheld" "\$SLOT_REPO"; then$' || return 1
  # a stale answer on an idle runner is withdrawn, never one with a job
  matches "$code" 'if \[ "\$\(unheld_now\)" != "\$unheld" \] && ! job_running && withdraw_idle "\$id"; then' || return 1
  # a relabel skips the reset only while the clean marker stands
  matches "$code" 'if \[ "\$relabel" = 1 \] && \[ -f "\$dir/clean" \]; then' || return 1
  return 0
}

# A FAILING WITHDRAW IS NOT RETRIED EVERY 5 SECONDS (#1605). Both idle-runner
# withdraw paths poll every 5s, and each delete reads the App key and mints a
# token; with GitHub degraded or answering 403, every idle slot of the fleet
# would do that twelve times a minute. withdraw_idle is extracted and RUN with a
# stubbed clock and delete: a failure blocks further attempts for 60s, and only
# for 60s.
withdraw_backs_off() { # <file>
  local body code
  body=$(extract_fn "$1" withdraw_idle)
  case "$body" in
    *retry_at*) : ;;
    *) return 1 ;;
  esac
  (
    eval "$body"
    # shellcheck disable=SC2034  # retry_at and SLOT_REPO are read by the eval'd body
    t=1000 calls=0 answer=1 retry_at=0 SLOT_REPO=slot-repo
    # shellcheck disable=SC2317,SC2329  # the stubs are called by the eval'd body
    date() { echo "$t"; }
    # shellcheck disable=SC2317,SC2329  # called by the eval'd withdraw_idle
    delete_runner() { calls=$((calls + 1)); return "$answer"; }
    # shellcheck disable=SC2317,SC2329  # no rate-limit pause in this test (#1672)
    rate_limit_left() { printf 0; }
    withdraw_idle 7 && exit 1                        # GitHub refuses
    [ "$calls" = 1 ] || exit 1
    t=1030; withdraw_idle 7 && exit 1                # inside the minute: no call
    [ "$calls" = 1 ] || exit 1
    t=1059; withdraw_idle 7 && exit 1
    [ "$calls" = 1 ] || exit 1
    t=1060; answer=0; withdraw_idle 7 || exit 1      # a minute on: tried, and it works
    [ "$calls" = 2 ] || exit 1
    t=1061; withdraw_idle 7 || exit 1                # a success arms no back-off
    [ "$calls" = 3 ] || exit 1
  ) || return 1
  code=$(code_of "$1")
  # shipped in the loop's own script, and armed afresh for each runner
  matches "$code" '^withdraw_idle\(\) \{ # <id>$' || return 1
  # ... immediately before the wait for THIS runner, so no runner inherits the
  # previous one's back-off
  printf '%s\n' "$code" | grep -A1 -E '^  retry_at=0$' | grep -qE '^  while agent_up; do$' || return 1
  # neither idle withdraw path calls the delete directly
  matches "$code" 'if \[ "\$dirty" -ge 12 \] && withdraw_idle "\$id"; then' || return 1
  matches "$code" '! job_running && withdraw_idle "\$id"; then' || return 1
  return 0
}

if withdraw_backs_off "$SCRIPT"; then
  ok
else
  bad "an idle runner's failing withdraw is retried every 5s -- with GitHub degraded every idle slot reads the App key and mints a token twelve times a minute (#1605)"
fi
if host_admissible_behaves "$SCRIPT"; then
  ok
else
  bad "ci-unheld does not mirror ci-pin-hold's admission, or the slot loop does not keep it current -- a reservation-aware anchor lands on a host another run holds (#1600)"
fi

# Ubuntu's unattended upgrades, off before any slot unit starts (#1480). Left
# on, apt-daily-upgrade fired ~28 minutes after boot and its package postinst
# restarts took every ci-runner@N and ci-dockerd@N down mid-job — and the agents
# could not come back, their one-shot env files already consumed. Nothing about
# it is visible at boot, so it is pinned here: the step is RUN against a stubbed
# systemctl, on a full image, a minimal one, a second boot, and a boot that
# lands while an upgrade is still in flight.
apt_auto_upgrades_off_behaves() { # <file>
  local body vars code t rc=0 want
  body="$(extract_fn "$1" dpkg_busy)
$(extract_fn "$1" disable_apt_auto_upgrades)"
  vars=$(grep -E '^APT_AUTO_(TIMERS|SERVICES)=' "$1")
  case "$body" in *'systemctl mask'*) : ;; *) return 1 ;; esac
  # the real unit list, every unit the issue names
  for want in apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service unattended-upgrades.service packagekit.service; do
    matches "$vars" "[\" ]${want}[\" ]" || return 1
  done
  t=$(mktemp -d)
  if [ -z "$t" ] || [ ! -d "$t" ]; then return 1; fi
  body=${body//\/var\/log\/ci-host.log/$t/host.log}

  # run <present units> <busy polls> <wait budget> -> exit status; leaves
  # $t/calls (every systemctl call), $t/log, $t/apt/no-auto
  run() {
    # a poll cap in the stub, so an unbounded wait ends the case instead of the suite
    : >"$t/calls"; : >"$t/log"; : >"$t/polls"; printf '%s' "$2" >"$t/busy"
    bash -c "$vars"'
APT_NO_AUTO_CONF="$T/apt/no-auto"; DPKG_LOCK_WAIT_SECONDS=$3
log() { printf "%s\n" "$*" >>"$T/log"; }
sleep() { :; }
fuser() { return 1; }
systemctl() {
  printf "%s\n" "$*" >>"$T/calls"
  case "$1" in
    show) case " $PRESENT " in *" $5 "*) if grep -qx "$5" "$T/masked" 2>/dev/null; then echo masked; else echo loaded; fi ;; *) echo not-found ;; esac ;;
    is-active) echo . >>"$T/polls"; [ "$(wc -l <"$T/polls")" -gt 200 ] && return 1; n=$(cat "$T/busy"); [ "$n" = forever ] && return 0; [ "$n" -gt 0 ] || return 1; echo $((n - 1)) >"$T/busy"; return 0 ;;
    mask) echo "$2" >>"$T/masked" ;;
  esac
  return 0
}
'"$body"'
disable_apt_auto_upgrades' _ "$1" "$2" "$3"
  }
  export T="$t"
  local all="apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service unattended-upgrades.service packagekit.service"
  local conf=$'APT::Periodic::Update-Package-Lists "0";\nAPT::Periodic::Unattended-Upgrade "0";'

  # 1. A stock image without packagekit: five units masked, one absent, apt's
  #    periodic config zeroed, and the boot not refused.
  rm -f "$t/masked"
  PRESENT="${all% packagekit.service}" run x 0 600 || rc=1
  [ "$(grep -c '^mask ' "$t/calls")" -eq 5 ] || rc=1
  matches "$(cat "$t/calls")" '^mask packagekit\.service$' && rc=1
  [ "$(cat "$t/apt/no-auto" 2>/dev/null)" = "$conf" ] || rc=1
  matches "$(cat "$t/log")" 'apt auto-upgrades off .*masked apt-daily\.timer apt-daily-upgrade\.timer apt-daily\.service apt-daily-upgrade\.service unattended-upgrades\.service; absent packagekit\.service$' || rc=1
  # 2. The same host booting again: idempotent, still zero, still no warning.
  PRESENT="${all% packagekit.service}" run x 0 600 || rc=1
  [ "$(cat "$t/apt/no-auto" 2>/dev/null)" = "$conf" ] || rc=1
  matches "$(cat "$t/log")" 'WARNING' && rc=1
  # 3. A minimal image with none of them: nothing to mask, and still no failure.
  rm -f "$t/masked"
  PRESENT="" run x 0 600 || rc=1
  matches "$(cat "$t/calls")" '^(mask|stop) ' && rc=1
  [ "$(cat "$t/apt/no-auto" 2>/dev/null)" = "$conf" ] || rc=1
  # 4. An upgrade in flight at boot: the timers go first, the run is waited out,
  #    and only then is any apt service stopped — never a dpkg killed mid-run.
  rm -f "$t/masked"
  PRESENT="$all" run x 3 600 || rc=1
  code=$(grep -nE '^(mask apt-daily-upgrade\.timer|is-active|stop apt-daily\.service)' "$t/calls" | cut -d: -f2- | uniq | tr '\n' '|')
  [ "$code" = "mask apt-daily-upgrade.timer|is-active --quiet apt-daily.service apt-daily-upgrade.service|stop apt-daily.service|" ] || rc=1
  matches "$(cat "$t/log")" '^waited [0-9]+s for an in-flight apt/dpkg run' || rc=1
  # 5. One that never finishes: the wait is bounded, the boot goes on, and the
  #    units are still masked.
  rm -f "$t/masked"
  PRESENT="$all" run x forever 10 || rc=1
  matches "$(cat "$t/log")" 'WARNING: an apt/dpkg run was still in flight after 10s' || rc=1
  [ "$(grep -c '^mask ' "$t/calls")" -eq 6 ] || rc=1
  unset T
  rm -rf "$t"

  code=$(code_of "$1")
  # called, unconditionally, before the first slot daemon or agent can start
  matches "$code" '^  disable_apt_auto_upgrades$' || return 1
  [ "$(grep -n '^  disable_apt_auto_upgrades$' "$1" | cut -d: -f1)" -lt "$(grep -n '^  normalize_host_resolver' "$1" | cut -d: -f1)" ] || return 1
  return "$rc"
}

if apt_auto_upgrades_off_behaves "$SCRIPT"; then
  ok
else
  bad "Ubuntu's unattended upgrades are not reliably off before any slot starts -- apt-daily-upgrade restarts every ci-runner@N and ci-dockerd@N mid-job ~28 minutes after boot, and the agents cannot come back (#1480)"
fi

# --- mutation cases: prove the checks above can actually fail -----------------
if has_slot_share "$SCRIPT"; then
  ok
else
  bad "a slot does not publish its share of the host, so a job sizing itself from nproc sizes for the whole machine and oversubscribes it K-fold - slow jobs and expiring per-test timeouts that a re-run appears to fix"
fi

mutate() { # <description> <sed-program> <predicate> — predicate must go false
  local desc="$1" prog="$2" pred="$3" tmp
  tmp=$(mktemp)
  if ! sed "$prog" "$SCRIPT" >"$tmp"; then
    # A sed program that does not parse writes an EMPTY file, every predicate
    # fails on it, and the mutation read as detected while testing nothing.
    bad "mutation's sed program failed: $desc"
  elif cmp -s "$SCRIPT" "$tmp"; then
    # The sed program matched nothing, so the predicate was handed the REAL file
    # and passing proves nothing. Left undetected this reads as a live mutation
    # for as long as the anchor stays stale.
    bad "mutation did not apply (stale anchor): $desc"
  elif "$pred" "$tmp"; then
    bad "mutation not detected: $desc"
  else
    ok
  fi
  rm -f "$tmp"
}

mutate "disableUpdate no longer set"  's/for want in ("disableUpdate", "ephemeral"):/for want in ("ephemeral",):/' has_disableupdate
mutate "the rewrite sets nothing"     's/want)\] = True$/want)] = False/'               has_disableupdate
mutate "rewritten entry not stored"   's/^cfg\[key\] = /cfg_unused = /'                 has_disableupdate
mutate "the API's config passed through" 's/base64.b64encode(json.dumps(cfg).encode()).decode()/r["encoded_jit_config"]/' has_disableupdate
mutate "fence address dropped"     's/169\.254\.169\.254/127.0.0.1/g'             has_metadata_fence
mutate "containers unfenced"       's/DOCKER-USER/OUTPUT/g'                       has_metadata_fence
mutate "fence no longer fatal"     's/fence_metadata || die/fence_metadata || log/' has_metadata_fence
mutate "slot users unfenced"       's/fence_uid "\$(slot_user/fence_uid "runner" #(slot_user/'  has_metadata_fence
mutate "agent back on the shared daemon" 's|^Environment=DOCKER_HOST=unix:///run/\$u/docker.sock$|Environment=DOCKER_HOST=unix:///var/run/docker.sock|' has_slot_isolation
mutate "shared daemon left running" 's/systemctl mask --now docker.service docker.socket/systemctl stop docker.service/' has_slot_isolation
mutate "slots share one account"   's/^User=\$u$/User=runner/'                     has_slot_isolation
mutate "agent runs something else" 's@^ExecStart=\$dir/run\.sh$@ExecStart=/bin/true@' has_slot_isolation
mutate "agent starts without its daemon" 's/start_slot_dockerd "\$idx" || return 1/start_slot_dockerd "$idx" || true/' has_slot_isolation
mutate "mask failure ignored"      's/|| die "could not mask the rootful Docker daemon.*/|| true/'  has_slot_isolation
mutate "agent survives a crashed daemon" 's/^BindsTo=ci-dockerd@/#BindsTo=ci-dockerd@/'             has_slot_isolation
mutate "slot homes left world-readable"  's/chmod 0750 "\/home\/\$u"/chmod 0755 "\/home\/$u"/'      has_slot_isolation
mutate "DNS fenced with the token path"  's/dport 53 -m owner/dport 80 -m owner/'                    has_container_runtime
mutate "slot no longer lingers"          's/loginctl enable-linger/# loginctl enable-linger/'          has_container_runtime
mutate "daemon left on the system bus"   's|DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/\$uid/bus|DBUS_SESSION_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket|' has_container_runtime
mutate "probe back to daemon-only"       's/slot_runtime_usable "\$idx" "\$u" || return 1/: /'         has_container_runtime
mutate "DNS probe runs outside the netns" 's/ip netns exec "\$ns" getent ahostsv4/getent ahostsv4/'      has_container_runtime
mutate "lingering slot not recorded"     's/: >"\$SLOT_STATE\/\$idx\/lingers"/:/'                       has_container_runtime
mutate "reset no longer revives the manager" 's/^  ensure_user_manager || rc=1$/  :/'                     has_container_runtime
mutate "a dead manager is left dead"     's/systemctl start "user@\\\$uid\.service"/true/'              has_container_runtime
mutate "revived over the job's runtime dir" 's/systemctl stop "user-runtime-dir@\\\$uid\.service"/true/' has_container_runtime
mutate "revived manager's units left running" 's/^  stop_user_units "\\\$uid" || return 1$/  :/'      has_container_runtime
mutate "boot probe trusts the bus alone" 's/! -d "\/sys\/fs\/cgroup\/user\.slice/-z "\/sys\/fs\/cgroup\/user.slice/' has_container_runtime
mutate "resolver left as the stub symlink" 's|mv -f /etc/resolv.conf.ci-new /etc/resolv.conf|rm -f /etc/resolv.conf.ci-new|'   has_host_resolver
mutate "resolver pinning made non-fatal"   's|^  normalize_host_resolver \\$|  normalize_host_resolver \|\| true \\|'          has_host_resolver
mutate "probe back to a name in /etc/hosts" 's|^DNS_PROBE_NAME=.*|DNS_PROBE_NAME="metadata.google.internal"|'                  has_host_resolver
mutate "daemon mount-namespace probe removed" 's|nsenter -t "$dpid" -m -n -- getent ahostsv4|nsenter --net="/run/netns/$ns" getent ahostsv4|' has_host_resolver
mutate "slots share /tmp again"          's/^PrivateTmp=yes$/PrivateTmp=no/'                           has_slot_tmp_isolation
mutate "only the daemon gets a private /tmp" 's/^JoinsNamespaceOf=ci-dockerd@\$idx\.service$/#&/'      has_slot_tmp_isolation
mutate "reset empties the literal /tmp"     's|cd "/proc/\\$dpid/root/\\$d"|cd "/\\$d"|'                  has_slot_tmp_reset
mutate "fixed-path list emptied"            's/^tmp_fixed="gitleaks\.tmp"$/tmp_fixed=""/'                  has_slot_tmp_reset
mutate "namespace owner not checked"        's/\[ "\\$owner" != "\\$uid" \]/false/g'                      has_slot_tmp_reset
mutate "rootlesskit copy-up dir not spared" 's/rootlesskit-\*) \[ ! -S/rootlesskit-NOPE) [ ! -S/'          has_slot_tmp_reset
mutate "copy-up dir spared after the socket" 's/rootlesskit-\*) \[ ! -S "\\$sock" \] && /rootlesskit-*) /' has_slot_tmp_reset
mutate "copy-up dir spared with content"    's/ -maxdepth 0 -type d -empty -print/ -maxdepth 0 -type d -print/' has_slot_tmp_reset
mutate "copy-up dir spared for any owner"   's/\[ "\\$(stat -c .%u. -- "\\$1" 2>\/dev\/null)" = "\\$uid" \] &&$/true \&\&/' has_slot_tmp_reset
mutate "boot wipes during the copy-up"      's/while \[ ! -S "\\$sock" \]/while false/'                   has_slot_tmp_reset
mutate ".NET names spared for a dead pid"   's/tmp_pid_alive "\\${p%%-\*}"/true/g'                        has_slot_tmp_reset
mutate "wipe crosses filesystems"           's|rm -rf --one-file-system -- "\./\\$e"|rm -rf -- "./\\$e"|' has_slot_tmp_reset
mutate "home back to a crossing find"       's|^( cd -- "\\$home" && empty_here.*|find "\\$home" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +|' has_slot_tmp_reset
mutate "host-/tmp guard dropped"            's/\[ "\\$mine" = "\\$host" \]/false/'                        has_slot_tmp_reset
mutate "/tmp not emptied at the boundary"   's/^  reset_slot_tmp all || rc=1$/  :/'                        has_slot_tmp_reset
mutate "leftover download kept at started"  's/^  reset_slot_tmp fixed || rc=1$/  :/'                      has_slot_tmp_reset
mutate "namespace owner not the slot daemon" 's/--value "ci-dockerd@\\$idx.service"/--value "ci-runner@\\$idx.service"/' has_slot_tmp_reset

mutate "one namespace for every slot"        "s|printf 'ci-s%s'|printf 'ci-shared'|"                                         has_port_isolation
mutate "daemon left in the host namespace"   's|^NetworkNamespacePath=/run/netns/\$(slot_netns "\$idx")$||'                     has_port_isolation
mutate "slot namespace loses its egress NAT" 's|POSTROUTING -s 10.99.0.0/16 -o "$ifc" -j MASQUERADE|POSTROUTING -s 127.0.0.0/8 -o "$ifc" -j MASQUERADE|' has_port_isolation
mutate "veth rule inserted above the fence"  's|-A FORWARD -i "$veth" -j ACCEPT|-I FORWARD 1 -i "$veth" -j ACCEPT|'             has_port_isolation
mutate "broker left on host loopback only"   's|^Environment=CI_BROKER_HOST=0.0.0.0$|Environment=CI_BROKER_HOST=127.0.0.1|'     has_port_isolation
mutate "broker port left open on the NIC"    's|INPUT 1 -i "$ifc" -p tcp --dport "$BROKER_PORT" -j REJECT|INPUT 1 -i "$ifc" -p tcp --dport 9 -j ACCEPT|' has_port_isolation
mutate "boot probe stops checking the netns" 's|readlink "/proc/$dpid/ns/net"|readlink "/proc/self/ns/net"|'                    has_port_isolation
mutate "resolver bind dropped from a unit"   '0,\|^BindReadOnlyPaths=/etc/netns/$(slot_netns "$idx")/resolv.conf:/etc/resolv.conf$|s|||' has_port_isolation
mutate "unit-view DNS probe removed"         's|nsenter --net="/run/netns/$ns" getent ahostsv4|ip netns exec "$ns" getent ahostsv4|'      has_port_isolation
mutate "namespaced DNS exception dropped"    's|-d "$md_ip" -p "$proto" --dport 53 -j ACCEPT|-d "$md_ip" -p "$proto" --dport 9 -j ACCEPT|' has_port_isolation

mutate "registry helper removed"          's|/usr/local/bin/docker-credential-cijob|/usr/local/bin/true|g'          has_registry_credentials
mutate "no-token path made fatal"         's|credentials not found in native keychain|no credentials|'                      has_registry_credentials
mutate "helper widened to every registry" 's|"credHelpers"|"credsStore": "cijob", "x"|'                            has_registry_credentials
mutate "back to a wildcard key"           's|\${HOST_REGION}-docker.pkg.dev|"*.pkg.dev"|'                          has_registry_credentials
mutate "helper install not fatal"         's|\|\| die .could not install the registry credential helper.*|\|\| true|' has_registry_credentials
mutate "template left without the config" 's@write_docker_cred_helpers >"\$SLOT_TEMPLATE/\.docker/config\.json"@true >"$SLOT_TEMPLATE/.docker/config.json"@' has_registry_credentials

mutate "reset only after the job"         's@^Environment=ACTIONS_RUNNER_HOOK_JOB_STARTED=.*$@@'                   has_slot_reset
# ONE reset per job (#1570): each of these brings the old second reset back.
mutate "the completed hook comes back"    's@^Environment=ACTIONS_RUNNER_HOOK_JOB_STARTED=.*$@&\nEnvironment=ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/opt/ci/job-hooks/job-completed.sh@' has_slot_reset
mutate "the completed hook file is written" 's@^  cat >/opt/ci/job-hooks/job-started.sh <<EOF$@  cat >/opt/ci/job-hooks/job-completed.sh <<EOF@' has_slot_reset
mutate "a slot asks for a second reset"   's@^exec sudo -n /opt/ci/job-hooks/slot-reset.sh started$@sudo -n /opt/ci/job-hooks/slot-reset.sh completed\n&@' has_slot_reset
mutate "a slot may ask for the end-of-job reset" 's@^  \[ "\\\$stage" = started \] ||$@  true ||@'          has_slot_reset
mutate "sudoers grants the end-of-job reset again" 's@NOPASSWD: /opt/ci/job-hooks/slot-reset.sh started@&, /opt/ci/job-hooks/slot-reset.sh completed@' has_slot_reset
mutate "a slot registered without a reset" 's@^need_reset=1$@need_reset=0@'                      has_slot_reset
mutate "the loop's reset dropped"       's@if ! timeout 900 /opt/ci/job-hooks/slot-reset.sh completed "\$idx"@if false@' has_slot_reset
mutate "hook install no longer fatal"     's@install_job_hooks || die.*@install_job_hooks || true@'                has_slot_reset
mutate "template build no longer fatal"   's@seed_slot_template || die.*@seed_slot_template || true@'              has_slot_reset
mutate "reset script left slot-writable"  's@chmod 0755 /opt/ci/job-hooks/slot-reset.sh@chmod 0777 /opt/ci/job-hooks/slot-reset.sh@' has_slot_reset
mutate "home cleaned, never replaced"     's@^cp -a "\\\$SLOT_TEMPLATE/\." "\\\$home/".*@:@'                       has_slot_reset
mutate "home never emptied"               's@^( cd -- "\\\$home" && empty_here.*@:@'                                  has_slot_reset
mutate "home taken from the environment"  's@^home=\\\$(getent passwd.*@home="\$HOME"@'                           has_slot_reset
mutate "slot names its own index"         's@if \[ -n "\\\${SUDO_UID:-}" \]@if [ -n "\${CI_SLOT:-}" ]@'           has_slot_reset
mutate "sudoers widened to any argument"  's@NOPASSWD: /opt/ci/job-hooks/slot-reset.sh started@NOPASSWD: /opt/ci/job-hooks/slot-reset.sh@' has_slot_reset
mutate "sudoers installed unvalidated"    's@visudo -cqf "\$tmp"@true@'                                            has_slot_reset
mutate "marker left forgeable by the slot" 's@install -d -o root -g root -m 0755 "\$SLOT_STATE/\$idx"@install -d -o "\$u" -g "\$u" -m 0755 "\$SLOT_STATE/\$idx"@' has_slot_reset
mutate "dirty slot allowed to run anyway" 's@^  fail_after=1$@  fail_after=0@'                                     has_slot_reset
mutate "work folder left alone"           's@work="\\\$SLOT_ROOT/\\\$idx/_work"@work="\$SLOT_ROOT/\$idx/_none"@'  has_slot_reset
mutate "starting job loses its actions"   's@keep_actions=1@keep_actions=0@'                                     has_slot_reset
mutate "prepared workspace unlinked"      's@install -d -o "\\\$u" -g "\\\$u" -m 0755 "\\\$e"@true@'                     has_slot_reset
mutate "credentials kept across the boundary" 's@_temp) \[ "\\\$keep_temp" = 1 \] && continue ;;@_temp) continue ;;@'  has_slot_reset
mutate "_temp wiped under the starting job" 's@\[ "\\\$stage" = started \] && keep_temp=1@keep_temp=0@'                    has_slot_reset
mutate "dangling symlink survives the reset" 's@\[ -e "\\\$e" \] || \[ -L "\\\$e" \] || continue@[ -e "\\\$e" ] || continue@' has_slot_reset
mutate "double-dot names never enumerated" 's@ "\\\$held"/\.\.?\*@@'                                                has_slot_reset
mutate "root walks a name the slot can swap" 's@mv -T -- "\\\$work" "\\\$held"@true@'                              has_slot_reset
mutate "a symlinked work folder followed" 's@if \[ -L "\\\$work" \]@if false@'                                            has_slot_reset
mutate "the workspace never handed back" 's@mv -T -- "\\\$held" "\\\$work"@true@'                                    has_slot_reset
mutate "holding directory left slot-writable" 's@install -d -o root -g root -m 0700 "\$SLOT_ROOT/.reset/\$idx"@install -d -o "\$u" -g "\$u" -m 0700 "\$SLOT_ROOT/.reset/\$idx"@' has_slot_reset
mutate "reset runs under a live agent"  's@^while agent_up; do sleep 5; done$@:@'          has_slot_reset
mutate "data root back inside the home"   's@ --data-root=/var/lib/ci-slot/%i/docker@@'                            has_slot_reset

mutate "daemon MTU config removed"        's|daemon\.json|daemon.txt|g'                                          has_container_mtu
mutate "MTU key dropped"                  's|"mtu"|"debug"|'                                                       has_container_mtu
mutate "per-driver default dropped"       's|default-network-opts|default-address-pools|'                          has_container_mtu
mutate "driver MTU option dropped"        's|com\.docker\.network\.driver\.mtu|com.docker.network.driver.name|'    has_container_mtu
mutate "MTU hardcoded"                    's|mtu=\$(primary_mtu)|mtu=1460|'                                        has_container_mtu
mutate "template left on the default MTU" 's@>"\$SLOT_TEMPLATE/\.config/docker/daemon\.json"@>/dev/null@'          has_container_mtu

mutate "archives back in the shared cache"   's|/opt/ci-images|/opt/ci-cache/images|g'                              has_baked_image_load
mutate "checksum match back to a substring"  's|substr(\$0,67)==f|index($0,f)|g'                                    has_baked_image_load
mutate "hex-digest guard dropped"            's|substr(\$0,1,64)|substr($0,1,0)|g'                                  has_baked_image_load
mutate "unchecked archives loaded again"     's|"\$nmatch" -ne 1|"$nmatch" -ge 0|'                                  has_baked_image_load
mutate "digest no longer verified"           's|sha256sum -c --status|cat|'                                         has_baked_image_load
mutate "loads left to the cgroup killer"     's|wait \${IMAGE_LOAD_PIDS}|:|'                                        has_baked_image_load
mutate "image store no longer reported"      's|io.containerd.snapshotter.v1|containerd|g'                          has_baked_image_load

mutate "prune moved onto the starting job"   's|if \[ "\\$stage" != started \] && \[ "\\$prune" = 1 \]; then|if [ "\\$stage" = started ]; then|' has_local_tag_prune
mutate "digest-bearing images untagged too"  's|\[ "\\$ndig" = 0 \] \|\| continue|[ "\\$ndig" -ge 0 ] \|\| continue|'    has_local_tag_prune
mutate "boot manifest no longer consulted"   's|grep -qxF -- "\\$id" "\\$baked"|grep -qxF -- "zzz" "\\$baked"|'          has_local_tag_prune
mutate "manifest keyed by name, not id"      's|--format .{{[.]Id}}. -- "$ref"|--format NAME -- "$ref"|'         has_local_tag_prune
mutate "manifest written in place"           's|mv -T -- "\$manifest_tmp" "\$manifest"|cp -- "$manifest_tmp" "$manifest"|'  has_local_tag_prune
mutate "manifest left slot-writable"         's|chown root:root "\$manifest_tmp"|chown "$u":"$u" "$manifest_tmp"|'          has_local_tag_prune
mutate "layers deleted with the tag"         's|docker rmi --no-prune -- "\\$t"|docker image prune -af|'                  has_local_tag_prune
mutate "the band's forward allow drops -p tcp"  's|FORWARD -p tcp -m conntrack|FORWARD -m conntrack|g'                       has_shared_infra_band
mutate "the band is no longer reserved"        '/ip_local_reserved_ports=/d'                                                  has_shared_infra_band
mutate "the reservation overwrites the list"   's|ports=[$][{]reserved:+[$]reserved,[}][$]want|ports=$want|'                  has_shared_infra_band
mutate "containers left for the next run"    's|docker ps --all --quiet --no-trunc|docker ps --quiet --filter name=zzz|'      has_container_reclaim
mutate "named volumes survive the reset"     's|docker volume prune --force --all|docker volume prune --force|'               has_container_reclaim
mutate "a stuck container no longer fails"   's|could not remove the containers left behind|removed nothing behind|'          has_container_reclaim
mutate "a stuck tag no longer fails the slot" 's|could not drop local image tag|dropped nothing for|'                     has_local_tag_prune

mutate "a moved socket is not classified"     's/^  dsock=\\$(daemon_sock)$/  dsock=absent/'                              has_socket_identity
mutate "a foreign socket still earns the marker" '/^  if \[ "\\$dsock" = foreign \]; then$/,+2 s/^    rc=1$/    :/'      has_socket_identity
mutate "classified after the prune"           '/^  dsock=\\$(daemon_sock)$/d; /docker volume prune --force --all/a\  dsock=\\$(daemon_sock)' has_socket_identity
mutate "bound read from any socket"           's/NR > 1 && \\$8 == s && (\\$7 in held)/NR > 1 \&\& \\$8 == s/'      has_socket_identity
mutate "the listener's identity not checked"  's/\[ "\\$p" = "\\$peer" \] && { echo ours/true \&\& { echo ours/'       has_socket_identity
mutate "a symlink at the name is trusted"     's/if \[ ! -S "\\$sock" \] || \[ -L "\\$sock" \]; then echo foreign/if [ ! -S "\\$sock" ]; then echo foreign/' has_socket_identity
mutate "a name before the bind is trusted"    's/then echo foreign; else echo starting; fi/then echo starting; else echo starting; fi/' has_socket_identity
mutate "tags pruned through a foreign socket" 's/if \[ "\\$dsock" != foreign \] && \[ -S "\\$sock" \]; then/if [ -S "\\$sock" ]; then/' has_socket_identity
mutate "stragglers quiesced after the check"  '/^  quiesce_slot || rc=1$/d; /^  dsock=\\$(daemon_sock)$/a\  quiesce_slot || rc=1' has_socket_identity
mutate "no re-check after the prune"          's/^    \[ "\\$(daemon_sock)" = "\\$dsock" \] ||$/    true ||/'      has_socket_identity
mutate "a failed docker ps reads as empty"    's/^    if ! cids=/    if cids=/'                                          has_listing_fails_closed
mutate "docker ps piped into sort again"      's|docker ps --all --quiet --no-trunc 2>"\\\$derr"); then|docker ps --all --quiet --no-trunc 2>"\\$derr" \| sort -u); then|' has_listing_fails_closed
mutate "a failed image ls reads as empty"     's/^    if ! ids=/    if ids=/'                                            has_listing_fails_closed
mutate "a failed image inspect is ignored"    's/^      if ! info=/      if info=/'                                      has_listing_fails_closed
mutate "no daemon now fails closed"          "s/'' | 0 | \*\[!0-9\]\*) echo absent; return 0 ;;/'' | 0 | *[!0-9]*) echo foreign; return 0 ;;/" has_socket_identity

mutate "nothing sweeps the last job's processes" '/quiesce_slot || rc=1/d'                                                has_slot_quiesce
mutate "a sweep that fails no longer withdraws the marker" 's@quiesce_slot || rc=1@quiesce_slot@'                         has_slot_quiesce
mutate "a process that ignores TERM survives"  's|kill -KILL|kill -TERM|'                                                 has_slot_quiesce
mutate "an unkillable process is called clean" 's|would not die -- refusing to call this slot clean|would not die|'       has_slot_quiesce
mutate "the sweep kills the agent that called it" 's|keep="\\$keep\\$p "|keep="\\$keep"|'                                 has_slot_quiesce
mutate "the slot's own dockerd is swept away"  '/user@\\$1/d'                                                             has_slot_quiesce
mutate "a root sweep no longer spares the agent" 's|ci-runner@\\$idx.service|ci-runner@0.service|'                        has_slot_quiesce
mutate "a zombie is counted as a survivor"     '/= Z ] \&\& continue/d'                                                   has_slot_quiesce
mutate "the home wipe stops being the anchor"  '/cd -- "\\$home" \&\& empty_here/d'                                            has_slot_quiesce
mutate "a job can name itself out of the sweep" 's|{line##|{line#|g'                                                      has_slot_quiesce
# #1395: a job's own user unit must not outlive the reset.
mutate "the whole user@ tree is spared again"    's#grep -qE "^0::/system#grep -qE "user@\\$1\\.service|^0::/system#'       has_slot_quiesce
mutate "a user unit named after the daemon is spared" 's#"^0::/system\\.slice/(\.\*/)?ci-dockerd#"ci-dockerd#'              has_slot_quiesce
mutate "the manager and its bus are not spared by pid" '/keep="\\$keep\\$(user_manager_pids/d'                              has_slot_quiesce
mutate "the bus pid is read before the unit stop" '/keep="\\$keep\\$(user_manager_pids/d; /^  # The units FIRST/i\  keep="\\$keep\\$(user_manager_pids "\\$uid" | tr '"'"'\\n'"'"' '"'"' '"'"')"' has_slot_quiesce
mutate "(sd-pam) is picked by name, not by age"   's/ --sort=start_time//'                                                   has_slot_quiesce
mutate "a non-stock user bus is left running"     '/revert dbus\.service/d'                                                  has_slot_quiesce
mutate "a user drop-in reads as stock"            's#/usr/lib/systemd/user/\* | /etc/systemd/user/\*) ;; \*) return 1 ;;#*) ;;#g' has_slot_quiesce
mutate "a hung systemctl is never killed"         's/timeout -k 5 /timeout /g'                                               has_slot_quiesce
mutate "containers are no longer spared by descent" '/case "\\\$dk" in/d'                                                   has_slot_quiesce
mutate "the job's units are never stopped"       '/stop_user_units "\\\$uid" || units_rc=1/d'                               has_slot_quiesce
mutate "a unit that will not stop is called clean" 's/stop_user_units "\\\$uid" || units_rc=1/stop_user_units "\\$uid" || :/' has_slot_quiesce
mutate "a job's timer is left armed"             's/--type=service,socket,timer,path/--type=service/g'                      has_slot_quiesce
mutate "the stop verdict is dropped by the loop" '0,/|| return "\\\$units_rc"/s//|| return 0/'                              has_slot_quiesce
mutate "a unit that would not stop is not named" 's/would not stop: \(.*\) -- refusing to call this slot clean/would not stop: \1/' has_slot_quiesce
mutate "the user bus is stopped with the rest"   's/ && \\\$1 != "dbus.service"//'                                           has_slot_quiesce

mutate "App JWT back in curl argv"        's@-K <(printf.*\$jwt")@-H "Authorization: Bearer $jwt"@'          has_secrets_out_of_argv
mutate "registration token back in curl argv" 's@-K <(printf.*\$tok")@-H "Authorization: Bearer $tok"@'          has_secrets_out_of_argv
mutate "the env file never removed"      '/^ExecStartPost=+\/bin\/rm -f \$JIT_DIR/d'          has_secrets_out_of_argv
mutate "the config back on run.sh argv"  's@^ExecStart=\$dir/run\.sh$@ExecStart=$dir/run.sh --jitconfig "$cfg"@' has_secrets_out_of_argv
mutate "env file world-readable"         's@^  if ! ( umask 077$@  if ! ( umask 022@'          has_secrets_out_of_argv
mutate "jit directory left open"        's@chmod 0700 "\$JIT_DIR"@chmod 0755 "$JIT_DIR"@'   has_secrets_out_of_argv
mutate "file removed before it is read"  's@^Type=exec$@Type=simple@'                       has_secrets_out_of_argv
mutate "one slot unit hides /proc again"   '0,/^ProtectProc=default/s@^ProtectProc=default@ProtectProc=invisible@' has_secrets_out_of_argv
mutate "host /proc hidden again"           's@hidepid=0@hidepid=2@'                                               has_secrets_out_of_argv
mutate "hidepid left to a warm host"       '/^  harden_proc$/d'                                                   has_secrets_out_of_argv

mutate "share never computed"        's@^  local SHARE_ENV; SHARE_ENV=\$(share_env)$@@'          has_slot_share
mutate "share never reaches the unit" 's@^\$SHARE_ENV$@@'                                        has_slot_share
mutate "slot handed the whole host"   's@cpus / SLOTS > 0 ? cpus / SLOTS : 1@cpus@'               has_slot_share
mutate "share hardcoded"              's@Environment=CI_SLOT_VCPUS=\$(( cpus / SLOTS@Environment=CI_SLOT_VCPUS=$(( 16 / SLOTS@' has_slot_share
mutate "memory share dropped"         '/^Environment=CI_SLOT_MEM_MB=/d'                           has_slot_share
mutate "host totals dropped"          '/^Environment=CI_HOST_VCPUS=/d'                            has_slot_share
mutate "slot count dropped"           '/^Environment=CI_HOST_SLOTS=/d'                            has_slot_share

mutate "background on every slot"            's@if \[ "\$1" -le "\$BACKGROUND_SLOTS" \]; then@if true; then@'   slot_labels_behaves
mutate "background on no slot"               's@    out="\$out,background"@    :@'                                    slot_labels_behaves
mutate "every slot registers the pool list"  's@all="self-hosted,Linux,X64,\$(slot_labels "\$1" "\${2:-0}")"@all="$LABELS"@' slot_labels_behaves
mutate "the minted labels ignore the slot"   's@labels=\$(jit_labels_json "\$idx" "\${3:-0}") || return 1@labels=x@' slot_labels_behaves
mutate "ci-unheld on every slot"             's@  if \[ "\${2:-0}" = 1 \]; then@  if true; then@'                   slot_labels_behaves
mutate "ci-unheld on no slot"                's@    out="\$out,ci-unheld"@    :@'                                     slot_labels_behaves
mutate "the minted labels ignore unheld"     's@all="self-hosted,Linux,X64,\$(slot_labels "\$1" "\${2:-0}")"@all="self-hosted,Linux,X64,$(slot_labels "$1")"@' slot_labels_behaves

mutate "a live hold is advertised"           's@  \[ "\$expiry" -gt "\$2" \] && return 1@  :@'                       host_admissible_behaves
mutate "an unswept reservation is advertised" 's@  \[ "\$reserve" = 1 \] && return 1@  :@'                           host_admissible_behaves
mutate "an expired pin is hidden"            's@  \[ "\$reserve" = 1 \] && return 1@  return 1@'                     host_admissible_behaves
mutate "an earlier boot is hidden"           's@  \[ "\$boot" = "\$3" \] || return 0@  [ "$boot" = "$3" ] || return 1@' host_admissible_behaves
mutate "a garbled record is hidden"          '/^host_admissible() {/,/^}/s@    \*) return 0 ;;@    *) return 1 ;;@' host_admissible_behaves
mutate "expiry compared inclusively"         's@  \[ "\$expiry" -gt "\$2" \] && return 1@  [ "$expiry" -ge "$2" ] \&\& return 1@' host_admissible_behaves
mutate "no record reads as held"             's@  \[ -f "\$1" \] || return 0@  [ -f "$1" ] || return 1@'           host_admissible_behaves
mutate "a record without a ttl is held"      '/^host_admissible() {/,/^}/{s@"\$run:\$slot:\$ttl:\$expiry:\$reserve"@"$run:$slot:$expiry:$reserve"@;s@?\*:\[0-9\]\*:\[0-9\]\*:\[0-9\]\*:\[01\])@?*:[0-9]*:[0-9]*:[01])@;}' host_admissible_behaves
mutate "the loop never ships the predicate"  's@jit_labels_json mint_jit delete_runner host_admissible$@jit_labels_json mint_jit delete_runner@' host_admissible_behaves
mutate "the mint ignores the answer"         's@if ! mint_jit "\$idx" "\$ENVFILE" "\$unheld" "\$SLOT_REPO"; then@if ! mint_jit "$idx" "$ENVFILE" 0 "$SLOT_REPO"; then@' host_admissible_behaves
mutate "a stale label is never withdrawn"    '/if \[ "\$(unheld_now)" != "\$unheld" \] && ! job_running && withdraw_idle "\$id"; then/d' host_admissible_behaves
mutate "a relabel withdraws a busy runner"   's@\] && ! job_running && withdraw_idle "\$id"; then@] \&\& withdraw_idle "$id"; then@' host_admissible_behaves
mutate "a failed withdraw never backs off"     '/^withdraw_idle() {/,/^}/s@^  retry_at=\$((\$(date +%s) + 60))$@  :@' withdraw_backs_off
mutate "the back-off never lifts"            '/^withdraw_idle() {/,/^}/s@-ge "\$retry_at"@-ge "$((retry_at + 600))"@' withdraw_backs_off
mutate "the back-off holds a success"        '/^withdraw_idle() {/,/^}/s@delete_runner "\$1" "\$SLOT_REPO" && return 0@delete_runner "$1" "$SLOT_REPO" \&\& { retry_at=$(($(date +%s) + 60)); return 0; }@' withdraw_backs_off
mutate "the dirty path bypasses the back-off" 's@if \[ "\$dirty" -ge 12 \] && withdraw_idle "\$id"; then@if [ "$dirty" -ge 12 ] \&\& delete_runner "$id"; then@' withdraw_backs_off
mutate "the relabel bypasses the back-off"   's@! job_running && withdraw_idle "\$id"; then@! job_running \&\& delete_runner "$id"; then@' withdraw_backs_off
mutate "a new runner inherits the back-off"  '/^  retry_at=0$/d' withdraw_backs_off
mutate "the back-off is armed once per boot" '/^  retry_at=0$/d;/^need_reset=1$/a\  retry_at=0' withdraw_backs_off
mutate "a relabel skips a needed reset"      's@if \[ "\$relabel" = 1 \] && \[ -f "\$dir/clean" \]; then@if [ "$relabel" = 1 ]; then@' host_admissible_behaves
mutate "interactive slots ignored"           's@^BACKGROUND_SLOTS=\$((10#\$SLOTS - 10#\$INTERACTIVE_SLOTS))$@BACKGROUND_SLOTS=$SLOTS@' slot_labels_behaves
mutate "a bad interactive count is run"      's@|| die "ci-interactive-slots (@|| log "ci-interactive-slots (@'     slot_labels_behaves
mutate "interactive count never read"        '/^INTERACTIVE_SLOTS=\$(md /d'                                         slot_labels_behaves
mutate "background count not published"      '/^Environment=CI_HOST_BACKGROUND_SLOTS=/d'                            slot_labels_behaves

mutate "band DNAT dropped"            '/PREROUTING -d "\$addr" -p tcp --dport/,+3d'          has_shared_infra_band
mutate "DNAT matched on the interface" 's@PREROUTING -d "\$addr" -p tcp@PREROUTING -i "$ifc" -p tcp@g' has_shared_infra_band
mutate "hairpin SNAT dropped"          '/POSTROUTING -s "\$nsip" -d "\$nsip" -p tcp/,+3d'    has_shared_infra_band
mutate "hairpin SNAT unscoped"         's@POSTROUTING -s "\$nsip" -d "\$nsip" -p tcp@POSTROUTING -s 10.99.0.0/16 -p tcp@g' has_shared_infra_band
mutate "forward allow scoped to a veth" 's@ctstate DNAT --ctorigdst "\$baddr"@ctstate NEW -i "$veth"@g' has_shared_infra_band
mutate "span hardcoded to four slots"  's@slot_band_max "\$SLOTS"@slot_band_max 4@'               has_shared_infra_band
mutate "slot never told its band"      '/^Environment=CI_SHARED_INFRA_PORT_MIN=/d'                 has_shared_infra_band
mutate "bands overlap"                 's@CI_BAND_WIDTH=100@CI_BAND_WIDTH=10@'                     band_arithmetic_disjoint
mutate "band width off by one"         's@+ CI_BAND_WIDTH - 1 ))@+ CI_BAND_WIDTH ))@'              band_arithmetic_disjoint

mutate "hold install no longer fatal"       's@install_pin_hold || die.*@install_pin_hold || true@'                        has_pin_hold
mutate "renew takes a TTL from the caller"  's@new=\\\$((now + R_TTL))@new=\\\$((now + 60))@'                              has_pin_hold
mutate "renew allowed to move backwards"    's@\[ "\\\$new" -gt "\\\$R_EXPIRY" \] || new=\\\$R_EXPIRY@:@'                  has_pin_hold
mutate "every asker granted the host"       's@may not reserve this host@would like this host@'                            has_pin_hold
mutate "reserve accepts a slotless caller"  's@refusing: reserve must come from a slot@no slot, no problem@'               has_pin_hold
mutate "the run id no longer shape-checked" 's@is not a usable run id@is fine by us@'                                      has_pin_hold
mutate "the TTL clamp removed"              's@\[ "\\\$ttl" -le "\\\$PIN_MAX_TTL" \] || ttl=\\\$PIN_MAX_TTL@:@'            has_pin_hold
mutate "the record left slot-writable"      's@chmod 0755 "\$PIN_DIR"@chmod 0777 "$PIN_DIR"@'                              has_pin_hold
mutate "the record written in place"        's@mv -f -- "\\\$tmp" "\\\$RECORD"@cp -f -- "\\\$tmp" "\\\$RECORD"@'           has_pin_hold
mutate "an unparseable record swept away"   's@the hold record does not parse@unreadable, removing@'                       has_pin_hold
mutate "sudoers widened to any verb"        's@pin-hold.sh --run \*, /opt/ci/job-hooks/pin-hold.sh renew --run \*, /opt/ci/job-hooks/pin-hold.sh status@pin-hold.sh *@' has_pin_hold
mutate "the bare renew verb comes back"     's@pin-hold.sh renew --run \*@pin-hold.sh renew, /opt/ci/job-hooks/pin-hold.sh renew --run *@'      has_pin_hold
mutate "renew accepts an empty run"         's@refusing: renew needs --run <id>@carry on then@'                                 has_pin_hold
mutate "the host stops renewing the hold"   's@sudo -n /opt/ci/job-hooks/pin-hold.sh renew --run@: renew --run@'           has_pin_hold
mutate "any run may renew any hold"         's@renew_run" != "\\\$R_RUN"@renew_run" = "" @'                                    has_pin_hold
mutate "the completed hook renews too"      's@^\$renew$@&\n$renew@'                                                         has_pin_hold
mutate "a completed hook comes back"        's@^Environment=ACTIONS_RUNNER_HOOK_JOB_STARTED=.*$@&\nEnvironment=ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/opt/ci/job-hooks/job-completed.sh@' has_pin_hold
mutate "admission is not serialised"        's@take_lock "the hold" || exit 1@:@'                                             has_pin_hold
mutate "the sweeper ignores the lock"       's@flock -w 10 9 ||@true ||@'                                              has_pin_hold
mutate "an expired reservation is free"     's@the sweeper has not released it@go right ahead@'                               has_pin_hold
mutate "a repeat claim moves the slot"      's@slot_to_write=\\\$R_SLOT@slot_to_write=\\\$idx@'                                has_pin_hold
mutate "a repeat claim may shorten a hold"  's@\[ "\\\$R_EXPIRY" -gt "\\\$expiry_to_write" \] \&\& expiry_to_write=\\\$R_EXPIRY@:@' has_pin_hold
mutate "--ttl accepts no value again"       's@refusing: --ttl needs a value@a default will do@'                               has_pin_hold
mutate "the prune forgets the boot"         's@\[ "\\\$h_boot" = "\\\$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" \]@true@' has_pin_hold
mutate "a reserve=0 hold spares the slot"   's@\[ "\\\$h_reserve" = 1 \] && @@'                                    has_pin_hold
mutate "teardown under a running job"     's|if systemctl is-active --quiet "ci-runner@\\\$slot.service"; then|if false; then|' has_pin_hold
mutate "a failed docker ps reads as empty"  's@could not list the run.s containers@nothing to see@'                           has_pin_hold
mutate "the record dies with a failed teardown" 's@teardown incomplete -- the hold stays in place@teardown incomplete@' has_pin_hold

# #278. Each of these is a way the count stops meaning "in a row, right now",
# which is the only shape the take-out-of-service rule can read.
mutate "burns become a lifetime total"      's@^    rm -f -- "\\\$burns"$@    :@'                                         has_slot_condemn
mutate "a burned job is not counted"        's@^  burn_add$@  :@'                                                             has_slot_condemn
mutate "a failed reset is not counted"      's@^    burn_add$@    :@'                                                         has_slot_condemn
mutate "the count is slot-writable"         's@burns="\\\$SLOT_STATE/\\\$idx/burns"@burns="\$home/burns"@'                    has_slot_condemn
mutate "nothing is ever condemned"          's@^CONDEMN_MAX=3$@CONDEMN_MAX=999999@'                                           has_slot_condemn
mutate "a condemned slot is put back"       's@if \[ "\$burns" -ge "\$CONDEMN_MAX" \]; then@if false; then@' has_slot_condemn
mutate "a recovered slot stays down"        's@putting it back into service@still down, sorry@'                               has_slot_condemn
mutate "an orphaned hold is only logged"    's@^  publish ""$@  true@'                                                        has_pin_hold
mutate "a held slot pruned between jobs"    's@if \[ "\\\$stage" != started \] && \[ "\\\$prune" = 1 \]@if [ "\\\$stage" != started ]@' has_pin_hold
mutate "the sweeper runs once at boot"      's@^OnUnitActiveSec=30$@@'                                                     has_pin_hold
mutate "the sweep left to systemd to time"  's@^AccuracySec=5$@@'                                                          has_pin_hold
mutate "the timer installed but not armed"  's@systemctl enable --now ci-pin-sweep.timer@systemctl enable ci-pin-sweep.timer@' has_pin_hold
mutate "the sweep stops the agent again"  's|^if \[ "\\\$expiry" -gt "\\\$now" \]; then$|&\n  systemctl stop "ci-runner@\\\$slot.service"|' has_pin_hold
mutate "a returned slot never re-registered" 's@the slot loop re-registers it@done@'           has_pin_hold
mutate "the stack survives expiry"          's@docker rm --force@docker ps --filter@'                                      has_pin_hold
mutate "no reset after the hold"            's@/opt/ci/job-hooks/slot-reset.sh completed "\\\$slot"@true@'                  has_pin_hold
mutate "a completed run is never asked about" 's@install_pin_run_status || return 1@:@'                                   has_pin_hold
mutate "a completed run released at once"   's@-ge "\\\$PIN_DONE_GRACE" \] && finished=1@-ge 0 ] \&\& finished=1@'         has_pin_hold
mutate "the run-status token widened"       's@run-status) perms=.{"actions":"read"}.@run-status) perms={"actions":"write"}@' has_pin_hold
mutate "a finished hold kept live"          's@expiry=\\\$((now - 1))/" "\\\$RECORD"@expiry=\\\$((now + 1))/" "\\\$RECORD"@' has_pin_hold

mutate "audit installed but not armed"       's@systemctl enable --now ci-baked-image-audit.timer@systemctl enable ci-baked-image-audit.timer@' has_baked_image_audit
mutate "audit runs once and never again"     's@^OnUnitActiveSec=900$@@'                                              has_baked_image_audit
mutate "audit races the boot image load"     's@^OnBootSec=300$@OnBootSec=1@'                                         has_baked_image_audit
mutate "audit oneshot without a deadline"    's@^TimeoutStartSec=180$@@'                                              has_baked_image_audit
mutate "audit failure made fatal"            's@^  install_baked_image_audit ||$@  install_baked_image_audit || die@' has_baked_image_audit
mutate "dead manifest id no longer reported" 's@say "slot \\\$idx: the manifest names@: "slot \$idx: the manifest names@' has_baked_image_audit
mutate "manifest mode no longer checked"     's@not root:root:644@is fine@'                                           has_baked_image_audit
mutate "state directory no longer checked"   's@not root:root:755@is fine@g'                                          has_baked_image_audit

mutate "log shipper failure made fatal"      's@^  install_log_shipper ||$@  install_log_shipper || die@'             has_log_shipper
mutate "log shipper installed but not armed" 's@systemctl enable --now ci-log-shipper.timer@systemctl enable ci-log-shipper.timer@' has_log_shipper
mutate "log shipper oneshot without a deadline" 's@^TimeoutStartSec=120$@@'                                           has_log_shipper
mutate "any uid's lines are shipped"         's@^matches+=(_UID=0)$@:@'                                               has_log_shipper
mutate "the whole journal is read"           's@ "\${matches\[\@\]}" >"\$batch"@ >"$batch"@'                          has_log_shipper
mutate "journalctl piped into head again"    's@ "\${matches\[\@\]}" >"\$batch" 2>"\$errf"$@ "${matches[\@]}" 2>"$errf" | head -n "$MAX" >"$batch"@' has_log_shipper
mutate "SIGPIPE left ignored in the unit"    's@^IgnoreSIGPIPE=no$@@'                                                  has_log_shipper
mutate "the host token goes in argv"         's@-K <(printf .header = "Authorization: Bearer %s"\\n. "\$token")@-H "Authorization: Bearer $token"@' has_log_shipper
mutate "a unit's own output is shipped"      's|^matches+=(+ _PID=1 + _SYSTEMD_UNIT=systemd-logind.service _SYSTEMD_UNIT=dbus.service)$|matches+=(+ _PID=1 + _SYSTEMD_UNIT=ci-runner@3.service)|' has_log_shipper
mutate "host-unit lines fall into the lifecycle log" 's@^UNIT_LOG_ID=ci-host-units$@UNIT_LOG_ID=ci-slot-lifecycle@'                   has_log_shipper
mutate "a slot tool falls out of the ship list" 's@^IDENTIFIERS=(ci-slot-reset ci-slot-loop @IDENTIFIERS=(ci-slot-reset @' has_log_shipper
mutate "an unrelated tag is shipped"         's@^IDENTIFIERS=(ci-slot-reset @IDENTIFIERS=(ci-controller ci-slot-reset @'   has_log_shipper
mutate "a renamed slot tool is not followed" 's@logger -t ci-pin-sweep@logger -t ci-pin-reaper@'                     has_log_shipper
mutate "the generated shipper does not parse" 's@^\[ -s "\$batch" \] || exit 0$@[ -s "$batch" ] || exit 0 )@'        has_log_shipper
mutate "image store owner no longer checked" 's@not \\\$u:\\\$u -- another account owns@is fine@'                     has_baked_image_audit
mutate "image store mode no longer checked"  's@0\\\$droot_mode & 066@0@'                                             has_baked_image_audit
mutate "symlinked manifest reads as a file"  's@if \[ -L "\\\$manifest" \]@if false@'                                 has_baked_image_audit
mutate "symlinked image store accepted"      's@if \[ -L "\\\$droot" \]@if false@'                                    has_baked_image_audit
mutate "poisoned slot keeps its marker"      's@^    if rm -f -- "\\\$marker"; then$@    if true; then@'              has_baked_image_audit
mutate "absent daemon stops being logged"    's@no docker socket at \\\$sock -- the manifest.s ids@no docker socket at \$sock -- nothing@' has_baked_image_audit
mutate "id lookup back to grep -q"           's@grep -cxF -- "\\\$id" >/dev/null@grep -qxF -- "\$id"@'                has_baked_image_audit
mutate "a missing manifest made a finding"   's@elif \[ -f "\\\$manifest" \]@elif true@'                              has_baked_image_audit
mutate "the hold cleared even on failure"   's@^if \[ "\\\$rc" != 0 \]; then$@if false; then@'                               has_pin_hold
mutate "a failed teardown back in service"  's@the slot is not registered until it goes@it goes back into service@' has_pin_hold

mutate "cache token published before it answered" 's@^  local tok$@  local tok; TURBO_TOKEN=x@; s@^      TURBO_TOKEN="\$tok"$@@'  has_turbo_cache
mutate "slot told about a dead cache"     's@if \[ -n "\$TURBO_TOKEN" \]; then@if true; then@'                          has_turbo_cache
mutate "cache addressed on the slot loopback" 's@Environment=TURBO_API=http://%s:%s@Environment=TURBO_API=http://127.0.0.1:%s@' has_turbo_cache
mutate "cache variables never reach the unit" 's@^\$TURBO_ENV$@@'                                                       has_turbo_cache
mutate "cache exposed to the network"     '/--dport "\$TURBO_PORT" -j REJECT/,+1d'                                      has_turbo_cache
mutate "readiness probe dropped"          's@/v8/artifacts/status@/@'                                                   has_turbo_cache
mutate "run overlay audience never reaches the server" '/^Environment=CI_TURBO_RUN_AUDIENCE=/d' has_turbo_cache
mutate "a cold cache takes the host down" 's@start_turbo_cache || log@start_turbo_cache || die@'                        has_turbo_cache

mutate "the TTL suffix silently ignored"    's@is not a duration@is close enough@'                                  has_pin_hold
mutate "minutes read as seconds"            's@unit=60 ;;@unit=1 ;;@'                                              has_pin_hold
mutate "a one-slot host allowed to reserve" 's@refusing --reserve-slot: this host has one slot@reserving the only slot on@' has_pin_hold
mutate "the hold forgets which boot"        's@boot=%s@host=%s@'                                              has_pin_hold
mutate "a hold honoured across a reboot"    's@releasing it as orphaned@keeping it@'                                 has_pin_hold
mutate "a plain pin takes its slot away"    's@if \[ "\\\$reserve" != 1 \]; then@if false; then@'                  has_pin_hold
mutate "a lost hold PUT never republished"  's@\[ "\\\$have" = "\\\$want" \] || publish "\\\$want"@:@'                    has_pin_hold
mutate "the republish trusts no read-back"  's@have=\\\$(published) || have=""@have=""@'                                  has_pin_hold
mutate "a refused sweep PUT swallowed"      's@>/dev/null 2>&1 || { say "could not publish@>/dev/null 2>\&1 || true || { say "could not publish@' has_pin_hold

# the reset's lock — root became a second caller the day the sweep arrived
mutate "resets no longer serialised"        's@exec 9>>"\\\$SLOT_STATE/\\\$idx/\.reset\.lock"@exec 9>/dev/null #@'          has_slot_reset
mutate "the lock taken but not waited for"  's@flock -w 300 9@flock -n 9@'                                                has_slot_reset

# the host half of the cordon (#948). Each of these is a mutation that leaves a
# host cordoned, logging, deregistered — and still taking jobs.
mutate "the cordon flag never read"         's@attr ci-cordon@attr ci-nonesuch@'                       has_host_cordon
mutate "the drain flag never read"          's@attr ci-drain@attr ci-nonesuch@'                        has_host_cordon
mutate "cordon fails CLOSED on a blip"      's@\[ "\$c" = 1 \] && { echo "the host is cordoned"@[ "$c" != 0 ] \&\& { echo "the host is cordoned"@' has_host_cordon
mutate "a cordoned host registers anyway"   's@echo "the host is cordoned"; return 0;@echo "the host is cordoned"; return 1;@' has_host_cordon
mutate "a draining host registers anyway"   's@echo "the host is draining"; return 0@echo "the host is draining"; return 1@' has_host_cordon
mutate "an unreadable drain reads as clear" 's@echo "ci-drain could not be read"; return 0@echo "ci-drain could not be read"; return 1@' has_host_cordon

# the sweep
mutate "the loop not installed"           's@^  install_slot_loop || die@  true || die@'                          has_slot_sweep
mutate "the loops enabled at boot"        's|^  for i in \$ready; do$|  systemctl enable ci-slot-loop@1.service\n&|' has_slot_sweep
mutate "the loops never started"          's|systemctl start "ci-slot-loop@\$i\.service"|true|'                has_slot_sweep
mutate "a dead loop stays dead"           's@^Restart=always$@Restart=no@'                                     has_slot_sweep
mutate "dirty alone is enough to stop"    's@! job_running; then@true; then@'                                   has_slot_sweep
mutate "a job is a name in the process table" 's@cg=\$(systemctl show -p ControlGroup --value "\$UNIT"@cg=$(pgrep -f Runner@' has_slot_sweep
mutate "a runner stopped while assigned"  's@ \&\& withdraw_idle "\$id"; then@; then@'                          has_slot_sweep
mutate "one sample is enough to stop"     's@-ge 12 \]@-ge 0 ]@'                                               has_slot_sweep
mutate "reset under a previous loop's job" 's@^while agent_up; do sleep 5; done$@:@'                          has_slot_sweep
mutate "the gate asked once"              '0,/if why=\$(gate); then/s@if why=\$(gate); then@if false; then@'     has_slot_sweep
mutate "a gated runner started anyway"    's@delete_runner "\$id" "\$SLOT_REPO" || log "slot \$idx: could not withdraw runner@: || log "x@' has_slot_sweep
mutate "the dead agent's runner kept"     's@^  delete_runner "\$id" "\$SLOT_REPO" || true$@  true@'                        has_slot_sweep
mutate "a second stop path"               's@^  if \[ "\$relabel" = 1 \]@  systemctl stop "$UNIT"; if [ "$relabel" = 1 ]@'           has_slot_sweep
mutate "the loop cleans its own way"      's@timeout 900 /opt/ci/job-hooks/slot-reset\.sh completed "\$idx"@rm -rf "$dir"@' has_slot_sweep

# --- a slot bound to its own repository (#1635) --------------------------------
#
# A utility host gives each slot its own repository (ci-slot-repos). The
# functions that decide it are extracted and RUN with curl and the App token
# stubbed to a log, so what is asserted is the URL and the token scope each slot
# actually asks for -- never prose that names them.
slot_repo_binding_behaves() { # <file>
  local f="$1" fns code root got lbl
  fns=$(for n in slot_field slot_field_count slot_repo slot_labels gh_token_cached gh_token_forget mint_jit delete_runner; do extract_fn "$f" "$n"; done)
  case "$fns" in *'slot_repo() {'*'mint_jit() {'*'delete_runner() {'*) : ;; *) return 1 ;; esac
  root=$(mktemp -d) || return 1
  # run <cmd...> -- in a subshell, with every network call recorded, never made
  # shellcheck disable=SC2329  # stubs are called by the eval'd bodies
  run() (
    # shellcheck disable=SC2034  # read by the eval'd mint_jit/delete_runner/slot_* bodies
    OWNER=own REPO=global-repo LABELS=self-hosted-pool BACKGROUND_SLOTS=0 HOSTNAME_SHORT=h
    # shellcheck disable=SC2034  # read by the eval'd mint_jit body
    CURL_TIMEOUTS=() JIT_DIR="$root/jit"
    # shellcheck disable=SC2034  # read by the eval'd slot_repo/slot_labels bodies
    SLOT_REPOS="${T_REPOS:-}" SLOT_LABEL_SETS="${T_LABELS:-}"
    log() { :; }
    runner_group_id() { printf 1; }
    jit_labels_json() { printf '[]'; }
    gh_token() { printf 'token %s\n' "$*" >>"$root/calls"; printf tok; }
    curl() { local a; for a; do :; done; printf 'url %s\n' "$a" >>"$root/calls"; printf '{"message":"no"}\n500'; }
    eval "$fns"
    "$@"
  )
  local okk=0
  # ABSENT KEYS: every slot is the host's one repository, labels unchanged.
  [ "$(run slot_repo 1)" = global-repo ] || okk=1
  [ "$(run slot_repo 3)" = global-repo ] || okk=1
  [ "$(run slot_labels 1)" = self-hosted-pool ] || okk=1
  [ "$(run slot_labels 2 1)" = self-hosted-pool,ci-unheld ] || okk=1
  # TWO SLOTS, TWO REPOSITORIES: each mints with a token for, and at, its own.
  : >"$root/calls"
  for i in 1 2; do
    got=$(T_REPOS=alpha,beta run slot_repo "$i")
    T_REPOS=alpha,beta run mint_jit "$i" "$root/env$i" 0 "$got" >/dev/null 2>&1
    T_REPOS=alpha,beta run delete_runner 7"$i" "$got" >/dev/null 2>&1
  done
  got=$(cat "$root/calls")
  [ "$(printf '%s\n' "$got" | grep -c '^token register alpha with-expiry$')" -eq 2 ] || okk=1
  [ "$(printf '%s\n' "$got" | grep -c '^token register beta with-expiry$')" -eq 2 ] || okk=1
  matches "$got" '^url https://api\.github\.com/repos/own/alpha/actions/runners/generate-jitconfig$' || okk=1
  matches "$got" '^url https://api\.github\.com/repos/own/beta/actions/runners/generate-jitconfig$' || okk=1
  matches "$got" '^url https://api\.github\.com/repos/own/alpha/actions/runners/71$' || okk=1
  matches "$got" '^url https://api\.github\.com/repos/own/beta/actions/runners/72$' || okk=1
  # NO FALLBACK: the host's own repository is never asked for when a slot has one,
  # and a call that names no repository makes no call at all.
  ! matches "$got" 'global-repo' || okk=1
  : >"$root/calls"
  run mint_jit 1 "$root/env" 0 >/dev/null 2>&1 && okk=1
  run delete_runner 5 >/dev/null 2>&1 && okk=1
  [ ! -s "$root/calls" ] || okk=1
  # per-slot labels land on their slot only
  lbl=$(T_LABELS='a,b;c' run slot_labels 1); [ "$lbl" = self-hosted-pool,a,b ] || okk=1
  lbl=$(T_LABELS='a,b;c' run slot_labels 2); [ "$lbl" = self-hosted-pool,c ] || okk=1
  rm -rf -- "$root"
  [ "$okk" = 0 ] || return 1

  # Every call site in the slot loop passes the slot's BOUND repository: no call
  # of either with one argument, and none with the host's $REPO.
  code=$(code_of "$f")
  matches "$code" '^SLOT_REPO=\$\(slot_repo "\$idx"\)$' || return 1
  ! matches "$code" '(^|[^_a-z])delete_runner "[^"]*"[[:space:]]*(\|\||&&|;|\)|$)' || return 1
  ! matches "$code" '(mint_jit|delete_runner) [^#]*"\$REPO"' || return 1
  counts "$code" 'delete_runner "\$(id|1)" "\$SLOT_REPO"' 4 || return 1
  return 0
}

if slot_repo_binding_behaves "$SCRIPT"; then
  ok
else
  bad "a slot does not mint, withdraw or take its token in its OWN repository -- on a utility host one repository's runner would register in, or be withdrawn from, another's (#1635)"
fi

# A REBIND WIPES (#1635). bind_slot is extracted and RUN against a scratch tree:
# the same repository keeps the slot, another one destroys everything the old
# one could have written and withdraws its runner from the OLD repository, and a
# withdraw that fails leaves the old binding in place so the next boot retries.
bind_slot_behaves() { # <file>
  local body root okk=0
  body=$(extract_fn "$1" bind_slot)
  case "$body" in *SLOT_BINDING_DIR*) : ;; *) return 1 ;; esac
  root=$(mktemp -d) || return 1
  # shellcheck disable=SC2034,SC2329  # variables and stubs are read by the eval'd bind_slot body
  b() ( # <idx> <repo> [delete-rc]
    SLOT_ROOT="$root/slots" SLOT_STATE="$root/state" CACHE_SLOTS="$root/cache"
    SLOT_HOME_BASE="$root/home" SLOT_BINDING_DIR="$root/binding"
    log() { :; }; safe_for_log() { printf '%s' "$1"; }
    slot_user() { printf 'ci-s%s' "$1"; }
    systemctl() { :; }; pkill() { :; }; id() { return 1; }
    install() { local a; for a; do :; done; mkdir -p "$a"; }
    delete_runner() { printf '%s %s\n' "$1" "$2" >>"$root/deleted"; return "${DEL_RC:-0}"; }
    eval "$body"
    bind_slot "$@"
  )
  fill() { mkdir -p "$root/slots/1/_work" "$root/slots/.reset/1" "$root/state/1/docker" "$root/cache/1" "$root/home/ci-s1"
           for d in "$root/slots/1/_work" "$root/slots/.reset/1" "$root/state/1/docker" "$root/cache/1" "$root/home/ci-s1"; do : >"$d/left"; done; }
  left() { find "$root/slots" "$root/state" "$root/cache" "$root/home" -name left 2>/dev/null | wc -l | tr -d ' '; }
  # no binding recorded: nothing proves what the slot last served -> wiped
  fill; b 1 alpha || okk=1
  [ "$(left)" = 0 ] || okk=1
  [ "$(head -n1 "$root/binding/1")" = alpha ] || okk=1
  # same repository: kept
  fill; b 1 alpha || okk=1
  [ "$(left)" = 5 ] || okk=1
  # another repository, its runner recorded: withdrawn from the OLD one, all wiped
  printf '42\n' >"$root/binding/1.runner"
  b 1 beta || okk=1
  [ "$(left)" = 0 ] || okk=1
  [ "$(cat "$root/deleted" 2>/dev/null)" = "42 alpha" ] || okk=1
  [ "$(head -n1 "$root/binding/1")" = beta ] || okk=1
  [ ! -e "$root/binding/1.runner" ] || okk=1
  # the withdraw fails: refused, the old binding stands, nothing trusted as wiped
  fill; printf '43\n' >"$root/binding/1.runner"
  DEL_RC=1 b 1 gamma && okk=1
  [ "$(head -n1 "$root/binding/1")" = beta ] || okk=1
  rm -rf -- "$root"
  [ "$okk" = 0 ]
}

if bind_slot_behaves "$SCRIPT"; then
  ok
else
  bad "a utility slot rebound to another repository is not wiped, or keeps its runner in the old one -- the next repository's job inherits the last one's home, _work, images and cache (#1635)"
fi

# THE UTILITY HOST'S ISOLATION (#1635), and only there.
has_utility_isolation() { # <file>
  local code body root okk=0 net
  code=$(code_of "$1")
  # B1: /proc hidden on the host and in both units, fail-closed, utility only
  matches "$code" 'mount -o remount,nosuid,nodev,noexec,hidepid=2 /proc \|\|$' || return 1
  matches "$code" 'die "could not remount /proc with hidepid=2' || return 1
  matches "$code" '^    harden_proc_utility$' || return 1
  matches "$code" '^  utility_unit_dropin "/etc/systemd/system/ci-dockerd@\$idx\.service\.d" dockerd \|\| return 1$' || return 1
  matches "$code" '^  utility_unit_dropin "/etc/systemd/system/ci-runner@\$idx\.service\.d" runner \|\| return 1$' || return 1
  body=$(extract_fn "$1" utility_unit_dropin)
  [ -n "$body" ] || return 1
  root=$(mktemp -d) || return 1
  ( UTILITY=true; eval "$body"; utility_unit_dropin "$root/r" runner; utility_unit_dropin "$root/d" dockerd ) || okk=1
  grep -qx 'ProtectProc=invisible' "$root/r/30-utility.conf" 2>/dev/null || okk=1
  grep -qx 'ProtectProc=invisible' "$root/d/30-utility.conf" 2>/dev/null || okk=1
  grep -q '^UnsetEnvironment=CI_SHARED_INFRA_ADDR ' "$root/r/30-utility.conf" 2>/dev/null || okk=1
  ! grep -q UnsetEnvironment "$root/d/30-utility.conf" 2>/dev/null || okk=1
  # #1637: a /dev/shm of each unit's own, writable by the slot user, in BOTH
  # units -- PrivateTmp does not cover it, and the host's is shared by every slot
  grep -qx 'TemporaryFileSystem=/dev/shm:mode=1777,nosuid,nodev' "$root/r/30-utility.conf" 2>/dev/null || okk=1
  grep -qx 'TemporaryFileSystem=/dev/shm:mode=1777,nosuid,nodev' "$root/d/30-utility.conf" 2>/dev/null || okk=1
  # a pool host carries no drop-in, even one a previous utility boot left
  # shellcheck disable=SC2034  # read by the eval'd utility_unit_dropin body
  ( UTILITY=false; eval "$body"; utility_unit_dropin "$root/r" runner ) || okk=1
  [ ! -e "$root/r/30-utility.conf" ] || okk=1
  rm -rf -- "$root"
  [ "$okk" = 0 ] || return 1
  # B2 (#249), on EVERY host: no slot reaches a sibling's address directly, and
  # the drop sits BELOW the band accept (so the band survives on a pool host)
  # and above the per-veth accepts (inserted before the first that exists).
  net=$(extract_fn "$1" setup_slot_networking | grep -vE '^[[:space:]]*#')
  matches "$net" 'iptables -w -I FORWARD "\$below" -s 10\.99\.0\.0/16 -d 10\.99\.0\.0/16 -j DROP' || return 1
  matches "$net" 'iptables -w -A FORWARD -s 10\.99\.0\.0/16 -d 10\.99\.0\.0/16 -j DROP' || return 1
  matches "$net" "-\\[io\\] cis\\[0-9\\]\\+ -j ACCEPT" || return 1
  [ "$(printf '%s\n' "$net" | grep -nE 'ctstate DNAT --ctorigdst' | head -n1 | cut -d: -f1)" -lt \
    "$(printf '%s\n' "$net" | grep -nE -- '-d 10\.99\.0\.0/16 -j DROP' | head -n1 | cut -d: -f1)" ] || return 1
  ! matches "$(printf '%s\n' "$net" | grep -B3 -- '-d 10\.99\.0\.0/16 -j DROP')" 'UTILITY' || return 1
  # B3: no band on a utility host -- no reservation, forward accept, DNAT or hairpin
  matches "$code" '^  \[ "\$UTILITY" = true \] \|\| case ",\$reserved," in$' || return 1
  # harden_proc, the band's reservation+accept, its DNAT+hairpin, the loop's
  # runner record, main's bind loop and install_pin_hold's skip (#1639) -- and
  # nothing else turns on it
  counts "$code" '^  if \[ "\$UTILITY" = true \]; then$' 6 || return 1
  matches "$code" '^  elif \[ -n "\$baddr" \]; then$' || return 1
  matches "$code" '^  elif \[ -n "\$addr" \]; then$' || return 1
  # B4: every slot bound, fail-closed, before anything is provisioned in it
  matches "$code" 'bind_slot "\$i" "\$\(slot_repo "\$i"\)" \|\| die' || return 1
  [ "$(printf '%s\n' "$code" | grep -nE 'bind_slot "\$i"' | cut -d: -f1)" -lt \
    "$(printf '%s\n' "$code" | grep -nE 'provision_slot_user "\$i" \|\| die' | cut -d: -f1)" ] || return 1
  matches "$code" 'for d in "\$SLOT_ROOT/\$idx" "\$SLOT_ROOT/\.reset/\$idx" "\$SLOT_STATE/\$idx" "\$CACHE_SLOTS/\$idx" "\$SLOT_HOME_BASE/\$u"; do' || return 1
  # the loop records its runner on a utility host, so a rebind can withdraw it
  matches "$code" 'mv -f "\$SLOT_BINDING_DIR/\$idx\.runner\.tmp" "\$SLOT_BINDING_DIR/\$idx\.runner"' || return 1
  matches "$code" 'SLOT_REPOS SLOT_LABEL_SETS UTILITY SLOT_BINDING_DIR SLOT_ROOT$' || return 1
  # ci-cache-seed=off skips every shared cache
  matches "$code" '^  if \[ "\$CACHE_SEED" = off \]; then$' || return 1
  # a utility host with no per-slot repositories never boots
  matches "$code" 'die "ci-utility=true but ci-slot-repos is empty' || return 1
  matches "$code" 'die "ci-slot-repos/ci-slot-labels are set but ci-utility is not true' || return 1
  return 0
}

if has_utility_isolation "$SCRIPT"; then
  ok
else
  bad "a utility host's slots are not isolated from each other -- /proc readable, a sibling's address reachable, the band published, or a rebind that keeps the last repository's tree (#1635)"
fi

# NO PIN HOLD ON A UTILITY HOST (#1639): its run-status check mints for the
# host's nominal repository, and nothing there needs a run kept on one host. The
# pool path is has_pin_hold's; this is only the utility skip, and its ordering.
utility_has_no_pin_hold() { # <file>
  local body dis code gate gl sl
  body=$(extract_fn "$1" install_pin_hold | grep -vE '^[[:space:]]*#')
  dis=$(extract_fn "$1" disable_pin_hold | grep -vE '^[[:space:]]*#')
  code=$(code_of "$1")
  [ -n "$body" ] && [ -n "$dis" ] || return 1
  # the skip is the whole block, fatal, and RETURNS before anything is written
  gate=$(printf '%s\n' '  if [ "$UTILITY" = true ]; then' '    disable_pin_hold || return 1' '    return 0' '  fi')
  case "$body" in *"$gate"*) : ;; *) return 1 ;; esac
  gl=$(printf '%s\n' "$body" | grep -nF '    disable_pin_hold || return 1' | head -n1 | cut -d: -f1)
  sl=$(printf '%s\n' "$body" | grep -nF 'cat >/opt/ci/job-hooks/pin-hold.sh' | head -n1 | cut -d: -f1)
  [ -n "$gl" ] && [ -n "$sl" ] && [ "$gl" -lt "$sl" ] || return 1
  # the drop-in, the helper and the sweep are REMOVED, and a drop-in that
  # survives the removal stops the boot
  matches "$dis" 'rm -f -- /etc/sudoers\.d/ci-pin-hold /usr/local/bin/ci-pin-hold \\$' || return 1
  matches "$dis" '/opt/ci/job-hooks/pin-hold\.sh /opt/ci/job-hooks/pin-run-status\.sh \\$' || return 1
  matches "$dis" '^  \[ ! -e /etc/sudoers\.d/ci-pin-hold \] \|\| return 1$' || return 1
  matches "$dis" '^  systemctl disable --now ci-pin-sweep\.timer ' || return 1
  # and the job hook renews nothing there
  matches "$code" "^  \\[ \"\\\$UTILITY\" != true \\] \\|\\| renew=': # no pin hold on a utility host \\(#1639\\)'$" || return 1
  return 0
}

if utility_has_no_pin_hold "$SCRIPT"; then
  ok
else
  bad "a utility host installs the pin hold or keeps its sudoers drop-in -- its run-status check asks about the host's nominal repository, not the slot's (#1639)"
fi

mutate "utility host installs the pin hold"   '/^install_pin_hold() {/,/^}/s@^  if \[ "\$UTILITY" = true \]; then$@  if [ "$UTILITY" = false ]; then@' utility_has_no_pin_hold
mutate "utility pin-hold skip not fatal"      's@^    disable_pin_hold || return 1$@    disable_pin_hold@' utility_has_no_pin_hold
mutate "utility pin-hold skip falls through"  '/^install_pin_hold() {/,/^}/s@^    return 0$@    :@' utility_has_no_pin_hold
mutate "the pin-hold sudoers drop-in survives" 's@rm -f -- /etc/sudoers.d/ci-pin-hold /usr/local/bin@rm -f -- /usr/local/bin@' utility_has_no_pin_hold
mutate "a surviving drop-in is ignored"       's@^  \[ ! -e /etc/sudoers.d/ci-pin-hold \] || return 1$@  true@' utility_has_no_pin_hold
mutate "the utility job hook still renews"    's@^  \[ "\$UTILITY" != true \] || renew=@  true || renew=@' utility_has_no_pin_hold
mutate "utility units share the host /dev/shm" '/^    printf .TemporaryFileSystem=\/dev\/shm/d' has_utility_isolation
mutate "the private /dev/shm not slot-writable" 's@TemporaryFileSystem=/dev/shm:mode=1777,nosuid,nodev@TemporaryFileSystem=/dev/shm@' has_utility_isolation
mutate "only the runner gets a private /dev/shm" "s@^    printf 'TemporaryFileSystem=@    [ \"\$2\" = runner ] \\&\\& printf 'TemporaryFileSystem=@" has_utility_isolation

mutate "a mint falls back to the host repo"  's@^  \[ -n "\$repo" \] || { log "slot \$idx: mint_jit was not told@  repo=${repo:-$REPO}; [ -n "$repo" ] || { log "slot $idx: mint_jit was not told@' slot_repo_binding_behaves
mutate "a delete falls back to the host repo" 's@local code repo="\${2:-}" again@local code repo="${2:-$REPO}" again@' slot_repo_binding_behaves
mutate "the token ignores the slot repo"     's@^  gh_token_cached register "\$repo" || return 1$@  gh_token_cached register || return 1@' slot_repo_binding_behaves
mutate "the JIT url ignores the slot repo"   's@repos/\$OWNER/\$repo/actions/runners/generate-jitconfig@repos/$OWNER/$REPO/actions/runners/generate-jitconfig@' slot_repo_binding_behaves
mutate "the loop withdraws in the host repo" 's@delete_runner "\$id" "\$SLOT_REPO" || true$@delete_runner "$id" "$REPO" || true@' slot_repo_binding_behaves
mutate "every slot one repo"                 '/^slot_repo() {/,/^}/s@^  if \[ -n "\${SLOT_REPOS:-}" \]; then$@  if false; then@' slot_repo_binding_behaves
mutate "slot labels go on every slot"        's@extra=\$(slot_field "\$SLOT_LABEL_SETS" .;. "\$1")@extra=$(printf %s "$SLOT_LABEL_SETS" | tr ";" ",")@' slot_repo_binding_behaves
mutate "a rebind keeps the cache"            's@ "\$CACHE_SLOTS/\$idx" "\$SLOT_HOME_BASE/\$u"; do@ "$SLOT_HOME_BASE/$u"; do@' bind_slot_behaves
mutate "a rebind keeps the daemon data"      's@ "\$SLOT_STATE/\$idx" "\$CACHE_SLOTS@ "$CACHE_SLOTS@' bind_slot_behaves
mutate "a rebind keeps the old runner"       '/^bind_slot() {/,/^}/s@    delete_runner "\$oldid" "\$old" || {@    true || {@' bind_slot_behaves
mutate "the binding is written first"        '/^bind_slot() {/,/^}/s@^  \[ "\$old" = "\$repo" \] && return 0$@  [ "$old" = "$repo" ] \&\& return 0; printf "%s\\n" "$repo" >"$f"@' bind_slot_behaves
mutate "an unrecorded slot is trusted"       '/^bind_slot() {/,/^}/s@^  \[ -f "\$f" \] && old=\$(head -n1 "\$f")$@  old=$repo@' bind_slot_behaves
mutate "utility /proc left open"             's@hidepid=2 /proc ||$@hidepid=0 /proc ||@' has_utility_isolation
mutate "utility /proc failure ignored"       's@die "could not remount /proc with hidepid=2@log "could not remount /proc with hidepid=2@' has_utility_isolation
mutate "the runner unit keeps /proc"         '/utility_unit_dropin "\/etc\/systemd\/system\/ci-runner@/d' has_utility_isolation
mutate "the drop-in stays on a pool host"    '/^utility_unit_dropin() {/,/^}/s@^    rm -f -- "\$f"$@    :@' has_utility_isolation
mutate "siblings reach each other"           '/-d 10\.99\.0\.0\/16 -j DROP/d' has_utility_isolation
mutate "utility host publishes the band"     's@^  \[ "\$UTILITY" = true \] || case ",\$reserved," in$@  case ",$reserved," in@' has_utility_isolation
mutate "utility host DNATs the band"         's@^  elif \[ -n "\$addr" \]; then$@  fi; if [ -n "$addr" ]; then@' has_utility_isolation
mutate "slots provisioned before the wipe"   '/bind_slot "\$i" "\$(slot_repo "\$i")" || die/d' has_utility_isolation
mutate "the cache seeded anyway"             's@^  if \[ "\$CACHE_SEED" = off \]; then$@  if false; then@' has_utility_isolation
mutate "the runner id never recorded"        's@SLOT_REPOS SLOT_LABEL_SETS UTILITY SLOT_BINDING_DIR SLOT_ROOT$@SLOT_REPOS SLOT_LABEL_SETS SLOT_ROOT@' has_utility_isolation

# --- no comment in an UNQUOTED heredoc may spell a live backtick --------------
#
# Everything this script installs is written by heredocs, and most of them are
# unquoted because they interpolate a Terraform value. In one of those a
# backtick is not punctuation, it is a command substitution: a comment reading
# `docker ps` timing out RUNS docker ps while the file is being written -- at
# boot, as root. The habit that produces it is ordinary markdown, two commits
# have now shipped it, and a reviewer's eye slides straight over a comment.
#
# The rule is mechanical, so the check is too: inside an unquoted heredoc every
# backtick is escaped. A quoted heredoc is exempt, nothing in it expands. This
# found eleven live ones the day it was written.
_live=$(awk -v SQ="'" '
  BEGIN { inhd = 0; BT = sprintf("%c", 96); BS = sprintf("%c", 92) }
  inhd == 0 {
    p = index($0, "<<")
    if (p > 0) {
      rest = substr($0, p + 2)
      sub(/^-/, "", rest)
      sub(/^[ 	]+/, "", rest)
      q = 0
      if (substr(rest, 1, 1) == SQ) { q = 1; rest = substr(rest, 2) }
      if (match(rest, /^[A-Za-z_][A-Za-z0-9_]*/)) {
        delim = substr(rest, 1, RLENGTH)
        inhd = 1
      }
    }
    next
  }
  { line = $0; sub(/^[ 	]+/, "", line); sub(/[ 	]+$/, "", line) }
  line == delim { inhd = 0; next }
  q == 0 {
    # `$(` is the rarer mistake because it reads like code and gets escaped by
    # reflex -- and it is the worse one when it happens, since a substitution
    # that SUCCEEDS produces no output, no failure and no trace that it ran. But
    # it is ALSO the idiom that renders a computed value into a unit file
    # (`Environment=CI_SLOT_VCPUS=$(( ... ))`, `NetworkNamespacePath=/run/netns/
    # $(slot_netns "$idx")`), which is deliberate and load-bearing. Flagging
    # those would make the gate cost more than it catches, and a gate that has
    # to be waived per line stops being read. So `$(` is judged in COMMENTS
    # only, which is where the mistake lives: #272 was a sentence, not a
    # command. Backticks stay strict everywhere -- no line in this tree wants
    # one at render time, so any is a mistake wherever it sits.
    iscomment = (substr(line, 1, 1) == "#")
    for (i = 1; i <= length($0); i++) {
      c = substr($0, i, 1)
      if (substr($0, i - 1, 1) == BS) continue
      if (c == BT) { print FNR; next }
      if (iscomment && c == "$" && substr($0, i + 1, 1) == "(") { print FNR; next }
    }
  }
' "$SCRIPT")
if [ -z "$_live" ]; then
  ok
else
  bad "an unescaped backtick or \$( inside an unquoted heredoc is a command substitution the boot would run, not prose -- line(s): ${_live//$'\n'/ }"
fi


# THE BOOT SCRIPT HAS TO FIT IN A METADATA VALUE.
#
# GCE caps one metadata value at 256 KiB. This script plus telemetry.sh crossed
# that on 2026-08-24 at about 271 KiB, and the way it presented is why the check
# is here rather than left to the apply: `terraform plan` was clean, the apply
# died with `Error 413 ... actual size 277764` inside an unattended nightly
# build, the pool kept its previous template, and three repositories ran a
# known-broken boot script for a day while every merged fix looked shipped.
#
# The module now ships the script gzipped inside a small wrapper, which is what
# this measures — the wrapper's own text is a rounding error next to the blob.
# A plan-time precondition in the module asserts the same thing for real; this
# is the copy that fails in CI, on the pull request that grows the script,
# instead of on a machine at 04:00.
#
# The threshold is under the cap on purpose. Terraform's `base64gzip` is Go's
# gzip at its DEFAULT level and this is whatever the runner's gzip defaults to,
# so the two numbers are close but not guaranteed equal; the margin is there so
# a compression-level difference can never be what decides whether the fleet
# boots.
_cap=262144
_margin=245760
_gz=$(cat "$HERE/../../modules/ci-runner-host-pool/scripts/telemetry.sh" "$SCRIPT" | gzip | base64 -w0 | wc -c)
if [ "$_gz" -lt "$_margin" ]; then
  ok
else
  bad "the gzipped boot script is ${_gz} characters as metadata; the budget is ${_margin} and GCE refuses anything over ${_cap}. Shorten host-startup.sh or move part of it onto the golden image -- past the cap this is an Error 413 at create time, on a plan that read clean."
fi

# --- ...and it must arrive as many lines, not one -----------------------------
#
# Being under the cap is not sufficient, and the line is the worse half. A
# metadata value holding ONE line of six figures is accepted when the instance
# template is created and then breaks every instance built from that template,
# about two minutes in, with `Internal error` or `The service is currently
# unavailable` -- naming neither metadata nor a script. Measured 2026-08-26 in
# 2026-08-26: five failures from the fleet's controller template, and a first-try
# boot from the same template with the base64 body folded to 76 columns. Three
# controller MIGs stuck at `creating: 1` for days is what it cost. See #434.
_main="$HERE/../../modules/ci-runner-host-pool/main.tf"
# The Terraform expression VERBATIM, so the single quotes are the point: the
# `${...}` here is HCL interpolation that has to reach main.tf unexpanded.
# shellcheck disable=SC2016
_fold='join("\n", regexall(".{1,${local.b64_fold_columns}}", base64gzip(local.host_startup_source)))'
if grep -qF "$_fold" "$_main"; then
  ok
else
  bad "local.host_startup_gz is not folded. base64gzip returns one line, and a metadata value carrying one enormous line creates the template and then fails every instance made from it with an unexplained Internal error. Write it as: ${_fold}"
fi
if grep -qF 'line if length(line) > 4096' "$_main"; then
  ok
else
  bad "the module no longer refuses a boot script with a line over 4096 characters at plan time, so an unfolded blob would reach a template again -- green apply, and every instance created from it fails two minutes in."
fi

# --- the baked Actions tool cache --------------------------------------------
#
# The third silent failure in this file, and it is silent in a way the other two
# are not: every part of it can be wrong while the host boots clean, serves jobs
# and passes every other gate here. `actions/setup-node` responds to a tool cache
# it cannot use by DOWNLOADING — no error, no warning, just the ~21s per job this
# layer was added to remove (#962: 215s of 637s of job wall time on one consumer's
# 11-job run).
#
# So "the image got bigger and CI did not get faster" is the whole failure mode,
# and there is no host-side symptom to alert on. It is pinned here instead.
has_baked_tool_cache() { # <file>
  local code joined flat
  code=$(code_of "$1")
  joined=$(joined_code_of "$1")
  # Line order matters twice below, and a predicate over a folded single line is
  # how that is expressed without parsing the file.
  flat=$(printf '%s' "$code" | tr '\n' '@')

  # 1. THE LOCATION, which is the entire defect being fixed. The runner's default
  #    tool cache is `<work>/_tool`, inside the tree slot-reset.sh empties between
  #    jobs, so the download is repaid per slot per job. The seeded cache has to
  #    sit under $CACHE_SLOTS — outside every slot's _work — and the env vars have
  #    to name that path and not a path under $SLOT_ROOT.
  matches "$code" '^TOOL_CACHE_MASTER="/opt/ci-tool-cache"$'              || return 1
  matches "$code" '^SLOTS_DIR="\$CACHE_SLOTS"$'                           || return 1
  matches "$code" 'dst="\\\$SLOTS_DIR/\\\$idx"'                           || return 1
  matches "$code" 'tools="\\\$dst/\\\$NAME"'                              || return 1
  matches "$code" '^Environment=RUNNER_TOOL_CACHE=\$c/\$TOOL_CACHE_NAME$' || return 1
  ! matches "$code" 'RUNNER_TOOL_CACHE=.*SLOT_ROOT'                       || return 1
  ! matches "$code" 'RUNNER_TOOL_CACHE=.*_work'                           || return 1
  #    ...and corepack is pointed INTO that tree, where the image's
  #    `corepack v1 pnpm` row seeds the pinned pnpm. Left at its default
  #    ($HOME/.cache/node/corepack, replaced at every job) every job fetches pnpm
  #    from the registry, which is what failed six jobs at once on 2026-12-21.
  matches "$code" '^Environment=COREPACK_HOME=\$c/\$TOOL_CACHE_NAME/corepack$' || return 1

  # 2. THE MARKER. @actions/tool-cache's find() tests for
  #    `<tool>/<version>/<arch>` AND a sibling `<arch>.complete`, and treats a
  #    missing marker as a miss. A seeded runtime without it is a directory
  #    setup-node walks straight past on its way to github.com — the layer costs
  #    image size and buys nothing, which is exactly the shape that gets shipped.
  matches "$code" ': >"\\\$stage/\\\$tool/\\\$version/\\\$arch\.complete"' || return 1

  # 3. THE VARIABLES REACH THE UNIT. Computed and never interpolated is a whole
  #    layer that silently does nothing — the same hole item 3 of
  #    has_turbo_cache pins for TURBO_ENV.
  matches "$code" 'TOOL_ENV=\$\(tool_cache_env "\$idx"\)'                 || return 1
  matches "$code" '^\$TOOL_ENV$'                                          || return 1

  # 4. THE ARCHIVE IS VERIFIED BEFORE IT IS EXTRACTED INTO EVERY SLOT, on every
  #    seed and not once per boot. This tree is extracted and then EXECUTED by
  #    every slot on the host, and /opt survives a reset, so the digest the image
  #    recorded is the only thing that says the bytes are still the bytes the
  #    build vouched for.
  matches "$joined" 'sha256sum -c --quiet SHA256SUMS'                     || return 1
  matches "$joined" 'refusing \\\$MASTER: SHA256SUMS does not verify'     || return 1
  #    ...refused outright if anything in the master is not root-owned and
  #    unwritable by a slot...
  matches "$joined" '! -user root -o -perm /022'                          || return 1
  #    ...and the two lists are cross-checked, because `sha256sum -c` verifies the
  #    files SHA256SUMS names while the loop extracts the files MANIFEST names.
  #    Nothing else ties them together, so a manifest row naming an archive no
  #    digest covers would be extracted on every slot with a clean boot log.
  matches "$joined" 'grep -qF "  \\\$archive" "\\\$MASTER/SHA256SUMS"'    || return 1
  #    A digest authenticates whatever was pinned and says nothing about what it
  #    CONTAINS: as root, tar restores recorded modes, so a setuid file in a tree
  #    an unprivileged slot owns and executes is local root.
  matches "$joined" '\-\-no-same-permissions'                            || return 1
  matches "$joined" '\-perm /6000'                                        || return 1

  # 5. ROOT NEVER OPERATES INSIDE A NAMESPACE A SLOT OWNS. The staging tree is
  #    root-owned for the whole of its life and published by rename; the slot is
  #    given ownership only once nothing more will be created in it. Same rule the
  #    dependency-cache section states, same ordering as seed_slot_cache.
  matches "$code" 'chown -R "\\\$u:\\\$u" "\\\$stage"'                    || return 1
  matches "$code" 'mv -T "\\\$stage" "\\\$tools"'                         || return 1
  # The chown must come BEFORE the publish: a tree handed to the slot after it is
  # already reachable at its final name is a window, not an atomic publish.
  matches "$flat" 'chown -R "\\\$u:\\\$u" "\\\$stage"([^@]*@){1,4}[^@]*mv -T "\\\$stage" "\\\$tools"' || return 1

  # 6. IT IS RE-SEEDED AT EVERY JOB BOUNDARY, and this is the assertion that makes
  #    the whole layer safe rather than merely fast. The tree is deliberately
  #    outside the swept `_work`, which makes it the first slot-writable tree of
  #    directly-EXECUTED binaries to outlive a job: before this existed, a job that
  #    rewrote `bin/node` lost it when `_work` was renamed away. Replacing the tree
  #    from the verified master at the reset boundary is what restores that bound,
  #    and a regression to "bless whatever the slot left behind" would otherwise
  #    pass every other check in this file.
  matches "$code" '/opt/ci/job-hooks/seed-tool-cache\.sh "\\\$idx"'       || return 1
  matches "$flat" 'case "\\\$stage" in@[^@]*completed\|boot\)@.*/opt/ci/job-hooks/seed-tool-cache\.sh "\\\$idx"' || return 1
  # And the slot's own copy is moved aside BEFORE the master is read, so that
  # "could not verify the master" does not leave a job's leftovers in place for the
  # next job to execute. That ordering is the difference between failing open and
  # failing into the one state this is guarding against.
  matches "$flat" 'mv -T "\\\$tools" "\\\$prev"[^@]*@.*\[ ! -d "\\\$MASTER" \]' || return 1
  # Failing open has to be ARRANGED, because the fail-open state is not the absent
  # one: the unit already carries RUNNER_TOOL_CACHE, and a missing directory under
  # root-owned $CACHE_SLOTS/<idx> makes setup-node fail the job with EACCES instead
  # of downloading. An empty slot-owned directory is what "download it" looks like.
  matches "$code" '^ensure_empty\(\) \{'                                  || return 1
  matches "$joined" 'trap .rc=\\\$\?; \[ "\\\$rc" = 0 \] \|\| ensure_empty' || return 1
  # The seeder is root-owned and not readable or writable by a slot: it extracts
  # archives into every slot on the host.
  matches "$code" 'chown root:root /opt/ci/job-hooks/seed-tool-cache\.sh' || return 1
  matches "$code" 'chmod 0700 /opt/ci/job-hooks/seed-tool-cache\.sh'      || return 1

  # 7. A MISS IS NOT SILENT. The sweep reports any runtime a JOB wrote into the
  #    slot's tool cache that the image did not bake — which, because the seeded
  #    cache is the only other thing in there, is precisely the set of misses.
  #    This is the only signal that distinguishes "the pin holds" from "the pin
  #    drifted and nothing changed", because nothing on the host reads workflows.
  matches "$code" 'TOOL CACHE MISS'                                       || return 1
  matches "$code" 'MANIFEST'                                              || return 1
  #    It is a report over names a SLOT chose, so it is bounded and sanitised: the
  #    count of markers is the job's to pick, and a raw name in a root-emitted log
  #    line can be shaped to forge a second line.
  matches "$joined" '\-gt 32'                                             || return 1
  matches "$code" 'safe "\\\$t_tool"'                                     || return 1

  # 8. THE TWO CACHES CANNOT COLLIDE. A `tools` dependency cache and the tool cache
  #    would be one directory seeded twice, and whichever ran second would publish
  #    its content under the other's name.
  matches "$joined" '\[ "\$d" = "\$TOOL_CACHE_NAME" \]'                   || return 1

  # 9. IT NEVER TAKES THE HOST DOWN. A tool cache that refuses to register agents
  #    has turned a speed layer into an outage; a host without one is merely as
  #    slow as every host was before it existed.
  ! matches "$joined" 'provision_tool_cache \|\| die'                     || return 1
  matches "$code" 'provision_tool_cache \|\| true'                        || return 1
}

if has_baked_tool_cache "$SCRIPT"; then
  ok
else
  bad "the baked tool cache is mis-wired — seeded inside the tree the sweep empties, missing the .complete marker find() tests for, pointed at by variables that never reach the unit, extracted unverified, published non-atomically, NOT REBUILT at the job boundary (so one job's rewritten bin/node runs in the next), or fatal at boot. Every one of those presents as a host that boots clean and downloads its runtime anyway, which is the failure this layer exists to end (#962)"
fi

# The pin, and the one thing about it that can be checked without a host: the
# version the image bakes is an exact X.Y.Z. setup-node looks the version up as a
# directory NAME, so a major-only value like "24" bakes a tree nothing ever finds
# — a silent no-op with the image-size cost still paid.
_pkr="$HERE/../../packer/ci-host-image.pkr.hcl"
_pin=$(sed -n '/variable "tool_cache_node_version"/,/^}/p' "$_pkr" | sed -n 's/^  default     = "\(.*\)"$/\1/p')
if printf '%s' "$_pin" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
  ok
else
  bad "packer's tool_cache_node_version default is '${_pin:-<unreadable>}', which is not an exact X.Y.Z. setup-node resolves the version as a directory name, so anything else bakes a runtime no job ever finds and the download stays."
fi
_sha=$(sed -n '/variable "tool_cache_node_sha256"/,/^}/p' "$_pkr" | sed -n 's/^  default     = "\(.*\)"$/\1/p')
if printf '%s' "$_sha" | grep -qE '^[0-9a-f]{64}$'; then
  ok
else
  bad "packer's tool_cache_node_sha256 default is not a 64-character hex digest, so the baked archive is verified against nothing and a version bumped without its digest fails the image build as what looks like a network error."
fi

# The pnpm pin, the same two checks: corepack resolves `packageManager: pnpm@X.Y.Z`
# as a directory NAME, and the digest is what the bake compares corepack's own
# recorded hash against. And the row: the seeder lands an archive at
# `<tools>/<tool>/<version>/<arch>`, so only `corepack v1 pnpm` puts it where
# corepack reads `$COREPACK_HOME/v1/pnpm/<version>`.
_ppin=$(sed -n '/variable "tool_cache_pnpm_version"/,/^}/p' "$_pkr" | sed -n 's/^  default     = "\(.*\)"$/\1/p')
_psha=$(sed -n '/variable "tool_cache_pnpm_sha512"/,/^}/p' "$_pkr" | sed -n 's/^  default     = "\(.*\)"$/\1/p')
if printf '%s' "$_ppin" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' \
   && printf '%s' "$_psha" | grep -qE '^[0-9a-f]{128}$' \
   && grep -qF 'corepack\tv1\tpnpm\t%s' "$_pkr" \
   && grep -qF 'tar -C \"$T/home/v1\"' "$_pkr" \
   && grep -qF 'COREPACK_ENABLE_NETWORK=0 corepack \"pnpm@$P\" --version' "$_pkr"; then
  ok
else
  bad "packer's pnpm bake is mis-wired: tool_cache_pnpm_version '${_ppin:-<unreadable>}' is not X.Y.Z, tool_cache_pnpm_sha512 is not 128 hex, the MANIFEST row is not 'corepack v1 pnpm', the archive is not rooted at v1/pnpm, or the bake no longer proves pnpm runs with the network off. Any of those ships an image whose jobs still fetch pnpm from the registry (#1911)."
fi

# --- mutation cases: prove the checks above can actually fail ------------------
mutate "tool cache back inside the swept _work" \
  's|^TOOL_CACHE_MASTER="/opt/ci-tool-cache"$|TOOL_CACHE_MASTER="/opt/ci/slots/_work/_tool"|' has_baked_tool_cache
mutate "the .complete marker dropped" \
  's@\.complete"@.written"@' has_baked_tool_cache
mutate "the variables never reach the unit" \
  's|^\$TOOL_ENV$|# $TOOL_ENV|' has_baked_tool_cache
mutate "the archive extracted unverified" \
  's|sha256sum -c --quiet SHA256SUMS|true SHA256SUMS|' has_baked_tool_cache
mutate "the master no longer has to be root-owned" \
  's|! -user root -o -perm /022|-newer /dev/null|' has_baked_tool_cache
mutate "a manifest row no digest covers is extracted anyway" \
  's@grep -qF@true@' has_baked_tool_cache
mutate "tar restores the recorded modes, setuid included" \
  's@ --no-same-permissions@@' has_baked_tool_cache
mutate "a setuid file in the baked archive is published" \
  's@-perm /6000@-newer /dev/null@' has_baked_tool_cache
mutate "the slot owns the staging tree before it is published" \
  's@^chown -R "\\\$u:\\\$u" "\\\$stage".*$@: ownership is handed over after the rename@' has_baked_tool_cache
mutate "the tool cache is never rebuilt at the job boundary" \
  's@/opt/ci/job-hooks/seed-tool-cache.sh "@/opt/ci/job-hooks/absent.sh "@' has_baked_tool_cache
mutate "the slot's own copy is kept when the master cannot be verified" \
  's@mv -T "\\\$tools" "\\\$prev"@true@' has_baked_tool_cache
mutate "a failed re-seed leaves no directory for the runner to use" \
  's@^ensure_empty@_unused_empty@' has_baked_tool_cache
mutate "a miss stops being reported" \
  's|TOOL CACHE MISS|tool cache note|' has_baked_tool_cache
mutate "the miss report is unbounded" \
  's@-gt 32@-lt 0@' has_baked_tool_cache
mutate "slot-chosen names go into the log raw" \
  's@safe "\\\$t_tool"@printf %s "\\\$t_tool"@' has_baked_tool_cache
mutate "the two caches may collide on one directory" \
  's@\[ "\$d" = "\$TOOL_CACHE_NAME" \]@false@' has_baked_tool_cache
mutate "corepack left at its per-job default home" \
  's@^Environment=COREPACK_HOME=.*$@# corepack uses its default@' has_baked_tool_cache
mutate "a tool cache problem takes the host down" \
  's@^  provision_tool_cache .*$@  provision_tool_cache || die "no tool cache"@' has_baked_tool_cache

mutate "apt auto-upgrades never turned off" \
  's@^  disable_apt_auto_upgrades$@  : disable_apt_auto_upgrades@' apt_auto_upgrades_off_behaves
mutate "apt auto-upgrades turned off after the slots start" \
  's@^  disable_apt_auto_upgrades$@  :@; s@^  install_baked_image_audit ||@  disable_apt_auto_upgrades\n  install_baked_image_audit ||@' apt_auto_upgrades_off_behaves
mutate "the upgrade timer left out" \
  's@^APT_AUTO_TIMERS="apt-daily.timer apt-daily-upgrade.timer"$@APT_AUTO_TIMERS="apt-daily.timer"@' apt_auto_upgrades_off_behaves
mutate "units stopped but not masked" \
  's@if systemctl mask "\$u"@if systemctl is-enabled "$u"@' apt_auto_upgrades_off_behaves
mutate "a missing unit fails the step" \
  "s@''|not-found) absent=\"\$absent \$u\"; continue ;;@''|not-found) return 1 ;;@" apt_auto_upgrades_off_behaves
mutate "an in-flight upgrade is killed instead of waited out" \
  's@while dpkg_busy && @while false \&\& @' apt_auto_upgrades_off_behaves
mutate "the in-flight wait is unbounded" \
  's@while dpkg_busy && \[ "\$waited" -lt "\$DPKG_LOCK_WAIT_SECONDS" \]; do@while dpkg_busy; do@' apt_auto_upgrades_off_behaves
mutate "apt's periodic config not zeroed" \
  's@APT::Periodic::Unattended-Upgrade "0";@APT::Periodic::Unattended-Upgrade "1";@' apt_auto_upgrades_off_behaves

# --- GitHub rate-limit pause (#1672) -------------------------------------------
#
# rate_limit_note / rate_limit_left are extracted and RUN against header dumps
# shaped like GitHub's answers, with the clock pinned, so what is asserted is
# the pause each answer actually produces. Then the wiring: both mints record a
# refusal, both generated scripts carry the helpers, and the slot loop reads the
# pause before it mints.
rate_limit_pause_behaves() { # <file>
  local f="$1" fns root code okk=0
  fns=$(for n in rate_limit_note rate_limit_left; do extract_fn "$f" "$n"; done)
  case "$fns" in *'rate_limit_note() {'*'rate_limit_left() {'*) : ;; *) return 1 ;; esac
  root=$(mktemp -d) || return 1
  # shellcheck disable=SC2329  # stubs are called by the eval'd bodies
  run() (
    # shellcheck disable=SC2034  # read by the eval'd bodies
    GH_RATE_FILE="${T_RATE:-$root/until}"
    log() { :; }
    date() { printf '%s\n' "${T_NOW:-1000000}"; }
    eval "$fns"
    "$@"
  )
  left() { T_NOW="${1:-1000000}" run rate_limit_left; }
  # PRIMARY LIMIT SPENT: paused until x-ratelimit-reset.
  printf 'HTTP/2 403\r\nx-ratelimit-remaining: 0\r\nx-ratelimit-reset: 1001200\r\n\r\n' >"$root/primary"
  run rate_limit_note 403 "$root/primary" "API rate limit exceeded for installation ID 1" || okk=1
  [ "$(left)" = 1200 ] || okk=1
  # ONLY EVER LATER: a shorter answer does not shorten the pause.
  printf 'HTTP/2 429\r\nretry-after: 40\r\n\r\n' >"$root/short"
  run rate_limit_note 429 "$root/short" "" || okk=1
  [ "$(left)" = 1200 ] || okk=1
  # OVER: the pause ends at its time, and a file that does not parse is none.
  [ "$(left 1001200)" = 0 ] || okk=1
  rm -f "$root/until"
  # RETRY-AFTER wins over the budget headers.
  printf 'HTTP/2 403\r\nx-ratelimit-remaining: 0\r\nx-ratelimit-reset: 1003000\r\nRetry-After: 90\r\n\r\n' >"$root/after"
  run rate_limit_note 403 "$root/after" "You have exceeded a secondary rate limit" || okk=1
  [ "$(left)" = 90 ] || okk=1
  rm -f "$root/until"
  # SECONDARY LIMIT WITH NO HEADER: the message alone pauses 60s.
  printf 'HTTP/2 403\r\n\r\n' >"$root/bare"
  run rate_limit_note 403 "$root/bare" "You have exceeded a secondary rate limit. Please wait" || okk=1
  [ "$(left)" = 60 ] || okk=1
  rm -f "$root/until"
  # BOUNDS: a reset in the past still waits 30s; one days away waits 65 min.
  printf 'x-ratelimit-remaining: 0\r\nx-ratelimit-reset: 999000\r\n' >"$root/past"
  run rate_limit_note 403 "$root/past" "" || okk=1
  [ "$(left)" = 30 ] || okk=1
  rm -f "$root/until"
  printf 'x-ratelimit-remaining: 0\r\nx-ratelimit-reset: 9999999\r\n' >"$root/far"
  run rate_limit_note 403 "$root/far" "" || okk=1
  [ "$(left)" = 3900 ] || okk=1
  rm -f "$root/until"
  # NOT A RATE LIMIT: a permission 403 with budget left, or a 500, pauses nothing.
  printf 'x-ratelimit-remaining: 4000\r\nx-ratelimit-reset: 1001200\r\n' >"$root/perm"
  run rate_limit_note 403 "$root/perm" "Resource not accessible by integration" && okk=1
  run rate_limit_note 500 "$root/primary" "API rate limit exceeded" && okk=1
  run rate_limit_note 403 /dev/null "Bad credentials" && okk=1
  [ ! -e "$root/until" ] || okk=1
  [ "$(left)" = 0 ] || okk=1
  printf 'garbage\n' >"$root/until"
  [ "$(left)" = 0 ] || okk=1
  # A PAUSE THAT CANNOT BE WRITTEN IS NOT A PAUSE (#1674): false, so no caller
  # logs "pauses registering for 0s" over a pause that was never recorded.
  T_RATE="$root/missing/until" run rate_limit_note 403 "$root/primary" "API rate limit exceeded" 2>/dev/null && okk=1
  rm -rf -- "$root"
  [ "$okk" = 0 ] || return 1

  code=$(code_of "$f")
  # both mints dump the headers and hand a 403/429 to the note
  counts "$code" 'curl "\$\{CURL_TIMEOUTS\[@\]\}" -sS -X POST -D "\$hdr" -w' 2 || return 1
  # ...and so does the installed pin-run-status GET (#1674)
  counts "$code" '403 \| 429\) rate_limit_note "\$code" "\$hdr" "\$msg"' 3 || return 1
  # both generated scripts carry the helpers and the file they share
  matches "$code" '^    declare -f rate_limit_note rate_limit_left$' || return 1
  matches "$code" 'declare -f log safe_for_log gh_token rate_limit_note rate_limit_left$' || return 1
  counts "$code" '[[:space:]]GH_RATE_FILE$' 2 || return 1
  # the loop reads the pause BEFORE it mints, sleeps in short steps, jitters
  matches "$code" '^  rl=\$\(rate_limit_left\)$' || return 1
  matches "$code" '^  if \[ "\$rl" -gt 0 \]; then$' || return 1
  matches "$code" 'if \[ "\$rl" -gt 15 \]; then sleep 15; else sleep \$\(\(rl \+ RANDOM % 60\)\); fi' || return 1
  [ "$(printf '%s\n' "$code" | grep -nE '^  rl=\$\(rate_limit_left\)$' | cut -d: -f1)" -lt \
    "$(printf '%s\n' "$code" | grep -nE '^  if ! mint_jit "\$idx"' | cut -d: -f1)" ] || return 1
  # an idle withdraw does not spend the budget while paused
  matches "$code" '^  \[ "\$\(rate_limit_left\)" = 0 \] \|\| return 1$' || return 1
  return 0
}

if rate_limit_pause_behaves "$SCRIPT"; then
  ok
else
  bad "a slot does not pause on GitHub's rate limit -- every slot retries a spent App installation every 30s, the limit never recovers and no runner registers for the hour (#1672)"
fi

mutate "the reset header ignored"        's@until=\$reset$@until=$((now + 60))@' rate_limit_pause_behaves
mutate "retry-after ignored"             's@^    until=\$((now + after))$@    until=$((now + 60))@' rate_limit_pause_behaves
mutate "the pause can shorten"           's@\[ "\$until" -gt \$((now + cur)) \] || return 0@true@' rate_limit_pause_behaves
mutate "no lower bound"                  's@|| until=\$((now + 30))@|| :@' rate_limit_pause_behaves
mutate "no upper bound"                  's@|| until=\$((now + 3900))@|| :@' rate_limit_pause_behaves
mutate "every 403 is a rate limit"       's@\*) until=\$((now + 60)) ;; \*) return 1 ;; esac@*) until=$((now + 60)) ;; *) until=$((now + 60)) ;; esac@' rate_limit_pause_behaves
mutate "a 500 is a rate limit"           's@^  case "\$code" in 403 | 429) ;; \*) return 1 ;; esac$@  :@' rate_limit_pause_behaves
mutate "the loop never reads the pause"  's@^  if \[ "\$rl" -gt 0 \]; then$@  if false; then@' rate_limit_pause_behaves
mutate "the loop sleeps without jitter"  's@sleep \$((rl + RANDOM % 60))@sleep "$rl"@' rate_limit_pause_behaves
mutate "a mint records nothing"          '0,/403 | 429) rate_limit_note/s@403 | 429) rate_limit_note@403 | 429) false@' rate_limit_pause_behaves
mutate "the slot loop lacks the helpers" 's@^    declare -f rate_limit_note rate_limit_left$@    :@' rate_limit_pause_behaves
mutate "an idle withdraw ignores the pause" 's@^  \[ "\$(rate_limit_left)" = 0 \] || return 1$@  :@' rate_limit_pause_behaves
mutate "the loop is not told where the pause lives" 's@^    declare -p GH_RATE_FILE$@    :@' rate_limit_pause_behaves
mutate "an unwritten pause reads as recorded" '/log "could not record the GitHub rate-limit pause"/{n;s@^    return 1$@    :@}' rate_limit_pause_behaves

# --- the run-status GET records a pause too (#1674) ----------------------------
#
# The body of the installed pin-run-status.sh is extracted from its heredoc and
# RUN with the mint and curl stubbed: a 403/429 hands the status, the header dump
# curl wrote and the message to rate_limit_note; any other refusal does not.
pin_run_status_pauses() { # <file>
  local body root
  body=$(awk '/^install_pin_run_status\(\) \{/ { f = 1 } f && /^    cat <<.EOF.$/ { on = 1; next } on && /^EOF$/ { exit } on { print }' "$1")
  case "$body" in *'actions/runs/'*) : ;; *) return 1 ;; esac
  root=$(mktemp -d) || return 1
  prs() { # <http code> -- the installed script, asked about run 123
    T_CODE="$1" T_ROOT="$root" bash -c '
      set -uo pipefail
      OWNER=own REPO=r CURL_TIMEOUTS=()
      log() { :; }
      safe_for_log() { printf %s "$1"; }
      gh_token() { printf tok; }
      rate_limit_left() { printf 42; }
      rate_limit_note() { printf "%s|%s|%s\n" "$1" "$(tr -d "\r\n" <"$2" 2>/dev/null)" "$3" >>"$T_ROOT/notes"; return 0; }
      curl() {
        local a prev=""
        for a; do [ "$prev" = -D ] && printf "x-ratelimit-remaining: 0\r\n" >"$a"; prev=$a; done
        printf "{\"message\":\"API rate limit exceeded\"}\n%s" "$T_CODE"
      }
      '"$body" _ 123 >/dev/null 2>&1
  }
  local okk=0
  : >"$root/notes"
  prs 403 && okk=1
  [ "$(cat "$root/notes")" = '403|x-ratelimit-remaining: 0|API rate limit exceeded' ] || okk=1
  prs 429 && okk=1
  [ "$(wc -l <"$root/notes" | tr -d ' ')" = 2 ] || okk=1
  # not a rate limit: a 404 or a 500 records nothing
  prs 404 && okk=1
  prs 500 && okk=1
  [ "$(wc -l <"$root/notes" | tr -d ' ')" = 2 ] || okk=1
  rm -rf -- "$root"
  [ "$okk" = 0 ]
}

if pin_run_status_pauses "$SCRIPT"; then
  ok
else
  bad "the pin sweep's run-status GET does not record GitHub's rate limit -- the host keeps calling a spent installation (#1674)"
fi

mutate "the run-status GET records no pause"  's@^  case "\$code" in 403 | 429) rate_limit_note@  case "$code" in 403 | 429) false@' pin_run_status_pauses
mutate "the run-status GET dumps no headers"  's@-sS -D "\$hdr" -w@-sS -w@' pin_run_status_pauses
mutate "the run-status GET notes every code"  's@^  case "\$code" in 403 | 429) rate_limit_note@  case "$code" in *) rate_limit_note@' pin_run_status_pauses

# --- the installation token, reused (#1674) -----------------------------------
#
# gh_token_cached and gh_token_forget are extracted and RUN in ONE shell -- the
# cache is that shell's memory -- with gh_token stubbed to log each mint and the
# clock pinned. Then mint_jit and delete_runner are run against a curl that
# answers from a script of status codes: a 401 on a CACHED token is forgotten and
# re-minted once, a 401 on a fresh one is a refusal.
token_cache_behaves() { # <file>
  local f="$1" fns more code root
  fns=$(for n in gh_token_cached gh_token_forget; do extract_fn "$f" "$n"; done)
  case "$fns" in *'gh_token_cached() {'*'gh_token_forget() {'*) : ;; *) return 1 ;; esac
  # memory only: neither body redirects anything into a file
  case "$fns" in *'>'*) return 1 ;; esac
  more=$(for n in mint_jit delete_runner; do extract_fn "$f" "$n"; done)
  case "$more" in *'mint_jit() {'*'delete_runner() {'*) : ;; *) return 1 ;; esac
  root=$(mktemp -d) || return 1
  (
    # shellcheck disable=SC2034  # read by the eval'd bodies
    REPO=global-repo OWNER=own HOSTNAME_SHORT=h CURL_TIMEOUTS=() JIT_DIR="$root/jit" T=1000000
    # shellcheck disable=SC2317,SC2329  # the stubs are called by the eval'd bodies
    log() { :; }
    # shellcheck disable=SC2317,SC2329
    safe_for_log() { printf %s "$1"; }
    # shellcheck disable=SC2317,SC2329
    date() { printf '%s\n' "$T"; }
    # shellcheck disable=SC2317,SC2329
    runner_group_id() { printf 1; }
    # shellcheck disable=SC2317,SC2329
    jit_labels_json() { printf '[]'; }
    # shellcheck disable=SC2317,SC2329
    rate_limit_note() { return 1; }
    # shellcheck disable=SC2317,SC2329
    rate_limit_left() { printf 0; }
    # shellcheck disable=SC2317,SC2329  # one line per mint; the token names its mint
    gh_token() {
      [ -z "${FAILMINT:-}" ] || return 1
      printf '%s\n' "$*" >>"$root/mints"
      printf 'tok-%s\n%s' "$(wc -l <"$root/mints" | tr -d ' ')" "${EXPOUT:-$((T + 3600))}"
    }
    # shellcheck disable=SC2317,SC2329  # records the token each call was handed
    curl() {
      local a prev="" k="" del=0 n c
      for a; do
        [ "$prev" = -K ] && k=$(cat "$a")
        [ "$a" = DELETE ] && del=1
        prev=$a
      done
      k=${k##*Bearer }
      printf '%s\n' "${k%\"}" >>"$root/curl"
      n=$(wc -l <"$root/curl" | tr -d ' ')
      c=$(sed -n "${n}p" "$root/codes")
      [ -n "$c" ] || c=$(tail -n 1 "$root/codes")
      if [ "$del" = 1 ]; then printf '%s' "$c"; else printf '{"message":"m"}\n%s' "$c"; fi
    }
    mints() { wc -l <"$root/mints" | tr -d ' '; }
    calls() { paste -sd ' ' - <"$root/curl"; }
    answer() { : >"$root/curl"; printf '%s\n' "$@" >"$root/codes"; }
    eval "$fns"
    eval "$more"
    : >"$root/mints"

    # THE CACHE. The first call mints, with the expiry asked for.
    gh_token_cached register alpha || exit 1
    [ "$GH_TOK" = tok-1 ] && [ "$GH_TOK_FRESH" = 1 ] || exit 1
    [ "$(cat "$root/mints")" = 'register alpha with-expiry' ] || exit 1
    # 3000s on, ten minutes of life left: reused, no mint.
    T=1003000; gh_token_cached register alpha || exit 1
    [ "$GH_TOK" = tok-1 ] && [ "$GH_TOK_FRESH" = 0 ] && [ "$(mints)" = 1 ] || exit 1
    # SCOPES NOT MIXED: run-status mints its own, and register is never handed it.
    gh_token_cached run-status alpha || exit 1
    [ "$GH_TOK" = tok-2 ] && [ "$(mints)" = 2 ] || exit 1
    gh_token_cached register alpha || exit 1
    [ "$GH_TOK" = tok-1 ] && [ "$(mints)" = 2 ] || exit 1
    # NEAR EXPIRY: under five minutes left is a fresh mint, before it expires.
    T=1003301; gh_token_cached register alpha || exit 1
    [ "$GH_TOK" = tok-3 ] && [ "$GH_TOK_FRESH" = 1 ] && [ "$(mints)" = 3 ] || exit 1
    # ANOTHER REPOSITORY is a miss, never the cached token.
    gh_token_cached register beta || exit 1
    [ "$GH_TOK" = tok-4 ] && [ "$(mints)" = 4 ] || exit 1
    gh_token_cached register beta || exit 1
    [ "$GH_TOK" = tok-4 ] && [ "$(mints)" = 4 ] || exit 1
    # FORGET drops one scope only.
    gh_token_forget register
    gh_token_cached run-status alpha || exit 1
    [ "$GH_TOK" = tok-2 ] && [ "$(mints)" = 4 ] || exit 1
    gh_token_cached register beta || exit 1
    [ "$GH_TOK" = tok-5 ] && [ "$(mints)" = 5 ] || exit 1
    # An expiry that did not parse is not reused.
    gh_token_forget register
    EXPOUT=garbage gh_token_cached register beta || exit 1
    EXPOUT=garbage gh_token_cached register beta || exit 1
    [ "$(mints)" = 7 ] || exit 1
    # A refused mint is a failure with no token, not a stale one.
    FAILMINT=1 gh_token_cached register gamma && exit 1
    [ -z "$GH_TOK" ] || exit 1

    # DELETES REUSE IT: two deletes, one mint.
    gh_token_forget register; : >"$root/mints"
    answer 204
    delete_runner 1 alpha || exit 1
    delete_runner 2 alpha || exit 1
    [ "$(mints)" = 1 ] && [ "$(calls)" = 'tok-1 tok-1' ] || exit 1
    # A 401 ON THE CACHED TOKEN: re-minted, asked again on the new one.
    answer 401 204
    delete_runner 3 alpha || exit 1
    [ "$(mints)" = 2 ] && [ "$(calls)" = 'tok-1 tok-2' ] || exit 1
    # A 401 ON A FRESH TOKEN is a refusal, and the token is forgotten.
    gh_token_forget register
    answer 401 204
    delete_runner 4 alpha && exit 1
    [ "$(mints)" = 3 ] && [ "$(calls)" = 'tok-3' ] && [ -z "$GH_TOK_REG" ] || exit 1

    # REGISTRATIONS REUSE IT, and share it with the deletes.
    answer 500
    mint_jit 1 "$root/env" 0 alpha && exit 1
    mint_jit 1 "$root/env" 0 alpha && exit 1
    delete_runner 5 alpha || true
    [ "$(mints)" = 4 ] && [ "$(calls)" = 'tok-4 tok-4 tok-4' ] || exit 1
    # A 401 ON THE CACHED TOKEN: re-minted once, asked again on the new one.
    answer 401 500
    mint_jit 1 "$root/env" 0 alpha && exit 1
    [ "$(mints)" = 5 ] && [ "$(calls)" = 'tok-4 tok-5' ] || exit 1
    # A 401 ON A FRESH TOKEN is a refusal: one call, one mint.
    gh_token_forget register
    answer 401 500
    mint_jit 1 "$root/env" 0 alpha && exit 1
    [ "$(mints)" = 6 ] && [ "$(calls)" = 'tok-6' ] || exit 1
    exit 0
  ) || { rm -rf -- "$root"; return 1; }
  rm -rf -- "$root"

  # The loop mints in its OWN shell (a subshell would take the cache with it),
  # ships the cache into its script, and no uncached registration mint remains.
  code=$(code_of "$f")
  matches "$code" '^  if ! mint_jit "\$idx" "\$ENVFILE" "\$unheld" "\$SLOT_REPO"; then$' || return 1
  matches "$code" '^  id=\$JIT_ID$' || return 1
  ! matches "$code" '\$\(mint_jit ' || return 1
  matches "$code" 'declare -f log safe_for_log md gh_token gh_token_cached gh_token_forget slot_field' || return 1
  ! matches "$code" 'gh_token register' || return 1
  return 0
}

if token_cache_behaves "$SCRIPT"; then
  ok
else
  bad "the slot loop does not reuse its down-scoped token -- every registration and every delete mints one, an extra call of the one installation's hourly budget each (#1674)"
fi

# --- the REAL mint's output reaches the cache intact ---------------------------
#
# token_cache_behaves stubs gh_token, so it never saw what the real one prints.
# On 2026-12-10 the real one printed "token\n\nexpiry" whenever GitHub's body
# ended in a newline; the cache read the expiry as 0 and minted on every call --
# two mints a job on every host. Here gh_token itself runs, with only the key
# read, the signer and the network stubbed, against a body shaped the way GitHub
# sends it: several lines, newline-terminated.
token_mint_output_behaves() { # <file>
  local f="$1" fns
  fns=$(for n in gh_token gh_token_cached gh_token_forget; do extract_fn "$f" "$n"; done)
  case "$fns" in *'gh_token() {'*'gh_token_cached() {'*'gh_token_forget() {'*) : ;; *) return 1 ;; esac
  (
    # shellcheck disable=SC2034  # read by the eval'd bodies
    REPO=global-repo KEY_SECRET=k APP_ID=1 INSTALL_ID=2 CURL_TIMEOUTS=()
    # shellcheck disable=SC2317,SC2329  # the stubs are called by the eval'd bodies
    log() { :; }
    # shellcheck disable=SC2317,SC2329
    safe_for_log() { printf %s "$1"; }
    # shellcheck disable=SC2317,SC2329
    rate_limit_note() { return 1; }
    # shellcheck disable=SC2317,SC2329
    gcloud() { printf 'KEY'; }
    # shellcheck disable=SC2317,SC2329
    openssl() { cat >/dev/null; printf 'sig'; }
    # shellcheck disable=SC2317,SC2329  # a GitHub-shaped body: several lines, newline-terminated
    curl() {
      printf '{\n  "token": "ghs_t",\n  "expires_at": "%s",\n  "permissions": {"administration": "write"}\n}\n\n201' \
        "$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)"
    }
    eval "$fns"
    local out
    out=$(gh_token register alpha with-expiry) || exit 1
    # Exactly two lines: the token, then a whole epoch.
    [ "${out%%$'\n'*}" = ghs_t ] || exit 1
    case "${out#*$'\n'}" in '' | *[!0-9]*) exit 1 ;; esac
    # And through the cache: the second ask is served from memory.
    gh_token_cached register alpha || exit 1
    [ "$GH_TOK" = ghs_t ] && [ "$GH_TOK_FRESH" = 1 ] && [ "${GH_TOK_REG_EXP:-0}" -gt "$(date +%s)" ] || exit 1
    gh_token_cached register alpha || exit 1
    [ "$GH_TOK" = ghs_t ] && [ "$GH_TOK_FRESH" = 0 ] || exit 1
    exit 0
  )
}

if token_mint_output_behaves "$SCRIPT"; then
  ok
else
  bad "the real token mint's output does not reach the cache as token-then-expiry -- the cache stores expiry 0 and mints twice a job (2026-12-10)"
fi
mutate "the token line keeps sed's newline" "s@^  printf '%s' \"\$tok\"\$@  printf '%s\\\\n' \"\$tok\"@" token_mint_output_behaves

mutate "the cache ignores the repository"     's@ && \[ "\${!r:-}" = "\$repo" \]@@' token_cache_behaves
mutate "no margin before expiry"              's@-lt \$((\${!e:-0} - 300))@-lt "${!e:-0}"@' token_cache_behaves
mutate "the scopes share one entry"           's@^    run-status) k=RUN ;;$@    run-status) k=REG ;;@' token_cache_behaves
mutate "the cache is never read"              's@if \[ -n "\${!t:-}" \] &&@if false \&\&@' token_cache_behaves
mutate "every caller forgets first"           's@^  gh_token_cached register "\$repo" || return 1$@  gh_token_forget register; gh_token_cached register "$repo" || return 1@' token_cache_behaves
mutate "a cached 401 kept (registration)"     's@^    if \[ "\$code" = 401 \]; then$@    if false; then@' token_cache_behaves
mutate "a cached 401 kept (delete)"           's@\[ "\$code" = 401 \] || break@break@' token_cache_behaves
mutate "a fresh 401 re-minted (registration)" 's@^      if \[ "\$GH_TOK_FRESH" = 0 \]; then$@      if true; then@' token_cache_behaves
mutate "a fresh 401 re-minted (delete)"       's@\[ "\$again" = 0 \] && \[ "\$GH_TOK_FRESH" = 0 \] || break@[ "$again" = 0 ] || break@' token_cache_behaves
mutate "an unparsed expiry is trusted"        's@^  case "\$exp" in .. | \*\[!0-9\]\*) exp=0 ;; esac$@  case "$exp" in "") exp=9999999 ;; *[!0-9]*) exp=9999999 ;; esac@' token_cache_behaves
mutate "the loop mints in a subshell"         's@^  if ! mint_jit "\$idx" "\$ENVFILE" "\$unheld" "\$SLOT_REPO"; then$@  if ! id=$(mint_jit "$idx" "$ENVFILE" "$unheld" "$SLOT_REPO"); then@' token_cache_behaves
mutate "the loop lacks the cache"             's@md gh_token gh_token_cached gh_token_forget slot_field@md gh_token slot_field@' token_cache_behaves

printf 'host-startup self-test: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
