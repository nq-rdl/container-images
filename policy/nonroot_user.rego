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
#   root, it is denied.
# - A variable this file does not set: in a final stage built FROM a UBI image it is empty or a
#   --build-arg, either of which can be root, so it is denied (fail-closed). In a chained image
#   (FROM ${BASE_CONTAINER} or ghcr.io/nq-rdl/...) it can come from the parent's ENV (NB_UID in
#   the notebook chain), which conftest cannot see, so it is accepted.
# - Limitation: a --build-arg that overrides a non-root ARG default is not seen.
# - Waivers: policy_waivers["nonroot_user"] in waivers.rego. A waived image that already
#   ends on a non-root USER gets a stale-waiver warning.

_final_users := [[i, instr.Value[0]] |
	some i, instr in input
	i > helpers.final_stage_start
	instr.Cmd == "user"
]

_final_user_at := _final_users[count(_final_users) - 1]

final_user := _final_user_at[1]

# The values the final USER can take, quotes removed and leading references expanded.
_final_user_values := helpers.expand_word(helpers.shell_word(final_user), _final_user_at[0])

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

# A value whose user part still holds a reference this file does not set.
_final_user_unset if {
	some w in _final_user_values
	contains(_user_part(w), "$")
}

_final_from := input[helpers.final_stage_start].Value[0]

# The chained forms base_image.rego accepts: the parent is one of this repository's images.
_inherits_parent_env if startswith(_final_from, "ghcr.io/nq-rdl/")

_inherits_parent_env if _final_from == "${BASE_CONTAINER}"

_final_user_unresolved if {
	_final_user_unset
	not _final_user_root
	not _inherits_parent_env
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
	msg := sprintf("[nonroot_user] Final stage USER must not be root, got: %s, which this file sets to root (E8: restrict administrative privileges)", [final_user])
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
