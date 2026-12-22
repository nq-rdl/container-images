#!/usr/bin/env bash
# Offline, hermetic test suite for scripts/repin-chained-base.sh.
#
# Design mirrors tests/test-chained-bases-reachable.sh: each case runs the REAL script from a
# temporary sandbox with a stub `crane` executable on PATH. The stub logs every call and dispatches
# on the subcommand; per-case environment variables pick its answers (CRANE_MODE for
# `crane digest`, MANIFEST_MODE for `crane manifest`). A fake repo layout with realistic
# Containerfile fixtures (ARG BASE_CONTAINER + BOOTSTRAP PLACEHOLDER comment blocks copied from the
# actual jamovi files) and a sibling image.yaml is created in the sandbox so the script sees a
# plausible images/ tree without any network activity.
#
# TDD: these cases MUST fail against the original script and pass after the fixes:
#   (b) crane DENIED error  — original classifies as bootstrap skip instead of auth failure
#   (c) new digest          — original does not update the BOOTSTRAP PLACEHOLDER comment
#   (e) empty stdout        — original does not guard; rewrites a broken ARG line
#   (f) garbage stdout      — original does not guard; rewrites a broken ARG line
#   (g) path normalisation  — original appends /Containerfile twice, silently skipping the image
#   (i) network error       — original classifies as bootstrap skip and exits 0
#
# Cases that should already pass in the original (kept for regression):
#   (a) MANIFEST_UNKNOWN    — bootstrap SKIP, exit 0
#   (d) already-pinned      — OK, file byte-identical
#   (h) no @sha256: in val  — SKIP, exit 0
#
# Cases that exercise behavior introduced by the fixed script (meaningless pre-fix):
#   (j) bespoke comment     — digest repinned, non-matching comment preserved, NOTE emitted
#   (k) byte-0 comment      — comment rewrite injects no leading blank line at file start
#
# Platform-coverage gate (#49), written before the gate existed. Against the script without it,
# every refusal case below rewrote the file and exited 0, (s) saw no manifest call and (w) ran
# without jq (39 passed, 47 failed); (r1), (t) and (u) passed before and after:
#   (l) index misses a declared platform  (m) single-platform manifest  (n) empty index
#   (o) crane manifest fails              (p) image.yaml missing        (q) flow-sequence platforms
#   (q2) quoted/spaced platforms key      (q3) anchored, quoted flow or duplicate platforms key
#   (q4) an image.yaml layout declared_platforms does not follow (anchor/tag on the key, ...)
#   (r) no platforms: key -> linux/amd64  (s) manifest fetched as repo@digest, never repo:tag@digest
#   (t) two platforms, arm64 as arm64/v8  (u) already pinned -> no manifest call
#   (v) one image refused, another repinned in the same run (exit 1)
#   (w) jq missing -> refused before any registry call
#   (x) linux/arm (= arm/v7) not covered by arm/v6   (y) attestation-only index
#   (z1) malformed image.yaml platform  (z2) malformed index platform  (z3) jq fails in the comparison
# Mutation evidence (temporary copy, not committed): `if [ -n "$missing" ]` -> `if false` in the
# script turns (l), (r2), (v) and (x) red. (z1)-(z3) were added after review as characterization
# tests of the already-correct refusal of a failing missing_platforms: with its call mutated to
# `missing=$(missing_platforms ... 2>/dev/null || true)` the suite went 86 passed, 12 failed (all
# of (z1)-(z3); before they existed that mutant survived). Since index_platforms validates each
# platform component (PR #122), (z2)'s malformed entry is refused there, before the comparison, and
# (z2) asserts that refusal: the index is blamed, and the file is still left untouched.
# (q2)-(q3) were added after review (PR #123): against the image.yaml reader that knew only a
# plain `platforms:` key the suite went 109 passed, 23 failed. It read the quoted and spaced keys
# of (q2) as "no key", so the linux/amd64 default let an index without the declared linux/arm64
# through (REPIN, exit 0); it repinned the quoted flow list and the duplicate key of (q3) the same
# way, and refused the anchored list only with a message that did not name the line.
# (q4) came with the second review (the verifier's cases: an anchor or tag on the key, a flow
# mapping on the `---` line, an indented root mapping, an escaped quoted key; plus an LS line break
# and a multi-line quoted value). Against the reader that only knew more key spellings the suite
# went 133 passed, 35 failed: it repinned all seven onto an index that lacks a platform yq reads.
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/scripts/repin-chained-base.sh"
[ -f "$SCRIPT" ] || { echo "ERROR: script not found: $SCRIPT"; exit 1; }

# ---------------------------------------------------------------------------
# Shared sandbox setup
# ---------------------------------------------------------------------------
SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

# Realistic ARG BASE_CONTAINER default lines from the actual jamovi Containerfiles (used verbatim
# so the extraction regexes in the script are exercised on real-looking input).
PLACEHOLDER_DIGEST="sha256:0000000000000000000000000000000000000000000000000000000000000000"
REAL_OLD_DIGEST="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
NEW_DIGEST="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

# The BOOTSTRAP PLACEHOLDER comment block as it appears in images/jamovi-deps-ubi9/Containerfile
# and images/jamovi-ubi9/Containerfile. The script (after F6) must replace this wording when it
# performs a successful repin. We embed a realistic multi-line block so we can assert the exact
# transformation.
# shellcheck disable=SC2016  # the '"'"'s below is a literal apostrophe inside a single-quoted multi-line string;
# the apostrophe is shell-escaped (close-'  open-"  apostrophe  close-"  open-'), not a variable.
PLACEHOLDER_COMMENT_BLOCK='# ARG BASE_CONTAINER default: a BOOTSTRAP PLACEHOLDER digest. r-base-ubi9 is not published yet,
# so its tag is unresolvable and tests/test-chained-bases-reachable.sh bootstrap-SKIPs this pin
# (authenticated GHCR returns MANIFEST_UNKNOWN). A follow-up repin PR replaces the placeholder
# with the real digest after the chain'"'"'s first publish. In a bake build the docker-bake.hcl
# `contexts` + `args` wiring overrides this with the in-graph r-base target, so the digest below
# is never resolved from the registry.'

# ---------------------------------------------------------------------------
# Helper: create a minimal fake images/<x>/Containerfile, plus a sibling image.yaml that declares
# linux/amd64 (as every chained image does). Cases that need another image.yaml overwrite or
# delete it with make_yaml / rm.
# $1 = image dir name under sandbox/images/
# $2 = ARG BASE_CONTAINER value  (full: "repo:tag@sha256:hex" or placeholder form)
# $3 = include BOOTSTRAP PLACEHOLDER comment? ("yes" or "no")
# ---------------------------------------------------------------------------
make_cf() {
  local img_name="$1" base_val="$2" with_comment="${3:-yes}"
  local dir="$SANDBOX/images/$img_name"
  mkdir -p "$dir"
  make_yaml "$img_name" linux/amd64
  {
    printf '# syntax=docker/dockerfile:1.7\n'
    printf '#\n'
    printf '# Test chained image.\n'
    if [ "$with_comment" = "yes" ]; then
      printf '%s\n' "$PLACEHOLDER_COMMENT_BLOCK"
    fi
    printf 'ARG BASE_CONTAINER=%s\n' "$base_val"
    printf '# hadolint ignore=DL3026\n'
    # shellcheck disable=SC2016  # literal ${BASE_CONTAINER} is intentional — it is Containerfile syntax
    printf 'FROM ${BASE_CONTAINER}\n'
    printf 'LABEL org.opencontainers.image.title="%s"\n' "$img_name"
  } > "$dir/Containerfile"
}

