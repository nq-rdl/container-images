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
#       base: mapping nested under another key (k3) or in a sequence item at column 0
#       ("- base:", "- - base:") (k4), (k5) must not stand in for, or repeat (k6), the
#       top-level base:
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
# The reader then checked only the base: block's own key lines, so these lines elsewhere in the
# file, valid YAML that PyYAML and conftest load, still passed (it exited 0 for each):
#   (p) a quoted string or flow collection ([ or {) left open on its line: YAML reads the lines
#       after it, base: lines included, into that one value, in the block (p1), (p2), (p6),
#       (p7) or around it (p3)-(p5). Block scalars and flow collections now fail anywhere, even
#       on one line (p8), (p9): fail-closed, so their extent is never guessed.
#   (r) a CR inside a line, or U+0085, U+2028 or U+2029: YAML breaks the line there, so the rest
#       of a comment line is a second base.version "2.0" (r1)-(r6), or a second base (r7).
#   (s) a later top-level key that is "base" to YAML though it is not a plain `base:`: explicit
#       (? base), escaped, tagged, anchored or aliased (s1)-(s6). A second YAML document, which
#       conftest reads and PyYAML refuses (s9), or a document end (s10).
#   (t) an unquoted base.version: YAML types it (1.10 -> 1.1, 2026.10 -> 2026.1, yes -> true,
#       null -> None, 010 -> 8, 2026-06-01 -> a date). Quoting is now required, so an unquoted
#       2026.6.0 (a string to YAML) fails too.
#   (u) bytes YAML rejects: NUL, C0 and C1 controls, U+FFFE, invalid UTF-8 (u1)-(u5).
#   (v) block structure YAML rejects: a line that lines up with nothing (v1), (v6), ": " in a
#       plain value (v2), a top level that is not a mapping (v3), a line deeper than a complete
#       value (v4), (v5), an item where a key is due and the reverse (v7), (v8).
# Review of that reader then found these, which it passed (exit 0) though PyYAML disagrees:
#   (k4), (k5) a "- base:" sequence item at column 0, read as the top-level base: (PyYAML and
#       conftest have no top-level base; conftest's policy passed the file too).
#   (v10a)-(v10d) a more-indented line after a plain value that a " #" comment ended: YAML ends
#       a plain value at a comment, so PyYAML and conftest reject the line; the reader kept the
#       value open and read the line as its continuation.
#   (p11) a double-quoted string with an escape YAML does not have (\q, \', \E, too few hex
#       digits, a code point above 10FFFF), before, in or after the base: block: PyYAML raises.
#       The reader skipped any character after a backslash. (p12) surrogate escapes FAIL too
#       (fail-closed: conftest rejects them, PyYAML keeps a lone surrogate).
#   (w) a plain key or value PyYAML types by YAML 1.1 rules and cannot construct, anywhere in
#       the file: = or << (w1), a 0b/0x integer with no digits (w2), (w6b), an invalid date or
#       time (w3), (w4), (w6), a decimal integer of more than 4300 digits (w5). Valid dates FAIL
#       too (fail-closed). conftest reads them all as strings, so lint-all passed them.
#   (x) a plain key of more than 1024 characters (x1)-(x3), which PyYAML rejects; and more than 100
#       nested blocks (x4), (x5), fail-closed below the depth at which PyYAML fails (about 490).
# (u8) pins a message: without cmp (diffutils; ubi9 and ubi-minimal lack it) every chained image
# FAILed as "has a NUL byte". It still FAILs (fail-closed), and now says cmp is not installed.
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
# The reader was reworked to check the whole file; the mutations above were re-run against it, and
# each new rule was mutated too, in a hand-written list of 53 mutants that each fail the suite:
# the BOM strip (u7), CRLF strip (r8), CR rule (r1)-(r3), (r7), line-break rule (r4)-(r6), C0, C1,
# U+FFFE and UTF-8 rules (u2)-(u5), NUL check (u1); the bare-base: rule dropped (g1), (o3), (o8),
# (s7), (s8), or narrowed to unquoted `base` (s7), or to no space before the colon (s8); a comment
# not ending a plain value (v4); the tab rule (o4)-(o7); document markers read as lines
# (s9)-(s11), --- allowed later (s9), ... skipped (s10); a key regex accepting any text before ": "
# (s2)-(s5), (s12), (s13); quote scanning without \ escapes, without '' or with \ in single quotes
# (p10); an open quote accepted (p1)-(p5); text after a quote (s2), (s3); flow collections (p6),
# (p7), (p9); block scalars (p8); anchors, aliases and tags (s4)-(s6); indicators (s1); ": " in a
# plain value (v2); the top-level rule (v3); no indentless sequences, no continuation lines, an
# indentless sequence that never ends, or no mapping inside an item (v9); any deeper line taken as
# a continuation (v5); the deeper, line-up and item/key rules (v1), (v4)-(v8); the base.version
# quoting rule (t1); and a "- " line accepted as a base key (o16).
# That list was not every mutant: review's mutants of four rules still passed the suite, each
# making the check pass a file PyYAML rejects or reads differently. Each now fails a case: a
# second leading --- (s14), a final ':' in a plain value (v11), a plain line at its key's own
# column read as a continuation (v12), and a '#' with no space before it read as a comment (o17).
# An operator-generated sweep then mutated read_base as it was before the (w) and (x) rules: each
# relational and logical operator, numeric constant in the awk code, regex anchor, + or *
# quantifier and alternative, condition operand and statement (658 mutants). It left bracket
# expressions, numbers inside a regex and ? quantifiers alone. 93 passed the suite. 40 of those are
# equivalent: they cannot change what read_base prints or whether it fails (a -1 "unset" marker
# made -2, exit 2 made 1 or 3, a ^ or $ dropped where the match is anchored anyway or the subject
# is one character, substr(s, 0, n), which all five awks read as substr(s, 1, n), a statement whose
# effect is reset or never read). (x4), (x5) catch 3. Each of the other 50 now fails a (y) case: 26
# passed a file PyYAML rejects or reads with no top-level base (y1)-(y17), 3 relaxed a fail-closed
# rule (y18)-(y20), 6 changed only the message (y21)-(y26), and 15 FAILed a file PyYAML loads
# (y27). The same sweep of the (w) and (x) rules and the lines between them (90 mutants) left 7: a
# "+" sign in (w5) and a0x_ in (w7) catch 2, and 5 are equivalent.
# Review then mutated read_base with a second generator (976 mutants) that also changes each number
# inside a regex by +1 or -1 or to 0 (the bounds of digit classes and octal byte ranges), and drops
# each element of a bracket expression and each ? quantifier. It ran 780 (it left out those that
# change only a message, some on the UTF-8 line and about 24 others), and 169 passed the suite. 58
# of those made the check pass a file PyYAML rejects, through the date (12), 4300-digit (11),
# control-character (18) or UTF-8 (17) rule (most move a bracket bound; #277 drops a ? and #222
# and #390-#396 drop a bracket element); 6 relaxed the fail-closed surrogate rule; and 8
# hand-written mutants of the same ranges passed too. The (z) cases test those rules at the ends of
# their ranges: each of the 72 passed the suite before (z) and fails (z1)-(z5) now. All 976 and the
# 8 were then run against the suite with (z1)-(z6): 2 that review had not run passed it, though each
# passes a file PyYAML rejects (an ASCII byte after \355). (z4) now has \355A\200, which both fail.
# 144 of the 984 still pass the suite: 97 change only the text or exit code of a FAIL (a number in a
# message, the bytes show() masks, exit 1 or 3 for 2), and 47 are equivalent (as above, or comment
# text). On 2753 files (the fixture inputs, review's 43 killing files and 1 in 100 of its fuzz
# files), none of the 144 passes a file the check FAILs, FAILs a file it passes, or prints other
# values.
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
#   (o16) base: as a sequence of one-key mappings                     -> exit 1
#   (o17) registry: ghcr.io#x is base.registry "ghcr.io#x"               -> mismatch, exit 1
#   (p10) one-line quoted strings with escapes, ': ' and ' #' inside    -> exit 0
#   (p13) every YAML escape, at the hex rules' boundaries                -> exit 0
#   (p14) a backslash ending a double-quoted line -> the open-string message, exit 1
#   (r8) CRLF line ends; (s11) one leading ---; (u6) UTF-8 text; (u7) a byte order mark -> exit 0
#   (s14) two leading --- lines; (v11) a plain value ending in ':'; (v12) a plain line at its
#       key's column after the key's value                                -> exit 1
#   (s7), (s8) a later "base": / base : key -> the bare-base: message, exit 1
#   (s12), (s13) a quoted or tagged version key under base: -> the key-line message, exit 1
#   (v9) indentless sequences, mappings in items, a multi-line plain value -> exit 0
#   (v10e) a '#' with no space before it inside a multi-line plain value -> exit 0
#   (w7) near misses of the (w) rules that PyYAML loads                  -> exit 0
#   (x6) a 1024-character key and 100 nested blocks                     -> exit 0
#   (y1)-(y27) rules the operator mutation sweep found unpinned (above)  -> exit 1; (y27) exit 0
#   (z1)-(z5) the ends of the bracket ranges review's sweep found unpinned (above) -> exit 1
#   (z6) the inner end of each of those ranges, which PyYAML loads       -> exit 0
# (a) now quotes a-sq's base.version, which the quoting rule requires.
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
# unquoted registry and repository, and a version with a trailing comment.
make_chained a-sq "ghcr.io/nq-rdl/parent-b:2026.6.0@${D2}"
make_yaml a-sq <<'EOF'
name: a-sq
base:  # parent image in this repo
  registry: ghcr.io

  # the chained parent
  repository: 'nq-rdl/parent-b'
  version: '2026.6.0'  # keep in sync with the ARG tag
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
reset_images
# A base: key in a sequence item at column 0 (an indentless sequence under owners:), matching the
# ARG in every field, and no top-level base: at all. PyYAML: owners == [{base: {...}}] (k4) or
# [[{base: {...}}]] (k5), and no top-level base. "- base:" starts at column 0 like a top-level
# key, but it is an item, so it must not stand in for the top-level base: (as in (k3)).
make_chained k-dashbase "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml k-dashbase <<'EOF'
name: k-dashbase
owners:
- base:
    registry: ghcr.io
    repository: nq-rdl/p
    version: "1.0"
