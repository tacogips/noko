#+test
package planhost

import "core:testing"
import fp "../flowplan"

@(test)
watched_open_retains_step_timeout_and_checks_agent_capability :: proc(t: ^testing.T) {
	prefix :: `{"format":"noko-plan-1","id":"w","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"agent","kind":"agent"}],"steps":[{"id":"s","nodeId":"seed"},{"id":"a","nodeId":"agent","timeoutMs":`
	suffix :: `}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
	source := transmute([]u8)string(prefix + "1" + suffix)
	for window in ([2]bool{false, true}) {
		plan, d := open_watched(source, local_caps(true), window, context.allocator)
		defer fp.release(&plan)
		testing.expect_value(t, d.code, fp.Code.None)
		if plan == nil {continue}
		testing.expect_value(t, fp.step_timeout_ms(&plan, 0), u64(0))
		testing.expect_value(t, fp.step_timeout_ms(&plan, 1), u64(1))
	}
	refused, d := open_watched(source, local_caps(false), false, context.allocator)
	defer fp.release(&refused)
	testing.expect(t, refused == nil)
	testing.expect_value(t, d.code, fp.Code.Denied)
}
