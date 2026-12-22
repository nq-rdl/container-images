package main

import data.helpers

# Transport and integrity rules (docs/is18-controls.md):
#
#   [no_tls_bypass]        DES "Encryption in transit" (ISM-0469, ISM-1552): no build step
#                          may turn off TLS certificate or host verification.
#   [no_signature_bypass]  package signature and digest checks stay on.
#   [no_plaintext_http]    fetches use https://, not http://.
#   [no_remote_add]        a remote ADD carries a --checksum digest.
#
# They apply to EVERY stage: a builder stage that fetches over an unverified channel
# poisons the final image just as surely. ONBUILD triggers count as well, as they run in
# every build FROM the image (helpers.build_steps). HEALTHCHECK, CMD and ENTRYPOINT are
# runtime, not build-time fetches, and are not inspected.
#
# Static guardrails against accidental or explicit misconfiguration, not a sandbox against
# deliberate obfuscation (docs/is18-controls.md, "Threat model", lists the residual limits).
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
#   - the command line, and each nested one, rebuilt with every command substitution ($(...)
#     and `...`) read as empty (_dropped), which joins curl `true`-k into curl -k.
#
# These are word-level views of a shell command, not a shell: an option-shaped VALUE
# (curl -d -k) counts as the option; variables, brace expansion and command output are not
# expanded (curl -${X}k, curl -{k,s}, curl `echo -k`), except that a reference or a command
# substitution in front of a flag or of curl is read as empty (${EMPTY}--insecure,
# curl $EMPTY-k, ${EMPTY}curl -k, curl `true`-k, "$(true)"curl -k), so curl -o ${NAME}-k.tgz
# counts as -k; $CURL -k, aliases, abbreviated long options (curl --insec) and a .curlrc are
# not seen. Heredoc RUN bodies (the parser drops them) and scripts COPY'd into the build are not
# seen either. They catch a misconfigured Containerfile, not a contributor bent on hiding a
# bypass in shell code (docs/is18-controls.md, "Threat model").

# [label, key, views, url_groups, written]: key keeps items apart; views, in the order a message
# prefers them, are what the bypass patterns read; url_groups are what the http:// URLs are read
# from, each word as the tool receives it (quotes and escapes removed), so a quote or backslash
# cannot cut a URL short of its real host. A group is one word's readings, each a list of texts,
# in the order a message prefers them: the URLs of the first reading that has a plaintext one
# are reported, so one word read two ways gives one finding, not two. written holds the indexes
# of the views that are the text as written, which the patterns that follow quoting skip
# (_views_for).
_fetch_items contains [label, [instr, 0], _run_views(instr), _run_url_groups(instr), _run_written(instr)] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "run"
}

# ENV values arrive as [name, value, sep] triples (sep "=" or "" for the legacy form). An ENV
# value or ARG default is a shell word to BuildKit, so it is read with its quotes removed
# (ENV CURL_FLAGS="--insecure" holds --insecure), with either escape character
# (helpers.shell_words: ENV CURL_FLAGS=--in`secure under "# escape=`"), and, last, as written.
_fetch_items contains [label, [instr, j], array.concat(words, [text]), [[[["", w]] | some w in words]], {count(words)}] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "env"
	some j, name in instr.Value
	j % 3 == 0
	value := instr.Value[j + 1]
	words := [sprintf("%s=%s", [name, w]) | some w in helpers.shell_words(value)]
	text := sprintf("%s=%s", [name, value])
}

_fetch_items contains [label, [instr, v], array.concat(helpers.shell_words(v), [v]), [[[["", w]] | some w in helpers.shell_words(v)]], {count(helpers.shell_words(v))}] if {
	some [kind, label, instr] in helpers.build_steps
	kind == "arg"
	some v in instr.Value
}

