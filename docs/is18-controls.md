# IS18, DES and Essential Eight: container image controls

This page maps the Queensland Government *Information and cyber security policy* (IS18)
to the controls this repository enforces on the images it builds. It records each control's
limits and the waivers that are in force.

> **Scope.** These are technical controls and the evidence that they run. They are **not**
> IS18 compliance. IS18 compliance is an organisational attestation: an agency runs an ISMS
> based on ISO 27001, manages security risk, picks its Essential Eight maturity targets,
> obtains security assurance and has its accountable officer attest to it (IS18 Requirements
> 1 to 5). An agency can cite this page as evidence for the container images it deploys. It
> cannot use it in place of that process. Runtime configuration (TLS on the service,
> `securityContext`, network policy, secrets management, backups) belongs to the deployment,
> not to the image.

## Source requirements

- **IS18 v10.0.0** (effective June 2026), *Requirement 3: Agencies must meet minimum
  information security requirements*. Agencies must comply with the *Data encryption
  standard* (DES) and implement the ASD *Essential Eight* strategies. Requirement 3 also
  names the QGISCF and QGAF, which are classification and authentication frameworks with
  nothing to enforce in an image.
- **DES Final v2.0.0** (effective March 2025): "All network traffic SHALL be encrypted
  using ASD Approved Cryptographic Protocols [ISM-0469] where possible", "HTTPS SHALL be
  used for all web site and web application traffic [ISM-1552]", algorithms must be
  ASD-approved (AACA) [ISM-0471], and keys "stored with either a suitable passphrase or
  appropriate access controls".
- **ASD Essential Eight**: patch applications, patch operating systems, multi-factor
  authentication, restrict administrative privileges, application control, restrict
  Microsoft Office macros, user application hardening, regular backups.

