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
# every build FROM the image (helpers.build_steps). HEALTHCHECK, CMD and ENTRYPOINT are
# runtime, not build-time fetches, and are not inspected.
#
# Fetch items, one each: every RUN command, every ENV pair as "NAME=value", every ARG as
# "NAME[=default]", and every ADD source, plain or ONBUILD. A RUN is read in several views, so
# that a rule sees the words the shell hands the command, not only the text as written:
#
#   - the text as written (shell form only);
#   - the command line rebuilt word by word: each word's quotes and backslash escapes removed
#     as bash, UBI's /bin/sh, removes them (_run_word: '...', "...", \x, and bash's $'...'
#     with its escapes decoded and $"..."), then re-quoted only where it holds a space or
#     other shell character, with each run of operator characters (; & | ( ) < > backtick)
#     standing alone between spaces. curl '-k' reads as curl -k, while -H 'X-Flag: -k' stays
#     one quoted word. An exec-form (JSON) RUN is already a list of words: it is rebuilt the same way, so
#     its argument boundaries survive (in ["curl", "-H", "X-Flag: -k", "https://x"] the -k
#     belongs to the header);
#   - each word that holds a command line of its own (sh -c "curl '-k' ...", "$(...)"),
#     rebuilt the same way, one level deep.
#
# These are word-level views of a shell command, not a shell: an option-shaped VALUE
# (curl -d -k) counts as the option; variables, brace expansion and command output are not
# expanded (curl -${X}k, curl -{k,s}, curl `echo -k`); $CURL -k, aliases, abbreviated long
# options (curl --insec) and a .curlrc are not seen. Heredoc RUN bodies (the parser drops
# them) and scripts COPY'd into the build are not seen either.

# [label, key, views, url_groups]: key keeps items apart; views, in the order a message prefers
# them, are what the bypass patterns read; url_groups are what the http:// URLs are read from,
# each word as the tool receives it (quotes and escapes removed), so a quote or backslash cannot
# cut a URL short of its real host. A group is one word's readings, each a list of texts, in
# the order a message prefers them: the URLs of the first reading that has a plaintext one are
# reported, so one word read two ways gives one finding, not two.
_fetch_items contains [label, [instr, 0], _run_views(instr), _run_url_groups(instr)] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "run"
}

# ENV values arrive as [name, value, sep] triples (sep "=" or "" for the legacy form). An ENV
# value or ARG default is a shell word to BuildKit, so it is read with its quotes removed
# (ENV CURL_FLAGS="--insecure" holds --insecure), with either escape character
# (helpers.shell_words: ENV CURL_FLAGS=--in`secure under "# escape=`"), and, last, as written.
_fetch_items contains [label, [instr, j], array.concat(words, [text]), [[[w] | some w in words]]] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "env"
	some j, name in instr.Value
	j % 3 == 0
	value := instr.Value[j + 1]
	words := [sprintf("%s=%s", [name, w]) | some w in helpers.shell_words(value)]
	text := sprintf("%s=%s", [name, value])
}

_fetch_items contains [label, [instr, v], array.concat(helpers.shell_words(v), [v]), [[[w] | some w in helpers.shell_words(v)]]] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "arg"
	some v in instr.Value
}

_fetch_items contains [label, [instr, k], words, [[[w] | some w in words]]] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "add"
	some k, src in array.slice(instr.Value, 0, count(instr.Value) - 1)
	words := helpers.shell_words(src)
}

# ADD sources: every argument but the last (the destination), as [label, instruction, index,
# source]. A source is a shell word in both forms: BuildKit removes its quotes and escapes (and
# expands its variables, below) before it decides whether it is a URL, in a shell-form ADD
# "https://..." and in an exec-form ADD ["'https://...'", "/tmp/"] alike. The parser has already
# taken the JSON string apart, so an exec-form source is the JSON value, then a shell word, read
# with either escape character (helpers.shell_words).
_add_sources contains [label, instr, i, w] if {
	some [i, kind, label, instr] in helpers.build_steps_at
	kind == "add"
	some src in array.slice(instr.Value, 0, count(instr.Value) - 1)
	some w in helpers.shell_words(src)
}

