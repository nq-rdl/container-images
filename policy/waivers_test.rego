package main

# Tests for policy/waivers.rego: the waiver register, the final-stage title lookup that keys
# it, and the [image_title] check that ties the title to the image directory.

_ubi := {"Cmd": "from", "Value": ["registry.access.redhat.com/ubi9/ubi:9.8@sha256:abc"]}

_title_label(t) := {"Cmd": "label", "Value": ["org.opencontainers.image.title", t, "="]}

_it(msgs) := {m | some m in msgs; startswith(m, "[image_title]")}

# Snapshot of the waiver register.
#
# Like non_ubi_base_exceptions (base_image_test.rego), the register is security-relevant
# configuration: an over-broad entry silently switches a rule off for an image while every
# other test still passes. Pinning the exact contents, tracking references included, makes
# growing, shrinking or re-pointing it a deliberate change that a reviewer cannot miss. Update
# the register (waivers.rego), this snapshot and the register table in
# docs/is18-controls.md in the same commit.
#
# Both sides go through json.marshal on purpose. Comparing the two objects directly lets
# OPA's type checker, which knows the keys of both literals, reject any added or removed
# entry at compile time; conftest test loads *_test.rego as well, so every policy run would
# stop with a rego_type_error instead of this one test failing
# (tests/test-policy-fixtures.sh checks this).
test_policy_waivers_snapshot if {
	json.marshal(policy_waivers) == json.marshal({"nonroot_user": {
		"jamovi-deps-ubi9": "#116",
		"jamovi-ubi9": "#116",
		"r-base-ubi9": "#116",
		"starrocks-allin1-ubi9": "#117",
		"starrocks-be-ubi9": "#117",
		"starrocks-cn-ubi9": "#117",
		"starrocks-fe-ubi9": "#117",
	}})
}

# Every waiver names the GitHub issue that removes it.
test_every_waiver_has_tracking_issue if {
	every _, entries in policy_waivers {
		every _, ref in entries {
			regex.match(`^#[0-9]+$`, ref)
		}
	}
}

test_image_title_strips_quotes if {
	image_title == "x-ubi9" with input as [_ubi, _title_label("\"x-ubi9\"")]
	image_title == "y-ubi9" with input as [_ubi, _title_label("'y-ubi9'")]
	image_title == "z-ubi9" with input as [_ubi, _title_label("z-ubi9")]
}

# Legacy `LABEL key value` form: the separator slot is "".
test_image_title_legacy_label_form if {
	image_title == "x-ubi9" with input as [
		_ubi,
		{"Cmd": "label", "Value": ["org.opencontainers.image.title", "x-ubi9", ""]},
	]
}

# A title in a later key position of a multi-key LABEL.
test_image_title_multi_key_label if {
	image_title == "x-ubi9" with input as [
		_ubi,
		{"Cmd": "label", "Value": ["a", "\"1\"", "=", "org.opencontainers.image.title", "\"x-ubi9\"", "="]},
	]
}

# A value that happens to equal the key name is not a key.
test_image_title_ignores_value_positions if {
	not image_title with input as [
		_ubi,
		{"Cmd": "label", "Value": ["note", "org.opencontainers.image.title", "="]},
	]
}

# Builder-stage labels never reach the image, so only the final stage counts.
test_image_title_reads_final_stage_only if {
	image_title == "final-ubi9" with input as [
		{"Cmd": "from", "Value": ["registry.access.redhat.com/ubi9/ubi:9.8@sha256:abc", "AS", "build"]},
		_title_label("\"builder-ubi9\""),
		_ubi,
		_title_label("\"final-ubi9\""),
	]
	not image_title with input as [
		{"Cmd": "from", "Value": ["registry.access.redhat.com/ubi9/ubi:9.8@sha256:abc", "AS", "build"]},
		_title_label("\"builder-ubi9\""),
		_ubi,
	]
}

# A repeated title label does not make the lookup conflict: the last one wins, as in Docker.
test_image_title_last_label_wins if {
	image_title == "second-ubi9" with input as [_ubi, _title_label("\"first-ubi9\""), _title_label("\"second-ubi9\"")]
}

test_waived_requires_exact_title if {
	waived("nonroot_user") with input as [_ubi, _title_label("\"starrocks-be-ubi9\"")]
	not waived("nonroot_user") with input as [_ubi, _title_label("\"starrocks-be-ubi9-fork\"")]
	not waived("nonroot_user") with input as [_ubi]
}

# A waiver covers only the rule it is registered under.
test_waived_is_per_rule if {
	not waived("no_tls_bypass") with input as [_ubi, _title_label("\"starrocks-be-ubi9\"")]
}

# [image_title]: for images/<name>/Containerfile the final-stage title must be <name>, so a
# copied Containerfile cannot keep a waived title (and its waivers) under a new name.
test_image_title_must_match_image_dir if {
	count(_it(deny)) == 1 with input as [_ubi, _title_label("\"starrocks-be-ubi9\"")]
		with data.conftest.file as {"dir": "images/my-new-ubi9", "name": "Containerfile"}
}

test_image_title_matching_dir_passes if {
	count(_it(deny)) == 0 with input as [_ubi, _title_label("\"my-new-ubi9\"")]
		with data.conftest.file as {"dir": "images/my-new-ubi9", "name": "Containerfile"}
	count(_it(deny)) == 0 with input as [_ubi, _title_label("\"my-new-ubi9\"")]
		with data.conftest.file as {"dir": "/home/runner/work/container-images/images/my-new-ubi9", "name": "Containerfile"}
}

test_image_title_missing_in_final_stage_denies if {
	count(_it(deny)) == 1 with input as [_ubi]
		with data.conftest.file as {"dir": "images/my-new-ubi9", "name": "Containerfile"}
}

# Outside images/<name>/ (fixtures, ad-hoc runs) there is no directory name to compare with.
test_image_title_ignored_outside_images_dir if {
	count(_it(deny)) == 0 with input as [_ubi, _title_label("\"x-ubi9\"")]
		with data.conftest.file as {"dir": "tests/fixtures", "name": "Containerfile"}
	count(_it(deny)) == 0 with input as [_ubi, _title_label("\"x-ubi9\"")]
	count(_it(deny)) == 0 with input as [_ubi, _title_label("\"x-ubi9\"")]
		with data.conftest.file as {"dir": "images/x-ubi9/sub", "name": "Containerfile"}
}
