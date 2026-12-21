package main

# Tests for policy/nonroot_user.rego. conftest aggregates every `deny` in package main, so
# each test keeps only the messages of the rule under test (the "[nonroot_user]" prefix),
# as base_image_test.rego does with "Final FROM".

_nr(msgs) := {m | some m in msgs; startswith(m, "[nonroot_user]")}

_from_ubi := {"Cmd": "from", "Value": ["registry.access.redhat.com/ubi9/ubi:9.8@sha256:abc"]}

_user(u) := {"Cmd": "user", "Value": [u]}

_title(t) := {"Cmd": "label", "Value": ["org.opencontainers.image.title", sprintf("%q", [t]), "="]}

test_denies_missing_user if {
	count(_nr(deny)) == 1 with input as [_from_ubi, _title("x-ubi9")]
}

test_denies_explicit_root_forms if {
	every u in ["root", "0", "0:0", "root:root", "root:1001", "00"] {
		count(_nr(deny)) == 1 with input as [_from_ubi, _user(u)]
	}
}

# Only the last USER of the final stage decides who the image runs as.
test_denies_root_after_nonroot if {
	count(_nr(deny)) == 1 with input as [_from_ubi, _user("1001"), _user("root")]
}

# A USER in a builder stage does not carry over to the final stage.
test_denies_builder_only_user if {
	count(_nr(deny)) == 1 with input as [
		{"Cmd": "from", "Value": ["registry.access.redhat.com/ubi9/ubi:9.8@sha256:abc", "AS", "build"]},
		_user("1001"),
		{"Cmd": "from", "Value": ["registry.access.redhat.com/ubi9/ubi-micro:9.8@sha256:abc"]},
	]
}

# Chained images (FROM ${BASE_CONTAINER}) must restate USER: conftest sees one file at a
# time and cannot see the parent's USER.
test_denies_chained_child_without_user if {
	count(_nr(deny)) == 1 with input as [
		{"Cmd": "arg", "Value": ["BASE_CONTAINER=ghcr.io/nq-rdl/base-notebook-ubi9:1.0.0@sha256:abc"]},
		{"Cmd": "from", "Value": ["${BASE_CONTAINER}"]},
	]
}

test_allows_nonroot_final_user if {
	every u in ["1001", "1001:0", "spark", "rootless", "10", "\"1001\"", "'spark':'0'"] {
		count(_nr(deny)) == 0 with input as [_from_ubi, _user("root"), _user(u)]
	}
}

# BuildKit expands USER as one shell word before it looks the user up: quotes and backslash
# escapes come off, so each of these runs as root. An empty user part keeps the default, root,
# and runc reads a numeric user with strconv.Atoi, which takes a sign (+0 and -0 are UID 0).
test_denies_quoted_and_escaped_root_forms if {
	every u in ["\"root\"", "'0'", "\"0\":\"0\"", "'root':'root'", "\"root:1001\"", "r\\oot", "\"0\"0", "\"\"", ":0", "+0", "-0:0", "\"+00\""] {
		count(_nr(deny)) == 1 with input as [_from_ubi, _user(u)]
	}
}

# A "# escape=`" directive makes the backtick BuildKit's escape character in USER, ARG and ENV
# words (USER r`oot builds Config.User=root). The parser output does not show the directive,
# and a backtick has no other meaning in a user name, so a word is read both ways.
test_denies_root_escaped_with_a_backtick if {
	every fixture in [
		[_from_ubi, _user("r`oot")],
		[_from_ubi, _user("`0")],
		[_from_ubi, _user("`r`o`o`t:`0")],
		[_from_ubi, {"Cmd": "arg", "Value": ["U=r`oot"]}, _user("${U}")],
		[_from_ubi, {"Cmd": "env", "Value": ["U", "`0`0", "="]}, _user("${U}")],
	] {
		count(_nr(deny)) == 1 with input as fixture
	}
	_nr(deny) == {"[nonroot_user] Final stage USER must not be root, got: r`oot (E8: restrict administrative privileges)"} with input as [_from_ubi, _user("r`oot")]

	# Inside double quotes, BuildKit keeps a backtick before anything but " $ and itself.
	count(_nr(deny)) == 0 with input as [_from_ubi, _user("\"`0\"")]
}

_nr_arg(v) := {"Cmd": "arg", "Value": [v]}

