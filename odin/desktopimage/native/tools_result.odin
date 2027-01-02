package imagenative

import dd "../../desktopdelivery"

Child_State :: enum { Invalid, Not_Started, Exited, Signalled, Timed_Out, Cancelled, Unknown }

// Supplied by the child/descriptor custody owner after checking the actual
// request, argv, cwd, environment (including empty PATH and no inherited
// DYLD settings), network authority, private scratch, and cleanup.
Tool_Execution :: struct {
	attempt, invocation: dd.ID,
	request_digest: dd.Digest,
	scope: Tool_Scope,
	intent: Tool_Intent,
	started, finished: u64,
	state: Child_State,
	exit_code: int,
	tool_before, tool_after: Named_Pin,
	keychain_before, keychain_after: Keychain_Observation,
	mount_before: Mount_Observation,
	authority_current, exact_launch, operands_held, cleanup_clean, reaped: bool,
	stdout, stderr: []u8,
	stdout_overflow, stderr_overflow: bool,
}

Submission_Kind :: enum { Invalid, App_Zip, DMG }
Notary_Verdict :: enum { Invalid, Accepted, Denied }

Notary_Reply :: struct {
	id: dd.ID,
	verdict: Notary_Verdict,
}

Submission_Receipt :: struct {
	attempt, invocation: dd.ID,
	request_digest: dd.Digest,
	kind: Submission_Kind,
	input_digest: dd.Digest,
	reply: Notary_Reply,
}

Submission_Observation :: struct {
	before, after: Named_Pin,
	// Optional independently known ID for this invocation. Reused IDs are
	// checked by their bytes, including across letter-case changes in JSON.
	expected_id: dd.ID,
	retired_ids: []dd.ID, // sourced from the owner's independently retained submission history
}

Tool_Observation :: struct {
	submission: Submission_Observation,
	mount: Mount_Observation,
	detach: Detach_Observation,
}

Tool_Receipt :: struct {
	attempt, invocation: dd.ID,
	request_digest: dd.Digest,
	scope: Tool_Scope,
	intent: Tool_Intent,
	submission: Submission_Receipt,
	attachment: Attachment,
	detached: Attachment,
}

@(private)
check_tool_execution :: proc(invocation: ^Tool_Invocation, execution: Tool_Execution) -> Tool_Error {
	if invocation == nil || invocation.word_count == 0 || invocation.id == (dd.ID{}) do return .Invalid
	if execution.invocation != invocation.id || execution.attempt != invocation.authority.attempt ||
	   execution.request_digest != invocation.authority.request_digest || execution.scope != invocation.authority.scope ||
	   execution.intent != invocation.intent {
		return .Identity
	}
	if !execution.cleanup_clean || execution.state == .Unknown ||
	   (execution.state != .Not_Started && !execution.reaped) {
		return .Recovery_Required
	}
	switch execution.state {
	case .Timed_Out:    return .Timeout
	case .Cancelled:   return .Cancelled
	case .Signalled:
		if execution.stdout_overflow || execution.stderr_overflow ||
		   len(execution.stdout) > MAX_TOOL_STREAM || len(execution.stderr) > MAX_TOOL_STREAM {
			return .Bounds
		}
		if !execution.authority_current || !execution.exact_launch do return .Authority
		if !execution.operands_held do return .Identity
		return .Failed
	case .Not_Started: return .Failed
	case .Exited:       // Check the rest of the invocation evidence below.
	case .Unknown:     return .Recovery_Required
	case .Invalid:     return .Invalid
	}
	if execution.started < invocation.start_after || execution.finished < execution.started do return .Identity
	if execution.finished >= invocation.deadline do return .Timeout
	if !execution.authority_current || !execution.exact_launch do return .Authority
	if !execution.operands_held || execution.tool_before != invocation.executable ||
	   execution.tool_after != invocation.executable {
		return .Identity
	}
	if (invocation.intent.action == .Sign || invocation.intent.action == .Submit) &&
	   (!keychain_current(invocation.keychain, execution.keychain_before) ||
	    !keychain_current(invocation.keychain, execution.keychain_after)) {
		return .Policy
	}
	if (invocation.intent.mounted || invocation.intent.action == .Detach) &&
	   !mount_current(invocation.attachment, execution.mount_before) {
		return .Identity
	}
	if execution.stdout_overflow || execution.stderr_overflow ||
	   len(execution.stdout) > MAX_TOOL_STREAM || len(execution.stderr) > MAX_TOOL_STREAM {
		return .Bounds
	}
	if execution.exit_code != 0 do return .Failed
	return .None
}

@(private)
app_submission_for :: proc(app: Submission_Receipt, authority: Tool_Authority, invocation: dd.ID) -> bool {
	return app.kind == .App_Zip && app.attempt == authority.attempt && app.request_digest == authority.request_digest &&
		app.input_digest != (dd.Digest{}) && app.reply.verdict == .Accepted && app.reply.id != (dd.ID{}) &&
		app.invocation != (dd.ID{}) && app.invocation != invocation
}

@(private)
interpret_submission :: proc(invocation: ^Tool_Invocation, stdout: []u8,
                              observation: Submission_Observation) -> (Submission_Receipt, Tool_Error) {
	if observation.before != invocation.subject || observation.after != invocation.subject do return {}, .Identity
	reply, err := parse_notary_reply(stdout)
	if err != .None do return {}, err
	if reply.verdict != .Accepted do return {}, .Rejected
	if observation.expected_id != (dd.ID{}) && observation.expected_id != reply.id do return {}, .Identity
	for retired in observation.retired_ids {
		if retired == reply.id do return {}, .Recycled
	}
	kind: Submission_Kind = .App_Zip
	if invocation.intent.target == .DMG {
		kind = .DMG
		if invocation.prior_app.reply.id == reply.id do return {}, .Recycled
	}
	return {
		attempt = invocation.authority.attempt, request_digest = invocation.authority.request_digest,
		invocation = invocation.id, kind = kind, input_digest = invocation.subject.digest, reply = reply,
	}, .None
}

// Parse only after a clean bound invocation. Failed results carry no receipt.
// The owner fences and reconciles any started Submit, Attach or Detach whose
// receipt could not be established, even when the primary error is known.
interpret_tool_result :: proc(invocation: ^Tool_Invocation, execution: Tool_Execution,
                              observation: Tool_Observation = {}) -> (Tool_Receipt, Tool_Error) {
	if err := check_tool_execution(invocation, execution); err != .None do return {}, err
	receipt := Tool_Receipt{
		attempt = invocation.authority.attempt, invocation = invocation.id,
		request_digest = invocation.authority.request_digest, scope = invocation.authority.scope,
		intent = invocation.intent,
	}
	#partial switch invocation.intent.action {
	case .Submit:
		submission, err := interpret_submission(invocation, execution.stdout, observation.submission)
		if err != .None do return {}, err
		receipt.submission = submission
	case .Attach:
		mount, err := interpret_attachment(invocation, execution.stdout, observation.mount)
		if err != .None do return {}, err
		receipt.attachment = mount
	case .Detach:
		detach := observation.detach
		if detach.attachment != invocation.attachment ||
		   detach.mountpoint_id != invocation.attachment.mountpoint_id ||
		   !detach.unmounted || !detach.device_detached {
			return {}, .Recovery_Required
		}
		receipt.detached = invocation.attachment
	case:
		if invocation.intent.mounted && !mount_current(invocation.attachment, observation.mount) {
			return {}, .Identity
		}
	}
	return receipt, .None
}
