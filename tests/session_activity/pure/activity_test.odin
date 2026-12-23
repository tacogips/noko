package session_activity_pure

// Independent expected values for the pure activity decisions. It lives outside
// odin/sessionview so that the session views gate keeps its exact test count.

import "core:testing"
import sv "../../../odin/sessionview"

@(test)
ages_select_the_four_inclusive_ranges :: proc(t: ^testing.T) {
	Row :: struct {
		age:  u64,
		want: sv.Activity,
	}
	rows := [?]Row{
		{0, .Active}, {29999, .Active}, {30000, .Active}, {30001, .Quiet}, {179999, .Quiet}, {180000, .Quiet},
		{180001, .Stalled_Suspect}, {2147483647, .Stalled_Suspect}, {2147483648, .Stalled_Suspect},
		{9223372036854775807, .Stalled_Suspect},
	}
	for row in rows {
		age, known := sv.event_age({true, 0}, {true, row.age})
		testing.expect(t, known)
		testing.expect_value(t, age, row.age)
		testing.expect_value(t, sv.activity_of(age, known), row.want)
	}
	testing.expect_value(t, sv.activity_name(.Unknown), "unknown")
	testing.expect_value(t, sv.activity_name(.Active), "active")
	testing.expect_value(t, sv.activity_name(.Quiet), "quiet")
	testing.expect_value(t, sv.activity_name(.Stalled_Suspect), "stalled-suspect")
}

@(test)
missing_future_and_out_of_range_times :: proc(t: ^testing.T) {
	_, known := sv.event_age({}, {true, 5})
	testing.expect(t, !known)
	_, known = sv.event_age({true, 5}, {})
	testing.expect(t, !known)
	testing.expect_value(t, sv.activity_of(0, false), sv.Activity.Unknown)
	// Zero is a time and not an absence.
	age, zero_known := sv.event_age({true, 0}, {true, 0})
	testing.expect(t, zero_known && age == 0)
	future, future_known := sv.event_age({true, 900000}, {true, 5})
	testing.expect(t, future_known && future == 0)
	testing.expect_value(t, sv.event_time_of(9223372036854775807), sv.Event_Time{true, 9223372036854775807})
	testing.expect_value(t, sv.event_time_of(9223372036854775808), sv.Event_Time{})
	testing.expect_value(t, sv.event_time_from_unix_nanos(-1), sv.Event_Time{})
	testing.expect_value(t, sv.event_time_from_unix_nanos(0), sv.Event_Time{true, 0})
	testing.expect_value(t, sv.event_time_from_unix_nanos(1_999_999), sv.Event_Time{true, 1})
}

@(test)
fold_is_the_maximum_in_any_order :: proc(t: ^testing.T) {
	times := [?]sv.Event_Time{{true, 7}, {}, {true, 0}, {true, 42}, {true, 42}, {true, 3}}
	forward, backward: sv.Event_Time
	for i in 0 ..< len(times) {
		forward = sv.fold_event_time(forward, times[i])
		backward = sv.fold_event_time(backward, times[len(times) - 1 - i])
	}
	testing.expect_value(t, forward, sv.Event_Time{true, 42})
	testing.expect_value(t, backward, sv.Event_Time{true, 42})
	testing.expect_value(t, sv.fold_event_time({}, {}), sv.Event_Time{})
	testing.expect_value(t, sv.fold_event_time({}, {true, 0}), sv.Event_Time{true, 0})
}

@(test)
grants_admission_and_publication_are_exact :: proc(t: ^testing.T) {
	testing.expect_value(t, sv.activity_grant_of("health"), sv.Activity_Grant.Health)
	testing.expect_value(t, sv.activity_grant_of("progress"), sv.Activity_Grant.Progress)
	for bad in ([]string{"", "Health", "family", "health ", "result"}) {
		testing.expect_value(t, sv.activity_grant_of(bad), sv.Activity_Grant.None)
	}
	for g in ([]sv.Activity_Grant{.Health, .Progress}) {
		field := sv.activity_field(g)
		testing.expect(t, sv.activity_admit(g, {true, true, true, true, field}))
		testing.expect(t, !sv.activity_admit(g, {false, true, true, true, field}))
		testing.expect(t, !sv.activity_admit(g, {true, false, true, true, field}))
		testing.expect(t, !sv.activity_admit(g, {true, true, false, true, field}))
		testing.expect(t, !sv.activity_admit(g, {true, true, true, false, field}))
		testing.expect(t, !sv.activity_admit(g, {true, true, true, true, "sessionFamily"}))
	}
	testing.expect(t, !sv.activity_admit(.Health, {true, true, true, true, "sessionProgress"}))
	testing.expect(t, !sv.activity_admit(.None, {true, true, true, true, ""}))
	testing.expect_value(t, sv.activity_publication(.Health, true, .Ok, true, 1), sv.Publication.View)
	testing.expect_value(t, sv.activity_publication(.Health, true, .Missing, true, 1), sv.Publication.None)
	testing.expect_value(t, sv.activity_publication(.Progress, true, .Missing, true, 1), sv.Publication.Refusal)
	testing.expect_value(t, sv.activity_publication(.Progress, false, .Ok, true, 1), sv.Publication.None)
	testing.expect_value(t, sv.activity_publication(.Progress, true, .Ok, false, 1), sv.Publication.None)
	testing.expect_value(t, sv.activity_publication(.Progress, true, .Ok, true, 0), sv.Publication.None)
}
