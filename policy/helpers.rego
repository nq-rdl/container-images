package helpers

final_stage_start := idx if {
	from_indices := [i | input[i].Cmd == "from"]
	idx := from_indices[count(from_indices) - 1]
}

final_stage_instructions contains instruction if {
	idx := final_stage_start
	instruction := input[j]
	j >= idx
}

# Build steps with ONBUILD triggers unwrapped, as [kind, label, instruction]. kind is the
# lower-case instruction ("run", "env", "arg", "add", ...); label names it in messages
# ("RUN", "ONBUILD RUN"). A trigger runs in every build FROM the image, so the rules that
# read build steps hold it to the same standard. The dockerfile parser drops a trigger's
# flags: an ONBUILD instruction's Flags is always empty.
build_steps contains [kind, label, instr] if some [_, kind, label, instr] in build_steps_at

# The same, with each step's index in input first: [index, kind, label, instruction].
build_steps_at contains [i, lower(instr.Cmd), upper(instr.Cmd), instr] if {
	some i, instr in input
	instr.Cmd != "onbuild"
}

build_steps_at contains [i, lower(instr.SubCmd), concat(" ", ["ONBUILD", upper(instr.SubCmd)]), instr] if {
	some i, instr in input
	instr.Cmd == "onbuild"
}

# --- Shell words and build variables ---------------------------------------------------
#
# BuildKit reads USER, ADD and COPY sources (in the shell and the exec form), and ENV and ARG
# values as shell words: quotes come off, the escape character outside single quotes escapes
# the next character, and $NAME / ${NAME} references take the ARG and ENV values in scope. The
# dockerfile parser hands rules the text as written. These helpers model that much for the
# rules that must see through it, and no more: they are not a shell (docs/is18-controls.md,
# "Threat model").
#
# The escape character is a backslash, or a backtick when the file starts with a
# "# escape=`" parser directive (USER r`oot is then root, and ADD h`ttps://... a URL). The
# parser applies the directive to line continuations but does not report it, so shell_words
# reads a word both ways and the rules take every reading (fail-closed): a backtick has no
# other meaning in these words, and a backslash none under the directive.

# A word with its quotes and backslash escapes removed; references are left as written. Inside
# double quotes the text is kept as is (\" stays \").
shell_word(s) := regex.replace(s, `'([^']*)'|"((?:[^"\\]|\\.)*)"|\\(.)`, "${1}${2}${3}")

# The same with a backtick as the escape character.
_shell_word_backtick(s) := regex.replace(s, "'([^']*)'|\"((?:[^\"`]|`.)*)\"|`(.)", "${1}${2}${3}")

# Every reading of a word, the backslash one first: one element when they agree.
shell_words(s) := [shell_word(s)] if shell_word(s) == _shell_word_backtick(s)

shell_words(s) := [shell_word(s), _shell_word_backtick(s)] if shell_word(s) != _shell_word_backtick(s)

# The variable reference a word starts with, as [name, op, word, text]: $NAME and ${NAME} have
# op ""; ${NAME:-word} and the other ${NAME<op>word} forms have their operator and word; text
# is the reference as written. Undefined when the word does not start with one (or starts
# with a form this does not read, such as ${NAME#pattern}).
lead_ref(s) := [concat("", [m[1], m[2]]), m[3], m[4], m[0]] if {
	some m in regex.find_all_string_submatch_n(`^\$(?:([A-Za-z_][A-Za-z0-9_]*)|\{([A-Za-z_][A-Za-z0-9_]*)(?:(:?[-+?=])([^}]*))?\})`, s, 1)
}

_from_indices := [i | some i, instr in input; instr.Cmd == "from"]

# The index of the FROM that opens the stage instruction i is in; -1 for the global ARGs
# before the first FROM.
_stage_of(i) := max(array.concat([-1], [j | some j in _from_indices; j <= i]))

# ARG and ENV declarations as [index, kind, name, value, has_value], values as written. An ARG
# without a default has value "" and has_value false. ONBUILD triggers declare nothing here:
# they run in a child build.
_raw_declarations contains [i, "env", name, instr.Value[j + 1], true] if {
	some i, instr in input
	instr.Cmd == "env"
	some j, name in instr.Value
	j % 3 == 0
}

_raw_declarations contains [i, "arg", parts[0], concat("=", array.slice(parts, 1, count(parts))), count(parts) > 1] if {
	some i, instr in input
	instr.Cmd == "arg"
	some v in instr.Value
	parts := split(v, "=")
}

