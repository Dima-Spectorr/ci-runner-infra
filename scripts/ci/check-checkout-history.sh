#!/usr/bin/env bash
# =============================================================================
# check-checkout-history.sh — a pool job that needs history takes the commit
# graph, not every blob that ever existed
#
# USAGE
#   bash scripts/ci/check-checkout-history.sh [--require-partial-clone] [--selftest] [<file>...]
#
# ADVISORY BY DEFAULT (#1800)
#   A partial clone is OPT-IN per job, not the fleet default. Without
#   --require-partial-clone, CHECKOUT1/CHECKOUT2 are printed as warnings and
#   the gate exits 0. A blob outside the checked-out tree is fetched on demand
#   from the promisor remote, and on a self-hosted pool that fetch can fail:
#   IntegrateIT turned `filter: blob:none` on for seven jobs (IntegrateIT
#   #40444) and its gates, typecheck and data-model jobs failed with "could not
#   fetch from promisor remote", and one shell gate segfaulted (exit 139),
#   because scripts those jobs CALL read file contents through git. Those
#   scripts are invisible to a workflow gate, so this gate cannot prove a job
#   safe; only a green CI run of that job can. A repository passes
#   --require-partial-clone once every flagged job has run green on a partial
#   clone (docs/onboarding-a-repository.md section 6).
#
# PURPOSE
#   An `actions/checkout` step that asks for full history (`fetch-depth: 0`) on
#   a runner that may be a pool host also asks for a partial clone (`filter:`).
#
#     CHECKOUT0  the file does not load, or the gate cannot run
#     CHECKOUT1  `fetch-depth: 0` with no `filter:`, in a job that may run on a
#                pool — `runs-on` names a non-hosted label, is chosen by an
#                expression this gate cannot resolve, or is a runner group; or
#                in a composite action, which runs wherever its caller runs
#     CHECKOUT2  the depth or the filter of such a step is chosen by an
#                expression, so this gate cannot decide — REPORTED, not passed
#
# WHY
#   `fetch-depth: 0` exists on this fleet for a good reason: `--affected`,
#   `pnpm --filter "...[origin/main]"`, a merge base, a "was this added by this
#   pull request" diff — every one of them walks the COMMIT GRAPH. None of them
#   reads the contents of a file at a commit that is not checked out. A full
#   clone downloads those contents anyway: every version of every file the
#   repository has ever held, on every job, on every pull request.
#
#   Measured on IntegrateIT (#1800, epic #1796): ~0.8 min of checkout per pool
#   job, ~14k jobs over 500 pull requests — ~190 runner-hours, 7% of the pool,
#   spent transferring blobs nothing reads. `filter: blob:none` keeps the whole
#   graph (so every one of the uses above still works) and fetches file
#   contents only for the tree that is checked out; a blob some later command
#   does need is fetched on demand from the promisor remote. entity-platform
#   already runs `fetch-depth: 0` + `filter: blob:none` on every pool job.
#
# WHY ONLY POOL JOBS
#   A GitHub-hosted job's checkout is not this fleet's cost, and a gate that
#   fails a hosted job here is asking for a change that buys nothing on the
#   thing it exists to protect. Hosted means PROVABLY hosted: the same
#   enumeration of GitHub's image labels `check-runner-policy.sh` uses
#   (`HOSTED_IMAGE`), not a prefix — `ubuntu-24.04-16core` is an
#   organisation-chosen larger-runner name and is treated as a pool.
#
#   An expression `runs-on` is the same question RUNNER5 asks and is answered
#   the same way: UNPROVEN, so the step is checked. `${{ matrix.os }}` is the
#   one expression resolved here — against a literal `strategy.matrix` and its
#   `include:` — because a hosted OS matrix is the commonest shape in the fleet
#   and failing it would be failing correct code. A matrix that is itself an
#   expression (`fromJSON(...)`) is not resolvable and is checked.
#
#   A composite action has no `runs-on`: its steps run on whatever runner the
#   calling job chose, which on this fleet is usually a pool. Treated as one.
#
# WHAT PASSES
#   `fetch-depth: 0` WITH any non-empty `filter:` (`blob:none`, `tree:0`, a
#   `blob:limit=`) — the filter is the point. A shallow `fetch-depth: N` with
#   N > 0, and the default depth of 1. `fetch-depth` written as `"0"` is the
#   same request as `0` and is treated as one.
#
# THE ESCAPE HATCH
#   A job that genuinely reads old file contents across the whole history —
#   `git log -p`, a blame over every file, an archive of old trees — would pay
#   for a partial clone in on-demand fetches, one round trip per blob. That job
#   declares it beside itself, in the shape `check-runner-policy.sh` already
#   established for `dynamic-runner-allowed`:
#
#     # full-history-checkout(<job-id>, #<issue>): <what reads the old blobs>
#
#   It names its job because PyYAML has discarded comments by the time it
#   yields one, so a bare marker could not be attributed — and a bare marker
#   would also excuse a job added later that nobody weighed. The issue is
#   where the reading is recorded; a marker without one, or with nothing after
#   the colon, does not count. In a composite action manifest the subject is
#   the literal `composite`. A marker written inside a `run:` block is shell,
#   not a comment, and declares nothing — the same comment view the runner
#   policy gate reads through.
#
# WHAT THIS GATE DOES NOT DECIDE
#   Whether a job needs history at all. A job with `fetch-depth: 0` that only
#   lists the tree would be cheaper at the default depth — but whether its
#   script walks the graph is a question about the script, and a gate that
#   guessed would be wrong in the direction that breaks `--affected`.
#   It also does not follow a remote reusable workflow; that file is checked in
#   the repository that defines it, by this same gate.
#
# EXIT CODES
#   0 — clean
#   1 — a finding
# =============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# The tree a `uses: ./…` resolves against, and the manifests already checked.
LOCAL_ROOT="$REPO_ROOT"
LOCAL_SEEN="|"

