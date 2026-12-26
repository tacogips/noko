#+test
package eventsserve

// Expected values are typed from docs/migration/noko-events-agents.md.

import "core:strings"
import "core:testing"

@(private = "file")
reason_of :: proc(args: []string) -> string {
	_, fault := parse_args(args)
	return fault.reason
}

@(test)
grant_options_are_complete_or_refused :: proc(t: ^testing.T) {
	out, fault := parse_args({"serve", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h"})
	testing.expect_value(t, fault.reason, "")
	testing.expect(t, out.grant.authorized)
	testing.expect_value(t, out.grant.claude, "/c")
	testing.expect_value(t, out.grant.workdir, "/w")
	testing.expect_value(t, out.grant.home, "/h")
	testing.expect_value(t, out.grant.model, "")
	testing.expect_value(t, out.grant.limit, Agent_Access.Danger_Full_Access)
	testing.expect_value(t, out.grant.max_steps, u32(256))
	testing.expect_value(t, out.grant.deadline_ms, u64(300000))

	none, plain := parse_args({"serve"})
	testing.expect_value(t, plain.reason, "")
	testing.expect(t, !none.grant.authorized)

	testing.expect_value(t, reason_of({"serve", "--authorize-launch", "--workdir", "/w", "--home", "/h"}), "incomplete launch grant")
	testing.expect_value(t, reason_of({"serve", "--authorize-launch", "--claude", "/c", "--home", "/h"}), "incomplete launch grant")
	testing.expect_value(t, reason_of({"serve", "--authorize-launch", "--claude", "/c", "--workdir", "/w"}), "incomplete launch grant")
	testing.expect_value(t, reason_of({"serve", "--authorize-launch"}), "incomplete launch grant")
	testing.expect_value(t, reason_of({"serve", "--claude", "/c"}), "incomplete launch grant")
	testing.expect_value(t, reason_of({"serve", "--workdir", "/w"}), "incomplete launch grant")
	testing.expect_value(t, reason_of({"serve", "--home", "/h"}), "incomplete launch grant")
	testing.expect_value(t, reason_of({"serve", "--model", "m"}), "incomplete launch grant")
	testing.expect_value(t, reason_of({"serve", "--max-agent-sandbox", "read-only"}), "incomplete launch grant")
	testing.expect_value(t, reason_of({"serve", "--max-steps", "1"}), "incomplete launch grant")
	testing.expect_value(t, reason_of({"serve", "--deadline-ms", "1"}), "incomplete launch grant")
	testing.expect_value(t, reason_of({"serve", "--authorize-launch", "--authorize-launch"}), "duplicate option")
	testing.expect_value(t, reason_of({"serve", "--help", "--claude", "/c"}), "")
}

@(test)
grant_values_are_bounded :: proc(t: ^testing.T) {
	full := proc(extra: []string) -> []string {
		args := make([dynamic]string, context.temp_allocator)
		append(&args, "serve", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h")
		append(&args, ..extra)
		return args[:]
	}
	STEPS :: "--max-steps must be between 1 and 256"
	DEADLINE :: "--deadline-ms must be between 1 and 86399000"
	testing.expect_value(t, reason_of(full({"--max-steps", "0"})), STEPS)
	testing.expect_value(t, reason_of(full({"--max-steps", "257"})), STEPS)
	testing.expect_value(t, reason_of(full({"--deadline-ms", "0"})), DEADLINE)
	testing.expect_value(t, reason_of(full({"--deadline-ms", "86400000"})), DEADLINE)
	for level in ([]string{"none", "no-tools", "full"}) {
		testing.expect_value(t, reason_of(full({"--max-agent-sandbox", level})), "invalid agent sandbox level")
	}
	out, fault := parse_args(full({"--max-steps", "256", "--deadline-ms", "86399000", "--max-agent-sandbox", "workspace-write"}))
	testing.expect_value(t, fault.reason, "")
	testing.expect_value(t, out.grant.max_steps, u32(256))
	testing.expect_value(t, out.grant.deadline_ms, u64(86399000))
	testing.expect_value(t, out.grant.limit, Agent_Access.Workspace_Write)
}

@(test)
claims_skips_grant_values :: proc(t: ^testing.T) {
	testing.expect(t, !claims({"--claude", "emit", "validate"}))
	testing.expect(t, claims({"--authorize-launch", "serve"}))
	testing.expect(t, claims({"__agent-run"}))
	testing.expect(t, !claims({"__agent-run", "x"}))
}

@(test)
verdict_table :: proc(t: ^testing.T) {
	ready := Agent_Facts{agents = true, granted = true, route_ok = true, level = .Read_Only, limit = .Danger_Full_Access}
	testing.expect_value(t, agent_verdict(ready), Agent_Verdict.Launch)

	f := ready
	f.agents, f.mock, f.granted = false, true, false
	testing.expect_value(t, agent_verdict(f), Agent_Verdict.In_Process)
	f = ready
	f.mock = true
	testing.expect_value(t, agent_verdict(f), Agent_Verdict.Mock)
	f.granted = false
	testing.expect_value(t, agent_verdict(f), Agent_Verdict.Mock)
	f = ready
	f.granted = false
	testing.expect_value(t, agent_verdict(f), Agent_Verdict.Not_Granted)
	f = ready
	f.level = .Unstated
	testing.expect_value(t, agent_verdict(f), Agent_Verdict.Refused)
	f = ready
	f.level = .None
	testing.expect_value(t, agent_verdict(f), Agent_Verdict.Refused)
	f = ready
	f.limit = .Unstated
	testing.expect_value(t, agent_verdict(f), Agent_Verdict.Refused)
	f = ready
	f.level, f.limit = .Workspace_Write, .Read_Only
	testing.expect_value(t, agent_verdict(f), Agent_Verdict.Above_Limit)
	f = ready
	f.route_ok = false
	testing.expect_value(t, agent_verdict(f), Agent_Verdict.Route)

	testing.expect_value(t, agent_verdict_reason(.Refused), "workflow admission failed")
	testing.expect_value(t, agent_verdict_reason(.Mock), "mock agent execution unavailable")
	testing.expect_value(t, agent_verdict_reason(.Not_Granted), "agent launch not granted")
	testing.expect_value(t, agent_verdict_reason(.Above_Limit), "agentSandbox exceeds the launch grant")
	testing.expect_value(t, agent_verdict_reason(.Route), "agentSandbox not supported by the granted agent")
	testing.expect_value(t, agent_verdict_reason(.In_Process), "")
	testing.expect_value(t, agent_verdict_reason(.Launch), "")
}

@(test)
verdict_never_exceeds_the_limit :: proc(t: ^testing.T) {
	launches := 0
	for level in Agent_Access {
		for limit in Agent_Access {
			v := agent_verdict({agents = true, granted = true, route_ok = true, level = level, limit = limit})
			if v == .Launch {
				launches += 1
				testing.expect(t, level >= .Read_Only && level <= limit)
			}
		}
	}
	// Limits read-only, workspace-write and full admit 1, 2 and 3 levels.
	testing.expect_value(t, launches, 6)
}

@(test)
launch_steps :: proc(t: ^testing.T) {
	Accepted :: struct {
		from:  Launch_Phase,
		event: Launch_Event,
		to:    Launch_Phase,
	}
	table := [?]Accepted{
		{.Idle, .Recorded, .Recorded},
		{.Recorded, .Spawned, .Started},
		{.Recorded, .Spawn_Failed, .Corrected},
		{.Started, .Confirmed, .Kept},
		{.Started, .Uncertain, .Kept},
		{.Started, .Absent, .Corrected},
	}
	accepted := 0
	for from in Launch_Phase {
		for event in Launch_Event {
			want, allowed := from, false
			for row in table {
				if row.from == from && row.event == event {
					want, allowed = row.to, true
				}
			}
			phase := from
			testing.expect_value(t, launch_step(&phase, event), allowed)
			testing.expect_value(t, phase, want)
			accepted += 1 if allowed else 0
		}
	}
	testing.expect_value(t, accepted, 6)
}

@(test)
receipt_carries_the_level :: proc(t: ^testing.T) {
	line := `{"agent_access":"danger-full-access","envelope":{"event_id":"e","occurred_at":1,"payload":{},"source_id":"s"},"event_id":"e","outcome":{"kind":"dispatched","session_id":"12"},"receipt_id":"evt-1","rule_id":"r"}`
	r, ok := parse_receipt(transmute([]u8)string(line), context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, r.agent_access, Agent_Access.Danger_Full_Access)
	out := writer(context.allocator)
	defer delete(out.bytes)
	render_receipt(&out, r)
	testing.expect_value(t, string(out.bytes[:]), line)
	receipt_destroy(&r, context.allocator)

	old := `{"envelope":{"event_id":"e","occurred_at":1,"payload":{},"source_id":"s"},"event_id":"e","outcome":{"kind":"skipped","reason":"read-only"},"receipt_id":"evt-1","rule_id":"r"}`
	before, loaded := parse_receipt(transmute([]u8)string(old), context.allocator)
	testing.expect(t, loaded)
	testing.expect_value(t, before.agent_access, Agent_Access.Unstated)
	clear(&out.bytes)
	render_receipt(&out, before)
	testing.expect_value(t, string(out.bytes[:]), old)
	receipt_destroy(&before, context.allocator)

	bad, _ := strings.replace(line, `"danger-full-access"`, `"full"`, 1, context.temp_allocator)
	_, accepted := parse_receipt(transmute([]u8)bad, context.allocator)
	testing.expect(t, !accepted)
	typed, _ := strings.replace(line, `"danger-full-access"`, `4`, 1, context.temp_allocator)
	_, accepted = parse_receipt(transmute([]u8)typed, context.allocator)
	testing.expect(t, !accepted)
}

@(test)
the_last_receipt_wins :: proc(t: ^testing.T) {
	k, other := Key{"s", "e", "r"}, Key{"s", "f", "r"}
	plan := match_and_deduplicate({k, other, k}, k, .Serve, false)
	testing.expect_value(t, plan, Plan{.Duplicate, 2, false})
}

@(test)
agent_request_round_trip :: proc(t: ^testing.T) {
	sent := Agent_Request{
		store = "/runs/1", snapshot = "00/triage/1", claude = "/bin/claude", workdir = "/work \"x\"",
		home = "/home/é", model = "m", run_id = max(u64), deadline_ms = 86_399_000, max_steps = 256,
		inputs = {{"text", "a \"quote\"\nnew line é"}, {"empty", ""}},
	}
	out := writer(context.temp_allocator)
	render_agent_request(&out, sent)
	testing.expect(t, !out.failed)
	got, ok := parse_agent_request(out.bytes[:], context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, got.store, sent.store)
	testing.expect_value(t, got.snapshot, sent.snapshot)
	testing.expect_value(t, got.claude, sent.claude)
	testing.expect_value(t, got.workdir, sent.workdir)
	testing.expect_value(t, got.home, sent.home)
	testing.expect_value(t, got.model, sent.model)
	testing.expect_value(t, got.run_id, max(u64))
	testing.expect_value(t, got.deadline_ms, u64(86_399_000))
	testing.expect_value(t, got.max_steps, u32(256))
	testing.expect_value(t, len(got.inputs), 2)
	if len(got.inputs) == 2 {
		testing.expect_value(t, got.inputs[0], Pair{"text", "a \"quote\"\nnew line é"})
		testing.expect_value(t, got.inputs[1], Pair{"empty", ""})
	}

	base := `{"claude":"/c","deadline_ms":1,"home":"/h","inputs":{"a":"b"},"max_steps":1,"model":"m","run_id":"1","snapshot":"s","store":"/s","workdir":"/w"}`
	_, ok = parse_agent_request(transmute([]u8)string(base), context.temp_allocator)
	testing.expect(t, ok)
	changes := [?][2]string{
		{`"claude":"/c",`, ``},
		{`"claude":"/c",`, `"claude":"/c","extra":"x",`},
		{`"claude":"/c",`, `"claude":"/c","claude":"/c",`},
		{`{"a":"b"}`, `{"a":1}`},
		{`"store":"/s"`, `"store":""`},
		{`"run_id":"1"`, `"run_id":"0"`},
		{`"run_id":"1"`, `"run_id":"18446744073709551616"`},
		{`"max_steps":1`, `"max_steps":257`},
		{`"deadline_ms":1`, `"deadline_ms":0`},
	}
	for change in changes {
		text, _ := strings.replace(base, change[0], change[1], 1, context.temp_allocator)
		testing.expect(t, text != base, change[1])
		_, accepted := parse_agent_request(transmute([]u8)text, context.temp_allocator)
		testing.expect(t, !accepted, text)
	}
}
