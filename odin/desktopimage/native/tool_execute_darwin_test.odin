#+test

#+build darwin
package imagenative

import "core:mem"
import "core:sys/posix"
import "core:testing"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"

Execute_Test_Fault :: enum {
	Clean, Bad_Boundary, Nil_Invocation, Count, Requirement, Unused, Backing, Final_Vector,
	Return_Mutation, Cancel_Before, Cancel_Live, Timeout, Overflow_Signal, Overflow_Exit, Lost_Child,
	Overflow_Late_Exit, Overflow_And_Lost, Signal, Exit_Seven, No_Spawn, Ambiguous_Spawn, Writer_Close, Never_EOF,
	Recheck_Pre, Recheck_Post, Grant_Loss, Stale_Clock, Dispatch_Lost, Dispatch_Mismatch, Accepted_Lost,
	Accepted_Mismatch, Malformed, Recycled, Changed_Subject,
}

Execute_Test :: struct {
	t: ^testing.T,
	fault: Execute_Test_Fault,
	calls, finals, live, pre, post, dispatches, acceptances: int,
	cancel: bool,
	retired: [1]dd.ID,
}

execute_test_cancelled :: proc(data: rawptr) -> bool {
	return (^Execute_Test)(data).cancel
}

execute_test_current :: proc(data: rawptr, check: Tool_Host_Check) -> (Tool_Host_Facts, Engine_Outcome) {
	s := (^Execute_Test)(data)
	s.live += 1
	if s.fault == .Grant_Loss && s.finals > 0 do return {}, engine_refuse(.Authority)
	f := Tool_Host_Facts{
		checked = check, grant = check.boundary.grant, now = tool_preflight_clock(4),
		consumed = true, custody = true, immutable_names = true, native_identity = true, effects_enforced = true,
	}
	if s.fault == .Stale_Clock do f.now = 1
	if check.intent.action == .Submit {
		ff := fixture()
		f.keychain = ff.keychain
		if check.intent.target == .DMG {
			f.prior_app = {ff.authority.attempt, {0 = 77}, ff.authority.request_digest, .App_Zip,
				ff.zip.digest, {FAKE_APP_UUID, .Accepted}}
		}
	}
	return f, engine_ok()
}

execute_test_recheck :: proc(p: ^Tool_Preparation, boundary: Engine_Boundary, post: bool) ->
	(Named_Pin, Keychain_Observation, Engine_Outcome) {
	s := (^Execute_Test)(p.host.data)
	testing.expect_value(s.t, boundary, p.boundary)
	if post {
		s.post += 1
		if s.fault == .Recheck_Post do return {}, {}, engine_refuse(.Stale)
		if p.intent.action == .Submit {
			slot := Tool_Operand_Slot.ZIP if p.intent.target == .App else Tool_Operand_Slot.DMG
			p.after[slot] = p.operands.nodes[slot].pin
			if s.fault == .Changed_Subject do p.after[slot].file.content.length += 1
		}
	} else {
		s.pre += 1
		if s.fault == .Recheck_Pre do return {}, {}, engine_refuse(.Stale)
	}
	return p.facts.tool, p.facts.keychain, engine_ok()
}

execute_test_dispatch :: proc(data: rawptr, boundary: Engine_Boundary, dispatch: Engine_Submission_Dispatch) ->
	(Engine_Submission_Dispatch, dd.ID, []dd.ID, Engine_Outcome) {
	s := (^Execute_Test)(data)
	s.dispatches += 1
	testing.expect(s.t, boundary.step == .App_Accept || boundary.step == .Dmg_Accept)
	testing.expect_value(s.t, dispatch.input.length, 17)
	if s.fault == .Dispatch_Lost do return {}, {}, nil, {.Unknown, .IO, .None}
	ack := dispatch
	if s.fault == .Dispatch_Mismatch do ack.input.length += 1
	if s.fault == .Recycled do return ack, {}, s.retired[:], engine_ok()
	return ack, {}, nil, engine_ok()
}

