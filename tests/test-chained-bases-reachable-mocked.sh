#!/usr/bin/env bash
# Offline, hermetic test suite for tests/test-chained-bases-reachable.sh (the network guard that
# asserts every chained ARG BASE_CONTAINER pin resolves in GHCR and covers the platforms declared
# in the sibling image.yaml).
#
# Design mirrors tests/test-repin-chained-base.sh: each case builds a small images/ tree in a
# temporary sandbox and runs the REAL guard from inside it, with a stub `crane` on a curated PATH.
# No network, no real crane.
#
#   * Stub crane: fixture-driven. `crane manifest <ref>` appends <ref> to calls.log, then replays
#     <key>.out to stdout, <key>.err to stderr and exits with <key>.rc, where <key> is <ref> with
#     '/', ':' and '@' replaced by '_' (written by the stub() helper below). A ref with no fixture
#     exits 99 with "stub crane: no fixture for <ref>"; any other subcommand exits 98. Both are
#     also appended to misses.log, and run_guard fails the case when that log is not empty: the
#     guard turns a crane failure into a FAIL line, so a negative case would otherwise pass on a
#     missing or typo'd fixture. Only the self-check (q) expects a miss (EXPECT_MISS=1).
#   * Curated PATH: the guard sees only stubbin/ (crane), jqbin/ (jq) and toolbin/ (bash, grep,
#     sed, awk, tail, dirname, mktemp, rm, cat, tr). Those tools are resolved from /usr/bin:/bin
#     first, so a wrapper earlier on the caller's PATH is not picked up, and a real crane (from
#     setup-crane or pixi) is never visible. Dropping stubbin/ or jqbin/ simulates a missing tool.
#   * jq is the caller's jq (pixi's locally, the runner's in CI). This suite errors out, rather
#     than skipping, when there is none.
#
# Cases (a) to (q) are characterization tests: the guard already behaved this way, so they
# passed on their first run. Mutation evidence: each sed mutant below, applied to a temporary copy
# of the guard and run with GUARD=<copy> (not committed), turns this suite red:
#   M1 add DENIED to is_absent_error's pattern              -> (d1): SKIP, exit 0
#   M2 require_tool's `if [ -n "${CHAINED_BASES_STRICT:-}" ]` -> `if false`
#                                                           -> (k3), (k4): SKIP, exit 0
#   M3 the unreachable-digest `fail "..."` -> `skip "..."`  -> (c), (e1), (e2), (n2): exit 0
#   M4 `if [ -n "$missing" ]` -> `if false` (platform check) -> (g), (l4), (r3), (r6), (r7),
#                                                              (w1), (w2), (w3)
#   M5 `if ! bad=$(canonical_platforms ...)` -> `if false` (early image.yaml platform check)
#                                                           -> (r5), (s1), (t1), (t2), (t3), (u7)
#   M6 a declared_platforms refusal falls back to linux/amd64 (`want=$(...) || want=linux/amd64`)
#       -> (l2), (u1)-(u6), (u8)-(u16), (w4), (w5), (y1)-(y13), (z2)-(z4), (z8)-(z15), (z17)-(z19),
#          (z24)-(z35)
#   M7 a declared_platforms refusal ignored (its reason becomes the wanted platform, which
#      canonical_platforms refuses without naming the line)  -> the cases of M6 but (l2)
# The (y) and (z) cases came with #122's read_platforms, mutated there as M6-M24; the merge of
# #122's round-3 fixes (18f3e53) dropped that reader for declared_platforms. These copies of
# scripts/lib/platforms.sh (in the temp tree below, scripts/lib a mutated copy, not a symlink)
# each turn the named cases red:
#   D1 no second-platforms-key refusal                      -> (z2), (z3)
#   D2 a `---` accepted after content                       -> (z4)
#   D3 an indented first line accepted                      -> (w5), (z13)
#   D4 quoted keys not read as keys                         -> (w1), (w2), (z5), (z6)
#   D5 no space allowed before a key's colon                -> (w3), (z7)
#   D6 a BOM not stripped from line 1                       -> (z16)
#   D7 a value after the platforms key ignored              -> (w4), (z18), (z19)
#   D8 comment lines not skipped                            -> (v1), (z1), (z20)
#   D9 a non-item line in the block skipped, not refused    -> (y1), (y2), (y11), (y12)
#   D10 no indentation check on items                       -> (y10)
#   D11 no line-break check (lone CR, U+0085, U+2028, U+2029) -> (u6), (w5), (z24)-(z35)
# (Before the guard used scripts/lib/platforms.sh, M4 was `grep -qw "$p" <<<"$have"` -> `true`,
# which turned (g) and (l4) red.)
#
# TDD for the shared platform helpers (#52): (r1) arm/v7 covered, (r3) has-list without the
# unknown/unknown attestation entry, (r4) attestation-only index, (r5) invalid image.yaml platform
# and (r6) linux/arm against arm/v6 FAILED against the old `os/arch` + `grep -qw` check and pass
# now. (r2) arm64 against arm64/v8 and (r7) arm/v6 against arm/v7 passed before too; they guard
# against an exact-match regression.
# (s) a jq that is on PATH but fails at run time is reported as a jq failure; it FAILED while the
# library turned any jq failure into "is not a non-empty image index". (r8) a malformed index entry
# is blamed on the index; it FAILED while every malformed platform was reported as image.yaml's.
# (r9) an index architecture "amd64 linux/arm64" and (r10) an arm entry with variant 6 (a number)
# PASSED (wrongly: the first read as two platforms, the second as arm/v7) until index_platforms
# validated each platform component; both now FAIL, blamed on the index.
# (t1) to (t3) a malformed image.yaml platform with the parent tag unpublished got the bootstrap
# SKIP (exit 0, strict or not) until the guard validated its platforms (canonical_platforms)
# before the tag probe; they FAILED first. (r5) and (s1) moved to that earlier check and now
# assert no registry call; (s2) keeps a jq failure inside index_platforms covered.
# (u1) to (u3) an image.yaml value '-r', '--arg' or '--' with the parent tag unpublished: jq took
# '-r' and '--' as options and '--arg' as one missing its operands, so canonical_platforms passed
# (SKIP, exit 0) or failed as a jq error; they FAILED first and now fail as invalid wanted platforms.
# (u4) to (u7) an image.yaml value outside containerd's platform specifier alphabet ('$', U+00A0,
# U+0085, an os with '.') with the parent tag unpublished got the bootstrap SKIP, and (r11) an
# index entry whose os has a U+00A0 PASSED, until component_problem checked that alphabet; they
# FAILED first. (u6) now fails earlier, in the image.yaml reader, which refuses the line: YAML ends
# a line at U+0085.
# (u8) to (u16) and (v1) FAILED against the read_platforms that deleted every double quote and
# whitespace character and dropped empty items: "linux/amd 64", a tab inside, a '#' glued to the
# value and an unmatched quote read as valid platforms (bootstrap SKIP), and "", a bare '-' and a
# comment-only item vanished beside a valid entry (SKIP; PASS with a published parent). Single
# quotes were kept, so (u12) '' failed as the value '' and (v1) failed on 'linux/arm64'. (v2)
# CRLF passed before and after. Under bash 3.2 (macOS /bin/bash) every case failed with
# "mapfile: command not found" until the guard filled WANT with a read loop.
# Since the merge with PR #123, the guard reads image.yaml with declared_platforms
# (scripts/lib/platforms.sh), which replaced read_platforms and reads only items it can read
# exactly: of the values in (u) only (u7) reaches canonical_platforms (as written). The reader
# refuses the others, showing the line, before canonical_platforms and before any registry call:
# (u6) as a NEL line break inside a line, the rest as an item it cannot parse. (v1) and (v2) pass
# through it.
# (w) quoted / spaced platforms keys and an anchored list (PR #123 review): against the reader
# that knew only a plain `platforms:` key, (w1)-(w3) PASSED an index without the declared
# linux/arm64 (the key was read as absent, so only the linux/amd64 default was checked) and (w4)
# failed without naming the line: 79 passed, 10 failed.
# (w5) image.yaml layouts the reader does not follow (second PR #123 review: an anchor or tag on the
# key, a flow mapping on the `---` line, an indented root mapping, an escaped quoted key, an LS line
# break, a multi-line quoted value): against the reader that only knew more key spellings the guard
# PASSED all seven against an index lacking a platform yq reads: 86 passed, 28 failed.
# (w1) to (w5) are named (t1) to (t5), then (u1) to (u5), in this branch's earlier commit messages.
#
# (y1) to (y13) FAILED against the read_platforms that judged only what it saw on each item's own
# line: (y1) and (y2) a continuation line, (y10) a more-indented '- ' line and (y12)
# '-linux/amd64' PASSED (registry called; YAML's folded value was never checked), and the rest
# failed without naming the line: (y11) as "has a 'platforms:' key but none parsed", the others on
# the item's first line ('invalid wanted platform "|-"', '"\"linux/arm64"', ...). (z1), comment
# and blank lines in the block, passed before and after.
#
# (z2) to (z16) PASSED, registry called, against the reader that knew only plain `platforms:`
# lines and ignored every other top-level line: (z2) checked the first key's linux/amd64, (z3) and
# (z4) both keys' platforms, where yq reads only the last key (or each document); (z5)-(z14) and
# (z16) checked the default linux/amd64 where yq reads linux/arm64; (z15) checked linux/arm64 from
# a file yq cannot read. (z17)-(z19) already FAILED as "none parsed", and the controls (z20)-(z23)
# passed, before and after.
#
# (z24) to (z35) PASSED, registry called, against the reader that split lines only at LF, as awk
# does: a platforms key after a lone CR, U+0085, U+2028 or U+2029 (after a key, a comment or an
# item's comment) shared an awk line with the text before it, so the guard checked the default
# linux/amd64, or the first key's, where yq and PyYAML read linux/arm64. (u6) already failed, later
# (as an invalid wanted platform), and (v2) CRLF passed, before and after.
#
# Since the merge of #122's round-3 fixes into this branch, (y), (z) and (u6) run against the
# guard's declared_platforms instead of read_platforms. Every FAIL case still FAILs, strict or not,
# before any registry call, naming the line, in declared_platforms' words ("has a 'platforms:'
# item this reader cannot parse (line N: ...)", "uses an unsupported image.yaml layout (line N:
# ...): ...", "has more than one top-level 'platforms:' key (lines 2 and 4)"); for (y6), (y7) and
# (y13) the line named is the one that opens the item, not its continuation. (z5)-(z7) and (z16),
# a quoted key, a space before the colon and a BOM before the key, are read as yq 4.44.6 and PyYAML
# read them (linux/arm64), so they moved to the read-as-yq table, against an index with only
# linux/arm64. (u6) keeps its row in the (u) table; #122's separate (u6) case was dropped.
#
# Fixture misses: the stub's own "no fixture" error is a crane failure, which the guard reports as
# a FAIL like the registry error a negative case expects, so a typo'd stub() fixture used to pass.
# Renaming the (d) table's tag fixture, the (e) table's digest fixture or (n2)'s b-fail digest
# fixture in a temporary copy of this harness left it green (78 passed); each now fails both the
# misses.log check in run_guard and the case's verbatim-error (`contains`) assertion.
#
# The guard sources scripts/lib/platforms.sh relative to its own path, so a mutant copy goes in a
# temp tree next to a scripts/lib symlink: <tmp>/tests/guard.sh + <tmp>/scripts/lib -> scripts/lib.
#
# Usage:
#   bash tests/test-chained-bases-reachable-mocked.sh      (pixi run test-chained-bases-reachable-mocked)
#   GUARD=/tmp/mut/tests/guard.sh bash tests/test-chained-bases-reachable-mocked.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GUARD="${GUARD:-$REPO_ROOT/tests/test-chained-bases-reachable.sh}"
[ -f "$GUARD" ] || { echo "ERROR: guard not found: $GUARD"; exit 1; }
# Absolute, because each case runs the guard from inside the sandbox (GUARD=tests/... works too).
GUARD="$(cd "$(dirname "$GUARD")" && pwd)/$(basename "$GUARD")"
JQ=$(type -P jq) || { echo "ERROR: jq not on PATH (the guard under test needs it; run 'pixi install')"; exit 1; }

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