# The same with values as shell words: one declaration per reading (shell_words).
_declarations contains [i, kind, name, w, has_value] if {
	some [i, kind, name, raw, has_value] in _raw_declarations
	some w in shell_words(raw)
}

# The values variable n can have at instruction i, as [index of the declaration, value]: every
# earlier ARG default or ENV value for n in i's stage, and the global ARG defaults for n when
# the stage redeclares ARG n without a default (BuildKit gives an ARG with a default its own,
# and one without the global default). All of them, not only the last, so "can it be X" errs
# towards yes. A --build-arg override is not seen.
_values_at(n, i) := {[j, v] | some [j, _, m, v, true] in _declarations; m == n; _visible(n, j, i)}

# An ONBUILD trigger sees none of them: it runs in a child build, right after that build's
# FROM, where this file's ARGs do not exist and the ENV is the parent image's final one (the
# stage's last ENV, a base image's, or an earlier ONBUILD ENV trigger's), not the one in scope
# at the ONBUILD line. After ARG S=x (or ENV S=x then, later, ENV S=), a child's ONBUILD ENV
# R=${S:-unset} reads unset and ONBUILD ADD ${S:-https://...} fetches the URL (Docker 29.9,
# buildx 0.39). So a reference in a trigger is read as for a variable this file does not set,
# both ways (fail-closed).
_visible(_, j, i) if {
	_in_this_build(i)
	j < i
	_stage_of(j) == _stage_of(i)
}

_visible(n, j, i) if {
	_in_this_build(i)
	_stage_of(j) == -1
	_stage_of(i) != -1
	some [k, "arg", m, _, false] in _declarations
	m == n
	k < i
	_stage_of(k) == _stage_of(i)
}

_in_this_build(i) if input[i].Cmd != "onbuild"

# Whether variable n has any ARG or ENV declaration, with or without a value, that instruction
# i can see.
declared_at(n, i) if {
	some [j, _, m, _, _] in _declarations
	m == n
	_visible(n, j, i)
}

# BuildKit's ${N:-w} and ${N:+w} test whether N is unset or empty, ${N-w} and ${N+w} only whether
# it is unset: after ARG U=, USER ${U:+1001}0 and USER ${U-1001}0 build Config.User=0, and
# ${U+1001}0 and ${U:-1001}0 build 10010 (Docker 29.9, buildx 0.39). A variable with a value in
# scope is set, even to "" (ARG N=, ENV N=, N="" or N='', a global ARG N= the stage redeclares
# with no default, or a reference to an empty value). So _ref_choices needs to know whether each
# value can be empty ("e") or non-empty ("n"), read through its own references, each where it
# was written.
#
# _kinds holds that for every ARG default and ENV value, as [index, value, kind]. A value's
# references point only at earlier declarations, so each round settles one more link of a
# chain: it starts from what the text alone shows (a reference can be either) and takes eight
# rounds, as expand_segments takes eight steps. A longer chain keeps both kinds (fail-closed).
_kinds := _kinds_round(_kinds_round(_kinds_round(_kinds_round(_kinds_round(_kinds_round(_kinds_round(_kinds_round(_kinds_init))))))))

_kinds_init := {[j, v, k] | some [j, _, _, v, true] in _declarations; some k in _value_kinds(j, v, _text_kinds(v))}

_kinds_round(prev) := {[j, v, k] | some [j, _, _, v, true] in _declarations; some k in _value_kinds(j, v, _word_kinds(v, j, prev))}

# A value written with a "$" BuildKit takes as text (_literal_dollar_values) holds that "$", so
# it can be non-empty whatever its references read as.
_value_kinds(j, v, kinds) := kinds | {"n" | [j, v] in _literal_dollar_values}

# The readings [index, value] of each ARG default and ENV value written with a "$" in single
# quotes, or right after an escape character (a backslash, or a backtick for a "# escape=`"
# directive), in double quotes or not: BuildKit takes that "$" as text (ENV U='${X}' is the
# four characters ${X}), but shell_word drops the quotes or the escape, and _word_tokens then
# reads a reference there. Read generously (a "'" anywhere before a "$" counts), which only adds
# the non-empty kind.
_literal_dollar_values contains [i, w] if {
	some [i, _, _, raw, true] in _raw_declarations
	regex.match("'[^']*\\$|[\\\\`]\\$", raw)
	some w in shell_words(raw)
}

# A word whose text does not show what is text and what is a reference can be either: one with
# a "$" that starts no reference _word_tokens reads ($1 and $@ are references BuildKit reads as
# ""), or a reference inside another (${A:-${B}}, which _word_tokens cuts at the first "}").
_opaque(s) if "$" in _word_tokens(s)

