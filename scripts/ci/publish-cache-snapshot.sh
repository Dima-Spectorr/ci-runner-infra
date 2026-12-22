#!/usr/bin/env bash
# =============================================================================
# publish-cache-snapshot.sh — build one pool's dependency snapshot and publish it
#
# USAGE — two phases, in two jobs, and the split is the security argument
#   build   (no credential):  CACHE_PREPARE='npm ci --ignore-scripts' \
#                             CACHE_ARCHIVE_OUT=snap.tar.gz bash <this>
#   publish (the credential): CACHE_POOL=… CACHE_BUCKET=… \
#                             CACHE_ARCHIVE_IN=snap.tar.gz bash <this>
#
#   Run as one phase — everything unset but CACHE_PREPARE/CACHE_POOL/CACHE_BUCKET
#   — and it still works, for a local `CACHE_DRY_RUN=1` and for nothing else. See
#   docs/publishing-a-cache-snapshot.md, which ships the two-job workflow.
#
# WHY TWO JOBS
#   CACHE_PREPARE is `npm ci`, `mvn dependency:go-offline`, `pip download`. Every
#   one of those executes third-party code — lifecycle scripts, sdist builds,
#   Maven plugins — and a job holding the publisher credential exports
#   ACTIONS_ID_TOKEN_REQUEST_URL and _TOKEN to every process in it. One
#   compromised transitive dependency in that job mints its own OIDC token,
#   publishes a snapshot of its choosing, and every host in the pool unpacks it as
#   root. Scrubbing the environment does not fix it; not being in the room does.
#   So the phase that runs other people's code has `contents: read` and nothing
#   else, and the phase that holds the credential only receives an archive,
#   re-scans it, and uploads it.
#
# WHERE THIS RUNS
#   On a GitHub-hosted runner, in the workflow file named by the publisher
#   module's `publish_workflow_path`, on the repository's default ref —
#   authenticating as `ci-runner-cache-publisher` through Workload Identity
#   Federation. NEVER on a pool host: a host executes pull-request code, and a
#   host that could publish would let one job's leftovers become the starting
#   cache of every later host in the pool.
#
#   That boundary is enforced by IAM, not by this file. What this file adds is
#   the half IAM cannot see — WHAT goes into the archive:
#
#     * dependencies installed from the DEFAULT BRANCH into an empty tree. Never
#       an archive of a host's live cache: a slot's cache holds whatever job last
#       ran there (including a fork's pull request), and a host's master holds
#       only what the image baked plus what an earlier snapshot brought, so
#       archiving either either re-admits pull-request output or compounds an
#       earlier mistake.
#     * scanned with the SAME rules the host applies on arrival, so a snapshot
#       that a host would refuse fails here — loudly, once, in a run someone is
#       watching — instead of silently on every boot of every host. The packed
#       archive is then unpacked and scanned AGAIN, in every phase: an artifact
#       that crossed a job boundary is input, and so is one this process packed,
#       since only the second scan sees what the archive actually holds.
#
# WHAT IT WRITES
#   gs://<bucket>/cache/<pool>/<UTC>-<digest>.tar.gz   write-once, never replaced
#   gs://<bucket>/cache/<pool>/current                 one line: the object name
#
#   The snapshot name is qualified and never reused because the bucket measures
#   age PER GENERATION: an object refreshed in place is a generation aged zero
#   that never expires, which is the age bound configured and doing nothing. The
#   publisher's IAM grant carries create and not delete for the same reason, so
#   an attempt to reuse a name fails with a 403 rather than quietly succeeding.
#
#   The pointer is swapped under an `ifGenerationMatch` precondition, so two publishers racing
#   produce one winner and one loud failure, never a pointer naming a snapshot
#   that was not fully written.
#
# INPUTS (environment)
#   CACHE_PREPARE     required when building. The command that installs
#                     dependencies. Runs in the current directory with the cache
#                     variables exported. MUST be lifecycle-script-free —
#                     `--ignore-scripts`, `--no-deps`, `-o`/offline — because it
#                     runs third-party code; see WHY TWO JOBS.
#   CACHE_POOL        required when publishing. The pool name — the same value the
#                     pool and publisher modules were given. Decides the prefix.
#                     Checked against the module's own rule: a lowercase letter,
#                     then letters, digits and hyphens, at most 63.
#   CACHE_BUCKET      required when publishing. The bucket NAME, not a gs:// URL,
#                     and 3 to 63 characters like any bucket name.
#   CACHE_ARCHIVE_OUT optional. Build, scan, pack to this path, upload nothing.
#   CACHE_ARCHIVE_IN  optional. Skip the install; verify and publish this archive.
#   CACHE_MAX_BYTES   optional. Refuse an archive larger than this. Default 4 GiB,
#                     matching the pools' own default bound: a larger snapshot is
#                     not a slow hydrate, it is one every host silently refuses.
#   CACHE_DRY_RUN     optional. Build and scan, upload nothing. For a first run.
#   CACHE_PREPARE_TIMEOUT
#                     optional, seconds. Default 3600. The prepare command runs
#                     in its own process group and the group is killed when it
#                     returns or when this expires — an install that daemonises
#                     must not outlive the scan that is supposed to bound it.
#   CACHE_SCAN_ALLOW_DIGESTS
#                     optional. Full sha256 digests, separated by commas or
#                     whitespace, of files the EMBEDDED-CREDENTIAL CONTENT pass
#                     may excuse — for a dependency that ships a PEM in its own
#                     test fixtures, which lands under a hash name no filename
#                     rule can see. It excuses a `private-key-header` hit and
#                     NOTHING else: a registry token or a URL password is never
#                     excusable, and the link, setuid, capability and
#                     credential-filename passes are what a host itself enforces,
#                     so an exception there would publish a snapshot every host
#                     rejects. Note the asymmetry — a host runs no content pass
#                     of its own, so an entry here is the LAST word on that file,
#                     which then lands unpacked as root on every host in the
#                     pool. Set it in BOTH jobs, as a literal in the workflow
#                     file. Every use is logged. The refusal prints the digest.
#   CACHE_SCAN_ALLOW_FILE
#                     optional. Path to a checked-in file holding the same
#                     digests, one per line, EACH followed by a `#` comment
#                     naming the package that ships it. Use this rather than the
#                     variable once there is more than a handful: one real
#                     monorepo's install lands 71 of them, and 71 hashes in a
#                     YAML scalar is a list nobody can review. Both may be set;
#                     the entries are unioned. Set it in BOTH jobs, for the same
#                     reason as the variable.
#   CACHE_GIT_SEED_REPO
#                     optional, BUILD job only. A FULL-HISTORY checkout of the
#                     default branch (usually `.`, with actions/checkout
#                     `fetch-depth: 0`). Ships `git-seed/` — `seed.ref`, the HEAD
#                     commit id, and `seed.pack`, every object reachable from it —
#                     so a host's slots fetch only the commits made since (#1859).
#                     A shallow or partial checkout is REFUSED: a shallow store
#                     lent as an alternate broke every depth-1 checkout (#1876).
#                     Or a directory holding a published snapshot's own `seed.ref`
#                     and `seed.pack`, shipped again after the same checks (#1954).
#                     CACHE_CARRIED_FROM_FILE then names it: see superseded_carry.
#                     Staged BEFORE the prepare command runs. A host trusts none of
#                     it: it re-derives every object id and walks the whole history.
#                     See docs/publishing-a-cache-snapshot.md.
#   CACHE_ACTION_ARCHIVES_REPO
#                     optional, BUILD job only. A checkout of the default branch
#                     (usually `.`). Ships `action-archives/<owner>_<repo>/<sha>.tar.gz`
#                     for every action pinned to a 40-hex SHA in its
#                     `.github/workflows` and `.github/actions`, following pinned
#                     composite actions and reusable workflows a bounded depth, so
#                     a host's runners copy them instead of downloading (#1859).
#                     Tags, branches, `./` and `docker://` are skipped. Staged
#                     BEFORE the prepare command runs. Downloads anonymously; an
#                     archive that does not download is left out, not fatal.
# =============================================================================
set -euo pipefail

# This script's own directory, resolved before anything changes directory, and
# used only to source the credential-scan library next to it.
#
# `:-$0` because a caller may hand this script's TEXT to a shell rather than run
# the file, and there is no BASH_SOURCE on that path at all: `set -u` would abort
# on this line before anything else. The cache-warmer no longer does that — it
# stages this file and the library side by side and runs the file — but the
# fallback stays, because the line must be assignable either way.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)" || exit 1

# The tool directories a host will accept, by name. A host drops every top-level
# entry that is not on ITS list, so a name added here without being added there
# is shipped, downloaded and discarded — bytes against the size bound for
# nothing. Kept in the same order as the host's for diffing by eye.
CACHE_DIRS=(npm yarn pnpm-store go-mod pip uv m2 nuget composer action-archives git-seed terraform-plugins)

die() { printf 'publish-cache-snapshot: %s\n' "$*" >&2; exit 1; }
log() { printf 'publish-cache-snapshot: %s\n' "$*"; }

# A path from the staged tree, made safe to print. The tree is populated by the
# prepare command — third-party install code — and a Linux filename may legally
# hold a newline or an escape sequence. Printed raw into an Actions log, one
# carrying `\n::add-mask::` or `\n::error::` writes workflow commands from the job
# that holds the publishing credential; more cheaply, a newline forges log lines
# and hides the rest of the refusal. Non-printables become `?`, which keeps the
# fact that something was there rather than quietly dropping it.
safe_path() { printf '%s' "$1" | LC_ALL=C tr -c '[:print:]' '?'; }

CACHE_MAX_BYTES="${CACHE_MAX_BYTES:-4294967296}"

