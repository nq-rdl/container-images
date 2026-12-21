#!/usr/bin/env bash
# Offline, hermetic test for the "Open or update bump PR" step of .github/workflows/base-drift.yml:
# the step that pushes the base-drift/<image> branch and opens its PR once the drift step has
# rewritten a Containerfile.
#
# The step's `run:` script is extracted from the workflow with python3 + PyYAML (never copied, so
# this tests what CI runs) and executed the way Actions runs it (bash --noprofile --norc -eo
# pipefail) in a shallow clone of a local bare repo that stands in for origin. No network.
#
#   * Stub gh: logs its arguments to gh.log; `gh pr list` prints the number in open-pr (if that
#     file exists), `gh pr create` succeeds, anything else exits 96.
#   * git wrapper (ahead of the real git on PATH): RACE_SHA=<sha> makes `git push` first move the
#     bump branch on origin to <sha>, simulating someone pushing between the step's fetch and its
#     push; FAIL_LS_REMOTE=1 makes `git ls-remote` exit 128 (a failed lookup, not "absent").
#
# Cases (image demo-ubi9; base main unless stated):
#   (1) no bump branch, no PR -> branch created with one commit on main touching only the
#       Containerfile; PR opened against main with the skip-changelog label
#   (2) branch already has this Containerfile plus a human "Update branch" merge, PR open ->
#       branch not pushed (merge survives), no PR created
#   (3) branch already has this Containerfile, no open PR -> branch not pushed, PR opened
#   (4) branch has an older bump (different digest), PR open -> branch re-cut from main with the
#       new digest, no second PR
#   (5) main changed the Containerfile after the run checked it out -> skip: exit 0, no push,
#       no gh call. (5b) main changed another file only -> the bump is still pushed
#   (6) someone pushes to the branch between fetch and push -> push rejected, step fails, their
#       commit kept. (6b) same when the branch did not exist at fetch time
#   (7) base feature/x -> branch base-drift-test/feature/x/demo-ubi9, PR against feature/x, the
#       base-drift/demo-ubi9 branch into main untouched
#   (8) ls-remote fails -> step fails, nothing pushed
#   (s1)-(s4) static: GITHUB_TOKEN never gets a write scope; a per-ref concurrency group that does
#       not cancel; the App token step is SHA-pinned, gated on changed == '1' and scoped to
#       contents + pull-requests write; only the PR step uses that token, and no checkout gets it.
# Not covered: the App authentication itself (origin here is a local repo, so the step's http
# extraheader override is inert); a workflow_dispatch run on GitHub exercises that.
# TDD: written with the change it tests. Against the previous workflow (GITHUB_TOKEN, an
# unconditional `git push -f`, PRs always into main, no label) 26 of 48 checks failed: (1)'s
# label; (2), (3) and (5)'s no-push checks; all of (6), (6b) and (8); (7) bar its exit code; and
# every static check except "no job grants the token a write scope" and "no checkout is given a
# token". (4) and (5b), which expect a push, passed.
#
# Needs python3 with PyYAML (pixi's env has it; CI: python3 -m pip install --user pyyaml==6.0.3)
# and git.
#
# Usage:
#   bash tests/test-base-drift-pr.sh       (pixi run test-base-drift-pr)
#   WORKFLOW=/tmp/copy/base-drift.yml bash tests/test-base-drift-pr.sh   (mutation testing)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW="${WORKFLOW:-$REPO_ROOT/.github/workflows/base-drift.yml}"
[ -f "$WORKFLOW" ] || { echo "ERROR: workflow not found: $WORKFLOW"; exit 1; }
WORKFLOW="$(cd "$(dirname "$WORKFLOW")" && pwd)/$(basename "$WORKFLOW")"
PYTHON=$(type -P python3) || { echo "ERROR: python3 not on PATH"; exit 1; }
REAL_GIT=$(type -P git) || { echo "ERROR: git not on PATH"; exit 1; }

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

# PyYAML is imported from a script file in the sandbox (sys.path[0] is then the sandbox, which
# holds only files written here). -E ignores PYTHON* variables; not -I, which would also hide a
# `pip install --user` PyYAML (how CI installs it).
cat > "$SANDBOX/wf.py" <<'PYEOF'
import json, sys
try:
    import yaml
except ImportError:
    sys.exit("ERROR: python3 cannot import yaml: run via pixi, or python3 -m pip install --user pyyaml==6.0.3")

mode, path = sys.argv[1], sys.argv[2]
with open(path) as f:
    wf = yaml.safe_load(f)
steps = wf["jobs"]["drift"]["steps"]
if mode == "script":
    matches = [s for s in steps if s.get("name") == "Open or update bump PR"]
    if len(matches) != 1:
        sys.exit("ERROR: expected exactly one 'Open or update bump PR' step in the drift job")
    sys.stdout.write(matches[0]["run"])