_opaque(s) if regex.match(`\$\{[^}]*\$\{`, s)

# The kinds of a word from its text alone: "" is empty, text is non-empty, and a word that is
# all references can be either.
_text_kinds(s) := {"e", "n"} if _opaque(s)

_text_kinds(s) := {"e"} if s == ""

_text_kinds(s) := {"n"} if {
	not _opaque(s)
	some t in _word_tokens(s)
	not startswith(t, "$")
}

_text_kinds(s) := {"e", "n"} if {
	s != ""
	not _opaque(s)
	every t in _word_tokens(s) {
		startswith(t, "$")
	}
}

# The kinds of a word written at instruction j, its references read with the kinds in prev: it
# can be empty if every token can, and non-empty if any can.
_word_kinds(s, _, _) := {"e", "n"} if _opaque(s)

_word_kinds(s, j, prev) := {k |
	kinds := [_token_kinds(t, j, prev) | some t in _word_tokens(s)]
	some k in ["e", "n"]
	_word_can_be(k, kinds)
} if not _opaque(s)

_word_can_be("e", kinds) if {
	every ks in kinds {
		"e" in ks
	}
}

_word_can_be("n", kinds) if {
	some ks in kinds
	"n" in ks
}

_token_kinds(t, _, _) := {"n"} if not startswith(t, "$")

_token_kinds(t, j, prev) := _op_kinds(r[1], _var_states(r[0], j, prev), _text_kinds(r[2])) if {
	_is_ref_token(t)
	r := lead_ref(t)
}

# A reference in a form lead_ref does not read (${N#x}).
_token_kinds(t, _, _) := {"e", "n"} if {
	startswith(t, "$")
	not _is_ref_token(t)
}

# The states variable n can be in at instruction j: "e" or "n" for each value in scope, or, with
# none, "u" (unset) as well as both, since the base image or a --build-arg can set it.
_var_states(n, j, _) := {"u", "e", "n"} if count(_values_at(n, j)) == 0

_var_states(n, j, prev) := {k | some [jj, v] in _values_at(n, j); some k in ["e", "n"]; [jj, v, k] in prev} if {
	count(_values_at(n, j)) > 0
}

_unset_or_empty(states) if "u" in states

_unset_or_empty(states) if "e" in states

_is_set(states) if "e" in states

_is_set(states) if "n" in states

# What each form gives for a variable in states, w_kinds being w's (BuildKit's lexer has no = or
# :=, and fails the build on them; they are read as - and :-).
_op_kinds(op, states, _) := {"e" | _unset_or_empty(states)} | {"n" | "n" in states} if op in {"", "?", ":?"}

_op_kinds(op, states, w_kinds) := {"n" | "n" in states} | {k | _unset_or_empty(states); some k in w_kinds} if op in {":-", ":="}

_op_kinds(op, states, w_kinds) := {k | some k in states; k != "u"} | {k | "u" in states; some k in w_kinds} if op in {"-", "="}

_op_kinds(":+", states, w_kinds) := {"e" | _unset_or_empty(states)} | {k | "n" in states; some k in w_kinds}

_op_kinds("+", states, w_kinds) := {"e" | "u" in states} | {k | _is_set(states); some k in w_kinds}

# Whether variable n, which has a value at instruction i, can be empty ("e") or non-empty ("n")
# there.
_can_be(k, n, i) if k in _var_states(n, i, _kinds)

# Whether the value [j, v] can expand to a non-empty word.
_value_can_be_nonempty(c) if [c[0], c[1], "n"] in _kinds

# What a reference r (from lead_ref) written at instruction i can expand to, as [index, value]:
# the index is where the value was written, and its own references are resolved there. ENV
# NB_UID=${NB_UID} reads the NB_UID declared before it, never itself, so a chain always ends.
#
# A variable with a value in scope is set, and each form reads it as BuildKit does (_kinds):
# ${N:-w} gives N's values that can be non-empty, and w if one can be empty; ${N-w} gives N's
# values, an empty one included; ${N:+w} gives w if a value can be non-empty, and "" if one can
# be empty; ${N+w} gives w. A variable that can be empty or not gives both (fail-closed), and
# under ${N:-w} a value that can come out either way is kept as well as w, so its empty
# reading shows up too. A reference with another nested in it is not expanded (_nested_ref).
#
# A variable this file gives no value at i may still have one: the base image's ENV (every UBI
# image sets container and PATH), a parent stage's (FROM a stage inherits its ENV), or, in an
# ONBUILD trigger, which sees no value from this file (_visible), this image's final ENV. So, for
# such a variable, ${N:+w} and ${N+w} give "" or w, and ${N:-w} and ${N-w} give w or N's own
# value, left as the bare reference ${N}, which this file does not resolve (fail-closed: each
# rule decides what an unresolved reference means; in a chained image a bare ${NB_UID} is the
# parent's). A bare $N or ${N} with no value is left as written.
_ref_choices(r, i) := _values_at(r[0], i) if r[1] in {"", "?", ":?"}

