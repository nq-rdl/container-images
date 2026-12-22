# shellcheck shell=bash
# Platform helpers (image index and image.yaml) shared by the three base-pin checks:
# tests/test-chained-bases-reachable.sh, the FROM-pin step in
# .github/workflows/validate-base-pins.yml and .github/workflows/base-drift.yml.
# The logic lives in scripts/lib/platforms.jq.
# Tests: tests/test-platforms-lib.sh.
#
# Source it from bash (`source scripts/lib/platforms.sh`). It sets no shell options and defines
# only the functions below. Needs jq >= 1.6 on PATH.
#
# Exit status of all four functions:
#   0  success (result on stdout, nothing on stderr)
#   1  the input is bad: a verdict on the data (reason on stderr, nothing on stdout)
#   2  the check could not run: jq is missing or failed (jq too old, a crash, a platforms.jq that
#      does not compile). The reason ("cannot be checked: ...", with jq's own error text) is on
#      stderr. Callers that act on a data verdict (base-drift skips the image) must fail on 2.
# On failure the reason is worded to follow the image reference, so
# `x=$(index_platforms <<<"$mf" 2>&1)` gives the platforms or the reason.
#
#   index_platforms
#       Reads one manifest (crane manifest output) on stdin. On success prints the runnable
#       platforms of the image index on one line: space-separated, sorted, unique, each
#       os/arch[/variant] exactly as the index spells it. Attestation entries (unknown/unknown,
#       or annotated vnd.docker.reference.type=attestation-manifest) and platform-less entries
#       (no platform, or neither os nor architecture set) are left out. A platform component that
#       is set (not missing, null or "") must be a non-empty string in containerd's platform
#       specifier alphabet, [A-Za-z0-9_.-] ([A-Za-z0-9_-] for os), and not "." or ".." (see
#       component_problem in platforms.jq); os and architecture must be set together.
#       Status 1 on a non-JSON input, a non-index, an empty index, an index with no runnable
#       entry ("is not a non-empty image index", "lists no runnable platforms (...)"), or an
#       entry that is not an object or whose platform is malformed ("has an invalid index entry
#       at manifests[N]: ...", "has an invalid index platform at manifests[N]: ...").
#
#   missing_platforms "<have>" <want>...
#       <have> is index_platforms output. Every argument is data, never a jq option: a <want>
#       such as '-r', '--' or '--arg' is an invalid wanted platform (status 1) like any other.
#       Prints, one per line and once, each wanted platform
#       that <have> does not cover, in canonical form; prints nothing when all are covered.
#       Platforms compare in canonical form, containerd's platforms.Normalize spelling (see
#       canonical in platforms.jq): arm64 = arm64/v8, arm64/9 = arm64/v9, arm = arm/v7,
#       amd64 = amd64/v1, aarch64 = arm64, x86_64 = amd64, i386 = 386, armhf = arm/v7,
#       armel = arm/v6, macos = darwin, case-insensitively; arm/v6 is not arm/v7.
#       Status 1 on a platform that is not os/arch[/variant] or has a part outside that
#       alphabet, checked before any normalization; the reason says which side it came from:
#       'invalid wanted platform "...": ...' (a <want>) or 'invalid index platform "...": ...'
#       (<have>), the platform shown as JSON with non-ASCII characters as \uXXXX escapes.
#
#   canonical_platforms <want>...
#       Validates wanted platforms without an index: prints each in canonical form, one per line
#       and once, in the given order. Status 1 on a malformed one, as missing_platforms. Lets a
#       caller reject a bad image.yaml platform before any registry call (the guard does, so its
#       bootstrap skip cannot hide one).
#
#   platforms_from_json
#       Reads one image.yaml on stdin as JSON, as `yq -o=json '.' image.yaml` (yq v4) prints it, and
#       prints its platforms one per line, each exactly as written: the .platforms list, or
#       linux/amd64 when the document or .platforms is null. One YAML value is one platform: status
#       1 when the input is not a single JSON document ("is not a single YAML document"), the
#       document is not a mapping, .platforms is not a list or is an empty one ("has an invalid
#       platforms value: ..."), or an item is not a string, is empty or contains a line feed or
#       carriage return ("has an invalid platforms item at platforms[N]: ..."), so a multi-line
#       value cannot be read as several platforms. The reason is worded to follow the image.yaml
#       path. The values are not otherwise validated: pass them to canonical_platforms or
#       missing_platforms, which judge them as written.

