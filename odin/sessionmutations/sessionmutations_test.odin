#+test
package sessionmutations

import "core:testing"
import cs "../controlsession"

@(test)
precheck_maps_each_verb_and_shape :: proc(t: ^testing.T) {
	binding := Binding{verb = .Continue, workflow_id = "w", session_id = "7", question = true}
	request := Request{verb = .Continue, workflow_id = "w", session_id = "7", input = .Answer_False}
	action, answer, code := precheck(binding, request)
	testing.expect(t, action == .Continue && !answer && code == .None)
	request.input = .Empty
	_, _, code = precheck(binding, request)
	testing.expect_value(t, code, Code.Continuation_Unsupported)
	binding.question = false
	action, _, code = precheck(binding, request)
	testing.expect(t, action == .Resume && code == .None)
	testing.expect_value(t, scope(binding), cs.Operation.Resume)
	request.verb = .Stop
	_, _, code = precheck(binding, request)
	testing.expect_value(t, code, Code.Scope_Insufficient)
}

@(private = "file")
Count :: struct {
	reads, writes: int,
}

@(private = "file")
count_observe :: proc(ctx: rawptr) -> Observation {
	(cast(^Count)ctx).reads += 1
	return {status = .Confirmed, revision = 4, outcome = .Succeeded, root = 7}
}

@(private = "file")
count_dispatch :: proc(ctx: rawptr, action: Owner_Action, answer: bool) -> Write_Result {
	(cast(^Count)ctx).writes += 1
	return {}
}

@(private = "file")
count_live :: proc(ctx: rawptr) -> bool {
	return true
}

@(test)
execute_refuses_a_foreign_authority_before_any_read :: proc(t: ^testing.T) {
	count: Count
	owner := Owner{ctx = &count, observe = count_observe, dispatch = count_dispatch, live = count_live}
	binding := Binding{verb = .Resume, workflow_id = "w", session_id = "7"}
	request := Request{verb = .Resume, workflow_id = "w", session_id = "7"}
	wrong: cs.Control
	testing.expect(t, cs.cs_init(&wrong, .Cancel, 1, 4))
	testing.expect_value(t, execute(&wrong, 1, binding, request, owner).code, Code.Scope_Insufficient)
	testing.expect_value(t, execute(nil, 1, binding, request, owner).code, Code.Scope_Insufficient)
	testing.expect_value(t, count.reads, 0)
	right: cs.Control
	testing.expect(t, cs.cs_init(&right, .Resume, 1, 4))
	first := execute(&right, 1, binding, request, owner)
	testing.expect(t, first.accepted && first.result == .Completed && first.code == .None)
	// A spent authority never answers twice.
	testing.expect_value(t, execute(&right, 1, binding, request, owner).code, Code.Control_Unavailable)
	testing.expect_value(t, count.reads, 1)
	testing.expect_value(t, count.writes, 0)
}

@(test)
diagnostics_fit_the_reserved_bytes :: proc(t: ^testing.T) {
	storage: [DIAGNOSTIC_BYTES]u8
	long := "18446744073709551615"
	for diagnostic in Diagnostic {
		text := diagnostic_text(diagnostic, long, storage[:])
		testing.expect(t, len(text) < DIAGNOSTIC_BYTES)
		testing.expect_value(t, len(text) == 0, diagnostic == .None)
	}
}