# The parser marks the exec form with "JSON": true and keeps its arguments as an array.
_is_exec(instr) if instr.JSON == true

_run_views(instr) := array.concat([_quote_words(instr.Value)], _nested(instr.Value)) if _is_exec(instr)

_run_views(instr) := array.concat([text, _canonical(text)], _nested(words)) if {
	not _is_exec(instr)
	text := concat(" ", instr.Value)
	words := [_run_word(t) | some t in _shell_tokens(text); not _is_operator(t)]
}

_run_url_groups(instr) := _url_groups(instr.Value) if _is_exec(instr)

_run_url_groups(instr) := _url_groups([_run_word(t) | some t in _shell_tokens(concat(" ", instr.Value)); not _is_operator(t)]) if not _is_exec(instr)

# Each word as the command receives it, or, for a word that holds a command line of its own
# (sh -c "...", "$(...)"), the words of that line, dequoted the same way, one level deep. A
# deeper line stays one word: a quote or backslash left in it stays in the URL, which then
# fails the loopback test below (fail-closed).
_url_groups(words) := [[_word_leaves(w)] | some w in words]

_word_leaves(w) := [_run_word(t) | some t in _shell_tokens(w); not _is_operator(t)] if regex.match(`[\s;&|\x60]`, w)

_word_leaves(w) := [w] if not regex.match(`[\s;&|\x60]`, w)

# Shell words (a quoted string, bash's $'...' included, or a backslash escape stays inside its
# word) and runs of operator characters. A stray quote that never closes is skipped.
_shell_tokens(text) := regex.find_n(`(?:\$'(?:[^'\\]|\\.)*'|[^\s'"\\;&|()<>\x60]|\\.|'[^']*'|"(?:[^"\\]|\\.)*")+|[;&|()<>\x60]+`, text, -1)

_is_operator(t) if regex.match(`^[;&|()<>\x60]+$`, t)

_canonical_token(t) := t if _is_operator(t)

_canonical_token(t) := _shell_quote(_run_word(t)) if not _is_operator(t)

_canonical(text) := concat(" ", [_canonical_token(t) | some t in _shell_tokens(text)])

# A RUN word with its quoting removed as bash, UBI's /bin/sh, removes it: '...', "..." (where a
# backslash escapes only $ ` " \ and a newline), a backslash escape, and bash's own $'...'
# (ANSI-C, escapes decoded) and $"..." (locale) quotes, which it reads even in POSIX mode.
# BuildKit's lexer for USER and ADD does not know the $ forms, so this is RUN's alone
# (helpers.shell_word is the BuildKit one). A stray quote or backslash is kept as written.
_run_word(t) := concat("", [_unquote(p) | some p in regex.find_n(`\$'(?:[^'\\]|\\.)*'|\$?"(?:[^"\\]|\\.)*"|'[^']*'|\\(?s:.)|[^'"\\$]+|\$|['"\\]`, t, -1)])

_unquote(p) := _ansi_c(substring(p, 2, count(p) - 3)) if startswith(p, "$'")
else := _in_double_quotes(substring(p, 2, count(p) - 3)) if startswith(p, "$\"")
else := _in_double_quotes(substring(p, 1, count(p) - 2)) if {
	startswith(p, "\"")
	count(p) > 1
} else := substring(p, 1, count(p) - 2) if {
	startswith(p, "'")
	count(p) > 1
} else := substring(p, 1, 1) if {
	startswith(p, "\\")
	count(p) == 2
} else := p

_in_double_quotes(s) := regex.replace(s, "\\\\([$`\"\\\\\n])", "${1}")