_fetch_items contains [label, [instr, k], words, [[[["", w]] | some w in words]], set()] if {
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

# A shell-form RUN's first view is its text as written; an exec-form RUN has none.
_run_written(instr) := set() if _is_exec(instr)

_run_written(instr) := {0} if not _is_exec(instr)

_run_views(instr) := array.concat(array.concat([text, _canonical(text)], _dropped(text)), _nested(words)) if {
	not _is_exec(instr)
	text := concat(" ", instr.Value)
	words := [_run_word(t) | some t in _shell_tokens(text); not _is_operator(t)]
}

# A command substitution: $(...), with one level of parentheses inside, or `...`.
_substitution := `\$\((?:[^()]|\([^()]*\))*\)|\x60(?:[^\x60\\]|\\.)*\x60`

# A command line rebuilt with every command substitution read as empty, as a list of one view
# (none when it holds no substitution). The words views cut a word at a backtick, so in them
# curl `true`-k is curl, a backtick line, then -k; here it is curl -k, as it is to the shell
# when the substitution prints nothing. The command inside a substitution is read in the other
# views.
_dropped(text) := [_canonical(regex.replace(text, _substitution, ""))] if regex.match(_substitution, text)

_dropped(text) := [] if not regex.match(_substitution, text)

_run_url_groups(instr) := _url_groups([[_context(array.slice(instr.Value, 0, i)), w] | some i, w in instr.Value]) if _is_exec(instr)

_run_url_groups(instr) := array.concat(_url_groups(_token_entries(_shell_tokens(text))), _joined_groups(text)) if {
	not _is_exec(instr)
	text := concat(" ", instr.Value)
}

# A word that holds a command substitution is one word to bash
# (http://localhost`echo @`evil.example.com/a is one argument), but _shell_tokens cuts it at the
# substitution (unless it is inside quotes), so a piece can look like a loopback or hostless URL
# that the word is not. Each word it cuts is read again as a group of two readings: its pieces,
# as the groups above read them (a URL found there gives the same message, so it is reported
# once), then, when they hold none, the whole word, substitution text and all, which no
# loopback or hostless reading accepts (a backtick, "$" or parenthesis right after the host or
# the scheme ends neither).
_joined_groups(text) := [[_piece_entries(ctx, t), [[ctx, _run_word(t)]]] |
	some [ctx, t] in _raw_entries(tokens)
	regex.match(_substitution, t)
	count(_shell_tokens(t)) > 1
] if {
	tokens := _bash_tokens(text)
}

# Shell words as bash reads them at the top level: like _shell_tokens, but a command
# substitution stays in the word it is written in.
_bash_tokens(text) := regex.find_n(sprintf(`(?:%s|\$'(?:[^'\\]|\\.)*'|[^\s'"\\;&|()<>\x60]|\\.|'[^']*'|"(?:[^"\\]|\\.)*")+|[;&|()<>\x60]+`, [_substitution]), text, -1)

# Like _token_entries, with each word as written.
_raw_entries(tokens) := [[_context(_segment_before(tokens, ops, i)), t] |
	some i, t in tokens
	not _is_operator(t)
] if {
	ops := [j | some j, t in tokens; _is_operator(t)]
}

# The pieces of word t, read in context ctx, as [context, word] entries. A piece before any
# operator in t goes on with ctx's simple command, so ctx comes first in its context.
_piece_entries(ctx, t) := [[_piece_context(ctx, _context(_segment_before(toks, ops, i)), ops, i), _run_word(p)] |
	some i, p in toks
	not _is_operator(p)
] if {
	toks := _shell_tokens(t)
	ops := [j | some j, x in toks; _is_operator(x)]
}

_piece_context(ctx, inner, ops, i) := concat("", [ctx, inner]) if count([j | some j in ops; j < i]) == 0

_piece_context(_, inner, ops, i) := inner if count([j | some j in ops; j < i]) > 0

# Each word as the command receives it, as [context, word]: context is the words in front of
# it in its simple command (from the last ; & | ( ) < > or backtick), which the proxy exemption
# below reads. A word with whitespace or a shell operator in it is either one argument
# (wget "http://localhost @evil.example.com/a", whose authority runs on past the space) or a
# command line of its own (sh -c "...", "$(...)"); the policy cannot tell which, so it reads it
# both ways: the words of that line, dequoted the same way, one level deep, then the word whole.
# A deeper line stays one word: a quote or backslash left in it stays in the URL, which the
# loopback test below then reads as part of the host (fail-closed).
_url_groups(entries) := [_url_readings(e) | some e in entries]

_url_readings([ctx, w]) := [_token_entries(_shell_tokens(w)), [[ctx, w]]] if regex.match(`[\s;&|\x60]`, w)

_url_readings([ctx, w]) := [[[ctx, w]]] if not regex.match(`[\s;&|\x60]`, w)

_token_entries(tokens) := [[_context(_segment_before(tokens, ops, i)), _run_word(t)] |
	some i, t in tokens
	not _is_operator(t)
] if {
	ops := [j | some j, t in tokens; _is_operator(t)]
}

# The dequoted words of a simple command in front of token i: its first three and its last six
# (what the proxy forms below need), so a long command costs no more than a short one.
_segment_before(tokens, ops, i) := [_run_word(t) | some t in _window(tokens, s, i)] if {
	s := max(array.concat([0], [k | some j in ops; j < i; k := j + 1]))
}

_window(tokens, s, i) := array.slice(tokens, s, i) if i - s <= 9

_window(tokens, s, i) := array.concat(array.slice(tokens, s, s + 3), array.slice(tokens, i - 6, i)) if i - s > 9

_context(words) := "" if count(words) == 0

_context(words) := concat("", [concat(" ", words), " "]) if count(words) > 0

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

# Words holding a command line of their own, rebuilt: any word with a space, ; & | or backtick,
# also with its command substitutions read as empty (_dropped).
_nested(words) := sort({v |
	some w in words
	regex.match(`[\s;&|\x60]`, w)
	some v in array.concat([_canonical(w)], _dropped(w))
})

# A word as a shell would need it written to pass it unchanged: bare if it holds only
# characters no shell treats specially (Python's shlex.quote set), else single-quoted with
# each ' written as '\''.
_shell_quote(w) := w if regex.match(`^[A-Za-z0-9_@%+=:,./-]+$`, w)

_shell_quote(w) := concat("", ["'", replace(w, "'", `'\''`), "'"]) if not regex.match(`^[A-Za-z0-9_@%+=:,./-]+$`, w)

# The views a pattern reads. The curl -k pattern steps over quoted arguments, so it reads only
# rebuilt views, whose quoting it can follow: in the text as written, a nested command line is
# one quoted word whose own quotes are escaped (bash -c "curl -H \"X-Flag: -k\" ..."), and it
# would lose track of which -k is inside a header.
_views_for("curl -k", views, written) := [v | some k, v in views; not k in written]

_views_for(name, views, _) := views if name != "curl -k"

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

# Variable references, command substitutions and quotes that may come out empty in front of a
# word: ${EMPTY}--insecure, $EMPTY-k, "${EMPTY}"-k, "$(true)"-k and `true`-k are bare flags once
# the shell is done, and ${EMPTY}curl and "$(true)"curl are curl. Fail-closed: any reference or
# substitution there counts as empty, so curl -o ${NAME}-k.tgz reads as -k.
_empty_prefix := sprintf(`(?:\$(?:[A-Za-z_][A-Za-z0-9_]*|\{[^}]*\})|%s|['"])*`, [_substitution])

# curl as a command word: at the start, after a separator, a path (/usr/bin/curl), a quote
# (sh -c 'curl ...') or a backtick (\x60 is a backtick; rego raw strings cannot hold one), maybe
# after an empty prefix. Its arguments run to the next unquoted ; & | newline or backtick:
# quoted strings and backslash escapes are stepped over whole, so a ; inside -H 'Accept: a;q=1'
# does not end the scan and a -k inside -H 'X-Flag: -k' is not an option. An option may follow
# an empty prefix, which also covers the quote a rebuilt view puts round a word that holds a
# shell character (curl -k$(true) reads as '-k$', and ${EMPTY}curl as '${EMPTY}curl', so the
# command name may end in that closing quote).
_curl_command := sprintf(`(?:^|[\s;&|(/'"\x60])%scurl['"]?\s(?:(?:[^;&|\n'"\x60\\]|\\.|'[^']*'|"(?:[^"\\]|\\.)*")*\s)?%s`, [_empty_prefix, _empty_prefix])

# A flag starts after whitespace, a shell operator, = (FLAGS=--insecure), a quote or a backtick,
# then an empty prefix, and ends at whitespace, a shell operator or redirection, a closing quote
# or backtick, a "$" (an expansion that may come out empty: --insecure${EMPTY},
# --insecure$(true)), or the end of the text: `--insecure; true` and `sh -c '... --insecure'`
# end the flag as a space does. No option name goes on with a "$", so the last is fail-closed at
# no cost.
_flag_start := sprintf(`(?:^|[\s;&|(=\x60'"])%s`, [_empty_prefix])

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

_set_verb := sprintf(`(?:^|[\s;&|(])%sset\s+(?:-\S+\s+)*`, [_empty_prefix])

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
	some [cmd, _, views, _, written] in _fetch_items
	not _is_arg_switch(cmd, views)
	some name, pattern in _tls_bypass_patterns
	excerpt := _first_hit(name, pattern, _views_for(name, views, written))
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
	some [cmd, _, views, _, _] in _fetch_items
	name := _arg_switch_name(cmd, views)
	not waived("no_tls_bypass")
	msg := sprintf("[no_tls_bypass] %s `%s` lets a --build-arg turn off TLS or host verification (%s), whatever its default; remove the ARG and trust the CA instead (DES: encryption in transit)", [cmd, views[count(views) - 1], name])
}