fail=0
REQUIRE_PARTIAL=0
err() { local id="$1"; shift; echo "::error::[$id] $*"; fail=1; }
# The partial-clone findings: errors only where the repository opted in.
finding() {
  local id="$1"; shift
  if [ "$REQUIRE_PARTIAL" -eq 1 ]; then err "$id" "$@"; else echo "::warning::[$id] $*"; fi
}

export PY_BIN="${PY_BIN:-}"
py_usable() {
  command -v "$1" >/dev/null 2>&1 &&
    "$1" -c 'import sys, yaml; sys.exit(0 if sys.version_info >= (3, 7) else 1)' >/dev/null 2>&1
}

ensure_yaml() {
  local c
  if [ -n "$PY_BIN" ]; then
    py_usable "$PY_BIN" && return 0
    PY_BIN=""
  fi
  for c in python3 /usr/bin/python3 /usr/bin/python /usr/local/bin/python3 python; do
    if py_usable "$c"; then
      PY_BIN="$c"
      return 0
    fi
  done
  return 1
}

# Emits:
#
#   #ERR\t<message>
#   #DOC\t<kind>                                 kind: workflow|composite|other
#   #CO\t<subject>\t<reach>\t<where>\t<verdict>  reach: pool|expr|composite
#                                                verdict: full|expr
#
# One `#CO` per checkout step that is NOT already clean and sits where a pool
# may run it; the marker is the only thing left for the shell to decide.
# `subject` is the job id, or `composite` for an action manifest.
#
# Read from the loaded document rather than by grepping `fetch-depth`, because
# the word appears in `run:` scripts and comments — and a gate that fails a
# repository for a string in a shell script is a gate that gets deleted rather
# than fixed.
read_checkouts() {
  "${PY_BIN:-python3}" - "$1" <<'PY'
import re, sys, yaml

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(newline="\n")


def out(*fields):
    # No field may be empty: `read` with `IFS=$'\t'` collapses a run of tabs,
    # so one empty column shifts every column after it.
    print("\t".join((str(f).replace("\t", " ").replace("\n", " ") or "-") for f in fields))


# Copied from `check-runner-policy.sh` — GitHub's hosted image labels by
# enumeration, per OS, because an organisation names its larger runners and
# its pools freely and a prefix match would call those hosted. Keep the two in
# step; that gate's comment block carries the reasoning and the date it was
# last checked against `actions/runner-images`.
HOSTED_IMAGE = re.compile(
    r"^(?:"
    r"ubuntu-(?:latest|26\.04|24\.04|22\.04)(?:-arm)?"
    r"|ubuntu-slim"
    r"|windows-(?:latest|2025-vs2026|2025|2022|11-vs2026-arm|11-arm)"
    r"|macos-(?:latest|26|15|14)(?:-(?:intel|large|xlarge))?"
    r"|xcode-27(?:-xlarge)?"
    r")$",
    re.IGNORECASE,
)

# Any ref: `@v4`, `@<sha>`, `@main`. Owner and repository are case-insensitive
# on GitHub, so `Actions/Checkout@…` is the same action.
CHECKOUT = re.compile(r"^actions/checkout@", re.IGNORECASE)
MATRIX_REF = re.compile(r"^\$\{\{\s*matrix\.([A-Za-z0-9_-]+)\s*\}\}$")


def combine(verdicts):
    """A label set reaches a pool if ANY reading of it does."""
    if not verdicts:
        return "expr"
    if "pool" in verdicts:
        return "pool"
    if "expr" in verdicts:
        return "expr"
    return "hosted"


def classify_labels(value):
    if isinstance(value, str):
        text = value.strip()
        if "${{" in text:
            return "expr"
        return "hosted" if HOSTED_IMAGE.match(text) else "pool"
    if isinstance(value, list):
        # A list is a conjunction: the runner must carry every label. Hosted
        # only if every label is a hosted image.
        return combine([classify_labels(v) if isinstance(v, str) else "pool" for v in value])
    if isinstance(value, dict):
        # A runner group is an organisation's runners — larger or self-hosted,
        # never provably the hosted fleet.
        if "group" in value:
            return "pool"
        if "labels" in value:
            return classify_labels(value["labels"])
        return "pool"
    return "pool"


def matrix_values(job, key):
    strategy = job.get("strategy")
    if not isinstance(strategy, dict):
        return None
    matrix = strategy.get("matrix")
    if not isinstance(matrix, dict):
        return None  # `matrix: ${{ fromJSON(...) }}` — not resolvable here
    values = []
    if key in matrix:
        axis = matrix[key]
        if not isinstance(axis, list):
            return None
        values.extend(axis)
    include = matrix.get("include", [])
    if not isinstance(include, list):
        return None
    for entry in include:
        if not isinstance(entry, dict):
            return None
        if key in entry:
            values.append(entry[key])
    return values or None


def job_reach(job):
    if "runs-on" not in job:
        return "expr"  # nothing names the runner, so nothing proves it hosted
    runs_on = job["runs-on"]
    if isinstance(runs_on, str):
        ref = MATRIX_REF.match(runs_on.strip())
        if ref:
            values = matrix_values(job, ref.group(1))
            if values is None:
                return "expr"
            return combine([classify_labels(v) for v in values])
    return classify_labels(runs_on)


def is_expr(value):
    return isinstance(value, str) and "${{" in value


def checkout_verdict(step):
    """None when the step is clean, else `full` or `expr`."""
    if not isinstance(step, dict):
        return None
    uses = step.get("uses")
    if not isinstance(uses, str) or not CHECKOUT.match(uses.strip()):
        return None
    inputs = step.get("with")
    if not isinstance(inputs, dict):
        return None  # default depth is 1

    depth = inputs.get("fetch-depth", 1)
    if is_expr(depth) or isinstance(depth, bool):
        depth_state = "expr"
    else:
        try:
            depth_state = "full" if int(str(depth).strip()) == 0 else "shallow"
        except ValueError:
            depth_state = "expr"
    if depth_state == "shallow":
        return None

    flt = inputs.get("filter")
    if is_expr(flt):
        filter_state = "expr"
    elif flt is None or str(flt).strip() == "":
        filter_state = "none"
    else:
        filter_state = "set"
    if filter_state == "set":
        return None

    if depth_state == "full" and filter_state == "none":
        return "full"
    return "expr"


def where(index, step):
    label = ""
    if isinstance(step, dict):
        label = step.get("name") or step.get("id") or ""
    text = "step %d" % (index + 1)
    return "%s (%s)" % (text, str(label).strip()) if str(label).strip() else text


def local_uses(steps):
    # A `uses: ./path` step runs a local action on THIS job's runner; the
    # shell side opens its manifest, wherever it lives (#1805).
    if not isinstance(steps, list):
        return
    for step in steps:
        uses = step.get("uses") if isinstance(step, dict) else None
        if isinstance(uses, str) and uses.strip().startswith("./"):
            out("#USES", uses.strip())


def scan_steps(subject, reach, steps):
    if not isinstance(steps, list):
        return
    for index, step in enumerate(steps):
        verdict = checkout_verdict(step)
        if verdict:
            out("#CO", subject, reach, where(index, step), verdict)


try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        doc = yaml.safe_load(fh)
except Exception as exc:  # noqa: BLE001
    out("#ERR", " ".join(str(exc).split())[:400])
    sys.exit(0)

if not isinstance(doc, dict):
    out("#ERR", "document is not a mapping")
    sys.exit(0)

jobs = doc.get("jobs")
runs = doc.get("runs")
if isinstance(jobs, dict):
    out("#DOC", "workflow")
    for job_id, job in jobs.items():
        if not isinstance(job, dict) or "steps" not in job:
            continue  # a `uses:` call — its callee is checked where it lives
        local_uses(job.get("steps"))
        reach = job_reach(job)
        if reach == "hosted":
            continue
        scan_steps(str(job_id), reach, job.get("steps"))
elif isinstance(runs, dict) and str(runs.get("using", "")).strip().lower() == "composite":
    out("#DOC", "composite")
    scan_steps("composite", "composite", runs.get("steps"))
    local_uses(runs.get("steps"))
else:
    # A JavaScript or Docker action manifest, or a fragment: no checkout step
    # this gate could read.
    out("#DOC", "other")
PY
}