REPO="$SANDBOX/repo"          # fake repo root: cwd of the guard; holds only images/
STUB="$SANDBOX/stub"          # fixtures, calls.log and misses.log for the stub crane
STUBBIN="$SANDBOX/stubbin"    # stub crane
JQBIN="$SANDBOX/jqbin"        # jq
TOOLBIN="$SANDBOX/toolbin"    # everything else the guard (and the stub) runs
mkdir -p "$REPO" "$STUB" "$STUBBIN" "$JQBIN" "$TOOLBIN" "$SANDBOX/not-a-repo"

for t in bash grep sed awk tail dirname mktemp rm cat tr; do
  p=$(PATH=/usr/bin:/bin type -P "$t" || type -P "$t") || { echo "ERROR: '$t' not found"; exit 1; }
  ln -s "$p" "$TOOLBIN/$t"
done
ln -s "$JQ" "$JQBIN/jq"

cat > "$STUBBIN/crane" <<'STUBEOF'
#!/usr/bin/env bash
# Stub crane (tests/test-chained-bases-reachable-mocked.sh): replays per-ref fixtures.
if [ "${1:-}" != manifest ] || [ "$#" -ne 2 ]; then
  printf 'unsupported call: crane %s\n' "$*" >> "$CRANE_STUB_DIR/misses.log"
  echo "stub crane: unsupported call: crane $*" >&2; exit 98
fi
printf '%s\n' "$2" >> "$CRANE_STUB_DIR/calls.log"
key=$(printf '%s' "$2" | tr '/:@' '___')
if [ ! -f "$CRANE_STUB_DIR/$key.rc" ]; then
  printf 'no fixture for %s\n' "$2" >> "$CRANE_STUB_DIR/misses.log"
  echo "stub crane: no fixture for $2" >&2; exit 99
fi
cat "$CRANE_STUB_DIR/$key.out"
cat "$CRANE_STUB_DIR/$key.err" >&2
exit "$(cat "$CRANE_STUB_DIR/$key.rc")"
STUBEOF
chmod +x "$STUBBIN/crane"

DEFAULT_PATH="$STUBBIN:$JQBIN:$TOOLBIN"

R="ghcr.io/nq-rdl/parent-ubi9"   # the parent every chained fixture points at
R2="ghcr.io/nq-rdl/other-ubi9"
R3="ghcr.io/nq-rdl/third-ubi9"
PH="sha256:0000000000000000000000000000000000000000000000000000000000000000"
DG="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
DG2="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
# Real crane 0.21.6 error text, captured from ghcr.io/nq-rdl.
ABSENT_TAG="Error: fetching manifest $R:1.0: GET https://ghcr.io/v2/nq-rdl/parent-ubi9/manifests/1.0: MANIFEST_UNKNOWN: manifest unknown"
ABSENT_DIGEST="Error: fetching manifest $R@$PH: GET https://ghcr.io/v2/nq-rdl/parent-ubi9/manifests/$PH: MANIFEST_UNKNOWN: manifest unknown"
NOCRED='2026/12/21 07:30:29 No matching credentials were found for "ghcr.io"'

PASS_COUNT=0
FAIL_COUNT=0
pass_case() { echo "PASS: $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail_case() { echo "FAIL: $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }

# reset_case: empty images/ tree, no fixtures, empty calls.log and misses.log.
reset_case() {
  rm -rf "$REPO/images" "$STUB"
  mkdir -p "$REPO/images" "$STUB"
  : > "$STUB/calls.log"
  : > "$STUB/misses.log"
}

# stub <ref> <rc> [<stdout>] [<stderr>]: fixture for `crane manifest <ref>`.
stub() {
  local key
  key=$(printf '%s' "$1" | tr '/:@' '___')
  printf '%s' "$2" > "$STUB/$key.rc"
  printf '%s' "${3:-}" > "$STUB/$key.out"
  if [ -n "${4:-}" ]; then printf '%s\n' "$4" > "$STUB/$key.err"; else : > "$STUB/$key.err"; fi
}

# make_cf <name> <ARG value> [<trailing text on the ARG line>]: a chained Containerfile.
make_cf() {
  local dir="$REPO/images/$1"
  mkdir -p "$dir"
  {
    printf '# syntax=docker/dockerfile:1.7\n'
    printf 'ARG BASE_CONTAINER=%s%s\n' "$2" "${3:-}"
    printf '# hadolint ignore=DL3026\n'
    # shellcheck disable=SC2016  # literal ${BASE_CONTAINER} is intentional: Containerfile syntax
    printf 'FROM ${BASE_CONTAINER}\n'
  } > "$dir/Containerfile"
}

# make_yaml <name> [<platform>...]: image.yaml with a block-list `platforms:` (none: no key).
make_yaml() {
  local dir="$REPO/images/$1" p
  shift
  mkdir -p "$dir"
  {
    printf 'name: test\n'
    if [ "$#" -gt 0 ]; then
      printf 'platforms:\n'
      for p in "$@"; do printf '  - %s\n' "$p"; done
    fi
  } > "$dir/image.yaml"
}

# index_json <os/arch[/variant]>...: an OCI image index. unknown/unknown entries carry the
# attestation-manifest annotation, as buildx writes them (and as our GHCR images have).
index_json() {
  local p os arch variant sep="" entries=""
  for p in "$@"; do
    IFS=/ read -r os arch variant <<<"$p"
    entries+="${sep}{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"digest\":\"$DG2\",\"size\":1"
    entries+=",\"platform\":{\"os\":\"$os\",\"architecture\":\"$arch\"${variant:+,\"variant\":\"$variant\"}}"
    if [ "$os/$arch" = "unknown/unknown" ]; then
      entries+=",\"annotations\":{\"vnd.docker.reference.type\":\"attestation-manifest\"}"
    fi
    entries+="}"
    sep=","
  done
  printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[%s]}' "$entries"
}

