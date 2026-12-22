#!/usr/bin/env bash
# GHCR publish lock (issue #64): mutual exclusion between the jobs that publish to GHCR and the
# GHCR cleanup, built on the GitHub Actions API's view of which workflow runs are active. Both
# sides call this script: the cleanup's check counts a build run in any active status, a
# publisher's wait only a cleanup run in progress (why that is enough: Protocol, below).
#
# Usage:
#   scripts/ghcr-publish-lock.sh check WORKFLOW...
#       One look (the cleanup's busy guard). Exit 0: no run of any WORKFLOW is active. Exit 3:
#       one is; stdout names it ("<workflow>: <n> run(s) <status>"). Exit 1: the Actions API
#       could not tell (stderr says why). No retry: the cleanup then deletes nothing, and its
#       next run looks again.
#   scripts/ghcr-publish-lock.sh wait [--timeout-minutes N] WORKFLOW...
#       Before a GHCR push: poll until no run of any WORKFLOW is in progress (exit 0), backing
#       off 15 s, 30 s, 60 s, then 120 s between looks. Each look asks for in_progress runs
#       only, one API call per workflow (so a matrix of waiting jobs stays well inside the
#       token's rate limit); a run that is only requested, pending, waiting or queued does not
#       hold the push (Protocol, below). An Actions API error (or an answer without a run
#       count) is retried up to 3 times, with the same backoff; a look that gets an answer
#       resets that count. Exit 1 at a 4th error in a row, or when a look that found a run in
#       progress, or got an error, ends N minutes (default 90, longer than the cleanup job's
#       60-minute timeout) or more after the wait began: never publish while a cleanup may be
#       deleting. The N minutes are a deadline on the clock (date +%s), so time spent in API
#       calls counts as well as the backoff, and each `gh api` call is bounded by the time left
#       (at least 1 s) with coreutils `timeout` when it is on PATH (GitHub's ubuntu runners
#       have it), so a look cannot run long past the deadline. Without `timeout` a call is not
#       bounded: a call that hangs runs until the job's own timeout-minutes, and a look that
#       answers "none in progress" after the deadline still lets the push go ahead. That is
#       safe: however late it arrives, the answer is from after this build became active, so a
#       cleanup that was not in progress then had either ended or not checked yet, and any
#       check it makes while this build is active sees the build and stops (Protocol). Only a
#       look whose every query answered, without an error, that no run is in progress lets the
#       push go ahead.
#   Exit 2: usage error (also: GITHUB_REPOSITORY is not owner/repo, or a WORKFLOW is not a file
#   in this checkout's .github/workflows, so a typo cannot pass for "no runs").
# WORKFLOW is a workflow file name in .github/workflows (e.g. build.yml). Needs GITHUB_REPOSITORY
# and gh credentials (GH_TOKEN) with actions: read; plus jq, and for wait date (and, if present,
# timeout).
#
# A workflow GitHub has not registered yet has no runs: its runs query answers HTTP 404. That is
# ghcr-cleanup.yml until it is on the default branch (GitHub registers a workflow that only has
# schedule and workflow_dispatch triggers from the default branch alone), so every build of a
# branch that adds it would otherwise fail its wait step. The 404 counts as "none active" only
# once the repository's complete workflow list (GET .../actions/workflows, which keeps every
# workflow that ever had a run, deleted files included) proves the workflow is not on it; a 404
# for a listed workflow, or a list the API cannot give in full, is an error as usual.
#
# Protocol. A run is ACTIVE while its status is requested, pending, waiting, queued or
# in_progress: from before its first step runs until its last job has ended. It is IN PROGRESS
# once a runner runs its job, and only then do its steps run (a cleanup's checks and DELETEs,
# a publisher's wait and pushes).
#   - Cleanup (.github/workflows/ghcr-cleanup.yml -> scripts/ghcr-purge.sh, with
#     GHCR_CLEANUP_BUSY_WORKFLOWS=build.yml): `check build.yml`, all five active statuses,
#     before it lists anything, and again right before each package's first DELETE (after that
#     package's tag re-check). An active build.yml run stops it: nothing more is deleted.
#   - Publisher (every build.yml job that pushes to GHCR): `wait ghcr-cleanup.yml` in a step
#     before its first push: it waits while a cleanup run is in progress.
# Why a DELETE and a push can never overlap: take a DELETE by a cleanup run C, the check C made
# right before it, and a publisher job P of a build.yml run B. C is in progress from before
# that check until after its last DELETE (both are steps of its one job); B is active from
# before P's wait until after P's last push (P is one of B's jobs). At C's check, B was
# active, had ended, or was not active yet:
#   - B was active: C saw it and made no DELETE after the check.
#   - B had ended: so had P's pushes, all of them before the check, so before the DELETE.
#   - B was not active yet: it became active after the check, so P's wait looked after the
#     check too, and so did the look that let P push, however late its answer arrived. C was
#     then either still in progress, and P waited for it to end, or had ended already: either
#     way P pushed only after C's last DELETE. C cannot have been merely queued (or
#     requested, pending, waiting) at P's look: it was in progress at its check, before that
#     look.
# So a cleanup that is not yet in progress when a publisher looks has not checked yet and
# cannot be deleting; any check it makes before that publisher's last push sees the build,
# still active, and stops it before it deletes. The publisher therefore does not wait for it.
# Waiting would deadlock: with every runner slot held by publishing jobs that wait, a queued
# cleanup never gets a runner, and the builds wait until their timeout. The cleanup never
# waits, so it cannot deadlock either: one that sees a build stops deleting and ends. It keeps
# all five statuses: stopping for a build that is only queued just defers a cleanup, and it
# also stops for a queued build whose older build.yml publishes without waiting (Residual
# assumptions).
# Residual assumptions:
#   - Status freshness: the Actions API reports a build.yml run as active as soon as it is, and
#     a cleanup run as in progress by the time it makes its first check (it has then been in
#     progress through its checkout, setup and pre-flight test). The check queries the five
#     statuses one by one, in lifecycle order, so a run that advances while they are queried
#     is still seen by a later query.
#   - Every build.yml definition that can still run has the wait step. A workflow_dispatch from
#     a branch that predates the lock, or a re-run of a run that predates it (GitHub allows
#     re-runs for 30 days), runs an older build.yml that publishes without waiting. The
#     cleanup's per-package check still sees such a run (it is a build.yml run), so the
#     exposure is a run that becomes active after a package's last check, during the seconds
#     to minutes until that package's last DELETE. CONTRIBUTING.md ("Enabling deletion")
#     makes this a prerequisite: deletion is enabled no sooner than 30 days after the lock
#     reached the default branch, and only once no pre-lock branch is still built.
# Cost: pull_request builds run the wait step too. They make Actions API calls and wait while a
# cleanup run is in progress (e.g. the Sunday 03:17 UTC run), and any active build.yml run, a
# pull request's included, stops a cleanup.
set -euo pipefail

