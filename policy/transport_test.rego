package main

import data.helpers

# Tests for policy/transport.rego. Each test keeps only the messages carrying the rule id
# under test ("[no_tls_bypass]", ...), so other rules in package main cannot leak in.

_tag(msgs, t) := {m | some m in msgs; startswith(m, t)}

_ubi_from := {"Cmd": "from", "Value": ["registry.access.redhat.com/ubi9/ubi:9.8@sha256:abc"]}

_run(cmd) := [_ubi_from, {"Cmd": "run", "Value": [cmd]}]

_env(name, value) := [_ubi_from, {"Cmd": "env", "Value": [name, value, "="]}]

_arg(v) := [_ubi_from, {"Cmd": "arg", "Value": [v]}]

# --- no_tls_bypass ---------------------------------------------------------------------

test_denies_tls_bypass_in_run if {
	every c in [
		"curl -k https://x -o /tmp/a",
		"curl -fsSLk https://x -o /tmp/a",
		"curl -fsSL -o /tmp/a -k https://x",
		"/usr/bin/curl -k https://x -o /tmp/a",
		"X=`curl -k https://x`",
		"sh -c 'curl -k https://x'",
		"curl -H 'Accept: a;q=1' -k https://x",
		"curl -H \"X-A: a|b\" -fsSL -k https://x",
		"curl -d it\\'s -k https://x",
		"curl --insecure https://x",
		"curl --proxy-insecure -x https://proxy:3128 https://x",
		"crane digest --insecure registry.local/x:1",
		"wget --no-check-certificate https://x",
		"wget -e check_certificate=off https://x",
		"pip install --trusted-host pypi.org foo",
		"pip config set global.trusted-host pypi.org",
		"PIP_TRUSTED_HOST=pypi.org pip install foo",
		"uv pip install --allow-insecure-host pypi.org foo",
		"dnf install -y --setopt=sslverify=0 foo",
		"microdnf install -y --setopt=ubi-9-baseos.sslverify=False foo",
		"printf '[r]\\nsslverify=0\\n' > /etc/yum.repos.d/r.repo",
		"git -c http.sslVerify=false clone https://x",
		"git config --global http.sslVerify false",
		"GIT_SSL_NO_VERIFY=1 git clone https://x",
		"export NODE_TLS_REJECT_UNAUTHORIZED=0 && npm ci",
		"npm config set strict-ssl false",
		"yarn config set enableStrictSsl false",
		"PYTHONHTTPSVERIFY=0 python3 fetch.py",
		"conda config --set ssl_verify false",
		"pixi install --tls-no-verify",
		"aws s3 cp --no-verify-ssl s3://b/k /tmp/k",
		"kubectl --insecure-skip-tls-verify apply -f x.yaml",
		"skopeo copy --src-tls-verify=false docker://x oci:y",
		"ssh -o StrictHostKeyChecking=no git@example.com",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _run(c)
	}
}

# JSON-form RUN arrives as an argument array.
test_denies_tls_bypass_in_json_run if {
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as [
		_ubi_from,
		{"Cmd": "run", "JSON": true, "Value": ["curl", "-k", "https://x"]},
	]
}

_exec(argv) := [_ubi_from, {"Cmd": "run", "JSON": true, "Value": argv}]

# Exec-form arguments keep their boundaries: a -k after a header value that holds a ; is still
# a curl option, and a -k inside one argument is part of that argument, not an option.
test_exec_form_run_keeps_argument_boundaries if {
	every argv in [
		["curl", "-H", "Accept: a;q=1", "-k", "https://x"],
		["curl", "-H", "X-A: a|b", "-fsSLk", "https://x"],
		["/bin/sh", "-c", "curl -k https://x"],
		["sh", "-c", "echo 'a b' && curl -k https://x"],
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _exec(argv)
	}
	every argv in [
		["curl", "-H", "X-Flag: -k", "https://x"],
		["curl", "-o", "it's -k", "https://x"],
		["curl", "-d", "a b", "https://x", "-o", "/tmp/-k"],
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 0 with input as _exec(argv)
	}
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as [
		_ubi_from,
		{"Cmd": "onbuild", "SubCmd": "RUN", "JSON": true, "Value": ["curl", "-H", "Accept: a;q=1", "-k", "https://x"]},
	]
	_tag(deny, "[no_tls_bypass]") == {"[no_tls_bypass] RUN `curl -H 'Accept: a;q=1' -k` turns off TLS or host verification (curl -k); trust the CA instead (DES: encryption in transit)"} with input as _exec(["curl", "-H", "Accept: a;q=1", "-k", "https://x"])
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://x/a; use https:// (DES: encryption in transit)"} with input as _exec(["curl", "-H", "A: b", "http://x/a"])
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _exec(["sh", "-c", "http_proxy=http://p:3128 curl -fsSL https://x"])
}

test_denies_tls_bypass_in_onbuild_run if {
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as [
		_ubi_from,
		{"Cmd": "onbuild", "SubCmd": "RUN", "Value": ["curl -k https://x"]},
	]
}

test_denies_tls_bypass_in_env_and_arg if {
	every pair in [
		["GIT_SSL_NO_VERIFY", "1"],
		["NODE_TLS_REJECT_UNAUTHORIZED", "0"],
		["PYTHONHTTPSVERIFY", "0"],
		["PIP_TRUSTED_HOST", "pypi.org"],
		["NPM_CONFIG_STRICT_SSL", "false"],
		["CONDA_SSL_VERIFY", "false"],
		["PIXI_TLS_NO_VERIFY", "true"],
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _env(pair[0], pair[1])
	}
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _arg("PIP_TRUSTED_HOST=pypi.org")
}

# Legacy `ENV NAME value` form: the separator slot is "".
test_denies_tls_bypass_in_legacy_env if {
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as [
		_ubi_from,
		{"Cmd": "env", "Value": ["NODE_TLS_REJECT_UNAUTHORIZED", "0", ""]},
	]
}

test_allows_tls_near_misses if {
	every c in [
		"curl -fsSL --retry 3 --retry-all-errors -o /tmp/kubectl https://x",
		"curl -fsSLokubectl https://x",
		"curl -fsSL -o /tmp/k.tgz https://x && tar -xzkf /tmp/k.tgz",
		"curl -fsSL https://x | tar -xzkf -",
		"curl -K /etc/curlrc https://x",
		"curl -H 'X-Flag: -k' https://x",
		"curl -fsSL https://x | xargs -n1 echo -k",
		"/opt/mycurl -k https://x",
		"wget -k https://x",
		"echo sslverify=1 >> /etc/dnf/dnf.conf",
		"git config --global http.sslVerify true",
		"export NODE_TLS_REJECT_UNAUTHORIZED=1",
		"PYTHONHTTPSVERIFY=1 python3 fetch.py",
		"kubectl --insecure-skip-tls-verify=false apply -f x.yaml",
		"skopeo copy --src-tls-verify=true docker://x oci:y",
		"ssh -o StrictHostKeyChecking=yes git@example.com",
		"podman --insecure-registry=x info",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 0 with input as _run(c)
	}
	count(_tag(deny, "[no_tls_bypass]")) == 0 with input as [
		_ubi_from,
		{"Cmd": "run", "JSON": true, "Value": ["curl", "-fsSL", "-o", "/tmp/k", "https://x"]},
	]
}

# The shell removes quotes and backslash escapes before curl sees an option, so a quoted option
# is an option. A quoted option VALUE (-H 'X-Flag: -k') is still one word, and not one.
test_denies_quoted_options if {
	every c in [
		"curl '-k' https://x",
		"curl \"--insecure\" https://x",
		"curl \"-fsSL\"k https://x",
		"curl -'k' https://x",
		"curl -\\k https://x",
		"'curl' -k https://x",
		"curl '--proxy-insecure' -x https://proxy:3128 https://x",
		"sh -c \"curl '-k' https://x\"",
		"X=\"$(curl '-k' https://x)\"",
		"kubectl \"--insecure-skip-tls-verify\" apply -f x.yaml",
		"skopeo copy --src-tls-verify \"false\" docker://x oci:y",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _run(c)
	}
	every c in [
		"curl -H 'X-Flag: -k' https://x",
		"curl -H \"X-Flag: -k\" -o '/tmp/a b' https://x",
		"curl -fsSL -o '/tmp/-k' https://x",
		"sh -c \"curl -H 'X-Flag: -k' https://x\"",

		# A nested line's quotes are escaped in the text as written; its words are read instead.
		"bash -c \"curl -fsSL -H \\\"X-Flag: -k\\\" https://x\"",
		"sh -c \"curl -H \\\"X-Flag: -k\\\" -o /tmp/a https://x && echo \\\"-k\\\"\"",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 0 with input as _run(c)
	}
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _run("bash -c \"curl -fsSL -H \\\"X-Flag: x\\\" -k https://x\"")
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _run("curl -fk$(true) https://x")
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _run("curl -k\\; https://x")
	_tag(deny, "[no_tls_bypass]") == {"[no_tls_bypass] RUN `curl -k` turns off TLS or host verification (curl -k); trust the CA instead (DES: encryption in transit)"} with input as _run("curl '-k' https://x")
}

