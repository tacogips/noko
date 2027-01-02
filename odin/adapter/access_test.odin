#+test
package adapter

import "core:testing"
import agent "../../vendor/miko/agent"

// A request whose step and grant carry the same permission and level.
@(private = "file")
level_req :: proc(level: agent.Access_Level) -> Req {
	r := valid_req()
	if level != .Locked {
		r.step.permission, r.step.access = .Node_Access, level
		r.auth.permission, r.auth.access = .Node_Access, level
	}
	return r
}

// T6 / A4. Only agreeing pairs reach the driver, with the exact level.
@(test)
test_access_permission_pairs :: proc(t: ^testing.T) {
	for step_p in 0 ..= 3 {
		for step_a in 0 ..= 4 {
			for auth_p in 0 ..= 3 {
				for auth_a in 0 ..= 4 {
					r := valid_req()
					r.step.permission, r.step.access = Permission(step_p), agent.Access_Level(step_a)
					r.auth.permission, r.auth.access = Permission(auth_p), agent.Access_Level(auth_a)
					p := Probe{result = ok_result("x")}
					out := run_probe(&p, &r)
					// Permission 1 is Deny_All and pairs with level 0 (Locked) only;
					// permission 2 is Node_Access and pairs with levels 1 to 3.
					agree := step_p == auth_p && step_a == auth_a &&
					         ((step_p == 1 && step_a == 0) || (step_p == 2 && step_a >= 1 && step_a <= 3))
					testing.expectf(t, (p.opens == 1) == agree, "T6 step %v/%v auth %v/%v gave %v", step_p, step_a, auth_p, auth_a, out.reason)
					if agree {
						testing.expect_value(t, p.saw_config.access, agent.Access_Level(step_a))
						testing.expect_value(t, p.saw_config.tool_policy, agent.Tool_Policy.NoTools)
					}
					free_step_outcome(&out, context.allocator)
				}
			}
		}
	}
}

@(test)
test_authorize_access :: proc(t: ^testing.T) {
	auth := authorize(test_identity(), .Claude_Code, .Deny_All)
	testing.expect(t, !authorize_access(&auth, .Locked))
	testing.expect(t, !authorize_access(&auth, agent.Access_Level(4)))
	testing.expect_value(t, auth.permission, Permission.Deny_All)
	testing.expect(t, authorize_access(&auth, .WorkspaceWrite))
	testing.expect_value(t, auth.permission, Permission.Node_Access)
	testing.expect_value(t, auth.access, agent.Access_Level.WorkspaceWrite)

	spent := authorize(test_identity(), .Claude_Code, .Deny_All)
	spent.state = .Spent
	testing.expect(t, !authorize_access(&spent, .ReadOnly))

	acp := authorize(test_identity(), .Cursor_Acp, .Deny_All)
	testing.expect(t, !authorize_access(&acp, .ReadOnly))
	testing.expect_value(t, acp.access, agent.Access_Level.Locked)
}

@(private = "file")
Fault :: enum {
	None,
	Late_Cancel,
	Truncated,
	Empty,
	Output_Cap,
	Cleanup,
}

// T7 / A9. A turn in which a tool started and which did not succeed is unknown
// and never retry safe.
@(test)
test_tools_then_failure_is_unknown :: proc(t: ^testing.T) {
	for fault in Fault {
		for level in ([]agent.Access_Level{.ReadOnly, .WorkspaceWrite, .DangerFullAccess}) {
			r := level_req(level)
			result := ok_result("answer")
			result.tools = {started = 1}
			p := Probe{result = result}
			switch fault {
			case .None:
			case .Late_Cancel: p.cancel_at_end = true
			case .Truncated:   p.result.stop_reason = "max_tokens"
			case .Empty:       p.result.result_text = ""
			case .Output_Cap:  r.limits.max_result_bytes, r.limits.max_stream_bytes = 2, 4096
			case .Cleanup:     p.close_err = {kind = .CloseTimeout}
			}
			out := run_probe(&p, &r)
			testing.expectf(t, out.tools_ran, "T7-unknown %v tools_ran", fault)
			if fault == .None {
				testing.expectf(t, out.reason == .None, "T7 success gave %v", out.reason)
				testing.expectf(t, !out.unknown_outcome && !out.retry_safe, "T7 success flags")
			} else {
				testing.expectf(t, out.reason != .None, "T7 %v did not fail", fault)
				testing.expectf(t, out.unknown_outcome && !out.retry_safe, "T7-unknown %v %v gave %v/%v", fault, out.reason, out.unknown_outcome, out.retry_safe)
			}
			free_step_outcome(&out, context.allocator)
		}
	}
}

// A driver that failed after a tool reports an unknown outcome; that marks the
// turn at a tool level only.
@(test)
test_unknown_driver_failure_marks_tools_only_at_a_tool_level :: proc(t: ^testing.T) {
	for level in ([]agent.Access_Level{.Locked, .DangerFullAccess}) {
		r := level_req(level)
		p := Probe{prompt_err = {kind = .Transport, unknown_outcome = true, retryable = true}}
		out := run_probe(&p, &r)
		testing.expect_value(t, out.tools_ran, level != .Locked)
		testing.expect(t, !out.retry_safe)
		free_step_outcome(&out, context.allocator)
	}
}

// T8. A denial stops a locked turn and leaves a tool-level turn running.
@(test)
test_permission_denied_by_level :: proc(t: ^testing.T) {
	events := [?]agent.Event{{kind = .PermissionDenied, text = SECRET_TEXT}}
	for level in ([]agent.Access_Level{.Locked, .ReadOnly, .WorkspaceWrite, .DangerFullAccess}) {
		r := level_req(level)
		c := Collector{}
		p := Probe{events = events[:], result = ok_result("fine")}
		out := run_probe(&p, &r, collector_sink(&c))
		if level == .Locked {
			testing.expect_value(t, out.reason, Reason.Permission_Denied)
			testing.expect_value(t, c.denials, 0)
		} else {
			testing.expect_value(t, out.reason, Reason.None)
			testing.expect_value(t, out.result_text, "fine")
			testing.expect_value(t, c.denials, 1)
		}
		free_step_outcome(&out, context.allocator)
	}
}