# How far a snapshot is allowed to expand, and why it has a floor. This is the
# bound EVERY POOL HOST applies on arrival (`host-startup.sh`, cache_expand_bound),
# and it is applied here for exactly that reason: an archive past it is one every
# host would silently refuse, so catching it at publish time is the point rather
# than a side effect. The two copies must not drift, and the self-test asserts
# both.
#
# Eight times the compressed size is the ratio — a host holds the archive, the
# tree it unpacks to and the tree already in its master at once, and a dependency
# cache compresses about threefold.
#
# The floor is what stops the ratio from refusing a valid archive. Tar's default
# blocking factor is 20 512-byte records, so nothing it writes is shorter than
# 10240 bytes, and the twelve cache directories alone cost 6144 bytes of headers
# before one file goes in. Scaled all the way down the bound lands below that: a
# staging tree that gzips to 400 bytes gets a 3200-byte bound and `head` cuts the
# stream mid-archive. The result is not the refusal it looks like: measured on GNU
# tar 1.35, a stream cut at a member boundary leaves the rest of tar's 10240-byte
# record as zeros, two zero blocks are how an archive says it ended, and tar
# extracts the PREFIX and exits 0 — a nine-directory tree cut at 2256 bytes yields
# four of the nine, silently. The scan below would then run over a subset of the
# bytes this run is about to publish. 64 KiB is six times tar's minimum and far
# below any tree with a dependency in it, so the ratio still governs everything
# that matters, and nothing small enters the truncating case at all.
#
# Because tar's status cannot be trusted to report a cut, the bound is enforced by
# COUNTING before anything unpacks — see assert_expands_within_bound.
CACHE_EXPAND_FLOOR_BYTES=65536
cache_expand_bound() { # <compressed bytes>
  local bound=$(($1 * 8))
  [ "$bound" -ge "$CACHE_EXPAND_FLOOR_BYTES" ] || bound=$CACHE_EXPAND_FLOOR_BYTES
  printf '%s' "$bound"
}
# An install that hangs on a registry must not hold the group open forever; the
# reap below cannot run until this returns. One hour, well under the workflow's
# own job timeout so the failure is this script's and names its own cause.
# Validated, because `timeout 0` means NO timeout: the one value that turns this
# bound off is also the one an operator reaches for to mean "don't wait".
CACHE_PREPARE_TIMEOUT="${CACHE_PREPARE_TIMEOUT:-3600}"
case "$CACHE_PREPARE_TIMEOUT" in
  '' | 0 | *[!0-9]* ) die "CACHE_PREPARE_TIMEOUT must be a positive whole number of seconds (0 disables the timeout entirely, which is the one thing it may not do): $(safe_path "$CACHE_PREPARE_TIMEOUT")" ;;
esac

# The embedded-credential CONTENT pass, and the digest allowlist that excuses a
# dependency's own PEM test fixture. Sourced, not run: this script keeps its own
# `die`, `log` and `safe_path`, and the library defers to them.
#
# Sourced HERE, before the prepare command runs, and deliberately so. The build
# job's checkout is writable by whatever the prepare command installs; a source
# that happened after it would be reading a file that untrusted install code had
# had a chance to rewrite, and the pass that catches an embedded credential
# would be the pass the credential's own installer got to edit first.
#
# Guarded, because the library can arrive two ways. Both callers today run this
# as a FILE with the library beside it — the workflow out of `scripts/ci`, the
# cache-warmer out of the directory its Cloud Build step stages both into — and a
# caller that instead defines the function ahead of this text must not have it
# re-sourced from a path that does not exist. The guard is `declare -F`, not a
# file test: what actually matters is that
# the function exists by the time anything scans, and a missing library must
# still be a hard failure rather than a scan that quietly does not happen.
if ! declare -F scan_credentials_or_die >/dev/null 2>&1; then
  . "$HERE/scan-cache-credentials.sh"
fi
declare -F scan_credentials_or_die >/dev/null 2>&1 \
  || die "the embedded-credential content scan is not loaded — refusing to run a publish that cannot scan"

# Which phases this invocation is. Building and publishing are independent: the
# workflow runs one of each, and a local dry run is build-only.
BUILDING=1; [ -z "${CACHE_ARCHIVE_IN:-}" ] || BUILDING=0
PUBLISHING=1
[ -z "${CACHE_ARCHIVE_OUT:-}" ] || PUBLISHING=0
[ -z "${CACHE_DRY_RUN:-}" ]     || PUBLISHING=0

[ "$BUILDING" = 1 ] || [ "$PUBLISHING" = 1 ] \
  || die "CACHE_ARCHIVE_IN with CACHE_ARCHIVE_OUT or CACHE_DRY_RUN asks this to neither build nor publish"

# NEVER BOTH IN ONE PROCESS. This is the two-job split, enforced rather than
# described — see WHY TWO JOBS in the header, which until now was an argument the
# code did not make.
#
# Building means running CACHE_PREPARE: arbitrary third-party install code, as
# this uid, in this process tree. Publishing means holding a credential that can
# write the object every host in the fleet boots from. Together they put the OIDC
# token inside the blast radius of a postinstall script, and they reopen the one
# gap the digest pin can only narrow: between the last `assert_archive_unchanged`
# and the uploader's own open of the file there is a window, and a process that
# escaped the reap (`setsid` leaves the group, and
# `kill -- -$pgid` cannot follow it) wins that race by polling. Splitting the
# phases removes the racer instead of shrinking the window.
#
# The cost is that this cannot be run end-to-end by hand, which is the point.
# CACHE_DRY_RUN=1 builds and scans; CACHE_ARCHIVE_OUT then CACHE_ARCHIVE_IN does
# the same thing the workflow does, in two invocations.
[ "$BUILDING" = 0 ] || [ "$PUBLISHING" = 0 ] \
  || die "refusing to build and publish in one process: the phase that runs CACHE_PREPARE must not be the phase that holds the credential. Use CACHE_DRY_RUN=1 to build and scan, or CACHE_ARCHIVE_OUT here and CACHE_ARCHIVE_IN in a separate run."

if [ "$BUILDING" = 1 ]; then
  : "${CACHE_PREPARE:?CACHE_PREPARE is required (the command that installs dependencies)}"
fi
# The seed and the archives are read from a checkout, and only the build job has
# one: set in the publish job they would be silently ignored, and a cache someone
# configured and never got is the shape of failure this layer cannot see from a host.
[ -z "${CACHE_GIT_SEED_REPO:-}" ] || [ "$BUILDING" = 1 ] \
  || die "CACHE_GIT_SEED_REPO belongs in the build job; the publish job only receives an archive"
[ -z "${CACHE_ACTION_ARCHIVES_REPO:-}" ] || [ "$BUILDING" = 1 ] \
  || die "CACHE_ACTION_ARCHIVES_REPO belongs in the build job; the publish job only receives an archive"

if [ "$PUBLISHING" = 1 ]; then
  : "${CACHE_POOL:?CACHE_POOL is required (the pool name)}"
  : "${CACHE_BUCKET:?CACHE_BUCKET is required (the snapshot bucket name)}"

  # The same charset the pool and publisher modules validate, for the same reason
  # one step further down: this value becomes an object prefix, and a host refuses
  # a pointer naming anything outside its own prefix.
  #
  # THE SAME charset means the same FIRST character too. The pool module accepts
  # `^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$`, so a pool whose name opens with a digit
  # cannot exist — and a publish aimed at one used to get all the way to the
  # upload before Cloud Storage answered 403, which is the same answer a missing
  # binding, a wrong pool and an expired federation all give. It fails closed
  # either way; the difference is whether the operator is told which of the four
  # it was. The length bound is the same regex's, for the same reason.
  case "$CACHE_POOL" in
    *[!a-z0-9-]* | '' | *- ) die "CACHE_POOL must be lowercase letters, digits and hyphens, and must not end in one: $(safe_path "$CACHE_POOL")" ;;
    [!a-z]* ) die "CACHE_POOL must start with a lowercase letter — the pool module accepts nothing else, so no pool by this name can exist: $(safe_path "$CACHE_POOL")" ;;
  esac
  [ "${#CACHE_POOL}" -le 63 ] \
    || die "CACHE_POOL is ${#CACHE_POOL} characters; the pool module accepts at most 63, so no pool by this name can exist"
  case "$CACHE_BUCKET" in
    gs://* ) die "CACHE_BUCKET is a bucket NAME, not a gs:// URL" ;;
    *[!a-z0-9._-]* | '' | .* | -* | *. | *- | *..* ) die "CACHE_BUCKET is not a valid bucket name" ;;
  esac
  # 3..63 is the bucket-name length Cloud Storage itself enforces, and the same
  # bound the publisher module's regex carries. Refusing here costs one line and
  # saves a run that would otherwise pack a whole tree before the upload rejects
  # the name it was addressed to.
  [ "${#CACHE_BUCKET}" -ge 3 ] \
    || die "CACHE_BUCKET is ${#CACHE_BUCKET} characters; a bucket name is 3 to 63"
  [ "${#CACHE_BUCKET}" -le 63 ] \
    || die "CACHE_BUCKET is ${#CACHE_BUCKET} characters; a bucket name is 3 to 63"

  command -v gcloud >/dev/null 2>&1 || die "gcloud is not on PATH"
  # Both are used only by the publish phase, and both are checked HERE — before
  # anything is packed. Discovering at the upload that curl is missing costs the
  # whole build and, worse, burns the snapshot's name: write-once means the run
  # that retries must pick a new one.
  command -v curl >/dev/null 2>&1 || die "curl is not on PATH"
  command -v openssl >/dev/null 2>&1 \
    || die "openssl is not on PATH — the upload sends the archive's digest so Cloud Storage can reject a corrupted transfer, and a snapshot nothing verified is one every host in the pool would unpack"
fi

