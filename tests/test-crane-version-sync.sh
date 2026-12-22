#!/usr/bin/env bash
# Offline check (no network): the crane that CI installs is deterministic, checksum-verified and
# the same version as the crane in pixi.lock, which local `pixi run` tasks use.
#
#   1. pixi.lock pins exactly one crane version across its platforms.
#   2. .github/actions/setup-crane/action.yml defines CRANE_VERSION exactly once, equal to (1).
#   3. The action pins a SHA-256 for each runner arch it supports (X64, ARM64); every
#      CRANE_SHA256* value is 64 lowercase hex.
#   4. The action downloads releases/download/v${CRANE_VERSION}/ with curl --retry and a
#      per-attempt --max-time, verifies the download with `sha256sum -c` and runs
#      `$(crane version)` after install (non-comment lines only).
#   5. No workflow uses a third-party *setup-crane action (they install an unpinned crane).
#   6. Every workflow that runs a crane subcommand uses ./.github/actions/setup-crane.
#   7. .github/workflows/validate-base-pins.yml, which runs this check in CI, triggers on every
#      input of it: its on.pull_request.paths and on.push.paths each list .github/workflows/**,
#      .github/actions/setup-crane/**, pixi.lock and tests/** (this script). (5) and (6) scan
#      EVERY workflow, so a narrower filter would let a PR that changes only another workflow
#      (e.g. build.yml adding a third-party setup-crane) skip the check. Only block-sequence
#      `paths:` lists under a block `on:` mapping are parsed; anything else FAILs loudly.
#
# A crane bump in pixi.lock (e.g. after `pixi update`) therefore fails here until the action's
# CRANE_VERSION is bumped in the same PR, with both SHA-256s (a stale SHA-256 is well-formed, so
# only the action's own `sha256sum -c` in CI catches it). The action header has the steps.
# (6) is checked per workflow file, not per job.
# Hermetic cases: tests/test-crane-version-sync-fixtures.sh.
#
# Portable to macOS's bash 3.2 and BSD userland (osx-arm64 is a declared pixi platform), as well
# as GNU/Linux CI: no mapfile/readarray, associative arrays or GNU-only grep/sed options.
set -euo pipefail

# Must run from the repo root: every path below is repo-root-relative.
[ -f pixi.lock ] && [ -d .github/workflows ] \
  || { echo "ERROR: run from the repo root (pixi.lock and .github/workflows/ not found from $(pwd))"; exit 1; }

ACTION=.github/actions/setup-crane/action.yml
FAILURES=0
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }
pass() { echo "PASS: $1"; }

# Value of every `<KEY>: <value>` line matching the ERE key pattern $1 in $2 (quotes and a
# trailing comment stripped), one per line.
yaml_values() {
  grep -E "^[[:space:]]*$1:" "$2" \
    | sed -E 's/^[^:]*:[[:space:]]*//; s/[[:space:]]+#.*$//; s/["'\'']//g; s/[[:space:]]*$//' || true
}

# 1. pixi.lock: one crane version (package URLs look like .../linux-64/crane-0.21.6-<build>.conda).
# Arrays are filled with while-read loops: bash 3.2 has no mapfile.
lock_versions=()
while IFS= read -r v; do lock_versions+=("$v"); done \
  < <(grep -oE '/crane-[0-9]+\.[0-9]+\.[0-9]+-' pixi.lock | sed -E 's#^/crane-##; s#-$##' | sort -u)
lock_v=""
if [ "${#lock_versions[@]}" -eq 1 ]; then
  lock_v="${lock_versions[0]}"
  pass "pixi.lock pins crane ${lock_v}"
elif [ "${#lock_versions[@]}" -eq 0 ]; then
  fail "pixi.lock: no crane package found"
else
  fail "pixi.lock: expected one crane version across platforms, got: ${lock_versions[*]}"
fi

if [ ! -f "$ACTION" ]; then
  fail "${ACTION} missing (the pinned, checksum-verified crane installer CI must use)"