tags:
  - "1.0"
EOF
make_chained k-dash2base "ghcr.io/nq-rdl/p:1.0@${D2}"
make_yaml k-dash2base <<'EOF'
name: k-dash2base
owners:
- - base:
      registry: ghcr.io
      repository: nq-rdl/p
      version: "1.0"
tags:
  - "1.0"
EOF
run_check
expect "(k4) a base: mapping in a column-0 sequence item, no top-level base:" 1 \
  "FAIL: images/k-dashbase/Containerfile: images/k-dashbase/image.yaml lacks base.registry base.repository base.version"
expect "(k5) a base: mapping in a column-0 nested sequence item, no top-level base:" 1 \
  "FAIL: images/k-dash2base/Containerfile: images/k-dash2base/image.yaml lacks base.registry base.repository base.version"
if grep -q '^PASS' <<<"$OUTPUT"; then fail_case "(k4)/(k5) neither may pass"; else pass_case "(k4)/(k5) none passes"; fi
reset_images
# Guard: a "- base:" item is not a second top-level base: either. PyYAML reads base.version "1.0"
# from the top-level block and "9.9" only inside owners.
make_chained k-dashdecoy "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml k-dashdecoy <<'EOF'
name: k-dashdecoy
owners:
- base:
    version: "9.9"
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: "1.0"
EOF
run_check
expect "(k6) a \"- base:\" item before the top-level base:" 0 "PASS: images/k-dashdecoy/Containerfile"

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
# Likewise a '#' with no space before it is part of a plain value, not a comment: PyYAML reads
# base.registry "ghcr.io#x", which is not the ARG's ghcr.io.
make_chained o-hash "ghcr.io/nq-rdl/p:1.0@${D1}"
std_yaml o-hash 'ghcr.io#x' nq-rdl/p 1.0
run_check
expect "(o17) a '#' with no space before it is part of the value" 1 \
  "images/o-hash/image.yaml base.registry 'ghcr.io#x'"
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
reset_images
# base: as a SEQUENCE of one-key mappings: PyYAML gives base == [{registry: ...}, ...], a list
# with no base.registry; a "- " line at the first key's indentation is never a base key.
make_chained o-seq "ghcr.io/nq-rdl/p:1.0@${D1}"
make_yaml o-seq <<'EOF'
name: o-seq
base:
  - registry: ghcr.io
  - repository: nq-rdl/p
  - version: "1.0"
EOF
run_check
expect "(o16) base: as a sequence of one-key mappings" 1 "FAIL: images/o-seq/Containerfile" \
  "has an unsupported base layout: line 3" 'is not a "key: value" or "key:" line'

# ---------------------------------------------------------------------------
# yaml_case <label> <name> <ARG tag> <exit code> [<fixed substring>...]: a chained image <name>
# pinned to ghcr.io/nq-rdl/p:<tag>, its image.yaml from stdin; runs the check on it alone.
yaml_case() {
  local label="$1" name="$2" tag="$3" rc="$4"; shift 4
  reset_images
  make_chained "$name" "ghcr.io/nq-rdl/p:${tag}@${D1}"
  make_yaml "$name"
  run_check
  expect "$label" "$rc" "$@"
}
# Cases built with printf write image.yaml to $IN first: piping into yaml_case would run it in a
# subshell and lose the pass/fail counts.
IN="$SANDBOX/in.yaml"
# good_tail: the rest of a correct image.yaml after "name: x" (lines 2-7).
good_tail() {
  printf '%s\n' 'base:' '  registry: ghcr.io' '  repository: nq-rdl/p' '  version: "1.0"' 'tags:' '  - "1.0"'
}

echo ""
echo "=== (p) quoted strings and flow collections spanning lines; block scalars -> exit 1 ==="
# YAML reads every line up to the closing quote or bracket into ONE value, so the base: lines in
# between are not keys at all. The reader took each line on its own and matched them all.
# PyYAML 6 and conftest both load each file; what they make of base is noted per case.
# base == {note: "hidden registry: ghcr.io repository: nq-rdl/p version: '1.0' end: "}
yaml_case "(p1) a double-quoted string in the base: block left open" p-dq 1.0 1 \
  "images/p-dq/image.yaml has an unsupported base layout: line 3" \
  "opens a quoted string that does not close on this line" <<'EOF'
name: p-dq
base:
  note: "hidden
  registry: ghcr.io
  repository: nq-rdl/p
  version: '1.0'
  end: "
tags:
  - "1.0"
EOF
yaml_case "(p2) a single-quoted string in the base: block left open" p-sq 1.0 1 \
  "images/p-sq/image.yaml has an unsupported base layout: line 3" \
  "opens a quoted string that does not close on this line" <<'EOF'
name: p-sq
base:
  note: 'hidden
  registry: ghcr.io
  repository: nq-rdl/p
  version: "1.0"
  end: '
tags:
  - "1.0"
EOF
# A top-level string closed by a quote at column 0: the whole base: block is inside description,
# and there is no base key at all.
yaml_case "(p3) a top-level double-quoted string around the base: block" p-topdq 1.0 1 \
  "images/p-topdq/image.yaml has unsupported YAML: line 2" \
  "opens a quoted string that does not close on this line" <<'EOF'
name: p-topdq
description: "Chained image.
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: '1.0'
"
tags:
  - "1.0"
EOF
yaml_case "(p4) a top-level single-quoted string around the base: block" p-topsq 1.0 1 \
  "images/p-topsq/image.yaml has unsupported YAML: line 2" \
  "opens a quoted string that does not close on this line" <<'EOF'
name: p-topsq
description: 'Chained image.
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: "1.0"
'
tags:
  - "1.0"
EOF
# The same from a sequence item: tags == ['1.0 base: registry: ghcr.io ...'], no base key.
yaml_case "(p5) a quoted sequence item left open" p-seqdq 1.0 1 \
  "images/p-seqdq/image.yaml has unsupported YAML: line 4" \
  "opens a quoted string that does not close on this line" <<'EOF'
name: p-seqdq
tags:
  - "latest"
  - "1.0
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: '1.0'
"
EOF
# base.version is inside base.note: base == {registry: ghcr.io, repository: nq-rdl/p,
# note: [{version: '1.0'}]} (the flow mapping case: note: {version: '1.0'}).
yaml_case "(p6) a flow sequence in the base: block left open" p-flowseq 1.0 1 \
  "images/p-flowseq/image.yaml has an unsupported base layout: line 5" "has a flow collection" <<'EOF'
name: p-flowseq
base:
  registry: ghcr.io
  repository: nq-rdl/p
  note: [
  version: '1.0'
]
tags:
  - "1.0"
EOF
yaml_case "(p7) a flow mapping in the base: block left open" p-flowmap 1.0 1 \
  "images/p-flowmap/image.yaml has an unsupported base layout: line 5" "has a flow collection" <<'EOF'
name: p-flowmap
base:
  registry: ghcr.io
  repository: nq-rdl/p
  note: {
  version: '1.0'
}
tags:
  - "1.0"
