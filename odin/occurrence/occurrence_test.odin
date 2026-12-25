#+test
package occurrence

import "core:testing"

inst :: proc(s: string) -> Instant {
	t, e := parse_instant(s)
	assert(e == .None, s)
	return t
}

// Synthetic America/New_York for 2024 only. Outside the two transitions of
// that year the offset is standard time.
ny_offset :: proc(data: rawptr, utc: i64) -> (i32, bool) {
	start := inst("2024-03-10T07:00:00Z").secs
	end := inst("2024-11-03T06:00:00Z").secs
	if utc >= start && utc < end {
		return -4 * 3600, true
	}
	return -5 * 3600, true
}

// A zone whose offset moves from +05:30 to +06:00 at an instant that is not on
// an hour boundary of local time.
half_offset :: proc(data: rawptr, utc: i64) -> (i32, bool) {
	if utc >= inst("2024-06-01T00:00:00Z").secs {
		return 6 * 3600, true
	}
	return 5 * 3600 + 1800, true
}

broken_offset :: proc(data: rawptr, utc: i64) -> (i32, bool) {
	return 0, false
}

NY := Zone {
	offset = ny_offset,
}

parse_ok :: proc(t: ^testing.T, expr: string) -> Schedule {
	s, e := parse_schedule(expr)
	testing.expect_value(t, e, Error.None)
	return s
}

previous :: proc(t: ^testing.T, expr: string, z: Zone, at: string) -> (secs: i64, found: bool, w: Work) {
	s := parse_ok(t, expr)
	obs := inst(at)
	e: Error
	secs, found, e = previous_occurrence(&s, z, obs, &w)
	testing.expect_value(t, e, Error.None)
	return
}

@(test)
full_masks_spelled_as_ranges_equal_stars :: proc(t: ^testing.T) {
	a := parse_ok(t, "0-59 0-59 0-23 1-31 1-12 0-6")
	b := parse_ok(t, "* * * * * *")
	testing.expect_value(t, a, b)
	testing.expect(t, !a.dom_restricted && !a.dow_restricted)
	// Sunday aliases fold after stepping.
	testing.expect_value(t, parse_ok(t, "0 0 0 * * 7").days_of_week, u8(1))
	testing.expect_value(t, parse_ok(t, "0 0 0 * * 0,7").days_of_week, u8(1))
	testing.expect_value(t, parse_ok(t, "0 0 0 * * 0-7").days_of_week, ALL_DAYS_OF_WEEK)
	testing.expect_value(t, parse_ok(t, "0 0 0 * * 1-7/3").days_of_week, u8(1 << 1 | 1 << 4 | 1 << 0))
	// A stepped single extends to the field maximum.
	testing.expect_value(t, parse_ok(t, "50/5 * * * * *").seconds, u64(1 << 50 | 1 << 55))
	testing.expect_value(t, parse_ok(t, "0 0 20/2 * * *").hours, u32(1 << 20 | 1 << 22))
	// Whitespace between fields is free. Commas union.
	testing.expect_value(t, parse_ok(t, "  1,3 \t 5 * * * *  ").seconds, u64(1 << 1 | 1 << 3))
}

@(test)
day_rules_or_when_both_restricted :: proc(t: ^testing.T) {
	// 2024-03-01 is a Friday. Day 15 or Monday.
	z := Zone{}
	secs, found, _ := previous(t, "0 0 0 15 * 1", z, "2024-03-12T00:00:00Z")
	testing.expect(t, found)
	// Monday 2024-03-11 beats the 15th of February.
	testing.expect_value(t, secs, inst("2024-03-11T00:00:00Z").secs)
	secs, found, _ = previous(t, "0 0 0 15 * *", z, "2024-03-12T00:00:00Z")
	testing.expect_value(t, secs, inst("2024-02-15T00:00:00Z").secs)
	secs, found, _ = previous(t, "0 0 0 * * 1", z, "2024-03-12T00:00:00Z")
	testing.expect_value(t, secs, inst("2024-03-11T00:00:00Z").secs)
}

