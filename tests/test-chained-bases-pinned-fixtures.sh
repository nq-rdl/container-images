#!/usr/bin/env bash
# Offline, hermetic test suite for tests/test-chained-bases-pinned.sh (the chained-base
# digest-pin + image.yaml metadata check).
#
# Design mirrors tests/test-repin-chained-base.sh: each case builds a small images/ tree in a
# temporary sandbox, runs the REAL check from inside it, and asserts the exit code plus a
# message substring. No network, no crane, no git: bash, grep, sed and awk only.
#
# TDD: these cases FAILED against the pre-#48 check (format regex only; it never opened
# image.yaml, so it exited 0 for every one of them) and pass after the fix:
#   (c) ARG repository != image.yaml base.repository   (wrong-but-reachable pin)
#   (d) ARG tag != image.yaml base.version             (typo'd tag)
#   (e) ARG registry != image.yaml base.registry
#   (f) chained Containerfile without a sibling image.yaml
#   (g) image.yaml base: as a flow mapping / no base: block / incomplete base: block (a
#       version: outside the block must not count)
#   (j2) two ARG BASE_CONTAINER lines, the LAST one mismatching image.yaml (only it counts)
#   (k) runtime.version / nested version decoys must not stand in for base.version, and a
#       base: mapping nested under another key must not stand in for the top-level base:
#   (l) one mismatching image among matching ones fails the run
#   (m) a base.* value that YAML reads as multi-line: a plain scalar continued on a more-indented
#       line ("version: 1.0" + "    unexpected" is "1.0 unexpected", not "1.0"), or a block
#       scalar (| or >). The awk reader returned the first line, so an ARG tag 1.0 passed.
#   (n) an `ARG BASE_CONTAINER=<default>` after the first FROM. It is stage-local: it cannot
#       change FROM ${BASE_CONTAINER}, which only sees global ARGs, yet the check compared the
#       LAST such line, so a stage-local copy of the right pin hid a wrong global one (n1), or
#       stood in for a missing global default (n4). A bare `ARG BASE_CONTAINER` in a stage
#       (re-importing the global) stays fine (n5). (n6) puts the stage-local default between
#       two FROMs, so it is "after the first FROM" but not after the last one.
#   (o) base: lines that YAML does not read as the `key: value` mapping the reader assumed. YAML
#       makes a ':' a mapping key only before a space or the end of the line, so
#       "registry:ghcr.io" is plain text, and three such lines under base: make base ONE string
#       (o1). Also a missing space on one key (o2) or after base: (o3); tabs, which PyYAML
#       rejects as indentation and separators (o4)-(o8); a repeated key (o9) or a second
#       top-level base: (o10), where YAML keeps the last; a line indented less than the first key
#       (o11) or that is no key at all (o12). The reader returned matching values for each,
#       though PyYAML 6 has no matching base.* strings in any of them.
#
# Mutation evidence (temp copy of the check, not committed): dropping the ^ anchor from the
# check's `base:` match makes (k3) fail. Dropping the continuation check fails (m1), (m2), (m5);
# letting a blank line end the value fails (m2); treating a comment line as a continuation
# fails (m6); dropping the block-scalar check fails (m3), (m4). Dropping the stage-local check
# fails (n1)-(n4), (n6); matching FROM case-sensitively fails (n3); also counting a bare in-stage
# `ARG BASE_CONTAINER` fails (n5); anchoring on the LAST FROM instead of the first fails (n6).
# Accepting a key with no space after its ':' fails (o1), (o2); matching base: with
# [[:space:]]* again fails (o3), (o8); dropping the tab check fails (o4)-(o7); dropping the
# repeated-key, second-base: or dedent check fails (o9), (o10), (o11); skipping lines that are
# not key lines fails (o1), (o2), (o12); dropping the bad base: line rule fails (o3), (o8).
# Treating a comment line as a continuation now also fails (a), (o13).
#
# Regression guards (already passed before the fix):
#   (a) well-formed pin + matching image.yaml (quoting/comment variants) -> exit 0
#   (b) ARG pin without @sha256:<64hex> / wrong registry                 -> exit 1
#   (h) non-chained Containerfile with a mismatching image.yaml          -> ignored, exit 0
#   (i) run from a directory without images/                            -> exit 1
#   (j1) a stale first ARG line, matching last line                      -> exit 0
#   (o13) several spaces after ':', a tab in a comment line, ':' in a nested value -> exit 0
#   (o14) a ':' inside a value is read whole ("ghcr.io:443"), quoted or plain -> mismatch, exit 1
#   (o15) `version:` with its value on the next line -> the multi-line rule, exit 1
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHECK="$REPO_ROOT/tests/test-chained-bases-pinned.sh"
[ -f "$CHECK" ] || { echo "ERROR: check not found: $CHECK"; exit 1; }

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

