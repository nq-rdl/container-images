package main

import data.helpers

# [nonroot_user] Essential Eight "Restrict administrative privileges": an image must not run
# as root. The final stage has to end on an explicit, non-root USER.
#
# - Only the final stage counts: a USER in a builder stage never reaches the image.
# - Chained images (FROM ${BASE_CONTAINER}) must restate USER even when the parent already
#   ends on a non-root one, because conftest sees one Containerfile at a time.
# - USER is read as BuildKit reads it, as one shell word: quotes and backslash escapes come off
#   (USER "0":"0" and USER 'root' are root), and a variable is resolved from the ARG defaults
#   and ENV values the final stage can see (helpers.expand_word). If any value it can take is
#   root, it is denied. A backtick counts as an escape too, for a "# escape=`" directive the
#   parser does not report (USER r`oot; helpers.shell_words).
# - Every reference is expanded, wherever it sits (USER r${X} with ARG X=oot is root) and
#   through chains of ARG and ENV values, each read where it was written.
# - A variable this file does not set can still have a value from the base image (every UBI
#   image sets container and PATH), so ${N:+w} reads as "" and as w, and ${N:-w} as w and as N
#   (helpers.expand_word): USER ${container:+r}oot is root.
# - A variable this file sets is set even to "", and each form reads it as BuildKit does: after
#   ARG U= (or ENV U=, U="", a global ARG U= the stage redeclares with no default, or a
#   reference to an empty value), ${U:+w} and ${U-w} are "" and ${U+w} and ${U:-w} are w, so
#   USER ${U:+1001}0 is root. One that can be empty or not is read both ways (fail-closed). A
#   value with a "$" in single quotes or after an escape character keeps it as text and is not
#   empty (ENV U='$X' then USER ${U:+r}oot is root).
# - A reference nested in another (USER ${U:+${V}}0) is left as written, so USER is denied as
#   unresolved (fail-closed; helpers._nested_ref).
# - A variable this file does not set: in a final stage built FROM a UBI image it is empty or a
#   --build-arg, either of which can be root, so it is denied (fail-closed). In a chained image
#   (FROM ${BASE_CONTAINER} or ghcr.io/nq-rdl/...) the parent's ENV, which conftest cannot see,
#   can set it (NB_UID in the notebook chain). That is accepted only when the user part is
#   exactly one bare reference ($NAME or ${NAME}) to a variable the final stage had not
#   declared where that reference was written, so that only the parent can set it: USER
#   ${NB_UID}, or a no-op re-export ENV NB_UID=${NB_UID} then USER ${NB_UID} (the ENV reads
#   the parent's NB_UID). Text around it (r${NB_UID}), a second reference, or an ARG without a
#   default before it (a --build-arg sets it) is denied (fail-closed).
# - Limitation: a --build-arg that overrides a non-root ARG default is not seen.
# - Waivers: policy_waivers["nonroot_user"] in waivers.rego. A waived image that already
#   ends on a non-root USER gets a stale-waiver warning.
#
# A static guardrail against a misconfigured USER, not a sandbox: the image's runtime user is
# also the deployment's runAsNonRoot (docs/is18-controls.md, "Threat model" and its residual
# limits).

_final_users := [[i, instr.Value[0]] |
	some i, instr in input
	i > helpers.final_stage_start
	instr.Cmd == "user"
]

_final_user_at := _final_users[count(_final_users) - 1]

final_user := _final_user_at[1]

# The values the final USER can take, quotes removed (with either escape character) and every
# reference expanded, as [index, text] segments (helpers.expand_segments) and as strings.
_final_user_expansions := {segs |
	some w in helpers.shell_words(final_user)
	some segs in helpers.expand_segments(w, _final_user_at[0])
}

_joined(segs) := concat("", [t | some [_, t] in segs])

_final_user_values := {_joined(segs) | some segs in _final_user_expansions}

# The user part of user[:group]: up to the first ":" outside ${...}.
_user_part(s) := regex.find_n(`^(?:\$\{[^}]*\}|[^:])*`, s, 1)[0]

# root by name or UID 0 (including 00, and +0 or -0: runc parses a numeric user with Go's
# strconv.Atoi, which takes a sign). An empty user part keeps the default user, root.
_is_root_part(p) if regex.match(`^(?:root|[+-]?0*)$`, p)

_final_user_root if {
	some w in _final_user_values
	p := _user_part(w)
	not contains(p, "$")
	_is_root_part(p)
}

_final_from := input[helpers.final_stage_start].Value[0]

# The chained forms base_image.rego accepts: the parent is one of this repository's images.
_inherits_parent_env if startswith(_final_from, "ghcr.io/nq-rdl/")

_inherits_parent_env if _final_from == "${BASE_CONTAINER}"

# A value whose user part only the parent image's ENV can set: one bare reference to a variable
# the final stage had not declared where the reference was written (the index of the first
# segment that holds a "$", which is where the user part's reference sits).
_parent_sets(segs) if {
	_inherits_parent_env
	p := _user_part(_joined(segs))
	r := helpers.lead_ref(p)
	r[3] == p
	r[1] == ""
	j := [k | some [k, t] in segs; contains(t, "$")][0]
	not helpers.declared_at(r[0], j)
}

_final_user_unresolved if {
	not _final_user_root
	some segs in _final_user_expansions
	contains(_user_part(_joined(segs)), "$")
	not _parent_sets(segs)
}

deny contains msg if {
	not final_user
	not waived("nonroot_user")
	msg := "[nonroot_user] Final stage sets no USER, so the image runs as root; add a non-root USER (E8: restrict administrative privileges)"
}

deny contains msg if {
	_final_user_root
	not contains(final_user, "$")
	not waived("nonroot_user")
	msg := sprintf("[nonroot_user] Final stage USER must not be root, got: %s (E8: restrict administrative privileges)", [final_user])
}

deny contains msg if {
	_final_user_root
	contains(final_user, "$")
	not waived("nonroot_user")
	msg := sprintf("[nonroot_user] Final stage USER must not be root, got: %s, which can expand to root (E8: restrict administrative privileges)", [final_user])
}

deny contains msg if {
	_final_user_unresolved
	not waived("nonroot_user")
	msg := sprintf("[nonroot_user] Final stage USER %s is not set to a non-root user in this file (a variable it uses has no value here, so the build can make it root); give it a non-root ARG default or ENV value, or use a literal UID (E8: restrict administrative privileges)", [final_user])
}

warn contains msg if {
	waived("nonroot_user")
	final_user
	not _final_user_root
	not _final_user_unresolved
	msg := sprintf("[nonroot_user] Stale waiver: %s already ends on USER %s; delete it from policy_waivers in policy/waivers.rego", [image_title, final_user])
}
