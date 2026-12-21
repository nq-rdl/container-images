#!/usr/bin/env bash
# Offline, hermetic test suite for the GHCR cleanup: scripts/ghcr-purge.sh (I/O orchestrator),
# scripts/ghcr-cleanup-select.jq (pure reachability selector) and the strict manifest reader
# both use, scripts/ghcr-cleanup-manifest.jq.
#
# Each case runs the REAL script from a temporary sandbox repo (its own images/ tree and
# docker-bake.hcl) with a stub `gh` and a stub `crane` first on PATH. The stubs serve fixture
# package graphs from $SANDBOX/fixtures and log every call; the gh stub records DELETEs, and the
# crane stub then answers MANIFEST_UNKNOWN for deleted digests, like the registry would. No
# network, no real gh/crane, no credentials. Needs bash and jq only (CI: ubuntu-latest jq 1.7).
#
# Fixture digests are sha256:<id zero-padded to 64 digits>, so version id 108 is ...0108.
# multi-ubi9 (multi-arch, buildx-style attestations), now = 2026-12-21, min-age 30 days:
#   KEEP  101 index tagged latest,1.0 -> 102 amd64, 103 arm64, 104 attestation (subject 102)
#   KEEP  105 index with registry tag 0.9 only (absent from the API tags and image.yaml) -> 106, 107
#   DEL   108 old untagged index (tag moved on) -> 109, 110, 111 attestation (subject 109)
#   KEEP  112 old untagged index pinned by images/chain-ubi9/Containerfile -> 113
#   DEL   114 old orphan manifest (a lookalike pin of multi-ubi9-extra must not protect it)
#   KEEP  115 young untagged manifest; 116 young index -> its OLD child 117
#   DEL   118 old orphan index -> 119 (and live 102, which stays)
#   KEEP  120 untagged manifest whose .subject is live 103 (referrer)
#   KEEP  121 old created_at but recent updated_at
# With --keep-superseded 1 (the default) the newest orphan root, 108, and its graph are kept.
# single-ubi9: KEEP 201 tagged single-arch manifest, 203 pinned in docker-bake.hcl; DEL 202.
# single (the -ubiN alias): KEEP 301 tagged; DEL 302. broken-ubi9: the tagged index cannot be
# fetched (UNAUTHORIZED) -> abort. race-ubi9: registry tag `new` points outside the listing ->
# abort. fhir-jit has a fixture but no images/ dir: it must never be requested.
#
# TDD: written before the rewrite. Against the previous script (skopeo, API tags as the only
# roots, flags ignored) 82 of 102 checks failed; the 20 that passed are met by a no-op run
# (exit 0, no DELETE, the shared allowlist rule). Given a stub skopeo it deleted registry-only-tagged 105-107, pinned
# 112/113 and 203, young 115-117 and 121, and referrer 120. Mutation evidence (temp copies, not
# committed): removing any retention root, the child or referrer closure, the depth ordering,
# the race / unfetchable / dangling / max-delete aborts, the unparseable-timestamp rule,
# keep-superseded, the tag re-check, the failed-parent skip, the busy re-check, the post-apply
# verify, the pin-regex boundary, the 404 skip or the name/directory check fails a case.
# (p) was added red: when grep could not read a pin file the script planned without pins and
# deleted pinned 112/113 (exit 0); it now aborts the package. (c)'s plan-snapshot check was
# added red too: the plan file got `applied` only after the last package had been applied.
# (q) pins the non-404 listing errors (403, 500): treating every listing error as a 404 SKIP
# (exit 0) passed every other case; it fails 8 checks of (q). Likewise (f) now covers all five
# busy statuses and (l2) a verify failure on a repo-pinned root and on its child: querying only
# queued/in_progress, or verifying only tagged roots, used to pass. (r) was added red: a repo
# pin missing from the versions listing was only a note, even while the registry still served
# it (or answered UNAUTHORIZED), and the package's unprotected versions were deleted. (s) was
# added red: a run SIGTERMed while rewriting the plan left it half-written (invalid JSON).
# (o9) was added red: an old untagged version with one unreadable timestamp was aged by the
# other one and deleted (10 of its 11 checks failed); it is now kept as young.
# (o10) was added red: a young or tagged referrer kept, but its old subject index (and that
# index's children) were deleted when another orphan held the superseded slot, and a kept
# referrer with an unlisted subject did not abort: all 5 checks failed.
# (l3)-(l5) were added red: the post-apply verify walked only the planning-time tagged and
# pinned digests, so a tag moved after the pre-delete check to a new index that reuses deleted
# child 109, a tag removed after that check, or a tag listing that failed all passed the verify
# (exit 0): 12 checks failed. Verify now lists and resolves the tags again. (l7) was added red
# against a verify that walked index children only: a tag moved to a referrer of deleted index
# 108 passed the verify (exit 0); 4 of its 5 checks failed. The walk follows .subject too.
# (l6) was added red: after multi-ubi9 failed its verify, single and single-ubi9 were still
# applied (302 and 202 deleted); 6 checks failed.
# (l8), (l9), (j2) and (j3) were added red (review 5002048769): jq reads on the delete path
# went unchecked. Verify read each manifest through `< <(jq ... 2> /dev/null)`, so a body that
# was not JSON, a JSON array or null, or empty ended the walk there and the verify passed (an
# empty child digest crashed the script mid-verify instead). Verify's tag comparison and root
# reads, the pre-delete tag comparison (two failed `$(jq ...)` compared equal), the delete list
# and the jq that adds each registry tag to the map failed open the same way: all 35 new checks
# failed, and in (j3) 105 (kept only by registry tag 0.9) was deleted with its children.
# (l8)'s descriptor cases (manifests a string, a child that is a bare string or has no or a null
# digest, a subject that is a string or has no digest) were added red later: the first strict
# filter skipped those references, and all 24 of their checks failed (verify ok, 302 and 202
# deleted). (u4)'s one-off head errors pin "this package and every later one": with STOP made
# local to the failing package, 5 of their checks fail (202 deleted after the one-off error).
# (w)'s default-branch checks were added red: the checkout had no ref: (a manual run read the
# pins of whatever branch it was started from) and APPLY did not look at github.ref.
# (t) and (o11) were added red (review 5003343089): planning accepted any manifest body jq
# could see as an object, with one map entry per JSON document (the last one won), and the
# selector skipped references it could not read as descriptors. A tagged index 101 whose body
# is two JSON objects (the second listing fewer children), whose manifests is a string or
# whose child has no digest was planned ok and applied: 103 and its referrer 120 (or 102-104
# and 120) were deleted, and only the post-delete verify noticed (exit 1). A referrer 120
# whose subject is a string was deleted as an orphan, exit 0. 16 of (t)'s 20 checks and all 5
# of (o11)'s abort checks failed. Planning and the selector now read manifests as verify does
# (scripts/ghcr-cleanup-manifest.jq) and abort the package before any DELETE.
# (o12) and the "ends in a newline" cases of (t), (o11) and (l8) were added red: the digest
# checks ended in `$`, which in jq's regex (Oniguruma, jq 1.6 to 1.8) also matches before a
# final newline, so "sha256:<64 hex>\n" passed as a digest. Old referrer 120 whose subject
# digest ends in "\n" was then planned as an orphan and deleted, exit 0. A tagged index child
# that ends in "\n" aborted only as "not in the versions listing" (it is listed), verify
# reported an empty digest instead of the manifest, a version name that ends in "\n" was
# planned (ok, 1 deletion), and a tag target or repo pin that ends in "\n" aborted as unlisted.
# 12 of the 19 new checks failed on jq 1.6, 1.7 and 1.8.1. A digest is now matched with \A and
# \z (is_digest in ghcr-cleanup-manifest.jq), and the selector aborts on a malformed repo pin
# instead of skipping it.
# (u) was added red (review 5002048819): the repo pins were read once, from the checkout, and
# nothing looked at the default branch again, so a merge that changed a pin file during the run
# did not stop the deletions: with the head moved and a pin file changed, renamed away or
# possibly changed (diverged, 300 files), or with the head or compare API failing, the old
# script deleted all 9 planned versions and exited 0. 34 checks failed, two of them (g2)'s:
# the default branch's head is now read right before the busy guard's five status queries.
# (y8) was added red: the lock failed (exit 1) on the HTTP 404 that GitHub answers for the runs
# of a workflow it has not registered yet, which ghcr-cleanup.yml is until it reaches the default
# branch, so every build of this branch would have failed its wait step (8 checks failed; (y7)'s
# two "not a workflow file of this checkout" cases failed too). Mutation evidence: treating any
# 404 as "none" without the workflow list, a first page of that list (or an empty list) as the
# complete list, or dropping the local workflow-file check each fail a check of (y7)/(y8).
# (y9) was added red (review 5003343308): wait's 90-minute limit summed only its sleeps, so
# time spent in Actions API calls did not count and no call was bounded. With 20 s calls and a
# 1-minute limit it still slept 15s, 30s, 15s; a call taking 100 minutes ended in a publish;
# the "waited" it logged left out the calls. Against ae4f7b3 8 of its 11 checks failed. The
# limit is now a deadline on the clock (date +%s, the stub's simulated clock here), and each
# gh api call is bounded by the time left with coreutils timeout when it is on PATH. The last
# two (y9) checks pin the documented fallback, and pass at f06484b too: without timeout, a look
# that finds no cleanup in progress publishes however late it answers (safe: the lock's Usage).
# GHCR publish lock (scripts/ghcr-publish-lock.sh, review 4999468658). (y) tests the lock
# script with the stub gh and a stub sleep: idle -> proceeds, a cleanup in progress for some
# polls -> backs off 15s/30s/60s/120s then proceeds (one in_progress query per look), a cleanup
# only requested, pending, waiting or queued -> proceeds at once while `check` still counts it
# (review 5003343217: wait used to wait for those too, so publishing jobs holding every runner
# slot could deadlock a queued cleanup until their timeout; against ae4f7b3 8 checks failed:
# (y3)'s four waits, each still waiting at the 90-minute limit, exit 1, and the query sequences
# of (y1), (y2) and (y4)'s two looks), an API error or an answer without total_count ->
# retried up to 3 times with the same backoff, then fails (review 5002048875: (y4)'s retry
# checks were added red, 12 of them failed when any error failed the wait at once), the
# timeout -> fails (default 90 min), plus `check` (no retry) and usage errors. run_lock runs
# the lock under a watchdog (120 s; (y0) tests it): with the stub sleep, a lock whose timeout
# branch is gone spun forever and hung the suite. Mutation evidence (temp copy): with that
# branch removed the suite now ends red, (y5) failing 3 checks with RC 124, after the
# watchdog's 2 x 120 s. (g2) was added red: the
# busy guard looked once, before the first package's tag re-check, not right before each
# package's first DELETE; (g3) was added red: a build starting after multi-ubi9's DELETEs did
# not stop single and single-ubi9 (7 checks failed between them). (h2) pins the fail-closed
# branch of that last look: with its "cannot tell" case removed (an Actions API error there falls
# through to the DELETEs), 5 of its 7 checks fail (exit 0, 8 versions deleted). (x) checks every workflow
# statically: each job with a GHCR-publishing step waits for ghcr-cleanup.yml runs in a step
# of its own before that step, with actions: read; it was added red (8 checks failed on
# build.yml's four publishing jobs, and 2 on ghcr-purge.sh's own status list). Mutation
# evidence (temp copies): dropping the wait step or actions: read from one job, adding
# continue-on-error: or `|| true` to the wait step, renaming the busy workflow, dropping
# in_progress from the lock's status list, treating an API error as free, dropping the
# per-package busy check, and dropping the selector's subject rule each fail a check.
#
# (v) was added red: --apply run outside the ghcr-cleanup.yml workflow (e.g. a maintainer's
# local run, without GHCR_CLEANUP_BUSY_WORKFLOWS) never looked for build.yml runs, and builds
# wait only for ghcr-cleanup.yml runs, so nothing kept its DELETEs apart from a push: 35 checks
# failed (each refused case deleted 7 versions). --apply now needs the busy-guard variables and
# a GITHUB_WORKFLOW_REF naming ghcr-cleanup.yml; GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW=1 (set
# by run_purge) lifts that for these hermetic cases only. Mutation evidence (temp copies):
# accepting an empty ref after `@`, any repository in the ref, a case-sensitive repository
# match, any non-empty override, or no GHCR_CLEANUP_BUSY_WORKFLOWS each fail a check of (v).
#
# (x2) was added red: (x)'s detection failed open on valid YAML. A publishing job without the
# wait step passed every check when hidden behind a job key with an inline comment
# (`promote:  # retag`), a `steps: # x` line, a second steps: list (only the first was read), or
# a *.yaml workflow (only *.yml were globbed): 9 checks failed. (x) now strips comments outside
# quotes (strip_comments), reads every steps: list and checks each on its own, and globs both
# extensions. It also fails closed on what it still cannot read: a line under jobs: that is
# not a job key (e.g. a flow-style job), a job whose text publishes while none of its readable
# steps does (a flow-style steps: list), and a workflow that publishes in no readable job
# (e.g. a quoted "jobs": key). Mutation evidence (temp copies): undoing any one of these, or
# load_steps' tolerance of a commented steps: line, fails a check of (x2).
#
# (w) checks .github/workflows/ghcr-cleanup.yml statically: schedule + dispatch, apply defaults
# to false, permissions {} with packages: write as the only write scope, a non-cancelling
# concurrency group, SHA-pinned actions, the local crane action, this test as a pre-flight that
# a failing run cannot be waved past, inputs passed via env only, and the plan artifact
# (if: always(), the same path as PLAN). The cleanup step's APPLY gate, busy-guard variable,
# min-age default and argument lines are exact-line pins. Written red (workflow missing).
# Mutation evidence (temp copies): each of 22 workflow mutations fails a check, e.g. `&&` ->
# `||` or `== true` -> `!= true` in APPLY, a dropped or emptied GHCR_CLEANUP_BUSY_WORKFLOWS,
# min-age default '1', no if: always(), APPLY=true or `unset GHCR_CLEANUP_BUSY_WORKFLOWS` in the
# script, an extra flag, NOW_EPOCH in env. The first version of (w) grepped substrings and let
# 14 of the 22 pass. The pre-flight checks split the job's steps (any key order or run: style);
# they came after a review found that `continue-on-error: true`, `|| true` or an `if:` on the
# pre-flight step passed every check. 15 such mutations now fail one, and 5 layout-only
# rewrites (key order, block or quoted run:, a trailing comment, a compact list) still pass.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/ghcr-purge.sh"
SELECT="$REPO_ROOT/scripts/ghcr-cleanup-select.jq"
[ -f "$SCRIPT" ] || { echo "ERROR: script not found: $SCRIPT"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is required"; exit 1; }

# The script reads these; a CI job's own values must not leak into the cases.
unset GITHUB_STEP_SUMMARY GITHUB_REPOSITORY GITHUB_WORKFLOW_REF GHCR_CLEANUP_BUSY_WORKFLOWS GHCR_ORG NOW_EPOCH \
  GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT
REPO="$SANDBOX/repo"      # sandbox repo root (images/, docker-bake.hcl)
FIX="$SANDBOX/fixtures"   # fixtures/<pkg>/{versions.json,tags.json,manifests/<hex>.json}
STATE="$SANDBOX/state"    # stub logs and counters
BIN="$SANDBOX/bin"        # stub gh + crane
mkdir -p "$REPO/images" "$FIX" "$STATE" "$BIN"

NOW=$(jq -n '"2026-12-21T00:00:00Z" | fromdateiso8601')
ORG=test-org
# The commit the sandbox repo's pins are read from (the stub git's HEAD), and another one the
# default branch can move to while a run is applying (the stub gh's GH_HEAD).
PIN_HEAD=$(printf 'a1%.0s' {1..20})
NEW_HEAD=$(printf 'b2%.0s' {1..20})

D() { printf 'sha256:%064d' "$1"; }
hex() { printf '%s' "${1#sha256:}"; }

# ---------------------------------------------------------------------------
# Fixture builders
# ---------------------------------------------------------------------------
# verd <pkg> <id> <digest> <created_at> [<updated_at>] [<API tags, comma-separated>]
verd() {
  local pkg=$1 id=$2 dig=$3 created=$4 updated=${5:-} tags=${6:-}
  [ -n "$updated" ] || updated=$created
  mkdir -p "$FIX/$pkg/manifests"
  jq -nc --argjson id "$id" --arg name "$dig" --arg c "$created" --arg u "$updated" --arg t "$tags" \
    '{id: $id, name: $name, url: "https://api.github.com/stub/\($id)", created_at: $c, updated_at: $u,
      metadata: {package_type: "container",
                 container: {tags: ($t | if . == "" then [] else split(",") end)}}}' \
    >> "$FIX/$pkg/versions.ndjson"
}
ver() { local pkg=$1 id=$2; shift 2; verd "$pkg" "$id" "$(D "$id")" "$@"; }

# imgd <pkg> <digest> [<subject digest>]: image manifest (an attestation when a subject is given).
imgd() {
  local pkg=$1 dig=$2 subj=${3:-}
  mkdir -p "$FIX/$pkg/manifests"
  jq -n --arg s "$subj" '
    {schemaVersion: 2, mediaType: "application/vnd.oci.image.manifest.v1+json",
     config: {mediaType: "application/vnd.oci.image.config.v1+json", digest: "sha256:\("c" * 64)", size: 1},
     layers: []}
    + (if $s == "" then {} else
        {artifactType: "application/vnd.docker.attestation.manifest.v1+json",
         subject: {mediaType: "application/vnd.oci.image.manifest.v1+json", digest: $s, size: 1}} end)' \
    > "$FIX/$pkg/manifests/$(hex "$dig").json"
}
img() { local pkg=$1 id=$2 subj=${3:-}; imgd "$pkg" "$(D "$id")" "${subj:+$(D "$subj")}"; }

# idxd <pkg> <digest> <child digest>=<os/arch> ...: image index.
idxd() {
  local pkg=$1 dig=$2; shift 2
  mkdir -p "$FIX/$pkg/manifests"
  printf '%s\n' "$@" | jq -R 'split("=") | {mediaType: "application/vnd.oci.image.manifest.v1+json",
      digest: .[0], size: 1, platform: (.[1] | split("/") | {os: .[0], architecture: .[1]})}' \
    | jq -s '{schemaVersion: 2, mediaType: "application/vnd.oci.image.index.v1+json", manifests: .}' \
    > "$FIX/$pkg/manifests/$(hex "$dig").json"
}
# idx <pkg> <id> <child id>=<os/arch> ...
idx() {
  local pkg=$1 id=$2 c kids=(); shift 2
  for c in "$@"; do kids+=("$(D "${c%%=*}")=${c#*=}"); done
  idxd "$pkg" "$(D "$id")" "${kids[@]}"
}
# tagmap <pkg> <tag>=<digest> ...: the registry's tags (crane ls / crane digest).
tagmap() {
  local pkg=$1; shift
  mkdir -p "$FIX/$pkg"
  printf '%s\n' "$@" | jq -R 'split("=") | {key: .[0], value: .[1]}' | jq -s from_entries \
    > "$FIX/$pkg/tags.json"
}
seal() { jq -s . "$FIX/$1/versions.ndjson" > "$FIX/$1/versions.json"; }

# image_dir <dir> [name] [no-containerfile]: a sandbox images/<dir> with image.yaml (+ Containerfile).
image_dir() {
  local dir=$1 name=${2:-$1} cf=${3:-}
  mkdir -p "$REPO/images/$dir"
  printf 'name: %s\ndescription: fixture\ntags:\n  - "1.0"\n  - "latest"\n' "$name" \
    > "$REPO/images/$dir/image.yaml"
  if [ "$cf" != "no-containerfile" ]; then
    printf 'FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:%s\n' "$(printf 'a%.0s' {1..64})" \
      > "$REPO/images/$dir/Containerfile"
  fi
}

OLD_A=2026-01-10T00:00:00Z
T101=2026-11-01T08:00:00Z
# --- multi-ubi9 -------------------------------------------------------------
P=multi-ubi9
ver $P 101 "$T101" "" latest,1.0; idx $P 101 102=linux/amd64 103=linux/arm64 104=unknown/unknown
ver $P 102 "$T101"; img $P 102
ver $P 103 "$T101"; img $P 103
ver $P 104 "$T101"; img $P 104 102
ver $P 105 "$OLD_A"; idx $P 105 106=linux/amd64 107=linux/arm64
ver $P 106 "$OLD_A"; img $P 106
ver $P 107 "$OLD_A"; img $P 107
ver $P 108 2026-10-01T00:00:00Z; idx $P 108 109=linux/amd64 110=linux/arm64 111=unknown/unknown
ver $P 109 2026-10-01T00:00:00Z; img $P 109
ver $P 110 2026-10-01T00:00:00Z; img $P 110
ver $P 111 2026-10-01T00:00:00Z; img $P 111 109
ver $P 112 2026-02-01T00:00:00Z; idx $P 112 113=linux/amd64
ver $P 113 2026-02-01T00:00:00Z; img $P 113
ver $P 114 2026-05-01T00:00:00Z; img $P 114
ver $P 115 2026-12-15T00:00:00Z; img $P 115
ver $P 116 2026-12-10T00:00:00Z; idx $P 116 117=linux/amd64
ver $P 117 2026-09-01T00:00:00Z; img $P 117
ver $P 118 2026-06-01T00:00:00Z; idx $P 118 102=linux/amd64 119=linux/arm64
ver $P 119 2026-06-01T00:00:00Z; img $P 119
ver $P 120 2026-03-01T00:00:00Z; img $P 120 103
ver $P 121 2026-04-01T00:00:00Z 2026-12-01T00:00:00Z; img $P 121
seal $P
tagmap $P "latest=$(D 101)" "1.0=$(D 101)" "0.9=$(D 105)"
image_dir multi-ubi9

# --- single-ubi9 + its alias `single` ---------------------------------------
P=single-ubi9
ver $P 201 "$OLD_A" "" latest; img $P 201
ver $P 202 2026-01-02T00:00:00Z; img $P 202
ver $P 203 2026-01-03T00:00:00Z; img $P 203
seal $P
tagmap $P "latest=$(D 201)"
image_dir single-ubi9
P=single
ver $P 301 "$OLD_A" "" latest; img $P 301
ver $P 302 2026-01-02T00:00:00Z; img $P 302
seal $P
tagmap $P "latest=$(D 301)"

# --- chain-ubi9: pins multi-ubi9 112; a lookalike pin of multi-ubi9-extra must not pin 114 ----
image_dir chain-ubi9
cat > "$REPO/images/chain-ubi9/Containerfile" <<EOF
# ghcr.io/${ORG}/multi-ubi9-extra:1.0@$(D 114)
ARG BASE_CONTAINER=ghcr.io/${ORG}/multi-ubi9:1.0@$(D 112)
# hadolint ignore=DL3006
FROM \${BASE_CONTAINER}
EOF
cat > "$REPO/docker-bake.hcl" <<EOF
target "single-pinned" {
  args = { BASE_CONTAINER = "ghcr.io/${ORG}/single-ubi9@$(D 203)" }
}
EOF

