#+test
package runhost

// Typed boundary of the guarded control entry. No store is created or opened:
// every refusal here happens before the first filesystem access.

import "core:testing"

@(private)
CONTROL_GRANT :: [?]string{"--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work", "--home", "/tmp/home"}

@(private = "file")
admit_never :: proc(ctx: rawptr) -> bool {
	return false
}

@(test)
test_control_request_uses_the_cli_grammar :: proc(t: ^testing.T) {
	grant := CONTROL_GRANT
	cancel, ok := control_request(.Cancel, "7", "/tmp/store-x", "12", "", nil)
	testing.expect(t, ok)
	testing.expect_value(t, cancel.op, Operation.Cancel)
	testing.expect_value(t, cancel.run_id, u64(7))
	resume, ok2 := control_request(.Resume, "7", "/tmp/store-x", "12", "", grant[:])
	testing.expect(t, ok2 && resume.has_grant)
	bare, ok3 := control_request(.Resume, "7", "/tmp/store-x", "12", "", nil)
	testing.expect(t, ok3 && !bare.has_grant)
	cont, ok4 := control_request(.Continue, "7", "/tmp/store-x", "12", Q_OK, grant[:])
	testing.expect(t, ok4 && cont.has_grant)
	testing.expect_value(t, cont.if_revision, u32(12))
	testing.expect_value(t, cont.question_id, Q_OK)
}

@(test)
test_control_request_rejects_invalid_operands :: proc(t: ^testing.T) {
	grant := CONTROL_GRANT
	_, ok := control_request(.Cancel, "7", "/tmp/store-x", "12", "", grant[:])
	testing.expect(t, !ok, "cancel takes no grant")
	_, ok = control_request(.Continue, "7", "/tmp/store-x", "12", Q_OK, nil)
	testing.expect(t, !ok, "continue needs the grant")
	_, ok = control_request(.Continue, "7", "/tmp/store-x", "12", "abc", grant[:])
	testing.expect(t, !ok, "malformed question id")
	_, ok = control_request(.Resume, "0", "/tmp/store-x", "12", "", nil)
	testing.expect(t, !ok, "zero run id")
	_, ok = control_request(.Resume, "07", "/tmp/store-x", "12", "", nil)
	testing.expect(t, !ok, "noncanonical run id")
	_, ok = control_request(.Resume, "7", "relative", "12", "", nil)
	testing.expect(t, !ok, "relative root")
	_, ok = control_request(.Resume, "7", "/tmp/store-x", "0", "", nil)
	testing.expect(t, !ok, "zero revision")
	_, ok = control_request(.Resume, "7", "/tmp/store-x", "4097", "", nil)
	testing.expect(t, !ok, "revision above the maximum")
	_, ok = control_request(.Status, "7", "/tmp/store-x", "12", "", nil)
	testing.expect(t, !ok, "status is not a control operation")
	_, ok = control_request(.Run, "7", "/tmp/store-x", "12", "", nil)
	testing.expect(t, !ok, "run is not a control operation")
}

@(test)
test_control_execute_refuses_a_bad_guard_before_any_store_access :: proc(t: ^testing.T) {
	req, ok := control_request(.Resume, "7", "/CANARY-NO-SUCH-ROOT/store", "12", "", nil)
	testing.expect(t, ok)
	guard := Control_Guard{op = .Resume, revision = 12, admit = admit_never}
	cases := []Control_Guard{
		{op = .Resume, revision = 12}, // no admission callback
		{op = .Resume, revision = 0, admit = admit_never},
		{op = .Resume, revision = 4097, admit = admit_never},
		{op = .Cancel, revision = 12, admit = admit_never}, // scope differs from the request
	}
	for i in 0 ..< len(cases) {
		res := control_execute(req, &cases[i], native_platform(), context.allocator)
		testing.expect_value(t, res.outcome, Control_Outcome.Failed)
		testing.expect_value(t, cases[i].owner_checks, 0)
	}
	testing.expect_value(t, control_execute(req, nil, native_platform(), context.allocator).outcome, Control_Outcome.Failed)
	// A valid guard on a root that does not exist is unavailable or failed, never a success.
	res := control_execute(req, &guard, native_platform(), context.allocator)
	testing.expect(t, res.outcome != .Confirmed)
	testing.expect_value(t, guard.owner_checks, 0)
	testing.expect_value(t, guard.admissions, 0)
	// The continue revision must equal the launch revision.
	grant := CONTROL_GRANT
	creq, cok := control_request(.Continue, "7", "/CANARY-NO-SUCH-ROOT/store", "12", Q_OK, grant[:])
	testing.expect(t, cok)
	g := Control_Guard{op = .Continue, revision = 11, admit = admit_never}
	testing.expect_value(t, control_execute(creq, &g, native_platform(), context.allocator).outcome, Control_Outcome.Refused)
}

@(test)
test_control_result_classifies_report_codes :: proc(t: ^testing.T) {
	out: Report
	report_error(&out, "denied")
	testing.expect_value(t, control_result(&out).outcome, Control_Outcome.Refused)
	report_error(&out, "stale_question")
	testing.expect_value(t, control_result(&out).outcome, Control_Outcome.Refused)
	report_error(&out, "stale_control")
	testing.expect_value(t, control_result(&out).outcome, Control_Outcome.Refused)
	report_error(&out, "busy_acquire")
	testing.expect_value(t, control_result(&out).outcome, Control_Outcome.Unavailable)
	report_error(&out, "missing_acquire")
	testing.expect_value(t, control_result(&out).outcome, Control_Outcome.Unavailable)
	report_error(&out, "unconfirmed")
	testing.expect_value(t, control_result(&out).outcome, Control_Outcome.Failed)
	out = {}
	out.kind = .View_Report
	out.view.revision = 5
	res := control_result(&out)
	testing.expect_value(t, res.outcome, Control_Outcome.Confirmed)
	testing.expect_value(t, res.revision, u64(5))
	out.kind = .Pending_Cancel
	testing.expect_value(t, control_result(&out).outcome, Control_Outcome.Failed)
}