@(test)
bad_expressions_are_rejected :: proc(t: ^testing.T) {
	bad := [?]string {
		"", "* * * * *", "* * * * * * *", "60 * * * * *", "* 60 * * * *", "* * 24 * * *", "* * * 0 * *", "* * * 32 * *", "* * * * 0 *", "* * * * 13 *",
		"* * * * * 8", "5-1 * * * * *", "*/0 * * * * *", "*/ * * * * *", "/5 * * * * *", "1,,2 * * * * *", ",1 * * * * *", "1, * * * * *",
		"+1 * * * * *", "-1 * * * * *", "JAN * * * * *", "* * * * JAN *", "* * * * * MON", "1-2-3 * * * * *", "*/2/3 * * * * *", "1--2 * * * * *",
		"4294967296 * * * * *", "99999999999999999999 * * * * *", "*/4294967296 * * * * *", "0x1 * * * * *", "1.5 * * * * *", "*-5 * * * * *",
	}
	for expr in bad {
		_, e := parse_schedule(expr)
		testing.expectf(t, e != .None, "accepted %q", expr)
	}
	long: [EXPR_MAX + 1]u8
	for i in 0 ..< len(long) {
		long[i] = ' '
	}
	_, e := parse_schedule(string(long[:]))
	testing.expect_value(t, e, Error.Too_Long)
	// A u32 maximum step is checked arithmetic, not an overflow.
	s, se := parse_schedule("0 0 0 * * 0/4294967295")
	testing.expect_value(t, se, Error.None)
	testing.expect_value(t, s.days_of_week, u8(1))
}

@(test)
every_shorthand :: proc(t: ^testing.T) {
	buf: [64]u8
	want := [?][2]string {
		{"1s", "* * * * * *"},
		{"5", "0 */5 * * * *"},
		{"5m", "0 */5 * * * *"},
		{" 30s ", "*/30 * * * * *"},
		{"1m", "0 * * * * *"},
		{"24h", "0 0 */24 * * *"},
		{"1h", "0 0 * * * *"},
		{"12h", "0 0 */12 * * *"},
		{"60", "0 */60 * * * *"},
		{"60s", "*/60 * * * * *"},
	}
	for w in want {
		got, e := expression_every(w[0], buf[:])
		testing.expect_value(t, e, Error.None)
		testing.expect_value(t, got, w[1])
		_, pe := parse_schedule(got)
		testing.expect_value(t, pe, Error.None)
	}
	for bad in ([?]string{"7m", "0", "0s", "25h", "7", "-5", "+5", "5x", "m", "", "  ", "1d", "5 m", "4294967297", "13h"}) {
		_, e := expression_every(bad, buf[:])
		testing.expectf(t, e == .Invalid_Every, "accepted %q", bad)
	}
}

@(test)
instants_are_strict :: proc(t: ^testing.T) {
	ok := inst("2024-02-29T12:00:01.5Z")
	testing.expect_value(t, ok.nanos, u32(500_000_000))
	testing.expect_value(t, inst("2024-02-29T12:00:01.000000001Z").nanos, u32(1))
	testing.expect_value(t, inst("1970-01-01T00:00:00Z").secs, i64(0))
	bad := [?]string {
		"2024-02-30T00:00:00Z", "2023-02-29T00:00:00Z", "2024-13-01T00:00:00Z", "2024-00-01T00:00:00Z", "2024-01-00T00:00:00Z",
		"2024-01-01T24:00:00Z", "2024-01-01T00:60:00Z", "2024-01-01T00:00:60Z", "2024-01-01T00:00:00+00:00", "2024-01-01T00:00:00",
		"2024-01-01 00:00:00Z", "2024-01-01T00:00:00z", "2024-01-01T00:00:00.Z", "2024-01-01T00:00:00.1234567890Z", "2024-01-01T00:00:00Z ",
		" 2024-01-01T00:00:00Z", "2024-01-01T00:00:00ZZ", "1969-12-31T23:59:59Z", "10000-01-01T00:00:00Z", "2024-1-01T00:00:00Z", "+024-01-01T00:00:00Z",
		"2024-01-01T00:00:00.-1Z", "2024-01-01T00:00:0aZ",
	}
	for text in bad {
		_, e := parse_instant(text)
		testing.expectf(t, e == .Invalid_Instant, "accepted %q", text)
	}
	buf: [20]u8
	testing.expect_value(t, format_second(inst("2024-02-29T12:00:00Z").secs, buf[:]), "2024-02-29T12:00:00Z")
	testing.expect_value(t, format_compact(inst("2024-02-29T12:00:00Z").secs, buf[:]), "20240229T120000Z")
}

