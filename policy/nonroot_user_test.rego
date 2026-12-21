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

# Variable USER values (${NB_UID}) are accepted unresolved: a documented limitation.
test_allows_nonroot_final_user if {
	every u in ["1001", "1001:0", "spark", "rootless", "10", "${NB_UID}", "${SPARK_UID}:${SPARK_GID}"] {
		count(_nr(deny)) == 0 with input as [_from_ubi, _user("root"), _user(u)]
	}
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
}
