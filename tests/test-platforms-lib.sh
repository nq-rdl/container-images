#!/usr/bin/env bash
# Offline, hermetic unit tests for scripts/lib/platforms.sh (+ scripts/lib/platforms.jq): the one
# platform implementation shared by the three base-pin checks:
# tests/test-chained-bases-reachable.sh, the FROM-pin step in
# .github/workflows/validate-base-pins.yml and .github/workflows/base-drift.yml.
#
#   index_platforms              manifest JSON on stdin -> the index's runnable platforms
#   missing_platforms HAVE P...  the wanted platforms P that HAVE does not cover
#   canonical_platforms P...     the wanted platforms P, validated, in canonical form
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
  # WANT is filled in one place only, from the output of platforms_from_json.
  hits=$(grep -nE '(^|[^[:alnum:]_])WANT(\+?=|[[:space:]]*<)|mapfile[^#]*WANT' "$f" \
         | grep -vF 'mapfile -t WANT <<<"$wants"' || true)
  [ -z "$hits" ] || problems+=$'\n'"    | WANT filled other than by mapfile -t WANT <<<\"\$wants\": $hits"
  grep -qF 'mapfile -t WANT <<<"$wants"' "$f" || problems+=$'\n''    | no mapfile -t WANT <<<"$wants"'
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
# The library takes values as given: it never trims, unquotes or drops one, so a reader that
# hands it image.yaml's scalars as written gets every one judged (the guard's read_platforms).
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
echo ""
echo "=================================================================="
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
echo "=================================================================="
if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi
exit 0