# make_yaml <image dir name> [<platform>...]: image.yaml with a block-list `platforms:` (no
# platform given: no `platforms:` key at all).
make_yaml() {
  local dir="$SANDBOX/images/$1" p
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

# ---------------------------------------------------------------------------
# Stub crane. Every call is appended to $CRANE_LOG as "<subcommand> <args>", then the subcommand
# picks the behaviour:
#   crane digest <ref>     -> selected by CRANE_MODE:
#     absent        -> exit 1; prints "MANIFEST_UNKNOWN: manifest unknown" on stderr
#     denied        -> exit 1; prints "DENIED: denied" on stderr
#     network_error -> exit 1; prints "read tcp: connection refused" on stderr
#     new_digest    -> exit 0; prints NEW_DIGEST on stdout
#     old_digest    -> exit 0; prints REAL_OLD_DIGEST on stdout
#     empty         -> exit 0; prints nothing on stdout
#     garbage       -> exit 0; prints "notahex" on stdout
#   crane manifest <ref>   -> selected by MANIFEST_MODE (default amd64):
#     amd64         -> OCI index: linux/amd64 + an unknown/unknown attestation entry (what every
#                      image this repo publishes to GHCR looks like)
#     arm64         -> OCI index: linux/arm64 + attestation (no amd64)
#     amd64_arm64v8 -> OCI index: linux/amd64, linux/arm64/v8 + attestation
#     amd64_armv6   -> OCI index: linux/amd64, linux/arm/v6 + attestation
#     attest_only   -> OCI index whose only entry is the unknown/unknown attestation
#     bad_platform  -> OCI index whose runnable entry has variant "v1/extra" (a "/" inside a
#                      platform component), which index_platforms refuses as malformed
#     empty         -> OCI index with "manifests": []
#     single        -> a single-platform image manifest (not an index)
#     network_error -> exit 1; prints "connection refused" on stderr
#   any other subcommand   -> exit 98 (an unexpected call fails its case loudly)
# ---------------------------------------------------------------------------
STUB_CRANE="$SANDBOX/bin/crane"
CRANE_LOG="$SANDBOX/crane.log"
mkdir -p "$SANDBOX/bin"
cat > "$STUB_CRANE" <<'STUB'
#!/usr/bin/env bash
# Stub crane: logs every call, then dispatches on the subcommand.
printf '%s\n' "$*" >> "${CRANE_LOG:?CRANE_LOG not set}"
idx() {  # idx <os/arch[/variant]>...: an OCI image index; unknown/unknown is an attestation entry
  local p os arch variant sep="" e=""
  for p in "$@"; do
    IFS=/ read -r os arch variant <<<"$p"
    e+="${sep}{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"digest\":\"${NEW_DIGEST}\",\"size\":1"
    e+=",\"platform\":{\"os\":\"$os\",\"architecture\":\"$arch\"${variant:+,\"variant\":\"$variant\"}}"
    [ "$os/$arch" != unknown/unknown ] || e+=",\"annotations\":{\"vnd.docker.reference.type\":\"attestation-manifest\"}"
    e+="}"; sep=","
  done
  printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[%s]}\n' "$e"
}
case "${1:-}" in
  manifest)
    case "${MANIFEST_MODE:-amd64}" in
      amd64) idx linux/amd64 unknown/unknown; exit 0 ;;
      arm64) idx linux/arm64 unknown/unknown; exit 0 ;;
      amd64_arm64v8) idx linux/amd64 linux/arm64/v8 unknown/unknown; exit 0 ;;
      amd64_armv6) idx linux/amd64 linux/arm/v6 unknown/unknown; exit 0 ;;
      attest_only) idx unknown/unknown; exit 0 ;;
      bad_platform) idx linux/amd64/v1/extra unknown/unknown; exit 0 ;;
      empty) idx; exit 0 ;;
      single)
        printf '%s\n' '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"sha256:1111111111111111111111111111111111111111111111111111111111111111","size":7},"layers":[]}'
        exit 0 ;;
      network_error)
        echo "Get \"https://ghcr.io/v2/\": dial tcp 140.82.112.33:443: connect: connection refused" >&2
        exit 1 ;;
      *) echo "stub crane: unknown MANIFEST_MODE='${MANIFEST_MODE:-}'" >&2; exit 1 ;;
    esac ;;
  digest) ;;
  *) echo "stub crane: unsupported call: crane $*" >&2; exit 98 ;;
esac
case "${CRANE_MODE:-}" in
  absent)
    echo "MANIFEST_UNKNOWN: manifest unknown" >&2
    exit 1 ;;
  denied)
    echo "DENIED: denied" >&2
    exit 1 ;;
  network_error)
    echo "read tcp 127.0.0.1:41234->ghcr.io:443: connection refused" >&2
    exit 1 ;;
  new_digest)
    echo "${NEW_DIGEST:?NEW_DIGEST not set}"
    exit 0 ;;
  old_digest)
    echo "${REAL_OLD_DIGEST:?REAL_OLD_DIGEST not set}"
    exit 0 ;;
  empty)
    exit 0 ;;
  garbage)
    echo "notahex"
    exit 0 ;;
  *)
    echo "stub crane: unknown CRANE_MODE='${CRANE_MODE:-}'" >&2
    exit 1 ;;
esac
STUB
chmod +x "$STUB_CRANE"

# ---------------------------------------------------------------------------
# Test harness
# ---------------------------------------------------------------------------
PASS_COUNT=0
FAIL_COUNT=0
RED_CASES=()   # cases that were red against the original script (TDD artifact — informational)

pass_case() { echo "PASS: $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail_case() { echo "FAIL: $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }

# run_script_rc: invoke the real script from inside SANDBOX with stub crane on PATH.
# Captures combined stdout+stderr in $OUTPUT and exit code in $SCRIPT_EXIT.
# GITHUB_ACTIONS is set from FAKE_GITHUB_ACTIONS (default empty), never inherited, so the suite
# behaves the same on a CI runner (where GITHUB_ACTIONS=true) and locally.
run_script_rc() {
  local rc=0
  OUTPUT=$(
    cd "$SANDBOX"
    PATH="$SANDBOX/bin:$PATH" \
    GITHUB_ACTIONS="${FAKE_GITHUB_ACTIONS:-}" \
    NEW_DIGEST="$NEW_DIGEST" \
    REAL_OLD_DIGEST="$REAL_OLD_DIGEST" \
    CRANE_LOG="$CRANE_LOG" \
      bash "$SCRIPT" "$@" 2>&1
  ) || rc=$?
  SCRIPT_EXIT=$rc
}

# reset_images: wipe images/ and the crane call log so each test gets a clean slate.
reset_images() {
  rm -rf "$SANDBOX/images"
  mkdir -p "$SANDBOX/images"
  : > "$CRANE_LOG"
}

# file_content <image_name>: print the Containerfile for assertions.
file_content() { cat "$SANDBOX/images/$1/Containerfile"; }