# $'...' escapes: \xHH, \uHHHH, \UHHHHHHHH and \NNN (octal) as the ASCII character they name,
# the C escapes, and \\ \' \" \?. A code above ASCII becomes "?", which no option holds; NUL
# ends nothing here (bash cuts the string there) and is dropped. Anything else is kept.
_ansi_c(s) := concat("", [_ansi_c_part(p) | some p in regex.find_n(`\\(?:x[0-9A-Fa-f]{1,2}|u[0-9A-Fa-f]{1,4}|U[0-9A-Fa-f]{1,8}|[0-7]{1,3}|c(?s:.)|(?s:.))|[^\\]+|\\`, s, -1)])

_ansi_c_part(p) := p if not startswith(p, "\\")

_ansi_c_part(p) := _code_char(_hex_value(substring(p, 2, -1))) if regex.match(`^\\[xuU][0-9A-Fa-f]`, p)

_ansi_c_part(p) := _code_char(_octal_value(substring(p, 1, -1))) if regex.match(`^\\[0-7]`, p)

_ansi_c_part(p) := "\u0001" if regex.match(`^\\c`, p)

_ansi_c_part(p) := _c_escapes[substring(p, 1, 1)] if {
	count(p) == 2
	_c_escapes[substring(p, 1, 1)]
}

_ansi_c_part(p) := p if {
	regex.match(`^\\(?s:[^0-7c])$`, p)
	not _c_escapes[substring(p, 1, 1)]
}

_ansi_c_part("\\") := "\\"

_c_escapes := {
	"a": "\u0007", "b": "\b", "e": "\u001b", "E": "\u001b", "f": "\f", "n": "\n", "r": "\r",
	"t": "\t", "v": "\u000b", "\\": "\\", "'": "'", "\"": "\"", "?": "?",
}

# Hex digits as a number, with no hex parser: each digit's place value.
_hex_value(d) := sum([bits.lsh(indexof("0123456789abcdef", lower(substring(d, k, 1))), 4 * ((count(d) - 1) - k)) | some k in numbers.range(0, count(d) - 1)])

_octal_value(d) := sum([bits.lsh(to_number(substring(d, k, 1)), 3 * ((count(d) - 1) - k)) | some k in numbers.range(0, count(d) - 1)])

_code_char(0) := ""

_code_char(n) := hex.decode(sprintf("%02x", [n])) if {
	n > 0
	n < 128
}

_code_char(n) := "?" if n >= 128

_quote_words(words) := concat(" ", [_shell_quote(w) | some w in words])

# Words holding a command line of their own, rebuilt: any word with a space, ; & | or backtick.
_nested(words) := sort({_canonical(w) | some w in words; regex.match(`[\s;&|\x60]`, w)})

# A word as a shell would need it written to pass it unchanged: bare if it holds only
# characters no shell treats specially (Python's shlex.quote set), else single-quoted with
# each ' written as '\''.
_shell_quote(w) := w if regex.match(`^[A-Za-z0-9_@%+=:,./-]+$`, w)

_shell_quote(w) := concat("", ["'", replace(w, "'", `'\''`), "'"]) if not regex.match(`^[A-Za-z0-9_@%+=:,./-]+$`, w)

# The first match of pattern across views (views in order, matches in order), for the message,
# without the leading separator the pattern anchors on (whitespace, ; & | ( . / = a quote or
# backtick, or a literal \n inside a printf string) or the delimiter a flag pattern ends on.
_first_hit(name, pattern, views) := hits[0] if {
	hits := [_excerpt(m) | some v in views; some m in regex.find_n(pattern, v, -1); not _off_value(name, m)]
	count(hits) > 0
}

_excerpt(m) := trim_space(regex.replace(regex.replace(m, `^(?:[\s;&|(./='"\x60]|\\n)+`, ""), `[\s;&|)<>'"\x60$]+$`, ""))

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