# ok_parent <tag ref> <digest ref> <platform>...: tag probe succeeds, digest resolves to an index.
ok_parent() {
  local tag_ref="$1" digest_ref="$2"
  shift 2
  stub "$tag_ref" 0 "$(index_json "$@")"
  stub "$digest_ref" 0 "$(index_json "$@")"
}

# run_guard [strict]: run the real guard from the fake repo root (or $RUN_DIR) on $RUN_PATH
# (default: stub crane + jq + coreutils). CHAINED_BASES_STRICT is set only when asked for.
# Captures combined output in $OUTPUT, the exit code in $RC and the stub crane's misses (calls it
# had no fixture for, one per line) in $MISSES; calls.log holds this run's calls only (see called).
# A miss fails the case unless EXPECT_MISS is set:
# the guard reports any crane failure as a FAIL, so a typo'd fixture would otherwise look like the
# registry error a negative case expects.
run_guard() {
  local strict="${1:-}" rc=0
  : > "$STUB/calls.log"
  : > "$STUB/misses.log"
  OUTPUT=$(cd "${RUN_DIR:-$REPO}" && env -u CHAINED_BASES_STRICT ${strict:+CHAINED_BASES_STRICT=1} \
             PATH="${RUN_PATH:-$DEFAULT_PATH}" CRANE_STUB_DIR="$STUB" "$BASH" "$GUARD" </dev/null 2>&1) || rc=$?
  RC=$rc
  MISSES=$(cat "$STUB/misses.log")
  if [ -n "$MISSES" ] && [ -z "${EXPECT_MISS:-}" ]; then
    fail_case "harness: unexpected stub crane call(s): $(printf '%s' "$MISSES" | tr '\n' '|') (a missing or typo'd stub() fixture; the assertions that follow are not trustworthy)"
    show_output
  fi
}

# show_output: the guard's output, indented, with '::' broken so a captured ::warning:: line does
# not turn into a real workflow annotation.
show_output() { printf '%s\n' "$OUTPUT" | sed 's/::/: :/g; s/^/    | /'; }

# expect <label> <exit code> [<ERE>...]: assert the last run_guard result.
expect() {
  local label="$1" want_rc="$2" re ok=1
  shift 2
  if [ "$RC" -ne "$want_rc" ]; then
    fail_case "$label: expected exit $want_rc, got $RC"; ok=0
  fi
  for re in "$@"; do
    if ! grep -qE -- "$re" <<<"$OUTPUT"; then
      fail_case "$label: output lacks /$re/"; ok=0
    fi
  done
  if [ "$ok" -eq 1 ]; then pass_case "$label"; else show_output; fi
}

# refute <label> <ERE>: the last run_guard output must NOT match.
refute() {
  if grep -qE -- "$2" <<<"$OUTPUT"; then
    fail_case "$1: output unexpectedly matches /$2/"; show_output
  else
    pass_case "$1"
  fi
}

# contains <label> <string>: the last run_guard output contains <string> verbatim (a fixed string:
# registry error text is full of regex metacharacters).
contains() {
  if grep -qF -- "$2" <<<"$OUTPUT"; then
    pass_case "$1"
  else
    fail_case "$1: output lacks [$2]"; show_output
  fi
}

# called / not_called <label> <ref>: in the last run_guard, crane was / was not asked for exactly
# <ref>. no_calls <label>: crane was not called at all in the last run_guard.
called() {
  if grep -qxF -- "$2" "$STUB/calls.log"; then pass_case "$1"
  else fail_case "$1: crane never asked for $2 (calls: $(tr '\n' ' ' < "$STUB/calls.log"))"; fi
}
not_called() {
  if grep -qxF -- "$2" "$STUB/calls.log"; then fail_case "$1: crane was asked for $2"
  else pass_case "$1"; fi
}
no_calls() {
  if [ -s "$STUB/calls.log" ]; then fail_case "$1: crane was called: $(tr '\n' ' ' < "$STUB/calls.log")"
  else pass_case "$1"; fi
}

# ---------------------------------------------------------------------------
echo "=== (a) tag not published yet -> bootstrap SKIP, exit 0, digest never probed ==="
while IFS='|' read -r label err; do
  reset_case
  make_cf child "$R:1.0@$PH"; make_yaml child linux/amd64
  stub "$R:1.0" 1 "" "$err"
  run_guard
  expect "$label: SKIP, exit 0" 0 "^SKIP: images/child/Containerfile: $R:1.0 not published yet" "^No chained bases verified \(1 skipped"
  not_called "$label: pinned digest not probed after the skip" "$R@$PH"
  refute "$label: no ::warning:: outside strict mode" '^::warning::'
done <<TABLE
(a1) MANIFEST_UNKNOWN|$ABSENT_TAG
(a2) NAME_UNKNOWN|Error: fetching manifest $R:1.0: GET https://ghcr.io/v2/nq-rdl/parent-ubi9/manifests/1.0: NAME_UNKNOWN: repository name not known to registry
(a3) HEAD 404|HEAD https://ghcr.io/v2/nq-rdl/parent-ubi9/manifests/1.0: unexpected status code 404 Not Found (HEAD responses have no body, use GET for details)
TABLE

echo ""
echo "=== (b) every chained base skipped under CHAINED_BASES_STRICT -> ::warning::, exit 0 ==="
reset_case
make_cf child "$R:1.0@$PH"; make_yaml child linux/amd64
stub "$R:1.0" 1 "" "$ABSENT_TAG"
run_guard strict
expect "(b) strict all-skip: warning annotation, exit 0" 0 '^::warning::No chained bases verified \(1 skipped'

echo ""
echo "=== (c) tag published, pinned digest unreachable -> FAIL, exit 1 ==="
reset_case
make_cf child "$R:1.0@$PH"; make_yaml child linux/amd64
stub "$R:1.0" 0 "$(index_json linux/amd64)"
stub "$R@$PH" 1 "" "$ABSENT_DIGEST"
run_guard
expect "(c) unreachable digest: FAIL, exit 1" 1 "^FAIL: images/child/Containerfile: pinned digest $PH unreachable in $R" \
  "^1 chained base\(s\) FAILED .*\(0 passed, 0 skipped\)"
contains "(c) unreachable digest: crane's MANIFEST_UNKNOWN relayed" \
  "FAIL: images/child/Containerfile: pinned digest $PH unreachable in $R (placeholder/stale): $ABSENT_DIGEST"
run_guard strict
expect "(c) unreachable digest under strict: still FAIL, exit 1" 1 "^FAIL: .*pinned digest $PH unreachable"

echo ""
echo "=== (d) tag probe auth / rate-limit / network / server errors -> FAIL (fail-closed), exit 1 ==="
while IFS='|' read -r label err; do
  reset_case
  make_cf child "$R:1.0@$DG"; make_yaml child linux/amd64
  stub "$R:1.0" 1 "" "$err"
  run_guard
  expect "$label: FAIL, exit 1" 1 "^FAIL: images/child/Containerfile: querying $R:1.0 failed: "
  contains "$label: crane's own error relayed" "FAIL: images/child/Containerfile: querying $R:1.0 failed: $err"
  not_called "$label: pinned digest not probed" "$R@$DG"
done <<TABLE
(d1) DENIED|Error: fetching manifest $R:1.0: GET https://ghcr.io/token?scope=repository%3Anq-rdl%2Fparent-ubi9%3Apull&service=ghcr.io: DENIED: requested access to the resource is denied
(d2) UNAUTHORIZED|Error: fetching manifest $R:1.0: GET https://ghcr.io/v2/nq-rdl/parent-ubi9/manifests/1.0: UNAUTHORIZED: authentication required
(d3) TOOMANYREQUESTS|Error: fetching manifest $R:1.0: GET https://ghcr.io/v2/nq-rdl/parent-ubi9/manifests/1.0: TOOMANYREQUESTS: retry-after: 60
(d4) HTTP 429|Error: fetching manifest $R:1.0: GET https://ghcr.io/v2/nq-rdl/parent-ubi9/manifests/1.0: unexpected status code 429 Too Many Requests
(d5) DNS failure|Error: fetching manifest $R:1.0: Get "https://ghcr.io/v2/": dial tcp: lookup ghcr.io: no such host
(d6) connection refused|Error: fetching manifest $R:1.0: Get "https://ghcr.io/v2/": dial tcp 140.82.112.33:443: connect: connection refused
(d7) HTTP 500|Error: fetching manifest $R:1.0: GET https://ghcr.io/v2/nq-rdl/parent-ubi9/manifests/1.0: unexpected status code 500 Internal Server Error
TABLE

echo ""
echo "=== (e) tag published, digest probe denied / network error -> FAIL, exit 1 ==="
while IFS='|' read -r label err; do
  reset_case
  make_cf child "$R:1.0@$DG"; make_yaml child linux/amd64
  stub "$R:1.0" 0 "$(index_json linux/amd64)"
  stub "$R@$DG" 1 "" "Error: fetching manifest $R@$DG: $err"
  run_guard
  expect "$label: FAIL, exit 1" 1 "^FAIL: images/child/Containerfile: pinned digest $DG unreachable"
  contains "$label: crane's own error relayed" \
    "FAIL: images/child/Containerfile: pinned digest $DG unreachable in $R (placeholder/stale): Error: fetching manifest $R@$DG: $err"
