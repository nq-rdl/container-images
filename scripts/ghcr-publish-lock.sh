#!/usr/bin/env bash
# GHCR publish lock (issue #64): mutual exclusion between the jobs that publish to GHCR and the
# GHCR cleanup, built on the GitHub Actions API's view of which workflow runs are active. Both
# sides call this script, so both use the same list of active run statuses.
#
# Usage:
#   scripts/ghcr-publish-lock.sh check WORKFLOW...
#       One look (the cleanup's busy guard). Exit 0: no run of any WORKFLOW is active. Exit 3:
#       one is; stdout names it ("<workflow>: <n> run(s) <status>"). Exit 1: the Actions API
#       could not tell (stderr says why).
#   scripts/ghcr-publish-lock.sh wait [--timeout-minutes N] WORKFLOW...
#       Before a GHCR push: poll until no run of any WORKFLOW is active (exit 0), backing off
#       15 s, 30 s, 60 s, then 120 s between looks. Exit 1 on an API error, or once N minutes
#       (default 90, longer than the cleanup job's 60-minute timeout) were spent waiting: never
#       publish while a cleanup may be deleting. Each look first asks for in_progress runs only
#       (one API call per workflow: the state a running cleanup is in, so a matrix of waiting
#       jobs stays well inside the token's rate limit); only when that finds none does it make
#       the full check, which alone can let the push go ahead.
#   Exit 2: usage error (also: GITHUB_REPOSITORY is not owner/repo).
# WORKFLOW is a workflow file name in .github/workflows (e.g. build.yml). Needs GITHUB_REPOSITORY
# and gh credentials (GH_TOKEN) with actions: read; plus jq.
#
# Protocol. A run is ACTIVE while its status is requested, pending, waiting, queued or
# in_progress: from before its first step runs until its last job has ended.
#   - Cleanup (.github/workflows/ghcr-cleanup.yml -> scripts/ghcr-purge.sh, with
#     GHCR_CLEANUP_BUSY_WORKFLOWS=build.yml): `check build.yml` before it lists anything, and
#     again right before each package's first DELETE (after that package's tag re-check). An
#     active build.yml run stops it: nothing more is deleted.
#   - Publisher (every build.yml job that pushes to GHCR): `wait ghcr-cleanup.yml` in a step
#     before its first push.
# Why a DELETE and a push can never overlap: take a DELETE by a cleanup run C, the check C made
# right before it, and a publisher job P of a build.yml run B. C is active from before that
# check until after its last DELETE; B is active from before P's wait until after P's last push.
#   - If B was active at C's check, C saw it and made no DELETE after it.
#   - Otherwise B became active after the check, so P's wait looked after the check too. C was
#     then either still active, and P waited for it to end, or had ended already: either way
#     P pushed only after C's last DELETE.
# Either the cleanup backs off (a build is visible) or the publisher waits (a cleanup is
# visible). The cleanup never waits, so there is no deadlock: a cleanup that sees a build stops
# deleting and ends, and the build then goes ahead.
# Residual assumption: the Actions API reports a run as active as soon as it is (status
# freshness). The statuses are queried one by one, in lifecycle order, so a run that advances
# while they are queried is still seen by a later query.
set -euo pipefail

ACTIVE_STATUSES="requested pending waiting queued in_progress"

usage() { sed -n '/^# Usage/,/^#   Exit 2/p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "ERROR: ghcr-publish-lock: $*" >&2; exit 2; }

[ $# -ge 1 ] || die "needs a mode: check or wait (see --help)"
MODE=$1
shift
case "$MODE" in
  check|wait) ;;
  -h|--help) usage; exit 0 ;;
  *) die "unknown mode '${MODE}' (check or wait)" ;;
esac
TIMEOUT_MIN=90
while [ $# -gt 0 ]; do
  case "$1" in
    --timeout-minutes)
      [ "$MODE" = wait ] || die "--timeout-minutes is for wait only"
      [ $# -ge 2 ] || die "--timeout-minutes needs a value"
      case "$2" in ''|*[!0-9]*) die "--timeout-minutes needs a non-negative integer (got '$2')" ;; esac
      TIMEOUT_MIN=$((10#$2))
      shift 2 ;;
    -*) die "unknown option $1" ;;
    *) break ;;
  esac
