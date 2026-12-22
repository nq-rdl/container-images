#!/usr/bin/env bash
# Offline, hermetic test for the "Resolve drift and validate new index" step (id: drift) of
# .github/workflows/base-drift.yml: the weekly job that bumps digest-pinned bases and opens a
# base-drift/<image> PR when the step reports changed=1.
#
# The step's `run:` script is extracted from the workflow with python3 + PyYAML (never copied, so
# this tests what CI runs) and executed the way Actions runs it (bash --noprofile --norc -eo
# pipefail) from a sandbox repo root that holds a small images/ tree plus symlinks to the real
# scripts/repin-chained-base.sh and scripts/lib. No network, no real crane or yq.
#
#   * Stub crane: fixture-driven. `crane digest|manifest <ref>` appends "<subcommand> <ref>" to
#     calls.log, then replays <key>.out to stdout, <key>.err to stderr and exits with <key>.rc,
#     where <key> is "<subcommand>_<ref>" with '/', ':' and '@' replaced by '_'. A call with no
#     fixture exits 99 and any other shape exits 98, so an unexpected registry call fails loudly.
#   * Stub yq: answers only the step's own query, `yq -o=json '.' <f>`, with PyYAML: each YAML
#     document as JSON, one after another, as yq v4 prints them (the same values for these
#     fixtures); any other query exits 97. The step hands that JSON to platforms_from_json.
#   * Curated PATH: stub crane + yq, the caller's jq, and bash, grep, sed, awk, tail, dirname,
#     mktemp, rm, cat, tr and perl resolved from /usr/bin:/bin first. A real crane (pixi's or
#     setup-crane's) is never visible. On macOS that is bash 3.2 with BSD tools, so the step and
#     scripts/repin-chained-base.sh must not need bash >= 4 or GNU-only options (no mapfile;
#     tests/test-platforms-lib.sh checks this statically).
#
# Cases:
#   (1) direct FROM drift -> FROM rewritten, changed=1   (2) direct FROM current -> changed=0
#   (3) chained ARG drift -> ARG rewritten once for a multi-stage file, changed=1
#   (4) chained ARG current -> changed=0, no manifest call
#   (5) chained parent unpublished (MANIFEST_UNKNOWN) -> bootstrap SKIP, exit 0, changed=0
#   (6) chained new digest misses a declared platform -> step fails, file untouched
#   (7) chained parent DENIED -> step fails, file untouched
#   (8) direct FROM and chained ARG both drift -> both rewritten, changed=1
#   (9) direct FROM new digest misses a platform -> exit 0, no changed output (unchanged behaviour)
#   (10) no digest-pinned FROM and no chained ARG -> changed=0, no registry call
#   (11)-(13) an image.yaml platforms value platforms_from_json refuses (a multi-line item, a
#        mapping) or a file yq cannot read -> step fails before any registry call, file untouched,
#        even though the FROM pin drifted to an index with every platform those lines name
#   (s1)-(s3) static: the drift job's token has only contents: read and packages: read (the bump
#        branch and PR use the App token; tests/test-base-drift-pr.sh covers that step), (s1b) the
#        discover job's only contents: read; a GHCR login between setup-crane and the drift step;
#        the PR step still runs on changed == '1' and commits only the Containerfile.
# TDD: written before base-drift.yml reconciled chained pins. Against that workflow 16 checks
# passed and 17 failed: (1), (2), (4), (9), (10) and (s3) passed; (3) and (8) left the ARG alone;
# (5) passed its exit/changed and file checks but failed its bootstrap-SKIP output check (the
# repin script never ran); (6) and (7) exited 0; (s1), (s1b) and (s2) failed. (s1b) was added
# after review, red against this workflow's earlier workflow-level grant of all three scopes.
# (11)-(13) came with the merge of #122's round-3 fixes, which read image.yaml with yq -o=json and
# platforms_from_json. Against the step before it (a read loop over yq -r
# '(.platforms // ["linux/amd64"])[]' in a process substitution), run with yq 4.44.6 itself as the
# stub, (11) and (12) bumped the FROM pin (exit 0, changed=1: the item's two lines, or the
# mapping's two values, read as linux/amd64 and linux/arm64) and (13) failed only as "declares no
# platforms" (yq's own failure, inside the process substitution, went unseen). A copy of the merged
# step that fills WANT from platforms_from_json through a process substitution bumped (11) and (12)
# too.
#
# Needs python3 with PyYAML (pixi's env has it; CI: python3 -m pip install --user pyyaml==6.0.3)
# and jq.
#
# Usage:
#   bash tests/test-base-drift-step.sh       (pixi run test-base-drift-step)
#   WORKFLOW=/tmp/copy/base-drift.yml bash tests/test-base-drift-step.sh   (mutation testing)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="${WORKFLOW:-$REPO_ROOT/.github/workflows/base-drift.yml}"
[ -f "$WORKFLOW" ] || { echo "ERROR: workflow not found: $WORKFLOW"; exit 1; }
WORKFLOW="$(cd "$(dirname "$WORKFLOW")" && pwd)/$(basename "$WORKFLOW")"
PYTHON=$(type -P python3) || { echo "ERROR: python3 not on PATH"; exit 1; }
JQ=$(type -P jq) || { echo "ERROR: jq not on PATH (the step needs it; run 'pixi install')"; exit 1; }

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