_PLATFORMS_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# _platforms_jq <jq args>...: runs a platforms.jq program that catches every data error itself and
# prints "ok" and then its result lines, or a single "error <reason>" line; relays that as
# described above. Any other outcome (jq missing, jq exiting non-zero, other output) is status 2.
_platforms_jq() {
  local out errf jqerr rc=0
  if ! command -v jq >/dev/null 2>&1; then
    printf '%s\n' "cannot be checked: jq is not on PATH" >&2; return 2
  fi
  errf=$(mktemp) || { printf '%s\n' "cannot be checked: mktemp failed" >&2; return 2; }
  out=$(jq -r -L "$_PLATFORMS_LIB_DIR" "$@" 2>"$errf") || rc=$?
  jqerr=$(cat "$errf"); rm -f "$errf"
  if [ "$rc" -ne 0 ]; then
    jqerr=${jqerr//$'\n'/; }
    printf '%s\n' "cannot be checked: jq failed: ${jqerr:-exit status $rc}" >&2; return 2
  fi
  case "$out" in
    ok) return 0 ;;
    ok$'\n'*) printf '%s\n' "${out#ok$'\n'}" ;;
    "error "*) printf '%s\n' "${out#error }" >&2; return 1 ;;
    *) printf '%s\n' "cannot be checked: unexpected jq output" >&2; return 2 ;;
  esac
}

index_platforms() {
  # The input is read as text and parsed inside the program, so a non-JSON input is a data error
  # (status 1) and a jq exit status other than 0 can only mean jq itself failed (status 2).
  # [fromjson?] rather than a nested try/catch: jq 1.6's inner try also catches errors raised
  # further down the pipeline, which would hide the index_platforms reasons.
  _platforms_jq --raw-input --slurp '
    include "platforms";
    try (
      [fromjson?]
      | if length == 1 then .[0]
        else error("is not a non-empty image index (not a single JSON document)") end
      | index_platforms | join(" ") | ("ok", .)
    ) catch ("error " + tostring)'
}

platforms_from_json() {
  # Read as text and parsed inside the program, as in index_platforms: a non-JSON input or a
  # second document (a multi-document image.yaml) is a data error (status 1), not a jq failure.
  _platforms_jq --raw-input --slurp '
    include "platforms";
    try (
      [fromjson?]
      | if length == 1 then .[0] else error("is not a single YAML document") end
      | platforms_from_json | ("ok", .[])
    ) catch ("error " + tostring)'
}

canonical_platforms() {
  # With nothing on the index side, every wanted platform is missing: missing_platforms prints
  # them all, canonical and de-duplicated, and validates them the same way.
  missing_platforms "" "$@"
}

missing_platforms() {
  local have=$1
  shift
  # The wanted platforms are data, never jq options: jq still parses options after --args, so
  # '-r', '-c' or '--arg' would be taken as one (status 0 or 2 instead of the data verdict). The
  # '--' after --args ends option parsing, so every value lands in $ARGS.positional verbatim; it
  # must come after the program: jq 1.6 and 1.7.0 reject a '--' before it (1.7.1 and later accept
  # it there, but then treat everything after it as positional, --args included).
  # <have> is safe as it is: --arg takes its value verbatim.
  # shellcheck disable=SC2016  # $have and $ARGS are jq variables, not shell ones
  _platforms_jq --null-input --arg have "$have" '
    include "platforms";
    try (
      [$have | split(" ")[] | select(. != "") | canonical_platform("index")] as $h
      | reduce ($ARGS.positional[] | canonical_platform("wanted") | select(IN($h[]) | not)) as $m
          ([]; if any(.[]; . == $m) then . else . + [$m] end)
      | ("ok", .[])
    ) catch ("error " + tostring)' --args -- "$@"
}