@(test)
midnight_boundary_and_one_nanosecond :: proc(t: ^testing.T) {
	// The schedule fires at midnight. At exact midnight that second is excluded.
	secs, found, _ := previous(t, "0 0 0 * * *", Zone{}, "2024-03-01T00:00:00Z")
	testing.expect(t, found)
	testing.expect_value(t, secs, inst("2024-02-29T00:00:00Z").secs)
	s := parse_ok(t, "0 0 0 * * *")
	w: Work
	hit, ok, e := previous_occurrence(&s, Zone{}, inst("2024-03-01T00:00:00.000000001Z"), &w)
	testing.expect_value(t, e, Error.None)
	testing.expect(t, ok)
	testing.expect_value(t, hit, inst("2024-03-01T00:00:00Z").secs)
}

@(test)
age_boundary_is_inclusive :: proc(t: ^testing.T) {
	in_ := Input {
		routine  = "r",
		zone_id  = "UTC",
		expr     = "0 0 12 * * *",
		observed = inst("2024-02-29T13:00:00Z"),
	}
	ev, e := evaluate(in_)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, ev.outcome, Outcome.Eligible)
	testing.expect_value(t, ev.age, i64(3600))
	in_.observed = inst("2024-02-29T13:00:00.000000001Z")
	ev, e = evaluate(in_)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, ev.outcome, Outcome.Stale)
	in_.observed = inst("2024-02-29T12:59:59.999999999Z")
	ev, _ = evaluate(in_)
	testing.expect_value(t, ev.outcome, Outcome.Eligible)
	// Never a backlog. A schedule that last fired long ago selects only the latest.
	in_.observed = inst("2024-03-05T13:00:00Z")
	ev, _ = evaluate(in_)
	testing.expect_value(t, ev.selected, inst("2024-03-05T12:00:00Z").secs)
	testing.expect_value(t, ev.outcome, Outcome.Eligible)
}

@(test)
no_match_for_impossible_rule_with_bounded_work :: proc(t: ^testing.T) {
	secs, found, w := previous(t, "0 0 0 31 2 *", Zone{}, "2024-06-01T00:00:00Z")
	testing.expect(t, !found)
	_ = secs
	testing.expectf(t, w.days < 1000, "days %d", w.days)
	testing.expect(t, w.samples == 0)
	// Same rule in a real shaped zone is bounded too.
	_, found, w = previous(t, "0 0 0 31 2 *", NY, "2024-06-01T00:00:00Z")
	testing.expect(t, !found)
	testing.expectf(t, w.days < 1000 && w.samples < 4500 && w.intervals < 40, "days %d samples %d intervals %d", w.days, w.samples, w.intervals)
	// A rule with an empty time of day cannot happen, so day 31 of 30 day months only.
	_, found, w = previous(t, "0 0 0 31 4,6,9,11 *", Zone{}, "2024-06-01T00:00:00Z")
	testing.expect(t, !found)
}

@(test)
leap_day_found_across_window :: proc(t: ^testing.T) {
	secs, found, w := previous(t, "0 0 0 29 2 *", Zone{}, "2100-03-01T00:00:00Z")
	testing.expect(t, found)
	testing.expect_value(t, secs, inst("2096-02-29T00:00:00Z").secs)
	testing.expect(t, w.days < DAY_LIMIT)
	// 2100 is not a leap year, so 2096 to 2104 is the widest gap. At the exact
	// second in 2104 the strict upper bound still reaches back to 2096.
	secs, found, w = previous(t, "0 0 0 29 2 *", Zone{}, "2104-02-29T00:00:00Z")
	testing.expect(t, found)
	testing.expect_value(t, secs, inst("2096-02-29T00:00:00Z").secs)
	testing.expect(t, w.days < DAY_LIMIT)
	// One nanosecond later the leap day of 2104 is selected.
	s := parse_ok(t, "0 0 0 29 2 *")
	hit, ok, e := previous_occurrence(&s, Zone{}, inst("2104-02-29T00:00:00.000000001Z"), &w)
	testing.expect_value(t, e, Error.None)
	testing.expect(t, ok)
	testing.expect_value(t, hit, inst("2104-02-29T00:00:00Z").secs)
}