# A flag starts after whitespace, a shell operator, = (FLAGS=--insecure), a quote or a backtick,
# and ends at whitespace, a shell operator or redirection, a closing quote or backtick, a "$"
# (an expansion that may come out empty: --insecure${EMPTY}, --insecure$(true)), or the end of
# the text: `--insecure; true` and `sh -c '... --insecure'` end the flag as a space does. No
# option name goes on with a "$", so the last is fail-closed at no cost.
_flag_start := `(?:^|[\s;&|(=\x60'"])`

_flag_end := `(?:[\s;&|)<>\x60'"$]|$)`

_tls_bypass_patterns := {
	"curl -k": sprintf(`%s-[%s]*k`, [_curl_command, _curl_noarg_short]),
	"--insecure": sprintf(`%s--(?:proxy-|doh-)?insecure(?:=(?i:true|t|1))?%s`, [_flag_start, _flag_end]),
	"wget certificate check off": `--no-check-certificate|(?i)check_certificate\s*=\s*off\b`,
	"pip/uv trusted or insecure host": _trusted_host_pattern,
	"sslverify off": `(?i)(?:^|[^A-Za-z0-9_]|\\n)sslverify\s*=\s*["']?(?:0|false|no|off)\b`,
	"git TLS verification off": _git_no_verify_pattern,
	"NODE_TLS_REJECT_UNAUTHORIZED=0": `NODE_TLS_REJECT_UNAUTHORIZED\s*=\s*["']?0\b`,
	"npm/yarn strict-ssl off": `(?i)strict[-_]?ssl(?:\s*=\s*|\s+)["']?(?:false|0)\b|--no-strict-ssl\b`,
	"PYTHONHTTPSVERIFY=0": `PYTHONHTTPSVERIFY\s*=\s*["']?0\b`,
	"conda ssl_verify off": `(?i)ssl_verify(?:\s*[=:]\s*|\s+)["']?(?:false|0|no)\b`,
	"pixi tls-no-verify": _pixi_no_verify_pattern,
	"aws --no-verify-ssl": `--no-verify-ssl\b`,
	"kubectl/helm --insecure-skip-tls-verify": sprintf(`--(?:kube-)?insecure-skip-tls-verify(?:=(?i:true|t|1))?%s`, [_flag_end]),
	"podman/skopeo/buildah tls-verify off": `--(?:src-|dest-)?tls-verify(?:=|\s+)(?:false|0)\b`,
	"ssh StrictHostKeyChecking=no": `(?i)StrictHostKeyChecking(?:\s*=\s*|\s+)["']?no\b`,
}

# Settings that are only a bypass when they are switched ON. Matching the bare name would also
# deny the commands that remove or read one (pip config unset global.trusted-host 2>/dev/null,
# unset GIT_SSL_NO_VERIFY, grep trusted-host /etc/pip.conf), so these patterns match the forms
# that set a value:
#
#   - an option with or without a value (--trusted-host <h>, --trusted-host=<h>);
#   - a config file line, the key then = (or, in pip.conf, which configparser reads, also :)
#     then a value, maybe on the next line (trusted-host = <h>, trusted-host: <h>,
#     allow-insecure-host = ["<h>"] in uv.toml, tls-no-verify = true in pixi's config.toml);
#   - a `set` command, the key then a value after whitespace (pip config [--user] set
#     global.trusted-host <h>, pixi config set [--global] tls-no-verify true);
#   - an assignment of a non-empty value to the environment variable (PIP_TRUSTED_HOST=<h>,
#     export UV_INSECURE_HOST=<h>, ENV PIXI_TLS_NO_VERIFY=true);
#   - an ARG of the variable, with or without a default (_arg_switches below).
#
# Key names take the spellings the tools accept: pip maps "_" to "-" in config names
# (trusted_host), and pixi reads tls_no_verify as tls-no-verify; uv rejects
# allow_insecure_host, so that one is kebab-case only. git skips verification when
# GIT_SSL_NO_VERIFY is set at all (it tests getenv(), not the value), so any assignment counts,
# even GIT_SSL_NO_VERIFY=0 or an empty one. pixi reads its setting as a boolean, so an explicit
# off value (false, 0, no, off) is not a bypass (_off_value). A value is a run of characters up
# to whitespace, a quote, a shell operator or a backslash; an empty one ("" or nothing) is no
# host and no bypass. An assignment has no space around its = (PIP_TRUSTED_HOST= pip install
# sets it empty); a config file line may.
_set_value := `["'\[]*[^\s"'\[\];&|)<>\x60\\=-][^\s"'\[\];&|)<>\x60\\]*`