done
[ $# -ge 1 ] || die "name at least one workflow file (e.g. build.yml)"
for wf in "$@"; do
  case "$wf" in ''|*[!A-Za-z0-9_.-]*) die "invalid workflow file name '${wf}'" ;; esac
done
REPO=${GITHUB_REPOSITORY:-}
case "$REPO" in
  */*/*|/*|*/|'') die "needs GITHUB_REPOSITORY=owner/repo (got '${REPO}')" ;;
  *[!A-Za-z0-9_./-]*) die "needs GITHUB_REPOSITORY=owner/repo (got '${REPO}')" ;;
  */*) ;;
  *) die "needs GITHUB_REPOSITORY=owner/repo (got '${REPO}')" ;;
esac
for t in gh jq; do command -v "$t" > /dev/null 2>&1 || die "${t} not found on PATH"; done

ERRF=$(mktemp "${TMPDIR:-/tmp}/ghcr-publish-lock.XXXXXX")
trap 'rm -f "$ERRF"' EXIT

# runs_in <workflow> <status>...: for each status in turn, count the workflow's runs
# in it. 0 and FOUND="<workflow>: <n> run(s) <status>" at the first status with runs; 1 when
# none has any; 2 when the API cannot tell (ERR says why). Any answer without a numeric
# total_count is "cannot tell", never "none".
FOUND="" ERR=""
runs_in() {
  local wf=$1 st out n
  shift
  for st in "$@"; do
    if ! out=$(gh api "repos/${REPO}/actions/workflows/${wf}/runs?status=${st}&per_page=1" 2> "$ERRF"); then
      ERR="cannot list ${wf} runs (status ${st}): $(tr '\n' ' ' < "$ERRF" | cut -c1-300)"
      return 2
    fi
    if ! n=$(printf '%s\n' "$out" | jq -er '.total_count | numbers' 2> /dev/null); then
      ERR="unexpected answer listing ${wf} runs (status ${st}): $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"
      return 2
    fi
    if [ "$n" -gt 0 ]; then FOUND="${wf}: ${n} run(s) ${st}"; return 0; fi
  done
  return 1
}
# active WORKFLOW...: the full check, every ACTIVE status of every workflow. Returns as runs_in.
active() {
  local wf rc
  for wf in "$@"; do
    rc=0
    # shellcheck disable=SC2086  # the status list is a space-separated word list
    runs_in "$wf" $ACTIVE_STATUSES || rc=$?
    [ "$rc" -eq 1 ] || return "$rc"
  done
  return 1
}
# probe WORKFLOW...: the cheap look (in_progress only). 0 means active for sure; 1 only means
# "not in progress", which the full check must confirm.
probe() {
  local wf rc
  for wf in "$@"; do
    rc=0
    runs_in "$wf" in_progress || rc=$?
    [ "$rc" -eq 1 ] || return "$rc"
  done
  return 1
}

if [ "$MODE" = check ]; then
  rc=0
  active "$@" || rc=$?
  case "$rc" in
    0) echo "$FOUND"; exit 3 ;;
    1) exit 0 ;;
    *) echo "ERROR: ${ERR}" >&2; exit 1 ;;
  esac
fi

# wait
limit=$((TIMEOUT_MIN * 60)) waited=0 delay=15
while :; do
  rc=0
  probe "$@" || rc=$?
  if [ "$rc" -eq 1 ]; then
    rc=0
    active "$@" || rc=$?
  fi
  case "$rc" in
    1) echo "GHCR publish lock: no $* run is active; publishing."; exit 0 ;;
    2) echo "::error::GHCR publish lock: ${ERR}. Not publishing: a GHCR cleanup could be deleting versions this push reuses."
       exit 1 ;;
  esac
  if [ "$waited" -ge "$limit" ]; then
    echo "::error::GHCR publish lock: still ${FOUND} after ${TIMEOUT_MIN} min of waiting. Not publishing while a GHCR cleanup may be deleting; re-run this job once it has finished."
    exit 1
  fi
  [ "$delay" -le $((limit - waited)) ] || delay=$((limit - waited))
  echo "GHCR publish lock: ${FOUND}; a push now could reuse a version it is deleting. Next look in ${delay}s (waited ${waited}s of ${limit}s)."
  sleep "$delay"
  waited=$((waited + delay))
  delay=$((delay * 2))
  [ "$delay" -le 120 ] || delay=120
done