execute_test_accepted :: proc(data: rawptr, boundary: Engine_Boundary, acceptance: Approval_Accepted) ->
	(Approval_Accepted, Engine_Outcome) {
	s := (^Execute_Test)(data)
	s.acceptances += 1
	testing.expect_value(s.t, s.dispatches, 1)
	testing.expect_value(s.t, s.post, 1)
	testing.expect_value(s.t, acceptance.submission_id, FAKE_APP_UUID if boundary.step == .App_Accept else FAKE_DMG_UUID)
	if s.fault == .Accepted_Lost do return {}, {.Unknown, .IO, .None}
	if s.fault == .Accepted_Mismatch do return {}, engine_ok()
	return acceptance, engine_ok()
}

execute_test_child :: proc(r: local.Image_Child_Request, checks: local.Image_Child_Checks,
	stdout, stderr: ^[MAX_TOOL_STREAM]u8) -> local.Image_Child_Result {
	c := (^Native_Tool_Call)(checks.data)
	s := (^Execute_Test)(c.owner.cancel_data)
	s.calls += 1
	testing.expect(s.t, r.deadline > r.start_after)
	testing.expect_value(s.t, r.request_deadline, c.owner.request_deadline)
	if r.action == .Submit {
		is_app := c.record.boundary.step == .App_Accept
		want := [?]string{FIXTURE_NOTARY, "submit", FIXTURE_ZIP if is_app else FIXTURE_DMG,
			"--keychain-profile", FIXTURE_PROFILE, "--keychain", FIXTURE_KEYCHAIN, "--wait", "--output-format", "json"}
		testing.expect_value(s.t, len(r.words), len(want))
		for word, i in r.words do testing.expect_value(s.t, word, want[i])
		testing.expect_value(s.t, s.dispatches, 1)
	} else {
		want := [?]string{"/usr/bin/codesign", "--verify", "--strict", "--verbose=2", "-R", FIXTURE_REQUIREMENT, FIXTURE_DMG}
		testing.expect_value(s.t, len(r.words), len(want))
		for word, i in r.words do testing.expect_value(s.t, word, want[i])
	}
	submitted := r
	if s.fault == .Final_Vector {
		mutated: [MAX_TOOL_WORDS]string
		n := copy(mutated[:], submitted.words)
		mutated[2] = "--wrong"
		submitted.words = mutated[:n]
		return {no_spawn = true, primary = checks.final_check(checks.data, submitted), exit_code = -1}
	}
	status := checks.final_check(checks.data, submitted)
	if !testing.expect_value(s.t, status, .None) do return {no_spawn = true, primary = status, exit_code = -1}
	s.finals += 1
	if s.fault == .No_Spawn do return {no_spawn = true, spawn_attempted = true, primary = .IO, exit_code = -1}
	if s.fault == .Ambiguous_Spawn do return {spawn_attempted = true, primary = .IO, cleanup = .Recovery_Required}
	child := local.Image_Child_Result{
		spawn_attempted = true, launched = true, exact_launch = true, started = tool_preflight_clock(4),
		exact_reap = true, exit_observed = true, group_absent = true,
		stdout = {eof = true}, stderr = {eof = true},
	}
	if status = checks.current(checks.data, child.started); status != .None {
		child.primary, child.status, child.exit_code = status, 9, -1
	}
	if r.action == .Submit {
		bytes := FAKE_APP_JSON if c.record.boundary.step == .App_Accept else FAKE_DMG_JSON
		if s.fault == .Malformed do bytes = FAKE_APP_JSON + "{}"
		child.stdout.count = copy(stdout[:], bytes)
	}
	#partial switch s.fault {
	case .Return_Mutation: c.invocation.words[1] = "--mutated"
	case .Cancel_Live:
		s.cancel = true
		if checks.cancelled(checks.data) do child.primary = .Cancelled
		child.status, child.exit_code = 9, -1
	case .Timeout: child.primary, child.status, child.exit_code = .Timeout, 9, -1
	case .Overflow_Signal, .Overflow_Exit, .Overflow_Late_Exit, .Overflow_And_Lost:
		child.primary = .Bounds
		child.stdout = {count = MAX_TOOL_STREAM, overflow = true, discarded = 1}
		if s.fault != .Overflow_Exit && s.fault != .Overflow_Late_Exit do child.status, child.exit_code = 9, -1
		if s.fault == .Overflow_And_Lost do child.lost_custody, child.group_absent = true, false
	case .Lost_Child: child.lost_custody, child.exact_reap, child.group_absent = true, false, false
	case .Signal: child.status, child.exit_code = 15, -1
	case .Exit_Seven: child.status, child.exit_code = 7 << 8, 7
	case .Writer_Close: child.cleanup, child.status, child.exit_code = .IO, 7 << 8, 7
	case .Never_EOF: child.stdout.eof = false
	case:
	}
	child.finished = tool_preflight_clock(4)
	if s.fault == .Overflow_Late_Exit do child.finished = r.deadline
	return child
}