# bash, UBI's /bin/sh, also reads $'...' (ANSI-C, escapes decoded) and $"..." (locale) quoting,
# even in POSIX mode: the RUN word view removes them as it removes '...' and "...".
test_denies_options_in_bash_quoting if {
	every c in [
		"curl $'-k' https://x",
		"curl $\"-k\" https://x",
		"curl -$'k' https://x",
		"curl --$'insecure' https://x",
		"curl --$\"insecure\" https://x",
		"curl --in$'secure' https://x",
		"curl $'--insecure' https://x",
		"wget --no-check-$'certificate' https://x",
		"kubectl apply --insecure-skip-$'tls-verify' -f x.yaml",
		"curl $'\\x2dk' https://x",
		"curl $'\\x2Dk' https://x",
		"curl $'\\055k' https://x",
		"curl $'\\55k' https://x",
		"curl $'\\u002dk' https://x",
		"curl $'\\U0000002d\\x6b' https://x",
		"curl $'\\'x' -k https://x",
		"sh -c $'curl -k https://x'",
		"sh -c \"curl $'-k' https://x\"",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _run(c)
	}
	every c in [
		"curl -H $'X-Flag: -k' https://x",
		"curl -H $'X-Flag:\\t-k' https://x",
		"curl -o \"$'-k'\" https://x",
		"curl $'-\\x01k' https://x",
		"IFS=$'\\n' && curl -fsSL https://x",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 0 with input as _run(c)
	}
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _exec(["sh", "-c", "curl $'\\x2dk' https://x"])
	count(_tag(deny, "[no_signature_bypass]")) == 1 with input as _run("dnf5 --setopt=pkg_$'gpgcheck'=0 install -y foo")
	_tag(deny, "[no_tls_bypass]") == {"[no_tls_bypass] RUN `curl -k` turns off TLS or host verification (curl -k); trust the CA instead (DES: encryption in transit)"} with input as _run("curl $'\\x2dk' https://x")
}

# A flag ends at any shell delimiter, not only at a space: ; && || | & ( ) > a backtick, a
# closing quote, or the end of a continued line. kubectl's explicit =false is still allowed.
test_flag_ends_at_shell_delimiters if {
	every c in [
		"curl https://x --insecure; true",
		"curl https://x --insecure&& true",
		"curl https://x --insecure|| true",
		"curl https://x --insecure| tee /tmp/log",
		"curl https://x --insecure& wait",
		"(curl https://x --insecure)",
		"X=`curl https://x --insecure`",
		"sh -c 'curl https://x --insecure'",
		"curl https://x --insecure>/dev/null",
		"curl https://x    --insecure",
		"kubectl apply -f x.yaml --insecure-skip-tls-verify; true",
		"kubectl apply -f x.yaml --insecure-skip-tls-verify=TRUE&& true",
		"sh -c 'helm repo add x https://x --insecure-skip-tls-verify'",

		# An expansion that comes out empty ends the flag as well.
		"curl https://x --insecure${EMPTY}",
		"curl https://x --insecure$EMPTY",
		"curl https://x --insecure$(true)",
		"curl https://x --proxy-insecure\"$EMPTY\"",
		"kubectl apply -f x.yaml --insecure-skip-tls-verify${EMPTY}",
		"kubectl apply -f x.yaml --insecure-skip-tls-verify$(true)",

		# helm's own name for the kube-apiserver connection.
		"helm upgrade --install x ./chart --kube-insecure-skip-tls-verify",
		"helm upgrade --install x ./chart --kube-insecure-skip-tls-verify=true; true",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _run(c)
	}
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as [_ubi_from, {"Cmd": "onbuild", "SubCmd": "RUN", "Value": ["curl --insecure$(true) https://x"]}]
	every c in [
		"kubectl apply -f x.yaml --insecure-skip-tls-verify=false; true",
		"kubectl --insecure-skip-tls-verify=false&& true",
		"sh -c 'helm repo add x https://x --insecure-skip-tls-verify=false'",
		"helm upgrade --install x ./chart --kube-insecure-skip-tls-verify=false",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 0 with input as _run(c)
	}

	# ENV and ARG values are shell words too: the quotes come off before a tool reads them.
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _env("CURL_FLAGS", "\"--insecure\"")
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _arg("CURL_FLAGS=--insecure")
	_tag(deny, "[no_tls_bypass]") == {"[no_tls_bypass] RUN `--insecure` turns off TLS or host verification (--insecure); trust the CA instead (DES: encryption in transit)"} with input as _run("curl https://x --insecure; true")
	_tag(deny, "[no_tls_bypass]") == {"[no_tls_bypass] RUN `--insecure` turns off TLS or host verification (--insecure); trust the CA instead (DES: encryption in transit)"} with input as _run("curl https://x --insecure${EMPTY}")
}

# An expansion that may come out empty also leaves a bare flag when it comes first in the word
# (${EMPTY}--insecure is --insecure), and before the command name (${EMPTY}curl is curl).
test_flag_starts_after_an_expansion if {
	every c in [
		"curl https://x ${EMPTY}--insecure",
		"curl https://x $EMPTY--insecure",
		"curl ${EMPTY}-k https://x",
		"curl $EMPTY-k https://x",
		"curl ${EMPTY:-}-k https://x",
		"curl ${EMPTY}-sSk https://x",
		"curl -fsS ${A}${B}-k https://x",
		"curl \"${EMPTY}\"-k https://x",
		"curl https://x ${EMPTY}--proxy-insecure",
		"${EMPTY}curl -k https://x",
		"pip config ${EMPTY}set global.trusted-host pypi.org",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _run(c)
	}
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _exec(["sh", "-c", "curl https://x ${EMPTY}--insecure"])
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _exec(["curl", "${EMPTY}-k", "https://x"])
	_tag(deny, "[no_tls_bypass]") == {"[no_tls_bypass] RUN `${EMPTY}--insecure` turns off TLS or host verification (--insecure); trust the CA instead (DES: encryption in transit)"} with input as _run("curl https://x ${EMPTY}--insecure")

	# Text after the expansion that is not the option is still not one.
	every c in [
		"curl -fsSL -o /tmp/${NAME}-linux.tgz https://x",
		"curl -fsSL https://x/${VERSION}-k.tgz -o /tmp/a",
		"curl -fsSL -H \"X-Flag: ${V}-k\" https://x",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 0 with input as _run(c)
	}
}

# A command substitution may come out empty too: `true`-k, "$(:)"-k and "$(true)-k" are a bare
# -k once the shell is done, and "$(true)"curl is curl, also inside sh -c. A backtick one is cut
# from its word by the word-by-word view, so a view with every substitution read as empty is
# read as well.
test_flag_starts_after_a_command_substitution if {
	every c in [
		"curl `true`-k https://x",
		"curl `true` -k https://x",
		"curl \"`true`\"-k https://x",
		"curl \"$(:)\"-k https://x",
		"curl \"$(true)-k\" https://x",
		"curl $(true)-k https://x",
		"\"$(true)\"curl -k https://x",
		"`true`curl -k https://x",
		"curl https://x `true`--insecure",
		"curl https://x \"$(true)\"--proxy-insecure",
		"sh -c 'curl `true`-k https://x'",
		"sh -c 'curl \"$(:)\"-k https://x'",
		"sh -c 'curl \"$(true)-k\" https://x'",
		"sh -c '\"$(true)\"curl -k https://x'",
		"sh -c \"curl \\\"\\$(printf '')\\\"-k https://x\"",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _run(c)
	}
	every argv in [
		["sh", "-c", "curl `true`-k https://x"],
		["sh", "-c", "curl \"$(:)\"-k https://x"],
		["sh", "-c", "\"$(true)\"curl -k https://x"],
		["sh", "-c", "curl \"`true`\"-k https://x"],

		# Read like ["curl", "${EMPTY}-k"] (fail-closed), though no shell runs an exec-form one.
		["curl", "`true`-k", "https://x"],
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _exec(argv)
	}

	# The empty prefix itself, at pattern level, on rebuilt words that keep the substitution (the
	# view that reads substitutions as empty would catch these RUNs on its own).
	every v in ["curl '$(:)-k' https://x", "curl '`true`-k' https://x", "'$(true)curl' -k https://x", "'$(a (b))curl' -k"] {
		regex.match(_tls_bypass_patterns["curl -k"], v)
	}
	regex.match(_tls_bypass_patterns["--insecure"], "curl https://x '$(true)`true`--insecure'")

	# A substitution elsewhere in an argument leaves it an argument, and one inside a quoted
	# value leaves the value quoted.
	every c in [
		"curl -fsSL -H \"X-Flag: $(cat /tmp/v) -k\" https://x",
		"curl -fsSL -H \"X-Flag: `cat /tmp/v`-k\" https://x",
		"curl -fsSL https://x/$(uname -m)/a -o /tmp/a",
		"X=`curl -fsSL -H 'X-Flag: -k' https://x`",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 0 with input as _run(c)
	}
}

# The word-by-word RUN view sets operators apart, which hides the flag patterns' own end
# anchors; they are checked here on text no view rebuilds (a RUN as written, an ENV value).
test_flag_patterns_end_at_delimiters if {
	every t in ["--insecure; true", "--insecure&& true", "--insecure|x", "--insecure'", "--insecure\"", "--insecure)", "--insecure`", "--insecure>/dev/null", "--insecure=t;", "--insecure${X}", "--insecure$X", "--insecure$(true)"] {
		regex.match(_tls_bypass_patterns["--insecure"], sprintf("curl x %s", [t]))
	}
	every t in ["--insecure-skip-tls-verify; true", "--insecure-skip-tls-verify&&", "--insecure-skip-tls-verify'", "--insecure-skip-tls-verify=1)", "--insecure-skip-tls-verify${X}", "--insecure-skip-tls-verify=true$X"] {
		regex.match(_tls_bypass_patterns["kubectl/helm --insecure-skip-tls-verify"], sprintf("kubectl %s", [t]))
	}
	every t in ["--insecure-skip-tls-verify=false; true", "--insecure-skip-tls-verify=false'", "--insecure-skip-tls-verify-x"] {
		not regex.match(_tls_bypass_patterns["kubectl/helm --insecure-skip-tls-verify"], sprintf("kubectl %s", [t]))
	}
	not regex.match(_tls_bypass_patterns["--insecure"], "curl x --insecure-skip-tls-verify")
}

