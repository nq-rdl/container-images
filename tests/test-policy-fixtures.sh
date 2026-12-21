#!/usr/bin/env bash
# Offline, hermetic integration tests for the Containerfile policies in policy/.
#
# The rego unit tests (policy/**/*_test.rego, `pixi run policy-verify`) feed hand-written input
# documents, so they cannot show that a rule reads what `conftest test --parser dockerfile`
# really produces: ENV and LABEL [key, value, sep] triples, ADD flags, JSON-form RUN, and the
# data.conftest.file path document. This suite writes small Containerfiles into a temp dir,
# runs the real conftest on each, and compares the rule ids it reports with the fixture's own
# annotations:
#
#   # expect: [rule_id] [rule_id]     one id per expected deny message
#   # expect-warn: [rule_id]          one id per expected warn message
#
# Annotations are Containerfile comments, so conftest never sees them. Every reported deny
# must be predicted: an unannotated one, including the prefix-less labels.rego and
# base_image.rego messages (counted as "<unprefixed>"), fails the case. A fixture without
# annotations must therefore pass cleanly. run_case appends the five required OCI labels as
# the last instruction, so they always sit in the final stage.
#
# Mutation checks (temp copies, not committed), each turns this suite red:
#   - emptying policy_waivers in policy/waivers.rego fails the waived-* cases;
#   - dropping UID 0 from the root-user check in nonroot_user.rego fails nonroot-root-user;
#   - reading USER without helpers.shell_word fails the nonroot-quoted-root-* cases, and
#     without helpers.expand_word fails nonroot-variable-user and nonroot-variable-chain;
#   - reading words with a backslash escape only (no backtick reading in helpers.shell_words)
#     fails escape-directive-backtick and escape-directive-backtick-uid;
#   - expanding ${N:+w} only to "" and ${N:-w} only to w, for a variable the file does not set
#     (helpers._ref_choices), fails the nonroot-unset-expansion-* cases and
#     transport-add-unset-expansions; leaving ${N:-w} as written, not as a bare ${N}, for its
#     unresolved value fails nonroot-variable-chained-default;
#   - reading every value of a variable the file sets as non-empty, so that ${N:+w} is w and
#     ${N:-w} is N's value even for N= (helpers._can_be and helpers._value_can_be_nonempty not
#     reading helpers._kinds), fails the ${U:+1001}0 nonroot-empty-value-expansion-* cases and
#     transport-add-empty-value-expansions, and the ${U:-1001}0 and ${U:+r}oot
#     nonroot-empty-value-allowed-* cases and transport-add-empty-value-local-or-pinned; adding
#     w back to ${N-w} for a variable the file sets fails the ENV U=1001|USER ${U-0}
#     nonroot-empty-value-allowed-* case and transport-add-empty-value-local-or-pinned; taking
#     helpers._kinds from the text alone (no rounds through references) fails the
#     ARG E=|ARG U=${E}|USER ${U:-1001}0 nonroot-empty-value-allowed-* case and
#     transport-add-empty-value-local-or-pinned; reading $1 or a nested ${A:-${B}} as text (no
#     helpers._opaque) fails the matching nonroot-empty-value-expansion-* cases;
#   - expanding a reference with another nested in it (no helpers._nested_ref in
#     helpers._is_ref_token) fails the ${U:+${V}}0, ${U-${V}}root, ${U:+${V:-1001}}0,
#     ${U:+${V:-0}}, ${U:-${V}} and ARG U=${A:-${B}} nonroot-empty-value-expansion-* cases and
#     transport-add-empty-value-expansions; reading a value with a "$" in single quotes or after
#     an escape character only as its references give it (no helpers._literal_dollar_values in
#     helpers._value_kinds) fails the ENV U='${X}' and ARG U='$X' nonroot-empty-value-expansion-*
#     cases and transport-add-empty-value-expansions; letting a global ARG default reach a stage
#     through an ARG there that has a default (helpers._visible) fails
#     nonroot-empty-value-allowed-global-arg-stage-default;
#   - accepting any unresolved USER in a chained image, not only a bare reference to a variable
#     the stage does not declare, fails nonroot-chained-USER___NB_UID_0 and
#     nonroot-chained-ARG_NB_UID_USER___NB_UID_; testing the declaration at the USER, not
#     where the leftover reference was written, fails nonroot-variable-chained-reexport;
#   - reducing the curl rule in transport.rego to a bare "-k" fails transport-violations;
#   - dropping "/" from the curl command prefix, or the quote handling in its argument scan,
#     fails transport-violations or transport-near-misses;
#   - removing the *_proxy exemption in transport.rego fails transport-near-misses; reading
#     only NAME=URL in one word (no option or config form) fails transport-proxy-settings, and
#     accepting --proxy or a config key whatever the tool fails transport-proxy-lookalikes;
#   - cutting a URL at a quote or backslash (as the URL pattern did before it read dequoted
#     words) fails transport-loopback-quoting; cutting its authority at whitespace (reading
#     only the words of a line inside one argument) fails transport-loopback-whitespace;
#     ending the loopback host only at / ? # or the end of the word fails
#     transport-loopback-config-text, and accepting any text after it, or a "." after a host
#     with no port, fails transport-loopback-config-lookalikes;
#   - reading a RUN's URLs only from the pieces _shell_tokens cuts a word into at a command
#     substitution (no whole-word reading) fails transport-joined-words, and reading those
#     pieces without the context of the word's command fails transport-joined-words-loopback
#     (the -x proxy value);
#   - showing a URL's authority up to whitespace only (not a printf \n or \t) fails
#     transport-plaintext-message-text;
#   - reading an http:// with no host after it as a URL, or not taking a ? or # right after it
#     as no host (sed 's#http://#https://#'), fails transport-no-host-idioms; taking a "/"
#     right after it as no host fails transport-no-host-lookalikes;
#   - joining exec-form RUN arguments with plain spaces fails transport-exec-form;
#   - reading only the RUN text as written (no word-by-word view) fails
#     transport-quoted-options, and letting the curl -k pattern read it too fails
#     transport-quoted-option-values (a nested line's escaped quotes); removing RUN words' quotes with helpers.shell_word (no $'...'
#     or $"...") instead of _run_word fails transport-bash-quoting;
#   - starting --insecure only after whitespace fails transport-delimiters (the ENV line);
#     ending a flag without "$" fails transport-flag-end-expansions, and starting one (or the
#     curl command name) only right after a separator fails transport-flag-start-expansions;
#     not reading a RUN with its command substitutions as empty (no _dropped view) fails
#     transport-flag-start-substitutions;
#   - testing a shell-form ADD source with its quotes (no helpers.shell_word) fails
#     transport-add-forms, and taking an exec-form source as written fails
#     transport-add-exec-quoting; not expanding its variables (no helpers.expand_word) fails
#     transport-add-variables-local;
#   - accepting any --checksum= value fails transport-add-checksum-values; not expanding its
#     variables, or taking only sha256 digests (no sha512, no Git commit hash), fails
#     transport-add-checksum-digests;
#   - matching trusted-host, GIT_SSL_NO_VERIFY or tls-no-verify by name alone, or taking any
#     word after the key as a value (2>/dev/null, a grep path), fails
#     transport-hardening-commands; matching the keys in kebab-case only, or pip.conf with
#     "=" only, fails transport-enabling-forms, as does denying only a bare ARG of a
#     bypass variable (not one with an empty or off default);
#   - exempting a whole RUN that assigns a *_proxy variable fails transport-violations;
#   - comparing the waiver snapshot without json.marshal fails register-add-waiver and
#     register-remove-waiver (a compile error, not a test failure);
#   - reading plain instructions only (no ONBUILD unwrapping in helpers.build_steps) fails
#     onbuild-triggers; letting a trigger read the file's ARG defaults and ENV values (no
#     helpers._in_this_build in helpers._visible) fails transport-onbuild-add-expansions.
#
# Usage: bash tests/test-policy-fixtures.sh   (needs conftest and jq on PATH; pixi provides both)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ -f "$ROOT/policy/helpers.rego" ] || { echo "ERROR: run from the container-images repo (policy/ not found)"; exit 1; }
for tool in conftest jq; do
  command -v "$tool" >/dev/null 2>&1 || { echo "ERROR: $tool not found on PATH"; exit 1; }