deny contains msg if {
	some [cmd, _, views, _, _] in _fetch_items
	some name, pattern in _sig_bypass_patterns
	excerpt := _first_hit(name, pattern, views)
	not waived("no_signature_bypass")
	msg := sprintf("[no_signature_bypass] %s `%s` skips package signature or digest checks (%s); import the signing key instead (supply-chain integrity)", [cmd, excerpt, name])
}

# Plaintext http:// URLs, read from the dequoted words above. Exempt: loopback hosts
# (localhost, 127.x.x.x, 0.0.0.0, [::1]), and proxy URLs (an HTTP proxy URL is http:// by design;
# the traffic tunnelled through it is still TLS), set by NAME=URL or a proxy option or config
# command (_proxy_value, below). Only the proxy value is exempt, so
# `http_proxy=http://p:3128 curl http://x` and `curl -x http://p:3128 http://x` still report
# http://x. An http:// with no host after it is the scheme alone, not a URL (_no_host, below).
#
# The exemption is by host. A URL's authority runs from http:// to the first / ? # or the end of
# the word, whitespace included (wget reads "http://localhost @evil.example.com/" as userinfo
# "localhost%20" and connects to evil.example.com). In it come optional userinfo up to an @
# (http://user@localhost/ connects to localhost), the loopback host, then one of:
#
#   - nothing: / ? # or the end of the word follows;
#   - a ":" and a port: once the ":" is there the host is settled, so what follows may be any
#     text (a bad port is the tool's error) that is not, and cannot make, an @: no @, no "$"
#     expansion, no % (a printf format), no backslash escape but \n \t \r (printf's \x40 and
#     \100 are @), no backtick, nothing outside ASCII;
#   - with no port, a character no host name holds (whitespace, " ' < > { } ( ) , ; | &, or a
#     printf \n \t \r), then text as above with no "." either: wget resolves
#     localhost'.evil.example.com as it stands, and a wildcard DNS record would answer it.
#
# So printf 'url=http://127.0.0.1:8080\n', '{"url":"http://localhost:8080"}' and
# <url>http://localhost:8080</url> are exempt, while curl "http://localhost\@example.com/" (the
# backslash reaches curl, which connects to example.com), http://localhost:80@example.com/,
# http://localhost${AT}..., 127.0.0.1.evil.example.com and localhost.evil.example.com are not.
# Left over: a dotless name after the host and a character no host name holds
# (localhost'evil) is not denied, though wget would look it up with the resolver's search
# domains.
# Case is folded for the scheme and host names only: under (?i), RE2 also folds the non-ASCII
# ranges below, which would then exclude "s" (long s) and "k" (Kelvin sign).
_loopback_host := `(?i:localhost|127(?:\.[0-9]{1,3}){3}|0\.0\.0\.0|\[::1\])`

