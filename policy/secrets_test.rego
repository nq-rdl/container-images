package main

# Tests for policy/secrets.rego, filtered to the "[no_secret_env_arg]" prefix.

_sec(msgs) := {m | some m in msgs; startswith(m, "[no_secret_env_arg]")}

_sec_from := {"Cmd": "from", "Value": ["registry.access.redhat.com/ubi9/ubi:9.8@sha256:abc"]}

test_denies_credential_like_arg_names if {
	every n in [
		"GITHUB_TOKEN",
		"NPM_TOKEN=x",
		"DB_PASSWORD",
		"MYSQL_ROOT_PASSWD",
		"GPG_PASSPHRASE",
		"AWS_SECRET_ACCESS_KEY",
		"CLIENT_SECRET",
		"API_KEY",
		"APIKEY",
		"PRIVATE_KEY",
		"ENCRYPTION_KEY",
		"REGISTRY_CREDENTIALS",
		"github_token",
	] {
		count(_sec(deny)) == 1 with input as [_sec_from, {"Cmd": "arg", "Value": [n]}]
	}
}

test_denies_credential_like_env_names if {
	count(_sec(deny)) == 1 with input as [_sec_from, {"Cmd": "env", "Value": ["AUTH_TOKEN", "x", "="]}]

	# One message per offending pair; the harmless pair is not reported.
	count(_sec(deny)) == 2 with input as [
		_sec_from,
		{"Cmd": "env", "Value": ["API_KEY", "x", "=", "LANG", "C.UTF-8", "=", "DB_PASSWORD", "x", "="]},
	]

	# Legacy `ENV NAME value` form.
	count(_sec(deny)) == 1 with input as [_sec_from, {"Cmd": "env", "Value": ["DB_PASSWORD", "x", ""]}]
}

# A trigger runs in every build FROM the image, so ENV and ARG triggers count too.
test_denies_credential_like_onbuild_names if {
	_sec(deny) == {"[no_secret_env_arg] ONBUILD ARG GITHUB_TOKEN looks like a credential: ENV values persist in the image config and ARG values in its build history; use RUN --mount=type=secret instead (credential handling)"} with input as [_sec_from, {"Cmd": "onbuild", "SubCmd": "ARG", "Value": ["GITHUB_TOKEN"]}]
	count(_sec(deny)) == 1 with input as [
		_sec_from,
		{"Cmd": "onbuild", "SubCmd": "ENV", "Value": ["LANG", "C.UTF-8", "=", "DB_PASSWORD", "x", "="]},
	]
}

# Whole-token matching: public-key material and look-alike names are not credentials.
test_allows_non_credential_names if {
	every n in [
		"SPARK_GPG_KEY=0FE4",
		"ALMA_GPG_KEY=https://repo.almalinux.org/almalinux/RPM-GPG-KEY-AlmaLinux-9",
		"PUBLIC_KEY=x",
		"TOKENIZERS_PARALLELISM=false",
		"KEYCLOAK_URL=https://x",
		"PASSWORDLESS=1",
		"SECRETARY=x",
		"KEYTAB",
	] {
		count(_sec(deny)) == 0 with input as [_sec_from, {"Cmd": "arg", "Value": [n]}]
	}
}

# References to a secret (a file, path, directory or endpoint), not the secret itself.
test_allows_secret_references if {
	every n in [
		"GITHUB_TOKEN_FILE",
		"DB_PASSWORD_FILE=db.txt",
		"SECRET_DIR=/run/secrets",
		"OAUTH_TOKEN_URL=https://auth.example.com/token",
		"GOOGLE_APPLICATION_CREDENTIALS=/var/secrets/google/key.json",
		"API_KEY=\"/run/secrets/api-key\"",
	] {
		count(_sec(deny)) == 0 with input as [_sec_from, {"Cmd": "arg", "Value": [n]}]
	}
	count(_sec(deny)) == 0 with input as [
		_sec_from,
		{"Cmd": "env", "Value": ["GOOGLE_APPLICATION_CREDENTIALS", "/var/secrets/google/key.json", "="]},
	]
}

# A value only counts as a path to a secret if it has a directory part: a bare /word is as
# likely to be a password that starts with a slash.
test_denies_root_level_absolute_values if {
	every n in ["DB_PASSWORD=/hunter2", "API_KEY=\"/s3cr3t\"", "GITHUB_TOKEN=/"] {
		count(_sec(deny)) == 1 with input as [_sec_from, {"Cmd": "arg", "Value": [n]}]
	}
	count(_sec(deny)) == 1 with input as [_sec_from, {"Cmd": "env", "Value": ["DB_PASSWORD", "/hunter2", "="]}]
}

test_secret_message if {
	_sec(deny) == {"[no_secret_env_arg] ARG GITHUB_TOKEN looks like a credential: ENV values persist in the image config and ARG values in its build history; use RUN --mount=type=secret instead (credential handling)"} with input as [_sec_from, {"Cmd": "arg", "Value": ["GITHUB_TOKEN"]}]
}

test_secret_rule_is_waivable if {
	fixture := [
		_sec_from,
		{"Cmd": "label", "Value": ["org.opencontainers.image.title", "\"x-ubi9\"", "="]},
		{"Cmd": "arg", "Value": ["GITHUB_TOKEN"]},
	]
	count(_sec(deny)) == 1 with input as fixture
	count(_sec(deny)) == 0 with input as fixture with policy_waivers as {"no_secret_env_arg": {"x-ubi9": "#1"}}
}
