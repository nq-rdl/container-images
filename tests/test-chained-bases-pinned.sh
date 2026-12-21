#!/usr/bin/env bash
# Asserts every `ARG BASE_CONTAINER=` default in images/*/Containerfile (offline, no network):
#   1. is a digest-pinned repo-internal base: ghcr.io/nq-rdl/<name>:<tag>@sha256:<64-hex>, and
#   2. names the parent the sibling image.yaml declares: the ARG registry, repository and tag
#      equal image.yaml base.registry, base.repository and base.version, and
#   3. is global: no `ARG BASE_CONTAINER=<default>` follows the first FROM. FROM ${BASE_CONTAINER}
#      only sees global ARGs (before the first FROM); a default set inside a stage is stage-local
#      and cannot change it. This check, tests/test-chained-bases-reachable.sh and
#      scripts/repin-chained-base.sh all read the LAST `ARG BASE_CONTAINER=` line, so a
#      stage-local default would be checked and repinned in place of the real pin. With (3),
#      the last line is the last global default. A bare `ARG BASE_CONTAINER` (no `=`) in a stage
#      re-imports the global and is fine.
# (1) restores the digest-pin guarantee that test-base-images-pinned.sh drops for the
# `FROM ${BASE_CONTAINER}` stage-ref form used by chained images. (2) catches a wrong-but-
# reachable pin (e.g. minimal-notebook pointing at scipy-notebook's digest) or a typo'd tag,
# which the network reachability guard (tests/test-chained-bases-reachable.sh) cannot: the
# wrong repo's digest resolves, and an unpublished tag is a bootstrap SKIP there.
#
# image.yaml is parsed with awk (no yq-flavour dependency, like test-chained-bases-reachable.sh).
# Only a top-level block mapping is supported:
#   base:
#     registry: ghcr.io
#     repository: nq-rdl/<name>
#     version: "<tag>"
# Values may be unquoted, 'single'- or "double"-quoted, with a trailing # comment, and must fit
# on one line. A chained image with no image.yaml, a flow mapping (`base: {...}`), a missing key
# or a multi-line value (a block scalar `|`/`>`, or a plain scalar continued on a more-indented
# line, which YAML folds into the value) FAILs loudly rather than being under-checked.
# Hermetic cases: tests/test-chained-bases-pinned-fixtures.sh.
set -euo pipefail

# Must run from the repo root: the images/*/Containerfile glob below is repo-root-relative.
# Without this guard, invoking from another directory would match nothing and exit 0 — a
# silent false pass.
[ -d images ] || { echo "ERROR: run from the repo root (images/ not found from $(pwd))"; exit 1; }

FAILURES=0
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }
pass() { echo "PASS: $1"; }

# Capture groups: 1 registry, 2 repository (nq-rdl/<name>), 3 tag.
re='^(ghcr\.io)/(nq-rdl/[a-z0-9._-]+):([A-Za-z0-9._-]+)@sha256:[0-9a-f]{64}$'