_nr_env(name, value) := {"Cmd": "env", "Value": [name, value, "="]}

_from_chained := {"Cmd": "from", "Value": ["${BASE_CONTAINER}"]}

_base_arg := _nr_arg("BASE_CONTAINER=ghcr.io/nq-rdl/base-notebook-ubi9:1.0.0@sha256:abc")

# A variable USER is resolved from the ARG defaults and ENV values its stage can see (global
# ARG defaults only through an ARG the stage redeclares with no default), following references
# between them.
test_denies_variable_that_resolves_to_root if {
	every fixture in [
		[_from_ubi, _nr_arg("U=root"), _user("${U}")],
		[_from_ubi, _nr_arg("U=0"), _user("$U")],
		[_from_ubi, _nr_arg("U=\"0\""), _user("${U}:${U}")],
		[_from_ubi, _nr_env("U", "root"), _user("\"${U}\"")],
		[_from_ubi, _nr_arg("A=root"), _nr_env("U", "${A}"), _user("${U}")],
		[_from_ubi, _nr_arg("A=0"), _nr_env("U", "${A}:0"), _user("${U}")],
		[_nr_arg("U=root"), _from_ubi, _nr_arg("U"), _user("${U}")],
		[_from_ubi, _user("${U:-0}")],
		[_from_ubi, _nr_arg("U=1001"), _nr_arg("U=root"), _user("${U}")],
		[_base_arg, _from_chained, _nr_arg("U=root"), _user("${U}")],
	] {
		count(_nr(deny)) == 1 with input as fixture
	}
}

# A UBI-based final stage inherits no such variable, so one this file does not set is empty
# or a --build-arg, either of which can be root: denied (fail-closed).
test_denies_variable_unset_in_the_stage if {
	every fixture in [
		[_from_ubi, _user("${U}")],
		[_from_ubi, _nr_arg("U"), _user("${U}")],
		[_nr_arg("U=1001"), _from_ubi, _user("${U}")],
		[_from_ubi, _user("${U}"), _nr_arg("U=1001")],
		[{"Cmd": "from", "Value": ["registry.access.redhat.com/ubi9/ubi:9.8@sha256:abc", "AS", "build"]}, _nr_arg("U=1001"), _from_ubi, _user("${U}")],
		[_from_ubi, _nr_arg("U=1001"), _user("${U}${V}")],
		[_from_ubi, _nr_arg("A=${B}"), _nr_arg("B=${A}"), _user("${A}")],
	] {
		count(_nr(deny)) == 1 with input as fixture
	}
}

test_allows_variable_that_resolves_to_nonroot if {
	every fixture in [
		# docker-stacks-foundation-ubi9: ENV NB_UID=${NB_UID} refers back to the ARG.
		[_from_ubi, _nr_arg("NB_UID=\"1000\""), _nr_env("NB_UID", "${NB_UID}"), _user("${NB_UID}")],
		[_from_ubi, _nr_arg("SPARK_UID=185"), _nr_arg("SPARK_GID=185"), _user("${SPARK_UID}:${SPARK_GID}")],
		[_nr_arg("U=1001"), _from_ubi, _nr_arg("U"), _user("${U}")],
		[_from_ubi, _nr_arg("U=1001"), _user("${U}:0")],
		[_from_ubi, _nr_arg("U=1001"), _user("x${U}")],
	] {
		count(_nr(deny)) == 0 with input as fixture
	}
}

