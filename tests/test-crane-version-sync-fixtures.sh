#!/usr/bin/env bash
# Offline, hermetic test suite for tests/test-crane-version-sync.sh (the CI crane pin check).
#
# Each case copies the repo's real pixi.lock, .github/actions/setup-crane/action.yml and
# .github/workflows/ into a temporary sandbox, breaks one thing, runs the REAL check from the
# sandbox root and asserts the exit code plus a message substring. Case (a) is the unmodified
# copy, so it also fails if the committed files drift apart. No network, no crane, no git.
# Cases (o) cover check (7): validate-base-pins.yml, which runs the check, must trigger on every
# workflow change (and on the check's other inputs), or a PR changing only another workflow
# would skip it.
#
# The check is new code, so these cases guard its own grep/sed logic against silent false
# passes. Mutation evidence (temp copies of the check, not committed): dropping the workflow
# comment filter fails (e2); requiring the local action to be unquoted fails (d3); not
# requiring an ARM64 pin fails (h); dropping the URL check fails (k1); also reading the
# action's comment lines fails (g2, k2); matching the bare words "crane version" (which the
# header and an ::error:: message contain) instead of the $(crane version) call, or dropping
# that check, fails (m). For check (7): also counting paths-ignore: items fails (o4); ignoring
# which event a paths: list belongs to fails (o1)-(o4); reading commented-out items fails (o3).
#
# Portable to macOS's bash 3.2 and BSD userland as well as GNU/Linux CI: fixtures are edited
# with `perl -pi -e` (see edit below), never GNU-only `sed -i`, `0,/re/` or `\U`.
#
# The perl programs passed to edit are single-quoted on purpose ($1, $& and $ENV{...} are perl's):
# shellcheck disable=SC2016
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHECK="$REPO_ROOT/tests/test-crane-version-sync.sh"
[ -f "$CHECK" ] || { echo "ERROR: check not found: $CHECK"; exit 1; }
for f in pixi.lock .github/actions/setup-crane/action.yml; do
  [ -f "$REPO_ROOT/$f" ] || { echo "ERROR: fixture source not found: $REPO_ROOT/$f"; exit 1; }
done

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT
TREE="$SANDBOX/tree"
ACTION="$TREE/.github/actions/setup-crane/action.yml"
WF="$TREE/.github/workflows"

PASS_COUNT=0
FAIL_COUNT=0
pass_case() { echo "PASS: $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail_case() { echo "FAIL: $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }

