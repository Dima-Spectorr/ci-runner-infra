#!/usr/bin/env bash
# Self-test for the tiered roll-up rule. Both directions are asserted: every
# skip the verdict expects is green, and every skip it does NOT expect — the
# one that would merge a pull request whose T2 never ran — is red.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$HERE/tiered-rollup.sh"

PASS=0
FAIL=0
expect() { # <ok|fail> <desc> <select> <verdict> <t1> <t2> <draft> <force>
  local want="$1" desc="$2" got
  shift 2
  got=$(tiered_rollup "$@")
  if [[ "$got" == "$want:"* ]]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n  args: %s\n  want: %s:*\n  got:  %s\n' "$desc" "$*" "$want" "$got"
  fi
}

# --- green -------------------------------------------------------------------
expect ok "documentation only: both tiers skipped" success none skipped skipped false false
expect ok "targets: T1 then T2 green" success targets success success false false
expect ok "full: T1 skipped by design, T2 green" success full skipped success false false
expect ok "draft with force-full: T2 ran and is green" success targets success success true true

# --- red: the skips nobody expected ------------------------------------------
expect fail "targets: T2 skipped on a ready PR is not green" success targets success skipped false false
expect fail "targets: T1 skipped is not green" success targets skipped success false false
expect fail "full: T2 skipped on a ready PR is not green" success full skipped skipped false false
expect fail "draft: T2 skipped by design still does not report green" success targets success skipped true false
expect fail "draft full: T2 skipped by design still does not report green" success full skipped skipped true false
expect fail "force-full draft: T2 skipped is a failure, not the draft case" success targets success skipped true true

# --- red: real failures --------------------------------------------------------
expect fail "T1 red" success targets failure skipped false false
expect fail "T2 red" success targets success failure false false
expect fail "full: T2 red" success full skipped failure false false
expect fail "full: T1 ran and red" success full failure success false false
expect fail "none: a tier ran and failed" success none failure skipped false false
expect fail "selection job failed" failure targets success success false false
expect fail "selection job skipped" skipped none skipped skipped false false
expect fail "a cancelled tier is never green" success targets success cancelled false false
expect fail "an unknown result is never green" success targets success neutral false false
expect fail "an unknown verdict is never green" success partial success success false false
expect fail "an empty verdict is never green" success "" success success false false

# --- t2-external: the caller owns T2; this roll-up proves T0+T1 only -----------
expect ok "external: targets, T1 green" success targets success skipped false false true
expect ok "external: full, T1 skipped by design" success full skipped skipped false false true
expect ok "external: none" success none skipped skipped false false true
expect fail "external: T1 red" success targets failure skipped false false true
expect fail "external: T1 skipped on targets" success targets skipped skipped false false true
expect fail "external: T1 cancelled" success targets cancelled skipped false false true
expect fail "external: this workflow's T2 ran anyway" success targets success success false false true
expect fail "external: selection failed" failure targets success skipped false false true
expect fail "external: unknown verdict" success partial success skipped false false true

# --- run-selection.py: the T1 driver runs what was selected, and refuses what
# it cannot run rather than skipping it ------------------------------------------
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cat >"$WORK/sel.json" <<'JSON'
{"verdict": "targets", "targets": [
  {"tool": "vitest", "package": "apps/api", "files": ["src/a.test.ts"]},
  {"tool": "jest", "package": "web", "files": []},
  {"tool": "go", "package": ".", "files": ["./pkg/a"]},
  {"tool": "node-test", "package": "svc/gw", "files": ["src/a.test.ts"]},
  {"tool": "node-test", "package": "svc/bo", "files": []},
  {"tool": "pytest", "package": ".", "files": ["tests/test_a.py"]}]}
JSON
out=$(python3 "$HERE/run-selection.py" "$WORK/sel.json" --dry-run 2>&1)
check_line() { # <desc> <expected substring>
  if grep -qF -- "$2" <<<"$out"; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); printf 'FAIL: %s\n  want line containing: %s\n  got:\n%s\n' "$1" "$2" "$out"; fi
}
check_line "vitest target runs its files from its package" "(cd apps/api && npx --no-install vitest run --passWithNoTests src/a.test.ts)"
check_line "jest with no files runs the whole package" "(cd web && npx --no-install jest --passWithNoTests)"
check_line "go target tests its package dirs" "(cd . && go test ./pkg/a)"
check_line "node-test target runs its files with the built-in runner" "(cd svc/gw && node --test src/a.test.ts)"
check_line "node-test with no files runs the package's own test script" "(cd svc/bo && npm test)"
check_line "pytest target runs its files" "(cd . && python3 -m pytest tests/test_a.py)"
echo '{"verdict": "targets", "targets": [{"tool": "unknown", "package": "x", "files": ["a"]}]}' >"$WORK/unk.json"
if python3 "$HERE/run-selection.py" "$WORK/unk.json" --dry-run >/dev/null 2>&1; then
  FAIL=$((FAIL + 1)); echo "FAIL: an unknown runner must be an error, never a silent skip"
else PASS=$((PASS + 1)); fi
echo '{"verdict": "full", "targets": []}' >"$WORK/full.json"
if python3 "$HERE/run-selection.py" "$WORK/full.json" --dry-run >/dev/null 2>&1; then PASS=$((PASS + 1)); else
  FAIL=$((FAIL + 1)); echo "FAIL: a non-targets verdict runs nothing and exits 0"; fi

echo "tiered-rollup self-test: $PASS passed, $FAIL failed"
[ "$PASS" -gt 0 ] || { echo "FAIL: no assertion ran"; exit 1; }
[ "$FAIL" -eq 0 ]