# Where a config key starts, and what may come between `set` and the key (its options).
_key_start := `(?:^|[^A-Za-z0-9_-]|\\n)`

_set_verb := `(?:^|[\s;&|(])set\s+(?:-\S+\s+)*`

# After a config file's delimiter: spaces, or a newline written as \n in a printf string.
_line_gap := `(?:\s|\\n)*`

_trusted_host_pattern := concat("|", [
	`(?i)--(?:trusted-host|allow-insecure-host)\b`,
	sprintf(`(?i)%s(?:[A-Za-z0-9_]+\.)?(?:trusted[-_]host\s*[=:]|allow-insecure-host\s*=)%s%s`, [_key_start, _line_gap, _set_value]),
	sprintf(`(?i)%s(?:[A-Za-z0-9_]+\.)?(?:trusted[-_]host|allow-insecure-host)\s+%s`, [_set_verb, _set_value]),
	sprintf(`(?i)(?:^|[^A-Za-z0-9_])(?:PIP_TRUSTED_HOST|UV_INSECURE_HOST)=%s`, [_set_value]),
])

_git_no_verify_pattern := concat("|", [
	`(?i)http\.(?:[^\s=]+\.)?sslverify\s+["']?(?:0|false|no|off)\b`,
	`(?i)(?:^|[^A-Za-z0-9_])GIT_SSL_NO_VERIFY=["']*[^\s"';&|)<>\x60\\]*`,
])

_pixi_no_verify_pattern := concat("|", [
	`(?i)--tls-no-verify\b(?:=[^\s"';&|)<>\x60\\]*)?`,
	sprintf(`(?i)(?:^|[^A-Za-z0-9_])PIXI_TLS_NO_VERIFY=%s`, [_set_value]),
	sprintf(`(?i)%stls[-_]no[-_]verify\s*=%s%s`, [_key_start, _line_gap, _set_value]),
	sprintf(`(?i)%stls[-_]no[-_]verify\s+%s`, [_set_verb, _set_value]),
])

# A match that sets the setting to an explicit off value, for the patterns read as booleans. (A
# printf string's \n read as a shell escape, in the view of a word as a command line, leaves
# an n after the value: tls-no-verify = false\n reads as falsen there.)
_off_value("pixi tls-no-verify", m) if regex.match(`(?i)(?:=|\s)["']*(?:false|0|no|off|n|f)n?$`, m)

# gpgcheck=0 covers dnf5's name for it, pkg_gpgcheck, in --setopt, dnf.conf, repo files and
# sed edits alike. The name must stand alone or follow pkg_, so repo_gpgcheck (repository
# metadata signatures, off by default) and localpkg_gpgcheck (local RPM files, off by default
# in dnf) are not matched: setting either to 0 leaves the signature check on packages from a
# repository on. A local RPM's signature is rpm's to check (rpm --nosignature is denied).
_sig_bypass_patterns := {
	"dnf/yum --nogpgcheck": `--no-?gpgchecks?\b`,
	"gpgcheck=0": `(?i)(?:^|[^A-Za-z0-9_]|\\n)(?:pkg_)?gpgcheck\s*=\s*["']?(?:0|false|no|off)\b`,
	"rpm --nosignature/--nodigest": `--no(?:signature|digest)\b`,
	"apt unauthenticated": `--allow-unauthenticated|--allow-insecure-repositories|\[trusted=yes\]`,
	"apk --allow-untrusted": `--allow-untrusted\b`,
}