EOF
# Fail-closed by design (PyYAML reads base correctly here): flow collections and block scalars
# are not read anywhere in the file, even on one line, so their extent never has to be guessed.
{ printf '%s\n' 'name: p-block' 'description: >' '  Chained image.'; good_tail; } > "$IN"
yaml_case "(p8) a block scalar outside base:" p-block 1.0 1 \
  "images/p-block/image.yaml has unsupported YAML: line 2" "has a block scalar (| or >)" < "$IN"
{ printf '%s\n' 'name: p-flow1' 'platforms: [linux/amd64]'; good_tail; } > "$IN"
yaml_case "(p9) a one-line flow sequence outside base:" p-flow1 1.0 1 \
  "images/p-flow1/image.yaml has unsupported YAML: line 2" "has a flow collection" < "$IN"
# Guard: one-line quoted strings with escaped quotes, ': ' and ' #' inside, and comments.
yaml_case "(p10) one-line quoted strings with escapes, ': ' and ' #' inside" p-quotes 1.0 0 \
  "PASS: images/p-quotes/Containerfile" <<'EOF'
name: p-quotes
description: "a \"quoted\" word: it's fine"
summary: 'it''s fine: "x" #not a comment'
path: 'C:\'
base:
  registry: "ghcr.io" # a comment
  repository: 'nq-rdl/p'
  version: "1.0"
tags:
  - "1.0" # a comment
EOF
# value_case <label> <name> <format> <message> <value>...: one image <name><i> per value, pinned to
# ghcr.io/nq-rdl/p:1.0, with the value (printf <format>) as a value before base: (line 2), inside
# the block (line 4) or as an item after it (line 8), in turn. Asserts that each FAILs on that
# line with <message>.
value_case() {
  local label="$1" name="$2" fmt="$3" msg="$4" i=0 e at
  local -a want
  shift 4; want=()
  reset_images
  for e in "$@"; do
    i=$((i + 1)); at=$((i % 3))
    make_chained "$name$i" "ghcr.io/nq-rdl/p:1.0@${D1}"
    {
      printf 'name: %s%s\n' "$name" "$i"
      # shellcheck disable=SC2059  # the format is the caller's, by design
      if [ "$at" -eq 0 ]; then printf "note: $fmt\\n" "$e"; fi
      printf '%s\n' 'base:' '  registry: ghcr.io'
      # shellcheck disable=SC2059
      if [ "$at" -eq 1 ]; then printf "  note: $fmt\\n" "$e"; fi
      printf '%s\n' '  repository: nq-rdl/p' '  version: "1.0"' 'tags:' '  - "1.0"'
      # shellcheck disable=SC2059
      if [ "$at" -eq 2 ]; then printf "  - $fmt\\n" "$e"; fi
    } > "$IN"
    make_yaml "$name$i" < "$IN"
    case $at in
      0) want+=("images/$name$i/image.yaml has unsupported YAML: line 2") ;;
      1) want+=("images/$name$i/image.yaml has an unsupported base layout: line 4") ;;
      2) want+=("images/$name$i/image.yaml has unsupported YAML: line 8") ;;
    esac
  done
  run_check
  expect "$label" 1 "${want[@]}"
  if [ "$(grep -cF -- "$msg" <<<"$OUTPUT")" -ne "$i" ]; then
    fail_case "$label: not every image FAILs with '$msg'"
  else
    pass_case "$label: every image FAILs with '$msg'"
  fi
}
# esc_case <label> <escape>...: value_case for "<escape>", double-quoted.
esc_case() {
  local label="$1"; shift
  value_case "$label" p-esc '"%s"' "has a double-quoted string with an escape YAML rejects" "$@"
}
# A double-quoted string may hold only YAML's escapes; PyYAML raises ScannerError on any other
# (\q, \', \x4, \x4g, \u12, \U0001F60: unknown escape, or too few hex digits) and ValueError on a
# code point above 10FFFF. conftest rejects them too (except \', which its parser takes). The
# reader skipped any character after a backslash, so each passed.
esc_case "(p11) escapes YAML rejects, before, in and after the base: block" \
  '\q' "\\'" '\x4' '\x4g' '\u12' '\U0001F60' '\UFFFFFFFF' '\U00110000' 'a\Eb'
# Fail-closed: a surrogate code point is not a character. PyYAML builds a lone surrogate from
# it, conftest rejects it; the reader FAILs it rather than pick a side.
esc_case "(p12) surrogate escapes (fail-closed)" '\uD800' '\udfff' '\U0000DC00'
# Guard: every YAML escape, with the boundaries of the hex rules, in one string. PyYAML reads it.
# (\/ is a YAML 1.2 escape that conftest's parser lacks; lint-all's conftest step reports that.)
yaml_case "(p13) every YAML escape in a double-quoted string" p-escok 1.0 0 \
  "PASS: images/p-escok/Containerfile" <<'EOF'
name: p-escok
note: "\0\a\b\t\n\v\f\r\e\ \"\/\\\N\_\L\P|\x41\xfF|\u00e9\uD7FF\uE000|\U0001F600\U0010FFFF\U0000E000|"
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: "1.0"
EOF
# A backslash that ends the line escapes the line break: YAML goes on reading the string on the
# next line, so this is an open string (PyYAML: note == "ab"), not a bad escape.
yaml_case "(p14) a double-quoted string whose last character is a backslash" p-esceol 1.0 1 \
  "images/p-esceol/image.yaml has unsupported YAML: line 2" \
  "opens a quoted string that does not close on this line" <<'EOF'
name: p-esceol
note: "a\
  b"
base:
  registry: ghcr.io
  repository: nq-rdl/p
  version: "1.0"
EOF

# ---------------------------------------------------------------------------
echo ""
echo "=== (r) line breaks awk does not see: a CR inside a line, NEL, LS, PS -> exit 1 ==="
# YAML (PyYAML and conftest alike) breaks lines at a CR and at U+0085, U+2028 and U+2029, so a
# line awk reads as one comment is two lines to YAML, the second a key. Each file below has
# base.version "2.0" to PyYAML and conftest (r7: base.repository "nq-rdl/other"); the reader saw
# "1.0" and passed.
printf 'name: r-cr\nbase:\n  registry: ghcr.io\n  repository: nq-rdl/p\n  version: "1.0"\n  # c\r  version: "2.0"\ntags:\n  - "1.0"\n' > "$IN"
yaml_case "(r1) a CR in a comment line" r-cr 1.0 1 \
  "images/r-cr/image.yaml has an unsupported base layout: line 6" "has a carriage return (CR) inside the line" < "$IN"
printf 'name: r-crtrail\nbase:\n  registry: ghcr.io\n  repository: nq-rdl/p\n  version: "1.0" # c\r  version: "2.0"\ntags:\n  - "1.0"\n' > "$IN"
yaml_case "(r2) a CR in a trailing comment" r-crtrail 1.0 1 \
  "images/r-crtrail/image.yaml has an unsupported base layout: line 5" "has a carriage return (CR) inside the line" < "$IN"
printf 'name: r-crkey\nbase:\n  registry: ghcr.io\n  repository: nq-rdl/p\n  version: "1.0"\n  note: x\r  version: "2.0"\ntags:\n  - "1.0"\n' > "$IN"
yaml_case "(r3) a CR after another key's value" r-crkey 1.0 1 \
  "images/r-crkey/image.yaml has an unsupported base layout: line 6" "has a carriage return (CR) inside the line" < "$IN"
printf 'name: r-ls\nbase:\n  registry: ghcr.io\n  repository: nq-rdl/p\n  version: "1.0"\n  # c\342\200\250  version: "2.0"\ntags:\n  - "1.0"\n' > "$IN"
yaml_case "(r4) U+2028 LINE SEPARATOR in a comment line" r-ls 1.0 1 \
  "images/r-ls/image.yaml has an unsupported base layout: line 6" "has a Unicode line break" < "$IN"
printf 'name: r-nel\nbase:\n  registry: ghcr.io\n  repository: nq-rdl/p\n  version: "1.0"\n  # c\302\205  version: "2.0"\ntags:\n  - "1.0"\n' > "$IN"
yaml_case "(r5) U+0085 NEXT LINE in a comment line" r-nel 1.0 1 \
  "images/r-nel/image.yaml has an unsupported base layout: line 6" "has a Unicode line break" < "$IN"
printf 'name: r-ps\nbase:\n  registry: ghcr.io\n  repository: nq-rdl/p\n  version: "1.0"\n  # c\342\200\251  version: "2.0"\ntags:\n  - "1.0"\n' > "$IN"
yaml_case "(r6) U+2029 PARAGRAPH SEPARATOR in a comment line" r-ps 1.0 1 \
  "images/r-ps/image.yaml has an unsupported base layout: line 6" "has a Unicode line break" < "$IN"
