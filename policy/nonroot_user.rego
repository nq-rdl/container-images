package main

import data.helpers

# [nonroot_user] Essential Eight "Restrict administrative privileges": an image must not run
# as root. The final stage has to end on an explicit, non-root USER.
#
# - Only the final stage counts: a USER in a builder stage never reaches the image.
# - Chained images (FROM ${BASE_CONTAINER}) must restate USER even when the parent already
#   ends on a non-root one, because conftest sees one Containerfile at a time.
# - Limitation: a variable USER (${NB_UID}) is accepted unresolved.
# - Waivers: policy_waivers["nonroot_user"] in waivers.rego. A waived image that already
#   ends on a non-root USER gets a stale-waiver warning.

_final_users := [instr.Value[0] |
	some i, instr in input
	i > helpers.final_stage_start
	instr.Cmd == "user"
]

final_user := _final_users[count(_final_users) - 1]

# root by name or UID 0 (including 00), with or without a group.
_is_root_user(u) if regex.match(`^(?:root|0+)(?::|$)`, u)

deny contains msg if {
	not final_user
	not waived("nonroot_user")
	msg := "[nonroot_user] Final stage sets no USER, so the image runs as root; add a non-root USER (E8: restrict administrative privileges)"
}

deny contains msg if {
	_is_root_user(final_user)
	not waived("nonroot_user")
	msg := sprintf("[nonroot_user] Final stage USER must not be root, got: %s (E8: restrict administrative privileges)", [final_user])
}

warn contains msg if {
	waived("nonroot_user")
	final_user
	not _is_root_user(final_user)
	msg := sprintf("[nonroot_user] Stale waiver: %s already ends on USER %s; delete it from policy_waivers in policy/waivers.rego", [image_title, final_user])
}
