#!/usr/bin/env bash
# Reachability-safe GHCR cleanup for THIS repo's packages (issue #64). Dry-run by default.
#
# For each allowlisted package it lists every version (GitHub Packages API), every registry tag
# (crane ls: ALL tags, not only image.yaml's) and every version's manifest (crane manifest), then
# lets the pure selector scripts/ghcr-cleanup-select.jq decide. A version is deleted only when
# nothing reaches it from a retention root:
#   - a tag (registry or API);
#   - a digest pinned in the repo: ghcr.io/<org>/<pkg>[:tag]@sha256:<64hex> in
#     images/*/Containerfile or docker-bake.hcl;
#   - an untagged version younger than --min-age-days (newest of created_at/updated_at; if either
#     cannot be read, the version counts as young);
#   - the newest --keep-superseded superseded builds no other rule keeps (rollback headroom);
# or from the closure of those: index children (each platform, buildx attestation manifests), any
# manifest whose .subject is kept (referrers) and the .subject of any kept manifest (with its
# children). A package that cannot be proven safe (a tag racing the listing, a repo pin missing
# from the listing that the registry still serves, an unfetchable or unreadable manifest, a
# dangling reference, more than --max-delete deletions) is aborted: nothing in it is deleted.
# Planning, the selector and the post-delete verify read every manifest the same strict way
# (scripts/ghcr-cleanup-manifest.jq): exactly one JSON object, its manifests (if any) a list of
# descriptors and its subject (if any) a descriptor, each with a sha256 digest.
#
# Usage (from the repo root):
#   scripts/ghcr-purge.sh [--apply] [--package NAME]... [--min-age-days N] [--keep-superseded N]
#                         [--max-delete N] [--plan-out FILE]
#     --apply             delete the selected versions (default: report only). Only in a run
#                         of .github/workflows/ghcr-cleanup.yml; anywhere else it is refused
#                         (exit 2). Without it the script plans, which works anywhere.
#     --package NAME      limit to this package (repeatable); it must be allowlisted
#     --min-age-days N    keep untagged versions active within N days (default 30, minimum 1)
#     --keep-superseded N keep the newest N superseded builds (default 1)
#     --max-delete N      abort a package that would lose more than N versions (default 100)
#     --plan-out FILE     write the plan as JSON (with --apply, updated per package with what was deleted)
#
# Allowlist: `name:` of every images/*/image.yaml whose directory has a Containerfile (it must
# equal the directory name, which build.yml publishes), plus the {service} alias of each
# {service}-ubi{N} name. Nothing else is ever listed or deleted. A package the API answers 404
# for is skipped (exit 0) with a ::warning:: annotation: build.yml publishes every allowlisted
# package, so a 404 means it is not published yet or this token cannot see it.
#
# Deleting only from the workflow: --apply runs only inside .github/workflows/ghcr-cleanup.yml.
# Builds wait only for runs of that workflow (the GHCR publish lock), so a delete from anywhere
# else, e.g. a maintainer's laptop, is invisible to them and could overlap a push. --apply
# therefore needs, or exits 2 before listing anything:
#   - GHCR_CLEANUP_BUSY_WORKFLOWS (the busy guard below; the workflow sets build.yml);
#   - GITHUB_REPOSITORY=owner/repo;
#   - GITHUB_WORKFLOW_REF=<owner>/<repo>/.github/workflows/ghcr-cleanup.yml@<ref>, which GitHub
#     sets for every step of a run of that workflow (the repository as in GITHUB_REPOSITORY,
#     compared case-insensitively).
# GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW=1 lifts this for the hermetic tests ONLY (stub gh and
# crane). Never set it anywhere else: with it, a run without the busy-guard variables deletes
# without looking for builds.
#
# Race safety (a build can start while a cleanup runs):
#   - min-age >= 1 day: a child pushed just before its index is never a candidate;
#   - busy guard (the cleanup side of the GHCR publish lock, scripts/ghcr-publish-lock.sh; every
#     GHCR-publishing job waits on the other side): with GHCR_CLEANUP_BUSY_WORKFLOWS=build.yml
#     (comma/space list) and GITHUB_REPOSITORY=owner/repo, an active (requested, pending,
#     waiting, queued or in-progress) run of those workflows ends the run (exit 0) before
#     listing, and stops it before each package's first DELETE: that package and the rest are
#     not applied (`not_applied` in the plan; exit 0 unless something else failed). A dry-run
#     without the variables skips the guard: it deletes nothing;
#   - default-branch guard (with --apply and GITHUB_REPOSITORY): the repo pins are read once,
#     from the checkout (its HEAD is recorded at the start). Right before each package's
#     DELETEs, just before the busy guard's last look, the default branch's head is read from
#     the API. If it moved, the compare <HEAD>...<head> must show it strictly ahead with no file
#     the pin scan reads (PIN_GLOBS: images/*/Containerfile, docker-bake.hcl) changed, renamed
#     included. If one changed, or may have (history rewritten, or a file list at the API's
#     300-file cap), that package and the rest are not applied (::notice::, exit 0: the next
#     run re-plans with the new pins); if the API cannot answer, likewise, with exit 1;
#   - with --apply, each package's tags are re-resolved right before its DELETEs, and the package
#     is skipped if any tag was added, removed or moved since planning;
#   - DELETEs go parents first; a version whose parent's DELETE failed is not deleted;
#   - post-apply verify: the package's tags are listed and resolved again, and every tag present
#     at planning must still exist; every current tag target, planned tagged root and repo pin
#     must still resolve, with all its children and subjects (a manifest that is not one JSON
#     object, or a tag map or plan jq cannot read, fails it too); otherwise the restore
#     commands are printed.
# Deleted versions can be restored for 30 days:
#   gh api -X POST /orgs/<org>/packages/container/<pkg>/versions/<id>/restore
#
# Environment: GHCR_ORG (default nq-rdl); gh credentials (GH_TOKEN or `gh auth login`) that can
# list, and with --apply delete, the org's package versions (and, for the busy guard, read
# Actions runs; for the default-branch guard, read the repository's commits); crane logged in
# to ghcr.io for private packages; GHCR_CLEANUP_BUSY_WORKFLOWS and GITHUB_REPOSITORY for the
# busy guard; GITHUB_WORKFLOW_REF for --apply (see above); git and a checkout (its HEAD) for
# --apply with GITHUB_REPOSITORY;
# NOW_EPOCH overrides the clock and GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW=1 lifts the
# workflow-only rule (both for the hermetic tests only); GITHUB_STEP_SUMMARY, when set,
# receives the per-package table.
#
# Exit: 0 every package planned (and applied) cleanly, or a build was running (the run stopped);
# 1 a package aborted, a DELETE failed, post-apply verify failed (the packages after a failed
# verify are not applied: `not_applied` in the plan), or the busy guard or the default-branch
# guard could not query the API; 2 usage or setup error (including --apply outside the
# ghcr-cleanup.yml workflow, or a checkout whose HEAD cannot be read).
# Tests: tests/test-ghcr-cleanup.sh (`pixi run test-ghcr-cleanup`).
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 2; }
usage() { sed -n '/^# Usage/,/^#     --plan-out/p' "$0" | sed 's/^# \{0,1\}//'; }

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELECT="${SCRIPTS}/ghcr-cleanup-select.jq"
MANIFEST_LIB="${SCRIPTS}/ghcr-cleanup-manifest.jq"
LOCK="${SCRIPTS}/ghcr-publish-lock.sh"
[ -f "$SELECT" ] || die "selector not found: ${SELECT}"
[ -f "$MANIFEST_LIB" ] || die "manifest reader not found: ${MANIFEST_LIB}"
[ -f "$LOCK" ] || die "publish lock not found: ${LOCK}"