done <<TABLE
(e1) digest probe DENIED|DENIED: requested access to the resource is denied
(e2) digest probe connection reset|read tcp 10.0.0.2:41234->140.82.112.33:443: read: connection reset by peer
TABLE

echo ""
echo "=== (f) required platform present -> PASS, exit 0; addressed by repo@digest ==="
reset_case
make_cf child "$R:1.0@$DG"; make_yaml child linux/amd64
ok_parent "$R:1.0" "$R@$DG" linux/amd64 unknown/unknown
run_guard
expect "(f) amd64 + attestation index, want amd64: PASS, exit 0" 0 \
  "^PASS: images/child/Containerfile: $R@$DG resolves and covers linux/amd64$" \
  "^All 1 chained base\(s\) reachable and platform-covered \(0 skipped\)"
called "(f) tag probe uses repo:tag" "$R:1.0"
called "(f) digest probe uses repo@digest" "$R@$DG"
not_called "(f) never repo:tag@digest (crane rejects it)" "$R:1.0@$DG"
run_guard strict
expect "(f) under strict: PASS, exit 0, no warning" 0 "^PASS: "
refute "(f) under strict: no ::warning:: when something was verified" '^::warning::'

echo ""
echo "=== (g) required platform missing -> FAIL, exit 1 ==="
reset_case
make_cf child "$R:1.0@$DG"; make_yaml child linux/amd64 linux/arm64
ok_parent "$R:1.0" "$R@$DG" linux/amd64
run_guard
expect "(g) want amd64+arm64, index amd64: FAIL, exit 1" 1 "^FAIL: images/child/Containerfile: $R@$DG missing linux/arm64"
refute "(g) amd64 is not reported missing" 'missing linux/amd64'
refute "(g) no PASS line for the image" '^PASS: '

echo ""
echo "=== (h) pinned digest is not a non-empty image index -> FAIL, exit 1 ==="
reset_case
make_cf child "$R:1.0@$DG"; make_yaml child linux/amd64
stub "$R:1.0" 0 "{}"
stub "$R@$DG" 0 '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{},"layers":[]}'
run_guard
expect "(h1) single-platform manifest: FAIL, exit 1" 1 "^FAIL: images/child/Containerfile: $R@$DG is not a non-empty image index"
stub "$R@$DG" 0 '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]}'
run_guard
expect "(h2) empty index: FAIL, exit 1" 1 "^FAIL: images/child/Containerfile: $R@$DG is not a non-empty image index"
stub "$R@$DG" 0 'not json'
run_guard
expect "(h3) non-JSON output: FAIL, exit 1" 1 "^FAIL: images/child/Containerfile: $R@$DG is not a non-empty image index"

echo ""
echo "=== (i) stderr noise on a successful digest probe stays out of the JSON -> PASS ==="
reset_case
make_cf child "$R:1.0@$DG"; make_yaml child linux/amd64
stub "$R:1.0" 0 "$(index_json linux/amd64)" "$NOCRED"
stub "$R@$DG" 0 "$(index_json linux/amd64 unknown/unknown)" "$NOCRED"
run_guard
expect "(i) crane warning on stderr: PASS, exit 0" 0 "^PASS: images/child/Containerfile: $R@$DG resolves and covers linux/amd64"

echo ""
echo "=== (j) multi-platform image covered -> PASS ==="
reset_case
make_cf child "$R:1.0@$DG"; make_yaml child linux/amd64 linux/arm64
ok_parent "$R:1.0" "$R@$DG" linux/amd64 linux/arm64 unknown/unknown unknown/unknown
run_guard
expect "(j) want amd64+arm64, index has both: PASS, exit 0" 0 "^PASS: .*resolves and covers linux/amd64 linux/arm64$"

echo ""
echo "=== (k) crane / jq absent -> SKIP (exit 0); under CHAINED_BASES_STRICT -> ERROR (exit 1) ==="
reset_case
make_cf child "$R:1.0@$DG"; make_yaml child linux/amd64
ok_parent "$R:1.0" "$R@$DG" linux/amd64
RUN_PATH="$JQBIN:$TOOLBIN" run_guard
expect "(k1) crane absent: SKIP, exit 0" 0 "^SKIP: 'crane' not on PATH"
RUN_PATH="$STUBBIN:$TOOLBIN" run_guard
expect "(k2) jq absent: SKIP, exit 0" 0 "^SKIP: 'jq' not on PATH"
no_calls "(k2) jq absent: crane never called"
RUN_PATH="$JQBIN:$TOOLBIN" run_guard strict
expect "(k3) crane absent, strict: ERROR, exit 1" 1 "^ERROR: 'crane' not on PATH and CHAINED_BASES_STRICT is set"
RUN_PATH="$STUBBIN:$TOOLBIN" run_guard strict
expect "(k4) jq absent, strict: ERROR, exit 1" 1 "^ERROR: 'jq' not on PATH and CHAINED_BASES_STRICT is set"
no_calls "(k4) jq absent, strict: crane never called"

echo ""
echo "=== (l) image.yaml: missing, flow-sequence platforms, default linux/amd64 ==="
reset_case
make_cf child "$R:1.0@$DG"
ok_parent "$R:1.0" "$R@$DG" linux/amd64
run_guard
expect "(l1) missing image.yaml: FAIL, exit 1" 1 "^FAIL: images/child/Containerfile: missing sibling image.yaml"
no_calls "(l1) missing image.yaml: no registry call"
printf 'name: test\nplatforms: [linux/amd64]\n' > "$REPO/images/child/image.yaml"
run_guard
expect "(l2) flow-sequence platforms: FAIL, exit 1" 1 "^FAIL: images/child/Containerfile: .*has a 'platforms:' key but none parsed"
no_calls "(l2) flow-sequence platforms: no registry call"
make_yaml child
run_guard
expect "(l3) no platforms: key, index amd64: PASS (default linux/amd64)" 0 "^PASS: .*resolves and covers linux/amd64$"
ok_parent "$R:1.0" "$R@$DG" linux/arm64
run_guard
expect "(l4) no platforms: key, index arm64 only: FAIL (default is checked)" 1 "^FAIL: .*missing linux/amd64"

echo ""
echo "=== (m) ARG BASE_CONTAINER parsing ==="
reset_case
make_cf child "$R:1.0"; make_yaml child linux/amd64
run_guard
expect "(m1) tag-only pin: FAIL, exit 1" 1 "^FAIL: images/child/Containerfile: BASE_CONTAINER='$R:1.0' is not digest-pinned"
no_calls "(m1) tag-only pin: no registry call"
make_cf child "$R:1.0@$DG" "   # repinned by scripts/repin-chained-base.sh"
ok_parent "$R:1.0" "$R@$DG" linux/amd64
run_guard
expect "(m2) trailing '# comment' after the value: PASS" 0 "^PASS: images/child/Containerfile: $R@$DG resolves"
{
  printf 'ARG BASE_CONTAINER=%s\n' "$R:0.9"
  printf 'ARG BASE_CONTAINER=%s\n' "$R:1.0@$DG"
  # shellcheck disable=SC2016  # literal ${BASE_CONTAINER} is intentional: Containerfile syntax
  printf 'FROM ${BASE_CONTAINER}\n'
} > "$REPO/images/child/Containerfile"
run_guard
expect "(m3) two ARG lines: the last one counts" 0 "^PASS: images/child/Containerfile: $R@$DG resolves"

echo ""
echo "=== (n) mixed results: summary line and exit code ==="
reset_case
make_cf a-pass "$R:1.0@$DG"; make_yaml a-pass linux/amd64
ok_parent "$R:1.0" "$R@$DG" linux/amd64
make_cf b-skip "$R2:2.0@$PH"; make_yaml b-skip linux/amd64
stub "$R2:2.0" 1 "" "Error: fetching manifest $R2:2.0: GET https://ghcr.io/v2/nq-rdl/other-ubi9/manifests/2.0: MANIFEST_UNKNOWN: manifest unknown"
run_guard strict
expect "(n1) one PASS + one SKIP: exit 0" 0 "^PASS: images/a-pass/" "^SKIP: images/b-skip/" \
  "^All 1 chained base\(s\) reachable and platform-covered \(1 skipped\)"
refute "(n1) one PASS + one SKIP under strict: no ::warning::" '^::warning::'
make_cf b-fail "$R3:3.0@$DG2"; make_yaml b-fail linux/amd64
stub "$R3:3.0" 0 "$(index_json linux/amd64)"
stub "$R3@$DG2" 1 "" "Error: fetching manifest $R3@$DG2: MANIFEST_UNKNOWN: manifest unknown"
run_guard
expect "(n2) one PASS + one SKIP + one FAIL: exit 1" 1 "^PASS: images/a-pass/" "^FAIL: images/b-fail/" \
  "^1 chained base\(s\) FAILED reachability/platform check \(1 passed, 1 skipped\)"
contains "(n2) b-fail fails on its unreachable digest" \
  "FAIL: images/b-fail/Containerfile: pinned digest $DG2 unreachable in $R3 (placeholder/stale): Error: fetching manifest $R3@$DG2: MANIFEST_UNKNOWN: manifest unknown"