# Copied from `check-runner-policy.sh` — one escaping rule for a job id in an
# ERE, because a YAML job id may legally contain `.`, `[` and `+`.
re_quote() { printf '%s' "$1" | sed 's/[][\.^$*+?(){}|\\\/]/\\&/g'; }

# Copied from `check-runner-policy.sh`: YAML comment lines only, with block-
# and flow-scalar bodies removed, so a marker echoed inside a `run:` block is
# shell and declares nothing. That gate's comment block carries the reasoning
# for each branch, including the flow-scalar case (S2R#2152); keep the two in
# step.
comment_view() {
  awk '
    function scan(s, q,   i, n, c, nx, atstart, prev, depth) {
      n = length(s); atstart = 1; prev = " "; depth = 0
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (q == "\"") {
          if (c == "\\") { i++; continue }
          if (c == "\"") { q = ""; atstart = 0; prev = c }
          continue
        }
        if (q == "'"'"'") {
          if (c == "'"'"'") {
            if (substr(s, i + 1, 1) == "'"'"'") { i++; continue }
            q = ""; atstart = 0; prev = c
          }
          continue
        }
        nx = substr(s, i + 1, 1)
        if (c == " " || c == "\t") { prev = c; continue }
        if (c == "#" && (prev == " " || prev == "\t")) return ""
        if (atstart && (c == "\"" || c == "'"'"'")) { q = c; continue }
        if (atstart && (c == "[" || c == "{")) { depth++; prev = c; continue }
        if (depth > 0 && (c == "," || c == "]" || c == "}")) {
          if (c != ",") depth--
          atstart = (c == ","); prev = c; continue
        }
        if (atstart && c == "-" && (nx == "" || nx == " " || nx == "\t")) { prev = c; continue }
        if (c == ":" && (nx == "" || nx == " " || nx == "\t")) { atstart = 1; prev = c; continue }
        atstart = 0; prev = c
      }
      return q
    }
    {
      match($0, /^[ \t]*/); ind = RLENGTH
      if (openq != "") {
        openq = scan($0, openq)
        next
      }
      if (inblock) {
        if ($0 ~ /^[ \t]*$/) next
        if (ind > blockind) next
        inblock = 0
      }
      print
      if ($0 !~ /^[ \t]*#/ &&
          ($0 ~ /:[ \t]*[|>][-+0-9]*[ \t]*(#.*)?$/ ||
           $0 ~ /^[ \t]*-[ \t]*[|>][-+0-9]*[ \t]*(#.*)?$/)) {
        inblock = 1; blockind = ind
      } else if ($0 !~ /^[ \t]*#/) {
        openq = scan($0, "")
      }
    }
  ' "$1"
}

# `# full-history-checkout(<subject>, #<issue>): <reason>` — the issue is
# required and so is a reason after the colon, the rule `dynamic-runner-allowed`
# follows: this accepts a known cost rather than declaring intent, so it needs
# an owner and a place to be revisited.
full_history_declared() {
  local file="$1" subject="$2" esc
  esc="$(re_quote "$subject")"
  grep -Eq "^[[:space:]]*#.*full-history-checkout\([[:space:]]*${esc}[[:space:]]*,[[:space:]]*#[0-9]+[[:space:]]*\):[[:space:]]*[^[:space:]]" <(comment_view "$file")
}

check_file() {
  local file="$1" rel records status
  rel="${file#"$REPO_ROOT"/}"

  # The parser's exit status, not just its output: a reader killed mid-run
  # emits nothing, and nothing is indistinguishable from a clean file.
  records="$(read_checkouts "$file")"
  status=$?
  if [ "$status" -ne 0 ]; then
    err CHECKOUT0 "$rel: the YAML reader exited $status without a verdict — treating as unreadable rather than clean"
    return
  fi

  if printf '%s\n' "$records" | grep -c '^#ERR	' >/dev/null; then
    err CHECKOUT0 "$rel: $(printf '%s\n' "$records" | sed -n 's/^#ERR\t//p' | head -1)"
    return
  fi

  if ! printf '%s\n' "$records" | grep -c '^#DOC	' >/dev/null; then
    err CHECKOUT0 "$rel: the YAML reader produced no verdict for the document"
    return
  fi

  local _ subject reach at verdict why
  while IFS=$'\t' read -r _ subject reach at verdict; do
    [ -n "${subject:-}" ] || continue
    full_history_declared "$file" "$subject" && continue

    case "$reach" in
      pool)      why="runs on a label that is not a GitHub-hosted image" ;;
      expr)      why="chooses its runner by an expression this gate cannot prove is GitHub-hosted" ;;
      composite) why="is in a composite action, which runs on whatever runner its caller chose" ;;
      *)         why="may run on a pool" ;;
    esac

    if [ "$verdict" = "full" ]; then
      finding CHECKOUT1 "$rel: '$subject' $at checks out with 'fetch-depth: 0' and no 'filter:', and $why — add 'filter: blob:none' (the commit graph stays whole; only blobs outside the checked-out tree are skipped), or declare '# full-history-checkout($subject, #<issue>): <what reads the old blobs>' beside it"
    else
      finding CHECKOUT2 "$rel: '$subject' $at chooses its fetch-depth or filter by an expression, and $why — this gate cannot decide it, so it is undecided rather than clean"
    fi
  done <<EOF
$(printf '%s\n' "$records" | grep '^#CO	')
EOF

  # A local action outside `.github/actions` is not discovered by `main`; it
  # is opened here, at the point of use, as `check-action-pins.sh` does.
  # LOCAL_SEEN holds every manifest already checked, so a cycle ends.
  local lref cand manifest
  while IFS=$'\t' read -r _ lref; do
    [ -n "${lref:-}" ] || continue
    lref="${lref#./}"
    lref="${lref%/}"
    manifest=""
    for cand in "$LOCAL_ROOT/$lref/action.yml" "$LOCAL_ROOT/$lref/action.yaml"; do
      [ -f "$cand" ] && { manifest="$cand"; break; }
    done
    [ -n "$manifest" ] || continue
    case "$LOCAL_SEEN" in
      *"|$manifest|"*) continue ;;
    esac
    LOCAL_SEEN="$LOCAL_SEEN$manifest|"
    check_file "$manifest"
  done <<EOF
$(printf '%s\n' "$records" | grep '^#USES	')
EOF
}