# PyYAML is imported from a script file in the sandbox (sys.path[0] is then the sandbox, which
# holds only files written here). -E ignores PYTHON* variables; not -I, which would also hide a
# `pip install --user` PyYAML (how CI installs it).
cat > "$SANDBOX/wf.py" <<'PYEOF'
import json
import re
import sys
try:
    import yaml
except ImportError:
    sys.exit("ERROR: python3 cannot import yaml: run via pixi, or python3 -m pip install --user pyyaml==6.0.3")

mode, path = sys.argv[1], sys.argv[2]
if mode == "yq":
    # yq -o=json '.' <path>: each document as pretty-printed JSON (an empty file is one null).
    with open(path) as f:
        docs = list(yaml.safe_load_all(f)) or [None]
    for doc in docs:
        print(json.dumps(doc, indent=2))
    sys.exit(0)

with open(path) as f:
    wf = yaml.safe_load(f)
steps = wf["jobs"]["drift"]["steps"]
if mode == "run":
    found = [s for s in steps if s.get("id") == "drift"]
    if len(found) != 1:
        sys.exit("ERROR: expected exactly one step with id: drift in jobs.drift, found %d" % len(found))
    sys.stdout.write(found[0]["run"])
elif mode == "facts":
    def first(pred):
        return next((i for i, s in enumerate(steps) if pred(s)), -1)
    login = first(lambda s: "crane auth login ghcr.io" in (s.get("run") or ""))
    login_step = steps[login] if login >= 0 else {}
    pr = first(lambda s: "gh pr create" in (s.get("run") or ""))
    pr_step = steps[pr] if pr >= 0 else {}
    def perms(job):
        # The job's token scopes: its own permissions: block, else the workflow-level one.
        p = wf["jobs"][job].get("permissions", wf.get("permissions"))
        if isinstance(p, dict):
            return ",".join("%s=%s" % kv for kv in sorted(p.items()))
        return "unset" if p is None else str(p)
    print("perms_drift=%s" % perms("drift"))
    print("perms_discover=%s" % perms("discover"))
    print("setup_crane=%d" % first(lambda s: s.get("uses") == "./.github/actions/setup-crane"))
    print("login=%d" % login)
    print("login_token=%s" % (login_step.get("env") or {}).get("GH_TOKEN", ""))
    print("login_stdin=%s" % ("--password-stdin" in (login_step.get("run") or "")))
    print("drift=%d" % first(lambda s: s.get("id") == "drift"))
    print("pr_if=%s" % pr_step.get("if", ""))
    pr_run = pr_step.get("run") or ""
    print("pr_add=%s" % ('cf="images/${IMAGE}/Containerfile"' in pr_run
                         and re.findall(r"^\s*git add (.*)$", pr_run, re.M) == ['"$cf"']))
else:
    sys.exit("ERROR: unknown mode " + mode)
PYEOF
"$PYTHON" -E "$SANDBOX/wf.py" run "$WORKFLOW" > "$SANDBOX/step.sh"

REPO="$SANDBOX/repo"          # fake repo root: cwd of the step
STUB="$SANDBOX/stub"          # crane fixtures + calls.log
STUBBIN="$SANDBOX/stubbin"    # stub crane and yq
JQBIN="$SANDBOX/jqbin"
TOOLBIN="$SANDBOX/toolbin"
mkdir -p "$REPO/scripts" "$STUB" "$STUBBIN" "$JQBIN" "$TOOLBIN"
ln -s "$REPO_ROOT/scripts/repin-chained-base.sh" "$REPO/scripts/repin-chained-base.sh"
ln -s "$REPO_ROOT/scripts/lib" "$REPO/scripts/lib"