# After the block: a whole second base hides behind a CR in the last comment.
printf 'name: r-crbase\nbase:\n  registry: ghcr.io\n  repository: nq-rdl/p\n  version: "1.0"\ntags:\n  - "1.0"\n# end\rbase: {registry: ghcr.io, repository: nq-rdl/other, version: "2.0"}\n' > "$IN"
yaml_case "(r7) a CR hiding a second top-level base: after the block" r-crbase 1.0 1 \
  "images/r-crbase/image.yaml has unsupported YAML: line 8" "has a carriage return (CR) inside the line" < "$IN"
# Guard: CRLF line ends are one line break to YAML and to the reader.
printf 'name: r-crlf\r\nbase:\r\n  registry: ghcr.io\r\n  repository: nq-rdl/p\r\n  version: "1.0"\r\ntags:\r\n  - "1.0"\r\n' > "$IN"
yaml_case "(r8) CRLF line ends" r-crlf 1.0 0 "PASS: images/r-crlf/Containerfile" < "$IN"

# ---------------------------------------------------------------------------
echo ""
echo "=== (s) keys YAML reads as base (or base.version) that are not plain 'key:' lines -> exit 1 ==="
# Each line below, after a correct block, is a second top-level key "base" to PyYAML and conftest,
# which keep the last one (base == 'x'); the second-base: rule only knew base:, "base": and
# 'base':. Only a plain key, a "- " item, a comment or one leading --- may start at column 0.
{ printf '%s\n' 'name: s-explicit'; good_tail; printf '%s\n' '? base' ': x'; } > "$IN"
yaml_case "(s1) an explicit key '? base'" s-explicit 1.0 1 \
  "images/s-explicit/image.yaml has unsupported YAML: line 8" "starts with a YAML indicator" < "$IN"
{ printf '%s\n' 'name: s-escaped'; good_tail; printf '%s\n' '"ba\x73e": x'; } > "$IN"
yaml_case "(s2) an escaped double-quoted key" s-escaped 1.0 1 \
  "images/s-escaped/image.yaml has unsupported YAML: line 8" "has text after a quoted string" < "$IN"
{ printf '%s\n' 'name: s-uescape'; good_tail; printf '%s\n' '"\u0062ase": x'; } > "$IN"
yaml_case "(s3) a \\u-escaped double-quoted key" s-uescape 1.0 1 \
  "images/s-uescape/image.yaml has unsupported YAML: line 8" "has text after a quoted string" < "$IN"
{ printf '%s\n' 'name: s-tagged'; good_tail; printf '%s\n' '!!str base: x'; } > "$IN"
yaml_case "(s4) a tagged key" s-tagged 1.0 1 \
  "images/s-tagged/image.yaml has unsupported YAML: line 8" "has an anchor (&), alias (*) or tag (!)" < "$IN"
{ printf '%s\n' 'name: s-anchored'; good_tail; printf '%s\n' '&k base: x'; } > "$IN"
yaml_case "(s5) an anchored key" s-anchored 1.0 1 \
  "images/s-anchored/image.yaml has unsupported YAML: line 8" "has an anchor (&), alias (*) or tag (!)" < "$IN"
{ printf '%s\n' 'name: &n base'; good_tail; printf '%s\n' '*n : x'; } > "$IN"
yaml_case "(s6) an alias key naming the string base" s-alias 1.0 1 \
  "images/s-alias/image.yaml has unsupported YAML: line 1" "has an anchor (&), alias (*) or tag (!)" < "$IN"
# The bare-base: rule, which names the problem, still gets these first (a generic rule fails
# them too, so these pin the message).
{ printf '%s\n' 'name: s-dqbase'; good_tail; printf '%s\n' '"base": x'; } > "$IN"
yaml_case "(s7) a later double-quoted base key" s-dqbase 1.0 1 \
  "images/s-dqbase/image.yaml has an unsupported base layout: line 8" 'is not a bare "base:" line' < "$IN"
{ printf '%s\n' 'name: s-spbase'; good_tail; printf '%s\n' 'base : x'; } > "$IN"
yaml_case "(s8) a later 'base :' key" s-spbase 1.0 1 \
  "images/s-spbase/image.yaml has an unsupported base layout: line 8" 'is not a bare "base:" line' < "$IN"
# A second document: conftest reads both (base.* of the first passes its policy), PyYAML refuses
# the file. Also "..." (document end), which this check does not read either.
{ printf '%s\n' 'name: s-doc2'; good_tail; printf '%s\n' '---' 'tags:' '  - "2.0"'; } > "$IN"
yaml_case "(s9) a second YAML document" s-doc2 1.0 1 \
  "images/s-doc2/image.yaml has unsupported YAML: line 8" "is a YAML document marker" < "$IN"
{ printf '%s\n' 'name: s-docend'; good_tail; printf '%s\n' '...'; } > "$IN"
yaml_case "(s10) a document end marker" s-docend 1.0 1 \
  "images/s-docend/image.yaml has unsupported YAML: line 8" "is a YAML document marker" < "$IN"
{ printf '%s\n' '--- # image metadata' 'name: s-docstart'; good_tail; } > "$IN"
yaml_case "(s11) one leading --- is fine" s-docstart 1.0 0 "PASS: images/s-docstart/Containerfile" < "$IN"
# Only ONE --- may come before the first key: a second one starts a second document (the first
# empty). PyYAML raises ComposerError (expected a single document in the stream).
{ printf '%s\n' '---' '---' 'name: s-twodocs'; good_tail; } > "$IN"
yaml_case "(s14) two --- lines before the first key" s-twodocs 1.0 1 \
  "images/s-twodocs/image.yaml has unsupported YAML: line 2" "is a YAML document marker" < "$IN"
# Under base:, a quoted or tagged "version" key after the plain one is base.version "2.0" to PyYAML.
{ printf '%s\n' 'name: s-dqver'; good_tail | sed -n 1,4p; printf '%s\n' '  "version": "2.0"' 'tags:' '  - "1.0"'; } > "$IN"
yaml_case "(s12) a double-quoted version key under base:" s-dqver 1.0 1 \
  "images/s-dqver/image.yaml has an unsupported base layout: line 6" 'is not a "key: value" or "key:" line' < "$IN"
{ printf '%s\n' 'name: s-tagver'; good_tail | sed -n 1,4p; printf '%s\n' '  !!str version: "2.0"' 'tags:' '  - "1.0"'; } > "$IN"
yaml_case "(s13) a tagged version key under base:" s-tagver 1.0 1 \
  "images/s-tagver/image.yaml has an unsupported base layout: line 6" 'is not a "key: value" or "key:" line' < "$IN"

# ---------------------------------------------------------------------------
echo ""
echo "=== (t) an unquoted base.version -> exit 1 (YAML types it: 1.10 is the number 1.1) ==="
# PyYAML gives 1.10 -> 1.1, 2026.10 -> 2026.1, yes -> True, null -> None, 010 -> 8,
# 2026-06-01 -> a date: never the ARG tag string. Quoting is required for every base.version, so
# an unquoted 2026.6.0 (a string to YAML) fails too.
reset_images
for v in 1.10 2026.10 yes null 010 2026-06-01 2026.6.0; do
  make_chained "t-$v" "ghcr.io/nq-rdl/p:${v}@${D1}"
  printf 'name: t-%s\nbase:\n  registry: ghcr.io\n  repository: nq-rdl/p\n  version: %s\ntags:\n  - "1.0"\n' "$v" "$v" \
    | make_yaml "t-$v"
done
run_check
expect "(t1) unquoted base.version values" 1 \
  "images/t-1.10/image.yaml has an unsupported base layout: line 5 \"  version: 1.10\" base.version must be quoted" \
  "images/t-2026.10/image.yaml has an unsupported base layout: line 5" \
  "images/t-yes/image.yaml has an unsupported base layout: line 5" \
  "images/t-null/image.yaml has an unsupported base layout: line 5" \
  "images/t-010/image.yaml has an unsupported base layout: line 5" \
  "images/t-2026-06-01/image.yaml has an unsupported base layout: line 5" \
  "images/t-2026.6.0/image.yaml has an unsupported base layout: line 5"
if grep -q '^PASS' <<<"$OUTPUT"; then fail_case "(t1) no unquoted base.version may pass"; else pass_case "(t1) none passes"; fi