_after_port := `(?:[^/?#@$%\\\x60\x{80}-\x{10FFFF}]|\\[ntr])*`

_after_host := `(?:[\s"'<>{}(),;|&]|\\[ntr])(?:[^/?#@$%\\\x60.\x{80}-\x{10FFFF}]|\\[ntr])*`

_loopback := sprintf(`^(?i:http)://(?:[A-Za-z0-9._~%%!*+,;=:-]*@)?%s(?::[0-9]*%s|(?:%s)?)(?:[/?#]|$)`, [_loopback_host, _after_port, _after_host])

# Each http:// in a text as [before, candidate]: the candidate is the http:// with the text after
# it up to the next http:// or the end of the text (which holds the whole authority: an
# authority that ran into the next http:// ends at its first "/"), before is all the text in
# front of it.
_url_candidates(t) := [[_text_before(schemes, pieces, k), concat("", [schemes[k], pieces[k + 1]])] | some k, _ in schemes] if {
	schemes := regex.find_n(`(?i)http://`, t, -1)
	pieces := regex.split(`(?i)http://`, t)
}

_text_before(schemes, pieces, k) := concat("", array.concat([concat("", [pieces[j], schemes[j]]) | some j, _ in schemes; j < k], [pieces[k]]))

# A URL as a message shows it: its authority up to whitespace or a printf \n \t \r (or, when
# only the text past that makes it plaintext, the whole authority), then its path up to a
# character no URL holds (whitespace < > " { } | \ ^ backtick), without trailing config text
# (quotes, brackets, a printf \n): printf 'url=http://example.com:8080\nfoo=bar\n' shows
# http://example.com:8080.
_url_shown(c) := _trim_url(concat("", [auth, _shown_path(substring(c, count(auth), -1))])) if {
	auth := _shown_authority(c)
}