for t in bash grep sed awk tail dirname mktemp rm cat tr perl; do
  p=$(PATH=/usr/bin:/bin type -P "$t" || type -P "$t") || { echo "ERROR: '$t' not found"; exit 1; }
  ln -s "$p" "$TOOLBIN/$t"
done
ln -s "$JQ" "$JQBIN/jq"

cat > "$STUBBIN/crane" <<'STUBEOF'
#!/usr/bin/env bash
# Stub crane (tests/test-base-drift-step.sh): replays per-call fixtures.
case "${1:-}" in digest|manifest) ;; *) echo "stub crane: unsupported call: crane $*" >&2; exit 98 ;; esac
[ "$#" -eq 2 ] || { echo "stub crane: unsupported call: crane $*" >&2; exit 98; }
printf '%s %s\n' "$1" "$2" >> "$CRANE_STUB_DIR/calls.log"
key=$(printf '%s_%s' "$1" "$2" | tr '/:@' '___')
[ -f "$CRANE_STUB_DIR/$key.rc" ] || { echo "stub crane: no fixture for crane $1 $2" >&2; exit 99; }
cat "$CRANE_STUB_DIR/$key.out"
cat "$CRANE_STUB_DIR/$key.err" >&2
exit "$(cat "$CRANE_STUB_DIR/$key.rc")"
STUBEOF
cat > "$STUBBIN/yq" <<'STUBEOF'
#!/usr/bin/env bash
# Stub yq (tests/test-base-drift-step.sh): only the drift step's image.yaml query.
if [ "$#" -ne 3 ] || [ "$1" != -o=json ] || [ "$2" != . ]; then
  echo "stub yq: unsupported call: yq $*" >&2; exit 97
fi
exec "$YQ_STUB_PYTHON" -E "$YQ_STUB_PY" yq "$3"
STUBEOF
chmod +x "$STUBBIN/crane" "$STUBBIN/yq"

DEFAULT_PATH="$STUBBIN:$JQBIN:$TOOLBIN"

UBI="registry.access.redhat.com/ubi9/ubi-minimal:9.5"
P="ghcr.io/nq-rdl/parent-ubi9:1.0"
P_REPO="${P%:*}"
OLD="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
NEW="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
# Real crane 0.21.6 error text, captured from ghcr.io/nq-rdl.
ABSENT="Error: fetching manifest $P: GET https://ghcr.io/v2/nq-rdl/parent-ubi9/manifests/1.0: MANIFEST_UNKNOWN: manifest unknown"
DENIED="Error: fetching manifest $P: GET https://ghcr.io/token?scope=repository%3Anq-rdl%2Fparent-ubi9%3Apull&service=ghcr.io: DENIED: denied"

PASS_COUNT=0
FAIL_COUNT=0
pass_case() { echo "PASS: $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail_case() { echo "FAIL: $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }

# reset_case: empty images/ tree, no fixtures, empty calls.log and GITHUB_OUTPUT.
reset_case() {
  rm -rf "$REPO/images" "$STUB"
  mkdir -p "$REPO/images/img" "$STUB"
  : > "$STUB/calls.log"
  : > "$SANDBOX/github_output"
  printf 'name: img\nplatforms:\n  - linux/amd64\n' > "$REPO/images/img/image.yaml"
}

# stub <subcommand> <ref> <rc> [<stdout>] [<stderr>]: fixture for `crane <subcommand> <ref>`.
stub() {
  local key
  key=$(printf '%s_%s' "$1" "$2" | tr '/:@' '___')
  printf '%s' "$3" > "$STUB/$key.rc"
  printf '%s' "${4:-}" > "$STUB/$key.out"
  if [ -n "${5:-}" ]; then printf '%s\n' "$5" > "$STUB/$key.err"; else : > "$STUB/$key.err"; fi
}

# index_json <os/arch>...: an OCI image index; unknown/unknown is an attestation entry.
index_json() {
  local p os arch sep="" e=""
  for p in "$@"; do
    IFS=/ read -r os arch <<<"$p"
    e+="${sep}{\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"digest\":\"$NEW\",\"size\":1"
    e+=",\"platform\":{\"os\":\"$os\",\"architecture\":\"$arch\"}"
    [ "$os/$arch" != unknown/unknown ] || e+=",\"annotations\":{\"vnd.docker.reference.type\":\"attestation-manifest\"}"
    e+="}"; sep=","
  done
  printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[%s]}' "$e"
}