# A variable this file does not set can still be set by the base image or a parent stage (every
# UBI image sets container and PATH), so ${N:+w} and ${N+w} can give "" or w, and ${N:-w} and
# ${N-w} can give w or N's own value, which only the parent knows (fail-closed). BuildKit gives
# Config.User=root for USER ${container:+r}oot FROM a UBI image.
test_unset_variable_expands_both_ways if {
	every fixture in [
		[_from_ubi, _user("${container:+r}oot")],
		[_from_ubi, _user("${container+r}oot")],
		[_from_ubi, _nr_env("R", "${PATH:+r}"), _user("${R}oot")],
		[_from_ubi, _user("${HOME:+0}")],
		[_from_ubi, _user("${U:-1001}")],
		[_from_ubi, _user("${U-1001}")],
		[_from_ubi, _nr_arg("U"), _user("${U:-1001}")],
		[_base_arg, _from_chained, _user("${NB_UID:+0}")],
		[_base_arg, _from_chained, _nr_arg("NB_UID"), _user("${NB_UID:-1000}")],
	] {
		count(_nr(deny)) == 1 with input as fixture
	}

	# In a chained image ${NB_UID:-1000} is the parent's NB_UID or 1000, like a bare ${NB_UID}.
	count(_nr(deny)) == 0 with input as [_base_arg, _from_chained, _user("${NB_UID:-1000}")]
	count(_nr(deny)) == 0 with input as [_base_arg, _from_chained, _nr_env("NB_UID", "${NB_UID:-1000}"), _user("${NB_UID}")]

	# A variable the stage sets is read from its values.
	count(_nr(deny)) == 0 with input as [_from_ubi, _nr_arg("U=1001"), _user("${U:+1001}")]
	count(_nr(deny)) == 0 with input as [_from_ubi, _nr_arg("U=1001"), _user("${U:-1002}")]
}

# A variable the file sets to the empty string is set and empty, however the empty value is
# written (U=, U="", U=''), in an ARG or an ENV, a global ARG U= the stage redeclares with no
# default, or at the end of a chain of references. BuildKit (Docker 29.9, buildx 0.39) then
# reads ${U:+w} as "" and ${U-w} as "", but ${U+w} and ${U:-w} as w: after ARG U=, USER
# ${U:+1001}0 and USER ${U-1001}0 build Config.User=0, USER ${U+1001}0 and USER ${U:-1001}0
# build 10010.
_empty_u := [
	[_from_ubi, _nr_arg("U=")],
	[_from_ubi, _nr_env("U", "")],
	[_from_ubi, _nr_arg("U=\"\"")],
	[_from_ubi, _nr_arg("U=''")],
	[_from_ubi, _nr_env("U", "\"\"")],
	[_nr_arg("U="), _from_ubi, _nr_arg("U")],
	[_from_ubi, _nr_arg("E="), _nr_arg("U=${E}")],
	[_from_ubi, _nr_env("E", "''"), _nr_arg("F=${E}${E}"), _nr_env("U", "$F")],
	[_base_arg, _from_chained, _nr_arg("U=")],
]

test_empty_value_denies_colon_plus_and_minus if {
	every pre in _empty_u {
		every u in ["${U:+1001}0", "${U-1001}0"] {
			count(_nr(deny)) == 1 with input as array.concat(pre, [_user(u)])
		}
	}
	_nr(deny) == {"[nonroot_user] Final stage USER must not be root, got: ${U:+1001}0, which can expand to root (E8: restrict administrative privileges)"} with input as [_from_ubi, _nr_arg("U="), _user("${U:+1001}0")]
}

test_empty_value_allows_plus_and_colon_minus if {
	every pre in _empty_u {
		every u in ["${U+1001}0", "${U:-1001}0"] {
			count(_nr(deny)) == 0 with input as array.concat(pre, [_user(u)])
		}
	}
}

# A variable that can be empty or not (two values, or a value whose own references can be
# either) gives both readings (fail-closed); one that cannot be empty gives only its own. A
# value with a "$" this file does not read, or a reference nested in another, can be either:
# BuildKit reads ARG U=$1 and ARG U=${A:-${B}} with A and B empty as "" (Config.User=0 for
# USER ${U:+1001}0).
test_empty_or_nonempty_value_expands_both_ways if {
	every pre in [
		[_from_ubi, _nr_arg("U="), _nr_arg("U=x")],
		[_from_ubi, _nr_env("U", "x"), _nr_env("U", "")],
		[_from_ubi, _nr_arg("U=${PATH:+x}")],
		[_from_ubi, _nr_arg("E"), _nr_arg("U=${E}")],
		[_from_ubi, _nr_arg("U=$1")],
		[_from_ubi, _nr_arg("A="), _nr_arg("B="), _nr_arg("U=${A:-${B}}")],
		[_from_ubi, _nr_arg("A="), _nr_arg("U=x${A:-$1}"), _nr_arg("V=${A:-$1}"), _nr_env("U", "${V}")],
	] {
		every u in ["${U:+1001}0", "${U-1001}0"] {
			count(_nr(deny)) == 1 with input as array.concat(pre, [_user(u)])
		}
	}
}

