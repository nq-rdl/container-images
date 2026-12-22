# Contributing

## Prerequisites

- [pixi](https://pixi.sh) — manages all dev tooling
- `podman` or `docker` with buildx — container builds and smoke tests
- [k3d](https://k3d.io) — lightweight Kubernetes for local smoke tests
- `kubectl` — interacts with k3d clusters during smoke tests

Install everything in one shot:

```bash
make install-deps
```

## Getting started

```bash
make install-deps                # install pixi, container runtime, k3d, kubectl
pixi install
pixi run pre-commit install --hook-type pre-commit --hook-type pre-push
```

## Adding a new image

1. Create `images/<name>/` with:
   - `Containerfile` — must use a UBI base image
   - `image.yaml` — metadata (owners, platforms, tags, support status)
   - `README.md` — image-specific docs
   - `smoke-cmd` — (optional) single line of args passed to the container
     during smoke tests (e.g., `--version`). Without this file the default
     `ENTRYPOINT`/`CMD` is used.
   - For a *chained* image (its base is another image in this repo), see
     [Chained images](#chained-images): an `ARG BASE_CONTAINER` default (a bootstrap
     placeholder digest until the parent is published) and a matching `image.yaml`
     `base.*` block. An in-graph chain also needs a `docker-bake.hcl` target in a group
     listed in `all`, `bake_target` in `image.yaml`, and its scan and attest steps in
     `build.yml`'s bake job.
2. Add a `docker` entry in `.github/dependabot.yml`
3. Run `pixi run lint-all` to validate
4. Open a PR

### Chained images

Some images are *chained*: their base is another image in this repo. The `Containerfile`
takes the parent as `ARG BASE_CONTAINER=ghcr.io/nq-rdl/<parent>:<tag>@sha256:<digest>` and
builds `FROM ${BASE_CONTAINER}`. Chained images are built in one of two ways:

| Build mode | Images | What the `ARG` default is used for |
|------------|--------|------------------------------------|
| In-graph `docker buildx bake` chain (`bake_target` in `image.yaml`) | `datascience` group: `base-notebook-ubi9` → `minimal-notebook-ubi9` → `scipy-notebook-ubi9` (on `docker-stacks-foundation-ubi9`); `jamovi` group: `jamovi-deps-ubi9` → `jamovi-ubi9` (on `r-base-ubi9`) | Standalone builds only (see *Standalone-build contract*). `build.yml`'s bake jobs build the whole chain, and the target's `contexts` + `args` point `BASE_CONTAINER` at the parent built in the same run, so the pinned digest is never pulled. |
| Standalone (no `bake_target`; built by `build.yml`'s per-image matrix) | `datascience-notebook-cuda` (on `scipy-notebook-ubi9`) | The real base of the published image: CI builds it from the pinned digest. |

A chained image's `image.yaml` must name the same parent as its `ARG BASE_CONTAINER` default, as
a block mapping of one-line `key: value` lines, indented with spaces and with a space after each
colon (`registry:ghcr.io` is a string to YAML, not a key): `base.registry` (`ghcr.io`),
`base.repository` (`nq-rdl/<parent>`) and `base.version` (the ARG tag, quoted: YAML reads an
unquoted `4.10` as the number 4.1).

```yaml
base:
  registry: ghcr.io
  repository: nq-rdl/<parent>
  version: "<tag>"
```

A tag bump updates both files in the same PR. Set the `ARG BASE_CONTAINER` default once, before
the first `FROM`: `pixi run policy-check-chained-bases` (see *Checking chained pins*) fails a
default set inside a stage (which cannot change `FROM ${BASE_CONTAINER}`); a bare
`ARG BASE_CONTAINER` in a stage is fine. The chained-pin checks read `image.yaml` with awk, not
yq, so the whole file must keep a layout they can read (see *`image.yaml` layout*).

#### Standalone-build contract

A standalone build must work from the `ARG BASE_CONTAINER` default alone:

```bash
docker build -f images/<name>/Containerfile images/<name>   # or: podman build images/<name>
```

So the default must be:

- `ghcr.io/nq-rdl/<parent>:<tag>@sha256:<64 hex>`, with registry, repository and tag equal to
  `image.yaml` `base.registry`, `base.repository` and `base.version`;
- a digest that exists in GHCR and is an image index covering every platform `image.yaml`
  declares (`platforms:` as a block list of `  - os/arch` items; no key means `linux/amd64`).
  A layout the checks cannot read fails them rather than defaulting (see
  *`image.yaml` layout*).

An old digest stays a valid build input only while GHCR keeps it. Once the parent's tag moves
on, the old digest is untagged, and whether it survives a GHCR cleanup depends on the retention
rules of `scripts/ghcr-purge.sh`. Keep chained pins current (see *Reconciling pins*) rather than
relying on an old digest.

#### Checking chained pins

| Task | Network | In `policy-check` / `lint-all` | Checks |
|------|---------|--------------------------------|--------|
| `pixi run policy-check-chained-bases` | no | yes | Every default is digest-pinned, set before the first `FROM`, and matches `image.yaml` `base.*`. |
| `pixi run policy-check-chained-bases-reachable` | yes (GHCR) | no | Every pinned digest resolves and is an index covering the declared platforms (`tests/test-chained-bases-reachable.sh`). |
| `pixi run test-chained-bases-pinned-fixtures`, `test-repin-chained-base`, `test-chained-bases-reachable-mocked`, `test-platforms-lib`, `test-base-drift-step` | no | yes | Hermetic tests (stub `crane` where a registry is involved) of the pin check's `image.yaml` reader, the repin script, the reachability check, the shared platform helpers and the `base-drift.yml` drift step. |

CI runs all of them in `validate-base-pins.yml`, on pull requests and pushes to `main` that touch
`images/**`, `tests/**`, the repin script, `scripts/lib/**`, `pyproject.toml`, `pixi.lock`, the
setup-crane action or any workflow (`tests/test-crane-version-sync.sh` reads them all).

`policy-check-chained-bases-reachable` is left out of the offline `policy-check` aggregate on
purpose: it needs `crane`, `jq` and the network, it needs GHCR authentication to tell an
unpublished parent from a real error (see *Bootstrap placeholder*), and its result depends on
registry state that changes without a commit. It checks that the pinned digest *exists*, not that
it is current: a stale pin that is still in GHCR passes. Staleness is `base-drift.yml`'s job
(see *Reconciling pins*).

`CHAINED_BASES_STRICT` controls what the reachability check does when `crane` or `jq` is missing.
Unset (the local default), it prints a loud `SKIP` and exits 0, for offline work. Set to `1`
(CI sets it), missing tooling is an `ERROR` and exits 1, so a broken setup step cannot pass
green. It does not change the per-image bootstrap `SKIP` below; in strict mode a run that only
skipped emits a `::warning::`.

```bash
CHAINED_BASES_STRICT=1 pixi run policy-check-chained-bases-reachable
```

#### `image.yaml` layout

Two awk readers parse a chained image's `image.yaml`, one for `base.*` and one for `platforms`.
Each FAILs a layout it cannot read exactly rather than guessing or defaulting, and the file must
pass both.

**`base.*`** is read by `pixi run policy-check-chained-bases` (`read_base` in
`tests/test-chained-bases-pinned.sh`). The check reads the file line by line, so the whole of a
chained image's `image.yaml` must be block YAML that it can read one line at a time: plain keys
(letters, digits, `_ . -`), `- ` list items, plain or quoted values, spaces for indentation, LF
or CRLF line ends, valid UTF-8. A plain value may go on over more-indented lines, but
`base.registry`, `base.repository` and `base.version` must each fit on one line. The check FAILs
a file that has any of these, because YAML could read the `base:` lines differently, or PyYAML
cannot load the file:

- a quoted string or `[...]`/`{...}` that spans lines, a double-quoted escape YAML does not have,
  or anything but a ` # comment` after a closing quote;
- a block scalar (`|`, `>`), a flow collection, an anchor, alias or tag (`&`, `*`, `!`), a quoted
  or `? ` key, or a second YAML document (one `---` before the first key is fine);
- a tab outside a comment line, a NUL, control or other non-printable character, invalid UTF-8, a
  CR outside a CRLF line end, or a Unicode line break (U+0085, U+2028, U+2029);
- `: ` or a final `:` in a plain value, or a line that does not line up with the keys or items
  above it;
- a plain key or value that PyYAML cannot load: `=`, `<<`, `0b_` or `0x_` with no digits, a
  decimal integer of more than 4300 digits, or a key of more than 1024 characters;
- an unquoted key or value that starts with a date (`eol: 2027-06-30`): quote it.

Some of the check's rules are stricter than YAML (fail-closed). PyYAML loads a block scalar, a
one-line flow collection, a valid date, `"x"#c`, a `- ` or quoted line that continues a plain
value, a surrogate escape (`"\uD800"`) and more than 100 nested blocks, but the check FAILs each.
The check needs `cmp` (diffutils), which ubi9 and ubi-minimal images do not have: without it,
every chained image FAILs with "cannot be checked for NUL bytes".

**`platforms`** is read by the reachability check and the repin script (so also by
`base-drift.yml`'s chained reconcile), with `declared_platforms` in `scripts/lib/platforms.sh`: a
top-level `platforms:` key with nothing but a comment after the colon, then `  - os/arch` items
at one indentation, each plain or quoted (a plain one not a YAML bool or null word such as `no`);
no key means `linux/amd64`. That reader follows only a simple layout: keys at column 0 (plain, or
quoted without escapes), quoted values and `[ ]` lists closed on their line, block scalars and
plain text continued on more-indented lines, an optional leading `---`. Any other layout (a flow
list as the `platforms:` value, an anchor or tag on a key, an indented or multi-document file, a
multi-line quoted value, ...) fails these checks rather than defaulting.

The two rule sets differ, and a chained `image.yaml` must keep both:

- `declared_platforms` reads some lines that the `base.*` rules FAIL anywhere in the file: a
  quoted key, a space before a key's colon, a one-line `[ ]` list, a block scalar, an anchor, tag
  or alias on a value, a tab, a final `...`. `policy-check-chained-bases` still FAILs them.
- `declared_platforms` FAILs some that the `base.*` rules accept: a `- ` item at column 0 (indent
  the items of `platforms:` and of every other top-level list), a top-level key that starts with
  a digit, a second `platforms:` key, and a `platforms:` key with a value on its line or with no
  items.

#### Bootstrap placeholder

A brand-new chain ships with an all-zeros digest, because the parent is not published yet:

```
ARG BASE_CONTAINER=ghcr.io/nq-rdl/r-base-ubi9:4.5.0@sha256:0000…0000
```

When the parent tag does not exist yet, GHCR answers `MANIFEST_UNKNOWN`, and both the
reachability check and `scripts/repin-chained-base.sh` treat that as a per-image **bootstrap
SKIP** (exit 0), also in strict mode. This needs an **authenticated** `crane`: anonymous GHCR
answers `DENIED` for a package that does not exist yet, and `DENIED` is a failure, as are
other registry errors and a pinned digest that does not resolve. `validate-base-pins.yml` and
`base-drift.yml` log in to GHCR with the workflow token; locally:

```bash
echo "$GH_TOKEN" | pixi run -- crane auth login ghcr.io -u <your-github-username> --password-stdin
```

Once the parent's first publish lands, the placeholder fails the reachability check (pinned
digest unreachable) until it is repinned. The next weekly or manually dispatched
`base-drift.yml` run opens that repin PR; you can also repin by hand (below).

#### Reconciling pins (drift)

`base-drift.yml` keeps both kinds of base pin current:

| Pin | Example | Reconciled by |
|-----|---------|---------------|
| External `FROM` digest | `FROM registry.access.redhat.com/ubi9/ubi:9.8@sha256:…` | The workflow's own `FROM` loop. |
| Chained `ARG BASE_CONTAINER` | `ARG BASE_CONTAINER=ghcr.io/nq-rdl/<parent>:<tag>@sha256:…` | `scripts/repin-chained-base.sh images/<image>`, run by the workflow. |

Both run weekly (Monday 07:00 UTC) and on `workflow_dispatch`; dispatch it from `main`. A run on
any other branch is a test run: its PRs target that branch, from `base-drift-test/<branch>/<image>`.
Each image gets one `base-drift/<image>` branch, re-pushed only when its bumped `Containerfile`
changes, and one open `image(<image>): bump base image digest` PR.
Before rewriting a pin, both check that the new digest is an image index covering the platforms
in `image.yaml`. A `FROM` digest that fails that check is reported (`::error::`) and the image is
skipped. For a chained pin, an unpublished parent is a bootstrap SKIP; any other failure
(registry error, platform coverage, unreadable `image.yaml`) leaves the file unchanged and fails
that image's matrix job.

The PRs are opened with the release bot's App token, so the normal PR checks run on them. They
add no changie fragment and are labelled `skip-changelog`.

**Expected churn.** `build.yml`'s `bake` and `bake-jamovi` jobs run on every push to `main` that
touches `images/**` and republish both chains, with new digests even when nothing in the chain
changed. So the in-graph chained pins drift after almost every merge, and base-drift keeps their
PRs open. Those PRs only affect standalone builds and are low priority. The
`datascience-notebook-cuda` PR changes the base of a published image: review and merge it
promptly.

**By hand** (the same script the workflow runs):

```bash
# Authenticate crane to GHCR (see Bootstrap placeholder), then repin every chained image:
pixi run repin-chained-bases
# or one image:
pixi run repin-chained-bases images/jamovi-ubi9
```

The script resolves each chained image's parent tag to its current digest, checks that digest
covers the platforms in `image.yaml`, then rewrites the `ARG BASE_CONTAINER` default (and a
`BOOTSTRAP PLACEHOLDER` comment block above it). It is idempotent, and fail-closed: an auth,
network or platform-coverage failure leaves that file untouched and exits non-zero. Then:

1. Run `pixi run policy-check-chained-bases-reachable`; it should PASS.
2. Add a changie fragment (`changie new`).
3. Commit and open a PR.

## Image naming convention

Images follow the pattern `{service}-ubi{major}:{service_version}`.

### Image names

The image name encodes the service and the UBI major version:

```
ghcr.io/nq-rdl/{service}-ubi{major}
```

When a new UBI major version ships (e.g., UBI 10), a new image is created
(`{service}-ubi10`). The previous image continues receiving patches until EOL.

A convenience image without the UBI suffix (`{service}`) tracks the latest
UBI major version and is suitable for local development only.

### Tags

| Tag | Meaning |
|-----|---------|
| `{version}` | Specific service version, latest UBI patch (e.g., `1.1.42`) |
| `{major.minor}` | Latest patch of that minor (e.g., `1.1`) |
| `latest` | Latest service version, latest UBI patch |

### Tag semantics by image variant

| Reference | Service version | UBI major |
|-----------|----------------|-----------|
| `{service}-ubi{major}:{version}` | Pinned | Pinned |
| `{service}-ubi{major}:latest` | Latest | Pinned |
| `{service}:{version}` | Pinned | Latest |
| `{service}:latest` | Latest | Latest |

### Production usage

Pin by `@sha256:…` digest in production manifests. Tags are mutable — merging a
base-digest bump (or any image change) rebuilds and moves the tag to the new
digest. Rebuilds are commit-driven, not a daily cron.

### Rollback

Tags are digest-pinned in git, so rollback is a git revert:

1. `git revert <digest-bump-commit>` (or restore the previous `@sha256:` in the
   image's `Containerfile`) and merge.
2. The merge to `main` rebuilds and re-points the tag to the previous digest.
   For an immediate fix, `workflow_dispatch` **Build Images** with the specific
   `image` from the last known-good commit.

## GHCR retention & cleanup

`.github/workflows/ghcr-cleanup.yml` runs `scripts/ghcr-purge.sh` every Sunday
at 03:17 UTC. It deletes the GHCR versions of this repo's images that nothing can
pull any more. **It is report-only until a maintainer enables deletion** (see the
runbook below). Until then each run only plans: its summary table and the
`ghcr-cleanup-plan-*` artifact show what it would delete.

### What is retained

Only this repo's packages are touched: the `name:` of each `images/*/image.yaml`
whose directory has a `Containerfile` (the name must equal the directory), plus
its `{service}` alias. Within each package a version is deleted only if none of
the following reaches it:

- every tag in the registry (not only the tags in `image.yaml`), and every
  version the Packages API shows as tagged;
- every `ghcr.io/nq-rdl/<package>[:tag]@sha256:…` digest pinned in
  `images/*/Containerfile` or `docker-bake.hcl` (the chained-image pins) on the
  default branch, whatever branch a manual run is started from;
- every untagged version created or updated in the last 30 days
  (`min_age_days`), and every version whose creation or update time cannot be
  read;
- the newest superseded build (an old untagged index or manifest that no other
  version references) that no other rule keeps.

Reachable means the version itself plus everything it leads to. That includes
every platform child of a multi-arch index, buildx attestation manifests, any
manifest whose `subject` is kept, and the `subject` of every kept manifest (with
that subject's own children), repeated until nothing new is reached. If anything
is uncertain the package is skipped and the run fails. That happens when a tag
points outside the version listing, a repo pin is missing from the version
listing while the registry still serves it (or cannot say that it does not), a
manifest cannot be fetched or read, a kept manifest references a missing digest
(a child, or a kept referrer's subject), the repo pins cannot be read, or more
than 100 versions would go. Planning and the post-delete verify read every
manifest the same strict way (`scripts/ghcr-cleanup-manifest.jq`): it must be
one JSON object whose `manifests`, if any, is a list of descriptors and whose
`subject`, if any, is a descriptor, each with a sha256 digest. A repo pin the
registry does not have at all only gets a note in the plan. Each package's tags
are re-checked just before its versions are deleted. After the deletions, a
post-delete verify lists the package's tags again: every tag the plan saw must
still exist, and everything that a tag (where it points now), a kept tagged
version or a repo pin reaches must still resolve. A manifest that cannot be
read counts as not resolving. Otherwise the run fails and prints the restore
commands.

### Cleanup and builds never overlap

A cleanup must not delete a version while a build pushes an index that reuses
it. The two sides exclude each other through the GHCR publish lock
(`scripts/ghcr-publish-lock.sh`), using the run statuses the Actions API reports.
A run counts as active while it is requested, pending, waiting, queued or in
progress. It is in progress once a runner runs its job; only then do its steps
run.

- The cleanup stops while any **Build Images** (`build.yml`) run is active. It
  checks before it lists anything, and again right before each package's first
  deletion. If a build has started by then, that package and the ones after it
  are not applied (`not_applied` in the plan), and the next run retries.
- Every `build.yml` job that pushes to GHCR (`build`, `publish-aliases`, `bake`,
  `bake-jamovi`) runs a **Wait for GHCR cleanup runs to finish** step right
  after its checkout, before it builds or pushes anything. That step waits
  while a GHCR Cleanup run is in progress, report-only runs included. A
  cleanup run that is only requested, pending, waiting or queued does not hold
  it. If a cleanup is still in progress after 90 minutes, the job fails rather
  than push. Re-run it once the cleanup has finished. The 90 minutes run on the
  clock from the start of the step, so time spent in Actions API calls counts
  too, and each call is cut off when the time is up (with coreutils `timeout`,
  which GitHub's Ubuntu runners have). Without `timeout` a call is not cut
  off: a look that still finds a cleanup in progress, or gets an error, fails
  the job once it ends after the 90 minutes, but a look that finds no cleanup
  in progress lets the job push however late it answers. That is safe: the
  answer is from after the build became active. A cleanup that was not in
  progress then had either ended, or had not yet checked for builds and stops
  at any check it makes while the build is active (see below). An Actions API
  error is retried up to 3 times, with the same backoff and within the same 90
  minutes; a fourth error in a row fails the job rather than push. Only a look
  in which every query answered, and found no cleanup in progress, lets the
  job push.

The repo pins are read once, from the default branch as the run checked it
out. A merge to the default branch during the run could pin a version that the
run is about to delete, and the build check does not see merges. So right
before each package's first deletion, just before that build check, the run
also reads the default branch's head through the API. If the head has moved,
the API's comparison must show that no file the pin scan reads
(`images/*/Containerfile`, `docker-bake.hcl`) has changed. If one has, or may
have (rewritten history, or 300 or more changed files, the most the comparison
lists), that package and the ones after it are not applied, with a notice, and
the next run re-plans with the new pins. If the API cannot answer, they are not
applied either, and the run fails.

A deletion and a push cannot overlap. A cleanup deletes only while it is in
progress, and only after its own check for builds in all five statuses. A build
is active before any of its jobs waits.

- A build that is active at the cleanup's last check stops the deletions.
- A build that had ended by that check made all its pushes before it.
- A build that becomes active after that check looks after it too. It finds the
  cleanup in progress, because the cleanup has been in progress since before
  the check, and waits for it to end. Or the cleanup has already ended.
- A cleanup that is only queued when a build looks has not checked yet and
  deletes nothing. A check it makes while the build is still active, as the
  build is until after its last push, sees the build and stops the cleanup
  before it deletes. A check after the build has ended lets the cleanup go
  ahead, which is safe because the build's pushes are done.

So the wait step does not wait for a queued cleanup. Waiting would deadlock: if
publishing jobs that wait held every runner slot, a queued cleanup would never
get a runner, and the builds would wait until their 90 minutes ran out. The
cleanup never waits, so it cannot deadlock. It keeps all five statuses, because
stopping for a queued build only defers the cleanup, and it also catches a
queued build whose older `build.yml` has no wait step. `build.yml` has no
`concurrency:` group, because GitHub would cancel older pending builds, and
`build.yml` builds only the images changed by its push.

The lock rests on these assumptions:

- **The Actions API is fresh.** It reports a build as active as soon as the
  build is active. It reports a cleanup run as in progress by the time the
  cleanup first checks for builds; by then the cleanup has spent its checkout,
  setup and pre-flight test in progress.
- **Every `build.yml` that can still run has the wait step.** A manual run of
  **Build Images** from a branch that predates the lock, or a re-run of a build
  that predates it (GitHub allows re-runs for 30 days), uses that older
  `build.yml` and pushes without waiting. The cleanup's per-package check still
  sees such a run, because it is a `build.yml` run. The exposure is a run that
  becomes active after a package's last check, during the seconds to minutes
  until that package's last deletion. While deletion is enabled, do not start
  or re-run such a build. Enabling deletion therefore waits until none can
  still run (the prerequisite in "Enabling deletion" below).

Pull request builds run the wait step too. They query the Actions API and wait
while a cleanup run is in progress, for example during the Sunday 03:17 UTC run.
Any active `build.yml` run, a pull request's included, also stops a cleanup.

GitHub registers `ghcr-cleanup.yml` only once it is on the default branch,
because it has only schedule and manual triggers. Until then the API answers
404 when asked for its runs, and no cleanup run can exist. The wait step treats
that 404 as "no cleanup run" only after the repository's workflow list confirms
that `ghcr-cleanup.yml` is not on it. Any other error fails the step.

A job that pushes to GHCR needs the same wait step, and its token needs
`actions: read`. If the job is in a workflow other than `build.yml`, add that
workflow to `GHCR_CLEANUP_BUSY_WORKFLOWS` in `ghcr-cleanup.yml`.
`tests/test-ghcr-cleanup.sh` fails until all of these are in place. It finds
publishing jobs by matching their commands and `with:` settings, so treat it as a
regression guard, not a proof: a push hidden behind a local action, a script or a
reusable workflow is not detected, and still needs the wait step. A push from
outside GitHub Actions, for example from a laptop, is not covered by the lock.
Neither would a deletion from outside the GHCR Cleanup workflow be, because
builds wait only for that workflow's runs. So `scripts/ghcr-purge.sh --apply`
refuses to run (exit 2) anywhere but in a `ghcr-cleanup.yml` run. The workflow
path is matched exactly. A local `act` run of `ghcr-cleanup.yml` sets the same
variables but is invisible to builds, so do not apply under `act` either.

A digest pinned **outside this repo** (for example in a production manifest) is
only guaranteed to survive while a tag points at it, for 30 days after it was
last created or updated, or while it is the package's newest superseded build.
After that a cleanup may delete it.

### Enabling deletion

**Prerequisite: every `build.yml` that can still run has the wait step.** The
lock rests on this (see "The lock rests on these assumptions" above): a build
that runs an older `build.yml` pushes without waiting. Do not set
`GHCR_CLEANUP_APPLY` (step 3) until both of these hold:

- **At least 30 days have passed since the publish lock reached the default
  branch.** GitHub allows a re-run for 30 days, and a re-run of a build that
  predates the lock uses that older `build.yml`.
- **No branch that predates the lock is still used for manual Build Images
  runs**, unless it has merged the default branch since the lock reached it. A
  manual run uses its branch's `build.yml`.

Until then leave `GHCR_CLEANUP_APPLY` unset: the weekly run only reports.
Steps 1 and 2 can be done in the meantime. To check both conditions:

```bash
git fetch --prune origin
# The date the lock reached the default branch; deletion can be enabled 30 days later.
git log origin/main --first-parent --diff-filter=A --format='%cs %h %s' -- scripts/ghcr-publish-lock.sh
# Branches whose build.yml has no wait step. Do not start Build Images from one of
# them; merge the default branch into it first.
for b in $(git branch -r --format='%(refname:short)'); do
  git grep -q 'ghcr-publish-lock.sh wait' "$b" -- .github/workflows/build.yml || echo "$b"
done
```

1. Give this repository the **Admin** role on every allowlisted package, both
   the canonical `-ubi9` and the alias (package page → **Package settings** →
   **Manage Actions access**). Without that role the workflow's `GITHUB_TOKEN`
   may be unable to list or delete that package's versions. What the run does
   then depends on GitHub's answer:
   - **HTTP 404** (the package is invisible to the token): the package is
     `SKIP`ped with a warning annotation, and the run still exits 0;
   - any other listing error: the package is aborted and the run exits 1;
   - a refused delete: that deletion is reported as failed and the run exits 1.

   `build.yml` publishes every allowlisted package, aliases included, so a
   `SKIP` row means the token cannot see that package, unless it is a new image
   that has not been published yet.
2. **Actions** → **GHCR Cleanup** → **Run workflow** with `apply` unticked.
   Review the summary table and the plan artifact:

   ```bash
   jq -r '.packages[] | select(.status == "skip") | "SKIP   \(.package) \(.reason)"' \
     ghcr-cleanup-plan.json
   jq -r '.packages[] | select(.package == "bun-ubi9")
          | (.keep[] | "KEEP   \(.digest) \(.id) \(.why) \(.tags | join(","))"),
            (.delete[] | "DELETE \(.digest) \(.id)")' ghcr-cleanup-plan.json
   # The digests to compare: each tag's index and its platform children.
   crane digest ghcr.io/nq-rdl/bun-ubi9:latest
   crane manifest ghcr.io/nq-rdl/bun-ubi9:latest | jq '.manifests[] | {digest, platform}'
   ```

   Any `SKIP` row needs step 1 (or is a new image that has not been
   published yet). For a multi-arch package (`bun-ubi9`), each tagged index and
   both of its `linux/amd64` and `linux/arm64` children must be `KEEP`. For a
   bake image (`r-base-ubi9`), the index, its platform child and its
   attestation manifest must be `KEEP`, as must the digest `jamovi-deps-ubi9`
   pins and its children.
3. Once the prerequisite above holds, set the repository variable
   `GHCR_CLEANUP_APPLY` to `true` (**Settings** →
   **Secrets and variables** → **Actions** → **Variables**). Then run the
   workflow from the default branch (`main`) with `apply` ticked and
   `package` set to one package, e.g. `bun-ubi9`. A manual run started from
   any other branch or tag only reports, even with `apply` ticked. The
   workflow is the only way to delete: a local run of the script only plans.
4. Check that the run's post-delete verify passed, then pull on both
   architectures:

   ```bash
   docker pull --platform linux/amd64 ghcr.io/nq-rdl/bun-ubi9:latest
   docker pull --platform linux/arm64 ghcr.io/nq-rdl/bun-ubi9:latest
   ```

5. From then on the weekly schedule deletes. To pause it, delete the
   `GHCR_CLEANUP_APPLY` variable or set it to `false`. (Any capitalisation of
   `true` counts as `true`, because GitHub compares strings case-insensitively.)

GitHub may refuse to delete a public version with more than 5,000 downloads.
If it does, the run reports that deletion as failed and keeps that version's
children.

To plan locally, run `pixi run -- bash scripts/ghcr-purge.sh --package bun-ubi9`.
This needs `gh` logged in with a token that can read the org's packages, and
crane logged in to `ghcr.io` for private packages. It also takes
`--min-age-days`, `--keep-superseded`, `--max-delete` and `--plan-out`. A local
run only plans. Deleting is supported only from the GHCR Cleanup workflow: the
script refuses `--apply` (exit 2) unless it runs in a `ghcr-cleanup.yml` run
(`GHCR_CLEANUP_BUSY_WORKFLOWS`, `GITHUB_REPOSITORY`, and a
`GITHUB_WORKFLOW_REF` that names `.github/workflows/ghcr-cleanup.yml`).
`GHCR_PURGE_ALLOW_APPLY_OUTSIDE_WORKFLOW=1` lifts that rule for the hermetic
tests only, which use a stub `gh` and `crane`; never set it anywhere else. The
tests run with `pixi run test-ghcr-cleanup`.

### Restoring a deleted version

GHCR keeps deleted versions restorable for 30 days, and the plan artifact is
kept for 30 days too. Its `packages[].applied.deleted` lists the version ids each
run deleted. The plan is rewritten after each package, through a temp file
renamed over it, so the artifact of a run that was cancelled or timed out is
never half-written and still has them for every package it finished.
A package cut off part-way has no `applied`: restore from its `delete` list,
where ids that were never deleted just fail to restore. If the post-delete
verify fails, the job log prints the restore commands for that package, and
the run deletes nothing more: every package after it is recorded with
`not_applied` (nothing of it was deleted) and the run fails. To restore one
version (a restore deletes nothing, so it can run from anywhere; deleting
again goes through the workflow):

```bash
gh api -X POST /orgs/nq-rdl/packages/container/<package>/versions/<id>/restore
```

## Containerfile conventions

- Use `Containerfile`, not `Dockerfile`
- Base image must be from `registry.access.redhat.com/ubi*` or `registry.redhat.io/ubi*`,
  or be a UBI-rooted `ghcr.io/nq-rdl/*` image from this repo (see *Chained images*).
  A vendor base with no UBI equivalent needs a reviewed exception in
  `non_ubi_base_exceptions` (`policy/base_image.rego`), naming the image it covers and a
  tracking issue for its migration. Adding one is a policy change, not a formality.
- Pin the base image by digest (`registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:…`);
  the `base-drift.yml` workflow opens a PR to bump the digest when the upstream tag moves.
  These PRs run the normal PR checks and carry `skip-changelog`. The weekly run re-pushes an open
  `base-drift/<image>` branch only if its bumped `Containerfile` changes (e.g. the digest moved
  again), so "Update branch" on one is safe.
  Chained `ARG BASE_CONTAINER` pins are reconciled by the same workflow (see *Chained images*).
  Pin runtime versions via `ARG`.
- Include OCI labels: `org.opencontainers.image.title`, `.description`, `.source`, `.vendor`, `.licenses`
- Set `org.opencontainers.image.vendor` to `"Research Data Laboratory"` — this value must be consistent across all images
- Keep `org.opencontainers.image.title` in the final stage equal to the image's directory
  name (`[image_title]`); policy waivers are keyed on it
- End the final stage on a non-root `USER` (`[nonroot_user]`), e.g. `USER 1001`. Chained
  images restate it, because the policy cannot see the parent image. A variable `USER`
  needs a non-root `ARG` default or `ENV` value in the same file, unless the parent image
  sets it (`USER ${NB_UID}` in the notebook chain). An image that cannot
  run as non-root yet needs a waiver: an entry in `policy_waivers` (`policy/waivers.rego`)
  naming a tracking issue, the snapshot in `policy/waivers_test.rego` updated, and a row in
  the [waiver register](docs/is18-controls.md#waiver-register). As with a base-image
  exception, adding one is a policy change, not a formality.
- Never turn off TLS verification or package signature checks (`curl -k`, `--insecure`,
  `sslverify=0`, `--nogpgcheck`, `gpgcheck=0`, ...; `[no_tls_bypass]`,
  `[no_signature_bypass]`). Behind a TLS-intercepting proxy, trust its CA instead
- Fetch over `https://`, not `http://` (`[no_plaintext_http]`; loopback and `*_proxy`
  values are exempt)
- A remote `ADD` needs `--checksum=` (`[no_remote_add]`); the usual idiom is `curl -fsSL`
  followed by `sha256sum -c`. A source that starts with a variable (`ADD ${URL}`) counts as
  remote unless the stage gives it a local value. A remote `ONBUILD ADD` is always denied,
  because the policy cannot see its flags
- No credentials in `ENV` or `ARG` (`[no_secret_env_arg]`): both persist in the image. Pass
  build secrets with `RUN --mount=type=secret`
- Clean up package caches (`microdnf clean all`)

These rules are the repository's IS18 / DES / Essential Eight controls. What each one
covers, its limits and the current waivers are in
[`docs/is18-controls.md`](docs/is18-controls.md).

## Local checks

```bash
pixi run lint-all                  # hadolint + shellcheck + actionlint + changie length + all policies
pixi run policy-check              # all OPA/Conftest policies + rego unit tests + workflow tag checks
pixi run policy-verify             # rego unit tests for the policies (policy/**/*_test.rego)
pixi run policy-check-containerfiles # Containerfile policies only
pixi run policy-check-image-meta   # image.yaml tags, owners and support.status/eol checks
pixi run policy-check-workflow-tags # build workflow tag compliance
pixi run policy-check-chained-bases  # chained ARG BASE_CONTAINER pins: digest + image.yaml base.* (offline)
pixi run policy-check-chained-bases-reachable # chained pins resolve in GHCR (network; not in policy-check)
pixi run repin-chained-bases       # repin chained images to their parents' current digests (network)
pixi run policy-check-crane-pin    # CI's crane matches pixi.lock, with a pinned checksum
pixi run test-repin-chained-base   # hermetic: repin script (stub crane)
pixi run test-chained-bases-reachable-mocked # hermetic: GHCR reachability check (stub crane)
pixi run test-chained-bases-pinned-fixtures  # hermetic: chained pin/image.yaml check
pixi run test-crane-version-sync-fixtures    # hermetic: crane pin check
pixi run test-platforms-lib        # hermetic: shared platform helpers (scripts/lib/platforms.sh)
pixi run test-base-drift-step      # hermetic: base-drift.yml drift step (stub crane + yq)
pixi run test-conftest-version-sync # policy.yml's pinned conftest matches pixi.lock
pixi run lint-changie              # changie fragment length (fragments added on this branch)
pixi run lint-containerfiles       # hadolint only
pixi run pre-commit-run            # all pre-commit hooks
pixi run trivy-scan                # Trivy vulnerability scan (CRITICAL/HIGH)
pixi run smoke-test                # build all images + k3d cluster test
```

## Changelog

Every PR must include a changie fragment describing the change.
[Install changie](https://changie.dev/guide/installation/) (`brew install changie`
or `go install github.com/miniscruff/changie@latest`), then run:

```bash
changie new
```

A soft reminder appears on `git commit` if no fragment exists. On `git push`, the
check is enforced — pushes are blocked until a fragment is added. If a PR genuinely
needs no changelog entry, bypass with `SKIP_CHANGELOG=1 git push`.

The same check runs in CI on every PR (`.github/workflows/changelog-check.yml`),
which the local pre-push hook cannot be made to skip from a forked PR. To skip it
for a PR that needs no entry, apply the `skip-changelog` label.

### Keep fragments short

**One idea per fragment.** Each fragment `body` has a hard **200-character cap**
(`.changie.yaml` `body.maxLength`). Changie has no `lint` command, so the cap is
enforced three ways:

1. `changie new` rejects an over-long body at creation (interactive prompt and
   `--body` alike).
2. The `changie fragment length` pre-commit hook (`scripts/check-changie-length.sh`
   → `scripts/check_changie_length.py`, also `pixi run lint-changie`) re-lints the
   fragments *added* on your branch — those added since the merge-base with
   `origin/main` (`CHANGIE_BASE_REF` overrides it, e.g. `upstream/main` on a fork
   whose `origin/main` is stale), plus any staged as added — catching fragments
   written directly, bypassing the prompt. `SKIP=changie-length git commit` bypasses
   the hook for one commit.
3. CI (`.github/workflows/changelog-check.yml`) re-lints the fragments the PR adds.

The cap is **per fragment, not per change** — there is no limit on how many
fragments a branch adds, so split a large change into several: run `changie new`
once per idea (`Added: thing 1`, `Added: thing 2`, …) rather than packing
everything into one run-on body. Only *added* fragments are linted: released
versions (`.changes/<version>.md`) and pre-existing unreleased fragments are never
retroactively flagged. Override the limit for a run with `CHANGIE_MAX_BODY_LENGTH`
(keep it in sync with `.changie.yaml`). The linter's own tests run locally with
`pixi run test-changie-length` and in CI as the `changie-length-tests` job.

## Releasing

A release is a changelog + GitHub Release marker **for the repository**. Container
images are published continuously by `build.yml` (tagged by *service* version, e.g.
`jamovi 1.1.42`) and are **not** tied to repository releases — a `vX.Y.Z` tag never
rebuilds images.

Releases are cut through a reviewable pull request — never by pushing a `v*` tag
locally. `VERSION` is the single version source. The full runbook (preconditions,
partial-failure recovery, one-time repo settings) lives in
[`docs/releasing.md`](docs/releasing.md); the short version:

1. Make sure every change you want included has a changie fragment in
   `.changes/unreleased/` (enforced on PRs by `changelog-check.yml`).
2. **Actions** tab → **"Release — Prepare PR"** → **Run workflow**, entering the
   `version` as `X.Y.Z` with no leading `v` and no zero-padded components
   (`1.0.00` is rejected). Choose it per [SemVer](https://semver.org) and the
   changie kinds in `.changie.yaml` (`Added`/`Deprecated` → minor,
   `Changed`/`Removed` → major, `Fixed`/`Security` → patch); it must be strictly
   greater than the current `VERSION`.
3. The workflow batches the changelog, stamps `VERSION` (and `pyproject.toml`), and
   opens a `release/v<version>` PR labelled `skip-changelog`. Review the diff, then
   squash-merge once green — **merging is the release gate**.
4. On merge, **"Release — Finalize on merge"** tags `v<version>` on the squash-merge
   commit and publishes the GitHub Release from `.changes/<version>.md`.

Three workflows drive this: `release-prepare.yml` (opens the PR), `release-pr-guard.yml`
(fails a stale release PR whose version is not greater than `main`'s `VERSION`), and
`release-finalize.yml` (tags + publishes on merge, idempotent for safe re-runs). All
writes authenticate as the `nq-rdl-release-bot` GitHub App (`vars.RELEASE_APP_ID` +
`secrets.RELEASE_APP_PRIVATE_KEY`); the same App drives the sibling repos
(`agent-skills`, `agent-extensions`) under the same flow. Because the flow never
pushes to `main` (all release content lands via the merged PR), the App needs no
branch-protection bypass. See [`docs/branch-protection.md`](docs/branch-protection.md)
for which status checks gate `main`.

Prepare runs a pinned Changie (`version:` on the `changie-action` step in
`release-prepare.yml`), so an unchanged workflow always batches the same changelog;
bump the pin deliberately on a normal PR, and the weekly `changie-pin-check.yml`
workflow opens a `changie-pin` tracking issue when it falls behind upstream — it
only notifies. Finalize fails closed rather than guessing: a foreign `v<version>`
tag, a release without its tag, or a remote lookup error all stop the run, and
finalize runs share one global FIFO queue so two release PRs merged close together
cannot race — see the recovery runbook in
[`docs/releasing.md`](docs/releasing.md#partial-failure-recovery).

## Smoke tests

On `git push`, a smoke test runs automatically (via pre-commit pre-push hook)
that:

1. **Builds every image** under `images/` with your container runtime
   (docker or podman)
2. **Runs each image** with `docker`/`podman run` to verify it starts
   correctly outside Kubernetes
3. **Creates a temporary k3d cluster**, imports the built images, and verifies
   each one starts as a pod

If an image directory contains a `smoke-cmd` file, its first line is passed
as arguments to the container in phases 2 and 3 (e.g., `--version` or
`spark-submit --version`). Without this file the default `ENTRYPOINT`/`CMD`
is used.

To run manually:

```bash
scripts/smoke-test.sh
```

To bypass on a push (e.g., docs-only change):

```bash
SKIP_SMOKE=1 git push
```

## Trivy vulnerability scan

A Trivy scan runs on `git push` (via pre-push hook) after the smoke test.
It checks every image under `images/` for fixable **CRITICAL** and **HIGH**
severity vulnerabilities — the same severity filter and `ignore-unfixed`
setting used by CI in `build.yml`. Unlike CI (which uploads SARIF results
without blocking), the local hook **blocks the push** when fixable
vulnerabilities are found so they can be addressed before review.

Images are reused from the smoke-test build cache when available; otherwise
Trivy builds them first.

To run manually:

```bash
scripts/trivy-scan.sh
```

To bypass on a push:

```bash
SKIP_TRIVY=1 git push
```

## Pre-commit hooks

Pre-commit runs automatically on `git commit` and `git push` after hook
installation. Hooks include: hadolint, shellcheck, actionlint, gitleaks, conftest
policy checks, changie fragment check, changie fragment length, smoke tests,
trailing whitespace, and end-of-file fixer.

| Hook | Stage |
|------|-------|
| trailing-whitespace | commit |
| end-of-file-fixer | commit |
| check-yaml | commit |
| check-merge-conflict | commit |
| gitleaks | commit |
| hadolint | commit |
| shellcheck | commit |
| actionlint | commit |
| conftest | commit |
| changie fragment reminder | commit |
| changie fragment length | commit |
| changie fragment required | push |
| smoke test (build + container run + k3d) | push |
| trivy vulnerability scan | push |