# Up to whitespace, a backslash escape but \n \t \r, or a backtick (a command substitution
# joined to the URL: http://localhost`echo @`evil.example.com shows whole, below).
_short_authority(c) := regex.find_n(`^(?i:http)://(?:[^/?#\s\\\x60]|\\[^ntr/?#\s])*`, c, 1)[0]

_shown_authority(c) := a if {
	a := _short_authority(c)
	not _exempt_authority(a)
}

_shown_authority(c) := regex.find_n(`^(?i:http)://[^/?#]*`, c, 1)[0] if _exempt_authority(_short_authority(c))

_exempt_authority(a) if regex.match(_loopback, a)

_exempt_authority(a) if regex.match(_no_host, a)

_shown_path(rest) := regex.find_n(`^[/?#][^\s<>"{}|\\^\x60]*`, rest, 1)[0] if regex.match(`^[/?#]`, rest)

_shown_path(rest) := "" if not regex.match(`^[/?#]`, rest)

_trim_url(u) := t if {
	t := regex.replace(u, `(?:[\s"'<>{}(),;|&\x60]|\\[ntr])+$`, "")
	not regex.match(`\$\{[^}]*$`, t)
}

# A trimmed "}" that closed a ${...} reference goes back: http://localhost:${PORT}.
_trim_url(u) := concat("", [t, "}"]) if {
	t := regex.replace(u, `(?:[\s"'<>{}(),;|&\x60]|\\[ntr])+$`, "")
	regex.match(`\$\{[^}]*$`, t)
}

# A proxy URL is exempt where the text in front of it, in the same word (and, for the last two
# forms, the words in front of that word in its simple command), sets a proxy:
#
#   - NAME=URL in one word, NAME being a *_proxy variable, proxy, http-proxy, https_proxy, or a
#     dotted key ending in .proxy (git -c http.proxy=, pip global.proxy=), after the start of
#     the word, whitespace, a quote, ( = - or a printf \n: http_proxy=URL, --proxy=URL,
#     --setopt=proxy=URL, printf '[main]\nproxy=URL\n'. No tool fetches NAME=http://... as a
#     URL (curl: "Port number was not a decimal number"), so this is safe in any command.
#   - an option whose next argument is the proxy, for the tools whose option takes one:
#     curl -x / --proxy, pip (or python -m pip) --proxy, npm, pnpm and yarn --proxy and
#     --https-proxy. Only for those tools: wget --proxy is a switch, and the URL after it is
#     fetched.
#   - a config command that sets a proxy key: git config [opts] http[.<url>].proxy URL,
#     npm|pnpm|yarn config set [opts] [https-]proxy URL, pip config [opts] set global.proxy URL.
#
# The tool is the first word of the simple command, after any NAME=value assignments (a path is
# fine: /usr/bin/curl); behind sudo, env or a wrapper the form is not recognised (fail-closed).
# Left over: an option that takes --proxy or -x as its own value (curl -H --proxy URL) still
# exempts the URL after it; a spaced key = URL line (echo 'proxy = URL' >> dnf.conf) and a
# NAME= URL across two words are not exempt (write proxy=URL).
_proxy_key := `(?:[A-Za-z0-9_]*_(?i:proxy)|(?:[^\s="']+\.)?(?i:(?:https?[-_]?)?proxy))`

_proxy_assigned := sprintf(`(?:^|[\s;&|('"=-]|\\n)%s=["']?$`, [_proxy_key])

_proxy_tool_start := `^(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*(?:\S*/)?`

_pip := `(?:pip3?|python3?[0-9.]*\s+-m\s+pip)`