ACTIVE_STATUSES="requested pending waiting queued in_progress"
RETRIES=3   # wait: API errors in a row that are retried before the job fails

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
WORKFLOWS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.github/workflows"
for wf in "$@"; do
  case "$wf" in ''|*[!A-Za-z0-9_.-]*) die "invalid workflow file name '${wf}'" ;; esac
  [ -f "${WORKFLOWS_DIR}/${wf}" ] || die "'${wf}' is not a workflow file in ${WORKFLOWS_DIR}"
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

# now: epoch seconds. wait's deadline is on this clock, so API calls count toward it.
now() { date -u +%s; }
# gh_api <path>: `gh api <path>`, its answer on stdout and its stderr in ERRF. In wait (once
# DEADLINE is set) it is bounded by the time left before DEADLINE, at least 1 s (`timeout 0`
# would mean no bound), when coreutils timeout is on PATH (TIMEOUT_CMD); a call cut off there
# fails (exit 124) and says so in ERRF. Without timeout the call is not bounded (see Usage).
DEADLINE="" TIMEOUT_CMD=""
gh_api() {
  local left rc=0
  if [ -z "$DEADLINE" ] || [ -z "$TIMEOUT_CMD" ]; then
    gh api "$1" 2> "$ERRF"
    return
  fi
  left=$((DEADLINE - $(now)))
  [ "$left" -ge 1 ] || left=1
  "$TIMEOUT_CMD" "$left" gh api "$1" 2> "$ERRF" || rc=$?
  if [ "$rc" -eq 124 ]; then
    echo "no answer within the ${left}s left of the ${TIMEOUT_MIN} min wait" >> "$ERRF"
  fi
  return "$rc"
}