# ---------------------------------------------------------------------------
echo ""
echo "=== (u) bytes YAML rejects: NUL, control characters, invalid UTF-8 -> exit 1 ==="
{ printf '%s\n' 'name: u-nul'; good_tail; printf 'x\000\n'; } > "$IN"
yaml_case "(u1) a NUL byte" u-nul 1.0 1 "images/u-nul/image.yaml has a NUL byte" < "$IN"
{ printf '%s\n' 'name: u-ff'; good_tail; printf '# \014\n'; } > "$IN"
yaml_case "(u2) a form feed in a comment" u-ff 1.0 1 \
  "images/u-ff/image.yaml has unsupported YAML: line 8" "has a control or other non-printable character" < "$IN"
{ printf '%s\n' 'name: u-c1'; good_tail; printf '# \302\222\n'; } > "$IN"
yaml_case "(u3) a C1 control character (U+0092)" u-c1 1.0 1 \
  "images/u-c1/image.yaml has unsupported YAML: line 8" "has a control or other non-printable character" < "$IN"
{ printf '%s\n' 'name: u-nonchar'; good_tail; printf '# \357\277\276\n'; } > "$IN"
yaml_case "(u4) the noncharacter U+FFFE" u-nonchar 1.0 1 \
  "images/u-nonchar/image.yaml has unsupported YAML: line 8" "has a control or other non-printable character" < "$IN"
{ printf '%s\n' 'name: u-badutf8'; good_tail; printf '# \377\n'; } > "$IN"
yaml_case "(u5) invalid UTF-8" u-badutf8 1.0 1 \
  "images/u-badutf8/image.yaml has unsupported YAML: line 8" "is not valid UTF-8" < "$IN"
# Guards: UTF-8 text (jamovi-ubi9's description has an em dash) and a leading byte order mark.
{ printf 'name: u-utf8\ndescription: jamovi \342\200\224 caf\303\251 \360\237\230\200\n'; good_tail; } > "$IN"
yaml_case "(u6) UTF-8 text" u-utf8 1.0 0 "PASS: images/u-utf8/Containerfile" < "$IN"
{ printf '\357\273\277name: u-bom\n'; good_tail; } > "$IN"
yaml_case "(u7) a leading UTF-8 byte order mark" u-bom 1.0 0 "PASS: images/u-bom/Containerfile" < "$IN"
# read_base looks for a NUL byte with tr and cmp, and cmp is in diffutils, which ubi9 and
# ubi-minimal images do not have. Without cmp a good image.yaml FAILs (fail-closed); the message
# must say why, not that the file has a NUL byte. PATH holds every other tool the check runs.
nocmp="$SANDBOX/nocmp"; mkdir -p "$nocmp"
for t in awk dirname grep sed tail tr; do ln -s "$(command -v "$t")" "$nocmp/$t"; done
reset_images
make_chained u-nocmp "ghcr.io/nq-rdl/p:1.0@${D1}"
std_yaml u-nocmp ghcr.io nq-rdl/p 1.0
RC=0; OUTPUT=$(cd "$SANDBOX" && PATH="$nocmp" "$BASH" "$CHECK" 2>&1) || RC=$?
expect "(u8) no cmp to look for a NUL byte with" 1 \
  "FAIL: images/u-nocmp/Containerfile: images/u-nocmp/image.yaml cannot be checked for NUL bytes: cmp (diffutils) is not installed"
if grep -q 'NUL byte, which\|command not found' <<<"$OUTPUT"; then
  fail_case "(u8) the output names a NUL byte or a missing command"
else
  pass_case "(u8) no NUL-byte message"
fi

# ---------------------------------------------------------------------------
echo ""
echo "=== (v) block structure YAML rejects -> exit 1; valid nesting -> exit 0 ==="
# PyYAML (and conftest) reject each of these files; the reader passed them.
{ printf '%s\n' 'name: v-align'; good_tail; printf '%s\n' ' - "2.0"'; } > "$IN"
yaml_case "(v1) a line that lines up with no key or item" v-align 1.0 1 \
  "images/v-align/image.yaml has unsupported YAML: line 8" "does not line up with the keys or items above it" < "$IN"
{ printf '%s\n' 'name: v-colon' 'description: a: b'; good_tail; } > "$IN"
yaml_case "(v2) ': ' inside a plain value" v-colon 1.0 1 \
  "images/v-colon/image.yaml has unsupported YAML: line 2" 'has ": " (or a final ":") inside a plain value' < "$IN"
# A ':' that ends a plain value is a mapping indicator too: PyYAML raises ScannerError (mapping
# values are not allowed here).
{ printf '%s\n' 'name: v-endcolon' 'note: x:'; good_tail; } > "$IN"
yaml_case "(v11) a plain value ending in ':'" v-endcolon 1.0 1 \
  "images/v-endcolon/image.yaml has unsupported YAML: line 2" 'has ": " (or a final ":") inside a plain value' < "$IN"
{ printf '%s\n' '- x' 'name: v-root'; good_tail; } > "$IN"
yaml_case "(v3) a top level that is not a mapping" v-root 1.0 1 \
  "images/v-root/image.yaml has unsupported YAML: line 1" "the file must be a block mapping of plain keys" < "$IN"
{ printf '%s\n' 'name: v-cmt' 'description: Jupyter' '  # a comment ends a plain value' '  more'; good_tail; } > "$IN"
yaml_case "(v4) a plain value continued after a comment line" v-cmt 1.0 1 \
  "images/v-cmt/image.yaml has unsupported YAML: line 4" "is indented deeper than the line above it" < "$IN"
{ printf '%s\n' 'name: v-deeper' 'support:' '  status: stable' '    eol: x'; good_tail; } > "$IN"
yaml_case "(v5) a key indented under a key that has a value" v-deeper 1.0 1 \
  "images/v-deeper/image.yaml has unsupported YAML: line 4" "is indented deeper than the line above it" < "$IN"
{ printf '%s\n' 'name: v-dedent' 'support:' '    status: stable' '  eol: x'; good_tail; } > "$IN"
yaml_case "(v6) a key indented between two levels" v-dedent 1.0 1 \
  "images/v-dedent/image.yaml has unsupported YAML: line 4" "does not line up with the keys or items above it" < "$IN"
{ printf '%s\n' 'name: v-item' '- a'; good_tail; } > "$IN"
yaml_case "(v7) a sequence item where a key is expected" v-item 1.0 1 \
  "images/v-item/image.yaml has unsupported YAML: line 2" 'is not a "key: value" line, but the mapping above continues here' < "$IN"
{ printf '%s\n' 'name: v-seqkey' 'owners:' '  - a' '  b: c'; good_tail; } > "$IN"
yaml_case "(v8) a key where a sequence item is expected" v-seqkey 1.0 1 \
  "images/v-seqkey/image.yaml has unsupported YAML: line 4" 'is not a "- " item, but the sequence above continues here' < "$IN"
# A plain line at the same column as the key whose value it follows does not continue that
# value (only a deeper line would): PyYAML raises ScannerError (could not find expected ':').
{ printf '%s\n' 'name: v-keycont'; good_tail; printf '%s\n' 'note:' '  b: x' '  y'; } > "$IN"
yaml_case "(v12) a plain line at its key's column after the key's value" v-keycont 1.0 1 \
  "images/v-keycont/image.yaml has unsupported YAML: line 10" 'is not a "key: value" line, but the mapping above continues here' < "$IN"
# Guards: indentless sequences, mappings in sequence items, an empty item with its value below,
# and a plain value continued on more-indented lines (with a blank line), all read by PyYAML
# with the same base.
yaml_case "(v9) valid nesting and a multi-line plain value outside base:" v-ok 1.0 0 \
  "PASS: images/v-ok/Containerfile" <<'EOF'
name: v-ok
description: Jupyter base-notebook on UBI9
  (JupyterLab + Notebook)

  more text
owners:
- nq-rdl/platform
- nq-rdl/data-engineering
extra:
  - name: a
    url: https://x.example:443/y
  - name: b
    list:
    - c
    -
      d
  -
    - e
base:
  registry: ghcr.io
  upstream:
    mirrors:
    - x
  repository: nq-rdl/p
  version: "1.0"
tags:
  - "1.0"