done

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

PASS=0
FAIL=0

UBI='registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44'

# expected_ids <file> <expect|expect-warn> -> "[id]=N [id]=M" (sorted), or "" for none.
expected_ids() {
  { grep -E "^#[[:space:]]*$2:" "$1" || true; } \
    | { grep -oE '\[[a-z_]+\]' || true; } \
    | sort | uniq -c | awk '{ printf "%s%s=%s", sep, $2, $1; sep = " " }'
}

# actual_ids <report.json> <failures|warnings> -> same format as expected_ids.
actual_ids() {
  jq -r --arg k "$2" \
    '.[][$k][]?.msg | (capture("^(?<id>\\[[a-z_]+\\])").id // "<unprefixed>")' "$1" \
    | sort | uniq -c | awk '{ printf "%s%s=%s", sep, $2, $1; sep = " " }'
}

# run_case <name> <title> [path]
#   Containerfile body on stdin. <title> becomes org.opencontainers.image.title; "" omits the
#   title (the other four labels are still added). [path] is relative to the sandbox, which is
#   conftest's working directory: it defaults to cases/<name>/Containerfile, so the
#   images/<name>/ title check only applies when a case asks for an images/ path.
run_case() {
  local name=$1 title=$2 rel=${3:-cases/$1/Containerfile}
  local file="$SANDBOX/$rel" report="$SANDBOX/$name.json"
  mkdir -p "$(dirname "$file")"
  # One line, with no continuation, so the LABEL parses under any "# escape=" directive.
  {
    cat
    printf 'LABEL'
    if [ -n "$title" ]; then
      printf ' org.opencontainers.image.title="%s"' "$title"
    fi
    printf ' org.opencontainers.image.description="policy fixture"'
    printf ' org.opencontainers.image.source="https://github.com/nq-rdl/container-images"'
    printf ' org.opencontainers.image.vendor="Research Data Laboratory"'
    printf ' org.opencontainers.image.licenses="MIT"\n'
  } > "$file"

  # conftest exits 1 when a rule denies; the JSON report is what is asserted on.
  (cd "$SANDBOX" && conftest test --no-color --output json \
      --policy "$ROOT/policy" --parser dockerfile "$rel") > "$report" 2> "$SANDBOX/$name.err" || true
  if ! jq -e 'type == "array" and length == 1' "$report" > /dev/null 2>&1; then
    echo "FAIL: $name — conftest produced no report"
    sed 's/^/  | /' "$SANDBOX/$name.err"
    FAIL=$((FAIL + 1))
    return
  fi

  local exp_deny act_deny exp_warn act_warn
  exp_deny=$(expected_ids "$file" expect)
  act_deny=$(actual_ids "$report" failures)
  exp_warn=$(expected_ids "$file" expect-warn)
  act_warn=$(actual_ids "$report" warnings)
  if [ "$exp_deny" = "$act_deny" ] && [ "$exp_warn" = "$act_warn" ]; then
    echo "PASS: $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $name"
    echo "  deny: expected '${exp_deny}', got '${act_deny}'"
    echo "  warn: expected '${exp_warn}', got '${act_warn}'"
    jq -r '.[] | (.failures[]?.msg | "  | deny: " + .), (.warnings[]?.msg | "  | warn: " + .)' "$report"
    FAIL=$((FAIL + 1))
  fi
}

echo "=== clean ==="

run_case clean policy-fixture-clean <<EOF
FROM ${UBI} AS build
USER root
RUN microdnf install -y tar && microdnf clean all
FROM ${UBI}
USER 1001:0
EOF

echo "=== nonroot_user ==="

run_case nonroot-missing-user policy-fixture <<EOF
FROM ${UBI}
# expect: [nonroot_user]
RUN microdnf install -y tar && microdnf clean all
EOF

run_case nonroot-root-user policy-fixture <<EOF
FROM ${UBI}
USER 1001
# expect: [nonroot_user]
USER 0:0
EOF

run_case nonroot-builder-only-user policy-fixture <<EOF
FROM ${UBI} AS build
USER 1001
FROM ${UBI}
# expect: [nonroot_user]
EOF

run_case nonroot-variable-user policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
ARG NB_UID=1000
USER ${NB_UID}
EOF

# The parser keeps USER's quotes; BuildKit removes them (USER is one shell word), so each of
# these runs as root. One case per form: only the final USER counts.
for form in '"root"' "'0'" '"0":"0"' 'r\oot'; do
  run_case "nonroot-quoted-root-$(printf '%s' "$form" | tr -c 'a-z0-9' '_')" policy-fixture <<EOF
FROM ${UBI}
# expect: [nonroot_user]
USER ${form}
EOF
done

run_case nonroot-variable-root policy-fixture <<EOF
FROM ${UBI}
ARG U=root
# expect: [nonroot_user]
USER \${U}
EOF

# docker-stacks-foundation-ubi9's form: ENV NB_UID=${NB_UID} refers back to the quoted ARG.
run_case nonroot-variable-chain policy-fixture <<EOF
FROM ${UBI}
ARG NB_UID="1000"
ENV NB_UID=\${NB_UID}
USER \${NB_UID}
EOF

# Each reference is resolved where it was written: U keeps the A it had at the ENV.
run_case nonroot-variable-resolved-where-written policy-fixture <<EOF
FROM ${UBI}
ARG A=1001
ENV U=\${A}
ARG A=root
USER \${U}
EOF

# A UBI final stage inherits no such variable: unset in the file means empty or a --build-arg.
run_case nonroot-variable-unset policy-fixture <<EOF
ARG U=1001
FROM ${UBI}
# expect: [nonroot_user]
USER \${U}
EOF

# A chained image's variable can come from the parent's ENV, which conftest cannot see.
run_case nonroot-variable-chained policy-fixture <<'EOF'
ARG BASE_CONTAINER=ghcr.io/nq-rdl/base-notebook-ubi9:1.0.0@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
FROM ${BASE_CONTAINER}
USER ${NB_UID}
EOF

# Also through a no-op re-export: the ENV reads the parent's NB_UID.
run_case nonroot-variable-chained-reexport policy-fixture <<'EOF'
ARG BASE_CONTAINER=ghcr.io/nq-rdl/base-notebook-ubi9:1.0.0@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
FROM ${BASE_CONTAINER}
ENV NB_UID=${NB_UID}
USER ${NB_UID}
EOF

# But only a bare reference to a variable the stage does not declare. Every reference is
# expanded, wherever it sits and however deep (BuildKit gives Config.User=root for each of
# these); what is left over beyond that one bare reference is this build's to set. One case
# per form: only the final USER counts. (The ${...} below are Containerfile text, not shell.)
# shellcheck disable=SC2016
CHAINED='ARG BASE_CONTAINER=ghcr.io/nq-rdl/base-notebook-ubi9:1.0.0@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
FROM ${BASE_CONTAINER}'
# shellcheck disable=SC2016
for form in 'ARG X=oot|USER r${X}' 'ARG A=ro|ARG B=ot|USER ${A}${B}' \
    'ARG A=root|ARG B=${A}|ARG C=${B}|ARG D=${C}|USER ${D}' 'ARG Z=0|USER 0${Z}' \
    'USER ${NB_UID}0' 'ARG NB_UID|USER ${NB_UID}' 'ARG NB_UID|ENV NB_UID=${NB_UID}|USER ${NB_UID}'; do
  run_case "nonroot-chained-$(printf '%s' "$form" | tr -c 'A-Za-z0-9' '_')" policy-fixture <<EOF