test_nonempty_value_expands_one_way if {
	every pre in [
		[_from_ubi, _nr_arg("U=x")],
		[_from_ubi, _nr_arg("E=x"), _nr_arg("U=${E}")],
		[_from_ubi, _nr_arg("E="), _nr_env("U", "${E}x")],
		[_from_ubi, _nr_arg("E="), _nr_env("U", "${E:-x}")],
		[_from_ubi, _nr_arg("E=x"), _nr_env("U", "${E:+y}")],
	] {
		every u in ["${U:+1001}0", "${U-1001}0", "${U+1001}0"] {
			count(_nr(deny)) == 0 with input as array.concat(pre, [_user(u)])
		}
	}

	# A set variable never reads as ${U-w}'s w, nor an empty one as ${U:+w}'s.
	count(_nr(deny)) == 0 with input as [_from_ubi, _nr_env("U", "1001"), _user("${U-0}")]
	count(_nr(deny)) == 0 with input as [_from_ubi, _nr_arg("U="), _user("${U:+r}oot")]
}

# A reference nested in another (${U:+${V}}) is one word to BuildKit, but the tokenizer would
# end the outer reference at the inner "}" and leave a stray "}" as text, so it is left as
# written and USER is denied (fail-closed). BuildKit gives Config.User=0 for USER ${U:+${V}}0
# and USER ${U-${V}}0 after ARG U= (root for ${U-${V}}root), "" for USER ${U:+${V:-0}}, and 0
# for USER ${U:-${V}} after ARG U=0 and for USER ${U} after ARG A=0 and ARG U=${A:-${B}}.
test_nested_reference_in_user_fails_closed if {
	every fixture in [
		[_from_ubi, _nr_arg("U="), _user("${U:+${V}}0")],
		[_from_ubi, _nr_arg("U="), _user("${U-${V}}0")],
		[_from_ubi, _nr_arg("U="), _user("${U-${V}}root")],
		[_from_ubi, _nr_env("U", ""), _user("${U:+${V}}0")],
		[_from_ubi, _nr_arg("U=\"\""), _user("${U:+${V:-1001}}0")],
		[_from_ubi, _nr_arg("U="), _user("${U:+${V:-0}}")],
		[_from_ubi, _nr_arg("U=0"), _user("${U:-${V}}")],
		[_from_ubi, _nr_arg("U=0"), _user("${U:?${V}}")],
		[_base_arg, _from_chained, _nr_arg("U="), _user("${U:+${NB_UID}}")],
	] {
		count(_nr(deny)) == 1 with input as fixture
	}
}

test_nested_reference_in_value_fails_closed if {
	every fixture in [
		[_from_ubi, _nr_arg("A=0"), _nr_arg("U=${A:-${B}}"), _user("${U}")],
		[_from_ubi, _nr_arg("A="), _nr_env("U", "${A:+${B}}0"), _user("${U}")],
		[_from_ubi, _nr_arg("A="), _nr_arg("U=${A-${B}}root"), _user("$U")],
	] {
		count(_nr(deny)) == 1 with input as fixture
	}
}

# A "$" in single quotes, or after an escape character, is text to BuildKit, so a value that
# holds one is never empty, though its quotes or escape come off and the rest reads as a
# reference. After ARG X=, ENV U='${X}' (or '$X', \$X, "\$X") then USER ${U:+r}oot builds
# Config.User=root.
test_literal_dollar_value_is_not_empty if {
	every pre in [
		[_from_ubi, _nr_arg("X="), _nr_env("U", "'${X}'")],
		[_from_ubi, _nr_arg("X="), _nr_env("U", "'$X'")],
		[_from_ubi, _nr_arg("X="), _nr_arg("U='$X'")],
		[_from_ubi, _nr_arg("X="), _nr_env("U", "\\$X")],
		[_from_ubi, _nr_arg("X="), _nr_arg("U=\"\\$X\"")],
		[_from_ubi, _nr_arg("X="), _nr_arg("V='$X'"), _nr_env("U", "${V}")],
	] {
		count(_nr(deny)) == 1 with input as array.concat(pre, [_user("${U:+r}oot")])
	}
}