elif mode == "json":
    # The whole workflow as JSON, for the static checks (`on:` loads as the key True).
    json.dump(wf, sys.stdout, default=str)
PYEOF
"$PYTHON" -E "$SANDBOX/wf.py" script "$WORKFLOW" > "$SANDBOX/step.sh"
"$PYTHON" -E "$SANDBOX/wf.py" json "$WORKFLOW" > "$SANDBOX/wf.json"

mkdir -p "$SANDBOX/bin" "$SANDBOX/home"
cat > "$SANDBOX/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_STUB_DIR/gh.log"
case "${1:-} ${2:-}" in
  "pr list")   if [ -f "$GH_STUB_DIR/open-pr" ]; then cat "$GH_STUB_DIR/open-pr"; fi ;;
  "pr create") ;;
  *)           exit 96 ;;
esac
EOF
cat > "$SANDBOX/bin/git" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = ls-remote ] && [ -n "${FAIL_LS_REMOTE:-}" ]; then
  echo "fatal: unable to access origin (stub)" >&2; exit 128
fi
if [ "${1:-}" = push ] && [ -n "${RACE_SHA:-}" ]; then
  "$REAL_GIT" --git-dir="$ORIGIN" update-ref "refs/heads/$RACE_BRANCH" "$RACE_SHA"
fi
exec "$REAL_GIT" "$@"
EOF
chmod +x "$SANDBOX/bin/gh" "$SANDBOX/bin/git"

# Hermetic git: no user/system config, fixed identity for the commits this test makes itself.
export HOME="$SANDBOX/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
g() { "$REAL_GIT" "$@"; }

IMAGE=demo-ubi9
CF="images/${IMAGE}/Containerfile"
OLD=sha256:1111111111111111111111111111111111111111111111111111111111111111
MID=sha256:2222222222222222222222222222222222222222222222222222222222222222
NEW=sha256:3333333333333333333333333333333333333333333333333333333333333333
containerfile() { printf 'FROM registry.example/ubi9/ubi:9.8@%s\nRUN true\n' "$1"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; printf '%s\n' "${OUT:-}" | tail -n 15 | sed 's/^/       | /'; }
check() { local desc=$1; shift; if "$@"; then ok "$desc"; else bad "$desc"; fi; }

# A fresh origin with main = one commit pinning $OLD. Sets ORIGIN, SEED (a full clone to make
# more origin commits from) and MAIN_SHA.
new_origin() {
  CASE_DIR=$(mktemp -d "$SANDBOX/case.XXXX")
  ORIGIN="$CASE_DIR/origin.git"
  SEED="$CASE_DIR/seed"
  g init -q --bare -b main "$ORIGIN"
  g init -q -b main "$SEED"
  mkdir -p "$SEED/images/${IMAGE}"
  containerfile "$OLD" > "$SEED/$CF"
  echo "readme" > "$SEED/README.md"
  g -C "$SEED" add -A && g -C "$SEED" commit -q -m "seed"
  g -C "$SEED" remote add origin "file://$ORIGIN"
  g -C "$SEED" push -q origin main
  MAIN_SHA=$(g -C "$SEED" rev-parse HEAD)
  : > "$CASE_DIR/gh.log"
}

# Make branch $1 on origin: one commit on main whose Containerfile pins $2.
seed_branch() {
  g -C "$SEED" checkout -q -B "$1" main
  containerfile "$2" > "$SEED/$CF"
  g -C "$SEED" commit -q -am "bump $1"
  g -C "$SEED" push -q -f origin "HEAD:refs/heads/$1"
  g -C "$SEED" checkout -q main
}

remote_sha() { g --git-dir="$ORIGIN" rev-parse -q --verify "refs/heads/$1" || true; }

# Check out $BASE the way the drift job does (shallow), apply the drift step's rewrite to $NEW,
# then run the PR step. Sets RC and OUT.
run_step() {
  local base=${1:-main}
  WORK="$CASE_DIR/work"
  rm -rf "$WORK"
  g clone -q --depth=1 --branch "$base" "file://$ORIGIN" "$WORK"
  containerfile "$NEW" > "$WORK/$CF"
  if [ -n "${BEFORE_STEP:-}" ]; then "$BEFORE_STEP"; fi
  RC=0
  OUT=$(cd "$WORK" && env -i \
          PATH="$SANDBOX/bin:/usr/bin:/bin" HOME="$HOME" \
          GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
          REAL_GIT="$REAL_GIT" ORIGIN="$ORIGIN" GH_STUB_DIR="$CASE_DIR" \
          RACE_SHA="${RACE_SHA:-}" RACE_BRANCH="${RACE_BRANCH:-}" FAIL_LS_REMOTE="${FAIL_LS_REMOTE:-}" \
          IMAGE="$IMAGE" BASE="$base" GH_TOKEN=dummy-token GH_REPO=example/repo \
          GITHUB_SERVER_URL=https://github.example \
          bash --noprofile --norc -eo pipefail "$SANDBOX/step.sh" 2>&1) || RC=$?
}