deny contains msg if {
	some [cmd, _, views, _] in _fetch_items
	not _is_arg_switch(cmd, views)
	some name, pattern in _tls_bypass_patterns
	excerpt := _first_hit(name, pattern, views)
	not waived("no_tls_bypass")
	msg := sprintf("[no_tls_bypass] %s `%s` turns off TLS or host verification (%s); trust the CA instead (DES: encryption in transit)", [cmd, excerpt, name])
}

# The environment variables that switch a bypass on, by the pattern name they belong to. An ARG
# of one exists to let a --build-arg switch it on, whatever its default (none, empty, or an off
# value such as PIXI_TLS_NO_VERIFY=false): a --build-arg overrides the default, and RUN sees
# ARGs in its environment. So the ARG itself is denied, once, in place of the value patterns.
# ENV is not ARG: an empty or off ENV value is no bypass, and only the value patterns read it.
_arg_switches := {
	"git TLS verification off": `(?i)^GIT_SSL_NO_VERIFY\b`,
	"pip/uv trusted or insecure host": `(?i)^(?:PIP_TRUSTED_HOST|UV_INSECURE_HOST)\b`,
	"pixi tls-no-verify": `(?i)^PIXI_TLS_NO_VERIFY\b`,
	"NODE_TLS_REJECT_UNAUTHORIZED=0": `(?i)^NODE_TLS_REJECT_UNAUTHORIZED\b`,
	"PYTHONHTTPSVERIFY=0": `(?i)^PYTHONHTTPSVERIFY\b`,
	"npm/yarn strict-ssl off": `(?i)^NPM_CONFIG_STRICT_SSL\b`,
	"conda ssl_verify off": `(?i)^CONDA_SSL_VERIFY\b`,
}

_arg_switch_name(cmd, views) := name if {
	cmd in {"ARG", "ONBUILD ARG"}
	some name, switch in _arg_switches
	regex.match(switch, views[0])
}

_is_arg_switch(cmd, views) if _arg_switch_name(cmd, views)

deny contains msg if {
	some [cmd, _, views, _] in _fetch_items
	name := _arg_switch_name(cmd, views)
	not waived("no_tls_bypass")
	msg := sprintf("[no_tls_bypass] %s `%s` lets a --build-arg turn off TLS or host verification (%s), whatever its default; remove the ARG and trust the CA instead (DES: encryption in transit)", [cmd, views[count(views) - 1], name])
}

deny contains msg if {
	some [cmd, _, views, _] in _fetch_items
	some name, pattern in _sig_bypass_patterns
	excerpt := _first_hit(name, pattern, views)
	not waived("no_signature_bypass")
	msg := sprintf("[no_signature_bypass] %s `%s` skips package signature or digest checks (%s); import the signing key instead (supply-chain integrity)", [cmd, excerpt, name])
}

# Plaintext http:// URLs, read from the dequoted words above up to whitespace. Exempt: loopback
# hosts (localhost, 127.x.x.x, 0.0.0.0, [::1]), and the values of *_proxy variables (an HTTP
# proxy URL is http:// by design; the traffic tunnelled through it is still TLS). Only the proxy
# value is exempt: each NAME_proxy=value assignment (an ENV or ARG pair, or a word in a RUN,
# bare or after `export` or `env`) is cut out before the URLs are read, so
# `http_proxy=http://p:3128 curl http://x` still reports http://x.
# The exemption is by host: optional userinfo up to an @ (http://user@localhost/ connects to
# localhost), the loopback host, an optional :port of digits, then a real end of the authority:
# / ? # or the end of the word. A quote, backslash or "$" left after the name is part of what
# the tool gets (curl "http://localhost\@example.com/" connects to example.com) or an expansion,
# so it is not exempt. http://localhost:80@example.com/ connects to example.com, and
# 127.0.0.1.evil.example.com and localhost.evil.example.com are ordinary hosts: none of them is
# exempt.
_loopback := `(?i)^http://(?:[A-Za-z0-9._~%!*+,;=:-]*@)?(?:localhost|127(?:\.[0-9]{1,3}){3}|0\.0\.0\.0|\[::1\])(?::[0-9]*)?(?:[/?#]|$)`