execute_test_prepare :: proc(t: ^testing.T, o: ^Native_Tool_Executor, state: ^Execute_Test,
	invocation: ^Tool_Invocation, effect: Engine_Boundary, intent: Tool_Intent, subject: Named_Pin,
	allocator: mem.Allocator) -> bool {
	state.t = t
	f := fixture()
	now := tool_preflight_clock(4)
	if effect.grant.operation == .Verify do f.authority.scope = .Candidate
	f.authority.deadline = now + 30_000_000_000
	for &timeout in f.policy.timeout do timeout = 10_000_000_000
	f.policy.timeout[.Invalid] = 0
	facts := fixture_preflight(&f, tool_for(intent), 42, subject)
	facts.now = now
	if intent.action == .Submit && intent.target == .DMG {
		facts.prior_app = {f.authority.attempt, {0 = 77}, f.authority.request_digest, .App_Zip,
			f.zip.digest, {FAKE_APP_UUID, .Accepted}}
	}
	expected, built := build_tool(&f.policy, f.authority, f.paths, intent, facts)
	if !testing.expect_value(t, built, .None) do return false
	b := effect
	b.grant.deadline = f.authority.deadline
	p := &o.prepared
	pipes: [2]posix.FD
	if !testing.expect_value(t, posix.pipe(&pipes), .OK) do return false
	p.active, p.expected, p.facts, p.policy = true, expected, facts, f.policy
	p.boundary, p.intent, p.paths, p.authority = b, intent, f.paths, f.authority
	p.host = {state, execute_test_current}
	p.operands.prior_app, p.operands.keychain = facts.prior_app, facts.keychain
	p.executable.count, p.executable.fd[0], p.executable.pin = 1, pipes[0], facts.tool
	p.operands.nodes[.Work] = {open = true, fd = pipes[1], path = FIXTURE_ROOT, pin = {stat = {id = {9, 90}}}}
	if intent.action == .Submit {
		slot := Tool_Operand_Slot.ZIP if intent.target == .App else Tool_Operand_Slot.DMG
		p.operands.nodes[slot] = {path = subject.path, pin = {
			stat = {id = subject.id}, file = {id = subject.id, content = {17, subject.digest}},
		}}
	}
	r, allocated := new(Native_Tool_Record, allocator)
	if !testing.expect_value(t, allocated, .None) do return false
	r.allocator, r.id, r.boundary = allocator, facts.invocation_id, b
	o.records[0], o.count, o.pending = r, 1, r
	o.engine_clock, o.request_deadline = now, now + 40_000_000_000
	o.cancel_data, o.cancelled = state, execute_test_cancelled
	o.retention = {state, execute_test_dispatch, execute_test_accepted}
	invocation^ = p.expected
	return true
}