_proxy_option := sprintf(`%s(?:curl\s+(?:.*\s)?(?:-x|--proxy)|(?:%s|npm|pnpm|yarn)\s+(?:.*\s)?--(?:https?-)?proxy)\s+["']?$`, [_proxy_tool_start, _pip])

_proxy_config := sprintf(`%s(?:git|%s|npm|pnpm|yarn)\s+(?:.*\s)?config\s+(?:-\S+\s+)*(?:set\s+(?:-\S+\s+)*)?(?:[^\s="']+\.)?(?i:(?:https?[-_]?)?proxy)\s+["']?$`, [_proxy_tool_start, _pip])

# ctx and before read together (the word is an argument of this command), or the last command
# of before alone (the word is a command line of its own: sh -c "curl --proxy URL ...").
_proxy_value(ctx, before) if _sets_proxy(concat("", [ctx, before]))

_proxy_value(_, before) if _sets_proxy(regex.replace(before, `^(?s:.*)[;&|()<>\x60\n]`, ""))

_sets_proxy(t) if regex.match(_proxy_assigned, t)

_sets_proxy(t) if regex.match(_proxy_option, t)

_sets_proxy(t) if regex.match(_proxy_config, t)

_plain_http_urls contains [cmd, url] if {
	some [cmd, _, _, groups, _] in _fetch_items
	some group in groups
	some url in _first_reading_urls(group)
}

# The plaintext URLs of a group's first reading that has any.
_first_reading_urls(group) := found[0] if {
	found := [urls | some reading in group; urls := _reading_urls(reading); count(urls) > 0]
	count(found) > 0
}

_reading_urls(reading) := {_url_shown(c) |
	some [ctx, w] in reading
	some [before, c] in _url_candidates(w)
	not _proxy_value(ctx, before)
	not regex.match(_loopback, c)
	not regex.match(_no_host, c)
}

# An http:// with no host after it is the scheme alone, as hardening commands write it (git
# config url."https://".insteadOf "http://", sed 's|http://|https://|', grep -q 'http://'): the
# word ends there, a ? or # follows (no tool finds a host in http://?x or http://#x), or a
# character no host name holds follows and then text as _after_host allows it (no @, "$", %,
# backslash escape but \n \t \r, backtick, "." or non-ASCII) up to / ? # or the end. A "/" right
# after the scheme is no end: curl reads http:///evil.example.com/ as host evil.example.com. So
# http:// @evil.example.com/, http://$HOST/ and http://'evil.example.com'/ still count. Left
# over, as for loopback hosts: a dotless name after such a character (http://'intranet/) is not
# denied, though a resolver's search domains could complete it.
_no_host := sprintf(`^(?i:http)://(?:$|[?#]|%s(?:[/?#]|$))`, [_after_host])

deny contains msg if {
	some [cmd, url] in _plain_http_urls
	not waived("no_plaintext_http")
	msg := sprintf("[no_plaintext_http] %s uses plaintext %s; use https:// (DES: encryption in transit)", [cmd, url])
}

# A remote ADD bypasses the repo's download idiom (curl + sha256sum -c) unless it pins the
# content with a --checksum digest (_has_checksum, below). The parser drops ONBUILD flags, so a
# remote ONBUILD ADD never shows a --checksum and is always denied (fail-closed). A trigger
# runs in the child build, where this file's ARGs do not exist and the parent's final ENV
# applies, so a variable in an ONBUILD ADD source takes no value from this file
# (helpers._visible) and is read both ways: after ARG S=x, ONBUILD ADD ${S:-https://...} is the
# URL, and ONBUILD ADD ${S} may be remote.
#
# A source that starts with a variable (ADD ${ARCHIVE_URL} /tmp/) is read as each value the
# ARG defaults and ENV values its stage can see give it (helpers.expand_word); a remote value
# counts like a literal one. A value with a part the stage does not set, where the text before
# that part could still begin a remote URL ("" for ${UNSET}, "http" for http${S}://...), may
# be remote and is denied too (fail-closed). A variable the stage does not set may come from the
# base image or a parent stage, so ${PATH:+https://...} reads as the URL too, and ${U:-local}
# as U itself. One the stage sets to "" is set and empty, as BuildKit reads it: after ARG S=,
# ${S:+files/}https://... is the URL and ${S:+https://...}files/a.tgz the local file (one that
# can be empty or not is read both ways). A value with a "$" in single quotes or after an
# escape character is not empty (ENV S='$X' then ${S:+https://...}a.tgz is the URL), and a
# reference nested in another (${S:+${X}}https://...) is left as written, so the source may be
# remote (fail-closed). A local source with a variable later in it
# (files/app-${VERSION}.tgz) is not affected. A --build-arg override is not seen, nor an ENV
# inherited from the base image or a parent stage for a variable the stage also declares with
# ARG (the ENV wins at build time).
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
	not _has_checksum(instr, i)
	not waived("no_remote_add")
	msg := sprintf("[no_remote_add] %s %s %s (supply-chain integrity)", [label, _add_shown(src, v), _remote_add_fix(label, instr)])
}