# THE EVENT GUARD, AND IT IS NOT REDUNDANT WITH THE IAM BINDING.
#
# The binding pins repository, workflow file and ref. It cannot pin the EVENT,
# and `refs/heads/<default>` is what `pull_request_target`, `workflow_run` and
# `issue_comment` runs assert — while a `pull_request_target` run is the standard
# way to execute fork-authored code. If this workflow is ever edited to trigger
# on one of those, the binding still resolves and the credential is still handed
# out; this check is what turns that edit into a failed run instead of a poisoned
# snapshot. Note that a workflow CALLED as a reusable workflow reports its
# CALLER's event here, which is exactly the case the binding alone cannot see.
# Absent GITHUB_EVENT_NAME means "not on GitHub Actions", which is a local dry run
# and is allowed to proceed.
case "${GITHUB_EVENT_NAME:-}" in
  '' | schedule | workflow_dispatch | push ) : ;;
  * ) die "refusing to publish from a '$(safe_path "$GITHUB_EVENT_NAME")' run — a snapshot may only be built by schedule, workflow_dispatch or push. Runs triggered by pull_request_target, workflow_run or issue_comment execute untrusted code while asserting the default branch." ;;
esac

command -v getcap >/dev/null 2>&1 \
  || die "getcap is not installed (libcap2-bin). A host refuses a snapshot it cannot scan for file capabilities, so building one that cannot be scanned here is building one nothing will accept."

STAGE=$(mktemp -d)
ARCHIVE_DIR=$(mktemp -d)
# Created only once the prepare command has returned, so it is named in the trap
# before it exists.
VERIFY=""
trap 'rm -rf "$STAGE" "$ARCHIVE_DIR" ${VERIFY:+"$VERIFY"}' EXIT
chmod 0700 "$STAGE" "$ARCHIVE_DIR"

# Where the content pass creates its hit list. Inside $ARCHIVE_DIR, which is a
# fresh 0700 mktemp -d, so the list is unreachable to anything but this uid —
# and, in particular, to the prepare command, which is handed $STAGE and not
# this. Set after the directory exists rather than before the source, because
# the library resolves it at scan time.
# shellcheck disable=SC2034  # read by scan-cache-credentials.sh, sourced above.
SCAN_TMPDIR="$ARCHIVE_DIR"

# --- the scan --------------------------------------------------------------------
#
# The passes that are meaningful only here — a link, a device node, a setuid
# bit, a file capability, a credential FILENAME — stay in this file. The
# EMBEDDED-CREDENTIAL CONTENT pass does not: `CREDENTIAL_PATTERNS`,
# `URL_SCHEME_ALT`, the PEM confirmation stage, the byte floor and the digest
# allowlist all live in scan-cache-credentials.sh, sourced above, so the
# Windows builder runs one copy of them rather than a translation.

# The process group a pid belongs to, or nothing. Two spellings because the
# answer decides whether a reap is aimed at a real group or at nothing, and a
# check that quietly fails to run is worse than no check: procps takes
# `-o pgid=`, and the ps in Git Bash — where this file's behavioural tests run —
# rejects `-o` outright but prints a PGID column.
pgid_of() { # <pid>
  local out
  out=$(ps -o pgid= -p "$1" 2>/dev/null | tr -d ' ') || out=""
  case "$out" in '' | *[!0-9]* ) : ;; * ) printf '%s' "$out"; return 0 ;; esac
  out=$(ps 2>/dev/null | awk -v p="$1" \
    'NR==1{for(i=1;i<=NF;i++){if($i=="PID")c1=i;if($i=="PGID")c2=i};next}
     c1&&c2&&$c1==p{print $c2;exit}') || out=""
  case "$out" in '' | *[!0-9]* ) return 1 ;; * ) printf '%s' "$out"; return 0 ;; esac
}

# Whether the archive fits its expansion bound, decided BEFORE anything unpacks
# it and by counting rather than by reading tar's status. tar exits 0 on a stream
# cut at a member boundary (see cache_expand_bound), so `head` closing the pipe is
# not a refusal on its own: the verification tree would hold a prefix of the
# archive, the credential scan would pass on that prefix, and the whole archive
# would be published. Counting is the only part of this that cannot be fooled.
#
# The count is itself bounded — `head -c $((bound + 1))` is enough to answer
# "more than bound?" and nothing more. An expansion check that decompresses
# without a limit turns a gzip bomb into its own amplifier: the run that refused
# the archive would be the run that filled the disk explaining why.
assert_expands_within_bound() { # <bound>
  local expanded
  expanded=$( (gzip -dc "$ARCHIVE" || true) | head -c "$(($1 + 1))" | wc -c ) || expanded=$(($1 + 1))
  [ "$expanded" -le "$1" ] \
    || die "the archive expands past the $1 byte bound (8x its compressed size, floored at $CACHE_EXPAND_FLOOR_BYTES, which is the same bound every pool host applies on arrival) — this snapshot would be refused by every host, so it is refused here"
}

# The same walks a host runs on arrival, in the same order and with the same
# rules. Deliberately duplicated rather than shared: the host's copy is embedded
# in a startup script that cannot source anything from this repository, and the
# two must agree, so the selftest asserts they hold the same rules.
#
# The host's `-links +1` clause is NOT here, and its absence is deliberate rather
# than forgotten. On a host, a multi-linked file in the cache is an alias to
# something outside it. In a staging tree it is routine and harmless: `pnpm
# install` hardlinks store content into the workspace's node_modules, raising
# nlink on files inside `pnpm-store`, and the archive is packed with
# --hard-dereference so every member is stored as its own content anyway. Keeping
# the clause here would make every pnpm publish fail on a condition that cannot
# reach a host — and the predictable response to that is deleting the check.
# What replaces it is `archive_is_flat`, which reads the bytes actually shipped.
scan_or_die() { # <tree>
  local root="$1" bad
  # `-printf '%y %M %p'`, as in host-startup.sh and packer: six predicates share
  # the message below, and a bare path does not say which one fired. The one that
  # fired in production was `-perm /6000` on a DIRECTORY, and the refusal read
  # like a bad file. `d drwxrwsr-x <path>` cannot be misread. safe_path still
  # gets the whole string, so a control character in a name is still neutered.
  bad=$(find "$root" \
    \( -type l -o -type b -o -type c -o -type p -o -type s -o -perm /6000 \) \
    -printf '%y %M %p\n' -quit 2>/dev/null) || die "the staged tree could not be scanned"
  [ -z "$bad" ] || die "the staged tree holds a link, node or setuid entry ($(safe_path "$bad")) — a host would refuse this snapshot"

  bad=$(getcap -r "$root" 2>/dev/null) || die "the staged tree could not be scanned for file capabilities"
  [ -z "$bad" ] || die "the staged tree holds a file capability ($(safe_path "$bad")) — a host would refuse this snapshot"

  # A dependency cache holds content addressed by hash, never credentials. The
  # prepare command usually authenticates to a registry, and this is where the
  # token it wrote gets caught before it is published to every host in the pool.
  bad=$(find "$root" -type f \( \
      -name '.npmrc' -o -name '.yarnrc' -o -name '.yarnrc.yml' -o -name '.netrc' \
      -o -name '.pypirc' -o -name '.git-credentials' -o -name 'auth.json' \
      -o -name 'settings.xml' -o -iname 'nuget.config' -o -name 'credentials' \
      -o -name 'gha-creds-*.json' -o -name '*.pem' -o -name 'id_rsa*' \
      -o -name 'gradle.properties' -o -name '.dockercfg' \
    \) -print -quit 2>/dev/null) || die "the staged tree could not be scanned for credential files"
  [ -z "$bad" ] || die "the staged tree holds what looks like a credential file ($(safe_path "$bad")) — refusing to publish it"

  # The content pass itself lives in scan-cache-credentials.sh, sourced above.
  # It is a separate file because the Windows builder has to run the SAME
  # patterns over its own staged tree, and a PowerShell port would be a third
  # copy of security-critical rules that all have to agree.
  scan_credentials_or_die "$root"
}

# What the host will actually receive. Every member must be a plain file or a
# directory: a symlink or hardlink member arrives on the host as a link in its
# staging tree, which its own scan refuses, and a setuid mode is refused twice.
# Reading the archive rather than the tree is what makes this check independent
# of whatever produced it — which is the point in the publish phase, where the
# tree is gone and the archive came from another job.
archive_is_flat() { # <archive>
  # mktemp for the same reason the hit list uses it: a fixed name under
  # $ARCHIVE_DIR is one the prepare command can pre-create as a symlink to
  # /dev/null, and a listing that is written nowhere makes this check pass on
  # every archive.
  local bad list cap tar_rc=0 written list_pipes
  list=$(mktemp "$ARCHIVE_DIR/listing.XXXXXX") || die "the archive could not be listed"
  # Listed to a file rather than piped into awk: under `pipefail` an awk that
  # stops at the first offending member takes the writer down with SIGPIPE, and a
  # FOUND violation would then be reported as "could not be listed".
  #
  # Bounded, because "to a file" is otherwise unbounded: an archive with an
  # enormous member count writes a multi-gigabyte listing onto the publish runner
  # before anything reads a line of it. Over the bound is a REFUSAL, never a
  # silent trim — a truncated listing is one whose offending member may be in the
  # part that was cut.
  #
  # The bound is the archive's own expansion bound, which is the one number that
  # cannot refuse a legitimate archive: every member costs at least a 512-byte
  # header in the stream and produces at most one line here, so a listing longer
  # than the stream it describes is not a listing of an archive this run would
  # publish anyway.
  #
  # `head` may SIGPIPE tar, so tar's status comes out of PIPESTATUS — and the
  # BYTE COUNT, not that status, decides which of the two refusals is printed.
  # Reading the status alone would report a 141 as a corrupt archive.
  #
  # `head`'s OWN status is read too, and it is the one that was being dropped.
  # It is the last stage, so nothing SIGPIPEs it; every failure it can report is
  # a failure to WRITE $list, and ENOSPC on a publish runner is the ordinary
  # one. A small producer can already have exited 0 by then, so the pair is
  # `(0 1)`, and a listing that stopped early measures comfortably under the cap
  # — after which the flatness scan below passes on a PREFIX, and a setuid or
  # non-flat member sitting past the truncation point is never looked at. That
  # is the whole failure this bound exists to prevent, reached through the bound
  # itself.
  cap=$(cache_expand_bound "$(stat -c %s "$1")") || die "the archive could not be measured"
  if tar -tvzf "$1" | head -c "$((cap + 1))" >"$list"; then
    list_pipes="${PIPESTATUS[*]}"
  else
    list_pipes="${PIPESTATUS[*]}"
  fi
  tar_rc=${list_pipes%% *}
  [ "${list_pipes##* }" = 0 ] \
    || die "the archive's member listing could not be written (the listing limiter exited ${list_pipes##* }) — a listing this run could not finish writing is one whose offending member may be in the part that is missing"
  written=$(wc -c <"$list") || die "the archive's listing could not be measured"
  [ "$written" -le "$cap" ] \
    || die "the archive's member listing passes the $cap byte bound — refusing to inspect an archive with a member count this large rather than filling this runner's disk describing it"
  [ "$tar_rc" = 0 ] || die "the archive could not be listed"
  bad=$(awk '$1 !~ /^[-d]/ || $1 ~ /[sS]/ { print; exit }' "$list")
  [ -z "$bad" ] || die "the archive holds a member that is not a plain file or directory, or is setuid ($(safe_path "$bad")) — a host would refuse it"
}