else
  # 2. One CRANE_VERSION, equal to the lock.
  act_versions=()
  while IFS= read -r v; do act_versions+=("$v"); done < <(yaml_values 'CRANE_VERSION' "$ACTION")
  if [ "${#act_versions[@]}" -ne 1 ]; then
    fail "${ACTION}: expected exactly one CRANE_VERSION definition, got ${#act_versions[@]}: ${act_versions[*]:-}"
  elif [ -z "$lock_v" ]; then
    fail "${ACTION}: CRANE_VERSION ${act_versions[0]} cannot be compared (no single pixi.lock crane version)"
  elif [ "${act_versions[0]}" != "$lock_v" ]; then
    fail "${ACTION}: CRANE_VERSION ${act_versions[0]} != pixi.lock crane ${lock_v}"
  else
    pass "${ACTION}: CRANE_VERSION ${act_versions[0]} == pixi.lock crane ${lock_v}"
  fi

  # 3. SHA-256 pins: one per supported arch, all well-formed.
  for arch in X64 ARM64; do
    [ -n "$(yaml_values "CRANE_SHA256_${arch}" "$ACTION")" ] \
      || fail "${ACTION}: no CRANE_SHA256_${arch} pinned"
  done
  n=0
  while IFS= read -r h; do
    n=$((n + 1))
    [[ "$h" =~ ^[0-9a-f]{64}$ ]] || fail "${ACTION}: CRANE_SHA256 value '${h}' is not 64 lowercase hex"
  done < <(yaml_values 'CRANE_SHA256_[A-Z0-9_]+' "$ACTION")
  if [ "$n" -gt 0 ]; then pass "${ACTION}: ${n} CRANE_SHA256 pin(s) checked"; fi

  # 4. The pin drives the download, which is verified, and the installed binary is checked.
  # Matched against non-comment lines only, so the header's prose (or a comment left behind
  # when the code is removed) cannot satisfy a check.
  act_body=$(grep -vE '^[[:space:]]*#' "$ACTION" || true)
  # shellcheck disable=SC2016  # ${CRANE_VERSION} is matched literally, not expanded
  grep -qF 'releases/download/v${CRANE_VERSION}/' <<<"$act_body" \
    || fail "${ACTION}: download URL is not releases/download/v\${CRANE_VERSION}/ (the pin must drive the download)"
  grep -qE 'sha256sum[[:space:]]+(-c|--check)' <<<"$act_body" \
    || fail "${ACTION}: download is not checksum-verified (sha256sum -c)"
  # The invocation itself, $(crane version): the words alone also occur in ::error:: messages.
  grep -qE '\$\([[:space:]]*crane[[:space:]]+version[[:space:]]*\)' <<<"$act_body" \
    || fail "${ACTION}: installed crane is not checked with 'crane version' (no \$(crane version) call)"
  # A transient Releases failure is retried, and each attempt is time-bounded: curl retries a
  # timed-out attempt, but without a cap a transfer that stalls after connecting never times out.
  grep -qE -- '--retry[[:space:]]+[1-9]' <<<"$act_body" \
    || fail "${ACTION}: download is not retried (curl --retry N)"
  grep -qE -- '--max-time[[:space:]]+[1-9]' <<<"$act_body" \
    || fail "${ACTION}: download attempt is not time-bounded (curl --max-time)"
fi

# 5 + 6. Workflows. Comment lines are ignored so prose mentioning crane cannot trip (6).
shopt -s nullglob
crane_cmd='(^|[^[:alnum:]_.-])crane[[:space:]]+(auth|append|blob|catalog|config|copy|cp|delete|digest|edit|export|flatten|index|ls|manifest|mutate|pull|push|rebase|registry|tag|validate|version)([^[:alnum:]_-]|$)'
for wf in .github/workflows/*.yml .github/workflows/*.yaml; do
  body=$(grep -vE '^[[:space:]]*#' "$wf" || true)
  if grep -qE "uses:[[:space:]]*[\"']?[^.[:space:]\"'][^[:space:]]*setup-crane" <<<"$body"; then
    fail "${wf}: uses a third-party setup-crane action (use ./.github/actions/setup-crane)"
  fi
  if grep -qE "$crane_cmd" <<<"$body"; then
    if grep -qE "uses:[[:space:]]*[\"']?\./\.github/actions/setup-crane([\"'[:space:]]|$)" <<<"$body"; then
      pass "${wf}: runs crane via ./.github/actions/setup-crane"
    else
      fail "${wf}: runs crane but does not use ./.github/actions/setup-crane"
    fi
  fi
done

# 7. The workflow that runs this check triggers on each of its inputs.
# on_paths <workflow>: print "<event> <path>" for each item of a block-sequence
# on.<event>.paths list (quotes and a trailing comment stripped). A flow-style `on:` or `paths:`
# prints nothing, which the caller reports as a missing filter entry (fail-closed).
on_paths() {
  awk '
    { sub(/\r$/, "") }
    /^[^[:space:]#]/ { inon = ($0 ~ /^["\047]?on["\047]?:[[:space:]]*(#.*)?$/); evind = -1; next }
    !inon { next }
    /^[[:space:]]*(#.*)?$/ { next }           # blank and comment lines
    {
      match($0, /^[[:space:]]*/); cur = RLENGTH; line = substr($0, cur + 1)
      if (evind < 0) evind = cur
      if (cur <= evind) {                     # an event: pull_request:, push:, ...
        ev = line; sub(/:.*/, "", ev); keyind = -1; inpaths = 0; next
      }
      if (keyind < 0) keyind = cur
      if (cur == keyind && line !~ /^-/) {    # a key of the event: paths:, branches:, ...
        inpaths = (line ~ /^paths:[[:space:]]*(#.*)?$/); next
      }
      if (inpaths && line ~ /^-/) {
        v = line; sub(/^-[[:space:]]*/, "", v); sub(/[[:space:]]+#.*$/, "", v); sub(/[[:space:]]+$/, "", v)
        if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2)
        print ev " " v
      }
    }' "$1"
}
VALIDATE_WF=.github/workflows/validate-base-pins.yml
if [ ! -f "$VALIDATE_WF" ]; then
  fail "${VALIDATE_WF} missing (the workflow that runs this check)"
else
  wf_paths=$(on_paths "$VALIDATE_WF")
  for ev in pull_request push; do
    ok=1
    for p in '.github/workflows/**' '.github/actions/setup-crane/**' 'pixi.lock' 'tests/**'; do
      if ! grep -qxF -- "$ev $p" <<<"$wf_paths"; then
        fail "${VALIDATE_WF}: on.${ev}.paths lacks '${p}' (this check reads it; a PR changing only it would skip the check)"
        ok=0
      fi
    done
    if [ "$ok" -eq 1 ]; then pass "${VALIDATE_WF}: on.${ev}.paths includes every input of this check"; fi
  done
fi

echo ""
if [ "$FAILURES" -gt 0 ]; then
  echo "${FAILURES} crane pin problem(s). To bump crane, follow the steps in the header of ${ACTION}."
  exit 1
fi
echo "CI crane pin is consistent with pixi.lock (${lock_v})"; exit 0