# Once a value is a remote URL, the rule above reports the source; this one adds nothing.
deny contains msg if {
	some [label, instr, i, src] in _add_sources
	not _some_value_remote(src, i)
	some v in helpers.expand_word(src, i)
	_unset_may_be_remote(v)
	not _has_checksum(instr, i)
	not waived("no_remote_add")
	msg := sprintf("[no_remote_add] %s %s %s (supply-chain integrity)", [label, src, _unresolved_add_fix(label, instr)])
}

_unresolved_add_fix("ADD", instr) := sprintf("%s, and its variables do not resolve in this stage, so it may be a remote URL; give them local defaults, add --checksum=sha256:<digest>, or COPY the file", [_checksum_said(instr)])

_unresolved_add_fix("ONBUILD ADD", _) := "has no --checksum the policy can see, and a trigger's variables take their values in the child build, not from this file, so it may be a remote URL; write the source out in the trigger, download with curl and verify with sha256sum -c in an ONBUILD RUN, or COPY the file"

_some_value_remote(src, i) if {
	some v in helpers.expand_word(src, i)
	regex.match(_remote_url, v)
}

_add_shown(src, v) := src if src == v

_add_shown(src, v) := sprintf("%s (%s)", [src, v]) if src != v

_remote_add_fix("ADD", instr) := "has no --checksum; add --checksum=sha256:<digest>, or download with curl and verify with sha256sum -c" if count(_checksum_flags(instr)) == 0

_remote_add_fix("ADD", instr) := sprintf("%s; use --checksum=sha256:<64 hex digits> (a full commit hash for a Git source), or download with curl and verify with sha256sum -c", [_checksum_said(instr)]) if count(_checksum_flags(instr)) > 0

_remote_add_fix("ONBUILD ADD", _) := "has no --checksum the policy can see (the parser drops ONBUILD flags); download with curl and verify with sha256sum -c in an ONBUILD RUN"

_checksum_said(instr) := "has no --checksum" if count(_checksum_flags(instr)) == 0

_checksum_said(instr) := sprintf("has %s, which is not a full digest in every value it can take", [concat(" ", _checksum_flags(instr))]) if count(_checksum_flags(instr)) > 0

_checksum_flags(instr) := [f | some f in instr.Flags; startswith(f, "--checksum=")]

# --checksum pins the content only with a full digest. BuildKit takes sha256:<64 hex digits>
# (sha384:<96> and sha512:<128> parse too, though it compares them with the content's sha256,
# so they fail the build), and for a Git source a commit hash, which it also accepts cut to a
# few digits, so only a full 40 or 64 digit one is taken here. Hex digits are lower case, as
# BuildKit requires. A value that is anything else either fails the build (a short or
# upper-case digest) or pins nothing: --checksum= with an empty value fetches the file
# unchecked. BuildKit removes the value's quotes and expands its variables, so it is read as a
# source is (helpers.shell_words, helpers.expand_word), and every value it can take must be a
# digest: an ARG with no default, or a variable this stage does not set, can leave it empty, and
# so does ${C:+sha256:<digest>} or ${C-sha256:<digest>} after ARG C=.
_checksum_digest := `^(?:sha256:[0-9a-f]{64}|sha384:[0-9a-f]{96}|sha512:[0-9a-f]{128}|[0-9a-f]{40}|[0-9a-f]{64})$`

_has_checksum(instr, i) if {
	some f in _checksum_flags(instr)
	values := {v | some w in helpers.shell_words(substring(f, count("--checksum="), -1)); some v in helpers.expand_word(w, i)}
	count(values) > 0
	every v in values {
		regex.match(_checksum_digest, v)
	}
}