# stage_git_seed <checkout> <dest> — the git object seed (#1859, redesigned
# after #1876).
#
# Exactly two files and nothing else: `seed.ref`, the HEAD commit id, and
# `seed.pack`, EVERY object reachable from it. No config, no hooks, no refs
# directory — a host builds its own repository around the pack and would refuse
# a third entry.
#
# FULL HISTORY, never shallow. A borrowing repository never reads an alternate's
# `shallow` file, so a one-commit seed made every depth-1 checkout of a commit
# two or more past it fail its connectivity check (#1876). A shallow checkout is
# refused here, and so is a partial (blobless) one: it has no blobs to pack.
#
# Verified HERE the way a host verifies it — a fresh repository, the index
# regenerated from the pack's content, a walk of the whole history with no
# `shallow` file — so a seed every host would refuse fails this run instead of
# silently costing every boot.
#
# <checkout> may instead be a CARRIED SEED: a directory holding `seed.ref` and
# `seed.pack` as a published snapshot ships them, for a publisher whose checkout
# cannot be full history (#1954). Its pack is copied rather than rebuilt, then
# verified exactly like a fresh one.
stage_git_seed() { # <checkout | carried seed> <dest>
  local repo="$1" dest="$2" sha
  if [ ! -e "$repo/.git" ] && [ -f "$repo/seed.pack" ] && [ ! -L "$repo/seed.pack" ] \
     && [ -f "$repo/seed.ref" ] && [ ! -L "$repo/seed.ref" ]; then
    sha=$(head -c 41 "$repo/seed.ref")
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "the carried git seed names no 40-hex commit id"
    mkdir -p "$dest"
    printf '%s\n' "$sha" >"$dest/seed.ref"
    cp -- "$repo/seed.pack" "$dest/seed.pack" || die "the carried git seed could not be copied"
    verify_git_seed "$sha" "$dest"
    return 0
  fi
  sha=$(git -C "$repo" rev-parse --verify --quiet 'HEAD^{commit}') \
    || die "CACHE_GIT_SEED_REPO is not a git checkout with a commit at HEAD: $(safe_path "$repo")"
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] \
    || die "CACHE_GIT_SEED_REPO's HEAD is not a 40-hex SHA-1 id — a host accepts only that"
  [ "$(git -C "$repo" rev-parse --is-shallow-repository)" = false ] \
    || die "CACHE_GIT_SEED_REPO is a shallow checkout — a shallow seed breaks every depth-1 checkout that borrows it (#1876). Check out with fetch-depth: 0."
  [ -z "$(git -C "$repo" config --get extensions.partialclone)" ] \
    || die "CACHE_GIT_SEED_REPO is a partial (filtered) clone — it has no blobs to seed with. Check out with fetch-depth: 0 and no filter."
  mkdir -p "$dest"
  printf '%s\n' "$sha" >"$dest/seed.ref"
  printf '%s\n' "$sha" | GIT_NO_LAZY_FETCH=1 git -C "$repo" pack-objects --revs -q --stdout >"$dest/seed.pack" \
    || die "the git seed could not be packed from $(safe_path "$repo")"
  verify_git_seed "$sha" "$dest"
}

verify_git_seed() { # <commit> <staged seed dir>
  local sha="$1" dest="$2" check
  check=$(mktemp -d "$ARCHIVE_DIR/seedcheck.XXXXXX") || die "the git seed could not be checked"
  if ! { git init -q --bare --template= "$check/r" \
         && git -C "$check/r" index-pack --stdin <"$dest/seed.pack" >/dev/null \
         && git -C "$check/r" update-ref refs/heads/main "$sha" \
         && [ ! -e "$check/r/shallow" ] \
         && git -C "$check/r" rev-list --objects "$sha" >/dev/null; } 2>/dev/null; then
    rm -rf "$check"
    die "the git seed does not hold its commit's whole history — every host would refuse it"
  fi
  rm -rf "$check"
  log "git seed staged: $sha with full history, $(wc -c <"$dest/seed.pack" | tr -d ' ') bytes"
}

# The action archive cache (#1859), in the runner's own layout:
# action-archives/<owner>_<repo>/<sha>.tar.gz (actions/runner ActionManager.cs,
# read through ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE). Fixed bounds, not knobs: a
# workflow tree that pins more than this is a review question, not a setting.
ACTION_ARCHIVES_MAX_COUNT=200
ACTION_ARCHIVES_MAX_BYTES=536870912
ACTION_ARCHIVES_MAX_DEPTH=3

# action_refs <file|dir>... — each `uses: owner/repo[/path]@<40-hex>` in the YAML
# under the arguments, once. Only a full SHA names an immutable archive: a tag or
# a branch is skipped, and `./local` and `docker://` never match the owner shape.
# The patterns are double-quoted on purpose: build-cache-snapshot.selftest.sh
# reads every single-quoted name predicate in this file as the credential-name list.
action_refs() {
  # Only paths that exist: `find` exits 1 on a missing one (a repository with no
  # .github/actions), and under pipefail that would end the publish.
  local p
  local -a have=()
  for p in "$@"; do
    if [ -e "$p" ]; then have+=("$p"); fi
  done
  [ "${#have[@]}" -gt 0 ] || return 0
  find "${have[@]}" -type f \( -name "*.yml" -o -name "*.yaml" \) -print0 2>/dev/null \
    | xargs -0r cat -- \
    | sed -nE "s/^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*[\"']?([A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9_.-]+(\/[^@\"'[:space:]]*)?@[0-9a-f]{40})([\"'[:space:]#].*)?$/\2/p" \
    | sort -u
}

# action_archive_fetch <owner> <repo> <sha> <out> <max bytes> — anonymous, from
# the same archive service the runner's tarball link redirects to. curl stops a
# transfer that passes --max-filesize, and the caller re-checks the size on disk.
action_archive_fetch() {
  curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 300 \
    --max-filesize "$5" -o "$4" "https://codeload.github.com/$1/$2/tar.gz/$3"
}

