#!/usr/bin/env bash
# Offline, hermetic unit tests for scripts/lib/platforms.sh (+ scripts/lib/platforms.jq): the one
# platform implementation shared by the base-pin checks:
# tests/test-chained-bases-reachable.sh, scripts/repin-chained-base.sh, the FROM-pin step in
# .github/workflows/validate-base-pins.yml and .github/workflows/base-drift.yml.
#
#   index_platforms              manifest JSON on stdin -> the index's runnable platforms
#   missing_platforms HAVE P...  the wanted platforms P that HAVE does not cover
#   canonical_platforms P...     the wanted platforms P, validated, in canonical form
#   declared_platforms YAML      the platforms image.yaml declares (default linux/amd64): the awk
#                                image.yaml reader of the guard and the repin script
#   platforms_from_json          image.yaml as `yq -o=json` prints it, on stdin -> its platforms,
#                                one per YAML value (the two workflows' image.yaml reader)
#
# The manifest fixtures are trimmed from real registry answers (crane 0.21.6 manifest output):
# ubi9/ubi:9.8 (Docker manifest list, arm64 with variant v8), ubi9/ubi-minimal:9.5 (OCI index, arm64
# without a variant), golang:1.24 (arm/v7, arm64/v8, windows entries, attestation manifests) and our
# own GHCR images (linux/amd64 plus an unknown/unknown attestation manifest).
#
# Error assertions match our own message substrings, never jq's error text (its format differs
# between jq 1.7 and 1.8).
#
# TDD: written before scripts/lib/platforms.{sh,jq} existed, so the first run failed (missing
# library), and the static check failed on the three hand-written `os/architecture` filters the
# library replaces (the guard, validate-base-pins.yml and base-drift.yml).
# The tooling-failure cases (status 2 for a missing jq, a jq that exits non-zero or a platforms.jq
# that does not compile, kept apart from the status-1 data verdicts) were added before that split
# and failed against the first version of the library, which reported every failure as status 1
# and a broken jq as "is not a non-empty image index" (base-drift then skipped the image, green).
# Mutation evidence (temporary copies of platforms.jq, not committed): dropping the variant from
# index_platforms, dropping the attestation filter, mapping only arm variant "7" (not "") to v7,
# or keeping arm64's v8 variant in canonical each turn this suite red.
# The malformed-component cases (a space, tab, newline, CR or "/" inside os, architecture or
# variant; a non-string or half-set platform; a non-object entry) were added before
# component_problem/entry_platform and failed against the version that joined whatever strings it
# found: architecture "amd64 linux/arm64" came out as two platforms, a numeric variant vanished.
# The containerd alias cases (i386, armhf, armel, arm64 9/9.0/v9.0, macos) were added before
# canonical knew those aliases; 16 of them failed.
# declared_platforms moved here from the guard's read_platforms (#49, so the repin script reads
# image.yaml the same way); its cases and the static awk-reader check failed (9 of 61) until it did.
# The option-like wanted values (-c, --, -x, -r, --arg, ...) were added before missing_platforms
# ended jq's option parsing with '--'; 37 of them failed (status 0: taken as a jq option, or 2).
# The specifier-alphabet cases ('$', '#', '*', '@', U+0085, U+00A0, an emoji, an os with '.', a
# "." or ".." part, on either side) were added before component_problem checked containerd's
# alphabet; 39 of them failed (accepted, or a reason without the offending part).
# The platforms_from_json cases and the static check that the workflows use it were added before
# either existed; all 29 failed: the 27 platforms_from_json cases with "command not found", and the
# static check for each workflow on its `yq -r '(.platforms // ["linux/amd64"])[]'`, which with
# yq 4.44.6 read a '- |-' or "linux/amd64\nlinux/arm64" item as two platforms and a mapping's
# values as items (both steps passed such an image.yaml against a linux/amd64 + linux/arm64 index).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$REPO_ROOT/scripts/lib/platforms.sh"
command -v jq >/dev/null 2>&1 || { echo "ERROR: jq not on PATH (run 'pixi install')"; exit 1; }

PASS_COUNT=0
FAIL_COUNT=0
pass_case() { echo "PASS: $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail_case() { echo "FAIL: $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }

# ---------------------------------------------------------------------------
echo "=== static: one platform implementation (no '.architecture' outside scripts/lib) ==="
# Platform strings are built only in scripts/lib/platforms.jq. Any other jq that reads
# `.architecture` in a workflow, test or script is a second implementation drifting from it.
# `cd || exit 1` (not `cd && grep ... || true`): a failed cd must abort, not read as "no hits".
hits=$(cd "$REPO_ROOT" || exit 1
       grep -rnF --include='*.sh' --include='*.yml' --include='*.yaml' --include='*.jq' \
         --exclude="$(basename "$0")" '.architecture' .github tests scripts | grep -v '^scripts/lib/' || true)
if [ -z "$hits" ]; then
  pass_case "static: no '.architecture' outside scripts/lib"
else
  fail_case "static: platform strings built outside scripts/lib (use scripts/lib/platforms.sh):"
  printf '%s\n' "$hits" | sed 's/^/    | /'
fi
# The same for image.yaml: the awk `platforms:` block reader lives only in declared_platforms.
# (The workflows read image.yaml with yq, a separate tool, and are not matched here.)
hits=$(cd "$REPO_ROOT" || exit 1
       grep -rnF --include='*.sh' --include='*.yml' --include='*.yaml' \
         --exclude="$(basename "$0")" '/^platforms:' .github tests scripts | grep -v '^scripts/lib/' || true)
if [ -z "$hits" ]; then
  pass_case "static: no awk image.yaml platforms reader outside scripts/lib"
else
  fail_case "static: image.yaml platforms parsed outside scripts/lib (use declared_platforms):"
  printf '%s\n' "$hits" | sed 's/^/    | /'
fi