# Commands that REMOVE a bypass are hardening, not a bypass: only the forms that turn one on
# count. git turns verification off when GIT_SSL_NO_VERIFY is set at all, whatever its value.
test_allows_commands_that_remove_a_bypass if {
	every c in [
		"pip config unset global.trusted-host",
		"pip config --global unset global.trusted-host && pip install foo",
		"pip config unset global.trusted-host; pip install foo",
		"unset PIP_TRUSTED_HOST",
		"unset PIP_TRUSTED_HOST UV_INSECURE_HOST && pip install foo",
		"env -u PIP_TRUSTED_HOST pip install foo",
		"PIP_TRUSTED_HOST= pip install foo",
		"PIP_TRUSTED_HOST=\"\" pip install foo",
		"test -z \"$PIP_TRUSTED_HOST\"",
		"unset GIT_SSL_NO_VERIFY",
		"env -u GIT_SSL_NO_VERIFY git clone https://x",
		"git config --global --unset http.sslVerify",
		"unset PIXI_TLS_NO_VERIFY",
		"pixi config unset tls-no-verify",
		"PIXI_TLS_NO_VERIFY=false pixi install",
		"pixi config set tls-no-verify false",

		# A redirection or a read is not a value being set.
		"pip config unset global.trusted-host 2>/dev/null || true",
		"pip config --user unset global.trusted_host >/dev/null 2>&1",
		"pip config get global.trusted-host 2>/dev/null || true",
		"pixi config unset tls-no-verify 2>/dev/null",
		"grep trusted-host /etc/pip.conf",
		"grep -q tls-no-verify /root/.pixi/config.toml || true",
		"sed -i '/trusted-host/d' /etc/pip.conf",
		"printf 'tls_no_verify = false\\n' > /root/.pixi/config.toml",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 0 with input as _run(c)
	}
	count(_tag(deny, "[no_tls_bypass]")) == 0 with input as _exec(["pip", "config", "unset", "global.trusted-host"])
	count(_tag(deny, "[no_tls_bypass]")) == 0 with input as _env("PIP_TRUSTED_HOST", "\"\"")
	count(_tag(deny, "[no_tls_bypass]")) == 0 with input as _env("PIXI_TLS_NO_VERIFY", "false")
}

test_denies_commands_that_enable_a_bypass if {
	every c in [
		"pip install --trusted-host=pypi.org foo",
		"pip config --user set install.trusted-host \"pypi.org files.pythonhosted.org\"",
		"export PIP_TRUSTED_HOST=pypi.org",
		"printf '[global]\\ntrusted-host = pypi.org\\n' > /etc/pip.conf",
		"echo 'allow-insecure-host = [\"pypi.org\"]' >> /etc/uv/uv.toml",
		"UV_INSECURE_HOST=pypi.org uv pip install foo",
		"export GIT_SSL_NO_VERIFY=true",
		"GIT_SSL_NO_VERIFY=0 git clone https://x",
		"GIT_SSL_NO_VERIFY= git clone https://x",
		"PIXI_TLS_NO_VERIFY=true pixi install",
		"pixi config set tls-no-verify true",

		# The spellings the tools accept: pip maps "_" to "-" in config names and its
		# configparser takes ":" as well as "="; pixi reads tls_no_verify as tls-no-verify.
		"pip config set global.trusted_host pypi.org",
		"pip config set --user global.trusted-host pypi.org 2>/dev/null",
		"printf '[global]\\ntrusted_host = pypi.org\\n' > /etc/pip.conf",
		"printf '[global]\\ntrusted-host: pypi.org\\n' > /etc/pip.conf",
		"echo 'trusted-host: pypi.org' >> /etc/pip.conf",
		"printf '[global]\\ntrusted-host =\\n    pypi.org\\n' > /etc/pip.conf",
		"printf 'tls_no_verify = true\\n' > /root/.pixi/config.toml",
		"pixi config set --global tls-no-verify true",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _run(c)
	}
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _env("GIT_SSL_NO_VERIFY", "0")

	# An ARG of a variable that switches a bypass on exists to let a --build-arg do so, whatever
	# its default: a --build-arg overrides the default, and RUN sees ARGs in its environment.
	# One finding per ARG, also when the default itself turns the bypass on.
	every v in [
		"GIT_SSL_NO_VERIFY", "PIP_TRUSTED_HOST", "UV_INSECURE_HOST", "PIXI_TLS_NO_VERIFY",
		"GIT_SSL_NO_VERIFY=", "PIP_TRUSTED_HOST=", "UV_INSECURE_HOST=\"\"", "PIXI_TLS_NO_VERIFY=",
		"PIXI_TLS_NO_VERIFY=false", "PIP_TRUSTED_HOST=pypi.org", "GIT_SSL_NO_VERIFY=1",
		"NODE_TLS_REJECT_UNAUTHORIZED", "NODE_TLS_REJECT_UNAUTHORIZED=1", "NODE_TLS_REJECT_UNAUTHORIZED=0",
		"PYTHONHTTPSVERIFY=1", "NPM_CONFIG_STRICT_SSL=true", "CONDA_SSL_VERIFY=true",
	] {
		count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _arg(v)
		count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _onbuild("ARG", [v])
	}
	_tag(deny, "[no_tls_bypass]") == {"[no_tls_bypass] ARG `PIXI_TLS_NO_VERIFY=false` lets a --build-arg turn off TLS or host verification (pixi tls-no-verify), whatever its default; remove the ARG and trust the CA instead (DES: encryption in transit)"} with input as _arg("PIXI_TLS_NO_VERIFY=false")

	# Only the exact name: an ARG that merely contains one is read like any other.
	every v in ["PIP_TRUSTED_HOSTS_FILE=/etc/hosts.txt", "MY_GIT_SSL_NO_VERIFY_NOTE=x"] {
		count(_tag(deny, "[no_tls_bypass]")) == 0 with input as _arg(v)
	}
}

test_tls_bypass_message if {
	_tag(deny, "[no_tls_bypass]") == {"[no_tls_bypass] RUN `curl -fsSLk` turns off TLS or host verification (curl -k); trust the CA instead (DES: encryption in transit)"} with input as _run("curl -fsSLk https://x -o /tmp/a")

	# The separator before curl (a path, a backtick, a quote) is not part of the quoted match.
	every c in ["/usr/bin/curl -k https://x", "X=`curl -k https://x`", "sh -c 'curl -k https://x'"] {
		_tag(deny, "[no_tls_bypass]") == {"[no_tls_bypass] RUN `curl -k` turns off TLS or host verification (curl -k); trust the CA instead (DES: encryption in transit)"} with input as _run(c)
	}
}

# --- no_signature_bypass ---------------------------------------------------------------

test_denies_signature_bypass if {
	every c in [
		"dnf install -y --nogpgcheck foo",
		"microdnf --nogpgcheck install -y foo",
		"dnf5 install -y --no-gpgchecks foo",
		"printf '[r]\\ngpgcheck=0\\n' > /etc/yum.repos.d/r.repo",
		"dnf --setopt=gpgcheck=False install -y foo",
		"rpm -i --nosignature x.rpm",
		"rpm -i --nodigest x.rpm",
		"apt-get install -y --allow-unauthenticated foo",
		"echo 'deb [trusted=yes] https://x stable main' > /etc/apt/sources.list.d/x.list",
		"apk add --allow-untrusted x.apk",
	] {
		count(_tag(deny, "[no_signature_bypass]")) == 1 with input as _run(c)
	}
}

test_allows_signature_near_misses if {
	every c in [
		"printf '%s\\n' '[alma]' 'gpgcheck=1' 'gpgkey=file:///k' > /etc/yum.repos.d/alma.repo",
		"printf '[r]\\nrepo_gpgcheck=0\\nlocalpkg_gpgcheck=0\\n' > /etc/yum.repos.d/r.repo",
		"rpm --import https://x/RPM-GPG-KEY",
	] {
		count(_tag(deny, "[no_signature_bypass]")) == 0 with input as _run(c)
	}
}

# dnf5 calls gpgcheck pkg_gpgcheck. repo_gpgcheck (repository metadata) and localpkg_gpgcheck
# (local RPM files, off by default) remain exempt.
test_denies_dnf5_pkg_gpgcheck_off if {
	every c in [
		"dnf5 --setopt=pkg_gpgcheck=0 install -y foo",
		"dnf5 --setopt=pkg_gpgcheck=False install -y foo",
		"dnf --setopt=ubi-9-baseos.pkg_gpgcheck=0 install -y foo",
		"dnf5 config-manager setopt pkg_gpgcheck=0",
		"echo pkg_gpgcheck=False >> /etc/dnf/dnf.conf",
		"printf '[main]\\npkg_gpgcheck=0\\n' > /etc/dnf/dnf.conf",
		"sed -i 's/^pkg_gpgcheck=.*/pkg_gpgcheck=0/' /etc/dnf/dnf.conf",
		"sed -i 's/gpgcheck=1/gpgcheck=0/' /etc/yum.repos.d/x.repo",
	] {
		count(_tag(deny, "[no_signature_bypass]")) == 1 with input as _run(c)
	}
	every c in [
		"dnf5 --setopt=pkg_gpgcheck=1 install -y foo",
		"echo pkg_gpgcheck=True >> /etc/dnf/dnf.conf",
		"printf '[r]\\nrepo_gpgcheck=0\\nlocalpkg_gpgcheck=0\\npkg_gpgcheck=1\\n' > /etc/yum.repos.d/r.repo",
	] {
		count(_tag(deny, "[no_signature_bypass]")) == 0 with input as _run(c)
	}
	_tag(deny, "[no_signature_bypass]") == {"[no_signature_bypass] RUN `pkg_gpgcheck=0` skips package signature or digest checks (gpgcheck=0); import the signing key instead (supply-chain integrity)"} with input as _run("dnf5 --setopt=pkg_gpgcheck=0 install -y foo")
}

test_signature_bypass_message if {
	_tag(deny, "[no_signature_bypass]") == {"[no_signature_bypass] RUN `--nogpgcheck` skips package signature or digest checks (dnf/yum --nogpgcheck); import the signing key instead (supply-chain integrity)"} with input as _run("dnf install -y --nogpgcheck foo")
}

# --- no_plaintext_http -----------------------------------------------------------------

test_denies_plaintext_http if {
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _run("curl -fsSL http://example.com/a -o /tmp/a")
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _run("pip install --index-url HTTP://pypi.internal/simple foo")
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _run("curl -fsSL http://localhost.example.com/a")
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _env("MIRROR_URL", "http://mirror.example.com/x")
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _arg("MIRROR_URL=http://mirror.example.com/x")
	count(_tag(deny, "[no_plaintext_http]")) == 2 with input as _run("curl http://a.example.com/x && curl http://b.example.com/y")
}