# ---------------------------------------------------------------------------
# CASE (a): crane returns MANIFEST_UNKNOWN (absent tag) -> bootstrap SKIP, exit 0, file unchanged.
# This is the primary bootstrap path. The script must treat MANIFEST_UNKNOWN the same way
# tests/test-chained-bases-reachable.sh does: SKIP, not FAIL.
# ---------------------------------------------------------------------------
echo ""
echo "=== (a) MANIFEST_UNKNOWN -> bootstrap SKIP, exit 0 ==="
reset_images
make_cf "test-img-a" "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${PLACEHOLDER_DIGEST}" "yes"
ORIGINAL_CONTENT=$(file_content "test-img-a")
CRANE_MODE=absent run_script_rc "images/test-img-a"
if [ "$SCRIPT_EXIT" -eq 0 ]; then
  # File must be byte-identical (no rewrite on bootstrap skip).
  CURRENT_CONTENT=$(file_content "test-img-a")
  if [ "$CURRENT_CONTENT" = "$ORIGINAL_CONTENT" ]; then
    pass_case "(a) bootstrap SKIP on MANIFEST_UNKNOWN: exit 0, file unchanged"
  else
    fail_case "(a) bootstrap SKIP on MANIFEST_UNKNOWN: file was modified despite bootstrap skip"
  fi
  # Output must say SKIP (not FAIL).
  if echo "$OUTPUT" | grep -qi "SKIP"; then
    pass_case "(a) output contains SKIP keyword"
  else
    fail_case "(a) output does not contain SKIP keyword (got: $OUTPUT)"
  fi
else
  fail_case "(a) bootstrap SKIP on MANIFEST_UNKNOWN: expected exit 0, got exit $SCRIPT_EXIT (output: $OUTPUT)"
fi

# ---------------------------------------------------------------------------
# CASE (b): crane returns DENIED -> non-zero exit, file untouched, output names auth/permission.
# DENIED is NOT a bootstrap condition. The script must fail-closed (non-zero exit) and output
# must NOT call it a bootstrap skip; it must identify the error class (auth, DENIED, permission).
# ---------------------------------------------------------------------------
echo ""
echo "=== (b) DENIED error -> non-zero exit, file untouched, error class named ==="
reset_images
make_cf "test-img-b" "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${PLACEHOLDER_DIGEST}" "yes"
ORIGINAL_CONTENT=$(file_content "test-img-b")
CRANE_MODE=denied run_script_rc "images/test-img-b"
if [ "$SCRIPT_EXIT" -ne 0 ]; then
  pass_case "(b) DENIED: non-zero exit ($SCRIPT_EXIT)"
else
  fail_case "(b) DENIED: expected non-zero exit, got exit 0 (output: $OUTPUT)"
  RED_CASES+=("(b) DENIED -> exit 0 instead of non-zero")
fi
CURRENT_CONTENT=$(file_content "test-img-b")
if [ "$CURRENT_CONTENT" = "$ORIGINAL_CONTENT" ]; then
  pass_case "(b) DENIED: file untouched"
else
  fail_case "(b) DENIED: file was modified despite auth error"
fi
# Output must NOT claim this was a bootstrap condition (e.g. "not published yet (bootstrap)").
# The word "non-bootstrap" in the FATAL summary line is fine — it explicitly says it is NOT
# a bootstrap error. We match for "bootstrap)" or "bootstrap-SKIP" to avoid false positives
# on the "non-bootstrap" summary text.
if echo "$OUTPUT" | grep -qiE 'bootstrap\)|bootstrap-SKIP|not published yet'; then
  fail_case "(b) DENIED: output incorrectly claims bootstrap skip (got: $OUTPUT)"
else
  pass_case "(b) DENIED: output does not claim bootstrap skip"
fi
# Output must name the error class (DENIED, auth, or permission).
if echo "$OUTPUT" | grep -qiE "DENIED|auth|permission|error"; then
  pass_case "(b) DENIED: output names the error class"
else
  fail_case "(b) DENIED: output does not identify the error class (got: $OUTPUT)"
fi

# ---------------------------------------------------------------------------
# CASE (c): crane returns new digest -> file rewritten: digest replaced AND placeholder comment
# updated. Exit 0. This verifies both the digest swap (F1 already worked) and the comment update
# (F6 — the new requirement).
# ---------------------------------------------------------------------------
echo ""
echo "=== (c) New digest -> digest replaced + placeholder comment updated, exit 0 ==="
reset_images
make_cf "test-img-c" "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${PLACEHOLDER_DIGEST}" "yes"
CRANE_MODE=new_digest run_script_rc "images/test-img-c"
if [ "$SCRIPT_EXIT" -eq 0 ]; then
  pass_case "(c) new digest: exit 0"
else
  fail_case "(c) new digest: expected exit 0, got exit $SCRIPT_EXIT (output: $OUTPUT)"
fi
# The new digest must appear in the ARG BASE_CONTAINER line.
if grep -qF "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${NEW_DIGEST}" "$SANDBOX/images/test-img-c/Containerfile"; then
  pass_case "(c) new digest: digest replaced in ARG BASE_CONTAINER line"
else
  fail_case "(c) new digest: new digest NOT found in Containerfile (content: $(file_content test-img-c))"
  RED_CASES+=("(c) digest swap did not produce correct ARG line")
fi
# The placeholder digest must be gone.
if grep -qF "$PLACEHOLDER_DIGEST" "$SANDBOX/images/test-img-c/Containerfile"; then
  fail_case "(c) new digest: placeholder digest still present in file"
else
  pass_case "(c) new digest: placeholder digest removed"
fi
# BOOTSTRAP PLACEHOLDER wording must be gone (replaced by pinned-digest note).
if grep -qi "BOOTSTRAP PLACEHOLDER" "$SANDBOX/images/test-img-c/Containerfile"; then
  fail_case "(c) new digest: BOOTSTRAP PLACEHOLDER comment still present after repin"
  RED_CASES+=("(c) BOOTSTRAP PLACEHOLDER comment not updated (F6 not applied)")
else
  pass_case "(c) new digest: BOOTSTRAP PLACEHOLDER wording removed from comment"
fi
# The replacement comment must mention pinned/published.
if grep -qi "pinned" "$SANDBOX/images/test-img-c/Containerfile"; then
  pass_case "(c) new digest: replacement comment mentions 'pinned'"
else
  fail_case "(c) new digest: replacement comment does not mention 'pinned' (content: $(file_content test-img-c))"
fi
# Output must say REPIN.
if echo "$OUTPUT" | grep -qi "REPIN"; then
  pass_case "(c) new digest: output contains REPIN keyword"
else
  fail_case "(c) new digest: output does not contain REPIN (got: $OUTPUT)"
fi

# ---------------------------------------------------------------------------
# CASE (d): crane returns the already-pinned digest -> 'OK', file byte-identical, exit 0.
# This exercises the idempotent path — running the script a second time after a successful repin
# must be a no-op.
# ---------------------------------------------------------------------------
echo ""
echo "=== (d) Already-pinned digest -> OK, file unchanged, exit 0 ==="
reset_images
make_cf "test-img-d" "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${REAL_OLD_DIGEST}" "no"
ORIGINAL_CONTENT=$(file_content "test-img-d")
CRANE_MODE=old_digest run_script_rc "images/test-img-d"
if [ "$SCRIPT_EXIT" -eq 0 ]; then
  pass_case "(d) already-pinned: exit 0"
else
  fail_case "(d) already-pinned: expected exit 0, got exit $SCRIPT_EXIT (output: $OUTPUT)"
fi
CURRENT_CONTENT=$(file_content "test-img-d")
if [ "$CURRENT_CONTENT" = "$ORIGINAL_CONTENT" ]; then
  pass_case "(d) already-pinned: file byte-identical"
else
  fail_case "(d) already-pinned: file was modified despite already matching (output: $OUTPUT)"
fi
if echo "$OUTPUT" | grep -qi "OK"; then
  pass_case "(d) already-pinned: output contains OK keyword"
else
  fail_case "(d) already-pinned: output does not contain OK (got: $OUTPUT)"