${CHAINED}
$(printf '%s\n' "$form" | tr '|' '\n')
# expect: [nonroot_user]
EOF
done

# A variable the file does not set can come from the base image (every UBI image sets container
# and PATH), so ${N:+w} can be w and ${N:-w} can be N's own value: each of these can be root
# (BuildKit gives Config.User=root for the first). One case per form: only the final USER counts.
# shellcheck disable=SC2016
for form in 'USER ${container:+r}oot' 'ENV R=${PATH:+r}|USER ${R}oot' 'USER ${U:-1001}'; do
  run_case "nonroot-unset-expansion-$(printf '%s' "$form" | tr -c 'A-Za-z0-9' '_')" policy-fixture <<EOF
FROM ${UBI}
$(printf '%s\n' "$form" | tr '|' '\n')
# expect: [nonroot_user]
EOF
done

# A variable the file sets to the empty string (U=, U="", U='', in an ARG or an ENV, or at the
# end of a chain) is set and empty: ${U:+w} and ${U-w} are "", ${U+w} and ${U:-w} are w.
# BuildKit also reads U=$1, and U=${A:-${B}} with A and B empty, as ""; the policy does not read
# those forms and counts them both ways. BuildKit gives Config.User=0 for each of these, and
# 10010, oot or 1001 for the allowed forms below. One case per form: only the final USER counts.
# shellcheck disable=SC2016
for form in 'ARG U=|USER ${U:+1001}0' 'ENV U=|USER ${U:+1001}0' 'ARG U=""|USER ${U:+1001}0' \
    "ARG U=''|USER \${U-1001}0" 'ARG E=|ARG U=${E}|USER ${U:+1001}0' \
    'ENV E=""|ENV U=$E|USER ${U-1001}0' 'ARG U=$1|USER ${U:+1001}0' \
    'ARG A=|ARG B=|ARG U=${A:-${B}}|USER ${U:+1001}0'; do
  run_case "nonroot-empty-value-expansion-$(printf '%s' "$form" | tr -c 'A-Za-z0-9' '_')" policy-fixture <<EOF
FROM ${UBI}
$(printf '%s\n' "$form" | tr '|' '\n')
# expect: [nonroot_user]
EOF
done

# A global ARG U= that the stage redeclares with no default is empty there too.
run_case nonroot-empty-value-expansion-global-arg policy-fixture <<EOF
ARG U=
FROM ${UBI}
ARG U
# expect: [nonroot_user]
USER \${U:+1001}0
EOF

# shellcheck disable=SC2016
for form in 'ARG U=|USER ${U+1001}0' 'ENV U=|USER ${U:-1001}0' 'ARG E=|ARG U=${E}|USER ${U:-1001}0' \
    'ARG U=""|USER ${U:+r}oot' 'ENV U=1001|USER ${U-0}'; do
  run_case "nonroot-empty-value-allowed-$(printf '%s' "$form" | tr -c 'A-Za-z0-9' '_')" policy-fixture <<EOF
FROM ${UBI}
$(printf '%s\n' "$form" | tr '|' '\n')
EOF
done

# A reference nested in another (${U:+${V}}), in USER or in a value it reads, is left as
# written (fail-closed): the tokenizer would end the outer reference at the inner "}" and leave
# a stray "}" as text. A "$" in single quotes or after an escape character is text to BuildKit,
# so a value that holds one is not empty. BuildKit gives Config.User=0, root or "" for each.
# shellcheck disable=SC2016
for form in 'ARG U=|USER ${U:+${V}}0' 'ARG U=|USER ${U-${V}}root' 'ENV U=|USER ${U:+${V}}0' \
    'ARG U=""|USER ${U:+${V:-1001}}0' 'ARG U=|USER ${U:+${V:-0}}' 'ARG U=0|USER ${U:-${V}}' \
    'ARG A=0|ARG U=${A:-${B}}|USER ${U}' "ARG X=|ENV U='\${X}'|USER \${U:+r}oot" \
    "ARG X=|ARG U='\$X'|USER \${U:+r}oot" 'ARG X=|ENV U="\$X"|USER ${U:+r}oot'; do
  run_case "nonroot-empty-value-expansion-$(printf '%s' "$form" | tr -c 'A-Za-z0-9' '_')" policy-fixture <<EOF
FROM ${UBI}
$(printf '%s\n' "$form" | tr '|' '\n')
# expect: [nonroot_user]
EOF
done

# A global ARG default reaches a stage only through an ARG there with no default: after ARG U=
# and, in the stage, ARG U=x, BuildKit builds USER ${U:+1001} as 1001; a later bare ARG U reads
# the global "" again, and BuildKit builds "" (root).
run_case nonroot-empty-value-allowed-global-arg-stage-default policy-fixture <<EOF
ARG U=
FROM ${UBI}
ARG U=x
USER \${U:+1001}
EOF

run_case nonroot-empty-value-expansion-global-arg-after-stage-default policy-fixture <<EOF
ARG U=
FROM ${UBI}
ARG U=x
ARG U
# expect: [nonroot_user]
USER \${U:+1001}
EOF

# In a chained image, ${NB_UID:-1000} is the parent's NB_UID or 1000.
run_case nonroot-variable-chained-default policy-fixture <<'EOF'
ARG BASE_CONTAINER=ghcr.io/nq-rdl/base-notebook-ubi9:1.0.0@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
FROM ${BASE_CONTAINER}
USER ${NB_UID:-1000}
EOF

echo "=== waivers ==="

# starrocks-be-ubi9 and r-base-ubi9 are in policy_waivers["nonroot_user"].
run_case waived-root-user starrocks-be-ubi9 <<EOF
FROM ${UBI}
USER root
EOF

run_case waived-missing-user r-base-ubi9 <<EOF
FROM ${UBI}
EOF

run_case waived-stale r-base-ubi9 <<EOF
FROM ${UBI}
# expect-warn: [nonroot_user]
USER 1001
EOF

# Fail-closed: the waived title is only on the builder stage, the final stage has none.
run_case waiver-needs-final-title "" <<EOF
FROM ${UBI} AS build
LABEL org.opencontainers.image.title="starrocks-be-ubi9"
FROM ${UBI}
# expect: [nonroot_user]
USER root
EOF

run_case waiver-lookalike-title starrocks-be-ubi9-fork <<EOF
FROM ${UBI}
# expect: [nonroot_user]
USER root
EOF

echo "=== image_title (data.conftest.file) ==="

run_case title-matches-dir my-new-ubi9 images/my-new-ubi9/Containerfile <<EOF
FROM ${UBI}
USER 1001
EOF

# A copied Containerfile that keeps a waived title: the waiver still matches the title, so
# the [image_title] check is what stops it from carrying the waiver to a new image.
run_case title-copied-into-new-dir starrocks-be-ubi9 images/my-new-ubi9/Containerfile <<EOF
FROM ${UBI}
# expect: [image_title]
USER root
EOF

echo "=== transport (no_tls_bypass, no_signature_bypass, no_plaintext_http, no_remote_add) ==="

SUM=$(printf '%064d' 0)

