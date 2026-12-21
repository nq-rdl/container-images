# shellcheck shell=bash
# Platform helpers shared by the base-pin checks: tests/test-chained-bases-reachable.sh,
# scripts/repin-chained-base.sh, the FROM-pin step in .github/workflows/validate-base-pins.yml
# and .github/workflows/base-drift.yml.
# The index logic lives in scripts/lib/platforms.jq.
# Tests: tests/test-platforms-lib.sh.
#
# Source it from bash (`source scripts/lib/platforms.sh`). It sets no shell options and defines
# only the functions below. index_platforms and missing_platforms need jq >= 1.6 on PATH;
# declared_platforms needs only a POSIX awk. Bash 3.2 (macOS /bin/bash) and BSD userland suffice.
#
# Exit status of every function:
#   0  success (result on stdout, nothing on stderr)
#   1  the input is bad: a verdict on the data (reason on stderr, nothing on stdout)
#   2  the check could not run: jq is missing or failed (jq too old, a crash, a platforms.jq that
#      does not compile), or awk failed for declared_platforms. The reason ("cannot be
#      checked: ...", with jq's own error text) is on stderr. Callers that act on a data verdict
#      (base-drift skips the image) must fail on 2.
# On failure the reason is worded to follow the image reference (the file path for
# declared_platforms), so `x=$(index_platforms <<<"$mf" 2>&1)` gives the platforms or the reason.
#
#   index_platforms
#       Reads one manifest (crane manifest output) on stdin. On success prints the runnable
#       platforms of the image index on one line: space-separated, sorted, unique, each
#       os/arch[/variant] exactly as the index spells it. Attestation entries (unknown/unknown,
#       or annotated vnd.docker.reference.type=attestation-manifest) are left out.
#       Status 1 on a non-JSON input, a non-index, an empty index or an index with no runnable
#       entry ("is not a non-empty image index", "lists no runnable platforms (...)").
#
#   missing_platforms "<have>" <want>...
#       <have> is index_platforms output. Prints, one per line and once, each wanted platform
#       that <have> does not cover, in canonical form; prints nothing when all are covered.
#       Platforms compare in canonical form: arm64 = arm64/v8, arm = arm/v7, amd64 = amd64/v1,
#       aarch64 = arm64, x86_64 = amd64, case-insensitively; arm/v6 is not arm/v7.
#       Status 1 on a platform that is not os/arch[/variant]; the reason says which side it came
#       from: 'invalid wanted platform "..."' (a <want>) or 'invalid index platform "..."' (<have>).
#
#   declared_platforms <image.yaml>
#       Prints the platforms image.yaml declares, one per line, in file order: the items of the
#       top-level platforms key's block sequence (`- item` lines at one indentation; quotes and
#       comments stripped), or linux/amd64 when the file has no top-level platforms key (the
#       default every base-pin check uses). The key may be spelled `platforms:`,
#       `"platforms":` or `'platforms':`, with spaces before the colon. Status 1, so that a
#       declaration this reader cannot follow fails rather than silently checking linux/amd64
#       only, when the file does not exist ("not found"), or when it has
#         * a platforms key with a value on its line (a flow sequence, anchor, alias, tag, block
#           scalar, scalar or null), a key-like line YAML may read differently, or a key with no
#           items ("has a 'platforms:' key but none parsed ...");
#         * a second top-level platforms key ("has more than one top-level 'platforms:' key ...");
#         * an item that is not an os/arch-shaped plain or quoted scalar at the first item's
#           indentation ("has a 'platforms:' item this reader cannot parse ...");
#         * no platforms key but a column-0 flow mapping, `? ` explicit key or `<<` merge key that
#           could hold one ("cannot tell whether it declares platforms ...").
#       The workflows read image.yaml with yq (`(.platforms // ["linux/amd64"])[]`) instead.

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

