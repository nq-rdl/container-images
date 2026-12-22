#!/usr/bin/env bash
# The policy workflow installs its own conftest (CONFTEST_VERSION in policy.yml), while
# `pixi run policy-check` uses the conftest pinned in pixi.lock. Nothing else ties the two:
# a `pixi update` could move the local checks to a new conftest while CI kept the old one.
# This check fails unless
#   - policy.yml has exactly one `CONFTEST_VERSION=X.Y.Z` line;
#   - the download URL is built from ${CONFTEST_VERSION}, and the one
#     `# SHA-256 of conftest_<version>_Linux_x86_64.tar.gz` comment, which says what
#     CONFTEST_SHA256 was taken for, names X.Y.Z (checking the checksum itself needs the
#     network; a wrong one fails at `sha256sum -c` in CI);
#   - every conftest-<version>-<build>.conda (or .tar.bz2) entry in pixi.lock, one per
#     platform, has that version: no entry, or two versions, fails;
#   - the pull_request and the push `paths:` lists (flow style, one line each) both name
#     pyproject.toml and pixi.lock, so a change to either re-runs this check.
#
# Usage, from the repo root:
#   tests/test-conftest-version-sync.sh [POLICY_YML PIXI_LOCK]
#       Check the files (default: .github/workflows/policy.yml and pixi.lock).
#   tests/test-conftest-version-sync.sh --self-test
#       Run the check on temp copies of the real files, edited to drift, and assert that
#       each copy passes, or fails with exactly the one expected FAIL line.
#
# Mutations that turn --self-test red (each was checked):
#   - versions=$(... | head -n 1) (a second pixi.lock version ignored): lock-one-platform-bumped
#   - no leading "/" in LOCK_ENTRY_RE (name not anchored): lock-unrelated-packages
#   - the version sed takes ([0-9]+\.[0-9]+\.[0-9]+).*, not the whole field up to
#     "-<build>.conda" (version end not anchored): lock-near-miss-version
#   - VERSION_RE without ^ and $: workflow-near-miss-version
#   - no "(]|,)" after the item in paths_item_re: push-paths-near-miss
#   - no "(\[|,)" before the item in paths_item_re: pull-request-paths-prefixed
#   - the CONFTEST_VERSION= grep piped to tail -n 1 (a second line ignored):
#     workflow-two-versions
#
# Bash 3.2 and BSD userland: no mapfile, no grep -P, no sed -i, no arrays under set -u.
set -euo pipefail

WORKFLOW_DEFAULT=.github/workflows/policy.yml
LOCK_DEFAULT=pixi.lock

VERSION_RE='^[0-9]+\.[0-9]+\.[0-9]+$'
# A conda package file named exactly conftest: name-version-build, and neither version nor
# build has a "-" (pytest-conftest-1-0.conda and conftest-docs-1-0.conda do not match).
LOCK_ENTRY_RE='/conftest-[^-/[:space:]]+-[^-/[:space:]]+\.(conda|tar\.bz2)$'
CHECKSUM_COMMENT_RE='^[[:space:]]*#.*SHA-256 of conftest_[^_[:space:]]*_Linux_x86_64\.tar\.gz'

FAILURES=0
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }
pass() { echo "PASS: $1"; }

# count_lines <text>: the number of lines in text (0 for "").
count_lines() {
  if [ -z "$1" ]; then echo 0; else printf '%s\n' "$1" | wc -l | tr -d ' '; fi
}

# paths_item_re <file name>: an item of a flow-style list, quoted or not.
paths_item_re() {
  local name
  name=$(printf '%s' "$1" | sed 's/\./\\./g')
  printf '%s' "(\\[|,)[[:space:]]*['\"]?${name}['\"]?[[:space:]]*(]|,)"
}