# SC2031: `fail` is read after the self-test's subshells wrote their own copies.
# Intended — a fixture failure must not reach this exit status.
#
# SC2016: every fixture below is single-quoted on purpose. A `${{ … }}` in one
# is the literal text the gate must classify as an expression.
# shellcheck disable=SC2030,SC2031,SC2016
selftest() {
  local tmp status=0
  tmp="$(mktemp -d)"

  expect() {
    local name="$1" want="$2" body="$3"
    local got out_text
    printf '%s\n' "$body" > "$tmp/wf.yml"
    out_text="$(fail=0; LOCAL_ROOT="$tmp"; LOCAL_SEEN="|"; REQUIRE_PARTIAL="${EXPECT_MODE:-1}"; check_file "$tmp/wf.yml" 2>&1)"
    got="$(printf '%s\n' "$out_text" | sed -n 's/.*::error::\[\([A-Z0-9]*\)\].*/\1/p' | sort -u | tr '\n' ' ')"
    got="$(printf '%s' "$got" | sed 's/ *$//')"
    if [ "$got" != "$want" ]; then
      echo "FAIL $name: want ids [$want], got [$got]"
      printf '%s\n' "$out_text" | sed 's/^/      /'
      status=1
    else
      echo "ok   $name [$want]"
    fi
  }

  # The finding this gate exists for.
  expect "full history on a self-hosted job" "CHECKOUT1" \
'on: [pull_request]
jobs:
  test:
    runs-on: [self-hosted, linux]
    steps:
      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0
        with:
          fetch-depth: 0'
  EXPECT_MODE=0 expect "advisory by default: the same job is a warning, not a failure (#1800)" "" \
'on: [pull_request]
jobs:
  test:
    runs-on: [self-hosted, linux]
    steps:
      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0
        with:
          fetch-depth: 0'

  # The fix. The graph is whole; only the blobs are deferred.
  expect "full history with filter: blob:none" "" \
'on: [pull_request]
jobs:
  test:
    runs-on: [self-hosted, linux]
    steps:
      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0
        with:
          fetch-depth: 0
          filter: blob:none'

  expect "full history with filter: tree:0" "" \
'on: [pull_request]
jobs:
  test:
    runs-on: [self-hosted, linux]
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
          filter: tree:0'

  # `"0"` is the same request as `0`; a gate that only matched the integer
  # would be bypassed by a pair of quotes.
  expect "fetch-depth written as a string" "CHECKOUT1" \
'on: [pull_request]
jobs:
  test:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: "0"'

  # An empty filter is the action's default — no filter at all.
  expect "an empty filter is no filter" "CHECKOUT1" \
'on: [pull_request]
jobs:
  test:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
          filter: ""'

  expect "a shallow depth is not full history" "" \
'on: [pull_request]
jobs:
  test:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 2'

  expect "the default checkout is depth 1" "" \
'on: [pull_request]
jobs:
  test:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4'

  # Not this fleet's cost.
  expect "full history on a GitHub-hosted job" "" \
'on: [pull_request]
jobs:
  scan:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
  win:
    runs-on: windows-2022
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
  mac:
    runs-on: macos-14
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  # Hosted means PROVABLY hosted. A larger-runner name is organisation-chosen
  # and shaped like a hosted label; it is a pool to this gate.
  expect "a label merely shaped like a hosted image" "CHECKOUT1" \
'on: [pull_request]
jobs:
  test:
    runs-on: ubuntu-24.04-16core
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  # A hosted label beside a pool label is a pool: the runner carries both.
  expect "a hosted label beside self-hosted" "CHECKOUT1" \
'on: [pull_request]
jobs:
  test:
    runs-on: [self-hosted, ubuntu-latest]
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  expect "a runner group" "CHECKOUT1" \
'on: [pull_request]
jobs:
  test:
    runs-on:
      group: ci-pool
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  # Fail closed: an input or a variable may name a pool.
  expect "a runner chosen by an expression" "CHECKOUT1" \
'on: [workflow_call]
jobs:
  test:
    runs-on: ${{ inputs.runner }}
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  # The one expression resolved: a hosted OS matrix is the commonest shape in
  # the fleet, and failing it would be failing correct code.
  expect "a matrix of hosted images" "" \
'on: [pull_request]
jobs:
  test:
    strategy:
      matrix:
        os: [ubuntu-latest, windows-latest]
    runs-on: ${{ matrix.os }}
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  # `include:` adds a leg the axis does not show.
  expect "a matrix whose include adds a pool" "CHECKOUT1" \
'on: [pull_request]
jobs:
  test:
    strategy:
      matrix:
        os: [ubuntu-latest]
        include:
          - os: [self-hosted, linux]
    runs-on: ${{ matrix.os }}
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  expect "a matrix computed by fromJSON" "CHECKOUT1" \
'on: [pull_request]
jobs:
  test:
    strategy:
      matrix: ${{ fromJSON(needs.plan.outputs.matrix) }}
    runs-on: ${{ matrix.os }}
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  # A local action outside `.github/actions` is opened where it is used, even
  # from a hosted job: the manifest is the composite, and its reach is its own.
  mkdir -p "$tmp/tools/co" "$tmp/tools/loop"
  printf '%s\n' 'runs:
  using: composite
  steps:
    - uses: actions/checkout@v4
      with:
        fetch-depth: 0' > "$tmp/tools/co/action.yml"
  expect "a local composite outside .github/actions is read" "CHECKOUT1" \
'on: [pull_request]
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: ./tools/co'
  printf '%s\n' 'runs:
  using: composite
  steps:
    - uses: ./tools/loop' > "$tmp/tools/loop/action.yml"
  expect "a local action that calls itself ends" "" \
'on: [pull_request]
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: ./tools/loop'

  # A composite runs on its caller's runner — on this fleet, usually a pool.
  expect "full history in a composite action" "CHECKOUT1" \
'name: setup
runs:
  using: composite
  steps:
    - uses: actions/checkout@v4
      with:
        fetch-depth: 0'

  expect "a composite action with a filter" "" \
'name: setup
runs:
  using: composite
  steps:
    - uses: actions/checkout@v4
      with:
        fetch-depth: 0
        filter: blob:none'

  expect "a composite action declared by marker" "" \
'name: setup
# full-history-checkout(composite, #12): the changelog step reads every old release note
runs:
  using: composite
  steps:
    - uses: actions/checkout@v4
      with:
        fetch-depth: 0'

  expect "a JavaScript action manifest has nothing to read" "" \
'name: thing
runs:
  using: node20
  main: index.js'

  # Any ref, any case — owner and repository are case-insensitive on GitHub.
  expect "a capitalised owner is still actions/checkout" "CHECKOUT1" \
'on: [pull_request]
jobs:
  test:
    runs-on: self-hosted
    steps:
      - uses: Actions/Checkout@main
        with:
          fetch-depth: 0'

  expect "another action with a fetch-depth input" "" \
'on: [pull_request]
jobs:
  test:
    runs-on: self-hosted
    steps:
      - uses: other/checkout@11d5960a326750d5838078e36cf38b85af677262 # v1
        with:
          fetch-depth: 0'

  # The reason this gate parses instead of grepping.
  expect "the words inside a run: block are not a checkout" "" \
'on: [pull_request]
jobs:
  test:
    runs-on: self-hosted
    steps:
      - run: |
          echo "uses: actions/checkout@v4"
          echo "fetch-depth: 0"'

  expect "the escape hatch names its job and an issue" "" \
'on: [pull_request]
jobs:
  # full-history-checkout(history, #42): blames every file across all of history
  history:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  expect "a marker without an issue is not one" "CHECKOUT1" \
'on: [pull_request]
jobs:
  # full-history-checkout(history): blames every file
  history:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  expect "a marker with nothing after the colon is not one" "CHECKOUT1" \
'on: [pull_request]
jobs:
  # full-history-checkout(history, #42):
  history:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  # A marker excuses the job it names and no other — including one added
  # later that nobody weighed.
  expect "a marker does not excuse a job it does not name" "CHECKOUT1" \
'on: [pull_request]
jobs:
  # full-history-checkout(history, #42): blames every file across all of history
  history:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
  test:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  # A job id is matched literally, not as a pattern: `a.b` must not excuse `axb`.
  expect "a job id is matched literally" "CHECKOUT1" \
'on: [pull_request]
jobs:
  # full-history-checkout(a.b, #42): reads old trees
  axb:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  # Shell that echoes the marker is shell, not a declaration.
  expect "a marker inside a run: block declares nothing" "CHECKOUT1" \
'on: [pull_request]
jobs:
  history:
    runs-on: self-hosted
    steps:
      - run: |
          # full-history-checkout(history, #42): blames every file
          true
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0'

  expect "a depth chosen by an expression is undecided" "CHECKOUT2" \
'on: [workflow_call]
jobs:
  test:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: ${{ inputs.depth }}'

  expect "a filter chosen by an expression is undecided" "CHECKOUT2" \
'on: [workflow_call]
jobs:
  test:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
          filter: ${{ inputs.filter }}'

  # An expression depth WITH a literal filter is clean whatever the depth.
  expect "an expression depth with a literal filter" "" \
'on: [workflow_call]
jobs:
  test:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: ${{ inputs.depth }}
          filter: blob:none'

  expect "a reusable-workflow call has no steps to read" "" \
'on: [pull_request]
jobs:
  call:
    uses: ./.github/workflows/build.yml'

  expect "unparseable document" "CHECKOUT0" \
'jobs: [ unterminated'

  # The `#DOC` record is emitted by the same path that reports this, so a
  # reader that is heard rather than assumed is what this fixture proves.
  expect "a document that is not a mapping" "CHECKOUT0" \
'- just
- a
- list'

  rm -rf "$tmp"
  return "$status"
}