D1="sha256:1111111111111111111111111111111111111111111111111111111111111111"
D2="sha256:2222222222222222222222222222222222222222222222222222222222222222"

PASS_COUNT=0
FAIL_COUNT=0
pass_case() { echo "PASS: $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail_case() { echo "FAIL: $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }

reset_images() { rm -rf "$SANDBOX/images"; mkdir -p "$SANDBOX/images"; }

# make_chained <name> <ARG value> [<extra ARG value>...]: a chained Containerfile. With several
# values, one `ARG BASE_CONTAINER=` line is written per value, in order (the LAST one counts).
make_chained() {
  local name="$1"; shift
  local dir="$SANDBOX/images/$name" v
  mkdir -p "$dir"
  {
    printf '# syntax=docker/dockerfile:1.7\n'
    printf '# Test chained image %s.\n' "$name"
    for v in "$@"; do printf 'ARG BASE_CONTAINER=%s\n' "$v"; done
    printf '# hadolint ignore=DL3026\n'
    # shellcheck disable=SC2016  # literal ${BASE_CONTAINER} is intentional: Containerfile syntax
    printf 'FROM ${BASE_CONTAINER}\n'
  } > "$dir/Containerfile"
}

# make_cf <name>: a Containerfile from stdin (written verbatim).
make_cf() { mkdir -p "$SANDBOX/images/$1"; cat > "$SANDBOX/images/$1/Containerfile"; }

# make_yaml <name>: image.yaml from stdin (written verbatim).
make_yaml() { mkdir -p "$SANDBOX/images/$1"; cat > "$SANDBOX/images/$1/image.yaml"; }

# std_yaml <name> <registry> <repository> <version>: a typical image.yaml.
std_yaml() {
  make_yaml "$1" <<EOF
name: $1
platforms:
  - linux/amd64
base:
  registry: $2
  repository: $3
  version: "$4"
tags:
  - "$4"
EOF
}

