package image_meta

import rego.v1

# Ownership and support-window rules for images/*/image.yaml (docs/is18-controls.md).
# Essential Eight "Patch applications" includes removing software that is no longer
# supported, which needs someone accountable and a date to act on:
#
#   [image_owners]    at least one non-empty entry under `owners`.
#   [support_status]  support.status is stable, experimental or deprecated.
#   [support_eol]     support.eol is a "YYYY-MM-DD" date: the last supported day. The check
#                     warns from 60 days before it, still only warns on the day after it
#                     (one day of grace, so no time zone fails a run on the eol day itself),
#                     and denies from the second day after it, 00:00 UTC.
#
# The lapse check reads the clock: a PR can turn red only because the date passed. That is
# deliberate, as an unsupported image should not ship silently, and the 60-day warning is
# the notice. Unit tests mock the clock with `with time.now_ns as`.

_allowed_status := {"stable", "experimental", "deprecated"}

_eol_warn_days := 60

_eol_grace_days := 1

_ns_per_day := ((24 * 60) * 60) * 1000000000

_has_owners if {
	is_array(input.owners)
	count(input.owners) > 0
	every owner in input.owners {
		is_string(owner)
		trim_space(owner) != ""
	}
}

deny contains msg if {
	not _has_owners
	msg := "[image_owners] image.yaml must list at least one non-empty entry under 'owners': someone has to own patching and retirement"
}

# A helper, not `not input.support.status in _allowed_status`: OPA evaluates the operand
# outside the negation, so with support.status missing that rule body would simply fail and
# a missing status would pass (verified with conftest 0.68 / OPA 1.15).
_status_ok if input.support.status in _allowed_status

deny contains msg if {
	not _status_ok
	msg := sprintf("[support_status] image.yaml support.status must be one of %v, got: %v", [sort(_allowed_status), object.get(input, ["support", "status"], "<unset>")])
}

# Defined whenever the key is present, whatever its value (even false).
_eol_set if _ := input.support.eol

deny contains msg if {
	not _eol_set
	msg := "[support_eol] image.yaml must set support.eol, the last supported day, as a \"YYYY-MM-DD\" date (E8: remove unsupported software)"
}

# time.parse_ns raises an error on an impossible date such as 2027-02-30, and `conftest
# verify` treats builtin errors as fatal, so the calendar is checked before parsing.
_eol_ns := time.parse_ns("2006-01-02", eol) if {
	eol := input.support.eol
	is_string(eol)
	regex.match(`^[0-9]{4}-[0-9]{2}-[0-9]{2}$`, eol)
	_is_calendar_date(eol)
}

_is_calendar_date(s) if {
	[y, m, d] := [to_number(p) | some p in split(s, "-")]
	m >= 1
	m <= 12
	d >= 1
	d <= _days_in_month(y, m)
}

_days_in_month(_, m) := 31 if m in {1, 3, 5, 7, 8, 10, 12}

_days_in_month(_, m) := 30 if m in {4, 6, 9, 11}

_days_in_month(y, 2) := 29 if _is_leap_year(y)

_days_in_month(y, 2) := 28 if not _is_leap_year(y)

_is_leap_year(y) if {
	y % 4 == 0
	y % 100 != 0
}

_is_leap_year(y) if y % 400 == 0

deny contains msg if {
	_eol_set
	not _eol_ns
	msg := sprintf("[support_eol] image.yaml support.eol must be a \"YYYY-MM-DD\" calendar date, got: %v", [input.support.eol])
}

# Start of the first day the check fails.
_lapse_ns := _eol_ns + ((1 + _eol_grace_days) * _ns_per_day)

deny contains msg if {
	time.now_ns() >= _lapse_ns
	msg := sprintf("[support_eol] image.yaml support.eol %s has passed: retire the image or extend support.eol after review (E8: remove unsupported software)", [input.support.eol])
}

warn contains msg if {
	now := time.now_ns()
	now < _lapse_ns
	now >= _eol_ns - (_eol_warn_days * _ns_per_day)
	msg := _eol_warning(now)
}

_eol_warning(now) := msg if {
	now < _eol_ns
	days := ceil((_eol_ns - now) / _ns_per_day)
	msg := sprintf("[support_eol] image.yaml support.eol %s is %d day(s) away: plan the image's retirement or extend support", [input.support.eol, days])
}

_eol_warning(now) := msg if {
	now >= _eol_ns
	now < _eol_ns + _ns_per_day
	msg := sprintf("[support_eol] image.yaml support.eol %s is today, the last supported day: retire the image or extend support", [input.support.eol])
}

_eol_warning(now) := msg if {
	now >= _eol_ns + _ns_per_day
	msg := sprintf("[support_eol] image.yaml support.eol %s has passed; this check fails from %s: retire the image or extend support", [input.support.eol, time.format([_lapse_ns, "UTC", "2006-01-02"])])
}
