#+test
package gcsweep

import "core:testing"

@(test)
automatic_attempt_boundary :: proc(t: ^testing.T) {
	settings := automatic_settings({})
	testing.expect_value(t, settings.minutes, i64(60))
	testing.expect(t, automatic_due(settings, nil, 0))
	testing.expect(t, !automatic_due(settings, 10, 9))
	testing.expect(t, !automatic_due(settings, 10, 3609))
	testing.expect(t, automatic_due(settings, 10, 3610))
	for minutes in ([2]i64{MIN_INTERVAL_MINUTES, MAX_INTERVAL_MINUTES}) {
		settings.minutes = minutes
		testing.expect(t, !automatic_due(settings, 0, minutes * 60 - 1))
		testing.expect(t, automatic_due(settings, 0, minutes * 60))
		testing.expect(t, automatic_due(settings, max(i64) - minutes * 60, max(i64)))
	}
	testing.expect(t, !automatic_due(settings, -1, max(i64)))
	testing.expect(t, !automatic_due({true, 0}, nil, 0))
	testing.expect(t, !automatic_due({true, MAX_INTERVAL_MINUTES + 1}, nil, 0))
	testing.expect(t, !automatic_due({false, 1}, nil, 60))
}

@(test)
automatic_override_only_protects :: proc(t: ^testing.T) {
	base, ok := resolve({})
	testing.expect(t, ok)
	later := base
	later.limits[.Logs].age_days += 1
	testing.expect(t, automatic_narrow(base, later, .User))
	later.limits[.Logs].age_days = DEFAULT_AGE_DAYS - 1
	testing.expect(t, !automatic_narrow(base, later, .Project))
	later = base
	later.limits[.Results] = {has_bytes = true, bytes = 1000}
	testing.expect(t, !automatic_narrow(base, later, .User))
	testing.expect(t, automatic_narrow(base, later, .Project))
	later = base
	later.independent = true
	later.limits[.Messages] = {keep_forever = true}
	testing.expect(t, automatic_narrow(base, later, .User))
	testing.expect(t, !automatic_narrow(later, base, .User))
	later.limits[.Messages] = {has_age = true, age_days = 100}
	testing.expect(t, !automatic_narrow(base, later, .User))
}