fi

# ---------------------------------------------------------------------------
# CASE (e): crane exit 0 with empty stdout -> non-zero exit, file untouched.
# An empty $new_digest would produce a malformed ARG line; must validate before rewrite.
# ---------------------------------------------------------------------------
echo ""
echo "=== (e) crane exit 0 with empty stdout -> non-zero exit, file untouched ==="
reset_images
make_cf "test-img-e" "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${PLACEHOLDER_DIGEST}" "yes"
ORIGINAL_CONTENT=$(file_content "test-img-e")
CRANE_MODE=empty run_script_rc "images/test-img-e"
if [ "$SCRIPT_EXIT" -ne 0 ]; then
  pass_case "(e) empty stdout: non-zero exit ($SCRIPT_EXIT)"
else
  fail_case "(e) empty stdout: expected non-zero exit, got exit 0 (output: $OUTPUT)"
  RED_CASES+=("(e) empty crane stdout -> exit 0 instead of non-zero")
fi
CURRENT_CONTENT=$(file_content "test-img-e")
if [ "$CURRENT_CONTENT" = "$ORIGINAL_CONTENT" ]; then
  pass_case "(e) empty stdout: file untouched"
else
  fail_case "(e) empty stdout: file was modified despite empty crane output"
  RED_CASES+=("(e) file rewritten with empty digest")
fi

# ---------------------------------------------------------------------------
# CASE (f): crane exit 0 with garbage stdout (not sha256:hex64) -> non-zero exit, file untouched.
# Validates the ^sha256:[0-9a-f]{64}$ guard.
# ---------------------------------------------------------------------------
echo ""
echo "=== (f) crane returns garbage -> non-zero exit, file untouched ==="
reset_images
make_cf "test-img-f" "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${PLACEHOLDER_DIGEST}" "yes"
ORIGINAL_CONTENT=$(file_content "test-img-f")
CRANE_MODE=garbage run_script_rc "images/test-img-f"
if [ "$SCRIPT_EXIT" -ne 0 ]; then
  pass_case "(f) garbage digest: non-zero exit ($SCRIPT_EXIT)"
else
  fail_case "(f) garbage digest: expected non-zero exit, got exit 0 (output: $OUTPUT)"
  RED_CASES+=("(f) garbage crane stdout -> exit 0 instead of non-zero")
fi
CURRENT_CONTENT=$(file_content "test-img-f")
if [ "$CURRENT_CONTENT" = "$ORIGINAL_CONTENT" ]; then
  pass_case "(f) garbage digest: file untouched"
else
  fail_case "(f) garbage digest: file was modified despite invalid digest format"
  RED_CASES+=("(f) file rewritten with garbage digest")
fi

# ---------------------------------------------------------------------------
# CASE (g): passing 'images/x/Containerfile' is identical to passing 'images/x'.
# The original script appends /Containerfile to any argument unconditionally, so
# images/x/Containerfile becomes images/x/Containerfile/Containerfile — a non-existent path
# that is silently SKIP'd. After F4 the script normalises both forms.
# ---------------------------------------------------------------------------
echo ""
echo "=== (g) 'images/x/Containerfile' path == 'images/x' path ==="
reset_images
make_cf "test-img-g" "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${PLACEHOLDER_DIGEST}" "yes"
# Run with the full /Containerfile path — must repin (new_digest) identically to the dir form.
CRANE_MODE=new_digest run_script_rc "images/test-img-g/Containerfile"
if [ "$SCRIPT_EXIT" -eq 0 ]; then
  pass_case "(g) path normalisation: exit 0"
else
  fail_case "(g) path normalisation: expected exit 0, got exit $SCRIPT_EXIT (output: $OUTPUT)"
  RED_CASES+=("(g) images/x/Containerfile path -> SKIP'd (double /Containerfile append)")
fi
if grep -qF "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${NEW_DIGEST}" "$SANDBOX/images/test-img-g/Containerfile"; then
  pass_case "(g) path normalisation: new digest written when full path given"
else
  fail_case "(g) path normalisation: new digest NOT written for full /Containerfile path (output: $OUTPUT)"
  RED_CASES+=("(g) new digest not written when images/x/Containerfile given")
fi

# ---------------------------------------------------------------------------
# CASE (h): Containerfile whose BASE_CONTAINER has no @sha256: -> SKIP, exit 0.
# The BASE_CONTAINER line is a valid ARG but lacks the @sha256: digest pin. This can happen if a
# Containerfile uses a tag-only reference. The script must skip it with a note, not fail.
# ---------------------------------------------------------------------------
echo ""
echo "=== (h) BASE_CONTAINER without @sha256: -> SKIP, exit 0 ==="
reset_images
make_cf "test-img-h" "ghcr.io/nq-rdl/r-base-ubi9:4.5.0" "no"
ORIGINAL_CONTENT=$(file_content "test-img-h")
CRANE_MODE=absent run_script_rc "images/test-img-h"
if [ "$SCRIPT_EXIT" -eq 0 ]; then
  pass_case "(h) no @sha256:: exit 0"
else
  fail_case "(h) no @sha256:: expected exit 0, got exit $SCRIPT_EXIT (output: $OUTPUT)"
fi
CURRENT_CONTENT=$(file_content "test-img-h")
if [ "$CURRENT_CONTENT" = "$ORIGINAL_CONTENT" ]; then
  pass_case "(h) no @sha256:: file untouched"
else
  fail_case "(h) no @sha256:: file was modified (output: $OUTPUT)"
fi
if echo "$OUTPUT" | grep -qi "SKIP"; then
  pass_case "(h) no @sha256:: output contains SKIP"
else
  fail_case "(h) no @sha256:: output does not contain SKIP (got: $OUTPUT)"
fi

# ---------------------------------------------------------------------------
# CASE (i): network error (not MANIFEST_UNKNOWN, not DENIED) -> non-zero exit, file untouched.
# Any other crane error class must also fail-closed.
# ---------------------------------------------------------------------------
echo ""
echo "=== (i) network error -> non-zero exit, file untouched ==="
reset_images
make_cf "test-img-i" "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${PLACEHOLDER_DIGEST}" "yes"
ORIGINAL_CONTENT=$(file_content "test-img-i")
CRANE_MODE=network_error run_script_rc "images/test-img-i"
if [ "$SCRIPT_EXIT" -ne 0 ]; then
  pass_case "(i) network error: non-zero exit ($SCRIPT_EXIT)"
else
  fail_case "(i) network error: expected non-zero exit, got exit 0 (output: $OUTPUT)"
  RED_CASES+=("(i) network error -> exit 0 instead of non-zero")
fi
CURRENT_CONTENT=$(file_content "test-img-i")
if [ "$CURRENT_CONTENT" = "$ORIGINAL_CONTENT" ]; then
  pass_case "(i) network error: file untouched"
else
  fail_case "(i) network error: file was modified despite network error"
fi

# ---------------------------------------------------------------------------
# CASE (j): comment idempotence — a Containerfile whose comment block does NOT match the
# BOOTSTRAP PLACEHOLDER wording (already repinned, or bespoke comment) is left untouched.
# The digest is still updated; only the unknown comment block is left alone.
# Also verify the NOTE output flags the unmatched comment so the operator knows it was not
# auto-updated.
# ---------------------------------------------------------------------------
echo ""
echo "=== (j) comment idempotence — non-matching comment block left alone ==="
reset_images
# Use 'no' for the placeholder comment; put a bespoke comment instead.
make_cf "test-img-j" "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${PLACEHOLDER_DIGEST}" "no"
# Insert a bespoke (non-matching) comment before the ARG line.
BESPOKE_COMMENT="# ARG BASE_CONTAINER default: a custom note that does not match the template."
BESPOKE_COMMENT="$BESPOKE_COMMENT" perl -pi -e 's/ARG BASE_CONTAINER=/$ENV{BESPOKE_COMMENT}\nARG BASE_CONTAINER=/' \
  "$SANDBOX/images/test-img-j/Containerfile"