gh_created() { grep -q '^pr create' "$CASE_DIR/gh.log"; }
gh_create_has() { grep '^pr create' "$CASE_DIR/gh.log" | grep -qF -- "$1"; }
cf_on() { g --git-dir="$ORIGIN" show "$1:$CF"; }

echo "(1) no bump branch, no PR"
new_origin
run_step
B=base-drift/${IMAGE}
check "step exits 0" [ "$RC" -eq 0 ]
check "bump branch created" [ -n "$(remote_sha "$B")" ]
check "branch Containerfile pins the new digest" grep -qF "$NEW" <(cf_on "$B")
check "branch is one commit on main" [ "$(g --git-dir="$ORIGIN" rev-parse "$B^")" = "$MAIN_SHA" ]
check "commit touches only the Containerfile" [ "$(g --git-dir="$ORIGIN" diff --name-only "$B^" "$B")" = "$CF" ]
check "PR opened against main" gh_create_has "--base main"
check "PR head is the bump branch" gh_create_has "--head $B"
check "PR labelled skip-changelog" gh_create_has "--label skip-changelog"

echo "(2) branch already current (with a human 'Update branch' merge), PR open"
new_origin
seed_branch "$B" "$NEW"
# main moves on (an unrelated file), then a human merges main into the bump branch.
echo "more" >> "$SEED/README.md"; g -C "$SEED" commit -q -am "unrelated"; g -C "$SEED" push -q origin main
g -C "$SEED" checkout -q "$B"
g -C "$SEED" merge -q --no-edit main; g -C "$SEED" push -q origin "HEAD:refs/heads/$B"; g -C "$SEED" checkout -q main
before=$(remote_sha "$B")
echo 42 > "$CASE_DIR/open-pr"
run_step
check "step exits 0" [ "$RC" -eq 0 ]
check "branch not re-pushed (merge commit kept)" [ "$(remote_sha "$B")" = "$before" ]
check "no PR created" eval '! gh_created'
check "says it is not re-pushing" grep -q "not re-pushing" <<<"$OUT"

echo "(3) branch already current, no open PR"
new_origin
seed_branch "$B" "$NEW"
before=$(remote_sha "$B")
run_step
check "step exits 0" [ "$RC" -eq 0 ]
check "branch not re-pushed" [ "$(remote_sha "$B")" = "$before" ]
check "PR opened from the existing branch" gh_create_has "--head $B"

echo "(4) branch has an older bump, PR open"
new_origin
seed_branch "$B" "$MID"
before=$(remote_sha "$B")
echo 42 > "$CASE_DIR/open-pr"
run_step
check "step exits 0" [ "$RC" -eq 0 ]
check "branch re-pushed" [ "$(remote_sha "$B")" != "$before" ]
check "branch now pins the new digest" grep -qF "$NEW" <(cf_on "$B")
check "branch re-cut from main" [ "$(g --git-dir="$ORIGIN" rev-parse "$B^")" = "$MAIN_SHA" ]
check "no second PR" eval '! gh_created'

echo "(5) main changed the Containerfile after checkout (bump merged mid-run)"
new_origin
merge_bump_on_main() { containerfile "$NEW" > "$SEED/$CF"; g -C "$SEED" commit -q -am "bump merged"; g -C "$SEED" push -q origin main; }
BEFORE_STEP=merge_bump_on_main run_step
check "step exits 0" [ "$RC" -eq 0 ]
check "no bump branch pushed" [ -z "$(remote_sha "$B")" ]
check "gh never called" [ ! -s "$CASE_DIR/gh.log" ]
check "notice says it skipped" grep -q "skipping ${IMAGE}" <<<"$OUT"

echo "(5b) main changed another file after checkout"
new_origin
touch_readme_on_main() { echo "more" >> "$SEED/README.md"; g -C "$SEED" commit -q -am "unrelated"; g -C "$SEED" push -q origin main; }
BEFORE_STEP=touch_readme_on_main run_step
check "step exits 0" [ "$RC" -eq 0 ]
check "bump branch still pushed" [ -n "$(remote_sha "$B")" ]