# A global ARG default reaches a stage only through an ARG there that has no default: BuildKit
# takes the stage's own default otherwise. After a global ARG U= and ARG U=x in the stage, USER
# ${U:+1001} builds Config.User=1001; a later bare ARG U reads the global "" again (User "").
test_global_default_only_through_a_bare_redeclaration if {
	count(_nr(deny)) == 0 with input as [_nr_arg("U="), _from_ubi, _nr_arg("U=x"), _user("${U:+1001}")]
	count(_nr(deny)) == 0 with input as [_nr_arg("U=0"), _from_ubi, _nr_arg("U=1001"), _user("${U}")]
	count(_nr(deny)) == 1 with input as [_nr_arg("U="), _from_ubi, _nr_arg("U=x"), _nr_arg("U"), _user("${U:+1001}")]
	count(_nr(deny)) == 1 with input as [_nr_arg("U=0"), _from_ubi, _nr_arg("U=1001"), _nr_arg("U"), _user("${U}")]
}

# A chained image's variables can come from the parent's ENV (NB_UID in the notebook chain),
# which conftest cannot see: one this file does not set is accepted there.
test_allows_parent_variable_in_chained_image if {
	every from in ["${BASE_CONTAINER}", "ghcr.io/nq-rdl/base-notebook-ubi9:1.0.0@sha256:abc"] {
		count(_nr(deny)) == 0 with input as [_base_arg, {"Cmd": "from", "Value": [from]}, _user("${NB_UID}")]
	}
}

# Every reference in USER is expanded, wherever it sits in the word and however long the chain
# of ARG and ENV values behind it: a real BuildKit build gives Config.User=root for USER r${X}
# with ARG X=oot, and for a four-deep ARG chain. That holds in a chained image too.
test_denies_root_built_from_any_reference if {
	every pre in [[_from_ubi], [_base_arg, _from_chained]] {
		every tail in [
			[_nr_arg("X=oot"), _user("r${X}")],
			[_nr_arg("A=ro"), _nr_arg("B=ot"), _user("${A}${B}")],
			[_nr_arg("A=root"), _nr_arg("B=${A}"), _nr_arg("C=${B}"), _nr_arg("D=${C}"), _user("${D}")],
			[_nr_arg("A=0"), _nr_arg("B=${A}"), _nr_arg("C=${B}"), _nr_arg("D=${C}"), _nr_arg("E=${D}"), _nr_env("F", "${E}"), _user("${F}:${F}")],
			[_nr_arg("Z=0"), _user("0${Z}")],
			[_nr_arg("Z=0"), _user("+${Z}")],
			[_nr_arg("R=r"), _nr_env("U", "${R}oo${T}"), _nr_arg("T=t"), _user("${U}t")],
			[_nr_env("P", "0"), _user("${NB_UID:-$P}")],
		] {
			count(_nr(deny)) == 1 with input as array.concat(pre, tail)
		}
	}
	_nr(deny) == {"[nonroot_user] Final stage USER must not be root, got: r${X}, which can expand to root (E8: restrict administrative privileges)"} with input as [_base_arg, _from_chained, _nr_arg("X=oot"), _user("r${X}")]
}

# Each reference is resolved where it was written: ENV U=${A} reads A as it was at that ENV, not
# at the USER, so a later ARG A=root does not change it.
test_resolves_each_reference_where_it_was_written if {
	count(_nr(deny)) == 0 with input as [_from_ubi, _nr_arg("A=1001"), _nr_env("U", "${A}"), _nr_arg("A=root"), _user("${U}")]
	count(_nr(deny)) == 0 with input as [_from_ubi, _nr_arg("A=1001"), _nr_env("U", "${A}"), _nr_arg("B=${U}"), _user("${B}")]
	count(_nr(deny)) == 0 with input as [_from_ubi, _nr_arg("A=10"), _nr_arg("B=01"), _user("${A}${B}")]
	count(_nr(deny)) == 0 with input as [_from_ubi, _nr_arg("X=park"), _user("s${X}")]
}

