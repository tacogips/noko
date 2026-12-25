#+test
package schedulefire

import "core:testing"
import sch "../eventschedules"
import oc "../occurrence"

// 2027-01-15T08:00:00Z: 20,833 days after 1970-01-01 and 28,800 seconds.
@(private = "file")
B :: i64(20833 * 86400 + 28800)

@(private = "file")
make_spec :: proc(t: ^testing.T, expr: string, policy: oc.Policy, cap: u32 = 0) -> Spec {
	schedule, ok := sch.parse(expr)
	testing.expect(t, ok, expr)
	spec, _ := spec_make(schedule, policy, cap)
	return spec
}

@(private = "file")
expect_act :: proc(t: ^testing.T, s: ^State, spec: ^Spec, now: i64, active: u32, room: bool, act: Act, second: i64 = 0, loc := #caller_location) {
	got, at := tick(s, spec, now, active, room)
	testing.expect_value(t, got, act, loc = loc)
	testing.expect_value(t, at, second, loc = loc)
}

@(test)
fires_on_the_second :: proc(t: ^testing.T) {
	spec := make_spec(t, "*/10 * * * * *", .Skip)
	s := init(&spec, B - 1)
	expect_act(t, &s, &spec, B, 0, true, .Fire, B)
	settle(&s, &spec, B, false)
	testing.expect_value(t, s.next, B + 10)
	expect_act(t, &s, &spec, B + 9, 0, true, .None)
	expect_act(t, &s, &spec, B + 10, 0, true, .Fire, B + 10)
}

@(test)
missed_ticks_collapse :: proc(t: ^testing.T) {
	spec := make_spec(t, "*/10 * * * * *", .Skip)
	s := init(&spec, B - 1)
	expect_act(t, &s, &spec, B, 0, true, .Fire, B)
	settle(&s, &spec, B, false)
	expect_act(t, &s, &spec, B + 47, 0, true, .Fire, B + 40)
	testing.expect_value(t, s.next, B + 50)
	testing.expect_value(t, s.skipped, u64(0))
}

@(test)
one_hour_is_the_limit :: proc(t: ^testing.T) {
	spec := make_spec(t, "0 0 0 * * *", .Skip)
	s := init(&spec, B - 1)
	testing.expect_value(t, s.next, B + 57600)
	expect_act(t, &s, &spec, B + 61200, 0, true, .Fire, B + 57600)
	fresh := init(&spec, B - 1)
	expect_act(t, &fresh, &spec, B + 61201, 0, true, .None)
	testing.expect_value(t, fresh.next, B + 144000)
}

@(test)
clock_back_is_quiet :: proc(t: ^testing.T) {
	spec := make_spec(t, "*/10 * * * * *", .Skip)
	s := init(&spec, B - 1)
	expect_act(t, &s, &spec, B, 0, true, .Fire, B)
	settle(&s, &spec, B, false)
	expect_act(t, &s, &spec, B - 100, 0, true, .None)
	expect_act(t, &s, &spec, B, 0, true, .None)
	expect_act(t, &s, &spec, B + 10, 0, true, .Fire, B + 10)
}

@(test)
skip_drops_while_active :: proc(t: ^testing.T) {
	spec := make_spec(t, "* * * * * *", .Skip)
	s := init(&spec, B - 1)
	expect_act(t, &s, &spec, B, 0, true, .Fire, B)
	settle(&s, &spec, B, false)
	for i in i64(1) ..= 3 {
		expect_act(t, &s, &spec, B + i, 1, true, .None)
	}
	testing.expect_value(t, s.skipped, u64(3))
	expect_act(t, &s, &spec, B + 4, 0, true, .Fire, B + 4)
}

@(test)
skip_drops_what_fell_due_inside :: proc(t: ^testing.T) {
	spec := make_spec(t, "* * * * * *", .Skip)
	s := init(&spec, B - 1)
	expect_act(t, &s, &spec, B, 0, true, .Fire, B)
	settle(&s, &spec, B + 2, false)
	testing.expect_value(t, s.skipped, u64(1))
	expect_act(t, &s, &spec, B + 2, 0, true, .None)
	expect_act(t, &s, &spec, B + 3, 0, true, .Fire, B + 3)

	other := make_spec(t, "* * * * * *", .Concurrent)
	c := init(&other, B - 1)
	expect_act(t, &c, &other, B, 0, true, .Fire, B)
	settle(&c, &other, B + 2, false)
	testing.expect_value(t, c.skipped, u64(0))
	expect_act(t, &c, &other, B + 2, 0, true, .Fire, B + 2)
}