@(test)
lower_bound_is_clamped_and_rounded :: proc(t: ^testing.T) {
	w: Work
	lo, e := lower_bound(Zone{}, inst("2024-02-29T00:00:01Z"), &w)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, lo, inst("2015-02-28T00:00:01Z").secs)
	lo, _ = lower_bound(Zone{}, inst("2024-02-29T00:00:01.25Z"), &w)
	testing.expect_value(t, lo, inst("2015-02-28T00:00:02Z").secs)
	lo, _ = lower_bound(Zone{}, inst("2025-02-28T00:00:01Z"), &w)
	testing.expect_value(t, lo, inst("2016-02-28T00:00:01Z").secs)
	// The previous February 28 at one second past midnight.
	secs, found, _ := previous(t, "1 0 0 28 2 *", Zone{}, "2024-02-27T00:00:00Z")
	testing.expect(t, found)
	testing.expect_value(t, secs, inst("2023-02-28T00:00:01Z").secs)
}

@(test)
spring_gap_has_no_local_time :: proc(t: ^testing.T) {
	// 02:30 on 10 March does not exist in 2024. The latest real one is 2023.
	secs, found, _ := previous(t, "0 30 2 10 3 *", NY, "2024-03-10T12:00:00Z")
	testing.expect(t, found)
	testing.expect_value(t, secs, inst("2023-03-10T07:30:00Z").secs)
	// The wall second after the gap is real: 03:00 EDT is 07:00Z.
	secs, found, _ = previous(t, "0 0 3 10 3 *", NY, "2024-03-10T12:00:00Z")
	testing.expect_value(t, secs, inst("2024-03-10T07:00:00Z").secs)
	// The lower bound for a wall time inside a gap is the first valid second after it.
	w: Work
	local := inst("2024-03-10T02:30:00Z").secs
	utc, e := local_to_utc(NY, local, &w)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, utc, inst("2024-03-10T07:00:00Z").secs)
	// An ordinary wall second maps by the one offset in force.
	utc, e = local_to_utc(NY, inst("2024-07-01T12:00:00Z").secs, &w)
	testing.expect_value(t, utc, inst("2024-07-01T16:00:00Z").secs)
}

@(test)
fall_fold_competes_in_utc_order :: proc(t: ^testing.T) {
	secs, found, _ := previous(t, "0 30 1 3 11 *", NY, "2024-11-03T07:00:00Z")
	testing.expect(t, found)
	testing.expect_value(t, secs, inst("2024-11-03T06:30:00Z").secs)
	secs, found, _ = previous(t, "0 30 1 3 11 *", NY, "2024-11-03T06:30:00Z")
	testing.expect_value(t, secs, inst("2024-11-03T05:30:00Z").secs)
	// The earlier fold is chosen for a local lower bound inside the fold.
	w: Work
	local := inst("2024-11-03T01:30:00Z").secs
	utc, e := local_to_utc(NY, local, &w)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, utc, inst("2024-11-03T05:30:00Z").secs)
}

@(test)
non_hour_transition_and_unavailable_zone :: proc(t: ^testing.T) {
	z := Zone {
		offset = half_offset,
	}
	secs, found, _ := previous(t, "0 45 * * * *", z, "2024-01-01T10:00:00Z")
	testing.expect(t, found)
	testing.expect_value(t, secs, inst("2024-01-01T09:15:00Z").secs)
	// After the move to +06:00 the same wall minute is at UTC minute 45.
	secs, found, _ = previous(t, "0 45 * * * *", z, "2024-06-01T10:00:00Z")
	testing.expect_value(t, secs, inst("2024-06-01T09:45:00Z").secs)
	// Across the transition itself.
	secs, found, _ = previous(t, "0 15 18 31 5 *", z, "2024-06-01T00:00:00Z")
	testing.expect_value(t, secs, inst("2024-05-31T12:45:00Z").secs)
	s := parse_ok(t, "* * * * * *")
	w: Work
	_, _, e := previous_occurrence(&s, Zone{offset = broken_offset}, inst("2024-01-01T00:00:00Z"), &w)
	testing.expect_value(t, e, Error.Zone_Unavailable)
}

