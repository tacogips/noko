#+test
package planhost

import "core:testing"
import fp "../flowplan"

WINDOW_SRC :: `{"format":"noko-plan-1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["a","b"],"concurrency":2,"window":true}}}]}`

AGENT_WINDOW_SRC :: `{"format":"noko-plan-1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"w","kind":"agent"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"w"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["a"],"concurrency":1,"window":true}}}]}`

@(test)
test_open_closed_refuses_window_and_checked_admits :: proc(t: ^testing.T) {
	src := transmute([]u8)string(WINDOW_SRC)
	closed, d := open(src, nil, local_caps(false), context.allocator)
	testing.expect(t, d.code != .None)
	testing.expect(t, closed == nil)

	plan, d2 := open_checked(src, nil, local_caps(false), context.allocator)
	testing.expect_value(t, d2.code, fp.Code.None)
	defer fp.release(&plan)
	w, ok := fp.window_total(&plan)
	testing.expect(t, ok)
	testing.expect_value(t, w, u32(2))
}

@(test)
test_open_checked_denial_releases_and_returns_zero_owner :: proc(t: ^testing.T) {
	// Admission still runs. An agent step without the agent bit is denied and
	// the compiled owner is freed here, which the tracking allocator checks.
	plan, d := open_checked(transmute([]u8)string(AGENT_WINDOW_SRC), nil, local_caps(false), context.allocator)
	testing.expect(t, d.code != .None)
	testing.expect(t, plan == nil)
}

@(test)
test_open_checked_matches_open_for_legacy_sources :: proc(t: ^testing.T) {
	src := transmute([]u8)string(`{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"s","nodeId":"seed"}],"transitions":[]}`)
	a, da := open(src, nil, local_caps(false), context.allocator)
	b, db := open_checked(src, nil, local_caps(false), context.allocator)
	testing.expect_value(t, da.code, db.code)
	if da.code == .None && db.code == .None {
		sa, _ := fp.summary(&a)
		sb, _ := fp.summary(&b)
		testing.expect_value(t, sa.revision, sb.revision)
		testing.expect_value(t, sa.instance, sb.instance)
		testing.expect_value(t, sa.max_issues, sb.max_issues)
	}
	fp.release(&a)
	fp.release(&b)
}