echo ""
echo "=== static: base-pin shell code runs under macOS bash 3.2 and BSD tools ==="
# macOS ships bash 3.2 as /bin/bash, with BSD sed, grep and awk, and osx-arm64 is a declared pixi
# platform. The repin script, the guard, base-drift.yml's drift step and the hermetic suites that
# run them there with that bash must not use a bash >= 4 builtin or expansion or a GNU-only tool
# option: under bash 3.2 `mapfile` is "command not found" and the script aborts.
# Comment lines are not checked, nor is this file (it spells the patterns out). Some bash 3.2
# failures are invisible to grep (e.g. "${a[@]}" of an empty array under set -u): the suites are
# also run under bash 3.2 by hand. TDD (PR #123 review): red at first on the mapfile calls in the
# repin script, the guard and the drift step, and on two GNU `sed -i` edits in the repin suite.
W='(^|[^A-Za-z0-9_-])'
F='[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-[a-zA-Z]*'   # a command's flags, up to the one that matters
BASH4_RE="${W}(mapfile|readarray|coproc)([^A-Za-z0-9_-]|\$)"
BASH4_RE+="|${W}(declare|local|typeset)${F}[An]"                     # associative arrays, namerefs
BASH4_RE+='|\$\{[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?([,^]|@[A-Za-z]\})' # ${v,,} ${v^^} ${v@Q}
BASH4_RE+='|(\[\[?|test)[[:space:]]+-v[[:space:]]|wait[[:space:]]+-n|\|&|&>>|;;&'
BASH4_RE+='|globstar|lastpipe|EPOCHSECONDS|EPOCHREALTIME|BASHPID'
GNU_RE="${W}sed${F}i|${W}sed[[:space:]].*(0,/|\\\\[ULE])"            # sed -i: use perl -pi -e
GNU_RE+="|${W}readlink${F}f|${W}grep${F}P|${W}date${F}d|${W}mv${F}T|${W}sort${F}V"
GNU_RE+="|${W}stat[[:space:]]+-c|${W}find[[:space:]].*-printf|${W}(gensub|strftime|systime|asorti?)[[:space:]]*[(]"
# portability_hits <label>: the non-comment lines on stdin that match, as <label>:<line>: <text>.
portability_hits() {
  { grep -nE -- "$BASH4_RE|$GNU_RE" || true; } | { grep -vE '^[0-9]+:[[:space:]]*#' || true; } | sed "s|^|$1:|"
}
drift_step=$(awk '/^[[:space:]]+id: drift[[:space:]]*$/ { f = 1; next }
                  f && /^[[:space:]]+- (name|uses):/ { exit }
                  f' "$REPO_ROOT/.github/workflows/base-drift.yml")
hits=$(cd "$REPO_ROOT" || exit 1
       for f in scripts/lib/platforms.sh scripts/repin-chained-base.sh tests/test-chained-bases-reachable.sh \
                tests/test-chained-bases-reachable-mocked.sh tests/test-repin-chained-base.sh \
                tests/test-base-drift-step.sh; do
         # shellcheck disable=SC2094  # the first "$f" is only the label; nothing writes to the file
         portability_hits "$f" < "$f"
       done
       portability_hits "base-drift.yml drift step" <<<"$drift_step")
if ! grep -q 'scripts/repin-chained-base.sh' <<<"$drift_step"; then
  fail_case "static: base-drift.yml's drift step (id: drift) not found; cannot check it"
elif [ -z "$hits" ]; then
  pass_case "static: no bash >= 4 or GNU-only construct in the base-pin shell code"
else
  fail_case "static: bash >= 4 or GNU-only constructs (macOS runs bash 3.2 with BSD tools):"
  printf '%s\n' "$hits" | sed 's/^/    | /'
fi
# The patterns themselves: each probe line above the comment line exercises one alternative of
# BASH4_RE or GNU_RE and must be caught; the portable lines after it (and the comment) must not
# be. TDD (fourth PR #123 review), by mutation (copies of this file, not committed): 42 copies,
# each with one alternative removed (a word, a flag letter, a character of [,^] or [ULE], the @Q
# form, the [i] subscript, `[ -v`, `[[ -v` or `test -v`, flag clusters such as `sed -Ei`). The
# first 18 probes left 23 of them green: readarray, coproc, typeset, the `,` and the `^` of
# ${v,,} ${v^^} (one probe line held both), the subscript, `[ -v`, `test -v`, wait -n, ;;&,
# globstar, lastpipe, EPOCHSECONDS, EPOCHREALTIME, BASHPID, sed 0,/re/, \U, \L, \E, strftime,
# systime, asort and asorti. With the 40 probes below each of the 42 turns this check red.
# Keep the parentheses and quotes of each probe line balanced (`case x in (a) ...`, not `a)`):
# bash 3.2 scans the text inside $( ) as commands, heredoc included, and an unmatched `)` there
# ends the substitution early (a syntax error).
probe=$(cat <<'PROBE'
mapfile -t A <<<"$x"
readarray -t A <<<"$x"
coproc cat
declare -A m
local -n r=x
typeset -A m
echo "${v,,}"
echo "${v^^}"
echo "${v@Q}"
echo "${a[0]^}"
[[ -v x ]]
[ -v x ]
test -v x
wait -n
cmd |& tee log
cmd &>> log
case x in (a) echo a ;;& esac
shopt -s globstar
shopt -s lastpipe
echo "$EPOCHSECONDS"
echo "$EPOCHREALTIME"
echo "$BASHPID"
sed -i "s/a/b/" f
sed -Ei "s/a/b/" f
sed '0,/a/s//b/' f
sed 's/a/\U&/' f
sed 's/a/\L&/' f
sed 's/a/\u&\E/' f
readlink -f x
grep -oP "x" f
date -d now
mv -T a b
sort -V f
find . -printf '%f'
stat -c %s f
awk '{ print gensub(/a/, "b", "g") }' f
awk '{ print strftime() }'
awk '{ print systime() }'
awk '{ n = asort(a) }'
awk '{ n = asorti(a) }'
  # mapfile in a comment
grep -f pats f; grep -vE '^P' f; grep -qxF -- "$p" f
mv -f a b; sort -d f; date -u +%s; readlink x
sed -n 's/a/b/p' f; sed -E 's/a/b/' f; perl -pi -e 's/a/b/' f; sed 's/a/&b/' f
declare -a A=(); local -r x=1; echo "${#A[@]}" "${A[@]}" "${x:-y}" "${x%/z}"
typeset -r y=1; wait "$pid"; case x in (a) echo a ;; esac; shopt -s nullglob
echo "$SECONDS" "$$" "${v#a}"; awk '{ print toupper($0), substr($0, 2) }' f
PROBE
)
nprobe=$(printf '%s\n' "$probe" | awk '/^  # mapfile in a comment$/ { print NR - 1; exit }')
want="" i=1
while [ "$i" -le "$nprobe" ]; do want="$want$i "; i=$((i + 1)); done
caught=$(portability_hits probe <<<"$probe" | cut -d: -f2 | tr '\n' ' ')
if [ "$caught" = "$want" ]; then
  pass_case "static: the portability patterns catch each of the $nprobe probes, and no portable line"
else
  fail_case "static: portability probes caught: [$caught], want [1 .. $nprobe]:"
  portability_hits probe <<<"$probe" | sed 's/^/    | /'
fi

echo ""
echo "=== static: the workflows read image.yaml platforms through platforms_from_json ==="
# `yq -r '(.platforms // ["linux/amd64"])[]'` printed each line of a multi-line YAML value as a
# platform of its own, so one '- |-' item holding linux/amd64 and linux/arm64 counted as both.
# Each workflow that checks platforms must hand yq's JSON for the whole image.yaml to
# platforms_from_json (one YAML value is one platform), fill WANT only from its output, and keep
# .platforms out of its yq expressions.
# shellcheck disable=SC2016  # the $(...), $doc, $yaml and $wants in the patterns are workflow text
for wf in validate-base-pins.yml base-drift.yml; do
  f="$REPO_ROOT/.github/workflows/$wf"
  [ -f "$f" ] || { fail_case "static: $wf: not found"; continue; }
  problems=""
  # No yq expression picks .platforms apart (comment lines aside).
  hits=$(grep -nE 'yq[^|]*platforms' "$f" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  [ -z "$hits" ] || problems+=$'\n'"    | yq reads .platforms itself: $hits"
  grep -qF "doc=\$(yq -o=json '.' \"\$yaml\")" "$f" \
    || problems+=$'\n'"    | no doc=\$(yq -o=json '.' \"\$yaml\")"
  grep -qF 'wants=$(platforms_from_json <<<"$doc" 2>&1)' "$f" \
    || problems+=$'\n''    | no wants=$(platforms_from_json <<<"$doc" 2>&1)'
  # WANT is filled in one place only, from the output of platforms_from_json: by mapfile in
  # validate-base-pins.yml (it runs only on the runner's bash 5), by a read loop in base-drift.yml,
  # whose drift step the portability check above keeps bash 3.2 safe (no mapfile), as
  # tests/test-base-drift-step.sh runs it under the system bash. The lines that fill WANT
  # (comments aside) must be exactly these, in this order.
  case "$wf" in
    base-drift.yml) fill='WANT=()'$'\n''while IFS= read -r p; do WANT+=("$p"); done <<<"$wants"' ;;
    *) fill='mapfile -t WANT <<<"$wants"' ;;
  esac
  got=$(grep -nE '(^|[^[:alnum:]_])WANT(\+?=|[[:space:]]*<)|mapfile[^#]*WANT' "$f" \
        | grep -vE '^[0-9]+:[[:space:]]*#' | sed -E 's/^[0-9]+:[[:space:]]*//' || true)
  if [ "$got" != "$fill" ]; then
    got=${got//$'\n'/ ; } fill=${fill//$'\n'/ ; }
    problems+=$'\n'"    | WANT filled by [$got], want [$fill]"
  fi
  if [ -z "$problems" ]; then
    pass_case "static: $wf reads platforms with yq -o=json + platforms_from_json"
  else
    fail_case "static: $wf reads platforms with yq -o=json + platforms_from_json:$problems"
  fi
done

[ -f "$LIB" ] || { echo "ERROR: library not found: $LIB"; exit 1; }
# shellcheck source=scripts/lib/platforms.sh disable=SC1091
source "$LIB"

# ---------------------------------------------------------------------------
# Fixtures.
D="sha256:1111111111111111111111111111111111111111111111111111111111111111"
ATT='"annotations":{"vnd.docker.reference.digest":"'"$D"'","vnd.docker.reference.type":"attestation-manifest"}'
UNKNOWN='"platform":{"architecture":"unknown","os":"unknown"}'
# ubi9/ubi:9.8 and ubi9/ubi-minimal:9.8: Docker manifest list; arm64 carries variant v8.
UBI_DOCKER_LIST='{"manifests":[
 {"digest":"'"$D"'","mediaType":"application/vnd.docker.distribution.manifest.v2+json","platform":{"architecture":"amd64","os":"linux"},"size":429},
 {"digest":"'"$D"'","mediaType":"application/vnd.docker.distribution.manifest.v2+json","platform":{"architecture":"arm64","os":"linux","variant":"v8"},"size":429},
 {"digest":"'"$D"'","mediaType":"application/vnd.docker.distribution.manifest.v2+json","platform":{"architecture":"s390x","os":"linux"},"size":429},
 {"digest":"'"$D"'","mediaType":"application/vnd.docker.distribution.manifest.v2+json","platform":{"architecture":"ppc64le","os":"linux"},"size":429}
],"mediaType":"application/vnd.docker.distribution.manifest.list.v2+json","schemaVersion":2}'
# ubi9/ubi-minimal:9.5: OCI index; arm64 has no variant.
UBI_OCI_INDEX='{"manifests":[
 {"digest":"'"$D"'","mediaType":"application/vnd.oci.image.manifest.v1+json","platform":{"architecture":"amd64","os":"linux"},"size":512},
 {"digest":"'"$D"'","mediaType":"application/vnd.oci.image.manifest.v1+json","platform":{"architecture":"arm64","os":"linux"},"size":512},
 {"digest":"'"$D"'","mediaType":"application/vnd.oci.image.manifest.v1+json","platform":{"architecture":"s390x","os":"linux"},"size":512},
 {"digest":"'"$D"'","mediaType":"application/vnd.oci.image.manifest.v1+json","platform":{"architecture":"ppc64le","os":"linux"},"size":512}
],"mediaType":"application/vnd.oci.image.index.v1+json","schemaVersion":2}'
# golang:1.24: arm/v7, arm64/v8, windows with os.version, one attestation manifest per platform.
GOLANG_INDEX='{"manifests":[
 {"digest":"'"$D"'","platform":{"architecture":"amd64","os":"linux"},"size":2390},
 {'"$ATT"',"digest":"'"$D"'",'"$UNKNOWN"',"size":566},
 {"digest":"'"$D"'","platform":{"architecture":"arm","os":"linux","variant":"v7"},"size":2392},
 {'"$ATT"',"digest":"'"$D"'",'"$UNKNOWN"',"size":566},
 {"digest":"'"$D"'","platform":{"architecture":"arm64","os":"linux","variant":"v8"},"size":2392},
 {'"$ATT"',"digest":"'"$D"'",'"$UNKNOWN"',"size":566},
 {"digest":"'"$D"'","platform":{"architecture":"386","os":"linux"},"size":2390},
 {"digest":"'"$D"'","platform":{"architecture":"ppc64le","os":"linux"},"size":2392},
 {"digest":"'"$D"'","platform":{"architecture":"riscv64","os":"linux"},"size":2392},
 {"digest":"'"$D"'","platform":{"architecture":"s390x","os":"linux"},"size":2390},
 {'"$ATT"',"digest":"'"$D"'",'"$UNKNOWN"',"size":566},
 {"digest":"'"$D"'","platform":{"architecture":"amd64","os":"windows","os.version":"10.0.26100.32230"},"size":3134},
 {"digest":"'"$D"'","platform":{"architecture":"amd64","os":"windows","os.version":"10.0.20348.4648"},"size":3134}
],"mediaType":"application/vnd.oci.image.index.v1+json","schemaVersion":2}'
# ghcr.io/nq-rdl/r-base-ubi9 (and every image we publish): linux/amd64 + its attestation manifest.
GHCR_INDEX='{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[
 {"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"'"$D"'","size":3245,"platform":{"architecture":"amd64","os":"linux"}},
 {"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"'"$D"'","size":566,'"$ATT"','"$UNKNOWN"'}]}'
SINGLE_MANIFEST='{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"'"$D"'","size":7},"layers":[]}'
EMPTY_INDEX='{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]}'
ATTEST_ONLY='{"manifests":[{'"$ATT"','"$UNKNOWN"'},{'"$UNKNOWN"'},{"digest":"'"$D"'"}]}'

# ---------------------------------------------------------------------------
# run_index <json>: index_platforms on <json>; sets OUT (stdout), ERR (stderr), RC.
TMPD=$(mktemp -d)
trap 'rm -rf "$TMPD"' EXIT
ERRF="$TMPD/stderr"
run_index() {
  local rc=0
  OUT=$(index_platforms <<<"$1" 2>"$ERRF") || rc=$?
  ERR=$(cat "$ERRF"); RC=$rc
}
# run_missing <have> <want>...: missing_platforms; sets OUT, ERR, RC.
run_missing() {
  local rc=0
  OUT=$(missing_platforms "$@" 2>"$ERRF") || rc=$?
  ERR=$(cat "$ERRF"); RC=$rc
}
# run_canonical <want>...: canonical_platforms; sets OUT, ERR, RC.
run_canonical() {
  local rc=0
  OUT=$(canonical_platforms "$@" 2>"$ERRF") || rc=$?
  ERR=$(cat "$ERRF"); RC=$rc
}
# run_from_json <json>: platforms_from_json on <json> (image.yaml as `yq -o=json` prints it); sets
# OUT, ERR, RC.
run_from_json() {
  local rc=0
  OUT=$(platforms_from_json <<<"$1" 2>"$ERRF") || rc=$?
  ERR=$(cat "$ERRF"); RC=$rc
}

# ok_is <label> <expected stdout>: last call succeeded, printed exactly that, nothing on stderr.
ok_is() {
  if [ "$RC" -eq 0 ] && [ "$OUT" = "$2" ] && [ -z "$ERR" ]; then
    pass_case "$1"
  else
    fail_case "$1: rc=$RC stdout=[$OUT] stderr=[$ERR], want rc=0 stdout=[$2] stderr=[]"
  fi
}
# err_has <label> <substring>: last call failed on the data (status 1), printed nothing on stdout,
# stderr contains <substring>.
err_has() {
  if [ "$RC" -eq 1 ] && [ -z "$OUT" ] && grep -qF -- "$2" <<<"$ERR"; then
    pass_case "$1"
  else
    fail_case "$1: rc=$RC stdout=[$OUT] stderr=[$ERR], want rc=1, no stdout, stderr containing [$2]"
  fi
}
# tool_err_has <label> <substring>: the check itself could not run (status 2: jq missing or
# failing), nothing on stdout, stderr contains <substring>. Callers that skip on a data verdict
# (base-drift) must not skip on this.
tool_err_has() {
  if [ "$RC" -eq 2 ] && [ -z "$OUT" ] && grep -qF -- "$2" <<<"$ERR"; then
    pass_case "$1"
  else
    fail_case "$1: rc=$RC stdout=[$OUT] stderr=[$ERR], want rc=2, no stdout, stderr containing [$2]"
  fi
}

# ---------------------------------------------------------------------------
echo ""
echo "=== index_platforms: runnable platforms, variant verbatim, attestations dropped ==="
run_index "$UBI_DOCKER_LIST"
ok_is "ubi9 Docker manifest list: arm64 keeps its v8 variant" "linux/amd64 linux/arm64/v8 linux/ppc64le linux/s390x"
run_index "$UBI_OCI_INDEX"
ok_is "ubi-minimal OCI index: arm64 without a variant" "linux/amd64 linux/arm64 linux/ppc64le linux/s390x"
run_index "$GOLANG_INDEX"
ok_is "golang index: arm/v7 + arm64/v8 kept, attestations dropped, windows de-duplicated" \
  "linux/386 linux/amd64 linux/arm/v7 linux/arm64/v8 linux/ppc64le linux/riscv64 linux/s390x windows/amd64"
run_index "$GHCR_INDEX"
ok_is "GHCR index: unknown/unknown attestation dropped" "linux/amd64"
run_index '{"manifests":[{"platform":{"os":"linux","architecture":"amd64"}},{"annotations":{"vnd.docker.reference.type":"attestation-manifest"},"platform":{"os":"linux","architecture":"arm64"}}]}'
ok_is "attestation-manifest annotation alone drops the entry" "linux/amd64"
run_index '{"manifests":[{"platform":{"os":"linux","architecture":"amd64"}},{"platform":{"os":"unknown","architecture":"unknown"}}]}'
ok_is "unknown/unknown alone (no annotation) drops the entry" "linux/amd64"
# Platform-less: no platform, a null one, or neither os nor architecture set (missing, null or "",
# which is how Go's encoding/json writes an unset field: {"architecture":"","os":""}).
run_index '{"manifests":[{"digest":"x"},{"platform":null},{"platform":{}},{"platform":{"os":"","architecture":""}},{"platform":{"os":null,"architecture":null,"variant":"v8"}},{"platform":{"os":"linux","architecture":"amd64"}}]}'
ok_is "platform-less entries are skipped" "linux/amd64"
run_index '{"manifests":[{"platform":{"os":"linux","architecture":"arm64","variant":""}}]}'
ok_is "empty variant is no variant" "linux/arm64"
run_index '{"manifests":[{"platform":{"os":"linux","architecture":"arm64","variant":null}}]}'
ok_is "null variant is no variant" "linux/arm64"
run_index '{"manifests":[{"platform":{"os":"linux","architecture":"amd64"}},{"annotations":{"vnd.docker.reference.type":"attestation-manifest"},"platform":{"os":"unknown","architecture":"unknown","variant":7}}]}'
ok_is "attestation entry is dropped before its platform is validated" "linux/amd64"

echo ""
echo "=== index_platforms: fail-closed on anything that is not a usable image index ==="
run_index "$SINGLE_MANIFEST"
err_has "single-platform manifest -> error" "is not a non-empty image index"
run_index "$EMPTY_INDEX"
err_has "empty manifests list -> error" "is not a non-empty image index"
run_index "$ATTEST_ONLY"
err_has "attestation/unknown entries only -> error" "lists no runnable platforms"
run_index 'not json'
err_has "non-JSON -> error" "is not a non-empty image index"
run_index ''
err_has "empty input -> error" "is not a non-empty image index"
run_index '[1,2]'
err_has "JSON array -> error" "is not a non-empty image index"
run_index "$GHCR_INDEX $GHCR_INDEX"
err_has "two JSON documents -> error" "is not a non-empty image index"

echo ""
echo "=== index_platforms: fail-closed on a malformed platform component (blamed on the index) ==="
# Each component that is set must be a non-empty string in containerd's platform specifier
# alphabet, [A-Za-z0-9_.-] ([A-Za-z0-9_-] for os), and not "." or "..". Otherwise one entry could
# be read as several platforms: architecture "amd64 linux/arm64" used to come out as
# "linux/amd64 linux/arm64", which missing_platforms splits into two covered platforms. A
# non-string variant used to vanish, so arm with variant 6 read as arm (= arm/v7). Non-ASCII
# whitespace and controls (U+0085, U+00A0) used to pass; the reason shows them as \u escapes.
index_with() { printf '{"manifests":[{"platform":{"os":"linux","architecture":"amd64"}},%s]}' "$1"; }
while IFS='|' read -r label entry want; do
  run_index "$(index_with "$entry")"
  err_has "$label" "has an invalid index platform at manifests[1]: $want"
done <<'TABLE'
architecture with a space smuggling a second platform -> error|{"platform":{"os":"linux","architecture":"amd64 linux/arm64"}}|architecture "amd64 linux/arm64" contains whitespace or a control character
architecture with a tab -> error|{"platform":{"os":"linux","architecture":"amd64\tx"}}|architecture "amd64\tx" contains whitespace or a control character
os with a newline -> error|{"platform":{"os":"linux\nwindows","architecture":"amd64"}}|os "linux\nwindows" contains whitespace or a control character
variant with a carriage return -> error|{"platform":{"os":"linux","architecture":"arm64","variant":"v8\r"}}|variant "v8\r" contains whitespace or a control character
architecture with a '/' -> error|{"platform":{"os":"linux","architecture":"arm/v7"}}|architecture "arm/v7" contains "/"
variant with a '/' -> error|{"platform":{"os":"linux","architecture":"arm","variant":"v7/x"}}|variant "v7/x" contains "/"
numeric variant -> error, not dropped|{"platform":{"os":"linux","architecture":"arm","variant":6}}|variant 6 is not a string
boolean variant -> error|{"platform":{"os":"linux","architecture":"arm64","variant":true}}|variant true is not a string
numeric os -> error, not skipped|{"platform":{"os":5,"architecture":"amd64"}}|os 5 is not a string
array architecture -> error, not skipped|{"platform":{"os":"linux","architecture":["amd64"]}}|architecture ["amd64"] is not a string
os without an architecture -> error, not skipped|{"platform":{"os":"linux"}}|architecture is missing or empty (platform {"os":"linux"})
architecture without an os -> error, not skipped|{"platform":{"os":"","architecture":"arm64"}}|os is missing or empty (platform {"os":"","architecture":"arm64"})
platform that is not an object -> error, not skipped|{"platform":"linux/arm64"}|platform "linux/arm64" is not an object
architecture with a '$' -> error|{"platform":{"os":"linux","architecture":"amd64$"}}|architecture "amd64$" contains a character outside [A-Za-z0-9_.-]
architecture with U+0085 (NEL) -> error, shown escaped|{"platform":{"os":"linux","architecture":"amd\u008564"}}|architecture "amd\u008564" contains a character outside [A-Za-z0-9_.-]
os with U+00A0 (no-break space) -> error, shown escaped|{"platform":{"os":"linux\u00a0","architecture":"amd64"}}|os "linux\u00a0" contains a character outside [A-Za-z0-9_-]
variant with U+2028 -> error, shown escaped|{"platform":{"os":"linux","architecture":"arm64","variant":"v8\u2028"}}|variant "v8\u2028" contains a character outside [A-Za-z0-9_.-]
architecture with an emoji -> error, shown as a surrogate pair|{"platform":{"os":"linux","architecture":"amd64\ud83d\ude00"}}|architecture "amd64\ud83d\ude00" contains a character outside [A-Za-z0-9_.-]
architecture with DEL -> error, shown escaped|{"platform":{"os":"linux","architecture":"amd64\u007f"}}|architecture "amd64\u007f" contains whitespace or a control character
os with a '.' (containerd's os part has none) -> error|{"platform":{"os":"lin.ux","architecture":"amd64"}}|os "lin.ux" contains a character outside [A-Za-z0-9_-]
variant '.' -> error|{"platform":{"os":"linux","architecture":"arm","variant":"."}}|variant "." must not be "." or ".."
architecture '..' -> error|{"platform":{"os":"linux","architecture":".."}}|architecture ".." must not be "." or ".."
TABLE
run_index '{"manifests":[{"platform":{"os":"linux","architecture":"x86_64"}},{"platform":{"os":"linux","architecture":"arm64","variant":"v8.2"}},{"platform":{"os":"my_os-1","architecture":"AMD64"}}]}'
ok_is "'_', '.', '-' and upper case are in the alphabet (kept as the index spells them)" "linux/arm64/v8.2 linux/x86_64 my_os-1/AMD64"
run_index '{"manifests":[{"platform":{"os":"linux","architecture":"amd64"}},7]}'
err_has "manifests entry that is not an object -> error, not skipped" "has an invalid index entry at manifests[1]: 7 is not an object"
# The smuggled platform must not reach the coverage check: index_platforms fails, so the callers
# never call missing_platforms with it.
run_index "$(index_with '{"platform":{"os":"linux","architecture":"amd64 linux/arm64"}}')"
if [ "$RC" -eq 1 ] && [ -z "$OUT" ]; then
  pass_case "smuggled 'linux/arm64' is not reported as a runnable platform"
else
  fail_case "smuggled 'linux/arm64' is not reported as a runnable platform: rc=$RC stdout=[$OUT]"
fi

echo ""
echo "=== tooling failures: status 2, never a data verdict (base-drift must fail, not skip) ==="
rc=0; OUT=$(PATH="/nonexistent" index_platforms <<<"$GHCR_INDEX" 2>"$ERRF") || rc=$?
ERR=$(cat "$ERRF"); RC=$rc
tool_err_has "index_platforms, jq not on PATH -> status 2" "cannot be checked: jq is not on PATH"
rc=0; OUT=$(PATH="/nonexistent" missing_platforms linux/amd64 linux/amd64 2>"$ERRF") || rc=$?
ERR=$(cat "$ERRF"); RC=$rc
tool_err_has "missing_platforms, jq not on PATH -> status 2" "cannot be checked: jq is not on PATH"
rc=0; OUT=$(PATH="/nonexistent" canonical_platforms linux/amd64 2>"$ERRF") || rc=$?
ERR=$(cat "$ERRF"); RC=$rc
tool_err_has "canonical_platforms, jq not on PATH -> status 2" "cannot be checked: jq is not on PATH"
# A jq that exits non-zero (too old, crashing, broken install): its own error text is relayed.
FAKEJQ="$TMPD/fake"
mkdir -p "$FAKEJQ/bin" "$FAKEJQ/lib"
printf '#!/bin/sh\necho "jq: error: simulated failure" >&2\nexit 5\n' > "$FAKEJQ/bin/jq"
chmod +x "$FAKEJQ/bin/jq"
rc=0; OUT=$(PATH="$FAKEJQ/bin:$PATH" index_platforms <<<"$GHCR_INDEX" 2>"$ERRF") || rc=$?
ERR=$(cat "$ERRF"); RC=$rc
tool_err_has "index_platforms, jq exits non-zero -> status 2 with jq's error" "cannot be checked: jq failed: jq: error: simulated failure"
rc=0; OUT=$(PATH="$FAKEJQ/bin:$PATH" missing_platforms linux/amd64 linux/amd64 2>"$ERRF") || rc=$?
ERR=$(cat "$ERRF"); RC=$rc
tool_err_has "missing_platforms, jq exits non-zero -> status 2 with jq's error" "cannot be checked: jq failed: jq: error: simulated failure"
# A platforms.jq that does not compile (a bad edit): a copy of the library with a syntax error.
cp "$REPO_ROOT/scripts/lib/platforms.sh" "$REPO_ROOT/scripts/lib/platforms.jq" "$FAKEJQ/lib/"
printf 'def broken: (;\n' >> "$FAKEJQ/lib/platforms.jq"
rc=0; OUT=$(
  # shellcheck source=scripts/lib/platforms.sh disable=SC1091
  source "$FAKEJQ/lib/platforms.sh"; index_platforms <<<"$GHCR_INDEX" 2>"$ERRF") || rc=$?
ERR=$(cat "$ERRF"); RC=$rc
tool_err_has "index_platforms, platforms.jq does not compile -> status 2" "cannot be checked: jq failed: "
rc=0; OUT=$(
  # shellcheck source=scripts/lib/platforms.sh disable=SC1091
  source "$FAKEJQ/lib/platforms.sh"; missing_platforms linux/amd64 linux/amd64 2>"$ERRF") || rc=$?
ERR=$(cat "$ERRF"); RC=$rc
tool_err_has "missing_platforms, platforms.jq does not compile -> status 2" "cannot be checked: jq failed: "

echo ""
echo "=== missing_platforms: canonical comparison ==="
golang="linux/386 linux/amd64 linux/arm/v7 linux/arm64/v8 linux/ppc64le linux/riscv64 linux/s390x windows/amd64"
ubi_list="linux/amd64 linux/arm64/v8 linux/ppc64le linux/s390x"
ubi_oci="linux/amd64 linux/arm64 linux/ppc64le linux/s390x"
run_missing "$golang" linux/amd64 linux/arm64
ok_is "want arm64, have arm64/v8: covered" ""
run_missing "$golang" linux/arm64/v8
ok_is "want arm64/v8, have arm64/v8: covered" ""
run_missing "$ubi_oci" linux/arm64/v8
ok_is "want arm64/v8, have arm64: covered" ""
run_missing "$ubi_list" linux/amd64 linux/arm64
ok_is "ubi Docker list (arm64/v8): want amd64+arm64 covered" ""
run_missing "$golang" linux/arm/v7
ok_is "want arm/v7, have arm/v7: covered" ""
run_missing "$golang" linux/arm
ok_is "want arm (= arm/v7), have arm/v7: covered" ""
run_missing "linux/arm" linux/arm/v7
ok_is "want arm/v7, have arm (no variant = v7): covered" ""
run_missing "$golang" linux/arm/v6
ok_is "want arm/v6, have arm/v7: missing" "linux/arm/v6"
run_missing "linux/arm/v6" linux/arm
ok_is "want arm (= arm/v7), have arm/v6: missing, printed canonical" "linux/arm/v7"
run_missing "$ubi_list" linux/arm/v7 linux/amd64
ok_is "want arm/v7, have no arm: missing" "linux/arm/v7"
run_missing "linux/arm/v7" linux/arm64
ok_is "want arm64, have arm/v7: missing" "linux/arm64"
run_missing "linux/amd64/v1" linux/amd64
ok_is "want amd64, have amd64/v1: covered" ""
run_missing "linux/amd64" linux/amd64/v1
ok_is "want amd64/v1, have amd64: covered" ""
run_missing "linux/arm64/v8" linux/aarch64
ok_is "want aarch64, have arm64/v8: covered" ""
run_missing "linux/amd64" linux/x86_64
ok_is "want x86_64, have amd64: covered" ""
run_missing "linux/amd64" Linux/AMD64
ok_is "comparison ignores case" ""

echo ""
echo "=== missing_platforms: the rest of containerd's normalizeArch / normalizeOS aliases ==="
# containerd/platforms v1.0.0-rc.5 database.go: i386 -> 386 (variant cleared), armhf -> arm/v7,
# armel -> arm/v6, arm64 variants 9, 9.0, v9.0 -> v9, os macos -> darwin. Both sides.
run_missing "linux/i386" linux/386
ok_is "want 386, have i386: covered" ""
run_missing "linux/386" linux/i386
ok_is "want i386, have 386: covered" ""
run_missing "linux/i386/sse2" linux/386
ok_is "want 386, have i386 with a variant (i386 clears it): covered" ""
run_missing "linux/386/sse2" linux/386
ok_is "want 386, have 386 with a variant (only i386 clears it): missing" "linux/386"
run_missing "linux/amd64" linux/i386
ok_is "want i386, have amd64: missing, printed canonical" "linux/386"
run_missing "linux/armhf" linux/arm/v7 linux/arm
ok_is "want arm/v7 and arm, have armhf: covered" ""
run_missing "linux/arm/v7" linux/armhf
ok_is "want armhf, have arm/v7: covered" ""
run_missing "linux/armhf" linux/arm/v6
ok_is "want arm/v6, have armhf (= arm/v7): missing" "linux/arm/v6"
run_missing "linux/armhf/v6" linux/arm/v7
ok_is "want arm/v7, have armhf with variant v6 (armhf is always v7): covered" ""
run_missing "linux/armel" linux/arm/v6
ok_is "want arm/v6, have armel: covered" ""
run_missing "linux/arm/v7" linux/armel
ok_is "want armel, have arm/v7: missing, printed canonical" "linux/arm/v6"
run_missing "linux/arm64/9" linux/arm64/v9
ok_is "want arm64/v9, have arm64/9: covered" ""
run_missing "linux/aarch64/v9.0" linux/arm64/9.0
ok_is "want arm64/9.0, have aarch64/v9.0: covered" ""
run_missing "linux/arm64/v9" linux/arm64/9 linux/arm64/9.0 linux/arm64/v9.0
ok_is "want arm64 9, 9.0, v9.0, have arm64/v9: covered" ""
run_missing "linux/arm64" linux/arm64/9
ok_is "want arm64/9 (= v9), have arm64 (= v8): missing, printed canonical" "linux/arm64/v9"
run_missing "linux/arm64/v9" linux/arm64
ok_is "want arm64 (= v8), have arm64/v9: missing" "linux/arm64"
run_missing "macos/arm64" darwin/arm64
ok_is "want darwin, have macos: covered" ""
run_missing "darwin/arm64" macOS/arm64
ok_is "want macOS, have darwin: covered" ""
run_missing "linux/arm64" macos/arm64
ok_is "want macos, have linux: missing, printed canonical" "darwin/arm64"
run_missing "linux/amd64" linux/arm64 linux/s390x
ok_is "several missing: one per line, in wanted order" "$(printf 'linux/arm64\nlinux/s390x')"
run_missing "linux/amd64" linux/arm64 linux/arm64/v8 linux/aarch64
ok_is "equivalent wanted platforms: reported once" "linux/arm64"
run_missing "linux/amd64" windows/amd64
ok_is "os is compared too" "windows/amd64"
run_missing "$(index_platforms <<<"$GHCR_INDEX")" linux/amd64 linux/arm64
ok_is "GHCR index (attestation dropped): want amd64+arm64 -> arm64 missing" "linux/arm64"
run_missing "  linux/amd64   linux/arm64 " linux/arm64
ok_is "extra spaces in <have> are ignored" ""
run_missing "linux/amd64"
ok_is "no wanted platforms: nothing missing" ""

echo ""
echo "=== missing_platforms: malformed platforms are errors ==="
# The reason names the side: a wanted platform comes from image.yaml, a <have> entry from the
# registry's index, and the callers' messages rely on that to blame the right one.
for bad in linux "" linux/ /amd64 linux//v7 linux/arm/v7/x; do
  run_missing "$golang" linux/amd64 "$bad"
  err_has "want '$bad' -> error naming the wanted side" "invalid wanted platform \"$bad\""
done
# Whitespace or a control character inside a component (tojson shows it escaped).
run_missing "$golang" "linux/amd64 linux/arm64"
err_has "want 'linux/amd64 linux/arm64' (one entry) -> error naming the wanted side" 'invalid wanted platform "linux/amd64 linux/arm64"'
run_missing "$golang" "linux /amd64"
err_has "want 'linux /amd64' -> error naming the wanted side" 'invalid wanted platform "linux /amd64"'
run_missing "$golang" "$(printf 'linux/amd64\t')"
err_has "want with a trailing tab -> error naming the wanted side" 'invalid wanted platform "linux/amd64\t"'
run_missing "$golang" "$(printf 'linux/amd64\r')"
err_has "want with a trailing CR -> error naming the wanted side" 'invalid wanted platform "linux/amd64\r"'
run_missing "$golang" "$(printf 'linux/arm64\nlinux/amd64')"
err_has "want with a newline -> error naming the wanted side" 'invalid wanted platform "linux/arm64\nlinux/amd64"'
run_missing "linux/amd64 bogus" linux/amd64
err_has "malformed <have> entry -> error naming the index side" 'invalid index platform "bogus"'
run_missing "$(printf 'linux/amd64\tlinux/arm64')" linux/arm64
err_has "<have> entry with a tab -> error naming the index side" 'invalid index platform "linux/amd64\tlinux/arm64"'
run_missing "linux/amd64 linux/arm/v7/x" linux/amd64
err_has "<have> entry with a '/' in its variant -> error naming the index side" 'invalid index platform "linux/arm/v7/x"'

echo ""
echo "=== containerd's platform specifier alphabet, checked before normalization on both sides ==="
# containerd/platforms Parse (platforms.go, v1.0.0-rc.5 and main): every part after the os must
# match specifierRe ^[A-Za-z0-9_.-]+$ (main also rejects "." and ".."), the os part osRe, whose
# name has no "." ([A-Za-z0-9_-]+). Anything else used to pass here while the build's parser
# rejects it: linux/amd64$ was a valid wanted platform, U+0085 or U+00A0 a valid component.
NEL=$(printf '\302\205'); NBSP=$(printf '\302\240'); EMOJI=$(printf '\360\237\230\200')
A='contains a character outside [A-Za-z0-9_.-]'
# want_bad <label> <wanted value> <value as the reason shows it> <reason after the value>
want_bad() {
  run_canonical linux/amd64 "$2"
  err_has "canonical_platforms: $1" "invalid wanted platform $3: $4"
  run_missing "linux/amd64" "$2"
  err_has "missing_platforms: $1" "invalid wanted platform $3: $4"
}
want_bad "want 'linux/amd64\$' -> error" 'linux/amd64$' '"linux/amd64$"' "architecture \"amd64\$\" $A"
want_bad "want with U+0085 (NEL) inside -> error, shown escaped" "linux/amd${NEL}64" '"linux/amd\u008564"' "architecture \"amd\\u008564\" $A"
want_bad "want with a trailing U+00A0 (no-break space) -> error, shown escaped" "linux/amd64${NBSP}" '"linux/amd64\u00a0"' "architecture \"amd64\\u00a0\" $A"
want_bad "want with an emoji -> error, shown as a surrogate pair" "linux/arm64/v8${EMOJI}" '"linux/arm64/v8\ud83d\ude00"' "variant \"v8\\ud83d\\ude00\" $A"
want_bad "want with '#' -> error" 'linux/arm/v7#x' '"linux/arm/v7#x"' "variant \"v7#x\" $A"
want_bad "want with '*' -> error" 'linux/*' '"linux/*"' "architecture \"*\" $A"
want_bad "want with '@' -> error" 'linux/amd64@x' '"linux/amd64@x"' "architecture \"amd64@x\" $A"
want_bad "want os with a '.' -> error" 'lin.ux/amd64' '"lin.ux/amd64"' 'os "lin.ux" contains a character outside [A-Za-z0-9_-]'
want_bad "want os with an os.version suffix -> error" 'windows(10.0)/amd64' '"windows(10.0)/amd64"' 'os "windows(10.0)" contains a character outside [A-Za-z0-9_-]'
want_bad "want variant '.' -> error" 'linux/amd64/.' '"linux/amd64/."' 'variant "." must not be "." or ".."'
want_bad "want architecture '..' -> error" 'linux/..' '"linux/.."' 'architecture ".." must not be "." or ".."'
want_bad "want with a space inside -> error" 'linux/amd 64' '"linux/amd 64"' 'architecture "amd 64" contains whitespace or a control character'
want_bad "want 'linux/' -> error" 'linux/' '"linux/"' 'architecture "" is empty'
want_bad "want 'linux' -> error" 'linux' '"linux"' 'want os/arch[/variant]'
run_missing "linux/amd64 linux/arm64\$" linux/amd64
err_has "<have> entry 'linux/arm64\$' -> error naming the index side" 'invalid index platform "linux/arm64$": architecture "arm64$" contains a character outside [A-Za-z0-9_.-]'
run_missing "linux/amd64 linux/amd${NEL}64" linux/amd64
err_has "<have> entry with U+0085 (NEL) -> error naming the index side, shown escaped" 'invalid index platform "linux/amd\u008564"'
run_missing "linux/amd64${NBSP}linux/arm64" linux/arm64
err_has "<have> entries joined by U+00A0 (not a separator) -> one invalid index entry" 'invalid index platform "linux/amd64\u00a0linux/arm64"'
run_canonical linux/x86-64 linux/arm64/v8.0 my_os-1/amd64 linux/arm64/v8.2 LINUX/ARM_X
ok_is "'_', '.', '-' and upper case are in the alphabet" "$(printf 'linux/amd64\nlinux/arm64\nmy_os-1/amd64\nlinux/arm64/v8.2\nlinux/arm_x')"

echo ""
echo "=== canonical_platforms: validate wanted platforms before any registry call ==="
# The guard checks image.yaml's platforms with this before it probes the parent tag, so a
# malformed entry fails even when the tag is unpublished (bootstrap skip).
run_canonical linux/amd64 linux/aarch64 linux/arm64/v8 Linux/ARM linux/i386
ok_is "canonical form, one per line, once, in the given order" "$(printf 'linux/amd64\nlinux/arm64\nlinux/arm/v7\nlinux/386')"
run_canonical
ok_is "no platforms: nothing printed" ""
# The library takes values as given: it never trims, unquotes or drops one, so every value the
# image.yaml reader (declared_platforms, which the guard and the repin script use) hands it is
# judged as the reader read it.
run_canonical linux/amd64 "" linux/arm64
err_has "empty value between valid ones -> error, not dropped" 'invalid wanted platform "": want os/arch[/variant]'
run_canonical linux/amd64 " linux/arm64"
err_has "leading space -> error, not trimmed" 'invalid wanted platform " linux/arm64": os " linux" contains whitespace or a control character'
run_canonical "linux/arm64 " linux/amd64
err_has "trailing space -> error, not trimmed" 'invalid wanted platform "linux/arm64 ": architecture "arm64 " contains whitespace or a control character'
run_canonical '"linux/arm64"'
err_has "quoted value -> error, not unquoted" 'invalid wanted platform "\"linux/arm64\"": os "\"linux" contains a character outside [A-Za-z0-9_-]'
run_canonical "linux/amd 64"
err_has "space inside -> error, not removed" 'invalid wanted platform "linux/amd 64": architecture "amd 64" contains whitespace or a control character'
for bad in linux "" linux/ linux/arm/v7/x "linux/amd64 linux/arm64"; do
  run_canonical linux/amd64 "$bad"
  err_has "'$bad' -> error naming the wanted side" "invalid wanted platform \"$bad\""
done

echo ""
echo "=== platforms_from_json: image.yaml (yq -o=json) -> one platform per YAML value ==="
# The workflows used to run `yq -r '(.platforms // ["linux/amd64"])[]'` and take each output line
# as a platform, so a multi-line value ('- |-' over two lines, or "linux/amd64\nlinux/arm64")
# became two platforms and passed against an index with both, and a mapping's values counted as
# items. platforms_from_json takes yq's JSON for the whole document and keeps each value whole.
# The values themselves are canonical_platforms' / missing_platforms' to judge, as written.
run_from_json 'null'
ok_is "empty image.yaml (null document): default linux/amd64" "linux/amd64"
run_from_json '{"name":"t"}'
ok_is "no platforms key: default linux/amd64" "linux/amd64"
run_from_json '{"name":"t","platforms":null}'
ok_is "platforms: with no value (null): default linux/amd64" "linux/amd64"
# Pretty-printed, as yq 4.44.6 prints it.
run_from_json "$(printf '{\n  "name": "t",\n  "platforms": [\n    "linux/amd64",\n    "linux/arm64"\n  ]\n}')"
ok_is "two items: one per line, in order" "$(printf 'linux/amd64\nlinux/arm64')"
run_from_json '{"platforms":["Linux/AMD64"," linux/arm64","linux/amd 64","-r","--arg","linux","linux/amd64"]}'
ok_is "values printed exactly as written (not trimmed, normalized, validated or de-duplicated)" \
  "$(printf 'Linux/AMD64\n linux/arm64\nlinux/amd 64\n-r\n--arg\nlinux\nlinux/amd64')"
# <label>|<image.yaml as JSON>|<reason>
while IFS='|' read -r label json want; do
  run_from_json "$json"
  err_has "$label" "$want"
done <<'TABLE'
literal block scalar (strip) over two lines -> error, not two platforms|{"name":"t","platforms":["linux/amd64\nlinux/arm64"]}|has an invalid platforms item at platforms[0]: "linux/amd64\nlinux/arm64" contains a line break
double-quoted "linux/amd64\nlinux/arm64" after a valid item -> error naming its index|{"platforms":["linux/s390x","linux/amd64\nlinux/arm64"]}|has an invalid platforms item at platforms[1]: "linux/amd64\nlinux/arm64" contains a line break
literal block scalar (clip: its trailing newline kept) -> error|{"platforms":["linux/amd64\n"]}|has an invalid platforms item at platforms[0]: "linux/amd64\n" contains a line break
item with a trailing CR -> error|{"platforms":["linux/amd64","linux/arm64\r"]}|has an invalid platforms item at platforms[1]: "linux/arm64\r" contains a line break
item with a CR inside -> error|{"platforms":["linux/amd64\rlinux/arm64"]}|has an invalid platforms item at platforms[0]: "linux/amd64\rlinux/arm64" contains a line break
platforms a string -> error, not the default|{"platforms":"linux/amd64"}|has an invalid platforms value: "linux/amd64" is not a list
platforms '-linux/amd64' (no space after '-': a string) -> error|{"platforms":"-linux/amd64"}|has an invalid platforms value: "-linux/amd64" is not a list
platforms a mapping -> error, its values not taken as items|{"platforms":{"a":"linux/amd64","b":"linux/arm64"}}|has an invalid platforms value: {"a":"linux/amd64","b":"linux/arm64"} is not a list
platforms false -> error, not the default|{"platforms":false}|has an invalid platforms value: false is not a list
platforms an empty list -> error|{"platforms":[]}|has an invalid platforms value: [] is an empty list
numeric item -> error|{"platforms":["linux/amd64",5]}|has an invalid platforms item at platforms[1]: 5 is not a string
null item ('- ' with nothing after it) -> error|{"platforms":[null]}|has an invalid platforms item at platforms[0]: null is not a string
nested list item -> error, not flattened|{"platforms":[["linux/amd64","linux/arm64"]]}|has an invalid platforms item at platforms[0]: ["linux/amd64","linux/arm64"] is not a string
mapping item -> error|{"platforms":[{"os":"linux","architecture":"amd64"}]}|has an invalid platforms item at platforms[0]: {"os":"linux","architecture":"amd64"} is not a string
empty item last (would vanish from the line-per-value output) -> error|{"platforms":["linux/amd64",""]}|has an invalid platforms item at platforms[1]: "" is empty
document a string -> error|"linux/amd64"|is not a YAML mapping
document a list -> error|["linux/amd64"]|is not a YAML mapping
TABLE
run_from_json "$(printf '{"name":"t"}\n{"platforms":["linux/arm64"]}')"
err_has "two YAML documents (yq prints two JSON values) -> error" "is not a single YAML document"
run_from_json ''
err_has "no JSON at all (yq printed nothing) -> error, not the default" "is not a single YAML document"
run_from_json 'name: t'
err_has "YAML instead of yq's JSON -> error" "is not a single YAML document"
rc=0; OUT=$(PATH="/nonexistent" platforms_from_json <<<'{"platforms":["linux/amd64"]}' 2>"$ERRF") || rc=$?
ERR=$(cat "$ERRF"); RC=$rc
tool_err_has "platforms_from_json, jq not on PATH -> status 2" "cannot be checked: jq is not on PATH"
rc=0; OUT=$(PATH="$FAKEJQ/bin:$PATH" platforms_from_json <<<'{"platforms":["linux/amd64"]}' 2>"$ERRF") || rc=$?
ERR=$(cat "$ERRF"); RC=$rc
tool_err_has "platforms_from_json, jq exits non-zero -> status 2 with jq's error" "cannot be checked: jq failed: jq: error: simulated failure"

echo ""
echo "=== wanted / <have> values are data, never jq options ==="
# A wanted platform that starts with '-' used to reach jq's option parser: -r and -c were taken
# as options (so 'canonical_platforms linux/amd64 -r' succeeded and the guard bootstrap-skipped),
# --arg ate the next values, -h printed help: status 0 or 2, never the data verdict. Each must be
# an invalid wanted platform (status 1), first or after a valid one, as must an empty value and
# one with a newline.
for bad in -c -- -x -r --arg --args --jsonargs -L -h --help -n -e "" "$(printf 'linux/amd64\nlinux/arm64')"; do
  json=$(jq -nr --arg v "$bad" '$v | tojson')
  run_canonical linux/amd64 "$bad"
  err_has "canonical_platforms linux/amd64 $json -> invalid wanted platform (data, status 1)" "invalid wanted platform $json"
  run_canonical "$bad" linux/amd64
  err_has "canonical_platforms $json linux/amd64 -> invalid wanted platform (data, status 1)" "invalid wanted platform $json"
  run_missing "linux/amd64" linux/amd64 "$bad"
  err_has "missing_platforms <have> linux/amd64 $json -> invalid wanted platform (data, status 1)" "invalid wanted platform $json"
done
run_canonical --arg w0 linux/amd64
err_has "canonical_platforms --arg w0 linux/amd64 -> invalid wanted platform \"--arg\"" 'invalid wanted platform "--arg"'
# <have> is passed with --arg, which takes its value verbatim: a dash-leading one is an index entry.
for bad in -c -- -r --arg; do
  run_missing "$bad" linux/amd64
  err_has "missing_platforms '$bad' linux/amd64 -> invalid index platform (data, status 1)" "invalid index platform \"$bad\""
done

# ---------------------------------------------------------------------------
# declared_platforms <image.yaml>: the platforms an image declares (the guard and
# scripts/repin-chained-base.sh read image.yaml with it). Block sequence only; no key means the
# linux/amd64 default; a key that yields nothing is an error, never a silent default.
# run_declared <yaml text>: writes <yaml text> to a temp image.yaml and runs declared_platforms on it.
YAML="$TMPD/image.yaml"
run_declared() {
  local rc=0
  printf '%s' "$1" > "$YAML"
  OUT=$(declared_platforms "$YAML" 2>"$ERRF") || rc=$?
  ERR=$(cat "$ERRF"); RC=$rc
}

echo ""
echo "=== declared_platforms: block sequence, default, and parse errors ==="
run_declared $'name: x\nplatforms:\n  - linux/amd64\n  - linux/arm64\ntags:\n  - "1.0"\n'
ok_is "block sequence: items in order, block ends at the next top-level key" "$(printf 'linux/amd64\nlinux/arm64')"
run_declared $'platforms: # build targets\n  # a comment line inside the block\n  - "linux/amd64"   # trailing comment\n  -   linux/arm/v7  \n'
ok_is "quotes, comments and extra spaces are stripped" "$(printf 'linux/amd64\nlinux/arm/v7')"
# Valid YAML that the awk reader does not take: it fails loudly rather than defaulting.
run_declared $'platforms:\n- linux/amd64\n'
err_has "unindented '- item' lines -> error, not the default" "has a 'platforms:' item this reader cannot parse (line 2: - linux/amd64)"
run_declared $'name: x\ntags:\n  - latest\n'
ok_is "no platforms: key -> linux/amd64 default" "linux/amd64"
run_declared $'name: x\nbuild:\n  platforms:\n    - linux/arm64\n'
ok_is "an indented (nested) platforms: key is not the top-level key -> default" "linux/amd64"
run_declared $'name: x\nplatforms: [linux/amd64, linux/arm64]\n'
err_has "flow sequence -> error, not the default" "has a 'platforms:' key but none parsed (only block-sequence supported)"
run_declared $'platforms:\nname: x\n'
err_has "platforms: key with no items -> error" "has a 'platforms:' key but none parsed"
rc=0; OUT=$(declared_platforms "$TMPD/does-not-exist.yaml" 2>"$ERRF") || rc=$?
ERR=$(cat "$ERRF"); RC=$rc
err_has "missing file -> error" "not found"

# Every other spelling YAML (and yq, which build.yml uses) reads as the top-level platforms key is
# either read the same way or refused: a declared linux/arm64 must never turn into the
# linux/amd64 default. TDD (PR #123 review): written before the reader knew any key but a plain
# `platforms:`. Against that reader 35 of the 39 cases below failed (it took the default, read
# the first of two keys, or kept quotes, anchors and tags as part of a platform) and the
# unindented-item case above had the old message; CRLF, the deeper indentation, the
# commented-out items and the repo-wide check passed before and after.
echo ""
echo "=== declared_platforms: other spellings of the platforms key are read, never defaulted ==="
while IFS='|' read -r label text; do
  run_declared "$(printf '%b' "$text")"
  ok_is "$label -> its items, not the default" "$(printf 'linux/amd64\nlinux/arm64')"
done <<'TABLE'
double-quoted key "platforms":|name: x\n"platforms":\n  - linux/amd64\n  - linux/arm64\n
single-quoted key 'platforms':|name: x\n'platforms':\n  - linux/amd64\n  - linux/arm64\n
space before the colon (platforms :)|name: x\nplatforms :\n  - linux/amd64\n  - linux/arm64\n
quoted key, space and comment ("platforms" :  # c)|"platforms" :  # c\n  - linux/amd64\n  - linux/arm64\n
single-quoted items|platforms:\n  - 'linux/amd64'\n  - 'linux/arm64'\n
deeper indentation, blank line inside the block|platforms:\n\n    - linux/amd64\n\n    - linux/arm64\nname: x\n
CRLF line endings|name: x\r\nplatforms:\r\n  - linux/amd64\r\n  - linux/arm64\r\n
UTF-8 byte order mark before the key|\0357\0273\0277platforms:\n  - linux/amd64\n  - linux/arm64\n
document start marker with a comment (--- # c)|# c\n--- # doc\nname: x\nplatforms:\n  - linux/amd64\n  - linux/arm64\n
document end marker, then comments|platforms:\n  - linux/amd64\n  - linux/arm64\n... # end\n\n# trailing comment\n
comments holding ': ' and a quote after a value or a key|about: a # see: "x\nbuild: # see: "y\n  k: 'v' # and: "z\nplatforms:\n  - linux/amd64\n  - linux/arm64\n
multi-line plain value (continuation lines more indented)|about: a\n  b\n  c\nplatforms:\n  - linux/amd64\n  - linux/arm64\n
one-line quoted values, [ ] lists, block scalars, anchors and aliases before the key|description: "a \\"quoted\\" value"\nsummary: 'it''s fine'\nabout: Jupyter's "notebook" [stack] {x}\nnotes: \x7c\n  free text, with: colons\n  and #hashes\nanchors: &a\n  k: v\ncopy: *a\nmatrix:\n  - version: "3.11"\n    tags: ["3.11", 'x', plain]\n  - tags: []\nplatforms:\n  - linux/amd64\n  - linux/arm64\n
TABLE

echo ""
echo "=== declared_platforms: no top-level platforms key -> the linux/amd64 default ==="
while IFS='|' read -r label text; do
  run_declared "$(printf '%b' "$text")"
  ok_is "$label -> linux/amd64" "linux/amd64"
done <<'TABLE'
empty file|
only comments and a document start marker|# c\n---\n# d\n
platforms only inside a block scalar|name: x\nnotes: \x7c\n  platforms:\n    - linux/arm64\n
block scalar ended by a top-level key|notes: \x7c\nname: x\n
TABLE

echo ""
echo "=== declared_platforms: a top-level platforms key the reader cannot parse is an error ==="
while IFS='|' read -r label text want; do
  run_declared "$(printf '%b' "$text")"
  err_has "$label -> error, not the default" "$(printf '%b' "$want")"
done <<'TABLE'
quoted key, flow sequence|"platforms": [linux/arm64]\n|has a 'platforms:' key but none parsed (only block-sequence supported): line 1: "platforms": [linux/arm64]
spaced key, flow sequence|platforms : [linux/arm64]\n|has a 'platforms:' key but none parsed (only block-sequence supported): line 1: platforms : [linux/arm64]
empty flow sequence|platforms: []\n|has a 'platforms:' key but none parsed (only block-sequence supported): line 1: platforms: []
anchored list (platforms: &p)|platforms: &p\n  - linux/arm64\n|line 1: platforms: &p
alias (platforms: *p)|x: &p\n  - linux/arm64\nplatforms: *p\n|line 3: platforms: *p
tagged list (platforms: !!seq)|platforms: !!seq\n  - linux/arm64\n|line 1: platforms: !!seq
literal block scalar|platforms: \x7c\n  linux/arm64\n|line 1: platforms: \x7c
plain scalar|platforms: linux/arm64\n|line 1: platforms: linux/arm64
explicit null|platforms: ~\n|line 1: platforms: ~
key twice|platforms:\n  - linux/amd64\nname: x\n'platforms':\n  - linux/arm64\n|has more than one top-level 'platforms:' key (lines 1 and 4)
only commented-out items|platforms:\n  # - linux/arm64\nname: x\n|has a 'platforms:' key but none parsed
TABLE

# The reader takes only the layout it fully understands (see declared_platforms in
# scripts/lib/platforms.sh); everything else is refused with the line, whatever it would declare.
# TDD (second PR #123 review, of the reader that only knew more key spellings): the verifier's
# cases (an anchor or tag on the key, a flow mapping on the `---` line, an indented root mapping,
# an escaped quoted key) and the other column-0, multi-document, multi-line and line-break forms
# below were written against that reader first. All 27 rows failed: 22 with status 0 -- it read
# the anchored, tagged, aliased and escaped keys, the `---` flow mapping and the indented root as
# "no key" (the linux/amd64 default, where PyYAML and yq read linux/amd64 + linux/arm64), read a
# platforms: line inside a multi-line quoted value as the key (PyYAML and yq: the default), and
# split no line at a lone CR, NEL, LS or PS -- and 5 (flow-mapping document, merge key, explicit
# key, no space after the colon, mismatched quotes) refused already, under another message. The 4
# YAML bool/null/number/date items in the item table below also failed (status 0); the new
# accepted and default layouts, the escaped quoted items and the quoted "yes" passed before and
# after. A differential check against PyYAML and yq (6319 files: every images/*/image.yaml,
# hand-written variants and seeded mutations, under mawk, gawk, BWK awk and busybox awk) found no
# file that PyYAML or yq reads where this reader prints another list with status 0.
# Rows pin rules of the reader, but no mutation check shows that every rule is pinned. The
# 5008e21 and df9558b commit messages and an earlier version of this comment said so, and were
# wrong both times. The third PR #123 review found rules no row exercised: with one removed
# (skipping an anchor or tag, checking what follows an alias, reading on after a quoted key, a
# `- ` entry or a quoted scalar, stripping a BOM only on line 1) the reader printed linux/arm64
# with status 0 for a file PyYAML and yq read as the linux/amd64 default, and this suite stayed
# green. Two more turned up while pinning those: `?` in the indicator list, and a tab after a
# nested key's colon (yq reads the default there; PyYAML refuses the file). The rows from
# "multi-line quoted value after an anchor" to "comment inside a [ ] list", the indicator loop
# below, the comment, multi-line plain value and `n` item rows and the trailing spaces in the
# stripped-item case were added for them, and for rules whose removal only admits YAML that
# PyYAML and yq refuse, or only refuses more.
# The fourth review loosened rules instead of removing them. Each of these printed a list PyYAML
# or yq do not read, with status 0, and all four suites (lib, repin, mocked guard, drift step)
# stayed green: any `#` before a `: ` read as a comment, a backslash allowed in a double-quoted
# [ ] item, any text allowed in a single-quoted one or after the closing `]`, `:` allowed in an
# item, or one of on, off, no, true and false dropped from the bool/null words. The rows from
# "'#' after a non-space in a nested key" on, the bool/null loop and the item rows from "mapping
# item" on were added for them and for what the mutation check below found.
# Mutation check (fourth review, not committed): 329 copies of the reader, each with one change:
# the third review's 71; 14 for the fourth review's findings (its four loosenings, `:` in an item,
# and dropping each of the nine bool/null words); 215 that add one character to a bracket
# expression (item, key name, [ ] item, anchor or alias name, block scalar header); and 29 other
# changes, mostly loosenings. Before these rows the four suites passed 244 of them. Each of the
# 244 was then run on the files, from a corpus of 78368 built around the reader's rules, that hold
# the rule it changes. For 32 of them a file turned up where the copy prints, with status 0, a list
# other than PyYAML's or yq's. All 32 fail now, and so does dropping y (PyYAML and yq read y as a
# string). The other 211 still pass, and none of them printed such a list for the files it was
# run on. Some cannot alter the output at all: dropping `*`, `!`, `|` or `>` from the indicator
# list (simple() handles them first), or `(#.*)?$` written as `(#|$)`. The committed reader
# prints a list with status 0 for 17830 of the 78368 files, each time the list PyYAML and yq read
# where they parse the file. This is evidence, not proof: a change outside this set, or a file
# outside this corpus, may still let a different list through.
echo ""
echo "=== declared_platforms: any other top-level layout is an error, never the default ==="
while IFS='|' read -r label text want; do
  run_declared "$(printf '%b' "$text")"
  err_has "$label -> error, not the default" "uses an unsupported image.yaml layout ($(printf '%b' "$want")"
done <<'TABLE'
anchor on the key (&k platforms:)|name: x\n&k platforms:\n  - linux/amd64\n  - linux/arm64\n|line 2: &k platforms:)
tag on the key (!!str platforms:)|name: x\n!!str platforms:\n  - linux/amd64\n  - linux/arm64\n|line 2: !!str platforms:)
alias as the key (*k :)|x: &k platforms\n*k :\n  - linux/amd64\n  - linux/arm64\n|line 2: *k :)
escaped double-quoted key ("platform\x73":)|"platform\\x73":\n  - linux/amd64\n  - linux/arm64\n|line 1: "platform\\x73":)
flow mapping on the --- line|--- {name: x, platforms: [linux/amd64, linux/arm64]}\n|line 1: --- {name: x, platforms: [linux/amd64, linux/arm64]})
flow-mapping document|{"name": "x", "platforms": ["linux/arm64"]}\n|line 1: {"name": "x", "platforms": ["linux/arm64"]})
indented root mapping|  name: x\n  platforms:\n    - linux/amd64\n    - linux/arm64\n|line 1:   name: x)
indented root mapping after a comment|# c\n\n  platforms:\n    - linux/arm64\n|line 3:   platforms:)
indented root mapping after ---|---\n  platforms:\n    - linux/arm64\n|line 2:   platforms:)
root sequence|- name: x\n  platforms:\n    - linux/arm64\n|line 1: - name: x)
merge key|base: &b\n  platforms:\n    - linux/arm64\n<<: *b\n|line 4: <<: *b)
explicit key (? platforms)|? platforms\n: [linux/arm64]\n|line 1: ? platforms)
no space after the colon|platforms:[linux/arm64]\n|line 1: platforms:[linux/arm64])
mismatched key quotes|"platforms':\n  - linux/arm64\n|line 1: "platforms':)
tab before the colon|platforms\t:\n  - linux/arm64\n|line 1: platforms\t:)
second document (--- after a key)|name: x\n---\nplatforms:\n  - linux/amd64\n  - linux/arm64\n|line 2: ---)
two document start markers|---\n---\nplatforms:\n  - linux/amd64\n  - linux/arm64\n|line 2: ---)
content after the ... end marker|name: x\n...\nplatforms:\n  - linux/amd64\n  - linux/arm64\n|line 3: platforms:)
%YAML directive|%YAML 1.1\n---\nplatforms:\n  - linux/amd64\n  - linux/arm64\n|line 1: %YAML 1.1)
multi-line double-quoted value over a top-level line|name: x\ndescription: "a\nplatforms:\n  - linux/arm64\nz: q"\n|line 2: description: "a)
multi-line single-quoted nested value|build:\n  note: 'a\nplatforms:\n  - linux/arm64\nz: q'\n|line 2:   note: 'a)
multi-line [ ] list|tags: [a,\nb]\nplatforms:\n  - linux/amd64\n  - linux/arm64\n|line 1: tags: [a,)
{ } mapping value|labels: {a: b}\nplatforms:\n  - linux/amd64\n  - linux/arm64\n|line 1: labels: {a: b})
lone CR line ends (YAML line breaks awk does not split on)|name: x\rplatforms:\r  - linux/amd64\r  - linux/arm64\r|line 1: name: x\\rplatforms:\\r  - linux/amd64\\r  - linux/arm64)
LS (U+2028) inside a line|description: x\0342\0200\0250platforms: [linux/amd64, linux/arm64]\n|line 1: description: x\0342\0200\0250platforms: [linux/amd64, linux/arm64])
NEL (U+0085) inside a comment|# c\0302\0205platforms: [linux/amd64, linux/arm64]\nname: x\n|line 1: # c\0302\0205platforms: [linux/amd64, linux/arm64])
PS (U+2029) line ends|name: x\0342\0200\0251platforms:\0342\0200\0251  - linux/arm64\n|line 1: name: x\0342\0200\0251platforms:
multi-line quoted value after an anchor|name: x\ndescription: &a "b\nplatforms:\n  - linux/arm64\nz: c"\n|line 2: description: &a "b)
multi-line quoted value after a tag|name: x\ndescription: !!str "b\nplatforms:\n  - linux/arm64\nz: c"\n|line 2: description: !!str "b)
multi-line quoted value after an alias key|x: &a k\ny:\n  *a : "b\nplatforms:\n  - linux/arm64\nz: c"\n|line 3:   *a : "b)
multi-line quoted value after a double-quoted nested key|build:\n  "a": "b\nplatforms:\n  - linux/arm64\nz: c"\n|line 2:   "a": "b)
multi-line quoted value after a single-quoted nested key|build:\n  'a': 'b\nplatforms:\n  - linux/arm64\nz: c'\n|line 2:   'a': 'b)
multi-line quoted value in a - entry|owners:\n  - "b\nplatforms:\n  - linux/arm64\nz: c"\n|line 2:   - "b)
UTF-8 byte order mark on a later line|name: x\n\0357\0273\0277platforms:\n  - linux/arm64\n|line 2: \0357\0273\0277platforms:)
quoted nested key, tab before the colon (yq reads a key)|build:\n  "a"\t: "b\nplatforms:\n  - linux/arm64\nz: c"\n|line 2:   "a"\t: "b)
content after ... on its line|name: x\n... foo\nplatforms:\n  - linux/arm64\n|line 2: ... foo)
content after a block scalar header|notes: \x7c x\n  text\nplatforms:\n  - linux/amd64\n  - linux/arm64\n|line 1: notes: \x7c x)
anchor name with a flow indicator (&[a, b])|description: &[a, b]\nplatforms:\n  - linux/amd64\n  - linux/arm64\n|line 1: description: &[a, b])
alias name with a flow indicator (*[a])|x: &a k\ncopy: *[a]\nplatforms:\n  - linux/amd64\n  - linux/arm64\n|line 2: copy: *[a])
multi-line quoted value after a nested ? key|build:\n  ? "b\nplatforms:\n  - linux/arm64\nz: c"\n|line 2:   ? "b)
multi-line quoted value after a nested key and a tab|build:\n  k:\t"b\nplatforms:\n  - linux/arm64\nz: c"\n|line 2:   k:\t"b)
comment inside a [ ] list (it continues on the next line)|tags: [a #b]\nplatforms:\n  - linux/amd64\n  - linux/arm64\n|line 1: tags: [a #b])
'#' after a non-space in a nested key (a#b: is the key, then a multi-line quoted value)|build:\n  a#b: "x\nplatforms:\n  - linux/arm64\nz: q"\n|line 2:   a#b: "x)
escaped quote in a [ ] list item ("a\\" goes on to the next line)|build:\n  k: ["a\\"]\nplatforms:\n  - linux/arm64\nz: q"]\n|line 2:   k: ["a\\"])
unclosed single-quoted [ ] list item|build:\n  k: ['b', ']\nplatforms:\n  - linux/arm64\nz: q']\n|line 2:   k: ['b', '])
[ ] list as a nested key, then a multi-line quoted value|build:\n  [a]: "x\nplatforms:\n  - linux/arm64\nz: q"\n|line 2:   [a]: "x)
unclosed double-quoted [ ] list item|x: ["a]\nplatforms:\n  - linux/arm64\nz: q"]\n|line 1: x: ["a])
single-quoted [ ] list item with a doubled quote ('a'' goes on)|x: ['a'']\nplatforms:\n  - linux/arm64\nz: q']\n|line 1: x: ['a''])
multi-line double-quoted scalar as the document (yq: no key)|"a: x\nplatforms:\n  - linux/arm64\nz: q"\n|line 1: "a: x)
multi-line single-quoted scalar as the document (yq: no key)|'a: x\nplatforms:\n  - linux/arm64\nz: q'\n|line 1: 'a: x)
TABLE

# A value may not start with any other YAML indicator. PyYAML and yq refuse most of these; they
# read `:a` and `?a` as plain scalars, which this reader refuses all the same.
for c in ',' ']' '}' '%' '@' '`' ':' '?'; do
  run_declared "x: ${c}a"$'\nplatforms:\n  - linux/amd64\n  - linux/arm64\n'
  err_has "a value starting with $c -> error, not the default" "uses an unsupported image.yaml layout (line 1: x: ${c}a)"
done

echo ""
echo "=== declared_platforms: an item the reader cannot parse is an error ==="
while IFS='|' read -r label text want; do
  run_declared "$(printf '%b' "$text")"
  err_has "$label -> error" "has a 'platforms:' item this reader cannot parse ($(printf '%b' "$want"))"
done <<'TABLE'
'-' without a space (a scalar, not an item)|platforms:\n  -linux/arm64\n|line 2:   -linux/arm64
continuation line|platforms:\n  - linux/amd64\n    linux/arm64\n|line 3:     linux/arm64
item indented deeper than the first|platforms:\n  - linux/amd64\n    - linux/arm64\n|line 3:     - linux/arm64
item indented less than the first|platforms:\n    - linux/amd64\n  - linux/arm64\n|line 3:   - linux/arm64
unindented item after indented ones|platforms:\n  - linux/amd64\n- linux/arm64\n|line 3: - linux/arm64
nested flow sequence item|platforms:\n  - [linux/arm64]\n|line 2:   - [linux/arm64]
anchored item|platforms:\n  - &a linux/arm64\n|line 2:   - &a linux/arm64
alias item|platforms:\n  - *a\n|line 2:   - *a
tagged item|platforms:\n  - !!str linux/arm64\n|line 2:   - !!str linux/arm64
mapping item|platforms:\n  - os: linux\n|line 2:   - os: linux
unterminated quote|platforms:\n  - "linux/arm64\n|line 2:   - "linux/arm64
empty item|platforms:\n  -\n  - linux/arm64\n|line 2:   -
'#' inside the value (not a comment)|platforms:\n  - linux/arm64#v8\n|line 2:   - linux/arm64#v8
nested sequence item|platforms:\n  - - linux/arm64\n|line 2:   - - linux/arm64
escaped double-quoted item|platforms:\n  - "linux\\x2farm64"\n|line 2:   - "linux\\x2farm64"
single-quoted item with an escaped quote|platforms:\n  - 'linux''/arm64'\n|line 2:   - 'linux''/arm64'
YAML bool item (yes)|platforms:\n  - linux/amd64\n  - yes\n|line 3:   - yes
YAML 1.1 bool item (n)|platforms:\n  - n\n|line 2:   - n
YAML null item|platforms:\n  - Null\n|line 2:   - Null
YAML number item|platforms:\n  - 1.0\n|line 2:   - 1.0
YAML date item|platforms:\n  - 2001-12-14\n|line 2:   - 2001-12-14
mapping item (linux/amd64:)|platforms:\n  - linux/amd64:\n|line 2:   - linux/amd64:
unterminated single quote (it goes on to the next line)|platforms:\n  - 'linux/arm64\nz: q'\n|line 2:   - 'linux/arm64
escape first in a double-quoted item|platforms:\n  - "\\x6cinux/arm64"\n|line 2:   - "\\x6cinux/arm64"
comment as the item (a null item)|platforms:\n  - #linux/arm64\n|line 2:   - #linux/arm64
anchor with no value (a null item)|platforms:\n  - &a\n|line 2:   - &a
tag with no value|platforms:\n  - !a\n|line 2:   - !a
literal block scalar item|platforms:\n  - \x7c\n|line 2:   - \x7c
folded block scalar item|platforms:\n  - >\n|line 2:   - >
explicit key item (?)|platforms:\n  - ?\n|line 2:   - ?
empty key item (:)|platforms:\n  - :\n|line 2:   - :
nested empty sequence item (- -)|platforms:\n  - -\n|line 2:   - -
YAML null item (~)|platforms:\n  - ~\n|line 2:   - ~
YAML float item (.inf)|platforms:\n  - .inf\n|line 2:   - .inf
YAML int item (0)|platforms:\n  - 0\n|line 2:   - 0
TABLE
# Each YAML 1.1 bool and null word is refused as a plain item, in the three spellings PyYAML reads
# as a bool or null (lower, Title, UPPER). y and n are YAML 1.1 bools too; PyYAML keeps them as
# strings, and the reader refuses them all the same.
for w in y n yes no on off true false null; do
  t=$(printf '%s' "$w" | awk '{ print toupper(substr($0, 1, 1)) substr($0, 2) }')
  u=$(printf '%s' "$w" | tr '[:lower:]' '[:upper:]')
  vs=$w; [ "$t" = "$w" ] || vs="$vs $t"; [ "$u" = "$t" ] || vs="$vs $u"
  for v in $vs; do
    run_declared "platforms:"$'\n'"  - $v"$'\n'
    err_has "YAML bool or null item ($v) -> error" "has a 'platforms:' item this reader cannot parse (line 2:   - $v)"
  done
done
run_declared $'platforms:\n  - "yes"\n  - \'linux/arm64\'\n'
ok_is "quoted items are strings, even a YAML bool word" "$(printf 'yes\nlinux/arm64')"

# The values the guard's (u) cases (#122) declare beside a valid item. YAML reads each as a string
# with a blank, quote or other character the item pattern refuses, or as an empty string or null,
# so the reader must refuse it with its line, never trim, squeeze, unquote or drop it into a list
# YAML does not read. TDD (after the #122 merge): two copies of the reader passed every row above,
# one that squeezed spaces and tabs out of an item (only the mocked guard's (u8) to (u10) caught
# it) and one that trimmed blanks inside an item's quotes (nothing caught it); both fail here.
echo ""
echo "=== declared_platforms: an item with blanks, stray quotes or nothing in it is refused ==="
while IFS='|' read -r label item; do
  run_declared "$(printf 'platforms:\n  - linux/amd64\n%b\n' "$item")"
  err_has "$label -> error, not trimmed, squeezed or dropped" \
    "has a 'platforms:' item this reader cannot parse (line 3: $(printf '%b' "$item"))"
done <<'TABLE'
space inside a double-quoted item|  - "linux/amd 64"
space inside a single-quoted item|  - 'linux/amd 64'
space inside a plain item, then a comment|  - linux/amd 64   # c
tab inside a plain item|  - linux/amd\t64
space first inside the quotes|  - " linux/arm64"
space last inside the quotes|  - 'linux/arm64 '
tab last inside the quotes|  - "linux/arm64\t"
quotes around a space only|  - " "
empty double-quoted item|  - ""
empty single-quoted item|  - ''
comment-only item|  - # TODO
item -r (a jq option spelling)|  - -r
item --arg (a jq option spelling)|  - --arg
item --|  - --
U+00A0 inside an item|  - linux/amd\0302\024064
U+00A0 after an item (not YAML padding)|  - linux/amd64\0302\0240
unmatched closing quote|  - linux/amd64"
mismatched quotes|  - "linux/amd64'
TABLE

# The checks run declared_platforms on every image in the repo: none may trip the stricter reader.
echo ""
echo "=== declared_platforms: every images/*/image.yaml in the repo parses ==="
bad=""
for y in "$REPO_ROOT"/images/*/image.yaml; do
  declared_platforms "$y" >/dev/null 2>"$ERRF" || bad="$bad ${y#"$REPO_ROOT"/}: $(cat "$ERRF");"
done
if [ -z "$bad" ]; then
  pass_case "every images/*/image.yaml parses"
else
  fail_case "image.yaml file(s) declared_platforms refuses:$bad"
fi

# ---------------------------------------------------------------------------
echo ""
echo "=================================================================="
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
echo "=================================================================="
if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi
exit 0