# moved <tag ref> <platform>...: the tag now resolves to $NEW, an index of <platform>...
moved() {
  local ref="$1"
  shift
  stub digest "$ref" 0 "$NEW"
  stub manifest "${ref%:*}@$NEW" 0 "$(index_json "$@")"
}

# Containerfile fixtures (written to images/img/Containerfile).
# shellcheck disable=SC2016  # literal ${BASE_CONTAINER}: Containerfile syntax
direct_cf() { printf 'FROM %s@%s\nRUN true\n' "$UBI" "$1" > "$REPO/images/img/Containerfile"; }
# shellcheck disable=SC2016  # literal ${BASE_CONTAINER}: Containerfile syntax
chained_cf() {
  printf '# syntax=docker/dockerfile:1.7\nARG BASE_CONTAINER=%s@%s\n# hadolint ignore=DL3026\nFROM ${BASE_CONTAINER} AS deps\n# hadolint ignore=DL3026\nFROM ${BASE_CONTAINER}\nCOPY --from=deps /x /x\n' \
    "$P" "$1" > "$REPO/images/img/Containerfile"
}
# shellcheck disable=SC2016  # literal ${BASE_CONTAINER}: Containerfile syntax
both_cf() {
  printf 'ARG BASE_CONTAINER=%s@%s\nFROM %s@%s AS tools\nFROM ${BASE_CONTAINER}\nCOPY --from=tools /x /x\n' \
    "$P" "$1" "$UBI" "$2" > "$REPO/images/img/Containerfile"
}

# run_step: run the extracted step for IMAGE=img from the sandbox repo root, as Actions would.
# Sets OUTPUT (stdout+stderr), RC and CHANGED (the step's changed= output, "" when none).
run_step() {
  local rc=0
  OUTPUT=$(cd "$REPO" && PATH="$DEFAULT_PATH" IMAGE=img GITHUB_OUTPUT="$SANDBOX/github_output" \
             CRANE_STUB_DIR="$STUB" YQ_STUB_PYTHON="$PYTHON" YQ_STUB_PY="$SANDBOX/wf.py" \
             "$BASH" --noprofile --norc -eo pipefail "$SANDBOX/step.sh" </dev/null 2>&1) || rc=$?
  RC=$rc
  CHANGED=$(sed -n 's/^changed=//p' "$SANDBOX/github_output")
}

# show_output: the step's output, indented, with '::' broken so a captured ::error:: line does
# not become a real workflow annotation.
show_output() { printf '%s\n' "$OUTPUT" | sed 's/::/: :/g; s/^/    | /'; }

# expect <label> <exit code> <changed output ("" = none)> [<ERE the output must match>...]
expect() {
  local label="$1" want_rc="$2" want_changed="$3" re ok=1
  shift 3
  if [ "$RC" -ne "$want_rc" ]; then fail_case "$label: expected exit $want_rc, got $RC"; ok=0; fi
  if [ "$CHANGED" != "$want_changed" ]; then
    fail_case "$label: expected changed=[$want_changed], got changed=[$CHANGED]"; ok=0
  fi
  for re in "$@"; do
    if ! grep -qE -- "$re" <<<"$OUTPUT"; then fail_case "$label: output lacks /$re/"; ok=0; fi
  done
  if [ "$ok" -eq 1 ]; then pass_case "$label"; else show_output; fi
}

# cf_has <label> <fixed string>...: the Containerfile contains each string.
cf_has() {
  local label="$1" s
  shift
  for s in "$@"; do
    if ! grep -qF -- "$s" "$REPO/images/img/Containerfile"; then
      fail_case "$label: Containerfile lacks [$s]:"; sed 's/^/    | /' "$REPO/images/img/Containerfile"; return
    fi
  done
  pass_case "$label"
}

# cf_same <label> <original content>: the Containerfile is byte-identical.
cf_same() {
  if [ "$(cat "$REPO/images/img/Containerfile")" = "$2" ]; then
    pass_case "$1"
  else
    fail_case "$1: Containerfile modified:"; sed 's/^/    | /' "$REPO/images/img/Containerfile"
  fi
}

