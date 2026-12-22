package main

import data.helpers

# [no_secret_env_arg] Credentials must never be baked into an image: ENV values persist in the
# image config and ARG values in its build history (`docker history`), so anyone who can pull
# the image can read them. Pass build-time secrets with `RUN --mount=type=secret` instead.
# Applies to every stage and to ONBUILD ENV and ARG triggers. A static guardrail on names, not
# a sandbox: values are gitleaks' and Trivy's (docs/is18-controls.md, "Threat model").
#
# The check is on variable NAMES, as whole underscore-separated tokens, so that public-key
# material (SPARK_GPG_KEY, ALMA_GPG_KEY) and look-alikes (TOKENIZERS_PARALLELISM,
# PASSWORDLESS) are not flagged. Values are gitleaks' job (pre-commit and lint.yml).
_secret_name := `(?i)(?:^|_)(?:PASSWORD|PASSWD|PASSPHRASE|SECRET|TOKEN|CREDENTIALS?|(?:API|ACCESS|PRIVATE|SECRET|AUTH|CLIENT|SIGNING|ENCRYPTION|MASTER)_?KEY)(?:_|$)`

# A reference to a secret is not the secret: a name ending in _FILE, _PATH, _DIR or _URL, or a
# value that is an absolute path with a directory part
# (GOOGLE_APPLICATION_CREDENTIALS=/var/secrets/key.json). A bare /word is not exempt: it is as
# likely to be a password that starts with a slash.
_secret_reference_name := `(?i)_(?:FILE|PATH|DIR|URL)$`

_absolute_path_value := `^["']?/[^/\s"']+/`

# [label, name, value]; ENV values arrive as [name, value, sep] triples.
_declared contains [label, name, instr.Value[j + 1]] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "env"
	some j, name in instr.Value
	j % 3 == 0
}

# ARG NAME or ARG NAME=default; a missing default is "".
_declared contains [label, parts[0], concat("=", array.slice(parts, 1, count(parts)))] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "arg"
	some v in instr.Value
	parts := split(v, "=")
}

deny contains msg if {
	some [label, name, value] in _declared
	regex.match(_secret_name, name)
	not regex.match(_secret_reference_name, name)
	not regex.match(_absolute_path_value, value)
	not waived("no_secret_env_arg")
	msg := sprintf("[no_secret_env_arg] %s %s looks like a credential: ENV values persist in the image config and ARG values in its build history; use RUN --mount=type=secret instead (credential handling)", [label, name])
}
