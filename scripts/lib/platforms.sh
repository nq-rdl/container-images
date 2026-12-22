# shellcheck shell=bash
# Platform helpers (image index and image.yaml) shared by the base-pin checks:
# tests/test-chained-bases-reachable.sh, scripts/repin-chained-base.sh, the FROM-pin step in
# .github/workflows/validate-base-pins.yml and .github/workflows/base-drift.yml.
# The jq logic (index_platforms, missing_platforms, canonical_platforms, platforms_from_json)
# lives in scripts/lib/platforms.jq; declared_platforms is awk, below.
# Tests: tests/test-platforms-lib.sh.
#
# Two image.yaml readers, one per environment. Both read one YAML value as one platform, fail on
# a value they cannot read that way, and fall back to linux/amd64 only when there is no platforms
# key (platforms_from_json also for `platforms:` with no value, which declared_platforms refuses):
#   * platforms_from_json (JSON from `yq -o=json`): the two workflow steps, validate-base-pins.yml
#     and base-drift.yml's drift step, which install yq v4 and so get a full YAML parser.
#   * declared_platforms (the file, read with awk): the guard and the repin script (and so the
#     chained reconcile in base-drift.yml's drift step), which run locally under pixi and on macOS
#     with no yq. It reads only a layout it follows exactly and refuses the rest.
#
# Source it from bash (`source scripts/lib/platforms.sh`). It sets no shell options and defines
# only the functions below. index_platforms, missing_platforms and canonical_platforms need
# jq >= 1.6 on PATH; declared_platforms needs only a POSIX awk. Bash 3.2 (macOS /bin/bash) and BSD
# userland suffice.
#
# Exit status of every function:
#   0  success (result on stdout, nothing on stderr)
#   1  the input is bad: a verdict on the data (reason on stderr, nothing on stdout)
#   2  the check could not run: jq is missing or failed (jq too old, a crash, a platforms.jq that
#      does not compile), or awk failed for declared_platforms. The reason ("cannot be
#      checked: ...", with jq's own error text) is on stderr. Callers that act on a data verdict
#      (base-drift skips the image) must fail on 2.
# On failure the reason is worded to follow the image reference (the image.yaml path for
# declared_platforms and platforms_from_json), so `x=$(index_platforms <<<"$mf" 2>&1)` gives the
# platforms or the reason.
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
#       caller reject a bad image.yaml platform (declared_platforms or platforms_from_json output)
#       before any registry call (the guard does, so its bootstrap skip cannot hide one).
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
#       missing_platforms, which judge them as written. Used by the workflows (see above).
#
#   declared_platforms <image.yaml>
#       Prints the platforms image.yaml declares, one per line, in file order, or linux/amd64 when
#       the file has no top-level platforms key: what the workflows read with yq and
#       platforms_from_json. It reads only a layout it fully understands, so it either reads what
#       YAML reads or fails (status 1); a file it cannot follow never falls back to the default.
#       Its item pattern (below) keeps the read exact; it does not check that an item is a
#       well-formed os/arch[/variant] (that needs jq): `- linux` is printed as is, so a caller
#       passes the output through canonical_platforms or missing_platforms, which reject a
#       malformed one. Used by the guard and the repin script (see above). The layout (CRLF line
#       ends and a UTF-8 BOM are fine):
#         * a block mapping at column 0, optionally after one `---` line: every non-blank,
#           non-comment column-0 line is a key followed by optional spaces and a colon, the key a
#           plain [A-Za-z_][A-Za-z0-9_.-]* name or that name in matching ' or " quotes (no
#           escapes); a `...` line may end the file;
#         * the platforms key (`platforms:`, `"platforms":`, `'platforms':`, `platforms :`) has
#           nothing but a comment after the colon, and is followed by a block sequence of `- item`
#           lines at one indentation: each item a plain or quoted [A-Za-z][A-Za-z0-9._/-]* scalar
#           (a plain one not a YAML bool or null word), comments stripped;
#         * no line opens a quoted scalar or a flow collection that it does not close. Every
#           top-level value, and every indented line outside the platforms list (a nested key or
#           `- ` entry, a continuation line of a multi-line plain scalar, a line of block-scalar
#           text), is read from its first non-blank character: optional `- ` entries, anchors,
#           tags and plain or quoted `key:` prefixes, then nothing, a comment, a plain scalar, a
#           quoted scalar or a [ ] list of plain or quoted items closed on that line, an alias,
#           or a block scalar header (| or >); no { } mapping, no ? or : entry, no value starting
#           with another YAML indicator. A multi-line plain scalar and block-scalar text
#           therefore pass line by line (both end at column 0, so neither can hide a top-level
#           key), and a text line that looks like it opens a quote, [ or { is refused like any
#           other.
#       Status 1 when the file does not exist ("not found") or, with the line, for anything else:
#         * "uses an unsupported image.yaml layout (line N: ...): <why>": an anchor, tag, alias,
#           flow collection, `?` or `-` entry, directive, escaped key or other non-key at column
#           0, a `---` that is not the first content line or has content after it, content after
#           `...`, an indented first line, a line that opens a quoted scalar or [ ] list it does
#           not close, a { } mapping, a ? or : entry, a value starting with another indicator,
#           or a CR, NEL, LS or PS inside a line (YAML breaks the line there, awk does not);
#         * "has a 'platforms:' key but none parsed (only block-sequence supported): ..." (a value
#           on the key line: flow sequence, anchor, alias, tag, block scalar, scalar, null; or no
#           items), "has more than one top-level 'platforms:' key ...", "has a 'platforms:' item
#           this reader cannot parse ...".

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