# Builder-stage findings count too: a poisoned build stage poisons the image.
run_case transport-violations policy-fixture <<EOF
FROM ${UBI} AS build
# expect: [no_remote_add]
ADD https://example.com/x.tgz /tmp/
ADD --checksum=sha256:${SUM} https://example.com/ok.tgz /tmp/
# expect: [no_plaintext_http] [no_remote_add]
ADD http://example.com/y.tgz /tmp/
# expect: [no_tls_bypass]
RUN curl -fsSLk https://example.com/a -o /tmp/a
# expect: [no_tls_bypass]
RUN ["curl", "--insecure", "-o", "/tmp/b", "https://example.com/b"]
# expect: [no_tls_bypass]
RUN /usr/bin/curl -fsSL -H 'Accept: a;q=1' -k -o /tmp/c https://example.com/c
# expect: [no_tls_bypass]
RUN dnf install -y --setopt=sslverify=0 tar && dnf clean all
# expect: [no_signature_bypass]
RUN printf '[r]\ngpgcheck=0\n' > /etc/yum.repos.d/r.repo
# expect: [no_plaintext_http]
RUN curl -fsSL http://example.com/plain -o /tmp/p
# expect: [no_plaintext_http]
RUN https_proxy=http://proxy.example.com:3128 curl -fsSL http://example.com/behind-proxy -o /tmp/q
# expect: [no_tls_bypass] [no_tls_bypass]
ENV GIT_SSL_NO_VERIFY=1 NODE_TLS_REJECT_UNAUTHORIZED=0
# expect: [no_tls_bypass]
ENV PYTHONHTTPSVERIFY 0
# expect: [no_plaintext_http]
ARG MIRROR=http://mirror.example.com/pub
FROM ${UBI}
USER 1001
EOF

run_case transport-near-misses policy-fixture <<EOF
FROM ${UBI} AS build
ENV https_proxy=http://proxy.example.com:3128 no_proxy=localhost,127.0.0.1
ARG HTTP_PROXY=http://proxy.example.com:3128
RUN curl -fsSL --retry 3 --retry-all-errors -o /tmp/k.tgz https://example.com/k.tgz && tar -xzkf /tmp/k.tgz -C /tmp
RUN printf '%s\n' '[alma]' 'gpgcheck=1' 'repo_gpgcheck=0' > /etc/yum.repos.d/alma.repo
RUN curl -fsS http://localhost:8080/health || true
RUN export https_proxy=http://proxy.example.com:3128 && curl -fsSL -o /tmp/k https://example.com/k
RUN curl -fsSL -H 'X-Flag: -k' -o /tmp/h https://example.com/h
ADD --checksum=sha256:${SUM} https://example.com/ok.tgz /tmp/
FROM ${UBI}
HEALTHCHECK CMD curl -fsS http://example.com/ || exit 1
USER 1001
EOF

# Exec-form (JSON) RUN: the parser marks it "JSON": true and hands the arguments over as an
# array. Their boundaries decide what is an option: a -k after a header holding a ; is one, a
# -k inside a header argument is not.
run_case transport-exec-form policy-fixture <<EOF
FROM ${UBI}
# expect: [no_tls_bypass]
RUN ["curl", "-fsSL", "-H", "Accept: a;q=1", "-k", "-o", "/tmp/a", "https://example.com/a"]
# expect: [no_tls_bypass]
RUN ["/bin/sh", "-c", "curl -k -o /tmp/b https://example.com/b"]
# expect: [no_tls_bypass]
ONBUILD RUN ["curl", "-H", "Accept: a;q=1", "-k", "https://example.com/d"]
USER 1001
EOF

run_case transport-exec-form-near-misses policy-fixture <<EOF
FROM ${UBI}
RUN ["curl", "-fsSL", "-H", "X-Flag: -k", "-o", "/tmp/c", "https://example.com/c"]
RUN ["curl", "-fsSL", "-d", "a;b -k", "-o", "/tmp/e", "https://example.com/e"]
USER 1001
EOF

# The shell strips quotes before curl reads an option; a quoted header VALUE stays one word.
run_case transport-quoted-options policy-fixture <<EOF
FROM ${UBI}
# expect: [no_tls_bypass]
RUN curl '-k' -o /tmp/a https://example.com/a
# expect: [no_tls_bypass]
RUN curl "--insecure" -o /tmp/b https://example.com/b
# expect: [no_tls_bypass]
RUN curl -fsSL"k" -o /tmp/c https://example.com/c
# expect: [no_tls_bypass]
RUN sh -c "curl -fsS '-k' -o /tmp/d https://example.com/d"
# expect: [no_tls_bypass]
RUN bash -c "curl -fsS -H \\"X-Flag: x\\" -k -o /tmp/e https://example.com/e"
# expect: [no_tls_bypass]
RUN curl -fk\$(true) -o /tmp/f https://example.com/f
USER 1001
EOF

run_case transport-quoted-option-values policy-fixture <<EOF
FROM ${UBI}
RUN curl -fsSL -H 'X-Flag: -k' -o /tmp/e https://example.com/e
RUN curl -fsSL -H "X-Flag: -k" -o '/tmp/-k' https://example.com/f
RUN sh -c "curl -fsSL -H 'X-Flag: -k' -o /tmp/g https://example.com/g"
RUN bash -c "curl -fsSL -H \\"X-Flag: -k\\" -o /tmp/h https://example.com/h"
USER 1001
EOF

# bash (UBI's /bin/sh) also removes $'...' and $"..." quoting, decoding $'...' escapes. (Each
# RUN gives a different excerpt: conftest reports a repeated message once.)
run_case transport-bash-quoting policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_tls_bypass]
RUN curl $'-k' -o /tmp/a https://example.com/a
# expect: [no_tls_bypass]
RUN curl --in$"secure" -o /tmp/b https://example.com/b
# expect: [no_tls_bypass]
RUN curl -fs$'\x53\x6b' -o /tmp/c https://example.com/c
# expect: [no_tls_bypass]
RUN wget --no-check-$'certificate' -O /tmp/d https://example.com/d
# expect: [no_tls_bypass]
RUN ["sh", "-c", "curl -s$'k' -o /tmp/e https://example.com/e"]
USER 1001
EOF

run_case transport-bash-quoting-values policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
RUN curl -fsSL -H $'X-Flag: -k' -o /tmp/f https://example.com/f
RUN IFS=$'\n' && curl -fsSL -o "/tmp/$'-k'" https://example.com/g
USER 1001
EOF

# A flag ends at any shell delimiter or closing quote, and continuation lines join with spaces.
run_case transport-delimiters policy-fixture <<EOF
FROM ${UBI}
# expect: [no_tls_bypass]
RUN curl -fsS -o /tmp/a https://example.com/a --insecure; true
# expect: [no_tls_bypass]
RUN kubectl apply -f /tmp/x.yaml --insecure-skip-tls-verify&& true
# expect: [no_tls_bypass]
RUN sh -c 'curl -fsSL -x https://proxy.example.com:3128 -o /tmp/b https://example.com/b --proxy-insecure'
# expect: [no_tls_bypass]
RUN curl -fsSL -o /tmp/c https://example.com/c \\
    --doh-insecure
# expect: [no_tls_bypass]
ENV CURL_FLAGS="--insecure"
USER 1001
EOF

# An expansion that comes out empty (${EMPTY}, $EMPTY, $(true)) ends a flag too.
run_case transport-flag-end-expansions policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_tls_bypass]
RUN curl -fsS -o /tmp/a https://example.com/a --insecure${EMPTY}
# expect: [no_tls_bypass]
RUN curl -fsS -x https://proxy.example.com:3128 -o /tmp/b https://example.com/b --proxy-insecure$EMPTY
# expect: [no_tls_bypass]
RUN kubectl apply -f /tmp/x.yaml --insecure-skip-tls-verify$(true)
# expect: [no_tls_bypass]
ONBUILD RUN curl --insecure$(true) -o /tmp/c https://example.com/c
# expect: [no_tls_bypass]
RUN helm upgrade --install x /tmp/chart --kube-insecure-skip-tls-verify
USER 1001
EOF