CRANE_MODE=new_digest run_script_rc "images/test-img-j"
if [ "$SCRIPT_EXIT" -eq 0 ]; then
  pass_case "(j) bespoke comment: exit 0"
else
  fail_case "(j) bespoke comment: expected exit 0, got exit $SCRIPT_EXIT (output: $OUTPUT)"
fi
# Digest must be updated.
if grep -qF "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${NEW_DIGEST}" "$SANDBOX/images/test-img-j/Containerfile"; then
  pass_case "(j) bespoke comment: digest updated despite non-matching comment"
else
  fail_case "(j) bespoke comment: digest NOT updated (output: $OUTPUT)"
fi
# The bespoke comment must remain intact (not removed or replaced).
if grep -qF "$BESPOKE_COMMENT" "$SANDBOX/images/test-img-j/Containerfile"; then
  pass_case "(j) bespoke comment: non-matching comment preserved"
else
  fail_case "(j) bespoke comment: non-matching comment was modified or removed"
fi
# The script must surface the unmatched comment via its NOTE output, so the operator knows the
# comment was not auto-updated and may need a manual touch-up.
if grep -qF "NOTE: BOOTSTRAP PLACEHOLDER comment not found or already updated" <<<"$OUTPUT"; then
  pass_case "(j) bespoke comment: NOTE about unmatched comment emitted"
else
  fail_case "(j) bespoke comment: missing NOTE about unmatched comment (output: $OUTPUT)"
fi

# ---------------------------------------------------------------------------
# CASE (k): placeholder block at byte 0 of the file — the comment rewrite must not inject a
# spurious leading blank line. make_cf always emits header lines first (as the real jamovi
# Containerfiles do), so this fixture is built manually with the placeholder block as the very
# first line.
# ---------------------------------------------------------------------------
echo ""
echo "=== (k) placeholder block at byte 0 — no leading blank line injected on repin ==="
reset_images
mkdir -p "$SANDBOX/images/test-img-k"
make_yaml "test-img-k" linux/amd64
{
  printf '%s\n' "$PLACEHOLDER_COMMENT_BLOCK"
  printf 'ARG BASE_CONTAINER=%s\n' "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${PLACEHOLDER_DIGEST}"
  # shellcheck disable=SC2016  # literal ${BASE_CONTAINER} is intentional — Containerfile syntax
  printf 'FROM ${BASE_CONTAINER}\n'
} > "$SANDBOX/images/test-img-k/Containerfile"
CRANE_MODE=new_digest run_script_rc "images/test-img-k"
if grep -qF "ghcr.io/nq-rdl/r-base-ubi9:4.5.0@${NEW_DIGEST}" "$SANDBOX/images/test-img-k/Containerfile"; then
  pass_case "(k) byte-0 comment block: digest updated"
else
  fail_case "(k) byte-0 comment block: digest NOT updated (output: $OUTPUT)"
fi
first_char=$(head -c 1 "$SANDBOX/images/test-img-k/Containerfile")
if [ "$first_char" = "#" ]; then
  pass_case "(k) byte-0 comment block: file still starts with the comment (no blank line)"
else
  fail_case "(k) byte-0 comment block: leading blank line injected (first line: '$(head -1 "$SANDBOX/images/test-img-k/Containerfile")')"
  RED_CASES+=("(k) byte-0 comment block -> spurious leading blank line")
fi

# ---------------------------------------------------------------------------
# Platform-coverage gate (#49): before rewriting, the script fetches the NEW digest's manifest
# (by repo@digest) and requires an image index whose runnable platforms cover every platform the
# sibling image.yaml declares (scripts/lib/platforms.sh: declared_platforms, index_platforms,
# missing_platforms). Any failure leaves the file untouched and makes the run exit non-zero.
# ---------------------------------------------------------------------------
REF_TAG="ghcr.io/nq-rdl/r-base-ubi9:4.5.0"
NEW_REF="ghcr.io/nq-rdl/r-base-ubi9@${NEW_DIGEST}"

# assert_refused <label> <image> <original content> [<ERE the output must match>]: the run exited
# non-zero, left the image's Containerfile byte-identical and reported no REPIN for it.
assert_refused() {
  local label="$1" img="$2" orig="$3" re="${4:-}"
  if [ "$SCRIPT_EXIT" -ne 0 ]; then
    pass_case "$label: non-zero exit ($SCRIPT_EXIT)"
  else
    fail_case "$label: expected non-zero exit, got exit 0 (output: $OUTPUT)"
  fi
  if [ "$(file_content "$img")" = "$orig" ]; then
    pass_case "$label: file untouched"
  else
    fail_case "$label: file was modified (content: $(file_content "$img"))"
  fi
  if grep -qF "REPIN: images/$img/Containerfile " <<<"$OUTPUT"; then
    fail_case "$label: output reports a REPIN for images/$img (got: $OUTPUT)"
  else
    pass_case "$label: no REPIN reported"
  fi
  if [ -n "$re" ]; then
    if grep -qE -- "$re" <<<"$OUTPUT"; then
      pass_case "$label: output matches /$re/"
    else
      fail_case "$label: output lacks /$re/ (got: $OUTPUT)"
    fi
  fi
}

# assert_repinned <label> <image>: the run exited 0, wrote the new digest and reported a REPIN.
assert_repinned() {
  local label="$1" img="$2"
  if [ "$SCRIPT_EXIT" -eq 0 ] && grep -qF "ARG BASE_CONTAINER=${REF_TAG}@${NEW_DIGEST}" "$SANDBOX/images/$img/Containerfile" \
     && grep -q '^REPIN:' <<<"$OUTPUT"; then
    pass_case "$label: exit 0, new digest written, REPIN reported"
  else
    fail_case "$label: expected exit 0 + new digest + REPIN, got exit $SCRIPT_EXIT (output: $OUTPUT; content: $(file_content "$img"))"
  fi
}

# manifest_calls: the `crane manifest` calls of the last run, one per line.
manifest_calls() { grep '^manifest ' "$CRANE_LOG" || true; }

echo ""
echo "=== (l) new digest's index lacks a declared platform -> refused ==="
reset_images
make_cf "test-img-l" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
ORIGINAL_CONTENT=$(file_content "test-img-l")
CRANE_MODE=new_digest MANIFEST_MODE=arm64 run_script_rc "images/test-img-l"
assert_refused "(l) index linux/arm64 only, image.yaml linux/amd64" "test-img-l" "$ORIGINAL_CONTENT" \
  "^ERROR: images/test-img-l/Containerfile .*${NEW_REF} missing linux/amd64 \(has: linux/arm64\)"

echo ""
echo "=== (m) new digest is a single-platform manifest, not an index -> refused ==="
reset_images
make_cf "test-img-m" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
ORIGINAL_CONTENT=$(file_content "test-img-m")
CRANE_MODE=new_digest MANIFEST_MODE=single run_script_rc "images/test-img-m"
assert_refused "(m) single-platform manifest" "test-img-m" "$ORIGINAL_CONTENT" "is not a non-empty image index"