declared_platforms() {
  local yaml=$1 out
  if [ ! -f "$yaml" ]; then
    printf '%s\n' "not found" >&2; return 1
  fi
  # POSIX awk only (gawk, mawk, busybox and the BSD awk of macOS), in the C locale so it works on
  # bytes. It prints "ok" and then the platforms, or a single "error <reason>" line. A whitelist:
  # each line must fit the layout in the header above, so a construct YAML reads differently (an
  # anchor on the key, a key inside a multi-line quoted value, ...) is refused, not skipped.
  # A column-0 line can only be read wrongly from inside something an earlier line left open (a
  # quoted scalar or flow collection: block scalars and plain scalars end at column 0), so no line
  # may open one it does not close (simple(), run on each top-level value and on every indented
  # line) and the column-0 lines must be keys.
  out=$(LC_ALL=C awk -v sq="'" '
    function bad(msg) { err = msg; exit }
    function layout(why,   shown) {
      shown = line
      gsub(/\r/, "\\r", shown)
      bad("uses an unsupported image.yaml layout (line " NR ": " shown "): " why)
    }
    function item_error() {
      bad("has a " K " item this reader cannot parse (line " NR ": " line "); write the list as " \
          sq "  - os/arch" sq " lines at one indentation")
    }
    # simple(r): 1 when r, the rest of a line from where a YAML node starts, opens nothing that
    # continues on the next line; 0 for anything this reader does not follow.
    function simple(r,   p, re) {
      while (1) {
        if (r == "" || r ~ /^#/) return 1
        if (r ~ /^-([ \t]|$)/) { sub(/^-[ \t]*/, "", r); continue }       # "- " entry
        if (r ~ /^&[A-Za-z0-9_-]+([ \t]|$)/ || r ~ /^![^ \t]*([ \t]|$)/) {  # anchor, tag
          sub(/^[&!][^ \t]*[ \t]*/, "", r); continue
        }
        if (r ~ /^[*]/) return r ~ /^[*][A-Za-z0-9_-]+[ \t]*(#.*)?$/     # alias
        if (r ~ /^[|>]/) return r ~ /^[|>][-+0-9]*([ \t]+(#.*)?)?$/      # block scalar header
        if (substr(r, 1, 1) == "[") return r ~ flow                       # [ ] list, one line
        if (r ~ /^"/ || substr(r, 1, 1) == sq) {                          # quoted, one line
          re = (r ~ /^"/) ? dq : sq1
          if (!match(r, re)) return 0
          r = substr(r, RLENGTH + 1)
          if (r ~ /^[ \t]*(#.*)?$/) return 1
          if (r !~ /^ *:([ \t]|$)/) return 0
          sub(/^ *:[ \t]*/, "", r); continue                              # it was a key
        }
        if (index(indicators, substr(r, 1, 1))) return 0
        # A plain scalar: up to ": " (then it is a key and its value follows), " #" or the end.
        if (!match(r, /:([ \t]|$)/)) return 1
        p = RSTART
        if (match(r, /[ \t]#/) && RSTART < p) return 1
        r = substr(r, p + 1); sub(/^[ \t]+/, "", r)
      }
    }
    BEGIN {
      K          = sq "platforms:" sq
      name_re    = "[A-Za-z_][A-Za-z0-9_.-]*"
      key        = "^(" name_re "|\"" name_re "\"|" sq name_re sq ") *:([ \t]|$)"
      item_re    = "^[A-Za-z][A-Za-z0-9._/-]*$"
      dq         = "^\"([^\"\\\\]|\\\\.)*\""
      sq1        = "^" sq "([^" sq "]|" sq sq ")*" sq
      fitem      = "(\"[^\"\\\\]*\"|" sq "[^" sq "]*" sq "|[A-Za-z0-9_./][A-Za-z0-9_./ -]*)"
      flow       = "^\\[[ \t]*(" fitem "([ \t]*,[ \t]*" fitem ")*[ \t]*,?)?[ \t]*\\][ \t]*(#.*)?$"
      indicators = "]{},?:%@`&*!|>"
      breaks     = "\r|\302\205|\342\200\250|\342\200\251"
      none       = "has a " K " key but none parsed (only block-sequence supported)"
      top        = "a top-level line must be a plain or simply quoted key and a colon (no anchor, " \
                   "tag, alias, flow collection, ? or - entry, directive or escape), a first --- " \
                   "or a final ..."
      oneline    = "a value must end on its line (plain, or quoted, or a [ ] list of plain or " \
                   "quoted items) or be a block scalar; { } mappings and ? or : entries are not read"
    }
    {
      line = $0
      sub(/\r$/, "", line)
      if (NR == 1 && index(line, "\357\273\277") == 1) line = substr(line, 4)
      if (line ~ breaks) layout("YAML reads its CR, NEL, LS or PS character as a line break")
      if (line ~ /^[ \t]*(#.*)?$/) next
      if (ended) layout("nothing may follow the ... end marker")
      if (inblk) {
        if (line ~ /^-([ \t]|$)/) item_error()
        if (line ~ /^[ \t]/) {
          if (line !~ /^ +-([ \t]|$)/) item_error()
          match(line, /^ +/)
          if (indent == 0) indent = RLENGTH
          else if (RLENGTH != indent) item_error()
          val = substr(line, RLENGTH + 2)
          sub(/^[ \t]+/, "", val); sub(/[ \t]+#.*$/, "", val); sub(/[ \t]+$/, "", val)
          quoted = (val ~ /^"[^"]*"$/ || val ~ ("^" sq "[^" sq "]*" sq "$"))
          if (quoted) val = substr(val, 2, length(val) - 2)
          if (val !~ item_re) item_error()
          if (!quoted && tolower(val) ~ /^(y|n|yes|no|on|off|true|false|null)$/) item_error()
          items[++n] = val
          next
        }
        inblk = 0
      }
      if (line ~ /^[ \t]/) {
        if (!started) layout("the top-level mapping must start at column 0")
        rest = line
        sub(/^[ \t]+/, "", rest)
        if (!simple(rest)) layout(oneline)
        next
      }
      if (line ~ /^---([ \t]|$)/) {
        if (started || marker) layout("--- may only start the file (one YAML document)")
        if (line !~ /^---[ \t]*(#.*)?$/) layout("nothing may follow --- on its line")
        marker = 1
        next
      }
      if (line ~ /^[.][.][.]([ \t]|$)/) {
        if (line !~ /^[.][.][.][ \t]*(#.*)?$/) layout("nothing may follow ... on its line")
        ended = 1
        next
      }
      if (line !~ key) layout(top)
      started = 1
      name = line
      sub(/ *:.*$/, "", name)
      if (name ~ /^"/ || substr(name, 1, 1) == sq) name = substr(name, 2, length(name) - 2)
      rest = line
      sub(/^[^:]*:[ \t]*/, "", rest)
      if (name == "platforms") {
        if (keyline) bad("has more than one top-level " K " key (lines " keyline " and " NR ")")
        keyline = NR
        keytext = line
        if (rest != "" && rest !~ /^#/) bad(none ": line " NR ": " line)
        inblk = 1
      } else if (!simple(rest)) layout(oneline)
    }
    END {
      if (err != "") { print "error " err; exit }
      if (!keyline) { print "ok"; print "linux/amd64"; exit }
      if (n == 0) { print "error " none ": line " keyline ": " keytext; exit }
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
