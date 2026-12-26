#+test
package runstate

import fc "../flowcore"
import "core:testing"

// A plan with a data step and no command writes version 4 records.
@(test)
a_data_plan_needs_the_version_four_header :: proc(t: ^testing.T) {
	plan, code := fc.plan_compile(transmute([]u8)string(`{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`), context.allocator)
	if !testing.expect_value(t, code, fc.Code.None) {return}
	defer fc.plan_release(&plan)
	s := new(Workspace)
	defer free(s)
	header := Header{identity = {run_id = 1, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 1000}
	testing.expect(t, create(s, plan, header))
	// What flowplan/local does for a sleep or data step.
	plan.nodes[0].kind = .Data
	plan.versioned = 1
	testing.expect(t, !create(s, plan, header))
	header.commands = true
	testing.expect(t, create(s, plan, header))
}