echo ""
echo "=== (o) no chained images -> exit 0, nothing asserted, no registry call ==="
reset_case
mkdir -p "$REPO/images/plain"
printf 'FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@%s\n' "$DG" > "$REPO/images/plain/Containerfile"
make_yaml plain linux/amd64
run_guard strict
expect "(o) FROM-only Containerfile: exit 0" 0 "^No chained bases verified \(0 skipped"
refute "(o) no ::warning:: when nothing was skipped" '^::warning::'
no_calls "(o) no registry call"

echo ""
echo "=== (p) run outside the repo root -> exit 1 (no silent pass) ==="
reset_case
make_cf child "$R:1.0@$DG"; make_yaml child linux/amd64
RUN_DIR="$SANDBOX/not-a-repo" run_guard
expect "(p) cwd without images/: exit 1" 1 "^ERROR: run from the repo root"

echo ""
echo "=== (q) harness self-check: a crane call with no fixture fails loudly and is recorded ==="
# The only case that expects a miss. Every other run_guard fails its case on one (see run_guard).
reset_case
make_cf child "$R:1.0@$DG"; make_yaml child linux/amd64
EXPECT_MISS=1 run_guard
expect "(q) unexpected crane call: FAIL, exit 1" 1 "^FAIL: .*stub crane: no fixture for $R:1.0"
if [ "$MISSES" = "no fixture for $R:1.0" ]; then
  pass_case "(q) the miss is recorded for run_guard to catch"
else
  fail_case "(q) the miss is recorded for run_guard to catch: misses.log is [$MISSES], want [no fixture for $R:1.0]"
fi

echo ""
echo "=== (r) platform variants and attestation entries (scripts/lib/platforms.sh) ==="
reset_case
make_cf child "$R:1.0@$DG"; make_yaml child linux/arm/v7
ok_parent "$R:1.0" "$R@$DG" linux/amd64 linux/arm/v7 unknown/unknown
run_guard
expect "(r1) want arm/v7, index arm/v7: PASS" 0 "^PASS: .*resolves and covers linux/arm/v7$"
make_yaml child linux/amd64 linux/arm64
ok_parent "$R:1.0" "$R@$DG" linux/amd64 linux/arm64/v8
run_guard
expect "(r2) want arm64, index arm64/v8: PASS" 0 "^PASS: .*resolves and covers linux/amd64 linux/arm64$"
ok_parent "$R:1.0" "$R@$DG" linux/amd64 unknown/unknown
run_guard
expect "(r3) want arm64, index amd64 + attestation: FAIL, has-list without unknown/unknown" 1 \
  "^FAIL: images/child/Containerfile: $R@$DG missing linux/arm64 \(has: linux/amd64\)$"
make_yaml child linux/amd64
ok_parent "$R:1.0" "$R@$DG" unknown/unknown unknown/unknown
run_guard
expect "(r4) attestation-only index: FAIL, no runnable platforms" 1 "^FAIL: images/child/Containerfile: $R@$DG lists no runnable platforms"
make_yaml child linux
ok_parent "$R:1.0" "$R@$DG" linux/amd64
run_guard
expect "(r5) image.yaml platform 'linux': FAIL, invalid wanted platform" 1 \
  "^FAIL: images/child/Containerfile: platforms in images/child/image.yaml: invalid wanted platform \"linux\""
refute "(r5) image.yaml platform 'linux': no PASS" '^PASS: '
no_calls "(r5) image.yaml platform 'linux': checked before any registry call"
make_yaml child linux/amd64
ok_parent "$R:1.0" "$R@$DG" linux/amd64 linux/arm/v7/x
run_guard
expect "(r8) index entry with a '/' in its variant: FAIL, blamed on the index" 1 \
  "^FAIL: images/child/Containerfile: $R@$DG has an invalid index platform at manifests\[1\]: variant \"v7/x\" contains \"/\""
refute "(r8) index entry with a '/' in its variant: image.yaml not blamed" 'invalid wanted platform'
make_yaml child linux/arm
ok_parent "$R:1.0" "$R@$DG" linux/amd64 linux/arm/v6
run_guard
expect "(r6) want arm (= arm/v7), index arm/v6: FAIL" 1 "^FAIL: .*missing linux/arm/v7 \(has: linux/amd64 linux/arm/v6\)$"
make_yaml child linux/arm/v6
ok_parent "$R:1.0" "$R@$DG" linux/amd64 linux/arm/v7
run_guard
expect "(r7) want arm/v6, index arm/v7: FAIL" 1 "^FAIL: .*missing linux/arm/v6 "
# one_entry_index <platform JSON>: an index with a single entry whose platform is given verbatim
# (index_json cannot write a malformed one).
one_entry_index() {
  printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[%s]}' \
    "{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"digest\":\"$DG2\",\"size\":1,\"platform\":$1}"
}
# One entry must not count as two platforms: architecture "amd64 linux/arm64" used to come out as
# "linux/amd64 linux/arm64", which covered both wanted platforms.
make_yaml child linux/amd64 linux/arm64
stub "$R:1.0" 0 "$(one_entry_index '{"os":"linux","architecture":"amd64 linux/arm64"}')"
stub "$R@$DG" 0 "$(one_entry_index '{"os":"linux","architecture":"amd64 linux/arm64"}')"
run_guard strict
expect "(r9) index architecture 'amd64 linux/arm64': FAIL, blamed on the index" 1 \
  "^FAIL: images/child/Containerfile: $R@$DG has an invalid index platform at manifests\[0\]: architecture \"amd64 linux/arm64\" contains whitespace"
refute "(r9) index architecture 'amd64 linux/arm64': no PASS" '^PASS: '
# A non-string variant must not vanish: arm with variant 6 (a number) used to read as arm = arm/v7.
make_yaml child linux/arm/v7
stub "$R:1.0" 0 "$(one_entry_index '{"os":"linux","architecture":"arm","variant":6}')"
stub "$R@$DG" 0 "$(one_entry_index '{"os":"linux","architecture":"arm","variant":6}')"
run_guard strict
expect "(r10) index arm with variant 6 (a number), want arm/v7: FAIL, blamed on the index" 1 \
  "^FAIL: images/child/Containerfile: $R@$DG has an invalid index platform at manifests\[0\]: variant 6 is not a string"
refute "(r10) index arm with variant 6 (a number): no PASS" '^PASS: '

# containerd's specifier alphabet on the index side too: an entry whose os has a U+00A0 used to
# be a valid (if unwanted) platform, so the index below covered linux/amd64 and passed.
make_yaml child linux/amd64
nbsp_index='{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":['
nbsp_index+="{\"digest\":\"$DG2\",\"size\":1,\"platform\":{\"os\":\"linux\",\"architecture\":\"amd64\"}},"
nbsp_index+="{\"digest\":\"$DG2\",\"size\":1,\"platform\":{\"os\":\"linux\\u00a0\",\"architecture\":\"arm64\"}}]}"
stub "$R:1.0" 0 "$nbsp_index"
stub "$R@$DG" 0 "$nbsp_index"
run_guard strict
expect "(r11) index entry with os 'linux<U+00A0>': FAIL, exit 1" 1 "^1 chained base\(s\) FAILED "
contains "(r11) index entry with os 'linux<U+00A0>': blamed on the index, shown escaped" \
  "FAIL: images/child/Containerfile: $R@$DG has an invalid index platform at manifests[1]: os \"linux\\u00a0\" contains a character outside [A-Za-z0-9_-]"
refute "(r11) index entry with os 'linux<U+00A0>': no PASS" '^PASS: '

echo ""
echo "=== (s) jq on PATH but failing at run time -> FAIL with jq's error, not a data verdict ==="
reset_case
make_cf child "$R:1.0@$DG"; make_yaml child linux/amd64
ok_parent "$R:1.0" "$R@$DG" linux/amd64
mkdir -p "$SANDBOX/badjqbin" "$SANDBOX/badrawjqbin"
printf '#!/bin/sh\necho "jq: error: simulated failure" >&2\nexit 5\n' > "$SANDBOX/badjqbin/jq"
# Fails only for index_platforms (the one jq call with --raw-input); any other call runs real jq.
printf '#!/bin/sh\ncase " $* " in *" --raw-input "*) echo "jq: error: simulated failure" >&2; exit 5 ;; esac\nexec "%s" "$@"\n' \
  "$JQ" > "$SANDBOX/badrawjqbin/jq"
chmod +x "$SANDBOX/badjqbin/jq" "$SANDBOX/badrawjqbin/jq"
RUN_PATH="$STUBBIN:$SANDBOX/badjqbin:$TOOLBIN" run_guard strict
expect "(s1) failing jq: FAIL at the image.yaml platform check, exit 1, jq's error reported" 1 \
  "^FAIL: images/child/Containerfile: platforms in images/child/image.yaml: cannot be checked: jq failed: jq: error: simulated failure"