# SC2031: as above — the self-test's subshells write their own `fail`.
# shellcheck disable=SC2031
main() {
  local run_selftest=0 arg
  local -a files=()

  for arg in "$@"; do
    case "$arg" in
      --selftest) run_selftest=1 ;;
      --require-partial-clone) REQUIRE_PARTIAL=1 ;;
      -*) echo "::error::[CHECKOUT0] unknown option: $arg"; return 1 ;;
      *)  files+=("$arg") ;;
    esac
  done

  if ! ensure_yaml; then
    echo "::error::[CHECKOUT0] no Python with PyYAML available; this gate cannot read a workflow"
    return 1
  fi

  if [ "$run_selftest" -eq 1 ]; then
    selftest
    return
  fi

  if [ "${#files[@]}" -eq 0 ]; then
    # Composite action manifests are discovered alongside workflows, at any
    # depth under `.github/actions` — the discovery `check-action-pins.sh`
    # uses. A local action kept elsewhere is checked by passing its path.
    while IFS= read -r arg; do
      [ -n "$arg" ] || continue
      files+=("$arg")
    done <<EOF
$( { find "$REPO_ROOT/.github/workflows" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) 2>/dev/null
     find "$REPO_ROOT/.github/actions" -type f \( -name 'action.yml' -o -name 'action.yaml' \) 2>/dev/null
   } | sort)
EOF
  fi

  if [ "${#files[@]}" -eq 0 ]; then
    echo "::error::[CHECKOUT0] no workflow files found under .github/workflows — nothing was checked"
    return 1
  fi

  local f
  for f in "${files[@]}"; do
    LOCAL_SEEN="$LOCAL_SEEN$f|"
  done
  for f in "${files[@]}"; do
    check_file "$f"
  done

  if [ "$fail" -eq 0 ]; then
    echo "checkout history clean: ${#files[@]} file(s)"
  fi
  return "$fail"
}

main "$@"
