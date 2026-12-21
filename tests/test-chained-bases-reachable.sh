#!/usr/bin/env bash
# Asserts every `ARG BASE_CONTAINER=` chained base in images/*/Containerfile is a LIVE
# pin: its pinned @sha256 digest resolves in GHCR AND the resolved image index covers
# the platforms declared in the sibling image.yaml.
#
# Why this exists: tests/test-chained-bases-pinned.sh is offline. It validates the digest
# *format* and that the ARG registry/repo/tag match image.yaml base.*, but a placeholder digest
# passes both. This test catches placeholder/stale digests that do not actually exist in the
# registry — the failure mode a standalone `docker build images/scipy-notebook-ubi9` hits as
# `manifest unknown`.
#
# Tooling: crane and jq (both declared in pyproject.toml [tool.pixi.dependencies]; run locally
# via `pixi run policy-check-chained-bases-reachable`). In CI this script runs in
# .github/workflows/validate-base-pins.yml, where crane is provided by the local
# ./.github/actions/setup-crane (pinned to the pixi.lock version) and jq is ensured by an
# explicit step. Platforms are parsed from image.yaml with awk to avoid a
# yq-flavour dependency; image.yaml uses a simple top-level `platforms:` block list.
#
# Offline tests: tests/test-chained-bases-reachable-mocked.sh runs this script against a stub
# crane (`pixi run test-chained-bases-reachable-mocked`, part of `pixi run policy-check`).
#
# Error-class-specific semantics (so the bootstrap skip cannot mask real failures):
#   * malformed image.yaml platform (e.g. `- linux`)                -> FAIL, before any registry call
#   * platforms line the reader cannot take whole (a continuation,
#     a block scalar, a multi-line quoted or flow value)             -> FAIL, before any registry call
#   * a second top-level platforms key, or a top-level line that is
#     not a plain `name:` key (quoted, anchored or merge key, ...)   -> FAIL, before any registry call
#   * a line break YAML reads but awk does not split on (a lone CR,
#     U+0085, U+2028 or U+2029), anywhere in image.yaml              -> FAIL, before any registry call
#   * tag not published yet (404 / MANIFEST_UNKNOWN / NAME_UNKNOWN) -> SKIP (bootstrap)
#   * tag exists but pinned digest unreachable                      -> FAIL (placeholder/stale)
#   * any other crane error (auth / rate-limit / network)           -> FAIL (fail-closed)
#   * crane or jq absent (offline dev)                              -> SKIP loudly, exit 0
#       ...unless CHAINED_BASES_STRICT is set (CI does), then       -> FAIL (no silent green)
set -euo pipefail

# Must run from the repo root: the images/*/Containerfile glob below is repo-root-relative.
# Without this guard, invoking from another directory would match nothing and exit 0 — a
# silent false pass. CI and the pixi task already invoke this from the repo root.
[ -d images ] || { echo "ERROR: run from the repo root (images/ not found from $(pwd))"; exit 1; }

FAILURES=0
SKIPS=0
PASSES=0
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }
pass() { echo "PASS: $1"; PASSES=$((PASSES + 1)); }
skip() { echo "SKIP: $1"; SKIPS=$((SKIPS + 1)); }

# The per-image reachability probe (step 2 below) buffers crane's stderr in a tempfile. The loop
# rm -f's it on both branches, but an interrupt (CI timeout SIGTERM, Ctrl-C) between mktemp and the
# rm could otherwise leak it — so register a belt-and-suspenders EXIT trap. ${errf:-} is set -u safe
# before the first assignment and after the trailing rm.
errf=""
trap 'rm -f "${errf:-}"' EXIT

# Tooling presence. CHAINED_BASES_STRICT=1 (set by the CI step) turns missing tooling into a
# hard FAIL instead of a SKIP, so a broken crane setup step or a jq-less runner cannot make
# the job green without verifying anything. Locally (unset) absence is a loud SKIP for offline
# dev. This governs *tooling* absence only — the per-image bootstrap SKIP (unpublished tag)
# stays a SKIP even under strict mode, since a not-yet-published image genuinely cannot be
# reachability-checked.
require_tool() {  # $1: tool name
  command -v "$1" >/dev/null 2>&1 && return 0
  if [ -n "${CHAINED_BASES_STRICT:-}" ]; then
    echo "ERROR: '$1' not on PATH and CHAINED_BASES_STRICT is set — refusing to skip in CI."; exit 1
  fi
  echo "SKIP: '$1' not on PATH — chained-base reachability not verified."
  echo "      run 'pixi install' ($1 is a declared dependency) or use the CI job."
  exit 0
}
require_tool crane
require_tool jq