# run_check [dir]: run the real check from <dir> (default: the sandbox root).
# Captures combined output in $OUTPUT and the exit code in $RC.
run_check() {
  local dir="${1:-$SANDBOX}" rc=0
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

# ---------------------------------------------------------------------------
echo "=== (a) well-formed pins + matching image.yaml (quoting/comment variants) -> exit 0 ==="
reset_images
make_chained a-dq "ghcr.io/nq-rdl/parent-a:1.0.0@${D1}"
std_yaml a-dq ghcr.io nq-rdl/parent-a 1.0.0
# Single-quoted values, a comment on the base: line, a blank line and a comment inside the block,
# and an unquoted version with a trailing comment.
make_chained a-sq "ghcr.io/nq-rdl/parent-b:2026.6.0@${D2}"
make_yaml a-sq <<'EOF'
name: a-sq
base:  # parent image in this repo
  registry: 'ghcr.io'

  # the chained parent
  repository: 'nq-rdl/parent-b'
  version: 2026.6.0  # keep in sync with the ARG tag
EOF
# A `runtime:` block with a different version, before and after `base:` (jamovi-ubi9 shape).
make_chained a-decoy "ghcr.io/nq-rdl/parent-c:2.7.30@${D1}"
make_yaml a-decoy <<'EOF'
name: a-decoy
runtime:
  name: thing
  version: "9.9.9"
base:
  registry: ghcr.io
  repository: nq-rdl/parent-c
  version: "2.7.30"
runtime_extra:
  version: "8.8.8"
EOF
# A trailing comment on the ARG line itself.
make_chained a-argcomment "ghcr.io/nq-rdl/parent-d:4.5.0@${D2}  # pinned by repin-chained-base.sh"
std_yaml a-argcomment ghcr.io nq-rdl/parent-d 4.5.0
run_check
expect "(a) all variants pass" 0 \
  "PASS: images/a-dq/Containerfile" "PASS: images/a-sq/Containerfile" \
  "PASS: images/a-decoy/Containerfile" "PASS: images/a-argcomment/Containerfile"

# ---------------------------------------------------------------------------
echo ""
echo "=== (b) pin without @sha256:<64hex> / non-ghcr.io/nq-rdl pin -> exit 1 ==="
reset_images
make_chained b-nodigest "ghcr.io/nq-rdl/p:1.0"
std_yaml b-nodigest ghcr.io nq-rdl/p 1.0
run_check
expect "(b1) missing digest" 1 "FAIL: images/b-nodigest/Containerfile" "is not ghcr.io/nq-rdl/<img>:<tag>@sha256:<digest>"
reset_images
make_chained b-short "ghcr.io/nq-rdl/p:1.0@sha256:abc"
std_yaml b-short ghcr.io nq-rdl/p 1.0
run_check
expect "(b2) truncated digest" 1 "FAIL: images/b-short/Containerfile"
reset_images
make_chained b-dockerhub "docker.io/nq-rdl/p:1.0@${D1}"
std_yaml b-dockerhub docker.io nq-rdl/p 1.0
run_check
expect "(b3) non-ghcr.io registry in the ARG" 1 "FAIL: images/b-dockerhub/Containerfile"

# ---------------------------------------------------------------------------
echo ""
echo "=== (c) ARG repository != image.yaml base.repository -> exit 1 ==="
reset_images
# The #48 hole: minimal-notebook pointing at scipy's (reachable) digest.
make_chained c-repo "ghcr.io/nq-rdl/scipy-notebook-ubi9:2026.6.0@${D1}"
std_yaml c-repo ghcr.io nq-rdl/base-notebook-ubi9 2026.6.0
run_check
expect "(c) repository mismatch" 1 "FAIL: images/c-repo/Containerfile" \
  "base.repository 'nq-rdl/base-notebook-ubi9'" "'nq-rdl/scipy-notebook-ubi9'"

# ---------------------------------------------------------------------------
echo ""
echo "=== (d) ARG tag != image.yaml base.version -> exit 1 ==="
reset_images
make_chained d-tag "ghcr.io/nq-rdl/r-base-ubi9:9.9.9@${D1}"
std_yaml d-tag ghcr.io nq-rdl/r-base-ubi9 4.5.0
run_check
expect "(d) tag mismatch" 1 "FAIL: images/d-tag/Containerfile" "base.version '4.5.0'" "'9.9.9'"

# ---------------------------------------------------------------------------
echo ""
echo "=== (e) ARG registry != image.yaml base.registry -> exit 1 ==="
reset_images
make_chained e-reg "ghcr.io/nq-rdl/p:1.0@${D1}"
std_yaml e-reg docker.io nq-rdl/p 1.0
run_check
expect "(e) registry mismatch" 1 "FAIL: images/e-reg/Containerfile" "base.registry 'docker.io'" "'ghcr.io'"

# ---------------------------------------------------------------------------
echo ""
echo "=== (f) chained Containerfile without image.yaml -> exit 1 ==="
reset_images
make_chained f-noyaml "ghcr.io/nq-rdl/p:1.0@${D1}"
run_check
expect "(f) missing image.yaml" 1 "FAIL: images/f-noyaml/Containerfile" "image.yaml"

# ---------------------------------------------------------------------------
echo ""
echo "=== (g) unparseable / absent / incomplete base: block -> exit 1 (fail loudly) ==="
reset_images
make_chained g-flow "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml g-flow <<'EOF'
name: g-flow
base: {registry: ghcr.io, repository: nq-rdl/p, version: "1.0"}
EOF
run_check
expect "(g1) flow-mapping base block" 1 "FAIL: images/g-flow/Containerfile" "block mapping"
reset_images
make_chained g-nobase "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml g-nobase <<'EOF'
name: g-nobase
platforms:
  - linux/amd64
EOF
run_check
expect "(g2) no base block" 1 "FAIL: images/g-nobase/Containerfile" "base.registry"
reset_images
make_chained g-partial "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml g-partial <<'EOF'
name: g-partial
base:
  registry: ghcr.io
  repository: nq-rdl/p
version: "1.0"
EOF
run_check
expect "(g3) base: block without version (top-level version: is not base.version)" 1 \
  "FAIL: images/g-partial/Containerfile" "base.version"
reset_images
make_chained g-later "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml g-later <<'EOF'
name: g-later
base:
  registry: ghcr.io
  repository: nq-rdl/p
runtime:
  version: "1.0"
EOF
run_check
expect "(g4) base: block without version (a later block's version: is not base.version)" 1 \
  "FAIL: images/g-later/Containerfile" "base.version"

# ---------------------------------------------------------------------------
echo ""
echo "=== (h) non-chained Containerfile with a mismatching image.yaml -> ignored, exit 0 ==="
reset_images
mkdir -p "$SANDBOX/images/h-plain"
printf 'FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@%s\n' "$D1" > "$SANDBOX/images/h-plain/Containerfile"
std_yaml h-plain registry.access.redhat.com ubi9/ubi-micro 9.4
run_check
expect "(h) non-chained image ignored" 0
if grep -q 'h-plain' <<<"$OUTPUT"; then
  fail_case "(h) non-chained image should not be mentioned in the output"
else
  pass_case "(h) non-chained image not reported"
fi

# ---------------------------------------------------------------------------
echo ""
echo "=== (i) run from a directory without images/ -> exit 1 ==="
mkdir -p "$SANDBOX/not-a-repo"
run_check "$SANDBOX/not-a-repo"
expect "(i) repo-root guard" 1 "run from the repo root"

# ---------------------------------------------------------------------------
echo ""
echo "=== (j) several ARG BASE_CONTAINER lines: the LAST one is checked ==="
reset_images
make_chained j-lastgood "ghcr.io/nq-rdl/old-parent:0.1@${D1}" "ghcr.io/nq-rdl/p:1.0@${D2}"
std_yaml j-lastgood ghcr.io nq-rdl/p 1.0
run_check
expect "(j1) stale first line, matching last line" 0 "PASS: images/j-lastgood/Containerfile"
reset_images
make_chained j-lastbad "ghcr.io/nq-rdl/p:1.0@${D1}" "ghcr.io/nq-rdl/other:1.0@${D2}"
std_yaml j-lastbad ghcr.io nq-rdl/p 1.0
run_check
expect "(j2) matching first line, mismatching last line" 1 "FAIL: images/j-lastbad/Containerfile" "base.repository"

# ---------------------------------------------------------------------------
echo ""
echo "=== (k) decoy version: keys must not stand in for base.version ==="
reset_images
# runtime.version equals the ARG tag, base.version does not -> must FAIL.
make_chained k-runtime "ghcr.io/nq-rdl/p:2.7.30@${D1}"
make_yaml k-runtime <<'EOF'
name: k-runtime
runtime:
  version: "2.7.30"
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: "2.7.29"
EOF
run_check
expect "(k1) runtime.version decoy" 1 "FAIL: images/k-runtime/Containerfile" "base.version '2.7.29'"
reset_images
# A deeper-nested version: inside base: precedes the real one -> only base.version counts.
make_chained k-nested "ghcr.io/nq-rdl/p:2.7.30@${D1}"
make_yaml k-nested <<'EOF'
name: k-nested
base:
  registry: ghcr.io
  upstream:
    version: "2.7.30"
  repository: nq-rdl/p
  version: "2.7.29"
EOF
run_check
expect "(k2) nested version decoy inside the base block" 1 "FAIL: images/k-nested/Containerfile" "base.version '2.7.29'"
reset_images
# A nested base: mapping under another top-level key, matching the ARG in every field, precedes
# the top-level base: block, whose version does not match -> only the top-level base: counts.
make_chained k-nestedbase "ghcr.io/nq-rdl/p:2.7.30@${D1}"
make_yaml k-nestedbase <<'EOF'
name: k-nestedbase
build:
  base:
    registry: ghcr.io
    repository: nq-rdl/p
    version: "2.7.30"
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: "2.7.29"
EOF
run_check
expect "(k3) nested base: mapping under another key" 1 "FAIL: images/k-nestedbase/Containerfile" "base.version '2.7.29'"

# ---------------------------------------------------------------------------
echo ""
echo "=== (l) one bad image among good ones -> exit 1, good ones still PASS ==="
reset_images
make_chained l-good "ghcr.io/nq-rdl/p:1.0@${D1}"
std_yaml l-good ghcr.io nq-rdl/p 1.0
make_chained l-bad "ghcr.io/nq-rdl/q:1.0@${D2}"
std_yaml l-bad ghcr.io nq-rdl/q 1.1
run_check
expect "(l) mixed tree" 1 "PASS: images/l-good/Containerfile" "FAIL: images/l-bad/Containerfile"

# ---------------------------------------------------------------------------
echo ""
echo "=== (m) multi-line base.* values -> exit 1 (unsupported, fail loudly) ==="
reset_images
make_chained m-cont "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml m-cont <<'EOF'
name: m-cont
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: 1.0
    unexpected
EOF
run_check
expect "(m1) plain scalar continued on a more-indented line" 1 "FAIL: images/m-cont/Containerfile" \
  "base.version has an unsupported multi-line value"
reset_images
# A blank line inside a plain scalar does not end it.
make_chained m-blank "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml m-blank <<'EOF'
name: m-blank
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: 1.0

    unexpected
EOF
run_check
expect "(m2) continuation after a blank line" 1 "FAIL: images/m-blank/Containerfile" \
  "base.version has an unsupported multi-line value"
reset_images
make_chained m-literal "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml m-literal <<'EOF'
name: m-literal
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: |
    1.0
EOF
run_check
expect "(m3) literal block scalar" 1 "FAIL: images/m-literal/Containerfile" \
  "base.version has an unsupported multi-line value: a block scalar"
reset_images
make_chained m-folded "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml m-folded <<'EOF'
name: m-folded
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: >-  # folded, strip
    1.0
EOF
run_check
expect "(m4) folded block scalar with a chomping indicator" 1 "FAIL: images/m-folded/Containerfile" \
  "base.version has an unsupported multi-line value: a block scalar"
reset_images
make_chained m-repo "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml m-repo <<'EOF'
name: m-repo
base:
  registry: ghcr.io
  repository: nq-rdl/p
    extra
  version: "1.0"
EOF
run_check
expect "(m5) continued base.repository" 1 "FAIL: images/m-repo/Containerfile" \
  "base.repository has an unsupported multi-line value"
reset_images
# Not continuations: a more-indented comment line, and a later sibling key's nested mapping.
make_chained m-ok "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml m-ok <<'EOF'
name: m-ok
base:
  registry: ghcr.io
  version: "1.0"
      # an indented comment does not continue the value
  upstream:
    version: "9.9"
  repository: nq-rdl/p
tags:
  - "1.0"
EOF
run_check
expect "(m6) indented comment and a nested sibling mapping are not continuations" 0 \
  "PASS: images/m-ok/Containerfile"

# ---------------------------------------------------------------------------
echo ""
echo "=== (n) ARG BASE_CONTAINER=<default> after the first FROM -> exit 1; bare in-stage ARG -> exit 0 ==="
reset_images
# The global (effective) pin names the wrong parent; a stage-local copy of the right one follows.
make_cf n-mask <<EOF
ARG BASE_CONTAINER=ghcr.io/nq-rdl/wrong-parent:1.0@${D1}
FROM \${BASE_CONTAINER}
ARG BASE_CONTAINER=ghcr.io/nq-rdl/p:1.0@${D2}
RUN true
EOF
std_yaml n-mask ghcr.io nq-rdl/p 1.0
run_check
expect "(n1) stage-local default hides a wrong global pin" 1 "FAIL: images/n-mask/Containerfile" \
  "after the first FROM"
reset_images
# Matching global pin; a stage-local default in a later stage (it must not be compared instead).
make_cf n-later <<EOF
ARG BASE_CONTAINER=ghcr.io/nq-rdl/p:1.0@${D1}
FROM \${BASE_CONTAINER} AS build
RUN true
FROM \${BASE_CONTAINER} AS final
ARG BASE_CONTAINER=ghcr.io/nq-rdl/other:2.0@${D2}
EOF
std_yaml n-later ghcr.io nq-rdl/p 1.0
run_check
expect "(n2) stage-local default in a later stage" 1 "FAIL: images/n-later/Containerfile" \
  "after the first FROM"
reset_images
# Docker instructions are case-insensitive: a lowercase `from` is the first FROM too.
make_cf n-lower <<EOF
ARG BASE_CONTAINER=ghcr.io/nq-rdl/wrong-parent:1.0@${D1}
from \${BASE_CONTAINER}
ARG BASE_CONTAINER=ghcr.io/nq-rdl/p:1.0@${D2}
EOF
std_yaml n-lower ghcr.io nq-rdl/p 1.0
run_check
expect "(n3) lowercase first FROM" 1 "FAIL: images/n-lower/Containerfile" "after the first FROM"
reset_images
# No global default at all (FROM gets an empty base); only a stage-local one.
make_cf n-noglobal <<EOF
ARG BASE_CONTAINER
FROM \${BASE_CONTAINER}
ARG BASE_CONTAINER=ghcr.io/nq-rdl/p:1.0@${D1}
EOF
std_yaml n-noglobal ghcr.io nq-rdl/p 1.0
run_check
expect "(n4) only a stage-local default" 1 "FAIL: images/n-noglobal/Containerfile" "after the first FROM"
reset_images
# jamovi-ubi9 shape: several FROM \${BASE_CONTAINER} stages, bare in-stage ARGs, a commented-out
# old pin and other ARG defaults inside stages.
make_cf n-bare <<EOF
# syntax=docker/dockerfile:1.7
ARG BASE_CONTAINER=ghcr.io/nq-rdl/p:1.0@${D1}
ARG OTHER_VERSION=1.2.3
FROM \${BASE_CONTAINER} AS source
ARG BASE_CONTAINER
ARG OTHER_VERSION
# ARG BASE_CONTAINER=ghcr.io/nq-rdl/old-parent:0.1@${D2}
RUN true
FROM \${BASE_CONTAINER} AS server
ARG BASE_CONTAINER
ARG R_VERSION=4.5.0
FROM source AS compiler
FROM \${BASE_CONTAINER} AS final
EOF
std_yaml n-bare ghcr.io nq-rdl/p 1.0
run_check
expect "(n5) bare in-stage ARG BASE_CONTAINER across several stages" 0 "PASS: images/n-bare/Containerfile"
reset_images
# The stage-local default sits between two FROMs, not after the last one: only a check anchored
# on the FIRST FROM sees it (one anchored on the last FROM would read it as the global pin).
make_cf n-between <<EOF
ARG BASE_CONTAINER=ghcr.io/nq-rdl/wrong-parent:1.0@${D1}
FROM \${BASE_CONTAINER} AS build
ARG BASE_CONTAINER=ghcr.io/nq-rdl/p:1.0@${D2}
FROM \${BASE_CONTAINER} AS final
EOF
std_yaml n-between ghcr.io nq-rdl/p 1.0
run_check
expect "(n6) stage-local default between two FROMs" 1 "FAIL: images/n-between/Containerfile" \
  "after the first FROM"

# ---------------------------------------------------------------------------
echo ""
echo "=== (o) base: lines YAML does not read as a 'key: value' mapping -> exit 1 ==="
# What PyYAML 6 (yaml.safe_load) makes of each image.yaml is noted per case: none of (o1)-(o12)
# has a base.registry/repository/version string equal to the ARG's, yet the reader matched all.
reset_images
# A ':' needs a space after it to be a mapping key. Without one, the three lines under base: are
# one plain scalar: base == "registry:ghcr.io repository:nq-rdl/p version:1.0", a string.
make_chained o-nospace "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml o-nospace <<'EOF'
name: o-nospace
base:
  registry:ghcr.io
  repository:nq-rdl/p
  version:1.0
EOF
run_check
expect "(o1) no space after any ':' (base is a plain string)" 1 "FAIL: images/o-nospace/Containerfile" \
  "has an unsupported base layout: line 3" 'is not a "key: value" or "key:" line'
reset_images
# One such line among real keys: PyYAML errors (could not find expected ':').
make_chained o-onenospace "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml o-onenospace <<'EOF'
name: o-onenospace
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version:1.0
EOF
run_check
expect "(o2) no space after the ':' of base.version only" 1 "FAIL: images/o-onenospace/Containerfile" \
  "has an unsupported base layout: line 5" 'is not a "key: value" or "key:" line'
reset_images
# The same rule on the base: line: "base:#c" is plain text, not the key base (PyYAML errors).
make_chained o-basehash "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml o-basehash <<'EOF'
name: o-basehash
base:# parent image
  registry: ghcr.io
  repository: nq-rdl/p
  version: "1.0"
EOF
run_check
expect "(o3) '#' right after the base: colon" 1 "FAIL: images/o-basehash/Containerfile" \
  "has an unsupported base layout: line 2" 'is not a bare "base:" line'
reset_images
# Tabs. PyYAML rejects a tab after a ':', before a comment, as indentation and after base:.
make_chained o-tabsep "ghcr.io/nq-rdl/p:1.0@${D1}"
printf 'name: o-tabsep\nbase:\n  registry:\tghcr.io\n  repository: nq-rdl/p\n  version: "1.0"\n' \
  | make_yaml o-tabsep
run_check
expect "(o4) a tab after the ':'" 1 "FAIL: images/o-tabsep/Containerfile" \
  "has an unsupported base layout: line 3" "has a tab"
reset_images
make_chained o-tabcomment "ghcr.io/nq-rdl/p:1.0@${D1}"
printf 'name: o-tabcomment\nbase:\n  registry: ghcr.io\n  repository: nq-rdl/p\n  version: "1.0"\t# pinned\n' \
  | make_yaml o-tabcomment
run_check
expect "(o5) a tab before a trailing comment" 1 "FAIL: images/o-tabcomment/Containerfile" \
  "has an unsupported base layout: line 5" "has a tab"
reset_images
make_chained o-tabindent "ghcr.io/nq-rdl/p:1.0@${D1}"
printf 'name: o-tabindent\nbase:\n\tregistry: ghcr.io\n\trepository: nq-rdl/p\n\tversion: "1.0"\n' \
  | make_yaml o-tabindent
run_check
expect "(o6) tab-indented base: block" 1 "FAIL: images/o-tabindent/Containerfile" \
  "has an unsupported base layout: line 3" "has a tab"
reset_images
# A tab-indented comment line after the last key: at column 0 it ended the block, so all three
# keys were read and matched (PyYAML errors on the tab).
make_chained o-tabline "ghcr.io/nq-rdl/p:1.0@${D1}"
printf 'name: o-tabline\nbase:\n  registry: ghcr.io\n  repository: nq-rdl/p\n  version: "1.0"\n\t# pinned\ntags:\n  - "1.0"\n' \
  | make_yaml o-tabline
run_check
expect "(o7) a tab-indented comment line in the block" 1 "FAIL: images/o-tabline/Containerfile" \
  "has an unsupported base layout: line 6" "has a tab"
reset_images
make_chained o-tabbase "ghcr.io/nq-rdl/p:1.0@${D1}"
printf 'name: o-tabbase\nbase:\t\n  registry: ghcr.io\n  repository: nq-rdl/p\n  version: "1.0"\n' \
  | make_yaml o-tabbase
run_check
expect "(o8) a tab after base:" 1 "FAIL: images/o-tabbase/Containerfile" \
  "has an unsupported base layout: line 2" 'is not a bare "base:" line'
reset_images
# Repeated keys: PyYAML keeps the LAST value (base.version "2.0"); the reader took the first.
make_chained o-dupkey "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml o-dupkey <<'EOF'
name: o-dupkey
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: "1.0"
  version: "2.0"
EOF
run_check
expect "(o9) base.version repeated" 1 "FAIL: images/o-dupkey/Containerfile" \
  "has an unsupported base layout: line 6" 'repeats the key "version"'
reset_images
# A second top-level base: block: PyYAML keeps it (base.repository "nq-rdl/other").
make_chained o-dupbase "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml o-dupbase <<'EOF'
name: o-dupbase
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: "1.0"
tags:
  - "1.0"
base:
  registry: ghcr.io
  repository: nq-rdl/other
  version: "2.0"
EOF
run_check
expect "(o10) a second top-level base: block" 1 "FAIL: images/o-dupbase/Containerfile" \
  "has an unsupported base layout: line 8" "second top-level base: key"
reset_images
# A line indented less than the block's first key (PyYAML errors); the reader skipped it.
make_chained o-dedent "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml o-dedent <<'EOF'
name: o-dedent
base:
    registry: ghcr.io
  note: parent
    repository: nq-rdl/p
    version: "1.0"
EOF
run_check
expect "(o11) a line indented less than the first key" 1 "FAIL: images/o-dedent/Containerfile" \
  "has an unsupported base layout: line 4" "indented less than the first key"
reset_images
# A line at key indentation that is no key at all (PyYAML errors); the reader skipped it.
make_chained o-text "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml o-text <<'EOF'
name: o-text
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: "1.0"
  pinned by repin-chained-base.sh
EOF
run_check
expect "(o12) a plain-text line in the block" 1 "FAIL: images/o-text/Containerfile" \
  "has an unsupported base layout: line 6" 'is not a "key: value" or "key:" line'
reset_images
# Regression guards. Not layout errors (PyYAML agrees with the values): several spaces after a
# ':', trailing spaces after base:, a tab inside a comment line, and a nested mapping whose
# values hold ':' under another key.
make_chained o-ok "ghcr.io/nq-rdl/p:1.0@${D1}"
printf '%s\n' 'name: o-ok' 'base:   ' '  registry:  ghcr.io' \
  "$(printf '  # note:\ta tab inside a comment line is fine')" \
  "  repository:   'nq-rdl/p'   # several spaces are fine" '  mirror:' \
  '    url: https://mirror.example:443/v2' '  version:    "1.0"' 'tags:' '  - "1.0"' \
  | make_yaml o-ok
run_check
expect "(o13) several spaces after ':', a tab in a comment line, ':' in a nested value" 0 \
  "PASS: images/o-ok/Containerfile"
reset_images
# A value holding ':' (no space after it) is read whole, quoted or plain, as PyYAML does.
make_chained o-portdq "ghcr.io/nq-rdl/p:1.0@${D1}"
std_yaml o-portdq '"ghcr.io:443"' nq-rdl/p 1.0
make_chained o-portplain "ghcr.io/nq-rdl/p:1.0@${D2}"
std_yaml o-portplain 'ghcr.io:443' nq-rdl/p 1.0
run_check
expect "(o14) a ':' inside a value" 1 \
  "images/o-portdq/image.yaml base.registry 'ghcr.io:443'" \
  "images/o-portplain/image.yaml base.registry 'ghcr.io:443'"
reset_images
# "version:" with its value on the next, more-indented line: PyYAML reads "1.0"; the reader only
# takes one-line values, so it fails via the multi-line rule instead of reading "" or guessing.
make_chained o-nextline "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml o-nextline <<'EOF'
name: o-nextline
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version:
    "1.0"
EOF
run_check
expect "(o15) 'version:' with the value on the next line" 1 "FAIL: images/o-nextline/Containerfile" \
  "base.version has an unsupported multi-line value"

# ---------------------------------------------------------------------------
echo ""
echo "=================================================================="
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
echo "=================================================================="
if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi
exit 0
