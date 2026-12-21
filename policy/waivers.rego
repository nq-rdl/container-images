package main

import data.helpers

# Waiver register for the IS18 / DES / Essential Eight Containerfile rules
# (docs/is18-controls.md).
#
# Keyed by rule id, then by the image's final-stage org.opencontainers.image.title label,
# which the [image_title] rule below ties to its images/<name>/ directory. Each value is the
# GitHub issue that removes the waiver; the entry is deleted the moment that work lands.
# An addition here is a policy change and is reviewed as one, like non_ubi_base_exceptions
# in base_image.rego. Any change touches three places in one commit: this map, its snapshot
# in waivers_test.rego (test_policy_waivers_snapshot fails until it matches), and the
# human-readable register in docs/is18-controls.md.
#
#   #116  run the jamovi chain as non-root (no USER in the final stage today)
#   #117  run the StarRocks images as non-root (be/cn/fe end on USER root for the
#         StarRocks Operator; allin1 sets no USER)
policy_waivers := {"nonroot_user": {
	"jamovi-deps-ubi9": "#116",
	"jamovi-ubi9": "#116",
	"r-base-ubi9": "#116",
	"starrocks-allin1-ubi9": "#117",
	"starrocks-be-ubi9": "#117",
	"starrocks-cn-ubi9": "#117",
	"starrocks-fe-ubi9": "#117",
}}

_title_key := "org.opencontainers.image.title"

# Title values set in the final stage, in file order. LABEL values arrive as
# [key, value, sep] triples (sep is "=" or "" for the legacy `LABEL key value` form), so only
# every third slot is a key. Builder-stage labels never reach the image and are ignored.
_final_stage_titles := [trim(instr.Value[j + 1], "\"'") |
	some i, instr in input
	i >= helpers.final_stage_start
	instr.Cmd == "label"
	some j, key in instr.Value
	j % 3 == 0
	key == _title_key
]

# The last title wins, as in Docker. No final-stage title leaves image_title undefined, so
# nothing is waived (fail-closed).
image_title := _final_stage_titles[count(_final_stage_titles) - 1]

waived(rule) if policy_waivers[rule][image_title]

# [image_title] For a catalog image (images/<name>/Containerfile) the final-stage title must
# be <name>. Waivers are keyed on the title, so without this a Containerfile copied to a new
# directory that kept a waived title would carry the waiver with it. conftest exposes the
# tested file's directory as data.conftest.file.dir; outside images/<name>/ (test fixtures,
# ad-hoc runs) there is nothing to compare with and the rule does not apply. It is not
# waivable: it guards the waiver key itself.
_image_dir_name := m[0][1] if {
	m := regex.find_all_string_submatch_n(`(?:^|/)images/([^/]+)/?$`, data.conftest.file.dir, 1)
	count(m) == 1
}

default _shown_title := "<none>"

_shown_title := image_title

deny contains msg if {
	name := _image_dir_name
	not image_title == name
	msg := sprintf("[image_title] Final stage org.opencontainers.image.title must be %q, the image directory name, got: %s; policy waivers are keyed on it", [name, _shown_title])
}