# ADD sources are fetches too; --checksum proves integrity, not confidentiality.
test_denies_plaintext_http_add if {
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as [
		_ubi_from,
		{"Cmd": "add", "Flags": [_checksum], "Value": ["http://example.com/a.tgz", "/tmp/"]},
	]
}

test_allows_plaintext_http_exemptions if {
	every c in [
		"curl -fsS http://localhost:8080/health",
		"curl -fsS http://127.0.0.1:9000/",
		"curl -fsS http://[::1]/",
		"curl -fsSL https://example.com/a",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _run(c)
	}

	# An HTTP proxy URL is http:// by design; the tunnelled traffic is still TLS.
	every pair in [["https_proxy", "http://proxy.corp:3128"], ["HTTP_PROXY", "http://proxy.corp:3128"]] {
		count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _env(pair[0], pair[1])
	}
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _arg("http_proxy=http://proxy.corp:3128")

	# In a RUN, the proxy assignment's value is exempt wherever the assignment sits.
	every c in [
		"export https_proxy=http://proxy.corp:3128 && curl -fsSL https://example.com/a",
		"HTTPS_PROXY=\"http://proxy.corp:3128\" curl -fsSL https://example.com/a",
		"env http_proxy='http://proxy.corp:3128' NO_PROXY=localhost pip install foo",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _run(c)
	}

	# Runtime probes are not build-time fetches and are not inspected.
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as [
		_ubi_from,
		{"Cmd": "healthcheck", "Value": ["CMD", "curl -fsS http://example.com/ || exit 1"]},
	]
}

# Only a loopback HOST is exempt: an optional port must be digits and be followed by the end of
# the authority (/ ? # or the end of the URL). Text before an @ is userinfo, not the host.
test_loopback_exemption_needs_a_loopback_host if {
	every c in [
		"curl http://localhost:80@example.com/a",
		"curl http://127.0.0.1:8080@evil.example.com/",
		"curl http://localhost@evil.example.com/",
		"curl http://[::1]@evil.example.com/",
		"curl http://127.0.0.1.evil.example.com/",
		"curl http://localhost.evil.example.com/",
		"curl http://0.0.0.0.evil.example.com/",
		"curl http://localhost:80\\@evil.example.com/",
		"curl http://localhost:8o@evil.example.com/",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _run(c)
	}
	every c in [
		"curl http://localhost",
		"curl http://localhost:/x",
		"curl http://localhost?x=1",
		"curl http://localhost#a",
		"curl \"http://localhost:8080\"",
		"curl http://user@localhost/",
		"curl http://user:pw@127.0.0.1:9000/x",
		"curl http://[::1]:8080/",
		"curl http://LOCALHOST:8080/",

		# After the port's ":" the host is settled: a bad port is the tool's error, not another host.
		"curl http://localhost:8o/",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _run(c)
	}
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://localhost:80@example.com/a; use https:// (DES: encryption in transit)"} with input as _run("curl http://localhost:80@example.com/a")
}

# Whitespace inside one argument does not end the authority: GNU Wget reads
# "http://localhost @evil.example.com/a" as userinfo "localhost%20" and connects to the host
# after the @ (Python's urlsplit agrees). The authority runs to / ? # or the end of the word.
test_loopback_authority_runs_across_whitespace if {
	every c in [
		"wget -O /tmp/a \"http://localhost @evil.example.com/a\"",
		"wget -O /tmp/a \"http://localhost\\ @evil.example.com/a\"",
		"wget -O /tmp/a $'http://localhost\\t@evil.example.com/a'",
		"wget -O /tmp/a \"http://localhost:80 @evil.example.com/a\"",
		"wget -O /tmp/a 'http://localhost;@evil.example.com/a'",
		"wget -O /tmp/a \"http://localhost $AT/a\"",
		"sh -c \"wget -O /tmp/a 'http://localhost @evil.example.com/a'\"",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _run(c)
	}
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _exec(["wget", "-O", "/tmp/a", "http://localhost @evil.example.com/a"])
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _env("MIRROR", "\"http://localhost @evil.example.com/simple\"")
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _arg("MIRROR=\"http://localhost @evil.example.com/simple\"")
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://localhost @evil.example.com/a; use https:// (DES: encryption in transit)"} with input as _run("wget -O /tmp/a \"http://localhost @evil.example.com/a\"")

	# A command line inside one word still reads as its own words.
	every c in [
		"sh -c \"curl -fsS http://localhost:8080 || true\"",
		"bash -c 'until curl -fsS http://127.0.0.1:9000; do sleep 1; done'",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _run(c)
	}
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _exec(["sh", "-c", "until curl -fsS http://127.0.0.1:9000; do sleep 1; done"])
}

# Config text written by printf or echo puts a quote, a printf-style \n, a < or a } right after a
# loopback URL with no path. That ends the host: what follows the port, or a character no host
# name holds, cannot reach another host unless it is or can make an @ (an @, a $ expansion, a %
# format, a backslash escape other than \n \t \r, a backtick). With no port, no "." may follow
# either: wget resolves localhost'.evil.example.com as it stands.
test_loopback_allows_config_text_after_the_host if {
	every c in [
		"printf 'url=http://127.0.0.1:8080\\n' > /etc/x.conf",
		"printf '[main]\\nproxy=http://127.0.0.1:3128\\n' >> /etc/dnf/dnf.conf",
		"echo -e \"proxy=http://localhost:3128\\n\"",
		"printf 'server = \"http://127.0.0.1:8080\"\\n' > /etc/x.toml",
		"echo '{\"registry\":\"http://localhost:5000\"}' > /etc/x.json",
		"curl -d '{\"url\":\"http://localhost:8080\"}' https://example.com/a",
		"echo '<url>http://localhost:8080</url>' > /etc/x.xml",
		"printf 'url=http://localhost\\n' > /etc/x.conf",
		"echo '{\"url\":\"http://localhost\"}' > /etc/x.json",
		"printf 'url=http://127.0.0.1:8080/\\n' > /etc/x.conf",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _run(c)
	}
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _env("CFG", "'{\"url\":\"http://localhost:8080\"}'")

	every c in [
		"printf 'url=http://localhost\\x40evil.example.com/\\n' > /etc/x.conf",
		"printf 'url=http://localhost\\100evil\\056example\\056com/' > /etc/x.conf",
		"printf 'url=http://localhost%sevil.example.com/' @ > /etc/x.conf",
		"echo 'url=http://localhost\".evil.example.com/' > /etc/x.conf",
		"echo \"url=http://localhost'.evil.example.com/\" > /etc/x.conf",
		"echo '{\"url\":\"http://localhost:8080@evil.example.com\"}' > /etc/x.json",
		"echo 'url=http://localhost:`cat /tmp/p`/' > /etc/x.conf",
		"echo 'url=http://localhost\u3002evil.example.com/' > /etc/x.conf",
		"echo 'url=http://localhost-evil.example.com/' > /etc/x.conf",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _run(c)
	}
}

# An http:// with no host after it names the scheme, not a URL: hardening commands write it
# alone (git's insteadOf, a sed rewrite, a grep for leftovers). It ends the word, or a ? or #
# follows it, or a character no host name holds and then no host before / ? # or the end. A
# host still counts: curl reads http:///evil.example.com as evil.example.com, and an @, a "$"
# expansion or a dotted name after the scheme is not hostless.
test_plaintext_http_needs_a_host if {
	every c in [
		"git config --global url.\"https://\".insteadOf \"http://\"",
		"sed -i 's|http://|https://|g' /etc/yum.repos.d/x.repo",
		"sed -i 's#http://#https://#g' /etc/yum.repos.d/x.repo",
		"sed -i -e 's,HTTP://,https://,' /etc/x.conf",
		"grep -q 'http://' /etc/x.conf && exit 1 || true",
		"! grep -rq 'http://' /etc/yum.repos.d/",
		"sh -c \"grep -q 'http://' /etc/x.conf && exit 1 || true\"",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _run(c)
	}
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _exec(["git", "config", "--global", "url.https://.insteadOf", "http://"])
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _env("PLAIN_SCHEME", "http://")

	every c in [
		"curl http:///evil.example.com/a",
		"curl \"http:// @evil.example.com/a\"",
		"curl 'http://|@evil.example.com/a'",
		"curl http://$HOST/a",
		"curl http://${HOST}/a",
		"curl \"http://'evil.example.com'/a\"",
		"curl \"http:// evil.example.com/a\"",
		"curl 'http://\\evil.example.com/a'",
		"sed -i 's|http://|http://mirror.example.com/|' /etc/x.repo",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _run(c)
	}
}

# bash joins a command substitution and the text around it into one word, where the
# word-by-word view cuts the word at a backtick or parenthesis. The URL is read from the whole
# word too, so a substitution after a loopback host, or after a hostless http://, is not exempt.
test_plaintext_http_reads_a_word_joined_by_a_substitution if {
	every c in [
		"curl http://localhost`echo @`evil.example.com/a",
		"curl http://127.0.0.1:8080`echo @`evil.example.com/a",
		"curl `echo http://`evil.example.com/a",
		"curl $(echo http://)evil.example.com/a",
		"curl \"$(printf 'http://')\"evil.example.com/a",
		"X=1 curl http://localhost`echo @`evil.example.com/a; true",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _run(c)
	}
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://localhost`echo @`evil.example.com/a; use https:// (DES: encryption in transit)"} with input as _run("curl http://localhost`echo @`evil.example.com/a")

	# A URL the word's pieces already hold is reported once, as the pieces show it.
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://example.com/a; use https:// (DES: encryption in transit)"} with input as _run("curl http://example.com/a`true`")
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://example.com; use https:// (DES: encryption in transit)"} with input as _run("curl http://example.com`echo /a`")
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _run("curl http://example.com$(echo /a)")

	every c in [
		"curl http://localhost:8080/`echo health`",
		"curl -x http://proxy.example.com:3128`true` https://example.com/a",
		"env X=`curl -x http://proxy.example.com:3128 https://example.com/a`",
		"X=$(curl -fsS http://localhost:8080/health)",
		"curl -fsSL https://example.com/$(uname -m)/a",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _run(c)
	}
}