echo ""
echo "=== (n) new digest is an empty index -> refused ==="
reset_images
make_cf "test-img-n" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
ORIGINAL_CONTENT=$(file_content "test-img-n")
CRANE_MODE=new_digest MANIFEST_MODE=empty run_script_rc "images/test-img-n"
assert_refused "(n) empty index" "test-img-n" "$ORIGINAL_CONTENT" "is not a non-empty image index"

echo ""
echo "=== (o) crane manifest fails (network) -> refused, fail-closed ==="
reset_images
make_cf "test-img-o" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
ORIGINAL_CONTENT=$(file_content "test-img-o")
CRANE_MODE=new_digest MANIFEST_MODE=network_error run_script_rc "images/test-img-o"
assert_refused "(o) crane manifest connection refused" "test-img-o" "$ORIGINAL_CONTENT" \
  "crane manifest ${NEW_REF} failed: .*connection refused"

echo ""
echo "=== (p) sibling image.yaml missing -> refused before any manifest call ==="
reset_images
make_cf "test-img-p" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
rm "$SANDBOX/images/test-img-p/image.yaml"
ORIGINAL_CONTENT=$(file_content "test-img-p")
CRANE_MODE=new_digest run_script_rc "images/test-img-p"
assert_refused "(p) missing image.yaml" "test-img-p" "$ORIGINAL_CONTENT" "missing sibling image\.yaml"
if [ -z "$(manifest_calls)" ]; then
  pass_case "(p) missing image.yaml: no manifest fetched"
else
  fail_case "(p) missing image.yaml: manifest fetched anyway: $(manifest_calls)"
fi

echo ""
echo "=== (q) image.yaml flow-sequence platforms -> refused (no silent linux/amd64 default) ==="
reset_images
make_cf "test-img-q" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
printf 'name: test\nplatforms: [linux/amd64]\n' > "$SANDBOX/images/test-img-q/image.yaml"
ORIGINAL_CONTENT=$(file_content "test-img-q")
CRANE_MODE=new_digest run_script_rc "images/test-img-q"
assert_refused "(q) flow-sequence platforms" "test-img-q" "$ORIGINAL_CONTENT" \
  "image\.yaml has a 'platforms:' key but none parsed"
if [ -z "$(manifest_calls)" ]; then
  pass_case "(q) flow-sequence platforms: no manifest fetched"
else
  fail_case "(q) flow-sequence platforms: manifest fetched anyway: $(manifest_calls)"
fi

echo ""
echo "=== (q2) quoted or spaced platforms key declaring linux/arm64, index amd64 only -> refused ==="
# Each spelling is the top-level platforms key to YAML (and to yq in build.yml). Read as "no key",
# it would become the linux/amd64 default, which this amd64-only index satisfies.
while IFS='|' read -r label key; do
  reset_images
  make_cf "test-img-q2" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
  printf 'name: test\n%s\n  - linux/amd64\n  - linux/arm64\n' "$key" > "$SANDBOX/images/test-img-q2/image.yaml"
  ORIGINAL_CONTENT=$(file_content "test-img-q2")
  CRANE_MODE=new_digest run_script_rc "images/test-img-q2"
  assert_refused "(q2) $label" "test-img-q2" "$ORIGINAL_CONTENT" \
    "^ERROR: images/test-img-q2/Containerfile .*${NEW_REF} missing linux/arm64 \(has: linux/amd64\)"
done <<'TABLE'
"platforms": (double-quoted key)|"platforms":
'platforms': (single-quoted key)|'platforms':
platforms : (space before the colon)|platforms :
TABLE

echo ""
echo "=== (q3) a platforms key the reader cannot parse -> refused before any manifest call ==="
# label | image.yaml (printf %b) | ERE the output must match
while IFS='|' read -r label body re; do
  reset_images
  make_cf "test-img-q3" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
  printf '%b' "$body" > "$SANDBOX/images/test-img-q3/image.yaml"
  ORIGINAL_CONTENT=$(file_content "test-img-q3")
  CRANE_MODE=new_digest run_script_rc "images/test-img-q3"
  assert_refused "(q3) $label" "test-img-q3" "$ORIGINAL_CONTENT" "^ERROR: images/test-img-q3/Containerfile .*image\.yaml $re"
  if [ -z "$(manifest_calls)" ]; then
    pass_case "(q3) $label: no manifest fetched"
  else
    fail_case "(q3) $label: manifest fetched anyway: $(manifest_calls)"
  fi