check_files() {
  local wf=$1 lock=$2 lines n version='' cv bad entries platforms versions event item re
  local f
  for f in "$wf" "$lock"; do
    [ -r "$f" ] || { echo "ERROR: cannot read $f (run from the repo root)"; exit 2; }
  done

  # CI's pin: exactly one CONFTEST_VERSION=X.Y.Z line.
  lines=$(grep -E '^[[:space:]]*CONFTEST_VERSION=' "$wf" || true)
  n=$(count_lines "$lines")
  if [ "$n" -ne 1 ]; then
    fail "$wf: expected one CONFTEST_VERSION= line, found $n"
  else
    version=$(printf '%s\n' "$lines" | sed -E 's/^[[:space:]]*CONFTEST_VERSION=//; s/[[:space:]]+$//')
    if [[ $version =~ $VERSION_RE ]]; then
      pass "$wf: CONFTEST_VERSION=$version"
    else
      fail "$wf: CONFTEST_VERSION value '$version' is not X.Y.Z"
      version=''
    fi
  fi

  # The URL takes the version from the variable, not from a second literal.
  # shellcheck disable=SC2016  # the ${...} is the literal text in policy.yml
  if grep -qF 'releases/download/v${CONFTEST_VERSION}/conftest_${CONFTEST_VERSION}_Linux_x86_64.tar.gz' "$wf"; then
    pass "$wf: the download URL is built from \${CONFTEST_VERSION}"
  else
    fail "$wf: no download URL built from \${CONFTEST_VERSION} (.../v\${CONFTEST_VERSION}/conftest_\${CONFTEST_VERSION}_Linux_x86_64.tar.gz)"
  fi

  # The checksum's comment names the tarball it was taken for.
  lines=$(grep -E "$CHECKSUM_COMMENT_RE" "$wf" || true)
  n=$(count_lines "$lines")
  if [ "$n" -ne 1 ]; then
    fail "$wf: expected one '# SHA-256 of conftest_<version>_Linux_x86_64.tar.gz' comment, found $n"
  else
    cv=$(printf '%s\n' "$lines" | sed -E 's/.*SHA-256 of conftest_([^_[:space:]]*)_Linux_x86_64\.tar\.gz.*/\1/')
    if [ -z "$version" ]; then
      : # no version to compare with; already reported above
    elif [ "$cv" = "$version" ]; then
      pass "$wf: the SHA-256 comment names conftest_${cv}_Linux_x86_64.tar.gz"
    else
      fail "$wf: the SHA-256 comment names conftest_${cv}_Linux_x86_64.tar.gz, not CONFTEST_VERSION=$version (update CONFTEST_SHA256 and its comment with the version)"
    fi
  fi

  # pixi.lock: every conftest entry (one per platform) at one version, equal to CI's.
  bad=$(grep -E '/conftest-[0-9]' "$lock" | grep -vE "$LOCK_ENTRY_RE" || true)
  if [ -n "$bad" ]; then
    fail "$lock: conftest entries not in conftest-<version>-<build>.conda form: $(printf '%s' "$bad" | tr '\n' ' ')"
  fi
  entries=$(grep -E "$LOCK_ENTRY_RE" "$lock" || true)
  platforms=$(printf '%s\n' "$entries" | sed -E 's#.*/([^/]*)/conftest-[^/]*$#\1#' | sort -u | tr '\n' ' ')
  versions=$(printf '%s\n' "$entries" \
    | sed -E 's#.*/conftest-([^-/[:space:]]+)-[^-/[:space:]]+\.(conda|tar\.bz2)$#\1#' | sort -u)
  [ -n "$entries" ] || versions=''
  case $(count_lines "$versions") in
    0)
      fail "$lock: no conftest-<version>-<build>.conda entry" ;;
    1)
      if [ -z "$version" ]; then
        : # no version to compare with; already reported above
      elif [ "$versions" = "$version" ]; then
        pass "$lock: conftest is $version on every platform (${platforms% }), as in $wf"
      else
        fail "$wf has CONFTEST_VERSION=$version but $lock has conftest $versions (update CONFTEST_VERSION, CONFTEST_SHA256 and its comment together)"
      fi ;;
    *)
      fail "$lock: $(count_lines "$versions") conftest versions ($(printf '%s' "$versions" | tr '\n' ' ')); every platform must pin the same one" ;;
  esac

  # Both triggers re-run the workflow when the files that pin or run conftest change.
  for event in pull_request push; do
    lines=$(awk -v ev="$event" '
      /^on:[[:space:]]*$/ { on = 1; next }
      on && /^[^[:space:]#]/ { on = 0 }
      on && /^  [^[:space:]#]/ { cur = $1; sub(/:.*/, "", cur) }
      on && cur == ev && /^    paths:/ { print }
    ' "$wf")
    n=$(count_lines "$lines")
    if [ "$n" -ne 1 ]; then
      fail "$wf: expected one flow-style paths: line under on.$event, found $n"
      continue
    fi
    for item in pyproject.toml pixi.lock; do
      re=$(paths_item_re "$item")
      if [[ $lines =~ $re ]]; then
        pass "$wf: $event paths list $item"
      else
        fail "$wf: $event paths do not list $item, so a change to it would not re-run this workflow"
      fi
    done
  done
}

# --- self-test ----------------------------------------------------------------------------
PASSED=0
FAILED=0

# run_case <name> <pass | text of the one expected FAIL line> <policy.yml> <pixi.lock>
run_case() {
  local name=$1 want=$2 out rc=0 fails nfails ok=no
  out=$("$BASH" "$0" "$3" "$4" 2>&1) || rc=$?
  fails=$(printf '%s\n' "$out" | grep '^FAIL:' || true)
  nfails=$(count_lines "$fails")
  if [ "$want" = pass ]; then
    if [ "$rc" -eq 0 ] && [ "$nfails" -eq 0 ]; then ok=yes; fi
  elif [ "$rc" -eq 1 ] && [ "$nfails" -eq 1 ]; then
    case $fails in *"$want"*) ok=yes ;; esac
  fi
  if [ "$ok" = yes ]; then
    echo "PASS: $name"
    PASSED=$((PASSED + 1))
  else
    if [ "$want" = pass ]; then
      echo "FAIL: $name: expected the check to pass (exit $rc)"
    else
      echo "FAIL: $name: expected exit 1 and one FAIL line containing: $want (exit $rc)"
    fi
    printf '%s\n' "$out" | sed 's/^/  | /'
    FAILED=$((FAILED + 1))
  fi
}

# edit <src> <dst> <sed expression>...: dst is src with the expressions applied. Fails (and
# counts a failed case) if nothing changed, so a layout change cannot make a case vacuous.
edit() {
  local src=$1 dst=$2 arg
  shift 2
  cp "$src" "$dst.in"
  for arg in "$@"; do
    sed -e "$arg" "$dst.in" > "$dst"
    mv "$dst" "$dst.in"
  done
  mv "$dst.in" "$dst"
  if cmp -s "$src" "$dst"; then
    echo "FAIL: setup of $(basename "$dst"): the edit did not change $src (has its layout changed?)"
    FAILED=$((FAILED + 1))
    return 1
  fi
}

self_test() {
  local wf=$WORKFLOW_DEFAULT lock=$LOCK_DEFAULT tmp v
  [ -r "$wf" ] && [ -r "$lock" ] || { echo "ERROR: run from the repo root"; exit 2; }
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/conftest-sync.XXXXXX")
  # shellcheck disable=SC2064  # expand $tmp now
  trap "rm -rf '$tmp'" EXIT
  v=$(sed -n 's/^[[:space:]]*CONFTEST_VERSION=\([0-9.]*\)[[:space:]]*$/\1/p' "$wf")

  local set_v='s/^\([[:space:]]*CONFTEST_VERSION=\).*/\19.9.9/'
  local set_comment='s/\(SHA-256 of conftest_\)[^_]*_/\19.9.9_/'
  local lock_all='s#/conftest-[^-/]*-\([^-/]*\.conda\)$#/conftest-9.9.9-\1#'

  echo "=== the real files ==="
  run_case real-files pass "$wf" "$lock"

  echo "=== pixi.lock drifts ==="
  # `pixi update` moved conftest on every platform; policy.yml kept the old pin.
  edit "$lock" "$tmp/lock-bumped" "$lock_all" \
    && run_case lock-bumped "has conftest 9.9.9" "$wf" "$tmp/lock-bumped"
  # One platform's entry moved: two versions, whichever one CI's pin matches.
  edit "$lock" "$tmp/lock-one-platform-bumped" "/osx-arm64\\/conftest-/$lock_all" \
    && run_case lock-one-platform-bumped "2 conftest versions" "$wf" "$tmp/lock-one-platform-bumped"
  edit "$lock" "$tmp/lock-no-conftest" '/\/conftest-/d' \
    && run_case lock-no-conftest "no conftest-<version>-<build>.conda entry" "$wf" "$tmp/lock-no-conftest"
  # 0.68.0 -> 0.68.0rc1: the pinned version is a prefix of the lock's, not equal to it.
  edit "$lock" "$tmp/lock-near-miss-version" 's#/conftest-\([^-/]*\)-\([^-/]*\.conda\)$#/conftest-\1rc1-\2#' \
    && run_case lock-near-miss-version "has conftest ${v}rc1" "$wf" "$tmp/lock-near-miss-version"
  edit "$lock" "$tmp/lock-unparsed-entry" '/linux-64\/conftest-/s#-[^-/]*\.conda$#.conda#' \
    && run_case lock-unparsed-entry "not in conftest-<version>-<build>.conda form" "$wf" "$tmp/lock-unparsed-entry"
  # Packages whose names only contain "conftest" are not conftest.
  { cat "$lock"
    echo '- conda: https://conda.anaconda.org/conda-forge/noarch/pytest-conftest-9.9.9-pyhd8ed1ab_0.conda'
    echo '- conda: https://conda.anaconda.org/conda-forge/linux-64/conftest-docs-9.9.9-h0_0.conda'
  } > "$tmp/lock-unrelated-packages"
  run_case lock-unrelated-packages pass "$wf" "$tmp/lock-unrelated-packages"
  edit "$lock" "$tmp/lock-tar-bz2-entry" '/linux-64\/conftest-/s#\.conda$#.tar.bz2#' \
    && run_case lock-tar-bz2-entry pass "$wf" "$tmp/lock-tar-bz2-entry"

  echo "=== policy.yml drifts ==="
  # policy.yml bumped alone (version and checksum comment); pixi.lock kept the old one.
  edit "$wf" "$tmp/workflow-bumped" "$set_v" "$set_comment" \
    && run_case workflow-bumped "CONFTEST_VERSION=9.9.9 but" "$tmp/workflow-bumped" "$lock"
  edit "$wf" "$tmp/workflow-no-version" '/^[[:space:]]*CONFTEST_VERSION=/d' \
    && run_case workflow-no-version "expected one CONFTEST_VERSION= line, found 0" "$tmp/workflow-no-version" "$lock"
  edit "$wf" "$tmp/workflow-two-versions" '/^[[:space:]]*CONFTEST_VERSION=/p' \
    && run_case workflow-two-versions "expected one CONFTEST_VERSION= line, found 2" "$tmp/workflow-two-versions" "$lock"
  edit "$wf" "$tmp/workflow-malformed-version" 's/^\([[:space:]]*CONFTEST_VERSION=\).*/\1latest/' \
    && run_case workflow-malformed-version "value 'latest' is not X.Y.Z" "$tmp/workflow-malformed-version" "$lock"
  edit "$wf" "$tmp/workflow-near-miss-version" 's/^\([[:space:]]*CONFTEST_VERSION=.*\)$/\1.1/' \
    && run_case workflow-near-miss-version "value '${v}.1' is not X.Y.Z" "$tmp/workflow-near-miss-version" "$lock"
  # Both pins bumped, but the checksum comment still names the old tarball.
  edit "$wf" "$tmp/workflow-stale-checksum-comment" "$set_v" \
    && edit "$lock" "$tmp/lock-bumped-2" "$lock_all" \
    && run_case workflow-stale-checksum-comment "comment names conftest_${v}_Linux_x86_64.tar.gz, not CONFTEST_VERSION=9.9.9" \
      "$tmp/workflow-stale-checksum-comment" "$tmp/lock-bumped-2"
  edit "$wf" "$tmp/workflow-no-checksum-comment" '/SHA-256 of conftest_/d' \
    && run_case workflow-no-checksum-comment "comment, found 0" "$tmp/workflow-no-checksum-comment" "$lock"
  # shellcheck disable=SC2016  # the ${...} is the literal text in policy.yml
  edit "$wf" "$tmp/workflow-hardcoded-url" 's#v\${CONFTEST_VERSION}/conftest_\${CONFTEST_VERSION}_#v9.9.9/conftest_9.9.9_#' \
    && run_case workflow-hardcoded-url "no download URL built from" "$tmp/workflow-hardcoded-url" "$lock"

  echo "=== policy.yml triggers ==="
  edit "$wf" "$tmp/pull-request-paths-lack-pixi-lock" "/^  pull_request:/,/paths:/s/, *'pixi[.]lock'//" \
    && run_case pull-request-paths-lack-pixi-lock "pull_request paths do not list pixi.lock" \
      "$tmp/pull-request-paths-lack-pixi-lock" "$lock"
  edit "$wf" "$tmp/push-paths-lack-pyproject" "/^  push:/,/paths:/s/, *'pyproject[.]toml'//" \
    && run_case push-paths-lack-pyproject "push paths do not list pyproject.toml" \
      "$tmp/push-paths-lack-pyproject" "$lock"
  edit "$wf" "$tmp/push-paths-near-miss" "/^  push:/,/paths:/s/'pixi[.]lock'/'pixi.lock.orig'/" \
    && run_case push-paths-near-miss "push paths do not list pixi.lock" "$tmp/push-paths-near-miss" "$lock"
  edit "$wf" "$tmp/pull-request-paths-prefixed" "/^  pull_request:/,/paths:/s/'pyproject[.]toml'/'sub\/pyproject.toml'/" \
    && run_case pull-request-paths-prefixed "pull_request paths do not list pyproject.toml" \
      "$tmp/pull-request-paths-prefixed" "$lock"

  echo ""
  echo "Results: ${PASSED} passed, ${FAILED} failed"
  [ "$FAILED" -eq 0 ]
}

if [ "${1:-}" = --self-test ]; then
  self_test
  exit $?
fi

if [ "$#" -ne 0 ] && [ "$#" -ne 2 ]; then
  echo "usage: $0 [POLICY_YML PIXI_LOCK] | --self-test" >&2
  exit 2
fi
check_files "${1:-$WORKFLOW_DEFAULT}" "${2:-$LOCK_DEFAULT}"
echo ""
if [ "$FAILURES" -gt 0 ]; then
  echo "${FAILURES} conftest pin check(s) failed"
  exit 1
fi
echo "policy.yml's conftest pin matches pixi.lock"