EOF
# A " #" comment ends a plain value (YAML), so a more-indented line after it does not continue
# the value: PyYAML raises ParserError (expected <block end>, but found '<scalar>') for each,
# and so does conftest. The reader kept the value open and passed them all.
{ printf '%s\n' 'name: v-cmtkey'; good_tail; printf '%s\n' 'note: x #c' '  y'; } > "$IN"
yaml_case "(v10a) a key's plain value ended by a comment, then a deeper line" v-cmtkey 1.0 1 \
  "images/v-cmtkey/image.yaml has unsupported YAML: line 9" "is indented deeper than the line above it" < "$IN"
{ printf '%s\n' 'name: v-cmtnext'; good_tail; printf '%s\n' 'note:' '  x #c' '  y'; } > "$IN"
yaml_case "(v10b) a value on its own line ended by a comment" v-cmtnext 1.0 1 \
  "images/v-cmtnext/image.yaml has unsupported YAML: line 10" "is indented deeper than the line above it" < "$IN"
{ printf '%s\n' 'name: v-cmtitem'; good_tail; printf '%s\n' 'list:' '- x #c' '  y'; } > "$IN"
yaml_case "(v10c) a sequence item ended by a comment" v-cmtitem 1.0 1 \
  "images/v-cmtitem/image.yaml has unsupported YAML: line 10" "is indented deeper than the line above it" < "$IN"
{ printf '%s\n' 'name: v-cmtcont'; good_tail; printf '%s\n' 'note: x' '  y #c' '  z'; } > "$IN"
yaml_case "(v10d) a continuation line ended by a comment" v-cmtcont 1.0 1 \
  "images/v-cmtcont/image.yaml has unsupported YAML: line 10" "is indented deeper than the line above it" < "$IN"
# Guard: '#' with no space before it is text, not a comment: PyYAML reads note == "x#1 y".
{ printf '%s\n' 'name: v-hash' 'note: x#1' '  y'; good_tail; } > "$IN"
yaml_case "(v10e) a '#' inside a plain value does not end it" v-hash 1.0 0 "PASS: images/v-hash/Containerfile" < "$IN"

# ---------------------------------------------------------------------------
echo ""
echo "=== (w) plain scalars PyYAML types by YAML 1.1 rules and cannot load -> exit 1 ==="
# PyYAML resolves a plain key or value to a YAML 1.1 type, then fails to construct some: each
# file below raises in yaml.safe_load (ConstructorError or ValueError), anywhere in the file.
# conftest's parser reads them as strings, so lint-all passed them; so did the reader.
value_case "(w1) the plain value = or << (YAML 1.1 value and merge types)" w-eq '%s' \
  "has the plain value = or <<" '=' '<<' '='
value_case "(w2) a 0b or 0x integer with no digits" w-radix '%s' \
  "has a plain 0b or 0x integer with no digits" '0b_' '-0x__' '+0b_'
# Invalid dates and times: month 13, February 30, year 0, second 60, hour 24, a +99 hours offset.
# Valid ones FAIL too (fail-closed): the reader does not check calendars, and a plain value folded
# over lines can become one (w4). So does any plain scalar that starts with a date (YYYY-M-D)
# and then T, a space or nothing, which PyYAML may read as a string.
value_case "(w3) plain values that start with a date" w-date '%s' \
  "starts with a date (YYYY-M-D)" '2026-13-45' '2026-02-30' '0000-01-01' '2026-01-01T00:00:60' \
  '2026-1-1 24:00:00' '2026-01-01 00:00:00 +99' '2026-06-01' '2026-06-01 release' '2026-6-1'
# "2026-1-1" alone is a string to PyYAML, but folded with "24:00:00" it is a time (ValueError).
{ printf '%s\n' 'name: w-fold' 'note: 2026-1-1' '  24:00:00'; good_tail; } > "$IN"
yaml_case "(w4) a plain value starting with a date, continued on the next line" w-fold 1.0 1 \
  "images/w-fold/image.yaml has unsupported YAML: line 2" "starts with a date (YYYY-M-D)" < "$IN"
# Python's int() refuses a decimal integer of more than 4300 digits (ValueError), underscores
# and a sign aside; sexagesimal (base 60) parts count from the first one.
d4300=$(head -c 4300 /dev/zero | tr '\0' 1)
value_case "(w5) a plain decimal integer of more than 4300 digits" w-int '%s' \
  "has a plain integer of more than 4300 digits" "${d4300}1" "1_${d4300}" "-${d4300}1" "${d4300}1:30" \
  "+${d4300}1"
{ printf '%s\n' 'name: w-key' '2026-13-45: x'; good_tail; } > "$IN"
yaml_case "(w6) a key that starts with a date" w-key 1.0 1 \
  "images/w-key/image.yaml has unsupported YAML: line 2" "starts with a date (YYYY-M-D)" < "$IN"
{ printf '%s\n' 'name: w-keyradix' '0x_: x'; good_tail; } > "$IN"
yaml_case "(w6b) a key that is a 0x integer with no digits" w-keyradix 1.0 1 \
  "images/w-keyradix/image.yaml has unsupported YAML: line 2" "has a plain 0b or 0x integer with no digits" < "$IN"
# Guard: near misses PyYAML loads (as strings, or numbers it can build): 0b, 0x, 0b_1, 0_, a0x_, ==,
# <<<, "= x", 1:20, a 4300-digit integer (signed, or ending in a :30 part), a 5000-digit octal or
# hex integer (Python's limit is for decimal only), a long float, and date-like text that does not
# start with YYYY-M-D.
{
  printf '%s\n' 'name: w-ok' 'notes:' '- 0b' '- 0x' '- 0b_1' '- 0_' '- a0x_' '- ==' '- <<<' '- = x' '- 1:20'
  printf -- '- %s\n' "$d4300" "-$d4300" "${d4300%?}:30" "0$(head -c 5000 /dev/zero | tr '\0' 7)" \
    "0x$(head -c 5000 /dev/zero | tr '\0' f)" "$d4300$d4300.5" '2026-06' '2026.06.01' '12026-06-01' \
    'v2026-06-01' 'x 2026-06-01' '2026-1-1x'
  good_tail
} > "$IN"
yaml_case "(w7) near misses PyYAML loads" w-ok 1.0 0 "PASS: images/w-ok/Containerfile" < "$IN"

# ---------------------------------------------------------------------------
echo ""
echo "=== (x) PyYAML loader limits: a key over 1024 characters, deep nesting -> exit 1 ==="
# YAML caps an implicit (plain) key at 1024 characters: PyYAML raises ScannerError (mapping values
# are not allowed here) on a longer one, at the top level, in the base: block or in an item.
k1024=$(head -c 1024 /dev/zero | tr '\0' k)
{ printf '%s\n' 'name: x-key' "${k1024}k: x"; good_tail; } > "$IN"
yaml_case "(x1) a top-level key of 1025 characters" x-key 1.0 1 \
  "images/x-key/image.yaml has unsupported YAML: line 2" "has a key of more than 1024 characters" < "$IN"
{ printf '%s\n' 'name: x-keyblk' 'base:' "  ${k1024}k: x" '  registry: ghcr.io' '  repository: nq-rdl/p' '  version: "1.0"'; } > "$IN"
yaml_case "(x2) a 1025-character key in the base: block" x-keyblk 1.0 1 \
  "images/x-keyblk/image.yaml has an unsupported base layout: line 3" "has a key of more than 1024 characters" < "$IN"
{ printf '%s\n' 'name: x-keyitem' 'list:' "- ${k1024}k: x"; good_tail; } > "$IN"
yaml_case "(x3) a 1025-character key in a sequence item" x-keyitem 1.0 1 \
  "images/x-keyitem/image.yaml has unsupported YAML: line 3" "has a key of more than 1024 characters" < "$IN"
# PyYAML composes and constructs nested blocks recursively and raises RecursionError at about 490
# levels. The reader FAILs from 101 open blocks (the root mapping counts), far below that
# (fail-closed: PyYAML loads (x4) and (x5)).
dashes() { head -c "$1" /dev/zero | tr '\0' '-' | sed 's/-/- /g'; }
{ printf '%s\n' 'name: x-deep' 'deep:' "$(dashes 100)x"; good_tail; } > "$IN"
yaml_case "(x4) 101 nested blocks" x-deep 1.0 1 \
  "images/x-deep/image.yaml has unsupported YAML: line 3" "nests more than 100 blocks deep" < "$IN"
{
  printf '%s\n' 'name: x-deepmap' 'deep:'
  i=1; while [ "$i" -le 100 ]; do printf '%*sk:\n' "$i" ''; i=$((i + 1)); done
  printf '%*sx\n' 101 ''
  good_tail
} > "$IN"
yaml_case "(x5) 101 nested mappings, one key per line" x-deepmap 1.0 1 \
  "images/x-deepmap/image.yaml has unsupported YAML: line 102" "nests more than 100 blocks deep" < "$IN"
# Guards: a 1024-character key (top level and in an item) and 100 open blocks, which PyYAML loads.
{ printf '%s\n' 'name: x-ok' "${k1024}: x" 'list:' "- ${k1024}: x" 'deep:' "$(dashes 99)x"; good_tail; } > "$IN"
yaml_case "(x6) a 1024-character key and 100 nested blocks" x-ok 1.0 0 "PASS: images/x-ok/Containerfile" < "$IN"