# no_manifest_call <label>: the run fetched no manifest.
no_manifest_call() {
  if grep -q '^manifest ' "$STUB/calls.log"; then
    fail_case "$1: unexpected manifest call(s): $(grep '^manifest ' "$STUB/calls.log" | tr '\n' ' ')"
  else
    pass_case "$1"
  fi
}

# ---------------------------------------------------------------------------
echo "=== direct FROM digest pins (existing behaviour) ==="
reset_case
direct_cf "$OLD"
moved "$UBI" linux/amd64 unknown/unknown
run_step
expect "(1) direct FROM drift: exit 0, changed=1" 0 1 "drift: $UBI $OLD -> $NEW"
cf_has "(1) direct FROM drift: FROM rewritten" "FROM $UBI@$NEW"

reset_case
direct_cf "$OLD"
stub digest "$UBI" 0 "$OLD"
run_step
expect "(2) direct FROM current: exit 0, changed=0" 0 0
no_manifest_call "(2) direct FROM current: no manifest call"

reset_case
direct_cf "$OLD"
orig=$(cat "$REPO/images/img/Containerfile")
moved "$UBI" linux/arm64 unknown/unknown
run_step
expect "(9) direct FROM new digest misses linux/amd64: exit 0, no changed output (image skipped)" 0 "" \
  "::error::$UBI@$NEW missing platform\(s\) linux/amd64 .*skipping img"
cf_same "(9) direct FROM platform miss: file untouched" "$orig"

reset_case
printf 'FROM %s\nRUN true\n' "$UBI" > "$REPO/images/img/Containerfile"
run_step
expect "(10) tag-only FROM, no chained ARG: exit 0, changed=0" 0 0
if [ -s "$STUB/calls.log" ]; then
  fail_case "(10) no registry call expected, got: $(tr '\n' ' ' < "$STUB/calls.log")"
else
  pass_case "(10) no registry call"
fi

# ---------------------------------------------------------------------------
echo ""
echo "=== image.yaml platforms: one YAML value is one platform (yq -o=json + platforms_from_json) ==="
# The FROM pin drifted to an index with every platform the value's lines or entries name, so a
# step that splits the value into lines, takes a mapping's values as items, or misses yq's
# failure bumps it (exit 0, changed=1). It must fail before any registry call instead.
# <label>~<image.yaml; printf %b>~<ERE the output must match> ('~': the YAML has '|')
while IFS='~' read -r label body want; do
  reset_case
  printf '%b' "$body" > "$REPO/images/img/image.yaml"
  direct_cf "$OLD"
  orig=$(cat "$REPO/images/img/Containerfile")
  moved "$UBI" linux/amd64 linux/arm64 unknown/unknown
  run_step
  expect "$label: step fails, no changed output" 1 "" "$want"
  cf_same "$label: file untouched" "$orig"
  if [ -s "$STUB/calls.log" ]; then
    fail_case "$label: registry called: $(tr '\n' ' ' < "$STUB/calls.log")"
  else
    pass_case "$label: no registry call"
  fi