@(test)
queue_keeps_order :: proc(t: ^testing.T) {
	spec := make_spec(t, "* * * * * *", .Queue, 2)
	s := init(&spec, B - 1)
	expect_act(t, &s, &spec, B, 0, true, .Fire, B)
	settle(&s, &spec, B, false)
	for i in i64(1) ..= 3 {
		expect_act(t, &s, &spec, B + i, 1, true, .None)
	}
	testing.expect_value(t, s.queued, 2)
	testing.expect_value(t, s.skipped, u64(1))
	expect_act(t, &s, &spec, B + 4, 0, true, .Fire, B + 1)
	settle(&s, &spec, B + 4, false)
	expect_act(t, &s, &spec, B + 4, 0, true, .Fire, B + 2)
	settle(&s, &spec, B + 4, false)
	expect_act(t, &s, &spec, B + 4, 0, true, .Fire, B + 4)
}

@(test)
queue_cap_is_bounded :: proc(t: ^testing.T) {
	schedule, _ := sch.parse("* * * * * *")
	cases := [?]struct {
		cap, want: u32,
		clamped:   bool,
	}{{0, 1, false}, {16, 16, false}, {17, 16, true}}
	for c in cases {
		spec, clamped := spec_make(schedule, .Queue, c.cap)
		testing.expect_value(t, spec.rule.max_queued, c.want)
		testing.expect_value(t, clamped, c.clamped)
	}
}

@(test)
cancel_waits_for_the_end :: proc(t: ^testing.T) {
	spec := make_spec(t, "* * * * * *", .Cancel_Running)
	s := init(&spec, B - 1)
	expect_act(t, &s, &spec, B, 0, true, .Fire, B)
	settle(&s, &spec, B, false)
	expect_act(t, &s, &spec, B + 1, 1, true, .Cancel, B + 1)
	expect_act(t, &s, &spec, B + 1, 1, true, .Cancel, B + 1)
	expect_act(t, &s, &spec, B + 1, 0, true, .Fire, B + 1)

	later := init(&spec, B - 1)
	expect_act(t, &later, &spec, B, 0, true, .Fire, B)
	settle(&later, &spec, B, false)
	expect_act(t, &later, &spec, B + 1, 1, true, .Cancel, B + 1)
	expect_act(t, &later, &spec, B + 2, 1, true, .Cancel, B + 2)
	expect_act(t, &later, &spec, B + 2, 0, true, .Fire, B + 2)
	testing.expect_value(t, later.skipped, u64(1))
}

@(test)
concurrent_cap :: proc(t: ^testing.T) {
	spec := make_spec(t, "* * * * * *", .Concurrent, 2)
	s := init(&spec, B - 1)
	expect_act(t, &s, &spec, B, 2, true, .None)
	testing.expect_value(t, s.skipped, u64(1))
	expect_act(t, &s, &spec, B + 1, 1, true, .Fire, B + 1)

	open := make_spec(t, "* * * * * *", .Concurrent)
	o := init(&open, B - 1)
	expect_act(t, &o, &open, B, 4, true, .Fire, B)
}

@(test)
busy_is_offered_again :: proc(t: ^testing.T) {
	spec := make_spec(t, "* * * * * *", .Concurrent)
	s := init(&spec, B - 1)
	expect_act(t, &s, &spec, B, 0, true, .Fire, B)
	settle(&s, &spec, B, true)
	expect_act(t, &s, &spec, B, 0, false, .None, B)
	expect_act(t, &s, &spec, B, 0, true, .Fire, B)
}

@(test)
newer_replaces_blocked :: proc(t: ^testing.T) {
	spec := make_spec(t, "* * * * * *", .Concurrent)
	s := init(&spec, B - 1)
	expect_act(t, &s, &spec, B, 0, true, .Fire, B)
	settle(&s, &spec, B, true)
	expect_act(t, &s, &spec, B + 1, 0, false, .Fire, B + 1)
	testing.expect_value(t, s.skipped, u64(1))
}

@(test)
no_match_never_fires :: proc(t: ^testing.T) {
	spec := make_spec(t, "0 0 0 30 2 *", .Skip)
	s := init(&spec, B - 1)
	testing.expect(t, !s.has_next)
	expect_act(t, &s, &spec, B + 86400, 0, true, .None)
}