_http_url := `(?i)http://\S+`

# A proxy value ends at whitespace (or its closing quote, in a line one level deeper).
_proxy_assignment := `(?i)\b[A-Za-z0-9_]*_proxy=(?:"[^"]*"|'[^']*'|\S+)`

_plain_http_urls contains [cmd, url] if {
	some [cmd, _, _, groups] in _fetch_items
	some group in groups
	some url in _first_reading_urls(group)
}

# The plaintext URLs of a group's first reading that has any.
_first_reading_urls(group) := found[0] if {
	found := [urls | some reading in group; urls := _reading_urls(reading); count(urls) > 0]
	count(found) > 0
}

_reading_urls(reading) := {url |
	some w in reading
	some url in regex.find_n(_http_url, regex.replace(w, _proxy_assignment, ""), -1)
	not regex.match(_loopback, url)
}

deny contains msg if {
	some [cmd, url] in _plain_http_urls
	not waived("no_plaintext_http")
	msg := sprintf("[no_plaintext_http] %s uses plaintext %s; use https:// (DES: encryption in transit)", [cmd, url])
}

# A remote ADD bypasses the repo's download idiom (curl + sha256sum -c) unless it pins the
# content with --checksum. The parser drops ONBUILD flags, so a remote ONBUILD ADD never shows
# a --checksum and is always denied (fail-closed).
#
# A source that starts with a variable (ADD ${ARCHIVE_URL} /tmp/) is read as each value the
# ARG defaults and ENV values its stage can see give it (helpers.expand_word); a remote value
# counts like a literal one. A value with a part the stage does not set, where the text before
# that part could still begin a remote URL ("" for ${UNSET}, "http" for http${S}://...), may
# be remote and is denied too (fail-closed). A local source with a variable later in it
# (files/app-${VERSION}.tgz) is not affected. A --build-arg override is not seen.
_remote_url := `(?i)^(?:https?://|git://|git@|ssh://)`

_remote_schemes := ["https://", "http://", "git://", "ssh://", "git@"]

_unset_may_be_remote(v) if {
	contains(v, "$")
	head := lower(split(v, "$")[0])
	some scheme in _remote_schemes
	startswith(scheme, head)
}

deny contains msg if {
	some [label, instr, i, src] in _add_sources
	some v in helpers.expand_word(src, i)
	regex.match(_remote_url, v)
	not _has_checksum(instr)
	not waived("no_remote_add")
	msg := sprintf("[no_remote_add] %s %s %s (supply-chain integrity)", [label, _add_shown(src, v), _remote_add_fix(label)])
}

deny contains msg if {
	some [label, instr, i, src] in _add_sources
	some v in helpers.expand_word(src, i)
	not regex.match(_remote_url, v)
	_unset_may_be_remote(v)
	not _has_checksum(instr)
	not waived("no_remote_add")
	msg := sprintf("[no_remote_add] %s %s has no --checksum, and its variables do not resolve in this stage, so it may be a remote URL; give them local defaults, add --checksum=sha256:<digest>, or COPY the file (supply-chain integrity)", [label, src])
}

_add_shown(src, v) := src if src == v

_add_shown(src, v) := sprintf("%s (%s)", [src, v]) if src != v

_remote_add_fix("ADD") := "has no --checksum; add --checksum=sha256:<digest>, or download with curl and verify with sha256sum -c"

_remote_add_fix("ONBUILD ADD") := "has no --checksum the policy can see (the parser drops ONBUILD flags); download with curl and verify with sha256sum -c in an ONBUILD RUN"

_has_checksum(instr) if {
	some f in instr.Flags
	startswith(f, "--checksum=")
}