# ---------------------------------------------------------------------------
echo ""
echo "=== (y) rules an operator mutation sweep found unpinned ==="
# A sweep of single-point mutants of read_base found rules no case pinned. Each case below fails
# against at least one such mutant. (y1)-(y17): the mutant passes a file that PyYAML rejects, or
# reads with no top-level base. (y18)-(y20) pin fail-closed rules that PyYAML is looser than, and
# (y21)-(y26) pin a message where another rule would also FAIL the file. (y27) is a guard.
{ printf '%s\n' 'name: y-doc' '---'; good_tail; } > "$IN"
yaml_case "(y1) --- after a top-level key with a value" y-doc 1.0 1 \
  "images/y-doc/image.yaml has unsupported YAML: line 2" "is a YAML document marker" < "$IN"
{ printf '%s\n' '... ---' 'name: y-docend'; good_tail; } > "$IN"
yaml_case "(y2) '... ---' as the first line" y-docend 1.0 1 \
  "images/y-docend/image.yaml has unsupported YAML: line 1" "is a YAML document marker" < "$IN"
{ printf '%s\n' '--- x' 'name: y-docval'; good_tail; } > "$IN"
yaml_case "(y3) '--- x' as the first line" y-docval 1.0 1 \
  "images/y-docval/image.yaml has unsupported YAML: line 1" "is a YAML document marker" < "$IN"
# The first line must be a key at column 0: PyYAML rejects each of these files (ParserError, or
# ScannerError for the plain text).
{ printf '%s\n' '  name: y-top1'; good_tail; } > "$IN"
yaml_case "(y4) an indented first key" y-top1 1.0 1 \
  "images/y-top1/image.yaml has unsupported YAML: line 1" 'is not a top-level "key: value" line' < "$IN"
{ printf '%s\n' '- name: y-top2'; good_tail; } > "$IN"
yaml_case "(y5) a sequence item as the first line" y-top2 1.0 1 \
  "images/y-top2/image.yaml has unsupported YAML: line 1" 'is not a top-level "key: value" line' < "$IN"
{ printf '%s\n' 'y-top3'; good_tail; } > "$IN"
yaml_case "(y6) plain text as the first line" y-top3 1.0 1 \
  "images/y-top3/image.yaml has unsupported YAML: line 1" 'is not a top-level "key: value" line' < "$IN"
# "- " or a lone "-" after a key's ": ": PyYAML raises (sequence entries are not allowed here).
{ printf '%s\n' 'name: y-dash1' 'note: - x'; good_tail; } > "$IN"
yaml_case "(y7) a value starting with '- '" y-dash1 1.0 1 \
  "images/y-dash1/image.yaml has unsupported YAML: line 2" "starts with a YAML indicator" < "$IN"
{ printf '%s\n' 'name: y-dash2' 'note: -'; good_tail; } > "$IN"
yaml_case "(y8) the value '-'" y-dash2 1.0 1 \
  "images/y-dash2/image.yaml has unsupported YAML: line 2" "starts with a YAML indicator" < "$IN"
# An empty " #" comment ends a plain value too (PyYAML: ParserError on the deeper line).
{ printf '%s\n' 'name: y-cmt'; good_tail; printf '%s\n' 'note: x #' '  y'; } > "$IN"
yaml_case "(y9) a plain value ended by an empty comment, then a deeper line" y-cmt 1.0 1 \
  "images/y-cmt/image.yaml has unsupported YAML: line 9" "is indented deeper than the line above it" < "$IN"
# A ' after a closing " is text after the string (PyYAML: ScannerError), not a '' quote pair.
value_case "(y10) a single quote after a double-quoted string" y-qq '%s' \
  "has text after a quoted string" "\"x\"'y\"" "\"x\"''\"" "\"a\"'b\""
# PyYAML raises on each: a block scalar header with text after it, an alias to no anchor.
value_case "(y11) a block scalar header with text after it" y-bs '%s' \
  "has a block scalar (| or >)" '|x' '|-x' '|1 x'
value_case "(y12) an alias as a value" y-alias '%s' \
  "has an anchor (&), alias (*) or tag (!)" '*a' '*b x' '*'
# A line at an empty item's own column is not its value (PyYAML: ScannerError); an item at
# column 0 under a nested key does not line up (PyYAML: ParserError).
{ printf '%s\n' 'name: y-item'; good_tail; printf '%s\n' 'list:' '  -' '  y'; } > "$IN"
yaml_case "(y13) a plain line at an empty item's column" y-item 1.0 1 \
  "images/y-item/image.yaml has unsupported YAML: line 10" 'is not a "- " item, but the sequence above continues here' < "$IN"
{ printf '%s\n' 'name: y-under'; good_tail; printf '%s\n' 'x:' '  a:' '- y'; } > "$IN"
yaml_case "(y14) an item at column 0 after a nested key" y-under 1.0 1 \
  "images/y-under/image.yaml has unsupported YAML: line 10" 'is not a "key: value" line, but the mapping above continues here' < "$IN"
# A quoted value does not continue on deeper lines (PyYAML: ParserError), even after a plain one.
{ printf '%s\n' 'name: y-qcont' 'note: "x"' '  y'; good_tail; } > "$IN"
yaml_case "(y15) a deeper line after a quoted value" y-qcont 1.0 1 \
  "images/y-qcont/image.yaml has unsupported YAML: line 3" "is indented deeper than the line above it" < "$IN"
# A byte order mark is dropped only at the start of the file: elsewhere PyYAML keeps U+FEFF, so
# the keys below are "ba<U+FEFF>se" and "<U+FEFF>base", and there is no top-level base.
bom=$(printf '\357\273\277')
{ printf '%s\n' "ba${bom}se:" '  registry: ghcr.io' '  repository: nq-rdl/p' '  version: "1.0"'; } > "$IN"
yaml_case "(y16) a byte order mark inside the first line's key" y-bom1 1.0 1 \
  "images/y-bom1/image.yaml has unsupported YAML: line 1" < "$IN"
{ printf '%s\n' 'name: y-bom2' "${bom}base:" '  registry: ghcr.io' '  repository: nq-rdl/p' '  version: "1.0"'; } > "$IN"
yaml_case "(y17) a byte order mark at the start of line 2" y-bom2 1.0 1 \
  "images/y-bom2/image.yaml has unsupported YAML: line 2" < "$IN"
# Fail-closed: PyYAML reads a "#" right after a closing quote as a comment, and folds a deeper
# "- " or quoted line into a plain value ("x - y", "x \"y\""); the reader FAILs them all.
value_case "(y18) a # right after a closing quote (fail-closed)" y-qhash '%s' \
  "has text after a quoted string" '"x"#c' "'x'#c" '"x"#'
{ printf '%s\n' 'name: y-contdash' 'note: x' '  - y'; good_tail; } > "$IN"
yaml_case "(y19) a deeper '- ' line after a plain value (fail-closed)" y-contdash 1.0 1 \
  "images/y-contdash/image.yaml has unsupported YAML: line 3" "is indented deeper than the line above it" < "$IN"
{ printf '%s\n' 'name: y-contq' 'note: x' '  "y"'; good_tail; } > "$IN"
yaml_case "(y20) a deeper quoted line after a plain value (fail-closed)" y-contq 1.0 1 \
  "images/y-contq/image.yaml has unsupported YAML: line 3" "is indented deeper than the line above it" < "$IN"
# Messages: an escape YAML rejects at the end of an open string is named as the escape.
value_case "(y21) a bad escape ending an open double-quoted string" y-escend '"%s' \
  "has a double-quoted string with an escape YAML rejects" 'a\q' '\E' "\\'"
{ printf '%s\n' 'name: y-seqkey'; good_tail; printf '%s\n' 'list:' '- - a' '  k: v'; } > "$IN"
yaml_case "(y22) a key at a nested item's column" y-seqkey 1.0 1 \
  "images/y-seqkey/image.yaml has unsupported YAML: line 10" 'is not a "- " item, but the sequence above continues here' < "$IN"
{ printf '%s\n' 'name: y-sqbase'; good_tail; printf '%s\n' "'base': x"; } > "$IN"
yaml_case "(y23) a later single-quoted base key" y-sqbase 1.0 1 \
  "images/y-sqbase/image.yaml has an unsupported base layout: line 8" 'is not a bare "base:" line' < "$IN"
{ printf '%s\n' 'name: y-basecmt' 'base: x # base:' '  registry: ghcr.io' '  repository: nq-rdl/p' '  version: "1.0"'; } > "$IN"
yaml_case "(y24) base: with a value and a comment ending in base:" y-basecmt 1.0 1 \
  "images/y-basecmt/image.yaml has an unsupported base layout: line 2" 'is not a bare "base:" line' < "$IN"
{ printf '%s\n' 'name: y-noversion' 'base:' '  registry: ghcr.io' '  repository: nq-rdl/p' '  version:' 'tags:' '  - "1.0"'; } > "$IN"
yaml_case "(y25) an empty base.version" y-noversion 1.0 1 \
  "images/y-noversion/image.yaml lacks base.version" < "$IN"
{ printf '%s\n' 'name: y-multi' 'base:' '  registry: ghcr.io' '    io' '  registry: x' '  repository: nq-rdl/p' '  version: "1.0"'; } > "$IN"
yaml_case "(y26) a multi-line base value, then a repeated key" y-multi 1.0 1 \
  "images/y-multi/image.yaml base.registry has an unsupported multi-line value" < "$IN"