refute "(s1) failing jq: not blamed on image.yaml's data" 'invalid wanted platform'
no_calls "(s1) failing jq: no registry call"
RUN_PATH="$STUBBIN:$SANDBOX/badrawjqbin:$TOOLBIN" run_guard strict
expect "(s2) jq failing in index_platforms: FAIL, exit 1, jq's error reported" 1 \
  "^FAIL: images/child/Containerfile: $R@$DG cannot be checked: jq failed: jq: error: simulated failure"
refute "(s2) jq failing in index_platforms: not blamed on the index" 'is not a non-empty image index'

echo ""
echo "=== (t) malformed image.yaml platform, parent tag unpublished -> FAIL, not a bootstrap SKIP ==="
# A malformed declaration is a repo error, not a bootstrap condition: it fails with or without
# CHAINED_BASES_STRICT, before the tag probe whose bootstrap SKIP used to hide it.
while IFS='|' read -r label bad; do
  reset_case
  make_cf child "$R:1.0@$PH"; make_yaml child linux/amd64 "$bad"
  stub "$R:1.0" 1 "" "$ABSENT_TAG"
  for strict in "" strict; do
    run_guard "$strict"
    expect "$label${strict:+, strict}: FAIL, exit 1" 1 \
      "^FAIL: images/child/Containerfile: platforms in images/child/image.yaml: invalid wanted platform \"$bad\"" \
      "^1 chained base\(s\) FAILED .*\(0 passed, 0 skipped\)"
    refute "$label${strict:+, strict}: no bootstrap SKIP" '^SKIP: '
    no_calls "$label${strict:+, strict}: no registry call"
  done
done <<'TABLE'
(t1) platform 'linux'|linux
(t2) platform 'linux//v7'|linux//v7
(t3) platform 'linux/arm/v7/x'|linux/arm/v7/x
TABLE

echo ""
echo "=== (u) image.yaml platform values are data, checked as written; parent tag unpublished ==="
# Each value must FAIL, strict or not, naming it, before the tag probe whose bootstrap SKIP would
# otherwise hide it. declared_platforms hands canonical_platforms only an item it reads exactly
# (value): that one reaches canonical_platforms as written and fails there. Any other item it
# refuses itself, before canonical_platforms, showing the line: as an item it cannot parse (item)
# or, for a NEL inside the line, as a line break YAML sees and awk does not (break).
# <label>|<item line in image.yaml, after a valid '  - linux/amd64'; printf %b, so \0302\0240 is
# U+00A0 in UTF-8>|<item, break, or the value as canonical_platforms shows it: JSON, non-ASCII as
# \u escapes>
while IFS='|' read -r label item want; do
  reset_case
  make_cf child "$R:1.0@$PH"
  printf 'name: test\nplatforms:\n  - linux/amd64\n%b\n' "$item" > "$REPO/images/child/image.yaml"
  stub "$R:1.0" 1 "" "$ABSENT_TAG"
  line=$(printf '%b' "$item")
  case "$want" in
    item) why="images/child/image.yaml has a 'platforms:' item this reader cannot parse (line 4: $line)" ;;
    break) why="images/child/image.yaml uses an unsupported image.yaml layout (line 4: $line): YAML reads its CR, NEL, LS or PS character as a line break" ;;
    *) why="platforms in images/child/image.yaml: invalid wanted platform $want" ;;
  esac
  for strict in "" strict; do
    run_guard "$strict"
    expect "$label${strict:+, strict}: FAIL, exit 1" 1 "^1 chained base\(s\) FAILED .*\(0 passed, 0 skipped\)"
    contains "$label${strict:+, strict}: blamed on image.yaml, naming the value" \
      "FAIL: images/child/Containerfile: $why"
    refute "$label${strict:+, strict}: no bootstrap SKIP" '^SKIP: '
    no_calls "$label${strict:+, strict}: no registry call"
  done