# stage_action_archives <checkout> <dest> — every SHA-pinned action the checkout's
# workflows and local actions use, then the ones THOSE use (a composite action's
# steps, a reusable workflow's jobs), ACTION_ARCHIVES_MAX_DEPTH levels deep. A
# reusable workflow is fetched to be read and not shipped: GitHub resolves it
# server-side and the runner never downloads it. Nothing here is fatal past the
# argument checks — an archive that is missing only means that action downloads.
stage_action_archives() { # <checkout> <dest>
  local repo="$1" dest="$2" work refs next ref name rest owner rname path sha tmp top size
  local depth=0 fetched=0 bytes=0 shipped=0 skipped=0 capped=""
  local -A seen=()
  [ -d "$repo/.github" ] \
    || die "CACHE_ACTION_ARCHIVES_REPO has no .github directory: $(safe_path "$repo")"
  command -v curl >/dev/null 2>&1 || die "curl is not on PATH"
  mkdir -p "$dest"
  work=$(mktemp -d "$ARCHIVE_DIR/actions.XXXXXX") || die "the action archives could not be staged"
  refs=$(action_refs "$repo/.github/workflows" "$repo/.github/actions")
  while [ -n "$refs" ] && [ "$depth" -lt "$ACTION_ARCHIVES_MAX_DEPTH" ]; do
    depth=$((depth + 1))
    next=""
    while IFS= read -r ref; do
      if [ -z "$ref" ] || [ -n "${seen[$ref]:-}" ]; then continue; fi
      seen[$ref]=1
      sha=${ref##*@}; name=${ref%@*}
      owner=${name%%/*}; rest=${name#*/}; rname=${rest%%/*}
      path=""; [ "$rest" = "$rname" ] || path=${rest#*/}
      tmp="$work/${owner}_${rname}_$sha.tar.gz"
      if [ ! -f "$tmp" ]; then
        if [ "$fetched" -ge "$ACTION_ARCHIVES_MAX_COUNT" ] || [ "$bytes" -ge "$ACTION_ARCHIVES_MAX_BYTES" ]; then
          capped=1; skipped=$((skipped + 1)); continue
        fi
        fetched=$((fetched + 1))
        size=-1
        if action_archive_fetch "$owner" "$rname" "$sha" "$tmp" "$((ACTION_ARCHIVES_MAX_BYTES - bytes))" 2>/dev/null; then
          size=$(wc -c <"$tmp" | tr -d ' ')
        fi
        # One top-level directory is what the runner itself insists on.
        if [ "$size" -le 0 ] || [ "$((bytes + size))" -gt "$ACTION_ARCHIVES_MAX_BYTES" ] \
           || ! gzip -t "$tmp" 2>/dev/null \
           || [ "$(tar -tzf "$tmp" 2>/dev/null | cut -d/ -f1 | sort -u | wc -l | tr -d ' ')" != 1 ]; then
          log "action archive left out (did not download whole, or is not one directory): $(safe_path "$ref")"
          rm -f "$tmp"; skipped=$((skipped + 1)); continue
        fi
        bytes=$((bytes + size))
      fi
      # awk reads the whole listing. A reader that stops early (`head -n 1`)
      # makes tar die of a write error, and under pipefail that silently ended
      # the publish with exit 2 on the first real-sized archive.
      top=$(tar -tzf "$tmp" 2>/dev/null | awk -F/ 'NR == 1 { print $1 }')
      : >"$work/next.yml"
      case "$path" in
        *.yml | *.yaml) tar -xzOf "$tmp" -- "$top/$path" >"$work/next.yml" 2>/dev/null || true ;;
        *)
          if [ ! -e "$dest/${owner}_${rname}/$sha.tar.gz" ]; then
            mkdir -p "$dest/${owner}_${rname}"
            cp -- "$tmp" "$dest/${owner}_${rname}/$sha.tar.gz"
            shipped=$((shipped + 1))
          fi
          tar -xzOf "$tmp" -- "$top/${path:+$path/}action.yml" >"$work/next.yml" 2>/dev/null \
            || tar -xzOf "$tmp" -- "$top/${path:+$path/}action.yaml" >"$work/next.yml" 2>/dev/null || true
          ;;
      esac
      next+=$(action_refs "$work/next.yml")$'\n'
    done <<<"$refs"
    refs=$(printf '%s' "$next" | sed '/^$/d' | sort -u)
  done
  rm -rf "$work"
  [ -z "$capped" ] || log "action archives hit their bound ($ACTION_ARCHIVES_MAX_COUNT fetches, $ACTION_ARCHIVES_MAX_BYTES bytes) — the rest download as before"
  [ -z "$refs" ] || log "action archives stopped at depth $ACTION_ARCHIVES_MAX_DEPTH; $(printf '%s\n' "$refs" | grep -c .) deeper reference(s) not followed"
  log "action archives staged: $shipped archive(s), $bytes bytes fetched, $skipped left out"
}

# --- the layer ratchet (#1930) ------------------------------------------------
#
# The git seed and the action archives keep a pool's checkouts and action
# downloads off the network path every job otherwise crosses, and both FAIL OPEN
# on the host: a snapshot without them boots fine and every job quietly fetches
# again. That is how they went missing for five days — a second publisher of the
# same pool that was never asked for them replaced the pointer 24 minutes after
# every publish that had them, and nothing turned red.
#
# So a publish records which of these layers its snapshot carries, as custom
# metadata on the snapshot object, and refuses to move the pointer from a
# snapshot that carries a layer to one that does not. The record lives on the
# object rather than in the pointer because a host reads the pointer as one name
# and nothing else.
#
# There is no setting that waives it. A pool that wants to stop shipping a layer
# deletes `cache/<pool>/current` once (a deliberate, visible act); the next
# publish then has nothing to compare against and starts the record afresh.
RATCHET_LAYERS="git-seed action-archives"
LAYERS_KEY="ci-cache-layers"

# snapshot_layers <unpacked tree> -> the ratchet layers it carries, or `none`.
# A layer counts only when its directory is non-empty: the publisher ships both
# directories empty when it was not asked for them, which is also what a host
# reads as `absent`.
snapshot_layers() {
  local tree=$1 layer out=""
  for layer in $RATCHET_LAYERS; do
    if [ -d "$tree/$layer" ] && [ ! -L "$tree/$layer" ] && [ -n "$(ls -A "$tree/$layer" 2>/dev/null)" ]; then
      out="${out:+$out }$layer"
    fi
  done
  printf '%s\n' "${out:-none}"
}

# listed_layers <encoded object name> -> the ratchet layers a published snapshot
# carries, read from its member list, or `none`. Fails when the listing does.
# A layer counts when a member sits INSIDE its directory, the same rule
# snapshot_layers applies to a tree.
listed_layers() {
  local members layer out=""
  members=$(gcs_curl "https://storage.googleapis.com/storage/v1/b/${CACHE_BUCKET}/o/${1}?alt=media" \
    | gzip -dc | tar -t | sed -n 's#^\(\./\)\{0,1\}\([a-z-]*\)/..*#\2#p' | sort -u) || return 1
  for layer in $RATCHET_LAYERS; do
    # A case, not `printf | grep -q`: under pipefail an early-exiting reader
    # turns a match into a failure (check-pipefail-readers.sh, PFR1).
    case $'\n'"$members"$'\n' in
      *$'\n'"$layer"$'\n'* ) out="${out:+$out }$layer" ;;
    esac
  done
  printf '%s\n' "${out:-none}"
}

# layer_ratchet <pointer generation> <this snapshot's layers>
# Returns when publishing keeps every layer the current snapshot carries; dies
# otherwise. Reads through gcs_curl, so the token stays out of argv.
layer_ratchet() {
  local gen=$1 mine=$2 prev meta theirs layer lost=""
  if [ "$gen" = 0 ]; then
    log "layers: no snapshot is published for this pool yet — nothing to compare against"
    return 0
  fi
  # Pinned to the generation the swap will be conditioned on, so the snapshot
  # compared against is the one this publish replaces.
  prev=$(gcs_curl "https://storage.googleapis.com/storage/v1/b/${CACHE_BUCKET}/o/${ENC_POINTER}?alt=media&ifGenerationMatch=${gen}" \
    | tr -d '\r\n') || prev=""
  case "$prev" in
    '' | *[!A-Za-z0-9._-]* )
      die "layers: the pointer (generation $gen) did not read back as a snapshot name — it may have just changed, or this identity cannot read it — so this run cannot tell whether publishing would drop the git seed or the action archives. Nothing was swapped; re-run." ;;
  esac
  meta=$(gcs_curl "https://storage.googleapis.com/storage/v1/b/${CACHE_BUCKET}/o/cache%2F${CACHE_POOL}%2F${prev}?fields=name,metadata" \
    | tr -d '\r\n') || meta=""
  case "$meta" in
    *'"name"'* ) : ;;
    *'"code": 404'* | *'"code":404'* )
      log "layers: the pointer names $prev, which no longer exists — nothing to compare against"
      return 0 ;;
    * ) die "layers: the snapshot the pointer names ($prev) could not be read, so this run cannot tell whether publishing would drop a layer it carries. Nothing was swapped." ;;
  esac
  theirs=$(printf '%s' "$meta" | sed -n "s/.*\"${LAYERS_KEY}\": *\"\([a-z -]*\)\".*/\1/p")
  if [ -z "$theirs" ]; then
    # Published before the record existed — or by a publisher still pinned to a
    # script that does not write it, which is exactly the publisher whose seed
    # this rule protects. So the snapshot is LISTED instead: a stream from Cloud
    # Storage, decompressed and read as a member list, nothing extracted. A
    # listing that does not complete refuses rather than guessing.
    log "layers: $prev predates the layer record (#1930) — listing it to see what it carries"
    theirs=$(listed_layers "cache%2F${CACHE_POOL}%2F${prev}") \
      || die "layers: $prev could not be listed, so this run cannot tell whether publishing would drop a layer it carries. Nothing was swapped; re-run."
  fi
  for layer in $theirs; do
    [ "$layer" != none ] || continue
    case " $mine " in
      *" $layer "* ) : ;;
      * ) lost="${lost:+$lost, }$layer" ;;
    esac
  done
  [ -z "$lost" ] \
    || die "layers: refusing to replace $prev, which carries $lost, with a snapshot that carries '$mine'. Every host would boot without it and fetch through the network path it exists to keep jobs off (#1930). Set CACHE_GIT_SEED_REPO / CACHE_ACTION_ARCHIVES_REPO on this publisher's build phase (a git seed needs a full-history checkout), or read above why the layer came out empty. To stop shipping a layer on purpose, delete gs://${CACHE_BUCKET}/cache/${CACHE_POOL}/current once. Nothing was swapped."
  log "layers: this snapshot carries '$mine'; the one it replaces carried '$theirs'"
}

# superseded_carry <pointer generation>
# True when this snapshot ships a seed carried out of a snapshot the pointer no
# longer names: swapping would put the older seed back over a newer one (#1954).
# No pointer, or an unreadable one, is left to the ratchet and the swap.
superseded_carry() {
  local from now
  [ "$1" != 0 ] && [ -f "${CACHE_CARRIED_FROM_FILE:-}" ] || return 1
  from=$(head -c 200 "$CACHE_CARRIED_FROM_FILE" | tr -d '\r\n')
  now=$(gcs_curl "https://storage.googleapis.com/storage/v1/b/${CACHE_BUCKET}/o/${ENC_POINTER}?alt=media&ifGenerationMatch=$1" \
    | tr -d '\r\n') || return 1
  case "$now" in '' | *[!A-Za-z0-9._-]* | "$from" ) return 1 ;; esac
  log "git seed: $now was published after this run took its seed from an older snapshot — leaving the pointer on $now; the next run carries that seed"
}