done <<'TABLE'
anchored list|name: test\nplatforms: &p\n  - linux/amd64\n  - linux/arm64\n|has a 'platforms:' key but none parsed .*: line 2: platforms: &p$
quoted key, flow sequence|name: test\n"platforms": [linux/amd64, linux/arm64]\n|has a 'platforms:' key but none parsed .*: line 2: "platforms": \[
key twice|platforms:\n  - linux/amd64\n'platforms':\n  - linux/arm64\n|has more than one top-level 'platforms:' key \(lines 1 and 3\)
TABLE

echo ""
echo "=== (q4) an image.yaml layout the reader does not follow -> refused before any manifest call ==="
# YAML (and yq in build.yml) reads a platforms list from each file below that differs from what a
# reader skipping the line would take: linux/amd64 + linux/arm64 for the first six, the
# linux/amd64 default for the rest (the platforms: line is inside a multi-line quoted value or
# [ ] list). Against an index that covers only what that reader takes (MANIFEST_MODE), the script
# must refuse. The last four rows came with the fourth review: a declared_platforms that read the
# `#` of `a#b:` as a comment, took `"a\"` or an unclosed `'` as a closed [ ] item, or allowed text
# after `]`, printed linux/arm64 for them.
# label | MANIFEST_MODE | image.yaml (printf %b) | ERE the output must match after "image.yaml "
while IFS='|' read -r label mode body re; do
  reset_images
  make_cf "test-img-q4" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
  printf '%b' "$body" > "$SANDBOX/images/test-img-q4/image.yaml"
  ORIGINAL_CONTENT=$(file_content "test-img-q4")
  CRANE_MODE=new_digest MANIFEST_MODE=$mode run_script_rc "images/test-img-q4"
  assert_refused "(q4) $label" "test-img-q4" "$ORIGINAL_CONTENT" \
    "^ERROR: images/test-img-q4/Containerfile .*image\.yaml uses an unsupported image\.yaml layout \($re"
  if [ -z "$(manifest_calls)" ]; then
    pass_case "(q4) $label: no manifest fetched"
  else
    fail_case "(q4) $label: manifest fetched anyway: $(manifest_calls)"
  fi
done <<'TABLE'
anchor on the key|amd64|name: test\n&k platforms:\n  - linux/amd64\n  - linux/arm64\n|line 2: &k platforms:\)
tag on the key|amd64|name: test\n!!str platforms:\n  - linux/amd64\n  - linux/arm64\n|line 2: !!str platforms:\)
flow mapping on the --- line|amd64|--- {name: test, platforms: [linux/amd64, linux/arm64]}\n|line 1: --- \{name: test, platforms: \[linux/amd64, linux/arm64\]\}\)
indented root mapping|amd64|  name: test\n  platforms:\n    - linux/amd64\n    - linux/arm64\n|line 1:   name: test\)
escaped double-quoted key|amd64|name: test\n"platform\\x73":\n  - linux/amd64\n  - linux/arm64\n|line 2: "platform\\x73":\)
LS (U+2028) line break inside a line|amd64|name: test\0342\0200\0250platforms: [linux/amd64, linux/arm64]\n|line 1: name: test
multi-line quoted value over a platforms: line|arm64|name: test\ndescription: "a\nplatforms:\n  - linux/arm64\nz: q"\n|line 2: description: "a\)
'#' after a non-space in a nested key|arm64|build:\n  a#b: "x\nplatforms:\n  - linux/arm64\nz: q"\n|line 2:   a#b: "x\)
escaped quote in a [ ] list item|arm64|build:\n  k: ["a\\"]\nplatforms:\n  - linux/arm64\nz: q"]\n|line 2:   k: \["a\\"\]\)
unclosed single-quoted [ ] list item|arm64|build:\n  k: ['b', ']\nplatforms:\n  - linux/arm64\nz: q']\n|line 2:   k: \['b', '\]\)
[ ] list as a nested key|arm64|build:\n  [a]: "x\nplatforms:\n  - linux/arm64\nz: q"\n|line 2:   \[a\]: "x\)
TABLE

echo ""
echo "=== (r) image.yaml without a platforms: key -> linux/amd64 default is checked ==="
reset_images
make_cf "test-img-r" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
make_yaml "test-img-r"
CRANE_MODE=new_digest run_script_rc "images/test-img-r"
assert_repinned "(r1) no platforms: key, index linux/amd64" "test-img-r"
reset_images
make_cf "test-img-r" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
make_yaml "test-img-r"
ORIGINAL_CONTENT=$(file_content "test-img-r")
CRANE_MODE=new_digest MANIFEST_MODE=arm64 run_script_rc "images/test-img-r"
assert_refused "(r2) no platforms: key, index linux/arm64 only" "test-img-r" "$ORIGINAL_CONTENT" "missing linux/amd64"

echo ""
echo "=== (s) manifest fetched by repo@digest (crane rejects repo:tag@digest) ==="
reset_images
make_cf "test-img-s" "${REF_TAG}@${PLACEHOLDER_DIGEST}" "yes"
CRANE_MODE=new_digest run_script_rc "images/test-img-s"
assert_repinned "(s) placeholder pin, index linux/amd64" "test-img-s"
if [ "$(manifest_calls)" = "manifest ${NEW_REF}" ]; then
  pass_case "(s) exactly one manifest call, by repo@digest: crane manifest ${NEW_REF}"
else
  fail_case "(s) expected one 'manifest ${NEW_REF}' call, got: [$(manifest_calls)]"
fi
if grep -qF "manifest ${REF_TAG}@" "$CRANE_LOG"; then
  fail_case "(s) manifest fetched by repo:tag@digest: $(manifest_calls)"
else
  pass_case "(s) no repo:tag@digest manifest call"
fi

echo ""
echo "=== (t) two declared platforms, index covers both (arm64 as arm64/v8) -> repinned ==="
reset_images
make_cf "test-img-t" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
make_yaml "test-img-t" linux/amd64 linux/arm64
CRANE_MODE=new_digest MANIFEST_MODE=amd64_arm64v8 run_script_rc "images/test-img-t"
assert_repinned "(t) linux/amd64 + linux/arm64 vs index amd64 + arm64/v8" "test-img-t"

echo ""
echo "=== (u) already pinned -> no manifest fetched, file unchanged ==="
reset_images
make_cf "test-img-u" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
ORIGINAL_CONTENT=$(file_content "test-img-u")
CRANE_MODE=old_digest MANIFEST_MODE=network_error run_script_rc "images/test-img-u"
if [ "$SCRIPT_EXIT" -eq 0 ] && [ "$(file_content test-img-u)" = "$ORIGINAL_CONTENT" ] && [ -z "$(manifest_calls)" ]; then
  pass_case "(u) already pinned: exit 0, file unchanged, no manifest call"
else
  fail_case "(u) already pinned: exit $SCRIPT_EXIT, manifest calls [$(manifest_calls)] (output: $OUTPUT)"
fi

echo ""
echo "=== (v) one image refused, another repinned in the same run -> exit 1, only the good one written ==="
reset_images
make_cf "test-img-v-ok" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
make_cf "test-img-v-bad" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
make_yaml "test-img-v-bad" linux/amd64 linux/s390x
ORIGINAL_CONTENT=$(file_content "test-img-v-bad")
CRANE_MODE=new_digest run_script_rc
assert_refused "(v) image declaring linux/s390x" "test-img-v-bad" "$ORIGINAL_CONTENT" \
  "^ERROR: images/test-img-v-bad/Containerfile .*missing linux/s390x"
if grep -qF "ARG BASE_CONTAINER=${REF_TAG}@${NEW_DIGEST}" "$SANDBOX/images/test-img-v-ok/Containerfile" \
   && grep -qF "Repinned 1, skipped 0, errors 1." <<<"$OUTPUT"; then
  pass_case "(v) the covered image is still repinned; summary 'Repinned 1, skipped 0, errors 1.'"
else
  fail_case "(v) expected test-img-v-ok repinned and 'Repinned 1, skipped 0, errors 1.' (output: $OUTPUT)"
fi

echo ""
echo "=== (w) jq not on PATH -> refused before any registry call ==="
reset_images
make_cf "test-img-w" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
ORIGINAL_CONTENT=$(file_content "test-img-w")
# Curated PATH: the stub crane plus the tools the script runs, resolved from /usr/bin:/bin first
# so no jq (pixi's or the runner's) is visible.
TOOLBIN="$SANDBOX/toolbin"
mkdir -p "$TOOLBIN"
for t in bash grep sed awk tail dirname mktemp rm cat perl tr; do
  tp=$(PATH=/usr/bin:/bin type -P "$t" || type -P "$t") || { echo "ERROR: '$t' not found"; exit 1; }
  ln -sf "$tp" "$TOOLBIN/$t"
done
rc=0
OUTPUT=$(cd "$SANDBOX" && PATH="$SANDBOX/bin:$TOOLBIN" CRANE_MODE=new_digest NEW_DIGEST="$NEW_DIGEST" \
           CRANE_LOG="$CRANE_LOG" "$BASH" "$SCRIPT" "images/test-img-w" 2>&1) || rc=$?
SCRIPT_EXIT=$rc
assert_refused "(w) jq missing" "test-img-w" "$ORIGINAL_CONTENT" "^ERROR: jq not on PATH"
if [ -s "$CRANE_LOG" ]; then
  fail_case "(w) jq missing: crane was called anyway: $(cat "$CRANE_LOG")"
else
  pass_case "(w) jq missing: no crane call"
fi

echo ""
echo "=== (x) variant-aware: linux/arm (= arm/v7) is not covered by linux/arm/v6 ==="
reset_images
make_cf "test-img-x" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
make_yaml "test-img-x" linux/amd64 linux/arm
ORIGINAL_CONTENT=$(file_content "test-img-x")
CRANE_MODE=new_digest MANIFEST_MODE=amd64_armv6 run_script_rc "images/test-img-x"
assert_refused "(x) linux/arm vs index arm/v6" "test-img-x" "$ORIGINAL_CONTENT" "missing linux/arm/v7"

echo ""
echo "=== (y) index holding only the attestation entry -> refused ==="
reset_images
make_cf "test-img-y" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
ORIGINAL_CONTENT=$(file_content "test-img-y")
CRANE_MODE=new_digest MANIFEST_MODE=attest_only run_script_rc "images/test-img-y"
assert_refused "(y) attestation-only index" "test-img-y" "$ORIGINAL_CONTENT" "lists no runnable platforms"

# (z1)-(z3): the platform check itself refuses (z1: missing_platforms, a malformed image.yaml
# platform; z2: index_platforms, a malformed index entry; z3: missing_platforms, jq failed), so the
# coverage of the new digest is unknown. The script must not treat that like "nothing missing".
echo ""
echo "=== (z1) image.yaml declares a malformed platform -> refused ==="
reset_images
make_cf "test-img-z1" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
make_yaml "test-img-z1" amd64
ORIGINAL_CONTENT=$(file_content "test-img-z1")
CRANE_MODE=new_digest run_script_rc "images/test-img-z1"
assert_refused "(z1) image.yaml platform 'amd64' (no os/)" "test-img-z1" "$ORIGINAL_CONTENT" \
  "^ERROR: images/test-img-z1/Containerfile .*cannot check ${NEW_REF} against .*invalid wanted platform \"amd64\""

echo ""
echo "=== (z2) the new index lists a malformed platform -> refused ==="
reset_images
make_cf "test-img-z2" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
ORIGINAL_CONTENT=$(file_content "test-img-z2")
CRANE_MODE=new_digest MANIFEST_MODE=bad_platform run_script_rc "images/test-img-z2"
assert_refused "(z2) index entry with variant v1/extra" "test-img-z2" "$ORIGINAL_CONTENT" \
  "^ERROR: images/test-img-z2/Containerfile .*${NEW_REF} has an invalid index platform at manifests\[0\]: variant \"v1/extra\" contains \"/\""

echo ""
echo "=== (z3) jq fails inside missing_platforms (status 2) -> refused ==="
reset_images
make_cf "test-img-z3" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
ORIGINAL_CONTENT=$(file_content "test-img-z3")
# A jq shim ahead of the real one: crashes on missing_platforms' --null-input call only, so the
# manifest still parses (index_platforms) and the failure is the comparison's.
REAL_JQ=$(type -P jq) || { echo "ERROR: jq not on PATH (run via pixi)"; exit 1; }
JQSHIM="$SANDBOX/jqshim"
mkdir -p "$JQSHIM"
# shellcheck disable=SC2016  # $@ and $a belong to the shim, not to this script
{
  printf '#!/usr/bin/env bash\n'
  printf 'for a in "$@"; do [ "$a" != --null-input ] || { echo "jq: error: simulated crash" >&2; exit 5; }; done\n'
  printf 'exec %q "$@"\n' "$REAL_JQ"
} > "$JQSHIM/jq"
chmod +x "$JQSHIM/jq"
PATH="$JQSHIM:$PATH" CRANE_MODE=new_digest run_script_rc "images/test-img-z3"
assert_refused "(z3) jq crash in missing_platforms" "test-img-z3" "$ORIGINAL_CONTENT" \
  "cannot check ${NEW_REF} against .*cannot be checked: jq failed: jq: error: simulated crash"

# ---------------------------------------------------------------------------
# Output hygiene: base-drift.yml runs this script every week, so a routine repin must not print
# advice meant for the one-off bootstrap or for a person.
#   (aa) real digest -> new digest, no placeholder comment: no NOTE (nothing was expected)
#   (ab) real old digest but a BOOTSTRAP PLACEHOLDER comment the rewrite did not match: NOTE
#   (ac) the "Next: add a changie fragment" hint is printed locally, not under GITHUB_ACTIONS=true
#        (a base-drift bump PR takes no fragment; it is labelled skip-changelog)
# (j) already covers the NOTE for an all-zeros placeholder pin with a bespoke comment.
# ---------------------------------------------------------------------------
NOTE_LINE="NOTE: BOOTSTRAP PLACEHOLDER comment not found or already updated"

echo ""
echo "=== (aa) routine repin of a real digest -> no bootstrap NOTE ==="
reset_images
make_cf "test-img-aa" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
CRANE_MODE=new_digest run_script_rc "images/test-img-aa"
assert_repinned "(aa) routine repin" "test-img-aa"
if grep -qF "$NOTE_LINE" <<<"$OUTPUT"; then
  fail_case "(aa) routine repin: bootstrap NOTE printed although no placeholder was involved (output: $OUTPUT)"
else
  pass_case "(aa) routine repin: no bootstrap NOTE"
fi

echo ""
echo "=== (ab) real old digest, unmatched BOOTSTRAP PLACEHOLDER comment -> NOTE ==="
reset_images
make_cf "test-img-ab" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
perl -pi -e 's/^ARG BASE_CONTAINER=/# BOOTSTRAP PLACEHOLDER (hand-written, not the template wording)\nARG BASE_CONTAINER=/' \
  "$SANDBOX/images/test-img-ab/Containerfile"
CRANE_MODE=new_digest run_script_rc "images/test-img-ab"
assert_repinned "(ab) unmatched placeholder comment" "test-img-ab"
if grep -qF "$NOTE_LINE" <<<"$OUTPUT"; then
  pass_case "(ab) unmatched placeholder comment: NOTE printed"
else
  fail_case "(ab) unmatched placeholder comment: NOTE missing (output: $OUTPUT)"
fi

echo ""
echo "=== (ac) 'Next:' changie hint locally, not under GITHUB_ACTIONS=true ==="
reset_images
make_cf "test-img-ac" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
CRANE_MODE=new_digest run_script_rc "images/test-img-ac"
if [ "$SCRIPT_EXIT" -eq 0 ] && grep -q '^Next: add a changie' <<<"$OUTPUT"; then
  pass_case "(ac) local run: exit 0 and the 'Next:' hint is printed"
else
  fail_case "(ac) local run: expected exit 0 and the 'Next:' hint, got exit $SCRIPT_EXIT (output: $OUTPUT)"
fi
reset_images
make_cf "test-img-ac" "${REF_TAG}@${REAL_OLD_DIGEST}" "no"
FAKE_GITHUB_ACTIONS=true CRANE_MODE=new_digest run_script_rc "images/test-img-ac"
assert_repinned "(ac) GITHUB_ACTIONS=true" "test-img-ac"
if grep -q '^Next:' <<<"$OUTPUT"; then
  fail_case "(ac) GITHUB_ACTIONS=true: 'Next:' hint printed in CI (output: $OUTPUT)"
else
  pass_case "(ac) GITHUB_ACTIONS=true: no 'Next:' hint"
fi

# (ad): nothing to repin. Under bash 3.2 (macOS /bin/bash) with set -u, "${CFS[@]}" of the empty
# list stopped the script at the loop ("CFS[@]: unbound variable", no summary line; bash 3.2.57
# even exited 0). bash >= 4.4 never did, so on CI's bash this case only guards the result (it
# passed there before and after the fix).
echo ""
echo "=== (ad) no chained image under images/ -> exit 0, nothing repinned, no registry call ==="
reset_images
mkdir -p "$SANDBOX/images/plain"
printf 'FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@%s\n' "$REAL_OLD_DIGEST" > "$SANDBOX/images/plain/Containerfile"
CRANE_MODE=new_digest run_script_rc
if [ "$SCRIPT_EXIT" -eq 0 ] && grep -qF "Repinned 0, skipped 0, errors 0." <<<"$OUTPUT" && [ ! -s "$CRANE_LOG" ]; then
  pass_case "(ad) no chained image: exit 0, 'Repinned 0, skipped 0, errors 0.', crane not called"
else
  fail_case "(ad) no chained image: exit $SCRIPT_EXIT, crane calls [$(cat "$CRANE_LOG")] (output: $OUTPUT)"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "=================================================================="
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
if [ "${#RED_CASES[@]}" -gt 0 ]; then
  echo ""
  echo "TDD red cases (expected failures against original script):"
  for c in "${RED_CASES[@]}"; do echo "  - $c"; done
fi
echo "=================================================================="
if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi
exit 0