ORG="${GHCR_ORG:-nq-rdl}"
ORG="${ORG,,}"
APPLY=0
MIN_AGE_DAYS=30
KEEP_SUPERSEDED=1
MAX_DELETE=100
PLAN_OUT=""
PACKAGES=()

need_int() { [[ "$2" =~ ^[0-9]+$ ]] || die "$1 needs a non-negative integer (got '$2')"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --package|--min-age-days|--keep-superseded|--max-delete|--plan-out)
      [ $# -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --package) [ -n "$2" ] || die "--package needs a package name"; PACKAGES+=("$2") ;;
        --min-age-days) need_int "$1" "$2"; MIN_AGE_DAYS=$((10#$2)) ;;
        --keep-superseded) need_int "$1" "$2"; KEEP_SUPERSEDED=$((10#$2)) ;;
        --max-delete) need_int "$1" "$2"; MAX_DELETE=$((10#$2)) ;;
        --plan-out) PLAN_OUT="$2" ;;
      esac
      shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
  shift
done
[ "$MIN_AGE_DAYS" -ge 1 ] \
  || die "--min-age-days must be at least 1 (a just-pushed child is unreferenced until its index lands)"
[[ "$ORG" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid GHCR_ORG '${ORG}'"
NOW="${NOW_EPOCH:-$(date -u +%s)}"
[[ "$NOW" =~ ^[0-9]+$ ]] || die "NOW_EPOCH must be epoch seconds (got '${NOW}')"

# Deleting only from the workflow (see the header): refuse --apply anywhere but a run of
# .github/workflows/ghcr-cleanup.yml, before anything is listed.
if [ "$APPLY" = 1 ]; then
  if [ "${GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW:-}" = 1 ]; then
    echo "WARN: GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW=1 is for the hermetic tests only: --apply outside the ghcr-cleanup.yml workflow"
  else
    repo="${GITHUB_REPOSITORY:-}" wref="${GITHUB_WORKFLOW_REF:-}" why=""
    if [ -z "${GHCR_CLEANUP_BUSY_WORKFLOWS:-}" ]; then
      why="GHCR_CLEANUP_BUSY_WORKFLOWS is not set"
    elif ! [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
      why="GITHUB_REPOSITORY is not owner/repo (got '${repo}')"
    # Only the owner/repo part is compared case-insensitively (GitHub's names are); the path must
    # be exactly .github/workflows/ghcr-cleanup.yml, the one workflow builds wait for.
    elif [[ "${wref%%/.github/*}" == "$wref" ]] || [[ "${wref%%/.github/*}" == */*/* ]] \
      || [[ "$(printf '%s' "${wref%%/.github/*}" | tr '[:upper:]' '[:lower:]')" != "$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]')" ]] \
      || ! [[ "${wref#*/*/}" == ".github/workflows/ghcr-cleanup.yml@"?* ]]; then
      why="GITHUB_WORKFLOW_REF is not ${repo}/.github/workflows/ghcr-cleanup.yml@<ref> (got '${wref}')"
    fi
    [ -z "$why" ] || die "--apply deletes only in a run of .github/workflows/ghcr-cleanup.yml: ${why}. Builds wait only for that workflow's runs, so a delete from anywhere else could overlap a push. Run without --apply to plan; delete through the workflow (CONTRIBUTING.md, GHCR retention & cleanup)."
  fi
fi

[ -d images ] || die "run from the repo root (no images/ in $(pwd))"
for t in gh crane jq; do command -v "$t" > /dev/null 2>&1 || die "${t} not found on PATH"; done

# The commit the repo pins are read from: the checkout's HEAD (the workflow checks out the
# default branch). --apply compares it with the default branch's head before each package's
# DELETEs (pins_current). Only --apply with GITHUB_REPOSITORY (a workflow run, or the tests'
# override) reads it; a dry-run or a local plan never runs git.
PIN_COMMIT=""
if [ "$APPLY" = 1 ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
  [[ "$GITHUB_REPOSITORY" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
    || die "GITHUB_REPOSITORY is not owner/repo (got '${GITHUB_REPOSITORY}')"
  command -v git > /dev/null 2>&1 || die "git not found on PATH (--apply compares the checkout's HEAD with the default branch)"
  PIN_COMMIT=$(git rev-parse --verify HEAD 2> /dev/null) || PIN_COMMIT=""
  [[ "$PIN_COMMIT" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] \
    || die "--apply reads the repo pins from a git checkout, but its HEAD cannot be read in $(pwd) (got '${PIN_COMMIT}')"
fi

# ---------------------------------------------------------------------------------------------
# Allowlist
# ---------------------------------------------------------------------------------------------
declare -A ALLOW=()
shopt -s nullglob
for yaml in images/*/image.yaml; do
  dir=$(dirname "$yaml")
  [ -f "${dir}/Containerfile" ] || continue
  name=$(sed -nE 's/^name:[[:space:]]*["'\'']?([^"'\''#[:space:]]+)["'\'']?[[:space:]]*(#.*)?$/\1/p' "$yaml" | head -n 1)
  [[ "$name" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || die "${yaml}: no valid top-level name:"
  # build.yml publishes ghcr.io/<owner>/<directory>: a different name: would allowlist a package
  # this repo does not publish and leave the published one out.
  [ "$name" = "$(basename "$dir")" ] || die "${yaml}: name: ${name} differs from its directory ($(basename "$dir"))"
  ALLOW["$name"]=1
  if [[ "$name" =~ ^(.+)-ubi[0-9]+$ ]]; then ALLOW["${BASH_REMATCH[1]}"]=1; fi
done
for cf in images/*/Containerfile; do
  [ -f "$(dirname "$cf")/image.yaml" ] || echo "WARN: $(dirname "$cf") has no image.yaml; not allowlisted"
done
shopt -u nullglob
mapfile -t ALL < <(printf '%s\n' "${!ALLOW[@]}" | sed '/^$/d' | sort)
if [ "${#PACKAGES[@]}" -gt 0 ]; then
  for p in "${PACKAGES[@]}"; do
    [ -n "${ALLOW[$p]:-}" ] || die "--package ${p} is not allowlisted (allowlist: ${ALL[*]:-none})"
  done
  mapfile -t TARGETS < <(printf '%s\n' "${PACKAGES[@]}" | sort -u)
else
  TARGETS=("${ALL[@]}")
fi

if [ "$APPLY" = 1 ]; then MODE=APPLY; else MODE=DRY-RUN; fi
echo "GHCR cleanup for ghcr.io/${ORG}: ${MODE}; min-age ${MIN_AGE_DAYS}d, keep-superseded ${KEEP_SUPERSEDED}, max-delete ${MAX_DELETE}"
echo "Packages: ${TARGETS[*]:-(none)}"

WORK=$(mktemp -d)
PLAN_TMP=""
trap 'rm -rf "$WORK"; if [ -n "$PLAN_TMP" ]; then rm -f "$PLAN_TMP"; fi' EXIT

summary() { if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }
oneline() { tr '\n' ' ' < "$1" | head -c "${2:-300}"; }

# ---------------------------------------------------------------------------------------------
# Busy guard: the cleanup side of the GHCR publish lock (scripts/ghcr-publish-lock.sh, which
# also explains why it excludes a DELETE overlapping a push; every GHCR-publishing job waits on
# it from the other side). busy returns 0 (and sets BUSY) while a GHCR_CLEANUP_BUSY_WORKFLOWS
# workflow has an active run, 1 when none has, and 2 when the Actions API cannot tell (the
# reason is on stderr): the callers then fail closed, as nothing else proves that no build is
# publishing. Without GHCR_CLEANUP_BUSY_WORKFLOWS it returns 1: only a dry-run (or the tests'
# override) gets this far without it, as --apply requires it.
# ---------------------------------------------------------------------------------------------
BUSY=""
busy() {
  [ -n "${GHCR_CLEANUP_BUSY_WORKFLOWS:-}" ] || return 1
  local rc=0
  [[ "${GITHUB_REPOSITORY:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
    || die "GHCR_CLEANUP_BUSY_WORKFLOWS needs GITHUB_REPOSITORY=owner/repo"
  # shellcheck disable=SC2086  # a comma- or space-separated list of workflow files
  BUSY=$(bash "$LOCK" check ${GHCR_CLEANUP_BUSY_WORKFLOWS//,/ } 2> "$WORK/busy.err") || rc=$?
  case "$rc" in
    3) return 0 ;;
    0) return 1 ;;
  esac
  echo "ERROR: busy guard (${GHCR_CLEANUP_BUSY_WORKFLOWS}): $(oneline "$WORK/busy.err")" >&2
  return 2
}

# ---------------------------------------------------------------------------------------------
# Default-branch guard (--apply with GITHUB_REPOSITORY, i.e. in the workflow). The repo pins are
# read once, from the checkout (PIN_COMMIT), but a merge to the default branch during the run
# can pin a digest this run is about to delete; the busy guard sees build runs only. So right
# before each package's DELETEs it reads the default branch's head (repos/<repo>/commits lists
# the default branch, newest first). pins_current returns 0 when the head is PIN_COMMIT, or
# when the compare PIN_COMMIT...head shows the head strictly ahead with no file the pin scan
# reads changed (pin_source, both the name and the name before a rename); 1 (PINS_WHY says
# why) when one changed, or may have: not ahead (history was rewritten, and a three-dot
# compare would not show what the head lacks), or a file list at the API's 300-file cap; 2
# (PINS_WHY) when the API cannot tell. Without PIN_COMMIT it returns 0: only a dry-run (which
# deletes nothing) or the tests' override without GITHUB_REPOSITORY gets there.
# ---------------------------------------------------------------------------------------------
# pin_source <path>: 0 if a PIN_GLOBS glob matches <path> (in [[ ]] a * also matches /, so it can
# only err toward a path the pin scan does not read).
pin_source() {
  local g
  for g in "${PIN_GLOBS[@]}"; do
    # shellcheck disable=SC2053  # unquoted on purpose: the glob is the pattern
    if [[ "$1" == $g ]]; then return 0; fi
  done
  return 1
}
PINS_WHY=""
pins_current() {
  local out head meta status n names f changed=()
  [ -n "$PIN_COMMIT" ] || return 0
  if ! out=$(gh api "repos/${GITHUB_REPOSITORY}/commits?per_page=1" 2> "$WORK/head.err"); then
    PINS_WHY="cannot read the default branch's head: $(oneline "$WORK/head.err" 200)"
    return 2
  fi
  if ! head=$(printf '%s\n' "$out" \
         | jq -er '.[0].sha | select(type == "string" and test("^[0-9a-f]{40}([0-9a-f]{24})?$"))' 2> /dev/null); then
    PINS_WHY="cannot read the default branch's head: unexpected answer: $(printf '%s' "$out" | tr '\n' ' ' | head -c 200)"
    return 2
  fi
  [ "$head" != "$PIN_COMMIT" ] || return 0
  if ! out=$(gh api "repos/${GITHUB_REPOSITORY}/compare/${PIN_COMMIT}...${head}" 2> "$WORK/head.err"); then
    PINS_WHY="the default branch moved from ${PIN_COMMIT} (the repo pins' commit) to ${head}, and the comparison cannot be read: $(oneline "$WORK/head.err" 200)"
    return 2
  fi
  if ! meta=$(printf '%s\n' "$out" | jq -er '
         select((.status | type) == "string" and (.files | type) == "array"
                and all(.files[]; (.filename | type) == "string"))
         | "\(.status) \(.files | length)"' 2> /dev/null) \
     || ! names=$(printf '%s\n' "$out" | jq -r '.files[] | .filename, (.previous_filename | strings)' 2> /dev/null); then
    PINS_WHY="the default branch moved from ${PIN_COMMIT} (the repo pins' commit) to ${head}, and the comparison cannot be read: unexpected answer: $(printf '%s' "$out" | tr '\n' ' ' | head -c 200)"
    return 2
  fi
  read -r status n <<< "$meta"
  if [ "$status" != ahead ]; then
    PINS_WHY="the default branch moved from ${PIN_COMMIT} (the repo pins' commit) to ${head}, which is not ahead of it (${status}: rewritten history), so its repo pins may differ"
    return 1
  fi
  if [ "$n" -ge 300 ]; then
    PINS_WHY="the default branch moved from ${PIN_COMMIT} (the repo pins' commit) to ${head}, changing ${n} files, as many as the API lists, so a repo pin file may be among them"
    return 1
  fi
  while IFS= read -r f; do
    if [ -n "$f" ] && pin_source "$f"; then changed+=("$f"); fi
  done <<< "$names"
  [ "${#changed[@]}" -gt 0 ] || return 0
  PINS_WHY="the default branch moved from ${PIN_COMMIT} (the repo pins' commit) to ${head}, changing repo pin file(s) $(printf '%s\n' "${changed[@]}" | sort -u | paste -sd' ' -)"
  return 1
}

rc=0
busy || rc=$?
case "$rc" in
  0) echo "::notice::GHCR cleanup skipped: ${BUSY}. Nothing listed or deleted; the next run retries."
     summary "GHCR cleanup skipped: ${BUSY}. Nothing listed or deleted; the next run retries."
     exit 0 ;;
  2) echo "Nothing listed or deleted: cannot prove that no ${GHCR_CLEANUP_BUSY_WORKFLOWS} run is publishing."
     exit 1 ;;
esac

# ---------------------------------------------------------------------------------------------
# Plan
# ---------------------------------------------------------------------------------------------
# Repo pins: every ghcr.io/<org>/<pkg>[:tag]@sha256:<64hex>, comment lines included (keeping a
# version is always safe), in the files PIN_GLOBS match. The default-branch guard
# (pin_source) matches changed paths against the same globs.
PIN_GLOBS=('images/*/Containerfile' 'docker-bake.hcl')
PIN_FILES=()
for g in "${PIN_GLOBS[@]}"; do
  # shellcheck disable=SC2086  # unquoted on purpose: the glob expands to the files
  for f in $g; do if [ -f "$f" ]; then PIN_FILES+=("$f"); fi; done
done
# pins_of <pkg>: JSON array of the pinned digests; 1 if a pin file cannot be read (the reason is
# in $WORK/grep.err). grep exits 1 for "no match" but 2 for a read error, which must not pass
# for "no pins": that would make the pinned versions deletable.
pins_of() {
  local re="ghcr\\.io/${ORG}/${1//./\\.}(:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127})?@sha256:[0-9a-f]{64}" rc=0
  : > "$WORK/pins.txt"
  if [ "${#PIN_FILES[@]}" -gt 0 ]; then
    grep -hoE "$re" "${PIN_FILES[@]}" > "$WORK/pins.txt" 2> "$WORK/grep.err" || rc=$?
    [ "$rc" -le 1 ] || return 1
  fi
  sed 's/.*@//' "$WORK/pins.txt" | sort -u | jq -R . | jq -s .
}

# resolve_tags <pkg> <out.json>: {"<tag>": "<digest>"} for every registry tag; 1 on failure
# (the reason is in $WORK/crane.err), including a tag jq cannot add to the map: a map missing a
# tag would leave that tag's versions without their root.
resolve_tags() {
  local pkg=$1 out=$2 tag dig
  crane ls "ghcr.io/${ORG}/${pkg}" > "$WORK/tags.txt" 2> "$WORK/crane.err" || return 1
  : > "$WORK/tags.ndjson"
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    dig=$(crane digest "ghcr.io/${ORG}/${pkg}:${tag}" 2> "$WORK/crane.err") || return 1
    if ! [[ "$dig" =~ ^sha256:[0-9a-f]{64}$ ]]; then
      echo "bad digest '${dig}' for tag ${tag}" > "$WORK/crane.err"; return 1
    fi
    jq -nc --arg t "$tag" --arg d "$dig" '{key: $t, value: $d}' >> "$WORK/tags.ndjson" 2> "$WORK/crane.err" \
      || return 1
  done < "$WORK/tags.txt"
  jq -s from_entries "$WORK/tags.ndjson" > "$out" 2> "$WORK/crane.err"
}

# absent_pins <pkg>: JSON array of the package's repo pins that are missing from its versions
# listing AND unknown to the registry (MANIFEST_UNKNOWN, or a bare 404 on the manifest URL).
# A missing pin the registry still serves is left out, so the selector aborts the package: the
# listing is incomplete, and the pinned image's children could be in it without the pin to keep
# them. 1 on any other registry error, which cannot prove the pin absent (the pin and the
# error are in $WORK/<pkg>/absent.err).
absent_pins() {
  local pkg=$1 d="$WORK/$1" dig
  : > "$d/absent.txt"
  while IFS= read -r dig; do
    if crane manifest "ghcr.io/${ORG}/${pkg}@${dig}" > /dev/null 2> "$d/crane.err"; then continue; fi
    if ! grep -qE "MANIFEST_UNKNOWN|/manifests/${dig}: unexpected status code 404( |$)" "$d/crane.err"; then
      { printf '%s: ' "$dig"; cat "$d/crane.err"; } > "$d/absent.err"
      return 1
    fi
    echo "$dig" >> "$d/absent.txt"
  done < <(jq -r --slurpfile v "$d/versions.json" '.[] | select(IN($v[0][].name) | not)' "$d/pins.json")
  jq -R . "$d/absent.txt" | jq -s .
}

# result <pkg> <status> <reason>: a plan entry made without the selector (skip / early abort).
result() {
  jq -n --arg p "$1" --arg s "$2" --arg r "$3" \
    '{package: $p, status: $s, reason: $r, notes: [], keep: [], delete: []}' > "$WORK/$1/plan.json"
}

plan_package() {
  local pkg=$1 d="$WORK/$1" dig
  mkdir -p "$d"
  if ! gh api --paginate --slurp "/orgs/${ORG}/packages/container/${pkg}/versions?per_page=100" \
         > "$d/pages.json" 2> "$d/gh.err"; then
    if grep -q 'HTTP 404' "$d/gh.err"; then
      result "$pkg" skip "not found or not visible to this token (HTTP 404)"
      echo "::warning::${pkg}: not cleaned: the Packages API answers HTTP 404 (not published yet, or not visible to this token). If it is published, give this repository access to it; see CONTRIBUTING.md, GHCR retention & cleanup."
    else result "$pkg" abort "cannot list versions: $(oneline "$d/gh.err")"; fi
    return
  fi
  if ! jq -e 'if type == "array" and all(.[]; type == "array") then add // [] else error("unexpected response") end' \
         "$d/pages.json" > "$d/versions.json" 2> "$d/jq.err"; then
    result "$pkg" abort "cannot parse the versions listing: $(oneline "$d/jq.err")"; return
  fi
  if ! resolve_tags "$pkg" "$d/tags.json"; then
    result "$pkg" abort "cannot resolve registry tags: $(oneline "$WORK/crane.err")"; return
  fi
  if ! pins_of "$pkg" > "$d/pins.json"; then
    result "$pkg" abort "cannot read the repo pins: $(oneline "$WORK/grep.err")"; return
  fi
  if ! absent_pins "$pkg" > "$d/absent.json"; then
    result "$pkg" abort "cannot check a repo pin missing from the versions listing: $(oneline "$d/absent.err")"
    return
  fi
  # The manifest map: each listed version's manifest, read strictly (read_manifest). A manifest
  # the registry does not serve is null, which the selector aborts on; one it serves that cannot
  # be read aborts the package here. Reading it laxly (any body jq could see as an object, one
  # map entry per JSON document, references skipped when not descriptors) could drop a kept
  # index's children from the map, and plan them for deletion.
  : > "$d/manifests.ndjson"
  while IFS= read -r dig; do
    if ! crane manifest "ghcr.io/${ORG}/${pkg}@${dig}" > "$d/m.json" 2> "$d/crane.err"; then
      echo "  WARN   ${pkg}: cannot fetch ${dig}: $(oneline "$d/crane.err" 200)"
      jq -nc --arg k "$dig" '{key: $k, value: null}' >> "$d/manifests.ndjson"
    elif ! jq -cn -L "$SCRIPTS" --arg k "$dig" 'include "ghcr-cleanup-manifest"; read_manifest | {key: $k, value: .}' \
           "$d/m.json" >> "$d/manifests.ndjson" 2> "$d/jq.err"; then
      result "$pkg" abort "cannot read manifest ${dig}: $(oneline "$d/jq.err" 200)"
      return
    fi
  done < <(jq -r -L "$SCRIPTS" 'include "ghcr-cleanup-manifest"; .[].name | select(is_digest)' "$d/versions.json")
  if ! jq -s from_entries "$d/manifests.ndjson" > "$d/manifests.json" 2> "$d/jq.err" \
     || ! jq -n --arg pkg "$pkg" --slurpfile v "$d/versions.json" --slurpfile t "$d/tags.json" \
        --slurpfile p "$d/pins.json" --slurpfile a "$d/absent.json" --slurpfile m "$d/manifests.json" \
        --argjson now "$NOW" --argjson age "$MIN_AGE_DAYS" --argjson ks "$KEEP_SUPERSEDED" \
        --argjson max "$MAX_DELETE" \
        '{package: $pkg, versions: $v[0], tag_digests: $t[0], pins: $p[0], absent_pins: $a[0],
          manifests: $m[0], now: $now, min_age_days: $age, keep_superseded: $ks, max_delete: $max}' \
        > "$d/input.json" 2> "$d/jq.err"; then
    result "$pkg" abort "cannot build the selector's input: $(oneline "$d/jq.err" 200)"
    return
  fi
  if ! jq -f "$SELECT" "$d/input.json" > "$d/plan.json" 2> "$d/jq.err"; then
    result "$pkg" abort "selector failed: $(oneline "$d/jq.err")"
  fi
}

print_plan() {
  jq -r '
    (if .status == "ok" then
       (.keep[] | "  KEEP   \(.digest) id=\(.id) \(.why)\(if (.tags | length) > 0 then " [\(.tags | join(","))]" else "" end)"),
       (.delete[] | "  DELETE \(.digest) id=\(.id) created=\(.created_at)"),
       (.notes[] | "  NOTE   \(.)")
     else empty end),
    (if .status == "ok" then "\(.package): keep \(.keep | length), delete \(.delete | length)"
     elif .status == "skip" then "SKIP \(.package): \(.reason)"
     else "ABORT \(.package): \(.reason) (nothing deleted)" end)' "$WORK/$1/plan.json"
}

for pkg in "${TARGETS[@]}"; do
  echo ""
  echo "== ${pkg}"
  plan_package "$pkg"
  print_plan "$pkg"
done

# write_plan: (re)write --plan-out atomically. jq writes a temp file next to it, which is then
# renamed over it, so a run killed mid-write (cancelled, timed out) leaves the previous complete
# plan for the workflow's upload step, never an empty or half-written one.
write_plan() {
  [ -n "$PLAN_OUT" ] && [ "${#TARGETS[@]}" -gt 0 ] || return 0
  local files=() pkg
  for pkg in "${TARGETS[@]}"; do files+=("$WORK/$pkg/plan.json"); done
  PLAN_TMP=$(mktemp "${PLAN_OUT}.XXXXXX")
  jq -s --arg org "$ORG" --arg mode "$MODE" --argjson now "$NOW" --argjson age "$MIN_AGE_DAYS" \
        --argjson ks "$KEEP_SUPERSEDED" --argjson max "$MAX_DELETE" \
        '{org: $org, mode: $mode, now: $now, min_age_days: $age, keep_superseded: $ks, max_delete: $max,
          packages: .}' "${files[@]}" > "$PLAN_TMP"
  mv -f "$PLAN_TMP" "$PLAN_OUT"
  PLAN_TMP=""
}
write_plan

RC=0
for pkg in "${TARGETS[@]}"; do
  if [ "$(jq -r .status "$WORK/$pkg/plan.json")" = abort ]; then RC=1; fi
done

# ---------------------------------------------------------------------------------------------
# Apply
# ---------------------------------------------------------------------------------------------
# verify <pkg>: after the package's DELETEs, everything a tag or a repo pin reaches must still
# resolve. The tags are listed and resolved AGAIN, because a tag can move between the pre-delete
# check and the DELETEs (e.g. to a new index that reuses a child that was just deleted). Walks,
# through index children and .subject links: the planned tagged and pinned roots, and every
# tag's CURRENT target. Fails (1) if the tags cannot be listed or resolved, if a tag from the
# plan is gone, or if any digest it reaches does not resolve; prints each problem.
# Fail-closed reads: every jq exit status is checked, so a tag map, plan or manifest that jq
# cannot read fails the verify instead of shortening the walk. Each manifest is read as
# planning read it (read_manifest, scripts/ghcr-cleanup-manifest.jq): one JSON object; its
# manifests, if present, a list of descriptors and its subject, if present, a descriptor; and
# every child or subject digest a sha256 digest.
verify() {
  local pkg=$1 d="$WORK/$1" dig bad=0 queue=() line
  local -A seen=()
  if resolve_tags "$pkg" "$d/tags.after.json"; then
    if jq -r --slurpfile now "$d/tags.after.json" \
         'to_entries[] | .key as $t | select($now[0] | has($t) | not) | "\($t) (was \(.value))"' \
         "$d/tags.json" > "$d/gone.txt" 2> "$d/jq.err"; then
      while IFS= read -r line; do
        echo "  VERIFY FAILED ${pkg}: tag ${line} is gone"
        bad=1
      done < "$d/gone.txt"
    else
      echo "  VERIFY FAILED ${pkg}: cannot compare its tags with the plan's: $(oneline "$d/jq.err" 200)"
      bad=1
    fi
    if jq -r '.[]' "$d/tags.after.json" > "$d/roots.txt" 2> "$d/jq.err"; then
      mapfile -t queue < "$d/roots.txt"
    else
      echo "  VERIFY FAILED ${pkg}: cannot read its current tag targets: $(oneline "$d/jq.err" 200)"
      bad=1
    fi
  else
    echo "  VERIFY FAILED ${pkg}: cannot re-list its tags: $(oneline "$WORK/crane.err" 200)"
    bad=1
  fi
  if jq -r '.keep[] | select(.why == "tagged" or .why == "pinned") | .digest' "$d/plan.json" \
       > "$d/roots.txt" 2> "$d/jq.err"; then
    mapfile -t -O "${#queue[@]}" queue < "$d/roots.txt"
  else
    echo "  VERIFY FAILED ${pkg}: cannot read the plan's tagged and pinned roots: $(oneline "$d/jq.err" 200)"
    bad=1
  fi
  while [ "${#queue[@]}" -gt 0 ]; do
    dig=${queue[0]}; queue=("${queue[@]:1}")
    if ! [[ "$dig" =~ ^sha256:[0-9a-f]{64}$ ]]; then
      echo "  VERIFY FAILED ${pkg}: '${dig}' is not a digest"
      bad=1
      continue
    fi
    [ -z "${seen[$dig]:-}" ] || continue
    seen[$dig]=1
    if ! crane manifest "ghcr.io/${ORG}/${pkg}@${dig}" > "$d/v.json" 2> "$d/crane.err"; then
      echo "  VERIFY FAILED ${pkg}: ${dig}: $(oneline "$d/crane.err" 200)"
      bad=1
    elif jq -rn -L "$SCRIPTS" 'include "ghcr-cleanup-manifest"; read_manifest | manifest_refs' "$d/v.json" \
           > "$d/refs.txt" 2> "$d/jq.err"; then
      mapfile -t -O "${#queue[@]}" queue < "$d/refs.txt"
    else
      echo "  VERIFY FAILED ${pkg}: ${dig}: unreadable manifest: $(oneline "$d/jq.err" 200)"
      bad=1
    fi
  done
  return "$bad"
}

# not_applied <pkg> <reason>: record that an ok plan with deletions was not applied (the run
# stopped before it); nothing of it was deleted.
not_applied() {
  echo "  NOT APPLIED $1: $2"
  jq --arg r "$2" '.not_applied = $r' "$WORK/$1/plan.json" > "$WORK/$1/p.json"
  mv "$WORK/$1/p.json" "$WORK/$1/plan.json"
}

# mark_abort <pkg> <reason>: turn an ok plan into an abort before any DELETE.
mark_abort() {
  echo "ABORT $1: $2 (nothing deleted; the next run re-plans)"
  jq --arg r "$2" '.status = "abort" | .reason = $r' "$WORK/$1/plan.json" > "$WORK/$1/p.json"
  mv "$WORK/$1/p.json" "$WORK/$1/plan.json"
  RC=1
}

apply_package() {
  local pkg=$1 d="$WORK/$1" id dig parents p rc same verify_status=skipped
  local -A failed=()
  : > "$d/deleted.ndjson"; : > "$d/failed.ndjson"; : > "$d/skipped.ndjson"
  if ! resolve_tags "$pkg" "$d/tags.now.json"; then
    mark_abort "$pkg" "cannot re-resolve tags before deleting: $(oneline "$WORK/crane.err" 200)"; return
  fi
  # Fail-closed: a comparison jq cannot make is never "unchanged".
  if ! same=$(jq -n --slurpfile a "$d/tags.json" --slurpfile b "$d/tags.now.json" '$a == $b' 2> "$d/jq.err"); then
    mark_abort "$pkg" "cannot compare the tags with the plan's: $(oneline "$d/jq.err" 200)"; return
  fi
  if [ "$same" != true ]; then
    mark_abort "$pkg" "tags changed since planning"; return
  fi
  # The DELETEs, parents first, read in full before the last look below: a delete list jq
  # cannot read aborts the package instead of deleting part of it, or none of it unnoticed.
  if ! jq -r '.delete[] | [(.id | tostring), .digest, (.parents | join(" "))] | @tsv' "$d/plan.json" \
       > "$d/delete.tsv" 2> "$d/jq.err"; then
    mark_abort "$pkg" "cannot read the plan's deletions: $(oneline "$d/jq.err" 200)"; return
  fi
  # The last looks before this package's DELETEs, after everything else. First the
  # default-branch guard: a merge that changed a repo pin since this run read them stops it.
  rc=0
  pins_current || rc=$?
  case "$rc" in
    1) echo "::notice::GHCR cleanup stopped before deleting from ${pkg}: ${PINS_WHY}. The next run re-plans with the current pins."
       summary "GHCR cleanup stopped before deleting from ${pkg}: ${PINS_WHY}. The next run re-plans with the current pins."
       STOP=$PINS_WHY
       not_applied "$pkg" "not applied: ${STOP}; nothing deleted, the next run re-plans"
       return ;;
    2) echo "ERROR: default-branch guard: ${PINS_WHY}" >&2
       STOP="the default-branch guard could not tell whether the repo pins changed (${PINS_WHY})"
       RC=1
       not_applied "$pkg" "not applied: ${STOP}; nothing deleted"
       return ;;
  esac
  # Then the busy guard. A build that becomes active after this look finds this run in progress
  # (it has been since before the look), and so waits (publish lock) until the run has ended.
  rc=0
  busy || rc=$?
  case "$rc" in
    0) echo "::notice::GHCR cleanup stopped before deleting from ${pkg}: ${BUSY}. The next run retries."
       summary "GHCR cleanup stopped before deleting from ${pkg}: ${BUSY}. The next run retries."
       STOP="a build is running (${BUSY})"
       not_applied "$pkg" "not applied: ${STOP}; nothing deleted, the next run re-plans"
       return ;;
    2) STOP="the busy guard could not tell whether a build is publishing"
       RC=1
       not_applied "$pkg" "not applied: ${STOP}; nothing deleted"
       return ;;
  esac
  while IFS=$'\t' read -r id dig parents; do
    for p in $parents; do
      if [ -n "${failed[$p]:-}" ]; then
        echo "  SKIP   ${dig} id=${id}: its parent ${p} was not deleted"
        failed[$dig]=1
        echo "$id" >> "$d/skipped.ndjson"
        continue 2
      fi
    done
    if gh api --method DELETE "/orgs/${ORG}/packages/container/${pkg}/versions/${id}" > /dev/null 2> "$d/gh.err"; then
      echo "  DELETED ${dig} id=${id}"
      echo "$id" >> "$d/deleted.ndjson"
    else
      echo "  DELETE FAILED ${pkg} ${dig} id=${id}: $(oneline "$d/gh.err" 200)"
      failed[$dig]=1
      jq -nc --argjson id "$id" --arg e "$(oneline "$d/gh.err" 200)" '{id: $id, error: $e}' >> "$d/failed.ndjson"
      RC=1
    fi
  done < "$d/delete.tsv"

  if [ -s "$d/deleted.ndjson" ]; then
    if verify "$pkg"; then
      verify_status=ok
    else
      verify_status=failed
      RC=1
      # Something this run deleted may be needed after all: delete nothing more, anywhere.
      STOP="post-delete verify failed for ${pkg}"
      echo "  Restore what was deleted from ${pkg} (possible for 30 days):"
      jq -r --arg org "$ORG" --arg pkg "$pkg" \
        '"    gh api -X POST /orgs/\($org)/packages/container/\($pkg)/versions/\(.)/restore"' "$d/deleted.ndjson"
    fi
  fi
  jq --slurpfile del "$d/deleted.ndjson" --slurpfile fail "$d/failed.ndjson" \
     --slurpfile skip "$d/skipped.ndjson" --arg v "$verify_status" \
     '.applied = {deleted: $del, failed: $fail, skipped: $skip, verify: $v}' "$d/plan.json" > "$d/p.json"
  mv "$d/p.json" "$d/plan.json"
}

if [ "$APPLY" = 1 ]; then
  echo ""
  # STOP, once set (a failed post-delete verify, or the default-branch or busy guard before a
  # package's DELETEs), leaves every later package unapplied. Planning aborts (RC=1) still fail
  # the run.
  STOP=""
  for pkg in "${TARGETS[@]}"; do
    [ "$(jq -r '.status == "ok" and (.delete | length) > 0' "$WORK/$pkg/plan.json")" = true ] || continue
    echo "== apply ${pkg}"
    if [ -n "$STOP" ]; then
      not_applied "$pkg" "not applied: ${STOP}; nothing deleted, the next run re-plans"
      continue
    fi
    apply_package "$pkg"
    # Per package, so a run cancelled or timed out mid-apply still leaves (and the workflow still
    # uploads) the ids of every package it finished. A package cut off mid-way has no `applied`:
    # its `delete` list is then the superset to restore from.
    write_plan
  done
  write_plan
fi

# ---------------------------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------------------------
TABLE=("| package | status | tags | keep | delete | deleted | note |" "|---|---|---|---|---|---|---|")
for pkg in "${TARGETS[@]}"; do
  TABLE+=("$(jq -r '
    "| \(.package) | \(.status) | \([.keep[].tags[]] | length) | \(.keep | length) | \(.delete | length) | "
    + (if .applied then "\(.applied.deleted | length)"
         + ([ (if (.applied.failed | length) > 0 then "\(.applied.failed | length) failed" else empty end),
              (if (.applied.skipped | length) > 0 then "\(.applied.skipped | length) skipped" else empty end) ]
            | if length > 0 then " (\(join(", ")))" else "" end)
       elif .not_applied then "0 (not applied)"
       else "-" end)
    + " | \(.reason // .not_applied // (if .applied then "verify \(.applied.verify)" else "" end) | gsub("[|]"; "/")) |"' \
    "$WORK/$pkg/plan.json")")
done
echo ""
echo "Mode: ${MODE}"
printf '%s\n' "${TABLE[@]}"
summary "## GHCR cleanup (${MODE})" "" \
  "min-age ${MIN_AGE_DAYS}d, keep-superseded ${KEEP_SUPERSEDED}, max-delete ${MAX_DELETE}" "" "${TABLE[@]}"
if [ "$APPLY" = 1 ]; then
  echo "Deleted versions can be restored for 30 days: gh api -X POST /orgs/${ORG}/packages/container/<pkg>/versions/<id>/restore (ids in the plan)."
else
  echo "Report only: nothing was deleted. Re-run with --apply to delete the versions marked DELETE."
fi
if [ "$RC" -ne 0 ]; then
  echo "Exit 1: a package aborted, a DELETE failed, post-apply verify failed or a guard could not query the API (see ABORT / FAILED / NOT APPLIED lines)."
fi
exit "$RC"