# The URL in a message is shown without the config text after it.
test_plaintext_http_message_trims_trailing_text if {
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://example.com:8080; use https:// (DES: encryption in transit)"} with input as _run("printf 'url=http://example.com:8080\\n' > /etc/x.conf")
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] ENV uses plaintext http://example.com:8080; use https:// (DES: encryption in transit)"} with input as _env("CFG", "'{\"url\":\"http://example.com:8080\"}'")
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://example.com/a; use https:// (DES: encryption in transit)"} with input as _run("echo '<url>http://example.com/a</url>' > /etc/x.xml")
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://localhost:${PORT}; use https:// (DES: encryption in transit)"} with input as _run("curl http://localhost:${PORT}")

	# A printf \n or \t ends the shown authority as whitespace does, unless the text after it is
	# what makes the URL plaintext (then the whole authority is shown).
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://example.com:8080; use https:// (DES: encryption in transit)"} with input as _run("printf 'url=http://example.com:8080\\nfoo=bar\\n' > /etc/x.conf")
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://example.com; use https:// (DES: encryption in transit)"} with input as _run("printf 'url=http://example.com\\tfoo\\n' > /etc/x.conf")
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://localhost\\n@evil.example.com/; use https:// (DES: encryption in transit)"} with input as _run("printf 'url=http://localhost\\n@evil.example.com/\\n' > /etc/x.conf")
}

# The URL is read from the words a tool receives: quotes and escapes removed (in a RUN, an ENV
# or ARG value, and inside sh -c), so a quote or backslash after a loopback name cannot cut the
# URL short of its real host. Only a real end of the authority (/ ? # or the end of the word)
# after the host and port exempts it.
test_loopback_exemption_reads_the_dequoted_url if {
	every c in [
		"curl \"http://localhost\\@example.com/a\"",
		"curl \"http://localhost\"@example.com/a",
		"curl http://localhost$'\\x40'example.com/a",
		"curl http://localhost$(printf @)example.com/a",
		"curl http://localhost${AT:-@}example.com/a",
		"sh -c 'curl http://localhost\\@example.com/a'",
		"sh -c \"curl http://localhost\\@example.com/a\"",
		"sh -c \"curl http://localhost':80'@example.com/a\"",
		"bash -c \"curl 'http://localhost'@example.com/a\"",
		"X=\"$(curl http://localhost\\@example.com/a)\"",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _run(c)
	}
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _exec(["sh", "-c", "curl http://localhost\\@example.com/a"])
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _exec(["curl", "http://localhost\\@example.com/a"])
	every v in [
		"http://localhost\\@example.com/a",
		"http://localhost\\:80@example.com/a",
		"\"http://localhost\"@example.com/a",
		"'http://localhost'@example.com/a",
		"\"http://localhost\\@example.com/a\"",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _env("X", v)
		count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _arg(sprintf("X=%s", [v]))
	}
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as [_ubi_from, {"Cmd": "env", "Value": ["X", "\"http://localhost\\@example.com/a\"", ""]}]
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://localhost@example.com/a; use https:// (DES: encryption in transit)"} with input as _run("sh -c \"curl 'http://localhost'@example.com/a\"")

	every c in [
		"curl \"http://localhost:8080/x\" 'http://127.0.0.1'",
		"curl http://localhost:8080/health||true",
		"sh -c 'curl -fsS http://localhost:8080/health'",
		"sh -c \"curl 'http://[::1]:8080/'\"",
		"X=\"$(curl http://localhost/a)\"",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _run(c)
	}
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _exec(["sh", "-c", "curl http://localhost:8080/health"])
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _env("X", "\"http://localhost:8080/\"")
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _arg("X='http://127.0.0.1'")
}

# A *_proxy assignment exempts its own value only: any other http:// URL in the same RUN is
# still a plaintext fetch.
test_proxy_exemption_covers_only_the_proxy_value if {
	every c in [
		"http_proxy=http://proxy.corp:3128 curl http://evil.example.com/x",
		"export https_proxy=http://proxy.corp:3128 && curl http://evil.example.com/x",
		"http_proxy=http://proxy.corp:3128&&curl http://evil.example.com/x",
	] {
		_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://evil.example.com/x; use https:// (DES: encryption in transit)"} with input as _run(c)
	}
}

# A proxy URL is http:// by design whichever way it is set: an option that takes it (curl -x,
# --proxy, --https-proxy), a key=URL in one word (proxy= in dnf.conf, --setopt=proxy=,
# git -c http.proxy=), or a config command's proxy key (git config http.proxy, npm config set
# proxy, pip config set global.proxy). The value is exempt; any other http:// URL in the same
# RUN still counts.
test_proxy_exemption_covers_option_and_config_forms if {
	every c in [
		"curl --proxy http://proxy.corp:3128 -fsSL https://example.com/a",
		"curl -fsS -x http://proxy.corp:3128 https://example.com/a",
		"/usr/bin/curl -x http://proxy.corp:3128 https://example.com/a",
		"curl --proxy=http://proxy.corp:3128 https://example.com/a",
		"pip install --proxy http://user:pw@proxy.corp:3128 foo",
		"python3 -m pip install --proxy http://proxy.corp:3128 foo",
		"npm install --https-proxy http://proxy.corp:3128 foo",
		"git config --global http.proxy http://proxy.corp:3128",
		"git config --global http.https://github.com/.proxy http://proxy.corp:3128",
		"git -c http.proxy=http://proxy.corp:3128 clone https://example.com/r.git",
		"npm config set proxy http://proxy.corp:3128",
		"npm config set https-proxy http://proxy.corp:3128",
		"pip config --user set global.proxy http://proxy.corp:3128",
		"printf '[main]\\nproxy=http://proxy.corp:3128\\n' >> /etc/dnf/dnf.conf",
		"dnf --setopt=proxy=http://proxy.corp:3128 install -y foo",
		"cd /tmp && curl -x http://proxy.corp:3128 https://example.com/a | sh",
		"sh -c \"curl --proxy http://proxy.corp:3128 https://example.com/a\"",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _run(c)
	}
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _exec(["curl", "--proxy", "http://proxy.corp:3128", "https://example.com/a"])
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _env("PIP_PROXY", "http://proxy.corp:3128")

	# Only the proxy value: another URL in the same command or text is still read.
	every c in [
		"curl --proxy http://proxy.corp:3128 http://evil.example.com/x",
		"git config --global http.proxy http://proxy.corp:3128 && curl http://evil.example.com/x",
		"printf 'proxy=http://proxy.corp:3128\\nbaseurl=http://evil.example.com/x\\n' > /etc/yum.repos.d/r.repo",
	] {
		_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://evil.example.com/x; use https:// (DES: encryption in transit)"} with input as _run(c)
	}

	# Only for the tools whose option takes the proxy: wget --proxy is a switch and -x is
	# --force-directories, so wget fetches the URL after them; the words of a config command
	# set nothing as arguments of curl; a word that merely ends in "proxy=" is no setting; and
	# behind sudo (or env, or another wrapper) the forms are not recognised (fail-closed). A
	# spaced key = URL line is not read either (write proxy=URL).
	every c in [
		"wget --proxy http://evil.example.com/x",
		"sh -c \"wget --proxy http://evil.example.com/x\"",
		"wget -x http://evil.example.com/x",
		"curl set proxy http://evil.example.com/x",
		"curl git config http.proxy http://evil.example.com/x",
		"wget proxy= http://evil.example.com/x",
		"curl --noproxy '*' http://evil.example.com/x",
		"curl http://noproxy=evil.example.com/x",
		"sudo curl --proxy http://proxy.corp:3128 https://example.com/a",
		"echo 'proxy = http://proxy.corp:3128' >> /etc/dnf/dnf.conf",
	] {
		count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _run(c)
	}
}

test_plaintext_http_message if {
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] RUN uses plaintext http://example.com/a; use https:// (DES: encryption in transit)"} with input as _run("curl -fsSL http://example.com/a -o /tmp/a")
}

# --- no_remote_add ---------------------------------------------------------------------

_digest := "sha256:0000000000000000000000000000000000000000000000000000000000000000"

_checksum := concat("=", ["--checksum", _digest])

test_denies_remote_add_without_checksum if {
	every src in ["https://example.com/a.tgz", "git@github.com:x/y.git", "git://example.com/y.git", "HTTPS://example.com/a.tgz"] {
		count(_tag(deny, "[no_remote_add]")) == 1 with input as [
			_ubi_from,
			{"Cmd": "add", "Flags": ["--chown=1001:0"], "Value": [src, "/tmp/"]},
		]
	}
}

test_allows_add_with_checksum_or_local_source if {
	count(_tag(deny, "[no_remote_add]")) == 0 with input as [
		_ubi_from,
		{"Cmd": "add", "Flags": [_checksum], "Value": ["https://example.com/a.tgz", "/tmp/"]},
	]
	count(_tag(deny, "[no_remote_add]")) == 0 with input as [
		_ubi_from,
		{"Cmd": "add", "Flags": [], "Value": ["files/a.tgz", "/tmp/"]},
	]
}

_add(flags, value) := [_ubi_from, {"Cmd": "add", "Flags": flags, "Value": value}]