# The archive is deliberately NOT created here. Creating it before the prepare
# command runs put an attacker-writable file in a directory that command can
# simply list: `mktemp` randomises a name against GUESSING, not against `ls`, and
# `chmod 0700` is no barrier to the same uid. Each branch below creates it at the
# point it packs. This is one of three parts and the weakest: what actually
# bounds a process the install left behind is reaping its process group before
# anything is scanned, and what catches a write that happened anyway is the
# digest pinned across every later use of the file.
ARCHIVE=""

if [ "$BUILDING" = 1 ]; then
  for d in "${CACHE_DIRS[@]}"; do mkdir -p "$STAGE/$d"; done

  # --- install ------------------------------------------------------------------
  #
  # Every variable a host sets for a slot, pointed at the staging tree instead, so
  # what the prepare command populates is laid out exactly as the host expects to
  # unpack it. Both pnpm spellings, because pnpm 11 reads pnpm_config_store_dir and
  # silently ignores the npm_config_ form it honoured before — silently, meaning a
  # single-spelling guess looks like it worked and stores nothing where we asked.
  export npm_config_cache="$STAGE/npm"
  export YARN_CACHE_FOLDER="$STAGE/yarn"
  export pnpm_config_store_dir="$STAGE/pnpm-store"
  export npm_config_store_dir="$STAGE/pnpm-store"
  export GOMODCACHE="$STAGE/go-mod"
  export PIP_CACHE_DIR="$STAGE/pip"
  export UV_CACHE_DIR="$STAGE/uv"
  export MAVEN_ARGS="-Dmaven.repo.local=$STAGE/m2"
  export NUGET_PACKAGES="$STAGE/nuget"
  export COMPOSER_CACHE_DIR="$STAGE/composer"
  # TF_PLUGIN_CACHE_DIR is the one host variable NOT pointed at the stage, so
  # `terraform-plugins` ships empty. A prepare command that runs `terraform init`
  # would put provider binaries of 100 MB and more into a snapshot sized for
  # package caches, and nothing has measured them against the size bound or
  # the credential scan. A host warms this cache from its own jobs, which is
  # where the repeat downloads were.

  # BEFORE the prepare command, so install code never runs against `.git` first.
  # It runs as this uid and could still rewrite the staged pack afterwards; that
  # is what the host's own re-derivation of every object id is for.
  if [ -n "${CACHE_GIT_SEED_REPO:-}" ]; then
    stage_git_seed "$CACHE_GIT_SEED_REPO" "$STAGE/git-seed"
  fi
  # Before it too: the `uses:` lines are read from the checkout, which the
  # install could otherwise rewrite first.
  if [ -n "${CACHE_ACTION_ARCHIVES_REPO:-}" ]; then
    stage_action_archives "$CACHE_ACTION_ARCHIVES_REPO" "$STAGE/action-archives"
  fi

  # Not logged with its value: a prepare command for a private registry routinely
  # carries a token in its arguments, repository VARIABLES are not masked, and
  # this log is readable by anyone who can read the repository.
  log "installing dependencies into a clean tree"
  # `sh -euc` and not an array: the caller supplies a command line, usually with
  # its own flags, and this runs on the default branch of a repository whose
  # workflows already run arbitrary commands. Splitting it here would be a false
  # safety. `-e` because a prepare joined with `;` instead of `&&` would otherwise
  # publish a half-populated cache with a zero exit.
  #
  # In its OWN PROCESS GROUP, under a timeout, and reaped before anything is
  # scanned. `sh -euc` returning does not mean the install stopped: a lifecycle
  # script that daemonises keeps running as this uid, with the staged tree and
  # the temp root in reach, and every "the scan bounds it" argument in this file
  # is written against a process that by then no longer exists. Removing the
  # writer is the control; the digest pin further down is only the detector.
  #
  # `set -m` is what gives the job a group of its own — without it the child
  # shares this script's group and `kill -- -$pid` would either fail or kill the
  # run. That it worked is verified rather than assumed, because a reap aimed at
  # the wrong group is a control that silently does nothing.
  #
  # `sh -euc` and not an array: the caller supplies a command line, usually with
  # its own flags, and this runs on the default branch of a repository whose
  # workflows already run arbitrary commands. Splitting it here would be a false
  # safety. `-e` because a prepare joined with `;` instead of `&&` would otherwise
  # publish a half-populated cache with a zero exit.
  # The child records its OWN group, first thing, into a file this script made.
  #
  # Asking `ps` from the parent could not answer in the one case the assertion
  # exists for. A prepare that finishes before `ps` observes it reports no group
  # at all, and "no group reported" has to pass or every fast install dies on a
  # scheduling accident — but a child bash has already reaped is also the shape
  # most likely to have left a daemonised descendant alive in that group. The
  # assertion was therefore silently not made precisely when it mattered most.
  #
  # A file the child wrote is not a race: it is there whether or not the process
  # still is. Read after `wait` for the same reason — before it, empty means "not
  # yet", which is the very ambiguity this replaces.
  #
  # `ps` first and /proc as the fallback, because the two disagree about nothing
  # and neither is guaranteed present. Field 5 of /proc/<pid>/stat is pgrp, and
  # `cut` reads it in its own process, which shares the group.
  #
  # The path is unset before the prepare command is exec'd. That is a bar, not a
  # wall — the prepare runs as this uid and `mktemp` randomises a name against
  # GUESSING, not against `ls` — and it is not asked to be a wall: what bounds an
  # install that means harm is the reap itself plus the digest pinned across
  # every later use of the archive. This is the detector that says the reap was
  # aimed somewhere real.
  prep_pgid_file=$(mktemp "$ARCHIVE_DIR/pgid.XXXXXX") \
    || die "the prepare command's process group could not be staged"
  set -m
  # shellcheck disable=SC2016  # the single quotes are the point: $CACHE_PREPARE_CMD
  # and $CACHE_PREPARE_PGID_FILE are read by the CHILD from its environment, so the
  # prepare command never becomes text this shell expands — that is what keeps it
  # off the child's argv and out of this script's own word-splitting.
  CACHE_PREPARE_PGID_FILE="$prep_pgid_file" CACHE_PREPARE_CMD="$CACHE_PREPARE" \
    timeout -k 30 "$CACHE_PREPARE_TIMEOUT" sh -euc '
      { ps -o pgid= -p $$ 2>/dev/null || cut -d" " -f5 /proc/self/stat; } \
        | tr -dc 0-9 >"$CACHE_PREPARE_PGID_FILE" || true
      cmd=$CACHE_PREPARE_CMD
      unset CACHE_PREPARE_PGID_FILE CACHE_PREPARE_CMD
      exec sh -euc "$cmd"' &
  prep_pgid=$!
  set +m
  prep_rc=0
  wait "$prep_pgid" || prep_rc=$?
  prep_seen=$(tr -dc 0-9 <"$prep_pgid_file") || prep_seen=""
  # THE REAP COMES FIRST, and the refusals come after it. `$prep_pgid` is this
  # shell's own child, so its group id is known here whatever the recorder wrote
  # — and every reason the record can be missing or wrong is a reason to want
  # the group reaped MORE, not less: both probes failed, the write was
  # interrupted, or same-uid prepare code truncated the file to make this run
  # give up before the kill. Dying on the record ahead of the kill left
  # daemonized descendants running on exactly the fail-closed path that exists
  # to report the group could not be verified.
  #
  # TERM, a moment, then KILL. Both are best-effort against an already-empty
  # group, which is the normal case and not an error.
  kill -TERM -- "-$prep_pgid" 2>/dev/null || true
  sleep 1
  kill -KILL -- "-$prep_pgid" 2>/dev/null || true
  # An empty file and a wrong group are different faults with different fixes,
  # and a gate that says only "the group is wrong" is one nobody can act on from
  # a CI job page once the runner is gone. Both refusals name what they compared.
  # A wrong group means the reap above went somewhere this run cannot vouch for,
  # so the refusal still stands — it is now a refusal with the known group
  # already cleaned up behind it.
  [ -n "$prep_seen" ] \
    || die "the prepare command never recorded the process group it ran in, so nothing it leaves running could be reaped — refusing to build a snapshot this run cannot bound (child pid $prep_pgid, this script's group $(pgid_of $$ || true))"
  [ "$prep_seen" = "$prep_pgid" ] \
    || die "the prepare command did not get a process group of its own, so nothing it leaves running could be reaped — refusing to build a snapshot this run cannot bound (child pid $prep_pgid, its group '$prep_seen', this script's group $(pgid_of $$ || true))"
  case "$prep_rc" in
    0 ) : ;;
    124 | 137 ) die "the prepare command ran past CACHE_PREPARE_TIMEOUT (${CACHE_PREPARE_TIMEOUT}s) and was killed — an install that cannot finish must not become a half-populated snapshot" ;;
    * ) die "the prepare command failed — publishing an archive of a failed install would ship a cache that is worse than none" ;;
  esac

  scan_or_die "$STAGE"

  # --- pack ---------------------------------------------------------------------
  #
  # --owner/--group/--numeric-owner: the archive is unpacked by root into a
  # root-owned tree, and a uid from the build machine leaking into it is a file the
  # host's own ownership rules did not decide. --sort=name makes the bytes a
  # function of the content rather than of readdir order, which is what makes a
  # rebuild that changed nothing produce the same digest. --hard-dereference stores
  # a multi-linked file as its own content instead of as a link member, so nothing
  # the host extracts has nlink > 1 — the condition its own scan refuses.
  log "packing"
  # `.tar.gz` suffix: the name is what gzip's output is read back as by `tar -tvzf`.
  ARCHIVE=$(mktemp "$ARCHIVE_DIR/snap.XXXXXX.tar.gz") || die "the archive file could not be created"
  tar -c -C "$STAGE" --owner=0 --group=0 --numeric-owner --sort=name --hard-dereference \
    -- "${CACHE_DIRS[@]}" | gzip -n -6 >"$ARCHIVE"