missing_platforms() {
  local have=$1
  shift
  # shellcheck disable=SC2016  # $have and $ARGS are jq variables, not shell ones
  _platforms_jq --null-input --arg have "$have" '
    include "platforms";
    try (
      [$have | split(" ")[] | select(. != "") | canonical_platform("index")] as $h
      | reduce ($ARGS.positional[] | canonical_platform("wanted") | select(IN($h[]) | not)) as $m
          ([]; if any(.[]; . == $m) then . else . + [$m] end)
      | ("ok", .[])
    ) catch ("error " + tostring)' --args "$@"
}

declared_platforms() {
  local yaml=$1 out
  if [ ! -f "$yaml" ]; then
    printf '%s\n' "not found" >&2; return 1
  fi
  # POSIX awk only (gawk, mawk, busybox and the BSD awk of macOS), in the C locale so it works on
  # bytes (CR and a UTF-8 BOM are dropped). It prints "ok" and then the platforms, or a single
  # "error <reason>" line; the header above lists what it accepts. key_like matches every
  # column-0 line that may be a platforms key, key only the spellings it reads; blank and
  # comment lines never end the block, and any other line in it must be an item.
  out=$(LC_ALL=C awk -v sq="'" '
    function bad(msg) { err = msg; exit }
    function item_error() {
      bad("has a " K " item this reader cannot parse (line " NR ": " line "); write the list as " \
          sq "  - os/arch" sq " lines at one indentation")
    }
    BEGIN {
      K        = sq "platforms:" sq
      key_like = "^[\"" sq "]?platforms[\"" sq "]?[ \t]*:"
      key      = "^(platforms|\"platforms\"|" sq "platforms" sq ")[ \t]*:([ \t]|$)"
      plain    = "^[A-Za-z0-9][A-Za-z0-9._/-]*$"
      none     = "has a " K " key but none parsed (only block-sequence supported)"
    }
    {
      line = $0
      sub(/\r$/, "", line)
      if (NR == 1 && index(line, "\357\273\277") == 1) line = substr(line, 4)
      if (line ~ /^[ \t]*(#.*)?$/) next
      if (inblk) {
        if (line ~ /^-([ \t]|$)/) item_error()
        if (line ~ /^[ \t]/) {
          if (line !~ /^ +-([ \t]|$)/) item_error()
          match(line, /^ +/)
          if (indent == 0) indent = RLENGTH
          else if (RLENGTH != indent) item_error()
          val = substr(line, RLENGTH + 2)
          sub(/^[ \t]+/, "", val); sub(/[ \t]+#.*$/, "", val); sub(/[ \t]+$/, "", val)
          if (val ~ /^"[^"]*"$/ || val ~ ("^" sq "[^" sq "]*" sq "$"))
            val = substr(val, 2, length(val) - 2)
          if (val !~ plain) item_error()
          items[++n] = val
          next
        }
        inblk = 0
      }
      if (line ~ key_like) {
        if (keyline) bad("has more than one top-level " K " key (lines " keyline " and " NR ")")
        keyline = NR
        rest = line
        sub(/^[^:]*:/, "", rest); sub(/^[ \t]+/, "", rest)
        if (line !~ key || (rest != "" && rest !~ /^#/))
          bad(none ": line " NR ": " line)
        inblk = 1
      } else if (!opaque && (line ~ /^[{]/ || line ~ /^[?]([ \t]|$)/ || line ~ /^<<[ \t]*:/)) {
        opaque = "line " NR ": " line
      }
    }
    END {
      if (err != "") { print "error " err; exit }
      if (!keyline) {
        if (opaque) print "error cannot tell whether it declares platforms (" opaque ")"
        else { print "ok"; print "linux/amd64" }
        exit
      }
      if (n == 0) { print "error " none; exit }
      print "ok"
      for (i = 1; i <= n; i++) print items[i]
    }
  ' "$yaml") || { printf '%s\n' "cannot be checked: awk failed" >&2; return 2; }
  case "$out" in
    ok$'\n'*) printf '%s\n' "${out#ok$'\n'}" ;;
    "error "*) printf '%s\n' "${out#error }" >&2; return 1 ;;
    *) printf '%s\n' "cannot be checked: unexpected awk output" >&2; return 2 ;;
  esac
}
