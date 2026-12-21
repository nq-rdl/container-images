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
# BuildKit reads USER, and ADD and COPY sources, as shell words: quotes come off, a backslash
# outside single quotes escapes the next character, and $NAME / ${NAME} references take the
# ARG and ENV values in scope. The dockerfile parser hands rules the text as written. These
# helpers model that much for the rules that must see through it, and no more: they are not
# a shell.

# A word with its quotes and backslash escapes removed; references are left as written. Inside
# double quotes the text is kept as is (\" stays \").
shell_word(s) := regex.replace(s, `'([^']*)'|"((?:[^"\\]|\\.)*)"|\\(.)`, "${1}${2}${3}")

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

# ARG and ENV declarations as [index, kind, name, value, has_value], values as shell words. An
# ARG without a default has value "" and has_value false. ONBUILD triggers declare nothing
# here: they run in a child build.
_declarations contains [i, "env", name, shell_word(instr.Value[j + 1]), true] if {
	some i, instr in input
	instr.Cmd == "env"
	some j, name in instr.Value
	j % 3 == 0
}

_declarations contains [i, "arg", parts[0], shell_word(concat("=", array.slice(parts, 1, count(parts)))), count(parts) > 1] if {
	some i, instr in input
	instr.Cmd == "arg"
	some v in instr.Value
	parts := split(v, "=")
}

# The values variable n can have at instruction i, as [index of the declaration, value]: every
# earlier ARG default or ENV value for n in i's stage, and the global ARG defaults for n when
# the stage redeclares ARG n. All of them, not only the last, so "can it be X" errs towards
# yes. A --build-arg override is not seen.
_values_at(n, i) := {[j, v] | some [j, _, m, v, true] in _declarations; m == n; _visible(n, j, i)}

_visible(_, j, i) if {
	j < i
	_stage_of(j) == _stage_of(i)
}

_visible(n, j, i) if {
	_stage_of(j) == -1
	_stage_of(i) != -1
	some [k, "arg", m, _, _] in _declarations
	m == n
	k < i
	_stage_of(k) == _stage_of(i)
}

# What a leading reference r at instruction i can expand to, as [index, value]. A value that
# only refers back to the same variable (ENV NB_UID=${NB_UID} reads the earlier value, which is
# already a choice) is skipped.
_ref_choices(r, i) := {[j, v] | some [j, v] in _values_at(r[0], i); not _refers_to(v, r[0])} if r[1] in {"", "?", ":?"}

_ref_choices(r, i) := {[j, v] | some [j, v] in _values_at(r[0], i); not _refers_to(v, r[0])} | {[i, r[2]]} if r[1] in {"-", ":-", "=", ":="}

_ref_choices(r, i) := {[i, r[2]]} if {
	r[1] in {"+", ":+"}
	count(_values_at(r[0], i)) > 0
}

_ref_choices(r, i) := {[i, ""]} if {
	r[1] in {"+", ":+"}
	count(_values_at(r[0], i)) == 0
}

# (A helper, not `not lead_ref(v)[0] == n`: OPA evaluates the call outside the negation, so
# an undefined lead_ref would make that expression fail rather than succeed.)
_refers_to(v, n) if lead_ref(v)[0] == n

# One step: the reference word s (at instruction i) starts with, replaced by each choice. A word
# that starts with no reference, or with one this file gives no value, is returned as it is.
_expand_step(i, s) := {[j, concat("", [v, substring(s, count(r[3]), -1)])] | some [j, v] in _ref_choices(r, i)} if {
	r := lead_ref(s)
	count(_ref_choices(r, i)) > 0
}

_expand_step(i, s) := {[i, s]} if not _expandable(i, s)

_expandable(i, s) if count(_ref_choices(lead_ref(s), i)) > 0

# Every value word s, read at instruction i, can start with: its leading reference followed
# three references deep (USER ${U} with ENV U=${A} and ARG A=0 gives "0"). A result that still
# starts with, or contains, "$" has a part this file does not set; each rule decides whether
# that fails closed.
expand_word(s, i) := {w |
	some [j1, w1] in _expand_step(i, s)
	some [j2, w2] in _expand_step(j1, w1)
	some [_, w] in _expand_step(j2, w2)
}