echo "(6) someone pushes to the branch between fetch and push"
new_origin
seed_branch "$B" "$MID"
seed_branch someone "$MID"
theirs=$(remote_sha someone)
RACE_SHA=$theirs RACE_BRANCH=$B run_step
check "step fails" [ "$RC" -ne 0 ]
check "their commit kept" [ "$(remote_sha "$B")" = "$theirs" ]
check "no PR created" eval '! gh_created'

echo "(6b) branch created by someone else between ls-remote and push"
new_origin
seed_branch someone "$MID"
theirs=$(remote_sha someone)
RACE_SHA=$theirs RACE_BRANCH=$B run_step
check "step fails" [ "$RC" -ne 0 ]
check "their branch kept" [ "$(remote_sha "$B")" = "$theirs" ]

echo "(7) run on another branch (feature/x)"
new_origin
seed_branch "$B" "$MID"
prod=$(remote_sha "$B")
g -C "$SEED" checkout -q -b feature/x; echo "feature" >> "$SEED/README.md"; g -C "$SEED" commit -q -am "feature"
g -C "$SEED" push -q origin feature/x; FEATURE_SHA=$(g -C "$SEED" rev-parse HEAD); g -C "$SEED" checkout -q main
run_step feature/x
T=base-drift-test/feature/x/${IMAGE}
check "step exits 0" [ "$RC" -eq 0 ]
check "test-prefixed branch created" [ -n "$(remote_sha "$T")" ]
check "it is one commit on feature/x" [ "$(g --git-dir="$ORIGIN" rev-parse -q --verify "$T^" || true)" = "$FEATURE_SHA" ]
check "PR opened against feature/x" gh_create_has "--base feature/x"
check "base-drift/${IMAGE} untouched" [ "$(remote_sha "$B")" = "$prod" ]

echo "(8) ls-remote fails"
new_origin
FAIL_LS_REMOTE=1 run_step
check "step fails" [ "$RC" -ne 0 ]
check "nothing pushed" [ -z "$(remote_sha "$B")" ]
check "error names the failed lookup" grep -q "ls-remote for ${B} failed" <<<"$OUT"

echo "(s) static checks"
J="$SANDBOX/wf.json"
# Evaluates a Python expression over the workflow (as `wf`); a missing key prints an error marker
# (so the check fails) instead of a traceback.
jqp() {
  "$PYTHON" -E -c '
import json, sys
wf = json.load(open(sys.argv[1]))
try:
    print(eval(sys.argv[2]))
except Exception as e:
    print("<error: %s: %s>" % (type(e).__name__, e))' "$J" "$1"
}
check "(s1) workflow token is contents: read only" \
  [ "$(jqp 'wf.get("permissions")')" = "{'contents': 'read'}" ]
# A job may add read scopes (e.g. packages: read for a GHCR login), never a write.
check "(s1) no job grants the token a write scope" \
  [ "$(jqp '[n for n, j in wf["jobs"].items() if "permissions" in j and (j["permissions"] == "write-all" or "write" in dict(j["permissions"] or {}).values())]')" = "[]" ]
check "(s2) per-ref concurrency group, not cancelling" \
  [ "$(jqp '(wf["concurrency"]["group"], wf["concurrency"]["cancel-in-progress"])')" = "('base-drift-\${{ github.ref }}', False)" ]
STEPS='wf["jobs"]["drift"]["steps"]'
TOK="[s for s in $STEPS if s.get('id') == 'app-token']"
check "(s3) app token step is SHA-pinned create-github-app-token" \
  grep -qE "^actions/create-github-app-token@[0-9a-f]{40}$" <<<"$(jqp "${TOK}[0]['uses'] if len($TOK) == 1 else ''")"
check "(s3) app token minted only for a drifted image" \
  [ "$(jqp "${TOK}[0].get('if') if $TOK else ''")" = "steps.drift.outputs.changed == '1'" ]
check "(s3) app token scoped to contents + pull-requests write" \
  [ "$(jqp "sorted((k, v) for k, v in ${TOK}[0]['with'].items() if k.startswith('permission-')) if $TOK else ''")" = "[('permission-contents', 'write'), ('permission-pull-requests', 'write')]" ]
check "(s3) only the PR step uses the app token" \
  [ "$(jqp "[s.get('name') for s in $STEPS if 'steps.app-token' in json.dumps(s)]")" = "['Open or update bump PR']" ]
check "(s4) PR step's GH_TOKEN is the app token" \
  [ "$(jqp "[s for s in $STEPS if s.get('name') == 'Open or update bump PR'][0]['env']['GH_TOKEN']")" = "\${{ steps.app-token.outputs.token }}" ]
check "(s4) no checkout is given a token" \
  [ "$(jqp "[s for j in wf['jobs'].values() for s in j['steps'] if s.get('uses', '').startswith('actions/checkout') and 'token' in s.get('with', {})]")" = "[]" ]

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