# --- broken-ubi9: tagged index unfetchable; race-ubi9: tag outside the listing ----------------
P=broken-ubi9
ver $P 401 "$OLD_A" "" latest; idx $P 401 402=linux/amd64
ver $P 402 "$OLD_A"; img $P 402
ver $P 403 "$OLD_A"; img $P 403
seal $P
tagmap $P "latest=$(D 401)"
printf '%s\n' "$(D 401)" > "$FIX/$P/unauthorized"   # stub crane answers UNAUTHORIZED for these digests
image_dir broken-ubi9
P=race-ubi9
ver $P 501 "$OLD_A" "" latest; img $P 501
ver $P 502 "$OLD_A"; img $P 502
seal $P
tagmap $P "latest=$(D 501)" "new=$(D 599)"
image_dir race-ubi9

# --- not allowlisted ---------------------------------------------------------------------------
image_dir docs-only-ubi9 docs-only-ubi9 no-containerfile   # image.yaml but no Containerfile
P=fhir-jit                                                 # foreign package, fixture only
ver $P 601 "$OLD_A"; img $P 601
seal $P
tagmap $P "latest=$(D 601)"

# ---------------------------------------------------------------------------
# Stubs
# ---------------------------------------------------------------------------
cat > "$BIN/gh" <<'STUB'
#!/usr/bin/env bash
# Stub gh. Serves fixtures for `gh api`; logs every call to $STUB_STATE/gh.log.
#   GH_BUSY_STATUS=<status>  workflow-runs queries for that status report total_count 1
#   GH_BUSY_AFTER_PLAN=1     ...but only once a package versions listing has been requested
#   GH_BUSY_AFTER_DELETE=1   ...but only once a version has been deleted
#   GH_BUSY_POLLS=<n>        ...but only for the first <n> queries for that status
#   GH_BUSY_WORKFLOW=<file>  ...but only for runs of that workflow file
#   GH_RUNS_FAIL=1           workflow-runs queries fail (HTTP 500)
#   GH_RUNS_FAIL_AFTER_PLAN=1  ...but only once a package versions listing has been requested
#   GH_RUNS_FAIL_AT="1 3"    the 1st and 3rd workflow-runs queries (counted over the run) fail (HTTP 502)
#   GH_RUNS_BAD=1            workflow-runs queries succeed with a body that has no total_count
#   GH_UNREGISTERED="a.yml"  these workflows are not registered (GitHub registers a schedule/dispatch-only
#                            workflow only once it is on the default branch): their runs query answers
#                            HTTP 404 and the workflow list leaves them out
#   GH_RUNS_404="a.yml"      the runs query of these (registered) workflows answers HTTP 404 anyway
#   GH_WORKFLOWS_FAIL=1      the workflow list fails (HTTP 500)
#   GH_WORKFLOWS_BAD=1       the workflow list succeeds with a body that has no total_count
#   GH_WORKFLOWS_SHORT=1     the workflow list's total_count is one more than it lists
#   GH_WORKFLOWS_EMPTY=1     the workflow list is empty (total_count 0)
#   GH_WORKFLOWS_NOISE=<n>   <n> other workflows come first in the list (default 2)
#   GH_CALL_SECONDS=<n>      each call takes <n> s on the lock tests' simulated clock ($STUB_STATE/clock)
# Every call is also appended to $STUB_STATE/calls.log ("gh ..."), interleaved with crane's.
#   GH_FAIL_DELETE_IDS="a b" DELETE of these version ids fails with HTTP 403
#   GH_SNAPSHOT_PLAN=<file>  each DELETE first copies <file> to $STUB_STATE/plan-at-delete.<pkg>.<id>.json
# The default branch (repos/<repo>/commits?per_page=1: its head first; compare/<base>...<head>):
#   GH_HEAD=<sha>            its head; default $STUB_GIT_HEAD, the checkout's HEAD (it has not moved)
#   GH_HEAD_AFTER_DELETE=1   ...but GH_HEAD only once a version has been deleted ($STUB_GIT_HEAD before)
#   GH_HEAD_FAIL=1           the head query fails (HTTP 500); GH_HEAD_BAD=1: it answers without a sha
#   GH_HEAD_FAIL_AT=<n>      only the <n>th head query fails (HTTP 500), once; the others answer
#   GH_COMPARE_FILES="a o:n" compare $STUB_GIT_HEAD...$GH_HEAD lists these files (o:n = renamed o -> n)
#   GH_COMPARE_NOISE=<n>     ...after <n> unrelated files (docs/noise-<i>.md)
#   GH_COMPARE_STATUS=<s>    ...with this status (default ahead)
#   GH_COMPARE_FAIL=1        the compare fails (HTTP 500); any other base...head answers HTTP 404
#   fixtures/<pkg>/versions.error  the versions listing fails: this file is gh's stderr, exit 1
set -euo pipefail
FIX="${STUB_FIXTURES:?}"; STATE="${STUB_STATE:?}"; ORG="${STUB_ORG:?}"
printf '%s\n' "$*" >> "$STATE/gh.log"
printf 'gh %s\n' "$*" >> "$STATE/calls.log"
if [ -n "${GH_CALL_SECONDS:-}" ] && [ -f "$STATE/clock" ]; then
  read -r c < "$STATE/clock"; echo "$((c + GH_CALL_SECONDS))" > "$STATE/clock"
fi
if [ "${1:-}" = auth ] && [ "${2:-}" = token ]; then echo stub-token; exit 0; fi
[ "${1:-}" = api ] || { echo "stub gh: unsupported: $*" >&2; exit 2; }
shift
method=GET slurp=0 path=""
while [ $# -gt 0 ]; do
  case "$1" in
    --method|-X) method="$2"; shift ;;
    --paginate) ;;
    --slurp) slurp=1 ;;
    --jq|-q) shift ;;
    -*) echo "stub gh: unsupported flag $1" >&2; exit 2 ;;
    *) path="$1" ;;
  esac
  shift
done
path="${path#/}"
not_found() { echo '{"message":"Not Found"}'; echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
case "$method $path" in
  "GET user") echo stub-user ;;
  "GET repos/"*"/actions/workflows?"*)
    if [ -n "${GH_WORKFLOWS_FAIL:-}" ]; then echo "gh: Server Error (HTTP 500)" >&2; exit 1; fi
    if [ -n "${GH_WORKFLOWS_BAD:-}" ]; then echo '{"message":"stub: no total_count"}'; exit 0; fi
    if [ -n "${GH_WORKFLOWS_EMPTY:-}" ]; then echo '{"total_count": 0, "workflows": []}'; exit 0; fi
    q="${path#*\?}" per=30 page=1
    for kv in ${q//&/ }; do
      case "$kv" in per_page=*) per="${kv#*=}" ;; page=*) page="${kv#*=}" ;; esac
    done
    jq -nc --argjson per "$per" --argjson page "$page" --argjson noise "${GH_WORKFLOWS_NOISE:-2}" \
      --arg unreg " ${GH_UNREGISTERED:-} " --arg short "${GH_WORKFLOWS_SHORT:-}" '
      (["build.yml", "ghcr-cleanup.yml", "lint.yml", "release-prepare.yml"]
         | map(. as $f | select($unreg | contains(" " + $f + " ") | not) | ".github/workflows/" + $f)) as $reg
      | ([range(0; $noise) | ".github/workflows/noise-\(.).yml"] + $reg
         + [".github/workflows/old-ghcr-cleanup.yml", "dynamic/github-code-scanning/codeql"])
      | to_entries | map({id: (.key + 1), path: .value, state: "active"}) as $all
      | {total_count: (($all | length) + (if $short == "" then 0 else 1 end)),
         workflows: $all[(($page - 1) * $per):($page * $per)]}' ;;
  "GET repos/"*"/actions/workflows/"*"/runs?"*)
    if [ -n "${GH_RUNS_FAIL:-}" ]; then echo "gh: Server Error (HTTP 500)" >&2; exit 1; fi
    if [ -n "${GH_RUNS_FAIL_AT:-}" ]; then
      f="$STATE/count.runs"; c=$(( $(cat "$f" 2>/dev/null || echo 0) + 1 )); echo "$c" > "$f"
      case " ${GH_RUNS_FAIL_AT} " in *" ${c} "*) echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1 ;; esac
    fi
    wf="${path#*/actions/workflows/}"; wf="${wf%%/*}"
    case " ${GH_UNREGISTERED:-} ${GH_RUNS_404:-} " in *" ${wf} "*) not_found ;; esac
    if [ -n "${GH_RUNS_FAIL_AFTER_PLAN:-}" ] && grep -q '/versions' "$STATE/gh.log"; then
      echo "gh: Server Error (HTTP 500)" >&2; exit 1
    fi
    if [ -n "${GH_RUNS_BAD:-}" ]; then echo '{"message":"stub: no total_count"}'; exit 0; fi
    st="${path##*status=}"; st="${st%%&*}"; n=0
    if [ "$st" = "${GH_BUSY_STATUS:-}" ] && [ "${GH_BUSY_WORKFLOW:-$wf}" = "$wf" ]; then
      f="$STATE/count.busy.${wf}.${st}"; c=$(( $(cat "$f" 2>/dev/null || echo 0) + 1 )); echo "$c" > "$f"
      n=1
      if [ -n "${GH_BUSY_AFTER_PLAN:-}" ] && ! grep -q '/versions' "$STATE/gh.log"; then n=0; fi
      if [ -n "${GH_BUSY_AFTER_DELETE:-}" ] && ! [ -s "$STATE/deleted.log" ]; then n=0; fi
      if [ -n "${GH_BUSY_POLLS:-}" ] && [ "$c" -gt "$GH_BUSY_POLLS" ]; then n=0; fi
    fi
    printf '{"total_count": %s, "workflow_runs": []}\n' "$n" ;;
  "GET orgs/"*"/packages/container/"*"/versions"*)
    rest="${path#orgs/}"; org="${rest%%/*}"; pkg="${rest#*/packages/container/}"; pkg="${pkg%%/*}"
    [ "$org" = "$ORG" ] || not_found
    if [ -f "$FIX/$pkg/versions.error" ]; then
      echo '{"message":"stub listing error"}'; cat "$FIX/$pkg/versions.error" >&2; exit 1
    fi
    [ -f "$FIX/$pkg/versions.json" ] || not_found
    # Two-plus pages of 4, as `gh api --paginate` would fetch them.
    if [ "$slurp" = 1 ]; then jq -c '[range(0; length; 4) as $i | .[$i:$i+4]]' "$FIX/$pkg/versions.json"
    else jq -c 'range(0; length; 4) as $i | .[$i:$i+4]' "$FIX/$pkg/versions.json"; fi ;;
  "DELETE orgs/"*"/packages/container/"*"/versions/"*)
    rest="${path#orgs/}"; org="${rest%%/*}"; pkg="${rest#*/packages/container/}"; pkg="${pkg%%/*}"
    id="${path##*/}"
    [ "$org" = "$ORG" ] && [ -f "$FIX/$pkg/versions.json" ] || not_found
    dig=$(jq -r --arg id "$id" '.[] | select((.id | tostring) == $id) | .name' "$FIX/$pkg/versions.json")
    [ -n "$dig" ] || not_found
    for f in ${GH_FAIL_DELETE_IDS:-}; do
      if [ "$f" = "$id" ]; then echo '{"message":"Forbidden"}'; echo "gh: Forbidden (HTTP 403)" >&2; exit 1; fi
    done
    if [ -n "${GH_SNAPSHOT_PLAN:-}" ] && [ -f "$GH_SNAPSHOT_PLAN" ]; then
      cp "$GH_SNAPSHOT_PLAN" "$STATE/plan-at-delete.${pkg}.${id}.json"
    fi
    printf '%s %s %s\n' "$pkg" "$id" "$dig" >> "$STATE/deleted.log" ;;
  "GET repos/"*"/commits?per_page=1")
    if [ -n "${GH_HEAD_FAIL:-}" ]; then echo "gh: Server Error (HTTP 500)" >&2; exit 1; fi
    if [ -n "${GH_HEAD_FAIL_AT:-}" ] \
      && [ "$(grep -cF '/commits?per_page=1' "$STATE/gh.log")" -eq "$GH_HEAD_FAIL_AT" ]; then
      echo "gh: Server Error (HTTP 500)" >&2; exit 1
    fi
    if [ -n "${GH_HEAD_BAD:-}" ]; then echo '{"message":"stub: no commit list"}'; exit 0; fi
    h="${GH_HEAD:-${STUB_GIT_HEAD:?}}"
    if [ -n "${GH_HEAD_AFTER_DELETE:-}" ] && ! [ -s "$STATE/deleted.log" ]; then h="$STUB_GIT_HEAD"; fi
    jq -nc --arg h "$h" '[{sha: $h, commit: {message: "stub"}}]' ;;
  "GET repos/"*"/compare/"*)
    if [ -n "${GH_COMPARE_FAIL:-}" ]; then echo "gh: Server Error (HTTP 500)" >&2; exit 1; fi
    bh="${path#*/compare/}"
    [ "${bh%%...*}" = "${STUB_GIT_HEAD:?}" ] && [ "${bh#*...}" = "${GH_HEAD:-}" ] || not_found
    jq -nc --arg st "${GH_COMPARE_STATUS:-ahead}" --arg files "${GH_COMPARE_FILES:-}" \
      --argjson noise "${GH_COMPARE_NOISE:-0}" '
      ([range(0; $noise) | {filename: "docs/noise-\(.).md", status: "modified"}]
       + ($files | split(" ") | map(select(. != "") | split(":")
           | if length == 2 then {filename: .[1], previous_filename: .[0], status: "renamed"}
             else {filename: .[0], status: "modified"} end))) as $f
      | {status: $st, ahead_by: 1, behind_by: 0, total_commits: 1, files: $f}' ;;
  *) echo "stub gh: unsupported: $method $path" >&2; exit 2 ;;
esac
STUB

cat > "$BIN/crane" <<'STUB'
#!/usr/bin/env bash
# Stub crane: ls / digest / manifest from fixtures; logs every call to $STUB_STATE/crane.log.
#   fixtures/<pkg>/unauthorized   digests whose manifest fetch fails with UNAUTHORIZED
#   fixtures/<pkg>/http404        digests whose manifest fetch gets a bare 404 (no error body)
#   CRANE_MOVE_TAG=<pkg>:<tag>=<digest>  from the Nth `crane digest` of that tag on, return <digest>
#   CRANE_MOVE_TAG_AT=<N>         ...N for CRANE_MOVE_TAG (default 2: plan 1, pre-delete check 2, verify 3)
#   CRANE_DROP_TAG=<pkg>:<tag>    from the CRANE_DROP_TAG_AT-th (default 2) `crane ls` of <pkg> on, omit <tag>
#   CRANE_LS_FAIL_AT=<N>          the Nth and later `crane ls` of a package fail (HTTP 500)
#   CRANE_VERIFY_FAIL=<digest>    once anything was deleted, fetching <digest> fails
#   CRANE_VERIFY_BODY=<digest>=<file>  once anything was deleted, fetching <digest> prints <file> (exit 0)
#   CRANE_BODY=<digest>=<file>    fetching <digest> prints <file> (exit 0), planning included
# Digests the gh stub deleted answer MANIFEST_UNKNOWN, as the registry would.
set -euo pipefail
FIX="${STUB_FIXTURES:?}"; STATE="${STUB_STATE:?}"; ORG="${STUB_ORG:?}"
printf '%s\n' "$*" >> "$STATE/crane.log"
printf 'crane %s\n' "$*" >> "$STATE/calls.log"
cmd="${1:-}"; ref="${2:-}"
case "$ref" in "ghcr.io/${ORG}/"*) ;; *) echo "DENIED: stub crane: unexpected ref '$ref'" >&2; exit 1 ;; esac
rest="${ref#ghcr.io/"${ORG}"/}"
unknown() { echo "MANIFEST_UNKNOWN: manifest unknown; $ref" >&2; exit 1; }
case "$cmd" in
  ls)
    f="$STATE/count.ls.${rest}"; n=$(( $(cat "$f" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$f"
    if [ -n "${CRANE_LS_FAIL_AT:-}" ] && [ "$n" -ge "$CRANE_LS_FAIL_AT" ]; then
      echo "GET https://ghcr.io/v2/${rest}/tags/list: unexpected status code 500 Internal Server Error" >&2; exit 1
    fi
    [ -f "$FIX/$rest/tags.json" ] || { echo "NAME_UNKNOWN: repository name not known" >&2; exit 1; }
    drop=""
    if [ -n "${CRANE_DROP_TAG:-}" ] && [ "${CRANE_DROP_TAG%%:*}" = "$rest" ] && [ "$n" -ge "${CRANE_DROP_TAG_AT:-2}" ]; then
      drop="${CRANE_DROP_TAG#*:}"
    fi
    jq -r --arg drop "$drop" 'keys_unsorted[] | select(. != $drop)' "$FIX/$rest/tags.json" ;;
  digest)
    pkg="${rest%%:*}"; tag="${rest#*:}"
    f="$STATE/count.digest.${pkg}.${tag}"; n=$(( $(cat "$f" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$f"
    if [ -n "${CRANE_MOVE_TAG:-}" ] && [ "${CRANE_MOVE_TAG%%=*}" = "${pkg}:${tag}" ] && [ "$n" -ge "${CRANE_MOVE_TAG_AT:-2}" ]; then
      echo "${CRANE_MOVE_TAG#*=}"; exit 0
    fi
    d=$(jq -r --arg t "$tag" '.[$t] // empty' "$FIX/$pkg/tags.json" 2>/dev/null || true)
    [ -n "$d" ] || unknown
    echo "$d" ;;
  manifest)
    case "$rest" in
      *@sha256:*) pkg="${rest%%@*}"; dig="${rest#*@}" ;;
      *) pkg="${rest%%:*}"; dig=$(jq -r --arg t "${rest#*:}" '.[$t] // empty' "$FIX/$pkg/tags.json") ;;
    esac
    if [ -f "$FIX/$pkg/unauthorized" ] && grep -qxF "$dig" "$FIX/$pkg/unauthorized"; then
      echo "UNAUTHORIZED: authentication required" >&2; exit 1
    fi
    if [ -f "$FIX/$pkg/http404" ] && grep -qxF "$dig" "$FIX/$pkg/http404"; then
      echo "Error: fetching manifest ${ref}: GET https://ghcr.io/v2/${ORG}/${pkg}/manifests/${dig}: unexpected status code 404 Not Found" >&2
      exit 1
    fi
    if [ -s "$STATE/deleted.log" ]; then
      if grep -qF " ${dig}" "$STATE/deleted.log"; then unknown; fi
      if [ "${CRANE_VERIFY_FAIL:-}" = "$dig" ]; then unknown; fi
      if [ -n "${CRANE_VERIFY_BODY:-}" ] && [ "${CRANE_VERIFY_BODY%%=*}" = "$dig" ]; then
        cat "${CRANE_VERIFY_BODY#*=}"; exit 0
      fi
    fi
    if [ -n "${CRANE_BODY:-}" ] && [ "${CRANE_BODY%%=*}" = "$dig" ]; then cat "${CRANE_BODY#*=}"; exit 0; fi
    [ -f "$FIX/$pkg/manifests/${dig#sha256:}.json" ] || unknown
    cat "$FIX/$pkg/manifests/${dig#sha256:}.json" ;;
  *) echo "stub crane: unsupported: $*" >&2; exit 2 ;;
esac
STUB
cat > "$BIN/git" <<'STUB'
#!/usr/bin/env bash
# Stub git: `git rev-parse ...` prints $STUB_GIT_HEAD, the commit the sandbox repo's pins are
# read from; GIT_HEAD_FAIL=1 makes it fail as outside a checkout. Every call goes to calls.log.
set -euo pipefail
printf 'git %s\n' "$*" >> "${STUB_STATE:?}/calls.log"
case "${1:-}" in
  rev-parse)
    if [ -n "${GIT_HEAD_FAIL:-}" ]; then echo "fatal: not a git repository (or any of the parent directories): .git" >&2; exit 128; fi
    echo "${STUB_GIT_HEAD:?}" ;;
  *) echo "stub git: unsupported: $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$BIN/gh" "$BIN/crane" "$BIN/git"

