#+test
package webactions

import "core:testing"

@(test)
routes_match_only_the_six_shapes :: proc(t: ^testing.T) {
	accepted := []struct {
		path: string,
		op:   Op,
	} {
		{"api/v1/instances", .Create},
		{"api/v1/instances/a/actions", .Action},
		{"api/v1/instances/a/runs", .Run},
		{"api/v1/instances/a/cancel", .Cancel},
		{"api/v1/instances/a/reload", .Reload},
		{"api/v1/instances/a/executions/7/cancel", .Cancel_Session},
	}
	for row in accepted {
		route, ok := match_path(row.path)
		testing.expect(t, ok && route.op == row.op, row.path)
	}
	refused := []string {
		"api/v1/instance",
		"api/v1/instancesx",
		"api/v1/instances/a",
		"api/v1/instances/a/run",
		"api/v1/instances/a/runs/x",
		"api/v1/instances/a/executions/7",
		"api/v1/instances/a/executions/7/runs",
		"api/v1/workflows/a/runs",
	}
	for path in refused {
		_, ok := match_path(path)
		testing.expect(t, !ok, path)
	}
}

@(test)
bodies_need_exact_string_members :: proc(t: ^testing.T) {
	create := Route{op = .Create}
	parse_text :: proc(route: Route, body: string) -> (Request, Parse_Error) {
		return parse(route, transmute([]u8)body)
	}
	request, why := parse_text(create, ` { "identity":"a\u002db" , "workflow":"report"} `)
	testing.expect_value(t, why, Parse_Error.None)
	testing.expect_value(t, name_string(&request.identity), "a-b")
	testing.expect_value(t, name_string(&request.workflow), "report")
	invalid := []string {
		``, `{}`, `[]`, `{"identity":"a"}`, `{"identity":"a","workflow":1}`,
		`{"identity":"a","workflow":"w","extra":"x"}`, `{"identity":"a","workflow":"w","generation":"1"}`,
		`{"identity":"a","identity":"a","workflow":"w"}`, `{"identity":"a","id\u0065ntity":"a","workflow":"w"}`,
		`{"identity":"a","workflow":"w"}x`, `{"identity":"a","workflow":"w",}`,
		`{"identity":"a","workflow":"\ud800"}`, "{\"identity\":\"a\",\"workflow\":\"\xff\"}",
	}
	for body in invalid {
		_, reason := parse_text(create, body)
		testing.expect_value(t, reason, Parse_Error.Invalid_Body)
	}
	for body in ([]string{`{"identity":"..","workflow":"w"}`, `{"identity":"a/b","workflow":"w"}`, `{"identity":"a","workflow":""}`}) {
		_, reason := parse_text(create, body)
		testing.expect_value(t, reason, Parse_Error.Invalid_Id)
	}
	run := Route{op = .Run, identity = "a"}
	for body in ([]string{`{"generation":"0"}`, `{"generation":"01"}`, `{"generation":"-1"}`, `{"generation":"18446744073709551616"}`}) {
		_, reason := parse_text(run, body)
		testing.expect_value(t, reason, Parse_Error.Invalid_Id)
	}
	top, top_why := parse_text(run, `{"generation":"18446744073709551615"}`)
	testing.expect(t, top_why == .None && top.generation == max(u64))
	_, execution := parse_text({op = .Cancel_Session, identity = "a", execution = "07"}, `{"generation":"1"}`)
	testing.expect_value(t, execution, Parse_Error.Invalid_Id)
	_, action := parse_text({op = .Action, identity = "a"}, `{"generation":"1","action":"restart"}`)
	testing.expect_value(t, action, Parse_Error.Invalid_Body)
}

@(private = "file")
step :: proc(t: ^Target, c: Command) -> Receipt {
	receipt: Receipt
	t^, receipt = commit(t^, decide(t^, c, true), true)
	return receipt
}

@(test)
transitions_reserve_one_session_and_replay_receipts :: proc(t: ^testing.T) {
	target: Target
	testing.expect_value(t, step(&target, {kind = .Run, generation = 1, session = 5}).outcome, Outcome.Unknown)
	testing.expect_value(t, step(&target, {kind = .Create, plan = 1}).outcome, Outcome.Created)
	testing.expect_value(t, step(&target, {kind = .Start, generation = 1}).outcome, Outcome.Applied)
	first := step(&target, {kind = .Run, generation = 2, session = 5})
	testing.expect_value(t, first, Receipt{.Accepted, 3, .Running, 5})
	repeat := decide(target, {kind = .Run, generation = 2, session = 9}, true)
	testing.expect(t, repeat.replay && repeat.effect == .None && repeat.receipt == first)
	testing.expect_value(t, step(&target, {kind = .Run, generation = 3, session = 9}).outcome, Outcome.Busy)
	testing.expect_value(t, step(&target, {kind = .Cancel_Session, generation = 3, session = 9}).outcome, Outcome.Unknown_Execution)
	testing.expect_value(t, step(&target, {kind = .Cancel, generation = 3}).outcome, Outcome.Accepted)
	testing.expect_value(t, target.generation, u64(3))
	_, stale := settle(target, 9, false)
	testing.expect(t, !stale)
	done, applied := settle(target, 5, false)
	testing.expect(t, applied && done.phase == .Open && done.generation == 3)
	frozen, _ := settle(target, 5, true)
	testing.expect_value(t, decide(frozen, {kind = .Run, generation = 3, session = 9}, true).receipt.outcome, Outcome.Frozen)
	testing.expect_value(t, decide(done, {kind = .Start, generation = 3}, false).receipt.outcome, Outcome.Forbidden)
}

@(test)
failed_effects_and_exhaustion_change_nothing :: proc(t: ^testing.T) {
	testing.expect(t, version_fits(0, 1) && version_fits(max(u64) - 1, 1) && version_fits(max(u64), 0))
	testing.expect(t, !version_fits(max(u64), 1))
	target := Target{phase = .Open, generation = 4, plan = 1}
	decision := decide(target, {kind = .Run, generation = 4, session = 5}, true)
	kept, receipt := commit(target, decision, false)
	testing.expect(t, kept == target && receipt.outcome == .Unavailable)
	full := Target{phase = .Open, generation = max(u64), plan = 1}
	for command in ([]Command {
		{kind = .Stop, generation = max(u64)},
		{kind = .Run, generation = max(u64), session = 5},
		{kind = .Reload, generation = max(u64), plan = 2},
	}) {
		refused := decide(full, command, true)
		testing.expect(t, refused.receipt.outcome == .Exhausted && refused.next == full)
	}
}

@(test)
replies_carry_only_public_values :: proc(t: ^testing.T) {
	out: [REPLY_BYTES]u8
	status, body := render(out[:], "a", {.Accepted, max(u64), .Running, max(u64)})
	testing.expect_value(t, status, 202)
	testing.expect_value(t, body, `{"identity":"a","generation":"18446744073709551615","state":"running","sessionId":"18446744073709551615"}`)
	status, body = render(out[:], "a", {outcome = .Stale})
	testing.expect_value(t, status, 409)
	testing.expect_value(t, body, `{"error":"stale_generation"}`)
}
