#+test
package catalog

import "core:testing"
import fp "../flowplan"

@(test)
typed_question_definition_is_refused_before_storage :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-1","id":"wait","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"cp"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end",
"fanoutDecl":{"items":["left","right"],"concurrency":1,
"question":{"id":"publish","item":1,"prompt":"Publish result?","response":"boolean","required":true}}}}]}`
	plan, diagnostic, err := compile_candidate("wait", transmute([]u8)source, candidate_caps(), context.allocator)
	defer fp.release(&plan)
	testing.expect_value(t, err, Error.Unsupported)
	testing.expect_value(t, diagnostic.code, fp.Code.Unsupported)
	testing.expect(t, plan == nil)
}