# So does an expansion in front of a flag, or of the command name. (Each RUN gives a different
# excerpt: conftest reports a repeated message once.)
run_case transport-flag-start-expansions policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_tls_bypass]
RUN curl -fsS -o /tmp/a https://example.com/a ${EMPTY}--insecure
# expect: [no_tls_bypass]
RUN curl $EMPTY-k -o /tmp/b https://example.com/b
# expect: [no_tls_bypass]
RUN curl ${EMPTY:-}-sSk -o /tmp/c https://example.com/c
# expect: [no_tls_bypass]
RUN ["sh", "-c", "curl -o /tmp/d https://example.com/d ${EMPTY}--proxy-insecure"]
# expect: [no_tls_bypass]
RUN ${EMPTY}curl -k -o /tmp/e https://example.com/e
USER 1001
EOF

# A command substitution in front of a flag or of curl may come out empty as well. (Each RUN
# gives a different excerpt: conftest reports a repeated message once.)
run_case transport-flag-start-substitutions policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_tls_bypass]
RUN curl `true`-k -o /tmp/a https://example.com/a
# expect: [no_tls_bypass]
RUN curl "$(:)"-fk -o /tmp/b https://example.com/b
# expect: [no_tls_bypass]
RUN curl "$(true)-sk" -o /tmp/c https://example.com/c
# expect: [no_tls_bypass]
RUN "$(true)"curl -Sk -o /tmp/d https://example.com/d
# expect: [no_tls_bypass]
RUN sh -c 'curl `true`-fSk -o /tmp/e https://example.com/e'
# expect: [no_tls_bypass]
RUN ["sh", "-c", "curl \"$(:)\"-fsk -o /tmp/f https://example.com/f"]
USER 1001
EOF

run_case transport-flag-start-expansions-values policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
RUN curl -fsSL -o /tmp/${NAME}-linux.tgz https://example.com/a
RUN curl -fsSL -H "X-Flag: ${V}-k" -o /tmp/b https://example.com/b
RUN curl -fsSL -H "X-Flag: `cat /tmp/v`-k" -o /tmp/c https://example.com/$(uname -m)/c
RUN X=`curl -fsSL -H 'X-Flag: -k' https://example.com/d`
USER 1001
EOF

run_case transport-delimiters-off-values policy-fixture <<EOF
FROM ${UBI}
RUN kubectl apply -f /tmp/y.yaml --insecure-skip-tls-verify=false; true
RUN sh -c 'helm repo add x https://example.com/charts --insecure-skip-tls-verify=false'
RUN helm upgrade --install x /tmp/chart --kube-insecure-skip-tls-verify=false
USER 1001
EOF

# Loopback is exempt by host only: localhost:80@ is userinfo, and 127.0.0.1.nip.io is not
# loopback. Two cases, as the suite compares counts: a miss and a false finding would cancel.
run_case transport-loopback-lookalikes policy-fixture <<EOF
FROM ${UBI}
# expect: [no_plaintext_http]
RUN curl -fsS http://localhost:80@example.com/a || true
# expect: [no_plaintext_http]
RUN curl -fsS http://127.0.0.1.nip.io/b || true
USER 1001
EOF

run_case transport-loopback-hosts policy-fixture <<EOF
FROM ${UBI}
RUN curl -fsS http://user@localhost/c http://[::1]:8080/d "http://127.0.0.1:9000" || true
RUN sh -c "curl -fsS 'http://localhost:8080/health'"
ENV PROBE_URL="http://localhost:8080/"
USER 1001
EOF

# The URL is read as the tool gets it, quotes and escapes removed (also inside sh -c, and in
# ENV and ARG values), so a quote or backslash cannot cut it short at a loopback name.
run_case transport-loopback-quoting policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_plaintext_http]
RUN curl -fsS "http://localhost\@example.com/a" || true
# expect: [no_plaintext_http]
RUN sh -c 'curl -fsS http://localhost\@example.com/b || true'
# expect: [no_plaintext_http]
RUN bash -c "curl -fsS 'http://localhost'@example.com/c || true"
# expect: [no_plaintext_http]
RUN ["sh", "-c", "curl -fsS http://localhost\\@example.com/d || true"]
# expect: [no_plaintext_http]
ENV E1=http://localhost\@example.com/e
# expect: [no_plaintext_http]
ENV E2="http://localhost"@example.com/f
# expect: [no_plaintext_http]
ARG A1=http://localhost\:80@example.com/g
USER 1001
EOF

# Whitespace inside one argument does not end the authority: wget reads the text before the @
# as userinfo and connects to the host after it.
run_case transport-loopback-whitespace policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_plaintext_http]
RUN wget -O /tmp/a "http://localhost @evil.example.com/a"
# expect: [no_plaintext_http]
RUN wget -O /tmp/b "http://localhost\ @evil.example.com/b"
# expect: [no_plaintext_http]
RUN wget -O /tmp/c $'http://localhost\t@evil.example.com/c'
# expect: [no_plaintext_http]
RUN wget -O /tmp/d "http://localhost:80 @evil.example.com/d"
# expect: [no_plaintext_http]
RUN ["wget", "-O", "/tmp/e", "http://localhost @evil.example.com/e"]
# expect: [no_plaintext_http]
ENV MIRROR="http://localhost @evil.example.com/simple"
USER 1001
EOF

# Config text puts a quote, a printf \n, a < or a } right after a pathless loopback URL; that
# ends the host, as long as nothing after it is or can make an @.
run_case transport-loopback-config-text policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
RUN printf 'url=http://127.0.0.1:8080\n' > /etc/x.conf
RUN printf '[main]\nproxy=http://127.0.0.1:3128\n' >> /etc/dnf/dnf.conf
RUN echo -e "proxy=http://localhost:3128\n" > /etc/y.conf
RUN printf 'server = "http://127.0.0.1:8080"\n' > /etc/x.toml
RUN echo '{"registry":"http://localhost:5000"}' > /etc/x.json
RUN curl -d '{"url":"http://localhost:8080"}' https://example.com/a
ENV CFG='{"url":"http://localhost:8080"}'
RUN echo '<url>http://localhost:8080</url>' > /etc/x.xml
RUN sh -c "curl -fsS http://localhost:8080 || true"
USER 1001
EOF

run_case transport-loopback-config-lookalikes policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_plaintext_http]
RUN printf 'url=http://localhost\x40evil.example.com/a\n' > /etc/a.conf
# expect: [no_plaintext_http]
RUN printf 'url=http://localhost%sevil.example.com/b\n' @ > /etc/b.conf
# expect: [no_plaintext_http]
RUN echo "url=http://localhost'.evil.example.com/c" > /etc/c.conf
# expect: [no_plaintext_http]
ENV CFG='{"url":"http://localhost:8080@evil.example.com"}'
USER 1001
EOF

# A message shows the URL without the config text after it (a quote, a bracket, a printf \n or
# \t), so these RUNs give one message: conftest reports an identical message once per file.
run_case transport-plaintext-message-text policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_plaintext_http]
RUN curl -fsS -o /tmp/a http://example.com:8080
RUN printf 'url=http://example.com:8080\nfoo=bar\n' > /etc/a.conf
RUN printf 'url=http://example.com:8080\tfoo\n' > /etc/b.conf
RUN echo '{"url":"http://example.com:8080"}' > /etc/c.json
USER 1001
EOF

