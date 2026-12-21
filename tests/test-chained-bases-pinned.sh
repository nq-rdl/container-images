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
# Each line of the block is `key: value` or `key:`, indented with spaces: YAML makes a ':' a
# mapping key only before a space or the end of the line, so `registry:ghcr.io` lines under
# base: are one plain string, not a mapping. Values may be unquoted, 'single'- or
# "double"-quoted, with a trailing # comment, and must fit on one line. A chained image with no
# image.yaml, a flow mapping (`base: {...}`), a missing or repeated key, a second `base:`, a
# line that is not `key: value`/`key:` (a missing space after ':', a tab, a line indented less
# than the first key) or a multi-line value (a block scalar `|`/`>`, or a plain scalar continued
# on a more-indented line, which YAML folds into the value) FAILs loudly rather than being
# under-checked or read differently from YAML.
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

# read_base <image.yaml>: print base.registry, base.repository and base.version of the
# top-level `base:` block mapping, one per line (empty if absent). Only keys at the block's own
# indentation count, so a nested `version:` (or one under `runtime:`) can never stand in for
# base.version. A block YAML would not read as this mapping, or a value this reader cannot see
# whole, prints the reason instead and exits 2:
#   - the base: line is not a bare `base:` (optionally with a # comment), or comes twice;
#   - a line at the first key's indentation is not `key: value` or `key:` (YAML reads a ':' as
#     a mapping key only before a space or the end of the line: under base:, lines like
#     `registry:ghcr.io` are one plain string, not a mapping), repeats a key, or a line is
#     indented less than the first key;
#   - a non-comment line has a tab (PyYAML rejects a tab as indentation, after a ':' and before
#     a comment; a tab inside a comment line is fine);
#   - a base.* value is a block scalar, or the next non-blank, non-comment line is indented
#     deeper than its key, which continues the value.
# Lines nested under another key of the block are skipped (only the tab rule applies), as is
# the rest of the file: conftest (policy-check-image-meta, policy.yml) parses every image.yaml
# as YAML and fails on a syntax error there.
read_base() {
  awk '
    function layout(why) { bad = "has an unsupported base layout: line " NR " \"" $0 "\" " why; exit }
    BEGIN { ind = -1 }
    { sub(/\r$/, "") }
    inblk {
      if ($0 ~ /^ *(#.*)?$/) next              # blank and comment lines
      if ($0 ~ /\t/) layout("has a tab: indent and separate with spaces")
      match($0, /^ */); cur = RLENGTH
      if (pend != "") {                        # the line after a base.* key: is its value continued?
        if (cur > ind) {
          bad = "base." pend " has an unsupported multi-line value: the value continues on a more-indented line; write it on one line"
          exit
        }
        pend = ""
      }
      if (cur == 0) inblk = 0                  # the next top-level key ends the block
      else {
        if (ind < 0) ind = cur
        if (cur > ind) next                    # nested under another key of the block
        if (cur < ind) layout("is indented less than the first key of the base: block")
        line = substr($0, cur + 1)
        k = line; sub(/:.*/, "", k)
        v = substr(line, length(k) + 2)        # after the colon
        if (index(line, ":") == 0 || k !~ /^[A-Za-z0-9_][A-Za-z0-9_.-]*$/ || (v != "" && v !~ /^ /))
          layout("is not a \"key: value\" or \"key:\" line (a key needs a space or the end of the line after its colon; \"key:value\" is plain text, not a key)")
        if (k in seen) layout("repeats the key \"" k "\" (YAML keeps the last one); remove the duplicate")
        seen[k] = 1
        if (k != "registry" && k != "repository" && k != "version") next
        sub(/ +#.*$/, "", v); sub(/^ +/, "", v); sub(/ +$/, "", v)
        if (v ~ /^[|>]/) {
          bad = "base." k " has an unsupported multi-line value: a block scalar (| or >); write it on one line"
          exit
        }
        if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2)
        val[k] = v; pend = k
        next
      }
    }
    /^base:( +(#.*)?)?$/ {
      if (nbase++) layout("is a second top-level base: key (YAML keeps the last one); remove the duplicate")
      inblk = 1; next
    }
    /^(base|"base"|\047base\047)[ \t]*:/ {
      layout("is not a bare \"base:\" line: write \"base:\" (optionally followed by spaces and a # comment) above an indented block mapping; flow mappings, values and tabs on the base: line are not parsed")
    }
    END {
      if (bad != "") { print bad; exit 2 }
      print val["registry"]; print val["repository"]; print val["version"]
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
  if ! base=$(read_base "$yaml"); then
    fail "$cf: ${yaml} ${base}"; continue
  fi
  base_registry=$(printf '%s\n' "$base" | sed -n 1p)
  base_repository=$(printf '%s\n' "$base" | sed -n 2p)
  base_version=$(printf '%s\n' "$base" | sed -n 3p)
  missing=()
  [ -n "$base_registry" ]   || missing+=(base.registry)
  [ -n "$base_repository" ] || missing+=(base.repository)
  [ -n "$base_version" ]    || missing+=(base.version)
  if [ "${#missing[@]}" -gt 0 ]; then
    fail "$cf: ${yaml} lacks ${missing[*]} (a top-level 'base:' block mapping is required)"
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