# --checksum pins the content only with a full digest: BuildKit (Docker 29.9, buildx 0.39) takes
# sha256:<64 hex digits> (sha384 and sha512 parse too, but it compares them with the sha256 of
# the content, so the build fails), or for a Git source a commit hash, which it also accepts
# cut to a prefix. An empty --checksum= checks nothing and the build fetches the file; a value
# its variables can leave empty or unresolved is the same. So every value the flag can take,
# quotes removed and variables expanded as in the source, must be a full digest or a full
# (40 or 64 digit) commit hash, in lower case as BuildKit requires.
test_remote_add_checksum_must_be_a_digest if {
	every fixture in [
		_add(["--checksum="], ["https://example.com/a.tgz", "/tmp/"]),
		_add(["--checksum=sha256:abc"], ["https://example.com/a.tgz", "/tmp/"]),
		_add([concat("", ["--checksum=", substring(_digest, 0, 70)])], ["https://example.com/a.tgz", "/tmp/"]),
		_add(["--checksum=sha256:5891B5B522D5DF086D0FF0B110FBD9D21BB4FC7163AF34D08286A2E846F6BE03"], ["https://example.com/a.tgz", "/tmp/"]),
		_add([concat("", ["--checksum=SHA256:", substring(_digest, 7, -1)])], ["https://example.com/a.tgz", "/tmp/"]),
		_add(["--checksum=md5:d41d8cd98f00b204e9800998ecf8427e"], ["https://example.com/a.tgz", "/tmp/"]),
		_add(["--checksum=3901bda15063"], ["https://example.com/r.git", "/src/"]),
		_add(["--checksum=${C}"], ["https://example.com/a.tgz", "/tmp/"]),
		_exec_add(["--checksum=${C}"], ["https://example.com/a.tgz", "/tmp/"]),
		[_ubi_from, _argi("C"), {"Cmd": "add", "Flags": ["--checksum=${C}"], "Value": ["https://example.com/a.tgz", "/tmp/"]}],
		[_ubi_from, _argi("C="), _argi(concat("=", ["C", _digest])), {"Cmd": "add", "Flags": ["--checksum=$C"], "Value": ["https://example.com/a.tgz", "/tmp/"]}],
		_add(["--checksum="], ["${UNSET_URL}", "/tmp/"]),
	] {
		count(_tag(deny, "[no_remote_add]")) == 1 with input as fixture
	}

	every fixture in [
		_add([_checksum], ["https://example.com/a.tgz", "/tmp/"]),
		_add([concat("", ["--checksum=\"", _digest, "\""])], ["https://example.com/a.tgz", "/tmp/"]),
		_add([concat("", ["--checksum=sha384:", substring(concat("", [substring(_digest, 7, -1), substring(_digest, 7, -1)]), 0, 96)])], ["https://example.com/a.tgz", "/tmp/"]),
		_add([concat("", ["--checksum=sha512:", substring(_digest, 7, -1), substring(_digest, 7, -1)])], ["https://example.com/a.tgz", "/tmp/"]),
		[_ubi_from, _argi(concat("=", ["C", _digest])), {"Cmd": "add", "Flags": ["--checksum=${C}"], "Value": ["https://example.com/a.tgz", "/tmp/"]}],
		[_ubi_from, _argi(concat("=", ["C", _digest])), {"Cmd": "add", "JSON": true, "Flags": ["--checksum=$C"], "Value": ["https://example.com/a.tgz", "/tmp/"]}],
		_add(["--checksum=3901bda15063e8e8f62a0deace77b5788fa766a6"], ["git@github.com:x/y.git", "/src/"]),
		_add([concat("", ["--checksum=", substring(_digest, 7, -1)])], ["https://example.com/r.git", "/src/"]),
	] {
		count(_tag(deny, "[no_remote_add]")) == 0 with input as fixture
	}

	_tag(deny, "[no_remote_add]") == {"[no_remote_add] ADD https://example.com/a.tgz has --checksum=sha256:abc, which is not a full digest in every value it can take; use --checksum=sha256:<64 hex digits> (a full commit hash for a Git source), or download with curl and verify with sha256sum -c (supply-chain integrity)"} with input as _add(["--checksum=sha256:abc"], ["https://example.com/a.tgz", "/tmp/"])
	_tag(deny, "[no_remote_add]") == {"[no_remote_add] ADD ${UNSET_URL} has --checksum=, which is not a full digest in every value it can take, and its variables do not resolve in this stage, so it may be a remote URL; give them local defaults, add --checksum=sha256:<digest>, or COPY the file (supply-chain integrity)"} with input as _add(["--checksum="], ["${UNSET_URL}", "/tmp/"])
}

# BuildKit runs an exec-form (JSON) ADD source through the same shell-word lexer as a shell-form
# one: quotes come off, escapes apply and variables expand, so each of these is fetched as a URL
# (checked on BuildKit: the quoted, escaped and quoted-${U} forms fail with a connection error,
# a local path with "not found").
_exec_add(flags, value) := [_ubi_from, {"Cmd": "add", "JSON": true, "Flags": flags, "Value": value}]

test_remote_add_reads_exec_form_sources_as_shell_words if {
	every fixture in [
		_exec_add([], ["\"https://example.com/a.tgz\"", "/tmp/"]),
		_exec_add([], ["'https://example.com/a.tgz'", "/tmp/"]),
		_exec_add([], ["h\\ttps://example.com/a.tgz", "/tmp/"]),
		_exec_add([], ["'git@github.com:org/repo.git'", "/src/"]),
		[_ubi_from, _argi("U=https://example.com/a.tgz"), {"Cmd": "add", "JSON": true, "Flags": [], "Value": ["\"${U}\"", "/tmp/"]}],
		[_ubi_from, {"Cmd": "onbuild", "SubCmd": "ADD", "JSON": true, "Flags": [], "Value": ["'https://example.com/a.tgz'", "/tmp/"]}],
	] {
		count(_tag(deny, "[no_remote_add]")) == 1 with input as fixture
	}
	_tag(deny, "[no_remote_add]") == {"[no_remote_add] ADD https://example.com/a.tgz has no --checksum; add --checksum=sha256:<digest>, or download with curl and verify with sha256sum -c (supply-chain integrity)"} with input as _exec_add([], ["'https://example.com/a.tgz'", "/tmp/"])
	count(_tag(deny, "[no_remote_add]")) == 0 with input as _exec_add([_checksum], ["'https://example.com/a.tgz'", "/tmp/"])
	count(_tag(deny, "[no_remote_add]")) == 0 with input as _exec_add([], ["'files/a b.tgz'", "/tmp/"])
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] ADD uses plaintext http://example.com/a.tgz; use https:// (DES: encryption in transit)"} with input as _exec_add([_checksum], ["\"http://example.com/a.tgz\"", "/tmp/"])
}

# A "# escape=`" directive makes the backtick BuildKit's escape character in ADD sources and ENV
# and ARG values (ADD h`ttps://... is fetched; ENV X=--in`secure sets --insecure). The parser
# output does not show the directive, so these words are read with either escape character.
test_reads_backtick_escapes_in_buildkit_words if {
	every fixture in [
		_add([], ["h`ttps://example.com/a.tgz", "/tmp/"]),
		_exec_add([], ["h`ttps://example.com/a.tgz", "/tmp/"]),
		_add([], ["`git@github.com:org/repo.git", "/src/"]),
		[_ubi_from, _argi("U=h`ttps://example.com/a.tgz"), {"Cmd": "add", "Flags": [], "Value": ["${U}", "/tmp/"]}],
	] {
		count(_tag(deny, "[no_remote_add]")) == 1 with input as fixture
	}
	_tag(deny, "[no_remote_add]") == {"[no_remote_add] ADD https://example.com/a.tgz has no --checksum; add --checksum=sha256:<digest>, or download with curl and verify with sha256sum -c (supply-chain integrity)"} with input as _add([], ["h`ttps://example.com/a.tgz", "/tmp/"])
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _env("CURL_FLAGS", "--in`secure")
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _arg("CURL_FLAGS=--in`secure")
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _env("X", "GIT_SSL_NO_`VERIFY=1")
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _env("MIRROR", "h`ttp://mirror.example.com/x")
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _add([_checksum], ["h`ttp://example.com/a.tgz", "/tmp/"])
	count(_tag(deny, "[no_remote_add]")) == 0 with input as _add([], ["files/`a.tgz", "/tmp/"])
}

# A shell-form ADD source is a shell word: BuildKit removes its quotes and escapes before it
# decides whether the source is a URL.
test_remote_add_reads_the_source_as_buildkit_does if {
	every src in [
		"\"https://example.com/a.tgz\"",
		"'https://example.com/a.tgz'",
		"\"https\"://example.com/a.tgz",
		"https\\://example.com/a.tgz",
		"'git@github.com:x/y.git'",
	] {
		_tag(deny, "[no_remote_add]") == {sprintf("[no_remote_add] ADD %s has no --checksum; add --checksum=sha256:<digest>, or download with curl and verify with sha256sum -c (supply-chain integrity)", [helpers.shell_word(src)])} with input as _add([], [src, "/tmp/"])
	}
	count(_tag(deny, "[no_remote_add]")) == 1 with input as [_ubi_from, {"Cmd": "add", "JSON": true, "Flags": [], "Value": ["https://example.com/a.tgz", "/tmp/"]}]
	count(_tag(deny, "[no_remote_add]")) == 1 with input as _onbuild("ADD", ["\"https://example.com/a.tgz\"", "/tmp/"])
	count(_tag(deny, "[no_remote_add]")) == 0 with input as _add([_checksum], ["\"https://example.com/a.tgz\"", "/tmp/"])
	count(_tag(deny, "[no_remote_add]")) == 0 with input as _add([], ["\"files/a b.tgz\"", "/tmp/"])
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] ADD uses plaintext http://example.com/a.tgz; use https:// (DES: encryption in transit)"} with input as _add([_checksum], ["\"http://example.com/a.tgz\"", "/tmp/"])
}

_argi(v) := {"Cmd": "arg", "Value": [v]}

_url_arg := _argi("ARCHIVE_URL=https://example.com/a.tgz")