else
  # safe_path even though this one is a workflow literal today: it is the only
  # refusal that interpolates a path, and the day someone derives it from job
  # output is the day the exception becomes the injection.
  [ -f "$CACHE_ARCHIVE_IN" ] || die "CACHE_ARCHIVE_IN does not name a file: $(safe_path "$CACHE_ARCHIVE_IN")"
  ARCHIVE=$(mktemp "$ARCHIVE_DIR/snap.XXXXXX.tar.gz") || die "the archive file could not be created"
  cp -- "$CACHE_ARCHIVE_IN" "$ARCHIVE"
fi

# FIRST, before anything reads the archive for a verdict. The identity of the
# bytes, taken once and re-checked at every later use.
#
# Every check below re-opens this file: `stat` for the size, `tar -tvzf` for the
# member layout, `gzip -dc` for the scan, and finally `openssl` for the digest
# the upload declares and `curl` for the bytes that ship. A verdict rendered before the pin exists is a verdict
# about bytes nothing can later prove were these — the size bound would then be
# computed from a stale length (and quoted in the expansion message, which is how
# that reads as a factual claim about the wrong file), and the flatness check,
# which is the ONLY pass that sees setuid and hardlink members, would have looked
# at a different archive than the one uploaded.
#
# Detector, not control: what is supposed to leave nothing able to write here is
# the reap above, plus the refusal to hold the credential in a process that ran
# CACHE_PREPARE at all. If this ever fires, one of those failed, and the run
# refuses rather than publishing.
#
# From stdin, so a filename is never an operand: GNU sha256sum escapes a name
# holding a newline or a backslash and prefixes the line with one.
ARCHIVE_SHA=$(sha256sum <"$ARCHIVE" | cut -d' ' -f1) \
  || die "the archive could not be digested"
assert_archive_unchanged() { # <what happens next>
  local now
  now=$(sha256sum <"$ARCHIVE" | cut -d' ' -f1) || die "the archive could not be re-digested before $1"
  [ "$now" = "$ARCHIVE_SHA" ] \
    || die "the archive changed between the scan and $1 — something is still writing in this run's temp directory, and nothing that was checked applies to these bytes"
}

size=$(stat -c %s "$ARCHIVE")
if [ "$size" -gt "$CACHE_MAX_BYTES" ]; then
  die "the archive is $size bytes, past the $CACHE_MAX_BYTES bound — every host would refuse it, which reads in their logs as 'no snapshot published'. Raise the pools' cache_snapshot_max_bytes first, then this."
fi

archive_is_flat "$ARCHIVE"
assert_archive_unchanged "the size and member-layout verdicts were trusted"

# The staged tree has served its purpose once the archive is packed and checked,
# and holding it costs a second full copy of the cache on a runner whose disk is
# smaller than two of them. It is also one fewer thing left writable.
# chmod, because `mkdir -p` takes the ambient umask (0755 on a hosted runner)
# where `mktemp -d` gave 0700. The directory stays empty, but it should not be a
# world-readable one.
if [ "$BUILDING" = 1 ]; then rm -rf "$STAGE"; mkdir -p "$STAGE"; chmod 0700 "$STAGE"; fi

# UNCONDITIONAL, in both phases: what gets scanned has to be the bytes that get
# shipped, not a tree those bytes were supposed to have come from. An artifact
# that crossed a job boundary is plainly input — but so is one packed a few lines
# up, so neither phase gets to skip it.
#
# On its own this does not close the write window, and it should not be read as
# doing so. Four things together close it: the credentialed phase never runs
# CACHE_PREPARE at all, so in that process there is no writer to race; the
# install's process group is reaped before the first scan; this pass proves the
# packed bytes are clean; and ARCHIVE_SHA proves the bytes uploaded are these.
#
# WHAT THIS PASS DOES NOT COVER: modes. The extraction below deliberately drops
# permissions, xattrs and ACLs, so by the time `-perm /6000` and `getcap` run
# over $VERIFY there is no setuid bit and no `security.capability` left to find.
# Those two rules are load-bearing only in `archive_is_flat`, which reads the
# archive's own member list — which is why it now runs inside the digest pin.
# What this pass is for is links and CONTENT.
#
# Into a tree of its own, created only now: $STAGE is what the prepare command
# populated, so unpacking over it would scan a union of the two.
#
# Bounded the way the host bounds it: gzip expands by more than a thousandfold on
# the right input, so the compressed bound alone bounds nothing. The bound is
# decided by the count above the unpack, not by whether tar objects to being cut;
# `head` here only makes sure a bomb cannot be written out while the run is
# finding that out.
VERIFY=$(mktemp -d) || die "the archive could not be unpacked for verification"
chmod 0700 "$VERIFY"
verify_bound=$(cache_expand_bound "$size")
assert_expands_within_bound "$verify_bound"
gzip -dc "$ARCHIVE" | head -c "$verify_bound" \
  | tar -x -C "$VERIFY" --no-same-owner --no-same-permissions --no-xattrs --no-acls \
  || die "the archive did not unpack — refusing to publish an archive this run cannot inspect"
scan_or_die "$VERIFY"
# Read from the bytes that ship, like the scan above — not from what the build
# phase meant to stage.
SNAP_LAYERS=$(snapshot_layers "$VERIFY")
log "layers carried: $SNAP_LAYERS"

# The name is the object's identity forever: the bucket expires it by age and
# nothing ever replaces it. Timestamp first so a listing sorts chronologically,
# digest second so two runs of the same content are visibly the same content.
# Both halves stay inside the charset a host accepts in a pointer.
digest=${ARCHIVE_SHA:0:16}
SNAP="$(date -u +%Y%m%dT%H%M%SZ)-${digest}.tar.gz"
log "built $SNAP ($size bytes)"

if [ -n "${CACHE_ARCHIVE_OUT:-}" ]; then
  assert_archive_unchanged "the artifact was written"
  cp -- "$ARCHIVE" "$CACHE_ARCHIVE_OUT"
  log "wrote $CACHE_ARCHIVE_OUT — nothing uploaded, this phase holds no credential"
fi

if [ "$PUBLISHING" = 0 ]; then
  log "nothing uploaded"
  exit 0
fi

# --- publish --------------------------------------------------------------------
#
# ifGenerationMatch=0 means "only if this object does not exist". The IAM grant
# already refuses an overwrite, so this is the second of two bounds: it turns a
# name collision into a precondition failure naming the object, rather than a 403
# that reads like a broken credential.
#
# THE STORAGE JSON API RATHER THAN `gcloud storage cp`, AND THAT IS NOT A STYLE
# CHOICE. `cp` lists the destination to work out whether it names an object or a
# directory, and a LIST is authorised against the BUCKET — `resource.name` is
# then the bucket, which never starts with an object path. Every one of the
# publisher's grants is conditioned on an object prefix, so the list is refused
# and the run dies at the last step, after packing, on a 403 naming
# `storage.objects.list`. Measured, not reasoned: that is exactly how the first
# real publish failed.
#
# Naming the object explicitly removes the question. The request needs
# `storage.objects.create` and nothing else, so the fix lives here rather than in
# a fourth IAM binding — and a list grant on a bucket that holds EVERY pool's
# snapshots is not a thing to hand one pool's publisher. The read side already
# works this way, and for the same reason; see `cache_fetch` in host-startup.sh.
PREFIX="cache/${CACHE_POOL}"
assert_archive_unchanged "the upload"

# Both halves are validated above to charsets with no `/` and no `%`, so the only
# character needing encoding in an object name is the separator this line writes.
ENC_SNAP="cache%2F${CACHE_POOL}%2F${SNAP}"
ENC_POINTER="cache%2F${CACHE_POOL}%2Fcurrent"

# gcloud's own stderr is left visible on purpose: "authenticated to nothing" has
# several causes (no credential, an expired one, a federation exchange the
# provider refused) and they are not distinguishable from the exit status. The
# token is printed on stdout, never on stderr, so nothing sensitive is exposed
# by letting the diagnosis through.
GCS_TOKEN=$(gcloud auth print-access-token) \
  || die "no access token — the publish phase authenticated to nothing"

# THE TOKEN IS NOT AN ARGUMENT, and that is a security property rather than a
# style. `-H "Authorization: Bearer $GCS_TOKEN"` would put a token that may
# create objects in the bucket every host in the pool trusts into this process's
# argv, and /proc/<pid>/cmdline is world-readable. This phase runs no third-party
# code by construction, but that is a property of the workflow's job split, not
# of this script, and the split is one edit away from being undone. So the header
# goes over a pipe: curl reads its config from a file descriptor, and `printf` is
# a builtin, so nothing is ever exec'd with the token in ITS argv either.
# `--proto '=https'` is part of the same property, not tidiness: the session URI
# below arrives in a RESPONSE HEADER, so it is the one URL here this script did
# not write. Pinning the scheme means a `Location:` naming http:// cannot make
# curl send the bearer token in clear text. `--max-time` bounds the whole
# request rather than just the handshake — a stalled connection that never
# times out is how a publish run hangs until the job's own limit kills it,
# after packing and with the snapshot name already burned.
gcs_curl() { # <curl args...>
  curl -sS --proto '=https' --connect-timeout 10 --max-time 1800 \
    --speed-limit 1024 --speed-time 120 \
    -K <(printf 'header = "Authorization: Bearer %s"\n' "$GCS_TOKEN") "$@"
}

