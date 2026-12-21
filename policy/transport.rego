package main

import data.helpers

# Transport and integrity rules (docs/is18-controls.md):
#
#   [no_tls_bypass]        DES "Encryption in transit" (ISM-0469, ISM-1552): no build step
#                          may turn off TLS certificate or host verification.
#   [no_signature_bypass]  package signature and digest checks stay on.
#   [no_plaintext_http]    fetches use https://, not http://.
#   [no_remote_add]        a remote ADD carries --checksum.
#
# They apply to EVERY stage: a builder stage that fetches over an unverified channel
# poisons the final image just as surely. ONBUILD triggers count as well, as they run in
# every build FROM the image (helpers.build_steps). Inspected text, one entry each: every RUN
# command, every ENV pair as "NAME=value", every ARG as "NAME[=default]", and every ADD source,
# plain or ONBUILD. An exec-form (JSON) RUN is rewritten as the shell command line that passes
# the same arguments, each quoted where it needs to be, so argument boundaries survive: in
# ["curl", "-H", "X-Flag: -k", "https://x"] the -k belongs to the header. HEALTHCHECK, CMD and
# ENTRYPOINT are runtime, not build-time fetches, and are not inspected. Limitation: the
# rules read Containerfile text only. Heredoc RUN bodies (the parser drops them) and scripts
# COPY'd into the build are not seen.

_fetch_text contains [label, _run_text(instr)] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "run"
}

# The parser marks the exec form with "JSON": true and keeps its arguments as an array.
_is_exec(instr) if instr.JSON == true

_run_text(instr) := concat(" ", [_shell_quote(a) | some a in instr.Value]) if _is_exec(instr)

_run_text(instr) := concat(" ", instr.Value) if not _is_exec(instr)

# A word as a shell would need it written to pass it unchanged: bare if it holds only
# characters no shell treats specially (Python's shlex.quote set), else single-quoted with
# each ' written as '\''.
_shell_quote(w) := w if regex.match(`^[A-Za-z0-9_@%+=:,./-]+$`, w)

_shell_quote(w) := concat("", ["'", replace(w, "'", `'\''`), "'"]) if not regex.match(`^[A-Za-z0-9_@%+=:,./-]+$`, w)

# ENV values arrive as [name, value, sep] triples (sep "=" or "" for the legacy form).
_fetch_text contains [label, sprintf("%s=%s", [name, instr.Value[j + 1]])] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "env"
	some j, name in instr.Value
	j % 3 == 0
}

_fetch_text contains [label, v] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "arg"
	some v in instr.Value
}

_fetch_text contains [label, src] if {
	some [label, _, src] in _add_sources
}

# ADD sources: every argument but the last (the destination), as [label, instruction, source].
_add_sources contains [label, instr, src] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "add"
	some src in array.slice(instr.Value, 0, count(instr.Value) - 1)
}

# The part of the text that matched, for the message, without the leading separator the
# pattern anchors on (whitespace, ; & | ( . / a quote or backtick, or a literal \n inside a
# printf string).
_matched(pattern, text) := trim_space(regex.replace(regex.find_n(pattern, text, 1)[0], `^(?:[\s;&|(./'"\x60]|\\n)+`, ""))

# Short curl options that take no argument. In a cluster such as -fsSLk, a "k" is the
# insecure flag only if every letter before it is one of these; after an argument-taking
# option (-o, -H, ...) the rest of the cluster is that option's value (-okubectl).
_curl_noarg_short := `0-9aBfgGhiIjJlLMnNOpqRsSvVZ#:`

# curl as a command word: at the start, after a separator, a path (/usr/bin/curl), a quote
# (sh -c 'curl ...') or a backtick (\x60 is a backtick; rego raw strings cannot hold one). Its
# arguments run to the next unquoted ; & | newline or backtick: quoted strings and backslash
# escapes are stepped over whole, so a ; inside -H 'Accept: a;q=1' does not end the scan and
# a -k inside -H 'X-Flag: -k' is not an option.
_curl_command := `(?:^|[\s;&|(/'"\x60])curl\s(?:(?:[^;&|\n'"\x60\\]|\\.|'[^']*'|"(?:[^"\\]|\\.)*")*\s)?`