# ---------------------------------------------------------------------------
# Harness
# ---------------------------------------------------------------------------
PASS_COUNT=0
FAIL_COUNT=0
pass_case() { echo "PASS: $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
fail_case() { echo "FAIL: $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }
check() { if [ "$2" = "$3" ]; then pass_case "$1"; else fail_case "$1 (expected '$3', got '$2')"; fi; }
check_grep() { if grep -qE -- "$2" <<<"$OUTPUT"; then pass_case "$1"; else fail_case "$1 (no /$2/ in output)"; echo "$OUTPUT" | tail -n 25 | sed 's/^/    | /'; fi; }
# check_grep_in <label> <ERE> <text>
check_grep_in() { if grep -qE -- "$2" <<<"$3"; then pass_case "$1"; else fail_case "$1 (no /$2/ in: $(head -c 300 <<<"$3"))"; fi; }

# run_purge [args...]: run the real script from the sandbox repo. Extra env comes from the
# caller's prefix assignments. Sets $OUTPUT, $RC; $PLAN is the --plan-out path.
# --apply runs only inside the ghcr-cleanup.yml workflow; the cases here exercise it outside
# one, with the script's test-only override GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW=1 (the
# default here). (v) sets it empty to test the refusal itself.
PLAN="$STATE/plan.json"
run_purge() {
  local rc=0 org="${GHCR_ORG:-$ORG}"
  : > "$STATE/gh.log"; : > "$STATE/crane.log"; : > "$STATE/calls.log"; : > "$STATE/deleted.log"
  rm -f "$STATE"/count.* "$STATE"/plan-at-delete.* "$PLAN"
  OUTPUT=$(cd "${RUN_REPO:-$REPO}" && \
    PATH="$BIN:$PATH" STUB_FIXTURES="$FIX" STUB_STATE="$STATE" STUB_ORG="$org" STUB_GIT_HEAD="$PIN_HEAD" \
    GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW="${GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW-1}" \
    GHCR_ORG="$org" NOW_EPOCH="$NOW" bash "$SCRIPT" "$@" 2>&1) || rc=$?
  RC=$rc
}
# Ids deleted (gh DELETE log), in call order, space-separated.
deleted_ids() { awk -v p="$1" '$1 == p { printf "%s%s", sep, $2; sep = " " }' "$STATE/deleted.log"; }
# Ids the plan selects for deletion, in plan order / sorted.
plan_delete() { jq -r --arg p "$1" '[.packages[] | select(.package == $p) | .delete[].id] | map(tostring) | join(" ")' "$PLAN" 2>/dev/null || true; }
sorted() { tr ' ' '\n' <<<"$1" | grep -v '^$' | sort -n | paste -sd' ' -; }
plan_field() { jq -r --arg p "$1" ".packages[] | select(.package == \$p) | $2" "$PLAN" 2>/dev/null || true; }
why() { jq -r --arg p "$1" --argjson id "$2" '.packages[] | select(.package == $p) | .keep[] | select(.id == $id) | .why' "$PLAN" 2>/dev/null || true; }
# order_ok <space-separated ids> <parent:child>...: every parent appears before its child.
order_ok() {
  local -A pos=()
  local i=0 id pair
  for id in $1; do pos[$id]=$i; i=$((i + 1)); done
  shift
  for pair in "$@"; do
    [ -n "${pos[${pair%%:*}]:-}" ] && [ -n "${pos[${pair#*:}]:-}" ] || return 1
    [ "${pos[${pair%%:*}]}" -lt "${pos[${pair#*:}]}" ] || return 1
  done
}
MULTI_DEL="108 109 110 111 114 118 119"
MULTI_EDGES=(108:109 108:110 108:111 111:109 118:119)

# ---------------------------------------------------------------------------
# (a) Full dry-run: allowlist, per-package plans, fail-closed aborts, no DELETE.
# ---------------------------------------------------------------------------
echo ""
echo "=== (a) full dry-run (default mode), --keep-superseded 0 ==="
run_purge --keep-superseded 0 --plan-out "$PLAN"
check "(a) exit 1: broken-ubi9 and race-ubi9 abort (fail-closed)" "$RC" 1
check "(a) dry-run: no DELETE calls" "$(grep -c -- '--method DELETE' "$STATE/gh.log" || true)" 0
requested=$(sed -nE 's#.*/packages/container/([^/]+)/versions.*#\1#p' "$STATE/gh.log" | sort -u | paste -sd' ' -)
check "(a) allowlist: image.yaml names + -ubiN aliases, nothing else" "$requested" \
  "broken broken-ubi9 chain chain-ubi9 multi multi-ubi9 race race-ubi9 single single-ubi9"
check "(a) plan: multi-ubi9 delete set" "$(sorted "$(plan_delete multi-ubi9)")" "$MULTI_DEL"
if order_ok "$(plan_delete multi-ubi9)" "${MULTI_EDGES[@]}"; then pass_case "(a) plan: parents before children"
else fail_case "(a) plan: parents before children (order: $(plan_delete multi-ubi9))"; fi
check "(a) KEEP 101 tagged index" "$(why multi-ubi9 101)" tagged
for id in 102 103 104; do check "(a) KEEP ${id} (child of tagged 101)" "$(why multi-ubi9 "$id")" child-of-kept; done
check "(a) KEEP 105: registry tag 0.9 absent from API tags and image.yaml" "$(why multi-ubi9 105)" tagged
check "(a) KEEP 112: pinned by images/chain-ubi9/Containerfile" "$(why multi-ubi9 112)" pinned
check "(a) KEEP 113: child of pinned 112" "$(why multi-ubi9 113)" child-of-kept
check "(a) KEEP 115: younger than min-age" "$(why multi-ubi9 115)" younger-than-min-age
check "(a) KEEP 116: young index" "$(why multi-ubi9 116)" younger-than-min-age
check "(a) KEEP 117: old child of young 116 (graph-consistent min-age)" "$(why multi-ubi9 117)" child-of-kept
check "(a) KEEP 120: referrer whose subject is live 103" "$(why multi-ubi9 120)" referrer-of-kept
check "(a) KEEP 121: recent updated_at counts as young" "$(why multi-ubi9 121)" younger-than-min-age
check "(a) plan: single-ubi9 deletes 202 only (203 pinned in docker-bake.hcl)" "$(plan_delete single-ubi9)" 202
check "(a) KEEP 203 pinned via docker-bake.hcl" "$(why single-ubi9 203)" pinned
check "(a) plan: alias 'single' processed (deletes 302)" "$(plan_delete single)" 302
check "(a) broken-ubi9 aborts" "$(plan_field broken-ubi9 .status)" abort
check "(a) broken-ubi9 deletes nothing" "$(plan_delete broken-ubi9)" ""
check "(a) race-ubi9 aborts" "$(plan_field race-ubi9 .status)" abort
check "(a) race-ubi9 deletes nothing" "$(plan_delete race-ubi9)" ""
check_grep "(a) race-ubi9 abort names the tag whose digest is not listed" "race-ubi9: registry tag.*new=$(D 599)"
check_grep "(a) broken-ubi9 abort says the manifest could not be fetched" "broken-ubi9.*(fetch|UNAUTHORIZED)"
check "(a) 404 alias package is skipped" "$(plan_field chain .status)" skip
check "(a) every 404 skip is a ::warning:: annotation naming the package" \
  "$(sed -nE 's/^::warning::([^:]+): .*HTTP 404.*/\1/p' <<<"$OUTPUT" | sort | paste -sd' ' -)" \
  "$(jq -r '[.packages[] | select(.status == "skip") | .package] | sort | join(" ")' "$PLAN" 2>/dev/null)"
check "(a) the 404 packages are the ones without fixtures" \
  "$(jq -r '[.packages[] | select(.status == "skip") | .package] | sort | join(" ")' "$PLAN" 2>/dev/null)" \
  "broken chain chain-ubi9 multi race"
check "(a) foreign package fhir-jit never requested" "$(grep -c 'fhir-jit' "$STATE/gh.log" "$STATE/crane.log" | awk -F: '{s += $2} END {print s}')" 0
check "(a) docs-only-ubi9 (no Containerfile) never requested" "$(grep -c 'docs-only' "$STATE/gh.log" || true)" 0
check_grep "(a) report says DRY-RUN" "DRY-RUN"

# ---------------------------------------------------------------------------
# (b) Dry-run of healthy packages exits 0 and deletes nothing.
# ---------------------------------------------------------------------------
echo ""
echo "=== (b) dry-run, healthy packages only ==="
run_purge --package multi-ubi9 --package single-ubi9 --package single --keep-superseded 0 --plan-out "$PLAN"
check "(b) exit 0" "$RC" 0
check "(b) no DELETE calls" "$(grep -c -- '--method DELETE' "$STATE/gh.log" || true)" 0
check "(b) only the named packages are listed" \
  "$(sed -nE 's#.*/packages/container/([^/]+)/versions.*#\1#p' "$STATE/gh.log" | sort -u | paste -sd' ' -)" \
  "multi-ubi9 single single-ubi9"

# ---------------------------------------------------------------------------
# (c) --apply deletes exactly the plan, parents first, and the post-apply verify passes.
# ---------------------------------------------------------------------------
echo ""
echo "=== (c) --apply ==="
GITHUB_STEP_SUMMARY="$STATE/summary.md" GH_SNAPSHOT_PLAN="$PLAN" run_purge --apply --package multi-ubi9 \
  --package single-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(c) exit 0" "$RC" 0
check "(c) DELETE set == plan (multi-ubi9)" "$(sorted "$(deleted_ids multi-ubi9)")" "$MULTI_DEL"
check "(c) DELETE order == plan order" "$(deleted_ids multi-ubi9)" "$(plan_delete multi-ubi9)"
if order_ok "$(deleted_ids multi-ubi9)" "${MULTI_EDGES[@]}"; then pass_case "(c) DELETE log: parents before children"
else fail_case "(c) DELETE log: parents before children (order: $(deleted_ids multi-ubi9))"; fi
check "(c) single-ubi9 DELETE 202" "$(deleted_ids single-ubi9)" 202
check "(c) plan records what was deleted" "$(plan_field multi-ubi9 '.applied.deleted | length')" 7
check "(c) post-apply verify ok" "$(plan_field multi-ubi9 .applied.verify)" ok
# A run cancelled or timed out mid-apply still leaves (and uploads) the ids already deleted.
check "(c) plan file already lists multi-ubi9's deletions when single-ubi9's start" \
  "$(jq -r '.packages[] | select(.package == "multi-ubi9") | .applied.deleted | length' \
      "$STATE/plan-at-delete.single-ubi9.202.json" 2>/dev/null || true)" 7
check_grep "(c) restore hint printed" "versions/<id>/restore|/restore"
if grep -q 'multi-ubi9' "$STATE/summary.md" 2>/dev/null && grep -q '^|' "$STATE/summary.md"; then
  pass_case "(c) per-package table written to GITHUB_STEP_SUMMARY"
else fail_case "(c) per-package table written to GITHUB_STEP_SUMMARY"; fi

# ---------------------------------------------------------------------------
# (d) Default --keep-superseded 1 keeps the newest superseded build (108) and its graph.
# ---------------------------------------------------------------------------
echo ""
echo "=== (d) default --keep-superseded 1 ==="
run_purge --package multi-ubi9 --plan-out "$PLAN"
check "(d) exit 0" "$RC" 0
check "(d) delete set without the newest superseded graph" "$(sorted "$(plan_delete multi-ubi9)")" "114 118 119"
check "(d) KEEP 108 as superseded" "$(why multi-ubi9 108 | cut -d' ' -f1)" superseded
for id in 109 110 111; do
  w=$(why multi-ubi9 "$id")
  case "$w" in child-of-kept|referrer-of-kept) pass_case "(d) KEEP ${id} with superseded 108 (${w})" ;;
    *) fail_case "(d) KEEP ${id} with superseded 108 (got '${w}')" ;; esac
done

# ---------------------------------------------------------------------------
# (e) --min-age-days is honoured (10 days: 116 and 121 become old; 115 is still young).
# ---------------------------------------------------------------------------
echo ""
echo "=== (e) --min-age-days 10 ==="
run_purge --package multi-ubi9 --keep-superseded 0 --min-age-days 10 --plan-out "$PLAN"
check "(e) exit 0" "$RC" 0
check "(e) delete set" "$(sorted "$(plan_delete multi-ubi9)")" "108 109 110 111 114 116 117 118 119 121"
check "(e) KEEP 115 (6 days old)" "$(why multi-ubi9 115)" younger-than-min-age

# ---------------------------------------------------------------------------
# (f) Busy guard: a build.yml run in any not-yet-finished status (queued, in_progress, waiting,
#     requested, pending) -> exit 0, nothing listed or deleted.
# ---------------------------------------------------------------------------
echo ""
echo "=== (f) busy guard ==="
GH_BUSY_STATUS=in_progress GHCR_CLEANUP_BUSY_WORKFLOWS=build.yml GITHUB_REPOSITORY=test-org/test-repo \
  run_purge --apply --keep-superseded 0 --plan-out "$PLAN"
check "(f) exit 0" "$RC" 0
check "(f) no package listed" "$(grep -c '/packages/' "$STATE/gh.log" || true)" 0
check "(f) no crane call" "$(wc -l < "$STATE/crane.log" | tr -d ' ')" 0
check_grep "(f) says a build is running" "build\.yml.*in_progress"
n=$(grep -c 'repos/test-org/test-repo/actions/workflows/build.yml/runs?status=' "$STATE/gh.log" || true)
if [ "$n" -ge 1 ]; then pass_case "(f) build.yml runs queried in GITHUB_REPOSITORY"
else fail_case "(f) build.yml runs queried in GITHUB_REPOSITORY (no such gh call)"; fi
for st in queued waiting requested pending; do
  GH_BUSY_STATUS=$st GHCR_CLEANUP_BUSY_WORKFLOWS=build.yml GITHUB_REPOSITORY=test-org/test-repo \
    run_purge --apply --keep-superseded 0 --plan-out "$PLAN"
  check "(f) ${st}: exit 0, no package listed" "$RC $(grep -c '/packages/' "$STATE/gh.log" || true)" "0 0"
  check_grep "(f) ${st}: says a build.yml run is ${st}" "build\.yml: 1 run\(s\) ${st}"
done

echo ""
echo "=== (g) busy guard re-checked before apply ==="
GH_BUSY_STATUS=queued GH_BUSY_AFTER_PLAN=1 GHCR_CLEANUP_BUSY_WORKFLOWS=build.yml \
  GITHUB_REPOSITORY=test-org/test-repo run_purge --apply --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(g) exit 0" "$RC" 0
check "(g) planned" "$(sorted "$(plan_delete multi-ubi9)")" "$MULTI_DEL"
check "(g) nothing deleted" "$(wc -l < "$STATE/deleted.log" | tr -d ' ')" 0
check_grep "(g) says nothing was deleted because a build started" "[Nn]othing (was )?deleted"

# (g2) The busy guard's LAST look comes right before each package's first DELETE: the five
#      status queries (requested, pending, waiting, queued, in_progress: the lifecycle order,
#      so a run that advances during the look is still seen by a later query) are the last
#      calls before it, after the tag re-check, and are repeated for every package. Right
#      before them comes the default-branch guard's look at the head ((u) below).
echo ""
echo "=== (g2) busy guard queried right before each package's DELETEs ==="
GHCR_CLEANUP_BUSY_WORKFLOWS=build.yml GITHUB_REPOSITORY=test-org/test-repo \
  run_purge --apply --package multi-ubi9 --package single-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(g2) exit 0" "$RC" 0
check "(g2) both packages applied" "$(sorted "$(deleted_ids multi-ubi9)")|$(deleted_ids single-ubi9)" "${MULTI_DEL}|202"
LOOK=$(for st in requested pending waiting queued in_progress; do
         printf 'gh api repos/test-org/test-repo/actions/workflows/build.yml/runs?status=%s&per_page=1\n' "$st"
       done)
HEAD_LOOK="gh api repos/test-org/test-repo/commits?per_page=1"
# calls_before <pkg> <n>: the <n> calls (gh, crane, git) right before <pkg>'s first DELETE.
calls_before() {
  local n
  n=$(grep -nE "^gh api --method DELETE /orgs/test-org/packages/container/$1/versions/" "$STATE/calls.log" | head -n 1 | cut -d: -f1)
  if [ -n "$n" ] && [ "$n" -gt "$2" ]; then sed -n "$((n - $2)),$((n - 1))p" "$STATE/calls.log"; fi
}
for p in multi-ubi9 single-ubi9; do
  check "(g2) ${p}: the default branch's head, then the five status queries, are the last calls before its first DELETE" \
    "$(calls_before "$p" 6)" "${HEAD_LOOK}"$'\n'"${LOOK}"
done

# (g3) A build that starts after a package's DELETEs stops the run before the next package's:
#      that package and the rest are recorded as not applied; exit 0 (the next run retries).
echo ""
echo "=== (g3) a build starting mid-apply stops the remaining packages ==="
rm -f "$STATE/summary.md"
GITHUB_STEP_SUMMARY="$STATE/summary.md" GH_BUSY_STATUS=queued GH_BUSY_AFTER_DELETE=1 \
  GHCR_CLEANUP_BUSY_WORKFLOWS=build.yml GITHUB_REPOSITORY=test-org/test-repo \
  run_purge --apply --package multi-ubi9 --package single --package single-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(g3) exit 0" "$RC" 0
check "(g3) multi-ubi9 applied" "$(sorted "$(deleted_ids multi-ubi9)")" "$MULTI_DEL"
check "(g3) nothing deleted from the packages after it" "$(deleted_ids single)|$(deleted_ids single-ubi9)" "|"
for p in single single-ubi9; do
  check "(g3) ${p}: not applied, naming the queued build.yml run" \
    "$(plan_field "$p" '[(.applied == null), (.not_applied // "" | test("build\\.yml: 1 run\\(s\\) queued"))] | map(tostring) | join(" ")')" \
    "true true"
done
check_grep "(g3) a ::notice:: says the cleanup stopped because a build started" "^::notice::.*build\.yml: 1 run\(s\) queued"
if grep -qE '^\| single-ubi9 \| ok \|.*\| 0 \(not applied\) \|' "$STATE/summary.md" 2>/dev/null; then
  pass_case "(g3) summary written, single-ubi9 row says not applied"
else fail_case "(g3) summary written, single-ubi9 row says not applied"; fi

echo ""
echo "=== (h) busy-guard query failure fails closed ==="
GH_RUNS_FAIL=1 GHCR_CLEANUP_BUSY_WORKFLOWS=build.yml GITHUB_REPOSITORY=test-org/test-repo \
  run_purge --apply --package multi-ubi9 --plan-out "$PLAN"
if [ "$RC" -ne 0 ]; then pass_case "(h) non-zero exit ($RC)"; else fail_case "(h) expected non-zero exit"; fi
check "(h) no package listed" "$(grep -c '/packages/' "$STATE/gh.log" || true)" 0

# (h2) The Actions API fails only after planning, at the busy guard's last look right before a
#      package's DELETEs: fail closed there too. Nothing is deleted, every package is recorded
#      as not applied (naming why), the summary is still written, exit 1.
echo ""
echo "=== (h2) busy-guard query failure right before the DELETEs fails closed ==="
rm -f "$STATE/summary.md"
GITHUB_STEP_SUMMARY="$STATE/summary.md" GH_RUNS_FAIL_AFTER_PLAN=1 GHCR_CLEANUP_BUSY_WORKFLOWS=build.yml \
  GITHUB_REPOSITORY=test-org/test-repo \
  run_purge --apply --package multi-ubi9 --package single-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(h2) exit 1" "$RC" 1
check "(h2) planned before the failure" "$(sorted "$(plan_delete multi-ubi9)")|$(plan_delete single-ubi9)" "${MULTI_DEL}|202"
check "(h2) nothing deleted" "$(wc -l < "$STATE/deleted.log" | tr -d ' ')" 0
for p in multi-ubi9 single-ubi9; do
  check "(h2) ${p}: not applied, saying the busy guard could not tell" \
    "$(plan_field "$p" '[(.applied == null), (.not_applied // "" | test("could not tell"))] | map(tostring) | join(" ")')" \
    "true true"
done
check_grep "(h2) gh's error is reported" "busy guard \(build\.yml\):.*HTTP 500"
if grep -qE '^\| multi-ubi9 \| ok \|.*\| 0 \(not applied\) \|' "$STATE/summary.md" 2>/dev/null; then
  pass_case "(h2) summary written, multi-ubi9 row says not applied"
else fail_case "(h2) summary written, multi-ubi9 row says not applied"; fi