done <<'TABLE'
(u1) value '-r' (jq took it as an option)|  - -r|item
(u2) value '--arg' (jq took it as an option)|  - --arg|item
(u3) value '--'|  - --|item
(u4) value 'linux/amd64$' (outside containerd's specifier alphabet)|  - linux/amd64$|item
(u5) value with U+00A0 (no-break space) inside|  - linux/amd\0302\024064|item
(u6) value with U+0085 (NEL) inside|  - linux/arm\0302\020564|break
(u7) os 'lin.ux' (containerd's os part has no '.')|  - lin.ux/amd64|"lin.ux/amd64"
(u8) quoted value with a space inside (read as linux/amd64)|  - "linux/amd 64"|item
(u9) unquoted value with a space inside (read as linux/amd64)|  - linux/amd 64   # comment|item
(u10) value with a tab inside (read as linux/amd64)|  - linux/amd\t64|item
(u11) empty quoted value (dropped)|  - ""|item
(u12) empty single-quoted value (dropped)|  - ''|item
(u13) empty item (dropped)|  -|item
(u14) comment-only item (dropped)|  - # TODO|item
(u15) '#' without a space before it is part of the value (cut off)|  - linux/amd64#x|item
(u16) unmatched quote (dropped)|  - "linux/amd64|item
TABLE

echo ""
echo "=== (v) image.yaml syntax around a value: quotes, comments, padding, CRLF -> PASS ==="
# Only YAML syntax is dropped (the '-', padding, a ' #' comment, one pair of matching quotes, a
# CR before the newline); the PASS line lists the values as the guard read them.
reset_case
make_cf child "$R:1.0@$DG"
ok_parent "$R:1.0" "$R@$DG" linux/amd64 linux/arm64 linux/arm/v7 unknown/unknown
printf 'name: test\nplatforms:   # where it runs\n  # amd64 first\n  - "linux/amd64"   # quoted\n  -   '"'"'linux/arm64'"'"'\n  - linux/arm/v7 # unquoted\n\nother: x\n' \
  > "$REPO/images/child/image.yaml"
run_guard strict
expect "(v1) double- and single-quoted, commented, padded values: PASS" 0 \
  "^PASS: images/child/Containerfile: $R@$DG resolves and covers linux/amd64 linux/arm64 linux/arm/v7$"
printf 'name: test\r\nplatforms:\r\n  - linux/amd64\r\n  - "linux/arm64"\r\n' > "$REPO/images/child/image.yaml"
run_guard strict
expect "(v2) CRLF line endings: PASS" 0 \
  "^PASS: images/child/Containerfile: $R@$DG resolves and covers linux/amd64 linux/arm64$"

echo ""
echo "=== (w) image.yaml: quoted or spaced platforms keys are read; unparseable ones FAIL ==="
# Each spelling is the top-level platforms key to YAML (and to yq in build.yml). Read as "no key",
# the declared linux/arm64 would become the linux/amd64 default, which an amd64-only index passes.
while IFS='|' read -r label key; do
  reset_case
  make_cf child "$R:1.0@$DG"
  printf 'name: test\n%s\n  - linux/amd64\n  - linux/arm64\n' "$key" > "$REPO/images/child/image.yaml"
  ok_parent "$R:1.0" "$R@$DG" linux/amd64 unknown/unknown
  run_guard
  expect "$label, index amd64 only: FAIL, arm64 missing" 1 \
    "^FAIL: images/child/Containerfile: $R@$DG missing linux/arm64 \(has: linux/amd64\)$"
  refute "$label: no PASS" '^PASS: '
done <<'TABLE'
(w1) "platforms": (double-quoted key)|"platforms":
(w2) 'platforms': (single-quoted key)|'platforms':
(w3) platforms : (space before the colon)|platforms :
TABLE
reset_case
make_cf child "$R:1.0@$DG"
printf 'name: test\nplatforms: &p\n  - linux/amd64\n  - linux/arm64\n' > "$REPO/images/child/image.yaml"
ok_parent "$R:1.0" "$R@$DG" linux/amd64
run_guard
expect "(w4) anchored platforms list: FAIL, exit 1" 1 \
  "^FAIL: images/child/Containerfile: images/child/image.yaml has a 'platforms:' key but none parsed .*: line 2: platforms: &p$"
no_calls "(w4) anchored platforms list: no registry call"

echo ""
echo "=== (w5) an image.yaml layout the reader does not follow: FAIL before any registry call ==="
# YAML (and yq in build.yml) reads linux/amd64 + linux/arm64 from the first six files, and the
# linux/amd64 default from the rest (the platforms: line is inside a multi-line quoted value or
# [ ] list; the last four rows came with the fourth review). The index covers only what a reader
# skipping the line would take, so reading it that way PASSES.
# label | parent index platforms | image.yaml (printf %b) | ERE the output must match after it
while IFS='|' read -r label index body re; do
  reset_case
  make_cf child "$R:1.0@$DG"
  printf '%b' "$body" > "$REPO/images/child/image.yaml"
  # shellcheck disable=SC2086  # $index is a space-separated platform list, split on purpose
  ok_parent "$R:1.0" "$R@$DG" $index
  run_guard
  expect "(w5) $label: FAIL, exit 1" 1 \
    "^FAIL: images/child/Containerfile: images/child/image\.yaml uses an unsupported image\.yaml layout \($re"
  refute "(w5) $label: no PASS" '^PASS: '
  no_calls "(w5) $label: no registry call"
done <<'TABLE'
anchor on the key|linux/amd64 unknown/unknown|name: test\n&k platforms:\n  - linux/amd64\n  - linux/arm64\n|line 2: &k platforms:\)
tag on the key|linux/amd64 unknown/unknown|name: test\n!!str platforms:\n  - linux/amd64\n  - linux/arm64\n|line 2: !!str platforms:\)
flow mapping on the --- line|linux/amd64 unknown/unknown|--- {name: test, platforms: [linux/amd64, linux/arm64]}\n|line 1: --- \{name: test, platforms: \[linux/amd64, linux/arm64\]\}\)
indented root mapping|linux/amd64 unknown/unknown|  name: test\n  platforms:\n    - linux/amd64\n    - linux/arm64\n|line 1:   name: test\)
escaped double-quoted key|linux/amd64 unknown/unknown|name: test\n"platform\\x73":\n  - linux/amd64\n  - linux/arm64\n|line 2: "platform\\x73":\)
LS (U+2028) line break inside a line|linux/amd64 unknown/unknown|name: test\0342\0200\0250platforms: [linux/amd64, linux/arm64]\n|line 1: name: test
multi-line quoted value over a platforms: line|linux/arm64 unknown/unknown|name: test\ndescription: "a\nplatforms:\n  - linux/arm64\nz: q"\n|line 2: description: "a\)
'#' after a non-space in a nested key|linux/arm64 unknown/unknown|build:\n  a#b: "x\nplatforms:\n  - linux/arm64\nz: q"\n|line 2:   a#b: "x\)
escaped quote in a [ ] list item|linux/arm64 unknown/unknown|build:\n  k: ["a\\"]\nplatforms:\n  - linux/arm64\nz: q"]\n|line 2:   k: \["a\\"\]\)
unclosed single-quoted [ ] list item|linux/arm64 unknown/unknown|build:\n  k: ['b', ']\nplatforms:\n  - linux/arm64\nz: q']\n|line 2:   k: \['b', '\]\)
[ ] list as a nested key|linux/arm64 unknown/unknown|build:\n  [a]: "x\nplatforms:\n  - linux/arm64\nz: q"\n|line 2:   \[a\]: "x\)
TABLE

echo ""
echo "=== (y) a platforms line the reader cannot take whole -> FAIL naming the line, no registry call ==="
# YAML folds a more-indented line into the item above ('- linux/amd64' then '    linux/arm64' is
# the one value "linux/amd64 linux/arm64"), and a block scalar, a multi-line quoted value or a
# flow collection is not a one-line platform either. #122's read_platforms used to validate what
# it saw on the item's own line and skip the rest. The parent is published and its index has every
# platform named, so a reader that drops or splits a line PASSes; a reader that takes it whole must
# FAIL before any registry call, naming the line. declared_platforms refuses the item at the first
# line it cannot read as a whole one-line item (for a multi-line quoted or mapping item, the line
# that opens it).
# <label>~<platforms block, after 'name: test\nplatforms:\n'; printf %b>~<the line, as the reason
# "images/child/image.yaml has a 'platforms:' item this reader cannot parse (...)" shows it>
# ('~': the YAML has '|')
while IFS='~' read -r label body want; do
  reset_case
  make_cf child "$R:1.0@$DG"
  printf 'name: test\nplatforms:\n%b' "$body" > "$REPO/images/child/image.yaml"
  ok_parent "$R:1.0" "$R@$DG" linux/amd64 linux/arm64 linux/s390x unknown/unknown
  for strict in "" strict; do
    run_guard "$strict"
    expect "$label${strict:+, strict}: FAIL, exit 1" 1 "^1 chained base\(s\) FAILED .*\(0 passed, 0 skipped\)"
    contains "$label${strict:+, strict}: the line is named" \
      "FAIL: images/child/Containerfile: images/child/image.yaml has a 'platforms:' item this reader cannot parse ($want)"
    refute "$label${strict:+, strict}: no PASS" '^PASS: '
    no_calls "$label${strict:+, strict}: no registry call"
  done
done <<'TABLE'
(y1) folded continuation of a plain value (YAML: "linux/amd64 linux/arm64")~  - linux/amd64\n    linux/arm64\n~line 4:     linux/arm64
(y2) continuation after a blank line (YAML: one value over two lines)~  - linux/amd64\n\n    linux/arm64\n~line 5:     linux/arm64
(y3) literal block scalar item over two lines~  - |-\n    linux/amd64\n    linux/arm64\n~line 3:   - |-
(y4) folded block scalar item with indicators and a comment~  - >2- # one line\n    linux/amd64\n~line 3:   - >2- # one line
(y5) block scalar item after a valid one~  - linux/amd64\n  - |\n    linux/arm64\n~line 4:   - |
(y6) multi-line double-quoted item (YAML: "linux/arm64 linux/s390x")~  - linux/amd64\n  - "linux/arm64\n    linux/s390x"\n~line 4:   - "linux/arm64
(y7) multi-line single-quoted item (YAML: "linux/amd64 linux/arm64")~  - 'linux/amd64\n    linux/arm64'\n~line 3:   - 'linux/amd64
(y8) flow sequence item~  - [linux/amd64, linux/arm64]\n~line 3:   - [linux/amd64, linux/arm64]
(y9) flow mapping item~  - {os: linux, architecture: amd64}\n~line 3:   - {os: linux, architecture: amd64}
(y10) more-indented '- ' line (YAML: "linux/amd64 - linux/arm64")~  - linux/amd64\n    - linux/arm64\n~line 4:     - linux/arm64
(y11) nested mapping instead of items~  linux: amd64\n~line 3:   linux: amd64
(y12) '-linux/amd64' without a space (YAML: the string "-linux/amd64")~  -linux/amd64\n~line 3:   -linux/amd64
(y13) block mapping item over two lines~  - os: linux\n    architecture: amd64\n~line 3:   - os: linux
TABLE

echo ""
echo "=== (z) comment and blank lines inside the platforms block are not items -> PASS ==="
reset_case
make_cf child "$R:1.0@$DG"
ok_parent "$R:1.0" "$R@$DG" linux/amd64 linux/arm64 unknown/unknown
printf 'name: test\nplatforms:\n  # amd64 first\n\n  - linux/amd64   # x86\n    \n# a column-0 comment\n  - linux/arm64\n      # a deeper comment\nother: x\n' \
  > "$REPO/images/child/image.yaml"
run_guard strict
expect "(z1) comment lines (any indentation) and blank lines between items: PASS" 0 \
  "^PASS: images/child/Containerfile: $R@$DG resolves and covers linux/amd64 linux/arm64$"

echo ""
echo "=== (z) a second platforms key or document, or a top-level line that is not a key -> FAIL naming the line, no registry call ==="
# yq (and so build.yml) reads the last of two platforms keys, and reads an anchored, tagged,
# explicit, escaped or merged platforms key, or an indented or flow top-level mapping, like a plain
# one. #122's read_platforms saw only the first plain `platforms:` line, so the guard checked
# linux/amd64 (the first list, or the default) while the build built linux/arm64. The parent's
# index has every platform named, so a reader that takes the first key or defaults PASSes; it must
# FAIL instead. (z5)-(z7) and (z16), a quoted key, a space before the colon and a BOM, are not
# here: declared_platforms reads them as yq does (the read-as-yq table below).
# <label>~<image.yaml; printf %b>~<the reason after "images/child/image.yaml ">
while IFS='~' read -r label body want; do
  reset_case
  make_cf child "$R:1.0@$DG"
  printf '%b' "$body" > "$REPO/images/child/image.yaml"
  ok_parent "$R:1.0" "$R@$DG" linux/amd64 linux/arm64 unknown/unknown
  for strict in "" strict; do
    run_guard "$strict"
    expect "$label${strict:+, strict}: FAIL, exit 1" 1 "^1 chained base\(s\) FAILED .*\(0 passed, 0 skipped\)"
    contains "$label${strict:+, strict}: the line is named" \
      "FAIL: images/child/Containerfile: images/child/image.yaml $want"
    refute "$label${strict:+, strict}: no PASS" '^PASS: '
    no_calls "$label${strict:+, strict}: no registry call"
  done
done <<'TABLE'
(z2) a second key with a flow list (yq: the last, linux/arm64)~name: test\nplatforms:\n  - linux/amd64\nplatforms: [linux/arm64]\n~has more than one top-level 'platforms:' key (lines 2 and 4)
(z3) a second key with a block list (yq: the last, linux/arm64)~name: test\nplatforms:\n  - linux/amd64\nplatforms:\n  - linux/arm64\n~has more than one top-level 'platforms:' key (lines 2 and 4)
(z4) a second YAML document with its own platforms key~name: test\nplatforms:\n  - linux/amd64\n---\nplatforms:\n  - linux/arm64\n~uses an unsupported image.yaml layout (line 4: ---): --- may only start the file (one YAML document)
(z8) an anchor before the key~name: test\n&a platforms:\n  - linux/arm64\n~uses an unsupported image.yaml layout (line 2: &a platforms:): a top-level line must be a plain or simply quoted key and a colon
(z9) a tag before the key~name: test\n!!str platforms:\n  - linux/arm64\n~uses an unsupported image.yaml layout (line 2: !!str platforms:): a top-level line must be a plain or simply quoted key and a colon
(z10) an explicit '? ' key~name: test\n? platforms\n: [linux/arm64]\n~uses an unsupported image.yaml layout (line 2: ? platforms): a top-level line must be a plain or simply quoted key and a colon
(z11) an escape in a double-quoted key (YAML: "platforms")~name: test\n"pl\\x61tforms": [linux/arm64]\n~uses an unsupported image.yaml layout (line 2: "pl\x61tforms": [linux/arm64]): a top-level line must be a plain or simply quoted key and a colon
(z12) a merge key that brings in a platforms key~name: test\nd: &d\n  platforms: [linux/arm64]\n<<: *d\n~uses an unsupported image.yaml layout (line 4: <<: *d): a top-level line must be a plain or simply quoted key and a colon
(z13) the whole top-level mapping indented~  name: test\n  platforms:\n    - linux/arm64\n~uses an unsupported image.yaml layout (line 1:   name: test): the top-level mapping must start at column 0
(z14) a top-level flow mapping~{name: test, platforms: [linux/arm64]}\n~uses an unsupported image.yaml layout (line 1: {name: test, platforms: [linux/arm64]}): a top-level line must be a plain or simply quoted key and a colon
(z15) '#' straight after the colon (YAML: no key; yq cannot read the file)~name: test\nplatforms:#c\n  - linux/arm64\n~uses an unsupported image.yaml layout (line 2: platforms:#c): a top-level line must be a plain or simply quoted key and a colon
TABLE

echo ""
echo "=== (z) a value on the platforms: line -> FAIL as none parsed, no registry call ==="
# The reader takes items only from a block under a bare `platforms:`; with anything but a comment
# after the colon it parses none, and the guard already failed the image on that.
while IFS='~' read -r label body; do
  reset_case
  make_cf child "$R:1.0@$DG"
  printf '%b' "$body" > "$REPO/images/child/image.yaml"
  ok_parent "$R:1.0" "$R@$DG" linux/amd64 linux/arm64 unknown/unknown
  run_guard strict
  expect "$label: FAIL, exit 1" 1 \
    "^FAIL: images/child/Containerfile: images/child/image.yaml has a 'platforms:' key but none parsed"
  no_calls "$label: no registry call"
done <<'TABLE'
(z17) a flow list on the key line~name: test\nplatforms: [linux/arm64]\n
(z18) a tag after the key~name: test\nplatforms: !!seq\n  - linux/arm64\n
(z19) an anchor after the key~name: test\nplatforms: &p\n  - linux/arm64\n
TABLE

echo ""
echo "=== (z) what is not a second or non-plain top-level platforms key -> read as yq reads it ==="
# yq 4.44.6 and PyYAML agree on each: no top-level platforms key in (z20) and (z22), so the default
# linux/amd64; the one key's linux/arm64 in the others. #122's read_platforms refused (z5)-(z7) and
# (z16), a quoted key, a space before the colon and a BOM before the key, as keys it could not read;
# declared_platforms reads them as yq does (tests/test-platforms-lib.sh pins each, and (w1)-(w3)
# check them against an index that lacks the declared linux/arm64). The index has only what yq
# reads, so a reader that takes a decoy's platform, the default where there is a key, or refuses
# the file, FAILs.
# <label>~<image.yaml; printf %b>~<the one platform yq reads, and the index has>
while IFS='~' read -r label body plat; do
  reset_case
  make_cf child "$R:1.0@$DG"
  printf '%b' "$body" > "$REPO/images/child/image.yaml"
  ok_parent "$R:1.0" "$R@$DG" "$plat" unknown/unknown
  run_guard strict
  expect "$label: PASS" 0 "^PASS: images/child/Containerfile: $R@$DG resolves and covers $plat$"
done <<'TABLE'
(z5) a double-quoted key~name: test\n"platforms":\n  - linux/arm64\n~linux/arm64
(z6) a single-quoted key~name: test\n'platforms':\n  - linux/arm64\n~linux/arm64
(z7) a space before the colon~name: test\nplatforms :\n  - linux/arm64\n~linux/arm64
(z16) a UTF-8 byte order mark before the key~\0357\0273\0277platforms:\n  - linux/arm64\n~linux/arm64
(z20) a commented-out key~name: test\n# platforms:\n#   - linux/arm64\n~linux/amd64
(z21) keys and a value that only contain the word, around the key~name: test\nplatforms_note: x\nplatforms:\n  - linux/arm64\nx_platforms: [linux/s390x]\ndescription: "platforms: [linux/s390x]"\n~linux/arm64
(z22) a platforms key nested under another key (YAML: base.platforms)~name: test\nbase:\n  platforms:\n    - linux/arm64\n~linux/amd64
(z23) a '---' document start before the mapping~---\nname: test\nplatforms:\n  - linux/arm64\n~linux/arm64
TABLE

echo ""
echo "=== (z) a line break YAML reads but awk does not split on -> FAIL naming the line, no registry call ==="
# yq's go-yaml and PyYAML also end a line at a lone CR, U+0085 (NEL), U+2028 (LS) and U+2029 (PS);
# awk and grep split only at LF. A platforms key after such a break shared an awk line with the
# key or comment before it, so the reader saw no platforms key (and checked the default
# linux/amd64) or only the first one, while yq reads linux/arm64. The parent's index has every
# platform named, so a reader that misses the key PASSes; it must FAIL instead, naming the line,
# with a CR shown as \r (declared_platforms shows U+0085, U+2028 and U+2029 as they are).
# <label>~<image.yaml; printf %b: \r is a CR, \0302\0205 U+0085, \0342\0200\0250 U+2028 and
# \0342\0200\0251 U+2029 in UTF-8>~<the line as the reason shows it; printf %b, so \\r is the
# two characters \r>
while IFS='~' read -r label body want; do
  reset_case
  make_cf child "$R:1.0@$DG"
  printf '%b' "$body" > "$REPO/images/child/image.yaml"
  ok_parent "$R:1.0" "$R@$DG" linux/amd64 linux/arm64 unknown/unknown
  for strict in "" strict; do
    run_guard "$strict"
    expect "$label${strict:+, strict}: FAIL, exit 1" 1 "^1 chained base\(s\) FAILED .*\(0 passed, 0 skipped\)"
    contains "$label${strict:+, strict}: the line is named" \
      "FAIL: images/child/Containerfile: images/child/image.yaml uses an unsupported image.yaml layout ($(printf '%b' "$want")): YAML reads its CR, NEL, LS or PS character as a line break"
    refute "$label${strict:+, strict}: no PASS" '^PASS: '
    no_calls "$label${strict:+, strict}: no registry call"
  done
done <<'TABLE'
(z24) a lone CR before a flow platforms key~name: test\rplatforms: [linux/arm64]\n~line 1: name: test\\rplatforms: [linux/arm64]
(z25) lone CRs before a block platforms key and its item~name: test\rplatforms:\r  - linux/arm64\n~line 1: name: test\\rplatforms:\\r  - linux/arm64
(z26) U+0085 (NEL) before the key~name: test\0302\0205platforms: [linux/arm64]\n~line 1: name: test\0302\0205platforms: [linux/arm64]
(z27) U+2028 (LS) before the key~name: test\0342\0200\0250platforms: [linux/arm64]\n~line 1: name: test\0342\0200\0250platforms: [linux/arm64]
(z28) U+2029 (PS) before the key~name: test\0342\0200\0251platforms: [linux/arm64]\n~line 1: name: test\0342\0200\0251platforms: [linux/arm64]
(z29) a lone CR after a comment on a key line~name: test # c\rplatforms: [linux/arm64]\n~line 1: name: test # c\\rplatforms: [linux/arm64]
(z30) U+0085 after a comment on a key line~name: test # c\0302\0205platforms: [linux/arm64]\n~line 1: name: test # c\0302\0205platforms: [linux/arm64]
(z31) a lone CR inside a comment-only line~name: test\n# c\rplatforms: [linux/arm64]\n~line 2: # c\\rplatforms: [linux/arm64]
(z32) U+2028 inside a comment line in the block~name: test\nplatforms:\n  - linux/amd64\n  # c\0342\0200\0250platforms: [linux/arm64]\n~line 4:   # c\0342\0200\0250platforms: [linux/arm64]
(z33) a second key behind a lone CR after the block (yq: the last, linux/arm64)~name: test\nplatforms:\n  - linux/amd64\nx: y\rplatforms: [linux/arm64]\n~line 4: x: y\\rplatforms: [linux/arm64]
(z34) a second key behind U+0085 in an item's comment~name: test\nplatforms:\n  - linux/amd64 #\0302\0205platforms: [linux/arm64]\n~line 3:   - linux/amd64 #\0302\0205platforms: [linux/arm64]
(z35) a second key behind a lone CR in an item's comment~name: test\nplatforms:\n  - linux/amd64 #\rplatforms: [linux/arm64]\n~line 3:   - linux/amd64 #\\rplatforms: [linux/arm64]
TABLE

# ---------------------------------------------------------------------------
echo ""
echo "=================================================================="
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
echo "=================================================================="
if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi
exit 0