# An ADD source that starts with a variable is resolved from the ARG defaults and ENV values its
# stage can see (helpers.expand_word); a remote value needs --checksum like a literal one.
test_remote_add_resolves_variables if {
	every fixture in [
		[_ubi_from, _url_arg, {"Cmd": "add", "Flags": [], "Value": ["${ARCHIVE_URL}", "/tmp/"]}],
		[_ubi_from, _url_arg, {"Cmd": "add", "Flags": [], "Value": ["$ARCHIVE_URL", "/tmp/"]}],
		[_ubi_from, _url_arg, {"Cmd": "add", "Flags": [], "Value": ["\"${ARCHIVE_URL}\"", "/tmp/"]}],
		[_ubi_from, _url_arg, {"Cmd": "add", "JSON": true, "Flags": [], "Value": ["${ARCHIVE_URL}", "/tmp/"]}],
		[_ubi_from, _url_arg, {"Cmd": "onbuild", "SubCmd": "ADD", "Flags": [], "Value": ["${ARCHIVE_URL}", "/tmp/"]}],
		[_ubi_from, {"Cmd": "env", "Value": ["BASE", "https://example.com", "="]}, _argi("URL=${BASE}/a.tgz"), {"Cmd": "add", "Flags": [], "Value": ["${URL}", "/tmp/"]}],
		[_url_arg, _ubi_from, _argi("ARCHIVE_URL"), {"Cmd": "add", "Flags": [], "Value": ["${ARCHIVE_URL}", "/tmp/"]}],
		[_ubi_from, {"Cmd": "add", "Flags": [], "Value": ["${URL:-https://example.com/a.tgz}", "/tmp/"]}],
		[_ubi_from, _argi("PROTO=https"), {"Cmd": "add", "Flags": [], "Value": ["${PROTO}://example.com/a.tgz", "/tmp/"]}],
		[_ubi_from, _argi("REPO=git@github.com:x/y.git"), {"Cmd": "add", "Flags": [], "Value": ["${REPO}", "/src/"]}],
	] {
		count(_tag(deny, "[no_remote_add]")) == 1 with input as fixture
	}
}

# A source that starts with a variable this stage does not set (declared nowhere, an ARG with
# no default, a global ARG not redeclared, a later ARG), or whose literal start could still
# begin a URL (http${S}://...), may be remote: it needs --checksum or COPY (fail-closed).
test_remote_add_unset_variable_fails_closed if {
	every fixture in [
		[_ubi_from, {"Cmd": "add", "Flags": [], "Value": ["${ARCHIVE_URL}", "/tmp/"]}],
		[_ubi_from, _argi("ARCHIVE_URL"), {"Cmd": "add", "Flags": [], "Value": ["${ARCHIVE_URL}", "/tmp/"]}],
		[_url_arg, _ubi_from, {"Cmd": "add", "Flags": [], "Value": ["${ARCHIVE_URL}", "/tmp/"]}],
		[_ubi_from, {"Cmd": "add", "Flags": [], "Value": ["${ARCHIVE_URL}", "/tmp/"]}, _url_arg],
		[_ubi_from, _argi("S=s"), {"Cmd": "add", "Flags": [], "Value": ["http${S}://example.com/a.tgz", "/tmp/"]}],
	] {
		count(_tag(deny, "[no_remote_add]")) == 1 with input as fixture
	}
}

# A variable this stage does not set can come from the base image or a parent stage (every UBI
# image sets PATH; FROM a stage inherits its ENV), so ${N:+url} may be the URL, and ${N:-local}
# may be N's own value, which may be remote (fail-closed). BuildKit fetches both from a stage
# FROM one that sets ENV U to a URL.
test_remote_add_unset_variable_expands_both_ways if {
	parent := [
		{"Cmd": "from", "Value": ["registry.access.redhat.com/ubi9/ubi:9.8@sha256:abc", "AS", "a"]},
		{"Cmd": "env", "Value": ["U", "https://example.com/a.tgz", "="]},
		{"Cmd": "from", "Value": ["a", "AS", "b"]},
	]
	every fixture in [
		_add([], ["${PATH:+https://example.com/a.tgz}", "/tmp/"]),
		_add([], ["${PATH+https://example.com/a.tgz}", "/tmp/"]),
		_exec_add([], ["${PATH:+https://example.com/a.tgz}", "/tmp/"]),
		array.concat(parent, [{"Cmd": "add", "Flags": [], "Value": ["${U:-files/a.tgz}", "/tmp/"]}]),
		array.concat(parent, [{"Cmd": "add", "Flags": [], "Value": ["${U-files/a.tgz}", "/tmp/"]}]),
		array.concat(parent, [{"Cmd": "add", "Flags": [], "Value": ["${U:+https://example.com/a.tgz}", "/tmp/"]}]),
	] {
		count(_tag(deny, "[no_remote_add]")) == 1 with input as fixture
	}

	every fixture in [
		[_ubi_from, _argi("SRC=files/b.tgz"), {"Cmd": "add", "Flags": [], "Value": ["${SRC:-files/a.tgz}", "/tmp/"]}],
		[_ubi_from, _argi("SRC=x"), {"Cmd": "add", "Flags": [], "Value": ["${SRC:+files/a.tgz}", "/tmp/"]}],
		_add([], ["files/app-${V:-1.0}.tgz", "/tmp/"]),
		_add([], ["files/${V:+app}.tgz", "/tmp/"]),
	] {
		count(_tag(deny, "[no_remote_add]")) == 0 with input as fixture
	}
}

# A variable the stage sets to the empty string (ARG S=, ENV S=, S="", or a chain to one) is
# set and empty: BuildKit reads ${S:+w} and ${S-w} as "", and ${S+w} and ${S:-w} as w. Checked on
# BuildKit (Docker 29.9, buildx 0.39) with a local server: after ARG C=,
# --checksum=${C:+sha256:<digest>} and --checksum=${C-sha256:<digest>} fetch the file unchecked,
# ${C+...} and ${C:-...} check it; after ARG S=, ADD ${S:+files/}http://host/a.txt fetches the
# URL, and ${S:+http://host/}a.txt and ${S-http://host/}a.txt read the local file.
_add_after(decls, flags, src) := array.concat(array.concat([_ubi_from], decls), [{"Cmd": "add", "Flags": flags, "Value": [src, "/tmp/"]}])

_empty_s := [
	[_argi("S=")],
	[{"Cmd": "env", "Value": ["S", "", "="]}],
	[_argi("S=\"\"")],
	[_argi("E="), _argi("S=${E}")],
]

test_remote_add_empty_value_expansions if {
	every decls in _empty_s {
		every fixture in [
			_add_after(decls, [concat("", ["--checksum=${S:+", _digest, "}"])], "https://example.com/a.tgz"),
			_add_after(decls, [concat("", ["--checksum=${S-", _digest, "}"])], "https://example.com/a.tgz"),
			_add_after(decls, [], "${S:+files/}https://example.com/a.tgz"),
			_add_after(decls, [], "${S:-https://example.com/a.tgz}"),
			_add_after(decls, [], "${S+https://example.com/a.tgz}"),
		] {
			count(_tag(deny, "[no_remote_add]")) == 1 with input as fixture
		}
	}

	_tag(deny, "[no_remote_add]") == {"[no_remote_add] ADD ${S:+files/}https://example.com/a.tgz (https://example.com/a.tgz) has no --checksum; add --checksum=sha256:<digest>, or download with curl and verify with sha256sum -c (supply-chain integrity)"} with input as _add_after([_argi("S=")], [], "${S:+files/}https://example.com/a.tgz")
}

test_remote_add_empty_value_local_or_pinned if {
	every decls in _empty_s {
		every fixture in [
			_add_after(decls, [concat("", ["--checksum=${S:-", _digest, "}"])], "https://example.com/a.tgz"),
			_add_after(decls, [concat("", ["--checksum=${S+", _digest, "}"])], "https://example.com/a.tgz"),
			_add_after(decls, [], "${S:+https://example.com/}files/a.tgz"),
			_add_after(decls, [], "${S-https://example.com/}files/a.tgz"),
		] {
			count(_tag(deny, "[no_remote_add]")) == 0 with input as fixture
		}
	}
}

# A variable that can be empty or not gives both readings (fail-closed); one that cannot be
# empty gives only its own.
test_remote_add_empty_or_nonempty_value_expansions if {
	every decls in [[_argi("S="), _argi("S=x")], [_argi("S=${PATH:+x}")]] {
		every fixture in [
			_add_after(decls, [concat("", ["--checksum=${S:+", _digest, "}"])], "https://example.com/a.tgz"),
			_add_after(decls, [concat("", ["--checksum=${S:-", _digest, "}"])], "https://example.com/a.tgz"),
			_add_after(decls, [], "${S:+https://example.com/}files/a.tgz"),
			_add_after(decls, [], "${S:+files/}https://example.com/a.tgz"),
		] {
			count(_tag(deny, "[no_remote_add]")) == 1 with input as fixture
		}
	}

	every fixture in [
		_add_after([_argi("S=x")], [concat("", ["--checksum=${S:+", _digest, "}"])], "https://example.com/a.tgz"),
		_add_after([_argi(concat("=", ["S", _digest]))], [concat("", ["--checksum=${S-", substring(_digest, 0, 10), "}"])], "https://example.com/a.tgz"),
		_add_after([_argi("E=x"), _argi("S=${E}")], [], "${S:+files/}https://example.com/a.tgz"),
	] {
		count(_tag(deny, "[no_remote_add]")) == 0 with input as fixture
	}
}

# A reference nested in another is left as written (fail-closed), not cut at the inner "}". A
# "$" in single quotes or after an escape character is text to BuildKit, so the value is not
# empty. BuildKit fetched http://127.0.0.1:<port>/a.txt for ADD ${S:+${X}}http://... and
# ADD ${S-${X}}http://... after ARG S=, and for ADD ${L:+http://...}a.txt after ARG N= and
# ENV L='$N'.
test_remote_add_nested_reference_fails_closed if {
	every fixture in [
		_add_after([_argi("S=")], [], "${S:+${X}}https://example.com/a.tgz"),
		_add_after([_argi("S=")], [], "${S-${X}}https://example.com/a.tgz"),
		_add_after([_argi("S=")], [concat("", ["--checksum=${S:+${D:-", _digest, "}}"])], "https://example.com/a.tgz"),
		_add_after([_argi("E="), _argi("S=${E:+${X}}")], [], "${S}https://example.com/a.tgz"),
	] {
		count(_tag(deny, "[no_remote_add]")) == 1 with input as fixture
	}
}

