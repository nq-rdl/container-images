package image_meta

import rego.v1

# Tests for policy/image-meta/support.rego. Time is mocked with `with time.now_ns as`, so the
# outcome never depends on the day the suite runs. Each test keeps only the messages of the
# rule under test (its "[rule_id]" prefix); tags.rego shares this package.

_day := ((24 * 60) * 60) * 1000000000

_now := time.parse_ns("2006-01-02", "2026-12-21")

_meta(eol) := {
	"tags": ["latest"],
	"owners": ["nq-rdl/platform"],
	"support": {"status": "stable", "eol": eol},
}

_ids(msgs, id) := {m | some m in msgs; startswith(m, id)}

_all(msgs) := {m | some m in msgs; regex.match(`^\[(image_owners|support_status|support_eol)\]`, m)}

test_complete_metadata_passes if {
	count(_all(deny)) == 0 with input as _meta("2027-06-30") with time.now_ns as _now
	count(_all(warn)) == 0 with input as _meta("2027-06-30") with time.now_ns as _now
}

# --- support.eol ---------------------------------------------------------------------------

test_missing_eol_denies if {
	count(_ids(deny, "[support_eol]")) == 1 with input as {"owners": ["a"], "support": {"status": "stable"}}
		with time.now_ns as _now
	count(_ids(deny, "[support_eol]")) == 1 with input as {"owners": ["a"]} with time.now_ns as _now
}

test_malformed_eol_denies if {
	every eol in ["2027-6-30", "30/06/2027", "2027-02-30", "2027-06-30T00:00:00Z", 20270630, false, ""] {
		count(_ids(deny, "[support_eol]")) == 1 with input as _meta(eol) with time.now_ns as _now
	}
}

# Warn from 60 days before the eol date; nothing earlier.
test_eol_warning_window if {
	# 2027-02-19 is exactly 60 days after 2026-12-21.
	count(_ids(warn, "[support_eol]")) == 1 with input as _meta("2027-02-19") with time.now_ns as _now
	count(_ids(warn, "[support_eol]")) == 0 with input as _meta("2027-02-20") with time.now_ns as _now
	count(_ids(warn, "[support_eol]")) == 1 with input as _meta("2026-12-31") with time.now_ns as _now
	count(_ids(deny, "[support_eol]")) == 0 with input as _meta("2026-12-31") with time.now_ns as _now
}

# support.eol is the last supported day. The day after it is a one-day grace (warn only),
# so a time zone ahead of UTC never fails a run on the eol day itself; deny from the second
# day after it, 00:00 UTC.
test_eol_lapse_has_one_day_grace if {
	eol := "2026-12-31"
	eol_ns := time.parse_ns("2006-01-02", eol)

	# Last moment of the eol day.
	count(_ids(deny, "[support_eol]")) == 0 with input as _meta(eol) with time.now_ns as (eol_ns + _day) - 1

	# Grace day: still warns, does not deny.
	count(_ids(deny, "[support_eol]")) == 0 with input as _meta(eol) with time.now_ns as (eol_ns + (2 * _day)) - 1
	count(_ids(warn, "[support_eol]")) == 1 with input as _meta(eol) with time.now_ns as (eol_ns + (2 * _day)) - 1

	# Lapsed: denies, and the warning gives way to it.
	count(_ids(deny, "[support_eol]")) == 1 with input as _meta(eol) with time.now_ns as eol_ns + (2 * _day)
	count(_ids(warn, "[support_eol]")) == 0 with input as _meta(eol) with time.now_ns as eol_ns + (2 * _day)
}

test_lapsed_eol_message if {
	_ids(deny, "[support_eol]") == {"[support_eol] image.yaml support.eol 2026-12-01 has passed: retire the image or extend support.eol after review (E8: remove unsupported software)"} with input as _meta("2026-12-01")
		with time.now_ns as _now
}

test_near_eol_message if {
	_ids(warn, "[support_eol]") == {"[support_eol] image.yaml support.eol 2026-12-31 is 10 day(s) away: plan the image's retirement or extend support"} with input as _meta("2026-12-31")
		with time.now_ns as _now
}

# --- owners --------------------------------------------------------------------------------

test_owners_required if {
	every owners in [[], [""], ["  "], "nq-rdl/platform", [1]] {
		count(_ids(deny, "[image_owners]")) == 1 with input as object.union(_meta("2027-06-30"), {"owners": owners})
			with time.now_ns as _now
	}
	count(_ids(deny, "[image_owners]")) == 1 with input as object.remove(_meta("2027-06-30"), ["owners"])
		with time.now_ns as _now
	count(_ids(deny, "[image_owners]")) == 0 with input as object.union(_meta("2027-06-30"), {"owners": ["nq-rdl/platform", "nq-rdl/frontend"]})
		with time.now_ns as _now
}

# --- support.status ------------------------------------------------------------------------

test_status_must_be_known if {
	every status in ["stable", "experimental", "deprecated"] {
		count(_ids(deny, "[support_status]")) == 0 with input as {"owners": ["a"], "support": {"status": status, "eol": "2099-01-01"}}
			with time.now_ns as _now
	}
	every status in ["beta", "Stable", ""] {
		count(_ids(deny, "[support_status]")) == 1 with input as {"owners": ["a"], "support": {"status": status, "eol": "2099-01-01"}}
			with time.now_ns as _now
	}
	count(_ids(deny, "[support_status]")) == 1 with input as {"owners": ["a"], "support": {"eol": "2099-01-01"}}
		with time.now_ns as _now
}