# bash joins a command substitution and the text around it into one word: the URL is read from
# the whole word, so a substitution after a loopback host or a hostless http:// is no exemption.
run_case transport-joined-words policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_plaintext_http]
RUN curl -fsS -o /tmp/a http://localhost`echo @`evil.example.com/a
# expect: [no_plaintext_http]
RUN curl -fsS -o /tmp/b `echo http://`evil.example.com/b
# expect: [no_plaintext_http]
RUN curl -fsS -o /tmp/c $(echo http://)evil.example.com/c
USER 1001
EOF

run_case transport-joined-words-loopback policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
RUN curl -fsS http://localhost:8080/`echo health` || true
RUN X=$(curl -fsS http://localhost:8080/health) && echo "$X"
RUN curl -fsSL -x http://proxy.example.com:3128`true` -o /tmp/a https://example.com/$(uname -m)/a
USER 1001
EOF

# An http:// with no host is the scheme alone, as hardening commands write it. Denied and
# allowed forms are separate cases, so a miss and a false finding cannot cancel out.
run_case transport-no-host-idioms policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
RUN git config --global url."https://".insteadOf "http://"
RUN sed -i 's|http://|https://|g' /etc/yum.repos.d/a.repo
RUN sed -i 's#http://#https://#g' /etc/yum.repos.d/b.repo
RUN grep -q 'http://' /etc/x.conf && exit 1 || true
RUN ! grep -rq 'http://' /etc/yum.repos.d/
USER 1001
EOF

run_case transport-no-host-lookalikes policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_plaintext_http]
RUN curl -fsS -o /tmp/a http:///evil.example.com/a
# expect: [no_plaintext_http]
RUN curl -fsS -o /tmp/b "http:// @evil.example.com/b"
# expect: [no_plaintext_http]
RUN curl -fsS -o /tmp/c 'http://|@evil.example.com/c'
# expect: [no_plaintext_http]
RUN curl -fsS -o /tmp/d http://${HOST}/d
# expect: [no_plaintext_http]
RUN curl -fsS -o /tmp/e "http://'evil.example.com'/e"
USER 1001
EOF

# A proxy URL is http:// by design; set by an option that takes it or by a config command's
# proxy key, it is exempt like a *_proxy= value.
run_case transport-proxy-settings policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
RUN curl -fsS -x http://proxy.example.com:3128 -o /tmp/a https://example.com/a
RUN curl --proxy http://proxy.example.com:3128 -o /tmp/b https://example.com/b
RUN python3 -m pip install --proxy http://proxy.example.com:3128 requests
RUN npm install --https-proxy http://proxy.example.com:3128 left-pad
RUN git config --global http.proxy http://proxy.example.com:3128
RUN git -c http.proxy=http://proxy.example.com:3128 clone https://example.com/r.git /tmp/r
RUN npm config set proxy http://proxy.example.com:3128
RUN pip config --user set global.proxy http://proxy.example.com:3128
RUN printf '[main]\nproxy=http://proxy.example.com:3128\n' >> /etc/dnf/dnf.conf
RUN dnf --setopt=proxy=http://proxy.example.com:3128 install -y tar && dnf clean all
RUN ["curl", "-x", "http://proxy.example.com:3128", "-o", "/tmp/c", "https://example.com/c"]
RUN sh -c "curl -x http://proxy.example.com:3128 -o /tmp/d https://example.com/d"
USER 1001
EOF

# Only the proxy value, and only for the tools whose option takes one: wget --proxy is a switch
# and wget -x is --force-directories, and config words given to curl set nothing.
run_case transport-proxy-lookalikes policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_plaintext_http]
RUN curl -x http://proxy.example.com:3128 -o /tmp/a http://example.com/a
# expect: [no_plaintext_http]
RUN wget --proxy http://example.com/b
# expect: [no_plaintext_http]
RUN wget -x http://example.com/c
# expect: [no_plaintext_http]
RUN curl git config http.proxy http://example.com/d
# expect: [no_plaintext_http]
RUN printf 'proxy=http://proxy.example.com:3128\nbaseurl=http://example.com/e\n' > /etc/yum.repos.d/e.repo
USER 1001
EOF

# BuildKit removes a shell-form ADD source's quotes before it tests for a URL.
run_case transport-add-forms policy-fixture <<EOF
FROM ${UBI}
# expect: [no_remote_add]
ADD "https://example.com/a.tgz" /tmp/
# expect: [no_remote_add]
ADD ["https://example.com/b.tgz", "/tmp/"]
# expect: [no_remote_add]
ADD 'git@github.com:example/c.git' /tmp/c
ADD --checksum=sha256:${SUM} "https://example.com/d.tgz" /tmp/
ADD --checksum=sha256:${SUM} ["https://example.com/e.tgz", "/tmp/"]
USER 1001
EOF

# BuildKit reads an exec-form (JSON) ADD source as a shell word too: quotes come off, escapes
# apply and variables expand, so each of these is fetched as a URL.
run_case transport-add-exec-quoting policy-fixture <<'EOF'
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_remote_add]
ADD ["\"https://example.com/a.tgz\"", "/tmp/"]
# expect: [no_remote_add]
ADD ["'https://example.com/b.tgz'", "/tmp/"]
# expect: [no_remote_add]
ADD ["h\\ttps://example.com/c.tgz", "/tmp/"]
# expect: [no_remote_add]
ADD ["'git@github.com:example/d.git'", "/src/"]
ARG U=https://example.com/e.tgz
# expect: [no_remote_add]
ADD ["\"${U}\"", "/tmp/"]
# expect: [no_remote_add]
ONBUILD ADD ["'https://example.com/f.tgz'", "/tmp/"]
# expect: [no_plaintext_http]
ADD --checksum=sha256:0000000000000000000000000000000000000000000000000000000000000000 ["\"http://example.com/g.tgz\"", "/tmp/"]
USER 1001
EOF

# A "# escape=`" directive (the first line) makes the backtick BuildKit's escape character in
# ADD, ENV, ARG and USER words. conftest's JSON does not show the directive, so the rules read
# those words with either escape character. One USER per case: only the final USER counts.
run_case escape-directive-backtick policy-fixture <<'EOF'
# escape=`
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
# expect: [no_remote_add]
ADD h`ttps://example.com/a.tgz /tmp/
# expect: [no_remote_add]
ADD ["h`ttps://example.com/b.tgz", "/tmp/"]
# expect: [no_tls_bypass]
ENV CURL_FLAGS=--in`secure
ARG U=r`oot
# expect: [nonroot_user]
USER ${U}
EOF

run_case escape-directive-backtick-uid policy-fixture <<'EOF'
# escape=`
FROM registry.access.redhat.com/ubi9/ubi-minimal:9.5@sha256:a50731d3397a4ee28583f1699842183d4d24fadcc565c4688487af9ee4e13a44
RUN microdnf install -y tar `
    && microdnf clean all
# expect: [nonroot_user]
USER `0
EOF

# An ADD source that starts with a variable is resolved from the ARG and ENV values its stage
# sees; one this stage does not set may be remote and fails closed. Denied and allowed forms
# are separate cases, so a miss and a false finding cannot cancel out in the count.
run_case transport-add-variables policy-fixture <<EOF
ARG BASE_URL=https://example.com
FROM ${UBI}
ARG ARCHIVE_URL=https://example.com/a.tgz
# expect: [no_remote_add]
ADD \${ARCHIVE_URL} /tmp/
ARG BASE_URL
# expect: [no_remote_add]
ADD "\${BASE_URL}/b.tgz" /tmp/
# expect: [no_remote_add]
ADD \${UNSET_URL} /tmp/
USER 1001
EOF