done <<'TABLE'
(11) literal block scalar item over two lines~name: img\nplatforms:\n  - |-\n    linux/amd64\n    linux/arm64\n~^::error::images/img/image\.yaml has an invalid platforms item at platforms\[0\]: "linux/amd64\\nlinux/arm64" contains a line break
(12) platforms a mapping (its values are not items)~name: img\nplatforms:\n  a: linux/amd64\n  b: linux/arm64\n~^::error::images/img/image\.yaml has an invalid platforms value: \{"a":"linux/amd64","b":"linux/arm64"\} is not a list
(13) an image.yaml yq cannot read~name: img\nplatforms: [linux/amd64\n~^::error::yq cannot read images/img/image\.yaml$
TABLE

# ---------------------------------------------------------------------------
echo ""
echo "=== chained ARG BASE_CONTAINER pins (scripts/repin-chained-base.sh) ==="
reset_case
chained_cf "$OLD"
moved "$P" linux/amd64 unknown/unknown
run_step
expect "(3) chained drift: exit 0, changed=1" 0 1 "REPIN: images/img/Containerfile .*$OLD -> $NEW"
cf_has "(3) chained drift: ARG rewritten" "ARG BASE_CONTAINER=$P@$NEW"
if [ "$(grep -c "^manifest $P_REPO@$NEW\$" "$STUB/calls.log")" -eq 1 ]; then
  pass_case "(3) chained drift: new digest's manifest fetched once, as repo@digest"
else
  fail_case "(3) chained drift: expected one 'manifest $P_REPO@$NEW' call, got: $(tr '\n' ' ' < "$STUB/calls.log")"
fi

reset_case
chained_cf "$OLD"
orig=$(cat "$REPO/images/img/Containerfile")
stub digest "$P" 0 "$OLD"
run_step
expect "(4) chained current: exit 0, changed=0" 0 0
cf_same "(4) chained current: file untouched" "$orig"
no_manifest_call "(4) chained current: no manifest call"

reset_case
chained_cf "$OLD"
orig=$(cat "$REPO/images/img/Containerfile")
stub digest "$P" 1 "" "$ABSENT"
run_step
expect "(5) chained parent unpublished: bootstrap SKIP, exit 0, changed=0" 0 0 "^SKIP: .*not published yet \(bootstrap\)"
cf_same "(5) chained parent unpublished: file untouched" "$orig"

reset_case
chained_cf "$OLD"
orig=$(cat "$REPO/images/img/Containerfile")
moved "$P" linux/arm64 unknown/unknown
run_step
expect "(6) chained new digest misses linux/amd64: step fails, no changed output" 1 "" \
  "^ERROR: images/img/Containerfile .*$P_REPO@$NEW missing linux/amd64" \
  "::error::chained BASE_CONTAINER reconcile failed for img"
cf_same "(6) chained platform miss: file untouched" "$orig"

reset_case
chained_cf "$OLD"
orig=$(cat "$REPO/images/img/Containerfile")
stub digest "$P" 1 "" "$DENIED"
run_step
expect "(7) chained parent DENIED: step fails, no changed output" 1 "" \
  "^ERROR: images/img/Containerfile .*DENIED" "::error::chained BASE_CONTAINER reconcile failed for img"
cf_same "(7) chained DENIED: file untouched" "$orig"

reset_case
both_cf "$OLD" "$OLD"
moved "$UBI" linux/amd64 unknown/unknown
moved "$P" linux/amd64 unknown/unknown
run_step
expect "(8) direct FROM and chained ARG both drift: exit 0, changed=1" 0 1
cf_has "(8) both drift: FROM and ARG rewritten" "FROM $UBI@$NEW AS tools" "ARG BASE_CONTAINER=$P@$NEW"

# ---------------------------------------------------------------------------
echo ""
echo "=== static: GHCR auth for the chained reconcile; PR step unchanged ==="
FACTS=$("$PYTHON" -E "$SANDBOX/wf.py" facts "$WORKFLOW")
fact() { sed -n "s/^$1=//p" <<<"$FACTS"; }
if [ "$(fact perms_drift)" = "contents=read,packages=read" ]; then
  pass_case "(s1) drift job token: contents: read + packages: read (GHCR parents), no write scope"
else
  fail_case "(s1) drift job token is [$(fact perms_drift)], want [contents=read,packages=read]"
fi
if [ "$(fact perms_discover)" = "contents=read" ]; then
  pass_case "(s1b) discover job token: contents: read only"
else
  fail_case "(s1b) discover job token is [$(fact perms_discover)], want [contents=read] (it only lists images/)"
fi
sc=$(fact setup_crane); li=$(fact login); dr=$(fact drift)
# shellcheck disable=SC2016  # a literal workflow expression
if [ "$sc" -ge 0 ] && [ "$li" -gt "$sc" ] && [ "$dr" -gt "$li" ] \
   && [ "$(fact login_token)" = '${{ secrets.GITHUB_TOKEN }}' ] && [ "$(fact login_stdin)" = True ]; then
  pass_case "(s2) 'crane auth login ghcr.io --password-stdin' with GITHUB_TOKEN runs after setup-crane, before the drift step"
else
  fail_case "(s2) GHCR login step: setup-crane=$sc login=$li drift=$dr token=[$(fact login_token)] stdin=[$(fact login_stdin)]"
fi
if [ "$(fact pr_if)" = "steps.drift.outputs.changed == '1'" ] && [ "$(fact pr_add)" = True ]; then
  pass_case "(s3) PR step runs on changed == '1' and commits images/\${IMAGE}/Containerfile"
else
  fail_case "(s3) PR step: if=[$(fact pr_if)] adds Containerfile=[$(fact pr_add)]"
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