# read_base_field <image.yaml> <key>: print the scalar <key> of the top-level `base:` block
# mapping (empty if absent). Only keys at the block's own indentation count, so a nested
# `version:` (or one under `runtime:`) can never stand in for base.version. A value this reader
# cannot see whole (a block scalar, or a next non-blank, non-comment line indented deeper than
# the key, which continues the value) prints the reason instead and exits 2.
read_base_field() {
  awk -v key="$2" '
    { sub(/\r$/, "") }
    found {                                   # the lines after the key: is the value continued?
      if ($0 ~ /^[[:space:]]*(#.*)?$/) next    # blank and comment lines
      match($0, /^[[:space:]]*/)
      if (RLENGTH > ind) bad = "the value continues on a more-indented line"
      exit
    }
    /^base:[[:space:]]*(#.*)?$/ { inblk = 1; ind = -1; next }
    !inblk { next }
    /^[^[:space:]#]/ { exit }                 # the next top-level key ends the block
    /^[[:space:]]*(#.*)?$/ { next }           # blank and comment lines
    {
      match($0, /^[[:space:]]*/); cur = RLENGTH
      if (ind < 0) ind = cur
      if (cur != ind) next                    # a deeper-nested key
      line = substr($0, cur + 1)
      if (index(line, key ":") != 1) next
      v = substr(line, length(key) + 2)
      sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+#.*$/, "", v); sub(/[[:space:]]+$/, "", v)
      if (v ~ /^[|>]/) { bad = "a block scalar (| or >)"; exit }
      if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2)
      found = 1
    }
    END {
      if (bad != "") { print "has an unsupported multi-line value: " bad "; write it on one line"; exit 2 }
      if (found) print v
    }' "$1"
}

shopt -s nullglob
for cf in images/*/Containerfile; do
  # Only Containerfiles that actually chain (declare ARG BASE_CONTAINER) are in scope.
  grep -qE '^[[:space:]]*ARG[[:space:]]+BASE_CONTAINER' "$cf" || continue
  # (3) No `ARG BASE_CONTAINER=<default>` after the first FROM. FROM is matched
  # case-insensitively, as Docker reads instructions; that can only move the first FROM up,
  # i.e. fail more.
  first_from=$(awk 'toupper($0) ~ /^[[:space:]]*FROM[[:space:]]/ { print NR; exit }' "$cf")
  if [ -n "$first_from" ]; then
    stage_local=$(awk -v n="$first_from" '
      NR > n && /^[[:space:]]*ARG[[:space:]]+BASE_CONTAINER=/ { printf "%s%d", sep, NR; sep = ", " }' "$cf")
    if [ -n "$stage_local" ]; then
      fail "$cf: ARG BASE_CONTAINER=<default> after the first FROM (line ${stage_local}) is stage-local: it cannot change FROM \${BASE_CONTAINER}, yet the pin tooling reads the last such line. Set the default once before the first FROM; in a stage use a bare 'ARG BASE_CONTAINER'"
      continue
    fi
  fi
  # Extract the default value of the LAST global `ARG BASE_CONTAINER=...` line (before the
  # first FROM; after (3), the same line as the last one in the file).
  # Extraction kept in sync with tests/test-chained-bases-reachable.sh (incl. trailing-ws strip).
  val=$(awk -v n="${first_from:-0}" 'n == 0 || NR < n' "$cf" \
        | grep -E '^[[:space:]]*ARG[[:space:]]+BASE_CONTAINER=' | tail -1 \
        | sed -E 's/^[[:space:]]*ARG[[:space:]]+BASE_CONTAINER=//; s/[[:space:]]+#.*$//; s/[[:space:]]*$//' || true)
  if [ -z "$val" ]; then
    fail "$cf: ARG BASE_CONTAINER has no digest-pinned default"; continue
  fi
  if ! [[ "$val" =~ $re ]]; then
    fail "$cf: BASE_CONTAINER default '$val' is not ghcr.io/nq-rdl/<img>:<tag>@sha256:<digest>"; continue
  fi
  arg_registry="${BASH_REMATCH[1]}"; arg_repository="${BASH_REMATCH[2]}"; arg_tag="${BASH_REMATCH[3]}"

  yaml="$(dirname "$cf")/image.yaml"
  if [ ! -f "$yaml" ]; then
    fail "$cf: missing sibling ${yaml} (a chained image must declare base.registry/base.repository/base.version)"
    continue
  fi
  base_registry=""; base_repository=""; base_version=""; unsupported=0
  for key in registry repository version; do
    if ! v=$(read_base_field "$yaml" "$key"); then
      fail "$cf: ${yaml} base.${key} ${v}"; unsupported=1; continue
    fi
    case "$key" in
      registry)   base_registry="$v" ;;
      repository) base_repository="$v" ;;
      version)    base_version="$v" ;;
    esac
  done
  [ "$unsupported" -eq 0 ] || continue
  missing=()
  [ -n "$base_registry" ]   || missing+=(base.registry)
  [ -n "$base_repository" ] || missing+=(base.repository)
  [ -n "$base_version" ]    || missing+=(base.version)
  if [ "${#missing[@]}" -gt 0 ]; then
    fail "$cf: ${yaml} lacks ${missing[*]} (a top-level 'base:' block mapping is required; flow mappings are not parsed)"
    continue
  fi

  ok=1
  if [ "$arg_registry" != "$base_registry" ]; then
    fail "$cf: ARG BASE_CONTAINER registry '${arg_registry}' != ${yaml} base.registry '${base_registry}'"; ok=0
  fi
  if [ "$arg_repository" != "$base_repository" ]; then
    fail "$cf: ARG BASE_CONTAINER repository '${arg_repository}' != ${yaml} base.repository '${base_repository}'"; ok=0
  fi
  if [ "$arg_tag" != "$base_version" ]; then
    fail "$cf: ARG BASE_CONTAINER tag '${arg_tag}' != ${yaml} base.version '${base_version}'"; ok=0
  fi
  if [ "$ok" -eq 1 ]; then
    pass "$cf: BASE_CONTAINER=$val matches ${yaml} base.*"
  fi
done

echo ""
if [ "$FAILURES" -gt 0 ]; then
  echo "${FAILURES} chained base problem(s): not digest-pinned, not global, or not matching image.yaml base.*"; exit 1
else
  echo "All chained bases are digest-pinned and match image.yaml base.* (or none present)"; exit 0
fi