# The pointer's current generation, or 0 when there is none. Read once for the
# early layer check and again right before the swap; see the swap for why the
# parse is anchored and why neither `-f` nor a bare failing assignment appears.
pointer_generation() {
  local gen
  gen=$(gcs_curl "https://storage.googleapis.com/storage/v1/b/${CACHE_BUCKET}/o/${ENC_POINTER}?fields=generation" \
    | tr -d ' "' | sed -n 's/^generation:\([0-9][0-9]*\),*$/\1/p' | head -n 1) || true
  # Whatever came back is about to be interpolated into a URL. Digits or nothing.
  case "$gen" in
    '' | *[!0-9]* ) gen=0 ;;
  esac
  printf '%s\n' "$gen"
}

# The response headers, re-used by every call below. Inside ARCHIVE_DIR, so the
# EXIT trap removes it on every path including a die.
HDRS=$(mktemp "$ARCHIVE_DIR/hdr.XXXXXX") || die "the response headers could not be staged"

# The layer ratchet, asked BEFORE the upload too, so a publisher that keeps
# producing a snapshot without a layer the pool has stops at a cheap read rather
# than writing a write-once object every run. The swap below asks again, against
# the generation it is conditioned on — a publish that lands in between is what
# that second ask is for.
superseded_carry "$(pointer_generation)" && exit 0
layer_ratchet "$(pointer_generation)" "$SNAP_LAYERS"

log "uploading gs://${CACHE_BUCKET}/${PREFIX}/${SNAP}"

# A resumable session rather than a single `uploadType=media` POST. At this size
# a connection dropped near the end costs the whole transfer otherwise, and the
# session also lets the service reject a size mismatch before any bytes move.
# The object does not appear at all until the final PUT completes, so a host
# reading the prefix mid-upload never sees a partial snapshot.
#
# `md5Hash` in the session metadata is what makes "uploaded" mean "uploaded
# intact". Without it Cloud Storage stores whatever arrived, and a transfer
# corrupted in flight becomes a snapshot the pointer then names — every host in
# the pool unpacks it, and the tar failure reads as a broken publisher rather
# than a bad byte. With it the finalising request fails and the pointer is never
# swapped. It is the same digest discipline as `assert_archive_unchanged`,
# extended across the wire.
ARCHIVE_MD5=$(openssl dgst -md5 -binary "$ARCHIVE" | openssl base64 -A) \
  || die "the archive digest could not be computed"

code=$(gcs_curl -D "$HDRS" -o /dev/null -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json; charset=UTF-8' \
  -H 'X-Upload-Content-Type: application/gzip' \
  -H "X-Upload-Content-Length: ${size}" \
  --data "{\"md5Hash\":\"${ARCHIVE_MD5}\",\"metadata\":{\"${LAYERS_KEY}\":\"${SNAP_LAYERS}\"}}" \
  "https://storage.googleapis.com/upload/storage/v1/b/${CACHE_BUCKET}/o?uploadType=resumable&name=${ENC_SNAP}&ifGenerationMatch=0") || true
SESSION=$(tr -d '\r' <"$HDRS" | sed -n 's/^[Ll]ocation: //p' | tail -n 1)
[ -n "$SESSION" ] || die "the upload session was refused (HTTP ${code:-none}) — nothing was published, and the pointer still names the previous snapshot"

# The ONLY URL in this script that came from the network, and it is about to be
# the destination of requests carrying a credential that may write the object
# every host in the pool boots from. A `Location:` header is attacker-influenced
# the moment anything sits between here and Cloud Storage — a proxy, a
# misconfigured egress rule, a DNS answer — so it is checked against the
# endpoint this script asked for rather than trusted because it arrived over
# TLS. Without this, one redirect exfiltrates the publishing token.
case "$SESSION" in
  "https://storage.googleapis.com/upload/storage/v1/b/${CACHE_BUCKET}/o?"* ) : ;;
  * ) die "the upload session URI is not the Cloud Storage upload endpoint this run addressed — refusing to send the credential to it" ;;
esac

uploaded=0
offset=0
part=
for attempt in 1 2 3; do
  if [ "$attempt" -gt 1 ]; then
    # The retry re-reads the archive, so the digest pin is re-asserted here
    # rather than only once before the first attempt — otherwise a file swapped
    # between attempts ships under a verdict rendered about different bytes.
    assert_archive_unchanged "the upload retry"

    # Ask the session what it actually committed. A resumable session answers a
    # zero-length PUT with `Range: bytes=0-<last>`, or with no Range at all when
    # it holds nothing yet — and with 200/201 when it is already finalised,
    # which is the case where the previous attempt succeeded and only its
    # response was lost.
    # `Content-Length: 0` is not decoration. `curl -X PUT` with no body sends NO
    # Content-Length at all, and the Google frontend answers that shape with 411
    # Length Required — which is neither 200/201 nor a 308 carrying a `Range:`,
    # so `offset` would come back 0, the whole archive would be re-sent against a
    # session that has already committed part of it, and every attempt would
    # fail the same way. The resume path would be present and inert.
    code=$(gcs_curl -D "$HDRS" -o /dev/null -w '%{http_code}' -X PUT \
      -H 'Content-Length: 0' -H "Content-Range: bytes */${size}" "$SESSION") || true
    case "$code" in
      200 | 201 ) uploaded=1; break ;;
    esac
    committed=$(tr -d '\r' <"$HDRS" | sed -n 's/^[Rr]ange: bytes=0-//p' | tail -n 1)
    case "$committed" in
      '' | *[!0-9]* ) offset=0 ;;
      * ) offset=$((committed + 1)) ;;
    esac
    # Every byte is committed and yet the object is not finalised. Never treat
    # that as success: the pointer would then name an object that does not
    # exist, and every host in the pool would cold-start silently.
    [ "$offset" -lt "$size" ] \
      || die "the upload session holds all $size bytes but has not finalised the object (HTTP $code) — nothing was published, and the pointer still names the previous snapshot"
    log "resuming the upload at byte $offset (attempt $attempt)"
  fi

  if [ "$offset" = 0 ]; then
    body=$ARCHIVE
  else
    # Only on the retry path, so the extra disk is not the normal cost. `-T` on a
    # real file is what gives curl a Content-Length; a stream would go chunked,
    # which a resumable session will not accept alongside a Content-Range.
    [ -n "$part" ] || part=$(mktemp "$ARCHIVE_DIR/part.XXXXXX") \
      || die "the remainder could not be staged"
    tail -c "+$((offset + 1))" -- "$ARCHIVE" >"$part" || die "the remainder could not be staged"
    body=$part
  fi

  # The status code decides, not curl's exit status. `-f` would call a `308
  # Resume Incomplete` a success — the session is alive and the request was
  # well formed, but the object is NOT finalised, and the next line would swap
  # the pointer onto a name that resolves to nothing.
  code=$(gcs_curl -o /dev/null -w '%{http_code}' -X PUT -T "$body" \
    -H 'Content-Type: application/gzip' \
    -H "Content-Range: bytes ${offset}-$((size - 1))/${size}" \
    "$SESSION") || true
  case "$code" in
    200 | 201 ) uploaded=1; break ;;
  esac
  log "the upload answered HTTP ${code:-no response} (attempt $attempt)"
done
[ -z "$part" ] || rm -f -- "$part"
[ "$uploaded" = 1 ] || die "the snapshot did not upload — nothing was published, and the pointer still names the previous snapshot"

# THE POINTER IS SWAPPED LAST, and only after the snapshot is fully uploaded.
# The order is the atomicity: a host that reads the pointer mid-publish gets the
# previous snapshot, which is stale at worst. The reverse order gives it a name
# that half exists.
#
# `fields=generation` keeps the response to the one number this needs. A pointer
# that does not exist yet answers 404 with an error body carrying no
# `generation` line, so nothing parses out and 0 — the documented "must not
# exist" precondition — is what the first publish into a fresh prefix needs.
#
# NO `-f`, AND `|| true` ON THE ASSIGNMENT, both load bearing under `set -euo
# pipefail`: `-f` turns that 404 into exit 22, pipefail propagates it, and a
# bare `x=$(...)` that fails TERMINATES THE SHELL. The first publish into a
# fresh prefix would then die between the upload and the swap, with no message
# and no pointer — after the snapshot name had already been burned by
# write-once.
#
# The parse is anchored, because `metageneration` also ends in `generation` and
# an unanchored match would put the wrong number in a precondition — which the
# service answers with a refusal that reads like a lost race.
gen=$(pointer_generation)
superseded_carry "$gen" && exit 0
layer_ratchet "$gen" "$SNAP_LAYERS"

# mktemp: the pointer's body is the one file in this directory whose CONTENT is
# what every host resolves a snapshot by, so a fixed name the prepare command
# could pre-create as a symlink is the shortest path from a compromised install
# to a pointer naming an object of its choosing.
pointer_body=$(mktemp "$ARCHIVE_DIR/current.XXXXXX") || die "the pointer could not be staged"
printf '%s\n' "$SNAP" >"$pointer_body"
# One request, not a session: the body is one line, and the pointer is the object
# whose replacement must be as close to atomic as the API allows.
code=$(gcs_curl -o /dev/null -w '%{http_code}' -X POST -T "$pointer_body" \
  -H 'Content-Type: text/plain' \
  "https://storage.googleapis.com/upload/storage/v1/b/${CACHE_BUCKET}/o?uploadType=media&name=${ENC_POINTER}&ifGenerationMatch=${gen}") || true
case "$code" in
  200 | 201 ) : ;;
  * ) die "the pointer was not swapped (HTTP ${code:-none}, generation $gen): another publisher won the race, the pointer changed while this run was packing, or this identity cannot read it — check that the snapshot itself uploaded. The snapshot IS uploaded and will expire with the bucket's age bound; re-run to publish it." ;;
esac

# The credential's last use is above. Nothing after this point needs it, and the
# environment of every later command is one place fewer it can leak from.
unset GCS_TOKEN

log "published $SNAP — hosts booting from now hydrate from it"