@(test)
policy_resolution_layers :: proc(t: ^testing.T) {
	r, e := resolve({}, {})
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, r, Resolved{policy = .Skip, origin = .Default})
	// A binding policy replaces the whole workflow layer, limits included.
	r, e = resolve({policy = "queue"}, {policy = "concurrent", has_concurrent = true, max_concurrent = 3, has_queued = true, max_queued = 9})
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, r, Resolved{policy = .Queue, origin = .Binding, max_queued = 1})
	// Without a binding policy the workflow policy is inherited and limits override one by one.
	r, e = resolve({has_queued = true, max_queued = 5}, {policy = "queue", has_queued = true, max_queued = 2, has_concurrent = true, max_concurrent = 7})
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, r, Resolved{policy = .Queue, origin = .Workflow, max_queued = 5})
	r, e = resolve({has_concurrent = true, max_concurrent = 4}, {policy = "concurrent"})
	testing.expect_value(t, r, Resolved{policy = .Concurrent, origin = .Workflow, max_concurrent = 4})
	// Limits of the default layer apply to the default policy and stay unused.
	r, e = resolve({has_queued = true, max_queued = 4}, {})
	testing.expect_value(t, r, Resolved{policy = .Skip, origin = .Default})
	// Every effective limit is validated even when the policy ignores it.
	_, e = resolve({policy = "skip", has_queued = true, max_queued = 0}, {})
	testing.expect_value(t, e, Error.Invalid_Limit)
	_, e = resolve({has_concurrent = true, max_concurrent = 0}, {})
	testing.expect_value(t, e, Error.Invalid_Limit)
	_, e = resolve({}, {policy = "bogus"})
	testing.expect_value(t, e, Error.Invalid_Policy)
	// A replaced workflow layer is never validated.
	r, e = resolve({policy = "skip"}, {policy = "bogus", has_queued = true, max_queued = 0})
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, r.origin, Origin.Binding)
	_, e = resolve({policy = "Skip"}, {})
	testing.expect_value(t, e, Error.Invalid_Policy)
}

@(test)
every_policy_projects_counts :: proc(t: ^testing.T) {
	skip := Resolved {
		policy = .Skip,
	}
	d, c := admit(skip, {0, 5})
	testing.expect_value(t, d, Decision.Start)
	testing.expect_value(t, c, Counts{1, 5})
	d, c = admit(skip, {1, 5})
	testing.expect_value(t, d, Decision.Skip)
	testing.expect_value(t, c, Counts{1, 5})
	cancel := Resolved {
		policy = .Cancel_Running,
	}
	d, c = admit(cancel, {0, 2})
	testing.expect_value(t, d, Decision.Start)
	d, c = admit(cancel, {7, 2})
	testing.expect_value(t, d, Decision.Cancel_And_Start)
	testing.expect_value(t, c, Counts{1, 2})
	queue := Resolved {
		policy     = .Queue,
		max_queued = 2,
	}
	d, c = admit(queue, {0, 0})
	testing.expect_value(t, d, Decision.Start)
	d, c = admit(queue, {1, 1})
	testing.expect_value(t, d, Decision.Enqueue)
	testing.expect_value(t, c, Counts{1, 2})
	d, c = admit(queue, {1, 2})
	testing.expect_value(t, d, Decision.Reject_Full)
	testing.expect_value(t, c, Counts{1, 2})
	d, c = admit(queue, {1, max(u32)})
	testing.expect_value(t, d, Decision.Reject_Full)
	conc := Resolved {
		policy         = .Concurrent,
		max_concurrent = 2,
	}
	d, c = admit(conc, {1, 0})
	testing.expect_value(t, d, Decision.Start)
	testing.expect_value(t, c, Counts{2, 0})
	d, c = admit(conc, {2, 0})
	testing.expect_value(t, d, Decision.Skip)
	d, c = admit({policy = .Concurrent}, {max(u32), 0})
	testing.expect_value(t, d, Decision.Start)
	testing.expect_value(t, c.active, max(u32))
	testing.expect(t, admits_event(.Start) && admits_event(.Cancel_And_Start) && admits_event(.Enqueue))
	testing.expect(t, !admits_event(.Skip) && !admits_event(.Reject_Full))
}

