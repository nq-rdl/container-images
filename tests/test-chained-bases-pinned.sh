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
# base: are one plain string, not a mapping. base.registry and base.repository may be unquoted,
# 'single'- or "double"-quoted; base.version must be quoted (YAML reads an unquoted 1.10 as the
# number 1.1). Values may have a trailing # comment and must fit on one line.
# awk reads lines, so the WHOLE file must be YAML whose lines mean what they say one at a time:
# a block mapping of plain keys, block sequences and one-line values, spaces for indentation,
# LF or CRLF line ends, valid UTF-8. A quoted string or flow collection ([...] {...}) spanning
# lines, a block scalar (| >), an anchor, alias or tag, a quoted or explicit (? ) key, a second
# document, a tab, a CR inside a line or a Unicode line break anywhere in the file could make
# YAML read the base: lines as something else, so each FAILs (read_base lists the rules).
# A chained image with no image.yaml, a flow mapping (`base: {...}`), a missing or repeated
# key, a second `base:`, a line that is not `key: value`/`key:` or a multi-line base.* value
# FAILs loudly too, rather than being under-checked or read differently from YAML.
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
# top-level `base:` block mapping, one per line (empty if absent), or print why the file cannot
# be read that way and exit 2.
#
# awk reads the file one line at a time, so it only reads files whose every line means to YAML
# what it means line by line. It checks EVERY line of the file against that subset (a block
# mapping of plain keys, with one-line values) and fails anything else, instead of guessing:
#   - bytes: a NUL, control or other non-printable character, or invalid UTF-8 (YAML rejects
#     them); a CR anywhere but in a CRLF line end, or U+0085, U+2028 or U+2029: YAML breaks the
#     line there, so the rest of the awk line is a new line (a key) to YAML. A byte order mark
#     at the start of the file is dropped, as YAML does (PyYAML keeps one anywhere else).
#   - a tab outside a comment line (PyYAML rejects a tab as indentation, after a ':' and before
#     a comment);
#   - a line that is not `[- ...][key: ]value` with a plain key (letters, digits, _ . -; the
#     colon followed by a space or the end of the line) and a one-line value: a quoted string
#     must close on its line with at most a ` # comment` after it, and a "double-quoted" one may
#     only hold YAML's escapes (see qend; YAML rejects any other); no flow collection ([ {),
#     block scalar (| >), anchor, alias or tag (& * !), explicit key (? ) or other indicator; no
#     ": " inside a plain value. YAML would read the lines after an open quote or bracket into
#     one value, and quoted, escaped, tagged, anchored, aliased or explicit keys can spell "base"
#     (or "version") without looking like it;
#   - a plain key or value PyYAML types by YAML 1.1 rules and then cannot load (see ytype): = or
#     <<, a 0b/0x integer with no digits, a decimal integer of more than 4300 digits, or one
#     that starts with a date (an invalid date or time raises; valid ones FAIL too);
#   - a plain key of more than 1024 characters (YAML's cap, PyYAML rejects it), or more than 100
#     nested blocks (fail-closed: PyYAML recurses into them and fails at a few hundred);
#   - a document marker (--- or ...), other than one --- before the first key;
#   - block structure YAML rejects: the first line not a key at column 0, a line that lines up
#     with no open mapping or sequence, or one indented deeper than a line that already has a
#     value (unless it is plain text that continues a plain value, as YAML allows; a " #"
#     comment, on the value's line or a line of its own, ends the value. A "- " or quoted line
#     there FAILs too, though YAML folds it into the value: fail-closed).
# Then, for the top-level base: block (a `base:` key at column 0; a `- base:` item there is in a
# sequence. Only keys at the block's own indentation count, so a nested `version:` (or one under
# `runtime:`) can never stand in for base.version), it fails:
#   - a base: line that is not a bare `base:` (optionally with a # comment), or a second one;
#   - a line at the first key's indentation that is not `key: value` or `key:`, a repeated key,
#     or a line indented less than the first key;
#   - a base.* value that is a block scalar, or continues on a more-indented line;
#   - an unquoted base.version: YAML types it (1.10 is the number 1.1, yes is true), so it must
#     be "quoted" or 'quoted' to be the ARG tag string.
read_base() {
  # cmp is in diffutils, which ubi9 and ubi-minimal lack: say so, rather than "has a NUL byte".
  command -v cmp >/dev/null || { echo "cannot be checked for NUL bytes: cmp (diffutils) is not installed"; return 2; }
  # A NUL byte: awks disagree on it (some end the line there), so look for it here.
  # shellcheck disable=SC2094  # tr and cmp only read "$1"; nothing writes it
  if ! LC_ALL=C tr -d '\000' < "$1" | cmp -s - "$1"; then
    echo "has a NUL byte, which YAML rejects"; return 2
  fi
  # LC_ALL=C: awk compares bytes, which the UTF-8 and line-break patterns below rely on.
  LC_ALL=C awk '
    function show(s) { gsub(/\r/, "\\r", s); gsub(/\t/, "\\t", s); gsub(/[\001-\037\177]/, "?", s); return s }
    function layout(why) { bad = "has an unsupported base layout: line " NR " \"" show(raw) "\" " why; exit }
    function stop(why) {
      if (inblk) layout(why)
      bad = "has unsupported YAML: line " NR " \"" show(raw) "\" " why; exit
    }
    # qend(s): the index of the quote that closes the quoted string s starts with; 0 if it does not
    # close on the line; -1 if it is double-quoted and has an escape YAML rejects. YAML has only
    # \0 \a \b \t \n \v \f \r \e \<space> \" \/ \\ \N \_ \L \P (and \<tab>, but no tab gets here),
    # and \x, \u, \U with 2, 4, 8 hex digits. A code point above 10FFFF is no character (PyYAML
    # raises), nor is a surrogate (D800-DFFF: conftest rejects it, PyYAML keeps it): both FAIL.
    function qend(s,   q, i, n, ch, h, x) {
      q = substr(s, 1, 1); n = length(s)
      for (i = 2; i <= n; i++) {
        ch = substr(s, i, 1)
        if (q == "\"" && ch == "\\") {                    # an escape
          if (++i > n) return 0                          # "\" ends the line: the string goes on
          ch = substr(s, i, 1)
          if (ch ~ /^[0abtnvfre "\/\\NLP_]$/) continue
          h = (ch == "x") ? 2 : ((ch == "u") ? 4 : ((ch == "U") ? 8 : 0)); x = substr(s, i + 1, h)
          if (!h || x ~ /[^0-9A-Fa-f]/ || (h == 4 && x ~ /^[dD][89A-Fa-f]/) ||
              (h == 8 && (x !~ /^00(0[0-9A-Fa-f]|10)/ || x ~ /^0000[dD][89A-Fa-f]/))) return -1
          i += h                                         # past the line end if x is short: open
        } else if (ch == q) {
          if (q == "\047" && substr(s, i + 1, 1) == "\047") i++ # \047\047 is a quote inside
          else return i
        }
      }
      return 0
    }
    # ytype(s): why PyYAML cannot load the plain key or value s (its first line), or "". PyYAML
    # types a plain scalar by YAML 1.1 rules, then raises on = and << (the value and merge types,
    # which safe_load cannot build), a 0b or 0x integer with no digits, a decimal integer of more
    # than 4300 digits (the Python int() limit; other bases are exempt) and an invalid date or time.
    # Any plain scalar that starts with a date FAILs (fail-closed): this does not check calendars,
    # and a plain value folded over lines can become a date and time ("2026-1-1" + "24:00:00").
    function ytype(s,   t) {
      if (s == "=" || s == "<<") return "has the plain value = or <<: PyYAML types it as a YAML 1.1 value or merge key and cannot load it; quote it"
      if (s ~ /^[-+]?0[bx]_+$/) return "has a plain 0b or 0x integer with no digits: PyYAML cannot load it; quote it"
      if (s ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]?-[0-9][0-9]?([Tt ]|$)/)
        return "starts with a date (YYYY-M-D): YAML may read it as a date or time, and PyYAML cannot load an invalid one (2026-02-30, 24:00:00); quote it"
      t = s; sub(/:.*/, "", t)
      if (s ~ /^[-+]?[1-9][0-9_]*(:[0-5]?[0-9])*$/ && gsub(/[0-9]/, "", t) > 4300)
        return "has a plain integer of more than 4300 digits: PyYAML cannot load it (Python int() limit); quote it"
      return ""
    }
    function push(c, t, i) { sp++; stc[sp] = c; stt[sp] = t; sti[sp] = i }
    BEGIN { ind = -1; sp = -1; cont = -1 }
    {
      raw = $0
      if (NR == 1) sub(/^\357\273\277/, "")
      sub(/\r$/, "")
      if (/\r/) stop("has a carriage return (CR) inside the line: YAML breaks the line there, so the rest is a new line to YAML; end lines with LF or CRLF")
      if (/\302\205|\342\200[\250\251]/) stop("has a Unicode line break (U+0085, U+2028 or U+2029): YAML breaks the line there, so the rest is a new line to YAML")
      if (/[\001-\010\013\014\016-\037\177]/ || /\302[\200-\237]/ || /\357\277[\276\277]/)
        stop("has a control or other non-printable character, which YAML rejects")
      t = $0
      gsub(/[\302-\337][\200-\277]|\340[\240-\277][\200-\277]|[\341-\354\356\357][\200-\277][\200-\277]|\355[\200-\237][\200-\277]|\360[\220-\277][\200-\277][\200-\277]|[\361-\363][\200-\277][\200-\277][\200-\277]|\364[\200-\217][\200-\277][\200-\277]/, "", t)
      if (t ~ /[\200-\377]/) stop("is not valid UTF-8")
      if (/^(base|"base"|\047base\047)[ \t]*:/ && !/^base:( +(#.*)?)?$/)
        layout("is not a bare \"base:\" line: write \"base:\" (optionally followed by spaces and a # comment) above an indented block mapping; flow mappings, values and tabs on the base: line are not parsed")
      if (/^ *(#.*)?$/) { if (/#/) cont = -1; next }      # blank and comment lines; a comment ends a plain value
      if (/\t/) stop("has a tab: indent and separate with spaces")
      match($0, /^ */); col = RLENGTH; p = substr($0, col + 1)
      if (col == 0 && p ~ /^(---|\.\.\.)( |$)/) {
        if (p ~ /^---( *| +#.*)$/ && sp < 0 && !ndoc++) next
        stop("is a YAML document marker: only one --- before the first key is read (YAML starts another document at a later --- or after ...)")
      }
      # Split the line: "- " sequence entries, a plain key, the value.
      nd = 0; c = col
      while (p ~ /^-( |$)/) { dc[++nd] = c; match(p, /^- */); c += RLENGTH; p = substr(p, RLENGTH + 1) }
      key = ""
      if (p ~ /^[A-Za-z0-9_][A-Za-z0-9_.-]*:( |$)/) {
        key = substr(p, 1, index(p, ":") - 1); kc = c
        p = substr(p, length(key) + 2); sub(/^ +/, "", p)
      }
      v = p; vt = ""; perr = ""; hc = 0
      if (v ~ /^#/) v = ""
      nov = (v == ""); f = substr(v, 1, 1)
      if (!nov) {
        if (f == "\"" || f == "\047") {
          e = qend(v)
          if (e < 0) perr = "has a double-quoted string with an escape YAML rejects: YAML has only \\0 \\a \\b \\t \\n \\v \\f \\r \\e \\\" \\/ \\\\ \\N \\_ \\L \\P, \\<space>, and \\x, \\u, \\U with 2, 4, 8 hex digits naming a character (up to 10FFFF, not a surrogate)"
          else if (!e) perr = "opens a quoted string that does not close on this line: YAML reads the next lines into it; write it on one line"
          else if (substr(v, e + 1) !~ /^( *| +#.*)$/) perr = "has text after a quoted string: only a \" # comment\" may follow one (a quoted key is not read)"
          else { v = substr(v, 1, e); vt = "q" }
        } else if (f == "[" || f == "{") perr = "has a flow collection ([...] or {...}): write it as a block sequence or mapping, one entry per line"
        else if (f == "|" || f == ">") perr = "has a block scalar (| or >): write the value on one line"
        else if (f == "&" || f == "*" || f == "!") perr = "has an anchor (&), alias (*) or tag (!), which this check does not resolve"
        else if (index("?:,]}%@`", f) || v ~ /^-( |$)/) perr = "starts with a YAML indicator (? : , ] } % @ ` or \"- \"): quote the value (an explicit \"? \" key is not read)"
        else {
          hc = sub(/ +#.*$/, "", v); sub(/ +$/, "", v)   # hc: a " #" comment ends the value here
          if (v ~ /: |:$/) perr = "has \": \" (or a final \":\") inside a plain value: quote the value (a key is plain letters, digits, _ . - followed by \": \")"
          vt = "p"
        }
      }
      # The top-level base: block.
      if (inblk) {
        if (pend != "") {                        # the line after a base.* key: is its value continued?
          if (col > ind) {
            bad = "base." pend " has an unsupported multi-line value: the value continues on a more-indented line; write it on one line"
            exit
          }
          pend = ""
        }
        if (col == 0) inblk = 0                  # the next top-level key ends the block
        else {
          if (ind < 0) ind = col
          if (col < ind) layout("is indented less than the first key of the base: block")
          if (col == ind) {                      # deeper lines are nested under another key of the block
            if (nd || key == "")
              layout("is not a \"key: value\" or \"key:\" line (a key is plain letters, digits, _ . - with a space or the end of the line after its colon; \"key:value\" is plain text, not a key)")
            if (key in seen) layout("repeats the key \"" key "\" (YAML keeps the last one); remove the duplicate")
            seen[key] = 1
            if (key == "registry" || key == "repository" || key == "version") {
              if (f == "|" || f == ">") {
                bad = "base." key " has an unsupported multi-line value: a block scalar (| or >); write it on one line"
                exit
              }
              val[key] = (vt == "q") ? substr(v, 2, length(v) - 2) : v
              pend = key
              if (key == "version") { vq = (vt == "q"); vnr = NR; vraw = raw }
            }
          }
        }
      }
      if (perr != "") stop(perr)
      if (col == 0 && !nd && key == "base") {   # "- base:" at column 0 is an item, not a top-level key
        if (nbase++) layout("is a second top-level base: key (YAML keeps the last one); remove the duplicate")
        inblk = 1
      }
      # Block structure. stc/stt/sti: the column, type (m mapping, s sequence) and indentless flag
      # of each open block; opn/oc/ot: the previous line ended in "key:" (k) or "-" (d) at column
      # oc, so this line may open a block under it; cont: a plain value may continue on lines
      # indented deeper than column cont (-1 once a comment has ended it).
      if (sp < 0) {
        if (col || nd || key == "") stop("is not a top-level \"key: value\" line: the file must be a block mapping of plain keys")
        push(0, "m", 0)
      } else if (opn && (col > oc || (col == oc && ot == "k" && nd))) {
        if (nd) push(col, "s", col == oc)        # col == oc: an indentless sequence under the key
        else if (key != "") push(col, "m", 0)
        else hold = oc                           # the value on its own line
      } else if (cont >= 0 && col > cont && !nd && key == "" && vt == "p") {
        if (hc) cont = -1                        # a plain value continued, up to a comment
        next
      } else {
        if (col > stc[sp]) stop("is indented deeper than the line above it, which already has a value (YAML reads it into that value, or rejects it)")
        while (stc[sp] > col) sp--
        if (stc[sp] == col && sti[sp] && !nd) sp--   # a key after an indentless sequence ends it
        if (stc[sp] != col) stop("does not line up with the keys or items above it")
        if (stt[sp] == "m" && (nd || key == "")) stop("is not a \"key: value\" line, but the mapping above continues here")
        if (stt[sp] == "s" && !nd) stop("is not a \"- \" item, but the sequence above continues here")
      }
      # The key and a plain value starting here (not continued: PyYAML types the whole value).
      if (length(key) > 1024) stop("has a key of more than 1024 characters: YAML caps a plain (implicit) key at 1024, and PyYAML rejects a longer one")
      if (key != "" && ytype(key) != "") stop(ytype(key))
      if (vt == "p" && ytype(v) != "") stop(ytype(v))
      for (i = 2; i <= nd; i++) push(dc[i], "s", 0)
      if (nd && key != "") push(kc, "m", 0)
      if (sp >= 100) stop("nests more than 100 blocks deep: PyYAML loads nested blocks recursively and fails (RecursionError) at a few hundred")
      opn = 0; cont = -1
      if (nov && (nd || key != "")) { opn = 1; if (key != "") { oc = kc; ot = "k" } else { oc = dc[nd]; ot = "d" } }
      else if (vt == "p" && !hc) cont = (key != "") ? kc : (nd ? dc[nd] : hold)
    }
    END {
      if (bad != "") { print bad; exit 2 }
      if (vnr && !vq && val["version"] != "") {
        print "has an unsupported base layout: line " vnr " \"" show(vraw) "\" base.version must be quoted (\"...\" or \047...\047): unquoted, YAML reads 1.10 as the number 1.1, 2026.10 as 2026.1, yes as true and 2026-06-01 as a date"
        exit 2
      }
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