# index_platforms / missing_platforms / canonical_platforms: the platform extraction, validation
# and variant-aware comparison shared with validate-base-pins.yml and base-drift.yml (one
# implementation).
# shellcheck source=scripts/lib/platforms.sh disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/lib/platforms.sh"

# Does a crane error blob indicate an absent tag/repo (vs auth/network/other)?
# GHCR returns "MANIFEST_UNKNOWN: manifest unknown" for an absent tag on an existing repo
# (verified against ghcr.io/nq-rdl); anything else (DENIED, auth, network) falls through to FAIL.
is_absent_error() {
  grep -qiE 'MANIFEST_UNKNOWN|NAME_UNKNOWN|status code 404|: 404' <<<"$1"
}

# Read a simple top-level `platforms:` block list from an image.yaml (no yq dependency).
# Only block-sequence syntax is supported (a `platforms:` line followed by `- value` items);
# inline flow-sequence (`platforms: [a, b]`) is NOT parsed. The caller fails loudly when a
# `platforms:` key is present but nothing parses, rather than silently under-checking.
# Prints "=<value>" per item, empty ones included (the "=" keeps an empty last value from being
# stripped by $(...)). Only YAML syntax is dropped: the "-", the padding around the value (a CR
# before the newline included), a comment ("#" after a space or tab) and one pair of matching
# quotes. Everything else is kept as written for canonical_platforms to judge: "linux/amd 64" and
# "" fail there instead of reading as linux/amd64 or vanishing.
# Lines are awk's, split at LF only. YAML (yq, PyYAML) also ends a line at a lone CR, U+0085,
# U+2028 and U+2029, so a platforms key after one would share an awk line with the text before
# it (a key, a comment, an item). A line holding one (a CR just before the LF aside) is refused
# first, comment lines included, the same way as below; the rules below apply to the rest.
# Fail-closed on a value this reader cannot see whole. Inside the block every line must be blank,
# a comment, or a "- " item at the first item's indentation, and no item may start a block scalar
# (| or >) or a flow collection ([ or {). YAML folds a more-indented line into the value above
# ('- linux/amd64' then '    linux/arm64' is the one value "linux/amd64 linux/arm64"), so a
# continuation, a block scalar body, the next line of a multi-line quoted value or a nested node
# is refused: it prints only the reason, naming the line, and exits 2.
# Fail-closed on a platforms key this reader cannot see, too: yq (build.yml) reads the last of two
# platforms keys, and reads a quoted, anchored, tagged, explicit ("? "), escaped or merged ("<<")
# key, or an indented or flow top-level mapping, like a plain one. So every top-level line must be
# blank, a comment, a plain `name:` key at column 0 (`platforms:` at most once), or a first `---`;
# an indented line must follow such a key. Anything else (a BOM before line 1's key included) is
# refused the same way, and is not parsed. `platforms:` with a value after the colon is left to
# the caller's "none parsed" check.
# LC_ALL=C: bytes, so only ASCII padding goes (a U+00A0 stays in the value and fails).
read_platforms() {
  LC_ALL=C awk -v sq="'" '
    # show: the line in double quotes, with \, " and tab escaped, and a CR, U+0085, U+2028 and
    # U+2029 written as \r and \uXXXX (no gsub: its replacement escapes differ between awks).
    function show(s,   i, c, out) {
      out = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "\\" || c == "\"") out = out "\\" c
        else if (c == "\t") out = out "\\t"
        else if (c == "\r") out = out "\\r"
        else if (substr(s, i, 2) == nel) { out = out "\\u0085"; i += 1 }
        else if (substr(s, i, 3) == ls) { out = out "\\u2028"; i += 2 }
        else if (substr(s, i, 3) == ps) { out = out "\\u2029"; i += 2 }
        else out = out c
      }
      return "\"" out "\""
    }
    function refuse(why, fix) {
      bad = "line " NR " " show(line) " " why "; " fix
      exit 2
    }
    function refuse_item(why) {
      refuse(why, "write each platform as a one-line \"- os/arch[/variant]\" item")
    }
    function refuse_top(why) {
      refuse(why, "write each top-level key as a plain \"name:\" line at column 0, with one" \
                  " \"platforms:\" key")
    }
    BEGIN { nel = "\302\205"; ls = "\342\200\250"; ps = "\342\200\251" }  # UTF-8 bytes
    {
      line = $0; sub(/\r$/, "", line)
      # YAML also ends a line at a lone CR, U+0085, U+2028 or U+2029; awk splits only at LF, so a
      # key after one would hide on this line. Checked first: comment lines included.
      if (index(line, "\r") || index(line, nel) || index(line, ls) || index(line, ps))
        refuse("holds a line break that YAML reads and awk does not split on (a CR before the" \
               " end of the line, U+0085, U+2028 or U+2029)",
               "end each line with LF or CRLF only, and leave U+0085, U+2028 and U+2029 out")
      if (line ~ /^[[:space:]]*(#.*)?$/) next          # blank or comment-only line
    }
    line !~ /^[ \t]/ {                                 # column 0: a top-level line
      inblk = 0
      if (line ~ /^---([ \t]+(#.*)?)?$/) {
        if (seen) refuse_top("starts a second YAML document (yq reads each one)")
        seen = 1; next
      }
      seen = 1
      if (line !~ /^[A-Za-z_][A-Za-z0-9_.-]*:([ \t]|$)/)
        refuse_top("is not a plain top-level \"name:\" key (the only top-level form this reader" \
                   " takes; YAML may read a platforms key there)")
      haskey = 1
      if (line !~ /^platforms:/) next
      if (keyline)
        refuse_top("is a second top-level platforms key (the first is on line " keyline \
                   "; yq reads only the last one)")
      keyline = NR
      if (line ~ /^platforms:[ \t]*(#.*)?$/) inblk = 1
      next
    }
    !haskey {
      refuse_top("is indented before any top-level key (YAML reads an indented mapping as the" \
                 " top level)")
    }
    !inblk { next }
    {
      if (line !~ /^[ \t]*-([ \t]|$)/)
        refuse_item("is not a \"- <platform>\" item (YAML reads it as part of a multi-line" \
                    " value or as a nested node)")
      match(line, /^[ \t]*/)
      if (n == 0) ind = substr(line, 1, RLENGTH)
      else if (substr(line, 1, RLENGTH) != ind)
        refuse_item("is indented differently from the first item (YAML reads a more-indented one" \
                    " as part of the value above)")
      v = substr(line, RLENGTH + 2)
      sub(/[ \t]#.*$/, "", v); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
      q = substr(v, 1, 1)
      if (q == "|" || q == ">") refuse_item("starts a block scalar (| or >)")
      if (q == "[" || q == "{") refuse_item("starts a flow sequence or mapping")
      if (length(v) >= 2 && (q == "\"" || q == sq) && substr(v, length(v)) == q)
        v = substr(v, 2, length(v) - 2)
      vals[++n] = v
    }
    END {
      if (bad != "") { print bad; exit 2 }
      for (i = 1; i <= n; i++) print "=" vals[i]
    }
  ' "$1"
}

shopt -s nullglob
for cf in images/*/Containerfile; do
  grep -qE '^[[:space:]]*ARG[[:space:]]+BASE_CONTAINER' "$cf" || continue

  val=$(grep -E '^[[:space:]]*ARG[[:space:]]+BASE_CONTAINER=' "$cf" | tail -1 \
        | sed -E 's/^[[:space:]]*ARG[[:space:]]+BASE_CONTAINER=//; s/[[:space:]]+#.*$//; s/[[:space:]]*$//' || true)
  if [[ "$val" != *"@sha256:"* ]]; then
    fail "$cf: BASE_CONTAINER='$val' is not digest-pinned"; continue
  fi

  repo_tag="${val%@*}"             # ghcr.io/nq-rdl/<img>:<tag>
  digest="${val##*@}"              # sha256:<hex>
  repo="${repo_tag%:*}"            # ghcr.io/nq-rdl/<img>
  digest_ref="${repo}@${digest}"   # crane rejects repo:tag@digest; address by repo@digest

  dir=$(dirname "$cf"); yaml="${dir}/image.yaml"
  # A chained image must declare its platforms in a sibling image.yaml. Missing file -> FAIL
  # (matches the yq-based step in validate-base-pins.yml); silently defaulting would under-check.
  if [ ! -f "$yaml" ]; then
    fail "$cf: missing sibling image.yaml — cannot determine declared platforms"; continue
  fi
  # A platforms block read_platforms cannot see whole (a continuation line, a block scalar, a
  # multi-line quoted or flow value), a second platforms key, a top-level line that is not a
  # plain `name:` key, or a line break awk does not split on fails here, before any registry
  # call, naming the line.
  if ! plat=$(read_platforms "$yaml"); then
    fail "$cf: platforms in ${yaml}: ${plat:-cannot be read (awk failed)}"; continue
  fi
  # A read loop, not mapfile: bash 3.2 (macOS /bin/bash) has no mapfile.
  WANT=()
  if [ -n "$plat" ]; then
    while IFS= read -r p; do WANT+=("${p#=}"); done <<<"$plat"
  fi
  # Fail loudly if image.yaml declares platforms we could not parse (e.g. flow-sequence syntax)
  # instead of silently defaulting to linux/amd64 and under-checking coverage.
  if [ "${#WANT[@]}" -eq 0 ] && grep -qE '^platforms:' "$yaml"; then
    fail "$cf: ${yaml} has a 'platforms:' key but none parsed (only block-sequence supported)"; continue
  fi
  # image.yaml present but with no platforms: key -> default linux/amd64 (matches
  # platforms_from_json in the workflows' yq steps).
  [ "${#WANT[@]}" -gt 0 ] || WANT=("linux/amd64")
  # A malformed platform (e.g. `- linux`) is a repo error, not a bootstrap condition: reject it
  # before the tag probe, whose bootstrap SKIP would otherwise hide it while the parent tag is
  # unpublished. Coverage is still checked against the index below.
  if ! bad=$(canonical_platforms "${WANT[@]}" 2>&1 >/dev/null); then
    fail "$cf: platforms in ${yaml}: ${bad}"; continue
  fi

  # 1) Tag existence probe (bootstrap detection). Capture stderr only:
  #    `2>&1 >/dev/null` order is intentional — point stderr at the $() capture first, THEN
  #    send stdout to /dev/null. Reversing it (`>/dev/null 2>&1`) would discard the error text.
  if ! err=$(crane manifest "$repo_tag" 2>&1 >/dev/null); then
    if is_absent_error "$err"; then
      skip "$cf: ${repo_tag} not published yet (bootstrap) — reachability deferred"; continue
    fi
    fail "$cf: querying ${repo_tag} failed: ${err}"; continue
  fi

  # 2) Pinned-digest reachability (placeholder/stale detection). Capture stdout (the manifest
  #    JSON) and stderr separately: a stray stderr line on success (e.g. a future crane warning)
  #    must not be merged into the JSON handed to jq below.
  errf=$(mktemp)
  if ! mfst=$(crane manifest "$digest_ref" 2>"$errf"); then
    fail "$cf: pinned digest ${digest} unreachable in ${repo} (placeholder/stale): $(cat "$errf")"
    rm -f "$errf"; continue
  fi
  rm -f "$errf"

  # 3) Platform coverage: must be a non-empty image index whose runnable entries (attestation
  #    manifests excluded) cover every WANT platform, variant included (linux/arm/v7 needs an
  #    arm/v7 entry; linux/arm64 and linux/arm64/v8 are the same platform).
  #    On failure index_platforms prints only the reason, so $have holds it.
  if ! have=$(index_platforms <<<"$mfst" 2>&1); then
    fail "$cf: ${digest_ref} ${have} (crane output: ${mfst})"; continue
  fi
  # A malformed platform on either side; the reason says whether it is image.yaml's or the index's.
  if ! missing=$(missing_platforms "$have" "${WANT[@]}" 2>&1); then
    fail "$cf: cannot check ${digest_ref} against ${yaml}: ${missing}"; continue
  fi
  if [ -n "$missing" ]; then
    while IFS= read -r p; do fail "$cf: ${digest_ref} missing ${p} (has: ${have})"; done <<<"$missing"
    continue
  fi
  pass "$cf: ${digest_ref} resolves and covers ${WANT[*]}"
done

echo ""
if [ "$FAILURES" -gt 0 ]; then
  echo "${FAILURES} chained base(s) FAILED reachability/platform check (${PASSES} passed, ${SKIPS} skipped)"
  exit 1
fi
if [ "$PASSES" -eq 0 ]; then
  # Tooling absence can't reach here — require_tool exits before the loop — so the only way to land
  # on PASSES=0 is every chained image bootstrap-skipping, or no chained image existing at all.
  msg="No chained bases verified (${SKIPS} skipped: tag(s) not published yet, or no chained images); nothing asserted"
  # In CI (strict) a fully-skipped run asserts nothing. Surface it as a warning annotation so a green
  # job that verified zero pins is visible, while still allowing a genuine all-bootstrap state (no
  # images published yet) to pass — per the documented bootstrap-skip design. Exit code is unchanged.
  if [ -n "${CHAINED_BASES_STRICT:-}" ] && [ "$SKIPS" -gt 0 ]; then
    echo "::warning::${msg}"
  else
    echo "${msg}"
  fi
  exit 0
fi
echo "All ${PASSES} chained base(s) reachable and platform-covered (${SKIPS} skipped)"
exit 0