@(test)
keys_and_payload :: proc(t: ^testing.T) {
	buf: [64]u8
	src, ok := source_name("report", buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, src, "routine.report")
	long: [ROUTINE_MAX + 1]u8
	for i in 0 ..< len(long) {
		long[i] = 'a'
	}
	_, ok = source_name(string(long[:]), buf[:])
	testing.expect(t, !ok)
	max_name, mok := source_name(string(long[:ROUTINE_MAX]), buf[:])
	testing.expect(t, mok && len(max_name) == SOURCE_MAX)
	for bad in ([?]string{"", ".a", "-a", "a b", "a/b", "a\x00"}) {
		testing.expectf(t, !valid_routine(bad), "accepted %q", bad)
	}
	secs := inst("2024-02-29T12:00:00Z").secs
	key, kok := event_key(secs, buf[:])
	testing.expect(t, kok)
	testing.expect_value(t, key, "at.20240229T120000Z")
	back, bok := parse_event_key(key)
	testing.expect(t, bok)
	testing.expect_value(t, back, secs)
	for bad in ([?]string{"at.20240229T120000", "at.20240230T120000Z", "xx.20240229T120000Z", "at.20240229t120000Z", "at.2024022912000000Z"}) {
		_, pok := parse_event_key(bad)
		testing.expectf(t, !pok, "accepted %q", bad)
	}
	testing.expect(t, later_than_history(false, 0, 0))
	testing.expect(t, later_than_history(true, 5, 6))
	testing.expect(t, !later_than_history(true, 5, 5))
	testing.expect(t, !later_than_history(true, 5, 4))
}

@(test)
payload_excludes_observation_and_fixes_decision :: proc(t: ^testing.T) {
	in_ := Input {
		routine  = "report",
		zone_id  = "UTC",
		expr     = "0 0 12 * * *",
		observed = inst("2024-02-29T12:00:01Z"),
		counts   = {0, 0},
	}
	first, e1 := evaluate(in_)
	testing.expect_value(t, e1, Error.None)
	in_.observed = inst("2024-02-29T12:30:00.5Z")
	second, _ := evaluate(in_)
	fields :: proc(in_: Input, ev: Evaluation) -> Payload_Fields {
		return Payload_Fields{routine = in_.routine, zone_id = in_.zone_id, schedule = ev.schedule, selected = ev.selected, resolved = ev.resolved, counts = in_.counts, decision = ev.decision, projected = ev.projected}
	}
	a, b, c: [PAYLOAD_LIMIT]u8
	na, ok1 := payload_encode(a[:], fields(in_, first))
	nb, ok2 := payload_encode(b[:], fields(in_, second))
	testing.expect(t, ok1 && ok2 && na == nb)
	testing.expect_value(t, string(a[:na]), string(b[:nb]))
	// A busy snapshot yields a different decision and so different bytes.
	in_.counts = {1, 0}
	busy, _ := evaluate(in_)
	nc, ok3 := payload_encode(c[:], fields(in_, busy))
	testing.expect(t, ok3)
	testing.expect(t, string(a[:na]) != string(c[:nc]))
	testing.expect_value(t, busy.decision, Decision.Skip)
	// A too small buffer fails closed.
	small: [8]u8
	_, ok4 := payload_encode(small[:], fields(in_, busy))
	testing.expect(t, !ok4)
}

@(test)
evaluate_refuses_bad_input :: proc(t: ^testing.T) {
	_, e := evaluate(Input{routine = "bad name", expr = "* * * * * *", observed = inst("2024-01-01T00:00:00Z")})
	testing.expect(t, e != .None)
	_, e = evaluate(Input{routine = "r", expr = "* * * * *", observed = inst("2024-01-01T00:00:00Z")})
	testing.expect_value(t, e, Error.Invalid_Field_Count)
	_, e = evaluate(Input{routine = "r", expr = "* * * * * *", observed = inst("2024-01-01T00:00:00Z"), binding = {policy = "nope"}})
	testing.expect_value(t, e, Error.Invalid_Policy)
	ev, e2 := evaluate(Input{routine = "r", expr = "0 0 0 31 2 *", observed = inst("2024-01-01T00:00:00Z")})
	testing.expect_value(t, e2, Error.None)
	testing.expect_value(t, ev.outcome, Outcome.No_Match)
	// Every second matches. The previous second is always eligible.
	ev, _ = evaluate(Input{routine = "r", expr = "* * * * * *", observed = inst("2024-01-01T00:00:00Z")})
	testing.expect_value(t, ev.selected, inst("2023-12-31T23:59:59Z").secs)
	testing.expect_value(t, ev.age, i64(1))
}
