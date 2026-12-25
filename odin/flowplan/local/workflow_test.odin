#+test
package local

import "core:testing"
import fp ".."
import fr "../../flowrun"

@(test)
calls_are_counted_and_versioned :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"{}"},{"id":"w","kind":"workflow","workflow":{"id":"c"}}],"steps":[{"id":"s","nodeId":"s"},{"id":"a","nodeId":"w"},{"id":"b","nodeId":"w"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}},{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`
	p, d := fp.compile(transmute([]u8)string(source), nil, context.allocator)
	if !testing.expect_value(t, d.code, fp.Code.None) {return}
	defer fp.release(&p)
	v, code := make_view(&p, context.allocator)
	if !testing.expect_value(t, code, fp.Code.None) {return}
	defer release_view(&v)
	testing.expect_value(t, v.plan.calls, 2)
	testing.expect_value(t, v.plan.versioned, 2)
	testing.expect_value(t, v.plan.dynamics, 0)
	testing.expect_value(t, v.plan.nodes[1].kind, fr.Node_Kind.Workflow)
}