execute_test_terminal_failure :: proc(t: ^testing.T, fault: Execute_Test_Fault, invocation: ^Tool_Invocation,
	execution: Tool_Execution, observed: Tool_Observation, result: Engine_Outcome, record: ^Native_Tool_Record) {
	Expected :: struct {
		primary: dd.Error,
		wait_status, exit_code: i32,
		retained, interpreted: Tool_Error,
		callback, engine: Engine_Outcome,
	}
	want: Expected
	complete := Engine_Outcome{.Complete, .None, .None}
	#partial switch fault {
	case .Overflow_Signal:
		want = {.Bounds, 9, -1, .Bounds, .Bounds, complete, {.Failed, .Bounds, .None}}
	case .Grant_Loss:
		want = {.Authority, 9, -1, .Authority, .Authority, complete, {.Failed, .Authority, .None}}
	case .Signal:
		want = {.None, 15, -1, .Failed, .Failed, complete, {.Failed, .IO, .None}}
	case .Exit_Seven:
		want = {.None, 7 << 8, 7, .Failed, .Failed, complete, {.Failed, .IO, .None}}
	case .Overflow_Exit:
		want = {.Bounds, 0, 0, .Bounds, .Authority, {.Unknown, .Bounds, .None}, {}}
	case .Overflow_Late_Exit:
		want = {.Bounds, 0, 0, .Bounds, .Timeout, {.Unknown, .Bounds, .None}, {}}
	case .Lost_Child:
		want = {.None, 0, -1, .Invalid, .Recovery_Required, {.Unknown, .Recovery_Required, .Recovery_Required}, {}}
	case .Overflow_And_Lost:
		want = {.Bounds, 9, -1, .Bounds, .Recovery_Required, {.Unknown, .Bounds, .Recovery_Required}, {}}
	case:
		return
	}

	overflow := want.primary == .Bounds
	lost := fault == .Lost_Child || fault == .Overflow_And_Lost
	custody_rechecked := fault == .Signal || fault == .Exit_Seven
	raw := record.raw
	testing.expectf(t, raw == (local.Image_Child_Result{
		primary = want.primary, spawn_attempted = true, launched = true, exact_launch = true,
		started = execution.started, finished = execution.finished,
		stdout = {count = MAX_TOOL_STREAM, discarded = 1, overflow = true} if overflow else {eof = true},
		stderr = {eof = true}, exit_observed = true, lost_custody = lost, exact_reap = fault != .Lost_Child,
		group_absent = !lost, status = want.wait_status, exit_code = 0 if fault == .Lost_Child else want.exit_code,
	}), "%v retained raw result %v", fault, raw)
	testing.expect(t, execution.started >= invocation.start_after && execution.finished >= execution.started)
	if fault == .Overflow_Late_Exit {
		testing.expect_value(t, execution.finished, invocation.deadline)
	} else {
		testing.expect(t, execution.finished < invocation.deadline)
	}
	testing.expect(t, execution.exact_launch && execution.reaped == (fault != .Lost_Child) && execution.cleanup_clean == !lost)
	testing.expect(t, execution.authority_current == custody_rechecked && execution.operands_held == custody_rechecked)
	testing.expect(t, execution.stdout_overflow == overflow && !execution.stderr_overflow)
	testing.expect_value(t, len(execution.stdout), 0)
	testing.expect_value(t, len(execution.stderr), 0)
	testing.expect_value(t, execution.exit_code, int(want.exit_code))
	testing.expect_value(t, execution.attempt, invocation.authority.attempt)
	testing.expect_value(t, execution.invocation, invocation.id)
	testing.expect_value(t, execution.request_digest, invocation.authority.request_digest)
	testing.expect_value(t, execution.scope, invocation.authority.scope)
	testing.expect_value(t, execution.intent, invocation.intent)
	testing.expect_value(t, record.stop, engine_refuse(.Authority) if fault == .Grant_Loss else complete)
	testing.expect_value(t, record.outcome, want.callback)
	testing.expect_value(t, record.tool, want.retained)
	testing.expect_value(t, record.receipt, Tool_Receipt{})
	testing.expectf(t, result == want.callback, "%v returned callback outcome %v", fault, result)

	receipt, interpreted := interpret_tool_result(invocation, execution, observed)
	testing.expectf(t, interpreted == want.interpreted, "%v interpreted as %v", fault, interpreted)
	testing.expect_value(t, receipt, Tool_Receipt{})
	// engine_tool invokes this mapping only after a Complete callback.
	if want.callback == complete && result == complete {
		run: Engine_Run
		testing.expect_value(t, engine_tool_error(&run, interpreted, false), want.engine)
		testing.expect_value(t, run.result.tool, want.interpreted)
	}
}