_tls_bypass_patterns := {
	"curl -k": sprintf(`%s-[%s]*k`, [_curl_command, _curl_noarg_short]),
	"--insecure": `(?:^|\s)--(?:proxy-|doh-)?insecure(?:=(?:true|1)\b|\s|$)`,
	"wget certificate check off": `--no-check-certificate|(?i)check_certificate\s*=\s*off\b`,
	"pip/uv trusted or insecure host": `(?i)trusted[-_]host|UV_INSECURE_HOST|allow[-_]insecure[-_]host`,
	"sslverify off": `(?i)(?:^|[^A-Za-z0-9_]|\\n)sslverify\s*=\s*["']?(?:0|false|no|off)\b`,
	"git TLS verification off": `(?i)GIT_SSL_NO_VERIFY|http\.(?:[^\s=]+\.)?sslverify\s+["']?(?:0|false|no|off)\b`,
	"NODE_TLS_REJECT_UNAUTHORIZED=0": `NODE_TLS_REJECT_UNAUTHORIZED\s*=\s*["']?0\b`,
	"npm/yarn strict-ssl off": `(?i)strict[-_]?ssl(?:\s*=\s*|\s+)["']?(?:false|0)\b|--no-strict-ssl\b`,
	"PYTHONHTTPSVERIFY=0": `PYTHONHTTPSVERIFY\s*=\s*["']?0\b`,
	"conda ssl_verify off": `(?i)ssl_verify(?:\s*[=:]\s*|\s+)["']?(?:false|0|no)\b`,
	"pixi tls-no-verify": `(?i)tls[-_]no[-_]verify`,
	"aws --no-verify-ssl": `--no-verify-ssl\b`,
	"kubectl/helm --insecure-skip-tls-verify": `--insecure-skip-tls-verify(?:=(?:true|1))?(?:\s|$)`,
	"podman/skopeo/buildah tls-verify off": `--(?:src-|dest-)?tls-verify(?:=|\s+)(?:false|0)\b`,
	"ssh StrictHostKeyChecking=no": `(?i)StrictHostKeyChecking(?:\s*=\s*|\s+)["']?no\b`,
}

_sig_bypass_patterns := {
	"dnf/yum --nogpgcheck": `--no-?gpgchecks?\b`,
	"gpgcheck=0": `(?i)(?:^|[^A-Za-z0-9_]|\\n)gpgcheck\s*=\s*["']?(?:0|false|no|off)\b`,
	"rpm --nosignature/--nodigest": `--no(?:signature|digest)\b`,
	"apt unauthenticated": `--allow-unauthenticated|--allow-insecure-repositories|\[trusted=yes\]`,
	"apk --allow-untrusted": `--allow-untrusted\b`,
}

deny contains msg if {
	some [cmd, text] in _fetch_text
	some name, pattern in _tls_bypass_patterns
	regex.match(pattern, text)
	not waived("no_tls_bypass")
	msg := sprintf("[no_tls_bypass] %s `%s` turns off TLS or host verification (%s); trust the CA instead (DES: encryption in transit)", [cmd, _matched(pattern, text), name])
}

deny contains msg if {
	some [cmd, text] in _fetch_text
	some name, pattern in _sig_bypass_patterns
	regex.match(pattern, text)
	not waived("no_signature_bypass")
	msg := sprintf("[no_signature_bypass] %s `%s` skips package signature or digest checks (%s); import the signing key instead (supply-chain integrity)", [cmd, _matched(pattern, text), name])
}

# Plaintext http:// URLs. Exempt: loopback hosts, and the values of *_proxy variables (an
# HTTP proxy URL is http:// by design; the traffic tunnelled through it is still TLS). Only
# the proxy value is exempt: an ENV or ARG pair named *_proxy is skipped whole, and in other
# text each NAME_proxy=value assignment (bare, quoted, after `export` or `env`) is cut out
# before the URLs are read, so `http_proxy=http://p:3128 curl http://x` still reports http://x.
_loopback := `(?i)^http://(?:localhost|127(?:\.[0-9]{1,3}){3}|0\.0\.0\.0|\[::1\])(?:[:/]|$)`

_http_url := "(?i)http://[^\\s\"'`\\\\|;&()<>]+"

_proxy_pair := `(?i)^[A-Za-z0-9_]*_proxy=`

# An unquoted value ends where the URL pattern above would end.
_proxy_assignment := "(?i)\\b[A-Za-z0-9_]*_proxy=(?:\"[^\"]*\"|'[^']*'|[^\\s\"'`\\\\|;&()<>]+)"

_plain_http_urls contains [cmd, url] if {
	some [cmd, text] in _fetch_text
	not _is_proxy_pair(cmd, text)
	some url in regex.find_n(_http_url, regex.replace(text, _proxy_assignment, ""), -1)
	not regex.match(_loopback, url)
}

_is_proxy_pair(cmd, text) if {
	cmd in {"ENV", "ARG", "ONBUILD ENV", "ONBUILD ARG"}
	regex.match(_proxy_pair, text)
}

deny contains msg if {
	some [cmd, url] in _plain_http_urls
	not waived("no_plaintext_http")
	msg := sprintf("[no_plaintext_http] %s uses plaintext %s; use https:// (DES: encryption in transit)", [cmd, url])
}

# A remote ADD bypasses the repo's download idiom (curl + sha256sum -c) unless it pins the
# content with --checksum. The parser drops ONBUILD flags, so a remote ONBUILD ADD never shows
# a --checksum and is always denied (fail-closed).
deny contains msg if {
	some [label, instr, src] in _add_sources
	regex.match(`(?i)^(?:https?://|git://|git@|ssh://)`, src)
	not _has_checksum(instr)
	not waived("no_remote_add")
	msg := sprintf("[no_remote_add] %s %s %s (supply-chain integrity)", [label, src, _remote_add_fix(label)])
}

_remote_add_fix("ADD") := "has no --checksum; add --checksum=sha256:<digest>, or download with curl and verify with sha256sum -c"

_remote_add_fix("ONBUILD ADD") := "has no --checksum the policy can see (the parser drops ONBUILD flags); download with curl and verify with sha256sum -c in an ONBUILD RUN"

_has_checksum(instr) if {
	some f in instr.Flags
	startswith(f, "--checksum=")
}