# ---------------------------------------------------------------------------
# (u) The default-branch guard (review 5002048819). The repo pins are read once, from the
#     checkout (its HEAD: the stub git's $PIN_HEAD). A merge to the default branch while the
#     run applies can pin a digest it is about to delete, so right before each package's
#     DELETEs (just before the busy guard's last look) --apply reads the default branch's
#     head. If it moved, the compare must show the head strictly ahead and no file the pin
#     scan reads (images/*/Containerfile, docker-bake.hcl) changed, or that package and the
#     rest are not applied: exit 0 with a ::notice:: when the pins changed (or may have: the
#     next run re-plans), exit 1 when the API cannot answer.
# ---------------------------------------------------------------------------
# u_apply: --apply as the workflow runs it (busy guard and default-branch guard on).
u_apply() {
  GHCR_CLEANUP_BUSY_WORKFLOWS=build.yml GITHUB_REPOSITORY=test-org/test-repo \
    run_purge --apply --package multi-ubi9 --package single --package single-ubi9 --keep-superseded 0 --plan-out "$PLAN"
}
heads_read() { grep -cxF "api repos/test-org/test-repo/commits?per_page=1" "$STATE/gh.log" || true; }
compares() { grep -cxF "api repos/test-org/test-repo/compare/${PIN_HEAD}...${NEW_HEAD}" "$STATE/gh.log" || true; }
all_deleted() { echo "$(sorted "$(deleted_ids multi-ubi9)")|$(deleted_ids single)|$(deleted_ids single-ubi9)"; }
ALL_DEL="${MULTI_DEL}|302|202"
# u_not_applied <label> <ERE> <pkg>...: each <pkg> has no `applied` and a not_applied reason
# matching <ERE>.
u_not_applied() {
  local label=$1 re=$2 p
  shift 2
  for p in "$@"; do
    check "${label}: ${p} not applied, the reason matching /${re}/" \
      "$(jq -r --arg p "$p" --arg re "$re" '.packages[] | select(.package == $p)
           | [(.applied == null), (.not_applied // "" | test($re))] | map(tostring) | join(" ")' "$PLAN" 2> /dev/null || true)" \
      "true true"
  done
}
echo ""
echo "=== (u1) the default branch has not moved ==="
u_apply
check "(u1) exit 0, every package applied" "$RC $(all_deleted)" "0 $ALL_DEL"
check "(u1) its head read once per package (before its DELETEs), no compare" "$(heads_read) $(compares)" "3 0"
check "(u1) the checkout's HEAD read once, before anything was listed" \
  "$(grep -c '^git rev-parse' "$STATE/calls.log") $(grep -n '' "$STATE/calls.log" | grep -m1 -E '^[0-9]+:git ' | cut -d: -f1)" "1 1"

echo ""
echo "=== (u2) a merge changed a pin file before the first package's DELETEs ==="
rm -f "$STATE/summary.md"
GITHUB_STEP_SUMMARY="$STATE/summary.md" GH_HEAD="$NEW_HEAD" \
  GH_COMPARE_FILES="README.md images/chain-ubi9/Containerfile" u_apply
check "(u2) exit 0, nothing deleted" "$RC $(wc -l < "$STATE/deleted.log" | tr -d ' ')" "0 0"
u_not_applied "(u2)" "${NEW_HEAD}.*images/chain-ubi9/Containerfile" multi-ubi9 single single-ubi9
check_grep "(u2) a ::notice:: names the new head and the pin file" \
  "^::notice::GHCR cleanup stopped before deleting from multi-ubi9: .*${NEW_HEAD}.*images/chain-ubi9/Containerfile"
check "(u2) the guard's head read and compare are the run's last calls: the busy guard's last look never came" \
  "$(calls_before multi-ubi9 1)|$(grep -c 'runs?status=' "$STATE/gh.log" || true)|$(tail -n 2 "$STATE/calls.log" | paste -sd'|' -)" \
  "|5|${HEAD_LOOK}|gh api repos/test-org/test-repo/compare/${PIN_HEAD}...${NEW_HEAD}"
if grep -qE "^\| single-ubi9 \| ok \|.*\| 0 \(not applied\) \| .*${NEW_HEAD}" "$STATE/summary.md" 2>/dev/null; then
  pass_case "(u2) summary written, single-ubi9 row says not applied and why"
else fail_case "(u2) summary written, single-ubi9 row says not applied and why"; fi

echo ""
echo "=== (u2) a merge changes docker-bake.hcl after the first package's DELETEs ==="
GH_HEAD="$NEW_HEAD" GH_HEAD_AFTER_DELETE=1 GH_COMPARE_FILES="docker-bake.hcl" u_apply
check "(u2) mid-run: exit 0, multi-ubi9 applied, nothing after it" "$RC $(all_deleted)" "0 ${MULTI_DEL}||"
u_not_applied "(u2) mid-run" "${NEW_HEAD}.*docker-bake\.hcl" single single-ubi9
check "(u2) mid-run: multi-ubi9's verify passed" "$(plan_field multi-ubi9 .applied.verify)" ok

echo ""
echo "=== (u3) the default branch moved, but no pin file changed ==="
GH_HEAD="$NEW_HEAD" GH_COMPARE_FILES="README.md docs/docker-bake.hcl images/multi-ubi9/image.yaml images/multi-ubi9/Containerfile.bak .github/workflows/build.yml images/chain-ubi9/README.md:images/chain-ubi9/NOTES.md" \
  u_apply
check "(u3) exit 0, every package applied" "$RC $(all_deleted)" "0 $ALL_DEL"
check "(u3) one head read and one compare per package" "$(heads_read) $(compares)" "3 3"
check "(u3) the head, the compare, then the five status queries are the last calls before the first DELETE" \
  "$(calls_before multi-ubi9 7)" \
  "${HEAD_LOOK}"$'\n'"gh api repos/test-org/test-repo/compare/${PIN_HEAD}...${NEW_HEAD}"$'\n'"${LOOK}"

echo ""
echo "=== (u4) the default branch's head cannot be read ==="
GH_HEAD_FAIL=1 u_apply
check "(u4) exit 1, nothing deleted" "$RC $(wc -l < "$STATE/deleted.log" | tr -d ' ')" "1 0"
u_not_applied "(u4)" "cannot read the default branch's head" multi-ubi9 single single-ubi9
check_grep "(u4) gh's error is reported" "default-branch guard: cannot read the default branch's head: .*HTTP 500"
GH_HEAD_BAD=1 u_apply
check "(u4) a head answer without a commit sha: exit 1, nothing deleted" \
  "$RC $(wc -l < "$STATE/deleted.log" | tr -d ' ')" "1 0"
# A one-off error stops the run there: the packages after it are not applied, although their
# own head reads would have answered (the stub fails only the <n>th read).
GH_HEAD_FAIL_AT=1 u_apply
check "(u4) one failed head read before the first package: exit 1, nothing deleted, the head read once" \
  "$RC $(wc -l < "$STATE/deleted.log" | tr -d ' ') $(heads_read)" "1 0 1"
u_not_applied "(u4) one failed head read" "cannot read the default branch's head" multi-ubi9 single single-ubi9
GH_HEAD_FAIL_AT=2 u_apply
check "(u4) one failed head read after multi-ubi9: exit 1, multi-ubi9 applied, nothing after it" \
  "$RC $(all_deleted) $(heads_read)" "1 ${MULTI_DEL}|| 2"
u_not_applied "(u4) one failed head read after multi-ubi9" "cannot read the default branch's head" single single-ubi9

echo ""
echo "=== (u5) the default branch moved and the compare fails ==="
GH_HEAD="$NEW_HEAD" GH_COMPARE_FAIL=1 u_apply
check "(u5) exit 1, nothing deleted" "$RC $(wc -l < "$STATE/deleted.log" | tr -d ' ')" "1 0"
u_not_applied "(u5)" "${NEW_HEAD}.*comparison cannot be read" multi-ubi9 single single-ubi9

echo ""
echo "=== (u6) the pins may have changed: rewritten history, a renamed pin file, the 300-file cap ==="
GH_HEAD="$NEW_HEAD" GH_COMPARE_STATUS=diverged GH_COMPARE_FILES="README.md" u_apply
check "(u6) not ahead (diverged): exit 0, nothing deleted" "$RC $(wc -l < "$STATE/deleted.log" | tr -d ' ')" "0 0"
u_not_applied "(u6) diverged" "${NEW_HEAD}.*diverged" multi-ubi9
GH_HEAD="$NEW_HEAD" GH_COMPARE_FILES="images/chain-ubi9/Containerfile:attic/chain-ubi9.Containerfile" u_apply
check "(u6) a pin file renamed away: exit 0, nothing deleted" "$RC $(wc -l < "$STATE/deleted.log" | tr -d ' ')" "0 0"
u_not_applied "(u6) renamed" "${NEW_HEAD}.*images/chain-ubi9/Containerfile" multi-ubi9
GH_HEAD="$NEW_HEAD" GH_COMPARE_NOISE=300 u_apply
check "(u6) 300 files changed (the API lists no more): exit 0, nothing deleted" \
  "$RC $(wc -l < "$STATE/deleted.log" | tr -d ' ')" "0 0"
u_not_applied "(u6) 300 files" "${NEW_HEAD}.*300 files" multi-ubi9
GH_HEAD="$NEW_HEAD" GH_COMPARE_NOISE=299 u_apply
check "(u6) control: 299 unrelated files: exit 0, every package applied" "$RC $(all_deleted)" "0 $ALL_DEL"

echo ""
echo "=== (u7) the guard is --apply only; a checkout without HEAD is a setup error ==="
GIT_HEAD_FAIL=1 u_apply
check "(u7) --apply, HEAD cannot be read: exit 2 before any gh or crane call" \
  "$RC $(cat "$STATE/gh.log" "$STATE/crane.log" | wc -l | tr -d ' ')" "2 0"
check_grep "(u7) ... saying why" "^ERROR: .*HEAD"
GHCR_CLEANUP_BUSY_WORKFLOWS=build.yml GITHUB_REPOSITORY=test-org/test-repo \
  run_purge --package multi-ubi9 --package single --package single-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(u7) a dry-run with the workflow's variables: exit 0, no git call, no head read" \
  "$RC $(grep -c '^git ' "$STATE/calls.log" || true) $(heads_read)" "0 0 0"

# ---------------------------------------------------------------------------
# (i) Circuit breaker.
# ---------------------------------------------------------------------------
echo ""
echo "=== (i) --max-delete 3 trips the breaker ==="
run_purge --apply --package multi-ubi9 --keep-superseded 0 --max-delete 3 --plan-out "$PLAN"
check "(i) exit 1" "$RC" 1
check "(i) multi-ubi9 aborts" "$(plan_field multi-ubi9 .status)" abort
check "(i) nothing deleted" "$(wc -l < "$STATE/deleted.log" | tr -d ' ')" 0
check_grep "(i) reason names the breaker" "max-delete|max_delete"

# ---------------------------------------------------------------------------
# (j) Tag moved between plan and apply: that package is skipped, others still apply.
# ---------------------------------------------------------------------------
echo ""
echo "=== (j) tag moved between plan and apply ==="
CRANE_MOVE_TAG="multi-ubi9:latest=$(D 105)" run_purge --apply --package multi-ubi9 --package single-ubi9 \
  --keep-superseded 0 --plan-out "$PLAN"
check "(j) exit 1" "$RC" 1
check "(j) multi-ubi9: nothing deleted" "$(deleted_ids multi-ubi9)" ""
check "(j) single-ubi9 still applied" "$(deleted_ids single-ubi9)" 202
check_grep "(j) says the tags changed" "multi-ubi9.*(tag|tags) (changed|moved)"

# A jq that cannot read its input stops the package; it never reads as "nothing found". The
# stub jq below is the real jq ($REAL_JQ), except that a call of the script whose arguments
# (joined by blanks) match the ERE $JQ_FAIL_RE fails as jq does on unreadable input (exit 5),
# once $JQ_FAIL_AFTER, if set, is a non-empty file: the plan (written once planning is done)
# or the gh stub's deleted.log (once a version was deleted). The stubs' own jq calls (on the
# fixtures) always run. Its message never repeats the arguments, so a reason that quotes it
# cannot match the ERE in turn.
JQFAIL="$SANDBOX/jqfail"; mkdir -p "$JQFAIL"
cat > "$JQFAIL/jq" <<'STUB'
#!/usr/bin/env bash
case "$*" in *"$STUB_FIXTURES"*) exec "$REAL_JQ" "$@" ;; esac
if [[ "$*" =~ $JQ_FAIL_RE ]] && { [ -z "${JQ_FAIL_AFTER:-}" ] || [ -s "$JQ_FAIL_AFTER" ]; }; then
  echo "jq: error (stub): cannot read the input" >&2
  exit 5
fi
exec "$REAL_JQ" "$@"
STUB
chmod +x "$JQFAIL/jq"
REAL_JQ_BIN=$(type -P jq)
# jq_fail <ERE> <file, or '' for always> <run_purge args...>
jq_fail() {
  local re=$1 after=$2
  shift 2
  REAL_JQ="$REAL_JQ_BIN" JQ_FAIL_RE="$re" JQ_FAIL_AFTER="$after" PATH="$JQFAIL:$PATH" run_purge "$@"
}

# (j2) The pre-delete checks fail closed: when the tag comparison or the plan's delete list
#      cannot be read, the package is aborted before any DELETE. The comparison used to put
#      two `$(jq ...)` outputs side by side, so two failed reads compared equal ("unchanged")
#      and the DELETEs went ahead; a delete list jq could not read deleted nothing yet left the
#      package "ok" (exit 0).
for jc in 'the pre-delete tag comparison@@/tags\.(now\.)?json( |$)@@cannot compare the tags' \
          "the plan's delete list@@^-r \\.delete\\[\\] @@cannot read the plan's deletions"; do
  what=${jc%%@@*}; re=${jc#*@@}; re=${re%%@@*}; msg=${jc##*@@}
  echo ""
  echo "=== (j2) jq cannot read ${what} ==="
  jq_fail "$re" "$PLAN" --apply --package multi-ubi9 --package single-ubi9 --keep-superseded 0 --plan-out "$PLAN"
  check "(j2) ${what}: exit 1, nothing deleted" "$RC $(wc -l < "$STATE/deleted.log" | tr -d ' ')" "1 0"
  check "(j2) ${what}: both packages aborted, saying why" \
    "$(jq -r --arg m "$msg" '[.packages[] | "\(.package) \(.status) \(.reason // "" | contains($m))"] | join(" ")' \
        "$PLAN" 2> /dev/null || true)" "multi-ubi9 abort true single-ubi9 abort true"
done

# (j3) A registry tag that cannot be recorded aborts the package: the jq that adds it to the
#      tag map used to fail unnoticed, so tag 0.9 dropped out of the roots and 105 (which only
#      that tag keeps) was deleted with its children.
echo ""
echo "=== (j3) jq cannot record a registry tag ==="
jq_fail '^-nc --arg t 0\.9 ' "" --apply --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(j3) exit 1, nothing deleted (105, tagged 0.9, survives)" "$RC $(wc -l < "$STATE/deleted.log" | tr -d ' ')" "1 0"
check "(j3) multi-ubi9 aborts: its registry tags cannot be resolved" \
  "$(plan_field multi-ubi9 '"\(.status) \(.reason // "" | startswith("cannot resolve registry tags"))"')" "abort true"

# ---------------------------------------------------------------------------
# (k) DELETE failures: recorded, processing continues, exit non-zero; children of a failed
#     parent are not deleted (the parent stays whole).
# ---------------------------------------------------------------------------
echo ""
echo "=== (k) DELETE 403 on a leaf ==="
GH_FAIL_DELETE_IDS=114 run_purge --apply --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(k) exit 1" "$RC" 1
check "(k) the other six deleted" "$(sorted "$(deleted_ids multi-ubi9)")" "108 109 110 111 118 119"
check_grep "(k) failure reported with the version id" "114.*(403|Forbidden)"

echo ""
echo "=== (k2) DELETE 403 on a parent keeps its children ==="
GH_FAIL_DELETE_IDS=118 run_purge --apply --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(k2) exit 1" "$RC" 1
check "(k2) 119 (child of failed 118) not deleted" "$(sorted "$(deleted_ids multi-ubi9)")" "108 109 110 111 114"
check "(k2) plan records 118 failed and 119 skipped" \
  "$(plan_field multi-ubi9 '[(.applied.failed | map(.id)), .applied.skipped] | map(map(tostring) | join(",")) | join(" ")')" "118 119"

# ---------------------------------------------------------------------------
# (l) Post-apply verify failure prints restore commands and exits non-zero.
# ---------------------------------------------------------------------------
echo ""
echo "=== (l) post-apply verify failure ==="
CRANE_VERIFY_FAIL="$(D 103)" run_purge --apply --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(l) exit 1" "$RC" 1
check "(l) verify recorded as failed" "$(plan_field multi-ubi9 .applied.verify)" failed
check_grep "(l) restore command printed" "gh api -X POST /orgs/test-org/packages/container/multi-ubi9/versions/108/restore"

# Verify walks the repo-pinned roots too, not only the tagged ones: 112 is pinned by
# images/chain-ubi9/Containerfile, 113 is its child.
for vc in "112:the repo-pinned root" "113:the child of the repo-pinned root"; do
  v=${vc%%:*}
  echo ""
  echo "=== (l2) post-apply verify fails on ${vc#*:} ${v} ==="
  CRANE_VERIFY_FAIL="$(D "$v")" run_purge --apply --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
  check "(l2) ${v}: exit 1" "$RC" 1
  check "(l2) ${v}: verify recorded as failed" "$(plan_field multi-ubi9 .applied.verify)" failed
  check_grep "(l2) ${v}: the missing digest is named" "VERIFY FAILED multi-ubi9: $(D "$v")"
  check_grep "(l2) ${v}: restore command printed" "gh api -X POST /orgs/test-org/packages/container/multi-ubi9/versions/108/restore"
done

# ---------------------------------------------------------------------------
# (l6) A package that fails its post-apply verify stops the run: the plan is saved, the
#      packages after it are not applied (recorded as such), the summary is still written,
#      and the run exits 1.
# ---------------------------------------------------------------------------
echo ""
echo "=== (l6) a verify failure stops the packages after it ==="
rm -f "$STATE/summary.md"
GITHUB_STEP_SUMMARY="$STATE/summary.md" GH_SNAPSHOT_PLAN="$PLAN" CRANE_VERIFY_FAIL="$(D 103)" \
  run_purge --apply --package multi-ubi9 --package single --package single-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(l6) exit 1" "$RC" 1
check "(l6) multi-ubi9: 7 deleted, verify failed" \
  "$(plan_field multi-ubi9 '"\(.applied.deleted | length) \(.applied.verify)"')" "7 failed"
check "(l6) nothing deleted from the packages after it" "$(deleted_ids single)|$(deleted_ids single-ubi9)" "|"
for p in single single-ubi9; do
  check "(l6) ${p}: no applied, not_applied names multi-ubi9's verify failure" \
    "$(plan_field "$p" '[(.applied == null), (.not_applied // "" | test("verify failed.*multi-ubi9"))] | map(tostring) | join(" ")')" \
    "true true"
  if grep -qE "^\| ${p} \| ok \|.*\| 0 \(not applied\) \| .*verify failed.*multi-ubi9" "$STATE/summary.md" 2>/dev/null; then
    pass_case "(l6) ${p}: summary row says not applied and why"
  else fail_case "(l6) ${p}: summary row says not applied and why ($(grep "^| ${p} " "$STATE/summary.md" 2>/dev/null))"; fi
done
check_grep "(l6) restore command printed for multi-ubi9" "gh api -X POST /orgs/test-org/packages/container/multi-ubi9/versions/108/restore"
check_grep "(l6) the log says why the rest was not applied" "NOT APPLIED single-ubi9: .*verify failed.*multi-ubi9"

# ---------------------------------------------------------------------------
# (l3) Post-apply verify checks the tags as they are NOW, not as they were planned: a tag that
#      moved after the pre-delete check to a new index (130, pushed after planning, so not in
#      the listing) that reuses deleted child 109 fails the verify. So does a tag that is gone
#      (0.9 removed after the pre-delete check), and a tag listing that fails.
# ---------------------------------------------------------------------------
idx multi-ubi9 130 102=linux/amd64 109=linux/arm64   # a manifest in the registry, not in the listing
echo ""
echo "=== (l3) a tag moved after the pre-delete check to an index that reuses a deleted child ==="
CRANE_MOVE_TAG="multi-ubi9:latest=$(D 130)" CRANE_MOVE_TAG_AT=3 \
  run_purge --apply --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(l3) the pre-delete tag check passed: all 7 deleted" "$(sorted "$(deleted_ids multi-ubi9)")" "$MULTI_DEL"
check "(l3) verify re-resolved the tag (3rd crane digest of latest)" \
  "$(grep -cxF "digest ghcr.io/${ORG}/multi-ubi9:latest" "$STATE/crane.log" || true)" 3
check "(l3) exit 1" "$RC" 1
check "(l3) verify recorded as failed" "$(plan_field multi-ubi9 .applied.verify)" failed
check_grep "(l3) the deleted child the moved tag now needs is named" "VERIFY FAILED multi-ubi9: $(D 109)"
check_grep "(l3) restore command printed" "gh api -X POST /orgs/test-org/packages/container/multi-ubi9/versions/109/restore"

echo ""
echo "=== (l4) a tag removed after the pre-delete check ==="
CRANE_DROP_TAG="multi-ubi9:0.9" CRANE_DROP_TAG_AT=3 \
  run_purge --apply --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(l4) all 7 deleted" "$(sorted "$(deleted_ids multi-ubi9)")" "$MULTI_DEL"
check "(l4) exit 1" "$RC" 1
check "(l4) verify recorded as failed" "$(plan_field multi-ubi9 .applied.verify)" failed
check_grep "(l4) the missing tag is named with its planned digest" "VERIFY FAILED multi-ubi9: tag 0\.9 \(was $(D 105)\) is gone"
check_grep "(l4) restore command printed" "gh api -X POST /orgs/test-org/packages/container/multi-ubi9/versions/108/restore"

echo ""
echo "=== (l5) the tag listing fails at verify ==="
CRANE_LS_FAIL_AT=3 run_purge --apply --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(l5) all 7 deleted" "$(sorted "$(deleted_ids multi-ubi9)")" "$MULTI_DEL"
check "(l5) exit 1" "$RC" 1
check "(l5) verify recorded as failed" "$(plan_field multi-ubi9 .applied.verify)" failed
check_grep "(l5) says the tags could not be re-listed" "VERIFY FAILED multi-ubi9: cannot re-list its tags"

# (l7) Verify follows .subject links, not only index children: the tag moved after the
#      pre-delete check to a referrer (131, pushed after planning, so not in the listing)
#      whose subject is index 108, which the plan deletes. 131 itself resolves; only the walk
#      from 131 to its subject finds the deleted 108.
img multi-ubi9 131 108   # a manifest in the registry, not in the listing
echo ""
echo "=== (l7) a tag moved after the pre-delete check to a referrer of a deleted index ==="
CRANE_MOVE_TAG="multi-ubi9:latest=$(D 131)" CRANE_MOVE_TAG_AT=3 \
  run_purge --apply --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(l7) the pre-delete tag check passed: all 7 deleted" "$(sorted "$(deleted_ids multi-ubi9)")" "$MULTI_DEL"
check "(l7) exit 1" "$RC" 1
check "(l7) verify recorded as failed" "$(plan_field multi-ubi9 .applied.verify)" failed
check_grep "(l7) the deleted subject the moved tag now needs is named" "VERIFY FAILED multi-ubi9: $(D 108)"
check_grep "(l7) restore command printed" "gh api -X POST /orgs/test-org/packages/container/multi-ubi9/versions/108/restore"
rm -f "$FIX/multi-ubi9/manifests/$(hex "$(D 130)").json" "$FIX/multi-ubi9/manifests/$(hex "$(D 131)").json"

# (l8) Verify reads every manifest it walks strictly. A body that is not JSON, not one JSON
#      object, with a manifests that is not a list of descriptors or a subject that is not a
#      descriptor, or that names a reference which is not a digest fails the verify, like a
#      manifest that does not resolve, and the packages after it are not applied. jq's error
#      used to be swallowed (a process substitution, 2> /dev/null): the walk just stopped
#      there and the verify passed. (An empty digest even crashed the script mid-verify.)
printf '<html>rate limited</html>\n' > "$STATE/body.html"
printf '[]\n' > "$STATE/body.array"
printf 'null\n' > "$STATE/body.null"
: > "$STATE/body.empty"
printf '{"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json", "manifests": [{"digest": ""}]}\n' \
  > "$STATE/body.badref"
OCI_INDEX='"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json"'
OCI_MANIFEST='"schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json"'
printf '{%s, "manifests": "%s"}\n' "$OCI_INDEX" "$(D 104)" > "$STATE/body.mstring"
printf '{%s, "manifests": [{"mediaType": "application/vnd.oci.image.manifest.v1+json"}]}\n' "$OCI_INDEX" \
  > "$STATE/body.nodigest"
printf '{%s, "manifests": [{"digest": null}]}\n' "$OCI_INDEX" > "$STATE/body.nulldigest"
printf '{%s, "manifests": ["%s"]}\n' "$OCI_INDEX" "$(D 104)" > "$STATE/body.bareref"
printf '{%s, "subject": "%s"}\n' "$OCI_MANIFEST" "$(D 104)" > "$STATE/body.substring"
printf '{%s, "subject": {}}\n' "$OCI_MANIFEST" > "$STATE/body.subempty"
printf '{%s, "manifests": [{"digest": "%s\\n"}]}\n' "$OCI_INDEX" "$(D 102)" > "$STATE/body.nlref"
for vc in "103:html:a body that is not JSON" "101:array:a JSON array" "101:null:JSON null" \
          "101:nlref:an index whose child digest ends in a newline" \
          "102:empty:an empty body" "101:badref:an index whose child digest is empty" \
          "101:mstring:an index whose manifests is a string" \
          "101:nodigest:an index whose child has no digest" \
          "101:nulldigest:an index whose child digest is null" \
          "101:bareref:an index whose child is a bare string" \
          "101:substring:a manifest whose subject is a string" \
          "101:subempty:a manifest whose subject has no digest"; do
  v=${vc%%:*}; body=${vc#*:}; body=${body%%:*}; what=${vc#*:*:}
  echo ""
  echo "=== (l8) post-apply verify: crane manifest $(D "$v") returns ${what} ==="
  CRANE_VERIFY_BODY="$(D "$v")=$STATE/body.${body}" run_purge --apply --package multi-ubi9 --package single \
    --package single-ubi9 --keep-superseded 0 --plan-out "$PLAN"
  check "(l8) ${what}: exit 1, multi-ubi9's verify failed" "$RC $(plan_field multi-ubi9 .applied.verify)" "1 failed"
  check_grep "(l8) ${what}: VERIFY FAILED names $(D "$v")" "VERIFY FAILED multi-ubi9: $(D "$v"): "
  check "(l8) ${what}: the packages after it are not applied" \
    "$(deleted_ids single)|$(deleted_ids single-ubi9)|$(plan_field single '.not_applied // "" | test("verify failed.*multi-ubi9")')|$(plan_field single-ubi9 '.not_applied // "" | test("verify failed.*multi-ubi9")')" \
    "||true|true"
  check_grep "(l8) ${what}: restore command printed" "gh api -X POST /orgs/test-org/packages/container/multi-ubi9/versions/108/restore"
done

# (l9) Verify's own reads fail closed too: when jq cannot compare the tags with the plan's,
#      read the current tag targets, or read the plan's tagged and pinned roots, the verify
#      fails. Each used to come back empty: no tag "gone", no root to walk, verify ok.
for jc in 'compare its tags with the plan@@--slurpfile now ' \
          'read its current tag targets@@^-r \.\[\] .*/tags\.after\.json$' \
          "read the plan's tagged and pinned roots@@select\\(\\.why == \"tagged\" or \\.why == \"pinned\"\\)"; do
  what=${jc%%@@*}; re=${jc#*@@}
  echo ""
  echo "=== (l9) post-apply verify: jq cannot ${what} ==="
  jq_fail "$re" "$STATE/deleted.log" --apply --package multi-ubi9 --package single --package single-ubi9 \
    --keep-superseded 0 --plan-out "$PLAN"
  check "(l9) cannot ${what}: all 7 deleted, then exit 1, verify failed" \
    "$(sorted "$(deleted_ids multi-ubi9)") $RC $(plan_field multi-ubi9 .applied.verify)" "$MULTI_DEL 1 failed"
  check_grep "(l9) cannot ${what}: VERIFY FAILED says so" "VERIFY FAILED multi-ubi9: cannot ${what}"
  check "(l9) cannot ${what}: the packages after it are not applied" \
    "$(deleted_ids single)|$(deleted_ids single-ubi9)|$(plan_field single '.not_applied // "" | test("verify failed.*multi-ubi9")')" \
    "||true"
done

# ---------------------------------------------------------------------------
# (t) Planning reads every manifest as strictly as the post-delete verify (review 5003343089):
#     exactly one JSON object, its manifests absent/null or a list of descriptors, its subject
#     absent/null or a descriptor, every child and subject digest a sha256 digest. A manifest
#     the registry serves that cannot be read so aborts its package (nothing deleted, exit 1);
#     the other packages are still applied. Planning used to keep the last of several JSON
#     documents and the selector skipped references it could not read: 101's dropped children
#     (and 120, the referrer of dropped 103) were planned for deletion and deleted.
# ---------------------------------------------------------------------------
KIDS101="{\"digest\": \"$(D 102)\"}, {\"digest\": \"$(D 103)\"}, {\"digest\": \"$(D 104)\"}"
printf '{%s, "manifests": [%s]}\n{%s, "manifests": [{"digest": "%s"}]}\n' "$OCI_INDEX" "$KIDS101" "$OCI_INDEX" "$(D 102)" \
  > "$STATE/plan.two"
printf '{%s, "manifests": "%s"}\n' "$OCI_INDEX" "$(D 102)" > "$STATE/plan.mstring"
printf '{%s, "manifests": [{"digest": "%s"}, {"mediaType": "application/vnd.oci.image.manifest.v1+json"}, {"digest": "%s"}]}\n' \
  "$OCI_INDEX" "$(D 102)" "$(D 104)" > "$STATE/plan.nodigest"
printf '{%s, "subject": "%s"}\n' "$OCI_MANIFEST" "$(D 103)" > "$STATE/plan.substring"
printf '{%s, "manifests": [{"digest": "%s"}, {"digest": "%s\\n"}, {"digest": "%s"}]}\n' \
  "$OCI_INDEX" "$(D 102)" "$(D 103)" "$(D 104)" > "$STATE/plan.nlchild"
printf '{%s, "subject": {"digest": "%s\\n"}}\n' "$OCI_MANIFEST" "$(D 103)" > "$STATE/plan.nlsubject"
for vc in "101:two:a tagged index whose body is two JSON objects, the second listing fewer children" \
          "101:mstring:a tagged index whose manifests is a string" \
          "101:nodigest:a tagged index whose child has no digest" \
          "120:substring:a referrer whose subject is a string" \
          "101:nlchild:a tagged index whose child digest ends in a newline" \
          "120:nlsubject:a referrer whose subject digest ends in a newline"; do
  v=${vc%%:*}; body=${vc#*:}; body=${body%%:*}; what=${vc#*:*:}
  echo ""
  echo "=== (t) planning: crane manifest $(D "$v") returns ${what} ==="
  CRANE_BODY="$(D "$v")=$STATE/plan.${body}" run_purge --apply --package multi-ubi9 --package single-ubi9 \
    --keep-superseded 0 --plan-out "$PLAN"
  check "(t) ${what}: exit 1" "$RC" 1
  check "(t) ${what}: multi-ubi9 aborts, naming the manifest it cannot read" \
    "$(plan_field multi-ubi9 '"\(.status) \(.reason // "" | startswith("cannot read manifest '"$(D "$v")"'"))"')" "abort true"
  check "(t) ${what}: nothing deleted from multi-ubi9" "$(deleted_ids multi-ubi9)" ""
  check "(t) ${what}: single-ubi9 still applied" "$(deleted_ids single-ubi9)" 202
  check_grep "(t) ${what}: ABORT line says nothing was deleted" "^ABORT multi-ubi9: cannot read manifest $(D "$v"): .*nothing deleted"
done

# ---------------------------------------------------------------------------
# (m) Usage errors exit 2 before any API call.
# ---------------------------------------------------------------------------
echo ""
echo "=== (m) usage errors ==="
for args in "--package fhir-jit" "--package docs-only-ubi9" "--min-age-days 0" "--max-delete x" "--bogus"; do
  # shellcheck disable=SC2086  # word-splitting the case's arguments is intended
  run_purge $args
  check "(m) '${args}' exits 2" "$RC" 2
  check "(m) '${args}' makes no gh call" "$(wc -l < "$STATE/gh.log" | tr -d ' ')" 0
done

run_purge --package ""
check "(m) '--package \"\"' exits 2" "$RC" 2

echo ""
echo "=== (m6) image.yaml name: differing from its directory is a config error ==="
image_dir legacy-dir other-ubi9
run_purge --package multi-ubi9
check "(m6) exits 2" "$RC" 2
check "(m6) makes no gh call" "$(wc -l < "$STATE/gh.log" | tr -d ' ')" 0
check_grep "(m6) names the file and both names" "legacy-dir/image.yaml.*other-ubi9.*legacy-dir"
rm -rf "$REPO/images/legacy-dir"

# ---------------------------------------------------------------------------
# (v) Deleting only from .github/workflows/ghcr-cleanup.yml. Builds wait only for runs of that
#     workflow (the GHCR publish lock), so a delete from anywhere else, e.g. a laptop, is
#     invisible to them, and without GHCR_CLEANUP_BUSY_WORKFLOWS it would not look for builds
#     either. --apply needs GHCR_CLEANUP_BUSY_WORKFLOWS, GITHUB_REPOSITORY and a
#     GITHUB_WORKFLOW_REF naming that repository's .github/workflows/ghcr-cleanup.yml (GitHub
#     sets it to <owner>/<repo>/.github/workflows/<file>@<ref>). Without them it is a usage
#     error (exit 2) before any gh or crane call. The override is unset here; a dry-run is
#     allowed anywhere.
# ---------------------------------------------------------------------------
V_BUSY=build.yml V_REPO=test-org/test-repo
V_REF="test-org/test-repo/.github/workflows/ghcr-cleanup.yml@refs/heads/main"
# v_apply <busy workflows> <repository> <workflow ref> [<override>]: --apply on multi-ubi9.
v_apply() {
  GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW="${4:-}" GHCR_CLEANUP_BUSY_WORKFLOWS="$1" \
    GITHUB_REPOSITORY="$2" GITHUB_WORKFLOW_REF="$3" \
    run_purge --apply --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
}
# v_refused <label>: the last v_apply was refused as a usage error, before any API call.
v_refused() {
  check "(v) $1: exit 2" "$RC" 2
  check "(v) $1: no gh or crane call, nothing deleted" \
    "$(cat "$STATE/gh.log" "$STATE/crane.log" | wc -l | tr -d ' ') $(wc -l < "$STATE/deleted.log" | tr -d ' ')" "0 0"
  check_grep "(v) $1: the error says --apply deletes only in a ghcr-cleanup.yml run" \
    "^ERROR: --apply deletes only in a run of \.github/workflows/ghcr-cleanup\.yml"
}
echo ""
echo "=== (v) --apply outside the ghcr-cleanup.yml workflow is refused ==="
v_apply "" "" "";                  v_refused "none of the three set (a local run)"
v_apply "" "$V_REPO" "$V_REF";     v_refused "no GHCR_CLEANUP_BUSY_WORKFLOWS"
v_apply "$V_BUSY" "" "$V_REF";     v_refused "no GITHUB_REPOSITORY"
v_apply "$V_BUSY" "$V_REPO" "";    v_refused "no GITHUB_WORKFLOW_REF"
for ref in "test-org/test-repo/.github/workflows/build.yml@refs/heads/main" \
           "test-org/test-repo/.github/workflows/old-ghcr-cleanup.yml@refs/heads/main" \
           "test-org/test-repo/.github/workflows/ghcr-cleanup.yaml@refs/heads/main" \
           "other-org/test-repo/.github/workflows/ghcr-cleanup.yml@refs/heads/main" \
           "x/test-org/test-repo/.github/workflows/ghcr-cleanup.yml@refs/heads/main" \
           "test-org/test-repo/.github/workflows/ghcr-cleanup.yml" \
           "test-org/test-repo/.github/workflows/ghcr-cleanup.yml@" \
           "test-org/test-repo/.github/workflows/GHCR-Cleanup.yml@refs/heads/main" \
           "test-org/test-repo/.github/workflows/ghcr-cleanup.YML@refs/heads/main" \
           "test-org/test-repo/.GitHub/workflows/ghcr-cleanup.yml@refs/heads/main"; do
  v_apply "$V_BUSY" "$V_REPO" "$ref"; v_refused "GITHUB_WORKFLOW_REF=${ref}"
done
v_apply "" "" "" true;             v_refused "the override set to 'true' (only 1 counts)"

v_apply "$V_BUSY" "$V_REPO" "$V_REF"
check "(v) in a ghcr-cleanup.yml run (all three set): exit 0" "$RC" 0
check "(v) ... deletes the plan" "$(sorted "$(deleted_ids multi-ubi9)")" "$MULTI_DEL"
check "(v) ... after both busy-guard looks (before listing, before the DELETEs)" \
  "$(grep -c '^api repos/test-org/test-repo/actions/workflows/build.yml/runs?status=' "$STATE/gh.log" || true)" 10
v_apply "$V_BUSY" "Test-Org/Test-Repo" "$V_REF"
check "(v) the repository in GITHUB_WORKFLOW_REF is matched case-insensitively, as GitHub names it" \
  "$RC $(sorted "$(deleted_ids multi-ubi9)")" "0 $MULTI_DEL"
v_apply "" "" "" 1
check "(v) the test-only override GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW=1 lets --apply run" \
  "$RC $(sorted "$(deleted_ids multi-ubi9)")" "0 $MULTI_DEL"
check_grep "(v) ... and says so" "GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW=1.*test"
GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW="" run_purge --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(v) a dry-run outside the workflow still plans (exit 0, nothing deleted)" \
  "$RC $(sorted "$(plan_delete multi-ubi9)") $(wc -l < "$STATE/deleted.log" | tr -d ' ')" "0 $MULTI_DEL 0"
check "(v) no workflow, action or other file under .github sets the test-only override" \
  "$(grep -rl 'GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW' "$REPO_ROOT/.github" || true)" ""

# ---------------------------------------------------------------------------
# (p) A repo-pin read error (grep exit 2) aborts the package instead of planning without pins.
# ---------------------------------------------------------------------------
echo ""
echo "=== (p) unreadable repo pins fail closed ==="
GREPFAIL="$SANDBOX/grepfail"; mkdir -p "$GREPFAIL"
REAL_GREP=$(PATH=/usr/bin:/bin type -P grep)
cat > "$GREPFAIL/grep" <<STUB
#!/usr/bin/env bash
# Stub grep: the pin scan (grep -hoE ...) fails with a read error; anything else is real grep.
if [ "\${1:-}" = -hoE ]; then echo "grep: images/chain-ubi9/Containerfile: Input/output error" >&2; exit 2; fi
exec "$REAL_GREP" "\$@"
STUB
chmod +x "$GREPFAIL/grep"
PATH="$GREPFAIL:$PATH" run_purge --apply --package multi-ubi9 --keep-superseded 0 --plan-out "$PLAN"
check "(p) exit 1" "$RC" 1
check "(p) multi-ubi9 aborts" "$(plan_field multi-ubi9 .status)" abort
check "(p) nothing deleted (pinned 112/113 survive)" "$(wc -l < "$STATE/deleted.log" | tr -d ' ')" 0
check_grep "(p) reason names the pins and the read error" "multi-ubi9.*pins.*Input/output error"

# ---------------------------------------------------------------------------
# (q) A versions listing that fails with anything but HTTP 404 (a token without access to the
#     package, a server error) aborts that package and fails the run; it is not a 404 SKIP.
#     The other packages are still planned and applied.
# ---------------------------------------------------------------------------
for err in "Resource not accessible by integration (HTTP 403)" "Server Error (HTTP 500)"; do
  code=${err##*HTTP }; code=${code%)}
  echo ""
  echo "=== (q) versions listing fails with HTTP ${code} ==="
  printf 'gh: %s\n' "$err" > "$FIX/single/versions.error"
  run_purge --apply --package single --package single-ubi9 --keep-superseded 0 --plan-out "$PLAN"
  check "(q) HTTP ${code}: exit 1" "$RC" 1
  check "(q) HTTP ${code}: single aborts" "$(plan_field single .status)" abort
  check "(q) HTTP ${code}: the abort reason is gh's error" "$(plan_field single .reason | sed 's/[[:space:]]*$//')" \
    "cannot list versions: gh: ${err}"
  check "(q) HTTP ${code}: nothing deleted from single" "$(deleted_ids single)" ""
  check "(q) HTTP ${code}: no 404 ::warning:: for single" "$(grep -c '^::warning::single:' <<<"$OUTPUT" || true)" 0
  check "(q) HTTP ${code}: single-ubi9 still planned and applied" "$(deleted_ids single-ubi9)" 202
done
rm -f "$FIX/single/versions.error"

# ---------------------------------------------------------------------------
# (r) A repo pin missing from the versions listing. If the registry still serves it, the
#     listing is incomplete and the pinned image's children could be in it unprotected: the
#     package aborts, like a registry tag outside the listing. If the registry does not know
#     the digest either (MANIFEST_UNKNOWN, or a bare 404 on its manifest URL), there is
#     nothing to keep: a note, and the package is planned as usual. Any other registry error
#     cannot prove that, so the package aborts.
# ---------------------------------------------------------------------------
cp "$REPO/docker-bake.hcl" "$STATE/docker-bake.hcl.orig"
printf 'target "single-unlisted" {\n  args = { BASE_CONTAINER = "ghcr.io/%s/single-ubi9:0.1@%s" }\n}\n' \
  "$ORG" "$(D 299)" >> "$REPO/docker-bake.hcl"
# r_case <label> <expected single-ubi9 status>: --apply on single-ubi9 and its alias.
r_case() {
  run_purge --apply --package single-ubi9 --package single --keep-superseded 0 --plan-out "$PLAN"
  check "(r) $1: crane asked the registry for the unlisted pin" \
    "$(grep -cxF "manifest ghcr.io/${ORG}/single-ubi9@$(D 299)" "$STATE/crane.log" || true)" 1
  check "(r) $1: single-ubi9 $2" "$(plan_field single-ubi9 .status)" "$2"
  check "(r) $1: the alias 'single' still applied" "$(deleted_ids single)" 302
}
echo ""
echo "=== (r1) unlisted repo pin unknown to the registry (MANIFEST_UNKNOWN) ==="
r_case "MANIFEST_UNKNOWN" ok
check "(r1) exit 0" "$RC" 0
check "(r1) single-ubi9 DELETE 202" "$(deleted_ids single-ubi9)" 202
check "(r1) a note names the pin" \
  "$(plan_field single-ubi9 "[.notes[] | select(contains(\"$(D 299)\"))] | length")" 1

echo ""
echo "=== (r2) unlisted repo pin unknown to the registry (bare HTTP 404) ==="
printf '%s\n' "$(D 299)" > "$FIX/single-ubi9/http404"
r_case "bare 404" ok
check "(r2) single-ubi9 DELETE 202" "$(deleted_ids single-ubi9)" 202
rm -f "$FIX/single-ubi9/http404"

echo ""
echo "=== (r3) unlisted repo pin the registry still serves ==="
img single-ubi9 299   # a manifest in the registry, but no version in the listing
r_case "served by the registry" abort
check "(r3) exit 1" "$RC" 1
check "(r3) nothing deleted from single-ubi9" "$(deleted_ids single-ubi9)" ""
check_grep "(r3) the abort names the pin" "ABORT single-ubi9: .*repo pin.*$(D 299)"

echo ""
echo "=== (r4) unlisted repo pin, any other registry error ==="
printf '%s\n' "$(D 299)" > "$FIX/single-ubi9/unauthorized"
r_case "UNAUTHORIZED" abort
check "(r4) exit 1" "$RC" 1
check "(r4) nothing deleted from single-ubi9" "$(deleted_ids single-ubi9)" ""
check_grep "(r4) the abort names the pin and the error" "ABORT single-ubi9: .*$(D 299).*UNAUTHORIZED"
rm -f "$FIX/single-ubi9/unauthorized" "$FIX/single-ubi9/manifests/$(hex "$(D 299)").json"
mv "$STATE/docker-bake.hcl.orig" "$REPO/docker-bake.hcl"

# ---------------------------------------------------------------------------
# (s) A run killed while it rewrites the plan (SIGTERM, as for a cancelled or timed-out job)
#     leaves the previous complete plan for the upload step, never an empty or half-written one.
# ---------------------------------------------------------------------------
echo ""
echo "=== (s) SIGTERM during a plan rewrite ==="
JQKILL="$SANDBOX/jqkill"; mkdir -p "$JQKILL"
cat > "$JQKILL/jq" <<'STUB'
#!/usr/bin/env bash
# Stub jq: plan write number $JQ_KILL_AT_PLAN_WRITE (the `jq -s ... --arg org` that builds the
# plan file) prints the first half of its output, then SIGTERMs the script; anything else, and
# every other plan write, is the real jq ($REAL_JQ).
slurp=0 plan=0 prev=""
for a in "$@"; do
  if [ "$a" = -s ]; then slurp=1; fi
  if [ "$prev" = --arg ] && [ "$a" = org ]; then plan=1; fi
  prev=$a
done
if [ "$slurp$plan" = 11 ]; then
  n=$(( $(cat "$STUB_STATE/count.planwrite" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STUB_STATE/count.planwrite"
  if [ "$n" = "${JQ_KILL_AT_PLAN_WRITE:-}" ]; then
    out=$("$REAL_JQ" "$@"); printf '%s' "${out:0:$(( ${#out} / 2 ))}"
    : > "$STUB_STATE/jq-killed"; kill -TERM "$PPID"; exit 143
  fi
fi
exec "$REAL_JQ" "$@"
STUB
chmod +x "$JQKILL/jq"
rm -f "$STATE/jq-killed"
# Plan writes: 1 after planning, 2 after multi-ubi9's deletions, 3 after single-ubi9's: kill in 3.
REAL_JQ=$(type -P jq) JQ_KILL_AT_PLAN_WRITE=3 PATH="$JQKILL:$PATH" \
  run_purge --apply --package multi-ubi9 --package single-ubi9 --keep-superseded 0 --plan-out "$PLAN"
if [ -f "$STATE/jq-killed" ]; then pass_case "(s) the third plan write was killed mid-write"
else fail_case "(s) the third plan write was killed mid-write (the jq stub never fired)"; fi
check "(s) the run ends with SIGTERM's status" "$RC" 143
if jq -e '.packages | length == 2' "$PLAN" > /dev/null 2>&1; then pass_case "(s) the plan file is complete JSON"
else fail_case "(s) the plan file is complete JSON (got $(wc -c < "$PLAN" 2>/dev/null || echo no) bytes: $(head -c 80 "$PLAN" 2>/dev/null | tr '\n' ' '))"; fi
check "(s) ... the previous write: multi-ubi9's 7 deletions recorded" \
  "$(plan_field multi-ubi9 '.applied.deleted | length')" 7
check "(s) no temp file left next to the plan" \
  "$(find "$(dirname "$PLAN")" -maxdepth 1 -name "$(basename "$PLAN")?*" | wc -l | tr -d ' ')" 0

# ---------------------------------------------------------------------------
# (n) The real repo's GHCR pins are found: each ghcr.io/nq-rdl/<pkg>:<tag>@sha256 in
#     images/*/Containerfile, served as an old untagged version, is kept as pinned.
# ---------------------------------------------------------------------------
echo ""
echo "=== (n) real repo pins ==="
mapfile -t REAL_PINS < <(grep -hoE 'ghcr\.io/nq-rdl/[a-z0-9._-]+:[A-Za-z0-9_.-]+@sha256:[0-9a-f]{64}' \
  "$REPO_ROOT"/images/*/Containerfile | sed -E 's#^ghcr\.io/nq-rdl/##; s#:[^@]*@# #' | sort -u)
if [ "${#REAL_PINS[@]}" -eq 0 ]; then
  echo "SKIP: (n) no ghcr.io/nq-rdl pins in images/*/Containerfile"
else
  REAL="$SANDBOX/real"; mkdir -p "$REAL"
  cp -R "$REPO_ROOT/images" "$REAL/images"
  if [ -f "$REPO_ROOT/docker-bake.hcl" ]; then cp "$REPO_ROOT/docker-bake.hcl" "$REAL/"; fi
  # Per pinned package: a tagged manifest, each repo-pinned digest and one unpinned orphan,
  # all old and untagged except the first.
  declare -A PIN_ID=() ORPHAN_ID=()
  id=7000; pkgs=()
  while read -r pkg pin; do
    if [ -z "${ORPHAN_ID[$pkg]:-}" ]; then
      rm -rf "${FIX:?}/$pkg"
      id=$((id + 1)); verd "$pkg" "$id" "$(D "$id")" "$OLD_A" "" latest; imgd "$pkg" "$(D "$id")"
      tagmap "$pkg" "latest=$(D "$id")"
      id=$((id + 1)); verd "$pkg" "$id" "$(D "$id")" "$OLD_A"; imgd "$pkg" "$(D "$id")"
      ORPHAN_ID[$pkg]=$id; pkgs+=(--package "$pkg")
    fi
    id=$((id + 1)); verd "$pkg" "$id" "$pin" "$OLD_A"; imgd "$pkg" "$pin"
    PIN_ID["$pkg $pin"]=$id
  done < <(printf '%s\n' "${REAL_PINS[@]}")
  for pkg in "${!ORPHAN_ID[@]}"; do seal "$pkg"; done
  RUN_REPO="$REAL" GHCR_ORG=nq-rdl run_purge "${pkgs[@]}" --keep-superseded 0 --plan-out "$PLAN"
  check "(n) exit 0" "$RC" 0
  for key in "${!PIN_ID[@]}"; do
    pkg=${key%% *}
    check "(n) ${pkg}: repo pin ${key##*sha256:} kept" "$(why "$pkg" "${PIN_ID[$key]}")" pinned
  done
  for pkg in "${!ORPHAN_ID[@]}"; do
    check "(n) ${pkg}: unpinned orphan deleted" "$(plan_delete "$pkg")" "${ORPHAN_ID[$pkg]}"
  done
fi

# ---------------------------------------------------------------------------
# (o) Pure selector spot checks (fail-closed paths the fixtures above do not reach).
# ---------------------------------------------------------------------------
echo ""
echo "=== (o) selector ==="
if [ ! -f "$SELECT" ]; then
  fail_case "(o) selector not found: $SELECT"
else
  # sel <versions> <tag_digests> <manifests> -> .status + reason
  sel() {
    jq -n --argjson v "$1" --argjson t "$2" --argjson m "$3" --argjson now "$NOW" \
      '{package: "p", versions: $v, tag_digests: $t, pins: [], manifests: $m, now: $now,
        min_age_days: 30, keep_superseded: 0, max_delete: 100}' \
      | jq -c -f "$SELECT" 2>&1 || true
  }
  V1="{\"id\":1,\"name\":\"$(D 1)\",\"created_at\":\"$OLD_A\",\"updated_at\":\"$OLD_A\",\"metadata\":{\"container\":{\"tags\":[\"latest\"]}}}"
  V2="{\"id\":2,\"name\":\"$(D 2)\",\"created_at\":\"not-a-date\",\"updated_at\":null,\"metadata\":{\"container\":{\"tags\":[]}}}"
  IDX1="{\"manifests\":[{\"digest\":\"$(D 9)\"}]}"
  out=$(sel "[$V1]" "{\"latest\":\"$(D 1)\"}" "{\"$(D 1)\":$IDX1}")
  check "(o1) kept index referencing an unlisted digest aborts" "$(jq -r .status <<<"$out" 2>/dev/null)" abort
  out=$(sel "[$V1,$V2]" "{\"latest\":\"$(D 1)\"}" "{\"$(D 1)\":{},\"$(D 2)\":{}}")
  check "(o2) unparseable timestamps are treated as young (kept)" \
    "$(jq -r '[.status, (.delete | length)] | map(tostring) | join(" ")' <<<"$out" 2>/dev/null)" "ok 0"
  out=$(sel "[$V1,$V2]" "{}" "{\"$(D 1)\":{},\"$(D 2)\":null}")
  check "(o3) an unfetchable manifest aborts the package" "$(jq -r .status <<<"$out" 2>/dev/null)" abort
  out=$(sel "[$V1,{\"id\":3,\"name\":\"latest\"}]" "{}" "{\"$(D 1)\":{}}")
  check "(o4) malformed version entry aborts" "$(jq -r .status <<<"$out" 2>/dev/null)" abort
  out=$(sel "[$V1]" "{}" "{\"$(D 1)\":{}}")
  check "(o5) API-tagged version kept although the registry lists no tag" \
    "$(jq -r '[.status, .keep[0].why] | join(" ")' <<<"$out" 2>/dev/null)" "ok tagged"
  # selp <absent_pins JSON | null>: tagged 1, old untagged 2, and repo pin 3, which is not listed.
  V2OLD="{\"id\":2,\"name\":\"$(D 2)\",\"created_at\":\"$OLD_A\",\"updated_at\":\"$OLD_A\",\"metadata\":{\"container\":{\"tags\":[]}}}"
  selp() {
    jq -n --argjson v "[$V1,$V2OLD]" --arg p "$(D 3)" --argjson a "$1" --argjson now "$NOW" \
      --argjson m "{\"$(D 1)\":{},\"$(D 2)\":{}}" \
      '{package: "p", versions: $v, tag_digests: {}, pins: [$p], manifests: $m, now: $now,
        min_age_days: 30, keep_superseded: 0, max_delete: 100}
       + (if $a == null then {} else {absent_pins: $a} end)' \
      | jq -c -f "$SELECT" 2>&1 || true
  }
  out=$(selp null)
  check "(o6) an unlisted repo pin not shown absent from the registry aborts the package" \
    "$(jq -r --arg p "$(D 3)" '[.status, (.reason | contains($p))] | map(tostring) | join(" ")' <<<"$out" 2>/dev/null)" \
    "abort true"
  out=$(selp "[\"$(D 4)\"]")
  check "(o7) ... also when absent_pins lists other digests only" "$(jq -r .status <<<"$out" 2>/dev/null)" abort
  out=$(selp "[\"$(D 3)\"]")
  check "(o8) an unlisted repo pin absent from the registry is a note; the rest is planned" \
    "$(jq -r '[.status, (.notes | length), (.delete | map(.id) | join(","))] | map(tostring) | join(" ")' <<<"$out" 2>/dev/null)" \
    "ok 1 2"

  # (o9) An untagged version's age needs BOTH timestamps. If either created_at or updated_at
  # is unparseable, null or missing, the version is kept as young (fail-closed), even though
  # the other one is old: falling back to the readable one could delete a version that was
  # updated recently.
  # v2 <side> <value>: old untagged version 2 with <side> set to the JSON <value> ("absent": no key).
  v2() {
    jq -nc --arg d "$(D 2)" --arg old "$OLD_A" --arg side "$1" --arg bad "$2" \
      '{id: 2, name: $d, created_at: $old, updated_at: $old, metadata: {container: {tags: []}}}
       | if $bad == "absent" then del(.[$side]) elif $bad == "" then . else .[$side] = ($bad | fromjson) end'
  }
  # o9 <version 2>: "<status> <delete count> <why version 2 is kept>"
  o9() {
    sel "[$V1,$1]" "{\"latest\":\"$(D 1)\"}" "{\"$(D 1)\":{},\"$(D 2)\":{}}" \
      | jq -r '[.status, (.delete | length), ([.keep[] | select(.id == 2) | .why] | join(","))]
               | map(tostring) | join(" ")' 2>/dev/null
  }
  check "(o9) both timestamps old and readable: deleted" "$(o9 "$(v2 created_at "")")" "ok 1 "
  for side in created_at updated_at; do
    for bad in '"not-a-date"' '"2026-13-45T99:00:00Z"' null 42 absent; do
      check "(o9) ${side} ${bad}, the other old: kept as younger-than-min-age" \
        "$(o9 "$(v2 "$side" "$bad")")" "ok 0 younger-than-min-age"
    done
  done

  # (o10) A kept referrer keeps its .subject, and the subject's children: reachability runs
  # forward through subject links too, not only backward (referrer-of-kept). Graph, keep 1
  # superseded build:
  #   10 tagged index -> 11
  #   20 OLD untagged index -> 21, 22        the subject of referrer 30
  #   30 referrer (subject 20): young, or tagged, or (chain) subject 35 whose subject is 20
  #   40 old orphan, newer than 20: it takes the one superseded slot, so only 30 can keep 20
  #   50 older orphan: deleted
  # o10 <variant>: "<status>|<delete ids>|<id>=<why> ..." (abort: "<status>|<reason>").
  o10() {
    jq -n --arg variant "$1" --arg old "$OLD_A" --argjson now "$NOW" '
      def D: tostring | "sha256:" + ("0" * (64 - length)) + .;
      def v($id; $c; $tags): {id: $id, name: ($id | D), created_at: $c, updated_at: $c,
                              metadata: {container: {tags: $tags}}};
      def idx($kids): {manifests: [$kids[] | {digest: D}]};
      def ref($s): {subject: {digest: ($s | D)}};
      (if $variant == "young" or $variant == "chain" or $variant == "dangling"
       then "2026-12-15T00:00:00Z" else $old end) as $c30
      | (if $variant == "tagged" then ["sig"] else [] end) as $t30
      | (if $variant == "chain" then 35 elif $variant == "dangling" then 99 else 20 end) as $s30
      | {package: "p", now: $now, min_age_days: 30, keep_superseded: 1, max_delete: 100, pins: [],
         tag_digests: {latest: (10 | D)},
         versions: ([v(10; "2026-11-01T00:00:00Z"; ["latest"]), v(11; "2026-11-01T00:00:00Z"; []),
                     v(20; "2026-02-01T00:00:00Z"; []), v(21; "2026-02-01T00:00:00Z"; []),
                     v(22; "2026-02-01T00:00:00Z"; []), v(30; $c30; $t30),
                     v(40; "2026-06-01T00:00:00Z"; []), v(50; "2026-01-05T00:00:00Z"; [])]
                    + (if $variant == "chain" then [v(35; $old; [])] else [] end)),
         manifests: ({(10 | D): idx([11]), (11 | D): {}, (20 | D): idx([21, 22]), (21 | D): {},
                      (22 | D): {}, (30 | D): ref($s30), (40 | D): {}, (50 | D): {}}
                     + (if $variant == "chain" then {(35 | D): ref(20)} else {} end))}' \
      | jq -f "$SELECT" 2>&1 \
      | jq -r 'if .status == "ok"
               then "\(.status)|\(.delete | map(.id) | join(","))|\(.keep | map("\(.id)=\(.why)") | join(" "))"
               else "\(.status)|\(.reason)" end' 2>&1 || true
  }
  KEPT20="20=subject-of-kept 21=child-of-kept 22=child-of-kept"
  check "(o10) young referrer keeps its old subject index and that index's children" \
    "$(o10 young)" "ok|50|10=tagged 11=child-of-kept ${KEPT20} 30=younger-than-min-age 40=superseded"
  check "(o10) tagged referrer keeps its old subject index and that index's children" \
    "$(o10 tagged)" "ok|50|10=tagged 11=child-of-kept ${KEPT20} 30=tagged 40=superseded"
  check "(o10) young referrer -> referrer 35 -> index 20: the whole subject chain is kept" \
    "$(o10 chain)" "ok|50|10=tagged 11=child-of-kept ${KEPT20} 30=younger-than-min-age 35=subject-of-kept 40=superseded"
  out=$(o10 dangling)
  check "(o10) a kept referrer whose subject is not in the listing aborts the package" \
    "$(cut -d'|' -f1 <<<"$out")" abort
  check_grep_in "(o10) ... naming the missing subject" "not in the versions listing: $(D 99)" "$out"

  # (o11) The selector reads manifests strictly too (scripts/ghcr-cleanup-manifest.jq): a listed
  # manifest whose manifests is not a list of descriptors, whose child or subject has no sha256
  # digest, or whose subject is not a descriptor aborts the package, naming it. It used to skip
  # such a reference: tagged index 1 then kept nothing of its old child 2, which was deleted.
  for mc in 'manifests is a string@@{"manifests": "D2"}' 'a child that is a bare string@@{"manifests": ["D2"]}' \
            'a child without a digest@@{"manifests": [{"digest": "D2"}, {"size": 1}]}' \
            'a subject that is a string@@{"manifests": [{"digest": "D2"}], "subject": "D2"}' \
            'a subject with a short digest@@{"manifests": [{"digest": "D2"}], "subject": {"digest": "sha256:2"}}' \
            'a child digest that ends in a newline@@{"manifests": [{"digest": "D2\n"}]}' \
            'a subject digest that ends in a newline@@{"manifests": [{"digest": "D2"}], "subject": {"digest": "D2\n"}}'; do
    what=${mc%%@@*}; m1=${mc#*@@}; m1=${m1//D2/$(D 2)}
    out=$(sel "[$V1,$V2OLD]" "{\"latest\":\"$(D 1)\"}" "{\"$(D 1)\":$m1,\"$(D 2)\":{}}")
    check "(o11) ${what}: the package aborts, naming the manifest it cannot read" \
      "$(jq -r --arg p "cannot read manifest(s): $(D 1) (" '[.status, (.reason // "" | startswith($p)), (.delete | length)] | map(tostring) | join(" ")' <<<"$out" 2>/dev/null)" \
      "abort true 0"
  done
  out=$(sel "[$V1,$V2OLD]" "{\"latest\":\"$(D 1)\"}" "{\"$(D 1)\":{\"manifests\":[{\"digest\":\"$(D 2)\"}],\"subject\":null},\"$(D 2)\":{\"manifests\":null}}")
  check "(o11) control: a readable index (a null subject, a null manifests) keeps its old child" \
    "$(jq -r '[.status, (.delete | length), ([.keep[] | "\(.id)=\(.why)"] | join(","))] | map(tostring) | join(" ")' <<<"$out" 2>/dev/null)" \
    "ok 0 1=tagged,2=child-of-kept"

  # (o12) A digest is exactly "sha256:" and 64 hex digits. jq's regex `$` also matches before a
  # final newline (Oniguruma, jq 1.6 to 1.8), so a version name, registry tag target or repo
  # pin that ends in "\n" used to pass as a digest: old untagged version 2 listed under such a
  # name was planned for deletion, and the tag target and the pin aborted only as unlisted.
  # Each now aborts the package as malformed, naming the field.
  V2NL=$(jq -c '.name += "\n"' <<<"$V2OLD")
  out=$(sel "[$V1,$V2NL]" "{\"latest\":\"$(D 1)\"}" "{\"$(D 1)\":{},\"$(D 2)\\n\":{}}")
  check "(o12) a version name that ends in a newline: the package aborts as malformed" \
    "$(jq -r '[.status, (.reason // "" | startswith("malformed version entries")), (.delete | length)] | map(tostring) | join(" ")' <<<"$out" 2>/dev/null)" \
    "abort true 0"
  out=$(sel "[$V1,$V2OLD]" "{\"latest\":\"$(D 1)\\n\"}" "{\"$(D 1)\":{},\"$(D 2)\":{}}")
  check "(o12) a registry tag target that ends in a newline: the package aborts as malformed" \
    "$(jq -r '[.status, (.reason // "" | startswith("malformed tag_digests")), (.delete | length)] | map(tostring) | join(" ")' <<<"$out" 2>/dev/null)" \
    "abort true 0"
  out=$(jq -n --argjson v "[$V1,$V2OLD]" --arg p "$(D 2)"$'\n' --argjson now "$NOW" \
      --argjson m "{\"$(D 1)\":{},\"$(D 2)\":{}}" \
      '{package: "p", versions: $v, tag_digests: {}, pins: [$p], manifests: $m, now: $now,
        min_age_days: 30, keep_superseded: 0, max_delete: 100}' \
    | jq -c -f "$SELECT" 2>&1 || true)
  check "(o12) a repo pin that ends in a newline: the package aborts as malformed, deleting nothing" \
    "$(jq -r '[.status, (.reason // "" | startswith("malformed pins")), (.delete | length)] | map(tostring) | join(" ")' <<<"$out" 2>/dev/null)" \
    "abort true 0"
fi

# ---------------------------------------------------------------------------
# (y) scripts/ghcr-publish-lock.sh, the GHCR publish lock both sides share: `check` for the
#     cleanup's busy guard, `wait` before every GHCR push. Run with the stub gh and a stub
#     sleep that only logs its argument.
# ---------------------------------------------------------------------------
echo ""
echo "=== (y) ghcr-publish-lock.sh ==="
LOCK="$REPO_ROOT/scripts/ghcr-publish-lock.sh"
SLEEPBIN="$SANDBOX/sleepbin"; mkdir -p "$SLEEPBIN"
# The lock's wait measures its time limit on the clock (date +%s). Here that is a simulated
# clock, $STUB_STATE/clock (epoch seconds, set by run_lock): the stub sleep advances it by its
# argument, the stub gh by GH_CALL_SECONDS per call, and the stub timeout ends a call that
# would run past its bound. Nothing really sleeps or waits.
cat > "$SLEEPBIN/sleep" <<'STUB'
#!/usr/bin/env bash
# Stub sleep: logs its argument to $STUB_STATE/sleep.log and advances the simulated clock by it;
# never sleeps.
printf '%s\n' "$*" >> "$STUB_STATE/sleep.log"
if [ -f "$STUB_STATE/clock" ]; then read -r c < "$STUB_STATE/clock"; echo "$((c + $1))" > "$STUB_STATE/clock"; fi
STUB
cat > "$SLEEPBIN/date" <<'STUB'
#!/usr/bin/env bash
# Stub date: `date -u +%s` prints the simulated clock.
[ "$*" = "-u +%s" ] || { echo "stub date: unsupported: $*" >&2; exit 2; }
read -r c < "$STUB_STATE/clock"
echo "$c"
STUB
cat > "$SLEEPBIN/timeout" <<'STUB'
#!/usr/bin/env bash
# Stub timeout <seconds> <command...>: logs <seconds> to $STUB_STATE/timeout.log and runs the
# command. If the command took longer than <seconds> on the simulated clock, the clock is set to
# its start + <seconds> and the stub exits 124, as coreutils timeout does when it ends a command.
lim=$1
shift
printf '%s\n' "$lim" >> "$STUB_STATE/timeout.log"
read -r t0 < "$STUB_STATE/clock"
rc=0
"$@" || rc=$?
read -r t1 < "$STUB_STATE/clock"
if [ "$((t1 - t0))" -gt "$lim" ]; then echo "$((t0 + lim))" > "$STUB_STATE/clock"; exit 124; fi
exit "$rc"
STUB
chmod +x "$SLEEPBIN/sleep" "$SLEEPBIN/date" "$SLEEPBIN/timeout"
# run_lock <args...>: run the lock script (GITHUB_REPOSITORY from $LOCK_REPO, default
# test-org/test-repo; the stub sleep, date and timeout from $LOCK_STUBS, default $SLEEPBIN; the
# simulated clock starting at $LOCK_T0). Sets $OUTPUT and $RC. With the stub sleep a wait that
# never ends (e.g. one whose timeout branch is gone) would spin forever, so lock_watchdog kills
# a run still going after $LOCK_WATCHDOG seconds (default 120; a normal run takes well under
# one): RC is then 124 and OUTPUT says so, and the case's checks fail instead of the suite
# hanging. Portable: a background loop with the real sleep, ps and kill, not GNU timeout.
LOCK_RUNS=0
LOCK_T0=1800000000
run_lock() {
  local rc=0 pid limit="${LOCK_WATCHDOG:-120}" mark
  LOCK_RUNS=$((LOCK_RUNS + 1))
  mark="$STATE/lock-done.${LOCK_RUNS}"
  : > "$STATE/gh.log"; : > "$STATE/calls.log"; : > "$STATE/sleep.log"; : > "$STATE/deleted.log"
  : > "$STATE/timeout.log"; echo "$LOCK_T0" > "$STATE/clock"
  # lock.out exists even if the child dies before its redirection (e.g. killed for memory):
  # that is a failed case (its RC), never a `cat` error that ends the suite under set -e.
  : > "$STATE/lock.out"
  rm -f "$STATE"/count.* "$STATE/lock-killed"
  PATH="${LOCK_STUBS:-$SLEEPBIN}:$BIN:$PATH" STUB_FIXTURES="$FIX" STUB_STATE="$STATE" STUB_ORG="$ORG" TMPDIR="$SANDBOX" \
    GITHUB_REPOSITORY="${LOCK_REPO-test-org/test-repo}" bash "$LOCK" "$@" > "$STATE/lock.out" 2>&1 &
  pid=$!
  lock_watchdog "$pid" "$limit" "$mark" > /dev/null 2>&1 &
  wait "$pid" || rc=$?
  : > "$mark"   # the watchdog sees it within a second and ends; nothing ever signals it
  OUTPUT=$(cat "$STATE/lock.out" 2> /dev/null || true)
  if [ -f "$STATE/lock-killed" ]; then
    rc=124
    OUTPUT+=$'\n'"WATCHDOG: killed after ${limit}s: the lock run did not end"
  fi
  RC=$rc
}
# lock_watchdog <pid> <seconds> <mark file> (in the background): once <seconds> have passed
# without <mark file>, TERM and then KILL <pid>. It signals <pid> only while ps shows it as a
# child of this suite ($$), so a pid that was reused after the lock ended is never hit, and it
# ends by itself once <mark file> appears or the sandbox is gone. The watchdog itself is never
# signalled: a bash subshell signalled right after its fork can still run the EXIT trap it
# inherited, which here is rm -rf "$SANDBOX".
lock_watchdog() {
  trap - EXIT
  local pid=$1 limit=$2 mark=$3 i=0
  ours() { [ ! -e "$mark" ] && [ "$(ps -o ppid= -p "$pid" 2> /dev/null | tr -d ' ')" = "$$" ]; }
  while [ "$i" -lt "$limit" ]; do
    sleep 1
    if [ -e "$mark" ] || [ ! -d "$STATE" ]; then return 0; fi
    i=$((i + 1))
  done
  if ours; then : > "$STATE/lock-killed"; kill -TERM "$pid" 2> /dev/null || true; fi
  sleep 1
  if ours; then kill -KILL "$pid" 2> /dev/null || true; fi
}
# (y0) The watchdog itself: a "lock" that never ends is killed, with RC 124.
printf '#!/usr/bin/env bash\nexec %q 600\n' "$(type -P sleep)" > "$SANDBOX/hang.sh"
LOCK="$SANDBOX/hang.sh" LOCK_WATCHDOG=2 run_lock wait ghcr-cleanup.yml
check "(y0) run_lock's watchdog kills a lock run that never ends: RC 124" "$RC" 124
check_grep "(y0) ... and says so" "^WATCHDOG: killed after 2s"
sleeps() { paste -sd' ' - < "$STATE/sleep.log"; }
# runs_queried: "<workflow>:<status> ..." in query order.
runs_queried() {
  sed -nE 's#^api repos/test-org/test-repo/actions/workflows/([^/]+)/runs\?status=([a-z_]+)&per_page=1$#\1:\2#p' \
    "$STATE/gh.log" | paste -sd' ' -
}
ALL_ST="requested pending waiting queued in_progress"
if [ ! -f "$LOCK" ]; then
  fail_case "(y) scripts/ghcr-publish-lock.sh missing"
else
  SWEEP=$(for st in $ALL_ST; do printf 'ghcr-cleanup.yml:%s ' "$st"; done | sed 's/ $//')
  run_lock wait ghcr-cleanup.yml
  check "(y1) wait, no cleanup run in progress: exit 0 at once" "$RC $(sleeps)" "0 "
  check "(y1) wait: one in_progress query, nothing more (no other status holds a push)" "$(runs_queried)" \
    "ghcr-cleanup.yml:in_progress"
  run_lock check ghcr-cleanup.yml
  check "(y1) check: all five active statuses in lifecycle order" "$(runs_queried)" "$SWEEP"

  GH_BUSY_STATUS=in_progress GH_BUSY_POLLS=2 run_lock wait ghcr-cleanup.yml
  check "(y2) wait, a cleanup in progress for two polls: exit 0 after backing off 15s, 30s" "$RC $(sleeps)" "0 15 30"
  check_grep "(y2) says what it waits for" "ghcr-cleanup\.yml: 1 run\(s\) in_progress"
  check "(y2) one API call per look (rate limit), the last look's included" \
    "$(runs_queried)" "ghcr-cleanup.yml:in_progress ghcr-cleanup.yml:in_progress ghcr-cleanup.yml:in_progress"
  GH_BUSY_STATUS=in_progress GH_BUSY_POLLS=6 run_lock wait ghcr-cleanup.yml
  check "(y2) the backoff grows to 120s and stays there" "$RC $(sleeps)" "0 15 30 60 120 120 120"
  # (y3) A cleanup run that is not in progress yet (requested, pending, waiting, queued) cannot
  #      be deleting, and its own checks will see this build: wait publishes at once (it never
  #      ends for such a run here). Waiting for it could deadlock: with every runner slot held by
  #      waiting publishers, a queued cleanup never starts. `check` still counts such a run.
  for st in requested pending waiting queued; do
    GH_BUSY_STATUS=$st run_lock wait ghcr-cleanup.yml
    check "(y3) wait, a cleanup run ${st} (never in progress): exit 0 at once" "$RC $(sleeps)" "0 "
    GH_BUSY_STATUS=$st run_lock check ghcr-cleanup.yml
    check "(y3) check still counts a ${st} run: exit 3, names it" "$RC|$OUTPUT" "3|ghcr-cleanup.yml: 1 run(s) ${st}"
  done

  # (y4) An Actions API error is never "free": wait retries it up to 3 times with the usual
  #      backoff, within the timeout; a 4th error in a row fails the job. A look that gets an
  #      answer resets the count, and only a look whose every query answered without an error
  #      lets the push go ahead.
  PROBES4="ghcr-cleanup.yml:in_progress ghcr-cleanup.yml:in_progress ghcr-cleanup.yml:in_progress ghcr-cleanup.yml:in_progress"
  GH_RUNS_FAIL=1 run_lock wait ghcr-cleanup.yml
  check "(y4) wait, the runs query keeps failing: 3 retries after 15s, 30s, 60s, then exit 1" "$RC $(sleeps)" "1 15 30 60"
  check "(y4) ... four looks, each stopped by its failed in_progress query" "$(runs_queried)" "$PROBES4"
  check_grep "(y4) ... each retry is logged with gh's error" "HTTP 500.*[Rr]etry 3 of 3 in 60s"
  check_grep "(y4) ... then ::error:: with gh's error, naming the retries" "^::error::.*HTTP 500.*after 3 retries"
  GH_RUNS_BAD=1 run_lock wait ghcr-cleanup.yml
  check "(y4) wait, a runs answer without total_count: retried 3 times, then exit 1" "$RC $(sleeps)" "1 15 30 60"
  GH_RUNS_FAIL_AT=1 run_lock wait ghcr-cleanup.yml
  check "(y4) one API error, then clear: exit 0 after one retry (15s)" "$RC $(sleeps)" "0 15"
  check "(y4) ... only after an in_progress query answered without an error" "$(runs_queried)" \
    "ghcr-cleanup.yml:in_progress ghcr-cleanup.yml:in_progress"
  check_grep "(y4) ... the retry is logged with gh's error" "HTTP 502.*[Rr]etry 1 of 3 in 15s"
  GH_RUNS_FAIL_AT=2 run_lock wait build.yml ghcr-cleanup.yml
  check "(y4) an error on a look's second workflow (the first found nothing in progress) is retried too: exit 0" \
    "$RC $(sleeps)" "0 15"
  check "(y4) ... and the push waits for a look whose every query answered" "$(runs_queried)" \
    "build.yml:in_progress ghcr-cleanup.yml:in_progress build.yml:in_progress ghcr-cleanup.yml:in_progress"
  GH_RUNS_FAIL_AT=1 GH_BUSY_STATUS=in_progress GH_BUSY_POLLS=1 run_lock wait ghcr-cleanup.yml
  check "(y4) an error, then a cleanup in progress, then clear: exit 0 after 15s, 30s" "$RC $(sleeps)" "0 15 30"
  GH_RUNS_FAIL_AT="1 2 3 5 6 7" GH_BUSY_STATUS=in_progress GH_BUSY_POLLS=1 run_lock wait ghcr-cleanup.yml
  check "(y4) a look that gets an answer resets the count: 3 errors, a cleanup in progress, 3 errors, clear: exit 0" \
    "$RC $(sleeps)" "0 15 30 60 120 120 120 120"
  GH_RUNS_FAIL=1 run_lock wait --timeout-minutes 0 ghcr-cleanup.yml
  check "(y4) retries count toward the timeout: --timeout-minutes 0 and an API error: exit 1 at once" "$RC $(sleeps)" "1 "
  check_grep "(y4) ... ::error:: with gh's error" "^::error::.*HTTP 500"
  GH_BUSY_STATUS=in_progress GH_BUSY_POLLS=1 GH_RUNS_FAIL='' run_lock wait ghcr-cleanup.yml
  check "(y4) control: the same wait without the error proceeds" "$RC" 0

  GH_BUSY_STATUS=in_progress run_lock wait --timeout-minutes 1 ghcr-cleanup.yml
  check "(y5) wait, --timeout-minutes 1, the cleanup never ends: exit 1 after 60s of backoff" "$RC $(sleeps)" "1 15 30 15"
  check_grep "(y5) ::error:: says it timed out and did not publish" "^::error::.*1 min"
  GH_BUSY_STATUS=in_progress run_lock wait ghcr-cleanup.yml
  check "(y5) the default timeout is 90 minutes" \
    "$RC $(awk '{ s += $1 } END { print s }' "$STATE/sleep.log")" "1 5400"

  # (y9) The time limit is a deadline on the clock, not a sum of the backoff: time spent in API
  #      calls counts too (review 5003343308), and each gh api call is bounded by the time left
  #      (coreutils timeout; here the stub, on the simulated clock). GH_CALL_SECONDS makes each
  #      call take that long.
  timeouts() { paste -sd' ' - < "$STATE/timeout.log"; }
  GH_BUSY_STATUS=in_progress GH_CALL_SECONDS=20 run_lock wait --timeout-minutes 1 ghcr-cleanup.yml
  check "(y9) 20 s calls, --timeout-minutes 1, a cleanup in progress: exit 1 after sleeping 15s, 5s" \
    "$RC $(sleeps)" "1 15 5"
  check "(y9) ... each call bounded by the time left: 60s, 25s, then 1s (the least it gets)" "$(timeouts)" "60 25 1"
  check_grep "(y9) ... the call cut off at the deadline says so, and the job fails" \
    "^::error::GHCR publish lock: .*no answer within the 1s left of the 1 min wait.*1 min of waiting are spent"
  GH_CALL_SECONDS=6000 run_lock wait ghcr-cleanup.yml
  check "(y9) a call that never answers ends the wait at the 90-minute deadline: exit 1, no sleep" \
    "$RC $(sleeps) $(timeouts)" "1  5400"
  check_grep "(y9) ... ::error:: names the cut-off call" "^::error::.*no answer within the 5400s left of the 90 min wait"
  GH_BUSY_STATUS=in_progress GH_BUSY_POLLS=2 GH_CALL_SECONDS=10 run_lock wait ghcr-cleanup.yml
  check "(y9) 10 s calls, a cleanup in progress for two looks: exit 0 after 15s, 30s" "$RC $(sleeps)" "0 15 30"
  check "(y9) ... the bound shrinks by the time spent, calls included: 5400s, 5375s, 5335s" "$(timeouts)" "5400 5375 5335"
  check_grep "(y9) ... the time waited counts the calls" "Next look in 30s \(waited 35s of 5400s\)"
  # Without timeout on PATH a call is not bounded: the deadline is checked after a busy or error
  # look, and a late "none in progress" still publishes (safe; see the lock's Usage). MINBIN has only what the lock, its stubs and run_lock need (the last rm on PATH: a
  # wrapper earlier on it may run the next one), and no timeout.
  MINBIN="$SANDBOX/minbin" NOTIMEOUT="$SANDBOX/notimeout"
  mkdir -p "$MINBIN" "$NOTIMEOUT"
  for t in bash cat cut dirname grep jq mktemp ps sed sleep tr; do ln -sf "$(type -P "$t")" "$MINBIN/$t"; done
  ln -sf "$(type -ap rm | tail -n 1)" "$MINBIN/rm"
  ln -sf "$SLEEPBIN/sleep" "$NOTIMEOUT/sleep"; ln -sf "$SLEEPBIN/date" "$NOTIMEOUT/date"
  check "(y9) control: no timeout on the reduced PATH" "$(PATH="$NOTIMEOUT:$BIN:$MINBIN" command -v timeout || true)" ""
  LOCK_STUBS="$NOTIMEOUT" PATH="$MINBIN" GH_BUSY_STATUS=in_progress GH_CALL_SECONDS=4000 run_lock wait ghcr-cleanup.yml
  check "(y9) no timeout, 4000 s calls, a cleanup in progress: exit 1 after one 15s sleep (the second look ends past the deadline)" \
    "$RC $(sleeps) $(timeouts)" "1 15 "
  check_grep "(y9) ... ::error:: says the 90 min are spent" "^::error::GHCR publish lock: still ghcr-cleanup\.yml: 1 run\(s\) in_progress after 90 min"
  # A look that answers "none in progress" publishes however late it answers: the answer is from
  # after this build became active, so it cannot hide a cleanup that would delete during the
  # push (the lock's Usage and Protocol). Pins the documented fallback.
  LOCK_STUBS="$NOTIMEOUT" PATH="$MINBIN" GH_CALL_SECONDS=6000 run_lock wait ghcr-cleanup.yml
  check "(y9) no timeout, a 6000 s call that finds no cleanup in progress: still publishes, past the deadline (exit 0, no sleep)" \
    "$RC $(sleeps) $(timeouts)" "0  "
  check_grep "(y9) ... says it is publishing" "^GHCR publish lock: no ghcr-cleanup\.yml run is in progress; publishing\.$"

  run_lock check build.yml
  check "(y6) check, nothing active: exit 0, no output" "$RC|$OUTPUT" "0|"
  GH_BUSY_STATUS=waiting run_lock check build.yml
  check "(y6) check, a run waiting: exit 3, names it" "$RC|$OUTPUT" "3|build.yml: 1 run(s) waiting"
  GH_BUSY_STATUS=queued GH_BUSY_WORKFLOW=release-prepare.yml run_lock check build.yml release-prepare.yml
  check "(y6) check, two workflows, the second one busy: exit 3, names it" "$RC|$OUTPUT" "3|release-prepare.yml: 1 run(s) queued"
  GH_RUNS_FAIL=1 run_lock check build.yml
  check "(y6) check, the runs query fails: exit 1" "$RC" 1
  GH_RUNS_FAIL_AT=1 run_lock check build.yml
  check "(y6) check does not retry (the cleanup side stops instead): one failed query, exit 1" \
    "$RC|$(sleeps)|$(sed -nE 's#^api repos/test-org/test-repo/actions/workflows/([^/]+)/runs\?status=([a-z_]+)&per_page=1$#\1:\2#p' "$STATE/gh.log" | paste -sd' ' -)" \
    "1||build.yml:requested"
  check "(y6) check never sleeps" "$(sleeps)" ""

  for args in "" "wait" "check" "bogus build.yml" "wait --timeout-minutes x ghcr-cleanup.yml" \
              "check --timeout-minutes 5 build.yml" "wait ../evil.yml" "wait --bogus ghcr-cleanup.yml"; do
    # shellcheck disable=SC2086  # word-splitting the case's arguments is intended
    run_lock $args
    check "(y7) usage '${args}': exit 2, no API call" "$RC $(wc -l < "$STATE/gh.log" | tr -d ' ')" "2 0"
  done
  LOCK_REPO="" run_lock wait ghcr-cleanup.yml
  check "(y7) no GITHUB_REPOSITORY: exit 2, no API call" "$RC $(wc -l < "$STATE/gh.log" | tr -d ' ')" "2 0"
  LOCK_REPO="a/b/c" run_lock check build.yml
  check "(y7) a malformed GITHUB_REPOSITORY: exit 2" "$RC" 2
  # A name that is not a workflow file of this checkout (a typo) must not pass for "no runs".
  for args in "wait ghcr-cleanup.yaml" "check build.yml no-such.yml"; do
    # shellcheck disable=SC2086  # word-splitting the case's arguments is intended
    run_lock $args
    check "(y7) '${args}': not a file in .github/workflows: exit 2, no API call" \
      "$RC $(wc -l < "$STATE/gh.log" | tr -d ' ')" "2 0"
  done

  # (y8) A workflow GitHub has not registered yet. A schedule/dispatch-only workflow such as
  #      ghcr-cleanup.yml is registered only once it is on the default branch; until then its
  #      runs query answers HTTP 404, and so it did for every build of this PR and of the
  #      branches stacked under it. No run of an unregistered workflow can exist, so the lock
  #      treats the 404 as "none active", but only after the repository's complete workflow
  #      list (which keeps every workflow that ever had a run) confirms that it is not there.
  wf_lists() { grep -cE '^api repos/test-org/test-repo/actions/workflows\?' "$STATE/gh.log" || true; }
  GH_UNREGISTERED=ghcr-cleanup.yml run_lock wait ghcr-cleanup.yml
  check "(y8) wait, ghcr-cleanup.yml not registered (runs query 404): exit 0 at once" "$RC $(sleeps)" "0 "
  if [ "$(wf_lists)" -ge 1 ]; then pass_case "(y8) ... after the workflow list confirmed it"
  else fail_case "(y8) ... after the workflow list confirmed it (no workflow list call)"; fi
  check_grep "(y8) ... saying it is not registered" "ghcr-cleanup\.yml.*not registered"
  GH_UNREGISTERED=ghcr-cleanup.yml run_lock check ghcr-cleanup.yml
  check "(y8) check, not registered: exit 0" "$RC" 0
  GH_UNREGISTERED=ghcr-cleanup.yml GH_WORKFLOWS_NOISE=150 run_lock wait ghcr-cleanup.yml
  check "(y8) wait, not registered, a workflow list of two pages: exit 0" "$RC" 0
  check_grep_in "(y8) ... both pages read" "page=2" "$(cat "$STATE/gh.log")"
  GH_UNREGISTERED=ghcr-cleanup.yml run_lock wait build.yml ghcr-cleanup.yml
  check "(y8) wait on two workflows, one not registered: exit 0" "$RC" 0
  GH_UNREGISTERED=ghcr-cleanup.yml GH_BUSY_STATUS=in_progress GH_BUSY_WORKFLOW=build.yml GH_BUSY_POLLS=1 \
    run_lock wait build.yml ghcr-cleanup.yml
  check "(y8) ... and the registered one still holds it until its run ends" "$RC $(sleeps)" "0 15"
  # Fail closed whenever the 404 is not proven to mean "not registered".
  # (Each "cannot tell" is an API error to wait: retried 3 times, (y4), then exit 1.)
  GH_RUNS_404=ghcr-cleanup.yml run_lock wait ghcr-cleanup.yml
  check "(y8) wait, runs query 404 for a REGISTERED workflow: exit 1 after 3 retries" "$RC $(sleeps)" "1 15 30 60"
  check_grep "(y8) ... ::error:: says why" "^::error::.*ghcr-cleanup\.yml.*(HTTP 404|404)"
  GH_RUNS_404=ghcr-cleanup.yml GH_WORKFLOWS_NOISE=150 run_lock wait ghcr-cleanup.yml
  check "(y8) ... also when it is on the workflow list's second page" "$RC" 1
  # (An empty list cannot be complete: the workflow that runs the lock is on it.)
  for knob in GH_WORKFLOWS_FAIL GH_WORKFLOWS_BAD GH_WORKFLOWS_SHORT GH_WORKFLOWS_EMPTY; do
    export "${knob}=1"
    GH_UNREGISTERED=ghcr-cleanup.yml run_lock wait ghcr-cleanup.yml
    check "(y8) wait, not registered but ${knob}: exit 1 after 3 retries (cannot tell)" "$RC $(sleeps)" "1 15 30 60"
    GH_UNREGISTERED=ghcr-cleanup.yml run_lock check ghcr-cleanup.yml
    check "(y8) check, not registered but ${knob}: exit 1" "$RC" 1
    unset "$knob"
  done
fi

# ---------------------------------------------------------------------------
# Workflow parsing helpers for the static checks (w) and (x). They read a workflow with its
# comment lines already removed.
# ---------------------------------------------------------------------------
# block <ERE for the opening line> [<text>]: that line and the more-indented lines under it,
# in <text> (default: $WF_BODY, the cleanup workflow).
block() {
  awk -v re="$1" '
    { match($0, /^ */); ind = RLENGTH }
    on && $0 !~ /^ *$/ && ind <= bind { on = 0 }
    !on && $0 ~ re { on = 1; bind = ind; print; next }
    on { print }' <<<"${2-$WF_BODY}"
}
# norm: drop indentation, trailing blanks and blank lines; squeeze inner blanks.
norm() { sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]+/ /g; /^$/d'; }
# load_steps <text>: STEP[i] = the i-th item of the `steps:` lists in <text> (one job, or a
# one-job workflow), de-indented so its keys start in column 0, and STEP_LIST[i] = the number
# (0, 1, ...) of the list it is in. EVERY list is read: a job has one, but a duplicated steps:
# key (YAML keeps the last one) has more. Split with awk, whatever the key order or run: style
# (inline, quoted or a block scalar); a comment after `steps:` is allowed. Fail-closed: a line
# the splitter cannot read becomes the key `?`, which no check accepts, so an unusual layout
# can fail the checks but never pass them.
load_steps() {
  local steps line i=-1
  steps=$(awk '
    { match($0, /^ */); ind = RLENGTH }
    /^ *$/ { next }
    st == 2 && (ind < iind || (ind == iind && $0 !~ /^ *- /)) { st = 0 }
    st == 1 { if ($0 ~ /^ *- / && ind >= sind) { st = 2; iind = ind } else st = 0 }
    st == 0 && /^ +steps:[ \t]*(#.*)?$/ { st = 1; sind = ind; n++; next }
    st != 2 { next }
    ind == iind { print "%%" (n - 1); print substr($0, iind + 3); next }
    ind >= iind + 2 { print substr($0, iind + 3); next }
    { print "?" $0 }' <<<"$1")
  STEP=() STEP_LIST=()
  while IFS= read -r line; do
    if [[ "$line" =~ ^%%([0-9]+)$ ]]; then i=$((i + 1)); STEP[i]=""; STEP_LIST[i]=${BASH_REMATCH[1]}
    elif [ "$i" -ge 0 ]; then STEP[i]+="${line}"$'\n'; fi
  done <<<"$steps"
}
# strip_comments: stdin without its YAML comments. A comment starts at a `#` that begins the
# line or follows a blank, outside single and double quotes (a backslash escapes the next
# character, except in single quotes); it and the blanks before it are dropped, so a line that
# was only a comment becomes empty. Per line, as for YAML and the shell alike.
strip_comments() {
  awk '{
    q = ""; prev = " "; n = length($0)
    for (i = 1; i <= n; i++) {
      c = substr($0, i, 1)
      if (q == "\047") { if (c == q) q = ""; prev = c; continue }
      if (c == "\\") { i++; prev = "x"; continue }
      if (q == "\"") { if (c == q) q = ""; prev = c; continue }
      if (c == "#" && (prev == " " || prev == "\t")) break
      if (c == "\"" || c == "\047") q = c
      prev = c
    }
    out = substr($0, 1, i - 1); sub(/[ \t]+$/, "", out); print out
  }'
}
# step_keys <step>: its keys, sorted, space-separated.
step_keys() {
  awk '/^[^ \t]/ {
    if (match($0, /^[\047"]?[A-Za-z0-9_-]+[\047"]?[ \t]*:([ \t]|$)/)) {
      k = substr($0, 1, RLENGTH); gsub(/[\047" \t:]/, "", k); print k
    } else print "?" }' <<<"$1" | sort | paste -sd' ' -
}
# step_run <step>: its run: script, one command line per line, without indentation.
step_run() {
  awk '
    /^[^ \t]/ { inrun = 0 }
    inrun { sub(/^[ \t]+/, ""); sub(/[ \t]+$/, ""); if ($0 != "") print; next }
    /^run[ \t]*:/ {
      v = $0; sub(/^run[ \t]*:[ \t]*/, "", v); sub(/[ \t]+$/, "", v); inrun = 1
      if (v ~ /^[|>][-+0-9]*$/) next
      if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2)
      else sub(/[ \t]+#.*$/, "", v)
      print v
    }' <<<"$1"
}

# ---------------------------------------------------------------------------
# (w) Static checks on .github/workflows/ghcr-cleanup.yml (comment lines ignored, so prose
#     cannot satisfy a check).
# ---------------------------------------------------------------------------
echo ""
echo "=== (w) ghcr-cleanup.yml ==="
WF="$REPO_ROOT/.github/workflows/ghcr-cleanup.yml"
if [ ! -f "$WF" ]; then
  fail_case "(w) .github/workflows/ghcr-cleanup.yml missing"
else
  WF_BODY=$(grep -vE '^[[:space:]]*#' "$WF")
  w_has() { if grep -qE -- "$2" <<<"$WF_BODY"; then pass_case "(w) $1"; else fail_case "(w) $1 (no /$2/)"; fi; }
  # Bodies of every run: step (block scalars and one-liners).
  RUN_BODIES=$(awk '
    { match($0, /^ */); ind = RLENGTH }
    inrun && $0 !~ /^ *$/ && ind <= rind { inrun = 0 }
    inrun { print; next }
    /^ *(- )?run:/ {
      rind = ind + ($0 ~ /^ *- / ? 2 : 0); v = $0; sub(/^ *(- )?run:[ ]*/, "", v)
      if (v ~ /^[|>]/) inrun = 1; else print v
    }' <<<"$WF_BODY")

  w_has "weekly schedule" "^    - cron: '[0-9]+ [0-9]+ \* \* [0-6]'"
  w_has "workflow_dispatch trigger" '^  workflow_dispatch:'
  APPLY_IN=$(block '^      apply:')
  if grep -qE '^ +type: boolean' <<<"$APPLY_IN" && grep -qE '^ +default: false' <<<"$APPLY_IN"; then
    pass_case "(w) input apply is a boolean defaulting to false"
  else fail_case "(w) input apply is a boolean defaulting to false (got: $(tr '\n' ' ' <<<"$APPLY_IN"))"; fi
  for i in package min_age_days; do
    if [ -n "$(block "^      ${i}:")" ]; then pass_case "(w) input ${i}"; else fail_case "(w) input ${i}"; fi
  done
  w_has "top-level permissions: {}" '^permissions: \{\}[[:space:]]*$'
  writes=$({ grep -oE '^ +[a-z-]+: write' <<<"$WF_BODY" || true; } | tr -d ' ' | sort -u | paste -sd' ' -)
  check "(w) the only write scope is packages: write" "$writes" "packages:write"
  JOB_PERMS=$(block '^    permissions:')
  for p in 'contents: read' 'actions: read' 'packages: write'; do
    if grep -qE "^ +${p}([[:space:]]|$)" <<<"$JOB_PERMS"; then pass_case "(w) job permission ${p}"
    else fail_case "(w) job permission ${p}"; fi
  done
  CONC=$(block '^concurrency:')
  if grep -qE '^ +group: ghcr-cleanup[[:space:]]*$' <<<"$CONC" && grep -qE '^ +cancel-in-progress: false' <<<"$CONC"; then
    pass_case "(w) concurrency group ghcr-cleanup, cancel-in-progress: false"
  else fail_case "(w) concurrency group ghcr-cleanup, cancel-in-progress: false"; fi
  w_has "timeout-minutes" '^    timeout-minutes: [0-9]+'
  bad_uses=$(grep -E '^[[:space:]]*(- )?uses:' <<<"$WF_BODY" \
    | grep -vE "uses:[[:space:]]*(\./[^[:space:]]+|[^@[:space:]]+@[0-9a-f]{40}[[:space:]]+# v[0-9][^[:space:]]*)[[:space:]]*$" || true)
  check "(w) every uses: is local or pinned to a 40-hex SHA with a # vX comment" "$bad_uses" ""
  w_has "crane from ./.github/actions/setup-crane" 'uses:[[:space:]]*\./\.github/actions/setup-crane[[:space:]]*$'
  # The pre-flight gates the cleanup only if a failing test stops the job before the cleanup
  # step: so the pre-flight step has nothing but name: and run: (no continue-on-error:, if:,
  # shell: ...), its run: is exactly the test command (no `|| true`, `|| :`, second line ...),
  # and the cleanup step has no if: (`if: always()` would run it after a failed pre-flight).
  # The steps are split by load_steps (see the workflow parsing helpers above).
  load_steps "$WF_BODY"
  pre=() purge=()
  for i in "${!STEP[@]}"; do
    if grep -q 'tests/test-ghcr-cleanup\.sh' <<<"${STEP[i]}"; then pre+=("$i"); fi
    if grep -q 'scripts/ghcr-purge\.sh' <<<"${STEP[i]}"; then purge+=("$i"); fi
  done
  if [ "${#pre[@]}" -eq 1 ] && [ "${#purge[@]}" -eq 1 ] && [ "${pre[0]}" -lt "${purge[0]}" ]; then
    pass_case "(w) one pre-flight step runs the hermetic test, before the one cleanup step"
    check "(w) the pre-flight step has only name: and run: (no continue-on-error:, if:, shell: ...)" \
      "$(step_keys "${STEP[${pre[0]}]}")" "name run"
    check "(w) the pre-flight run: is exactly the test command (no || true, || :, extra line ...)" \
      "$(step_run "${STEP[${pre[0]}]}")" "bash tests/test-ghcr-cleanup.sh"
    check "(w) the cleanup step has no if: (a failed pre-flight must skip it) and no continue-on-error:" \
      "$(tr ' ' '\n' <<<"$(step_keys "${STEP[${purge[0]}]}")" | grep -xE 'if|continue-on-error' || true)" ""
  else
    fail_case "(w) one pre-flight step runs the hermetic test, before the one cleanup step (pre-flight: ${pre[*]:-none}, cleanup: ${purge[*]:-none} of ${#STEP[@]} steps)"
  fi
  # The repo pins are read from the DEFAULT branch whatever ref a manual run starts from: a
  # stale branch may lack a pin that only the default branch has, and the version it pins
  # would look unpinned. (A schedule runs on the default branch, where the payload may lack
  # repository.default_branch; ref: '' then checks out the event's ref, the default branch.)
  co=()
  for i in "${!STEP[@]}"; do
    if grep -qE '^uses:[[:space:]]*actions/checkout@' <<<"${STEP[i]}"; then co+=("$i"); fi
  done
  if [ "${#co[@]}" -eq 1 ] && [ "${#pre[@]}" -eq 1 ] && [ "${co[0]}" -lt "${pre[0]}" ]; then
    pass_case "(w) one checkout step, before the pre-flight"
    CO_WITH=$(block '^with:' "${STEP[${co[0]}]}" | tail -n +2 | norm)
    for l in "ref: \${{ github.event.repository.default_branch }}" "persist-credentials: false"; do
      if grep -qxF -- "$l" <<<"$CO_WITH"; then pass_case "(w) checkout with: ${l}"
      else fail_case "(w) checkout with: ${l} (with: $(tr '\n' '|' <<<"$CO_WITH"))"; fi
    done
    check "(w) the checkout step has no if: or continue-on-error:" \
      "$(tr ' ' '\n' <<<"$(step_keys "${STEP[${co[0]}]}")" | grep -xE 'if|continue-on-error' || true)" ""
  else
    fail_case "(w) one checkout step, before the pre-flight (checkouts: ${co[*]:-none})"
  fi
  check "(w) no defaults: (a default shell would apply to the pre-flight too)" \
    "$(grep -E '^[[:space:]]*defaults[[:space:]]*:' <<<"$WF_BODY" || true)" ""
  # The cleanup step's safety values are pinned as exact lines (whitespace-normalised): a
  # substring check let `&&` -> `||`, `== true` -> `!= true`, a dropped busy-guard variable and a
  # lowered min-age default all pass.
  PURGE_STEP=$(block '^ +- name: Plan, and delete when enabled[[:space:]]*$')
  PURGE_ENV=$(block '^ +env:[[:space:]]*$' "$PURGE_STEP" | tail -n +2 | norm)
  PURGE_RUN=$(block '^ +run:' "$PURGE_STEP" | tail -n +2 | norm)
  if [ -z "$PURGE_STEP" ]; then fail_case "(w) step 'Plan, and delete when enabled' not found"; fi
  w_env() {
    if grep -qxF -- "$2" <<<"$PURGE_ENV"; then pass_case "(w) $1"
    else fail_case "(w) $1 (no exact env line '$2'; env: $(tr '\n' '|' <<<"$PURGE_ENV"))"; fi
  }
  # A manual apply also needs the run to be on the default branch (a schedule always is): the
  # pins that keep versions are the default branch's, and an apply started from another ref
  # must not run with anything else.
  w_env "APPLY is vars.GHCR_CLEANUP_APPLY == 'true' AND (schedule OR (inputs.apply AND ref is the default branch))" \
    "APPLY: \${{ vars.GHCR_CLEANUP_APPLY == 'true' && (github.event_name == 'schedule' || (inputs.apply == true && github.ref == format('refs/heads/{0}', github.event.repository.default_branch))) }}"
  w_env "busy guard on: GHCR_CLEANUP_BUSY_WORKFLOWS: build.yml" "GHCR_CLEANUP_BUSY_WORKFLOWS: build.yml"
  w_env "scheduled runs use min-age 30 days" "MIN_AGE_DAYS: \${{ inputs.min_age_days || '30' }}"
  w_env "plan written under runner.temp" "PLAN: \${{ runner.temp }}/ghcr-cleanup-plan.json"
  # Every line of the step's script that builds the arguments or runs the script, exactly.
  # shellcheck disable=SC2016  # the workflow's shell text, matched literally
  check "(w) the cleanup step passes --apply only when \$APPLY is true, with min-age and plan-out" \
    "$(grep -E 'args|ghcr-purge\.sh' <<<"$PURGE_RUN" || true)" \
    "$(printf '%s\n' 'args=(--min-age-days "$MIN_AGE_DAYS" --plan-out "$PLAN")' \
        'if [ -n "$PACKAGE" ]; then args+=(--package "$PACKAGE"); fi' \
        'if [ "$APPLY" = "true" ]; then args+=(--apply); fi' \
        'bash scripts/ghcr-purge.sh "${args[@]}"')"
  check "(w) --apply appears in no other run: line" \
    "$(grep -cE -- '--apply' <<<"$RUN_BODIES" || true)" 1
  check "(w) run: scripts never set, export or unset APPLY, MIN_AGE_DAYS or the busy-guard variable" \
    "$(grep -E '(^|[^A-Za-z0-9_])(APPLY|MIN_AGE_DAYS|GHCR_CLEANUP_BUSY_WORKFLOWS)=|(unset|export|declare|readonly)[[:space:]].*(APPLY|MIN_AGE_DAYS|GHCR_CLEANUP_BUSY_WORKFLOWS)' \
        <<<"$RUN_BODIES" || true)" ""
  check "(w) NOW_EPOCH (the tests' clock override) is never set" "$(grep -E 'NOW_EPOCH' <<<"$WF_BODY" || true)" ""
  UPLOAD_STEP=$(block '^ +- name: Upload plan[[:space:]]*$')
  if grep -qE '^ +if: always\(\)[[:space:]]*$' <<<"$UPLOAD_STEP"; then
    pass_case "(w) plan uploaded with if: always() (also after a failed or cancelled cleanup)"
  else fail_case "(w) plan uploaded with if: always() (step: $(norm <<<"$UPLOAD_STEP" | tr '\n' '|'))"; fi
  if grep -qxF "path: \${{ runner.temp }}/ghcr-cleanup-plan.json" <<<"$(norm <<<"$UPLOAD_STEP")"; then
    pass_case "(w) the uploaded path is the plan the script writes (PLAN)"
  else fail_case "(w) the uploaded path is the plan the script writes (PLAN)"; fi
  # shellcheck disable=SC2016  # a literal ${{ is what must not appear in run: scripts
  check "(w) no \${{ }} expression inside run: scripts (inputs go through env)" \
    "$(grep -F '${{' <<<"$RUN_BODIES" || true)" ""
  w_has "plan uploaded as an artifact" 'uses: actions/upload-artifact@'
  w_has "artifact kept 30 days (the restore window)" '^ +retention-days: 30[[:space:]]*$'
fi

# ---------------------------------------------------------------------------
# (x) The publisher side of the GHCR publish lock, checked statically over EVERY workflow
#     (*.yml and *.yaml; comments ignored): each job with a step that publishes to GHCR runs
#     `bash scripts/ghcr-publish-lock.sh wait ghcr-cleanup.yml` in a step of its own (name, env
#     with the job token, run; no if: or continue-on-error:) before its first publishing step,
#     and its token has actions: read. The cleanup's busy guard names every workflow that has
#     such a job, and ghcr-purge.sh asks the same lock script (one status list for both sides).
# ---------------------------------------------------------------------------
echo ""
echo "=== (x) GHCR publishers wait for the cleanup ==="
# A step publishes to GHCR when it pushes an image, index, tag, signature or artifact.
PUBLISH_RE='(^|[[:space:]])push:[[:space:]]*["'"'"']?([Tt][Rr][Uu][Ee]|\$\{\{)|--push([[:space:]=]|$)|imagetools[[:space:]]+create'
PUBLISH_RE+='|manifest[[:space:]]+push|type=registry|push=true'
PUBLISH_RE+='|(docker|podman|buildah|nerdctl)([[:space:]]+image)?[[:space:]]+push'
PUBLISH_RE+='|crane[[:space:]]+(copy|cp|push|tag|append|mutate|rebase|flatten|delete|index)'
PUBLISH_RE+='|oras[[:space:]]+(push|copy|cp|tag|attach|manifest)|skopeo[[:space:]]+(copy|sync|delete)'
PUBLISH_RE+='|cosign[[:space:]]+(sign|attest|copy|attach|upload)|push-to-registry:[[:space:]]*(true|\$\{\{)'
PUBLISH_RE+='|regctl[[:space:]]+(image|manifest|tag|artifact|index)'
WAIT_RUN='bash scripts/ghcr-publish-lock.sh wait ghcr-cleanup.yml'
# x_scan <workflows dir>: the publisher-side checks over the workflows (*.yml and *.yaml) in
# <dir>, except ghcr-cleanup.yml (the cleanup itself checks, never waits). Sets X_PUBS (the
# GHCR-publishing jobs, "<file>:<job>"), X_FILES (the files that have one), X_OK and X_BAD (the
# checks that passed and failed, as labels). Comments are stripped first (strip_comments), and
# each steps: list of a job is checked on its own. Fail-closed: a line under jobs: that is not
# a job key it can read, a job whose text publishes while none of its steps that can be read
# does (e.g. a flow-style steps: [...]), or a workflow that publishes outside any job it can
# read, each fails a check.
x_scan() {
  local wf base body wf_perms jobs_split line j i l first_pub wait_i job perms bad_key sfx
  local -a fp wt
  X_PUBS=() X_FILES=() X_OK=() X_BAD=()
  # x_check <label> <got> <want>
  x_check() {
    if [ "$2" = "$3" ]; then X_OK+=("$1"); else X_BAD+=("$1 (expected '$3', got '$2')"); fi
  }
  # x_pub <file> <job>: record a GHCR-publishing job.
  x_pub() {
    X_PUBS+=("$1:$2")
    case " ${X_FILES[*]-} " in *" $1 "*) ;; *) X_FILES+=("$1") ;; esac
  }
  for wf in "$1"/*.yml "$1"/*.yaml; do
    [ -f "$wf" ] || continue
    base=$(basename "$wf")
    [ "$base" != ghcr-cleanup.yml ] || continue
    body=$(strip_comments < "$wf")
    wf_perms=$(block '^permissions:' "$body")
    # One "%%JOB <name>" line before each job's lines (a job key may be quoted); "%%BADKEY
    # <line>" for a line at a job key's place that is none (a flow-style job, a key with a
    # value, any line before the first job key).
    jobs_split=$(awk '
      /^jobs:[ \t]*$/ { injobs = 1; next }
      injobs && /^[^ ]/ { injobs = 0 }
      !injobs { next }
      /^[ \t]*$/ { if (seen) print; next }
      /^  [\047"]?[A-Za-z0-9_-]+[\047"]?[ \t]*:[ \t]*$/ {
        n = $0; sub(/^  [\047"]?/, "", n); sub(/[\047"]?[ \t]*:.*$/, "", n)
        print "%%JOB " n; seen = 1; next
      }
      !seen || /^  [^ ]/ { print "%%BADKEY " $0; next }
      { print }' <<<"$body")
    JN=(); JT=(); j=-1 bad_key=""
    while IFS= read -r line; do
      case "$line" in
        "%%JOB "*) j=$((j + 1)); JN[j]=${line#%%JOB }; JT[j]="" ;;
        "%%BADKEY "*) [ -n "$bad_key" ] || bad_key=${line#%%BADKEY } ;;
        *) if [ "$j" -ge 0 ]; then JT[j]+="${line}"$'\n'; fi ;;
      esac
    done <<<"$jobs_split"
    if [ -n "$bad_key" ]; then
      X_BAD+=("(x) ${base}: a line under jobs: cannot be read as a job key, and could hide a publishing job: '${bad_key}'")
    fi
    for j in "${!JN[@]}"; do
      job="${base}:${JN[j]}"
      load_steps "${JT[j]}"
      # Per steps: list, its first publishing step and its first wait step.
      fp=() wt=()
      for i in "${!STEP[@]}"; do
        l=${STEP_LIST[i]}
        if [ -z "${fp[l]:-}" ] && grep -qE -- "$PUBLISH_RE" <<<"${STEP[i]}"; then fp[l]=$i; fi
        if [ -z "${wt[l]:-}" ] && [ "$(step_run "${STEP[i]}")" = "$WAIT_RUN" ]; then wt[l]=$i; fi
      done
      if [ "${#fp[@]}" -eq 0 ]; then
        if grep -qE -- "$PUBLISH_RE" <<<"${JT[j]}"; then
          x_pub "$base" "${JN[j]}"
          X_BAD+=("(x) ${job}: publishes to GHCR, but its steps cannot be read (e.g. a flow-style steps: list)")
        fi
        continue
      fi
      x_pub "$base" "${JN[j]}"
      for l in "${!fp[@]}"; do
        first_pub=${fp[l]} wait_i=${wt[l]:--1} sfx=""
        if [ "$l" -gt 0 ]; then sfx=" (steps: list $((l + 1)))"; fi
        if [ "$wait_i" -ge 0 ] && [ "$wait_i" -lt "$first_pub" ]; then
          X_OK+=("(x) ${job}: waits for ghcr-cleanup.yml before its first publishing step${sfx}")
          x_check "(x) ${job}: the wait step has only name:, env: and run: (no if:, continue-on-error:)${sfx}" \
            "$(step_keys "${STEP[wait_i]}")" "env name run"
          x_check "(x) ${job}: the wait step gets the job token as GH_TOKEN${sfx}" \
            "$(block '^env:' "${STEP[wait_i]}" | tail -n +2 | norm | grep -cxE 'GH_TOKEN: \$\{\{ (secrets\.GITHUB_TOKEN|github\.token) \}\}' || true)" 1
        else
          X_BAD+=("(x) ${job}: waits for ghcr-cleanup.yml before its first publishing step${sfx} (wait step: ${wait_i}, first publishing step: ${first_pub} of ${#STEP[@]})")
        fi
      done
      # The job's permissions: its own block, else the workflow's (GitHub uses one or the other).
      perms=$(block '^    permissions:' "${JT[j]}")
      [ -n "$perms" ] || perms=$wf_perms
      if grep -qE '^ +actions: (read|write)([[:space:]]+#.*)?[[:space:]]*$|permissions: (read-all|write-all)([[:space:]]+#.*)?[[:space:]]*$' <<<"$perms"; then
        X_OK+=("(x) ${job}: its token has actions: read (to see cleanup runs)")
      else X_BAD+=("(x) ${job}: its token has actions: read (to see cleanup runs) (permissions: $(norm <<<"$perms" | tr '\n' '|'))"); fi
    done
    case " ${X_FILES[*]-} " in *" ${base} "*) ;; *)
      if grep -qE -- "$PUBLISH_RE" <<<"$body"; then
        X_BAD+=("(x) ${base}: publishes to GHCR, but in no job that can be read")
      fi ;;
    esac
  done
}
x_scan "$REPO_ROOT/.github/workflows"
for m in ${X_OK[@]+"${X_OK[@]}"}; do pass_case "$m"; done
for m in ${X_BAD[@]+"${X_BAD[@]}"}; do fail_case "$m"; done
check "(x) the GHCR publishing jobs found (the detection is not vacuous)" \
  "$(printf '%s\n' ${X_PUBS[@]+"${X_PUBS[@]}"} | sort | paste -sd' ' -)" \
  "build.yml:bake build.yml:bake-jamovi build.yml:build build.yml:publish-aliases"
BUSY_LIST=$(grep -vE '^[[:space:]]*#' "$REPO_ROOT/.github/workflows/ghcr-cleanup.yml" \
  | sed -nE 's/^[[:space:]]+GHCR_CLEANUP_BUSY_WORKFLOWS:[[:space:]]*//p' | tr ',' ' ' | tr -s ' ' '\n' | sed '/^$/d' | sort | paste -sd' ' -)
check "(x) the cleanup's busy guard names every workflow with a GHCR publishing job" \
  "$BUSY_LIST" "$(printf '%s\n' ${X_FILES[@]+"${X_FILES[@]}"} | sort | paste -sd' ' -)"

# (x2) The detection fails closed on valid YAML it used to read past: a publishing job without
#      the wait step, hidden behind a job key with an inline comment, a `steps:` line with a
#      trailing comment, a second steps: list (YAML takes the last of a duplicated key), a
#      *.yaml workflow, or a job written as a flow mapping, must fail a check. Each control
#      (the same workflow with the wait step in the hidden job) must pass every check.
XFX="$SANDBOX/wf"
# xfx <case> <hidden job waits: 0|1>: write $XFX/<case>/ with one workflow whose job `build`
# waits and publishes, plus the case's hidden publishing job (or steps list).
xfx() {
  local d="$XFX/$1" f=x.yml wait="" hidden wait_step
  rm -rf "$d"; mkdir -p "$d"
  # shellcheck disable=SC2016  # ${{ github.token }} is workflow text, written literally
  wait_step=$'      - name: Wait for GHCR cleanup runs to finish\n        env:\n          GH_TOKEN: ${{ github.token }}\n        run: bash scripts/ghcr-publish-lock.sh wait ghcr-cleanup.yml\n'
  if [ "$2" = 1 ]; then wait=$wait_step; fi
  case "$1" in
    key-comment)   hidden=$'  promote:  # retag latest\n    runs-on: ubuntu-latest\n    steps:\n'"${wait}"$'      - run: crane tag ghcr.io/o/a:1 latest\n' ;;
    steps-comment) hidden=$'  promote:\n    runs-on: ubuntu-latest\n    steps: # retag latest\n'"${wait}"$'      - run: crane tag ghcr.io/o/a:1 latest\n' ;;
    second-list)   hidden=$'    steps:\n'"${wait}"$'      - run: crane tag ghcr.io/o/a:1 latest\n' ;;
    yaml-ext)      f=x.yaml
                   hidden=$'  promote:\n    runs-on: ubuntu-latest\n    steps:\n'"${wait}"$'      - run: crane tag ghcr.io/o/a:1 latest\n' ;;
    flow-job)      hidden=$'  promote: {runs-on: ubuntu-latest, steps: [{run: crane tag ghcr.io/o/a:1 latest}]}\n' ;;
    flow-steps)    hidden=$'  promote:\n    runs-on: ubuntu-latest\n    steps: [{run: crane tag ghcr.io/o/a:1 latest}]\n' ;;
    quoted-jobs)   hidden="" ;;
    wait-after)    if [ "$2" = 1 ]; then
                     hidden=$'  promote:\n    runs-on: ubuntu-latest\n    steps:\n'"${wait}"$'      - run: crane tag ghcr.io/o/a:1 latest\n'
                   else
                     hidden=$'  promote:\n    runs-on: ubuntu-latest\n    steps:\n      - run: crane tag ghcr.io/o/a:1 latest\n'"${wait_step}"
                   fi ;;
    push-quoted)   hidden=$'  promote:\n    runs-on: ubuntu-latest\n    steps:\n'"${wait}"$'      - uses: docker/build-push-action@v6\n        with:\n          push: "true"\n' ;;
    push-caps)     hidden=$'  promote:\n    runs-on: ubuntu-latest\n    steps:\n'"${wait}"$'      - uses: docker/build-push-action@v6\n        with:\n          push: True\n' ;;
    manifest-push) hidden=$'  promote:\n    runs-on: ubuntu-latest\n    steps:\n'"${wait}"$'      - run: docker manifest push ghcr.io/o/a:1\n' ;;
    type-registry) hidden=$'  promote:\n    runs-on: ubuntu-latest\n    steps:\n'"${wait}"$'      - run: docker buildx build --output type=registry -t ghcr.io/o/a:1 .\n' ;;
    outputs-push)  hidden=$'  promote:\n    runs-on: ubuntu-latest\n    steps:\n'"${wait}"$'      - uses: docker/build-push-action@v6\n        with:\n          outputs: type=image,name=ghcr.io/o/a:1,push=true\n' ;;
  esac
  # shellcheck disable=SC2016  # ${{ github.token }} is workflow text, written literally
  {
    printf 'name: fixture\non: push\npermissions:\n  contents: read\n  actions: read\n  packages: write\njobs:\n'
    printf '  build:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: actions/checkout@v4\n'
    printf '      - name: Wait for GHCR cleanup runs to finish\n        env:\n          GH_TOKEN: ${{ github.token }}\n'
    printf '        run: bash scripts/ghcr-publish-lock.sh wait ghcr-cleanup.yml\n'
    printf '      - run: docker push ghcr.io/o/a:1\n'
    printf '%s' "$hidden"
  } > "$d/$f"
  if [ "$1" = quoted-jobs ]; then sed -i.bak 's/^jobs:/"jobs":/' "$d/$f" && rm -f "$d/$f.bak"; fi
}
echo ""
echo "=== (x2) the publisher detection fails closed ==="
for c in key-comment steps-comment second-list yaml-ext flow-job flow-steps quoted-jobs \
         wait-after push-quoted push-caps manifest-push type-registry outputs-push; do
  xfx "$c" 0
  x_scan "$XFX/$c"
  case "$c" in
    second-list) want='^\(x\) x\.yml:build: waits for ghcr-cleanup\.yml before its first publishing step \(steps: list 2\) \(' ;;
    yaml-ext)    want='^\(x\) x\.yaml:promote: waits for ghcr-cleanup\.yml before its first publishing step \(' ;;
    flow-job)    want='^\(x\) x\.yml: a line under jobs: cannot be read as a job key' ;;
    flow-steps)  want='^\(x\) x\.yml:promote: publishes to GHCR, but its steps cannot be read' ;;
    quoted-jobs) want='^\(x\) x\.yml: publishes to GHCR, but in no job that can be read' ;;
    *)           want='^\(x\) x\.yml:promote: waits for ghcr-cleanup\.yml before its first publishing step \(' ;;
  esac
  check_grep_in "(x2) ${c}: the hidden publishing job without the wait step fails a check" "$want" \
    "$(printf '%s\n' ${X_BAD[@]+"${X_BAD[@]}"})"
  case "$c" in flow-*|quoted-*) continue ;; esac
  xfx "$c" 1
  x_scan "$XFX/$c"
  check "(x2) ${c}: control, the same with the wait step, passes every check" \
    "$(printf '%s\n' ${X_BAD[@]+"${X_BAD[@]}"})|$(printf '%s\n' ${X_OK[@]+"${X_OK[@]}"} | grep -c 'before its first publishing step' || true)" \
    "|2"
done
# (w) reads its workflow without strip_comments, so load_steps itself takes a commented steps:.
load_steps $'  j:\n    steps: # c\n      - run: a\n      - run: b\n'
check "(x2) load_steps reads a list whose steps: line has a trailing comment" "${#STEP[@]} ${STEP_LIST[*]-}" "2 0 0"
check "(x) ghcr-purge.sh asks scripts/ghcr-publish-lock.sh (check) for its busy guard" \
  "$(grep -vE '^[[:space:]]*#' "$SCRIPT" | grep -cE 'ghcr-publish-lock\.sh' || true)" 1
check "(x) ghcr-purge.sh has no run-status list of its own (one list, in the lock script)" \
  "$(grep -vE '^[[:space:]]*#' "$SCRIPT" | grep -cE 'in_progress|[?&]status=' || true)" 0

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "=================================================================="
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"
echo "=================================================================="
if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi
exit 0