@(test)
native_tool_execute_exact_binding_and_child_failures :: proc(t: ^testing.T) {
	Case :: struct {
		fault: Execute_Test_Fault,
		state: Child_State,
		bad: bool,
		primary, cleanup: dd.Error,
		starts: int,
	}
	cases := [?]Case{
		{.Clean, .Exited, false, .None, .None, 1},
		{.Bad_Boundary, .Not_Started, true, .Authority, .None, 0},
		{.Nil_Invocation, .Not_Started, true, .Identity, .None, 0},
		{.Count, .Not_Started, true, .Identity, .None, 0},
		{.Requirement, .Not_Started, true, .Identity, .None, 0},
		{.Unused, .Not_Started, true, .Identity, .None, 0},
		{.Backing, .Not_Started, true, .Identity, .None, 0},
		{.Final_Vector, .Not_Started, true, .Identity, .None, 1},
		{.Return_Mutation, .Unknown, true, .Identity, .None, 1},
		{.Cancel_Before, .Not_Started, true, .Cancelled, .None, 0},
		{.Cancel_Live, .Cancelled, false, .None, .None, 1},
		{.Timeout, .Timed_Out, false, .None, .None, 1},
		{.Overflow_Signal, .Signalled, false, .None, .None, 1},
		{.Overflow_Exit, .Exited, true, .Bounds, .None, 1},
		{.Overflow_Late_Exit, .Exited, true, .Bounds, .None, 1},
		{.Lost_Child, .Unknown, true, .Recovery_Required, .Recovery_Required, 1},
		{.Overflow_And_Lost, .Unknown, true, .Bounds, .Recovery_Required, 1},
		{.Signal, .Signalled, false, .None, .None, 1},
		{.Exit_Seven, .Exited, false, .None, .None, 1},
		{.No_Spawn, .Not_Started, true, .IO, .None, 1},
		{.Ambiguous_Spawn, .Unknown, true, .IO, .Recovery_Required, 1},
		{.Writer_Close, .Exited, true, .IO, .IO, 1},
		{.Never_EOF, .Exited, true, .IO, .Recovery_Required, 1},
		{.Recheck_Pre, .Not_Started, true, .Stale, .None, 0},
		{.Recheck_Post, .Exited, true, .Stale, .None, 1},
		{.Grant_Loss, .Signalled, false, .None, .None, 1},
		{.Stale_Clock, .Not_Started, true, .Timeout, .None, 0},
	}
	for row in cases {
		o: Native_Tool_Executor
		defer testing.expect_value(t, destroy_native_tool_executor(&o), .None)
		test := Execute_Test{fault = row.fault}
		inv: Tool_Invocation
		b := Engine_Boundary{{operation = .Verify}, .Candidate_Image}
		intent := Tool_Intent{.Verify_Signature, .DMG, false}
		if !execute_test_prepare(t, &o, &test, &inv, b, intent, {}, context.allocator) do return
		b = o.prepared.boundary
		passed := &inv
		changed: [MAX_TOOL_PATH]u8
		#partial switch row.fault {
		case .Bad_Boundary: b.grant.nonce[0] = 1
		case .Nil_Invocation: passed = nil
		case .Count: inv.word_count = max(int)
		case .Requirement: inv.requirement_len = len(inv.requirement)+1
		case .Unused: inv.target_storage[len(inv.target_storage)-1] = 1
		case .Backing:
			n := copy(changed[:], inv.keychain.profile)
			inv.keychain.profile = string(changed[:n])
			changed[0] ~= 1
		case .Cancel_Before: test.cancel = true
		case:
		}
		fd := o.prepared.executable.fd[0]
		execution, observed, result := native_tool_execute(&o, b, passed, execute_test_child, execute_test_recheck)
		testing.expectf(t, execution.state == row.state && engine_bad(result) == row.bad &&
			result.primary == row.primary && result.cleanup == row.cleanup,
			"%v returned state %v and outcome %v", row.fault, execution.state, result)
		testing.expect_value(t, execution.invocation, inv.id)
		execute_test_terminal_failure(t, row.fault, &inv, execution, observed, result, o.records[0])
		if row.fault == .Writer_Close {
			testing.expect_value(t, execution.exit_code, 7)
			testing.expect_value(t, o.records[0].tool, .Failed)
			testing.expect(t, !execution.cleanup_clean)
		}
		testing.expect_value(t, observed.submission.before, Named_Pin{})
		testing.expect_value(t, test.calls, row.starts)
		testing.expect_value(t, posix.fcntl(fd, .GETFD), -1)
		testing.expect(t, !o.prepared.active && o.pending == nil)
		_, _, again := native_tool_execute(&o, b, passed, execute_test_child, execute_test_recheck)
		testing.expect_value(t, again, engine_refuse(.Authority))
		testing.expect_value(t, test.calls, row.starts)
	}
}