Links: [IS18](https://www.forgov.qld.gov.au/information-technology/queensland-government-enterprise-architecture-qgea/qgea-directions-and-guidance/qgea-policies-standards-and-guidelines/information-security-policy-is18),
[DES](https://www.forgov.qld.gov.au/information-technology/queensland-government-enterprise-architecture-qgea/qgea-directions-and-guidance/qgea-policies-standards-and-guidelines/data-encryption-standard).

## How the rules run

| What | Policy | Runs in |
|---|---|---|
| Containerfile rules (package `main`) | `policy/*.rego` | `pixi run policy-check-containerfiles`, the pre-commit `conftest` hook (staged Containerfiles), `policy.yml` |
| `image.yaml` rules (package `image_meta`) | `policy/image-meta/*.rego` | `pixi run policy-check-image-meta`, `policy.yml` |
| Rule unit tests | `policy/**/*_test.rego` | `pixi run policy-verify` (`conftest verify`), `policy.yml` |
| Rules run by the real parser on fixtures | `tests/test-policy-fixtures.sh` | `pixi run test-policy-fixtures`, `policy.yml` |

`pixi run policy-check` runs all of these. `policy.yml` runs on pull requests that touch
`images/`, `policy/`, `tests/`, `pyproject.toml` or `pixi.lock`, and again on `main` after
merge. It has a `paths:` filter, so it cannot be a required status check (see
[branch-protection.md](branch-protection.md)).
Before it installs its own conftest, it checks that the pinned `CONFTEST_VERSION`, and the
tarball its checksum comment names, match the conftest in `pixi.lock`
(`pixi run test-conftest-version-sync`).
Every IS18 / DES / Essential Eight rule message starts with its rule id, for example
`[nonroot_user]`. The older `base_image.rego`, `labels.rego` and `image-meta/tags.rego`
messages have no prefix.

## Threat model

The Containerfile rules are static guardrails. They read each Containerfile's text, one file
at a time, and catch accidental or explicit misconfiguration: a TLS or signature check turned
off, a plaintext `http://` fetch, an unpinned remote `ADD`, an image that ends as root, a
credential in an `ENV` or `ARG`. They read words the way the shell and BuildKit read them, so
quoting, escapes and the common expansion forms cannot hide a setting by accident. Where a
rule cannot tell what a value will be, it denies (fail closed).

They are not a sandbox. A `RUN` step runs arbitrary code. A contributor who sets out to hide
a bypass in shell code (a computed flag, `eval`, a script fetched or `COPY`'d and run, a
config file written piece by piece) can get past any static reading of the text. The rules
do not try to stop that: turning them into a shell interpreter would add false positives
without closing the gap. Other controls cover that threat:

- **Code review.** `main` requires an approving review and conversation resolution
  ([branch-protection.md](branch-protection.md)). A change to `policy/` or to the waiver
  register is a policy change and is reviewed as one. A deliberately obscure `RUN` is itself
  a review finding.
- **Build and supply-chain controls.** Bases are digest-pinned UBI or `ghcr.io/nq-rdl/`
  images. Trivy scans every build and rescans published images daily. gitleaks runs on every
  pull request. Every pushed image has build provenance and SBOM attestations, which tie it
  to the commit and workflow that built it ([Evidence](#evidence)).
- **Runtime controls.** The deployment owns `runAsNonRoot`, dropped capabilities and TLS on
  the service (see the scope note above). With `runAsNonRoot` set, an image that would run as
  root does not start.
- **Planned.** The OpenSCAP Essential Eight scan (#118) checks the built image's
  configuration (`gpgcheck` in repo files, crypto policy, SUID files), whatever the
  Containerfile text says.

### Known false positives

Failing closed means some harmless lines are denied. Reword the line, or add a waiver for it.

- A command that names a bypass setting in order to remove or fix it is denied:
  `sed -i 's/gpgcheck=0/gpgcheck=1/'`, `sed '/^gpgcheck=0/d'`,
  `sed 's/sslverify=0/sslverify=1/'`, `grep -v '^sslverify=0'`. Match the key without the
  value instead: `sed -i 's/^gpgcheck=.*/gpgcheck=1/'`, `sed -i '/^sslverify=/d'`.
- A URL with a host on the plaintext side of a rewrite is denied:
  `git config url."https://github.com/".insteadOf "http://github.com/"` and
  `sed 's|http://mirror...|https://...|'`. The hostless forms (`insteadOf "http://"`,
  `s|http://|https://|`) pass.
- A loopback URL whose port is a variable (`http://localhost:${PORT}/`) is denied. Write the
  port as a number.
- A variable the file does not set is read both ways, so `USER ${U:-1001}` in an image built
  FROM a UBI base is denied, and so is `ADD --checksum=${C:-sha256:<digest>}` when nothing
  sets `C`. Write the value, or set the variable with `ARG` or `ENV` in the file.
- A variable that can be empty or not is read both ways too: one the stage sets more than once
  (`ARG U=` then `ARG U=1001`, where BuildKit takes the last), one whose value comes through
  more than eight references, one whose value uses a form the rules do not read, such as a
  nested `${A:-${B}}`, or one whose value has a `$` in single quotes or after an escape
  character, which BuildKit keeps as text (`ARG X=` then `ENV U='$X'`). So
  `USER ${U:+1001}0` is denied for each, though BuildKit builds `Config.User=10010`. Set the
  variable once, to a plain value.
- A reference nested in another with braces (`${U:-${V}}`) is left unresolved, whatever its
  variables hold: a `USER` or `--checksum` that holds one, directly or through a value it
  reads, is denied, and so is an `ADD` source that starts with one. Write the inner reference
  without braces (`${U:-$V}`), which the rules read.
- A variable in an `ONBUILD ADD` source is not resolved from the file, so
  `ONBUILD ADD ${S} /tmp/` is denied as possibly remote even after `ENV S=files/x`, which the
  child build would read. Write the path out in the trigger.
- An option-shaped value (`curl -d -k`) counts as the option.

### Residual limits

This list collects what the rules do not see. The [rule reference](#rule-reference) gives
each limit in context.

- **All Containerfile rules.**
  - The rules read one file at a time. They do not see a value a base image or parent stage
    sets with `ENV`, or a `--build-arg` that overrides an `ARG` default.
  - They read Containerfile text only. They do not inspect heredoc `RUN` bodies (the parser
    drops them), scripts `COPY`'d into the build or downloaded and run, or files a `RUN`
    writes.
  - They read words, not a shell. Variables, brace expansion and command output are not
    expanded (`curl -${X}k`, `curl -{k,s}`, ``curl `echo -k` ``), except that a reference or
    command substitution in front of a flag is read as empty.
  - Aliases, functions, `eval` and indirection (`$CURL -k`) are not seen.
  - A command line inside a word (`sh -c "..."`, `$(...)`) is read one level deep.
  - A `$(...)` with more than one level of nested parentheses is not recognised as a command
    substitution.
  - A line continuation under a `` # escape=` `` directive (`` USER r` `` with `oot` on the
    next line) is not joined the way BuildKit joins it.
- **`no_tls_bypass`, `no_signature_bypass`.**
  - Abbreviated long options (`curl --insec`) are not seen.
  - A setting written to a config file in any other way than the forms listed is not seen,
    for example a `.curlrc` or a repo file `COPY`'d in.
  - An option-shaped value (`curl -d -k`) counts as the option. This is a false positive,
    fixed by rewording the command.
- **`no_plaintext_http`.**
  - A URL with no scheme (`curl example.com/x`) is not seen, nor one built from variables
    (`${SCHEME}://host`).
  - A dotless name is accepted after a loopback host or a hostless scheme followed by a
    character no host name holds: `localhost'evil`, `http://'intranet/`,
    `$(echo http://)intranet`. wget and curl would look the name up with the resolver's
    search domains.
  - An option that takes `--proxy` or `-x` as its own value still exempts the URL after it
    (`curl -H --proxy http://...`).
  - Two cases are denied even though they are allowed proxy settings: the option and config
    forms behind `sudo`, `env` or another wrapper, and a spaced `proxy = URL` line.
  - A `sed` rewrite of a URL that has a host (`s|http://mirror...|https://...|`) is denied
    and needs a waiver.
- **`no_remote_add`.**
  - An `ARG` with a local default is read as the source, even if the base image or a parent
    stage sets the same variable with `ENV`. At build time the inherited `ENV` wins.
  - The rule checks that the digest has the right form, not that it is correct. BuildKit
    checks the value when it builds the image.
  - A remote `ONBUILD ADD` is always denied, because the parser drops its `--checksum`.
- **`nonroot_user`.**
  - In a chained image, a bare `USER ${NAME}` for a variable the file does not set is
    accepted, even if the parent never sets it either. An empty `USER` leaves the image
    running as root. `runAsNonRoot` in the deployment is the control for that case.
- **`no_secret_env_arg`.**
  - The rule checks `ENV` and `ARG` names only. gitleaks and Trivy cover a secret value under
    an innocuous name and a secret a `RUN` writes to a file.

## Control mapping

| IS18 Req 3 source | Control | Enforcement | Where | Limits | Waivers |
|---|---|---|---|---|---|
| E8: restrict administrative privileges | Images do not run as root | `[nonroot_user]` (deny); hadolint DL3002 for an explicit final `USER root` | `policy/nonroot_user.rego`, `.hadolint.yaml` | Reads the final stage's last `USER` as BuildKit does: quotes and backslash escapes removed (`USER "0":"0"` is root; a backtick counts as an escape too, as under a `` # escape=` `` directive, which the parser does not report: `` USER r`oot `` is root), every variable reference resolved, wherever it sits in the word (`USER r${X}`), from the `ARG` defaults and `ENV` values the stage can see, through chains of up to eight references. A variable the file does not set is denied when the final stage is built `FROM` a UBI image (it is empty or a `--build-arg`). Such a variable may still have a value from the base image (every UBI image sets `container` and `PATH`), so `${N:+w}` is read both as empty and as `w`, and `${N:-w}` both as `w` and as `N`'s own value: `USER ${container:+r}oot` is root. A variable the file sets is read as BuildKit reads it, an empty value included: after `ARG U=` (or `ENV U=`, `U=""`, a global `ARG U=` the stage redeclares with no default, or a reference to an empty value), `${U:+w}` and `${U-w}` are empty and `${U+w}` and `${U:-w}` are `w`, so `USER ${U:+1001}0` is root; one that can be empty or not is read both ways. A value with a `$` in single quotes or after an escape character holds that `$` as text, so it is not empty: after `ARG X=`, `ENV U='$X'` then `USER ${U:+r}oot` is root. A reference nested in another (`USER ${U:+${V}}0`) is left unresolved and denied. In a chained image it is accepted only as a bare `USER ${NAME}` whose variable the final stage had not declared where that reference was written (a no-op re-export, `ENV NB_UID=${NB_UID}` then `USER ${NB_UID}`, reads the parent's value), because only the parent's `ENV`, which conftest cannot see, can set it; text around it, a second reference or an `ARG` without a default is denied. A `--build-arg` that overrides a non-root default is not seen. Chained images must restate `USER`. `runAsNonRoot` and dropped capabilities are set by the deployment. The docker-stacks images keep upstream's opt-in `GRANT_SUDO` path in `start.sh`, which applies only when the container is started as root. | 7, see [register](#waiver-register) |
| E8: patch applications, patch operating systems | Bases and packages stay patched; unsupported images are retired | UBI bases pinned by digest (`tests/test-base-images-pinned.sh`, `tests/test-chained-bases-pinned.sh`); `base-drift.yml` opens bump PRs weekly; Trivy scans every build and rescans published images daily (`trivy-scheduled-rescan.yml`); `[image_owners]`, `[support_status]`, `[support_eol]` | `build.yml`, `base-drift.yml`, `policy/image-meta/support.rego` | Trivy is report-only (`exit-code: '0'`) and limited to CRITICAL/HIGH. The build scans ignore unfixed CVEs; the daily rescan reports them too. Results go to code scanning. Patch latency is the time to merge a drift PR. `support.eol` is declared by the owner, not derived from upstream. | none |
| E8: application control (build-time part) | Only expected, verified software enters an image | UBI or `ghcr.io/nq-rdl/` bases only (`base_image.rego`); hadolint `trustedRegistries` (DL3026); digest pins; `[no_signature_bypass]`; `[no_remote_add]`; build provenance and SBOM attestations | `policy/base_image.rego`, `policy/transport.rego`, `build.yml` | Application control is an execution control on the running system; an image can only contribute build integrity. Checking `curl` downloads with `sha256sum -c` is a reviewed convention, not a rule. | none |
| DES: encryption in transit (ISM-0469, ISM-1552) | Build-time fetches use verified TLS | `[no_tls_bypass]`, `[no_plaintext_http]` | `policy/transport.rego` | Build time only. The TLS a service offers at runtime (versions, cipher suites, ingress) is configured by the deployment. Rules match known tool flags and settings in the words a `RUN` passes (quotes removed, bash's `$'...'` and `$"..."` included), not a full shell parse: variables, brace expansion and command output are not expanded (`curl -${X}k`, `curl -{k,s}`; a reference or command substitution in front of a flag is read as empty), indirection (`$CURL -k`, `insecure` written to a `.curlrc`) and abbreviated long options (`curl --insec`) are not seen, and an option-shaped value (`curl -d -k`) counts as the option. They read Containerfile text only: heredoc `RUN` bodies and scripts `COPY`'d into the build are not inspected. Any literal `http://` URL with a host counts, including one a `sed` rewrite turns into `https://` (`sed 's|http://mirror.example.com|https://...|'`); such a step needs a waiver. The scheme alone, with no host after it, is no URL: `git config url."https://".insteadOf "http://"`, `sed 's|http://|https://|'` and `grep -q 'http://'` pass. A URL with no scheme (`curl example.com/x`, which curl fetches over HTTP) or built from variables is not seen. | none |
| DES: key management (keys kept under access control) | No credentials baked into an image | `[no_secret_env_arg]`; gitleaks (pre-commit and `lint.yml`); Trivy's image scan, whose default scanners include secrets | `policy/secrets.rego`, `.gitleaks.toml` | Checks ENV and ARG *names*. A secret written to a file by a `RUN` step is left to gitleaks and Trivy. | none |
| DES: approved algorithms (ISM-0471) | System crypto policy rejects weak algorithms | Planned, see below | | Images use the UBI9 `DEFAULT` crypto policy. | none |
| E8: multi-factor authentication, Office macros, user application hardening, regular backups | n/a | n/a | n/a | Endpoint, identity and operations controls; a server image has no part in them. | n/a |

### Rule reference

| Rule id | Checks | Exempt or accepted |
|---|---|---|
| `nonroot_user` | The final stage ends on a `USER` that is not `root`, UID 0 or empty, with any group, after quote removal and variable resolution (every reference, each read where it was written). A variable `USER` needs a non-root `ARG` default or `ENV` value in the file. A waived image that already passes gets a stale-waiver warning. | In a chained image (`FROM ${BASE_CONTAINER}` or `ghcr.io/nq-rdl/`), a `USER` that is one bare reference (`${NB_UID}`) to a variable the final stage had not declared where the reference was written (also through a no-op re-export, `ENV NB_UID=${NB_UID}`), which only the parent's `ENV` can set |
| `image_title` | For `images/<name>/Containerfile`, the final-stage `org.opencontainers.image.title` is `<name>`. Waivers are keyed on it, so a copied Containerfile cannot keep another image's waivers. | Files outside `images/<name>/` |
| `no_tls_bypass` | `curl -k` (also in clusters such as `-fsSLk`), `--insecure`, `--proxy-insecure`, `wget --no-check-certificate`, pip/uv trusted or insecure hosts set by option, config or variable (`--trusted-host <h>`, `pip config set global.trusted-host <h>`, `trusted-host = <h>` or `trusted-host: <h>` in `pip.conf`, `trusted_host` too, as pip maps `_` to `-`; `allow-insecure-host = [...]` in `uv.toml`; `PIP_TRUSTED_HOST=<h>`, `UV_INSECURE_HOST=<h>`), `sslverify=0`, `http.sslVerify false`, `GIT_SSL_NO_VERIFY` set to any value (git tests only that it is set), `NODE_TLS_REJECT_UNAUTHORIZED=0`, npm/yarn `strict-ssl` off, `PYTHONHTTPSVERIFY=0`, conda `ssl_verify` off, pixi `tls-no-verify` (or `tls_no_verify`) on, `--no-verify-ssl`, `--insecure-skip-tls-verify` (and helm's `--kube-insecure-skip-tls-verify`), `--tls-verify=false`, ssh `StrictHostKeyChecking=no`. Every stage; `RUN`, `ENV`, `ARG` and their `ONBUILD` forms (an `ARG` of `GIT_SSL_NO_VERIFY`, `PIP_TRUSTED_HOST`, `UV_INSECURE_HOST`, `PIXI_TLS_NO_VERIFY`, `NODE_TLS_REJECT_UNAUTHORIZED`, `PYTHONHTTPSVERIFY`, `NPM_CONFIG_STRICT_SSL` or `CONDA_SSL_VERIFY` counts with any default, empty or off included: it exists to let a `--build-arg` switch the bypass on, and a `--build-arg` overrides the default). `curl` counts as a command after a path (`/usr/bin/curl`), a quote or a backtick, and quoted arguments are skipped whole; `curl -k` is looked for in the rebuilt words only, so a header in a nested line with escaped quotes (`bash -c "curl -H \"X-Flag: -k\" ..."`) stays one word. A `RUN` is also read word by word, as the shell hands words to the command: quotes and escapes around an option come off (`curl '-k'`, and bash's `curl $'\x2dk'` or `--in$"secure"`), a quoted value stays one word (`-H 'X-Flag: -k'` is not an option), an exec-form (JSON) `RUN` keeps its argument boundaries, and a command line inside one word (`sh -c "..."`) is read the same way. A flag ends at a space, a shell operator (`--insecure; true`, `&&`, `|`, `)`), a closing quote, a `$` (an expansion that may come out empty: `--insecure${EMPTY}`, `--insecure$(true)`) or the end of the line. A variable reference or a command substitution in front of a flag, or of `curl`, is read as empty too (`${EMPTY}--insecure`, `curl $EMPTY-k`, `${EMPTY}curl -k`, ``curl `true`-k``, `curl "$(:)"-k`, `"$(true)"curl -k`, also inside `sh -c`), so a word that starts with a reference and then `-k` (`curl -o ${NAME}-k.tgz`) counts as the option. `ENV` and `ARG` values are read with their quotes removed too. Words BuildKit reads itself (`ENV` and `ARG` values, `ADD` sources, `USER`) are read with a backslash and with a backtick as the escape character, as a `` # escape=` `` directive, which the parser does not report, would make them (`` ENV CURL_FLAGS=--in`secure ``). | An explicit off value: `--insecure-skip-tls-verify=false`, pixi `tls-no-verify false`. Commands that remove or read a setting: `pip config unset global.trusted-host 2>/dev/null`, `unset PIP_TRUSTED_HOST`, `unset GIT_SSL_NO_VERIFY`, `env -u ...`, `grep trusted-host /etc/pip.conf`, an empty `PIP_TRUSTED_HOST=` or an off `PIXI_TLS_NO_VERIFY=false` in a `RUN` or `ENV` (not in an `ARG`). A value after whitespace counts only after a `set` verb (`pip config set`, `pixi config set`); a config file line needs its `=` (or `:` in `pip.conf`) |
| `no_signature_bypass` | `--nogpgcheck`, `gpgcheck=0` and dnf5's `pkg_gpgcheck=0` (`--setopt`, `dnf.conf`, repo files, `sed` edits), `rpm --nosignature` or `--nodigest`, apt unauthenticated sources, `apk --allow-untrusted`. | `repo_gpgcheck` (repository metadata), `localpkg_gpgcheck` (local RPM files, off by default) |
| `no_plaintext_http` | `http://` in `RUN`, `ENV`, `ARG` or an `ADD` source, and their `ONBUILD` forms. | An `http://` with no host after it, the scheme alone as hardening commands write it: the word ends there, a `?` or `#` follows, or a character no host name holds and then no host before `/`, `?`, `#` or the end (`sed 's|http://|https://|'`). `http:///evil.example.com/` (curl reads the host after a third slash), `http:// @evil.example.com/`, `http://$HOST/` and `http://'evil.example.com'/` still count. Loopback hosts (`localhost`, `127.x.x.x`, `0.0.0.0`, `[::1]`), matched on the host: an optional `user@` and numeric `:port` are allowed, while `http://localhost:80@example.com/` (userinfo) and `127.0.0.1.example.com` are not loopback. The URL is read as the tool gets it, quotes and escapes removed (in a `RUN`, inside `sh -c`, and in `ENV` and `ARG` values), and its authority runs to `/`, `?`, `#` or the end of the word, whitespace included: wget connects to the host after the `@` in `"http://localhost @evil.example.com/"`. After the port's `:`, or after a character no host name holds (whitespace, a quote, `<`, `>`, `{`, `}`, `(`, `)`, `,`, `;`, `\|`, `&`, or a printf `\n`), config text may follow (`printf 'url=http://127.0.0.1:8080\n'`, `'{"url":"http://localhost:8080"}'`, `<url>http://localhost:8080</url>`) if nothing in the rest of the authority is or can make an `@`: no `@`, `$`, `%`, backslash escape other than `\n` `\t` `\r`, backtick or non-ASCII character and, with no port, no `.` (wget looks up `localhost'.evil.example.com` as it stands). So `curl "http://localhost\@example.com/"` is not loopback, and neither is a URL that bash joins across a command substitution (``curl http://localhost`echo @`evil.example.com/``, `curl $(echo http://)evil.example.com/`), which is read as the whole word as well as its pieces. A word with whitespace or a shell operator in it is read both as one argument and as a command line (`sh -c "..."`), so a pathless loopback URL in such a line is denied when one of those characters follows it before any `/`, and so is a pathless, portless one that the line's quoting runs into a letter (`printf 'server = "http://localhost"\n'` reads as `http://localhostn`). A dotless name after a loopback host and such a character (`localhost'evil`) is not denied, though wget would look it up with the resolver's search domains; a proxy URL (an HTTP proxy is `http://` by design, and the traffic through it is still TLS; other URLs in that `RUN` or text still count): set as `NAME=URL` in one word, `NAME` being a `*_proxy` variable, `proxy`, `http-proxy`, `https_proxy` or a dotted key ending in `.proxy` (`ENV https_proxy=...`, `ARG HTTP_PROXY=...`, `export https_proxy=...`, `--setopt=proxy=...`, `git -c http.proxy=...`, `printf '[main]\nproxy=...'`), as the argument of the proxy option of a tool whose option takes one (`curl -x` or `--proxy`, `pip --proxy`, npm, pnpm and yarn `--proxy` and `--https-proxy`; not `wget --proxy`, a switch after which wget fetches the URL), or by a config command (`git config http[.<url>].proxy URL`, `npm config set [https-]proxy URL`, `pip config set global.proxy URL`). The tool is the first word of its simple command after any `NAME=value` assignments, so behind `sudo`, `env` or another wrapper the option and config forms are denied, as is a spaced `proxy = URL` line (write `proxy=URL`); an option that takes `--proxy` or `-x` as its own value (`curl -H --proxy http://...`) still exempts the URL after it; `HEALTHCHECK`, `CMD`, `ENTRYPOINT` |
| `no_remote_add` | An `http(s)://`, `git://`, `git@` or `ssh://` `ADD` source has a `--checksum` that pins it: `sha256:<64 hex digits>` (BuildKit also parses `sha384:` and `sha512:` digests, which it compares with the content's sha256, so they fail the build), or for a Git source a full 40 or 64 digit commit hash (BuildKit also takes a prefix of a few digits, which is denied), lower-case hex. An empty `--checksum=` (which BuildKit accepts and then fetches the file unchecked), a short or upper-case digest, or a value whose variables can leave it empty or unresolved (`--checksum=${C}` with `ARG C` and no default, or `--checksum=${C:+sha256:<digest>}` after `ARG C=`) is denied: the value is read as BuildKit reads it, quotes removed and variables expanded, and every value it can take must be a digest. A source is read as BuildKit reads it, as a shell word with its quotes and escapes removed (a backslash or, for a `` # escape=` `` directive, a backtick: `` ADD h`ttps://... ``), in the shell form (`ADD "https://..."`) and the exec form (`ADD ["'https://...'", "/tmp/"]`) alike. A source that starts with a variable (`ADD ${ARCHIVE_URL} /tmp/`) is resolved from the `ARG` defaults and `ENV` values its stage can see; if the stage does not set it, the source may be remote and is denied (fail-closed). A variable the stage does not set may come from the base image or a parent stage, so `${PATH:+https://...}` is read as the URL and `${U:-files/x}` as `U`'s own value too. One the stage sets is read as BuildKit reads it, an empty value included: after `ARG S=`, `${S:+files/}https://...` is the URL and `${S:+https://...}files/x` the local file; one that can be empty or not is read both ways. A value with a `$` in single quotes or after an escape character is not empty (`ENV S='$X'` then `${S:+https://...}a.tgz` is the URL), and a reference nested in another (`${S:+${X}}https://...`) is left unresolved, so the source may be remote. A `--build-arg` override is not seen, nor an `ENV` inherited from the base image or a parent stage for a variable the stage also declares with `ARG` (the inherited `ENV` wins at build time, so `ARG U=files/x` then `ADD ${U}` fetches the parent's URL). A remote `ONBUILD ADD` is always denied: the parser drops `ONBUILD` flags, so its `--checksum` cannot be seen. A variable in an `ONBUILD ADD` source takes no value from the file and is read both ways, as one the file does not set: the trigger runs in the child build, where the file's `ARG`s do not exist and the parent's final `ENV` applies, so after `ARG S=x` (or `ENV S=x` and a later `ENV S=`) `ONBUILD ADD ${S:-https://...}` fetches the URL. | A local source with a variable later in it (`files/app-${VERSION}.tgz`) |
| `no_secret_env_arg` | ENV or ARG names (`ONBUILD` forms included) containing a whole credential token: `PASSWORD`, `PASSWD`, `PASSPHRASE`, `SECRET`, `TOKEN`, `CREDENTIAL(S)`, or `API`/`ACCESS`/`PRIVATE`/`SECRET`/`AUTH`/`CLIENT`/`SIGNING`/`ENCRYPTION`/`MASTER` + `KEY`. | Public keys (`SPARK_GPG_KEY`), look-alikes (`TOKENIZERS_PARALLELISM`); names ending `_FILE`, `_PATH`, `_DIR`, `_URL`; absolute-path values with a directory part (`/run/secrets/x`) |
| `image_owners` | `owners` lists at least one non-empty entry. | |
| `support_status` | `support.status` is `stable`, `experimental` or `deprecated`. | |
| `support_eol` | `support.eol` is a `"YYYY-MM-DD"` date, the last supported day. Warns from 60 days before it and on the one grace day after it; denies from the second day after it (00:00 UTC). | |

The `support_eol` deny reads the clock, so a pull request can fail only because a date has
passed. That is deliberate: the 60-day warning is the notice, and the fix is to retire the
image or to extend `support.eol` after review.

## Waiver register

Waivers live in `policy_waivers` in `policy/waivers.rego`, keyed by rule id and the image's
directory name (which `[image_title]` keeps equal to its title label). A waiver covers one
rule for one image and nothing else. An image whose final stage has no title label is
never waived.

| Rule | Image | Why | Removed by |
|---|---|---|---|
| `nonroot_user` | `r-base-ubi9` | No `USER` in the final stage (jamovi chain root) | #116 |
| `nonroot_user` | `jamovi-deps-ubi9` | No `USER` in the final stage | #116 |
| `nonroot_user` | `jamovi-ubi9` | No `USER` in the final stage | #116 |
| `nonroot_user` | `starrocks-allin1-ubi9` | No `USER` in the final stage | #117 |
| `nonroot_user` | `starrocks-be-ubi9` | Ends on `USER root`; the StarRocks Operator sets the runtime user | #117 |
| `nonroot_user` | `starrocks-cn-ubi9` | Ends on `USER root`; the StarRocks Operator sets the runtime user | #117 |
| `nonroot_user` | `starrocks-fe-ubi9` | Ends on `USER root`, matching upstream `fe-ubi`; the Operator sets the runtime user | #117 |

### Adding or removing a waiver

Adding a waiver is a policy change, not a formality. Fix the image where you can.
Otherwise, one pull request:

1. Names a tracking issue that will remove the waiver. If none exists, open one.
2. Adds the entry to `policy_waivers` (`"<image dir>": "#<issue>"` under the rule id) and
   updates the exact snapshot in `policy/waivers_test.rego`. `test_policy_waivers_snapshot`
   fails until the two match.
3. Adds a row to the register above, with the reason.

When the tracking issue's work lands, the same three places lose the entry in the same pull
request. Until then, a waived image that already passes `nonroot_user` produces a
stale-waiver warning in the policy check.

## Evidence

- `policy.yml` run logs: rule unit tests, fixture tests and the corpus results for each PR
  and for each merge to `main`.
- Trivy SARIF in the repository's code scanning alerts, from builds and the daily rescan.
- Build provenance and SBOM (CycloneDX) attestations for every pushed image, from
  `actions/attest-build-provenance` and `actions/attest-sbom` in `build.yml`. They are
  verified through the GitHub attestation API.
- The waiver register's git history: who accepted which exception, when, and under which issue.

## Planned

- **OpenSCAP Essential Eight scan** (#118). A report-only scheduled scan of the published
  images with the SCAP Security Guide `e8` profile, tailored to container-applicable rules.
  It checks in-image configuration conftest cannot see: crypto policy, SUID files, `gpgcheck`
  in repo files, sudoers, accounts, `rpm -V`.
- **Crypto-policy hardening** (DES approved algorithms, ISM-0471). Evaluate
  `update-crypto-policies --set DEFAULT:NO-SHA1` (or stricter) per image, then enforce it
  through a rule or the OpenSCAP scan once JVM, JDBC and TLS 1.2 peers are confirmed to work.
  Not yet tracked by an issue.
- **Non-root images** for the jamovi chain (#116) and StarRocks (#117), which empties the
  waiver register.