# registered <workflow>: 0 when the repository's workflow list has .github/workflows/<workflow>,
# 1 when the complete list does not, 2 when the API cannot tell (ERR says why).
registered() {
  local p=".github/workflows/$1" page=1 seen=0 total=0 n has out res
  while [ "$page" -le 10 ]; do
    if ! out=$(gh_api "repos/${REPO}/actions/workflows?per_page=100&page=${page}"); then
      ERR="cannot list the workflows of ${REPO}: $(tr '\n' ' ' < "$ERRF" | cut -c1-300)"
      return 2
    fi
    if ! res=$(printf '%s\n' "$out" | jq -er --arg p "$p" '
        select((.total_count | type) == "number" and (.workflows | type) == "array"
               and all(.workflows[]; (.path | type) == "string"))
        | "\(.total_count) \(.workflows | length) \(any(.workflows[]; .path == $p))"' 2> /dev/null); then
      ERR="unexpected answer listing the workflows of ${REPO}: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"
      return 2
    fi
    read -r total n has <<< "$res"
    [ "$has" = false ] || return 0
    if [ "$total" -eq 0 ]; then
      # Cannot be complete: the workflow that runs this script is registered.
      ERR="the workflow list of ${REPO} is empty"
      return 2
    fi
    seen=$((seen + n))
    [ "$seen" -lt "$total" ] || return 1
    [ "$n" -gt 0 ] || break
    page=$((page + 1))
  done
  ERR="the workflow list of ${REPO} ended after ${seen} of its ${total} workflows"
  return 2
}

# runs_in <workflow> <status>...: for each status in turn, count the workflow's runs
# in it. 0 and FOUND="<workflow>: <n> run(s) <status>" at the first status with runs; 1 when
# none has any (or the workflow is not registered, so it has no runs); 2 when the API cannot
# tell (ERR says why). Any answer without a numeric total_count is "cannot tell", never "none".
FOUND="" ERR="" NOTED=" "
runs_in() {
  local wf=$1 st out n rc
  shift
  for st in "$@"; do
    if ! out=$(gh_api "repos/${REPO}/actions/workflows/${wf}/runs?status=${st}&per_page=1"); then
      ERR="cannot list ${wf} runs (status ${st}): $(tr '\n' ' ' < "$ERRF" | cut -c1-300)"
      grep -q 'HTTP 404' "$ERRF" || return 2
      rc=0
      registered "$wf" || rc=$?
      case "$rc" in
        0) ERR="${ERR} (yet ${wf} is a registered workflow of ${REPO})"; return 2 ;;
        2) return 2 ;;
      esac
      case "$NOTED" in *" ${wf} "*) ;; *)
        NOTED="${NOTED}${wf} "
        echo "GHCR publish lock: ${wf} is not registered in ${REPO} yet (not on the default branch), so no run of it can be active." >&2 ;;
      esac
      return 1
    fi
    if ! n=$(printf '%s\n' "$out" | jq -er '.total_count | numbers' 2> /dev/null); then
      ERR="unexpected answer listing ${wf} runs (status ${st}): $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"
      return 2
    fi
    if [ "$n" -gt 0 ]; then FOUND="${wf}: ${n} run(s) ${st}"; return 0; fi
  done
  return 1
}
# active WORKFLOW...: check's look, every ACTIVE status of every workflow. Returns as runs_in.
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
# running WORKFLOW...: wait's look, in_progress only (Protocol). Returns as runs_in.
running() {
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

# wait. Only a look that ends in rc 1 (every query answered: nothing in progress) publishes, even
# one that ends past the deadline (a slow call without timeout; safe, see Usage). An API error
# (rc 2) is retried like a busy look, up to RETRIES times in a row; any look that gets an answer
# (rc 0: a run is in progress) resets the count. The limit is a deadline on the clock (now), not
# a sum of the backoff: a slow API call uses up the wait as much as a sleep does.
TIMEOUT_CMD=$(command -v timeout || true)
limit=$((TIMEOUT_MIN * 60)) start=$(now) delay=15 errors=0
DEADLINE=$((start + limit))
while :; do
  rc=0
  running "$@" || rc=$?
  case "$rc" in
    1) echo "GHCR publish lock: no $* run is in progress; publishing."; exit 0 ;;
    0) errors=0 ;;
    *) errors=$((errors + 1))
       if [ "$errors" -gt "$RETRIES" ]; then
         echo "::error::GHCR publish lock: ${ERR}, still failing after ${RETRIES} retries. Not publishing: a GHCR cleanup could be deleting versions this push reuses."
         exit 1
       fi ;;
  esac
  t=$(now)
  waited=$((t - start))
  if [ "$t" -ge "$DEADLINE" ]; then
    if [ "$rc" -eq 0 ]; then
      echo "::error::GHCR publish lock: still ${FOUND} after ${TIMEOUT_MIN} min of waiting. Not publishing while a GHCR cleanup may be deleting; re-run this job once it has finished."
    else
      echo "::error::GHCR publish lock: ${ERR}, and the ${TIMEOUT_MIN} min of waiting are spent (no time left to retry). Not publishing: a GHCR cleanup could be deleting versions this push reuses."
    fi
    exit 1
  fi
  [ "$delay" -le $((DEADLINE - t)) ] || delay=$((DEADLINE - t))
  if [ "$rc" -eq 0 ]; then
    echo "GHCR publish lock: ${FOUND}; a push now could reuse a version it is deleting. Next look in ${delay}s (waited ${waited}s of ${limit}s)."
  else
    echo "GHCR publish lock: ${ERR}. Retry ${errors} of ${RETRIES} in ${delay}s (waited ${waited}s of ${limit}s)."
  fi
  sleep "$delay"
  delay=$((delay * 2))
  [ "$delay" -le 120 ] || delay=120
done