# reset_tree: a fresh copy of the real files under $TREE.
reset_tree() {
  rm -rf "$TREE"
  mkdir -p "$TREE/.github/actions/setup-crane" "$WF"
  cp "$REPO_ROOT/pixi.lock" "$TREE/pixi.lock"
  cp "$REPO_ROOT/.github/actions/setup-crane/action.yml" "$ACTION"
  cp "$REPO_ROOT"/.github/workflows/*.yml "$WF/"
}

# edit <file> <perl code>: edit <file> in place with `perl -pi -e <code>` (portable, unlike
# GNU `sed -i`). A fixture edit that changes nothing is recorded as a failure: otherwise the case
# would silently test the unmodified file.
edit() {
  cp "$1" "$SANDBOX/before-edit"
  perl -pi -e "$2" "$1"
  if cmp -s "$1" "$SANDBOX/before-edit"; then
    fail_case "fixture setup: perl -pi -e '$2' changed nothing in ${1#"$TREE"/}"
  fi
}

# add_workflow <file> <steps...>: a one-job workflow whose steps are the given lines (6-space
# indented under `steps:` by the caller).
add_workflow() {
  local file="$1"; shift
  {
    printf 'name: Fixture\non: workflow_dispatch\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n'
    printf '%s\n' "$@"
  } > "$WF/$file"
}

# run_check [dir]: run the real check from <dir> (default: $TREE). Sets $OUTPUT and $RC.
run_check() {
  local dir="${1:-$TREE}" rc=0
  OUTPUT=$(cd "$dir" && bash "$CHECK" 2>&1) || rc=$?
  RC=$rc
}

# expect <label> <exit code> [<fixed substring>...]: assert the last run_check result.
expect() {
  local label="$1" want_rc="$2" s ok=1; shift 2
  if [ "$RC" -ne "$want_rc" ]; then
    fail_case "$label: expected exit $want_rc, got $RC"; ok=0
  fi
  for s in "$@"; do
    if ! grep -qF -- "$s" <<<"$OUTPUT"; then
      fail_case "$label: output lacks '$s'"; ok=0
    fi
  done
  if [ "$ok" -eq 1 ]; then
    pass_case "$label"
  else
    printf '%s\n' "$OUTPUT" | sed 's/^/    | /'
  fi
}

# awk, not `head -1`: under pipefail, grep can die of SIGPIPE when head exits early (seen with
# busybox grep), which would abort the suite.
lock_v=$(grep -oE '/crane-[0-9]+\.[0-9]+\.[0-9]+-' "$REPO_ROOT/pixi.lock" \
         | awk 'NR == 1 { sub(/^\/crane-/, ""); sub(/-$/, ""); print }')
[ -n "$lock_v" ] || { echo "ERROR: no crane version in $REPO_ROOT/pixi.lock"; exit 1; }
export LOCK_V="$lock_v"  # read by perl edits below as $ENV{LOCK_V}
LOCAL_USE='      - uses: ./.github/actions/setup-crane'
RUN_CRANE='      - run: crane digest registry.access.redhat.com/ubi9/ubi-minimal:9.5'

echo "=== (a) the real files, unmodified -> exit 0 ==="
reset_tree
run_check
expect "(a) real tree" 0 "CRANE_VERSION ${lock_v} == pixi.lock crane ${lock_v}" \
  "PASS: .github/workflows/validate-base-pins.yml: runs crane via ./.github/actions/setup-crane" \
  "PASS: .github/workflows/base-drift.yml: runs crane via ./.github/actions/setup-crane" \
  "PASS: .github/workflows/validate-base-pins.yml: on.pull_request.paths includes every input of this check" \
  "PASS: .github/workflows/validate-base-pins.yml: on.push.paths includes every input of this check"

echo ""
echo "=== (b) action CRANE_VERSION != pixi.lock -> exit 1 ==="
reset_tree
edit "$ACTION" 's/^([[:space:]]*CRANE_VERSION:).*/$1 "99.0.0"/'
run_check
expect "(b) version drift" 1 "CRANE_VERSION 99.0.0 != pixi.lock crane ${lock_v}"

echo ""
echo "=== (c) pixi.lock with two crane versions -> exit 1 ==="
reset_tree
# Only the first crane package URL in the file changes.
edit "$TREE/pixi.lock" '$done ||= s{/crane-[0-9.]+-}{/crane-99.0.0-}'
run_check
expect "(c) split lock" 1 "expected one crane version across platforms"
reset_tree
edit "$TREE/pixi.lock" 's{/crane-[0-9.]+-}{/notcrane-0-}g'
run_check
expect "(c2) no crane in lock" 1 "pixi.lock: no crane package found"

echo ""
echo "=== (d) third-party setup-crane in a workflow -> exit 1; quoted local ref -> exit 0 ==="
reset_tree
add_workflow third.yml '      - uses: imjasonh/setup-crane@v0.7' "$RUN_CRANE"
run_check
expect "(d1) third-party setup-crane" 1 "third.yml: uses a third-party setup-crane action" \
  "third.yml: runs crane but does not use ./.github/actions/setup-crane"
reset_tree
add_workflow quoted.yml '      - uses: "imjasonh/setup-crane@feee3b6bb0d4c68370f256a4502498c9227e5c6b"' "$LOCAL_USE" "$RUN_CRANE"
run_check
expect "(d2) quoted, SHA-pinned third-party setup-crane" 1 "quoted.yml: uses a third-party setup-crane action"
reset_tree
add_workflow localq.yml "      - uses: './.github/actions/setup-crane'" "$RUN_CRANE"
run_check
expect "(d3) quoted local action is accepted" 0 "PASS: .github/workflows/localq.yml: runs crane via ./.github/actions/setup-crane"

echo ""
echo "=== (e) crane without the local action -> exit 1; crane only in a comment -> exit 0 ==="
reset_tree
# shellcheck disable=SC2016  # the $(...) is workflow text, written literally
add_workflow bare.yml '      - name: Resolve' '        run: |' '          new=$(crane digest "$ref")'
run_check
expect "(e1) crane run without the action" 1 "bare.yml: runs crane but does not use ./.github/actions/setup-crane"
reset_tree
add_workflow comment.yml '      # crane digest is not needed here; see base-drift.yml' '      - run: echo ok'
run_check
expect "(e2) crane mentioned only in a comment" 0
if grep -q 'comment.yml' <<<"$OUTPUT"; then
  fail_case "(e2) a comment-only mention should not be reported"
else
  pass_case "(e2) comment-only mention not reported"
fi

echo ""
echo "=== (f) malformed SHA-256 pins -> exit 1 ==="
reset_tree
edit "$ACTION" 's/^([[:space:]]*CRANE_SHA256_X64:[[:space:]]*[0-9a-f]{63})[0-9a-f]/$1/'
run_check
expect "(f1) 63-char SHA" 1 "is not 64 lowercase hex"
reset_tree
edit "$ACTION" 'tr/a-f/A-F/ if /CRANE_SHA256_ARM64:/'
run_check
expect "(f2) uppercase SHA" 1 "is not 64 lowercase hex"

echo ""
echo "=== (g) download not checksum-verified -> exit 1 ==="
reset_tree
edit "$ACTION" 's/sha256sum[[:space:]]+-c/cat/'
run_check
expect "(g1) no sha256sum -c" 1 "not checksum-verified (sha256sum -c)"
reset_tree
# The verification is gone from the script but a comment still mentions it.
edit "$ACTION" 's/sha256sum[[:space:]]+-c/cat/; s/^([[:space:]]*)set -euo pipefail$/$&\n$1# the download is checked with sha256sum -c below/'
grep -qE '^[[:space:]]*# .*sha256sum -c' "$ACTION" || fail_case "(g2) fixture setup: comment not inserted"
run_check
expect "(g2) sha256sum -c only in a comment" 1 "not checksum-verified (sha256sum -c)"

echo ""
echo "=== (h) no ARM64 pin -> exit 1 ==="
reset_tree
edit "$ACTION" '$_ = "" if /CRANE_SHA256_ARM64:/'
run_check
expect "(h) missing CRANE_SHA256_ARM64" 1 "no CRANE_SHA256_ARM64 pinned"

echo ""
echo "=== (i) action missing -> exit 1 ==="
reset_tree
rm -f "$ACTION"
run_check
expect "(i) no local action" 1 ".github/actions/setup-crane/action.yml missing"

echo ""
echo "=== (j) two CRANE_VERSION definitions -> exit 1 ==="
reset_tree
edit "$ACTION" 's/^([[:space:]]*)(CRANE_VERSION:.*)/${1}${2}\n${1}CRANE_VERSION: "$ENV{LOCK_V}"/'
run_check
expect "(j) duplicate CRANE_VERSION" 1 "expected exactly one CRANE_VERSION definition, got 2"

echo ""
echo "=== (k) download URL hard-codes the version -> exit 1 ==="
reset_tree
edit "$ACTION" 's|releases/download/v\$\{CRANE_VERSION\}/|releases/download/v$ENV{LOCK_V}/|'
run_check
expect "(k1) URL not driven by CRANE_VERSION" 1 "the pin must drive the download"
reset_tree
# Same, but a comment still shows the CRANE_VERSION-driven URL.
edit "$ACTION" 's|releases/download/v\$\{CRANE_VERSION\}/|releases/download/v$ENV{LOCK_V}/|'
edit "$ACTION" 's|^([[:space:]]*)set -euo pipefail$|$&\n$1# was: releases/download/v\${CRANE_VERSION}/|'
grep -qF "# was: releases/download/v\${CRANE_VERSION}/" "$ACTION" || fail_case "(k2) fixture setup: comment not inserted"
run_check
expect "(k2) CRANE_VERSION URL only in a comment" 1 "the pin must drive the download"

echo ""
echo "=== (l) run from a directory without pixi.lock -> exit 1 ==="
mkdir -p "$SANDBOX/elsewhere"
run_check "$SANDBOX/elsewhere"
expect "(l) repo-root guard" 1 "run from the repo root"

echo ""
echo "=== (m) installed crane not checked with \$(crane version) -> exit 1 ==="
reset_tree
# The version check is defeated, while the header comment and the ::error:: text still say
# "crane version".
edit "$ACTION" 's/got=\$\(crane version\)/got="\$CRANE_VERSION"/'
# shellcheck disable=SC2016  # literal text
if grep -qF 'got=$(crane version)' "$ACTION" || ! grep -qE 'crane[[:space:]]+version' "$ACTION"; then
  fail_case "(m) fixture setup: expected the invocation gone and the prose still present"
fi
run_check
expect "(m) no \$(crane version) invocation" 1 "not checked with 'crane version'"

echo ""
echo "=== (n) download not retried / not time-bounded per attempt -> exit 1 ==="
reset_tree
edit "$ACTION" 's/[[:space:]]--retry[[:space:]]+[0-9]+//'
run_check
expect "(n1) curl without --retry" 1 "download is not retried (curl --retry N)"
reset_tree
# Without a per-attempt cap, a transfer that stalls after connecting hangs the job instead of
# failing and being retried.
edit "$ACTION" 's/[[:space:]]--max-time[[:space:]]+[0-9]+//'
run_check
expect "(n2) curl without --max-time" 1 "download attempt is not time-bounded (curl --max-time)"

echo ""
echo "=== (o) validate-base-pins.yml must run on every workflow change -> exit 1 if not ==="
VBP="$WF/validate-base-pins.yml"
# A '.github/workflows/**' list item, any quoting; perl reads it as $ENV{WF_ITEM}.
export WF_ITEM='^[[:space:]]*-[[:space:]]*["\x27]?\.github/workflows/\*\*["\x27]?[[:space:]]*$'
reset_tree
# The first such item is on.pull_request's, the second on.push's.
edit "$VBP" '$_ = "" if /$ENV{WF_ITEM}/ && ++$n == 1'
run_check
expect "(o1) pull_request paths without .github/workflows/**" 1 \
  "validate-base-pins.yml: on.pull_request.paths lacks '.github/workflows/**'"
if grep -q "on.push.paths lacks" <<<"$OUTPUT"; then fail_case "(o1) on.push.paths wrongly reported"; fi
reset_tree
edit "$VBP" '$_ = "" if /$ENV{WF_ITEM}/ && ++$n == 2'
run_check
expect "(o2) push paths without .github/workflows/**" 1 \
  "validate-base-pins.yml: on.push.paths lacks '.github/workflows/**'"
reset_tree
# Commented out: a comment must not count as a filter.
edit "$VBP" 's/-/# -/ if /$ENV{WF_ITEM}/ && ++$n == 1'
run_check
expect "(o3) .github/workflows/** only in a comment" 1 \
  "validate-base-pins.yml: on.pull_request.paths lacks '.github/workflows/**'"
reset_tree
# Only paths: counts: under paths-ignore: the same globs mean the opposite.
edit "$VBP" 's/paths:/paths-ignore:/ if /^[[:space:]]*paths:/ && ++$n == 2'
run_check
expect "(o4) push filter is paths-ignore:" 1 "validate-base-pins.yml: on.push.paths lacks '.github/workflows/**'" \
  "validate-base-pins.yml: on.push.paths lacks 'pixi.lock'"
reset_tree
# A double-quoted item with a trailing comment is still recognised.
edit "$VBP" 's/[\x27"].*/".github\/workflows\/**"  # every workflow/ if /$ENV{WF_ITEM}/ && ++$n == 1'
grep -qF '".github/workflows/**"  # every workflow' "$VBP" || fail_case "(o5) fixture setup: item not rewritten"
run_check
expect "(o5) double-quoted item with a comment" 0 \
  "PASS: .github/workflows/validate-base-pins.yml: on.pull_request.paths includes every input of this check"
reset_tree
rm -f "$VBP"
run_check
expect "(o6) validate-base-pins.yml missing" 1 ".github/workflows/validate-base-pins.yml missing"

echo ""
echo "=================================================================="
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
echo "=================================================================="
if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi
exit 0