_ref_choices(r, i) := _values_at(r[0], i) if {
	r[1] in {"-", "="}
	count(_values_at(r[0], i)) > 0
}

_ref_choices(r, i) := {c | some c in _values_at(r[0], i); _value_can_be_nonempty(c)} | {[i, r[2]] | _can_be("e", r[0], i)} if {
	r[1] in {":-", ":="}
	count(_values_at(r[0], i)) > 0
}

_ref_choices(r, i) := {[i, r[2]], [i, sprintf("${%s}", [r[0]])]} if {
	r[1] in {"-", ":-", "=", ":="}
	count(_values_at(r[0], i)) == 0
}

_ref_choices(r, i) := {[i, r[2]] | _can_be("n", r[0], i)} | {[i, ""] | _can_be("e", r[0], i)} if {
	r[1] == ":+"
	count(_values_at(r[0], i)) > 0
}

_ref_choices(r, i) := {[i, r[2]]} if {
	r[1] == "+"
	count(_values_at(r[0], i)) > 0
}

_ref_choices(r, i) := {[i, ""], [i, r[2]]} if {
	r[1] in {"+", ":+"}
	count(_values_at(r[0], i)) == 0
}

# A word cut into references ($NAME, ${...}) and the text between them; a "$" that starts no
# reference stands alone.
_word_tokens(s) := regex.find_n(`\$(?:[A-Za-z_][A-Za-z0-9_]*|\{[^}]*\})|[^$]+|\$`, s, -1)

# What one token written at instruction i can expand to; empty for text, and for a reference
# this file gives no value, that is in a form lead_ref does not read, or that has another nested
# in it.
_token_choices(t, i) := _ref_choices(lead_ref(t), i) if _is_ref_token(t)

_token_choices(t, i) := set() if not _is_ref_token(t)

_is_ref_token(t) if {
	lead_ref(t)[3] == t
	not _nested_ref(t)
}

# A reference with another nested in it (${U:+${V}}0) is one word to BuildKit, but _word_tokens
# ends it at the inner "}": its operator's word would be cut short (${V) and a stray "}" left as
# text after it ("}0", which no rule reads as root or as a URL). So it is not expanded: the word
# keeps it as written, and each rule reads the "$" left in it as unresolved (fail-closed).
_nested_ref(t) if regex.match(`^\$\{[^}]*\$\{`, t)

# A partly expanded word is a list of [index, text] segments, each to be read at the
# instruction its text was written in. One step expands the first reference, in any segment,
# that has values, into one word per value; a word with none left is returned as it is.
_expandable(segs) := {[p, k] |
	some p, [j, text] in segs
	some k, t in _word_tokens(text)
	count(_token_choices(t, j)) > 0
}

_step(segs) := {array.concat(array.concat(array.slice(segs, 0, p), [[j, concat("", array.slice(toks, 0, k))], c, [j, concat("", array.slice(toks, k + 1, count(toks)))]]), array.slice(segs, p + 1, count(segs))) |
	[p, k] := min(_expandable(segs))
	[j, text] := segs[p]
	toks := _word_tokens(text)
	some c in _token_choices(toks[k], j)
} if count(_expandable(segs)) > 0

_step(segs) := {segs} if count(_expandable(segs)) == 0

_steps(words) := {w | some segs in words; some w in _step(segs)}

# Every value word s, read at instruction i, can take: each reference expanded, wherever it
# sits in the word, into every ARG default and ENV value its instruction can see, and so on
# through their own references, up to eight in all (USER r${X} with ARG X=oot gives "root";
# ENV U=${A} with ARG A=0 gives "0"). A result that still contains "$" has a part this file
# does not set (or a chain longer than eight); each rule decides whether that fails closed.
expand_word(s, i) := {concat("", [text | some [_, text] in segs]) | some segs in expand_segments(s, i)}

# The same values as lists of [index, text] segments: a reference left in a value was written
# at its segment's index (ENV NB_UID=${NB_UID} leaves the ${NB_UID} it read, written at the ENV).
expand_segments(s, i) := _steps(_steps(_steps(_steps(_steps(_steps(_steps(_steps({[[i, s]]}))))))))
