#+test
package decide

import "core:testing"

@(private = "file")
good :: proc() -> Facts {
	return {
		run_right = true, admitted = true, live = true, source_match = true, route_approved = true,
		selected_unique = true, selected = 2, candidate = 2, max_steps = 5, host_max = 256, plan_max = 9,
		elapsed_ms = 4, timeout_ms = 5,
	}
}

@(private = "file")
bound :: proc() -> Binding {
	return {workflow = "w", sequence = 1, step = "b", ordinal = 2, node = "n", route = .Pass}
}

@(test)
every_refusal_fact_blocks_issue :: proc(t: ^testing.T) {
	testing.expect_value(t, issue_verdict(good(), true, 0), Verdict.Issue)
	testing.expect_value(t, issue_verdict({}, true, 0), Verdict.Denied)
	f := good(); f.admitted = false
	testing.expect_value(t, issue_verdict(f, true, 0), Verdict.Not_Admitted)
	f = good(); f.source_match = false
	testing.expect_value(t, issue_verdict(f, true, 0), Verdict.Stale)
	f = good(); f.live = false
	testing.expect_value(t, issue_verdict(f, true, 0), Verdict.Stale)
	f = good(); f.route_approved = false
	testing.expect_value(t, issue_verdict(f, true, 0), Verdict.Route)
	f = good(); f.candidate = 0
	testing.expect_value(t, issue_verdict(f, true, 0), Verdict.Entry)
	testing.expect_value(t, issue_verdict(good(), false, 0), Verdict.Unreserved)
	testing.expect_value(t, issue_verdict(good(), true, 1), Verdict.Spent)
	f = good(); f.plan_max = 0
	testing.expect_value(t, issue_verdict(f, true, 0), Verdict.No_Budget)
	f = good(); f.cancelled = true
	testing.expect_value(t, issue_verdict(f, true, 0), Verdict.Cancelled)
	f = good(); f.elapsed_ms = f.timeout_ms
	testing.expect_value(t, issue_verdict(f, true, 0), Verdict.Expired)
}

@(test)
one_issue_and_one_settlement :: proc(t: ^testing.T) {
	s, ok := reserve({}, bound(), 7)
	testing.expect(t, ok)
	_, again := reserve(s, bound(), 8)
	testing.expect(t, !again)
	v: Verdict
	s, v = issue(s, bound(), good())
	testing.expect_value(t, v, Verdict.Issue)
	_, v = issue(s, bound(), good())
	testing.expect_value(t, v, Verdict.Spent)
	_, early := settle(s, bound(), 7, .Completed, false, false)
	testing.expect(t, !early)
	s, ok = join(s, 7)
	testing.expect(t, ok)
	other := bound(); other.route = .Agent
	_, wrong_route := settle(s, other, 7, .Completed, false, false)
	_, wrong_ticket := settle(s, bound(), 8, .Completed, false, false)
	testing.expect(t, !wrong_route && !wrong_ticket)
	s, ok = settle(s, bound(), 7, .Completed, true, false)
	testing.expect(t, ok)
	testing.expect_value(t, s.status, Status.Cancelled)
	_, twice := settle(s, bound(), 7, .Completed, false, false)
	testing.expect(t, !twice)
}

@(test)
binding_compares_every_identity_field :: proc(t: ^testing.T) {
	base := bound()
	changed: [10]Binding
	for &b in changed {b = base}
	changed[0].authority[0] = 1
	changed[1].workflow = "x"
	changed[2].sequence = 2
	changed[3].revision[0] = 1
	changed[4].instance[0] = 1
	changed[5].step = "c"
	changed[6].ordinal = 3
	changed[7].node = "m"
	changed[8].route = .Fail
	changed[9].input[31] = 1
	for b in changed {testing.expect(t, !same_binding(base, b))}
	testing.expect(t, same_binding(base, base))
}