@(test)
native_tool_execute_retains_exact_submissions_and_transport_failures :: proc(t: ^testing.T) {
	for target in ([?]Tool_Target{.App, .DMG}) {
		f := fixture()
		for fault in ([?]Execute_Test_Fault{.Clean, .Dispatch_Lost, .Dispatch_Mismatch,
			.Accepted_Lost, .Accepted_Mismatch, .Malformed, .Recycled, .Changed_Subject}) {
			o: Native_Tool_Executor
			defer testing.expect_value(t, destroy_native_tool_executor(&o), .None)
			hint := FAKE_APP_UUID if target == .App else FAKE_DMG_UUID
			subject := f.zip if target == .App else f.dmg
			test := Execute_Test{fault = fault, retired = {hint}}
			inv: Tool_Invocation
			b := Engine_Boundary{{operation = .Produce}, .App_Accept if target == .App else .Dmg_Accept}
			if !execute_test_prepare(t, &o, &test, &inv, b, {.Submit, target, false}, subject, context.allocator) do return
			e, obs, result := native_tool_execute(&o, o.prepared.boundary, &inv, execute_test_child, execute_test_recheck)
			r := o.records[0]
			testing.expect_value(t, test.dispatches, 1)
			testing.expect_value(t, r.dispatch.invocation, inv.id)
			testing.expect_value(t, r.dispatch.input.digest, subject.digest)
			#partial switch fault {
			case .Clean:
				testing.expect_value(t, result, engine_ok())
				testing.expect_value(t, test.post, 2)
				testing.expect_value(t, test.acceptances, 1)
				testing.expect_value(t, obs.submission.before, subject)
				testing.expect_value(t, obs.submission.after, subject)
				testing.expect_value(t, r.receipt.submission.reply.id, hint)
				testing.expect_value(t, r.acknowledged_acceptance, r.acceptance)
				testing.expect_value(t, e.state, .Exited)
			case .Dispatch_Lost, .Dispatch_Mismatch:
				testing.expect_value(t, e.state, .Not_Started)
				testing.expect_value(t, result.status, .Unknown)
				testing.expect_value(t, test.calls, 0)
			case .Accepted_Lost, .Accepted_Mismatch:
				testing.expect_value(t, result.status, .Unknown)
				testing.expect_value(t, r.hint, hint)
				testing.expect_value(t, test.acceptances, 1)
				testing.expect_value(t, len(obs.submission.retired_ids), 0)
			case .Malformed, .Recycled:
				testing.expect_value(t, result, engine_ok())
				testing.expect_value(t, r.tool, .Malformed if fault == .Malformed else .Recycled)
				testing.expect_value(t, test.acceptances, 0)
			case .Changed_Subject:
				testing.expect_value(t, result, Engine_Outcome{.Unknown, .Stale, .None})
				testing.expect_value(t, test.acceptances, 0)
			}
		}
	}
}