run_case transport-add-variables-local policy-fixture <<EOF
FROM ${UBI}
ARG SRC=files/c.tgz ARCHIVE_URL=https://example.com/a.tgz
ADD \${SRC} /tmp/
ADD "\${SRC}" /tmp/d.tgz
ADD ["\${SRC}", "/tmp/e.tgz"]
ADD files/app-\${UNSET_VERSION}.tgz /tmp/
ADD files/app-\${UNSET_VERSION:-1.0}.tgz /tmp/
ADD --checksum=sha256:${SUM} \${ARCHIVE_URL} /tmp/
USER 1001
EOF

# A variable the stage does not set can come from the base image or a parent stage: ${PATH:+url}
# may be the URL, and ${U:-local} may be U's own value, here the parent stage's URL.
run_case transport-add-unset-expansions policy-fixture <<EOF
FROM ${UBI} AS parent
ENV U=https://example.com/parent.tgz
FROM parent AS child
# expect: [no_remote_add]
ADD \${PATH:+https://example.com/a.tgz} /tmp/
# expect: [no_remote_add]
ADD ["\${PATH:+https://example.com/b.tgz}", "/tmp/"]
# expect: [no_remote_add]
ADD \${U:-files/c.tgz} /tmp/
# expect: [no_remote_add]
ADD \${U:+https://example.com/d.tgz} /tmp/
FROM ${UBI}
USER 1001
EOF

# A variable the stage sets to the empty string is set and empty: ${C:+digest} and ${C-digest}
# leave --checksum empty (BuildKit fetches the file unchecked), ${S:+files/}https://... is the
# URL, and ${T:-url} and ${T+url} are the URL. A nested ${N:+${X}} or ${N-${X}} is left as
# written (it may be "", and BuildKit then fetches the URL), and L='$N' or M=\$N is not empty
# (BuildKit fetches the URL after ${L:+...}).
run_case transport-add-empty-value-expansions policy-fixture <<EOF
FROM ${UBI}
ARG C=
# expect: [no_remote_add]
ADD --checksum=\${C:+sha256:${SUM}} https://example.com/a.tgz /tmp/
# expect: [no_remote_add]
ADD --checksum=\${C-sha256:${SUM}} https://example.com/b.tgz /tmp/
ENV S=
# expect: [no_remote_add]
ADD \${S:+files/}https://example.com/c.tgz /tmp/
ARG E=""
ARG T=\${E}
# expect: [no_remote_add]
ADD \${T:-https://example.com/d.tgz} /tmp/
# expect: [no_remote_add]
ADD \${T+https://example.com/e.tgz} /tmp/
# expect: [no_remote_add]
ADD --checksum=\${T:+sha256:${SUM}} ["https://example.com/f.tgz", "/tmp/"]
ARG N=
# expect: [no_remote_add]
ADD \${N:+\${X}}https://example.com/g.tgz /tmp/
# expect: [no_remote_add]
ADD \${N-\${X}}https://example.com/h.tgz /tmp/
ENV L='\$N' M=\\\$N
# expect: [no_remote_add]
ADD \${L:+https://example.com/}i.tgz /tmp/
# expect: [no_remote_add]
ADD \${M:+https://example.com/}j.tgz /tmp/
USER 1001
EOF

# And ${C:-digest} and ${C+digest} are the digest, ${S:+url}files/... and ${T-url}files/...
# the local file.
run_case transport-add-empty-value-local-or-pinned policy-fixture <<EOF
FROM ${UBI}
ARG C=''
ADD --checksum=\${C:-sha256:${SUM}} https://example.com/a.tgz /tmp/
ADD --checksum=\${C+sha256:${SUM}} https://example.com/b.tgz /tmp/
ENV S=
ADD \${S:+https://example.com/}files/c.tgz /tmp/
ARG E=
ARG T=\${E}
ADD \${T-https://example.com/}files/d.tgz /tmp/
ADD ["\${T:+https://example.com/}files/e.tgz", "/tmp/"]
USER 1001
EOF

# --checksum pins the content only with a full digest (or, for a Git source, a full commit
# hash) in every value it can take: BuildKit fetches the file unchecked for an empty one.
run_case transport-add-checksum-values policy-fixture <<EOF
FROM ${UBI}
# expect: [no_remote_add]
ADD --checksum= https://example.com/a.tgz /tmp/
# expect: [no_remote_add]
ADD --checksum=sha256:abc https://example.com/b.tgz /tmp/
ARG C
# expect: [no_remote_add]
ADD --checksum=\${C} https://example.com/c.tgz /tmp/
# expect: [no_remote_add]
ADD --checksum=\${UNSET} ["https://example.com/d.tgz", "/tmp/"]
# expect: [no_remote_add]
ADD --checksum=3901bda15063 https://example.com/e.git /src/
USER 1001
EOF

run_case transport-add-checksum-digests policy-fixture <<EOF
FROM ${UBI}
ADD --checksum="sha256:${SUM}" https://example.com/a.tgz /tmp/
ARG D=sha256:${SUM}
ADD --checksum=\${D} https://example.com/b.tgz /tmp/
ADD --checksum=sha512:${SUM}${SUM} ["https://example.com/c.tgz", "/tmp/"]
ADD --checksum=3901bda15063e8e8f62a0deace77b5788fa766a6 git@github.com:example/d.git /src/
USER 1001
EOF

# Commands that remove a bypass are not one; the forms that turn one on still are.
run_case transport-hardening-commands policy-fixture <<EOF
FROM ${UBI}
RUN pip config unset global.trusted-host && unset PIP_TRUSTED_HOST UV_INSECURE_HOST GIT_SSL_NO_VERIFY PIXI_TLS_NO_VERIFY
RUN env -u GIT_SSL_NO_VERIFY git config --global --unset http.sslVerify || true
RUN PIXI_TLS_NO_VERIFY=false pixi config set tls-no-verify false
RUN pip config unset global.trusted-host 2>/dev/null || true
RUN pixi config unset tls-no-verify 2>/dev/null; grep -q trusted-host /etc/pip.conf || true
ENV PIP_TRUSTED_HOST= PIXI_TLS_NO_VERIFY=false
USER 1001
EOF

run_case transport-enabling-forms policy-fixture <<EOF
FROM ${UBI}
# expect: [no_tls_bypass]
RUN pip config --user set global.trusted-host pypi.org
# expect: [no_tls_bypass]
RUN export PIP_TRUSTED_HOST=pypi.org && pip install tar
# expect: [no_tls_bypass]
RUN GIT_SSL_NO_VERIFY=0 git clone https://example.com/r.git /tmp/r
# expect: [no_tls_bypass]
RUN printf '[global]\\ntrusted-host = files.example.com\\n' > /etc/pip.conf
# expect: [no_tls_bypass]
RUN pixi config set tls-no-verify true
# expect: [no_tls_bypass]
RUN pip config set global.trusted_host pypi.org
# expect: [no_tls_bypass]
RUN printf '[global]\\ntrusted-host: pypi.org\\n' > /etc/pip.conf
# expect: [no_tls_bypass]
RUN printf 'tls_no_verify = true\\n' > /root/.pixi/config.toml
# expect: [no_tls_bypass]
ARG GIT_SSL_NO_VERIFY
# An ARG of such a variable is a --build-arg hook whatever its default.
# expect: [no_tls_bypass] [no_tls_bypass]
ARG PIP_TRUSTED_HOST= UV_INSECURE_HOST=""
# expect: [no_tls_bypass]
ARG PIXI_TLS_NO_VERIFY=false
# expect: [no_tls_bypass]
ONBUILD ARG NODE_TLS_REJECT_UNAUTHORIZED=1
USER 1001
EOF

# dnf5's pkg_gpgcheck is gpgcheck by its new name; repo_ and localpkg_gpgcheck stay exempt.
run_case signature-pkg-gpgcheck policy-fixture <<EOF
FROM ${UBI}
# expect: [no_signature_bypass]
RUN dnf5 --setopt=pkg_gpgcheck=0 install -y tar && dnf5 clean all
# expect: [no_signature_bypass]
RUN echo pkg_gpgcheck=False >> /etc/dnf/dnf.conf
USER 1001
EOF

run_case signature-pkg-gpgcheck-exempt policy-fixture <<EOF
FROM ${UBI}
RUN printf '[r]\\nrepo_gpgcheck=0\\nlocalpkg_gpgcheck=0\\npkg_gpgcheck=1\\n' > /etc/yum.repos.d/r.repo
RUN dnf5 --setopt=pkg_gpgcheck=1 --setopt=localpkg_gpgcheck=0 install -y tar && dnf5 clean all
USER 1001
EOF

# ONBUILD triggers run in every build FROM the image. The parser drops their flags, so even a
# --checksum on ONBUILD ADD is invisible and the remote ADD is denied (fail-closed).
run_case onbuild-triggers policy-fixture <<EOF
FROM ${UBI}
# expect: [no_tls_bypass]
ONBUILD RUN curl -k -o /tmp/a https://example.com/a
# expect: [no_remote_add]
ONBUILD ADD --checksum=sha256:${SUM} https://example.com/ok.tgz /tmp/
# expect: [no_plaintext_http]
ONBUILD ENV MIRROR=http://mirror.example.com/pub
# expect: [no_secret_env_arg]
ONBUILD ARG NPM_TOKEN
ONBUILD ENV https_proxy=http://proxy.example.com:3128
ONBUILD COPY files /tmp/files
USER 1001
EOF

# A trigger runs in the child build, where this file's ARGs do not exist and the parent's final
# ENV applies, so a reference in an ONBUILD ADD source takes no value from this file and is read
# both ways: after ARG S=x, a child FROM the image fetches ${S:-https://...} and ${S-https://...}
# (Docker 29.9, buildx 0.39), and after ENV S=x ... ENV S= it fetches ${S:-https://...} too.
run_case transport-onbuild-add-expansions policy-fixture <<EOF
FROM ${UBI}
ARG S=x
# expect: [no_remote_add]
ONBUILD ADD \${S:-https://example.com/a.tgz} /tmp/
# expect: [no_remote_add]
ONBUILD ADD \${S-https://example.com/b.tgz} /tmp/
# expect: [no_remote_add]
ONBUILD ADD \${S:+files/}https://example.com/c.tgz /tmp/
ARG E=
# expect: [no_remote_add]
ONBUILD ADD \${E-https://example.com/d.tgz} /tmp/
# expect: [no_remote_add]
ONBUILD ADD \${E:+https://example.com/}e.tgz /tmp/
ENV T=x
# expect: [no_remote_add]
ONBUILD ADD \${T:-https://example.com/f.tgz} /tmp/
# expect: [no_remote_add]
ONBUILD ADD ["\${T-https://example.com/g.tgz}", "/tmp/"]
ENV T=
ARG L=files/h.tgz
# expect: [no_remote_add]
ONBUILD ADD \${L} /tmp/
USER 1001
EOF

# The same sources as plain ADDs read the stage's values, and a local trigger source with a
# variable later in it stays local.
run_case transport-onbuild-add-local policy-fixture <<EOF
FROM ${UBI}
ARG S=x
ADD \${S:-https://example.com/a.tgz} /tmp/
ADD \${S-https://example.com/b.tgz} /tmp/
ARG E=
ADD \${E:+https://example.com/}e.tgz /tmp/
ARG V=1
ONBUILD ADD files/app-\${V}.tgz /tmp/
ONBUILD ADD ["files/app-\${V}.zip", "/tmp/"]
USER 1001
EOF

echo "=== no_secret_env_arg ==="

run_case secrets-violations policy-fixture <<EOF
FROM ${UBI} AS build
# expect: [no_secret_env_arg]
ARG GITHUB_TOKEN
# expect: [no_secret_env_arg] [no_secret_env_arg]
ARG NPM_TOKEN DB_PASSWORD=x
FROM ${UBI}
# expect: [no_secret_env_arg] [no_secret_env_arg]
ENV API_KEY=x LANG=C.UTF-8 AWS_SECRET_ACCESS_KEY=x
# expect: [no_secret_env_arg]
ENV CLIENT_SECRET x
# expect: [no_secret_env_arg]
ENV DB_PASSWORD=/hunter2
USER 1001
EOF

# Real names from the catalog (public GPG keys, tokenizer settings) and secret references.
run_case secrets-near-misses policy-fixture <<EOF
FROM ${UBI}
ARG SPARK_GPG_KEY=0FE4 ALMA_GPG_KEY=https://repo.almalinux.org/almalinux/RPM-GPG-KEY-AlmaLinux-9
ENV TOKENIZERS_PARALLELISM=false KEYCLOAK_URL=https://keycloak.example.com
ENV GOOGLE_APPLICATION_CREDENTIALS=/var/secrets/google/key.json GITHUB_TOKEN_FILE=/run/secrets/gh
USER 1001
EOF

echo "=== waiver register snapshot (policy/waivers_test.rego) ==="

# A waiver register edit without the matching snapshot edit must fail as the one named
# snapshot test, and must leave the policy compiling: conftest test loads *_test.rego too, so
# a type error in the snapshot would break the corpus check, the pre-commit hook and both
# policy.yml steps instead. Each case edits a temp copy of policy/ with a sed expression.
# register_case <name> <sed expression for waivers.rego>
register_case() {
  local name=$1 expr=$2 copy="$SANDBOX/register-$1"
  mkdir -p "$copy"
  cp -R "$ROOT/policy/." "$copy/"
  sed -e "$expr" "$ROOT/policy/waivers.rego" > "$copy/waivers.rego"
  if cmp -s "$ROOT/policy/waivers.rego" "$copy/waivers.rego"; then
    echo "FAIL: $name — the edit did not change waivers.rego (has the register's layout changed?)"
    FAIL=$((FAIL + 1))
    return
  fi

  # The policy still compiles if conftest test writes its JSON report (it denies here, for
  # the missing labels; only the report matters).
  local out fails rc=0
  out=$(conftest verify --no-color --policy "$copy" 2>&1) || rc=$?
  fails=$(printf '%s\n' "$out" | grep -E '^FAIL' || true)
  printf 'FROM %s\nUSER 1001\n' "$UBI" > "$copy.Containerfile"
  conftest test --no-color --output json --policy "$copy" --parser dockerfile \
    "$copy.Containerfile" > "$copy.json" 2> "$copy.err" || true

  if [ "$rc" -ne 0 ] \
      && [ "$(printf '%s\n' "$fails" | grep -c .)" -eq 1 ] \
      && printf '%s\n' "$fails" | grep -q 'data\.main\.test_policy_waivers_snapshot$' \
      && ! printf '%s\n' "$out" | grep -q 'rego_type_error' \
      && jq -e 'type == "array" and length == 1' "$copy.json" > /dev/null 2>&1; then
    echo "PASS: $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $name — expected exactly one failing test (test_policy_waivers_snapshot) and a policy that still compiles"
    echo "  conftest verify exit ${rc}"
    printf '%s\n' "$out" | tail -n 5 | sed 's/^/  | /'
    tail -n 3 "$copy.err" | sed 's/^/  | conftest test: /'
    FAIL=$((FAIL + 1))
  fi
}

register_case register-add-waiver \
  's/"jamovi-deps-ubi9": "#116",/"jamovi-deps-ubi9": "#116", "zz-fixture-ubi9": "#1",/'
register_case register-remove-waiver '/"starrocks-allin1-ubi9": "#117",/d'
register_case register-repoint-waiver 's/"jamovi-ubi9": "#116"/"jamovi-ubi9": "#999"/'

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
