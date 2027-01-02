#+test
package flowrun

import "../agentaccess"
import "core:testing"

@(private = "file")
TWO :: `{"format":"noko-local-v1","id":"test","entryStepId":"seed","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"a","kind":"agent"},{"id":"b","kind":"agent","agentSandbox":"read-only"}],"steps":[{"id":"seed","nodeId":"seed"},{"id":"a","nodeId":"a"},{"id":"b","nodeId":"b"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`

@(test)
omitted_is_full_and_stated_is_kept :: proc(t: ^testing.T) {
	plan, code := plan_compile(transmute([]u8)string(TWO), context.allocator)
	if !testing.expect_value(t, code, Code.None) {return}
	defer plan_release(&plan)
	testing.expectf(t, plan.nodes[1].access == {.Danger_Full_Access, .Default}, "T1-default: %v", plan.nodes[1].access)
	testing.expect_value(t, plan.nodes[2].access, agentaccess.Access{.Read_Only, .Stated})
	testing.expect_value(t, plan.nodes[0].access, agentaccess.Access{})
}

@(test)
refusals_follow_the_route_table :: proc(t: ^testing.T) {
	Row :: struct {route: Grant_Route, level: agentaccess.Level, ok: bool}
	rows := [?]Row{
		{.Claude_Code, .Read_Only, true}, {.Claude_Code, .Workspace_Write, true}, {.Claude_Code, .Danger_Full_Access, true},
		{.Codex, .Read_Only, true}, {.Codex, .Workspace_Write, true}, {.Codex, .Danger_Full_Access, true},
		{.Cursor_Acp, .Read_Only, false}, {.Antigravity, .Read_Only, false},
		{.Antigravity, .Danger_Full_Access, true}, {.Cursor_Acp, .Danger_Full_Access, true},
		{.Kiro_Acp, .Workspace_Write, false}, {.Pi_Rpc, .Workspace_Write, false}, {.Pi_Rpc, .Read_Only, true},
	}
	for row in rows {
		got := route_expresses(row.route, row.level)
		testing.expectf(t, got == row.ok, "T2-route: %v %v = %v", row.route, row.level, got)
	}
	for route in Grant_Route {
		if route == .Http_Turn {continue}
		testing.expect(t, route_expresses(route, .Locked))
	}
}

@(test)
http_turns_refuse_only_stated_levels :: proc(t: ^testing.T) {
	plan, code := plan_compile(transmute([]u8)string(TWO), context.allocator)
	if !testing.expect_value(t, code, Code.None) {return}
	defer plan_release(&plan)
	r := turns_access_check(plan)
	testing.expect(t, r.refused && r.node == "b" && r.route == "http")
	buf: [256]u8
	testing.expect_value(t, access_refusal_text(buf[:], r), "access_unsupported node=b route=http agentSandbox=read-only")
	plan_lock_access(plan)
	testing.expect(t, !turns_access_check(plan).refused, "a locked legacy plan has no stated level")
}