Execute_Test_Allocator :: struct {
	backing: mem.Allocator,
	calls, fail_at: int,
}

execute_test_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	a := (^Execute_Test_Allocator)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		a.calls += 1
		if a.calls == a.fail_at do return nil, .Out_Of_Memory
	}
	return a.backing.procedure(a.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
native_tool_execute_allocation_failure_consumes_preparation :: proc(t: ^testing.T) {
	for fail_at in 1..=3 {
		a := Execute_Test_Allocator{context.allocator, -1, fail_at}
		o: Native_Tool_Executor
		defer testing.expect_value(t, destroy_native_tool_executor(&o), .None)
		test := Execute_Test{fault = .Recycled, retired = {FAKE_APP_UUID}}
		inv: Tool_Invocation
		f := fixture()
		b := Engine_Boundary{{operation = .Produce}, .App_Accept}
		if !execute_test_prepare(t, &o, &test, &inv, b, {.Submit, .App, false},
			f.zip, {execute_test_allocate, &a}) {
			return
		}
		e, _, outcome := native_tool_execute(&o, o.prepared.boundary, &inv, execute_test_child, execute_test_recheck)
		testing.expect_value(t, outcome, engine_refuse(.Allocation))
		testing.expect_value(t, e.state, .Not_Started)
		testing.expect(t, e.cleanup_clean && !o.prepared.active && o.pending == nil)
		testing.expect_value(t, test.calls, 0)
		testing.expect_value(t, test.dispatches, 1 if fail_at == 3 else 0)
	}
}

@(test)
native_tool_preflight_keeps_published_bytes_separate_and_denies_missing_bindings :: proc(t: ^testing.T) {
	f := fixture()
	p := fixture_preflight(&f, .Notarytool, 42, f.zip)
	record: Native_Tool_Record
	if !testing.expect(t, native_tool_publish_preflight(&record, p)) do return
	testing.expect_value(t, record.published, p)
	bytes := transmute([]u8)record.published.keychain.binding.profile
	bytes[0] ~= 1
	testing.expect_value(t, p.keychain.binding.profile, FIXTURE_PROFILE)
	testing.expect(t, record.published.keychain.binding.profile != p.keychain.binding.profile)

	for intent in ([?]Tool_Intent{{.Submit, .App, false}, {.Attach, .DMG, false},
		{.Detach, .DMG, false}, {.Assess, .App, true}}) {
		input: Engine_Input
		s: Execute_Test
		o := Native_Tool_Executor{input = {engine = &input}, cancel_data = &s, cancelled = execute_test_cancelled}
		b := Engine_Boundary{}
		preflight, result := native_tool_preflight_callback(&o, b, {intent = intent})
		testing.expect_value(t, result, engine_refuse(.Unsupported))
		testing.expect_value(t, preflight, Tool_Preflight{})
		testing.expect(t, o.stopped && !o.prepared.active && o.pending == nil)
		testing.expect_value(t, destroy_native_tool_executor(&o), .None)
	}
}
