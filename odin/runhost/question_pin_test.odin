#+test
package runhost

import "core:testing"

@(private = "file")
HEAD :: `"id":"wait","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"cp"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end",
"fanoutDecl":{"items":["left","right"],"concurrency":1,"question":`

@(private = "file")
TYPED :: `{"format":"noko-plan-1",` + HEAD + `{"id":"publish","item":1,"prompt":"Publish result?","response":"boolean","required":true}}}}]}`
@(private = "file")
OLD :: `{"format":"noko-local-v1",` + HEAD + `{"item":1,"prompt":"Publish result?","response":"boolean"}}}}]}`
@(private = "file")
LOOKALIKE :: `{"format":"noko-local-v1",` + HEAD + `{"id":"publish","item":1,"prompt":"Publish result?","response":"boolean"}}}}]}`
@(private = "file")
WEAKENED :: `{"format":"noko-plan-1",` + HEAD + `{"item":1,"prompt":"Publish result?","response":"boolean"}}}}]}`

@(private = "file")
decide :: proc(source: string, agent: bool, version: Policy_Version) -> (Response_Decision, string) {
	return response_decision(transmute([]u8)source, agent, version, context.allocator)
}

@(test)
typed_question_takes_only_pinned_admission :: proc(t: ^testing.T) {
	for version in ([2]Policy_Version{.Invalid, .Plan_1}) {
		d, code := decide(TYPED, true, version)
		testing.expect_value(t, code, "")
		testing.expect(t, d.mode == .Strict && d.question)
		testing.expect(t, d.revision == sha256(transmute([]u8)string(TYPED)))
		testing.expect(t, d.instance != ([32]u8{}))
	}
	_, legacy := decide(TYPED, true, .Legacy)
	testing.expect_value(t, legacy, "invalid_plan")
	_, denied := decide(TYPED, false, .Invalid)
	testing.expect_value(t, denied, "denied")
}

@(test)
older_local_wait_is_the_only_unpinned_question :: proc(t: ^testing.T) {
	for version in ([2]Policy_Version{.Invalid, .Legacy}) {
		d, code := decide(OLD, true, version)
		testing.expect_value(t, code, "")
		testing.expect(t, d.mode == .Old_Wait && d.question && d.instance == ([32]u8{}))
		_, denied := decide(OLD, false, version)
		testing.expect_value(t, denied, "denied")
	}
	_, pinned := decide(OLD, true, .Plan_1)
	testing.expect_value(t, pinned, "invalid_plan")
	for source in ([2]string{LOOKALIKE, WEAKENED}) {
		for version in ([3]Policy_Version{.Invalid, .Legacy, .Plan_1}) {
			d, code := decide(source, true, version)
			testing.expect_value(t, code, "invalid_plan")
			testing.expect(t, d.mode == .Refused)
		}
	}
}
