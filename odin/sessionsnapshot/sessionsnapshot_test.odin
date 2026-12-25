#+test
package sessionsnapshot

import "core:testing"

@(test)
selectors_match_only_the_six_spellings :: proc(t: ^testing.T) {
	for prefix in ([]string{"graphql", "gql"}) {
		for action in ([]string{"session", "inspect-session", "workflow-session"}) {
			testing.expect_value(t, selector_of(prefix, action), Selector.Snapshot)
		}
		for action in ([]string{"", "sessions", "Session", "workflow-sessions", "session-status", "workflowSession"}) {
			testing.expect_value(t, selector_of(prefix, action), Selector.None)
		}
	}
	for prefix in ([]string{"", "GraphQL", "graphq", "workflow", "session"}) {
		testing.expect_value(t, selector_of(prefix, "session"), Selector.None)
	}
}

@(test)
admission_needs_every_part_and_the_exact_argument :: proc(t: ^testing.T) {
	full := Query_Ctx{true, true, true, true, true, true, true, FIELD, 1, ARGUMENT, true, "7"}
	testing.expect(t, admit("7", full))
	broken: [12]Query_Ctx
	for &q in broken { q = full }
	broken[0].principal_ok = false
	broken[1].session_ok = false
	broken[2].reservation_ok = false
	broken[3].owner_ok = false
	broken[4].root_ok = false
	broken[5].grant_ok = false
	broken[6].is_query = false
	broken[7].field = "sessionStatus"
	broken[8].arg_count = 2
	broken[9].arg_name = "id"
	broken[10].arg_is_string = false
	broken[11].arg = "8"
	for q, i in broken { testing.expectf(t, !admit("7", q), "part %d", i) }
	for other in ([]string{"07", "7 ", "", "70"}) {
		q := full
		q.arg = other
		testing.expectf(t, !admit("7", q), "%q", other)
	}
	empty := full
	empty.arg = ""
	testing.expect(t, !admit("", empty))
}

@(test)
reads_and_publication_are_single_and_complete :: proc(t: ^testing.T) {
	testing.expect(t, may_dispatch(true, 0))
	testing.expect(t, !may_dispatch(true, 1))
	testing.expect(t, !may_dispatch(false, 0))
	testing.expect(t, publishes(true, .Confirmed, true, true, 1))
	testing.expect(t, !publishes(false, .Confirmed, true, true, 1))
	testing.expect(t, !publishes(true, .Missing, true, true, 1))
	testing.expect(t, !publishes(true, .Failed, true, true, 1))
	testing.expect(t, !publishes(true, .Confirmed, false, true, 1))
	testing.expect(t, !publishes(true, .Confirmed, true, false, 1))
	testing.expect(t, !publishes(true, .Confirmed, true, true, 0))
	testing.expect(t, !publishes(true, .Confirmed, true, true, 2))
}

@(test)
status_and_failure_spellings_are_stable :: proc(t: ^testing.T) {
	want := [Cause]string{
		.None = "", .Succeeded = "completed", .Failed = "failed", .Step_Limit = "failed", .Timeout = "failed",
		.Cancelled = "cancelled", .Stalled = "failed", .Ambiguous = "failed", .Exhausted = "failed",
		.Internal = "failed", .Out_Of_Memory = "failed",
	}
	for c in Cause {
		name, known := status_name(c)
		testing.expectf(t, known && name == want[c], "%v: %q", c, name)
	}
	unknown := u8(200)
	_, known := status_name(Cause(unknown))
	testing.expect(t, !known)
	testing.expect_value(t, failure_code(.Missing), "SESSION_NOT_FOUND")
	testing.expect_value(t, failure_code(.Failed), "SESSION_STORE_ERROR")
	testing.expect_value(t, failure_code(.Confirmed), "")
}

@(test)
text_rendering_is_strict_and_bounded :: proc(t: ^testing.T) {
	object := `{"parentSessionId":null,"rootSessionId":"7","sessionId":"7","status":"completed"}`
	want := "parentSessionId: null\nrootSessionId: \"7\"\nsessionId: \"7\"\nstatus: \"completed\"\n"
	out: [256]u8
	n, ok := render_text(object, out[:])
	testing.expect(t, ok)
	testing.expect_value(t, string(out[:n]), want)
	exact: [256]u8
	m, exact_ok := render_text(object, exact[:len(want)])
	testing.expect(t, exact_ok && m == len(want))
	_, short_ok := render_text(object, exact[:len(want) - 1])
	testing.expect(t, !short_ok)
	for bad in ([]string{
		"", "{}", "null",
		`{"parentSessionId":null,"rootSessionId":"7","sessionId":"7"}`,
		`{"parentSessionId":null,"rootSessionId":"7","sessionId":"7","status":null,"workflowId":"x"}`,
		`{"rootSessionId":"7","parentSessionId":null,"sessionId":"7","status":null}`,
		`{"parentSessionId":,"rootSessionId":"7","sessionId":"7","status":null}`,
	}) {
		_, good := render_text(bad, out[:])
		testing.expectf(t, !good, "%q accepted", bad)
	}
}
