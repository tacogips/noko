#+test
package specialist

import "core:testing"

@(test)
routes_use_the_first_word :: proc(t: ^testing.T) {
	testing.expect_value(t, matrix_route("/status"), Matrix_Route.Status)
	testing.expect_value(t, matrix_route("/STATUS now"), Matrix_Route.Status)
	testing.expect_value(t, matrix_route("  \n/Cancel x"), Matrix_Route.Cancel)
	testing.expect_value(t, matrix_route("/statusx"), Matrix_Route.Work)
	testing.expect_value(t, matrix_route("please /status"), Matrix_Route.Work)
	testing.expect_value(t, matrix_route(""), Matrix_Route.Work)
	testing.expect_value(t, matrix_route_name(.Work), "work")
	testing.expect_value(t, matrix_route_name(.Status), "status")
	testing.expect_value(t, matrix_route_name(.Cancel), "cancel")
	testing.expect_value(t, matrix_cancel_target("/cancel matrix-77aa more"), "matrix-77aa")
	testing.expect_value(t, matrix_cancel_target(" /cancel\t\tmatrix-1\n"), "matrix-1")
	testing.expect_value(t, matrix_cancel_target("/cancel"), "")
	testing.expect_value(t, matrix_cancel_target("/cancel   "), "")
}

@(test)
pages_need_the_same_position :: proc(t: ^testing.T) {
	testing.expect(t, matrix_page_admit(false, false, false))
	testing.expect(t, matrix_page_admit(true, true, true))
	testing.expect(t, !matrix_page_admit(true, true, false))
	testing.expect(t, !matrix_page_admit(true, false, false))
	testing.expect(t, !matrix_page_admit(false, true, false))
	testing.expect(t, !matrix_page_admit(true, false, true))
}

@(test)
send_results_follow_the_table :: proc(t: ^testing.T) {
	Row :: struct {
		outcome:     Send_Outcome,
		age:         i64,
		was_unknown: bool,
		next:        Send_Next,
		keep:        bool,
	}
	rows := [?]Row {
		{.Sent, 0, false, .Delivered, false},
		{.Sent, 1199, true, .Delivered, false},
		{.Sent, 1200, true, .Delivered, false},
		{.Sent, 1200, false, .Delivered, false},
		{.Refused, 0, false, .Permanent, false},
		{.Refused, 1199, true, .Permanent, false},
		{.Refused, 1200, true, .Permanent, false},
		{.Refused, 1200, false, .Permanent, false},
		{.Retry, 0, false, .Retry, false},
		{.Retry, 1199, false, .Retry, false},
		{.Retry, 1200, false, .Retry, false},
		{.Retry, 0, true, .Retry, true},
		{.Retry, 1199, true, .Retry, true},
		{.Retry, 1200, true, .Uncertain, false},
		{.Halt, 0, false, .Retry, false},
		{.Halt, 1199, false, .Retry, false},
		{.Halt, 1200, false, .Retry, false},
		{.Halt, 0, true, .Retry, true},
		{.Halt, 1199, true, .Retry, true},
		{.Halt, 1200, true, .Uncertain, false},
		{.Unknown, 0, false, .Retry, true},
		{.Unknown, 1199, false, .Retry, true},
		{.Unknown, 1200, false, .Uncertain, false},
		{.Unknown, 0, true, .Retry, true},
		{.Unknown, 1199, true, .Retry, true},
		{.Unknown, 1200, true, .Uncertain, false},
	}
	for row in rows {
		next, keep := matrix_send_next(row.outcome, row.age, row.was_unknown)
		testing.expectf(t, next == row.next && keep == row.keep, "%v age %d unknown %v gave %v %v", row.outcome, row.age, row.was_unknown, next, keep)
	}
	testing.expect(t, matrix_send_admit(false, 5000))
	testing.expect(t, matrix_send_admit(true, 1199))
	testing.expect(t, !matrix_send_admit(true, 1200))
	testing.expect(t, matrix_settle_admit(true, true))
	testing.expect(t, !matrix_settle_admit(false, true))
	testing.expect(t, !matrix_settle_admit(true, false))
}

@(test)
backoff_is_bounded :: proc(t: ^testing.T) {
	want := [?]i64{1000, 2000, 4000, 8000, 16000, 32000, 60000, 60000}
	for value, i in want {
		testing.expect_value(t, matrix_backoff_ms(i + 1, -1), value)
	}
	testing.expect_value(t, matrix_backoff_ms(0, -1), i64(1000))
	testing.expect_value(t, matrix_backoff_ms(max(int), -1), i64(60000))
	testing.expect_value(t, matrix_backoff_ms(3, 0), i64(1000))
	testing.expect_value(t, matrix_backoff_ms(3, 5), i64(5000))
	testing.expect_value(t, matrix_backoff_ms(1, 61), i64(60000))
	testing.expect_value(t, matrix_backoff_ms(1, max(i64)), i64(60000))
}