test_remote_add_literal_dollar_value_is_not_empty if {
	every fixture in [
		_add_after([_argi("N="), {"Cmd": "env", "Value": ["L", "'$N'", "="]}], [], "${L:+https://example.com/}a.tgz"),
		_add_after([_argi("N="), _argi("L='${N}'")], [], "${L:+https://example.com/}a.tgz"),
		_add_after([_argi("N="), _argi("L=\\$N")], [], "${L:+https://example.com/}a.tgz"),
		_add_after([_argi("N="), _argi("L='$N'")], [concat("", ["--checksum=${L:-", _digest, "}"])], "https://example.com/a.tgz"),
	] {
		count(_tag(deny, "[no_remote_add]")) == 1 with input as fixture
	}
}

test_allows_local_or_pinned_variable_add if {
	every fixture in [
		[_ubi_from, _argi("SRC=files/a.tgz"), {"Cmd": "add", "Flags": [], "Value": ["${SRC}", "/tmp/"]}],
		[_ubi_from, _argi("DIR=files"), {"Cmd": "add", "Flags": [], "Value": ["${DIR}/a.tgz", "/tmp/"]}],
		[_ubi_from, {"Cmd": "add", "Flags": [], "Value": ["files/${VERSION}.tgz", "/tmp/"]}],
		[_ubi_from, {"Cmd": "add", "Flags": [], "Value": ["app-${VERSION}.tgz", "/opt/"]}],
		[_ubi_from, _url_arg, {"Cmd": "add", "Flags": [_checksum], "Value": ["${ARCHIVE_URL}", "/tmp/"]}],
		[_ubi_from, {"Cmd": "add", "Flags": [_checksum], "Value": ["${UNSET_URL}", "/tmp/"]}],
		[_ubi_from, _url_arg, {"Cmd": "copy", "Flags": [], "Value": ["${ARCHIVE_URL}", "/tmp/"]}],
	] {
		count(_tag(deny, "[no_remote_add]")) == 0 with input as fixture
	}
}

test_remote_add_variable_messages if {
	_tag(deny, "[no_remote_add]") == {"[no_remote_add] ADD ${ARCHIVE_URL} (https://example.com/a.tgz) has no --checksum; add --checksum=sha256:<digest>, or download with curl and verify with sha256sum -c (supply-chain integrity)"} with input as [_ubi_from, _url_arg, {"Cmd": "add", "Flags": [], "Value": ["${ARCHIVE_URL}", "/tmp/"]}]
	_tag(deny, "[no_remote_add]") == {"[no_remote_add] ADD ${ARCHIVE_URL} has no --checksum, and its variables do not resolve in this stage, so it may be a remote URL; give them local defaults, add --checksum=sha256:<digest>, or COPY the file (supply-chain integrity)"} with input as [_ubi_from, {"Cmd": "add", "Flags": [], "Value": ["${ARCHIVE_URL}", "/tmp/"]}]
}

test_remote_add_message if {
	_tag(deny, "[no_remote_add]") == {"[no_remote_add] ADD https://example.com/a.tgz has no --checksum; add --checksum=sha256:<digest>, or download with curl and verify with sha256sum -c (supply-chain integrity)"} with input as [
		_ubi_from,
		{"Cmd": "add", "Flags": [], "Value": ["https://example.com/a.tgz", "/tmp/"]},
	]
}

# --- ONBUILD triggers ------------------------------------------------------------------

_onbuild(sub, value) := [_ubi_from, {"Cmd": "onbuild", "SubCmd": sub, "Flags": [], "Value": value}]

# A trigger runs in every build FROM the image, so ENV, ARG and ADD triggers are read like
# their plain forms (ONBUILD RUN is covered above).
test_onbuild_triggers_are_inspected if {
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _onbuild("ENV", ["GIT_SSL_NO_VERIFY", "1", "="])
	count(_tag(deny, "[no_tls_bypass]")) == 1 with input as _onbuild("ARG", ["PIP_TRUSTED_HOST=pypi.org"])
	_tag(deny, "[no_plaintext_http]") == {"[no_plaintext_http] ONBUILD ENV uses plaintext http://mirror.example.com/x; use https:// (DES: encryption in transit)"} with input as _onbuild("ENV", ["MIRROR", "http://mirror.example.com/x", "="])
	count(_tag(deny, "[no_plaintext_http]")) == 1 with input as _onbuild("ADD", ["http://example.com/a.tgz", "/tmp/"])

	# The *_proxy exemption applies to trigger pairs too.
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _onbuild("ENV", ["https_proxy", "http://proxy.corp:3128", "="])
	count(_tag(deny, "[no_plaintext_http]")) == 0 with input as _onbuild("ARG", ["HTTP_PROXY=http://proxy.corp:3128"])
}

# The dockerfile parser drops a trigger's flags (Flags is always empty), so a --checksum on
# ONBUILD ADD cannot be seen: a remote ONBUILD ADD is denied whatever it says (fail-closed).
test_onbuild_remote_add_is_denied if {
	_tag(deny, "[no_remote_add]") == {"[no_remote_add] ONBUILD ADD https://example.com/a.tgz has no --checksum the policy can see (the parser drops ONBUILD flags); download with curl and verify with sha256sum -c in an ONBUILD RUN (supply-chain integrity)"} with input as _onbuild("ADD", ["https://example.com/a.tgz", "/tmp/"])
	count(_tag(deny, "[no_remote_add]")) == 0 with input as _onbuild("ADD", ["files/a.tgz", "/tmp/"])
	count(_tag(deny, "[no_remote_add]")) == 0 with input as _onbuild("COPY", ["https://example.com/a.tgz", "/tmp/"])
}

_onbuild_add(src) := {"Cmd": "onbuild", "SubCmd": "ADD", "Flags": [], "Value": [src, "/tmp/"]}

# A trigger runs in the child build, right after its FROM: this file's ARGs do not exist there,
# and the ENV is the parent image's final one, not the one in scope at the ONBUILD line. So a
# reference in an ONBUILD ADD source takes no value from this file and is read both ways, as for
# a variable the file does not set (fail-closed). After ARG S=x, a child built FROM the image
# fetches ONBUILD ADD ${S:-https://...} (Docker 29.9, buildx 0.39).
test_onbuild_add_reads_references_without_file_values if {
	every fixture in [
		[_ubi_from, _argi("S=x"), _onbuild_add("${S:-https://example.com/a.tgz}")],
		[_ubi_from, _argi("S=x"), _onbuild_add("${S-https://example.com/a.tgz}")],
		[_ubi_from, _argi("S="), _onbuild_add("${S-https://example.com/a.tgz}")],
		[_ubi_from, {"Cmd": "env", "Value": ["S", "x", "="]}, _onbuild_add("${S:-https://example.com/a.tgz}"), {"Cmd": "env", "Value": ["S", "", "="]}],
		[_ubi_from, _argi("S=x"), _onbuild_add("${S:+files/}https://example.com/a.tgz")],
		[_ubi_from, _argi("S="), _onbuild_add("${S:+https://example.com/}a.tgz")],
		[_ubi_from, _argi("S=files/a.tgz"), _onbuild_add("${S}")],
		[_ubi_from, {"Cmd": "env", "Value": ["S", "files/a.tgz", "="]}, _onbuild_add("$S")],
	] {
		count(_tag(deny, "[no_remote_add]")) == 1 with input as fixture
	}

	# The same steps as plain ADDs still read the stage's values.
	count(_tag(deny, "[no_remote_add]")) == 0 with input as [_ubi_from, _argi("S=x"), {"Cmd": "add", "Flags": [], "Value": ["${S:-https://example.com/a.tgz}", "/tmp/"]}]
	count(_tag(deny, "[no_remote_add]")) == 0 with input as [_ubi_from, _argi("S="), {"Cmd": "add", "Flags": [], "Value": ["${S:+https://example.com/}a.tgz", "/tmp/"]}]

	# A local source with a variable later in it is still local.
	count(_tag(deny, "[no_remote_add]")) == 0 with input as [_ubi_from, _argi("V=1"), _onbuild_add("files/app-${V}.tgz")]
}

test_onbuild_add_unresolved_message if {
	_tag(deny, "[no_remote_add]") == {"[no_remote_add] ONBUILD ADD ${S} has no --checksum the policy can see, and a trigger's variables take their values in the child build, not from this file, so it may be a remote URL; write the source out in the trigger, download with curl and verify with sha256sum -c in an ONBUILD RUN, or COPY the file (supply-chain integrity)"} with input as [_ubi_from, _argi("S=files/a.tgz"), _onbuild_add("${S}")]
	_tag(deny, "[no_remote_add]") == {"[no_remote_add] ONBUILD ADD ${S:-https://example.com/a.tgz} (https://example.com/a.tgz) has no --checksum the policy can see (the parser drops ONBUILD flags); download with curl and verify with sha256sum -c in an ONBUILD RUN (supply-chain integrity)"} with input as [_ubi_from, _argi("S=x"), _onbuild_add("${S:-https://example.com/a.tgz}")]
}

# --- waivers ---------------------------------------------------------------------------

# Every transport rule honours policy_waivers (none are registered today).
test_transport_rules_are_waivable if {
	fixture := [
		_ubi_from,
		{"Cmd": "label", "Value": ["org.opencontainers.image.title", "\"x-ubi9\"", "="]},
		{"Cmd": "run", "Value": ["dnf install -y --nogpgcheck foo && curl -k http://example.com/a"]},
		{"Cmd": "add", "Flags": [], "Value": ["https://example.com/a.tgz", "/tmp/"]},
	]
	every rule in ["no_tls_bypass", "no_signature_bypass", "no_plaintext_http", "no_remote_add"] {
		count(_tag(deny, sprintf("[%s]", [rule]))) == 1 with input as fixture
		count(_tag(deny, sprintf("[%s]", [rule]))) == 0 with input as fixture
			with policy_waivers as {rule: {"x-ubi9": "#1"}}
	}
}