# In a chained image, only a USER that is exactly one reference to a variable the final stage
# does not declare can come from the parent's ENV. Text around it, a second reference, or an
# ARG with no default (a --build-arg sets it) leaves the user to this build: fail-closed.
test_chained_image_accepts_only_a_bare_parent_variable if {
	every tail in [
		[_user("r${NB_UID}")],
		[_user("${NB_UID}0")],
		[_user("${NB_UID}${NB_GID}")],
		[_nr_arg("NB_UID"), _user("${NB_UID}")],
		[_nr_arg("X"), _nr_env("U", "${X}"), _user("${U}")],
		[_user("${NB_UID#x}")],
		[_nr_arg("NB_UID"), _nr_env("NB_UID", "${NB_UID}"), _user("${NB_UID}")],
		[_nr_env("NB_UID", "r${NB_UID}"), _user("${NB_UID}")],
	] {
		count(_nr(deny)) == 1 with input as array.concat([_base_arg, _from_chained], tail)
	}
	every tail in [
		[_user("${NB_UID}")],
		[_user("$NB_UID")],
		[_user("\"${NB_UID}\"")],
		[_user("${NB_UID}:${NB_GID}")],
		[_user("${NB_UID}:0")],
		[_nr_env("U", "${NB_UID}"), _user("${U}")],

		# A no-op re-export: the ENV's own reference is to the parent's NB_UID, which the stage
		# had not declared where the ENV was written.
		[_nr_env("NB_UID", "${NB_UID}"), _user("${NB_UID}")],
		[_nr_env("NB_UID", "${NB_UID}"), _nr_env("U", "${NB_UID}"), _user("${U}:0")],
	] {
		count(_nr(deny)) == 0 with input as array.concat([_base_arg, _from_chained], tail)
	}

	# Not in a UBI-based stage, where no parent sets it: there the re-export is empty.
	count(_nr(deny)) == 1 with input as [_from_ubi, _nr_env("NB_UID", "${NB_UID}"), _user("${NB_UID}")]

	# A builder stage's ARG is not visible in the final stage, so it does not count.
	count(_nr(deny)) == 0 with input as [
		_base_arg,
		{"Cmd": "from", "Value": ["${BASE_CONTAINER}", "AS", "build"]},
		_nr_arg("NB_UID=0"),
		_from_chained,
		_user("${NB_UID}"),
	]
}

test_variable_user_messages if {
	_nr(deny) == {"[nonroot_user] Final stage USER must not be root, got: ${U}, which can expand to root (E8: restrict administrative privileges)"} with input as [_from_ubi, _nr_arg("U=root"), _user("${U}")]
	_nr(deny) == {"[nonroot_user] Final stage USER ${U} is not set to a non-root user in this file (a variable it uses has no value here, so the build can make it root); give it a non-root ARG default or ENV value, or use a literal UID (E8: restrict administrative privileges)"} with input as [_from_ubi, _user("${U}")]
}

test_waiver_suppresses_root_user if {
	count(_nr(deny)) == 0 with input as [_from_ubi, _title("starrocks-be-ubi9"), _user("root")]
}

test_waiver_suppresses_missing_user if {
	count(_nr(deny)) == 0 with input as [_from_ubi, _title("r-base-ubi9")]
}

# The waiver is keyed on the full title, not a prefix.
test_waiver_not_inherited_by_lookalike if {
	count(_nr(deny)) == 1 with input as [_from_ubi, _title("starrocks-be-ubi9-fork"), _user("root")]
}

# Fail-closed: a waived title set only in a builder stage waives nothing.
test_waiver_needs_final_stage_title if {
	count(_nr(deny)) == 1 with input as [
		{"Cmd": "from", "Value": ["registry.access.redhat.com/ubi9/ubi:9.8@sha256:abc", "AS", "build"]},
		_title("starrocks-be-ubi9"),
		_from_ubi,
		_user("root"),
	]
}

test_stale_waiver_warns if {
	warnings := {m | some m in warn; startswith(m, "[nonroot_user] Stale waiver")} with input as [
		_from_ubi,
		_title("r-base-ubi9"),
		_user("1001"),
	]
	count(warnings) == 1
}

test_no_stale_warning_while_waiver_is_needed if {
	count(_nr(warn)) == 0 with input as [_from_ubi, _title("starrocks-be-ubi9"), _user("root")]
	count(_nr(warn)) == 0 with input as [_from_ubi, _title("r-base-ubi9")]
	count(_nr(warn)) == 0 with input as [_from_ubi, _title("starrocks-be-ubi9"), _user("\"0\"")]
	count(_nr(warn)) == 0 with input as [_from_ubi, _title("starrocks-be-ubi9"), _user("${U}")]
}