# Guard: what PyYAML loads, at the edge of rules the mutants made stricter: an empty comment
# after ---, a base: line, a quoted string and a value, a "#" line, "---" and "- " inside text,
# a value continued with = << and a date, trailing spaces, \u0D80 and \U00000D80 (not
# surrogates), and UTF-8 from U+0800, U+D000, U+50000 and U+100000.
{
  printf '%s\n' '--- #' 'name: y-ok' '#' 'description: a --- b - c' 'note: x' '  =' '  <<' '  2026-13-45'
  printf '%s\n' 'quoted: "x" #' 'other:' '  ---' 'esc: "\u0D80\U00000D80"'
  printf 'text: \340\240\200 \355\200\200 \361\220\200\200 \364\200\200\200\n'
  printf '%s\n' 'base: #' '  registry: ghcr.io #' '  repository: nq-rdl/p   ' '  version: "1.0"' 'tags:' '  - "1.0"'
} > "$IN"
yaml_case "(y27) near misses of the rules above" y-ok 1.0 0 "PASS: images/y-ok/Containerfile" < "$IN"

# ---------------------------------------------------------------------------
echo ""
echo "=== (z) the ends of the ranges in read_base's bracket expressions -> exit 1 ==="
# A second mutation sweep also changed the bounds inside bracket expressions: the digit classes of
# the date and 4300-digit rules, and the octal byte ranges of the control-character and UTF-8
# rules. 169 of its mutants passed the suite; 60 of those (58, plus 2 it had not run) made the
# check pass a file PyYAML rejects (see the header). Each case below tests one rule at the ends of its ranges, and fails against
# those mutants; (z5) and (z6) pin the surrogate rule's hex forms and the inner end of each range.
# byte_case <label> <name> <message> <printf escape>...: like value_case, for bytes. Line 8 of each
# image, a comment after the base: block, holds the bytes one escape stands for; printf makes them
# from the escape text, so no raw byte goes through the shell.
byte_case() {
  local label="$1" name="$2" msg="$3" i=0 e
  local -a want
  shift 3; want=()
  reset_images
  for e in "$@"; do
    i=$((i + 1))
    make_chained "$name$i" "ghcr.io/nq-rdl/p:1.0@${D1}"
    # shellcheck disable=SC2059  # the escape is part of the format, by design
    { printf 'name: %s%s\n' "$name" "$i"; good_tail; printf "# $e\\n"; } > "$IN"
    make_yaml "$name$i" < "$IN"
    want+=("images/$name$i/image.yaml has unsupported YAML: line 8")
  done
  run_check
  expect "$label" 1 "${want[@]}"
  if [ "$(grep -cF -- "$msg" <<<"$OUTPUT")" -ne "$i" ]; then
    fail_case "$label: not every image FAILs with '$msg'"
  else
    pass_case "$label: every image FAILs with '$msg'"
  fi
}
# PyYAML raises ValueError on each: no February 30 in 1999 or 9999, no September 31, October 32 or
# February 29 in 2026, no hour 25. A one-digit month or day makes a date only with a time after it.
value_case "(z1) invalid dates with a 9 or a 0 in each digit, and a lower-case t" z-date '%s' \
  "starts with a date (YYYY-M-D)" '1999-02-30' '9999-02-30' '2026-9-31 1:00:00' '2026-10-32' \
  '2026-09-31' '2026-02-9 25:00:00' '2026-02-29' '2026-01-01t25:00:00'
# Every digit counts towards the 4300 (0 and 9 too, not only the 1 of (w5)), and a sexagesimal part
# is :0 to :59, with one digit or two. Python's int() raises ValueError on each.
z4300=$(printf '%s' "$d4300" | tr 1 0)
n4301=$(printf '%s' "${d4300}1" | tr 1 9)
value_case "(z2) 4301-digit integers of 0s or 9s, and each end of a sexagesimal part" z-int '%s' \
  "has a plain integer of more than 4300 digits" "1$z4300" "$n4301" "${d4300}1:05" "${d4300}1:50" \
  "${d4300}1:59" "${d4300}1:5"
# PyYAML rejects each (special characters are not allowed): U+0001, U+0008, VT (U+000B), U+000E,
# U+001F, DEL, U+0080, U+009F and U+FFFF. (u2)-(u4) test only FF, U+0092 and U+FFFE.
byte_case "(z3) control characters at each end of each byte range" z-ctl \
  "has a control or other non-printable character" \
  '\001' '\010' '\013' '\016' '\037' '\177' '\302\200' '\302\237' '\357\277\277'
# PyYAML cannot decode any of these (ReaderError): a lone continuation byte, an overlong form (C1 BF,
# E0 9F BF, F0 8F BF BF), a lead byte before another lead or the line end, a surrogate (ED A0 80),
# a code point above 10FFFF (F4 90 80 80, F5 80 80 80), and each form of 2 to 4 bytes with an
# ASCII byte in place of each continuation byte. (u5) tests only FF.
byte_case "(z4) invalid UTF-8 at the edges of each sequence form" z-utf8 "is not valid UTF-8" \
  '\200' '\277' '\301\277' '\302\300' '\342\200' '\302A' '\340\237\277' '\340A\200' '\340\240A' \
  '\341A\200' '\341\200A' '\355\240\200' '\355A\200' '\355\200A' '\360\217\277\277' '\360A\200\200' \
  '\360\220A\200' '\360\220\200A' '\361A\200\200' '\361\200A\200' '\361\200\200A' '\364A\200\200' \
  '\364\200A\200' '\364\200\200A' '\364\220\200\200' '\365\200\200\200'
# Surrogate escapes in the forms (p12) leaves out: \u with D9 or an upper-case DA-DF, \U with a
# lower-case d, D8, D9 or a lower-case da-df (fail-closed, as (p12)).
esc_case "(z5) surrogate escapes in each hex form (fail-closed)" '\uD9FF' '\uDA00' '\udBff' \
  '\U0000D800' '\U0000d9FF' '\U0000Dbff'
# Guard: the inner end of these ranges, and of the key and --- rules, which PyYAML loads: keys with
# upper case, _ . - and digits; two spaces before the comment after ---; \U with an upper- and a
# lower-case hex digit in its range part; a 4300-digit integer with a sexagesimal part (only the
# first part counts) and a :60 part (not an integer to YAML 1.1, so a string); and UTF-8 at the
# lowest and highest byte of each sequence form (U+00A0, U+00C0, U+07FF, U+0800, U+0FFF, U+1000,
# U+CFFF, U+D7FF, U+E000, U+FFBF, U+FFFD, U+10000, U+3FFFF, U+40000, U+FFFFF, U+100000, U+10FFFF).
{
  printf '%s\n' '---  # c' 'name: z-ok' 'Key: x' '_k: x' 'kEy: x' 'k.v: x' 'k-1: x' '9k: x'
  printf '%s\n' 'esc: "\U000F0000\U000f0000"' "n1: ${d4300}:30" "n2: ${d4300}1:60"
  printf 'text: \302\240 \303\200 \337\277 \340\240\200 \340\277\277 \341\200\200 \354\277\277'
  printf ' \355\237\277 \356\200\200 \357\276\277 \357\277\275 \360\220\200\200 \360\277\277\277'
  printf ' \361\200\200\200 \363\277\277\277 \364\200\200\200 \364\217\277\277\n'
  good_tail
} > "$IN"
yaml_case "(z6) the inner end of each range, which PyYAML loads" z-ok 1.0 0 "PASS: images/z-ok/Containerfile" < "$IN"

# ---------------------------------------------------------------------------
echo ""
echo "=================================================================="
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
echo "=================================================================="
if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi
exit 0
