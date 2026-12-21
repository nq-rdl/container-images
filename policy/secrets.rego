package main

# [no_secret_env_arg] Credentials must never be baked into an image: ENV values persist in the
# image config and ARG values in its build history (`docker history`), so anyone who can pull
# the image can read them. Pass build-time secrets with `RUN --mount=type=secret` instead.
# Applies to every stage. See docs/is18-controls.md.
#
# The check is on variable NAMES, as whole underscore-separated tokens, so that public-key
# material (SPARK_GPG_KEY, ALMA_GPG_KEY) and look-alikes (TOKENIZERS_PARALLELISM,
# PASSWORDLESS) are not flagged. Values are gitleaks' job (pre-commit and lint.yml).
_secret_name := `(?i)(?:^|_)(?:PASSWORD|PASSWD|PASSPHRASE|SECRET|TOKEN|CREDENTIALS?|(?:API|ACCESS|PRIVATE|SECRET|AUTH|CLIENT|SIGNING|ENCRYPTION|MASTER)_?KEY)(?:_|$)`

# A reference to a secret is not the secret: a name ending in _FILE, _PATH, _DIR or _URL, or a
# value that is an absolute path (GOOGLE_APPLICATION_CREDENTIALS=/var/secrets/key.json).
_secret_reference_name := `(?i)_(?:FILE|PATH|DIR|URL)$`

_absolute_path_value := `^["']?/`

_declared contains ["ENV", name, instr.Value[j + 1]] if {
	some instr in input
	instr.Cmd == "env"
	some j, name in instr.Value
	j % 3 == 0
}

# ARG NAME or ARG NAME=default; a missing default is "".
_declared contains ["ARG", parts[0], concat("=", array.slice(parts, 1, count(parts)))] if {
	some instr in input
	instr.Cmd == "arg"
	some v in instr.Value
	parts := split(v, "=")
}

deny contains msg if {
	some [kind, name, value] in _declared
	regex.match(_secret_name, name)
	not regex.match(_secret_reference_name, name)
	not regex.match(_absolute_path_value, value)
	not waived("no_secret_env_arg")
	msg := sprintf("[no_secret_env_arg] %s %s looks like a credential: ENV values persist in the image config and ARG values in its build history; use RUN --mount=type=secret instead (credential handling)", [kind, name])
}
